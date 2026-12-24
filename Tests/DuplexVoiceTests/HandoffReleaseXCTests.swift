import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// The rule behind HandoffDependencyXCTests: which finished handoffs count as done, which handoff a
/// "Depends on:" names, and what becomes of a dependent follow-up in a child tab or a goal.
@MainActor
final class HandoffReleaseXCTests: XCTestCase {
    private typealias Release = CantripHandoffRelease

    private func handoff(_ summary: String = "Phase 1", _ status: CantripHomeDelegation.Status = .completed,
                         _ state: CantripHomeDoneWhen.State? = nil, waiting: CantripHomeDoneWhen.Waiting? = nil,
                         prompt: String = "x", tab: UUID = UUID()) -> CantripHomeDelegation {
        var made = CantripHomeDelegation(tabID: tab, tabTitle: "Tab", summary: summary, prompt: prompt, createdAt: Date(), anchorMessageID: nil)
        made.status = status
        made.doneWhenState = state
        made.doneWhenWaiting = waiting
        return made
    }

    func testWhatCountsAsDone() {
        func kind(_ handoff: CantripHomeDelegation) -> String {
            switch Release.standing(handoff) {
            case .released: return "released"
            case .pending: return "pending"
            case .held: return "held"
            }
        }
        XCTAssertEqual(kind(handoff("a", .queued)), "pending")
        XCTAssertEqual(kind(handoff("a", .running)), "pending")
        XCTAssertEqual(kind(handoff("a", .completed, .checking)), "pending")
        XCTAssertEqual(kind(handoff("a", .failed)), "held")
        XCTAssertEqual(kind(handoff("a", .cancelled)), "held")
        XCTAssertEqual(kind(handoff("a", .completed, .notMet)), "held")
        XCTAssertEqual(kind(handoff("a", .completed, .notMet, waiting: .user)), "held")
        XCTAssertEqual(kind(handoff("a", .completed, .unchecked)), "held")
        XCTAssertEqual(kind(handoff("a", .completed, .met)), "released")
        XCTAssertEqual(kind(handoff("a", .completed)), "released", "no Done when to meet")
        // Everything the tab could do is done; the install or run only proves it.
        XCTAssertEqual(kind(handoff("a", .completed, .notMet, waiting: .install)), "released")
        XCTAssertEqual(kind(handoff("a", .completed, .notMet, waiting: .schedule)), "released")
        // A router outage says nothing about the work.
        var outage = handoff("a", .completed, .unchecked)
        outage.doneWhenHistory = [.init(at: Date(), state: CantripHomeDoneWhen.checkFailedState, note: nil, recheck: false)]
        XCTAssertEqual(kind(outage), "released")
        // A proof that only exists later never holds anything.
        var later = handoff("a", .completed, .met)
        later.provedLater = [.init(text: "A day of use", kind: .time)]
        XCTAssertEqual(kind(later), "released")
    }

    func testWhichHandoffADependencyNames() {
        let phase = handoff("Cluster Phase 3: coordinator, witness; standby")
        let other = handoff("Docs")
        let all = [phase, other]
        func named(_ text: String) -> [UUID] {
            Release.upstreams(of: "Goal: x\n\nDepends on: \(text) (it runs after that, not in a child tab)", itemID: nil, among: all).map(\.id)
        }
        XCTAssertEqual(named("Cluster Phase 3 (handoff \(phase.id.uuidString.prefix(8)))"), [phase.id])
        XCTAssertEqual(named(phase.id.uuidString.lowercased()), [phase.id])
        XCTAssertEqual(named("cluster phase 3: coordinator, witness; standby"), [phase.id])
        XCTAssertEqual(named("Docs; Cluster Phase 3: coordinator, witness; standby"), [other.id])
        XCTAssertEqual(named("the queue fix from this morning"), [], "words that name no handoff hold nothing")
        XCTAssertEqual(named("wait:\(phase.id.uuidString.prefix(8))"), [], "a wait has its own hold")
        XCTAssertEqual(Release.upstreams(of: "Goal: use Docs", itemID: nil, among: all).map(\.id), [])
        // One merged into another stands for that one.
        var merged = handoff("Old", .cancelled)
        merged.mergedIntoID = other.id
        XCTAssertEqual(Release.upstreams(of: "x\n\nDepends on: Old", itemID: nil, among: [merged, other]).map(\.id), [other.id])
    }

