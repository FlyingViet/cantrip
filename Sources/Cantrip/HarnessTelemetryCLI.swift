import Foundation

// MARK: - CLI (`cantrip telemetry summary` & `cantrip eval run`)

extension CantripCLI {
    static let telemetryUsage = """
    Usage:
      cantrip telemetry summary [--days N] [--by model|tab|hook] [--json]
    """

    static let evalUsage = """
    Usage:
      cantrip eval run [--suite all|policy|sandbox|hooks|protocol] [--json]
    """

    static func telemetry(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased() ?? "summary"
        if first == "help" || first == "--help" || first == "-h" {
            print(telemetryUsage)
            return 0
        }
        guard first == "summary" || first.hasPrefix("--") else {
            throw Failure(message: "Unknown telemetry action \(first).\n\(telemetryUsage)", code: 2)
        }
        let rest = first == "summary" ? Array(arguments.dropFirst()) : arguments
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
                    throw Failure(message: "--by must be model, tab, or hook.", code: 2)
                }
                groupBy = parsed
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(rest[idx]).\n\(telemetryUsage)", code: 2)
            }
            idx += 1
        }

        let summary = HarnessTelemetryStore.shared.summary(days: days, groupBy: groupBy)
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
        var idx = 0
        while idx < rest.count {
            switch rest[idx] {
            case "--suite":
                idx += 1
                guard idx < rest.count, let parsed = HarnessEvalSuite(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--suite must be all, policy, sandbox, hooks, or protocol.", code: 2)
                }
                suite = parsed
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(rest[idx]).\n\(evalUsage)", code: 2)
            }
            idx += 1
        }

        let report = try HarnessEvalRunner.shared.run(suite: suite, persist: true)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print("Cantrip deterministic evals (\(report.suite)) — \(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) passed in \(report.durationMS)ms")
            for item in report.cases {
                let mark = item.passed ? "PASS" : "FAIL"
                print("  [\(mark)] \(item.id) (\(item.durationMS)ms) — \(item.detail)")
            }
        }
        return report.passed ? 0 : 1
    }

    static func formatTelemetrySummary(_ s: HarnessTelemetrySummary) -> String {
        func fmtPct(_ v: Double?) -> String {
            guard let v else { return "n/a" }
            return String(format: "%.1f%%", v * 100)
        }
        func fmtMS(_ v: Int?) -> String {
            guard let v else { return "n/a" }
            if v >= 60_000 { return String(format: "%.1fm", Double(v) / 60_000) }
            if v >= 1_000 { return String(format: "%.1fs", Double(v) / 1_000) }
            return "\(v)ms"
        }
        func fmtTok(_ v: Int?) -> String {
            guard let v else { return "n/a" }
            if v >= 1_000_000 { return String(format: "%.2fM", Double(v) / 1_000_000) }
            if v >= 1_000 { return String(format: "%.1fk", Double(v) / 1_000) }
            return "\(v)"
        }

        var lines: [String] = [
            "Cantrip Harness Telemetry — last \(s.days)d (grouped by \(s.groupBy.rawValue))",
            "  Turns: \(s.turnCount) · Handoffs: \(s.handoffCount) · Sandboxed turns: \(s.sandboxedTurnCount) (violations: \(s.sandboxViolationTotal))",
            "  Tokens: in=\(fmtTok(s.totalInputTokens)) cached=\(fmtTok(s.totalCachedTokens)) out=\(fmtTok(s.totalOutputTokens)) · Cache hit: \(fmtPct(s.cacheHitRate))",
            "  Wall time: median=\(fmtMS(s.medianWallClockMS)) p95=\(fmtMS(s.p95WallClockMS)) · Avg turns/handoff: \(s.avgTurnsToDone.map { String(format: "%.1f", $0) } ?? "n/a")",
            "  Fallbacks: \(s.fallbackTurnCount) (\(fmtPct(s.fallbackRate))) · Done-When 1st-pass: \(s.doneWhenFirstPassCount)/\(s.doneWhenCheckedCount) (\(fmtPct(s.doneWhenFirstPassRate)))",
            "  Hooks: \(s.hookEvaluations) evals, \(s.hookCatches) catches (\(fmtPct(s.hookCatchRate))) · Specialist consults: \(s.specialistConsultCount) (avg \(fmtMS(s.avgSpecialistConsultMS)))",
            "  Gates: \(s.gateRuns) ran (\(s.gatePasses) pass / \(s.gateFails) fail) · \(s.gateCacheHits) cache hits (\(fmtPct(s.gateCacheHitRate))) · \(s.gateSkips) skipped · avg inner=\(fmtMS(s.avgInnerGateMS)) ship=\(fmtMS(s.avgShipGateMS))"
        ]

        switch s.groupBy {
        case .model:
            lines.append("By Model (\(s.byModel.count)):")
            if s.byModel.isEmpty {
                lines.append("  No turns recorded in this period.")
            } else {
                for row in s.byModel {
                    lines.append("  \(row.backend)/\(row.model): \(row.turns) turns · in=\(fmtTok(row.inputTokens)) cache=\(fmtPct(row.cacheHitRate)) · median=\(fmtMS(row.medianWallClockMS)) · fallbacks=\(row.fallbackCount)")
                }
            }
        case .tab:
            lines.append("By Tab (\(s.byTab.count), anonymized):")
            if s.byTab.isEmpty {
                lines.append("  No tabs recorded in this period.")
            } else {
                for row in s.byTab {
                    lines.append("  \(row.tabKey) (\(row.tabKind)): \(row.turns) turns, \(row.handoffs) handoffs · tokens=\(fmtTok(row.totalTokens)) · median=\(fmtMS(row.medianWallClockMS)) · 1st-pass=\(fmtPct(row.doneWhenFirstPassRate))")
                }
            }
        case .hook:
            lines.append("By Hook (\(s.byHook.count)):")
            if s.byHook.isEmpty {
                lines.append("  No hook evaluations recorded in this period.")
            } else {
                for row in s.byHook {
                    let roi = row.lowROI ? " [low-ROI: 0 catches]" : ""
                    lines.append("  \(row.hookEvent)/\(row.hookKey): \(row.evaluations) evals, \(row.catches) catches (\(fmtPct(row.catchRate))), avg \(fmtMS(row.avgDurationMS))\(roi)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}
