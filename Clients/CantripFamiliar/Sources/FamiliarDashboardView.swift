import SwiftUI

/// The life dashboard: a sentence about the day, then tiles from Home's tracker records, then
/// Home's live views (calendar, homelab, project status) whose values Cantrip reads from
/// read-only tools itself.
struct FamiliarDashboardSection: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    var columns: Int = 2
    /// The unfolded Duo shows the suggestion count above this already, so it starts with a title.
    var showsSentence: Bool = true
    @State private var openedView: CantripHomeViewSummary?
    @Environment(\.colorScheme) private var colorScheme

    static let liveViewsPrompt = """
    Add a live view to my Familiar dashboard named "Familiar status" with my calendar for today and \
    tomorrow (personal calendar_events), homelab health (homelab_ops_status) and CrazyGame progress \
    (crazygame_status), refreshed every 15 minutes, with a Refresh button.
    """

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        VStack(alignment: .leading, spacing: 12) {
            if showsSentence {
                FamiliarDaylightSentence(next: store.nextWeekItem,
                                         waiting: store.suggestions.count, palette: p)
                    .padding(.bottom, 4)
            } else {
                Text("Your day")
                    .font(FamiliarType.rounded(24, .semibold))
                    .foregroundStyle(p.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            if let error = store.dashboardError, store.dashboardTasks == nil {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(FamiliarType.rounded(14))
                    .foregroundStyle(p.attention)
            }
            // Today spans the width (its headline is the longest); the trackers share the grid.
            ForEach(store.dashboardTiles.filter { $0.kind == .today }) { tile in tileView(tile) }
            FamiliarWeekAhead(store: store)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: max(1, columns)), spacing: 12) {
                ForEach(store.dashboardTiles.filter { $0.kind != .today }) { tile in tileView(tile) }
            }
            if store.upcoming != nil || store.upcomingError != nil {
                FamiliarComingUp(store: store)
            }
            liveViews(p)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.dashboard")
        .sheet(item: $openedView) { summary in
            NavigationStack {
                CantripHomeViewScreen(remote: remote, summary: summary) {
                    openedView = nil
                    store.openCompanion()
                }
                .navigationTitle(summary.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { openedView = nil }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Ask") {
                            openedView = nil
                            store.askFamiliarInChat("Let's talk about my “\(summary.name)” view on the dashboard. What stands out right now?")
                        }
                    }
                }
            }
        }
    }

    private func tileView(_ tile: FamiliarDashboardTile) -> some View {
        FamiliarDashboardTileView(tile: tile) {
            store.openedTile = tile.kind
        } onAsk: {
            store.askFamiliarInChat(tile.askPrompt)
        }
    }

    @ViewBuilder
    private func liveViews(_ p: FamiliarPalette) -> some View {
        Text("Live from your Mac")
            .font(FamiliarType.rounded(18, .semibold))
            .foregroundStyle(p.ink)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
        if remote.homeViews.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(remote.homeViewsError ?? "No live views yet.")
                    .font(FamiliarType.rounded(15))
                    .foregroundStyle(p.secondary)
                Button {
                    store.askFamiliarInChat(Self.liveViewsPrompt)
                } label: {
                    Label("Ask Familiar to add calendar, homelab and CrazyGame", systemImage: "plus.bubble")
                        .font(FamiliarType.rounded(15, .semibold))
                        .foregroundStyle(p.accent)
                        .multilineTextAlignment(.leading)
                        .frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.dashboard.addViews")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .familiarGlass(cornerRadius: 24)
        } else {
            // One column fewer than the tiles, so view titles stay readable.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: max(1, columns - 1)), spacing: 12) {
                ForEach(remote.homeViews) { view in
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        openedView = view
                    } label: {
                        CantripHomeViewThumbnail(view: view, detail: remote.homeViewThumbnails[view.id], remote: remote, height: 180)
                    }
                    .buttonStyle(.plain)
                    .viewThumbnailAccessibility(view)
                    .accessibilityIdentifier("familiar.dashboard.view.\(view.name)")
                }
            }
        }
    }
}

