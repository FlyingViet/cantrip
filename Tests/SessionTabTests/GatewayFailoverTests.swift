import Foundation

private final class GatewayFixtureBackend: Backend {
    var requests: [BackendRequest] = []
    var onSend: ((BackendRequest, @escaping (BackendEvent) -> Void) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        onSend?(request, onEvent)
    }

    func cancel() {}
    func reset() {}
}

extension SessionTabTests {
    /// Gateway-style failover at the agent-session level: any failed, empty or stalled turn fails
    /// over by default; a turn that already made progress continues on the backup instead of
    /// replaying; a full context window stays put.
    @MainActor
    static func testGatewayFailover() async throws {
        try testFailClosedClassifier()
        let started = Date()
        var tabKeys = Set<String>()
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackEntries, settings.limitFallbackModels,
                     settings.memoryEnabled, settings.fileRAGEnabled, ChatSession.autoResumeDelay,
                     BackendLimitTracker.defaultOutageCooldown)
        defer {
            settings.backend = saved.0
            settings.limitFallbackModels = saved.2
            settings.limitFallbackEntries = saved.1
            settings.memoryEnabled = saved.3
            settings.fileRAGEnabled = saved.4
            ChatSession.autoResumeDelay = saved.5
            BackendLimitTracker.defaultOutageCooldown = saved.6
            BackendLimitTracker.shared.clear()
            NetworkMonitor.shared.setOnlineForTesting(true)
        }
        settings.memoryEnabled = false
        settings.fileRAGEnabled = false
        settings.backend = .copilot
        settings.limitFallbackEntries = [FallbackEntry(backend: BackendKind.claudeCode.rawValue),
                                         FallbackEntry(backend: BackendKind.codex.rawValue)]
        ChatSession.autoResumeDelay = 0.05
        NetworkMonitor.shared.setOnlineForTesting(true)

        /// A tab on Copilot whose turn fails as `fail` says; Claude Code answers the fallback.
        func run(_ name: String, prompt: String = "Fix the build", inactivity: TimeInterval? = nil,
                 fail: @escaping (@escaping (BackendEvent) -> Void) -> Void) async throws
            -> (tab: ChatSession, copilot: GatewayFixtureBackend, claude: GatewayFixtureBackend, codex: GatewayFixtureBackend) {
            BackendLimitTracker.shared.clear()
            let copilot = GatewayFixtureBackend(), claude = GatewayFixtureBackend(), codex = GatewayFixtureBackend()
            let tab = ChatSession(copilotBackend: copilot, backendOverrides: [.claudeCode: claude, .codex: codex])
            if let inactivity { tab.inactivityLimit = inactivity }
            copilot.onSend = { _, sink in fail(sink) }
            claude.onSend = { _, sink in
                sink(.textDelta("Answered on Claude Code."))
                sink(.usage(BackendUsage(backend: "claude", costUSD: 0, inputTokens: 10, outputTokens: 5)))
                sink(.done)
            }
            tab.submitRemote(prompt, mode: .queue)
            try await waitForJournalTest {
                !tab.isStreaming && !tab.autoResumePending && (claude.requests.count == 1 || tab.canResume)
            }
            tabKeys.insert(HarnessTelemetryStore.shared.anonymizedID(tab.id.uuidString, prefix: "tab"))
            print("\(name): copilot=\(copilot.requests.count) claude=\(claude.requests.count) "
                  + "errors=\(tab.messages.filter { $0.role == .error }.map { $0.text.prefix(90) })")
            return (tab, copilot, claude, codex)
        }

        // 1. An error nothing recognises, after the CLI exited non-zero.
        let unknown = try await run("Unknown error, exit 1") { sink in
            sink(.processExit(BackendProcessExit(backend: "copilot", status: 1, stderr: "frobnicator: E42")))
            sink(.failure("Frobnicator gave up (E42)."))
        }
        precondition(unknown.claude.requests.count == 1 && unknown.codex.requests.isEmpty,
                     "an unrecognised failure fails over to the next backend")
        precondition(unknown.tab.messages.contains { $0.role == .assistant && $0.text == "Answered on Claude Code." })
        precondition(unknown.tab.messages.contains { $0.role == .error && $0.text.contains("Frobnicator gave up (E42).")
            && $0.text.contains("Continuing this task with Claude Code") }, "the reason is shown with the fallback")
        let outage = BackendLimitTracker.shared.outageState(.copilot)
        precondition(outage != nil && outage!.until.timeIntervalSinceNow <= BackendFailoverClassifier.unrecognisedCooldown + 1,
                     "an unrecognised failure gets the shorter cooldown: \(String(describing: outage))")
        unknown.tab.cancel()

