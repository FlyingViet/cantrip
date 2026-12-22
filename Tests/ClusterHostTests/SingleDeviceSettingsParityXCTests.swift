import CantripCluster
import XCTest
@testable import Cantrip

/// Gate `single-device-settings-parity` (design section 19.7) on the macOS host. The fixture was
/// recorded by v1.1.39, the release before the Devices page, on a fresh install and on a sanitized copy of
/// today's configuration, and is only re-recorded from a release (docs/cluster.md).
final class SingleDeviceSettingsParityXCTests: XCTestCase {
    struct Fixture { var views: [String: [String]] }

    static let fixtureURL = SettingsSnapshot.configURL.deletingLastPathComponent().appendingPathComponent("single-device-settings.json")

    func fixture() throws -> Fixture { Fixture(views: try JSONDecoder().decode([String: [String]].self, from: Data(contentsOf: Self.fixtureURL))) }

    /// The gate: the first line that differs, or nil.
    static func difference(_ now: [String], _ before: [String]) -> String? {
        for i in 0..<max(now.count, before.count) {
            let a = i < now.count ? now[i] : "(nothing)", b = i < before.count ? before[i] : "(nothing)"
            if a != b { return "now “\(a)”, before “\(b)”" }
        }
        return nil
    }

    @MainActor
    func testOneDeviceIsExactlyTheReleaseBefore() throws {
        let before = try fixture(), now = try SettingsSnapshot.capture()
        XCTAssertEqual(Set(now.keys), Set(before.views.keys))
        for (view, lines) in before.views.sorted(by: { $0.key < $1.key }) {
            XCTAssertGreaterThan(lines.count, view == "onboarding" ? 3 : 50, view)
            XCTAssertNil(Self.difference(now[view] ?? [], lines), view)
        }
        XCTAssertNil(ClusterSettings.stamp(), "the revision hash gets nothing new")
        XCTAssertNil(ClusterSettings.configRefusal(["allowActions", "backend"]), "`cantrip config` works as before")
    }

    /// The comparison doesn't depend on what the Mac running it has installed: CI has no Antigravity.
    @MainActor
    func testComparisonBringsItsOwnTools() throws {
        let stub = CantripPaths.xctestHomeDirectory!.appendingPathComponent("parity-tools/agy").path
        try SettingsSnapshot.with(upgraded: false) { _ in XCTAssertEqual(AntigravityBackend.resolveExecutable(), stub) }
        XCTAssertNotEqual(AntigravityBackend.resolveExecutable(), stub, "only during the comparison")
    }

    /// No cluster file, no pending manual step, and the saved files stay as they were.
    @MainActor
    func testUpgradeTouchesNothing() throws {
        try SettingsSnapshot.with(upgraded: true) { s in
            let home = CantripPaths.xctestHomeDirectory!
            let files = [".cache/Cantrip/fleet/workers.json", ".config/cantrip/mcp.json"].map { home.appendingPathComponent($0) }
            let before = try files.map { try Data(contentsOf: $0) }
            ClusterSettings.settle(s)
            _ = SettingsManifest.manifest(s, local: true)
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, before)
            XCTAssertFalse(ClusterHost.shared.hasCluster)
            XCTAssertFalse(FileManager.default.fileExists(atPath: ClusterHost.shared.folder.path))
        }
    }

    /// Negative controls: the gate must fail for each of these.
    @MainActor
    func testGateCatchesAnAddedClusterName() throws {
        let before = try fixture().views
        try SettingsSnapshot.with(upgraded: false) { s in
            for (view, local) in [("fresh-local", true), ("fresh-remote", false)] {
                var manifest = SettingsManifest.manifest(s, local: local)
                func changed(_ edit: (inout [[String: Any]]) -> Void) -> String? {
                    var copy = manifest
                    var pages = copy["pages"] as! [[String: Any]]
                    var sections = pages[0]["sections"] as! [[String: Any]]
                    var fields = sections[0]["fields"] as! [[String: Any]]
                    edit(&fields)
                    sections[0]["fields"] = fields
                    pages[0]["sections"] = sections
                    copy["pages"] = pages
                    return Self.difference(SettingsSnapshot.lines(copy), before[view]!)
                }
                XCTAssertNil(changed { _ in }, "the control starts from a passing manifest")
                let caught = try XCTUnwrap(changed { $0.append(["key": "clusterName", "type": "text", "label": "Cluster name", "value": "", "help": "Optional"]) })
                XCTAssertTrue(caught.contains("Cluster name"), caught)
                XCTAssertNotNil(changed { $0[0]["scope"] = "device" }, "a scope label")
                XCTAssertNotNil(changed { $0[0]["requires"] = "cluster" }, "a new requirement")
                XCTAssertNotNil(changed { $0.swapAt(0, 1) }, "another order")
                manifest["cluster"] = ["name": "x"]
                XCTAssertNotNil(Self.difference(SettingsSnapshot.lines(manifest), before[view]!), "a new top-level key")
            }
        }
        var wizard = before["onboarding"]!
        wizard.append("case 4: step4Cluster")
        XCTAssertNotNil(Self.difference(wizard, before["onboarding"]!))
    }

    /// The real clustered page fails the same gate, so the gate sees what the code would add.
    @MainActor
    func testGateCatchesTheRealDevicesPage() async throws {
        let cluster = try await TestCluster.make()
        defer { cluster.tearDown() }
        XCTAssertNotNil(Self.difference(SettingsSnapshot.lines(SettingsManifest.manifest(local: false)), try fixture().views["fresh-remote"]!))
        XCTAssertNotNil(ClusterSettings.stamp())
    }
}
