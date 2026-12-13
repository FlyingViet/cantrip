import CryptoKit
import Foundation
import XCTest
@testable import Cantrip

final class TurnCheckpointsXCTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func git(_ dir: URL, _ args: [String]) throws -> String {
        let res = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path] + args, timeout: 15)
        XCTAssertTrue(res.succeeded, "git \(args.joined(separator: " ")) failed: \(res.errorText)")
        return res.text
    }

    private func makeTempRepo() throws -> URL {
        let repo = try makeTempDir("cantrip-ckpt-repo")
        _ = try git(repo, ["init", "-b", "main"])
        _ = try git(repo, ["config", "user.name", "Cantrip Test"])
        _ = try git(repo, ["config", "user.email", "test@example.com"])
        try "ignored.log\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "line 1\nline 2\nline 3\n".write(to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8)
        _ = try git(repo, ["add", "."])
        _ = try git(repo, ["commit", "-m", "initial"])
        return repo
    }

    private func makeTempStore() throws -> StateStore {
        let dir = try makeTempDir("cantrip-ckpt-db")
        return try StateStore(url: dir.appendingPathComponent("state.sqlite"))
    }

    private func sha256File(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Shadow Index Isolation

    func testShadowIndexNeverMutatesRealIndexStagedFilesBranchOrLog() throws {
        let repo = try makeTempRepo()
        let store = try makeTempStore()

        // User stages a separate file in the real `.git/index` before the turn begins.
        try "staged by user\n".write(to: repo.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
        _ = try git(repo, ["add", "staged.txt"])

        let indexURL = repo.appendingPathComponent(".git/index")
        let indexHashBefore = try sha256File(indexURL)
        let cachedBefore = try git(repo, ["diff", "--cached"])
        let commitCountBefore = try git(repo, ["rev-list", "--all", "--count"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let branchBefore = try git(repo, ["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Capture pre-turn baseline via shadow index.
        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))

        // Coding turn edits existing file and creates a new file.
        try "line 1\nline 2 edited\nline 3\nline 4 added\n".write(
            to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8
        )
        try "let created = 42\n".write(
            to: repo.appendingPathComponent("added.swift"), atomically: true, encoding: .utf8
        )

        let sessionID = UUID()
        let messageID = UUID()
        let record = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline,
            sessionID: sessionID,
            messageID: messageID,
            store: store
        ))

        // Verify checkpoint metadata and hidden refs.
        XCTAssertEqual(record.fileCount, 2)
        XCTAssertEqual(record.additions, 3)
        XCTAssertEqual(record.deletions, 1)
        let refPrefix = TurnCheckpointEngine.refPrefix(sessionID: sessionID, checkpointID: record.id)
        let beforeRef = try git(repo, ["rev-parse", "--verify", "\(refPrefix)/before"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let afterRef = try git(repo, ["rev-parse", "--verify", "\(refPrefix)/after"]).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(beforeRef, record.beforeTree)
        XCTAssertEqual(afterRef, record.afterTree)

        // Verify ZERO mutation to user's real `.git/index`, staged diff, branch, or `git log`.
        XCTAssertEqual(try sha256File(indexURL), indexHashBefore, "Real .git/index must never be touched")
        XCTAssertEqual(try git(repo, ["diff", "--cached"]), cachedBefore, "User's staged changes must stay untouched")
        XCTAssertEqual(try git(repo, ["rev-list", "--all", "--count"]).trimmingCharacters(in: .whitespacesAndNewlines), commitCountBefore)
        XCTAssertEqual(try git(repo, ["rev-parse", "--abbrev-ref", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines), branchBefore)

        // Verify SQLite persistence round-trip.
        let fetched = try XCTUnwrap(store.turnCheckpoint(id: record.id, sessionID: sessionID))
        XCTAssertEqual(fetched.id, record.id)
        XCTAssertEqual(fetched.sessionID, record.sessionID)
        XCTAssertEqual(fetched.messageID, record.messageID)
        XCTAssertEqual(fetched.repoRoot, record.repoRoot)
        XCTAssertEqual(fetched.beforeTree, record.beforeTree)
        XCTAssertEqual(fetched.afterTree, record.afterTree)
        XCTAssertEqual(fetched.fileCount, record.fileCount)
        XCTAssertEqual(fetched.additions, record.additions)
        XCTAssertEqual(fetched.deletions, record.deletions)
        XCTAssertEqual(fetched.kind, record.kind)
        XCTAssertEqual(fetched.files, record.files)
        XCTAssertEqual(fetched.createdAt.timeIntervalSince1970, record.createdAt.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(store.turnCheckpoints(sessionID: sessionID).count, 1)
    }

    // MARK: - Non-Git, .gitignore & Huge Binary Untracked Guards

    func testSkipsNonGitIgnoredHugeUntrackedAndBuildDirs() throws {
        let nonGit = try makeTempDir("cantrip-non-git")
        XCTAssertNil(TurnCheckpointEngine.captureBaseline(workdir: nonGit.path))

        let repo = try makeTempRepo()
        let store = try makeTempStore()
        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))

        // Write gitignored file, unignored node_modules dir, and >5MB binary untracked blob.
        try "secret noise\n".write(to: repo.appendingPathComponent("ignored.log"), atomically: true, encoding: .utf8)
        let nodeMods = repo.appendingPathComponent("node_modules/pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: nodeMods, withIntermediateDirectories: true)
        try "module.exports = 1;\n".write(to: nodeMods.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        let bigBlob = Data(repeating: 0xAA, count: Int(TurnCheckpointEngine.maxUntrackedFileBytes) + 1024)
        try bigBlob.write(to: repo.appendingPathComponent("huge.bin"))

        // None of those should produce a checkpoint!
        let record = try TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline,
            sessionID: UUID(),
            messageID: UUID(),
            store: store
        )
        XCTAssertNil(record)
    }

    // MARK: - Revert Conflict Guard + Forced Overwrite + Undo Revert

    func testRevertConflictGuardForceOverwriteAndUndoSafetyCheckpoint() throws {
        let repo = try makeTempRepo()
        let store = try makeTempStore()
        let sessionID = UUID()
        let messageID = UUID()
        let fileURL = repo.appendingPathComponent("hello.swift")
        let addedURL = repo.appendingPathComponent("newfile.swift")

        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        try "line 1\nagent edit\nline 3\n".write(to: fileURL, atomically: true, encoding: .utf8)
        try "let addedByAgent = true\n".write(to: addedURL, atomically: true, encoding: .utf8)
        let ckpt = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline, sessionID: sessionID, messageID: messageID, store: store
        ))

        // Simulate a newer user edit on `hello.swift` after the turn finished.
        try "line 1\nuser manual edit after turn\nline 3\n".write(to: fileURL, atomically: true, encoding: .utf8)

        // 1. Revert without `force` MUST fail with `.conflict` and NOT touch disk.
        XCTAssertThrowsError(try TurnCheckpointEngine.revert(
            checkpoint: ckpt, scope: "turn", path: nil, force: false, store: store
        )) { error in
            XCTAssertEqual(error as? TurnCheckpointError, .conflict(conflictingFiles: ["hello.swift"]))
        }
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "line 1\nuser manual edit after turn\nline 3\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: addedURL.path))

        // 2. Reverting only the non-conflicting file (`newfile.swift`) succeeds cleanly without `force`!
        let singleRevert = try TurnCheckpointEngine.revert(
            checkpoint: ckpt, scope: "file", path: "newfile.swift", force: false, store: store
        )
        XCTAssertEqual(singleRevert.revertedFiles, ["newfile.swift"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: addedURL.path))
        XCTAssertNotNil(singleRevert.undoCheckpoint)

        // 3. Forced turn revert overwrites `hello.swift` back to baseline AND returns an undo safety checkpoint.
        let forced = try TurnCheckpointEngine.revert(
            checkpoint: ckpt, scope: "turn", path: nil, force: true, store: store
        )
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "line 1\nline 2\nline 3\n")
        let undoCkpt = try XCTUnwrap(forced.undoCheckpoint)
        XCTAssertEqual(undoCkpt.kind, .revert)
        XCTAssertEqual(undoCkpt.parentCheckpointID, ckpt.id)

        // 4. Undoing the revert restores the user's pre-revert edit cleanly!
        let undone = try TurnCheckpointEngine.revert(
            checkpoint: undoCkpt, scope: "turn", path: nil, force: false, store: store
        )
        XCTAssertTrue(undone.revertedFiles.contains("hello.swift"))
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "line 1\nuser manual edit after turn\nline 3\n")
    }

    // MARK: - Unified Diff Parsing & Truncation Guards

    func testComputeDiffAndTruncationLimits() throws {
        let repo = try makeTempRepo()
        let store = try makeTempStore()
        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        let lines = (1...60).map { "let value\($0) = \($0)" }.joined(separator: "\n") + "\n"
        try lines.write(to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8)

        let ckpt = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline, sessionID: UUID(), messageID: UUID(), store: store
        ))
        let diff = try TurnCheckpointEngine.computeDiff(for: ckpt)
        XCTAssertFalse(diff.truncated)
        XCTAssertEqual(diff.files.count, 1)
        XCTAssertEqual(diff.files[0].path, "hello.swift")
        XCTAssertEqual(diff.files[0].hunks.count, 1)
        XCTAssertTrue(diff.files[0].hunks[0].lines.contains { $0.kind == .added && $0.newLine == 1 })

        // Verify parser truncation guard trips cleanly on tiny limits.
        let fakeDiff = """
        diff --git a/big.swift b/big.swift
        --- a/big.swift
        +++ b/big.swift
        @@ -1,1 +1,10 @@
        -old
        +line 1
        +line 2
        +line 3
        +line 4
        +line 5
        +line 6
        """
        let meta = [TurnCheckpointFileChange(path: "big.swift", status: .modified, additions: 6, deletions: 1)]
        let bounded = TurnCheckpointEngine.parseUnifiedDiff(fakeDiff, metadata: meta, maxTotalBytes: 2048, maxTotalLines: 3, maxFileBytes: 2048, maxFileLines: 3)
        XCTAssertTrue(bounded.truncated)
        XCTAssertEqual(bounded.files.first?.truncated, true)
        XCTAssertEqual(bounded.files.first?.hunks.first?.lines.count, 3)
    }

    // MARK: - 14-Day TTL Pruning, Path Traversal Guard, Private Exclusion & Off-MainActor Pool

    func testTTLPruningRemovesExpiredSQLiteRowsAndHiddenGitRefs() throws {
        let repo = try makeTempRepo()
        let store = try makeTempStore()
        let sessionID = UUID()

        let base1 = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        try "old turn\n".write(to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8)
        let oldDate = Date(timeIntervalSinceNow: -20 * 86_400)
        let oldCkpt = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: base1, sessionID: sessionID, messageID: UUID(), store: store, now: oldDate
        ))

        let base2 = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        try "fresh turn\n".write(to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8)
        let freshCkpt = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: base2, sessionID: sessionID, messageID: UUID(), store: store, now: Date()
        ))

        // Dry run counts expired without deleting.
        XCTAssertEqual(TurnCheckpointEngine.pruneExpired(retentionDays: 14, store: store, dryRun: true), 1)
        XCTAssertNotNil(store.turnCheckpoint(id: oldCkpt.id, sessionID: sessionID))

        // Real prune deletes expired SQLite row + hidden git refs while keeping fresh checkpoint intact.
        XCTAssertEqual(TurnCheckpointEngine.pruneExpired(retentionDays: 14, store: store, dryRun: false), 1)
        XCTAssertNil(store.turnCheckpoint(id: oldCkpt.id, sessionID: sessionID))
        XCTAssertNotNil(store.turnCheckpoint(id: freshCkpt.id, sessionID: sessionID))

        let oldRef = TurnCheckpointEngine.refPrefix(sessionID: sessionID, checkpointID: oldCkpt.id) + "/before"
        let verifyOld = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "rev-parse", "--verify", oldRef], timeout: 10)
        XCTAssertFalse(verifyOld.succeeded, "Expired hidden git ref must be deleted")

        let freshRef = TurnCheckpointEngine.refPrefix(sessionID: sessionID, checkpointID: freshCkpt.id) + "/after"
        let verifyFresh = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "rev-parse", "--verify", freshRef], timeout: 10)
        XCTAssertTrue(verifyFresh.succeeded, "Fresh hidden git ref must be preserved")
    }

    func testPathValidationAndPrivateLocalExclusionAndOffMainPool() throws {
        XCTAssertThrowsError(try TurnCheckpointEngine.validateRelativePath("../escape.txt"))
        XCTAssertThrowsError(try TurnCheckpointEngine.validateRelativePath("/etc/passwd"))
        XCTAssertThrowsError(try TurnCheckpointEngine.validateRelativePath(".git/config"))
        XCTAssertThrowsError(try TurnCheckpointEngine.validateRelativePath("sub/.git/hooks/pre-commit"))
        XCTAssertNoThrow(try TurnCheckpointEngine.validateRelativePath("Sources/Cantrip/TurnCheckpoints.swift"))

        // Private Local UUID must never write checkpoints to SQLite.
        let repo = try makeTempRepo()
        let store = try makeTempStore()
        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        try "private change\n".write(to: repo.appendingPathComponent("hello.swift"), atomically: true, encoding: .utf8)
        let privateResult = try TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline, sessionID: ChatSession.privateLocalID, messageID: UUID(), store: store
        )
        XCTAssertNil(privateResult)
        XCTAssertTrue(store.turnCheckpoints(sessionID: ChatSession.privateLocalID).isEmpty)

        // Work pool must execute strictly off the main thread.
        let exp = expectation(description: "workPool runs off main thread")
        TurnCheckpointEngine.workPool.async {
            XCTAssertFalse(Thread.isMainThread)
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5)
    }

    func testRevertRefusesSymlinkSubstitutedDirectoryAndDeleteSessionScrubsHiddenRefs() throws {
        let repo = try makeTempRepo()
        let outside = try makeTempDir("cantrip-outside-target")
        let outsideSentinel = outside.appendingPathComponent("secret.txt")
        try "do not touch\n".write(to: outsideSentinel, atomically: true, encoding: .utf8)

        let store = try makeTempStore()
        let sessionID = UUID()

        // Create nested file inside repo, commit it, then edit it in a turn checkpoint.
        let subDir = repo.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        try "original\n".write(to: subDir.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        _ = try git(repo, ["add", "nested/secret.txt"])
        _ = try git(repo, ["commit", "-m", "add nested"])

        let baseline = try XCTUnwrap(TurnCheckpointEngine.captureBaseline(workdir: repo.path))
        try "agent edited\n".write(to: subDir.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        let ckpt = try XCTUnwrap(TurnCheckpointEngine.finalizeCheckpoint(
            baseline: baseline, sessionID: sessionID, messageID: UUID(), store: store
        ))

        // Replace `nested/` with a symlink pointing outside `repoRoot`; O_NOFOLLOW revert MUST refuse it.
        try FileManager.default.removeItem(at: subDir)
        try FileManager.default.createSymbolicLink(at: subDir, withDestinationURL: outside)
        XCTAssertThrowsError(try TurnCheckpointEngine.revert(
            checkpoint: ckpt, scope: "file", path: "nested/secret.txt", force: true, store: store
        ))
        XCTAssertEqual(try String(contentsOf: outsideSentinel, encoding: .utf8), "do not touch\n")

        // Entering Private mode (`revokeSession` + `deleteSession`) MUST scrub BOTH SQLite rows AND hidden git refs.
        store.revokeSession(sessionID)
        try store.deleteSession(sessionID)
        XCTAssertTrue(store.allTurnCheckpointsForScrubbing(sessionID: sessionID).isEmpty)
        let refPrefix = TurnCheckpointEngine.refPrefix(sessionID: sessionID, checkpointID: ckpt.id)
        for suffix in ["before", "after"] {
            let verify = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "rev-parse", "--verify", "\(refPrefix)/\(suffix)"], timeout: 10)
            XCTAssertFalse(verify.succeeded, "Private-mode deleteSession must scrub hidden ref \(refPrefix)/\(suffix)")
        }
    }
}