        // 2. A turn that ends with no text, no tool call and 0 tokens (the Home Network incident).
        let empty = try await run("Empty result, 0 tokens") { sink in
            sink(.usage(BackendUsage(backend: "copilot", costUSD: 0, inputTokens: 0, outputTokens: 0)))
            sink(.done)
        }
        precondition(empty.claude.requests.count == 1, "an empty 0-token result fails over")
        precondition(empty.tab.messages.contains { $0.role == .error && $0.text.contains("finished without an answer") })
        empty.tab.cancel()

        // 3. A turn that stalls with no progress: the inactivity watchdog fires and it fails over.
        let stall = try await run("No-progress stall", inactivity: 0.3) { _ in }
        precondition(stall.claude.requests.count == 1, "a stalled turn fails over")
        precondition(stall.tab.messages.contains { $0.role == .error && $0.text.contains("No response for") })
        stall.tab.cancel()

        // 4. Partial progress: a tool already ran. The backup continues the interrupted run (its
        //    steps listed, "don't redo"), never a replay of the original request on its own.
        let partial = try await run("Partial progress", prompt: "Edit Config.swift and rebuild") { sink in
            sink(.activity(ToolActivity(id: "edit-1", title: "Edit Config.swift", toolName: "edit", state: .succeeded,
                                        input: nil, output: "ok", fileChanges: [])))
            sink(.textDelta("Edited Config.swift."))
            sink(.failure("Frobnicator gave up (E42)."))
        }
        let continued = partial.claude.requests.first?.prompt ?? ""
        precondition(partial.claude.requests.count == 1 && partial.copilot.requests.count == 1,
                     "the backup runs once and the failed backend isn't retried")
        precondition(continued.contains("Steps already taken before the interruption")
                     && continued.contains("[done] edit: Edit Config.swift")
                     && continued.contains("don't redo finished work"),
                     "partial progress continues through the interrupted-run path: \(continued.prefix(400))")
        precondition(continued.hasPrefix("(My previous request was interrupted"),
                     "the backup gets the continuation, not the bare original request")
        partial.tab.cancel()

        // 5. A full context window is the conversation's problem, not the backend's: no failover.
        let context = try await run("Context limit") { sink in sink(.failure("Context limit reached · /compact or /clear")) }
        precondition(context.claude.requests.isEmpty && BackendLimitTracker.shared.routingBlock(.copilot) == nil,
                     "'Context limit reached' neither fails over nor marks a quota or outage")
        context.tab.cancel()
        print("Gateway failover: unknown errors, empty results and stalls fail over; partial progress continues; context limit stays")

        // Every attempt is recorded: the backup's turn counts the fallback and carries the failed
        // attempt's backend, model, reason and duration; the summary counts and explains them.
        let telemetry = HarnessTelemetryStore.shared
        let backups = telemetry.loadRecords(since: started.addingTimeInterval(-1))
            .filter { $0.kind == .turn && ($0.fallbackCount ?? 0) > 0 && $0.tabKey.map(tabKeys.contains) == true }
        let attempts = backups.flatMap { $0.fallbackAttempts ?? [] }
        print("Backup turns: \(backups.map { "\($0.backend ?? "?")/fallbacks=\($0.fallbackCount ?? 0)" })")
        print("Attempts: \(attempts.map { "\($0.backend)·\($0.model ?? "default")·\($0.reason)·\($0.durationMS)ms" })")
        precondition(backups.count >= 4 && backups.allSatisfy { $0.backend == "claude" && $0.fallbackCount == 1 },
                     "each turn that moved to Claude Code counts one fallback")
        precondition(Set(attempts.map(\.reason)).isSuperset(of: ["unrecognised", "empty", "stall"])
                     && attempts.allSatisfy { $0.backend == "copilot" && $0.durationMS >= 0 },
                     "each failed attempt has its backend, reason category and duration")
        precondition(attempts.contains { $0.reason == "stall" && $0.durationMS >= 300 }, "the stall ran for its 0.3 s window")
        let summary = telemetry.summary(days: 1)
        let text = CantripCLI.formatTelemetrySummary(summary)
        print(text.split(separator: "\n").prefix(6).joined(separator: "\n"))
        try await Task.sleep(nanoseconds: 300_000_000) // Log writes on its own queue.
        let log = (try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? ""
        let attemptLines = log.split(separator: "\n").filter { $0.contains("failover-attempt:") }
        print(attemptLines.suffix(10).joined(separator: "\n"))
        precondition(attemptLines.contains { $0.contains("Copilot failed (unrecognised) after") }
                     && attemptLines.contains { $0.contains("Claude Code") && $0.contains("succeeded in") && $0.contains("after 1 failed attempt") },
                     "each attempt is logged with backend, reason and duration: \(attemptLines.suffix(4))")
        precondition(summary.fallbackTurnCount >= 4 && summary.fallbackReasonSummary?.contains("unrecognised error") == true
                     && text.contains("Fallbacks: \(summary.fallbackTurnCount) ("), "the summary counts fallbacks and says why")
        try await testPreSendSkip()
    }

