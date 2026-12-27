import Foundation

/// One glanceable tile on Familiar's life dashboard, built only from a Home task's real records.
struct FamiliarDashboardTile: Equatable, Identifiable {
    enum Kind: String, CaseIterable {
        case today, bills, followUps, interviews, trips
    }

    enum Tone: Equatable { case calm, attention, urgent }

    enum Availability: Equatable {
        case ready
        /// The task exists but has nothing to show; the text says so plainly.
        case empty(String)
        /// The Mac couldn't be read, or the task is gone.
        case unavailable(String)
    }

    let kind: Kind
    let taskID: UUID
    let title: String
    let symbol: String
    var headline: String
    var detail: String?
    var tone: Tone
    var availability: Availability
    var lastRunAt: Date?
    /// The records the detail screen lists (already filtered and ordered).
    var records: [CantripHomeTaskRecord]

    var id: String { kind.rawValue }

    /// What the companion is asked when the user taps "Ask Familiar".
    var askPrompt: String {
        "Let's talk about my \(title.lowercased()) on the dashboard (Home task \(taskID.uuidString)). What stands out, and what should I do next?"
    }
}

enum FamiliarDashboard {
    /// Home trackers the dashboard reads, by task ID (the owner's own Home tasks).
    static let sources: [(kind: FamiliarDashboardTile.Kind, id: UUID, title: String, symbol: String)] = [
        (.today, UUID(uuidString: "81172BF8-F204-4EE5-8076-5FDE7BC5EDBB")!, "Today", "sun.max"),
        (.bills, UUID(uuidString: "0D8032A8-3829-41F8-A7A0-C1F23C410A75")!, "Bills", "creditcard"),
        (.followUps, UUID(uuidString: "E98CB23B-AAB3-49F7-9EC3-2384028789C2")!, "Follow-ups", "arrowshape.turn.up.left"),
        (.interviews, UUID(uuidString: "D68FB234-FC0E-4E10-B27F-86B4C7DFF440")!, "Interviews", "briefcase"),
        (.trips, UUID(uuidString: "F9A54F6A-5D95-4935-954F-E098EA6F6956")!, "Trips", "airplane"),
    ]

    /// Fields never shown in Familiar: payment methods, booking codes and mail accounts.
    static let hiddenFields: Set<String> = [
        "paymentMethod", "confirmationCode", "hotelConfirmation", "carConfirmation", "sourceAccount",
    ]

    static let soonDays = 7

    /// `tasks` is nil until the Mac answered; `error` is why it couldn't be read.
    /// One line for Home: the trackers that need attention, most urgent first.
    static func statusLine(_ tiles: [FamiliarDashboardTile]) -> String {
        let ready = tiles.filter { if case .ready = $0.availability { return true } else { return false } }
        let flagged = ready.filter { $0.kind != .today && $0.tone != .calm }
            .sorted { ($0.tone == .urgent ? 0 : 1) < ($1.tone == .urgent ? 0 : 1) }
        if !flagged.isEmpty {
            return flagged.prefix(3).map { "\($0.title): \($0.headline)" }.joined(separator: " · ")
        }
        return ready.isEmpty ? "No tracker has run yet" : "\(ready.count) of \(tiles.count) trackers, nothing needs you"
    }

    static func tiles(tasks: [CantripHomeTask]?, error: String?, now: Date = Date(),
                      calendar: Calendar = .current) -> [FamiliarDashboardTile] {
        sources.map { source in
            var tile = FamiliarDashboardTile(kind: source.kind, taskID: source.id, title: source.title, symbol: source.symbol,
                                             headline: "", detail: nil, tone: .calm, availability: .ready,
                                             lastRunAt: nil, records: [])
            guard let tasks else {
                tile.availability = .unavailable(error ?? "Waiting for your Mac…")
                return tile
            }
            guard let task = tasks.first(where: { $0.id == source.id }) else {
                tile.availability = .unavailable("This tracker isn't on your Mac anymore.")
                return tile
            }
            tile.lastRunAt = task.lastRunAt
            let records = task.workspace?.records ?? []
            switch source.kind {
            case .today: today(&tile, records)
            case .bills: bills(&tile, records, now: now, calendar: calendar)
            case .followUps: followUps(&tile, records, now: now)
            case .interviews: interviews(&tile, records, now: now)
            case .trips: trips(&tile, records, now: now, calendar: calendar)
            }
            tile.headline = FamiliarRedaction.redact(tile.headline)
            tile.detail = tile.detail.map(FamiliarRedaction.redact)
            return tile
        }
    }

