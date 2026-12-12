import Foundation

extension CantripRemoteAPI {
    /// Lists Goals from `/api/v1/home/goals`; returns `nil` when unchanged for `revision`.
    func homeGoals(ifChangedFrom revision: String? = nil) async throws -> CantripGoalsSnapshot? {
        let response: CantripGoalsResponse = try await request(
            path: Self.path("/api/v1/home/goals", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let goals = response.goals else { throw CantripRemoteError.invalidResponse }
        return CantripGoalsSnapshot(goals: goals, revision: response.revision)
    }

    /// Runs a lifecycle action (`pause`, `resume`, `cancel`, `evaluate`, `advance`) on a Goal.
    func goalAction(id: String, action: String, reason: String? = nil) async throws -> CantripGoalsSnapshot {
        guard UUID(uuidString: id) != nil else { throw CantripRemoteError.invalidResponse }
        let body: Data? = try reason.map { try JSONSerialization.data(withJSONObject: ["reason": $0]) }
        let response: CantripGoalsResponse = try await request(
            path: "/api/v1/home/goals/\(id)/\(try Self.pathComponent(action))",
            method: "POST",
            body: body
        )
        guard let goals = response.goals else { throw CantripRemoteError.invalidResponse }
        return CantripGoalsSnapshot(goals: goals, revision: response.revision)
    }

    /// Captures a typed telemetry snapshot for a Goal (`POST /api/v1/home/goals/<id>/telemetry`).
    func captureGoalTelemetry(id: String, milestoneID: String? = nil) async throws -> CantripGoalsSnapshot {
        guard UUID(uuidString: id) != nil else { throw CantripRemoteError.invalidResponse }
        var bodyObj: [String: Any] = [:]
        if let milestoneID, !milestoneID.isEmpty { bodyObj["milestoneID"] = milestoneID }
        let body = bodyObj.isEmpty ? nil : try JSONSerialization.data(withJSONObject: bodyObj)
        let response: CantripGoalsResponse = try await request(
            path: "/api/v1/home/goals/\(id)/telemetry",
            method: "POST",
            body: body
        )
        guard let goals = response.goals else { throw CantripRemoteError.invalidResponse }
        return CantripGoalsSnapshot(goals: goals, revision: response.revision)
    }

    /// Lists pending non-blocking Decisions from `/api/v1/home/decisions`; returns `nil` when unchanged.
    func homeDecisions(ifChangedFrom revision: String? = nil) async throws -> CantripDecisionsSnapshot? {
        let response: CantripDecisionsResponse = try await request(
            path: Self.path("/api/v1/home/decisions", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let decisions = response.decisions else { throw CantripRemoteError.invalidResponse }
        return CantripDecisionsSnapshot(decisions: decisions, revision: response.revision)
    }

    /// Resolves a pending Decision Queue item (`POST /api/v1/home/decisions/<id>/resolve`).
    func resolveDecision(id: String, optionID: String, source: String) async throws -> CantripDecisionsSnapshot {
        guard UUID(uuidString: id) != nil else { throw CantripRemoteError.invalidResponse }
        let body = try JSONSerialization.data(withJSONObject: [
            "optionID": optionID,
            "source": source,
        ])
        let response: CantripDecisionsResponse = try await request(
            path: "/api/v1/home/decisions/\(id)/resolve",
            method: "POST",
            body: body
        )
        guard let decisions = response.decisions else { throw CantripRemoteError.invalidResponse }
        return CantripDecisionsSnapshot(decisions: decisions, revision: response.revision)
    }

    /// Lists active Resource Leases + RAM pressure from `/api/v1/home/leases`; returns `nil` when unchanged.
    func homeLeases(ifChangedFrom revision: String? = nil) async throws -> CantripLeasesSnapshot? {
        let response: CantripLeasesResponse = try await request(
            path: Self.path("/api/v1/home/leases", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let leases = response.leases else { throw CantripRemoteError.invalidResponse }
        return CantripLeasesSnapshot(
            leases: leases,
            definitions: response.definitions ?? [],
            memory: response.memory,
            hardwareGates: response.hardwareGates ?? [],
            revision: response.revision
        )
    }

    /// Releases an active Resource Lease by UUID.
    func releaseLease(id: String) async throws -> CantripLeasesSnapshot {
        guard UUID(uuidString: id) != nil else { throw CantripRemoteError.invalidResponse }
        let response: CantripLeasesResponse = try await request(
            path: "/api/v1/home/leases/\(id)/release",
            method: "POST"
        )
        guard let leases = response.leases else { throw CantripRemoteError.invalidResponse }
        return CantripLeasesSnapshot(
            leases: leases,
            definitions: response.definitions ?? [],
            memory: response.memory,
            hardwareGates: response.hardwareGates ?? [],
            revision: response.revision
        )
    }
}
