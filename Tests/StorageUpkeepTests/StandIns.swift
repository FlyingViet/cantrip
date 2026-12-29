import Foundation

/// The two types StorageUpkeep needs from the app's state store, which the small suites that compile it by
/// hand (storage upkeep, build caches, simulator pool) leave out. They set no store, so nothing is pruned.
final class StateStore { static let shared = StateStore() }

enum TurnCheckpointEngine {
    static let defaultRetentionDays = 14
    static func pruneExpired(retentionDays: Int, store: StateStore, git: String, now: Date, dryRun: Bool) -> Int { 0 }
}