    func testAGoalsMilestoneWaitsForAHandoffThatIsntDone() async {
        let id = UUID()
        func result(_ held: String?) async -> GoalPredicateResult {
            await GoalPredicateEvaluator.evaluate(
                GoalPredicate(id: "p", kind: .handoffComplete, label: "Phase 1", delegationID: id), milestoneDelegationID: nil, milestoneWaiterID: nil,
                context: GoalPredicateContext(now: { Date() }, lookupHandoff: { _ in .init(status: .completed, outcome: "Done.", error: nil, held: held) }))
        }
        let held = await result("Held: “Phase 1” isn't finished.")
        XCTAssertFalse(held.passed)
        XCTAssertNil(held.errorFingerprint, "it waits; no failed attempt is charged")
        let done = await result(nil)
        XCTAssertTrue(done.passed)
    }

    /// A follow-up held in a child tab would keep that tab from landing, and the landing may be all
    /// the first one waits for. It goes back to the parent's queue, and its card with it.
    func testAHeldFollowUpLeavesTheChildTabSoItCanLand() async throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        final class Quiet: Backend {
            let kind: BackendKind = .copilot
            var prompts = 0
            func isAvailable() -> Bool { true }
            func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) { prompts += 1 }
            func cancel() {}
            func reset() {}
        }
        let backend = Quiet()
        func session(_ id: UUID = UUID()) -> ChatSession {
            let made = ChatSession(id: id, copilotBackend: backend, backendOverrides:
                Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
            made.messages = []
            return made
        }
        let home = session(ChatSession.cantripHomeID), parent = session(), childTab = session()
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID))
        manager.sessions = [parent, childTab]
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        let store = manager.childTabs.store
        defer {
            store.remove(childTab.id)
            [home, parent, childTab].forEach { $0.cancel() }
        }
        var first = handoff("Phase 1", .completed, .notMet, prompt: "Goal: Phase 1", tab: childTab.id)
        first.parentTabID = parent.id
        first.finishedAt = Date()
        first.doneWhenNote = "The commit isn't on origin/main."
        let text = "Goal: Phase 2\n\nDepends on: Phase 1 (handoff \(first.id.uuidString.prefix(8)))"
        var second = handoff("Phase 2", .queued, prompt: text, tab: childTab.id)
        second.parentTabID = parent.id
        var card = ChatMessage(role: .assistant, text: "Handing off.")
        card.delegations = [first, second]
        home.messages = [card]
        var record = ChildTab(id: childTab.id, parentID: parent.id, queueItemID: UUID(), title: "Phase 1", prompt: first.prompt,
                              parentTitle: "Parent", createdAt: Date(), updatedAt: Date())
        record.followUps = [text]
        store.upsert(record)
        childTab.queueFollowUp(text)
        XCTAssertEqual(childTab.queued.count, 1, "held")

        delegations.refresh()
        XCTAssertTrue(childTab.queued.isEmpty)
        XCTAssertEqual(parent.queued.map(\.text), [text], "it waits in the parent's queue")
        XCTAssertEqual(backend.prompts, 0)
        XCTAssertNotEqual(store.record(childTab.id)?.state, .working, "the child is free to land")
        delegations.refresh()
        let moved = home.messages.flatMap(\.delegations).first { $0.id == second.id }
        XCTAssertEqual(moved?.tabID, parent.id)
        XCTAssertEqual(moved?.status, .queued)

        // The first one lands and is met: the second starts in the parent by itself.
        delegations.update(first.id) { $0.doneWhenState = .met }
        delegations.refresh()
        XCTAssertTrue(parent.queued.isEmpty)
        XCTAssertTrue(parent.isStreaming)
    }
}
