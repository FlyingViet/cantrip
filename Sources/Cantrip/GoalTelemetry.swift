import Foundation

enum TelemetryDirection: String, Codable, Equatable, Sendable {
    case higherIsBetter
    case lowerIsBetter
}

enum TelemetryRegressionAction: String, Codable, Equatable, Sendable {
    /// Marks the milestone blocked and trips the Goal circuit breaker with escalation.
    case tripMilestone
    /// Records and surfaces the regression visibly without blocking the Goal.
    case warnOnly
    /// Trips the milestone and attaches an actionable diagnostic/rollback recommendation.
    case triggerDiagnostic
}

/// Typed KPI collector attached to a `GoalRecord` (evaluated against a JSON file, allowlisted
/// command JSON output, or read-only policy-checked MCP tool).
struct GoalTelemetryCollector: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var label: String
    var unit: String?
    var direction: TelemetryDirection
    /// Permitted percentage degradation vs baseline/previous snapshot before flagging a regression.
    var tolerancePercent: Double
    var absoluteFloor: Double?
    var absoluteCeiling: Double?
    var onRegression: TelemetryRegressionAction?

    // Source options (exactly one source kind should be populated)
    var jsonPath: String?
    var executable: String?
    var arguments: [String]?
    var workdir: String?
    var timeoutSeconds: Int?
    var mcpServer: String?
    var mcpTool: String?
    var mcpArguments: [String: String]?

    /// Dot-separated path into the JSON object (e.g. `"metrics.fps"`, `"summary.memory_mb"`).
    var fieldPath: String

    var effectiveAction: TelemetryRegressionAction { onRegression ?? .tripMilestone }
    var effectiveTolerance: Double { min(max(tolerancePercent, 0), 100) }

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "label": label,
            "direction": direction.rawValue,
            "tolerancePercent": effectiveTolerance,
            "onRegression": effectiveAction.rawValue,
            "fieldPath": fieldPath,
        ]
        if let unit { obj["unit"] = unit }
        if let absoluteFloor { obj["absoluteFloor"] = absoluteFloor }
        if let absoluteCeiling { obj["absoluteCeiling"] = absoluteCeiling }
        if let jsonPath { obj["jsonPath"] = jsonPath }
        if let executable { obj["executable"] = executable }
        if let arguments { obj["arguments"] = arguments }
        if let workdir { obj["workdir"] = workdir }
        if let mcpServer { obj["mcpServer"] = mcpServer }
        if let mcpTool { obj["mcpTool"] = mcpTool }
        return obj
    }
}

struct GoalTelemetrySample: Codable, Equatable, Identifiable, Sendable {
    var id: String { collectorID }
    let collectorID: String
    let label: String
    var unit: String?
    let direction: TelemetryDirection
    let value: Double
    var baselineValue: Double?
    var previousValue: Double?
    /// Signed percentage change vs reference (`(value - ref) / abs(ref) * 100`).
    var deltaPercent: Double?
    let regressed: Bool
    var reason: String?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "collectorID": collectorID,
            "label": label,
            "direction": direction.rawValue,
            "value": value,
            "regressed": regressed,
        ]
        if let unit { obj["unit"] = unit }
        if let baselineValue { obj["baselineValue"] = baselineValue }
        if let previousValue { obj["previousValue"] = previousValue }
        if let deltaPercent { obj["deltaPercent"] = deltaPercent }
        if let reason { obj["reason"] = reason }
        return obj
    }
}

struct GoalTelemetrySnapshot: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var milestoneID: String?
    var commitSHA: String?
    let capturedAt: Date
    let samples: [GoalTelemetrySample]
    let hasRegression: Bool
    let summary: String

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "capturedAt": capturedAt.timeIntervalSince1970,
            "samples": samples.map(\.json),
            "hasRegression": hasRegression,
            "summary": summary,
        ]
        if let milestoneID { obj["milestoneID"] = milestoneID }
        if let commitSHA { obj["commitSHA"] = commitSHA }
        return obj
    }
}

struct GoalTelemetryContext {
    var now: @MainActor () -> Date = { Date() }
    var runCommand: @Sendable (_ executable: String, _ arguments: [String], _ workdir: String?, _ timeoutSeconds: Int) async -> GoalPredicateContext.CommandResult
        = { await GoalPredicateEvaluator.defaultRunCommand(executable: $0, arguments: $1, workdir: $2, timeoutSeconds: $3) }
    var callReadOnlyMCP: @Sendable (_ server: String, _ tool: String, _ arguments: [String: String]) async throws -> Data
        = { try await GoalTelemetryEvaluator.defaultMCPCall(server: $0, tool: $1, arguments: $2) }
}

/// Validates and evaluates typed KPI collectors and detects regressions against baseline or
/// previous snapshots.
enum GoalTelemetryEvaluator {
    static let maximumCollectorsPerGoal = 12
    static let maximumSnapshotsPerGoal = 30

