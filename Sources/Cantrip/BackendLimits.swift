import Foundation

/// Recognizes a backend error that means the account's plan is used up for now (Claude's
/// 5-hour and weekly limits, Copilot's premium requests, Codex and Gemini quotas), as opposed
/// to a failure retrying the same backend could fix. Backends that send a structured error
/// (Copilot's `session.error`, Claude's `rate_limit` and `billing_error`) report it as a
/// `UsageLimitReport`; the phrases are only the last resort for CLIs that don't.
enum UsageLimit {
    /// Lowercased phrases each CLI uses. Generic "limit reached" is left out on purpose:
    /// "Context limit reached" means the conversation is full, not the plan.
    static let phrases = [
        "usage limit", "hit your limit", "session limit", "weekly limit", "5-hour limit",
        "five-hour limit", "monthly limit", "out of extra usage", "premium request",
        "hit a rate limit", "weekly rate limit", "user_weekly_rate_limited",
        "quota exceeded", "exceeded your quota", "exceeded your current quota", "insufficient_quota",
        "no quota", "resource_exhausted", "exhausted your capacity", "usage_limit_reached",
        "credit balance is too low",
    ]

    /// Copilot's `session.error` categories that mean the plan, not the request, is the problem.
    /// `errorCode` narrows it ("quota_exceeded", "user_weekly_rate_limited", ...).
    static func copilotReport(errorType: String?, errorCode: String?, message: String,
                              now: Date = Date()) -> UsageLimitReport? {
        guard let errorType, ["quota", "rate_limit"].contains(errorType) else { return nil }
        var resets = resetDate(in: message, now: now)
        // The monthly premium-request allowance resets on the 1st at 00:00 UTC; skipping
        // Copilot for only the default hour would fail again every hour until then.
        if resets == nil, errorType == "quota", errorCode == "quota_exceeded" {
            resets = startOfNextMonthUTC(after: now)
        }
        // `quota_exceeded` is the premium-request allowance the usage read shows as its main bucket.
        return UsageLimitReport(code: [errorType, errorCode].compactMap { $0 }.joined(separator: "/"),
                                resetsAt: resets,
                                window: errorType == "quota" && errorCode == "quota_exceeded" ? "premium_interactions" : nil)
    }

    static func startOfNextMonthUTC(after date: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        guard let month = calendar.dateInterval(of: .month, for: date) else { return nil }
        return month.end
    }

    static func isLimitError(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return phrases.contains { lowered.contains($0) } || saysQuotaReached(lowered) || namedModel(in: text) != nil
    }

    /// Model families a refusal can name ("You've hit your Fable limit").
    static let modelWords = ["fable", "mythos", "opus", "sonnet", "haiku", "gemini", "argon", "claude", "gpt", "codex", "o3", "o4"]

    private static let namedLimitRegex = try! NSRegularExpression(
        pattern: #"\bhit (?:your|the) ([a-z0-9][a-z0-9 .\-]{0,40}?) (?:usage |weekly |session |rate |5-hour |daily )?limit\b"#,
        options: .caseInsensitive
    )

    /// The model a refusal says is used up ("Fable" in "You've hit your Fable limit"), or nil when
    /// it names none ("hit your usage limit", "hit your weekly limit").
    static func namedModel(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = namedLimitRegex.firstMatch(in: text, range: range),
              let name = Range(match.range(at: 1), in: text).map({ String(text[$0]) }) else { return nil }
        let words = name.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard words.contains(where: { word in modelWords.contains { word.hasPrefix($0) } }) else { return nil }
        return name.trimmingCharacters(in: .whitespaces)
    }

    /// Quotas that belong to the machine or a service the task touches, not the AI plan
    /// ("Disk quota reached" from a tool the run called).
    private static let foreignQuotaWords = [
        "disk quota", "storage quota", "file quota", "inode quota", "mailbox quota", "memory quota", "edquot",
    ]

    private static let quotaReachedRegex = try! NSRegularExpression(
        pattern: #"\bquota\s+(?:has\s+been\s+|was\s+|is\s+)?reached\b"#
    )

    /// Plan-quota wording that isn't one fixed phrase, such as Antigravity's "Individual quota
    /// reached. Please upgrade your subscription to increase your limits. Resets in 4h44m53s.":
    /// a quota said to be reached, an upgrade offered to lift a limit, or a limit or quota that
    /// "resets in" a stated time. `lowered` is already lowercased.
    private static func saysQuotaReached(_ lowered: String) -> Bool {
        guard lowered.contains("quota") || lowered.contains("limit"),
              !foreignQuotaWords.contains(where: { lowered.contains($0) }) else { return false }
        if lowered.contains("individual quota")
            || quotaReachedRegex.firstMatch(in: lowered, range: NSRange(lowered.startIndex..., in: lowered)) != nil {
            return true
        }
        if ["upgrade your subscription", "upgrade your plan", "upgrade to increase"].contains(where: { lowered.contains($0) }) {
            return true
        }
        return duration(after: ["resets in ", "reset in "], in: lowered) != nil
    }

    /// When the limit lifts, if the message says: Claude's `…limit reached|<epoch>` form,
    /// "try again in 2 hours 5 minutes" (Copilot, Codex) or "Resets in 4h44m53s" (Antigravity).
    static func resetDate(in text: String, now: Date = Date()) -> Date? {
        if let bar = text.lastIndex(of: "|"),
           let epoch = TimeInterval(text[text.index(after: bar)...].trimmingCharacters(in: .whitespacesAndNewlines)),
           epoch > now.timeIntervalSince1970 {
            return Date(timeIntervalSince1970: epoch)
        }
        return duration(after: ["try again in ", "resets in ", "reset in "], in: text.lowercased())
            .map { now.addingTimeInterval($0) }
    }

    /// "4h44m53s", "45m", "1d 2h": each part optional, in day-hour-minute-second order.
    private static let compactDurationRegex = try! NSRegularExpression(
        pattern: #"^\s*(?:(\d+)\s*d(?![a-z]))?\s*(?:(\d+)\s*h(?![a-z]))?\s*(?:(\d+)\s*m(?![a-z]))?\s*(?:(\d+(?:\.\d+)?)\s*s(?![a-z]))?"#
    )

