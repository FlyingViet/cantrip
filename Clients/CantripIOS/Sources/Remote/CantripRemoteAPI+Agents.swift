import Foundation

extension CantripRemoteAPI {
    // MARK: - Specialist Agents

    func agentsList() async throws -> CantripAgentsListResponse {
        try await request(path: "/api/v1/agents")
    }

    func agentDetail(id: String) async throws -> CantripAgentDetailResponse {
        let encoded = try Self.pathComponent(id)
        return try await request(path: "/api/v1/agents/\(encoded)")
    }

    func createAgent(_ draft: CantripAgentDraft) async throws -> CantripAgentDetailResponse {
        let body = try JSONEncoder().encode(draft)
        return try await request(path: "/api/v1/agents", method: "POST", body: body)
    }

    func updateAgent(id: String, patch: CantripAgentPatchBody) async throws -> CantripAgentDetailResponse {
        let encoded = try Self.pathComponent(id)
        let body = try JSONEncoder().encode(patch)
        return try await request(path: "/api/v1/agents/\(encoded)", method: "PATCH", body: body)
    }

    func deleteAgent(id: String) async throws {
        struct DeletedResponse: Decodable { let deleted: Bool }
        let encoded = try Self.pathComponent(id)
        let _: DeletedResponse = try await request(path: "/api/v1/agents/\(encoded)", method: "DELETE")
    }

    func promoteCustomRule(
        agentID: String,
        customRuleID: String,
        autoAttachToNewAgents: Bool = false
    ) async throws -> CantripRulePromoteResponse {
        struct Body: Encodable { let autoAttachToNewAgents: Bool }
        let a = try Self.pathComponent(agentID)
        let r = try Self.pathComponent(customRuleID)
        let body = try JSONEncoder().encode(Body(autoAttachToNewAgents: autoAttachToNewAgents))
        return try await request(path: "/api/v1/agents/\(a)/rules/\(r)/promote", method: "POST", body: body)
    }

    func draftAgent(
        prompt: String,
        currentDraft: CantripAgentDraft?,
        history: [CantripAgentDraftTurn]
    ) async throws -> CantripAgentDraftResponse {
        struct Body: Encodable {
            let prompt: String
            let currentDraft: CantripAgentDraft?
            let history: [CantripAgentDraftTurn]
        }
        let body = try JSONEncoder().encode(Body(prompt: prompt, currentDraft: currentDraft, history: history))
        return try await request(path: "/api/v1/agents/draft", method: "POST", body: body)
    }

    // MARK: - Shared Rule Library

    func sharedRulesList() async throws -> CantripRulesListResponse {
        try await request(path: "/api/v1/rules")
    }

    func createSharedRule(_ payload: CantripRuleUpsertBody) async throws -> CantripRulesListResponse {
        let body = try JSONEncoder().encode(payload)
        return try await request(path: "/api/v1/rules", method: "POST", body: body)
    }

    func updateSharedRule(id: String, payload: CantripRuleUpsertBody) async throws -> CantripRulesListResponse {
        let encoded = try Self.pathComponent(id)
        let body = try JSONEncoder().encode(payload)
        return try await request(path: "/api/v1/rules/\(encoded)", method: "PATCH", body: body)
    }

    func deleteSharedRule(id: String) async throws -> CantripRulesListResponse {
        let encoded = try Self.pathComponent(id)
        return try await request(path: "/api/v1/rules/\(encoded)", method: "DELETE")
    }

    func polishSharedRule(
        instruction: String,
        kind: CantripAgentRuleKind?,
        category: String?
    ) async throws -> CantripRulePolishResponse {
        struct Body: Encodable {
            let instruction: String
            let kind: CantripAgentRuleKind?
            let category: String?
        }
        let body = try JSONEncoder().encode(Body(instruction: instruction, kind: kind, category: category))
        return try await request(path: "/api/v1/rules/polish", method: "POST", body: body)
    }
}
