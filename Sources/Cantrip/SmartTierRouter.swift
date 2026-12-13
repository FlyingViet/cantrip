import Foundation

// MARK: - Opt-In Telemetry-Aware Smart Tier Routing

/// Coarse, privacy-safe classification of a coding/assistant turn used by opt-in smart tier
/// routing (`AppSettings.smartTierRoutingEnabled`). Never stores or emits free-form prompt text.
enum SmartTierTurnKind: String, Codable, CaseIterable, Sendable {
    /// Automated pre-merge / verification gate fix turn (attempt 1 routes to `fast`; retries >= 2 escalate).
    case gateAutoFix = "gate_auto_fix"
    /// Follow-up lint, formatting, compiler-warning, or narrow test-fix retry turn.
    case lintTestRetry = "lint_test_retry"
    /// Short read-only status, progress, diff, or recap request.
    case statusSummary = "status_summary"
    /// First-pass architecture, debugging, design, security, or multi-file implementation turn.
    case complexImplementation = "complex_implementation"
    /// Ordinary turn — keeps the tab's configured tier untouched.
    case standardTurn = "standard_turn"

    var isMechanical: Bool {
        switch self {
        case .gateAutoFix, .lintTestRetry, .statusSummary:
            return true
        case .complexImplementation, .standardTurn:
            return false
        }
    }

    var shortLabel: String {
        switch self {
        case .gateAutoFix: return "gate auto-fix"
        case .lintTestRetry: return "lint/test retry"
        case .statusSummary: return "quick status summary"
        case .complexImplementation: return "complex implementation"
        case .standardTurn: return "standard turn"
        }
    }
}

struct SmartTierTurnContext: Equatable, Sendable {
    let prompt: String
    let isFirstTurnInConversation: Bool
    var isGateAutoFix: Bool = false
    var gateAutoFixAttempt: Int = 0
    var hasAttachments: Bool = false
    var isPrivateOrLocal: Bool = false
    /// True when the user explicitly pinned a specific concrete model name (not a tier) on this tab.
    var hasExplicitConcreteTabModel: Bool = false
}

struct SmartTierRoutingDecision: Equatable, Sendable {
    let requestedTier: ModelTier?
    let effectiveTier: ModelTier?
    let turnKind: SmartTierTurnKind
    let smartRouted: Bool
    let resolution: ModelTierResolution?
    /// Transparent human-readable note when smart routing adjusted or guarded the tier/model.
    let reason: String?
    let telemetryPassRate: Double?
    let telemetryCostPerSolvedTurnUSD: Double?
}

/// Deterministic, zero-LLM classifier distinguishing mechanical turns (gate auto-fix, follow-up
/// lint/test-fix retries, quick status summaries) from first-pass architecture, debugging, and
/// complex implementation turns.
enum SmartTierClassifier {
    private static let gateAutoFixPrefix = "(Cantrip pre-merge gate \""
    private static let gateAttemptRegex = try! NSRegularExpression(
        pattern: #"automatic fix attempt (\d+) of (\d+)"#,
        options: [.caseInsensitive]
    )

    private static let complexKeywords: [String] = [
        "architect", "architecture", "system design", "redesign", "refactor",
        "debug", "root cause", "race condition", "deadlock", "memory leak",
        "stack overflow", "crash", "security", "vulnerability", "audit",
        "migrate", "migration", "implement", "from scratch", "multi-file",
        "end-to-end", "schema", "protocol", "concurrency", "performance",
        "benchmark", "profile", "optimize", "investigate", "deep dive",
        "design ", "plan ",
    ]

    private static let statusSummaryPatterns: [String] = [
        "status", "summary", "summarize", "recap", "tldr", "tl;dr",
        "progress", "what changed", "what's left", "whats left",
        "git status", "git diff", "brief update", "quick update",
        "give me an update", "where are we", "how's it going", "hows it going",
        "list the files", "what failed", "check status",
    ]

    private static let writeOrEditVerbRegex = try! NSRegularExpression(
        pattern: #"\b(fix|edit|change|write|add|create|delete|remove|build|deploy|commit|push|refactor|implement|debug|patch|modify|rewrite)\b"#,
        options: [.caseInsensitive]
    )

    private static let imperativeUpdateRegex = try! NSRegularExpression(
        pattern: #"\bupdate\s+(the|this|that|my|our|all|every)\b"#,
        options: [.caseInsensitive]
    )

    private static func containsWriteOrEditVerb(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return writeOrEditVerbRegex.firstMatch(in: text, range: range) != nil
            || imperativeUpdateRegex.firstMatch(in: text, range: range) != nil
    }

