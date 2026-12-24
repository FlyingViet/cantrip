import Foundation

// MARK: - Opt-In Telemetry-Aware Smart Tier Routing

/// Coarse, privacy-safe classification of a coding/assistant turn used by opt-in smart tier
/// routing (`AppSettings.smartTierRoutingEnabled`). Never stores or emits free-form prompt text.
enum SmartTierTurnKind: String, Codable, CaseIterable, Sendable {
    /// Automated pre-merge / verification gate fix turn.
    case gateAutoFix = "gate_auto_fix"
    /// Follow-up lint, formatting, compiler-warning, or narrow test-fix retry turn.
    case lintTestRetry = "lint_test_retry"
    case simpleLookup = "simple_lookup"
    /// Status, progress, diff, or recap requiring current evidence.
    case statusSummary = "status_summary"
    case evidenceReview = "evidence_review"
    /// First-pass architecture, debugging, design, security, or multi-file implementation turn.
    case complexImplementation = "complex_implementation"
    /// Ordinary turn without evidence or lookup cues.
    case standardTurn = "standard_turn"

    var shortLabel: String {
        switch self {
        case .gateAutoFix: return "gate auto-fix"
        case .lintTestRetry: return "lint/test retry"
        case .simpleLookup: return "simple lookup"
        case .statusSummary: return "status review"
        case .evidenceReview: return "context and evidence review"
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
    /// True when the owner pinned a specific concrete model name (not a tier) on this tab by hand.
    /// An inherited pin (a child tab's copy of its parent's) is not one.
    var hasExplicitConcreteTabModel: Bool = false
    /// The concrete model this tab runs when nobody pinned it here: an inherited pin, or the Mac's
    /// default model for the backend. Smart routing infers its tier and may choose another model,
    /// including the next one on the same backend when this one is at its usage limit.
    var unpinnedModel: String? = nil
    var unpinnedEffort: String = ""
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

/// Fast requires a whole, self-contained request. A short prompt or a status keyword
/// alone says nothing about how many sources must be reconciled.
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

    private static let lookups: Set<String> = [
        "what time is it", "what's the time", "current time", "what day is it",
        "what's today's date", "what is today's date", "today's date",
        "weather today", "what's the weather today", "what's the weather",
        "list open tabs", "show open tabs", "list my tabs", "list scheduled tasks",
    ]

    private static let evidencePattern = try! NSRegularExpression(
        pattern: #"\b(why|how|what|when|which|where|investigat\w*|diagnos\w*|debug|trace|root cause|analy[sz]\w*|compar\w*|versus|vs|diff|reconcil\w*|cross.check|conflict\w*|baseline|history|historical|previous\w*|earlier|last time|yesterday|recall|remember|latest|verify|benchmark\w*|fps|deadline)\b"#
    )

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

        let isGatePrompt = ctx.isGateAutoFix || trimmed.hasPrefix(gateAutoFixPrefix)
        if isGatePrompt {
            let parsedAttempt = parseGateAutoFixAttempt(in: trimmed) ?? max(1, ctx.gateAutoFixAttempt)
            return parsedAttempt <= 1 ? .gateAutoFix : .complexImplementation
        }

        if ctx.hasAttachments { return .complexImplementation }

        let lower = trimmed.lowercased()
        let words = Bytes(lower)
        if !isLonger(lower, than: 64), lookups.contains(lower.trimmingCharacters(in: CharacterSet(charactersIn: "?.!"))) {
            return .simpleLookup
        }
        if statusSummaryPatterns.contains(where: words.contain) {
            return .statusSummary
        }
        if words.contain("?") || evidencePattern.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return .evidenceReview
        }
        if isLonger(trimmed, than: 600) { return .complexImplementation }
        let nonEmptyLines = trimmed.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if nonEmptyLines.count > 8 || (trimmed.contains("```") && trimmed.count > 220) {
            return .complexImplementation
        }
        if complexKeywords.contains(where: words.contain) {
            return .complexImplementation
        }

        if trimmed.count <= 450,
           lintTestRetryPatterns.contains(where: words.contain) {
            return ctx.isFirstTurnInConversation ? .complexImplementation : .lintTestRetry
        }

        return ctx.isFirstTurnInConversation ? .complexImplementation : .evidenceReview
    }

    /// Plain substring search. It runs on the main thread for every message sent, once per keyword:
    /// `String.contains` compares characters, about half a second for a 1,000,000-character prompt.
    private struct Bytes {
        private let text: ContiguousArray<UInt8>

        init(_ string: String) { text = ContiguousArray(string.utf8) }

