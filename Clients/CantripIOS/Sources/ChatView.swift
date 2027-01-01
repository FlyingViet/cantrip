import SwiftUI
import MarkdownUI

/// Quantized reading-column layout derived from the conversation container's width.
/// Equatable so continuous side-by-side sidebar drags on unfolded iPhone Duo (~645–951 pt) never
/// mutate root `ChatView` state or trigger redundant full-tree body rebuilds per frame.
struct ConversationReadingLayout: Equatable {
    let usesWideReadingColumn: Bool
    let isCompactWidth: Bool
    let horizontalMargin: CGFloat

    static let compact = ConversationReadingLayout(
        usesWideReadingColumn: false,
        isCompactWidth: false,
        horizontalMargin: 0
    )

    init(usesWideReadingColumn: Bool, isCompactWidth: Bool, horizontalMargin: CGFloat) {
        self.usesWideReadingColumn = usesWideReadingColumn
        self.isCompactWidth = isCompactWidth
        self.horizontalMargin = horizontalMargin
    }

    init(width: CGFloat) {
        // 620 pt keeps unfolded iPhone Duo landscape (~645–662 pt beside the 288 pt sidebar)
        // steadily in the wide reading column so opening/closing never flips `cantripProseMaxWidth`
        // or jumps content margins mid-slide.
        let wide = width >= 620
        self.usesWideReadingColumn = wide
        self.isCompactWidth = width > 0 && width < 380
        self.horizontalMargin = wide
            ? max(20, ((width - CantripHomeTheme.wideContentMaxWidth) / 2).rounded())
            : 0
    }
}

