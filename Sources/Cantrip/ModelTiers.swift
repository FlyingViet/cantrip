import Foundation

/// A level of model a tab, Home task, child tab, backup or endpoint request can ask for instead of
/// a model name. Each backend maps every tier to an ordered list of its own models
/// (`ModelTierMap`), so a run keeps its level when it moves to another backend, and changing a
/// tier's model is one edit that applies everywhere. The names are reserved: no backend offers a
/// model called fast, standard or deep, so a tier and a model name never collide.
enum ModelTier: String, CaseIterable, Codable, Sendable {
    case fast, standard, deep

    /// The tier a model field names ("deep", "Deep"), nil for a model name.
    init?(model: String) {
        self.init(rawValue: model.trimmingCharacters(in: .whitespaces).lowercased())
    }

    var label: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

/// One model in a tier and the effort it runs at ("" = the model's default).
struct ModelTierChoice: Codable, Hashable, Sendable {
    var model: String
    var effort: String = ""
}

/// Each backend's models per tier, first choice first. Only edited cells are saved; a backend and
/// tier without one derives its defaults dynamically from the backend's live model catalog (falling
/// back to `defaults` only before a catalog has loaded), so renamed or retired provider slugs never
/// leave unedited tiers stale.
struct ModelTierMap: Codable, Equatable {
    /// BackendKind raw value → tier raw value → choices.
    var overrides: [String: [String: [ModelTierChoice]]] = [:]

    /// Backends with a model picker; Local Model runs its one model for every tier and Copilot
    /// Remote runs its server's model.
    static let backends: [BackendKind] = [.copilot, .claudeCode, .antigravity, .codex]
    static let maximumChoices = 5

    /// Pre-discovery fallbacks used only before a backend's live catalog has loaded. Once a catalog
    /// is available, unedited cells adapt dynamically via `defaultChoices(_:on:catalog:defaultModelID:)`.
    static let defaults: [BackendKind: [ModelTier: [ModelTierChoice]]] = [
        .copilot: [
            .fast: [.init(model: "claude-haiku-5.5", effort: "low"), .init(model: "gpt-5.6-sol-fast", effort: "low"),
                    .init(model: "mai-code-2-flash", effort: "low")],
            .standard: [.init(model: "gpt-5.6-sol", effort: "high"), .init(model: "claude-sonnet-5.5", effort: "high"),
                        .init(model: "gpt-6-sol", effort: "high")],
            .deep: [.init(model: "claude-opus-5.5", effort: "xhigh"), .init(model: "gpt-6.1-sol", effort: "xhigh"),
                    .init(model: "gpt-6-astra", effort: "xhigh")],
        ],
        .claudeCode: [
            .fast: [.init(model: "haiku", effort: "low")],
            .standard: [.init(model: "sonnet", effort: "high")],
            .deep: [.init(model: "opus", effort: "xhigh")],
        ],
        .antigravity: [
            .fast: [.init(model: "gemini-4-carbon-low"), .init(model: "gemini-4-carbon-medium")],
            .standard: [.init(model: "gemini-4-neon-medium"), .init(model: "claude-sonnet-5-5-medium")],
            .deep: [.init(model: "gemini-4-neon-xhigh"), .init(model: "claude-opus-5-5-high")],
        ],
        .codex: [
            .fast: [.init(model: "gpt-6-luna", effort: "low"), .init(model: "gpt-5.6-luna", effort: "low")],
            .standard: [.init(model: "gpt-6-luna", effort: "medium"), .init(model: "gpt-5.6-terra", effort: "medium")],
            .deep: [.init(model: "gpt-5.6-terra", effort: "xhigh"), .init(model: "gpt-6-luna", effort: "xhigh")],
        ],
    ]

    static func defaultChoices(_ tier: ModelTier, on kind: BackendKind) -> [ModelTierChoice] {
        defaults[kind]?[tier] ?? []
    }

    /// Dynamic defaults derived from `models` when a catalog is loaded; falls back to static
    /// `defaults` only when `models` is empty.
    static func defaultChoices(_ tier: ModelTier, on kind: BackendKind, catalog models: [CopilotModelInfo],
                               defaultModelID: String? = nil) -> [ModelTierChoice] {
        guard !models.isEmpty else { return defaultChoices(tier, on: kind) }
        let regular = models.filter { !isExcludedFromTierDefaults($0.id) }
        let pool = regular.isEmpty ? models : regular
        switch kind {
        case .antigravity:
            return deriveAntigravityDefaults(tier, pool: pool)
        case .copilot:
            return deriveCopilotDefaults(tier, pool: pool)
        case .codex:
            return deriveCodexDefaults(tier, pool: pool, defaultModelID: defaultModelID)
        case .claudeCode:
            return deriveClaudeDefaults(tier, pool: pool)
        case .acp:
            return pool.map { ModelTierChoice(model: $0.id, effort: "") }
        default:
            return []
        }
    }

