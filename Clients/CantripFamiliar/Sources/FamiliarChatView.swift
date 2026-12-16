import SwiftUI

/// Pure presentation rules shared between FamiliarChatView and unit tests.
enum FamiliarChatPresentation {
    /// True only for the newest assistant reply while the session is actively streaming.
    static func isLiveMessage(
        _ message: CantripRemoteMessage,
        in messages: [CantripRemoteMessage],
        isStreaming: Bool
    ) -> Bool {
        guard isStreaming, message.isAssistantReply else { return false }
        return messages.last(where: \.isAssistantReply)?.id == message.id
    }

    /// True when the active streaming reply is using the Mac's agent-only Chrome (`activity.browser`).
    static func showsBrowserPreview(for message: CantripRemoteMessage, isLive: Bool) -> Bool {
        message.role == "assistant" && CantripBrowserPreviewLogic.showsPreview(for: message.activities, live: isLive)
    }

    /// True while a live reply has not yet produced text, reasoning, apps, finished subagents, or a browser preview.
    static func showsThinkingIndicator(for message: CantripRemoteMessage, isLive: Bool) -> Bool {
        guard isLive else { return false }
        let hasText = !message.presentedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasReasoning = !CantripReasoningFormat.steps(for: message, thinking: message.thinking).isEmpty
        let hasApps = !(message.apps ?? []).isEmpty
        let hasFinishedSubagents = (message.subagents ?? []).contains(where: { !$0.status.isLive })
        let hasBrowser = showsBrowserPreview(for: message, isLive: isLive)
        return !hasText && !hasReasoning && !hasApps && !hasFinishedSubagents && !hasBrowser
    }

    /// Sending remains enabled while streaming so follow-up messages queue cleanly on the Mac.
    static func composerCanSend(
        draft: String,
        isSending: Bool,
        isMutating: Bool,
        isConfigured: Bool,
        acceptsText: Bool
    ) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSending && !isMutating && isConfigured && acceptsText
    }

    static func sendButtonAccessibilityLabel(
        isStreaming: Bool,
        deliveryMode: CantripDeliveryMode,
        hasInputRequest: Bool
    ) -> String {
        if deliveryMode == .auto && hasInputRequest { return "Send reply" }
        if isStreaming && (deliveryMode == .auto || deliveryMode == .queue) { return "Queue message" }
        return "Send message"
    }

    /// Shows the delivery override picker while Familiar is working, has queued work, or has a manual override set.
    static func showsDeliveryPicker(
        session: CantripRemoteSession?,
        deliveryMode: CantripDeliveryMode
    ) -> Bool {
        guard let session else { return false }
        return session.isStreaming || session.queuedCount > 0 || deliveryMode != .auto
    }

    static func headerStatusSubtitle(
        session: CantripRemoteSession?,
        isConnected: Bool,
        serverName: String?,
        connectionState: CantripRemoteConnectionState? = nil,
        routeLabel: String? = nil
    ) -> String {
        let queued = session?.queuedCount ?? 0
        if session?.queuePaused == true, queued > 0 {
            return "Queue paused · \(queued) waiting"
        }
        if session?.isStreaming == true {
            return queued > 0 ? "Working · \(queued) queued" : "Thinking…"
        }
        if queued > 0 {
            return "\(queued) queued"
        }
        if isConnected {
            if let routeLabel, !routeLabel.isEmpty {
                return "Connected · \(routeLabel)"
            }
            return "Connected to \(serverName ?? "Mac")"
        }
        if connectionState == .reconnecting {
            return "Reconnecting…"
        }
        return "Offline"
    }
}

