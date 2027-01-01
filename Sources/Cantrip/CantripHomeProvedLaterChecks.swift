import Foundation

/// Runs the checks of handoffs' later proofs (`CantripHomeProvedLater`): schedules each one when its
/// handoff finishes, grades it when its Upcoming step is due, and grades it again when the tab says
/// something new while it still waits. A check reads replies and asks the checker; it never sends a
/// message to a tab.
extension CantripHomeDelegations {
    /// How much of each later reply a check reads (its end, where the outcome is), and how many.
    static let provedLaterReplyTail = 900
    static let provedLaterReplyCount = 6

    // MARK: Scheduling

    /// After each refresh: finished handoffs get their items' checks scheduled (once each), and an
    /// item still waiting after its scheduled check keeps its tabs watched and is graded again once
    /// they are idle with a reply the last check didn't read.
    func refreshProvedLater(_ handoffs: [CantripHomeDelegation], activeTabs: inout Set<UUID>, now: Date) {
        guard let manager = attachedManager else { return }
        for handoff in handoffs where handoff.isAgent != true && handoff.status == .completed
            && handoff.doneWhenState != .checking {
            guard let items = handoff.provedLater, !items.isEmpty else { continue }
            if items.contains(where: { $0.state == .waiting && $0.stepID == nil }) { schedule(handoff, now: now) }
            for item in items where CantripHomeProvedLater.awaitsFollowUp(item, now: now) {
                let sources = Self.provedLaterTabs(handoff, manager: manager)
                activeTabs.formUnion(sources.map(\.id))
                guard !sources.isEmpty, sources.allSatisfy({ !$0.isStreaming && $0.pendingInputs.isEmpty }) else { continue }
                checkProvedLater(handoffID: handoff.id, itemID: item.id, scheduled: false, now: now)
            }
        }
    }

    /// One Upcoming step per item that has none: at `checkAfter`, else a day after the handoff
    /// finished. Without Upcoming (not started yet) the next refresh tries again.
    private func schedule(_ handoff: CantripHomeDelegation, now: Date) {
        guard let manager = attachedManager, let upcoming = manager.upcoming, var items = handoff.provedLater else { return }
        let finished = handoff.finishedAt ?? now
        var changed = false
        for index in items.indices where items[index].state == .waiting && items[index].stepID == nil {
            let item = items[index]
            let at = CantripHomeProvedLater.checkDate(item, finishedAt: finished, now: now)
            let label = CantripHomeProvedLater.oneLine(handoff.summary, 60)
            var step = ScheduledStep(
                title: CantripHomeProvedLater.oneLine("Checks a later proof of “\(label)”: \(item.text)", 200),
                message: """
                Cantrip scheduled this for a Home handoff's later proof and checks it itself. If you are \
                reading it as a message, an older build is running: check it by hand.
                Handoff: \(label) (ID \(handoff.id.uuidString)), handed to \(Self.handoffTabLabel(handoff)) \
                (tab ID \((handoff.parentTabID ?? handoff.tabID).uuidString)).
                Later proof (waits on \(item.kind.phrase)): \(item.text)
                Read that tab's latest replies (`\(TabInsight.command) tab read`) and tell the user whether \
                this proof is shown. Don't send the tab back over it.
                """,
                tabID: manager.homeSession.id, runAt: at)
            step.createdAt = now
            step.handoffCheck = .init(handoffID: handoff.id, itemID: item.id)
            do {
                items[index].stepID = try upcoming.addStep(step).id
                items[index].checkAt = at
                changed = true
                Log.write("home: handoff \(handoff.id) later proof \(HomeUpcoming.short(item.id)) (\(item.kind.rawValue)) "
                          + "gets its check at \(HomeUpcoming.clock(at))")
            } catch {
                Log.write("home: couldn't schedule the check of handoff \(handoff.id)'s later proof: \(error.localizedDescription)")
            }
        }
        guard changed else { return }
        changeProvedLater(handoff.id, now: now) { $0.provedLater = items }
    }

    // MARK: Checking

