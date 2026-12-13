import Darwin
import Foundation

// MARK: - Checkpoint & Diff Wire Models

struct TurnCheckpointFileChange: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case added
        case modified
        case deleted
        case renamed
    }

    let path: String
    var oldPath: String? = nil
    let status: Status
    let additions: Int
    let deletions: Int
    var isBinary: Bool = false

    var json: [String: Any] {
        var obj: [String: Any] = [
            "path": path,
            "status": status.rawValue,
            "additions": additions,
            "deletions": deletions,
            "isBinary": isBinary,
        ]
        if let oldPath, !oldPath.isEmpty { obj["oldPath"] = oldPath }
        return obj
    }
}

/// Compact summary attached to `ChatMessage.checkpoint` and serialized on message snapshots so
/// clients draw the `K files · +N −M` pill with zero extra round trips.
struct TurnCheckpointSummary: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case turn
        case revert
    }

    let checkpointID: UUID
    let fileCount: Int
    let additions: Int
    let deletions: Int
    var kind: Kind = .turn
    var parentCheckpointID: UUID? = nil
    var files: [TurnCheckpointFileChange] = []
    var createdAt: Date = Date()

    var json: [String: Any] {
        var obj: [String: Any] = [
            "checkpointID": checkpointID.uuidString,
            "fileCount": fileCount,
            "additions": additions,
            "deletions": deletions,
            "kind": kind.rawValue,
            "files": files.map(\.json),
            "createdAt": createdAt.timeIntervalSince1970,
        ]
        if let parentCheckpointID { obj["parentCheckpointID"] = parentCheckpointID.uuidString }
        return obj
    }
}

/// Full checkpoint record persisted in SQLite `turn_checkpoints` and pinned under hidden git refs
/// `refs/cantrip/checkpoints/{tabUUID}/{checkpointUUID}/{before,after}`.
struct TurnCheckpointRecord: Codable, Equatable, Sendable {
    let id: UUID
    let sessionID: UUID
    let messageID: UUID
    let repoRoot: String
    let beforeTree: String
    let afterTree: String
    let fileCount: Int
    let additions: Int
    let deletions: Int
    let kind: TurnCheckpointSummary.Kind
    let parentCheckpointID: UUID?
    let files: [TurnCheckpointFileChange]
    let createdAt: Date

    var summary: TurnCheckpointSummary {
        TurnCheckpointSummary(
            checkpointID: id,
            fileCount: fileCount,
            additions: additions,
            deletions: deletions,
            kind: kind,
            parentCheckpointID: parentCheckpointID,
            files: files,
            createdAt: createdAt
        )
    }

    var json: [String: Any] {
        var obj = summary.json
        obj["id"] = id.uuidString
        obj["sessionID"] = sessionID.uuidString
        obj["messageID"] = messageID.uuidString
        obj["beforeTree"] = beforeTree
        obj["afterTree"] = afterTree
        return obj
    }
}

struct TurnDiffLine: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case context
        case added
        case removed
    }

    let kind: Kind
    let oldLine: Int?
    let newLine: Int?
    let text: String

    var json: [String: Any] {
        var obj: [String: Any] = [
            "kind": kind.rawValue,
            "text": text,
        ]
        if let oldLine { obj["oldLine"] = oldLine }
        if let newLine { obj["newLine"] = newLine }
        return obj
    }
}

struct TurnDiffHunk: Codable, Equatable, Sendable {
    let header: String
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let lines: [TurnDiffLine]

    var json: [String: Any] {
        [
            "header": header,
            "oldStart": oldStart,
            "oldCount": oldCount,
            "newStart": newStart,
            "newCount": newCount,
            "lines": lines.map(\.json),
        ]
    }
}

struct TurnDiffFile: Codable, Equatable, Sendable {
    let path: String
    let oldPath: String?
    let status: TurnCheckpointFileChange.Status
    let additions: Int
    let deletions: Int
    let isBinary: Bool
    let truncated: Bool
    let hunks: [TurnDiffHunk]

    var json: [String: Any] {
        var obj: [String: Any] = [
            "path": path,
            "status": status.rawValue,
            "additions": additions,
            "deletions": deletions,
            "isBinary": isBinary,
            "truncated": truncated,
            "hunks": hunks.map(\.json),
        ]
        if let oldPath, !oldPath.isEmpty { obj["oldPath"] = oldPath }
        return obj
    }
}

struct TurnDiffResponse: Sendable {
    let checkpoint: TurnCheckpointRecord
    let files: [TurnDiffFile]
    let truncated: Bool
    let truncatedReason: String?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "checkpoint": checkpoint.json,
            "files": files.map(\.json),
            "truncated": truncated,
        ]
        if let truncatedReason { obj["truncatedReason"] = truncatedReason }
        return obj
    }
}

struct TurnRevertResult: Sendable {
    let revertedFiles: [String]
    let undoCheckpoint: TurnCheckpointRecord?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "reverted": true,
            "revertedFiles": revertedFiles,
        ]
        if let undoCheckpoint {
            obj["undoCheckpoint"] = undoCheckpoint.json
        }
        return obj
    }
}

enum TurnCheckpointError: Error, LocalizedError, Equatable {
    case notAGitRepository
    case invalidPath(String)
    case checkpointNotFound
    case treeObjectMissing
    case conflict(conflictingFiles: [String])
    case gitFailed(String)

    var statusCode: Int {
        switch self {
        case .notAGitRepository: return 409
        case .invalidPath: return 400
        case .checkpointNotFound, .treeObjectMissing: return 404
        case .conflict: return 409
        case .gitFailed: return 500
        }
    }