/// Calm 1:1 personal agent conversation connected to Familiar on your Mac—free of dev tabs,
/// terminals, or worktrees—with live browser/reasoning/work/image previews, queued messages,
/// rich cards, and one-tap Space launch cards.
struct FamiliarChatView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    var canPinToDuoPane: Bool = false
    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.familiarUsesTopBar) private var usesTopBar
    @Environment(\.colorScheme) private var colorScheme

    @State private var draft = ""
    @State private var replyDraft: CantripMessageReplyDraft? = nil
    @State private var jumpToMessageID: String? = nil
    @State private var jumpToMessageNonce = 0
    @State private var isSending = false
    @State private var deliveryMode: CantripDeliveryMode = .auto
    @State private var showQueue = false
    @State private var chatAvailableHeight: CGFloat = 600
    @State private var scrollToLatestRequest = 0
    @State private var sendPromptScrollNonce = 0
    @State private var sendPromptAnchorID: AnyHashable? = nil
    @State private var sendPromptWasEmpty = false
    @State private var settleIfFollowingRequest = 0
    @FocusState private var composerFocused: Bool

    private var messages: [CantripRemoteMessage] {
        remote.selectedSession?.transcript ?? []
    }

    private var isStreaming: Bool {
        remote.selectedSession?.isStreaming == true
    }

    private var isChatVisible: Bool {
        store.selectedTab == .home && store.activeSpaceID == nil
    }

    private var transcriptIdentity: String {
        "\(remote.servers.selected?.id.uuidString ?? "none"):\(remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID)"
    }

    private var hasInlineInputRequests: Bool {
        remote.pendingInputRequests.contains { $0.kind != "question" }
    }

    private var composerAcceptsText: Bool {
        CantripInputComposer.acceptsText(for: remote.chatInputRequest, mode: deliveryMode)
    }

    private var canSend: Bool {
        FamiliarChatPresentation.composerCanSend(
            draft: draft,
            isSending: isSending,
            isMutating: remote.isMutating,
            isConfigured: remote.isConfigured,
            acceptsText: composerAcceptsText
        )
    }

    private var combinedSpaces: [CantripSpaceSummary] {
        var seen = Set(store.spaces.map(\.id))
        var result = store.spaces
        for space in remote.homeSpaces where seen.insert(space.id).inserted {
            result.append(space)
        }
        return result
    }

    private var idleStatusText: String? {
        guard let session = remote.selectedSession, !session.isStreaming,
              let status = session.status, !status.isEmpty else { return nil }
        return status
    }

    private var hasNoticeBanner: Bool {
        remote.showsSavedCopy
            || !(remote.detailError ?? remote.errorMessage ?? "").isEmpty
            || !(remote.selectedSession?.deliveryStatus ?? "").isEmpty
            || idleStatusText != nil
    }

    private var activeAgent: CantripSpecialistAgent? {
        guard let id = store.activeAgentID else { return nil }
        return remote.agents.first { $0.id == id }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !usesTopBar {
                headerBar
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
            }
            if !store.suggestions.isEmpty {
                livePulseStrip
            }
            if let activeAgent {
                CantripAgentScopeBanner(agent: activeAgent) {
                    store.editingAgent = activeAgent
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
            }
            if hasNoticeBanner {
                noticeBanner
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
            }
            transcript
            if let codingHub = remote.familiarConnect?.codingHub, codingHub.status == "running" {
                FamiliarCodingHubCard(status: codingHub) {
                    store.selectedTab = .connect
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }
            CantripPinnedSubagents(
                remote: remote,
                sessionID: remote.selectedSessionID,
                subagents: CantripPinnedSubagents.liveForeground(in: messages),
                maxHeight: max(120, chatAvailableHeight * 0.35),
                compact: displayTraits.isFolded
            )
            Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
            inputArea
        }
        .background(Color.clear)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatAvailableHeight = $0 }
        .sheet(isPresented: $showQueue) {
            if let sessionID = remote.selectedSessionID {
                CantripQueueView(remote: remote, sessionID: sessionID)
                    .preferredColorScheme(.dark)
            }
        }
        .sheet(item: $remote.inputRequestsSession) { session in
            CantripInputRequestsView(model: remote, session: session)
                .preferredColorScheme(.dark)
        }
        .modifier(CantripThreadPresenter(remote: remote))
        .onAppear {
            consumePendingPrompt()
            if isChatVisible {
                settleIfFollowingRequest += 1
            }
            Task {
                if remote.isConfigured && store.activeAgentID == nil && !remote.isFamiliarSelected {
                    await remote.selectFamiliar()
                }
            }
        }
        .onChange(of: store.pendingChatPrompt) { _, _ in
            consumePendingPrompt()
        }
        .onChange(of: store.chatScrollToLatestRequest) { _, _ in
            scrollToLatestRequest += 1
        }
        .onChange(of: isChatVisible) { _, visible in
            if visible {
                settleIfFollowingRequest += 1
            }
        }
        .onChange(of: remote.selectedSessionID) { _, _ in
            deliveryMode = .auto
            showQueue = false
            replyDraft = nil
        }
        .onChange(of: messages.count) { _, _ in
            Task { await store.refreshAll(silent: true) }
        }
    }

    private var timeGreeting: String {
        let hour = Calendar.current.component(.hour, from: Date())
        if hour < 12 { return "Good morning" }
        if hour < 17 { return "Good afternoon" }
        return "Good evening"
    }

    private var headerBar: some View {
        let toolCount = remote.familiarConnect?.servers.filter(\.enabled).count ?? 0
        return HStack(spacing: 10) {
            FamiliarMascotAvatar(
                mascotID: activeAgent?.mascotID ?? (activeAgent.map { FamiliarMascotSpec.resolve(mascotID: nil, agentName: $0.name).id } ?? "fox"),
                accentHex: activeAgent?.accent ?? "#F59E6C",
                size: 38,
                presence: isStreaming ? .speaking : .neutral
            )

            VStack(alignment: .leading, spacing: 1.5) {
                Text(activeAgent?.name ?? timeGreeting)
                    .font(.system(size: 17.5, weight: .bold, design: .rounded))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .lineLimit(1)
                Text(activeAgent.map { $0.subtitle.isEmpty ? "Specialist Companion" : $0.subtitle }
                     ?? (toolCount > 0 ? "Familiar · Ready across \(toolCount) tools" : FamiliarChatPresentation.headerStatusSubtitle(
                        session: remote.selectedSession,
                        isConnected: remote.isConnected,
                        serverName: remote.servers.selected?.name,
                        connectionState: remote.connectionState,
                        routeLabel: remote.isUsingFallbackRemote ? remote.routeLabel : nil
                     )))
                .font(.caption)
                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            if FamiliarChatPresentation.showsDeliveryPicker(
                session: remote.selectedSession,
                deliveryMode: deliveryMode
            ) {
                CantripDeliveryPicker(deliveryMode: $deliveryMode, compact: true)
                    .disabled(isSending || remote.isMutating)
            }

            Button {
                store.showingVoiceMode = true
            } label: {
                Image(systemName: "waveform")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(remote.isConfigured ? FamiliarAtmosphereTheme.primaryText(colorScheme) : FamiliarAtmosphereTheme.mutedText(colorScheme))
                    .frame(width: 36, height: 36)
                    .familiarGlassCard(cornerRadius: 18, elevated: true)
            }
            .disabled(!remote.isConfigured)
            .accessibilityLabel("Start live voice mode")
            .accessibilityIdentifier("familiar.chat.voice")

            Button {
                store.showingSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .frame(width: 36, height: 36)
                    .familiarGlassCard(cornerRadius: 18, elevated: true)
            }
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, displayTraits.isFolded && displayTraits.isLandscape ? 6 : 10)
    }

    /// Compact "For You · Live Pulse" card strip shown right above Home chat when real proactive suggestions exist.
    private var livePulseStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("FOR YOU · LIVE PULSE")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                Spacer()
                Button("All (\(store.suggestions.count))") {
                    store.showingPulseSheet = true
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(store.suggestions.prefix(4)) { suggestion in
                        Button {
                            Task { await store.acceptSuggestion(suggestion) }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(suggestion.title)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                    .lineLimit(1)
                                Text(suggestion.summary)
                                    .font(.caption2)
                                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                    .lineLimit(2)
                            }
                            .padding(11)
                            .frame(width: 196, alignment: .leading)
                            .familiarGlassCard(cornerRadius: 15, elevated: false)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .padding(.vertical, 6)
    }

    private var noticeBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            CantripSavedCopyNotice(model: remote, scope: .chat, inBand: true)
            if let status = idleStatusText {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let deliveryStatus = remote.selectedSession?.deliveryStatus, !deliveryStatus.isEmpty {
                Text(deliveryStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("familiar.chat.deliveryStatus")
            }
            if let err = remote.detailError ?? remote.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Retry") {
                        Task {
                            await remote.selectFamiliar()
                            await store.refreshAll(silent: true)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            (remote.detailError ?? remote.errorMessage)?.isEmpty == false
                ? Color.orange.opacity(0.14)
                : Color.white.opacity(0.04)
        )
    }

    private var transcript: some View {
        CantripTranscriptCollectionView(
            rows: buildFamiliarTranscriptRows(),
            scrollRequest: scrollToLatestRequest,
            sendPromptNonce: sendPromptScrollNonce,
            sendPromptAnchorID: sendPromptAnchorID,
            sendPromptWasEmpty: sendPromptWasEmpty,
            settleIfFollowingRequest: settleIfFollowingRequest,
            scrollToTargetID: jumpToMessageID.map { AnyHashable($0) },
            scrollToTargetNonce: jumpToMessageNonce,
            prependRevision: remote.historyPrependRevision,
            prependAnchorID: remote.historyPrependAnchor.map { AnyHashable($0) },
            maxContentWidth: nil,
            verticalPadding: 12,
            latestButtonStyle: .familiar,
            dismissKeyboard: { composerFocused = false },
            loadOlder: { remote.requestOlderMessages() }
        )
        .id(transcriptIdentity)
        .environment(\.cantripStepDetails, remote.stepDetailsLoader)
    }

    private func buildFamiliarTranscriptRows() -> [CantripTranscriptRow] {
        var rows: [CantripTranscriptRow] = []
        let activeSessionID = remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
        let outboxItems = remote.outboxItems(forSession: activeSessionID)

        if remote.selectedSession?.supportsPagedHistory == true {
            var rev = Hasher()
            rev.combine(remote.selectedSession?.hasOlderMessages == true)
            rev.combine(remote.isLoadingHistory)
            rev.combine(remote.olderHistoryError)
            rev.combine(remote.isMutating)
            rows.append(CantripTranscriptRow(
                id: AnyHashable("chrome.history"),
                revision: rev.finalize(),
                estimatedHeight: remote.olderHistoryError != nil ? 52 : 28,
                isChrome: true
            ) {
                CantripHistoryControls(model: remote)
            })
        } else if remote.selectedSession?.hasOlderMessages == true {
            rows.append(CantripTranscriptRow(
                id: AnyHashable("chrome.olderButton"),
                revision: remote.isLoadingHistory ? 1 : 0,
                estimatedHeight: 36,
                isChrome: true
            ) {
                olderMessagesRow
            })
        }

        if messages.isEmpty && outboxItems.isEmpty {
            rows.append(CantripTranscriptRow(
                id: AnyHashable("chrome.empty"),
                revision: colorScheme == .dark ? 1 : 0,
                estimatedHeight: 240,
                isChrome: true
            ) {
                chatEmptyState
            })
        } else {
            let canReply = remote.selectedSession?.supportsMessageReplies == true
            let reportedHandoffs = CantripHandoffCards.reportedIDs(in: messages)
            let threadLines = CantripThreadLine.lines(in: messages)
            let currentSpaces = combinedSpaces
            rows.reserveCapacity(rows.count + messages.count + outboxItems.count + 2)
            for message in messages {
                let visibleMsg = CantripHandoffCards.visible(message, reported: reportedHandoffs)
                let isLive = FamiliarChatPresentation.isLiveMessage(
                    message, in: messages, isStreaming: isStreaming
                )
                let line = threadLines[message.id]
                let rev = CantripTranscriptRow.revision(
                    forFamiliarMessage: visibleMsg,
                    isLive: isLive,
                    threadLine: line,
                    canReply: canReply,
                    canPinToDuoPane: canPinToDuoPane,
                    spacesCount: currentSpaces.count
                )
                let renderKey = CantripTranscriptRenderKey(CantripFamiliarRowRenderKey(
                    message: visibleMsg,
                    isLive: isLive,
                    threadLine: line,
                    canReply: canReply,
                    canPinToDuoPane: canPinToDuoPane,
                    spaces: currentSpaces
                ))
                let est = CantripTranscriptRow.estimateHeight(forMessage: visibleMsg)
                rows.append(CantripTranscriptRow(
                    id: AnyHashable(message.id),
                    revision: rev,
                    renderKey: renderKey,
                    estimatedHeight: est
                ) {
                    FamiliarMessageRow(
                        message: visibleMsg,
                        sessionID: remote.selectedSessionID,
                        isLive: isLive,
                        spaces: currentSpaces,
                        remote: remote,
                        canPinToDuoPane: canPinToDuoPane,
                        onOpenSpace: { id in
                            if canPinToDuoPane {
                                store.openSpaceBesideChat(id: id)
                            } else {
                                store.openSpace(id: id)
                            }
                        },
                        onPinCanvas: { canvas in store.pinCanvasToDuoPane(canvas) },
                        onSaveCanvasAsSpace: { canvas in await store.saveCanvasAsSpace(canvas) },
                        onSelectAgent: { id in
                            if !id.isEmpty { store.selectAgent(id) }
                        },
                        onReply: canReply ? { draft in
                            replyDraft = draft
                            composerFocused = true
                        } : nil,
                        onJumpToMessage: { messageID in
                            jumpToMessageID = messageID
                            jumpToMessageNonce += 1
                        },
                        threadLine: line
                    )
                })
            }
        }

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
                CantripOutboxItemView(model: remote, item: item, style: .familiar)
            })
        }

        if hasInlineInputRequests {
            let pendingInputs = remote.pendingInputRequests.filter { $0.kind != "question" }
            var iRev = Hasher()
            iRev.combine(remote.isMutating)
            for req in pendingInputs {
                iRev.combine(req.id)
                iRev.combine(req.kind)
            }
            rows.append(CantripTranscriptRow(
                id: AnyHashable("chrome.inputs"),
                revision: iRev.finalize(),
                estimatedHeight: max(110, CGFloat(pendingInputs.count) * 110),
                isChrome: true
            ) {
                CantripInputTranscript(model: remote)
            })
        }
        return rows
    }

    private var olderMessagesRow: some View {
        HStack {
            Spacer()
            if remote.isLoadingHistory {
                ProgressView()
                    .controlSize(.small)
                    .padding(.vertical, 6)
            } else {
                Button("Load earlier messages") {
                    Task { await remote.loadOlderMessages() }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
            }
            Spacer()
        }
    }

    private var chatEmptyState: some View {
        VStack(spacing: 12) {
            FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 52, presence: .speaking)
            Text("Talk to Familiar")
                .font(.headline)
                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
            Text("Ask for help with your schedule, deliveries, trips, bills, or ask Familiar to build a live interactive Space.")
                .font(.subheadline)
                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
    }

    private var inputArea: some View {
        VStack(spacing: 8) {
            if usesTopBar,
               FamiliarChatPresentation.showsDeliveryPicker(
                   session: remote.selectedSession,
                   deliveryMode: deliveryMode
               ) || (!remote.isConnected && !remote.isRetryingTransientBlip) {
                HStack(spacing: 8) {
                    Text(FamiliarChatPresentation.headerStatusSubtitle(
                        session: remote.selectedSession,
                        isConnected: remote.isConnected,
                        serverName: remote.servers.selected?.name,
                        connectionState: remote.connectionState,
                        routeLabel: remote.isUsingFallbackRemote ? remote.routeLabel : nil
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    Spacer(minLength: 4)
                    if FamiliarChatPresentation.showsDeliveryPicker(
                        session: remote.selectedSession,
                        deliveryMode: deliveryMode
                    ) {
                        CantripDeliveryPicker(deliveryMode: $deliveryMode, compact: true)
                            .disabled(isSending || remote.isMutating)
                    }
                }
            }
            if let session = remote.selectedSession,
               session.id == remote.selectedSessionID,
               session.queuedCount > 0 {
                queueButton(session)
            }
            if let replyDraft {
                CantripComposerReplyBanner(draft: replyDraft, disabled: isSending) {
                    self.replyDraft = nil
                }
            }
            CantripInputComposer(
                model: remote,
                deliveryMode: deliveryMode,
                maxHeight: min(320, max(72, chatAvailableHeight * 0.45)),
                busy: isSending || remote.isMutating
            )
            composerRow
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.clear)
    }

    private func queueButton(_ session: CantripRemoteSession) -> some View {
        let nextID = session.queued?.first?.id
        return CantripQueueButton(
            session: session,
            sendNow: nextID.map { id in { sendQueuedPromptNow(id, sessionID: session.id) } },
            resume: queueResume(for: session),
            isSendingNow: remote.sendingQueuedPromptID != nil && remote.sendingQueuedPromptID == nextID,
            canSendNow: remote.isConnected && !remote.isMutating,
            compact: displayTraits.isFolded
        ) {
            composerFocused = false
            showQueue = true
        }
        .accessibilityIdentifier("familiar.chat.queue")
    }

    private func queueResume(for session: CantripRemoteSession) -> (() -> Void)? {
        guard session.queuePaused == true else { return nil }
        let id = session.id
        return { Task { _ = await remote.resumeQueue(sessionID: id) } }
    }

    private func sendQueuedPromptNow(_ id: String, sessionID: String) {
        Task {
            let sent = await remote.sendQueuedPromptNow(id, sessionID: sessionID)
            if !sent, let error = remote.errorMessage {
                store.showToast(error)
            }
        }
    }

    private var composerRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField(
                CantripInputComposer.placeholder(
                    for: remote.chatInputRequest,
                    mode: deliveryMode,
                    recipient: "Familiar"
                ),
                text: $draft,
                axis: .vertical
            )
            .lineLimit(1...6)
            .focused($composerFocused)
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .familiarGlassCard(cornerRadius: 22, elevated: true)
            .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
            .disabled(!composerAcceptsText || isSending || !remote.isConfigured)
            .onSubmit { submitDraft() }
            .accessibilityIdentifier("familiar.chat.composer")

            if let session = remote.selectedSession {
                CantripTabStatePill(session: session)
                CantripTabRunControls(
                    remote: remote,
                    session: session,
                    compact: displayTraits.isFolded || !displayTraits.isUnfoldedDuo
                )
            }
            CantripStopButton(
                session: remote.selectedSession,
                isConnected: remote.isConnected,
                isMutating: remote.isMutating,
                isStopping: remote.stoppingSessionID != nil
                    && remote.stoppingSessionID == remote.selectedSessionID,
                iconOnly: true,
                onStop: { id in Task { _ = await remote.stop(sessionID: id) } }
            )
            .disabled(isSending)

            if isSending {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 40, height: 40)
            } else {
                Button {
                    submitDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(canSend ? .white : FamiliarAtmosphereTheme.mutedText(colorScheme))
                        .frame(width: 40, height: 40)
                        .background(
                            canSend
                                ? AnyShapeStyle(FamiliarAtmosphereTheme.userBubbleGradient)
                                : AnyShapeStyle(FamiliarAtmosphereTheme.subtleDivider(colorScheme)),
                            in: Circle()
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(!canSend)
                .accessibilityLabel(FamiliarChatPresentation.sendButtonAccessibilityLabel(
                    isStreaming: isStreaming,
                    deliveryMode: deliveryMode,
                    hasInputRequest: remote.chatInputRequest != nil
                ))
                .accessibilityIdentifier("familiar.chat.send")
            }
        }
        .familiarKeepKeyboardOnTap()
    }

    private func consumePendingPrompt() {
        guard let pending = store.pendingChatPrompt, !pending.isEmpty else { return }
        store.pendingChatPrompt = nil
        if pending.hasSuffix(": ") {
            draft = pending
            composerFocused = true
        } else {
            draft = pending
            submitDraft()
        }
    }

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        let mode = deliveryMode
        let pendingReply = replyDraft
        let isQueuedSend = (mode == .queue || mode == .auto) && isStreaming
        draft = ""
        replyDraft = nil
        isSending = true
        Task {
            defer { isSending = false }
            if remote.selectedSession == nil && !remote.isFamiliarSelected && !remote.isHomeSelected {
                await remote.selectFamiliar()
            }
            let targetID = remote.selectedSession?.id ?? remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
            let wasEmpty = messages.isEmpty && remote.outboxItems(forSession: targetID).isEmpty
            let replyPreview = pendingReply.map {
                CantripOutboxReplyPreview(author: $0.displayAuthor, excerpt: $0.excerpt)
            }
            let outcome = await remote.sendWithOutbox(
                text,
                mode: mode,
                sessionID: targetID,
                replyTo: pendingReply?.wirePayload,
                replyPreview: replyPreview
            )
            switch outcome {
            case .enqueued(let outboxID):
                deliveryMode = .auto
                if isQueuedSend {
                    scrollToLatestRequest += 1
                } else {
                    sendPromptAnchorID = AnyHashable("outbox:\(outboxID.uuidString)")
                    sendPromptWasEmpty = wasEmpty
                    sendPromptScrollNonce += 1
                }
            case .sentImmediately:
                deliveryMode = .auto
                scrollToLatestRequest += 1
                await store.refreshAll(silent: true)
            case .failed:
                if draft.isEmpty { draft = text }
                if replyDraft == nil { replyDraft = pendingReply }
                store.showToast(remote.errorMessage ?? remote.detailError ?? "Couldn't send message")
            }
        }
    }
}

