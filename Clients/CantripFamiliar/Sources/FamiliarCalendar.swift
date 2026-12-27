import Foundation

/// One event from the Mac's calendar, as `GET /api/v1/home/calendar` sends it. An all-day event has
/// plain dates, placed on this phone's calendar whatever its time zone; a timed one has its moments.
struct FamiliarCalendarEvent: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var allDay: Bool
    var startDay: String?
    var endDay: String?
    var startAt: Double?
    var endAt: Double?
    var location: String?

    /// Its first moment and the one it ends before; nil when the Mac sent no usable date.
    func span(_ calendar: Calendar) -> (start: Date, end: Date)? {
        if allDay {
            guard let start = startDay.flatMap({ Self.day($0, calendar) }),
                  let last = Self.day(endDay ?? startDay ?? "", calendar),
                  let end = calendar.date(byAdding: .day, value: 1, to: max(start, last)) else { return nil }
            return (start, end)
        }
        guard let startAt else { return nil }
        return (Date(timeIntervalSince1970: startAt), Date(timeIntervalSince1970: max(startAt, endAt ?? startAt)))
    }

    private static func day(_ text: String, _ calendar: Calendar) -> Date? {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
            .map(calendar.startOfDay(for:))
    }

    var isFlight: Bool {
        title.localizedCaseInsensitiveContains("flight to ") || title.contains("✈")
            || title.lowercased().hasPrefix("flight ")
    }
}

/// The Mac's answer: its events, whether Cantrip may read them, or that nothing changed.
struct FamiliarCalendarResponse: Decodable {
    var access: String?
    var items: [FamiliarCalendarEvent]?
    var revision: String?
    var unchanged: Bool?

    /// What the week says when it can't list events; nil when it can.
    var note: String? {
        access == "granted" ? nil : "To see your events here, let Cantrip use Calendar on your Mac: System Settings, Privacy & Security, Calendars."
    }

    static let olderMacNote = "Your calendar events show here once Cantrip on your Mac is updated."
    static let unreadNote = "Couldn't read your Mac's calendar just now."
}

extension CantripRemoteModel {
    /// The Mac calendar's events for the days ahead, read-only.
    func familiarCalendar(ifChangedFrom revision: String?) async throws -> FamiliarCalendarResponse {
        let query = revision.map { "?revision=\($0)" } ?? ""
        return try await performHistoryRead { try await $0.request(path: "/api/v1/home/calendar" + query) }
    }
}