    /// Seconds named right after the first of `anchors` in `lowered`, spelled out ("2 hours and
    /// 5 minutes") or compact ("4h44m53s"); nil when no anchor is followed by a positive duration.
    private static func duration(after anchors: [String], in lowered: String) -> TimeInterval? {
        for anchor in anchors {
            guard let start = lowered.range(of: anchor) else { continue }
            let rest = lowered[start.upperBound...]
            let units: [(String, TimeInterval)] = [("day", 86_400), ("hour", 3_600), ("minute", 60), ("second", 1)]
            var seconds: TimeInterval = 0
            let words = rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            var index = 0
            while index + 1 < words.count, let value = Double(words[index]),
                  let unit = units.first(where: { words[index + 1].hasPrefix($0.0) }) {
                seconds += value * unit.1
                index += 2
                if index < words.count, words[index] == "and" { index += 1 }
            }
            if seconds == 0 {
                let compact = String(rest)
                if let match = compactDurationRegex.firstMatch(in: compact, range: NSRange(compact.startIndex..., in: compact)) {
                    for (group, scale) in [(1, 86_400.0), (2, 3_600.0), (3, 60.0), (4, 1.0)] {
                        if let range = Range(match.range(at: group), in: compact), let value = Double(compact[range]) {
                            seconds += value * scale
                        }
                    }
                }
            }
            if seconds > 0 { return seconds }
        }
        return nil
    }
}

/// How a backend failure should be routed across configured fallback models and subscriptions.
enum BackendFailureKind: Equatable {
    /// Plan/quota/rate limit (uses reset time or 1-hour usage cooldown).
    case usageLimit(UsageLimitReport?)
    /// Specific requested model unavailable/disabled/not found on this backend (model-scoped cooldown;
    /// escalates to whole-backend outage if >=2 distinct models fail on the same backend).
    case modelUnavailable(reason: String)
    /// Whole-backend outage, HTTP 5xx, timeout/hung stream, CLI crash/disconnect, auth failure,
    /// or upstream connection error while the Mac is online.
    case providerOutage(reason: String)
    /// Non-failover error (context window full, user cancellation, Cantrip policy/privacy refusal,
    /// or the Mac itself is offline).
    case nonFailover
}

/// Deterministic classifier distinguishing failover-eligible provider/model outages and usage limits
/// from non-failover errors (context limit, policy denial, user cancel, or local offline state).
enum BackendFailoverClassifier {
    private static let contextFullPhrases = [
        "context limit", "context_limit", "context length exceeded", "maximum context length",
        "prompt is too long", "input is too long", "too many tokens", "request too large",
    ]

    private static let cancelledPhrases = [
        "cancelled by user", "stopped by user", "the request was cancelled", "the task was cancelled",
    ]

    private static let nonFailoverPhrases = contextFullPhrases + cancelledPhrases + [
        "act on my behalf", "cantrip didn't check", "stop hook held", "private local",
        "no cloud fallback", "set to local only", "already has a running turn",
        "run history could not be saved", "could not prepare secure", "could not deliver",
        "tried to use a tool, which these calls don't allow",
        "tool loop exceeded", "token budget for the model's window",
        "messages must be", "unsupported message role", "this endpoint is tool-free",
    ]

    private static let modelUnavailablePhrases = [
        "model_not_found", "model not found", "no such model", "unknown model",
        "model unavailable", "model is unavailable", "model is currently unavailable",
        "model is not available", "model not available", "model is disabled",
        "not supported for this account", "does not have access to model",
    ]

    private static let serverOutagePhrases = [
        "http 500", "http 502", "http 503", "http 504", "http 529",
        "status 500", "status 502", "status 503", "status 504", "status 529",
        "status code 500", "status code 502", "status code 503", "status code 504", "status code 529",
        "500 internal server", "502 bad gateway", "503 service unavailable", "504 gateway timeout",
        "bad gateway", "service unavailable", "service_unavailable", "bad_gateway",
        "internal server error", "server_error", "gateway timeout", "overloaded",
        "overloaded_error", "temporarily unavailable", "temporary backend outage",
        "provider outage", "upstream error", "upstream connect", "api error",
        "timed out", "timeout", "didn't answer", "did not answer", "went quiet",
        "no response for ", "session disconnected", "disconnected before finishing",
        "stopped unexpectedly", "exited with status", "exited with code", "exited unexpectedly",
        "failed to launch", "failed to start", "couldn't find the", "not found. install",
        "process has no input", "could not write message", "invalid response from",
        "connection closed", "stream ended unexpectedly", "ended without an answer",
        "returned an empty answer", "finished without an answer", "copilot session failed",
        "codex couldn't finish", "codex isn't running", "codex refused", "could not complete the request",
        "terminated by signal", "crashed", "outage",
    ]

    private static let networkOutagePhrases = [
        "fetch failed", "enotfound", "econnreset", "econnrefused", "etimedout", "eai_again",
        "enetunreach", "ehostunreach", "enetdown", "getaddrinfo", "socket hang up",
        "network error", "connection reset", "connection was lost", "could not connect to the server",
        "und_err", "ssl error", "tls handshake", "broken pipe",
    ]

    private static let modelQuotedUnavailableRegex = try! NSRegularExpression(
        pattern: #"model\s+["'`]?[^"'`\n]{1,120}["'`]?\s+(?:is\s+)?(?:currently\s+)?(?:not\s+available|unavailable|not\s+found|disabled)"#,
        options: .caseInsensitive
    )

    private static let http5xxRegex = try! NSRegularExpression(
        pattern: #"(?:^|[^0-9])(50[0234]|529)(?:$|[^0-9])"#
    )

    /// True when a Copilot `session.error` came from upstream/model/auth/quota rather than a broken local bridge.
    static func isUpstreamSessionError(errorType: String?, errorCode: String?, statusCode: Int?, message: String) -> Bool {
        if let statusCode, (500...599).contains(statusCode) || statusCode == 401 || statusCode == 403 || statusCode == 404 || statusCode == 429 {
            return true
        }
        if let type = errorType?.lowercased(),
           ["quota", "rate_limit", "authentication", "authorization", "model", "server", "upstream", "timeout", "network"].contains(type) {
            return true
        }
        if let code = errorCode?.lowercased(),
           code.contains("model") || code.contains("quota") || code.contains("rate") || code.contains("auth")
            || code.contains("unavailable") || code.contains("overloaded") || code.contains("timeout") || code.contains("50") {
            return true
        }
        switch classify(errorText: message, usageLimitReport: nil, isOnline: true) {
        case .usageLimit, .modelUnavailable, .providerOutage:
            return true
        case .nonFailover:
            return false
        }
    }

