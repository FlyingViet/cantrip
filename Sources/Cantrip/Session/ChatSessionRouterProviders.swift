import Foundation

extension ChatSession {
    /// The tool-free router for this tab (Auto routing, queue plans, Done when checks): its own
    /// backend's fast tier first, then the usage-limit fallback order, so a backend at its quota
    /// doesn't fail every check. Backends the limit tracker blocks go last; Private Local and other
    /// tabs that may not fail over to the cloud keep their own router only.
    var routerProvider: MessageRouter.Provider {
        routerProvider(tier: .fast)
    }

    /// Standard-tier tool-free router (e.g. Sonnet / GPT-5.6 / Gemini Neon) used to escalate a
    /// Done-when check once when the fast tier fails, contradicts itself, or lacks confidence,
    /// before falling back to a local model. Private Local keeps its own local router only.
    var standardRouterProvider: MessageRouter.Provider {
        routerProvider(tier: .standard)
    }

    func routerProvider(tier: ModelTier) -> MessageRouter.Provider {
        let kind = runningBackendKind ?? effectiveBackendKind
        let primary = routerProvider(for: kind, auxiliary: true, tier: tier)
        guard allowsCloudFailover else { return primary.provider }
        var kinds: [BackendKind] = [kind]
        for entry in fallbackChain {
            if let next = entry.kind, !kinds.contains(next) { kinds.append(next) }
        }
        var available: [MessageRouter.Provider] = []
        var blocked: [MessageRouter.Provider] = []
        var seen = Set<String>()
        let tracker = BackendLimitTracker.shared
        for (index, next) in kinds.enumerated() {
            let candidate = index == 0 ? primary : routerProvider(for: next, auxiliary: false, tier: tier)
            if case .unavailable = candidate.provider { continue }
            guard seen.insert(candidate.provider.label).inserted else { continue }
            if tracker.routingBlock(candidate.backend) != nil {
                blocked.append(candidate.provider)
            } else {
                available.append(candidate.provider)
            }
        }
        let ordered = available + blocked
        switch ordered.count {
        case 0: return primary.provider
        case 1: return ordered[0]
        default: return .chain(ordered)
        }
    }

    /// One backend's tool-free router on `tier` (defaulting to `.fast`), and the backend that
    /// actually answers (Antigravity when `auxiliary` and the user routes every tab through Gemini).
    func routerProvider(for kind: BackendKind, auxiliary: Bool, tier: ModelTier = .fast) -> (backend: BackendKind, provider: MessageRouter.Provider) {
        if kind == .localModel {
            return (kind, .local(baseURL: settings.localBaseURL, model: settings.localModel, apiKey: settings.localAPIKey))
        }
        let effortOverride = tier == .standard ? "low" : ""
        // Gemini routes an Antigravity tab's own messages; other backends' messages go to
        // Google only when the user opts in (agyAuxiliaryRouting) or lists Antigravity as a backup.
        if kind == .antigravity || (auxiliary && settings.agyAuxiliaryRouting),
           let agyCommand = AntigravityBackend.resolveExecutable(customPath: settings.agyPath) {
            let resolved = settings.resolveTier(tier, on: .antigravity, effort: effortOverride).model
            let fallbackModel = tier == .fast
                ? AntigravityTaskTier.smallModel(available: settings.agyAvailableModels)
                : AntigravityTaskTier.argonModel(available: settings.agyAvailableModels, effort: "medium")
            return (.antigravity, .antigravity(
                command: agyCommand,
                model: resolved.isEmpty ? fallbackModel : resolved
            ))
        }
        switch kind {
        case .copilot:
            let resolved = settings.resolveTier(tier, on: .copilot, effort: effortOverride)
            let fallback = tier == .fast ? MessageRouter.copilotModel : "claude-sonnet-5.5"
            return (kind, .copilot(command: ToolLocator.shared.copilotCommand(configured: settings.copilotPath),
                                   model: resolved.model.isEmpty ? fallback : resolved.model, effort: resolved.effort))
        case .claudeCode:
            let resolved = settings.resolveTier(tier, on: .claudeCode, effort: effortOverride)
            let fallback = tier == .fast ? MessageRouter.claudeModel : "sonnet"
            return (kind, .claude(command: settings.claudePath.isEmpty ? "claude" : settings.claudePath,
                                  model: resolved.model.isEmpty ? fallback : resolved.model, effort: resolved.effort))
        case .localModel:
            return (kind, .local(baseURL: settings.localBaseURL, model: settings.localModel, apiKey: settings.localAPIKey))
        case .codex, .copilotRemote, .antigravity, .acp:
            return (kind, .unavailable("this backend does not expose isolated tool-free routing; use a manual override."))
        }
    }
}