    // MARK: Tiles

    private static func today(_ tile: inout FamiliarDashboardTile, _ records: [CantripHomeTaskRecord]) {
        let sorted = records.sorted { ($0.values["reportDate"] ?? "", $0.updatedAt) > ($1.values["reportDate"] ?? "", $1.updatedAt) }
        guard let latest = sorted.first else {
            tile.availability = .empty("No briefing yet today.")
            return
        }
        tile.records = Array(sorted.prefix(7))
        tile.headline = latest.values["headline"].flatMap(nonEmpty) ?? "Briefing ready"
        let events = latest.values["eventsToday"].flatMap(number).map { "\(Int($0)) event\(Int($0) == 1 ? "" : "s")" }
        let actions = latest.values["actionsDue"].flatMap(number).map { "\(Int($0)) action\(Int($0) == 1 ? "" : "s") due" }
        tile.detail = [events, actions].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
        switch latest.values["overallStatus"] {
        case "Urgent": tile.tone = .urgent
        case "Action needed": tile.tone = .attention
        default: tile.tone = .calm
        }
    }

    private static func bills(_ tile: inout FamiliarDashboardTile, _ records: [CantripHomeTaskRecord], now: Date, calendar: Calendar) {
        let live = records.filter { $0.values["status"] != "Cancelled" }
        guard !live.isEmpty else {
            tile.availability = .empty("No bills or subscriptions tracked.")
            return
        }
        let today = calendar.startOfDay(for: now)
        let horizon = calendar.date(byAdding: .day, value: soonDays, to: today) ?? today
        func due(_ r: CantripHomeTaskRecord) -> Date? {
            ["nextDueOn", "trialEndsOn", "cancellationDeadline"].compactMap { r.values[$0].flatMap(day) }
                .filter { $0 >= today }.min()
        }
        let flagged: Set<String> = ["Payment failed", "Price increase", "Due soon"]
        let soon = live.filter { r in
            flagged.contains(r.values["status"] ?? "") || (due(r).map { $0 <= horizon } ?? false)
        }.sorted { (due($0) ?? .distantFuture) < (due($1) ?? .distantFuture) }
        tile.records = soon + live.filter { r in !soon.contains { $0.id == r.id } }
            .sorted { (due($0) ?? .distantFuture) < (due($1) ?? .distantFuture) }
        if soon.isEmpty {
            tile.headline = "Nothing due in \(soonDays) days"
            tile.detail = "\(live.count) tracked"
            return
        }
        tile.headline = "\(soon.count) due in \(soonDays) days"
        if let next = soon.first {
            let name = next.values["provider"].flatMap(nonEmpty) ?? next.values["service"] ?? "Next"
            let amount = next.values["amount"].flatMap(number).map { money($0, currency: next.values["currency"]) }
            let when = due(next).map { shortDay($0, calendar: calendar) }
            tile.detail = [name, amount, when].compactMap { $0 }.joined(separator: " · ")
        }
        tile.tone = soon.contains { $0.values["status"] == "Payment failed" } ? .urgent : .attention
    }

    private static func followUps(_ tile: inout FamiliarDashboardTile, _ records: [CantripHomeTaskRecord], now: Date) {
        let open = records.filter { $0.values["status"] != "Done" }
        guard !open.isEmpty else {
            tile.availability = .empty("No open follow-ups.")
            return
        }
        let mine = open.filter { $0.values["responsibility"] == "Me" && ["Needs reply", "Needs action"].contains($0.values["status"] ?? "") }
        let ordered = open.sorted { (moment($0.values["dueAt"]) ?? .distantFuture) < (moment($1.values["dueAt"]) ?? .distantFuture) }
        tile.records = ordered
        tile.headline = mine.isEmpty ? "\(open.count) open, none on you" : "\(mine.count) need you"
        let next = (mine.isEmpty ? ordered : ordered.filter { r in mine.contains { $0.id == r.id } }).first
        tile.detail = next?.values["title"].flatMap(nonEmpty)
        let overdue = mine.contains { (moment($0.values["dueAt"]) ?? .distantFuture) < now }
        tile.tone = overdue ? .urgent : (mine.isEmpty ? .calm : .attention)
    }