private struct FamiliarMessageRow: View {
    let message: CantripRemoteMessage
    let sessionID: String?
    let isLive: Bool
    let spaces: [CantripSpaceSummary]
    @ObservedObject var remote: CantripRemoteModel
    var canPinToDuoPane: Bool = false
    let onOpenSpace: (String) -> Void
    var onPinCanvas: ((CantripInlineCanvas) -> Void)? = nil
    var onSaveCanvasAsSpace: ((CantripInlineCanvas) async -> Void)? = nil
    var onSelectAgent: ((String) -> Void)? = nil
    var onReply: ((CantripMessageReplyDraft) -> Void)? = nil
    var onJumpToMessage: ((String) -> Void)? = nil
    var threadLine: CantripThreadLine? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var isUser: Bool { message.role == "user" }

    private var sessionImages: [ChatMessageImage] {
        guard let images = message.images, !images.isEmpty else { return [] }
        guard let sessionID else { return images }
        return images.map { $0.inSession(sessionID) }
    }

    private var cantripReasoning: [CantripRemoteReasoningStep] {
        guard !isUser else { return [] }
        return CantripReasoningFormat.steps(for: message, thinking: message.thinking)
    }

    private var reasoningLoader: (() async throws -> [CantripRemoteReasoningStep])? {
        guard message.reasoningBytes != nil, let sessionID else { return nil }
        let live = isLive
        let messageID = message.id
        let remote = remote
        return { try await remote.reasoningSteps(sessionID: sessionID, messageID: messageID, live: live) }
    }

