import Foundation

/// Queued handoffs that depend on another handoff ("Depends on:") start only once that one is done
/// (`CantripHandoffRelease`), not when its turn ends. The rest of the queue goes round them, their
/// rows say what they wait for, and Send now starts one anyway.
/// Docs: cantrip-home.md "Handoffs", sessions-and-council.md.
@MainActor
extension ChatSession {
    static let handoffHoldStatus = "Queued work waits for the handoff it depends on. Send now starts it anyway."
    static let handoffReleasedReason = "Runs in order: the handoff it depended on is done"

    /// Whether a queued message says it depends on other work (cheap; asked on every refresh).
    var hasDependentQueue: Bool {
        queued.contains { $0.text.contains(CantripHomeHandoffBrief.dependsOnLabel) }
    }

    /// Queued items held by a handoff they depend on, and why.
    func handoffHolds() -> [UUID: CantripHandoffRelease.Standing] {
        guard hasDependentQueue else { return [:] }
        let delegations = CantripHomeDelegations.shared
        var holds: [UUID: CantripHandoffRelease.Standing] = [:]
        // At launch the queue can come back before Home's handoffs do; they ask again once attached.
        guard delegations.attachedManager != nil else {
            for item in queued where Self.extractDependencies(from: [item.text])
                .contains(where: { !CantripHandoffRelease.handoffIDs(in: $0).isEmpty }) {
                holds[item.id] = .pending("Checking the handoff it depends on.")
            }
            return holds
        }
        let handoffs = delegations.allHandoffs
        for item in queued where item.text.contains(CantripHomeHandoffBrief.dependsOnLabel) {
            holds[item.id] = CantripHandoffRelease.hold(on: item.text, itemID: item.id, among: handoffs)
        }
        return holds
    }

    /// Whether `prompt`, about to start on this idle tab, has to wait in the queue instead.
    func isHeldByHandoff(_ prompt: String) -> Bool {
        guard prompt.contains(CantripHomeHandoffBrief.dependsOnLabel),
              CantripHomeDelegations.shared.attachedManager != nil else { return false }
        return CantripHandoffRelease.hold(on: prompt, itemID: nil, among: CantripHomeDelegations.shared.allHandoffs) != nil
    }

    /// The holds now, written on their queue rows.
    @discardableResult
    func applyHandoffHolds() -> [UUID: CantripHandoffRelease.Standing] {
        let holds = handoffHolds()
        // While the tab is parked on its own wait, the row names that wait (`dependsOnWaitReason`).
        for item in queued where !hasQueueHoldingActiveWaits {
            let plan = queuePlans[item.id]
            let reason = holds[item.id]?.reason ?? (handoffHeldItems.contains(item.id) ? Self.handoffReleasedReason : nil)
            guard let reason, plan?.reason != reason else { continue }
            adjustQueuePlan(item.id, plan?.explained(reason, kind: .queue)
                ?? QueuePlan(kind: .queue, reason: reason, title: ChildTabCoordinator.handoffTitle(item.text), repo: nil, touches: []))
        }
        if handoffHeldItems != Set(holds.keys) {
            handoffHeldItems = Set(holds.keys)
            remoteQueueRevision = UUID()
        }
        return holds
    }

    /// Whether nothing queued can start because of the handoffs it depends on (the turn that just
    /// ended was the last for now).
    func holdsWholeQueueForHandoffs() -> Bool {
        guard hasDependentQueue, applyHandoffHolds().count == queued.count else { return false }
        deliveryStatus = Self.handoffHoldStatus
        return true
    }

    /// Runs when Home's handoffs changed: starts what is no longer held.
    func handoffsChanged() {
        let before = handoffHeldItems
        let holds = applyHandoffHolds()
        if holds.isEmpty, deliveryStatus == Self.handoffHoldStatus { deliveryStatus = nil }
        guard !isStreaming, !before.subtracting(holds.keys).isEmpty else { return }
        drainQueue()
    }

    /// Why the queue is held, for clients (`queueHoldReason`); nil while something in it can start.
    var handoffHoldReason: String? {
        let holds = handoffHolds()
        guard !holds.isEmpty, holds.count == queued.count else { return nil }
        return "waiting for the handoff it depends on"
    }
}

/// A child tab lands its commits once its queue is empty, and what it finished may only count as
/// done once they landed. So a follow-up held there by work that ended goes back to the parent's
/// queue, where it waits without keeping the child from landing.
extension ChildTabCoordinator {
    func returnHeldFollowUps(of child: ChatSession) {
        guard !child.isStreaming, !child.queued.isEmpty, child.pendingInputs.isEmpty,
              var record = store.record(child.id), record.state.isRunning, let parent = self.parent(of: record) else { return }
        let holds = child.handoffHolds()
        guard child.queued.allSatisfy({ if case .held = holds[$0.id] { return true } else { return false } }) else { return }
        let items = child.queued
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        let texts = Set(items.map { trimmed($0.text) })
        record.followUps = record.followUps?.filter { !texts.contains(trimmed($0)) }
        record.returnedFollowUps = (record.returnedFollowUps ?? []) + items.map(\.text)
        // Saved first: a Home handoff follows its request by this record.
        save(record)
        for item in items {
            child.removeQueued(id: item.id)
            parent.queueFollowUp(item.text)
        }
        Log.write("child-tabs: \(items.count) held follow-up(s) of \"\(record.title)\" went back to its parent's queue")
        childChanged(child)
    }
}
