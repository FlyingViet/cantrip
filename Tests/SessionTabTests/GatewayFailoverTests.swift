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