    func overrideChoices(_ tier: ModelTier, on kind: BackendKind) -> [ModelTierChoice]? {
        overrides[kind.rawValue]?[tier.rawValue]
    }

    func choices(_ tier: ModelTier, on kind: BackendKind) -> [ModelTierChoice] {
        overrideChoices(tier, on: kind) ?? Self.defaultChoices(tier, on: kind)
    }

    func choices(_ tier: ModelTier, on kind: BackendKind, catalog models: [CopilotModelInfo],
                 defaultModelID: String? = nil) -> [ModelTierChoice] {
        overrideChoices(tier, on: kind)
            ?? Self.defaultChoices(tier, on: kind, catalog: models, defaultModelID: defaultModelID)
    }

    func isDefault(_ tier: ModelTier, on kind: BackendKind) -> Bool {
        overrides[kind.rawValue]?[tier.rawValue] == nil
    }

    /// Sets one cell; nil, or the active default list, goes back to the default.
    mutating func set(_ choices: [ModelTierChoice]?, for tier: ModelTier, on kind: BackendKind,
                      defaults activeDefaults: [ModelTierChoice]? = nil) {
        var row = overrides[kind.rawValue] ?? [:]
        let baseline = activeDefaults ?? Self.defaultChoices(tier, on: kind)
        row[tier.rawValue] = choices == baseline ? nil : choices
        overrides[kind.rawValue] = row.isEmpty ? nil : row
    }

    /// Known backends and tiers only, each cell with 1-5 distinct models that aren't tier names.
    static func cleaned(_ raw: [String: [String: [ModelTierChoice]]]) -> ModelTierMap {
        var map = ModelTierMap()
        for (backend, row) in raw {
            guard let kind = BackendKind(rawValue: backend), backends.contains(kind) else { continue }
            for (name, choices) in row {
                guard let tier = ModelTier(rawValue: name) else { continue }
                var seen = Set<String>()
                let list = choices.map {
                    ModelTierChoice(model: $0.model.trimmingCharacters(in: .whitespaces),
                                    effort: $0.effort.trimmingCharacters(in: .whitespaces).lowercased())
                }.filter { !$0.model.isEmpty && ModelTier(model: $0.model) == nil && seen.insert($0.model).inserted }
                guard !list.isEmpty else { continue }
                map.set(Array(list.prefix(maximumChoices)), for: tier, on: kind)
            }
        }
        return map
    }
}

/// The model a tier runs on one backend now: its first choice the backend offers and that isn't at
/// its own usage limit.
struct ModelTierResolution: Equatable {
    let tier: ModelTier
    let backend: BackendKind
    /// "" when none of the tier's models is offered: the backend's default model runs.
    let model: String
    let effort: String
    /// Why the run isn't on the tier's first choice ("Gemini 4 Argon (High) is at its usage limit
    /// until 9:40 PM, so Claude Opus 5.5 (High)"); nil when it is.
    let note: String?
    /// The skipped models alone ("Gemini 4 Argon (High) is at its usage limit until 9:40 PM").
    var skipped: String? = nil

    var selection: SessionModelSelection { SessionModelSelection(model: model, effort: effort, contextTier: "") }
}

extension AppSettings {
    /// Backends whose runs can ask for a tier.
    static var tierBackends: Set<BackendKind> { Set(ModelTierMap.backends) }

    func defaultTierChoices(_ tier: ModelTier, on kind: BackendKind) -> [ModelTierChoice] {
        let catalog = tabModelCatalog(for: kind)
        let backendDefault: String? = kind == .codex
            ? codexAvailableModels.first(where: \.isDefault)?.id
            : catalog.fileDefaultModel
        return ModelTierMap.defaultChoices(tier, on: kind, catalog: catalog.models, defaultModelID: backendDefault)
    }

    func tierChoices(_ tier: ModelTier, on kind: BackendKind) -> [ModelTierChoice] {
        modelTiers.overrideChoices(tier, on: kind) ?? defaultTierChoices(tier, on: kind)
    }

