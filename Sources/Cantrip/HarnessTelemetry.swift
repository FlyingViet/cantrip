import CryptoKit
import Darwin
import Foundation

// MARK: - Privacy-Safe Telemetry Schema

/// Grouping dimension for `cantrip telemetry summary --by model|tier|tab|hook`.
enum HarnessTelemetryGroupBy: String, Codable, CaseIterable, Sendable {
    case model
    case tier
    case tab
    case hook
}

enum HarnessTelemetryEventKind: String, Codable, Sendable {
    case turn
    case handoff
    case hook
    case consult
    case gate
}

/// Coarse tab category — never stores free-form tab titles or repository paths.
enum HarnessTabKind: String, Codable, Sendable {
    case home
    case background
    case project
    case child
    case specialist
    case voice
}

/// Append-only local telemetry row written to `~/.cache/Cantrip/harness-telemetry.jsonl` (`0600`).
/// STRICT PRIVACY INVARIANT: Never stores prompt text, reply text, file paths, command arguments,
/// free-form tab labels, or custom repo/hook names.
struct HarnessTelemetryRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let kind: HarnessTelemetryEventKind
    let timestamp: Date

    // Turn / handoff / consult common anonymized identifiers
    var tabKey: String?
    var tabKind: HarnessTabKind?
    var backend: String?
    var model: String?
    /// Strictly allowlisted resolved model tier (`"fast"`, `"standard"`, `"deep"`, `"exact"`).
    var modelTier: String?
    /// Strictly allowlisted smart-routing classification enum (never free-form prompt text).
    var routingKind: String?
    /// True when opt-in smart tier routing selected this turn's tier.
    var smartRouted: Bool?

    // Turn metrics (optional token fields stay nil when unrecorded by backend)
    var inputTokens: Int?
    var cachedTokens: Int?
    var outputTokens: Int?
    var costUSD: Double?
    /// "turn": `costUSD` is what this turn cost. Nil on older records, where a turn with Claude
    /// holds its session's running total instead (`turnCostUSD`).
    var costBasis: String?
    var wallClockMS: Int?
    var toolCallCount: Int?
    var fallbackCount: Int?
    var sandboxMode: String?
    var sandboxViolationCount: Int?
    var succeeded: Bool?
    /// The failed attempts before this turn's backend: backend, model, a fixed reason category
    /// and how long each ran. Never the error's text.
    var fallbackAttempts: [HarnessFallbackAttempt]?

    // Handoff & Done-When metrics
    var handoffKey: String?
    var turnsToDone: Int?
    var doneWhenChecked: Bool?
    var doneWhenFirstPass: Bool?
    var doneWhenAttempts: Int?
    /// How the finish line stands (`CantripHomeProvedLater.Standing`: met, failed, waiting,
    /// unchecked, checkFailed) and, when waiting, for what (install, schedule, user, time). Fixed words only.
    var doneWhenStanding: String?
    var doneWhenWaitingFor: String?

    // Hook / Gate metrics (allowlisted built-in IDs or HMAC-anonymized custom IDs)
    var hookKey: String?
    var hookEvent: String?
    var hookPassed: Bool?
    var hookCaught: Bool?

    // Specialist consult metrics
    var specialistKind: String?

    // Tiered verification gate metrics (anonymized gateKey for custom repo gates)
    var gateKey: String?
    var gateTier: String?
    var gateStatus: String?
    var runKey: String?
    var profile: HarnessTurnProfile?
    var backendCompleted: Bool?
    var acceptance: HarnessAcceptance?
    var deferred: Bool?

    static let turnCostBasis = "turn"
    /// The turn's own cost; nil for an older record that can hold a running total, so totals never
    /// mix the two. A failed-over run can hold Claude's under another backend's name.
    var turnCostUSD: Double? {
        costBasis == Self.turnCostBasis || (backend != "claude" && (fallbackCount ?? 0) == 0) ? costUSD : nil
    }
}

// MARK: - Aggregation Summary (Real Data Only — Optional When Absent)

/// One local day of recorded turns and what they cost.
struct HarnessDailyCost: Codable, Equatable, Sendable {
    let day: Date
    let turns: Int
    /// Turns whose own cost is known. The day's cost covers only these.
    let turnsWithCost: Int
    let costUSD: Double?
}

struct HarnessModelBreakdown: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(backend):\(model)" }
    let model: String
    let backend: String
    let turns: Int
    let succeededTurns: Int
    let passRate: Double?
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let cacheHitRate: Double?
    let totalCostUSD: Double?
    let costPerSolvedTurnUSD: Double?
    let medianWallClockMS: Int?
    let fallbackCount: Int
}

struct HarnessTierBreakdown: Codable, Equatable, Identifiable, Sendable {
    var id: String { tier }
    /// `"fast"`, `"standard"`, `"deep"`, or `"exact"`.
    let tier: String
    let label: String
    let turns: Int
    let succeededTurns: Int
    let passRate: Double?
    let smartRoutedTurns: Int
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let cacheHitRate: Double?
    let totalCostUSD: Double?
    let costPerSolvedTurnUSD: Double?
    let medianWallClockMS: Int?
    let fallbackCount: Int
}

struct HarnessTabBreakdown: Codable, Equatable, Identifiable, Sendable {
    var id: String { tabKey }
    let tabKey: String
    let tabKind: String
    let turns: Int
    let handoffs: Int
    let totalTokens: Int?
    let medianWallClockMS: Int?
    let fallbackCount: Int
    let doneWhenFirstPassRate: Double?
}

