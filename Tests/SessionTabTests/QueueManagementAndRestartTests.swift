import Foundation

private final class QueueRestartTestBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?
    var shutdownTerminations = 0
    /// Simulates a backend (like ClaudeCode or Copilot) whose dying subprocess tries to emit a
    /// trailing `.done` or `.failure` during shutdown unless callbacks were cleared first.
    var emitOnShutdown: BackendEvent?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }

    func cancel() {
        sink = nil
    }

    func reset() {
        sink = nil
    }

    func terminateProcessForShutdown(graceSeconds: TimeInterval) {
        shutdownTerminations += 1
        let trailing = emitOnShutdown
        let oldSink = sink
        sink = nil
        // Even if a subprocess fires a trailing event as it dies, ChatSession's streamGeneration
        // was already bumped so the session must ignore it completely.
        if let trailing { oldSink?(trailing) }
    }
}

extension SessionTabTests {
    @MainActor
    static func testQueueManagementAndGracefulRestart() async throws {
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
            GracefulRestartCoordinator.shared.resetForTesting()
            GracefulRestartCoordinator.shared.policyProvider = { AgentPolicyStore.shared.current() }
            GracefulRestartCoordinator.shared.clock = Date.init
            GracefulRestartCoordinator.shared.relaunchHandler = nil
            GracefulRestartCoordinator.shared.replyGraceDelay = 1.5
            GracefulRestartCoordinator.shared.homeJobsProvider = { CantripHomeStore.shared.runner.jobs.count }
        }

