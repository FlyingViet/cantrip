import Darwin
import Foundation

/// Automatic, transactional, idempotent first-launch migration from Cantrip's legacy whole-file
/// JSON stores (`home/*.json`, `chats/*.json`, `remote-idempotency.json`) and JSONL `RunJournal`
/// files (`runs/*.jsonl`, `home/runs/*.jsonl`) into `state.sqlite`.
///
/// Guarantees:
/// - Runs inside a single SQLite `BEGIN IMMEDIATE ... COMMIT` transaction (any failure rolls back
///   cleanly without half-migrated state).
/// - Creates a timestamped backup of all legacy files under `<cacheRoot>/legacy-backup-<timestamp>/`
///   before finalizing migration.
/// - Strictly skips Private Local (`ChatSession.privateLocalID`), keeping its isolated 0o600 JSON
///   transcript untouched on disk.
/// - Never moves or modifies `Cantrip Memory/`, `skills/`, or `rules/`.
enum StateMigration {
    static let migrationMetaKey = "legacy_migrated_v1"
    static let backupDirMetaKey = "legacy_backup_dir"

    struct Report: Equatable, Sendable {
        var alreadyMigrated = false
        var backupDirectory: URL?
        var sessionsMigrated = 0
        var messagesMigrated = 0
        var eventsMigrated = 0
        var tasksMigrated = 0
        var workspaceRecordsMigrated = 0
        var artifactsMigrated = 0
        var backgroundRunsMigrated = 0
        var backgroundJobsMigrated = 0
        var handoffsMigrated = 0
        var idempotencyKeysMigrated = 0

        var totalItems: Int {
            sessionsMigrated + messagesMigrated + eventsMigrated + tasksMigrated
                + workspaceRecordsMigrated + artifactsMigrated + backgroundRunsMigrated
                + backgroundJobsMigrated + handoffsMigrated + idempotencyKeysMigrated
        }
    }