    private static let lintTestRetryPatterns: [String] = [
        "fix lint", "fix the lint", "linter", "lint error", "lint warning",
        "formatting", "swiftformat", "eslint", "prettier", "typecheck",
        "type error", "compiler error", "build error", "missing import",
        "unused variable", "fix warning", "fix warnings",
        "fix the test", "fix failing test", "fix that test", "fix unit test",
        "rerun test", "re-run test", "retry test", "re-run the test",
        "fix typo", "fix the typo", "make check", "check failed", "swiftlint",
    ]

    static func classify(_ ctx: SmartTierTurnContext) -> SmartTierTurnKind {
        let trimmed = ctx.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .standardTurn }

        // 1. Pre-merge gate auto-fix turns: attempt 1 routes to fast; attempt >= 2 escalates back.
        let isGatePrompt = ctx.isGateAutoFix || trimmed.hasPrefix(gateAutoFixPrefix)
        if isGatePrompt {
            let parsedAttempt = parseGateAutoFixAttempt(in: trimmed) ?? max(1, ctx.gateAutoFixAttempt)
            return parsedAttempt <= 1 ? .gateAutoFix : .complexImplementation
        }

        // 2. Images/screenshots or complex engineering prompts ALWAYS stay on standard/deep.
        if ctx.hasAttachments { return .complexImplementation }

        let lower = trimmed.lowercased()
        let nonEmptyLines = trimmed.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if trimmed.count > 600 || nonEmptyLines.count > 8 || (trimmed.contains("```") && trimmed.count > 220) {
            return .complexImplementation
        }
        if complexKeywords.contains(where: { lower.contains($0) }) {
            return .complexImplementation
        }

        // 3. Quick read-only status / progress / diff summaries.
        if trimmed.count <= 220, nonEmptyLines.count <= 3, !trimmed.contains("```"),
           !containsWriteOrEditVerb(lower),
           statusSummaryPatterns.contains(where: { lower.contains($0) }) {
            return .statusSummary
        }

        // 4. Mechanical lint/format/test-fix retries (strictly on follow-up turns, never first-pass).
        if !ctx.isFirstTurnInConversation,
           trimmed.count <= 450,
           lintTestRetryPatterns.contains(where: { lower.contains($0) }) {
            return .lintTestRetry
        }

        return ctx.isFirstTurnInConversation ? .complexImplementation : .standardTurn
    }

    static func parseGateAutoFixAttempt(in prompt: String) -> Int? {
        let range = NSRange(prompt.startIndex..., in: prompt)
        guard let match = gateAttemptRegex.firstMatch(in: prompt, range: range),
              let numRange = Range(match.range(at: 1), in: prompt) else { return nil }
        return Int(prompt[numRange])
    }
}

/// Telemetry thresholds for opt-in smart tier routing.
enum SmartTierRouter {
    /// Minimum observed turns before telemetry pass-rate or cost comparisons influence routing.
    static let minimumSampleTurns = 5
    /// Minimum observed pass rate for `.fast` tier before smart routing downgrades mechanical turns.
    static let fastTierMinPassRate = 0.70
    /// Pass rate below which an unedited tier's primary model yields to a healthier sibling in the same tier.
    static let siblingWeakPassRate = 0.65
    /// Minimum pass rate required for a sibling model to replace a weak primary choice.
    static let siblingHealthyPassRate = 0.80
    /// Minimum pass rate required for both models when preferring a lower cost-per-solved-turn sibling.
    static let costComparisonMinPassRate = 0.85
    /// Minimum relative cost-per-solved-turn reduction (25%) required to prefer a cheaper sibling.
    static let costSavingsThreshold = 0.25
    /// Maximum allowed pass-rate drop (5 percentage points) when picking a cheaper sibling.
    static let maxCostPassRateDrop = 0.05
    /// Default lookback window in days for telemetry-driven routing decisions.
    static let telemetryWindowDays = 14
}

