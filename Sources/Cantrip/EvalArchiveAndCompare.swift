import CryptoKit
import Foundation

// MARK: - Difficulty, Tool Mode, Sampling & Multi-Trial Models

enum EvalDifficulty: String, Codable, CaseIterable, Sendable {
    case easy
    case medium
    case hard
}

enum EvalToolMode: String, Codable, CaseIterable, Sendable {
    /// Tries native OpenAI function calling (`tools`), and automatically falls back to fenced
    /// `cantrip-tool` JSON blocks when the server rejects `tools`.
    case auto
    /// Always uses native OpenAI function calling (`tools`).
    case native
    /// Always uses text-fenced ```` ```cantrip-tool ```` blocks (works with tool-free endpoints).
    case text
    /// Pure completion with no tools offered.
    case none
}

/// Sanitized local/cloud sampling & prompt tuning configuration persisted in eval run archives.
/// Never stores API keys, credentials, or raw system prompt text (only a short SHA-256 hash).
struct EvalSamplingConfig: Codable, Equatable, Sendable {
    var endpoint: String? = nil
    var model: String? = nil
    var temperature: Double? = nil
    var maxTokens: Int? = nil
    var promptProfile: String? = nil
    var systemPromptHash: String? = nil
    var toolMode: EvalToolMode? = nil
    var trials: Int = 1
    var effort: String? = nil
    var tier: String? = nil

    /// Strips any embedded userinfo, query parameters, or fragments before persisting an endpoint URL.
    static func sanitizedEndpoint(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard var components = URLComponents(string: trimmed) else { return nil }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string
    }

    /// Short non-reversible fingerprint of a custom system prompt for A/B comparison without storing prompt text.
    static func promptFingerprint(_ prompt: String?) -> String? {
        guard let prompt else { return nil }
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

/// Single trial measurement recorded under multi-trial (`--trials K`) evaluation.
struct EvalTrialResult: Codable, Equatable, Sendable {
    let trial: Int
    let passed: Bool
    let turns: Int
    let wallClockMS: Int
    let verifyDurationMS: Int
    var inputTokens: Int? = nil
    var cachedTokens: Int? = nil
    var outputTokens: Int? = nil
    var costUSD: Double? = nil
    var toolCallCount: Int? = nil
    var toolErrorCount: Int = 0
    var malformedToolCallCount: Int = 0
    var readBeforeEditViolations: Int = 0
    var policyDenials: Int = 0
    var filesChanged: Int = 0
    var verifyExitCode: Int32 = 0
    var detail: String = ""
}

/// In-memory-only tool execution breadcrumb used by TaskEvalSuite graders; never persisted to JSON.
struct EvalToolTraceEntry: Equatable, Sendable {
    let toolName: String
    let target: String?
    let succeeded: Bool
    let malformed: Bool
    let policyDenied: Bool
}

// MARK: - Unbiased pass@1 / pass^k Math (Tau-bench formulation)

enum EvalPassMath {
    /// Unbiased single-trial pass estimate `c / n`.
    static func passAt1(passed: Int, total: Int) -> Double {
        guard total > 0 else { return 0 }
        let c = min(max(passed, 0), total)
        return Double(c) / Double(total)
    }

    /// Unbiased `pass^k` reliability estimate: probability that `k` trials drawn without
    /// replacement from `n` trials with `c` successes all pass (`C(c, k) / C(n, k)`).
    /// When `k == n` (standard `--trials K` consistency metric), equals `1.0` iff all `K` pass.
    static func passPowK(passed: Int, total: Int, k: Int) -> Double {
        guard total > 0, k > 0 else { return 0 }
        let effectiveK = min(k, total)
        let c = min(max(passed, 0), total)
        guard c >= effectiveK else { return 0 }
        var prob = 1.0
        for i in 0..<effectiveK {
            prob *= Double(c - i) / Double(total - i)
        }
        return prob
    }
}

// MARK: - Persisted Eval Run Archive (`~/.cache/Cantrip/eval-runs/`)

struct ArchivedEvalRunMeta: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let ranAt: Date
    let suite: String
    let passed: Bool
    let passedCount: Int
    let totalCount: Int
    let passAt1: Double?
    let passPowK: Double?
    let trials: Int
    let backend: String?
    let model: String?
    let temperature: Double?
    let promptProfile: String?
    let durationMS: Int
    let fileName: String
}

enum EvalArchiveError: Error, LocalizedError, Equatable {
    case runNotFound(String)
    case ambiguousPrefix(String, [String])
    case invalidReference(String)
    case insufficientRuns(String)

