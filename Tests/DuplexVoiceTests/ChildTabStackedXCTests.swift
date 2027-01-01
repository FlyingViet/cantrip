import Foundation
import XCTest
@testable import Cantrip

private final class StackedChildFixtureBackend: Backend {
    var prompts: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}

    func finish(_ text: String) {
        let sink = self.sink
        self.sink = nil
        sink?(.textDelta(text))
        sink?(.done)
    }

    func fail(_ message: String) {
        let sink = self.sink
        self.sink = nil
        sink?(.failure(message))
    }
}

/// Stacked child tabs on throwaway git repositories through the real `ChildTabCoordinator`,
/// `ChildTabStore`, `ChildTabLandingLine`, `CantripHomeDelegations`, `WaitingPrompts`, and
/// `TieredGatesEngine`.
final class ChildTabStackedXCTests: ReleaseTrainTestCase {
    private var manager: SessionManager?
    private var savedGateOptions: TieredGateRunOptions = .preMerge
    private var savedPreMergeEnabled: Bool = true
    private var savedPolicyStore: AgentPolicyStore?
    private var savedSettings: (BackendKind, Bool, Bool, Bool, Bool, Int, Int, Bool)?
    private var trustURL: URL { tempRoot.appendingPathComponent("gates-trust.json") }
    private var trust: TieredGatesTrustStore { TieredGatesTrustStore(fileURL: trustURL) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        savedGateOptions = ChildTabMerge.mergeGateOptions
        savedPreMergeEnabled = ChildTabMerge.preMergeCheckEnabled
        savedPolicyStore = AgentPolicyGate.store
        let policyStore = AgentPolicyStore(url: tempRoot.appendingPathComponent("policy.json"))
        var doc = AgentPolicyDocument()
        doc.rules = [AgentPolicyRule(id: "allow-make-tests", effect: .allow, reason: "Throwaway repo gate", commands: ["make"])]
        try policyStore.save(doc, basedOn: nil)
        AgentPolicyGate.store = policyStore
        ChildTabMerge.mergeGateOptions = .live
        ChildTabMerge.preMergeCheckEnabled = true
        ChildTabMerge.preMergeCheckOverride = nil
        GatesApproval.trustStore = trust
        ProtectedFileApproval.store = ProtectedFileStore(fileURL: tempRoot.appendingPathComponent("protected-answers.json"))
    }

    override func tearDownWithError() throws {
        ChildTabMerge.mergeGateOptions = savedGateOptions
        ChildTabMerge.preMergeCheckEnabled = savedPreMergeEnabled
        ChildTabMerge.preMergeCheckOverride = nil
        if let savedPolicyStore { AgentPolicyGate.store = savedPolicyStore }
        savedPolicyStore = nil
        GatesApproval.trustStore = .shared
        ProtectedFileApproval.store = .shared
        manager = nil
        try super.tearDownWithError()
    }

    // MARK: - Throwaway repository & harness

    private struct StackRepo {
        var repo: URL
        var origin: URL
        var base: String
        var gateLog: URL
    }