    /// How long a backend is skipped after a failure no phrase or error code explains.
    static var unrecognisedCooldown: TimeInterval = 2 * 60

    /// `failClosed` is for an agent turn that failed: a failure nothing here recognises is still a
    /// backend failure and fails over (`providerOutage`). Only the explicit non-failover cases
    /// (context window full, the user's cancel, Cantrip's own refusals, the Mac offline) stay put;
    /// phrases and error codes just refine the kind, cooldown and reset time.
    static func classify(errorText: String, usageLimitReport: UsageLimitReport? = nil,
                         isOnline: Bool = true, failClosed: Bool = false) -> BackendFailureKind {
        let kind = classifyKnown(errorText: errorText, usageLimitReport: usageLimitReport, isOnline: isOnline)
        guard failClosed, kind == .nonFailover, !isExplicitNonFailover(errorText, isOnline: isOnline) else { return kind }
        let blank = errorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return .providerOutage(reason: blank ? "The backend failed without saying why." : shortReason(errorText))
    }

    /// True when `classify(failClosed: true)` failed over only because nothing recognised the error.
    static func isUnrecognised(_ errorText: String, isOnline: Bool = true) -> Bool {
        classifyKnown(errorText: errorText, usageLimitReport: nil, isOnline: isOnline) == .nonFailover
            && !isExplicitNonFailover(errorText, isOnline: isOnline)
    }

    /// The outage cooldown for a failure: shorter when nothing recognised it (nil: the default).
    static func outageCooldown(for errorText: String, isOnline: Bool = true) -> TimeInterval? {
        isUnrecognised(errorText, isOnline: isOnline) ? unrecognisedCooldown : nil
    }

    /// What a message states in words Cantrip knows, for a backend that gives no code for it.
    /// `unknown` for anything else: the phrases that only hint at an outage aren't a stated reason.
    static func reason(statedIn message: String) -> TurnEnd.Reason {
        let lowered = message.lowercased()
        if contextFullPhrases.contains(where: { lowered.contains($0) }) { return .contextFull }
        if cancelledPhrases.contains(where: { lowered.contains($0) }) { return .cancelled }
        switch classifyKnown(errorText: message, usageLimitReport: nil, isOnline: true) {
        case .usageLimit: return .usageLimit
        case .modelUnavailable: return .modelUnavailable
        case .providerOutage where ConsolidationBackend.isAuthenticationFailure(message) || BackendProbes.saysSignedOut(message):
            return .unauthorized
        case .providerOutage, .nonFailover: return .unknown
        }
    }

    /// Routes a failed turn by its stated reason. A reason that doesn't settle it (`unknown`, a
    /// refusal, a denial, a cancel Cantrip didn't ask for) is still read from its message.
    static func classify(_ end: TurnEnd, usageLimitReport: UsageLimitReport? = nil,
                         isOnline: Bool = true, failClosed: Bool = false) -> BackendFailureKind {
        if let usageLimitReport { return .usageLimit(usageLimitReport) }
        switch end.reason {
        case .usageLimit: return .usageLimit(nil)
        case .modelUnavailable: return .modelUnavailable(reason: shortReason(end.message))
        case .contextFull: return .nonFailover
        case .network where !isOnline: return .nonFailover
        case .timedOut, .crashed, .unauthorized, .serverError, .network:
            return isExplicitNonFailover(end.message, isOnline: isOnline) ? .nonFailover
                : .providerOutage(reason: shortReason(end.message))
        case .finished, .refusal, .cancelled, .denied, .outputLimit, .turnLimit, .unknown:
            return classify(errorText: end.message, isOnline: isOnline, failClosed: failClosed)
        }
    }

    /// The outage cooldown for a failed turn: shorter only when neither its reason nor its message explains it.
    static func outageCooldown(for end: TurnEnd, isOnline: Bool = true) -> TimeInterval? {
        switch end.reason {
        case .timedOut, .crashed, .unauthorized, .serverError, .network, .modelUnavailable, .usageLimit: nil
        default: outageCooldown(for: end.message, isOnline: isOnline)
        }
    }

    private static func isExplicitNonFailover(_ errorText: String, isOnline: Bool) -> Bool {
        let lowered = errorText.lowercased()
        return nonFailoverPhrases.contains { lowered.contains($0) }
            || (!isOnline && (networkOutagePhrases + ["network is unreachable", "network connection", "offline"])
                .contains { lowered.contains($0) })
    }

    private static func classifyKnown(errorText: String, usageLimitReport: UsageLimitReport?,
                                      isOnline: Bool) -> BackendFailureKind {
        let trimmed = errorText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let report = usageLimitReport {
            return .usageLimit(report)
        }
        let lowered = trimmed.lowercased()
        if nonFailoverPhrases.contains(where: { lowered.contains($0) }) {
            return .nonFailover
        }
        if UsageLimit.isLimitError(trimmed) {
            return .usageLimit(nil)
        }
        let summary = shortReason(trimmed)
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        if modelUnavailablePhrases.contains(where: { lowered.contains($0) })
            || modelQuotedUnavailableRegex.firstMatch(in: trimmed, range: fullRange) != nil {
            return .modelUnavailable(reason: summary)
        }
        if ConsolidationBackend.isAuthenticationFailure(trimmed) || BackendProbes.saysSignedOut(trimmed) {
            return .providerOutage(reason: summary)
        }
        if serverOutagePhrases.contains(where: { lowered.contains($0) }) {
            return .providerOutage(reason: summary)
        }
        if (lowered.contains("http") || lowered.contains("status") || lowered.contains("error") || lowered.contains("gateway")),
           http5xxRegex.firstMatch(in: trimmed, range: fullRange) != nil {
            return .providerOutage(reason: summary)
        }
        if isOnline, networkOutagePhrases.contains(where: { lowered.contains($0) }) {
            return .providerOutage(reason: summary)
        }
        return .nonFailover
    }

