import EventKit
import Foundation

/// The Mac calendar's events for the days ahead, read-only, for Familiar's This week
/// (`GET /api/v1/home/calendar`). It never asks for Calendar access: without it the answer says so.
@MainActor
final class HomeCalendar {
    static let shared = HomeCalendar()

    enum Access: String, Sendable { case granted, notAsked, off }

    /// One event as the calendar has it, before anything is left out.
    struct Event: Equatable, Sendable {
        var id: String
        var title: String
        var start: Date
        var end: Date
        var isAllDay = false
        var location: String?
        var calendar = ""
        var isCanceled = false
        var isDeclined = false
    }

    struct Reading: Sendable {
        var access: Access
        var events: [Event] = []
    }

    /// Replaced in tests, which must not see a real calendar.
    var read: @Sendable (_ from: Date, _ to: Date) -> Reading = HomeCalendar.readEventKit
    private var latest: (reading: Reading, at: Date)?
    private var waiting: [(Reading) -> Void] = []
    /// Familiar asks every few seconds while it's open; the calendar is read once a minute at most.
    static let keptFor: TimeInterval = 60
    /// A day either side of the week, so a phone in another time zone still gets its whole week.
    static let daysBefore = 1, daysAfter = 9

    func forget() { latest = nil }

    /// Calls `use` on the main thread with a recent reading; EventKit itself is read off it.
    func prepared(now: Date = Date(), _ use: @escaping (Reading) -> Void) {
        if let latest, now.timeIntervalSince(latest.at) < Self.keptFor, now >= latest.at {
            use(latest.reading)
            return
        }
        waiting.append(use)
        guard waiting.count == 1 else { return }
        let read = read, window = Self.window(now: now)
        DispatchQueue.global(qos: .userInitiated).async {
            let reading = read(window.from, window.to)
            DispatchQueue.main.async {
                self.latest = (reading, now)
                let callers = self.waiting
                self.waiting = []
                callers.forEach { $0(reading) }
            }
        }
    }

    nonisolated static func window(now: Date, calendar: Calendar = .current) -> (from: Date, to: Date) {
        let today = calendar.startOfDay(for: now)
        return (calendar.date(byAdding: .day, value: -daysBefore, to: today) ?? today,
                calendar.date(byAdding: .day, value: daysAfter, to: today) ?? today)
    }

    /// What clients get, soonest first. Canceled and declined events are left out, and an event kept
    /// in two calendars (a holiday, say) is listed once. An all-day event has plain dates, so it stays
    /// on its day when the phone is in another time zone; a timed one has Unix seconds.
    nonisolated static func rows(_ events: [Event], calendar: Calendar = .current) -> [[String: Any]] {
        var seen = Set<String>()
        return events
            .filter { !$0.isCanceled && !$0.isDeclined }
            .sorted { ($0.start, $0.isAllDay ? 0 : 1, $0.title, $0.id) < ($1.start, $1.isAllDay ? 0 : 1, $1.title, $1.id) }
            .compactMap { event in
                let title = event.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !title.isEmpty else { return nil }
                var row: [String: Any] = ["title": title, "allDay": event.isAllDay, "calendar": event.calendar]
                let when: String
                if event.isAllDay {
                    let first = day(event.start, calendar), last = day(lastMoment(event), calendar)
                    row["startDay"] = first
                    row["endDay"] = max(first, last)
                    when = "\(first)/\(last)"
                } else {
                    row["startAt"] = event.start.timeIntervalSince1970
                    row["endAt"] = max(event.start, event.end).timeIntervalSince1970
                    when = "\(event.start.timeIntervalSince1970)/\(event.end.timeIntervalSince1970)"
                }
                let name = title.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                guard seen.insert("\(name)|\(when)").inserted else { return nil }
                // One series has one ID for all its days.
                row["id"] = "\(event.id)|\(when)"
                row["location"] = place(event.location)
                return row
            }
    }

    /// An all-day event ends at the last second of its last day, or at the midnight after it.
    nonisolated private static func lastMoment(_ event: Event) -> Date {
        max(event.start, event.end.addingTimeInterval(-1))
    }

    nonisolated private static func day(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// The place's own name: the first line of the location. A meeting link is no place.
    nonisolated private static func place(_ location: String?) -> String? {
        let line = location?.split(whereSeparator: \.isNewline).first?.trimmingCharacters(in: .whitespaces)
        guard let line, !line.isEmpty, !line.contains("://") else { return nil }
        return String(line.prefix(160))
    }

    nonisolated static func readEventKit(from: Date, to: Date) -> Reading {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: break
        case .notDetermined: return Reading(access: .notAsked)
        default: return Reading(access: .off)
        }
        let store = EKEventStore()
        let found = store.events(matching: store.predicateForEvents(withStart: from, end: to, calendars: nil))
        return Reading(access: .granted, events: found.compactMap { event in
            guard let start = event.startDate, let end = event.endDate else { return nil }
            return Event(id: event.calendarItemIdentifier, title: event.title ?? "", start: start, end: end,
                         isAllDay: event.isAllDay, location: event.location, calendar: event.calendar?.title ?? "",
                         isCanceled: event.status == .canceled,
                         isDeclined: event.attendees?.contains { $0.isCurrentUser && $0.participantStatus == .declined } ?? false)
        })
    }
}

extension RemoteControlServer {
    /// `GET /api/v1/home/calendar`: `{access, items, revision}`, or `{"unchanged": true}` for the
    /// current `?revision=`. `access` is `granted`, `notAsked` or `off`; without it there are no items.
    @MainActor
    func handleHomeCalendar(_ request: HTTPRequest, parts: [Substring], on connection: RemoteRequestConnection) {
        guard parts.count == 4 else {
            sendError(404, "not found", on: connection)
            return
        }
        guard request.method == "GET" else {
            sendError(405, "The calendar is read-only.", on: connection)
            return
        }
        HomeCalendar.shared.prepared { [self] reading in
            var body: [String: Any] = ["access": reading.access.rawValue, "items": HomeCalendar.rows(reading.events)]
            let data = (try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])) ?? Data()
            let revision = String(format: "%08x", data.reduce(into: UInt32(2_166_136_261)) { $0 = ($0 ^ UInt32($1)) &* 16_777_619 })
            if request.query("revision") == revision {
                sendJSON(["unchanged": true, "revision": revision], on: connection)
                return
            }
            body["revision"] = revision
            sendJSON(body, on: connection)
        }
    }
}
