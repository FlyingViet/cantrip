import SwiftUI

/// A sidebar row: Home's sections, or one project tab.
enum MacHomeDestination: Hashable {
    case section(CantripHomeSection)
    case tab(String)
    /// Direct local mode: a model served on this Mac, not through Cantrip.
    case directLocal
}

/// Compact mascot header, 2×2 quick-nav grid, borderless decluttered tabs list,
/// and unified multi-server + Local footer (Concept 1).
struct MacHomeSidebar: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var navigation: MacHomeNavigation
    let customizeMascot: () -> Void
    @Environment(\.macOpenSettings) private var macOpenSettings
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(CantripMascotOutfit.storageKey) private var outfit: CantripMascotOutfit = .starryPlush
    @AppStorage(CantripMascotName.storageKey) private var mascotName = ""
    @ObservedObject private var collapse = CantripTabSectionCollapse.shared
    /// The section header a drag is over (outlined).
    @State private var dropTarget: String?
    /// Per-group Idle disclosures start auto-collapsed so Active/Busy/Pinned tabs stay at the top.
    @State private var expandedIdleGroups: Set<String> = []
    @State private var isSearching = false
    @State private var searchQuery = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            topSection
            list
                .scrollContentBackground(.hidden)
            footer
        }
        .background(CantripHomeTheme.sidebarSurface(for: colorScheme), ignoresSafeAreaEdges: .all)
    }

    private var topSection: some View {
        VStack(spacing: 10) {
            compactIdentityRow
            if isSearching {
                searchField
            }
            quickNavGrid
            if remote.supportsSpecialistAgents || !remote.agents.isEmpty {
                CantripAgentsSectionView(
                    agents: remote.agents.filter(\.showInCantrip),
                    agentSessions: remote.agentSessions,
                    selectedAgentID: remote.selectedAgentID,
                    defaultExpanded: false,
                    storageKey: "cantrip.mac.agents.expanded",
                    maxListHeight: 200,
                    onSelectAgent: { id in navigation.openAgent(id) },
                    onEditAgent: { agent in navigation.editingAgent = agent },
                    onOpenRuleLibrary: { navigation.sheet = .ruleLibrary },
                    onNewAgent: { navigation.sheet = .agentCreator }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    private var compactIdentityRow: some View {
        HStack(spacing: 9) {
            Button(action: customizeMascot) {
                HStack(spacing: 10) {
                    CantripMascotView(mood: mood, outfit: outfit, size: 36)
                        .frame(width: 38, height: 38)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1.25))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(CantripMascotName.display(mascotName))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(remote.isConnected ? CantripHomeTheme.connectedGreen : CantripHomeTheme.idleDot)
                                .frame(width: 6, height: 6)
                            Text("Cantrip Home")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Customize \(CantripMascotName.display(mascotName))")
            .accessibilityLabel(CantripMascotName.display(mascotName))
            .accessibilityValue(mood.accessibilityStatus ?? mood.title)
            .accessibilityHint("Customizes the mascot")

            Spacer(minLength: 4)

            Button {
                if isSearching {
                    searchQuery = ""
                    searchFocused = false
                    isSearching = false
                } else {
                    isSearching = true
                    searchFocused = true
                }
            } label: {
                Image(systemName: isSearching ? "xmark" : "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(remote.sessions.isEmpty)
            .help(isSearching ? "Close search" : "Search tabs")
            .accessibilityLabel(isSearching ? "Close Search" : "Search Tabs")
            .accessibilityIdentifier("sidebar.searchButton")

            Button {
                navigation.createTab()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!remote.isConfigured || remote.isMutating)
            .help("New Tab (⌘T)")
            .accessibilityLabel("New Tab")
            .accessibilityIdentifier("sidebar.header.newTab")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
        )
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("Search tabs…", text: $searchQuery)
                .focused($searchFocused)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .accessibilityIdentifier("sidebar.search")
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1))
    }

    private var quickNavGrid: some View {
        let columns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(CantripHomeSection.allCases) { section in
                let isSelected = !navigation.showingDirectLocal
                    && !(env.executionLane == .cantrip && !remote.isHomeSelected)
                    && navigation.section == section
                let count = badge(for: section)
                Button {
                    navigation.showHome(section)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: section.systemImage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(isSelected ? CantripHomeTheme.accentSky : CantripHomeTheme.sectionHeaderText)
                            .frame(width: 14)
                        Text(section.title)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.78))
                            .lineLimit(1)
                            .minimumScaleFactor(0.88)
                        Spacer(minLength: 2)
                        if count > 0 {
                            Text("\(count)")
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(CantripHomeTheme.workingAmber)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(CantripHomeTheme.workingAmber.opacity(0.15), in: Capsule())
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                    .background(
                        isSelected ? CantripHomeTheme.activeTileFill : CantripHomeTheme.inactiveTileFill,
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(
                                isSelected ? CantripHomeTheme.activeTileBorder : CantripHomeTheme.inactiveTileBorder,
                                lineWidth: 1
                            )
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("home.section.\(section.rawValue)")
            }
        }
    }

    private var list: some View {
        List(selection: selection) {
            if !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let matches = CantripHomeTabSearch.filter(remote.sessions, query: searchQuery)
                Section {
                    Text("Results · \(matches.count)")
                        .foregroundStyle(.tertiary)
                        .modifier(MacSidebarHeaderRow())
                    tabRows(matches)
                    if matches.isEmpty {
                        Text("No tabs match “\(searchQuery)”")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .selectionDisabled()
                    }
                }
            } else if let groups = CantripTabGrouping.groups(remote.sessions, sections: remote.tabSections) {
                ForEach(groups) { group in
                    sectionedTabs(group)
                }
            } else {
                Section {
                    tabsHeader
                        .modifier(MacSidebarHeaderRow())
                    if remote.sessions.isEmpty, remote.isConfigured {
                        Text("No tabs yet")
                            .foregroundStyle(.secondary)
                            .selectionDisabled()
                    } else {
                        partitionedTabRows(remote.sessions, groupKey: "flat")
                    }
                }
            }
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, remote.supportsTabSections {
                Section {
                    CantripNewSectionButton(model: remote)
                        .selectionDisabled()
                        .help("Add an empty section. Drop tabs on its header or use Move to Section.")
                }
            }
        }
        .listStyle(.sidebar)
        // Typing while the list has focus goes to the composer: a stray letter never picks a tab by
        // its first letter. The arrow keys still move through the list.
        .onKeyPress(phases: .down) { press in
            guard !searchFocused,
                  let text = MacHomeSidebar.composerText(press.characters, modifiers: press.modifiers) else { return .ignored }
            navigation.typeIntoComposer(text)
            return .handled
        }
        .accessibilityIdentifier("sidebar.list")
    }

    /// Printable text (letters, digits, punctuation, space) typed without ⌘, ⌃ or ⌥.
    static func composerText(_ characters: String, modifiers: EventModifiers) -> String? {
        guard modifiers.isDisjoint(with: [.command, .control, .option]), !characters.isEmpty,
              characters.unicodeScalars.allSatisfy({ scalar in
                  !CharacterSet.controlCharacters.contains(scalar)
                      // AppKit's function keys (arrows, Home, F1…) live in the private-use range.
                      && !(0xF700...0xF8FF).contains(scalar.value)
              }) else { return nil }
        return characters
    }

    /// Rows reorder inside their list; dropping one on a section's header files it there.
    private func tabRows(_ sessions: [CantripRemoteSession]) -> some View {
        ForEach(sessions) { session in
            MacHomeTabRow(session: session, isSelected: session.id == selectedTabID)
                .equatable()
                .tag(MacHomeDestination.tab(session.id))
                .contextMenu {
                    CantripTabActions(
                        model: remote, session: session,
                        onRename: { navigation.renamingTab = session },
                        onClose: { navigation.closeTab(session.id) },
                        onOpenTab: { navigation.openTab($0) }
                    )
                }
                // A child tab stays under its parent until its work merges.
                .itemProvider(session.isChildTab ? nil : {
                    NSItemProvider(object: (Self.dragPrefix + session.id) as NSString)
                })
        }
        .onMove { offsets, destination in
            guard let move = CantripTabReorder.move(sessions, fromOffsets: offsets, toOffset: destination) else { return }
            Task { await remote.moveTab(move.id, relativeTo: move.targetID, after: move.after) }
        }
    }

    private static let dragPrefix = "cantrip-tab:"
    private static let sectionDragPrefix = "cantrip-section:"

    /// A tab dropped on a section's header is filed there (after the section's last tab); a section's
    /// header dropped on another takes its place (on Tabs, which is always last: last).
    private func drop(_ providers: [NSItemProvider], onto group: CantripTabGrouping.Group) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String else { return }
            Task { @MainActor in
                if text.hasPrefix(Self.dragPrefix) {
                    let id = String(text.dropFirst(Self.dragPrefix.count))
                    guard !group.sessions.contains(where: { $0.id == id }) else { return }
                    await remote.fileTab(id, in: group.section?.id)
                } else if text.hasPrefix(Self.sectionDragPrefix) {
                    let id = String(text.dropFirst(Self.sectionDragPrefix.count))
                    guard id != group.section?.id else { return }
                    let position = group.section.flatMap { target in
                        remote.tabSections.firstIndex { $0.id == target.id }
                    } ?? remote.tabSections.count - 1
                    await remote.moveSection(id, to: position)
                }
            }
        }
        return true
    }

    @ViewBuilder private func sectionedTabs(_ group: CantripTabGrouping.Group) -> some View {
        let collapsed = collapse.isCollapsed(group.id, scope: remote.tabSectionScope)
        Section {
            sectionHeader(group, collapsed: collapsed)
            if collapsed {
                tabRows(CantripTabGrouping.visible(group, collapsed: true, selectedID: selectedTabID))
            } else if group.sessions.isEmpty {
                Text(group.section == nil ? "No unfiled tabs" : "Drop a tab on this header, or use Move to Section")
                    .font(.caption)
                    .foregroundStyle(CantripHomeTheme.timestampText)
                    .selectionDisabled()
            } else {
                partitionedTabRows(group.sessions, groupKey: group.id)
            }
        }
    }

    @ViewBuilder
    private func partitionedTabRows(_ sessions: [CantripRemoteSession], groupKey: String) -> some View {
        let partitioned = CantripTabActivityPartition.partition(sessions, selectedID: selectedTabID)
        tabRows(partitioned.active)
        if !partitioned.idle.isEmpty {
            let idleOpen = expandedIdleGroups.contains(groupKey)
            Button {
                if idleOpen {
                    expandedIdleGroups.remove(groupKey)
                } else {
                    expandedIdleGroups.insert(groupKey)
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(idleOpen ? 90 : 0))
                        .foregroundStyle(CantripHomeTheme.timestampText)
                        .frame(width: 10)
                    Text("Idle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.sectionHeaderText)
                    Text("(\(partitioned.idle.count))")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(CantripHomeTheme.timestampText)
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .selectionDisabled()
            .accessibilityLabel("Idle tabs, \(partitioned.idle.count)")
            .accessibilityValue(idleOpen ? "Expanded" : "Collapsed")
            .accessibilityHint(idleOpen ? "Hides idle tabs" : "Shows idle tabs")
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier(groupKey == "flat" ? "sidebar.idleHeader" : "sidebar.idle.\(groupKey)")

            if idleOpen {
                tabRows(partitioned.idle)
            }
        }
    }

    private func sectionHeader(_ group: CantripTabGrouping.Group, collapsed: Bool) -> some View {
        HStack(spacing: 4) {
            Button {
                collapse.toggle(group.id, scope: remote.tabSectionScope)
            } label: {
                CantripTabSectionTitle(group: group, collapsed: collapsed)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help((collapsed ? "Show this section's tabs" : "Hide this section's idle tabs")
                  + (group.section == nil ? "" : ". Drag onto another section to reorder."))
            Button {
                if let section = group.section {
                    Task { if let id = await remote.createTab(inSection: section.id) { navigation.openTab(id) } }
                } else {
                    navigation.createTab()
                }
            } label: {
                Image(systemName: "plus")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!remote.isConfigured || remote.isMutating)
            .help(group.section == nil ? "New Tab (⌘T)" : "New Tab in \(group.name)")
            .accessibilityLabel(group.section == nil ? "New Tab" : "New Tab in \(group.name)")
            .accessibilityIdentifier(group.section == nil ? "sidebar.newTab" : "sidebar.newTab.\(group.id)")
        }
        .contextMenu {
            CantripTabSectionMenu(model: remote, group: group, onNewTab: group.section.map { section in
                { Task { if let id = await remote.createTab(inSection: section.id) { navigation.openTab(id) } } }
            })
        }
        .modifier(MacSectionDragSource(sectionID: group.section?.id, prefix: Self.sectionDragPrefix))
        // Dropping a tab on a section's header files it there; dropping a section moves it.
        .onDrop(of: [.plainText], isTargeted: Binding(
            get: { dropTarget == group.id },
            set: { targeted in
                if targeted { dropTarget = group.id } else if dropTarget == group.id { dropTarget = nil }
            }
        )) { providers in
            drop(providers, onto: group)
        }
        .background {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.accentColor.opacity(0.15))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2) }
                .opacity(dropTarget == group.id ? 1 : 0)
                .allowsHitTesting(false)
        }
        .accessibilityIdentifier("sidebar.section.\(group.id)")
        .modifier(MacSidebarHeaderRow())
    }

    private var selectedTabID: String? {
        env.executionLane == .cantrip && !remote.isHomeSelected ? remote.selectedSessionID : nil
    }

    private var selection: Binding<MacHomeDestination?> {
        Binding(
            get: {
                if navigation.showingDirectLocal { return nil }
                if env.executionLane == .cantrip, !remote.isHomeSelected {
                    return remote.selectedSessionID.map { .tab($0) }
                }
                return nil
            },
            set: { destination in
                switch destination {
                case .section(let section): navigation.showHome(section)
                case .tab(let id): navigation.openTab(id)
                case .directLocal: navigation.showDirectLocal()
                case nil: break
                }
            }
        )
    }

    private var tabsHeader: some View {
        HStack(spacing: 4) {
            Text("Tabs")
                .foregroundStyle(.tertiary)
            Text("\(remote.sessions.count)")
                .foregroundStyle(.quaternary)
            let working = CantripHomeTabCounts.working(in: remote.sessions)
            if working > 0 {
                Text("\(working) working")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.workingAmber)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(CantripHomeTheme.workingAmber.opacity(0.14), in: Capsule())
            }
            let waiting = CantripHomeTabCounts.waiting(in: remote.sessions)
            if waiting > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 9, weight: .semibold))
                    Text("\(waiting) waiting")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(CantripHomeTheme.waitingIndigo)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(CantripHomeTheme.waitingIndigo.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 4)
            Button {
                navigation.createTab()
            } label: {
                Image(systemName: "plus")
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!remote.isConfigured || remote.isMutating)
            .help("New Tab (⌘T)")
            .accessibilityLabel("New Tab")
            .accessibilityIdentifier("sidebar.newTab")
        }
    }

    private var footer: some View {
        CantripServerSelectorFooter(
            remote: remote,
            isLocalActive: navigation.showingDirectLocal,
            onSelectLocal: {
                if navigation.showingDirectLocal {
                    navigation.showHome()
                } else {
                    navigation.showDirectLocal()
                }
            },
            onManageHosts: {
                SettingsDestinationStore.save(.devices)
                if let open = macOpenSettings {
                    open()
                } else {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                }
            },
            idPrefix: "sidebar.",
            localHelp: "Chat with a model running on this Mac. Not sent through Cantrip and not synced. (⇧⌘L)"
        )
    }

    /// Home itself while it is showing, else its listed summary (a tab is open).
    private var home: CantripRemoteSession? {
        remote.isHomeSelected ? remote.selectedSession : remote.homeSummary
    }

    private func badge(for section: CantripHomeSection) -> Int {
        switch section {
        case .chat: home?.isCantripHome == true ? home?.pendingInputCount ?? 0 : 0
        case .tasks: remote.homeTasks.filter { $0.state == "running" }.count
        case .spaces: remote.homeSpaces.count
        case .artifacts: 0
        }
    }

    /// Same mood rules as the iOS Home header, from Home's state even while a tab is open.
    private var mood: CantripMascotMood {
        .resolve(
            isConnected: remote.isConnected,
            isWorking: home?.isStreaming == true,
            activity: .current(
                status: home?.status,
                transcript: remote.isHomeSelected ? home?.transcript ?? [] : []
            ),
            isListening: voice.isListening,
            isSpeaking: voice.isSpeaking,
            needsInput: (home?.pendingInputCount ?? 0) > 0,
            hasProblem: remote.errorMessage != nil
                || (remote.isHomeSelected && home?.transcript.last?.role == "error")
        )
    }
}

