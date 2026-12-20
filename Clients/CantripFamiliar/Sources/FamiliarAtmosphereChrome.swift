import SwiftUI

struct FamiliarCompanionAvatar: View {
    let agent: CantripSpecialistAgent?
    let size: CGFloat

    var body: some View {
        let spec = FamiliarMascotSpec.resolve(mascotID: agent?.mascotID, agentName: agent?.name, accentHex: agent?.accent)
        FamiliarMascotAvatar(mascotID: spec.id, accentHex: spec.accentHex, size: size)
            .accessibilityHidden(true)
    }
}

/// Shared by the system-safe phone header and the camera-safe Duo band.
struct FamiliarTopBar: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let isUnfolded: Bool
    let isSidebarOpen: Bool
    let showsInlineClockAndBattery: Bool
    let canSplit: Bool
    let onToggleNavigation: () -> Void

    private var agent: CantripSpecialistAgent? {
        guard store.selectedTab == .home, let id = store.activeAgentID else { return nil }
        return remote.agents.first { $0.id == id }
    }

    private var backToChat: Bool { store.selectedTab != .home && store.selectedTab != .island && !isSidebarOpen }
    private var backToIsland: Bool {
        (store.selectedTab == .home && store.chatOpenedFromIsland)
            || (store.selectedTab == .team && store.teamOpenedFromIsland)
    }

    var body: some View {
        HStack(spacing: 6) {
            if backToIsland {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.returnToIsland()
                } label: {
                    Label("Island", systemImage: "chevron.backward")
                        .labelStyle(.titleAndIcon)
                        .font(.body.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Back to island")
                .accessibilityIdentifier("familiar.back.island")
            } else {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    if backToChat { store.selectedTab = .home }
                    else { onToggleNavigation() }
                } label: {
                    Image(systemName: backToChat ? "chevron.backward" : (isUnfolded ? "sidebar.left" : "line.3.horizontal"))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(backToChat ? "Back to chat" : (isSidebarOpen ? "Hide navigation" : "Show navigation"))
                .accessibilityIdentifier(backToChat ? "familiar.back" : (isUnfolded ? "familiar.duo.sidebar" : "familiar.menu"))
            }

            if showsInlineClockAndBattery {
                FamiliarClockAndBattery()
                    .padding(.trailing, 6)
            }

            if store.selectedTab == .home {
                Menu {
                    Button("Familiar", systemImage: store.activeAgentID == nil ? "checkmark" : "bubble.left") {
                        store.selectAgent(nil)
                    }
                    ForEach(remote.agents.filter { !$0.canAccessCodingProjects }) { bot in
                        Button(bot.name, systemImage: bot.id == store.activeAgentID ? "checkmark" : bot.icon) {
                            store.selectAgent(bot.id)
                        }
                        .accessibilityIdentifier("familiar.bot.\(bot.id)")
                    }
                    Divider()
                    Button("New bot", systemImage: "plus") { store.showingBotCreator = true }
                        .accessibilityIdentifier("familiar.bot.new")
                } label: {
                    HStack(spacing: 6) {
                        FamiliarCompanionAvatar(agent: agent, size: 26)
                        Text(agent?.name ?? "Familiar")
                            .font(.headline)
                            .lineLimit(showsInlineClockAndBattery ? 1 : 2)
                        Image(systemName: "chevron.down").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Switch bot, \(agent?.name ?? "Familiar")")
                .accessibilityIdentifier("familiar.bot.switch")
            } else if store.selectedTab != .island {
                Text(store.selectedTab.title)
                    .font(.headline)
                    .lineLimit(showsInlineClockAndBattery ? 1 : 2)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer(minLength: 0)
            Menu {
                if let agent, agent.isFamiliarBot == true {
                    Button("Bot settings", systemImage: "slider.horizontal.3") { store.botControls = agent }
                        .accessibilityIdentifier("familiar.bot.controls")
                    Button("Team rooms", systemImage: "person.2") { store.selectedTab = .team }
                } else if let agent {
                    Button("Edit profile", systemImage: "slider.horizontal.3") { store.editingAgent = agent }
                } else if store.selectedTab == .home, remote.supportsSpecialistAgents || !remote.agents.isEmpty {
                    Button("Shared rule library", systemImage: "book.closed") { store.showingRuleLibrary = true }
                }
                Button("Voice chat", systemImage: "waveform") { store.showingVoiceMode = true }
                    .disabled(!remote.isConfigured)
                Button("New Space", systemImage: "plus.square") { store.showingNewSpaceSheet = true }
                if canSplit {
                    if store.duoRightPane != nil {
                        Button("Close side pane", systemImage: "rectangle") { store.closeDuoRightPane() }
                    } else if let first = store.pinnedSpaces.first ?? store.spaces.first {
                        Button("Open \(first.name) beside chat", systemImage: "rectangle.split.2x1") {
                            store.selectedTab = .home
                            store.openSpaceBesideChat(id: first.id)
                        }
                    }
                }
                Divider()
                Button("Settings", systemImage: "gearshape") { store.showingSettings = true }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More actions")
            .accessibilityIdentifier("familiar.more")
        }
        .font(.body.weight(.medium))
        .dynamicTypeSize(...(showsInlineClockAndBattery ? DynamicTypeSize.xxxLarge : .accessibility5))
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.top.bar")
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