    static func validate(_ collector: GoalTelemetryCollector, allowCommandExecution: Bool) throws {
        let id = collector.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.count <= 64, id == collector.id else {
            throw CantripHomeError(400, "Telemetry collector id must be 1-64 non-whitespace characters.")
        }
        guard !collector.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              collector.label.count <= 120 else {
            throw CantripHomeError(400, "Telemetry collector '\(id)' needs a label (1-120 chars).")
        }
        guard !collector.fieldPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CantripHomeError(400, "Telemetry collector '\(id)' requires a JSON fieldPath.")
        }
        guard collector.tolerancePercent.isFinite, collector.tolerancePercent >= 0, collector.tolerancePercent <= 100 else {
            throw CantripHomeError(400, "Telemetry collector '\(id)' tolerancePercent must be between 0 and 100.")
        }

        let hasFile = collector.jsonPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasExe = collector.executable?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasMCP = collector.mcpServer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && collector.mcpTool?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard [hasFile, hasExe, hasMCP].filter({ $0 }).count == 1 else {
            throw CantripHomeError(400, "Telemetry collector '\(id)' must specify exactly one source: jsonPath, executable, or mcpServer+mcpTool.")
        }

        if let file = collector.jsonPath, !file.isEmpty {
            let canonical = try GoalPredicateEvaluator.canonicalPath(file)
            try GoalPredicateEvaluator.assertNotInCantripState(canonical, label: "Telemetry jsonPath")
        }
        if let exe = collector.executable, !exe.isEmpty {
            guard allowCommandExecution else {
                throw CantripHomeError(403, "Model-emitted cantrip-goal blocks cannot attach command-backed telemetry collectors; use jsonPath or a read-only MCP tool.")
            }
            _ = try GoalPredicateEvaluator.validateExecutable(exe, arguments: collector.arguments ?? [], workdir: collector.workdir)
        }
        if let server = collector.mcpServer, let tool = collector.mcpTool, !server.isEmpty, !tool.isEmpty {
            if let refusal = HomeViews.policyRefusal(server: server, tool: tool) {
                throw CantripHomeError(403, refusal)
            }
        }
    }

    @MainActor
    static func capture(
        collectors: [GoalTelemetryCollector],
        previousSnapshots: [GoalTelemetrySnapshot],
        milestoneID: String?,
        commitSHA: String?,
        context: GoalTelemetryContext
    ) async throws -> (snapshot: GoalTelemetrySnapshot, trippingReasons: [String], triggerDiagnostic: Bool) {
        let baseline = previousSnapshots.first { !$0.hasRegression } ?? previousSnapshots.first
        let previous = previousSnapshots.last

        var samples: [GoalTelemetrySample] = []
        var trippingReasons: [String] = []
        var triggerDiagnostic = false

        for collector in collectors {
            let data = try await fetchJSON(for: collector, context: context)
            let value = try extractNumericField(collector.fieldPath, from: data, collectorID: collector.id)
            let baselineVal = baseline?.samples.first(where: { $0.collectorID == collector.id })?.value
            let previousVal = previous?.samples.first(where: { $0.collectorID == collector.id })?.value
            let reference = baselineVal ?? previousVal

            let deltaPct: Double?
            if let reference, abs(reference) > 1e-9 {
                deltaPct = (((value - reference) / abs(reference)) * 1000).rounded() / 10
            } else {
                deltaPct = nil
            }

            let evaluation = checkRegression(
                value: value,
                reference: reference,
                collector: collector
            )
            let sample = GoalTelemetrySample(
                collectorID: collector.id,
                label: collector.label,
                unit: collector.unit,
                direction: collector.direction,
                value: (value * 100).rounded() / 100,
                baselineValue: baselineVal,
                previousValue: previousVal,
                deltaPercent: deltaPct,
                regressed: evaluation.regressed,
                reason: evaluation.reason
            )
            samples.append(sample)

            if evaluation.regressed, let reason = evaluation.reason {
                switch collector.effectiveAction {
                case .warnOnly:
                    break
                case .tripMilestone:
                    trippingReasons.append(reason)
                case .triggerDiagnostic:
                    trippingReasons.append(reason)
                    triggerDiagnostic = true
                }
            }
        }

        let hasRegression = samples.contains(where: \.regressed)
        let summary: String
        if hasRegression {
            let issues = samples.compactMap { $0.regressed ? $0.reason : nil }
            summary = "Regression detected: " + issues.joined(separator: "; ")
        } else {
            summary = samples.map { s in
                let u = s.unit.map { " \($0)" } ?? ""
                return "\(s.label): \(formatMetric(s.value))\(u)"
            }.joined(separator: " · ")
        }

        let snapshot = GoalTelemetrySnapshot(
            id: UUID(),
            milestoneID: milestoneID,
            commitSHA: commitSHA,
            capturedAt: context.now(),
            samples: samples,
            hasRegression: hasRegression,
            summary: summary
        )
        return (snapshot, trippingReasons, triggerDiagnostic)
    }

    static func checkRegression(
        value: Double,
        reference: Double?,
        collector: GoalTelemetryCollector
    ) -> (regressed: Bool, reason: String?) {
        let unitSuffix = collector.unit.map { " \($0)" } ?? ""
        if let floor = collector.absoluteFloor, value < floor {
            return (true, "\(collector.label) dropped to \(formatMetric(value))\(unitSuffix) (below floor \(formatMetric(floor))\(unitSuffix))")
        }
        if let ceiling = collector.absoluteCeiling, value > ceiling {
            return (true, "\(collector.label) reached \(formatMetric(value))\(unitSuffix) (above ceiling \(formatMetric(ceiling))\(unitSuffix))")
        }
        guard let ref = reference else { return (false, nil) }
        let tol = collector.effectiveTolerance
        let ratio = tol / 100.0
        switch collector.direction {
        case .higherIsBetter:
            let limit = ref >= 0 ? ref * (1.0 - ratio) : ref * (1.0 + ratio)
            if value < limit - 1e-9 {
                let pct = abs(ref) > 1e-9 ? ((value - ref) / abs(ref)) * 100.0 : 0
                return (true, "\(collector.label) regressed to \(formatMetric(value))\(unitSuffix) vs \(formatMetric(ref))\(unitSuffix) (\(String(format: "%.1f", pct))%, limit -\(formatMetric(tol))%)")
            }
        case .lowerIsBetter:
            let limit = ref >= 0 ? ref * (1.0 + ratio) : ref * (1.0 - ratio)
            if value > limit + 1e-9 {
                let pct = abs(ref) > 1e-9 ? ((value - ref) / abs(ref)) * 100.0 : 0
                return (true, "\(collector.label) regressed to \(formatMetric(value))\(unitSuffix) vs \(formatMetric(ref))\(unitSuffix) (+\(String(format: "%.1f", pct))%, limit +\(formatMetric(tol))%)")
            }
        }
        return (false, nil)
    }

    private static func fetchJSON(for collector: GoalTelemetryCollector, context: GoalTelemetryContext) async throws -> Data {
        if let path = collector.jsonPath, !path.isEmpty {
            let canonical = try GoalPredicateEvaluator.canonicalPath(path)
            try GoalPredicateEvaluator.assertNotInCantripState(canonical, label: "Telemetry jsonPath")
            let attrs = try FileManager.default.attributesOfItem(atPath: canonical)
            if let size = attrs[.size] as? Int, size > 2_000_000 {
                throw CantripHomeError(413, "Telemetry JSON file exceeds 2 MB limit.")
            }
            return try Data(contentsOf: URL(fileURLWithPath: canonical))
        }
        if let exe = collector.executable, !exe.isEmpty {
            let validExe = try GoalPredicateEvaluator.validateExecutable(exe, arguments: collector.arguments ?? [], workdir: collector.workdir)
            let validWorkdir = try collector.workdir.flatMap { $0.isEmpty ? nil : try GoalPredicateEvaluator.canonicalPath($0) }
            let timeout = min(max(collector.timeoutSeconds ?? 30, 1), GoalPredicateEvaluator.maximumTimeoutSeconds)
            let result = await context.runCommand(validExe, collector.arguments ?? [], validWorkdir, timeout)
            guard !result.timedOut else {
                throw CantripHomeError(504, "Telemetry collector '\(collector.id)' timed out after \(timeout)s.")
            }
            guard result.exitCode == 0 else {
                throw CantripHomeError(502, "Telemetry collector '\(collector.id)' exited with status \(result.exitCode).")
            }
            return result.stdout
        }
        if let server = collector.mcpServer, let tool = collector.mcpTool, !server.isEmpty, !tool.isEmpty {
            if let refusal = HomeViews.policyRefusal(server: server, tool: tool) {
                throw CantripHomeError(403, refusal)
            }
            return try await context.callReadOnlyMCP(server, tool, collector.mcpArguments ?? [:])
        }
        throw CantripHomeError(400, "Telemetry collector '\(collector.id)' has no valid source.")
    }

    private static func extractNumericField(_ fieldPath: String, from data: Data, collectorID: String) throws -> Double {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw CantripHomeError(422, "Telemetry collector '\(collectorID)' returned invalid JSON.")
        }
        var current: Any? = root
        for key in fieldPath.split(separator: ".").map(String.init) {
            if let dict = current as? [String: Any] {
                current = dict[key]
            } else if let arr = current as? [Any], let idx = Int(key), arr.indices.contains(idx) {
                current = arr[idx]
            } else {
                current = nil
                break
            }
        }
        guard let number = current as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw CantripHomeError(422, "Telemetry field '\(fieldPath)' in '\(collectorID)' is missing or not numeric.")
        }
        let val = number.doubleValue
        guard val.isFinite else {
            throw CantripHomeError(422, "Telemetry field '\(fieldPath)' in '\(collectorID)' is not finite.")
        }
        return val
    }

    nonisolated static func defaultMCPCall(server: String, tool: String, arguments: [String: String]) async throws -> Data {
        let jsonArgs = arguments.isEmpty ? nil : HomeViewJSON.object(arguments.mapValues { .string($0) })
        let call = HomeViewSource.ToolCall(server: server, name: tool, arguments: jsonArgs)
        let text = try await HomeViews.relayCall(call)
        return Data(text.utf8)
    }

    private static func formatMetric(_ value: Double) -> String {
        value.rounded() == value ? String(Int64(value)) : String(format: "%.1f", value)
    }
}