    private static let secretTokenRegex = try! NSRegularExpression(
        pattern: #"(?:Bearer\s+[A-Za-z0-9._\-+/=]+|(?:sk|ghp|gho|ghu|ghs|github_pat|xoxb|xoxp|AIza)[A-Za-z0-9_\-]{10,})"#,
        options: .caseInsensitive
    )

    static func shortReason(_ text: String, limit: Int = 140) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return "backend error" }
        let scrubbed = secretTokenRegex.stringByReplacingMatches(
            in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "[redacted]"
        )
        return scrubbed.count > limit ? String(scrubbed.prefix(limit - 1)) + "…" : scrubbed
    }
}

/// Backends at their usage limit or experiencing a transient outage, app-wide (every tab shares
/// the account), so new messages go straight to the configured fallback instead of failing first.
/// Kept in memory only: after a relaunch each backend is tried again.
///
/// A usage limit ends at its reset time, or earlier when a successful usage read shows room in the
/// quota window that set it (`applyReadings`): a plan upgrade or an early reset is picked up by the
/// next read instead of waiting out the old reset.
final class BackendLimitTracker {
    static let shared = BackendLimitTracker()
    /// How long a backend is skipped when its usage-limit error doesn't say when the limit lifts.
    static var defaultCooldown: TimeInterval = 60 * 60
    /// How long a backend (or model) is skipped after an outage, 5xx, crash, or timeout before probing again.
    static var defaultOutageCooldown: TimeInterval = 5 * 60
    /// How much of a window a usage read must show unused, in percent, to overrule a refused run.
    /// Usage endpoints trail and round (99% shown while runs are still refused), so a reading just
    /// under full isn't proof of room; an upgrade or a reset leaves far more than this.
    static var readOverruleRoom: Double = 5

    struct ScopeLimit: Equatable {
        let backend: BackendKind
        let scope: String
        let until: Date
    }

    struct OutageState: Equatable {
        let backend: BackendKind
        /// Non-nil when only a single model failed (e.g. `Model "x" is not available`).
        let model: String?
        let until: Date
        let reason: String
    }

    enum RoutingBlock: Equatable {
        case signedOut(String)
        case usageLimit(Date)
        case outage(OutageState)

        var until: Date {
            switch self {
            case .signedOut: return .distantFuture
            case .usageLimit(let date): return date
            case .outage(let state): return state.until
            }
        }
    }

    private struct ScopeKey: Hashable {
        let backend: BackendKind
        let scope: String
    }

    private struct ModelOutageKey: Hashable {
        let backend: BackendKind
        let model: String
    }

    /// One quota window as a successful usage read reported it. A window the read didn't carry,
    /// or carried without an amount, is left out: missing data is not evidence of room.
    struct QuotaReading: Equatable {
        /// The window's ID, as `UsageLimitReport.window` names it ("five_hour", "codex/primary").
        let window: String
        /// The model scope the window counts against; nil for the whole backend.
        var scope: String? = nil
        /// Percent of the window still unused (0–100); nil when the read says only "not used up".
        let roomPercent: Double?
        /// The read itself calls the window used up (what makes it `markLimited(predicted:)`).
        let exhausted: Bool
    }

    /// What set a limit, so a usage read can tell whether it speaks about the same quota.
    private struct LimitOrigin {
        /// The window that was used up; nil when nothing said which (wording-only refusals, the
        /// default cooldown). A read never lifts such a limit: it can't match what it can't name.
        var window: String?
        /// When a run was last refused on it; nil for a limit only a usage read set.
        var refusedAt: Date?
        /// Why a reading with room didn't lift it is already in the log.
        var noted = false
    }

    private let lock = NSLock()
    private var limitedUntil: [BackendKind: Date] = [:]
    /// Limits only a usage read reported (scope "" for the whole backend), not a refused run.
    private var predictedLimits: Set<ScopeKey> = []
    private var scopeLimitedUntil: [ScopeKey: Date] = [:]
    /// What set each limit above (scope "" for the whole backend).
    private var origins: [ScopeKey: LimitOrigin] = [:]
    /// Limits a usage read lifted, by window, until the time each would have ended anyway. A run
    /// refused on that window before then proves the reading wrong (`pinned`).
    private var readLifts: [ScopeKey: [String: Date]] = [:]
    /// Windows a run was refused on after a usage read had lifted their limit, until that limit's
    /// reset: the readings trail the provider, so no reading lifts a limit on that window again
    /// before then. Only the reset time or the user's "Try every backend again" ends it.
    private var pinned: [ScopeKey: [String: Date]] = [:]
    private var backendOutage: [BackendKind: OutageState] = [:]
    private var modelOutage: [ModelOutageKey: OutageState] = [:]
    /// Backends a check found signed out (BackendStatusMonitor), with why.
    private var unavailable: [BackendKind: String] = [:]

    /// Marks `kind` unusable (signed out) until a check finds it signed in; nil clears it.
    func setUnavailable(_ kind: BackendKind, reason: String?) {
        let changed: Bool = lock.withLock {
            let before = unavailable[kind]
            unavailable[kind] = reason
            return before != reason
        }
        if changed {
            Log.write("routing: \(kind.rawValue) " + (reason.map { "unavailable (\($0))" } ?? "available again"))
        }
    }

    /// Why `kind` can't be used at all right now (signed out), or nil.
    func unavailableReason(_ kind: BackendKind) -> String? {
        lock.withLock { unavailable[kind] }
    }

    /// The quota a model's requests count against, where the backend keeps one per model: Claude's
    /// model tiers and Antigravity's model groups (Claude and GPT share one, Argon has its own,
    /// everything else, Auto included, is Gemini). nil: the backend's models share one quota.
    static func modelScope(_ kind: BackendKind, model: String) -> String? {
        let slug = model.lowercased()
        switch kind {
        case .claudeCode:
            return claudeFamilies.first { slug.contains($0) }
        case .antigravity:
            if slug.hasPrefix("claude") || slug.hasPrefix("gpt") { return "claude-gpt" }
            return slug.contains("argon") ? "argon" : "gemini"
        default:
            return nil
        }
    }