    var errorDescription: String? {
        switch self {
        case .notAGitRepository:
            return "This folder is not a git repository."
        case .invalidPath(let reason):
            return reason
        case .checkpointNotFound:
            return "Checkpoint not found."
        case .treeObjectMissing:
            return "Checkpoint git tree is no longer available (it may have been pruned)."
        case .conflict(let files):
            let sample = files.prefix(3).joined(separator: ", ")
            let suffix = files.count > 3 ? " (+\(files.count - 3) more)" : ""
            return "Newer edits exist in \(files.count) \(files.count == 1 ? "file" : "files"): \(sample)\(suffix). Confirm to overwrite — a safety checkpoint will be saved first so you can undo."
        case .gitFailed(let message):
            return "Git checkpoint operation failed: \(message)"
        }
    }
}

// MARK: - Shadow-Index Git Checkpoint Engine

/// Non-intrusive git checkpoint engine using temporary `GIT_INDEX_FILE` shadow indexes.
///
/// Design invariants:
/// - NEVER mutates `.git/index`, staged files, `HEAD`, branches, stash, or `git log`.
/// - Respects `.gitignore` and skips huge untracked binary build directories/files.
/// - Pins `beforeTree` and `afterTree` under hidden refs `refs/cantrip/checkpoints/<tab>/<id>/{before,after}`
///   so `git gc` preserves checkpoints until TTL pruning (`StorageUpkeep`, default 14 days).
/// - Runs strictly on its own isolated `IsolatedWorkPool` (never on `@MainActor` or `DispatchQueue.global`).
enum TurnCheckpointEngine {
    static let defaultRetentionDays = 14
    static let maxUntrackedFileBytes: Int64 = 5 * 1024 * 1024
    static let maxUntrackedFilesToStage = 200
    static let maxDiffTotalBytes = 512 * 1024
    static let maxDiffFileBytes = 80 * 1024
    static let maxDiffTotalLines = 4_000
    static let maxDiffFileLines = 1_200

    /// Untracked directory names skipped defensively if accidentally missing from `.gitignore`.
    static let skippedUntrackedDirNames: Set<String> = [
        ".build", "DerivedData", "node_modules", "Pods", "target", "dist", "build",
        ".gradle", ".next", ".nuxt", ".venv", "venv", "__pycache__", ".spm",
    ]

    /// Dedicated isolated work pool for git shadow-index snapshots, diffs, and reverts.
    static let workPool = IsolatedWorkPool(label: "cantrip.turn-checkpoints", laneCount: 2, qos: .userInitiated)

    struct PendingSnapshot: Sendable {
        let repoRoot: String
        let beforeTree: String
    }

    static func refPrefix(sessionID: UUID, checkpointID: UUID) -> String {
        "refs/cantrip/checkpoints/\(sessionID.uuidString.lowercased())/\(checkpointID.uuidString.lowercased())"
    }

    /// Resolves the canonical git repository root for `workdir`, or `nil` when `workdir` is not
    /// inside a git work tree.
    static func resolveRepoRoot(for workdir: String, git: String = "/usr/bin/git") -> String? {
        guard !workdir.isEmpty, FileManager.default.fileExists(atPath: workdir) else { return nil }
        guard let res = runGit(git, ["-C", workdir, "rev-parse", "--show-toplevel"], timeout: 10),
              res.succeeded else { return nil }
        let root = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !root.isEmpty else { return nil }
        return URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Captures a complete tree hash of `repoRoot`'s working tree using an isolated temporary
    /// `GIT_INDEX_FILE` without touching the user's real `.git/index`, staged state, or branches.
    static func captureShadowTree(in repoRoot: String, git: String = "/usr/bin/git") throws -> String {
        let tmpIndex = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-shadow-idx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpIndex) }

        let env = shadowEnvironment(indexPath: tmpIndex.path)

        // Seed shadow index from HEAD if the repo already has commits (unborn repos start empty).
        if let headCheck = runGit(git, ["-C", repoRoot, "rev-parse", "--verify", "HEAD^{tree}"], environment: env, timeout: 10),
           headCheck.succeeded {
            guard let readTree = runGit(git, ["-C", repoRoot, "read-tree", "HEAD"], environment: env, timeout: 20),
                  readTree.succeeded else {
                throw TurnCheckpointError.gitFailed("git read-tree HEAD failed")
            }
        }

