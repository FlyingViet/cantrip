import Foundation
import Combine

@MainActor
extension ChatSession {
    // MARK: - Waiter notices

    /// The notice being received (`receiveWaitNotice`): `enqueue` tags the item it makes with it.

    /// The end of a `cantrip schedule wait` waiter this tab started (`HomeUpcoming.wake`). An idle
    /// tab takes it as before. While a turn runs, these rules decide, using only the notice's tag
    /// (never its text, so the user's messages, handoffs, scheduled steps and child-tab results are
    /// never touched):
    /// 1. A queued notice from an earlier wait with the same title is replaced by this one, which
    ///    lists when each earlier wait ended and where its output is.
    /// 2. The notice joins the running turn when its backend takes messages now (at its next step,
    ///    or at a pause, which it wakes), marked as possibly handled already, instead of starting
    ///    its own turn later. A question waiting for the user, a turn still starting, a council or a
    ///    backend without live input leave it queued; a queued one joins the turn at its next pause.
    /// 3. A queued notice is dropped once a tool step of the turn names the waiter's wait ID or one
    ///    of its output or status files: the turn read its result.
    /// What's left runs after the turn, as before.
    func receiveWaitNotice(_ text: String, notice: WaitNotice) {
        incomingWaitNotice = notice
        defer { incomingWaitNotice = nil }
        submitRemote(text, mode: .queue)
    }

    /// What the turn reads before a waiter notice delivered into it (the transcript keeps the notice as written).
    static let waitNoticePreface = "(Cantrip: one of your waits ended while this turn was still running, so its notice "
        + "joins this turn instead of starting a new one after it. If you already handled its result, carry on "
        + "without redoing it; otherwise handle it when your current step allows.)"

    /// What a turn holding a staged update reads (`UpdateHold`).
    static func updateWaitingNote(build: String) -> String {
        "(Cantrip: update \(build) is staged and installs only once no tab is running; this turn is holding it. "
            + "Installing restarts Cantrip: this turn's watch-* agents, other background agents and background shells "
            + "stop (external jobs they watch keep running), and the turn resumes from its saved session. At your next "
            + "natural stop, let running subagents finish their work, hand any remaining wait to `\(TabInsight.command) "
            + "schedule wait` (it survives the restart and wakes this tab when its condition holds), stop the watchers "
            + "and monitor shells it replaces, and end the turn. Don't stop or restart external jobs for this, and "
            + "don't cut unfinished work short.)"
    }

    static let maximumFoldedWaitNotices = 12

    /// Rule 1: `item` with each queued notice from an earlier wait with the same title folded in.
    func replacingEarlierWaitNotices(with item: QueuedPrompt) -> QueuedPrompt {
        guard var notice = item.waitNotice else { return item }
        let earlier = queued.filter {
            $0.waitNotice?.title == notice.title && !pendingInjections.contains($0.id) && routingItemID != $0.id
        }
        guard !earlier.isEmpty else { return item }
        for old in earlier {
            guard let previous = old.waitNotice else { continue }
            let output = previous.files.first.map { " (output: \($0))" } ?? ""
            notice.earlier += previous.earlier + [previous.ended + output]
            removeQueued(old)
        }
        notice.earlier = Array(notice.earlier.suffix(Self.maximumFoldedWaitNotices))
        Log.write("queue: \(earlier.count) earlier notice\(earlier.count == 1 ? "" : "s") from waits titled "
                  + "“\(notice.title.prefix(60))” folded into the newest")
        let count = notice.earlier.count
        let text = item.text + "\n\n(This notice replaces \(count) earlier one\(count == 1 ? "" : "s") from waits with "
            + "the same title that ended while you worked: " + notice.earlier.joined(separator: "; ") + ".)"
        return QueuedPrompt(id: item.id, text: text, includesAmbientContext: item.includesAmbientContext,
                            waitNotice: notice, queuedAt: item.queuedAt)
    }

    /// Rule 2: a just-queued notice joins the running turn when it can take a message now.
    func deliverWaitNoticeIntoTurn(_ item: QueuedPrompt) {
        guard isStreaming, pendingInputs.isEmpty, !queuePaused, currentRunMode == .single, !councilRunning,
              preparationTask == nil, journalError == nil, !autoResumePending, !isCantripHome, !isCantripHomeBackground,
              activeBackend.supportsMidTurnInjection else { return }
        let atPause = isWaitingOnBackgroundWatchers && !pauseDeliveryAwaitingResume
        Log.write("queue: the end of wait \(item.waitNotice.map { String($0.waitID.uuidString.prefix(8)) } ?? "?") "
                  + "joins the running turn\(atPause ? " at its pause" : "")")
        injectQueued(item, atPause: atPause)
    }

