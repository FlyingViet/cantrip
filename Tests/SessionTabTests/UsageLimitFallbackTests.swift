import Foundation

private final class LimitBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}
}

/// Usage reads with scripted answers: each `read()` is one refresh, five minutes after the last.
private final class UsageReads {
    var clock: Date
    let limits = BackendLimitTracker()
    var copilot: Result<CopilotAccountUsage, Error> = .failure(CopilotQuotaError.timeout)
    var claude: Result<ClaudeAccountUsage, Error> = .failure(ClaudeUsageError.timeout)
    var antigravity: Result<AntigravityAccountUsage, Error> = .failure(AntigravityUsageError.timeout)
    var codex: Result<CodexAccountUsage, Error> = .failure(CodexUsageError.response)
    private(set) var tracker: UsageTracker!

    init(clock: Date) {
        self.clock = clock
        tracker = UsageTracker(quotaLoader: { [unowned self] in $0(self.copilot) },
                               claudeLoader: { [unowned self] in $0(self.claude) },
                               antigravityLoader: { [unowned self] in { $0(self.antigravity) } },
                               codexLoader: { [unowned self] in { $0(self.codex) } },
                               quotaClock: { [unowned self] in self.clock }, limits: limits)
    }

    @MainActor
    func read(after seconds: TimeInterval = 300) async throws {
        clock = clock.addingTimeInterval(seconds)
        tracker.refreshQuotas()
        try await Task.sleep(for: .milliseconds(40))
        precondition(!tracker.copilotUsage.isRefreshing, "the refresh finished")
    }
}

extension SessionTabTests {
    /// A backend at its plan's usage limit hands the run to the next backup in the chain, and new
    /// messages start there until the limit lifts. Nothing loops when every backup is limited too.
    @MainActor
    static func testUsageLimitFallback() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(UsageLimit.isLimitError("Claude AI usage limit reached|1800003600"))
        precondition(UsageLimit.isLimitError("You've hit your limit · resets 3pm (America/Los_Angeles)"))
        precondition(UsageLimit.isLimitError("You have exceeded your premium request allowance."))
        precondition(UsageLimit.isLimitError("You've hit your usage limit. Upgrade to Pro, or try again in 4 days 2 hours."))
        precondition(UsageLimit.isLimitError("429 RESOURCE_EXHAUSTED: Quota exceeded for model"))
        precondition(!UsageLimit.isLimitError("Context limit reached · /compact or /clear to continue"))
        precondition(!UsageLimit.isLimitError("TypeError: fetch failed"))
        precondition(!UsageLimit.isLimitError("Model \"x\" is not available."))
        precondition(UsageLimit.resetDate(in: "Claude AI usage limit reached|1800003600", now: now)
            == Date(timeIntervalSince1970: 1_800_003_600))
        precondition(UsageLimit.resetDate(in: "try again in 2 hours and 5 minutes.", now: now)
            == now.addingTimeInterval(2 * 3_600 + 5 * 60))
        precondition(UsageLimit.resetDate(in: "You've hit your limit · resets 3pm", now: now) == nil)

        // Copilot's session.error category decides, not its wording.
        let monthly = "You have exceeded your monthly quota (Request ID: DE85:240A65:64CE8F:76CB05:6AE2A78D)"
        let quota = UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded", message: monthly, now: now)
        precondition(quota?.code == "quota/quota_exceeded")
        precondition(quota?.resetsAt == UsageLimit.startOfNextMonthUTC(after: now),
                     "the monthly allowance is skipped until it resets, not retried hourly")
        precondition(UsageLimit.startOfNextMonthUTC(after: now) == ISO8601DateFormatter().date(from: "2027-02-01T00:00:00Z"))
        precondition(UsageLimit.copilotReport(errorType: "rate_limit", errorCode: "user_weekly_rate_limited",
                                              message: "Try again in 3 hours.", now: now)?.resetsAt
            == now.addingTimeInterval(3 * 3_600))
        precondition(UsageLimit.copilotReport(errorType: "rate_limit", errorCode: nil, message: "", now: now)?.resetsAt == nil)
        precondition(UsageLimit.copilotReport(errorType: "authentication", errorCode: nil, message: "quota", now: now) == nil)
        precondition(UsageLimit.copilotReport(errorType: "context_limit", errorCode: nil, message: "", now: now) == nil)
        let reported = BackendLimitTracker()
        reported.markLimited(.copilot, message: monthly, report: quota, now: now)
        precondition(reported.limitedUntil(.copilot, now: now.addingTimeInterval(BackendLimitTracker.defaultCooldown + 1)) != nil,
                     "a reported reset outlasts the default cooldown")

        let tracker = BackendLimitTracker()
        tracker.markLimited(.codex, message: "usage limit", now: now)
        precondition(tracker.limitedUntil(.codex, now: now.addingTimeInterval(60)) != nil)
        precondition(BackendFallback.target(for: .copilot, chain: [], homeRun: false, tracker: tracker, now: now) == nil)
        precondition(BackendFallback.target(for: .copilot, chain: ["Copilot"], homeRun: false, tracker: tracker, now: now) == nil)
        precondition(BackendFallback.target(for: .claudeCode, chain: ["Copilot"], homeRun: false, tracker: tracker, now: now) == .copilot)
        precondition(BackendFallback.target(for: .claudeCode, chain: ["Codex"], homeRun: false, tracker: tracker, now: now) == nil,
                     "a limited fallback isn't used")
        precondition(BackendFallback.target(for: .claudeCode, chain: ["Codex", "Claude Code", "Antigravity", "Copilot"],
                                            homeRun: false, tracker: tracker, now: now) == .antigravity,
                     "the chain skips the limited backend and the one being left, in order")
        precondition(BackendFallback.target(for: .claudeCode, chain: ["Copilot Remote"], homeRun: true, tracker: tracker, now: now) == nil,
                     "unattended Home runs stay on backends Cantrip checks per action")
        precondition(BackendFallback.target(for: .claudeCode, chain: ["Copilot Remote", "Local Model"], homeRun: true, tracker: tracker, now: now) == .localModel,
                     "...and move on to the next backup instead")
        precondition(AppSettings.fallbackChain(["Codex", "Nope", "Copilot", "Codex"]) == ["Codex", "Copilot"],
                     "the saved chain keeps known backends once, in order")
        precondition(tracker.limitedUntil(.codex, now: now.addingTimeInterval(BackendLimitTracker.defaultCooldown + 1)) == nil)

        let settings = AppSettings.shared
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.backend = .copilot
        settings.limitFallbackBackends = [BackendKind.claudeCode.rawValue, BackendKind.codex.rawValue]
        // The Claude backup is pinned to a model and effort Claude Code offers.
        let savedCatalog = settings.claudeModelCatalog
        settings.claudeModelCatalog = [
            CopilotModelInfo(id: "claude-opus-5-5", reasoningEfforts: ["low", "medium", "high"]),
            CopilotModelInfo(id: "claude-sonnet-5-5", reasoningEfforts: ["low", "high"]),
        ]
        settings.limitFallbackModels = ["Claude Code": SessionModelSelection(model: "claude-opus-5-5", effort: "high", contextTier: "")]
        BackendLimitTracker.shared.clear()
        defer {
            settings.limitFallbackBackends = []
            settings.limitFallbackModels = [:]
            settings.claudeModelCatalog = savedCatalog
            BackendLimitTracker.shared.clear()
        }
        let pinned = settings.fallbackRun(for: .claudeCode)
        precondition(pinned.selection?.model == "claude-opus-5-5" && pinned.selection?.effort == "high"
                     && pinned.label == "Claude Code · claude-opus-5-5 · high", "\(pinned)")
        settings.limitFallbackModels["Claude Code"] = SessionModelSelection(model: "claude-gone-4", effort: "high", contextTier: "")
        let gone = settings.fallbackRun(for: .claudeCode)
        precondition(gone.selection?.model == settings.claudeModel && gone.label.contains("claude-gone-4 isn't available now"),
                     "A model that's no longer offered runs the default, and the note says so: \(gone)")
        settings.limitFallbackModels["Claude Code"] = SessionModelSelection(model: "claude-opus-5-5", effort: "high", contextTier: "")
        precondition(settings.fallbackRun(for: .codex).selection == nil, "A backup with no choice runs as it would on its own")