        try await testQueueEditMergeReorderAndHandoffSync()
        try await testRemoteQueueHTTPEndpoints()
        try await testHomeQueueAndRestartProtocolBlocksAndCLI()
        try await testGracefulRestartGuardrailsAndQuietWindows()
        try await testPostRestartResumesInterruptedTurnBeforeQueue()
        print("Queue management, graceful restart checkpointing, and post-restart resume-first tests passed")
    }

    @MainActor
    private static func testQueueEditMergeReorderAndHandoffSync() async throws {
        let manager = SessionManager()
        CantripHomeDelegations.shared.attach(manager: manager)

        let backend = QueueRestartTestBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "GameEngine")
        try manager.addTab(tab, inSection: nil)

        // Start an active turn so queued items wait behind it.
        tab.submitRemote("Fix shader cache crash on startup", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 1 && tab.isStreaming }

        // Queue three regular messages, edit #2, reorder, merge #1 and #3, and verify persistence.
        tab.submitRemote("Add FPS telemetry overlay", mode: .queue)
        tab.submitRemote("Fix audio underrun on pause", mode: .queue)
        tab.submitRemote("Add frame pacing histogram to overlay", mode: .queue)
        precondition(tab.queued.count == 3)
        let idA = tab.queued[0].id
        let idB = tab.queued[1].id
        let idC = tab.queued[2].id

        let edited = try QueueManagementService.edit(
            tabReference: tab.id.uuidString,
            itemReference: idB.uuidString,
            text: "Fix audio underrun when resuming from pause",
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        precondition(edited["ok"] as? Bool == true)
        precondition(tab.queued.map(\.id) == [idA, idB, idC], "Edit must preserve exact queue position")
        precondition(tab.queued[1].text == "Fix audio underrun when resuming from pause")

        // Merge item #1 and #3 (non-adjacent) into a single prompt at position #1.
        let merged = try QueueManagementService.merge(
            tabReference: tab.id.uuidString,
            itemReferences: [idC.uuidString, idA.uuidString],
            text: "Add FPS telemetry overlay with frame pacing histogram",
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        precondition(merged["ok"] as? Bool == true)
        precondition(tab.queued.count == 2)
        precondition(tab.queued[0].id == idA, "Merged prompt lands at earliest merged item's position")
        precondition(tab.queued[0].text == "Add FPS telemetry overlay with frame pacing histogram")
        precondition(tab.queued[1].id == idB)

        // Reorder: move #2 (idB) to front.
        _ = try QueueManagementService.reorder(
            tabReference: tab.id.uuidString,
            frontReference: idB.uuidString,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        precondition(tab.queued.map(\.id) == [idB, idA])

        // Persist and reload from RunJournal to verify edit, merge, and reorder all survive restart!
        try await tab.flushJournal()
        let reloaded = ChatSession(id: tab.id, copilotBackend: QueueRestartTestBackend())
        precondition(reloaded.queued.map(\.id) == [idB, idA],
                     "Reordered and merged queue must survive restart: \(reloaded.queued.map(\.text))")
        precondition(reloaded.queued[0].text == "Fix audio underrun when resuming from pause")
        precondition(reloaded.queued[1].text == "Add FPS telemetry overlay with frame pacing histogram")

        // Now verify queued Home handoffs: edit and merge by handoff ID, preserving header & Depends on.
        let handoffPrompt1 = try CantripHomeHandoffBrief(
            goal: "Optimize texture upload ring buffer",
            context: ["Uploads stall at 4K"],
            constraints: ["Keep memory under 3 GB"],
            doneWhen: "Upload frame time < 2 ms",
            dependsOn: "Shader cache fix finishes"
        ).composed(origin: .home(request: "optimize uploads"))
        let handoffPrompt2 = try CantripHomeHandoffBrief(
            goal: "Reuse staging buffers across frames",
            context: ["Pairs with upload ring buffer"],
            constraints: ["No per-frame allocations"],
            doneWhen: "Zero staging allocations in steady state",
            dependsOn: nil
        ).composed(origin: .home(request: "reuse staging buffers"))

        let d1 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Optimize texture uploads", prompt: handoffPrompt1)
        )
        let d2 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Reuse staging buffers", prompt: handoffPrompt2)
        )
        var homeMsg = ChatMessage(role: .assistant, text: "Queued both upload optimizations.")
        homeMsg.delegations = [d1, d2]
        manager.homeSession.messages.append(homeMsg)
        precondition(d1.status == .queued && d2.status == .queued)
        precondition(d1.queueItemID != nil && d2.queueItemID != nil)

        // Edit d2 by its HANDOFF ID (not queue item ID) and verify delegation stays `.queued` with updated text.
        _ = try QueueManagementService.edit(
            tabReference: tab.id.uuidString,
            itemReference: d2.id.uuidString,
            text: handoffPrompt2 + "\n\nExtra: profile with Metal capture.",
            summary: "Reuse staging buffers + profile",
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        let updatedD2 = CantripHomeDelegations.shared.allHandoffs.first { $0.id == d2.id }
        precondition(updatedD2?.status == .queued, "Edited handoff must remain queued, not cancelled")
        precondition(updatedD2?.summary == "Reuse staging buffers + profile")
        precondition(updatedD2?.prompt.contains("profile with Metal capture") == true)

        // Merge d1 and d2 by handoff IDs with custom consolidated prompt — header & Depends on must be preserved!
        let handoffMerge = try QueueManagementService.merge(
            tabReference: tab.id.uuidString,
            itemReferences: [d1.id.uuidString, d2.id.uuidString],
            text: "Goal: Optimize texture upload ring buffer and reuse staging buffers in one pass.",
            summary: "Upload ring buffer + staging reuse",
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        precondition(handoffMerge["handoffID"] as? String == d1.id.uuidString)
        let mergedPromptText = tab.queued.first { $0.id == d1.queueItemID }?.text ?? ""
        precondition(mergedPromptText.hasPrefix("(Handed off by Cantrip Home"),
                     "Merged handoff prompt must preserve Home handoff header")
        precondition(mergedPromptText.contains("Depends on: Shader cache fix finishes"),
                     "Merged handoff prompt must preserve Depends on metadata")
        let syncedPrimary = CantripHomeDelegations.shared.allHandoffs.first { $0.id == d1.id }
        let syncedAbsorbed = CantripHomeDelegations.shared.allHandoffs.first { $0.id == d2.id }
        precondition(syncedPrimary?.status == .queued
                     && syncedPrimary?.summary == "Upload ring buffer + staging reuse"
                     && syncedPrimary?.mergedFromIDs == [d2.id])
        precondition(syncedAbsorbed?.status == .cancelled && syncedAbsorbed?.mergedIntoID == d1.id)

        // Verify unauthorized project tab cannot mutate another tab's queue.
        let otherTab = ChatSession(copilotBackend: QueueRestartTestBackend())
        try manager.addTab(otherTab, inSection: nil)
        var deniedOtherTab = false
        do {
            _ = try QueueManagementService.edit(
                tabReference: tab.id.uuidString,
                itemReference: idA.uuidString,
                text: "hijack",
                from: otherTab.id,
                manager: manager
            )
        } catch let error as QueueManagementError {
            deniedOtherTab = error.status == 403
        }
        precondition(deniedOtherTab, "An unrelated project tab must not mutate another tab's queue")
    }

    @MainActor
    private static func testRemoteQueueHTTPEndpoints() async throws {
        let manager = SessionManager()
        let backend = QueueRestartTestBackend()
        let tab = ChatSession(copilotBackend: backend)
        try tab.updateTab(name: "RemoteQueueTab")
        try manager.addTab(tab, inSection: nil)

        tab.submitRemote("Active remote task", mode: .queue)
        try await waitForJournalTest { backend.requests.count == 1 && tab.isStreaming }
        tab.submitRemote("Remote item 1", mode: .queue)
        tab.submitRemote("Remote item 2", mode: .queue)
        tab.submitRemote("Remote item 3", mode: .queue)
        let id1 = tab.queued[0].id
        let id2 = tab.queued[1].id
        let id3 = tab.queued[2].id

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

        func call(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: path, relativeTo: base)!)
            req.httpMethod = method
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

        // PATCH /queue/{id} edits prompt in place and returns capability flags.
        let (editStatus, editResp) = try await call("PATCH", "/api/v1/sessions/\(tab.id.uuidString)/queue/\(id2.uuidString)",
                                                    body: ["text": "Remote item 2 edited"])
        precondition(editStatus == 200)
        let editSession = editResp["session"] as? [String: Any]
        precondition(editSession?["supportsQueueEdit"] as? Bool == true
                     && editSession?["supportsQueueMerge"] as? Bool == true
                     && editSession?["supportsQueueReorder"] as? Bool == true)
        precondition(tab.queued[1].text == "Remote item 2 edited")

        // POST /queue/reorder reorders queue durably.
        let (reorderStatus, _) = try await call("POST", "/api/v1/sessions/\(tab.id.uuidString)/queue/reorder",
                                                body: ["ids": [id3.uuidString, id1.uuidString, id2.uuidString]])
        precondition(reorderStatus == 200 && tab.queued.map(\.id) == [id3, id1, id2])

        // POST /queue/merge merges two items at the earliest position.
        let (mergeStatus, mergeResp) = try await call("POST", "/api/v1/sessions/\(tab.id.uuidString)/queue/merge",
                                              body: ["ids": [id3.uuidString, id2.uuidString], "text": "Merged 3 and 2"])
        precondition(mergeStatus == 200 && tab.queued.count == 2
                     && tab.queued[0].id == id3 && tab.queued[0].text == "Merged 3 and 2"
                     && tab.queued[1].id == id1)
        let mergeSession = mergeResp["session"] as? [String: Any]
        precondition(mergeSession?["supportsQueuePauseControl"] as? Bool == true,
                     "Session snapshot must advertise supportsQueuePauseControl")
        precondition((mergeSession?["currentTaskSummary"] as? String)?.contains("Active remote task") == true,
                     "Session snapshot must expose currentTaskSummary while streaming")

        // POST /pauseQueue pauses queue draining without stopping the active streaming turn.
        let (pauseStatus, pauseResp) = try await call("POST", "/api/v1/sessions/\(tab.id.uuidString)/pauseQueue")
        precondition(pauseStatus == 200)
        precondition(tab.queuePaused == true && tab.isStreaming == true,
                     "pauseQueue must pause the queue while keeping the active turn streaming")
        let pauseSession = pauseResp["session"] as? [String: Any]
        precondition(pauseSession?["queuePaused"] as? Bool == true)

        // POST /resumeQueue clears queuePaused cleanly.
        let (resumeStatus, resumeResp) = try await call("POST", "/api/v1/sessions/\(tab.id.uuidString)/resumeQueue")
        precondition(resumeStatus == 200 && tab.queuePaused == false)
        let resumeSession = resumeResp["session"] as? [String: Any]
        precondition(resumeSession?["queuePaused"] as? Bool == false)

        // Handoff prompt with Depends on surfaces structured dependsOn in snapshot.
        let handoffWithDep = """
        (Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)

        Goal: Ship queue UI improvements

        Depends on: Wait for release build to finish
        """
        tab.submitRemote(handoffWithDep, mode: .queue)
        let (snapStatus, snapResp) = try await call("GET", "/api/v1/sessions/\(tab.id.uuidString)")
        precondition(snapStatus == 200)
        let snapSession = snapResp["session"] as? [String: Any]
        let snapQueued = snapSession?["queued"] as? [[String: Any]] ?? []
        let lastQueued = snapQueued.last
        precondition((lastQueued?["dependsOn"] as? [String]) == ["Wait for release build to finish"],
                     "Queued handoff snapshot must extract structured dependsOn: \(String(describing: lastQueued?["dependsOn"]))")
    }

    @MainActor
    private static func testHomeQueueAndRestartProtocolBlocksAndCLI() async throws {
        let manager = SessionManager()
        CantripHomeDelegations.shared.attach(manager: manager)
        GracefulRestartCoordinator.shared.attachForTesting(manager: manager)
        GracefulRestartCoordinator.shared.policyProvider = { AgentPolicyDocument(rules: []) }
        GracefulRestartCoordinator.shared.replyGraceDelay = 0
        var relaunchCount = 0
        GracefulRestartCoordinator.shared.relaunchHandler = { _ in relaunchCount += 1 }

        // Home protocol instructions must clearly document queue management and graceful restart.
        let homeProtocol = manager.homeSession.cantripHomeChatProtocol
        precondition(homeProtocol.contains("queue list")
                     && homeProtocol.contains("queue edit")
                     && homeProtocol.contains("queue merge")
                     && homeProtocol.contains("queue reorder")
                     && homeProtocol.contains("cantrip-queue")
                     && homeProtocol.contains("cantrip-restart")
                     && homeProtocol.contains("restart [--when-idle | --now]"),
                     "Home system instructions must document queue management and graceful restart")

        let tabBackend = QueueRestartTestBackend()
        let tab = ChatSession(copilotBackend: tabBackend)
        try tab.updateTab(name: "AudioApp")
        try manager.addTab(tab, inSection: nil)
        tab.submitRemote("Active audio task", mode: .queue)
        try await waitForJournalTest { tab.isStreaming }
        tab.submitRemote("Item one", mode: .queue)
        tab.submitRemote("Item two", mode: .queue)
        let firstID = tab.queued[0].id
        let secondID = tab.queued[1].id

        // HostControl CLI socket dispatch for `queue list`, `queue reorder`, `queue merge`, `restart status`.
        let control = HostControl(manager: manager)
        let listed = control.handle(["command": "queue", "action": "list", "tab": tab.id.uuidString, "from": ChatSession.cantripHomeID.uuidString])
        precondition((listed["text"] as? String)?.contains(firstID.uuidString) == true)

        let reordered = control.handle([
            "command": "queue", "action": "reorder", "tab": tab.id.uuidString,
            "order": [secondID.uuidString, firstID.uuidString],
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        precondition(reordered["ok"] as? Bool == true && tab.queued.map(\.id) == [secondID, firstID])

        // Test `cantrip-queue` fenced block extraction & execution in Home.
        let blockPayload = """
        {"action":"merge","tabID":"\(tab.id.uuidString)","itemIDs":["\(secondID.uuidString)","\(firstID.uuidString)"],"text":"Combined item two and one"}
        """
        let queueNotice = try CantripHomeQueueBlocks.apply(blockPayload, allowed: true, from: ChatSession.cantripHomeID, manager: manager)
        precondition(queueNotice.contains("Merged 2 queued items"))
        precondition(tab.queued.count == 1 && tab.queued[0].text == "Combined item two and one")

        // Live POSIX Unix-socket CLIServer round-trip (verifies 0600 socket, getpeereid + LOCAL_PEERPID).
        let sockControl = HostControl(manager: manager)
        CLIServer.shared.controlHandler = { sockControl.handle($0) }
        CLIServer.shared.start()
        try await waitForJournalTest {
            ((try? FileManager.default.attributesOfItem(atPath: CLIServer.socketPath))?[.posixPermissions] as? NSNumber)?.intValue == 0o600
        }
        let sockStatus = try await Task.detached {
            try CantripCLI.request(["command": "restart", "action": "status"])
        }.value
        precondition(sockStatus["pending"] is Bool, "Live POSIX CLIServer must answer restart status over cantrip.sock")
        let sockQueue = try await Task.detached {
            try CantripCLI.request(["command": "queue", "action": "list", "tab": tab.id.uuidString])
        }.value
        precondition((sockQueue["tab"] as? [String: Any])?["tabID"] as? String == tab.id.uuidString,
                     "Live POSIX CLIServer must answer queue list over cantrip.sock")

        // Test `cantrip-restart` block while Home is streaming: must arm and wait for Home turn finish!
        let homeBackend = QueueRestartTestBackend()
        let homeSession = ChatSession(id: ChatSession.cantripHomeID, copilotBackend: homeBackend)
        let manager2 = SessionManager(homeSession: homeSession)
        GracefulRestartCoordinator.shared.attachForTesting(manager: manager2)
        GracefulRestartCoordinator.shared.policyProvider = { AgentPolicyDocument(rules: []) }
        GracefulRestartCoordinator.shared.replyGraceDelay = 0
        GracefulRestartCoordinator.shared.relaunchHandler = { _ in relaunchCount += 1 }

        homeSession.submitRemote("Please restart Cantrip gracefully now.", mode: .queue)
        try await waitForJournalTest { homeBackend.requests.count == 1 && homeSession.isStreaming }
        let restartReply = """
        Restarting Cantrip gracefully now — active tabs will be checkpointed first.

        ```cantrip-restart
        {"mode":"now","reason":"User asked Home to restart gracefully"}
        ```
        """
        homeBackend.sink?(.textDelta(restartReply))
        homeBackend.sink?(.done)
        try await waitForJournalTest { !homeSession.isStreaming && relaunchCount == 1 }
        precondition(relaunchCount == 1, "Graceful restart block must run cleanly once Home's reply finishes")
        let savedHomeReply = homeSession.messages.last(where: { $0.role == .assistant })?.text ?? ""
        precondition(savedHomeReply.contains("Restarting Cantrip gracefully now")
                     && !savedHomeReply.contains("```cantrip-restart"),
                     "Home's reply must be saved with the protocol block stripped before restart")
    }

    @MainActor
    private static func testGracefulRestartGuardrailsAndQuietWindows() async throws {
        // 1. Abrupt kill blocks must remain strictly enforced — including through env/timeout/arch wrappers!
        let env = CantripHomeActionPolicy.Environment(
            home: "/Users/test", workdir: "/tmp", temporaryRoots: ["/tmp"],
            protectedRoot: "/Users/test/Home", artifactRoot: "/Users/test/Home/artifacts",
            cacheRoot: "/Users/test/.cache/Cantrip", cantripPIDs: [4242]
        )
        for cmd in [
            "kill -9 4242",
            "pkill Cantrip",
            "killall Cantrip",
            "cantrip daemon stop",
            "cantrip daemon restart",
            "env -u CANTRIP_TAB_ID cantrip daemon stop",
            "timeout 5 cantrip daemon restart",
            "arch -arm64 cantrip daemon stop",
        ] {
            let decision = CantripHomeActionPolicy.evaluate(
                CantripHomeActionRequest(kind: .shell, command: cmd, cwd: "/tmp"),
                mode: .attended, environment: env
            )
            precondition(decision.verdict == .deny, "Hard block must deny `\(cmd)` (got \(decision.verdict))")
        }
        // Unattended Home run cannot call `cantrip restart` — even when spoofing `--reason status` or wrapping with `env -u`!
        for cmd in [
            "cantrip restart --now",
            "cantrip restart --now --reason status",
            "cantrip restart --when-idle --reason cancel",
            "env -u CANTRIP_TAB_ID cantrip restart --now",
        ] {
            let unattendedRestart = CantripHomeActionPolicy.evaluate(
                CantripHomeActionRequest(kind: .shell, command: cmd, cwd: "/tmp"),
                mode: .unattended, environment: env
            )
            precondition(unattendedRestart.verdict == .deny, "Unattended runs must be denied from calling `\(cmd)`")
        }
        // Attended Home chat IS allowed through CantripHomeActionPolicy to invoke `cantrip restart` (subject to AgentPolicy).
        let attendedRestart = CantripHomeActionPolicy.evaluate(
            CantripHomeActionRequest(kind: .shell, command: "cantrip restart --when-idle", cwd: "/tmp"),
            mode: .attended, environment: env
        )
        precondition(attendedRestart.verdict == .allow, "Attended Home must be able to invoke `cantrip restart`")

        // Fast voice rejects queue/restart commands across all voice modes (prevents Familiar/Private voice coding-tab leaks).
        precondition(!DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip queue list"))
        precondition(!DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip restart status --json"))
        precondition(!DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip queue edit ABCD 1234 --text hi"))
        precondition(!DuplexVoiceToolPolicy.isAllowedVoiceShellCommand("cantrip restart --now"))

        // Kernel peer-PID caller resolution: child spoofing CANTRIP_TAB_ID or stripping it cannot impersonate Home or terminal.
        let realTabID = UUID()
        let spoofedCaller = CLIServer.resolveVerifiedCaller(
            peerPID: 300,
            hostPID: 100,
            parentPID: { pid in pid == 300 ? 200 : (pid == 200 ? 100 : 1) },
            tabIDForPID: { pid in
                if pid == 300 { return ChatSession.cantripHomeID.uuidString }
                if pid == 200 { return realTabID.uuidString }
                return nil
            }
        )
        precondition(spoofedCaller == .tab(realTabID), "Outermost ancestor tab ID must override child-shell spoofing")
        let strippedDescendant = CLIServer.resolveVerifiedCaller(
            peerPID: 300,
            hostPID: 100,
            parentPID: { pid in pid == 300 ? 100 : 1 },
            tabIDForPID: { _ in nil }
        )
        precondition(strippedDescendant == .unverified, "Host descendant without verifiable tab ID must fail closed")
        let externalTerminal = CLIServer.resolveVerifiedCaller(
            peerPID: 500,
            hostPID: 100,
            parentPID: { _ in 1 },
            tabIDForPID: { _ in nil }
        )
        precondition(externalTerminal == .terminal, "External terminal outside Cantrip process tree resolves as terminal")

        // Fail-closed caller parsing rejects empty/malformed/unverified caller fields.
        let control = HostControl(manager: SessionManager())
        let badFromEmpty = control.handle(["command": "restart", "action": "request", "mode": "now", "from": ""])
        precondition(badFromEmpty["error"] is String, "Empty string `from` must fail closed, never act as terminal")
        let badFromUnverified = control.handle(["command": "queue", "action": "list", "_verifiedCaller": "unverified"])
        precondition(badFromUnverified["error"] is String, "Unverified socket caller must fail closed")

        // Personal Agents firewall: Familiar calling unscoped `queue list` sees zero coding project tabs.
        let fwManager = SessionManager()
        let codingTab = ChatSession(copilotBackend: QueueRestartTestBackend())
        try codingTab.updateTab(name: "SecretProject")
        try fwManager.addTab(codingTab, inSection: nil)
        codingTab.submitRemote("Active coding turn", mode: .queue)
        try await waitForJournalTest { codingTab.isStreaming }
        codingTab.submitRemote("Queued coding prompt", mode: .queue)
        let familiarList = try QueueManagementService.list(tabReference: nil, from: ChatSession.familiarID, full: true, manager: fwManager)
        let familiarText = familiarList["text"] as? String ?? ""
        precondition(!familiarText.contains("SecretProject") && !familiarText.contains("Queued coding prompt"),
                     "Familiar must never see coding project tabs in unscoped queue list")
        codingTab.cancel(keepQueue: false)

        // 2. AgentPolicy quiet-window enforcement (both .deny and .ask rules, plus --reason status regex check):
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let quietTime = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 4, minute: 30))!
        let outsideQuiet = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 11, minute: 0))!
        let quietRule = AgentPolicyRule(
            id: "quiet-window-no-restart",
            effect: .deny,
            reason: "No Cantrip restarts during 02:00-06:00 quiet window.",
            commands: ["@cantrip-restart"],
            hours: ["02:00-06:00"]
        )
        // Verify `@cantrip-restart` catches `cantrip restart --now --reason status` too.
        var policyCtx = AgentPolicyContext.current(workdir: "/tmp")
        policyCtx.now = quietTime
        policyCtx.calendar = calendar
        let reasonShiftHit = AgentPolicyDocument(rules: [quietRule]).evaluate(
            CantripHomeActionRequest(kind: .shell, command: "cantrip restart --now --reason status", cwd: "/tmp"),
            context: policyCtx
        )
        precondition(reasonShiftHit.verdict == .deny, "@cantrip-restart must catch `--reason status` shift attempts")
        let manager = SessionManager()
        // Clear any queued work restored from earlier subtests in the same test home so we control busy state explicitly.
        for session in manager.managedSessions {
            session.cancel(keepQueue: false)
        }
        let busyBackend = QueueRestartTestBackend()
        let busyTab = ChatSession(copilotBackend: busyBackend)
        try busyTab.updateTab(name: "ActiveBuildTab")
        try manager.addTab(busyTab, inSection: nil)

        let coordinator = GracefulRestartCoordinator.shared
        coordinator.attachForTesting(manager: manager)
        coordinator.calendar = calendar
        coordinator.clock = { quietTime }
        coordinator.policyProvider = { AgentPolicyDocument(rules: [quietRule]) }
        coordinator.homeJobsProvider = { 0 }
        coordinator.replyGraceDelay = 0
        var relaunched = 0
        coordinator.relaunchHandler = { _ in relaunched += 1 }

        // During quiet window: `--now` MUST be refused!
        var refusedNow = false
        do {
            _ = try coordinator.request(mode: .now, reason: "Test during quiet window", from: ChatSession.cantripHomeID)
        } catch let error as GracefulRestartError {
            refusedNow = error.status == 403 && error.message.contains("quiet-window-no-restart")
        }
        precondition(refusedNow, "Graceful restart --now must refuse during an active quiet-window deny rule")
        precondition(relaunched == 0)

        // Start a turn on busyTab so we verify both quiet-window AND busy-tab holds.
        busyTab.submitRemote("Long compilation", mode: .queue)
        try await waitForJournalTest { busyBackend.requests.count == 1 && busyTab.isStreaming }

        // During quiet window: `--when-idle` arms as deferred and waits until quiet window clears!
        let armed = try coordinator.request(mode: .whenIdle, reason: "Wait for quiet window", from: ChatSession.cantripHomeID)
        precondition(armed["state"] as? String == "armed" && armed["waitingOnQuietWindowRule"] as? String == "quiet-window-no-restart")
        precondition(!coordinator.evaluatePending() && relaunched == 0, "Must not restart while quiet window is active")

        // Leave quiet window while busyTab is still streaming: MUST remain held until busyTab finishes!
        coordinator.clock = { outsideQuiet }
        precondition(!coordinator.evaluatePending() && relaunched == 0, "Must wait for busyTab to finish in when-idle mode")

        // Once busyTab finishes cleanly, evaluatePending fires cleanly!
        busyBackend.sink?(.done)
        try await waitForJournalTest { !busyTab.isStreaming }
        precondition(coordinator.evaluatePending() && relaunched == 1,
                     "Deferred graceful restart should execute once quiet window ends and tabs are idle")

        // `.ask` quiet-window rule also refuses Home `--now` and defers `--when-idle`.
        coordinator.resetForTesting()
        let askQuietRule = AgentPolicyRule(
            id: "quiet-window-ask",
            effect: .ask,
            reason: "Ask before restarting during quiet hours.",
            commands: ["@cantrip-restart"],
            hours: ["02:00-06:00"]
        )
        coordinator.policyProvider = { AgentPolicyDocument(rules: [askQuietRule]) }
        coordinator.clock = { quietTime }
        var refusedAskNow = false
        do {
            _ = try coordinator.request(mode: .now, reason: "Ask quiet test", from: ChatSession.cantripHomeID)
        } catch let error as GracefulRestartError {
            refusedAskNow = error.status == 403 && error.message.contains("quiet-window-ask")
        }
        precondition(refusedAskNow, "Home --now must not silently bypass an active .ask quiet-window rule")
        let armedAsk = try coordinator.request(mode: .whenIdle, reason: "Defer ask quiet", from: ChatSession.cantripHomeID)
        precondition(armedAsk["state"] as? String == "armed" && armedAsk["waitingOnQuietWindowRule"] as? String == "quiet-window-ask")
        precondition(!coordinator.evaluatePending() && relaunched == 1)
        coordinator.clock = { outsideQuiet }
        precondition(coordinator.evaluatePending() && relaunched == 2)

        // Non-Home project tab is refused by GracefulRestartCoordinator.
        coordinator.resetForTesting()
        var refusedProjectTab = false
        do {
            _ = try coordinator.request(mode: .whenIdle, reason: "Unauthorized", from: manager.active.id)
        } catch let error as GracefulRestartError {
            refusedProjectTab = error.status == 403
        }
        precondition(refusedProjectTab, "Project tabs must be refused from initiating graceful restart")
    }

    @MainActor
    private static func testPostRestartResumesInterruptedTurnBeforeQueue() async throws {
        let manager = SessionManager()
        let liveBackend = QueueRestartTestBackend()
        // Simulate a backend whose dying subprocess emits a spurious `.done` on shutdown
        // (matching ClaudeCodeBackend's old SIGTERM bug!) to verify shutdown checkpointing ignores it.
        liveBackend.emitOnShutdown = .done
        let gameTab = ChatSession(copilotBackend: liveBackend)
        try gameTab.updateTab(name: "GameEngine")
        try manager.addTab(gameTab, inSection: nil)

        // Start an active turn with partial output and a completed tool step, plus 2 queued items.
        gameTab.submitRemote("Investigate GPU command buffer stall in GameEngine", mode: .queue)
        try await waitForJournalTest { liveBackend.requests.count == 1 && gameTab.isStreaming }
        var step = ToolActivityFactory.start(id: "gpu-step-1", toolName: "bash", arguments: ["command": "inspect_trace"])
        step.state = .succeeded
        liveBackend.sink?(.activity(step))
        liveBackend.sink?(.textDelta("Captured frame trace and found stalled fence."))
        gameTab.submitRemote("Queued item 1: update HUD scaling", mode: .queue)
        gameTab.submitRemote("Queued item 2: clean up shader warnings", mode: .queue)
        precondition(gameTab.queued.map(\.text) == [
            "Queued item 1: update HUD scaling",
            "Queued item 2: clean up shader warnings",
        ])

        // Perform graceful restart checkpoint (must preserve active run as non-terminal and non-failed!).
        let coordinator = GracefulRestartCoordinator.shared
        coordinator.attachForTesting(manager: manager)
        let tempReceipt = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-graceful-receipt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempReceipt) }
        coordinator.receiptURL = tempReceipt
        let summary = coordinator.performCheckpoint(mode: .now, reason: "Test graceful restart")
        precondition(summary.checkpointedTabIDs.contains(gameTab.id),
                     "Active GameEngine tab must be recorded in graceful restart checkpoint")
        precondition(summary.queuedItemCount >= 2)
        precondition(liveBackend.shutdownTerminations == 1, "Backend must be shut down cleanly via terminateProcessForShutdown")
        precondition(coordinator.readLastCheckpoint()?.checkpointedTabIDs == summary.checkpointedTabIDs)
        let receiptPerms = (try FileManager.default.attributesOfItem(atPath: tempReceipt.path)[.posixPermissions] as? NSNumber)?.intValue
        precondition(receiptPerms == 0o600, "Graceful restart receipt must be owner-only (0600)")

        // Simulate fresh process startup after restart!
        let restoredBackend = QueueRestartTestBackend()
        let restored = ChatSession(id: gameTab.id, copilotBackend: restoredBackend)
        precondition(restored.hasRestoredInterruptedRun && restored.awaitsLaunchResume,
                     "Checkpointed run must restore as awaiting launch resume")
        precondition(restored.queued.map(\.text) == [
            "Queued item 1: update HUD scaling",
            "Queued item 2: clean up shader warnings",
        ])

        // REGRESSION GUARD: BEFORE continueAfterLaunch() runs (simulating HomeUpcoming.tick()
        // waking a waiter or delivering a scheduled step, or drainQueue() firing on launch):
        // NONE of these may skip the interrupted run or dequeue Queued item 1!
        restored.drainQueue()
        precondition(restoredBackend.requests.isEmpty,
                     "drainQueue() before continueAfterLaunch() MUST NOT dequeue item #1 ahead of interrupted run")

        let notice = WaitNotice(
            waitID: UUID(),
            title: "Background build",
            ended: "process 99 exited with status 0",
            files: []
        )
        restored.receiveWaitNotice("Waiter finished during startup", notice: notice)
        precondition(restoredBackend.requests.isEmpty,
                     "A waiter notice arriving during startup MUST queue behind the interrupted run, never supersede it")
        precondition(restored.queued.count == 3 && restored.queued.last?.text == "Waiter finished during startup")

        // Send now while awaitsLaunchResume is true must also protect the interrupted run.
        let sendNowBlocked = restored.sendQueuedNow(id: restored.queued[0].id)
        precondition(sendNowBlocked != nil && restoredBackend.requests.isEmpty,
                     "sendQueuedNow must not jump ahead while interrupted run awaits launch resume")

        // Remove the extra waiter notice so we verify exact 1-by-1 order without invoking external router CLI.
        restored.removeQueued(at: 2)
        restored.removeQueued(at: 1) // keep 1 queued item for deterministic single-item dequeue after resume
        precondition(restored.queued.map(\.text) == ["Queued item 1: update HUD scaling"])

        // Now launch recovery runs!
        restored.continueAfterLaunch(after: 0)
        try await waitForJournalTest { restoredBackend.requests.count == 1 }
        precondition(
            restoredBackend.requests[0].prompt.contains("Investigate GPU command buffer stall in GameEngine")
                && restoredBackend.requests[0].prompt.contains("interrupted mid-run"),
            "FIRST turn after restart MUST resume the interrupted GameEngine prompt, got: \(restoredBackend.requests[0].prompt.prefix(200))"
        )
        precondition(restored.queued.map(\.text) == ["Queued item 1: update HUD scaling"],
                     "Queued item #1 must still wait while the interrupted turn resumes")

        // Only AFTER the resumed turn finishes does Queued item #1 start!
        restoredBackend.sink?(.textDelta("Finished fixing the GPU fence stall."))
        restoredBackend.sink?(.done)
        try await waitForJournalTest { restoredBackend.requests.count == 2 }
        precondition(
            restoredBackend.requests[1].prompt.contains("Queued item 1: update HUD scaling"),
            "Queued item #1 must run AFTER the resumed turn finishes, got: \(restoredBackend.requests[1].prompt.prefix(200))"
        )
        restoredBackend.sink?(.done)
        try await waitForJournalTest { !restored.isStreaming && restored.queued.isEmpty }

        // User-cancelled run before restart must NOT resume; its queued item runs cleanly.
        let cancelBackend = QueueRestartTestBackend()
        let cancelledTab = ChatSession(copilotBackend: cancelBackend)
        cancelledTab.submitRemote("Cancelled task", mode: .queue)
        try await waitForJournalTest { cancelBackend.requests.count == 1 }
        cancelledTab.submitRemote("Queued after cancel", mode: .queue)
        cancelledTab.cancel(keepQueue: true)
        try await cancelledTab.flushJournal()

        let afterCancelBackend = QueueRestartTestBackend()
        let restoredAfterCancel = ChatSession(id: cancelledTab.id, copilotBackend: afterCancelBackend)
        precondition(!restoredAfterCancel.hasRestoredInterruptedRun && !restoredAfterCancel.awaitsLaunchResume)
        restoredAfterCancel.continueAfterLaunch(after: 0)
        try await waitForJournalTest { afterCancelBackend.requests.count == 1 }
        precondition(afterCancelBackend.requests[0].prompt.contains("Queued after cancel"),
                     "User-cancelled task must not auto-resume; queued item runs cleanly")
        afterCancelBackend.sink?(.done)
        try await waitForJournalTest { !restoredAfterCancel.isStreaming }

        // Failed run before restart must NOT auto-resume AND drainQueue() must NOT silently skip it!
        let failBackend = QueueRestartTestBackend()
        let failedTab = ChatSession(copilotBackend: failBackend)
        failedTab.submitRemote("Broken task", mode: .queue)
        try await waitForJournalTest { failBackend.requests.count == 1 }
        failedTab.submitRemote("Queued after failure", mode: .queue)
        failBackend.sink?(.failure("Compilation failed unexpectedly"))
        try await waitForJournalTest { !failedTab.isStreaming && failedTab.canResume }
        try await failedTab.flushJournal()

        let afterFailBackend = QueueRestartTestBackend()
        let restoredAfterFail = ChatSession(id: failedTab.id, copilotBackend: afterFailBackend)
        precondition(restoredAfterFail.hasRestoredInterruptedRun && !restoredAfterFail.awaitsLaunchResume)
        restoredAfterFail.drainQueue()
        restoredAfterFail.continueAfterLaunch(after: 0)
        try await Task.sleep(nanoseconds: 150_000_000)
        precondition(afterFailBackend.requests.isEmpty && restoredAfterFail.queued.map(\.text) == ["Queued after failure"],
                     "A failed run must stay paused for Continue without duplicating or letting the queue silently jump ahead")
    }
}
