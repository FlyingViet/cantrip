import Foundation

extension CantripRemoteAPI {
    /// Fetches host-owned Cantrip Hooks configuration, pending repo trusts, and recent fire logs.
    func hooks() async throws -> CantripHooksSnapshot {
        try await request(path: "/api/v1/hooks")
    }

    /// Updates Cantrip Hooks (global toggle, per-hook toggle, repo trust approval/revoke, test, or clear logs).
    func updateHooks(body: Data) async throws -> CantripHooksSnapshot {
        try await request(path: "/api/v1/hooks", method: "POST", body: body)
    }
}

@MainActor
extension CantripRemoteModel {
    func hooks() async throws -> CantripHooksSnapshot {
        try await performHistoryRead { try await $0.hooks() }
    }

    func updateHooks(_ payload: [String: Any]) async throws -> CantripHooksSnapshot {
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try await performIndependentWrite { try await $0.updateHooks(body: data) }
    }
}
