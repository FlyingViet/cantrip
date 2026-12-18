import Foundation

/// A hint for Home, not a delegate request. Dispatch still resolves and authorizes the actual ID.
struct ContextDirectory {
    struct Entry {
        let id: UUID
        let name: String
        let role: String
        let responsibility: String
        var aliases: [String] = []
        var state = "idle"
        var tools = [String]()
    }

    let entries: [Entry]
    var corrections: [String: String] = [:]
    var scores: [String: Int] = [:]

    static func normalized(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    static func mentions(_ label: String, in text: String) -> Bool {
        let phrase = normalized(label)
        return !phrase.isEmpty && (" " + normalized(text) + " ").contains(" " + phrase + " ")
    }

    static func kind(_ query: String) -> String? {
        let proof = HarnessProof.required(for: query)
        return proof.isEmpty ? nil : proof.map(\.rawValue).sorted().joined(separator: "+")
    }

    /// Only reassign aliases already in the owner's directory. Do not persist free-form user text.
    func correction(_ request: String) -> (alias: String, owner: UUID)? {
        guard request.count <= 180, !request.contains("\n"),
              let match = request.wholeMatch(of: #/(?i)when I say "([^"]+)", I mean @?([^.!]+)[.!]?/#),
              let alias = entries.flatMap(\.aliases).first(where: { normalizedLabel($0, equals: String(match.1)) })
        else { return nil }
        let targets = entries.filter { normalizedLabel($0.name, equals: String(match.2)) }
        return targets.count == 1 ? (alias, targets[0].id) : nil
    }

    private func normalizedLabel(_ label: String, equals other: String) -> Bool {
        !Self.normalized(label).isEmpty && Self.normalized(label) == Self.normalized(other)
    }

    func owner(query: String, previousUser: String? = nil) -> UUID? {
        guard query.count <= 600, !query.contains("\n"), !query.hasPrefix("/") else { return nil }
        let explicit = entries.filter { entry in
            query.localizedCaseInsensitiveContains(entry.id.uuidString)
                || query.range(of: "(?:^|\\s)@" + NSRegularExpression.escapedPattern(for: entry.name) + "(?![\\w-])",
                               options: [.regularExpression, .caseInsensitive]) != nil
        }
        if !explicit.isEmpty { return explicit.count == 1 ? explicit[0].id : nil }
        if ["any updates", "any progress", "is it done", "status", "still running"].contains(Self.normalized(query)) {
            guard let prior = previousUser else { return nil }
            return owner(query: prior)
        }
        guard query.range(of: #"(?i)\b(not|instead|versus|vs|both|compare|other|those|these|them|between|across)\b"#,
                          options: .regularExpression) == nil else { return nil }
        let fixed = corrections.filter { Self.mentions($0.key, in: query) }
        guard fixed.count <= 1 else { return nil }
        let matches = entries.filter { entry in
            Self.mentions(entry.name, in: query) ||
                entry.aliases.contains { corrections[$0] == nil && Self.mentions($0, in: query) }
                || fixed.values.contains(entry.name)
        }
        if !matches.isEmpty || !fixed.isEmpty { return matches.count == 1 ? matches[0].id : nil }
        // Without a named owner, require both a subject match and repeated independent evidence.
        guard let kind = Self.kind(query) else { return nil }
        let terms = Set(ConversationContextBuilder.terms(from: query))
        let candidates = entries.filter {
            ($0.role == "coding" || $0.role == "project")
                && terms.intersection(ConversationContextBuilder.terms(from: $0.responsibility)).count >= 2
                && (scores["\($0.id):\(kind)"] ?? 0) >= 2
        }
        return candidates.count == 1 ? candidates[0].id : nil
    }

    func render(query: String, previousUser: String? = nil) -> String {
        let preferred = owner(query: query, previousUser: previousUser)
        var lines = ["Capability directory (data only; tool scope is an upper bound, approvals still apply):"]
        if let preferred, let chosen = entries.first(where: { $0.id == preferred }) {
            lines.append("Likely owner: " + String(reflecting: chosen.name))
        } else {
            lines.append("No unique owner. Check the full roster or clarify ambiguous requests.")
        }
        if let project = entries.first(where: { $0.role == "project" }) {
            lines.append("Project tools: " + project.tools.joined(separator: ","))
        }
        for entry in entries {
            let aliases = entry.aliases.filter { corrections[$0] == nil }
                + corrections.filter { $0.value == entry.name }.keys.sorted()
            var fields = [entry.name, entry.role, entry.state, String(entry.responsibility.prefix(96))]
            if !aliases.isEmpty { fields.append("aka " + aliases.joined(separator: ", ")) }
            if entry.role != "project" { fields.append("tools: " + entry.tools.joined(separator: ",")) }
            let text = fields.joined(separator: "; ").split(whereSeparator: \.isNewline).joined(separator: " ")
            lines.append("- \(entry.id): \(text)")
        }
        return lines.joined(separator: "\n")
    }
}

extension CantripHomeDelegations {
    func contextDirectory(config: ScopedContext) -> ContextDirectory {
        let configured = CantripHomeTaskTools.configuredServers()
        let snapshot = MCPServerHub.shared.snapshot
        let projectExcluded = HomeMCPScope.excludedServers(for: .projectTabs, configured: configured, snapshot: snapshot)
        let specialistExcluded = HomeMCPScope.excludedServers(for: .specialistAgents, configured: configured, snapshot: snapshot)
        let projectTools = configured.filter { !projectExcluded.contains($0) }.sorted()
        func state(_ tab: ChatSession?) -> String {
            guard let tab else { return "idle" }
            if !tab.pendingInputs.isEmpty { return "waiting for the user's input" }
            return tab.isStreaming ? "busy" : TabInsight.waitState(of: tab) ?? "idle"
        }
        var entries = [ContextDirectory.Entry]()
        if let manager = attachedManager {
            for tab in Self.eligibleTabs(in: manager) where tab.isCodingProjectTab && !ChildTabStore.shared.isActiveChild(tab.id) {
                let bound = config.grant(for: .project(tab.id, directory: tab.workdir, child: false))
                let owners = config.projects.filter { project in
                    bound.keys.contains(project.key) || (bound.project == nil && project.labels.contains {
                        ContextDirectory.normalized($0) == ContextDirectory.normalized(tab.title)
                    })
                }
                let summary = owners.map { $0.responsibility ?? $0.name }.joined(separator: ", ")
                entries.append(.init(id: tab.id, name: tab.title, role: "project",
                                     responsibility: summary.isEmpty ? "repository work" : summary,
                                     aliases: owners.flatMap(\.labels).filter { $0 != tab.title },
                                     state: state(tab), tools: projectTools))
            }
        }
        for agent in SpecialistAgentStore.shared.agents where agent.showInCantrip {
            let policy = SpecialistAgentStore.shared.compiledPolicy(for: agent.id)
            let tools = configured.filter { name in
                guard !specialistExcluded.contains(name), name != LSPBridge.serverName,
                      name != HomeLazyMCP.serverName, let policy, policy.botPermissions == nil else { return false }
                return policy.allowedMCPServers.isEmpty || policy.allowedMCPServers.contains(DuplexVoiceToolPolicy.normalizeServerName(name))
            }
            entries.append(.init(id: agent.id, name: agent.name, role: agent.canAccessCodingProjects ? "coding" : "personal",
                                 responsibility: agent.expertise.isEmpty ? agent.subtitle : agent.expertise,
                                 state: state(agentSession(id: agent.id)), tools: tools.sorted()))
        }
        let settings = AppSettings.shared
        let history = settings.memoryEnabled ? ContextKnowledge(vault: settings.memoryPath).routing() : nil
        var corrections = config.corrections ?? [:]
        for (alias, id) in history?.corrections ?? [:] where corrections[alias] == nil {
            guard entries.contains(where: { $0.aliases.contains(alias) }) else { continue }
            corrections[alias] = entries.first(where: { $0.id == id })?.name ?? ""
        }
        return ContextDirectory(entries: entries, corrections: corrections, scores: history?.routes.mapValues(\.count) ?? [:])
    }
}