/// "Good morning. X is due Wednesday. 2 things need a yes." Built from real data only.
struct FamiliarDaylightSentence: View {
    let next: FamiliarWeekItem?
    let waiting: Int
    let palette: FamiliarPalette

    var body: some View {
        let p = palette
        let nextText: Text = {
            guard let next else { return Text(" Nothing dated this week.").foregroundStyle(p.secondary) }
            let day = Calendar.current.isDateInToday(next.date) ? "today"
                : Calendar.current.isDateInTomorrow(next.date) ? "tomorrow"
                : next.date.formatted(.dateTime.weekday(.wide))
            switch next.kind {
            case .trips:
                return Text(" You fly ").foregroundStyle(p.secondary) + Text(next.label).foregroundStyle(p.ink)
                    + Text(" \(day).").foregroundStyle(p.secondary)
            case .bills:
                return Text(" ").foregroundStyle(p.secondary) + Text(next.label).foregroundStyle(p.ink)
                    + Text(" is due \(day).").foregroundStyle(p.secondary)
            default:
                return Text(" Coming up \(day): ").foregroundStyle(p.secondary) + Text(next.label).foregroundStyle(p.ink)
                    + Text(".").foregroundStyle(p.secondary)
            }
        }()
        (Text(FamiliarDaySentence.greeting() + ".").foregroundStyle(p.ink) + nextText
         + Text(" \(FamiliarDaySentence.waiting(waiting)).").foregroundStyle(waiting > 0 ? p.ink : p.secondary))
            .font(FamiliarType.rounded(26, .semibold))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

/// One dashboard tile on frosted glass: Today as a sentence, bills as a big number, trips as a
/// route with a countdown, the rest as a title and one line.
struct FamiliarDashboardTileView: View {
    let tile: FamiliarDashboardTile
    let onOpen: () -> Void
    let onAsk: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let p = FamiliarPalette.of(colorScheme)
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    FamiliarGlyph(symbol: tile.symbol, tint: p.tone(tile.tone))
                    Text(tile.title).font(FamiliarType.rounded(14, .semibold)).foregroundStyle(p.secondary)
                    Spacer(minLength: 0)
                    if tile.tone != .calm, tile.isReady {
                        Circle().fill(p.tone(tile.tone)).frame(width: 8, height: 8).accessibilityHidden(true)
                    }
                }
                content(p)
                Spacer(minLength: 0)
                if let at = tile.lastRunAt {
                    Text("Checked \(at.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                        .font(FamiliarType.rounded(12))
                        .foregroundStyle(p.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: tile.kind == .today ? 0 : 150, alignment: .topLeading)
            .familiarGlass()
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open", systemImage: "rectangle.expand.vertical", action: onOpen)
            Button("Ask Familiar", systemImage: "bubble.left", action: onAsk)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Ask Familiar", onAsk)
        .accessibilityIdentifier("familiar.tile.\(tile.kind.rawValue)")
    }

    @ViewBuilder
    private func content(_ p: FamiliarPalette) -> some View {
        switch tile.availability {
        case .ready:
            switch tile.kind {
            case .today:
                Text(tile.headline).font(FamiliarType.rounded(18, .semibold)).foregroundStyle(p.ink)
                    .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            case .trips:
                tripRoute(p)
            default:
                if let figure = tile.figure {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(figure).font(FamiliarType.rounded(40, .semibold)).foregroundStyle(p.ink)
                        Text(tile.figureCaption).font(FamiliarType.rounded(15, .medium)).foregroundStyle(p.ink)
                            .lineLimit(2)
                    }
                } else {
                    Text(tile.headline).font(FamiliarType.rounded(17, .semibold)).foregroundStyle(p.ink)
                        .lineLimit(3).multilineTextAlignment(.leading)
                }
            }
            if let detail = tile.detail {
                Text(detail).font(FamiliarType.rounded(13)).foregroundStyle(p.secondary).lineLimit(2)
            }
        case .empty(let text):
            Text(text).font(FamiliarType.rounded(15)).foregroundStyle(p.secondary)
        case .unavailable(let text):
            Label(text, systemImage: "wifi.exclamationmark")
                .font(FamiliarType.rounded(13))
                .foregroundStyle(p.attention)
        }
    }

    @ViewBuilder
    private func tripRoute(_ p: FamiliarPalette) -> some View {
        let parts = tile.headline.components(separatedBy: " to ")
        if parts.count == 2 {
            HStack(spacing: 6) {
                Text(parts[0])
                Image(systemName: "arrow.right").font(.system(size: 16, weight: .bold)).accessibilityLabel("to")
                Text(parts[1])
            }
            .font(FamiliarType.rounded(24, .semibold)).foregroundStyle(p.ink).minimumScaleFactor(0.7).lineLimit(1)
        } else {
            Text(tile.headline).font(FamiliarType.rounded(17, .semibold)).foregroundStyle(p.ink).lineLimit(3)
        }
        if let next = tile.records.first.flatMap({ FamiliarDashboard.moment($0.values["departureAt"]) }) {
            let cal = Calendar.current
            let days = cal.dateComponents([.day], from: cal.startOfDay(for: Date()), to: cal.startOfDay(for: next)).day ?? 0
            if days >= 0 {
                Text(days == 0 ? "Today" : days == 1 ? "Tomorrow" : "In \(days) days")
                    .font(FamiliarType.rounded(15, .medium)).foregroundStyle(p.ink)
            }
        }
    }
}

/// A tile's records and its tracker's latest run, read-only.
struct FamiliarTileDetailView: View {
    @ObservedObject var store: FamiliarStore
    let kind: FamiliarDashboardTile.Kind
    @Environment(\.dismiss) private var dismiss

