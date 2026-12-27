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

    // MARK: Calendar events

    private func calendar(_ zone: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone)!
        return calendar
    }

    private func at(_ calendar: Calendar, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2030, month: 5, day: day, hour: hour, minute: minute))!
    }

    private func allDay(_ title: String, _ first: String, _ last: String) -> FamiliarCalendarEvent {
        .init(id: title, title: title, allDay: true, startDay: first, endDay: last)
    }

    private func timed(_ title: String, _ start: Date, _ end: Date, at place: String? = nil) -> FamiliarCalendarEvent {
        .init(id: title, title: title, allDay: false, startAt: start.timeIntervalSince1970, endAt: end.timeIntervalSince1970, location: place)
    }

    /// Events show on every day they cover, in the phone's own time zone, beside the reminders.
    func testWeekShowsCalendarEventsOnEachDayTheyCover() throws {
        for zone in ["America/Los_Angeles", "America/Toronto", "Asia/Tokyo"] {
            let calendar = calendar(zone)
            let now = at(calendar, 6, 13, 30)
            let events = [
                allDay("Lantern Festival", "2030-05-05", "2030-05-07"),
                allDay("Last week", "2030-05-01", "2030-05-05"),
                timed("Garden party", at(calendar, 6, 18), at(calendar, 6, 21), at: "Rose Hall"),
                timed("Gallery visit", at(calendar, 6, 13), at(calendar, 6, 15)),
                timed("Late show", at(calendar, 8, 21), at(calendar, 9, 1)),
                timed("Flight to Oslo", at(calendar, 9, 23), at(calendar, 10, 8)),
            ]
            let reminder = CantripHomeUpcomingItem(id: "task:a", kind: "task", title: "Water the ferns", nextRunAt: at(calendar, 7, 9),
                                                   schedule: "Once", owner: "Home")
            let items = FamiliarWeekItem.build([], reminders: [reminder], events: events, now: now, calendar: calendar)
            let days = FamiliarWeekAhead.days(items, now: now, calendar: calendar)
            XCTAssertEqual(days.map { $0.items.map(\.label) }, [
                ["Lantern Festival", "Gallery visit", "Garden party"], ["Lantern Festival", "Water the ferns"],
                ["Late show"], ["Flight to Oslo"], ["Flight to Oslo"], [], [],
            ], zone)
            func text(_ day: Int, _ index: Int) -> String {
                guard days[day].items.indices.contains(index) else { return "nothing" }
                return days[day].items[index].timeText(on: days[day].day, now: now, calendar: calendar)
                    .replacingOccurrences(of: "\u{202F}", with: " ")
            }
            XCTAssertEqual([text(0, 0), text(1, 0)], ["Day 2 of 3", "Day 3 of 3"], zone)
            XCTAssertEqual([text(0, 1), text(0, 2)], ["Until 3:00 PM", "6:00 PM"], zone)
            XCTAssertEqual([text(3, 0), text(4, 0)], ["11:00 PM", "Until 8:00 AM"], zone)
            // What is on now sits above the line, tonight's below it.
            XCTAssertEqual(FamiliarWeekAhead.nowIndex(days[0].items, now: now), 2)
            XCTAssertEqual(days[0].items.last?.place, "Rose Hall")
            XCTAssertEqual(days[0].items.map(\.symbol), ["calendar", "calendar", "calendar"])
            XCTAssertEqual(days[3].items.last?.symbol, "airplane")
        }
    }

    /// After midnight a show that's still on is today's too; once over, it stays on its evening.
    func testLateNightEventBelongsToItsEveningOnceOver() {
        let calendar = calendar("America/Los_Angeles")
        let event = timed("Late show", at(calendar, 5, 21), at(calendar, 6, 1))
        func today(_ hour: Int, _ minute: Int) -> [String] {
            let now = at(calendar, 6, hour, minute)
            let items = FamiliarWeekItem.build([], events: [event], now: now, calendar: calendar)
            return FamiliarWeekAhead.days(items, now: now, calendar: calendar)[0].items.map(\.label)
        }
        XCTAssertEqual(today(0, 30), ["Late show"])
        XCTAssertEqual(today(9, 0), [])
    }

    /// The flight and interview your trackers already list aren't repeated from the calendar.
    func testEventATrackerAlreadyListsShowsOnce() throws {
        let calendar = calendar("America/Los_Angeles")
        let now = at(calendar, 6, 8), stamp = ISO8601DateFormatter()
        func tile(_ kind: FamiliarDashboardTile.Kind, _ values: [String: String]) -> FamiliarDashboardTile {
            FamiliarDashboardTile(kind: kind, taskID: UUID(), title: "t", symbol: "circle", headline: "1", tone: .calm,
                                  availability: .ready,
                                  records: [CantripHomeTaskRecord(id: UUID(), values: values, createdAt: now, updatedAt: now)])
        }
        let tiles = [tile(.trips, ["route": "SFO to OSL", "flightNumber": "XX 12", "departureAt": stamp.string(from: at(calendar, 7, 15))]),
                     tile(.interviews, ["company": "Fernworks", "nextInterviewAt": stamp.string(from: at(calendar, 8, 10))])]
        let items = FamiliarWeekItem.build(tiles, events: [
            timed("Flight to Oslo", at(calendar, 7, 15, 5), at(calendar, 8, 2)),
            timed("Fernworks onsite", at(calendar, 8, 10), at(calendar, 8, 12)),
            timed("Flight to Bergen", at(calendar, 9, 15), at(calendar, 9, 16)),
            timed("Lunch", at(calendar, 8, 10), at(calendar, 8, 11)),
        ], now: now, calendar: calendar)
        XCTAssertEqual(items.map(\.label), ["SFO to OSL", "Interview · Fernworks", "Lunch", "Flight to Bergen"])
    }

    /// The Mac's answer decodes, and a Mac that can't read its calendar says so rather than showing a free week.
    func testCalendarAnswerDecodesAndSaysWhenItCannotRead() throws {
        func answer(_ json: String) throws -> FamiliarCalendarResponse {
            try JSONDecoder().decode(FamiliarCalendarResponse.self, from: Data(json.utf8))
        }
        let full = try answer("""
        {"access":"granted","revision":"1a","items":[
        {"id":"a","title":"Lantern Festival","allDay":true,"startDay":"2030-05-06","endDay":"2030-05-07","calendar":"Home"},
        {"id":"b","title":"Garden party","allDay":false,"startAt":1904320800,"endAt":1904331600.5,"location":"Rose Hall","calendar":"Home"}]}
        """)
        XCTAssertNil(full.note)
        XCTAssertEqual(full.items?.map(\.title), ["Lantern Festival", "Garden party"])
        XCTAssertNotNil(try answer(#"{"access":"notAsked","items":[],"revision":"2"}"#).note)
        XCTAssertNotNil(try answer(#"{"access":"off","items":[],"revision":"2"}"#).note)
        XCTAssertEqual(try answer(#"{"unchanged":true,"revision":"1a"}"#).unchanged, true)
    }
}
