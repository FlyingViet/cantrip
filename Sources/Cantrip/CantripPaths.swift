import Darwin
import Foundation
import os

/// Where Cantrip keeps disposable caches (`~/.cache/Cantrip`) vs. durable state
/// (`~/Library/Application Support/Cantrip`).
///
/// Built from the home folder on each use, so a process started with CFFIXED_USER_HOME
/// (the standalone test suites) gets its own. Inside `swift test` / Xcode's `xctest` runner,
/// redirects to a per-process scratch root automatically so XCTests can never mutate the live
/// user's RunJournals, transcripts, suggestions, or mascots.
enum CantripPaths {
    struct DurableMigrationReport: Equatable, Sendable {
        var movedDatabase = false
        var movedBlobs = false
        var movedHome = false
        var mergedHomeFiles = 0
        var createdHomeSymlink = false
    }

    private static let durableMigrationLock = OSAllocatedUnfairLock(initialState: Set<String>())

    /// True only when loaded inside `swift test` / Xcode's `xctest` runner (never in Cantrip.app
    /// or standalone `swiftc` test binaries).
    static let isXCTestHost: Bool = {
        let env = ProcessInfo.processInfo.environment
        let isRunner = Bundle.main.bundleIdentifier == "com.apple.dt.xctest.tool"
            || env["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName == "xctest"
            || ProcessInfo.processInfo.processName == "swiftpm-testing-helper"
        return isRunner && NSClassFromString("XCTestCase") != nil
    }()

    /// Isolated scratch home root for `xctest` processes (nested under `CFFIXED_USER_HOME` when
    /// provided so external temp homes clean it up and parallel `xctest` workers stay isolated).
    static let xctestHomeDirectory: URL? = {
        guard isXCTestHost else { return nil }
        let parent = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        // A test that starts its second device again gives it the same home.
        let name = ProcessInfo.processInfo.environment["CANTRIP_XCTEST_HOME_NAME"] ?? "\(ProcessInfo.processInfo.processIdentifier)"
        let root = parent.appendingPathComponent("cantrip-xctest-home-\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }()

    /// Isolated per-process UserDefaults suite under `xctest`; `UserDefaults.standard` everywhere else.
    static let defaults: UserDefaults = {
        if isXCTestHost {
            let name = "cantrip-xctest-\(ProcessInfo.processInfo.processIdentifier)"
            if let suite = UserDefaults(suiteName: name) {
                suite.removePersistentDomain(forName: name)
                return suite
            }
        }
        return UserDefaults.standard
    }()

    /// Disposable cache root: `~/.cache/Cantrip` (isolated under `xctest`).
    static var cache: URL {
        let base = xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent(".cache/Cantrip", isDirectory: true)
    }

    /// `relativePath` inside the disposable cache folder, such as "runs" or "notifications/state.json".
    static func cache(_ relativePath: String, isDirectory: Bool = false) -> URL {
        cache.appendingPathComponent(relativePath, isDirectory: isDirectory)
    }

    /// Durable state root: `~/Library/Application Support/Cantrip` (isolated under `xctest`).
    static var appSupport: URL {
        let base = xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("Library/Application Support/Cantrip", isDirectory: true)
    }

    /// `relativePath` inside `~/Library/Application Support/Cantrip` (isolated under `xctest`).
    static func appSupport(_ relativePath: String, isDirectory: Bool = false) -> URL {
        appSupport.appendingPathComponent(relativePath, isDirectory: isDirectory)
    }

    /// Primary embedded SQLite WAL + FTS5 state database (`~/Library/Application Support/Cantrip/state.sqlite`).
    static var stateDatabase: URL {
        appSupport("state.sqlite")
    }

    /// Content-addressed disk store for large payloads/artifacts (> 64 KB) referenced from SQLite.
    static var blobsDirectory: URL {
        appSupport("blobs", isDirectory: true)
    }

    /// Durable Cantrip Home directory (`~/Library/Application Support/Cantrip/home`, including `artifacts/`).
    static var homeDirectory: URL {
        appSupport("home", isDirectory: true)
    }

    /// Legacy cache-folder locations from earlier builds (migrated seamlessly on first launch).
    static var legacyCacheStateDatabase: URL { cache("state.sqlite") }
    static var legacyCacheBlobsDirectory: URL { cache("blobs", isDirectory: true) }
    static var legacyCacheHomeDirectory: URL { cache("home", isDirectory: true) }

    /// Seamlessly migrates durable state (`state.sqlite`, `blobs/`, and `home/` with user artifacts)
    /// from `~/.cache/Cantrip/` into `~/Library/Application Support/Cantrip/` on upgrade, leaving a
    /// compatibility symlink at `~/.cache/Cantrip/home` so existing scripts/paths keep working with
    /// zero data loss. Safe, idempotent, and symlink-resistant (`lstat`).
    @discardableResult
    static func migrateDurableStateIfNeeded(
        cacheRoot: URL = CantripPaths.cache,
        appSupportRoot: URL = CantripPaths.appSupport,
        force: Bool = false
    ) -> DurableMigrationReport {
        let cacheKey = "\(cacheRoot.standardizedFileURL.path)->\(appSupportRoot.standardizedFileURL.path)"
        if !force {
            let alreadyRan = durableMigrationLock.withLock { set -> Bool in
                if set.contains(cacheKey) { return true }
                set.insert(cacheKey)
                return false
            }
            if alreadyRan { return DurableMigrationReport() }
        }

        let fm = FileManager.default
        var report = DurableMigrationReport()
        // Open and retain O_NOFOLLOW directory descriptors for both roots so same-volume moves
        // execute via descriptor-anchored `renameat` / `fstatat` / `symlinkat` with zero symlink TOCTOU.
        guard let (appSupportFD, verifiedAppSupport) = openAnchoredDirectoryFD(appSupportRoot, createIfMissing: true) else {
            return report
        }
        defer { Darwin.close(appSupportFD) }
        guard let (cacheFD, verifiedCache) = openAnchoredDirectoryFD(cacheRoot, createIfMissing: false) else {
            return report
        }
        defer { Darwin.close(cacheFD) }

        // 1. Move legacy state.sqlite (+ WAL/SHM) from cacheFD into appSupportFD if needed.
        if !entryExists(dirFD: appSupportFD, name: "state.sqlite"),
           isRegularEntry(dirFD: cacheFD, name: "state.sqlite") {
            if anchoredMove(fromFD: cacheFD, fromDir: verifiedCache, name: "state.sqlite",
                            toFD: appSupportFD, toDir: verifiedAppSupport, fm: fm) {
                _ = fchmodat(appSupportFD, "state.sqlite", 0o600, AT_SYMLINK_NOFOLLOW)
                for side in ["state.sqlite-wal", "state.sqlite-shm"] {
                    if isRegularEntry(dirFD: cacheFD, name: side),
                       !entryExists(dirFD: appSupportFD, name: side) {
                        if anchoredMove(fromFD: cacheFD, fromDir: verifiedCache, name: side,
                                        toFD: appSupportFD, toDir: verifiedAppSupport, fm: fm) {
                            _ = fchmodat(appSupportFD, side, 0o600, AT_SYMLINK_NOFOLLOW)
                        }
                    }
                }
                report.movedDatabase = true
            }
        }

        // 2. Move/merge legacy blobs/ from cacheFD into appSupportFD.
        let oldBlobs = verifiedCache.appendingPathComponent("blobs", isDirectory: true)
        let newBlobs = verifiedAppSupport.appendingPathComponent("blobs", isDirectory: true)
        if isDirectoryEntry(dirFD: cacheFD, name: "blobs") {
            if !entryExists(dirFD: appSupportFD, name: "blobs") {
                if anchoredMove(fromFD: cacheFD, fromDir: verifiedCache, name: "blobs",
                                toFD: appSupportFD, toDir: verifiedAppSupport, fm: fm) {
                    report.movedBlobs = true
                }
            } else {
                let merged = mergeDirectoryNonDestructively(from: oldBlobs, into: newBlobs, fm: fm)
                if merged > 0 { report.movedBlobs = true }
            }
        }

        // 3. Move/merge legacy home/ (including user artifacts/) into appSupportFD/home and install
        //    an anchored compatibility symlink at cacheFD/home -> verifiedAppSupport/home.
        let oldHome = verifiedCache.appendingPathComponent("home", isDirectory: true)
        let newHome = verifiedAppSupport.appendingPathComponent("home", isDirectory: true)
        if isDirectoryEntry(dirFD: cacheFD, name: "home") {
            if !entryExists(dirFD: appSupportFD, name: "home") {
                if anchoredMove(fromFD: cacheFD, fromDir: verifiedCache, name: "home",
                                toFD: appSupportFD, toDir: verifiedAppSupport, fm: fm) {
                    report.movedHome = true
                    if symlinkat(newHome.path, cacheFD, "home") == 0 {
                        report.createdHomeSymlink = true
                    }
                }
            } else {
                report.mergedHomeFiles = mergeDirectoryNonDestructively(from: oldHome, into: newHome, fm: fm)
                if isEmptyDirectoryTree(oldHome, fm: fm) {
                    if unlinkat(cacheFD, "home", AT_REMOVEDIR) == 0,
                       symlinkat(newHome.path, cacheFD, "home") == 0 {
                        report.createdHomeSymlink = true
                    }
                }
            }
        } else if !entryExists(dirFD: cacheFD, name: "home"),
                  isDirectoryEntry(dirFD: appSupportFD, name: "home") {
            if symlinkat(newHome.path, cacheFD, "home") == 0 {
                report.createdHomeSymlink = true
            }
        }

        return report
    }

    /// Walks every path component from `/` using `openat(..., O_DIRECTORY | O_NOFOLLOW)`
    /// (normalizing macOS `/var` -> `/private/var` and `/tmp` -> `/private/tmp`) and verifies
    /// user ownership on the target directory. Caller owns and must `close()` the returned FD.
    static func openAnchoredDirectoryFD(_ url: URL, createIfMissing: Bool) -> (Int32, URL)? {
        var rawPath = url.standardizedFileURL.path
        guard rawPath.hasPrefix("/") else { return nil }
        if rawPath == "/var" || rawPath.hasPrefix("/var/") {
            rawPath = "/private" + rawPath
        } else if rawPath == "/tmp" || rawPath.hasPrefix("/tmp/") {
            rawPath = "/private" + rawPath
        }
        let components = rawPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var currentFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard currentFD >= 0 else { return nil }
        let uid = geteuid()
        for (idx, comp) in components.enumerated() {
            guard comp != ".", comp != ".." else {
                Darwin.close(currentFD)
                return nil
            }
            var nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 && errno == ENOENT && createIfMissing {
                if mkdirat(currentFD, comp, 0o700) != 0 && errno != EEXIST {
                    Darwin.close(currentFD)
                    return nil
                }
                nextFD = openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            guard nextFD >= 0 else {
                Darwin.close(currentFD)
                return nil
            }
            var st = stat()
            guard fstat(nextFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                return nil
            }
            if idx == components.count - 1 && st.st_uid != uid {
                Darwin.close(nextFD)
                Darwin.close(currentFD)
                return nil
            }
            Darwin.close(currentFD)
            currentFD = nextFD
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let canonicalURL: URL
        if fcntl(currentFD, F_GETPATH, &pathBuf) == 0 {
            canonicalURL = URL(fileURLWithPath: String(cString: pathBuf), isDirectory: true)
        } else {
            canonicalURL = URL(fileURLWithPath: "/" + components.joined(separator: "/"), isDirectory: true)
        }
        return (currentFD, canonicalURL)
    }

    private static func entryExists(dirFD: Int32, name: String) -> Bool {
        var st = stat()
        return fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0
    }

    private static func isRegularEntry(dirFD: Int32, name: String) -> Bool {
        var st = stat()
        return fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func isDirectoryEntry(dirFD: Int32, name: String) -> Bool {
        var st = stat()
        return fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func anchoredMove(
        fromFD: Int32, fromDir: URL, name: String,
        toFD: Int32, toDir: URL, fm: FileManager
    ) -> Bool {
        if renameat(fromFD, name, toFD, name) == 0 {
            return true
        }
        // Only fall back to FileManager copy+remove on cross-volume EXDEV moves.
        guard errno == EXDEV else { return false }
        return (try? fm.moveItem(
            at: fromDir.appendingPathComponent(name),
            to: toDir.appendingPathComponent(name)
        )) != nil
    }

    private static func isRegularNonSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
    }

    private static func isSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    private static func mergeDirectoryNonDestructively(from src: URL, into dst: URL, fm: FileManager) -> Int {
        var moved = 0
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let entries = try? fm.contentsOfDirectory(at: src, includingPropertiesForKeys: nil) else { return 0 }
        for entry in entries {
            var st = stat()
            guard lstat(entry.path, &st) == 0 else { continue }
            let kind = st.st_mode & S_IFMT
            let target = dst.appendingPathComponent(entry.lastPathComponent)
            if kind == S_IFDIR {
                if !fm.fileExists(atPath: target.path) {
                    if (try? fm.moveItem(at: entry, to: target)) != nil { moved += 1 }
                } else if isRealDirectory(target.path) {
                    moved += mergeDirectoryNonDestructively(from: entry, into: target, fm: fm)
                    if (try? fm.contentsOfDirectory(atPath: entry.path).isEmpty) == true {
                        try? fm.removeItem(at: entry)
                    }
                }
            } else if kind == S_IFREG {
                if !fm.fileExists(atPath: target.path) {
                    if (try? fm.moveItem(at: entry, to: target)) != nil { moved += 1 }
                }
            }
        }
        return moved
    }

    private static func isEmptyDirectoryTree(_ url: URL, fm: FileManager) -> Bool {
        guard isRealDirectory(url.path),
              let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return false }
        for entry in entries {
            if isRealDirectory(entry.path) {
                if !isEmptyDirectoryTree(entry, fm: fm) { return false }
            } else {
                return false
            }
        }
        return true
    }
}
