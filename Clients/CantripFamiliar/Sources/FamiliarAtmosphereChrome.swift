import SwiftUI

// MARK: - Atmosphere Navigation Chrome (Floating Pill Dock + Unfolded Duo Bar + 60/40 Right Pane)

/// Floating frosted pill dock for folded iPhone / compact iPhone (`Home · Team · Spaces · Connect`).
struct FamiliarFloatingPillDock: View {
    @Binding var selectedTab: FamiliarTab
    var livePulseCount: Int = 0
    var activeTeamCount: Int = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 4) {
            ForEach(FamiliarTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        selectedTab = tab
                    }
                } label: {
                    VStack(spacing: 3) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 15, weight: isSelected ? .bold : .medium))
                            if tab == .home && livePulseCount > 0 && !isSelected {
                                Circle()
                                    .fill(FamiliarAtmosphereTheme.amber(colorScheme))
                                    .frame(width: 6, height: 6)
                                    .offset(x: 4, y: -2)
                            } else if tab == .team && activeTeamCount > 0 && !isSelected {
                                Circle()
                                    .fill(FamiliarAtmosphereTheme.emerald(colorScheme))
                                    .frame(width: 6, height: 6)
                                    .offset(x: 4, y: -2)
                            }
                        }
                        Text(tab.title)
                            .font(.system(size: 10.5, weight: isSelected ? .bold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .minimumScaleFactor(0.85)
                    }
                    .foregroundStyle(
                        isSelected
                            ? FamiliarAtmosphereTheme.pillActiveText(colorScheme)
                            : FamiliarAtmosphereTheme.secondaryText(colorScheme)
                    )
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(isSelected ? FamiliarAtmosphereTheme.pillActiveFill(colorScheme) : .clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityIdentifier("familiar.dock.\(tab.rawValue)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            Capsule()
                .fill(FamiliarAtmosphereTheme.glassDock(colorScheme))
        )
        .overlay(
            Capsule()
                .strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 16, y: 6)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.floatingDock")
    }
}

/// Unfolded iPhone Duo Atmosphere Top Bar:
/// Left: Familiar Luma Fox + active title/clock; Center: horizontal glass pill switcher
/// (`Home · Team · Spaces · Connect`); Right: pinned Space pill + Voice + Settings (camera-clear).
struct FamiliarUnfoldedAtmosphereBar: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isSidebarOpen: Bool
    let showsInlineClockAndBattery: Bool
    let barWidth: CGFloat
    let onToggleNavigation: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var pinnedSpaceName: String? {
        if case .space(let id) = store.duoRightPane {
            return store.spaces.first(where: { $0.id == id })?.name
        }
        if case .canvas(let canvas) = store.duoRightPane {
            return canvas.title
        }
        if case .sharedContext(let ctx) = store.duoRightPane {
            return ctx.title
        }
        return store.pinnedSpaces.first?.name
    }

    private var isRightPaneOpen: Bool { store.duoRightPane != nil }

    private var subtitleText: String {
        if store.selectedTab == .team,
           let room = remote.familiarTeamRooms.first(where: { $0.id == store.selectedTeamRoomID }) ?? remote.familiarTeamRooms.first {
            return room.name
        }
        if let agentID = store.activeAgentID,
           let agent = remote.agents.first(where: { $0.id == agentID }) {
            return agent.name
        }
        let toolCount = remote.familiarConnect?.servers.filter(\.enabled).count ?? 0
        if toolCount > 0 { return "Ready across \(toolCount) tools" }
        return remote.isConnected ? "Connected" : "Offline"
    }

    var body: some View {
        HStack(spacing: 10) {
            leftIdentity
            Spacer(minLength: 8)
            centerPillBar
            Spacer(minLength: 8)
            rightActions
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Familiar Atmosphere top bar")
        .accessibilityIdentifier("familiar.top.bar")
    }

    private var leftIdentity: some View {
        HStack(spacing: 8) {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                onToggleNavigation()
            } label: {
                FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 30, presence: remote.selectedSession?.isStreaming == true ? .speaking : .neutral)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSidebarOpen ? "Hide Navigation" : "Show Navigation")
            .accessibilityIdentifier("familiar.duo.sidebar")

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Familiar")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    if showsInlineClockAndBattery && barWidth >= 660 {
                        FamiliarClockAndBattery()
                            .scaleEffect(0.88, anchor: .leading)
                    }
                }
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    .lineLimit(1)
            }
        }
    }

    private var centerPillBar: some View {
        HStack(spacing: 3) {
            ForEach(FamiliarTab.allCases) { tab in
                let selected = store.selectedTab == tab
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        store.selectedTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: selected ? .bold : .medium))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(
                        selected
                            ? FamiliarAtmosphereTheme.pillActiveText(colorScheme)
                            : FamiliarAtmosphereTheme.secondaryText(colorScheme)
                    )
                    .padding(.horizontal, barWidth >= 820 ? 12 : 9)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(selected ? FamiliarAtmosphereTheme.pillActiveFill(colorScheme) : .clear)
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.topPill.\(tab.rawValue)")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
        .layoutPriority(2)
        .padding(3)
        .background(Capsule().fill(FamiliarAtmosphereTheme.glassDock(colorScheme)))
        .overlay(Capsule().strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1))
    }

    private var rightActions: some View {
        HStack(spacing: 6) {
            if let pinnedName = pinnedSpaceName, barWidth >= 680 {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        if isRightPaneOpen {
                            store.closeDuoRightPane()
                        } else if let first = store.pinnedSpaces.first ?? store.spaces.first {
                            store.openSpaceBesideChat(id: first.id)
                        }
                    }
                } label: {
                    let shortTitle = pinnedName.count > 12 ? String(pinnedName.prefix(11)) + "…" : pinnedName
                    HStack(spacing: 5) {
                        Circle()
                            .fill(isRightPaneOpen ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.mutedText(colorScheme))
                            .frame(width: 6, height: 6)
                        Text(isRightPaneOpen ? "Pinned · \(shortTitle)" : "Split")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isRightPaneOpen ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.secondaryText(colorScheme))
                            .lineLimit(1)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(
                            isRightPaneOpen
                                ? FamiliarAtmosphereTheme.emerald(colorScheme).opacity(0.15)
                                : FamiliarAtmosphereTheme.glassCard(colorScheme)
                        )
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            isRightPaneOpen
                                ? FamiliarAtmosphereTheme.emerald(colorScheme).opacity(0.35)
                                : FamiliarAtmosphereTheme.glassBorder(colorScheme),
                            lineWidth: 1
                        )
                    )
                }
                .buttonStyle(.plain)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("familiar.duo.splitToggle")
            }

            HStack(spacing: 0) {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(remote.isConfigured ? FamiliarAtmosphereTheme.primaryText(colorScheme) : FamiliarAtmosphereTheme.mutedText(colorScheme))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Start live voice mode")
                .accessibilityIdentifier("familiar.duo.voice")

                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("familiar.duo.settings")
            }
            .frame(height: 36)
            .background(Capsule().fill(FamiliarAtmosphereTheme.glassDock(colorScheme)))
            .overlay(Capsule().strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1))
        }
    }
}

