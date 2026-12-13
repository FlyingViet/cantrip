import Foundation

/// Where Cantrip keeps its own state: `~/.cache/Cantrip`.
///
/// Built from the home folder on each use, so a process started with CFFIXED_USER_HOME
/// (the standalone test suites) gets its own. Inside `swift test` / Xcode's `xctest` runner,
/// redirects to a per-process scratch root automatically so XCTests can never mutate the live
/// user's RunJournals, transcripts, suggestions, or mascots.
enum CantripPaths {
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
        let root = parent
            .appendingPathComponent("cantrip-xctest-home-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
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

    static var cache: URL {
        let base = xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent(".cache/Cantrip", isDirectory: true)
    }

    /// `relativePath` inside the cache folder, such as "runs" or "notifications/state.json".
    static func cache(_ relativePath: String, isDirectory: Bool = false) -> URL {
        cache.appendingPathComponent(relativePath, isDirectory: isDirectory)
    }

    /// `~/Library/Application Support/Cantrip` (isolated under `xctest`).
    static var appSupport: URL {
        let base = xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appendingPathComponent("Library/Application Support/Cantrip", isDirectory: true)
    }

    /// `relativePath` inside `~/Library/Application Support/Cantrip` (isolated under `xctest`).
    static func appSupport(_ relativePath: String, isDirectory: Bool = false) -> URL {
        appSupport.appendingPathComponent(relativePath, isDirectory: isDirectory)
    }

    /// Primary embedded SQLite WAL + FTS5 state database (`~/.cache/Cantrip/state.sqlite`).
    static var stateDatabase: URL {
        cache("state.sqlite")
    }

    /// Content-addressed disk store for large payloads/artifacts (> 64 KB) referenced from SQLite.
    static var blobsDirectory: URL {
        cache("blobs", isDirectory: true)
    }
}