    /// Rule 3: drops queued notices whose result this tool step reads.
    func dropWaitNoticesRead(by activity: ToolActivity) {
        let notices = queued.filter { $0.waitNotice != nil && !pendingInjections.contains($0.id) }
        guard !notices.isEmpty else {
            waitReadChecks.removeAll()
            return
        }
        let waits = Set(notices.compactMap { $0.waitNotice?.waitID })
        var steps: [String] = []
        func collect(_ activity: ToolActivity) {
            let input = activity.input?.utf8.count, command = activity.terminalCommand?.utf8.count
            if let checked = waitReadChecks[activity.id], checked.input == input, checked.command == command,
               checked.waits.isSuperset(of: waits) {
                // Already checked against every queued notice.
            } else {
                steps += [activity.input, activity.terminalCommand].compactMap { $0?.lowercased() }
                waitReadChecks[activity.id] = (input, command, waits)
            }
            activity.children.forEach(collect)
        }
        collect(activity)
        guard !steps.isEmpty else { return }
        for item in notices {
            guard let notice = item.waitNotice,
                  notice.readMarkers.contains(where: { marker in steps.contains { Self.contains($0, marker) } }) else { continue }
            removeQueued(item)
            Log.write("queue: dropped the notice for wait \(notice.waitID.uuidString.prefix(8)): the running turn read its result")
        }
    }

    /// Whether `text` holds `marker`, comparing UTF-8 bytes: a tool step's command can be long,
    /// and the generic `String.contains` walks it character by character for every offset.
    static func contains(_ text: String, _ marker: String) -> Bool {
        var text = text, marker = marker
        return text.withUTF8 { haystack in
            marker.withUTF8 { needle in
                !needle.isEmpty && haystack.count >= needle.count
                    && memmem(haystack.baseAddress, haystack.count, needle.baseAddress, needle.count) != nil
            }
        }
    }

    @discardableResult
    func removeQueued(id: UUID) -> QueuedPrompt? {
        guard let index = queued.firstIndex(where: { $0.id == id }) else { return nil }
        let item = queued[index]
        removeQueued(at: index)
        return item
    }

    // MARK: - Child tabs

    /// The request this tab is working on now.
    var currentTaskPrompt: String? { currentRunPrompt }

    /// Whether queued messages here can move into child tabs.
    var supportsChildTabs: Bool {
        !SessionManager.isCantripHomeReserved(self) && !isLocalPrivate && !isPrivate && !isMuseTab
            && !ChildTabStore.shared.isActiveChild(id)
    }

    /// A child tab's first turn: the queued request as written, with its brief hidden.
    func startChildTask(_ text: String, preamble: String) {
        send(text, preamble: preamble, includesAmbientContext: false, consumesStagedContext: false)
    }

    /// Runs this tab's tools under Cantrip's blocked list and the child-tab resource rules.
    func configureAsChildTab(label: String, policy: @escaping CopilotBackend.ChildPolicy) {
        let guarded: [CantripHomeGuardedBackend?] = [
            copilot as? CantripHomeGuardedBackend, copilotRemote, claudeCode, antigravity, codex, localModel
        ]
        for backend in guarded {
            backend?.guardrail = .attended
            backend?.guardrailLabel = label
        }
        (copilot as? CopilotBackend)?.childPolicy = policy
        claudeCode.childPolicy = policy
        codex.childPolicy = policy
        acp.childPolicy = policy
    }

    func clearChildTabPolicy() {
        let guarded: [CantripHomeGuardedBackend?] = [
            copilot as? CantripHomeGuardedBackend, copilotRemote, claudeCode, antigravity, codex, localModel
        ]
        for backend in guarded { backend?.guardrail = nil }
        (copilot as? CopilotBackend)?.childPolicy = nil
        claudeCode.childPolicy = nil
        codex.childPolicy = nil
        acp.childPolicy = nil
    }

    /// After a child tab's merge held the queue.
    func resumeQueueAfterChildMerge() {
        guard !isStreaming, !childMergeHold else { return }
        drainQueue()
    }

    /// Whether auto-fork may start this queued message in a child tab: it came through Auto
    /// delivery or a paired client's queue, or it's a Cantrip Home handoff that doesn't say it
    /// depends on other work. Commands and wait-completion notices never are.
    func isAutoForkCandidate(_ item: QueuedPrompt) -> Bool {
        guard item.waitNotice == nil else { return false }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.hasPrefix("!"), !text.hasPrefix("/") else { return false }
        return autoDeliveredItemIDs.contains(item.id) || CantripHomeHandoffBrief.isIndependentHandoff(text)
    }

    /// Work that runs after this tab's current request, in this tab (a queued message that depends
    /// on what a child tab is doing follows it there). No routing: it waits its turn.
    func queueFollowUp(_ text: String) {
        enqueue(text, includesAmbientContext: false)
        if !isStreaming { drainQueue() }
    }

