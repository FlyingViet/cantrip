import Darwin
import Foundation

/// Host-side manager for lazily started, workspace-scoped Language Server Protocol processes.
///
/// Design & safety invariants:
/// - Multiplexes concurrent queries per `(workspaceRoot, projectRoot, serverKind)` via single-flight startup.
/// - All child stdio reads run on one bounded serial `ioQueue` via `DispatchSourceRead` (never blocking
///   `DispatchQueue.global(qos: .userInitiated)`).
/// - Strictly reaps idle servers (bounded `DispatchSourceTimer`, running ONLY while >= 1 server is live),
///   workspace-closed servers, and all live servers on host shutdown.
/// - Strictly enforces `WorkspaceSandbox` workspace root and POSIX `realpath(3)` containment so LSP
///   servers never inspect or return paths outside the owning workspace root.
final class LSPManager: @unchecked Sendable {
    static let shared = LSPManager()

    struct ServerKey: Hashable, Sendable {
        let workspaceRoot: String
        let projectRoot: String
        let kind: LSPServerKind
        /// Isolates Seatbelt security contexts so an Offline or Workspace-Write tab never reuses
        /// an unsandboxed/online LSP process.
        let sandboxMode: WorkspaceSandboxMode
    }

    struct LaunchConfig: Equatable, Sendable {
        let executable: String
        let arguments: [String]
        var extraEnvironment: [String: String] = [:]
    }

    private let managerQueue = DispatchQueue(label: "cantrip.lsp.manager", qos: .utility)
    private let ioQueue = DispatchQueue(label: "cantrip.lsp.io", qos: .utility)
    private let lock = NSLock()

    private var clients: [ServerKey: LSPClient] = [:]
    private var starting: [ServerKey: Task<LSPClient, Error>] = [:]
    private var idleTimer: DispatchSourceTimer?

    let idleTimeout: TimeInterval
    let reapInterval: TimeInterval
    let maxLiveServers: Int
    let requestTimeout: TimeInterval
    let initializeTimeout: TimeInterval
    let resolveLaunch: @Sendable (LSPServerKind) -> LaunchConfig?

    init(
        idleTimeout: TimeInterval = 300,
        reapInterval: TimeInterval = 30,
        maxLiveServers: Int = 8,
        requestTimeout: TimeInterval = 12,
        initializeTimeout: TimeInterval = 15,
        resolveLaunch: (@Sendable (LSPServerKind) -> LaunchConfig?)? = nil
    ) {
        self.idleTimeout = idleTimeout
        self.reapInterval = reapInterval
        self.maxLiveServers = max(1, maxLiveServers)
        self.requestTimeout = requestTimeout
        self.initializeTimeout = initializeTimeout
        self.resolveLaunch = resolveLaunch ?? { Self.defaultResolveLaunch(for: $0) }
    }

    deinit {
        shutdownAll(syncGraceSeconds: 0.2)
    }

    static func defaultResolveLaunch(for kind: LSPServerKind) -> LaunchConfig? {
        guard let executable = trustedExecutablePath(for: kind.binaryName) else {
            return nil
        }
        return LaunchConfig(executable: executable, arguments: kind.defaultArguments)
    }

