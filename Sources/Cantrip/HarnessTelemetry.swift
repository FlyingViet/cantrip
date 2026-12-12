import CryptoKit
import Foundation

// MARK: - Privacy-Safe Telemetry Schema

/// Grouping dimension for `cantrip telemetry summary --by model|tab|hook`.
enum HarnessTelemetryGroupBy: String, Codable, CaseIterable, Sendable {
    case model
    case tab
    case hook
}

enum HarnessTelemetryEventKind: String, Codable, Sendable {
    case turn
    case handoff
    case hook
    case consult
}

/// Coarse tab category — never stores free-form tab titles or repository paths.
enum HarnessTabKind: String, Codable, Sendable {
    case home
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

    // Turn metrics (optional token fields stay nil when unrecorded by backend)
    var inputTokens: Int?
    var cachedTokens: Int?
    var outputTokens: Int?
    var costUSD: Double?
    var wallClockMS: Int?
    var toolCallCount: Int?
    var fallbackCount: Int?
    var sandboxMode: String?
    var sandboxViolationCount: Int?
    var succeeded: Bool?

    // Handoff & Done-When metrics
    var handoffKey: String?
    var turnsToDone: Int?
    var doneWhenChecked: Bool?
    var doneWhenFirstPass: Bool?
    var doneWhenAttempts: Int?

    // Hook / Gate metrics (allowlisted built-in IDs or HMAC-anonymized custom IDs)
    var hookKey: String?
    var hookEvent: String?
    var hookPassed: Bool?
    var hookCaught: Bool?

    // Specialist consult metrics
    var specialistKind: String?
}

// MARK: - Aggregation Summary (Real Data Only — Optional When Absent)

struct HarnessModelBreakdown: Codable, Equatable, Identifiable, Sendable {
    var id: String { "\(backend):\(model)" }
    let model: String
    let backend: String
    let turns: Int
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let cacheHitRate: Double?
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
    let handoffCount: Int

    let totalInputTokens: Int?
    let totalCachedTokens: Int?
    let totalOutputTokens: Int?
    let cacheHitRate: Double?
    let turnsWithTokenData: Int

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

    let byModel: [HarnessModelBreakdown]
    let byTab: [HarnessTabBreakdown]
    let byHook: [HarnessHookBreakdown]
}

// MARK: - Store

/// Thread-safe, crash-tolerant local JSONL telemetry store with per-install HMAC anonymization.
final class HarnessTelemetryStore: @unchecked Sendable {
    static let shared = HarnessTelemetryStore()
    static let maxFileBytes = 4 * 1024 * 1024

    let fileURL: URL
    private let keyURL: URL
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?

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
        if let existing = try? Data(contentsOf: keyURL), existing.count >= 32 {
            let key = SymmetricKey(data: existing)
            cachedKey = key
            return key
        }
        var raw = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        let data = Data(raw)
        try? FileManager.default.createDirectory(at: keyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: keyURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
        let key = SymmetricKey(data: data)
        cachedKey = key
        return key
    }

    func anonymizedID(_ raw: String, prefix: String) -> String {
        lock.withLock {
            let key = hmacKeyLocked()
            let mac = HMAC<SHA256>.authenticationCode(for: Data(raw.utf8), using: key)
            let hex = mac.prefix(4).map { String(format: "%02x", $0) }.joined()
            return "\(prefix)-\(hex)"
        }
    }

    func sanitizeModel(_ raw: String?) -> String {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "default" }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        let lower = trimmed.lowercased()
        let allowedFamilies = ["claude", "gpt", "gemini", "o1", "o3", "o4", "grok", "mai", "qwen", "llama", "deepseek", "mistral", "gemma", "phi", "codex", "fast", "standard", "deep", "auto", "default"]
        if Self.knownModelPattern.firstMatch(in: trimmed, range: range) != nil,
           allowedFamilies.contains(where: { lower.contains($0) }) {
            return trimmed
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
        if lower.contains("copilot") { return "copilot" }
        return "other"
    }

    // MARK: Recording APIs

    func recordTurn(
        tabID: UUID,
        tabKind: HarnessTabKind,
        backend: String,
        model: String?,
        inputTokens: Int?,
        cachedTokens: Int?,
        outputTokens: Int?,
        costUSD: Double?,
        wallClockMS: Int,
        toolCallCount: Int,
        fallbackCount: Int,
        sandboxMode: WorkspaceSandboxMode,
        sandboxViolationCount: Int,
        succeeded: Bool,
        timestamp: Date = Date()
    ) {
        let rec = HarnessTelemetryRecord(
            schemaVersion: 1,
            kind: .turn,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            tabKind: tabKind,
            backend: sanitizeBackend(backend),
            model: sanitizeModel(model),
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            costUSD: costUSD,
            wallClockMS: max(0, wallClockMS),
            toolCallCount: max(0, toolCallCount),
            fallbackCount: max(0, fallbackCount),
            sandboxMode: sandboxMode.rawValue,
            sandboxViolationCount: max(0, sandboxViolationCount),
            succeeded: succeeded
        )
        append(rec)
    }

