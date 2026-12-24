import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// A handoff that ends with unmet items, or waiting on a decision only the user can make, isn't
/// done for the work that depends on it: that stays queued while the rest of the queue goes on, and
/// starts by itself once a later check finds the first one met. Real delegations, queue and hooks;
/// the tabs, the backend and the checker's answers are the test's own.
@MainActor
final class HandoffDependencyXCTests: XCTestCase {
    private typealias Check = CantripHomeDoneWhen
    private var directory: URL!
    private var savedCheck: ((Check.Input, MessageRouter.Provider) async throws -> Check.Verdict)!
    private var opened: [ChatSession] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("depends-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savedCheck = Check.check
    }

    override func tearDown() async throws {
        Check.check = savedCheck
        CantripHandoffChaining.onHookExecuted = nil
        opened.forEach { $0.cancel() }
        opened = []
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        var prompts: [String] = []
        private var sink: ((BackendEvent) -> Void)?
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            sink = onEvent
        }
        func finish(_ reply: String) {
            let sink = sink
            self.sink = nil
            sink?(.textDelta(reply))
            sink?(.done)
        }
        func cancel() { sink = nil }
        func reset() {}
    }

    private func session(_ id: UUID = UUID(), _ backend: TabBackend = TabBackend()) -> ChatSession {
        let made = ChatSession(id: id, copilotBackend: backend, backendOverrides:
            Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
        made.messages = []
        opened.append(made)
        return made
    }

    private struct World {
        var home: ChatSession
        var tab: ChatSession
        var backend: TabBackend
        var manager: SessionManager
        var delegations: CantripHomeDelegations
    }

    private func world() -> World {
        let backend = TabBackend()
        let home = session(ChatSession.cantripHomeID), tab = session(UUID(), backend)
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID))
        manager.sessions = [tab]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        manager.upcoming = upcoming
        CantripHomeDelegations.shared.attach(manager: manager)
        return World(home: home, tab: tab, backend: backend, manager: manager, delegations: .shared)
    }

    /// Hands `summary` to the world's tab the way Home does, with its card in Home's chat.
    @discardableResult
    private func hand(_ world: World, _ summary: String, after: CantripHomeDelegation? = nil) throws -> CantripHomeDelegation {
        let prompt = try CantripHomeHandoffBrief(
            goal: summary, context: [], constraints: [], doneWhen: "\(summary) is proved.",
            dependsOn: after.map { "\($0.summary) (handoff \($0.id.uuidString.prefix(8)))" }
        ).composed(origin: .home(request: nil))
        let handoff = try world.delegations.dispatch(.init(tabID: world.tab.id, summary: summary, prompt: prompt))
        var card = ChatMessage(role: .assistant, text: "Handing off.")
        card.delegations = [handoff]
        world.home.messages.append(card)
        return handoff
    }

    private func current(_ world: World, _ handoff: CantripHomeDelegation) -> CantripHomeDelegation? {
        world.home.messages.flatMap(\.delegations).first { $0.id == handoff.id }
    }

    private func started(_ world: World, _ summary: String) -> Bool {
        world.backend.prompts.contains { $0.contains("Goal: \(summary)") }
    }

    private func waitUntil(_ what: String, timeout: TimeInterval = 20, line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting: \(what)", line: line)
                throw MessageRoutingError.timeout
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    /// Long enough for a finished turn, its check and the queue's next start to have happened.
    private func settle() async throws { try await Task.sleep(nanoseconds: 2_500_000_000) }

    func testWorkWaitingOnTheOwnerHoldsOnlyWhatDependsOnIt() async throws {
        let world = world()
        var approved = false
        Check.check = { input, _ in
            if input.doneWhen.hasPrefix("Phase 1"), !approved {
                return .init(met: false, missing: "Whether to delete the old table is the owner's decision.", needsUser: true,
                             confidence: 0.9, waitingFor: .user)
            }
            return .init(met: true, evidence: ["it is proved by 12 passing tests"])
        }
        let first = try hand(world, "Phase 1")
        try await waitUntil("Phase 1 starts") { self.started(world, "Phase 1") }
        let second = try hand(world, "Phase 2", after: first)
        try hand(world, "Unrelated cleanup")
        XCTAssertEqual(world.tab.queued.count, 2)

        world.backend.finish("Everything but the old table is done. Whether to delete it is yours to decide.")
        try await waitUntil("the independent handoff starts") { self.started(world, "Unrelated cleanup") }
        XCTAssertFalse(started(world, "Phase 2"), "Phase 1 waits on the owner, so Phase 2 must not start")
        try await waitUntil("Phase 1's check") { self.current(world, first)?.isActive == false }
        XCTAssertEqual(current(world, first)?.doneWhenWaiting, .user)

        world.backend.finish("The cleanup is proved by 12 passing tests.")
        try await settle()
        XCTAssertFalse(started(world, "Phase 2"), "nor when the tab has nothing else to do")
        XCTAssertEqual(world.tab.queued.map(\.id), [second.queueItemID].compactMap { $0 })
        XCTAssertNotNil(world.tab.queueHoldReason, "clients say the queue is held")
        XCTAssertFalse(world.tab.holdsRestart, "and a staged update doesn't wait for it")
        XCTAssertTrue(world.tab.queuePlans.values.contains { $0.reason.contains("“Phase 1” waits for you") }, "\(world.tab.queuePlans)")

        // The owner decides in the tab: their message isn't stuck behind the held handoff, and once
        // the later check finds Phase 1 met, Phase 2 starts by itself.
        approved = true
        world.tab.submitRemote("Yes, delete the old table.", mode: .queue)
        try await waitUntil("the owner's message runs") { world.backend.prompts.contains { $0.contains("Yes, delete the old table.") } }
        XCTAssertFalse(started(world, "Phase 2"))
        world.backend.finish("Deleted the old table; it is proved by 12 passing tests.")
        try await waitUntil("Phase 2 starts") { self.started(world, "Phase 2") }
        XCTAssertEqual(current(world, first)?.doneWhenState, .met)
    }

    func testUnmetItemsHoldWhatDependsOnThemUntilSendNow() async throws {
        let world = world()
        // A new reason each time: the same one twice isn't sent back again.
        Check.check = { input, _ in
            .init(met: false, missing: "The migration was never run (after \(input.replies.count) replies).", confidence: 0.9,
                  issue: .missingEvidence)
        }
        let first = try hand(world, "Phase 1")
        try await waitUntil("Phase 1 starts") { self.started(world, "Phase 1") }
        let second = try hand(world, "Phase 2", after: first)
        // Its two send-backs go to the tab ahead of the held handoff.
        for round in 1...Check.maximumSendBacks {
            world.backend.finish("Wrote the migration.")
            try await waitUntil("send-back \(round)") { world.backend.prompts.filter { $0.contains(Check.sendBackPrefix) }.count == round }
            XCTAssertFalse(started(world, "Phase 2"))
        }
        world.backend.finish("Wrote the migration. It hasn't run.")
        try await waitUntil("Phase 1 ends") { self.current(world, first)?.isActive == false }
        try await settle()
        XCTAssertEqual(current(world, first)?.doneWhenState, .notMet)
        XCTAssertFalse(started(world, "Phase 2"), "Phase 1 has unmet items, so Phase 2 must not start")

        let item = try XCTUnwrap(world.tab.queued.first)
        XCTAssertEqual(item.id, second.queueItemID)
        XCTAssertNil(world.tab.sendQueuedNow(id: item.id), "Send now starts it anyway")
        try await waitUntil("Phase 2 starts") { self.started(world, "Phase 2") }
    }

    /// A finished one holds nothing: the next phase starts as soon as its check passes.
    func testAMetHandoffReleasesTheNextOneAtOnce() async throws {
        let world = world()
        Check.check = { _, _ in .init(met: true, evidence: ["it is proved by 12 passing tests"]) }
        let first = try hand(world, "Phase 1")
        try await waitUntil("Phase 1 starts") { self.started(world, "Phase 1") }
        try hand(world, "Phase 2", after: first)
        let ended = Date()
        world.backend.finish("Phase 1 is done; it is proved by 12 passing tests.")
        try await waitUntil("Phase 2 starts") { self.started(world, "Phase 2") }
        print(String(format: "Phase 2 started %.2f s after Phase 1's turn ended (the check itself took no time)", Date().timeIntervalSince(ended)))
        XCTAssertEqual(current(world, first)?.doneWhenState, .met)
        XCTAssertTrue(world.tab.queued.isEmpty)
    }

    /// `onComplete` follow-ups: one that needs success waits for it, one that doesn't fires at once.
    func testFollowUpsFireOnlyOnceTheHandoffIsDone() throws {
        let world = world()
        var fired: [String] = []
        CantripHandoffChaining.onHookExecuted = { _, hook, _ in fired.append(hook.message ?? "") }
        var handoff = CantripHomeDelegation(tabID: world.tab.id, tabTitle: "Tab", summary: "Phase 1", prompt: "x",
                                            createdAt: Date(), anchorMessageID: nil)
        handoff.status = .completed
        handoff.finishedAt = Date()
        handoff.doneWhenState = .notMet
        handoff.onComplete = [.init(kind: .notify, message: "done"), .init(kind: .notify, message: "ended", onlyOnSuccess: false)]
        CantripHandoffChaining.executeIfNeeded(delegation: &handoff, manager: world.manager)
        XCTAssertEqual(fired, ["ended"], "unmet items aren't success")
        CantripHandoffChaining.executeIfNeeded(delegation: &handoff, manager: world.manager)
        XCTAssertEqual(fired, ["ended"], "each fires once")
        handoff.doneWhenState = .met
        CantripHandoffChaining.executeIfNeeded(delegation: &handoff, manager: world.manager)
        CantripHandoffChaining.executeIfNeeded(delegation: &handoff, manager: world.manager)
        XCTAssertEqual(fired, ["ended", "done"])
        XCTAssertNotNil(handoff.onCompleteFiredAt)
    }
}