    /// Plans again even though the queue didn't change (a child tab it may wait for stopped).
    func replanQueue() {
        plannedKey = ""
        scheduleQueuePlanning()
    }

    /// This queued message was sent with Auto delivery: auto-fork may start it in a child tab.
    func noteAutoDelivered(_ itemID: UUID) {
        guard queued.contains(where: { $0.id == itemID }) else { return }
        autoDeliveredItemIDs.insert(itemID)
        onQueuePlansChanged?(self)
    }

    /// Whether Auto routing is still deciding, or a delivery is in flight, for this queued message.
    func isDeliveringQueued(_ itemID: UUID) -> Bool {
        routingItemID == itemID || pendingInjections.contains(itemID)
    }

    /// Replaces a queued message's plan (auto-fork explains why it waits).
    func adjustQueuePlan(_ itemID: UUID, _ plan: QueuePlan) {
        guard queued.contains(where: { $0.id == itemID }) else { return }
        queuePlans[itemID] = plan
    }

    /// Plans as the planner would set them (tests).
    func applyQueuePlans(_ plans: [UUID: QueuePlan]) {
        let live = Set(queued.map(\.id))
        queuePlans = queuePlans.merging(plans) { $1 }.filter { live.contains($0.key) }
        onQueuePlansChanged?(self)
    }

    /// A child tab's request comes back to run here (Run in This Tab Instead): first in the
    /// queue, or now if this tab is idle. It isn't auto-forked again.
    func returnFromChildTab(_ text: String) {
        let item = QueuedPrompt(text: text, includesAmbientContext: false)
        queued.insert(item, at: 0)
        recordQueueEvent(.queueAdded, item: item)
        deliveryStatus = "Moved back from its child tab; it runs next in this tab."
        if !isStreaming { drainQueue() }
    }

