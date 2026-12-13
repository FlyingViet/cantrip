import Foundation

// MARK: - Main-Tab Gate & GitHub CI/PR Auto-Heal Remote DTOs (UI-Free)

struct CantripMainTabGateSnapshot: Decodable, Equatable, Sendable {
    var enabled: Bool
    var tabOverride: Bool? = nil
    var repoDefault: Bool
    var autoFixEnabled: Bool
    var autoFixOverride: Bool? = nil
    var maxAutoFixTurns: Int
    var hasRepoConfig: Bool
    var status: String
    var gateID: String? = nil
    var gateLabel: String? = nil
    var summary: String? = nil
    var compactedOutput: String? = nil
    var rawLogPath: String? = nil
    var exitCode: Int? = nil
    var durationMS: Int? = nil
    var autoFixAttempt: Int
    var checkedAt: Double? = nil

    var shouldShowChip: Bool {
        enabled || hasRepoConfig || status != "idle"
    }
}

struct CantripGitHubAutoHealItem: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String // "ci_failure" | "pr_comment"
    let repository: String
    let app: String
    let branch: String
    let commit: String
    var prNumber: Int? = nil
    let title: String
    let subtitle: String
    var filePath: String? = nil
    var line: Int? = nil
    var author: String? = nil
    var authorAssociation: String? = nil
    let compactedDiagnostic: String
    let url: String
    let createdAt: String
    var owningSessionID: String? = nil
    var owningSessionTitle: String? = nil
    var dispatched: Bool
    var autoQueued: Bool
    var autoFixAttemptForSHA: Int
    var maxAutoFixPerSHA: Int

    var isCIFailure: Bool { kind == "ci_failure" }

    var githubURL: URL? {
        guard let parsed = URL(string: url), parsed.scheme == "https",
              parsed.host == "github.com", parsed.user == nil, parsed.password == nil,
              parsed.port == nil,
              parsed.path.hasPrefix("/\(repository)/") else { return nil }
        return parsed
    }

    var fileLocationLabel: String? {
        guard let filePath, !filePath.isEmpty else { return nil }
        if let line, line > 0 { return "\(filePath):\(line)" }
        return filePath
    }
}

struct CantripGitHubAutoHealSnapshot: Decodable, Equatable, Sendable {
    var items: [CantripGitHubAutoHealItem] = []
    var autoQueuePRBranches: Bool = false
    var checkedAt: String? = nil
    var error: String? = nil
}

struct CantripGitHubAutoHealFixResult: Decodable, Equatable, Sendable {
    let ok: Bool
    let itemID: String
    let sessionID: String
    let sessionTitle: String
    let alreadyDispatched: Bool
}

// MARK: - API Calls

extension CantripRemoteAPI {
    func githubBuildFix(itemID: String, sessionID: String? = nil) async throws -> CantripGitHubAutoHealFixResult {
        var payload: [String: Any] = ["itemID": itemID]
        if let sessionID, !sessionID.isEmpty { payload["sessionID"] = sessionID }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/github/builds/fix", method: "POST", body: body)
    }

    func githubBuildDismiss(itemID: String) async throws -> CantripGitHubAutoHealSnapshot {
        let body = try JSONSerialization.data(withJSONObject: ["itemID": itemID])
        return try await request(path: "/api/v1/github/builds/dismiss", method: "POST", body: body)
    }

    func setGitHubAutoQueuePR(_ enabled: Bool) async throws -> CantripGitHubAutoHealSnapshot {
        let body = try JSONSerialization.data(withJSONObject: ["autoQueuePRBranches": enabled])
        return try await request(path: "/api/v1/github/builds/settings", method: "POST", body: body)
    }

    func updateMainTabGate(
        sessionID: String,
        hasEnabledKey: Bool,
        enabled: Bool?,
        hasAutoFixKey: Bool,
        autoFix: Bool?
    ) async throws -> CantripRemoteSession {
        var payload: [String: Any] = [:]
        if hasEnabledKey { payload["postTurnGateEnabled"] = enabled ?? NSNull() }
        if hasAutoFixKey { payload["postTurnGateAutoFix"] = autoFix ?? NSNull() }
        let body = try JSONSerialization.data(withJSONObject: payload)
        struct SessionEnvelope: Decodable { let session: CantripRemoteSession }
        let reply: SessionEnvelope = try await request(
            path: "/api/v1/sessions/\(sessionID)/metadata",
            method: "POST",
            body: body
        )
        return reply.session
    }

    func runMainTabGate(sessionID: String) async throws -> CantripMainTabGateSnapshot {
        struct GateEnvelope: Decodable { let gate: CantripMainTabGateSnapshot }
        let reply: GateEnvelope = try await request(
            path: "/api/v1/sessions/\(sessionID)/gate/run",
            method: "POST",
            body: Data("{}".utf8)
        )
        return reply.gate
    }
}