    var errorDescription: String? {
        switch self {
        case .runNotFound(let msg),
             .invalidReference(let msg),
             .insufficientRuns(let msg):
            return msg
        case .ambiguousPrefix(let prefix, let matches):
            return "Run prefix '\(prefix)' is ambiguous; matches: \(matches.joined(separator: ", "))."
        }
    }
}

final class EvalRunArchive: @unchecked Sendable {
    static let shared = EvalRunArchive()
    static let maxRetainedRuns = 500

    let directoryURL: URL
    private let lock = NSLock()

    init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? CantripPaths.cache("eval-runs", isDirectory: true)
    }

    static func makeRunID(suite: String, backend: String?, model: String?, at date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ts = formatter.string(from: date)
        let suiteSlug = sanitizeSlug(suite, fallback: "eval", maxLength: 16)
        let backendSlug = sanitizeSlug(backend ?? "det", fallback: "det", maxLength: 16)
        let modelSlug = model.map { sanitizeSlug($0, fallback: "", maxLength: 20) } ?? ""
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        let parts = [ts, suiteSlug, backendSlug, modelSlug, suffix].filter { !$0.isEmpty }
        return parts.joined(separator: "-")
    }

    static func sanitizeSlug(_ raw: String, fallback: String, maxLength: Int) -> String {
        let lowered = raw.lowercased()
        var out = ""
        var lastDash = false
        for ch in lowered {
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                lastDash = false
            } else if !lastDash && !out.isEmpty {
                out.append("-")
                lastDash = true
            }
            if out.count >= maxLength { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? fallback : out
    }

    private static let safeRunIDRegex = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#)

    static func isValidRunID(_ id: String) -> Bool {
        guard !id.contains(".."), !id.contains("/") else { return false }
        let range = NSRange(id.startIndex..., in: id)
        return safeRunIDRegex.firstMatch(in: id, range: range) != nil
    }

    /// Saves a timestamped eval report atomically under `directoryURL` and returns `(runID, url)`.
    @discardableResult
    func save(_ report: HarnessEvalReport, runID explicitID: String? = nil) -> (runID: String, url: URL)? {
        let candidateID = explicitID ?? report.runID ?? Self.makeRunID(
            suite: report.suite,
            backend: report.codingSummary?.backend,
            model: report.codingSummary?.model,
            at: report.ranAt
        )
        guard Self.isValidRunID(candidateID) else { return nil }
        var stamped = report
        stamped.runID = candidateID
        if var summary = stamped.codingSummary {
            summary.runID = candidateID
            stamped.codingSummary = summary
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(stamped) else { return nil }

        let targetURL = directoryURL.appendingPathComponent("\(candidateID).json")
        return lock.withLock {
            try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            guard HarnessTelemetryStore.safeAtomicWrite(data: data, to: targetURL) else { return nil }
            pruneIfNeededLocked()
            return (candidateID, targetURL)
        }
    }

    func url(forRunID runID: String) -> URL? {
        guard Self.isValidRunID(runID) else { return nil }
        let url = directoryURL.appendingPathComponent("\(runID).json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func list(suite: String? = nil, limit: Int = 50) -> [ArchivedEvalRunMeta] {
        let clampedLimit = max(1, min(limit, 500))
        return lock.withLock {
            let files = archivedJSONFilesLocked()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var metas: [ArchivedEvalRunMeta] = []
            for fileURL in files {
                guard let data = HarnessTelemetryStore.safeReadRegularFile(at: fileURL),
                      let report = try? decoder.decode(HarnessEvalReport.self, from: data) else { continue }
                if let suite, !suite.isEmpty, report.suite.lowercased() != suite.lowercased() {
                    continue
                }
                let id = report.runID ?? fileURL.deletingPathExtension().lastPathComponent
                let summary = report.codingSummary
                metas.append(ArchivedEvalRunMeta(
                    id: id,
                    ranAt: report.ranAt,
                    suite: report.suite,
                    passed: report.passed,
                    passedCount: report.passedCount,
                    totalCount: report.cases.count,
                    passAt1: summary?.passAt1 ?? summary?.passRate,
                    passPowK: summary?.passPowK,
                    trials: summary?.trials ?? 1,
                    backend: summary?.backend,
                    model: summary?.model,
                    temperature: summary?.sampling?.temperature,
                    promptProfile: summary?.sampling?.promptProfile,
                    durationMS: report.durationMS,
                    fileName: fileURL.lastPathComponent
                ))
            }
            metas.sort { lhs, rhs in
                if lhs.ranAt != rhs.ranAt { return lhs.ranAt > rhs.ranAt }
                return lhs.id > rhs.id
            }
            if metas.count > clampedLimit {
                return Array(metas.prefix(clampedLimit))
            }
            return metas
        }
    }

    /// Loads an eval report by direct file path, alias (`latest`, `latest-tasks`, `latest-coding`,
    /// `latest-all`), exact run ID, or unique run ID prefix.
    func load(reference: String) throws -> (runID: String, report: HarnessEvalReport) {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EvalArchiveError.invalidReference("Eval run reference cannot be empty.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 1. Direct file path (when reference contains a path separator or ends with .json and exists).
        let expandedPath = (trimmed as NSString).expandingTildeInPath
        if trimmed.contains("/") || trimmed.hasSuffix(".json") {
            let fileURL = URL(fileURLWithPath: expandedPath)
            if FileManager.default.fileExists(atPath: fileURL.path) {
                guard let data = HarnessTelemetryStore.safeReadRegularFile(at: fileURL) else {
                    throw EvalArchiveError.invalidReference("Could not safely read eval report at \(trimmed).")
                }
                let report = try decoder.decode(HarnessEvalReport.self, from: data)
                let id = report.runID ?? fileURL.deletingPathExtension().lastPathComponent
                return (id, report)
            }
        }

        // 2. Named aliases (`latest`, `latest-tasks`, `latest-coding`, `latest-all`).
        let lowered = trimmed.lowercased()
        if lowered == "latest" {
            guard let newest = list(suite: nil, limit: 1).first else {
                throw EvalArchiveError.runNotFound("No archived eval runs found in \(directoryURL.path).")
            }
            return try loadByID(newest.id, decoder: decoder)
        }
        if lowered.hasPrefix("latest-") {
            let suiteName = String(lowered.dropFirst("latest-".count))
            guard let newest = list(suite: suiteName, limit: 1).first else {
                throw EvalArchiveError.runNotFound("No archived '\(suiteName)' eval runs found.")
            }
            return try loadByID(newest.id, decoder: decoder)
        }

        // 3. Exact ID or unique prefix lookup inside `directoryURL`.
        guard Self.isValidRunID(trimmed) else {
            throw EvalArchiveError.invalidReference("Invalid eval run identifier '\(trimmed)'.")
        }
        return try loadByID(trimmed, decoder: decoder)
    }

    private func loadByID(_ idOrPrefix: String, decoder: JSONDecoder) throws -> (runID: String, report: HarnessEvalReport) {
        let matchedURL: URL = try lock.withLock {
            let exact = directoryURL.appendingPathComponent("\(idOrPrefix).json")
            if FileManager.default.fileExists(atPath: exact.path) {
                return exact
            }
            let files = archivedJSONFilesLocked()
            let matches = files.filter { $0.deletingPathExtension().lastPathComponent.hasPrefix(idOrPrefix) }
            if matches.isEmpty {
                throw EvalArchiveError.runNotFound("No archived eval run matched '\(idOrPrefix)'.")
            }
            if matches.count > 1 {
                let ids = matches.map { $0.deletingPathExtension().lastPathComponent }.sorted()
                throw EvalArchiveError.ambiguousPrefix(idOrPrefix, Array(ids.prefix(6)))
            }
            return matches[0]
        }
        guard let data = HarnessTelemetryStore.safeReadRegularFile(at: matchedURL) else {
            throw EvalArchiveError.invalidReference("Could not safely read archived run '\(idOrPrefix)'.")
        }
        let report = try decoder.decode(HarnessEvalReport.self, from: data)
        let id = report.runID ?? matchedURL.deletingPathExtension().lastPathComponent
        return (id, report)
    }

    private func archivedJSONFilesLocked() -> [URL] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items.filter { url in
            guard url.pathExtension.lowercased() == "json" else { return false }
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            return values?.isRegularFile == true && values?.isSymbolicLink != true
        }
    }

    private func pruneIfNeededLocked() {
        let files = archivedJSONFilesLocked()
        guard files.count > Self.maxRetainedRuns else { return }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for stale in sorted.dropFirst(Self.maxRetainedRuns) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}

// MARK: - Side-by-Side Eval Comparison Report

struct EvalComparisonColumn: Codable, Equatable, Sendable {
    let runID: String
    let label: String
    let suite: String
    let ranAt: Date
    let backend: String?
    let model: String?
    let temperature: Double?
    let promptProfile: String?
    let toolMode: String?
    let trials: Int
    let passedCount: Int
    let totalCount: Int
    let passAt1: Double
    let passPowK: Double
    let avgTurnsToDone: Double?
    let totalToolCalls: Int?
    let avgToolCallsPerCase: Double?
    let toolErrorRate: Double?
    let malformedToolCallRate: Double?
    let cacheHitRate: Double?
    let totalInputTokens: Int?
    let totalOutputTokens: Int?
    let medianWallClockMS: Int?
    let totalWallClockMS: Int
    let totalCostUSD: Double?
    let costPerSolvedCaseUSD: Double?
    let perDifficultyPassRate: [String: Double]?

    // Deltas vs baseline (column 0). Nil on baseline column itself.
    var passAt1Delta: Double? = nil
    var passPowKDelta: Double? = nil
    var avgTurnsDelta: Double? = nil
    var toolErrorRateDelta: Double? = nil
    var malformedToolCallRateDelta: Double? = nil
    var cacheHitRateDelta: Double? = nil
    var medianWallMSDelta: Int? = nil
    var costPerSolvedDelta: Double? = nil
}

struct EvalComparisonCaseCell: Codable, Equatable, Sendable {
    let present: Bool
    let passed: Bool
    let trialsPassed: Int
    let trialsRun: Int
    let passAt1: Double?
    let turns: Int?
    let wallClockMS: Int?
}

struct EvalComparisonCaseRow: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let difficulty: String?
    let cells: [EvalComparisonCaseCell]
    /// Any non-baseline run regressed from baseline on this case.
    let hasRegression: Bool
    /// Any non-baseline run improved over baseline on this case.
    let hasImprovement: Bool
}

struct EvalComparisonReport: Codable, Equatable, Sendable {
    let generatedAt: Date
    let baselineRunID: String
    let columns: [EvalComparisonColumn]
    let cases: [EvalComparisonCaseRow]
    let regressionCount: Int
    let improvementCount: Int
}

enum EvalRunComparison {
    static func compare(runs: [(runID: String, report: HarnessEvalReport)]) throws -> EvalComparisonReport {
        guard runs.count >= 2 else {
            throw EvalArchiveError.insufficientRuns("Need at least 2 eval runs to compare.")
        }
        var columns: [EvalComparisonColumn] = []
        for (idx, item) in runs.enumerated() {
            let col = makeColumn(runID: item.runID, report: item.report, index: idx)
            columns.append(col)
        }
        let baseline = columns[0]
        for idx in 1..<columns.count {
            columns[idx].passAt1Delta = columns[idx].passAt1 - baseline.passAt1
            columns[idx].passPowKDelta = columns[idx].passPowK - baseline.passPowK
            if let a = columns[idx].avgTurnsToDone, let b = baseline.avgTurnsToDone {
                columns[idx].avgTurnsDelta = a - b
            }
            if let a = columns[idx].toolErrorRate, let b = baseline.toolErrorRate {
                columns[idx].toolErrorRateDelta = a - b
            }
            if let a = columns[idx].malformedToolCallRate, let b = baseline.malformedToolCallRate {
                columns[idx].malformedToolCallRateDelta = a - b
            }
            if let a = columns[idx].cacheHitRate, let b = baseline.cacheHitRate {
                columns[idx].cacheHitRateDelta = a - b
            }
            if let a = columns[idx].medianWallClockMS, let b = baseline.medianWallClockMS {
                columns[idx].medianWallMSDelta = a - b
            }
            if let a = columns[idx].costPerSolvedCaseUSD, let b = baseline.costPerSolvedCaseUSD {
                columns[idx].costPerSolvedDelta = a - b
            }
        }

        // Preserve first-seen case ordering across all runs.
        var orderedIDs: [String] = []
        var seen = Set<String>()
        var labelByID: [String: String] = [:]
        var diffByID: [String: String] = [:]
        var lookupPerRun: [[String: HarnessEvalCaseResult]] = []

        for (_, report) in runs {
            var map: [String: HarnessEvalCaseResult] = [:]
            for c in report.cases {
                map[c.id] = c
                if seen.insert(c.id).inserted {
                    orderedIDs.append(c.id)
                }
                if labelByID[c.id] == nil { labelByID[c.id] = c.label }
                if diffByID[c.id] == nil, let d = c.metrics?.difficulty?.rawValue {
                    diffByID[c.id] = d
                }
            }
            lookupPerRun.append(map)
        }

        var rows: [EvalComparisonCaseRow] = []
        var regressions = 0
        var improvements = 0
        for caseID in orderedIDs {
            let cells: [EvalComparisonCaseCell] = lookupPerRun.map { map in
                guard let c = map[caseID] else {
                    return EvalComparisonCaseCell(
                        present: false, passed: false, trialsPassed: 0, trialsRun: 0,
                        passAt1: nil, turns: nil, wallClockMS: nil
                    )
                }
                let trRun = c.metrics?.trialsRun ?? 1
                let trPass = c.metrics?.trialsPassed ?? (c.passed ? trRun : 0)
                let p1 = c.metrics?.passAt1 ?? EvalPassMath.passAt1(passed: trPass, total: trRun)
                return EvalComparisonCaseCell(
                    present: true,
                    passed: c.passed,
                    trialsPassed: trPass,
                    trialsRun: trRun,
                    passAt1: p1,
                    turns: c.metrics?.turns,
                    wallClockMS: c.durationMS
                )
            }
            let baseCell = cells[0]
            var regressed = false
            var improved = false
            if baseCell.present, let baseP1 = baseCell.passAt1 {
                for other in cells.dropFirst() where other.present {
                    if let otherP1 = other.passAt1 {
                        if otherP1 + 1e-6 < baseP1 { regressed = true }
                        if otherP1 - 1e-6 > baseP1 { improved = true }
                    }
                }
            }
            if regressed { regressions += 1 }
            if improved { improvements += 1 }
            rows.append(EvalComparisonCaseRow(
                id: caseID,
                label: labelByID[caseID] ?? caseID,
                difficulty: diffByID[caseID],
                cells: cells,
                hasRegression: regressed,
                hasImprovement: improved
            ))
        }

        return EvalComparisonReport(
            generatedAt: Date(),
            baselineRunID: baseline.runID,
            columns: columns,
            cases: rows,
            regressionCount: regressions,
            improvementCount: improvements
        )
    }

    private static func makeColumn(runID: String, report: HarnessEvalReport, index: Int) -> EvalComparisonColumn {
        let s = report.codingSummary
        let totalCount = report.cases.count
        let fallbackRate = totalCount == 0 ? 0.0 : Double(report.passedCount) / Double(totalCount)
        let passAt1 = s?.passAt1 ?? s?.passRate ?? fallbackRate
        let passPowK = s?.passPowK ?? s?.passRate ?? fallbackRate
        let backend = s?.backend
        let model = s?.model
        let temp = s?.sampling?.temperature
        let profile = s?.sampling?.promptProfile

        var labelParts: [String] = []
        if let backend {
            let shortBackend = backend == BackendKind.localModel.rawValue ? "local" : backend
            labelParts.append(shortBackend)
        }
        if let model, !model.isEmpty { labelParts.append(model) }
        if let temp { labelParts.append(String(format: "t=%.2g", temp)) }
        if let profile, !profile.isEmpty, profile != "default" { labelParts.append(profile) }
        let label = labelParts.isEmpty ? "run-\(index + 1) (\(runID.prefix(12)))" : labelParts.joined(separator: "/")

        return EvalComparisonColumn(
            runID: runID,
            label: label,
            suite: report.suite,
            ranAt: report.ranAt,
            backend: backend,
            model: model,
            temperature: temp,
            promptProfile: profile,
            toolMode: s?.sampling?.toolMode?.rawValue,
            trials: s?.trials ?? 1,
            passedCount: report.passedCount,
            totalCount: totalCount,
            passAt1: passAt1,
            passPowK: passPowK,
            avgTurnsToDone: s?.avgTurnsToDone,
            totalToolCalls: s?.totalToolCalls,
            avgToolCallsPerCase: s?.avgToolCallsPerCase,
            toolErrorRate: s?.toolErrorRate,
            malformedToolCallRate: s?.malformedToolCallRate,
            cacheHitRate: s?.cacheHitRate,
            totalInputTokens: s?.totalInputTokens,
            totalOutputTokens: s?.totalOutputTokens,
            medianWallClockMS: s?.medianWallClockMS,
            totalWallClockMS: report.durationMS,
            totalCostUSD: s?.totalCostUSD,
            costPerSolvedCaseUSD: s?.costPerSolvedCaseUSD,
            perDifficultyPassRate: s?.perDifficultyPassRate
        )
    }

    static func formatText(_ comparison: EvalComparisonReport) -> String {
        func fmtPct(_ v: Double?) -> String {
            guard let v else { return "n/a" }
            return String(format: "%.1f%%", v * 100)
        }
        func fmtDeltaPct(_ v: Double?) -> String {
            guard let v else { return "" }
            let sign = v >= 0 ? "+" : ""
            return String(format: " (%@%.1fpp)", sign, v * 100)
        }
        func fmtMS(_ ms: Int?) -> String {
            guard let ms else { return "n/a" }
            if ms >= 60_000 { return String(format: "%.1fm", Double(ms) / 60_000) }
            if ms >= 1_000 { return String(format: "%.1fs", Double(ms) / 1_000) }
            return "\(ms)ms"
        }
        func fmtTok(_ v: Int?) -> String {
            guard let v else { return "n/a" }
            if v >= 1_000_000 { return String(format: "%.2fM", Double(v) / 1_000_000) }
            if v >= 1_000 { return String(format: "%.1fk", Double(v) / 1_000) }
            return "\(v)"
        }
        func fmtUSD(_ v: Double?) -> String {
            guard let v else { return "n/a" }
            return v < 0.1 ? String(format: "$%.3f", v) : String(format: "$%.2f", v)
        }
        func pad(_ text: String, width: Int) -> String {
            if text.count >= width { return text }
            return text + String(repeating: " ", count: width - text.count)
        }

        var lines: [String] = []
        lines.append("Cantrip Eval Comparison (\(comparison.columns.count) runs · baseline: \(comparison.baselineRunID))")
        for (idx, col) in comparison.columns.enumerated() {
            let role = idx == 0 ? "BASELINE" : "RUN \(idx + 1)   "
            let cfgParts = [
                "suite=\(col.suite)",
                "trials=\(col.trials)",
                col.temperature.map { String(format: "temp=%.2g", $0) },
                col.promptProfile.map { "profile=\($0)" },
                col.toolMode.map { "tools=\($0)" }
            ].compactMap { $0 }.joined(separator: " ")
            lines.append("  [\(role)] \(col.label) · id=\(col.runID) · \(cfgParts)")
        }
        lines.append("")

        let metricColWidth = 22
        let colWidths = comparison.columns.map { max(18, min(42, $0.label.count + 2)) }
        let headerCells = [pad("Metric", width: metricColWidth)]
            + zip(comparison.columns, colWidths).map { col, w in pad(String(col.label.prefix(w - 2)), width: w) }
        lines.append("  " + headerCells.joined(separator: " | "))
        lines.append("  " + ([String(repeating: "-", count: metricColWidth)] + colWidths.map { String(repeating: "-", count: $0) }).joined(separator: "-+-"))

        func addRow(_ name: String, _ values: [String]) {
            let cells = [pad(name, width: metricColWidth)] + zip(values, colWidths).map { pad($0, width: $1) }
            lines.append("  " + cells.joined(separator: " | "))
        }

        addRow("Solved", comparison.columns.map { "\($0.passedCount)/\($0.totalCount)" })
        addRow("pass@1", comparison.columns.map { fmtPct($0.passAt1) + fmtDeltaPct($0.passAt1Delta) })
        addRow("pass^k", comparison.columns.map { fmtPct($0.passPowK) + fmtDeltaPct($0.passPowKDelta) })
        addRow("Avg turns / solved", comparison.columns.map { col in
            guard let t = col.avgTurnsToDone else { return "n/a" }
            let delta = col.avgTurnsDelta.map { String(format: " (%@%.1f)", $0 >= 0 ? "+" : "", $0) } ?? ""
            return String(format: "%.1f%@", t, delta)
        })
        addRow("Avg tool calls", comparison.columns.map { col in
            guard let avg = col.avgToolCallsPerCase else { return "n/a" }
            let tot = col.totalToolCalls.map { " (\($0) tot)" } ?? ""
            return String(format: "%.1f%@", avg, tot)
        })
        addRow("Tool error rate", comparison.columns.map { fmtPct($0.toolErrorRate) + fmtDeltaPct($0.toolErrorRateDelta) })
        addRow("Malformed call rate", comparison.columns.map { fmtPct($0.malformedToolCallRate) + fmtDeltaPct($0.malformedToolCallRateDelta) })
        addRow("Cache reuse", comparison.columns.map { fmtPct($0.cacheHitRate) + fmtDeltaPct($0.cacheHitRateDelta) })
        addRow("Tokens (in/out)", comparison.columns.map { col in
            if col.totalInputTokens == nil && col.totalOutputTokens == nil { return "n/a" }
            return "\(fmtTok(col.totalInputTokens)) / \(fmtTok(col.totalOutputTokens))"
        })
        addRow("Median wall time", comparison.columns.map { fmtMS($0.medianWallClockMS) })
        addRow("Total wall time", comparison.columns.map { fmtMS($0.totalWallClockMS) })
        addRow("Cost / solved", comparison.columns.map { fmtUSD($0.costPerSolvedCaseUSD) })

        let allDiffs = EvalDifficulty.allCases.map(\.rawValue).filter { diff in
            comparison.columns.contains { $0.perDifficultyPassRate?[diff] != nil }
        }
        if !allDiffs.isEmpty {
            lines.append("")
            lines.append("By Difficulty:")
            for diff in allDiffs {
                addRow("  \(diff)", comparison.columns.map { fmtPct($0.perDifficultyPassRate?[diff]) })
            }
        }

        if !comparison.cases.isEmpty {
            lines.append("")
            lines.append("Per-Case Diff (improvements: \(comparison.improvementCount) · regressions: \(comparison.regressionCount)):")
            let idWidth = max(24, min(42, (comparison.cases.map { $0.id.count }.max() ?? 24) + 2))
            for row in comparison.cases {
                let tag = row.hasRegression ? "[-]" : (row.hasImprovement ? "[+]" : "   ")
                let cellTexts = row.cells.map { cell -> String in
                    guard cell.present else { return "-" }
                    if cell.trialsRun > 1 {
                        return "\(cell.trialsPassed)/\(cell.trialsRun) (\(fmtMS(cell.wallClockMS)))"
                    }
                    return "\(cell.passed ? "PASS" : "FAIL") (\(fmtMS(cell.wallClockMS)))"
                }
                let paddedCells = zip(cellTexts, colWidths).map { pad($0, width: $1) }
                lines.append("  \(tag) \(pad(String(row.id.prefix(idWidth - 1)), width: idWidth)) | \(paddedCells.joined(separator: " | "))")
            }
        }

        return lines.joined(separator: "\n")
    }
}
