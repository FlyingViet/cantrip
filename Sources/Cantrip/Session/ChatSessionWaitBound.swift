import Foundation

/// How long a tab's waits (`cantrip schedule wait`) may hold queued work. A tab that always has
/// one running never ends its turn and never reaches its queue, so work that doesn't depend on a
/// running wait has a limit: it starts in a child tab as soon as it can, and what is still queued
/// after `waitHoldLimit` goes into the tab itself, at the next step boundary of the running turn
/// or as its next turn. Work that depends on a wait still running stays held, however long.
/// Docs: sessions-and-council.md "Waits and the queue".
@MainActor
extension ChatSession {
    static let activeWaitQueueStatusPrefix = "Waiting for "
    static let activeWaitQueueStatusSuffix = " to finish before starting queued work."

    static func activeWaitQueueStatus(for waits: [RegisteredWait]) -> String {
        if waits.count == 1, let first = waits.first {
            let title = first.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                return "\(activeWaitQueueStatusPrefix)“\(title)”\(activeWaitQueueStatusSuffix)"
            }
            return "\(activeWaitQueueStatusPrefix)this tab's active wait\(activeWaitQueueStatusSuffix)"
        }
        return "\(activeWaitQueueStatusPrefix)\(waits.count) active waits\(activeWaitQueueStatusSuffix)"
    }

    static func isActiveWaitQueueStatus(_ status: String?) -> Bool {
        guard let status else { return false }
        return status.hasPrefix(activeWaitQueueStatusPrefix) && status.hasSuffix(activeWaitQueueStatusSuffix)
    }

    static let waitHoldLimit: TimeInterval = 30 * 60
    /// Between two deliveries, and before one the turn couldn't take is tried again.
    static let waitHoldSpacing: TimeInterval = 60

    enum WaitDependency: Equatable {
        case none
        /// Names a wait still running, or something that can't be checked.
        case open
        /// Every part names a wait that ended; the last one ended then.
        case ended(Date)
    }

    static func waitDependency(of text: String, running: [RegisteredWait], ended: [EndedWait]) -> WaitDependency {
        let needs = extractDependencies(from: [text])
        guard !needs.isEmpty else { return .none }
        func names(_ part: String, _ id: UUID, _ title: String) -> Bool {
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return part.range(of: "wait:" + id.uuidString.prefix(8), options: .caseInsensitive) != nil
                || (title.count >= 8 && part.range(of: title, options: .caseInsensitive) != nil)
        }
        var last = Date.distantPast
        for need in needs {
            if running.contains(where: { names(need, $0.id, $0.title) }) { return .open }
            for part in need.components(separatedBy: "; ") {
                guard let end = ended.filter({ names(part, $0.id, $0.title) }).map(\.endedAt).max() else { return .open }
                last = max(last, end)
            }
        }
        return .ended(last)
    }

    /// When this item stops being held by the tab's waits. Nil: it depends on something that hasn't
    /// ended, or it's the user's own message for "after this" (unless the planner found it independent).
    func waitHoldEnds(_ item: QueuedPrompt) -> Date? {
        guard holdsQueueForActiveWaits, let queuedAt = item.queuedAt, !runsDuringActiveWaits(item) else { return nil }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.hasPrefix("!"), !text.hasPrefix("/") else { return nil }
        let plan = queuePlans[item.id]
        if let after = plan?.after, queued.contains(where: { $0.id == after }) { return nil }
        if plan?.afterChild != nil || plan?.kind == .wait { return nil }
        switch Self.waitDependency(of: text, running: upcomingSource.registeredWaits, ended: upcomingSource.endedWaits) {
        case .open: return nil
        case .ended(let end): return max(queuedAt, end).addingTimeInterval(Self.waitHoldLimit)
        case .none:
            guard CantripHomeHandoffBrief.isIndependentHandoff(text) || plan?.kind == .fork else { return nil }
            return queuedAt.addingTimeInterval(Self.waitHoldLimit)
        }
    }

    func isPastWaitHold(_ item: QueuedPrompt) -> Bool {
        waitHoldEnds(item).map { $0 <= upcomingSource.now() } == true
    }

    /// The first queued item its tab's waits have held long enough, unless it's already on its way.
    func nextPastWaitHold() -> QueuedPrompt? {
        queued.first {
            isPastWaitHold($0) && !isDeliveringQueued($0.id) && Self.queuedItemClaimedElsewhere?($0.id) != true
        }
    }

    /// Runs with Upcoming's 15 s check.
    func takeWorkPastWaitHold() {
        guard holdsQueueForActiveWaits, !queued.isEmpty, !queuePaused, journalError == nil, !autoResumePending,
              !awaitsLaunchResume, !queueHeldByFailedRun, !hasRestoredInterruptedRun, !childMergeHold,
              let item = nextPastWaitHold() else { return }
        // Only a queue that waits kept from moving: with none since it was queued, it's an ordinary long turn.
        guard hasActiveWaits || upcomingSource.endedWaits.contains(where: { $0.tabID == id && $0.endedAt >= (item.queuedAt ?? .distantFuture) }) else { return }
        guard isStreaming else { return drainQueue() }
        let now = upcomingSource.now()
        guard pendingInputs.isEmpty, pendingInjections.isEmpty, currentRunMode == .single, !councilRunning,
              preparationTask == nil, activeBackend.supportsMidTurnInjection,
              waitHoldDeliveredAt.map({ now.timeIntervalSince($0) >= Self.waitHoldSpacing }) ?? true else { return }
        waitHoldDeliveredAt = now
        Log.write("queue: item \(item.id.uuidString.prefix(8)) was held by this tab's waits for "
                  + "\(Int(Self.waitHoldLimit / 60)) min; it joins the running turn at its next step")
        injectQueued(item, atPause: isWaitingOnBackgroundWatchers && !pauseDeliveryAwaitingResume)
    }

    /// What the agent reads before work its waits have held long enough.
    func waitHoldPreface(for item: QueuedPrompt) -> String? {
        guard isPastWaitHold(item) else { return nil }
        let waits = activeWaits.prefix(5).map { "“\($0.title)”" }.joined(separator: ", ")
        return "(Cantrip: this request was queued here for over \(Int(Self.waitHoldLimit / 60)) minutes behind this tab's waits and "
            + "doesn't depend on one still running, so it's delivered now. "
            + (isStreaming ? "Finish your current step first, then take it, and say so when you start it. " : "")
            + (waits.isEmpty ? "" : "Still running: \(waits). Leave them running, and do nothing that would disturb what they measure or hold: "
                + "if this request would, do the parts that don't and say what is left.") + ")"
    }
}
