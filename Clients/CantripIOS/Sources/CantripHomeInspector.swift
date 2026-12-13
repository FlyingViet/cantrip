import SwiftUI

/// Segments of the collapsible right Inspector pane (`Activity` | `Reasoning` | `Live` | `Spaces` | `Terminal`).
enum CantripInspectorSegment: String, CaseIterable, Identifiable {
    case activity
    case reasoning
    case live
    case spaces
    case terminal

    var id: String { rawValue }
    var title: String {
        switch self {
        case .activity: "Activity"
        case .reasoning: "Reasoning"
        case .live: "Live"
        case .spaces: "Spaces"
        case .terminal: "Terminal"
        }
    }
}

/// Real attention item surfaced in the Live Inspector, strictly derived from live remote state.
struct CantripInspectorAttentionItem: Identifiable, Equatable {
    enum Action: Equatable {
        case openTab(String)
        case openBackgroundRun(String?)
        case openHomeChat
        case retryConnection
    }

    let id: String
    let title: String
    let detail: String
    let buttonTitle: String
    let action: Action
    let isWarning: Bool
}

/// Real running item surfaced in the Live Inspector (working tabs, active background runs, active builds).
struct CantripInspectorRunningItem: Identifiable, Equatable {
    enum Action: Equatable {
        case openTab(String)
        case openBackground
        case openHomeChat
    }

    let id: String
    let title: String
    let subtitle: String
    let badge: String
    let action: Action
}

/// Derives all Live Inspector sections purely from real `CantripRemoteModel` state (no placeholder data).
enum CantripInspectorState {
    static func runningItems(
        sessions: [CantripRemoteSession],
        homeSummary: CantripRemoteSession?,
        background: CantripHomeBackgroundSnapshot?
    ) -> [CantripInspectorRunningItem] {
        var items: [CantripInspectorRunningItem] = []

        if let home = homeSummary, home.isStreaming {
            let sub = nonEmpty(home.status) ?? "Working in Cantrip Home…"
            items.append(CantripInspectorRunningItem(
                id: "home-streaming",
                title: "Cantrip Home",
                subtitle: sub,
                badge: "Working",
                action: .openHomeChat
            ))
        }

        for session in sessions where session.isStreaming {
            let sub = nonEmpty(session.status)
                ?? CantripTabRowText.detail(for: session)?.text
                ?? "Working…"
            let badge = session.queuedCount > 0 ? "\(session.queuedCount) queued" : "Working"
            items.append(CantripInspectorRunningItem(
                id: "tab-\(session.id)",
                title: session.title,
                subtitle: sub,
                badge: badge,
                action: .openTab(session.id)
            ))
        }

        if let runs = background?.runs {
            for run in runs where run.isRunning {
                let sub = nonEmpty(run.activity) ?? (nonEmpty(run.summary) ?? "Background run in progress")
                items.append(CantripInspectorRunningItem(
                    id: "run-\(run.id.uuidString)",
                    title: run.label,
                    subtitle: sub,
                    badge: run.isIncident ? "Incident" : "Scheduled",
                    action: .openBackground
                ))
            }
        }

        if let builds = background?.builds?.running {
            for build in builds {
                let sub = nonEmpty(build.step) ?? nonEmpty(build.logLine) ?? "Building on Mac"
                let action: CantripInspectorRunningItem.Action = build.tabID.map { .openTab($0) } ?? .openBackground
                items.append(CantripInspectorRunningItem(
                    id: "build-\(build.pid)",
                    title: build.title,
                    subtitle: sub,
                    badge: "Build",
                    action: action
                ))
            }
        }

        return items
    }

