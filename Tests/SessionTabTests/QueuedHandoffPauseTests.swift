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

    /// A staged update that running tabs have held for `UpdateHold.noticeDelay` names what holds
    /// it, and each running turn hears once per build that the update waits on it: while it works,
    /// or at a pause (which the note wakes, like a handoff delivered there). A refused note is
    /// tried at the next check; none is sent before the delay, twice, or once nothing waits.
    @MainActor
    static func testUpdateHoldNotice() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen)
        let savedRouter = settings.copilotPath
        let router = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-hold-router-\(UUID().uuidString)")
        try "#!/bin/sh\nexit 9\n".write(to: router, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
        settings.copilotPath = router.path
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen)
            = (.copilot, false, false, false, false)
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen) = saved
            settings.copilotPath = savedRouter
            try? FileManager.default.removeItem(at: router)
        }
        let backend = PauseFixtureBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "Game port")
        let idleTab = ChatSession(copilotBackend: PauseFixtureBackend())
        try idleTab.updateTab(name: "Notes")
        defer { tab.cancel() }
        tab.submitRemote("Run the trace and fix each stop", mode: .queue)
        try await waitForJournalTest { backend.prompts.count == 1 }
        func settle() async throws { try await Task.sleep(nanoseconds: 150_000_000) }

        let hold = UpdateHold()
        let start = Date()
        let minute: TimeInterval = 60
        func check(_ build: String?, after minutes: Double, jobs: Int = 0) {
            hold.check(build: build, sessions: [tab, idleTab], homeJobs: jobs,
                       now: start.addingTimeInterval(minutes * minute))
        }
        check("v1.2-8", after: 0, jobs: 1)
        precondition(hold.holders == ["“Game port” (working)", "Cantrip Home (1 background job)"], "\(hold.holders)")
        check("v1.2-8", after: UpdateHold.noticeDelay / minute - 1)
        try await settle()
        precondition(backend.injected.isEmpty, "nothing before the delay")

        // 1. Past the delay: the working turn hears once; later checks don't repeat it.
        check("v1.2-8", after: UpdateHold.noticeDelay / minute)
        try await settle()
        precondition(backend.injected == [ChatSession.updateWaitingNote(build: "v1.2-8")], "\(backend.injected)")
        precondition(backend.injected[0].contains("schedule wait") && backend.injected[0].contains("end the turn"))
        precondition(hold.snapshot?["heldBy"] as? [String] == ["“Game port” (working)"])
        backend.pause()
        try await waitForJournalTest { tab.isWaitingOnBackgroundWatchers }
        check("v1.2-8", after: 40)
        try await settle()
        precondition(backend.injected.count == 1 && tab.isWaitingOnBackgroundWatchers, "once per build")
        precondition(hold.holders == ["“Game port” (background watcher running)"], "\(hold.holders)")

        // 2. A newer build waits from its own start, then reaches the paused turn and wakes it;
        // a note the turn refuses is tried at the next check.
        backend.acceptsMessages = false
        check("v1.2-9", after: 41)
        check("v1.2-9", after: 41 + UpdateHold.noticeDelay / minute)
        try await settle()
        precondition(backend.injected.count == 1 && tab.isWaitingOnBackgroundWatchers, "refused: still paused")
        backend.acceptsMessages = true
        check("v1.2-9", after: 42 + UpdateHold.noticeDelay / minute)
        try await settle()
        precondition(backend.injected.last == ChatSession.updateWaitingNote(build: "v1.2-9") && backend.injected.count == 2,
                     "\(backend.injected)")
        precondition(!tab.isWaitingOnBackgroundWatchers, "the note wakes the paused turn")
        precondition(!tab.messages.contains { $0.text.contains("is staged and installs") }, "not in the transcript")

        // 3. Nothing staged, or nothing running: no holders and nothing to say.
        check(nil, after: 90)
        precondition(hold.holders.isEmpty && hold.snapshot == nil)
        backend.finish("The trace is running again.")
        try await waitForJournalTest { !tab.isStreaming }
        check("v1.2-10", after: 91)
        check("v1.2-10", after: 91 + UpdateHold.noticeDelay / minute)
        try await settle()
        precondition(hold.holders.isEmpty && hold.snapshot == nil && backend.injected.count == 2)
        print("Update hold notice passed")
    }

    /// Waiter notices (`ChatSession.receiveWaitNotice`) while a turn runs: one joins the turn,
    /// working or paused, instead of starting its own turn later; one the turn can't take queues,
    /// a later one from a wait with the same title replaces it (listing the earlier end), and it's
    /// dropped once a tool step reads the waiter's output. An unread notice still runs after the
    /// turn. Messages that only look like notices, handoffs and scheduled steps are never touched.
    @MainActor
    static func testWaitNoticesDuringTurn() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen)
        let savedRouter = (settings.copilotPath, ChatSession.queueGroupingDelay)
        let router = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-notice-router-\(UUID().uuidString)")
        try "#!/bin/sh\nexit 9\n".write(to: router, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
        settings.copilotPath = router.path
        ChatSession.queueGroupingDelay = 50_000_000
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen)
            = (.copilot, false, false, false, false)
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork, settings.attachScreen) = saved
            (settings.copilotPath, ChatSession.queueGroupingDelay) = savedRouter
            try? FileManager.default.removeItem(at: router)
        }
        let backend = PauseFixtureBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "Game port")
        defer { tab.cancel() }

        struct Ended { let text: String; let output: String; let notice: WaitNotice }
        func ended(_ title: String, pid: Int) -> Ended {
            let file = UUID().uuidString
            let output = "/Users/someone/.cache/Cantrip/home/waits/\(file).log"
            let how = "process \(pid) exited with status 0 after 4 min"
            let text = "(Automated: your wait “\(title)” ended: \(how).)\n\nIts last output (\(output)):\n```\nrun finished\n```"
                + "\n\nDo the step it was waiting for now, or say why not."
            return Ended(text: text, output: output, notice: WaitNotice(
                waitID: UUID(), title: title, ended: how + ", at 19:41",
                files: [output, "/Users/someone/.cache/Cantrip/home/waits/\(file).status"]))
        }
        func notices() -> [QueuedPrompt] { tab.queued.filter { $0.waitNotice != nil } }
        func texts() -> [String] { tab.queued.map(\.text) }

        tab.submitRemote("Run the trace and fix each stop", mode: .queue)
        try await waitForJournalTest { backend.prompts.count == 1 }
        precondition(tab.isStreaming)

        // 1. While the turn works, a notice joins it, marked as possibly handled; nothing queues.
        let run31 = ended("Waits for discovery run 31", pid: 101)
        tab.receiveWaitNotice(run31.text, notice: run31.notice)
        try await waitForJournalTest { backend.injected.count == 1 }
        precondition(backend.injected[0] == ChatSession.waitNoticePreface + "\n\n" + run31.text, backend.injected[0])
        precondition(tab.queued.isEmpty && tab.messages.filter { $0.text == run31.text }.count == 1)

        // 2. At a pause, a notice joins the turn and wakes it.
        backend.pause()
        try await waitForJournalTest { tab.isWaitingOnBackgroundWatchers }
        let trace = ended("Waits for the trace to stop", pid: 102)
        tab.receiveWaitNotice(trace.text, notice: trace.notice)
        try await waitForJournalTest { backend.injected.count == 2 }
        precondition(backend.injected[1].hasSuffix(trace.text) && !tab.isWaitingOnBackgroundWatchers && tab.queued.isEmpty)
        backend.resume("Handling the trace stop.")

        // 3. Queued while it works: a message that reads like a notice (same title, naming the
        // output file the turn reads later), a handoff and a scheduled step. None is a notice.
        let first32 = ended("Waits for discovery run 32", pid: 201)
        let second32 = ended("Waits for discovery run 32", pid: 202)
        let lookalike = "(Automated: your wait “Waits for discovery run 32” ended: process 9 exited with status 0 after 1 min.)"
            + "\n\nI pasted this; also compare \(second32.output)"
        let handoff = "(Handed off by Cantrip Home.)\n\nGoal: Ship the build after the run 32 review"
        let step = "(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\nRead \(second32.output)"
        for text in [lookalike, handoff, step] { tab.submitRemote(text, mode: .queue) }
        precondition(texts() == [lookalike, handoff, step] && notices().isEmpty)

        // 4. The turn can't take messages: the notice queues (not in the transcript); a later one
        // from a wait with the same title replaces it and lists it; another title queues too.
        backend.acceptsMessages = false
        let refused = "Queued: the current turn couldn't take the waiter notice"
        tab.receiveWaitNotice(first32.text, notice: first32.notice)
        try await waitForJournalTest { tab.deliveryStatus?.hasPrefix(refused) == true }
        precondition(notices().map(\.waitNotice?.waitID) == [first32.notice.waitID])
        precondition(!tab.messages.contains { $0.text == first32.text }, "a notice the turn didn't take shows only in the queue")
        tab.receiveWaitNotice(second32.text, notice: second32.notice)
        try await waitForJournalTest { tab.deliveryStatus?.hasPrefix(refused) == true }
        let folded = try requirePause(notices().first)
        precondition(notices().count == 1 && folded.waitNotice?.waitID == second32.notice.waitID, "\(notices().map(\.text))")
        precondition(folded.waitNotice?.earlier == [first32.notice.ended + " (output: \(first32.output))"])
        precondition(folded.text.hasPrefix(second32.text) && folded.text.contains("replaces 1 earlier one")
                     && folded.text.contains(first32.notice.ended) && folded.text.contains(first32.output), folded.text)
        let shaders = ended("Waits for the shader translation to finish", pid: 301)
        tab.receiveWaitNotice(shaders.text, notice: shaders.notice)
        try await waitForJournalTest { notices().count == 2 && tab.deliveryStatus?.hasPrefix(refused) == true }
        precondition(Array(texts().prefix(3)) == [lookalike, handoff, step], "\(texts())")

        // 5. A long command streams many updates while notices wait: none is read, so all stay, and
        // the updates don't search the command again each time (each search blocked the app's
        // main thread). A notice that queues later is still checked against the same running command.
        let bake = ended("Waits for the asset bake", pid: 401)
        let long = "python3 - <<'EOF'\n" + String(repeating: "print('étape de cuisson')  # padding\n", count: 30_000)
            + "EOF\ncat \(bake.output)"
        func streamLong(_ line: Int) {
            var step = ToolActivityFactory.start(id: "long-step", toolName: "bash", arguments: ["command": long])
            step.output = "line \(line)"
            backend.sink?(.activity(step))
        }
        func longOutput() -> String? {
            tab.messages.last { $0.activities.contains { $0.id == "long-step" } }?.activities.first { $0.id == "long-step" }?.output
        }
        let started = ContinuousClock.now
        for line in 0..<150 { streamLong(line) }
        try await waitForJournalTest(timeout: 60) { longOutput() == "line 149" }
        let elapsed = ContinuousClock.now - started
        precondition(elapsed < .seconds(5), "150 updates of a long command took \(elapsed)")
        precondition(notices().count == 2, "\(notices().map(\.text))")
        tab.receiveWaitNotice(bake.text, notice: bake.notice)
        precondition(tab.deliveryStatus?.hasPrefix(refused) != true, tab.deliveryStatus ?? "")
        try await waitForJournalTest { notices().count == 3 && tab.deliveryStatus?.hasPrefix(refused) == true }
        streamLong(150)
        try await waitForJournalTest { notices().count == 2 }
        precondition(!notices().contains { $0.waitNotice?.waitID == bake.notice.waitID })

        // 6. The turn reads run 32's output: that notice goes; the others stay, including the two
        // messages that name the same file.
        let waitsFile = (second32.output as NSString).lastPathComponent
        backend.sink?(.activity(ToolActivityFactory.start(
            id: "read-run-32", toolName: "bash", arguments: ["command": "tail -20 ~/.cache/Cantrip/home/waits/\(waitsFile)"])))
        try await waitForJournalTest { notices().count == 1 }
        precondition(notices()[0].waitNotice?.waitID == shaders.notice.waitID)
        precondition(texts() == [lookalike, handoff, step, shaders.text], "\(texts())")

        // 7. The turn ends: the unread notice and every other queued message run after it; no
        // notice the turn took or read starts a turn.
        backend.acceptsMessages = true
        backend.finish("The trace is running again.")
        var turns = 1
        while tab.isStreaming || !tab.queued.isEmpty {
            try await waitForJournalTest(timeout: 30) { backend.prompts.count > turns || (!tab.isStreaming && tab.queued.isEmpty) }
            turns = backend.prompts.count
            if tab.isStreaming { backend.finish("Done with that.") }
        }
        let later = backend.prompts.dropFirst().joined(separator: "\n")
        for text in [shaders.text, lookalike, handoff, step] { precondition(later.contains(text), "still delivered: \(text.prefix(60))") }
        for text in [run31.text, trace.text, first32.text, second32.text, bake.text] {
            precondition(!later.contains(text), "handled, so no turn of its own: \(text.prefix(60))")
        }
        print("Waiter notices during a turn passed")
    }

    private static func requirePause<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