    /// While a turn runs (or holds the queue on an active wait), suggest a plan for each queued
    /// message (one router call per change).
    func scheduleQueuePlanning() {
        let live = Set(queued.map(\.id))
        if queuePlans.keys.contains(where: { !live.contains($0) }) {
            queuePlans = queuePlans.filter { live.contains($0.key) }
        }
        let waits = queueHoldingActiveWaits
        guard isStreaming || !waits.isEmpty, supportsChildTabs, !queued.isEmpty, !councilMode else { return }
        if case .unavailable = routerProvider { return }
        let items = Array(queued.prefix(QueuePlanningPolicy.maxCandidates))
        let key = items.map(\.id.uuidString).joined(separator: ",")
        guard key != plannedKey else { return }
        plannedKey = key
        planningTask?.cancel()
        planningRound += 1
        let round = planningRound
        planningInFlight = true
        let waitSummary = waits.map(\.title).filter { !$0.isEmpty }.joined(separator: "; ")
        let baseTask = currentRunPrompt ?? ""
        let currentTask = waitSummary.isEmpty ? baseTask
            : (baseTask.isEmpty ? "Waiting on: \(waitSummary)" : "\(baseTask)\n(Active wait: \(waitSummary))")
        let recent = messages.filter { ($0.role == .user || $0.role == .assistant) && !$0.text.isEmpty }
            .suffix(4).map { MessageRoutingSnapshot.Turn(role: $0.role.rawValue, text: $0.text) }
        let workdir = self.workdir
        let activityRepo = ChildTabRepositories.recentRepository(in: self)
        let children = ChildTabStore.shared.running.filter { $0.parentID == id }
        let provider = routerProvider
        planningTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.queueGroupingDelay)
            guard !Task.isCancelled else { return }
            let context = await Task.detached(priority: .utility) { () -> (changed: [String], repos: [String]) in
                let repo = ChildTabGit.toplevel(workdir) ?? activityRepo
                return (repo.map { ChildTabGit.changedFiles($0) } ?? [], ChildTabRepositories.names())
            }.value
            let snapshot = QueuePlanningSnapshot(
                currentTask: currentTask, recentConversation: Array(recent), changedFiles: context.changed,
                repositories: context.repos,
                childTabs: children.enumerated().map { .init(number: $0.offset + 1, title: $0.element.title, touches: $0.element.touches) },
                messages: items.enumerated().map { .init(number: $0.offset + 1, text: $0.element.text) }
            )
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.planningRound == round else { return }
                    self.planningInFlight = false
                    self.scheduleDeliveryAtPause()
                }
            }
            do {
                let decision = try await MessageRouter.planQueue(snapshot, provider: provider)
                guard let self, !Task.isCancelled else { return }
                if self.planningRound == round { self.planningInFlight = false }
                let plans = QueuePlanningPolicy.plans(decision, items: items, repositories: context.repos,
                                                      children: children.map { .init(id: $0.id, title: $0.title) })
                let live = Set(self.queued.map(\.id))
                self.queuePlans = self.queuePlans.merging(plans) { $1 }.filter { live.contains($0.key) }
                self.onQueuePlansChanged?(self)
            } catch is CancellationError {
                return
            } catch {
                Log.write("queue-planning: \(error.localizedDescription)")
                guard let self, !Task.isCancelled else { return }
                self.plannedKey = ""
                if self.planningRound == round { self.planningInFlight = false }
                self.onQueuePlansChanged?(self)
            }
        }
    }

    func removeQueued(at index: Int) {
        guard queued.indices.contains(index) else { return }
        let item = queued.remove(at: index)
        if routingItemID == item.id {
            invalidateRouting()
            deliveryStatus = "Removed queued message."
        }
        recordQueueEvent(.queueRemoved, item: item)
        setSteeringNote(item.id, .removed)
    }

    /// Sends a queued message now instead of after the current work. A live Copilot turn takes it
    /// at once: a step it was blocked on (a command or sync agent) moves to the background, and
    /// background agents keep running. Returns why it could not be sent.
    @discardableResult
    func sendQueuedNow(id: UUID) -> String? {
        guard let item = queued.first(where: { $0.id == id }) else {
            return "This message is no longer queued. It may have started or been removed on another device."
        }
        guard !pendingInjections.contains(id) else { return nil }
        if routingItemID == id { invalidateRouting() }
        guard isStreaming else {
            if let journalError { return refuseSendNow(journalError) }
            // Starting a new run would supersede the interrupted one waiting to continue.
            guard !autoResumePending, !awaitsLaunchResume else {
                moveQueuedToFront(item)
                return refuseSendNow(
                    "Cantrip is continuing an interrupted task first. This message is next in the queue."
                )
            }
            // A child tab's branch is merging into this checkout; it goes first once that's done.
            guard !childMergeHold else {
                moveQueuedToFront(item)
                return refuseSendNow("\(TabPlacements.holdReason(id)) This message is next in the queue.")
            }
            invalidateGrouping()
            Log.write("queue: sending a queued message now")
            startQueued([item])
            return nil
        }
        guard pendingInputs.isEmpty else {
            return refuseSendNow("Answer the question above first, then send this message.")
        }
        let joinsTurn = activeBackend.canSteerTurns && currentRunMode == .single
            && !councilRunning && !item.text.hasPrefix("!") && !item.text.hasPrefix("/")
        guard joinsTurn else {
            // Commands, councils and backends without a live input channel can't join the turn.
            Log.write("queue: redirecting to a queued message sent now")
            submit(item.text, interrupt: true, inject: false,
                   includesAmbientContext: item.includesAmbientContext,
                   consumesStagedContext: false, queuedItem: item)
            removeQueued(item)
            deliveryStatus = "Stopped the current task to send your message now."
            return nil
        }
        // The turn is still starting, or has finished and is being saved.
        guard preparationTask == nil, activeBackend.supportsMidTurnInjection else {
            moveQueuedToFront(item)
            return refuseSendNow(
                "The current task is starting or saving. This message is next in the queue; try Send now again in a moment."
            )
        }
        Log.write("queue: sending a queued message into the current turn now")
        injectQueued(item, sendNow: true)
        return nil
    }

    func moveQueuedToFront(_ item: QueuedPrompt) {
        guard let index = queued.firstIndex(where: { $0.id == item.id }), index > 0 else { return }
        queued.remove(at: index)
        queued.insert(item, at: 0)
    }

    func refuseSendNow(_ reason: String) -> String {
        deliveryStatus = reason
        return reason
    }

    func removeQueued(_ item: QueuedPrompt) {
        guard let index = queued.firstIndex(where: { $0.id == item.id }) else { return }
        queued.remove(at: index)
        if routingItemID == item.id { invalidateRouting() }
        recordQueueEvent(.queueRemoved, item: item)
    }

    func clearQueue() {
        invalidateRouting()
        invalidateGrouping()
        guard !queued.isEmpty else { return }
        for item in queued { setSteeringNote(item.id, .removed) }
        queued.removeAll()
        let runID = ensureJournalRunID()
        appendRunEvent(RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .queueCleared
        ), durable: true)
    }

    func recordQueueEvent(
        _ kind: RunJournal.EventKind,
        item: QueuedPrompt
    ) {
        let runID = ensureJournalRunID()
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: kind
        )
        event.queueItem = RunJournal.QueueItem(
            id: item.id,
            text: item.text,
            includesAmbientContext: item.includesAmbientContext,
            waitNotice: item.waitNotice,
            replyTo: item.replyTo, queuedAt: item.queuedAt, typedByUser: item.typedByUser
        )
        appendRunEvent(event, durable: true)
    }

}
