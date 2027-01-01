import Foundation
import XCTest
@testable import Cantrip

/// The child-tab landing line through the real `ChildTabCoordinator`, `ChildTabStore`,
/// `TieredGatesEngine`, `ProtectedFileApproval`, and `ActionBroker` on throwaway repositories
/// with a bare `origin.git` remote and no `.cantrip/release-train.json`.
final class ChildTabLandingLineXCTests: ReleaseTrainTestCase {
    private var manager: SessionManager?
    private var savedGateOptions: TieredGateRunOptions = .preMerge
    private var savedPreMergeEnabled: Bool = true
    private var savedPolicyStore: AgentPolicyStore?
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

    // MARK: - Throwaway repository helpers

    private struct LineFixture {
        var repo: URL
        var origin: URL
        var base: String
        var gateLog: URL
    }

    private func makeLineRepo(
        folders: [String] = ["alpha", "beta", "gamma", "delta"],
        extraAlphaScript: String = ""
    ) throws -> LineFixture {
        let repo = tempRoot.appendingPathComponent("repo", isDirectory: true)
        let origin = tempRoot.appendingPathComponent("origin.git", isDirectory: true)
        let gateLog = tempRoot.appendingPathComponent("gate-runs.log")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "--bare", "-b", "main", origin.path], in: tempRoot)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Line Test"], in: repo)
        try git(["config", "user.email", "line@example.com"], in: repo)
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

        // No `check:` target so only `.cantrip/gates.json` path-scoped ship gates run, while
        // `Makefile` remains protected because shipGate invokes `make`.
        var makefile = ""
        for folder in folders {
            makefile += "test-\(folder):\n\t@for t in \(folder)/tests/*.sh; do sh \"$$t\" || exit 1; done\n"
        }
        try write(makefile, "Makefile", in: repo)
        try write("line=initial\n", "shared.txt", in: repo)

        for folder in folders {
            try write("ok\n", "\(folder)/base.txt", in: repo)
            let extra = folder == "alpha" ? extraAlphaScript : ""
            try write("""
            #!/bin/sh
            echo "\(folder)-tests" >> "\(gateLog.path)"
            \(extra)
            test -f \(folder)/base.txt || { echo "FAIL: test_\(folder)_base_missing"; exit 1; }
            if [ -f \(folder)/broken.txt ]; then
              echo "FAIL: test_\(folder)_broken"
              exit 1
            fi
            """, "\(folder)/tests/test_\(folder).sh", in: repo)
        }

        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        try git(["push", "-q", "-u", "origin", "main"], in: repo)

        let engine = TieredGatesEngine(trustStore: trust)
        let loaded = try engine.loadConfig(in: repo.path)
        try trust.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        let base = try git(["rev-parse", "origin/main"], in: repo).trimmingCharacters(in: .whitespacesAndNewlines)
        return LineFixture(repo: URL(fileURLWithPath: loaded.repoRoot), origin: origin, base: base, gateLog: gateLog)
    }

    private func makeChildTab(
        _ name: String,
        in fixture: LineFixture,
        finished: TimeInterval,
        dependsOn: [UUID]? = nil,
        commitEdit: Bool = true,
        edit: (URL) throws -> Void
    ) throws -> ChildTab {
        let branch = "cantrip/child/\(name)"
        let worktree = tempRoot.appendingPathComponent("worktrees/\(name)", isDirectory: true)
        try git(["worktree", "add", "-q", "-b", branch, worktree.path, "origin/main"], in: fixture.repo)
        try edit(worktree)
        if commitEdit {
            try git(["add", "-A"], in: worktree)
            try git(["commit", "-q", "-m", "Child \(name)"], in: worktree)
        }
        let finishedDate = Date(timeIntervalSince1970: finished)
        var record = ChildTab(
            id: UUID(),
            parentID: UUID(),
            queueItemID: UUID(),
            title: name,
            prompt: "Finish \(name)",
            parentTitle: "Parent",
            createdAt: finishedDate.addingTimeInterval(-60),
            updatedAt: finishedDate
        )
        record.repoRoot = fixture.repo.path
        record.worktree = worktree.path
        record.branch = branch
        record.baseBranch = "main"
        record.baseCommit = fixture.base
        record.remote = "origin"
        record.state = .finished
        record.finishedAt = finishedDate
        record.dependsOn = dependsOn
        return record
    }

    @MainActor
    private func makeCoordinator(landingLineEnabled: Bool = true) -> (SessionManager, ChildTabStore, ChildTabCoordinator) {
        ActionBroker.shared.resetForTesting(
            storageDir: tempRoot.appendingPathComponent("broker"),
            config: ActionBrokerConfig(),
            executor: DefaultActionBrokerExecutor()
        )
        let store = ChildTabStore(url: tempRoot.appendingPathComponent("child-tabs.json"))
        let manager = SessionManager()
        self.manager = manager
        let coordinator = ChildTabCoordinator(manager: manager, store: store)
        coordinator.train.enabled = { false }
        coordinator.landingLine.enabled = { landingLineEnabled }
        coordinator.landingLine.root = tempRoot.appendingPathComponent("landing-line", isDirectory: true)
        coordinator.landingLine.handoffs = { [] }
        return (manager, store, coordinator)
    }

    @MainActor
    private func wait(_ what: String, timeout: TimeInterval = 60, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    @discardableResult
    private func gitBare(_ arguments: [String], in bare: URL, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        try git(["--git-dir", bare.path] + arguments, in: tempRoot, file: file, line: line)
    }

    private func originTreeHash(_ bare: URL) throws -> String {
        try gitBare(["rev-parse", "refs/heads/main^{tree}"], in: bare).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func originSubjects(_ bare: URL) throws -> [String] {
        try gitBare(["log", "--format=%s", "refs/heads/main"], in: bare)
            .split(separator: "\n")
            .map(String.init)
    }

    private func loggedGates(at url: URL) -> [String] {
        (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
    }

    @MainActor
    private func openApprovalCards(_ path: String? = nil) -> [ActionBrokerCard] {
        ActionBroker.shared.cards.values.filter {
            $0.kind == .gatesTrust && $0.isOpen && (path == nil || $0.payload.args?["path"] == path)
        }
    }

    // MARK: - 1. Three finished children: ONE gate run, ONE push, tree == testedTree

    @MainActor
    func testThreeFinishedChildrenLandWithOneGateRunAndOnePush() async throws {
        let fixture = try makeLineRepo()
        // Add an unpushed local-only commit on the repo's own `main` branch (simulating a mini's
        // private host commit): the landing line must never push it or touch the local checkout.
        try write("private=host\n", "private-host.txt", in: fixture.repo)
        try git(["add", "private-host.txt"], in: fixture.repo)
        try git(["commit", "-q", "-m", "Private host commit"], in: fixture.repo)
        let privateLocalHead = try git(["rev-parse", "HEAD"], in: fixture.repo).trimmingCharacters(in: .whitespacesAndNewlines)

        let a = try makeChildTab("alpha-feature", in: fixture, finished: 100) { try self.write("a=1\n", "alpha/a.txt", in: $0) }
        let b = try makeChildTab("beta-feature", in: fixture, finished: 200) { try self.write("b=2\n", "beta/b.txt", in: $0) }
        let c = try makeChildTab("gamma-feature", in: fixture, finished: 300) { try self.write("c=3\n", "gamma/c.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator()
        for child in [c, a, b] { store.upsert(child) }
        coordinator.attach()

        await wait("landing line of three children") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let originTree = try originTreeHash(fixture.origin)
        print("LANDING_LINE_THREE: \(report.text) originTree=\(originTree)")

        XCTAssertEqual(report.orderedIDs, [a.id, b.id, c.id])
        XCTAssertEqual(report.mergedIDs, [a.id, b.id, c.id])
        XCTAssertEqual(report.gateRuns, 1, "expected exactly ONE ship-gate run for the stacked top")
        XCTAssertEqual(report.pushes, 1, "expected exactly ONE fast-forward push")
        XCTAssertEqual(report.rebuilds, 0)
        XCTAssertNotNil(report.testedTree)
        XCTAssertEqual(report.pushedTree, report.testedTree)
        XCTAssertEqual(originTree, report.testedTree, "tree on origin/main must equal the tested tree")

        for child in [a, b, c] {
            let settled = try XCTUnwrap(store.record(child.id))
            XCTAssertEqual(settled.state, .merged, "\(child.title) should be merged")
            XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(child.worktree)), "worktree removed")
            XCTAssertFalse(ChildTabGit.branchExists(fixture.repo.path, try XCTUnwrap(child.branch)), "branch removed")
        }
        XCTAssertEqual(try originSubjects(fixture.origin),
                       ["Child gamma-feature", "Child beta-feature", "Child alpha-feature", "Start"])
        XCTAssertEqual(try git(["rev-parse", "HEAD"], in: fixture.repo).trimmingCharacters(in: .whitespacesAndNewlines),
                       privateLocalHead, "repo's local private host commit must stay untouched and unpushed")
    }

    // MARK: - 2a. Middle child fails: isolated to waiting with failure, other two land

    @MainActor
    func testMiddleChildFailsReturnsToWaitingAndOtherTwoLand() async throws {
        let fixture = try makeLineRepo()
        let a = try makeChildTab("alpha-good", in: fixture, finished: 100) { try self.write("a=ok\n", "alpha/a.txt", in: $0) }
        let b = try makeChildTab("beta-bad", in: fixture, finished: 200) { try self.write("boom\n", "beta/broken.txt", in: $0) }
        let c = try makeChildTab("gamma-good", in: fixture, finished: 300) { try self.write("c=ok\n", "gamma/c.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator()
        for child in [a, b, c] { store.upsert(child) }
        coordinator.attach()

        await wait("landing line isolating failing middle child") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let originTree = try originTreeHash(fixture.origin)
        let badRecord = try XCTUnwrap(store.record(b.id))
        print("LANDING_LINE_MIDDLE_FAIL: \(report.text) badState=\(badRecord.state.rawValue) badNote=\(badRecord.note ?? "")")

        XCTAssertEqual(report.mergedIDs, [a.id, c.id])
        XCTAssertEqual(report.failedIDs, [b.id])
        XCTAssertEqual(report.pushes, 1)
        XCTAssertEqual(originTree, report.testedTree)
        XCTAssertEqual(store.record(a.id)?.state, .merged)
        XCTAssertEqual(store.record(c.id)?.state, .merged)
        XCTAssertEqual(badRecord.state, .finished)
        XCTAssertEqual(badRecord.lastGateLabel, "gates:beta-tests")
        XCTAssertEqual(badRecord.lastGateDiagnostic?.contains("FAIL: test_beta_broken"), true, badRecord.lastGateDiagnostic ?? "")
        XCTAssertTrue(badRecord.note?.hasPrefix("Waiting:") == true, badRecord.note ?? "")
        XCTAssertTrue(badRecord.note?.contains("FAIL: test_beta_broken") == true, badRecord.note ?? "")
        XCTAssertNotNil(badRecord.heldSignature)
        XCTAssertEqual(try originSubjects(fixture.origin),
                       ["Child gamma-good", "Child alpha-good", "Start"])

        // Retrying the unchanged failing child does not re-run gates.
        let beforeRuns = loggedGates(at: fixture.gateLog).count
        coordinator.queueMerge(b.id)
        await wait("quiet retry of unchanged failing child") {
            coordinator.mergingChild == nil && coordinator.landingLine.active.isEmpty
        }
        XCTAssertEqual(loggedGates(at: fixture.gateLog).count, beforeRuns)
        XCTAssertEqual(store.record(b.id)?.state, .finished)
    }

    // MARK: - 2b. Held child (Makefile approval) skipped while rest land, lands after approval

    @MainActor
    func testHeldChildIsSkippedWhileRestLandAndLandsAfterApproval() async throws {
        let fixture = try makeLineRepo()
        let a = try makeChildTab("alpha-clean", in: fixture, finished: 100) { try self.write("a=1\n", "alpha/a.txt", in: $0) }
        let b = try makeChildTab("makefile-edit", in: fixture, finished: 200) { worktree in
            let current = try String(contentsOf: worktree.appendingPathComponent("Makefile"), encoding: .utf8)
            try self.write(current + "extra:\n\t@true\n", "Makefile", in: worktree)
            try self.write("b=held\n", "beta/b.txt", in: worktree)
        }
        let c = try makeChildTab("gamma-clean", in: fixture, finished: 300) { try self.write("c=3\n", "gamma/c.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator()
        for child in [a, b, c] { store.upsert(child) }
        coordinator.attach()

        await wait("landing line skipping held child") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }
        await wait("approval card for Makefile") { !self.openApprovalCards("Makefile").isEmpty }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let heldRecord = try XCTUnwrap(store.record(b.id))
        print("LANDING_LINE_HELD: \(report.text) heldNote=\(heldRecord.note ?? "")")

        XCTAssertEqual(report.mergedIDs, [a.id, c.id])
        XCTAssertEqual(report.heldIDs, [b.id])
        XCTAssertEqual(report.gateRuns, 1)
        XCTAssertEqual(report.pushes, 1)
        XCTAssertEqual(store.record(a.id)?.state, .merged)
        XCTAssertEqual(store.record(c.id)?.state, .merged)
        XCTAssertEqual(heldRecord.state, .finished)
        XCTAssertTrue(heldRecord.waitsForApproval, heldRecord.note ?? "")
        XCTAssertFalse(try gitBare(["show", "refs/heads/main:Makefile"], in: fixture.origin).contains("extra:"))

        // Owner approves the Makefile card: held child lands automatically without re-committing.
        let card = try XCTUnwrap(openApprovalCards("Makefile").first)
        _ = try await ActionBroker.shared.approve(
            id: card.id,
            revision: card.revision,
            payloadDigest: card.payloadDigest,
            approvalNonce: card.approvalNonce,
            gesture: "mac_panel",
            executorLabel: "Test"
        )
        await wait("held child lands after approval") {
            store.record(b.id)?.state == .merged
                && coordinator.mergingChild == nil
                && coordinator.landingLine.active.isEmpty
        }

        XCTAssertTrue(try gitBare(["show", "refs/heads/main:Makefile"], in: fixture.origin).contains("extra:"))
        XCTAssertEqual(try originSubjects(fixture.origin).first, "Child makefile-edit")
        print("LANDING_LINE_HELD_AFTER_APPROVAL: \(b.title) -> \(store.record(b.id)?.state.rawValue ?? "nil")")
    }

    // MARK: - 2b (extra). Conflict while stacking & unfinished-rebase hold stay per child

    @MainActor
    func testConflictWhileStackingAndWorktreeHoldStayPerChild() async throws {
        let fixture = try makeLineRepo()
        let a = try makeChildTab("alpha-first", in: fixture, finished: 100) {
            try self.write("line=from-alpha\n", "shared.txt", in: $0)
            try self.write("a=1\n", "alpha/a.txt", in: $0)
        }
        let bConflict = try makeChildTab("beta-conflicts-alpha", in: fixture, finished: 200) {
            try self.write("line=from-beta\n", "shared.txt", in: $0)
            try self.write("b=2\n", "beta/b.txt", in: $0)
        }
        let cUnfinished = try makeChildTab("delta-unfinished-op", in: fixture, finished: 250) {
            try self.write("d=4\n", "delta/d.txt", in: $0)
        }
        // Simulate an unfinished rebase inside cUnfinished's worktree (per-child hold).
        let gitDir = try git(["rev-parse", "--git-dir"], in: URL(fileURLWithPath: try XCTUnwrap(cUnfinished.worktree)))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let rebaseApply = URL(fileURLWithPath: gitDir, relativeTo: URL(fileURLWithPath: try XCTUnwrap(cUnfinished.worktree)))
            .appendingPathComponent("rebase-merge", isDirectory: true)
        try FileManager.default.createDirectory(at: rebaseApply, withIntermediateDirectories: true)

        let dClean = try makeChildTab("gamma-clean", in: fixture, finished: 300) {
            try self.write("c=3\n", "gamma/c.txt", in: $0)
        }

        let (_, store, coordinator) = makeCoordinator()
        for child in [a, bConflict, cUnfinished, dClean] { store.upsert(child) }
        coordinator.attach()

        await wait("landing line with conflict and held worktree") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let conflictRecord = try XCTUnwrap(store.record(bConflict.id))
        let heldRecord = try XCTUnwrap(store.record(cUnfinished.id))

        XCTAssertEqual(report.mergedIDs, [a.id, dClean.id])
        XCTAssertEqual(report.conflictIDs, [bConflict.id])
        XCTAssertEqual(report.heldIDs, [cUnfinished.id])
        XCTAssertEqual(report.pushes, 1)
        XCTAssertEqual(conflictRecord.state, .conflict)
        XCTAssertEqual(conflictRecord.conflictFiles, ["shared.txt"])
        XCTAssertTrue(conflictRecord.actions.contains("resolve"), "conflict card still routes to parent tab resolution")
        XCTAssertEqual(heldRecord.state, .finished)
        XCTAssertTrue(heldRecord.note?.contains("rebase is unfinished") == true, heldRecord.note ?? "")
        try? FileManager.default.removeItem(at: rebaseApply)
    }

    // MARK: - 2c. origin/main moves during gate -> rebuild stack, re-test, fast-forward push (no force push)

    @MainActor
    func testOriginMainMovingDuringGateRebuildsStackWithoutForcePush() async throws {
        let externalClone = tempRoot.appendingPathComponent("external-clone", isDirectory: true)
        let moveSentinel = tempRoot.appendingPathComponent("moved-once.sentinel")
        let externalHeadFile = tempRoot.appendingPathComponent("external-commit.sha")
        let originPath = tempRoot.appendingPathComponent("origin.git").path

        // On the FIRST gate run only, simulate an external push (e.g. hand push or cask bump) to origin/main.
        let moveScript = """
        if [ ! -f "\(moveSentinel.path)" ]; then
          touch "\(moveSentinel.path)"
          git clone -q "\(originPath)" "\(externalClone.path)"
          git -C "\(externalClone.path)" config user.name "External Push"
          git -C "\(externalClone.path)" config user.email "external@example.com"
          echo "external=1" > "\(externalClone.path)/external.txt"
          git -C "\(externalClone.path)" add external.txt
          git -C "\(externalClone.path)" commit -q -m "External cask bump"
          git -C "\(externalClone.path)" rev-parse HEAD > "\(externalHeadFile.path)"
          git -C "\(externalClone.path)" push -q origin main
        fi
        """
        let fixture = try makeLineRepo(extraAlphaScript: moveScript)
        let a = try makeChildTab("alpha-move", in: fixture, finished: 100) { try self.write("a=1\n", "alpha/a.txt", in: $0) }
        let b = try makeChildTab("beta-move", in: fixture, finished: 200) { try self.write("b=2\n", "beta/b.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator()
        for child in [a, b] { store.upsert(child) }
        coordinator.attach()

        await wait("landing line rebuild after origin/main moved") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let externalSHA = try String(contentsOf: externalHeadFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        try git(["fetch", "-q", "origin", "main"], in: fixture.repo)
        let originHead = try gitBare(["rev-parse", "refs/heads/main"], in: fixture.origin).trimmingCharacters(in: .whitespacesAndNewlines)
        let originTree = try originTreeHash(fixture.origin)
        let externalIsAncestor = ChildTabGit.isAncestor(fixture.repo.path, externalSHA, of: originHead)
        print("LANDING_LINE_MAIN_MOVED: \(report.text) pushAttempts=\(report.pushAttempts) externalIsAncestor=\(externalIsAncestor)")

        XCTAssertEqual(report.mergedIDs, [a.id, b.id])
        XCTAssertEqual(report.rebuilds, 1, "moving origin/main must trigger one stack rebuild")
        XCTAssertEqual(report.pushAttempts, 2, "first push rejected, second push succeeded")
        XCTAssertEqual(report.pushes, 1)
        XCTAssertEqual(report.gateRuns, 2, "rebuilt stack must be re-tested before pushing")
        XCTAssertTrue(externalIsAncestor, "external commit must remain an ancestor (no force push)")
        XCTAssertEqual(originTree, report.testedTree)
        XCTAssertEqual(report.pushedTree, report.testedTree)
        XCTAssertEqual(try originSubjects(fixture.origin),
                       ["Child beta-move", "Child alpha-move", "External cask bump", "Start"])
    }

    // MARK: - 3a. Path-scoped gates chosen from EVERY stacked child's files

    @MainActor
    func testPathScopedShipGatesRunForEveryStackedChildsFiles() async throws {
        let fixture = try makeLineRepo(folders: ["alpha", "beta", "gamma", "delta"])
        let a = try makeChildTab("alpha-scoped", in: fixture, finished: 100) { try self.write("a=1\n", "alpha/a.txt", in: $0) }
        let b = try makeChildTab("beta-scoped", in: fixture, finished: 200) { try self.write("b=2\n", "beta/b.txt", in: $0) }
        let c = try makeChildTab("gamma-scoped", in: fixture, finished: 300) { try self.write("c=3\n", "gamma/c.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator()
        for child in [a, b, c] { store.upsert(child) }
        coordinator.attach()

        await wait("path-scoped landing line") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        let gateReport = try XCTUnwrap(report.gateReports.first)
        let ranIDs = gateReport.entries.filter { $0.status == .passed }.map(\.id)
        let skippedIDs = gateReport.entries.filter { $0.status == .skipped }.map(\.id)
        let logged = loggedGates(at: fixture.gateLog)
        print("LANDING_LINE_PATH_SCOPED: gateRuns=\(report.gateRuns) ran=\(ranIDs) skipped=\(skippedIDs) logged=\(logged)")

        XCTAssertEqual(report.gateRuns, 1)
        XCTAssertEqual(report.gateReports.count, 1)
        XCTAssertEqual(Set(ranIDs), Set(["alpha-tests", "beta-tests", "gamma-tests"]))
        XCTAssertEqual(skippedIDs, ["delta-tests"], "untouched folder gate should be skipped")
        XCTAssertEqual(Set(logged), Set(["alpha-tests", "beta-tests", "gamma-tests"]))
        XCTAssertEqual(logged.count, 3, "each touched gate ran once in the combined check")
    }

    // MARK: - 3b. Single finished child lands as before; setting switches line off

    @MainActor
    func testSingleFinishedChildAndSettingOffLandAsBefore() async throws {
        // (a) Single finished child with landing line ON -> bypasses landing line completely.
        let fixture = try makeLineRepo()
        let solo = try makeChildTab("solo-child", in: fixture, finished: 100) { try self.write("solo=1\n", "alpha/solo.txt", in: $0) }

        let (_, store, coordinator) = makeCoordinator(landingLineEnabled: true)
        store.upsert(solo)
        coordinator.attach()

        await wait("single finished child merge") {
            store.record(solo.id)?.state == .merged && coordinator.mergingChild == nil
        }
        let scratchCheckout = ChildTabLandingLine.checkoutPath(repo: fixture.repo.path, root: coordinator.landingLine.root)
        XCTAssertTrue(coordinator.landingLine.reports.isEmpty, "single child must land via existing ChildTabMerge.perform")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratchCheckout), "no landing-line checkout created for single child")
        print("LANDING_LINE_SINGLE: state=\(store.record(solo.id)?.state.rawValue ?? "nil") lineReports=\(coordinator.landingLine.reports.count)")

        // (b) Setting switched OFF -> multiple finished children land one at a time via ChildTabMerge.perform.
        let base2 = try git(["rev-parse", "origin/main"], in: fixture.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        var fixture2 = fixture
        fixture2.base = base2
        let x = try makeChildTab("off-alpha", in: fixture2, finished: 200) { try self.write("x=1\n", "alpha/x.txt", in: $0) }
        let y = try makeChildTab("off-beta", in: fixture2, finished: 300) { try self.write("y=2\n", "beta/y.txt", in: $0) }

        let (_, store2, coordinator2) = makeCoordinator(landingLineEnabled: false)
        for child in [x, y] { store2.upsert(child) }
        coordinator2.attach()

        await wait("two children landing one at a time with setting off") {
            store2.record(x.id)?.state == .merged
                && store2.record(y.id)?.state == .merged
                && coordinator2.mergingChild == nil
        }
        let scratch2 = ChildTabLandingLine.checkoutPath(repo: fixture2.repo.path, root: coordinator2.landingLine.root)
        XCTAssertTrue(coordinator2.landingLine.reports.isEmpty, "setting off must bypass landing line")
        XCTAssertFalse(FileManager.default.fileExists(atPath: scratch2))

        // (c) Setting round-trips through AppSettings dotfile config (`cantrip config set childTabsLandingLine false`).
        let settings = AppSettings.shared
        let original = settings.childTabsLandingLine
        defer { settings.childTabsLandingLine = original }
        XCTAssertEqual(settings.applySettings(["childTabsLandingLine": false]), ["childTabsLandingLine"])
        XCTAssertFalse(settings.childTabsLandingLine)
        XCTAssertEqual(settings.dotfileValues["childTabsLandingLine"] as? Bool, false)
        XCTAssertEqual(settings.applySettings(["childTabsLandingLine": true]), ["childTabsLandingLine"])
        XCTAssertTrue(settings.childTabsLandingLine)
        XCTAssertEqual(settings.dotfileValues["childTabsLandingLine"] as? Bool, true)
    }

    // MARK: - 4. dependsOn wins over finishedAt + rebase-safe landed detection

    @MainActor
    func testDependsOnOrderWinsOverFinishedAtAndRebaseSafeLandedDetection() async throws {
        let fixture = try makeLineRepo()
        // Child A finished LATER (t=300), Child B finished EARLIER (t=100) but depends on A.
        let a = try makeChildTab("upstream-a", in: fixture, finished: 300) {
            try self.write("step=1\n", "alpha/order.txt", in: $0)
        }
        let b = try makeChildTab("downstream-b", in: fixture, finished: 100, dependsOn: [a.id]) {
            try self.write("step=2\n", "beta/after-a.txt", in: $0)
        }

        let (_, store, coordinator) = makeCoordinator()
        for child in [b, a] { store.upsert(child) }
        coordinator.attach()

        await wait("dependsOn-ordered landing line") {
            coordinator.landingLine.reports.count == 1
                && coordinator.landingLine.active.isEmpty
                && coordinator.mergingChild == nil
        }

        let report = try XCTUnwrap(coordinator.landingLine.reports.first)
        XCTAssertEqual(report.orderedIDs, [a.id, b.id], "dependsOn must win over earlier finishedAt")
        XCTAssertEqual(report.mergedIDs, [a.id, b.id])
        XCTAssertEqual(try originSubjects(fixture.origin),
                       ["Child downstream-b", "Child upstream-a", "Start"])

        // Rebase-safe landed detection: cherry-pick a child's commit onto main (different SHA, not an ancestor).
        let baseNow = try git(["rev-parse", "origin/main"], in: fixture.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        var fixtureNow = fixture
        fixtureNow.base = baseNow
        let rebased = try makeChildTab("rebased-check", in: fixtureNow, finished: 400) {
            try self.write("rebased=yes\n", "delta/rebased.txt", in: $0)
        }
        let origTip = try git(["rev-parse", try XCTUnwrap(rebased.branch)], in: fixture.repo)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Advance main with another commit first, then cherry-pick origTip so the commit hash differs.
        try git(["checkout", "-q", "main"], in: fixture.repo)
        try git(["reset", "--hard", "-q", "origin/main"], in: fixture.repo)
        try write("filler\n", "delta/filler.txt", in: fixture.repo)
        try git(["add", "delta/filler.txt"], in: fixture.repo)
        try git(["commit", "-q", "-m", "Advance main"], in: fixture.repo)
        try git(["cherry-pick", origTip], in: fixture.repo)
        try git(["push", "-q", "origin", "main"], in: fixture.repo)
        let newOriginHead = try git(["rev-parse", "origin/main"], in: fixture.repo).trimmingCharacters(in: .whitespacesAndNewlines)

        XCTAssertNotEqual(origTip, newOriginHead)
        XCTAssertFalse(ChildTabGit.isAncestor(fixture.repo.path, origTip, of: "origin/main"), "rebased commit is not an ancestor")
        XCTAssertTrue(ChildTabGit.isLanded(repo: fixture.repo.path, branch: try XCTUnwrap(rebased.branch), in: "origin/main"),
                      "git cherry must still detect rebased commit as landed")
        var mergedWithPreRebaseSHA = rebased
        mergedWithPreRebaseSHA.state = .merged
        mergedWithPreRebaseSHA.mergeCommit = origTip
        let probe = CantripHomeLanding.probe(mergedWithPreRebaseSHA, replies: [])
        XCTAssertEqual(probe?.tip, newOriginHead)
        XCTAssertEqual(probe?.target, "origin/main")
    }
}
