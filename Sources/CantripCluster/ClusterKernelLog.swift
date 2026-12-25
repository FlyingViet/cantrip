import Foundation

// The kernel's change log and the copies made from it (design sections 4.3, 6.1 and 6.4). Mirrors
// kernelLog.ts. Triggers write each changed row, so a change counts whichever process made it (Cantrip or
// `cantrip cluster`). They exist only while another device keeps a copy: a single device, or a coordinator
// with helpers, has neither the triggers nor the log.

/// What a copy is of: one coordinator's log, up to one change in it.
public struct KernelPosition: Codable, Equatable, Sendable {
    public var log: String
    public var seq: Int64
    public init(log: String, seq: Int64) { (self.log, self.seq) = (log, seq) }
}

public extension ClusterKernel {
    /// Tables another device gets. Not here: join codes and requests, commands on their way to a device, and
    /// what each device last said about its own settings. They are short-lived or sent again.
    static let copiedTables = ["meta", "devices", "revoked_keys", "used_nonces", "recovery_keys", "leases", "lease_generations", "holds", "jobs", "drains",
                               "secrets", "seen_versions", "audit", "settings", "blobs", "approvers", "attached_workers", "sessions", "session_homes",
                               "repositories", "repository_paths", "intents", "services", "role_grants", "clients"]
    /// Rows of `meta` that are this device's own.
    static let localMeta = "(key = 'schema' OR key LIKE 'local.%' OR key LIKE 'probe:%')"
    /// A copy further behind than this gets everything again.
    static let logKept: Int64 = 5_000

    private struct Column { var name: String, key: Bool }

    private func columns(_ table: String) throws -> [Column] {
        guard Self.copiedTables.contains(table) else { return [] }
        return try db.rows("PRAGMA table_info(\(table))").map { Column(name: $0["name"]!.string, key: $0["pk"]!.int > 0) }
    }

    /// The tables this version has.
    private func tables() throws -> [(name: String, columns: [Column])] {
        try Self.copiedTables.compactMap { t in
            let c = try columns(t)
            return c.isEmpty ? nil : (t, c)
        }
    }

    var isLogging: Bool { meta("local.log") != nil }

    /// Starts the log when the first copy is wanted, stops it with the last.
    func setLogging(_ on: Bool) throws {
        guard on != isLogging else { return }
        try transaction {
            for (table, columns) in try tables() {
                for op in ["ins", "upd", "del"] { try db.exec("DROP TRIGGER IF EXISTS log_\(table)_\(op)") }
                guard on else { continue }
                func object(_ row: String, _ columns: [Column]) -> String { "json_object(\(columns.map { "'\($0.name)', \(row).\($0.name)" }.joined(separator: ", ")))" }
                func own(_ row: String) -> String { table == "meta" ? "NOT " + Self.localMeta.replacingOccurrences(of: "key ", with: "\(row).key ") : "1" }
                // A heartbeat alone is no change.
                let changed = columns.filter { !(table == "devices" && $0.name == "last_seen") }.map { "OLD.\($0.name) IS NOT NEW.\($0.name)" }.joined(separator: " OR ")
                try db.exec("""
                CREATE TABLE IF NOT EXISTS kernel_log (seq INTEGER PRIMARY KEY AUTOINCREMENT, tbl TEXT NOT NULL, op TEXT NOT NULL, row TEXT NOT NULL);
                CREATE TRIGGER log_\(table)_ins AFTER INSERT ON \(table) WHEN \(own("NEW")) BEGIN INSERT INTO kernel_log (tbl, op, row) VALUES ('\(table)', 'put', \(object("NEW", columns))); END;
                CREATE TRIGGER log_\(table)_upd AFTER UPDATE ON \(table) WHEN \(own("NEW")) AND (\(changed)) BEGIN INSERT INTO kernel_log (tbl, op, row) VALUES ('\(table)', 'put', \(object("NEW", columns))); END;
                CREATE TRIGGER log_\(table)_del AFTER DELETE ON \(table) WHEN \(own("OLD")) BEGIN INSERT INTO kernel_log (tbl, op, row) VALUES ('\(table)', 'del', \(object("OLD", columns.filter(\.key)))); END;
                """)
            }
            if on {
                try setMeta("local.log", UUID().uuidString.lowercased())
            } else {
                try db.exec("DROP TABLE IF EXISTS kernel_log")
                try db.run("DELETE FROM meta WHERE key = 'local.log'")
            }
        }
    }

    /// Where the log is now; nil while nobody keeps a copy.
    var logHead: KernelPosition? {
        guard let log = meta("local.log") else { return nil }
        // From SQLite's own counter: the rows themselves are pruned.
        let seq = ((try? db.rows("SELECT seq FROM sqlite_sequence WHERE name = 'kernel_log'")) ?? []).first?["seq"]?.int ?? 0
        return KernelPosition(log: log, seq: seq)
    }

    /// Everything after `position`, as one object to send; the whole kernel when that can't be told. Nil without a log.
    func copy(after position: KernelPosition?) throws -> [String: Any]? {
        try? pruneLog()
        return try transaction {
            guard let head = logHead else { return nil }
            var body: [String: Any] = ["log": head.log, "seq": head.seq]
            if let position, position.log == head.log, position.seq <= head.seq, try position.seq == head.seq || position.seq >= oldestChange() - 1 {
                body["changes"] = try db.rows("SELECT tbl, op, row FROM kernel_log WHERE seq > ? ORDER BY seq", [.int(position.seq)]).map {
                    ["t": $0["tbl"]!.string, "o": $0["op"]!.string, "r": try JSONSerialization.jsonObject(with: Data($0["row"]!.string.utf8))]
                }
            } else {
                body["tables"] = try everything()
            }
            return body
        }
    }

