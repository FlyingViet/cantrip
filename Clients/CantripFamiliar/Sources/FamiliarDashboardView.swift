import SwiftUI

/// The life dashboard: tiles from Home's tracker records, then Home's live views (calendar,
/// homelab, project status) whose values Cantrip reads from read-only tools itself.
struct FamiliarDashboardSection: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    var columns: Int = 2
    @State private var openedView: CantripHomeViewSummary?

    static let liveViewsPrompt = """
    Add a live view to my Familiar dashboard named "Familiar status" with my calendar for today and \
    tomorrow (personal calendar_events), homelab health (homelab_ops_status) and CrazyGame progress \
    (crazygame_status), refreshed every 15 minutes, with a Refresh button.
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = store.dashboardError, store.dashboardTasks == nil {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
            // Today spans the width (its headline is the longest); the four trackers share the grid.
            ForEach(store.dashboardTiles.filter { $0.kind == .today }) { tile in tileView(tile) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: max(1, columns)), spacing: 10) {
                ForEach(store.dashboardTiles.filter { $0.kind != .today }) { tile in tileView(tile) }
            }
            liveViews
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
    private var liveViews: some View {
        Text("Live from your Mac")
            .font(.headline)
            .padding(.top, 6)
            .accessibilityAddTraits(.isHeader)
        if remote.homeViews.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(remote.homeViewsError ?? "No live views yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    store.askFamiliarInChat(Self.liveViewsPrompt)
                } label: {
                    Label("Ask Familiar to add calendar, homelab and CrazyGame", systemImage: "plus.bubble")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("familiar.dashboard.addViews")
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            // One column fewer than the tiles, so view titles stay readable.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: max(1, columns - 1)), spacing: 10) {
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

struct FamiliarDashboardTileView: View {
    let tile: FamiliarDashboardTile
    let onOpen: () -> Void
    let onAsk: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var toneColor: Color {
        switch tile.tone {
        case .calm: return FamiliarAtmosphereTheme.sky(colorScheme)
        case .attention: return FamiliarAtmosphereTheme.amber(colorScheme)
        case .urgent: return .red
        }
    }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: tile.symbol)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(toneColor)
                    Text(tile.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if tile.tone != .calm, case .ready = tile.availability {
                        Circle().fill(toneColor).frame(width: 8, height: 8).accessibilityHidden(true)
                    }
                }
                switch tile.availability {
                case .ready:
                    Text(tile.headline)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                    if let detail = tile.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                case .empty(let text):
                    Text(text).font(.subheadline).foregroundStyle(.secondary)
                case .unavailable(let text):
                    Label(text, systemImage: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
                if let at = tile.lastRunAt {
                    Text("Checked \(at.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
            .padding(12)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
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
