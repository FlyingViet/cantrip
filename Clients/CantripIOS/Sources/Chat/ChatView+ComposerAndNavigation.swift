import SwiftUI
import MarkdownUI

/// Reads `cantripDuoBottomSafeInset` inside `DuoShellColumns` (not on `ChatView`, which sits
/// above `ChatNavigationView`) so the composer stays tightly aligned near the bottom edge when
/// the keyboard is hidden and hugs the top of the keyboard when raised.
private struct CantripComposerBottomPadding: ViewModifier {
    @Environment(\.cantripDuoBottomSafeInset) private var duoBottomSafeInset
    let defaultPadding: CGFloat

    func body(content: Content) -> some View {
        content.padding(.bottom, max(defaultPadding, duoBottomSafeInset))
    }
}

extension ChatView {
    var inputBar: some View {
        VStack(spacing: 8) {
            // Home keeps background work behind its top-left Background button.
            if vm.activeLane == .cantrip, !activeBackgroundTasks.isEmpty {
                CantripBackgroundTaskButton(subagents: activeBackgroundTasks) {
                    composerFocused = false
                    showBackgroundTasks = true
                }
            }
            if vm.activeLane.usesCantripRemote,
               let session = remote.selectedSession,
               session.id == remote.selectedSessionID,
               session.queuedCount > 0 {
                queueButton(session)
            }
            if paused {
                pausedBar
            } else {
                if !suggestions.isEmpty { suggestionList }
                voiceStatus
                if vm.activeLane.usesCantripRemote, let sessionID = remote.selectedSessionID {
                    ImageAttachmentPreviews(
                        attachments: imageDraft(for: sessionID),
                        remote: remote,
                        disabled: imagePickerDisabled,
                        isImporting: importingImages
                    )
                    if let video = videoDraft(for: sessionID).wrappedValue {
                        VideoAttachmentPreview(video: video, disabled: imagePickerDisabled || importingImages) {
                            videoDraft(for: sessionID).wrappedValue = nil
                        }
                    }
                    FileAttachmentPreviews(files: fileDraft(for: sessionID),
                                           disabled: imagePickerDisabled || importingImages)
                    CantripMentionChips(mentions: mentionDrafts[remoteDraftKey(sessionID)] ?? [],
                                        disabled: vm.sending || submittingRemote, onRemove: removeMention)
                    if let replyDraft = replyDrafts[remoteDraftKey(sessionID)] {
                        CantripComposerReplyBanner(
                            draft: replyDraft,
                            disabled: vm.sending || submittingRemote
                        ) {
                            replyDrafts.removeValue(forKey: remoteDraftKey(sessionID))
                        }
                    }
                    if let browserContext = remote.browserContextDraft(for: sessionID) {
                        let imagesFull = browserContext.cropImage != nil
                            && (imageDrafts[remoteDraftKey(sessionID)] ?? []).count >= ImageAttachmentProcessor.maximumCount
                        CantripBrowserContextChip(
                            attachment: browserContext,
                            disabled: vm.sending || submittingRemote,
                            cropDroppedForImageLimit: imagesFull
                        ) {
                            remote.setBrowserContextDraft(nil, for: sessionID)
                        }
                    }
                    if importingImages {
                        Button("Cancel attachment preparation") { imageImportID = nil }
                            .frame(minHeight: 44)
                    }
                    if let progress = remote.videoUploadProgress {
                        VStack(alignment: .leading) {
                            ProgressView(value: progress.fraction)
                            Text(progress.label).font(.caption).foregroundStyle(.secondary)
                            Button("Cancel upload") { remote.cancelVideoUpload() }
                                .frame(minHeight: 44)
                        }
                        .accessibilityElement(children: .contain)
                    }
                }
                // Composer "/" slash-command autocomplete shows consistently in every layout (including unfolded Duo).
                if let presentation = backendSlashPresentation {
                    BackendSlashSuggestionList(
                        presentation: presentation,
                        highlighted: backendSlashHighlightIndex,
                        maxHeight: max(120, chatAvailableHeight * 0.4),
                        canOpenModelSettings: canOpenModelSettingsFromSlash,
                        maxVisibleRows: 2.5,
                        onChoose: { chooseBackendCommand($0, via: .activate) }
                    )
                }
                // "@" suggestions sit above the composer in every layout, Duo's sidebar one included.
                if let popup = mentionPopup {
                    CantripMentionSuggestionList(
                        popup: popup,
                        sessions: Dictionary(remote.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
                        highlighted: CantripMentionHighlight.index(mentionHighlight, popup: popup),
                        maxHeight: max(120, chatAvailableHeight * 0.4),
                        onPick: pickMention
                    )
                }
                if vm.activeLane.usesCantripRemote {
                    floatingMessageComposer
                } else {
                    messageComposer
                }
            }
        }
        .frame(maxWidth: usesWideReadingColumn ? CantripHomeTheme.composerMaxWidth : .infinity)
        .padding(.horizontal, usesWideReadingColumn ? 20 : 12)
        .padding(.top, vm.activeLane.usesCantripRemote ? 6 : 8)
        .modifier(CantripComposerBottomPadding(defaultPadding: vm.activeLane.usesCantripRemote ? 8 : 8))
        .frame(maxWidth: .infinity)
        .background {
            if vm.activeLane.usesCantripRemote {
                LinearGradient(
                    colors: [CantripHomeTheme.canvasBackground.opacity(0), CantripHomeTheme.canvasBackground],
                    startPoint: .top,
                    endPoint: UnitPoint(x: 0.5, y: 0.3)
                )
            } else {
                Rectangle().fill(.bar)
            }
        }
        .onChange(of: input) { _, text in
            // Text the app put in (a draft, dictation, a command) puts the caret at its end, as
            // without a selection binding; typing keeps the field's own caret.
            if text != fieldText {
                fieldText = text
                composerSelection = TextSelection(insertionPoint: text.endIndex)
            }
            refreshMentions()
        }
        .onChange(of: composerSelection) { _, _ in refreshMentions() }
        .onChange(of: BackendSlashCommands.slashToken(input) != nil) { _, entered in
            if entered { remote.refreshSlashCommandsIfNeeded() }
        }
        .onChange(of: input) { _, text in
            if text != backendSlashDismissedText { backendSlashDismissedText = nil }
        }
        .onChange(of: composerFocused) { _, focused in
            // Prefetch while the keyboard comes up, so "/" usually shows a cached list at once.
            if focused, vm.activeLane.usesCantripRemote { remote.refreshSlashCommandsIfNeeded() }
        }
        .onChange(of: remote.slashCommandContext) { _, _ in
            // Another tab, folder or backend while the list is open.
            if backendSlashToken != nil { remote.refreshSlashCommandsIfNeeded() }
        }
        #if DEBUG
        .task {
            let openInspector = UserDefaults.standard.bool(forKey: "CantripUITestInspector")
            let openDrawer = UserDefaults.standard.bool(forKey: "CantripUITestOpenDrawer")
            let sectionRaw = UserDefaults.standard.string(forKey: "CantripUITestHomeSection")
            let openSpaceID = UserDefaults.standard.string(forKey: "CantripUITestOpenSpace")
            guard openInspector || openDrawer || sectionRaw != nil || openSpaceID != nil else { return }
            _ = await CantripUITestFixtures.waitUntil { destinationReady && remote.isConnected }
            await CantripUITestFixtures.settle(seconds: 0.8)
            if let sectionRaw, let section = CantripHomeSection(rawValue: sectionRaw) {
                homeSection = section
            }
            if openInspector {
                if let raw = UserDefaults.standard.string(forKey: "CantripUITestInspectorSegment"),
                   let seg = CantripInspectorSegment(rawValue: raw) {
                    inspectorSegment = seg
                }
                showInspector = true
            }
            if openDrawer {
                if effectiveTraits.isUnfoldedDuo {
                    isDuoSidebarOpen = true
                } else {
                    showRemoteTabs = true
                }
            }
            if let openSpaceID, !openSpaceID.isEmpty {
                await CantripUITestFixtures.settle(seconds: 0.6)
                openHomeSpace(openSpaceID)
            }
        }
        .task {
            guard CantripUITestFixtures.settingsTarget != nil || CantripUITestFixtures.opensModelSettings else { return }
            _ = await CantripUITestFixtures.waitUntil { destinationReady && remote.isConnected }
            await CantripUITestFixtures.settle(seconds: 1)
            if CantripUITestFixtures.settingsTarget != nil {
                showSettings = true
            } else if let session = remote.selectedSession {
                remote.modelSettingsSession = session
            }
        }
        .task {
            if CantripUITestFixtures.composerText == nil, let name = CantripUITestFixtures.slashCommandToChoose {
                var picked: BackendCommandMatch?
                _ = await CantripUITestFixtures.waitUntil {
                    guard destinationReady, let context = remote.slashCommandContext,
                          let response = slashCommands.response(for: context.key),
                          let index = response.commands.firstIndex(where: { $0.name == name }) else { return false }
                    picked = BackendCommandMatch(command: response.commands[index], score: 1, index: index)
                    return true
                }
                if let picked {
                    await CantripUITestFixtures.settle(seconds: 2)
                    chooseBackendCommand(picked, via: .activate)
                }
                return
            }
            if let text = await CantripUITestFixtures.composerTextWhenReady({ destinationReady && composerAcceptsText }) {
                input = text
                composerFocused = true
                guard let name = CantripUITestFixtures.slashCommandToChoose else { return }
                var picked: BackendCommandMatch?
                _ = await CantripUITestFixtures.waitUntil(attempts: 150) {
                    guard let match = backendSlashPresentation?.matches.first(where: { $0.command.name == name }) else { return false }
                    picked = match
                    return true
                }
                if let picked {
                    await CantripUITestFixtures.settle(seconds: 1)
                    chooseBackendCommand(picked, via: .activate)
                }
            }
        }
        #endif
    }

    var isPad: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    var effectiveTraits: ChatDisplayTraits {
        CantripDuoLayoutMetrics.effectiveTraits(
            displayTraits: displayTraits,
            hingeStatus: hingeStatus,
            windowSize: containerSize,
            isPad: isPad
        )
    }

    var isDuoDevice: Bool {
        CantripDuoLayoutMetrics.isDuoDevice(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    var usesDuoTopBar: Bool {
        CantripDuoLayoutMetrics.usesTopHorizontalBar(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    var hidesSystemSideColumn: Bool {
        CantripDuoLayoutMetrics.hidesSystemSideColumn(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    /// A tab on the iPhone Duo, folded or not: no way back to Home. The left-edge swipe and the Tabs
    /// button (folded; unfolded, the sidebar toggle) bring out the tab picker, with Home pinned first.
    var usesDuoTabPicker: Bool {
        vm.activeLane == .cantrip && isDuoDevice
    }

    /// True while an interactive Space is open full width on iPhone, iPad, or iPhone Duo.
    var isSpaceFullWidth: Bool {
        openDuoSpaceID != nil || (vm.activeLane == .home && homeSection == .spaces && isHomeSpaceOpen)
    }

    /// iPhone Duo unfolded, in Cantrip, with its sidebar open: Gateway Mac's sidebar beside the chat.
    /// Kept stable while a Duo Space overlay covers the shell so opening/closing a Space never resizes
    /// the Spaces grid or triggers a 4-column -> 3-column reflow.
    var showsDuoSidebar: Bool {
        effectiveTraits.isUnfoldedDuo && isDuoSidebarOpen && vm.activeLane.usesCantripRemote
    }

    /// Whichever open state applies: over the chat (narrow) or beside it (saved).
    var isDuoSidebarOpen: Bool {
        get { duoSidebarOverlays ? duoOverlaySidebarOpen : duoSidebarOpen }
        nonmutating set {
            if duoSidebarOverlays { duoOverlaySidebarOpen = newValue } else { duoSidebarOpen = newValue }
        }
    }

    /// Legacy unfolded upright right app rail (superseded on Duo by `usesDuoTopBar`).
    var showsDuoAppRail: Bool {
        !usesDuoTopBar && effectiveTraits.usesAppRail && vm.activeLane.usesCantripRemote
    }

    var duoTopBarStatusColor: Color {
        if remote.selectedSession?.isStreaming == true {
            return Color(red: 0.96, green: 0.76, blue: 0.42)
        }
        if remote.selectedSession?.isWaitingOnWait == true {
            return CantripHomeTheme.waitingIndigo
        }
        switch remote.connectionState {
        case .connected: return .green
        case .reconnecting: return .orange
        case .disconnected: return .gray
        }
    }

    var buildsPageURL: URL? {
        remote.homeBuilds?.pageURL.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    func toggleDuoNavigation() {
        composerFocused = false
        if effectiveTraits.isUnfoldedDuo {
            if usesDuoTopBar {
                isDuoSidebarOpen.toggle()
            } else {
                withAnimation(.snappy) { isDuoSidebarOpen.toggle() }
            }
        } else {
            showRemoteTabs.toggle()
        }
    }

    /// Single-row inline Duo top bar (matching desktop & Familiar): menu/sidebar button + status dot +
    /// left-aligned time & battery + compact context title + right action capsule clear of corners & cameras.
    func duoInlineTopBar(layout: CantripDuoTopBarLayout) -> some View {
        let barWidth = layout.barRect.width
        let isCompactWidth = barWidth > 0 && barWidth < 430
        let buttonSize: CGFloat = isCompactWidth ? 28 : 32
        let iconSize: CGFloat = isCompactWidth ? 13 : 14
        let busy = vm.sending || importingImages || submittingRemote
        let working = CantripHomeTabCounts.working(in: remote.sessions)
        let needingInput = CantripHomeTabCounts.needingInput(in: remote.sessions) + homeBackgroundInputCount
        let waiting = CantripHomeTabCounts.waiting(in: remote.sessions)
        let navOpen = effectiveTraits.isUnfoldedDuo ? isDuoSidebarOpen : showRemoteTabs
        let showsWideAux = barWidth >= 560
        let showsDesktopBackgroundPill = barWidth >= 680 && vm.activeLane.usesCantripRemote

        return CantripDuoTopBar(
            isUnfolded: effectiveTraits.isUnfoldedDuo,
            isSidebarOpen: navOpen,
            workingCount: working,
            inputCount: needingInput,
            waitingCount: waiting,
            statusColor: duoTopBarStatusColor,
            showsInlineClockAndBattery: hidesSystemSideColumn,
            isNavigationEnabled: effectiveTraits.isUnfoldedDuo ? vm.activeLane.usesCantripRemote : remoteTabsEnabled,
            barWidth: barWidth,
            hasLeadingCornerInset: layout.barRect.minX > 0,
            onToggleNavigation: toggleDuoNavigation
        ) {
            duoTopBarTitle(barWidth: barWidth)
        } auxiliary: {
            if showsWideAux,
               vm.activeLane.usesCantripRemote,
               vm.activeLane == .cantrip || homeSection == .chat,
               let session = remote.selectedSession,
               session.isStreaming || session.queuedCount > 0 || vm.remoteDeliveryMode != .auto {
                CantripDeliveryPicker(deliveryMode: $vm.remoteDeliveryMode, compact: true)
                    .disabled(remote.isMutating || busy)
            }
            if showsDesktopBackgroundPill {
                duoTopBarBackgroundPill(busy: busy)
            }
        } capsuleActions: {
            duoTopBarSectionAction(busy: busy, buttonSize: buttonSize, iconSize: iconSize)

            if vm.activeLane.usesCantripRemote {
                let attention = CantripInspectorState.attentionCount(
                    sessions: remote.sessions,
                    homeSummary: remote.currentHomeSummary,
                    background: remote.homeBackground
                )
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    composerFocused = false
                    withAnimation(.snappy) { showInspector.toggle() }
                } label: {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(showInspector ? CantripHomeTheme.accentSky : .white)
                        .overlay(alignment: .topTrailing) {
                            if attention > 0, !showInspector {
                                Circle()
                                    .fill(CantripHomeTheme.workingAmber)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 2, y: -2)
                            }
                        }
                        .frame(width: buttonSize, height: buttonSize)
                        .background(
                            showInspector ? CantripHomeTheme.toolbarPillFill(for: .dark, active: true) : Color.clear,
                            in: Circle()
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel(showInspector ? "Hide Inspector" : "Show Inspector")
                .accessibilityIdentifier("home.inspector.toggle")

                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    composerFocused = false
                    #if os(iOS)
                    CantripViewMacPresenter.present(remote: remote)
                    #else
                    remote.showingMacAccess = true
                    #endif
                } label: {
                    Image(systemName: "display")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(remote.isConfigured ? .white : .white.opacity(0.35))
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!remote.isConfigured)
                .accessibilityLabel("View Mac")
                .accessibilityIdentifier("chat.viewMac")
            }

            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                composerFocused = false
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Settings")
            .accessibilityIdentifier("chat.settings")

            chatMenuButton(compactInDuoTopBar: true, buttonSize: buttonSize)
        }
    }

    /// Compact Background runs pill matching the desktop Home window header on wide Duo poses.
    private func duoTopBarBackgroundPill(busy: Bool) -> some View {
        let activeCount = homeBackgroundCount
        let inputCount = homeBackgroundInputCount
        let highlighted = inputCount > 0 || activeCount > 0
        return Button {
            guard CantripSwipeTaps.allowsTap() else { return }
            composerFocused = false
            showHomeBackground = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(highlighted ? CantripHomeTheme.workingAmber : Color.white.opacity(0.80))
                Text("Background")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(highlighted ? Color.white : Color.white.opacity(0.84))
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
            .frame(height: 30)
            .background(CantripHomeTheme.toolbarPillFill(for: .dark), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    highlighted ? CantripHomeTheme.workingAmber.opacity(0.35)
                        : CantripHomeTheme.toolbarPillBorder(for: .dark),
                    lineWidth: 1
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel("Background")
        .accessibilityIdentifier("home.background")
    }

    @ViewBuilder
    func duoTopBarTitle(barWidth: CGFloat) -> some View {
        if vm.activeLane == .home && homeSection == .chat {
            let meta = barWidth >= 560
                ? quietHeaderMetadata(compact: false)
                : (barWidth >= 420 ? quietHeaderMetadata(compact: true) : nil)
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                composerFocused = false
                showMascotCustomization = true
            } label: {
                HStack(spacing: 7) {
                    CantripMascotView(mood: homeMascotMood, outfit: mascotOutfit, size: 26)
                        .clipShape(Circle())
                    if barWidth >= 340 {
                        Text(CantripMascotName.display(mascotName))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    if let meta {
                        Text(meta)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .padding(.leading, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(CantripMascotName.display(mascotName))
            .accessibilityHint("Customizes the mascot")
            .accessibilityIdentifier("chat.header.title")
        } else if vm.activeLane == .cantrip {
            let activeAgent = remote.selectedAgent
            let titleText = activeAgent?.name ?? remote.selectedSession?.title ?? "Tab"
            let state = CantripTabRowText.state(for: remote.selectedSession, connection: remote.connectionState)
            let meta = remote.selectedSession?.compactContextMetadata
            let subtitleText = activeAgent.map {
                (state.isActive || state.isWaiting) ? state.text : "\($0.modelTier.capitalized) · \($0.effectiveActiveRuleCount) rules"
            } ?? ((state.isActive || state.isWaiting) ? state.text : (meta ?? state.text))
            let showsSubtitle = !subtitleText.isEmpty
                && subtitleText.caseInsensitiveCompare(titleText) != .orderedSame
            HStack(spacing: 6) {
                if let activeAgent {
                    CantripAgentBadgeIcon(icon: activeAgent.icon, accentHex: activeAgent.accent, size: 22, cornerRadius: 6)
                } else if remote.selectedSession?.isLocalPrivate == true {
                    Image(systemName: "lock.shield.fill")
                        .font(.caption)
                        .foregroundStyle(CantripHomeTheme.connectedGreen)
                }
                Text(titleText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if barWidth >= 520, showsSubtitle {
                    HStack(spacing: 3) {
                        if state.isWaiting {
                            Image(systemName: "hourglass")
                                .font(.caption2.weight(.semibold))
                        }
                        Text(subtitleText)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .foregroundStyle(
                        state.isActive ? CantripHomeTheme.workingAmber
                            : state.isWaiting ? CantripHomeTheme.waitingIndigo
                            : .secondary
                    )
                } else if remote.selectedSession?.isStreaming == true {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(CantripHomeTheme.workingAmber)
                } else if remote.selectedSession?.isWaitingOnWait == true {
                    Image(systemName: "hourglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.waitingIndigo)
                }
            }
            .padding(.leading, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("chat.header.title")
        } else if vm.activeLane == .home {
            HStack(spacing: 6) {
                Text(homeSection.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if barWidth >= 560, !remote.isConnected {
                    Text(remote.connectionLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 4)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("chat.header.title")
        } else {
            Text(vm.tabTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("chat.header.title")
        }
    }

    @ViewBuilder
    func duoTopBarSectionAction(busy: Bool, buttonSize: CGFloat = 32, iconSize: CGFloat = 14) -> some View {
        if vm.activeLane == .cantrip, let agent = remote.selectedAgent {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                composerFocused = false
                editingAgent = agent
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Edit \(agent.name) Profile")
            .accessibilityIdentifier("toolbar.agent.editProfile")
        } else if vm.activeLane == .home {
            switch homeSection {
            case .chat:
                EmptyView()
            case .tasks:
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    openHomeChat(prefill: "Create a task to ")
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Create task in Chat")
                .accessibilityIdentifier("home.tasks.new")
            case .spaces:
                let canCreate = remote.selectedSession?.isCantripHome == true && remote.homeSpacesSupported
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    composerFocused = false
                    showNewSpaceSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(canCreate ? .white : .white.opacity(0.35))
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(!canCreate || busy)
                .accessibilityLabel("New Space")
                .accessibilityIdentifier("home.spaces.new")
            case .artifacts:
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    openHomeChat(prefill: "Create a ")
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .accessibilityLabel("Create artifact in Chat")
                .accessibilityIdentifier("home.artifacts.new")
            #if os(iOS)
            case .builds:
                if let page = buildsPageURL {
                    Button {
                        guard CantripSwipeTaps.allowsTap() else { return }
                        openURL(page)
                    } label: {
                        Image(systemName: "safari")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: buttonSize, height: buttonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open install page in Safari")
                    .accessibilityIdentifier("home.builds.openPage")
                }
            #endif
            }
        }
    }

    /// The unfolded iPhone Duo's rail when the app draws it: the same items, in the same order, as
    /// the system's vertical bar holds on its side.
    @ViewBuilder var duoAppRail: some View {
        if showsDuoAppRail {
            // Beside a header in the status band the rail's edge starts below it: one bar across the top.
            CantripDuoAppRail(dividerTop: headerInStatusBand ? windowTopInset : 0, items: duoBarItems)
        }
    }

    /// The iPhone Duo's one navigation bar, in the system's vertical bar or the app-drawn rail, always
    /// open with only actions: the sidebar toggle (unfolded) or Tabs (folded), Settings, View Mac and the
    /// menu.
    var duoBarItems: CantripDuoBarItems {
        let busy = vm.sending || importingImages || submittingRemote
        let leading: AnyView? = effectiveTraits.isUnfoldedDuo ? duoSidebarToggle
            : vm.activeLane.usesCantripRemote ? AnyView(remoteTabsButton()) : nil
        return CantripDuoBarItems(
            leading: leading,
            settings: AnyView(ChatSettingsButton { showSettings = true }.disabled(busy)),
            mac: viewMacButton,
            menu: AnyView(chatMenu)
        )
    }

    var duoBarLayout: CantripDuoBarLayout {
        CantripDuoBarLayout(
            toolbar: ChatToolbarLayout(traits: effectiveTraits),
            hasLeading: effectiveTraits.isUnfoldedDuo ? duoSidebarToggle != nil : vm.activeLane.usesCantripRemote,
            hasMac: viewMacButton != nil
        )
    }

    /// Opens the tab drawer, which also holds background jobs (the Pip title is already the lane menu).
    func remoteTabsButton() -> some View {
        CantripHomeTabsButton(
            workingCount: CantripHomeTabCounts.working(in: remote.sessions),
            inputCount: CantripHomeTabCounts.needingInput(in: remote.sessions) + homeBackgroundInputCount,
            waitingCount: CantripHomeTabCounts.waiting(in: remote.sessions),
            isEnabled: remoteTabsEnabled
        ) {
            composerFocused = false
            // A toggle: the system's vertical bar stays above the open drawer.
            showRemoteTabs.toggle()
        }
    }

    /// View Mac in the header (Home and tabs), wherever the header's actions are.
    var viewMacButton: AnyView? {
        guard vm.activeLane.usesCantripRemote else { return nil }
        return AnyView(CantripViewMacButton {
            composerFocused = false
            #if os(iOS)
            CantripViewMacPresenter.present(remote: remote)
            #else
            remote.showingMacAccess = true
            #endif
        }
        .disabled(!remote.isConfigured))
    }

    /// The rail's first item on an unfolded iPhone Duo: opens and closes the sidebar.
    var duoSidebarToggle: AnyView? {
        guard vm.activeLane.usesCantripRemote else { return nil }
        return AnyView(CantripDuoSidebarToggle(
            isOpen: isDuoSidebarOpen,
            workingCount: CantripHomeTabCounts.working(in: remote.sessions),
            inputCount: CantripHomeTabCounts.needingInput(in: remote.sessions) + homeBackgroundInputCount,
            waitingCount: CantripHomeTabCounts.waiting(in: remote.sessions)
        ) {
            // The bar stays open: the sidebar changes this screen, so the toggle is wanted again.
            composerFocused = false
            withAnimation(.snappy) { isDuoSidebarOpen.toggle() }
        })
    }

    var duoSidebar: some View {
        leftMenu(.beside, isModal: duoSidebarOverlays, dismiss: closeOverlaySidebar)
    }

    /// The app's one left menu: beside (or over) the chat on the unfolded iPhone Duo, else the tab
    /// drawer's panel or iPad's sidebar column. Picking a section or tab puts it away when it covers
    /// the chat; the drawer also steps aside for anything else it opens.
    func leftMenu(_ placement: CantripLeftMenuPlacement, isModal: Bool,
                          dismiss: @escaping () -> Void) -> some View {
        let afterPick: () -> Void = placement == .beside || isModal ? dismiss : {}
        let beforeOpening: () -> Void = placement == .drawer && isModal ? dismiss : {}
        return CantripDuoSidebar(
            model: remote,
            slashCommands: slashCommands,
            isHomeShown: vm.activeLane == .home,
            homeSection: homeSection,
            showsSkills: vm.activeLane == .cantrip || homeSection == .chat,
            slashToken: backendSlashToken,
            highlighted: backendSlashHighlightIndex,
            canOpenModelSettings: canOpenModelSettingsFromSlash,
            backgroundStatus: duoSidebarBackground,
            isListening: voice.isListening,
            isSpeaking: voice.isSpeaking,
            onSelectSection: { section in
                afterPick()
                homeSection = section
                if vm.activeLane != .home { returnHome() }
            },
            onSelectTab: { id in
                afterPick()
                // The drawer is still on screen: keep the picture of Home taken as it opened.
                openTab(id, picturesHome: false)
            },
            onSelectAgent: { id in
                afterPick()
                openAgent(id, picturesHome: false)
            },
            onEditAgent: { agent in
                beforeOpening()
                composerFocused = false
                editingAgent = agent
            },
            onOpenRuleLibrary: {
                beforeOpening()
                composerFocused = false
                showingRuleLibrary = true
            },
            onNewAgent: {
                beforeOpening()
                composerFocused = false
                showingAgentCreator = true
            },
            onCreateTab: {
                beforeOpening()
                createRemoteSession()
            },
            onRename: { session in
                beforeOpening()
                renamingRemoteSession = session
            },
            onClose: closeRemoteSession,
            onOpenBackground: {
                beforeOpening()
                composerFocused = false
                showHomeBackground = true
            },
            onCustomizeMascot: {
                beforeOpening()
                composerFocused = false
                showMascotCustomization = true
            },
            onChoose: { match in
                beforeOpening()
                chooseBackendCommand(match, via: .activate)
            },
            placement: placement,
            isModal: isModal,
            // On an iPhone Duo its top bar holds Settings; elsewhere the menu's footer is the way there.
            onOpenSettings: (effectiveTraits.hasDuoBar || usesDuoTopBar) ? nil : {
                beforeOpening()
                composerFocused = false
                settingsInitialPage = nil
                showSettings = true
            },
            onManageHosts: {
                beforeOpening()
                composerFocused = false
                settingsInitialPage = .macs
                showSettings = true
            },
            onSelectLocal: {
                afterPick()
                composerFocused = false
                if let localTab = remote.sessions.first(where: { $0.isLocalPrivate == true }) {
                    openTab(localTab.id, picturesHome: false)
                } else {
                    settingsInitialPage = .models
                    showSettings = true
                }
            },
            isLocalActive: vm.activeLane == .cantrip && remote.selectedSession?.isLocalPrivate == true
        )
        .disabled(vm.sending || importingImages || submittingRemote)
    }

    /// Over the chat, the sidebar steps aside once something is picked, like the tab drawer.
    func closeOverlaySidebar() {
        if duoSidebarOverlays { withAnimation(.snappy) { duoOverlaySidebarOpen = false } }
    }

    /// Home's runs and the Mac's build queue; in a project tab, from Home's listed summary (like the drawer).
    var duoSidebarBackground: CantripDuoSidebarBackground? {
        guard vm.activeLane.usesCantripRemote else { return nil }
        let home = remote.currentHomeSummary
        let onHome = remote.selectedSession?.isCantripHome == true
        let summary = CantripBackgroundJobsSummary(
            runs: onHome ? homeBackgroundCount : home?.backgroundActiveCount ?? 0,
            inputs: onHome ? homeBackgroundInputCount : home?.backgroundInputCount ?? 0,
            home: home,
            tabs: remote.sessions
        )
        guard home?.supportsBackgroundRuns == true || summary.isActive else { return nil }
        return .init(summary)
    }

    /// The typed "/" token while a Cantrip tab's or Home's backend suggestions can show.
    var backendSlashToken: String? {
        guard vm.activeLane.usesCantripRemote, !paused, composerFocused, composerAcceptsText,
              backendSlashDismissedText != input,
              // A reply to the agent's question is never a command.
              !(vm.remoteDeliveryMode == .auto && remote.chatInputRequest != nil),
              remote.slashCommandContext != nil else { return nil }
        return BackendSlashCommands.slashToken(input)
    }

    var backendSlashPresentation: BackendSlashPresentation? {
        guard let context = remote.slashCommandContext else { return nil }
        return BackendSlashCommands.presentation(
            token: backendSlashToken,
            response: slashCommands.response(for: context.key),
            isLoading: slashCommands.isLoading(context.key)
        )
    }

    var canOpenModelSettingsFromSlash: Bool {
        remote.selectedSession?.supportsModelSettings == true
    }

    /// The arrow-key row for this text, else the default: a strong, runnable first match. The list
    /// shows it only with compact rows and a hardware keyboard.
    var backendSlashHighlightIndex: Int? {
        guard let token = backendSlashToken, let presentation = backendSlashPresentation else { return nil }
        if let highlight = backendSlashHighlight, highlight.text == input { return highlight.index }
        return BackendSlashCommands.defaultHighlight(token: token, matches: presentation.matches)
    }

    /// Hardware-keyboard keys while compact rows show (`BackendSlashKeyPresses` checks the style).
    func handleBackendSlashKey(_ key: BackendSlashKey) -> Bool {
        guard let presentation = backendSlashPresentation else { return false }
        switch BackendSlashCommands.handle(key, matches: presentation.matches, highlighted: backendSlashHighlightIndex) {
        case .ignore:
            return false
        case .highlight(let index):
            backendSlashHighlight = (input, index)
        case .choose(let match, let trigger):
            chooseBackendCommand(match, via: trigger)
        case .dismiss:
            backendSlashDismissedText = input
        }
        return true
    }

    /// A chosen suggestion: model settings open, a command without arguments sends now (tap or
    /// Return), and anything else (or Tab) is inserted with the keyboard still up for its argument.
    func chooseBackendCommand(_ match: BackendCommandMatch, via trigger: BackendCommandTrigger) {
        guard let choice = BackendSlashCommands.choose(
            match.command, via: trigger, canOpenModelSettings: canOpenModelSettingsFromSlash
        ) else { return }
        input = choice.text
        backendSlashHighlight = nil
        if choice.opensModelSettings {
            composerFocused = false
            remote.modelSettingsSession = remote.selectedSession
        } else if choice.sendsImmediately {
            sendText()
        } else {
            composerFocused = true
        }
    }

    // MARK: Tab mentions

    /// "@" suggestions for the composer's caret, while the open tab (or Home) takes mentions.
    var mentionPopup: CantripTabMentions.Popup? {
        guard vm.activeLane.usesCantripRemote, !paused, composerFocused, composerAcceptsText,
              backendSlashToken == nil,
              // A reply to the agent's question goes to the question, not to the model.
              !(vm.remoteDeliveryMode == .auto && remote.chatInputRequest != nil),
              let session = remote.selectedSession, session.id == remote.selectedSessionID,
              CantripTabMentions.supportsMentions(session),
              let caret = CantripMentionCaret.position(in: input, selection: composerSelection) else { return nil }
        let candidates = CantripTabMentions.candidates(
            sessions: remote.sessions, sections: remote.tabSections, composingID: session.id
        )
        return CantripTabMentions.popup(text: input, caret: caret, candidates: candidates,
                                        dismissedAt: mentionDismissedAt,
                                        picks: mentionDrafts[remoteDraftKey(session.id)] ?? [])
    }

    func handleMentionKey(_ key: BackendSlashKey) -> Bool {
        guard let popup = mentionPopup else { return false }
        switch CantripTabMentions.handle(key, popup: popup,
                                         highlighted: CantripMentionHighlight.index(mentionHighlight, popup: popup)) {
        case .ignore:
            return false
        case .highlight(let index):
            mentionHighlight = CantripMentionHighlight(at: popup.at, query: popup.query, index: index)
        case .pick(let candidate):
            pickMention(candidate)
        case .dismiss:
            mentionDismissedAt = popup.at
        }
        return true
    }

    /// "@Label " replaces the typed "@query"; the tab is kept with the draft until it's sent.
    func pickMention(_ candidate: CantripTabMentions.Candidate) {
        guard let popup = mentionPopup, let sessionID = remote.selectedSessionID else { return }
        let caret = CantripMentionCaret.position(in: input, selection: composerSelection) ?? input.endIndex
        let key = remoteDraftKey(sessionID)
        let picks = mentionDrafts[key] ?? []
        // A label stands for one tab: a second tab with the same title gets its own label.
        let picked = CantripTabMentions.insert(candidate, at: String.Index(utf16Offset: popup.at, in: input),
                                               caret: caret, in: input,
                                               label: CantripTabMentions.uniqueLabel(for: candidate, among: picks))
        mentionDrafts[key] = CantripTabMentions.adding(CantripTabMention(id: candidate.id, label: picked.label),
                                                       to: picks)
        input = picked.text
        fieldText = picked.text
        composerSelection = TextSelection(insertionPoint: picked.caret)
        mentionHighlight = nil
        composerFocused = true
    }

    /// A chip's remove button: the mention and its "@Label" text go.
    func removeMention(_ mention: CantripTabMention) {
        guard let sessionID = remote.selectedSessionID else { return }
        let key = remoteDraftKey(sessionID)
        let picks = mentionDrafts[key] ?? []
        mentionDrafts[key] = picks.filter { $0 != mention }
        input = CantripTabMentions.removing(mention, from: input, among: picks)
        composerSelection = TextSelection(insertionPoint: input.endIndex)
    }

    /// Deleting a mention's "@Label" text drops its chip; Escape's dismissal lasts while its "@" does.
    func refreshMentions() {
        mentionDismissedAt = CantripTabMentions.keepsDismissal(
            mentionDismissedAt, text: input, caret: CantripMentionCaret.position(in: input, selection: composerSelection)
        )
        guard let sessionID = remote.selectedSessionID else { return }
        let key = remoteDraftKey(sessionID)
        guard let mentions = mentionDrafts[key], !mentions.isEmpty else { return }
        let kept = CantripTabMentions.remaining(mentions, in: input)
        if kept != mentions { mentionDrafts[key] = kept.isEmpty ? nil : kept }
    }

    /// Background-run requests waiting on the user, shown on Home's Background button.
    var homeBackgroundInputCount: Int {
        guard vm.activeLane == .home, remote.selectedSession?.isCantripHome == true else { return 0 }
        return remote.selectedSession?.backgroundInputCount
            ?? (remote.homeBackground?.runs.filter(\.needsInput).count ?? 0)
    }

    var homeBackgroundCount: Int {
        guard vm.activeLane == .home, remote.selectedSession?.isCantripHome == true else { return 0 }
        return CantripHomeBackgroundCount.active(
            transcript: remote.selectedSession?.transcript ?? [],
            session: remote.selectedSession
        )
    }

    var activeBackgroundTasks: [CantripRemoteSubagent] {
        guard vm.activeLane.usesCantripRemote,
              remote.selectedSession?.id == remote.selectedSessionID else { return [] }
        return CantripPinnedSubagents.liveBackground(
            in: remote.selectedSession?.transcript ?? []
        )
    }

    /// Concept 1 floating rounded multi-line composer card used in Cantrip Home and project tabs on iOS/iPad/Duo.
    var floatingMessageComposer: some View {
        let session = remote.selectedSession
        let canSend = !paused && !importingImages && !submittingRemote && !vm.sending
            && destinationReady && composerAcceptsText && !remote.isMutating
            && (!input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasImageDraft)
        let supportsMentions = CantripTabMentions.supportsMentions(session)
        let supportsSlash = remote.slashCommandContext != nil
        let isPrivateLocal = session?.isLocalPrivate == true
        let canOpenModel = session?.supportsModelSettings == true || isPrivateLocal
        let isCompactWidth = conversationLayout.isCompactWidth

        return CantripFloatingComposer(
            showsMentionButton: supportsMentions,
            showsSlashButton: supportsSlash,
            isDisabled: !destinationReady || !composerAcceptsText || vm.sending || submittingRemote,
            onInsertMention: { insertIOSComposerTrigger("@") },
            onInsertSlash: { insertIOSComposerTrigger("/") }
        ) {
            if let sessionID = remote.selectedSessionID {
                ImageAttachmentPicker(
                    attachments: imageDraft(for: sessionID),
                    importID: $imageImportID,
                    imageSupport: session?.id == sessionID ? session?.supportsImageAttachments : nil,
                    disabled: imagePickerDisabled,
                    video: videoDraft(for: sessionID),
                    videoSupport: session?.id == sessionID ? session?.supportsVideoAttachments : nil,
                    files: fileDraft(for: sessionID),
                    fileSupport: session?.id == sessionID ? session?.supportsFileAttachments : nil,
                    mixedSupport: session?.id == sessionID ? session?.supportsMixedAttachments : nil,
                    paste: $composerPaste,
                    compact: true
                )
                .id(sessionID)
            }
        } message: {
            TextField(
                CantripInputComposer.placeholder(
                    for: remote.chatInputRequest, mode: vm.remoteDeliveryMode,
                    recipient: vm.activeLane == .home ? CantripMascotName.display(mascotName)
                        : session?.title ?? "Cantrip"
                ),
                text: Binding(get: { input }, set: { input = $0; fieldText = $0 }),
                selection: $composerSelection,
                axis: .vertical
            )
            .id(composerRevision)
            .focused($composerFocused)
            .textFieldStyle(.plain)
            .lineLimit(1...6)
            .padding(.top, 2)
            .padding(.bottom, 4)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .disabled(!destinationReady || !composerAcceptsText || vm.sending || submittingRemote)
            .onSubmit(sendText)
            .modifier(BackendSlashKeyPresses(isActive: backendSlashPresentation != nil, onKey: handleBackendSlashKey))
            .modifier(CantripMentionKeyPresses(isActive: mentionPopup != nil, onKey: handleMentionKey))
            .composerPaste(isEnabled: !imagePickerDisabled && !importingImages) {
                composerPaste = ComposerPasteRequest(providers: $0)
            }
            .accessibilityIdentifier("chat.message")
        } trailing: {
            if session != nil, !isPrivateLocal {
                CantripComposerDeliveryChip(
                    deliveryMode: $vm.remoteDeliveryMode,
                    isDisabled: remote.isMutating || vm.sending || submittingRemote
                )
            }
            if canOpenModel, let session, !(isCompactWidth && session.isStreaming) {
                let showGate = session.supportsMainTabGate == true && (session.mainTabGate?.shouldShowChip == true) && !isPrivateLocal
                let showSandbox = session.supportsSandbox == true && !isPrivateLocal
                if isCompactWidth, showGate, showSandbox, let gate = session.mainTabGate {
                    CantripComposerSafetyChip(
                        sandboxMode: session.sandboxMode ?? "off",
                        gate: gate,
                        isDisabled: remote.isMutating
                    ) {
                        composerFocused = false
                        remote.modelSettingsSession = session
                    }
                } else {
                    if showGate, let gate = session.mainTabGate {
                        CantripComposerGateChip(
                            gate: gate,
                            isCompact: isCompactWidth,
                            isDisabled: remote.isMutating
                        ) {
                            composerFocused = false
                            remote.modelSettingsSession = session
                        }
                    }
                    if showSandbox {
                        CantripComposerSandboxChip(
                            mode: session.sandboxMode ?? "off",
                            isCompact: isCompactWidth,
                            isDisabled: remote.isMutating
                        ) {
                            composerFocused = false
                            remote.modelSettingsSession = session
                        }
                    }
                }
                CantripComposerModelChip(
                    label: session.effectiveBackendLabel ?? "Model",
                    isPrivateLocal: isPrivateLocal,
                    isDisabled: remote.isMutating
                ) {
                    composerFocused = false
                    remote.modelSettingsSession = session
                }
            }
            CantripStopButton(
                session: session,
                isConnected: remote.isConnected,
                isMutating: remote.isMutating,
                isStopping: remote.stoppingSessionID != nil
                    && remote.stoppingSessionID == remote.selectedSessionID,
                iconOnly: true,
                compact: true,
                onStop: vm.stopRemote
            )
            .disabled(vm.sending || importingImages || submittingRemote)
            ChatMicrophoneButton(
                isListening: voice.isListening && voice.listeningMode == .dictation,
                isEnabled: voice.canAttemptListening && destinationReady && composerAcceptsText && !voice.isFinishing,
                onStart: startDictation,
                onFinish: { voice.stopListening(finalize: true) },
                onContinuousVoice: {
                    voice.stopListening(finalize: false)
                    showVoiceMode = true
                },
                compact: true
            )
            CantripComposerSendButton(
                isBusy: vm.sending || submittingRemote || importingImages,
                canSend: canSend,
                accessibilityLabel: vm.remoteDeliveryMode == .auto && remote.chatInputRequest != nil
                    ? "Send reply" : "Send prompt",
                action: sendText
            )
        } accessory: {
            CantripInputComposer(
                model: remote, deliveryMode: vm.remoteDeliveryMode,
                maxHeight: min(320, max(72, chatAvailableHeight * 0.45)),
                busy: vm.sending || submittingRemote || importingImages
            )
        }
    }

    func insertIOSComposerTrigger(_ trigger: String) {
        if trigger == "/" {
            input = "/"
            fieldText = "/"
            composerSelection = TextSelection(insertionPoint: input.endIndex)
            remote.refreshSlashCommandsIfNeeded()
        } else {
            let needsSpace = !input.isEmpty && !input.hasSuffix(" ") && !input.hasSuffix("\n")
            input += needsSpace ? " @" : "@"
            fieldText = input
            composerSelection = TextSelection(insertionPoint: input.endIndex)
        }
        composerFocused = true
    }

    var messageComposer: some View {
        ChatComposer {
            if vm.activeLane.usesCantripRemote, let sessionID = remote.selectedSessionID {
                ImageAttachmentPicker(
                    attachments: imageDraft(for: sessionID),
                    importID: $imageImportID,
                    imageSupport: remote.selectedSession?.id == sessionID
                        ? remote.selectedSession?.supportsImageAttachments : nil,
                    disabled: imagePickerDisabled,
                    video: videoDraft(for: sessionID),
                    videoSupport: remote.selectedSession?.id == sessionID
                        ? remote.selectedSession?.supportsVideoAttachments : nil,
                    files: fileDraft(for: sessionID),
                    fileSupport: remote.selectedSession?.id == sessionID
                        ? remote.selectedSession?.supportsFileAttachments : nil,
                    mixedSupport: remote.selectedSession?.id == sessionID
                        ? remote.selectedSession?.supportsMixedAttachments : nil,
                    paste: $composerPaste
                )
                .id(sessionID)
            } else if !vm.activeLane.usesCantripRemote {
                Button { showVoiceMode = true } label: {
                    Image(systemName: "infinity").font(.system(size: 20))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(!destinationReady || hasImageDraft || importingImages)
                .accessibilityLabel("Voice mode")
            }
        } message: {
            TextField(
                vm.activeLane.usesCantripRemote
                    ? CantripInputComposer.placeholder(
                        for: remote.chatInputRequest, mode: vm.remoteDeliveryMode,
                        recipient: vm.activeLane == .home ? CantripMascotName.display(mascotName)
                            : remote.selectedSession?.title ?? "Cantrip"
                    )
                    : "Message Hermes…",
                text: Binding(get: { input }, set: { input = $0; fieldText = $0 }),
                selection: $composerSelection,
                axis: .vertical
            )
            .id(composerRevision)
            .focused($composerFocused)
            .textFieldStyle(.plain).lineLimit(1...5)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44)
            .disabled(!destinationReady || !composerAcceptsText || vm.sending || submittingRemote)
            .onSubmit(sendText)
            .modifier(BackendSlashKeyPresses(isActive: backendSlashPresentation != nil, onKey: handleBackendSlashKey))
            .modifier(CantripMentionKeyPresses(isActive: mentionPopup != nil, onKey: handleMentionKey))
            .composerPaste(isEnabled: vm.activeLane.usesCantripRemote && !imagePickerDisabled && !importingImages) {
                composerPaste = ComposerPasteRequest(providers: $0)
            }
            .accessibilityIdentifier("chat.message")
        } trailing: {
            remoteStopButton
            composerAction
        } accessory: {
            if vm.activeLane.usesCantripRemote {
                CantripInputComposer(
                    model: remote, deliveryMode: vm.remoteDeliveryMode,
                    maxHeight: min(320, max(72, chatAvailableHeight * 0.45)),
                    busy: vm.sending || submittingRemote || importingImages
                )
            }
        }
    }

    var composerAcceptsText: Bool {
        !vm.activeLane.usesCantripRemote
            || CantripInputComposer.acceptsText(for: remote.chatInputRequest, mode: vm.remoteDeliveryMode)
    }

    func imageDraft(for sessionID: String) -> Binding<[ChatImageAttachment]> {
        let key = remoteDraftKey(sessionID)
        return Binding(get: { imageDrafts[key] ?? [] }, set: { imageDrafts[key] = $0 })
    }

    func videoDraft(for sessionID: String) -> Binding<ChatVideoAttachment?> {
        let key = remoteDraftKey(sessionID)
        return Binding(get: { videoDrafts[key] }, set: { videoDrafts[key] = $0 })
    }

    func fileDraft(for sessionID: String) -> Binding<[ChatFileAttachment]> {
        let key = remoteDraftKey(sessionID)
        return Binding(get: { fileDrafts[key] ?? [] }, set: { fileDrafts[key] = $0 })
    }

    var imagePickerDisabled: Bool {
        !destinationReady || !composerAcceptsText || vm.sending || submittingRemote || remote.isMutating || voice.isListening
    }

    @ViewBuilder var remoteStopButton: some View {
        if vm.activeLane.usesCantripRemote {
            if let session = remote.selectedSession {
                CantripTabStatePill(session: session)
                CantripTabRunControls(
                    remote: remote,
                    session: session,
                    compact: !effectiveTraits.isUnfoldedDuo
                )
            }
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
    }

    /// The mic stays beside Send once the composer has text, so you can keep dictating.
    var showsMicrophoneBesideSend: Bool {
        !(input.isEmpty && !hasImageDraft) && !vm.sending && !submittingRemote && !importingImages
            && voice.canAttemptListening && !hasImageDraft
    }

    var microphoneButton: some View {
        ChatMicrophoneButton(
            isListening: voice.isListening && voice.listeningMode == .dictation,
            isEnabled: voice.canAttemptListening && destinationReady && composerAcceptsText && !voice.isFinishing,
            onStart: startDictation,
            onFinish: { voice.stopListening(finalize: true) },
            onContinuousVoice: {
                voice.stopListening(finalize: false)
                showVoiceMode = true
            }
        )
    }

    func startDictation() {
        DictationVocabularyStore.shared.refreshIfNeeded(remote: remote)
        voice.startDictation()
    }

    /// Puts a finished dictation in the composer; swaps in the cleanup only if
    /// you have not edited the text since.
    func insertDictation(_ outcome: DictationOutcome?) {
        guard let outcome else { return }
        if handledDictationID != outcome.id {
            handledDictationID = outcome.id
            let separator = input.isEmpty || input.hasSuffix(" ") || input.hasSuffix("\n") ? "" : " "
            let prefix = input + separator
            input = prefix + outcome.text
            dictationInsertion = DictationInsertion(id: outcome.id, prefix: prefix, inserted: outcome.text)
            #if os(iOS)
            DictationVocabularyStore.shared.askForContactsOnce(remote: remote)
            #endif
        } else if let polished = outcome.polished, var insertion = dictationInsertion,
                  insertion.id == outcome.id, insertion.beforeCleanup == nil, !insertion.undone,
                  input == insertion.prefix + insertion.inserted {
            insertion.beforeCleanup = insertion.inserted
            insertion.inserted = polished
            input = insertion.prefix + polished
            dictationInsertion = insertion
        }
    }

    var cleanupUndoAvailable: Bool {
        guard let insertion = dictationInsertion, insertion.beforeCleanup != nil else { return false }
        return input == insertion.prefix + insertion.inserted
    }

    func undoCleanup() {
        guard var insertion = dictationInsertion, let original = insertion.beforeCleanup else { return }
        insertion.inserted = original
        insertion.beforeCleanup = nil
        insertion.undone = true
        input = insertion.prefix + original
        dictationInsertion = insertion
    }

    var composerAction: some View {
        HStack(spacing: 0) {
            if showsMicrophoneBesideSend { microphoneButton }
            composerPrimaryAction
        }
    }

    var composerPrimaryAction: some View {
        Group {
            if vm.sending, !vm.activeLane.usesCantripRemote {
                Button { vm.stop() } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 24))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Stop current prompt")
            } else if vm.sending || submittingRemote || importingImages {
                ProgressView().controlSize(.small)
            } else if input.isEmpty && !hasImageDraft {
                microphoneButton
            } else {
                Button(action: sendText) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 24))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .disabled(!destinationReady || !composerAcceptsText || remote.isMutating)
                .accessibilityLabel(vm.activeLane.usesCantripRemote && vm.remoteDeliveryMode == .auto
                    && remote.chatInputRequest != nil ? "Send reply" : "Send prompt")
            }
        }
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
    }

    /// Shown in place of the composer when paused — a clear "you're sending nothing"
    /// state with a one-tap resume.
    var pausedBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "pause.circle.fill").font(.title2).foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Agent paused").font(.callout.weight(.semibold))
                Text("No requests will be sent.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            remoteStopButton
            Button("Resume") { paused = false }.buttonStyle(.borderedProminent)
        }
        .padding(.vertical, 4)
    }

    /// "/" autocomplete — the command/skill menu, like Telegram/Discord.
    var suggestionList: some View {
        VStack(spacing: 0) {
            ForEach(suggestions) { cmd in
                Button { input = cmd.command + " " } label: {
                    HStack(spacing: 8) {
                        Text(cmd.command).font(.callout.monospaced().weight(.semibold)).foregroundStyle(.tint)
                        Text(cmd.description).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 7).padding(.horizontal, 10)
                }
                .buttonStyle(.plain)
                if cmd.id != suggestions.last?.id { Divider() }
            }
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    /// Animated waveform status — "talking back" while listening, replying, or speaking.
    @ViewBuilder var voiceStatus: some View {
        if voice.isPreparingRecognition {
            HStack(spacing: 10) {
                ProgressView()
                Text(voice.recognitionStatusText ?? "Preparing speech recognition…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        } else if voice.isListening {
            HStack(spacing: 10) {
                WaveformView(active: true, color: .red)
                Text(voice.partial.isEmpty
                     ? (voice.listeningMode == .dictation ? "Dictating… release or tap the mic to finish" : "Listening…")
                     : voice.partial)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            }
        } else if let error = voice.recognitionError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.red)
        } else if cleanupUndoAvailable {
            HStack(spacing: 8) {
                Label("Cleaned up", systemImage: "wand.and.sparkles")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Undo", action: undoCleanup)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .accessibilityLabel("Undo dictation cleanup")
                Spacer(minLength: 0)
            }
        } else if voice.isSpeaking {
            HStack(spacing: 10) {
                WaveformView(active: true, color: .accentColor)
                Text("Hermes is speaking").font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button { voice.stopSpeaking() } label: { Image(systemName: "stop.circle").font(.title3) }
            }
        } else if vm.isWorking && !(vm.activeLane.usesCantripRemote && remote.chatInputRequest != nil) {
            HStack(spacing: 10) {
                ThinkingView(
                    size: compactActivity ? 18 : 22,
                    color: .accentColor,
                    isLocalPrivate: remote.selectedSession?.isLocalPrivate == true
                )
                Text(
                    vm.runStatusText
                        ?? (vm.activeLane.usesCantripRemote
                            ? "Cantrip is working…"
                            : "Hermes is thinking…")
                )
                    .font(compactActivity ? .subheadline : .callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(compactActivity ? 1 : nil)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("cantrip.activityBar.workingRow")
        }
    }

    func sendText() {
        guard connectorPrompt == nil else { return }
        if ConnectorDraft.suggestsLinear(input.trimmingCharacters(in: .whitespacesAndNewlines)),
           let draft = connectorDraft {
            guard !paused, !importingImages, !submittingRemote, !vm.sending,
                  destinationReady, composerAcceptsText, !remote.isMutating else { return }
            composerFocused = false
            connectorPrompt = ConnectorPrompt(draft: draft)
            return
        }
        submitComposer()
    }

    func submitComposer() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !paused, !importingImages, !submittingRemote, !vm.sending,
              destinationReady, composerAcceptsText, !remote.isMutating,
              !text.isEmpty || hasImageDraft else { return }
        composerFocused = false
        if let insertion = dictationInsertion {
            DictationVocabularyStore.shared.learn(dictated: insertion.inserted, sent: text)
            dictationInsertion = nil
        }
        if vm.activeLane.usesCantripRemote, let sessionID = remote.selectedSessionID {
            let draftKey = remoteDraftKey(sessionID)
            let images = imageDrafts[draftKey] ?? []
            let video = videoDrafts[draftKey]
            let files = fileDrafts[draftKey] ?? []
            let replyDraft = replyDrafts[draftKey]
            let browserContext = remote.browserContextDraft(for: sessionID)
            let originalInput = input
            // Picked tabs go out as tokens with their IDs; the draft keeps the plain text.
            let mentions = CantripTabMentions.remaining(mentionDrafts[draftKey] ?? [], in: text)
            let baseWireText = CantripTabMentions.supportsMentions(remote.selectedSession) && !mentions.isEmpty
                ? CantripTabMentions.encode(text, mentions: mentions) : text
            let wireText = browserContext?.formatForPrompt(userText: baseWireText) ?? baseWireText
            var sendImages = images
            if let crop = browserContext?.cropImage,
               remote.selectedSession?.supportsImageAttachments == true,
               sendImages.count < ImageAttachmentProcessor.maximumCount {
                sendImages.append(crop)
            }
            submittingRemote = true
            Task { @MainActor in
                defer { submittingRemote = false }
                let sent = await vm.sendRemote(
                    wireText,
                    images: sendImages,
                    video: video,
                    files: files,
                    sessionID: sessionID,
                    replyTo: replyDraft?.wirePayload,
                    replyPreview: replyDraft?.preview
                )
                if sent {
                    let sentIDs = Set(images.map(\.id))
                    imageDrafts[draftKey]?.removeAll { sentIDs.contains($0.id) }
                    if videoDrafts[draftKey]?.id == video?.id { videoDrafts.removeValue(forKey: draftKey) }
                    let sentFiles = Set(files.map(\.id))
                    fileDrafts[draftKey]?.removeAll { sentFiles.contains($0.id) }
                    if replyDrafts[draftKey] == replyDraft { replyDrafts.removeValue(forKey: draftKey) }
                    if remote.browserContextDraft(for: sessionID)?.id == browserContext?.id {
                        remote.setBrowserContextDraft(nil, for: sessionID)
                    }
                    if remoteDraftKey(remote.selectedSessionID ?? "") == draftKey, input == originalInput {
                        input = ""
                        mentionDrafts.removeValue(forKey: draftKey)
                        composerSelection = nil
                        composerRevision = UUID()
                    }
                } else {
                    imageSendError = (remote.errorMessage ?? "Cantrip did not confirm the message.")
                        + "\n\nYour draft has been kept. If the connection was lost, check the session before sending again to avoid a duplicate."
                }
            }
            return
        }
        input = ""
        composerRevision = UUID()
        vm.send(text)
    }

    var hasImageDraft: Bool {
        guard vm.activeLane.usesCantripRemote, let sessionID = remote.selectedSessionID else { return false }
        let key = remoteDraftKey(sessionID)
        return !(imageDrafts[key] ?? []).isEmpty
            || videoDrafts[key] != nil
            || !(fileDrafts[key] ?? []).isEmpty
            || remote.browserContextDraft(for: sessionID) != nil
    }

    var importingImages: Bool { imageImportID != nil }
}
