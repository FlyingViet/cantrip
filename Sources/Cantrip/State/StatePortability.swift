import Foundation
import SQLite3

/// Clean machine-to-machine portability (`cantrip export <path>` / `cantrip import <path>`)
/// and optional legacy `tasks.json` compatibility export.
///
/// Strictly excludes Private Local (`ChatSession.privateLocalID`) and ephemeral private sessions.
/// Never moves `Cantrip Memory/`, `skills/`, or `rules/` (those remain plain files on disk).
enum StatePortability {
    static let archiveFormatVersion = 1

    struct Archive: Codable, Equatable {
        struct ExportedSession: Codable, Equatable {
            let id: UUID
            let title: String
            let customTitle: String?
            let workdir: String?
            let backend: String?
            let sectionID: UUID?
            let isLocked: Bool
            let isHomeRun: Bool
            let specialistAgentID: UUID?
            let metadataJSON: String?
            let lastSeq: UInt64
            let createdAt: Date
            let updatedAt: Date
            let messages: [ChatMessage]
            let events: [ExportedEvent]
        }

        struct ExportedEvent: Codable, Equatable {
            let seq: UInt64
            let timestamp: Date
            let runID: UUID
            let kind: String
            let messageID: UUID?
            let payloadBase64: String
            let sseEvent: String?
            let sseJSON: String?
        }

        let formatVersion: Int
        let schemaVersion: Int32
        let exportedAt: Date
        let sessions: [ExportedSession]
        let tasks: [CantripHomeTask]
        let artifacts: [CantripHomeArtifact]
        let handoffs: [HandoffRecord]
        let backgroundRuns: [CantripHomeBackgroundRun]
        let backgroundJobs: [CantripHomeBackgroundJob]
        let idempotencyKeys: [StateStore.IdempotencyRow]
    }

    struct Summary: Codable, Equatable, Sendable {
        let sessions: Int
        let messages: Int
        let events: Int
        let tasks: Int
        let workspaceRecords: Int
        let artifacts: Int
        let handoffs: Int
        let backgroundRuns: Int
        let backgroundJobs: Int
        let idempotencyKeys: Int
    }