    private var finishedSubagents: [CantripRemoteSubagent] {
        guard !isUser else { return [] }
        return (message.subagents ?? []).filter { !$0.status.isLive }
    }

    private var mentionedSpaces: [CantripSpaceSummary] {
        guard !isUser else { return [] }
        return CantripSpaceSummary.mentioned(in: message.text, spaces: spaces)
    }

    private var resolvedCards: [CantripCard] {
        guard !isUser, message.isLocalPrivate != true else { return [] }
        return CantripCard.forReply(
            cards: message.cards,
            weather: message.weatherCard,
            places: message.placeCard,
            links: message.linkPreviews
        )
    }

    var body: some View {
        row.modifier(CantripThreadRail(line: threadLine))
    }

    @ViewBuilder private var row: some View {
        if message.isFreshStart {
            CantripFreshStartDivider(text: message.text)
        } else if let result = message.handoffResult, message.isHandoffResult {
            VStack(alignment: .leading, spacing: 8) {
                if message.thread != nil {
                    CantripThreadHeader(
                        tag: message.thread,
                        messageID: message.id,
                        sessionID: sessionID,
                        remote: remote,
                        continues: threadLine == .start
                    )
                } else if threadLine == .end {
                    CantripThreadLaneRow()
                }
                CantripAgentResultCard(result: result) { agentID in
                    guard !agentID.isEmpty else { return }
                    if let onSelectAgent {
                        onSelectAgent(agentID)
                    } else {
                        Task { await remote.selectAgent(id: agentID) }
                    }
                }
            }
        } else if isUser {
            userBubble
        } else {
            assistantBody
        }
    }

