import Foundation
import SQLite3
import XCTest
@testable import Cantrip

final class SessionEventRetentionXCTests: XCTestCase {
    private final class ResultBox<V>: @unchecked Sendable {
        var result: Result<V, Error>?
    }

    private func makeStore(_ name: String) throws -> (dir: URL, store: StateStore) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-event-retention-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        return (dir, store)
    }

    private func runOffMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) throws -> T {
        let box = ResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            do {
                box.result = .success(try work())
            } catch {
                box.result = .failure(error)
            }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }

    private func countRows(_ store: StateStore, table: String) throws -> Int64 {
        var count: Int64 = 0
        try store.database.query("SELECT COUNT(*) FROM \(table)") { row in
            count = StateDatabase.columnInt64(row, 0)
        }
        return count
    }

    func testPrunesOldHighVolumeEventsWhilePreservingRecentReplayMessagesHandoffsAndActiveQueues() throws {
        let (dir, store) = try makeStore("policy")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let days: (Double) -> Date = { now.addingTimeInterval(-$0 * 86_400) }

        let closedSession = UUID()
        let openSession = UUID()
        let recentQueueSession = UUID()

        try store.ensureSessionRow(id: closedSession, title: "Closed", now: days(30))
        try store.ensureSessionRow(id: openSession, title: "Open", now: days(40))
        try store.ensureSessionRow(id: recentQueueSession, title: "RecentQueue", now: days(40))

        // Insert durable message + external blob, handoff, task + workspace_record that must never be touched.
        let largeMessageBlob = Data(repeating: 0x41, count: 80_000)
        let messageEncoded = try store.database.encodePayload(largeMessageBlob, mimeType: "application/json")
        try store.database.run(
            """
            INSERT INTO messages(id, session_id, ordinal, role, text, updated_at, seq, payload_json, payload_blob_hash)
            VALUES (?, ?, 0, 'assistant', 'kept answer', ?, 1, ?, ?)
            """,
            [
                .text(UUID().uuidString),
                .text(closedSession.uuidString),
                .double(days(30).timeIntervalSince1970),
                .text(messageEncoded.inline),
                .optionalText(messageEncoded.blobHash),
            ]
        )
        try store.database.run(
            """
            INSERT INTO handoffs(id, source_kind, target_id, status, summary, created_at, payload_json)
            VALUES (?, 'home', ?, 'done', 'kept handoff', ?, '{}')
            """,
            [.text(UUID().uuidString), .text(closedSession.uuidString), .double(days(30).timeIntervalSince1970)]
        )
        let taskID = UUID().uuidString
        try store.database.run(
            """
            INSERT INTO tasks(id, position, title, prompt, enabled, state, has_schedule, created_at, updated_at, payload_json)
            VALUES (?, 0, 'Task', 'prompt', 1, 'idle', 0, ?, ?, '{}')
            """,
            [.text(taskID), .double(days(30).timeIntervalSince1970), .double(days(30).timeIntervalSince1970)]
        )
        try store.database.run(
            """
            INSERT INTO workspace_records(id, task_id, position, title, body_text, values_json, created_at, updated_at)
            VALUES (?, ?, 0, 'Record', 'kept body', '{}', ?, ?)
            """,
            [.text(UUID().uuidString), .text(taskID), .double(days(30).timeIntervalSince1970), .double(days(30).timeIntervalSince1970)]
        )

        // Closed session:
        // 1) Old completed run (20d ago) with bulky tool_activity (blob-backed), output, sse_step_delta, turn_started, result.
        let oldRun = UUID()
        let oldToolBlob = Data(repeating: 0x42, count: 80_000)
        let seqOldTurn = try store.appendSessionEvent(
            sessionID: closedSession, runID: oldRun, kind: "turn_started", timestamp: days(20), payloadData: Data("{}".utf8)
        )
        let seqOldTool = try store.appendSessionEvent(
            sessionID: closedSession, runID: oldRun, kind: "tool_activity", timestamp: days(20), payloadData: oldToolBlob
        )
        let seqOldOutput = try store.appendSessionEvent(
            sessionID: closedSession, runID: oldRun, kind: "output", timestamp: days(20), payloadData: Data("{\"text\":\"old\"}".utf8)
        )
        let seqOldDelta = try store.appendSessionEvent(
            sessionID: closedSession, runID: oldRun, kind: "sse_step_delta", timestamp: days(20), payloadData: Data("{}".utf8)
        )
        let seqOldResult = try store.appendSessionEvent(
            sessionID: closedSession, runID: oldRun, kind: "result", timestamp: days(20), payloadData: Data("{}".utf8)
        )
        // 2) Old queue event on closed session with no recent queue activity (40d ago) -> eligible for pruning.
        let seqStaleQueue = try store.appendSessionEvent(
            sessionID: closedSession, runID: UUID(), kind: "queue_added", timestamp: days(40), payloadData: Data("{}".utf8)
        )
        // 3) Medium-aged completed run (5d ago): tool_activity pruned (>3d), turn_started kept (<14d).
        let midRun = UUID()
        let seqMidTurn = try store.appendSessionEvent(
            sessionID: closedSession, runID: midRun, kind: "turn_started", timestamp: days(5), payloadData: Data("{}".utf8)
        )
        let seqMidTool = try store.appendSessionEvent(
            sessionID: closedSession, runID: midRun, kind: "tool_activity", timestamp: days(5), payloadData: Data("{\"tool\":\"x\"}".utf8)
        )
        let seqMidResult = try store.appendSessionEvent(
            sessionID: closedSession, runID: midRun, kind: "result", timestamp: days(5), payloadData: Data("{}".utf8)
        )
        // 4) Unfinished run (4d ago, within 7d unfinished protection) -> tool_activity KEPT.
        let unfinishedRun = UUID()
        let seqUnfinishedTool = try store.appendSessionEvent(
            sessionID: closedSession, runID: unfinishedRun, kind: "tool_activity", timestamp: days(4), payloadData: Data("{}".utf8)
        )
        // 5) Recent run (1d ago) -> ALL events kept for SSE replay.
        let recentRun = UUID()
        let seqRecentTool = try store.appendSessionEvent(
            sessionID: closedSession, runID: recentRun, kind: "tool_activity", timestamp: days(1), payloadData: Data("{}".utf8)
        )
        let seqRecentOutput = try store.appendSessionEvent(
            sessionID: closedSession, runID: recentRun, kind: "output", timestamp: days(1), payloadData: Data("{}".utf8)
        )
        let seqRecentDelta = try store.appendSessionEvent(
            sessionID: closedSession, runID: recentRun, kind: "sse_step_delta", timestamp: days(1), payloadData: Data("{}".utf8)
        )
        let lastClosedSeqBefore = store.latestDurableSeq(for: closedSession)

        // Open (protected) session: old queue_added + queue_removed (40d ago) MUST be kept, plus newest tail.
        let seqOpenQueueAdd = try store.appendSessionEvent(
            sessionID: openSession, runID: UUID(), kind: "queue_added", timestamp: days(40), payloadData: Data("{}".utf8)
        )
        let seqOpenQueueRemove = try store.appendSessionEvent(
            sessionID: openSession, runID: UUID(), kind: "queue_removed", timestamp: days(39), payloadData: Data("{}".utf8)
        )
        var oldOpenToolSeqs: [UInt64] = []
        let oldOpenRun = UUID()
        for idx in 0..<12 {
            oldOpenToolSeqs.append(try store.appendSessionEvent(
                sessionID: openSession,
                runID: oldOpenRun,
                kind: "tool_activity",
                timestamp: days(25).addingTimeInterval(Double(idx)),
                payloadData: Data("{}".utf8)
            ))
        }
        let seqOpenOldResult = try store.appendSessionEvent(
            sessionID: openSession, runID: oldOpenRun, kind: "result", timestamp: days(25).addingTimeInterval(20), payloadData: Data("{}".utf8)
        )

        // Non-protected session with an older queue_added (40d) AND a recent queue_removed (5d) -> BOTH queue rows kept!
        let seqRQOld = try store.appendSessionEvent(
            sessionID: recentQueueSession, runID: UUID(), kind: "queue_added", timestamp: days(40), payloadData: Data("{}".utf8)
        )
        let seqRQRecent = try store.appendSessionEvent(
            sessionID: recentQueueSession, runID: UUID(), kind: "queue_removed", timestamp: days(5), payloadData: Data("{}".utf8)
        )

        var policy = StateStore.SessionEventRetentionPolicy.default
        policy.minEventsForProtectedSessions = 5

        // Dry run must report exact deletions without mutating the database.
        let dryReport = try runOffMain {
            try store.pruneSessionEvents(
                policy: policy,
                protectedSessionIDs: [openSession.uuidString],
                now: now,
                dryRun: true
            )
        }
        XCTAssertTrue(dryReport.dryRun)
        XCTAssertGreaterThan(dryReport.eventsPruned, 0)
        XCTAssertEqual(try countRows(store, table: "session_events"), Int64(dryReport.eventsScanned))

        // Real run off the main thread.
        let report = try runOffMain {
            try store.pruneSessionEvents(
                policy: policy,
                protectedSessionIDs: [openSession.uuidString],
                now: now,
                dryRun: false
            )
        }
        XCTAssertEqual(report.eventsPruned, dryReport.eventsPruned)
        XCTAssertEqual(report.blobsPruned, 1, "Only the pruned tool_activity external blob should be removed")
        XCTAssertEqual(try countRows(store, table: "blobs"), 1, "Message external blob must stay intact")
        XCTAssertEqual(try countRows(store, table: "messages"), 1)
        XCTAssertEqual(try countRows(store, table: "handoffs"), 1)
        XCTAssertEqual(try countRows(store, table: "workspace_records"), 1)
        XCTAssertEqual(try countRows(store, table: "tasks"), 1)

        // Verify exact surviving seqs for closedSession.
        let closedRemaining = Set(try store.sessionEvents(sessionID: closedSession).map(\.seq))
        XCTAssertFalse(closedRemaining.contains(seqOldTurn))
        XCTAssertFalse(closedRemaining.contains(seqOldTool))
        XCTAssertFalse(closedRemaining.contains(seqOldOutput))
        XCTAssertFalse(closedRemaining.contains(seqOldDelta))
        XCTAssertFalse(closedRemaining.contains(seqStaleQueue))
        XCTAssertFalse(closedRemaining.contains(seqMidTool))

        XCTAssertTrue(closedRemaining.contains(seqOldResult), "Recent result summary stays")
        XCTAssertTrue(closedRemaining.contains(seqMidTurn), "Non-high-volume event within 14d stays")
        XCTAssertTrue(closedRemaining.contains(seqMidResult))
        XCTAssertTrue(closedRemaining.contains(seqUnfinishedTool), "Unfinished run within 7d stays")
        XCTAssertTrue(closedRemaining.contains(seqRecentTool), "Recent SSE replay stays")
        XCTAssertTrue(closedRemaining.contains(seqRecentOutput))
        XCTAssertTrue(closedRemaining.contains(seqRecentDelta))

        // sessions.last_seq stays strictly monotonic and next allocateSeq continues above it.
        XCTAssertEqual(store.latestDurableSeq(for: closedSession), lastClosedSeqBefore)
        XCTAssertEqual(store.allocateSeq(for: closedSession), lastClosedSeqBefore + 1)

        // Verify openSession kept all queue_* rows plus newest 5 events.
        let openRemaining = Set(try store.sessionEvents(sessionID: openSession).map(\.seq))
        XCTAssertTrue(openRemaining.contains(seqOpenQueueAdd))
        XCTAssertTrue(openRemaining.contains(seqOpenQueueRemove))
        XCTAssertTrue(openRemaining.contains(seqOpenOldResult))
        for keptTailSeq in oldOpenToolSeqs.suffix(4) {
            XCTAssertTrue(openRemaining.contains(keptTailSeq), "Protected tail seq \(keptTailSeq) must stay")
        }
        XCTAssertFalse(openRemaining.contains(oldOpenToolSeqs[0]), "Aged tool_activity outside protected tail is pruned")

        // Verify recentQueueSession kept both old + recent queue_* rows together.
        let rqRemaining = Set(try store.sessionEvents(sessionID: recentQueueSession).map(\.seq))
        XCTAssertTrue(rqRemaining.contains(seqRQOld))
        XCTAssertTrue(rqRemaining.contains(seqRQRecent))
    }

    func testReclaimsDiskSpaceViaIncrementalVacuumOnNewDatabase() throws {
        let (dir, store) = try makeStore("incremental")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(try store.database.pragmaInt("auto_vacuum"), 2, "New databases must enable INCREMENTAL auto_vacuum")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldDate = now.addingTimeInterval(-30 * 86_400)
        let sessionID = UUID()
        let runID = UUID()
        let payload = Data(String(repeating: "x", count: 32_000).utf8)
        for _ in 0..<80 {
            try store.appendSessionEvent(
                sessionID: sessionID,
                runID: runID,
                kind: "tool_activity",
                timestamp: oldDate,
                payloadData: payload
            )
        }
        try store.appendSessionEvent(
            sessionID: sessionID,
            runID: runID,
            kind: "result",
            timestamp: oldDate,
            payloadData: Data("{}".utf8)
        )
        _ = store.database.checkpointWAL(truncate: true)
        let sizeBefore = store.database.totalDiskBytes()
        XCTAssertGreaterThan(sizeBefore, 1_500_000)

        let report = try runOffMain {
            try store.pruneSessionEvents(now: now)
        }
        XCTAssertEqual(report.eventsPruned, 80)
        XCTAssertEqual(report.reclaim.mode, .incremental)
        XCTAssertEqual(report.reclaim.autoVacuumAfter, 2)
        XCTAssertGreaterThan(report.reclaim.bytesReclaimed, 1_000_000)
        XCTAssertLessThan(store.database.totalDiskBytes(), sizeBefore / 2)
        XCTAssertEqual(try store.database.pragmaString("quick_check").lowercased(), "ok")
    }

    func testLegacyAutoVacuumNoneDatabaseUpgradesViaSafeVacuumAndRespectsFreeSpaceGuard() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-event-retention-legacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("state.sqlite")
        // Seed a legacy database with auto_vacuum = NONE (0).
        do {
            let seed = try StateStore(url: dbURL)
            try seed.database.execute("PRAGMA auto_vacuum = NONE")
            try seed.database.execute("VACUUM")
            XCTAssertEqual(try seed.database.pragmaInt("auto_vacuum"), 0)

            let oldDate = Date(timeIntervalSince1970: 1_800_000_000 - 30 * 86_400)
            let sessionID = UUID()
            let runID = UUID()
            let payload = Data(String(repeating: "z", count: 32_000).utf8)
            for _ in 0..<70 {
                try seed.appendSessionEvent(
                    sessionID: sessionID,
                    runID: runID,
                    kind: "tool_activity",
                    timestamp: oldDate,
                    payloadData: payload
                )
            }
            try seed.appendSessionEvent(
                sessionID: sessionID,
                runID: runID,
                kind: "result",
                timestamp: oldDate,
                payloadData: Data("{}".utf8)
            )
            seed.close()
        }

        let store = try StateStore(url: dbURL)
        defer { store.close() }
        XCTAssertEqual(try store.database.pragmaInt("auto_vacuum"), 0)
        let sizeBefore = store.database.totalDiskBytes()

        var policy = StateStore.SessionEventRetentionPolicy.default
        policy.vacuumMinFreelistBytes = 256 * 1024
        policy.minFreeDiskBytes = 10 * 1024 * 1024

        // Insufficient disk space must skip VACUUM safely while still pruning rows.
        let lowSpaceReport = try runOffMain {
            try store.pruneSessionEvents(
                policy: policy,
                now: Date(timeIntervalSince1970: 1_800_000_000),
                freeSpaceProvider: { 1024 }
            )
        }
        XCTAssertEqual(lowSpaceReport.eventsPruned, 70)
        XCTAssertEqual(lowSpaceReport.reclaim.mode, .checkpoint)
        XCTAssertEqual(lowSpaceReport.reclaim.skippedReason, "insufficient-disk-space")
        XCTAssertEqual(try store.database.pragmaInt("auto_vacuum"), 0)

        // With sufficient disk space, VACUUM upgrades the DB to INCREMENTAL and shrinks it on disk.
        let vacuumReport = try runOffMain {
            try store.pruneSessionEvents(
                policy: policy,
                now: Date(timeIntervalSince1970: 1_800_000_000),
                freeSpaceProvider: { 10 * 1024 * 1024 * 1024 }
            )
        }
        XCTAssertEqual(vacuumReport.reclaim.mode, .vacuum)
        XCTAssertEqual(vacuumReport.reclaim.autoVacuumAfter, 2)
        XCTAssertGreaterThan(vacuumReport.reclaim.bytesReclaimed, 1_000_000)
        XCTAssertLessThan(store.database.totalDiskBytes(), sizeBefore / 2)
        XCTAssertEqual(try store.database.pragmaString("quick_check").lowercased(), "ok")
    }

    func testRefusesMainThreadExecution() throws {
        let (dir, store) = try makeStore("main-thread")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        XCTAssertTrue(Thread.isMainThread)
        XCTAssertThrowsError(try store.pruneSessionEvents()) { error in
            guard case StateDatabase.Failure.mainThreadForbidden = error else {
                return XCTFail("Expected mainThreadForbidden, got \(error)")
            }
        }
        XCTAssertThrowsError(try store.database.reclaimSpace()) { error in
            guard case StateDatabase.Failure.mainThreadForbidden = error else {
                return XCTFail("Expected mainThreadForbidden, got \(error)")
            }
        }
    }

    func testDynamicProtectionProviderAndMetadataBoundDeletionSkipChangedSessions() throws {
        let (dir, store) = try makeStore("dynamic-protect")
        defer { store.close(); try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldDate = now.addingTimeInterval(-30 * 86_400)
        let sessionID = UUID()
        let runID = UUID()
        try store.ensureSessionRow(id: sessionID, title: "Reopened During Upkeep", now: oldDate)
        _ = try store.appendSessionEvent(
            sessionID: sessionID,
            runID: runID,
            kind: "tool_activity",
            timestamp: oldDate,
            payloadData: Data("{\"old\":true}".utf8)
        )
        _ = try store.appendSessionEvent(
            sessionID: sessionID,
            runID: runID,
            kind: "result",
            timestamp: oldDate,
            payloadData: Data("{}".utf8)
        )

        // First call (during scan) returns empty; second call (inside delete transaction) reports
        // the session just opened, so deletion MUST skip all rows for that session.
        let lock = NSLock()
        var providerCalls = 0
        let report = try runOffMain {
            var policy = StateStore.SessionEventRetentionPolicy.default
            policy.minResultEventsPerSession = 0
            policy.reclaimSpace = false
            return try store.pruneSessionEvents(
                policy: policy,
                protectedSessionIDsProvider: {
                    lock.withLock {
                        providerCalls += 1
                        return providerCalls == 1 ? [] : [sessionID.uuidString]
                    }
                },
                now: now
            )
        }
        XCTAssertGreaterThanOrEqual(providerCalls, 2)
        XCTAssertEqual(report.eventsPruned, 0, "Session opened between scan and delete must not lose rows")
        XCTAssertEqual(try countRows(store, table: "session_events"), 2)
    }
}
