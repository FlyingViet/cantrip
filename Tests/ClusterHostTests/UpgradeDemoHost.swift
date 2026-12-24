import XCTest
@testable import Cantrip

/// Three real devices with an upgrade that is open and every device under a hold, for the clients' UI tests and for
/// looking at: it writes {url, token} to the file `CANTRIP_UPGRADE_DEMO` names and serves until that file is gone.
///   CANTRIP_UPGRADE_DEMO=/tmp/upgrade.json swift test --filter UpgradeDemoHost
@MainActor
final class UpgradeDemoHost: XCTestCase {
    func testServe() async throws {
        guard let file = ProcessInfo.processInfo.environment["CANTRIP_UPGRADE_DEMO"] else { throw XCTSkip("Only for the clients' UI tests: set CANTRIP_UPGRADE_DEMO") }
        let cluster = ClusterUpgradeRolloutXCTests()
        addTeardownBlock { @MainActor in ClusterUpgradeRolloutXCTests.tearDown() }
        try await cluster.setUp()
        for d in ClusterUpgradeRolloutXCTests.devices { try cluster.hold(d, true) }
        try await cluster.begin(try cluster.stage())
        try await cluster.wait("every device to be held") { ClusterUpgradeRolloutXCTests.devices.allSatisfy { cluster.step($0)?.step == .held } }
        try JSONEncoder().encode(["url": "http://127.0.0.1:\(cluster.a.port)", "token": cluster.a.token]).write(to: URL(fileURLWithPath: file))
        chmod(file, 0o600)
        let end = Date().addingTimeInterval(540)
        while Date() < end, FileManager.default.fileExists(atPath: file) {
            try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: serves until the caller removes its file
        }
    }
}
