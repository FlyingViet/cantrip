import Foundation
import SQLite3

extension StateStore {
    /// Retention policy for aged rows in `session_events` plus optional disk-space reclamation.
    ///
    /// Preserves:
    /// - All events newer than `highVolumeRetentionDays` (recent SSE resume/replay).
    /// - Non-high-volume events newer than `generalRetentionDays`.
    /// - All `queue_*` rows for protected (open/unsettled) sessions and any session with recent
    ///   queue activity so live queue reconstruction stays intact.
    /// - All events belonging to unfinished runs (missing `result`/`cancelled`/`interruption`)
    ///   on protected sessions or within `unfinishedRunProtectionDays`.
    /// - The newest `minEventsForProtectedSessions` events on protected sessions.
    /// - The newest `minResultEventsPerSession` `result` rows per session.
    /// - `messages`, `handoffs`, `workspace_records`, `tasks`, `artifacts`, and `sessions.last_seq`
    ///   are never modified.
    struct SessionEventRetentionPolicy: Equatable, Sendable {
        var highVolumeRetentionDays: Int = 3
        var generalRetentionDays: Int = 14
        var unfinishedRunProtectionDays: Int = 7
        var minEventsForProtectedSessions: Int = 50
        var minResultEventsPerSession: Int = 25
        var deleteBatchSize: Int = 5_000
        var reclaimSpace: Bool = true
        var vacuumMinFreelistBytes: Int64 = 64 * 1024 * 1024
        var minFreeDiskBytes: Int64 = 1 * 1024 * 1024 * 1024
        var incrementalVacuumChunkPages: Int = 2_048
        var maxIncrementalVacuumChunks: Int = 512

        static let `default` = SessionEventRetentionPolicy()
    }

    struct SessionEventPruneReport: Equatable, Sendable {
        var eventsScanned: Int = 0
        var eventsPruned: Int = 0
        var eventsKept: Int = 0
        var blobsPruned: Int = 0
        var reclaim: StateDatabase.ReclaimReport = .init()
        var dryRun: Bool = false
    }

    private struct EventRetentionMeta {
        let seq: UInt64
        let timestamp: Double
        let runID: String
        let kind: String
    }

    private struct DeletionCandidate {
        let sessionID: String
        let seq: UInt64
        let timestamp: Double
        let runID: String
        let kind: String
    }

    private static let highVolumeEventKinds: Set<String> = [
        "tool_activity",
        "output",
        "sse_step_delta",
        "sse_message_updated",
    ]

    private static let terminalRunEventKinds: Set<String> = [
        "result",
        "cancelled",
        "interruption",
    ]