    /// Starts a non-blocking catalog refresh for each installed tier backend whose cache is stale
    /// and has no prior error, so unedited tiers stay aligned with newly offered models.
    func refreshInstalledTierModelCatalogsIfNeeded() {
        for kind in ModelTierMap.backends where tabModelCatalog(for: kind).refreshError == nil {
            switch kind {
            case .antigravity:
                if AntigravityBackend.isInstalled(customPath: agyPath) { refreshAntigravityModelsIfNeeded() }
            case .codex:
                if ToolLocator.shared.codex(configured: codexPath, askLoginShell: false) != nil {
                    refreshCodexModelsIfNeeded()
                }
            case .claudeCode:
                if ToolLocator.shared.claude(configured: claudePath, askLoginShell: false) != nil {
                    refreshClaudeModelsIfNeeded()
                }
            case .copilot:
                if ToolLocator.shared.copilot(configured: copilotPath, askLoginShell: false) != nil {
                    refreshCopilotModelsIfNeeded()
                }
            default:
                break
            }
        }
    }

    /// The tier's model on `kind`. A choice the backend doesn't offer, or whose own quota is used
    /// up (Claude's Opus limit, an Antigravity model group), is skipped for the next one; a limit
    /// on the whole backend (Copilot's shared quota) is left to the backup chain. `effort` is the
    /// tab's or task's own pick, used when the model takes it.
    func resolveTier(_ tier: ModelTier, on kind: BackendKind, effort requested: String = "",
                     tracker: BackendLimitTracker = .shared, now: Date = Date()) -> ModelTierResolution {
        if kind == .localModel {
            return ModelTierResolution(tier: tier, backend: kind, model: localModel, effort: "", note: nil)
        }
        guard Self.tierBackends.contains(kind) else {
            return ModelTierResolution(tier: tier, backend: kind, model: "", effort: "", note: nil)
        }
        let catalog = tabModelCatalog(for: kind)
        let choices = tierChoices(tier, on: kind)
        // An empty list hasn't loaded yet: trust the choices.
        let ids = Set(catalog.models.map(\.id))
        let offered = choices.filter { ids.isEmpty || ids.contains($0.model) }
        let backendBlocked = tracker.routingBlock(kind, now: now) != nil
        var skipped: [(choice: ModelTierChoice, reason: String)] = []
        var picked: ModelTierChoice?
        for choice in choices {
            guard offered.contains(choice) else {
                skipped.append((choice, "isn't offered"))
                continue
            }
            if !backendBlocked, let block = tracker.routingBlock(kind, model: choice.model, now: now) {
                switch block {
                case .usageLimit(let until):
                    skipped.append((choice, "is at its usage limit until \(BackendFallback.untilLabel(until, now: now))"))
                case .outage(let state):
                    skipped.append((choice, "is unavailable until \(BackendFallback.untilLabel(state.until, now: now)) (\(state.reason))"))
                case .signedOut:
                    skipped.append((choice, "isn't signed in"))
                }
                continue
            }
            picked = choice
            break
        }
        // Every offered model at its own limit: the first one runs, and the chain moves on from it.
        if picked == nil, let first = offered.first {
            picked = first
            skipped = Array(skipped.prefix { $0.choice != first })
        }
        let reasons = skipped.map { "\(fallbackModelLabel(kind, $0.choice.model)) \($0.reason)" }.joined(separator: ", ")
        guard let choice = picked else {
            let note = choices.isEmpty ? nil : "\(reasons), so \(backendLabel(kind))'s default model"
            return ModelTierResolution(tier: tier, backend: kind, model: "", effort: "", note: note,
                                       skipped: choices.isEmpty ? nil : reasons)
        }
        let efforts = catalog.info(choice.model)?.reasoningEfforts
        func takes(_ effort: String) -> Bool { !effort.isEmpty && (efforts == nil || efforts?.contains(effort) == true) }
        let wanted = requested.trimmingCharacters(in: .whitespaces).lowercased()
        let effort = takes(wanted) ? wanted : takes(choice.effort) ? choice.effort : ""
        let note = skipped.isEmpty ? nil : "\(reasons), so \(fallbackModelLabel(kind, choice.model))"
        return ModelTierResolution(tier: tier, backend: kind, model: choice.model, effort: effort, note: note,
                                   skipped: skipped.isEmpty ? nil : reasons)
    }

