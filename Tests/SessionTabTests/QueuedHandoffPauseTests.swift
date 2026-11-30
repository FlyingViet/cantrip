import Foundation

/// A tab's backend whose turn pauses on background watchers and can take messages then.
private final class PauseFixtureBackend: Backend {
    var prompts: [String] = []
    var injected: [String] = []
    var acceptsMessages = true
    var sink: ((BackendEvent) -> Void)?

    var supportsMidTurnInjection: Bool { sink != nil }
    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func injectMidTurn(_ text: String) -> Bool {
        guard acceptsMessages, sink != nil else { return false }
        injected.append(text)
        return true
    }
    func cancel() {}
    func reset() {}

    /// The turn's own work ends; only a watch-* agent remains.
    func pause() { sink?(.status(BackgroundWaitStatus.waiting(watchers: 1, parallel: 0))) }
    /// The watcher (or a delivered message) wakes the turn.
    func resume(_ text: String) {
        sink?(.status(BackgroundWaitStatus.resuming(parallel: false)))
        sink?(.textDelta(text))
    }
    func finish(_ text: String) {
        let sink = self.sink
        self.sink = nil
        sink?(.textDelta(text))
        sink?(.done)
    }
}

extension SessionTabTests {
    /// A handoff queued to a tab whose turn keeps pausing on background watchers joins the turn at
    /// its next pause, marked as a new request, instead of waiting for the turn to end: one per
    /// pause, in queue order, exactly once. Handoffs that depend on other work, the user's own
    /// queued messages, and ones a child tab is being set up for (or auto-fork will start in one)
    /// wait as before; one the turn refuses goes back in its place for the next pause.
    @MainActor
    static func testQueuedHandoffAtPause() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen)
        let savedRouter = (settings.copilotPath, ChatSession.queueGroupingDelay)
        // The router CLI (queue planning and grouping) fails at once: no real CLI runs.
        let router = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-pause-router-\(UUID().uuidString)")
        try "#!/bin/sh\nexit 9\n".write(to: router, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
        settings.copilotPath = router.path
        ChatSession.queueGroupingDelay = 50_000_000
        defer {
            (settings.copilotPath, ChatSession.queueGroupingDelay) = savedRouter
            try? FileManager.default.removeItem(at: router)
        }
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.attachScreen = false
        settings.childTabsAutoFork = false
        let savedClaim = ChatSession.queuedItemClaimedElsewhere
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen) = saved
        }
        let homeChat = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: CantripHomeBackendFixture(),
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        homeChat.messages = []
        let manager = SessionManager(
            homeSession: homeChat,
            homeBackgroundSession: ChatSession(
                id: ChatSession.cantripHomeBackgroundID, copilotBackend: CantripHomeBackendFixture(),
                makeJournal: { _ in try RunJournal(sessionID: UUID()) }
            )
        )
        defer { ChatSession.queuedItemClaimedElsewhere = savedClaim }
        let backend = PauseFixtureBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "Game port")
        manager.sessions = [tab]
        manager.select(tab.id)
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        defer {
            homeChat.cancel()
            for session in manager.sessions { session.cancel() }
        }
        func handOff(_ goal: String, dependsOn: String? = nil) throws -> CantripHomeDelegation {
            let prompt = "(Handed off by Cantrip Home.)\n\nGoal: \(goal)"
                + (dependsOn.map { "\n\n" + CantripHomeHandoffBrief.dependsOnLabel + $0 } ?? "")
            let handoff = try delegations.dispatch(.init(tabID: tab.id, summary: goal, prompt: prompt))
            var reply = ChatMessage(role: .assistant, text: "The Game port tab is taking it.")
            reply.delegations = [handoff]
            homeChat.messages.append(ChatMessage(role: .user, text: goal))
            homeChat.messages.append(reply)
            precondition(handoff.status == .queued, "\(handoff.status)")
            return handoff
        }
        func current(_ handoff: CantripHomeDelegation) throws -> CantripHomeDelegation {
            delegations.refresh()
            return try requirePause(homeChat.messages.flatMap(\.delegations).first { $0.id == handoff.id })
        }
        func queuedTexts() -> [String] { tab.queued.map(\.text) }
        func idle() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

        tab.submitRemote("Run the trace and fix each stop", mode: .queue)
        try await waitForJournalTest { backend.prompts.count == 1 }
        precondition(tab.isStreaming)

        // Queued while the turn works: an independent handoff, one that depends on other work,
        // the user's own message, then a second independent handoff.
        let first = try handOff("Run the emulator's first full Studio run at the next stop")
        let dependent = try handOff("Ship the build", dependsOn: "the emulator run")
        tab.submitRemote("Check the trace log when you're done", mode: .queue)
        let second = try handOff("Write the run's report")
        precondition(queuedTexts().count == 4)
        try await idle()
        precondition(backend.injected.isEmpty, "nothing joins the turn while it works")

        // 1. The turn pauses on a watcher: the first handoff joins it, marked as a new request.
        backend.pause()
        try await waitForJournalTest { backend.injected.count == 1 }
        precondition(backend.injected[0] == ChatSession.pauseDeliveryPreface + "\n\n" + first.prompt, backend.injected[0])
        precondition(queuedTexts() == [dependent.prompt, "Check the trace log when you're done", second.prompt],
                     "claimed from the queue; the others keep their places: \(queuedTexts())")
        precondition(tab.messages.contains { $0.role == .user && $0.text == first.prompt }, "the transcript keeps it as written")
        var now = try current(first)
        precondition(now.status == .running && now.tabID == tab.id, "\(now)")
        precondition(tab.deliveryStatus == "Delivered a queued handoff at a pause; background work keeps running.",
                     tab.deliveryStatus ?? "nil")
        // Another waiting report before the turn took it: still the same pause, nothing more.
        backend.pause()
        try await idle()
        precondition(backend.injected.count == 1, "one per pause")

        // 2. The turn takes it and pauses again: the next independent handoff, in queue order.
        backend.resume("Starting the emulator run after this rebuild.")
        backend.pause()
        try await waitForJournalTest { backend.injected.count == 2 }
        precondition(backend.injected[1].hasSuffix(second.prompt)
                     && queuedTexts() == [dependent.prompt, "Check the trace log when you're done"], "\(queuedTexts())")
        backend.resume("Writing the report next.")
        backend.pause()
        try await idle()
        precondition(backend.injected.count == 2, "a dependent handoff and the user's own message wait for the turn to end")

        // 3. A handoff queued while the turn is already paused joins it at once; one the turn
        // refuses goes back in its place and waits for the next pause, without retrying meanwhile.
        backend.acceptsMessages = false
        let refused = try handOff("Archive the old traces")
        try await waitForJournalTest { tab.deliveryStatus?.hasPrefix("Queued: the task couldn't take the handoff") == true }
        precondition(queuedTexts() == [dependent.prompt, "Check the trace log when you're done", refused.prompt]
                     && backend.injected.count == 2 && tab.isWaitingOnBackgroundWatchers, "\(queuedTexts())")
        tab.submitRemote("Also note the time", mode: .queue)
        try await idle()
        precondition(backend.injected.count == 2, "not retried during the same pause")
        backend.acceptsMessages = true
        backend.resume("Rebuild finished; restarting the trace.")
        backend.pause()
        try await waitForJournalTest { backend.injected.count == 3 }
        precondition(backend.injected[2].hasSuffix(refused.prompt) && !queuedTexts().contains(refused.prompt))

        // 4. A handoff a child tab is being set up for, or that auto-fork will start in one, isn't delivered.
        let forking = try handOff("Pre-prove the next loops")
        let forkingItem = try requirePause(tab.queued.first { $0.text == forking.prompt })
        ChatSession.queuedItemClaimedElsewhere = { $0 == forkingItem.id }
        precondition(!tab.isDeliverableAtPause(forkingItem))
        ChatSession.queuedItemClaimedElsewhere = nil
        settings.childTabsAutoFork = true
        tab.applyQueuePlans([forkingItem.id: QueuePlan(kind: .fork, reason: "Independent", title: "Pre-prove", repo: nil, touches: [])])
        precondition(!tab.isDeliverableAtPause(forkingItem), "auto-fork starts it in a child tab")
        tab.applyQueuePlans([forkingItem.id: QueuePlan(kind: .batch, reason: "Batched: same trace state", title: "Pre-prove",
                                                        repo: nil, touches: [])])
        precondition(tab.isDeliverableAtPause(forkingItem), "a batched handoff joins the turn at its pause")
        settings.childTabsAutoFork = false
        tab.removeQueued(id: forkingItem.id)

        // 5. The turn ends: the waiting items run then, in order, and no delivered handoff is sent again.
        backend.finish("The trace is running again.")
        // Queued items start once the run is saved and grouped (grouping may ask the router): allow time.
        try await waitForJournalTest(timeout: 30) { backend.prompts.count == 2 }
        precondition(backend.prompts[1].contains(dependent.prompt), backend.prompts[1])
        now = try current(first)
        precondition(now.status == .completed, "\(now.status)")
        now = try current(dependent)
        precondition(now.status == .running, "\(now.status)")
        var turns = 2
        while tab.isStreaming || !tab.queued.isEmpty {
            backend.finish("Done with that.")
            try await waitForJournalTest(timeout: 30) { backend.prompts.count > turns || (!tab.isStreaming && tab.queued.isEmpty) }
            turns = backend.prompts.count
        }
        let later = backend.prompts.dropFirst().joined(separator: "\n")
        precondition(later.contains("Check the trace log when you're done") && later.contains("Also note the time"), later)
        for delivered in [first, second, refused] {
            precondition(!later.contains(delivered.prompt), "delivered once: \(delivered.summary)")
            let copies = tab.messages.filter { $0.text.contains(delivered.prompt) }
            precondition(copies.count == 1, "\(delivered.summary): \(copies.map { "\($0.role) \($0.text.prefix(60))" })")
        }
        print("Queued handoffs at a turn's pause passed")
    }

    private static func requirePause<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
