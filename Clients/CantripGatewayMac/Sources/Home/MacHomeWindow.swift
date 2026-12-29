import AppKit
import SwiftUI

/// Cantrip Home for the Mac: the iOS Home lane (Chat, Tasks, Artifacts, Background) and every
/// project tab in a sidebar window. All state and networking come from the shared Hermes model
/// objects; an open tab uses the same `.cantrip` lane as a tab opened from iOS Home's drawer.
struct MacHomeWindow: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var navigation: MacHomeNavigation
    @ObservedObject var directLocal: DirectLocalChat
    @StateObject private var vm: ChatViewModel
    @StateObject private var usageModel = CopilotUsageModel()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("hermes.paused") private var paused = false
    @AppStorage(CantripMascotName.storageKey) private var mascotName = ""
    @State private var showingMaintenance = false
    @State private var confirmingDirectLocalClear = false
    /// Plain state, not observed here: only the top bar's title redraws when the window resizes.
    @State private var topBar = MacHomeTopBarMetrics()

    init(env: HermesEnv, remote: CantripRemoteModel, voice: VoiceController, navigation: MacHomeNavigation,
         directLocal: DirectLocalChat) {
        // Home (with its tabs) is the Mac's only lane; HermesEnv always launches into it. Forcing
        // it here would undo an open tab, since SwiftUI re-runs this init whenever env changes.
        navigation.attach(env: env, remote: remote)
        self.env = env
        self.remote = remote
        self.voice = voice
        self.navigation = navigation
        self.directLocal = directLocal
        _vm = StateObject(wrappedValue: ChatViewModel(env: env, remote: remote, voice: voice))
    }

    private var canvasSurface: Color { CantripHomeTheme.canvasSurface(for: colorScheme) }
    private var hairlineColor: Color { CantripHomeTheme.hairline(for: colorScheme) }

    var body: some View {
        NavigationSplitView {
            MacHomeSidebar(env: env, remote: remote, voice: voice, navigation: navigation) {
                navigation.sheet = .mascot
            }
            .navigationSplitViewColumnWidth(min: 254, ideal: 268, max: 320)
            .scrollEdgeEffectHidden(true, for: .top)
        } detail: {
            // Keep the detail column's min/max size invariant across Inspector toggles so
            // `NavigationSplitView`'s `SplitViewChildController` never re-enters
            // `hostingView(_:didUpdateMinSize:maxSize:)` -> `_postWindowNeedsUpdateConstraints`
            // in an AppKit display-cycle loop, and avoid animating nested `NSHostingView` frames.
            Color.clear
                .frame(minWidth: 460, maxWidth: .infinity, minHeight: 400, maxHeight: .infinity)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { topBar.setDetailFrame($0) }
                .overlay {
                    HStack(spacing: 0) {
                        NavigationStack { detail }
                            .id(navigation.showingFamiliar ? "familiar" : navigation.showingDirectLocal ? "directLocal" : isTabOpen ? "tab" : navigation.section.rawValue)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .scrollEdgeEffectHidden(true, for: .top)
                        if navigation.showingInspector, !navigation.showingDirectLocal, !navigation.showingFamiliar {
                            Rectangle()
                                .fill(hairlineColor)
                                .frame(width: 1)
                            if let agent = remote.selectedAgent, isTabOpen {
                                CantripAgentInspectorView(
                                    remote: remote,
                                    agent: agent,
                                    segment: $navigation.agentInspectorSegment,
                                    inspectedActivityMessageID: $navigation.inspectedActivityMessageID,
                                    onEditProfile: { navigation.editingAgent = agent },
                                    onOpenRuleLibrary: { navigation.sheet = .ruleLibrary },
                                    onOpenSpace: { id in navigation.openSpace(id) },
                                    onSelectAgent: { id in navigation.openAgent(id) },
                                    onClose: { navigation.showingInspector = false }
                                )
                                .frame(width: CantripHomeTheme.inspectorIdealWidth)
                            } else {
                                CantripHomeInspectorView(
                                    remote: remote,
                                    segment: $navigation.inspectorSegment,
                                    selectedSpaceID: $navigation.inspectorSpaceID,
                                    inspectedActivityMessageID: $navigation.inspectedActivityMessageID,
                                    onOpenTab: { navigation.openTab($0) },
                                    onOpenHomeChat: { navigation.openChat(prefill: $0) },
                                    onSendToHomeChat: { navigation.sendToHomeChat($0) },
                                    onOpenBackground: { sessionID in
                                        if let sessionID {
                                            navigation.openRun(sessionID, remote: remote)
                                        } else {
                                            navigation.showBackground()
                                        }
                                    },
                                    onOpenTasks: { navigation.showHome(.tasks) },
                                    onOpenSpaceFullScreen: { id in navigation.openSpace(id) },
                                    onClose: { navigation.showingInspector = false }
                                )
                                .frame(width: CantripHomeTheme.inspectorIdealWidth)
                            }
                        }
                    }
                }
            // Clip scrolled transcript/inspector content strictly below the transparent top bar.
            .clipped()
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(hairlineColor)
                    .frame(height: 1)
                    .allowsHitTesting(false)
            }
            .background(canvasSurface, ignoresSafeAreaEdges: .all)
            .toolbar(removing: .title)
            .toolbar { toolbar }
            .toolbarBackground(canvasSurface, for: .windowToolbar)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .scrollEdgeEffectHidden(true, for: .top)
        }
        .background(
            MacHomeWindowChrome(
                windowTitle: detailNavigationTitle,
                isDark: colorScheme == .dark,
                canvasColor: NSColor(canvasSurface),
                sidebarColor: NSColor(CantripHomeTheme.sidebarSurface(for: colorScheme))
            )
        )
        .modifier(CantripApprovalOpener(remote: remote) {
            navigation.showingDirectLocal = false
            navigation.showingFamiliar = false
            navigation.agentInspectorSegment = .live
            navigation.openInspector(.live)
        })
        .background(MacHomeTopBarOverflowGuard(metrics: topBar, remote: remote, navigation: navigation))
        .toolbar(removing: .title)
        .toolbarBackground(canvasSurface, for: .windowToolbar)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .frame(minWidth: 760, minHeight: 540)
        .focusedSceneValue(\.startFreshTabID, startFreshTabID)
        .modifier(MacHomeSheets(remote: remote, voice: voice, navigation: navigation, vm: vm,
                                usageModel: usageModel, directLocal: directLocal))
        .cantripPersonalMascot(remote.privateMascot)
        .cantripHostMascot(remote.hostMascot)
        .confirmationDialog("Clear the local conversation?", isPresented: $confirmingDirectLocalClear) {
            Button("Clear Conversation", role: .destructive) { directLocal.clear() }
        } message: {
            Text("This deletes it from this Mac. It was never synced, so there is no other copy.")
        }
        .onOpenURL { url in
            if let pairing = CantripPairingLink.parse(url) { navigation.showPairing(pairing) }
        }
        .onChange(of: showingMaintenance) { _, showing in
            if showing {
                navigation.sheet = .maintenance
                showingMaintenance = false
            }
        }
        .onAppear {
            remote.defaultDestinationOnServerSwitch = .home
            navigation.chat = vm
            setActive(scenePhase)
            remote.setFrontmost(NSApplication.shared.isActive)
            #if DEBUG
            if UserDefaults.standard.bool(forKey: "CantripUITestInspector") {
                if let raw = UserDefaults.standard.string(forKey: "CantripUITestInspectorSegment"),
                   let seg = CantripInspectorSegment(rawValue: raw) {
                    navigation.inspectorSegment = seg
                }
                navigation.showingInspector = true
            }
            #endif
        }
        .onChange(of: scenePhase) { _, phase in setActive(phase) }
        // Behind other apps Home still updates, every 15 s instead of every 1.5-5 s.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            remote.setFrontmost(true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            remote.setFrontmost(false)
        }
        .onChange(of: env.executionLane) { _, lane in vm.switchLane(to: lane) }
        .onChange(of: vm.sending) { _, sending in
            // A tab or Home picked while a send (or image upload) was in flight opens after it.
            if !sending, env.executionLane != vm.activeLane { vm.switchLane(to: env.executionLane) }
        }
        .onChange(of: remote.transcriptRevision) { _, _ in vm.syncRemoteTranscript() }
        .onChange(of: remote.selectedSessionID) { _, _ in
            vm.syncRemoteTranscript()
            Task { await remote.refreshBrowserStatus() }
        }
        // Opening a tab here clears its alerts from the app icon badge on paired iPhones.
        .onChange(of: visibleTabID, initial: true) { _, id in remote.setVisibleTab(id) }
        .onChange(of: remote.selectedServerID) { _, _ in
            vm.leaveVoiceMode()
            vm.remoteDeliveryMode = .auto
            navigation.closeAll()
            guard !remote.suppressAutoHomeForNotification else {
                vm.syncRemoteTranscript()
                return
            }
            navigation.showHome(.chat)
            let load = remote.showHome()
            vm.syncRemoteTranscript()
            if let load {
                Task {
                    await remote.loadHome(load)
                    vm.syncRemoteTranscript()
                }
            }
        }
        .onChange(of: remote.notificationNavigationID) { _, _ in
            navigation.closeAll()
            vm.leaveVoiceMode()
            vm.syncRemoteTranscript()
            // A background run's request opens Home's Background list on that run.
            if remote.homeBackgroundFocus != nil {
                DispatchQueue.main.async { navigation.showingBackground = true }
            }
        }
        .onChange(of: remote.homeBackgroundFocus) { _, focus in
            if focus != nil { navigation.showingBackground = true }
        }
        .onChange(of: paused) { _, isPaused in
            guard isPaused else { return }
            remote.cancelVideoUpload()
            voice.stopListening(finalize: false)
            voice.stopSpeaking()
            if navigation.sheet == .voiceMode { navigation.sheet = nil }
        }
    }

    /// The lane the chat actually shows; a requested switch waits for an in-flight send.
    private var isTabOpen: Bool { vm.activeLane == .cantrip }

    private var detailNavigationTitle: String {
        if navigation.showingFamiliar { return "Familiar" }
        if navigation.showingDirectLocal { return "Local Model" }
        if isTabOpen {
            return remote.selectedSession?.title
                ?? remote.sessions.first(where: { $0.id == remote.selectedSessionID })?.title
                ?? "Tab"
        }
        if navigation.section == .chat {
            return CantripMascotName.display(mascotName)
        }
        return navigation.section.title
    }

    /// What the agent is doing, else an open tab's folder. The backend and context use aren't
    /// repeated here: the composer's model chip and Model Settings show them.
    private var detailNavigationSubtitle: String {
        if navigation.showingDirectLocal { return "On this Mac · not synced" }
        if paused { return "Agent paused" }
        if vm.isWorking { return vm.runStatusText ?? "Working…" }
        if !remote.isConnected { return remote.connectionLabel }
        if isTabOpen, let folder = remote.selectedSession?.workdir, !folder.isEmpty {
            return (folder as NSString).abbreviatingWithTildeInPath
        }
        return ""
    }

    /// The tab on screen (a project tab, or Home's chat).
    private var visibleTabID: String? {
        if navigation.showingDirectLocal { return nil }
        if isTabOpen { return remote.selectedSessionID }
        return navigation.section == .chat ? CantripHomeIdentity.sessionID : nil
    }

    /// The open tab (or Home's chat), while the menu bar's Start Fresh can run on it.
    private var startFreshTabID: String? {
        guard let id = visibleTabID, let session = remote.selectedSession, session.id == id, !remote.isMutating,
              CantripStartFresh.support(for: session) == true, !CantripStartFresh.isBusy(session)
        else { return nil }
        return session.id
    }

    @ViewBuilder private var detail: some View {
        if navigation.showingFamiliar {
            MacFamiliarAtmosphereView(remote: remote, navigation: navigation)
        } else if navigation.showingDirectLocal {
            MacDirectLocalView(chat: directLocal, remote: remote) {
                navigation.showingDirectLocalSettings = true
            }
        } else if isTabOpen {
            MacHomeChatView(remote: remote, vm: vm, voice: voice, navigation: navigation,
                            slashCommands: remote.slashCommands, isTab: true)
        } else {
            homeSection
        }
    }

    @ViewBuilder private var homeSection: some View {
        switch navigation.section {
        case .chat:
            MacHomeChatView(remote: remote, vm: vm, voice: voice, navigation: navigation,
                            slashCommands: remote.slashCommands)
        case .tasks:
            CantripHomeTasksView(
                remote: remote,
                openChat: { navigation.openChat(prefill: $0) },
                openRun: { navigation.openRun($0, remote: remote) },
                showChat: { navigation.showHome(.chat) }
            )
        case .spaces:
            CantripHomeSpacesView(
                remote: remote,
                openChat: { navigation.openChat(prefill: $0) },
                sendToChat: { navigation.sendToHomeChat($0) },
                launchedSpaceID: $navigation.launchedSpaceID
            )
        case .artifacts:
            CantripHomeArtifactsView(remote: remote, openChat: { navigation.openChat(prefill: $0) })
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            inlineHeaderTitle
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarItem(placement: .automatic) {
            Spacer(minLength: 8)
        }
        .sharedBackgroundVisibility(.hidden)

        if navigation.showingDirectLocal {
            directLocalToolbar
        } else if isTabOpen {
            tabToolbar
        } else {
            homeToolbar
        }
    }

    private var isSelectedTabWaiting: Bool {
        isTabOpen && !navigation.showingDirectLocal && !navigation.showingFamiliar
            && !paused && !vm.isWorking && remote.isConnected
            && remote.selectedSession?.isWaitingOnWait == true
    }

    /// Single-line inline title and a muted detail, aligned vertically with the window traffic
    /// lights (Concept 1). `MacHomeTopBarTitle` keeps it beside the buttons, however long it is.
    private var inlineHeaderTitle: some View {
        MacHomeTopBarTitle(metrics: topBar, title: detailNavigationTitle, detail: detailNavigationSubtitle) {
            if isSelectedTabWaiting {
                HStack(spacing: 4) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Waiting")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(CantripHomeTheme.waitingIndigo)
                .help(remote.selectedSession?.activeWaitSummary() ?? "Waiting on an active wait")
                .accessibilityIdentifier("home.header.waiting")
            }
        }
    }

    /// Direct local mode: its settings and conversation; nothing here talks to the paired host.
    @ToolbarContentBuilder private var directLocalToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            MacHomeTopBarButtons(metrics: topBar) {
                HStack(spacing: 6) {
                    Button {
                        navigation.showingDirectLocalSettings = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 12, weight: .medium))
                            MacHomeTopBarButtonTitle("Settings")
                        }
                        .foregroundStyle(Color.primary.opacity(0.84))
                        .padding(.horizontal, 10)
                        .frame(height: 27)
                        .background(
                            CantripHomeTheme.toolbarPillFill(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(CantripHomeTheme.toolbarPillBorder(for: colorScheme), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Local model server, model, context and system prompt")
                    .accessibilityLabel("Local Model Settings")
                    moreMenu
                }
                .padding(.trailing, 4)
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// A project tab: Stop (when working), Background, Inspector toggle, Terminal, and More menu.
    /// Delivery mode and Model/Backend controls live cleanly inside the floating composer card.
    /// Short of room, the labelled buttons show only their icons (`MacHomeTopBarButtons`).
    @ToolbarContentBuilder private var tabToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            MacHomeTopBarButtons(metrics: topBar) {
                HStack(spacing: 6) {
                    if let session = remote.selectedSession {
                        CantripTabStatePill(session: session)
                        CantripTabRunControls(remote: remote, session: session, compact: false)
                    }
                    CantripStopButton(
                        session: remote.selectedSession,
                        isConnected: remote.isConnected,
                        isMutating: remote.isMutating,
                        isStopping: remote.stoppingSessionID != nil
                            && remote.stoppingSessionID == remote.selectedSessionID,
                        onStop: vm.stopRemote
                    )
                    .disabled(vm.sending)
                    if let agent = remote.selectedAgent {
                        Button {
                            navigation.editingAgent = agent
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.system(size: 12, weight: .medium))
                                MacHomeTopBarButtonTitle("Edit Profile")
                            }
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(CantripHomeTheme.toolbarPillFill(for: colorScheme), in: Capsule())
                            .overlay(Capsule().strokeBorder(CantripHomeTheme.toolbarPillBorder(for: colorScheme), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .help("Edit this agent's profile")
                        .accessibilityLabel("Edit Profile")
                        .accessibilityIdentifier("toolbar.agent.editProfile")
                    }
                    if CantripBrowserPreviewLogic.shouldShowToolbarInspectButton(
                        session: remote.selectedSession,
                        browserStatus: remote.browserStatus
                    ) {
                        inspectPageToolbarButton
                    }
                    if remote.agentWindowCount > 0 { agentWindowsToolbarButton }
                    backgroundToolbarButton
                    inspectorToolbarButton
                    terminalToolbarButton
                    moreMenu
                }
                .padding(.trailing, 4)
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    @ToolbarContentBuilder private var homeToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            MacHomeTopBarButtons(metrics: topBar) {
                HStack(spacing: 6) {
                    if remote.agentWindowCount > 0 { agentWindowsToolbarButton }
                    backgroundToolbarButton
                    inspectorToolbarButton
                    terminalToolbarButton
                    moreMenu
                }
                .padding(.trailing, 4)
            }
        }
        .sharedBackgroundVisibility(.hidden)
    }

    /// Only while agents use Mac apps: the bar has little room, and More always has the entry.
    private var agentWindowsToolbarButton: some View {
        let count = remote.agentWindowCount
        return Button { remote.showingAgentWindows = true } label: {
            HStack(spacing: 5) {
                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(CantripHomeTheme.workingAmber)
                MacHomeTopBarButtonTitle("Windows")
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(Color.black)
                    .padding(.horizontal, 5)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(CantripHomeTheme.workingAmber, in: Capsule())
            }
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(CantripHomeTheme.toolbarPillFill(for: colorScheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(CantripHomeTheme.workingAmber.opacity(0.35), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("Mac apps agents are using in the background")
        .accessibilityLabel(CantripAgentWindowsView.title)
        .accessibilityValue("\(count) open")
        .accessibilityIdentifier("home.agentWindows")
    }

    private var backgroundToolbarButton: some View {
        let activeCount = backgroundCount
        let inputCount = backgroundInputCount
        let highlighted = inputCount > 0 || activeCount > 0
        return Button {
            navigation.showBackground()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(highlighted ? CantripHomeTheme.workingAmber : Color.primary.opacity(0.80))
                MacHomeTopBarButtonTitle("Background")
                    .foregroundStyle(highlighted ? Color.primary : Color.primary.opacity(0.82))
                if inputCount > 0 {
                    Text("?")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(CantripHomeTheme.workingAmber, in: Capsule())
                } else if activeCount > 0 {
                    Text(activeCount > 9 ? "9+" : "\(activeCount)")
                        .font(.system(size: 10.5, weight: .bold))
                        .monospacedDigit()
                        .foregroundStyle(Color.black)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(CantripHomeTheme.workingAmber, in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                CantripHomeTheme.toolbarPillFill(for: colorScheme),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        highlighted ? CantripHomeTheme.workingAmber.opacity(0.35)
                            : CantripHomeTheme.toolbarPillBorder(for: colorScheme),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help("Background tasks and scheduled runs (⌘B)")
        .accessibilityLabel("Background")
        .accessibilityValue(inputCount > 0
            ? "\(inputCount) \(inputCount == 1 ? "needs" : "need") your input"
                + (activeCount > 0 ? ", \(activeCount) running" : "")
            : activeCount == 0 ? "Nothing running" : "\(activeCount) running")
        .accessibilityIdentifier("home.background")
    }

    private var inspectPageToolbarButton: some View {
        let active = remote.showingBrowserInspector
        return Button {
            remote.openBrowserInspector(for: remote.selectedSessionID)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(active ? CantripHomeTheme.accentSky : Color.primary.opacity(0.82))
                MacHomeTopBarButtonTitle("Inspect Page")
                    .foregroundStyle(active ? CantripHomeTheme.accentSky : Color.primary.opacity(0.84))
            }
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                CantripHomeTheme.toolbarPillFill(for: colorScheme, active: active),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        CantripHomeTheme.toolbarPillBorder(for: colorScheme, active: active),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help("Inspect the current Agent Chrome page, pick DOM elements, and capture console/network errors")
        .accessibilityLabel("Inspect Page")
        .accessibilityIdentifier("home.browser.inspect")
    }

    private var inspectorToolbarButton: some View {
        let attention = CantripInspectorState.attentionCount(
            sessions: remote.sessions,
            homeSummary: remote.currentHomeSummary,
            background: remote.homeBackground,
            approvals: remote.openApprovals.count,
            prompts: remote.openPrompts
        )
        let active = navigation.showingInspector
        return Button {
            navigation.toggleInspector()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(active ? CantripHomeTheme.accentSky : Color.primary.opacity(0.82))
                MacHomeTopBarButtonTitle("Inspector")
                    .foregroundStyle(
                        active
                            ? (colorScheme == .dark ? Color(red: 0.576, green: 0.773, blue: 0.992) : CantripHomeTheme.accentBlue)
                            : Color.primary.opacity(0.82)
                    )
                if !active { CantripInspectorCountBadge(count: attention, inline: true) }
            }
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                CantripHomeTheme.toolbarPillFill(for: colorScheme, active: active),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        CantripHomeTheme.toolbarPillBorder(for: colorScheme, active: active),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(active ? "Hide Inspector (⌘])" : "Show Inspector — Live, Spaces & Terminal (⌘])")
        .accessibilityLabel(active ? "Hide Inspector" : "Show Inspector")
        .accessibilityValue(CantripInspectorCountBadge.spoken(attention))
        .accessibilityIdentifier("home.inspector.toggle")
    }

    private var terminalToolbarButton: some View {
        let active = navigation.showingInspector && navigation.inspectorSegment == .terminal
        return Button {
            navigation.toggleTerminalInspector()
        } label: {
            Image(systemName: "apple.terminal")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(active ? CantripHomeTheme.accentSky : Color.primary.opacity(0.82))
                .frame(width: 28, height: 27)
                .background(
                    CantripHomeTheme.toolbarPillFill(for: colorScheme, active: active),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            CantripHomeTheme.toolbarPillBorder(for: colorScheme, active: active),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(remote.selectedSession == nil)
        .help(active ? "Hide Terminal (⌃`)" : "Toggle Terminal (⌃`)")
        .accessibilityLabel(active ? "Hide Terminal" : "Terminal")
        .accessibilityIdentifier("home.terminal.toggle")
    }

    /// The one More menu in every toolbar: the open tab's actions (or Home's model and
    /// conversation, or the local model's), the agent, then Back to Home and Settings. Memory,
    /// Usage Limits, the mascot and the Mac's updates are in Settings; Builds is in View.
    private var moreMenu: some View {
        Menu {
            if navigation.showingDirectLocal {
                Section("Local model") {
                    Button("Local Model Settings…", systemImage: "slider.horizontal.3") {
                        navigation.showingDirectLocalSettings = true
                    }
                    Button("Clear Conversation…", systemImage: "trash", role: .destructive) {
                        confirmingDirectLocalClear = true
                    }
                    .disabled(directLocal.messages.isEmpty || directLocal.isReplying)
                }
            } else if isTabOpen, let session = remote.selectedSession,
                      remote.sessions.contains(where: { $0.id == session.id }) {
                CantripTabActions(
                    model: remote, session: session,
                    onRename: { navigation.renamingTab = session },
                    onClose: { navigation.closeTab(session.id) },
                    onOpenTab: { navigation.openTab($0) }
                )
            } else if let session = remote.selectedSession {
                Section("Model & conversation") {
                    Button("Model Settings…", systemImage: "slider.horizontal.3") {
                        remote.modelSettingsSession = remote.selectedSession
                    }
                    .disabled(remote.isMutating)
                    CantripStartFreshMenuItem(
                        model: remote, sessionID: session.id, support: CantripStartFresh.support(for: session),
                        isDisabled: remote.isMutating || CantripStartFresh.isBusy(session)
                    )
                    if session.isLocalPrivate != true {
                        Button("Inspect Page", systemImage: "viewfinder") {
                            remote.openBrowserInspector(for: session.id)
                        }
                    }
                }
            }
            if !navigation.showingDirectLocal, remote.selectedSession?.canResume == true {
                Button("Resume", systemImage: "play") {
                    Task {
                        _ = await remote.resume()
                        vm.syncRemoteTranscript()
                    }
                }
                .disabled(remote.isMutating)
            }
            // Pause Agent is app-wide (Settings, the app menu and the Dock menu); Voice Mode opens
            // from the composer's microphone and Tab › Voice Mode (⇧⌘V).
            Section {
                if !navigation.showingDirectLocal {
                    Button("Background Runs…", systemImage: "gearshape.2") {
                        navigation.showingBackground = true
                    }
                    Button("Background Windows…", systemImage: "macwindow.on.rectangle") {
                        remote.showingAgentWindows = true
                    }
                    .disabled(!remote.isConfigured)
                    Button(navigation.showingInspector && navigation.inspectorSegment == .terminal
                           ? "Hide Terminal" : "Terminal", systemImage: "apple.terminal") {
                        navigation.toggleTerminalInspector()
                    }
                    .disabled(remote.selectedSession == nil)
                }
                if navigation.showingDirectLocal || isTabOpen {
                    Button("Back to Home", systemImage: "house") { navigation.showHome() }
                }
                MacSettingsLink { Label("Settings…", systemImage: "gearshape") }
            }
        } label: {
            Image(systemName: paused ? "pause.circle" : "ellipsis")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(paused ? CantripHomeTheme.workingAmber : Color.primary.opacity(0.82))
                .frame(width: 28, height: 27)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: 28, height: 27)
        .background(
            CantripHomeTheme.toolbarPillFill(for: colorScheme),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(CantripHomeTheme.toolbarPillBorder(for: colorScheme), lineWidth: 1)
        )
        .help(paused ? "More — agent paused" : "More")
        .accessibilityLabel("More")
        .accessibilityIdentifier(navigation.showingDirectLocal ? "directLocal.menu" : isTabOpen ? "tab.menu" : "home.menu")
    }

    /// Background-run requests waiting on the user (same rule as iOS Home's header).
    private var backgroundInputCount: Int {
        guard remote.selectedSession?.isCantripHome == true else { return 0 }
        return remote.selectedSession?.backgroundInputCount
            ?? (remote.homeBackground?.runs.filter(\.needsInput).count ?? 0)
    }

    private var backgroundCount: Int {
        guard remote.selectedSession?.isCantripHome == true else { return 0 }
        return CantripHomeBackgroundCount.active(
            transcript: remote.selectedSession?.transcript ?? [], session: remote.selectedSession
        )
    }

    /// macOS keeps visible windows "active" even when another app is frontmost, so Home
    /// keeps updating on screen (slower; see setFrontmost); a hidden or minimized-only app
    /// stops polling.
    private func setActive(_ phase: ScenePhase) {
        #if CANTRIP_EMBEDDED
        // Inside Cantrip.app the window has no SwiftUI scene, so its phase reads as background;
        // the plug-in starts and stops polling as the window opens and closes instead.
        let active = true
        #else
        let active = phase != .background
        #endif
        remote.setAppActive(active)
        vm.setAppActive(active)
    }
}

/// Whether a Home view presents the sheets the shared `CantripRemoteModel` asks for (a tab's model
/// settings, input requests, MCP servers, skills, Mac access, sections). Inside Cantrip.app the
/// ⌥Space panel and the Home window show the same model, so only the one in front presents them.
private struct MacPresentsRemoteSheetsKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var macPresentsRemoteSheets: Bool {
        get { self[MacPresentsRemoteSheetsKey.self] }
        set { self[MacPresentsRemoteSheetsKey.self] = newValue }
    }
}

/// Home's sheets: its own (`navigation`: Background, rename, usage, memory, voice mode, queue…)
/// and the ones the model asks for, which follow `macPresentsRemoteSheets`. The Home window and
/// Cantrip's ⌥Space panel both use it.
struct MacHomeSheets: ViewModifier {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var navigation: MacHomeNavigation
    @ObservedObject var vm: ChatViewModel
    @ObservedObject var usageModel: CopilotUsageModel
    @ObservedObject var directLocal: DirectLocalChat
    @Environment(\.macPresentsRemoteSheets) private var presentsRemote

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $navigation.showingBackground) {
                CantripHomeBackgroundView(
                    remote: remote, openLog: { navigation.openBackgroundLog() }, openSession: nil,
                    openTab: { navigation.openTab($0) }
                )
                .macSheetFrame(width: 620, height: 640)
            }
            .sheet(item: $navigation.renamingTab) { session in
                CantripTabRenameSheet(model: remote, session: session)
                    .macSheetFrame(width: 420, height: 220)
            }
            .sheet(item: $navigation.sheet, content: sheet)
            .sheet(isPresented: $navigation.showingDirectLocalSettings) {
                MacDirectLocalSettingsView(chat: directLocal) { navigation.showingDirectLocalSettings = false }
                    .macSheetFrame(width: 640, height: 760)
            }
            .cantripSectionPrompt(model: remote, isEnabled: presentsRemote)
            .sheet(item: presentsRemote ? $remote.modelSettingsSession : .constant(nil)) { session in
                CantripSessionSettingsView(model: remote, session: session, identity: remote.usageIdentity)
                    .macSheetFrame()
            }
            .sheet(item: presentsRemote ? $remote.inputRequestsSession : .constant(nil)) { session in
                CantripInputRequestsView(model: remote, session: session)
                    .macSheetFrame()
            }
            .sheet(isPresented: presentsRemote ? $remote.showingMCPServers : .constant(false)) {
                CantripMCPServersView(remote: remote, tabID: remote.mcpServersTab)
                    .frame(minWidth: 520, minHeight: 560)
            }
            .sheet(isPresented: presentsRemote ? $remote.showingSkills : .constant(false)) {
                CantripSkillsView(remote: remote)
                    .frame(minWidth: 520, minHeight: 560)
            }
            .sheet(isPresented: presentsRemote ? $remote.showingMacAccess : .constant(false)) {
                NavigationStack { CantripMacAccessView(remote: remote) }
                    .macSheetFrame(width: 760, height: 620)
            }
            .sheet(isPresented: presentsRemote ? $remote.showingAgentWindows : .constant(false)) {
                NavigationStack { CantripAgentWindowsView(remote: remote) { id in
                    if id == remote.homeSummary?.id { navigation.showHome() } else { navigation.openTab(id) }
                } }
                    .macSheetFrame(width: 860, height: 660)
            }
            .sheet(item: $navigation.pairing) { prompt in
                CantripPairingView(prompt: prompt, model: remote) { _ in navigation.pairing = nil }
                    .macSheetFrame(width: 520, height: prompt.link == nil ? 260 : 600)
            }
            .sheet(item: $navigation.editingAgent) { agent in
                CantripAgentProfileEditorView(
                    remote: remote,
                    agent: agent,
                    onOpenRuleLibrary: {
                        navigation.editingAgent = nil
                        navigation.sheet = .ruleLibrary
                    },
                    onDeleted: { navigation.showHome(.chat) },
                    onDismiss: { navigation.editingAgent = nil }
                )
                .macSheetFrame(width: 560, height: 640)
            }
    }

    @ViewBuilder private func sheet(_ sheet: MacHomeSheet) -> some View {
        switch sheet {
        case .usage:
            CopilotUsageView(model: usageModel, remote: remote)
                .macSheetFrame()
                .task {
                    usageModel.useSource(remote.usageIdentity)
                    await usageModel.refresh { try await remote.copilotUsage() }
                }
        case .memory:
            CantripMemoryView(remote: remote).macSheetFrame(width: 720, height: 680)
        case .builds:
            GitHubBuildsView(remote: remote).macSheetFrame(width: 720, height: 680)
        case .mascot:
            CantripMascotCustomizationView().macSheetFrame(width: 560, height: 680)
        case .maintenance:
            CantripMaintenanceSheet(remote: remote).macSheetFrame()
        case .voiceMode:
            VoiceModeView(
                voice: voice,
                vm: vm,
                onClose: { navigation.sheet = nil },
                isLocalPrivate: remote.selectedSession?.isLocalPrivate == true
            )
            .cantripPersonalMascot(remote.privateMascot)
            .cantripHostMascot(remote.hostMascot)
            .macSheetFrame(width: 520, height: 620)
            .onDisappear { vm.leaveVoiceMode() }
        case .queue:
            if let sessionID = remote.selectedSessionID {
                CantripQueueView(remote: remote, sessionID: sessionID).macSheetFrame()
            }
        case .backgroundTasks:
            if let sessionID = remote.selectedSessionID {
                CantripBackgroundTasksView(remote: remote, sessionID: sessionID)
                    .macSheetFrame(width: 620, height: 560)
            }
        case .agentCreator:
            CantripAgentCreatorView(
                remote: remote,
                onOpenRuleLibrary: { navigation.sheet = .ruleLibrary },
                onCreated: { created in navigation.openAgent(created.id) },
                onDismiss: { navigation.sheet = nil }
            )
            .macSheetFrame(width: 900, height: 640)
        case .ruleLibrary:
            CantripSharedRuleLibraryView(remote: remote) {
                navigation.sheet = nil
            }
            .macSheetFrame(width: 560, height: 640)
        }
    }
}

extension View {
    /// iOS sheets size to the screen; macOS sheets size to their content, so give the
    /// shared sheets a comfortable window-sized frame.
    func macSheetFrame(width: CGFloat = 600, height: CGFloat = 600) -> some View {
        frame(minWidth: min(width, 480), idealWidth: width, minHeight: min(height, 420), idealHeight: height)
    }
}

/// Synchronizes the hosting `NSWindow`'s titlebar chrome so the detail top bar blends seamlessly
/// with the chat canvas (no contrasting gray slab in Dark or Light appearance) while keeping
/// native unified traffic lights, window drag, toolbar buttons, and `NavigationStack` back support.
struct MacHomeWindowChrome: NSViewRepresentable {
    let windowTitle: String
    let isDark: Bool
    let canvasColor: NSColor
    let sidebarColor: NSColor

    func makeNSView(context: Context) -> ChromeObserverView {
        let view = ChromeObserverView()
        view.apply = { [weak view] window in
            Self.configure(window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)
            view?.applied = Applied(window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)
        }
        return view
    }

    func updateNSView(_ view: ChromeObserverView, context: Context) {
        view.apply = { [weak view] window in
            Self.configure(window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)
            view?.applied = Applied(window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)
        }
        if let window = view.window {
            Self.update(view, window: window, title: windowTitle, isDark: isDark, canvasColor: canvasColor)
        }
    }

    /// What `configure` last set, and on which window.
    struct Applied: Equatable {
        let window: ObjectIdentifier
        let title: String
        let isDark: Bool
        let canvasColor: NSColor

        init(window: NSWindow, title: String, isDark: Bool, canvasColor: NSColor) {
            self.window = ObjectIdentifier(window)
            self.title = title
            self.isDark = isDark
            self.canvasColor = canvasColor
        }
    }

    /// A root pass of the Home window. SwiftUI runs one for every change the window's root reads,
    /// and each used to set the window's background again, which makes AppKit redraw the window.
    /// With the same title, appearance and canvas colour as last time on this window, nothing is
    /// set: the rest of `configure` only reads and corrects what something else changed.
    @MainActor
    static func update(_ view: ChromeObserverView, window: NSWindow, title: String, isDark: Bool, canvasColor: NSColor) {
        let wanted = Applied(window: window, title: title, isDark: isDark, canvasColor: canvasColor)
        configure(
            window: window, title: title, isDark: isDark, canvasColor: canvasColor,
            settingBackground: view.applied != wanted
        )
        view.applied = wanted
    }

    @MainActor
    static func configure(
        window: NSWindow, title: String, isDark: Bool, canvasColor: NSColor, settingBackground: Bool = true
    ) {
        if window.title != title { window.title = title }
        let desiredAppearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if window.appearance?.name != desiredAppearance?.name {
            window.appearance = desiredAppearance
        }
        if !window.styleMask.contains(.fullSizeContentView) {
            window.styleMask.insert(.fullSizeContentView)
        }
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
        if window.toolbarStyle != .unified { window.toolbarStyle = .unified }
        if window.toolbar?.showsBaselineSeparator == true { window.toolbar?.showsBaselineSeparator = false }
        if settingBackground { window.backgroundColor = canvasColor }
        if let rootVC = window.contentViewController {
            clearSplitTitlebarSeparators(in: rootVC)
        }
        ensureTitlebarAboveContentView(in: window)
    }

    /// AppKit can leave `contentView` ordered above `NSTitlebarContainerView` inside `NSThemeFrame`
    /// when attaching an `NSHostingController` with bridged toolbars to a `.fullSizeContentView`
    /// window, causing the full-bleed canvas background to cover and intercept clicks for the
    /// traffic lights, inline title, and top-right toolbar actions. Keep the titlebar above content.
    @MainActor
    static func ensureTitlebarAboveContentView(in window: NSWindow) {
        guard let contentView = window.contentView,
              let frameView = contentView.superview else { return }
        let subviews = frameView.subviews
        guard let contentIndex = subviews.firstIndex(of: contentView),
              let titlebarIndex = subviews.firstIndex(where: {
                  NSStringFromClass(type(of: $0)).contains("TitlebarContainer")
              }),
              titlebarIndex < contentIndex else { return }
        frameView.addSubview(subviews[titlebarIndex], positioned: .above, relativeTo: contentView)
    }

    @MainActor
    private static func clearSplitTitlebarSeparators(in controller: NSViewController) {
        if let split = controller as? NSSplitViewController {
            for item in split.splitViewItems where item.titlebarSeparatorStyle != .none {
                item.titlebarSeparatorStyle = .none
            }
        }
        for child in controller.children {
            clearSplitTitlebarSeparators(in: child)
        }
    }

    final class ChromeObserverView: NSView {
        var apply: ((NSWindow) -> Void)?
        /// Nil until the window was configured, and again on another window.
        var applied: Applied?
        private var windowObservers: [NSObjectProtocol] = []

        deinit {
            for token in windowObservers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            for token in windowObservers {
                NotificationCenter.default.removeObserver(token)
            }
            windowObservers.removeAll()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            apply?(window)
            let center = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didExitFullScreenNotification] {
                let token = center.addObserver(forName: name, object: window, queue: .main) { [weak self, weak window] _ in
                    MainActor.assumeIsolated {
                        guard let self, let window else { return }
                        self.apply?(window)
                    }
                }
                windowObservers.append(token)
            }
            // Re-apply on the next turn after NavigationSplitView finishes building its NSSplitViewController.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window else { return }
                self.apply?(window)
            }
        }
    }
}
