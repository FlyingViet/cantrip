import Foundation

/// An in-memory copy of each session row's `updated_at`, so tab lists (built on the main thread
/// for every snapshot) never wait for SQLite, plus the blob cleanup retrieval hands off.
///
/// The copy is kept exact rather than refreshed: every statement in this process that writes
/// `sessions.updated_at` calls one of the `note…` functions below while it still holds the write
/// connection's lock, so the copy changes in the same order as the rows. A rolled-back
/// transaction, or a write this file doesn't mirror, drops the entry and the next read asks
/// SQLite once. A write to the same database by another process (`cantrip state import`) is not
/// seen until then.
extension StateStore {
    /// `sessionUpdatedAt(_:)` without touching SQLite once the session is known. Reads the row the
    /// first time a session is asked about.
    func cachedSessionUpdatedAt(_ id: UUID) -> Date? {
        guard !Self.isExcludedSession(id) else { return nil }
        let rollbacks = database.rollbackGeneration
        let hit: Double?? = activityLock.withLock {
            if activityRollbackGeneration != rollbacks {
                activityRollbackGeneration = rollbacks
                activityCache.removeAll()
            }
            return activityCache[id]
        }
        if let hit { return hit.map(Date.init(timeIntervalSince1970:)) }
        // Read and remember under the write lock, so a concurrent writer's note can't be
        // overwritten by an older value read here.
        return database.locked {
            let stamp = sessionUpdatedAt(id)?.timeIntervalSince1970
            activityLock.withLock { activityCache[id] = .some(stamp) }
            return stamp.map(Date.init(timeIntervalSince1970:))
        }
    }

    /// `INSERT … ON CONFLICT DO UPDATE SET updated_at = MAX(updated_at, ts)`: the row now exists.
    func noteSessionRowEnsured(_ id: UUID, at ts: Double) {
        activityLock.withLock {
            guard let known = activityCache[id] else { return }
            activityCache[id] = .some(max(known ?? ts, ts))
        }
    }

    /// `… DO UPDATE SET updated_at = ts`: the row exists with exactly this time.
    func noteSessionRowWritten(_ id: UUID, at ts: Double) {
        activityLock.withLock { activityCache[id] = .some(ts) }
    }

    /// `UPDATE sessions SET updated_at = MAX(updated_at, ts) WHERE id = …`: no row, no change.
    func noteSessionUpdatedAtRaised(_ id: UUID, to ts: Double) {
        activityLock.withLock {
            guard let known = activityCache[id], let current = known else { return }
            activityCache[id] = .some(max(current, ts))
        }
    }

    func noteSessionRowDeleted(_ id: UUID) {
        activityLock.withLock { activityCache[id] = .some(nil) }
    }

    /// For a write whose effect on the row isn't mirrored here: ask SQLite next time.
    func forgetSessionUpdatedAt(_ id: UUID) {
        activityLock.withLock { _ = activityCache.removeValue(forKey: id) }
    }

    /// For a statement that rewrites many session rows at once (import with replace).
    func forgetAllSessionUpdatedAt() {
        activityLock.withLock { activityCache.removeAll() }
    }

    // MARK: - Deferred blob cleanup

    /// Runs `pruneUnreferencedBlobs()` on a background queue, one at a time. Retrieval used to run
    /// it inline before every handoff search, and `deleteSession` on the main thread when Home
    /// retired a run; both waited for its scan of `session_events`.
    func pruneBlobsInBackground() {
        let alreadyQueued: Bool = activityLock.withLock {
            defer { blobPruneQueued = true }
            return blobPruneQueued
        }
        guard !alreadyQueued else { return }
        maintenanceQueue.async { [weak self] in
            guard let self else { return }
            self.activityLock.withLock { self.blobPruneQueued = false }
            do {
                _ = try self.database.pruneUnreferencedBlobs()
            } catch StateDatabase.Failure.closed {
                // The store was closed before its turn came; nothing to clean up through it.
            } catch {
                Log.write("state-store: blob prune deferred for retry: \(error.localizedDescription)")
            }
        }
    }

    /// Returns once any cleanup queued by `pruneBlobsInBackground()` has finished.
    func waitForBackgroundMaintenance() {
        maintenanceQueue.sync {}
    }
}
