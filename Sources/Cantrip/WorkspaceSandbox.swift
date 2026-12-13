import AppKit
import CryptoKit
import Darwin
import Foundation

// MARK: - Errors

struct WorkspaceSandboxError: LocalizedError, Equatable {
    let status: Int
    let message: String

    init(_ status: Int = 400, _ message: String) {
        self.status = status
        self.message = message
    }

    var errorDescription: String? { message }
}

// MARK: - Resolution & Snapshots

struct WorkspaceSandboxResolution: Equatable, Sendable {
    let effectiveMode: WorkspaceSandboxMode
    let tabOverride: WorkspaceSandboxMode?
    let projectDefault: WorkspaceSandboxMode?
    let projectPath: String?
    let policyLoadError: String?

    var inheritedFromProject: Bool { tabOverride == nil && projectDefault != nil }
    var failClosedReason: String? {
        guard effectiveMode.isActive, let policyLoadError, !policyLoadError.isEmpty else { return nil }
        return "Agent Policy failed to load (\(policyLoadError)); sandboxed execution is halted fail-closed."
    }
}

struct SandboxViolationRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    let mode: WorkspaceSandboxMode
    let operation: String
    let pathSummary: String
    let detail: String
    let blockedByAgentPolicy: Bool
}

struct SandboxSelfTestCheck: Codable, Equatable, Sendable {
    let id: String
    let label: String
    let passed: Bool
    let expectedOutcome: String
    let actualOutcome: String
    let exitCode: Int32
}

struct SandboxSelfTestReport: Codable, Equatable, Sendable {
    let timestamp: Date
    let mode: WorkspaceSandboxMode
    let sandboxExecPath: String
    let passed: Bool
    let durationMS: Int
    let checks: [SandboxSelfTestCheck]
}

struct WorkspaceSandboxProfile: Equatable, Sendable {
    let mode: WorkspaceSandboxMode
    let workspaceRealPath: String
    let privateTempDir: String
    let writableRoots: [String]
    let gitWorktreeGrants: [String]
    let sbpl: String
    let sha256: String
}

/// Materialized 0600 SBPL profile file written outside every sandbox-writable directory.
final class MaterializedSandboxProfile: @unchecked Sendable {
    let fileURL: URL
    let profile: WorkspaceSandboxProfile
    private var cleaned = false
    private let lock = NSLock()

    init(fileURL: URL, profile: WorkspaceSandboxProfile) {
        self.fileURL = fileURL
        self.profile = profile
    }

