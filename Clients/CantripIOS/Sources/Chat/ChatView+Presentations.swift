import SwiftUI

// Extracted modal presentation & lifecycle ViewModifiers for ChatView so SwiftUI's AttributeGraph
// evaluates each group in its own shallow node instead of nesting 25+ ModifiedContent layers in a
// single function stack frame (which can exceed iOS's 1 MB main-thread stack in Release builds).

struct ChatViewHomeSheetsModifier<InspectorPanel: View>: ViewModifier {
    let env: HermesEnv
    let remote: CantripRemoteModel
    let voice: VoiceController
    let vm: ChatViewModel
    let effectiveTraits: ChatDisplayTraits
    let usesInlineInspector: Bool
    @Binding var showSettings: Bool
    @Binding var settingsInitialPage: SettingsPage?
    @Binding var showInspector: Bool
    @Binding var showNewSpaceSheet: Bool
    @Binding var showSkills: Bool
    @Binding var showQueue: Bool
    @Binding var showBackgroundTasks: Bool
    @Binding var showHomeBackground: Bool
    let reloadCommands: () -> Void
    let sendToHomeChat: (String) -> Void
    let openTab: (String) -> Void
    @ViewBuilder let inspectorPanel: () -> InspectorPanel

    func body(content: Content) -> some View {
        content
            // Full screen: as a sheet it was a small card on an unfolded Duo and iPad.
            .fullScreenCover(
                isPresented: $showSettings,
                onDismiss: {
                    settingsInitialPage = nil
                    if vm.activeLane == .home {
                        Task {
                            await remote.selectHome()
                            vm.syncRemoteTranscript()
                        }
                    } else {
                        vm.gatewayDidChange()
                    }
                    reloadCommands()
                }
            ) {
                SettingsView(
                    env: env, remote: remote, voice: voice,
                    canChangeGateway: !vm.sending, displayTraits: effectiveTraits,
                    initialPage: settingsInitialPage
                )
            }
            .sheet(isPresented: Binding(
                get: { showInspector && !usesInlineInspector },
                set: { if !$0 { showInspector = false } }
            )) {
                inspectorPanel()
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showNewSpaceSheet) {
                CantripNewSpaceSheet { description in
                    showNewSpaceSheet = false
                    sendToHomeChat(CantripSpaceKit.createPrompt(description: description))
                }
            }
            .sheet(isPresented: $showSkills) {
                SkillsView(client: env.client) { skill in
                    showSkills = false
                    vm.send(skill.command)
                }
            }
            .sheet(isPresented: $showQueue) {
                if let sessionID = remote.selectedSessionID {
                    CantripQueueView(remote: remote, sessionID: sessionID)
                }
            }
            .sheet(isPresented: $showBackgroundTasks) {
                if let sessionID = remote.selectedSessionID {
                    CantripBackgroundTasksView(remote: remote, sessionID: sessionID)
                        .presentationDetents([.medium, .large])
                }
            }
            .sheet(isPresented: $showHomeBackground) {
                CantripHomeBackgroundView(
                    remote: remote,
                    openLog: {
                        showHomeBackground = false
                        remote.prepareToOpenHomeBackgroundLog()
                        env.select(.cantrip)
                    },
                    openSession: { id in
                        showHomeBackground = false
                        remote.prepareToOpenHomeRun(sessionID: id)
                        env.select(.cantrip)
                    },
                    openTab: { id in
                        showHomeBackground = false
                        openTab(id)
                    }
                )
                .presentationDetents([.medium, .large])
            }
    }
}

struct ChatViewRemoteSheetsModifier: ViewModifier {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var menuUsageModel: CopilotUsageModel
    @Binding var showGitHubBuilds: Bool
    @Binding var showCantripMemory: Bool
    @Binding var showMascotCustomization: Bool
    @Binding var renamingRemoteSession: CantripRemoteSession?
    @Binding var showCantripMaintenance: Bool
    @Binding var showCopilotUsage: Bool

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showGitHubBuilds) {
                GitHubBuildsView(remote: remote)
            }
            .sheet(isPresented: $showCantripMemory) {
                CantripMemoryView(remote: remote)
            }
            .sheet(isPresented: $showMascotCustomization) {
                CantripMascotCustomizationView()
                    .cantripPersonalMascot(remote.privateMascot)
                    .cantripHostMascot(remote.hostMascot)
            }
            .sheet(item: $renamingRemoteSession) { session in
                CantripTabRenameSheet(model: remote, session: session)
            }
            .cantripSectionPrompt(model: remote)
            .sheet(item: $remote.modelSettingsSession) { session in
                CantripSessionSettingsView(model: remote, session: session, identity: remote.usageIdentity)
            }
            .sheet(item: $remote.inputRequestsSession) { session in
                CantripInputRequestsView(model: remote, session: session)
            }
            .sheet(isPresented: $remote.showingMacAccess) {
                NavigationStack { CantripMacAccessView(remote: remote) }
            }
            .sheet(isPresented: $remote.showingAgentWindows) {
                NavigationStack {
                    CantripAgentWindowsView(remote: remote) { id in Task { await remote.openAgentWindowTab(id) } }
                }
            }
            .sheet(isPresented: $remote.showingMCPServers) {
                CantripMCPServersView(remote: remote, tabID: remote.mcpServersTab)
            }
            .sheet(isPresented: $remote.showingSkills) {
                CantripSkillsView(remote: remote)
            }
            .sheet(isPresented: $remote.showingBackends) {
                CantripBackendsView(remote: remote)
            }
            .sheet(isPresented: $showCantripMaintenance) {
                CantripMaintenanceSheet(remote: remote)
            }
            .sheet(isPresented: $showCopilotUsage) {
                CopilotUsageView(model: menuUsageModel, remote: remote)
            }
    }
}

