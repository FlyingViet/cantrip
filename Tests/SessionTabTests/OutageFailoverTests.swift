import Foundation

private final class OutageFixtureBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?
    var onSend: ((BackendRequest, @escaping (BackendEvent) -> Void) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
        onSend?(request, onEvent)
    }

    func cancel() {}
    func reset() {}
}

private final class OutageOneShotRunner: OneShotRunning, @unchecked Sendable {
    var calls: [OneShotTarget] = []
    var behavior: (OneShotTarget) throws -> OneShotResult = { OneShotResult(text: "ok", model: $0.model) }

    func run(_ prompt: OneShotPrompt, on target: OneShotTarget, timeout: TimeInterval) async throws -> OneShotResult {
        calls.append(target)
        return try behavior(target)
    }
}

extension SessionTabTests {
    /// Deterministic regression suite verifying automatic ordered failover across configured
    /// fallback models & subscriptions during provider outages (5xx, model unavailable, CLI crash,
    /// timeouts/hung streams, auth failures, rate limits, all-down reporting, and cooldown recovery)
    /// across tabs, Cantrip Home, background Home tasks, Specialist Agents, TabAskChild, and :11439.
    @MainActor
    static func testOutageFailover() async throws {
        // 1. Failover classifier accuracy
        precondition(BackendFailoverClassifier.classify(errorText: #"Model "gemini-4-neon" is not available"#)
                     == .modelUnavailable(reason: #"Model "gemini-4-neon" is not available"#))
        precondition(BackendFailoverClassifier.classify(errorText: "HTTP 503 Service Unavailable")
                     == .providerOutage(reason: "HTTP 503 Service Unavailable"))
        precondition(BackendFailoverClassifier.classify(errorText: "502 Bad Gateway from upstream")
                     == .providerOutage(reason: "502 Bad Gateway from upstream"))
        precondition(BackendFailoverClassifier.classify(errorText: "No response for 10 minutes — request cancelled.")
                     == .providerOutage(reason: "No response for 10 minutes — request cancelled."))
        precondition(BackendFailoverClassifier.classify(errorText: "Codex stopped unexpectedly (status 1).")
                     == .providerOutage(reason: "Codex stopped unexpectedly (status 1)."))
        precondition(BackendFailoverClassifier.classify(errorText: "TypeError: fetch failed", isOnline: true)
                     == .providerOutage(reason: "TypeError: fetch failed"))
        precondition(BackendFailoverClassifier.classify(errorText: "TypeError: fetch failed", isOnline: false)
                     == .nonFailover, "local offline state must wait for network, not burn cloud fallbacks")
        precondition(BackendFailoverClassifier.classify(errorText: "Context limit reached · /compact or /clear")
                     == .nonFailover)
        precondition(BackendFailoverClassifier.classify(errorText: "Private Local: HTTP 500. No cloud fallback is available.")
                     == .nonFailover)
        precondition(BackendFailoverClassifier.classify(errorText: "Model requested tool use, but \"Act on my behalf\" is off.")
                     == .nonFailover)
        precondition(BackendFailoverClassifier.classify(errorText: "You have exceeded your premium request allowance.")
                     == .usageLimit(nil))
        precondition(BackendFailoverClassifier.classify(errorText: "Your account has reached its usage limit.")
                     == .usageLimit(nil), "phrasing with 'reached its usage limit' must still classify as usageLimit")
        precondition(BackendFailoverClassifier.shortReason("Error with Bearer eyJhbGciOiJIUzI1NiJ9.secret.token").contains("[redacted]"),
                     "shortReason must scrub bearer tokens before surfacing in API snapshots")
        precondition(BackendFailoverClassifier.isUpstreamSessionError(
            errorType: "model", errorCode: "model_not_available", statusCode: 404,
            message: #"Model "gemini-4-neon" is not available"#
        ))
        precondition(BackendFailoverClassifier.isUpstreamSessionError(
            errorType: "server", errorCode: nil, statusCode: 503, message: "Service unavailable"
        ))

        // 2. Outage tracker: model-specific outage, 2-model escalation, expiry, and recovery
        let tracker = BackendLimitTracker()
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        tracker.markOutage(.antigravity, model: "claude-opus-5-5-high", modelSpecific: true,
                           reason: "Model unavailable", cooldown: 300, now: t0)
        precondition(tracker.outageState(.antigravity, model: "claude-opus-5-5-high", now: t0) != nil)
        precondition(tracker.outageState(.antigravity, model: "gemini-4-neon-xhigh", now: t0) == nil,
                     "single model outage leaves other models on the same backend usable")
        precondition(tracker.limitedUntil(.antigravity, model: "claude-opus-5-5-high", now: t0) == nil,
                     "outage does not masquerade as a usage limit")
        // Second distinct model failing on the same backend escalates to whole-backend outage.
        tracker.markOutage(.antigravity, model: "gemini-4-neon-xhigh", modelSpecific: true,
                           reason: "Model unavailable", cooldown: 300, now: t0)
        precondition(tracker.outageState(.antigravity, now: t0) != nil,
                     "2 distinct model outages on one backend escalate to whole-backend outage")
        precondition(tracker.outageState(.antigravity, now: t0.addingTimeInterval(301)) == nil,
                     "outage expires automatically after cooldown")
        tracker.markOutage(.copilot, reason: "HTTP 503", cooldown: 300, now: t0)
        tracker.clearOutage(.copilot)
        precondition(tracker.outageState(.copilot, now: t0) == nil, "success clears outage immediately")

        // Save/restore shared settings & timings
        let settings = AppSettings.shared
        let saved = (
            settings.backend,
            settings.limitFallbackEntries,
            settings.limitFallbackModels,
            settings.memoryEnabled,
            settings.voiceMode,
            settings.attachScreen,
            settings.shareLocation,
            settings.shareCalendar,
            settings.fileRAGEnabled,
            settings.copilotModel,
            settings.copilotModelCatalog,
            settings.claudeModelCatalog,
            settings.agyAvailableModels,
            settings.codexAvailableModels,
            settings.modelTiers,
            ChatSession.autoResumeDelay,
            BackendLimitTracker.defaultOutageCooldown
        )
        defer {
            settings.backend = saved.0
            settings.limitFallbackModels = saved.2
            settings.limitFallbackEntries = saved.1
            settings.memoryEnabled = saved.3
            settings.voiceMode = saved.4
            settings.attachScreen = saved.5
            settings.shareLocation = saved.6
            settings.shareCalendar = saved.7
            settings.fileRAGEnabled = saved.8
            settings.copilotModel = saved.9
            settings.copilotModelCatalog = saved.10
            settings.claudeModelCatalog = saved.11
            settings.agyAvailableModels = saved.12
            settings.codexAvailableModels = saved.13
            settings.modelTiers = saved.14
            ChatSession.autoResumeDelay = saved.15
            BackendLimitTracker.defaultOutageCooldown = saved.16
            BackendLimitTracker.shared.clear()
            NetworkMonitor.shared.setOnlineForTesting(true)
        }

        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.attachScreen = false
        settings.shareLocation = false
        settings.shareCalendar = false
        settings.fileRAGEnabled = false
        ChatSession.autoResumeDelay = 0.05
        BackendLimitTracker.defaultOutageCooldown = 300
        NetworkMonitor.shared.setOnlineForTesting(true)
        BackendLimitTracker.shared.clear()

        settings.copilotModel = "gemini-4-neon"
        settings.copilotModelCatalog = [
            CopilotModelInfo(id: "gemini-4-neon", reasoningEfforts: ["high", "xhigh"]),
            CopilotModelInfo(id: "claude-opus-5.5", reasoningEfforts: ["high", "xhigh"]),
        ]
        settings.claudeModelCatalog = [
            CopilotModelInfo(id: "claude-fable-5-1", reasoningEfforts: ["high", "xhigh"]),
            CopilotModelInfo(id: "opus", reasoningEfforts: ["high", "xhigh"]),
        ]
        settings.agyAvailableModels = ["claude-opus-5-5-high", "gemini-4-neon-xhigh"]
        settings.codexAvailableModels = [
            CodexModel(id: "gpt-6-luna", displayName: "GPT-6-Luna", efforts: ["medium", "high", "xhigh"], defaultEffort: "high", isDefault: true),
        ]
        settings.modelTiers = ModelTierMap()
        settings.backend = .copilot

        // Exact multi-entry fallback chain with Antigravity listed twice with different models:
        // 1. Antigravity · claude-opus-5-5-high · high
        // 2. Claude Code · claude-fable-5-1 · xhigh
        // 3. Antigravity · gemini-4-neon-xhigh
        // 4. Codex · deep · xhigh
        let agyOpus = FallbackEntry(backend: BackendKind.antigravity.rawValue, model: "claude-opus-5-5-high", effort: "high")
        let claudeFable = FallbackEntry(backend: BackendKind.claudeCode.rawValue, model: "claude-fable-5-1", effort: "xhigh")
        let agyNeon = FallbackEntry(backend: BackendKind.antigravity.rawValue, model: "gemini-4-neon-xhigh", effort: "")
        let codexDeep = FallbackEntry(backend: BackendKind.codex.rawValue, model: "deep", effort: "xhigh")
        settings.limitFallbackEntries = [agyOpus, claudeFable, agyNeon, codexDeep]

        // 3. Exact ordered failover on simulated Copilot outage (Model unavailable -> Agy Opus model error
        //    -> Claude 503 -> Agy Neon succeeds!), preserving >1500-char prompt without truncation.
        var orderLog: [String] = []
        let copilot = OutageFixtureBackend()
        let agy = OutageFixtureBackend()
        let claude = OutageFixtureBackend()
        let codex = OutageFixtureBackend()

        let longTail = "END_MARKER_VERIFY_NO_TRUNCATION_" + String(repeating: "x", count: 1400)
        let longPrompt = "Diagnose the outage and keep full context. " + longTail

        let tab = ChatSession(
            copilotBackend: copilot,
            backendOverrides: [.antigravity: agy, .claudeCode: claude, .codex: codex]
        )
        defer { tab.cancel() }

        copilot.onSend = { _, sink in
            orderLog.append("copilot:\(tab.runModel(for: .copilot))")
            sink(.failure(#"Model "gemini-4-neon" is not available"#))
        }
        agy.onSend = { req, sink in
            let m = tab.runModel(for: .antigravity)
            orderLog.append("agy:\(m)")
            if m == "claude-opus-5-5-high" {
                sink(.failure(#"Model "claude-opus-5-5-high" is not available"#))
            } else {
                precondition(req.prompt.contains("END_MARKER_VERIFY_NO_TRUNCATION_"),
                             "zero-progress failover must preserve full prompt without 1000-char truncation")
                sink(.textDelta("Recovered on Antigravity Neon."))
                sink(.done)
            }
        }
        claude.onSend = { _, sink in
            orderLog.append("claude:\(tab.runModel(for: .claudeCode))")
            sink(.failure("HTTP 503 Service Unavailable"))
        }
        codex.onSend = { _, sink in
            orderLog.append("codex:\(tab.runModel(for: .codex))")
            sink(.textDelta("Recovered on Codex."))
            sink(.done)
        }

        tab.submitRemote(longPrompt, mode: .queue)
        try await waitForJournalTest { !tab.isStreaming && !tab.autoResumePending && orderLog.count == 4 }
        precondition(orderLog == [
            "copilot:gemini-4-neon",
            "agy:claude-opus-5-5-high",
            "claude:claude-fable-5-1",
            "agy:gemini-4-neon-xhigh",
        ], "Failover must follow exact fallback-model order: \(orderLog)")
        precondition(codex.requests.isEmpty, "Should stop once Antigravity Neon succeeds")
        precondition(tab.messages.contains { $0.role == .assistant && $0.text.contains("Recovered on Antigravity Neon.") })

        // 4. Subsequent turn on another tab (Cantrip Home) skips Copilot, Agy Opus, and Claude immediately
        //    during cooldown and starts straight on healthy Agy Neon!
        let homeCopilot = OutageFixtureBackend(), homeAgy = OutageFixtureBackend(),
            homeClaude = OutageFixtureBackend(), homeCodex = OutageFixtureBackend()
        let home = ChatSession(
            id: ChatSession.cantripHomeID,
            copilotBackend: homeCopilot,
            backendOverrides: [.antigravity: homeAgy, .claudeCode: homeClaude, .codex: homeCodex]
        )
        defer { home.cancel() }
        homeAgy.onSend = { _, sink in
            sink(.textDelta("Home answered on Agy Neon."))
            sink(.done)
        }
        home.submitRemote("Check status in Home", mode: .queue)
        try await waitForJournalTest { !home.isStreaming && homeAgy.requests.count == 1 }
        precondition(homeCopilot.requests.isEmpty && homeClaude.requests.isEmpty,
                     "Home skips backends/models currently in outage cooldown")
        precondition(home.deliveryStatus?.contains("unavailable until") == true,
                     "Delivery status explains why primary was skipped: \(home.deliveryStatus ?? "nil")")

        // 5. All-down scenario: every configured fallback fails -> stops without looping and reports
        //    all attempted backends/models and their failure reasons.
        BackendLimitTracker.shared.clear()
        var allDownOrder: [String] = []
        let allCopilot = OutageFixtureBackend(), allAgy = OutageFixtureBackend(),
            allClaude = OutageFixtureBackend(), allCodex = OutageFixtureBackend()
        let allDownTab = ChatSession(
            copilotBackend: allCopilot,
            backendOverrides: [.antigravity: allAgy, .claudeCode: allClaude, .codex: allCodex]
        )
        defer { allDownTab.cancel() }
        allCopilot.onSend = { _, sink in
            allDownOrder.append("copilot")
            sink(.failure("HTTP 502 Bad Gateway"))
        }
        allAgy.onSend = { _, sink in
            allDownOrder.append("agy")
            sink(.failure("Antigravity exited with code 1."))
        }
        allClaude.onSend = { _, sink in
            allDownOrder.append("claude")
            sink(.failure("No response for 10 minutes — request cancelled."))
        }
        allCodex.onSend = { _, sink in
            allDownOrder.append("codex")
            sink(.failure("Codex stopped unexpectedly (status 1)."))
        }
        allDownTab.submitRemote("Run while all down", mode: .queue)
        try await waitForJournalTest { !allDownTab.isStreaming && !allDownTab.autoResumePending && allDownOrder.count == 4 }
        try await Task.sleep(nanoseconds: 150_000_000)
        precondition(allDownOrder == ["copilot", "agy", "claude", "codex"],
                     "Whole-backend Agy outage must skip Agy's second entry and try Codex next: \(allDownOrder)")
        let finalError = allDownTab.messages.last { $0.role == .error }?.text ?? ""
        precondition(finalError.contains("All configured backends failed:")
                     && finalError.contains("Copilot") && finalError.contains("Antigravity")
                     && finalError.contains("Claude Code") && finalError.contains("Codex"),
                     "All-down error must summarize every attempted backend and reason: \(finalError)")

        // 6. Cooldown expiry / recovery returns traffic to Copilot cleanly.
        BackendLimitTracker.defaultOutageCooldown = 0.05
        BackendLimitTracker.shared.clear()
        BackendLimitTracker.shared.markOutage(.copilot, reason: "HTTP 503", cooldown: 0.05)
        try await Task.sleep(nanoseconds: 80_000_000)
        var recovered = false
        let recCopilot = OutageFixtureBackend(), recAgy = OutageFixtureBackend()
        let recTab = ChatSession(copilotBackend: recCopilot, backendOverrides: [.antigravity: recAgy])
        defer { recTab.cancel() }
        recCopilot.onSend = { _, sink in
            recovered = true
            sink(.textDelta("Copilot is back!"))
            sink(.done)
        }
        recTab.submitRemote("Check recovery", mode: .queue)
        try await waitForJournalTest { !recTab.isStreaming && recovered }
        precondition(recCopilot.requests.count == 1 && recAgy.requests.isEmpty,
                     "Expired outage cooldown probes primary Copilot again")

        // 7. Background Home task (`isCantripHomeRun`) fails over across Copilot outage and skips Copilot Remote.
        BackendLimitTracker.defaultOutageCooldown = 300
        BackendLimitTracker.shared.clear()
        settings.limitFallbackEntries = [
            FallbackEntry(backend: BackendKind.copilotRemote.rawValue),
            claudeFable,
            codexDeep,
        ]
        let bgCopilot = OutageFixtureBackend(), bgClaude = OutageFixtureBackend()
        let bgSession = ChatSession(
            id: UUID(),
            copilotBackend: bgCopilot,
            cantripHomeRun: true,
            backendOverrides: [.claudeCode: bgClaude]
        )
        defer { bgSession.cancel() }
        var bgStatus = ""
        bgSession.onTurnCompleted = { (_: UUID, status: String, _: String) in bgStatus = status }
        bgCopilot.onSend = { _, sink in sink(.failure("HTTP 503 Service Unavailable")) }
        bgClaude.onSend = { _, sink in
            sink(.textDelta("Scheduled check completed on Claude."))
            sink(.done)
        }
        bgSession.submitCantripHomeTask(id: UUID(), title: "Daily monitor", scheduleSummary: "Daily", prompt: "Check health", note: nil)
        try await waitForJournalTest { bgStatus == "succeeded" }
        precondition(bgCopilot.requests.count == 1 && bgClaude.requests.count == 1,
                     "Unattended Home task skipped Copilot Remote and succeeded on Claude Code")

        // 8. Specialist Agents: cloudAllowed agent fails over in order; localOnly agent NEVER fails over to cloud.
        BackendLimitTracker.shared.clear()
        settings.limitFallbackEntries = [agyOpus, claudeFable]
        let cloudAgent = try SpecialistAgentStore.shared.create(
            SpecialistAgentCreateInput(name: "Test Cloud Specialist", subtitle: "Audit", modelTier: "standard", privacyMode: "cloudAllowed")
        )
        let localAgent = try SpecialistAgentStore.shared.create(
            SpecialistAgentCreateInput(name: "Test Local Specialist", subtitle: "Private", modelTier: "standard", privacyMode: "localOnly")
        )
        defer {
            try? SpecialistAgentStore.shared.delete(id: cloudAgent.id)
            try? SpecialistAgentStore.shared.delete(id: localAgent.id)
        }
        let spCopilot = OutageFixtureBackend(), spAgy = OutageFixtureBackend()
        let cloudAgentSession = ChatSession(
            id: cloudAgent.id,
            copilotBackend: spCopilot,
            specialistAgentID: cloudAgent.id,
            backendOverrides: [.antigravity: spAgy]
        )
        defer { cloudAgentSession.cancel() }
        spCopilot.onSend = { _, sink in sink(.failure("HTTP 503 Service Unavailable")) }
        spAgy.onSend = { _, sink in
            sink(.textDelta("Specialist answered on Antigravity."))
            sink(.done)
        }
        cloudAgentSession.submitRemote("Review this diff", mode: .queue)
        try await waitForJournalTest { !cloudAgentSession.isStreaming && spAgy.requests.count == 1 }
        precondition(spCopilot.requests.count == 1 && spAgy.requests.count == 1,
                     "cloudAllowed Specialist Agent fails over cleanly on Copilot outage")

        let loCopilot = OutageFixtureBackend(), loAgy = OutageFixtureBackend()
        let localAgentSession = ChatSession(
            id: localAgent.id,
            copilotBackend: loCopilot,
            specialistAgentID: localAgent.id,
            backendOverrides: [.antigravity: loAgy]
        )
        defer { localAgentSession.cancel() }
        loCopilot.onSend = { _, sink in sink(.failure("HTTP 503 Service Unavailable")) }
        localAgentSession.submitRemote("Private finance question", mode: .queue)
        try await waitForJournalTest { !localAgentSession.isStreaming && !localAgentSession.autoResumePending && loCopilot.requests.count == 1 }
        try await Task.sleep(nanoseconds: 120_000_000)
        precondition(loAgy.requests.isEmpty, "localOnly Specialist Agent must NEVER fail over to cloud fallbacks")

        // 9. TabAskChild (Specialist Agent & cross-tab consult) fails over in exact fallback order.
        BackendLimitTracker.shared.clear()
        let savedMakeBackend = TabAskChild.makeBackend
        let savedCleanup = TabAskChild.cleanupDelays
        TabAskChild.cleanupDelays = (0.01, 0.01)
        defer {
            TabAskChild.makeBackend = savedMakeBackend
            TabAskChild.cleanupDelays = savedCleanup
        }
        var askOrder: [String] = []
        TabAskChild.makeBackend = { spec in
            let b = OutageFixtureBackend()
            b.onSend = { _, sink in
                askOrder.append("\(spec.kind.rawValue):\(spec.model)")
                if spec.kind == .copilot {
                    sink(.failure(#"Model "gemini-4-neon" is not available"#))
                } else if spec.kind == .antigravity {
                    sink(.failure("HTTP 503 Service Unavailable"))
                } else {
                    sink(.textDelta("Consult answer from Claude."))
                    sink(.done)
                }
            }
            return b
        }
        let askChild = TabAskChild(spec: .init(
            id: UUID(),
            kind: .copilot,
            selection: SessionModelSelection(model: "gemini-4-neon", effort: "xhigh", contextTier: ""),
            workdir: NSTemporaryDirectory(),
            label: "Consult @Reviewer",
            fallbackTargets: [
                .init(kind: .antigravity, selection: SessionModelSelection(model: "claude-opus-5-5-high", effort: "high", contextTier: "")),
                .init(kind: .claudeCode, selection: SessionModelSelection(model: "claude-fable-5-1", effort: "xhigh", contextTier: "")),
            ]
        ))
        var askResult: Result<String, TabInsight.Failure>?
        askChild.onFinish = { askResult = $0 }
        askChild.start(prompt: "Consult prompt", question: "Check security", turns: [])
        try await waitForJournalTest { askResult != nil }
        precondition(askOrder == ["Copilot:gemini-4-neon", "Antigravity:claude-opus-5-5-high", "Claude Code:claude-fable-5-1"],
                     "TabAskChild must fail over strictly in configured order: \(askOrder)")
        precondition((try? askResult?.get()) == "Consult answer from Claude.")
        precondition(askChild.retiredFootprints.map(\.backend) == ["Copilot", "Antigravity"]
                     && askChild.footprint.backend == "Claude Code",
                     "TabAskChild must retain every attempted backend's footprint for cleanup: \(askChild.retiredFootprints)")

        // Primary .localModel session must never allow cloud failover.
        let savedPrimary = settings.backend
        settings.backend = .localModel
        let localPrimaryTab = ChatSession(copilotBackend: OutageFixtureBackend())
        precondition(!localPrimaryTab.allowsCloudFailover, "primary .localModel tab must never fail over to cloud")
        localPrimaryTab.cancel()
        settings.backend = savedPrimary

        // 10. OpenAIEndpointService (:11439) fails over on .timedOut and 5xx outages in exact fallback order,
        //     marks outage cooldown without polluting limitedUntil, and recovers after cooldown.
        let epTracker = BackendLimitTracker()
        let epLedger = EndpointUsageLedger(key: "outage-ep-\(UUID().uuidString)", tracker: nil)
        var epClock = t0
        let epRunner = OutageOneShotRunner()
        let epService = OpenAIEndpointService(runner: { _ in epRunner }, tracker: epTracker, ledger: epLedger, now: { epClock })
        settings.limitFallbackEntries = [agyOpus, claudeFable]
        let reqData = try JSONSerialization.data(withJSONObject: [
            "model": "auto",
            "messages": [["role": "user", "content": "Ping"]],
        ])
        let epRequest = try OpenAIEndpointRequest.parse(reqData)
        epRunner.behavior = { target in
            if target.backend == .copilot { throw OneShotError.timedOut }
            if target.backend == .antigravity { throw OneShotError.failed("HTTP 503 Service Unavailable") }
            return OneShotResult(text: "From Claude", model: target.model)
        }
        let epOutcome = await epService.complete(epRequest, consumer: "outage-test", settings: settings)
        guard case .answered(let res, let winner, let fellBack) = epOutcome else {
            preconditionFailure("Expected endpoint failover to succeed on Claude: \(epOutcome)")
        }
        precondition(res.text == "From Claude" && winner.backend == BackendKind.claudeCode
                     && fellBack == [BackendKind.copilot, BackendKind.antigravity])
        precondition(epTracker.outageState(.copilot, now: epClock) != nil && epTracker.limitedUntil(.copilot, now: epClock) == nil)
        precondition(epTracker.outageState(.antigravity, now: epClock) != nil)
        // Next request during cooldown skips straight to Claude.
        epRunner.calls.removeAll()
        _ = await epService.complete(epRequest, consumer: "outage-test", settings: settings)
        precondition(epRunner.calls.map(\.backend) == [BackendKind.claudeCode], "Cooldown skips failed primary & Agy")
        // After cooldown expires, Copilot is tried again and succeeds.
        epClock = epClock.addingTimeInterval(301)
        epRunner.calls.removeAll()
        epRunner.behavior = { OneShotResult(text: "Copilot recovered", model: $0.model) }
        let recOutcome = await epService.complete(epRequest, consumer: "outage-test", settings: settings)
        guard case .answered(let recRes, let recTarget, _) = recOutcome else {
            preconditionFailure("Expected Copilot recovery after cooldown")
        }
        precondition(recRes.text == "Copilot recovered" && recTarget.backend == BackendKind.copilot
                     && epRunner.calls.map(\.backend) == [BackendKind.copilot])

        print("Outage failover: classifier, ordered multi-subscription failover, Home, background tasks, Specialist Agents (cloud & localOnly), TabAskChild, :11439 timeouts, all-down summary & cooldown recovery passed")
    }
}