        // The limit stops a run partway: the same run continues on the fallback. Copilot's own
        // report decides; this message's wording matches none of the phrases.
        let copilot = LimitBackend()
        let claude = LimitBackend()
        let codex = LimitBackend()
        let chat = ChatSession(copilotBackend: copilot, backendOverrides: [.claudeCode: claude, .codex: codex])
        chat.submitRemote("first task", mode: .queue)
        try await waitForJournalTest { copilot.requests.count == 1 }
        copilot.sink?(.textDelta("partial work"))
        precondition(!UsageLimit.isLimitError(monthly))
        copilot.sink?(.usageLimit(UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded", message: monthly)!))
        copilot.sink?(.failure(monthly))
        try await waitForJournalTest { claude.requests.count == 1 }
        precondition(BackendLimitTracker.shared.limitedUntil(.copilot) == UsageLimit.startOfNextMonthUTC(after: Date()),
                     "Copilot is skipped until its monthly allowance resets")
        precondition(claude.requests[0].prompt.contains("first task"), "the interrupted task continues on the fallback")
        precondition(chat.messages.contains { $0.role == .error && $0.text.contains("Continuing this task with Claude Code · claude-opus-5-5 · high") },
                     "The note names the backup's model and effort")
        precondition(chat.fallbackModel == pinned, "The run on the backup uses its chosen model and effort")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // New messages skip the limited backend.
        chat.submitRemote("second task", mode: .queue)
        try await waitForJournalTest { claude.requests.count == 2 }
        precondition(copilot.requests.count == 1, "the limited backend isn't tried again")
        precondition(chat.deliveryStatus?.contains("usage limit until") == true)

        // The first backup hits its limit too: the run moves down the chain to the second.
        claude.sink?(.textDelta("more work"))
        claude.sink?(.failure("Claude AI usage limit reached|\(Int(Date().timeIntervalSince1970) + 3_600)"))
        try await waitForJournalTest { codex.requests.count == 1 }
        precondition(codex.requests[0].prompt.contains("second task"), "the task continues on the next backup")
        precondition(chat.messages.contains { $0.role == .error && $0.text.contains("Continuing this task with Codex") })
        precondition(copilot.requests.count == 1 && claude.requests.count == 2, "limited backends aren't tried again")
        codex.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // The last backup runs out as well: the run fails instead of bouncing back.
        chat.submitRemote("third task", mode: .queue)
        try await waitForJournalTest { codex.requests.count == 2 }
        codex.sink?(.failure("You've hit your usage limit. Try again in 3 hours."))
        try await waitForJournalTest { !chat.isStreaming && !chat.autoResumePending }
        try await Task.sleep(nanoseconds: 300_000_000)
        precondition(copilot.requests.count == 1 && claude.requests.count == 2 && codex.requests.count == 2)

        // Back on the Mac's own backend, the backup's model no longer applies.
        BackendLimitTracker.shared.clear()
        settings.limitFallbackBackends = [BackendKind.claudeCode.rawValue]
        chat.submitRemote("own backend task", mode: .queue)
        try await waitForJournalTest { copilot.requests.count == 2 }
        precondition(chat.fallbackModel == nil, "The tab's own model returns with its own backend")
        copilot.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Off: a limit error ends the run as before.
        BackendLimitTracker.shared.clear()
        settings.limitFallbackBackends = []
        chat.submitRemote("fourth task", mode: .queue)
        try await waitForJournalTest { copilot.requests.count == 3 }
        copilot.sink?(.failure("You have exceeded your premium request allowance."))
        try await waitForJournalTest { !chat.isStreaming && !chat.autoResumePending }
        try await Task.sleep(nanoseconds: 300_000_000)
        precondition(claude.requests.count == 2 && copilot.requests.count == 3 && codex.requests.count == 2)
        try await testUsageFallbackAPI()
        try await testPerModelFallback()
        try await testAntigravityIndividualQuota()
        try await testUsageReadLiftsLimits()
        try await testOutageFailover()
    }

    /// Antigravity ends a run with "Individual quota reached. … Resets in 4h44m53s." (seen
    /// 2026-12-18 on a CrazyGame run that had already fallen back from Copilot to Antigravity): it's
    /// the plan's limit, so the run continues on the next backup and Antigravity is skipped until
    /// the stated reset. Mentions of other quotas, or of quotas in general, aren't limits.
    @MainActor
    private static func testAntigravityIndividualQuota() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let exact = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s."
        let stated: TimeInterval = 4 * 3_600 + 44 * 60 + 53
        precondition(UsageLimit.isLimitError(exact))
        precondition(BackendFailoverClassifier.classify(errorText: exact) == .usageLimit(nil))
        precondition(UsageLimit.resetDate(in: exact, now: now) == now.addingTimeInterval(stated))

        // Variants: no duration, parts of the duration missing, other wordings of the same meaning.
        let noDuration = "Individual quota reached. Please upgrade your subscription to increase your limits."
        precondition(BackendFailoverClassifier.classify(errorText: noDuration) == .usageLimit(nil))
        precondition(UsageLimit.resetDate(in: noDuration, now: now) == nil)
        precondition(UsageLimit.isLimitError("Quota reached."))
        precondition(UsageLimit.isLimitError("Your quota has been reached for today."))
        precondition(UsageLimit.isLimitError("Please upgrade your subscription to increase your limits."))
        precondition(UsageLimit.isLimitError("Rate limit hit. Resets in 45m."))
        precondition(UsageLimit.resetDate(in: "Quota reached. Resets in 45m.", now: now) == now.addingTimeInterval(45 * 60))
        precondition(UsageLimit.resetDate(in: "Quota reached. Resets in 2h.", now: now) == now.addingTimeInterval(2 * 3_600))
        precondition(UsageLimit.resetDate(in: "Quota reached. Resets in 1h30s", now: now) == now.addingTimeInterval(3_630))
        precondition(UsageLimit.resetDate(in: "Quota reached. Resets in 1d 2h", now: now) == now.addingTimeInterval(26 * 3_600))
        precondition(UsageLimit.resetDate(in: "Quota reached. Resets in 3 hours 10 minutes", now: now)
            == now.addingTimeInterval(3 * 3_600 + 600))
        precondition(UsageLimit.resetDate(in: "try again in 2 hours and 5 minutes.", now: now)
            == now.addingTimeInterval(2 * 3_600 + 5 * 60), "Copilot and Codex wording still parses")

        // Negatives: tool and model text that only mentions quotas or resets isn't the plan's limit.
        for text in [
            "Disk quota reached while writing build/out.o",
            "write failed: EDQUOT: quota reached on /Volumes/Build",
            "TypeError: Cannot read properties of undefined (reading 'quotaReached')",
            "The README explains how API quotas work and when they reset.",
            "Connection resets in progress; retrying",
            "Upgrade your subscription to unlock image generation.",
        ] {
            precondition(!UsageLimit.isLimitError(text), "not a usage limit: \(text)")
            if case .usageLimit = BackendFailoverClassifier.classify(errorText: text) {
                preconditionFailure("not routed as a usage limit: \(text)")
            }
        }
        precondition(!UsageLimit.isLimitError("You have exceeded your monthly quota (Request ID: X)"),
                     "Copilot's monthly cap is still decided by its session.error report, not wording")

        // The cooldown is the stated reset, not the default hour.
        let tracker = BackendLimitTracker()
        tracker.markLimited(.antigravity, model: "gemini-4-neon-xhigh", message: exact, now: now)
        precondition(tracker.limitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: now) == now.addingTimeInterval(stated))
        precondition(BackendFallback.next(after: .antigravity, model: "gemini-4-neon-xhigh",
                                          chain: [FallbackEntry(backend: "Antigravity", model: "gemini-4-neon-xhigh"),
                                                  FallbackEntry(backend: "Claude Code")],
                                          homeRun: false, tracker: tracker, now: now) == FallbackEntry(backend: "Claude Code"))
        let quiet = BackendLimitTracker()
        quiet.markLimited(.antigravity, message: noDuration, now: now)
        precondition(quiet.limitedUntil(.antigravity, now: now) == now.addingTimeInterval(BackendLimitTracker.defaultCooldown),
                     "without a duration the default cooldown applies")

