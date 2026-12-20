import XCTest
@testable import Hermes

/// Coming up keeps only one-off things set up for the person; the week ahead places them by day
/// with the "Now" line among today's items.
final class FamiliarWeekAheadTests: XCTestCase {
    private func task(_ id: String, kind: String) throws -> CantripHomeTask {
        try JSONDecoder().decode(CantripHomeTask.self, from: Data("""
        {"id":"\(id)","title":"t","prompt":"p",
        "schedule":{"kind":"\(kind)","summary":"s","timeZone":"America/Los_Angeles"},
        "enabled":true,"createdAt":0,"updatedAt":0,"nextRunAt":null,
        "lastRunAt":null,"state":"scheduled","activeRunID":null,"runs":[]}
        """.utf8))
    }

    private let onceID = "10000000-0000-0000-0000-000000000001"
    private let dailyID = "10000000-0000-0000-0000-000000000002"
    private let pausedOnceID = "10000000-0000-0000-0000-000000000003"

    func testComingUpKeepsOnlyOneOffHomeTasks() throws {
        let tasks = [try task(onceID, kind: "once"), try task(dailyID, kind: "weekdays"), try task(pausedOnceID, kind: "once")]
        let soon = Date().addingTimeInterval(3600 * 30)
        let upcoming = [
            CantripHomeUpcomingItem(id: "task:\(onceID)", kind: "task", title: "Cancel the renters policy", nextRunAt: soon,
                                    schedule: "Thu at 10:00 AM", owner: "Cantrip Home", cancelLabel: "Pause"),
            CantripHomeUpcomingItem(id: "task:\(dailyID)", kind: "task", title: "Daily tracker", nextRunAt: soon,
                                    schedule: "Every day", owner: "Cantrip Home", cancelLabel: "Pause"),
            CantripHomeUpcomingItem(id: "task:\(pausedOnceID)", kind: "task", title: "Paused one-off", schedule: "Once",
                                    owner: "Cantrip Home", state: "paused", canResume: true),
            CantripHomeUpcomingItem(id: "mac:job", kind: "macJob", title: "Nightly cleanup", nextRunAt: soon,
                                    schedule: "Daily at 2:00 AM", owner: "This Mac"),
            CantripHomeUpcomingItem(id: "step:1", kind: "step", title: "Check the build", nextRunAt: soon,
                                    schedule: "Once", owner: "Cantrip tab", cancelLabel: "Cancel"),
            CantripHomeUpcomingItem(id: "reminder:1", kind: "reminder", title: "Update the CLIs", nextRunAt: soon,
                                    schedule: "Every 6 hours", owner: "Cantrip"),
        ]
        let kept = FamiliarStore.comingUp(upcoming: upcoming, tasks: tasks)
        XCTAssertEqual(kept.map(\.id), ["task:\(onceID)"])
        // Without the task list it can't tell one-off from repeating, so it shows nothing.
        XCTAssertTrue(FamiliarStore.comingUp(upcoming: upcoming, tasks: nil).isEmpty)
        XCTAssertTrue(FamiliarStore.comingUp(upcoming: nil, tasks: tasks).isEmpty)
    }

    func testWeekPlacesRemindersByDayWithNowLine() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 13, minute: 30))!
        func at(_ day: Int, _ hour: Int) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))! }
        let reminders = [
            CantripHomeUpcomingItem(id: "task:a", kind: "task", title: "Morning call", nextRunAt: at(20, 9), schedule: "Once", owner: "Home"),
            CantripHomeUpcomingItem(id: "task:b", kind: "task", title: "Evening call", nextRunAt: at(20, 18), schedule: "Once", owner: "Home"),
            CantripHomeUpcomingItem(id: "task:c", kind: "task", title: "Thursday call", nextRunAt: at(24, 10), schedule: "Once", owner: "Home"),
            CantripHomeUpcomingItem(id: "task:d", kind: "task", title: "Too far", nextRunAt: at(29, 10), schedule: "Once", owner: "Home"),
        ]
        let items = FamiliarWeekItem.build([], reminders: reminders, now: now, calendar: calendar)
        XCTAssertEqual(items.map(\.label), ["Morning call", "Evening call", "Thursday call"])
        XCTAssertTrue(items.allSatisfy { $0.kind == nil && $0.symbol == "bell" })

        let days = FamiliarWeekAhead.days(items, now: now, calendar: calendar)
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days[0].items.map(\.label), ["Morning call", "Evening call"])
        XCTAssertEqual(days[4].items.map(\.label), ["Thursday call"])
        XCTAssertEqual(days.reduce(0) { $0 + $1.items.count }, 3)
        // "Now" goes after the 9 AM item and before the 6 PM one.
        XCTAssertEqual(FamiliarWeekAhead.nowIndex(days[0].items, now: now), 1)
    }
}
