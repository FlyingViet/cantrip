import XCTest
@testable import Cantrip

/// The calendar events Familiar's This week gets from the Mac. Every event here is made up.
final class HomeCalendarXCTests: XCTestCase {
    private let pacific: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar
    }()

    private func at(_ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0) -> Date {
        pacific.date(from: DateComponents(year: 2030, month: 5, day: day, hour: hour, minute: minute, second: second))!
    }

    func testAllDayEventsKeepPlainDatesAndTimedOnesTheirTimes() throws {
        let rows = HomeCalendar.rows([
            .init(id: "b", title: "  Garden \n party ", start: at(7, 18), end: at(7, 21), location: "Rose Hall\n1 Example Street"),
            // EventKit ends an all-day event at 23:59:59; other sources end it at the next midnight.
            .init(id: "a", title: "Lantern Festival", start: at(6), end: at(7, 23, 59, 59), isAllDay: true),
            .init(id: "c", title: "Day off", start: at(8), end: at(9), isAllDay: true),
            .init(id: "d", title: "Standup", start: at(9, 9), end: at(9, 10), location: "https://meet.example.com/abc"),
        ], calendar: pacific)
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Lantern Festival", "Garden party", "Day off", "Standup"])
        XCTAssertEqual(rows[0]["startDay"] as? String, "2030-05-06")
        XCTAssertEqual(rows[0]["endDay"] as? String, "2030-05-07")
        XCTAssertNil(rows[0]["startAt"], "an all-day event sent as a moment moves a day in another time zone")
        XCTAssertEqual(rows[1]["startAt"] as? TimeInterval, at(7, 18).timeIntervalSince1970)
        XCTAssertEqual(rows[1]["endAt"] as? TimeInterval, at(7, 21).timeIntervalSince1970)
        XCTAssertEqual(rows[1]["location"] as? String, "Rose Hall")
        XCTAssertEqual(rows[2]["endDay"] as? String, "2030-05-08")
        XCTAssertNil(rows[3]["location"], "a meeting link is no place")
    }

    func testCanceledDeclinedAndRepeatedEventsAreLeftOut() {
        let rows = HomeCalendar.rows([
            .init(id: "1", title: "Spring Day", start: at(6), end: at(6, 23, 59, 59), isAllDay: true, calendar: "Holidays"),
            .init(id: "2", title: "spring day", start: at(6), end: at(7), isAllDay: true, calendar: "National holidays"),
            .init(id: "3", title: "Called off", start: at(6, 9), end: at(6, 10), isCanceled: true),
            .init(id: "4", title: "Said no", start: at(6, 9), end: at(6, 10), isDeclined: true),
            .init(id: "5", title: "Yoga", start: at(6, 9), end: at(6, 10)),
            .init(id: "5", title: "Yoga", start: at(7, 9), end: at(7, 10)),
            .init(id: "6", title: " ", start: at(6, 9), end: at(6, 10)),
        ], calendar: pacific)
        XCTAssertEqual(rows.map { $0["title"] as? String }, ["Spring Day", "Yoga", "Yoga"])
        XCTAssertEqual(Set(rows.compactMap { $0["id"] as? String }).count, 3, "two days of a series need their own IDs")
    }

    /// The real route: events, unchanged, no access, and read-only; EventKit's stand-in runs off the main thread.
    @MainActor
    func testRouteAnswersEventsUnchangedAndMissingAccess() async throws {
        let store = HomeCalendar.shared, enabled = AppSettings.shared.cantripHomeEnabled
        let start = Date().addingTimeInterval(3_600)
        let onMain = LockedFlag()
        AppSettings.shared.cantripHomeEnabled = true
        store.forget()
        store.read = { from, to in
            if Thread.isMainThread { onMain.set() }
            return .init(access: from < start && start < to ? .granted : .off,
                         events: [.init(id: "x", title: "Ferry ride", start: start, end: start.addingTimeInterval(600))])
        }
        defer {
            store.read = HomeCalendar.readEventKit
            store.forget()
            AppSettings.shared.cantripHomeEnabled = enabled
        }
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let token = UUID().uuidString, port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        // The server holds its manager weakly.
        defer { withExtendedLifetime(manager) { server.stop() } }
        let deadline = Date().addingTimeInterval(10)
        while !server.isHTTPListenerReady {
            guard Date() < deadline else { return XCTFail("the server didn't start") }
            try await Task.sleep(for: .milliseconds(20)) // check:allow-timer: waits for the listener
        }
        func call(_ path: String = "", method: String = "GET", key: String? = nil) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/home/calendar\(path)")!)
            request.httpMethod = method
            request.setValue("Bearer \(key ?? token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.data(for: request)
            let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            return ((response as? HTTPURLResponse)?.statusCode ?? 0, body ?? [:])
        }
        let first = try await call()
        XCTAssertEqual(first.0, 200)
        XCTAssertEqual(first.1["access"] as? String, "granted")
        XCTAssertEqual((first.1["items"] as? [[String: Any]])?.map { $0["title"] as? String }, ["Ferry ride"])
        XCTAssertFalse(onMain.isSet, "the calendar was read on the main thread")
        let revision = try XCTUnwrap(first.1["revision"] as? String)
        let again = try await call("?revision=\(revision)")
        XCTAssertEqual(again.1["unchanged"] as? Bool, true)
        XCTAssertNil(again.1["items"])
        let written = try await call(method: "POST")
        XCTAssertEqual(written.0, 405)
        let stranger = try await call(key: "wrong")
        XCTAssertEqual(stranger.0, 401)

        store.read = { _, _ in .init(access: .notAsked) }
        store.forget()
        let refused = try await call("?revision=\(revision)")
        XCTAssertEqual(refused.1["access"] as? String, "notAsked", "no access must not look like an empty week")
        XCTAssertEqual((refused.1["items"] as? [Any])?.count, 0)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
