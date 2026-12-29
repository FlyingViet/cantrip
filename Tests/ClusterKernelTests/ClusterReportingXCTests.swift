@testable import CantripCluster
import Foundation
import XCTest

/// The macOS half of cluster-reporting.test.ts: which devices report, from one fixture.
final class ClusterReportingXCTests: XCTestCase {
    struct Device: Decodable { var id, name, state: String; var lastSeen: Int64 }
    struct Status: Decodable { var device: Device; var coordinator: String; var now: Int64; var state: String; var reporting: Bool; var lastReportAt: Int64; var lastReport: String }
    struct Fixture: Decodable { var t0: Int64; var status: [Status] }

    static func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("Fixtures/cluster/reporting.json")))
    }

    func record(_ d: Device) -> DeviceRecord {
        DeviceRecord(id: d.id, name: d.name, publicKey: d.id, tier: .member, roles: [], state: DeviceState(rawValue: d.state)!, owner: false, capabilities: [], probeJSON: "{}",
                     signins: [:], proto: 1, joinedAt: 0, lastSeen: d.lastSeen)
    }

    func testStatusSaysWhoReportsLikeTheWindowsHost() throws {
        for c in try Self.fixture().status {
            let got = ClusterReporting.fields(record(c.device), coordinator: c.coordinator, now: c.now)
            XCTAssertEqual(got as NSDictionary, ["state": c.state, "reporting": c.reporting, "lastReportAt": c.lastReportAt, "lastReport": c.lastReport] as NSDictionary, "\(c)")
        }
    }
}