    /// Grades one item from what was said since its handoff finished. `scheduled`: its Upcoming
    /// step is due, so the check runs (or records why it couldn't) whatever the tabs are doing; a
    /// follow-up runs only with a reply the last check didn't read.
    func checkProvedLater(handoffID: UUID, itemID: UUID, scheduled: Bool, now: Date = Date()) {
        guard let manager = attachedManager, !provedLaterChecksRunning.contains(itemID) else { return }
        let handoffs = allHandoffs
        guard let handoff = handoffs.first(where: { $0.id == handoffID }),
              let item = handoff.provedLater?.first(where: { $0.id == itemID }) else {
            if scheduled { provedLaterNotFollowed(handoffID: handoffID, itemID: itemID) }
            return
        }
        guard item.state == .waiting, handoff.status == .completed else { return }
        let fromHome = manager.homeSession.messages.contains { $0.delegations.contains { $0.id == handoffID } }
        let sources = Self.provedLaterTabs(handoff, manager: manager)
        let busy = sources.contains { $0.isStreaming || !$0.pendingInputs.isEmpty }
        let said = Self.provedLaterReplies(handoff, others: handoffs, manager: manager, waitsForAnswer: fromHome,
                                           childStore: manager.childTabs?.store ?? .shared)
        if !scheduled {
            guard !busy, let lastID = said.lastID, lastID != item.checkedThrough else { return }
        }
        // Nothing to read yet, or a tab is mid-turn: the item keeps waiting and the next reply grades it.
        guard !busy, let lastID = said.lastID,
              var input = CantripHomeDoneWhen.input(doneWhen: item.text, goal: CantripHomeDoneWhen.goal(in: handoff.prompt),
                                                    replies: said.replies) else {
            let why = busy ? "Its tab was busy at the scheduled check; Cantrip checks again when it finishes."
                : "No reply since the handoff finished shows this yet."
            applyProvedLater(handoffID: handoffID, itemID: itemID, through: nil, decision: .init(state: .waiting, note: why),
                             counted: false, now: now)
            return
        }
        input.ownerMessages = manager.sessions.first { $0.id == handoff.tabID }.flatMap {
            Self.ownerMessages(handoff, laterThanOthers: handoffs, in: $0.messages, waitsForAnswer: fromHome)
        }
        provedLaterChecksRunning.insert(itemID)
        let provider = manager.homeSession.routerProvider
        let escalationProvider = manager.homeSession.standardRouterProvider
        Log.write("home: checking handoff \(handoffID)'s later proof \(HomeUpcoming.short(itemID)) "
                  + (scheduled ? "(scheduled)" : "(after a new reply)"))
        Task { @MainActor [weak self] in
            let verdict: Result<CantripHomeDoneWhen.Verdict, Error>
            do { verdict = .success(try await CantripHomeDoneWhen.checkWithEscalation(input, provider: provider, escalationProvider: escalationProvider)) }
            catch { verdict = .failure(error) }
            guard let self else { return }
            self.provedLaterChecksRunning.remove(itemID)
            self.applyProvedLater(handoffID: handoffID, itemID: itemID, through: lastID,
                                  decision: CantripHomeProvedLater.decision(for: verdict), counted: true)
        }
    }

    /// The user cancelled an item's step in Upcoming: it keeps waiting, without a promised time.
    func provedLaterCheckCancelled(handoffID: UUID, itemID: UUID, now: Date = Date()) {
        changeProvedLater(handoffID, now: now) { handoff in
            guard let index = handoff.provedLater?.firstIndex(where: { $0.id == itemID && $0.state == .waiting }) else { return }
            handoff.provedLater?[index].checkAt = nil
            handoff.provedLater?[index].checkedAt = now
            handoff.provedLater?[index].note = "Its scheduled check was cancelled."
        }
        Log.write("home: handoff \(handoffID) later proof \(HomeUpcoming.short(itemID)) keeps waiting: its check was cancelled")
    }

    private func applyProvedLater(handoffID: UUID, itemID: UUID, through: UUID?, decision: CantripHomeProvedLater.Decision,
                                  counted: Bool, now: Date = Date()) {
        var result: CantripHomeDelegation?
        changeProvedLater(handoffID, now: now) { handoff in
            guard var items = handoff.provedLater, let index = items.firstIndex(where: { $0.id == itemID }),
                  items[index].state == .waiting else { return }
            items[index].state = decision.state
            items[index].note = decision.note
            items[index].checkedAt = now
            if counted { items[index].checks = (items[index].checks ?? 0) + 1 }
            if let through { items[index].checkedThrough = through }
            handoff.provedLater = items
            result = handoff
        }
        guard let result else { return }
        Log.write("home: handoff \(handoffID) later proof \(HomeUpcoming.short(itemID)) \(decision.state.rawValue)"
                  + (counted ? "" : " (not graded)"))
        recordFinalHandoff(result, now: now)
        refresh(now: now)
    }

    /// Changes a handoff where it's kept and brings its card in Home's chat up to date.
    private func changeProvedLater(_ id: UUID, now: Date, _ change: (inout CantripHomeDelegation) -> Void) {
        update(id, change)
        guard let manager = attachedManager else { return }
        for host in [manager.homeSession, manager.familiarSession] {
            guard let next = host.messages.lazy.flatMap(\.delegations).first(where: { $0.id == id }) else { continue }
            if Self.noteResult(next, in: host, now: now) { host.persistTranscript() }
            return
        }
    }

