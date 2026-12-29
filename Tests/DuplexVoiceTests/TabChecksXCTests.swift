import Foundation
import XCTest
@testable import Cantrip

/// "Checks running" (`TabChecksState`): a child's merge gates mark the child and its parent busy
/// while they run, clear when they end, and a retry shows its running state instead of the
/// failure it replaces. Real git fixture, gate held open by a semaphore.
final class TabChecksXCTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-tab-checks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func git(_ args: [String], in dir: String) throws -> String {
        let result = try ProcessRunner.run("/usr/bin/git", args, directory: URL(fileURLWithPath: dir), errorOutput: .merge, timeout: 15)
        guard result.succeeded else { throw NSError(domain: "TabChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: result.text]) }
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private func wait(_ what: String, timeout: TimeInterval = 30, until done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !done(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(done(), "timed out waiting for \(what)")
    }

    private func record(state: ChildTab.State, title: String = "Collapse reasoning step") -> ChildTab {
        var record = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: title, prompt: "Work",
                              parentTitle: "Cantrip", touches: [], createdAt: Date(), updatedAt: Date())
        record.state = state
        record.baseBranch = "main"
        return record
    }

    // MARK: Resolver

    func testResolverPrecedenceAndParentHold() {
        var child = record(state: .finished)
        child.note = "Waiting: pre-merge check (make check) failed: boom. Fix in the child tab and commit, or choose Try Again."
        // A waiting child (gate failed, nothing running) is not busy, and shows its failure.
        XCTAssertNil(TabChecksState.resolve(own: child, children: []))
        XCTAssertTrue(child.statusLine.hasPrefix("Waiting: pre-merge check"))
        XCTAssertEqual(child.actions, ["retry", "discard", "open"])

        // Its retry's gate starts: the failure gives way to the running state.
        child.checksRunning = TabChecksState.gateDetail(child, label: "iOS launch gate")
        XCTAssertEqual(child.statusLine, "Merging · running checks (iOS launch gate)")
        XCTAssertEqual(TabChecksState.resolve(own: child, children: [])?.detail, "Merging · running checks (iOS launch gate)")
        XCTAssertNil(child.snapshot["note"], "the old failure isn't sent while the retry runs")
        XCTAssertEqual(child.snapshot["checksDetail"] as? String, "Merging · running checks (iOS launch gate)")
        XCTAssertEqual(child.actions, ["open"], "no Retry while one runs")
        XCTAssertEqual(child.fallbackText.contains("failed"), false)

        // The parent whose queue the merging child holds shows it too.
        let parentState = TabChecksState.resolve(own: nil, children: [child])
        XCTAssertEqual(parentState?.detail, "Child tab “Collapse reasoning step” · Merging · running checks (iOS launch gate)")
        XCTAssertEqual(parentState?.snapshot["checksRunning"] as? Bool, true)
        XCTAssertEqual(parentState.map { TabChecksState.label == "Checks running" && !$0.detail.isEmpty }, true)

        // A merge in flight counts before its gates start; a conflict the parent resolves doesn't.
        var merging = record(state: .merging)
        XCTAssertEqual(TabChecksState.resolve(own: merging, children: [])?.detail, "Merging into main")
        merging.resolveRequested = true
        XCTAssertNil(TabChecksState.resolve(own: merging, children: []))
        XCTAssertNil(TabChecksState.resolve(own: nil, children: [merging]))

        // Pushing children and the post-turn gate.
        var pushing = record(state: .merging)
        pushing.remote = "origin"
        XCTAssertEqual(TabChecksState.gateDetail(pushing, label: "make check"), "Pushing · running checks (make check)")
        XCTAssertEqual(TabChecksState.resolve(own: nil, children: [], postTurnGate: (true, "make check"))?.detail,
                       "Running post-turn gate (make check)")
        XCTAssertNil(TabChecksState.resolve(own: nil, children: [], postTurnGate: (false, "make check")))

        // Settled or still-working children don't hold anything, even with a stale line.
        var merged = record(state: .merged)
        merged.checksRunning = "Merging · running checks (make check)"
        XCTAssertNil(TabChecksState.resolve(own: merged, children: []))
        XCTAssertNil(TabChecksState.resolve(own: nil, children: [record(state: .working)]))
    }

    @MainActor
    func testRelaunchDropsAStaleRunningLine() throws {
        let url = root.appendingPathComponent("child-tabs.json")
        var child = record(state: .finished)
        child.note = "Waiting: pre-merge check (make check) failed: boom."
        child.checksRunning = "Merging · running checks (make check)"
        ChildTabStore(url: url).upsert(child)
        let reloaded = ChildTabStore(url: url).record(child.id)
        XCTAssertNil(reloaded?.checksRunning)
        XCTAssertEqual(reloaded?.statusLine, "Waiting: pre-merge check (make check) failed: boom.")
    }

    // MARK: Through the coordinator: start, fail, retry, finish

    @MainActor
    func testGateRunStartFailRetryAndFinish() async throws {
        let repo = root.appendingPathComponent("repo", isDirectory: true).path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Cantrip Test"], in: repo)
        try git(["config", "user.email", "test@example.com"], in: repo)
        try "base\n".write(toFile: repo + "/base.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: repo)
        try git(["commit", "-q", "-m", "Start"], in: repo)
        let base = try git(["rev-parse", "HEAD"], in: repo)

        var child = record(state: .finished)
        let branch = "cantrip/child/checks-\(child.id.uuidString.prefix(6).lowercased())"
        let worktree = root.appendingPathComponent("wt", isDirectory: true).path
        _ = try ChildTabGit.createWorktree(repo: repo, branch: branch, path: worktree)
        try "child\n".write(toFile: worktree + "/child.txt", atomically: true, encoding: .utf8)
        try git(["add", "."], in: worktree)
        try git(["commit", "-q", "-m", "Child work"], in: worktree)
        child.repoRoot = repo
        child.worktree = worktree
        child.branch = branch
        child.baseCommit = base

        // The gate blocks until the test lets it finish with `outcome`.
        final class Gate: @unchecked Sendable {
            let lock = NSLock()
            var open = DispatchSemaphore(value: 0)
            var outcome: ChildTabMerge.PreMergeCheckResult = .passed(label: "pre-merge check")
            var runs = 0
        }
        let gate = Gate()
        let saved = (ChildTabMerge.preMergeCheckOverride, ChildTabMerge.preMergeCheckEnabled, ChildTabCoordinator.waitingRetryInterval)
        ChildTabMerge.preMergeCheckEnabled = true
        ChildTabCoordinator.waitingRetryInterval = 3_600_000_000_000
        ChildTabMerge.preMergeCheckOverride = { _, _ in
            gate.lock.withLock { gate.runs += 1 }
            gate.open.wait()
            return gate.lock.withLock { gate.outcome }
        }
        defer {
            (ChildTabMerge.preMergeCheckOverride, ChildTabMerge.preMergeCheckEnabled, ChildTabCoordinator.waitingRetryInterval) = saved
        }

        let store = ChildTabStore(url: root.appendingPathComponent("child-tabs.json"))
        store.upsert(child)
        let manager = SessionManager()
        let coordinator = ChildTabCoordinator(manager: manager, store: store)
        let id = child.id, parentID = child.parentID
        let running = "Merging · running checks (pre-merge check)"

        // START: the gate runs, so the child and its parent are busy, with the gate named.
        coordinator.queueMerge(id)
        await wait("the gate to start") { store.record(id)?.checksRunning != nil }
        XCTAssertEqual(store.record(id)?.statusLine, running)
        XCTAssertEqual(coordinator.checksState(for: id)?.detail, running)
        XCTAssertEqual(coordinator.checksState(for: parentID)?.detail, "Child tab “Collapse reasoning step” · \(running)")
        print("start: child=\(coordinator.checksState(for: id)?.detail ?? "-") parent=\(coordinator.checksState(for: parentID)?.detail ?? "-")")

        // FAIL: the gate fails; the running state clears and the failure shows.
        gate.lock.withLock { gate.outcome = .failed(label: "make check", detail: "test_one failed") }
        gate.open.signal()
        await wait("the failure") { store.record(id)?.state == .finished && store.record(id)?.note != nil && coordinator.mergingChild == nil }
        let failed = try XCTUnwrap(store.record(id))
        XCTAssertNil(failed.checksRunning)
        XCTAssertTrue(failed.statusLine.contains("pre-merge check (make check) failed: test_one failed"), failed.statusLine)
        XCTAssertNil(coordinator.checksState(for: id))
        XCTAssertNil(coordinator.checksState(for: parentID))
        print("fail: \(failed.statusLine)")

        // RETRY (same commit, same failure): while it runs the old failure is gone; it comes back
        // unchanged when the gate fails again.
        var held = failed
        held.heldSignature = nil // what Try Again does
        store.upsert(held)
        coordinator.queueMerge(id)
        await wait("the retry's gate") { store.record(id)?.checksRunning != nil }
        let retrying = try XCTUnwrap(store.record(id))
        XCTAssertEqual(retrying.state, .finished)
        XCTAssertEqual(retrying.statusLine, running, "retry shows the running state, not the old failure")
        XCTAssertNil(retrying.snapshot["note"])
        XCTAssertEqual(coordinator.checksState(for: id)?.detail, running)
        print("retry: \(retrying.statusLine)")
        gate.open.signal()
        await wait("the retry to end") { coordinator.mergingChild == nil && store.record(id)?.checksRunning == nil }
        XCTAssertTrue(store.record(id)?.statusLine.contains("failed: test_one failed") == true)
        XCTAssertNil(coordinator.checksState(for: parentID))

        // TIMED OUT (Try Again once more): stopped at its limit. Still held, but not called a failure.
        var again = try XCTUnwrap(store.record(id))
        again.heldSignature = nil
        store.upsert(again)
        gate.lock.withLock { gate.outcome = .timedOut(label: "make check", detail: ChildTabMerge.timeoutDetail(60)) }
        coordinator.queueMerge(id)
        await wait("the third try's gate") { store.record(id)?.checksRunning != nil }
        gate.open.signal()
        await wait("the third try to end") { coordinator.mergingChild == nil && store.record(id)?.checksRunning == nil }
        let stopped = try XCTUnwrap(store.record(id))
        XCTAssertEqual(stopped.state, .finished)
        XCTAssertTrue(stopped.statusLine.contains("pre-merge check (make check) timed out: "), stopped.statusLine)
        XCTAssertFalse(stopped.statusLine.contains("failed"), stopped.statusLine)
        XCTAssertEqual(stopped.snapshot["note"] as? String, stopped.note, "the card shows the same words")
        XCTAssertNotNil(stopped.heldSignature, "it waits for Try Again")
        XCTAssertTrue(stopped.waitsForUser)

        // FINISH: a fix commit, the retry passes and merges; nothing runs for either tab.
        try "child fixed\n".write(toFile: worktree + "/child.txt", atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "Fix"], in: worktree)
        gate.lock.withLock { gate.outcome = .passed(label: "make check") }
        coordinator.queueMerge(id)
        await wait("the fixed retry's gate") { store.record(id)?.checksRunning != nil }
        XCTAssertEqual(store.record(id)?.statusLine, running)
        gate.open.signal()
        await wait("the merge") { store.record(id)?.state == .merged }
        XCTAssertNil(store.record(id)?.checksRunning)
        XCTAssertNil(coordinator.checksState(for: id))
        XCTAssertNil(coordinator.checksState(for: parentID))
        XCTAssertEqual(gate.lock.withLock { gate.runs }, 4)
        print("finish: \(store.record(id)?.statusLine ?? "-")")
    }
}
