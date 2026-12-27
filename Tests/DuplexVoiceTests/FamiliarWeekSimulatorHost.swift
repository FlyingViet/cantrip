import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Opt-in loopback companion to FamiliarWeekUITests, started by `Scripts/cantrip-verify`: the real server
/// and Home store with a made-up calendar and bill. It never reads a real calendar.
@MainActor
final class FamiliarWeekSimulatorHost: XCTestCase {
    func testPairedSimulator() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let port = env["CANTRIP_FIXTURE_PORT"].flatMap(Int.init),
              let key = env["CANTRIP_FIXTURE_TOKEN"], UUID(uuidString: key) != nil,
              let home = env["CFFIXED_USER_HOME"], env["HOME"] == home, !home.isEmpty,
              CantripPaths.xctestHomeDirectory != nil else {
            throw XCTSkip("Run it through Scripts/cantrip-verify: it needs a scratch HOME, a port and a random key.")
        }
        // Before the store's first use, which reads this file. Familiar finds its Bills tracker by this ID.
        try FileManager.default.createDirectory(at: CantripHomeStore.tasksFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode([try Self.bills()]).write(to: CantripHomeStore.tasksFile)
        AppSettings.shared.cantripHomeEnabled = true
        XCTAssertEqual(CantripHomeStore.shared.tasks.count, 1)
        HomeCalendar.shared.read = { _, _ in .init(access: .granted, events: FamiliarWeekSimulatorHost.events()) }
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        server.start(port: port, token: key, servesLAN: false)
        // The server holds its manager weakly.
        defer { withExtendedLifetime(manager) { server.stop() } }
        let deadline = Date().addingTimeInterval(1_500)
        let stop = URL(fileURLWithPath: home).appendingPathComponent("finish")
        while !FileManager.default.fileExists(atPath: stop.path), Date() < deadline {
            try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: waits for the driver's stop file
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: stop.path), "Fixture lifetime expired.")
    }

    nonisolated private static func at(_ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        let calendar = Calendar.current, today = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: DateComponents(day: day, hour: hour, minute: minute), to: today)!
    }

    nonisolated static func events() -> [HomeCalendar.Event] {
        [
            .init(id: "1", title: "Lantern Festival", start: at(0), end: at(2), isAllDay: true, location: "Harbor Gardens\n1 Example Street"),
            .init(id: "2", title: "Dinner with the climbing group", start: at(1, 19), end: at(1, 21, 30), location: "The Copper Table"),
            .init(id: "3", title: "Flight to Oslo", start: at(2, 15, 30), end: at(2, 23), location: "Terminal 2"),
            .init(id: "4", title: "Midsummer Day", start: at(4), end: at(5), isAllDay: true, calendar: "Holidays"),
            .init(id: "5", title: "Midsummer Day", start: at(4), end: at(5), isAllDay: true, calendar: "National holidays"),
            .init(id: "6", title: "Called off", start: at(4, 9), end: at(4, 10), isCanceled: true),
        ]
    }

    private static func bills() throws -> CantripHomeTask {
        var workspace = try JSONDecoder().decode(CantripHomeTaskWorkspace.self, from: Data("""
            {"recordLabel":"Bill","recordLabelPlural":"Bills","icon":"creditcard",
             "fields":[{"key":"provider","label":"Provider","kind":"text","required":true,"options":null},
                       {"key":"amount","label":"Amount","kind":"text","required":false,"options":null},
                       {"key":"nextDueOn","label":"Next due","kind":"text","required":false,"options":null}],
             "list":{"titleField":"provider","subtitleFields":["amount"],"badgeField":null,"dateField":null},
             "detailSections":[{"title":null,"fields":["provider","amount","nextDueOn"]}],"records":[]}
            """.utf8))
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: at(1))
        let due = String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
        workspace.records = [.init(values: ["provider": "Example Energy", "amount": "42.00", "nextDueOn": due])]
        var task = CantripHomeTask(title: "Bills", prompt: "Track bills.", schedule: .init(
            kind: .weekdays, summary: "Daily at 8:00 AM", timeZone: "America/Los_Angeles", startAt: nil,
            weekdays: [1, 2, 3, 4, 5, 6, 7], times: [.init(hour: 8, minute: 0)]))
        task.id = UUID(uuidString: "0D8032A8-3829-41F8-A7A0-C1F23C410A75")!
        task.enabled = false
        task.state = .paused
        task.workspace = workspace
        return task
    }
}
