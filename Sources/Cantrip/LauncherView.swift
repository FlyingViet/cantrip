import SwiftUI
import AppKit
import Combine

struct LauncherView: View {
    @ObservedObject var manager: SessionManager
    /// Active session — manager forwards child objectWillChange, so
    /// observing the manager is sufficient for re-rendering.
    var session: ChatSession { manager.active }
    /// Tabs streaming, queued, or running a shell command, and Home's queued and running tasks;
    /// restarting would cut them off.
    var busySessionCount: Int {
        manager.sessions.filter { $0.isStreaming || !$0.queued.isEmpty || $0.shell.isRunning }.count
            + CantripHomeStore.shared.runner.jobs.count
    }
    var shell: PersistentShell { session.shell }
    @ObservedObject var settings = AppSettings.shared
    @StateObject var speech = SpeechRecognizer()
    @State var query = ""
    @State var tabDrafts: [UUID: String] = [:]
    /// Per-tab quote-reply target waiting to be sent with the next prompt.
    @State var replyTargets: [UUID: MessageReplyReference] = [:]
    @State var scrollToMessageID: UUID? = nil
    @State var suppressVoiceSubmission = false
    @State var deliveryMode: MessageDeliveryMode = .auto
    @State var showSettings = false
    @FocusState var inputFocused: Bool
    var onDismiss: () -> Void
    var onSizeChange: (CGSize) -> Void = { _ in }
    var onKeepVisibleChange: (Bool) -> Void = { _ in }
    /// Opens Cantrip's Settings window; false where there's none (macOS before 26), and the
    /// panel shows its own Settings column instead.
    var onOpenSettings: () -> Bool = { false }
    var onOpenHomeWindow: () -> Void = {}
    /// Posted to show the panel's Settings column where there's no Settings window.
    static let showSettingsNotification = Notification.Name("CantripShowPanelSettings")
    @State var pinned = false
    @State var showSteps = false
    @State var progressPaneSection = ProgressPaneSection.steps
    /// Turn currently focused in the right Activity Inspector (nil = latest turn with activity).
    @State var inspectedActivityMessageID: UUID? = nil
    @StateObject var fileSearch = FileSearch.shared
    @ObservedObject var usage = UsageTracker.shared
    @ObservedObject var updater = UpdateChecker.shared
    @ObservedObject var metrics = PanelMetrics.shared
    @State var showUsage = false
    @State var showHistory = false
    @State var showArtifacts = false
    @State var historySearch = ""
    @State var historyEntries: [HistoryEntry] = []
    @State var archivedSessions: [SessionManager.ArchivedSession] = []
    @State var renamingSession: ChatSession?
    @State var modelSettingsSession: ChatSession?
    @State var showingInputRequests = false
    @State var tabName = ""
    /// The tab "Move to Section > New Section..." files under the section being named.
    @State var sectioningSession: ChatSession?
    @State var sectionName = ""
    @State var editingSections = false
    @State var creatingSection = false
    @State var renamingSection: TabSection?
    @State var deletingSection: TabSection?
    @ObservedObject var childTabStore = ChildTabStore.shared
    /// A child tab whose Discard is waiting for confirmation.
    @State var discardingChild: ChildTab?
    /// A child tab whose Run in This Tab Instead is waiting for confirmation.
    @State var requeueingChild: ChildTab?
    @State var childTabError: String?
    /// Why Continue on a failed message couldn't start (offline, busy).
    @State var continueError: String?
    /// Delete Message's confirmation, then its error when the Mac couldn't delete it.
    @State var deletingMessage: MessageDeletionRequest?
    @State var deleteMessageError: String?
    /// The section header a dragged tab or section is over.
    @State var sectionDropTarget: String?
    @ObservedObject var sectionCollapse = TabSectionCollapse.shared
    /// Instant caption for whichever toolbar icon is hovered.
    @State var toolbarHint: String?
    /// Council seat column visibility (collapsible to a slim strip).
    @State var showCouncilPanes = true
    // Inner-pane widths, user-draggable via PaneDivider (persisted).
    @AppStorage("councilPaneUserWidth") var councilPaneUserWidth = 300.0
    @AppStorage("settingsPaneUserWidth") var settingsPaneUserWidth = 330.0
    @AppStorage("stepsPaneUserWidth") var stepsPaneUserWidth = 280.0
    // Plugins ("Extensions"): popover, approve-on-install flow, and the
    // dashboard pane a panel-plugin renders into.
    @ObservedObject var pluginManager = PluginManager.shared
    @State var showExtensions = false
    @State var pendingApproval: Plugin?
    @State var pluginReloadToken = 0
    @AppStorage("activePluginPanel") var activePluginPanelID = ""
    @AppStorage("pluginPaneUserWidth") var pluginPaneUserWidth = 320.0
    // Window sizing inputs: the laid-out content, plus how far the
    // floating suggestions dropdown reaches (it's overlay-only, so the
    // window must be told to make room downward when it's taller than
    // what's beneath it).
    @State var measuredContentSize = CGSize.zero
    /// The composer's frame in the panel's coordinate space — the
    /// dropdown pins its top edge to this frame's bottom.
    @State var inputBarFrame = CGRect.zero
    /// Natural (unscrolled) height of the suggestion rows, so the
    /// dropdown can size to its content below the scroll cap.
    @State var suggestionListHeight: CGFloat = 0
    /// The tab backend's commands, skills and Cantrip scripts for "/" suggestions.
    @State var commandList: BackendCommandList?
    @State var commandListSession: UUID?
    @State var commandsLoading = false
    /// Keyboard-highlighted suggestion row (index into `commandMatches`).
    @State var commandHighlight: Int?
    /// Escape hides the suggestions for exactly this text.
    @State var dismissedSlashText: String?
    /// Tabs picked from the "@" list, per tab; sent as mention tokens (TabMentions).
    @State var tabMentions: [UUID: [TabMentions.Pick]] = [:]
    /// Keyboard-highlighted row of the "@" list (index into `mentionMatches`).
    @State var mentionHighlight: Int?
    /// Escape hides the "@" list for the "@" at this place ("<tab ID> <offset>").
    @State var dismissedMention: String?
    /// The text field's current and smallest (one-line) heights; the
    /// difference is what extra lines added.
    @State var composerHeight: CGFloat = 0
    @State var composerOneLineHeight = CGFloat.infinity
    @State var showTerminal = false
    @State var terminalCommand = ""
    @State var terminalHistoryIndex: Int?
    @State var terminalHistoryDraft = ""
    @StateObject var remoteConnection = RemoteConnection()

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            mainColumn
                // Council seat panes get their own width on top of the
                // configured width, so the main transcript isn't squeezed
                // (kept in lockstep with sidebarExtra — see its comment).
                .frame(width: effectiveContentWidth + councilPaneWidth)
            if !manager.showingRemote, showSettings {
                PaneDivider(width: paneBinding($settingsPaneUserWidth, range: 280...560),
                            range: 280...560)
                settingsSidebar
            }
            if !manager.showingRemote, showSteps {
                PaneDivider(width: paneBinding($stepsPaneUserWidth, range: 220...480),
                            range: 220...480)
                stepsSidebar
            }
            if !manager.showingRemote, let plugin = activePluginPanel {
                PaneDivider(width: paneBinding($pluginPaneUserWidth, range: 240...640),
                            range: 240...640)
                pluginSidebar(plugin)
            }
        }
        .padding(.bottom, 6)
        .fixedSize(horizontal: false, vertical: true)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(privateTintOverlay)
        .overlay(panelBorder)
        .background(GeometryReader { geo in
            Color.clear
                .preference(key: ContentSizeKey.self, value: geo.size)
        })
        .coordinateSpace(name: "panel")
        .sheet(isPresented: Binding(
            get: { modelSettingsSession != nil },
            set: { if !$0 { modelSettingsSession = nil } }
        )) {
            if let chat = modelSettingsSession {
                if chat.isLocalPrivate { PrivateLocalSettingsView(session: chat) }
                else { SessionModelSettingsView(session: chat) }
            }
        }
        .sheet(isPresented: $editingSections) {
            TabSectionsEditor(manager: manager)
        }
        .sheet(isPresented: $showingInputRequests) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Secure Input").font(.headline)
                ScrollView { RemoteInputView(session: session, secureOnly: true) }
                Button("Done") { showingInputRequests = false }
            }.padding(20).frame(width: 600, height: 480)
        }
        .alert("Rename Tab", isPresented: Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } }
        ), presenting: renamingSession) { chat in
            TextField("Tab name", text: $tabName)
            Button("Cancel", role: .cancel) { renamingSession = nil }
            Button("Save") {
                do { try chat.updateTab(name: tabName) }
                catch { manager.tabActionError = error.localizedDescription }
                renamingSession = nil
            }
        } message: { _ in
            Text("Up to 80 characters. Leave blank to use the automatic name.")
        }
        .alert("New Section", isPresented: Binding(
            get: { sectioningSession != nil },
            set: { if !$0 { sectioningSession = nil } }
        ), presenting: sectioningSession) { chat in
            TextField("Section name", text: $sectionName)
            Button("Cancel", role: .cancel) { sectioningSession = nil }
            Button("Create") {
                do {
                    let section = try manager.createSection(named: sectionName)
                    try manager.setSection(section.id, for: chat.id)
                } catch { manager.tabActionError = error.localizedDescription }
                sectioningSession = nil
            }
        } message: { chat in
            Text("\(chat.title) moves into it. Sections group tabs in Cantrip Agent, Gateway and the browser.")
        }
        .alert("New Section", isPresented: $creatingSection) {
            TextField("Section name", text: $sectionName)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                do { try manager.createSection(named: sectionName) }
                catch { manager.tabActionError = error.localizedDescription }
            }
        } message: {
            Text("An empty section. Drop tabs on its header or use a tab's Move to Section. It shows on every device.")
        }
        .alert("Rename Section", isPresented: Binding(
            get: { renamingSection != nil },
            set: { if !$0 { renamingSection = nil } }
        ), presenting: renamingSection) { section in
            TextField("Section name", text: $sectionName)
            Button("Cancel", role: .cancel) {}
            Button("Save") {
                do { try manager.renameSection(section.id, to: sectionName) }
                catch { manager.tabActionError = error.localizedDescription }
            }
        } message: { _ in
            Text("Up to \(TabSectionStore.maximumNameLength) characters.")
        }
        .alert(deletingSection.map { "Delete \u{201C}\($0.name)\u{201D}?" } ?? "Delete Section?", isPresented: Binding(
            get: { deletingSection != nil },
            set: { if !$0 { deletingSection = nil } }
        ), presenting: deletingSection) { section in
            Button("Delete Section", role: .destructive) { deleteSection(section) }
            Button("Cancel", role: .cancel) {}
        } message: { section in
            let count = tabCount(section)
            Text("Its \(count == 1 ? "tab moves" : "\(count) tabs move") back to Tabs. No tabs are closed.")
        }
        .modifier(ChildTabAlerts(discarding: $discardingChild, requeueing: $requeueingChild,
                                 error: $childTabError, perform: performChildAction))
        .alert("Delete this message?", isPresented: Binding(
            get: { deletingMessage != nil },
            set: { if !$0 { deletingMessage = nil } }
        ), presenting: deletingMessage) { request in
            Button("Delete", role: .destructive) {
                do { try request.session.deleteExchange(containing: request.messageID) }
                catch { deleteMessageError = error.localizedDescription }
                deletingMessage = nil
            }
            Button("Cancel", role: .cancel) { deletingMessage = nil }
        } message: { _ in
            Text(MessageDeletionRequest.explanation)
        }
        .alert("Message Not Deleted", isPresented: Binding(
            get: { deleteMessageError != nil },
            set: { if !$0 { deleteMessageError = nil } }
        )) {
            Button("OK") { deleteMessageError = nil }
        } message: {
            Text(deleteMessageError ?? "")
        }
        .keepingLauncherPanelOpen(while: presentingPanelModal)
        .alert("Tab Protected", isPresented: Binding(
            get: { manager.tabActionError != nil || session.tabActionError != nil },
            set: { if !$0 { manager.tabActionError = nil; session.tabActionError = nil } }
        )) {
            Button("OK") { manager.tabActionError = nil; session.tabActionError = nil }
        } message: {
            Text(manager.tabActionError ?? session.tabActionError ?? "")
        }
        // The floating dropdown lives at PANEL level, explicitly placed:
        // top edge at the composer's measured bottom, expanding downward
        // over whatever is beneath (Spotlight-style). Overlays draw above
        // the whole base composite, so no zIndex juggling is needed.
        .overlay(alignment: .topLeading) {
            if !manager.showingRemote,
               lowerSectionVisible, hasSuggestions, inputBarFrame != .zero {
                suggestionsOverlay
                    .frame(width: inputBarFrame.width)
                    .offset(x: inputBarFrame.minX, y: inputBarFrame.maxY)
            }
        }
        .onPreferenceChange(ContentSizeKey.self) { size in
            measuredContentSize = size
            reportSize()
        }
        .onPreferenceChange(InputBarFrameKey.self) { frame in
            inputBarFrame = frame
            reportSize()
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .onChange(of: pinned) {
            onKeepVisibleChange(pinned || session.isStreaming)
        }
        .onChange(of: session.isStreaming) {
            onKeepVisibleChange(pinned || session.isStreaming)
        }
        .onChange(of: session.id) { previous, current in
            tabDrafts[previous] = query
            query = tabDrafts[current] ?? ""
            terminalCommand = ""
            resetTerminalHistoryNavigation()
            showTerminal = false
            if speech.isRecording { suppressVoiceSubmission = true }
            speech.stop()
            commandList = nil
            commandListSession = nil
            commandHighlight = nil
            mentionHighlight = nil
            dismissedMention = nil
            BackendCommandCatalog.shared.prefetch(session)
            if slashToken != nil { loadCommands() }
        }
        .onChange(of: session.workdir) {
            commandList = nil
            commandListSession = nil
            commandHighlight = nil
            if slashToken != nil { loadCommands() }
        }
        .onAppear { BackendCommandCatalog.shared.prefetch(session) }
        // Agent commands mirror into the terminal silently (background);
        // the toolbar icon signals activity — open it when you want to look.
        .onChange(of: session.focusRequested) { _, requested in
            if requested {
                inputFocused = true
                session.focusRequested = false
            }
        }
        .onChange(of: speech.transcript) { _, text in
            if speech.isRecording { query = text }
        }
        .onChange(of: query) { oldValue, newValue in
            if !session.isLocalPrivate {
                // An "@tab" being typed isn't a file search.
                fileSearch.search(newValue.contains(where: \.isNewline) || TabMentions.query(in: newValue) != nil ? "" : newValue)
                FileRAG.shared.prepare(for: newValue)
            }
            commandQueryChanged(from: oldValue, to: newValue)
            mentionQueryChanged(from: oldValue, to: newValue)
        }
        // Any file dropped on the panel becomes an attachment.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !manager.showingRemote, !session.isLocalPrivate else { return false }
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    DispatchQueue.main.async {
                        session.attachments.append(url.path)
                    }
                }
            }
            return true
        }
        // Live drag: layout follows the mouse.
        .onReceive(NotificationCenter.default.publisher(
            for: LauncherPanel.userResizingNotification)) { note in
            guard let size = note.userInfo?["size"] as? CGSize else { return }
            metrics.setLiveSize(totalWidth: size.width,
                                totalHeight: size.height,
                                sidebarExtra: sidebarExtra)
        }
        // Drag ended: adopt and remember the size.
        .onReceive(NotificationCenter.default.publisher(
            for: LauncherPanel.userResizedNotification)) { note in
            guard let size = note.userInfo?["size"] as? CGSize else { return }
            metrics.setUserSize(totalWidth: size.width,
                                totalHeight: size.height,
                                sidebarExtra: sidebarExtra)
        }
        // Voice mode loop: reply spoken → resume listening → dictation
        // ends → auto-submit.
        .onReceive(NotificationCenter.default.publisher(for: Self.showSettingsNotification)) { _ in
            withAnimation(.easeOut(duration: 0.15)) { showSettings = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: SpeechSynth.didFinish)) { _ in
            if settings.voiceMode, !session.isStreaming, !session.isLocalPrivate { speech.start() }
        }
        .onChange(of: speech.isRecording) { _, recording in
            if !recording, suppressVoiceSubmission {
                suppressVoiceSubmission = false
                return
            }
            if !recording, settings.voiceMode, !session.isLocalPrivate,
               !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submit()
            }
        }
    }

    /// Private mode wears purple so there's never doubt which mode
    /// you're typing in.
    var privateTintOverlay: some View {
        RoundedRectangle(cornerRadius: 16)
            .fill(Color.purple.opacity(!manager.showingRemote && session.isPrivate ? 0.08 : 0))
            .allowsHitTesting(false)
    }

    var panelBorder: some View {
        RoundedRectangle(cornerRadius: 16)
            .strokeBorder(!manager.showingRemote && session.isPrivate
                          ? Color.purple.opacity(0.55)
                          : Color.white.opacity(0.15))
    }

    var mainColumn: some View {
        VStack(spacing: 0) {
            sessionTabs
            Divider().opacity(0.3)
            if manager.showingRemote {
                RemoteConnectionView(connection: remoteConnection)
            } else {
                localSessionContent
            }
        }
        .background(sessionShortcuts)
    }

    var localSessionContent: some View {
        VStack(spacing: 0) {
            inputBar
                .background(
                    // ⌘↩ never reaches TextField.onSubmit (the modifier
                    // suppresses it), so register it as a real shortcut.
                    Group {
                        Button(action: { submit(interrupt: true) }) { EmptyView() }
                            .keyboardShortcut(.return, modifiers: .command)
                        Button(action: { submit(inject: true) }) { EmptyView() }
                            .keyboardShortcut(.return, modifiers: .option)
                    }
                    .buttonStyle(.plain)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                )
                // Report where the composer ends so the suggestions
                // dropdown can pin its top edge exactly there (see the
                // panel-level overlay in body) — Spotlight-style, always
                // fully below the typing area, never covering it.
                .background(GeometryReader { geo in
                    Color.clear.preference(
                        key: InputBarFrameKey.self,
                        value: geo.frame(in: .named("panel")))
                })
            if !lowerSectionVisible, hasSuggestions {
                suggestionList
            }
            if !session.attachments.isEmpty {
                attachmentChips
            }
            if !currentMentions.isEmpty {
                mentionChips
            }
            if let selection = session.selectionContext {
                selectionChip(selection)
            }
            if let replyTarget = replyTargets[session.id] {
                replyChip(replyTarget)
            }
            if !session.queued.isEmpty || session.isStreaming || session.deliveryStatus != nil || session.isWaitingOnActiveWait {
                queueView
            }
            if showTerminal {
                Divider().opacity(0.3)
                terminalView
            } else if showUsage {
                Divider().opacity(0.3)
                ScrollView { usageView }
                    .frame(maxHeight: lowerSectionMaxHeight)
            } else if showHistory {
                Divider().opacity(0.3)
                historyView
            } else if artifactsVisible {
                Divider().opacity(0.3)
                PanelArtifactsView(store: CantripHomeStore.shared, maxHeight: lowerSectionMaxHeight)
            } else if !session.messages.isEmpty || session.statusText != nil {
                Divider().opacity(0.3)
                conversationView
            }
        }
    }

    // MARK: - Input bar

    var inputBar: some View {
        VStack(spacing: 4) {
            MacDesktopStatusView()
            // Row 1: the essentials — clean, Spotlight-like.
            HStack(spacing: 10) {
                Button(action: {
                    if session.isLocalPrivate { modelSettingsSession = session }
                    else { toggleSettings() }
                }) {
                    Image(systemName: backendIcon)
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("\(backendBadge) — click for backend & settings")

                TextField(placeholder, text: $query, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20, weight: .light))
                    .lineLimit(1...6)
                    .focused($inputFocused)
                    .onKeyPress(keys: [.return, Self.keypadEnter], phases: [.down, .repeat],
                                action: handleModifiedReturn)
                    .onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape], phases: [.down, .repeat],
                                action: handleCommandKey)
                    .accessibilityHint(showsMentionSuggestions && !mentionMatches.isEmpty
                        ? "\(mentionMatches.count) tab suggestions. Up and Down arrows choose, Return or Tab mentions the tab, Escape hides them."
                        : slashToken != nil && !commandMatches.isEmpty
                        ? "\(commandMatches.count) command suggestions. Up and Down arrows choose, Tab inserts, Return runs, Escape hides them."
                        : "")
                    .onSubmit { submit() }
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: ComposerHeightKey.self, value: geo.size.height)
                    })
                    .onPreferenceChange(ComposerHeightKey.self) { height in
                        guard height > 1 else { return }
                        composerHeight = height
                        composerOneLineHeight = min(composerOneLineHeight, height)
                    }

                if session.isStreaming {
                    Button(action: session.stop) {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.red.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .help("Stop")
                }

                Button(action: toggleVoiceMode) {
                    Image(systemName: settings.voiceMode ? "mic.fill" : "mic")
                        .font(.system(size: 16))
                        .foregroundStyle(speech.isRecording
                                         ? Color.red
                                         : settings.voiceMode ? Color.accentColor : Color.secondary)
                        .visiblePulse(isActive: speech.isRecording)
                }
                .buttonStyle(.plain)
                .help(settings.voiceMode
                      ? "Stop voice conversation"
                      : "Start voice conversation — listens, sends, and speaks replies")
            }

            // Row 2: tools & toggles.
            toolbarRow
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    var toolbarRow: some View {
        HStack(spacing: 12) {
            Button(action: pickWorkdir) {
                HStack(spacing: 3) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                    if (session.workdir as NSString).standardizingPath != NSHomeDirectory() {
                        Text((session.workdir as NSString).lastPathComponent)
                            .font(.caption)
                            .lineLimit(1)
                            .frame(maxWidth: 90)
                    }
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Session working directory: \(session.workdir) — click to change")
            .hoverHint("Working directory — where commands & agents run", $toolbarHint)

            if let environment = EnvironmentProfiles.resolved(for: session.workdir) {
                Text(environment.label)
                    .font(.caption)
                    .lineLimit(1)
                    .foregroundStyle(environment.problems.isEmpty ? Color.secondary : Color.orange)
                    .help(EnvironmentCLI.describe(environment).joined(separator: "\n")
                          + "\n\nEvery backend, child tab and ! command here uses this profile (cantrip env).")
                    .accessibilityLabel("Environment profile \(environment.profile.name): \(environment.label)")
            }

            if isGitRepo {
                gitMenu
                    .hoverHint("Git quick actions for this repo", $toolbarHint)
            }

            if !session.isLocalPrivate && !session.isMuseTab {
                let sbMode = session.effectiveSandboxMode
                Button(action: { modelSettingsSession = session }) {
                    HStack(spacing: 3) {
                        Image(systemName: sbMode.isActive ? "checkmark.shield.fill" : "shield.slash")
                            .font(.system(size: 10.5))
                        Text(sbMode.shortLabel)
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .foregroundStyle(sbMode == .workspaceWriteOffline ? Color.indigo : (sbMode == .workspaceWrite ? Color.accentColor : Color.orange))
                    .background(
                        Capsule().fill((sbMode == .workspaceWriteOffline ? Color.indigo : (sbMode == .workspaceWrite ? Color.accentColor : Color.orange)).opacity(sbMode.isActive ? 0.12 : 0.06))
                    )
                    .overlay(
                        Capsule().strokeBorder((sbMode == .workspaceWriteOffline ? Color.indigo : (sbMode == .workspaceWrite ? Color.accentColor : Color.orange)).opacity(sbMode.isActive ? 0.35 : 0.55), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .help("Seatbelt Sandbox: \(sbMode.displayName) — click to configure Tab Settings")
                .hoverHint("Seatbelt Sandbox (\(sbMode.displayName)) — click for Tab Settings", $toolbarHint)
                .accessibilityLabel("Seatbelt sandbox \(sbMode.displayName)")
            }

            if let hint = toolbarHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }

            if updater.updateAvailable {
                Button(action: {
                    // A source install streams the update through the transcript like a
                    // ! command, so pull/build progress is visible.
                    UpdateChecker.shared.update(submit: { session.submit($0) }, idle: { busySessionCount == 0 })
                }) {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11))
                        Text(updater.isDownloading ? "Downloading update…"
                             : updater.commitsBehind > 0 || updater.releaseUpdateAvailable ? "New update" : "Rebuild needed")
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .fixedSize()
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .help(updater.commitsBehind > 0
                    ? "\(updater.commitsBehind) new commit\(updater.commitsBehind == 1 ? "" : "s") on GitHub — click to pull, rebuild, and relaunch (app restarts)"
                    : "The running app was built from older source than this checkout — click to rebuild and relaunch (app restarts)")
            }

            Spacer()

            councilMenu
                .disabled(session.isLocalPrivate || session.isMuseTab)
                .hoverHint("Council mode — several models answer in parallel, then the chair delivers a joint verdict", $toolbarHint)

            Button(action: {
                pluginManager.reload()
                pendingApproval = nil
                showExtensions.toggle()
            }) {
                Image(systemName: "puzzlepiece.extension")
                    .font(.system(size: 13))
                    .foregroundStyle(showExtensions || activePluginPanel != nil
                                     ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Extensions — your plugins (dashboards & MCP tools)")
            .hoverHint("Extensions — toggle plugins, open their dashboards", $toolbarHint)
            .popover(isPresented: $showExtensions, arrowEdge: .bottom) {
                extensionsPopover
            }

            Button(action: { session.isPrivate.toggle() }) {
                Image(systemName: session.isPrivate ? "eye.slash.fill" : "eye.slash")
                    .font(.system(size: 14))
                    .foregroundStyle(session.isPrivate ? Color.purple : Color.secondary)
            }
            .disabled(session.isLocalPrivate || session.isMuseTab)
            .buttonStyle(.plain)
            .help(session.isPrivate
                  ? "Private mode ON — this session isn't saved to transcripts, history, or memory"
                  : "Private mode — don't save this session anywhere")
            .hoverHint("Private mode — session saved nowhere", $toolbarHint)

            Button(action: toggleTerminal) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "greaterthan.square")
                        .font(.system(size: 15))
                        .foregroundStyle(showTerminal ? Color.accentColor
                            : terminalBusy ? Color.orange : Color.secondary)
                        .visiblePulse(isActive: terminalBusy && !showTerminal)
                    if terminalBusy && !showTerminal {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5, height: 5)
                            .offset(x: 3, y: -3)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(terminalBusy
                  ? "Terminal — a command is running in the background; click to watch"
                  : "Terminal — persistent shell inside the panel")
            .hoverHint(terminalBusy ? "Terminal — command running in background"
                                    : "Terminal — shell with persistent state (cd, env)",
                       $toolbarHint)

            if settings.cantripHomeEnabled {
                Button(action: toggleArtifacts) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 14))
                        .foregroundStyle(artifactsVisible ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("Artifacts — documents and media Cantrip Home saved")
                .hoverHint("Artifacts — open, find or save Home's files", $toolbarHint)
            }

            Button(action: toggleHistory) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 15))
                    .foregroundStyle(showHistory ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Browse past conversations")
            .hoverHint("History — past sessions & conversations", $toolbarHint)

            Button(action: toggleUsage) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 14))
                    .foregroundStyle(showUsage ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help("Usage & spending")
            .hoverHint("Usage — quotas & spending per backend", $toolbarHint)

            Button(action: { toggleProgressPane(.steps) }) {
                Image(systemName: "sidebar.trailing")
                    .font(.system(size: 15))
                    .foregroundStyle(showSteps && progressPaneSection == .steps
                                     ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(showSteps && progressPaneSection == .steps
                  ? "Hide progress sidebar" : "Show tool steps")
            .hoverHint("Progress — live tool steps & diffs", $toolbarHint)

            Button(action: { toggleProgressPane(.background) }) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "gearshape.2")
                        .font(.system(size: 15))
                        .foregroundStyle(showSteps && progressPaneSection == .background
                                         ? Color.accentColor
                                         : activeBackgroundTasks > 0 ? Color.orange : Color.secondary)
                        .visiblePulse(isActive: activeBackgroundTasks > 0
                                      && (!showSteps || progressPaneSection != .background))
                    if activeBackgroundTasks > 0 {
                        Circle()
                            .fill(Color.orange)
                            .frame(width: 5, height: 5)
                            .offset(x: 3, y: -3)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(showSteps && progressPaneSection == .background
                  ? "Hide background tasks" : "Show background tasks")
            .hoverHint(activeBackgroundTasks == 1
                       ? "Background — 1 task running"
                       : activeBackgroundTasks > 1
                           ? "Background — \(activeBackgroundTasks) tasks running"
                           : "Background — watchers and other background tasks",
                       $toolbarHint)

            Button(action: { pinned.toggle() }) {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .font(.system(size: 14))
                    .foregroundStyle(pinned ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(pinned ? "Unpin — panel hides when you click away"
                         : "Pin — panel stays visible while you work in other apps")
            .hoverHint("Pin — keep panel visible over other apps", $toolbarHint)

            Button(action: toggleScreenSharing) {
                Image(systemName: settings.attachScreen ? "macwindow.badge.plus" : "macwindow")
                    .font(.system(size: 15))
                    .foregroundStyle(settings.attachScreen ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)
            .help(settings.attachScreen
                  ? "Screen context on — queries include a screenshot taken when the panel opened"
                  : "Attach a screenshot of your screen to queries")
            .hoverHint("Screen context — let queries see your displays", $toolbarHint)

            Button(action: toggleSettings) {
                Image(systemName: showSettings ? "gearshape.fill" : "gearshape")
                    .font(.system(size: 14))
                    .foregroundStyle(showSettings ? Color.accentColor : Color.secondary)
            }
            .buttonStyle(.plain)

            // ("New conversation" button removed — ⌘N still works, and new
            // tabs (⌘T) are the natural fresh-start.)

            Menu {
                let archived = manager.archivedSessions()
                if archived.isEmpty {
                    Text("No archived sessions")
                } else {
                    Text("Reopen session")
                    ForEach(archived.prefix(8)) { entry in
                        Button("\(entry.title) — \(entry.date.formatted(date: .abbreviated, time: .shortened))") {
                            manager.restore(entry.id)
                        }
                    }
                }
                Divider()
                Button("Browse all in History…") { toggleHistory() }
            } label: {
                Image(systemName: "rectangle.stack.badge.plus")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            } primaryAction: {
                manager.newSession()
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Click: new session (⌘T) · menu: reopen a past session")
            .hoverHint("Sessions — click for new, open menu to restore", $toolbarHint)
        }
    }

    var backendIcon: String {
        if session.isLocalPrivate { return "lock.shield.fill" }
        switch session.effectiveBackendKind {
        case .claudeCode: return "terminal"
        case .copilot: return "airplane"
        case .copilotRemote: return "antenna.radiowaves.left.and.right"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        case .antigravity: return "sparkles"
        case .acp: return "bolt.horizontal.circle"
        case .localModel: return "cpu"
        }
    }

    /// ⌘1–9 select tabs; ⌘⇧[ / ⌘⇧] cycle.
    var sessionShortcuts: some View {
        Group {
            Button(action: selectRemote) { EmptyView() }
                .keyboardShortcut("1", modifiers: .command)
            ForEach(2..<10, id: \.self) { n in
                Button(action: {
                    let tabs = panelTabs
                    if tabs.indices.contains(n - 2) { manager.select(tabs[n - 2].id) }
                }) { EmptyView() }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
            Button(action: {
                manager.selectPrevious()
            }) { EmptyView() }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button(action: {
                manager.selectNext()
            }) { EmptyView() }
                .keyboardShortcut("]", modifiers: [.command, .shift])
        }
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
    }

    // MARK: - Session tabs

    var sessionTabs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button(action: selectRemote) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(remoteConnection.isConnected
                                  ? Color.green
                                  : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                            .accessibilityLabel(remoteConnection.isConnected
                                                ? "Connected"
                                                : "Disconnected")
                        shortcutBadge(1)
                        Text("Remote")
                            .font(.caption)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(manager.showingRemote
                                ? AnyShapeStyle(.quaternary)
                                : AnyShapeStyle(.clear),
                                in: Capsule())
                }
                .buttonStyle(.plain)
                .help(remoteConnection.isConnected
                      ? "Connected to remote Cantrip"
                      : "Connect to sessions on another Cantrip")

                let order = panelTabs
                if let groups = manager.tabSectionGroups() {
                    ForEach(groups) { group in
                        sectionPill(group)
                        ForEach(TabSectionCollapse.visible(group, collapsed: sectionCollapse.collapsed.contains(group.id),
                                                           activeID: activeTabID), id: \.id) { chat in
                            tabPill(chat, position: order.firstIndex { $0.id == chat.id } ?? 0, order: order)
                        }
                    }
                } else {
                    ForEach(Array(manager.sessions.enumerated()), id: \.element.id) { index, chat in
                        tabPill(chat, position: index, order: order)
                    }
                }
                ForEach(AwayTabs.all) { awayPill($0) }

                Button(action: {
                    manager.newSession()
                }) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("New session (⌘T)")

                Button(action: promptNewSection) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("New Section: group tabs on every device")
                .accessibilityLabel("New Section")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }

    /// Distinct WCAG-AA indigo token for tabs waiting on a registered `schedule wait` (#4338CA light / #A5B4FC dark).
    static let waitingIndigo = Color(nsColor: NSColor(name: nil) { appearance in
        let match = appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua, .aqua, .vibrantLight])
        let isDark = match == .darkAqua || match == .vibrantDark || match == .accessibilityHighContrastDarkAqua
        return isDark
            ? NSColor(srgbRed: 0.647, green: 0.706, blue: 0.988, alpha: 1)
            : NSColor(srgbRed: 0.263, green: 0.220, blue: 0.792, alpha: 1)
    })

    /// A tab another device runs. The panel can't show its conversation; the Home window can.
    func awayPill(_ tab: AwayTabs.Tab) -> some View {
        Button(action: onOpenHomeWindow) {
            HStack(spacing: 5) {
                if tab.needsAnswer {
                    Image(systemName: "questionmark.circle.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                } else if tab.isStreaming {
                    ProgressView().controlSize(.mini)
                }
                Text(tab.title).font(.caption).lineLimit(1).frame(maxWidth: 140)
                Text(tab.deviceName).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .opacity(tab.online ? 1 : 0.6)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(tab.online ? "Runs on \(tab.deviceName). Opens in the Home window." : "\(tab.deviceName) is offline. This tab runs there.")
        .accessibilityLabel("\(tab.title), on \(tab.deviceName)")
        .accessibilityValue(tab.state)
        .accessibilityHint("Opens the Home window")
    }

    /// A tab's pill; `position` is its place in `order`, the strip's display order.
    func tabPill(_ chat: ChatSession, position: Int, order: [ChatSession]) -> some View {
        let waitSummary = chat.isWaitingOnActiveWait ? chat.activeWaitSummary : nil
        return HStack(spacing: 0) {
            HStack(spacing: 5) {
                if !chat.pendingInputs.isEmpty {
                    Image(systemName: "questionmark.circle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                } else if chat.isStreaming {
                    ProgressView().controlSize(.mini)
                } else if chat.isWaitingOnActiveWait {
                    Image(systemName: "hourglass")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Self.waitingIndigo)
                        .accessibilityHidden(true)
                }
                if position < 8 {
                    shortcutBadge(position + 2)
                }
                if manager.parentID(ofChild: chat.id) != nil {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(ChildTabColors.lane)
                        .accessibilityHidden(true)
                }
                Text(chat.title)
                    .font(.caption)
                    .lineLimit(1)
                    .frame(maxWidth: 140)
                if chat.isLocked {
                    Image(systemName: chat.isLocalPrivate ? "lock.shield.fill" : "lock.fill")
                        .font(.system(size: 10))
                        .help(chat.isLocalPrivate ? "Permanent self-hosted-model tab. History is saved and available remotely." : "Locked tab - unlock from the tab menu to close")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, chat.isLocked ? 10 : 0)
            .padding(.vertical, 4)
            .overlay {
                SessionTabDragHandle(id: chat.id, title: chat.title,
                                     canDrag: manager.parentID(ofChild: chat.id) == nil) {
                    manager.select(chat.id)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(
                !chat.pendingInputs.isEmpty ? "Needs your input"
                : chat.isStreaming ? "Working"
                : waitSummary ?? ""
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(childParentTitle(chat).map { "Child tab of \($0)" } ?? "")
            .accessibilityAction { manager.select(chat.id) }
            if !chat.isLocked {
                Button(action: { manager.close(chat.id) }) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 24)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(chat.title)")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(isActiveTab(chat)
                    ? AnyShapeStyle(.quaternary)
                    : AnyShapeStyle(.clear),
                    in: Capsule())
        .contentShape(Capsule())
        .dropDestination(for: String.self) { items, _ in
            guard items.count == 1, let value = items.first,
                  value.hasPrefix("cantrip-tab:"),
                  let id = UUID(uuidString: String(value.dropFirst("cantrip-tab:".count))),
                  let source = order.firstIndex(where: { $0.id == id }),
                  let target = order.firstIndex(where: { $0.id == chat.id }),
                  id != chat.id else { return false }
            return moveTab(id, relativeTo: chat.id, after: source < target)
        }
        .help(waitSummary.map { "\($0) — Drag to reorder. Right-click for tab actions." }
              ?? "Drag to reorder. Right-click for tab actions.")
        .contextMenu {
            Button(chat.isLocalPrivate ? "Private Local Settings..." : "Model Settings...") { modelSettingsSession = chat }
            Button("Start Fresh") { startFresh(chat) }
                .disabled(chat.startFreshUnavailableReason != nil)
            if !chat.isLocalPrivate {
                Button(GitHubAuthMonitor.shared.signInMenuTitle) { chat.submitRemote("/login github", mode: .queue) }
                    .disabled(chat.isStreaming || !chat.queued.isEmpty)
            }
            Button("Rename Tab...") {
                tabName = chat.tabMetadata.customTitle ?? chat.title
                renamingSession = chat
            }
            Button(chat.isLocked ? "Unlock Tab" : "Lock Tab") {
                do { try chat.updateTab(isLocked: !chat.isLocked) }
                catch { manager.tabActionError = error.localizedDescription }
            }
            .disabled(chat.isLocalPrivate || chat.isMuseTab)
            if chat.supportsChildTabs {
                Toggle("Merge Child Tabs Only When Idle", isOn: Binding(
                    get: { chat.mergesChildTabsWhenIdle },
                    set: { value in
                        do { try chat.setMergesChildTabsWhenIdle(value) }
                        catch { manager.tabActionError = error.localizedDescription }
                    }))
                    .help("On: a finished child tab merges only once this tab's turn ends. Off: it merges as soon as it's clean and touches none of this tab's uncommitted files.")
            }
            if let parentID = manager.parentID(ofChild: chat.id) {
                Button("Open Parent Tab") { manager.select(parentID) }
            }
            if !chat.isPrivate, manager.parentID(ofChild: chat.id) == nil {
                Menu("Move to Section") {
                    let current = manager.sectionID(of: chat)
                    Toggle("Tabs", isOn: Binding(get: { current == nil }, set: { _ in fileTab(chat, in: nil) }))
                    ForEach(manager.tabSections) { section in
                        Toggle(section.name, isOn: Binding(get: { current == section.id },
                                                           set: { _ in fileTab(chat, in: section.id) }))
                    }
                    Divider()
                    Button("New Section...") {
                        sectionName = ""
                        sectioningSession = chat
                    }
                    Button("Edit Sections...") { editingSections = true }
                }
            }
            Divider()
            Button("Move Tab Left") {
                moveTab(chat.id, offset: -1)
            }
            .disabled(position == 0 || manager.parentID(ofChild: chat.id) != nil)
            Button("Move Tab Right") {
                moveTab(chat.id, offset: 1)
            }
            .disabled(position == order.count - 1 || manager.parentID(ofChild: chat.id) != nil)
            Divider()
            Button("Close Tab", role: .destructive) { manager.close(chat.id) }
                .disabled(chat.isLocked)
        }
    }

    /// An alert, sheet or dialog is up on the panel (it takes key focus; the panel must stay).
    var presentingPanelModal: Bool {
        modelSettingsSession != nil || editingSections || showingInputRequests || renamingSession != nil
            || sectioningSession != nil || creatingSection || renamingSection != nil || deletingSection != nil
            || manager.tabActionError != nil || session.tabActionError != nil
            || discardingChild != nil || requeueingChild != nil || childTabError != nil
            || deletingMessage != nil || deleteMessageError != nil
    }

    // MARK: Tab sections in the strip

    static let sectionDragPrefix = "cantrip-section:"

    /// The strip's tabs in display order (grouped by section; collapsed sections keep only busy tabs).
    var panelTabs: [ChatSession] { manager.panelTabs(collapsed: sectionCollapse.collapsed) }

    var activeTabID: UUID? {
        manager.showingRemote || !manager.sessions.indices.contains(manager.activeIndex)
            ? nil : manager.sessions[manager.activeIndex].id
    }

    func isActiveTab(_ chat: ChatSession) -> Bool { activeTabID == chat.id }

    func tabCount(_ section: TabSection) -> Int {
        manager.sessions.filter { manager.sectionID(of: $0) == section.id }.count
    }

    /// A section's header pill, like the browser strip: click to collapse, drag onto another
    /// header to reorder, drop a tab on it to file the tab, right-click for its actions.
    func sectionPill(_ group: TabSectionGroup) -> some View {
        let collapsed = sectionCollapse.collapsed.contains(group.id)
        let targeted = sectionDropTarget == group.id
        let count = group.sessions.count
        return HStack(spacing: 4) {
            Image(systemName: "chevron.right")
                .font(.system(size: 8, weight: .bold))
                .rotationEffect(.degrees(collapsed ? 0 : 90))
            Text(group.name)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .frame(maxWidth: 120)
            Text("\(count)")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(targeted ? AnyShapeStyle(Color.accentColor.opacity(0.18)) : AnyShapeStyle(.clear), in: Capsule())
        .overlay { Capsule().strokeBorder(Color.accentColor, lineWidth: 1.5).opacity(targeted ? 1 : 0) }
        .overlay {
            if let section = group.section {
                SessionTabDragHandle(id: section.id, title: section.name,
                                     payloadPrefix: Self.sectionDragPrefix) { toggleSection(group) }
            } else {
                Color.clear.contentShape(Capsule()).onTapGesture { toggleSection(group) }
            }
        }
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(group.name) section, \(count == 1 ? "1 tab" : "\(count) tabs")")
        .accessibilityValue(collapsed ? "Collapsed" : "Expanded")
        .accessibilityAddTraits([.isButton, .isHeader])
        .accessibilityAction { toggleSection(group) }
        .accessibilityAction(named: "New Section") { promptNewSection() }
        .accessibilityActions {
            if let section = group.section {
                Button("Rename Section") { promptRename(section) }
                Button("Delete Section") { requestDelete(section) }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            drop(items, on: group)
        } isTargeted: { isTargeted in
            if isTargeted { sectionDropTarget = group.id } else if sectionDropTarget == group.id { sectionDropTarget = nil }
        }
        .help(group.section == nil
              ? "Click to collapse. Right-click for New Section."
              : "Click to collapse. Drag onto another section to reorder. Drop a tab here to file it. Right-click for section actions.")
        .contextMenu { sectionMenu(group) }
    }

    @ViewBuilder func sectionMenu(_ group: TabSectionGroup) -> some View {
        if let section = group.section {
            let index = manager.tabSections.firstIndex { $0.id == section.id } ?? 0
            Button("Rename Section...") { promptRename(section) }
            Button("New Tab Here") { newTab(in: section) }
            Divider()
            Button("Move Section Left") { moveSection(section.id, to: index - 1) }
                .disabled(index == 0)
            Button("Move Section Right") { moveSection(section.id, to: index + 1) }
                .disabled(index == manager.tabSections.count - 1)
            Divider()
            Button(tabCount(section) == 0 ? "Delete Section" : "Delete Section...", role: .destructive) {
                requestDelete(section)
            }
            Divider()
        }
        Button("New Section...") { promptNewSection() }
        Button("Edit Sections...") { editingSections = true }
    }

    func toggleSection(_ group: TabSectionGroup) {
        withAnimation(.snappy(duration: 0.2)) { sectionCollapse.toggle(group.id) }
    }

    func promptNewSection() {
        sectionName = ""
        creatingSection = true
    }

    func promptRename(_ section: TabSection) {
        sectionName = section.name
        renamingSection = section
    }

    /// Empty sections go at once; a section with tabs asks first (its tabs move back to Tabs).
    func requestDelete(_ section: TabSection) {
        if tabCount(section) == 0 { deleteSection(section) } else { deletingSection = section }
    }

    func deleteSection(_ section: TabSection) {
        do { try manager.deleteSection(section.id) }
        catch { manager.tabActionError = error.localizedDescription }
    }

    func moveSection(_ id: UUID, to position: Int) {
        guard manager.tabSections.indices.contains(position) else { return }
        do { try manager.moveSection(id, to: position) }
        catch { manager.tabActionError = error.localizedDescription }
    }

    func newTab(in section: TabSection) {
        do { manager.select(try manager.newSession(inSection: section.id).id) }
        catch { manager.tabActionError = error.localizedDescription }
    }

    /// A tab dropped on a header is filed there; a section's header takes the target's place
    /// (on Tabs: first).
    func drop(_ items: [String], on group: TabSectionGroup) -> Bool {
        guard items.count == 1, let value = items.first else { return false }
        if value.hasPrefix("cantrip-tab:"),
           let id = UUID(uuidString: String(value.dropFirst("cantrip-tab:".count))),
           let chat = manager.sessions.first(where: { $0.id == id }) {
            guard manager.sectionID(of: chat) != group.section?.id else { return false }
            fileTab(chat, in: group.section?.id)
            return true
        }
        if value.hasPrefix(Self.sectionDragPrefix),
           let id = UUID(uuidString: String(value.dropFirst(Self.sectionDragPrefix.count))),
           id != group.section?.id {
            // Onto Tabs (always last): the last section.
            moveSection(id, to: group.section.flatMap { target in manager.tabSections.firstIndex { $0.id == target.id } }
                        ?? manager.tabSections.count - 1)
            return true
        }
        return false
    }

    func fileTab(_ chat: ChatSession, in sectionID: UUID?) {
        do { try manager.setSection(sectionID, for: chat.id) }
        catch { manager.tabActionError = error.localizedDescription }
    }

    /// Moves a tab past its neighbor in the strip's display order (into that tab's section).
    func moveTab(_ id: UUID, offset: Int) {
        let order = panelTabs
        guard let index = order.firstIndex(where: { $0.id == id }),
              order.indices.contains(index + offset) else {
            manager.tabActionError = SessionTabError.unavailable.localizedDescription
            return
        }
        moveTab(id, relativeTo: order[index + offset].id, after: offset > 0)
    }

    @discardableResult
    func moveTab(_ id: UUID, relativeTo targetID: UUID, after: Bool) -> Bool {
        do {
            try manager.moveSession(id, relativeTo: targetID, after: after)
            return true
        } catch {
            manager.tabActionError = error.localizedDescription
            return false
        }
    }

    func shortcutBadge(_ number: Int) -> some View {
        Text("⌘\(number)")
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 3)
            .padding(.vertical, 1)
            .background(.quaternary.opacity(0.6),
                        in: RoundedRectangle(cornerRadius: 3))
    }

    /// Settings open in their own window; the column is only for Macs without one.
    func toggleSettings() {
        if !showSettings, onOpenSettings() { return }
        withAnimation(.easeOut(duration: 0.15)) { showSettings.toggle() }
    }

    func selectRemote() {
        manager.selectRemote()
        showSettings = false
        showSteps = false
        showTerminal = false
        showUsage = false
        showHistory = false
        showArtifacts = false
        activePluginPanelID = ""
    }

    // MARK: - Settings sidebar

    var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Settings")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: { withAnimation(.easeOut(duration: 0.15)) { showSettings = false } }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            SettingsView(
                busySessions: busySessionCount,
                onUpdate: { UpdateChecker.shared.update(submit: { session.submit($0) }, idle: { busySessionCount == 0 }) })
            Spacer(minLength: 0)
        }
        .frame(width: CGFloat(settingsPaneUserWidth), alignment: .topLeading)
    }

    // MARK: - Progress sidebar

    var allActivities: [ToolActivity] {
        session.messages.flatMap(\.activities)
    }

    var sessionSubagents: [ToolActivity] {
        allActivities.flatMap(\.subagentActivities)
    }

    var backgroundTasks: [ToolActivity] {
        sessionSubagents.filter { $0.subagent?.background == true }
    }

    var foregroundSubagents: [ToolActivity] {
        sessionSubagents.filter { $0.subagent?.background != true }
    }

    var activeBackgroundTasks: Int {
        backgroundTasks.filter { $0.subagent?.isActive == true }.count
    }

    /// Running subagents, pinned below the transcript until each one finishes.
    var pinnedSubagents: [ToolActivity] {
        sessionSubagents.filter { $0.subagent?.isActive == true }
    }

    var stopSubagent: (SubagentInfo, @escaping (String?) -> Void) -> Void {
        let session = session
        return { info, done in
            session.cancelSubagent(agentID: info.agentID) { result in
                switch result {
                case .success(true): done(nil)
                case .success(false): done("It had already finished.")
                case .failure(let error): done(error.localizedDescription)
                }
            }
        }
    }

    func progressSectionTitle(_ title: String, detail: String? = nil) -> some View {
        HStack(spacing: 4) {
            Text(title)
            if let detail { Text("· \(detail)").foregroundStyle(.tertiary) }
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.secondary)
        .textCase(.uppercase)
    }

    var stepsSidebar: some View {
        let folded = LauncherTurnActivityModel.foldConsultations(in: session.messages)
        let liveReplyID = session.isStreaming ? session.messages.last(where: { $0.role == .assistant })?.id : nil
        let activityTurns: [LauncherTurnActivityModel] = session.messages.compactMap { msg in
            guard msg.role == .assistant else { return nil }
            let model = LauncherTurnActivityModel.make(
                message: msg,
                foldedConsultations: folded.byOwner[msg.id] ?? [],
                streaming: msg.id == liveReplyID,
                localOnly: session.isLocalPrivate
            )
            return model.hasActivity ? model : nil
        }
        let selectedModel = inspectedActivityMessageID.flatMap { target in
            activityTurns.first(where: { $0.messageID == target })
        } ?? activityTurns.last
        let hasLater = selectedModel != nil && activityTurns.last?.messageID != selectedModel?.messageID
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Inspector")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if session.isStreaming {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
                Button(action: { withAnimation(.easeOut(duration: 0.15)) { showSteps = false } }) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
            ProgressPaneTabs(
                selection: $progressPaneSection,
                steps: selectedModel?.totalItemCount ?? 0,
                backgroundTasks: backgroundTasks.count
            )
            if progressPaneSection == .background {
                if backgroundTasks.isEmpty {
                    Text("No background tasks yet. Watchers for builds, uploads, and downloads appear here.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        SubagentMonitorView(activities: backgroundTasks, stop: stopSubagent)
                    }
                    .frame(maxHeight: 620)
                }
            } else {
                LauncherActivityInspectorView(
                    model: selectedModel,
                    hasLaterTurns: hasLater,
                    onSelectLatest: { inspectedActivityMessageID = activityTurns.last?.messageID }
                )
                .frame(maxHeight: 620)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: CGFloat(stepsPaneUserWidth), alignment: .topLeading)
    }

}
