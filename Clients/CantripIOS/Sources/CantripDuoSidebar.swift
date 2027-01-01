import SwiftUI

/// The app's one left menu, modelled on the Mac Home window's sidebar: Pip and Cantrip Home, Home's sections,
/// Background jobs, and project tabs (Active/Busy/Pinned surfaced above auto-collapsed Idle tabs),
/// with the connection at the bottom. Slash commands stay in the composer's `/` autocomplete list.
/// It sits beside the chat on the unfolded iPhone Duo (or over it, upright), and is the tab drawer's
/// panel (iPhone, folded Duo, unfolded Duo with the sidebar put away) and iPad's sidebar column.
/// Header and footer stay put; everything between them scrolls inside it, so the keyboard shortens
/// the list instead of hiding it.
struct CantripDuoSidebar: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.cantripDuoSidebarKeyboardOverlap) private var keyboardOverlap
    @ObservedObject var model: CantripRemoteModel
    @ObservedObject var slashCommands: BackendSlashCommandStore
    /// Home (rather than a project tab) is showing, on `homeSection`.
    let isHomeShown: Bool
    let homeSection: CantripHomeSection
    /// Retained for source compatibility with callers; Skills are no longer listed in the sidebar.
    var showsSkills: Bool = false
    /// Retained for source compatibility with callers; composer handles `/` autocomplete directly.
    var slashToken: String? = nil
    var highlighted: Int? = nil
    var canOpenModelSettings: Bool = false
    let backgroundStatus: CantripDuoSidebarBackground?
    let isListening: Bool
    let isSpeaking: Bool
    let onSelectSection: (CantripHomeSection) -> Void
    let onSelectTab: (String) -> Void
    var onSelectAgent: ((String) -> Void)? = nil
    var onEditAgent: ((CantripSpecialistAgent) -> Void)? = nil
    var onOpenRuleLibrary: (() -> Void)? = nil
    var onNewAgent: (() -> Void)? = nil
    let onCreateTab: () -> Void
    let onRename: (CantripRemoteSession) -> Void
    let onClose: (String) -> Void
    let onOpenBackground: () -> Void
    let onCustomizeMascot: () -> Void
    var onChoose: (BackendCommandMatch) -> Void = { _ in }
    var placement: CantripLeftMenuPlacement = .beside
    /// Over a dimmed chat (the drawer): VoiceOver starts at the header.
    var isModal = false
    /// Settings from the footer, where the screen has no other Settings button (iPhone, iPad); nil hides it.
    var onOpenSettings: (() -> Void)? = nil
    /// Opens Settings directly on the Macs page (from the multi-server selector popover).
    var onManageHosts: (() -> Void)? = nil
    /// Local pill action in the footer (opens Private Local tab or Local/Models settings).
    var onSelectLocal: (() -> Void)? = nil
    /// Highlights the Local pill when a Private Local session is open.
    var isLocalActive: Bool = false

    @AppStorage(CantripMascotOutfit.storageKey) private var outfit: CantripMascotOutfit = .starryPlush
    @AppStorage(CantripMascotName.storageKey) private var mascotName = ""
    @AppStorage("cantrip.duoSidebar.tabsExpanded") private var tabsExpanded = true
    @ObservedObject private var collapse = CantripTabSectionCollapse.shared
    /// Per-group Idle disclosures start auto-collapsed so Active/Busy/Pinned tabs stay at the top.
    @State private var expandedIdleGroups: Set<String> = []
    @State private var query = ""
    @State private var isSearching = false
    @State private var showingAgentCreator = false
    @State private var showingRuleLibrary = false
    @FocusState private var searchFocused: Bool
    @AccessibilityFocusState private var headerFocused: Bool

    static var width: CGFloat { 288 }

    var body: some View {
        VStack(spacing: 0) {
            header
                .zIndex(2)
            if isSearching {
                searchField
                    .zIndex(2)
            }
            ScrollView {
                // Not lazy: in a LazyVStack a moved highlight was never redrawn (iOS 27.1).
                VStack(alignment: .leading, spacing: 2) {
                    if query.isEmpty {
                        sections
                        if model.supportsSpecialistAgents || !model.agents.isEmpty {
                            CantripAgentsSectionView(
                                agents: model.agents.filter(\.showInCantrip),
                                agentSessions: model.agentSessions,
                                selectedAgentID: model.selectedAgentID,
                                defaultExpanded: false,
                                storageKey: "cantrip.ios.agents.expanded",
                                onSelectAgent: { id in
                                    if let onSelectAgent {
                                        onSelectAgent(id)
                                    } else {
                                        model.selectedAgentID = id
                                        onSelectTab(id)
                                    }
                                },
                                onEditAgent: onEditAgent,
                                onOpenRuleLibrary: {
                                    if let onOpenRuleLibrary {
                                        onOpenRuleLibrary()
                                    } else {
                                        showingRuleLibrary = true
                                    }
                                },
                                onNewAgent: {
                                    if let onNewAgent {
                                        onNewAgent()
                                    } else {
                                        showingAgentCreator = true
                                    }
                                }
                            )
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                        }
                        tabs
                    } else {
                        searchResults
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .contentMargins(.bottom, keyboardOverlap, for: .scrollContent)
            .scrollDismissesKeyboard(.never)
            .clipped()
            .accessibilityIdentifier(id("list"))
            footer
        }
        .frame(width: placement == .beside ? (dynamicTypeSize.isAccessibilitySize ? 340 : Self.width) : nil)
        .frame(maxWidth: placement == .beside ? nil : .infinity, maxHeight: placement == .beside ? nil : .infinity)
        .background(CantripHomeTheme.sidebarBackground, ignoresSafeAreaEdges: .all)
        .onAppear {
            headerFocused = isModal
        }
        .onChange(of: model.sessions.isEmpty) { _, empty in
            if empty { closeSearch() }
        }
        .sheet(isPresented: $showingAgentCreator) {
            CantripAgentCreatorView(
                remote: model,
                onOpenRuleLibrary: {
                    showingAgentCreator = false
                    showingRuleLibrary = true
                },
                onCreated: { created in
                    model.selectedAgentID = created.id
                    onSelectTab(created.id)
                },
                onDismiss: { showingAgentCreator = false }
            )
        }
        .sheet(isPresented: $showingRuleLibrary) {
            CantripSharedRuleLibraryView(remote: model) {
                showingRuleLibrary = false
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
        .accessibilityIdentifier(placement == .beside ? "duo.sidebar" : "drawer.menu")
    }

    /// Accessibility identifiers: `duo.sidebar.*` beside the chat, `drawer.*` as the drawer's panel.
    private func id(_ name: String) -> String {
        (placement == .beside ? "duo.sidebar." : "drawer.") + name
    }

    // MARK: Header and footer

    private var header: some View {
        HStack(spacing: 8) {
            mascotButton
            Button {
                if isSearching { closeSearch() } else {
                    isSearching = true
                    searchFocused = true
                }
            } label: {
                Image(systemName: isSearching ? "xmark" : "magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.sessions.isEmpty)
            .accessibilityLabel(isSearching ? "Close Search" : "Search Tabs")
            .accessibilityIdentifier(id("searchButton"))

            Button(action: onCreateTab) {
                Image(systemName: "plus")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.isConfigured || model.isMutating)
            .accessibilityLabel("New Tab")
            .accessibilityIdentifier(id("header.newTab"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var mascotButton: some View {
        Button(action: onCustomizeMascot) {
            HStack(spacing: 10) {
                CantripMascotView(mood: mood, outfit: outfit, size: 38)
                    .frame(width: 40, height: 40)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1.25))
                VStack(alignment: .leading, spacing: 2) {
                    Text(CantripMascotName.display(mascotName))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.isConnected ? CantripHomeTheme.connectedGreen : CantripHomeTheme.idleDot)
                            .frame(width: 6, height: 6)
                        Text("Cantrip Home")
                            .font(.caption)
                            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .accessibilityLabel(CantripMascotName.display(mascotName))
        .accessibilityValue(mood.accessibilityStatus ?? mood.title)
        .accessibilityHint("Customizes the mascot")
        .accessibilityFocused($headerFocused)
        .accessibilityIdentifier(placement == .beside ? "duo.sidebar.mascot" : "drawer.homeHeader")
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search tabs", text: $query)
                .focused($searchFocused)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier(id("search"))
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    private func closeSearch() {
        query = ""
        searchFocused = false
        isSearching = false
    }

    private var footer: some View {
        CantripServerSelectorFooter(
            remote: model,
            isLocalActive: isLocalActive,
            onSelectLocal: {
                if let onSelectLocal {
                    onSelectLocal()
                } else {
                    onOpenSettings?()
                }
            },
            onManageHosts: {
                if let onManageHosts {
                    onManageHosts()
                } else {
                    onOpenSettings?()
                }
            },
            onOpenSettings: onOpenSettings,
            idPrefix: placement == .beside ? "duo.sidebar." : "drawer.",
            localHelp: "Open Private Local or configure local models"
        )
    }

    // MARK: Home

    /// Core 4 Home sections in a 2×2 quick-nav grid (Concept 1), with Builds cleanly tucked below on iOS.
    private var primarySections: [CantripHomeSection] {
        [.chat, .tasks, .spaces, .artifacts]
    }

    private var secondarySections: [CantripHomeSection] {
        CantripHomeSection.allCases.filter { !primarySections.contains($0) }
    }

    @ViewBuilder private var sections: some View {
        let columns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
        LazyVGrid(columns: columns, spacing: 6) {
            ForEach(primarySections) { section in
                quickNavTile(section)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 2)
        .padding(.bottom, secondarySections.isEmpty ? 6 : 4)

        ForEach(secondarySections) { section in
            quickNavTile(section)
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
        }

        if let backgroundStatus, backgroundStatus.isActive {
            Button(action: onOpenBackground) {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape.2")
                        .foregroundStyle(CantripHomeBackgroundStyle.activeTint)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Background jobs")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        ForEach(backgroundStatus.details, id: \.self) { line in
                            Text(line)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(backgroundStatus.text)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeBackgroundStyle.activeTint)
                }
                .sidebarRow(selected: false)
            }
            .buttonStyle(.plain)
            .accessibilityValue(backgroundStatus.accessibilityValue)
            .accessibilityHint("Shows background tasks and scheduled runs")
            .accessibilityIdentifier(id("background"))
        }
    }

    private func quickNavTile(_ section: CantripHomeSection) -> some View {
        let selected = isHomeShown && homeSection == section
        let count = badge(for: section)
        return Button { onSelectSection(section) } label: {
            HStack(spacing: 7) {
                Image(systemName: section.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? CantripHomeTheme.accentSky : CantripHomeTheme.sectionHeaderText)
                    .frame(width: 16)
                Text(section.title)
                    .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .minimumScaleFactor(0.88)
                Spacer(minLength: 2)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(CantripHomeTheme.workingAmber.opacity(0.15), in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
            .background(
                selected ? CantripHomeTheme.activeTileFill : CantripHomeTheme.inactiveTileFill,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        selected ? CantripHomeTheme.activeTileBorder : CantripHomeTheme.inactiveTileBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(count.map { "\($0)" } ?? "")
        .accessibilityIdentifier(id("section.\(section.rawValue)"))
    }

    // MARK: Tabs

    /// Tabs whose name, folder or latest line matches every word typed, in one list.
    @ViewBuilder private var searchResults: some View {
        let matches = CantripHomeTabSearch.filter(model.sessions, query: query)
        Text("Results · \(matches.count)")
            .textCase(.uppercase)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(CantripHomeTheme.sectionHeaderText)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
        ForEach(matches) { session in
            tabRow(session, moves: .none)
        }
        if matches.isEmpty {
            Text("No tabs match “\(query)”")
                .font(.subheadline)
                .foregroundStyle(CantripHomeTheme.timestampText)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
        }
    }

    @ViewBuilder private var tabs: some View {
        // The shown order, once for the whole list: each row gets its own neighbours.
        let moves = CantripTabMoveTargets(tabOrder)
        if let groups = CantripTabGrouping.groups(model.sessions, sections: model.tabSections) {
            ForEach(groups) { group in
                sectionedTabs(group, moves: moves)
            }
        } else {
            flatTabs(moves: moves)
        }
        if model.supportsTabSections {
            CantripNewSectionButton(model: model)
                .padding(.horizontal, 12)
        }
    }

    /// One section (or Tabs, the unfiled ones): a collapsible header with its own + and menu.
    @ViewBuilder private func sectionedTabs(_ group: CantripTabGrouping.Group, moves: CantripTabMoveTargets) -> some View {
        let collapsed = collapse.isCollapsed(group.id, scope: model.tabSectionScope)
        let working = CantripHomeTabCounts.working(in: group.sessions)
        let waiting = CantripHomeTabCounts.waiting(in: group.sessions)
        sectionHeader(
            title: "\(group.name) · \(group.sessions.count)",
            spokenTitle: "\(group.name), \(Self.tabCount(group.sessions.count))",
            detail: working > 0 ? "\(working) working" : nil,
            waitingCount: waiting,
            isExpanded: !collapsed,
            identifier: id(group.section == nil ? "tabsHeader" : "section.\(group.id)"),
            toggle: { collapse.toggle(group.id, scope: model.tabSectionScope) },
            accessory: {
                Button {
                    if let section = group.section {
                        Task { if let id = await model.createTab(inSection: section.id) { onSelectTab(id) } }
                    } else {
                        onCreateTab()
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.isConfigured || model.isMutating)
                .accessibilityLabel(group.section == nil ? "New Tab" : "New Tab in \(group.name)")
                .accessibilityIdentifier(id(group.section == nil ? "newTab" : "newTab.\(group.id)"))
                CantripTabSectionMenuButton(model: model, group: group, onNewTab: group.section.map { section in
                    { Task { if let id = await model.createTab(inSection: section.id) { onSelectTab(id) } } }
                })
            }
        )
        .contextMenu {
            CantripTabSectionMenu(model: model, group: group, onNewTab: group.section.map { section in
                { Task { if let id = await model.createTab(inSection: section.id) { onSelectTab(id) } } }
            })
        }
        // Touch and hold, then drag, onto another header to reorder sections; drop a tab to file it.
        .cantripDraggable(group.section != nil ? CantripTabDrag.payload(section: group.id) : nil)
        .cantripDropTarget(cornerRadius: 10) { payload in
            guard let action = CantripTabDrag.drop(payload, onHeaderOf: group.section?.id,
                                                   sections: model.tabSections, sessions: model.sessions) else { return false }
            Task { await model.perform(action) }
            return true
        }
        let selectedID = isHomeShown ? nil : model.selectedSessionID
        if collapsed {
            ForEach(CantripTabGrouping.visible(group, collapsed: true, selectedID: selectedID)) { session in
                tabRow(session, moves: moves)
            }
        } else {
            partitionedTabRows(group.sessions, groupKey: group.id, selectedID: selectedID, moves: moves)
        }
    }

    @ViewBuilder private func flatTabs(moves: CantripTabMoveTargets) -> some View {
        let selectedID = isHomeShown ? nil : model.selectedSessionID
        sectionHeader(
            title: "Tabs · \(model.sessions.count)",
            spokenTitle: "Tabs, \(Self.tabCount(model.sessions.count))",
            detail: { let working = CantripHomeTabCounts.working(in: model.sessions)
                      return working > 0 ? "\(working) working" : nil }(),
            waitingCount: CantripHomeTabCounts.waiting(in: model.sessions),
            isExpanded: tabsExpanded,
            identifier: id("tabsHeader"),
            toggle: { tabsExpanded.toggle() },
            accessory: {
                Button(action: onCreateTab) {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.isConfigured || model.isMutating)
                .accessibilityLabel("New Tab")
                .accessibilityIdentifier(id("newTab"))
            }
        )
        if tabsExpanded {
            if model.sessions.isEmpty {
                Text(model.isConfigured ? "No tabs yet" : "Not connected")
                    .font(.subheadline)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            } else {
                partitionedTabRows(model.sessions, groupKey: "flat", selectedID: selectedID, moves: moves)
            }
        }
    }

    @ViewBuilder
    private func partitionedTabRows(_ sessions: [CantripRemoteSession], groupKey: String, selectedID: String?,
                                    moves: CantripTabMoveTargets) -> some View {
        let partitioned = CantripTabActivityPartition.partition(sessions, selectedID: selectedID)
        ForEach(partitioned.active) { session in
            tabRow(session, moves: moves)
        }
        if !partitioned.idle.isEmpty {
            let idleOpen = expandedIdleGroups.contains(groupKey)
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    if idleOpen {
                        expandedIdleGroups.remove(groupKey)
                    } else {
                        expandedIdleGroups.insert(groupKey)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(idleOpen ? 90 : 0))
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .accessibilityHidden(true)
                    Text("Idle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Text("(\(partitioned.idle.count))")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(CantripHomeTheme.timestampText)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Idle tabs, \(partitioned.idle.count)")
            .accessibilityValue(idleOpen ? "Expanded" : "Collapsed")
            .accessibilityHint(idleOpen ? "Hides idle tabs" : "Shows idle tabs")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(id(groupKey == "flat" ? "idleHeader" : "idle.\(groupKey)"))

            if idleOpen {
                ForEach(partitioned.idle) { session in
                    tabRow(session, moves: moves)
                }
            }
        }
    }

    private func tabRow(_ session: CantripRemoteSession, moves: CantripTabMoveTargets) -> some View {
        let selected = !isHomeShown && session.id == model.selectedSessionID
        let content = CantripTabRowContent(session)
        return Button { onSelectTab(session.id) } label: {
            CantripDuoSidebarTabLabel(content: content, selected: selected)
                .equatable()
        }
        .buttonStyle(.plain)
        .contextMenu {
            CantripTabActions(model: model, session: session,
                              onRename: { onRename(session) }, onClose: { onClose(session.id) },
                              onOpenTab: onSelectTab)
        }
        // No handles: touch and hold, then drag, onto another tab to take its place.
        .cantripDraggable(canMove(session) ? CantripTabDrag.payload(tab: session.id) : nil)
        .cantripDropTarget(cornerRadius: 10) { payload in
            guard let action = CantripTabDrag.drop(payload, onTab: session, order: tabOrder) else { return false }
            Task { await model.perform(action) }
            return true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.accessibilityLabel)
        .accessibilityValue(content.accessibilityValue)
        .accessibilityHint("Opens this tab. Touch and hold for tab actions.")
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
        .accessibilityIdentifier(id("tab.\(session.id)"))
        .accessibilityActions {
            if canMove(session), let neighbours = moves[session.id] {
                if let above = neighbours.above {
                    Button("Move Tab Up") {
                        Task { await model.moveTab(session.id, relativeTo: above, after: false) }
                    }
                }
                if let below = neighbours.below {
                    Button("Move Tab Down") {
                        Task { await model.moveTab(session.id, relativeTo: below, after: true) }
                    }
                }
            }
        }
    }

    private func canMove(_ session: CantripRemoteSession) -> Bool {
        query.isEmpty && session.supportsTabReordering == true && model.sessions.count >= 2 && !model.isMutating
    }

    /// The tabs as shown here: active tabs plus any expanded Idle tabs.
    private var tabOrder: [CantripRemoteSession] {
        let selectedID = isHomeShown ? nil : model.selectedSessionID
        guard let groups = CantripTabGrouping.groups(model.sessions, sections: model.tabSections) else {
            guard tabsExpanded else { return [] }
            let part = CantripTabActivityPartition.partition(model.sessions, selectedID: selectedID)
            return expandedIdleGroups.contains("flat") ? part.active + part.idle : part.active
        }
        return groups.flatMap { group in
            let isCollapsed = collapse.isCollapsed(group.id, scope: model.tabSectionScope)
            if isCollapsed {
                return CantripTabGrouping.visible(group, collapsed: true, selectedID: selectedID)
            }
            let part = CantripTabActivityPartition.partition(group.sessions, selectedID: selectedID)
            return expandedIdleGroups.contains(group.id) ? part.active + part.idle : part.active
        }
    }

    // MARK: Pieces

    /// A collapsible header; `identifier` and `spokenTitle` (VoiceOver's name for it) go on its toggle,
    /// not on the row, so its + and … keep their own.
    private func sectionHeader<Accessory: View>(
        title: String, spokenTitle: String? = nil, detail: String?, detailIsActive: Bool = true, waitingCount: Int = 0, isExpanded: Bool,
        identifier: String, toggle: @escaping () -> Void, @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(spacing: 4) {
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                    Text(title)
                        .textCase(.uppercase)
                    Spacer(minLength: 4)
                    if let detail {
                        if detailIsActive {
                            Text(detail)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(CantripHomeTheme.workingAmber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(CantripHomeTheme.workingAmber.opacity(0.14), in: Capsule())
                                .lineLimit(1)
                        } else {
                            Text(detail)
                                .foregroundStyle(CantripHomeTheme.timestampText)
                                .lineLimit(1)
                        }
                    }
                    if waitingCount > 0 {
                        HStack(spacing: 2.5) {
                            Image(systemName: "hourglass")
                                .font(.system(size: 9, weight: .semibold))
                            Text("\(waitingCount)")
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                        }
                        .foregroundStyle(CantripHomeTheme.waitingIndigo)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1)
                        .background(CantripHomeTheme.waitingIndigo.opacity(0.14), in: Capsule())
                        .accessibilityHidden(true)
                    }
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([spokenTitle ?? title, detail, waitingCount > 0 ? "\(waitingCount) waiting" : nil].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Collapses the section" : "Expands the section")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(identifier)
            accessory()
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.top, 10)
    }

    private static func tabCount(_ count: Int) -> String { "\(count) \(count == 1 ? "tab" : "tabs")" }

    private var serverName: String {
        let name = model.servers.selected?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? model.endpointHost : name
    }

    /// Home's own snapshot while it shows, else its listed summary (a tab is open).
    private var home: CantripRemoteSession? {
        model.isHomeSelected ? model.selectedSession : model.homeSummary
    }

    private func badge(for section: CantripHomeSection) -> Int? { model.homeSectionBadge(section) }

    private var mood: CantripMascotMood {
        .resolve(
            isConnected: model.isConnected,
            isWorking: home?.isStreaming == true,
            activity: .current(status: home?.status,
                               transcript: model.isHomeSelected ? home?.transcript ?? [] : []),
            isListening: isListening,
            isSpeaking: isSpeaking,
            needsInput: (home?.pendingInputCount ?? 0) > 0,
            hasProblem: model.errorMessage != nil
        )
    }
}

/// Where the left menu is: beside (or over) the chat on the unfolded iPhone Duo, or the tab drawer's
/// panel and iPad's sidebar column, which fill the width they're given.
enum CantripLeftMenuPlacement {
    case beside
    case drawer
}

/// The Background jobs row's state; nil hides the row.
struct CantripDuoSidebarBackground: Equatable {
    let text: String
    let isActive: Bool
    /// Lines under the title: tabs' background tasks ("3 in tabs") and the Mac's jobs ("2 jobs running · 1 waiting").
    var details: [String] = []
    var accessibilityValue: String

    init(text: String, isActive: Bool, details: [String] = [], accessibilityValue: String? = nil) {
        self.text = text
        self.isActive = isActive
        self.details = details
        self.accessibilityValue = accessibilityValue ?? text
    }

    init(_ summary: CantripBackgroundJobsSummary) {
        self.init(text: summary.status, isActive: summary.isActive, details: summary.details,
                  accessibilityValue: summary.accessibilityValue)
    }
}

/// What a tab's row shows in the sidebar. Equatable on exactly that, so a poll that changes none
/// of it doesn't redraw the row.
private struct CantripDuoSidebarTabLabel: View, Equatable {
    let content: CantripTabRowContent
    let selected: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.content == rhs.content && lhs.selected == rhs.selected
    }

    var body: some View {
        HStack(spacing: 8) {
            CantripTabStatusIndicator(kind: content.indicator, isSelected: selected)
                .frame(width: 16)
            HStack(spacing: 4) {
                if content.isChildTab {
                    CantripChildTabGlyph()
                }
                if content.isLocalPrivate {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.connectedGreen)
                }
                Text(content.title)
                    .font(.system(size: 13.5, weight: content.isStreaming ? .medium : .regular))
                    .foregroundStyle(content.isStreaming ? Color.white : Color.primary.opacity(0.86))
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                    .truncationMode(.tail)
                if let stacked = content.stackedBadge {
                    Text(verbatim: stacked)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(CantripChildTabStyle.lane)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CantripTabBackgroundNote(count: content.backgroundTaskCount, compact: true)
            if content.isStreaming {
                Text("now")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(CantripHomeTheme.workingAmber)
                    .fixedSize()
            } else {
                CantripTabAgeText(date: content.lastActivityDate)
            }
        }
        .sidebarRow(selected: selected)
        .cantripChildTabIndent(isChild: content.isChildTab, by: 16)
    }
}

private extension View {
    func sidebarRow(selected: Bool) -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 40)
            .background(selected ? Color.accentColor.opacity(0.2) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
    }
}