        // Stage tracked modifications/deletions into the shadow index ONLY.
        if let addTracked = runGit(git, ["-C", repoRoot, "add", "-u"], environment: env, timeout: 30),
           !addTracked.succeeded {
            // Unborn repo with zero tracked files returns 0; real failures surface here.
            throw TurnCheckpointError.gitFailed(addTracked.errorText.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        // Discover untracked non-ignored files (respecting `.gitignore` + `.git/info/exclude`)
        // while skipping huge binary artifacts and unignored build directories.
        let untracked = safeUntrackedPaths(in: repoRoot, git: git, environment: env)
        if !untracked.isEmpty {
            // Stage in bounded batches to stay well below ARG_MAX.
            for start in stride(from: 0, to: untracked.count, by: 64) {
                let slice = Array(untracked[start..<min(start + 64, untracked.count)])
                guard let addNew = runGit(git, ["-C", repoRoot, "add", "--"] + slice, environment: env, timeout: 30),
                      addNew.succeeded else {
                    continue
                }
            }
        }

        guard let writeTree = runGit(git, ["-C", repoRoot, "write-tree"], environment: env, timeout: 20),
              writeTree.succeeded else {
            throw TurnCheckpointError.gitFailed("git write-tree failed")
        }
        let tree = writeTree.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidObjectHash(tree) else {
            throw TurnCheckpointError.gitFailed("Invalid tree hash returned: \(tree)")
        }
        return tree
    }

    /// Captures a pre-turn baseline snapshot for `workdir` (nil if `workdir` is not a git repo).
    static func captureBaseline(workdir: String, git: String = "/usr/bin/git") -> PendingSnapshot? {
        guard let repoRoot = resolveRepoRoot(for: workdir, git: git),
              let beforeTree = try? captureShadowTree(in: repoRoot, git: git) else {
            return nil
        }
        return PendingSnapshot(repoRoot: repoRoot, beforeTree: beforeTree)
    }

    /// Finalizes a coding turn checkpoint after the turn finishes. Returns `nil` if no files changed.
    static func finalizeCheckpoint(
        baseline: PendingSnapshot,
        sessionID: UUID,
        messageID: UUID,
        checkpointID: UUID = UUID(),
        kind: TurnCheckpointSummary.Kind = .turn,
        parentCheckpointID: UUID? = nil,
        store: StateStore = .shared,
        git: String = "/usr/bin/git",
        now: Date = Date()
    ) throws -> TurnCheckpointRecord? {
        guard !StateStore.isExcludedSession(sessionID), !store.isWriteBlocked(sessionID) else {
            return nil
        }
        let afterTree = try captureShadowTree(in: baseline.repoRoot, git: git)
        guard afterTree != baseline.beforeTree else { return nil }

        let files = try changedFiles(in: baseline.repoRoot, from: baseline.beforeTree, to: afterTree, git: git)
        guard !files.isEmpty else { return nil }

        // Recheck revocation immediately before pinning hidden refs.
        guard !StateStore.isExcludedSession(sessionID), !store.isWriteBlocked(sessionID) else {
            return nil
        }
        try pinRefs(
            in: baseline.repoRoot,
            sessionID: sessionID,
            checkpointID: checkpointID,
            beforeTree: baseline.beforeTree,
            afterTree: afterTree,
            git: git
        )

        let record = TurnCheckpointRecord(
            id: checkpointID,
            sessionID: sessionID,
            messageID: messageID,
            repoRoot: baseline.repoRoot,
            beforeTree: baseline.beforeTree,
            afterTree: afterTree,
            fileCount: files.count,
            additions: files.reduce(0) { $0 + $1.additions },
            deletions: files.reduce(0) { $0 + $1.deletions },
            kind: kind,
            parentCheckpointID: parentCheckpointID,
            files: files,
            createdAt: now
        )
        // Persist atomically; if Private mode revoked the session concurrently or SQLite refuses
        // persistence, immediately scrub the hidden git refs so zero orphaned refs remain.
        do {
            let persisted = try store.saveTurnCheckpoint(record)
            guard persisted, !store.isWriteBlocked(sessionID) else {
                deleteRefs(in: baseline.repoRoot, sessionID: sessionID, checkpointID: checkpointID, git: git)
                _ = try? store.deleteTurnCheckpoints(ids: [checkpointID])
                return nil
            }
        } catch {
            deleteRefs(in: baseline.repoRoot, sessionID: sessionID, checkpointID: checkpointID, git: git)
            throw error
        }
        return record
    }

    /// Pins `beforeTree` and `afterTree` under hidden `refs/cantrip/checkpoints/...` refs so
    /// `git gc` never collects checkpoint trees while they are within retention.
    static func pinRefs(
        in repoRoot: String,
        sessionID: UUID,
        checkpointID: UUID,
        beforeTree: String,
        afterTree: String,
        git: String = "/usr/bin/git"
    ) throws {
        guard isValidObjectHash(beforeTree), isValidObjectHash(afterTree) else {
            throw TurnCheckpointError.gitFailed("Invalid tree hash for ref pinning")
        }
        let prefix = refPrefix(sessionID: sessionID, checkpointID: checkpointID)
        for (suffix, tree) in [("before", beforeTree), ("after", afterTree)] {
            guard let res = runGit(git, ["-C", repoRoot, "update-ref", "\(prefix)/\(suffix)", tree], timeout: 10),
                  res.succeeded else {
                throw TurnCheckpointError.gitFailed("git update-ref failed for \(prefix)/\(suffix)")
            }
        }
    }

    /// Deletes the hidden git refs for a checkpoint (best-effort during TTL pruning or deletion).
    static func deleteRefs(
        in repoRoot: String,
        sessionID: UUID,
        checkpointID: UUID,
        git: String = "/usr/bin/git"
    ) {
        guard FileManager.default.fileExists(atPath: repoRoot) else { return }
        let prefix = refPrefix(sessionID: sessionID, checkpointID: checkpointID)
        for suffix in ["before", "after"] {
            _ = runGit(git, ["-C", repoRoot, "update-ref", "-d", "\(prefix)/\(suffix)"], timeout: 10)
        }
    }

    /// Computes changed file summaries (`status`, `+additions`, `-deletions`, binary) between two trees.
    static func changedFiles(
        in repoRoot: String,
        from beforeTree: String,
        to afterTree: String,
        git: String = "/usr/bin/git"
    ) throws -> [TurnCheckpointFileChange] {
        guard isValidObjectHash(beforeTree), isValidObjectHash(afterTree) else {
            throw TurnCheckpointError.treeObjectMissing
        }
        guard let statusRes = runGit(
            git,
            ["-C", repoRoot, "diff-tree", "-r", "--name-status", "-M", "-z", "--no-commit-id", beforeTree, afterTree],
            timeout: 20
        ), statusRes.succeeded else {
            throw TurnCheckpointError.gitFailed("git diff-tree --name-status failed")
        }
        guard let numstatRes = runGit(
            git,
            ["-C", repoRoot, "diff-tree", "-r", "--numstat", "-M", "-z", "--no-commit-id", beforeTree, afterTree],
            timeout: 20
        ), numstatRes.succeeded else {
            throw TurnCheckpointError.gitFailed("git diff-tree --numstat failed")
        }

        var statusByPath: [String: (status: TurnCheckpointFileChange.Status, oldPath: String?)] = [:]
        let statusTokens = statusRes.text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var si = 0
        while si < statusTokens.count {
            let code = statusTokens[si]
            si += 1
            guard !code.isEmpty, si < statusTokens.count else { continue }
            if code.hasPrefix("R") || code.hasPrefix("C") {
                let oldP = statusTokens[si]
                si += 1
                guard si < statusTokens.count else { break }
                let newP = statusTokens[si]
                si += 1
                statusByPath[newP] = (.renamed, oldP)
            } else {
                let path = statusTokens[si]
                si += 1
                let st: TurnCheckpointFileChange.Status = switch code.first {
                case "A": .added
                case "D": .deleted
                default: .modified
                }
                statusByPath[path] = (st, nil)
            }
        }

        var changes: [TurnCheckpointFileChange] = []
        let numTokens = numstatRes.text.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var ni = 0
        while ni < numTokens.count {
            let entry = numTokens[ni]
            ni += 1
            guard !entry.isEmpty else { continue }
            let tabParts = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard tabParts.count >= 3 else { continue }
            let isBinary = tabParts[0] == "-" || tabParts[1] == "-"
            let adds = Int(tabParts[0]) ?? 0
            let dels = Int(tabParts[1]) ?? 0
            var path = tabParts[2]
            var oldPath: String? = nil
            if path.isEmpty {
                // With `-z` + `-M`, renamed paths emit empty third field followed by oldPath\0newPath\0.
                guard ni + 1 < numTokens.count else { break }
                oldPath = numTokens[ni]
                path = numTokens[ni + 1]
                ni += 2
            }
            guard !path.isEmpty else { continue }
            let meta = statusByPath[path]
            changes.append(TurnCheckpointFileChange(
                path: path,
                oldPath: oldPath ?? meta?.oldPath,
                status: meta?.status ?? .modified,
                additions: adds,
                deletions: dels,
                isBinary: isBinary
            ))
        }
        return changes
    }

    /// Generates a structured, truncation-guarded unified diff between `beforeTree` and `afterTree`
    /// (optionally filtered to a single relative file `path`).
    static func computeDiff(
        for checkpoint: TurnCheckpointRecord,
        pathFilter: String? = nil,
        git: String = "/usr/bin/git"
    ) throws -> TurnDiffResponse {
        guard FileManager.default.fileExists(atPath: checkpoint.repoRoot) else {
            throw TurnCheckpointError.notAGitRepository
        }
        try verifyTreeExists(checkpoint.beforeTree, in: checkpoint.repoRoot, git: git)
        try verifyTreeExists(checkpoint.afterTree, in: checkpoint.repoRoot, git: git)

        if let pathFilter {
            try validateRelativePath(pathFilter)
            guard checkpoint.files.contains(where: { $0.path == pathFilter || $0.oldPath == pathFilter }) else {
                throw TurnCheckpointError.invalidPath("File '\(pathFilter)' is not part of this turn checkpoint.")
            }
        }

        var args = [
            "-C", checkpoint.repoRoot,
            "diff", "-U3", "-M", "--no-color", "--no-ext-diff", "--no-textconv",
            checkpoint.beforeTree, checkpoint.afterTree,
        ]
        if let pathFilter {
            args.append("--")
            args.append(pathFilter)
        }
        guard let res = runGit(git, args, timeout: 25), res.succeeded else {
            throw TurnCheckpointError.gitFailed("git diff failed")
        }

        let targetMeta = pathFilter.map { pf in checkpoint.files.filter { $0.path == pf || $0.oldPath == pf } }
            ?? checkpoint.files
        let parsed = parseUnifiedDiff(
            res.text,
            metadata: targetMeta,
            maxTotalBytes: maxDiffTotalBytes,
            maxTotalLines: maxDiffTotalLines,
            maxFileBytes: maxDiffFileBytes,
            maxFileLines: maxDiffFileLines
        )
        return TurnDiffResponse(
            checkpoint: checkpoint,
            files: parsed.files,
            truncated: parsed.truncated,
            truncatedReason: parsed.reason
        )
    }

    /// Reverts either the entire turn (`scope == "turn"`) or a single file (`scope == "file"`),
    /// guarding against overwriting newer turns or uncommitted user edits unless `force == true`,
    /// and always recording an undoable pre-revert safety checkpoint before touching disk.
    static func revert(
        checkpoint: TurnCheckpointRecord,
        scope: String,
        path: String?,
        force: Bool,
        store: StateStore = .shared,
        git: String = "/usr/bin/git",
        now: Date = Date()
    ) throws -> TurnRevertResult {
        guard FileManager.default.fileExists(atPath: checkpoint.repoRoot) else {
            throw TurnCheckpointError.notAGitRepository
        }
        try verifyTreeExists(checkpoint.beforeTree, in: checkpoint.repoRoot, git: git)
        try verifyTreeExists(checkpoint.afterTree, in: checkpoint.repoRoot, git: git)

        let targetEntries: [TurnCheckpointFileChange]
        switch scope {
        case "file":
            guard let path, !path.isEmpty else {
                throw TurnCheckpointError.invalidPath("Provide a relative file path to revert.")
            }
            try validateRelativePath(path)
            guard let match = checkpoint.files.first(where: { $0.path == path }) else {
                throw TurnCheckpointError.invalidPath("File '\(path)' was not changed in this checkpoint.")
            }
            targetEntries = [match]
        case "turn":
            targetEntries = checkpoint.files
        default:
            throw TurnCheckpointError.invalidPath("scope must be \"file\" or \"turn\".")
        }

        // Collect every affected relative path (including oldPath for renames).
        var checkPaths: [String] = []
        for entry in targetEntries {
            try validateRelativePath(entry.path)
            checkPaths.append(entry.path)
            if let oldPath = entry.oldPath, !oldPath.isEmpty {
                try validateRelativePath(oldPath)
                checkPaths.append(oldPath)
            }
        }
        checkPaths = Array(Set(checkPaths)).sorted()

        // 1. Capture live working tree via shadow index and check for newer changes vs `afterTree`.
        let currentTree = try captureShadowTree(in: checkpoint.repoRoot, git: git)
        if !force {
            let conflicts = try conflictingFiles(
                in: checkpoint.repoRoot,
                afterTree: checkpoint.afterTree,
                currentTree: currentTree,
                paths: checkPaths,
                git: git
            )
            if !conflicts.isEmpty {
                throw TurnCheckpointError.conflict(conflictingFiles: conflicts)
            }
        }

        // 2. Apply file-by-file restore directly from `beforeTree` without touching `.git/index`,
        // anchored strictly to descriptor-relative `O_NOFOLLOW` `openat`/`renameat`/`unlinkat`
        // calls so symlink TOCTOU races can never escape `repoRoot`.
        let rootURL = URL(fileURLWithPath: checkpoint.repoRoot).standardizedFileURL.resolvingSymlinksInPath()
        var revertedPaths: [String] = []
        for entry in targetEntries {
            // For renames, restore oldPath (if in beforeTree) and remove newPath (if absent from beforeTree).
            let pathsToRestore = [entry.oldPath, entry.path].compactMap { $0 }
            for rel in pathsToRestore {
                try validateRelativePath(rel)
                if let blob = try readBlobFromTree(in: checkpoint.repoRoot, tree: checkpoint.beforeTree, path: rel, git: git) {
                    try writeRestoredFileAnchored(blob.data, executable: blob.executable, relativePath: rel, rootURL: rootURL)
                } else {
                    try removeRestoredFileAnchored(relativePath: rel, rootURL: rootURL)
                }
            }
            revertedPaths.append(entry.path)
        }

        // 3. Record an undoable pre-revert safety checkpoint (`currentTree` -> `revertedTree`) so
        // every revert can itself be undone in one tap.
        let baseline = PendingSnapshot(repoRoot: checkpoint.repoRoot, beforeTree: currentTree)
        let safetyRecord = try finalizeCheckpoint(
            baseline: baseline,
            sessionID: checkpoint.sessionID,
            messageID: checkpoint.messageID,
            kind: .revert,
            parentCheckpointID: checkpoint.id,
            store: store,
            git: git,
            now: now
        )
        return TurnRevertResult(revertedFiles: revertedPaths, undoCheckpoint: safetyRecord)
    }

    /// Prunes expired checkpoints (> `retentionDays` old) from SQLite AND deletes their hidden
    /// `refs/cantrip/checkpoints/...` git refs across repositories (called by `StorageUpkeep`).
    @discardableResult
    static func pruneExpired(
        retentionDays: Int = defaultRetentionDays,
        store: StateStore = .shared,
        git: String = "/usr/bin/git",
        now: Date = Date(),
        dryRun: Bool = false
    ) -> Int {
        let cutoff = now.addingTimeInterval(-TimeInterval(max(1, retentionDays)) * 86_400)
        let expired = store.expiredTurnCheckpoints(olderThan: cutoff)
        guard !expired.isEmpty else { return 0 }
        if !dryRun {
            for item in expired {
                deleteRefs(in: item.repoRoot, sessionID: item.sessionID, checkpointID: item.id, git: git)
            }
            _ = try? store.deleteTurnCheckpoints(ids: expired.map(\.id))
        }
        return expired.count
    }

    // MARK: - Unified Diff Parser (Truncation-Guarded)

    static func parseUnifiedDiff(
        _ rawDiff: String,
        metadata: [TurnCheckpointFileChange],
        maxTotalBytes: Int = maxDiffTotalBytes,
        maxTotalLines: Int = maxDiffTotalLines,
        maxFileBytes: Int = maxDiffFileBytes,
        maxFileLines: Int = maxDiffFileLines
    ) -> (files: [TurnDiffFile], truncated: Bool, reason: String?) {
        let metaByPath = Dictionary(metadata.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        let allLines = rawDiff.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        struct WorkingFile {
            var path: String
            var oldPath: String?
            var status: TurnCheckpointFileChange.Status
            var additions: Int
            var deletions: Int
            var isBinary: Bool
            var truncated: Bool = false
            var hunks: [TurnDiffHunk] = []
        }

        var files: [WorkingFile] = []
        var current: WorkingFile?
        var currentHunkHeader: String?
        var currentOldStart = 0
        var currentOldCount = 0
        var currentNewStart = 0
        var currentNewCount = 0
        var oldCursor = 0
        var newCursor = 0
        var currentHunkLines: [TurnDiffLine] = []

        var totalBytes = 0
        var totalLines = 0
        var currentFileBytes = 0
        var currentFileLines = 0
        var overallTruncated = false
        var truncatedReason: String?

        func flushHunk() {
            guard let header = currentHunkHeader else { return }
            current?.hunks.append(TurnDiffHunk(
                header: header,
                oldStart: currentOldStart,
                oldCount: currentOldCount,
                newStart: currentNewStart,
                newCount: currentNewCount,
                lines: currentHunkLines
            ))
            currentHunkHeader = nil
            currentHunkLines.removeAll(keepingCapacity: true)
        }

        func flushFile() {
            flushHunk()
            if let f = current {
                files.append(f)
                current = nil
            }
            currentFileBytes = 0
            currentFileLines = 0
        }

        for line in allLines {
            if line.hasPrefix("diff --git ") {
                flushFile()
                if overallTruncated { break }
                let (oldP, newP) = parseDiffGitHeaderPaths(line)
                let resolvedPath = newP ?? oldP ?? ""
                let meta = metaByPath[resolvedPath]
                current = WorkingFile(
                    path: resolvedPath,
                    oldPath: meta?.oldPath ?? (oldP != newP ? oldP : nil),
                    status: meta?.status ?? .modified,
                    additions: meta?.additions ?? 0,
                    deletions: meta?.deletions ?? 0,
                    isBinary: meta?.isBinary ?? false
                )
                continue
            }
            guard current != nil else { continue }
            if line.hasPrefix("Binary files ") || line.hasPrefix("GIT binary patch") {
                current?.isBinary = true
                continue
            }
            if line.hasPrefix("rename from ") {
                current?.oldPath = String(line.dropFirst("rename from ".count))
                current?.status = .renamed
                continue
            }
            if line.hasPrefix("rename to ") {
                let p = String(line.dropFirst("rename to ".count))
                current?.path = p
                if let meta = metaByPath[p] {
                    current?.additions = meta.additions
                    current?.deletions = meta.deletions
                    current?.isBinary = meta.isBinary
                }
                continue
            }
            if line.hasPrefix("new file mode ") {
                current?.status = .added
                continue
            }
            if line.hasPrefix("deleted file mode ") {
                current?.status = .deleted
                continue
            }
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("index ") || line.hasPrefix("old mode") || line.hasPrefix("new mode") || line.hasPrefix("similarity index") {
                continue
            }
            if line.hasPrefix("@@ ") {
                flushHunk()
                if current?.truncated == true || overallTruncated { continue }
                if let parsedHeader = parseHunkHeader(line) {
                    currentHunkHeader = line
                    currentOldStart = parsedHeader.oldStart
                    currentOldCount = parsedHeader.oldCount
                    currentNewStart = parsedHeader.newStart
                    currentNewCount = parsedHeader.newCount
                    oldCursor = parsedHeader.oldStart
                    newCursor = parsedHeader.newStart
                }
                continue
            }
            guard currentHunkHeader != nil else { continue }
            if line.hasPrefix("\\ No newline at end of file") { continue }
            if current?.truncated == true || overallTruncated { continue }

            let lineBytes = line.utf8.count + 1
            if totalBytes + lineBytes > maxTotalBytes || totalLines + 1 > maxTotalLines {
                current?.truncated = true
                overallTruncated = true
                truncatedReason = "Diff truncated at \(maxTotalLines) lines / \(maxTotalBytes / 1024) KB. Select an individual file to view more."
                continue
            }
            if currentFileBytes + lineBytes > maxFileBytes || currentFileLines + 1 > maxFileLines {
                current?.truncated = true
                if truncatedReason == nil {
                    truncatedReason = "Large file diff truncated at \(maxFileLines) lines / \(maxFileBytes / 1024) KB."
                }
                continue
            }

            if line.hasPrefix("+") {
                currentHunkLines.append(TurnDiffLine(
                    kind: .added, oldLine: nil, newLine: newCursor, text: String(line.dropFirst())
                ))
                newCursor += 1
            } else if line.hasPrefix("-") {
                currentHunkLines.append(TurnDiffLine(
                    kind: .removed, oldLine: oldCursor, newLine: nil, text: String(line.dropFirst())
                ))
                oldCursor += 1
            } else if line.hasPrefix(" ") {
                currentHunkLines.append(TurnDiffLine(
                    kind: .context, oldLine: oldCursor, newLine: newCursor, text: String(line.dropFirst())
                ))
                oldCursor += 1
                newCursor += 1
            } else {
                continue
            }
            totalBytes += lineBytes
            totalLines += 1
            currentFileBytes += lineBytes
            currentFileLines += 1
        }
        flushFile()

        // Ensure metadata-only files (e.g. binary files, pure renames, or files past global truncation)
        // still appear in the returned file list cleanly.
        let seenPaths = Set(files.map(\.path))
        var result: [TurnDiffFile] = files.map { f in
            TurnDiffFile(
                path: f.path, oldPath: f.oldPath, status: f.status,
                additions: f.additions, deletions: f.deletions,
                isBinary: f.isBinary, truncated: f.truncated, hunks: f.hunks
            )
        }
        for meta in metadata where !seenPaths.contains(meta.path) {
            result.append(TurnDiffFile(
                path: meta.path, oldPath: meta.oldPath, status: meta.status,
                additions: meta.additions, deletions: meta.deletions,
                isBinary: meta.isBinary, truncated: overallTruncated && !meta.isBinary, hunks: []
            ))
        }
        return (result, overallTruncated || result.contains(where: \.truncated), truncatedReason)
    }

    // MARK: - Helpers & Safety Guards

    static func validateRelativePath(_ path: String) throws {
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\0"),
              !path.contains("\n"),
              !path.contains("\r") else {
            throw TurnCheckpointError.invalidPath("Invalid relative file path.")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains("..") || components.contains(".") || components.first == ".git" || components.contains(".git") {
            throw TurnCheckpointError.invalidPath("Path traversal or .git path is not allowed.")
        }
    }

    /// Opens the repository root and walks every intermediate relative directory component via
    /// `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` so no symlink race can ever
    /// redirect a revert write or unlink outside `rootURL`.
    private static func openVerifiedRepoDirFD(
        rootURL: URL,
        dirComponents: [String],
        createIfMissing: Bool
    ) throws -> Int32? {
        var currentFD = open(rootURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw TurnCheckpointError.notAGitRepository
        }
        for comp in dirComponents {
            guard !comp.isEmpty, comp != ".", comp != "..", comp != ".git" else {
                Darwin.close(currentFD)
                throw TurnCheckpointError.invalidPath("Invalid path component '\(comp)'.")
            }
            var nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 && errno == ENOENT {
                if !createIfMissing {
                    Darwin.close(currentFD)
                    return nil
                }
                if mkdirat(currentFD, comp, 0o755) != 0 && errno != EEXIST {
                    let err = errno
                    Darwin.close(currentFD)
                    throw TurnCheckpointError.invalidPath("Could not create directory '\(comp)' (errno \(err)).")
                }
                nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 {
                let err = errno
                Darwin.close(currentFD)
                if err == ELOOP || err == ENOTDIR {
                    throw TurnCheckpointError.invalidPath("Refusing symlink or non-directory component '\(comp)' during revert.")
                }
                throw TurnCheckpointError.invalidPath("Could not open directory '\(comp)' (errno \(err)).")
            }
            var st = stat()
            guard fstat(nextFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                throw TurnCheckpointError.invalidPath("Component '\(comp)' is not a real directory.")
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        return currentFD
    }

    private static func writeRestoredFileAnchored(
        _ data: Data,
        executable: Bool,
        relativePath: String,
        rootURL: URL
    ) throws {
        try validateRelativePath(relativePath)
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let fileName = components.last, !fileName.isEmpty, fileName != ".", fileName != "..", fileName != ".git" else {
            throw TurnCheckpointError.invalidPath("Invalid filename in relative path.")
        }
        let dirComponents = Array(components.dropLast())
        guard let dirFD = try openVerifiedRepoDirFD(rootURL: rootURL, dirComponents: dirComponents, createIfMissing: true) else {
            throw TurnCheckpointError.invalidPath("Could not open parent directory for restore.")
        }
        defer { Darwin.close(dirFD) }

        var existingStat = stat()
        if fstatat(dirFD, fileName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let ftype = existingStat.st_mode & S_IFMT
            if ftype == S_IFLNK || ftype == S_IFDIR {
                throw TurnCheckpointError.invalidPath("Refusing to overwrite symlink or directory at '\(relativePath)'.")
            }
        }

        let mode: mode_t = executable ? 0o755 : 0o644
        let tempName = ".cantrip-revert-\(UUID().uuidString).tmp"
        let tempFD = openat(dirFD, tempName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, mode)
        guard tempFD >= 0 else {
            throw TurnCheckpointError.gitFailed("Could not create temporary revert file (errno \(errno)).")
        }
        var committed = false
        defer {
            if !committed { unlinkat(dirFD, tempName, 0) }
        }
        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var written = 0
                while written < rawBuffer.count {
                    let n = Darwin.write(tempFD, base.advanced(by: written), rawBuffer.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw TurnCheckpointError.gitFailed("Write failed during revert (errno \(errno)).")
                    }
                    written += n
                }
            }
            _ = fchmod(tempFD, mode)
            _ = fsync(tempFD)
            Darwin.close(tempFD)
        } catch {
            Darwin.close(tempFD)
            throw error
        }

        // Recheck destination is not a symlink immediately before atomic `renameat`.
        var preRename = stat()
        if fstatat(dirFD, fileName, &preRename, AT_SYMLINK_NOFOLLOW) == 0 {
            let ftype = preRename.st_mode & S_IFMT
            if ftype == S_IFLNK || ftype == S_IFDIR {
                throw TurnCheckpointError.invalidPath("Refusing to replace symlink or directory at '\(relativePath)'.")
            }
        }
        guard renameat(dirFD, tempName, dirFD, fileName) == 0 else {
            throw TurnCheckpointError.gitFailed("Could not commit restored file '\(relativePath)' (errno \(errno)).")
        }
        committed = true
    }

    private static func removeRestoredFileAnchored(relativePath: String, rootURL: URL) throws {
        try validateRelativePath(relativePath)
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let fileName = components.last, !fileName.isEmpty, fileName != ".", fileName != "..", fileName != ".git" else {
            throw TurnCheckpointError.invalidPath("Invalid filename in relative path.")
        }
        let dirComponents = Array(components.dropLast())
        guard let dirFD = try openVerifiedRepoDirFD(rootURL: rootURL, dirComponents: dirComponents, createIfMissing: false) else {
            return
        }
        defer { Darwin.close(dirFD) }

        var st = stat()
        if fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return }
            throw TurnCheckpointError.invalidPath("Could not inspect '\(relativePath)' before removal (errno \(errno)).")
        }
        let ftype = st.st_mode & S_IFMT
        guard ftype == S_IFREG || ftype == S_IFLNK else {
            throw TurnCheckpointError.invalidPath("Refusing to unlink non-file entry at '\(relativePath)'.")
        }
        if unlinkat(dirFD, fileName, 0) != 0 && errno != ENOENT {
            throw TurnCheckpointError.gitFailed("Could not remove '\(relativePath)' during revert (errno \(errno)).")
        }
    }

    private static func conflictingFiles(
        in repoRoot: String,
        afterTree: String,
        currentTree: String,
        paths: [String],
        git: String
    ) throws -> [String] {
        guard afterTree != currentTree, !paths.isEmpty else { return [] }
        guard let res = runGit(
            git,
            ["-C", repoRoot, "diff-tree", "-r", "--name-only", "-z", "--no-commit-id", afterTree, currentTree, "--"] + paths,
            timeout: 15
        ), res.succeeded else {
            throw TurnCheckpointError.gitFailed("git diff-tree conflict check failed")
        }
        return res.text
            .split(separator: "\0", omittingEmptySubsequences: true)
            .map(String.init)
            .sorted()
    }

    private static func readBlobFromTree(
        in repoRoot: String,
        tree: String,
        path: String,
        git: String
    ) throws -> (data: Data, executable: Bool)? {
        guard let ls = runGit(git, ["-C", repoRoot, "ls-tree", tree, "--", path], timeout: 10),
              ls.succeeded else { return nil }
        let line = ls.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        let mode = parts[0]
        let executable = (mode == "100755")
        guard let blob = runGitRaw(git, ["-C", repoRoot, "cat-file", "blob", "\(tree):\(path)"], timeout: 15),
              blob.status == 0 else {
            return nil
        }
        return (blob.stdout, executable)
    }

    private static func verifyTreeExists(_ tree: String, in repoRoot: String, git: String) throws {
        guard isValidObjectHash(tree),
              let res = runGit(git, ["-C", repoRoot, "cat-file", "-e", "\(tree)^{tree}"], timeout: 10),
              res.succeeded else {
            throw TurnCheckpointError.treeObjectMissing
        }
    }

    private static func safeUntrackedPaths(
        in repoRoot: String,
        git: String,
        environment: [String: String]
    ) -> [String] {
        guard let res = runGit(
            git,
            ["-C", repoRoot, "ls-files", "--others", "--exclude-standard", "-z"],
            environment: environment,
            timeout: 15
        ), res.succeeded else {
            return []
        }
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: repoRoot)
        var kept: [String] = []
        let candidates = res.text.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        for rel in candidates {
            if kept.count >= maxUntrackedFilesToStage { break }
            let comps = rel.split(separator: "/").map(String.init)
            if comps.contains(where: { skippedUntrackedDirNames.contains($0) }) { continue }
            let full = rootURL.appendingPathComponent(rel)
            var st = stat()
            guard lstat(full.path, &st) == 0 else { continue }
            // Skip sockets/FIFOs/devices and huge binary untracked files (> 5 MB).
            let ftype = st.st_mode & S_IFMT
            guard ftype == S_IFREG || ftype == S_IFLNK else { continue }
            if ftype == S_IFREG, Int64(st.st_size) > maxUntrackedFileBytes { continue }
            _ = fm
            kept.append(rel)
        }
        return kept
    }

    private static func parseDiffGitHeaderPaths(_ line: String) -> (oldPath: String?, newPath: String?) {
        // Format: `diff --git a/<old> b/<new>` (or quoted `"a/..." "b/..."`)
        let rest = String(line.dropFirst("diff --git ".count))
        if let range = rest.range(of: " b/", options: .backwards) {
            let lhs = String(rest[..<range.lowerBound])
            let rhs = String(rest[range.upperBound...])
            let oldP = lhs.hasPrefix("a/") ? String(lhs.dropFirst(2)) : lhs.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            let newP = rhs.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return (oldP, newP)
        }
        return (nil, nil)
    }

    private static func parseHunkHeader(_ line: String) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)? {
        // `@@ -oldStart[,oldCount] +newStart[,newCount] @@ ...`
        guard line.hasPrefix("@@ "),
              let closeRange = line.range(of: " @@", range: line.index(line.startIndex, offsetBy: 3)..<line.endIndex) else {
            return nil
        }
        let body = line[line.index(line.startIndex, offsetBy: 3)..<closeRange.lowerBound]
        let parts = body.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("-"), parts[1].hasPrefix("+") else { return nil }
        func parseRange(_ raw: Substring) -> (Int, Int)? {
            let stripped = raw.dropFirst()
            let comps = stripped.split(separator: ",")
            guard let start = Int(comps[0]) else { return nil }
            let count = comps.count > 1 ? (Int(comps[1]) ?? 1) : 1
            return (start, count)
        }
        guard let (os, oc) = parseRange(parts[0]), let (ns, nc) = parseRange(parts[1]) else { return nil }
        return (os, oc, ns, nc)
    }

