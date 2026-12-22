import Foundation
import SQLite3

/// Typed Codable domain operations on `StateStore` for transcripts, Home tasks & workspace records,
/// artifacts, handoffs, background runs/jobs, and idempotency records.
extension StateStore {
    private static let domainEncoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()

    private static let domainDecoder = JSONDecoder()

    // MARK: - Chat Messages

    func loadMessages(sessionID: UUID, limit: Int? = nil) throws -> [ChatMessage] {
        guard !Self.isExcludedSession(sessionID) else { return [] }
        let rows = try loadMessageRows(sessionID: sessionID, limit: limit)
        return rows.compactMap { row in
            try? Self.domainDecoder.decode(ChatMessage.self, from: row.payload)
        }
    }

    @discardableResult
    func saveMessages(
        sessionID: UUID,
        messages: [ChatMessage],
        sessionTitle: String? = nil,
        isHomeRun: Bool = false,
        specialistAgentID: UUID? = nil,
        preserveEarlierMessages: Bool = false,
        explicitSeq: UInt64? = nil,
        now: Date = Date()
    ) throws -> Int {
        guard !Self.isExcludedSession(sessionID) else { return 0 }
        let rowSeq = explicitSeq ?? 0
        let rows: [MessageRow] = try messages.enumerated().map { index, msg in
            let data = try Self.domainEncoder.encode(msg)
            return MessageRow(
                id: msg.id,
                sessionID: sessionID,
                ordinal: index,
                role: msg.role.rawValue,
                text: msg.text,
                author: msg.author,
                runID: msg.runID,
                threadID: msg.threadID,
                createdAt: msg.createdAt,
                completedAt: msg.completedAt,
                updatedAt: now,
                seq: rowSeq,
                payload: data
            )
        }
        return try saveMessageRows(
            sessionID: sessionID,
            rows: rows,
            sessionTitle: sessionTitle,
            isHomeRun: isHomeRun,
            specialistAgentID: specialistAgentID,
            preserveEarlierMessages: preserveEarlierMessages,
            now: now
        )
    }

    func countMessages(sessionID: UUID) -> Int {
        guard !Self.isExcludedSession(sessionID) else { return 0 }
        waitForTranscriptSaves(of: sessionID)
        var count = 0
        try? database.query(
            "SELECT COUNT(*) FROM messages WHERE session_id = ?",
            [.text(sessionID.uuidString)]
        ) { row in
            count = Int(StateDatabase.columnInt64(row, 0))
        }
        return count
    }

    // MARK: - Home Tasks & Normalized Workspace Records

