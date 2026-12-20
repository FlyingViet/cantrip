import Foundation

/// Date formatters for the tab lists, made once and reused. A sidebar row used to build a new
/// `DateFormatter` (and a `RelativeDateTimeFormatter`) every time it was drawn, which costs far
/// more than formatting with one.
///
/// A formatter reads the user's locale, 12/24-hour setting and time zone when it is configured,
/// so the cache is dropped whenever the system says any of those changed.
final class CantripSharedFormatters: @unchecked Sendable {
    static let shared = CantripSharedFormatters()

    private struct DeadlineKey: Hashable {
        let calendar: Calendar
        let sameDay: Bool
    }

    private let lock = NSLock()
    private var deadline: [DeadlineKey: DateFormatter] = [:]
    private var relative: RelativeDateTimeFormatter?
    private var observers: [NSObjectProtocol] = []
    /// Formatters made so far. Tests read this.
    private(set) var built = 0

    init() {
        for name in [NSLocale.currentLocaleDidChangeNotification, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.reset()
            })
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Drops every cached formatter; the next call makes fresh ones.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        deadline.removeAll()
        relative = nil
    }

    /// "10:30 PM" when `sameDay`, else "Dec 13, 10:30 PM", in `calendar`.
    func waitDeadline(_ date: Date, sameDay: Bool, calendar: Calendar) -> String {
        lock.lock()
        defer { lock.unlock() }
        let key = DeadlineKey(calendar: calendar, sameDay: sameDay)
        if let formatter = deadline[key] { return formatter.string(from: date) }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        if sameDay {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else {
            formatter.setLocalizedDateFormatFromTemplate("MMMd jm")
        }
        // Callers pass the current calendar; a test may pass a few of its own.
        if deadline.count >= 8 { deadline.removeAll() }
        deadline[key] = formatter
        built += 1
        return formatter.string(from: date)
    }

    /// "5 minutes ago", spelled out for VoiceOver.
    func spokenRelative(_ date: Date, to now: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        if let relative { return relative.localizedString(for: date, relativeTo: now) }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        relative = formatter
        built += 1
        return formatter.localizedString(for: date, relativeTo: now)
    }
}