    /// Streams `session_events` metadata over the read-only WAL connection, deletes aged eligible
    /// rows in bounded write transactions, prunes orphaned external blobs, and reclaims freed
    /// SQLite pages back to APFS. Refuses to execute on the main thread.
    @discardableResult
    func pruneSessionEvents(
        policy: SessionEventRetentionPolicy = .default,
        protectedSessionIDs: Set<String> = [],
        protectedSessionIDsProvider: (() -> Set<String>)? = nil,
        now: Date = Date(),
        freeSpaceProvider: (() -> Int64?)? = nil,
        dryRun: Bool = false
    ) throws -> SessionEventPruneReport {
        guard !Thread.isMainThread else { throw StateDatabase.Failure.mainThreadForbidden }

        let nowTS = now.timeIntervalSince1970
        let highVolumeCutoff = nowTS - TimeInterval(max(0, policy.highVolumeRetentionDays)) * 86_400
        let generalCutoff = nowTS - TimeInterval(max(0, policy.generalRetentionDays)) * 86_400
        let unfinishedCutoff = nowTS - TimeInterval(max(0, policy.unfinishedRunProtectionDays)) * 86_400

        func currentProtectedSet() -> Set<String> {
            let combined = protectedSessionIDs.union(protectedSessionIDsProvider?() ?? [])
            var out = Set<String>()
            out.reserveCapacity(combined.count * 2)
            for id in combined {
                out.insert(id)
                out.insert(id.uppercased())
            }
            return out
        }

        let normalizedProtected = currentProtectedSet()

        var report = SessionEventPruneReport(dryRun: dryRun)
        var toDelete: [DeletionCandidate] = []
        var currentSessionID: String?
        var currentSessionEvents: [EventRetentionMeta] = []

        func flushSession(_ sessionID: String, events: [EventRetentionMeta]) {
            guard !events.isEmpty else { return }
            let isProtected = normalizedProtected.contains(sessionID) || normalizedProtected.contains(sessionID.uppercased())

            var runState: [String: (hasTerminal: Bool, maxTimestamp: Double)] = [:]
            var hasRecentQueueActivity = false
            var resultSeqs: [UInt64] = []

            for event in events {
                if !event.runID.isEmpty {
                    var state = runState[event.runID] ?? (false, event.timestamp)
                    if Self.terminalRunEventKinds.contains(event.kind) {
                        state.hasTerminal = true
                    }
                    if event.timestamp > state.maxTimestamp {
                        state.maxTimestamp = event.timestamp
                    }
                    runState[event.runID] = state
                }
                if !hasRecentQueueActivity, event.kind.hasPrefix("queue_"), event.timestamp >= generalCutoff {
                    hasRecentQueueActivity = true
                }
                if event.kind == "result" {
                    resultSeqs.append(event.seq)
                }
            }

            var protectedRuns = Set<String>()
            for (runID, state) in runState where !state.hasTerminal {
                if isProtected || state.maxTimestamp >= unfinishedCutoff {
                    protectedRuns.insert(runID)
                }
            }

            let keepAllQueueEvents = isProtected || hasRecentQueueActivity
            let protectedTailStart = (isProtected && policy.minEventsForProtectedSessions > 0)
                ? max(0, events.count - policy.minEventsForProtectedSessions)
                : events.count

            let keptResultSeqs: Set<UInt64>
            if policy.minResultEventsPerSession > 0, !resultSeqs.isEmpty {
                keptResultSeqs = Set(resultSeqs.suffix(policy.minResultEventsPerSession))
            } else {
                keptResultSeqs = []
            }

            for (index, event) in events.enumerated() {
                let keep =
                    index >= protectedTailStart
                    || event.timestamp >= highVolumeCutoff
                    || (!Self.highVolumeEventKinds.contains(event.kind) && event.timestamp >= generalCutoff)
                    || (keepAllQueueEvents && event.kind.hasPrefix("queue_"))
                    || (!event.runID.isEmpty && protectedRuns.contains(event.runID))
                    || keptResultSeqs.contains(event.seq)
                if !keep {
                    toDelete.append(DeletionCandidate(
                        sessionID: sessionID,
                        seq: event.seq,
                        timestamp: event.timestamp,
                        runID: event.runID,
                        kind: event.kind
                    ))
                }
            }
        }

        // Scan on the read-only WAL connection so live writers are never blocked while classifying.
        try database.readQuery(
            """
            SELECT session_id, seq, timestamp, run_id, kind
            FROM session_events
            ORDER BY session_id ASC, seq ASC
            """
        ) { row in
            report.eventsScanned += 1
            let sid = StateDatabase.columnText(row, 0)
            let meta = EventRetentionMeta(
                seq: StateDatabase.columnUInt64(row, 1),
                timestamp: sqlite3_column_double(row, 2),
                runID: StateDatabase.columnText(row, 3),
                kind: StateDatabase.columnText(row, 4)
            )
            if let active = currentSessionID, active != sid {
                flushSession(active, events: currentSessionEvents)
                currentSessionEvents.removeAll(keepingCapacity: true)
            }
            currentSessionID = sid
            currentSessionEvents.append(meta)
        }
        if let active = currentSessionID {
            flushSession(active, events: currentSessionEvents)
        }

        if dryRun {
            report.eventsPruned = toDelete.count
            report.eventsKept = max(0, report.eventsScanned - toDelete.count)
            if policy.reclaimSpace {
                report.reclaim = try database.reclaimSpace(
                    incrementalChunkPages: policy.incrementalVacuumChunkPages,
                    maxIncrementalChunks: policy.maxIncrementalVacuumChunks,
                    vacuumMinFreelistBytes: policy.vacuumMinFreelistBytes,
                    minFreeDiskBytes: policy.minFreeDiskBytes,
                    freeSpaceProvider: freeSpaceProvider,
                    dryRun: true
                )
            }
            return report
        }

        if !toDelete.isEmpty {
            let batchSize = max(1, policy.deleteBatchSize)
            var offset = 0
            var batchNumber = 0
            while offset < toDelete.count {
                let end = min(offset + batchSize, toDelete.count)
                let slice = toDelete[offset..<end]
                try database.inTransaction {
                    let newlyProtected = currentProtectedSet().subtracting(normalizedProtected)
                    for entry in slice {
                        if newlyProtected.contains(entry.sessionID) || newlyProtected.contains(entry.sessionID.uppercased()) {
                            continue
                        }
                        let deleted = try database.runReturningChanges(
                            """
                            DELETE FROM session_events
                            WHERE session_id = ? AND seq = ? AND timestamp = ? AND run_id = ? AND kind = ?
                            """,
                            [
                                .text(entry.sessionID),
                                .uint64(entry.seq),
                                .double(entry.timestamp),
                                .text(entry.runID),
                                .text(entry.kind),
                            ]
                        )
                        report.eventsPruned += deleted
                    }
                }
                offset = end
                batchNumber += 1
                if batchNumber % 4 == 0 {
                    _ = database.checkpointWAL(truncate: false)
                }
            }
        }

        report.eventsKept = max(0, report.eventsScanned - report.eventsPruned)

        if report.eventsPruned > 0 {
            report.blobsPruned = (try? database.pruneUnreferencedBlobs()) ?? 0
        }

        if policy.reclaimSpace {
            report.reclaim = try database.reclaimSpace(
                incrementalChunkPages: policy.incrementalVacuumChunkPages,
                maxIncrementalChunks: policy.maxIncrementalVacuumChunks,
                vacuumMinFreelistBytes: policy.vacuumMinFreelistBytes,
                minFreeDiskBytes: policy.minFreeDiskBytes,
                freeSpaceProvider: freeSpaceProvider,
                dryRun: false
            )
        }

        return report
    }
}
