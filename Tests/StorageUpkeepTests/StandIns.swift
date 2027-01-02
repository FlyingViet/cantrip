import Foundation

/// The two types StorageUpkeep needs from the app's state store, which the small suites that compile it by
/// hand (storage upkeep, build caches, simulator pool) leave out. They set no store, so nothing is pruned.
final class StateStore {
    static let shared = StateStore()

    struct SessionEventRetentionPolicy: Equatable, Sendable {
        static let `default` = SessionEventRetentionPolicy()
    }

    struct SessionEventReclaimSummary: Equatable, Sendable {
        enum Mode: String, Equatable, Sendable { case none }
        var mode: Mode = .none
        var bytesReclaimed: Int64 = 0
    }

    struct SessionEventPruneReport: Equatable, Sendable {
        var eventsScanned = 0
        var eventsPruned = 0
        var eventsKept = 0
        var blobsPruned = 0
        var reclaim = SessionEventReclaimSummary()
        var dryRun = false
    }

    func pruneSessionEvents(
        policy: SessionEventRetentionPolicy = .default,
        protectedSessionIDs: Set<String> = [],
        protectedSessionIDsProvider: (() -> Set<String>)? = nil,
        now: Date = Date(),
        dryRun: Bool = false
    ) throws -> SessionEventPruneReport {
        SessionEventPruneReport(dryRun: dryRun)
    }
}

enum TurnCheckpointEngine {
    static let defaultRetentionDays = 14
    static func pruneExpired(retentionDays: Int, store: StateStore, git: String, now: Date, dryRun: Bool) -> Int { 0 }
}
