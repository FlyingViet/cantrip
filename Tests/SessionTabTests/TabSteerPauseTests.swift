import Foundation

private final class SteeringTestBackend: Backend {
    var requests: [BackendRequest] = []
    var injectedNotes: [String] = []
    var sink: ((BackendEvent) -> Void)?
    var supportsMidTurn = true
    var acceptMidTurn = true
    var cancelCount = 0

    var supportsMidTurnInjection: Bool { supportsMidTurn }
    var canSteerTurns: Bool { supportsMidTurn }

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }

    func injectMidTurn(_ prompt: String, completion: @escaping (MidTurnDelivery) -> Void) {
        injectedNotes.append(prompt)
        completion(acceptMidTurn ? .accepted(messageID: nil) : .notSent)
    }

    func cancel() {
        cancelCount += 1
        sink = nil
    }

    func reset() {
        sink = nil
    }
}

extension SessionTabTests {
    @MainActor
    static func testLiveTabSteerAndCleanPause() async throws {
        let settings = AppSettings.shared
        let savedBackend = settings.backend
        let savedMemory = settings.memoryEnabled
        let savedVoice = settings.voiceMode
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        NetworkMonitor.shared.setOnlineForTesting(true)
        defer {
            settings.backend = savedBackend
            settings.memoryEnabled = savedMemory
            settings.voiceMode = savedVoice
        }

        // 1. CLI parsing for steer, pause, resume.
        let parsedSteer = try CantripCLI.TabCommand.parse(["steer", "tab-1", "Focus", "on", "unit", "tests", "--json"])
        precondition(parsedSteer == .steer(id: "tab-1", message: "Focus on unit tests", json: true))
        let parsedPause = try CantripCLI.TabCommand.parse(["pause", "tab-1", "--reason", "Reprioritizing"])
        precondition(parsedPause == .pause(id: "tab-1", reason: "Reprioritizing", json: false))
        let parsedResume = try CantripCLI.TabCommand.parse(["resume", "tab-1", "--json"])
        precondition(parsedResume == .resume(id: "tab-1", json: true))

        let manager = SessionManager()
        CantripHomeDelegations.shared.attach(manager: manager)

        let backend = SteeringTestBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "CoreEngine")
        try manager.addTab(tab, inSection: nil)

        // Start an active turn and queue follow-up work.
        tab.submitRemote("Refactor rendering pipeline", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 1 && tab.isStreaming }
        tab.submitRemote("Add profiling benchmarks", mode: .queue)
        precondition(tab.queued.count == 1)

        // 2. Live mid-turn steering via TabControlService + cantrip-tab-control Home block.
        let steerRes = try TabControlService.steer(
            tabReference: tab.id.uuidString,
            message: "Keep API backward compatible",
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        precondition(steerRes.mode == .injected)
        precondition(tab.tabSteeredNote == "Keep API backward compatible")
        precondition(backend.injectedNotes.count == 1 && backend.injectedNotes[0].contains("Keep API backward compatible"))

        // 3. Unauthorized project tab cannot steer or pause another tab.
        let otherTab = ChatSession(copilotBackend: SteeringTestBackend())
        try manager.addTab(otherTab, inSection: nil)
        var denied = false
        do {
            _ = try TabControlService.pause(tabReference: tab.id.uuidString, reason: "hijack", from: otherTab.id, manager: manager)
        } catch let err as TabControlError {
            denied = err.status == 403
        }
        precondition(denied, "Unrelated tab must not steer or pause another tab")

        // 4. Clean pause via cantrip-tab-control block: checkpoints active turn, pauses queue, preserves WIP.
        let pauseNotice = try CantripHomeTabControlBlocks.apply(
            #"{"action":"pause","tabID":"\#(tab.id.uuidString)","reason":"Urgent hotfix"}"#,
            allowed: true,
            from: ChatSession.cantripHomeID
        )
        precondition(pauseNotice.contains("Cleanly paused"))
        try await waitForJournalTest { !tab.isStreaming }
        precondition(tab.isTabCleanPaused && tab.queuePaused && tab.canResume)
        precondition(tab.tabPausedReason == "Urgent hotfix")
        precondition(tab.queued.count == 1, "Clean pause must preserve queued items without advancing them")

        // 5. Resume via cantrip-tab-control block continues checkpointed turn first and clears paused state.
        let resumeNotice = try CantripHomeTabControlBlocks.apply(
            #"{"action":"resume","tabID":"\#(tab.id.uuidString)"}"#,
            allowed: true,
            from: ChatSession.cantripHomeID
        )
        precondition(resumeNotice.contains("Resumed"))
        try await waitForJournalTest { backend.requests.count == 2 && tab.isStreaming }
        precondition(!tab.isTabCleanPaused && !tab.queuePaused)

        // 6. Remote HTTP endpoints (/steer, /pause, /resumeTab) + snapshot fields.
        let server = RemoteControlServer(manager: manager)
        let port = Int.random(in: 22_000...46_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: cfg)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 250_000_000)

        func call(_ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: path, relativeTo: base)!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await client.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return ((resp as! HTTPURLResponse).statusCode, obj)
        }

        let (steerStatus, steerBody) = try await call("/api/v1/sessions/\(tab.id.uuidString)/steer",
                                                      body: ["message": "Skip slow integration tests"])
        precondition(steerStatus == 200)
        let steeredSnap = steerBody["session"] as? [String: Any]
        precondition(steeredSnap?["supportsTabSteering"] as? Bool == true)
        precondition(steeredSnap?["steeredNote"] as? String == "Skip slow integration tests")

        let (pauseStatus, pauseBody) = try await call("/api/v1/sessions/\(tab.id.uuidString)/pause",
                                                      body: ["reason": "Check logs"])
        precondition(pauseStatus == 200)
        let pausedSnap = pauseBody["session"] as? [String: Any]
        precondition(pausedSnap?["tabPaused"] as? Bool == true)
        precondition(pausedSnap?["tabPausedReason"] as? String == "Check logs")

        try await waitForJournalTest { !tab.isStreaming }
        let (resumeStatus, resumeBody) = try await call("/api/v1/sessions/\(tab.id.uuidString)/resumeTab")
        precondition(resumeStatus == 200)
        let resumedSnap = resumeBody["session"] as? [String: Any]
        precondition(resumedSnap?["tabPaused"] as? Bool == false)

        // 7. Non-steering backend gracefully falls back to front-of-queue steering.
        let fallbackBackend = SteeringTestBackend()
        fallbackBackend.supportsMidTurn = false
        let tab2 = ChatSession(copilotBackend: fallbackBackend)
        try tab2.updateTab(name: "FallbackTab")
        try manager.addTab(tab2, inSection: nil)
        tab2.submitRemote("Long job", mode: .queue)
        try await waitForJournalTest { fallbackBackend.requests.count == 1 && tab2.isStreaming }
        let fbRes = try TabControlService.steer(tabReference: tab2.id.uuidString, message: "Next step note", from: nil, manager: manager)
        precondition(fbRes.mode == .queuedAtFront && tab2.queued.count == 1)

        // 8. Home protocol documents cantrip-tab-control & CLI.
        let proto = manager.homeSession.cantripHomeChatProtocol
        precondition(proto.contains("cantrip tab steer") && proto.contains("cantrip tab pause") && proto.contains("cantrip-tab-control"))

        print("Live tab steering & clean pause tests passed")
    }
}
