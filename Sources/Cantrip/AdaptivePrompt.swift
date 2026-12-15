import Foundation

/// A request policy, not a model router. No capability or cache state follows a provider switch.
enum AdaptivePrompt {
    static let preference = "adaptivePromptConstruction"
    static let settingLabel = "Adaptive Prompts (experimental)"
    static let settingHelp = "Adapts context to the selected model for eligible requests on this Mac, including requests from paired clients."

    enum Style: String, Codable, Sendable {
        case baseline, stable, concise, guided, local
    }

    enum Job: String, Codable, Sendable {
        case question, recall, project, handoff, structured, attachment, command

        static func isHandoff(_ user: String) -> Bool {
            user.hasPrefix(CantripHomeHandoffBrief.homeHeader) || user.hasPrefix(CantripHomeHandoffBrief.familiarHeader)
                || user.hasPrefix(CantripHomeHandoffBrief.backgroundHeader)
        }

        static func classify(_ request: BackendRequest, project: Bool, automated: Bool) -> Self {
            let user = request.userMessage
            if user.hasPrefix("/") { return .command }
            if request.prompt.contains("(Attached image:") || request.prompt.contains("(Context: screenshots of")
                || request.prompt.contains("(Attached file:") { return .attachment }
            if user.contains("```") || user.range(of: #"\b(json|xml|csv|yaml|schema|verbatim(?! \(for intent;)|exact format)\b"#,
                                                  options: [.regularExpression, .caseInsensitive]) != nil { return .structured }
            if isHandoff(user) { return .handoff }
            if automated { return .structured }
            if ConversationContextBuilder.explicitlyRequestsFullHistory(user)
                || (!request.previousTurns.isEmpty && (ConversationContextBuilder.terms(from: user).count < 3
                    || user.range(of: #"\b(remember|previous|earlier|before|same|that|those|these|it|again|continue|recall|last time|first|second|third|other one|latter|former)\b"#,
                                  options: [.regularExpression, .caseInsensitive]) != nil)) { return .recall }
            if project, user.range(of: #"^(explain|what|when|why|where|how|is |are |have |can we )|\b(skip check|no tests|do not run|read.only)\b"#,
                                   options: [.regularExpression, .caseInsensitive]) == nil { return .project }
            return .question
        }
    }

    enum Reason: String, Codable, Sendable {
        case disabled, unknown, exactContext, standalone, measuredTools, mixedEvidence, cachedPrefix, localBudget, restricted

        var label: String {
            switch self {
            case .disabled: "Baseline selected"
            case .unknown: "Uncalibrated model or effort"
            case .exactContext: "Preserve full context for recall, attachments or exact format"
            case .standalone: "Standalone handoff with explicit acceptance criteria"
            case .measuredTools: "Verified tool and recall tasks on this model and effort"
            case .mixedEvidence: "Keep explicit steps after observed boundary misses"
            case .cachedPrefix: "Observed cache reuse; keep stable sections in order"
            case .localBudget: "Local context limit; reserve room for output and tools"
            case .restricted: "Restricted route; do not change context"
            }
        }
    }

    struct Route: Equatable {
        let backend: BackendKind
        let model: String
        var effort = ""
        var window: Int?
        var outputLimit: Int?
        var tools = false
        var restricted = false
        var boundedLocal = false
    }

    struct Observation {
        var route: Route
        var reuse: Double?
        var contextLimit: Int?
    }

    struct Choice: Codable, Equatable, Sendable {
        let style: Style
        let reason: Reason
        let job: Job
        var budget: Int?
        var stablePrefix = false
    }

    static func select(_ route: Route, job: Job, enabled: Bool, previous: Observation? = nil) -> Choice {
        func unchanged(_ reason: Reason) -> Choice { Choice(style: .baseline, reason: reason, job: job) }
        guard enabled else { return unchanged(.disabled) }
        guard !route.restricted || route.boundedLocal else { return unchanged(.restricted) }
        guard job != .recall && job != .command && job != .attachment
                && (job != .structured || route.boundedLocal) else {
            return unchanged(.exactContext)
        }
        let prior = previous?.route == route ? previous : nil
        let limit = [route.window, prior?.contextLimit].compactMap { $0 }.filter { $0 > 0 }.min()
        let budget = limit.map { max(0, $0 - max(HomeLocalProfile.outputReserveTokens, route.outputLimit ?? 0)) }
        let stable = (prior?.reuse ?? 0) >= 0.8
        if route.backend == .localModel, let budget, budget > 0 {
            return Choice(style: .local, reason: .localBudget, job: job, budget: budget)
        }
        if let budget, budget < HomeLocalProfile.outputReserveTokens { return unchanged(.exactContext) }
        guard !route.model.isEmpty, route.tools else { return unchanged(.unknown) }
        // Only the exact tested transport and effort qualify for benchmark-derived changes.
        // Neither experiment established image or protocol fidelity; those jobs bypass this policy.
        let coding = job == .project || job == .handoff
        if coding, route.backend == .claudeCode, route.model == "claude-sonnet-5-5", route.effort == "medium" {
            return Choice(style: .concise, reason: job == .handoff ? .standalone : .measuredTools,
                          job: job, budget: budget, stablePrefix: stable)
        }
        if coding, route.backend == .codex, route.model == "gpt-6-luna", route.effort == "medium" {
            return Choice(style: .guided, reason: .mixedEvidence, job: job, budget: budget, stablePrefix: stable)
        }
        if route.backend == .copilot, stable,
           ["gemini-4-neon", "gpt-6.3-astra", "claude-sonnet-5.5"].contains(route.model) {
            return Choice(style: .stable, reason: .cachedPrefix, job: job, budget: budget, stablePrefix: true)
        }
        return unchanged(.unknown)
    }