    func recordHandoff(
        tabID: UUID,
        handoffID: UUID,
        turnsToDone: Int,
        wallClockMS: Int,
        doneWhenChecked: Bool,
        doneWhenFirstPass: Bool?,
        doneWhenAttempts: Int,
        timestamp: Date = Date()
    ) {
        let rec = HarnessTelemetryRecord(
            schemaVersion: 1,
            kind: .handoff,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            wallClockMS: max(0, wallClockMS),
            handoffKey: anonymizedID(handoffID.uuidString, prefix: "handoff"),
            turnsToDone: max(1, turnsToDone),
            doneWhenChecked: doneWhenChecked,
            doneWhenFirstPass: doneWhenFirstPass,
            doneWhenAttempts: max(0, doneWhenAttempts)
        )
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
        timestamp: Date = Date()
    ) {
        let allowedKinds: Set<String> = ["specialist", "tab-ask", "review", "security", "qa", "design"]
        let safeKind = allowedKinds.contains(specialistKind.lowercased()) ? specialistKind.lowercased() : "specialist"
        let rec = HarnessTelemetryRecord(
            schemaVersion: 1,
            kind: .consult,
            timestamp: timestamp,
            tabKey: anonymizedID(tabID.uuidString, prefix: "tab"),
            wallClockMS: max(0, durationMS),
            succeeded: succeeded,
            specialistKind: safeKind
        )
        append(rec)
    }

    // MARK: Persistence

    func append(_ record: HarnessTelemetryRecord) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(record) else { return }
        data.append(0x0A)
        lock.withLock {
            let fm = FileManager.default
            try? fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = (try? fm.attributesOfItem(atPath: fileURL.path))?[.size] as? Int,
               size > Self.maxFileBytes,
               let existing = try? Data(contentsOf: fileURL) {
                let half = existing.suffix(existing.count / 2)
                if let nl = half.firstIndex(of: 0x0A) {
                    let trimmed = Data(half[half.index(after: nl)...])
                    try? trimmed.write(to: fileURL, options: .atomic)
                }
            }
            if fm.fileExists(atPath: fileURL.path),
               let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: fileURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
        }
    }

    func loadRecords(since cutoff: Date) -> [HarnessTelemetryRecord] {
        let rawData: Data? = lock.withLock { try? Data(contentsOf: fileURL) }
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
        let cutoff = now.addingTimeInterval(-Double(clampedDays) * 86_400)
        let records = loadRecords(since: cutoff)

        let turns = records.filter { $0.kind == .turn }
        let handoffs = records.filter { $0.kind == .handoff }
        let hooks = records.filter { $0.kind == .hook }
        let consults = records.filter { $0.kind == .consult }

        let turnsWithInput = turns.compactMap(\.inputTokens)
        let turnsWithCached = turns.compactMap(\.cachedTokens)
        let turnsWithOutput = turns.compactMap(\.outputTokens)
        let totalIn: Int? = turnsWithInput.isEmpty ? nil : turnsWithInput.reduce(0, +)
        let totalCached: Int? = turnsWithCached.isEmpty ? nil : turnsWithCached.reduce(0, +)
        let totalOut: Int? = turnsWithOutput.isEmpty ? nil : turnsWithOutput.reduce(0, +)
        let cacheHitRate: Double? = {
            guard let tin = totalIn, let tc = totalCached, tin > 0 else { return nil }
            return min(1.0, Double(tc) / Double(tin))
        }()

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

        let checkedHandoffs = handoffs.filter { $0.doneWhenChecked == true }
        let firstPassCount = checkedHandoffs.filter { $0.doneWhenFirstPass == true }.count
        let firstPassRate: Double? = checkedHandoffs.isEmpty ? nil : Double(firstPassCount) / Double(checkedHandoffs.count)

        let sandboxedTurns = turns.filter { $0.sandboxMode == WorkspaceSandboxMode.workspaceWrite.rawValue || $0.sandboxMode == WorkspaceSandboxMode.workspaceWriteOffline.rawValue }.count
        let sandboxViolations = turns.compactMap(\.sandboxViolationCount).reduce(0, +)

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
            let hit: Double? = (sumIn != nil && sumCached != nil && sumIn! > 0) ? min(1.0, Double(sumCached!) / Double(sumIn!)) : nil
            let walls = rows.compactMap(\.wallClockMS).sorted()
            return HarnessModelBreakdown(
                model: first.model ?? "default",
                backend: first.backend ?? "other",
                turns: rows.count,
                inputTokens: sumIn,
                cachedTokens: sumCached,
                outputTokens: sumOut,
                cacheHitRate: hit,
                medianWallClockMS: percentile(walls, p: 0.50),
                fallbackCount: rows.filter { ($0.fallbackCount ?? 0) > 0 }.count
            )
        }.sorted { ($0.turns, $0.model) > ($1.turns, $1.model) }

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
            let checked = hRows.filter { $0.doneWhenChecked == true }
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

        return HarnessTelemetrySummary(
            days: clampedDays,
            groupBy: groupBy,
            generatedAt: now,
            turnCount: turns.count,
            handoffCount: handoffs.count,
            totalInputTokens: totalIn,
            totalCachedTokens: totalCached,
            totalOutputTokens: totalOut,
            cacheHitRate: cacheHitRate,
            turnsWithTokenData: turnsWithInput.count,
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
            byModel: byModel,
            byTab: byTab,
            byHook: byHook
        )
    }

    private func percentile(_ sorted: [Int], p: Double) -> Int? {
        guard !sorted.isEmpty else { return nil }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