    static func attentionItems(
        sessions: [CantripRemoteSession],
        homeSummary: CantripRemoteSession?,
        background: CantripHomeBackgroundSnapshot?,
        errorMessage: String?
    ) -> [CantripInspectorAttentionItem] {
        var items: [CantripInspectorAttentionItem] = []

        if let error = nonEmpty(errorMessage) {
            items.append(CantripInspectorAttentionItem(
                id: "connection-error",
                title: "Connection issue",
                detail: error,
                buttonTitle: "Retry",
                action: .retryConnection,
                isWarning: true
            ))
        }

        if let home = homeSummary, (home.pendingInputCount ?? 0) > 0 {
            let detail = nonEmpty(home.pendingInputs?.first?.title)
                ?? "Cantrip Home has a request waiting for your response."
            items.append(CantripInspectorAttentionItem(
                id: "home-input",
                title: "Cantrip Home needs your input",
                detail: detail,
                buttonTitle: "Open Home chat →",
                action: .openHomeChat,
                isWarning: false
            ))
        }

        for session in sessions where (session.pendingInputCount ?? 0) > 0 {
            let count = session.pendingInputCount ?? 1
            let detail = nonEmpty(session.pendingInputs?.first?.title)
                ?? (count == 1 ? "Waiting on your approval or answer." : "\(count) requests waiting on your response.")
            items.append(CantripInspectorAttentionItem(
                id: "tab-input-\(session.id)",
                title: "\(session.title) needs your input",
                detail: detail,
                buttonTitle: "Open \(session.title) →",
                action: .openTab(session.id),
                isWarning: false
            ))
        }

        if let runs = background?.runs {
            for run in runs where run.needsInput {
                let detail = nonEmpty(run.inputs?.first?.title) ?? "Waiting for your approval or input."
                items.append(CantripInspectorAttentionItem(
                    id: "bg-input-\(run.id.uuidString)",
                    title: run.label,
                    detail: detail,
                    buttonTitle: "Review request →",
                    action: .openBackgroundRun(run.sessionID),
                    isWarning: false
                ))
            }
        }

        for session in sessions {
            guard let child = session.child,
                  child.state == .conflict || child.state == .unmerged || child.state == .failed else { continue }
            items.append(CantripInspectorAttentionItem(
                id: "child-\(session.id)",
                title: "\(session.title): \(child.statusLine.isEmpty ? child.state.rawValue.capitalized : child.statusLine)",
                detail: "Child tab of \(child.parentTitle)",
                buttonTitle: "Open tab →",
                action: .openTab(session.id),
                isWarning: true
            ))
        }

        return items
    }

    /// Pinned Spaces first; falls back to top Spaces if none are pinned yet.
    static func highlightedSpaces(from spaces: [CantripSpaceSummary]) -> (title: String, items: [CantripSpaceSummary]) {
        let pinned = spaces.filter(\.pinned)
        if !pinned.isEmpty {
            return ("PINNED SPACES", Array(pinned.prefix(6)))
        }
        return ("SPACES", Array(spaces.prefix(4)))
    }

    /// Upcoming items in chronological Next Up / Waiting order.
    static func upcomingPreview(from items: [CantripHomeUpcomingItem], limit: Int = 5) -> [CantripHomeUpcomingItem] {
        let groups = CantripHomeUpcoming.groups(items, showsAllNext: false)
        var ordered: [CantripHomeUpcomingItem] = []
        for group in groups where group.group == .next || group.group == .waiting {
            ordered.append(contentsOf: group.items)
        }
        if ordered.isEmpty {
            for group in groups where group.group == .repeating {
                ordered.append(contentsOf: group.items)
            }
        }
        return Array(ordered.prefix(limit))
    }

