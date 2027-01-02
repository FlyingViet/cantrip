import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Low-level, zero-dependency embedded SQLite WAL + FTS5 engine for Cantrip (`state.sqlite`).
///
/// Design invariants:
/// - Uses system `libsqlite3` only (`import SQLite3`), compiled with `WAL`, `synchronous=NORMAL`,
///   `foreign_keys=ON`, and a 5-second busy timeout for safe concurrent CLI + host access.
/// - Schema upgrades are driven strictly by `PRAGMA user_version` inside `BEGIN IMMEDIATE`
///   transactions so upgrades are atomic and idempotent across restarts.
/// - Serializes access to the write connection handle via `NSRecursiveLock` so multi-statement
///   transactions never interleave across threads.
/// - Long, read-only work (Home's FTS5 retrieval, the orphaned-blob scan) goes through
///   `readQuery`, a second read-only connection with its own lock: under WAL a reader never
///   blocks the writer, so a slow search can't make a caller of the write connection wait.
/// - Large binary/JSON payloads (> `blobInlineLimit`, 64 KB) are stored content-addressed on disk
///   under `blobsDirectory` with only metadata/path/SHA-256 hash kept in SQLite.
final class StateDatabase: @unchecked Sendable {
    enum Failure: Error, LocalizedError, CustomStringConvertible {
        case sqlite(code: Int32, message: String)
        case unsupportedFutureSchema(version: Int32, supported: Int32)
        case closed
        case corruptBlob(String)
        case mainThreadForbidden

        var description: String {
            switch self {
            case .sqlite(let code, let message): return "SQLite error \(code): \(message)"
            case .unsupportedFutureSchema(let found, let supported):
                return "state.sqlite schema version \(found) is newer than supported version \(supported)."
            case .closed: return "StateDatabase is closed."
            case .corruptBlob(let hash): return "Referenced state blob \(hash.prefix(12)) could not be read."
            case .mainThreadForbidden: return "SQLite maintenance cannot run on the main thread."
            }
        }

        var errorDescription: String? { description }
    }

    enum BindValue {
        case null
        case int64(Int64)
        case double(Double)
        case text(String)
        case blob(Data)

        static func int(_ value: Int) -> BindValue { .int64(Int64(value)) }
        static func uint64(_ value: UInt64) -> BindValue { .int64(Int64(bitPattern: value)) }
        static func bool(_ value: Bool) -> BindValue { .int64(value ? 1 : 0) }
        static func optionalText(_ value: String?) -> BindValue { value.map(BindValue.text) ?? .null }
        static func optionalDouble(_ value: Double?) -> BindValue { value.map(BindValue.double) ?? .null }
        static func optionalInt64(_ value: Int64?) -> BindValue { value.map(BindValue.int64) ?? .null }
    }

    struct Migration {
        let version: Int32
        let statements: [String]
    }

    /// Current schema version stored in `PRAGMA user_version`.
    static let currentSchemaVersion: Int32 = 3

    /// Payloads larger than 64 KB are offloaded to content-addressed files on disk.
    static let blobInlineLimit = 64 * 1024