    private func makeStackRepo(folders: [String] = ["alpha", "beta", "gamma"]) throws -> StackRepo {
        let repo = tempRoot.appendingPathComponent("repo-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let origin = tempRoot.appendingPathComponent("origin-\(UUID().uuidString.prefix(6)).git", isDirectory: true)
        let gateLog = tempRoot.appendingPathComponent("gate-runs-\(UUID().uuidString.prefix(6)).log")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: tempRoot)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Stack Test"], in: repo)
        try git(["config", "user.email", "stack@example.com"], in: repo)
        try git(["config", "cantrip.childTabs", "remote"], in: repo)
        try git(["remote", "add", "origin", origin.path], in: repo)

        let gates = TieredGatesConfig(shipGate: folders.map { folder in
            TieredCommandGate(
                id: "\(folder)-tests",
                label: "\(folder) tests",
                paths: ["\(folder)/**"],
                executable: "make",
                arguments: ["test-\(folder)"],
                timeoutSeconds: 30
            )
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write(String(decoding: try encoder.encode(gates), as: UTF8.self), ".cantrip/gates.json", in: repo)

        var makefile = ""
        for folder in folders {
            makefile += "test-\(folder):\n\t@for t in \(folder)/tests/*.sh; do sh \"$$t\" || exit 1; done\n"
        }
        try write(makefile, "Makefile", in: repo)
        try write("shared=v0\n", "shared.txt", in: repo)

        for folder in folders {
            try write("ok\n", "\(folder)/base.txt", in: repo)
            try write("""
            #!/bin/sh
            echo "\(folder)-tests" >> "\(gateLog.path)"
            test -f \(folder)/base.txt || { echo "FAIL: test_\(folder)_base_missing"; exit 1; }
            """, "\(folder)/tests/test_\(folder).sh", in: repo)
        }

        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)

        let engine = TieredGatesEngine(trustStore: trust)
        let loaded = try engine.loadConfig(in: repo.path)
        try trust.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let base = try git(["rev-parse", "origin/main"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        return StackRepo(repo: URL(fileURLWithPath: loaded.repoRoot), origin: origin, base: base, gateLog: gateLog)
    }

    private struct Harness {
        let manager: SessionManager
        let home: ChatSession
        let parent: ChatSession
        let parentBackend: StackedChildFixtureBackend
        let coordinator: ChildTabCoordinator
        let store: ChildTabStore
        let delegations: CantripHomeDelegations
        let backends: () -> [UUID: StackedChildFixtureBackend]
        let cleanup: () -> Void
    }

    @MainActor
    private func makeHarness(repo: StackRepo) throws -> Harness {
        let settings = AppSettings.shared
        let previous = (
            settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork,
            settings.attachScreen, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
            settings.childTabsLandingLine
        )
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.childTabsAutoFork = false
        settings.attachScreen = false
        settings.childTabsPerParentLimit = 5
        settings.childTabsOverallLimit = 6
        settings.childTabsLandingLine = true

        let home = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: StackedChildFixtureBackend(),
                               makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        home.messages = []
        let homeBg = ChatSession(id: ChatSession.cantripHomeBackgroundID, copilotBackend: StackedChildFixtureBackend(),
                                 makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let mgr = SessionManager(homeSession: home, homeBackgroundSession: homeBg)
        self.manager = mgr

        let coordinator = try XCTUnwrap(mgr.childTabs)
        let childStore = coordinator.store
        for id in Array(childStore.records.keys) { childStore.remove(id) }

        var childBackends: [UUID: StackedChildFixtureBackend] = [:]
        coordinator.makeSession = { id in
            let b = StackedChildFixtureBackend()
            childBackends[id] = b
            return ChatSession(id: id, copilotBackend: b)
        }
        coordinator.worktreesRoot = tempRoot.appendingPathComponent("worktrees-\(UUID().uuidString.prefix(6))", isDirectory: true)
        coordinator.landingLine.root = tempRoot.appendingPathComponent("landing-line-\(UUID().uuidString.prefix(6))", isDirectory: true)
        coordinator.landingLine.enabled = { true }
        coordinator.landingLine.handoffs = { CantripHomeDelegations.shared.allHandoffs }
        coordinator.sampleResources = { _ in .idle }

        let parentBackend = StackedChildFixtureBackend()
        let parent = ChatSession(copilotBackend: parentBackend)
        parent.workdir = repo.repo.path
        try parent.updateTab(name: "Cantrip")
        mgr.sessions = [parent]
        mgr.select(parent.id)

        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: mgr)

        return Harness(
            manager: mgr,
            home: home,
            parent: parent,
            parentBackend: parentBackend,
            coordinator: coordinator,
            store: childStore,
            delegations: delegations,
            backends: { childBackends },
            cleanup: {
                home.cancel()
                for s in mgr.sessions { s.cancel() }
                for id in Array(childStore.records.keys) { childStore.remove(id) }
                (
                    settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork,
                    settings.attachScreen, settings.childTabsPerParentLimit, settings.childTabsOverallLimit,
                    settings.childTabsLandingLine
                ) = previous
            }
        )
    }

    @MainActor
    private func homeDelegate(
        _ harness: Harness,
        summary: String,
        goal: String? = nil,
        dependsOn: String? = nil,
        childTab: Bool = true
    ) -> (text: String, handoff: CantripHomeDelegation?) {
        harness.home.messages.append(ChatMessage(role: .user, text: "Please \(summary.lowercased())"))
        var obj: [String: Any] = [
            "tabID": harness.parent.id.uuidString,
            "summary": summary,
            "goal": goal ?? "\(summary) in the throwaway repository and run its tests",
        ]
        if let dependsOn { obj["dependsOn"] = dependsOn }
        if childTab { obj["childTab"] = true }
        let jsonData = try! JSONSerialization.data(withJSONObject: obj)
        let jsonStr = String(decoding: jsonData, as: UTF8.self)
        let reply = ChatMessage(role: .assistant, text: "Cantrip is taking it.\n\n```cantrip-delegate\n\(jsonStr)\n```")
        harness.home.messages.append(reply)
        harness.home.processCantripHomeBlocks()
        let updated = harness.home.messages.first { $0.id == reply.id }
        return (updated?.text ?? "", updated?.delegations.first)
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 15, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(condition(), "Timed out waiting for condition")
    }

    private func originGit(_ arguments: [String], in origin: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--git-dir", origin.path] + arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(process.terminationStatus, 0, "git --git-dir \(origin.path) \(arguments.joined(separator: " ")): \(errText)")
        return text
    }

    // MARK: - Done when 1: B starts stacked on unfinished A, has A's files, diff shows only B's own changes

    @MainActor
    func testBStartsStackedOnUnfinishedAHasAsFilesAndShowsOnlyOwnDiff() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        // Keep parent busy so Home's childTab requests fork into child tabs.
        h.parent.submitRemote("Parent work in progress", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        // Start child A and commit alpha/a.txt while A is still unfinished (.working).
        let aRes = homeDelegate(h, summary: "Build alpha parser", childTab: true)
        let aHandoff = try XCTUnwrap(aRes.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let a = try XCTUnwrap(h.store.children(of: h.parent.id).first)
        try await waitUntil { h.backends()[a.id]?.prompts.count == 1 }
        XCTAssertEqual(a.state, .working)
        let aTree = try XCTUnwrap(a.worktree)
        try write("alpha-v1\n", "alpha/a.txt", in: URL(fileURLWithPath: aTree))
        try git(["add", "-A"], in: URL(fileURLWithPath: aTree))
        try git(["commit", "-q", "-m", "Add alpha parser"], in: URL(fileURLWithPath: aTree))
        let aTip = try git(["rev-parse", "HEAD"], in: URL(fileURLWithPath: aTree))

        // Hand off B depending on unfinished A with childTab:true -> starts immediately stacked on A.
        h.delegations.refresh()
        let depRef = "\(aHandoff.summary) (handoff \(aHandoff.id.uuidString.prefix(8)))"
        let bRes = homeDelegate(h, summary: "Add beta consumer", dependsOn: depRef, childTab: true)
        XCTAssertTrue(bRes.text.contains("stacked on **\(a.title)**"), "Confirmation must name stacked base: \(bRes.text)")

        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let b = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.id != a.id })
        try await waitUntil { h.backends()[b.id]?.prompts.count == 1 }

        XCTAssertEqual(b.stackedOnID, a.id)
        XCTAssertEqual(b.stackedOnTitle, a.title)
        XCTAssertEqual(b.stackedOnBranch, a.branch)
        XCTAssertEqual(b.baseCommit, aTip)
        XCTAssertEqual(b.stackedLabel, "stacked on \(a.title)")

        // B's checkout already contains A's committed file alpha/a.txt.
        let bTree = try XCTUnwrap(b.worktree)
        let aFileInB = try String(contentsOfFile: bTree + "/alpha/a.txt", encoding: .utf8)
        XCTAssertEqual(aFileInB, "alpha-v1\n")

        // B makes its own change in beta/b.txt.
        try write("uses alpha-v1\n", "beta/b.txt", in: URL(fileURLWithPath: bTree))
        try git(["add", "-A"], in: URL(fileURLWithPath: bTree))
        try git(["commit", "-q", "-m", "Add beta consumer"], in: URL(fileURLWithPath: bTree))

        let bFiles = ChildTabGit.numstat(repo: bTree, base: try XCTUnwrap(b.baseCommit), branch: try XCTUnwrap(b.branch))
        let bDiff = ChildTabGit.diff(repo: bTree, base: try XCTUnwrap(b.baseCommit), branch: try XCTUnwrap(b.branch))
        XCTAssertEqual(bFiles.map(\.path), ["beta/b.txt"], "B's file counts must exclude A's files")
        XCTAssertTrue(bDiff.contains("beta/b.txt"))
        XCTAssertFalse(bDiff.contains("alpha/a.txt"), "B's diff must show only B's own changes")
        XCTAssertEqual(b.snapshot["stackedOnTitle"] as? String, a.title)

        print("STACKED_CHILD_START: child=\(b.title) \(b.stackedLabel ?? "") lowerState=\(a.state.rawValue) hasAFile=\(aFileInB.trimmingCharacters(in: .whitespacesAndNewlines)) ownFiles=\(bFiles.map(\.path)) diffExcludesA=\(!bDiff.contains("alpha/a.txt"))")
    }

    // MARK: - Done when 2a: A gets a new commit -> B is restacked with its commits & uncommitted work intact

    @MainActor
    func testLowerCommitRestacksUpperWithCommitsAndUncommittedWorkIntact() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        h.parent.submitRemote("Parent work", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        let aRes = homeDelegate(h, summary: "Lower A", childTab: true)
        let aHandoff = try XCTUnwrap(aRes.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let a = try XCTUnwrap(h.store.children(of: h.parent.id).first)
        try await waitUntil { h.backends()[a.id]?.prompts.count == 1 }
        let aTree = URL(fileURLWithPath: try XCTUnwrap(a.worktree))
        try write("a1\n", "alpha/a1.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "A commit 1"], in: aTree)

        h.delegations.refresh()
        _ = homeDelegate(h, summary: "Upper B", dependsOn: "\(aHandoff.summary) (handoff \(aHandoff.id.uuidString.prefix(8)))", childTab: true)
        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let b = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.id != a.id })
        try await waitUntil { h.backends()[b.id]?.prompts.count == 1 }
        let bTree = URL(fileURLWithPath: try XCTUnwrap(b.worktree))

        // B makes two commits AND leaves uncommitted (both tracked and untracked) work, then pauses idle.
        try write("b1\n", "beta/b1.txt", in: bTree)
        try git(["add", "-A"], in: bTree)
        try git(["commit", "-q", "-m", "B commit 1"], in: bTree)
        try write("b2\n", "beta/b2.txt", in: bTree)
        try git(["add", "-A"], in: bTree)
        try git(["commit", "-q", "-m", "B commit 2"], in: bTree)
        // Pause B's turn so it isn't mid-streaming while holding uncommitted edits (needsInput/idle).
        h.backends()[b.id]?.finish("Pausing with work in progress.\n\nSummary: WIP on B.")
        try await waitUntil { h.store.record(b.id)?.state == .finished }
        try write("b1+uncommitted\n", "beta/b1.txt", in: bTree)
        try write("untracked-wip\n", "beta/wip.txt", in: bTree)

        // Lower child A gets a new commit a2.
        try write("a2\n", "alpha/a2.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "A commit 2"], in: aTree)
        let newATip = try git(["rev-parse", "HEAD"], in: aTree)

        // Automatic restack runs when A's progress refreshes.
        await h.coordinator.refreshProgress()
        await h.coordinator.stack.activeTask?.value

        let bAfter = try XCTUnwrap(h.store.record(b.id))
        XCTAssertEqual(bAfter.baseCommit, newATip, "B's baseCommit must advance to A's new tip")
        XCTAssertEqual(try String(contentsOf: bTree.appendingPathComponent("alpha/a2.txt"), encoding: .utf8), "a2\n")
        XCTAssertEqual(try String(contentsOf: bTree.appendingPathComponent("beta/b1.txt"), encoding: .utf8), "b1+uncommitted\n")
        XCTAssertEqual(try String(contentsOf: bTree.appendingPathComponent("beta/wip.txt"), encoding: .utf8), "untracked-wip\n")
        let ownSubjects = try git(["log", "--reverse", "--format=%s", "\(newATip)..HEAD"], in: bTree)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(ownSubjects, ["B commit 1", "B commit 2"], "All of B's commits must remain intact")
        XCTAssertEqual(bAfter.files.map(\.path).sorted(), ["beta/b1.txt", "beta/b2.txt"])

        print("STACKED_RESTACK_OK: lower=\(a.title) newBase=\(newATip.prefix(9)) upper=\(b.title) ownCommits=\(ownSubjects) ownFiles=\(bAfter.files.map(\.path).sorted()) uncommittedIntact=true")
    }

    // MARK: - Done when 2b: A restack conflict leaves B unchanged and reports to B's tab

    @MainActor
    func testRestackConflictLeavesUpperUnchangedAndReportsToUpperTab() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        h.parent.submitRemote("Parent work", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        let aRes = homeDelegate(h, summary: "Lower Conflict A", childTab: true)
        let aHandoff = try XCTUnwrap(aRes.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let a = try XCTUnwrap(h.store.children(of: h.parent.id).first)
        try await waitUntil { h.backends()[a.id]?.prompts.count == 1 }
        let aTree = URL(fileURLWithPath: try XCTUnwrap(a.worktree))
        try write("shared=from-A-v1\n", "shared.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "A sets shared v1"], in: aTree)
        let origATip = try git(["rev-parse", "HEAD"], in: aTree)

        h.delegations.refresh()
        _ = homeDelegate(h, summary: "Upper Conflict B", dependsOn: "\(aHandoff.summary) (handoff \(aHandoff.id.uuidString.prefix(8)))", childTab: true)
        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let b = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.id != a.id })
        try await waitUntil { h.backends()[b.id]?.prompts.count == 1 }
        let bTree = URL(fileURLWithPath: try XCTUnwrap(b.worktree))

        try write("shared=from-B\n", "shared.txt", in: bTree)
        try git(["add", "-A"], in: bTree)
        try git(["commit", "-q", "-m", "B edits shared"], in: bTree)
        let origBHead = try git(["rev-parse", "HEAD"], in: bTree)
        h.backends()[b.id]?.finish("Finished B.\n\nSummary: Updated shared.txt.")
        try await waitUntil { h.store.record(b.id)?.state == .finished }
        try write("keep-this-wip\n", "beta/uncommitted.txt", in: bTree)

        // A makes a conflicting change to shared.txt.
        try write("shared=from-A-v2-conflict\n", "shared.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "A sets shared v2"], in: aTree)

        await h.coordinator.restackDependents(of: a.id)

        let bAfter = try XCTUnwrap(h.store.record(b.id))
        let bHeadAfter = try git(["rev-parse", "HEAD"], in: bTree)
        XCTAssertEqual(bHeadAfter, origBHead, "Failed restack must leave B's HEAD unchanged")
        XCTAssertEqual(bAfter.baseCommit, origATip, "Failed restack must keep B's original baseCommit")
        XCTAssertNil(ChildTabGit.operationInProgress(bTree.path), "No leftover rebase state in B")
        XCTAssertEqual(try String(contentsOf: bTree.appendingPathComponent("beta/uncommitted.txt"), encoding: .utf8), "keep-this-wip\n")
        XCTAssertEqual(bAfter.restackConflictFiles, ["shared.txt"])
        XCTAssertTrue(bAfter.note?.contains("Restack conflict") == true, bAfter.note ?? "")

        let bSession = try XCTUnwrap(h.manager.sessions.first { $0.id == b.id })
        let reportedInUpperTab = bSession.messages.contains { $0.text.contains("Restack conflict") && $0.text.contains("shared.txt") }
        XCTAssertTrue(reportedInUpperTab, "Conflict report must go to the upper child's tab")

        print("STACKED_RESTACK_CONFLICT: upper=\(b.title) headUnchanged=\(bHeadAfter == origBHead) files=\(bAfter.restackConflictFiles ?? []) reportedToUpperTab=\(reportedInUpperTab) note=\(bAfter.note ?? "")")
    }

    // MARK: - Done when 2c: Discarding or failing A holds B and asks (never decides silently)

    @MainActor
    func testDiscardingOrFailingLowerHoldsUpperAndAsksUser() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        h.parent.submitRemote("Parent work", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        // Stack B on A, then discard A -> B must be held and ask whether to move onto origin/main or discard.
        let aRes = homeDelegate(h, summary: "Discardable A", childTab: true)
        let aHandoff = try XCTUnwrap(aRes.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let a = try XCTUnwrap(h.store.children(of: h.parent.id).first)
        try await waitUntil { h.backends()[a.id]?.prompts.count == 1 }
        let aTree = URL(fileURLWithPath: try XCTUnwrap(a.worktree))
        try write("a-temp\n", "alpha/temp.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "A temp"], in: aTree)

        h.delegations.refresh()
        _ = homeDelegate(h, summary: "Survivor B", dependsOn: "\(aHandoff.summary) (handoff \(aHandoff.id.uuidString.prefix(8)))", childTab: true)
        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let b = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.id != a.id })
        try await waitUntil { h.backends()[b.id]?.prompts.count == 1 }
        let bTree = URL(fileURLWithPath: try XCTUnwrap(b.worktree))
        try write("b-keep\n", "beta/keep.txt", in: bTree)
        try git(["add", "-A"], in: bTree)
        try git(["commit", "-q", "-m", "B own commit"], in: bTree)
        h.backends()[b.id]?.finish("Finished B.\n\nSummary: Added beta/keep.txt.")
        try await waitUntil { h.store.record(b.id)?.state == .finished }

        // Discard A: B must be held and ask the user (NOT silently moved onto main or discarded).
        try h.coordinator.perform("discard", childID: a.id)

        let bHeld = try XCTUnwrap(h.store.record(b.id))
        XCTAssertEqual(h.store.record(a.id)?.state, .discarded)
        XCTAssertEqual(bHeld.stackedBaseLost, true)
        XCTAssertEqual(bHeld.stackedOnID, a.id, "Must not silently clear stack base")
        XCTAssertTrue(bHeld.waitsForUser, "Held upper child must surface in WaitingPrompts for the user")
        XCTAssertEqual(bHeld.actions, ["moveToBase", "discard", "open"])
        XCTAssertTrue(bHeld.statusLine.contains("move onto origin/main or discard?"), bHeld.statusLine)
        let prompts = WaitingPrompts.list(manager: h.manager)
        XCTAssertTrue(prompts.contains { ($0["id"] as? String) == b.id.uuidString }, "WaitingPrompts must list held B")

        // Attempting to merge B while held does nothing (origin/main stays at repo.base).
        h.coordinator.queueMerge(b.id)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(try originGit(["rev-parse", "refs/heads/main"], in: repo.origin), repo.base)

        // Now user explicitly chooses "moveToBase": B rebases its own commit onto origin/main and lands cleanly.
        try h.coordinator.perform("moveToBase", childID: b.id)
        await h.coordinator.stack.activeTask?.value
        try await waitUntil(timeout: 20) { h.store.record(b.id)?.state == .merged }
        let landedTree = try originGit(["ls-tree", "-r", "--name-only", "refs/heads/main"], in: repo.origin)
        XCTAssertTrue(landedTree.contains("beta/keep.txt"))
        XCTAssertFalse(landedTree.contains("alpha/temp.txt"), "Discarded A's commit must not be brought onto main")

        // Also verify lower child failing (.failed) holds upper child and asks.
        let a2Res = homeDelegate(h, summary: "Failing A2", childTab: true)
        let a2Handoff = try XCTUnwrap(a2Res.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).contains { $0.title == "Failing A2" } }
        let a2 = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.title == "Failing A2" })
        try await waitUntil { h.backends()[a2.id]?.prompts.count == 1 }
        h.delegations.refresh()
        _ = homeDelegate(h, summary: "Waiting B2", dependsOn: "\(a2Handoff.summary) (handoff \(a2Handoff.id.uuidString.prefix(8)))", childTab: true)
        try await waitUntil { h.store.children(of: h.parent.id).contains { $0.title == "Waiting B2" } }
        let b2 = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.title == "Waiting B2" })
        try await waitUntil { h.backends()[b2.id]?.prompts.count == 1 }
        h.backends()[a2.id]?.fail("Tool crashed permanently")
        try await waitUntil { h.store.record(a2.id)?.state == .failed }
        let b2Held = try XCTUnwrap(h.store.record(b2.id))
        XCTAssertEqual(b2Held.stackedBaseLost, true)
        XCTAssertEqual(b2Held.actions, ["moveToBase", "discard", "open"])
        try h.coordinator.perform("discard", childID: b2.id)
        XCTAssertEqual(h.store.record(b2.id)?.state, .discarded)

