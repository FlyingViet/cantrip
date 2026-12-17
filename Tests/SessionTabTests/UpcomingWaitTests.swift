import Darwin
import Foundation

private final class WaitFakeBackend: Backend {
    var messages: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        messages.append(request.userMessage)
        sink = onEvent
        DispatchQueue.main.async { onEvent(.done) }
    }
    func cancel() {}
    func reset() {}
}

/// Controllable backend for testing turn boundaries against active tab-owned waits and queues.
private final class ControlledWaitQueueBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }

    func finishTurn(reply: String) {
        guard let current = sink else { preconditionFailure("No active turn to finish") }
        sink = nil
        current(.textDelta(reply))
        current(.done)
    }

    func cancel() { sink = nil }
    func reset() { sink = nil }
}

extension SessionTabTests {
    /// `cantrip schedule wait` end to end (docs/cantrip-home.md "Upcoming"): real waiters started the way the CLI starts
    /// them, registered through the CLI's request. A cancelled wait wakes nobody and one registered right after it is
    /// listed until its condition holds, then wakes its tab with the exit status and output. A waiter outlives the tab
    /// runtime that started it (an idle-stop), a waiter that scheduled its own step isn't followed by a second wake, one
    /// past its deadline is stopped and reported, and one that ended while Cantrip wasn't running is reported at launch.
    /// Each registration, end and delivery is in Cantrip.log.
    @MainActor
    static func testUpcomingWaits() async throws {
        let homeChat = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: WaitFakeBackend(),
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let manager = SessionManager(homeSession: homeChat, homeBackgroundSession: ChatSession(
            id: ChatSession.cantripHomeBackgroundID, copilotBackend: WaitFakeBackend(),
            makeJournal: { _ in try RunJournal(sessionID: UUID()) }))
        let settings = AppSettings.shared
        let savedBackend = (settings.backend, settings.memoryEnabled)
        (settings.backend, settings.memoryEnabled) = (.copilot, false)
        BackendLimitTracker.shared.clear()
        defer { (settings.backend, settings.memoryEnabled) = savedBackend }
        let backend = WaitFakeBackend()
        let tab = try manager.addTab(ChatSession(copilotBackend: backend), inSection: nil)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("upcoming-waits-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        var upcoming = HomeUpcoming()
        upcoming.store = store
        upcoming.start(manager: manager)
        var started: [Int32] = []
        defer {
            upcoming.stop()
            for pid in started { kill(-pid, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }

        func flag(_ name: String) -> String { folder.appendingPathComponent(name).path }
        /// A waiter that prints and exits 0 once `name` exists.
        func script(_ name: String) -> String {
            "while [ ! -e '\(flag(name))' ]; do sleep 0.1; done; echo 'condition \(name) matched'"
        }
        func register(_ pid: Int32, _ output: String, _ status: String, title: String,
                      until: Date? = nil) throws -> String {
            started.append(pid)
            var request: [String: Any] = ["action": "wait", "title": title, "pid": Int(pid), "output": output,
                                          "status": status, "ownGroup": true, "tab": tab.id.uuidString]
            request["until"] = until?.timeIntervalSince1970
            let reply = upcoming.handle(request)
            guard let id = reply["id"] as? String else { preconditionFailure("registering failed: \(reply)") }
            return id
        }
        func start(_ name: String, title: String, until: Date? = nil) throws -> (id: String, pid: Int32) {
            let waiter = try CantripCLI.startWaiter(["/bin/sh", "-c", script(name)])
            return (try register(waiter.pid, waiter.output, waiter.status, title: title, until: until), waiter.pid)
        }
        func listed() -> String { upcoming.handle(["action": "list"])["text"] as? String ?? "" }
        /// Reaps a waiter this process started itself (the CLI exits, so launchd reaps real ones).
        func running(_ pid: Int32) -> Bool {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            return HomeUpcoming.processStart(pid) != nil
        }
        func finish(_ name: String, _ pid: Int32) async throws {
            FileManager.default.createFile(atPath: flag(name), contents: nil)
            try await waitForJournalTest { !running(pid) }
        }
        func log() -> String { (try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? "" }
        func expectWakes(_ count: Int, line: UInt = #line) async throws {
            let deadline = Date().addingTimeInterval(10)
            while backend.messages.count < count, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            precondition(backend.messages.count >= count, """
                line \(line): \(backend.messages.count) wakes, want \(count); tab messages \(tab.messages.map { "\($0.role): \($0.text.prefix(80))" }), \
                queued \(tab.queued.count), streaming \(tab.isStreaming)
                \(log().split(separator: "\n").filter { $0.contains("upcoming:") }.joined(separator: "\n"))
                """)
        }

        // Cancel, then register a new wait at once: the new one stays listed and wakes the tab, the old one doesn't.
        let first = try start("first", title: "Waits for the first thing")
        precondition(listed().contains(first.id))
        precondition((upcoming.handle(["action": "cancel", "id": first.id])["text"] as? String ?? "").hasPrefix("Stopped"))
        let second = try start("second", title: "Waits for the second thing")
        try await waitForJournalTest { !running(first.pid) }
        upcoming.tick()
        precondition(!listed().contains(first.id) && listed().contains(second.id), "the re-registered wait stays listed: \(listed())")
        precondition(backend.messages.isEmpty, "a cancelled wait wakes nobody")
        try await finish("second", second.pid)
        upcoming.tick()
        try await expectWakes(1)
        let woken = backend.messages[0]
        precondition(woken.contains("your wait “Waits for the second thing” ended: process \(second.pid) exited with status 0")
                     && woken.contains("condition second matched"), woken)
        precondition(!listed().contains(second.id))

        // A waiter outlives the tab runtime that started it (an idle-stop ends that runtime).
        let marker = flag("runtime.out")
        let runtime = Process()
        runtime.executableURL = URL(fileURLWithPath: "/bin/sh")
        runtime.arguments = ["-c", #""$0" > "$1"; exec sleep 600"#, Bundle.main.executableURL!.path, marker]
        var environment = ProcessInfo.processInfo.environment
        environment["CANTRIP_TEST_START_WAITER"] = script("third")
        environment.removeValue(forKey: "CANTRIP_TAB_TEST_ONLY")
        runtime.environment = environment
        try runtime.run()
        try await waitForJournalTest(timeout: 15) {
            ((try? String(contentsOfFile: marker, encoding: .utf8)) ?? "").split(separator: "\t").count == 3
        }
        let fields = try String(contentsOfFile: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\t").map(String.init)
        let third = (id: try register(Int32(fields[0])!, fields[1], fields[2], title: "Waits across an idle-stop"),
                     pid: Int32(fields[0])!)
        runtime.terminate()
        runtime.waitUntilExit()
        upcoming.tick()
        precondition(running(third.pid) && listed().contains(third.id), "the wait outlives the runtime that started it")
        try await finish("third", third.pid)
        upcoming.tick()
        try await expectWakes(2)
        precondition(backend.messages[1].contains("“Waits across an idle-stop” ended") && backend.messages[1].contains("condition third matched"))

        // A waiter that scheduled its own follow-up step: no second wake.
        let fourth = try start("fourth", title: "Waits, then schedules its own step")
        let step = upcoming.handle(["action": "add", "at": Date().addingTimeInterval(3_600).timeIntervalSince1970,
                                    "title": "Its own follow-up", "message": "Check it", "tab": tab.id.uuidString,
                                    "ancestors": [Int(getpid()), Int(fourth.pid)]])
        let stepID = try requireHome(step["id"] as? String)
        try await finish("fourth", fourth.pid)
        upcoming.tick()
        try await waitForJournalTest { log().contains("its waiter scheduled step \(stepID.dropFirst(5).prefix(8)) itself") }
        precondition(backend.messages.count == 2, "the waiter's own step is its follow-up")
        _ = upcoming.handle(["action": "cancel", "id": stepID])

        // Past its deadline (and the grace for its own give-up): stopped, and the tab told.
        let fifth = try start("never", title: "Waits past its deadline", until: Date().addingTimeInterval(1))
        upcoming.now = { Date().addingTimeInterval(HomeUpcoming.deadlineGrace + 5) }
        upcoming.tick()
        upcoming.now = Date.init
        try await expectWakes(3)
        try await waitForJournalTest { !running(fifth.pid) }
        precondition(backend.messages[2].contains("“Waits past its deadline” ended: it was still waiting at its deadline"))

        // Waits survive a relaunch; one that ended while Cantrip wasn't running is reported at launch.
        let sixth = try start("sixth", title: "Waits across a relaunch")
        upcoming.stop()
        try await finish("sixth", sixth.pid)
        upcoming = HomeUpcoming()
        upcoming.store = store
        upcoming.start(manager: manager)
        try await expectWakes(4)
        precondition(backend.messages[3].contains("“Waits across a relaunch” ended: process \(sixth.pid) exited with status 0"))
        let seventh = try start("seventh", title: "Still listed after a relaunch")
        upcoming.stop()
        upcoming = HomeUpcoming()
        upcoming.store = store
        upcoming.start(manager: manager)
        precondition(listed().contains(seventh.id), "a running wait is still listed after a relaunch")
        try await finish("seventh", seventh.pid)
        upcoming.tick()
        try await expectWakes(5)

        let short = { (id: String) in String(id.dropFirst(5).prefix(8)) }
        try await waitForJournalTest {
            let text = log()
            return [first, second, third, fifth, sixth, seventh].allSatisfy { text.contains("registered wait \(short($0.id)) (process \($0.pid), tab ") }
                && text.contains("stopped registered wait \(short(first.id)) (process \(first.pid)); cancelled, so no tab is woken")
                && text.contains("wait \(short(second.id)) ended: process \(second.pid) exited with status 0")
                && text.contains("delivered the end of wait \(short(second.id)) to its tab")
                && text.contains("wait \(short(fifth.id)) passed its deadline")
        }
        if ProcessInfo.processInfo.environment["CANTRIP_TEST_PRINT_UPCOMING_LOG"] == "1" {
            print(log().split(separator: "\n").filter { $0.contains("upcoming:") }.joined(separator: "\n"))
        }
        try await testActiveWaitQueueHoldAndWakePriority()
        try await testConversationalSessionsNeverHoldQueueForActiveWaits()
        try await testWaitingTabSnapshotAndHomeSummary()
        print("Upcoming waits: cancel + re-register, outliving the runtime, own follow-up, deadline, relaunch, active-wait queue hold, conversational exemptions, waiting-tab snapshots, logged and woken passed")
    }

    /// Active tab-owned waits hold dependent queued work, keep the arming Home handoff open until
    /// the wait wakes and completes, run wait wake-up notices ahead of held queued items, resume
    /// draining cleanly on cancel or silent waiter-scheduled steps, and keep explicit Send now working.
    @MainActor
    static func testActiveWaitQueueHoldAndWakePriority() async throws {
        let homeChat = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: WaitFakeBackend(),
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let manager = SessionManager(homeSession: homeChat, homeBackgroundSession: ChatSession(
            id: ChatSession.cantripHomeBackgroundID, copilotBackend: WaitFakeBackend(),
            makeJournal: { _ in try RunJournal(sessionID: UUID()) }))
        CantripHomeDelegations.shared.attach(manager: manager)
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = (.copilot, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)
        BackendLimitTracker.shared.clear()
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
        }

        let backend = ControlledWaitQueueBackend()
        let tab = try manager.addTab(ChatSession(copilotBackend: backend), inSection: nil)
        try tab.updateTab(name: "Renderer")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wait-queue-hold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        let upcoming = HomeUpcoming()
        upcoming.store = store
        upcoming.start(manager: manager)
        var started: [Int32] = []
        defer {
            upcoming.stop()
            for pid in started { kill(-pid, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }

        func flag(_ name: String) -> String { folder.appendingPathComponent(name).path }
        func startWait(_ name: String, title: String) throws -> (id: String, pid: Int32) {
            let script = "while [ ! -e '\(flag(name))' ]; do sleep 0.05; done; echo 'done \(name)'"
            let waiter = try CantripCLI.startWaiter(["/bin/sh", "-c", script])
            started.append(waiter.pid)
            let reply = upcoming.handle([
                "action": "wait", "title": title, "pid": Int(waiter.pid),
                "output": waiter.output, "status": waiter.status, "ownGroup": true,
                "tab": tab.id.uuidString,
            ])
            guard let id = reply["id"] as? String else { preconditionFailure("wait register failed: \(reply)") }
            return (id, waiter.pid)
        }
        func running(_ pid: Int32) -> Bool {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            return HomeUpcoming.processStart(pid) != nil
        }
        func finishWait(_ name: String, _ pid: Int32) async throws {
            FileManager.default.createFile(atPath: flag(name), contents: nil)
            try await waitForJournalTest { !running(pid) }
        }

        // 1) Tab runs Home handoff H1, arms a tab-owned wait, and ends its turn while dependent H2 is queued.
        let h1Prompt = try CantripHomeHandoffBrief(
            goal: "Run full benchmark pass",
            context: ["External runner takes a few minutes"],
            constraints: ["Wait for completion"],
            doneWhen: "Benchmark result recorded"
        ).composed(origin: .home(request: "run benchmark"))
        let h2Prompt = try CantripHomeHandoffBrief(
            goal: "Analyze benchmark output",
            context: ["Needs benchmark result"],
            constraints: ["Run in main tab"],
            doneWhen: "Analysis summary posted",
            dependsOn: "Benchmark pass finishes"
        ).composed(origin: .home(request: "analyze benchmark"))
        let h3Prompt = try CantripHomeHandoffBrief(
            goal: "Publish benchmark chart",
            context: ["Runs after analysis"],
            constraints: ["Run in order"],
            doneWhen: "Chart saved",
            dependsOn: "Analysis finishes"
        ).composed(origin: .home(request: "publish chart"))

        let d1 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Run benchmark", prompt: h1Prompt)
        )
        try await waitForJournalTest { backend.requests.count == 1 && tab.isStreaming }

        let wait1 = try startWait("bench", title: "Wait for benchmark run")
        let d2 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Analyze benchmark", prompt: h2Prompt)
        )
        precondition(tab.queued.count == 1)

        // End H1's initial turn while wait1 is still running.
        backend.finishTurn(reply: "Launched external benchmark and armed wait.")
        try await waitForJournalTest { !tab.isStreaming }
        try await Task.sleep(for: .milliseconds(150))

        // Dependent H2 MUST remain queued, status must explain the wait hold, and H1 must stay `.running`.
        precondition(backend.requests.count == 1, "Dependent queued item must not drain while tab owns active wait")
        precondition(tab.queued.count == 1 && tab.queued[0].text == h2Prompt)
        precondition(tab.deliveryStatus == "Waiting for “Wait for benchmark run” to finish before starting queued work.",
                     "Unexpected deliveryStatus: \(tab.deliveryStatus ?? "nil")")
        precondition(tab.queueHoldReason == "waiting on “Wait for benchmark run”")
        precondition(!tab.holdsRestart, "Active-wait held queue must not deadlock staged host restarts")
        precondition(TabInsight.state(of: tab).contains("waiting on “Wait for benchmark run”"),
                     "TabInsight state: \(TabInsight.state(of: tab))")

        let evalD1WhileWaiting = CantripHomeDelegations.evaluate(d1, target: tab)
        precondition(evalD1WhileWaiting.status == .running
                     && evalD1WhileWaiting.latestStatus == "Waiting for “Wait for benchmark run” to finish…",
                     "Handoff arming a tab-owned wait must stay running: \(evalD1WhileWaiting.status) / \(evalD1WhileWaiting.latestStatus ?? "nil")")
        let evalD2WhileWaiting = CantripHomeDelegations.evaluate(d2, target: tab)
        precondition(evalD2WhileWaiting.status == .queued, "Dependent H2 must stay queued: \(evalD2WhileWaiting.status)")

        // Queueing another dependent item H3 while the tab is idle with an active wait must also hold.
        _ = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Publish chart", prompt: h3Prompt)
        )
        try await Task.sleep(for: .milliseconds(100))
        precondition(backend.requests.count == 1 && tab.queued.count == 2,
                     "New queued work while idle with active wait must stay held behind wait")

        // 2) Wait finishes: wake-up message runs BEFORE held H2/H3, H1 stays open through wake-up,
        // then H1 completes with post-wait reply and H2/H3 drain in order.
        try await finishWait("bench", wait1.pid)
        upcoming.tick()
        try await waitForJournalTest { backend.requests.count == 2 && tab.isStreaming }
        precondition(backend.requests[1].userMessage.hasPrefix(HomeUpcoming.waitWakePrefix),
                     "Wait wake-up must run ahead of held queued items: \(backend.requests[1].userMessage.prefix(80))")
        precondition(tab.queued.count == 2, "Held items H2/H3 must stay queued while wait wake-up runs")
        let evalD1DuringWake = CantripHomeDelegations.evaluate(evalD1WhileWaiting, target: tab)
        precondition(evalD1DuringWake.status == .running, "H1 must stay running through its wait wake-up turn")

        backend.finishTurn(reply: "Benchmark finished cleanly at 60 FPS.")
        try await waitForJournalTest { backend.requests.count == 3 && tab.isStreaming }
        precondition(backend.requests[2].userMessage.contains("Analyze benchmark output"),
                     "H2 must drain right after wait wake-up turn completes")
        precondition(tab.queued.count == 1)

        // H1 now completes with the post-wait reply in its span.
        let evalD1Done = CantripHomeDelegations.evaluate(evalD1DuringWake, target: tab)
        precondition(evalD1Done.status == .completed
                     && (evalD1Done.result?.contains("60 FPS") == true),
                     "H1 must complete with post-wait reply: \(evalD1Done.status) / \(evalD1Done.result ?? "nil")")

        backend.finishTurn(reply: "Analysis complete.")
        try await waitForJournalTest { backend.requests.count == 4 && tab.isStreaming }
        precondition(backend.requests[3].userMessage.contains("Publish benchmark chart"))
        backend.finishTurn(reply: "Chart published.")
        try await waitForJournalTest { !tab.isStreaming && tab.queued.isEmpty }

        // 3) Wait cancelled -> held queued item drains cleanly without deadlocking.
        tab.submitRemote("Start upload job", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 5 && tab.isStreaming }
        let wait2 = try startWait("upload", title: "Wait for slow upload")
        tab.submitRemote("Publish release notes", mode: .queue)
        backend.finishTurn(reply: "Upload running; armed wait.")
        try await waitForJournalTest { !tab.isStreaming }
        try await Task.sleep(for: .milliseconds(100))
        precondition(backend.requests.count == 5 && tab.queued.count == 1)

        let cancelReply = upcoming.handle(["action": "cancel", "id": wait2.id])
        precondition((cancelReply["text"] as? String ?? "").hasPrefix("Stopped"))
        try await waitForJournalTest { backend.requests.count == 6 && tab.isStreaming }
        precondition(backend.requests[5].userMessage == "Publish release notes",
                     "Cancelling the wait must drain held queued items immediately")
        precondition(tab.queued.isEmpty)
        backend.finishTurn(reply: "Published release notes.")
        try await waitForJournalTest { !tab.isStreaming }

        // 4) Wait finishes WITHOUT waking (waiter scheduled its own future step) -> held item drains cleanly.
        tab.submitRemote("Start build with deferred follow-up", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 7 && tab.isStreaming }
        let wait3 = try startWait("deferred", title: "Wait that schedules a later step")
        let ownStep = upcoming.handle([
            "action": "add",
            "at": Date().addingTimeInterval(3_600).timeIntervalSince1970,
            "title": "Later follow-up",
            "message": "Check tomorrow",
            "tab": tab.id.uuidString,
            "ancestors": [Int(getpid()), Int(wait3.pid)],
        ])
        let ownStepID = try requireHome(ownStep["id"] as? String)
        tab.submitRemote("Run post-build cleanup", mode: .queue)
        backend.finishTurn(reply: "Armed wait with deferred step.")
        try await waitForJournalTest { !tab.isStreaming }
        try await Task.sleep(for: .milliseconds(100))
        precondition(backend.requests.count == 7 && tab.queued.count == 1)

        try await finishWait("deferred", wait3.pid)
        upcoming.tick()
        try await waitForJournalTest { backend.requests.count == 8 && tab.isStreaming }
        precondition(backend.requests[7].userMessage == "Run post-build cleanup",
                     "Wait ending silently after scheduling a later step must still unblock held queue items")
        _ = upcoming.handle(["action": "cancel", "id": ownStepID])
        backend.finishTurn(reply: "Cleanup done.")
        try await waitForJournalTest { !tab.isStreaming }

        // 5) Explicit user 'Send now' overrides active wait hold, and if the wait ends during that turn
        // its wake-up notice queues AHEAD of remaining held items (and survives RunJournal order).
        tab.submitRemote("Launch CI suite", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 9 && tab.isStreaming }
        let wait4 = try startWait("ci-sendnow", title: "Wait for CI suite")
        tab.submitRemote("Urgent status check", mode: .queue)
        tab.submitRemote("Dependent post-CI deploy", mode: .queue)
        backend.finishTurn(reply: "CI running; waiting.")
        try await waitForJournalTest { !tab.isStreaming }
        try await Task.sleep(for: .milliseconds(100))
        precondition(backend.requests.count == 9 && tab.queued.count == 2)

        let urgentID = tab.queued[0].id
        let dependentID = tab.queued[1].id
        let sendNowError = tab.sendQueuedNow(id: urgentID)
        precondition(sendNowError == nil, "Explicit Send now must still work while a wait is active: \(sendNowError ?? "")")
        try await waitForJournalTest { backend.requests.count == 10 && tab.isStreaming }
        precondition(backend.requests[9].userMessage == "Urgent status check")
        precondition(tab.queued.map(\.id) == [dependentID])

        // Wait ends while the Send now turn is streaming on a backend without mid-turn injection:
        // wake-up notice queues with its waitNotice tag and drains ahead of dependentID (even after replay).
        try await finishWait("ci-sendnow", wait4.pid)
        upcoming.tick()
        precondition(tab.queued.count == 2 && tab.queued.contains(where: { $0.waitNotice != nil })
                     && tab.queued.contains(where: { $0.id == dependentID }),
                     "Wait notice and dependent item must both remain queued while Send now turn streams")
        try await tab.flushJournal()
        let reloaded = ChatSession(id: tab.id, copilotBackend: ControlledWaitQueueBackend())
        precondition(reloaded.queued.count == 2 && reloaded.nextQueuedWaitNotice() != nil,
                     "Wait notice must remain prioritized after RunJournal replay")

        backend.finishTurn(reply: "Status checked.")
        try await waitForJournalTest { backend.requests.count == 11 && tab.isStreaming }
        precondition(backend.requests[10].userMessage.hasPrefix(HomeUpcoming.waitWakePrefix),
                     "Wait notice must drain before dependent item")
        backend.finishTurn(reply: "CI verified.")
        try await waitForJournalTest { backend.requests.count == 12 && tab.isStreaming }
        precondition(backend.requests[11].userMessage == "Dependent post-CI deploy")
        backend.finishTurn(reply: "Deployed.")
        try await waitForJournalTest { !tab.isStreaming && tab.queued.isEmpty }

        // 6) Race test: waiter exits BEFORE tick() runs, right as a turn ends -> drainQueue() reaps it
        // first so the wake-up runs ahead of the held queued item.
        tab.submitRemote("Start quick check", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 13 && tab.isStreaming }
        let wait5 = try startWait("race-reap", title: "Wait finishing before tick")
        tab.submitRemote("Follow-up after race wait", mode: .queue)
        try await finishWait("race-reap", wait5.pid)
        // Deliberately do NOT call upcoming.tick() before ending the turn!
        backend.finishTurn(reply: "Ending turn right after waiter exited.")
        try await waitForJournalTest { backend.requests.count == 14 && tab.isStreaming }
        precondition(backend.requests[13].userMessage.hasPrefix(HomeUpcoming.waitWakePrefix),
                     "drainQueue must reap ended waits so wake-up runs ahead of queued work even before next tick")
        backend.finishTurn(reply: "Handled race wait.")
        try await waitForJournalTest { backend.requests.count == 15 && tab.isStreaming }
        precondition(backend.requests[14].userMessage == "Follow-up after race wait")
        backend.finishTurn(reply: "Follow-up done.")
        try await waitForJournalTest { !tab.isStreaming && tab.queued.isEmpty }
    }

    /// Conversational sessions (Cantrip Home, Familiar, Watch Voice) routinely own passive
    /// background `cantrip schedule wait` monitors while the user keeps chatting freely. They must
    /// never hold incoming user messages or `drainQueue()` behind active waits, nor report an
    /// active-wait queue hold in `deliveryStatus`, `queueHoldReason`, `QueueManagementService`, or
    /// `TabInsight`, while still delivering wait wake-up notices normally when a wait finishes.
    @MainActor
    static func testConversationalSessionsNeverHoldQueueForActiveWaits() async throws {
        let homeBackend = ControlledWaitQueueBackend()
        let familiarBackend = ControlledWaitQueueBackend()
        let watchBackend = ControlledWaitQueueBackend()
        let projectBackend = ControlledWaitQueueBackend()
        let homeChat = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: homeBackend,
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let familiarChat = ChatSession(id: ChatSession.familiarID, copilotBackend: familiarBackend,
                                       makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let manager = SessionManager(
            homeSession: homeChat,
            familiarSession: familiarChat,
            homeBackgroundSession: ChatSession(
                id: ChatSession.cantripHomeBackgroundID, copilotBackend: WaitFakeBackend(),
                makeJournal: { _ in try RunJournal(sessionID: UUID()) }
            )
        )
        let watchTab = try manager.addTab(
            ChatSession(id: ChatSession.watchVoiceID, copilotBackend: watchBackend,
                        makeJournal: { _ in try RunJournal(sessionID: UUID()) }),
            inSection: nil
        )
        let projectTab = try manager.addTab(ChatSession(copilotBackend: projectBackend), inSection: nil)
        try projectTab.updateTab(name: "Compiler")

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = (.copilot, false, false, false)
        NetworkMonitor.shared.setOnlineForTesting(true)
        BackendLimitTracker.shared.clear()
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wait-home-exempt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        let upcoming = HomeUpcoming()
        upcoming.store = store
        upcoming.start(manager: manager)
        var started: [Int32] = []
        defer {
            upcoming.stop()
            for pid in started { kill(-pid, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }

        func flag(_ name: String) -> String { folder.appendingPathComponent(name).path }
        func startWait(_ name: String, title: String, for session: ChatSession) throws -> (id: String, pid: Int32) {
            let script = "while [ ! -e '\(flag(name))' ]; do sleep 0.05; done; echo 'done \(name)'"
            let waiter = try CantripCLI.startWaiter(["/bin/sh", "-c", script])
            started.append(waiter.pid)
            let reply = upcoming.handle([
                "action": "wait", "title": title, "pid": Int(waiter.pid),
                "output": waiter.output, "status": waiter.status, "ownGroup": true,
                "tab": session.id.uuidString,
            ])
            guard let id = reply["id"] as? String else { preconditionFailure("wait register failed: \(reply)") }
            return (id, waiter.pid)
        }
        func running(_ pid: Int32) -> Bool {
            var status: Int32 = 0
            _ = waitpid(pid, &status, WNOHANG)
            return HomeUpcoming.processStart(pid) != nil
        }
        func finishWait(_ name: String, _ pid: Int32) async throws {
            FileManager.default.createFile(atPath: flag(name), contents: nil)
            try await waitForJournalTest { !running(pid) }
        }

        precondition(!homeChat.holdsQueueForActiveWaits)
        precondition(!familiarChat.holdsQueueForActiveWaits)
        precondition(!watchTab.holdsQueueForActiveWaits)
        precondition(!manager.homeBackgroundSession.holdsQueueForActiveWaits)
        precondition(projectTab.holdsQueueForActiveWaits)

        // Register two passive background monitors owned by Cantrip Home, one by Familiar, one by Watch Voice,
        // and one by a regular project tab.
        let homeWait1 = try startWait("home-1", title: "Monitor background download", for: homeChat)
        let homeWait2 = try startWait("home-2", title: "Monitor nightly job", for: homeChat)
        let familiarWait = try startWait("familiar-1", title: "Monitor travel alert", for: familiarChat)
        let watchWait = try startWait("watch-1", title: "Monitor timer", for: watchTab)
        let projectWait = try startWait("project-1", title: "Wait for release build", for: projectTab)

        // 1) Home, Familiar, and Watch Voice never report active-wait queue holds in status/snapshots.
        for session in [homeChat, familiarChat, watchTab] {
            precondition(session.hasActiveWaits, "Raw activeWaits still tracks waits for \(session.id)")
            precondition(session.queueHoldingActiveWaits.isEmpty, "Conversational session must not hold queue for waits")
            precondition(!session.hasQueueHoldingActiveWaits)
            precondition(session.queueHoldReason == nil)
            precondition(session.deliveryStatus == nil)
            precondition(TabInsight.state(of: session) == "idle", "Unexpected state: \(TabInsight.state(of: session))")
            let snap = QueueManagementService.tabQueueSnapshot(session)
            precondition(snap["holdReason"] == nil && snap["activeWaits"] == nil,
                         "Queue snapshot must not claim active-wait hold for conversational session: \(snap)")
        }

        // 2) Incoming user messages in idle Home, Familiar, and Watch Voice run IMMEDIATELY (not queued).
        homeChat.submitRemote("What is on my schedule today?", mode: .auto, fromUser: true)
        try await waitForJournalTest { homeBackend.requests.count == 1 && homeChat.isStreaming }
        precondition(homeChat.queued.isEmpty && homeChat.deliveryStatus == nil && homeChat.queueHoldReason == nil)

        familiarChat.submitRemote("Check my reminders", mode: .auto, fromUser: true)
        try await waitForJournalTest { familiarBackend.requests.count == 1 && familiarChat.isStreaming }
        precondition(familiarChat.queued.isEmpty && familiarChat.deliveryStatus == nil && familiarChat.queueHoldReason == nil)

        watchTab.submitRemote("Set a quick reminder", mode: .auto, fromUser: true)
        try await waitForJournalTest { watchBackend.requests.count == 1 && watchTab.isStreaming }
        precondition(watchTab.queued.isEmpty && watchTab.deliveryStatus == nil && watchTab.queueHoldReason == nil)
        watchBackend.finishTurn(reply: "Reminder noted.")
        try await waitForJournalTest { !watchTab.isStreaming }

        // 3) Queued follow-up messages submitted while Home/Familiar is streaming drain immediately
        // when the turn ends, even while both passive waits are still active.
        homeChat.submitRemote("Also summarize unread items", mode: .queue, fromUser: true)
        familiarChat.submitRemote("And show weather", mode: .queue, fromUser: true)
        precondition(homeChat.queued.count == 1 && homeChat.queueHoldReason == nil)
        precondition(familiarChat.queued.count == 1 && familiarChat.queueHoldReason == nil)

        homeBackend.finishTurn(reply: "Here is your schedule.")
        try await waitForJournalTest { homeBackend.requests.count == 2 && homeChat.isStreaming }
        precondition(homeBackend.requests[1].userMessage == "Also summarize unread items")
        precondition(homeChat.queued.isEmpty && !ChatSession.isActiveWaitQueueStatus(homeChat.deliveryStatus))

        familiarBackend.finishTurn(reply: "Checked reminders.")
        try await waitForJournalTest { familiarBackend.requests.count == 2 && familiarChat.isStreaming }
        precondition(familiarBackend.requests[1].userMessage == "And show weather")
        familiarBackend.finishTurn(reply: "Sunny today.")
        try await waitForJournalTest { !familiarChat.isStreaming && familiarChat.queued.isEmpty }

        // 4) When a Home wait finishes while Home is streaming, its wake-up notice queues behind
        // the active turn and runs as soon as the turn finishes — even while homeWait2 is still active.
        try await finishWait("home-1", homeWait1.pid)
        upcoming.tick()
        precondition(homeChat.queued.count == 1 && homeChat.queued[0].waitNotice != nil)
        homeBackend.finishTurn(reply: "Unread items summarized.")
        try await waitForJournalTest { homeBackend.requests.count == 3 && homeChat.isStreaming }
        precondition(homeBackend.requests[2].userMessage.hasPrefix(HomeUpcoming.waitWakePrefix))
        homeBackend.finishTurn(reply: "Processed background download.")
        try await waitForJournalTest { !homeChat.isStreaming && homeChat.queued.isEmpty }

        // 5) When a Home wait finishes while Home is idle, it still wakes Home normally.
        try await finishWait("home-2", homeWait2.pid)
        upcoming.tick()
        try await waitForJournalTest { homeBackend.requests.count == 4 && homeChat.isStreaming }
        precondition(homeBackend.requests[3].userMessage.hasPrefix(HomeUpcoming.waitWakePrefix))
        homeBackend.finishTurn(reply: "Handled nightly job.")
        try await waitForJournalTest { !homeChat.isStreaming && homeChat.queued.isEmpty }

        // Clean up unused familiar/watch waits.
        _ = upcoming.handle(["action": "cancel", "id": familiarWait.id])
        _ = upcoming.handle(["action": "cancel", "id": watchWait.id])

        // 6) Contrast: regular project tab with an active wait STILL holds incoming queued work
        // and reports holdReason/activeWaits until the wait finishes or is cancelled.
        projectTab.submitRemote("Run post-build verification", mode: .queue)
        try await Task.sleep(for: .milliseconds(100))
        precondition(projectBackend.requests.isEmpty && projectTab.queued.count == 1,
                     "Project tab must hold queued work while owning an active wait")
        precondition(projectTab.queueHoldReason == "waiting on “Wait for release build”")
        precondition(projectTab.deliveryStatus == "Waiting for “Wait for release build” to finish before starting queued work.")
        precondition(TabInsight.state(of: projectTab).contains("waiting on “Wait for release build”"))
        let projectSnap = QueueManagementService.tabQueueSnapshot(projectTab)
        precondition(projectSnap["holdReason"] as? String == "waiting on “Wait for release build”")
        precondition((projectSnap["activeWaits"] as? [[String: Any]])?.count == 1)

        _ = upcoming.handle(["action": "cancel", "id": projectWait.id])
        try await waitForJournalTest { projectBackend.requests.count == 1 && projectTab.isStreaming }
        precondition(projectBackend.requests[0].userMessage == "Run post-build verification")
        projectBackend.finishTurn(reply: "Verification passed.")
        try await waitForJournalTest { !projectTab.isStreaming && projectTab.queued.isEmpty }
    }

    /// Host snapshots, Home's open-tabs summary, `TabInsight`, and collapsed sections all expose
    /// active registered waits (`isWaiting`, `activeWaits`, `activeWaitUntil`, and `waiting on …`)
    /// and clear them immediately when the wait ends or is cancelled.
    @MainActor
    static func testWaitingTabSnapshotAndHomeSummary() async throws {
        let backend = ControlledWaitQueueBackend()
        let homeChat = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: WaitFakeBackend(),
                                   makeJournal: { _ in try RunJournal(sessionID: UUID()) })
        let manager = SessionManager(homeSession: homeChat, homeBackgroundSession: ChatSession(
            id: ChatSession.cantripHomeBackgroundID, copilotBackend: WaitFakeBackend(),
            makeJournal: { _ in try RunJournal(sessionID: UUID()) }))
        let tab = try manager.addTab(ChatSession(copilotBackend: backend), inSection: nil)
        try tab.updateTab(name: "Studio Bench")

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled)
        (settings.backend, settings.memoryEnabled) = (.copilot, false)
        BackendLimitTracker.shared.clear()
        defer { (settings.backend, settings.memoryEnabled) = saved }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wait-indicator-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        upcoming.start(manager: manager)
        var started: [Int32] = []
        defer {
            upcoming.stop()
            for pid in started { kill(-pid, SIGKILL) }
            try? FileManager.default.removeItem(at: folder)
        }

        let flag = folder.appendingPathComponent("done").path
        let waiter = try CantripCLI.startWaiter(["/bin/sh", "-c", "while [ ! -e '\(flag)' ]; do sleep 0.05; done"])
        started.append(waiter.pid)
        let deadline = Date().addingTimeInterval(1_800)
        let reply = upcoming.handle([
            "action": "wait",
            "title": "Wait for Mac Studio benchmark",
            "detail": "Exits once FPS log finishes writing",
            "pid": Int(waiter.pid),
            "output": waiter.output,
            "status": waiter.status,
            "ownGroup": true,
            "tab": tab.id.uuidString,
            "until": deadline.timeIntervalSince1970,
        ])
        let waitID = try requireHome(reply["id"] as? String)

        let server = RemoteControlServer(manager: manager)
        let port = Int.random(in: 22_000...46_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: cfg)

        func fetchTabSnapshot() async throws -> [String: Any] {
            var req = URLRequest(url: base.appendingPathComponent("/api/v1/sessions"))
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await client.data(for: req)
            precondition((resp as? HTTPURLResponse)?.statusCode == 200)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            let sessions = obj["sessions"] as? [[String: Any]] ?? []
            return try requireHome(sessions.first { ($0["id"] as? String) == tab.id.uuidString })
        }

        // 1) Idle tab with an active wait reports isWaiting + structured activeWaits + activeWaitUntil.
        let waitingSnap = try await fetchTabSnapshot()
        precondition(waitingSnap["isWaiting"] as? Bool == true, "Idle tab with active wait must set isWaiting: \(waitingSnap)")
        precondition(waitingSnap["activeWaitCount"] as? Int == 1)
        precondition(waitingSnap["activeWaitTitles"] as? [String] == ["Wait for Mac Studio benchmark"])
        let activeWaits = waitingSnap["activeWaits"] as? [[String: Any]] ?? []
        precondition(activeWaits.count == 1)
        precondition(activeWaits[0]["title"] as? String == "Wait for Mac Studio benchmark")
        precondition(activeWaits[0]["detail"] as? String == "Exits once FPS log finishes writing")
        precondition(abs((activeWaits[0]["until"] as? Double ?? 0) - deadline.timeIntervalSince1970) < 2)
        precondition(abs((waitingSnap["activeWaitUntil"] as? Double ?? 0) - deadline.timeIntervalSince1970) < 2)
        let waitingRevision = try requireHome(waitingSnap["historyRevision"] as? String)

        // 2) Home open-tabs summary and TabInsight report waiting + deadline instead of (idle).
        let delegations = CantripHomeDelegations()
        delegations.attach(manager: manager)
        let roster = delegations.homeOpenTabsRosterData
        let expected = "waiting on “Wait for Mac Studio benchmark”; monitoring deadline \(HomeUpcoming.clock(deadline)), not a completion ETA"
        precondition(roster.contains(expected), "Home roster should distinguish monitoring from completion: \(roster)")
        precondition(!roster.contains("Studio Bench\" (idle)") && !roster.contains("Studio Bench” (idle)"), "Waiting tab must not appear idle in Home roster: \(roster)")
        precondition(TabInsight.state(of: tab).contains(expected))

        // 3) Collapsed sections keep waiting tabs visible on macOS Launcher.
        let group = TabSectionGroup(section: nil, sessions: [tab])
        precondition(TabSectionCollapse.visible(group, collapsed: true, activeID: nil).map(\.id) == [tab.id])

        // 4) While streaming, Working takes precedence over isWaiting (activeWaits metadata still present).
        tab.submitRemote("Quick status check", mode: .interrupt)
        try await waitForJournalTest { tab.isStreaming && backend.sink != nil }
        let streamingSnap = try await fetchTabSnapshot()
        precondition(streamingSnap["isStreaming"] as? Bool == true)
        precondition(streamingSnap["isWaiting"] == nil, "Working must take precedence over isWaiting while streaming")
        precondition(streamingSnap["activeWaitCount"] as? Int == 1)
        backend.finishTurn(reply: "Done.")
        try await waitForJournalTest { !tab.isStreaming }

        // 5) Cancelling the wait clears waiting snapshot fields, bumps revision, and returns Home roster to idle.
        let cancellation = upcoming.handle(["action": "cancel", "id": waitID])
        precondition((cancellation["text"] as? String)?.hasPrefix("Stopped") == true, "\(cancellation)")
        precondition(tab.queueHoldingActiveWaits.isEmpty && TabInsight.state(of: tab) == "idle")
        let idleSnap = try await fetchTabSnapshot()
        for key in ["isWaiting", "activeWaitCount", "activeWaits", "activeWaitUntil"] {
            precondition(idleSnap[key] == nil, "Cancelled wait left \(key) in the session snapshot")
        }
        precondition((idleSnap["historyRevision"] as? String) != waitingRevision)
        precondition(delegations.homeOpenTabsRosterData.contains("(idle)"))
    }
}
