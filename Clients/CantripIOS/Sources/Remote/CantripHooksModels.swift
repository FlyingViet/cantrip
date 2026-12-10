import Foundation

/// Wire models for `GET/POST /api/v1/hooks` shared by Home Window macOS,
/// Cantrip Agent iOS/Duo, and Familiar iOS/Duo. Kept strictly SwiftUI-free.
struct CantripHookRow: Decodable, Equatable, Identifiable, Sendable {
    var id: String { "\(scope):\(repoPath ?? ""):\(hookID)" }
    let hookID: String
    let name: String
    var description: String? = nil
    let enabled: Bool
    let scope: String
    var repoPath: String? = nil
    var repoName: String? = nil
    let events: [String]
    let action: String
    let onError: String
    let timeoutSeconds: Int
    let async: Bool
    let summary: String
}

struct CantripHookTrustedRepo: Decodable, Equatable, Identifiable, Sendable {
    var id: String { repoPath }
    let repoPath: String
    let approvedSHA256: String
    let hookCount: Int
    let approvedAt: String
    let approvedBy: String
    var disabledHookIDs: [String] = []

    var repoName: String {
        URL(fileURLWithPath: repoPath).lastPathComponent
    }
}

struct CantripHookPendingRepoTrust: Decodable, Equatable, Identifiable, Sendable {
    var id: String { repoPath }
    let repoPath: String
    let repoName: String
    let currentSHA256: String
    var previousSHA256: String? = nil
    let hookIDs: [String]
    let hookSummaries: [String]
    let reason: String
    let discoveredAt: String
}

struct CantripHookLogEntry: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let timestamp: String
    let hookID: String
    let hookName: String
    let scope: String
    let event: String
    let backend: String
    let tabID: String
    let tabKind: String
    let project: String
    var tool: String? = nil
    let outcome: String
    var reason: String? = nil
    let durationMs: Int
}

struct CantripHookTestResult: Decodable, Equatable, Sendable {
    let hookID: String
    let hookName: String
    let scope: String
    let event: String
    let matched: Bool
    let outcome: String
    var decision: String? = nil
    var reason: String? = nil
    var additionalContext: String? = nil
    var updatedCommand: String? = nil
    let durationMs: Int
}

struct CantripHooksSnapshot: Decodable, Equatable, Sendable {
    let revision: String
    let enabled: Bool
    let file: String
    var loadError: String? = nil
    let hooks: [CantripHookRow]
    let trustedRepos: [CantripHookTrustedRepo]
    let pendingRepoTrusts: [CantripHookPendingRepoTrust]
    let logs: [CantripHookLogEntry]
    var testResult: CantripHookTestResult? = nil
}
