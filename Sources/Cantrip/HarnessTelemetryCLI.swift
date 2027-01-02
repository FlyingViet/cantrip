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
      cantrip eval run [--suite all|policy|sandbox|hooks|protocol|tasks|coding] [--json]
                       [--manifest PATH] [--repo PATH] [--case ID]...
                       [--backend copilot|claude|codex|antigravity|acp|local]
                       [--model MODEL] [--effort LEVEL] [--tier fast|standard|deep]
                       [--endpoint URL] [--api-key-env VAR]
                       [--temperature FLOAT] [--max-tokens N]
                       [--prompt-profile default|concise|strict-tools|local-compact]
                       [--system-prompt TEXT | --system-prompt-file PATH]
                       [--tool-mode auto|native|text|none]
                       [--trials K] [--dry-run] [--verify-reference]
                       [--no-telemetry] [--no-archive]
      cantrip eval list [--suite tasks|coding|all] [--limit N] [--json]
      cantrip eval compare <runA> <runB> [<runC>...] [--json]

    Notes:
      - Default `--suite all` runs ONLY deterministic zero-LLM suites (policy, sandbox, hooks, protocol) in <2s.
      - `--suite tasks` runs the fast repo-isolated harness & tool-use suite (`.cantrip/task-evals.json`).
      - `--suite coding` replays real historical commits inside clean ephemeral git worktrees (`.cantrip/coding-evals.json`).
      - Archived runs live in `~/.cache/Cantrip/eval-runs/`; pass run IDs, unique prefixes, file paths,
        or aliases (`latest`, `latest-tasks`, `latest-coding`) to `cantrip eval compare`.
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
        if first == "list" {
            return try evalList(Array(arguments.dropFirst()))
        }
        if first == "compare" {
            return try evalCompare(Array(arguments.dropFirst()))
        }
        guard first == "run" || first.hasPrefix("--") else {
            throw Failure(message: "Unknown eval action \(first).\n\(evalUsage)", code: 2)
        }
        let rest = first == "run" ? Array(arguments.dropFirst()) : arguments
        let parsed = try parseEvalRunArguments(rest)

        let report: HarnessEvalReport
        if parsed.suite == .tasks {
            report = try HarnessEvalRunner.shared.runTasks(options: parsed.options, persist: true)
        } else if parsed.suite == .coding {
            report = try HarnessEvalRunner.shared.runCoding(options: parsed.options, persist: true)
        } else {
            report = try HarnessEvalRunner.shared.run(suite: parsed.suite, persist: true)
        }
        if parsed.json {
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

    struct ParsedEvalRunArguments {
        let suite: HarnessEvalSuite
        let json: Bool
        let options: CodingReplayOptions
    }

    @MainActor
    static func parseEvalRunArguments(_ rest: [String]) throws -> ParsedEvalRunArguments {
        var suite: HarnessEvalSuite = .all
        var json = false
        var manifestPath: String?
        var repoPath: String?
        var caseIDs: Set<String> = []
        var backend: BackendKind?
        var model: String?
        var effort: String?
        var tier: ModelTier?
        var endpoint: String?
        var apiKey: String?
        var temperature: Double?
        var maxTokens: Int?
        var promptProfile: LocalEvalPromptProfile?
        var systemPrompt: String?
        var toolMode: EvalToolMode?
        var trials = 1
        var dryRun = false
        var verifyReference = false
        var recordTelemetry = true
        var archiveRun = true

        var idx = 0
        while idx < rest.count {
            switch rest[idx] {
            case "--suite":
                idx += 1
                guard idx < rest.count, let parsed = HarnessEvalSuite(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--suite must be all, policy, sandbox, hooks, protocol, tasks, or coding.", code: 2)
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
                    throw Failure(message: "--backend must be copilot, claude, codex, antigravity, acp, or local.", code: 2)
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
            case "--endpoint", "--base-url":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--endpoint requires an OpenAI-compatible base URL.", code: 2) }
                endpoint = rest[idx]
            case "--api-key":
                throw Failure(
                    message: "--api-key is disallowed to avoid exposing secrets in process listings and shell history; set CANTRIP_LOCAL_API_KEY or pass --api-key-env <VAR>.",
                    code: 2
                )
            case "--api-key-env":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--api-key-env requires an environment variable name.", code: 2) }
                let envName = rest[idx].trimmingCharacters(in: .whitespacesAndNewlines)
                let envRange = NSRange(envName.startIndex..., in: envName)
                let envRx = try? NSRegularExpression(pattern: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#)
                guard envRx?.firstMatch(in: envName, range: envRange) != nil else {
                    throw Failure(message: "--api-key-env must be a valid environment variable name.", code: 2)
                }
                guard let resolvedKey = ProcessInfo.processInfo.environment[envName]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !resolvedKey.isEmpty else {
                    throw Failure(message: "Environment variable '\(envName)' is not set or empty.", code: 2)
                }
                apiKey = resolvedKey
            case "--temperature":
                idx += 1
                guard idx < rest.count, let parsed = Double(rest[idx]), parsed.isFinite, parsed >= 0.0, parsed <= 2.0 else {
                    throw Failure(message: "--temperature must be a number between 0.0 and 2.0.", code: 2)
                }
                temperature = parsed
            case "--max-tokens":
                idx += 1
                guard idx < rest.count, let parsed = Int(rest[idx]), parsed >= 64, parsed <= 65_536 else {
                    throw Failure(message: "--max-tokens must be an integer between 64 and 65536.", code: 2)
                }
                maxTokens = parsed
            case "--prompt-profile":
                idx += 1
                guard idx < rest.count, let parsed = LocalEvalPromptProfile(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--prompt-profile must be default, concise, strict-tools, or local-compact.", code: 2)
                }
                promptProfile = parsed
            case "--system-prompt":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--system-prompt requires prompt text.", code: 2) }
                systemPrompt = rest[idx]
            case "--system-prompt-file":
                idx += 1
                guard idx < rest.count else { throw Failure(message: "--system-prompt-file requires a file path.", code: 2) }
                let expanded = (rest[idx] as NSString).expandingTildeInPath
                guard let text = try? String(contentsOfFile: expanded, encoding: .utf8) else {
                    throw Failure(message: "Could not read --system-prompt-file at \(rest[idx]).", code: 2)
                }
                systemPrompt = text
            case "--tool-mode":
                idx += 1
                guard idx < rest.count, let parsed = EvalToolMode(rawValue: rest[idx].lowercased()) else {
                    throw Failure(message: "--tool-mode must be auto, native, text, or none.", code: 2)
                }
                toolMode = parsed
            case "--trials":
                idx += 1
                guard idx < rest.count, let parsed = Int(rest[idx]), parsed >= 1, parsed <= 20 else {
                    throw Failure(message: "--trials must be an integer between 1 and 20.", code: 2)
                }
                trials = parsed
            case "--dry-run":
                dryRun = true
            case "--verify-reference":
                dryRun = true
                verifyReference = true
            case "--no-telemetry":
                recordTelemetry = false
            case "--no-archive":
                archiveRun = false
            case "--json":
                json = true
            default:
                throw Failure(message: "Unknown option \(rest[idx]).\n\(evalUsage)", code: 2)
            }
            idx += 1
        }

        let hasLocalOverride = endpoint != nil || apiKey != nil || temperature != nil || maxTokens != nil
            || promptProfile != nil || systemPrompt != nil || toolMode != nil
        var localConfig: LocalModelEvalConfig?
        if backend == .localModel || hasLocalOverride {
            var cfg = LocalModelEvalConfig.current()
            if let endpoint { cfg.baseURL = endpoint }
            if let apiKey { cfg.apiKey = apiKey }
            if let model, !model.isEmpty { cfg.model = model }
            if let temperature { cfg.temperature = temperature }
            if let maxTokens { cfg.maxTokens = maxTokens }
            if let promptProfile { cfg.promptProfile = promptProfile }
            if let systemPrompt { cfg.systemPromptOverride = systemPrompt }
            if let toolMode { cfg.toolMode = toolMode }
            localConfig = cfg
        }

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
            recordTelemetry: recordTelemetry,
            trials: trials,
            localConfig: localConfig,
            archiveRun: archiveRun
        )
        return ParsedEvalRunArguments(suite: suite, json: json, options: options)
    }

    static func evalList(_ arguments: [String], archive: EvalRunArchive = .shared) throws -> Int32 {
        var suiteFilter: String?
        var limit = 20
        var json = false
        var idx = 0
        while idx < arguments.count {
            switch arguments[idx] {
            case "--suite":
                idx += 1
                guard idx < arguments.count else { throw Failure(message: "--suite requires a suite name.", code: 2) }
                suiteFilter = arguments[idx].lowercased()
            case "--limit":
                idx += 1
                guard idx < arguments.count, let parsed = Int(arguments[idx]), parsed >= 1, parsed <= 500 else {
                    throw Failure(message: "--limit must be an integer between 1 and 500.", code: 2)
                }
                limit = parsed
            case "--json":
                json = true
            case "help", "--help", "-h":
                print(evalUsage)
                return 0
            default:
                throw Failure(message: "Unknown option \(arguments[idx]).\n\(evalUsage)", code: 2)
            }
            idx += 1
        }
        let runs = archive.list(suite: suiteFilter, limit: limit)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(runs), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print(formatEvalList(runs, archiveURL: archive.directoryURL))
        }
        return 0
    }

    static func formatEvalList(_ runs: [ArchivedEvalRunMeta], archiveURL: URL) -> String {
        guard !runs.isEmpty else {
            return "No archived eval runs in \(archiveURL.path). Run `cantrip eval run --suite tasks` or `--suite coding` first."
        }
        var lines: [String] = ["Archived Cantrip eval runs (\(runs.count)) — \(archiveURL.path):"]
        for run in runs {
            let mark = run.passed ? "PASS" : "FAIL"
            let modelStr = [run.backend, run.model].compactMap { $0 }.joined(separator: "/")
            let p1 = run.passAt1.map { String(format: "pass@1=%.0f%%", $0 * 100) } ?? ""
            let pk = (run.trials > 1 ? run.passPowK : nil).map { String(format: " pass^%d=%.0f%%", run.trials, $0 * 100) } ?? ""
            let temp = run.temperature.map { String(format: " t=%.2g", $0) } ?? ""
            let profile = run.promptProfile.flatMap { $0 == "default" ? nil : " profile=\($0)" } ?? ""
            lines.append("  [\(mark)] \(run.id) · \(run.suite) · \(run.passedCount)/\(run.totalCount) \(p1)\(pk) · \(modelStr.isEmpty ? "dry-run" : modelStr)\(temp)\(profile) · \(fmtMS(run.durationMS))")
        }
        return lines.joined(separator: "\n")
    }

    static func evalCompare(_ arguments: [String], archive: EvalRunArchive = .shared) throws -> Int32 {
        var refs: [String] = []
        var json = false
        for arg in arguments {
            if arg == "--json" {
                json = true
            } else if arg == "help" || arg == "--help" || arg == "-h" {
                print(evalUsage)
                return 0
            } else if arg.hasPrefix("-") {
                throw Failure(message: "Unknown option \(arg).\n\(evalUsage)", code: 2)
            } else {
                refs.append(arg)
            }
        }
        guard refs.count >= 2 else {
            throw Failure(message: "Usage: cantrip eval compare <runA> <runB> [<runC>...] [--json]", code: 2)
        }
        let loaded = try refs.map { try archive.load(reference: $0) }
        let report = try EvalRunComparison.compare(runs: loaded)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print(EvalRunComparison.formatText(report))
        }
        return 0
    }

    static func formatEvalReport(_ report: HarnessEvalReport) -> String {
        var lines: [String] = []
        if let coding = report.codingSummary {
            let suiteTitle = report.suite == HarnessEvalSuite.tasks.rawValue ? "task evals" : "coding replay evals"
            let mode = coding.dryRun ? "dry-run" : (coding.backend ?? "default")
            let modelTag = coding.model.map { "/\($0)" } ?? ""
            let tierTag = coding.tier.map { " [\($0)]" } ?? ""
            let trials = coding.trials ?? 1
            let trialsTag = trials > 1 ? " · k=\(trials)" : ""
            lines.append("Cantrip \(suiteTitle) (\(mode)\(modelTag)\(tierTag)\(trialsTag)) — \(report.passed ? "PASS" : "FAIL") · \(report.passedCount)/\(report.cases.count) (\(String(format: "%.1f%%", coding.passRate * 100))) in \(fmtMS(report.durationMS))")
            if let runID = report.runID ?? coding.runID {
                lines.append("  Run ID: \(runID)")
            }
            var scoreParts: [String] = []
            if let p1 = coding.passAt1 {
                scoreParts.append(String(format: "pass@1=%.1f%%", p1 * 100))
            }
            if let pk = coding.passPowK, trials > 1 {
                scoreParts.append(String(format: "pass^%d=%.1f%%", trials, pk * 100))
            }
            if let avgTurns = coding.avgTurnsToDone {
                scoreParts.append(String(format: "avg turns/solved=%.1f", avgTurns))
            }
            if let avgTools = coding.avgToolCallsPerCase {
                scoreParts.append(String(format: "tools/case=%.1f", avgTools))
            }
            if let errRate = coding.toolErrorRate, errRate > 0 {
                scoreParts.append(String(format: "toolErr=%.1f%%", errRate * 100))
            }
            if let malRate = coding.malformedToolCallRate, malRate > 0 {
                scoreParts.append(String(format: "malformed=%.1f%%", malRate * 100))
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
            if let diffs = coding.perDifficultyPassRate, !diffs.isEmpty {
                let ordered = EvalDifficulty.allCases.compactMap { d -> String? in
                    guard let rate = diffs[d.rawValue] else { return nil }
                    return String(format: "%@=%.0f%%", d.rawValue, rate * 100)
                }
                if !ordered.isEmpty {
                    lines.append("  By difficulty: \(ordered.joined(separator: " · "))")
                }
            }
            if let sampling = coding.sampling {
                let cfgParts = [
                    sampling.endpoint.map { "endpoint=\($0)" },
                    sampling.temperature.map { String(format: "temp=%.2g", $0) },
                    sampling.maxTokens.map { "maxTokens=\($0)" },
                    sampling.promptProfile.map { "profile=\($0)" },
                    sampling.toolMode.map { "tools=\($0.rawValue)" }
                ].compactMap { $0 }
                if !cfgParts.isEmpty {
                    lines.append("  Config: \(cfgParts.joined(separator: " · "))")
                }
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
