import CryptoKit
import Foundation

// MARK: - Cantrip Hooks Schema (Host-Owned, Backend-Agnostic)

/// Lifecycle events fired identically by the Cantrip host across every backend
/// (Copilot, Claude Code, Codex, Antigravity, OpenAI-compatible, and Private Local).
enum CantripHookEvent: String, Codable, CaseIterable, Equatable, Sendable {
    case turnStart = "TurnStart"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case stop = "Stop"
    case preMerge = "PreMerge"
    case onApproval = "OnApproval"
    case onDone = "OnDone"
    case onFailure = "OnFailure"

    /// Whether the event is fire-and-forget async (never blocks the agent turn).
    var isAsyncEvent: Bool {
        switch self {
        case .onApproval, .onDone, .onFailure: return true
        case .turnStart, .preToolUse, .postToolUse, .stop, .preMerge: return false
        }
    }

    var defaultTimeoutSeconds: Int {
        switch self {
        case .stop, .preMerge: return 30
        case .turnStart, .preToolUse, .postToolUse, .onApproval, .onDone, .onFailure: return 10
        }
    }

    var defaultOnError: CantripHookErrorPolicy {
        switch self {
        case .preToolUse, .stop, .preMerge: return .failClosed
        case .turnStart, .postToolUse, .onApproval, .onDone, .onFailure: return .failOpen
        }
    }
}

/// How a hook runs when its event + matcher match.
enum CantripHookActionKind: String, Codable, CaseIterable, Equatable, Sendable {
    /// Runs an executable with JSON stdin; parses JSON stdout `{decision, reason, additionalContext, updatedInput}`.
    /// Non-zero exit blocks with stderr fed back to the agent (subject to `onError`).
    case command
    /// Injects deterministic context or lint feedback (static `text` or command stdout) without pausing for approval.
    case inject
    /// Fire-and-forget async side effect (webhook POST or local command) that never blocks agent turns.
    case notify
}

/// Failure handling if a hook script crashes, times out, or returns malformed JSON.
enum CantripHookErrorPolicy: String, Codable, Equatable, Sendable {
    /// Block the tool call / stop / merge with an actionable diagnostic (recommended for security & release gates).
    case failClosed = "failClosed"
    /// Log a warning and allow execution to continue so advisory hooks can never brick agent work.
    case failOpen = "failOpen"
}

/// Decision emitted by a synchronous `PreToolUse`, `Stop`, or `PreMerge` command hook.
enum CantripHookDecision: String, Codable, Equatable, Sendable {
    case allow
    case block
    case ask
    case modifyInput = "modifyInput"
}

/// Scope where a hook is defined.
enum CantripHookScope: String, Codable, Equatable, Sendable {
    case global
    case repo
}

/// Filter determining whether a hook fires for a given event payload.
struct CantripHookMatcher: Codable, Equatable, Sendable {
    /// Backend names (`copilot`, `claudeCode`, `codex`, `antigravity`, `localModel`, `privateLocal`, or `*`).
    var backends: [String]?
    /// Tab kinds (`regular`, `home`, `familiar`, `child`, `background`, `specialist`, or `*`).
    var tabKinds: [String]?
    /// Tool names or action kinds (`shell`, `bash`, `mcp`, `write`, `edit`, `read`, `mcp__server__*`, or `*`).
    var tools: [String]?
    /// Case-insensitive regex or substring patterns matched against shell command text.
    var commandPatterns: [String]?
    /// Project directory names or path prefixes.
    var projects: [String]?

    func matches(_ payload: CantripHookPayload) -> Bool {
        if let backends, !backends.isEmpty {
            let normalized = payload.backend.lowercased()
            let hit = backends.contains { pat in
                let p = pat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return p == "*" || p == normalized || normalized.contains(p)
            }
            if !hit { return false }
        }
        if let tabKinds, !tabKinds.isEmpty {
            let normalized = payload.tabKind.lowercased()
            let hit = tabKinds.contains { pat in
                let p = pat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return p == "*" || p == normalized
            }
            if !hit { return false }
        }
        if let tools, !tools.isEmpty {
            let candidates = [payload.tool, payload.toolKind]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
            let hit = tools.contains { raw in
                let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if p == "*" { return true }
                return candidates.contains { Self.globMatch(pattern: p, text: $0) }
            }
            if !hit { return false }
        }
        if let commandPatterns, !commandPatterns.isEmpty {
            let cmd = payload.command ?? ""
            guard !cmd.isEmpty else { return false }
            let hit = commandPatterns.contains { raw in
                let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !p.isEmpty else { return false }
                if let rx = try? NSRegularExpression(pattern: p, options: [.caseInsensitive]) {
                    return rx.firstMatch(in: cmd, range: NSRange(cmd.startIndex..., in: cmd)) != nil
                }
                return cmd.localizedCaseInsensitiveContains(p)
            }
            if !hit { return false }
        }
        if let projects, !projects.isEmpty {
            let workdir = URL(fileURLWithPath: payload.workdir).standardizedFileURL.resolvingSymlinksInPath().path
            let proj = payload.project.lowercased()
            let hit = projects.contains { raw in
                let p = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if p == "*" { return true }
                let expanded = NSString(string: p).expandingTildeInPath
                if expanded.hasPrefix("/") {
                    let canonical = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
                    return workdir == canonical || workdir.hasPrefix(canonical + "/")
                }
                return proj == p.lowercased() || workdir.lowercased().hasSuffix("/" + p.lowercased())
            }
            if !hit { return false }
        }
        return true
    }