    /// The scopes a run on `model` waits on: its quota's (`modelScope`), and for Codex and Copilot,
    /// whose models share one quota, the model's own when a refusal named it (`refusalScope`).
    static func limitScopes(_ kind: BackendKind, model: String) -> [String] {
        if let scope = modelScope(kind, model: model) { return [scope] }
        guard [.codex, .copilot, .copilotRemote].contains(kind) else { return [] }
        let id = model.lowercased().trimmingCharacters(in: .whitespaces)
        return id.isEmpty ? [] : ["model:" + id]
    }

    /// Claude's model families, each with its own quota ("You've hit your Fable limit").
    static let claudeFamilies = ["fable", "opus", "sonnet", "haiku"]

    /// The scope a refusal's wording puts its limit in, or nil to keep it on the whole backend.
    /// Only a refusal that names a model ("You've hit your Fable limit") is scoped: Claude's to
    /// that model's family; Antigravity's to the group the named model belongs to; Codex's and
    /// Copilot's to the run's own model when the refusal names it and no account-wide window.
    static func refusalScope(_ kind: BackendKind, model: String?, message: String, report: UsageLimitReport?) -> String? {
        guard let named = UsageLimit.namedModel(in: message)?.lowercased()
                ?? (kind == .codex || kind == .copilot || kind == .copilotRemote ? namedRunModel(model, in: message) : nil)
        else { return nil }
        switch kind {
        case .claudeCode:
            let mythos = named.contains("mythos") ? "fable" : nil   // one model, two names
            return mythos ?? claudeFamilies.first { named.contains($0) }
        case .antigravity:
            guard UsageLimit.modelWords.contains(where: { named.contains($0) }) else { return nil }
            return modelScope(kind, model: named.replacingOccurrences(of: " ", with: "-"))
        case .codex, .copilot, .copilotRemote:
            // A report that names an account-wide window (Copilot's premium allowance) is about
            // the account, whatever model was running.
            guard report?.window == nil, let model, !model.isEmpty,
                  named.contains(model.lowercased()) || model.lowercased().contains(named.replacingOccurrences(of: " ", with: "-"))
            else { return nil }
            return limitScopes(kind, model: model).first
        default:
            return nil
        }
    }

    /// The run's model, when the message quotes its ID ("... limit for gpt-6-luna").
    private static func namedRunModel(_ model: String?, in message: String) -> String? {
        guard let model = model?.lowercased(), !model.isEmpty, message.lowercased().contains(model) else { return nil }
        return model
    }

    /// The scope of an Antigravity `/usage` group, by its name ("Gemini 4 Argon", "Claude and GPT models").
    static func antigravityScope(group name: String) -> String {
        let lowered = name.lowercased()
        if lowered.contains("claude") || lowered.contains("gpt") { return "claude-gpt" }
        return lowered.contains("argon") ? "argon" : "gemini"
    }

    /// The scope of a Claude limit window or rate-limit type ("seven_day_opus"); nil for the
    /// account-wide windows (five_hour, seven_day).
    static func claudeScope(window id: String) -> String? {
        claudeFamilies.first { id.lowercased().contains($0) }
    }

    /// `predicted`: a usage read says the limit is used up, but no run was refused yet. Routing
    /// skips such a backend while another is usable; it never blocks the last one left
    /// (`blockedOnlyByReading`), since only a refusal proves a reading right. A refusal's limit
    /// isn't downgraded by a later reading that still shows its window full; one that shows room
    /// can lift it (`applyReadings`).
    func markLimited(_ kind: BackendKind, model: String? = nil, message: String, report: UsageLimitReport? = nil,
                     predicted: Bool = false, now: Date = Date()) {
        // A refusal that names its model ("You've hit your Fable limit") limits only that model's
        // scope, whatever window the event called rejected: the backend's other models still run.
        var report = report
        if !predicted, report?.scope == nil,
           let scope = Self.refusalScope(kind, model: model, message: message, report: report) {
            report = UsageLimitReport(code: report?.code ?? "wording", resetsAt: report?.resetsAt, scope: scope,
                                      window: report?.window)
        }
        var until = report?.resetsAt.flatMap { $0 > now ? $0 : nil } ?? UsageLimit.resetDate(in: message, now: now)
        var window = report?.window
        if until == nil, kind == .claudeCode, let limit = UsageTracker.shared.rateLimit,
           limit.status == "rejected", limit.resetsAt > now,
           report?.scope == nil || report?.code == "wording" || Self.claudeScope(window: limit.type) == report?.scope {
            until = limit.resetsAt
            // The window Claude last rejected is the one this refusal is about, when it covers every model.
            if window == nil, Self.claudeScope(window: limit.type) == nil { window = limit.type }
        }
        var date = until ?? now.addingTimeInterval(Self.defaultCooldown)
        let key = ScopeKey(backend: kind, scope: report?.scope ?? "")
        var refusedAfterLift = false
        let isPredicted: Bool = lock.withLock {
            let existing = key.scope.isEmpty ? limitedUntil[kind] : scopeLimitedUntil[key]
            let observed = existing.map { $0 > now } == true && !predictedLimits.contains(key)
            let readingSetsEnd = existing.map { date >= $0 } ?? true
            if predicted && observed, let existing { date = max(date, existing) }
            if key.scope.isEmpty { limitedUntil[kind] = date } else { scopeLimitedUntil[key] = date }
            if predicted && !observed { predictedLimits.insert(key) } else { predictedLimits.remove(key) }
            if predicted {
                if !observed {
                    // A reading's limit names the reading's window.
                    origins[key] = LimitOrigin(window: window)
                } else if readingSetsEnd, origins[key]?.window == nil {
                    // A refusal that named no window, and a reading that now shows one full and
                    // sets when the limit ends: that window is what the limit waits on, so a
                    // reading with room in it can lift it, on a refusal's terms.
                    origins[key]?.window = window
                }
                return !observed
            }
            origins[key] = LimitOrigin(window: window, refusedAt: now)
            guard let window else { return false }
            if let lifted = readLifts[key]?[window], lifted > now {
                // Refused on a window a usage read lifted, before that window's old reset: the
                // reading was wrong, and one failed attempt is all it gets to cost.
                readLifts[key]?[window] = nil
                pinned[key, default: [:]][window] = date
                refusedAfterLift = true
            } else if let pin = pinned[key]?[window], pin > now {
                pinned[key]?[window] = max(pin, date)
            }
            return false
        }
        Log.write("usage-limit\(isPredicted ? " (usage read)" : ""): \(kind.rawValue)\(report?.scope.map { " (\($0) models)" } ?? "") limited until "
            + ISODate.string(from: date) + (report.map { " (\($0.code))" } ?? "")
            + (model.map { $0.isEmpty ? "" : " while on \($0)" } ?? ""))
        if refusedAfterLift {
            Log.write("usage-limit: \(Self.limitLabel(kind, scope: key.scope)) was refused after a usage read lifted its limit; "
                + "usage reads won't lift it again before " + ISODate.string(from: date))
        }
    }