    /// A model field's model on `kind`: a tier resolves to its model there, anything else is the
    /// model itself ("" for the backend's default).
    func resolvedModel(_ kind: BackendKind, chosen: String, tracker: BackendLimitTracker = .shared) -> String {
        guard let tier = ModelTier(model: chosen) else { return chosen }
        return resolveTier(tier, on: kind, tracker: tracker).model
    }

    /// "Deep · claude-opus-5.5 · xhigh", for labels and run notes.
    func tierLabel(_ resolution: ModelTierResolution) -> String {
        var parts = [resolution.tier.label]
        parts.append(resolution.model.isEmpty ? "default model" : fallbackModelLabel(resolution.backend, resolution.model))
        if !resolution.effort.isEmpty { parts.append(resolution.effort) }
        return parts.joined(separator: " · ")
    }

    /// What each tier runs on `kind` now, for the tab model picker.
    func tierOptions(for kind: BackendKind) -> [ModelTierOption] {
        guard Self.tierBackends.contains(kind) else { return [] }
        return ModelTier.allCases.map { tier in
            let resolved = resolveTier(tier, on: kind)
            return ModelTierOption(id: tier.rawValue, label: tier.label, model: resolved.model,
                                   modelLabel: resolved.model.isEmpty ? "default model" : pickerModelLabel(kind, resolved.model),
                                   effort: resolved.effort, note: resolved.note)
        }
    }

    /// The tab model picker's list: the tiers first, each with its model's efforts, then the
    /// backend's models.
    func tabModelChoices(for kind: BackendKind) -> [CopilotModelInfo] {
        let catalog = tabModelCatalog(for: kind)
        // Claude's models go out as "opus — Opus 5.5", which every client shows as it is; IDs don't change.
        let models = kind != .claudeCode ? catalog.models : catalog.models.map { model -> CopilotModelInfo in
            var named = model
            named.displayName = claudeModelLabel(model.id)
            return named
        }
        guard Self.tierBackends.contains(kind) else { return models }
        let tiers = ModelTier.allCases.map { tier -> CopilotModelInfo in
            let model = resolveTier(tier, on: kind).model
            return CopilotModelInfo(id: tier.rawValue, reasoningEfforts: catalog.info(model)?.reasoningEfforts, contextTiers: [])
        }
        return tiers + models
    }
}

// MARK: - Dynamic Default Derivation

extension ModelTierMap {
    private static let excludedExactIDs: Set<String> = ["auto", "default"]
    private static let excludedSubstrings = [
        "orchestrator", "internal", "router", "embedding", "tts", "whisper", "transcribe", "moderation",
        "dall-e", "imagen",
    ]
    private static let fastTokens: Set<String> = [
        "flash", "mini", "lite", "fast", "nano", "small", "haiku", "spark", "swift", "turbo",
    ]
    private static let deepTokens: Set<String> = [
        "opus", "astra", "terra", "argon", "ultra", "pro", "heavy", "frontier", "o1", "o3", "o4",
    ]
    private static let standardTokens: Set<String> = [
        "sonnet", "sol", "luna", "carbon", "grok", "codex", "medium",
    ]
    private static let antigravityEffortSuffixes = ["xhigh", "high", "medium", "low", "max"]

    /// Meta, orchestrator, or non-chat models skipped when regular chat models exist.
    static func isExcludedFromTierDefaults(_ id: String) -> Bool {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return true }
        if excludedExactIDs.contains(lower) { return true }
        return excludedSubstrings.contains { lower.contains($0) }
    }

