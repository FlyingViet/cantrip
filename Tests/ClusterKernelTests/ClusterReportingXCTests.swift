@testable import CantripCluster
import Foundation
import XCTest

/// The macOS half of cluster-reporting.test.ts: which devices report, and whom the owner is told about, from one fixture.
final class ClusterReportingXCTests: XCTestCase {
    struct Device: Decodable { var id, name, state: String; var lastSeen: Int64 }
    struct Status: Decodable { var device: Device; var coordinator: String; var now: Int64; var state: String; var reporting: Bool; var lastReportAt: Int64; var lastReport: String }
    struct Step: Decodable {
        var at: Double
        var tell: [String]
        var silent, back, gap: [String]?
        var away: [String: ClusterOutages.Away]?
        var upgrading: String?
        var restarted: Bool?
    }
    struct Outage: Decodable { var name: String; var steps: [Step]; var states: [String: String]? }
    struct Text: Decodable { var devices: [Device]; var now: Int64; var title, body: String }
    struct Fixture: Decodable { var t0: Int64; var status: [Status]; var outages: [Outage]; var text: [Text] }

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

    /// Plays one story: every device reports until it is silent, and the coordinator looks every 30 seconds.
    func play(_ s: Outage, t0: Int64, keepsWhatItTold: Bool = true) -> [String] {
        let ms = { (m: Double) in t0 + Int64(m * 60_000) }
        var saved = ClusterOutages(), listening = ClusterListening(now: t0), silent: Set<String> = [], wrong: [String] = []
        var seen = ["desk-a": t0, "desk-b": t0, "nas": t0], now = t0 - ClusterListening.everyMs, upgrading: String?
        for step in s.steps {
            if step.restarted == true { // Nobody looked while it was off.
                now = ms(step.at)
                for id in seen.keys where !silent.contains(id) && step.gap?.contains(id) != true { seen[id] = now }
                silent.formUnion(step.gap ?? [])
                listening = ClusterListening(now: now)
                if !keepsWhatItTold { saved = ClusterOutages() }
            }
            var told: [String] = []
            while now < ms(step.at) || step.restarted == true && now == ms(step.at) {
                if step.restarted != true || now != ms(step.at) { now += ClusterListening.everyMs }
                if now == ms(step.at) {
                    silent.subtract(step.back ?? [])
                    upgrading = step.upgrading
                    for (id, kind) in step.away ?? [:] { saved.away[id] = .init(kind: kind, at: now) }
                }
                for id in seen.keys where !silent.contains(id) { seen[id] = now }
                if now == ms(step.at) { silent.formUnion(step.silent ?? []) }
                let devices = ["desk-a", "desk-b", "nas"].map { record(Device(id: $0, name: $0, state: s.states?[$0] ?? "ready", lastSeen: seen[$0]!)) }
                listening.tick(now: now)
                told += saved.check(devices, coordinator: "desk-a", upgrading: upgrading, since: listening.since, now: now).map(\.id)
                if now == ms(step.at), step.restarted == true { break }
            }
            if told != step.tell { wrong.append("\(s.name), minute \(step.at): told \(told), not \(step.tell)") }
        }
        return wrong
    }

    func testOneAlertPerOutageAndNoneForAPlannedRestart() throws {
        let f = try Self.fixture()
        XCTAssertEqual(f.outages.count, 11)
        for s in f.outages { XCTAssertEqual(play(s, t0: f.t0), []) }
        // Control: a coordinator that forgets what it told says it again after its own restart.
        let storm = try XCTUnwrap(f.outages.first { $0.name == "the coordinator's restart starts no storm" })
        XCTAssertFalse(play(storm, t0: f.t0, keepsWhatItTold: false).isEmpty)
    }

    func testTheAlertNamesTheDeviceAndItsLastReport() throws {
        for c in try Self.fixture().text {
            XCTAssertEqual(ClusterOutages.title(c.devices.map(record)), c.title)
            XCTAssertEqual(ClusterOutages.text(c.devices.map(record), now: c.now, zone: TimeZone(identifier: "UTC")!), c.body)
        }
    }

    /// A Mac that slept heard nobody, which says nothing about the others.
    func testACoordinatorThatSleptListensAgainFromThen() {
        var l = ClusterListening(now: 0)
        for at in stride(from: Int64(30_000), through: 300_000, by: 30_000) { l.tick(now: at) }
        XCTAssertEqual(l.since, 0)
        l.tick(now: 4_000_000)
        XCTAssertEqual(l.since, 4_000_000)
    }

    /// The other way round: what a member makes of a main device that doesn't answer.
    func testAMemberTellsOfAQuietMainDeviceOncePerOutage() {
        let minute: Int64 = 60_000
        var s = HeadOutage(), now: Int64 = 1_767_323_045_000, told = 0
        func pass(_ minutes: Int, answers: Bool, leaving: ClusterOutages.Away? = nil, since: Int64 = 0) {
            for _ in 0..<minutes * 2 {
                now += 30_000
                if answers { s.heard("desk-a", leaving: leaving, now: now) } else if s.missed(since: since, now: now) { told += 1 }
            }
        }
        pass(10, answers: false)
        XCTAssertEqual(told, 0, "one that never answered isn't an outage")
        pass(1, answers: true)
        pass(4, answers: false)
        XCTAssertEqual(told, 0)
        pass(200, answers: false)
        XCTAssertEqual(told, 1, "hours of silence are one alert")
        XCTAssertTrue(s.isOut)
        pass(10, answers: true)
        pass(6, answers: false)
        XCTAssertEqual(told, 2, "control: the next outage is told")
        for _ in 0..<4 { pass(2, answers: true); pass(6, answers: false) }
        XCTAssertEqual(told, 2, "coming and going within the hour is the same outage")
        pass(11, answers: true, leaving: .restart)
        pass(14, answers: false)
        XCTAssertEqual(told, 2, "a planned restart")
        pass(2, answers: false)
        XCTAssertEqual(told, 3, "control: one it doesn't come back from")
        pass(11, answers: true, leaving: .sleep)
        pass(600, answers: false)
        XCTAssertEqual(told, 3, "a Mac that said it sleeps")
        pass(11, answers: true)
        let woke = now + 100 * minute
        now = woke
        pass(4, answers: false, since: woke)
        XCTAssertEqual(told, 3, "this device slept, so the five minutes start again")
        pass(2, answers: false, since: woke)
        XCTAssertEqual(told, 4)
        XCTAssertEqual(HeadOutage.title("Desk A"), "Desk A stopped reporting")
    }
}
