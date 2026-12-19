import Foundation

/// A Home task's own model and effort (Copilot, Claude Code, Antigravity or Codex, whichever runs
/// Home). `model` can be a tier (fast, standard, deep) that runs each backend's model for it.
/// Tasks without one follow Home's selection.
enum CantripHomeTaskModels {
    /// The model and settings a hidden run uses, and why it fell back to Home's model.
    struct Resolution: Equatable {
        /// Set only when the run's selection differs from Home's.
        let selection: SessionModelSelection?
        /// The model ID the run is recorded with.
        let model: String
        let note: String?
    }

    /// The backend whose models tasks pick from.
    static func backend(_ settings: AppSettings) -> BackendKind {
        settings.tabModelBackend
    }

    /// The `model` values Home's protocol lists: the tiers, then the backend's model IDs. Claude
    /// Code's carry the CLI's name in brackets ("opus (Opus 5.5)"); `model` takes the ID.
    static func protocolModels(_ settings: AppSettings) -> String {
        let tiers = ModelTier.allCases.map(\.rawValue).joined(separator: ", ")
        let claude = backend(settings) == .claudeCode
        let ids = offered(settings).map { id in
            claude ? ClaudeModelNames.name(id, in: settings.claudeModelCatalog).map { "\(id) (\($0))" } ?? id : id
        }
        return "tiers \(tiers); models " + (ids.isEmpty ? "the IDs in the model picker" : ids.joined(separator: ", "))
    }

    /// IDs the model picker offers; empty until the Mac has loaded the backend's catalog.
    static func offered(_ settings: AppSettings) -> [String] {
        if backend(settings) == .claudeCode { return settings.claudeModelCatalog.map(\.id) }
        if backend(settings) == .antigravity { return settings.agyAvailableModels }
        if backend(settings) == .codex { return settings.codexAvailableModels.map(\.id) }
        var ids = settings.copilotModelCatalog.map(\.id)
        for id in settings.copilotAvailableModels where !ids.contains(id) { ids.append(id) }
        return ids
    }

