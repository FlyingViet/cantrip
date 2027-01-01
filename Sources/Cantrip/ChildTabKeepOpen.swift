import Foundation

/// What keeps a child tab open after a turn, though it isn't running: a wait it started that is
/// still going, or, when it has nothing to merge, a handoff that isn't met yet. A child whose work is in another repository has nothing to merge in its own
/// checkout, so without this its first turn that ends on a wait closes it as "Done · no code
/// changes", and the wait wakes a tab that doesn't know the work.
/// Docs: sessions-and-council.md "Child tabs".
extension ChildTabCoordinator {
    /// What the child's card says while one of its waits is open, or nil without one. The child
    /// counts as working until then: nothing is merged, and the wait's end starts its next turn.
    func openWaitNote(_ child: ChatSession) -> String? {
        guard child.upcomingSource.hasOpenWait(tab: child.id) else { return nil }
        return child.activeWaitSummary ?? "Waiting on a background wait"
    }

    /// A parked child whose waits are gone without waking it (cancelled) finishes like any other.
    /// Runs with Upcoming's 15 s check.
    func recheckParkedChildren() {
        for record in store.records.values where record.isParkedOnWait {
            guard let child = manager?.sessions.first(where: { $0.id == record.id }) else { continue }
            childChanged(child)
        }
    }

    /// Why `record` stays open if it turns out to have nothing to merge: a Home handoff in it that
    /// still runs, is being checked or isn't met. Nil once its tab was closed by hand.
    func keepOpenReason(_ record: ChildTab) -> String? {
        guard let manager, manager.sessions.contains(where: { $0.id == record.id }) else { return nil }
        let delegations = CantripHomeDelegations.shared
        // Before Home's handoffs are read at launch, what was decided last still holds.
        guard delegations.attachedManager === manager else { return record.keepOpen }
        let now = Date()
        let open = delegations.allHandoffs.filter { $0.tabID == record.id && $0.keepsChildOpen(now: now) }
        guard let handoff = open.first(where: \.isActive) ?? open.last else { return nil }
        if handoff.isActive, handoff.needsInput == true { return "Nothing to merge; open until you answer it" }
        return handoff.isActive ? "Nothing to merge; open until its handoff is done"
            : ChildTab.keptOpenUnconfirmed
    }

    /// Kept open, and for the same reason as before: there's nothing to try again.
    func isStillKeptOpen(_ record: ChildTab) -> Bool {
        guard record.state == .finished, let reason = record.keepOpen, record.note == reason else { return false }
        return keepOpenReason(record) == reason
    }

    /// Why a finished repo child pauses landing before merging: its open child tab has an active
    /// Home handoff whose Done-when check hasn't run/settled yet (so missing in-turn proof can send
    /// back to the child before Cantrip merges and closes it). Never blocks closed/settled children
    /// or siblings.
    func preMergeDoneWhenPauseReason(_ record: ChildTab) -> String? {
        guard record.state == .finished, record.repoRoot != nil, record.keepOpen == nil, let manager,
              let childSession = manager.sessions.first(where: { $0.id == record.id }) else { return nil }
        let delegations = CantripHomeDelegations.shared
        guard delegations.attachedManager === manager else { return nil }
        let active = delegations.allHandoffs.first { handoff in
            handoff.isAgent != true && handoff.isActive && handoff.tabID == record.id
                && CantripHomeDoneWhen.criteria(in: handoff.prompt) != nil
        }
        guard let handoff = active else { return nil }
        if handoff.doneWhenState == .checking || handoff.doneWhenSendBackQueueItemID != nil {
            return "Checking Done when before landing"
        }
        guard !childSession.isStreaming, childSession.queued.isEmpty else { return nil }
        if CantripHomeLanding.shouldCheckBeforeLanding(handoff, child: record, target: childSession) {
            return "Checking Done when before landing"
        }
        return nil
    }

    /// Home's handoffs changed: a child that was open only for one that is met now closes, and a
    /// child paused for pre-merge Done-when grading resumes landing once its check passes or settles.
    func handoffsChanged() {
        for record in store.records.values where record.state == .finished && record.keepOpen != nil && !isStillKeptOpen(record) {
            let id = record.id
            DispatchQueue.main.async { [weak self] in self?.queueMerge(id) }
        }
        for id in Array(preMergeDoneWhenPaused) {
            guard let record = store.record(id), record.state == .finished else {
                preMergeDoneWhenPaused.remove(id)
                continue
            }
            if let session = manager?.sessions.first(where: { $0.id == id }),
               session.isStreaming || !session.queued.isEmpty {
                preMergeDoneWhenPaused.remove(id)
                continue
            }
            if preMergeDoneWhenPauseReason(record) == nil {
                preMergeDoneWhenPaused.remove(id)
                DispatchQueue.main.async { [weak self] in self?.queueMerge(id) }
            }
        }
    }

    /// A settled child leaves the tab list; its card still replays its full conversation.
    func archive(_ record: ChildTab) {
        if record.state.isSettled { GatesApprovalCards.shared.childSettled(record.id) }
        resources.release(record.id)
        childSubscriptions[record.id] = nil
        guard let manager, let child = manager.sessions.first(where: { $0.id == record.id }) else { return }
        child.workdir = parent(of: record)?.workdir ?? AppSettings.shared.claudeWorkdir
        child.clearChildTabPolicy()
        child.persistTranscript()
        manager.close(record.id)
    }
}

extension CantripHomeDelegation {
    /// Whether a child tab working on this handoff stays open for it: until it ended, and after a
    /// Done when check that didn't find it met for as long as later turns can still be checked.
    func keepsChildOpen(now: Date) -> Bool {
        guard isAgent != true else { return false }
        if isActive { return true }
        guard status == .completed, doneWhenState == .notMet || doneWhenState == .unchecked,
              CantripHomeDoneWhen.criteria(in: prompt) != nil, let finishedAt else { return false }
        return now.timeIntervalSince(finishedAt) <= CantripHomeDoneWhen.recheckWindow
    }
}

extension ChildTabMerge {
    /// A finished child with nothing to merge: done for good, or open with the reason.
    static func nothingToMerge(_ record: ChildTab) -> ChildTab {
        var record = record
        record.state = record.keepOpen == nil ? .noChanges : .finished
        record.note = record.keepOpen
        record.heldSignature = nil
        return record
    }
}

extension ChildTab {
    /// Its turn ended while a wait it started was still open (`note` names the wait).
    var isParkedOnWait: Bool { state == .working && note != nil }

    /// `keepOpen` stands only for a child that is open for it: one that merged, or waits for
    /// something else, has another outcome.
    mutating func dropStaleKeepOpen() {
        if state != .finished || note != keepOpen { keepOpen = nil }
    }
}