    enum Failure: Error, LocalizedError {
        case unsupportedVersion(Int)
        case invalidArchive(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let v):
                return "Unsupported Cantrip export format version \(v) (supported: \(archiveFormatVersion))."
            case .invalidArchive(let detail):
                return "Invalid Cantrip export archive: \(detail)"
            }
        }
    }

    /// Exports all durable non-private state from `store` into a single portable JSON file at `destination`.
    @discardableResult
    static func export(
        from store: StateStore = .shared,
        to destination: URL,
        tasksJSONOnly: Bool = false
    ) throws -> Summary {
        store.flushAllStreamedText()
        store.database.checkpointWAL(truncate: false)

        let tasks = try store.loadTasks()
        if tasksJSONOnly {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = SecretRedaction.redact(try encoder.encode(tasks))
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: destination, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let recordCount = tasks.reduce(0) { $0 + ($1.workspace?.records.count ?? 0) }
            return Summary(
                sessions: 0, messages: 0, events: 0, tasks: tasks.count,
                workspaceRecords: recordCount, artifacts: 0, handoffs: 0,
                backgroundRuns: 0, backgroundJobs: 0, idempotencyKeys: 0
            )
        }

        var sessionRows: [StateStore.SessionRow] = []
        try store.database.query(
            """
            SELECT id, title, custom_title, workdir, backend, section_id, is_locked,
                   is_home_run, specialist_agent_id, metadata_json, last_seq, created_at, updated_at
            FROM sessions
            ORDER BY updated_at ASC
            """
        ) { row in
            guard let id = UUID(uuidString: StateDatabase.columnText(row, 0)),
                  !StateStore.isExcludedSession(id) else { return }
            sessionRows.append(StateStore.SessionRow(
                id: id,
                title: StateDatabase.columnText(row, 1),
                customTitle: StateDatabase.columnOptionalText(row, 2),
                workdir: StateDatabase.columnOptionalText(row, 3),
                backend: StateDatabase.columnOptionalText(row, 4),
                sectionID: StateDatabase.columnOptionalText(row, 5).flatMap(UUID.init(uuidString:)),
                isLocked: StateDatabase.columnInt64(row, 6) != 0,
                isHomeRun: StateDatabase.columnInt64(row, 7) != 0,
                specialistAgentID: StateDatabase.columnOptionalText(row, 8).flatMap(UUID.init(uuidString:)),
                metadataJSON: StateDatabase.columnOptionalText(row, 9),
                lastSeq: StateDatabase.columnUInt64(row, 10),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 11)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 12))
            ))
        }

        var exportedSessions: [Archive.ExportedSession] = []
        var totalMessages = 0
        var totalEvents = 0
        for s in sessionRows {
            let messages = try store.loadMessages(sessionID: s.id)
            let events = try store.sessionEvents(sessionID: s.id).map { ev in
                Archive.ExportedEvent(
                    seq: ev.seq,
                    timestamp: ev.timestamp,
                    runID: ev.runID,
                    kind: ev.kind,
                    messageID: ev.messageID,
                    payloadBase64: ev.payload.base64EncodedString(),
                    sseEvent: ev.sseEvent,
                    sseJSON: ev.sseJSON
                )
            }
            totalMessages += messages.count
            totalEvents += events.count
            exportedSessions.append(Archive.ExportedSession(
                id: s.id,
                title: s.title,
                customTitle: s.customTitle,
                workdir: s.workdir,
                backend: s.backend,
                sectionID: s.sectionID,
                isLocked: s.isLocked,
                isHomeRun: s.isHomeRun,
                specialistAgentID: s.specialistAgentID,
                metadataJSON: s.metadataJSON,
                lastSeq: max(s.lastSeq, events.last?.seq ?? 0),
                createdAt: s.createdAt,
                updatedAt: s.updatedAt,
                messages: messages,
                events: events
            ))
        }

        let artifacts = try store.loadArtifacts()
        let handoffs = try store.loadHandoffs()
        let backgroundRuns = try store.loadBackgroundRuns()
        let backgroundJobs = try store.loadBackgroundJobs()
        let idempotency = try store.loadIdempotencyRows(since: .distantPast)
        let schemaVersion = try store.database.schemaVersion()

        let archive = Archive(
            formatVersion: archiveFormatVersion,
            schemaVersion: schemaVersion,
            exportedAt: Date(),
            sessions: exportedSessions,
            tasks: tasks,
            artifacts: artifacts,
            handoffs: handoffs,
            backgroundRuns: backgroundRuns,
            backgroundJobs: backgroundJobs,
            idempotencyKeys: idempotency
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = SecretRedaction.redact(try encoder.encode(archive))
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)

        let totalRecords = tasks.reduce(0) { $0 + ($1.workspace?.records.count ?? 0) }
        return Summary(
            sessions: exportedSessions.count,
            messages: totalMessages,
            events: totalEvents,
            tasks: tasks.count,
            workspaceRecords: totalRecords,
            artifacts: artifacts.count,
            handoffs: handoffs.count,
            backgroundRuns: backgroundRuns.count,
            backgroundJobs: backgroundJobs.count,
            idempotencyKeys: idempotency.count
        )
    }

    /// Imports a portable archive created by `cantrip export` into `store` inside a single ACID
    /// transaction, rebuilding FTS5 indexes and advancing per-session monotonic `seq` floors.
    @discardableResult
    static func importArchive(
        from source: URL,
        into store: StateStore = .shared,
        replace: Bool = false
    ) throws -> Summary {
        let data = try Data(contentsOf: source)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archive: Archive
        do {
            archive = try decoder.decode(Archive.self, from: data)
        } catch {
            throw Failure.invalidArchive(error.localizedDescription)
        }
        guard archive.formatVersion == archiveFormatVersion else {
            throw Failure.unsupportedVersion(archive.formatVersion)
        }

        store.flushAllStreamedText()
        var importedSessions = 0
        var importedMessages = 0
        var importedEvents = 0

        try store.database.inTransaction {
            if replace {
                for table in [
                    "messages_fts", "workspace_records_fts", "idempotency_keys",
                    "session_events", "messages", "sessions",
                    "workspace_records", "tasks", "artifacts",
                    "handoffs", "background_runs", "background_jobs",
                ] {
                    try store.database.execute("DELETE FROM \(table)")
                }
                store.forgetAllSessionUpdatedAt()
            }

            // Sessions, messages (with messages_fts), and session_events
            for s in archive.sessions where !StateStore.isExcludedSession(s.id) {
                let row = StateStore.SessionRow(
                    id: s.id,
                    title: s.title,
                    customTitle: s.customTitle,
                    workdir: s.workdir,
                    backend: s.backend,
                    sectionID: s.sectionID,
                    isLocked: s.isLocked,
                    isHomeRun: s.isHomeRun,
                    specialistAgentID: s.specialistAgentID,
                    metadataJSON: s.metadataJSON,
                    lastSeq: s.lastSeq,
                    createdAt: s.createdAt,
                    updatedAt: s.updatedAt
                )
                try store.upsertSession(row)
                try store.saveMessages(
                    sessionID: s.id,
                    messages: s.messages,
                    sessionTitle: s.title,
                    isHomeRun: s.isHomeRun,
                    specialistAgentID: s.specialistAgentID,
                    preserveEarlierMessages: false,
                    explicitSeq: s.lastSeq,
                    now: s.updatedAt
                )
                for ev in s.events {
                    guard let payload = Data(base64Encoded: ev.payloadBase64) else { continue }
                    _ = try store.appendSessionEvent(
                        sessionID: s.id,
                        runID: ev.runID,
                        kind: ev.kind,
                        timestamp: ev.timestamp,
                        messageID: ev.messageID,
                        payloadData: payload,
                        sseEvent: ev.sseEvent,
                        sseJSON: ev.sseJSON,
                        explicitSeq: ev.seq,
                        flushPendingStream: false
                    )
                    importedEvents += 1
                }
                store.advanceSeqFloor(for: s.id, to: s.lastSeq)
                importedSessions += 1
                importedMessages += s.messages.count
            }

            // Tasks + workspace records (merge or replace)
            if replace {
                try store.saveTasks(archive.tasks)
            } else {
                var merged = try store.loadTasks()
                var indexByID = Dictionary(uniqueKeysWithValues: merged.enumerated().map { ($0.element.id, $0.offset) })
                for task in archive.tasks {
                    if let idx = indexByID[task.id] {
                        merged[idx] = task
                    } else {
                        indexByID[task.id] = merged.count
                        merged.append(task)
                    }
                }
                try store.saveTasks(merged)
            }

            // Artifacts
            if replace {
                try store.saveArtifacts(archive.artifacts)
            } else {
                var byID = Dictionary(uniqueKeysWithValues: (try store.loadArtifacts()).map { ($0.id, $0) })
                for item in archive.artifacts { byID[item.id] = item }
                try store.saveArtifacts(byID.values.sorted { $0.createdAt > $1.createdAt })
            }

            // Handoffs
            if replace {
                try store.saveHandoffs(archive.handoffs)
            } else {
                var byID = Dictionary(uniqueKeysWithValues: (try store.loadHandoffs()).map { ($0.id, $0) })
                for item in archive.handoffs { byID[item.id] = item }
                try store.saveHandoffs(byID.values.sorted { $0.createdAt < $1.createdAt })
            }

            // Background runs
            if replace {
                try store.saveBackgroundRuns(archive.backgroundRuns)
            } else {
                var byID = Dictionary(uniqueKeysWithValues: (try store.loadBackgroundRuns()).map { ($0.id, $0) })
                for item in archive.backgroundRuns { byID[item.id] = item }
                try store.saveBackgroundRuns(byID.values.sorted { $0.startedAt > $1.startedAt })
            }

            // Background jobs
            if replace {
                try store.saveBackgroundJobs(archive.backgroundJobs)
            } else {
                var byID = Dictionary(uniqueKeysWithValues: (try store.loadBackgroundJobs()).map { ($0.id, $0) })
                for item in archive.backgroundJobs { byID[item.id] = item }
                try store.saveBackgroundJobs(byID.values.sorted { $0.dueAt < $1.dueAt })
            }

            // Idempotency keys
            for row in archive.idempotencyKeys where !StateStore.isExcludedSession(row.sessionID) {
                try store.upsertIdempotencyRow(row)
            }
        }

        let totalRecords = archive.tasks.reduce(0) { $0 + ($1.workspace?.records.count ?? 0) }
        return Summary(
            sessions: importedSessions,
            messages: importedMessages,
            events: importedEvents,
            tasks: archive.tasks.count,
            workspaceRecords: totalRecords,
            artifacts: archive.artifacts.count,
            handoffs: archive.handoffs.count,
            backgroundRuns: archive.backgroundRuns.count,
            backgroundJobs: archive.backgroundJobs.count,
            idempotencyKeys: archive.idempotencyKeys.filter { !StateStore.isExcludedSession($0.sessionID) }.count
        )
    }
}
