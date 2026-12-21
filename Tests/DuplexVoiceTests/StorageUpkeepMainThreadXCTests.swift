import XCTest
@testable import Cantrip

/// The host's 5-minute free-space check runs on the main thread and makes a storage-upkeep
/// configuration each time. Making one used to run `xcrun --find simctl` there and wait for it.
final class StorageUpkeepMainThreadXCTests: XCTestCase {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain: [Bool] = []
        private var answer = false
        var calls: [Bool] { lock.withLock { onMain } }
        func set(_ found: Bool) { lock.withLock { answer = found } }
        func ask() -> Bool { lock.withLock { onMain.append(Thread.isMainThread); return answer } }
    }

    private var original: (() -> Bool)!
    private let probe = Probe()

    override func setUp() {
        super.setUp()
        original = StorageUpkeep.findSimctl
        StorageUpkeep.findSimctl = { [probe] in probe.ask() }
    }

    override func tearDown() {
        StorageUpkeep.findSimctl = original
        super.tearDown()
    }

    /// What the timer calls. A low-space cleanup marked as just run keeps it from starting a real one.
    @MainActor
    func testTheFreeSpaceCheckDoesNotLookForSimctl() throws {
        let key = "storageLowDiskGuard"
        let savedGuard = UserDefaults.standard.data(forKey: key)
        let savedEnabled = AppSettings.shared.storageUpkeepEnabled
        defer {
            UserDefaults.standard.set(savedGuard, forKey: key)
            AppSettings.shared.storageUpkeepEnabled = savedEnabled
        }
        AppSettings.shared.storageUpkeepEnabled = true
        var justRan = StorageUpkeep.LowDiskGuard()
        justRan.lastRunAt = Date()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        UserDefaults.standard.set(try encoder.encode(justRan), forKey: key)

        let status = StorageUpkeepStatus.shared
        XCTAssertFalse(status.isRunning)
        let before = probe.calls.count  // the shared instance's own setup isn't what's measured
        status.checkFreeSpace()
        XCTAssertFalse(status.isRunning, "no cleanup was started")
        XCTAssertEqual(probe.calls.count - before, 0, "the check on the main thread ran no xcrun")
        XCTAssertFalse(probe.calls.contains(true), "and nothing before it did on the main thread")
    }

    /// Cleanups look each time, off the main thread, so Xcode's arrival and removal are noticed.
    func testEachCleanupLooksForSimctlAgain() throws {
        let configuration = StorageUpkeep.Configuration.standard()
        XCTAssertNotNil(configuration.simulators)
        XCTAssertEqual(probe.calls, [], "making a configuration runs no command")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("upkeep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Only the simulator step has anything to do: empty folders, and a simctl that knows no simulators.
        var scratch = StorageUpkeep.Configuration(
            sessionRoot: root.appendingPathComponent("sessions"),
            outputFolders: root.appendingPathComponent("folders.json"),
            repositoryParents: [], worktreeSearchRoots: [], agentRoots: [],
            stateDirectory: root, sessionRetention: 86_400)
        scratch.simulators = configuration.simulators
        scratch.hasSimulatorTools = configuration.hasSimulatorTools
        scratch.simulatorPool.store = SimulatorPool.Store(directory: root.appendingPathComponent("simulators"))
        scratch.simulatorPool.simctl = SimulatorPool.Simctl { _ in Data(#"{"devices":{},"devicetypes":[],"runtimes":[]}"#.utf8) }

        func cleanup() -> StorageUpkeep.Report? {
            var report: StorageUpkeep.Report?
            let done = expectation(description: "cleanup")
            DispatchQueue.global().async {
                report = StorageUpkeep.run(scratch, dryRun: true)
                done.fulfill()
            }
            wait(for: [done], timeout: 60)
            return report
        }
        XCTAssertNil(cleanup()?.simulators, "no Xcode: the simulator step is skipped")
        probe.set(true)
        XCTAssertNotNil(cleanup()?.simulators, "Xcode installed since: the next cleanup sweeps")
        probe.set(false)
        XCTAssertNil(cleanup()?.simulators, "Xcode removed since: skipped again")
        XCTAssertEqual(probe.calls, [false, false, false], "one look per cleanup, none on the main thread")
    }
}