struct ChatView: View {
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.openURL) var openURL
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    /// Cantrip tabs' and Home's backend "/" commands, cached per session.
    @ObservedObject var slashCommands: BackendSlashCommandStore
    @StateObject var voice: VoiceController
    @StateObject var vm: ChatViewModel
    @ObservedObject var router = AppRouter.shared
    @State var input = ""
    @State var serverTextDrafts: [String: String] = [:]
    @State var imageDrafts: [String: [ChatImageAttachment]] = [:]
    @State var videoDrafts: [String: ChatVideoAttachment] = [:]
    @State var fileDrafts: [String: [ChatFileAttachment]] = [:]
    /// Tabs picked from the "@" suggestions, per draft (`remoteDraftKey`).
    @State var mentionDrafts: [String: [CantripTabMention]] = [:]
    /// Quote-reply target per session (`remoteDraftKey`), cleared once sent.
    @State var replyDrafts: [String: CantripMessageReplyDraft] = [:]
    @State var jumpToTurnID: UUID? = nil
    @State var jumpToTurnNonce = 0
    /// The composer's caret, for "@" suggestions.
    @State var composerSelection: TextSelection?
    /// The text as the field last reported it (typed), to tell the app's own edits apart.
    @State var fieldText = ""
    /// Escape hid the "@" suggestions for the "@" at this UTF-16 offset.
    @State var mentionDismissedAt: Int?
    @State var mentionHighlight: CantripMentionHighlight?
    @State var imageImportID: UUID?
    @State var composerPaste: ComposerPasteRequest?
    @State var submittingRemote = false
    @State var connectorPrompt: ConnectorPrompt?
    @State var imageSendError: String?
    @State var composerRevision = UUID()
    @State var chatAvailableHeight: CGFloat = 600
    /// Reported by `ChatDisplayObserver`; drives the iPhone Duo sidebar layout.
    @State var displayTraits = ChatDisplayTraits()
    @State var hingeStatus: CantripHingeStatus = .none
    @State var containerSize: CGSize = .zero
    @State var chatHeaderHeight: CGFloat = 0
    /// The window's top safe area (the status bar) without the header's inset.
    @State var windowTopInset: CGFloat = 0
    @State var showSettings = false
    @AppStorage("cantrip.ios.pairingOnboardingDeferred.v1") private var pairingOnboardingDeferred = false
    @State var settingsInitialPage: SettingsPage? = nil
    /// Collapsible right Inspector (Concept 2): side-by-side/overlay on iPad & unfolded Duo, sheet on iPhone/folded Duo.
    @State var showInspector = false
    @State var inspectorSegment: CantripInspectorSegment = .live
    @State var agentInspectorSegment: CantripAgentInspectorSegment = .profile
    @State var inspectorSpaceID: String? = nil
    @State var inspectedActivityMessageID: String? = nil
    @State var editingAgent: CantripSpecialistAgent? = nil
    @State var showingAgentCreator = false
    @State var showingRuleLibrary = false
    @State var conversationLayout = ConversationReadingLayout.compact
    /// The unfolded iPhone Duo's sidebar, closed by default for maximum width (matching Familiar).
    /// Saved, so folding, unfolding, rotating and the keyboard preserve the user's choice.
    @AppStorage("cantrip.duoSidebar.expanded") var duoSidebarOpen = false
    @State var showNewSpaceSheet = false
    @State var showVoiceMode = false
    @State var dictationInsertion: DictationInsertion?
    @State var handledDictationID: UUID?
    @State var showSkills = false
    @State var showQueue = false
    @State var showBackgroundTasks = false
    @State var showHomeBackground = false
    @State var showGitHubBuilds = false
    @State var showCantripMemory = false
    @State var showMascotCustomization = false
    @AppStorage(CantripMascotName.storageKey) var mascotName = ""
    @AppStorage(CantripMascotOutfit.storageKey) var mascotOutfit: CantripMascotOutfit = .starryPlush
    @State var showCantripMaintenance = false
    @State var showRemoteTabs = false
    /// The Duo sidebar slides over the chat (narrow window) rather than sitting beside it. Over the
    /// chat it has its own open state, closed at first and never saved, so a window that just got
    /// narrow (split screen) isn't covered by a sidebar left open full width.
    @State var duoSidebarOverlays = false
    @State var duoOverlaySidebarOpen = false
    @State var opensDrawerAfterReturningHome = false
    /// Held, not observed: the swipe publishes on every finger move, and only the
    /// `cantripTabBackSwipe` modifier draws from it. This view uses it in actions alone.
    @State var backTransition = CantripTabBackTransition()
    @State var homeSnapshotTask: Task<Void, Never>?
    /// The launch splash covers Home at first; no pictures until it has gone.
    @State var homeSnapshotsAllowedFrom = Date.distantFuture
    @State var showCopilotUsage = false
    @State var homeSection = CantripHomeSection.chat
    @State var launchedSpaceID: String?
    @State var isHomeSpaceOpen = false
    /// Active Space presented in the full-screen overlay across iPhone, iPhone Duo, and iPad so
    /// opening/closing never resizes the underlying screen and swipe-back returns to the exact prior screen.
    @State var openDuoSpaceID: String?
    @State var spaceDismissedBySwipe = false
    @State var renamingRemoteSession: CantripRemoteSession?
    @State var showRenameLocalTab = false
    @State var tabName = ""
    @FocusState var composerFocused: Bool
    /// Escape (hardware keyboard) hides the backend "/" list until the text changes.
    @State var backendSlashDismissedText: String?
    /// The row picked with the arrow keys, for the text it was picked on.
    @State var backendSlashHighlight: (text: String, index: Int)?
    @State var commands: [HermesCommand] = []
    @StateObject var menuUsageModel: CopilotUsageModel
    /// When paused, the app sends nothing — guards against unintentional requests
    /// (stray taps, ambient voice) that would otherwise burn the agent's budget.
    @AppStorage("hermes.paused") var paused = false

    /// Filtered "/" suggestions: shown while the user is typing a command name
    /// (starts with "/", no space yet).
    var suggestions: [HermesCommand] {
        guard input.hasPrefix("/"), !input.contains(" ") else { return [] }
        let q = input.lowercased()
        return Array(commands.filter { $0.command.lowercased().hasPrefix(q) }.prefix(6))
    }

    init(env: HermesEnv, remote: CantripRemoteModel) {
        _env = ObservedObject(wrappedValue: env)
        _remote = ObservedObject(wrappedValue: remote)
        _slashCommands = ObservedObject(wrappedValue: remote.slashCommands)
        let v = VoiceController()
        _voice = StateObject(wrappedValue: v)
        _menuUsageModel = StateObject(wrappedValue: CopilotUsageModel())
        _vm = StateObject(
            wrappedValue: ChatViewModel(env: env, remote: remote, voice: v)
        )
    }

    /// The tab on screen (a project tab, or Home's chat), for the app icon's badge.
    var visibleTabID: String? {
        switch vm.activeLane {
        case .cantrip: remote.selectedSessionID
        case .home: homeSection == .chat ? CantripHomeIdentity.sessionID : nil
        default: nil
        }
    }

    var body: some View {
        ChatNavigationView(
            isTabListPresented: $showRemoteTabs,
            hasTabs: vm.activeLane == .home || usesDuoTabPicker,
            canSelectTabs: remoteTabsEnabled,
            isReorderingTabs: remote.isReorderingTabs,
            showsPersistentSidebar: showsDuoSidebar,
            sidebarOverlays: $duoSidebarOverlays,
            dismissPersistentSidebar: { isDuoSidebarOpen = false },
            showsInspector: usesInlineInspector && showInspector,
            inspectorWidth: isPad ? CantripHomeTheme.inspectorIdealWidth : CantripHomeTheme.inspectorCompactWidth,
            dismissInspector: { withAnimation(.snappy) { showInspector = false } },
            usesDuoTopBar: usesDuoTopBar,
            showsDuoTopBar: !isSpaceFullWidth,
            isSpaceOverlayPresented: openDuoSpaceID != nil,
            spaceDismissedBySwipe: spaceDismissedBySwipe,
            onDismissSpaceBySwipe: { closeDuoSpace(bySwipe: true) },
            canSwipeOpenPersistentSidebar: effectiveTraits.isUnfoldedDuo && !isSpaceFullWidth && vm.activeLane.usesCantripRemote && remoteTabsEnabled,
            openPersistentSidebar: {
                composerFocused = false
                isDuoSidebarOpen = true
            },
            onContainerSizeChange: { containerSize = $0 }
        ) { isModal, dismiss in
            leftMenu(.drawer, isModal: isModal, dismiss: dismiss)
        } content: {
            chatNavigationContent
        } persistentSidebar: {
            duoSidebar
        } persistentRail: {
            duoAppRail
        } duoTopBar: { layout in
            duoInlineTopBar(layout: layout)
        } inspector: {
            inspectorPanel(showsCloseButton: false)
        } duoSpaceOverlay: { _ in
            duoSpaceOverlayContent
        }
        .sheet(item: $connectorPrompt) { reviewLinear($0) }
        .modifier(CantripApprovalOpener(remote: remote) {
            composerFocused = false
            inspectorSegment = .live
            agentInspectorSegment = .live
            showInspector = true
        })
        .modifier(ChatViewHomeSheetsModifier(
            env: env,
            remote: remote,
            voice: voice,
            vm: vm,
            effectiveTraits: effectiveTraits,
            usesInlineInspector: usesInlineInspector,
            showSettings: $showSettings,
            settingsInitialPage: $settingsInitialPage,
            showInspector: $showInspector,
            showNewSpaceSheet: $showNewSpaceSheet,
            showSkills: $showSkills,
            showQueue: $showQueue,
            showBackgroundTasks: $showBackgroundTasks,
            showHomeBackground: $showHomeBackground,
            reloadCommands: reloadCommands,
            sendToHomeChat: sendToHomeChat,
            openTab: { openTab($0) },
            inspectorPanel: { inspectorPanel(showsCloseButton: true) }
        ))
        .modifier(ChatViewRemoteSheetsModifier(
            remote: remote,
            menuUsageModel: menuUsageModel,
            showGitHubBuilds: $showGitHubBuilds,
            showCantripMemory: $showCantripMemory,
            showMascotCustomization: $showMascotCustomization,
            renamingRemoteSession: $renamingRemoteSession,
            showCantripMaintenance: $showCantripMaintenance,
            showCopilotUsage: $showCopilotUsage
        ))
        .modifier(ChatViewAgentSheetsModifier(
            remote: remote,
            editingAgent: $editingAgent,
            showingAgentCreator: $showingAgentCreator,
            showingRuleLibrary: $showingRuleLibrary,
            openAgent: { openAgent($0, picturesHome: false) },
            onDeletedActiveAgent: { returnHome() },
            onAttachBrowserContext: { attachment, targetSessionID in
                let destinationID = targetSessionID ?? remote.selectedSessionID
                remote.setBrowserContextDraft(attachment, for: destinationID)
                if let destinationID, destinationID != remote.selectedSessionID,
                   remote.sessions.contains(where: { $0.id == destinationID }) {
                    openTab(destinationID)
                }
                composerFocused = true
            }
        ))
        .modifier(ChatViewAlertsAndVoiceModifier(
            remote: remote,
            voice: voice,
            vm: vm,
            showRenameLocalTab: $showRenameLocalTab,
            tabName: $tabName,
            showVoiceMode: $showVoiceMode,
            imageSendError: $imageSendError
        ))
        // Inside a tab, the same swipe right (from anywhere) that opens the drawer in Home drags the tab
        // away to Home (on the iPhone Duo it opens the tab picker instead).
        .cantripTabBackSwipe(
            backTransition,
            isEnabled: vm.activeLane == .cantrip && !vm.sending && !importingImages && !submittingRemote
                && !showsDuoSidebar && !usesDuoTabPicker && !isSpaceFullWidth,
            isHomeReady: isHomeLoadedAfterReturn,
            pop: returnHome
        )
        // Maps and sideways scrollers keep their own sideways drags.
        .collectsCantripSwipeExemptions()
        // A swipe that starts on a link or card opens the drawer (or goes Home), never the link.
        .cantripSwipesCancelTaps()
        .modifier(ChatViewSessionObserversModifier(
            env: env,
            remote: remote,
            voice: voice,
            vm: vm,
            duoSidebarOverlays: duoSidebarOverlays,
            usesDuoTabPicker: usesDuoTabPicker,
            showRemoteTabs: showRemoteTabs,
            composerFocused: composerFocused,
            homeSection: homeSection,
            showVoiceMode: showVoiceMode,
            showSettings: showSettings,
            input: input,
            onDuoSidebarOverlaysChanged: { duoOverlaySidebarOpen = false },
            onShowRemoteTabsChanged: { showing in
                if showing {
                    if vm.activeLane == .home {
                        captureHomeSnapshot(keyboardShown: composerFocused, drawerShown: false)
                    }
                    composerFocused = false
                } else {
                    scheduleHomeSnapshot(after: .milliseconds(500))
                }
            },
            onComposerFocusedChanged: { wasFocused, focused in
                if focused, !wasFocused, vm.activeLane == .home {
                    captureHomeSnapshot(keyboardShown: false, drawerShown: showRemoteTabs)
                } else if !focused {
                    scheduleHomeSnapshot(after: .milliseconds(600))
                }
            },
            onHomeSectionChanged: { _ in
                isHomeSpaceOpen = false
                openDuoSpaceID = nil
                scheduleHomeSnapshot()
            },
            onActiveLaneChanged: { lane in
                openDuoSpaceID = nil
                if lane == .home {
                    scheduleHomeSnapshot(after: .seconds(2))
                    if opensDrawerAfterReturningHome {
                        opensDrawerAfterReturningHome = false
                        DispatchQueue.main.async { showRemoteTabs = true }
                    }
                }
            },
            onTabDrawerRequested: {
                if vm.activeLane == .home || usesDuoTabPicker {
                    DispatchQueue.main.async { showRemoteTabs = true }
                } else {
                    opensDrawerAfterReturningHome = true
                }
            },
            onShowVoiceModeChanged: { showing in
                if showing { composerFocused = false }
            },
            onDictationChanged: { outcome in insertDictation(outcome) },
            onInputChanged: { text in
                if text.isEmpty { dictationInsertion = nil }
                if text.hasPrefix("/"), commands.isEmpty { reloadCommands() }
            },
            onShowSettingsChanged: { showing in
                if showing {
                    composerFocused = false
                    vm.leaveVoiceMode()
                }
            },
            onEnvServerChanged: {
                guard !vm.activeLane.usesCantripRemote else { return }
                vm.gatewayDidChange()
                commands = []
                reloadCommands()
            },
            onRemoteServerChanged: {
                guard vm.activeLane.usesCantripRemote else { return }
                vm.leaveVoiceMode()
                vm.remoteDeliveryMode = .auto
                showRemoteTabs = false
                showQueue = false
                showBackgroundTasks = false
                showHomeBackground = false
                openDuoSpaceID = nil
                guard !remote.suppressAutoHomeForNotification else {
                    vm.syncRemoteTranscript()
                    return
                }
                homeSection = .chat
                if env.executionLane != .home {
                    env.select(.home)
                }
                if vm.activeLane != .home {
                    vm.switchLane(to: .home)
                    reloadCommands()
                }
                let load = remote.showHome()
                vm.syncRemoteTranscript()
                if let load {
                    Task {
                        await remote.loadHome(load)
                        vm.syncRemoteTranscript()
                    }
                }
            }
        ))
        .modifier(ChatViewLifecycleObserversModifier(
            env: env,
            remote: remote,
            vm: vm,
            router: router,
            scenePhase: scenePhase,
            paused: paused,
            transcriptIdentity: transcriptIdentity,
            effectiveTraits: effectiveTraits,
            usesDuoTopBar: usesDuoTopBar,
            isDuoDevice: isDuoDevice,
            hidesSystemSideColumn: hidesSystemSideColumn,
            onAppearAction: {
                remote.defaultDestinationOnServerSwitch = .home
                homeSnapshotsAllowedFrom = Date().addingTimeInterval(2.5)
                vm.setAppActive(scenePhase == .active)
                if router.startVoiceMode { showVoiceMode = true; router.startVoiceMode = false }
            },
            onStartVoiceMode: { start in
                if start { showVoiceMode = true; router.startVoiceMode = false }
            },
            onPausedChanged: { isPaused in
                if isPaused {
                    remote.cancelVideoUpload()
                    voice.stopListening(finalize: false)
                    voice.stopSpeaking()
                    showVoiceMode = false
                }
            },
            onExecutionLaneChanged: { lane in
                showHomeBackground = false
                if lane != .home, backTransition.isBusy {
                    backTransition.reset()
                } else if lane == .home, backTransition.isSliding {
                    backTransition.reset()
                }
                vm.switchLane(to: lane)
                reloadCommands()
            },
            onSendingChanged: { sending in
                guard !sending, env.executionLane != vm.activeLane else { return }
                vm.switchLane(to: env.executionLane)
                reloadCommands()
            },
            onTranscriptRevisionChanged: {
                vm.syncRemoteTranscript()
                scheduleHomeSnapshot()
            },
            onSelectedSessionChanged: {
                if vm.activeLane == .cantrip, backTransition.isBusy { backTransition.reset() }
                showBackgroundTasks = false
                vm.syncRemoteTranscript()
            },
            onTranscriptIdentityChanged: { previous, current in
                serverTextDrafts[previous] = input
                input = serverTextDrafts[current] ?? ""
                composerRevision = UUID()
                voice.stopListening(finalize: false)
                voice.stopSpeaking()
                showVoiceMode = false
            },
            onNotificationNavigation: {
                backTransition.reset()
                showSettings = false
                showRemoteTabs = false
                showQueue = false
                showBackgroundTasks = false
                showHomeBackground = false
                showGitHubBuilds = false
                showCantripMemory = false
                showVoiceMode = false
                openDuoSpaceID = nil
                composerFocused = false
                vm.leaveVoiceMode()
                vm.syncRemoteTranscript()
                if remote.homeBackgroundFocus != nil, vm.activeLane == .home {
                    DispatchQueue.main.async { showHomeBackground = true }
                }
            },
            onHomeBackgroundFocus: { focus in
                if focus != nil, vm.activeLane == .home { showHomeBackground = true }
            },
            onScenePhaseChanged: { phase in
                if phase != .active, vm.activeLane == .home {
                    captureHomeSnapshot(keyboardShown: composerFocused, drawerShown: showRemoteTabs)
                }
                vm.setAppActive(phase == .active)
                if phase == .active, showVoiceMode {
                    vm.resumeVoiceModeIfIdle()
                }
            },
            onDisplayTraitsChanged: { displayTraits = $0 },
            onHingeStatusChanged: { hingeStatus = $0 },
            onInitialTask: {
                await env.refreshGateway()
                reloadCommands()
            }
        ))
    }

    /// Lightweight main stage passed into `ChatNavigationView`'s `content:` closure (modals live in
    /// separate `ViewModifier`s on `ChatView` to avoid deep generic stack allocations on iOS).
    private var chatNavigationContent: some View {
        Group {
            if vm.activeLane == .home {
                CantripHomeTabs(
                    selection: $homeSection,
                    runningTasks: remote.homeTasks.filter { $0.state == "running" }.count,
                    chatTopClearance: usesDuoTopBar ? 0 : chatHeaderHeight,
                    hidesBottomBar: isSpaceFullWidth
                ) {
                    conversationContent
                } tasks: {
                    CantripHomeTasksView(remote: remote, openChat: openHomeChat, openRun: openHomeRun,
                                         showChat: { homeSection = .chat })
                } spaces: {
                    CantripHomeSpacesView(
                        remote: remote,
                        openChat: openHomeChat,
                        sendToChat: sendToHomeChat,
                        launchedSpaceID: $launchedSpaceID,
                        isSpaceOpen: $isHomeSpaceOpen,
                        onOpenSpace: { openHomeSpace($0) }
                    )
                } artifacts: {
                    CantripHomeArtifactsView(remote: remote, openChat: openHomeChat)
                } builds: {
                    #if os(iOS)
                    CantripHomeBuildsView(remote: remote)
                    #endif
                }
            } else {
                conversationContent
                    #if os(iOS)
                    .toolbar(usesDuoTopBar ? .hidden : .automatic, for: .navigationBar)
                    #endif
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            chatAvailableHeight = $0
        }
        .onChange(of: visibleTabID, initial: true) { _, id in remote.setVisibleTab(id) }
        // Legacy Duo vertical bar path (disabled when the unified full-width inline top bar is active).
        .background {
            if !usesDuoTopBar && effectiveTraits.placesActionsInVerticalBar {
                Color.clear
                    .modifier(CantripDuoVerticalBar(items: duoBarItems))
                    .id(duoBarLayout)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if !usesDuoTopBar && (vm.activeLane != .home || homeSection == .chat) && !headerInStatusBand {
                chatHeader()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        chatHeaderHeight = $0
                    }
            }
        }
        .overlay(alignment: .top) {
            if !usesDuoTopBar && headerInStatusBand {
                chatHeader(statusBand: windowTopInset)
                    .ignoresSafeArea(edges: .top)
            }
        }
        // The system's own top inset (the status bar), outside the header's.
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { windowTopInset = $0 }
    }

    var conversationContent: some View {
        VStack(spacing: 0) {
            if vm.activeLane == .cantrip, let agent = remote.selectedAgent {
                CantripAgentScopeBanner(agent: agent) {
                    composerFocused = false
                    editingAgent = agent
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 4)
            }
            if vm.activeLane.usesCantripRemote {
                remoteNotices
                    .simultaneousGesture(TapGesture().onEnded { composerFocused = false })
            }
            ChatTranscriptIsland(remote: remote, vm: vm, inputs: transcriptInputs) { transcriptList }
                .equatable()
                .id(transcriptIdentity)
                .environment(\.cantripStepDetails, vm.activeLane.usesCantripRemote ? remote.stepDetailsLoader : nil)
                .environment(\.cantripProseMaxWidth, usesWideReadingColumn ? CantripHomeTheme.proseMaxWidth : nil)
                #if !os(iOS)
                .contentMargins(
                    .horizontal,
                    usesWideReadingColumn ? conversationLayout.horizontalMargin : 0,
                    for: .scrollContent
                )
                #endif
            if vm.activeLane.usesCantripRemote {
                CantripPinnedSubagents(
                    remote: remote,
                    sessionID: remote.selectedSessionID,
                    subagents: CantripPinnedSubagents.liveForeground(
                        in: remote.selectedSession?.transcript ?? []
                    ),
                    maxHeight: max(120, chatAvailableHeight * 0.35),
                    compact: compactActivity
                )
                .frame(maxWidth: usesWideReadingColumn ? CantripHomeTheme.wideContentMaxWidth : .infinity)
            }
            #if os(iOS)
            if vm.activeLane.usesCantripRemote, remote.agentWindowCount > 0 {
                CantripAgentWindowsStrip(count: remote.agentWindowCount) {
                    composerFocused = false
                    remote.showingAgentWindows = true
                }
                .frame(maxWidth: usesWideReadingColumn ? CantripHomeTheme.wideContentMaxWidth : .infinity)
            }
            #endif
            inputBar
        }
        .background(vm.activeLane.usesCantripRemote ? CantripHomeTheme.canvasBackground : Color(.systemBackground))
        #if os(iOS)
        .ignoresSafeArea(.container, edges: usesDuoTopBar ? .bottom : [])
        #endif
        .onGeometryChange(for: ConversationReadingLayout.self) {
            ConversationReadingLayout(width: $0.size.width)
        } action: {
            conversationLayout = $0
        }
    }

    /// True on wide canvases (iPad regular width & unfolded iPhone Duo) where tables/code expand to 1020pt while prose stays ~820pt.
    var usesWideReadingColumn: Bool {
        vm.activeLane.usesCantripRemote && conversationLayout.usesWideReadingColumn
    }

    /// True when the collapsible right Inspector renders inline/overlay beside chat (iPad & unfolded Duo), vs sheet on compact iPhone/folded Duo.
    var usesInlineInspector: Bool {
        vm.activeLane.usesCantripRemote && (isPad || effectiveTraits.isUnfoldedDuo)
    }

    /// The folded iPhone Duo's outer display is short: the running work above the composer (subagents,
    /// the queue, the status line) takes one line each, so the chat keeps most of the screen.
    var compactActivity: Bool { effectiveTraits.isFolded }

    /// Unfolded upright, the status bar's band across the top is empty but for the clock and camera
    /// ring at its trailing end: a tab's header sits in it instead of below it, as tall as the band.
    var headerInStatusBand: Bool {
        !usesDuoTopBar && showsDuoAppRail && vm.activeLane == .cantrip && windowTopInset >= ChatHeaderMetrics.minimumStatusBand
    }

    var homeMascotMood: CantripMascotMood {
        .resolve(
            isConnected: remote.isConnected,
            isWorking: remote.selectedSession?.isStreaming == true,
            activity: .current(
                status: remote.selectedSession?.status,
                transcript: remote.selectedSession?.transcript ?? []
            ),
            isListening: voice.isListening,
            isSpeaking: voice.isSpeaking,
            needsInput: (remote.selectedSession?.pendingInputCount ?? 0) > 0,
            hasProblem: remote.errorMessage != nil
                || remote.selectedSession?.transcript.last?.role == "error"
        )
    }

    func chatHeader(statusBand: CGFloat? = nil) -> some View {
        ChatHeader(
            style: (showsDuoSidebar || isPad) ? .sidebar
                : vm.activeLane == .home ? .compact
                : vm.activeLane == .cantrip ? .tab : .standard,
            // On the Duo the one navigation bar holds the actions (`duoBarItems`).
            usesDuoBar: true,
            actionsInRail: showsDuoAppRail,
            statusBand: statusBand,
            mac: viewMacButton,
            inspector: inspectorHeaderButton
        ) {
            if vm.activeLane == .cantrip {
                CantripTabHeaderTitle(
                    session: remote.selectedSession,
                    connectionState: remote.connectionState,
                    alignment: (showsDuoSidebar || isPad) ? .leading : .center
                )
            } else if vm.activeLane == .home {
                quietHomeHeaderTitle(leading: showsDuoSidebar || isPad)
            } else {
                ChatHeaderTitle(title: vm.tabTitle, isLocked: vm.isTabLocked,
                                isWorking: vm.isWorking)
            }
        } connection: {
            if vm.activeLane.usesCantripRemote {
                ChatConnectionIndicator(host: remote.endpointHost, isConnected: remote.isConnected,
                                        statusOverride: remote.connectionLabel) {
                    composerFocused = false
                }
            }
        } lane: {
            if vm.activeLane.usesCantripRemote, remote.selectedSession?.isLocalPrivate == true {
                ChatHeaderIcon(systemName: "lock.shield.fill")
                    .accessibilityLabel("Private Local. Self-hosted models; history is saved and available remotely.")
            } else {
                ExecutionLanePicker(env: env, remote: remote)
                    .disabled(vm.sending || importingImages || submittingRemote)
            }
        } usage: {
            if remote.selectedSession?.isLocalPrivate != true {
                CopilotUsageButton(remote: remote, compact: vm.activeLane == .home) {
                    composerFocused = false
                }
            }
        } delivery: {
            if showsDuoSidebar, vm.activeLane == .cantrip {
                CantripStopButton(
                    session: remote.selectedSession,
                    isConnected: remote.isConnected,
                    isMutating: remote.isMutating,
                    isStopping: remote.stoppingSessionID != nil
                        && remote.stoppingSessionID == remote.selectedSessionID,
                    iconOnly: true,
                    onStop: vm.stopRemote
                )
                .disabled(vm.sending || importingImages || submittingRemote)
            }
        } settings: {
            ChatSettingsButton { showSettings = true }
                .disabled(vm.sending || importingImages || submittingRemote)
        } leading: {
            if vm.activeLane == .cantrip, !usesDuoTabPicker {
                CantripHomeBackPill { returnHomeAnimated() }
                    .disabled(importingImages || submittingRemote)
            } else if vm.activeLane.usesCantripRemote {
                remoteTabsButton()
            }
        } trailing: {
            chatMenu
        }
    }

    /// Quieter Home chat header: compact mascot + name + concise model/context metadata (no raw Tailscale URL).
    func quietHomeHeaderTitle(leading: Bool) -> some View {
        let subtitle = quietHeaderMetadata(compact: !leading)
        return Button {
            composerFocused = false
            showMascotCustomization = true
        } label: {
            HStack(spacing: 8) {
                CantripMascotView(mood: homeMascotMood, outfit: mascotOutfit, size: 28)
                    .frame(width: 30, height: 30)
                    .clipShape(Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                VStack(alignment: .leading, spacing: 1) {
                    Text(CantripMascotName.display(mascotName))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                if leading { Spacer(minLength: 0) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(CantripMascotName.display(mascotName))
        .accessibilityValue(subtitle ?? (remote.isConnected ? "Connected" : remote.connectionLabel))
        .accessibilityHint("Customizes the mascot")
        .accessibilityIdentifier("chat.header.title")
    }

    func quietHeaderMetadata(compact: Bool) -> String? {
        if paused { return "Agent paused" }
        if vm.isWorking { return vm.runStatusText ?? "Working…" }
        if !remote.isConnected { return remote.connectionLabel }
        return compact
            ? remote.selectedSession?.compactContextMetadata
            : remote.selectedSession?.conciseHeaderMetadata
    }

    var inspectorHeaderButton: AnyView? {
        guard vm.activeLane.usesCantripRemote else { return nil }
        let attention = CantripInspectorState.attentionCount(
            sessions: remote.sessions,
            homeSummary: remote.currentHomeSummary,
            background: remote.homeBackground,
            approvals: remote.openApprovals.count,
            prompts: remote.openPrompts
        )
        return AnyView(
            Button {
                composerFocused = false
                withAnimation(.snappy) { showInspector.toggle() }
            } label: {
                Image(systemName: showInspector ? "sidebar.right" : "sidebar.right")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(showInspector ? CantripHomeTheme.accentSky : Color.primary)
                    .overlay(alignment: .topTrailing) {
                        if !showInspector { CantripInspectorCountBadge(count: attention) }
                    }
                    .chatBarItemFrame()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showInspector ? "Hide Inspector" : "Show Inspector")
            .accessibilityValue(CantripInspectorCountBadge.spoken(attention))
            .accessibilityIdentifier("home.inspector.toggle")
        )
    }

    @ViewBuilder
    func inspectorPanel(showsCloseButton: Bool) -> some View {
        if vm.activeLane == .cantrip, let agent = remote.selectedAgent {
            CantripAgentInspectorView(
                remote: remote,
                agent: agent,
                segment: $agentInspectorSegment,
                inspectedActivityMessageID: $inspectedActivityMessageID,
                onEditProfile: {
                    if !usesInlineInspector { showInspector = false }
                    editingAgent = agent
                },
                onOpenRuleLibrary: {
                    if !usesInlineInspector { showInspector = false }
                    showingRuleLibrary = true
                },
                onOpenSpace: { id in
                    showInspector = false
                    openHomeSpace(id)
                },
                onSelectAgent: { id in
                    if !usesInlineInspector { showInspector = false }
                    openAgent(id, picturesHome: false)
                },
                onClose: {
                    withAnimation(.snappy) { showInspector = false }
                },
                showsCloseButton: showsCloseButton
            )
        } else {
            CantripHomeInspectorView(
                remote: remote,
                segment: $inspectorSegment,
                selectedSpaceID: $inspectorSpaceID,
                inspectedActivityMessageID: $inspectedActivityMessageID,
                onOpenTab: { id in
                    if !usesInlineInspector { showInspector = false }
                    openTab(id)
                },
                onOpenHomeChat: { prefill in
                    if !usesInlineInspector { showInspector = false }
                    openHomeChat(prefill: prefill)
                    if vm.activeLane != .home { returnHome() }
                },
                onSendToHomeChat: { prompt in
                    if !usesInlineInspector { showInspector = false }
                    if vm.activeLane != .home { returnHome() }
                    sendToHomeChat(prompt)
                },
                onOpenBackground: { sessionID in
                    if !usesInlineInspector { showInspector = false }
                    if let sessionID {
                        openHomeRun(sessionID)
                    } else {
                        showHomeBackground = true
                    }
                },
                onOpenTasks: {
                    if !usesInlineInspector { showInspector = false }
                    homeSection = .tasks
                    if vm.activeLane != .home { returnHome() }
                },
                onOpenSpaceFullScreen: { id in
                    showInspector = false
                    openHomeSpace(id)
                },
                onClose: {
                    withAnimation(.snappy) { showInspector = false }
                },
                showsCloseButton: showsCloseButton
            )
        }
    }

    /// Everything `chatMenu` renders. The menu only rebuilds when this changes.
    struct ChatMenuState: Equatable {
        let activeLane: ExecutionLane
        let selectableLanes: [ExecutionLane]
        let localAvailable: Bool
        let isCantrip: Bool
        let isHome: Bool
        let selectedSessionID: String?
        let selectedAgentID: String?
        let isLocalPrivate: Bool
        /// Nil from Macs before Start Fresh; false where it doesn't apply (`CantripStartFresh.support`).
        let supportsStartFresh: Bool?
        let isSessionBusy: Bool
        let canResume: Bool
        let isRemoteMutating: Bool
        let remoteTabsEnabled: Bool
        let paused: Bool
        let settingsDisabled: Bool
        let isTabLocked: Bool
        let newConversationDisabled: Bool
        let deliveryMode: CantripDeliveryMode
        /// The open project tab's actions; nil outside a listed tab.
        let tab: CantripTabActionState?
        let canReturnHome: Bool
    }

    var chatMenuState: ChatMenuState {
        ChatMenuState(
            activeLane: vm.activeLane,
            selectableLanes: env.selectableLanes,
            localAvailable: env.isAvailable(.local),
            isCantrip: vm.activeLane == .cantrip,
            isHome: vm.activeLane == .home,
            selectedSessionID: remote.selectedSession?.id,
            selectedAgentID: vm.activeLane == .cantrip ? remote.selectedAgent?.id : nil,
            isLocalPrivate: remote.selectedSession?.isLocalPrivate == true,
            supportsStartFresh: remote.selectedSession.flatMap(CantripStartFresh.support(for:)),
            isSessionBusy: remote.selectedSession.map(CantripStartFresh.isBusy) ?? false,
            canResume: remote.selectedSession.map(CantripContinue.showsTabResume) ?? false,
            isRemoteMutating: remote.isMutating,
            remoteTabsEnabled: remoteTabsEnabled,
            paused: paused,
            settingsDisabled: vm.sending || importingImages || submittingRemote,
            isTabLocked: vm.isTabLocked,
            newConversationDisabled: newConversationDisabled,
            deliveryMode: vm.remoteDeliveryMode,
            tab: vm.activeLane == .cantrip
                ? remote.selectedSession.flatMap { session in
                    remote.sessions.contains { $0.id == session.id }
                        ? CantripTabActionState(session: session, model: remote) : nil
                }
                : nil,
            canReturnHome: !importingImages && !submittingRemote
        )
    }

    var chatMenu: some View {
        chatMenuButton(compactInDuoTopBar: false)
    }

    func chatMenuButton(compactInDuoTopBar: Bool, buttonSize: CGFloat = 32) -> some View {
        let state = chatMenuState
        return StableMenu(state: state) {
            // Only this tab's actions, in labeled sections; Memory, Builds, Background, Usage Limits
            // and the Mac's updates and permissions are in Settings and the tab drawer.
            if let tab = state.tab {
                CantripTabActions(
                    model: remote, state: tab,
                    onRename: {
                        composerFocused = false
                        renamingRemoteSession = remote.sessions.first { $0.id == tab.id }
                    },
                    onClose: { closeRemoteSession(tab.id) },
                    onOpenTab: { openTab($0) }
                )
            }
            if let agentID = state.selectedAgentID,
               let agent = remote.agents.first(where: { $0.id == agentID }) {
                Section("Specialist Agent") {
                    Button {
                        composerFocused = false
                        editingAgent = agent
                    } label: {
                        Label("View & Edit Agent Definition…", systemImage: "slider.horizontal.3")
                    }
                    Button {
                        composerFocused = false
                        showingRuleLibrary = true
                    } label: {
                        Label("Shared Rule Library", systemImage: "book.closed")
                    }
                }
            }
            if state.isCantrip || state.isHome, state.selectedSessionID != nil {
                Section(state.tab == nil ? "Model & conversation" : "Messages") {
                    if state.tab == nil {
                        Button {
                            composerFocused = false
                            if let session = remote.selectedSession {
                                remote.modelSettingsSession = session
                            }
                        } label: {
                            Label(state.isLocalPrivate ? "Private Local Settings" : "Model Settings", systemImage: "slider.horizontal.3")
                        }
                        .disabled(state.isRemoteMutating)
                        if let id = state.selectedSessionID {
                            CantripStartFreshMenuItem(
                                model: remote, sessionID: id, support: state.supportsStartFresh,
                                isDisabled: state.isRemoteMutating || state.isSessionBusy
                            )
                        }
                        if !state.isLocalPrivate {
                            Button {
                                composerFocused = false
                                remote.openBrowserInspector(for: state.selectedSessionID)
                            } label: {
                                Label("Inspect Page", systemImage: "viewfinder")
                            }
                        }
                    }
                    if !state.isLocalPrivate {
                        Menu {
                            ForEach(CantripDeliveryMode.allCases) { mode in
                                Button {
                                    vm.remoteDeliveryMode = mode
                                } label: {
                                    Label(
                                        mode.title,
                                        systemImage: mode == state.deliveryMode
                                            ? "checkmark.circle.fill"
                                            : "circle"
                                    )
                                }
                            }
                        } label: {
                            Label(
                                "Delivery: \(state.deliveryMode.title)",
                                systemImage: "paperplane"
                            )
                        }
                        .disabled(state.isRemoteMutating)
                    }
                    if state.canResume {
                        Button {
                            Task {
                                _ = await remote.resume()
                                vm.syncRemoteTranscript()
                            }
                        } label: {
                            Label("Resume", systemImage: "play")
                        }
                        .disabled(state.isRemoteMutating)
                    }
                }
            }
            // Pause Agent is app-wide (Settings, under the status card); Voice Mode opens from the
            // composer's microphone (double-tap) or, in local chats, its ∞ button.
            if !state.isCantrip && !state.isHome {
                Section("Agent") {
                    Button { showSkills = true } label: { Label("Skills", systemImage: "wand.and.stars") }
                        .disabled(state.paused)
                }
            }
            if !state.isCantrip && !state.isHome {
                Section("Tab") {
                    Button {
                        tabName = vm.tabMetadata.customTitle ?? vm.tabTitle
                        showRenameLocalTab = true
                    } label: {
                        Label("Rename Tab", systemImage: "pencil")
                    }
                    Button {
                        vm.setTabLocked(!vm.isTabLocked)
                    } label: {
                        Label(state.isTabLocked ? "Unlock Tab" : "Lock Tab",
                              systemImage: state.isTabLocked ? "lock.open" : "lock")
                    }
                    Button(role: .destructive) { vm.newConversation() } label: {
                        Label("New Conversation", systemImage: "square.and.pencil")
                    }
                    .disabled(state.newConversationDisabled)
                }
            }
        } label: {
            if compactInDuoTopBar {
                Image(systemName: "ellipsis")
                    .font(.system(size: buttonSize < 30 ? 13 : 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: buttonSize, height: buttonSize)
                    .overlay(alignment: .bottomTrailing) {
                        if state.paused {
                            Image(systemName: "pause.circle.fill")
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.black, .orange)
                                .font(.system(size: 12))
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Circle())
            } else {
                ChatMenuIcon(isPaused: state.paused, systemName: state.isCantrip ? "ellipsis" : "line.3.horizontal")
            }
        }
        .equatable()
        .accessibilityLabel(state.isCantrip ? "Tab menu" : "Chat menu")
        .accessibilityValue(state.paused ? "Agent paused" : "")
        .accessibilityIdentifier("chat.menu")
    }

    /// Load the command/skill menu for "/" suggestions. Only overwrites on a
    /// non-empty result, so a transient failure (e.g. a 401 before the key is
    /// entered) doesn't wipe a good list — and it can be retried safely.
    func reloadCommands() {
        guard !vm.activeLane.usesCantripRemote else {
            commands = []
            return
        }
        let serverID = env.selectedServerID
        let gateway = env.gatewayIdentity
        Task {
            if let c = await env.client?.commands(),
               !c.isEmpty,
               serverID == env.selectedServerID,
               gateway == env.gatewayIdentity,
               !vm.activeLane.usesCantripRemote {
                commands = c
            }
        }
    }

    func remoteDraftKey(_ sessionID: String) -> String {
        "\(remote.selectedServerID?.uuidString ?? remote.usageIdentity.uuidString)/\(sessionID)"
    }

    var newConversationDisabled: Bool {
        if vm.isTabLocked { return true }
        if vm.activeLane.usesCantripRemote {
            return remote.selectedSessionID == nil
                || remote.isMutating
                || importingImages || submittingRemote || vm.sending || hasImageDraft
                || remote.selectedSession?.isStreaming == true
        }
        return vm.turns.isEmpty || vm.sending
    }

    var destinationReady: Bool {
        if vm.activeLane.usesCantripRemote {
            return remote.isConfigured && remote.selectedSessionID != nil
        }
        return env.isConfigured
    }

    /// While a run streams, its status already shows above the composer.
    var remoteIdleStatus: String? {
        guard let session = remote.selectedSession, !session.isStreaming,
              let status = session.status, !status.isEmpty else { return nil }
        return status
    }

    var hasRemoteNotices: Bool {
        remote.showsSavedCopy
            || remote.isUsingFallbackRemote
            || (vm.activeLane == .cantrip && remote.selectedSession?.isWaitingOnWait == true)
            || remoteIdleStatus != nil
            || remote.selectedSession?.deliveryStatus != nil
            || remote.errorMessage != nil
            || remote.detailError != nil
            || remote.takeoverShown != nil
    }

    @ViewBuilder var remoteNotices: some View {
        if hasRemoteNotices {
            VStack(spacing: 8) {
                if let takeover = remote.takeoverShown { ClusterTakeoverNotice(remote: remote, takeover: takeover).dynamicTypeSize(...DynamicTypeSize.accessibility2) } // First, so the others never push its button down; it must leave room for the chat.
                CantripSavedCopyNotice(model: remote, scope: .chat, inBand: true)
                if vm.activeLane == .cantrip, let session = remote.selectedSession, session.isWaitingOnWait {
                    CantripTabWaitingBanner(session: session, compact: compactActivity)
                }
                if remote.isUsingFallbackRemote {
                    Label("Using Fallback HTTPS", systemImage: "network")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("remote.fallbackRoute")
                }
                if let status = remoteIdleStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let status = remote.selectedSession?.deliveryStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let error = remote.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                CantripDetailNotice(model: remote)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            // Leaves the top inset clear so floating headers stay translucent above a notice.
            .background(.thinMaterial, ignoresSafeAreaEdges: .horizontal)
            Divider()
        }
    }

    var remoteTabsEnabled: Bool {
        (vm.activeLane == .home || usesDuoTabPicker)
            && !vm.sending && !importingImages && !submittingRemote && !remote.isMutating
    }

    /// Opens a Specialist Agent thread full screen and loads its profile, resolved rules, Spaces, Tasks, and Comms.
    func openAgent(_ id: String, picturesHome: Bool = true) {
        if picturesHome, vm.activeLane == .home {
            captureHomeSnapshot(keyboardShown: composerFocused, drawerShown: showRemoteTabs)
        }
        composerFocused = false
        showRemoteTabs = false
        let load = remote.showAgent(id)
        if vm.activeLane == .cantrip {
            vm.syncRemoteTranscript()
            Task {
                if let load {
                    await remote.loadSession(load)
                    vm.syncRemoteTranscript()
                }
                _ = await remote.loadAgentDetail(id: id)
            }
        } else {
            remote.prepareToOpenTab(id)
            env.select(.cantrip)
            Task {
                if let load {
                    await remote.loadSession(load)
                    vm.syncRemoteTranscript()
                }
                _ = await remote.loadAgentDetail(id: id)
            }
        }
    }

    /// Opens a project tab full screen inside Cantrip Home (drawer rows, handoff cards, Background).
    func openTab(_ id: String, picturesHome: Bool = true) {
        if remote.agents.contains(where: { $0.id == id }) {
            openAgent(id, picturesHome: picturesHome)
            return
        }
        if picturesHome, vm.activeLane == .home {
            captureHomeSnapshot(keyboardShown: composerFocused, drawerShown: showRemoteTabs)
        }
        composerFocused = false
        showRemoteTabs = false
        let load = remote.showSession(id)
        if vm.activeLane == .cantrip {
            vm.syncRemoteTranscript()
            if let load {
                Task {
                    await remote.loadSession(load)
                    vm.syncRemoteTranscript()
                }
            }
        } else {
            remote.prepareToOpenTab(id)
            env.select(.cantrip)
            if let load {
                Task {
                    await remote.loadSession(load)
                    vm.syncRemoteTranscript()
                }
            }
        }
    }

    func returnHome() {
        composerFocused = false
        let load = remote.showHome()
        env.select(.home)
        if let load {
            Task {
                await remote.loadHome(load)
                vm.syncRemoteTranscript()
            }
        }
    }

    /// ‹ Home and Back to Home: slide the tab away like the swipe does.
    func returnHomeAnimated() {
        guard !backTransition.isBusy else { return }
        // A send in flight defers the lane change, so there is nothing to slide to yet.
        guard vm.activeLane == .cantrip, !vm.sending else { return returnHome() }
        composerFocused = false
        backTransition.popFromButton(colorScheme: colorScheme, reduceMotion: reduceMotion, pop: returnHome)
    }

    /// Pictures Home as it is on screen right now, unless the keyboard or tab drawer covers it (the
    /// snapshot also skips sheets and menus). The latest picture is what a tab's back swipe reveals.
    func captureHomeSnapshot(keyboardShown: Bool, drawerShown: Bool) {
        guard vm.activeLane == .home, !vm.isWorking, !keyboardShown, !drawerShown, !backTransition.isBusy,
              Date() >= homeSnapshotsAllowedFrom else { return }
        backTransition.keepHomeSnapshot(CantripScreenSnapshot.capture(colorScheme: colorScheme))
    }

    /// Refreshes Home's picture once it has been still for a moment (replies stream in bursts).
    func scheduleHomeSnapshot(after delay: Duration = .milliseconds(700)) {
        guard vm.activeLane == .home, !vm.isWorking else { return }
        homeSnapshotTask?.cancel()
        let untilSplashGone = min(3, max(0, homeSnapshotsAllowedFrom.timeIntervalSinceNow))
        homeSnapshotTask = Task { @MainActor in
            try? await Task.sleep(for: max(delay, .seconds(untilSplashGone)))
            guard !Task.isCancelled, scenePhase == .active else { return }
            captureHomeSnapshot(keyboardShown: composerFocused, drawerShown: showRemoteTabs)
        }
    }

    /// Home's conversation has reloaded (or failed to) after returning from a tab.
    var isHomeLoadedAfterReturn: Bool {
        vm.activeLane == .home && remote.isHomeSelected
            && (remote.selectedSession?.isCantripHome == true || remote.detailError != nil)
    }

    func createRemoteSession() {
        composerFocused = false
        Task {
            guard let id = await remote.createTab() else { return }
            // Started from the drawer, which may still be closing.
            openTab(id, picturesHome: false)
        }
    }

    /// Sends the next queued message now; failures show in the remote notices like other chat actions.
    /// The queued-messages row above the composer, with Send now and (when Stop paused it) Resume.
    func queueButton(_ session: CantripRemoteSession) -> some View {
        let nextID = session.queued?.first?.id
        return CantripQueueButton(
            session: session,
            sendNow: nextID.map { id in { sendQueuedPromptNow(id, sessionID: session.id) } },
            resume: queueResume(for: session),
            isSendingNow: remote.sendingQueuedPromptID != nil && remote.sendingQueuedPromptID == nextID,
            canSendNow: remote.isConnected && !remote.isMutating,
            compact: compactActivity
        ) {
            composerFocused = false
            showQueue = true
        }
    }

    /// Resume for a queue Stop paused; nil otherwise.
    func queueResume(for session: CantripRemoteSession) -> (() -> Void)? {
        guard session.queuePaused == true else { return nil }
        let id = session.id
        return { Task { await remote.resumeQueue(sessionID: id) } }
    }

    func sendQueuedPromptNow(_ id: String, sessionID: String) {
        Task {
            _ = await remote.sendQueuedPromptNow(id, sessionID: sessionID)
            vm.syncRemoteTranscript()
        }
    }

    func closeRemoteSession(_ id: String) {
        let draftKey = remoteDraftKey(id)
        let closesOpenTab = vm.activeLane == .cantrip && remote.selectedSessionID == id
        Task {
            if await remote.closeSession(id) {
                imageDrafts.removeValue(forKey: draftKey)
                videoDrafts.removeValue(forKey: draftKey)
                fileDrafts.removeValue(forKey: draftKey)
                mentionDrafts.removeValue(forKey: draftKey)
                replyDrafts.removeValue(forKey: draftKey)
                // A closed tab returns to Home, where the drawer lists the remaining tabs.
                if closesOpenTab, vm.activeLane == .cantrip { returnHome() }
            }
            vm.syncRemoteTranscript()
        }
    }

    /// Shows a waiting background run's request in Home's Background list.
    func openHomeRun(_ sessionID: String) {
        composerFocused = false
        remote.homeBackgroundFocus = sessionID
        showHomeBackground = true
    }

    func openHomeChat(prefill: String?) {
        homeSection = .chat
        if let prefill {
            input = prefill
            composerRevision = UUID()
        }
        DispatchQueue.main.async {
            composerFocused = true
        }
    }

    func sendToHomeChat(_ prompt: String) {
        homeSection = .chat
        composerFocused = false
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        vm.send(trimmed)
    }

    func openHomeSpace(_ id: String) {
        openDuoSpace(id)
    }

    func openDuoSpace(_ id: String) {
        composerFocused = false
        showRemoteTabs = false
        duoOverlaySidebarOpen = false
        #if os(iOS)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
        spaceDismissedBySwipe = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
            openDuoSpaceID = id
        }
    }

    func closeDuoSpace(bySwipe: Bool = false) {
        if bySwipe {
            spaceDismissedBySwipe = true
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                openDuoSpaceID = nil
            }
        } else {
            spaceDismissedBySwipe = false
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                openDuoSpaceID = nil
            }
        }
    }

    @ViewBuilder var duoSpaceOverlayContent: some View {
        if let spaceID = openDuoSpaceID {
            CantripSpaceRunnerScreen(
                remote: remote,
                spaceID: spaceID,
                initialSummary: remote.homeSpaces.first(where: { $0.id == spaceID }),
                openChat: { prefill in
                    closeDuoSpace()
                    if vm.activeLane != .home { returnHome() }
                    openHomeChat(prefill: prefill)
                },
                sendToChat: { prompt in
                    closeDuoSpace()
                    if vm.activeLane != .home { returnHome() }
                    sendToHomeChat(prompt)
                },
                onBack: { closeDuoSpace() }
            )
            .id(spaceID)
        }
    }

    /// Everything `transcriptList` shows that is this view's own (see `ChatTranscriptIsland`).
    /// A value the transcript starts to show must be added here, or it goes stale.
    struct TranscriptInputs: Equatable {
        let layout: ConversationReadingLayout
        let jumpToTurnID: UUID?
        let jumpToTurnNonce: Int
        let showInspector: Bool
        let inspectorSegment: CantripInspectorSegment
        let agentInspectorSegment: CantripAgentInspectorSegment
        let inspectedActivityMessageID: String?
        let mascotName: String
        let pairingOnboardingDeferred: Bool
        let gatewayConfigured: Bool
        /// Not shown, but an older copy of the builder's actions would read older values of these.
        let scenePhase: ScenePhase
        let colorScheme: ColorScheme
        let reduceMotion: Bool
    }

    var transcriptInputs: TranscriptInputs {
        TranscriptInputs(
            layout: conversationLayout, jumpToTurnID: jumpToTurnID, jumpToTurnNonce: jumpToTurnNonce,
            showInspector: showInspector, inspectorSegment: inspectorSegment,
            agentInspectorSegment: agentInspectorSegment,
            inspectedActivityMessageID: inspectedActivityMessageID, mascotName: mascotName,
            pairingOnboardingDeferred: pairingOnboardingDeferred, gatewayConfigured: env.isConfigured,
            scenePhase: scenePhase, colorScheme: colorScheme, reduceMotion: reduceMotion
        )
    }

    @ViewBuilder
    var transcriptList: some View {
        #if os(iOS)
        CantripTranscriptCollectionView(
            rows: buildIOSTranscriptRows(),
            scrollRequest: vm.scrollToLatestRequest,
            sendPromptNonce: vm.sendPromptScrollNonce,
            sendPromptAnchorID: vm.sendPromptAnchorID,
            sendPromptWasEmpty: vm.sendPromptWasEmpty,
            scrollToTargetID: jumpToTurnID.map { AnyHashable($0) },
            scrollToTargetNonce: jumpToTurnNonce,
            prependRevision: vm.historyPrependRevision,
            prependAnchorID: vm.historyPrependAnchor.map { AnyHashable($0) },
            horizontalMargin: usesWideReadingColumn ? conversationLayout.horizontalMargin : 0,
            latestButtonStyle: .cantrip,
            dismissKeyboard: { composerFocused = false },
            loadOlder: {
                guard vm.activeLane.usesCantripRemote else { return }
                remote.requestOlderMessages()
            }
        )
        // Mentions of open tabs open them, like handoff cards.
        .cantripMentionLinks(remote: remote, onOpenTab: vm.activeLane.usesCantripRemote ? { openTab($0) } : nil)
        #else
        ChatTranscriptScrollView(
            scrollRequest: vm.scrollToLatestRequest,
            sendPromptNonce: vm.sendPromptScrollNonce,
            sendPromptAnchorID: vm.sendPromptAnchorID,
            sendPromptWasEmpty: vm.sendPromptWasEmpty,
            scrollToTargetID: jumpToTurnID,
            scrollToTargetNonce: jumpToTurnNonce,
            prependRevision: vm.historyPrependRevision,
            prependAnchor: vm.historyPrependAnchor,
            dismissKeyboard: { composerFocused = false },
            loadOlder: {
                guard vm.activeLane.usesCantripRemote else { return }
                remote.requestOlderMessages()
            }
        ) {
            if vm.activeLane.usesCantripRemote {
                CantripHistoryControls(model: remote)
                if vm.activeLane == .cantrip, let session = remote.selectedSession,
                   session.id == remote.selectedSessionID, let child = session.child, let parentID = session.parentID {
                    CantripChildTabBanner(child: child, onOpenParent: {
                        if CantripSwipeTaps.allowsTap() { openTab(parentID) }
                    }, onOpenApproval: {
                        if CantripSwipeTaps.allowsTap() { remote.openApproval(forRepository: child.repoName) }
                    })
                }
            }
            let hasOutboxItems = vm.activeLane.usesCantripRemote
                && remote.selectedSessionID.map { !remote.outboxItems(forSession: $0).isEmpty } == true
            if vm.turns.isEmpty && !hasOutboxItems { emptyState }
            let transcriptMessages = remote.selectedSession?.transcript ?? []
            let derived = vm.activeLane.usesCantripRemote
                ? vm.transcriptCaches.derivations(of: transcriptMessages) : .empty
            let threadLines = derived.threadLines
            let foldedConsultations = derived.foldedConsultations
            let canReply = vm.activeLane.usesCantripRemote
                && remote.selectedSession?.supportsMessageReplies == true
            let latestBrowserReplyID = derived.latestBrowserReplyID
            let canInspectPage = vm.activeLane.usesCantripRemote
                && remote.selectedSession?.isLocalPrivate != true
                && remote.selectedSession?.isMuse != true
            let threadReplies = TurnThreadReplies.counts(in: remote)
            ForEach(vm.turns) { turn in
                let remoteMessage = vm.activeLane.usesCantripRemote ? vm.remoteMessage(for: turn.id) : nil
                if let remoteMessage, foldedConsultations.foldedIDs.contains(remoteMessage.id) {
                    EmptyView()
                } else {
                    TurnView(
                        turn: turn,
                        remote: remote,
                        cantripSessionID: vm.activeLane.usesCantripRemote ? remote.selectedSessionID : nil,
                        remoteMessage: remoteMessage,
                        // Swipes that start on a card's button don't press it.
                        onAction: CantripSwipeTaps.tap { vm.send($0.command) },
                        onApproval: CantripSwipeTaps.tap { vm.approveRun($0, for: turn.id) },
                        // Home's handoff cards and a parent tab's child-tab cards open tabs.
                        onOpenTab: vm.activeLane.usesCantripRemote ? CantripSwipeTaps.tap { openTab($0) } : nil,
                        onOpenSpace: vm.activeLane == .home ? CantripSwipeTaps.tap { openHomeSpace($0) } : nil,
                        onReply: canReply ? CantripSwipeTaps.tap { draft in
                            guard let sessionID = remote.selectedSessionID else { return }
                            replyDrafts[remoteDraftKey(sessionID)] = draft
                            composerFocused = true
                        } : nil,
                        onJumpToMessage: CantripSwipeTaps.tap { messageID in
                            guard let turnID = vm.turnID(forRemoteMessageID: messageID) else { return }
                            jumpToTurnID = turnID
                            jumpToTurnNonce += 1
                        },
                        onOpenActivity: vm.activeLane.usesCantripRemote ? {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            inspectedActivityMessageID = remoteMessage?.id
                            if vm.activeLane == .cantrip, remote.selectedAgent != nil {
                                agentInspectorSegment = .activity
                            } else {
                                inspectorSegment = .activity
                            }
                            showInspector = true
                        } : nil,
                        onOpenReasoning: vm.activeLane.usesCantripRemote ? {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            inspectedActivityMessageID = remoteMessage?.id
                            if vm.activeLane == .cantrip, remote.selectedAgent != nil {
                                agentInspectorSegment = .activity
                            } else {
                                inspectorSegment = .activity
                            }
                            showInspector = true
                        } : nil,
                        onComposeReviewPrompt: vm.activeLane.usesCantripRemote ? CantripSwipeTaps.tap { prompt in
                            input = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? prompt
                                : input + "\n\n" + prompt
                            composerFocused = true
                        } : nil,
                        foldedConsultations: remoteMessage.flatMap { foldedConsultations.byOwner[$0.id] } ?? [],
                        isActivityInspected: showInspector
                            && ((vm.activeLane == .cantrip && remote.selectedAgent != nil && agentInspectorSegment == .activity)
                                || inspectorSegment == .activity)
                            && inspectedActivityMessageID == remoteMessage?.id,
                        isReasoningInspected: showInspector
                            && ((vm.activeLane == .cantrip && remote.selectedAgent != nil && agentInspectorSegment == .activity)
                                || inspectorSegment == .activity)
                            && inspectedActivityMessageID == remoteMessage?.id,
                        threadLine: remoteMessage.flatMap { threadLines[$0.id] },
                        isLatestBrowserReply: remoteMessage != nil && remoteMessage?.id == latestBrowserReplyID,
                        threadReplyCount: remoteMessage.flatMap { threadReplies[$0.id] } ?? 0,
                        onInspectPage: canInspectPage ? {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            composerFocused = false
                            remote.openBrowserInspector(for: remote.selectedSessionID)
                        } : nil,
                        onAttachBrowserContext: canInspectPage ? { attachment in
                            remote.setBrowserContextDraft(attachment, for: remote.selectedSessionID)
                            composerFocused = true
                        } : nil
                    )
                    .equatable()
                    .id(turn.id)
                    if vm.activeLane.usesCantripRemote, let message = remoteMessage,
                       message.isPreview == true {
                        CantripMessageDetailsButton(model: remote, message: message,
                                                    sessionID: remote.selectedSessionID ?? "")
                    }
                }
            }
            if vm.activeLane.usesCantripRemote {
                CantripOutboxTranscript(model: remote, sessionID: remote.selectedSessionID, style: .cantrip)
                CantripInputTranscript(model: remote)
            }
        }
        // Mentions of open tabs open them, like handoff cards.
        .cantripMentionLinks(remote: remote, onOpenTab: vm.activeLane.usesCantripRemote ? { openTab($0) } : nil)
        #endif
    }

    #if os(iOS)
    private func buildIOSTranscriptRows() -> [CantripTranscriptRow] {
        var rows: [CantripTranscriptRow] = []
        let usesRemote = vm.activeLane.usesCantripRemote
        let session = remote.selectedSession
        let sessionID = remote.selectedSessionID

        if usesRemote {
            if session?.supportsPagedHistory == true {
                var historyRev = Hasher()
                historyRev.combine(session?.hasOlderMessages == true)
                historyRev.combine(remote.isLoadingHistory)
                historyRev.combine(remote.olderHistoryError)
                historyRev.combine(remote.isMutating)
                rows.append(CantripTranscriptRow(
                    id: AnyHashable("chrome.history"),
                    revision: historyRev.finalize(),
                    estimatedHeight: remote.olderHistoryError != nil ? 52 : 28,
                    isChrome: true
                ) {
                    CantripHistoryControls(model: remote)
                })
            }
            if vm.activeLane == .cantrip, let session,
               session.id == sessionID, let child = session.child, let parentID = session.parentID {
                var childRev = Hasher()
                childRev.combine(parentID)
                childRev.combine(child.parentTitle)
                childRev.combine(child.stackedOnTitle)
                childRev.combine(child.statusLine)
                childRev.combine(child.state.rawValue)
                rows.append(CantripTranscriptRow(
                    id: AnyHashable("chrome.childBanner"),
                    revision: childRev.finalize(),
                    estimatedHeight: 56,
                    isChrome: true
                ) {
                    CantripChildTabBanner(child: child, onOpenParent: {
                        if CantripSwipeTaps.allowsTap() { openTab(parentID) }
                    }, onOpenApproval: {
                        if CantripSwipeTaps.allowsTap() { remote.openApproval(forRepository: child.repoName) }
                    })
                })
            }
        }

        let outboxItems: [CantripOutboxItem] = usesRemote
            ? (sessionID.map { remote.outboxItems(forSession: $0) } ?? [])
            : []

        if vm.turns.isEmpty && outboxItems.isEmpty {
            var emptyRev = Hasher()
            emptyRev.combine(vm.activeLane.rawValue)
            emptyRev.combine(remote.isConfigured)
            emptyRev.combine(pairingOnboardingDeferred)
            emptyRev.combine(session?.id)
            emptyRev.combine(session?.title)
            emptyRev.combine(remote.detailError)
            emptyRev.combine(mascotName)
            rows.append(CantripTranscriptRow(
                id: AnyHashable("chrome.empty"),
                revision: emptyRev.finalize(),
                estimatedHeight: 280,
                isChrome: true
            ) {
                emptyState
            })
        }

        let transcriptMessages = session?.transcript ?? []
        let derived = usesRemote ? vm.transcriptCaches.derivations(of: transcriptMessages) : .empty
        let threadLines = derived.threadLines
        let foldedConsultations = derived.foldedConsultations
        let canReply = usesRemote && session?.supportsMessageReplies == true
        let latestBrowserReplyID = derived.latestBrowserReplyID
        let canInspectPage = usesRemote
            && session?.isLocalPrivate != true
            && session?.isMuse != true
        let threadReplies = TurnThreadReplies.counts(in: remote)

        rows.reserveCapacity(rows.count + vm.turns.count + outboxItems.count + 2)
        for turn in vm.turns {
            let remoteMessage = usesRemote ? vm.remoteMessage(for: turn.id) : nil
            if let remoteMessage, foldedConsultations.foldedIDs.contains(remoteMessage.id) {
                continue
            }
            let folded = remoteMessage.flatMap { foldedConsultations.byOwner[$0.id] } ?? []
            let line = remoteMessage.flatMap { threadLines[$0.id] }
            let isActivityInspected = showInspector
                && ((vm.activeLane == .cantrip && remote.selectedAgent != nil && agentInspectorSegment == .activity)
                    || inspectorSegment == .activity)
                && inspectedActivityMessageID == remoteMessage?.id
            let isReasoningInspected = isActivityInspected
            let isLatestBrowserReply = remoteMessage != nil && remoteMessage?.id == latestBrowserReplyID
            let replyCount = remoteMessage.flatMap { threadReplies[$0.id] } ?? 0

            let rev = CantripTranscriptRow.revision(
                forTurn: turn,
                remoteMessage: remoteMessage,
                foldedConsultations: folded,
                threadLine: line,
                isActivityInspected: isActivityInspected,
                isReasoningInspected: isReasoningInspected,
                isLatestBrowserReply: isLatestBrowserReply,
                canReply: canReply,
                canInspectPage: canInspectPage,
                threadReplyCount: replyCount
            )
            let renderKey = CantripTranscriptRenderKey(CantripTurnRowRenderKey(
                turn: turn,
                remoteMessage: remoteMessage,
                foldedConsultations: folded,
                threadLine: line,
                isActivityInspected: isActivityInspected,
                isReasoningInspected: isReasoningInspected,
                isLatestBrowserReply: isLatestBrowserReply,
                canReply: canReply,
                canInspectPage: canInspectPage,
                threadReplyCount: replyCount
            ))
            let est = CantripTranscriptRow.estimateHeight(forTurn: turn, remoteMessage: remoteMessage)

            rows.append(CantripTranscriptRow(
                id: AnyHashable(turn.id),
                revision: rev,
                renderKey: renderKey,
                estimatedHeight: est
            ) {
                TurnView(
                    turn: turn,
                    remote: remote,
                    cantripSessionID: usesRemote ? sessionID : nil,
                    remoteMessage: remoteMessage,
                    onAction: CantripSwipeTaps.tap { vm.send($0.command) },
                    onApproval: CantripSwipeTaps.tap { vm.approveRun($0, for: turn.id) },
                    onOpenTab: usesRemote ? CantripSwipeTaps.tap { openTab($0) } : nil,
                    onOpenSpace: vm.activeLane == .home ? CantripSwipeTaps.tap { openHomeSpace($0) } : nil,
                    onReply: canReply ? CantripSwipeTaps.tap { draft in
                        guard let sid = remote.selectedSessionID else { return }
                        replyDrafts[remoteDraftKey(sid)] = draft
                        composerFocused = true
                    } : nil,
                    onJumpToMessage: CantripSwipeTaps.tap { messageID in
                        guard let targetTurnID = vm.turnID(forRemoteMessageID: messageID) else { return }
                        jumpToTurnID = targetTurnID
                        jumpToTurnNonce += 1
                    },
                    onOpenActivity: usesRemote ? {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        inspectedActivityMessageID = remoteMessage?.id
                        if vm.activeLane == .cantrip, remote.selectedAgent != nil {
                            agentInspectorSegment = .activity
                        } else {
                            inspectorSegment = .activity
                        }
                        showInspector = true
                    } : nil,
                    onOpenReasoning: usesRemote ? {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        inspectedActivityMessageID = remoteMessage?.id
                        if vm.activeLane == .cantrip, remote.selectedAgent != nil {
                            agentInspectorSegment = .activity
                        } else {
                            inspectorSegment = .activity
                        }
                        showInspector = true
                    } : nil,
                    onComposeReviewPrompt: usesRemote ? CantripSwipeTaps.tap { prompt in
                        input = input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? prompt
                            : input + "\n\n" + prompt
                        composerFocused = true
                    } : nil,
                    foldedConsultations: folded,
                    isActivityInspected: isActivityInspected,
                    isReasoningInspected: isReasoningInspected,
                    threadLine: line,
                    isLatestBrowserReply: isLatestBrowserReply,
                    threadReplyCount: replyCount,
                    onInspectPage: canInspectPage ? {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        composerFocused = false
                        remote.openBrowserInspector(for: remote.selectedSessionID)
                    } : nil,
                    onAttachBrowserContext: canInspectPage ? { attachment in
                        remote.setBrowserContextDraft(attachment, for: remote.selectedSessionID)
                        composerFocused = true
                    } : nil
                )
                .equatable()
            })

            if usesRemote, let message = remoteMessage, message.isPreview == true {
                rows.append(CantripTranscriptRow(
                    id: AnyHashable("preview:\(message.id)"),
                    revision: message.id.hashValue,
                    estimatedHeight: 44,
                    isChrome: true
                ) {
                    CantripMessageDetailsButton(model: remote, message: message, sessionID: sessionID ?? "")
                })
            }
        }

        if usesRemote {
            for item in outboxItems {
                var oRev = Hasher()
                oRev.combine(item.id)
                oRev.combine(item.status.rawValue)
                oRev.combine(item.acceptedMessageID)
                oRev.combine(item.lastError)
                oRev.combine(item.postAckSyncFailureCount)
                oRev.combine(item.postAckSyncError)
                oRev.combine(item.text)
                rows.append(CantripTranscriptRow(
                    id: AnyHashable("outbox:\(item.id.uuidString)"),
                    revision: oRev.finalize(),
                    renderKey: CantripTranscriptRenderKey(item),
                    estimatedHeight: 68
                ) {
                    CantripOutboxItemView(model: remote, item: item, style: .cantrip)
                })
            }

            let pendingInputs = remote.pendingInputRequests.filter { $0.kind != "question" }
            if !pendingInputs.isEmpty {
                var iRev = Hasher()
                iRev.combine(remote.isMutating)
                for req in pendingInputs {
                    iRev.combine(req.id)
                    iRev.combine(req.kind)
                }
                rows.append(CantripTranscriptRow(
                    id: AnyHashable("chrome.inputs"),
                    revision: iRev.finalize(),
                    estimatedHeight: CGFloat(pendingInputs.count) * 110,
                    isChrome: true
                ) {
                    CantripInputTranscript(model: remote)
                })
            }
        }
        return rows
    }
    #endif

    var transcriptIdentity: String {
        if vm.activeLane.usesCantripRemote {
            return "\(vm.activeLane.rawValue):\(remoteDraftKey(remote.selectedSessionID ?? ""))"
        }
        return "\(vm.activeLane.rawValue):\(env.selectedServerID?.uuidString ?? "legacy")"
    }

    @ViewBuilder var emptyState: some View {
        if vm.activeLane.usesCantripRemote, !remote.isConfigured, !pairingOnboardingDeferred {
            CantripPairingOnboardingView(
                remote: remote,
                onDefer: { pairingOnboardingDeferred = true },
                onOpenSettings: { showSettings = true }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
        VStack(spacing: 10) {
            Image(systemName: emptyStateIcon)
                .font(.system(size: 56)).foregroundStyle(.tint)
            if vm.activeLane.usesCantripRemote, !remote.isConfigured {
                Text("Not paired with a Mac yet").font(.title3.weight(.semibold))
                Text("Pair when you're ready, or open Settings to configure devices.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                HStack(spacing: 10) {
                    Button("Pair with Mac") { pairingOnboardingDeferred = false }
                        .buttonStyle(.borderedProminent)
                    Button("Open Settings") { showSettings = true }
                        .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            } else if vm.activeLane == .home {
                switch homeChatAvailability {
                case .ready:
                    Text("Hi, I'm \(CantripMascotName.display(mascotName))").font(.title3.weight(.semibold))
                    Text("Ask anything, create a task, or make an artifact.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                case .opening:
                    Text("Opening Cantrip Home…").font(.title3.weight(.semibold))
                    ProgressView().controlSize(.small)
                case .unavailable(let message):
                    Text("Cantrip Home unavailable").font(.title3.weight(.semibold))
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Open Settings") { showSettings = true }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                }
            } else if vm.activeLane == .cantrip {
                if let session = remote.selectedSession {
                    Text(session.title).font(.title3.weight(.semibold))
                    Text("Type or use voice to start this tab. Cantrip runs it on your Mac.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                } else if let tab = remote.loadingTab {
                    CantripTabLoadingState(model: remote, title: tab.title)
                } else {
                    Text("No tab open").font(.title3.weight(.semibold))
                    Text("Go back to Home and open a tab from the drawer, or start a new one.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Back to Home") { returnHomeAnimated() }
                        .buttonStyle(.borderedProminent)
                        .padding(.top, 4)
                }
            } else if env.isConfigured {
                Text("Talk to Hermes").font(.title3.weight(.semibold))
                Text("Type, or hold the mic to dictate and release to finish. Tap it to dictate hands-off; double-tap for continuous, hands-free voice.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                Text("Connect your gateway").font(.title3.weight(.semibold))
                Text("Open Settings and enter your Hermes gateway URL + API key to start.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Open Settings") { showSettings = true }.buttonStyle(.borderedProminent).padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity).padding(.top, 80).padding(.horizontal, 30)
        }
    }

    var emptyStateIcon: String {
        if vm.activeLane == .home {
            switch homeChatAvailability {
            case .ready: return "house.fill"
            case .opening: return "house"
            case .unavailable: return "house.slash"
            }
        }
        if vm.activeLane.usesCantripRemote {
            return remote.isConfigured
                ? "rectangle.stack.badge.plus"
                : "antenna.radiowaves.left.and.right.slash"
        }
        return env.isConfigured ? "waveform.circle.fill" : "gearshape.circle.fill"
    }

    var homeChatAvailability: CantripHomeChatAvailability {
        .resolve(
            isConfigured: remote.isConfigured,
            isHomeSelected: remote.isHomeSelected,
            isHomeSession: remote.selectedSession?.isCantripHome == true,
            error: remote.detailError
        )
    }

}