struct ChatViewAgentSheetsModifier: ViewModifier {
    let remote: CantripRemoteModel
    @Binding var editingAgent: CantripSpecialistAgent?
    @Binding var showingAgentCreator: Bool
    @Binding var showingRuleLibrary: Bool
    let openAgent: (String) -> Void
    let onDeletedActiveAgent: () -> Void
    let onAttachBrowserContext: (CantripBrowserContextAttachment, String?) -> Void

    func body(content: Content) -> some View {
        content
            .modifier(CantripBrowserInspectorPresenter(remote: remote, onAttach: onAttachBrowserContext))
            .sheet(item: $editingAgent) { agent in
                CantripAgentProfileEditorView(
                    remote: remote,
                    agent: agent,
                    onOpenRuleLibrary: {
                        editingAgent = nil
                        showingRuleLibrary = true
                    },
                    onDeleted: {
                        if remote.selectedAgentID == agent.id {
                            onDeletedActiveAgent()
                        }
                    },
                    onDismiss: { editingAgent = nil }
                )
            }
            .sheet(isPresented: $showingAgentCreator) {
                CantripAgentCreatorView(
                    remote: remote,
                    onOpenRuleLibrary: {
                        showingAgentCreator = false
                        showingRuleLibrary = true
                    },
                    onCreated: { created in
                        openAgent(created.id)
                    },
                    onDismiss: { showingAgentCreator = false }
                )
            }
            .sheet(isPresented: $showingRuleLibrary) {
                CantripSharedRuleLibraryView(remote: remote) {
                    showingRuleLibrary = false
                }
            }
    }
}

struct ChatViewAlertsAndVoiceModifier: ViewModifier {
    let remote: CantripRemoteModel
    let voice: VoiceController
    @ObservedObject var vm: ChatViewModel
    @Binding var showRenameLocalTab: Bool
    @Binding var tabName: String
    @Binding var showVoiceMode: Bool
    @Binding var imageSendError: String?

    func body(content: Content) -> some View {
        content
            .alert("Rename Tab", isPresented: $showRenameLocalTab) {
                TextField("Tab name", text: $tabName)
                Button("Cancel", role: .cancel) {}
                Button("Save") { vm.renameTab(tabName) }
            } message: {
                Text("Up to 80 characters. Leave blank to use the automatic name.")
            }
            .alert("Tab could not be changed", isPresented: Binding(
                get: { vm.tabActionError != nil },
                set: { if !$0 { vm.tabActionError = nil } }
            )) {
                Button("OK") { vm.tabActionError = nil }
            } message: {
                Text(vm.tabActionError ?? "")
            }
            .fullScreenCover(
                isPresented: $showVoiceMode,
                onDismiss: vm.leaveVoiceMode
            ) {
                VoiceModeView(
                    voice: voice,
                    vm: vm,
                    onClose: { showVoiceMode = false },
                    remote: remote
                )
                .cantripPersonalMascot(remote.privateMascot)
                .cantripHostMascot(remote.hostMascot)
            }
            .modifier(CantripThreadPresenter(remote: remote))
            .alert("Message not confirmed", isPresented: Binding(
                get: { imageSendError != nil },
                set: { if !$0 { imageSendError = nil } }
            )) {
                Button("OK") { imageSendError = nil }
            } message: {
                Text(imageSendError ?? "")
            }
    }
}