    /// "Claude Code (all models)", "Claude Code (opus models)": a limit's backend and scope, for the log.
    private static func limitLabel(_ kind: BackendKind, scope: String) -> String {
        "\(kind.rawValue) (\(scope.isEmpty ? "all" : scope) models)"
    }

    /// Lifts the limits a successful usage read shows room for, and returns them. `readings` are
    /// the windows the read carried; `sentAt` is when the read was requested.
    ///
    /// The rule, per limit on `kind`:
    /// - The reading must be about the quota that set the limit: the same window in the same
    ///   scope. A limit whose window nobody named (a wording-only refusal, the one-hour default
    ///   cooldown) is never lifted by a read, and a window the read left out says nothing. Such
    ///   a limit gets a window only when a later read shows one full and extends the limit to
    ///   that window's reset (`markLimited`).
    /// - A limit only a usage read set is lifted once a read shows at least `readOverruleRoom`
    ///   percent of its window unused: the same kind of evidence, newer. Less is rounding (a
    ///   bucket 0.4% from empty reads "100% used" yet isn't called used up) and would flap.
    /// - A refused run is stronger evidence than a reading. A read overrules it only when it was
    ///   requested after the refusal and shows at least `readOverruleRoom` percent of the window
    ///   unused.
    /// - Once per limit: if a run is refused on the window after a read lifted it, readings trail
    ///   the provider, and no reading lifts that limit again. It ends at its reset time, or when
    ///   the user tries every backend again.
    @discardableResult
    func applyReadings(_ kind: BackendKind, _ readings: [QuotaReading], sentAt: Date, now: Date = Date()) -> [ScopeLimit] {
        var lines: [String] = []
        let lifted: [ScopeLimit] = lock.withLock {
            for key in Set(readLifts.keys).union(pinned.keys) {
                readLifts[key] = readLifts[key].map { $0.filter { $0.value > now } }.flatMap { $0.isEmpty ? nil : $0 }
                pinned[key] = pinned[key].map { $0.filter { $0.value > now } }.flatMap { $0.isEmpty ? nil : $0 }
            }
            var keys = scopeLimitedUntil.keys.filter { $0.backend == kind }.sorted { $0.scope < $1.scope }
            if limitedUntil[kind] != nil { keys.insert(ScopeKey(backend: kind, scope: ""), at: 0) }
            var lifted: [ScopeLimit] = []
            for key in keys {
                guard let until = key.scope.isEmpty ? limitedUntil[kind] : scopeLimitedUntil[key], until > now,
                      var origin = origins[key], let window = origin.window,
                      let reading = readings.first(where: { $0.window == window && ($0.scope ?? "") == key.scope }),
                      !reading.exhausted else { continue }
                // A window shown at (or rounding to) 100% used is still full, whatever set the limit:
                // Antigravity's buckets report a fraction of a percent left as "not used up", and
                // lifting on it re-set the limit on the next read, all night (2026-12-21 gemini-5h).
                if let room = reading.roomPercent, room < Self.readOverruleRoom {
                    if origin.refusedAt == nil { continue }
                }
                let label = Self.limitLabel(kind, scope: key.scope)
                let shown = "\(window) " + (reading.roomPercent.map { String(format: "at %.0f%% used", 100 - $0) } ?? "not used up")
                if let refusedAt = origin.refusedAt {
                    // Requested before the refusal: it describes the account as it was. The next read decides.
                    if sentAt <= refusedAt { continue }
                    var held: String?
                    if pinned[key]?[window] != nil {
                        held = "a run was refused after an earlier reading lifted this limit"
                    } else if let room = reading.roomPercent {
                        if room < Self.readOverruleRoom {
                            held = String(format: "a refused run needs %.0f%% of the window unused to be overruled", Self.readOverruleRoom)
                        }
                    } else {
                        held = "a reading without an amount can't overrule a refused run"
                    }
                    if let held {
                        if !origin.noted {
                            origin.noted = true
                            origins[key] = origin
                            lines.append("usage-limit: \(label) stays limited until \(ISODate.string(from: until)): a usage read shows \(shown), but \(held)")
                        }
                        continue
                    }
                }
                if key.scope.isEmpty { limitedUntil[kind] = nil } else { scopeLimitedUntil[key] = nil }
                predictedLimits.remove(key)
                origins[key] = nil
                readLifts[key, default: [:]][window] = until
                lifted.append(ScopeLimit(backend: kind, scope: key.scope, until: until))
                lines.append("usage-limit: \(label) limit lifted: a usage read shows \(shown); it was set by "
                    + (origin.refusedAt == nil ? "a usage read" : "a refused run") + " until \(ISODate.string(from: until))")
            }
            return lifted
        }
        lines.forEach(Log.write)
        return lifted
    }

    /// When `kind` can be used again: the whole backend's limit, and with `model` also that model's
    /// scope; nil when it can be used now. A signed-out backend is never usable (`.distantFuture`),
    /// so routing, fallback and backups pass it over like a used-up one.
    func limitedUntil(_ kind: BackendKind, model: String? = nil, now: Date = Date()) -> Date? {
        if unavailableReason(kind) != nil { return .distantFuture }
        return usageLimitedUntil(kind, model: model, now: now)
    }