    static func globMatch(pattern: String, text: String) -> Bool {
        if pattern == text { return true }
        if !pattern.contains("*") { return text == pattern }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: #"\*"#, with: ".*")
        guard let rx = try? NSRegularExpression(pattern: "^\(escaped)$", options: [.caseInsensitive]) else {
            return false
        }
        return rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

/// One configured hook in global `~/Library/Application Support/Cantrip/hooks.json`
/// or per-repo `.cantrip/hooks.json`.
struct CantripHookDefinition: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var description: String?
    var enabled: Bool
    var events: [CantripHookEvent]
    var action: CantripHookActionKind
    var matcher: CantripHookMatcher?
    /// Absolute executable or repo-relative `./script` path (for `command`, optional for `inject`/`notify`).
    var command: String?
    var arguments: [String]?
    /// Declarative text injected by `inject` hooks when `command` is omitted.
    var text: String?
    /// HTTPS or loopback HTTP webhook URL for `notify` hooks.
    var url: String?
    /// Bounded timeout in seconds (clamped to `1...60`).
    var timeoutSeconds: Int?
    /// Explicit error policy (`failClosed` for security/release gates, `failOpen` for advisory/notify).
    var onError: CantripHookErrorPolicy?
    /// Optional async flag for `PostToolUse` command/notify hooks so they never stall turns.
    var async: Bool?
    /// Optional label for audit cards & logs.
    var category: String?

    static let minimumTimeoutSeconds = 1
    static let maximumTimeoutSeconds = 60

    func effectiveTimeout(for event: CantripHookEvent) -> Int {
        min(max(timeoutSeconds ?? event.defaultTimeoutSeconds, Self.minimumTimeoutSeconds), Self.maximumTimeoutSeconds)
    }

    func effectiveOnError(for event: CantripHookEvent) -> CantripHookErrorPolicy {
        if action == .notify || event.isAsyncEvent { return .failOpen }
        if action == .inject { return onError ?? .failOpen }
        return onError ?? event.defaultOnError
    }

    func isAsync(for event: CantripHookEvent) -> Bool {
        event.isAsyncEvent || action == .notify || (event == .postToolUse && async == true)
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, description, enabled, events, action, matcher, command, arguments, text, url, timeoutSeconds, onError, async, category
    }

    init(
        id: String,
        name: String,
        description: String? = nil,
        enabled: Bool = true,
        events: [CantripHookEvent],
        action: CantripHookActionKind,
        matcher: CantripHookMatcher? = nil,
        command: String? = nil,
        arguments: [String]? = nil,
        text: String? = nil,
        url: String? = nil,
        timeoutSeconds: Int? = nil,
        onError: CantripHookErrorPolicy? = nil,
        async: Bool? = nil,
        category: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.enabled = enabled
        self.events = events
        self.action = action
        self.matcher = matcher
        self.command = command
        self.arguments = arguments
        self.text = text
        self.url = url
        self.timeoutSeconds = timeoutSeconds
        self.onError = onError
        self.async = async
        self.category = category
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        description = try c.decodeIfPresent(String.self, forKey: .description)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        events = try c.decode([CantripHookEvent].self, forKey: .events)
        action = try c.decodeIfPresent(CantripHookActionKind.self, forKey: .action) ?? .command
        matcher = try c.decodeIfPresent(CantripHookMatcher.self, forKey: .matcher)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        arguments = try c.decodeIfPresent([String].self, forKey: .arguments)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds)
        onError = try c.decodeIfPresent(CantripHookErrorPolicy.self, forKey: .onError)
        async = try c.decodeIfPresent(Bool.self, forKey: .async)
        category = try c.decodeIfPresent(String.self, forKey: .category)
    }
}

/// Top-level JSON document in `~/Library/Application Support/Cantrip/hooks.json` or `.cantrip/hooks.json`.
struct CantripHooksDocument: Codable, Equatable, Sendable {
    var version: Int
    var revision: Int
    var enabled: Bool
    var hooks: [CantripHookDefinition]