    /// Validates a task block's `model` and `effort`: nil keeps the saved value and "" clears
    /// it. Returns the values to store.
    static func validated(
        model: String?, effort: String?, saved: (model: String?, effort: String?),
        settings: AppSettings
    ) throws -> (model: String?, effort: String?) {
        var trimmedModel = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let tier = trimmedModel.flatMap(ModelTier.init(model:)) { trimmedModel = tier.rawValue }
        let trimmedEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let nextModel = trimmedModel.map { $0.isEmpty ? nil : $0 } ?? saved.model
        let nextEffort = trimmedEffort.map { $0.isEmpty ? nil : $0 } ?? saved.effort
        let offered = offered(settings)
        if let trimmedModel, !trimmedModel.isEmpty, ModelTier(model: trimmedModel) == nil {
            // Claude Code aliases may carry a context suffix, e.g. `fable[1m]`.
            let wellFormed = trimmedModel.count <= 80
                && trimmedModel.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:-]*(\[[0-9a-z]+\])?$"#,
                                      options: .regularExpression) != nil
            guard wellFormed, offered.isEmpty || offered.contains(trimmedModel) else {
                throw CantripHomeError(
                    400, "Unknown model \(trimmedModel). Use a tier (fast, standard, deep) or one the model picker offers: "
                        + offered.joined(separator: ", ") + "."
                )
            }
        }
        if let trimmedEffort, !trimmedEffort.isEmpty {
            // A tier's effort is checked against the model it runs now.
            let target = settings.resolvedModel(backend(settings), chosen: nextModel ?? homeSelection(settings: settings).model)
            let catalog = settings.tabModelCatalog(for: backend(settings))
            let advertised = catalog.info(target)?.reasoningEfforts
            let supported = advertised ?? (backend(settings) == .claudeCode ? [] : settings.copilotEffortChoices)
            let unknown = advertised == nil && supported.isEmpty
                && trimmedEffort.range(of: #"^[a-z_]{1,20}$"#, options: .regularExpression) != nil
            guard unknown || supported.contains(trimmedEffort) else {
                throw CantripHomeError(
                    400, "\(target) doesn't support effort \(trimmedEffort). Use "
                        + (supported.isEmpty ? "\"\"" : supported.joined(separator: ", ") + ", or \"\"")
                        + " for the model's default."
                )
            }
        }
        return (nextModel, nextEffort)
    }

    /// Home's selection, which every task without its own model follows.
    static func homeSelection(settings: AppSettings) -> SessionModelSelection {
        SessionTabMetadata.load(id: ChatSession.cantripHomeID).modelSettings(for: backend(settings))
            ?? settings.tabModelDefaults(for: backend(settings))
    }

    static func resolve(task: CantripHomeTask?, settings: AppSettings) -> Resolution {
        let home = homeSelection(settings: settings)
        let claude = backend(settings) == .claudeCode
        let defaultName: String
        switch backend(settings) {
        case .claudeCode: defaultName = "Claude Code's default model"
        case .antigravity: defaultName = "Antigravity's default model"
        case .codex: defaultName = "Codex's default model"
        case .acp: defaultName = ACPAgentProfileStore.shared.profile(id: nil, defaultID: settings.acpDefaultProfileID)?.name ?? "Default ACP agent"
        default: defaultName = settings.copilotFileDefaultModel ?? "Copilot's default model"
        }
        var homeModel = home.model.isEmpty ? defaultName : home.model
        if let tier = ModelTier(model: home.model) {
            homeModel = settings.tierLabel(settings.resolveTier(tier, on: backend(settings), effort: home.effort))
        }
        guard let task, task.model != nil || task.effort != nil else {
            return .init(selection: nil, model: homeModel, note: nil)
        }
        if settings.backend == .localModel, task.model.flatMap(ModelTier.init(model:)) != nil {
            return .init(selection: nil, model: settings.localModel, note: nil)
        }
        guard AppSettings.tabModelBackends.contains(settings.backend) else {
            return .init(
                selection: nil, model: settings.backend.rawValue,
                note: "Ran with Home's \(settings.backend.rawValue) backend: task models need Copilot, Claude Code or Antigravity."
            )
        }
        // A tier runs the backend's model for it; the run resolves it again as it starts, so a
        // model at its own limit moves to the tier's next one there.
        if let tier = task.model.flatMap(ModelTier.init(model:)) {
            let resolved = settings.resolveTier(tier, on: backend(settings), effort: task.effort ?? "")
            return .init(
                selection: .init(model: tier.rawValue, effort: task.effort ?? "", contextTier: ""),
                model: settings.tierLabel(resolved),
                note: resolved.note.map { "\(tier.label) on \(backend(settings).rawValue): \($0)." }
            )
        }
        let offered = offered(settings)
        // Claude Code can't take a model it doesn't list (a task saved under Copilot, say).
        if let model = task.model, claude || !offered.isEmpty, !offered.contains(model) {
            return .init(
                selection: nil, model: homeModel,
                note: "Ran on Home's model, \(homeModel): \(model) isn't available on this Mac right now."
            )
        }
        let model = task.model ?? home.model
        let info = settings.tabModelCatalog(for: backend(settings)).info(task.model ?? home.model)
        // Home's effort and context window carry over when the task's model supports them.
        var effort = task.effort ?? home.effort
        if let efforts = info?.reasoningEfforts, !effort.isEmpty, !efforts.contains(effort) {
            effort = ""
        }
        var tier = home.contextTier
        if let tiers = info?.contextTiers, !tier.isEmpty, !tiers.contains(tier) { tier = "" }
        return .init(
            selection: .init(model: model, effort: effort, contextTier: tier),
            model: task.model ?? homeModel, note: nil
        )
    }
}
