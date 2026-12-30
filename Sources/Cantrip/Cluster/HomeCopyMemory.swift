import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The memory folder on a device that only has a copy: brought to what the main device has, and read-only. What was
/// there before and differs is moved aside, never deleted.
final class HomeCopyMemory {
    private struct Kept: Codable, Equatable { var size: Int, modified: Double }
    let folder: URL
    private let aside: URL, list: URL
    private var kept: [String: Kept]
    private let fm = FileManager.default

    init(_ folder: URL, cluster: URL) {
        self.folder = folder.resolvingSymlinksInPath()
        list = cluster.appendingPathComponent("home-copy-memory.json")
        aside = Self.before(cluster).appendingPathComponent("memory")
        kept = ((try? PrivateFile.read([String: Kept].self, from: list)) ?? nil) ?? [:]
    }

    static func before(_ cluster: URL) -> URL {
        let f = DateFormatter()
        (f.locale, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyy-MM-dd-HHmmss")
        return cluster.appendingPathComponent("home-before/\(f.string(from: Date()))")
    }

    private static func stat(_ url: URL) -> Kept? {
        var s = Darwin.stat()
        guard lstat(url.path, &s) == 0 else { return nil }
        return Kept(size: Int(s.st_size), modified: Double(s.st_mtimespec.tv_sec) + Double(s.st_mtimespec.tv_nsec) / 1e9)
    }

    private func moveAside(_ relative: String) throws {
        let to = aside.appendingPathComponent(relative), from = folder.appendingPathComponent(relative)
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.removeItem(at: to)
        try writable(from.deletingLastPathComponent()) { try fm.moveItem(at: from, to: to) }
        Log.write("home-copy: a memory file that differed here was moved to home-before") // No name: it may say something private.
    }

    /// Its folder takes changes only for the moment that `body` needs.
    private func writable(_ directory: URL, _ body: () throws -> Void) throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        // Parents that don't exist yet, inside read-only ones.
        var up = directory, missing: [URL] = []
        while !fm.fileExists(atPath: up.path), up.path.count > folder.path.count { missing.append(up); up.deleteLastPathComponent() }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: up.path)
        for url in missing.reversed() { try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        defer { for url in [up] + missing { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path) } }
        try body()
    }

    /// `path` is "memory/…", checked by `HomeCopy.isSafe`.
    func write(_ path: String, _ data: Data, modified: Double) throws {
        let relative = String(path.dropFirst("memory/".count)), url = folder.appendingPathComponent(relative)
        guard url.standardizedFileURL.path.hasPrefix(folder.path + "/") else { return }
        if let now = Self.stat(url) {
            if now != kept[relative] {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true, (try? Data(contentsOf: url)) == data {} else { try moveAside(relative) }
            }
        }
        try writable(url.deletingLastPathComponent()) {
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified), .posixPermissions: 0o400], ofItemAtPath: url.path)
        }
        kept[relative] = Self.stat(url)
    }

    func remove(_ path: String) throws {
        let relative = String(path.dropFirst("memory/".count)), url = folder.appendingPathComponent(relative)
        guard let now = Self.stat(url) else { kept[relative] = nil; return }
        if now != kept[relative] { try moveAside(relative) } else { try writable(url.deletingLastPathComponent()) { try fm.removeItem(at: url) } }
        kept[relative] = nil
    }

    /// `all` is the whole of the main device's memory: anything else here goes aside.
    func finish(_ all: Set<String>) throws {
        for path in HomeCopySource.list(folder, "memory").keys where !all.contains(path) { try remove(path) }
        try save()
    }

    func save() throws { try PrivateFile.write(kept, to: list) }

    /// This device writes the memory again.
    static func unlock(_ folder: URL, cluster: URL) {
        let list = cluster.appendingPathComponent("home-copy-memory.json"), fm = FileManager.default
        guard fm.fileExists(atPath: list.path) else { return }
        let base = folder.resolvingSymlinksInPath()
        // A folder before what it holds.
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path)
        let all = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        while let url = all?.nextObject() as? URL {
            guard let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isSymbolicLink != true else { continue }
            try? fm.setAttributes([.posixPermissions: v.isDirectory == true ? 0o755 : 0o644], ofItemAtPath: url.path)
        }
        try? fm.removeItem(at: list)
    }
}

/// What tabs on other devices said, for the daily log in the main device's memory.
enum HomeCopyExchanges {
    static func file(_ host: ClusterHost) -> URL { host.folder.appendingPathComponent("home-exchanges.json") }

    static func add(_ json: [String: Any], to memory: URL, _ host: ClusterHost) throws {
        guard let id = json["id"] as? String, id.count <= 64, let day = json["day"] as? String, day.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil,
              let entry = json["entry"] as? String, entry.utf8.count <= 1_000_000 else { throw ClusterError(code: "bad-request", message: "Malformed request.") }
        var known = ((try? PrivateFile.read([String].self, from: file(host))) ?? nil) ?? []
        guard !known.contains(id) else { return } // Its answer was lost, and it asked again.
        let sessions = memory.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileAppend.append(Data(entry.utf8), to: sessions.appendingPathComponent("\(day).md"))
        known.append(id)
        try PrivateFile.write(Array(known.suffix(1_000)), to: file(host))
    }
}
#endif