    /// `limitedUntil` for usage limits only, without a signed-out backend's `.distantFuture`.
    func usageLimitedUntil(_ kind: BackendKind, model: String? = nil, now: Date = Date()) -> Date? {
        lock.withLock {
            var dates: [Date] = []
            if let date = limitedUntil[kind] {
                if date > now { dates.append(date) } else { limitedUntil[kind] = nil }
            }
            for scope in model.map({ Self.limitScopes(kind, model: $0) }) ?? [] {
                let key = ScopeKey(backend: kind, scope: scope)
                if let date = scopeLimitedUntil[key] {
                    if date > now { dates.append(date) } else { scopeLimitedUntil[key] = nil }
                }
            }
            return dates.max()
        }
    }

    /// Model scopes at their limit now, soonest reset first.
    func scopeLimits(now: Date = Date()) -> [ScopeLimit] {
        lock.withLock {
            scopeLimitedUntil = scopeLimitedUntil.filter { $0.value > now }
            return scopeLimitedUntil.map { ScopeLimit(backend: $0.key.backend, scope: $0.key.scope, until: $0.value) }
                .sorted { ($0.until, $0.backend.rawValue, $0.scope) < ($1.until, $1.backend.rawValue, $1.scope) }
        }
    }

    /// Marks `kind` (or one specific `model` on `kind`) temporarily unavailable due to an outage,
    /// HTTP 5xx, CLI crash, timeout, or model-unavailable error. If >= 2 distinct models on the
    /// same backend are simultaneously in outage, escalates to a whole-backend outage.
    func markOutage(_ kind: BackendKind, model: String? = nil, modelSpecific: Bool = false,
                    reason: String, cooldown: TimeInterval? = nil, now: Date = Date()) {
        let until = now.addingTimeInterval(cooldown ?? Self.defaultOutageCooldown)
        let short = BackendFailoverClassifier.shortReason(reason)
        let normalized = model?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        var escalated = false
        lock.withLock {
            if modelSpecific, !normalized.isEmpty {
                let state = OutageState(backend: kind, model: normalized, until: until, reason: short)
                modelOutage[ModelOutageKey(backend: kind, model: normalized)] = state
                modelOutage = modelOutage.filter { $0.value.until > now }
                let failedModels = modelOutage.keys.filter { $0.backend == kind }.count
                if failedModels >= 2 {
                    backendOutage[kind] = OutageState(backend: kind, model: nil, until: until, reason: short)
                    escalated = true
                }
            } else {
                backendOutage[kind] = OutageState(backend: kind, model: nil, until: until, reason: short)
            }
        }
        Log.write("outage: \(kind.rawValue)\(modelSpecific && !normalized.isEmpty ? " (\(normalized))" : "") unavailable until "
            + ISODate.string(from: until) + " (\(short))"
            + (escalated ? " — escalated to whole backend" : ""))
    }

    /// Active outage covering `kind` (or `model` on `kind`), lazily pruning expired cooldowns.
    func outageState(_ kind: BackendKind, model: String? = nil, now: Date = Date()) -> OutageState? {
        let normalized = model?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return lock.withLock {
            if let state = backendOutage[kind] {
                if state.until > now { return state }
                backendOutage[kind] = nil
            }
            if !normalized.isEmpty {
                let key = ModelOutageKey(backend: kind, model: normalized)
                if let state = modelOutage[key] {
                    if state.until > now { return state }
                    modelOutage[key] = nil
                }
            }
            return nil
        }
    }

    /// Clears active outage state for `kind` (called automatically when a run succeeds on `kind`).
    func clearOutage(_ kind: BackendKind, model: String? = nil) {
        let normalized = model?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let cleared: Bool = lock.withLock {
            var changed = false
            if backendOutage.removeValue(forKey: kind) != nil { changed = true }
            if normalized.isEmpty {
                let before = modelOutage.count
                modelOutage = modelOutage.filter { $0.key.backend != kind }
                if modelOutage.count != before { changed = true }
            } else if modelOutage.removeValue(forKey: ModelOutageKey(backend: kind, model: normalized)) != nil {
                changed = true
            }
            return changed
        }
        if cleared {
            Log.write("outage: \(kind.rawValue)\(normalized.isEmpty ? "" : " (\(normalized))") recovered")
        }
    }

    /// All currently active outages (whole-backend and per-model), soonest expiry first.
    func activeOutages(now: Date = Date()) -> [OutageState] {
        lock.withLock {
            backendOutage = backendOutage.filter { $0.value.until > now }
            modelOutage = modelOutage.filter { $0.value.until > now }
            let all = Array(backendOutage.values) + Array(modelOutage.values)
            return all.sorted { ($0.until, $0.backend.rawValue, $0.model ?? "") < ($1.until, $1.backend.rawValue, $1.model ?? "") }
        }
    }

    /// Unified routing availability check: signed out, usage-limited, or in outage cooldown.
    func routingBlock(_ kind: BackendKind, model: String? = nil, now: Date = Date()) -> RoutingBlock? {
        if let reason = unavailableReason(kind) { return .signedOut(reason) }
        if let until = usageLimitedUntil(kind, model: model, now: now) { return .usageLimit(until) }
        if let state = outageState(kind, model: model, now: now) { return .outage(state) }
        return nil
    }

    /// True when the only thing keeping `kind` (and `model`) from routing is a usage read's limit.
    func blockedOnlyByReading(_ kind: BackendKind, model: String? = nil, now: Date = Date()) -> Bool {
        guard unavailableReason(kind) == nil, outageState(kind, model: model, now: now) == nil,
              usageLimitedUntil(kind, model: model, now: now) != nil else { return false }
        return lock.withLock {
            var keys: [ScopeKey] = []
            if let date = limitedUntil[kind], date > now { keys.append(ScopeKey(backend: kind, scope: "")) }
            for scope in model.map({ Self.limitScopes(kind, model: $0) }) ?? [] {
                let key = ScopeKey(backend: kind, scope: scope)
                if let date = scopeLimitedUntil[key], date > now { keys.append(key) }
            }
            return !keys.isEmpty && keys.allSatisfy(predictedLimits.contains)
        }
    }

