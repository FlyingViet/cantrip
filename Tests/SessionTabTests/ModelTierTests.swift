import Foundation

private final class TierBackend: Backend {
    var requests: [BackendRequest] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        requests.append(request)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}
}

extension SessionTabTests {
    /// Tiers map to each backend's own models; a tier skips a model its backend doesn't offer or
    /// whose own quota is used up, and leaves a limit on the whole backend to the backup chain.
    @MainActor
    static func testModelTiers() async throws {
        let settings = AppSettings.shared
        let saved = (settings.modelTiers, settings.copilotModelCatalog, settings.claudeModelCatalog,
                     settings.agyAvailableModels, settings.codexAvailableModels, settings.localModel)
        defer {
            settings.modelTiers = saved.0
            settings.copilotModelCatalog = saved.1
            settings.claudeModelCatalog = saved.2
            settings.agyAvailableModels = saved.3
            settings.codexAvailableModels = saved.4
            settings.localModel = saved.5
            BackendLimitTracker.shared.clear()
        }
        precondition(ModelTier(model: " Deep ") == .deep && ModelTier(model: "claude-opus-5.5") == nil && ModelTier(model: "") == nil)

        // The defaults name only models each backend offers: Copilot's catalog, Claude Code's
        // aliases, `agy models` and Codex's model/list.
        let copilotIDs = ["auto", "claude-sonnet-5.5", "claude-sonnet-5", "claude-opus-5.5", "claude-haiku-5.5",
                          "claude-haiku-4.5", "gpt-6.1-sol", "gpt-6-sol", "gpt-6-luna", "gpt-6-astra", "gpt-5.6-sol",
                          "gpt-5.6-sol-fast", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.3-codex", "mai-code-1.1-flash",
                          "grok-4.7", "grok-4.6", "gpt-6.1-terra", "mai-code-2-flash"]
        let efforts = ["low", "medium", "high", "xhigh", "max"]
        settings.copilotModelCatalog = copilotIDs.map { CopilotModelInfo(id: $0, reasoningEfforts: efforts) }
        settings.claudeModelCatalog = ["default", "opus", "sonnet", "haiku"].map { CopilotModelInfo(id: $0, reasoningEfforts: efforts) }
        settings.agyAvailableModels = AppSettings.agyDefaultModels
        settings.codexAvailableModels = [
            CodexModel(id: "gpt-6-luna", displayName: "GPT-6-Luna", efforts: efforts, defaultEffort: "medium", isDefault: true),
            CodexModel(id: "gpt-5.6-terra", displayName: "GPT-5.6-Terra", efforts: efforts + ["ultra"], defaultEffort: "medium"),
            CodexModel(id: "gpt-5.6-luna", displayName: "GPT-5.6-Luna", efforts: efforts, defaultEffort: "medium"),
        ]
        settings.modelTiers = ModelTierMap()
        for kind in ModelTierMap.backends {
            let offered = settings.tabModelCatalog(for: kind).models.map(\.id)
            for tier in ModelTier.allCases {
                let choices = settings.tierChoices(tier, on: kind)
                precondition(!choices.isEmpty && choices.allSatisfy { offered.contains($0.model) }, "\(kind) \(tier)")
                let resolved = settings.resolveTier(tier, on: kind)
                precondition(resolved.model == choices[0].model && resolved.note == nil, "\(resolved)")
            }
        }
        precondition(settings.resolveTier(.deep, on: .copilot).selection
            == SessionModelSelection(model: "claude-opus-5.5", effort: "xhigh", contextTier: ""))
        precondition(settings.resolveTier(.standard, on: .codex).model == "gpt-6-luna", "Codex's default model is its standard")
        precondition(settings.resolveTier(.deep, on: .codex).model == "gpt-5.6-terra", "...and its strongest is deep")
        precondition(settings.resolveTier(.fast, on: .claudeCode).selection
            == SessionModelSelection(model: "haiku", effort: "low", contextTier: ""))
        settings.localModel = "gemma"
        precondition(settings.resolveTier(.deep, on: .localModel).model == "gemma", "Local Model runs its one model for every tier")
        precondition(settings.resolveTier(.deep, on: .copilotRemote).model == "", "Copilot Remote runs its server's model")

        // The tab's own effort wins where the model takes it.
        precondition(settings.resolveTier(.deep, on: .copilot, effort: "high").effort == "high")
        precondition(settings.resolveTier(.deep, on: .copilot, effort: "ultra").effort == "xhigh")

        // A retired slug on an unedited tier adapts dynamically (no "isn't offered" warning);
        // an explicitly edited tier keeps the saved slug and warns when it is no longer offered.
        settings.copilotModelCatalog.removeAll { $0.id == "claude-opus-5.5" }
        let adapted = settings.resolveTier(.deep, on: .copilot)
        precondition(adapted.model == "gpt-6.1-sol" && adapted.note == nil, "Unedited tier adapts dynamically: \(adapted)")
        precondition(settings.tierChoices(.deep, on: .copilot).allSatisfy { choice in
            settings.copilotModelCatalog.contains { $0.id == choice.model }
        }, "Every dynamically derived Copilot deep choice is offered")
        settings.modelTiers.set([ModelTierChoice(model: "claude-opus-5.5", effort: "xhigh"),
                                 ModelTierChoice(model: "gpt-6.1-sol", effort: "xhigh")],
                                for: .deep, on: .copilot)
        let missing = settings.resolveTier(.deep, on: .copilot)
        precondition(missing.model == "gpt-6.1-sol" && missing.note == "claude-opus-5.5 isn't offered, so gpt-6.1-sol", "\(missing)")
        settings.modelTiers.set(nil, for: .deep, on: .copilot)
        settings.copilotModelCatalog = copilotIDs.map { CopilotModelInfo(id: $0, reasoningEfforts: efforts) }

        // Antigravity's Gemini group at its limit: deep moves to Opus on Antigravity.
        let tracker = BackendLimitTracker()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        tracker.markLimited(.antigravity, model: "gemini-4-neon-xhigh", message: "quota",
                            report: UsageLimitReport(code: "quota", resetsAt: now.addingTimeInterval(3_600), scope: "gemini"), now: now)
        let limitedDeep = settings.resolveTier(.deep, on: .antigravity, tracker: tracker, now: now)
        precondition(limitedDeep.model == "claude-opus-5-5-high"
                     && limitedDeep.note?.hasPrefix("Gemini 4 Neon (XHigh) is at its usage limit until") == true
                     && limitedDeep.note?.hasSuffix(", so Claude Opus 5.5 (High)") == true, "\(limitedDeep)")
        // Both of deep's groups used up: the first runs, so the backup chain moves on from it.
        tracker.markLimited(.antigravity, model: "claude-opus-5-5-high", message: "quota",
                            report: UsageLimitReport(code: "quota", resetsAt: now.addingTimeInterval(3_600), scope: "claude-gpt"), now: now)
        let both = settings.resolveTier(.deep, on: .antigravity, tracker: tracker, now: now)
        precondition(both.model == "gemini-4-neon-xhigh" && both.note == nil, "\(both)")
        // Legacy Argon + Flash catalog still keeps separate Argon vs Gemini scopes.
        let legacyTracker = BackendLimitTracker()
        settings.agyAvailableModels = [
            "gemini-4-argon-medium", "gemini-4-argon-high", "gemini-4-argon-low",
            "gemini-3.8-flash-high", "gemini-3.8-flash-medium", "gemini-3.8-flash-low",
            "claude-opus-5-5-high", "claude-sonnet-5-5-medium",
        ]
        legacyTracker.markLimited(.antigravity, model: "gemini-4-argon-high", message: "quota",
                                  report: UsageLimitReport(code: "quota", resetsAt: now.addingTimeInterval(3_600), scope: "argon"), now: now)
        let legacyArgon = settings.resolveTier(.deep, on: .antigravity, tracker: legacyTracker, now: now)
        precondition(legacyArgon.model == "claude-opus-5-5-high" && legacyArgon.note != nil, "\(legacyArgon)")
        precondition(settings.resolveTier(.fast, on: .antigravity, tracker: legacyTracker, now: now).note == nil,
                     "Flash has its own quota")
        settings.agyAvailableModels = AppSettings.agyDefaultModels
        // Copilot's shared quota covers every model: no point trying the next one.
        tracker.markLimited(.copilot, message: "quota", now: now)
        precondition(settings.resolveTier(.deep, on: .copilot, tracker: tracker, now: now).model == "claude-opus-5.5")

        // Nothing in the tier offered: the backend's default model, with a note.
        settings.modelTiers.set([ModelTierChoice(model: "claude-gone-1", effort: "high")], for: .standard, on: .claudeCode)
        let gone = settings.resolveTier(.standard, on: .claudeCode)
        precondition(gone.model == "" && gone.note == "claude-gone-1 isn't offered, so Claude Code's default model", "\(gone)")

        // Editing a cell keeps only that cell; setting it back to the default clears it.
        var map = ModelTierMap()
        map.set([ModelTierChoice(model: "gpt-6-sol", effort: "high")], for: .deep, on: .copilot)
        precondition(!map.isDefault(.deep, on: .copilot) && map.isDefault(.fast, on: .copilot))
        precondition(map.choices(.fast, on: .copilot) == ModelTierMap.defaultChoices(.fast, on: .copilot))
        map.set(ModelTierMap.defaultChoices(.deep, on: .copilot), for: .deep, on: .copilot)
        precondition(map.overrides.isEmpty)
        let cleaned = ModelTierMap.cleaned([
            "Copilot": ["deep": [.init(model: " gpt-6-sol ", effort: "HIGH"), .init(model: "deep"), .init(model: "gpt-6-sol")],
                        "huge": [.init(model: "gpt-6-sol")]],
            "Local Model": ["fast": [.init(model: "gemma")]],
            "Nope": ["fast": [.init(model: "x")]],
        ])
        precondition(cleaned.overrides == ["Copilot": ["deep": [.init(model: "gpt-6-sol", effort: "high")]]], "\(cleaned)")

        // Saved with the other settings, and through ~/.cantriprc.
        settings.modelTiers = cleaned
        let file = settings.dotfileValues["modelTiers"] as? [String: [String: [[String: String]]]]
        precondition(file?["Copilot"]?["deep"]?.first == ["model": "gpt-6-sol", "effort": "high"])
        settings.modelTiers = ModelTierMap()
        precondition(settings.applySettings(["modelTiers": file as Any]).contains("modelTiers"))
        precondition(settings.modelTiers == cleaned)
        try testModelTierDynamicDefaults()
        try testModelTierAPI()
        try await testTierFallbackRun()
        try await testSmartTierRoutingSessionFlow()
        print("Model tiers: defaults, dynamic derivation, resolution, limits, editing, API, smart routing and runs passed")
    }

