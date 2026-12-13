import CryptoKit
import Foundation

/// Lightweight automatic post-edit LSP diagnostic collector shared across Cantrip hooks and backends.
///
/// Extracts edited source file paths from tool calls, enforces coding-tab and workspace boundaries,
/// deduplicates rapid repeated checks on identical file bytes, and returns a compact error/warning
/// summary (or `nil` when clean, unsupported, missing metadata, or server binary is not installed).
final class LSPPostEditDiagnostics: @unchecked Sendable {
    static let shared = LSPPostEditDiagnostics()

    private static let editToolNames: Set<String> = [
        "edit", "edit_file", "create", "create_file", "write", "write_file", "write_to_file",
        "replace_file_content", "multi_replace_file_content", "apply_patch",
        "multiedit", "notebookedit", "notebook_edit", "patch", "str_replace_editor",
    ]

    private static let allowedCodingTabKinds: Set<String> = [
        "regular", "child",
    ]

    private struct CacheEntry {
        let contentHash: Data
        let report: String?
        let recordedAt: Date
    }

    private let lock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private let cacheTTL: TimeInterval
    /// Injectable file reader for deterministic unit tests proving zero pre-authorization reads.
    var readFileData: @Sendable (String) -> Data?

    init(
        cacheTTL: TimeInterval = 5.0,
        readFileData: @escaping @Sendable (String) -> Data? = {
            try? Data(contentsOf: URL(fileURLWithPath: $0), options: [.mappedIfSafe])
        }
    ) {
        self.cacheTTL = cacheTTL
        self.readFileData = readFileData
    }