    /// Clears a backend's limits and outages, its model scopes' too, or every limit and outage.
    func clear(_ kind: BackendKind? = nil) {
        lock.withLock {
            if let kind {
                limitedUntil[kind] = nil
                scopeLimitedUntil = scopeLimitedUntil.filter { $0.key.backend != kind }
                predictedLimits = predictedLimits.filter { $0.backend != kind }
                origins = origins.filter { $0.key.backend != kind }
                readLifts = readLifts.filter { $0.key.backend != kind }
                pinned = pinned.filter { $0.key.backend != kind }
                backendOutage[kind] = nil
                modelOutage = modelOutage.filter { $0.key.backend != kind }
            } else {
                limitedUntil.removeAll()
                scopeLimitedUntil.removeAll()
                predictedLimits.removeAll()
                origins.removeAll()
                readLifts.removeAll()
                pinned.removeAll()
                backendOutage.removeAll()
                modelOutage.removeAll()
            }
        }
    }
}

enum BackendFallback {
    /// The backup to use when the backend and model a run is on reached its limit or hit an outage:
    /// the first entry in the configured fallback chain (the same backend's entries first when only
    /// the run's model is at its usage limit) that isn't the one being left, isn't in
    /// `excluding`, and whose backend and model aren't signed out, usage-limited, or in outage
    /// cooldown — or nil to stay put. `model` resolves an entry's "" (default) model. Unattended
    /// Home runs skip Copilot Remote, whose tools Cantrip can't check per action.
    /// `fits` says whether an entry's context window holds the conversation: a usable entry that
    /// fits comes first, then one that doesn't. With `lastResort` (the run's own backend just
    /// failed), an entry blocked only by a usage read is still tried when nothing else is left.
    static func next(after current: BackendKind, model currentModel: String, chain: [FallbackEntry], homeRun: Bool,
                     excluding: Set<FallbackEntry> = [],
                     model resolve: (BackendKind, String) -> String = { $1 },
                     fits: (BackendKind, String) -> Bool = { _, _ in true }, lastResort: Bool = false,
                     tracker: BackendLimitTracker = .shared, now: Date = Date()) -> FallbackEntry? {
        let candidates: [(entry: FallbackEntry, kind: BackendKind, model: String)] = chain.compactMap { entry in
            guard let kind = entry.kind else { return nil }
            let model = resolve(kind, entry.model)
            let resolvedKey = FallbackEntry(backend: kind.rawValue, model: model)
            guard !(kind == current && model == currentModel),
                  !excluding.contains(resolvedKey),
                  !excluding.contains(FallbackEntry(backend: kind.rawValue, model: entry.model)),
                  !(homeRun && kind == .copilotRemote) else { return nil }
            return (entry, kind, model)
        }
        var usable = candidates.filter { tracker.routingBlock($0.kind, model: $0.model, now: now) == nil }
        // Only the run's model is at its usage limit (a model's own quota): the backend's other
        // models in the chain come first, in their configured order, then the other backends. An
        // outage keeps the configured order.
        if tracker.routingBlock(current, now: now) == nil,
           case .usageLimit = tracker.routingBlock(current, model: currentModel, now: now),
           usable.contains(where: { $0.kind == current }) {
            usable = usable.filter { $0.kind == current } + usable.filter { $0.kind != current }
        }
        if let fitting = usable.first(where: { fits($0.kind, $0.model) }) { return fitting.entry }
        if let any = usable.first { return any.entry }
        guard lastResort else { return nil }
        let read = candidates.filter { tracker.blockedOnlyByReading($0.kind, model: $0.model, now: now) }
        if let pick = read.first(where: { fits($0.kind, $0.model) }) ?? read.first {
            Log.write("routing: only a usage read blocks \(pick.kind.rawValue); trying it as the last backend left")
            return pick.entry
        }
        return nil
    }

    /// The backup backend for `primary` when backups are named by backend only.
    static func target(for primary: BackendKind, chain: [String], homeRun: Bool,
                       tracker: BackendLimitTracker = .shared, now: Date = Date()) -> BackendKind? {
        next(after: primary, model: "", chain: chain.map { FallbackEntry(backend: $0) }, homeRun: homeRun,
             tracker: tracker, now: now)?.kind
    }

    /// One line per backend with a model at its own limit: "Claude Code · Fable limited until
    /// 8:00 PM; Opus available". `available` lists the backend's chain models still usable.
    static func modelLimitNotes(tracker: BackendLimitTracker = .shared, now: Date = Date(),
                                label: (BackendKind, String) -> String,
                                available: (BackendKind) -> [String]) -> [String] {
        let limits = tracker.scopeLimits(now: now)
        var notes: [String] = []
        for kind in BackendKind.allCases {
            let mine = limits.filter { $0.backend == kind }
            guard !mine.isEmpty, tracker.routingBlock(kind, now: now) == nil else { continue }
            var parts = mine.map { "\(label(kind, $0.scope)) limited until \(untilLabel($0.until, now: now))" }
            let open = available(kind)
            if !open.isEmpty { parts.append(open.joined(separator: ", ") + " available") }
            notes.append("\(kind.rawValue) · " + parts.joined(separator: "; "))
        }
        return notes
    }

    static func untilLabel(_ date: Date, now: Date = Date()) -> String {
        if date == .distantFuture { return "you sign in again" }
        let formatter = DateFormatter()
        formatter.dateStyle = Calendar.current.isDate(date, inSameDayAs: now) ? .none : .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

/// What a backend can take, from what Cantrip already knows: model catalogs' context windows.
enum BackendCapacity {
    /// The model's context window in tokens, when its catalog says; nil when unknown.
    static func contextWindow(_ kind: BackendKind, model: String, settings: AppSettings = .shared) -> Int? {
        let id = model.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return nil }
        switch kind {
        case .copilot, .copilotRemote:
            return settings.copilotModelCatalog.first { $0.id == id }?.contextWindow
        case .claudeCode:
            return settings.claudeModelCatalog.first { $0.id == id }?.contextWindow
                ?? (id.hasSuffix("[1m]") ? 1_000_000 : nil)
        default:
            return nil
        }
    }

    /// Whether a conversation of `need` tokens fits; an unknown need or window always fits.
    static func fits(need: Int?, _ kind: BackendKind, model: String, settings: AppSettings = .shared) -> Bool {
        guard let need, need > 0, let window = contextWindow(kind, model: model, settings: settings), window > 0 else { return true }
        return need <= window
    }

    static func tokenLabel(_ tokens: Int) -> String {
        tokens >= 1_000_000 ? String(format: "%gM", Double(tokens) / 1_000_000) : "\(max(1, tokens / 1_000))K"
    }
}