extension AppSettings {
    /// Resolves the effective tier and model for a turn when opt-in smart tier routing is enabled,
    /// combining deterministic mechanical-turn classification with real `HarnessTelemetry` pass-rate
    /// and cost-per-solved-turn efficiency.
    ///
    /// - Preserves exact existing behavior when `smartTierRoutingEnabled == false`.
    /// - Never overrides private/local tabs or explicit per-tab concrete model pins.
    /// - Never downgrades first-pass architecture, debugging, or complex implementation turns.
    func resolveSmartTier(
        requestedTier: ModelTier?,
        on kind: BackendKind,
        context: SmartTierTurnContext,
        effort requestedEffort: String = "",
        telemetry: HarnessTelemetrySummary? = nil,
        telemetryStore: HarnessTelemetryStore = .shared,
        tracker: BackendLimitTracker = .shared,
        now: Date = Date()
    ) -> SmartTierRoutingDecision {
        let turnKind = SmartTierClassifier.classify(context)
        let baseResolution = requestedTier.map {
            resolveTier($0, on: kind, effort: requestedEffort, tracker: tracker, now: now)
        }

        guard smartTierRoutingEnabled,
              !context.isPrivateOrLocal,
              !context.hasExplicitConcreteTabModel,
              Self.tierBackends.contains(kind) else {
            return SmartTierRoutingDecision(
                requestedTier: requestedTier,
                effectiveTier: requestedTier,
                turnKind: turnKind,
                smartRouted: false,
                resolution: baseResolution,
                reason: nil,
                telemetryPassRate: nil,
                telemetryCostPerSolvedTurnUSD: nil
            )
        }

        let summary = telemetry ?? telemetryStore.summary(
            days: SmartTierRouter.telemetryWindowDays,
            groupBy: .tier,
            now: now
        )
        let safeBackend = telemetryStore.sanitizeBackend(kind.rawValue)

        func modelStats(_ model: String) -> HarnessModelBreakdown? {
            let safeModel = telemetryStore.sanitizeModel(model)
            return summary.byModel.first { $0.backend == safeBackend && $0.model == safeModel }
        }

        func tierStats(_ tier: ModelTier) -> HarnessTierBreakdown? {
            summary.byTier.first { $0.tier == tier.rawValue }
        }

        func telemetryInformedResolution(
            for tier: ModelTier,
            effort: String
        ) -> (resolution: ModelTierResolution, siblingReason: String?, stats: HarnessModelBreakdown?) {
            let normal = resolveTier(tier, on: kind, effort: effort, tracker: tracker, now: now)
            let primaryStats = normal.model.isEmpty ? nil : modelStats(normal.model)
            // Respect user-edited tier cell order; only optimize unedited default cells automatically.
            guard modelTiers.isDefault(tier, on: kind), !normal.model.isEmpty else {
                return (normal, nil, primaryStats)
            }
            let catalog = tabModelCatalog(for: kind)
            let ids = Set(catalog.models.map(\.id))
            let backendBlocked = tracker.routingBlock(kind, now: now) != nil
            let eligible = tierChoices(tier, on: kind).filter { choice in
                (ids.isEmpty || ids.contains(choice.model))
                    && (backendBlocked || tracker.routingBlock(kind, model: choice.model, now: now) == nil)
            }
            guard eligible.count >= 2 else { return (normal, nil, primaryStats) }

            let siblings = eligible.filter { $0.model != normal.model }
            func buildResolution(_ choice: ModelTierChoice, note: String) -> ModelTierResolution {
                let efforts = catalog.info(choice.model)?.reasoningEfforts
                func takes(_ e: String) -> Bool { !e.isEmpty && (efforts == nil || efforts?.contains(e) == true) }
                let wanted = effort.trimmingCharacters(in: .whitespaces).lowercased()
                let pickedEffort = takes(wanted) ? wanted : takes(choice.effort) ? choice.effort : ""
                return ModelTierResolution(
                    tier: tier,
                    backend: kind,
                    model: choice.model,
                    effort: pickedEffort,
                    note: note,
                    skipped: normal.skipped
                )
            }

            // 1. Pass-rate reliability switch: if primary model has >= N turns with poor pass rate,
            //    pick the healthiest sibling in the same tier.
            if let ps = primaryStats,
               ps.turns >= SmartTierRouter.minimumSampleTurns,
               let primaryPass = ps.passRate,
               primaryPass < SmartTierRouter.siblingWeakPassRate {
                let healthier = siblings.first { choice in
                    guard let st = modelStats(choice.model) else { return true } // untested sibling preferred over proven failing one
                    if st.turns < SmartTierRouter.minimumSampleTurns { return true }
                    return (st.passRate ?? 0) >= SmartTierRouter.siblingHealthyPassRate
                }
                if let pick = healthier {
                    let st = modelStats(pick.model)
                    let reason = String(
                        format: "%@ pass rate %.0f%% (%d turns) → switched within %@ to %@",
                        fallbackModelLabel(kind, normal.model),
                        primaryPass * 100,
                        ps.turns,
                        tier.label,
                        fallbackModelLabel(kind, pick.model)
                    )
                    return (buildResolution(pick, note: reason), reason, st)
                }
            }

            // 2. Cost-per-solved-turn efficiency switch: when both primary and sibling have high
            //    observed pass rates and real cost data, prefer a sibling >= 25% cheaper per solved turn.
            if let ps = primaryStats,
               ps.turns >= SmartTierRouter.minimumSampleTurns,
               let primaryPass = ps.passRate,
               primaryPass >= SmartTierRouter.costComparisonMinPassRate,
               let primaryCost = ps.costPerSolvedTurnUSD,
               primaryCost > 0 {
                let cheaper = siblings.compactMap { choice -> (ModelTierChoice, HarnessModelBreakdown, Double)? in
                    guard let st = modelStats(choice.model),
                          st.turns >= SmartTierRouter.minimumSampleTurns,
                          let sp = st.passRate,
                          sp >= SmartTierRouter.costComparisonMinPassRate,
                          sp >= primaryPass - SmartTierRouter.maxCostPassRateDrop,
                          let sc = st.costPerSolvedTurnUSD,
                          sc <= primaryCost * (1.0 - SmartTierRouter.costSavingsThreshold) else {
                        return nil
                    }
                    return (choice, st, sc)
                }.min { $0.2 < $1.2 }

                if let (pick, st, sc) = cheaper {
                    let reason = String(
                        format: "Smart routing: %@ $%.3f/solved vs $%.3f (%@ %.0f%% pass)",
                        fallbackModelLabel(kind, pick.model),
                        sc,
                        primaryCost,
                        tier.label,
                        (st.passRate ?? 0) * 100
                    )
                    return (buildResolution(pick, note: reason), reason, st)
                }
            }

            return (normal, nil, primaryStats)
        }

        // Mechanical turn -> candidate downgrade to `.fast` tier (guarded by real telemetry pass rate).
        if turnKind.isMechanical, requestedTier != .fast {
            let fastPick = telemetryInformedResolution(for: .fast, effort: "")
            let fastTierStat = tierStats(.fast)
            let candidatePassRate = fastPick.stats?.passRate ?? fastTierStat?.passRate
            let candidateTurns = fastPick.stats?.turns ?? fastTierStat?.turns ?? 0

            if let ft = fastTierStat,
               ft.turns >= SmartTierRouter.minimumSampleTurns,
               let ftPass = ft.passRate,
               ftPass < SmartTierRouter.fastTierMinPassRate,
               !(candidateTurns >= SmartTierRouter.minimumSampleTurns
                 && (candidatePassRate ?? 0) >= SmartTierRouter.siblingHealthyPassRate) {
                let keptLabel = requestedTier?.label ?? "default model"
                let guardReason = String(
                    format: "Smart routing kept %@ (Fast tier pass rate %.0f%% over %d turns < %.0f%% floor)",
                    keptLabel,
                    ftPass * 100,
                    ft.turns,
                    SmartTierRouter.fastTierMinPassRate * 100
                )
                return SmartTierRoutingDecision(
                    requestedTier: requestedTier,
                    effectiveTier: requestedTier,
                    turnKind: turnKind,
                    smartRouted: false,
                    resolution: baseResolution,
                    reason: guardReason,
                    telemetryPassRate: ftPass,
                    telemetryCostPerSolvedTurnUSD: ft.costPerSolvedTurnUSD
                )
            }

            if !fastPick.resolution.model.isEmpty {
                var detailParts: [String] = []
                if let pr = candidatePassRate, candidateTurns > 0 {
                    detailParts.append(String(format: "%.0f%% pass", pr * 100))
                }
                if let c = fastPick.stats?.costPerSolvedTurnUSD ?? fastTierStat?.costPerSolvedTurnUSD {
                    detailParts.append(c < 0.1 ? String(format: "$%.3f/solved", c) : String(format: "$%.2f/solved", c))
                }
                let statSuffix = detailParts.isEmpty ? "" : " (\(detailParts.joined(separator: ", ")))"
                let reason = "Smart routing: \(turnKind.shortLabel) → \(tierLabel(fastPick.resolution))\(statSuffix)"
                return SmartTierRoutingDecision(
                    requestedTier: requestedTier,
                    effectiveTier: .fast,
                    turnKind: turnKind,
                    smartRouted: true,
                    resolution: fastPick.resolution,
                    reason: reason,
                    telemetryPassRate: candidatePassRate,
                    telemetryCostPerSolvedTurnUSD: fastPick.stats?.costPerSolvedTurnUSD ?? fastTierStat?.costPerSolvedTurnUSD
                )
            }
        }

        // Complex / standard / already-fast turn: preserve requested tier (apply within-tier telemetry optimization if set).
        if let tier = requestedTier {
            let pick = telemetryInformedResolution(for: tier, effort: requestedEffort)
            return SmartTierRoutingDecision(
                requestedTier: tier,
                effectiveTier: tier,
                turnKind: turnKind,
                smartRouted: pick.siblingReason != nil,
                resolution: pick.resolution,
                reason: pick.siblingReason,
                telemetryPassRate: pick.stats?.passRate ?? tierStats(tier)?.passRate,
                telemetryCostPerSolvedTurnUSD: pick.stats?.costPerSolvedTurnUSD ?? tierStats(tier)?.costPerSolvedTurnUSD
            )
        }

        return SmartTierRoutingDecision(
            requestedTier: nil,
            effectiveTier: nil,
            turnKind: turnKind,
            smartRouted: false,
            resolution: nil,
            reason: nil,
            telemetryPassRate: nil,
            telemetryCostPerSolvedTurnUSD: nil
        )
    }
}