    static let empty = CantripHooksDocument(version: 1, revision: 1, enabled: true, hooks: [])

    private enum CodingKeys: String, CodingKey {
        case version, revision, enabled, hooks
    }

    init(version: Int = 1, revision: Int = 1, enabled: Bool = true, hooks: [CantripHookDefinition] = []) {
        self.version = version
        self.revision = revision
        self.enabled = enabled
        self.hooks = hooks
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 1
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        hooks = try c.decodeIfPresent([CantripHookDefinition].self, forKey: .hooks) ?? []
    }
}

// MARK: - Stdin Payload & Stdout Response Contract

/// JSON written to a command hook's stdin (and POSTed to `notify` webhooks).
struct CantripHookPayload: Codable, Equatable, Sendable {
    var tabID: String
    var project: String
    var workdir: String
    var backend: String
    var tabKind: String
    var event: String
    var tool: String?
    var toolKind: String?
    var command: String?
    var args: [String: String]?
    var files: [String]?
    var exitCode: Int?
    var summary: String?
    var error: String?
    var promptPreview: String?
    var decision: String?
    var decidedBy: String?
}

/// JSON parsed from a command hook's stdout.
struct CantripHookCommandOutput: Codable, Equatable, Sendable {
    var decision: CantripHookDecision?
    var reason: String?
    var additionalContext: String?
    var updatedInput: [String: String]?
    /// Shorthand for shell tool command rewrite (`updatedInput["command"]`).
    var updatedCommand: String?
}

// MARK: - Hash-Pinned Per-Repo Trust

/// Persisted trust approval for one repository's `.cantrip/hooks.json` (+ all referenced repo-local scripts).
struct CantripHookRepoTrust: Codable, Equatable, Identifiable, Sendable {
    var id: String { repoPath }
    let repoPath: String
    /// Composite SHA-256 of `.cantrip/hooks.json` and every repo-relative script it references.
    let approvedSHA256: String
    let hookCount: Int
    let approvedAt: Date
    let approvedBy: String
    /// Per-hook disabled overrides stored locally without mutating the repo's `.cantrip/hooks.json`.
    var disabledHookIDs: [String]

    init(
        repoPath: String,
        approvedSHA256: String,
        hookCount: Int,
        approvedAt: Date,
        approvedBy: String,
        disabledHookIDs: [String] = []
    ) {
        self.repoPath = repoPath
        self.approvedSHA256 = approvedSHA256
        self.hookCount = hookCount
        self.approvedAt = approvedAt
        self.approvedBy = approvedBy
        self.disabledHookIDs = disabledHookIDs
    }
}

/// Summary of a discovered `.cantrip/hooks.json` awaiting approval or re-approval (hash changed).
struct CantripPendingRepoHookTrust: Codable, Equatable, Identifiable, Sendable {
    var id: String { repoPath }
    let repoPath: String
    let repoName: String
    let currentSHA256: String
    let previousSHA256: String?
    let hookIDs: [String]
    let hookSummaries: [String]
    let reason: String
    let discoveredAt: Date
}

/// One fire-history entry persisted in `~/.cache/Cantrip/hooks-log.json` (ring buffer, scrubbed).
struct CantripHookFireRecord: Codable, Equatable, Identifiable, Sendable {
    enum Outcome: String, Codable, Equatable, Sendable {
        case pass
        case block
        case ask
        case modify
        case inject
        case notify
        case error
        case skippedUntrusted
    }

    let id: UUID
    let timestamp: Date
    let hookID: String
    let hookName: String
    let scope: CantripHookScope
    let event: String
    let backend: String
    let tabID: String
    let tabKind: String
    let project: String
    let tool: String?
    let outcome: Outcome
    let reason: String?
    let durationMs: Int
}

// MARK: - Store & Repo Trust Manager

/// Thread-safe store managing global `~/Library/Application Support/Cantrip/hooks.json`,
/// hash-pinned repo trust (`hooks-trust.json`), pending trust discoveries, and fire-history logs.
final class CantripHooksStore: @unchecked Sendable {
    static let shared = CantripHooksStore()
    static let maximumConfigBytes = 65_536
    static let maximumLogEntries = 200
    static let repoConfigRelativePath = ".cantrip/hooks.json"

    let globalFileURL: URL
    let trustFileURL: URL
    let logFileURL: URL

    private let lock = NSLock()
    private var cachedGlobal: CantripHooksDocument = .empty
    private var cachedGlobalMTime: Date?
    private var _loadError: String?
    private var trustRecords: [String: CantripHookRepoTrust] = [:]
    private var pendingTrusts: [String: CantripPendingRepoHookTrust] = [:]
    private var fireLog: [CantripHookFireRecord] = []

