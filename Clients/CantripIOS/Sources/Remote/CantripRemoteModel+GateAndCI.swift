import Foundation

extension CantripRemoteModel {
    func fixGitHubItem(itemID: String, sessionID: String? = nil) async throws -> CantripGitHubAutoHealFixResult {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac.")
        }
        let result = try await performAuthenticated(allowFallback: false) { api in
            try await api.githubBuildFix(itemID: itemID, sessionID: sessionID)
        }
        await refresh()
        return result
    }

    func dismissGitHubItem(itemID: String) async throws -> CantripGitHubAutoHealSnapshot {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac.")
        }
        return try await performAuthenticated(allowFallback: false) { api in
            try await api.githubBuildDismiss(itemID: itemID)
        }
    }

    func setGitHubAutoQueuePR(_ enabled: Bool) async throws -> CantripGitHubAutoHealSnapshot {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac.")
        }
        return try await performAuthenticated(allowFallback: false) { api in
            try await api.setGitHubAutoQueuePR(enabled)
        }
    }

    func updateMainTabGate(
        sessionID: String,
        hasEnabledKey: Bool,
        enabled: Bool?,
        hasAutoFixKey: Bool,
        autoFix: Bool?
    ) async throws -> CantripRemoteSession {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac.")
        }
        let updated = try await performAuthenticated(allowFallback: false) { api in
            try await api.updateMainTabGate(
                sessionID: sessionID,
                hasEnabledKey: hasEnabledKey,
                enabled: enabled,
                hasAutoFixKey: hasAutoFixKey,
                autoFix: autoFix
            )
        }
        if let idx = sessions.firstIndex(where: { $0.id == updated.id }) {
            sessions[idx].mainTabGate = updated.mainTabGate
            sessions[idx].supportsMainTabGate = updated.supportsMainTabGate
        }
        if selectedSession?.id == updated.id {
            selectedSession?.mainTabGate = updated.mainTabGate
            selectedSession?.supportsMainTabGate = updated.supportsMainTabGate
        }
        return updated
    }

    func runMainTabGate(sessionID: String) async throws -> CantripMainTabGateSnapshot {
        guard isConfigured else {
            throw CantripRemoteError.transport("Configure Cantrip Remote in Settings and connect to your Mac.")
        }
        let gate = try await performAuthenticated(allowFallback: false) { api in
            try await api.runMainTabGate(sessionID: sessionID)
        }
        if let idx = sessions.firstIndex(where: { $0.id == sessionID }) {
            sessions[idx].mainTabGate = gate
        }
        if selectedSession?.id == sessionID {
            selectedSession?.mainTabGate = gate
        }
        return gate
    }
}