    @ViewBuilder
    private var userBubble: some View {
        if let notice = CantripAutomatedNotice.resolve(text: message.presentedText, metadata: message.automatedNotice) {
            VStack(alignment: .leading, spacing: 4) {
                if let replyTo = message.replyTo {
                    CantripQuotedReplyView(
                        replyTo: replyTo,
                        onJump: replyTo.sourceSessionID == nil
                            ? onJumpToMessage.map { jump in { jump(replyTo.messageID) } }
                            : nil
                    )
                }
                CantripAutomatedNoticeRow(
                    notice: notice,
                    messageID: message.id,
                    clock: CantripActivityTimeFormat.clock(message.createdAt),
                    images: sessionImages,
                    remote: remote
                )
                if let sessionID {
                    TurnThreadReplies(remote: remote, message: message, sessionID: sessionID)
                }
                if let privacy = message.privacy, privacy.isVisible {
                    CantripPrivacyBadgeView(badge: privacy)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .trailing, spacing: 4) {
                if let replyTo = message.replyTo {
                    CantripQuotedReplyView(
                        replyTo: replyTo,
                        onJump: replyTo.sourceSessionID == nil
                            ? onJumpToMessage.map { jump in { jump(replyTo.messageID) } }
                            : nil
                    )
                    .padding(.leading, 40)
                }
                VStack(alignment: .leading, spacing: 8) {
                    if !message.presentedText.isEmpty {
                        PromptTextView(text: message.presentedText, mentionStyle: .onAccent)
                    }
                    ChatImageGallery(images: sessionImages, remote: remote)
                }
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(FamiliarAtmosphereTheme.userBubbleGradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: 720, alignment: .trailing)

                if let sessionID {
                    TurnThreadReplies(remote: remote, message: message, sessionID: sessionID)
                }

                if let privacy = message.privacy, privacy.isVisible {
                    CantripPrivacyBadgeView(badge: privacy)
                        .padding(.leading, 40)
                        .padding(.trailing, 6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var assistantBody: some View {
        let liveText = isLive ? remote.liveStreamingText.text(for: message.id) ?? message.presentedText
            : message.presentedText
        let fold = message.isLocalPrivate == true
            ? nil
            : CantripWorkFold.make(text: liveText, work: message.work, streaming: isLive)
        let placed = CantripReplyBlocks.placed(finishedSubagents)
        let apps = message.apps ?? []

        return VStack(alignment: .leading, spacing: 10) {
            if message.thread != nil {
                CantripThreadHeader(
                    tag: message.thread,
                    messageID: message.id,
                    sessionID: sessionID,
                    remote: remote,
                    continues: threadLine == .start
                )
            } else if threadLine == .end {
                CantripThreadLaneRow()
            }
            if let author = message.author, !author.isEmpty {
                if author.hasPrefix("Consolidated") || author.hasPrefix("Summary · ") {
                    Label(author, systemImage: "sparkles")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                } else {
                    Text(author)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            if !cantripReasoning.isEmpty {
                CantripReasoningSteps(steps: cantripReasoning, streaming: isLive, load: reasoningLoader)
            }

            if !apps.isEmpty {
                CantripMCPAppStack(remote: remote, sessionID: sessionID, apps: apps)
            }

            if FamiliarChatPresentation.showsBrowserPreview(for: message, isLive: isLive) {
                CantripBrowserPreviewCard(
                    remote: remote,
                    live: isLive,
                    activityKey: CantripBrowserPreviewLogic.latestActivityKey(in: message.activities)
                )
            }

            if let fold {
                let split = fold.place(placed)
                CantripWorkNotes(fold: fold) {
                    replyParts(fold.notes, placed: split.notes, size: .small)
                }
                replyParts(fold.answer, placed: split.answer)
            } else {
                replyParts(liveText, placed: placed)
            }

            if !mentionedSpaces.isEmpty {
                spaceLaunchCards
            }

            if !resolvedCards.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(resolvedCards) { card in
                        FamiliarTier2CardView(card: card, remote: remote) {
                            Task { await remote.refreshNow() }
                        }
                    }
                }
            }

            if let canvases = message.inlineCanvases, !canvases.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(canvases) { canvas in
                        FamiliarInlineCanvasBubble(
                            canvas: canvas,
                            canPinToPane: canPinToDuoPane,
                            onPinToPane: onPinCanvas,
                            onSaveAsSpace: onSaveCanvasAsSpace
                        )
                    }
                }
            }

            if let handoffs = message.delegations, !handoffs.isEmpty {
                CantripHandoffStack(handoffs: handoffs) { agentID in
                    guard !agentID.isEmpty else { return }
                    if let onSelectAgent {
                        onSelectAgent(agentID)
                    } else {
                        Task { await remote.selectAgent(id: agentID) }
                    }
                }
            }

            if FamiliarChatPresentation.showsThinkingIndicator(for: message, isLive: isLive) {
                ThinkingView(size: 22, color: .gray, isLocalPrivate: message.isLocalPrivate == true)
            }

            if let onReply, !isLive, message.role == "assistant",
               !message.presentedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                CantripReplyActionButton {
                    onReply(CantripMessageReplyDraft.from(message: message, defaultAuthor: "Familiar"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func replyParts(
        _ text: String,
        placed: [(block: Int, subagents: [CantripRemoteSubagent])],
        size: CantripRichText.Size = .body
    ) -> some View {
        let parts = CantripReplyBlocks.split(text, before: placed.map(\.block))
        let local = message.isLocalPrivate == true
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    CantripSubagentStack(
                        remote: remote,
                        sessionID: sessionID,
                        subagents: placed[index - 1].subagents
                    )
                }
                if !part.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ChatAssistantText(
                        text: part,
                        images: local ? [] : sessionImages,
                        remote: remote,
                        messageID: local ? nil : message.id,
                        size: size,
                        secondary: size == .small,
                        loadsImages: !local,
                        streaming: isLive
                    )
                }
            }
        }
    }

    private var spaceLaunchCards: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(mentionedSpaces) { space in
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    onOpenSpace(space.id)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: space.symbol)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color(hex: space.accent) ?? .accentColor)
                            .frame(width: 34, height: 34)
                            .background((Color(hex: space.accent) ?? .accentColor).opacity(0.18), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Open \(space.name)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                            Text("Launch interactive Space")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.chat.spaceLaunch.\(space.id)")
            }
        }
    }
}