        print("STACKED_DISCARD_HOLDS: afterDiscardA=(stackedBaseLost=\(bHeld.stackedBaseLost == true) waitsForUser=\(bHeld.waitsForUser) actions=\(bHeld.actions) status=\(bHeld.statusLine)) afterMoveToBase=merged afterFailA2=(stackedBaseLost=\(b2Held.stackedBaseLost == true) actions=\(b2Held.actions))")
    }

    // MARK: - Done when 3a: B never lands before A, and both land in order through the landing line

    @MainActor
    func testUpperNeverLandsBeforeLowerAndBothLandInOrderThroughLandingLine() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        h.parent.submitRemote("Parent work", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        let aRes = homeDelegate(h, summary: "Stack A", childTab: true)
        let aHandoff = try XCTUnwrap(aRes.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let a = try XCTUnwrap(h.store.children(of: h.parent.id).first)
        try await waitUntil { h.backends()[a.id]?.prompts.count == 1 }
        let aTree = URL(fileURLWithPath: try XCTUnwrap(a.worktree))
        try write("alpha-part-1\n", "alpha/feature.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "Commit A1"], in: aTree)

        h.delegations.refresh()
        _ = homeDelegate(h, summary: "Stack B", dependsOn: "\(aHandoff.summary) (handoff \(aHandoff.id.uuidString.prefix(8)))", childTab: true)
        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let b = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.id != a.id })
        try await waitUntil { h.backends()[b.id]?.prompts.count == 1 }
        let bTree = URL(fileURLWithPath: try XCTUnwrap(b.worktree))
        try write("beta-depends-on-alpha\n", "beta/consumer.txt", in: bTree)
        try git(["add", "-A"], in: bTree)
        try git(["commit", "-q", "-m", "Commit B1"], in: bTree)

        // B finishes BEFORE A! B must NOT land ahead of A.
        h.backends()[b.id]?.finish("B is done.\n\nSummary: Added beta/consumer.txt.")
        try await waitUntil { h.store.record(b.id)?.note?.contains("stacked on") == true }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(h.store.record(b.id)?.state, .finished, "B must wait while A is unfinished")
        XCTAssertEqual(try originGit(["rev-parse", "refs/heads/main"], in: repo.origin), repo.base, "origin/main must not advance before A")

        // Now A makes one more commit and finishes: A and B must land together in order (A then B) through the landing line.
        try write("alpha-part-2\n", "alpha/feature2.txt", in: aTree)
        try git(["add", "-A"], in: aTree)
        try git(["commit", "-q", "-m", "Commit A2"], in: aTree)
        h.backends()[a.id]?.finish("A is done.\n\nSummary: Added alpha feature.")

        try await waitUntil(timeout: 25) {
            h.store.record(a.id)?.state == .merged && h.store.record(b.id)?.state == .merged
        }
        let report = try XCTUnwrap(h.coordinator.landingLine.reports.last)
        XCTAssertEqual(report.orderedIDs, [a.id, b.id], "Landing line must stack A strictly before B")
        XCTAssertEqual(report.mergedIDs, [a.id, b.id])
        XCTAssertEqual(report.gateRuns, 1)
        XCTAssertEqual(report.pushes, 1)

        let subjects = try originGit(["log", "--reverse", "--format=%s", "\(repo.base)..refs/heads/main"], in: repo.origin)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(subjects, ["Commit A1", "Commit A2", "Commit B1"])
        let originTree = try originGit(["rev-parse", "refs/heads/main^{tree}"], in: repo.origin)
        XCTAssertEqual(originTree, report.testedTree)
        XCTAssertEqual(h.store.record(a.id)?.files.map(\.path).sorted(), ["alpha/feature.txt", "alpha/feature2.txt"])
        XCTAssertEqual(h.store.record(b.id)?.files.map(\.path), ["beta/consumer.txt"])

        print("STACKED_LANDING_ORDER: \(report.text) commits=\(subjects) bFiles=\(h.store.record(b.id)?.files.map(\.path) ?? []) originTreeMatchesTested=\(originTree == report.testedTree)")
    }

    // MARK: - Done when 3b & 4a: dependsOn without a child tab behaves as before, stack depth max 3, and Home protocol text

    @MainActor
    func testDependsOnWithoutChildTabStackDepthLimitAndHomeProtocolText() async throws {
        let repo = try makeStackRepo()
        let h = try makeHarness(repo: repo)
        defer { h.cleanup() }

        h.parent.submitRemote("Parent work", mode: .queue)
        try await waitUntil { h.parentBackend.prompts.count == 1 }

        // 1. dependsOn targeting non-child-tab work behaves exactly as before (stays queued & held).
        let queuedBase = homeDelegate(h, summary: "Queued parent step", childTab: false)
        let baseHandoff = try XCTUnwrap(queuedBase.handoff)
        h.delegations.refresh()
        let depNoChild = homeDelegate(
            h,
            summary: "Follow-up on parent step",
            dependsOn: "\(baseHandoff.summary) (handoff \(baseHandoff.id.uuidString.prefix(8)))",
            childTab: true
        )
        XCTAssertTrue(depNoChild.text.contains("Kept **Follow-up on parent step** queued in **Cantrip**, not in a child tab:"), depNoChild.text)
        XCTAssertEqual(h.store.children(of: h.parent.id).count, 0)
        XCTAssertEqual(h.parent.queued.count, 2)
        let holds = h.parent.handoffHolds()
        let depItem = try XCTUnwrap(h.parent.queued.last)
        XCTAssertNotNil(holds[depItem.id], "dependsOn without a child tab must remain held until upstream Done-when is met")

        // 2. Stack depth cap is 3: A (1) -> B (2) -> C (3) all start stacked; D (4) stays queued with reason.
        let rA = homeDelegate(h, summary: "Depth A", childTab: true)
        let hA = try XCTUnwrap(rA.handoff)
        try await waitUntil { h.store.children(of: h.parent.id).count == 1 }
        let cA = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.title == "Depth A" })
        try await waitUntil { h.backends()[cA.id]?.prompts.count == 1 }

        h.delegations.refresh()
        let rB = homeDelegate(h, summary: "Depth B", dependsOn: "\(hA.summary) (handoff \(hA.id.uuidString.prefix(8)))", childTab: true)
        let hB = try XCTUnwrap(rB.handoff)
        XCTAssertTrue(rB.text.contains("stacked on **Depth A**"), rB.text)
        try await waitUntil { h.store.children(of: h.parent.id).count == 2 }
        let cB = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.title == "Depth B" })
        try await waitUntil { h.backends()[cB.id]?.prompts.count == 1 }

        h.delegations.refresh()
        let rC = homeDelegate(h, summary: "Depth C", dependsOn: "\(hB.summary) (handoff \(hB.id.uuidString.prefix(8)))", childTab: true)
        let hC = try XCTUnwrap(rC.handoff)
        XCTAssertTrue(rC.text.contains("stacked on **Depth B**"), rC.text)
        try await waitUntil { h.store.children(of: h.parent.id).count == 3 }
        let cC = try XCTUnwrap(h.store.children(of: h.parent.id).first { $0.title == "Depth C" })
        try await waitUntil { h.backends()[cC.id]?.prompts.count == 1 }
        XCTAssertEqual(h.coordinator.stackDepth(of: cC.id), 3)

        h.delegations.refresh()
        let rD = homeDelegate(h, summary: "Depth D", dependsOn: "\(hC.summary) (handoff \(hC.id.uuidString.prefix(8)))", childTab: true)
        XCTAssertTrue(rD.text.contains("Stack depth is already at the maximum of 3"), rD.text)
        XCTAssertEqual(h.store.children(of: h.parent.id).count, 3, "Depth 4 must stay queued")

        // 3. Protocol text & schema Home receives document stacked child tabs cleanly.
        let promptGuidance = h.delegations.homeHandoffRules
        let registryGuidance = CantripHomeProtocolRegistry.compactHomeProtocol(
            checksActions: false, approval: .ask, museEnabled: false, backgroundRules: "", command: "cantrip"
        )
        let delegateSchema = CantripHomeProtocol.schema(for: .delegate)
        XCTAssertTrue(promptGuidance.contains("stacked on"))
        XCTAssertTrue(promptGuidance.contains("stack depth at most 3"))
        XCTAssertFalse(promptGuidance.contains("Never set childTab with dependsOn"))
        XCTAssertTrue(registryGuidance.contains("stacked on that child's branch"))
        XCTAssertTrue(delegateSchema.contains("max stack depth 3"))

        print("STACKED_DEPENDS_AND_DEPTH: nonChildHeld=\(holds[depItem.id] != nil) depth3OK=\(h.coordinator.stackDepth(of: cC.id) == 3) depth4Refused=\(rD.text.contains("maximum of 3"))")
        if let line = registryGuidance.split(separator: "\n").first(where: { $0.contains("stacked on that child's branch") }) {
            print("STACKED_PROTOCOL_TEXT: \(line.trimmingCharacters(in: .whitespaces))")
        }
        print("STACKED_PROTOCOL_SCHEMA: \(delegateSchema)")
    }
}
