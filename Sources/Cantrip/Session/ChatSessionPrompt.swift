import Foundation

@MainActor
extension ChatSession {
    func resolvedPromptRoute(_ backend: Backend) -> AdaptivePrompt.Route {
        let local = privacyRoutedBackend != nil || backend is PrivateLocalBackend || backend is OpenAICompatibleBackend
        let kind: BackendKind = local ? .localModel : runningBackendKind ?? effectiveBackendKind
        let protected = isPrivate || isLocalPrivate || privacyRoutedBackend != nil || cantripHomeShadow != nil
            || !privacyAddedExclusions.servers.isEmpty
            || specialistAgent?.privacyMode == "localOnly" || activeConsolidationRequiresLocalOnly
        if local || kind == .localModel {
            let config = (backend as? PrivateLocalBackend)?.configuration
            let window = config?.contextWindow ?? localModel.contextBudgetTokens.map { $0 + HomeLocalProfile.outputReserveTokens }
            let bounded = !isPrivate && !isLocalPrivate && privacyRoutedBackend != nil && window != nil
            return .init(backend: .localModel, model: config?.model ?? localModel.modelOverride ?? settings.localModel,
                         window: window, restricted: protected, boundedLocal: bounded)
        }
        var model = runModel(for: kind)
        let effort: String
        let tools: Bool
        switch kind {
        case .copilot:
            let cli = backend as? CopilotBackend
            effort = cli?.effortOverride ?? settings.copilotEffort
            tools = cli?.allowToolsOverride ?? (settings.copilotAllowTools || settings.allowActions)
        case .claudeCode:
            model = claudeCode.modelOverride ?? settings.claudeModel
            effort = claudeCode.effortOverride ?? settings.claudeEffort
            tools = !claudeCode.readOnly
        case .codex:
            effort = codex.effortOverride ?? settings.codexEffort
            tools = !codex.readOnly
        default:
            effort = ""
            tools = false
        }
        let info = settings.tabModelCatalog(for: kind).info(model)
        let tier = (backend as? CopilotBackend)?.contextTierOverride ?? settings.copilotContextTier
        let window = kind == .copilot ? (info?.promptTokens(for: tier) ?? info?.contextWindow) : info?.contextWindow
        return .init(backend: kind, model: model, effort: effort, window: window,
                     outputLimit: info?.maxOutputTokens, tools: tools, restricted: protected)
    }

    /// Which conversation Home's messages reach on Claude, and when it may have lost what they said.
    func followClaudeHomeSession() {
        claudeCode.onHomeSession = { [weak self] session in
            DispatchQueue.main.async { self?.homeRepeated.observe(session: session) }
        }
        claudeCode.onHomeContextLoss = { [weak self] in
            DispatchQueue.main.async { self?.homeRepeated.reset(keepingConversation: true) }
        }
    }

    func preparedDispatch(_ input: BackendRequest, route: AdaptivePrompt.Route,
                          materials: AdaptivePrompt.Materials, repeatSections: [HomeRepeatedData.Section]? = nil) -> BackendRequest {
        let job = AdaptivePrompt.Job.classify(input, project: isCodingProjectTab, automated: isCantripHomeRun)
        let choice = AdaptivePrompt.select(route, job: job,
                                           enabled: CantripPaths.defaults.bool(forKey: AdaptivePrompt.preference),
                                           previous: promptObservation)
        var built = AdaptivePrompt.build(input, materials: route.restricted ? .init() : materials, choice: choice)
        let defaults = CantripPaths.defaults
        let homeOptions = isCantripHome && !route.restricted ? PromptEfficiency.HomeOptions(
            transitionReuse: defaults.bool(forKey: HomeRepeatedData.transitionPreference),
            selectiveContext: defaults.bool(forKey: HomeTurnContext.preference),
            toolPreviews: defaults.bool(forKey: ModelToolResult.preference)) : nil
        var changedStyle: Bool?
        var savedCharacters: Int?
        if homeRepeatRoute.map({ $0 != route }) == true || route.restricted || job == .command {
            homeRepeated.reset()
        }
        homeRepeatRoute = route
        if let repeatSections, HomeRepeatedData.backends.contains(route.backend), !route.restricted, job != .command,
           !input.userMessage.contains(HomeRepeatedData.dataMarker) {
            // Compare the rendered sections, not the strategy that produced them.
            changedStyle = homePromptStyle.map { $0 != choice.style }
            if changedStyle == true, !defaults.bool(forKey: HomeRepeatedData.transitionPreference) {
                homeRepeated.reset(keepingConversation: true)
            }
            homePromptStyle = choice.style
            let request = built.request
            let memory = HomeRepeatedData.memory(in: request.prompt, vault: settings.memoryPath)
            let sections = (memory.map { [$0] } ?? []) + repeatSections
            let compacted = homeRepeated.compact(request.prompt, sections: sections)
            savedCharacters = compacted.saved
            if compacted.saved > 0 {
                updatePromptUsage { usage, _ in
                    var metrics = usage.retrieval ?? PromptUsage.RetrievalMetrics()
                    metrics.compactedSavedCharacters += compacted.saved
                    usage.retrieval = metrics
                }
                if let memory, let count = built.memoryCharacters, !compacted.message.contains(memory.text) {
                    built.memoryCharacters = max(0, count - memory.text.count + memory.note.count)
                }
                built.request = BackendRequest(prompt: compacted.message, userMessage: request.userMessage,
                                               previousTurns: request.previousTurns, replay: request.replay,
                                               compactReplay: request.compactReplay,
                                               homeSnapshot: homeRepeated.conversation.map { ($0, request.prompt) })
            }
        }
        built.request.reduceToolResults = route.backend == .localModel && !route.restricted
            && CantripPaths.defaults.bool(forKey: ModelToolResult.preference)
            && (job == .question || job == .project) && ModelToolResult.allowsPreview(input.userMessage)
        promptRoute = route
        let typed: Int?
        if AdaptivePrompt.Job.isHandoff(input.userMessage) || isCantripHomeBackground || MainTabGateEngine.isAutoFixPrompt(input.userMessage)
            || input.userMessage.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) {
            typed = 0
        } else if input.prompt.contains(input.userMessage) {
            typed = input.userMessage.count
        } else {
            typed = nil
        }
        turnProfiler?.promptEfficiency.record(built, route: route, choice: choice,
                                              specialistCharacters: materials.specialistCharacters,
                                              userCharacters: typed, store: .shared, homeOptions: homeOptions,
                                              selectedHomeContext: homeOptions == nil ? nil : materials.homeContext?.isSelected,
                                              homeStyleChanged: changedStyle, homeRepeatedCharactersSaved: savedCharacters,
                                              scopedContext: scopedTurn != nil ? true : nil)
        return built.request
    }
}