    private static func idTokens(_ id: String) -> Set<String> {
        let stripped = id.lowercased().replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        return Set(stripped.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    static func versionNumbers(in id: String) -> [Int] {
        var text = id.lowercased()
        text = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?<![a-z0-9])\d+[bkm](?![a-z0-9])"#, with: "", options: .regularExpression)
        return text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            let a = index < lhs.count ? lhs[index] : 0
            let b = index < rhs.count ? rhs[index] : 0
            if a != b { return a < b ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }

    static func bestEffort(preferred: [String], supported: [String]?, current: String = "") -> String {
        if !current.isEmpty, supported == nil || supported?.contains(current) == true { return current }
        guard let supported else { return preferred.first ?? "" }
        guard !supported.isEmpty else { return "" }
        return preferred.first { supported.contains($0) } ?? ""
    }

    private static func effortCeilingRank(_ supported: [String]?) -> Int {
        guard let supported, !supported.isEmpty else { return 0 }
        let ranks = ["low": 1, "medium": 2, "high": 3, "xhigh": 4, "max": 5, "ultra": 6]
        return supported.compactMap { ranks[$0.lowercased()] }.max() ?? 0
    }

    private static func blendedPrice(_ info: CopilotModelInfo) -> Double? {
        guard let price = info.price, price.input != nil || price.output != nil else { return nil }
        return (price.input ?? 0) + (price.output ?? 0)
    }

    // MARK: Antigravity

    struct AntigravityFamily {
        let key: String
        let firstIndex: Int
        let isNative: Bool
        let isFastNamed: Bool
        let isHeavyNamed: Bool
        let version: [Int]
        let firstEffort: String?
        let variants: [(id: String, effort: String?)]

        var hasXHigh: Bool {
            variants.contains { $0.effort == "xhigh" || $0.effort == "max" }
        }

        var startsLight: Bool {
            firstEffort == "low" || firstEffort == "medium"
        }

        func variant(preferring efforts: [String], excluding used: Set<String> = []) -> String? {
            for effort in efforts {
                if let match = variants.first(where: { $0.effort == effort && !used.contains($0.id) }) {
                    return match.id
                }
            }
            return variants.first(where: { !used.contains($0.id) })?.id
        }
    }

    private static func parseAntigravitySlug(_ id: String) -> (family: String, effort: String?) {
        let lower = id.lowercased()
        for suffix in antigravityEffortSuffixes {
            let marker = "-\(suffix)"
            if lower.hasSuffix(marker), id.count > marker.count {
                return (String(lower.dropLast(marker.count)), suffix)
            }
        }
        return (lower, nil)
    }

    static func antigravityFamilies(from ids: [String]) -> [AntigravityFamily] {
        var order: [String] = []
        var grouped: [String: (firstIndex: Int, variants: [(id: String, effort: String?)])] = [:]
        for (index, id) in ids.enumerated() {
            let parsed = parseAntigravitySlug(id)
            if var existing = grouped[parsed.family] {
                if !existing.variants.contains(where: { $0.id == id }) {
                    existing.variants.append((id, parsed.effort))
                    grouped[parsed.family] = existing
                }
            } else {
                order.append(parsed.family)
                grouped[parsed.family] = (index, [(id, parsed.effort)])
            }
        }
        return order.compactMap { key in
            guard let entry = grouped[key] else { return nil }
            let tokens = idTokens(key)
            let isExternal = AntigravityTaskTier.usesExternalCredits(key)
            return AntigravityFamily(
                key: key,
                firstIndex: entry.firstIndex,
                isNative: !isExternal,
                isFastNamed: !tokens.isDisjoint(with: fastTokens),
                isHeavyNamed: !tokens.isDisjoint(with: deepTokens),
                version: versionNumbers(in: key),
                firstEffort: entry.variants.first?.effort,
                variants: entry.variants
            )
        }
    }

    private static func rankAntigravityFast(_ families: [AntigravityFamily]) -> [AntigravityFamily] {
        families.sorted { a, b in
            if a.isFastNamed != b.isFastNamed { return a.isFastNamed }
            if a.isFastNamed {
                let cmp = compareVersions(a.version, b.version)
                if cmp != .orderedSame { return cmp == .orderedDescending }
                return a.firstIndex < b.firstIndex
            }
            if a.hasXHigh != b.hasXHigh { return !a.hasXHigh }
            if a.startsLight != b.startsLight { return a.startsLight }
            if a.isHeavyNamed != b.isHeavyNamed { return !a.isHeavyNamed }
            let cmp = compareVersions(a.version, b.version)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            return a.firstIndex < b.firstIndex
        }
    }

    private static func rankAntigravityFlagship(_ families: [AntigravityFamily]) -> [AntigravityFamily] {
        families.sorted { a, b in
            if a.isFastNamed != b.isFastNamed { return !a.isFastNamed }
            let cmp = compareVersions(a.version, b.version)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            if a.hasXHigh != b.hasXHigh { return a.hasXHigh }
            if a.isHeavyNamed != b.isHeavyNamed { return a.isHeavyNamed }
            return a.firstIndex < b.firstIndex
        }
    }

    /// Selects a native non-orchestrator Antigravity model from `available` for task tiering
    /// (`complex == true` picks the flagship native family; `false` picks the fastest/lightest).
    static func antigravityNativeModel(available: [String], complex: Bool, effort: String = "") -> String? {
        guard !available.isEmpty else { return nil }
        let regular = available.filter { !isExcludedFromTierDefaults($0) }
        let pool = regular.isEmpty ? available : regular
        let allFamilies = antigravityFamilies(from: pool)
        let nativeFamilies = allFamilies.filter(\.isNative)
        let candidates = nativeFamilies.isEmpty ? allFamilies : nativeFamilies
        let ranked = complex ? rankAntigravityFlagship(candidates) : rankAntigravityFast(candidates)
        guard let top = ranked.first else { return pool.first }

        let normalizedEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effortOrder: [String]
        if complex {
            switch normalizedEffort {
            case "xhigh", "max": effortOrder = ["xhigh", "max", "high", "medium", "low"]
            case "high": effortOrder = ["high", "xhigh", "max", "medium", "low"]
            case "low", "minimal", "none": effortOrder = ["low", "medium", "high", "xhigh", "max"]
            default: effortOrder = ["medium", "high", "xhigh", "low", "max"]
            }
        } else {
            let base = top.isFastNamed ? ["medium", "low", "high", "xhigh", "max"] : ["low", "medium", "high", "xhigh", "max"]
            switch normalizedEffort {
            case "low", "minimal", "none": effortOrder = ["low"] + base.filter { $0 != "low" }
            case "medium": effortOrder = ["medium"] + base.filter { $0 != "medium" }
            case "high", "xhigh", "max": effortOrder = ["high"] + base.filter { $0 != "high" }
            default: effortOrder = base
            }
        }
        return top.variant(preferring: effortOrder)
    }

    private static func deriveAntigravityDefaults(_ tier: ModelTier, pool: [CopilotModelInfo]) -> [ModelTierChoice] {
        let families = antigravityFamilies(from: pool.map(\.id))
        let native = families.filter(\.isNative)
        var picked: [String] = []
        var seen = Set<String>()
        func add(_ id: String?) {
            guard let id, seen.insert(id).inserted else { return }
            picked.append(id)
        }

        switch tier {
        case .fast:
            let ranked = rankAntigravityFast(native.isEmpty ? families : native)
            if let primary = ranked.first {
                let order = primary.isFastNamed
                    ? ["medium", "low", "high", "xhigh", "max"]
                    : ["low", "medium", "high", "xhigh", "max"]
                add(primary.variant(preferring: order, excluding: seen))
                add(primary.variant(preferring: order, excluding: seen))
            }
            if picked.count < 2 {
                for family in ranked.dropFirst() where picked.count < 2 {
                    add(family.variant(preferring: ["low", "medium", "high"], excluding: seen))
                }
            }
        case .standard:
            let effortOrder = ["medium", "high", "low", "xhigh", "max"]
            let primaryPool = native.isEmpty ? families.filter { !$0.isHeavyNamed } : native
            let rankedPrimary = rankAntigravityFlagship(primaryPool.isEmpty ? families : primaryPool)
            add(rankedPrimary.first?.variant(preferring: effortOrder, excluding: seen))

            let sonnet = families
                .filter { $0.key.contains("claude") && $0.key.contains("sonnet") }
                .sorted { a, b in
                    let cmp = compareVersions(a.version, b.version)
                    return cmp != .orderedSame ? cmp == .orderedDescending : a.firstIndex < b.firstIndex
                }
            add(sonnet.first?.variant(preferring: effortOrder, excluding: seen))
            if picked.count < 2 {
                for family in rankedPrimary.dropFirst() where picked.count < 2 {
                    add(family.variant(preferring: effortOrder, excluding: seen))
                }
            }
        case .deep:
            let effortOrder = ["xhigh", "max", "high", "medium", "low"]
            let rankedPrimary = rankAntigravityFlagship(native.isEmpty ? families : native)
            add(rankedPrimary.first?.variant(preferring: effortOrder, excluding: seen))

            let opus = families
                .filter { $0.key.contains("claude") && $0.key.contains("opus") }
                .sorted { a, b in
                    let cmp = compareVersions(a.version, b.version)
                    return cmp != .orderedSame ? cmp == .orderedDescending : a.firstIndex < b.firstIndex
                }
            add(opus.first?.variant(preferring: effortOrder, excluding: seen))
            if picked.count < 2 {
                let sonnet = families
                    .filter { $0.key.contains("claude") && $0.key.contains("sonnet") }
                    .sorted { a, b in
                        let cmp = compareVersions(a.version, b.version)
                        return cmp != .orderedSame ? cmp == .orderedDescending : a.firstIndex < b.firstIndex
                    }
                add(sonnet.first?.variant(preferring: effortOrder, excluding: seen))
            }
            if picked.count < 2 {
                for family in rankedPrimary.dropFirst() where picked.count < 2 {
                    add(family.variant(preferring: effortOrder, excluding: seen))
                }
            }
        }

        if picked.isEmpty, let first = pool.first?.id { picked = [first] }
        return picked.prefix(maximumChoices).map { ModelTierChoice(model: $0) }
    }

    // MARK: Copilot

    private static func deriveCopilotDefaults(_ tier: ModelTier, pool: [CopilotModelInfo]) -> [ModelTierChoice] {
        let effortOrder: [String]
        switch tier {
        case .fast: effortOrder = ["low", "minimal"]
        case .standard: effortOrder = ["high", "medium"]
        case .deep: effortOrder = ["xhigh", "max", "high"]
        }
        let targetCount = min(3, pool.count)
        let byID = Dictionary(pool.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [ModelTierChoice] = []
        var seen = Set<String>()

        for preferred in defaultChoices(tier, on: .copilot) where result.count < targetCount {
            guard let info = byID[preferred.model], seen.insert(info.id).inserted else { continue }
            let effort = bestEffort(preferred: effortOrder, supported: info.reasoningEfforts, current: preferred.effort)
            result.append(ModelTierChoice(model: info.id, effort: effort))
        }
        guard result.count < targetCount else { return result }

        let prices = pool.compactMap(blendedPrice).sorted()
        let medianPrice = prices.isEmpty ? nil : prices[prices.count / 2]
        let indexed = pool.enumerated().map { (index: $0.offset, info: $0.element) }

        func bucket(_ info: CopilotModelInfo) -> Int {
            let tokens = idTokens(info.id)
            let isFast = !tokens.isDisjoint(with: fastTokens)
            let isDeep = !tokens.isDisjoint(with: deepTokens)
            let isStandard = !tokens.isDisjoint(with: standardTokens)
            switch tier {
            case .fast:
                if isFast { return 0 }
                if !isDeep { return 1 }
                return 2
            case .standard:
                if isStandard && !isFast && !isDeep { return 0 }
                if !isFast && !isDeep { return 1 }
                if !isFast { return 2 }
                return 3
            case .deep:
                if isDeep && !isFast { return 0 }
                if !isFast && effortCeilingRank(info.reasoningEfforts) >= 4 { return 1 }
                if !isFast { return 2 }
                return 3
            }
        }

        let ranked = indexed.sorted { a, b in
            let ba = bucket(a.info), bb = bucket(b.info)
            if ba != bb { return ba < bb }
            if tier == .fast, let pa = blendedPrice(a.info), let pb = blendedPrice(b.info), pa != pb {
                return pa < pb
            }
            if tier == .deep, let pa = blendedPrice(a.info), let pb = blendedPrice(b.info), pa != pb {
                return pa > pb
            }
            if tier == .standard, let median = medianPrice,
               let pa = blendedPrice(a.info), let pb = blendedPrice(b.info),
               abs(pa - median) != abs(pb - median) {
                return abs(pa - median) < abs(pb - median)
            }
            let va = versionNumbers(in: a.info.id), vb = versionNumbers(in: b.info.id)
            let cmp = compareVersions(va, vb)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            if tier == .deep {
                let ea = effortCeilingRank(a.info.reasoningEfforts), eb = effortCeilingRank(b.info.reasoningEfforts)
                if ea != eb { return ea > eb }
            }
            return a.index < b.index
        }

        for entry in ranked where result.count < targetCount {
            guard seen.insert(entry.info.id).inserted else { continue }
            let effort = bestEffort(preferred: effortOrder, supported: entry.info.reasoningEfforts)
            result.append(ModelTierChoice(model: entry.info.id, effort: effort))
        }
        return result
    }

    // MARK: Codex

    private static func deriveCodexDefaults(_ tier: ModelTier, pool: [CopilotModelInfo],
                                            defaultModelID: String?) -> [ModelTierChoice] {
        let effortOrder: [String]
        switch tier {
        case .fast: effortOrder = ["low", "minimal"]
        case .standard: effortOrder = ["medium", "high"]
        case .deep: effortOrder = ["xhigh", "max", "high"]
        }
        let targetCount = min(2, pool.count)
        let byID = Dictionary(pool.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [ModelTierChoice] = []
        var seen = Set<String>()

        for preferred in defaultChoices(tier, on: .codex) where result.count < targetCount {
            guard let info = byID[preferred.model], seen.insert(info.id).inserted else { continue }
            let effort = bestEffort(preferred: effortOrder, supported: info.reasoningEfforts, current: preferred.effort)
            result.append(ModelTierChoice(model: info.id, effort: effort))
        }
        guard result.count < targetCount else { return result }

        let indexed = pool.enumerated().map { (index: $0.offset, info: $0.element) }

        func bucket(_ info: CopilotModelInfo) -> Int {
            let tokens = idTokens(info.id)
            let isFast = !tokens.isDisjoint(with: fastTokens)
            let isHeavy = !tokens.isDisjoint(with: deepTokens) || tokens.contains("max")
            let isDefault = defaultModelID == info.id
            let ceiling = effortCeilingRank(info.reasoningEfforts)
            switch tier {
            case .fast:
                if isFast { return 0 }
                if isDefault { return 1 }
                if !isHeavy { return 2 }
                return 3
            case .standard:
                if isDefault { return 0 }
                if !isFast && !isHeavy { return 1 }
                if !isFast { return 2 }
                return 3
            case .deep:
                if !isFast && (isHeavy || ceiling >= 5) { return 0 }
                if !isFast && ceiling >= 4 { return 1 }
                if !isFast { return 2 }
                return 3
            }
        }

        let ranked = indexed.sorted { a, b in
            let ba = bucket(a.info), bb = bucket(b.info)
            if ba != bb { return ba < bb }
            if tier == .deep {
                let ea = effortCeilingRank(a.info.reasoningEfforts), eb = effortCeilingRank(b.info.reasoningEfforts)
                if ea != eb { return ea > eb }
            }
            let va = versionNumbers(in: a.info.id), vb = versionNumbers(in: b.info.id)
            let cmp = compareVersions(va, vb)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            return a.index < b.index
        }

        for entry in ranked where result.count < targetCount {
            guard seen.insert(entry.info.id).inserted else { continue }
            let effort = bestEffort(preferred: effortOrder, supported: entry.info.reasoningEfforts)
            result.append(ModelTierChoice(model: entry.info.id, effort: effort))
        }
        return result
    }

    // MARK: Claude Code

    private static func deriveClaudeDefaults(_ tier: ModelTier, pool: [CopilotModelInfo]) -> [ModelTierChoice] {
        let (alias, effortOrder): (String, [String])
        switch tier {
        case .fast: (alias, effortOrder) = ("haiku", ["low", "minimal"])
        case .standard: (alias, effortOrder) = ("sonnet", ["high", "medium"])
        case .deep: (alias, effortOrder) = ("opus", ["xhigh", "max", "high"])
        }
        if let exact = pool.first(where: { $0.id.lowercased() == alias }) {
            let effort = bestEffort(preferred: effortOrder, supported: exact.reasoningEfforts)
            return [ModelTierChoice(model: exact.id, effort: effort)]
        }

        let indexed = pool.enumerated().map { (index: $0.offset, info: $0.element) }
        func bucket(_ info: CopilotModelInfo) -> Int {
            let tokens = idTokens(info.id)
            switch tier {
            case .fast:
                if tokens.contains("haiku") { return 0 }
                if !tokens.isDisjoint(with: fastTokens) { return 1 }
                if tokens.contains("sonnet") { return 2 }
                return 3
            case .standard:
                if tokens.contains("sonnet") { return 0 }
                if !tokens.contains("opus") && !tokens.contains("haiku") { return 1 }
                if tokens.contains("opus") { return 2 }
                return 3
            case .deep:
                if tokens.contains("opus") { return 0 }
                if !tokens.isDisjoint(with: deepTokens) { return 1 }
                if tokens.contains("sonnet") { return 2 }
                return 3
            }
        }

        let ranked = indexed.sorted { a, b in
            let ba = bucket(a.info), bb = bucket(b.info)
            if ba != bb { return ba < bb }
            let aHasTag = a.info.id.contains("["), bHasTag = b.info.id.contains("[")
            if aHasTag != bHasTag { return !aHasTag }
            let va = versionNumbers(in: a.info.id), vb = versionNumbers(in: b.info.id)
            let cmp = compareVersions(va, vb)
            if cmp != .orderedSame { return cmp == .orderedDescending }
            return a.index < b.index
        }

        guard let top = ranked.first?.info else { return [] }
        let effort = bestEffort(preferred: effortOrder, supported: top.reasoningEfforts)
        return [ModelTierChoice(model: top.id, effort: effort)]
    }
}