    private var tile: FamiliarDashboardTile? { store.dashboardTiles.first { $0.kind == kind } }

    var body: some View {
        NavigationStack {
            List {
                if let tile {
                    let task = store.task(tile.taskID)
                    Section {
                        switch tile.availability {
                        case .ready:
                            Text(tile.headline).font(.headline)
                            if let detail = tile.detail { Text(detail).foregroundStyle(.secondary) }
                        case .empty(let text), .unavailable(let text):
                            Text(text).foregroundStyle(.secondary)
                        }
                        Button {
                            dismiss()
                            store.askFamiliarInChat(tile.askPrompt)
                        } label: {
                            Label("Ask Familiar about this", systemImage: "bubble.left.and.bubble.right")
                        }
                        .accessibilityIdentifier("familiar.tile.ask")
                    }
                    if !tile.records.isEmpty {
                        Section(task?.workspace?.recordLabelPlural ?? "Records") {
                            ForEach(tile.records.prefix(30)) { record in
                                DisclosureGroup {
                                    ForEach(Array(FamiliarDashboard.rows(for: record, workspace: task?.workspace).enumerated()), id: \.offset) { _, row in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(row.label).font(.caption).foregroundStyle(.secondary)
                                            Text(FamiliarLinkedText.attributed(row.value)).font(.subheadline)
                                        }
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(FamiliarDashboard.recordTitle(record, workspace: task?.workspace))
                                            .font(.subheadline.weight(.semibold))
                                        if let subtitle = FamiliarDashboard.recordSubtitle(record, workspace: task?.workspace) {
                                            Text(subtitle).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let run = task?.runs.max(by: { $0.startedAt < $1.startedAt }) {
                        Section("Latest check") {
                            Text(run.finishedAt, style: .date) + Text(" · ") + Text(run.status)
                            Text(FamiliarLinkedText.attributed(FamiliarRedaction.redact(run.summary)))
                                .font(.footnote)
                        }
                    }
                } else {
                    Text("This tile isn't available.").foregroundStyle(.secondary)
                }
            }
            .navigationTitle(tile?.title ?? "Dashboard")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