        func contain(_ word: String) -> Bool {
            var word = word
            return text.withUnsafeBytes { text in
                word.withUTF8 { word in
                    guard let start = text.baseAddress, let sought = word.baseAddress else { return word.isEmpty }
                    return memmem(start, text.count, sought, word.count) != nil
                }
            }
        }
    }

    /// `text.count > limit` without counting the rest of a long text.
    private static func isLonger(_ text: String, than limit: Int) -> Bool {
        text.index(text.startIndex, offsetBy: limit + 1, limitedBy: text.endIndex) != nil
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
    /// Minimum observed execution success rate before smart routing downgrades a lookup.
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
    /// combining deterministic classification with local execution telemetry.
    ///
    /// - Preserves exact existing behavior when `smartTierRoutingEnabled == false`.
    /// - Never overrides private/local tabs or a concrete model the owner pinned on the tab by hand;
    ///   an inherited pin or the Mac's default concrete model is routed from its inferred tier.
    /// - Never downgrades first-pass architecture, debugging, or complex implementation turns.
    func resolveSmartTier(
        requestedTier explicitTier: ModelTier?,
        on kind: BackendKind,
        context: SmartTierTurnContext,
        effort requestedEffort: String = "",
        telemetry: HarnessTelemetrySummary? = nil,
        telemetryStore: HarnessTelemetryStore = .shared,
        tracker: BackendLimitTracker = .shared,
        now: Date = Date()
    ) -> SmartTierRoutingDecision {
        let turnKind = SmartTierClassifier.classify(context)

        guard smartTierRoutingEnabled,
              !context.isPrivateOrLocal,
              !context.hasExplicitConcreteTabModel,
              Self.tierBackends.contains(kind) else {
            return SmartTierRoutingDecision(
                requestedTier: explicitTier,
                effectiveTier: explicitTier,
                turnKind: turnKind,
                smartRouted: false,
                resolution: explicitTier.map {
                    resolveTier($0, on: kind, effort: requestedEffort, tracker: tracker, now: now)
                },
                reason: nil,
                telemetryPassRate: nil,
                telemetryCostPerSolvedTurnUSD: nil
            )
        }

        // No tier asked for, and no owner pin: the router chooses from the tier the unpinned model
        // (an inherited pin, or the Mac's default) belongs to. A model at its own usage limit yields to
        // the next one on the same backend before the backup chain moves to another backend.
        let unpinned = explicitTier == nil ? context.unpinnedModel.flatMap { $0.isEmpty ? nil : $0 } : nil
        let unpinnedLimited = unpinned.map {
            tracker.routingBlock(kind, now: now) == nil && tracker.routingBlock(kind, model: $0, now: now) != nil
        } ?? false
        let requestedTier = explicitTier
            ?? unpinned.flatMap { inferredTier(forModel: $0, on: kind) ?? (unpinnedLimited ? .deep : nil) }
        let effort = explicitTier == nil && unpinned != nil ? context.unpinnedEffort : requestedEffort
        let decision = routeSmartTier(requestedTier: requestedTier, on: kind, turnKind: turnKind, effort: effort,
                                      telemetry: telemetry, telemetryStore: telemetryStore, tracker: tracker, now: now)
        guard let unpinned else { return decision }
        return routedForUnpinned(decision, model: unpinned, effort: context.unpinnedEffort, on: kind,
                                 limited: unpinnedLimited, tracker: tracker, now: now)
    }

    /// The tier a concrete model name belongs to on `kind`: the first tier listing it (deep first,
    /// so a shared model never reads as cheaper), else its family name; nil when unknown.
    func inferredTier(forModel model: String, on kind: BackendKind) -> ModelTier? {
        let id = model.lowercased()
        func base(_ s: String) -> String {
            s.lowercased().replacingOccurrences(of: "[1m]", with: "").trimmingCharacters(in: .whitespaces)
        }
        for tier in [ModelTier.deep, .standard, .fast] where tierChoices(tier, on: kind).contains(where: {
            $0.model.lowercased() == id || base($0.model) == base(id)
        }) {
            return tier
        }
        if ["opus", "fable", "mythos"].contains(where: id.contains) { return .deep }
        if id.contains("sonnet") { return .standard }
        if id.contains("haiku") { return .fast }
        return nil
    }

    /// Marks a decision for an unpinned concrete model as routed when the router's pick differs from
    /// the model the tab would otherwise run (its tier's choice, or a sibling past a usage limit).
    /// The same model keeps its own effort, so routing never bumps the cost of an unchanged pick.
    private func routedForUnpinned(_ decision: SmartTierRoutingDecision, model: String, effort: String,
                                   on kind: BackendKind, limited: Bool, tracker: BackendLimitTracker,
                                   now: Date) -> SmartTierRoutingDecision {
        guard let resolution = decision.resolution, !resolution.model.isEmpty,
              resolution.model.lowercased() != model.lowercased(),
              !limited || tracker.routingBlock(kind, model: resolution.model, now: now) == nil else {
            // Unchanged pick: the tab's own model and effort run as before.
            if decision.smartRouted, let resolution = decision.resolution,
               resolution.model.lowercased() == model.lowercased() {
                return decision
            }
            return SmartTierRoutingDecision(
                requestedTier: decision.requestedTier, effectiveTier: decision.effectiveTier,
                turnKind: decision.turnKind, smartRouted: false, resolution: nil, reason: decision.reason,
                telemetryPassRate: decision.telemetryPassRate,
                telemetryCostPerSolvedTurnUSD: decision.telemetryCostPerSolvedTurnUSD
            )
        }
        if decision.smartRouted, decision.reason != nil, !limited { return decision }
        let why = limited
            ? "\(fallbackModelLabel(kind, model)) is at its usage limit → \(tierLabel(resolution))"
            : "\(decision.turnKind.shortLabel) → \(tierLabel(resolution))"
        return SmartTierRoutingDecision(
            requestedTier: decision.requestedTier, effectiveTier: decision.effectiveTier,
            turnKind: decision.turnKind, smartRouted: true, resolution: resolution,
            reason: "Smart routing: \(why)",
            telemetryPassRate: decision.telemetryPassRate,
            telemetryCostPerSolvedTurnUSD: decision.telemetryCostPerSolvedTurnUSD
        )
    }

    private func routeSmartTier(
        requestedTier: ModelTier?,
        on kind: BackendKind,
        turnKind: SmartTierTurnKind,
        effort requestedEffort: String,
        telemetry: HarnessTelemetrySummary?,
        telemetryStore: HarnessTelemetryStore,
        tracker: BackendLimitTracker,
        now: Date
    ) -> SmartTierRoutingDecision {
        let baseResolution = requestedTier.map {
            resolveTier($0, on: kind, effort: requestedEffort, tracker: tracker, now: now)
        }

        // The catalog, not a tier's first three defaults, determines availability.
        // Execution/cost telemetry cannot establish factual correctness.
        if turnKind == .statusSummary || turnKind == .evidenceReview {
            if kind == .copilot, requestedTier.map({ modelTiers.isDefault($0, on: kind) }) ?? true,
               modelTiers.isDefault(.deep, on: kind),
               let model = copilotModelCatalog.first(where: { $0.id == "gpt-6.3-astra" }),
               tracker.routingBlock(kind, model: model.id, now: now) == nil {
                let effort = ModelTierMap.bestEffort(preferred: ["high", "medium"], supported: model.reasoningEfforts,
                                                     current: requestedEffort.lowercased())
                let pick = ModelTierResolution(tier: .deep, backend: kind, model: model.id, effort: effort, note: nil)
                return SmartTierRoutingDecision(
                    requestedTier: requestedTier, effectiveTier: .deep, turnKind: turnKind, smartRouted: true,
                    resolution: pick, reason: "Smart routing: \(turnKind.shortLabel) → \(tierLabel(pick))",
                    telemetryPassRate: nil, telemetryCostPerSolvedTurnUSD: nil
                )
            }
            return SmartTierRoutingDecision(
                requestedTier: requestedTier, effectiveTier: requestedTier, turnKind: turnKind, smartRouted: false,
                resolution: baseResolution, reason: nil, telemetryPassRate: nil, telemetryCostPerSolvedTurnUSD: nil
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

            let siblings = eligible.filter {
                $0.model != normal.model && (turnKind == .simpleLookup || !$0.model.lowercased().contains("haiku"))
            }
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
                        format: "%@ execution success %.0f%% (%d turns) → switched within %@ to %@",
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
                        format: "Smart routing: %@ $%.3f/success vs $%.3f (%@ %.0f%% execution success)",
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

        if turnKind == .simpleLookup, requestedTier != .fast {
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
                    format: "Smart routing kept %@ (Fast tier execution success %.0f%% over %d turns < %.0f%% floor)",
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
                    detailParts.append(String(format: "%.0f%% execution success", pr * 100))
                }
                if let c = fastPick.stats?.costPerSolvedTurnUSD ?? fastTierStat?.costPerSolvedTurnUSD {
                    detailParts.append(c < 0.1 ? String(format: "$%.3f/success", c) : String(format: "$%.2f/success", c))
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