    struct Materials {
        var memory = MemoryStore.Prepared()
        var specialistCharacters: Int?
        var retrievedSources = Set<String>()
        var homeContext: HomeTurnContext?
    }

    struct Built {
        var request: BackendRequest
        var memoryCharacters: Int?
        var retrievedCharacters: Int?
        var handoffCharacters: Int?
        var changedCharacters: Int
    }

    private static func catalog(_ labels: [MemoryStore.NoteLabel], query: String, sources: Set<String>,
                                choice: Choice) -> String {
        let terms = Set(HomeFTS5Retrieval.filteredTerms(query: query).map(\.word))
        let ordered = choice.stablePrefix ? labels.sorted { $0.name < $1.name } : labels
        return ordered.map { note in
            // Keep names, stale markers and all matched excerpts. Never infer boundaries by splitting
            // a note title (it may contain punctuation, Markdown or another note's name).
            let title = note.title
            let keep = title.contains("/") || title.contains("`") || title.contains(where: \.isNumber)
                || (!choice.stablePrefix && (sources.contains(note.name) || !terms.isDisjoint(
                    with: ConversationContextBuilder.terms(from: note.name + " " + title))))
            return note.label(includeTitle: keep)
        }.joined(separator: ", ")
    }

    static func build(_ input: BackendRequest, materials: Materials, choice: Choice) -> Built {
        var text = input.prompt
        let memory = materials.memory
        var memoryCount: Int?
        var retrieved: Int?
        let adaptive = choice.style != .baseline
        if memory.retrievedCharacters > 0 { retrieved = memory.retrievedCharacters }
        if !memory.text.isEmpty, let block = text.range(of: memory.text, options: [.backwards, .literal]),
           !input.userMessage.contains(memory.text) {
            memoryCount = memory.text.count
            retrieved = memory.retrievedCharacters
            if adaptive && !memory.labels.isEmpty {
                let index = MemoryStore.index(memory.labels)
                let marker = "NOTES — procedures that worked; read relevant ones BEFORE acting: "
                if let range = text.range(of: marker + index + "\n\nSESSIONS —", options: .literal, range: block) {
                    let compact = catalog(memory.labels, query: input.userMessage, sources: materials.retrievedSources,
                                          choice: choice)
                    if compact.count <= index.count {
                        text.replaceSubrange(range, with: marker + compact + "\n\nSESSIONS —")
                        memoryCount = memory.text.count - index.count + compact.count
                    }
                }
            }
        }
        var handoff: Int?
        if Job.isHandoff(input.userMessage) {
            let brief = input.userMessage
            handoff = brief.count
                if adaptive, choice.job == .handoff, choice.style != .local, text.utf8.starts(with: brief.utf8) {
                let reduced = compactHandoff(brief, guided: choice.style == .guided)
                text = reduced + text.dropFirst(brief.count)
                handoff = reduced.count
            }
        }
        if choice.style == .guided && choice.job == .project && !input.userMessage.contains("Done when:")
            && !MainTabGateEngine.isAutoFixPrompt(input.userMessage)
            && !input.userMessage.hasPrefix(CantripHomeDoneWhen.sendBackPrefix) {
            let guide = "\n\nCheck the requested behavior and one boundary (e.g. empty input). Report evidence or the remaining blocker."
            if memory.text.isEmpty {
                text += guide
            } else if let start = text.range(of: "\n\n(Persistent memory —", options: .backwards),
                      text.distance(from: text.startIndex, to: start.lowerBound) >= input.userMessage.count {
                text.insert(contentsOf: guide, at: start.lowerBound)
            }
        }
        var result = BackendRequest(prompt: text, userMessage: input.userMessage, previousTurns: input.previousTurns,
                                    replay: input.replay)
        result.compactReplay = choice.style == .local
            || ((choice.style == .concise || choice.style == .stable) && choice.job == .project)
        return Built(request: result, memoryCharacters: memoryCount, retrievedCharacters: retrieved,
                     handoffCharacters: handoff, changedCharacters: input.prompt.count - text.count)
    }

    /// Only simplify the host's standalone envelope. Never summarize verbatim user text, dependency
    /// labels, incident warnings, constraints, specialist output rules or the Done when section.
    static func compactHandoff(_ brief: String, guided: Bool) -> String {
        let header = CantripHomeHandoffBrief.homeIntroduction(agent: false)
        let closing = CantripHomeHandoffBrief.homeClosing
        guard brief.hasPrefix(header + "\n\nGoal: "), brief.hasSuffix("\n\n" + closing),
              CantripHomeDoneWhen.criteria(in: brief) != nil else { return brief }
        var sections = brief.components(separatedBy: "\n\n")
        sections[0] = "(Handed off by Cantrip Home. Standalone; no inherited chat.)"
        for i in sections.indices where sections[i].hasPrefix("Context:\n- ") {
            guard i < (sections.firstIndex(where: { $0.hasPrefix("Done when:") }) ?? 0) else { continue }
            let items = sections[i].components(separatedBy: "\n")
            guard items.dropFirst().allSatisfy({ $0.hasPrefix("- ") }) else { continue }
            var seen = Set<Data>()
            sections[i] = items.filter { seen.insert(Data($0.utf8)).inserted }.joined(separator: "\n")
        }
        sections[sections.count - 1] = guided
            ? "Check each criterion, including a boundary. End with 1–2 sentences for Home: outcome, proof or blocker."
            : "End with the outcome and proof or blocker in 1–2 sentences for Home."
        return sections.joined(separator: "\n\n")
    }
}
