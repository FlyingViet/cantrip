import CryptoKit
import Foundation
import SQLite3

/// Embedded SQLite WAL + FTS5 state engine unifying Cantrip's sessions, transcripts, monotonic
/// per-session `seq` event log (`RunJournal` + restart-safe SSE `Last-Event-ID` + `?afterSeq=`),
/// Home tasks, workspace records, artifacts, handoffs, background runs/jobs, idempotency keys,
/// and derived FTS5 indexes.
///
/// Privacy invariants (enforced at the store boundary):
/// - Private Local (`91A48C51-6D58-4B56-972C-F81A93701E73`) is strictly excluded from SQLite.
/// - Ephemeral `isPrivate` sessions never persist here; enabling Private mode calls `deleteSession`.
/// - `Cantrip Memory/`, `skills/`, and `rules/` remain plain files on disk; `memory_fts` is a
///   strictly derived index refreshed incrementally from Markdown `mtime`/`size`.
final class StateStore: @unchecked Sendable {
    /// Fixed UUID of the Private Local tab (`ChatSession.privateLocalID`), strictly excluded from SQLite.
    static let excludedPrivateLocalID = UUID(uuidString: "91A48C51-6D58-4B56-972C-F81A93701E73")!

    /// Default coalescing window for streamed LLM text checkpoints into SQLite (300 ms).
    static let defaultStreamCoalesceInterval: TimeInterval = 0.30

    static let shared: StateStore = {
        CantripPaths.migrateDurableStateIfNeeded()
        let store: StateStore
        do {
            store = try StateStore(url: CantripPaths.stateDatabase)
        } catch {
            // Fallback to a scratch DB so a corrupt/read-only path never crashes launch;
            // individual operations report errors cleanly.
            let fallback = FileManager.default.temporaryDirectory
                .appendingPathComponent("cantrip-state-fallback-\(ProcessInfo.processInfo.processIdentifier).sqlite")
            store = try! StateStore(url: fallback)
        }
        SecretRedaction.setOnLoaded {
            // Its blob cleanup takes its turn with the others, on the same queue.
            store.maintenanceQueue.async {
                _ = try? store.syncHandoffsFTSIfNeeded(requireMaskingReady: true)
            }
        }
        return store
    }()

    static func isExcludedSession(_ id: UUID) -> Bool {
        id == excludedPrivateLocalID
    }

    struct SessionRow: Equatable, Sendable {
        let id: UUID
        var title: String
        var customTitle: String?
        var workdir: String?
        var backend: String?
        var sectionID: UUID?
        var isLocked: Bool
        var isHomeRun: Bool
        var specialistAgentID: UUID?
        var metadataJSON: String?
        var lastSeq: UInt64
        var createdAt: Date
        var updatedAt: Date
    }

    struct MessageRow: Equatable, Sendable {
        let id: UUID
        let sessionID: UUID
        var ordinal: Int
        var role: String
        var text: String
        var author: String?
        var runID: UUID?
        var threadID: UUID?
        var createdAt: Date?
        var completedAt: Date?
        var updatedAt: Date
        var seq: UInt64
        var payload: Data
    }

    struct StoredSessionEvent: Equatable, Sendable {
        let sessionID: UUID
        let seq: UInt64
        let timestamp: Date
        let runID: UUID
        let kind: String
        let messageID: UUID?
        let payload: Data
        let sseEvent: String?
        let sseJSON: String?
    }

    struct IdempotencyRow: Codable, Equatable, Sendable {
        let sessionID: UUID
        let clientMessageID: UUID
        let requestDigest: String
        let messageID: UUID?
        let queued: Bool
        let acceptedAt: Date
    }

    struct ArchivedSessionSummary: Equatable, Sendable {
        let id: UUID
        let title: String
        let customTitle: String?
        let updatedAt: Date
        let messageCount: Int
        let firstUserText: String?
    }

    private struct PendingStreamCheckpoint {
        let sessionID: UUID
        let runID: UUID
        let messageID: UUID
        let author: String?
        let startOffset: Int
        var text: String
        var maxSeq: UInt64
        let timestamp: Date
    }

    let database: StateDatabase
    var url: URL { database.url }
    var blobsDirectory: URL { database.blobsDirectory }

    /// Interval for coalescing streamed text deltas into one SQLite checkpoint (250–500 ms).
    var streamCoalesceInterval: TimeInterval

    /// In-memory copy of `sessions.updated_at` for `cachedSessionUpdatedAt` (see
    /// `StateStore+SessionActivity.swift`). An entry holding `nil` means "no row".
    let activityLock = NSLock()
    var activityCache: [UUID: Double?] = [:]
    var activityRollbackGeneration: UInt64 = 0
    /// Blob cleanup that retrieval hands to the background (`pruneBlobsInBackground`).
    /// Transcript saves running behind the main thread (`StateStore+TranscriptSaves.swift`).
    let transcriptSaves = TranscriptSaveQueue()
    let maintenanceQueue = DispatchQueue(label: "cantrip.state.maintenance", qos: .utility)
    var blobPruneQueued = false

    private let seqLock = NSLock()
    private var seqCounters: [UUID: UInt64] = [:]
    /// Ephemeral private sessions revoked from durable persistence so queued async writes can
    /// never recreate rows after a private-mode scrub.
    private var revokedSessions: Set<UUID> = []

