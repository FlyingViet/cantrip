import Foundation

// MARK: - CLI (`cantrip telemetry summary` & `cantrip eval run`)

extension CantripCLI {
    static let telemetryUsage = """
    Usage:
      cantrip telemetry summary [--days N] [--by model|tier|tab|hook] [--json]
      cantrip telemetry turns [--days N] [--json]
      cantrip telemetry prompts [--days N] [--json]
    """

    static let evalUsage = """
    Usage:
      cantrip eval run [--suite all|policy|sandbox|hooks|protocol|coding] [--json]
                       [--manifest PATH] [--repo PATH] [--case ID]...
                       [--backend copilot|claude|codex|antigravity|acp]
                       [--model MODEL] [--effort LEVEL] [--tier fast|standard|deep]
                       [--dry-run] [--verify-reference] [--no-telemetry]

    Notes:
      - Default `--suite all` runs ONLY deterministic zero-LLM suites (policy, sandbox, hooks, protocol) in <2s.
      - `--suite coding` is explicitly opt-in and replays manifest tasks inside clean ephemeral git worktrees.
    """

    static func telemetry(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased() ?? "summary"
        if first == "help" || first == "--help" || first == "-h" {
            print(telemetryUsage)
            return 0
        }
        guard ["summary", "turns", "prompts"].contains(first) || first.hasPrefix("--") else {
            throw Failure(message: "Unknown telemetry action \(first).\n\(telemetryUsage)", code: 2)
        }
        let rest = first.hasPrefix("--") ? arguments : Array(arguments.dropFirst())
        var days = 7
        var groupBy: HarnessTelemetryGroupBy = .model
        var json = false
        var idx = 0
        while idx < rest.count {
            switch rest[idx] {
            case "--days":
                idx += 1
                guard idx < rest.count, let parsed = Int(rest[idx]), parsed >= 1, parsed <= 365 else {
                    throw Failure(message: "--days must be an integer between 1 and 365.", code: 2)
                }
                days = parsed
            case "--by":
                idx += 1
                guard idx < rest.count, let parsed = HarnessTelemetryGroupBy(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--by must be model, tier, tab, or hook.", code: 2)
                }
                groupBy = parsed
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(rest[idx]).\n\(telemetryUsage)", code: 2)
            }
            idx += 1
        }

        if first == "turns" {
            let rows = HarnessTelemetryStore.shared.loadRecords(since: Date().addingTimeInterval(-86400 * Double(days)))
            let turns = (HarnessTelemetryStore.latest(rows, kind: .turn, key: \.runKey)
                         + rows.filter { $0.kind == .consult && $0.profile != nil }).sorted { $0.timestamp < $1.timestamp }
            if json {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = .sortedKeys
                print(String(decoding: try encoder.encode(turns), as: UTF8.self))
            } else {
                for row in turns {
                    let metrics = row.measurements.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                    print("\(row.timestamp.ISO8601Format()) \(row.tabKind?.rawValue ?? "unknown") \(row.runKey ?? "legacy") \(row.acceptance?.label ?? "n/a") \(metrics.joined(separator: " "))")
                    if let p = row.profile?.prompt {
                        for plan in p.dispatches {
                            print("  \(plan.backend)/\(plan.model)/\(plan.effort) \(plan.choice.job.rawValue) · \(plan.choice.style.rawValue): \(plan.choice.reason.label)")
                        }
                        if !p.calls.isEmpty { print("  \(p.calls.count) calls sampled, \(p.omittedCalls) omitted; --json for numeric call details") }
                    }
                }
                // How the handoffs those turns served stand against their Done when.
                let summary = HarnessTelemetryStore.shared.summary(days: days, groupBy: .model)
                if let line = summary.doneWhenLine { print(line) }
            }
            return 0
        }
        let summary = HarnessTelemetryStore.shared.summary(days: days, groupBy: groupBy)
        if first == "prompts" {
            let groups = summary.promptComparisons ?? []
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(groups), as: UTF8.self))
            } else {
                print("Prompt efficiency · \(days)d · provider counts; n/a means insufficient coverage")
                if groups.isEmpty { print("No profiled requests in this period.") }
                for group in groups { print("\(group.id): \(group.detail)") }
            }
            return 0
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(summary), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print(Self.formatTelemetrySummary(summary))
        }
        return 0
    }

    @MainActor
    static func eval(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased() ?? "run"
        if first == "help" || first == "--help" || first == "-h" {
            print(evalUsage)
            return 0
        }
        guard first == "run" || first.hasPrefix("--") else {
            throw Failure(message: "Unknown eval action \(first).\n\(evalUsage)", code: 2)
        }
        let rest = first == "run" ? Array(arguments.dropFirst()) : arguments
        var suite: HarnessEvalSuite = .all
        var json = false
        var manifestPath: String?
        var repoPath: String?
        var caseIDs: Set<String> = []
        var backend: BackendKind?
        var model: String?
        var effort: String?
        var tier: ModelTier?
        var dryRun = false
        var verifyReference = false
        var recordTelemetry = true
        var idx = 0
        while idx < rest.count {
            switch rest[idx] {
            case "--suite":
                idx += 1
                guard idx < rest.count, let parsed = HarnessEvalSuite(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--suite must be all, policy, sandbox, hooks, protocol, or coding.", code: 2)
                }
                suite = parsed
            case "--manifest":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--manifest requires a file path.", code: 2) }
                manifestPath = rest[idx]
            case "--repo":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--repo requires a repository path.", code: 2) }
                repoPath = rest[idx]
            case "--case":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--case requires a case id.", code: 2) }
                caseIDs.insert(rest[idx])
            case "--backend":
                idx += 1
                guard idx < rest.count, let parsed = CodingReplayOptions.parseBackend(rest[idx]) else {
                    throw Failure(message: "--backend must be copilot, claude, codex, antigravity, or acp.", code: 2)
                }
                backend = parsed
            case "--model":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--model requires a model id.", code: 2) }
                model = rest[idx]
            case "--effort":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--effort requires a reasoning effort.", code: 2) }
                effort = rest[idx]
            case "--tier":
                idx += 1
                guard idx < rest.count, let parsed = ModelTier(model: rest[idx]) else {
                    throw Failure(message: "--tier must be fast, standard, or deep.", code: 2)
                }
                tier = parsed
            case "--dry-run":
                dryRun = true
            case "--verify-reference":
                dryRun = true
                verifyReference = true
            case "--no-telemetry":
                recordTelemetry = false
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(rest[idx]).\n\(evalUsage)", code: 2)
            }
            idx += 1
        }

        let report: HarnessEvalReport
        if suite == .coding {
            let cwd = repoPath.map { ($0 as NSString).expandingTildeInPath } ?? FileManager.default.currentDirectoryPath
            let options = CodingReplayOptions(
                repoURL: URL(fileURLWithPath: cwd, isDirectory: true),
                manifestURL: manifestPath.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) },
                caseFilterIDs: caseIDs,
                backend: backend,
                model: model,
                effort: effort,
                tier: tier,
                dryRun: dryRun,
                verifyReference: verifyReference,
                recordTelemetry: recordTelemetry
            )
            report = try HarnessEvalRunner.shared.runCoding(options: options, persist: true)
        } else {
            report = try HarnessEvalRunner.shared.run(suite: suite, persist: true)
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print(Self.formatEvalReport(report))
        }
        return report.passed ? 0 : 1
    }

    static func formatEvalReport(_ report: HarnessEvalReport) -> String {
        var lines: [String] = []
        if let coding = report.codingSummary {
            let mode = coding.dryRun ? "dry-run" : (coding.backend ?? "default")
            let modelTag = coding.model.map { "/\($0)" } ?? ""
            let tierTag = coding.tier.map { " [\($0)]" } ?? ""
            lines.append("Cantrip coding replay evals (\(mode)\(modelTag)\(tierTag)) — \(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) (\(String(format: "%.1f%%", coding.passRate * 100))) in \(fmtMS(report.durationMS))")
            var scoreParts: [String] = []
            if let avgTurns = coding.avgTurnsToDone {
                scoreParts.append(String(format: "avg turns/solved=%.1f", avgTurns))
            }
            if let medianMS = coding.medianWallClockMS {
                scoreParts.append("median=\(fmtMS(medianMS))")
            }
            if let cache = coding.cacheHitRate {
                scoreParts.append(String(format: "cache=%.1f%%", cache * 100))
            }
            if let cost = coding.totalCostUSD {
                scoreParts.append("cost=\(fmtUSD(cost))")
            }
            if let cps = coding.costPerSolvedCaseUSD {
                scoreParts.append("cost/solved=\(fmtUSD(cps))")
            }
            if !scoreParts.isEmpty {
                lines.append("  Scores: \(scoreParts.joined(separator: " · "))")
            }
        } else {
            lines.append("Cantrip deterministic evals (\(report.suite)) — \(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) passed in \(report.durationMS)ms")
        }
        for item in report.cases {
            let mark = item.passed ? "PASS" : "FAIL"
            lines.append("  [\(mark)] \(item.id) (\(fmtMS(item.durationMS))) — \(item.detail)")
        }
        return lines.joined(separator: "\n")
    }

    private static func fmtMS(_ v: Int) -> String {
        if v >= 60_000 { return String(format: "%.1fm", Double(v) / 60_000) }
        if v >= 1_000 { return String(format: "%.1fs", Double(v) / 1_000) }
        return "\(v)ms"
    }

    private static func fmtUSD(_ v: Double) -> String {
        v < 0.1 ? String(format: "$%.3f", v) : String(format: "$%.2f", v)
    }

    static func formatTelemetrySummary(_ s: HarnessTelemetrySummary) -> String {
        func fmtPct(_ v: Double?) -> String {
            guard let v else { return "n/a" }
            return String(format: "%.1f%%", v * 100)
        }
        func fmtMSOpt(_ v: Int?) -> String {
            guard let v else { return "n/a" }
            return fmtMS(v)
        }
        func fmtUSDOpt(_ v: Double?) -> String {
            guard let v else { return "n/a" }
            return fmtUSD(v)
        }
        func fmtTok(_ v: Int?) -> String {
            guard let v else { return "n/a" }
            if v >= 1_000_000 { return String(format: "%.2fM", Double(v) / 1_000_000) }
            if v >= 1_000 { return String(format: "%.1fk", Double(v) / 1_000) }
            return "\(v)"
        }

        /// Each day's cost, and how much of the day it covers when some turns recorded none.
        func fmtDay(_ day: HarnessDailyCost) -> String {
            let label = day.day.formatted(.dateTime.month(.abbreviated).day())
            let coverage = day.turnsWithCost < day.turns ? " (\(day.turnsWithCost) of \(day.turns) turns)" : ""
            return "\(label) \(fmtUSDOpt(day.costUSD))\(coverage)"
        }

        var lines: [String] = [
            "Cantrip Harness Telemetry — last \(s.days)d (grouped by \(s.groupBy.rawValue))",
            "  Turns: \(s.turnCount) (run success: \(fmtPct(s.turnPassRate)), smart-routed: \(s.smartRoutedTurnCount)) · Handoffs: \(s.handoffCount) · Sandboxed turns: \(s.sandboxedTurnCount) (violations: \(s.sandboxViolationTotal))",
            "  Tokens: in=\(fmtTok(s.totalInputTokens)) cached=\(fmtTok(s.totalCachedTokens)) out=\(fmtTok(s.totalOutputTokens)) · Cache hit: \(fmtPct(s.cacheHitRate)) · Cost: \(fmtUSDOpt(s.totalCostUSD)) for \(s.turnsWithCostData) of \(s.turnCount) turns (per successful run: \(fmtUSDOpt(s.costPerSolvedTurnUSD)))",
            "  Cost by day: \(s.costByDay.isEmpty ? "n/a" : s.costByDay.map(fmtDay).joined(separator: " · "))",
            "  Wall time: median=\(fmtMSOpt(s.medianWallClockMS)) p95=\(fmtMSOpt(s.p95WallClockMS)) · Avg turns/handoff: \(s.avgTurnsToDone.map { String(format: "%.1f", $0) } ?? "n/a")",
            "  Fallbacks: \(s.fallbackTurnCount) (\(fmtPct(s.fallbackRate)))\(s.fallbackReasonSummary.map { " [\($0)]" } ?? "") · Done-When 1st-pass: \(s.doneWhenFirstPassCount)/\(s.doneWhenCheckedCount) (\(fmtPct(s.doneWhenFirstPassRate)))",
            "  Hooks: \(s.hookEvaluations) evals, \(s.hookCatches) catches (\(fmtPct(s.hookCatchRate))) · Specialist consults: \(s.specialistConsultCount) (avg \(fmtMSOpt(s.avgSpecialistConsultMS)))",
            "  Gates: \(s.gateRuns) ran (\(s.gatePasses) pass / \(s.gateFails) fail) · \(s.gateCacheHits) cache hits (\(fmtPct(s.gateCacheHitRate))) · \(s.gateSkips) skipped · avg inner=\(fmtMSOpt(s.avgInnerGateMS)) ship=\(fmtMSOpt(s.avgShipGateMS))"
        ]

        if let line = s.doneWhenLine { lines.append("  " + line) }
        if let n = s.backendReportedCount, n > 0, let completed = s.backendCompletionCount {
            lines.append("  Backend completed: \(completed)/\(n) measured turns")
        }
        if let prompts = s.promptComparisons, !prompts.isEmpty {
            lines.append("  Prompt comparisons: \(prompts.count) · cantrip telemetry prompts --days \(s.days)")
        }
        for (label, counts) in [("Turns", s.acceptanceCounts), ("Handoffs", s.handoffAcceptanceCounts)] {
            if let counts, !counts.isEmpty {
                lines.append("  \(label) acceptance: " + counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
            }
        }
        for trend in s.trends ?? [] {
            let values = trend.metrics.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.p50)/\($0.value.p95) [n=\($0.value.count)]" }
            lines.append("  \(trend.lane.rawValue) p50/p95: " + values.joined(separator: " "))
        }
        switch s.groupBy {
        case .model:
            lines.append("By Model (\(s.byModel.count)):")
            if s.byModel.isEmpty {
                lines.append("  No turns recorded in this period.")
            } else {
                for row in s.byModel {
                    lines.append("  \(row.backend)/\(row.model): \(row.turns) turns · run success=\(fmtPct(row.passRate)) · in=\(fmtTok(row.inputTokens)) cache=\(fmtPct(row.cacheHitRate)) · cost/success=\(fmtUSDOpt(row.costPerSolvedTurnUSD)) · median=\(fmtMSOpt(row.medianWallClockMS)) · fallbacks=\(row.fallbackCount)")
                }
            }
        case .tier:
            lines.append("By Tier (\(s.byTier.count)):")
            if s.byTier.isEmpty {
                lines.append("  No turns recorded in this period.")
            } else {
                for row in s.byTier {
                    let smartNote = row.smartRoutedTurns > 0 ? " (\(row.smartRoutedTurns) smart)" : ""
                    lines.append("  \(row.label)\(smartNote): \(row.turns) turns · run success=\(fmtPct(row.passRate)) · cache=\(fmtPct(row.cacheHitRate)) · cost/success=\(fmtUSDOpt(row.costPerSolvedTurnUSD)) · median=\(fmtMSOpt(row.medianWallClockMS)) · fallbacks=\(row.fallbackCount)")
                }
            }
        case .tab:
            lines.append("By Tab (\(s.byTab.count), anonymized):")
            if s.byTab.isEmpty {
                lines.append("  No tabs recorded in this period.")
            } else {
                for row in s.byTab {
                    lines.append("  \(row.tabKey) (\(row.tabKind)): \(row.turns) turns, \(row.handoffs) handoffs · tokens=\(fmtTok(row.totalTokens)) · median=\(fmtMSOpt(row.medianWallClockMS)) · 1st-pass=\(fmtPct(row.doneWhenFirstPassRate))")
                }
            }
        case .hook:
            lines.append("By Hook (\(s.byHook.count)):")
            if s.byHook.isEmpty {
                lines.append("  No hook evaluations recorded in this period.")
            } else {
                for row in s.byHook {
                    let roi = row.lowROI ? " [low-ROI: 0 catches]" : ""
                    lines.append("  \(row.hookEvent)/\(row.hookKey): \(row.evaluations) evals, \(row.catches) catches (\(fmtPct(row.catchRate))), avg \(fmtMSOpt(row.avgDurationMS))\(roi)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension HarnessTelemetrySummary {
    /// "Done-When handoffs: 4 met · 3 failed · 12 waiting (install 5, …) · 11 unchecked · 1st-pass 4/7 graded":
    /// waiting and undecided checks apart from real failures. Nil without any checked handoff.
    var doneWhenLine: String? {
        guard let counts = doneWhenStandingCounts, !counts.isEmpty else { return nil }
        let waiting = doneWhenWaitingCounts ?? [:]
        let kinds = CantripHomeProvedLater.Kind.allCases.compactMap { kind in
            waiting[kind.rawValue].map { "\(kind.rawValue) \($0)" }
        }
        var parts = ["\(counts["met"] ?? 0) met", "\(counts["failed"] ?? 0) failed",
                     "\(counts["waiting"] ?? 0) waiting" + (kinds.isEmpty ? "" : " (\(kinds.joined(separator: ", ")))"),
                     "\(counts["unchecked"] ?? 0) unchecked"]
        if let failed = counts["checkFailed"], failed > 0 { parts.append("\(failed) check failed") }
        if let legacy = counts["legacy"], legacy > 0 { parts.append("\(legacy) recorded before the split") }
        parts.append("1st-pass \(doneWhenFirstPassCount)/\(doneWhenCheckedCount) graded")
        return "Done-When handoffs: " + parts.joined(separator: " · ")
    }
}