    static func isEligibleTabKind(_ tabKind: String) -> Bool {
        allowedCodingTabKinds.contains(tabKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func isEditToolName(_ toolName: String) -> Bool {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if editToolNames.contains(lower) { return true }
        if lower.hasPrefix("mcp__") { return false }
        return lower.contains("edit") || lower.contains("write") || lower.contains("patch")
            || lower == "create"
    }

    /// Extracts candidate edited file paths from explicit `files` lists or raw tool arguments.
    static func extractEditedPaths(
        tool: String,
        files: [String]? = nil,
        arguments: [String: Any]? = nil
    ) -> [String] {
        var candidates: [String] = []
        if let files {
            candidates.append(contentsOf: files)
        }
        if let arguments, isEditToolName(tool) {
            for key in ["path", "file_path", "filePath", "target_file", "TargetFile", "filename", "file"] {
                if let p = arguments[key] as? String, !p.isEmpty {
                    candidates.append(p)
                }
            }
            if let edits = arguments["edits"] as? [[String: Any]] {
                for edit in edits {
                    for key in ["path", "file_path", "filePath"] {
                        if let p = edit[key] as? String, !p.isEmpty {
                            candidates.append(p)
                        }
                    }
                }
            }
            if let patch = arguments["patch"] as? String ?? arguments["input"] as? String {
                candidates.append(contentsOf: parsePatchPaths(patch))
            }
        }
        var seen = Set<String>()
        return candidates.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            return trimmed
        }
    }

    /// Extracts supported source file paths that appear alongside write/edit operators in a shell command.
    static func extractShellModifiedSourcePaths(command: String) -> [String] {
        let lower = command.lowercased()
        let writeHints = [">", "tee ", "sed -i", "perl -i", "apply_patch", "mv ", "cp "]
        guard writeHints.contains(where: { lower.contains($0) }) else { return [] }
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`;|&()<>"))
        var out: [String] = []
        var seen = Set<String>()
        for rawToken in command.components(separatedBy: delimiters) {
            let token = rawToken.trimmingCharacters(in: CharacterSet(charactersIn: ".,:"))
            guard !token.isEmpty, !token.hasPrefix("-"),
                  LSPServerKind.kind(forFilePath: token) != nil,
                  seen.insert(token).inserted else { continue }
            out.append(token)
        }
        return out
    }

    /// Parses `*** Update File: <path>` / `*** Add File: <path>` / `+++ b/<path>` patch headers.
    static func parsePatchPaths(_ patch: String) -> [String] {
        var out: [String] = []
        for rawLine in patch.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            for prefix in ["*** Update File: ", "*** Add File: "] where line.hasPrefix(prefix) {
                let p = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if !p.isEmpty { out.append(p) }
            }
            if line.hasPrefix("+++ b/") {
                let p = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if !p.isEmpty && p != "/dev/null" { out.append(p) }
            }
        }
        return out
    }

    /// Collects compacted post-edit LSP diagnostics asynchronously (zero thread blocking).
    /// Returns `nil` when clean, ineligible tab, unsupported file, missing metadata, or uninstalled server.
    func collect(
        workspace: String,
        tabKind: String,
        tool: String,
        files: [String]? = nil,
        arguments: [String: Any]? = nil,
        tabID: UUID? = nil,
        sandboxMode: WorkspaceSandboxMode? = nil,
        approval: CantripHomeApproval? = nil,
        policy: AgentPolicyDocument? = nil,
        manager: LSPManager = .shared,
        waitSeconds: TimeInterval = 1.5,
        skipRecentDuplicate: Bool = false
    ) async -> String? {
        guard LSPBridge.isEnabled, Self.isEligibleTabKind(tabKind) else { return nil }
        let edited = Self.extractEditedPaths(tool: tool, files: files, arguments: arguments)
        guard !edited.isEmpty else { return nil }
        guard let canonicalWorkspace = try? manager.validateWorkspace(workspace) else { return nil }
        let effectiveSandbox = sandboxMode
            ?? WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: canonicalWorkspace).effectiveMode
        let effectiveApproval: CantripHomeApproval = approval
            ?? LSPMCPHost.onMain { AppSettings.shared.allowActions ? .automatic : .ask }

        // 1. Resolve supported in-workspace file paths WITHOUT reading any file bytes yet.
        var candidatePaths: [String] = []
        var seenPaths = Set<String>()
        for raw in edited {
            guard let canonical = try? manager.validateFile(raw, withinWorkspace: canonicalWorkspace),
                  seenPaths.insert(canonical).inserted,
                  LSPServerKind.kind(forFilePath: canonical) != nil else {
                continue
            }
            candidatePaths.append(canonical)
            if candidatePaths.count >= 3 { break }
        }
        guard !candidatePaths.isEmpty else { return nil }

        // 2. Enforce BOTH `.mcp` capability AND `.read` path policy BEFORE reading or hashing any file bytes.
        guard LSPMCPHost.policyRefusal(
            tool: LSPBridge.diagnosticsTool,
            paths: candidatePaths,
            workspace: canonicalWorkspace,
            tabID: tabID,
            approval: effectiveApproval,
            policy: policy
        ) == nil else {
            return nil
        }

        // 3. Only after policy authorizes both MCP + file reads, hash authorized files for dedupe.
        var toInspect: [(path: String, hash: Data)] = []
        let now = Date()
        for canonical in candidatePaths {
            guard let data = readFileData(canonical),
                  data.count <= 4 * 1024 * 1024 else {
                continue
            }
            let hash = Data(SHA256.hash(data: data))
            let cacheKey = "\(effectiveSandbox.rawValue):\(canonical)"
            if skipRecentDuplicate, let cached = recentEntry(for: cacheKey, hash: hash, now: now) {
                // Already collected for these exact bytes (e.g. by backend PostToolUse hook).
                _ = cached
                continue
            }
            toInspect.append((canonical, hash))
        }
        guard !toInspect.isEmpty else { return nil }

        // If all files hit the short cache with identical bytes and skipRecentDuplicate is false, reuse cache.
        if !skipRecentDuplicate, toInspect.count == 1,
           let cached = recentEntry(for: "\(effectiveSandbox.rawValue):\(toInspect[0].path)", hash: toInspect[0].hash, now: now) {
            return cached.report
        }

        let summary = await manager.postEditDiagnostics(
            workspace: canonicalWorkspace,
            modifiedPaths: toInspect.map(\.path),
            waitSeconds: waitSeconds,
            sandboxMode: effectiveSandbox,
            tabID: tabID
        )
        let formatted = summary.map { "LSP diagnostics after edit:\n\($0)" }
        let stamped = Date()
        lock.withLock {
            for item in toInspect {
                cache["\(effectiveSandbox.rawValue):\(item.path)"] = CacheEntry(contentHash: item.hash, report: formatted, recordedAt: stamped)
            }
            if cache.count > 128 {
                cache = cache.filter { stamped.timeIntervalSince($0.value.recordedAt) <= cacheTTL }
            }
        }
        return formatted
    }

    func resetCache() {
        lock.withLock { cache.removeAll() }
    }

    private func recentEntry(for canonicalPath: String, hash: Data, now: Date) -> CacheEntry? {
        lock.withLock {
            guard let entry = cache[canonicalPath],
                  entry.contentHash == hash,
                  now.timeIntervalSince(entry.recordedAt) <= cacheTTL else {
                return nil
            }
            return entry
        }
    }
}
