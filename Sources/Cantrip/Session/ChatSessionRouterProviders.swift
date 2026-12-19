import Foundation

extension ChatSession {
    /// The tool-free router for this tab (Auto routing, queue plans, Done when checks): its own
    /// backend's fast tier first, then the usage-limit fallback order, so a backend at its quota
    /// doesn't fail every check. Backends the limit tracker blocks go last; Private Local and other
    /// tabs that may not fail over to the cloud keep their own router only.
    var routerProvider: MessageRouter.Provider {
        let kind = runningBackendKind ?? effectiveBackendKind
        let primary = routerProvider(for: kind, auxiliary: true)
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
            let candidate = index == 0 ? primary : routerProvider(for: next, auxiliary: false)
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

    /// One backend's tool-free router on its fast tier, and the backend that actually answers
    /// (Antigravity when `auxiliary` and the user routes every tab through Gemini Flash).
    func routerProvider(for kind: BackendKind, auxiliary: Bool) -> (backend: BackendKind, provider: MessageRouter.Provider) {
        if kind == .localModel {
            return (kind, .local(baseURL: settings.localBaseURL, model: settings.localModel, apiKey: settings.localAPIKey))
        }
        // Gemini Flash routes an Antigravity tab's own messages; other backends' messages go to
        // Google only when the user opts in (agyAuxiliaryRouting) or lists Antigravity as a backup.
        if kind == .antigravity || (auxiliary && settings.agyAuxiliaryRouting),
           let agyCommand = AntigravityBackend.resolveExecutable(customPath: settings.agyPath) {
            let fast = settings.resolveTier(.fast, on: .antigravity).model
            return (.antigravity, .antigravity(
                command: agyCommand,
                model: fast.isEmpty ? AntigravityTaskTier.smallModel(available: settings.agyAvailableModels) : fast
            ))
        }
        switch kind {
        case .copilot:
            let fast = settings.resolveTier(.fast, on: .copilot)
            return (kind, .copilot(command: ToolLocator.shared.copilotCommand(configured: settings.copilotPath),
                                   model: fast.model.isEmpty ? MessageRouter.copilotModel : fast.model, effort: fast.effort))
        case .claudeCode:
            let fast = settings.resolveTier(.fast, on: .claudeCode)
            return (kind, .claude(command: settings.claudePath.isEmpty ? "claude" : settings.claudePath,
                                  model: fast.model.isEmpty ? MessageRouter.claudeModel : fast.model, effort: fast.effort))
        case .localModel:
            return (kind, .local(baseURL: settings.localBaseURL, model: settings.localModel, apiKey: settings.localAPIKey))
        case .codex, .copilotRemote, .antigravity, .acp:
            return (kind, .unavailable("this backend does not expose isolated tool-free routing; use a manual override."))
        }
    }
}
