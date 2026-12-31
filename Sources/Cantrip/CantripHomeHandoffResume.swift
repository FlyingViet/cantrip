import Foundation

/// One step in a handoff's run history: a run that failed, then its tab picking the work up again
/// (Continue on the failed run, the user's next message there, or Cantrip's own resume after a
/// relaunch). The handoff's status is always its latest run's; these are what came before it.
struct CantripHomeHandoffRunEvent: Codable, Equatable {
    /// Strings, not an enum: a build from before a new kind of event must still decode Home's chat.
    static let failed = "failed"
    static let resumed = "resumed"
    static let interrupted = "interrupted"

    var at: Date
    var event: String
    /// The failed run's error (plain text, untrusted tab output). Never leaves Home's own data.
    var note: String?
    /// The tab's message that resumed it; the handoff's span continues through it.
    var messageID: UUID?

    /// What clients and the handoff log get: when and what, never the tab's text.
    var snapshot: [String: Any] { ["at": at.timeIntervalSince1970, "event": event] }
    var withoutTabText: CantripHomeHandoffRunEvent { .init(at: at, event: event) }

    /// "Failed 1:05 PM · resumed 1:20 PM"; nil without history. An event from another day than
    /// `now` carries its date.
    static func line(_ events: [CantripHomeHandoffRunEvent]?, now: Date, calendar: Calendar = .current) -> String? {
        guard let events, !events.isEmpty else { return nil }
        let parts = events.map { event -> String in
            let time = calendar.isDate(event.at, inSameDayAs: now)
                ? event.at.formatted(date: .omitted, time: .shortened)
                : event.at.formatted(.dateTime.month(.abbreviated).day().hour().minute())
            return "\(event.event) \(time)"
        }
        let line = parts.joined(separator: " · ")
        return line.prefix(1).uppercased() + line.dropFirst()
    }
}

extension CantripHomeDelegation {
    /// How long a failed handoff's tab is watched for a resume (as long as a finished one is for
    /// later proofs: each watched tab re-reads Home's handoffs while it works).
    static let resumeWindow = CantripHomeDoneWhen.recheckWindow
    /// A handoff that keeps failing stops being picked up again after this many resumes.
    static let maximumResumes = 8

    /// Times its tab resumed it after a failed run.
    var resumes: Int { runHistory?.filter { $0.event == CantripHomeHandoffRunEvent.resumed }.count ?? 0 }

    /// The tab messages that resumed it (`CantripHomeDelegations.span` continues through them).
    var resumeMessageIDs: Set<UUID> { Set((runHistory ?? []).compactMap(\.messageID)) }

    /// A handoff whose tab may still pick it up again, after a failure or a cut turn that was
    /// graded: Home keeps watching the tab.
    func awaitsResume(now: Date) -> Bool {
        (status == .failed || isUnproven) && isWatchedForResume(now: now)
    }

    /// Finished, but its check didn't find Done when met: it may have been graded on a cut turn.
    var isUnproven: Bool { status == .completed && (doneWhenState == .notMet || doneWhenState == .unchecked) }

    private func isWatchedForResume(now: Date) -> Bool {
        guard isAgent != true, tabMessageID != nil, resumes < Self.maximumResumes, let finishedAt else { return false }
        return now.timeIntervalSince(finishedAt) <= Self.resumeWindow
    }

    /// Every hook waits for success, so none ran when the handoff failed.
    var hooksAwaitSuccess: Bool { (onComplete ?? []).allSatisfy { $0.onlyOnSuccess ?? true } }
}

extension CantripHomeDelegations {
    /// A failed handoff whose tab took the work up again after the failure, as running: the failure
    /// and the resume go into its history and its status follows the new run from here (`evaluate`
    /// reads it like a first run, Done when check included). Nil while nothing resumed it.
    ///
    /// What counts: a message that continues the handoff's span (Continue or Try Again on the failed
    /// run, Cantrip's resume after a relaunch, a wait's wake), or the user's own next message in the
    /// tab right after the failed run. Messages from before the failure was recorded never count, so
    /// a message that was already queued behind the run starts its own work.
    static func resumedAfterFailure(_ handoff: CantripHomeDelegation, in messages: [ChatMessage], now: Date,
                                    waitsForAnswer: Bool = true) -> CantripHomeDelegation? {
        guard handoff.status == .failed, handoff.awaitsResume(now: now), let failedAt = handoff.finishedAt,
              let newest = messages.last?.createdAt, newest > failedAt,
              let span = span(of: handoff, in: messages, waitsForAnswer: waitsForAnswer) else { return nil }
        func isLater(_ message: ChatMessage) -> Bool {
            message.role == .user && (message.createdAt ?? .distantPast) > failedAt
        }
        var resume = messages[span.start..<span.end].first(where: isLater)
        if resume == nil, span.end < messages.endIndex, isLater(messages[span.end]), isOwnFollowUp(messages[span.end]) {
            resume = messages[span.end]
        }
        guard let resume else { return nil }
        var next = handoff
        next.runHistory = (handoff.runHistory ?? []) + [
            .init(at: failedAt, event: CantripHomeHandoffRunEvent.failed, note: handoff.error),
            .init(at: resume.createdAt ?? now, event: CantripHomeHandoffRunEvent.resumed, messageID: resume.id),
        ]
        next.status = .running
        next.finishedAt = nil
        next.error = nil
        next.outcome = nil
        next.needsInput = nil
        next.question = nil
        next.latestStatus = "Resumed after a failure…"
        // Hooks that wait for success were skipped at the failure; the resumed run's outcome decides them.
        if handoff.hooksAwaitSuccess { next.onCompleteFiredAt = nil }
        return next
    }