/// One project tab: spinner or dot, name, and how long ago it last ran.
/// Hides repeated lock icons by default (keeping Private Local's shield and lock metadata in tooltip/VoiceOver).
struct MacHomeTabRow: View, Equatable {
    /// Only what the row shows and says, so a poll that changes none of it leaves the row alone.
    let content: CantripTabRowContent
    var isSelected = false

    init(session: CantripRemoteSession, isSelected: Bool = false, now: Date = Date()) {
        content = CantripTabRowContent(session, now: now)
        self.isSelected = isSelected
    }

    var body: some View {
        HStack(spacing: 8) {
            CantripTabStatusIndicator(kind: content.indicator, isSelected: isSelected)
                .frame(width: 14)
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
                    .font(.system(size: 12.8, weight: content.isStreaming ? .medium : .regular))
                    .foregroundStyle(content.isStreaming ? Color.white : Color.primary.opacity(0.84))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let stacked = content.stackedBadge {
                    Text(verbatim: stacked)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(CantripChildTabStyle.lane)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            CantripTabBackgroundNote(count: content.backgroundTaskCount, compact: true)
            if content.isStreaming {
                Text("now")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CantripHomeTheme.workingAmber)
                    .fixedSize()
            } else {
                CantripTabAgeText(date: content.lastActivityDate)
            }
        }
        .cantripChildTabIndent(isChild: content.isChildTab, by: 14)
        .help(content.help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.accessibilityLabel)
        .accessibilityValue(content.accessibilityValue)
        .accessibilityIdentifier("sidebar.tab.\(content.id)")
    }
}

/// Lets a section's header be dragged onto another to reorder (Tabs stays last and doesn't drag).
private struct MacSectionDragSource: ViewModifier {
    let sectionID: String?
    let prefix: String

    @ViewBuilder func body(content: Content) -> some View {
        if let sectionID {
            content.onDrag { NSItemProvider(object: (prefix + sectionID) as NSString) }
        } else {
            content
        }
    }
}

/// A sidebar section's header, drawn as the section's first row rather than as the List's section
/// header. Cantrip.app links against the macOS 14 SDK, and for such apps macOS treats every sidebar
/// section header as collapsible: on hover it adds its own collapse button at the right edge, which
/// squeezes the header (the + jumps left) and stays clickable even when `.collapsible(false)` hides
/// it. As a row there is nothing for the system to add. Same size and colour as a section header.
private struct MacSidebarHeaderRow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.semibold))
            .selectionDisabled()
            .accessibilityAddTraits(.isHeader)
    }
}
