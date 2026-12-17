import Foundation

extension RemoteControlServer {
    private static func agentEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func agentDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - /api/v1/agents

    @MainActor
    func handleAgents(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let store = SpecialistAgentStore.shared
        let rulesStore = SharedRuleLibrary.shared
        let path = request.path
        let parts = path.split(separator: "?")[0].split(separator: "/").dropFirst(3).map(String.init)

        if parts == ["bots"] {
            guard request.method == "POST" else { return sendError(405, "method not allowed", on: connection) }
            guard AppSettings.shared.cantripHomeEnabled else {
                return sendError(409, "Enable Home on the Mac before creating a bot.", on: connection)
            }
            handleCreateAgent(request, store: store, rulesStore: rulesStore, on: connection, bot: true)
            return
        }
        // POST /api/v1/agents/draft
        if parts == ["draft"] {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            handleAgentDraft(request, store: store, rulesStore: rulesStore, on: connection)
            return
        }

        // Collection: /api/v1/agents
        if parts.isEmpty {
            switch request.method {
            case "GET":
                let payload = agentsListPayload(store: store, rulesStore: rulesStore, on: connection)
                sendJSON(payload, on: connection)
            case "POST":
                handleCreateAgent(request, store: store, rulesStore: rulesStore, on: connection)
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard let agentID = UUID(uuidString: parts[0]) else {
            sendError(404, "agent not found", on: connection)
            return
        }
        if parts.count == 2, parts[1] == "bot" {
            handleBotControls(agentID, request: request, on: connection)
            return
        }

        // POST /api/v1/agents/<id>/rules/<customRuleID>/promote
        if parts.count == 4, parts[1] == "rules", parts[3] == "promote",
           let customRuleID = UUID(uuidString: parts[2]) {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            let autoAttach = (request.json?["autoAttachToNewAgents"] as? Bool) ?? false
            do {
                let promoted = try store.promoteCustomRule(
                    agentID: agentID,
                    customRuleID: customRuleID,
                    autoAttachToNewAgents: autoAttach
                )
                var body: [String: Any] = [
                    "rule": ruleJSON(promoted.rule, agents: store.agents),
                    "agent": agentDetailJSON(promoted.agent, store: store, on: connection),
                    "rules": rulesStore.rules.map { ruleJSON($0, agents: store.agents) },
                    "rulesRevision": rulesStore.revision.uuidString,
                    "agentsRevision": store.revision.uuidString,
                ]
                if let session = manager?.agentSessions[promoted.agent.id] {
                    body["session"] = snapshot(session, includeMessages: false, on: connection)
                }
                sendJSON(body, status: 201, on: connection)
            } catch let error as SpecialistAgentError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch let error as SharedRuleLibraryError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(500, "Could not promote custom rule: \(error.localizedDescription)", on: connection)
            }
            return
        }

        // POST /api/v1/agents/<id>/consult
        if parts.count == 2, parts[1] == "consult" {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            guard let manager else {
                sendError(503, "session manager unavailable", on: connection)
                return
            }
            guard let json = request.json,
                  let question = json["question"] as? String else {
                sendError(400, "Provide a question string.", on: connection)
                return
            }
            let fromID = (json["fromAgentID"] as? String).flatMap(UUID.init(uuidString:))
            let hopDepth = (json["hopDepth"] as? Int) ?? 0
            do {
                let ask = try manager.tabAsks.ask(
                    agentID.uuidString,
                    question: question,
                    from: fromID,
                    steer: false,
                    hopDepth: hopDepth
                )
                sendJSON(ask.snapshot, status: 202, on: connection)
            } catch {
                sendError(403, error.localizedDescription, on: connection)
            }
            return
        }

        guard parts.count == 1 else {
            sendError(404, "not found", on: connection)
            return
        }

        // Item: /api/v1/agents/<id>
        switch request.method {
        case "GET":
            guard let agent = store.agent(id: agentID) else {
                sendError(404, "agent not found", on: connection)
                return
            }
            sendJSON(agentDetailJSON(agent, store: store, on: connection), on: connection)
        case "PATCH":
            handleUpdateAgent(agentID: agentID, request: request, store: store, on: connection)
        case "DELETE":
            do {
                try store.delete(id: agentID)
                HomeSpaces.shared.syncOwner(agentID: agentID, spaceIDs: [])
                CantripHomeStore.shared.syncOwner(agentID: agentID, taskIDs: [])
                manager?.removeAgentSession(id: agentID)
                sendJSON([
                    "deleted": true,
                    "agentsRevision": store.revision.uuidString,
                ], on: connection)
            } catch let error as SpecialistAgentError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(500, "Could not delete agent: \(error.localizedDescription)", on: connection)
            }
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    // MARK: - /api/v1/rules

    @MainActor
    func handleRules(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let store = SpecialistAgentStore.shared
        let rulesStore = SharedRuleLibrary.shared
        let parts = request.path.split(separator: "?")[0].split(separator: "/").dropFirst(3).map(String.init)

        // POST /api/v1/rules/polish
        if parts == ["polish"] {
            guard request.method == "POST" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            handleRulePolish(request, on: connection)
            return
        }

        // Collection: /api/v1/rules
        if parts.isEmpty {
            switch request.method {
            case "GET":
                sendJSON(rulesListPayload(rulesStore: rulesStore, agents: store.agents), on: connection)
            case "POST":
                handleCreateRule(request, store: store, rulesStore: rulesStore, on: connection)
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard parts.count == 1, let ruleID = UUID(uuidString: parts[0]) else {
            sendError(404, "rule not found", on: connection)
            return
        }

        switch request.method {
        case "PATCH":
            handleUpdateRule(ruleID: ruleID, request: request, store: store, rulesStore: rulesStore, on: connection)
        case "DELETE":
            do {
                let unlinked = try rulesStore.delete(id: ruleID, agentStore: store)
                var body = rulesListPayload(rulesStore: rulesStore, agents: store.agents)
                body["deleted"] = true
                body["unlinkedAgentCount"] = unlinked
                body["agentsRevision"] = store.revision.uuidString
                sendJSON(body, on: connection)
            } catch let error as SharedRuleLibraryError {
                sendError(error.status, error.localizedDescription, on: connection)
            } catch {
                sendError(500, "Could not delete shared rule: \(error.localizedDescription)", on: connection)
            }
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    // MARK: - Agent Handlers

    private struct CreateAgentRequest: Decodable {
        var name: String
        var subtitle: String?
        var icon: String?
        var accent: String?
        var mascotID: String?
        var expertise: String?
        var sharedRuleLinks: [AgentRuleLink]?
        var customRules: [AgentCustomRule]?
        var allowedMCPServers: [String]?
        var connectPermissions: [String: String]?
        var ownedSpaceIDs: [UUID]?
        var ownedTaskIDs: [UUID]?
        var collaborateWithAgents: Bool?
        var allowedCollaborators: [UUID]?
        var showInCantrip: Bool?
        var canAccessCodingProjects: Bool?
        var modelTier: String?
        var privacyMode: String?
        var notificationTarget: AgentNotificationTarget?
    }

    private struct PatchAgentRequest: Decodable {
        var name: String?
        var subtitle: String?
        var icon: String?
        var accent: String?
        var mascotID: String?
        var expertise: String?
        var sharedRuleLinks: [AgentRuleLink]?
        var customRules: [AgentCustomRule]?
        var allowedMCPServers: [String]?
        var connectPermissions: [String: String]?
        var ownedSpaceIDs: [UUID]?
        var ownedTaskIDs: [UUID]?
        var collaborateWithAgents: Bool?
        var allowedCollaborators: [UUID]?
        var showInCantrip: Bool?
        var canAccessCodingProjects: Bool?
        var modelTier: String?
        var privacyMode: String?
        var notificationTarget: AgentNotificationTarget?
    }

    @MainActor
    private func handleCreateAgent(
        _ request: HTTPRequest,
        store: SpecialistAgentStore,
        rulesStore: SharedRuleLibrary,
        on connection: RemoteRequestConnection,
        bot: Bool = false
    ) {
        guard request.body.count <= 262_144,
              let decoded = try? Self.agentDecoder().decode(CreateAgentRequest.self, from: request.body) else {
            sendError(400, "Provide a valid JSON agent payload with a name.", on: connection)
            return
        }
        do {
            var input = SpecialistAgentCreateInput(
                name: decoded.name,
                subtitle: decoded.subtitle ?? "",
                icon: decoded.icon ?? "sparkles",
                accent: decoded.accent ?? "#4C9DFF",
                mascotID: decoded.mascotID,
                expertise: decoded.expertise ?? "",
                sharedRuleLinks: decoded.sharedRuleLinks,
                customRules: decoded.customRules ?? [],
                allowedMCPServers: decoded.allowedMCPServers ?? [],
                connectPermissions: decoded.connectPermissions,
                ownedSpaceIDs: decoded.ownedSpaceIDs ?? [],
                ownedTaskIDs: decoded.ownedTaskIDs ?? [],
                collaborateWithAgents: decoded.collaborateWithAgents ?? true,
                allowedCollaborators: decoded.allowedCollaborators ?? [],
                showInCantrip: decoded.showInCantrip ?? true,
                canAccessCodingProjects: decoded.canAccessCodingProjects ?? false,
                modelTier: decoded.modelTier ?? "standard",
                privacyMode: decoded.privacyMode ?? "cloudAllowed",
                notificationTarget: decoded.notificationTarget ?? .familiar
            )
            if bot {
                input = SpecialistAgentCreateInput(
                    name: decoded.name, subtitle: decoded.subtitle ?? "", icon: decoded.icon ?? "bubble.left",
                    accent: decoded.accent ?? "#6951C6", mascotID: decoded.mascotID,
                    expertise: decoded.expertise ?? "", sharedRuleLinks: [], showInCantrip: false, isFamiliarBot: true
                )
            }
            let created = try store.create(input)
            store.syncSpaceOwnership(for: created)
            store.syncTaskOwnership(for: created)
            let session = manager?.ensureAgentSession(for: created)
            var response = agentDetailJSON(created, store: store, on: connection)
            if let session {
                response["session"] = snapshot(session, includeMessages: false, on: connection)
            }
            response["agentsRevision"] = store.revision.uuidString
            response["rulesRevision"] = rulesStore.revision.uuidString
            sendJSON(response, status: 201, on: connection)
        } catch let error as SpecialistAgentError {
            sendError(error.status, error.localizedDescription, on: connection)
        } catch let error as CantripHomeError {
            sendError(error.status, error.message, on: connection)
        } catch {
            sendError(500, "Could not save agent: \(error.localizedDescription)", on: connection)
        }
    }

    @MainActor
    private func handleUpdateAgent(
        agentID: UUID,
        request: HTTPRequest,
        store: SpecialistAgentStore,
        on connection: RemoteRequestConnection
    ) {
        guard request.body.count <= 262_144,
              let decoded = try? Self.agentDecoder().decode(PatchAgentRequest.self, from: request.body) else {
            sendError(400, "Provide a valid JSON agent patch.", on: connection)
            return
        }
        do {
            if store.agent(id: agentID)?.isFamiliarBot == true,
               decoded.connectPermissions != nil || decoded.allowedMCPServers != nil || decoded.allowedCollaborators != nil {
                throw CantripHomeError(403, "Use bot settings to change connections or links.")
            }
            let patch = SpecialistAgentPatch(
                name: decoded.name,
                subtitle: decoded.subtitle,
                icon: decoded.icon,
                accent: decoded.accent,
                mascotID: decoded.mascotID,
                expertise: decoded.expertise,
                sharedRuleLinks: decoded.sharedRuleLinks,
                customRules: decoded.customRules,
                allowedMCPServers: decoded.allowedMCPServers,
                connectPermissions: decoded.connectPermissions,
                ownedSpaceIDs: decoded.ownedSpaceIDs,
                ownedTaskIDs: decoded.ownedTaskIDs,
                collaborateWithAgents: decoded.collaborateWithAgents,
                allowedCollaborators: decoded.allowedCollaborators,
                showInCantrip: decoded.showInCantrip,
                canAccessCodingProjects: decoded.canAccessCodingProjects,
                modelTier: decoded.modelTier,
                privacyMode: decoded.privacyMode,
                notificationTarget: decoded.notificationTarget
            )
            let updated = try store.update(id: agentID, patch: patch)
            if updated.isFamiliarBot != true {
                if decoded.ownedSpaceIDs != nil { store.syncSpaceOwnership(for: updated) }
                if decoded.ownedTaskIDs != nil { store.syncTaskOwnership(for: updated) }
            }
            _ = manager?.ensureAgentSession(for: updated)
            var body = agentDetailJSON(updated, store: store, on: connection)
            body["agentsRevision"] = store.revision.uuidString
            sendJSON(body, on: connection)
        } catch let error as SpecialistAgentError {
            sendError(error.status, error.localizedDescription, on: connection)
        } catch let error as CantripHomeError {
            sendError(error.status, error.message, on: connection)
        } catch {
            sendError(500, "Could not update agent: \(error.localizedDescription)", on: connection)
        }
    }

    // MARK: - Rule Handlers

    private struct CreateRuleRequest: Decodable {
        var title: String?
        var instruction: String
        var kind: AgentRuleKind?
        var category: String?
        var enabled: Bool?
        var autoAttachToNewAgents: Bool?
        var guardrailSpec: AgentGuardrailSpec?
        var assignedAgentIDs: [UUID]?
    }

    private struct PatchRuleRequest: Decodable {
        var title: String?
        var instruction: String?
        var kind: AgentRuleKind?
        var category: String?
        var enabled: Bool?
        var autoAttachToNewAgents: Bool?
        var guardrailSpec: AgentGuardrailSpec?
        var clearGuardrailSpec: Bool?
        var assignedAgentIDs: [UUID]?
    }

    @MainActor
    private func handleCreateRule(
        _ request: HTTPRequest,
        store: SpecialistAgentStore,
        rulesStore: SharedRuleLibrary,
        on connection: RemoteRequestConnection
    ) {
        guard request.body.count <= 65_536,
              let decoded = try? Self.agentDecoder().decode(CreateRuleRequest.self, from: request.body) else {
            sendError(400, "Provide a valid JSON rule payload with instruction.", on: connection)
            return
        }
        do {
            let created = try rulesStore.create(
                title: decoded.title,
                instruction: decoded.instruction,
                kind: decoded.kind ?? .guidance,
                category: decoded.category ?? AgentRuleCategory.general.rawValue,
                enabled: decoded.enabled ?? true,
                autoAttachToNewAgents: decoded.autoAttachToNewAgents ?? false,
                guardrailSpec: decoded.guardrailSpec
            )
            if let assigned = decoded.assignedAgentIDs {
                try store.setRuleAssignment(ruleID: created.id, assignedAgentIDs: Set(assigned))
            } else {
                store.refreshRuntimeRegistry()
            }
            var body = rulesListPayload(rulesStore: rulesStore, agents: store.agents)
            body["rule"] = ruleJSON(created, agents: store.agents)
            body["agentsRevision"] = store.revision.uuidString
            sendJSON(body, status: 201, on: connection)
        } catch let error as SharedRuleLibraryError {
            sendError(error.status, error.localizedDescription, on: connection)
        } catch {
            sendError(500, "Could not create shared rule: \(error.localizedDescription)", on: connection)
        }
    }

    @MainActor
    private func handleUpdateRule(
        ruleID: UUID,
        request: HTTPRequest,
        store: SpecialistAgentStore,
        rulesStore: SharedRuleLibrary,
        on connection: RemoteRequestConnection
    ) {
        guard request.body.count <= 65_536,
              let decoded = try? Self.agentDecoder().decode(PatchRuleRequest.self, from: request.body) else {
            sendError(400, "Provide a valid JSON rule patch.", on: connection)
            return
        }
        do {
            let specUpdate: AgentGuardrailSpec??
            if decoded.clearGuardrailSpec == true {
                specUpdate = .some(nil)
            } else if let spec = decoded.guardrailSpec {
                specUpdate = .some(spec)
            } else {
                specUpdate = nil
            }
            let updated = try rulesStore.update(
                id: ruleID,
                title: decoded.title,
                instruction: decoded.instruction,
                kind: decoded.kind,
                category: decoded.category,
                enabled: decoded.enabled,
                autoAttachToNewAgents: decoded.autoAttachToNewAgents,
                guardrailSpec: specUpdate
            )
            if let assigned = decoded.assignedAgentIDs {
                try store.setRuleAssignment(ruleID: ruleID, assignedAgentIDs: Set(assigned))
            } else {
                store.refreshRuntimeRegistry()
            }
            var body = rulesListPayload(rulesStore: rulesStore, agents: store.agents)
            body["rule"] = ruleJSON(updated, agents: store.agents)
            body["agentsRevision"] = store.revision.uuidString
            sendJSON(body, on: connection)
        } catch let error as SharedRuleLibraryError {
            sendError(error.status, error.localizedDescription, on: connection)
        } catch {
            sendError(500, "Could not update shared rule: \(error.localizedDescription)", on: connection)
        }
    }

    // MARK: - AI Draft & Polish Handlers

    private struct DraftAgentRequest: Decodable {
        var prompt: String
        var currentDraft: AgentDraftPayload?
        var history: [AgentDraftEngine.Turn]?
    }

    private struct PolishRuleRequest: Decodable {
        var instruction: String
        var kind: AgentRuleKind?
        var category: String?
    }

    @MainActor
    private func handleAgentDraft(
        _ request: HTTPRequest,
        store: SpecialistAgentStore,
        rulesStore: SharedRuleLibrary,
        on connection: RemoteRequestConnection
    ) {
        guard request.body.count <= 131_072,
              let decoded = try? Self.agentDecoder().decode(DraftAgentRequest.self, from: request.body),
              !decoded.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendError(400, "Provide a non-empty prompt to draft or refine an agent.", on: connection)
            return
        }
        let rules = rulesStore.rules
        let agents = store.agents
        let spaces = HomeSpaces.shared.all.map { HomeSpaces.shared.summary($0) }
        let mcpServers = CantripHomeTaskTools.configuredServers()
        Task { @MainActor in
            let result = await AgentDraftEngine.draftAgent(
                prompt: decoded.prompt,
                currentDraft: decoded.currentDraft,
                history: decoded.history ?? [],
                availableRules: rules,
                availableAgents: agents,
                availableSpaces: spaces,
                availableMCPServers: mcpServers
            )
            self.sendEncoded(on: connection) { try Self.agentEncoder().encode(result) }
        }
    }

    @MainActor
    private func handleRulePolish(
        _ request: HTTPRequest,
        on connection: RemoteRequestConnection
    ) {
        guard request.body.count <= 32_768,
              let decoded = try? Self.agentDecoder().decode(PolishRuleRequest.self, from: request.body),
              !decoded.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            sendError(400, "Provide a non-empty rule instruction to polish.", on: connection)
            return
        }
        Task { @MainActor in
            let result = await AgentDraftEngine.polishRule(
                instruction: decoded.instruction,
                kind: decoded.kind,
                category: decoded.category
            )
            self.sendEncoded(on: connection) { try Self.agentEncoder().encode(result) }
        }
    }

    // MARK: - JSON Serialization Helpers

    @MainActor
    private func agentsListPayload(
        store: SpecialistAgentStore,
        rulesStore: SharedRuleLibrary,
        on connection: RemoteRequestConnection
    ) -> [String: Any] {
        var sessionMap: [String: Any] = [:]
        let agentObjects = store.agents.map { agent -> [String: Any] in
            if let session = manager?.agentSessions[agent.id] {
                sessionMap[agent.id.uuidString] = snapshot(session, includeMessages: false, on: connection)
            }
            return agentSummaryJSON(agent, store: store)
        }
        return [
            "revision": store.revision.uuidString,
            "rulesRevision": rulesStore.revision.uuidString,
            "agents": agentObjects,
            "sessions": sessionMap,
            "availableMCPServers": CantripHomeTaskTools.configuredServers(),
        ]
    }

    @MainActor
    private func agentSummaryJSON(_ agent: SpecialistAgent, store: SpecialistAgentStore) -> [String: Any] {
        let resolved = store.resolvedRules(for: agent)
        var obj = encodeToDict(agent)
        obj["activeRuleCount"] = resolved.filter(\.effectivelyActive).count
        obj["totalRuleCount"] = resolved.count
        obj["resolvedRules"] = encodeToArray(resolved)
        if let session = manager?.agentSessions[agent.id] {
            obj["isStreaming"] = session.isStreaming
            obj["pendingInputCount"] = session.pendingInputs.count
            obj["status"] = session.statusText
        } else {
            obj["isStreaming"] = false
            obj["pendingInputCount"] = 0
        }
        return obj
    }

    @MainActor
    private func agentDetailJSON(
        _ agent: SpecialistAgent,
        store: SpecialistAgentStore,
        on connection: RemoteRequestConnection
    ) -> [String: Any] {
        let resolved = store.resolvedRules(for: agent)
        let comms = store.commsEvents(for: agent.id)
        let ownedSpaces = HomeSpaces.shared.all
            .filter { $0.ownerAgentID == agent.id || agent.ownedSpaceIDs.contains($0.id) }
            .map { HomeSpaces.shared.summary($0) }
        let ownedTasks = CantripHomeStore.shared.tasks
            .filter { $0.ownerAgentID == agent.id || agent.ownedTaskIDs.contains($0.id) }
            .map { task -> [String: Any] in
                [
                    "id": task.id.uuidString,
                    "title": task.title,
                    "schedule": task.schedule.summary,
                    "enabled": task.enabled,
                    "state": task.state.rawValue,
                ]
            }
        var body: [String: Any] = [
            "agent": agentSummaryJSON(agent, store: store),
            "resolvedRules": encodeToArray(resolved),
            "comms": encodeToArray(comms),
            "spaces": encodeToArray(ownedSpaces),
            "tasks": ownedTasks,
            "availableMCPServers": CantripHomeTaskTools.configuredServers(),
        ]
        if let session = manager?.agentSessions[agent.id] {
            body["session"] = snapshot(session, includeMessages: false, on: connection)
        }
        return body
    }

    @MainActor
    private func rulesListPayload(rulesStore: SharedRuleLibrary, agents: [SpecialistAgent]) -> [String: Any] {
        [
            "revision": rulesStore.revision.uuidString,
            "rules": rulesStore.rules.map { ruleJSON($0, agents: agents) },
            "totalAgents": agents.count,
        ]
    }

    private func ruleJSON(_ rule: SharedRule, agents: [SpecialistAgent]) -> [String: Any] {
        var obj = encodeToDict(rule)
        let linked = agents.filter { agent in agent.sharedRuleLinks.contains { $0.ruleID == rule.id } }
        let activeCount = linked.filter { agent in
            rule.enabled && agent.sharedRuleLinks.first(where: { $0.ruleID == rule.id })?.paused == false
        }.count
        obj["linkedAgentIDs"] = linked.map(\.id.uuidString)
        obj["activeAgentCount"] = activeCount
        obj["pausedAgentIDs"] = linked.compactMap { agent -> String? in
            agent.sharedRuleLinks.first(where: { $0.ruleID == rule.id })?.paused == true ? agent.id.uuidString : nil
        }
        return obj
    }

    private func encodeToDict<T: Encodable>(_ value: T) -> [String: Any] {
        guard let data = try? Self.agentEncoder().encode(value),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    private func encodeToArray<T: Encodable>(_ value: T) -> [Any] {
        guard let data = try? Self.agentEncoder().encode(value),
              let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        return array
    }
}
