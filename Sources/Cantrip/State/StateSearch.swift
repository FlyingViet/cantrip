import Darwin
import Foundation
import SQLite3

/// Unified FTS5 search across chat messages (`messages_fts`), Home workspace records
/// (`workspace_records_fts`), and derived indexes over plain-file `Cantrip Memory/` Markdown notes
/// (`memory_fts`).
///
/// `Cantrip Memory/`, `skills/`, and `rules/` remain plain files on disk; `memory_fts` is strictly
/// derived from file `mtime`/`size` and can be refreshed or rebuilt at any time.
enum StateSearchScope: String, CaseIterable, Codable, Hashable, Sendable {
    case messages
    case records
    case memory
}

struct StateSearchHit: Codable, Equatable, Sendable {
    let scope: StateSearchScope
    let id: String
    let containerID: String
    let title: String
    let snippet: String
    let score: Double
    let timestamp: Double
}

struct WorkspaceRecordMatch: Codable, Equatable, Sendable {
    let taskID: UUID
    let taskTitle: String
    let recordID: UUID
    let values: [String: String]
    let createdAt: Date
    let updatedAt: Date
}

extension StateStore {
    /// Incrementally indexes plain-file Markdown notes under `vault` (`*.md`, `sessions/*.md`,
    /// `archive/**/*.md`) into `memory_files` and `memory_fts` without modifying or moving any file.
    @discardableResult
    func refreshMemoryIndex(vault: URL) throws -> MemorySearchIndex.RefreshResult {
        let root = vault.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return .init() }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        var sources: [(relative: String, url: URL)] = []

        func isSafeVaultFile(_ url: URL) -> Bool {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            return resolved.hasPrefix(root.path + "/")
        }