    /// Unedited tiers derive valid choices dynamically on load and catalog refresh (including
    /// retired slugs and future provider renames), while edited overrides preserve stale warnings
    /// until reset to the live dynamic defaults.
    @MainActor
    private static func testModelTierDynamicDefaults() throws {
        let settings = AppSettings.shared
        let saved = (settings.modelTiers, settings.copilotModelCatalog, settings.claudeModelCatalog,
                     settings.agyAvailableModels, settings.agyModelNames, settings.codexAvailableModels)
        defer {
            settings.modelTiers = saved.0
            settings.copilotModelCatalog = saved.1
            settings.claudeModelCatalog = saved.2
            settings.agyAvailableModels = saved.3
            settings.agyModelNames = saved.4
            settings.codexAvailableModels = saved.5
        }
        settings.modelTiers = ModelTierMap()

        // 1. Pre-discovery empty catalogs fall back cleanly to static defaults.
        settings.agyAvailableModels = []
        settings.copilotModelCatalog = []
        settings.codexAvailableModels = []
        settings.claudeModelCatalog = []
        for kind in ModelTierMap.backends {
            for tier in ModelTier.allCases {
                precondition(settings.tierChoices(tier, on: kind) == ModelTierMap.defaultChoices(tier, on: kind))
                precondition(settings.resolveTier(tier, on: kind).note == nil)
            }
        }

        // 2. Live `agy models` catalog (Neon/Carbon/Hydrogen + orchestrators + Claude, NO flash/argon):
        //    unedited Fast/Standard/Deep pick offered regular models with zero warnings.
        let liveAgy = [
            "gemini-4-neon-high", "gemini-4-neon-xhigh", "gemini-4-neon-medium", "gemini-4-neon-low",
            "gemini-4-carbon-medium", "gemini-4-carbon-high", "gemini-4-carbon-low",
            "gemini-4-hydrogen-high", "gemini-4-hydrogen-xhigh", "gemini-4-hydrogen-medium", "gemini-4-hydrogen-low",
            "gemini-pro-orchestrator-neon", "gemini-pro-orchestrator", "gemini-pro-orchestrator-argon",
            "claude-opus-5-5-low", "claude-opus-5-5-medium", "claude-opus-5-5-high",
            "claude-sonnet-5-5-low", "claude-sonnet-5-5-medium", "claude-sonnet-5-5-high",
        ]
        let revBeforeAgy = SettingsManifest.revision(settings)
        settings.agyAvailableModels = liveAgy
        precondition(SettingsManifest.revision(settings) != revBeforeAgy, "Catalog refresh moves settingsRevision")
        for tier in ModelTier.allCases {
            let choices = settings.tierChoices(tier, on: .antigravity)
            let resolved = settings.resolveTier(tier, on: .antigravity)
            precondition(!choices.isEmpty, "Antigravity \(tier) has choices")
            precondition(choices.allSatisfy { liveAgy.contains($0.model) && !$0.model.contains("orchestrator") },
                         "Antigravity \(tier) picks offered non-orchestrator models: \(choices)")
            precondition(resolved.note == nil && liveAgy.contains(resolved.model),
                         "Antigravity \(tier) has zero 'isn't offered' warning: \(resolved)")
        }
        precondition(settings.tierChoices(.fast, on: .antigravity).map(\.model) == ["gemini-4-carbon-low", "gemini-4-carbon-medium"])
        precondition(settings.tierChoices(.standard, on: .antigravity).map(\.model) == ["gemini-4-neon-medium", "claude-sonnet-5-5-medium"])
        precondition(settings.tierChoices(.deep, on: .antigravity).map(\.model) == ["gemini-4-neon-xhigh", "claude-opus-5-5-high"])
        let liveSnapshot = ModelTierRemote.snapshot(settings: settings)
        let agySnap = liveSnapshot.backends.first { $0.id == BackendKind.antigravity.rawValue }!
        precondition(agySnap.cells.allSatisfy { $0.isDefault && $0.note == nil && $0.choices.allSatisfy(\.offered) },
                     "API snapshot reports clean defaults: \(agySnap.cells)")

        // 3. Explicit user override survives catalog refresh, warns if stale, and resets cleanly to live defaults.
        settings.modelTiers.set([ModelTierChoice(model: "gemini-3.8-flash-medium"), ModelTierChoice(model: "gemini-3.8-flash-low")],
                                for: .fast, on: .antigravity)
        precondition(!settings.modelTiers.isDefault(.fast, on: .antigravity))
        let staleEdited = settings.resolveTier(.fast, on: .antigravity)
        precondition(staleEdited.model == "" && staleEdited.note?.contains("isn't offered") == true,
                     "Explicitly edited stale override still warns: \(staleEdited)")
        let staleSnap = ModelTierRemote.snapshot(settings: settings)
        let staleFastCell = staleSnap.backends.first { $0.id == BackendKind.antigravity.rawValue }!.cells[0]
        precondition(!staleFastCell.isDefault && staleFastCell.note?.contains("isn't offered") == true
                     && staleFastCell.choices.allSatisfy { !$0.offered })
        let resetSnap = try ModelTierRemote.apply(["revision": staleSnap.revision, "backend": "Antigravity", "tier": "fast", "reset": true],
                                                  settings: settings)
        let resetFastCell = resetSnap.backends.first { $0.id == BackendKind.antigravity.rawValue }!.cells[0]
        precondition(resetFastCell.isDefault && resetFastCell.note == nil && resetFastCell.model == "gemini-4-carbon-low",
                     "Reset picks up live dynamic defaults: \(resetFastCell)")

        // 4. Future renamed catalogs across Antigravity, Copilot, Codex, and Claude Code.
        let futureAgy = [
            "gemini-5-nova-high", "gemini-5-nova-xhigh", "gemini-5-nova-medium", "gemini-5-nova-low",
            "gemini-5-swift-medium", "gemini-5-swift-low",
            "gemini-pro-orchestrator-nova",
            "claude-sonnet-6-medium", "claude-opus-6-high",
        ]
        let snapBeforeFuture = ModelTierRemote.snapshot(settings: settings)
        settings.agyAvailableModels = futureAgy
        precondition(ModelTierRemote.snapshot(settings: settings).revision != snapBeforeFuture.revision)
        precondition(settings.tierChoices(.fast, on: .antigravity).map(\.model) == ["gemini-5-swift-medium", "gemini-5-swift-low"])
        precondition(settings.tierChoices(.standard, on: .antigravity).map(\.model) == ["gemini-5-nova-medium", "claude-sonnet-6-medium"])
        precondition(settings.tierChoices(.deep, on: .antigravity).map(\.model) == ["gemini-5-nova-xhigh", "claude-opus-6-high"])
        // Saving the exact active dynamic defaults via API keeps isDefault == true.
        let futureSnap = ModelTierRemote.snapshot(settings: settings)
        let sameAsDynamic = try ModelTierRemote.apply([
            "revision": futureSnap.revision, "backend": "Antigravity", "tier": "fast",
            "choices": [["model": "gemini-5-swift-medium", "effort": ""], ["model": "gemini-5-swift-low", "effort": ""]],
        ], settings: settings)
        precondition(sameAsDynamic.backends.first { $0.id == "Antigravity" }!.cells[0].isDefault,
                     "Setting choices equal to live dynamic defaults stays unedited")

        // Future Copilot catalog with completely renamed slugs + unsupported efforts + prices.
        settings.copilotModelCatalog = [
            CopilotModelInfo(id: "auto", reasoningEfforts: ["low", "high"]),
            CopilotModelInfo(id: "claude-haiku-6", reasoningEfforts: [], price: CopilotModelPrice(input: 5, output: 20, batchSize: 1_000_000)),
            CopilotModelInfo(id: "gpt-7-mini", reasoningEfforts: ["low", "medium"], price: CopilotModelPrice(input: 3, output: 12, batchSize: 1_000_000)),
            CopilotModelInfo(id: "mai-code-3-flash", reasoningEfforts: ["low"], price: CopilotModelPrice(input: 0, output: 0, batchSize: 1_000_000)),
            CopilotModelInfo(id: "claude-sonnet-6", reasoningEfforts: ["medium", "high"], price: CopilotModelPrice(input: 30, output: 150, batchSize: 1_000_000)),
            CopilotModelInfo(id: "gpt-7-sol", reasoningEfforts: ["low", "medium", "high", "xhigh"], price: CopilotModelPrice(input: 25, output: 120, batchSize: 1_000_000)),
            CopilotModelInfo(id: "claude-opus-6", reasoningEfforts: ["high", "xhigh", "max"], price: CopilotModelPrice(input: 200, output: 1000, batchSize: 1_000_000)),
            CopilotModelInfo(id: "gpt-7-astra", reasoningEfforts: ["high", "xhigh"], price: CopilotModelPrice(input: 150, output: 800, batchSize: 1_000_000)),
        ]
        for tier in ModelTier.allCases {
            let resolved = settings.resolveTier(tier, on: .copilot)
            precondition(resolved.note == nil && resolved.model != "auto" && !resolved.model.isEmpty,
                         "Future Copilot \(tier): \(resolved)")
        }
        precondition(settings.resolveTier(.fast, on: .copilot).model == "mai-code-3-flash",
                     "Cheapest fast Copilot model ranked first: \(settings.resolveTier(.fast, on: .copilot))")
        precondition(settings.tierChoices(.fast, on: .copilot).first { $0.model == "claude-haiku-6" }?.effort == "",
                     "Empty reasoningEfforts keeps effort blank")
        precondition(settings.resolveTier(.deep, on: .copilot).model == "claude-opus-6"
                     && settings.resolveTier(.deep, on: .copilot).effort == "xhigh")

        // Future Codex catalog with renamed slugs + default marker + effort ceilings.
        settings.codexAvailableModels = [
            CodexModel(id: "gpt-7-spark", displayName: "GPT-7-Spark", efforts: ["low", "medium"], defaultEffort: "low"),
            CodexModel(id: "gpt-7-codex", displayName: "GPT-7-Codex", efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "medium", isDefault: true),
            CodexModel(id: "gpt-7-pro", displayName: "GPT-7-Pro", efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "high"),
        ]
        precondition(settings.resolveTier(.fast, on: .codex) == ModelTierResolution(tier: .fast, backend: .codex, model: "gpt-7-spark", effort: "low", note: nil))
        precondition(settings.resolveTier(.standard, on: .codex) == ModelTierResolution(tier: .standard, backend: .codex, model: "gpt-7-codex", effort: "medium", note: nil))
        precondition(settings.resolveTier(.deep, on: .codex) == ModelTierResolution(tier: .deep, backend: .codex, model: "gpt-7-pro", effort: "xhigh", note: nil))

        // Future Claude Code catalog without short aliases (versioned slugs + [1m] context tags).
        settings.claudeModelCatalog = [
            CopilotModelInfo(id: "default", reasoningEfforts: ["low", "high"]),
            CopilotModelInfo(id: "claude-opus-6[1m]", reasoningEfforts: ["high", "xhigh"]),
            CopilotModelInfo(id: "claude-opus-6", reasoningEfforts: ["high", "xhigh"]),
            CopilotModelInfo(id: "claude-sonnet-6", reasoningEfforts: ["medium", "high"]),
        ]
        precondition(settings.resolveTier(.deep, on: .claudeCode).model == "claude-opus-6")
        precondition(settings.resolveTier(.standard, on: .claudeCode).model == "claude-sonnet-6")
        precondition(settings.resolveTier(.fast, on: .claudeCode).model == "claude-sonnet-6"
                     && settings.resolveTier(.fast, on: .claudeCode).effort == ""
                     && settings.resolveTier(.fast, on: .claudeCode).note == nil,
                     "Falls back gracefully with valid effort when haiku isn't offered")

        // Edge case: orchestrator-only catalog still yields a valid offered model rather than failing.
        settings.agyAvailableModels = ["gemini-pro-orchestrator-neon"]
        for tier in ModelTier.allCases {
            let resolved = settings.resolveTier(tier, on: .antigravity)
            precondition(resolved.model == "gemini-pro-orchestrator-neon" && resolved.note == nil, "\(resolved)")
        }
    }

