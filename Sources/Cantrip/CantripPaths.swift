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

    /// Isolated scratch home root for `xctest` processes without an explicit `CFFIXED_USER_HOME`.
    static let xctestHomeDirectory: URL? = {
        guard isXCTestHost, ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil else {
            return nil
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-xctest-home-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }()

    /// Isolated per-process UserDefaults suite under `xctest`; `UserDefaults.standard` everywhere else.
    static let defaults: UserDefaults = {
        if isXCTestHost, ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil {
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
}
