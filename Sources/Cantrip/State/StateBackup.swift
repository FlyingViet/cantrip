import Darwin
import Foundation

/// Generic opt-in periodic online SQLite backup (`sqlite3_backup_*`) to a user-chosen local or
/// mounted directory. Disabled by default (never hardcoded to any personal or external path).
enum StateBackup {
    static let defaultRetentionCount = 7
    static let intervalHoursRange = 1...168
    static let filePrefix = "cantrip-state-"
    static let fileSuffix = ".sqlite"
    private static let manifestFileName = ".cantrip-backup-manifest.json"
    /// Strict exact generated snapshot filename pattern (`cantrip-state-YYYYMMDD-HHMMSS[-HEX6].sqlite`).
    private static let generatedSnapshotPattern = #"^cantrip-state-\d{8}-\d{6}(?:-[0-9A-Fa-f]{6})?\.sqlite$"#

    private static let lastRunKey = "stateBackupLastRunAt"
    private static let lastBytesKey = "stateBackupLastBytes"
    private static let lastErrorKey = "stateBackupLastError"
    private static let lastPathKey = "stateBackupLastPath"

    private static let stampFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMdd-HHmmss"
        return fmt
    }()

    struct Result: Codable, Equatable, Sendable {
        let destinationPath: String
        let bytes: Int64
        let createdAt: Date
        let prunedCount: Int
    }

    enum Failure: Error, LocalizedError {
        case notConfigured
        case invalidDirectory(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "No state backup directory is configured. Set `stateBackupDirectory` in Settings or pass a directory path."
            case .invalidDirectory(let detail):
                return "Invalid backup directory: \(detail)"
            }
        }
    }

    /// Expands and validates a user-chosen backup folder path, walking every existing component
    /// with `O_NOFOLLOW` so neither the leaf nor any ancestor directory can be a symlink.
    static func resolveDirectory(_ rawPath: String) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw Failure.notConfigured }
        guard !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.invalidDirectory("Path contains control characters.")
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw Failure.invalidDirectory("Backup directory must be an absolute path.")
        }
        var normalized = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        if normalized == "/var" || normalized.hasPrefix("/var/") {
            normalized = "/private" + normalized
        } else if normalized == "/tmp" || normalized.hasPrefix("/tmp/") {
            normalized = "/private" + normalized
        }
        // Walk every existing component from `/` rejecting any symlink or non-directory ancestor.
        let parts = normalized.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var prefix = ""
        for part in parts {
            prefix += "/" + part
            var st = stat()
            if lstat(prefix, &st) == 0 {
                let kind = st.st_mode & S_IFMT
                if kind == S_IFLNK {
                    throw Failure.invalidDirectory("Backup path contains a symbolic link component ('\(part)').")
                }
                if kind != S_IFDIR {
                    throw Failure.invalidDirectory("Backup path component '\(part)' is a file, not a folder.")
                }
            } else if errno == ENOENT {
                // Remaining components will be created via anchored `mkdirat` on run.
                break
            } else {
                throw Failure.invalidDirectory("Cannot inspect backup path component '\(part)'.")
            }
        }
        return URL(fileURLWithPath: normalized, isDirectory: true)
    }

    /// Runs one consistent hot online backup of `store` into `directory` using `sqlite3_backup_*`
    /// anchored to a verified `O_NOFOLLOW` directory descriptor, tracks the generated filename in
    /// `.cantrip-backup-manifest.json`, and prunes only manifest-tracked snapshots beyond `retentionCount`.
    @discardableResult
    static func runBackup(
        store: StateStore = .shared,
        into directory: URL,
        retentionCount: Int = defaultRetentionCount,
        now: Date = Date(),
        defaults: UserDefaults = CantripPaths.defaults
    ) throws -> Result {
        let verifiedDir = try resolveDirectory(directory.path)
        let (dirFD, canonicalDir) = try StateDatabase.openVerifiedDirectoryFD(at: verifiedDir, createIfMissing: true)
        defer { Darwin.close(dirFD) }
        store.flushAllStreamedText()

        let baseName = "\(filePrefix)\(stampFormatter.string(from: now))\(fileSuffix)"
        var fileName = baseName
        var st = stat()
        if fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)
            fileName = "\(filePrefix)\(stampFormatter.string(from: now))-\(suffix)\(fileSuffix)"
        }
        let destination = canonicalDir.appendingPathComponent(fileName)

        do {
            let bytes = try store.database.onlineBackup(to: destination)
            let pruned = recordAndPruneSnapshots(
                dirFD: dirFD,
                addedFileName: fileName,
                keep: max(1, retentionCount)
            )
            defaults.set(now.timeIntervalSince1970, forKey: lastRunKey)
            defaults.set(bytes, forKey: lastBytesKey)
            defaults.set(destination.path, forKey: lastPathKey)
            defaults.removeObject(forKey: lastErrorKey)
            return Result(destinationPath: destination.path, bytes: bytes, createdAt: now, prunedCount: pruned)
        } catch {
            defaults.set(error.localizedDescription, forKey: lastErrorKey)
            throw error
        }
    }

    /// Runs a backup if `rawDirectory` is configured and at least `intervalHours` have elapsed.
    @discardableResult
    static func runIfDue(
        rawDirectory: String,
        intervalHours: Int,
        store: StateStore = .shared,
        now: Date = Date(),
        defaults: UserDefaults = CantripPaths.defaults
    ) -> Result? {
        let trimmed = rawDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let interval = TimeInterval(min(max(intervalHours, intervalHoursRange.lowerBound), intervalHoursRange.upperBound)) * 3600
        let lastTs = defaults.double(forKey: lastRunKey)
        if lastTs > 0, now.timeIntervalSince1970 - lastTs < interval - 300 {
            return nil
        }
        guard let dir = try? resolveDirectory(trimmed) else { return nil }
        do {
            let res = try runBackup(store: store, into: dir, now: now, defaults: defaults)
            Log.write("state-backup: backed up state.sqlite (\(StorageUpkeep.format(res.bytes))) to \(res.destinationPath)")
            return res
        } catch {
            Log.write("state-backup: backup failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func statusText(
        rawDirectory: String,
        defaults: UserDefaults = CantripPaths.defaults
    ) -> String {
        let trimmed = rawDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Off (choose a backup folder to enable periodic online SQLite backups)."
        }
        if let err = defaults.string(forKey: lastErrorKey), !err.isEmpty {
            return "Last backup failed: \(err)"
        }
        let lastTs = defaults.double(forKey: lastRunKey)
        guard lastTs > 0 else {
            return "Enabled — waiting for first backup."
        }
        let date = Date(timeIntervalSince1970: lastTs)
        let bytes = Int64(defaults.integer(forKey: lastBytesKey))
        let rel = date.formatted(.relative(presentation: .named))
        return "Last backup \(rel) (\(StorageUpkeep.format(bytes)))."
    }

    private struct BackupManifest: Codable {
        var managedFiles: [String]
    }

    private static func isGeneratedSnapshotName(_ name: String) -> Bool {
        name.range(of: generatedSnapshotPattern, options: .regularExpression) != nil
    }

    private static func readManifest(dirFD: Int32) -> [String] {
        let fd = openat(dirFD, manifestFileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size > 0, st.st_size <= 256 * 1024 else {
            return []
        }
        var data = Data(count: Int(st.st_size))
        let n = data.withUnsafeMutableBytes { buf in
            read(fd, buf.baseAddress, buf.count)
        }
        guard n == Int(st.st_size),
              let decoded = try? JSONDecoder().decode(BackupManifest.self, from: data) else {
            return []
        }
        return decoded.managedFiles.filter(isGeneratedSnapshotName)
    }

    private static func writeManifest(dirFD: Int32, files: [String]) {
        guard let data = try? JSONEncoder().encode(BackupManifest(managedFiles: files)) else { return }
        let tempName = ".cantrip-backup-manifest-\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tempName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        var ok = true
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress {
                let written = write(fd, base, buf.count)
                ok = (written == buf.count)
            }
        }
        _ = fsync(fd)
        Darwin.close(fd)
        if ok {
            if renameat(dirFD, tempName, dirFD, manifestFileName) != 0 {
                unlinkat(dirFD, tempName, 0)
            }
        } else {
            unlinkat(dirFD, tempName, 0)
        }
    }

    /// Records `addedFileName` in the anchored backup manifest and prunes ONLY previously recorded
    /// snapshots matching the exact generated timestamp pattern via `unlinkat(dirFD, ...)`, so
    /// unrelated user files in the backup folder can never be deleted.
    private static func recordAndPruneSnapshots(dirFD: Int32, addedFileName: String, keep: Int) -> Int {
        let uid = geteuid()
        var tracked = readManifest(dirFD: dirFD)
        if !tracked.contains(addedFileName), isGeneratedSnapshotName(addedFileName) {
            tracked.append(addedFileName)
        }
        // Retain only entries that currently exist as user-owned regular non-symlink files.
        var existing: [(name: String, mtime: Double)] = []
        for name in tracked {
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_uid == uid else { continue }
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
            existing.append((name, mtime))
        }
        // Order newest first by generated filename timestamp (descending), breaking ties by mtime.
        existing.sort { a, b in
            if a.name != b.name { return a.name > b.name }
            return a.mtime > b.mtime
        }
        var removed = 0
        var keptNames: [String] = []
        for (idx, item) in existing.enumerated() {
            if idx < keep {
                keptNames.append(item.name)
            } else {
                if unlinkat(dirFD, item.name, 0) == 0 {
                    removed += 1
                } else {
                    keptNames.append(item.name)
                }
            }
        }
        writeManifest(dirFD: dirFD, files: keptNames)
        return removed
    }
}
