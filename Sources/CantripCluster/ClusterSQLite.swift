import Foundation
import SQLite3

/// A minimal SQLite handle for the cluster kernel. One connection, used from one thread at a time.
final class ClusterSQLite {
    private var db: OpaquePointer?
    /// Set while each write also needs the replicated store: `begin` before the outermost transaction, `commit` before it counts.
    var hooks: (begin: () throws -> Void, commit: () throws -> Void)?
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(path: String) throws {
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(db)
            throw ClusterError(code: "sqlite", message: "Can't open the cluster kernel: \(message)", status: 500)
        }
        sqlite3_busy_timeout(db, 5000)
    }

    deinit { close() }

    /// Also moves what the log file still holds into the database.
    func close() {
        sqlite3_close(db)
        db = nil
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(err)
            throw ClusterError(code: "sqlite", message: message, status: 500)
        }
    }

    enum Value {
        case text(String)
        case int(Int64)
        case null
    }

    var inTransaction: Bool { sqlite3_get_autocommit(db) == 0 }

    /// One step, also inside a larger one. The outermost asks the hooks, so no change may commit any other way.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        let inner = inTransaction
        if !inner { try hooks?.begin() }
        try exec(inner ? "SAVEPOINT step" : "BEGIN IMMEDIATE")
        do {
            let value = try body()
            if !inner { try hooks?.commit() }
            try exec(inner ? "RELEASE step" : "COMMIT")
            return value
        } catch {
            try? exec(inner ? "ROLLBACK TO step; RELEASE step" : "ROLLBACK")
            throw error
        }
    }

    @discardableResult
    func run(_ sql: String, _ args: [Value] = []) throws -> Int {
        let stmt = try prepare(sql, args)
        if hooks != nil, !inTransaction, sqlite3_stmt_readonly(stmt) == 0 {
            sqlite3_finalize(stmt)
            return try transaction { try run(sql, args) } // Counted by itself.
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw ClusterError(code: "sqlite", message: String(cString: sqlite3_errmsg(db)), status: 500)
        }
        return Int(sqlite3_changes(db))
    }

    func rows(_ sql: String, _ args: [Value] = []) throws -> [[String: Value]] {
        let stmt = try prepare(sql, args)
        defer { sqlite3_finalize(stmt) }
        var out: [[String: Value]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Value] = [:]
            for i in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, i))
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_NULL: row[name] = .null
                default: row[name] = .text(String(cString: sqlite3_column_text(stmt, i)))
                }
            }
            out.append(row)
        }
        return out
    }

    private func prepare(_ sql: String, _ args: [Value]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw ClusterError(code: "sqlite", message: String(cString: sqlite3_errmsg(db)), status: 500)
        }
        for (i, arg) in args.enumerated() {
            let idx = Int32(i + 1)
            switch arg {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, Self.transient)
            case .int(let n): sqlite3_bind_int64(stmt, idx, n)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return stmt
    }
}

extension ClusterSQLite.Value {
    var string: String {
        switch self {
        case .text(let s): return s
        case .int(let n): return String(n)
        case .null: return ""
        }
    }

    var int: Int64 {
        switch self {
        case .int(let n): return n
        case .text(let s): return Int64(s) ?? 0
        case .null: return 0
        }
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}