    static var defaultAppSupportDir: URL {
        if let xctestHome = CantripPaths.xctestHomeDirectory {
            return xctestHome.appendingPathComponent("Library/Application Support/Cantrip", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cantrip", isDirectory: true)
    }

    init(
        globalFileURL: URL? = nil,
        trustFileURL: URL? = nil,
        logFileURL: URL? = nil
    ) {
        let appDir = Self.defaultAppSupportDir
        self.globalFileURL = globalFileURL ?? appDir.appendingPathComponent("hooks.json")
        self.trustFileURL = trustFileURL ?? appDir.appendingPathComponent("hooks-trust.json")
        self.logFileURL = logFileURL ?? CantripPaths.cache("hooks-log.json")
        reloadLocked()
        loadTrustLocked()
        loadLogLocked()
    }

    var loadError: String? { lock.withLock { _loadError } }
    var globalFileExists: Bool { FileManager.default.fileExists(atPath: globalFileURL.path) }

    func currentGlobal() -> CantripHooksDocument {
        lock.withLock {
            reloadIfChangedLocked()
            return cachedGlobal
        }
    }

    func reload() -> CantripHooksDocument {
        lock.withLock {
            cachedGlobalMTime = nil
            reloadLocked()
            loadTrustLocked()
            loadLogLocked()
            return cachedGlobal
        }
    }

    func saveGlobal(_ mutate: (inout CantripHooksDocument) throws -> Void) throws -> CantripHooksDocument {
        try lock.withLock {
            reloadIfChangedLocked()
            var next = cachedGlobal
            try mutate(&next)
            try Self.validateDocument(next)
            next.revision = max(cachedGlobal.revision + 1, 1)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(next)
            try PrivateFile.write(data, to: globalFileURL)
            cachedGlobal = next
            cachedGlobalMTime = Self.fileMTime(globalFileURL)
            _loadError = nil
            return next
        }
    }

    func setGlobalHookEnabled(id: String, enabled: Bool) throws -> CantripHooksDocument {
        try saveGlobal { doc in
            guard let idx = doc.hooks.firstIndex(where: { $0.id == id }) else {
                throw CantripHomeError(404, "Hook '\(id)' not found in global hooks.json.")
            }
            doc.hooks[idx].enabled = enabled
        }
    }

    func setRepoHookEnabled(repoPath: String, hookID: String, enabled: Bool) throws -> CantripHookRepoTrust {
        let canonical = Self.canonicalPath(repoPath)
        return try lock.withLock {
            guard var entry = trustRecords[canonical] else {
                throw CantripHomeError(404, "Repository '\(canonical)' has no trusted hooks entry.")
            }
            if enabled {
                entry.disabledHookIDs.removeAll { $0 == hookID }
            } else if !entry.disabledHookIDs.contains(hookID) {
                entry.disabledHookIDs.append(hookID)
            }
            trustRecords[canonical] = entry
            try persistTrustLocked()
            return entry
        }
    }

    // MARK: - Hash-Pinned Per-Repo Inspection & Trust Approval

    enum RepoInspectionResult {
        case none
        case trusted(repoRoot: String, document: CantripHooksDocument, digest: String, disabledIDs: Set<String>)
        case untrusted(CantripPendingRepoHookTrust)
        case invalid(repoRoot: String, reason: String)
    }

    /// Inspects `<repoRoot>/.cantrip/hooks.json` (climbing to git repo root when `workdir` is a subdir).
    /// Always fails closed if `.cantrip/hooks.json` is unapproved, modified since approval, escapes
    /// the repo via symlink, or exceeds size limits.
    func inspectRepoHooks(forWorkdir workdir: String, baseCommit: String? = nil) -> RepoInspectionResult {
        guard !workdir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .none }
        let repoRoot = Self.resolveRepoRoot(for: workdir)
        let configPath = (repoRoot as NSString).appendingPathComponent(Self.repoConfigRelativePath)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if let baseCommit, !baseCommit.isEmpty {
            let existsInBase = Self.fileExistsInBaseCommit(
                relativePath: Self.repoConfigRelativePath,
                repoRoot: repoRoot,
                baseCommit: baseCommit
            )
            if existsInBase && !(fm.fileExists(atPath: configPath, isDirectory: &isDir) && !isDir.boolValue) {
                return .invalid(
                    repoRoot: repoRoot,
                    reason: "Child branch removed .cantrip/hooks.json relative to base commit; manual review required."
                )
            }
        }
        guard fm.fileExists(atPath: configPath, isDirectory: &isDir), !isDir.boolValue else {
            return .none
        }

        let canonicalConfig = Self.canonicalPath(configPath)
        guard PreMergeGateLoader.isContained(canonicalConfig, within: repoRoot) else {
            return .invalid(repoRoot: repoRoot, reason: ".cantrip/hooks.json cannot symlink outside the repository.")
        }
        guard let attrs = try? fm.attributesOfItem(atPath: canonicalConfig),
              let size = attrs[.size] as? Int, size <= Self.maximumConfigBytes else {
            return .invalid(repoRoot: repoRoot, reason: ".cantrip/hooks.json exceeds \(Self.maximumConfigBytes) bytes.")
        }
        guard let configData = try? Data(contentsOf: URL(fileURLWithPath: canonicalConfig)) else {
            return .invalid(repoRoot: repoRoot, reason: "Could not read .cantrip/hooks.json.")
        }
        let doc: CantripHooksDocument
        do {
            doc = try JSONDecoder().decode(CantripHooksDocument.self, from: configData)
            try Self.validateDocument(doc, scope: .repo)
        } catch {
            return .invalid(repoRoot: repoRoot, reason: "Invalid .cantrip/hooks.json: \(error.localizedDescription)")
        }

        // Compute composite SHA-256 pinning BOTH `.cantrip/hooks.json` AND every repo-relative
        // script or script-argument file referenced by its hooks so editing any script invalidates trust!
        let compositeDigest: String
        do {
            compositeDigest = try Self.computeRepoTrustDigest(
                configData: configData,
                document: doc,
                repoRoot: repoRoot,
                baseCommit: baseCommit
            )
        } catch let err as CantripHomeError {
            return .invalid(repoRoot: repoRoot, reason: err.message)
        } catch {
            return .invalid(repoRoot: repoRoot, reason: error.localizedDescription)
        }

        // Key trust records by the primary repository root (resolving child git worktrees back
        // to their parent checkout so trusted repo hooks apply to child tabs too).
        let trustKeyRoot = Self.resolveTrustKeyRoot(forRepoRoot: repoRoot)

        return lock.withLock {
            if let existing = trustRecords[trustKeyRoot], existing.approvedSHA256 == compositeDigest {
                pendingTrusts.removeValue(forKey: trustKeyRoot)
                return .trusted(
                    repoRoot: repoRoot,
                    document: doc,
                    digest: compositeDigest,
                    disabledIDs: Set(existing.disabledHookIDs)
                )
            }
            let prev = trustRecords[trustKeyRoot]?.approvedSHA256
            let reason = prev == nil
                ? "Repository hooks in .cantrip/hooks.json have not been trust-approved yet."
                : "Repository hooks changed since approval (expected \(prev!.prefix(12)), found \(compositeDigest.prefix(12))); re-approval required."
            let pending = CantripPendingRepoHookTrust(
                repoPath: trustKeyRoot,
                repoName: URL(fileURLWithPath: trustKeyRoot).lastPathComponent,
                currentSHA256: compositeDigest,
                previousSHA256: prev,
                hookIDs: doc.hooks.map(\.id),
                hookSummaries: doc.hooks.map { Self.transparentHookSummary($0) },
                reason: reason,
                discoveredAt: Date()
            )
            pendingTrusts[trustKeyRoot] = pending
            return .untrusted(pending)
        }
    }

    private static func transparentHookSummary(_ hook: CantripHookDefinition) -> String {
        let events = hook.events.map(\.rawValue).joined(separator: ",")
        let target: String
        if let cmd = hook.command, !cmd.isEmpty {
            let args = (hook.arguments ?? []).joined(separator: " ")
            target = args.isEmpty ? cmd : "\(cmd) \(args)"
        } else if let url = hook.url, !url.isEmpty {
            target = "webhook: \(url)"
        } else if let text = hook.text, !text.isEmpty {
            target = "inject: \(String(text.prefix(80)))"
        } else {
            target = hook.action.rawValue
        }
        return "\(hook.id) [\(events) · \(hook.action.rawValue)] -> \(target)"
    }

    /// Explicitly approves a repository's `.cantrip/hooks.json`. When `expectedSHA256` is provided
    /// (always sent by remote UI clients), refuses approval if the file changed on disk (TOCTOU guard).
    @discardableResult
    func approveRepoTrust(
        repoPath: String,
        expectedSHA256: String? = nil,
        approvedBy: String
    ) throws -> CantripHookRepoTrust {
        let canonical = Self.resolveRepoRoot(for: repoPath)
        let inspection = inspectRepoHooks(forWorkdir: canonical)
        let currentDigest: String
        let hookCount: Int
        switch inspection {
        case .trusted(_, let doc, let digest, _):
            currentDigest = digest
            hookCount = doc.hooks.count
        case .untrusted(let pending):
            currentDigest = pending.currentSHA256
            hookCount = pending.hookIDs.count
        case .none:
            throw CantripHomeError(404, "No .cantrip/hooks.json found in '\(canonical)'.")
        case .invalid(_, let reason):
            throw CantripHomeError(400, reason)
        }
        if let expectedSHA256, !expectedSHA256.isEmpty, expectedSHA256 != currentDigest {
            throw CantripHomeError(
                409,
                "Repository .cantrip/hooks.json changed before approval (expected \(expectedSHA256.prefix(12)), now \(currentDigest.prefix(12))). Reload and inspect again."
            )
        }
        return try lock.withLock {
            let previousDisabled = trustRecords[canonical]?.disabledHookIDs ?? []
            let entry = CantripHookRepoTrust(
                repoPath: canonical,
                approvedSHA256: currentDigest,
                hookCount: hookCount,
                approvedAt: Date(),
                approvedBy: approvedBy,
                disabledHookIDs: previousDisabled
            )
            trustRecords[canonical] = entry
            pendingTrusts.removeValue(forKey: canonical)
            try persistTrustLocked()
            return entry
        }
    }

    func revokeRepoTrust(repoPath: String) throws {
        let canonical = Self.resolveRepoRoot(for: repoPath)
        try lock.withLock {
            trustRecords.removeValue(forKey: canonical)
            try persistTrustLocked()
        }
        _ = inspectRepoHooks(forWorkdir: canonical)
    }

    func trustedRepos() -> [CantripHookRepoTrust] {
        lock.withLock { trustRecords.values.sorted { $0.repoPath < $1.repoPath } }
    }

    func pendingRepoTrusts() -> [CantripPendingRepoHookTrust] {
        lock.withLock { pendingTrusts.values.sorted { $0.repoPath < $1.repoPath } }
    }

    // MARK: - Fire History Log

    func appendLog(_ record: CantripHookFireRecord) {
        lock.withLock {
            fireLog.append(record)
            if fireLog.count > Self.maximumLogEntries {
                fireLog = Array(fireLog.suffix(Self.maximumLogEntries))
            }
            persistLogLocked()
        }
        if self === CantripHooksStore.shared {
            let caught = (record.outcome == .block || record.outcome == .ask || record.outcome == .modify)
            let passed = (record.outcome == .pass || record.outcome == .inject || record.outcome == .notify)
            HarnessTelemetryStore.shared.recordHook(
                hookID: record.hookID,
                scope: record.scope,
                event: record.event,
                passed: passed,
                caught: caught,
                durationMS: record.durationMs,
                timestamp: record.timestamp
            )
        }
    }

    func recentLogs(limit: Int = 50, hookID: String? = nil) -> [CantripHookFireRecord] {
        lock.withLock {
            let filtered = hookID.map { id in fireLog.filter { $0.hookID == id } } ?? fireLog
            return Array(filtered.suffix(min(max(limit, 1), Self.maximumLogEntries)).reversed())
        }
    }

    func clearLogs() {
        lock.withLock {
            fireLog.removeAll()
            persistLogLocked()
        }
    }

    // MARK: - Validation & Composite Digest

    static func validateDocument(_ doc: CantripHooksDocument, scope: CantripHookScope = .global) throws {
        var seen = Set<String>()
        guard doc.hooks.count <= 64 else {
            throw CantripHomeError(400, "hooks.json cannot define more than 64 hooks.")
        }
        for hook in doc.hooks {
            let id = hook.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id.count <= 64, seen.insert(id).inserted else {
                throw CantripHomeError(400, "Each hook needs a unique id (1-64 chars).")
            }
            guard !hook.events.isEmpty else {
                throw CantripHomeError(400, "Hook '\(id)' must subscribe to at least one event.")
            }
            switch hook.action {
            case .command:
                guard let cmd = hook.command?.trimmingCharacters(in: .whitespacesAndNewlines), !cmd.isEmpty else {
                    throw CantripHomeError(400, "Command hook '\(id)' requires a command path.")
                }
            case .inject:
                let hasText = hook.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                let hasCmd = hook.command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                guard hasText || hasCmd else {
                    throw CantripHomeError(400, "Inject hook '\(id)' requires static text or a command.")
                }
            case .notify:
                let hasURL = hook.url?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                let hasCmd = hook.command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                guard hasURL || hasCmd else {
                    throw CantripHomeError(400, "Notify hook '\(id)' requires a webhook url or command.")
                }
                if let url = hook.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try validateWebhookURL(url, allowLoopback: scope == .global)
                }
            }
        }
    }