    /// Every row another device may have, by table.
    func everything() throws -> [String: [[String: Any]]] {
        try Dictionary(uniqueKeysWithValues: tables().map { table, _ in
            (table, try db.rows("SELECT * FROM \(table)\(table == "meta" ? " WHERE NOT " + Self.localMeta : "")").map { $0.mapValues(\.json) })
        })
    }

    /// Everything is in the one file afterwards, and this kernel can't be used any more.
    func close() throws {
        try db.exec("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;")
        db.close()
    }

    /// Writes this kernel to a new file, whole or not at all.
    func write(to path: String) throws {
        try? FileManager.default.removeItem(atPath: path)
        try db.run("VACUUM INTO ?", [.text(path)])
        chmod(path, 0o600)
    }

    /// Also while the other device is away: it gets everything again when it comes back.
    func pruneLog() throws {
        guard let head = logHead, head.seq - (try oldestChange()) > 2 * Self.logKept else { return }
        try db.run("DELETE FROM kernel_log WHERE seq <= ?", [.int(head.seq - Self.logKept)])
    }

    private func oldestChange() throws -> Int64 { try db.rows("SELECT MIN(seq) AS n FROM kernel_log").first?["n"]?.int ?? 0 }

    /// What this copy has. Nil before the first one arrived.
    var copied: KernelPosition? {
        guard let log = meta("local.copy.log"), let seq = meta("local.copy.seq").flatMap(Int64.init) else { return nil }
        return KernelPosition(log: log, seq: seq)
    }

    /// Takes over what `copy(after:)` gave, as one step: whole transactions of the coordinator's, never a part.
    @discardableResult
    func apply(_ body: [String: Any]) throws -> KernelPosition {
        guard let log = body["log"] as? String, let seq = (body["seq"] as? NSNumber)?.int64Value else { throw ClusterError(code: "bad-copy", message: "Malformed copy.") }
        // A kernel that a device coordinates with is never written over, whatever still arrives for the copy it was made from.
        guard copied != nil || clusterId == nil else { throw ClusterError(code: "not-a-copy", message: "This is no copy of another device's records.", status: 409) }
        return try transaction {
            if let all = body["tables"] as? [String: [[String: Any]]] {
                for (table, columns) in try tables() {
                    try db.run("DELETE FROM \(table)\(table == "meta" ? " WHERE NOT " + Self.localMeta : "")")
                    for row in all[table] ?? [] { try put(table, row, columns) }
                }
            } else {
                guard let have = copied, have.log == log, have.seq <= seq else { throw ClusterError(code: "bad-copy", message: "Malformed copy.") }
                try applyChanges(body)
            }
            try setMeta("local.copy.log", log)
            try setMeta("local.copy.seq", String(seq))
            return KernelPosition(log: log, seq: seq)
        }
    }

    private func put(_ table: String, _ row: [String: Any], _ all: [Column]) throws {
        // A newer coordinator may have more tables or columns than this version.
        let columns = all.filter { row[$0.name] != nil }
        guard !columns.isEmpty else { return }
        try db.run("INSERT OR REPLACE INTO \(table) (\(columns.map(\.name).joined(separator: ", "))) VALUES (\(columns.map { _ in "?" }.joined(separator: ", ")))",
                   columns.map { .init(json: row[$0.name]) })
    }

    /// Another kernel's changes, in order.
    func applyChanges(_ body: [String: Any]) throws {
        guard let changes = body["changes"] as? [[String: Any]] else { throw ClusterError(code: "bad-copy", message: "Malformed copy.") }
        let known = Dictionary(uniqueKeysWithValues: try tables().map { ($0.name, $0.columns) })
        for c in changes {
            guard let table = c["t"] as? String, let op = c["o"] as? String, let row = c["r"] as? [String: Any] else { throw ClusterError(code: "bad-copy", message: "Malformed copy.") }
            guard let columns = known[table] else { continue }
            if op == "put" { try put(table, row, columns); continue }
            let keys = columns.filter(\.key)
            guard !keys.isEmpty else { continue }
            try db.run("DELETE FROM \(table) WHERE \(keys.map { "\($0.name) = ?" }.joined(separator: " AND "))", keys.map { .init(json: row[$0.name]) })
        }
    }

    /// A digest of everything a copy should have; equal on both devices once it has caught up.
    func contentDigest() throws -> String {
        var lines: [String] = []
        for (table, columns) in try tables() {
            let names = columns.map(\.name).filter { !(table == "devices" && $0 == "last_seen") }
            let rows = try db.rows("SELECT \(names.joined(separator: ", ")) FROM \(table)\(table == "meta" ? " WHERE NOT " + Self.localMeta : "")")
            lines += rows.map { r in "\(table)|" + names.map { r[$0]!.isNull ? "~" : r[$0]!.string }.joined(separator: "|") }.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        }
        return ClusterCrypto.hashHex(lines.joined(separator: "\n"))
    }

    /// One step, also inside a larger one.
    func transaction<T>(_ body: () throws -> T) throws -> T { try db.transaction(body) }
}

extension ClusterSQLite.Value {
    var json: Any {
        switch self {
        case .text(let s): return s
        case .int(let n): return n
        case .null: return NSNull()
        }
    }

    init(json: Any?) {
        switch json {
        case let s as String: self = .text(s)
        case let n as NSNumber: self = .int(n.int64Value)
        default: self = .null
        }
    }
}