        // End to end: a run on Antigravity hits the quota partway and continues on Claude Code.
        let settings = AppSettings.shared
        let savedBackend = settings.backend
        settings.backend = .antigravity
        settings.limitFallbackBackends = [BackendKind.claudeCode.rawValue, BackendKind.codex.rawValue]
        BackendLimitTracker.shared.clear()
        defer {
            settings.backend = savedBackend
            settings.limitFallbackBackends = []
            BackendLimitTracker.shared.clear()
        }
        let copilot = LimitBackend(), agy = LimitBackend(), claude = LimitBackend(), codex = LimitBackend()
        let chat = ChatSession(copilotBackend: copilot,
                               backendOverrides: [.antigravity: agy, .claudeCode: claude, .codex: codex])
        defer { chat.cancel() }
        chat.submitRemote("port the renderer", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 1 }
        agy.sink?(.textDelta("partial work"))
        let failedAt = Date()
        agy.sink?(.failure(exact))
        try await waitForJournalTest { claude.requests.count == 1 }
        precondition(claude.requests[0].prompt.contains("port the renderer"), "the interrupted task continues on the backup")
        precondition(codex.requests.isEmpty && copilot.requests.isEmpty, "the first backup in config order is used")
        precondition(chat.messages.contains { $0.role == .error && $0.text.hasPrefix(exact)
                         && $0.text.contains("Continuing this task with Claude Code") })
        guard let until = BackendLimitTracker.shared.limitedUntil(.antigravity) else {
            preconditionFailure("Antigravity is cooled down after its quota error")
        }
        let expected = failedAt.addingTimeInterval(stated)
        precondition(abs(until.timeIntervalSince(expected)) < 5,
                     "cooldown ends about now+4h44m53s: \(until) vs \(expected)")
        print("Antigravity quota: classified as usage limit, fell back to Claude Code, cooled down until \(ISODate.string(from: until))")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Telemetry counts the switch: the turn that ran on Claude Code is a fallback turn.
        let telemetry = HarnessTelemetryStore.shared
        let key = telemetry.anonymizedID(chat.id.uuidString, prefix: "tab")
        let turns = telemetry.loadRecords(since: failedAt.addingTimeInterval(-60)).filter { $0.kind == .turn && $0.tabKey == key }
        precondition(turns.map(\.backend) == ["antigravity", "claude"]
                     && turns.map { $0.fallbackCount ?? -1 } == [0, 1],
                     "the backup turn is the fallback: \(turns.map { ($0.backend ?? "", $0.fallbackCount ?? -1) })")
        let summary = telemetry.summary(days: 1)
        precondition(summary.fallbackTurnCount >= 1, "Fallbacks > 0 in the summary: \(summary.fallbackTurnCount)")
        print("Telemetry: turns \(turns.map { "\($0.backend ?? "")=\($0.fallbackCount ?? 0)" }.joined(separator: ", ")); summary Fallbacks: \(summary.fallbackTurnCount) (\(summary.fallbackRate.map { String(format: "%.1f%%", $0 * 100) } ?? "n/a"))")
    }

    /// A backend whose models have their own limits can be listed again with another model, and a
    /// used-up model moves runs to the next model on the same backend; a shared quota (Copilot's
    /// premium requests) still skips every entry of the backend.
    @MainActor
    private static func testPerModelFallback() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(BackendLimitTracker.modelScope(.claudeCode, model: "claude-opus-5-5") == "opus"
                     && BackendLimitTracker.modelScope(.claudeCode, model: "default") == nil)
        precondition(BackendLimitTracker.modelScope(.antigravity, model: "gemini-4-argon-high") == "argon"
                     && BackendLimitTracker.modelScope(.antigravity, model: "gemini-3.8-flash-medium") == "gemini"
                     && BackendLimitTracker.modelScope(.antigravity, model: "claude-sonnet-5-5-low") == "claude-gpt")
        precondition(BackendLimitTracker.modelScope(.antigravity, model: "") == "gemini", "Auto runs on Gemini")
        precondition(BackendLimitTracker.modelScope(.copilot, model: "gpt-5.6-sol") == nil, "Copilot's premium requests are one pool")
        precondition(BackendLimitTracker.antigravityScope(group: "Gemini 4 Argon") == "argon"
                     && BackendLimitTracker.antigravityScope(group: "Claude and GPT models") == "claude-gpt"
                     && BackendLimitTracker.antigravityScope(group: "Gemini models") == "gemini")
        precondition(BackendLimitTracker.claudeScope(window: "seven_day_opus") == "opus"
                     && BackendLimitTracker.claudeScope(window: "five_hour") == nil)

        let argon = FallbackEntry(backend: "Antigravity", model: "gemini-4-argon-high")
        let flash = FallbackEntry(backend: "Antigravity", model: "gemini-3.8-flash-medium")
        let agyClaude = FallbackEntry(backend: "Antigravity", model: "claude-sonnet-5-5-low")
        let sonnet = FallbackEntry(backend: "Claude Code", model: "claude-sonnet-5-5")
        let tracker = BackendLimitTracker()
        tracker.markLimited(.antigravity, model: argon.model, message: "Argon limit reached",
                            report: UsageLimitReport(code: "usage/argon-weekly", resetsAt: now.addingTimeInterval(3_600), scope: "argon"), now: now)
        precondition(tracker.limitedUntil(.antigravity, now: now) == nil, "the backend's other models still run")
        precondition(tracker.limitedUntil(.antigravity, model: "gemini-4-argon-high", now: now) == now.addingTimeInterval(3_600)
                     && tracker.limitedUntil(.antigravity, model: "gemini-4-argon-low", now: now) != nil,
                     "Argon's efforts share its group's limit")
        precondition(tracker.limitedUntil(.antigravity, model: flash.model, now: now) == nil)
        precondition(tracker.scopeLimits(now: now) == [.init(backend: .antigravity, scope: "argon", until: now.addingTimeInterval(3_600))])
        let chain = [flash, sonnet]
        precondition(BackendFallback.next(after: .antigravity, model: argon.model, chain: chain, homeRun: false, tracker: tracker, now: now) == flash,
                     "a used-up Argon moves to Antigravity's Flash, not off Antigravity")
        tracker.markLimited(.antigravity, message: "Gemini limit reached",
                            report: UsageLimitReport(code: "usage/gemini-5h", resetsAt: now.addingTimeInterval(7_200), scope: "gemini"), now: now)
        precondition(BackendFallback.next(after: .antigravity, model: argon.model, chain: chain, homeRun: false, tracker: tracker, now: now) == sonnet)
        let copilotChain = [FallbackEntry(backend: "Copilot", model: "gpt-5.6-sol"), FallbackEntry(backend: "Copilot", model: "claude-opus-5.5"),
                            FallbackEntry(backend: "Claude Code")]
        tracker.markLimited(.copilot, message: "monthly", report: UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded",
                                                                                           message: "monthly", now: now), now: now)
        precondition(BackendFallback.next(after: .antigravity, model: argon.model, chain: copilotChain, homeRun: false, tracker: tracker, now: now)
            == copilotChain[2], "Copilot's monthly cap skips every Copilot entry")
        tracker.markLimited(.claudeCode, message: "opus", report: UsageLimitReport(code: "rate_limit/seven_day_opus",
                                                                                  resetsAt: now.addingTimeInterval(600), scope: "opus"), now: now)
        precondition(tracker.limitedUntil(.claudeCode, model: "claude-opus-5-5", now: now) != nil
                     && tracker.limitedUntil(.claudeCode, model: "claude-sonnet-5-5", now: now) == nil,
                     "Claude's weekly Opus limit leaves Sonnet")
        precondition(BackendFallback.next(after: .copilot, model: "gpt-5.6-sol", chain: [FallbackEntry(backend: "Claude Code", model: "claude-opus-5-5"), sonnet],
                                          homeRun: false, tracker: tracker, now: now) == sonnet)
        tracker.clear()
        precondition(tracker.scopeLimits(now: now).isEmpty && tracker.limitedUntil(.copilot, now: now) == nil,
                     "Try every backend again clears model limits too")

        // A list of backends from an older client never collapses a backend's entries.
        let current = [argon, flash, sonnet]
        precondition(AppSettings.entries(forBackends: ["Claude Code", "Antigravity"], current: current, remembered: [:]) == [sonnet, argon, flash],
                     "a reorder keeps both Antigravity models")
        precondition(AppSettings.entries(forBackends: ["Antigravity", "Claude Code", "Antigravity"], current: current, remembered: [:])
            == [argon, sonnet, flash])
        precondition(AppSettings.entries(forBackends: ["Antigravity"], current: current, remembered: [:]) == [argon, flash])
        precondition(AppSettings.entries(forBackends: ["Codex"], current: current,
                                         remembered: ["Codex": SessionModelSelection(model: "gpt-6-luna", effort: "low", contextTier: "")])
            == [FallbackEntry(backend: "Codex", model: "gpt-6-luna", effort: "low")], "a backend added back gets its remembered model")
        precondition(AppSettings.fallbackEntries([argon, argon, FallbackEntry(backend: "Nope"), flash]) == [argon, flash],
                     "the saved chain drops exact repeats and unknown backends")

        let settings = AppSettings.shared
        let saved = settings.dotfileValues
        let savedModels = settings.agyAvailableModels, savedClaude = settings.claudeModelCatalog
        defer {
            settings.applySettings(saved)
            settings.agyAvailableModels = savedModels
            settings.claudeModelCatalog = savedClaude
            BackendLimitTracker.shared.clear()
        }
        settings.agyAvailableModels = ["gemini-4-argon-high", "gemini-4-argon-low", "gemini-3.8-flash-medium", "claude-sonnet-5-5-low"]
        settings.claudeModelCatalog = [CopilotModelInfo(id: "claude-opus-5-5", reasoningEfforts: ["low", "high"]),
                                       CopilotModelInfo(id: "claude-sonnet-5-5", reasoningEfforts: ["low", "high"])]
        settings.backend = .antigravity
        settings.agyModel = argon.model
        // Settings files and older builds: the backend list and per-backend models still describe the chain.
        settings.applySettings(["limitFallbackBackends": ["Antigravity", "Claude Code"],
                                "limitFallbackModels": ["Antigravity": ["model": flash.model, "effort": ""]]])
        precondition(settings.limitFallbackEntries == [flash, FallbackEntry(backend: "Claude Code")], "\(settings.limitFallbackEntries)")
        settings.limitFallbackEntries = [flash, agyClaude, sonnet]
        precondition(settings.limitFallbackBackends == ["Antigravity", "Antigravity", "Claude Code"])
        precondition(settings.limitFallbackModels["Antigravity"]?.model == flash.model, "the first entry is the backend's remembered model")
        let exported = settings.dotfileValues["limitFallbackEntries"] as? [[String: String]]
        precondition(exported?.count == 3 && exported?[1]["model"] == agyClaude.model)
        settings.limitFallbackEntries = []
        precondition(settings.applySettings(["limitFallbackEntries": exported!]).contains("limitFallbackEntries")
                     && settings.limitFallbackEntries == [flash, agyClaude, sonnet], "settings files restore the whole chain")

        // Paired clients: entries with a backend twice, the Mac's own backend with another model.
        BackendLimitTracker.shared.clear()
        var snapshot = UsageFallbackRemote.snapshot(settings: settings)
        precondition(snapshot.backends == ["Antigravity", "Antigravity", "Claude Code"] && snapshot.primary == "Antigravity"
                     && snapshot.primaryChoice?.id == "Antigravity" && snapshot.primaryChoice?.defaultModelID == argon.model
                     && !snapshot.choices.contains { $0.id == "Antigravity" }, "\(snapshot)")
        precondition(snapshot.entries[0].label?.hasPrefix("Antigravity · ") == true && snapshot.entries[0].limitedUntil == nil)
        func post(_ body: [String: Any]) throws -> UsageFallbackSnapshot {
            try UsageFallbackRemote.apply(body.merging(["revision": snapshot.revision]) { $1 }, settings: settings)
        }
        func refused(_ body: [String: Any], _ fragment: String) {
            do {
                _ = try post(body)
                preconditionFailure("expected a refusal mentioning \(fragment)")
            } catch let error as UsageFallbackError {
                precondition(error.status == 400 && error.message.contains(fragment), error.message)
            } catch { preconditionFailure("\(error)") }
        }
        refused(["entries": [["backend": "Antigravity", "model": argon.model]]], "Mac's own backend and model")
        refused(["entries": [["backend": "Antigravity"]]], "Mac's own backend and model")
        refused(["entries": [["backend": "Antigravity", "model": flash.model], ["backend": "Antigravity", "model": flash.model]]], "twice")
        refused(["backends": ["Claude Code", "Claude Code"]], "twice")
        snapshot = try post(["backends": ["Claude Code", "Antigravity"]])
        precondition(settings.limitFallbackEntries == [sonnet, flash, agyClaude], "an older client's reorder keeps both Antigravity models")
        snapshot = try post(["entries": Array(snapshot.entries.map { ["backend": $0.backend, "model": $0.model, "effort": $0.effort,
                                                                       "label": $0.label ?? ""] }.reversed())])
        precondition(settings.limitFallbackEntries == [agyClaude, flash, sonnet], "snapshot entries can be sent back as they are")
        snapshot = try post(["backend": "Claude Code"])
        precondition(settings.limitFallbackEntries == [sonnet, flash],
                     "the oldest clients' pick replaces the first backup and moves that backend's entry up: \(settings.limitFallbackEntries)")
        BackendLimitTracker.shared.markLimited(.antigravity, message: "Gemini limit",
                                               report: UsageLimitReport(code: "usage/gemini-5h", resetsAt: Date().addingTimeInterval(3_600), scope: "gemini"))
        snapshot = UsageFallbackRemote.snapshot(settings: settings)
        precondition(snapshot.limited.isEmpty && snapshot.limitedModels.first?.scope == "gemini"
                     && snapshot.limitedModels.first?.backend == "Antigravity",
                     "a model limit isn't shown as the whole backend's: \(snapshot.limitedModels)")
        precondition(snapshot.entries.first { $0.model == flash.model }?.limitedUntil != nil
                     && snapshot.entries.first { $0.backend == "Claude Code" }?.limitedUntil == nil)
        BackendLimitTracker.shared.clear()

        // `cantrip config`: a backend listed twice with different models.
        let manager = SessionManager()
        defer { withExtendedLifetime(manager) {} }
        let host = HostControl(manager: manager)
        let configured = host.handle(["command": "config", "set": [
            "limitFallbackBackends": "agy:gemini-3.8-flash-medium, agy:claude-sonnet-5-5-low, claude:claude-sonnet-5-5:high"]])
        precondition(configured["error"] == nil && settings.limitFallbackEntries
                     == [flash, agyClaude, FallbackEntry(backend: "Claude Code", model: "claude-sonnet-5-5", effort: "high")], "\(configured)")
        let twice = host.handle(["command": "config", "set": ["limitFallbackBackends": "agy:gemini-3.8-flash-medium, agy:gemini-3.8-flash-medium"]])
        precondition((twice["error"] as? String)?.contains("twice") == true)

        // A run on Antigravity Argon whose group is used up continues on Antigravity Flash.
        settings.limitFallbackEntries = [flash, sonnet]
        let agy = LimitBackend(), claude = LimitBackend(), copilot = LimitBackend()
        let chat = ChatSession(copilotBackend: copilot, backendOverrides: [.antigravity: agy, .claudeCode: claude])
        chat.submitRemote("argon task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 1 }
        precondition(chat.fallbackModel == nil, "the tab starts on its own model")
        agy.sink?(.textDelta("partial work"))
        agy.sink?(.usageLimit(UsageLimitReport(code: "usage/argon-weekly", resetsAt: Date().addingTimeInterval(3_600), scope: "argon")))
        agy.sink?(.failure("Out of Argon quota"))
        try await waitForJournalTest { agy.requests.count == 2 }
        precondition(claude.requests.isEmpty && chat.fallbackModel?.selection?.model == flash.model,
                     "the task continues on Antigravity with Flash: \(String(describing: chat.fallbackModel))")
        precondition(agy.requests[1].prompt.contains("argon task"))
        precondition(BackendLimitTracker.shared.limitedUntil(.antigravity) == nil
                     && BackendLimitTracker.shared.limitedUntil(.antigravity, model: argon.model) != nil)
        let flashLabel = settings.fallbackRun(for: flash).label
        precondition(chat.messages.contains { $0.role == .error && $0.text.contains("Continuing this task with \(flashLabel)") },
                     "the note names the backend and model")
        agy.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }
        chat.submitRemote("next task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 3 }
        precondition(chat.fallbackModel?.selection?.model == flash.model && claude.requests.isEmpty
                     && chat.deliveryStatus?.contains("is at its usage limit") == true,
                     "new messages start on Flash while Argon is used up")
        agy.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }
        // A limit for the whole backend moves the next run off Antigravity.
        chat.submitRemote("third task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 4 }
        agy.sink?(.usageLimit(UsageLimitReport(code: "usage/all", resetsAt: Date().addingTimeInterval(3_600))))
        agy.sink?(.failure("Antigravity is out of quota"))
        try await waitForJournalTest { claude.requests.count == 1 }
        precondition(agy.requests.count == 4, "every Antigravity entry is skipped")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }
        print("Usage limit backups: a backend listed again with another model, per-model and shared limits, older clients and API passed")
    }

    /// A successful usage read that shows room in the quota window behind a limit lifts it, a
    /// refused run's included (2026-12-19: Claude Code stayed skipped until its old 5-hour reset
    /// after a plan upgrade, though the reads showed room from 11:39). A refusal is stronger than
    /// a reading: a read overrules one only when it was requested afterwards and shows clear room,
    /// and only once per limit. Missing data, other windows and other scopes lift nothing.
    @MainActor
    static func testUsageReadLiftsLimits() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let fiveHour = t0.addingTimeInterval(5 * 3_600), week = t0.addingTimeInterval(4 * 86_400)
        func claude(_ windows: [(String, Double)]) -> Result<ClaudeAccountUsage, Error> {
            .success(ClaudeAccountUsage(plan: "max", windows: windows.map { id, used in
                ClaudeLimitWindow(id: id, percentUsed: used, resetsAt: ISODate.string(from: id == "five_hour" ? fiveHour : week),
                                  severity: nil, lockedReason: nil)
            }))
        }
        func refusal(_ window: String, resets: Date) -> UsageLimitReport {
            UsageLimitReport(code: "rate_limit/\(window)", resetsAt: resets,
                             scope: BackendLimitTracker.claudeScope(window: window), window: window)
        }
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackEntries)
        defer { (settings.backend, settings.limitFallbackEntries) = saved }
        settings.backend = .copilot
        settings.limitFallbackEntries = [FallbackEntry(backend: BackendKind.claudeCode.rawValue)]

        // (a) The incident: Claude refuses on the 5-hour window, reads confirm it full, then a read
        //     shows room. The limit lifts with that read, and the paired clients' snapshot drops it.
        //     Claude's rejected rate-limit event names the window the refusal is about.
        let scratch = UsageTracker(quotaLoader: { _ in }, claudeLoader: nil, antigravityLoader: { nil }, codexLoader: { nil })
        func event(_ type: String, _ status: String, resets: Date) -> [String: Any] {
            ["rate_limit_info": ["resetsAt": resets.timeIntervalSince1970, "rateLimitType": type, "status": status]]
        }
        let rejected = ClaudeCodeBackend.rateLimitEvent(event("five_hour", "rejected", resets: fiveHour), tracker: scratch)
        precondition(rejected == refusal("five_hour", resets: fiveHour) && rejected?.window == "five_hour" && rejected?.scope == nil
                     && ClaudeCodeBackend.rateLimitEvent(event("seven_day_opus", "rejected", resets: week), tracker: scratch)
                         == refusal("seven_day_opus", resets: week),
                     "\(String(describing: rejected))")
        // Leave no rejected window behind for the tests that follow.
        precondition(ClaudeCodeBackend.rateLimitEvent(event("five_hour", "allowed", resets: fiveHour), tracker: scratch) == nil)
        let a = UsageReads(clock: t0)
        a.limits.markLimited(.claudeCode, model: "opus", message: "Claude usage limit reached.", report: rejected, now: t0)
        a.claude = claude([("five_hour", 100), ("seven_day", 40)])
        try await a.read()
        precondition(a.limits.limitedUntil(.claudeCode, now: a.clock) == fiveHour
                     && !a.limits.blockedOnlyByReading(.claudeCode, now: a.clock),
                     "a read that still shows the window full keeps the refusal's limit")
        var snapshot = UsageFallbackRemote.snapshot(settings: settings, tracker: a.limits, now: a.clock)
        precondition(snapshot.limited.map(\.backend) == ["Claude Code"] && snapshot.limited.first?.until == ISODate.string(from: fiveHour)
                     && snapshot.entries.first?.limitedUntil == ISODate.string(from: fiveHour)
                     && snapshot.entries.first?.limitedUntilLabel != nil, "\(snapshot.limited)")
        let limitedRevision = snapshot.revision
        a.claude = claude([("five_hour", 20), ("seven_day", 40)])
        try await a.read()
        precondition(a.limits.limitedUntil(.claudeCode, model: "claude-opus-5-5", now: a.clock) == nil
                     && a.limits.routingBlock(.claudeCode, now: a.clock) == nil,
                     "a read with room in the window that set the limit lifts a refused run's limit")
        snapshot = UsageFallbackRemote.snapshot(settings: settings, tracker: a.limits, now: a.clock)
        precondition(snapshot.limited.isEmpty && snapshot.limitedModels.isEmpty
                     && snapshot.entries.first?.backend == "Claude Code" && snapshot.entries.first?.limitedUntil == nil
                     && snapshot.entries.first?.limitedUntilLabel == nil && snapshot.revision != limitedRevision,
                     "the usage-fallback snapshot no longer has the 'limited until' entry: \(snapshot.limited) \(snapshot.entries)")
        print("(a) refusal, then a read with room: lifted; snapshot limited=\(snapshot.limited.count) entry.limitedUntil=\(snapshot.entries.first?.limitedUntil ?? "nil")")

        // (b) A failed, timed-out or signed-out read lifts nothing, on any backend.
        let b = UsageReads(clock: t0)
        b.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0)
        b.limits.markLimited(.codex, message: "limit", report: UsageLimitReport(code: "codex/usageLimitExceeded", resetsAt: fiveHour,
                                                                                window: "codex/primary"), now: t0)
        b.limits.markLimited(.copilot, message: "quota", report: UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded",
                                                                                          message: "quota", now: t0), now: t0)
        b.limits.markLimited(.antigravity, message: "limit", report: UsageLimitReport(code: "usage/argon-weekly", resetsAt: week,
                                                                                      scope: "argon", window: "argon-weekly"), now: t0)
        let before = BackendKind.allCases.map { b.limits.limitedUntil($0, model: $0 == .antigravity ? "gemini-4-argon-high" : nil, now: t0) }
        for failure in [ClaudeUsageError.timeout, .signedOut, .expired, .response] {
            b.claude = .failure(failure)
            b.copilot = .failure(failure == .signedOut ? CopilotQuotaError.authentication : CopilotQuotaError.timeout)
            b.antigravity = .failure(failure == .timeout ? AntigravityUsageError.timeout : AntigravityUsageError.response)
            b.codex = .failure(failure == .signedOut ? CodexUsageError.response : CodexUsageError.unavailable)
            try await b.read()
            precondition(b.tracker.copilotUsage.claude?.error != nil && b.tracker.copilotUsage.error != nil)
            let after = BackendKind.allCases.map { b.limits.limitedUntil($0, model: $0 == .antigravity ? "gemini-4-argon-high" : nil, now: b.clock) }
            precondition(after == before && after.compactMap { $0 }.count == 4, "a \(failure) read lifts nothing: \(after)")
        }
        print("(b) failed, timed-out, expired and signed-out reads: all 4 backends still limited")

        // (c) Scope matching. Claude's weekly Opus limit is lifted only by the Opus window; the
        //     5-hour and weekly windows lift only the whole backend's limit, each its own.
        let c = UsageReads(clock: t0)
        c.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0)
        c.limits.markLimited(.claudeCode, message: "limit", report: refusal("seven_day_opus", resets: week), now: t0)
        c.claude = claude([("seven_day", 10), ("seven_day_sonnet", 10)])
        try await c.read()
        precondition(c.limits.limitedUntil(.claudeCode, now: c.clock) == fiveHour
                     && c.limits.limitedUntil(.claudeCode, model: "claude-opus-5-5", now: c.clock) == week,
                     "the weekly and Sonnet windows speak for neither the 5-hour limit nor Opus's")
        c.claude = claude([("five_hour", 10), ("seven_day", 10), ("seven_day_opus", 100)])
        try await c.read()
        precondition(c.limits.limitedUntil(.claudeCode, now: c.clock) == nil
                     && c.limits.limitedUntil(.claudeCode, model: "claude-opus-5-5", now: c.clock) == week
                     && c.limits.limitedUntil(.claudeCode, model: "claude-sonnet-5-5", now: c.clock) == nil,
                     "the 5-hour window lifts the whole backend's limit and leaves Opus's")
        c.limits.markLimited(.claudeCode, message: "limit", report: refusal("seven_day", resets: week), now: c.clock)
        c.claude = claude([("five_hour", 10), ("seven_day", 100), ("seven_day_opus", 10)])
        try await c.read()
        precondition(c.limits.limitedUntil(.claudeCode, model: "claude-sonnet-5-5", now: c.clock) == week
                     && c.limits.scopeLimits(now: c.clock).isEmpty,
                     "the Opus window lifts Opus's limit and leaves the whole backend's weekly one")
        // Antigravity: a group's window lifts that group's limit; a refused run's whole-backend
        // limit names no group, so no reading matches it.
        let quota = "Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s."
        func bucket(_ id: String, _ remaining: Double) -> AntigravityLimitBucket {
            AntigravityLimitBucket(id: id, name: id, window: "weekly", remainingPercent: remaining, resetsAt: ISODate.string(from: week))
        }
        func groups(_ rows: [(String, String, Double)]) -> Result<AntigravityAccountUsage, Error> {
            .success(AntigravityAccountUsage(groups: rows.map { AntigravityLimitGroup(name: $0.0, models: nil, buckets: [bucket($0.1, $0.2)]) }))
        }
        let agy = UsageReads(clock: t0)
        agy.limits.markLimited(.antigravity, model: "gemini-4-neon-xhigh", message: quota, now: t0)
        let argonFull = AntigravityLimitGroup(name: "Gemini 4 Argon", models: nil, buckets: [bucket("argon-weekly", 0)])
        agy.limits.markLimited(.antigravity, model: "gemini-4-argon-high", message: quota,
                               report: UsageTracker.antigravityReport(argonFull), now: t0)
        agy.antigravity = groups([("Gemini models", "gemini-weekly", 100), ("Claude and GPT models", "claude-gpt-weekly", 100)])
        try await agy.read()
        precondition(agy.limits.limitedUntil(.antigravity, now: agy.clock) == t0.addingTimeInterval(4 * 3_600 + 44 * 60 + 53)
                     && agy.limits.scopeLimits(now: agy.clock).map(\.scope) == ["argon"],
                     "other groups' room lifts neither the whole-backend limit nor Argon's")
        agy.antigravity = groups([("Gemini models", "gemini-weekly", 100), ("Gemini 4 Argon", "argon-weekly", 60)])
        try await agy.read()
        precondition(agy.limits.scopeLimits(now: agy.clock).isEmpty && agy.limits.limitedUntil(.antigravity, now: agy.clock) != nil,
                     "Argon's own window lifts Argon's limit; the unscoped whole-backend limit waits for its reset")
        print("(c) scopes: Claude five_hour/seven_day lift only the whole backend, seven_day_opus only Opus; Antigravity per group, whole-backend limit untouched")

        // (d) Codex: a refusal names the full window from its snapshot. A running tab's partial
        //     update without that window lifts nothing; one that carries it with room does.
        let codexReset = t0.addingTimeInterval(3 * 86_400)
        let report = CodexBackend.usageLimit(from: ["codexErrorInfo": "usageLimitExceeded"], rateLimits: [
            "primary": ["usedPercent": 35, "windowDurationMins": 300, "resetsAt": fiveHour.timeIntervalSince1970],
            "secondary": ["usedPercent": 100, "windowDurationMins": 10_080, "resetsAt": codexReset.timeIntervalSince1970],
        ])
        precondition(report?.window == "codex/secondary" && report?.resetsAt == codexReset, "\(String(describing: report))")
        let d = UsageReads(clock: t0)
        d.limits.markLimited(.codex, model: "gpt-6-luna", message: "You've hit your usage limit.", report: report, now: t0)
        d.clock = t0.addingTimeInterval(120)
        func codexWindow(_ slot: String, _ used: Double) -> CodexLimitWindow {
            CodexLimitWindow(id: "codex/\(slot)", usedPercent: used, windowMinutes: slot == "primary" ? 300 : 10_080,
                             resetsAt: ISODate.string(from: slot == "primary" ? fiveHour : codexReset), limitName: nil)
        }
        d.tracker.applyCodex(.success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 5)])), merging: true)
        precondition(d.limits.limitedUntil(.codex, now: d.clock) == codexReset,
                     "a merged update without the weekly window says nothing about it")
        d.tracker.applyCodex(.failure(CodexUsageError.response), merging: true)
        precondition(d.limits.limitedUntil(.codex, now: d.clock) == codexReset)
        d.tracker.applyCodex(.success(CodexAccountUsage(plan: nil, windows: [codexWindow("secondary", 30)])), merging: true)
        precondition(d.limits.limitedUntil(.codex, now: d.clock) == nil, "the weekly window itself, with room, lifts it")
        print("(d) Codex merged update without the limit's window: still limited; with it at 30% used: lifted")

        // (e) A lagging read. The read lifts, a run is refused again, and the same kind of reading
        //     doesn't lift a second time: one failed attempt, not one every refresh.
        let e = UsageReads(clock: t0)
        e.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0)
        e.claude = claude([("five_hour", 90)])
        try await e.read()
        precondition(e.limits.limitedUntil(.claudeCode, now: e.clock) == nil, "the first read with room lifts")
        e.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: e.clock.addingTimeInterval(30))
        try await e.read()
        precondition(e.limits.limitedUntil(.claudeCode, now: e.clock) == fiveHour, "the same reading doesn't lift the restored limit")
        e.claude = claude([("five_hour", 5)])
        try await e.read()
        try await e.read()
        precondition(e.limits.limitedUntil(.claudeCode, now: e.clock) == fiveHour && !e.limits.blockedOnlyByReading(.claudeCode, now: e.clock),
                     "no later reading lifts it either: it waits for its reset")
        precondition(e.limits.limitedUntil(.claudeCode, now: fiveHour.addingTimeInterval(1)) == nil, "the reset time still ends it")
        // The same holds when the lifted limit was only a reading's.
        let e2 = UsageReads(clock: t0)
        e2.claude = claude([("five_hour", 100)])
        try await e2.read()
        precondition(e2.limits.blockedOnlyByReading(.claudeCode, now: e2.clock))
        e2.claude = claude([("five_hour", 97)])
        try await e2.read()
        precondition(e2.limits.limitedUntil(.claudeCode, now: e2.clock) == fiveHour,
                     "3% left isn't room, even for a reading's own limit (it re-set the limit every few reads)")
        e2.claude = claude([("five_hour", 95)])
        try await e2.read()
        precondition(e2.limits.limitedUntil(.claudeCode, now: e2.clock) == nil, "a reading's limit lifts once a read shows 5% unused")
        e2.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: e2.clock.addingTimeInterval(30))
        e2.claude = claude([("five_hour", 40)])
        try await e2.read()
        precondition(e2.limits.limitedUntil(.claudeCode, now: e2.clock) == fiveHour, "refused after a read's lift: readings no longer lift it")
        // A new window after the reset starts clean: its refusal can be overruled once again.
        let next = fiveHour.addingTimeInterval(600), nextReset = fiveHour.addingTimeInterval(5 * 3_600)
        e.clock = next
        e.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: nextReset), now: next)
        try await e.read()
        precondition(e.limits.limitedUntil(.claudeCode, now: e.clock) == nil, "the next window's limit is a new one")
        print("(e) lagging read: lifted once, refused again, then 3 more reads with room left it limited until its reset")

        // The margin and the order. 97% used after a refusal is rounding or lag, not room; a read
        // requested before the refusal describes the account as it was.
        let f = UsageReads(clock: t0)
        f.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0)
        f.claude = claude([("five_hour", 97)])
        try await f.read()
        precondition(f.limits.limitedUntil(.claudeCode, now: f.clock) == fiveHour, "3% left doesn't overrule a refusal")
        f.claude = .success(ClaudeAccountUsage(plan: "max", windows: [
            ClaudeLimitWindow(id: "five_hour", percentUsed: 20, resetsAt: ISODate.string(from: fiveHour), severity: nil, lockedReason: "limit")]))
        try await f.read()
        precondition(f.limits.limitedUntil(.claudeCode, now: f.clock) == fiveHour, "a window the API still locks has no room")
        f.claude = claude([("five_hour", 95)])
        try await f.read()
        precondition(f.limits.limitedUntil(.claudeCode, now: f.clock) == nil, "5% left does")
        var held: ((Result<ClaudeAccountUsage, Error>) -> Void)?
        var clock = t0
        let order = BackendLimitTracker()
        let slow = UsageTracker(quotaLoader: { $0(.failure(CopilotQuotaError.timeout)) }, claudeLoader: { held = $0 },
                                antigravityLoader: { nil }, codexLoader: { nil }, quotaClock: { clock }, limits: order)
        slow.refreshQuotas()
        order.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0.addingTimeInterval(2))
        clock = t0.addingTimeInterval(5)
        held?(claude([("five_hour", 20)]))
        try await Task.sleep(for: .milliseconds(40))
        precondition(order.limitedUntil(.claudeCode, now: clock) == fiveHour, "a read requested before the refusal can't overrule it")
        clock = t0.addingTimeInterval(300)
        slow.refreshQuotas()
        held?(claude([("five_hour", 20)]))
        try await Task.sleep(for: .milliseconds(40))
        precondition(order.limitedUntil(.claudeCode, now: clock) == nil, "the next read, requested after it, does")

        // No reset time, no window: the one-hour default cooldown. No reading names its quota, so
        // none lifts it; it ends on its own. A refusal that names its window is still matched.
        let g = UsageReads(clock: t0)
        let silent = CodexBackend.usageLimit(from: ["codexErrorInfo": "usageLimitExceeded"], rateLimits: nil)
        precondition(silent?.resetsAt == nil && silent?.window == nil)
        g.limits.markLimited(.codex, model: "gpt-6-luna", message: "You've hit your usage limit.", report: silent, now: t0)
        g.limits.markLimited(.claudeCode, message: "limit", report: UsageLimitReport(code: "rate_limit/five_hour", resetsAt: t0.addingTimeInterval(-60),
                                                                                    window: "five_hour"), now: t0)
        g.codex = .success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 12), codexWindow("secondary", 30)]))
        g.claude = claude([("five_hour", 0)])
        try await g.read()
        precondition(g.limits.limitedUntil(.codex, now: g.clock) == t0.addingTimeInterval(BackendLimitTracker.defaultCooldown),
                     "a cooldown limit isn't lifted by a read")
        precondition(g.limits.limitedUntil(.claudeCode, now: g.clock) == nil,
                     "a refusal that named its window but no usable reset is lifted by that window")
        precondition(g.limits.limitedUntil(.codex, now: t0.addingTimeInterval(BackendLimitTracker.defaultCooldown + 1)) == nil)
        // Seen live on 2026-12-19: Codex refuses with no window (the hour's cooldown), then a read
        // shows the monthly window full and the limit runs to that window's reset. The limit now
        // waits on that window, so room in it lifts the limit, on a refusal's terms.
        let g2 = UsageReads(clock: t0)
        g2.limits.markLimited(.codex, model: "gpt-6-luna", message: "You've hit your usage limit.", report: silent, now: t0)
        g2.codex = .success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 12), codexWindow("secondary", 100)]))
        try await g2.read()
        precondition(g2.limits.limitedUntil(.codex, now: g2.clock) == codexReset && !g2.limits.blockedOnlyByReading(.codex, now: g2.clock),
                     "the read's full window sets when the refusal's limit ends")
        g2.codex = .success(CodexAccountUsage(plan: "pro", windows: [codexWindow("primary", 12), codexWindow("secondary", 97)]))
        try await g2.read()
        precondition(g2.limits.limitedUntil(.codex, now: g2.clock) == codexReset, "still a refusal: 3% left doesn't overrule it")
        g2.codex = .success(CodexAccountUsage(plan: "pro", windows: [codexWindow("primary", 12), codexWindow("secondary", 25)]))
        try await g2.read()
        precondition(g2.limits.limitedUntil(.codex, now: g2.clock) == nil, "room in the window the limit waited on lifts it")
        // A refusal whose own reset is later than the full window's keeps waiting for it: the
        // window the read shows isn't the one that sets the end.
        let g3 = UsageReads(clock: t0)
        g3.limits.markLimited(.codex, message: "You've hit your usage limit. Try again in 6 days.", now: t0)
        g3.codex = .success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 100)]))
        try await g3.read()
        g3.codex = .success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 10), codexWindow("secondary", 10)]))
        try await g3.read()
        precondition(g3.limits.limitedUntil(.codex, now: g3.clock) == t0.addingTimeInterval(6 * 86_400),
                     "an unnamed limit with a later reset of its own isn't lifted by another window's room")

        // Copilot: the monthly allowance's refusal is lifted by the allowance having room; a
        // bucket with no count and no percentage says nothing, and neither does overage alone.
        func allowance(remaining: Double?, percent: Double?, unlimited: Bool = false, overage: Bool? = false) -> Result<CopilotAccountUsage, Error> {
            .success(CopilotAccountUsage(login: nil, plan: "pro", buckets: [
                CopilotQuotaBucket(id: "premium_interactions", billingMode: "monthly", isUnlimited: unlimited, remainingPercent: percent,
                                   entitlement: 300, remaining: remaining, overage: 0, overageAllowed: overage,
                                   resetAt: "2027-02-01T00:00:00Z", observedAt: nil)]))
        }
        let h = UsageReads(clock: t0)
        let monthly = UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded", message: "monthly quota", now: t0)
        precondition(monthly?.window == "premium_interactions")
        h.limits.markLimited(.copilot, message: "monthly quota", report: monthly, now: t0)
        for silentRead in [allowance(remaining: nil, percent: nil), allowance(remaining: 0, percent: 0, overage: true),
                           allowance(remaining: 6, percent: nil)] {
            h.copilot = silentRead
            try await h.read()
            precondition(h.limits.limitedUntil(.copilot, now: h.clock) != nil, "no amount, overage alone and 2% left don't overrule the refusal")
        }
        h.copilot = allowance(remaining: 120, percent: nil)
        try await h.read()
        precondition(h.limits.limitedUntil(.copilot, now: h.clock) == nil, "120 of 300 left lifts it")
        h.limits.markLimited(.copilot, message: "weekly", report: UsageLimit.copilotReport(
            errorType: "rate_limit", errorCode: "user_weekly_rate_limited", message: "Try again in 3 hours.", now: h.clock), now: h.clock)
        h.copilot = allowance(remaining: nil, percent: nil, unlimited: true)
        try await h.read()
        precondition(h.limits.limitedUntil(.copilot, now: h.clock) != nil, "the weekly rate limit isn't the allowance the read shows")

        // Outages and the signed-out state aren't usage limits: a read with room leaves them.
        let o = UsageReads(clock: t0)
        o.limits.setUnavailable(.claudeCode, reason: "Claude Code isn't signed in on the Mac")
        o.limits.markLimited(.claudeCode, message: "limit", report: refusal("five_hour", resets: fiveHour), now: t0)
        o.limits.markOutage(.codex, reason: "HTTP 503", now: t0.addingTimeInterval(299))
        o.limits.markOutage(.claudeCode, model: "claude-opus-5-5", modelSpecific: true, reason: "model unavailable", now: t0.addingTimeInterval(299))
        o.claude = claude([("five_hour", 10)])
        o.codex = .success(CodexAccountUsage(plan: "plus", windows: [codexWindow("primary", 12)]))
        try await o.read()
        precondition(o.limits.usageLimitedUntil(.claudeCode, now: o.clock) == nil
                     && o.limits.limitedUntil(.claudeCode, now: o.clock) == .distantFuture
                     && o.limits.routingBlock(.claudeCode, now: o.clock) == .signedOut("Claude Code isn't signed in on the Mac"),
                     "the usage limit lifts; signed out stays signed out")
        o.limits.setUnavailable(.claudeCode, reason: nil)
        precondition(o.limits.outageState(.codex, now: o.clock)?.reason == "HTTP 503"
                     && o.limits.outageState(.claudeCode, model: "claude-opus-5-5", now: o.clock) != nil
                     && o.limits.activeOutages(now: o.clock).count == 2, "outages keep their cooldowns")
        print("margin, order, cooldown, Copilot, outage and signed-out cases passed")

        // The log names each lift's backend and scope in the usage-limit style.
        try await Task.sleep(nanoseconds: 300_000_000) // Log writes on its own queue.
        let log = ((try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        let lines = log.filter { $0.contains("usage-limit: ") && ($0.contains("limit lifted") || $0.contains("stays limited") || $0.contains("was refused after")) }
        print(lines.suffix(24).map { String($0.drop { $0 != "]" }.dropFirst(2)) }.joined(separator: "\n"))
        let until = ISODate.string(from: fiveHour)
        precondition(lines.contains { $0.hasSuffix("usage-limit: Claude Code (all models) limit lifted: a usage read shows five_hour at 20% used; "
                                                   + "it was set by a refused run until \(until)") }, "the incident's lift is logged")
        precondition(lines.contains { $0.contains("usage-limit: Claude Code (opus models) limit lifted: a usage read shows seven_day_opus at 10% used") }
                     && lines.contains { $0.contains("usage-limit: Antigravity (argon models) limit lifted: a usage read shows argon-weekly at 40% used") }
                     && lines.contains { $0.contains("usage-limit: Codex (all models) limit lifted: a usage read shows codex/secondary at 30% used") }
                     && lines.contains { $0.contains("usage-limit: Codex (all models) limit lifted: a usage read shows codex/secondary at 25% used; it was set by a refused run") }
                     && lines.contains { $0.contains("usage-limit: Copilot (all models) limit lifted: a usage read shows premium_interactions at 60% used") },
                     "each lift names its backend and scope")
        precondition(lines.contains { $0.contains("usage-limit: Claude Code (all models) was refused after a usage read lifted its limit; "
                                                  + "usage reads won't lift it again before \(until)") }
                     && lines.contains { $0.contains("usage-limit: Claude Code (all models) stays limited until \(until): a usage read shows five_hour at 90% used, "
                                                     + "but a run was refused after an earlier reading lifted this limit") }
                     && lines.contains { $0.contains("a usage read shows five_hour at 97% used, but a refused run needs 5% of the window unused") },
                     "a held-back lift says why, once")
        print("Usage reads lift limits: refusal overruled once by clear room, scopes matched, missing data ignored, outages and sign-in untouched")
    }

    /// Paired clients read and set the fallbacks, and clear limits, through /api/v1/usage-fallback.
    @MainActor
    private static func testUsageFallbackAPI() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackBackends)
        defer { (settings.backend, settings.limitFallbackBackends) = saved; BackendLimitTracker.shared.clear() }
        settings.backend = .claudeCode
        settings.limitFallbackBackends = []
        BackendLimitTracker.shared.clear()
        BackendLimitTracker.shared.markLimited(.claudeCode, message: "Claude AI usage limit reached|\(Int(Date().timeIntervalSince1970) + 3_600)")

        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        defer { withExtendedLifetime(manager) {} }
        let port = Int.random(in: 20_000...45_000), token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func call(_ method: String = "GET", _ body: [String: Any]? = nil, authorized: Bool = true) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/usage-fallback")!)
            request.httpMethod = method
            if authorized { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
            let (data, response) = try await client.data(for: request)
            return ((response as! HTTPURLResponse).statusCode,
                    ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:])
        }

        let loaded = try await call()
        let choices = (loaded.1["choices"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        let limited = loaded.1["limited"] as? [[String: Any]] ?? []
        precondition(loaded.0 == 200 && loaded.1["backend"] as? String == "" && (loaded.1["backends"] as? [String])?.isEmpty == true
                     && loaded.1["primary"] as? String == "Claude Code"
                     && !choices.contains("Claude Code") && choices.contains("Copilot")
                     && limited.first?["backend"] as? String == "Claude Code",
                     "GET lists the choices without the Mac's own backend, and who is limited: \(loaded)")
        let revision = loaded.1["revision"] as? String ?? ""
        let anonymous = try await call(authorized: false)
        let itself = try await call("POST", ["revision": revision, "backend": "Claude Code"])
        let stale = try await call("POST", ["revision": "stale", "backend": "Copilot"])
        precondition(anonymous.0 == 401, "Pairing is required")
        precondition(itself.0 == 400, "A backend can't fall back on itself")
        precondition(stale.0 == 409, "A stale revision is refused")
        let unknown = try await call("POST", ["revision": revision, "backends": ["Copilot", "Nope"]])
        let twice = try await call("POST", ["revision": revision, "backends": ["Copilot", "Copilot"]])
        precondition(unknown.0 == 400 && twice.0 == 400, "The chain names known backends, each once")
        let chain = try await call("POST", ["revision": revision, "backends": ["Codex", "Copilot"]])
        precondition(chain.0 == 200 && chain.1["backends"] as? [String] == ["Codex", "Copilot"]
                     && chain.1["backend"] as? String == "Codex" && settings.limitFallbackBackends == ["Codex", "Copilot"],
                     "POST saves the chain in order: \(chain)")
        // An older client sends one backend: it replaces the first backup and keeps the rest.
        let set = try await call("POST", ["revision": chain.1["revision"] as? String ?? "", "backend": "Copilot"])
        precondition(set.0 == 200 && set.1["backend"] as? String == "Copilot" && settings.limitFallbackBackends == ["Copilot"],
                     "An older client's pick replaces the first backup and isn't listed twice: \(set)")
        let two = try await call("POST", ["revision": set.1["revision"] as? String ?? "", "backends": ["Copilot", "Codex"]])
        let antigravity = try await call("POST", ["revision": two.1["revision"] as? String ?? "", "backend": "Antigravity"])
        precondition(antigravity.0 == 200 && settings.limitFallbackBackends == ["Antigravity", "Codex"],
                     "An older client's pick replaces only the first backup: \(antigravity)")
        let cleared = try await call("POST", ["revision": antigravity.1["revision"] as? String ?? "", "resetLimits": true])
        precondition(cleared.0 == 200 && (cleared.1["limited"] as? [Any])?.isEmpty == true
                     && BackendLimitTracker.shared.limitedUntil(.claudeCode) == nil,
                     "resetLimits lets every backend be tried again: \(cleared)")
        // Each backup's model and effort, from the backend's real lists.
        let savedCatalog = settings.claudeModelCatalog
        let savedModels = settings.limitFallbackModels
        let savedCodex = settings.codexAvailableModels
        defer {
            settings.claudeModelCatalog = savedCatalog; settings.limitFallbackModels = savedModels
            settings.codexAvailableModels = savedCodex
        }
        settings.backend = .copilot
        settings.claudeModelCatalog = [CopilotModelInfo(id: "claude-opus-5-5", reasoningEfforts: ["low", "high"])]
        settings.codexAvailableModels = [CodexModel(id: "gpt-6-luna", displayName: "GPT-6-Luna", efforts: ["low", "max"],
                                                    defaultEffort: "low", isDefault: true)]
        let offered = try await call()
        let claudeChoice = (offered.1["choices"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "Claude Code" }
        let codexChoice = (offered.1["choices"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "Codex" }
        let remoteChoice = (offered.1["choices"] as? [[String: Any]] ?? []).first { $0["id"] as? String == "Copilot Remote" }
        // The tiers come first, then the backend's own models.
        let claudeAll = claudeChoice?["models"] as? [[String: Any]] ?? []
        let codexAll = codexChoice?["models"] as? [[String: Any]] ?? []
        precondition(claudeAll.prefix(3).compactMap { $0["id"] as? String } == ["fast", "standard", "deep"]
                     && codexAll.prefix(3).compactMap { $0["id"] as? String } == ["fast", "standard", "deep"]
                     && codexAll[2]["label"] as? String == "Deep (GPT-6-Luna)",
                     "Each backend's tiers lead its models, labeled with what they run: \(codexAll)")
        let claudeModels = Array(claudeAll.dropFirst(3)), codexModels = Array(codexAll.dropFirst(3))
        precondition(claudeModels.first?["id"] as? String == "claude-opus-5-5"
                     && claudeModels.first?["efforts"] as? [String] == ["low", "high"]
                     && codexModels.first?["id"] as? String == "gpt-6-luna" && codexModels.first?["efforts"] as? [String] == ["low", "max"]
                     && remoteChoice != nil && remoteChoice?["models"] == nil,
                     "Choices list each backend's real models and efforts, none for a backend without a picker: \(offered.1)")
        var rev = offered.1["revision"] as? String ?? ""
        let fake = try await call("POST", ["revision": rev, "entries": [["backend": "Claude Code", "model": "claude-fake-9"]]])
        let badEffort = try await call("POST", ["revision": rev, "entries": [["backend": "Claude Code", "model": "claude-opus-5-5", "effort": "medium"]]])
        let codexModel = try await call("POST", ["revision": rev, "entries": [["backend": "Codex", "model": "gpt-5"]]])
        precondition(fake.0 == 400 && badEffort.0 == 400 && codexModel.0 == 400,
                     "Only models and efforts the backend offers are accepted")
        let entries = try await call("POST", ["revision": rev, "entries": [
            ["backend": "Claude Code", "model": "claude-opus-5-5", "effort": "high"], ["backend": "Codex"]]])
        let savedEntries = entries.1["entries"] as? [[String: Any]]
        precondition(entries.0 == 200 && settings.limitFallbackBackends == ["Claude Code", "Codex"]
                     && settings.limitFallbackModels["Claude Code"] == SessionModelSelection(model: "claude-opus-5-5", effort: "high", contextTier: "")
                     && savedEntries?.first?["model"] as? String == "claude-opus-5-5"
                     && savedEntries?.first?["effort"] as? String == "high" && savedEntries?.last?["model"] as? String == "",
                     "POST entries saves the chain with each backup's model and effort: \(entries)")
        // A backup can be pinned to a tier, saved by its name; its effort is checked against the tier's model.
        rev = entries.1["revision"] as? String ?? ""
        let tierEffort = try await call("POST", ["revision": rev, "entries": [["backend": "Codex", "model": "deep", "effort": "high"]]])
        precondition(tierEffort.0 == 400, "gpt-6-luna takes low or max here")
        let tiered = try await call("POST", ["revision": rev, "entries": [
            ["backend": "Claude Code", "model": "claude-opus-5-5", "effort": "high"], ["backend": "Codex", "model": "Deep", "effort": "max"]]])
        let tieredEntry = (tiered.1["entries"] as? [[String: Any]])?.last
        precondition(tiered.0 == 200 && tieredEntry?["model"] as? String == "deep"
                     && tieredEntry?["label"] as? String == "Codex · Deep · GPT-6-Luna · max",
                     "\(tiered)")
        precondition(settings.fallbackRun(for: settings.limitFallbackEntries[1]).tier == .deep)
        let untiered = try await call("POST", ["revision": tiered.1["revision"] as? String ?? "", "entries": [
            ["backend": "Claude Code", "model": "claude-opus-5-5", "effort": "high"], ["backend": "Codex"]]])
        precondition(untiered.0 == 200)
        // A client that only edits the order keeps the chosen models.
        rev = untiered.1["revision"] as? String ?? ""
        let reordered = try await call("POST", ["revision": rev, "backends": ["Codex", "Claude Code"]])
        let kept = (reordered.1["entries"] as? [[String: Any]])?.last
        precondition(reordered.0 == 200 && kept?["backend"] as? String == "Claude Code" && kept?["model"] as? String == "claude-opus-5-5",
                     "Reordering through backends keeps each backup's model: \(reordered)")
        rev = reordered.1["revision"] as? String ?? ""
        let older = try await call("POST", ["revision": rev, "backend": "Claude Code"])
        precondition(older.0 == 200 && settings.limitFallbackModels["Claude Code"]?.model == "claude-opus-5-5",
                     "An older client's single pick keeps the model too")
        // `cantrip config`: name:model:effort sets a backup's model and effort; a bare name keeps it.
        let host = HostControl(manager: manager)
        let configured = host.handle(["command": "config", "set": ["limitFallbackBackends": "claude:claude-opus-5-5:low, codex"]])
        precondition(configured["error"] == nil && settings.limitFallbackBackends == ["Claude Code", "Codex"]
                     && settings.limitFallbackModels["Claude Code"] == SessionModelSelection(model: "claude-opus-5-5", effort: "low", contextTier: ""),
                     "cantrip config sets the chain with a backup's model and effort: \(configured)")
        let listed = (configured["settings"] as? [String: Any])?["limitFallbackModels"] as? [String: [String: String]]
        precondition(listed?["Claude Code"]?["effort"] == "low", "config lists the chosen models")
        _ = host.handle(["command": "config", "set": ["limitFallbackBackends": "codex, claude"]])
        precondition(settings.limitFallbackModels["Claude Code"]?.model == "claude-opus-5-5", "A bare name keeps the saved model")
        let wrong = host.handle(["command": "config", "set": ["limitFallbackBackends": "claude:claude-fake-1"]])
        precondition((wrong["error"] as? String)?.contains("doesn't offer claude-fake-1") == true,
                     "config refuses a model the backend doesn't offer: \(wrong)")
        settings.backend = .claudeCode
        let current = try await call()

        let off = try await call("POST", ["revision": current.1["revision"] as? String ?? "", "backend": ""])
        precondition(off.0 == 200 && settings.limitFallbackBackends.isEmpty, "\"\" turns every backup off")
        let ready = try await call()
        precondition(ready.1["backend"] as? String == "" && (ready.1["backends"] as? [String])?.isEmpty == true,
                     "Reads back the saved value")
    }
}