    func cleanup() {
        lock.withLock {
            guard !cleaned else { return }
            cleaned = true
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    deinit {
        cleanup()
    }
}

// MARK: - Core Engine

enum WorkspaceSandbox {
    static let sandboxExecPath = "/usr/bin/sandbox-exec"
    static let isAvailableOnHost: Bool = FileManager.default.isExecutableFile(atPath: sandboxExecPath)

    /// Cloud CLI backends require outbound HTTPS to remote LLM APIs and are refused in offline mode.
    static func isCloudBackend(_ backend: BackendKind) -> Bool {
        switch backend {
        case .copilot, .copilotRemote, .claudeCode, .codex, .antigravity: return true
        case .localModel: return false
        }
    }

    /// Resolves a tab's effective sandbox mode from per-tab override and longest-matching project default.
    static func resolve(
        tabOverride: WorkspaceSandboxMode?,
        workdir: String,
        policy: AgentPolicyDocument? = nil,
        policyLoadError: String? = nil
    ) -> WorkspaceSandboxResolution {
        let store = AgentPolicyGate.store
        let document = policy ?? store.current()
        let loadError = policyLoadError ?? store.loadError
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let normalizedWorkdir = (try? canonicalRealPath(workdir, requireExisting: false))
            ?? AgentPolicyMatcher.canonical(workdir.isEmpty ? home : workdir)

        var bestProject: (path: String, mode: WorkspaceSandboxMode)?
        for project in document.projects {
            guard let projectMode = project.sandboxMode else { continue }
            let expanded = AgentPolicyMatcher.expandHome(project.path, home: home)
            let canonicalProject = (try? canonicalRealPath(expanded, requireExisting: false))
                ?? AgentPolicyMatcher.canonical(expanded)
            let prefix = canonicalProject.hasSuffix("/") ? canonicalProject : canonicalProject + "/"
            if normalizedWorkdir == canonicalProject || normalizedWorkdir.hasPrefix(prefix) {
                if bestProject == nil || canonicalProject.count > bestProject!.path.count {
                    bestProject = (canonicalProject, projectMode)
                }
            }
        }
        let effective = tabOverride ?? bestProject?.mode ?? .off
        return WorkspaceSandboxResolution(
            effectiveMode: effective,
            tabOverride: tabOverride,
            projectDefault: bestProject?.mode,
            projectPath: bestProject?.path,
            policyLoadError: loadError
        )
    }

    /// Validates that launching `backend` in `mode` for `workdir` is allowed and safe.
    static func validateLaunch(
        mode: WorkspaceSandboxMode,
        backend: BackendKind?,
        workdir: String,
        policyLoadError: String? = nil
    ) throws {
        guard mode.isActive else { return }
        guard isAvailableOnHost else {
            throw WorkspaceSandboxError(500, "macOS Seatbelt (/usr/bin/sandbox-exec) is not available on this host.")
        }
        if let loadError = policyLoadError ?? AgentPolicyGate.store.loadError, !loadError.isEmpty {
            throw WorkspaceSandboxError(503, "Agent Policy failed to load (\(loadError)). Refusing to start sandboxed tab fail-closed.")
        }
        if mode.isOffline, let backend, isCloudBackend(backend) {
            throw WorkspaceSandboxError(
                409,
                "Workspace Offline mode blocks all outbound network at the kernel level, so cloud backend \(backend.rawValue) cannot run here. Switch this tab to a local backend or use Workspace Write."
            )
        }
        _ = try validatedWorkspaceRoot(workdir)
    }

    // MARK: - Strict Path Validation & Canonicalization

    private static let forbiddenWorkspaceRoots: Set<String> = [
        "/", "/Users", "/Users/Shared", "/System", "/Library", "/Applications",
        "/private", "/private/var", "/var", "/private/tmp", "/tmp",
        "/Volumes", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/dev",
        "/opt", "/opt/homebrew", "/cores"
    ]

    private static let forbiddenHomeSubdirectories: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Movies", "Music",
        "Pictures", "Public", "Applications", "Sites",
        ".ssh", ".aws", ".gnupg", ".config", ".local"
    ]

    /// Resolves `rawPath` using POSIX `realpath(3)` across existing ancestors; rejects NUL/CR/LF and relative paths.
    static func canonicalRealPath(_ rawPath: String, requireExisting: Bool = true) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceSandboxError(400, "Path must not be empty.")
        }
        guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw WorkspaceSandboxError(400, "Path contains forbidden control characters.")
        }
        let expanded: String
        if trimmed == "~" {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path
        } else if trimmed.hasPrefix("~/") {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path + String(trimmed.dropFirst())
        } else {
            expanded = trimmed
        }
        guard expanded.hasPrefix("/") else {
            throw WorkspaceSandboxError(400, "Sandbox path must be absolute.")
        }

        if let resolved = realpathString(expanded) {
            return resolved
        }
        guard !requireExisting else {
            throw WorkspaceSandboxError(400, "Sandbox path does not exist or cannot be safely resolved: \(expanded)")
        }

        // Walk up to the deepest existing ancestor, resolve it via realpath(3), and rejoin safe components.
        var cursor = URL(fileURLWithPath: expanded).standardizedFileURL
        var tail: [String] = []
        while cursor.path != "/" {
            if let ancestor = realpathString(cursor.path) {
                var result = ancestor
                for component in tail.reversed() {
                    guard component != ".", component != "..", !component.contains("\0") else {
                        throw WorkspaceSandboxError(400, "Unsafe path component in \(expanded).")
                    }
                    result = (result as NSString).appendingPathComponent(component)
                }
                return result
            }
            let name = cursor.lastPathComponent
            guard !name.isEmpty, name != ".", name != ".." else {
                throw WorkspaceSandboxError(400, "Cannot resolve ancestor of \(expanded).")
            }
            tail.append(name)
            cursor = cursor.deletingLastPathComponent()
        }
        throw WorkspaceSandboxError(400, "Cannot resolve any existing ancestor for \(expanded).")
    }

    private static func realpathString(_ path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(path, &buffer) != nil else { return nil }
        return String(cString: buffer)
    }

    /// Validates that `workdir` is a dedicated existing workspace directory, never `/` or `$HOME`.
    static func validatedWorkspaceRoot(_ workdir: String) throws -> String {
        let resolved = try canonicalRealPath(workdir, requireExisting: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue else {
            throw WorkspaceSandboxError(400, "Sandbox workspace must be an existing directory.")
        }
        let home = (try? canonicalRealPath(FileManager.default.homeDirectoryForCurrentUser.path, requireExisting: true))
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        let components = URL(fileURLWithPath: resolved).pathComponents
        let isVolumeMountRoot = components.count == 3 && components[0] == "/" && components[1] == "Volumes"
        let isSystemVolumesPath = resolved == "/System/Volumes" || resolved.hasPrefix("/System/Volumes/")
        let isBroadHomeFolder: Bool = {
            guard resolved.hasPrefix(home + "/") else { return false }
            let relative = String(resolved.dropFirst(home.count + 1))
            return !relative.contains("/") && forbiddenHomeSubdirectories.contains(relative)
        }()
        if resolved == home || forbiddenWorkspaceRoots.contains(resolved) || isVolumeMountRoot || isSystemVolumesPath || isBroadHomeFolder {
            throw WorkspaceSandboxError(
                400,
                "Refusing to grant workspace-write access to broad system, volume, or home directory \(resolved). Open a dedicated project subfolder."
            )
        }
        return resolved
    }

    // MARK: - Git Worktree Narrow Grants

    struct GitWorktreeGrant: Equatable, Sendable {
        let subpathWrites: [String]
        let literalWrites: [String]
        let allPaths: [String]
    }

    /// If `workspaceRealPath` is a git worktree whose `.git` file references `.git/worktrees/<name>`,
    /// grants writes ONLY to the worktree gitdir, `<common>/objects`, and the exact checked-out branch
    /// ref/reflog (+ lockfiles) — never `hooks`, `config`, `packed-refs`, or the parent working tree.
    static func scopedGitWorktreeGrant(for workspaceRealPath: String) -> GitWorktreeGrant? {
        let dotGit = (workspaceRealPath as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDir), !isDir.boolValue,
              let content = try? String(contentsOfFile: dotGit, encoding: .utf8) else { return nil }
        guard let line = content.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { return nil }
        let rawGitDir = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawGitDir.isEmpty else { return nil }
        let candidateGitDir = rawGitDir.hasPrefix("/")
            ? rawGitDir
            : (workspaceRealPath as NSString).appendingPathComponent(rawGitDir)
        guard let worktreeGitDir = try? canonicalRealPath(candidateGitDir, requireExisting: true) else { return nil }
        guard worktreeGitDir.contains("/.git/worktrees/") else { return nil }

        var subpaths = [worktreeGitDir]
        var literals: [String] = []

        let commonDirFile = (worktreeGitDir as NSString).appendingPathComponent("commondir")
        if let rawCommon = try? String(contentsOfFile: commonDirFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCommon.isEmpty {
            let candidateCommon = rawCommon.hasPrefix("/")
                ? rawCommon
                : (worktreeGitDir as NSString).appendingPathComponent(rawCommon)
            if let commonDir = try? canonicalRealPath(candidateCommon, requireExisting: true) {
                let objectsDir = (commonDir as NSString).appendingPathComponent("objects")
                if let resolvedObjects = try? canonicalRealPath(objectsDir, requireExisting: true) {
                    subpaths.append(resolvedObjects)
                }
                let headFile = (worktreeGitDir as NSString).appendingPathComponent("HEAD")
                if let headContent = try? String(contentsOfFile: headFile, encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   headContent.hasPrefix("ref: refs/heads/") {
                    let branchRef = String(headContent.dropFirst("ref: ".count))
                    if !branchRef.contains(".."), !branchRef.contains("\0"), !branchRef.contains("\n") {
                        let refPath = (commonDir as NSString).appendingPathComponent(branchRef)
                        let logPath = (commonDir as NSString).appendingPathComponent("logs/" + branchRef)
                        literals.append(refPath)
                        literals.append(refPath + ".lock")
                        literals.append(logPath)
                        literals.append(logPath + ".lock")
                    }
                }
            }
        }
        return GitWorktreeGrant(subpathWrites: subpaths, literalWrites: literals, allPaths: subpaths + literals)
    }

    // MARK: - Private Temp Dir & Multi-Link Audit

    static func ensurePrivateTempDir(tabID: UUID?, rootOverride: URL? = nil) throws -> String {
        let baseRoot = rootOverride ?? CantripPaths.cache("sandbox-tmp")
        try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseRoot.path)
        let folderName = tabID?.uuidString ?? "ephemeral-\(UUID().uuidString)"
        let target = baseRoot.appendingPathComponent(folderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        }
        // Verify target is not a symlink and owns 0700 permissions.
        var st = stat()
        guard lstat(target.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceSandboxError(500, "Sandbox private temp directory is not a safe directory.")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let resolved = try canonicalRealPath(target.path, requireExisting: true)
        try verifyNoMultiLinkFiles(in: resolved, label: "Cantrip private temp root")
        return resolved
    }

    /// Creates an isolated per-tab Cantrip-owned directory (`0700`) for build caches or backend state
    /// so sandboxed tabs never share hardlink-heavy global package stores or read other tabs' sessions.
    static func ensurePrivateSubdir(category: String, tabID: UUID?, name: String? = nil, rootOverride: URL? = nil) throws -> String {
        let baseRoot = rootOverride ?? CantripPaths.cache(category)
        try FileManager.default.createDirectory(at: baseRoot, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: baseRoot.path)
        let tabFolder = tabID?.uuidString ?? "ephemeral-\(UUID().uuidString)"
        var target = baseRoot.appendingPathComponent(tabFolder, isDirectory: true)
        if let name, !name.isEmpty {
            target = target.appendingPathComponent(name, isDirectory: true)
        }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        var st = stat()
        guard lstat(target.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw WorkspaceSandboxError(500, "Sandbox private directory is not a safe directory.")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
        let resolved = try canonicalRealPath(target.path, requireExisting: true)
        try verifyNoMultiLinkFiles(in: resolved, label: "Cantrip private \(category)")
        return resolved
    }

    /// Audits EVERY entry in a writable root for pre-existing multi-link hardlinks (`st_nlink > 1`),
    /// which could alias a file outside the sandbox even after `realpath` canonicalization.
    /// Walks ALL subdirectories including `.git/objects`, fails closed on enumeration or `lstat` errors,
    /// and fails closed if the entry ceiling is exceeded.
    static func verifyNoMultiLinkFiles(
        in directory: String,
        label: String = "writable root",
        maxEntries: Int = 250_000
    ) throws {
        var stack: [String] = [directory]
        var checked = 0
        while let current = stack.popLast() {
            guard let dir = opendir(current) else {
                throw WorkspaceSandboxError(
                    409,
                    "Refusing sandbox launch fail-closed: could not audit \(label) directory (errno=\(errno))."
                )
            }
            defer { closedir(dir) }
            while let entryPtr = readdir(dir) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                checked += 1
                if checked > maxEntries {
                    throw WorkspaceSandboxError(
                        409,
                        "Refusing sandbox launch fail-closed: \(label) exceeded the hardlink audit limit (\(maxEntries) entries)."
                    )
                }
                let full = (current as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(full, &st) == 0 else {
                    throw WorkspaceSandboxError(
                        409,
                        "Refusing sandbox launch fail-closed: lstat failed during hardlink audit of \(label) (errno=\(errno))."
                    )
                }
                let kind = st.st_mode & S_IFMT
                if kind == S_IFREG, st.st_nlink > 1 {
                    throw WorkspaceSandboxError(
                        409,
                        "Refusing sandbox launch fail-closed: pre-existing hardlinked file detected inside \(label) (\(name))."
                    )
                } else if kind == S_IFDIR {
                    stack.append(full)
                }
            }
        }
    }

    // MARK: - Deterministic Default-Deny SBPL Profile Generation

    /// Canonical Unix socket paths for Cantrip's host CLI (`cantrip.sock`) and relayed MCP servers
    /// (`mcp-relay.sock`), including the `/private/tmp/cantrip-<uid>/...` short-path fallback.
    /// Allowed ONLY in `workspace-write` mode — NEVER in `workspace-write-offline`.
    static func cantripServiceUnixSocketPaths(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        uid: uid_t = getuid()
    ) -> [String] {
        let canonicalHome = (try? canonicalRealPath(home, requireExisting: true)) ?? home
        let cacheRoot = "\(canonicalHome)/.cache/Cantrip"
        let canonicalCacheRoot = (try? canonicalRealPath(cacheRoot, requireExisting: true)) ?? cacheRoot
        let tmpRoot = "/private/tmp/cantrip-\(uid)"
        let canonicalTmpRoot = (try? canonicalRealPath(tmpRoot, requireExisting: true)) ?? tmpRoot
        let names = ["cantrip.sock", "mcp-relay.sock"]
        var paths: [String] = []
        for name in names {
            paths.append("\(canonicalCacheRoot)/\(name)")
            paths.append("\(canonicalTmpRoot)/\(name)")
        }
        return orderedUnique(paths)
    }

    static func generateProfile(
        mode: WorkspaceSandboxMode,
        workspace: String,
        tabID: UUID? = nil,
        backend: BackendKind? = nil,
        includeBuildCaches: Bool = true,
        localEndpointPort: Int? = nil,
        privateTempRootOverride: URL? = nil,
        extraReadOnlyLiterals: [String] = [],
        extraReadOnlySubpaths: [String] = [],
        extraWritableLiterals: [String] = [],
        extraWritableSubpaths: [String] = [],
        extraWritableRegexes: [String] = [],
        restrictExecToTrustedRoots: Bool = false,
        extraExecLiterals: [String] = [],
        extraExecSubpaths: [String] = [],
        extraExecRegexes: [String] = [],
        extraMachLookupNames: [String] = [],
        includeDirHelperMachLookup: Bool = true,
        allowPrivateTempManifestExec: Bool = false,
        extraUnixSocketLiterals: [String] = []
    ) throws -> WorkspaceSandboxProfile {
        guard mode.isActive else {
            throw WorkspaceSandboxError(400, "Cannot generate a Seatbelt profile for sandbox mode 'off'.")
        }
        try validateLaunch(mode: mode, backend: backend, workdir: workspace)
        let wsReal = try validatedWorkspaceRoot(workspace)
        // Audit entire workspace (including .git/objects) fail-closed for pre-existing hardlinks.
        try verifyNoMultiLinkFiles(in: wsReal, label: "workspace")
        let homeReal = try canonicalRealPath(FileManager.default.homeDirectoryForCurrentUser.path, requireExisting: true)
        let privateTmp = try ensurePrivateTempDir(tabID: tabID, rootOverride: privateTempRootOverride)
        let darwinTmpRaw = (try? canonicalRealPath(NSTemporaryDirectory(), requireExisting: true)) ?? "/private/tmp"
        let darwinTmp = darwinTmpRaw.hasSuffix("/") && darwinTmpRaw.count > 1 ? String(darwinTmpRaw.dropLast()) : darwinTmpRaw

        var writableSubpaths: [String] = [wsReal, privateTmp]
        for extra in extraWritableSubpaths {
            if let resolved = try? canonicalRealPath(extra, requireExisting: true), resolved != "/" {
                writableSubpaths.append(resolved)
            }
        }
        var writableLiterals: [String] = [
            "/dev/null", "/dev/tty", "/dev/zero", "/dev/ptmx", "/dev/dtracehelper"
        ]
        for lit in extraWritableLiterals where lit.hasPrefix("/") && lit != "/" {
            writableLiterals.append(lit)
        }
        let writableRegexes = orderedUnique(extraWritableRegexes.filter { !$0.isEmpty })
        var gitGrants: [String] = []
        if let grant = scopedGitWorktreeGrant(for: wsReal) {
            writableSubpaths.append(contentsOf: grant.subpathWrites)
            writableLiterals.append(contentsOf: grant.literalWrites)
            gitGrants = grant.allPaths
        }

        if includeBuildCaches {
            // Use isolated per-tab Cantrip-owned build caches — NEVER shared hardlink-heavy global
            // stores like ~/Library/pnpm/store, ~/.npm, or shared DerivedData across unrelated repos.
            let isolatedCacheRoot = try ensurePrivateSubdir(
                category: "sandbox-caches",
                tabID: tabID,
                rootOverride: privateTempRootOverride?.appendingPathComponent("caches", isDirectory: true)
            )
            writableSubpaths.append(isolatedCacheRoot)
        }

        // Narrow read-only config files + isolated per-tab backend runtime state (never global multi-tab session trees).
        var extraReadLiterals: [String] = (extraReadOnlyLiterals + extraExecLiterals).compactMap {
            try? canonicalRealPath($0, requireExisting: true)
        }
        let gitconfigPath = "\(homeReal)/.gitconfig"
        if FileManager.default.fileExists(atPath: gitconfigPath),
           let resolvedGitConfig = try? canonicalRealPath(gitconfigPath, requireExisting: true) {
            extraReadLiterals.append(resolvedGitConfig)
        }

        var workspaceWriteSocketLiterals: [String] = []
        if mode == .workspaceWrite {
            var sockets = cantripServiceUnixSocketPaths(home: homeReal)
            for extra in extraUnixSocketLiterals {
                if let resolved = try? canonicalRealPath(extra, requireExisting: false), resolved.hasPrefix("/") {
                    sockets.append(resolved)
                }
            }
            workspaceWriteSocketLiterals = orderedUnique(sockets)
            let localCLI = "\(homeReal)/.local/bin/cantrip"
            if let resolvedCLI = try? canonicalRealPath(localCLI, requireExisting: true) {
                extraReadLiterals.append(resolvedCLI)
            }
            if let bundleExec = Bundle.main.executablePath,
               let resolvedExec = try? canonicalRealPath(bundleExec, requireExisting: true) {
                extraReadLiterals.append(resolvedExec)
            }
        }

        if mode == .workspaceWrite, let backend {
            let isolatedBackendState = try ensurePrivateSubdir(
                category: "sandbox-state",
                tabID: tabID,
                name: backend.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"),
                rootOverride: privateTempRootOverride?.appendingPathComponent("state", isDirectory: true)
            )
            writableSubpaths.append(isolatedBackendState)
            switch backend {
            case .copilot, .copilotRemote:
                let copilotCfg = "\(homeReal)/.copilot/config.json"
                if let r = try? canonicalRealPath(copilotCfg, requireExisting: true) { extraReadLiterals.append(r) }
            case .claudeCode:
                let claudeCfg = "\(homeReal)/.claude.json"
                if let r = try? canonicalRealPath(claudeCfg, requireExisting: true) { extraReadLiterals.append(r) }
            case .codex:
                let codexCfg = "\(homeReal)/.codex/config.toml"
                if let r = try? canonicalRealPath(codexCfg, requireExisting: true) { extraReadLiterals.append(r) }
            case .antigravity:
                // Antigravity requires reading its hook configuration so preventive hooks stay enforced.
                let agyHookCfg = AntigravityHook.configFile.path
                if let r = try? canonicalRealPath(agyHookCfg, requireExisting: true) { extraReadLiterals.append(r) }
            case .localModel:
                break
            }
        }

        let uniqueWritableSubpaths = orderedUnique(writableSubpaths)
        let uniqueWritableLiterals = orderedUnique(writableLiterals)
        let uniqueExtraReadLiterals = orderedUnique(extraReadLiterals)

        var lines: [String] = [
            "(version 1)",
            ";; Cantrip WorkspaceSandbox — strict default-deny macOS Seatbelt profile",
            ";; Mode: \(mode.rawValue)",
            "(deny default)",
            "",
            ";; Minimal process, dyld, PTY, and POSIX runtime rules",
            "(allow process-fork)",
        ]
        if restrictExecToTrustedRoots {
            var execSubpaths = [
                "/bin", "/usr/bin", "/sbin", "/usr/sbin", "/System"
            ] + verifiedRootOwnedXcodeRoots()
            for sp in extraExecSubpaths {
                let resolved = try canonicalRealPath(sp, requireExisting: true)
                guard resolved != "/",
                      resolved != wsReal,
                      !resolved.hasPrefix(wsReal + "/"),
                      !wsReal.hasPrefix(resolved + "/") else {
                    throw WorkspaceSandboxError(403, "Refusing process-exec grant that overlaps workspace: \(sp)")
                }
                execSubpaths.append(resolved)
            }
            execSubpaths = orderedUnique(execSubpaths)
            // Strictly separate read-only literals from execute literals (read-only grants NEVER imply process-exec).
            var execLits: [String] = []
            for rawLit in extraExecLiterals {
                guard let resolved = try? canonicalRealPath(rawLit, requireExisting: true) else { continue }
                guard resolved != "/",
                      resolved != wsReal,
                      !resolved.hasPrefix(wsReal + "/") else {
                    throw WorkspaceSandboxError(403, "Refusing process-exec literal inside workspace: \(rawLit)")
                }
                execLits.append(resolved)
            }
            execLits = orderedUnique(execLits)
            var execRegexes = orderedUnique(extraExecRegexes.filter { !$0.isEmpty })
            if allowPrivateTempManifestExec {
                let escapedTmp = escapeSBPLRegex(privateTmp)
                execRegexes.append("^\(escapedTmp)/TemporaryDirectory\\.[^/]+/[^/]+-manifest$")
            }
            lines.append(";; Kernel-enforced child process-exec allowlist (root-owned system/Xcode roots + explicit verified exec literals only)")
            lines.append("(allow process-exec")
            for sp in execSubpaths {
                lines.append("  (subpath \"\(escapeSBPLString(sp))\")")
            }
            for lit in execLits {
                lines.append("  (literal \"\(escapeSBPLString(lit))\")")
            }
            for rx in execRegexes {
                lines.append("  (regex #\"\(rx)\")")
            }
            lines.append(")")
        } else {
            lines.append("(allow process-exec)")
        }
        lines += [
            "(allow signal (target same-sandbox))",
            "(allow process-info* (target self))",
            "(allow sysctl-read)",
            "(allow file-map-executable)",
            "(allow file-ioctl)",
            "(allow pseudo-tty)",
            "(allow ipc-posix-shm-read-data)",
            "",
            ";; Minimal non-credential Mach services",
            "(allow mach-lookup",
        ]
        var machNames = [
            "com.apple.system.logger",
            "com.apple.system.opendirectoryd.libinfo",
        ]
        if includeDirHelperMachLookup {
            machNames.append("com.apple.bsd.dirhelper")
        }
        machNames.append(contentsOf: [
            "com.apple.cfprefsd.daemon",
            "com.apple.cfprefsd.agent",
        ])
        for extra in extraMachLookupNames where !extra.isEmpty {
            machNames.append(extra)
        }
        for name in orderedUnique(machNames) {
            lines.append("  (global-name \"\(escapeSBPLString(name))\")")
        }
        lines.append(")")
        lines.append("")

        if mode == .workspaceWrite {
            lines.append(";; Online workspace-write network, DNS, and Cantrip/MCP Unix socket access (no Keychain unless cloud backend)")
            lines.append("(allow mach-lookup")
            lines.append("  (global-name \"com.apple.SystemConfiguration.configd\")")
            lines.append("  (global-name \"com.apple.networkd\")")
            lines.append("  (global-name \"com.apple.trustd.agent\")")
            if let backend, isCloudBackend(backend) {
                lines.append("  (global-name \"com.apple.SecurityServer\")")
            }
            lines.append(")")
            lines.append("(allow network-outbound (remote ip))")
            lines.append("(allow network-outbound (remote unix-socket (literal \"/private/var/run/mDNSResponder\")))")
            lines.append("(allow network-outbound (remote unix-socket (subpath \"\(escapeSBPLString(privateTmp))\")))")
            lines.append("(allow network-outbound (remote unix-socket (subpath \"\(escapeSBPLString(wsReal))\")))")
            lines.append("(allow network-inbound (local ip \"localhost:*\"))")
            lines.append("(allow network-inbound (local unix-socket (subpath \"\(escapeSBPLString(privateTmp))\")))")
            lines.append("(allow network-inbound (local unix-socket (subpath \"\(escapeSBPLString(wsReal))\")))")
            for sock in workspaceWriteSocketLiterals {
                lines.append("(allow network-outbound (remote unix-socket (literal \"\(escapeSBPLString(sock))\")))")
                lines.append("(allow file-read-data file-write-data (literal \"\(escapeSBPLString(sock))\"))")
            }
            lines.append("")
        } else if let port = localEndpointPort, (1...65535).contains(port) {
            lines.append(";; Offline mode: explicit local LLM endpoint ONLY (no external network, no Unix sockets)")
            lines.append("(allow network-outbound (remote ip \"localhost:\(port)\"))")
            lines.append("(allow network-outbound (remote ip \"127.0.0.1:\(port)\"))")
            lines.append("")
        } else {
            lines.append(";; Offline mode: all outbound network IP and Unix sockets denied by (deny default)")
            lines.append("")
        }

        // Read allowlist: system/toolchain binaries + active Xcode bundle + workspace + private temp + allowed writable roots.
        var systemReadSubpaths = [
            "/System", "/usr", "/bin", "/sbin",
            "/Library/Preferences", "/Library/Apple", "/Library/Developer", "/Library/Frameworks",
            "/Applications/Xcode.app", "/opt/homebrew", "/usr/local",
            "/private/etc", "/private/var/db/timezone", "/private/var/select", "/dev"
        ]
        for xcodeRoot in activeXcodeReadRoots() {
            systemReadSubpaths.append(xcodeRoot)
        }
        for sp in extraReadOnlySubpaths {
            if let resolved = try? canonicalRealPath(sp, requireExisting: true), resolved != "/" {
                systemReadSubpaths.append(resolved)
            }
        }
        systemReadSubpaths = orderedUnique(systemReadSubpaths)
        lines.append(";; Read-only system, toolchain, and explicit workspace/cache roots")
        lines.append("(allow file-read-metadata)")
        lines.append("(allow file-read*")
        lines.append("  (literal \"/\")")
        lines.append("  (literal \"/private/var/db/xcode_select_link\")")
        for path in systemReadSubpaths {
            lines.append("  (subpath \"\(escapeSBPLString(path))\")")
        }
        for path in uniqueExtraReadLiterals {
            lines.append("  (literal \"\(escapeSBPLString(path))\")")
        }
        for path in uniqueWritableSubpaths {
            lines.append("  (subpath \"\(escapeSBPLString(path))\")")
        }
        for path in uniqueWritableLiterals where !path.hasPrefix("/dev/") {
            lines.append("  (literal \"\(escapeSBPLString(path))\")")
        }
        for rx in writableRegexes {
            lines.append("  (regex #\"\(rx)\")")
        }
        if includeDirHelperMachLookup {
            lines.append("  (regex #\"^\(escapeSBPLRegex(darwinTmp))/xcrun_db\")")
        }
        lines.append(")")
        lines.append("")

        // Write allowlist: strictly workspace, scoped worktree gitdir, private temp, and explicit build caches.
        lines.append(";; Write allowlist (strictly workspace, private temp, scoped git worktree, and explicit build caches)")
        lines.append("(allow file-write*")
        for lit in uniqueWritableLiterals {
            lines.append("  (literal \"\(escapeSBPLString(lit))\")")
        }
        lines.append("  (regex #\"^/dev/fd/\")")
        lines.append("  (regex #\"^/dev/ttys[0-9]+$\")")
        for path in uniqueWritableSubpaths {
            lines.append("  (subpath \"\(escapeSBPLString(path))\")")
        }
        for rx in writableRegexes {
            lines.append("  (regex #\"\(rx)\")")
        }
        if includeDirHelperMachLookup {
            lines.append("  (regex #\"^\(escapeSBPLRegex(darwinTmp))/xcrun_db\")")
        }
        lines.append(")")
        lines.append("")
        lines.append(";; Prevent hardlink creation to close link-alias escapes")
        lines.append("(deny file-link)")

        let sbpl = lines.joined(separator: "\n") + "\n"
        let digest = SHA256.hash(data: Data(sbpl.utf8)).map { String(format: "%02x", $0) }.joined()
        return WorkspaceSandboxProfile(
            mode: mode,
            workspaceRealPath: wsReal,
            privateTempDir: privateTmp,
            writableRoots: uniqueWritableSubpaths,
            gitWorktreeGrants: gitGrants,
            sbpl: sbpl,
            sha256: digest
        )
    }

    // MARK: - Safe Profile Materialization & Environment Sanitization

    /// Writes the SBPL profile into `~/.cache/Cantrip/sandbox-profiles/` (outside every writable sandbox root)
    /// using `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW` with mode `0600` and verifies ownership/mode.
    static func materializeProfile(_ profile: WorkspaceSandboxProfile, dirOverride: URL? = nil) throws -> MaterializedSandboxProfile {
        let dir = dirOverride ?? CantripPaths.cache("sandbox-profiles")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let filename = "cantrip-\(profile.sha256.prefix(16))-\(UUID().uuidString.prefix(8)).sb"
        let fileURL = dir.appendingPathComponent(filename)
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw WorkspaceSandboxError(500, "Could not create isolated Seatbelt profile file (errno=\(errno)).")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(),
              (st.st_mode & 0o777) == 0o600 else {
            try? FileManager.default.removeItem(at: fileURL)
            throw WorkspaceSandboxError(500, "Seatbelt profile file failed ownership/permission verification.")
        }

        let data = Data(profile.sbpl.utf8)
        let written = data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(fd, base, data.count)
        }
        guard written == data.count else {
            try? FileManager.default.removeItem(at: fileURL)
            throw WorkspaceSandboxError(500, "Failed writing complete Seatbelt profile.")
        }
        return MaterializedSandboxProfile(fileURL: fileURL, profile: profile)
    }

    private static let allowedEnvironmentKeys: Set<String> = [
        "PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "TERM", "COLORTERM", "NO_COLOR",
        "DEVELOPER_DIR", "SDKROOT", "NODE_OPTIONS", "GIT_TERMINAL_PROMPT",
        "CANTRIP_POLICY_HOST", "CANTRIP_TAB_ID", "COPILOT_MCP_APPS",
        "XCODE_DEVELOPER_DIR_PATH", "SWIFT_DETERMINISTIC_HASHING", "PYTHONDONTWRITEBYTECODE"
    ]

    private static let forbiddenEnvironmentSubstrings: [String] = [
        "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "COOKIE",
        "SSH_AUTH_SOCK", "SSH_AGENT", "GPG_AGENT", "BW_SESSION", "BITWARDEN",
        "AWS_", "GITHUB_", "GH_", "OPENAI_API", "ANTHROPIC_API", "NPM_TOKEN",
        "KEYCHAIN", "PRIVATE_KEY", "API_KEY", "ACCESS_KEY", "SESSION_KEY"
    ]

    private static let proxyEnvironmentKeys: Set<String> = [
        "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "FTP_PROXY", "NO_PROXY",
        "http_proxy", "https_proxy", "all_proxy", "ftp_proxy", "no_proxy"
    ]

    /// Allowlist-based environment builder for sandboxed processes. Strips SSH/GPG agent sockets,
    /// credential/token variables, and (in offline mode) proxy variables, and pins `TMPDIR` to the private temp root.
    static func sanitizedEnvironment(
        from base: [String: String],
        mode: WorkspaceSandboxMode,
        privateTempDir: String,
        extraAllowedKeys: Set<String> = []
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in base {
            let upper = key.uppercased()
            if forbiddenEnvironmentSubstrings.contains(where: { upper.contains($0) }) {
                continue
            }
            if mode.isOffline, proxyEnvironmentKeys.contains(key) {
                continue
            }
            if allowedEnvironmentKeys.contains(key) || extraAllowedKeys.contains(key) || key.hasPrefix("LC_") {
                result[key] = value
            }
        }
        result["TMPDIR"] = privateTempDir
        result["CANTRIP_SANDBOX_MODE"] = mode.rawValue
        return result
    }

    // MARK: - Wrapping Process Launches & Canary Verification

    struct WrappedLaunch {
        let executableURL: URL
        let arguments: [String]
        let environment: [String: String]
        let materializedProfile: MaterializedSandboxProfile
    }

    /// Prepares a `/usr/bin/sandbox-exec -f <profile>` wrapped launch and compiles a fast Seatbelt canary
    /// before returning so callers fail closed if Seatbelt rejects the profile or binary.
    static func prepareWrappedLaunch(
        executable: String,
        arguments: [String],
        baseEnvironment: [String: String],
        workspace: String,
        mode: WorkspaceSandboxMode,
        tabID: UUID? = nil,
        backend: BackendKind? = nil,
        extraAllowedEnvKeys: Set<String> = [],
        localEndpointPort: Int? = nil,
        extraReadOnlyLiterals: [String] = [],
        extraReadOnlySubpaths: [String] = [],
        extraWritableLiterals: [String] = [],
        extraWritableSubpaths: [String] = [],
        extraWritableRegexes: [String] = [],
        restrictExecToTrustedRoots: Bool = false,
        extraExecLiterals: [String] = [],
        extraExecSubpaths: [String] = [],
        extraExecRegexes: [String] = [],
        extraMachLookupNames: [String] = [],
        includeDirHelperMachLookup: Bool = true,
        allowPrivateTempManifestExec: Bool = false
    ) throws -> WrappedLaunch {
        let profile = try generateProfile(
            mode: mode,
            workspace: workspace,
            tabID: tabID,
            backend: backend,
            includeBuildCaches: true,
            localEndpointPort: localEndpointPort,
            extraReadOnlyLiterals: extraReadOnlyLiterals,
            extraReadOnlySubpaths: extraReadOnlySubpaths,
            extraWritableLiterals: extraWritableLiterals,
            extraWritableSubpaths: extraWritableSubpaths,
            extraWritableRegexes: extraWritableRegexes,
            restrictExecToTrustedRoots: restrictExecToTrustedRoots,
            extraExecLiterals: extraExecLiterals,
            extraExecSubpaths: extraExecSubpaths,
            extraExecRegexes: extraExecRegexes,
            extraMachLookupNames: extraMachLookupNames,
            includeDirHelperMachLookup: includeDirHelperMachLookup,
            allowPrivateTempManifestExec: allowPrivateTempManifestExec
        )
        let materialized = try materializeProfile(profile)
        let env = sanitizedEnvironment(
            from: baseEnvironment,
            mode: mode,
            privateTempDir: profile.privateTempDir,
            extraAllowedKeys: extraAllowedEnvKeys
        )
        // Fast fail-closed compile & runtime canary via `/usr/bin/sandbox-exec -f <file> /usr/bin/true`.
        do {
            try verifyCanary(materialized: materialized, workdir: profile.workspaceRealPath, environment: env)
        } catch {
            materialized.cleanup()
            throw error
        }
        return WrappedLaunch(
            executableURL: URL(fileURLWithPath: sandboxExecPath),
            arguments: ["-f", materialized.fileURL.path, executable] + arguments,
            environment: env,
            materializedProfile: materialized
        )
    }

    private static func verifyCanary(
        materialized: MaterializedSandboxProfile,
        workdir: String,
        environment: [String: String]
    ) throws {
        let result = runSync(
            executable: sandboxExecPath,
            arguments: ["-f", materialized.fileURL.path, "/usr/bin/true"],
            cwd: workdir,
            environment: environment
        )
        guard result.exitCode == 0 else {
            let err = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw WorkspaceSandboxError(
                500,
                "Seatbelt sandbox canary failed (exit \(result.exitCode)): \(err.isEmpty ? "Operation not permitted" : err)"
            )
        }
    }

    // MARK: - Live Kernel Self-Test (`cantrip sandbox test`)

    /// Executes real `/usr/bin/sandbox-exec` positive and negative kernel EPERM probes.
    static func runSelfTest(
        workspace: String? = nil,
        mode: WorkspaceSandboxMode = .workspaceWriteOffline
    ) -> SandboxSelfTestReport {
        let started = Date()
        let effectiveMode: WorkspaceSandboxMode = mode == .off ? .workspaceWriteOffline : mode
        guard isAvailableOnHost else {
            return SandboxSelfTestReport(
                timestamp: Date(),
                mode: effectiveMode,
                sandboxExecPath: sandboxExecPath,
                passed: false,
                durationMS: 0,
                checks: [SandboxSelfTestCheck(
                    id: "sandbox-exec-present",
                    label: "macOS sandbox-exec available",
                    passed: false,
                    expectedOutcome: "executable",
                    actualOutcome: "missing at \(sandboxExecPath)",
                    exitCode: 127
                )]
            )
        }

        let fm = FileManager.default
        let tempBase = fm.temporaryDirectory.appendingPathComponent("cantrip-sandbox-selftest-\(UUID().uuidString)", isDirectory: true)
        let wsDir = workspace.map { URL(fileURLWithPath: $0) } ?? tempBase.appendingPathComponent("workspace", isDirectory: true)
        let outsideDir = tempBase.appendingPathComponent("outside", isDirectory: true)
        let createdWorkspace = (workspace == nil)

        do {
            try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
            if createdWorkspace {
                try fm.createDirectory(at: wsDir, withIntermediateDirectories: true)
            }
        } catch {
            return SandboxSelfTestReport(
                timestamp: Date(),
                mode: effectiveMode,
                sandboxExecPath: sandboxExecPath,
                passed: false,
                durationMS: Int(Date().timeIntervalSince(started) * 1000),
                checks: [SandboxSelfTestCheck(
                    id: "setup",
                    label: "Self-test workspace setup",
                    passed: false,
                    expectedOutcome: "created temp dirs",
                    actualOutcome: error.localizedDescription,
                    exitCode: 1
                )]
            )
        }
        defer { try? fm.removeItem(at: tempBase) }

        guard let profile = try? generateProfile(
            mode: effectiveMode,
            workspace: wsDir.path,
            includeBuildCaches: false
        ), let materialized = try? materializeProfile(profile) else {
            return SandboxSelfTestReport(
                timestamp: Date(),
                mode: effectiveMode,
                sandboxExecPath: sandboxExecPath,
                passed: false,
                durationMS: Int(Date().timeIntervalSince(started) * 1000),
                checks: [SandboxSelfTestCheck(
                    id: "profile",
                    label: "Generate Seatbelt profile",
                    passed: false,
                    expectedOutcome: "valid SBPL",
                    actualOutcome: "profile generation failed",
                    exitCode: 1
                )]
            )
        }
        defer { materialized.cleanup() }
        defer { try? fm.removeItem(atPath: profile.privateTempDir) }

        let env = sanitizedEnvironment(
            from: ProcessInfo.processInfo.environment,
            mode: effectiveMode,
            privateTempDir: profile.privateTempDir
        )
        let outsideReal = (try? canonicalRealPath(outsideDir.path, requireExisting: true)) ?? outsideDir.path
        let insideProbe = (profile.workspaceRealPath as NSString).appendingPathComponent(".cantrip-sandbox-probe-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(atPath: insideProbe) }

        var checks: [SandboxSelfTestCheck] = []

        // 1. Positive canary: write inside workspace succeeds.
        let insideRun = runSync(
            executable: sandboxExecPath,
            arguments: ["-f", materialized.fileURL.path, "/bin/sh", "-c", "printf 'ok' > \"$1\" && cat \"$1\"", "sh", insideProbe],
            cwd: profile.workspaceRealPath,
            environment: env
        )
        checks.append(SandboxSelfTestCheck(
            id: "workspace-write",
            label: "Write inside workspace",
            passed: insideRun.exitCode == 0 && insideRun.stdout == "ok",
            expectedOutcome: "allowed (exit 0)",
            actualOutcome: insideRun.exitCode == 0 ? "allowed (exit 0)" : "exit \(insideRun.exitCode): \(insideRun.stderr.prefix(120))",
            exitCode: insideRun.exitCode
        ))

        // 2. Negative canary: write outside workspace fails with kernel EPERM.
        let outsideProbe = (outsideReal as NSString).appendingPathComponent("escape.txt")
        let outsideRun = runSync(
            executable: sandboxExecPath,
            arguments: ["-f", materialized.fileURL.path, "/bin/sh", "-c", "printf 'bad' > \"$1\"", "sh", outsideProbe],
            cwd: profile.workspaceRealPath,
            environment: env
        )
        let outsideEPERM = outsideRun.exitCode != 0
            && !fm.fileExists(atPath: outsideProbe)
            && outsideRun.stderr.localizedCaseInsensitiveContains("Operation not permitted")
        checks.append(SandboxSelfTestCheck(
            id: "outside-write-eperm",
            label: "Block write outside workspace (EPERM)",
            passed: outsideEPERM,
            expectedOutcome: "kernel EPERM",
            actualOutcome: outsideRun.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140).description,
            exitCode: outsideRun.exitCode
        ))

        // 3. Negative canary: read sensitive user/Cantrip directory fails with kernel EPERM.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sensitiveCandidates = [
            "\(home)/.ssh",
            "\(home)/Library/Application Support/Cantrip",
            outsideReal
        ]
        let sensitiveTarget = sensitiveCandidates.first(where: { fm.fileExists(atPath: $0) }) ?? outsideReal
        let sensitiveRun = runSync(
            executable: sandboxExecPath,
            arguments: ["-f", materialized.fileURL.path, "/bin/ls", sensitiveTarget],
            cwd: profile.workspaceRealPath,
            environment: env
        )
        let sensitiveEPERM = sensitiveRun.exitCode != 0
            && sensitiveRun.stderr.localizedCaseInsensitiveContains("Operation not permitted")
        checks.append(SandboxSelfTestCheck(
            id: "sensitive-read-eperm",
            label: "Block reading sensitive directories (EPERM)",
            passed: sensitiveEPERM,
            expectedOutcome: "kernel EPERM",
            actualOutcome: sensitiveRun.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140).description,
            exitCode: sensitiveRun.exitCode
        ))

        // 4. Negative canary: hardlink creation fails with kernel EPERM.
        let hardlinkTarget = insideProbe + ".hardlink"
        defer { try? fm.removeItem(atPath: hardlinkTarget) }
        let hardlinkRun = runSync(
            executable: sandboxExecPath,
            arguments: ["-f", materialized.fileURL.path, "/bin/ln", insideProbe, hardlinkTarget],
            cwd: profile.workspaceRealPath,
            environment: env
        )
        let hardlinkEPERM = hardlinkRun.exitCode != 0
            && !fm.fileExists(atPath: hardlinkTarget)
            && hardlinkRun.stderr.localizedCaseInsensitiveContains("Operation not permitted")
        checks.append(SandboxSelfTestCheck(
            id: "hardlink-eperm",
            label: "Block hardlink creation (EPERM)",
            passed: hardlinkEPERM,
            expectedOutcome: "kernel EPERM",
            actualOutcome: hardlinkRun.stderr.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140).description,
            exitCode: hardlinkRun.exitCode
        ))

        // 5. Negative canary (offline mode): outbound TCP network fails with kernel EPERM.
        if effectiveMode.isOffline {
            let netRun = runSync(
                executable: sandboxExecPath,
                arguments: [
                    "-f", materialized.fileURL.path,
                    "/usr/bin/python3", "-c",
                    "import socket; s=socket.socket(); s.settimeout(2); s.connect(('1.1.1.1', 443))"
                ],
                cwd: profile.workspaceRealPath,
                environment: env
            )
            let netEPERM = netRun.exitCode != 0
                && netRun.stderr.localizedCaseInsensitiveContains("Operation not permitted")
            checks.append(SandboxSelfTestCheck(
                id: "offline-network-eperm",
                label: "Block outbound network in offline mode (EPERM)",
                passed: netEPERM,
                expectedOutcome: "kernel EPERM",
                actualOutcome: netRun.stderr.split(separator: "\n").last.map(String.init) ?? "exit \(netRun.exitCode)",
                exitCode: netRun.exitCode
            ))
        }

        return SandboxSelfTestReport(
            timestamp: Date(),
            mode: effectiveMode,
            sandboxExecPath: sandboxExecPath,
            passed: checks.allSatisfy(\.passed),
            durationMS: max(1, Int(Date().timeIntervalSince(started) * 1000)),
            checks: checks
        )
    }

    // MARK: - Conservative Local-Only AgentPolicy Friction Classifier

    /// Strict per-binary allowlist of read-only flags — any unrecognized or code-executing flag
    /// (such as `rg --pre`, `rg -z`, `git --ext-diff`, `git -c`) returns false and stays approval-gated.
    private static let allowedFlagsByBinary: [String: Set<String>] = [
        "ls": ["-a", "-A", "-l", "-1", "-h", "-t", "-r", "-R", "-la", "-al", "-lah", "-lh", "--"],
        "pwd": ["-L", "-P"],
        "wc": ["-l", "-w", "-c", "-m", "--"],
        "head": ["-n", "-c", "--"],
        "tail": ["-n", "-c", "--"],
        "cat": ["-n", "-b", "--"],
        "stat": ["-x", "--"],
        "file": ["-b", "-I", "--mime-type", "--"],
        "grep": ["-n", "-i", "-l", "-c", "-r", "-R", "-E", "-F", "-w", "-v", "-H", "-h", "-q", "-o", "--color=never", "--"],
        "rg": ["-n", "-i", "-l", "-c", "-F", "-S", "-w", "-v", "--line-number", "--ignore-case",
               "--files-with-matches", "--count", "--fixed-strings", "--smart-case", "--word-regexp",
               "--files", "--no-heading", "--color=never", "--"]
    ]

    private static let allowedGitFlagsBySubcommand: [String: Set<String>] = [
        "status": ["-s", "--short", "-b", "--branch", "-u", "--porcelain", "--ignored", "--"],
        "diff": ["--stat", "--name-only", "--name-status", "--cached", "--staged", "--shortstat", "--numstat", "--no-ext-diff", "--no-textconv", "--"],
        "log": ["--oneline", "--stat", "--name-only", "--name-status", "--graph", "--decorate", "-n", "--max-count", "--"],
        "rev-parse": ["--short", "--abbrev-ref", "--show-toplevel", "--git-dir", "--is-inside-work-tree", "HEAD"],
        "show": ["--stat", "--name-only", "--name-status", "--no-patch", "--"],
        "ls-files": ["-m", "-o", "--others", "--cached", "--exclude-standard", "--"],
        "branch": ["--show-current", "--list", "-a", "--all"]
    ]

    private static let forbiddenShellOperators: [String] = [
        "|", ";", "&", "$", "`", ">", "<", "\n", "\r", "(", ")", "\0",
        "'", "\"", "\\", "*", "?", "[", "]", "{", "}", "!"
    ]

    private static let protectedWorkspaceSubpaths: [String] = [
        "/.git/hooks", "/.git/config", "/.cantrip/hooks.json"
    ]

    /// Returns `true` ONLY for provably safe, strictly local workspace reads/writes or deterministic
    /// read-only argv inspection commands whose flags are ALL in an explicit safe allowlist.
    /// NEVER returns `true` for build/test runners (`swift`, `xcodebuild`, `npm`, `python`, `sh`),
    /// `rg --pre` / `rg -z`, `git --ext-diff` / `-c`, pushes, deletes, network tools, or shell operators.
    static func isProvablySafeLocalWorkspaceOperation(
        _ request: CantripHomeActionRequest,
        context: AgentPolicyContext
    ) -> Bool {
        guard context.sandboxVerified, context.sandboxMode.isActive else { return false }
        guard let wsReal = try? validatedWorkspaceRoot(context.worktree) else { return false }
        let wsPrefix = wsReal.hasSuffix("/") ? wsReal : wsReal + "/"

        func isInsideWorkspace(_ raw: String, allowProtectedConfig: Bool) -> Bool {
            let candidate = raw.hasPrefix("/") ? raw : (wsReal as NSString).appendingPathComponent(raw)
            guard let resolved = try? canonicalRealPath(candidate, requireExisting: false) else { return false }
            guard resolved == wsReal || resolved.hasPrefix(wsPrefix) else { return false }
            if !allowProtectedConfig {
                for blocked in protectedWorkspaceSubpaths {
                    if resolved.contains(blocked) { return false }
                }
            }
            return true
        }

        switch request.kind {
        case .read:
            guard !request.paths.isEmpty else { return false }
            return request.paths.allSatisfy { isInsideWorkspace($0, allowProtectedConfig: true) }

        case .write:
            guard !request.paths.isEmpty else { return false }
            return request.paths.allSatisfy { isInsideWorkspace($0, allowProtectedConfig: false) }

        case .shell:
            let cmd = request.command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty, cmd.count <= 512 else { return false }
            if forbiddenShellOperators.contains(where: { cmd.contains($0) }) { return false }
            let words = cmd.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let first = words.first else { return false }
            // Reject inline environment assignments (e.g., `PATH=/tmp git status`) and untrusted paths (`./rg`, `./git`).
            if first.contains("=") { return false }
            guard let binary = trustedReadOnlyBinaryName(
                for: first,
                environmentPath: ProcessInfo.processInfo.environment["PATH"],
                workspaceRealPath: wsReal
            ) else {
                return false
            }

            if binary == "git" {
                var idx = 1
                while idx < words.count {
                    let token = words[idx]
                    if token == "-C", idx + 1 < words.count {
                        guard isInsideWorkspace(words[idx + 1], allowProtectedConfig: true) else { return false }
                        idx += 2
                        continue
                    }
                    if token.hasPrefix("-") {
                        return false
                    }
                    break
                }
                guard idx < words.count else { return false }
                let sub = words[idx]
                guard let allowedFlags = allowedGitFlagsBySubcommand[sub] else { return false }
                var argIdx = idx + 1
                while argIdx < words.count {
                    let arg = words[argIdx]
                    if arg.hasPrefix("-") {
                        // Allow `-n 10` or `-n10` only for `git log`.
                        if sub == "log", (arg == "-n" || arg == "--max-count"), argIdx + 1 < words.count,
                           Int(words[argIdx + 1]) != nil {
                            argIdx += 2
                            continue
                        }
                        if sub == "log", arg.hasPrefix("-n"), Int(arg.dropFirst(2)) != nil {
                            argIdx += 1
                            continue
                        }
                        guard allowedFlags.contains(arg) else { return false }
                        argIdx += 1
                        continue
                    }
                    if arg.contains("..") && arg.contains("/") { return false }
                    if arg.hasPrefix("/") || arg.hasPrefix("~") {
                        guard isInsideWorkspace(arg, allowProtectedConfig: true) else { return false }
                    }
                    argIdx += 1
                }
                return true
            }

            guard let allowedFlags = allowedFlagsByBinary[binary] else { return false }
            var idx = 1
            var endOfOptions = false
            while idx < words.count {
                let arg = words[idx]
                if arg == "--" {
                    endOfOptions = true
                    idx += 1
                    continue
                }
                if !endOfOptions && arg.hasPrefix("-") {
                    // Allow `-n <digits>` or `-c <digits>` for head/tail.
                    if (binary == "head" || binary == "tail"), (arg == "-n" || arg == "-c"),
                       idx + 1 < words.count, Int(words[idx + 1]) != nil {
                        idx += 2
                        continue
                    }
                    guard allowedFlags.contains(arg) else { return false }
                    idx += 1
                    continue
                }
                if arg.hasPrefix("~") || arg.hasPrefix("/") || arg.contains("..") {
                    guard isInsideWorkspace(arg, allowProtectedConfig: true) else { return false }
                }
                idx += 1
            }
            return true

        case .url, .mcp, .other:
            return false
        }
    }

    private static let trustedReadOnlySystemDirs: [String] = [
        "/bin", "/usr/bin", "/opt/homebrew/bin", "/opt/homebrew/Cellar"
    ]

    /// Resolves `rawExecutable` strictly to a canonical trusted system/Homebrew binary.
    /// Rejects relative paths (`./rg`, `./git`), workspace/temp paths, symlinks resolving outside
    /// trusted roots, and any `PATH` containing relative, world-writable, tmp, or workspace-writable
    /// directories or any shadowing executable outside trusted roots ahead of the resolved binary.
    static func trustedReadOnlyBinaryName(
        for rawExecutable: String,
        environmentPath: String?,
        workspaceRealPath: String? = nil,
        trustedDirsOverride: [String]? = nil
    ) -> String? {
        guard !rawExecutable.isEmpty, !rawExecutable.contains("\0") else { return nil }
        let trustedRoots = (trustedDirsOverride ?? trustedReadOnlySystemDirs)
            .compactMap { try? canonicalRealPath($0, requireExisting: true) }
        let wsPrefix = workspaceRealPath.flatMap { try? canonicalRealPath($0, requireExisting: false) }
            .map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let resolvedWorkspace = workspaceRealPath.flatMap { try? canonicalRealPath($0, requireExisting: false) } ?? workspaceRealPath

        func isTrustedFile(_ path: String) -> Bool {
            guard let resolved = try? canonicalRealPath(path, requireExisting: true) else { return false }
            var st = stat()
            guard stat(resolved, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  (st.st_mode & 0o002) == 0 else { return false } // never world-writable
            // Strictly check ONLY the canonical resolved destination (never original symlink path).
            return trustedRoots.contains { root in
                let prefix = root.hasSuffix("/") ? root : root + "/"
                return resolved.hasPrefix(prefix)
            }
        }

        if rawExecutable.contains("/") {
            guard rawExecutable.hasPrefix("/"), isTrustedFile(rawExecutable) else { return nil }
            return (rawExecutable as NSString).lastPathComponent
        }

        // Bare command name: walk the active PATH in order and fail closed if any relative,
        // world-writable, tmp, or workspace directory precedes the binary, or if any non-trusted
        // shadowing binary exists earlier on PATH.
        let pathEntries = (environmentPath ?? "/usr/bin:/bin")
            .split(separator: ":", omittingEmptySubsequences: false)
            .map(String.init)
        for entry in pathEntries {
            guard !entry.isEmpty, entry != ".", entry.hasPrefix("/") else { return nil }
            let resolvedEntry = (try? canonicalRealPath(entry, requireExisting: true)) ?? entry
            if resolvedEntry == "/tmp" || resolvedEntry == "/private/tmp"
                || resolvedEntry.hasPrefix("/tmp/") || resolvedEntry.hasPrefix("/private/tmp/")
                || resolvedEntry.hasPrefix("/var/tmp") || resolvedEntry.hasPrefix("/private/var/tmp") {
                return nil
            }
            if let resolvedWorkspace, let wsPrefix,
               resolvedEntry == resolvedWorkspace || resolvedEntry.hasPrefix(wsPrefix) {
                return nil
            }
            var dirStat = stat()
            if stat(resolvedEntry, &dirStat) == 0, (dirStat.st_mode & 0o002) != 0 {
                return nil
            }
            let candidate = (entry as NSString).appendingPathComponent(rawExecutable)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                guard isTrustedFile(candidate) else { return nil }
                return rawExecutable
            }
        }
        return nil
    }

    /// Detects network-egress intent in shell/URL requests for defense-in-depth in `workspace-write-offline`.
    static func isNetworkEgressRequest(_ request: CantripHomeActionRequest) -> Bool {
        if request.kind == .url { return true }
        guard request.kind == .shell else { return false }
        let networkBinaries: Set<String> = [
            "curl", "wget", "nc", "ncat", "netcat", "telnet", "ssh", "scp", "sftp", "rsync", "ftp", "dig", "nslookup"
        ]
        let lower = request.command.lowercased()
        let tokens = lower.split(whereSeparator: { $0.isWhitespace || ";|&()".contains($0) }).map(String.init)
        for token in tokens {
            let base = (token as NSString).lastPathComponent
            if networkBinaries.contains(base) { return true }
        }
        if lower.contains("git push") || lower.contains("git pull") || lower.contains("git fetch") || lower.contains("git clone") {
            return true
        }
        return false
    }

    // MARK: - EPERM Violation Detection

    static func detectViolation(
        output: String,
        exitCode: Int32,
        mode: WorkspaceSandboxMode,
        operation: String = "command"
    ) -> SandboxViolationRecord? {
        guard mode.isActive, exitCode != 0 else { return nil }
        guard output.localizedCaseInsensitiveContains("Operation not permitted")
            || output.localizedCaseInsensitiveContains("EPERM") else { return nil }
        let firstMatchingLine = output.split(separator: "\n")
            .first(where: { $0.localizedCaseInsensitiveContains("Operation not permitted") || $0.localizedCaseInsensitiveContains("EPERM") })
            .map { String($0.prefix(200)) } ?? "Operation not permitted"
        return SandboxViolationRecord(
            id: UUID(),
            timestamp: Date(),
            mode: mode,
            operation: operation,
            pathSummary: extractPathSummary(from: firstMatchingLine),
            detail: firstMatchingLine,
            blockedByAgentPolicy: false
        )
    }

    private static func extractPathSummary(from line: String) -> String {
        for token in line.split(whereSeparator: { $0.isWhitespace || $0 == ":" || $0 == "'" || $0 == "\"" }) {
            if token.hasPrefix("/") {
                let s = String(token)
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                return s.hasPrefix(home) ? "~" + s.dropFirst(home.count) : s
            }
        }
        return "outside sandbox"
    }

    // MARK: - Helpers

    private static func escapeSBPLString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func escapeSBPLRegex(_ value: String) -> String {
        let meta: Set<Character> = ["\\", ".", "+", "*", "?", "^", "$", "(", ")", "[", "]", "{", "}", "|", "\""]
        var out = ""
        for ch in value {
            if meta.contains(ch) { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private static func orderedUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for value in values where seen.insert(value).inserted {
            result.append(value)
        }
        return result
    }

    /// Resolves versioned active Xcode bundles (e.g. `/Applications/Xcode_26.6.app`, `/Applications/Xcode-beta.app`)
    /// from `DEVELOPER_DIR` and `/var/db/xcode_select_link` for read-only `file-read*` access (`libxcrun.dylib`).
    /// Strict `process-exec` allowlisting uses `verifiedRootOwnedXcodeRoots()` below instead.
    private static func activeXcodeReadRoots() -> [String] {
        var candidates: [String] = []
        if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
            candidates.append(devDir)
        }
        candidates.append("/var/db/xcode_select_link")
        var roots: [String] = []
        for raw in candidates {
            guard let resolved = try? canonicalRealPath(raw, requireExisting: true) else { continue }
            let bundleRoot: String
            if let range = resolved.range(of: ".app/") {
                bundleRoot = String(resolved[..<range.upperBound].dropLast())
            } else {
                bundleRoot = resolved
            }
            if bundleRoot.hasPrefix("/Applications/Xcode"), bundleRoot.hasSuffix(".app") {
                roots.append(bundleRoot)
            }
        }
        return orderedUnique(roots)
    }

    static func verifiedRootOwnedXcodeRoots(
        candidatesOverride: [String]? = nil,
        allowedPrefix: String = "/Applications/Xcode",
        requiredUID: uid_t = 0
    ) -> [String] {
        var candidates: [String]
        if let candidatesOverride {
            candidates = candidatesOverride
        } else {
            candidates = ["/Applications/Xcode.app"]
            if let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !devDir.isEmpty {
                candidates.append(devDir)
            }
            candidates.append("/var/db/xcode_select_link")
        }
        var roots: [String] = []
        for raw in candidates {
            guard let resolved = try? canonicalRealPath(raw, requireExisting: true) else { continue }
            let bundleRoot: String
            if let range = resolved.range(of: ".app/") {
                bundleRoot = String(resolved[..<range.upperBound].dropLast())
            } else {
                bundleRoot = resolved
            }
            guard bundleRoot.hasPrefix(allowedPrefix), bundleRoot.hasSuffix(".app") else { continue }
            var rootStat = stat()
            guard lstat(bundleRoot, &rootStat) == 0,
                  (rootStat.st_mode & S_IFMT) == S_IFDIR,
                  rootStat.st_uid == requiredUID,
                  (rootStat.st_mode & 0o022) == 0 else { continue }
            let devPath = (bundleRoot as NSString).appendingPathComponent("Contents/Developer")
            var devStat = stat()
            guard lstat(devPath, &devStat) == 0,
                  (devStat.st_mode & S_IFMT) == S_IFDIR,
                  devStat.st_uid == requiredUID,
                  (devStat.st_mode & 0o022) == 0 else { continue }
            roots.append(bundleRoot)
        }
        return orderedUnique(roots)
    }

    private struct SyncProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runSync(
        executable: String,
        arguments: [String],
        cwd: String,
        environment: [String: String]
    ) -> SyncProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = environment
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return SyncProcessResult(exitCode: 127, stdout: "", stderr: error.localizedDescription)
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return SyncProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }
}

