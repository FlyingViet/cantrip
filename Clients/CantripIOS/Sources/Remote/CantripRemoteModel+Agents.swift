import Combine
import Foundation

@MainActor
extension CantripRemoteModel {
    /// Currently selected Specialist Agent record when an agent thread is open.
    var selectedAgent: CantripSpecialistAgent? {
        guard let id = selectedAgentID ?? selectedSession?.specialistAgentID else { return nil }
        return agents.first(where: { $0.id == id })
    }

    var isSpecialistAgentSelected: Bool {
        selectedAgentID != nil && selectedSessionID == selectedAgentID
    }

    /// Refreshes both Specialist Agents and the Shared Rule Library from the paired Mac.
    func refreshAgentsAndRules(silent: Bool = true) async {
        guard isConfigured else { return }
        if !silent { isLoadingAgents = true }
        defer { if !silent { isLoadingAgents = false } }
        do {
            async let agentsResp = performHistoryRead { try await $0.agentsList() }
            async let rulesResp = performHistoryRead { try await $0.sharedRulesList() }
            let (a, r) = try await (agentsResp, rulesResp)
            supportsSpecialistAgents = true
            agentsRevision = a.revision
            rulesRevision = r.revision
            if agents != a.agents { agents = a.agents }
            if sharedRules != r.rules { sharedRules = r.rules }
            if let sessions = a.sessions { agentSessions = sessions.mapValues(\.listingSummary) }
            if let servers = a.availableMCPServers { availableAgentMCPServers = servers }
            agentsError = nil
        } catch CantripRemoteError.http(404, _) {
            supportsSpecialistAgents = false
        } catch is CancellationError {
            return
        } catch {
            if !silent { agentsError = error.localizedDescription }
        }
    }

    /// Loads detailed profile, resolved rules, owned Spaces, Tasks, and Comms for one Specialist Agent.
    func loadAgentDetail(id: String) async -> CantripAgentDetailResponse? {
        guard isConfigured else { return nil }
        do {
            let detail = try await performHistoryRead { try await $0.agentDetail(id: id) }
            agentDetails[id] = detail
            replaceAgent(detail.agent)
            if let session = detail.session { agentSessions[id] = session.listingSummary }
            if let servers = detail.availableMCPServers { availableAgentMCPServers = servers }
            return detail
        } catch {
            agentsError = error.localizedDescription
            return nil
        }
    }

    /// Opens a Specialist Agent's isolated conversation thread (in Familiar, Cantrip iOS, or macOS).
    func selectAgent(id: String) async {
        selectedAgentID = id
        isHomeSelected = false
        isFamiliarSelected = false
        unlistedSessionID = id
        await selectSession(id)
        _ = await loadAgentDetail(id: id)
    }

    /// Instant selection helper used by macOS sidebar / drawer before async reload completes.
    func showAgent(_ id: String) -> CantripSelectionLoad? {
        selectedAgentID = id
        isHomeSelected = false
        isFamiliarSelected = false
        unlistedSessionID = id
        return showSession(id)
    }

    @discardableResult
    func createAgent(_ draft: CantripAgentDraft) async throws -> CantripSpecialistAgent {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.createAgent(draft)
        }
        supportsSpecialistAgents = true
        agentDetails[response.agent.id] = response
        replaceAgent(response.agent)
        if let session = response.session { agentSessions[response.agent.id] = session.listingSummary }
        if let rev = response.agentsRevision { agentsRevision = rev }
        await refreshAgentsAndRules(silent: true)
        return response.agent
    }

    @discardableResult
    func updateAgent(id: String, patch: CantripAgentPatchBody) async throws -> CantripSpecialistAgent {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.updateAgent(id: id, patch: patch)
        }
        agentDetails[id] = response
        replaceAgent(response.agent)
        if let rev = response.agentsRevision { agentsRevision = rev }
        await refreshAgentsAndRules(silent: true)
        return response.agent
    }

    func deleteAgent(id: String) async throws {
        try await performAuthenticated(allowFallback: false) { api in
            try await api.deleteAgent(id: id)
        }
        agents.removeAll { $0.id == id }
        agentSessions[id] = nil
        agentDetails[id] = nil
        if selectedAgentID == id { selectedAgentID = nil }
        await refreshAgentsAndRules(silent: true)
    }

    @discardableResult
    func promoteCustomRule(
        agentID: String,
        customRuleID: String,
        autoAttachToNewAgents: Bool = false
    ) async throws -> CantripRulePromoteResponse {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.promoteCustomRule(
                agentID: agentID,
                customRuleID: customRuleID,
                autoAttachToNewAgents: autoAttachToNewAgents
            )
        }
        sharedRules = response.rules
        agentDetails[agentID] = response.agent
        replaceAgent(response.agent.agent)
        if let rev = response.rulesRevision { rulesRevision = rev }
        if let rev = response.agentsRevision { agentsRevision = rev }
        return response
    }

    func draftAgent(
        prompt: String,
        currentDraft: CantripAgentDraft?,
        history: [CantripAgentDraftTurn]
    ) async throws -> CantripAgentDraftResponse {
        try await performAuthenticated(allowFallback: false) { api in
            try await api.draftAgent(prompt: prompt, currentDraft: currentDraft, history: history)
        }
    }

    @discardableResult
    func createSharedRule(_ payload: CantripRuleUpsertBody) async throws -> CantripSharedRule? {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.createSharedRule(payload)
        }
        sharedRules = response.rules
        rulesRevision = response.revision
        await refreshAgentsAndRules(silent: true)
        return response.rule
    }

    @discardableResult
    func updateSharedRule(id: String, payload: CantripRuleUpsertBody) async throws -> CantripSharedRule? {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.updateSharedRule(id: id, payload: payload)
        }
        sharedRules = response.rules
        rulesRevision = response.revision
        await refreshAgentsAndRules(silent: true)
        return response.rule
    }

    @discardableResult
    func deleteSharedRule(id: String) async throws -> Int {
        let response = try await performAuthenticated(allowFallback: false) { api in
            try await api.deleteSharedRule(id: id)
        }
        sharedRules = response.rules
        rulesRevision = response.revision
        await refreshAgentsAndRules(silent: true)
        return response.unlinkedAgentCount ?? 0
    }

    func polishSharedRule(
        instruction: String,
        kind: CantripAgentRuleKind?,
        category: String?
    ) async throws -> CantripRulePolishResponse {
        try await performAuthenticated(allowFallback: false) { api in
            try await api.polishSharedRule(instruction: instruction, kind: kind, category: category)
        }
    }

    private func replaceAgent(_ agent: CantripSpecialistAgent) {
        if let idx = agents.firstIndex(where: { $0.id == agent.id }) {
            agents[idx] = agent
        } else {
            agents.append(agent)
        }
    }
}
