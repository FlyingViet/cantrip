import Foundation

extension SessionTabTests {
    /// A limit that names its model blocks only that model: Claude's "You've hit your Fable limit"
    /// (2026-12-20/21) left Opus running, yet Cantrip skipped all of Claude Code until 8 PM and sent
    /// tabs to Antigravity. A refusal naming no model still covers the whole backend, a usage read
    /// lifts only its own scope, and a read at (or rounding to) 100% used never lifts a limit.
    @MainActor
    static func testPerModelUsageLimits() async throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let eightPM = t0.addingTimeInterval(9 * 3_600), week = t0.addingTimeInterval(4 * 86_400)
        let fable = "claude-fable-5-2", opus = "claude-opus-5-5"
        let refusalText = "You've hit your Fable limit · resets 8pm (America/Los_Angeles). Switch to another model, "
            + "or manage usage credits at https://claude.ai/settings/usage?from=cc_cli_limit_message, to continue."
        // What Claude Code sent: a rejected rate-limit event on an account-wide window, and the text naming Fable.
        let event = UsageLimitReport(code: "rate_limit/seven_day_overage_included", resetsAt: eightPM,
                                     window: "seven_day_overage_included")

        // (1) The wording alone is recognised, and names Fable's scope.
        precondition(UsageLimit.isLimitError(refusalText) && UsageLimit.namedModel(in: refusalText) == "Fable",
                     "\(String(describing: UsageLimit.namedModel(in: refusalText)))")
        if case .usageLimit = BackendFailoverClassifier.classify(errorText: refusalText) {} else {
            preconditionFailure("a Fable limit is a usage limit")
        }
        for generic in ["You've hit your usage limit.", "You've hit your weekly limit · resets Mon", "Claude AI usage limit reached|1800032400",
                        "You've hit the context limit"] {
            precondition(UsageLimit.namedModel(in: generic) == nil, "names no model: \(generic)")
        }
        precondition(BackendLimitTracker.refusalScope(.claudeCode, model: fable, message: refusalText, report: event) == "fable"
                     && BackendLimitTracker.refusalScope(.claudeCode, model: opus, message: "You've hit your Opus limit", report: nil) == "opus"
                     && BackendLimitTracker.refusalScope(.claudeCode, model: nil, message: "You've hit your Mythos limit", report: nil) == "fable")
        print("(1) 'hit your Fable limit' is a usage limit scoped to fable; generic wording names no model")

        // (2) A Fable-scoped refusal leaves Opus (and Sonnet, Haiku) usable on Claude Code.
        let a = BackendLimitTracker()
        a.markLimited(.claudeCode, model: fable, message: refusalText, report: event, now: t0)
        precondition(a.limitedUntil(.claudeCode, model: fable, now: t0) == eightPM, "Fable is limited until 8 PM")
        precondition(a.limitedUntil(.claudeCode, now: t0) == nil && a.routingBlock(.claudeCode, now: t0) == nil
                     && a.limitedUntil(.claudeCode, model: opus, now: t0) == nil
                     && a.limitedUntil(.claudeCode, model: "opus", now: t0) == nil
                     && a.limitedUntil(.claudeCode, model: "claude-sonnet-5-5", now: t0) == nil,
                     "Opus, Sonnet and the backend as a whole stay usable")
        precondition(a.scopeLimits(now: t0) == [.init(backend: .claudeCode, scope: "fable", until: eightPM)])
        // A wording-only refusal (no structured report) is scoped the same way.
        let a2 = BackendLimitTracker()
        a2.markLimited(.claudeCode, model: fable, message: refusalText, now: t0)
        precondition(a2.limitedUntil(.claudeCode, model: fable, now: t0) != nil
                     && a2.limitedUntil(.claudeCode, model: opus, now: t0) == nil, "wording alone scopes it too")
        print("(2) Fable refusal: fable limited until \(ISODate.string(from: eightPM)); opus/sonnet/backend usable")

        // (3) A refusal that names no model keeps today's whole-backend limit.
        let b = BackendLimitTracker()
        b.markLimited(.claudeCode, model: fable, message: "You've hit your usage limit · resets 8pm",
                      report: UsageLimitReport(code: "rate_limit/five_hour", resetsAt: eightPM, window: "five_hour"), now: t0)
        precondition(b.limitedUntil(.claudeCode, model: opus, now: t0) == eightPM && b.limitedUntil(.claudeCode, now: t0) == eightPM
                     && b.scopeLimits(now: t0).isEmpty, "no model named: every Claude model waits")
        let b2 = BackendLimitTracker()
        b2.markLimited(.codex, model: "gpt-6-luna", message: "You've hit your usage limit.", now: t0)
        precondition(b2.limitedUntil(.codex, model: "gpt-6-sol", now: t0) != nil, "Codex without a model named stays backend-wide")
        // Codex and Copilot scope per model only when the refusal names the run's model and no account window.
        let b3 = BackendLimitTracker()
        b3.markLimited(.codex, model: "gpt-6-luna", message: "Rate limit reached for gpt-6-luna. Try again in 2 hours.", now: t0)
        precondition(b3.limitedUntil(.codex, model: "gpt-6-luna", now: t0) != nil && b3.limitedUntil(.codex, model: "gpt-6-sol", now: t0) == nil
                     && b3.limitedUntil(.codex, now: t0) == nil, "Codex refusal naming its model limits only that model")
        let b4 = BackendLimitTracker()
        b4.markLimited(.copilot, model: "gpt-6-luna", message: "quota exceeded for gpt-6-luna",
                       report: UsageLimit.copilotReport(errorType: "quota", errorCode: "quota_exceeded", message: "quota", now: t0), now: t0)
        precondition(b4.limitedUntil(.copilot, model: "claude-opus-5-5", now: t0) != nil,
                     "Copilot's premium allowance is the account's, whatever model it names")
        print("(3) no model named: Claude and Codex limited as a whole; Codex naming its model: only that model; Copilot allowance: whole")