    static func isValidObjectHash(_ hash: String) -> Bool {
        guard hash.count == 40 || hash.count == 64 else { return false }
        return hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func shadowEnvironment(indexPath: String) -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["GIT_INDEX_FILE"] = indexPath
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        return env
    }

    private static func runGit(
        _ git: String,
        _ args: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval
    ) -> ProcessRunner.Result? {
        var env = environment ?? ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        guard let res = try? ProcessRunner.run(git, args, environment: env, timeout: timeout),
              !res.timedOut else { return nil }
        return res
    }

    private static func runGitRaw(
        _ git: String,
        _ args: [String],
        timeout: TimeInterval
    ) -> (status: Int32, stdout: Data)? {
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        guard let res = try? ProcessRunner.run(git, args, environment: env, errorOutput: .discard, timeout: timeout),
              !res.timedOut else { return nil }
        return (res.status, res.output)
    }
}

// MARK: - ChatSession Turn Checkpoint Lifecycle

extension ChatSession {
    /// True for normal coding tabs with a working directory (excludes Home, Familiar, Muse,
    /// shadow runs, Private, and Private Local sessions).
    var supportsTurnCheckpoints: Bool {
        !isPrivate
            && !isLocalPrivate
            && id != ChatSession.privateLocalID
            && !isCantripHome
            && !isFamiliar
            && !isMuseTab
            && cantripHomeShadow == nil
            && !isCantripHomeBackground
            && !workdir.isEmpty
    }