    func revokeSession(_ sessionID: UUID) {
        seqLock.lock()
        revokedSessions.insert(sessionID)
        seqCounters.removeValue(forKey: sessionID)
        seqLock.unlock()
        transcriptSaves.cancel(sessionID)
        discardPendingStream(for: sessionID)
    }

    func unrevokeSession(_ sessionID: UUID) {
        seqLock.lock()
        revokedSessions.remove(sessionID)
        seqLock.unlock()
    }

    func isRevoked(_ sessionID: UUID) -> Bool {
        seqLock.lock()
        defer { seqLock.unlock() }
        return revokedSessions.contains(sessionID)
    }

    func isWriteBlocked(_ sessionID: UUID) -> Bool {
        Self.isExcludedSession(sessionID) || isRevoked(sessionID)
    }

    private let streamQueue = DispatchQueue(label: "cantrip.state.stream-coalesce", qos: .utility)
    private var pendingStreams: [UUID: PendingStreamCheckpoint] = [:]
    private var streamTimers: [UUID: DispatchSourceTimer] = [:]
    /// Hook invoked when a coalesced checkpoint builds its serialized `RunJournal.Event` payload.
    /// Defaults to compact JSON matching `RunJournal.Event` wire layout so `RunJournal` replays it seamlessly.
    private static let isoEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }()

    init(
        url: URL = CantripPaths.stateDatabase,
        blobsDirectory: URL? = nil,
        blobInlineLimit: Int = StateDatabase.blobInlineLimit,
        streamCoalesceInterval: TimeInterval = StateStore.defaultStreamCoalesceInterval
    ) throws {
        self.database = try StateDatabase(
            url: url,
            blobsDirectory: blobsDirectory,
            blobInlineLimit: blobInlineLimit
        )
        self.streamCoalesceInterval = max(0.01, streamCoalesceInterval)
        if SecretRedaction.isLoaded {
            try? syncHandoffsFTSIfNeeded(requireMaskingReady: true)
        }
    }

    func close() {
        flushAllStreamedText()
        database.close()
    }

    // MARK: - Unified Monotonic Per-Session Sequence (`seq`)

    /// Returns the highest allocated `seq` for `sessionID` (combining durable SQLite state and
    /// any live in-flight SSE frames not yet checkpointed), surviving host restarts.
    func latestSeq(for sessionID: UUID) -> UInt64 {
        guard !Self.isExcludedSession(sessionID) else { return 0 }
        loadSeqCounter(for: sessionID)
        return seqLock.withLock { seqCounters[sessionID] ?? 0 }
    }

    /// Reads a session's counter from SQLite the first time it's needed. Never with `seqLock` held:
    /// a write transaction holds the connection while it allocates a `seq`, so a thread holding
    /// `seqLock` and waiting for the connection would deadlock with it.
    private func loadSeqCounter(for sessionID: UUID) {
        guard seqLock.withLock({ seqCounters[sessionID] == nil }) else { return }
        let persisted = Self.isExcludedSession(sessionID) ? 0 : persistedMaxSeq(for: sessionID)
        seqLock.withLock {
            if seqCounters[sessionID] == nil { seqCounters[sessionID] = persisted }
        }
    }

    /// Returns the highest durably committed `seq` in SQLite for `sessionID`.
    func latestDurableSeq(for sessionID: UUID) -> UInt64 {
        guard !Self.isExcludedSession(sessionID) else { return 0 }
        return persistedMaxSeq(for: sessionID)
    }

    /// Atomically allocates the next strictly monotonic `seq` for `sessionID`.
    @discardableResult
    func allocateSeq(for sessionID: UUID) -> UInt64 {
        guard !isWriteBlocked(sessionID) else { return 0 }
        loadSeqCounter(for: sessionID)
        seqLock.lock()
        defer { seqLock.unlock() }
        guard !revokedSessions.contains(sessionID) else { return 0 }
        let current = seqCounters[sessionID] ?? 0
        let next = current &+ 1
        let clamped = next == 0 ? 1 : next
        seqCounters[sessionID] = clamped
        return clamped
    }

    /// Ensures the in-memory sequence counter for `sessionID` is at least `seq` (used during
    /// migration/import so subsequent live mutations never reuse imported sequence numbers).
    func advanceSeqFloor(for sessionID: UUID, to seq: UInt64) {
        loadSeqCounter(for: sessionID)
        seqLock.lock()
        defer { seqLock.unlock() }
        let current = seqCounters[sessionID] ?? 0
        if seq > current {
            seqCounters[sessionID] = seq
        }
    }

    private func persistedMaxSeq(for sessionID: UUID) -> UInt64 {
        let sid = sessionID.uuidString
        var maxSeq: UInt64 = 0
        try? database.query(
            """
            SELECT MAX(v) FROM (
                SELECT COALESCE(last_seq, 0) AS v FROM sessions WHERE id = ?
                UNION ALL
                SELECT COALESCE(MAX(seq), 0) AS v FROM session_events WHERE session_id = ?
            )
            """,
            [.text(sid), .text(sid)]
        ) { row in
            maxSeq = StateDatabase.columnUInt64(row, 0)
        }
        return maxSeq
    }

    // MARK: - Sessions

    func ensureSessionRow(
        id: UUID,
        title: String? = nil,
        isHomeRun: Bool = false,
        specialistAgentID: UUID? = nil,
        now: Date = Date()
    ) throws {
        guard !isWriteBlocked(id) else { return }
        let ts = now.timeIntervalSince1970
        try database.locked {
          try database.run(
            """
            INSERT INTO sessions(id, title, is_home_run, specialist_agent_id, last_seq, created_at, updated_at)
            VALUES (?, ?, ?, ?, 0, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = CASE WHEN excluded.title != '' THEN excluded.title ELSE sessions.title END,
                updated_at = MAX(sessions.updated_at, excluded.updated_at)
            """,
            [
                .text(id.uuidString),
                .text(title ?? ""),
                .bool(isHomeRun),
                .optionalText(specialistAgentID?.uuidString),
                .double(ts),
                .double(ts),
            ]
          )
          noteSessionRowEnsured(id, at: ts)
        }
    }

    func upsertSession(_ row: SessionRow) throws {
        guard !isWriteBlocked(row.id) else { return }
        waitForTranscriptSaves(of: row.id)
        try database.inTransaction {
            try database.run(
                """
                INSERT INTO sessions(
                    id, title, custom_title, workdir, backend, section_id, is_locked,
                    is_home_run, specialist_agent_id, metadata_json, last_seq, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    title = excluded.title,
                    custom_title = excluded.custom_title,
                    workdir = excluded.workdir,
                    backend = excluded.backend,
                    section_id = excluded.section_id,
                    is_locked = excluded.is_locked,
                    is_home_run = excluded.is_home_run,
                    specialist_agent_id = excluded.specialist_agent_id,
                    metadata_json = excluded.metadata_json,
                    last_seq = MAX(sessions.last_seq, excluded.last_seq),
                    updated_at = excluded.updated_at
                """,
                [
                    .text(row.id.uuidString),
                    .text(row.title),
                    .optionalText(row.customTitle),
                    .optionalText(row.workdir),
                    .optionalText(row.backend),
                    .optionalText(row.sectionID?.uuidString),
                    .bool(row.isLocked),
                    .bool(row.isHomeRun),
                    .optionalText(row.specialistAgentID?.uuidString),
                    .optionalText(row.metadataJSON),
                    .uint64(row.lastSeq),
                    .double(row.createdAt.timeIntervalSince1970),
                    .double(row.updatedAt.timeIntervalSince1970),
                ]
            )
            noteSessionRowWritten(row.id, at: row.updatedAt.timeIntervalSince1970)
        }
        advanceSeqFloor(for: row.id, to: row.lastSeq)
    }

    func sessionExists(_ id: UUID) -> Bool {
        guard !Self.isExcludedSession(id) else { return false }
        // A tab whose first save is still running is about to have its row.
        if transcriptSaves.pendingSessions.contains(id) { return true }
        var found = false
        // The read connection: another thread's long write transaction must not hold this up.
        try? database.readQuery("SELECT 1 FROM sessions WHERE id = ? LIMIT 1", [.text(id.uuidString)]) { _ in
            found = true
        }
        return found
    }

    func sessionUpdatedAt(_ id: UUID) -> Date? {
        guard !Self.isExcludedSession(id) else { return nil }
        var stamp: Double?
        try? database.query("SELECT updated_at FROM sessions WHERE id = ?", [.text(id.uuidString)]) { row in
            stamp = StateDatabase.columnOptionalDouble(row, 0)
        }
        return stamp.map(Date.init(timeIntervalSince1970:))
    }

    func listSessionIDs(includeHomeRuns: Bool = false) -> [UUID] {
        waitForTranscriptSaves()
        var ids: [UUID] = []
        let sql = includeHomeRuns
            ? "SELECT id FROM sessions ORDER BY updated_at ASC"
            : "SELECT id FROM sessions WHERE is_home_run = 0 ORDER BY updated_at ASC"
        try? database.query(sql) { row in
            if let id = UUID(uuidString: StateDatabase.columnText(row, 0)),
               !Self.isExcludedSession(id) {
                ids.append(id)
            }
        }
        return ids
    }

    func listArchivedSessions(excluding excludedIDs: Set<UUID>) -> [ArchivedSessionSummary] {
        waitForTranscriptSaves()
        var rows: [ArchivedSessionSummary] = []
        try? database.query(
            """
            SELECT s.id, s.title, s.custom_title, s.updated_at,
                   (SELECT COUNT(*) FROM messages m WHERE m.session_id = s.id) AS msg_count,
                   (SELECT m.text FROM messages m WHERE m.session_id = s.id AND m.role = 'user'
                    ORDER BY m.ordinal ASC LIMIT 1) AS first_user
            FROM sessions s
            WHERE s.is_home_run = 0
            ORDER BY s.updated_at DESC
            """
        ) { row in
            guard let id = UUID(uuidString: StateDatabase.columnText(row, 0)),
                  !Self.isExcludedSession(id),
                  !excludedIDs.contains(id) else { return }
            let count = Int(StateDatabase.columnInt64(row, 4))
            rows.append(ArchivedSessionSummary(
                id: id,
                title: StateDatabase.columnText(row, 1),
                customTitle: StateDatabase.columnOptionalText(row, 2),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 3)),
                messageCount: count,
                firstUserText: StateDatabase.columnOptionalText(row, 5).map { String($0.prefix(60)) }
            ))
        }
        return rows
    }

    /// Completely removes a session, its messages, FTS entries, events, and idempotency keys
    /// (used when entering Private mode, closing a private tab, or discarding a background run).
    func deleteSession(_ sessionID: UUID) throws {
        // A save still waiting would write the rows back.
        transcriptSaves.cancel(sessionID)
        discardPendingStream(for: sessionID)
        seqLock.lock()
        seqCounters.removeValue(forKey: sessionID)
        seqLock.unlock()
        // Scrub any hidden git checkpoint refs BEFORE deleting SQLite rows so Private-mode
        // switches and tab deletions never leave orphaned refs behind in git repositories.
        MainThreadWork.step("delete-session.checkpoint-refs") {
            for ckpt in allTurnCheckpointsForScrubbing(sessionID: sessionID) {
                TurnCheckpointEngine.deleteRefs(in: ckpt.repoRoot, sessionID: ckpt.sessionID, checkpointID: ckpt.id)
            }
        }
        let sid = sessionID.uuidString
        try MainThreadWork.step("delete-session.rows") {
            try database.inTransaction {
                try database.run("DELETE FROM turn_checkpoints WHERE session_id = ?", [.text(sid)])
                try database.run("DELETE FROM messages_fts WHERE session_id = ?", [.text(sid)])
                try database.run("DELETE FROM handoffs_fts WHERE target_id = ? OR child_id = ?", [.text(sid), .text(sid)])
                try database.run("DELETE FROM handoffs WHERE target_id = ? OR child_id = ?", [.text(sid), .text(sid)])
                try database.run("DELETE FROM idempotency_keys WHERE session_id = ?", [.text(sid)])
                try database.run("DELETE FROM session_events WHERE session_id = ?", [.text(sid)])
                try database.run("DELETE FROM messages WHERE session_id = ?", [.text(sid)])
                try database.run("DELETE FROM sessions WHERE id = ?", [.text(sid)])
                noteSessionRowDeleted(sessionID)
            }
        }
        // Scrub any >64 KB external blob files orphaned by deleting this session, behind the
        // caller: the scan reads every row that can reference a blob (seconds on a large, cold
        // database), and Home retires its background runs on the main thread. Metadata stays
        // intact for retry if an unlink fails.
        pruneBlobsInBackground()
    }

    // MARK: - Unified Durable Session Events (`session_events`)

    /// Appends one durable event to `session_events` with a strictly monotonic per-session `seq`.
    /// Flushes any pending coalesced streamed text for `sessionID` first so ordering is exact.
    @discardableResult
    func appendSessionEvent(
        sessionID: UUID,
        runID: UUID,
        kind: String,
        timestamp: Date = Date(),
        messageID: UUID? = nil,
        payloadData: Data,
        sseEvent: String? = nil,
        sseJSON: String? = nil,
        explicitSeq: UInt64? = nil,
        flushPendingStream: Bool = true
    ) throws -> UInt64 {
        guard !isWriteBlocked(sessionID) else { return 0 }
        if flushPendingStream {
            flushStreamedText(for: sessionID)
        }
        let seq: UInt64
        if let explicitSeq, explicitSeq > 0 {
            seq = explicitSeq
            advanceSeqFloor(for: sessionID, to: seq)
        } else {
            seq = allocateSeq(for: sessionID)
        }
        return try writeSessionEventRow(
            sessionID: sessionID,
            seq: seq,
            runID: runID,
            kind: kind,
            timestamp: timestamp,
            messageID: messageID,
            payloadData: payloadData,
            sseEvent: sseEvent,
            sseJSON: sseJSON
        )
    }

    private func writeSessionEventRow(
        sessionID: UUID,
        seq: UInt64,
        runID: UUID,
        kind: String,
        timestamp: Date,
        messageID: UUID?,
        payloadData: Data,
        sseEvent: String?,
        sseJSON: String?
    ) throws -> UInt64 {
        guard !isWriteBlocked(sessionID) else { return 0 }
        let redactedPayload = SecretRedaction.redact(payloadData)
        let redactedSSE = sseJSON.map { String(decoding: SecretRedaction.redact(Data($0.utf8)), as: UTF8.self) }
        let ts = timestamp.timeIntervalSince1970
        let sid = sessionID.uuidString
        try database.inTransaction {
            // Store the blob in the transaction that references it: a cleanup between the two
            // would see it unreferenced and delete it.
            let encoded = try database.encodePayload(redactedPayload, mimeType: "application/json")
            try ensureSessionRow(id: sessionID, now: timestamp)
            try database.run(
                """
                INSERT OR REPLACE INTO session_events(
                    session_id, seq, timestamp, run_id, kind, message_id,
                    payload_json, payload_blob_hash, sse_event, sse_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(sid),
                    .uint64(seq),
                    .double(ts),
                    .text(runID.uuidString),
                    .text(kind),
                    .optionalText(messageID?.uuidString),
                    .text(encoded.inline),
                    .optionalText(encoded.blobHash),
                    .optionalText(sseEvent),
                    .optionalText(redactedSSE),
                ]
            )
            try database.run(
                """
                UPDATE sessions
                SET last_seq = MAX(last_seq, ?), updated_at = MAX(updated_at, ?)
                WHERE id = ?
                """,
                [.uint64(seq), .double(ts), .text(sid)]
            )
            noteSessionUpdatedAtRaised(sessionID, to: ts)
        }
        return seq
    }

    /// Reads durable session events with `seq > afterSeq` in strictly ascending `seq` order.
    func sessionEvents(
        sessionID: UUID,
        afterSeq: UInt64 = 0,
        limit: Int? = nil
    ) throws -> [StoredSessionEvent] {
        guard !Self.isExcludedSession(sessionID) else { return [] }
        waitForTranscriptSaves(of: sessionID)
        flushStreamedText(for: sessionID)
        var events: [StoredSessionEvent] = []
        let sql: String
        var bindings: [StateDatabase.BindValue] = [.text(sessionID.uuidString), .uint64(afterSeq)]
        if let limit {
            sql = """
                SELECT seq, timestamp, run_id, kind, message_id, payload_json, payload_blob_hash, sse_event, sse_json
                FROM session_events
                WHERE session_id = ? AND seq > ?
                ORDER BY seq ASC
                LIMIT ?
                """
            bindings.append(.int(limit))
        } else {
            sql = """
                SELECT seq, timestamp, run_id, kind, message_id, payload_json, payload_blob_hash, sse_event, sse_json
                FROM session_events
                WHERE session_id = ? AND seq > ?
                ORDER BY seq ASC
                """
        }
        try database.query(sql, bindings) { row in
            let seq = StateDatabase.columnUInt64(row, 0)
            let ts = Date(timeIntervalSince1970: sqlite3_column_double(row, 1))
            let runID = UUID(uuidString: StateDatabase.columnText(row, 2)) ?? UUID()
            let kind = StateDatabase.columnText(row, 3)
            let messageID = StateDatabase.columnOptionalText(row, 4).flatMap(UUID.init(uuidString:))
            let inline = StateDatabase.columnText(row, 5)
            let blobHash = StateDatabase.columnOptionalText(row, 6)
            let sseEvent = StateDatabase.columnOptionalText(row, 7)
            let sseJSON = StateDatabase.columnOptionalText(row, 8)
            let data = try database.decodePayload(inline: inline, blobHash: blobHash)
            events.append(StoredSessionEvent(
                sessionID: sessionID,
                seq: seq,
                timestamp: ts,
                runID: runID,
                kind: kind,
                messageID: messageID,
                payload: data,
                sseEvent: sseEvent,
                sseJSON: sseJSON
            ))
        }
        return events
    }

    func minSessionEventSeq(for sessionID: UUID) -> UInt64? {
        guard !Self.isExcludedSession(sessionID) else { return nil }
        var minSeq: UInt64?
        try? database.query(
            "SELECT MIN(seq) FROM session_events WHERE session_id = ?",
            [.text(sessionID.uuidString)]
        ) { row in
            if sqlite3_column_type(row, 0) != SQLITE_NULL {
                minSeq = StateDatabase.columnUInt64(row, 0)
            }
        }
        return minSeq
    }

    /// Removes specific events (by `seq`) during message deletion while keeping `sessions.last_seq`
    /// strictly monotonic so future events never reuse deleted sequence numbers.
    @discardableResult
    func deleteSessionEvents(sessionID: UUID, seqs: [UInt64]) throws -> Int {
        guard !Self.isExcludedSession(sessionID), !seqs.isEmpty else { return 0 }
        flushStreamedText(for: sessionID)
        let sid = sessionID.uuidString
        try database.inTransaction {
            for seq in seqs {
                try database.run(
                    "DELETE FROM session_events WHERE session_id = ? AND seq = ?",
                    [.text(sid), .uint64(seq)]
                )
            }
        }
        return seqs.count
    }

    /// Deletes all `session_events` for `sessionID` (e.g. `RunJournal.remove`), keeping `sessions.last_seq`
    /// untouched if the session row remains.
    func clearSessionEvents(sessionID: UUID) throws {
        guard !Self.isExcludedSession(sessionID) else { return }
        discardPendingStream(for: sessionID)
        try database.run("DELETE FROM session_events WHERE session_id = ?", [.text(sessionID.uuidString)])
    }

    // MARK: - Coalesced LLM Streaming Checkpoints (~300 ms)

    /// Buffers a streamed LLM text delta for coalesced SQLite persistence (~300 ms window).
    /// Callers push the raw delta immediately over SSE with `seq`, while SQLite receives one
    /// consolidated `output` checkpoint + message row update per interval (or immediately on
    /// tool boundaries, message creation/deletion, queue edits, or turn end).
    func bufferStreamedText(
        sessionID: UUID,
        runID: UUID,
        messageID: UUID,
        delta: String,
        offset: Int,
        author: String? = nil,
        seq: UInt64
    ) {
        guard !isWriteBlocked(sessionID), !delta.isEmpty else { return }
        advanceSeqFloor(for: sessionID, to: seq)
        streamQueue.async { [self] in
            if var existing = self.pendingStreams[sessionID] {
                if existing.messageID == messageID && existing.runID == runID {
                    existing.text += delta
                    existing.maxSeq = max(existing.maxSeq, seq)
                    self.pendingStreams[sessionID] = existing
                    return
                }
                // Message or run boundary changed: flush prior checkpoint immediately first.
                self.flushStreamLocked(sessionID: sessionID)
            }
            self.pendingStreams[sessionID] = PendingStreamCheckpoint(
                sessionID: sessionID,
                runID: runID,
                messageID: messageID,
                author: author,
                startOffset: max(0, offset),
                text: delta,
                maxSeq: seq,
                timestamp: Date()
            )
            self.armStreamTimerLocked(for: sessionID)
        }
    }

    /// Synchronously flushes any buffered streamed text for `sessionID` into SQLite.
    func flushStreamedText(for sessionID: UUID) {
        guard !Self.isExcludedSession(sessionID) else { return }
        streamQueue.sync {
            flushStreamLocked(sessionID: sessionID)
        }
    }

    /// Synchronously flushes all buffered streamed text across all sessions (shutdown / export).
    /// Transcript saves still running finish first: each one flushes its tab's text itself.
    func flushAllStreamedText() {
        waitForTranscriptSaves()
        streamQueue.sync {
            for sessionID in Array(pendingStreams.keys) {
                flushStreamLocked(sessionID: sessionID)
            }
        }
    }

    func discardPendingStream(for sessionID: UUID) {
        streamQueue.sync {
            streamTimers.removeValue(forKey: sessionID)?.cancel()
            pendingStreams.removeValue(forKey: sessionID)
        }
    }

    private func armStreamTimerLocked(for sessionID: UUID) {
        guard streamTimers[sessionID] == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: streamQueue)
        let delayNS = Int(max(0.01, streamCoalesceInterval) * 1_000_000_000)
        timer.schedule(deadline: .now() + .nanoseconds(delayNS))
        timer.setEventHandler { [weak self] in
            self?.flushStreamLocked(sessionID: sessionID)
        }
        streamTimers[sessionID] = timer
        timer.resume()
    }

    private func flushStreamLocked(sessionID: UUID) {
        streamTimers.removeValue(forKey: sessionID)?.cancel()
        guard let pending = pendingStreams.removeValue(forKey: sessionID),
              !isWriteBlocked(sessionID),
              !pending.text.isEmpty else { return }

        // Build RunJournal-compatible JSON payload for the coalesced output event.
        var eventObject: [String: Any] = [
            "schemaVersion": 1,
            "sequence": Int(pending.maxSeq),
            "timestamp": ISO8601DateFormatter().string(from: pending.timestamp),
            "sessionID": pending.sessionID.uuidString,
            "runID": pending.runID.uuidString,
            "kind": "output",
            "messageID": pending.messageID.uuidString,
            "role": "assistant",
            "text": pending.text,
            "channel": "text",
        ]
        if let author = pending.author { eventObject["author"] = author }
        let sseObj: [String: Any] = [
            "sessionID": pending.sessionID.uuidString,
            "messageID": pending.messageID.uuidString,
            "delta": pending.text,
            "offset": pending.startOffset,
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: eventObject, options: [.sortedKeys]),
              let sseData = try? JSONSerialization.data(withJSONObject: sseObj, options: [.sortedKeys]),
              let sseJSON = String(data: sseData, encoding: .utf8) else { return }

        _ = try? writeSessionEventRow(
            sessionID: pending.sessionID,
            seq: pending.maxSeq,
            runID: pending.runID,
            kind: "output",
            timestamp: pending.timestamp,
            messageID: pending.messageID,
            payloadData: payloadData,
            sseEvent: "textDelta",
            sseJSON: sseJSON
        )
    }

    // MARK: - Messages (Incremental Upsert + FTS5 Sync)

    /// Returns message IDs whose persisted row `seq` exceeds `afterSeq` (uses `idx_messages_session_seq`),
    /// ensuring `?afterSeq=` delta sync never skips newly saved prompts/handoffs that had no `sse_*` event.
    func messageIDsModifiedAfterSeq(sessionID: UUID, afterSeq: UInt64) -> Set<UUID> {
        guard !Self.isExcludedSession(sessionID) else { return [] }
        waitForTranscriptSaves(of: sessionID)
        var ids: Set<UUID> = []
        try? database.query(
            "SELECT id FROM messages WHERE session_id = ? AND seq > ?",
            [.text(sessionID.uuidString), .uint64(afterSeq)]
        ) { row in
            if let id = UUID(uuidString: StateDatabase.columnText(row, 0)) {
                ids.insert(id)
            }
        }
        return ids
    }

    func loadMessageRows(sessionID: UUID, limit: Int? = nil) throws -> [MessageRow] {
        guard !Self.isExcludedSession(sessionID) else { return [] }
        waitForTranscriptSaves(of: sessionID)
        var rows: [MessageRow] = []
        let sql: String
        var bindings: [StateDatabase.BindValue] = [.text(sessionID.uuidString)]
        if let limit {
            // Load the newest `limit` messages while returning them in ascending ordinal order.
            sql = """
                SELECT id, ordinal, role, text, author, run_id, thread_id,
                       created_at, completed_at, updated_at, seq, payload_json, payload_blob_hash
                FROM (
                    SELECT id, ordinal, role, text, author, run_id, thread_id,
                           created_at, completed_at, updated_at, seq, payload_json, payload_blob_hash
                    FROM messages
                    WHERE session_id = ?
                    ORDER BY ordinal DESC
                    LIMIT ?
                )
                ORDER BY ordinal ASC
                """
            bindings.append(.int(limit))
        } else {
            sql = """
                SELECT id, ordinal, role, text, author, run_id, thread_id,
                       created_at, completed_at, updated_at, seq, payload_json, payload_blob_hash
                FROM messages
                WHERE session_id = ?
                ORDER BY ordinal ASC
                """
        }
        try database.query(sql, bindings) { row in
            guard let id = UUID(uuidString: StateDatabase.columnText(row, 0)) else { return }
            let ordinal = Int(StateDatabase.columnInt64(row, 1))
            let role = StateDatabase.columnText(row, 2)
            let text = StateDatabase.columnText(row, 3)
            let author = StateDatabase.columnOptionalText(row, 4)
            let runID = StateDatabase.columnOptionalText(row, 5).flatMap(UUID.init(uuidString:))
            let threadID = StateDatabase.columnOptionalText(row, 6).flatMap(UUID.init(uuidString:))
            let createdAt = StateDatabase.columnOptionalDouble(row, 7).map(Date.init(timeIntervalSince1970:))
            let completedAt = StateDatabase.columnOptionalDouble(row, 8).map(Date.init(timeIntervalSince1970:))
            let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(row, 9))
            let seq = StateDatabase.columnUInt64(row, 10)
            let inline = StateDatabase.columnText(row, 11)
            let blobHash = StateDatabase.columnOptionalText(row, 12)
            let payload = try database.decodePayload(inline: inline, blobHash: blobHash)
            rows.append(MessageRow(
                id: id,
                sessionID: sessionID,
                ordinal: ordinal,
                role: role,
                text: text,
                author: author,
                runID: runID,
                threadID: threadID,
                createdAt: createdAt,
                completedAt: completedAt,
                updatedAt: updatedAt,
                seq: seq,
                payload: payload
            ))
        }
        return rows
    }

    /// Incrementally synchronizes a session's messages into `messages` and `messages_fts` inside
    /// a single ACID transaction: unchanged messages are skipped, changed/new messages are upserted
    /// (with > 64 KB payloads offloaded to disk blobs), and deleted messages are removed.
    @discardableResult
    func saveMessageRows(
        sessionID: UUID,
        rows: [MessageRow],
        sessionTitle: String? = nil,
        isHomeRun: Bool = false,
        specialistAgentID: UUID? = nil,
        preserveEarlierMessages: Bool = false,
        now: Date = Date()
    ) throws -> Int {
        guard !isWriteBlocked(sessionID) else { return 0 }
        waitForTranscriptSaves(of: sessionID)
        flushStreamedText(for: sessionID)
        let sid = sessionID.uuidString
        var writtenCount = 0
        try database.inTransaction {
            try ensureSessionRow(
                id: sessionID,
                title: sessionTitle,
                isHomeRun: isHomeRun,
                specialistAgentID: specialistAgentID,
                now: now
            )
            // Read existing rows' fingerprints so unchanged history messages aren't rewritten.
            var existing: [String: (ordinal: Int, payload: String, blobHash: String?)] = [:]
            try database.query(
                "SELECT id, ordinal, payload_json, payload_blob_hash FROM messages WHERE session_id = ?",
                [.text(sid)]
            ) { row in
                existing[StateDatabase.columnText(row, 0)] = (
                    Int(StateDatabase.columnInt64(row, 1)),
                    StateDatabase.columnText(row, 2),
                    StateDatabase.columnOptionalText(row, 3)
                )
            }
            let incomingIDs = Set(rows.map { $0.id.uuidString })
            if !preserveEarlierMessages {
                for oldID in existing.keys where !incomingIDs.contains(oldID) {
                    try database.run("DELETE FROM messages WHERE id = ? AND session_id = ?", [.text(oldID), .text(sid)])
                    try database.run("DELETE FROM messages_fts WHERE message_id = ? AND session_id = ?", [.text(oldID), .text(sid)])
                    writtenCount += 1
                }
            }
            let baseOrdinal: Int
            if preserveEarlierMessages, let firstID = rows.first?.id.uuidString, let prev = existing[firstID] {
                baseOrdinal = prev.ordinal
            } else if preserveEarlierMessages {
                baseOrdinal = (existing.values.map(\.ordinal).max() ?? -1) + 1
            } else {
                baseOrdinal = 0
            }
            let ts = now.timeIntervalSince1970
            var allocatedWriteSeq: UInt64?
            for (idx, item) in rows.enumerated() {
                let idStr = item.id.uuidString
                let ordinal = baseOrdinal + idx
                let redactedPayload = SecretRedaction.redact(item.payload)
                let redactedText = SecretRedaction.redact(item.text)
                let redactedAuthor = item.author.map(SecretRedaction.redact)
                let encoded = try database.encodePayload(redactedPayload, mimeType: "application/json")
                if let old = existing[idStr],
                   old.ordinal == ordinal,
                   old.payload == encoded.inline,
                   old.blobHash == encoded.blobHash {
                    continue
                }
                let seq: UInt64
                if item.seq > 0 {
                    seq = item.seq
                } else if let existingWriteSeq = allocatedWriteSeq {
                    seq = existingWriteSeq
                } else {
                    let fresh = allocateSeq(for: sessionID)
                    allocatedWriteSeq = fresh
                    seq = fresh
                }
                try database.run(
                    """
                    INSERT OR REPLACE INTO messages(
                        id, session_id, ordinal, role, text, author, run_id, thread_id,
                        created_at, completed_at, updated_at, seq, payload_json, payload_blob_hash
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(idStr),
                        .text(sid),
                        .int(ordinal),
                        .text(item.role),
                        .text(redactedText),
                        .optionalText(redactedAuthor),
                        .optionalText(item.runID?.uuidString),
                        .optionalText(item.threadID?.uuidString),
                        .optionalDouble(item.createdAt?.timeIntervalSince1970),
                        .optionalDouble(item.completedAt?.timeIntervalSince1970),
                        .double(ts),
                        .uint64(seq),
                        .text(encoded.inline),
                        .optionalText(encoded.blobHash),
                    ]
                )
                // Deleting by message ID walks the whole search index; a new message isn't in it.
                if existing[idStr] != nil {
                    try database.run(
                        "DELETE FROM messages_fts WHERE message_id = ? AND session_id = ?",
                        [.text(idStr), .text(sid)]
                    )
                }
                if !redactedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   item.role != "freshStart" {
                    try database.run(
                        """
                        INSERT INTO messages_fts(body, author, session_id, message_id, role, created_at)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """,
                        [
                            .text(redactedText),
                            .text(redactedAuthor ?? ""),
                            .text(sid),
                            .text(idStr),
                            .text(item.role),
                            .double((item.createdAt ?? now).timeIntervalSince1970),
                        ]
                    )
                }
                writtenCount += 1
            }
            if writtenCount > 0 {
                if let writeSeq = allocatedWriteSeq, writeSeq > 0 {
                    try database.run(
                        "UPDATE sessions SET updated_at = MAX(updated_at, ?), last_seq = MAX(last_seq, ?) WHERE id = ?",
                        [.double(ts), .uint64(writeSeq), .text(sid)]
                    )
                } else {
                    try database.run(
                        "UPDATE sessions SET updated_at = MAX(updated_at, ?) WHERE id = ?",
                        [.double(ts), .text(sid)]
                    )
                }
                noteSessionUpdatedAtRaised(sessionID, to: ts)
            }
        }
        return writtenCount
    }

    func deleteMessages(sessionID: UUID, ids: [UUID]) throws {
        guard !Self.isExcludedSession(sessionID), !ids.isEmpty else { return }
        waitForTranscriptSaves(of: sessionID)
        flushStreamedText(for: sessionID)
        let sid = sessionID.uuidString
        try database.inTransaction {
            for id in ids {
                let idStr = id.uuidString
                try database.run("DELETE FROM messages WHERE id = ? AND session_id = ?", [.text(idStr), .text(sid)])
                try database.run("DELETE FROM messages_fts WHERE message_id = ? AND session_id = ?", [.text(idStr), .text(sid)])
            }
        }
    }

    // MARK: - Idempotency Keys

    func loadIdempotencyRows(since cutoff: Date) throws -> [IdempotencyRow] {
        var rows: [IdempotencyRow] = []
        try database.query(
            """
            SELECT session_id, client_message_id, request_digest, message_id, queued, accepted_at
            FROM idempotency_keys
            WHERE accepted_at >= ?
            ORDER BY accepted_at ASC
            """,
            [.double(cutoff.timeIntervalSince1970)]
        ) { row in
            guard let sessionID = UUID(uuidString: StateDatabase.columnText(row, 0)),
                  !Self.isExcludedSession(sessionID),
                  let clientMessageID = UUID(uuidString: StateDatabase.columnText(row, 1)) else { return }
            rows.append(IdempotencyRow(
                sessionID: sessionID,
                clientMessageID: clientMessageID,
                requestDigest: StateDatabase.columnText(row, 2),
                messageID: StateDatabase.columnOptionalText(row, 3).flatMap(UUID.init(uuidString:)),
                queued: StateDatabase.columnInt64(row, 4) != 0,
                acceptedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 5))
            ))
        }
        return rows
    }

    func upsertIdempotencyRow(_ row: IdempotencyRow) throws {
        guard !isWriteBlocked(row.sessionID) else { return }
        try database.run(
            """
            INSERT OR REPLACE INTO idempotency_keys(
                session_id, client_message_id, request_digest, message_id, queued, accepted_at
            ) VALUES (?, ?, ?, ?, ?, ?)
            """,
            [
                .text(row.sessionID.uuidString),
                .text(row.clientMessageID.uuidString),
                .text(row.requestDigest),
                .optionalText(row.messageID?.uuidString),
                .bool(row.queued),
                .double(row.acceptedAt.timeIntervalSince1970),
            ]
        )
    }

    func deleteIdempotencyRows(for sessionID: UUID) throws {
        try database.run("DELETE FROM idempotency_keys WHERE session_id = ?", [.text(sessionID.uuidString)])
    }

    func pruneIdempotencyRows(cutoff: Date, maxRecords: Int) throws {
        try database.inTransaction {
            try database.run(
                "DELETE FROM idempotency_keys WHERE accepted_at < ?",
                [.double(cutoff.timeIntervalSince1970)]
            )
            var count: Int64 = 0
            try database.query("SELECT COUNT(*) FROM idempotency_keys") { row in
                count = StateDatabase.columnInt64(row, 0)
            }
            if count > Int64(maxRecords) {
                let overflow = Int(count) - maxRecords
                try database.run(
                    """
                    DELETE FROM idempotency_keys
                    WHERE rowid IN (
                        SELECT rowid FROM idempotency_keys
                        ORDER BY accepted_at ASC
                        LIMIT ?
                    )
                    """,
                    [.int(overflow)]
                )
            }
        }
    }
}