    /// Before a send: a backend a usage read reports used up, or whose context window is smaller
    /// than the conversation, is skipped while another can run; a reading never blocks the last
    /// backend left, and a refused run's limit isn't downgraded by a later reading.
    @MainActor
    static func testPreSendSkip() async throws {
        let settings = AppSettings.shared
        let saved = (settings.copilotModel, settings.copilotModelCatalog)
        defer {
            settings.copilotModel = saved.0
            settings.copilotModelCatalog = saved.1
            BackendLimitTracker.shared.clear()
        }
        let t0 = Date()
        // The tracker: a reading's limit vs a refusal's.
        let tracker = BackendLimitTracker()
        tracker.markLimited(.codex, message: "Codex weekly limit reached", report: UsageLimitReport(
            code: "usage/weekly", resetsAt: t0.addingTimeInterval(3_600)), predicted: true, now: t0)
        precondition(tracker.routingBlock(.codex, now: t0) != nil && tracker.blockedOnlyByReading(.codex, now: t0))
        tracker.markLimited(.claudeCode, message: "Claude AI usage limit reached", now: t0)
        tracker.markLimited(.claudeCode, message: "Claude five-hour limit reached", report: UsageLimitReport(
            code: "usage/five_hour", resetsAt: t0.addingTimeInterval(60)), predicted: true, now: t0)
        precondition(!tracker.blockedOnlyByReading(.claudeCode, now: t0), "a later reading doesn't downgrade a refusal")
        let chain = [FallbackEntry(backend: BackendKind.claudeCode.rawValue), FallbackEntry(backend: BackendKind.codex.rawValue)]
        precondition(BackendFallback.next(after: .copilot, model: "", chain: chain, homeRun: false, tracker: tracker, now: t0) == nil,
                     "before a send, a reading keeps a backend out while the run's own backend can still go")
        precondition(BackendFallback.next(after: .copilot, model: "", chain: chain, homeRun: false, lastResort: true,
                                          tracker: tracker, now: t0)?.kind == .codex,
                     "after the run's backend failed, a backend blocked only by a reading is tried as the last one left")

        // Copilot's reader: an allowance with nothing left and no overage is a reading-only limit.
        func bucket(remaining: Double, overage: Bool?) -> CopilotQuotaBucket {
            CopilotQuotaBucket(id: "premium_interactions", billingMode: "monthly", isUnlimited: false, remainingPercent: remaining > 0 ? 40 : 0,
                               entitlement: 300, remaining: remaining, overage: 0, overageAllowed: overage,
                               resetAt: "2027-01-01T00:00:00Z", observedAt: nil)
        }
        let spent = CopilotAccountUsage(login: nil, plan: "pro", buckets: [bucket(remaining: 0, overage: false)])
        precondition(UsageTracker.copilotExhaustion(spent)?.resetsAt == copilotDate("2027-01-01T00:00:00Z"))
        precondition(UsageTracker.copilotExhaustion(CopilotAccountUsage(login: nil, plan: "pro", buckets: [bucket(remaining: 120, overage: false)])) == nil)
        precondition(UsageTracker.copilotExhaustion(CopilotAccountUsage(login: nil, plan: "pro", buckets: [bucket(remaining: 0, overage: true)])) == nil,
                     "overage allowed: Copilot keeps working past the allowance")

        func tab() -> (ChatSession, GatewayFixtureBackend, GatewayFixtureBackend, GatewayFixtureBackend) {
            let copilot = GatewayFixtureBackend(), claude = GatewayFixtureBackend(), codex = GatewayFixtureBackend()
            for backend in [copilot, claude, codex] {
                backend.onSend = { _, sink in sink(.textDelta("ok")); sink(.done) }
            }
            return (ChatSession(copilotBackend: copilot, backendOverrides: [.claudeCode: claude, .codex: codex]), copilot, claude, codex)
        }

        // 1. Copilot's usage read says the allowance is spent: the first send starts on Claude Code.
        BackendLimitTracker.shared.clear()
        guard let report = UsageTracker.copilotExhaustion(spent) else { preconditionFailure("a spent allowance is a limit") }
        BackendLimitTracker.shared.markLimited(.copilot, message: "Copilot premium requests used up", report: report, predicted: true)
        let (read, readCopilot, readClaude, _) = tab()
        read.submitRemote("Summarize the diff", mode: .queue)
        try await waitForJournalTest { !read.isStreaming && readClaude.requests.count == 1 }
        precondition(readCopilot.requests.isEmpty, "a used-up reading skips Copilot before dispatch")
        print("Usage read skip: copilot=\(readCopilot.requests.count) claude=\(readClaude.requests.count) status=\(read.deliveryStatus ?? "nil")")
        read.cancel()

        // 2. The last backend left: every backup is out, so the reading doesn't block Copilot.
        BackendLimitTracker.shared.markOutage(.claudeCode, reason: "HTTP 503")
        BackendLimitTracker.shared.markOutage(.codex, reason: "HTTP 503")
        let (last, lastCopilot, lastClaude, lastCodex) = tab()
        last.submitRemote("Summarize the diff", mode: .queue)
        try await waitForJournalTest { !last.isStreaming && lastCopilot.requests.count == 1 }
        precondition(lastClaude.requests.isEmpty && lastCodex.requests.isEmpty, "a stale reading never blocks the last backend")
        print("Last backend: copilot=\(lastCopilot.requests.count) claude=\(lastClaude.requests.count) codex=\(lastCodex.requests.count)")
        last.cancel()

        // 3. Context window: a 128K Copilot model and a 300K conversation start on Claude Code; a
        //    50K conversation stays on Copilot.
        BackendLimitTracker.shared.clear()
        settings.copilotModel = "small-128k"
        settings.copilotModelCatalog = [CopilotModelInfo(id: "small-128k", contextWindow: 128_000)]
        for (tokens, expectCopilot) in [(300_000, false), (50_000, true)] {
            let (big, bigCopilot, bigClaude, _) = tab()
            var earlier = ChatMessage(role: .user, text: "Earlier work")
            var usage = PromptUsage()
            usage.contextTokens = tokens
            earlier.promptUsage = usage
            big.messages.append(earlier)
            precondition(big.conversationTokens == tokens)
            big.submitRemote("Keep going", mode: .queue)
            try await waitForJournalTest { !big.isStreaming && bigCopilot.requests.count + bigClaude.requests.count == 1 }
            precondition((bigCopilot.requests.count == 1) == expectCopilot,
                         "\(tokens)-token conversation on a 128K model: copilot=\(bigCopilot.requests.count) claude=\(bigClaude.requests.count)")
            print("Context \(tokens): copilot=\(bigCopilot.requests.count) claude=\(bigClaude.requests.count) status=\(big.deliveryStatus ?? "nil")")
            big.cancel()
        }
        precondition(BackendCapacity.fits(need: 900_000, .claudeCode, model: "opus[1m]")
                     && !BackendCapacity.fits(need: 1_200_000, .claudeCode, model: "opus[1m]")
                     && BackendCapacity.fits(need: 900_000, .antigravity, model: "gemini-4-neon"),
                     "an unknown window never blocks")
        print("Pre-send skip: usage reads and context windows skip a backend; a reading never blocks the last one")
    }