/// Unfolded iPhone Duo 40% Right Split Pane hosting a Live Space, Pinned Inline Canvas,
/// or Shared Agent Context inspector beside Home or Team chat.
struct FamiliarDuoRightPaneView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let content: FamiliarRightPaneContent
    @Environment(\.colorScheme) private var colorScheme

    @State private var showingSpaceEdit = false
    @State private var showingSpaceDelete = false

    var body: some View {
        VStack(spacing: 0) {
            switch content {
            case .space(let spaceID):
                spacePane(spaceID: spaceID)
            case .canvas(let canvas):
                canvasPane(canvas: canvas)
            case .sharedContext(let context):
                sharedContextPane(context: context)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .familiarGlassCard(cornerRadius: 20, elevated: false)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.duo.rightPane")
    }

    private func spacePane(spaceID: String) -> some View {
        let space = store.spaces.first(where: { $0.id == spaceID })
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: space?.symbol ?? "square.grid.2x2")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.hexColor(space?.accent))
                VStack(alignment: .leading, spacing: 1) {
                    Text(space?.name ?? "Live Space")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        .lineLimit(1)
                    Text("Live Space · 40% Split")
                        .font(.caption2)
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                }
                Spacer(minLength: 4)

                // Quick Space switcher pills
                if store.pinnedSpaces.count > 1 {
                    Menu {
                        ForEach(store.pinnedSpaces) { candidate in
                            Button(candidate.name) {
                                store.openSpaceBesideChat(id: candidate.id)
                            }
                        }
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                            .frame(width: 30, height: 30)
                            .background(Color.white.opacity(0.08), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    store.openSpace(id: spaceID)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand Space full screen")

                Button {
                    store.closeDuoRightPane()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.08), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close split pane")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))

            FamiliarSpaceRunnerView(
                store: store,
                remote: remote,
                spaceID: spaceID,
                showingEditSheet: $showingSpaceEdit,
                showingDeleteConfirm: $showingSpaceDelete,
                headerTrailingClearance: 0
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func canvasPane(canvas: CantripInlineCanvas) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(canvas.title, systemImage: canvas.icon.isEmpty ? "sparkles" : canvas.icon)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    Spacer()
                    Button { store.closeDuoRightPane() } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                            .frame(width: 30, height: 30)
                            .background(Color.white.opacity(0.08), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                FamiliarInlineCanvasBubble(
                    canvas: canvas,
                    canPinToPane: false,
                    onSaveAsSpace: { c in await store.saveCanvasAsSpace(c) }
                )
            }
            .padding(12)
        }
    }

    private func sharedContextPane(context: FamiliarSharedContextModel) -> some View {
        VStack(spacing: 0) {
            FamiliarSharedContextInspectorView(context: context) {
                store.closeDuoRightPane()
            }
            if let connect = remote.familiarConnect, !connect.servers.isEmpty {
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                VStack(alignment: .leading, spacing: 8) {
                    Text("ACTIVE CONNECTIONS")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(connect.servers.filter(\.enabled).prefix(6)) { server in
                                HStack(spacing: 4) {
                                    Circle()
                                        .fill(FamiliarAtmosphereTheme.toneColor(server.health))
                                        .frame(width: 6, height: 6)
                                    Text(server.displayName)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(FamiliarAtmosphereTheme.toneColor(server.health).opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }
                .padding(12)
            }
        }
    }
}