struct ChatViewSessionObserversModifier: ViewModifier {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var voice: VoiceController
    @ObservedObject var vm: ChatViewModel
    let duoSidebarOverlays: Bool
    let usesDuoTabPicker: Bool
    let showRemoteTabs: Bool
    let composerFocused: Bool
    let homeSection: CantripHomeSection
    let showVoiceMode: Bool
    let showSettings: Bool
    let input: String
    let onDuoSidebarOverlaysChanged: () -> Void
    let onShowRemoteTabsChanged: (Bool) -> Void
    let onComposerFocusedChanged: (Bool, Bool) -> Void
    let onHomeSectionChanged: (CantripHomeSection) -> Void
    let onActiveLaneChanged: (ExecutionLane) -> Void
    let onTabDrawerRequested: () -> Void
    let onShowVoiceModeChanged: (Bool) -> Void
    let onDictationChanged: (DictationOutcome?) -> Void
    let onInputChanged: (String) -> Void
    let onShowSettingsChanged: (Bool) -> Void
    let onEnvServerChanged: () -> Void
    let onRemoteServerChanged: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: duoSidebarOverlays) { _, _ in onDuoSidebarOverlaysChanged() }
            .onChange(of: showRemoteTabs) { _, showing in onShowRemoteTabsChanged(showing) }
            .onChange(of: composerFocused) { wasFocused, focused in onComposerFocusedChanged(wasFocused, focused) }
            .onChange(of: homeSection) { _, section in onHomeSectionChanged(section) }
            .onChange(of: vm.activeLane) { _, lane in onActiveLaneChanged(lane) }
            .onChange(of: remote.tabDrawerRequest) { _, _ in onTabDrawerRequested() }
            .onChange(of: showVoiceMode) { _, showing in onShowVoiceModeChanged(showing) }
            .onChange(of: voice.dictation) { _, outcome in onDictationChanged(outcome) }
            .onChange(of: input) { _, text in onInputChanged(text) }
            .onChange(of: showSettings) { _, showing in onShowSettingsChanged(showing) }
            .onChange(of: env.selectedServerID) { _, _ in onEnvServerChanged() }
            .onChange(of: remote.selectedServerID) { _, _ in onRemoteServerChanged() }
    }
}

struct ChatViewLifecycleObserversModifier: ViewModifier {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var vm: ChatViewModel
    @ObservedObject var router: AppRouter
    let scenePhase: ScenePhase
    let paused: Bool
    let transcriptIdentity: String
    let effectiveTraits: ChatDisplayTraits
    let usesDuoTopBar: Bool
    let isDuoDevice: Bool
    let hidesSystemSideColumn: Bool
    let onAppearAction: () -> Void
    let onStartVoiceMode: (Bool) -> Void
    let onPausedChanged: (Bool) -> Void
    let onExecutionLaneChanged: (ExecutionLane) -> Void
    let onSendingChanged: (Bool) -> Void
    let onTranscriptRevisionChanged: () -> Void
    let onSelectedSessionChanged: () -> Void
    let onTranscriptIdentityChanged: (String, String) -> Void
    let onNotificationNavigation: () -> Void
    let onHomeBackgroundFocus: (String?) -> Void
    let onScenePhaseChanged: (ScenePhase) -> Void
    let onDisplayTraitsChanged: (ChatDisplayTraits) -> Void
    let onHingeStatusChanged: (CantripHingeStatus) -> Void
    let onInitialTask: () async -> Void

    func body(content: Content) -> some View {
        content
            .cantripPersonalMascot(remote.privateMascot)
            .cantripHostMascot(remote.hostMascot)
            .onAppear(perform: onAppearAction)
            .onChange(of: router.startVoiceMode) { _, start in onStartVoiceMode(start) }
            .onChange(of: paused) { _, isPaused in onPausedChanged(isPaused) }
            .onChange(of: env.executionLane) { _, lane in onExecutionLaneChanged(lane) }
            .onChange(of: vm.sending) { _, sending in onSendingChanged(sending) }
            .onChange(of: remote.transcriptRevision) { _, _ in onTranscriptRevisionChanged() }
            .onChange(of: remote.selectedSessionID) { _, _ in onSelectedSessionChanged() }
            .onChange(of: transcriptIdentity) { prev, curr in onTranscriptIdentityChanged(prev, curr) }
            .onChange(of: remote.notificationNavigationID) { _, _ in onNotificationNavigation() }
            .onChange(of: remote.homeBackgroundFocus) { _, focus in onHomeBackgroundFocus(focus) }
            .onChange(of: scenePhase) { _, phase in onScenePhaseChanged(phase) }
            .task { await onInitialTask() }
            .environment(\.chatDisplayTraits, effectiveTraits)
            .environment(\.cantripDuoTopBar, usesDuoTopBar)
            .modifier(ChatDisplayObserver(onChange: onDisplayTraitsChanged))
            .background {
                Color.clear
                    .modifier(CantripDuoHingeObserver(onChange: onHingeStatusChanged))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .modifier(CantripDuoDisableVerticalBar(disabled: isDuoDevice))
            #if os(iOS)
            .statusBarHidden(hidesSystemSideColumn)
            #endif
            .onChange(of: hidesSystemSideColumn, initial: true) { _, hidden in
                CantripDuoSystemBars.setStatusBarHidden(hidden)
            }
    }
}