    /// Resolves `binaryName` ONLY from deterministic trusted system, Xcode, Homebrew, or non-world-writable
    /// user-owned tool directories — NEVER from inherited `PATH`, `/tmp`, or workspace directories
    /// (preventing PATH-shadowing attacks).
    static func trustedExecutablePath(
        for binaryName: String,
        home: String = NSHomeDirectory(),
        systemDirs: [String] = ["/usr/bin", "/opt/homebrew/bin", "/usr/local/bin"],
        userDirs: [String]? = nil
    ) -> String? {
        guard !binaryName.isEmpty, !binaryName.hasPrefix("-"), !binaryName.contains("/"), !binaryName.contains("\0") else {
            return nil
        }
        let myUID = getuid()

        func isSafeExecutable(_ path: String, requireOwnedByRootOrSelf: Bool) -> String? {
            guard FileManager.default.isExecutableFile(atPath: path),
                  let resolved = try? WorkspaceSandbox.canonicalRealPath(path, requireExisting: true) else {
                return nil
            }
            if resolved == "/tmp" || resolved.hasPrefix("/tmp/")
                || resolved == "/private/tmp" || resolved.hasPrefix("/private/tmp/")
                || resolved.hasPrefix("/var/tmp") || resolved.hasPrefix("/private/var/tmp") {
                return nil
            }
            var st = stat()
            guard stat(resolved, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  (st.st_mode & 0o002) == 0 else {
                return nil
            }
            if requireOwnedByRootOrSelf {
                guard st.st_uid == 0 || st.st_uid == myUID else { return nil }
                if st.st_uid == myUID && (st.st_mode & 0o022) != 0 { return nil }
            }
            return resolved
        }

        // 1. Deterministic system & Homebrew roots first.
        for dir in systemDirs {
            let candidate = (dir as NSString).appendingPathComponent(binaryName)
            if let resolved = isSafeExecutable(candidate, requireOwnedByRootOrSelf: false) {
                return resolved
            }
        }

        // 2. User-owned package manager directories (must be owned by current UID and non-group/world-writable).
        let candidateUserDirs: [String]
        if let userDirs {
            candidateUserDirs = userDirs
        } else {
            var dirs = [
                "\(home)/.local/bin",
                "\(home)/.npm-global/bin",
                "\(home)/.volta/bin",
                "\(home)/Library/pnpm",
            ]
            let nvmRoot = "\(home)/.nvm/versions/node"
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: nvmRoot) {
                let sorted = entries.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                dirs.append(contentsOf: sorted.map { "\(nvmRoot)/\($0)/bin" })
            }
            candidateUserDirs = dirs
        }
        for dir in candidateUserDirs {
            guard let resolvedDir = try? WorkspaceSandbox.canonicalRealPath(dir, requireExisting: true) else { continue }
            var dirStat = stat()
            guard stat(resolvedDir, &dirStat) == 0,
                  (dirStat.st_mode & S_IFMT) == S_IFDIR,
                  (dirStat.st_uid == 0 || dirStat.st_uid == myUID),
                  (dirStat.st_mode & 0o022) == 0 else {
                continue
            }
            let candidate = (resolvedDir as NSString).appendingPathComponent(binaryName)
            if let resolved = isSafeExecutable(candidate, requireOwnedByRootOrSelf: true) {
                return resolved
            }
        }
        return nil
    }

    // MARK: - Observability

    var liveServerCount: Int {
        lock.withLock { clients.count }
    }

    var liveServerKeys: [ServerKey] {
        lock.withLock { Array(clients.keys) }
    }

    var livePIDs: [pid_t] {
        lock.withLock { clients.values.map(\.pid).filter { $0 > 0 } }
    }

    // MARK: - Workspace & Path Sandbox Validation

    /// Validates `rawWorkspace` via `WorkspaceSandbox.validatedWorkspaceRoot` (rejecting `/`, `$HOME`,
    /// `/tmp`, system dirs, and broad home folders).
    func validateWorkspace(_ rawWorkspace: String) throws -> String {
        do {
            return try WorkspaceSandbox.validatedWorkspaceRoot(rawWorkspace)
        } catch {
            throw LSPError.workspaceBoundaryViolation(error.localizedDescription)
        }
    }