    /// The classifier, fail-closed: anything unrecognised is a provider failure; the explicit
    /// non-failover cases (and a context limit's wording) never are.
    static func testFailClosedClassifier() throws {
        typealias C = BackendFailoverClassifier
        precondition(C.classify(errorText: "Frobnicator gave up (E42).") == .nonFailover, "the default stays as it was")
        precondition(C.classify(errorText: "Frobnicator gave up (E42).", failClosed: true)
                     == .providerOutage(reason: "Frobnicator gave up (E42)."))
        precondition(C.classify(errorText: "", failClosed: true) == .providerOutage(reason: "The backend failed without saying why."))
        precondition(C.isUnrecognised("Frobnicator gave up (E42).") && !C.isUnrecognised("HTTP 503 Service Unavailable"))
        precondition(C.outageCooldown(for: "Frobnicator gave up") == C.unrecognisedCooldown
                     && C.outageCooldown(for: "HTTP 503") == nil)
        for text in ["Context limit reached · /compact or /clear", "prompt is too long: 812000 tokens",
                     "Private Local: HTTP 500. No cloud fallback is available.", "The request was cancelled by user."] {
            precondition(C.classify(errorText: text, failClosed: true) == .nonFailover, text)
            if case .usageLimit = C.classify(errorText: text, failClosed: true) { preconditionFailure("not a quota: \(text)") }
        }
        precondition(C.classify(errorText: "TypeError: fetch failed", isOnline: false, failClosed: true) == .nonFailover,
                     "offline waits for the network instead of burning fallbacks")
        precondition(C.classify(errorText: "You have exceeded your premium request allowance.", failClosed: true) == .usageLimit(nil))
        // Wording no phrase knows still fails over; only its cooldown is the shorter default.
        precondition(C.classify(errorText: "Your plan's allotment is spent until the 1st.", failClosed: true) != .nonFailover)
    }
}
