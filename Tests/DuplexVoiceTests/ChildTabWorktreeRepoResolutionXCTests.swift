import Foundation
import XCTest
@testable import Cantrip

/// Linked git worktrees (`.git` regular files) must never be selected as standalone `repoRoot`
/// targets for child-tab fork/merge, and mentions or workdirs inside a linked worktree must
/// resolve via `.git` / `--git-common-dir` back to the primary repository checkout.
final class ChildTabWorktreeRepoResolutionXCTests: XCTestCase {
    private var tempRoot: URL!

    private final class FixtureBackend: Backend {
        var prompts: [String] = []
        var workdirs: [String] = []
        var sink: ((BackendEvent) -> Void)?

        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            workdirs.append(workdir)
            sink = onEvent
        }
        func cancel() {}
        func reset() {}
        func finish(_ text: String) {
            let current = sink
            sink = nil
            current?(.textDelta(text))
            current?(.done)
        }
    }

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-worktree-repo-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        ChildTabRepositories.setScanRootsForTesting(nil)
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    private func canonical(_ path: String) -> String {
        StorageUpkeep.resolved(path)
    }

    @discardableResult
    private func git(
        _ arguments: [String],
        in directory: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let result = try ProcessRunner.run(
            "/usr/bin/git",
            ["-C", directory.path] + arguments,
            errorOutput: .merge,
            timeout: 30
        )
        XCTAssertTrue(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.text)", file: file, line: line)
        return result.text
    }

    private func initPrimaryRepo(at directory: URL, initialFiles: [String: String] = ["base.txt": "main-base\n"]) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: directory)
        try git(["config", "user.name", "Worktree Repo Test"], in: directory)
        try git(["config", "user.email", "worktree-test@example.com"], in: directory)
        for (relPath, content) in initialFiles.sorted(by: { $0.key < $1.key }) {
            let fileURL = directory.appendingPathComponent(relPath)
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        try git(["add", "-A"], in: directory)
        try git(["commit", "-q", "-m", "Initial commit"], in: directory)
    }

    @MainActor
    private func waitUntil(_ what: String, timeout: TimeInterval = 20, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for \(what)")
    }

    func testAllAndNamesExcludeLinkedWorktreesWhileMappingAliases() throws {
        let codingRoot = tempRoot.appendingPathComponent("Coding", isDirectory: true)
        let projectsRoot = tempRoot.appendingPathComponent("Projects", isDirectory: true)
        try FileManager.default.createDirectory(at: codingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectsRoot, withIntermediateDirectories: true)

        let alpha = codingRoot.appendingPathComponent("alpha", isDirectory: true)
        let beta = projectsRoot.appendingPathComponent("beta", isDirectory: true)
        try initPrimaryRepo(at: alpha)
        try initPrimaryRepo(at: beta)

        let alphaFeature = codingRoot.appendingPathComponent("alpha-feature", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/side", alphaFeature.path], in: alpha)

        let alphaRelative = codingRoot.appendingPathComponent("alpha-relative", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/relative", alphaRelative.path], in: alpha)
        // Rewrite `.git` file to a relative `gitdir:` reference to verify relative-path worktrees too.
        try "gitdir: ../alpha/.git/worktrees/alpha-relative\n"
            .write(to: alphaRelative.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        let bareRepo = projectsRoot.appendingPathComponent("bare.git", isDirectory: true)
        try git(["clone", "-q", "--bare", alpha.path, bareRepo.path], in: projectsRoot)
        let bareWorktree = codingRoot.appendingPathComponent("bare-wt", isDirectory: true)
        let bareAdd = try ProcessRunner.run(
            "/usr/bin/git",
            ["--git-dir=\(bareRepo.path)", "worktree", "add", "-q", "-b", "bare-feat", bareWorktree.path],
            errorOutput: .merge,
            timeout: 30
        )
        XCTAssertTrue(bareAdd.succeeded, "bare worktree add failed: \(bareAdd.text)")

        ChildTabRepositories.setScanRootsForTesting([codingRoot, projectsRoot])

        XCTAssertEqual(ChildTabRepositories.all(), [alpha.path, beta.path])
        XCTAssertEqual(ChildTabRepositories.names(), ["alpha", "beta"])
        XCTAssertEqual(ChildTabRepositories.path(named: " alpha "), alpha.path)
        XCTAssertEqual(ChildTabRepositories.path(named: "beta"), beta.path)
        XCTAssertEqual(ChildTabRepositories.path(named: "alpha-feature"), alpha.path)
        XCTAssertEqual(ChildTabRepositories.path(named: "alpha-relative"), alpha.path)
        XCTAssertNil(ChildTabRepositories.path(named: "bare-wt"))
        XCTAssertNil(ChildTabRepositories.path(named: "bare.git"))
    }

    @MainActor
    func testMentionedInResolvesLinkedWorktreeMentionsToPrimaryWithoutPrefixCollisions() throws {
        let codingRoot = tempRoot.appendingPathComponent("Coding", isDirectory: true)
        try FileManager.default.createDirectory(at: codingRoot, withIntermediateDirectories: true)

        let alpha = codingRoot.appendingPathComponent("alpha", isDirectory: true)
        let engine = codingRoot.appendingPathComponent("engine", isDirectory: true)
        try initPrimaryRepo(at: alpha)
        try initPrimaryRepo(at: engine)

        // Deliberate prefix collision: `alpha-wt` starts with `alpha`, but belongs to `engine`.
        let alphaPrefixedEngineWt = codingRoot.appendingPathComponent("alpha-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/engine-prefix", alphaPrefixedEngineWt.path], in: engine)

        let engineSide = codingRoot.appendingPathComponent("engine-side", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/engine-side", engineSide.path], in: engine)

        let bareRepo = tempRoot.appendingPathComponent("bare.git", isDirectory: true)
        try git(["clone", "-q", "--bare", alpha.path, bareRepo.path], in: tempRoot)
        let bareWt = codingRoot.appendingPathComponent("bare-wt", isDirectory: true)
        let bareAdd = try ProcessRunner.run(
            "/usr/bin/git",
            ["--git-dir=\(bareRepo.path)", "worktree", "add", "-q", "-b", "bare-feat", bareWt.path],
            errorOutput: .merge,
            timeout: 30
        )
        XCTAssertTrue(bareAdd.succeeded, "bare worktree add failed: \(bareAdd.text)")

        ChildTabRepositories.setScanRootsForTesting([codingRoot])
        // Warm cache BEFORE creating an external linked worktree outside scanRoots.
        XCTAssertEqual(ChildTabRepositories.all(), [alpha.path, engine.path])

        let externalWt = tempRoot.appendingPathComponent("external/side-wt", isDirectory: true)
        try FileManager.default.createDirectory(at: externalWt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try git(["worktree", "add", "-q", "-b", "feat/external", externalWt.path], in: alpha)
        let externalSub = externalWt.appendingPathComponent("Sources/Core", isDirectory: true)
        try FileManager.default.createDirectory(at: externalSub, withIntermediateDirectories: true)

        XCTAssertEqual(
            ChildTabRepositories.repository(mentionedIn: ["cd \(alphaPrefixedEngineWt.path) && swift test"]),
            engine.path,
            "linked worktree named alpha-wt must resolve to its primary (engine), never prefix-match alpha"
        )
        XCTAssertEqual(
            ChildTabRepositories.repository(mentionedIn: [
                "cd \(engineSide.path) && make",
                "\(engineSide.path)/Sources/Main.swift",
            ]),
            engine.path
        )
        XCTAssertEqual(
            ChildTabRepositories.repository(mentionedIn: [
                "cd \(canonical(engineSide.path)) && git status",
            ]),
            engine.path
        )
        XCTAssertEqual(
            ChildTabRepositories.repository(mentionedIn: [
                "cd \(externalSub.path) && swift build",
            ]),
            alpha.path,
            "uncached external linked worktree should resolve back to primary checkout"
        )
        XCTAssertNil(ChildTabRepositories.repository(mentionedIn: ["cd \(bareWt.path) && ls"]))
        XCTAssertNil(ChildTabRepositories.repository(mentionedIn: ["ls /tmp"]))
        XCTAssertEqual(
            ChildTabCoordinator.handoffRepo("Fix bug in \(engineSide.path)/Sources/App.swift"),
            "engine"
        )
    }

    func testToplevelAndCoordinatorRepositoryMapWorktreesWhileProtectingCantripWorktreesAndSubmodules() throws {
        let codingRoot = tempRoot.appendingPathComponent("Coding", isDirectory: true)
        let worktreesRoot = tempRoot.appendingPathComponent("worktrees", isDirectory: true)
        let plainDir = tempRoot.appendingPathComponent("plain", isDirectory: true)
        try FileManager.default.createDirectory(at: codingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreesRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: plainDir, withIntermediateDirectories: true)

        let alpha = codingRoot.appendingPathComponent("alpha", isDirectory: true)
        try initPrimaryRepo(at: alpha, initialFiles: [
            "base.txt": "main-base\n",
            "Sources/Core/core.swift": "// core\n",
        ])

        let submodSource = tempRoot.appendingPathComponent("submod-source", isDirectory: true)
        try initPrimaryRepo(at: submodSource, initialFiles: ["sub.txt": "sub\n"])
        try git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", submodSource.path, "vendor/submod"], in: alpha)
        try git(["commit", "-q", "-m", "Add submodule"], in: alpha)
        let submodDir = alpha.appendingPathComponent("vendor/submod", isDirectory: true)

        let alphaFeature = codingRoot.appendingPathComponent("alpha-feature", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/subdir", alphaFeature.path], in: alpha)
        let featureOnlySubdir = alphaFeature.appendingPathComponent("Sources/OnlyFeature", isDirectory: true)
        try FileManager.default.createDirectory(at: featureOnlySubdir, withIntermediateDirectories: true)
        try "// feature only\n".write(to: featureOnlySubdir.appendingPathComponent("only.swift"), atomically: true, encoding: .utf8)

        let cantripChildWt = worktreesRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "cantrip/child/existing", cantripChildWt.path], in: alpha)

        let bareRepo = tempRoot.appendingPathComponent("bare.git", isDirectory: true)
        try git(["clone", "-q", "--bare", alpha.path, bareRepo.path], in: tempRoot)
        let bareWt = codingRoot.appendingPathComponent("bare-wt", isDirectory: true)
        let bareAdd = try ProcessRunner.run(
            "/usr/bin/git",
            ["--git-dir=\(bareRepo.path)", "worktree", "add", "-q", "-b", "bare-feat", bareWt.path],
            errorOutput: .merge,
            timeout: 30
        )
        XCTAssertTrue(bareAdd.succeeded, "bare worktree add failed: \(bareAdd.text)")

        ChildTabRepositories.setScanRootsForTesting([codingRoot])
        let canonicalAlpha = canonical(alpha.path)

        // ChildTabGit.toplevel resolves primary, linked worktree, bare worktree, and submodule properly.
        XCTAssertEqual(ChildTabGit.toplevel(alpha.path), canonicalAlpha)
        XCTAssertEqual(ChildTabGit.toplevel(alpha.appendingPathComponent("Sources/Core").path), canonicalAlpha)
        XCTAssertEqual(ChildTabGit.toplevel(alphaFeature.path), canonicalAlpha)
        XCTAssertEqual(ChildTabGit.toplevel(alphaFeature.appendingPathComponent("Sources/Core").path), canonicalAlpha)
        XCTAssertNil(ChildTabGit.toplevel(bareWt.path))
        XCTAssertEqual(ChildTabGit.toplevel(submodDir.path), canonical(submodDir.path))

        // ChildTabCoordinator.repository resolves linked worktree workdirs and mentions to primary.
        let fromWorktreeRoot = ChildTabCoordinator.repository(
            workdir: alphaFeature.path,
            planRepo: nil,
            activity: [],
            worktreesRoot: worktreesRoot
        )
        XCTAssertEqual(fromWorktreeRoot?.root, canonicalAlpha)
        XCTAssertEqual(fromWorktreeRoot?.subpath, "")

        let fromSharedSubdir = ChildTabCoordinator.repository(
            workdir: alphaFeature.appendingPathComponent("Sources/Core").path,
            planRepo: nil,
            activity: [],
            worktreesRoot: worktreesRoot
        )
        XCTAssertEqual(fromSharedSubdir?.root, canonicalAlpha)
        XCTAssertEqual(fromSharedSubdir?.subpath, "Sources/Core")

        let fromFeatureOnlySubdir = ChildTabCoordinator.repository(
            workdir: featureOnlySubdir.path,
            planRepo: nil,
            activity: [],
            worktreesRoot: worktreesRoot
        )
        XCTAssertEqual(fromFeatureOnlySubdir?.root, canonicalAlpha)
        XCTAssertEqual(fromFeatureOnlySubdir?.subpath, "")

        // Cantrip's own child worktree must still return nil (cannot nest child tabs).
        XCTAssertNil(ChildTabCoordinator.repository(
            workdir: cantripChildWt.path,
            planRepo: "alpha",
            activity: ["cd \(alpha.path) && make"],
            worktreesRoot: worktreesRoot
        ))

        // Bare-repo linked worktree must never resolve as a standalone repoRoot.
        XCTAssertNil(ChildTabCoordinator.repository(
            workdir: bareWt.path,
            planRepo: nil,
            activity: [],
            worktreesRoot: worktreesRoot
        ))

        // Activity and planRepo mentioning a linked worktree resolve back to the primary checkout.
        let fromActivity = ChildTabCoordinator.repository(
            workdir: plainDir.path,
            planRepo: nil,
            activity: ["cd \(alphaFeature.path) && make", "\(alphaFeature.path)/base.txt"],
            worktreesRoot: worktreesRoot
        )
        XCTAssertEqual(fromActivity?.root, canonicalAlpha)
        XCTAssertEqual(fromActivity?.subpath, "")

        let fromPlanRepo = ChildTabCoordinator.repository(
            workdir: plainDir.path,
            planRepo: "alpha-feature",
            activity: [],
            worktreesRoot: worktreesRoot
        )
        XCTAssertEqual(fromPlanRepo?.root, canonicalAlpha)
        XCTAssertEqual(fromPlanRepo?.subpath, "")
    }

    @MainActor
    func testChildTabForkAndAutoMergeTargetPrimaryCheckoutInsteadOfLinkedWorktree() async throws {
        let settings = AppSettings.shared
        let saved = (
            settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen,
            settings.childTabsAutoFork, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
            settings.copilotPath, settings.claudePath, settings.codexPath, ChatSession.queueGroupingDelay
        )
        let stubRouter = tempRoot.appendingPathComponent("router-stub.sh")
        try "#!/bin/sh\nexit 9\n".write(to: stubRouter, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stubRouter.path)
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.attachScreen = false
        settings.childTabsAutoFork = false
        settings.childTabsPerParentLimit = 4
        settings.childTabsOverallLimit = 6
        settings.copilotPath = stubRouter.path
        settings.claudePath = stubRouter.path
        settings.codexPath = stubRouter.path
        ChatSession.queueGroupingDelay = 20_000_000
        defer {
            (
                settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen,
                settings.childTabsAutoFork, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
                settings.copilotPath, settings.claudePath, settings.codexPath, ChatSession.queueGroupingDelay
            ) = saved
        }

        let codingRoot = tempRoot.appendingPathComponent("Coding", isDirectory: true)
        let parentHome = tempRoot.appendingPathComponent("parent-home", isDirectory: true)
        let worktreesRoot = tempRoot.appendingPathComponent("worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: codingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: parentHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreesRoot, withIntermediateDirectories: true)

        let primaryRepo = codingRoot.appendingPathComponent("alpha-primary", isDirectory: true)
        try initPrimaryRepo(at: primaryRepo, initialFiles: ["base.txt": "main-base\n"])
        let mainHeadBefore = try git(["rev-parse", "HEAD"], in: primaryRepo)
        let canonicalPrimary = canonical(primaryRepo.path)

        let linkedWorktree = codingRoot.appendingPathComponent("alpha-side-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/side-experiment", linkedWorktree.path], in: primaryRepo)
        try "side-experiment\n".write(
            to: linkedWorktree.appendingPathComponent("feature_only.txt"),
            atomically: true,
            encoding: .utf8
        )
        try "side-modified\n".write(
            to: linkedWorktree.appendingPathComponent("base.txt"),
            atomically: true,
            encoding: .utf8
        )
        try git(["add", "-A"], in: linkedWorktree)
        try git(["commit", "-q", "-m", "Unrelated feature branch commit"], in: linkedWorktree)
        let featureHeadBefore = try git(["rev-parse", "HEAD"], in: linkedWorktree)
        XCTAssertNotEqual(mainHeadBefore, featureHeadBefore)

        ChildTabRepositories.setScanRootsForTesting([codingRoot])

        let store = ChildTabStore.shared
        let manager = SessionManager()
        let coordinator: ChildTabCoordinator = manager.childTabs
        coordinator.worktreesRoot = worktreesRoot
        var childBackends: [UUID: FixtureBackend] = [:]
        coordinator.makeSession = { id in
            let backend = FixtureBackend()
            childBackends[id] = backend
            return ChatSession(id: id, copilotBackend: backend)
        }
        var createdChildIDs: [UUID] = []
        defer {
            for session in manager.sessions { session.cancel() }
            for id in createdChildIDs {
                if let rec = store.record(id), let repo = rec.repoRoot {
                    ChildTabGit.cleanup(repo: repo, worktree: rec.worktree, branch: rec.branch, force: true)
                }
                store.remove(id)
            }
        }

        // Case 1: Parent workdir is a non-repo folder (~), and recent activity edited files inside
        // the sibling linked worktree under Coding/.
        let parentBackend = FixtureBackend()
        let parent = ChatSession(copilotBackend: parentBackend)
        parent.workdir = parentHome.path
        try parent.updateTab(name: "Parent via activity")
        try parent.setMergesChildTabsWhenIdle(true)
        var activityMessage = ChatMessage(role: .assistant, text: "Edited files in side worktree.")
        let editActivity = ToolActivity(
            id: "edit-1",
            title: "Edit base.txt",
            toolName: "edit",
            state: .succeeded,
            input: nil,
            output: nil,
            fileChanges: [ToolFileChange(
                id: "fc-1",
                path: linkedWorktree.appendingPathComponent("base.txt").path,
                diff: ""
            )],
            terminalCommand: nil
        )
        let termActivity = ToolActivity(
            id: "term-1",
            title: "Run build",
            toolName: "bash",
            state: .succeeded,
            input: nil,
            output: nil,
            fileChanges: [],
            terminalCommand: "cd \(linkedWorktree.path) && make check"
        )
        activityMessage.activities = [editActivity, termActivity]
        parent.messages.append(activityMessage)
        manager.sessions.append(parent)
        manager.select(parent.id)

        // Start a parent turn so the next message queues and can be forked into a child tab.
        parent.submitRemote("Keep working in side worktree", mode: .queue)
        await waitUntil("parent turn started") { parentBackend.prompts.count == 1 && parent.isStreaming }

        parent.submitRemote("Add diagnostic fix", mode: .queue)
        let queuedItem = try XCTUnwrap(parent.queued.last)
        let child = try await coordinator.fork(parentID: parent.id, itemID: queuedItem.id)
        createdChildIDs.append(child.id)

        let record = try XCTUnwrap(store.record(child.id))
        XCTAssertEqual(record.repoRoot, canonicalPrimary, "child must target primary repoRoot, not linked worktree")
        XCTAssertEqual(record.baseBranch, "main", "child must branch from primary main, not linked worktree feature branch")
        XCTAssertEqual(record.baseCommit, mainHeadBefore, "child base commit must match primary main HEAD")

        let childWorktree = try XCTUnwrap(record.worktree)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: (childWorktree as NSString).appendingPathComponent("feature_only.txt")),
            "child worktree must not inherit unrelated commits from linked worktree feature branch"
        )
        XCTAssertEqual(
            try String(contentsOfFile: (childWorktree as NSString).appendingPathComponent("base.txt"), encoding: .utf8),
            "main-base\n"
        )

        let childBackend = try XCTUnwrap(childBackends[child.id])
        await waitUntil("child backend started") { childBackend.prompts.count == 1 }
        try "fix-for-main\n".write(
            toFile: (childWorktree as NSString).appendingPathComponent("child_fix.txt"),
            atomically: true,
            encoding: .utf8
        )
        parentBackend.finish("Parent turn finished.")
        await waitUntil("parent idle") { !parent.isStreaming }
        childBackend.finish("Added child_fix.txt.\n\nSummary: Added child_fix.txt on main.")

        await waitUntil("child merged onto primary main") { store.record(child.id)?.state == .merged }

        XCTAssertEqual(
            try String(contentsOf: primaryRepo.appendingPathComponent("child_fix.txt"), encoding: .utf8),
            "fix-for-main\n",
            "child change must auto-merge into primary checkout main branch"
        )
        XCTAssertEqual(
            try String(contentsOf: primaryRepo.appendingPathComponent("base.txt"), encoding: .utf8),
            "main-base\n"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: primaryRepo.appendingPathComponent("feature_only.txt").path)
        )
        XCTAssertEqual(
            try git(["rev-parse", "HEAD"], in: linkedWorktree),
            featureHeadBefore,
            "linked worktree feature branch HEAD must remain completely untouched"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: linkedWorktree.appendingPathComponent("child_fix.txt").path),
            "child fix must not land in the linked worktree"
        )

        // Case 2: Parent workdir IS the linked worktree itself.
        let mainHeadAfterFirstMerge = try git(["rev-parse", "HEAD"], in: primaryRepo)
        let wtParentBackend = FixtureBackend()
        let wtParent = ChatSession(copilotBackend: wtParentBackend)
        wtParent.workdir = linkedWorktree.path
        try wtParent.updateTab(name: "Parent in linked worktree")
        try wtParent.setMergesChildTabsWhenIdle(true)
        manager.sessions.append(wtParent)

        wtParent.submitRemote("Keep working in linked worktree", mode: .queue)
        await waitUntil("second parent turn started") { wtParentBackend.prompts.count == 1 && wtParent.isStreaming }

        wtParent.submitRemote("Add second main fix", mode: .queue)
        let secondQueued = try XCTUnwrap(wtParent.queued.last)
        let secondChild = try await coordinator.fork(parentID: wtParent.id, itemID: secondQueued.id)
        createdChildIDs.append(secondChild.id)

        let secondRecord = try XCTUnwrap(store.record(secondChild.id))
        XCTAssertEqual(secondRecord.repoRoot, canonicalPrimary)
        XCTAssertEqual(secondRecord.baseBranch, "main")
        XCTAssertEqual(secondRecord.baseCommit, mainHeadAfterFirstMerge)

        let secondWorktree = try XCTUnwrap(secondRecord.worktree)
        let secondBackend = try XCTUnwrap(childBackends[secondChild.id])
        await waitUntil("second child backend started") { secondBackend.prompts.count == 1 }
        try "second-fix\n".write(
            toFile: (secondWorktree as NSString).appendingPathComponent("second_fix.txt"),
            atomically: true,
            encoding: .utf8
        )
        wtParentBackend.finish("Second parent turn finished.")
        await waitUntil("second parent idle") { !wtParent.isStreaming }
        secondBackend.finish("Added second_fix.txt.\n\nSummary: Added second_fix.txt on main.")

        await waitUntil("second child merged onto primary main") { store.record(secondChild.id)?.state == .merged }

        XCTAssertEqual(
            try String(contentsOf: primaryRepo.appendingPathComponent("second_fix.txt"), encoding: .utf8),
            "second-fix\n"
        )
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: linkedWorktree), featureHeadBefore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: linkedWorktree.appendingPathComponent("second_fix.txt").path))
    }

    func testSpoofedDotGitAndSymlinkMetadataCannotRedirectToUnrelatedRepo() throws {
        let codingRoot = tempRoot.appendingPathComponent("Coding", isDirectory: true)
        let worktreesRoot = tempRoot.appendingPathComponent("worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: codingRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: worktreesRoot, withIntermediateDirectories: true)

        let victim = codingRoot.appendingPathComponent("victim", isDirectory: true)
        try initPrimaryRepo(at: victim)
        let realWorktree = codingRoot.appendingPathComponent("victim-real-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/real", realWorktree.path], in: victim)

        // 1. Crafted `.git` file + fake `commondir` pointing at victim/.git (not under victim/.git/worktrees/).
        let fakeCommonDirRepo = codingRoot.appendingPathComponent("spoof-commondir", isDirectory: true)
        let fakeGitDir = fakeCommonDirRepo.appendingPathComponent("fakegit", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeGitDir, withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(to: fakeGitDir.appendingPathComponent("HEAD"), atomically: true, encoding: .utf8)
        try "\(victim.appendingPathComponent(".git").path)\n"
            .write(to: fakeGitDir.appendingPathComponent("commondir"), atomically: true, encoding: .utf8)
        try "\(fakeCommonDirRepo.appendingPathComponent(".git").path)\n"
            .write(to: fakeGitDir.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        try "gitdir: \(fakeGitDir.path)\n"
            .write(to: fakeCommonDirRepo.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        // 2. Impostor `.git` file pointing to a real worktree's admin dir whose reverse `gitdir` points elsewhere.
        let impostorRepo = codingRoot.appendingPathComponent("spoof-impostor", isDirectory: true)
        try FileManager.default.createDirectory(at: impostorRepo, withIntermediateDirectories: true)
        let realAdminDir = victim.appendingPathComponent(".git/worktrees/victim-real-wt").path
        try "gitdir: \(realAdminDir)\n"
            .write(to: impostorRepo.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        // 3. Symlinked `.git` file pointing to the real worktree's `.git` file.
        let symlinkFileRepo = codingRoot.appendingPathComponent("spoof-symlink-file", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkFileRepo, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkFileRepo.appendingPathComponent(".git"),
            withDestinationURL: realWorktree.appendingPathComponent(".git")
        )

        // 4. Symlinked `.git` directory pointing to victim/.git.
        let symlinkDirRepo = codingRoot.appendingPathComponent("spoof-symlink-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkDirRepo, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: symlinkDirRepo.appendingPathComponent(".git"),
            withDestinationURL: victim.appendingPathComponent(".git")
        )

        // 5. Regular `.git` file pointing directly at an unrelated repo's `.git` (gitDir == commonDir).
        let directGitDirSpoof = codingRoot.appendingPathComponent("spoof-direct-gitdir", isDirectory: true)
        try FileManager.default.createDirectory(at: directGitDirSpoof, withIntermediateDirectories: true)
        try "gitdir: \(victim.appendingPathComponent(".git").path)\n"
            .write(to: directGitDirSpoof.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        // 6. Regular `.git` file pointing at a real submodule's gitdir from an unrelated directory.
        let subSource = tempRoot.appendingPathComponent("spoof-sub-src", isDirectory: true)
        try initPrimaryRepo(at: subSource, initialFiles: ["sub.txt": "ok\n"])
        try git(["-c", "protocol.file.allow=always", "submodule", "add", "-q", subSource.path, "vendor/sub"], in: victim)
        try git(["commit", "-q", "-m", "Add submodule"], in: victim)
        let impostorSubmod = codingRoot.appendingPathComponent("spoof-impostor-submod", isDirectory: true)
        try FileManager.default.createDirectory(at: impostorSubmod, withIntermediateDirectories: true)
        try "gitdir: \(victim.appendingPathComponent(".git/modules/vendor/sub").path)\n"
            .write(to: impostorSubmod.appendingPathComponent(".git"), atomically: true, encoding: .utf8)

        // 7. Real linked worktree whose primary repo lives outside the recognized scan roots.
        let outsidePrimary = tempRoot.appendingPathComponent("outside/primary-unlisted", isDirectory: true)
        try initPrimaryRepo(at: outsidePrimary)
        let outsideScanRootWt = codingRoot.appendingPathComponent("outside-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/outside", outsideScanRootWt.path], in: outsidePrimary)
        let outsideExternalWt = tempRoot.appendingPathComponent("outside/external-wt", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", "feat/outside-ext", outsideExternalWt.path], in: outsidePrimary)

        ChildTabRepositories.setScanRootsForTesting([codingRoot])

        XCTAssertEqual(ChildTabRepositories.all(), [victim.path])
        XCTAssertEqual(ChildTabRepositories.names(), ["victim"])
        XCTAssertEqual(ChildTabRepositories.path(named: "victim-real-wt"), victim.path)

        for spoofed in [
            fakeCommonDirRepo,
            impostorRepo,
            symlinkFileRepo,
            symlinkDirRepo,
            directGitDirSpoof,
            impostorSubmod,
        ] {
            XCTAssertNil(
                ChildTabGit.primaryCheckoutFromDotGitFile(at: spoofed.path),
                "spoofed metadata at \(spoofed.lastPathComponent) must be rejected"
            )
            XCTAssertNil(
                ChildTabGit.toplevel(spoofed.path),
                "toplevel must reject spoofed metadata at \(spoofed.lastPathComponent)"
            )
            XCTAssertNil(
                ChildTabCoordinator.repository(
                    workdir: spoofed.path,
                    planRepo: nil,
                    activity: [],
                    worktreesRoot: worktreesRoot
                ),
                "coordinator repository must reject spoofed metadata at \(spoofed.lastPathComponent)"
            )
            XCTAssertNil(ChildTabRepositories.path(named: spoofed.lastPathComponent))
            XCTAssertNil(
                ChildTabRepositories.repository(mentionedIn: ["cd \(spoofed.path) && make"]),
                "mentionedIn must reject spoofed metadata at \(spoofed.lastPathComponent)"
            )
        }

        // Worktrees of primaries outside scan roots must never enter ChildTabRepositories aliases/mentions.
        XCTAssertNil(ChildTabRepositories.path(named: "outside-wt"))
        XCTAssertNil(ChildTabRepositories.repository(mentionedIn: ["cd \(outsideScanRootWt.path) && make"]))
        XCTAssertNil(ChildTabRepositories.repository(mentionedIn: ["cd \(outsideExternalWt.path) && make"]))
        // Direct git workdir lookup on a genuinely registered worktree still resolves to its primary checkout.
        XCTAssertEqual(ChildTabGit.toplevel(outsideScanRootWt.path), canonical(outsidePrimary.path))
    }
}