    /// `GET/POST /api/v1/model-tiers`: every backend's cells with what they run now, one cell set or
    /// reset per POST under the loaded revision, and only models the backend offers.
    @MainActor
    private static func testModelTierAPI() throws {
        let settings = AppSettings.shared
        let saved = settings.modelTiers
        defer { settings.modelTiers = saved }
        settings.modelTiers = ModelTierMap()
        let snapshot = ModelTierRemote.snapshot(settings: settings)
        precondition(snapshot.tiers == ["fast", "standard", "deep"])
        precondition(snapshot.backends.map(\.id) == ["Copilot", "Claude Code", "Antigravity", "Codex"]
                     && snapshot.backends.map(\.label) == ["Copilot", "Claude Code", "Antigravity", "Codex"],
                     "backends are named plainly: \(snapshot.backends.map(\.label))")
        let copilot = snapshot.backends[0]
        precondition(copilot.cells.map(\.tier) == ["fast", "standard", "deep"] && copilot.cells.allSatisfy(\.isDefault))
        precondition(copilot.cells[2].model == "claude-opus-5.5" && copilot.cells[2].effort == "xhigh")
        func rejects(_ body: [String: Any], _ status: Int, line: UInt = #line) {
            do {
                _ = try ModelTierRemote.apply(body, settings: settings)
                preconditionFailure("accepted at line \(line)")
            } catch let error as ModelTierError {
                precondition(error.status == status, "line \(line): \(error.message)")
            } catch { preconditionFailure("line \(line): \(error)") }
        }
        rejects(["backend": "Copilot", "tier": "deep", "choices": [["model": "gpt-6-sol"]]], 400)
        rejects(["revision": "stale", "backend": "Copilot", "tier": "deep", "choices": [["model": "gpt-6-sol"]]], 409)
        let revision = snapshot.revision
        rejects(["revision": revision, "backend": "Local Model", "tier": "deep", "choices": [["model": "x"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "huge", "choices": [["model": "gpt-6-sol"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "deep", "choices": [["model": "deep"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "deep", "choices": [["model": "gpt-gone-1"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "deep",
                 "choices": [["model": "gpt-6-sol"], ["model": "gpt-6-sol"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "deep", "choices": [["model": "gpt-6-sol", "effort": "turbo"]]], 400)
        rejects(["revision": revision, "backend": "Copilot", "tier": "deep", "choices": [[String: Any]]()], 400)
        let set = try ModelTierRemote.apply(["revision": revision, "backend": "Copilot", "tier": "deep",
                                             "choices": [["model": "gpt-6-sol", "effort": "HIGH", "label": "x", "offered": true]]],
                                            settings: settings)
        precondition(settings.tierChoices(.deep, on: .copilot) == [ModelTierChoice(model: "gpt-6-sol", effort: "high")])
        let deep = set.backends[0].cells[2]
        precondition(!deep.isDefault && deep.model == "gpt-6-sol" && set.revision != revision)
        _ = try ModelTierRemote.apply(["revision": set.revision, "backend": "Copilot", "tier": "deep", "reset": true], settings: settings)
        precondition(settings.modelTiers.isDefault(.deep, on: .copilot))
        settings.modelTiers.set([ModelTierChoice(model: "gpt-6-sol")], for: .fast, on: .codex)
        _ = try ModelTierRemote.apply(["revision": ModelTierRemote.snapshot(settings: settings).revision, "reset": true], settings: settings)
        precondition(settings.modelTiers == ModelTierMap(), "reset clears every cell")
    }

    /// A tab set to deep runs the deep model, moves to the tier's next model on the same backend
    /// when its model's own quota runs out, keeps the tier on the backup after that, and follows
    /// an edit to the map on its next run.
    @MainActor
    private static func testTierFallbackRun() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.limitFallbackEntries, settings.modelTiers, settings.agyAvailableModels,
                     settings.claudeModelCatalog, settings.memoryEnabled, settings.voiceMode)
        defer {
            settings.backend = saved.0
            settings.limitFallbackEntries = saved.1
            settings.modelTiers = saved.2
            settings.agyAvailableModels = saved.3
            settings.claudeModelCatalog = saved.4
            settings.memoryEnabled = saved.5
            settings.voiceMode = saved.6
            BackendLimitTracker.shared.clear()
        }
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.backend = .antigravity
        settings.modelTiers = ModelTierMap()
        settings.agyAvailableModels = AppSettings.agyDefaultModels
        settings.claudeModelCatalog = ["default", "opus", "sonnet", "haiku"].map {
            CopilotModelInfo(id: $0, reasoningEfforts: ["low", "medium", "high", "xhigh", "max"])
        }
        settings.limitFallbackEntries = [FallbackEntry(backend: "Claude Code")]
        BackendLimitTracker.shared.clear()
        let agy = TierBackend(), claude = TierBackend()
        let chat = ChatSession(copilotBackend: TierBackend(), backendOverrides: [.antigravity: agy, .claudeCode: claude])
        defer { chat.cancel() }
        try chat.saveModelSelection(SessionModelSelection(model: "deep", effort: "", contextTier: ""))
        precondition(chat.runTier == .deep && chat.runSelection(for: .antigravity)?.model == "gemini-4-neon-xhigh")

        chat.submitRemote("deep task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 1 }
        agy.sink?(.textDelta("partial work"))
        let reset = Date().addingTimeInterval(3_600)
        agy.sink?(.usageLimit(UsageLimitReport(code: "usage/gemini", resetsAt: reset, scope: "gemini")))
        agy.sink?(.failure("You've hit your usage limit for Gemini Models."))
        try await waitForJournalTest { agy.requests.count == 2 }
        precondition(claude.requests.isEmpty, "the tier's next model on Antigravity comes before the backup")
        precondition(agy.requests[1].prompt.contains("deep task"))
        precondition(chat.runSelection(for: .antigravity)?.model == "claude-opus-5-5-high" && chat.fallbackModel?.tier == .deep)
        precondition(chat.messages.contains { $0.role == .error
            && $0.text.contains("Continuing this task on the next Deep model: Antigravity · Deep · Claude Opus 5.5 (High) (Gemini 4 Neon (XHigh) is at its usage limit until") },
                     "the run note says why: \(chat.messages.map(\.text))")

        // Deep's other group on Antigravity runs out too: the backup keeps the tier.
        agy.sink?(.usageLimit(UsageLimitReport(code: "usage/claude-gpt", resetsAt: reset, scope: "claude-gpt")))
        agy.sink?(.failure("You've hit your usage limit."))
        try await waitForJournalTest { claude.requests.count == 1 }
        precondition(chat.fallbackModel?.backend == .claudeCode && chat.fallbackModel?.tier == .deep
                     && chat.runSelection(for: .claudeCode) == SessionModelSelection(model: "opus", effort: "xhigh", contextTier: ""))
        precondition(chat.claudeCode.modelOverride == "opus" && chat.claudeCode.effortOverride == "xhigh")
        precondition(chat.messages.contains { $0.role == .error && $0.text.contains("Continuing this task with Claude Code · Deep · opus · xhigh") })
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // While both groups are used up, new messages start on the backup, still deep.
        chat.submitRemote("second deep task", mode: .queue)
        try await waitForJournalTest { claude.requests.count == 2 }
        precondition(agy.requests.count == 2 && chat.deliveryStatus?.contains("Using Claude Code · Deep · opus · xhigh") == true,
                     chat.deliveryStatus ?? "")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Only Gemini used up: the run starts on Opus on Antigravity and says so.
        BackendLimitTracker.shared.clear()
        BackendLimitTracker.shared.markLimited(.antigravity, model: "gemini-4-neon-xhigh", message: "Gemini",
                                               report: UsageLimitReport(code: "usage/gemini", resetsAt: reset, scope: "gemini"))
        chat.submitRemote("third deep task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 3 }
        precondition(chat.fallbackModel == nil && chat.runSelection(for: .antigravity)?.model == "claude-opus-5-5-high")
        precondition(chat.deliveryStatus?.hasPrefix("Deep on Antigravity: Gemini 4 Neon (XHigh) is at its usage limit until") == true
                     && chat.deliveryStatus?.hasSuffix(", so Claude Opus 5.5 (High).") == true, chat.deliveryStatus ?? "")
        agy.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // One edit to the deep cell reaches the next run.
        BackendLimitTracker.shared.clear()
        settings.modelTiers.set([ModelTierChoice(model: "gemini-4-carbon-high")], for: .deep, on: .antigravity)
        chat.submitRemote("fourth deep task", mode: .queue)
        try await waitForJournalTest { agy.requests.count == 4 }
        precondition(chat.runSelection(for: .antigravity)?.model == "gemini-4-carbon-high")
        agy.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Every run counted toward its tier, for the usage screens.
        let tierUsage = UsageTracker.shared.tierSummary(days: 1)
        precondition((tierUsage["deep"]?.queries ?? 0) >= 4, "each run counts toward its tier: \(tierUsage)")
        precondition(TierUsageSnapshot.current().rows.contains { $0.tier == "deep" && $0.label == "Deep" && $0.week.runs >= 4 })
    }

    /// Opt-in smart tier routing routes mechanical follow-up turns (status summaries, gate auto-fix,
    /// lint retries) to `.fast` on `ChatSession` and cleanly restores `.deep` on the next complex turn.
    @MainActor
    private static func testSmartTierRoutingSessionFlow() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.smartTierRoutingEnabled, settings.modelTiers,
                     settings.claudeModelCatalog, settings.memoryEnabled, settings.voiceMode)
        defer {
            settings.backend = saved.0
            settings.smartTierRoutingEnabled = saved.1
            settings.modelTiers = saved.2
            settings.claudeModelCatalog = saved.3
            settings.memoryEnabled = saved.4
            settings.voiceMode = saved.5
            BackendLimitTracker.shared.clear()
        }
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.backend = .claudeCode
        settings.modelTiers = ModelTierMap()
        settings.claudeModelCatalog = ["default", "opus", "sonnet", "haiku"].map {
            CopilotModelInfo(id: $0, reasoningEfforts: ["low", "medium", "high", "xhigh", "max"])
        }
        settings.smartTierRoutingEnabled = true

        let claude = TierBackend()
        let chat = ChatSession(copilotBackend: TierBackend(), backendOverrides: [.claudeCode: claude])
        defer { chat.cancel() }
        try chat.saveModelSelection(SessionModelSelection(model: "deep", effort: "", contextTier: ""))

        // Turn 1 (first-pass architecture/implementation): stays Deep (`opus`).
        chat.submitRemote("Design and implement the distributed WAL engine", mode: .queue)
        try await waitForJournalTest { claude.requests.count == 1 }
        precondition(chat.runningTier(on: .claudeCode) == .deep, "First-pass complex turn must keep Deep")
        precondition(chat.claudeCode.modelOverride == "opus", "Expected opus, got \(chat.claudeCode.modelOverride ?? "nil")")
        claude.sink?(.usage(BackendUsage(backend: BackendKind.claudeCode.rawValue, costUSD: 0.12, inputTokens: 10_000, outputTokens: 1_000)))
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Turn 2 (mechanical quick status summary): routes to Fast (`haiku`) with transparent status notice.
        chat.submitRemote("Give me a quick status summary of what changed", mode: .queue)
        try await waitForJournalTest { claude.requests.count == 2 }
        precondition(chat.runningTier(on: .claudeCode) == .fast, "Mechanical status summary must route to Fast")
        precondition(chat.claudeCode.modelOverride == "haiku", "Expected haiku, got \(chat.claudeCode.modelOverride ?? "nil")")
        precondition(chat.deliveryStatus?.contains("Smart routing:") == true, chat.deliveryStatus ?? "")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }

        // Turn 3 (complex debugging): cleanly restores Deep (`opus`) after prior Fast turn cleared.
        chat.submitRemote("Debug the race condition in the recovery loop", mode: .queue)
        try await waitForJournalTest { claude.requests.count == 3 }
        precondition(chat.runningTier(on: .claudeCode) == .deep, "Complex turn after Fast turn must restore Deep")
        precondition(chat.claudeCode.modelOverride == "opus", "Expected opus restored, got \(chat.claudeCode.modelOverride ?? "nil")")
        claude.sink?(.done)
        try await waitForJournalTest { !chat.isStreaming }
    }
}