        // (4) Failover tries the same backend's next eligible model in the chain before another backend.
        let chain = [FallbackEntry(backend: BackendKind.antigravity.rawValue, model: "gemini-4-neon-xhigh"),
                     FallbackEntry(backend: BackendKind.claudeCode.rawValue, model: "opus", effort: "high")]
        let next = BackendFallback.next(after: .claudeCode, model: fable, chain: chain, homeRun: false, tracker: a, now: t0)
        precondition(next == chain[1], "Fable's limit fails over to Claude Code · opus first: \(String(describing: next))")
        let wide = BackendFallback.next(after: .claudeCode, model: fable, chain: chain, homeRun: false, tracker: b, now: t0)
        precondition(wide == chain[0], "a whole-backend limit goes to the next backend in order: \(String(describing: wide))")
        let notes = BackendFallback.modelLimitNotes(tracker: a, now: t0, label: { kind, scope in
            UsageFallbackRemote.shortScopeLabel(kind, scope: scope)
        }, available: { kind in kind == .claudeCode ? ["Opus"] : [] })
        precondition(notes == ["Claude Code · Fable limited until \(BackendFallback.untilLabel(eightPM, now: t0)); Opus available"], "\(notes)")
        print("(4) failover after Fable's limit: \(next!.backend) · \(next!.model); note: \(notes[0])")

        // (5) A usage read lifts only its own scope.
        let c = UsageReads(clock: t0)
        c.limits.markLimited(.claudeCode, model: fable, message: refusalText, report: event, now: t0)
        c.limits.markLimited(.claudeCode, model: opus, message: "limit",
                             report: UsageLimitReport(code: "rate_limit/seven_day_opus", resetsAt: week, scope: "opus",
                                                      window: "seven_day_opus"), now: t0)
        func claude(_ windows: [(String, Double)]) -> Result<ClaudeAccountUsage, Error> {
            .success(ClaudeAccountUsage(plan: "max", windows: windows.map {
                ClaudeLimitWindow(id: $0.0, percentUsed: $0.1, resetsAt: ISODate.string(from: week), severity: nil, lockedReason: nil)
            }))
        }
        c.claude = claude([("five_hour", 5), ("seven_day", 10), ("seven_day_overage_included", 10), ("seven_day_opus", 20)])
        try await c.read()
        precondition(c.limits.limitedUntil(.claudeCode, model: opus, now: c.clock) == nil, "the Opus window lifts Opus's limit")
        precondition(c.limits.limitedUntil(.claudeCode, model: fable, now: c.clock) == eightPM,
                     "account-wide windows and Opus's say nothing about Fable's limit")
        print("(5) read with room in five_hour/seven_day/opus: opus lifted, fable still limited")

        // (6) A read at (or rounding to) 100% used never lifts a limit (gemini-5h, 2026-12-20/21:
        //     0.4% left counted as 'not used up' and the limit flapped every few reads).
        let fiveH = t0.addingTimeInterval(11 * 3_600)
        func gemini(_ remaining: Double) -> Result<AntigravityAccountUsage, Error> {
            .success(AntigravityAccountUsage(groups: [AntigravityLimitGroup(name: "Gemini models", models: nil, buckets: [
                AntigravityLimitBucket(id: "gemini-5h", name: "gemini-5h", window: "5h", remainingPercent: remaining,
                                       resetsAt: ISODate.string(from: fiveH))])]))
        }
        let d = UsageReads(clock: t0)
        d.antigravity = gemini(0)
        try await d.read()
        precondition(d.limits.limitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: d.clock) == fiveH)
        var flaps = 0
        for remaining in [0.4, 0, 0.6, 1.2, 0, 0.3] {
            d.antigravity = gemini(remaining)
            try await d.read()
            if d.limits.limitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: d.clock) == nil { flaps += 1 }
        }
        precondition(flaps == 0, "a read at 99-100% used lifted the gemini limit \(flaps) times")
        let e = UsageReads(clock: t0)
        e.limits.markLimited(.antigravity, model: "gemini-4-neon-xhigh", message: "limit",
                             report: UsageLimitReport(code: "usage/gemini-5h", resetsAt: fiveH, scope: "gemini", window: "gemini-5h"), now: t0)
        e.antigravity = gemini(0.4)
        try await e.read()
        precondition(e.limits.limitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: e.clock) == fiveH, "a refusal holds too")
        d.antigravity = gemini(40)
        try await d.read()
        precondition(d.limits.limitedUntil(.antigravity, model: "gemini-4-neon-xhigh", now: d.clock) == nil, "real room still lifts it")
        print("(6) gemini-5h reads at 100/99.6/99.4/98.8% used: 0 lifts in 6 reads; 60% used: lifted")
        print("per-model usage limits: all checks passed")
    }
}