    static let interviewsInProgress: Set<String> = [
        "Recruiter conversation scheduled", "Recruiter screen complete", "Technical interview scheduled",
        "Interviewing", "Final round", "Offer",
    ]

    private static func interviews(_ tile: inout FamiliarDashboardTile, _ records: [CantripHomeTaskRecord], now: Date) {
        let active = records.filter { interviewsInProgress.contains($0.values["stage"] ?? "") }
        guard !active.isEmpty else {
            let applied = records.filter { $0.values["stage"] == "Applied" }
            guard !applied.isEmpty else {
                tile.availability = .empty(records.isEmpty ? "No applications tracked." : "Nothing in progress.")
                return
            }
            tile.records = applied.sorted { ($0.values["latestUpdateAt"] ?? "") > ($1.values["latestUpdateAt"] ?? "") }
            tile.headline = "\(applied.count) applied"
            tile.detail = "Waiting to hear back · none past Applied yet"
            return
        }
        let upcoming = active.compactMap { r in moment(r.values["nextInterviewAt"]).map { (r, $0) } }
            .filter { $0.1 >= now }.sorted { $0.1 < $1.1 }
        tile.records = upcoming.map(\.0) + active.filter { r in !upcoming.contains { $0.0.id == r.id } }
            .sorted { ($0.values["latestUpdateAt"] ?? "") > ($1.values["latestUpdateAt"] ?? "") }
        tile.headline = "\(active.count) in progress"
        if let (next, at) = upcoming.first {
            tile.detail = [next.values["company"], shortMoment(at)].compactMap { $0 }.joined(separator: " · ")
            tile.tone = at.timeIntervalSince(now) < 2 * 86_400 ? .attention : .calm
        } else {
            tile.detail = "No interviews scheduled"
        }
        if active.contains(where: { $0.values["stage"] == "Offer" }) { tile.tone = .attention }
    }

    private static func trips(_ tile: inout FamiliarDashboardTile, _ records: [CantripHomeTaskRecord], now: Date, calendar: Calendar) {
        let cutoff = now.addingTimeInterval(-12 * 3600)
        let upcoming = records.compactMap { r in (moment(r.values["departureAt"]) ?? r.values["departureAt"].flatMap(day)).map { (r, $0) } }
            .filter { $0.1 >= cutoff }.sorted { $0.1 < $1.1 }
        tile.records = upcoming.map(\.0)
        guard let (next, at) = upcoming.first else {
            tile.availability = .empty("No upcoming trips.")
            return
        }
        let flight = [next.values["airline"], next.values["flightNumber"]].compactMap { $0.flatMap(nonEmpty) }.joined(separator: " ")
        tile.headline = next.values["route"].flatMap(nonEmpty) ?? (flight.isEmpty ? "Next trip" : flight)
        tile.detail = [shortMoment(at), next.values["flightStatus"]].compactMap { $0 }.joined(separator: " · ")
        let status = next.values["flightStatus"] ?? ""
        tile.tone = status == "Cancelled" ? .urgent : (status == "Changed" || at.timeIntervalSince(now) < 2 * 86_400 ? .attention : .calm)
    }

    // MARK: Detail rows

    /// A record's visible lines for the detail screen: workspace order, hidden fields left out,
    /// long numbers masked.
    static func rows(for record: CantripHomeTaskRecord, workspace: CantripHomeTaskWorkspace?) -> [(label: String, value: String)] {
        let fields = workspace?.fields ?? record.values.keys.sorted().map {
            CantripHomeTaskField(key: $0, label: $0, kind: .text, required: false, options: nil)
        }
        return fields.compactMap { field in
            guard !hiddenFields.contains(field.key), let raw = record.values[field.key].flatMap(nonEmpty) else { return nil }
            return (field.label, FamiliarRedaction.redact(raw))
        }
    }

    static func recordTitle(_ record: CantripHomeTaskRecord, workspace: CantripHomeTaskWorkspace?) -> String {
        let key = workspace?.list.titleField ?? "title"
        return FamiliarRedaction.redact(record.values[key].flatMap(nonEmpty) ?? workspace?.recordLabel ?? "Record")
    }