    /// How close to its grade a cut or a wait's end must be to have been what the grade missed.
    static let cutGradeWindow: TimeInterval = 60

    /// A handoff graded as finished although its turn had only been cut, as running again: Cantrip
    /// quit mid-turn and resumed it, or the wait its turn ended on had exited and was about to wake
    /// it. Nil for one that really ended: its last run's end is what was graded, and nothing of its
    /// own span came after. Each cut reopens it once (the message that went on is in its history).
    static func reopenedAfterCut(_ handoff: CantripHomeDelegation, in messages: [ChatMessage], endedWaits: [EndedWait] = [],
                                 now: Date, waitsForAnswer: Bool = true) -> CantripHomeDelegation? {
        guard handoff.isUnproven, handoff.awaitsResume(now: now), let gradedAt = handoff.finishedAt,
              let newest = messages.last?.createdAt, newest > gradedAt,
              let span = span(of: handoff, in: messages, waitsForAnswer: waitsForAnswer),
              // The work went on after the grade, within this handoff.
              messages[span.start..<span.end].contains(where: { !$0.isCard && ($0.createdAt ?? .distantPast) > gradedAt })
        else { return nil }
        let used = handoff.resumeMessageIDs
        let runs = Set(messages[span.start..<span.end].compactMap(\.runID))
        func goesOn(_ index: Int) -> Bool {
            let message = messages[index]
            guard message.role == .user, !used.contains(message.id), let at = message.createdAt else { return false }
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text == ChatSession.resumePrompt {
                return at >= gradedAt.addingTimeInterval(-cutGradeWindow)
                    // The resumed turn was still going when its handoff was graded.
                    && !messages[span.start..<span.end].contains {
                        $0.role == .assistant && $0.runID == message.runID && ($0.completedAt ?? .distantFuture) <= gradedAt
                    }
                    && messages[span.start..<index].last(where: { !$0.isCard })?.role == .error
            }
            guard text.hasPrefix(HomeUpcoming.waitWakePrefix), at > gradedAt,
                  at <= gradedAt.addingTimeInterval(cutGradeWindow) else { return false }
            return HomeUpcoming.wake(text, inTab: handoff.tabID, isFrom: runs, endedWaits: endedWaits)
        }
        guard let index = (span.start + 1..<span.end).first(where: goesOn) else { return nil }
        var next = handoff
        next.runHistory = (handoff.runHistory ?? []) + [
            .init(at: gradedAt, event: CantripHomeHandoffRunEvent.interrupted),
            .init(at: messages[index].createdAt ?? now, event: CantripHomeHandoffRunEvent.resumed, messageID: messages[index].id),
        ]
        next.status = .running
        next.finishedAt = nil
        next.outcome = nil
        next.needsInput = nil
        next.question = nil
        next.doneWhenState = nil
        next.doneWhenNote = nil
        next.doneWhenWaiting = nil
        next.doneWhenRechecks = nil
        next.doneWhenCheckedThrough = nil
        next.latestStatus = "Resumed after an interruption…"
        return next
    }

    /// A message the user typed in the tab (not a command, another handoff, a scheduled task or
    /// one of Cantrip's own notices).
    static func isOwnFollowUp(_ message: ChatMessage) -> Bool {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.role == .user && message.automatedNotice == nil && !text.isEmpty
            && !text.hasPrefix("!") && !text.hasPrefix("/") && !text.hasPrefix("(")
            && !text.hasPrefix(ChatSession.cantripHomeScheduledTaskPrefix)
    }
}

extension CantripHomeBackgroundRun {
    /// A run that was itself handed to a tab ended as failed with its handoff. Once the tab resumes
    /// that handoff the run is running again (and holds what it held), and it ends with the new run.
    mutating func followResumedHandoff() {
        guard route == .tab, status == "failed", let handoff = handoffs?.last, handoff.resumes > 0 else { return }
        if handoff.isActive {
            status = "running"
            finishedAt = nil
            summary = ""
        } else if handoff.status == .completed {
            status = "succeeded"
            finishedAt = handoff.finishedAt ?? finishedAt
            summary = handoff.result ?? ""
        }
    }
}
