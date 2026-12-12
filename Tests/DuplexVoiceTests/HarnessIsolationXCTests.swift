import Foundation
import XCTest
@testable import Cantrip

final class HarnessIsolationXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-harness-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func git(_ args: [String], in repo: String) throws -> String {
        let res = try ProcessRunner.run("/usr/bin/git", ["-C", repo] + args, errorOutput: .merge, timeout: 30)
        XCTAssertTrue(res.succeeded, "git \(args.joined(separator: " ")) failed: \(res.text)")
        return res.text
    }

    private func makeRepoWithoutGitignore(_ name: String = "repo") throws -> URL {
        let repo = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo.path)
        try git(["config", "user.name", "Harness Test"], in: repo.path)
        try git(["config", "user.email", "harness@example.com"], in: repo.path)
        try "hello\n".write(to: repo.appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try "keep\n".write(to: repo.appendingPathComponent("rename_me.txt"), atomically: true, encoding: .utf8)
        try "delete\n".write(to: repo.appendingPathComponent("delete_me.txt"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo.path)
        try git(["commit", "-q", "-m", "Initial commit"], in: repo.path)
        return repo
    }

    private func writePycacheArtifacts(in root: URL) throws {
        let pycache = root.appendingPathComponent("Scripts/__pycache__", isDirectory: true)
        try FileManager.default.createDirectory(at: pycache, withIntermediateDirectories: true)
        try Data([0xCB, 0x0D, 0x0D, 0x0A]).write(
            to: pycache.appendingPathComponent("cantrip-verifycpython-314.pyc")
        )
        try Data([0x01, 0x02]).write(to: root.appendingPathComponent("loose.pyc"))
    }

    // MARK: - 1. Python Bytecode Filtering in ChildTabGit & ChildTabMerge

    func testChildTabGitIgnoresPythonBytecodePaths() {
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("__pycache__/"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("Scripts/__pycache__/"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("Scripts/__pycache__/cantrip-verifycpython-314.pyc"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("./a/b/__pycache__/mod.cpython-314.pyc"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("Scripts/__pycache__"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("helper.pyc"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("nested/HELPER.PYC"))
        XCTAssertTrue(ChildTabGit.isIgnoredBytecodePath("nested/helper.pyo"))

        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("Scripts/check.py"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("Scripts/cantrip-verify"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("__pycache__/notes.txt"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("Scripts/__pycache__/README.md"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("my__pycache__file.py"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath("notes.pyc.txt"))
        XCTAssertFalse(ChildTabGit.isIgnoredBytecodePath(""))
    }

    func testChildTabGitPreservesNonBytecodeInPycacheTrackedBytecodeAndRefusesSymlinkCleanup() throws {
        let repo = try makeRepoWithoutGitignore("repo-safety")
        // Commit a tracked .pyc file in HEAD to verify tracked modifications are never suppressed.
        try Data([0x10]).write(to: repo.appendingPathComponent("tracked.pyc"))
        try git(["add", "tracked.pyc"], in: repo.path)
        try git(["commit", "-q", "-m", "Track a pyc fixture"], in: repo.path)

        let worktree = tempRoot.appendingPathComponent("wt-safety", isDirectory: true).path
        let branch = "cantrip/child/safety-checks-112233"
        let base = try ChildTabGit.createWorktree(repo: repo.path, branch: branch, path: worktree)

        // 1. Tracked .pyc modification MUST still count as dirty and appear in changedFiles.
        try Data([0x20]).write(to: URL(fileURLWithPath: worktree).appendingPathComponent("tracked.pyc"))
        XCTAssertTrue(ChildTabGit.isDirty(worktree), "Tracked .pyc edit must not be hidden")
        XCTAssertTrue(ChildTabGit.changedFiles(worktree).contains("tracked.pyc"))
        XCTAssertEqual(ChildTabGit.commitLeftovers(worktree: worktree, title: "Update tracked pyc"), .committed)
        XCTAssertFalse(ChildTabGit.isDirty(worktree))

        // 2. Non-bytecode file inside __pycache__/ MUST NOT be ignored or deleted.
        let pycacheDir = URL(fileURLWithPath: worktree).appendingPathComponent("Scripts/__pycache__", isDirectory: true)
        try FileManager.default.createDirectory(at: pycacheDir, withIntermediateDirectories: true)
        let notesFile = pycacheDir.appendingPathComponent("notes.txt")
        try "keep these notes\n".write(to: notesFile, atomically: true, encoding: .utf8)
        XCTAssertTrue(ChildTabGit.isDirty(worktree), "__pycache__/notes.txt must remain visible as dirty")
        XCTAssertTrue(ChildTabGit.changedFiles(worktree).contains("Scripts/__pycache__/notes.txt"))
        XCTAssertFalse(ChildTabGit.cleanup(repo: repo.path, worktree: worktree, branch: branch, force: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notesFile.path), "__pycache__/notes.txt must never be deleted")
        try FileManager.default.removeItem(at: notesFile)

        // 3. Symlinked __pycache__ directory pointing outside the worktree must never traverse via openat(O_NOFOLLOW).
        let outsideDir = tempRoot.appendingPathComponent("outside-target", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        let outsidePyc = outsideDir.appendingPathComponent("victim.pyc")
        try Data([0x42]).write(to: outsidePyc)
        let symlinkCache = URL(fileURLWithPath: worktree).appendingPathComponent("linked/__pycache__")
        try FileManager.default.createDirectory(at: symlinkCache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkCache, withDestinationURL: outsideDir)

        // A symlink named __pycache__ is not a directory with trailing slash: stays dirty and cleanup(force: false) refuses.
        XCTAssertTrue(ChildTabGit.isDirty(worktree))
        XCTAssertFalse(ChildTabGit.cleanup(repo: repo.path, worktree: worktree, branch: branch, force: false, landed: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsidePyc.path), "Symlinked __pycache__ must never unlink files outside worktree")
        XCTAssertTrue(ChildTabGit.cleanup(repo: repo.path, worktree: worktree, branch: branch, force: true, landed: true))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsidePyc.path))
        // 4. Pathspec-magic-shaped filename (e.g. `:(glob)**`) must be staged literally and never pull in untracked .pyc files.
        let magicRepo = try makeRepoWithoutGitignore("repo-pathspec-magic")
        let magicTree = tempRoot.appendingPathComponent("wt-pathspec-magic", isDirectory: true).path
        let magicBranch = "cantrip/child/pathspec-magic-445566"
        _ = try ChildTabGit.createWorktree(repo: magicRepo.path, branch: magicBranch, path: magicTree)
        try writePycacheArtifacts(in: URL(fileURLWithPath: magicTree))
        try "literal\n".write(
            to: URL(fileURLWithPath: magicTree).appendingPathComponent(":(glob)**"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertEqual(ChildTabGit.commitLeftovers(worktree: magicTree, title: "Literal pathspec filename"), .committed)
        let magicCommitted = try git(["diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD"], in: magicTree)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(magicCommitted, [":(glob)**"])
        XCTAssertFalse(magicCommitted.contains(where: { ChildTabGit.isIgnoredBytecodePath($0) }))

        // 5. Replacing a worktree path with a symlink to an external directory with .pyc files must never delete outside files (O_NOFOLLOW on root).
        let externalRepo = try makeRepoWithoutGitignore("repo-root-symlink")
        let externalPyc = externalRepo.appendingPathComponent("external.pyc")
        try Data([0x77]).write(to: externalPyc)
        let symlinkRoot = tempRoot.appendingPathComponent("wt-root-symlink")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: externalRepo)
        _ = ChildTabGit.cleanup(repo: magicRepo.path, worktree: symlinkRoot.path, branch: nil, force: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalPyc.path), "Root O_NOFOLLOW must refuse deleting .pyc via symlinked worktree root")
        XCTAssertTrue(ChildTabGit.cleanup(repo: magicRepo.path, worktree: magicTree, branch: magicBranch, force: false, landed: true))
        XCTAssertEqual(base.baseBranch, "main")
    }

    func testChildTabGitDirtyCommitLeftoversAndCleanupIgnorePythonBytecodeWithoutGitignore() throws {
        let repo = try makeRepoWithoutGitignore("repo-leftovers")
        let worktree = tempRoot.appendingPathComponent("wt-leftovers", isDirectory: true).path
        let branch = "cantrip/child/pycache-filter-a1b2c3"
        let base = try ChildTabGit.createWorktree(repo: repo.path, branch: branch, path: worktree)

        // 1. Only untracked __pycache__/*.pyc and loose *.pyc -> clean, zero leftover commit!
        try writePycacheArtifacts(in: URL(fileURLWithPath: worktree))
        XCTAssertFalse(ChildTabGit.isDirty(worktree), "Only Python bytecode must not mark worktree dirty")
        XCTAssertTrue(ChildTabGit.changedFiles(worktree).isEmpty)
        XCTAssertTrue(ChildTabGit.changedSince(repo: worktree, base: base.baseCommit, committed: false).isEmpty)
        XCTAssertEqual(ChildTabGit.progress(worktree: worktree, base: base.baseCommit)?.untracked, [])
        XCTAssertEqual(ChildTabGit.commitLeftovers(worktree: worktree, title: "Should not commit"), .none)
        XCTAssertEqual(ChildTabGit.commitsAhead(repo: repo.path, base: base.baseCommit, branch: branch), 0)

        // 2. Real edits + staged rename + deletion + untracked __pycache__ + accidentally staged .pyc:
        //    commitLeftovers commits ONLY real changes and excludes every .pyc / __pycache__ file.
        try "updated\n".write(to: URL(fileURLWithPath: worktree).appendingPathComponent("base.txt"), atomically: true, encoding: .utf8)
        try "brand new\n".write(to: URL(fileURLWithPath: worktree).appendingPathComponent("new_file.txt"), atomically: true, encoding: .utf8)
        try git(["mv", "rename_me.txt", "renamed.txt"], in: worktree)
        try FileManager.default.removeItem(atPath: worktree + "/delete_me.txt")
        try Data([0x99]).write(to: URL(fileURLWithPath: worktree).appendingPathComponent("staged.pyc"))
        try git(["add", "staged.pyc"], in: worktree)

        XCTAssertTrue(ChildTabGit.isDirty(worktree))
        XCTAssertEqual(ChildTabGit.commitLeftovers(worktree: worktree, title: "Real child work"), .committed)
        XCTAssertFalse(ChildTabGit.isDirty(worktree), "Worktree must read clean after real leftovers commit")
        XCTAssertEqual(ChildTabGit.commitsAhead(repo: repo.path, base: base.baseCommit, branch: branch), 1)

        let committedFiles = try git(["diff-tree", "--no-commit-id", "--name-only", "-r", "HEAD"], in: worktree)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(committedFiles), Set(["base.txt", "new_file.txt", "rename_me.txt", "renamed.txt", "delete_me.txt"]))
        XCTAssertFalse(committedFiles.contains(where: { ChildTabGit.isIgnoredBytecodePath($0) }))

        // 3. Cleanup refuses when a real untracked file exists, but succeeds when only untracked bytecode exists.
        try "keep me\n".write(to: URL(fileURLWithPath: worktree).appendingPathComponent("real_untracked.txt"), atomically: true, encoding: .utf8)
        XCTAssertFalse(ChildTabGit.cleanup(repo: repo.path, worktree: worktree, branch: branch, force: false))
        XCTAssertTrue(FileManager.default.fileExists(atPath: worktree))
        try FileManager.default.removeItem(atPath: worktree + "/real_untracked.txt")

        XCTAssertTrue(ChildTabGit.cleanup(repo: repo.path, worktree: worktree, branch: branch, force: false, landed: true))
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree))
        XCTAssertFalse(ChildTabGit.branchExists(repo.path, branch))
    }

    func testChildTabBusyMergeSucceedsWhenParentAndChildBothHaveUntrackedPycache() throws {
        let savedOverride = ChildTabMerge.preMergeCheckOverride
        ChildTabMerge.preMergeCheckOverride = { _, _ in .skipped }
        defer { ChildTabMerge.preMergeCheckOverride = savedOverride }

        let repo = try makeRepoWithoutGitignore("repo-busy-pycache")
        let worktree = tempRoot.appendingPathComponent("wt-busy-pycache", isDirectory: true).path
        let branch = "cantrip/child/busy-pycache-d4e5f6"
        let base = try ChildTabGit.createWorktree(repo: repo.path, branch: branch, path: worktree)

        // Reproduce the exact stall: untracked Scripts/__pycache__/cantrip-verifycpython-314.pyc
        // exists in BOTH parent checkout and child worktree in a repo without .gitignore.
        try writePycacheArtifacts(in: repo)
        try writePycacheArtifacts(in: URL(fileURLWithPath: worktree))
        try "child change\n".write(
            to: URL(fileURLWithPath: worktree).appendingPathComponent("feature.txt"),
            atomically: true,
            encoding: .utf8
        )

        var record = ChildTab(
            id: UUID(),
            parentID: UUID(),
            queueItemID: UUID(),
            title: "Add feature without pycache stall",
            prompt: "Add feature.txt",
            parentTitle: "Cantrip",
            createdAt: Date(),
            updatedAt: Date()
        )
        record.repoRoot = repo.path
        record.worktree = worktree
        record.branch = branch
        record.baseBranch = base.baseBranch
        record.baseCommit = base.baseCommit
        record.state = .finished

        let result = ChildTabMerge.performWhileBusy(record)
        XCTAssertEqual(result.state, .merged, "Untracked __pycache__/*.pyc must never block busy merge: \(result.note ?? "nil")")
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("feature.txt"), encoding: .utf8), "child change\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: worktree), "Child worktree should be cleaned up after merge")

        let mergedFiles = try git(["diff", "--name-only", "HEAD~1", "HEAD"], in: repo.path)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(mergedFiles, ["feature.txt"])
    }

    // MARK: - 2. PYTHONDONTWRITEBYTECODE=1 in Gate, Hook, and Predicate Environments

    func testGateHookAndPredicateChildEnvironmentsSetPythonDontWriteBytecode() async throws {
        // Direct environment builders.
        XCTAssertEqual(GoalPredicateEvaluator.scrubbedCommandEnvironment()["PYTHONDONTWRITEBYTECODE"], "1")
        XCTAssertEqual(PreMergeGateLoader.commandEnvironment(gateID: "make-check", baseCommit: nil)["PYTHONDONTWRITEBYTECODE"], "1")
        XCTAssertEqual(CantripHookEngine.hookEnvironment()["PYTHONDONTWRITEBYTECODE"], "1")
        XCTAssertEqual(TieredGatesEngine.commandGateEnvironment(tier: .ship, gateID: "lint")["PYTHONDONTWRITEBYTECODE"], "1")

        let sanitized = WorkspaceSandbox.sanitizedEnvironment(
            from: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
            mode: .workspaceWriteOffline,
            privateTempDir: tempRoot.path
        )
        XCTAssertEqual(sanitized["PYTHONDONTWRITEBYTECODE"], "1")

        // Real subprocess check 1: Pre-merge gate (`make check`) runs Python importing a local module
        // and verifies PYTHONDONTWRITEBYTECODE=1 is present and produces zero __pycache__ files.
        let gateRepo = try makeRepoWithoutGitignore("repo-premerge-env")
        try "VALUE = 42\n".write(to: gateRepo.appendingPathComponent("helper_mod.py"), atomically: true, encoding: .utf8)
        let checkScript = """
        import os, sys
        import helper_mod
        assert os.environ.get("PYTHONDONTWRITEBYTECODE") == "1", f"missing env: {os.environ.get('PYTHONDONTWRITEBYTECODE')!r}"
        assert sys.dont_write_bytecode is True
        assert helper_mod.VALUE == 42
        print("PREMERGE_ENV_OK")
        """
        try checkScript.write(to: gateRepo.appendingPathComponent("check_env.py"), atomically: true, encoding: .utf8)
        let makefile = """
        .PHONY: check
        check:
        \t@/usr/bin/python3 check_env.py
        """
        try makefile.write(to: gateRepo.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: gateRepo.path)
        try git(["commit", "-q", "-m", "Add pre-merge python check"], in: gateRepo.path)

        let savedEnabled = ChildTabMerge.preMergeCheckEnabled
        let savedOverride = ChildTabMerge.preMergeCheckOverride
        ChildTabMerge.preMergeCheckEnabled = true
        ChildTabMerge.preMergeCheckOverride = nil
        defer {
            ChildTabMerge.preMergeCheckEnabled = savedEnabled
            ChildTabMerge.preMergeCheckOverride = savedOverride
        }
        let preMergeResult = ChildTabMerge.runPreMergeCheck(in: gateRepo.path, baseCommit: nil)
        XCTAssertEqual(preMergeResult, .passed(label: "make check"))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: gateRepo.appendingPathComponent("__pycache__").path),
            "Pre-merge check must not generate __pycache__"
        )

        // Real subprocess check 2: CantripHookEngine global PreMerge hook receives PYTHONDONTWRITEBYTECODE=1.
        let hookDir = tempRoot.appendingPathComponent("hooks-env", isDirectory: true)
        try FileManager.default.createDirectory(at: hookDir, withIntermediateDirectories: true)
        let hookScript = hookDir.appendingPathComponent("check-hook-env.sh")
        try """
        #!/bin/sh
        if [ "$PYTHONDONTWRITEBYTECODE" != "1" ]; then
          echo '{"decision":"block","reason":"missing PYTHONDONTWRITEBYTECODE"}'
          exit 0
        fi
        echo '{"decision":"allow"}'
        """.write(to: hookScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScript.path)

        let hookStore = CantripHooksStore(
            globalFileURL: hookDir.appendingPathComponent("hooks.json"),
            trustFileURL: hookDir.appendingPathComponent("hooks-trust.json"),
            logFileURL: hookDir.appendingPathComponent("hooks-log.json")
        )
        _ = try hookStore.saveGlobal { doc in
            doc.enabled = true
            doc.hooks = [
                CantripHookDefinition(
                    id: "check-pybytecode-env",
                    name: "Verify PYTHONDONTWRITEBYTECODE",
                    enabled: true,
                    events: [.preMerge],
                    action: .command,
                    command: hookScript.path,
                    arguments: [],
                    timeoutSeconds: 10,
                    onError: .failClosed
                )
            ]
        }
        let hookEngine = CantripHookEngine(store: hookStore)
        let hookOutcome = hookEngine.runPreMergeGate(
            worktree: gateRepo.path,
            baseCommit: nil,
            tabID: nil,
            files: ["check_env.py"],
            summary: nil
        )
        XCTAssertFalse(hookOutcome.blocked, "Hook should observe PYTHONDONTWRITEBYTECODE=1: \(hookOutcome.reason ?? "")")

        // Real subprocess check 3: TieredGatesEngine sandboxed ship gate receives PYTHONDONTWRITEBYTECODE=1.
        let tieredRepo = try makeRepoWithoutGitignore("repo-tiered-env")
        let scriptsDir = tieredRepo.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        let tieredScript = scriptsDir.appendingPathComponent("verify-env.sh")
        try """
        #!/bin/sh
        [ "$PYTHONDONTWRITEBYTECODE" = "1" ] || { echo "PYTHONDONTWRITEBYTECODE missing"; exit 1; }
        echo "TIERED_ENV_OK"
        """.write(to: tieredScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tieredScript.path)

        let tieredConfig = TieredGatesConfig(
            innerLoop: [],
            shipGate: [
                TieredCommandGate(
                    id: "pybytecode-env",
                    label: "Verify PYTHONDONTWRITEBYTECODE in sandbox",
                    paths: ["**"],
                    script: "scripts/verify-env.sh"
                )
            ]
        )
        try FileManager.default.createDirectory(
            at: tieredRepo.appendingPathComponent(".cantrip", isDirectory: true),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(tieredConfig).write(to: tieredRepo.appendingPathComponent(".cantrip/gates.json"))
        try git(["add", "-A"], in: tieredRepo.path)
        try git(["commit", "-q", "-m", "Add tiered env gate"], in: tieredRepo.path)

        let tieredEngine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")),
            stampStore: TieredGateStampStore(directoryURL: tempRoot.appendingPathComponent("stamps", isDirectory: true)),
            telemetryStore: HarnessTelemetryStore(
                fileURL: tempRoot.appendingPathComponent("telemetry.jsonl"),
                keyURL: tempRoot.appendingPathComponent("hmac.key")
            ),
            testLogDirOverride: tempRoot.appendingPathComponent("logs", isDirectory: true),
            approvalOverride: .automatic
        )
        let loaded = try tieredEngine.loadConfig(in: tieredRepo.path)
        try tieredEngine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let report = try await tieredEngine.run(in: tieredRepo.path, tier: .ship, useCache: false, includeSpecialists: false)
        XCTAssertTrue(report.passed, "Tiered ship gate must observe PYTHONDONTWRITEBYTECODE=1: \(report.entries)")
    }

    // MARK: - 3. Live Host Application Support / policy.json Isolation

    func testHostPolicyAndPrivacyGateStayIsolatedFromLiveApplicationSupport() {
        let liveUserHome: String = {
            if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
                return URL(fileURLWithPath: String(cString: dir)).standardizedFileURL.path
            }
            return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        }()
        let liveAppSupport = liveUserHome + "/Library/Application Support/Cantrip"

        XCTAssertFalse(
            AgentPolicyStore.shared.url.standardizedFileURL.path.hasPrefix(liveAppSupport),
            "AgentPolicyStore.shared leaked into live Application Support: \(AgentPolicyStore.shared.url.path)"
        )
        XCTAssertFalse(
            AgentPolicyStore.shared.exists,
            "Fresh xctest policy store must start empty without host policy.json"
        )
        XCTAssertEqual(AgentPolicyStore.shared.current(), .starter)
        XCTAssertEqual(
            PrivacyGate.shared.settings.mode,
            .enforce,
            "PrivacyGate.shared must match fresh CI default (.enforce), not host policy.json"
        )
        XCTAssertNil(
            PrivacyGate.shared.privateLocal(),
            "PrivacyGate.shared.privateLocal must stay isolated from host UserDefaults"
        )
    }
}