    static func recordSubtitle(_ record: CantripHomeTaskRecord, workspace: CantripHomeTaskWorkspace?) -> String? {
        let keys = (workspace?.list.subtitleFields ?? []).filter { !hiddenFields.contains($0) }
        let parts = keys.compactMap { record.values[$0].flatMap(nonEmpty) }
        return parts.isEmpty ? nil : FamiliarRedaction.redact(parts.joined(separator: " · "))
    }

    // MARK: Parsing

    static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func number(_ text: String) -> Double? {
        Double(text.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces))
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static func day(_ text: String) -> Date? {
        dayFormatter.date(from: String(text.prefix(10)))
    }

    static func moment(_ text: String?) -> Date? {
        guard let text = text.flatMap(nonEmpty) else { return nil }
        let full = ISO8601DateFormatter()
        if let d = full.date(from: text) { return d }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = full.date(from: text) { return d }
        return text.count == 10 ? day(text) : nil
    }

    static func money(_ amount: Double, currency: String?) -> String {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = currency.flatMap(nonEmpty) ?? "USD"
        return f.string(from: NSNumber(value: amount)) ?? String(format: "%.2f", amount)
    }

    static func shortDay(_ date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return "today" }
        if calendar.isDateInTomorrow(date) { return "tomorrow" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    static func shortMoment(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// Dated items for the week ahead: the Mac's calendar events, and the same tracker records the tiles use.
struct FamiliarWeekItem: Identifiable, Equatable {
    let id: String
    /// The tile it came from; nil for a calendar event or a one-off item from Upcoming (a reminder).
    let kind: FamiliarDashboardTile.Kind?
    let date: Date
    let label: String
    let hasTime: Bool
    /// The moment a calendar event ends before; nil for everything else.
    var end: Date?
    var place: String?
    var isFlight = false

    var isEvent: Bool { end != nil }

    /// Calendar `events` and dated tracker records, plus `reminders` (Coming up), from the start of
    /// today through `days` days after it, soonest first. An event a tracker already lists is left out.
    static func build(_ tiles: [FamiliarDashboardTile], reminders: [CantripHomeUpcomingItem] = [],
                      events: [FamiliarCalendarEvent] = [],
                      now: Date = Date(), days: Int = 7, calendar: Calendar = .current) -> [FamiliarWeekItem] {
        let start = calendar.startOfDay(for: now)
        guard let end = calendar.date(byAdding: .day, value: days + 1, to: start) else { return [] }
        var items: [FamiliarWeekItem] = []
        var tracked: [(at: Date, kind: FamiliarDashboardTile.Kind?, names: [String])] = []
        for tile in tiles {
            guard case .ready = tile.availability else { continue }
            for record in tile.records.prefix(20) {
                let v = record.values
                var when: Date?
                var label: String?
                var timed = false
                switch tile.kind {
                case .bills:
                    when = ["nextDueOn", "trialEndsOn", "cancellationDeadline"].compactMap { v[$0].flatMap(FamiliarDashboard.day) }
                        .filter { $0 >= start }.min()
                    let name = v["provider"].flatMap(FamiliarDashboard.nonEmpty) ?? v["service"] ?? "Bill"
                    let amount = v["amount"].flatMap(FamiliarDashboard.number).map { FamiliarDashboard.money($0, currency: v["currency"]) }
                    label = [name, amount].compactMap { $0 }.joined(separator: " · ")
                case .trips:
                    if let m = FamiliarDashboard.moment(v["departureAt"]) { when = m; timed = (v["departureAt"]?.count ?? 0) > 10 }
                    label = v["route"].flatMap(FamiliarDashboard.nonEmpty) ?? v["flightNumber"]
                case .followUps:
                    guard v["status"] != "Done" else { continue }
                    if let m = FamiliarDashboard.moment(v["dueAt"]) { when = m; timed = (v["dueAt"]?.count ?? 0) > 10 }
                    label = v["title"].flatMap(FamiliarDashboard.nonEmpty)
                case .interviews:
                    if let m = FamiliarDashboard.moment(v["nextInterviewAt"]) { when = m; timed = true }
                    label = v["company"].flatMap(FamiliarDashboard.nonEmpty).map { "Interview · \($0)" }
                case .today:
                    continue
                }
                guard let when, let label, when >= start, when < end else { continue }
                items.append(.init(id: "\(tile.kind.rawValue).\(record.id)", kind: tile.kind, date: when,
                                   label: FamiliarRedaction.redact(label), hasTime: timed))
                if timed {
                    let names = tile.kind == .interviews ? [v["company"]] : [v["flightNumber"], v["route"], v["title"]]
                    tracked.append((when, tile.kind, names.compactMap { $0.flatMap(FamiliarDashboard.nonEmpty) }))
                }
            }
        }
        for reminder in reminders {
            guard let when = reminder.nextRunAt, when >= start, when < end else { continue }
            items.append(.init(id: "reminder.\(reminder.id)", kind: nil, date: when,
                               label: FamiliarRedaction.redact(reminder.title), hasTime: true))
            tracked.append((when, nil, [reminder.title]))
        }
        for event in events {
            guard let span = event.span(calendar), span.start < end, span.end > start || span.start >= start else { continue }
            let isListed = !event.allDay && tracked.contains { known in
                abs(known.at.timeIntervalSince(span.start)) <= 15 * 60
                    && ((known.kind == .trips && event.isFlight)
                        || (known.kind == .interviews && event.title.localizedCaseInsensitiveContains("interview"))
                        || known.names.contains { event.title.localizedCaseInsensitiveContains($0) })
            }
            guard !isListed else { continue }
            items.append(.init(id: "event.\(event.id)", kind: nil, date: span.start, label: FamiliarRedaction.redact(event.title),
                               hasTime: !event.allDay, end: span.end,
                               place: event.location.flatMap(FamiliarDashboard.nonEmpty).map(FamiliarRedaction.redact),
                               isFlight: event.isFlight))
        }
        return items.sorted { $0.date < $1.date }
    }

    /// How far into a day a late night still belongs to the evening before.
    private static let lateNight: TimeInterval = 4 * 3600

    /// Whether the week lists it on `day`: the day it starts, and every later day a calendar event
    /// covers. A night out that ends after midnight stays on its evening, unless it's still going on.
    func falls(on day: Date, now: Date, calendar: Calendar) -> Bool {
        if calendar.isDate(date, inSameDayAs: day) { return true }
        let start = calendar.startOfDay(for: day)
        guard let end, date < start, end > start else { return false }
        return !hasTime || end > start.addingTimeInterval(Self.lateNight) || (date <= now && now < end)
    }

    /// Its time on `day`: when it starts, when one already under way ends, or which day of several it is.
    func timeText(on day: Date, now: Date, calendar: Calendar = .current) -> String {
        func clock(_ moment: Date) -> String {
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = calendar.timeZone
            return moment.formatted(style)
        }
        let today = calendar.startOfDay(for: day)
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        guard let end else { return hasTime ? clock(date) : kind == .bills ? "Due" : "All day" }
        if !hasTime {
            let count = calendar.dateComponents([.day], from: date, to: end).day ?? 1
            let index = calendar.dateComponents([.day], from: date, to: today).day ?? 0
            return count > 1 ? "Day \(index + 1) of \(count)" : "All day"
        }
        if date < today, end >= tomorrow { return "All day" }
        if date < today || (date <= now && now < end && end <= tomorrow) { return "Until \(clock(end))" }
        return clock(date)
    }

    var symbol: String {
        guard let kind else { return !isEvent ? "bell" : isFlight ? "airplane" : "calendar" }
        switch kind {
        case .bills: return "creditcard"
        case .trips: return "airplane"
        case .followUps: return "arrowshape.turn.up.left"
        case .interviews: return "briefcase"
        case .today: return "sun.max"
        }
    }
}

extension FamiliarDashboardTile {
    /// The leading number in the headline ("5 due in 7 days" → 5), for big-figure layouts.
    var figure: String? {
        guard case .ready = availability,
              let match = headline.firstMatch(of: /^(\d+)\s+(.*)$/) else { return nil }
        return String(match.1)
    }

    var figureCaption: String {
        guard let match = headline.firstMatch(of: /^(\d+)\s+(.*)$/) else { return headline }
        return String(match.2)
    }

    var isReady: Bool { if case .ready = availability { return true } else { return false } }

    var plainText: String {
        switch availability {
        case .ready: return headline
        case .empty(let t), .unavailable(let t): return t
        }
    }
}