struct HarnessHookBreakdown: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(hookEvent):\(hookKey)" }
    let hookKey: String
    let hookEvent: String
    let evaluations: Int
    let passes: Int
    let catches: Int
    let catchRate: Double
    let avgDurationMS: Int?
    /// True when a hook fired >= 10 times with 0 catches, making low-ROI rules easy to spot and prune.
    let lowROI: Bool
}

struct HarnessTelemetrySummary: Codable, Equatable, Sendable {
    let days: Int
    let groupBy: HarnessTelemetryGroupBy
    let generatedAt: Date
    let turnCount: Int
    let succeededTurnCount: Int
    let turnPassRate: Double?
    let handoffCount: Int

    let totalInputTokens: Int?
    let totalCachedTokens: Int?
    let totalOutputTokens: Int?
    let cacheHitRate: Double?
    let turnsWithTokenData: Int
    let totalCostUSD: Double?
    let costPerSolvedTurnUSD: Double?
    /// Turns whose own cost is known: `totalCostUSD` covers only these.
    let turnsWithCostData: Int
    let costByDay: [HarnessDailyCost]
    let smartRoutedTurnCount: Int

    let avgTurnsToDone: Double?
    let medianWallClockMS: Int?
    let p95WallClockMS: Int?

    let fallbackTurnCount: Int
    let fallbackRate: Double?

    let hookEvaluations: Int
    let hookPasses: Int
    let hookCatches: Int
    let hookCatchRate: Double?

    let specialistConsultCount: Int
    let avgSpecialistConsultMS: Int?

    let doneWhenCheckedCount: Int
    let doneWhenFirstPassCount: Int
    let doneWhenFirstPassRate: Double?

    let sandboxedTurnCount: Int
    let sandboxViolationTotal: Int

    let gateRuns: Int
    let gatePasses: Int
    let gateFails: Int
    let gateCacheHits: Int
    let gateSkips: Int
    let gateCacheHitRate: Double?
    let avgInnerGateMS: Int?
    let avgShipGateMS: Int?

    let byModel: [HarnessModelBreakdown]
    let byTier: [HarnessTierBreakdown]
    let byTab: [HarnessTabBreakdown]
    let byHook: [HarnessHookBreakdown]
    var trends: [HarnessProfileTrend]?
    var acceptanceCounts: [String: Int]?
    var handoffAcceptanceCounts: [String: Int]?
    /// Handoffs by how their finish line stands (`met`, `failed`, `waiting`, `unchecked`, `checkFailed`; `legacy` for
    /// rows recorded before the split), and the waiting ones by what they wait for.
    var doneWhenStandingCounts: [String: Int]?
    var doneWhenWaitingCounts: [String: Int]?
    var backendCompletionCount: Int?
    var backendReportedCount: Int?
    var profiledTurnCount: Int?
    var recentTurns: [HarnessTelemetryRecord]?
    var promptComparisons: [PromptComparison]?
    /// Why fallbacks happened, e.g. "3 failed attempts: outage 2 · usage limit 1 · median 4.2s".
    var fallbackReasonSummary: String?
}

/// One failed attempt before a turn moved to its backup.
struct HarnessFallbackAttempt: Codable, Equatable, Sendable {
    let backend: String
    let model: String?
    /// `usageLimit`, `modelUnavailable`, `outage`, `unrecognised`, `empty`, `stall` or `other`.
    let reason: String
    let durationMS: Int

    static let reasons: [String: String] = [
        "usageLimit": "usage limit", "modelUnavailable": "model unavailable", "outage": "outage",
        "unrecognised": "unrecognised error", "empty": "empty reply", "stall": "stalled",
    ]

    /// "3 failed attempts: outage 2 · usage limit 1 · median 4.2s"; nil without attempts.
    static func summary(_ attempts: [HarnessFallbackAttempt]) -> String? {
        guard !attempts.isEmpty else { return nil }
        let counts = Dictionary(grouping: attempts, by: \.reason).mapValues(\.count)
            .sorted { ($1.value, $0.key) < ($0.value, $1.key) }
            .map { "\(reasons[$0.key] ?? $0.key) \($0.value)" }
        let durations = attempts.map(\.durationMS).sorted()
        let median = durations[durations.count / 2]
        let took = median < 1_000 ? "\(median)ms" : String(format: "%.1fs", Double(median) / 1_000)
        return "\(attempts.count) failed attempt\(attempts.count == 1 ? "" : "s"): "
            + counts.joined(separator: " · ") + " · median \(took)"
    }
}

// MARK: - Store

/// Thread-safe, crash-tolerant local JSONL telemetry store with per-install HMAC anonymization.
final class HarnessTelemetryStore: @unchecked Sendable {
    static let shared = HarnessTelemetryStore()
    /// Above this the file is trimmed to the rows of `keptDays`, so the default 7-day window is whole.
    static let maxFileBytes = 4 * 1024 * 1024
    static let keptDays = 9.0
    /// Above this the newer half is kept, whatever its age.
    static let hardMaxFileBytes = 24 * 1024 * 1024

    let fileURL: URL
    private let keyURL: URL
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?
    /// The file is read for trimming at most once an hour.
    private var nextTrimCheck = Date.distantPast
    private var cachedSummary: (days: Int, groupBy: HarnessTelemetryGroupBy, cachedAt: Date, summary: HarnessTelemetrySummary)?

    private static let builtInHookPrefixes: [String] = [
        "builtin.", "cantrip.", "policy.", "sandbox.", "stop.", "pretool.", "posttool."
    ]