        for url in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: keys)) ?? []
        where url.pathExtension.lowercased() == "md" && isSafeVaultFile(url) {
            sources.append((url.lastPathComponent, url))
        }
        let sessions = root.appendingPathComponent("sessions", isDirectory: true)
        var sessStat = stat()
        if lstat(sessions.path, &sessStat) == 0, (sessStat.st_mode & S_IFMT) == S_IFDIR {
            for url in (try? fm.contentsOfDirectory(at: sessions, includingPropertiesForKeys: keys)) ?? []
            where url.pathExtension.lowercased() == "md" && isSafeVaultFile(url) {
                sources.append(("sessions/" + url.lastPathComponent, url))
            }
        }
        let archive = root.appendingPathComponent("archive", isDirectory: true)
        var archStat = stat()
        if lstat(archive.path, &archStat) == 0, (archStat.st_mode & S_IFMT) == S_IFDIR,
           let found = fm.enumerator(
            at: archive,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let url as URL in found where url.pathExtension.lowercased() == "md" && isSafeVaultFile(url) {
                let path = url.standardizedFileURL.resolvingSymlinksInPath().path
                guard path.hasPrefix(archive.path + "/") else { continue }
                sources.append(("archive/" + path.dropFirst(archive.path.count + 1), url))
            }
        }

        return try database.inTransaction {
            if try database.meta("memory_vault") != root.path {
                try database.execute("DELETE FROM memory_fts")
                try database.execute("DELETE FROM memory_files")
                try database.setMeta("memory_vault", value: root.path)
            }
            var known: [String: (mtime: Double, size: Int64)] = [:]
            try database.query("SELECT path, mtime, size FROM memory_files") { row in
                known[StateDatabase.columnText(row, 0)] = (
                    sqlite3_column_double(row, 1),
                    StateDatabase.columnInt64(row, 2)
                )
            }
            var result = MemorySearchIndex.RefreshResult()
            var present = Set<String>()
            for source in sources {
                guard let values = try? source.url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                present.insert(source.relative)
                let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let size = Int64(values.fileSize ?? 0)
                if let old = known[source.relative], old.mtime == mtime, old.size == size { continue }
                let kind = Self.memoryKind(of: source.relative)
                let isSession = kind == .session
                var chunks: [MemorySearchIndex.Chunk] = []
                if size <= MemorySearchIndex.maximumFileBytes, let data = try? Data(contentsOf: source.url) {
                    let base = isSession ? (Self.memorySessionDay(source.url.lastPathComponent) ?? mtime) : mtime
                    chunks = MemorySearchIndex.chunks(
                        of: String(decoding: data, as: UTF8.self),
                        isSession: isSession,
                        stamp: base
                    )
                }
                try database.run("DELETE FROM memory_fts WHERE path = ?", [.text(source.relative)])
                for chunk in chunks {
                    try database.run(
                        "INSERT INTO memory_fts(body, heading, path, stamp, kind) VALUES (?, ?, ?, ?, ?)",
                        [
                            .text(chunk.body),
                            .text(chunk.heading),
                            .text(source.relative),
                            .double(chunk.stamp),
                            .int(Int(kind.rawValue)),
                        ]
                    )
                }
                try database.run(
                    "INSERT OR REPLACE INTO memory_files(path, mtime, size) VALUES (?, ?, ?)",
                    [.text(source.relative), .double(mtime), .int64(size)]
                )
                result.indexed += 1
                result.chunks += chunks.count
            }
            for path in known.keys where !present.contains(path) {
                try database.run("DELETE FROM memory_fts WHERE path = ?", [.text(path)])
                try database.run("DELETE FROM memory_files WHERE path = ?", [.text(path)])
                result.removed += 1
            }
            return result
        }
    }

    /// Runs a safe BM25-ranked FTS5 search across the requested scopes.
    func search(
        query rawQuery: String,
        scopes: Set<StateSearchScope> = Set(StateSearchScope.allCases),
        limit: Int = 20,
        sessionID: UUID? = nil,
        taskID: UUID? = nil
    ) throws -> [StateSearchHit] {
        guard limit > 0, let matchExpr = Self.ftsMatchExpression(for: rawQuery) else { return [] }
        var hits: [StateSearchHit] = []
        let perScopeLimit = max(limit, 30)

        if scopes.contains(.messages) {
            waitForTranscriptSaves(of: sessionID)
            var sql = """
                SELECT session_id, message_id, role, author, created_at,
                       snippet(messages_fts, 0, '[', ']', '…', 24) AS snip,
                       bm25(messages_fts, 1.0, 0.4) AS rank
                FROM messages_fts
                WHERE messages_fts MATCH ?
                """
            var bindings: [StateDatabase.BindValue] = [.text(matchExpr)]
            if let sessionID {
                sql += " AND session_id = ?"
                bindings.append(.text(sessionID.uuidString))
            }
            sql += " ORDER BY rank LIMIT ?"
            bindings.append(.int(perScopeLimit))
            try database.query(sql, bindings) { row in
                let sid = StateDatabase.columnText(row, 0)
                if let uuid = UUID(uuidString: sid), isWriteBlocked(uuid) { return }
                let mid = StateDatabase.columnText(row, 1)
                let role = StateDatabase.columnText(row, 2)
                let author = StateDatabase.columnText(row, 3)
                let ts = sqlite3_column_double(row, 4)
                let snip = StateDatabase.columnText(row, 5)
                let relevance = max(0.0001, -sqlite3_column_double(row, 6))
                let title = author.isEmpty ? "\(role) message" : "\(role) · \(author)"
                hits.append(StateSearchHit(
                    scope: .messages,
                    id: mid,
                    containerID: sid,
                    title: title,
                    snippet: snip,
                    score: relevance,
                    timestamp: ts
                ))
            }
        }

        if scopes.contains(.records) {
            var sql = """
                SELECT task_id, record_id, task_title, title, updated_at,
                       snippet(workspace_records_fts, 1, '[', ']', '…', 24) AS snip,
                       bm25(workspace_records_fts, 1.5, 1.0, 0.6) AS rank
                FROM workspace_records_fts
                WHERE workspace_records_fts MATCH ?
                """
            var bindings: [StateDatabase.BindValue] = [.text(matchExpr)]
            if let taskID {
                sql += " AND task_id = ?"
                bindings.append(.text(taskID.uuidString))
            }
            sql += " ORDER BY rank LIMIT ?"
            bindings.append(.int(perScopeLimit))
            try database.query(sql, bindings) { row in
                let tid = StateDatabase.columnText(row, 0)
                let rid = StateDatabase.columnText(row, 1)
                let taskTitle = StateDatabase.columnText(row, 2)
                let recTitle = StateDatabase.columnText(row, 3)
                let ts = sqlite3_column_double(row, 4)
                let snip = StateDatabase.columnText(row, 5)
                let relevance = max(0.0001, -sqlite3_column_double(row, 6)) * 1.15
                let label = recTitle.isEmpty ? taskTitle : "\(taskTitle) · \(recTitle)"
                hits.append(StateSearchHit(
                    scope: .records,
                    id: rid,
                    containerID: tid,
                    title: label,
                    snippet: snip,
                    score: relevance,
                    timestamp: ts
                ))
            }
        }

        if scopes.contains(.memory) {
            try database.query(
                """
                SELECT path, heading, stamp,
                       snippet(memory_fts, 0, '[', ']', '…', 24) AS snip,
                       bm25(memory_fts, 1.0, 0.7) AS rank
                FROM memory_fts
                WHERE memory_fts MATCH ?
                ORDER BY rank
                LIMIT ?
                """,
                [.text(matchExpr), .int(perScopeLimit)]
            ) { row in
                let path = StateDatabase.columnText(row, 0)
                let heading = StateDatabase.columnText(row, 1)
                let ts = sqlite3_column_double(row, 2)
                let snip = StateDatabase.columnText(row, 3)
                let relevance = max(0.0001, -sqlite3_column_double(row, 4)) * 1.1
                let label = heading.isEmpty ? path : "\(path) · \(heading)"
                hits.append(StateSearchHit(
                    scope: .memory,
                    id: path,
                    containerID: path,
                    title: label,
                    snippet: snip,
                    score: relevance,
                    timestamp: ts
                ))
            }
        }

        hits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.timestamp > $1.timestamp
        }
        return Array(hits.prefix(limit))
    }

    /// Queries Home workspace records directly from SQLite (for `cantrip records` CLI).
    func queryWorkspaceRecords(
        taskID: UUID? = nil,
        taskNameFilter: String? = nil,
        textQuery: String? = nil,
        limit: Int = 500
    ) throws -> [WorkspaceRecordMatch] {
        var results: [WorkspaceRecordMatch] = []
        let decoder = JSONDecoder()

        if let textQuery, !textQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let matchExpr = Self.ftsMatchExpression(for: textQuery) {
            var sql = """
                SELECT r.task_id, t.title, r.id, r.values_json, r.values_blob_hash, r.created_at, r.updated_at
                FROM workspace_records_fts f
                JOIN workspace_records r ON r.id = f.record_id AND r.task_id = f.task_id
                JOIN tasks t ON t.id = r.task_id
                WHERE workspace_records_fts MATCH ?
                """
            var bindings: [StateDatabase.BindValue] = [.text(matchExpr)]
            if let taskID {
                sql += " AND r.task_id = ?"
                bindings.append(.text(taskID.uuidString))
            }
            sql += " ORDER BY bm25(workspace_records_fts, 1.5, 1.0, 0.6) LIMIT ?"
            bindings.append(.int(max(1, limit)))
            try database.query(sql, bindings) { row in
                guard let tid = UUID(uuidString: StateDatabase.columnText(row, 0)),
                      let rid = UUID(uuidString: StateDatabase.columnText(row, 2)) else { return }
                let taskTitle = StateDatabase.columnText(row, 1)
                if let taskNameFilter, !taskTitle.localizedCaseInsensitiveContains(taskNameFilter) { return }
                let data = try database.decodePayload(
                    inline: StateDatabase.columnText(row, 3),
                    blobHash: StateDatabase.columnOptionalText(row, 4)
                )
                let values = (try? decoder.decode([String: String].self, from: data)) ?? [:]
                results.append(WorkspaceRecordMatch(
                    taskID: tid,
                    taskTitle: taskTitle,
                    recordID: rid,
                    values: values,
                    createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 5)),
                    updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 6))
                ))
            }
            return results
        }

        var sql = """
            SELECT r.task_id, t.title, r.id, r.values_json, r.values_blob_hash, r.created_at, r.updated_at
            FROM workspace_records r
            JOIN tasks t ON t.id = r.task_id
            """
        var bindings: [StateDatabase.BindValue] = []
        if let taskID {
            sql += " WHERE r.task_id = ?"
            bindings.append(.text(taskID.uuidString))
        }
        sql += " ORDER BY t.position ASC, r.position ASC LIMIT ?"
        bindings.append(.int(max(1, limit)))
        try database.query(sql, bindings) { row in
            guard let tid = UUID(uuidString: StateDatabase.columnText(row, 0)),
                  let rid = UUID(uuidString: StateDatabase.columnText(row, 2)) else { return }
            let taskTitle = StateDatabase.columnText(row, 1)
            if let taskNameFilter, !taskTitle.localizedCaseInsensitiveContains(taskNameFilter) { return }
            let data = try database.decodePayload(
                inline: StateDatabase.columnText(row, 3),
                blobHash: StateDatabase.columnOptionalText(row, 4)
            )
            let values = (try? decoder.decode([String: String].self, from: data)) ?? [:]
            results.append(WorkspaceRecordMatch(
                taskID: tid,
                taskTitle: taskTitle,
                recordID: rid,
                values: values,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 5)),
                updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(row, 6))
            ))
        }
        return results
    }

    /// Sanitizes an arbitrary natural-language query into a valid SQLite FTS5 `MATCH` expression.
    static func ftsMatchExpression(for query: String) -> String? {
        let tokens = query
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return nil }
        let unique = tokens.reduce(into: [String]()) { acc, token in
            if !acc.contains(token) { acc.append(token) }
        }
        return unique.prefix(16).map { "\"\($0)\"" }.joined(separator: " AND ")
    }

    private static func memoryKind(of relativePath: String) -> MemorySearchIndex.Kind {
        if relativePath.hasPrefix("sessions/") { return .session }
        if relativePath.hasPrefix("archive/") { return .archive }
        return .note
    }

    private static func memorySessionDay(_ fileName: String) -> Double? {
        let stem = (fileName as NSString).deletingPathExtension
        let parts = stem.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: y, month: m, day: d))?.timeIntervalSince1970
    }
}