    static let migrations: [Migration] = [
        Migration(
            version: 1,
            statements: [
                """
                CREATE TABLE IF NOT EXISTS meta (
                    key TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS blobs (
                    hash TEXT PRIMARY KEY,
                    relative_path TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL,
                    mime_type TEXT NOT NULL DEFAULT 'application/json',
                    created_at REAL NOT NULL
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS sessions (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    custom_title TEXT,
                    workdir TEXT,
                    backend TEXT,
                    section_id TEXT,
                    is_locked INTEGER NOT NULL DEFAULT 0,
                    is_home_run INTEGER NOT NULL DEFAULT 0,
                    specialist_agent_id TEXT,
                    metadata_json TEXT,
                    last_seq INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(updated_at DESC)",
                """
                CREATE TABLE IF NOT EXISTS messages (
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL,
                    ordinal INTEGER NOT NULL,
                    role TEXT NOT NULL,
                    text TEXT NOT NULL,
                    author TEXT,
                    run_id TEXT,
                    thread_id TEXT,
                    created_at REAL,
                    completed_at REAL,
                    updated_at REAL NOT NULL,
                    seq INTEGER NOT NULL DEFAULT 0,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT,
                    FOREIGN KEY(session_id) REFERENCES sessions(id) ON DELETE CASCADE
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_messages_session_ordinal ON messages(session_id, ordinal)",
                "CREATE INDEX IF NOT EXISTS idx_messages_session_seq ON messages(session_id, seq)",
                "CREATE INDEX IF NOT EXISTS idx_messages_session_run ON messages(session_id, run_id)",
                """
                CREATE TABLE IF NOT EXISTS session_events (
                    session_id TEXT NOT NULL,
                    seq INTEGER NOT NULL,
                    timestamp REAL NOT NULL,
                    run_id TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    message_id TEXT,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT,
                    sse_event TEXT,
                    sse_json TEXT,
                    PRIMARY KEY (session_id, seq),
                    FOREIGN KEY(session_id) REFERENCES sessions(id) ON DELETE CASCADE
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_session_events_run ON session_events(session_id, run_id, seq)",
                "CREATE INDEX IF NOT EXISTS idx_session_events_msg ON session_events(session_id, message_id, seq)",
                """
                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY,
                    position INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    prompt TEXT NOT NULL,
                    enabled INTEGER NOT NULL,
                    state TEXT NOT NULL,
                    has_schedule INTEGER NOT NULL,
                    next_run_at REAL,
                    last_run_at REAL,
                    owner_agent_id TEXT,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_tasks_position ON tasks(position ASC)",
                """
                CREATE TABLE IF NOT EXISTS workspace_records (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL,
                    position INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    body_text TEXT NOT NULL,
                    values_json TEXT NOT NULL,
                    values_blob_hash TEXT,
                    created_at REAL NOT NULL,
                    updated_at REAL NOT NULL,
                    FOREIGN KEY(task_id) REFERENCES tasks(id) ON DELETE CASCADE
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_workspace_records_task_pos ON workspace_records(task_id, position ASC)",
                """
                CREATE TABLE IF NOT EXISTS artifacts (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    relative_path TEXT NOT NULL,
                    kind TEXT NOT NULL,
                    mime_type TEXT NOT NULL,
                    size_bytes INTEGER NOT NULL,
                    created_at REAL NOT NULL
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_artifacts_created ON artifacts(created_at DESC)",
                """
                CREATE TABLE IF NOT EXISTS handoffs (
                    id TEXT PRIMARY KEY,
                    source_kind TEXT NOT NULL,
                    target_id TEXT NOT NULL,
                    child_id TEXT,
                    status TEXT NOT NULL,
                    summary TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    finished_at REAL,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_handoffs_created ON handoffs(created_at DESC)",
                """
                CREATE TABLE IF NOT EXISTS background_runs (
                    id TEXT PRIMARY KEY,
                    position INTEGER NOT NULL,
                    kind TEXT NOT NULL,
                    task_id TEXT,
                    label TEXT NOT NULL,
                    status TEXT NOT NULL,
                    started_at REAL NOT NULL,
                    finished_at REAL,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_background_runs_pos ON background_runs(position ASC)",
                """
                CREATE TABLE IF NOT EXISTS background_jobs (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    task_id TEXT,
                    state TEXT NOT NULL,
                    due_at REAL NOT NULL,
                    payload_json TEXT NOT NULL,
                    payload_blob_hash TEXT
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_background_jobs_due ON background_jobs(due_at ASC)",
                """
                CREATE TABLE IF NOT EXISTS idempotency_keys (
                    session_id TEXT NOT NULL,
                    client_message_id TEXT NOT NULL,
                    request_digest TEXT NOT NULL,
                    message_id TEXT,
                    queued INTEGER NOT NULL,
                    accepted_at REAL NOT NULL,
                    PRIMARY KEY (session_id, client_message_id)
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_idempotency_accepted ON idempotency_keys(accepted_at ASC)",
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
                    body,
                    author,
                    session_id UNINDEXED,
                    message_id UNINDEXED,
                    role UNINDEXED,
                    created_at UNINDEXED,
                    tokenize='porter unicode61'
                )
                """,
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS workspace_records_fts USING fts5(
                    title,
                    body,
                    task_title,
                    task_id UNINDEXED,
                    record_id UNINDEXED,
                    updated_at UNINDEXED,
                    tokenize='porter unicode61'
                )
                """,
                """
                CREATE TABLE IF NOT EXISTS memory_files (
                    path TEXT PRIMARY KEY,
                    mtime REAL NOT NULL,
                    size INTEGER NOT NULL
                )
                """,
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS memory_fts USING fts5(
                    body,
                    heading,
                    path UNINDEXED,
                    stamp UNINDEXED,
                    kind UNINDEXED,
                    tokenize='porter unicode61'
                )
                """,
            ]
        ),
        Migration(
            version: 2,
            statements: [
                """
                CREATE VIRTUAL TABLE IF NOT EXISTS handoffs_fts USING fts5(
                    summary,
                    status,
                    source_kind,
                    handoff_id UNINDEXED,
                    target_id UNINDEXED,
                    child_id UNINDEXED,
                    created_at UNINDEXED,
                    tokenize='porter unicode61'
                )
                """,
                // Purge any legacy Private Local handoff rows; safe redacted FTS backfill runs in
                // `StateStore.syncHandoffsFTSIfNeeded()` through the filtered application path.
                """
                DELETE FROM handoffs
                WHERE target_id = '91A48C51-6D58-4B56-972C-F81A93701E73'
                   OR child_id = '91A48C51-6D58-4B56-972C-F81A93701E73'
                """,
            ]
        ),
        Migration(
            version: 3,
            statements: [
                """
                CREATE TABLE IF NOT EXISTS turn_checkpoints (
                    id TEXT PRIMARY KEY,
                    session_id TEXT NOT NULL,
                    message_id TEXT NOT NULL,
                    repo_root TEXT NOT NULL,
                    before_tree TEXT NOT NULL,
                    after_tree TEXT NOT NULL,
                    file_count INTEGER NOT NULL,
                    additions INTEGER NOT NULL,
                    deletions INTEGER NOT NULL,
                    kind TEXT NOT NULL DEFAULT 'turn',
                    parent_checkpoint_id TEXT,
                    files_json TEXT NOT NULL,
                    created_at REAL NOT NULL,
                    FOREIGN KEY(session_id) REFERENCES sessions(id) ON DELETE CASCADE
                )
                """,
                "CREATE INDEX IF NOT EXISTS idx_turn_checkpoints_session_created ON turn_checkpoints(session_id, created_at DESC)",
                "CREATE INDEX IF NOT EXISTS idx_turn_checkpoints_message ON turn_checkpoints(message_id)",
            ]
        ),
    ]

    let url: URL
    let blobsDirectory: URL
    let blobInlineLimit: Int
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    private var transactionDepth = 0

    /// Read-only connection for `readQuery`, opened on first use. Guarded by `readLock`.
    private var readDB: OpaquePointer?
    private let readLock = NSRecursiveLock()
    private var readUnavailable = false
    private var readersClosed = false

    /// FTS tables whose `COUNT(*)` is cached by `cachedRowCount(of:)`.
    static let countCachedTables: Set<String> = [
        "memory_fts", "workspace_records_fts", "handoffs_fts", "messages_fts",
    ]
    /// Guards `countGenerations`, `cachedCounts` and `rollbacks`.
    private let cacheLock = NSLock()
    private var countGenerations: [String: UInt64] = [:]
    private var cachedCounts: [String: (generation: UInt64, dataVersion: Int64, count: Int64)] = [:]
    private var rollbacks: UInt64 = 0
    private var countScans = 0
    /// Count-cached tables written since the outermost transaction began. Guarded by `lock`.
    private var tablesWrittenInTransaction: Set<String> = []

    init(
        url: URL = CantripPaths.stateDatabase,
        blobsDirectory: URL? = nil,
        blobInlineLimit: Int = StateDatabase.blobInlineLimit
    ) throws {
        self.url = url
        self.blobsDirectory = blobsDirectory
            ?? url.deletingLastPathComponent().appendingPathComponent("blobs", isDirectory: true)
        self.blobInlineLimit = max(1024, blobInlineLimit)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw Failure.sqlite(code: rc, message: message)
        }
        db = handle
        sqlite3_busy_timeout(handle, 5_000)
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            try configurePragmas()
            try applyMigrations()
        } catch {
            close()
            throw error
        }
    }

    deinit {
        close()
    }

    func close() {
        // The reader goes first so the write connection is the last one out and can checkpoint.
        readLock.lock()
        if let readDB { sqlite3_close(readDB) }
        readDB = nil
        readUnavailable = true
        readersClosed = true
        readLock.unlock()
        lock.lock()
        defer { lock.unlock() }
        if let db {
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
            sqlite3_close(db)
        }
        db = nil
    }

    /// Runs a WAL checkpoint (e.g. before clean shutdown or portable export).
    @discardableResult
    func checkpointWAL(truncate: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }
        let mode = truncate ? SQLITE_CHECKPOINT_TRUNCATE : SQLITE_CHECKPOINT_PASSIVE
        return sqlite3_wal_checkpoint_v2(db, nil, mode, nil, nil) == SQLITE_OK
    }

    struct ReclaimReport: Equatable, Sendable {
        enum Mode: String, Equatable, Sendable {
            case none
            case checkpoint
            case incremental
            case vacuum
        }

        var mode: Mode = .none
        var bytesBefore: Int64 = 0
        var bytesAfter: Int64 = 0
        var bytesReclaimed: Int64 { max(0, bytesBefore - bytesAfter) }
        var freelistPagesBefore: Int64 = 0
        var freelistPagesAfter: Int64 = 0
        var pageSize: Int64 = 0
        var autoVacuumBefore: Int32 = 0
        var autoVacuumAfter: Int32 = 0
        var skippedReason: String?
    }

    /// Total on-disk size of the main SQLite file plus active `-wal` and `-shm` sidecars.
    func totalDiskBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for path in [url.path, url.path + "-wal", url.path + "-shm"] {
            if let attrs = try? fm.attributesOfItem(atPath: path),
               let size = attrs[.size] as? NSNumber {
                total += max(0, size.int64Value)
            }
        }
        return total
    }

    /// Closes the cached read-only connection so WAL truncation and `VACUUM` aren't pinned by our
    /// own reader snapshot. The next `readQuery` reopens it lazily.
    func closeReadConnectionTemporarily() {
        readLock.lock()
        defer { readLock.unlock() }
        if let readDB {
            sqlite3_close(readDB)
            self.readDB = nil
        }
    }

    /// Reclaims freed SQLite pages back to the filesystem without running on the main thread.
    ///
    /// - When `auto_vacuum == INCREMENTAL` (2), runs bounded `PRAGMA incremental_vacuum(chunk)`
    ///   steps, releasing `lock` between chunks so concurrent writers aren't starved, followed by a
    ///   truncating WAL checkpoint.
    /// - On legacy (`auto_vacuum == NONE`) databases whose freelist exceeds `vacuumMinFreelistBytes`,
    ///   checks available disk headroom before switching to `PRAGMA auto_vacuum = INCREMENTAL` and
    ///   running a one-time `VACUUM` so future sweeps stay incremental.
    @discardableResult
    func reclaimSpace(
        incrementalChunkPages: Int = 2_048,
        maxIncrementalChunks: Int = 512,
        vacuumMinFreelistBytes: Int64 = 64 * 1024 * 1024,
        minFreeDiskBytes: Int64 = 1 * 1024 * 1024 * 1024,
        freeSpaceProvider: (() -> Int64?)? = nil,
        dryRun: Bool = false
    ) throws -> ReclaimReport {
        guard !Thread.isMainThread else { throw Failure.mainThreadForbidden }
        let bytesBefore = totalDiskBytes()
        let pageSize = Int64(max(0, (try? pragmaInt("page_size")) ?? 0))
        let effectivePageSize = max(pageSize, 4_096)
        let pageCountBefore = Int64(max(0, (try? pragmaInt("page_count")) ?? 0))
        let freelistBefore = Int64(max(0, (try? pragmaInt("freelist_count")) ?? 0))
        let autoVacuumBefore = (try? pragmaInt("auto_vacuum")) ?? 0

        var report = ReclaimReport(
            mode: .none,
            bytesBefore: bytesBefore,
            bytesAfter: bytesBefore,
            freelistPagesBefore: freelistBefore,
            freelistPagesAfter: freelistBefore,
            pageSize: pageSize,
            autoVacuumBefore: autoVacuumBefore,
            autoVacuumAfter: autoVacuumBefore
        )

        let freelistBytes = freelistBefore * effectivePageSize
        let liveBytes = max(0, pageCountBefore - freelistBefore) * effectivePageSize
        let headroom = min(max(0, minFreeDiskBytes) / 2, 512 * 1024 * 1024)
        let requiredFree = max(liveBytes * 2 + headroom, max(0, minFreeDiskBytes))

        if dryRun {
            if autoVacuumBefore == 2, freelistBefore > 0 {
                report.mode = .incremental
            } else if autoVacuumBefore == 0, freelistBytes >= vacuumMinFreelistBytes {
                let available = freeSpaceProvider?() ?? Self.volumeAvailableBytes(at: url)
                if let available, available >= requiredFree {
                    report.mode = .vacuum
                } else {
                    report.skippedReason = available == nil ? "unknown-disk-space" : "insufficient-disk-space"
                }
            }
            return report
        }

        closeReadConnectionTemporarily()
        _ = checkpointWAL(truncate: true)

        let currentFreelist = Int64(max(0, (try? pragmaInt("freelist_count")) ?? 0))
        let currentPageCount = Int64(max(0, (try? pragmaInt("page_count")) ?? 0))
        let currentAutoVacuum = (try? pragmaInt("auto_vacuum")) ?? autoVacuumBefore

        if currentAutoVacuum == 2 {
            if currentFreelist > 0 {
                let chunk = max(1, incrementalChunkPages)
                let limit = max(1, maxIncrementalChunks)
                var remaining = currentFreelist
                var ranStep = false
                for _ in 0..<limit {
                    do {
                        try execute("PRAGMA incremental_vacuum(\(chunk))")
                        ranStep = true
                    } catch Failure.sqlite(let code, _) where code == SQLITE_BUSY || code == SQLITE_LOCKED {
                        report.skippedReason = "database-busy"
                        break
                    }
                    let nextRemaining = Int64(max(0, (try? pragmaInt("freelist_count")) ?? 0))
                    if nextRemaining == 0 || nextRemaining >= remaining {
                        break
                    }
                    remaining = nextRemaining
                }
                report.mode = ranStep ? .incremental : .checkpoint
                closeReadConnectionTemporarily()
                _ = checkpointWAL(truncate: true)
            } else {
                report.mode = .checkpoint
            }
        } else {
            let liveFreelistBytes = currentFreelist * effectivePageSize
            let liveDataBytes = max(0, currentPageCount - currentFreelist) * effectivePageSize
            let requiredNow = max(liveDataBytes * 2 + headroom, max(0, minFreeDiskBytes))
            if currentAutoVacuum == 0, liveFreelistBytes >= vacuumMinFreelistBytes {
                let available = freeSpaceProvider?() ?? Self.volumeAvailableBytes(at: url)
                guard let available, available >= requiredNow else {
                    report.mode = .checkpoint
                    report.skippedReason = available == nil ? "unknown-disk-space" : "insufficient-disk-space"
                    report.bytesAfter = totalDiskBytes()
                    report.freelistPagesAfter = Int64(max(0, (try? pragmaInt("freelist_count")) ?? 0))
                    report.autoVacuumAfter = (try? pragmaInt("auto_vacuum")) ?? currentAutoVacuum
                    return report
                }
                closeReadConnectionTemporarily()
                do {
                    try locked {
                        guard db != nil else { throw Failure.closed }
                        try execute("PRAGMA auto_vacuum = INCREMENTAL")
                        try execute("VACUUM")
                    }
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    _ = checkpointWAL(truncate: true)
                    for suffix in ["-wal", "-shm"] {
                        let sidecar = url.path + suffix
                        if FileManager.default.fileExists(atPath: sidecar) {
                            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar)
                        }
                    }
                    report.mode = .vacuum
                } catch Failure.sqlite(let code, _) where code == SQLITE_BUSY || code == SQLITE_LOCKED {
                    report.mode = .checkpoint
                    report.skippedReason = "database-busy"
                }
            } else {
                report.mode = .checkpoint
            }
        }

        report.bytesAfter = totalDiskBytes()
        report.freelistPagesAfter = Int64(max(0, (try? pragmaInt("freelist_count")) ?? 0))
        report.autoVacuumAfter = (try? pragmaInt("auto_vacuum")) ?? currentAutoVacuum
        return report
    }

    private static func volumeAvailableBytes(at url: URL) -> Int64? {
        let dir = url.deletingLastPathComponent()
        guard let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let regular = values.volumeAvailableCapacity, regular > 0 {
            return Int64(regular)
        }
        return nil
    }

    /// Opens `directoryURL` by walking every path component with `openat(..., O_DIRECTORY | O_NOFOLLOW)`
    /// (normalizing macOS's standard `/var` -> `/private/var` and `/tmp` -> `/private/tmp` root links)
    /// and verifies `fstat` ownership (`st_uid == geteuid()`). Caller must `close()` the returned FD.
    static func openVerifiedDirectoryFD(at directoryURL: URL, createIfMissing: Bool) throws -> (fd: Int32, canonicalURL: URL) {
        var rawPath = directoryURL.standardizedFileURL.path
        guard rawPath.hasPrefix("/") else {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Directory path must be absolute.")
        }
        if rawPath == "/var" || rawPath.hasPrefix("/var/") {
            rawPath = "/private" + rawPath
        } else if rawPath == "/tmp" || rawPath.hasPrefix("/tmp/") {
            rawPath = "/private" + rawPath
        }
        let components = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Could not open root directory.")
        }
        let uid = geteuid()
        for (idx, comp) in components.enumerated() {
            guard comp != ".", comp != ".." else {
                Darwin.close(currentFD)
                throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Invalid path component in directory.")
            }
            var nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 && errno == ENOENT && createIfMissing {
                if mkdirat(currentFD, comp, 0o700) != 0 && errno != EEXIST {
                    let err = errno
                    Darwin.close(currentFD)
                    throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Could not create directory component '\(comp)' (errno \(err)).")
                }
                nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 {
                let err = errno
                Darwin.close(currentFD)
                let detail = (err == ELOOP || err == ENOTDIR)
                    ? "Directory path contains a symbolic link or non-directory component ('\(comp)')."
                    : "Could not open directory component '\(comp)' (errno \(err))."
                throw Failure.sqlite(code: SQLITE_CANTOPEN, message: detail)
            }
            var st = stat()
            guard fstat(nextFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Path component '\(comp)' is not a real directory.")
            }
            if idx == components.count - 1 && st.st_uid != uid {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                throw Failure.sqlite(code: SQLITE_PERM, message: "Backup directory must be owned by the current user.")
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let canonicalPath: String
        if fcntl(currentFD, F_GETPATH, &pathBuf) == 0 {
            canonicalPath = String(cString: pathBuf)
        } else {
            canonicalPath = "/" + components.joined(separator: "/")
        }
        return (currentFD, URL(fileURLWithPath: canonicalPath, isDirectory: true))
    }

    /// Creates a hot, transactionally consistent SQLite snapshot at `destinationURL` using
    /// SQLite's native online backup API (`sqlite3_backup_init` / `sqlite3_backup_step` /
    /// `sqlite3_backup_finish`). Anchors all filesystem operations to a verified `O_NOFOLLOW`
    /// directory descriptor (`openat` + `fstat` + `renameat`) to eliminate symlink TOCTOU races.
    @discardableResult
    func onlineBackup(to destinationURL: URL, pagesPerStep: Int32 = 256) throws -> Int64 {
        let finalName = destinationURL.lastPathComponent
        guard !finalName.isEmpty, finalName != ".", finalName != "..", !finalName.contains("/") else {
            throw Failure.sqlite(code: SQLITE_MISUSE, message: "Invalid backup filename.")
        }
        let destDirURL = destinationURL.deletingLastPathComponent()
        let (dirFD, canonicalDir) = try Self.openVerifiedDirectoryFD(at: destDirURL, createIfMissing: true)
        defer { Darwin.close(dirFD) }

        let canonicalDest = canonicalDir.appendingPathComponent(finalName)
        let resolvedSrc = url.standardizedFileURL.resolvingSymlinksInPath().path
        if resolvedSrc == canonicalDest.path {
            throw Failure.sqlite(code: SQLITE_MISUSE, message: "Backup destination cannot be the live state database.")
        }
        var srcStat = stat()
        let hasSrcStat = stat(resolvedSrc, &srcStat) == 0
        var destStat = stat()
        if fstatat(dirFD, finalName, &destStat, AT_SYMLINK_NOFOLLOW) == 0 {
            if (destStat.st_mode & S_IFMT) == S_IFLNK {
                throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Refusing to overwrite symlink backup destination.")
            }
            if hasSrcStat && destStat.st_dev == srcStat.st_dev && destStat.st_ino == srcStat.st_ino {
                throw Failure.sqlite(code: SQLITE_MISUSE, message: "Backup destination cannot alias the live state database.")
            }
        }

        let tempName = ".cantrip-backup-\(UUID().uuidString).sqlite"
        let tempFD = openat(dirFD, tempName, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tempFD >= 0 else {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Could not create temporary backup file (errno \(errno)).")
        }
        var tempStat = stat()
        guard fstat(tempFD, &tempStat) == 0,
              (tempStat.st_mode & S_IFMT) == S_IFREG,
              tempStat.st_uid == geteuid() else {
            Darwin.close(tempFD)
            unlinkat(dirFD, tempName, 0)
            throw Failure.sqlite(code: SQLITE_PERM, message: "Temporary backup file failed ownership verification.")
        }
        _ = fchmod(tempFD, 0o600)
        Darwin.close(tempFD)
        var committed = false
        defer {
            if !committed { unlinkat(dirFD, tempName, 0) }
        }

        let tempURL = canonicalDir.appendingPathComponent(tempName)
        var destHandle: OpaquePointer?
        let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let openRC = sqlite3_open_v2(tempURL.path, &destHandle, openFlags, nil)
        guard openRC == SQLITE_OK, let destHandle else {
            let msg = destHandle.map { String(cString: sqlite3_errmsg($0)) } ?? "open destination failed"
            sqlite3_close(destHandle)
            throw Failure.sqlite(code: openRC, message: msg)
        }

        let stepPages = max(16, pagesPerStep)
        let backupErr: (Int32, String)? = try {
            lock.lock()
            defer { lock.unlock() }
            guard let srcDB = db else { throw Failure.closed }
            guard let backup = sqlite3_backup_init(destHandle, "main", srcDB, "main") else {
                let code = sqlite3_errcode(destHandle)
                let msg = String(cString: sqlite3_errmsg(destHandle))
                return (code, msg)
            }
            defer { _ = sqlite3_backup_finish(backup) }
            var rc: Int32 = SQLITE_OK
            repeat {
                rc = sqlite3_backup_step(backup, stepPages)
                if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                    sqlite3_sleep(5)
                }
            } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED
            if rc != SQLITE_DONE {
                let msg = String(cString: sqlite3_errmsg(destHandle))
                return (rc, msg)
            }
            return nil
        }()

        if let (code, msg) = backupErr {
            sqlite3_close(destHandle)
            throw Failure.sqlite(code: code, message: "SQLite online backup failed: \(msg)")
        }

        // Verify snapshot integrity before committing via anchored `renameat`.
        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(destHandle, "PRAGMA quick_check", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else {
            let code = sqlite3_errcode(destHandle)
            sqlite3_close(destHandle)
            throw Failure.sqlite(code: code, message: "Could not verify backup integrity.")
        }
        var checkResult = ""
        if sqlite3_step(checkStmt) == SQLITE_ROW, let cStr = sqlite3_column_text(checkStmt, 0) {
            checkResult = String(cString: cStr)
        }
        sqlite3_finalize(checkStmt)
        sqlite3_close(destHandle)
        guard checkResult.lowercased() == "ok" else {
            throw Failure.sqlite(code: SQLITE_CORRUPT, message: "Backup integrity check failed: \(checkResult)")
        }

        let verifyFD = openat(dirFD, tempName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard verifyFD >= 0 else {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Could not verify backup file before commit.")
        }
        var finalStat = stat()
        let okStat = fstat(verifyFD, &finalStat) == 0
            && (finalStat.st_mode & S_IFMT) == S_IFREG
            && finalStat.st_uid == geteuid()
            && finalStat.st_dev == tempStat.st_dev
            && finalStat.st_ino == tempStat.st_ino
        _ = fchmod(verifyFD, 0o600)
        _ = fsync(verifyFD)
        Darwin.close(verifyFD)
        guard okStat else {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Backup temp file inode or ownership changed unexpectedly before commit.")
        }

        var preRenameStat = stat()
        if fstatat(dirFD, finalName, &preRenameStat, AT_SYMLINK_NOFOLLOW) == 0,
           (preRenameStat.st_mode & S_IFMT) == S_IFLNK {
            throw Failure.sqlite(code: SQLITE_CANTOPEN, message: "Refusing to overwrite symlink backup destination.")
        }
        guard renameat(dirFD, tempName, dirFD, finalName) == 0 else {
            throw Failure.sqlite(code: SQLITE_IOERR, message: "Could not commit backup file (errno \(errno)).")
        }
        committed = true
        _ = fsync(dirFD)
        return Int64(finalStat.st_size)
    }

    func schemaVersion() throws -> Int32 {
        var version: Int32 = 0
        try query("PRAGMA user_version") { row in
            version = sqlite3_column_int(row, 0)
        }
        return version
    }

    func pragmaString(_ name: String) throws -> String {
        var value = ""
        try query("PRAGMA \(name)") { row in
            value = Self.columnText(row, 0)
        }
        return value
    }

    func pragmaInt(_ name: String) throws -> Int32 {
        var value: Int32 = 0
        try query("PRAGMA \(name)") { row in
            value = sqlite3_column_int(row, 0)
        }
        return value
    }

    func meta(_ key: String) throws -> String? {
        var value: String?
        try query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { row in
            value = Self.columnText(row, 0)
        }
        return value
    }

    func setMeta(_ key: String, value: String) throws {
        try run(
            "INSERT OR REPLACE INTO meta(key, value) VALUES (?, ?)",
            [.text(key), .text(value)]
        )
    }

    // MARK: - Transactions & Queries

    @discardableResult
    func inTransaction<T>(_ body: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { throw Failure.closed }
        let isOuter = transactionDepth == 0
        let savepoint = "sp_\(transactionDepth)"
        if isOuter {
            try execute("BEGIN IMMEDIATE")
        } else {
            try execute("SAVEPOINT \(savepoint)")
        }
        transactionDepth += 1
        do {
            let result = try body()
            transactionDepth -= 1
            if isOuter {
                // A count read between a write and its COMMIT saw the old rows: drop it again.
                defer { invalidateCountsWrittenInTransaction() }
                try execute("COMMIT")
            } else {
                try execute("RELEASE SAVEPOINT \(savepoint)")
            }
            return result
        } catch {
            transactionDepth -= 1
            if isOuter {
                try? execute("ROLLBACK")
                invalidateCountsWrittenInTransaction()
            } else {
                try? execute("ROLLBACK TO SAVEPOINT \(savepoint)")
                try? execute("RELEASE SAVEPOINT \(savepoint)")
            }
            cacheLock.withLock { rollbacks &+= 1 }
            throw error
        }
    }

    /// Holds the write connection's lock around `body` without opening a transaction, so a
    /// statement and the in-memory bookkeeping that mirrors it can't interleave with another
    /// thread's.
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// How many transactions or savepoints have rolled back. In-memory mirrors of written rows
    /// compare it to know when something they mirrored was undone.
    var rollbackGeneration: UInt64 { cacheLock.withLock { rollbacks } }

    func execute(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw Failure.closed }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        noteWrite(sql)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            throw Failure.sqlite(code: rc, message: msg)
        }
    }

    func run(_ sql: String, _ bindings: [BindValue] = []) throws {
        _ = try runReturningChanges(sql, bindings)
    }

    @discardableResult
    func runReturningChanges(_ sql: String, _ bindings: [BindValue] = []) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw Failure.closed }
        let stmt = try prepare(sql, on: db)
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt, on: db)
        let rc = sqlite3_step(stmt)
        noteWrite(sql)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw Failure.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    func query(_ sql: String, _ bindings: [BindValue] = [], _ onRow: (OpaquePointer) throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { throw Failure.closed }
        let stmt = try prepare(sql, on: db)
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt, on: db)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try onRow(stmt)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Failure.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    // MARK: - Read Connection

    /// Runs a read-only query on the second connection, under its own lock, so it neither waits
    /// for nor holds up the write connection. It sees every transaction committed before it
    /// starts (WAL snapshot), so a caller that writes and then reads still finds its rows.
    ///
    /// A thread inside its own open transaction stays on the write connection, where its
    /// uncommitted rows are visible. So does everything when the reader can't be opened.
    func readQuery(_ sql: String, _ bindings: [BindValue] = [], _ onRow: (OpaquePointer) throws -> Void) throws {
        if ownsOpenTransaction() { return try query(sql, bindings, onRow) }
        readLock.lock()
        guard let handle = readHandleLocked() else {
            readLock.unlock()
            return try query(sql, bindings, onRow)
        }
        defer { readLock.unlock() }
        let stmt = try prepare(sql, on: handle)
        defer { sqlite3_finalize(stmt) }
        try bind(bindings, to: stmt, on: handle)
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                try onRow(stmt)
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw Failure.sqlite(code: rc, message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// Whether the calling thread is inside its own `inTransaction`. The lock is recursive, so
    /// getting it while a transaction is open means the transaction is this thread's.
    func ownsOpenTransaction() -> Bool {
        guard lock.try() else { return false }
        defer { lock.unlock() }
        return transactionDepth > 0
    }

    /// Call with `readLock` held.
    private func readHandleLocked() -> OpaquePointer? {
        if let readDB { return readDB }
        guard !readUnavailable else { return nil }
        guard let handle = openReader() else {
            readUnavailable = true
            return nil
        }
        readDB = handle
        return handle
    }

    private func openReader() -> OpaquePointer? {
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            return nil
        }
        sqlite3_busy_timeout(handle, 5_000)
        return handle
    }

    /// Whether any blob row is unreferenced, asked on a connection opened just for this scan: it
    /// reads every `session_events` row (seconds on a large, cold database) and must hold up
    /// neither the write connection nor the reader that retrieval is using. `nil` when the scan
    /// could not run.
    private func hasUnreferencedBlobs() -> Bool? {
        let closed: Bool = readLock.withLock { readersClosed }
        guard !closed, let handle = openReader() else { return nil }
        defer { sqlite3_close(handle) }
        guard let stmt = try? prepare(Self.unreferencedBlobsSQL, on: handle) else { return nil }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: return nil
        }
    }

    // MARK: - Cached Row Counts

    /// `SELECT COUNT(*)` of one of `countCachedTables`, reused until that table is written.
    /// Counting an FTS5 table walks all of it, and retrieval asks on every Home turn.
    ///
    /// A write through this connection drops the table's count (again at COMMIT, since a count
    /// read mid-transaction saw the old rows). A commit by another process shows up as a new
    /// `PRAGMA data_version` on the write connection, which drops every count.
    func cachedRowCount(of table: String) -> Int64 {
        guard Self.countCachedTables.contains(table) else {
            var count: Int64 = 0
            try? readQuery("SELECT COUNT(*) FROM \(table)") { count = Self.columnInt64($0, 0) }
            return count
        }
        var version: Int64 = -1
        try? query("PRAGMA data_version") { version = Self.columnInt64($0, 0) }
        let generation: UInt64 = cacheLock.withLock { countGenerations[table, default: 0] }
        if version >= 0, let hit = cacheLock.withLock({ cachedCounts[table] }),
           hit.generation == generation, hit.dataVersion == version {
            return hit.count
        }
        var count: Int64 = 0
        cacheLock.withLock { countScans += 1 }
        do {
            try readQuery("SELECT COUNT(*) FROM \(table)") { count = Self.columnInt64($0, 0) }
        } catch {
            return 0
        }
        if version >= 0 {
            cacheLock.withLock {
                if countGenerations[table, default: 0] == generation {
                    cachedCounts[table] = (generation, version, count)
                }
            }
        }
        return count
    }

    /// How many times `cachedRowCount(of:)` had to count a cached table (tests).
    var rowCountScans: Int { cacheLock.withLock { countScans } }

    /// Call with `lock` held, after the statement ran (so a count read before this bump can
    /// never be stored as current).
    private func noteWrite(_ sql: String) {
        guard sql.contains("_fts") else { return }
        for table in Self.countCachedTables where sql.contains(table) {
            cacheLock.withLock { countGenerations[table, default: 0] &+= 1 }
            if transactionDepth > 0 { tablesWrittenInTransaction.insert(table) }
        }
    }

    /// Call with `lock` held, once the outermost transaction has committed or rolled back.
    private func invalidateCountsWrittenInTransaction() {
        guard !tablesWrittenInTransaction.isEmpty else { return }
        cacheLock.withLock {
            for table in tablesWrittenInTransaction { countGenerations[table, default: 0] &+= 1 }
        }
        tablesWrittenInTransaction.removeAll()
    }

    // MARK: - External Blob Offloading (> 64 KB)

    /// Stores `data` inline as UTF-8 text when `data.count <= blobInlineLimit`, or writes a
    /// content-addressed file under `blobsDirectory` and records metadata in `blobs` when larger.
    func encodePayload(_ data: Data, mimeType: String = "application/json") throws -> (inline: String, blobHash: String?) {
        if data.count <= blobInlineLimit, let inline = String(data: data, encoding: .utf8) {
            return (inline, nil)
        }
        let hash = try storeBlob(data, mimeType: mimeType)
        return ("", hash)
    }

    /// Resolves a payload stored either inline (`inline`) or via `blobHash`.
    func decodePayload(inline: String, blobHash: String?) throws -> Data {
        if let blobHash, !blobHash.isEmpty {
            return try loadBlob(hash: blobHash)
        }
        return Data(inline.utf8)
    }

    /// Writes `data` content-addressed under `blobsDirectory/<h[0..1]>/<hash>.blob` and indexes it.
    @discardableResult
    func storeBlob(_ data: Data, mimeType: String = "application/octet-stream") throws -> String {
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let prefix = String(hash.prefix(2))
        let relativePath = "\(prefix)/\(hash).blob"
        let targetURL = blobsDirectory.appendingPathComponent(relativePath)
        let dirURL = targetURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
            try data.write(to: targetURL, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        }
        try run(
            """
            INSERT OR IGNORE INTO blobs(hash, relative_path, size_bytes, mime_type, created_at)
            VALUES (?, ?, ?, ?, ?)
            """,
            [.text(hash), .text(relativePath), .int(data.count), .text(mimeType), .double(Date().timeIntervalSince1970)]
        )
        blobStoredHookForTesting?(hash)
        return hash
    }

    /// Called after `storeBlob` indexes a blob, before the caller references it. Tests only.
    nonisolated(unsafe) var blobStoredHookForTesting: ((String) -> Void)?

    func loadBlob(hash: String) throws -> Data {
        var relativePath: String?
        try query("SELECT relative_path FROM blobs WHERE hash = ?", [.text(hash)]) { row in
            relativePath = Self.columnText(row, 0)
        }
        let path = relativePath ?? "\(String(hash.prefix(2)))/\(hash).blob"
        let fileURL = blobsDirectory.appendingPathComponent(path)
        guard let data = try? Data(contentsOf: fileURL) else {
            throw Failure.corruptBlob(hash)
        }
        return data
    }

    /// Removes unreferenced external blob files FIRST, deleting each blob's SQLite metadata row
    /// only after `unlink` succeeds (or returns `ENOENT`). Any unlink failure retains its metadata
    /// row for retry on a future prune and throws an error so callers never fail silently.
    @discardableResult
    func pruneUnreferencedBlobs() throws -> Int {
        // Look first without the write lock (see `hasUnreferencedBlobs`). Only when that finds
        // something, or can't tell, does the write transaction below repeat the scan and decide
        // what to unlink. A caller inside its own transaction keeps the one locked scan, which
        // sees its uncommitted rows.
        if !ownsOpenTransaction(),
           MainThreadWork.step("blob-scan", { hasUnreferencedBlobs() }) == false { return 0 }
        var orphans: [(hash: String, relativePath: String)] = []
        var removed = 0
        var firstFailure: (path: String, code: Int32)?
        try inTransaction {
            try query(Self.unreferencedBlobsSQL) { row in
                orphans.append((Self.columnText(row, 0), Self.columnText(row, 1)))
            }
            for item in orphans {
                let filePath = blobsDirectory.appendingPathComponent(item.relativePath).path
                if unlink(filePath) == 0 || errno == ENOENT {
                    try run("DELETE FROM blobs WHERE hash = ?", [.text(item.hash)])
                    removed += 1
                } else if firstFailure == nil {
                    firstFailure = (item.relativePath, errno)
                }
            }
        }
        if let fail = firstFailure {
            throw Failure.sqlite(
                code: SQLITE_IOERR,
                message: "Could not unlink unreferenced blob \(fail.path) (errno \(fail.code)); metadata retained for retry."
            )
        }
        return removed
    }

    private static let unreferencedBlobsSQL = """
        SELECT hash, relative_path FROM blobs
        WHERE hash NOT IN (
            SELECT payload_blob_hash FROM messages WHERE payload_blob_hash IS NOT NULL
            UNION SELECT payload_blob_hash FROM session_events WHERE payload_blob_hash IS NOT NULL
            UNION SELECT payload_blob_hash FROM tasks WHERE payload_blob_hash IS NOT NULL
            UNION SELECT values_blob_hash FROM workspace_records WHERE values_blob_hash IS NOT NULL
            UNION SELECT payload_blob_hash FROM handoffs WHERE payload_blob_hash IS NOT NULL
            UNION SELECT payload_blob_hash FROM background_runs WHERE payload_blob_hash IS NOT NULL
            UNION SELECT payload_blob_hash FROM background_jobs WHERE payload_blob_hash IS NOT NULL
        )
        """

    // MARK: - Column Helpers

    static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(stmt, index).map { String(cString: $0) } ?? ""
    }

    static func columnOptionalText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_text(stmt, index).map { String(cString: $0) }
    }

    static func columnOptionalDouble(_ stmt: OpaquePointer, _ index: Int32) -> Double? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(stmt, index)
    }

    static func columnInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64 {
        sqlite3_column_int64(stmt, index)
    }

    static func columnUInt64(_ stmt: OpaquePointer, _ index: Int32) -> UInt64 {
        UInt64(bitPattern: sqlite3_column_int64(stmt, index))
    }

    // MARK: - Setup & Migrations

    private func configurePragmas() throws {
        // Brand-new databases enable INCREMENTAL auto_vacuum before creating page 1 so future
        // retention sweeps return freed pages in bounded chunks without a full VACUUM rewrite.
        if ((try? pragmaInt("page_count")) ?? 1) == 0 {
            try? execute("PRAGMA auto_vacuum = INCREMENTAL")
        }
        try execute("PRAGMA journal_mode = WAL")
        try execute("PRAGMA synchronous = NORMAL")
        try execute("PRAGMA foreign_keys = ON")
        try execute("PRAGMA temp_store = MEMORY")
        // Ensure WAL/SHM sidecar files stay strictly owner-only once created.
        for suffix in ["-wal", "-shm"] {
            let sidecar = url.path + suffix
            if FileManager.default.fileExists(atPath: sidecar) {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sidecar)
            }
        }
    }

    private func applyMigrations() throws {
        let current = try schemaVersion()
        if current > Self.currentSchemaVersion {
            throw Failure.unsupportedFutureSchema(version: current, supported: Self.currentSchemaVersion)
        }
        var appliedAny = false
        for migration in Self.migrations where migration.version > current {
            try inTransaction {
                for sql in migration.statements {
                    try execute(sql)
                }
                try execute("PRAGMA user_version = \(migration.version)")
            }
            appliedAny = true
        }
        // Unconditionally scrub any external blobs orphaned by a schema migration (e.g., v2 Private
        // Local handoff purge), regardless of whether Keychain secret masking has loaded yet.
        if appliedAny && current > 0 {
            do {
                _ = try pruneUnreferencedBlobs()
            } catch {
                fputs("cantrip-state: migration blob prune deferred for retry: \(error)\n", stderr)
            }
        }
    }

    private func prepare(_ sql: String, on db: OpaquePointer) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw Failure.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
        return stmt
    }

    private func bind(_ bindings: [BindValue], to stmt: OpaquePointer, on db: OpaquePointer) throws {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            let idx = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .null:
                rc = sqlite3_bind_null(stmt, idx)
            case .int64(let v):
                rc = sqlite3_bind_int64(stmt, idx, v)
            case .double(let v):
                rc = sqlite3_bind_double(stmt, idx, v)
            case .text(let s):
                rc = sqlite3_bind_text(stmt, idx, s, -1, transient)
            case .blob(let data):
                rc = data.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(data.count), transient)
                }
            }
            guard rc == SQLITE_OK else {
                throw Failure.sqlite(code: rc, message: String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
