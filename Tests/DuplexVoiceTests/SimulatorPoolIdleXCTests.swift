import Foundation
import XCTest
@testable import Cantrip

private let duoUDID = "D0000000-0000-0000-0000-000000000272"

/// A booted simulator's own launchd names its UDID for as long as it is booted, so it must not count
/// as someone using the simulator; every other process that names it must.
final class SimulatorPoolIdleXCTests: XCTestCase {
    private static let data = "/Users/someone/Library/Developer/CoreSimulator/Devices/\(duoUDID)/data"
    private static let ownLaunchd = "launchd_sim \(data)/var/run/launchd_bootstrap.plist"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("simulator-pool-idle-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    /// `simctl` with one iPhone Duo; records every change.
    private final class FakeSimctl {
        var state = "Booted"
        var changes: [[String]] = []
        let lastUsed: Date
        init(lastUsed: Date) { self.lastUsed = lastUsed }

        func run(_ arguments: [String]) throws -> Data {
            let type = "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo"
            let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-2"
            guard arguments.first == "list" else {
                changes.append(arguments)
                if arguments == ["shutdown", duoUDID] { state = "Shutdown" }
                return Data((arguments.first == "create" ? "C0000000-0000-0000-0000-000000000001" : "").utf8)
            }
            let object: [String: Any]
            switch arguments[1] {
            case "devices":
                let device: [String: Any] = ["udid": duoUDID, "name": "iPhone Duo", "state": state,
                                             "deviceTypeIdentifier": type, "isAvailable": true, "dataPathSize": 0,
                                             "lastUsedAt": ISO8601DateFormatter().string(from: lastUsed)]
                object = ["devices": [runtime: [device]]]
            case "devicetypes":
                object = ["devicetypes": [["identifier": type, "name": "iPhone Duo"]]]
            default:
                let entry: [String: Any] = ["identifier": runtime, "version": "27.2", "name": "iOS 27.2",
                                            "isAvailable": true, "supportedDeviceTypes": [["identifier": type]]]
                object = ["runtimes": [entry]]
            }
            return try JSONSerialization.data(withJSONObject: object)
        }
    }

    /// The pool holding that Duo, booted `minutes` ago, with these processes running.
    private func pool(bootedMinutesAgo minutes: Double, processes: [String],
                      lease: SimulatorPool.Lease? = nil) throws -> (SimulatorPool.Context, FakeSimctl) {
        let fake = FakeSimctl(lastUsed: now.addingTimeInterval(-minutes * 60))
        var context = SimulatorPool.Context()
        context.store = SimulatorPool.Store(directory: folder.appendingPathComponent(UUID().uuidString))
        context.simctl = SimulatorPool.Simctl { try fake.run($0) }
        context.commandLines = { processes }
        context.now = { [now] in now }
        context.policy = SimulatorPool.Policy()
        context.memory = { SimulatorPool.Memory(pressureLevel: 1, availableBytes: 16_000_000_000) }
        try context.store.locked { state in
            state.pool = [.init(key: "iPhone Duo|27.2", udid: duoUDID)]
            state.leases = [lease].compactMap { $0 }
        }
        return (context, fake)
    }

    private func lease(endsIn seconds: TimeInterval) -> SimulatorPool.Lease {
        .init(id: "lease-1", udid: duoUDID, key: "iPhone Duo|27.2", temporary: false, tab: "tab-a",
              acquiredAt: now.addingTimeInterval(-3_600), expiresAt: now.addingTimeInterval(seconds))
    }

    func testTidyShutsDownABootedUnleasedSimulatorWhoseOnlyProcessIsItsOwnLaunchd() throws {
        let (context, fake) = try pool(bootedMinutesAgo: 20, processes: [Self.ownLaunchd])
        let planned = try XCTUnwrap(SimulatorPool.tidy(dryRun: true, context: context))
        XCTAssertEqual(planned.actions.map(\.kind), [.shutDown], "the dry run lists it")
        XCTAssertEqual(fake.changes, [], "a dry run changes nothing")
        let report = try XCTUnwrap(SimulatorPool.tidy(context: context))
        XCTAssertEqual(report.actions.map(\.udid), [duoUDID])
        XCTAssertEqual(fake.changes, [["shutdown", duoUDID]], "shut down, never erased or deleted")
    }

    func testTidyWaitsForTheIdleTime() throws {
        let (context, fake) = try pool(bootedMinutesAgo: 5, processes: [Self.ownLaunchd])
        XCTAssertEqual(try XCTUnwrap(SimulatorPool.tidy(context: context)).actions.count, 0)
        XCTAssertEqual(fake.changes, [])
    }

    func testAcquireHandsOutABootedSimulatorWhoseOnlyProcessIsItsOwnLaunchd() throws {
        let (context, fake) = try pool(bootedMinutesAgo: 20, processes: [Self.ownLaunchd])
        let acquired = try SimulatorPool.acquire(device: "iPhone Duo", os: "27.2", tab: "tab-b", wait: 0, context: context)
        XCTAssertEqual(acquired.lease.udid, duoUDID, "the pool's own, not a copy")
        XCTAssertFalse(acquired.lease.temporary)
        XCTAssertEqual(fake.changes, [])
    }

    func testAnExpiredLeaseOnABootedSimulatorIsCleanedUp() throws {
        let (context, fake) = try pool(bootedMinutesAgo: 60, processes: [Self.ownLaunchd], lease: lease(endsIn: -60))
        _ = SimulatorPool.tidy(context: context)
        XCTAssertEqual(context.store.read().leases, [])
        XCTAssertEqual(fake.state, "Shutdown")
    }

    func testARealProcessStillProtectsIt() throws {
        let data = Self.data
        for user in ["/usr/bin/xcodebuild test -scheme App -destination id=\(duoUDID)",
                     "java -jar maestro.jar --device \(duoUDID) test flow.yaml",
                     "xcrun simctl io \(duoUDID) recordVideo out.mov",
                     "\(data)/Containers/Bundle/Application/A1/App.app/App",
                     // Near misses of the simulator's own launchd.
                     "tail -f \(data)/var/run/launchd_bootstrap.plist",
                     "launchd_sim_watch \(data)/var/run/launchd_bootstrap.plist",
                     "launchd_sim \(data)/var/run/other.plist",
                     "launchd_sim /tmp/\(duoUDID) \(data)/var/run/launchd_bootstrap.plist"] {
            let (context, fake) = try pool(bootedMinutesAgo: 600, processes: [Self.ownLaunchd, user])
            XCTAssertEqual(try XCTUnwrap(SimulatorPool.tidy(context: context)).actions.count, 0, user)
            XCTAssertEqual(fake.changes, [], user)
            let acquired = try SimulatorPool.acquire(device: "iPhone Duo", os: "27.2", tab: "tab-b", wait: 0, context: context)
            XCTAssertTrue(acquired.lease.temporary, "busy, so a copy: \(user)")
            XCTAssertEqual(fake.state, "Booted", user)
        }
    }

    func testALiveLeaseStillProtectsIt() throws {
        let (context, fake) = try pool(bootedMinutesAgo: 600, processes: [Self.ownLaunchd], lease: lease(endsIn: 3_600))
        XCTAssertEqual(try XCTUnwrap(SimulatorPool.tidy(context: context)).actions.count, 0)
        XCTAssertEqual(context.store.read().leases.count, 1)
        let other = try SimulatorPool.acquire(device: "iPhone Duo", os: "27.2", tab: "tab-b", wait: 0, context: context)
        XCTAssertTrue(other.lease.temporary, "another tab gets a copy")
        XCTAssertEqual(fake.state, "Booted")
    }
}