    func captureTurnCheckpointBaselineIfNeeded(runID: UUID) {
        guard supportsTurnCheckpoints else {
            pendingTurnCheckpointTask = nil
            return
        }
        let targetWorkdir = workdir
        let task = Task<TurnCheckpointEngine.PendingSnapshot?, Never> {
            await withCheckedContinuation { continuation in
                TurnCheckpointEngine.workPool.async {
                    continuation.resume(returning: TurnCheckpointEngine.captureBaseline(workdir: targetWorkdir))
                }
            }
        }
        pendingTurnCheckpointTask = (runID: runID, task: task)
    }

    func finalizeTurnCheckpointIfNeeded(assistantMessageID: UUID?) {
        guard let pending = pendingTurnCheckpointTask else { return }
        pendingTurnCheckpointTask = nil
        guard supportsTurnCheckpoints, let messageID = assistantMessageID else {
            pending.task.cancel()
            return
        }
        let sessionID = id
        let store = stateStoreOverride ?? StateStore.shared
        Task { [weak self] in
            guard let baseline = await pending.task.value else { return }
            let record: TurnCheckpointRecord? = await withCheckedContinuation { continuation in
                TurnCheckpointEngine.workPool.async {
                    let finalized = try? TurnCheckpointEngine.finalizeCheckpoint(
                        baseline: baseline,
                        sessionID: sessionID,
                        messageID: messageID,
                        store: store
                    )
                    continuation.resume(returning: finalized)
                }
            }
            guard let record else { return }
            await MainActor.run { [weak self] in
                guard let self, self.supportsTurnCheckpoints else { return }
                guard let idx = self.messages.lastIndex(where: { $0.id == messageID }) else { return }
                self.messages[idx].checkpoint = record.summary
                self.persistTranscript()
                RemoteSSEBroker.shared.publishTurnComplete(
                    sessionID: self.id,
                    messageID: messageID,
                    outcome: "checkpoint",
                    isStreaming: self.isStreaming,
                    queuedCount: self.queued.count
                )
            }
        }
    }
}