    /// Resolves `rawPath` (relative to `canonicalWorkspace` or absolute) via POSIX `realpath(3)` and
    /// verifies strict containment inside `canonicalWorkspace` (blocking `..` traversal and symlinks
    /// escaping the workspace).
    func validateFile(_ rawPath: String, withinWorkspace canonicalWorkspace: String) throws -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LSPError.workspaceBoundaryViolation("File path must not be empty.")
        }
        guard !trimmed.contains("\0"), !trimmed.contains("\n"), !trimmed.contains("\r") else {
            throw LSPError.workspaceBoundaryViolation("File path contains forbidden control characters.")
        }
        let candidate: String
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            candidate = trimmed
        } else {
            candidate = (canonicalWorkspace as NSString).appendingPathComponent(trimmed)
        }
        let resolved: String
        do {
            resolved = try WorkspaceSandbox.canonicalRealPath(candidate, requireExisting: true)
        } catch {
            throw LSPError.workspaceBoundaryViolation("Cannot resolve file inside workspace: \(trimmed)")
        }
        let prefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        guard resolved == canonicalWorkspace || resolved.hasPrefix(prefix) else {
            throw LSPError.workspaceBoundaryViolation("Path '\(trimmed)' resolves outside the owning workspace root.")
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), !isDir.boolValue else {
            throw LSPError.workspaceBoundaryViolation("Path '\(trimmed)' is a directory, expected a source file.")
        }
        return resolved
    }

    // MARK: - High-Level 4-Tool Operations

    /// Go-to-definition at 1-based `(line, column)` in `path`.
    func definition(
        workspace: String,
        path: String,
        line: Int,
        column: Int,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async throws -> [LSPLocation] {
        let canonicalWorkspace = try validateWorkspace(workspace)
        let canonicalFile = try validateFile(path, withinWorkspace: canonicalWorkspace)
        let client = try await clientForFile(
            canonicalFile,
            withinWorkspace: canonicalWorkspace,
            sandboxMode: sandboxMode,
            tabID: tabID
        )
        let sync = try client.syncDocument(canonicalPath: canonicalFile)
        let raw = try await client.sendRequest(
            method: "textDocument/definition",
            params: [
                "textDocument": ["uri": sync.uri],
                "position": ["line": max(0, line - 1), "character": max(0, column - 1)],
            ],
            timeout: requestTimeout
        )
        return parseLocations(raw, withinWorkspace: canonicalWorkspace, limit: 25)
    }

    /// Find all references at 1-based `(line, column)` in `path`.
    func references(
        workspace: String,
        path: String,
        line: Int,
        column: Int,
        includeDeclaration: Bool = true,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async throws -> [LSPLocation] {
        let canonicalWorkspace = try validateWorkspace(workspace)
        let canonicalFile = try validateFile(path, withinWorkspace: canonicalWorkspace)
        let client = try await clientForFile(
            canonicalFile,
            withinWorkspace: canonicalWorkspace,
            sandboxMode: sandboxMode,
            tabID: tabID
        )
        let sync = try client.syncDocument(canonicalPath: canonicalFile)
        let raw = try await client.sendRequest(
            method: "textDocument/references",
            params: [
                "textDocument": ["uri": sync.uri],
                "position": ["line": max(0, line - 1), "character": max(0, column - 1)],
                "context": ["includeDeclaration": includeDeclaration],
            ],
            timeout: requestTimeout
        )
        return parseLocations(raw, withinWorkspace: canonicalWorkspace, limit: 50)
    }

    /// Lists document symbols when `path` is given, or searches workspace symbols when `query` is given.
    func symbols(
        workspace: String,
        path: String? = nil,
        query: String? = nil,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async throws -> [LSPSymbol] {
        let canonicalWorkspace = try validateWorkspace(workspace)
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let canonicalFile = try validateFile(path, withinWorkspace: canonicalWorkspace)
            let client = try await clientForFile(
                canonicalFile,
                withinWorkspace: canonicalWorkspace,
                sandboxMode: sandboxMode,
                tabID: tabID
            )
            let sync = try client.syncDocument(canonicalPath: canonicalFile)
            let raw = try await client.sendRequest(
                method: "textDocument/documentSymbol",
                params: ["textDocument": ["uri": sync.uri]],
                timeout: requestTimeout
            )
            var parsed = parseDocumentSymbols(raw, canonicalFile: canonicalFile, withinWorkspace: canonicalWorkspace)
            if let filter = query?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty {
                parsed = parsed.filter {
                    $0.name.localizedCaseInsensitiveContains(filter)
                        || ($0.containerName?.localizedCaseInsensitiveContains(filter) ?? false)
                }
            }
            return Array(parsed.prefix(80))
        }

        let needle = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !needle.isEmpty else {
            throw LSPError.protocolError("symbols requires either `path` (for file outline) or `query` (for workspace symbol search).")
        }
        let projects = LSPServerKind.detectWorkspaceProjects(in: canonicalWorkspace)
        guard !projects.isEmpty else {
            throw LSPError.missingProjectMetadata(
                server: .sourcekit,
                workspace: canonicalWorkspace,
                expected: ["Package.swift", "compile_commands.json", "tsconfig.json", "pyproject.toml"]
            )
        }
        var results: [LSPSymbol] = []
        var lastError: Error?
        var anyStarted = false
        for (kind, projectRoot) in projects {
            guard resolveLaunch(kind) != nil else { continue }
            do {
                let client = try await ensureClient(
                    ServerKey(
                        workspaceRoot: canonicalWorkspace,
                        projectRoot: projectRoot,
                        kind: kind,
                        sandboxMode: sandboxMode
                    ),
                    tabID: tabID
                )
                anyStarted = true
                let raw = try await client.sendRequest(
                    method: "workspace/symbol",
                    params: ["query": needle],
                    timeout: requestTimeout
                )
                results.append(contentsOf: parseWorkspaceSymbols(raw, withinWorkspace: canonicalWorkspace))
            } catch {
                lastError = error
            }
        }
        if !anyStarted {
            if let lastError { throw lastError }
            let missing = projects[0].kind
            throw LSPError.binaryNotInstalled(server: missing, binary: missing.binaryName)
        }
        return Array(results.prefix(50))
    }

    /// Fetches diagnostics for one `path`, or aggregates cached diagnostics across live servers in `workspace`.
    func diagnostics(
        workspace: String,
        path: String? = nil,
        waitSeconds: TimeInterval = 2.5,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async throws -> [LSPDiagnostic] {
        let canonicalWorkspace = try validateWorkspace(workspace)
        if let path, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let canonicalFile = try validateFile(path, withinWorkspace: canonicalWorkspace)
            let client = try await clientForFile(
                canonicalFile,
                withinWorkspace: canonicalWorkspace,
                sandboxMode: sandboxMode,
                tabID: tabID
            )
            return try await client.fetchDiagnostics(forCanonicalPath: canonicalFile, waitSeconds: waitSeconds)
        }
        let workspaceClients = lock.withLock {
            clients.filter { $0.key.workspaceRoot == canonicalWorkspace && $0.key.sandboxMode == sandboxMode }.map(\.value)
        }
        return workspaceClients.flatMap { $0.cachedDiagnostics() }
    }

    /// Lightweight, strictly bounded post-edit diagnostics across recently modified files in `workspace`.
    /// Silently skips unsupported files, repos without project metadata, and uninstalled server binaries,
    /// returning `nil` when clean (0 errors/warnings).
    func postEditDiagnostics(
        workspace: String,
        modifiedPaths: [String],
        waitSeconds: TimeInterval = 1.5,
        maxFiles: Int = 3,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async -> String? {
        guard !modifiedPaths.isEmpty,
              let canonicalWorkspace = try? validateWorkspace(workspace) else {
            return nil
        }

        var canonicalFiles: [String] = []
        var seen = Set<String>()
        for raw in modifiedPaths {
            guard let resolved = try? validateFile(raw, withinWorkspace: canonicalWorkspace),
                  seen.insert(resolved).inserted,
                  let kind = LSPServerKind.kind(forFilePath: resolved),
                  kind.findProjectRoot(forFile: resolved, withinWorkspace: canonicalWorkspace) != nil,
                  resolveLaunch(kind) != nil else {
                continue
            }
            canonicalFiles.append(resolved)
            if canonicalFiles.count >= maxFiles { break }
        }
        guard !canonicalFiles.isEmpty else { return nil }

        var collected: [LSPDiagnostic] = []
        for file in canonicalFiles {
            guard !Task.isCancelled else { break }
            do {
                let client = try await clientForFile(
                    file,
                    withinWorkspace: canonicalWorkspace,
                    sandboxMode: sandboxMode,
                    tabID: tabID
                )
                let diags = try await client.fetchDiagnostics(forCanonicalPath: file, waitSeconds: waitSeconds)
                collected.append(contentsOf: diags)
            } catch {
                // Advisory post-edit feedback never fails or stalls a turn.
                Log.write("lsp: post-edit diagnostic skipped for \((file as NSString).lastPathComponent): \(error.localizedDescription)")
            }
        }
        return LSPDiagnosticCompactor.compact(collected, options: LSPDiagnosticCompactor.postEditOptions)
    }

    // MARK: - Pool Management & Lifecycle Reaping

    func clientForFile(
        _ canonicalFile: String,
        withinWorkspace canonicalWorkspace: String,
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil
    ) async throws -> LSPClient {
        guard let kind = LSPServerKind.kind(forFilePath: canonicalFile) else {
            throw LSPError.unsupportedFileType(canonicalFile)
        }
        guard let projectRoot = kind.findProjectRoot(forFile: canonicalFile, withinWorkspace: canonicalWorkspace) else {
            throw LSPError.missingProjectMetadata(
                server: kind,
                workspace: canonicalWorkspace,
                expected: kind.metadataMarkers
            )
        }
        let key = ServerKey(
            workspaceRoot: canonicalWorkspace,
            projectRoot: projectRoot,
            kind: kind,
            sandboxMode: sandboxMode
        )
        return try await ensureClient(key, tabID: tabID)
    }

    func ensureClient(_ key: ServerKey, tabID: UUID? = nil) async throws -> LSPClient {
        // Fast path: reuse healthy live client or coalesce onto in-flight startup Task.
        enum Lookup {
            case ready(LSPClient)
            case starting(Task<LSPClient, Error>)
            case start(Task<LSPClient, Error>)
        }

        let lookup: Lookup = lock.withLock {
            if let existing = clients[key], existing.isAlive {
                return .ready(existing)
            }
            if let existing = clients.removeValue(forKey: key) {
                existing.shutdown(graceSeconds: 0.2)
            }
            if let inflight = starting[key] {
                return .starting(inflight)
            }
            let task = Task<LSPClient, Error> { [weak self] in
                guard let self else { throw LSPError.serverUnavailable("LSPManager deallocated.") }
                return try await self.launchClient(for: key, tabID: tabID)
            }
            starting[key] = task
            return .start(task)
        }

        switch lookup {
        case .ready(let client):
            return client
        case .starting(let task), .start(let task):
            return try await task.value
        }
    }

    private func launchClient(for key: ServerKey, tabID: UUID?) async throws -> LSPClient {
        defer {
            lock.withLock { _ = starting.removeValue(forKey: key) }
        }
        guard let launch = resolveLaunch(key.kind) else {
            throw LSPError.binaryNotInstalled(server: key.kind, binary: key.kind.binaryName)
        }

        let client = LSPClient(
            kind: key.kind,
            workspaceRoot: key.workspaceRoot,
            projectRoot: key.projectRoot,
            executablePath: launch.executable,
            arguments: launch.arguments,
            extraEnvironment: launch.extraEnvironment,
            sandboxMode: key.sandboxMode,
            tabID: tabID,
            ioQueue: ioQueue
        )
        client.onExit = { [weak self] exited, status in
            self?.handleClientExit(key: key, client: exited, status: status)
        }

        try await client.start(initializeTimeout: initializeTimeout)

        let evicted: LSPClient? = lock.withLock {
            var toEvict: LSPClient?
            if clients.count >= maxLiveServers,
               let victim = clients
                .filter({ $0.value.activitySnapshot.inFlight == 0 })
                .min(by: { $0.value.activitySnapshot.lastActivity < $1.value.activitySnapshot.lastActivity }) {
                toEvict = clients.removeValue(forKey: victim.key)
            }
            clients[key] = client
            ensureIdleTimerLocked()
            return toEvict
        }
        evicted?.shutdown(graceSeconds: 0.5)
        Log.write("lsp: started \(key.kind.rawValue) (pid \(client.pid)) for \(key.projectRoot)")
        return client
    }

    private func handleClientExit(key: ServerKey, client: LSPClient, status: Int32) {
        let removed: Bool = lock.withLock {
            guard clients[key] === client else { return false }
            clients.removeValue(forKey: key)
            if clients.isEmpty { cancelIdleTimerLocked() }
            return true
        }
        if removed {
            Log.write("lsp: \(key.kind.rawValue) exited (status \(status)) for \(key.projectRoot)")
        }
    }

    /// Reaps every LSP server owned by `rawWorkdir` when no remaining open tab uses that workspace.
    func workspaceClosed(_ rawWorkdir: String, remainingOpenWorkdirs: [String] = []) {
        guard let closedRoot = try? WorkspaceSandbox.canonicalRealPath(rawWorkdir, requireExisting: false) else {
            return
        }
        let openRoots = Set(remainingOpenWorkdirs.compactMap {
            try? WorkspaceSandbox.canonicalRealPath($0, requireExisting: false)
        })
        guard !openRoots.contains(closedRoot) else { return }

        let closedPrefix = closedRoot.hasSuffix("/") ? closedRoot : closedRoot + "/"
        let targets: [(ServerKey, LSPClient)] = lock.withLock {
            var removed: [(ServerKey, LSPClient)] = []
            for (key, client) in clients where key.workspaceRoot == closedRoot || key.workspaceRoot.hasPrefix(closedPrefix) {
                removed.append((key, client))
            }
            for (key, _) in removed {
                clients.removeValue(forKey: key)
            }
            for (key, task) in starting where key.workspaceRoot == closedRoot || key.workspaceRoot.hasPrefix(closedPrefix) {
                task.cancel()
                starting.removeValue(forKey: key)
            }
            if clients.isEmpty { cancelIdleTimerLocked() }
            return removed
        }
        for (key, client) in targets {
            Log.write("lsp: reaping \(key.kind.rawValue) (pid \(client.pid)) on workspace close \(closedRoot)")
            client.shutdown(graceSeconds: 0.5)
        }
    }

    /// Reaps any live LSP server with zero in-flight requests idle longer than `idleTimeout`.
    @discardableResult
    func reapIdleServers(now: Date = Date()) -> Int {
        let expired: [(ServerKey, LSPClient)] = lock.withLock {
            var list: [(ServerKey, LSPClient)] = []
            for (key, client) in clients {
                let snap = client.activitySnapshot
                if snap.closed || (snap.inFlight == 0 && now.timeIntervalSince(snap.lastActivity) >= idleTimeout) {
                    list.append((key, client))
                }
            }
            for (key, _) in list {
                clients.removeValue(forKey: key)
            }
            if clients.isEmpty { cancelIdleTimerLocked() }
            return list
        }
        for (key, client) in expired {
            Log.write("lsp: reaping idle \(key.kind.rawValue) (pid \(client.pid)) for \(key.projectRoot)")
            client.shutdown(graceSeconds: 0.5)
        }
        return expired.count
    }

    /// Synchronously stops and reaps every live LSP child process on host exit/restart.
    func shutdownAll(syncGraceSeconds: TimeInterval = 0.4) {
        let (active, inflight) = lock.withLock { () -> ([LSPClient], [Task<LSPClient, Error>]) in
            cancelIdleTimerLocked()
            let active = Array(clients.values)
            clients.removeAll()
            let inflight = Array(starting.values)
            starting.removeAll()
            return (active, inflight)
        }
        for task in inflight { task.cancel() }
        for client in active {
            client.terminateSynchronously(graceSeconds: syncGraceSeconds)
        }
    }

    private func ensureIdleTimerLocked() {
        guard idleTimer == nil, idleTimeout > 0, reapInterval > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: managerQueue)
        let intervalMs = max(50, Int((reapInterval * 1000).rounded()))
        timer.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(min(500, intervalMs / 2))
        )
        timer.setEventHandler { [weak self] in
            self?.reapIdleServers()
        }
        idleTimer = timer
        timer.resume()
    }

    private func cancelIdleTimerLocked() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    // MARK: - LSP Payload Parsers (Workspace-Filtered)

    private func parseLocations(
        _ raw: Any,
        withinWorkspace canonicalWorkspace: String,
        limit: Int
    ) -> [LSPLocation] {
        let dicts: [[String: Any]]
        if let single = raw as? [String: Any] {
            dicts = [single]
        } else if let list = raw as? [[String: Any]] {
            dicts = list
        } else {
            return []
        }

        let wsPrefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        var seen = Set<String>()
        var out: [LSPLocation] = []

        for item in dicts {
            // Support both LSP Location (`uri`, `range`) and LocationLink (`targetUri`, `targetSelectionRange`/`targetRange`).
            guard let uri = (item["uri"] as? String) ?? (item["targetUri"] as? String),
                  let range = (item["range"] as? [String: Any])
                    ?? (item["targetSelectionRange"] as? [String: Any])
                    ?? (item["targetRange"] as? [String: Any]),
                  let rawPath = LSPURI.filePath(fromURI: uri),
                  let resolved = try? WorkspaceSandbox.canonicalRealPath(rawPath, requireExisting: true),
                  resolved == canonicalWorkspace || resolved.hasPrefix(wsPrefix) else {
                continue
            }
            let start = range["start"] as? [String: Any]
            let end = range["end"] as? [String: Any]
            let line = max(1, (start?["line"] as? Int ?? 0) + 1)
            let col = max(1, (start?["character"] as? Int ?? 0) + 1)
            let endLine = max(line, (end?["line"] as? Int ?? (line - 1)) + 1)
            let endCol = max(1, (end?["character"] as? Int ?? (col - 1)) + 1)
            let rel = LSPURI.relativePath(resolved, in: canonicalWorkspace)
            let key = "\(rel):\(line):\(col)"
            guard seen.insert(key).inserted else { continue }
            let preview = LSPURI.sourceLinePreview(atPath: resolved, line: line)
            out.append(LSPLocation(
                relativePath: rel,
                absolutePath: resolved,
                line: line,
                column: col,
                endLine: endLine,
                endColumn: endCol,
                preview: preview
            ))
            if out.count >= limit { break }
        }
        return out
    }

    private func parseDocumentSymbols(
        _ raw: Any,
        canonicalFile: String,
        withinWorkspace canonicalWorkspace: String
    ) -> [LSPSymbol] {
        guard let items = raw as? [[String: Any]] else { return [] }
        let rel = LSPURI.relativePath(canonicalFile, in: canonicalWorkspace)
        var out: [LSPSymbol] = []

        func walkDocumentSymbol(_ dict: [String: Any], parent: String?) {
            guard let name = dict["name"] as? String, !name.isEmpty else { return }
            let kindName = LSPURI.symbolKindName(dict["kind"] as? Int ?? 0)
            let range = (dict["selectionRange"] as? [String: Any])
                ?? (dict["range"] as? [String: Any])
                ?? ((dict["location"] as? [String: Any])?["range"] as? [String: Any])
            let start = range?["start"] as? [String: Any]
            let line = max(1, (start?["line"] as? Int ?? 0) + 1)
            let col = max(1, (start?["character"] as? Int ?? 0) + 1)
            let container = (dict["containerName"] as? String) ?? parent
            let detail = dict["detail"] as? String
            out.append(LSPSymbol(
                name: name,
                kindName: kindName,
                containerName: container,
                relativePath: rel,
                absolutePath: canonicalFile,
                line: line,
                column: col,
                detail: detail
            ))
            if let children = dict["children"] as? [[String: Any]] {
                let nextParent = container.flatMap { $0.isEmpty ? nil : "\($0).\(name)" } ?? name
                for child in children {
                    walkDocumentSymbol(child, parent: nextParent)
                }
            }
        }

        for item in items {
            walkDocumentSymbol(item, parent: nil)
        }
        return out
    }

    private func parseWorkspaceSymbols(
        _ raw: Any,
        withinWorkspace canonicalWorkspace: String
    ) -> [LSPSymbol] {
        guard let items = raw as? [[String: Any]] else { return [] }
        let wsPrefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        var out: [LSPSymbol] = []
        for item in items {
            guard let name = item["name"] as? String, !name.isEmpty,
                  let location = item["location"] as? [String: Any],
                  let uri = location["uri"] as? String,
                  let rawPath = LSPURI.filePath(fromURI: uri),
                  let resolved = try? WorkspaceSandbox.canonicalRealPath(rawPath, requireExisting: true),
                  resolved == canonicalWorkspace || resolved.hasPrefix(wsPrefix) else {
                continue
            }
            let start = (location["range"] as? [String: Any])?["start"] as? [String: Any]
            let line = max(1, (start?["line"] as? Int ?? 0) + 1)
            let col = max(1, (start?["character"] as? Int ?? 0) + 1)
            let rel = LSPURI.relativePath(resolved, in: canonicalWorkspace)
            out.append(LSPSymbol(
                name: name,
                kindName: LSPURI.symbolKindName(item["kind"] as? Int ?? 0),
                containerName: item["containerName"] as? String,
                relativePath: rel,
                absolutePath: resolved,
                line: line,
                column: col,
                detail: nil
            ))
        }
        return out
    }
}