    /// Validates webhook URLs: rejects credentials/userinfo, blocks RFC1918/CGNAT/link-local/metadata
    /// addresses (SSRF protection), and restricts loopback HTTP strictly to global user hooks.
    @discardableResult
    static func validateWebhookURL(_ raw: String, allowLoopback: Bool = true) throws -> URL {
        guard let comps = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let url = comps.url,
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty else {
            throw CantripHomeError(400, "Invalid notify webhook URL.")
        }
        guard comps.user == nil, comps.password == nil else {
            throw CantripHomeError(403, "Notify webhook URLs cannot contain embedded credentials.")
        }
        let isLoopbackHost = (host == "127.0.0.1" || host == "localhost" || host == "::1")
        if isLoopbackHost {
            guard allowLoopback, scheme == "http" || scheme == "https" else {
                throw CantripHomeError(403, "Repo hooks cannot target loopback localhost endpoints.")
            }
            return url
        }
        guard scheme == "https" else {
            throw CantripHomeError(403, "Notify webhooks must use HTTPS (or loopback http://127.0.0.1 for global hooks).")
        }
        guard !isBlockedPrivateOrMetadataHost(host) else {
            throw CantripHomeError(403, "Notify webhook host '\(host)' targets a private, tailnet, or metadata address.")
        }
        return url
    }