    /// The handoff left Home's chat or its Background entry before its check was due: the log says
    /// so, instead of a proof that reads as still being checked.
    private func provedLaterNotFollowed(handoffID: UUID, itemID: UUID) {
        Log.write("home: handoff \(handoffID) isn't followed any more; its later proof \(HomeUpcoming.short(itemID)) wasn't checked")
        HandoffLog.shared.update(handoffID) { record in
            guard let index = record.provedLater?.firstIndex(where: { $0.id == itemID && $0.state == .waiting }) else { return }
            record.provedLater?[index].note = "Not checked: Home no longer followed this handoff when its check was due."
        }
    }

    // MARK: What was said since

    /// The open tabs a later proof can show up in: the handoff's own, and for one that ran in a
    /// child tab its parent, where the merge and the install get reported.
    static func provedLaterTabs(_ handoff: CantripHomeDelegation, manager: SessionManager) -> [ChatSession] {
        [handoff.tabID, handoff.parentTabID].compactMap { id in id.flatMap { id in manager.sessions.first { $0.id == id } } }
    }

    /// The replies a later check reads, oldest first: the handoff's own last reply (an archived
    /// child tab's, from its record), then the end of each of the latest replies since it finished
    /// in its own tab and, for a child-tab handoff, in the parent tab (leaving out other handoffs'
    /// runs). `lastID` is the newest of those later replies; nil when there are none.
    static func provedLaterReplies(_ handoff: CantripHomeDelegation, others: [CantripHomeDelegation], manager: SessionManager,
                                   waitsForAnswer: Bool, childStore: ChildTabStore) -> (replies: [String], lastID: UUID?) {
        var own: [String] = []
        var later: [(at: Date, id: UUID, text: String)] = []
        func add(_ messages: [ChatMessage]) {
            for message in messages where !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                later.append((message.createdAt ?? .distantPast, message.id, message.text))
            }
        }
        if let tab = manager.sessions.first(where: { $0.id == handoff.tabID }) {
            own = handoffReplies(handoff, in: tab.messages, waitsForAnswer: waitsForAnswer)
            if handoff.tabMessageID != nil, let span = span(of: handoff, in: tab.messages, waitsForAnswer: waitsForAnswer) {
                var indices = laterIndices(after: span.end, in: tab.messages, of: handoff, others: others,
                                           waitsForAnswer: waitsForAnswer)
                // A wait's wake continues the handoff's own run: what it added after the handoff
                // finished is later too (that is where proofs after an install arrive).
                if let finished = handoff.finishedAt {
                    indices.formUnion(IndexSet((span.start..<span.end).filter {
                        (tab.messages[$0].createdAt ?? .distantPast) > finished
                    }))
                }
                add(scopedReplies(in: tab.messages, indices: indices))
            }
        } else if let child = childStore.record(handoff.tabID) {
            own = archivedReplies(handoff, child: child)
        }
        if let parentID = handoff.parentTabID, let parent = manager.sessions.first(where: { $0.id == parentID }) {
            // The parent never ran this handoff: what it said since the handoff finished counts.
            let finished = handoff.finishedAt ?? handoff.createdAt
            let from = parent.messages.firstIndex { ($0.createdAt ?? .distantPast) > finished } ?? parent.messages.endIndex
            let indices = laterIndices(after: from, in: parent.messages, of: handoff, others: others, tabID: parentID,
                                       waitsForAnswer: waitsForAnswer)
            add(indices.map { parent.messages[$0] }.filter { $0.role == .assistant })
        }
        later.sort { $0.at < $1.at }
        guard let last = later.last else { return ([], nil) }
        let tails = later.suffix(provedLaterReplyCount).map { entry -> String in
            let text = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count > provedLaterReplyTail ? "[…] " + text.suffix(provedLaterReplyTail) : text
        }
        // Two messages, so the checker's three-reply window holds the handoff's own reply too.
        let half = (tails.count + 1) / 2
        let grouped = [Array(tails.prefix(half)), Array(tails.dropFirst(half))].filter { !$0.isEmpty }
            .map { $0.joined(separator: "\n\n---\n\n") }
        let said = Set(later.map(\.text))
        let first = own.last { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !said.contains($0) }
        return ((first.map { [$0] } ?? []) + grouped, last.id)
    }

    /// Message indices from `start` on, without the runs of other handoffs in that tab.
    nonisolated static func laterIndices(after start: Int, in messages: [ChatMessage], of handoff: CantripHomeDelegation,
                                     others: [CantripHomeDelegation], tabID: UUID? = nil, waitsForAnswer: Bool) -> IndexSet {
        guard start < messages.endIndex else { return IndexSet() }
        var included = IndexSet(integersIn: start..<messages.endIndex)
        for other in others where other.id != handoff.id && other.tabID == (tabID ?? handoff.tabID) {
            for range in spans(of: other, in: messages, waitsForAnswer: waitsForAnswer) where range.end > start {
                included.remove(integersIn: max(range.start, start)..<range.end)
            }
        }
        return included
    }
}