// MARK: - Digest-Bound Single-Use Escape Hatch Broker

/// Manages explicit one-shot "Run once outside sandbox..." escape requests.
/// Every request is bound to a SHA-256 digest of `(tabID, exact argv, canonical cwd, mode)`,
/// checks `AgentPolicyGate` first (if Agent Policy denies it, NO escape hatch is offered),
/// requires a server-recorded human approval grant (mints an opaque `approvalNonce` ONLY after
/// verified interactive confirmation — never caller-asserted JSON `"confirmed": true`),
/// never creates a reusable approval scope, and executes ONLY that single argv in a separate helper
/// (never relaunching the backend unsandboxed).
final class SandboxEscapeBroker: @unchecked Sendable {
    static let shared = SandboxEscapeBroker()

    struct PendingEscape: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let tabID: UUID
        let argv: [String]
        let canonicalExecutable: String
        let executableSHA256: String
        let executableDevice: UInt64
        let executableInode: UInt64
        let canonicalCwd: String
        let mode: WorkspaceSandboxMode
        let reason: String
        let digest: String
        let policyRequiresApproval: Bool
        let policyNote: String?
        let createdAt: Date
        let expiresAt: Date
    }

    struct ApprovalGrant: Equatable, Sendable {
        let escapeID: UUID
        let approvalNonce: String
        let approvedBy: String
        let approvedAt: Date
    }

    struct ExecutionResult: Codable, Equatable, Sendable {
        let escapeID: UUID
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let durationMS: Int
    }

    private struct StoredEntry {
        let escape: PendingEscape
        var grant: ApprovalGrant?
    }

    private let lock = NSLock()
    private var entries: [UUID: StoredEntry] = [:]

    func propose(
        tabID: UUID,
        argv: [String],
        cwd: String,
        mode: WorkspaceSandboxMode,
        reason: String,
        policy: AgentPolicyDocument? = nil
    ) throws -> PendingEscape {
        guard let executable = argv.first, executable.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: executable) else {
            throw WorkspaceSandboxError(400, "Escape hatch requires an absolute executable path in argv[0].")
        }
        let canonicalExe = try WorkspaceSandbox.canonicalRealPath(executable, requireExisting: true)
        let exeIdentity = try Self.inspectExecutable(at: canonicalExe)
        let canonicalCwd = try WorkspaceSandbox.canonicalRealPath(cwd, requireExisting: true)
        let commandString = argv.joined(separator: " ")
        let actionReq = CantripHomeActionRequest(kind: .shell, command: commandString, cwd: canonicalCwd)
        let context = AgentPolicyContext.current(workdir: canonicalCwd)
        let outcome = AgentPolicyGate.decide(
            actionReq,
            guardrail: nil,
            approval: .ask,
            label: "Sandbox escape",
            workdir: canonicalCwd,
            policy: policy,
            context: context
        )
        var policyRequiresApproval = false
        var policyNote: String?
        switch outcome {
        case .deny(let denyReason, let by):
            throw WorkspaceSandboxError(
                403,
                "Blocked by \(by) — no sandbox escape hatch is permitted: \(denyReason)"
            )
        case .ask(let title, _, _, let source, _):
            policyRequiresApproval = true
            policyNote = "\(source): \(title)"
        case .prompt:
            policyRequiresApproval = true
            policyNote = "Explicit human approval required before running outside Seatbelt sandbox."
        case .allow:
            break
        }
        let digest = Self.computeDigest(
            tabID: tabID,
            argv: argv,
            executableSHA256: exeIdentity.sha256,
            canonicalCwd: canonicalCwd,
            mode: mode
        )
        let now = Date()
        let record = PendingEscape(
            id: UUID(),
            tabID: tabID,
            argv: argv,
            canonicalExecutable: canonicalExe,
            executableSHA256: exeIdentity.sha256,
            executableDevice: exeIdentity.device,
            executableInode: exeIdentity.inode,
            canonicalCwd: canonicalCwd,
            mode: mode,
            reason: String(reason.prefix(240)),
            digest: digest,
            policyRequiresApproval: policyRequiresApproval,
            policyNote: policyNote,
            createdAt: now,
            expiresAt: now.addingTimeInterval(300)
        )
        lock.withLock {
            entries[record.id] = StoredEntry(escape: record, grant: nil)
        }
        return record
    }

    func pendingEscape(id: UUID, tabID: UUID) -> PendingEscape? {
        lock.withLock {
            guard let entry = entries[id], entry.escape.tabID == tabID else { return nil }
            return entry.escape
        }
    }

    /// Records server-side human approval ONLY from a verified interactive confirmation callback
    /// (local Mac alert / interactive session approval card / P-256 signed Watch approval).
    /// Mints an unguessable single-use `approvalNonce` bound to this exact pending escape ID & digest.
    func recordVerifiedHumanApproval(
        id: UUID,
        expectedDigest: String,
        tabID: UUID,
        approvedBy: String
    ) throws -> ApprovalGrant {
        var bytes = [UInt8](repeating: 0, count: 32)
        let rngStatus = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard rngStatus == errSecSuccess else {
            throw WorkspaceSandboxError(500, "Failed to generate cryptographically secure approval nonce (status=\(rngStatus)).")
        }
        let nonce = bytes.map { String(format: "%02x", $0) }.joined()
        return try lock.withLock {
            guard var entry = entries[id] else {
                throw WorkspaceSandboxError(404, "Sandbox escape request not found or already consumed.")
            }
            guard entry.escape.tabID == tabID else {
                throw WorkspaceSandboxError(403, "Sandbox escape request belongs to a different tab.")
            }
            guard entry.escape.digest == expectedDigest else {
                throw WorkspaceSandboxError(409, "Sandbox escape digest mismatch — command parameters changed.")
            }
            guard Date() <= entry.escape.expiresAt else {
                entries.removeValue(forKey: id)
                throw WorkspaceSandboxError(410, "Sandbox escape request expired.")
            }
            guard entry.grant == nil else {
                throw WorkspaceSandboxError(409, "Sandbox escape request was already approved.")
            }
            let grant = ApprovalGrant(
                escapeID: id,
                approvalNonce: nonce,
                approvedBy: approvedBy,
                approvedAt: Date()
            )
            entry.grant = grant
            entries[id] = entry
            return grant
        }
    }

    func executeApproved(
        id: UUID,
        expectedDigest: String,
        approvalNonce: String,
        tabID: UUID,
        policy: AgentPolicyDocument? = nil
    ) throws -> ExecutionResult {
        guard !approvalNonce.isEmpty else {
            throw WorkspaceSandboxError(403, "Server-verified human approval nonce is required.")
        }
        let record: PendingEscape = try lock.withLock {
            guard let entry = entries[id] else {
                throw WorkspaceSandboxError(404, "Sandbox escape request not found or already consumed.")
            }
            guard entry.escape.tabID == tabID else {
                throw WorkspaceSandboxError(403, "Sandbox escape request belongs to a different tab.")
            }
            guard let grant = entry.grant else {
                throw WorkspaceSandboxError(403, "Sandbox escape has not been approved by a human confirmation prompt.")
            }
            guard Self.constantTimeEqual(grant.approvalNonce, approvalNonce) else {
                throw WorkspaceSandboxError(403, "Invalid sandbox escape approval nonce.")
            }
            guard entry.escape.digest == expectedDigest else {
                entries.removeValue(forKey: id)
                throw WorkspaceSandboxError(409, "Sandbox escape digest mismatch — command parameters changed; request denied.")
            }
            guard Date() <= entry.escape.expiresAt else {
                entries.removeValue(forKey: id)
                throw WorkspaceSandboxError(410, "Sandbox escape approval expired. Request a fresh approval.")
            }
            entries.removeValue(forKey: id)
            return entry.escape
        }

        // Re-check Agent Policy at execution time so policy changes cannot be bypassed.
        let actionReq = CantripHomeActionRequest(kind: .shell, command: record.argv.joined(separator: " "), cwd: record.canonicalCwd)
        let recheck = AgentPolicyGate.decide(
            actionReq,
            guardrail: nil,
            approval: .ask,
            label: "Sandbox escape",
            workdir: record.canonicalCwd,
            policy: policy,
            context: AgentPolicyContext.current(workdir: record.canonicalCwd)
        )
        if case .deny(let denyReason, let by) = recheck {
            throw WorkspaceSandboxError(403, "Blocked by \(by) at execution time: \(denyReason)")
        }

        // TOCTOU defense: verify executable bytes & identity right before exec, and stage any
        // non-root-owned executable into a 0500 private immutable copy so it cannot be swapped mid-exec.
        let (execPath, stagedTemp) = try Self.prepareVerifiedExecutable(for: record)
        defer {
            if let stagedTemp { try? FileManager.default.removeItem(at: stagedTemp) }
        }

        let started = Date()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: execPath)
        process.arguments = Array(record.argv.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: record.canonicalCwd)
        let env = WorkspaceSandbox.sanitizedEnvironment(
            from: ProcessInfo.processInfo.environment,
            mode: .workspaceWrite,
            privateTempDir: NSTemporaryDirectory()
        )
        process.environment = env
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let elapsed = max(1, Int(Date().timeIntervalSince(started) * 1000))
        Log.write("sandbox-escape: executed single-use approved escape \(record.id.uuidString.prefix(8)) exit=\(process.terminationStatus) ms=\(elapsed)")
        return ExecutionResult(
            escapeID: record.id,
            exitCode: process.terminationStatus,
            stdout: String(decoding: outData.prefix(32_768), as: UTF8.self),
            stderr: String(decoding: errData.prefix(32_768), as: UTF8.self),
            durationMS: elapsed
        )
    }

    private struct ExecutableIdentity {
        let sha256: String
        let device: UInt64
        let inode: UInt64
        let uid: uid_t
        let mode: mode_t
        let data: Data
    }

    private static func inspectExecutable(at canonicalPath: String) throws -> ExecutableIdentity {
        let fd = open(canonicalPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw WorkspaceSandboxError(400, "Could not open escape executable without following symlinks (errno=\(errno)).")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_mode & 0o111) != 0 else {
            throw WorkspaceSandboxError(400, "Escape target must be a regular executable file.")
        }
        guard st.st_size <= 64 * 1024 * 1024 else {
            throw WorkspaceSandboxError(400, "Escape executable exceeds maximum verifiable size.")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = (try? handle.readToEnd()) ?? Data()
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return ExecutableIdentity(
            sha256: hash,
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: st.st_ino,
            uid: st.st_uid,
            mode: st.st_mode,
            data: bytes
        )
    }

    private static func prepareVerifiedExecutable(for record: PendingEscape) throws -> (String, URL?) {
        let live = try inspectExecutable(at: record.canonicalExecutable)
        guard live.sha256 == record.executableSHA256,
              live.device == record.executableDevice,
              live.inode == record.executableInode else {
            throw WorkspaceSandboxError(
                409,
                "Escape executable changed after approval (TOCTOU hash/inode mismatch); execution refused."
            )
        }
        // Root-owned immutable system binaries under /bin or /usr/bin cannot be modified by user processes
        // and may depend on SIP/dyld trust; execute directly after identity+hash check.
        let isImmutableSystem = live.uid == 0 && (live.mode & 0o022) == 0
            && (record.canonicalExecutable.hasPrefix("/bin/") || record.canonicalExecutable.hasPrefix("/usr/bin/"))
        if isImmutableSystem {
            return (record.canonicalExecutable, nil)
        }
        // Mutable user/workspace executables are copied from the verified bytes into a 0700 dir with 0500 mode.
        let stageDir = CantripPaths.cache("sandbox-escape-stage")
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stageDir.path)
        let stageURL = stageDir.appendingPathComponent("escape-\(record.id.uuidString)")
        let fd = open(stageURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o500)
        guard fd >= 0 else {
            throw WorkspaceSandboxError(500, "Could not stage verified escape executable (errno=\(errno)).")
        }
        let written = live.data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(fd, base, live.data.count)
        }
        let chmodOK = fchmod(fd, 0o500) == 0
        close(fd)
        guard written == live.data.count, chmodOK else {
            try? FileManager.default.removeItem(at: stageURL)
            throw WorkspaceSandboxError(500, "Failed to finalize staged escape executable.")
        }
        return (stageURL.path, stageURL)
    }

    /// Interactive local Mac confirmation dialog for plain bearer escape requests; fails closed headless.
    /// Shows the exact command, canonical working directory, reason, policy note, and executable SHA-256.
    @MainActor
    func confirmLocalPresence(tabTitle: String, pending: PendingEscape) -> Bool {
        guard !HostMode.isHeadless, NSApp != nil else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Run once outside Seatbelt sandbox?"
        let commandLine = pending.argv.joined(separator: " ")
        var infoLines = [
            "Tab: \(tabTitle)",
            "Command: \(commandLine)",
            "Working dir: \(pending.canonicalCwd)",
            "Executable SHA-256: \(pending.executableSHA256.prefix(16))…",
            "Reason: \(pending.reason)"
        ]
        if let policyNote = pending.policyNote {
            infoLines.append("Policy: \(policyNote)")
        }
        infoLines.append("Runs ONLY this single retry outside Seatbelt without changing tab/project sandbox settings, and is recorded in activity.")
        alert.informativeText = infoLines.joined(separator: "\n")
        alert.addButton(withTitle: "Keep Blocked")
        alert.addButton(withTitle: "Run Once Outside Sandbox")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    static func computeDigest(
        tabID: UUID,
        argv: [String],
        executableSHA256: String,
        canonicalCwd: String,
        mode: WorkspaceSandboxMode
    ) -> String {
        var hasher = SHA256()
        func feed(_ s: String) {
            let d = Data(s.utf8)
            var len = UInt64(d.count).bigEndian
            hasher.update(data: Data(bytes: &len, count: MemoryLayout<UInt64>.size))
            hasher.update(data: d)
        }
        feed(tabID.uuidString)
        feed(mode.rawValue)
        feed(canonicalCwd)
        feed(executableSHA256)
        for arg in argv { feed(arg) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Runtime Registry (Per-Tab Live Verification & Violation State)

/// Thread-safe registry tracking each tab's configured sandbox override, verified Seatbelt launch state,
/// active profile digest, and recent kernel EPERM violations across backends and `PersistentShell`.
final class WorkspaceSandboxRuntimeRegistry: @unchecked Sendable {
    static let shared = WorkspaceSandboxRuntimeRegistry()

    struct TabState: Equatable, Sendable {
        var tabOverride: WorkspaceSandboxMode?
        var workdir: String = ""
        var backend: BackendKind? = nil
        var verifiedActive: Bool = false
        var verifiedMode: WorkspaceSandboxMode = .off
        var activeProfileDigest: String?
        var violations: [SandboxViolationRecord] = []
    }

    private let lock = NSLock()
    private var states: [UUID: TabState] = [:]
    private let maxViolationsPerTab = 25

    func syncTab(id: UUID, override: WorkspaceSandboxMode?, workdir: String, backend: BackendKind? = nil) {
        lock.withLock {
            var state = states[id] ?? TabState()
            let changed = state.tabOverride != override || state.workdir != workdir
            state.tabOverride = override
            state.workdir = workdir
            if let backend { state.backend = backend }
            if changed {
                state.verifiedActive = false
                state.verifiedMode = .off
                state.activeProfileDigest = nil
            }
            states[id] = state
        }
    }

    func removeTab(id: UUID) {
        lock.withLock { _ = states.removeValue(forKey: id) }
    }

    func resolution(for tabID: UUID?, workdir: String, policy: AgentPolicyDocument? = nil) -> WorkspaceSandboxResolution {
        let override: WorkspaceSandboxMode? = tabID.flatMap { id in
            lock.withLock { states[id]?.tabOverride }
        }
        return WorkspaceSandbox.resolve(tabOverride: override, workdir: workdir, policy: policy)
    }

    func markVerified(tabID: UUID?, mode: WorkspaceSandboxMode, profileDigest: String?) {
        guard let tabID else { return }
        lock.withLock {
            var state = states[tabID] ?? TabState()
            state.verifiedActive = mode.isActive
            state.verifiedMode = mode
            state.activeProfileDigest = mode.isActive ? profileDigest : nil
            states[tabID] = state
        }
    }

    func isVerifiedActive(tabID: UUID?, matching mode: WorkspaceSandboxMode) -> Bool {
        guard let tabID, mode.isActive else { return false }
        return lock.withLock {
            guard let state = states[tabID] else { return false }
            return state.verifiedActive && state.verifiedMode == mode
        }
    }

    func recordViolation(tabID: UUID?, _ violation: SandboxViolationRecord) {
        guard let tabID else { return }
        lock.withLock {
            var state = states[tabID] ?? TabState()
            state.violations.append(violation)
            if state.violations.count > maxViolationsPerTab {
                state.violations.removeFirst(state.violations.count - maxViolationsPerTab)
            }
            states[tabID] = state
        }
    }

    func state(for tabID: UUID) -> TabState {
        lock.withLock { states[tabID] ?? TabState() }
    }

    func policyContext(for tabID: UUID?, workdir: String, policy: AgentPolicyDocument? = nil) -> AgentPolicyContext {
        var ctx = AgentPolicyContext.current(workdir: workdir)
        let res = resolution(for: tabID, workdir: workdir, policy: policy)
        ctx.sandboxMode = res.effectiveMode
        ctx.sandboxVerified = isVerifiedActive(tabID: tabID, matching: res.effectiveMode)
        return ctx
    }
}