    func loadTasks() throws -> [CantripHomeTask] {
        var tasks: [CantripHomeTask] = []
        var recordsByTask: [UUID: [CantripHomeTaskRecord]] = [:]

        try database.query(
            """
            SELECT id, task_id, values_json, values_blob_hash, created_at, updated_at
            FROM workspace_records
            ORDER BY task_id ASC, position ASC
            """
        ) { row in
            guard let id = UUID(uuidString: StateDatabase.columnText(row, 0)),
                  let taskID = UUID(uuidString: StateDatabase.columnText(row, 1)) else { return }
            let inline = StateDatabase.columnText(row, 2)
            let blobHash = StateDatabase.columnOptionalText(row, 3)
            let data = try database.decodePayload(inline: inline, blobHash: blobHash)
            let values = (try? Self.domainDecoder.decode([String: String].self, from: data)) ?? [:]
            let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(row, 4))
            let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(row, 5))
            recordsByTask[taskID, default: []].append(
                CantripHomeTaskRecord(id: id, values: values, createdAt: createdAt, updatedAt: updatedAt)
            )
        }

        try database.query(
            """
            SELECT payload_json, payload_blob_hash
            FROM tasks
            ORDER BY position ASC
            """
        ) { row in
            let inline = StateDatabase.columnText(row, 0)
            let blobHash = StateDatabase.columnOptionalText(row, 1)
            let data = try database.decodePayload(inline: inline, blobHash: blobHash)
            var task = try Self.domainDecoder.decode(CantripHomeTask.self, from: data)
            if var workspace = task.workspace {
                workspace.records = recordsByTask[task.id] ?? workspace.records
                task.workspace = workspace
            }
            tasks.append(task)
        }
        return tasks
    }

    func hasTasks() -> Bool {
        var count: Int64 = 0
        try? database.query("SELECT COUNT(*) FROM tasks") { row in
            count = StateDatabase.columnInt64(row, 0)
        }
        return count > 0
    }

    /// Saves the full task list transactionally, normalizing every workspace's records into
    /// `workspace_records` and keeping `workspace_records_fts` synchronized.
    func saveTasks(_ tasks: [CantripHomeTask]) throws {
        try database.inTransaction {
            let incomingTaskIDs = Set(tasks.map { $0.id.uuidString })
            var existingTaskIDs: [String] = []
            try database.query("SELECT id FROM tasks") { row in
                existingTaskIDs.append(StateDatabase.columnText(row, 0))
            }
            for oldID in existingTaskIDs where !incomingTaskIDs.contains(oldID) {
                try database.run("DELETE FROM workspace_records_fts WHERE task_id = ?", [.text(oldID)])
                try database.run("DELETE FROM workspace_records WHERE task_id = ?", [.text(oldID)])
                try database.run("DELETE FROM tasks WHERE id = ?", [.text(oldID)])
            }
            for (position, task) in tasks.enumerated() {
                try upsertTaskLocked(task, position: position, syncRecords: true)
            }
        }
    }

    /// Saves a single task and (optionally) its workspace records without touching other tasks.
    func saveTask(_ task: CantripHomeTask, position: Int, syncRecords: Bool = true) throws {
        try database.inTransaction {
            try upsertTaskLocked(task, position: position, syncRecords: syncRecords)
        }
    }

    /// Reorders tasks in O(T) tiny integer updates without re-encoding records or payloads.
    func reorderTasks(ids: [UUID]) throws {
        try database.inTransaction {
            for (position, id) in ids.enumerated() {
                try database.run(
                    "UPDATE tasks SET position = ? WHERE id = ?",
                    [.int(position), .text(id.uuidString)]
                )
            }
        }
    }

    func deleteTask(id: UUID) throws {
        let tid = id.uuidString
        try database.inTransaction {
            try database.run("DELETE FROM workspace_records_fts WHERE task_id = ?", [.text(tid)])
            try database.run("DELETE FROM workspace_records WHERE task_id = ?", [.text(tid)])
            try database.run("DELETE FROM tasks WHERE id = ?", [.text(tid)])
        }
    }

    /// O(1) incremental workspace record upsert (shifts position to 0, updates only this record
    /// and its `workspace_records_fts` entry inside a single WAL transaction).
    func upsertWorkspaceRecord(
        taskID: UUID,
        taskTitle: String,
        titleField: String?,
        record: CantripHomeTaskRecord,
        moveToFront: Bool = true,
        taskUpdatedAt: Date = Date()
    ) throws {
        let tid = taskID.uuidString
        let rid = record.id.uuidString
        try database.inTransaction {
            if moveToFront {
                try database.run(
                    "UPDATE workspace_records SET position = position + 1 WHERE task_id = ? AND id != ?",
                    [.text(tid), .text(rid)]
                )
            }
            try upsertWorkspaceRecordRowLocked(
                taskID: tid,
                taskTitle: taskTitle,
                titleField: titleField,
                record: record,
                position: 0
            )
            try database.run(
                "UPDATE tasks SET updated_at = ? WHERE id = ?",
                [.double(taskUpdatedAt.timeIntervalSince1970), .text(tid)]
            )
        }
    }

    /// O(1) incremental workspace record deletion.
    func deleteWorkspaceRecord(taskID: UUID, recordID: UUID, taskUpdatedAt: Date = Date()) throws {
        let tid = taskID.uuidString
        let rid = recordID.uuidString
        try database.inTransaction {
            try database.run(
                "DELETE FROM workspace_records WHERE id = ? AND task_id = ?",
                [.text(rid), .text(tid)]
            )
            try database.run(
                "DELETE FROM workspace_records_fts WHERE record_id = ? AND task_id = ?",
                [.text(rid), .text(tid)]
            )
            try database.run(
                "UPDATE tasks SET updated_at = ? WHERE id = ?",
                [.double(taskUpdatedAt.timeIntervalSince1970), .text(tid)]
            )
        }
    }

    private func upsertTaskLocked(_ task: CantripHomeTask, position: Int, syncRecords: Bool) throws {
        let tid = task.id.uuidString
        // Store task shell without inline records so tasks.payload_json stays tiny (~1-3 KB).
        var shell = task
        let records = task.workspace?.records ?? []
        let titleField = task.workspace?.list.titleField
        if var ws = shell.workspace {
            ws.records = []
            shell.workspace = ws
        }
        let payloadData = try Self.domainEncoder.encode(shell)
        let encoded = try database.encodePayload(payloadData, mimeType: "application/json")
        try database.run(
            """
            INSERT OR REPLACE INTO tasks(
                id, position, title, prompt, enabled, state, has_schedule,
                next_run_at, last_run_at, owner_agent_id, created_at, updated_at,
                payload_json, payload_blob_hash
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(tid),
                .int(position),
                .text(task.title),
                .text(task.prompt),
                .bool(task.enabled),
                .text(task.state.rawValue),
                .bool(task.isScheduled),
                .optionalDouble(task.nextRunAt?.timeIntervalSince1970),
                .optionalDouble(task.lastRunAt?.timeIntervalSince1970),
                .optionalText(task.ownerAgentID?.uuidString),
                .double(task.createdAt.timeIntervalSince1970),
                .double(task.updatedAt.timeIntervalSince1970),
                .text(encoded.inline),
                .optionalText(encoded.blobHash),
            ]
        )

        guard syncRecords else { return }
        if task.workspace == nil {
            try database.run("DELETE FROM workspace_records_fts WHERE task_id = ?", [.text(tid)])
            try database.run("DELETE FROM workspace_records WHERE task_id = ?", [.text(tid)])
            return
        }

        // Diff existing records for this task to avoid rewriting unchanged rows.
        var existing: [String: (position: Int, valuesInline: String, blobHash: String?, updatedAt: Double)] = [:]
        try database.query(
            "SELECT id, position, values_json, values_blob_hash, updated_at FROM workspace_records WHERE task_id = ?",
            [.text(tid)]
        ) { row in
            existing[StateDatabase.columnText(row, 0)] = (
                Int(StateDatabase.columnInt64(row, 1)),
                StateDatabase.columnText(row, 2),
                StateDatabase.columnOptionalText(row, 3),
                sqlite3_column_double(row, 4)
            )
        }
        let incomingIDs = Set(records.map { $0.id.uuidString })
        for oldID in existing.keys where !incomingIDs.contains(oldID) {
            try database.run("DELETE FROM workspace_records WHERE id = ? AND task_id = ?", [.text(oldID), .text(tid)])
            try database.run("DELETE FROM workspace_records_fts WHERE record_id = ? AND task_id = ?", [.text(oldID), .text(tid)])
        }
        for (recPos, record) in records.enumerated() {
            let valuesData = try Self.domainEncoder.encode(record.values)
            let enc = try database.encodePayload(valuesData, mimeType: "application/json")
            let rid = record.id.uuidString
            if let old = existing[rid],
               old.position == recPos,
               old.valuesInline == enc.inline,
               old.blobHash == enc.blobHash,
               abs(old.updatedAt - record.updatedAt.timeIntervalSince1970) < 0.001 {
                continue
            }
            try upsertWorkspaceRecordRowLocked(
                taskID: tid,
                taskTitle: task.title,
                titleField: titleField,
                record: record,
                position: recPos,
                preEncoded: enc
            )
        }
    }

    private func upsertWorkspaceRecordRowLocked(
        taskID: String,
        taskTitle: String,
        titleField: String?,
        record: CantripHomeTaskRecord,
        position: Int,
        preEncoded: (inline: String, blobHash: String?)? = nil
    ) throws {
        let rid = record.id.uuidString
        let enc: (inline: String, blobHash: String?)
        if let preEncoded {
            enc = preEncoded
        } else {
            let data = try Self.domainEncoder.encode(record.values)
            enc = try database.encodePayload(data, mimeType: "application/json")
        }
        let title = (titleField.flatMap { record.values[$0] } ?? record.values.values.first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let body = record.values.keys.sorted()
            .compactMap { key -> String? in
                guard let v = record.values[key], !v.isEmpty else { return nil }
                return "\(key): \(v)"
            }
            .joined(separator: "\n")

        try database.run(
            """
            INSERT OR REPLACE INTO workspace_records(
                id, task_id, position, title, body_text, values_json, values_blob_hash,
                created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(rid),
                .text(taskID),
                .int(position),
                .text(title),
                .text(body),
                .text(enc.inline),
                .optionalText(enc.blobHash),
                .double(record.createdAt.timeIntervalSince1970),
                .double(record.updatedAt.timeIntervalSince1970),
            ]
        )
        try database.run(
            "DELETE FROM workspace_records_fts WHERE record_id = ? AND task_id = ?",
            [.text(rid), .text(taskID)]
        )
        try database.run(
            """
            INSERT INTO workspace_records_fts(title, body, task_title, task_id, record_id, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            [
                .text(title),
                .text(body),
                .text(taskTitle),
                .text(taskID),
                .text(rid),
                .double(record.updatedAt.timeIntervalSince1970),
            ]
        )
    }

    // MARK: - Home Artifacts

    func loadArtifacts() throws -> [CantripHomeArtifact] {
        var items: [CantripHomeArtifact] = []
        try database.query(
            """
            SELECT id, title, relative_path, kind, mime_type, size_bytes, created_at
            FROM artifacts
            ORDER BY created_at DESC
            """
        ) { row in
            guard let id = UUID(uuidString: StateDatabase.columnText(row, 0)) else { return }
            items.append(CantripHomeArtifact(
                id: id,
                title: StateDatabase.columnText(row, 1),
                relativePath: StateDatabase.columnText(row, 2),
                kind: StateDatabase.columnText(row, 3),
                mimeType: StateDatabase.columnText(row, 4),
                size: Int(StateDatabase.columnInt64(row, 5)),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 6))
            ))
        }
        return items
    }

    func saveArtifacts(_ artifacts: [CantripHomeArtifact]) throws {
        try database.inTransaction {
            try database.run("DELETE FROM artifacts")
            for item in artifacts {
                try database.run(
                    """
                    INSERT OR REPLACE INTO artifacts(
                        id, title, relative_path, kind, mime_type, size_bytes, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(item.id.uuidString),
                        .text(item.title),
                        .text(item.relativePath),
                        .text(item.kind),
                        .text(item.mimeType),
                        .int(item.size),
                        .double(item.createdAt.timeIntervalSince1970),
                    ]
                )
            }
        }
    }

    // MARK: - Background Runs & Jobs

    func loadBackgroundRuns() throws -> [CantripHomeBackgroundRun] {
        var runs: [CantripHomeBackgroundRun] = []
        try database.query(
            "SELECT payload_json, payload_blob_hash FROM background_runs ORDER BY position ASC"
        ) { row in
            let data = try database.decodePayload(
                inline: StateDatabase.columnText(row, 0),
                blobHash: StateDatabase.columnOptionalText(row, 1)
            )
            runs.append(try Self.domainDecoder.decode(CantripHomeBackgroundRun.self, from: data))
        }
        return runs
    }

    func hasBackgroundRuns() -> Bool {
        var count: Int64 = 0
        try? database.query("SELECT COUNT(*) FROM background_runs") { row in
            count = StateDatabase.columnInt64(row, 0)
        }
        return count > 0
    }

    func saveBackgroundRuns(_ runs: [CantripHomeBackgroundRun]) throws {
        try database.inTransaction {
            try database.run("DELETE FROM background_runs")
            for (pos, run) in runs.enumerated() {
                let data = try Self.domainEncoder.encode(run)
                let enc = try database.encodePayload(data, mimeType: "application/json")
                try database.run(
                    """
                    INSERT OR REPLACE INTO background_runs(
                        id, position, kind, task_id, label, status,
                        started_at, finished_at, payload_json, payload_blob_hash
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(run.id.uuidString),
                        .int(pos),
                        .text(run.kind.rawValue),
                        .optionalText(run.taskID?.uuidString),
                        .text(run.label),
                        .text(run.status),
                        .double(run.startedAt.timeIntervalSince1970),
                        .optionalDouble(run.finishedAt?.timeIntervalSince1970),
                        .text(enc.inline),
                        .optionalText(enc.blobHash),
                    ]
                )
            }
        }
    }

    func loadBackgroundJobs() throws -> [CantripHomeBackgroundJob] {
        var jobs: [CantripHomeBackgroundJob] = []
        try database.query(
            "SELECT payload_json, payload_blob_hash FROM background_jobs ORDER BY due_at ASC"
        ) { row in
            let data = try database.decodePayload(
                inline: StateDatabase.columnText(row, 0),
                blobHash: StateDatabase.columnOptionalText(row, 1)
            )
            jobs.append(try Self.domainDecoder.decode(CantripHomeBackgroundJob.self, from: data))
        }
        return jobs
    }

    func saveBackgroundJobs(_ jobs: [CantripHomeBackgroundJob]) throws {
        try database.inTransaction {
            try database.run("DELETE FROM background_jobs")
            for job in jobs {
                let data = try Self.domainEncoder.encode(job)
                let enc = try database.encodePayload(data, mimeType: "application/json")
                try database.run(
                    """
                    INSERT OR REPLACE INTO background_jobs(
                        id, kind, task_id, state, due_at, payload_json, payload_blob_hash
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(job.id.uuidString),
                        .text(job.kind.rawValue),
                        .optionalText(job.taskID?.uuidString),
                        .text(job.state.rawValue),
                        .double(job.dueAt.timeIntervalSince1970),
                        .text(enc.inline),
                        .optionalText(enc.blobHash),
                    ]
                )
            }
        }
    }

    // MARK: - Handoffs

    func loadHandoffs() throws -> [HandoffRecord] {
        var records: [HandoffRecord] = []
        try database.query(
            "SELECT payload_json, payload_blob_hash FROM handoffs ORDER BY created_at ASC"
        ) { row in
            let data = try database.decodePayload(
                inline: StateDatabase.columnText(row, 0),
                blobHash: StateDatabase.columnOptionalText(row, 1)
            )
            records.append(try Self.domainDecoder.decode(HandoffRecord.self, from: data))
        }
        return records
    }

    /// Backfills `handoffs_fts` once after a schema v1 -> v2 upgrade through the filtered and
    /// secret-redacted application path (deferred until `SecretRedaction.isLoaded` so Keychain
    /// secret masking is active before indexing). Also prunes any orphaned Private Local blobs.
    /// When the orphaned-blob cleanup that accompanies a handoff index sync runs.
    enum BlobPruneTiming {
        /// Before the sync returns.
        case inline
        /// On the store's maintenance queue, after the caller has moved on (retrieval: the scan
        /// reads every session event and a Home turn should not wait for it).
        case inBackground
    }

    func syncHandoffsFTSIfNeeded(requireMaskingReady: Bool = true, pruneBlobs: BlobPruneTiming = .inline) throws {
        // Always attempt orphaned blob cleanup first even if masking is unavailable or backfill ran.
        switch pruneBlobs {
        case .inline:
            do {
                _ = try database.pruneUnreferencedBlobs()
            } catch {
                Log.write("state-store: handoff blob prune deferred for retry: \(error.localizedDescription)")
            }
        case .inBackground:
            pruneBlobsInBackground()
        }
        guard !requireMaskingReady || SecretRedaction.isLoaded else { return }
        guard (try? database.meta("handoffs_fts_v2_synced")) != "1" else { return }
        let existing = try loadHandoffs()
        try saveHandoffs(existing)
        try database.setMeta("handoffs_fts_v2_synced", value: "1")
        _ = try database.pruneUnreferencedBlobs()
    }

    func saveHandoffs(_ records: [HandoffRecord]) throws {
        try database.inTransaction {
            try database.run("DELETE FROM handoffs_fts")
            try database.run("DELETE FROM handoffs")
            for record in records {
                guard !isWriteBlocked(record.targetID),
                      !(record.childID.map(isWriteBlocked) ?? false) else { continue }
                let redactedSummary = SecretRedaction.redact(record.summary)
                var cleanRecord = record
                cleanRecord.summary = redactedSummary
                cleanRecord.provedLater = record.provedLater?.map {
                    var item = $0
                    item.text = SecretRedaction.redact($0.text)
                    item.note = $0.note.map(SecretRedaction.redact)
                    return item
                }
                let data = try Self.domainEncoder.encode(cleanRecord)
                let enc = try database.encodePayload(data, mimeType: "application/json")
                try database.run(
                    """
                    INSERT OR REPLACE INTO handoffs(
                        id, source_kind, target_id, child_id, status, summary,
                        created_at, finished_at, payload_json, payload_blob_hash
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(record.id.uuidString),
                        .text(record.source.kind.rawValue),
                        .text(record.targetID.uuidString),
                        .optionalText(record.childID?.uuidString),
                        .text(record.status.rawValue),
                        .text(redactedSummary),
                        .double(record.createdAt.timeIntervalSince1970),
                        .optionalDouble(record.finishedAt?.timeIntervalSince1970),
                        .text(enc.inline),
                        .optionalText(enc.blobHash),
                    ]
                )
                try database.run(
                    """
                    INSERT INTO handoffs_fts(summary, status, source_kind, handoff_id, target_id, child_id, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    [
                        .text(redactedSummary),
                        .text(record.status.rawValue),
                        .text(record.source.kind.rawValue),
                        .text(record.id.uuidString),
                        .text(record.targetID.uuidString),
                        .text(record.childID?.uuidString ?? ""),
                        .double(record.createdAt.timeIntervalSince1970),
                    ]
                )
            }
            try database.setMeta("handoffs_fts_v2_synced", value: "1")
        }
    }
}