    private static let knownModelPattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._:-]{1,47}$"#)
    private static let knownHookIDPattern = try! NSRegularExpression(pattern: #"^[a-z0-9][a-z0-9._-]{1,47}$"#)

    init(fileURL: URL? = nil, keyURL: URL? = nil) {
        self.fileURL = fileURL ?? CantripPaths.cache("harness-telemetry.jsonl")
        self.keyURL = keyURL ?? CantripPaths.cache("telemetry-hmac.key")
    }

    // MARK: Anonymization & Sanitization

    private func hmacKeyLocked() -> SymmetricKey {
        if let cachedKey { return cachedKey }
        if let existing = Self.safeReadRegularFile(at: keyURL), existing.count >= 32 {
            let key = SymmetricKey(data: existing)
            cachedKey = key
            return key
        }
        var raw = [UInt8](repeating: 0, count: 32)
        let rngStatus = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        let data: Data
        if rngStatus == errSecSuccess {
            data = Data(raw)
        } else {
            // Fallback to Swift's SystemRandomNumberGenerator rather than an all-zero key.
            var gen = SystemRandomNumberGenerator()
            data = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &gen) })
        }
        try? FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = Self.safeAtomicWrite(data: data, to: keyURL)
        let key = SymmetricKey(data: data)
        cachedKey = key
        return key
    }

    func anonymizedID(_ raw: String, prefix: String) -> String {
        lock.withLock {
            let key = hmacKeyLocked()
            let mac = HMAC<SHA256>.authenticationCode(for: Data(raw.utf8), using: key)
            let hex = mac.prefix(prefix == "run" ? 12 : 4).map { String(format: "%02x", $0) }.joined()
            return "\(prefix)-\(hex)"
        }
    }

    private static let canonicalModelRegexes: [NSRegularExpression] = [
        #"^(default|auto|fast|standard|deep)$"#,
        #"^claude-(opus|sonnet|haiku)-[0-9]+(\.[0-9]+)?(-[0-9]{8})?(\[1m\])?$"#,
        #"^gpt-[0-9]+(\.[0-9]+)?(-(codex|mini|nano|turbo|pro|sol|luna|astra|terra|fast))*$"#,
        #"^o[134](-mini|-pro)?$"#,
        #"^gemini-[0-9]+(\.[0-9]+)?-(pro|flash|ultra|argon|carbon|hydrogen|neon)(-lite|-low|-high)?$"#,
        #"^grok-[0-9]+(\.[0-9]+)?$"#,
        #"^mai-code-[0-9]+(\.[0-9]+)?(-flash)?$"#,
        #"^(qwen|llama|deepseek|mistral|gemma|phi)[0-9.-]*(:[0-9]+(\.[0-9]+)?b)?$"#
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    func sanitizeModel(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "default" }
        if trimmed == "claude-sonnet-5-5" { return trimmed }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        // Only exact canonical public provider model slugs pass through; ANY custom/fine-tuned
        // model name (even if it contains "claude", "fast", or "auto") is HMAC-anonymized.
        if Self.canonicalModelRegexes.contains(where: { $0.firstMatch(in: trimmed, range: range) != nil }) {
            return trimmed.lowercased()
        }
        return anonymizedID(trimmed, prefix: "custom-model")
    }

    func sanitizeHookID(_ raw: String, scope: CantripHookScope?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return "unknown" }
        // Repo-scoped hooks may encode private repo names; always anonymize them.
        if scope == .repo {
            return anonymizedID(trimmed, prefix: "repo-hook")
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if Self.knownHookIDPattern.firstMatch(in: trimmed, range: range) != nil,
           Self.builtInHookPrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return trimmed
        }
        return anonymizedID(trimmed, prefix: "custom-hook")
    }

    func sanitizeBackend(_ raw: String?) -> String {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("claude") { return "claude" }
        if lower.contains("codex") { return "codex" }
        if lower.contains("antigravity") || lower == "agy" { return "antigravity" }
        if lower.contains("local") || lower.contains("ollama") { return "local" }
        if lower == "acp" { return "acp" }
        if lower == "copilot remote" { return "copilot-remote" }
        if lower.contains("copilot") { return "copilot" }
        return "other"
    }

    private static let allowedTiers: Set<String> = ["fast", "standard", "deep", "exact"]
    private static let allowedRoutingKinds: Set<String> = [
        "manual", "gate_auto_fix", "lint_test_retry", "status_summary", "simple_lookup", "evidence_review",
        "complex_implementation", "standard_turn", "coding_eval"
    ]

    func sanitizeTier(_ raw: String?, model: String? = nil) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if Self.allowedTiers.contains(trimmed) { return trimmed }
        let modelTrimmed = (model ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if modelTrimmed == "fast" || modelTrimmed == "standard" || modelTrimmed == "deep" {
            return modelTrimmed
        }
        return "exact"
    }

    func sanitizeRoutingKind(_ raw: String?) -> String? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.allowedRoutingKinds.contains(trimmed) else { return nil }
        return trimmed
    }

    func sanitizeCostUSD(_ raw: Double?) -> Double? {
        guard let v = raw, v.isFinite, v >= 0 else { return nil }
        return v
    }

    static func tierDisplayLabel(_ tier: String) -> String {
        switch tier {
        case "fast": return "Fast"
        case "standard": return "Standard"
        case "deep": return "Deep"
        case "exact": return "Exact model"
        default: return tier.prefix(1).uppercased() + tier.dropFirst()
        }
    }

    // MARK: Recording APIs

    func recordTurn(
        tabID: UUID,
        tabKind: HarnessTabKind,
        backend: String,
        model: String?,
        modelTier: String? = nil,
        routingKind: String? = nil,
        smartRouted: Bool? = nil,
        inputTokens: Int?,
        cachedTokens: Int?,
        outputTokens: Int?,
        costUSD: Double?,
        wallClockMS: Int,
        toolCallCount: Int?,
        fallbackCount: Int,
        fallbackAttempts: [HarnessFallbackAttempt] = [],
        sandboxMode: WorkspaceSandboxMode,
        sandboxViolationCount: Int,
        succeeded: Bool,
        runID: UUID? = nil,
        profile: HarnessTurnProfile? = nil,
        backendCompleted: Bool? = nil,
        acceptance: HarnessAcceptance? = nil,
        deferred: Bool? = nil,
        timestamp: Date = Date()
    ) {
        let safeModel = sanitizeModel(model)
        let rec = HarnessTelemetryRecord(
            schemaVersion: profile == nil ? 1 : 2,
            kind: .turn,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            tabKind: tabKind,
            backend: sanitizeBackend(backend),
            model: safeModel,
            modelTier: sanitizeTier(modelTier, model: safeModel),
            routingKind: sanitizeRoutingKind(routingKind),
            smartRouted: smartRouted,
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            costUSD: sanitizeCostUSD(costUSD),
            costBasis: costUSD == nil ? nil : HarnessTelemetryRecord.turnCostBasis,
            wallClockMS: max(0, wallClockMS),
            toolCallCount: toolCallCount.map { max(0, $0) },
            fallbackCount: max(0, fallbackCount),
            sandboxMode: sandboxMode.rawValue,
            sandboxViolationCount: max(0, sandboxViolationCount),
            succeeded: succeeded,
            runKey: runID.map { anonymizedID($0.uuidString, prefix: "run") },
            profile: profile, backendCompleted: backendCompleted, acceptance: acceptance, deferred: deferred
        )
        var sanitized = rec
        if !fallbackAttempts.isEmpty {
            sanitized.fallbackAttempts = fallbackAttempts.prefix(8).map {
                HarnessFallbackAttempt(backend: sanitizeBackend($0.backend), model: $0.model.map { sanitizeModel($0) },
                                       reason: HarnessFallbackAttempt.reasons[$0.reason] == nil ? "other" : $0.reason,
                                       durationMS: max(0, $0.durationMS))
            }
        }
        append(sanitized)
    }

    func recordHandoff(
        tabID: UUID,
        handoffID: UUID,
        turnsToDone: Int?,
        wallClockMS: Int,
        doneWhenChecked: Bool,
        doneWhenFirstPass: Bool?,
        doneWhenAttempts: Int,
        acceptance: HarnessAcceptance? = nil,
        deferred: Bool? = nil,
        standing: CantripHomeProvedLater.Standing? = nil,
        waitingFor: CantripHomeProvedLater.Kind? = nil,
        timestamp: Date = Date()
    ) {
        var rec = HarnessTelemetryRecord(
            schemaVersion: acceptance == nil && standing == nil ? 1 : 2,
            kind: .handoff,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            wallClockMS: max(0, wallClockMS),
            handoffKey: anonymizedID(handoffID.uuidString, prefix: "handoff"),
            turnsToDone: turnsToDone,
            doneWhenChecked: doneWhenChecked,
            doneWhenFirstPass: doneWhenFirstPass,
            doneWhenAttempts: max(0, doneWhenAttempts), acceptance: acceptance, deferred: deferred
        )
        rec.doneWhenStanding = standing?.rawValue
        rec.doneWhenWaitingFor = waitingFor?.rawValue
        append(rec)
    }

    func recordHook(
        hookID: String,
        scope: CantripHookScope?,
        event: String,
        passed: Bool,
        caught: Bool,
        durationMS: Int,
        timestamp: Date = Date()
    ) {
        let rec = HarnessTelemetryRecord(
            schemaVersion: 1,
            kind: .hook,
            timestamp: timestamp,
            wallClockMS: max(0, durationMS),
            hookKey: sanitizeHookID(hookID, scope: scope),
            hookEvent: event,
            hookPassed: passed,
            hookCaught: caught
        )
        append(rec)
    }

    func recordConsult(
        tabID: UUID,
        specialistKind: String,
        durationMS: Int,
        succeeded: Bool,
        profiler: HarnessTurnProfiler? = nil,
        timestamp: Date = Date()
    ) {
        let allowedKinds: Set<String> = ["specialist", "tab-ask", "review", "security", "qa", "design"]
        let safeKind = allowedKinds.contains(specialistKind.lowercased()) ? specialistKind.lowercased() : "specialist"
        let snapshot = profiler?.finish(success: succeeded, at: timestamp)
        let rec = HarnessTelemetryRecord(
            schemaVersion: profiler == nil ? 1 : 2,
            kind: .consult,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            tabKind: safeKind == "tab-ask" ? .child : .specialist,
            inputTokens: profiler?.input, cachedTokens: profiler?.cached, outputTokens: profiler?.output,
            wallClockMS: max(0, durationMS),
            toolCallCount: profiler?.toolCount,
            succeeded: succeeded,
            specialistKind: safeKind, profile: snapshot?.0, backendCompleted: profiler?.backendCompleted,
            acceptance: snapshot?.1
        )
        append(rec)
    }

    func recordGate(
        gateID: String,
        tier: String,
        status: String,
        durationMS: Int,
        timestamp: Date = Date()
    ) {
        let allowedTiers: Set<String> = ["inner", "ship", "specialist"]
        let allowedStatuses: Set<String> = ["pass", "fail", "cache_hit", "skip", "hit"]
        let safeTier = allowedTiers.contains(tier.lowercased()) ? tier.lowercased() : "inner"
        let safeStatus = allowedStatuses.contains(status.lowercased()) ? status.lowercased() : "hit"
        let rec = HarnessTelemetryRecord(
            schemaVersion: 1,
            kind: .gate,
            timestamp: timestamp,
            wallClockMS: max(0, durationMS),
            gateKey: anonymizedID(gateID, prefix: "gate"),
            gateTier: safeTier,
            gateStatus: safeStatus
        )
        append(rec)
    }

    // MARK: Persistence (O_NOFOLLOW + fstat owner/mode verified, fail-closed on symlinks)

    @discardableResult
    func append(_ record: HarnessTelemetryRecord) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(record) else { return false }
        data.append(0x0A)
        return lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

            // Fail closed if existing target is a symlink or owned by another user.
            var pre = stat()
            if lstat(fileURL.path, &pre) == 0 {
                guard (pre.st_mode & S_IFMT) == S_IFREG, pre.st_uid == getuid() else { return false }
                if Int(pre.st_size) > Self.maxFileBytes, record.timestamp >= nextTrimCheck {
                    nextTrimCheck = record.timestamp.addingTimeInterval(3_600)
                    if let existing = Self.safeReadRegularFile(at: fileURL),
                       let trimmed = Self.trimmed(existing, now: record.timestamp) {
                        guard Self.safeAtomicWrite(data: trimmed, to: fileURL) else { return false }
                    }
                }
            }

            let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == getuid() else { return false }
            if (st.st_mode & 0o777) != 0o600 {
                guard fchmod(fd, 0o600) == 0 else { return false }
            }
            let written = data.withUnsafeBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return write(fd, base, data.count)
            }
            if written == data.count {
                cachedSummary = nil
                return true
            }
            return false
        }
    }

    /// `data` without the rows older than `keptDays`, or its newer half above `hardLimit`; nil when nothing goes.
    static func trimmed(_ data: Data, now: Date, hardLimit: Int = hardMaxFileBytes) -> Data? {
        struct Stamp: Decodable { let timestamp: Date }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cutoff = now.addingTimeInterval(-keptDays * 86_400)
        // Rows are appended in time order, so everything before the first row to keep goes.
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            if let stamp = try? decoder.decode(Stamp.self, from: Data(data[start..<end])), stamp.timestamp >= cutoff { break }
            start = end < data.endIndex ? data.index(after: end) : data.endIndex
        }
        var kept = data[start...]
        if kept.count > hardLimit {
            let half = kept.suffix(kept.count / 2)
            if let newline = half.firstIndex(of: 0x0A) { kept = half[half.index(after: newline)...] }
        }
        return kept.count < data.count ? Data(kept) : nil
    }

    static func safeReadRegularFile(at url: URL) -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd()
    }

    static func safeAtomicWrite(data: Data, to url: URL) -> Bool {
        var pre = stat()
        if lstat(url.path, &pre) == 0 {
            guard (pre.st_mode & S_IFMT) == S_IFREG, pre.st_uid == getuid() else { return false }
        }
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString.prefix(8))")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(),
              fchmod(fd, 0o600) == 0 else {
            close(fd)
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        let written = data.withUnsafeBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return 0 }
            return write(fd, base, data.count)
        }
        close(fd)
        guard written == data.count, rename(tmp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
        return true
    }

    func loadRecords(since cutoff: Date) -> [HarnessTelemetryRecord] {
        let rawData: Data? = lock.withLock { Self.safeReadRegularFile(at: fileURL) }
        guard let rawData, !rawData.isEmpty else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var results: [HarnessTelemetryRecord] = []
        for line in rawData.split(separator: 0x0A) where !line.isEmpty {
            if let rec = try? decoder.decode(HarnessTelemetryRecord.self, from: Data(line)),
               rec.timestamp >= cutoff {
                results.append(rec)
            }
        }
        return results
    }

    // MARK: Summary Aggregation

    func summary(
        days: Int = 7,
        groupBy: HarnessTelemetryGroupBy = .model,
        now: Date = Date()
    ) -> HarnessTelemetrySummary {
        let clampedDays = max(1, min(days, 365))
        if let hit: HarnessTelemetrySummary = lock.withLock({
            guard let c = cachedSummary,
                  c.days == clampedDays,
                  c.groupBy == groupBy,
                  abs(now.timeIntervalSince(c.cachedAt)) < 30 else { return nil }
            return c.summary
        }) {
            return hit
        }
        let cutoff = now.addingTimeInterval(-Double(clampedDays) * 86_400)
        let records = loadRecords(since: cutoff)

        let turns = Self.latest(records, kind: .turn, key: \.runKey)
        let handoffs = Self.latest(records, kind: .handoff, key: \.handoffKey)
        let hooks = records.filter { $0.kind == .hook }
        let consults = records.filter { $0.kind == .consult }
        let gates = records.filter { $0.kind == .gate }

        let turnsWithInput = turns.compactMap(\.inputTokens)
        let turnsWithCached = turns.compactMap(\.cachedTokens)
        let turnsWithOutput = turns.compactMap(\.outputTokens)
        let totalIn: Int? = turnsWithInput.isEmpty ? nil : turnsWithInput.reduce(0, +)
        let totalCached: Int? = turnsWithCached.isEmpty ? nil : turnsWithCached.reduce(0, +)
        let totalOut: Int? = turnsWithOutput.isEmpty ? nil : turnsWithOutput.reduce(0, +)
        let cacheHitRate = PromptComparison.reuse(turns)

        let judgedTurns = turns.filter { $0.succeeded != nil }
        let succeededTurns = judgedTurns.filter { $0.succeeded == true }.count
        let turnPassRate: Double? = judgedTurns.isEmpty ? nil : Double(succeededTurns) / Double(judgedTurns.count)
        let smartRoutedTurnCount = turns.filter { $0.smartRouted == true }.count
        let overallCost = costStats(for: turns)

        let turnWallMS = turns.compactMap(\.wallClockMS).sorted()
        let medianWall = percentile(turnWallMS, p: 0.50)
        let p95Wall = percentile(turnWallMS, p: 0.95)

        let fallbackTurns = turns.filter { ($0.fallbackCount ?? 0) > 0 }.count
        let fallbackRate: Double? = turns.isEmpty ? nil : Double(fallbackTurns) / Double(turns.count)

        let handoffTurns = handoffs.compactMap(\.turnsToDone)
        let avgTurnsToDone: Double? = handoffTurns.isEmpty ? nil : Double(handoffTurns.reduce(0, +)) / Double(handoffTurns.count)

        let hookPasses = hooks.filter { $0.hookPassed == true }.count
        let hookCatches = hooks.filter { $0.hookCaught == true }.count
        let hookCatchRate: Double? = hooks.isEmpty ? nil : Double(hookCatches) / Double(hooks.count)

        let consultMS = consults.compactMap(\.wallClockMS)
        let avgConsultMS: Int? = consultMS.isEmpty ? nil : consultMS.reduce(0, +) / consultMS.count

        // First-try acceptance counts real verdicts on the done-now check only: a handoff waiting on
        // an install, a scheduled run, the user or time, or one the checker couldn't decide, is
        // neither a pass nor a failure.
        let checkedHandoffs = handoffs.filter(Self.gradedDoneWhen)
        let firstPassCount = checkedHandoffs.filter { $0.doneWhenFirstPass == true }.count
        let firstPassRate: Double? = checkedHandoffs.isEmpty ? nil : Double(firstPassCount) / Double(checkedHandoffs.count)
        let standings = handoffs.filter { $0.doneWhenChecked == true || $0.doneWhenStanding != nil }
        let standingCounts = Dictionary(grouping: standings) { $0.doneWhenStanding ?? ($0.deferred == true ? "waiting" : "legacy") }
            .mapValues(\.count)
        let waitingCounts = Dictionary(grouping: standings.compactMap(\.doneWhenWaitingFor)) { $0 }.mapValues(\.count)

        let sandboxedTurns = turns.filter { $0.sandboxMode == WorkspaceSandboxMode.workspaceWrite.rawValue || $0.sandboxMode == WorkspaceSandboxMode.workspaceWriteOffline.rawValue }.count
        let sandboxViolations = turns.compactMap(\.sandboxViolationCount).reduce(0, +)

        let gatePasses = gates.filter { $0.gateStatus == "pass" }.count
        let gateFails = gates.filter { $0.gateStatus == "fail" }.count
        let gateCacheHits = gates.filter { $0.gateStatus == "cache_hit" }.count
        let gateSkips = gates.filter { $0.gateStatus == "skip" }.count
        let gateRuns = gatePasses + gateFails
        let gateCacheDenom = gateRuns + gateCacheHits
        let gateCacheHitRate: Double? = gateCacheDenom == 0 ? nil : Double(gateCacheHits) / Double(gateCacheDenom)
        let innerMS = gates.filter { $0.gateTier == "inner" && ($0.gateStatus == "pass" || $0.gateStatus == "fail") }.compactMap(\.wallClockMS)
        let shipMS = gates.filter { $0.gateTier == "ship" && ($0.gateStatus == "pass" || $0.gateStatus == "fail") }.compactMap(\.wallClockMS)
        let avgInnerGateMS: Int? = innerMS.isEmpty ? nil : innerMS.reduce(0, +) / innerMS.count
        let avgShipGateMS: Int? = shipMS.isEmpty ? nil : shipMS.reduce(0, +) / shipMS.count

        // By Model
        let modelGroups = Dictionary(grouping: turns) { "\($0.backend ?? "other")|\($0.model ?? "default")" }
        let byModel: [HarnessModelBreakdown] = modelGroups.map { _, rows in
            let first = rows[0]
            let ins = rows.compactMap(\.inputTokens)
            let cch = rows.compactMap(\.cachedTokens)
            let outs = rows.compactMap(\.outputTokens)
            let sumIn: Int? = ins.isEmpty ? nil : ins.reduce(0, +)
            let sumCached: Int? = cch.isEmpty ? nil : cch.reduce(0, +)
            let sumOut: Int? = outs.isEmpty ? nil : outs.reduce(0, +)
            let hit = PromptComparison.reuse(rows)
            let walls = rows.compactMap(\.wallClockMS).sorted()
            let judged = rows.filter { $0.succeeded != nil }
            let passed = judged.filter { $0.succeeded == true }.count
            let passRate: Double? = judged.isEmpty ? nil : Double(passed) / Double(judged.count)
            let cost = costStats(for: rows)
            return HarnessModelBreakdown(
                model: first.model ?? "default",
                backend: first.backend ?? "other",
                turns: rows.count,
                succeededTurns: passed,
                passRate: passRate,
                inputTokens: sumIn,
                cachedTokens: sumCached,
                outputTokens: sumOut,
                cacheHitRate: hit,
                totalCostUSD: cost.total,
                costPerSolvedTurnUSD: cost.perSolved,
                medianWallClockMS: percentile(walls, p: 0.50),
                fallbackCount: rows.filter { ($0.fallbackCount ?? 0) > 0 }.count
            )
        }.sorted { ($0.turns, $0.model) > ($1.turns, $1.model) }

        // By Tier (`fast`, `standard`, `deep`, `exact`)
        let tierOrder: [String: Int] = ["fast": 0, "standard": 1, "deep": 2, "exact": 3]
        let tierGroups = Dictionary(grouping: turns) { sanitizeTier($0.modelTier, model: $0.model) }
        let byTier: [HarnessTierBreakdown] = tierGroups.map { tier, rows in
            let ins = rows.compactMap(\.inputTokens)
            let cch = rows.compactMap(\.cachedTokens)
            let outs = rows.compactMap(\.outputTokens)
            let sumIn: Int? = ins.isEmpty ? nil : ins.reduce(0, +)
            let sumCached: Int? = cch.isEmpty ? nil : cch.reduce(0, +)
            let sumOut: Int? = outs.isEmpty ? nil : outs.reduce(0, +)
            let hit = PromptComparison.reuse(rows)
            let walls = rows.compactMap(\.wallClockMS).sorted()
            let judged = rows.filter { $0.succeeded != nil }
            let passed = judged.filter { $0.succeeded == true }.count
            let passRate: Double? = judged.isEmpty ? nil : Double(passed) / Double(judged.count)
            let cost = costStats(for: rows)
            return HarnessTierBreakdown(
                tier: tier,
                label: Self.tierDisplayLabel(tier),
                turns: rows.count,
                succeededTurns: passed,
                passRate: passRate,
                smartRoutedTurns: rows.filter { $0.smartRouted == true }.count,
                inputTokens: sumIn,
                cachedTokens: sumCached,
                outputTokens: sumOut,
                cacheHitRate: hit,
                totalCostUSD: cost.total,
                costPerSolvedTurnUSD: cost.perSolved,
                medianWallClockMS: percentile(walls, p: 0.50),
                fallbackCount: rows.filter { ($0.fallbackCount ?? 0) > 0 }.count
            )
        }.sorted {
            let ra = tierOrder[$0.tier] ?? 99
            let rb = tierOrder[$1.tier] ?? 99
            if ra != rb { return ra < rb }
            return $0.turns > $1.turns
        }

        // By Tab (anonymized tabKey + coarse tabKind)
        let tabTurnGroups = Dictionary(grouping: turns) { $0.tabKey ?? "tab-unknown" }
        let tabHandoffGroups = Dictionary(grouping: handoffs) { $0.tabKey ?? "tab-unknown" }
        let allTabKeys = Set(tabTurnGroups.keys).union(tabHandoffGroups.keys)
        let byTab: [HarnessTabBreakdown] = allTabKeys.map { key in
            let tRows = tabTurnGroups[key] ?? []
            let hRows = tabHandoffGroups[key] ?? []
            let tokValues = tRows.compactMap { row -> Int? in
                guard row.inputTokens != nil || row.outputTokens != nil else { return nil }
                return (row.inputTokens ?? 0) + (row.outputTokens ?? 0)
            }
            let sumTok: Int? = tokValues.isEmpty ? nil : tokValues.reduce(0, +)
            let walls = tRows.compactMap(\.wallClockMS).sorted()
            let checked = hRows.filter(Self.gradedDoneWhen)
            let fpRate: Double? = checked.isEmpty ? nil : Double(checked.filter { $0.doneWhenFirstPass == true }.count) / Double(checked.count)
            return HarnessTabBreakdown(
                tabKey: key,
                tabKind: tRows.first?.tabKind?.rawValue ?? "project",
                turns: tRows.count,
                handoffs: hRows.count,
                totalTokens: sumTok,
                medianWallClockMS: percentile(walls, p: 0.50),
                fallbackCount: tRows.filter { ($0.fallbackCount ?? 0) > 0 }.count,
                doneWhenFirstPassRate: fpRate
            )
        }.sorted { ($0.turns + $0.handoffs, $0.tabKey) > ($1.turns + $1.handoffs, $1.tabKey) }

        // By Hook
        let hookGroups = Dictionary(grouping: hooks) { "\($0.hookEvent ?? "PreToolUse")|\($0.hookKey ?? "unknown")" }
        let byHook: [HarnessHookBreakdown] = hookGroups.map { _, rows in
            let first = rows[0]
            let passes = rows.filter { $0.hookPassed == true }.count
            let catches = rows.filter { $0.hookCaught == true }.count
            let durations = rows.compactMap(\.wallClockMS)
            let avgMS: Int? = durations.isEmpty ? nil : durations.reduce(0, +) / durations.count
            return HarnessHookBreakdown(
                hookKey: first.hookKey ?? "unknown",
                hookEvent: first.hookEvent ?? "PreToolUse",
                evaluations: rows.count,
                passes: passes,
                catches: catches,
                catchRate: Double(catches) / Double(rows.count),
                avgDurationMS: avgMS,
                lowROI: rows.count >= 10 && catches == 0
            )
        }.sorted { ($0.evaluations, $0.catches) > ($1.evaluations, $1.catches) }

        let result = HarnessTelemetrySummary(
            days: clampedDays,
            groupBy: groupBy,
            generatedAt: now,
            turnCount: turns.count,
            succeededTurnCount: succeededTurns,
            turnPassRate: turnPassRate,
            handoffCount: handoffs.count,
            totalInputTokens: totalIn,
            totalCachedTokens: totalCached,
            totalOutputTokens: totalOut,
            cacheHitRate: cacheHitRate,
            turnsWithTokenData: turnsWithInput.count,
            totalCostUSD: overallCost.total,
            costPerSolvedTurnUSD: overallCost.perSolved,
            turnsWithCostData: turns.filter { $0.turnCostUSD != nil }.count,
            costByDay: costByDay(turns),
            smartRoutedTurnCount: smartRoutedTurnCount,
            avgTurnsToDone: avgTurnsToDone,
            medianWallClockMS: medianWall,
            p95WallClockMS: p95Wall,
            fallbackTurnCount: fallbackTurns,
            fallbackRate: fallbackRate,
            hookEvaluations: hooks.count,
            hookPasses: hookPasses,
            hookCatches: hookCatches,
            hookCatchRate: hookCatchRate,
            specialistConsultCount: consults.count,
            avgSpecialistConsultMS: avgConsultMS,
            doneWhenCheckedCount: checkedHandoffs.count,
            doneWhenFirstPassCount: firstPassCount,
            doneWhenFirstPassRate: firstPassRate,
            sandboxedTurnCount: sandboxedTurns,
            sandboxViolationTotal: sandboxViolations,
            gateRuns: gateRuns,
            gatePasses: gatePasses,
            gateFails: gateFails,
            gateCacheHits: gateCacheHits,
            gateSkips: gateSkips,
            gateCacheHitRate: gateCacheHitRate,
            avgInnerGateMS: avgInnerGateMS,
            avgShipGateMS: avgShipGateMS,
            byModel: byModel,
            byTier: byTier,
            byTab: byTab,
            byHook: byHook,
            trends: HarnessProfileTrend.aggregate(turns + consults),
            acceptanceCounts: Dictionary(grouping: turns.compactMap(\.acceptance), by: \.rawValue).mapValues(\.count),
            handoffAcceptanceCounts: Dictionary(grouping: handoffs.compactMap(\.acceptance), by: \.rawValue).mapValues(\.count),
            doneWhenStandingCounts: standingCounts,
            doneWhenWaitingCounts: waitingCounts,
            backendCompletionCount: turns.filter { $0.backendCompleted == true }.count,
            backendReportedCount: turns.filter { $0.backendCompleted != nil }.count,
            profiledTurnCount: turns.filter { $0.profile != nil }.count,
            recentTurns: Array((turns + consults.filter { $0.profile != nil }).sorted { $0.timestamp > $1.timestamp }.prefix(20)),
            promptComparisons: PromptComparison.aggregate(turns),
            fallbackReasonSummary: HarnessFallbackAttempt.summary(turns.flatMap { $0.fallbackAttempts ?? [] })
        )
        lock.withLock {
            cachedSummary = (clampedDays, groupBy, now, result)
        }
        return result
    }

    // Interrupted runs and deferred handoffs append a replacement snapshot, never an extra trial.
    /// A handoff whose done-now check gave a real verdict: met or failed. Rows from before the
    /// split count when they were checked and weren't waiting.
    static func gradedDoneWhen(_ row: HarnessTelemetryRecord) -> Bool {
        guard row.doneWhenChecked == true else { return false }
        if let standing = row.doneWhenStanding {
            // A handoff whose done-now check passed and now waits on a later proof was still graded.
            return standing == "met" || standing == "failed" || (standing == "waiting" && row.deferred != true)
        }
        return row.deferred != true
    }

    static func latest(_ rows: [HarnessTelemetryRecord], kind: HarnessTelemetryEventKind,
                       key: KeyPath<HarnessTelemetryRecord, String?>) -> [HarnessTelemetryRecord] {
        var seen = Set<String>()
        return rows.reversed().filter { row in
            guard row.kind == kind else { return false }
            guard let id = row[keyPath: key] else { return true }
            return seen.insert(id).inserted
        }.reversed()
    }

    /// Recorded cost by local day, oldest first, with how many of the day's turns it covers.
    private func costByDay(_ turns: [HarnessTelemetryRecord]) -> [HarnessDailyCost] {
        let calendar = Calendar.current
        return Dictionary(grouping: turns) { calendar.startOfDay(for: $0.timestamp) }
            .sorted { $0.key < $1.key }
            .map { day, rows in
                let costs = rows.compactMap(\.turnCostUSD)
                return HarnessDailyCost(day: day, turns: rows.count, turnsWithCost: costs.count,
                                        costUSD: costs.isEmpty ? nil : costs.reduce(0, +))
            }
    }

    private func costStats(for rows: [HarnessTelemetryRecord]) -> (total: Double?, perSolved: Double?) {
        let costed = rows.filter { $0.turnCostUSD != nil }
        guard !costed.isEmpty else { return (nil, nil) }
        let total = costed.compactMap(\.turnCostUSD).reduce(0, +)
        let solvedCosted = costed.filter { $0.succeeded == true }.count
        let perSolved: Double? = solvedCosted > 0 ? total / Double(solvedCosted) : nil
        return (total, perSolved)
    }

    private func percentile(_ sorted: [Int], p: Double) -> Int? {
        guard !sorted.isEmpty else { return nil }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
