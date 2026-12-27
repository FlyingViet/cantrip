import SwiftUI

/// The week ahead: seven days as a strip (today marked, a dot per dated item), then the days' items
/// in order with a "Now" line through today. Tapping a day shows only that day; tapping it again
/// shows the week. Items come from the Mac's calendar, the tracker records and Coming up; nothing
/// here is invented.
struct FamiliarWeekAhead: View {
    @ObservedObject var store: FamiliarStore
    @State private var selectedDay: Date?
    @Environment(\.colorScheme) private var colorScheme

    static let days = 7

    /// The seven days from today, each with its items.
    static func days(_ items: [FamiliarWeekItem], now: Date, calendar: Calendar = .current) -> [(day: Date, items: [FamiliarWeekItem])] {
        let start = calendar.startOfDay(for: now)
        return (0..<days).compactMap { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { return nil }
            return (day, items.filter { $0.falls(on: day, now: now, calendar: calendar) })
        }
    }

    /// Where the "Now" line goes among today's items: after the all-day ones and the timed ones
    /// already past.
    static func nowIndex(_ today: [FamiliarWeekItem], now: Date) -> Int {
        today.firstIndex { $0.hasTime && $0.date > now } ?? today.count
    }

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let days = Self.days(store.weekItems, now: context.date)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("This week").font(FamiliarType.rounded(18, .semibold)).foregroundStyle(p.ink)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if selectedDay != nil {
                        Button("Show the week") { withAnimation(.snappy(duration: 0.2)) { selectedDay = nil } }
                            .font(FamiliarType.rounded(14, .semibold))
                            .foregroundStyle(p.accent)
                            .buttonStyle(.plain)
                            .frame(minHeight: 32)
                    }
                }
                strip(days, p)
                agenda(days, now: context.date, p)
                if let note = store.calendarNote {
                    Label(note, systemImage: "calendar.badge.exclamationmark")
                        .font(FamiliarType.rounded(13)).foregroundStyle(p.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("familiar.week.calendarNote")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .familiarGlass()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.week")
    }

    // MARK: Strip

    private func strip(_ days: [(day: Date, items: [FamiliarWeekItem])], _ p: FamiliarPalette) -> some View {
        HStack(spacing: 6) {
            ForEach(Array(days.enumerated()), id: \.offset) { index, entry in
                let isToday = index == 0
                let isSelected = selectedDay.map { Calendar.current.isDate($0, inSameDayAs: entry.day) } ?? false
                Button {
                    withAnimation(.snappy(duration: 0.2)) { selectedDay = isSelected ? nil : entry.day }
                } label: {
                    VStack(spacing: 4) {
                        Text(isToday ? "Today" : entry.day.formatted(.dateTime.weekday(.abbreviated)))
                            .font(FamiliarType.rounded(12, .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                        Text(entry.day.formatted(.dateTime.day()))
                            .font(FamiliarType.rounded(18, .semibold))
                        HStack(spacing: 3) {
                            ForEach(entry.items.prefix(3)) { item in
                                Circle().fill(dotColor(item, p, onAccent: isSelected)).frame(width: 6, height: 6)
                            }
                        }
                        .frame(height: 6)
                    }
                    .foregroundStyle(isSelected ? p.onAccent : p.ink)
                    .frame(maxWidth: .infinity, minHeight: 66)
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(isSelected ? AnyShapeStyle(p.accent) : AnyShapeStyle(p.ink.opacity(isToday ? 0.10 : 0.04)))
                    }
                    .overlay {
                        if isToday && !isSelected {
                            RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(p.accent, lineWidth: 1.5)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(dayLabel(entry.day, count: entry.items.count, isToday: isToday))
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("familiar.week.day.\(index)")
            }
        }
    }

    private func dayLabel(_ day: Date, count: Int, isToday: Bool) -> String {
        let name = isToday ? "Today" : day.formatted(.dateTime.weekday(.wide).month(.wide).day())
        return "\(name), \(count == 0 ? "nothing dated" : count == 1 ? "1 item" : "\(count) items")"
    }

    private func dotColor(_ item: FamiliarWeekItem, _ p: FamiliarPalette, onAccent: Bool) -> Color {
        if onAccent { return p.onAccent }
        switch item.kind {
        case .bills?: return p.attention
        case .trips?: return p.calm
        case .interviews?: return p.good
        case nil: return item.isFlight ? p.calm : p.accent
        default: return p.secondary
        }
    }

    // MARK: Agenda

    @ViewBuilder
    private func agenda(_ days: [(day: Date, items: [FamiliarWeekItem])], now: Date, _ p: FamiliarPalette) -> some View {
        let shown = days.enumerated().filter { index, entry in
            if let selectedDay { return Calendar.current.isDate(selectedDay, inSameDayAs: entry.day) }
            return index == 0 || !entry.items.isEmpty
        }
        if !days.contains(where: { !$0.items.isEmpty }) && selectedDay == nil {
            nowLine(now, p)
            Text("Nothing dated this week.").font(FamiliarType.rounded(15)).foregroundStyle(p.secondary)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(shown, id: \.offset) { index, entry in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(index == 0 ? "Today" : index == 1 ? "Tomorrow" : entry.day.formatted(.dateTime.weekday(.wide).month(.abbreviated).day()))
                            .font(FamiliarType.rounded(13, .semibold))
                            .foregroundStyle(p.secondary)
                            .accessibilityAddTraits(.isHeader)
                        if index == 0 {
                            let cut = Self.nowIndex(entry.items, now: now)
                            ForEach(entry.items.prefix(cut)) { row($0, on: entry.day, now: now, p) }
                            nowLine(now, p)
                            ForEach(entry.items.dropFirst(cut)) { row($0, on: entry.day, now: now, p) }
                        } else if entry.items.isEmpty {
                            Text("Nothing dated.").font(FamiliarType.rounded(15)).foregroundStyle(p.secondary)
                        } else {
                            ForEach(entry.items) { row($0, on: entry.day, now: now, p) }
                        }
                    }
                }
            }
        }
    }

    private func nowLine(_ now: Date, _ p: FamiliarPalette) -> some View {
        HStack(spacing: 8) {
            Circle().fill(p.accent).frame(width: 8, height: 8)
            Text("Now · \(now.formatted(date: .omitted, time: .shortened))")
                .font(FamiliarType.rounded(12, .semibold))
                .foregroundStyle(p.accent)
            Rectangle().fill(p.accent.opacity(0.5)).frame(height: 1.5)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("familiar.week.now")
    }

    /// A tracker's item opens its tile's detail; an event or a reminder is just shown (Coming up has
    /// the reminders' actions).
    @ViewBuilder
    private func row(_ item: FamiliarWeekItem, on day: Date, now: Date, _ p: FamiliarPalette) -> some View {
        if let kind = item.kind {
            Button { store.openedTile = kind } label: { rowContent(item, on: day, now: now, p).contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("familiar.week.item")
        } else {
            rowContent(item, on: day, now: now, p)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("familiar.week.item")
        }
    }

    private func rowContent(_ item: FamiliarWeekItem, on day: Date, now: Date, _ p: FamiliarPalette) -> some View {
        HStack(spacing: 10) {
            FamiliarGlyph(symbol: item.symbol, tint: dotColor(item, p, onAccent: false), size: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.label).font(FamiliarType.rounded(15, .medium)).foregroundStyle(p.ink)
                    .lineLimit(2).multilineTextAlignment(.leading)
                if let place = item.place {
                    Text(place).font(FamiliarType.rounded(13)).foregroundStyle(p.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(item.timeText(on: day, now: now))
                .font(FamiliarType.rounded(13)).foregroundStyle(p.secondary)
                .lineLimit(1).fixedSize()
        }
        .frame(minHeight: 36)
    }
}

/// One-off things set up for you (a reminder Familiar made, a Home task that runs once), with the
/// Mac's own Cancel or Pause, asked first. The rows are Tasks → Upcoming's, so the wording and the
/// question match Cantrip Agent.
struct FamiliarComingUp: View {
    @ObservedObject var store: FamiliarStore
    @Environment(\.colorScheme) private var colorScheme

    static let askPrompt = "Remind me to "

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        let items = store.comingUp
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                FamiliarGlyph(symbol: "bell", tint: p.accent, size: 30)
                Text("Coming up").font(FamiliarType.rounded(18, .semibold)).foregroundStyle(p.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            if let error = store.upcomingError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(FamiliarType.rounded(13)).foregroundStyle(p.attention)
            }
            if items.isEmpty {
                Text("Nothing set up for later. Ask Familiar to remind you about something and it shows here.")
                    .font(FamiliarType.rounded(15)).foregroundStyle(p.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    store.askFamiliarInChat(Self.askPrompt)
                } label: {
                    Label("Ask Familiar for a reminder", systemImage: "plus.bubble")
                        .font(FamiliarType.rounded(15, .semibold)).foregroundStyle(p.accent)
                        .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.comingUp.ask")
            } else {
                ForEach(items) { item in
                    CantripHomeUpcomingRow(item: item, changing: store.upcomingChangingID == item.id,
                                           busy: store.upcomingChangingID != nil) { action in
                        Task { await store.changeUpcoming(item, action) }
                    }
                    .foregroundStyle(p.ink)
                    .tint(p.accent)
                    if item.id != items.last?.id { Rectangle().fill(p.rule).frame(height: 1) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .familiarGlass()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.comingUp")
    }
}