    /// Total count of active/attention signals for the toolbar Inspector button badge.
    static func attentionCount(
        sessions: [CantripRemoteSession],
        homeSummary: CantripRemoteSession?,
        background: CantripHomeBackgroundSnapshot?
    ) -> Int {
        let tabInputs = sessions.reduce(0) { $0 + max(0, $1.pendingInputCount ?? 0) }
        let homeInputs = max(0, homeSummary?.pendingInputCount ?? 0)
        let bgInputs = max(0, homeSummary?.backgroundInputCount ?? (background?.runs.filter(\.needsInput).count ?? 0))
        return tabInputs + homeInputs + bgInputs
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

// MARK: - Collapsible Right Inspector View

/// Concept 2 collapsible right Inspector pane (`Live` | `Spaces` | `Terminal`), shared across
/// macOS Home window, iPad, iPhone Duo unfolded, and standard iPhone sheet.
struct CantripHomeInspectorView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Binding var segment: CantripInspectorSegment
    @Binding var selectedSpaceID: String?
    var inspectedActivityMessageID: Binding<String?> = .constant(nil)
    let onOpenTab: (String) -> Void
    let onOpenHomeChat: (String?) -> Void
    let onSendToHomeChat: (String) -> Void
    let onOpenBackground: (String?) -> Void
    let onOpenTasks: () -> Void
    let onOpenSpaceFullScreen: (String) -> Void
    let onClose: () -> Void
    /// True when presented in a sheet on compact iPhone (adds a Done button in the header).
    var showsCloseButton: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @State private var showingNewSpaceSheet = false
    @State private var spaceSearch = ""

    private var runningItems: [CantripInspectorRunningItem] {
        CantripInspectorState.runningItems(
            sessions: remote.sessions,
            homeSummary: remote.currentHomeSummary,
            background: remote.homeBackground
        )
    }

    private var attentionItems: [CantripInspectorAttentionItem] {
        CantripInspectorState.attentionItems(
            sessions: remote.sessions,
            homeSummary: remote.currentHomeSummary,
            background: remote.homeBackground,
            errorMessage: remote.errorMessage
        )
    }

    private var upcomingItems: [CantripHomeUpcomingItem] {
        CantripInspectorState.upcomingPreview(from: remote.homeUpcoming)
    }

    var body: some View {
        VStack(spacing: 0) {
            segmentBar
            Divider().overlay(CantripHomeTheme.hairline)
            Group {
                switch segment {
                case .activity:
                    CantripActivityInspectorSegmentView(
                        remote: remote,
                        selectedMessageID: inspectedActivityMessageID,
                        onOpenTab: onOpenTab
                    )
                case .reasoning:
                    CantripReasoningInspectorSegmentView(
                        remote: remote,
                        selectedMessageID: inspectedActivityMessageID
                    )
                case .live:
                    liveBody
                case .spaces:
                    spacesBody
                case .terminal:
                    CantripInspectorTerminalView(remote: remote, session: remote.selectedSession)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(CantripHomeTheme.inspectorBackground(for: colorScheme))
        .onAppear {
            remote.setHomeInspectorShown(true)
        }
        .onDisappear {
            remote.setHomeInspectorShown(false)
        }
        .onChange(of: remote.selectedServerID) { _, _ in
            selectedSpaceID = nil
            Task { await remote.refreshInspectorData() }
        }
        .sheet(isPresented: $showingNewSpaceSheet) {
            CantripNewSpaceSheet { description in
                showingNewSpaceSheet = false
                onSendToHomeChat(CantripSpaceKit.createPrompt(description: description))
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Inspector")
        .accessibilityIdentifier("home.inspector")
    }

    private var segmentBar: some View {
        HStack(spacing: 8) {
            ViewThatFits(in: .horizontal) {
                segmentPills(equalWidth: true)
                ScrollViewReader { proxy in
                    let hasLeadingOverflow = segment != CantripInspectorSegment.allCases.first
                    let hasTrailingOverflow = segment != CantripInspectorSegment.allCases.last
                    ScrollView(.horizontal, showsIndicators: false) {
                        segmentPills(equalWidth: false)
                            .padding(.trailing, hasTrailingOverflow ? 16 : 0)
                    }
                    .mask(
                        HStack(spacing: 0) {
                            if hasLeadingOverflow {
                                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 18)
                            }
                            Color.black
                            if hasTrailingOverflow {
                                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 22)
                            }
                        }
                    )
                    .onAppear { proxy.scrollTo(segment, anchor: .center) }
                    .onChange(of: segment) { _, next in
                        withAnimation(.easeOut(duration: 0.16)) { proxy.scrollTo(next, anchor: .center) }
                    }
                }
            }
            .padding(3)
            .background(colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            if showsCloseButton {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                        .background(colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.07), in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Inspector")
                .accessibilityIdentifier("inspector.close")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 50)
    }

    @ViewBuilder
    private func segmentPills(equalWidth: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(CantripInspectorSegment.allCases) { item in
                let active = segment == item
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        segment = item
                    }
                } label: {
                    HStack(spacing: 3) {
                        if item == .activity, remote.selectedSession?.isStreaming == true {
                            Circle()
                                .fill(CantripHomeTheme.workingAmber)
                                .frame(width: 5, height: 5)
                        }
                        Text(item.title)
                            .font(.caption.weight(active ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize()
                        if item == .terminal, remote.selectedSession?.terminalBusy == true {
                            Circle()
                                .fill(CantripHomeTheme.workingAmber)
                                .frame(width: 5, height: 5)
                        }
                    }
                    .foregroundStyle(active ? (colorScheme == .dark ? Color.white : Color.primary) : Color.primary.opacity(0.65))
                    .padding(.horizontal, equalWidth ? 5 : 6)
                    .padding(.vertical, 6)
                    .frame(maxWidth: equalWidth ? .infinity : nil)
                    .background(
                        active ? CantripHomeTheme.elevatedSurface(for: colorScheme) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .shadow(color: active ? .black.opacity(colorScheme == .dark ? 0.28 : 0.10) : .clear, radius: 2, y: 1)
                    #if !os(macOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #endif
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .id(item)
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityIdentifier("inspector.segment.\(item.rawValue)")
            }
        }
    }

    // MARK: Live Segment

    private var liveBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                runningSection
                if !attentionItems.isEmpty {
                    attentionSection
                }
                CantripDecisionQueueSectionView(remote: remote, style: .inspector, sourceLabel: "Home Window")
                CantripGoalsSectionView(remote: remote, style: .inspector)
                CantripLeasesSectionView(remote: remote, style: .inspector)
                CantripTriggersSectionView(remote: remote, compact: false)
                CantripEfficiencySummaryCard(remote: remote)
                pinnedSpacesSection
                upcomingSection
            }
            .padding(14)
        }
        .refreshable {
            await remote.refreshInspectorData(force: true)
        }
        .accessibilityIdentifier("inspector.live")
    }

    private var runningSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("RUNNING NOW")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                Spacer()
                if !runningItems.isEmpty {
                    Text("\(runningItems.count) ACTIVE")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                }
            }

            if runningItems.isEmpty {
                HStack(spacing: 8) {
                    Circle()
                        .fill(remote.isConnected ? CantripHomeTheme.connectedGreen : CantripHomeTheme.idleDot)
                        .frame(width: 7, height: 7)
                    Text(remote.isConnected ? "All quiet — no active runs" : remote.connectionLabel)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                )
            } else {
                VStack(spacing: 8) {
                    ForEach(runningItems) { item in
                        Button {
                            handleRunningAction(item.action)
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 7) {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(CantripHomeTheme.workingAmber)
                                    Text(item.title)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    Text(item.badge)
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(CantripHomeTheme.workingAmber)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(CantripHomeTheme.workingAmber.opacity(0.14), in: Capsule())
                                }
                                Text(item.subtitle)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var attentionSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("NEEDS ATTENTION")
                .font(.system(size: 11, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(.secondary)

            VStack(spacing: 8) {
                ForEach(attentionItems) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(item.detail)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            handleAttentionAction(item.action)
                        } label: {
                            Text(item.buttonTitle)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(item.isWarning ? CantripHomeTheme.workingAmber : Color(red: 0.576, green: 0.773, blue: 0.992))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    (item.isWarning ? CantripHomeTheme.workingAmber : CantripHomeTheme.accentBlue).opacity(0.18),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 2)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        LinearGradient(
                            colors: item.isWarning
                                ? [CantripHomeTheme.workingAmber.opacity(0.12), CantripHomeTheme.workingAmber.opacity(0.05)]
                                : [CantripHomeTheme.accentBlue.opacity(0.12), Color.indigo.opacity(0.07)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(
                                (item.isWarning ? CantripHomeTheme.workingAmber : CantripHomeTheme.accentSky).opacity(0.24),
                                lineWidth: 1
                            )
                    )
                }
            }
        }
    }

    private var pinnedSpacesSection: some View {
        let resolved = CantripInspectorState.highlightedSpaces(from: remote.homeSpaces)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(resolved.title)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                Spacer()
                if !remote.homeSpaces.isEmpty {
                    Text("\(remote.homeSpaces.count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if resolved.items.isEmpty {
                Button {
                    showingNewSpaceSheet = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .foregroundStyle(CantripHomeTheme.accentSky)
                        Text(remote.isLoadingHomeSpaces ? "Loading Spaces…" : "Create an interactive Space")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(resolved.items) { space in
                        inspectorSpaceTile(space)
                    }
                }
            }
        }
    }

    private func inspectorSpaceTile(_ space: CantripSpaceSummary) -> some View {
        let accent = Color(cantripSpaceHex: space.accent) ?? CantripHomeTheme.accentSky
        return Button {
            #if os(iOS)
            guard CantripSwipeTaps.allowsTap() else { return }
            #endif
            selectedSpaceID = space.id
            withAnimation(.easeOut(duration: 0.14)) {
                segment = .spaces
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: space.symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(accent)
                    .frame(width: 26, height: 26)
                    .background(accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(space.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let detail = space.detailLine {
                        Text(detail)
                            .font(.system(size: 10.8))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 74, alignment: .topLeading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("inspector.space.\(space.id)")
    }

    private var upcomingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("NEXT UP")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.5)
                    .foregroundStyle(.secondary)
                Spacer()
                if !upcomingItems.isEmpty {
                    Button("View all") { onOpenTasks() }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                        .buttonStyle(.plain)
                }
            }

            if upcomingItems.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "calendar")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Nothing scheduled")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                )
            } else {
                VStack(spacing: 6) {
                    ForEach(upcomingItems) { item in
                        Button {
                            if let tabID = item.ownerTabID, remote.sessions.contains(where: { $0.id == tabID }) {
                                onOpenTab(tabID)
                            } else {
                                onOpenTasks()
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(item.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 6)
                                Text(item.nextRunAt.map { CantripHomeUpcoming.timeLabel($0) } ?? item.schedule)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.055), lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    // MARK: Spaces Segment

    @ViewBuilder private var spacesBody: some View {
        let openSpace = selectedSpaceID.flatMap { id in
            remote.homeSpaces.first(where: { $0.id == id })
        }
        ZStack {
            inspectorSpacesList
                .allowsHitTesting(openSpace == nil)
                .accessibilityHidden(openSpace != nil)

            if let space = openSpace {
                inspectorSpaceDetail(space)
                    #if os(iOS)
                    .cantripSpaceSwipeBack {
                        var instant = Transaction(animation: nil)
                        instant.disablesAnimations = true
                        withTransaction(instant) {
                            selectedSpaceID = nil
                        }
                    }
                    #endif
                    .zIndex(20)
            }
        }
    }

    private func inspectorSpaceDetail(_ space: CantripSpaceSummary) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    selectedSpaceID = nil
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                        Text("Spaces")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(CantripHomeTheme.accentSky)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("inspector.space.back")

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    Image(systemName: space.symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(cantripSpaceHex: space.accent) ?? CantripHomeTheme.accentSky)
                    Text(space.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button {
                    onOpenSpaceFullScreen(space.id)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Open Space full width")
                .accessibilityLabel("Open Space full width")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.02))
            Divider().overlay(CantripHomeTheme.hairline)

            CantripSpaceRunnerScreen(
                remote: remote,
                spaceID: space.id,
                initialSummary: space,
                openChat: onOpenHomeChat,
                sendToChat: onSendToHomeChat,
                embeddedInInspector: true
            )
            .id(space.id)
        }
        .background(CantripHomeTheme.inspectorBackground)
    }

    private var inspectorSpacesList: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Search Spaces", text: $spaceSearch)
                            .textFieldStyle(.plain)
                            .font(.callout)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Button {
                        showingNewSpaceSheet = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(CantripHomeTheme.accentBlue, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("New Space")
                    .accessibilityLabel("New Space")
                }

                let filtered = filteredSpaces
                if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(remote.homeSpaces.isEmpty ? "No Spaces yet" : "No matching Spaces")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 36)
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        ForEach(filtered) { space in
                            inspectorSpaceTile(space)
                        }
                    }
                }
            }
            .padding(14)
        }
        .accessibilityIdentifier("inspector.spaces")
    }

    private var filteredSpaces: [CantripSpaceSummary] {
        let q = spaceSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return remote.homeSpaces }
        return remote.homeSpaces.filter {
            $0.name.lowercased().contains(q) || ($0.subtitle?.lowercased().contains(q) ?? false)
        }
    }

    // MARK: Actions

    private func handleRunningAction(_ action: CantripInspectorRunningItem.Action) {
        switch action {
        case .openTab(let id): onOpenTab(id)
        case .openBackground: onOpenBackground(nil)
        case .openHomeChat: onOpenHomeChat(nil)
        }
    }

    private func handleAttentionAction(_ action: CantripInspectorAttentionItem.Action) {
        switch action {
        case .openTab(let id): onOpenTab(id)
        case .openBackgroundRun(let sessionID): onOpenBackground(sessionID)
        case .openHomeChat: onOpenHomeChat(nil)
        case .retryConnection: Task { await remote.refreshNow() }
        }
    }
}

// MARK: - Shared Inspector Terminal Segment

/// Cross-platform interactive Terminal embedded inside the right Inspector pane (backed by
/// `CantripTerminalModel`), so terminal work sits side-by-side without crushing chat height.
struct CantripInspectorTerminalView: View {
    @ObservedObject var remote: CantripRemoteModel
    let session: CantripRemoteSession?

    @StateObject private var terminal = CantripTerminalModel()
    @State private var command = ""
    @State private var history = CantripTerminalHistory()
    @FocusState private var promptFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(CantripHomeTheme.hairline)
            output
            Divider().overlay(CantripHomeTheme.hairline)
            promptBar
        }
        .onAppear { start() }
        .onChange(of: session?.id) { _, _ in
            command = ""
            history.reset()
            start()
        }
        .onChange(of: remote.isConfigured) { _, _ in start() }
        .onDisappear { terminal.stop() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector.terminal")
    }

    private func start() {
        guard let session, session.supportsTerminal == true else {
            terminal.stop()
            return
        }
        terminal.start(remote: remote, sessionID: session.id)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "apple.terminal")
                .font(.caption.weight(.semibold))
                .foregroundStyle(CantripHomeTheme.accentSky)
            Text(displayWorkdir)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Group {
                if terminal.isBusy {
                    ProgressView().controlSize(.mini)
                    Button {
                        Task { await terminal.interrupt() }
                    } label: {
                        Image(systemName: "stop.circle")
                    }
                    .help("Interrupt (Control-C)")
                    .accessibilityLabel("Interrupt")
                }
                Button {
                    Task { await terminal.clear() }
                } label: {
                    Image(systemName: "eraser")
                }
                .help("Clear terminal")
                .accessibilityLabel("Clear terminal")
                Button {
                    Task { await terminal.restart() }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .help("Restart shell")
                .accessibilityLabel("Restart shell")
            }
            .buttonStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .disabled(!terminal.isLoaded || terminal.isSending)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var displayWorkdir: String {
        let raw = terminal.workdir.isEmpty ? (session?.workdir ?? "") : terminal.workdir
        guard !raw.isEmpty else { return "Shell" }
        return (raw as NSString).abbreviatingWithTildeInPath
    }

    private var output: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let notice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(
                                terminal.errorMessage == nil && session?.supportsTerminal == true
                                    ? Color.secondary : Color.orange
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.bottom, 8)
                    }
                    if !terminal.buffer.output.isEmpty {
                        Text(terminal.buffer.output)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(Color.primary.opacity(0.9))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear.frame(height: 1).id("inspector.terminal.end")
                }
                .padding(12)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: terminal.buffer.end) { _, _ in
                proxy.scrollTo("inspector.terminal.end", anchor: .bottom)
            }
            .onChange(of: terminal.buffer.epoch) { _, _ in
                proxy.scrollTo("inspector.terminal.end", anchor: .bottom)
            }
        }
        .background(Color.black.opacity(0.22))
    }

    private var notice: String? {
        guard let session else { return "Open Home or a project tab to use its persistent shell." }
        if session.supportsTerminal == false { return "Shell commands and tools are disabled in Private Local." }
        if session.supportsTerminal == nil { return CantripTerminalModel.unsupported }
        if let error = terminal.errorMessage { return error }
        if !terminal.isLoaded { return "Connecting to this tab's shell…" }
        if terminal.buffer.output.isEmpty {
            return "Persistent shell for \(session.title). Agent commands appear here too."
        }
        return nil
    }

    private var promptBar: some View {
        HStack(spacing: 6) {
            Text("$")
                .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                .foregroundStyle(CantripHomeTheme.accentSky)
            TextField(terminal.isRunning ? "input…" : "Run command…", text: $command)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5, design: .monospaced))
                .focused($promptFocused)
                .disabled(session?.supportsTerminal != true || !terminal.isLoaded)
                .onSubmit(submit)
                #if os(macOS)
                .onKeyPress(phases: [.down, .repeat]) { press in
                    if press.key == .upArrow || press.key == .downArrow {
                        if let line = history.step(backward: press.key == .upArrow,
                                                   history: terminal.history, current: command) {
                            command = line
                        }
                        return .handled
                    }
                    if press.key == KeyEquivalent("c"), press.modifiers.contains(.control) {
                        if terminal.isBusy {
                            Task { await terminal.interrupt() }
                        } else {
                            command = ""
                            history.reset()
                        }
                        return .handled
                    }
                    return .ignored
                }
                #endif
                .accessibilityIdentifier("inspector.terminal.command")
            Button(action: submit) {
                Image(systemName: "return")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(command.trimmingCharacters(in: .whitespaces).isEmpty ? .secondary : CantripHomeTheme.accentSky)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session?.supportsTerminal != true || !terminal.isLoaded || command.trimmingCharacters(in: .whitespaces).isEmpty)
            .accessibilityLabel("Run command")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func submit() {
        let line = command
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        command = ""
        history.reset()
        Task {
            if !(await terminal.run(line)) { command = line }
            promptFocused = true
        }
    }
}