    static func isBlockedPrivateOrMetadataHost(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasSuffix(".local") || lower.hasSuffix(".internal") || lower.hasSuffix(".ts.net") {
            return true
        }
        if lower == "0.0.0.0" || lower == "::" || lower.hasPrefix("fe80:") || lower.hasPrefix("fc") || lower.hasPrefix("fd") {
            return true
        }
        let octets = lower.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) {
            let a = octets[0], b = octets[1]
            if a == 10 || a == 127 || a == 0 { return true }
            if a == 169 && b == 254 { return true } // link-local / cloud metadata
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 100 && (64...127).contains(b) { return true } // CGNAT / Tailscale
        }
        return false
    }

    static func computeRepoTrustDigest(
        configData: Data,
        document: CantripHooksDocument,
        repoRoot: String,
        baseCommit: String?
    ) throws -> String {
        var hasher = SHA256()
        hasher.update(data: Data("cantrip-hooks-v1\n".utf8))
        hasher.update(data: configData)

        if let baseCommit, !baseCommit.isEmpty {
            try assertFileMatchesBaseCommit(
                relativePath: repoConfigRelativePath,
                repoRoot: repoRoot,
                baseCommit: baseCommit,
                diskData: configData
            )
        }

        // Hash BOTH repo-relative hook scripts AND any repo-relative file paths passed in arguments
        // so modifying a script or helper file invalidates trust and fails closed until re-approved.
        var relativeFiles = Set<String>()
        for hook in document.hooks {
            if let rawCmd = hook.command?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCmd.isEmpty {
                if !rawCmd.hasPrefix("/") && !rawCmd.hasPrefix("~") {
                    let resolved = try PreMergeGateLoader.resolveRepoScript(rawCmd, worktreeRoot: repoRoot)
                    relativeFiles.insert(String(resolved.dropFirst(repoRoot.count + 1)))
                }
            }
            for arg in hook.arguments ?? [] {
                guard !arg.contains("\0") else {
                    throw CantripHomeError(400, "Repo hook argument contains invalid NUL byte.")
                }
                if arg.hasPrefix("./") || (!arg.hasPrefix("-") && !arg.hasPrefix("/") && !arg.hasPrefix("~") && arg.contains("/")) {
                    let candidate = URL(fileURLWithPath: arg, relativeTo: URL(fileURLWithPath: repoRoot))
                        .standardizedFileURL.resolvingSymlinksInPath().path
                    if PreMergeGateLoader.isContained(candidate, within: repoRoot),
                       FileManager.default.fileExists(atPath: candidate) {
                        var isDir: ObjCBool = false
                        if FileManager.default.fileExists(atPath: candidate, isDirectory: &isDir), !isDir.boolValue {
                            relativeFiles.insert(String(candidate.dropFirst(repoRoot.count + 1)))
                        }
                    }
                }
            }
        }
        for rel in relativeFiles.sorted() {
            let full = (repoRoot as NSString).appendingPathComponent(rel)
            guard let scriptData = try? Data(contentsOf: URL(fileURLWithPath: full)) else {
                throw CantripHomeError(400, "Referenced hook file '\(rel)' could not be read.")
            }
            if let baseCommit, !baseCommit.isEmpty {
                try assertFileMatchesBaseCommit(
                    relativePath: rel,
                    repoRoot: repoRoot,
                    baseCommit: baseCommit,
                    diskData: scriptData
                )
            }
            hasher.update(data: Data("\nfile:\(rel)\n".utf8))
            hasher.update(data: scriptData)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func fileExistsInBaseCommit(
        relativePath: String,
        repoRoot: String,
        baseCommit: String
    ) -> Bool {
        let gitCat = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", repoRoot, "cat-file", "-e", "\(baseCommit):\(relativePath)"],
            environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
            errorOutput: .discard,
            timeout: 5,
            outputLimit: 1_024
        )
        return gitCat?.succeeded == true
    }

    private static func assertFileMatchesBaseCommit(
        relativePath: String,
        repoRoot: String,
        baseCommit: String,
        diskData: Data
    ) throws {
        let gitShow = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", repoRoot, "show", "\(baseCommit):\(relativePath)"],
            environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
            errorOutput: .discard,
            timeout: 5,
            outputLimit: 512_000
        )
        guard gitShow?.succeeded == true, let baseData = gitShow?.output, baseData == diskData else {
            throw CantripHomeError(
                403,
                "Child branch modified '\(relativePath)' relative to base commit; manual review required."
            )
        }
    }

    static func canonicalPath(_ raw: String) -> String {
        let expanded = NSString(string: raw).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Resolves the git repository root for `workdir`, stopping cleanly at `$HOME` and never
    /// climbing into shared `/tmp`, `/private/tmp`, `/var`, or `/`.
    static func resolveRepoRoot(for workdir: String) -> String {
        let canonical = canonicalPath(workdir)
        let forbidden: Set<String> = ["/", "/tmp", "/private", "/private/tmp", "/var", "/private/var"]
        let home = canonicalPath(FileManager.default.homeDirectoryForCurrentUser.path)
        let fm = FileManager.default
        var current = URL(fileURLWithPath: canonical)
        for _ in 0..<12 {
            let p = current.path
            if forbidden.contains(p) { break }
            let gitEntry = current.appendingPathComponent(".git").path
            if fm.fileExists(atPath: gitEntry) { return p }
            if p == home { break }
            let parent = current.deletingLastPathComponent()
            if parent.path == p { break }
            current = parent
        }
        return canonical
    }

    /// Maps a child git worktree (`.git` file containing `gitdir: .../.git/worktrees/<name>`)
    /// back to its parent repository root so repo-hook trust applies seamlessly to child tabs.
    static func resolveTrustKeyRoot(forRepoRoot repoRoot: String) -> String {
        let gitPath = (repoRoot as NSString).appendingPathComponent(".git")
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDir), !isDir.boolValue,
              let text = try? String(contentsOfFile: gitPath, encoding: .utf8) else {
            return repoRoot
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("gitdir:") else { return repoRoot }
        let rawDir = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        let gitDir = rawDir.hasPrefix("/")
            ? canonicalPath(rawDir)
            : URL(fileURLWithPath: rawDir, relativeTo: URL(fileURLWithPath: repoRoot)).standardizedFileURL.resolvingSymlinksInPath().path
        if let range = gitDir.range(of: "/.git/worktrees/") {
            let parentRoot = String(gitDir[..<range.lowerBound])
            if FileManager.default.fileExists(atPath: parentRoot) {
                return parentRoot
            }
        }
        return repoRoot
    }

    // MARK: - Private Persistence Helpers

    private func reloadIfChangedLocked() {
        let mtime = Self.fileMTime(globalFileURL)
        if mtime != cachedGlobalMTime {
            reloadLocked()
        }
    }

    private func reloadLocked() {
        cachedGlobalMTime = Self.fileMTime(globalFileURL)
        guard FileManager.default.fileExists(atPath: globalFileURL.path) else {
            cachedGlobal = .empty
            _loadError = nil
            return
        }
        do {
            let data = try Data(contentsOf: globalFileURL)
            guard data.count <= Self.maximumConfigBytes else {
                _loadError = "hooks.json exceeds \(Self.maximumConfigBytes) bytes."
                return
            }
            let doc = try JSONDecoder().decode(CantripHooksDocument.self, from: data)
            try Self.validateDocument(doc)
            cachedGlobal = doc
            _loadError = nil
        } catch {
            _loadError = "Could not load hooks.json: \(error.localizedDescription)"
            Log.write("hooks: \(_loadError ?? "")")
        }
    }

    private func loadTrustLocked() {
        guard let saved = try? PrivateFile.read([CantripHookRepoTrust].self, from: trustFileURL) else {
            trustRecords = [:]
            return
        }
        trustRecords = Dictionary(uniqueKeysWithValues: saved.map { ($0.repoPath, $0) })
    }

    private func persistTrustLocked() throws {
        let list = trustRecords.values.sorted { $0.repoPath < $1.repoPath }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try PrivateFile.write(try encoder.encode(list), to: trustFileURL)
    }

    private func loadLogLocked() {
        fireLog = (try? PrivateFile.read([CantripHookFireRecord].self, from: logFileURL)) ?? []
    }

    private func persistLogLocked() {
        try? PrivateFile.write(fireLog, to: logFileURL)
    }

    private static func fileMTime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}
