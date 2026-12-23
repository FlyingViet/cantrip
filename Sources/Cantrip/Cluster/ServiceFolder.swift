import CryptoKit
import Foundation
import SQLite3
#if canImport(CantripCluster)
import CantripCluster

/// A service's data folder on its way between devices: only the files the other side doesn't have
/// travel, in one archive that arrives whole or not at all. A SQLite database is copied through
/// SQLite, so it is consistent while the service still writes to it.
enum ServiceFolder {
    struct Entry: Codable, Equatable { var hash: String; var size: Int; var run: Bool }
    typealias Manifest = [String: Entry]

    static let skipped = ["-wal", "-shm", "-journal"]
    static let largest = 50_000_000_000

    private static func isDatabase(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 16)) == Data("SQLite format 3\0".utf8)
    }

    /// Relative path and place of every regular file; links and special files stay behind.
    private static func files(_ folder: URL) throws -> [(path: String, url: URL)] {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            throw ClusterError(code: "data", message: "The data folder couldn't be read.", status: 500)
        }
        var out: [(String, URL)] = []
        for case let url as URL in all {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            let path = String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))
            // A database's side files are inside its copy.
            if let suffix = skipped.first(where: path.hasSuffix), FileManager.default.fileExists(atPath: String(url.path.dropLast(suffix.count))) { continue }
            out.append((path, url))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    private static func entry(_ url: URL, run: Bool) throws -> Entry {
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        return Entry(hash: try ClusterRunner.hash(url), size: size, run: run)
    }

    /// What this folder holds. A database counts as it is on disk; that is enough to tell a copy that is current.
    static func manifest(_ folder: URL) throws -> Manifest {
        var out: Manifest = [:]
        for f in try files(folder) { out[f.path] = try entry(f.url, run: FileManager.default.isExecutableFile(atPath: f.url.path)) }
        return out
    }

    private static func snapshot(_ from: URL, to: URL) throws {
        var source: OpaquePointer?, target: OpaquePointer?
        defer { sqlite3_close(source); sqlite3_close(target) }
        guard sqlite3_open_v2(from.path, &source, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, sqlite3_open(to.path, &target) == SQLITE_OK else {
            throw ClusterError(code: "data", message: "\(from.lastPathComponent) couldn't be copied.", status: 500)
        }
        sqlite3_busy_timeout(source, 10_000)
        let backup = sqlite3_backup_init(target, "main", source, "main")
        var step = SQLITE_OK
        if backup != nil {
            repeat { step = sqlite3_backup_step(backup, -1) } while step == SQLITE_BUSY || step == SQLITE_LOCKED
        }
        guard backup != nil, sqlite3_backup_finish(backup) == SQLITE_OK, step == SQLITE_DONE,
              sqlite3_exec(target, "PRAGMA journal_mode=DELETE", nil, nil, nil) == SQLITE_OK else {
            throw ClusterError(code: "data", message: "\(from.lastPathComponent) couldn't be copied.", status: 500)
        }
    }

    /// Writes an archive of what `have` lacks, with the whole folder's manifest inside.
    static func pack(_ folder: URL, have: Manifest, to archive: URL) throws {
        let fm = FileManager.default, stage = archive.deletingLastPathComponent().appendingPathComponent("pack-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage.appendingPathComponent("files"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var manifest: Manifest = [:], total = 0
        for (path, url) in try files(folder) {
            let to = stage.appendingPathComponent("files/\(path)"), run = fm.isExecutableFile(atPath: url.path)
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                // A clone where the disk can: what is hashed is then what is sent, whatever the service writes meanwhile.
                if isDatabase(url) { try snapshot(url, to: to) } else { try fm.copyItem(at: url, to: to) }
            } catch where !fm.fileExists(atPath: url.path) { continue } // Deleted since it was listed.
            let e = try entry(to, run: run)
            manifest[path] = e
            total += e.size
            if have[path]?.hash == e.hash { try fm.removeItem(at: to) }
        }
        guard total <= largest else { throw ClusterError(code: "data", message: "The data folder is over 50 GB, too large to move.", status: 409) }
        try PrivateFile.write(manifest, to: stage.appendingPathComponent("manifest.json"))
        try? fm.removeItem(at: archive)
        let result = try ProcessRunner.run("/usr/bin/tar", ["-cf", archive.path, "-C", stage.path, "manifest.json", "files"], environment: ["COPYFILE_DISABLE": "1", "PATH": "/usr/bin:/bin"], errorOutput: .merge, timeout: 1800)
        guard result.succeeded else { throw ClusterError(code: "data", message: "The data couldn't be packed.", status: 500) }
    }

    /// Makes `folder` what the archive says. Files it already has stay; every file is checked before anything changes.
    /// `replace` false keeps what was there under another name: it may hold something no other device has.
    static func unpack(_ archive: URL, into folder: URL, replace: Bool) throws {
        let fm = FileManager.default, parent = folder.deletingLastPathComponent(), stage = parent.appendingPathComponent(".cantrip-\(UUID().uuidString)")
        func damaged() -> ClusterError { ClusterError(code: "damaged", message: "The data didn't arrive whole. Nothing was changed.", status: 409) }
        defer { try? fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let result = try ProcessRunner.run("/usr/bin/tar", ["-xf", archive.path, "-C", stage.path], errorOutput: .merge, timeout: 1800)
        guard result.succeeded, let manifest = try PrivateFile.read(Manifest.self, from: stage.appendingPathComponent("manifest.json")),
              manifest.keys.allSatisfy(ClusterBundles.isSafe) else { throw damaged() }
        let new = stage.appendingPathComponent("files")
        for (path, e) in manifest {
            let to = new.appendingPathComponent(path)
            if !fm.fileExists(atPath: to.path) {
                try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                do { try fm.copyItem(at: folder.appendingPathComponent(path), to: to) } catch { throw damaged() }
            }
            guard (try fm.attributesOfItem(atPath: to.path)[.type] as? FileAttributeType) == .typeRegular, try ClusterRunner.hash(to) == e.hash else { throw damaged() }
            chmod(to.path, e.run ? 0o700 : 0o600)
        }
        guard Set(try files(new).map(\.path)) == Set(manifest.keys) else { throw damaged() }
        if fm.fileExists(atPath: folder.path) {
            if replace {
                _ = try fm.replaceItemAt(folder, withItemAt: new)
                return
            }
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
            try fm.moveItem(at: folder, to: parent.appendingPathComponent("\(folder.lastPathComponent).kept-\(stamp)-\(UUID().uuidString.prefix(4))"))
        }
        try fm.moveItem(at: new, to: folder)
    }
}
#endif