    private static let backupStampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt
    }()

    /// Runs automatic migration once for `cacheRoot` (and durable `homeRoot` when migrated to
    /// Application Support) into `store` if not already completed.
    @discardableResult
    static func migrateIfNeeded(
        store: StateStore = .shared,
        cacheRoot: URL = CantripPaths.cache,
        homeRoot: URL? = nil,
        now: Date = Date()
    ) throws -> Report {
        if let done = try store.database.meta(migrationMetaKey), !done.isEmpty {
            var report = Report()
            report.alreadyMigrated = true
            if let backup = try store.database.meta(backupDirMetaKey) {
                report.backupDirectory = URL(fileURLWithPath: backup, isDirectory: true)
            }
            return report
        }

        if homeRoot == nil,
           cacheRoot.standardizedFileURL.path == CantripPaths.cache.standardizedFileURL.path {
            CantripPaths.migrateDurableStateIfNeeded()
        }

        let fm = FileManager.default
        let canonicalCacheRoot = cacheRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let defaultHomeRoot: URL = {
            if let homeRoot { return homeRoot }
            if cacheRoot.standardizedFileURL.path == CantripPaths.cache.standardizedFileURL.path,
               fm.fileExists(atPath: CantripPaths.homeDirectory.path) {
                return CantripPaths.homeDirectory
            }
            return cacheRoot.appendingPathComponent("home", isDirectory: true)
        }()
        let homeDir = defaultHomeRoot
        let canonicalHomeRoot = homeDir.standardizedFileURL.resolvingSymlinksInPath().path
        let chatsDir = cacheRoot.appendingPathComponent("chats", isDirectory: true)
        let runsDir = cacheRoot.appendingPathComponent("runs", isDirectory: true)
        let homeRunsDir = homeDir.appendingPathComponent("runs", isDirectory: true)

        let tasksURL = homeDir.appendingPathComponent("tasks.json")
        let artifactsURL = homeDir.appendingPathComponent("artifacts.json")
        let bgRunsURL = homeDir.appendingPathComponent("background-runs.json")
        let bgJobsURL = homeDir.appendingPathComponent("background-jobs.json")
        let handoffsURL = homeDir.appendingPathComponent("handoff-log.json")
        let idempotencyURL = cacheRoot.appendingPathComponent("remote-idempotency.json")

        let chatFiles = ((try? fm.contentsOfDirectory(
            at: chatsDir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        )) ?? []).filter { url in
            guard url.pathExtension == "json",
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  !StateStore.isExcludedSession(id) else { return false }
            return isSafeRegularFile(url, inside: canonicalCacheRoot)
        }

        let runFiles = (
            ((try? fm.contentsOfDirectory(at: runsDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? [])
                .map { (url: $0, isHomeRun: false, rel: "runs/\($0.lastPathComponent)", root: canonicalCacheRoot) }
            + ((try? fm.contentsOfDirectory(at: homeRunsDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])) ?? [])
                .map { (url: $0, isHomeRun: true, rel: "home/runs/\($0.lastPathComponent)", root: canonicalHomeRoot) }
        ).filter { entry in
            guard entry.url.pathExtension == "jsonl",
                  let id = UUID(uuidString: entry.url.deletingPathExtension().lastPathComponent),
                  !StateStore.isExcludedSession(id) else { return false }
            return isSafeRegularFile(entry.url, inside: entry.root)
        }

        var legacyFilesToBackup: [(source: URL, relative: String, root: String)] = []
        for (url, rel, root) in [
            (tasksURL, "home/tasks.json", canonicalHomeRoot),
            (artifactsURL, "home/artifacts.json", canonicalHomeRoot),
            (bgRunsURL, "home/background-runs.json", canonicalHomeRoot),
            (bgJobsURL, "home/background-jobs.json", canonicalHomeRoot),
            (handoffsURL, "home/handoff-log.json", canonicalHomeRoot),
            (idempotencyURL, "remote-idempotency.json", canonicalCacheRoot),
        ] where isSafeRegularFile(url, inside: root) {
            legacyFilesToBackup.append((url, rel, root))
        }
        for file in chatFiles {
            legacyFilesToBackup.append((file, "chats/\(file.lastPathComponent)", canonicalCacheRoot))
        }
        for entry in runFiles {
            legacyFilesToBackup.append((entry.url, entry.rel, entry.root))
        }

        var report = Report()
        guard !legacyFilesToBackup.isEmpty else {
            try store.database.setMeta(migrationMetaKey, value: ISO8601DateFormatter().string(from: now))
            return report
        }

        // 1. Copy every verified regular non-symlink legacy file into a 0700 timestamped backup
        //    directory with strict 0600 file permissions (non-destructive).
        let backupParent = (homeRoot == nil && cacheRoot.standardizedFileURL.path == CantripPaths.cache.standardizedFileURL.path)
            ? CantripPaths.appSupport
            : cacheRoot
        let backupRoot = backupParent.appendingPathComponent(
            "legacy-backup-\(backupStampFormatter.string(from: now))",
            isDirectory: true
        )
        try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupRoot.path)
        for item in legacyFilesToBackup {
            guard let raw = readSafeRegularFile(item.source, inside: item.root) else { continue }
            let dest = backupRoot.appendingPathComponent(item.relative)
            let destDir = dest.deletingLastPathComponent()
            try fm.createDirectory(
                at: destDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destDir.path)
            try raw.write(to: dest, options: [.atomic])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        }
        report.backupDirectory = backupRoot

        let decoder = JSONDecoder()
        let eventEncoder = JSONEncoder()
        eventEncoder.dateEncodingStrategy = .iso8601
        eventEncoder.outputFormatting = [.sortedKeys]

        // 2. Migrate everything inside a single atomic SQLite transaction (using O_NOFOLLOW reads).
        try store.database.inTransaction {
            // Home tasks & normalized workspace records
            if let data = readSafeRegularFile(tasksURL, inside: canonicalHomeRoot),
               let tasks = try? decoder.decode([CantripHomeTask].self, from: data) {
                try store.saveTasks(tasks)
                report.tasksMigrated = tasks.count
                report.workspaceRecordsMigrated = tasks.reduce(0) { $0 + ($1.workspace?.records.count ?? 0) }
            }

            // Home artifacts
            if let data = readSafeRegularFile(artifactsURL, inside: canonicalHomeRoot),
               let artifacts = try? decoder.decode([CantripHomeArtifact].self, from: data) {
                try store.saveArtifacts(artifacts)
                report.artifactsMigrated = artifacts.count
            }

            // Home background runs
            if let data = readSafeRegularFile(bgRunsURL, inside: canonicalHomeRoot),
               let runs = try? decoder.decode([CantripHomeBackgroundRun].self, from: data) {
                try store.saveBackgroundRuns(runs)
                report.backgroundRunsMigrated = runs.count
            }

            // Home background jobs
            if let data = readSafeRegularFile(bgJobsURL, inside: canonicalHomeRoot),
               let jobs = try? decoder.decode([CantripHomeBackgroundJob].self, from: data) {
                try store.saveBackgroundJobs(jobs)
                report.backgroundJobsMigrated = jobs.count
            }

            // Handoff log
            if let data = readSafeRegularFile(handoffsURL, inside: canonicalHomeRoot),
               let handoffs = try? decoder.decode([HandoffRecord].self, from: data) {
                try store.saveHandoffs(handoffs)
                report.handoffsMigrated = handoffs.count
            }

            // Remote message idempotency keys
            if let data = readSafeRegularFile(idempotencyURL, inside: canonicalCacheRoot),
               let records = try? decoder.decode([StateStore.IdempotencyRow].self, from: data) {
                for rec in records where !StateStore.isExcludedSession(rec.sessionID) {
                    try store.upsertIdempotencyRow(rec)
                    report.idempotencyKeysMigrated += 1
                }
            }

            // Chat transcripts (`chats/*.json`, skipping Private Local and any symlinks)
            for file in chatFiles {
                guard let sessionID = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                      !StateStore.isExcludedSession(sessionID),
                      let data = readSafeRegularFile(file, inside: canonicalCacheRoot),
                      let messages = try? decoder.decode([ChatMessage].self, from: data) else { continue }
                let mtime = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
                let firstTitle = messages.first(where: { $0.role == .user }).map { String($0.text.prefix(60)) } ?? ""
                try store.saveMessages(
                    sessionID: sessionID,
                    messages: messages,
                    sessionTitle: firstTitle,
                    isHomeRun: false,
                    now: mtime
                )
                report.sessionsMigrated += 1
                report.messagesMigrated += messages.count
            }

            // Active & historical RunJournal JSONL files (`runs/*.jsonl` & `home/runs/*.jsonl`)
            for entry in runFiles {
                guard let sessionID = UUID(uuidString: entry.url.deletingPathExtension().lastPathComponent),
                      !StateStore.isExcludedSession(sessionID) else { continue }
                let loaded = RunJournal.load(from: entry.url)
                guard !loaded.events.isEmpty else { continue }
                try store.ensureSessionRow(id: sessionID, isHomeRun: entry.isHomeRun, now: now)
                var nextSeq: UInt64 = store.latestDurableSeq(for: sessionID)
                for event in loaded.events {
                    let candidate = event.sequence > 0 ? UInt64(event.sequence) : (nextSeq + 1)
                    let seq = max(nextSeq + 1, candidate)
                    nextSeq = seq
                    var stamped = event
                    stamped.sequence = Int(seq)
                    let payload = try eventEncoder.encode(stamped)
                    _ = try store.appendSessionEvent(
                        sessionID: sessionID,
                        runID: event.runID,
                        kind: event.kind.rawValue,
                        timestamp: event.timestamp,
                        messageID: event.messageID,
                        payloadData: payload,
                        explicitSeq: seq,
                        flushPendingStream: false
                    )
                    report.eventsMigrated += 1
                }
            }

            try store.database.setMeta(migrationMetaKey, value: ISO8601DateFormatter().string(from: now))
            try store.database.setMeta(backupDirMetaKey, value: backupRoot.path)
        }

        // Remove migrated JSONL run journals so only SQLite holds live run events (backups remain intact).
        for entry in runFiles where isSafeRegularFile(entry.url, inside: entry.root) {
            try? fm.removeItem(at: entry.url)
        }
        return report
    }

    /// True iff `url` is a regular non-symlink file whose canonical resolved path sits strictly inside `canonicalRoot`.
    private static func isSafeRegularFile(_ url: URL, inside canonicalRoot: String) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return false }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        return resolved.hasPrefix(canonicalRoot + "/")
    }

    /// Reads a regular non-symlink file using `O_NOFOLLOW` after verifying canonical root containment.
    private static func readSafeRegularFile(_ url: URL, inside canonicalRoot: String) -> Data? {
        guard isSafeRegularFile(url, inside: canonicalRoot) else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try? handle.readToEnd()
    }
}
