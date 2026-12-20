import Foundation
import SQLite3

extension StateStore {
    /// Persists a turn checkpoint record in SQLite (`turn_checkpoints`).
    /// Strictly refuses Private Local and revoked/private sessions.
    /// Returns `true` if persisted, `false` if refused because the session is excluded or revoked.
    @discardableResult
    func saveTurnCheckpoint(_ record: TurnCheckpointRecord) throws -> Bool {
        guard !Self.isExcludedSession(record.sessionID), !isWriteBlocked(record.sessionID) else {
            return false
        }
        let filesData = try JSONEncoder().encode(record.files)
        let filesJSON = String(decoding: filesData, as: UTF8.self)
        let now = record.createdAt.timeIntervalSince1970

        return try database.inTransaction {
            guard !Self.isExcludedSession(record.sessionID), !isWriteBlocked(record.sessionID) else {
                return false
            }
            // Ensure parent session row exists so the foreign key constraint always succeeds
            // (including in standalone unit tests and fresh tabs).
            try database.run(
                """
                INSERT OR IGNORE INTO sessions (
                    id, title, is_locked, is_home_run, last_seq, created_at, updated_at
                ) VALUES (?, '', 0, 0, 0, ?, ?)
                """,
                [.text(record.sessionID.uuidString), .double(now), .double(now)]
            )
            forgetSessionUpdatedAt(record.sessionID)
            try database.run(
                """
                INSERT OR REPLACE INTO turn_checkpoints (
                    id, session_id, message_id, repo_root, before_tree, after_tree,
                    file_count, additions, deletions, kind, parent_checkpoint_id,
                    files_json, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                [
                    .text(record.id.uuidString),
                    .text(record.sessionID.uuidString),
                    .text(record.messageID.uuidString),
                    .text(record.repoRoot),
                    .text(record.beforeTree),
                    .text(record.afterTree),
                    .int(record.fileCount),
                    .int(record.additions),
                    .int(record.deletions),
                    .text(record.kind.rawValue),
                    .optionalText(record.parentCheckpointID?.uuidString),
                    .text(filesJSON),
                    .double(now),
                ]
            )
            return true
        }
    }

    /// Reads all stored checkpoint rows for `sessionID` without checking `isRevoked`, used strictly
    /// during `deleteSession(_:)` / Private-mode scrubbing so hidden git refs are deleted before rows vanish.
    func allTurnCheckpointsForScrubbing(sessionID: UUID) -> [TurnCheckpointRecord] {
        var rows: [TurnCheckpointRecord] = []
        try? database.query(
            """
            SELECT id, session_id, message_id, repo_root, before_tree, after_tree,
                   file_count, additions, deletions, kind, parent_checkpoint_id,
                   files_json, created_at
            FROM turn_checkpoints
            WHERE session_id = ?
            """,
            [.text(sessionID.uuidString)]
        ) { stmt in
            if let decoded = Self.decodeTurnCheckpoint(stmt) { rows.append(decoded) }
        }
        return rows
    }

    func turnCheckpoint(id: UUID, sessionID: UUID) -> TurnCheckpointRecord? {
        guard !Self.isExcludedSession(sessionID), !isRevoked(sessionID) else { return nil }
        var result: TurnCheckpointRecord?
        try? database.query(
            """
            SELECT id, session_id, message_id, repo_root, before_tree, after_tree,
                   file_count, additions, deletions, kind, parent_checkpoint_id,
                   files_json, created_at
            FROM turn_checkpoints
            WHERE id = ? AND session_id = ?
            LIMIT 1
            """,
            [.text(id.uuidString), .text(sessionID.uuidString)]
        ) { stmt in
            result = Self.decodeTurnCheckpoint(stmt)
        }
        return result
    }

    func turnCheckpoints(sessionID: UUID, limit: Int = 50) -> [TurnCheckpointRecord] {
        guard !Self.isExcludedSession(sessionID), !isRevoked(sessionID) else { return [] }
        var rows: [TurnCheckpointRecord] = []
        try? database.query(
            """
            SELECT id, session_id, message_id, repo_root, before_tree, after_tree,
                   file_count, additions, deletions, kind, parent_checkpoint_id,
                   files_json, created_at
            FROM turn_checkpoints
            WHERE session_id = ?
            ORDER BY created_at DESC
            LIMIT ?
            """,
            [.text(sessionID.uuidString), .int(max(1, limit))]
        ) { stmt in
            if let decoded = Self.decodeTurnCheckpoint(stmt) { rows.append(decoded) }
        }
        return rows
    }

    func expiredTurnCheckpoints(olderThan cutoff: Date) -> [TurnCheckpointRecord] {
        var rows: [TurnCheckpointRecord] = []
        try? database.query(
            """
            SELECT id, session_id, message_id, repo_root, before_tree, after_tree,
                   file_count, additions, deletions, kind, parent_checkpoint_id,
                   files_json, created_at
            FROM turn_checkpoints
            WHERE created_at < ?
            ORDER BY created_at ASC
            """,
            [.double(cutoff.timeIntervalSince1970)]
        ) { stmt in
            if let decoded = Self.decodeTurnCheckpoint(stmt) { rows.append(decoded) }
        }
        return rows
    }

    @discardableResult
    func deleteTurnCheckpoints(ids: [UUID]) throws -> Int {
        guard !ids.isEmpty else { return 0 }
        try database.inTransaction {
            for id in ids {
                try database.run("DELETE FROM turn_checkpoints WHERE id = ?", [.text(id.uuidString)])
            }
        }
        return ids.count
    }

    private static func decodeTurnCheckpoint(_ stmt: OpaquePointer) -> TurnCheckpointRecord? {
        guard let id = UUID(uuidString: StateDatabase.columnText(stmt, 0)),
              let sessionID = UUID(uuidString: StateDatabase.columnText(stmt, 1)),
              let messageID = UUID(uuidString: StateDatabase.columnText(stmt, 2)) else {
            return nil
        }
        let repoRoot = StateDatabase.columnText(stmt, 3)
        let beforeTree = StateDatabase.columnText(stmt, 4)
        let afterTree = StateDatabase.columnText(stmt, 5)
        let fileCount = Int(StateDatabase.columnInt64(stmt, 6))
        let additions = Int(StateDatabase.columnInt64(stmt, 7))
        let deletions = Int(StateDatabase.columnInt64(stmt, 8))
        let kind = TurnCheckpointSummary.Kind(rawValue: StateDatabase.columnText(stmt, 9)) ?? .turn
        let parentID = StateDatabase.columnOptionalText(stmt, 10).flatMap(UUID.init(uuidString:))
        let filesJSON = StateDatabase.columnText(stmt, 11)
        let files = (try? JSONDecoder().decode([TurnCheckpointFileChange].self, from: Data(filesJSON.utf8))) ?? []
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 12))
        return TurnCheckpointRecord(
            id: id,
            sessionID: sessionID,
            messageID: messageID,
            repoRoot: repoRoot,
            beforeTree: beforeTree,
            afterTree: afterTree,
            fileCount: fileCount,
            additions: additions,
            deletions: deletions,
            kind: kind,
            parentCheckpointID: parentID,
            files: files,
            createdAt: createdAt
        )
    }
}
