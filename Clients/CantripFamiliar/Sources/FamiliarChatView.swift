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

/// What stands in for the transcript while it has nothing to show, so the chat is never a bare background.
enum FamiliarChatStandIn: Equatable {
    /// An empty conversation, ready for the first message.
    case welcome
    /// Something is running, but none of it has reached this device.
    case working(String)
    /// The conversation hasn't arrived yet.
    case loading(String)
    /// It couldn't be loaded; Retry asks again.
    case unavailable(String)

    /// `session` is nil until the open conversation has loaded.
    static func resolve(session: CantripRemoteSession?, hasContent: Bool, error: String?, isConnected: Bool,
                        status: @autoclosure () -> String) -> Self? {
        if hasContent { return nil }
        if let session {
            return session.isStreaming || session.queuedCount > 0 ? .working(status()) : .welcome
        }
        if let error, !error.isEmpty { return .unavailable(error) }
        return .loading(isConnected ? "Loading your conversation…" : "Connecting to your Mac…")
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.familiarMascotName) private var mascotName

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
        conversationMatches ? (remote.selectedSession?.transcript ?? []) : []
    }

    private var conversationMatches: Bool {
        if let id = store.activeAgentID {
            return remote.selectedSessionID == id && remote.selectedSession?.id == id
        }
        return remote.selectedSessionID == CantripFamiliarIdentity.sessionID || remote.isHomeSelected
    }

    private var isStreaming: Bool {
        remote.selectedSession?.isStreaming == true
    }

    private var isChatVisible: Bool {
        store.isCompanionVisible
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
        conversationMatches && FamiliarChatPresentation.composerCanSend(
            draft: store.draft,
            isSending: isSending,
            isMutating: remote.isMutating,
            isConfigured: remote.isConfigured,
            acceptsText: composerAcceptsText
        )
    }

    /// Spaces live in Cantrip Agent; Familiar's replies don't offer launch cards for them.
    private var combinedSpaces: [CantripSpaceSummary] { [] }

    private var idleStatusText: String? {
        guard let session = remote.selectedSession, !session.isStreaming,
              let status = session.status, !status.isEmpty else { return nil }
        return status
    }

    private var hasNoticeBanner: Bool {
        remote.showsSavedCopy
            || bannerError != nil
            || !(remote.selectedSession?.deliveryStatus ?? "").isEmpty
            || idleStatusText != nil
    }

    private var activeAgent: CantripSpecialistAgent? {
        guard let id = store.activeAgentID else { return nil }
        return remote.agents.first { $0.id == id }
    }

    private var loadError: String? {
        let error = remote.detailError ?? remote.errorMessage ?? ""
        return error.isEmpty ? nil : error
    }

    private var standIn: FamiliarChatStandIn? {
        let session = conversationMatches ? remote.selectedSession : nil
        let sessionID = remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
        return .resolve(
            session: session,
            hasContent: !messages.isEmpty || session?.hasOlderMessages == true
                || (session != nil && (remote.olderHistoryError != nil || !remote.pendingInputRequests.isEmpty))
                || (conversationMatches && !remote.outboxItems(forSession: sessionID).isEmpty),
            error: loadError,
            isConnected: remote.isConnected,
            status: FamiliarChatPresentation.headerStatusSubtitle(
                session: session, isConnected: remote.isConnected, serverName: remote.servers.selected?.name)
        )
    }

    /// The error shows once: in place of the transcript when there is none, else in the banner.
    private var bannerError: String? {
        if case .unavailable = standIn { return nil }
        return loadError
    }

    var body: some View {
        VStack(spacing: 0) {
            if let activeAgent, activeAgent.isFamiliarBot != true {
                CantripAgentScopeBanner(agent: activeAgent) {
                    store.editingAgent = activeAgent
                }
                .background(Color(red: 0.07, green: 0.078, blue: 0.115), in: RoundedRectangle(cornerRadius: 12))
                .environment(\.colorScheme, .dark)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            FamiliarCompanionBand(store: store, remote: remote)
            if hasNoticeBanner {
                noticeBanner
            }
            transcript
                .overlay {
                    if let standIn {
                        standInView(standIn)
                    }
                }
            CantripPinnedSubagents(
                remote: remote,
                sessionID: remote.selectedSessionID,
                subagents: CantripPinnedSubagents.liveForeground(in: messages),
                maxHeight: max(120, chatAvailableHeight * 0.35),
                compact: displayTraits.isFolded
            )
            inputArea
                .frame(maxWidth: 752)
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
                chatOpened()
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
                chatOpened()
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

    private func chatOpened() {
        settleIfFollowingRequest += 1
        // Nothing loaded (an earlier read was dropped or failed): ask for the conversation now.
        if remote.isConfigured, !conversationMatches || remote.selectedSession == nil {
            store.selectAgent(store.activeAgentID)
        }
    }

    private func retryLoading() {
        store.selectAgent(store.activeAgentID)
        Task { await remote.refreshNow() }
    }

    @ViewBuilder
    private func standInView(_ standIn: FamiliarChatStandIn) -> some View {
        let p = FamiliarPalette.of(colorScheme)
        switch standIn {
        case .welcome:
            welcome.allowsHitTesting(false)
        case .working(let status), .loading(let status):
            VStack(spacing: 14) {
                ProgressView().tint(p.accent)
                Text(status).familiarFont(16, .medium).foregroundStyle(p.secondary).multilineTextAlignment(.center)
            }
            .padding(24)
            .allowsHitTesting(false)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("familiar.chat.loading")
        case .unavailable(let error):
            ScrollView {
                VStack(spacing: 14) {
                    FamiliarGlyph(symbol: "exclamationmark.triangle", tint: p.attention, size: 52)
                    Text("Can’t load this conversation").familiarFont(20, .semibold).foregroundStyle(p.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(error).familiarFont(15).foregroundStyle(p.secondary)
                    Button("Retry", action: retryLoading)
                        .familiarFont(16, .semibold)
                        .foregroundStyle(p.onAccent)
                        .padding(.horizontal, 22)
                        .frame(minHeight: 44)
                        .background(p.accent, in: Capsule())
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("familiar.chat.retry")
                }
                .multilineTextAlignment(.center)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.center, for: .alignment)
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityIdentifier("familiar.chat.unavailable")
        }
    }

    private var welcome: some View {
        ViewThatFits(in: .vertical) {
            welcome(mascot: 112)
            welcome(mascot: 56)
            Text("What’s on your mind?")
                .multilineTextAlignment(.center)
            Color.clear
        }
        .accessibilityIdentifier("familiar.chat.welcome")
    }

    private func welcome(mascot size: CGFloat) -> some View {
        VStack(spacing: size > 60 ? 18 : 8) {
            if let activeAgent {
                FamiliarCompanionAvatar(agent: activeAgent, size: min(size, 64))
            } else {
                FamiliarMascot(remote: remote, size: size, isLive: store.isCompanionVisible && !store.showingVoiceMode)
            }
            Text("What’s on your mind?")
                .font(FamiliarType.rounded(24, .semibold))
                .foregroundStyle(FamiliarPalette.of(colorScheme).ink)
                .multilineTextAlignment(.center)
        }
        .padding(size > 60 ? 24 : 8)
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
            if let err = bannerError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 4)
                    Button("Retry", action: retryLoading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(minHeight: 44)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            bannerError != nil
                ? Color.orange.opacity(0.14)
                : Color.primary.opacity(0.04)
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
            maxContentWidth: 720,
            verticalPadding: 18,
            latestButtonStyle: .familiar,
            dismissKeyboard: { composerFocused = false },
            loadOlder: { remote.requestOlderMessages() }
        )
        .id(transcriptIdentity)
        .environment(\.cantripStepDetails, remote.stepDetailsLoader)
    }

    private func buildFamiliarTranscriptRows() -> [CantripTranscriptRow] {
        guard conversationMatches else { return [] }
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

        if !messages.isEmpty {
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

    private var inputArea: some View {
        let showsPicker = FamiliarChatPresentation.showsDeliveryPicker(
            session: remote.selectedSession, deliveryMode: deliveryMode
        )
        return VStack(spacing: 8) {
            if showsPicker || remote.selectedSession?.tabPaused == true || (!remote.isConnected && !remote.isRetryingTransientBlip) {
                HStack(spacing: 8) {
                    if let session = remote.selectedSession, session.tabPaused == true || (session.isStreaming && session.steeredNote?.isEmpty == false) {
                        CantripTabStatePill(session: session)
                    } else {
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
                    }
                    Spacer(minLength: 4)
                    if showsPicker {
                        CantripDeliveryPicker(deliveryMode: $deliveryMode, compact: true)
                            .disabled(isSending || remote.isMutating)
                    }
                    if let session = remote.selectedSession {
                        CantripTabRunControls(remote: remote, session: session, compact: true)
                        CantripStopButton(
                            session: session,
                            isConnected: remote.isConnected,
                            isMutating: remote.isMutating,
                            isStopping: remote.stoppingSessionID == session.id,
                            iconOnly: true,
                            onStop: { id in Task { _ = await remote.stop(sessionID: id) } }
                        )
                        .disabled(isSending)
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
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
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

    private var showsVoice: Bool {
        store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSending
            && replyDraft == nil && remote.chatInputRequest == nil && !isStreaming
    }

    private var composerRow: some View {
        let placeholder = CantripInputComposer.placeholder(
            for: remote.chatInputRequest, mode: deliveryMode, recipient: activeAgent?.name ?? mascotName
        )
        return HStack(alignment: .bottom, spacing: 4) {
            TextField(placeholder, text: $store.draft, prompt: Text(placeholder).foregroundStyle(Color.primary.opacity(0.65)), axis: .vertical)
            .lineLimit(1...(dynamicTypeSize.isAccessibilitySize || chatAvailableHeight < 350 ? 2 : 6))
            .focused($composerFocused)
            .textFieldStyle(.plain)
            .font(.body)
            .padding(.leading, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .disabled(!composerAcceptsText || isSending || !remote.isConfigured)
            .onSubmit { submitDraft() }
            .accessibilityIdentifier("familiar.chat.composer")

            if isSending {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 44, height: 44)
            } else if showsVoice {
                Button {
                    guard CantripSwipeTaps.allowsTap() else { return }
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Start voice chat")
                .accessibilityIdentifier("familiar.chat.voice")
            } else {
                Button {
                    submitDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(width: 34, height: 34)
                        .background(Color.primary, in: Circle())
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
        .buttonStyle(.plain)
        .padding(.trailing, 3)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsVoice)
        .familiarKeepKeyboardOnTap()
    }

    private func consumePendingPrompt() {
        guard let pending = store.pendingChatPrompt, !pending.isEmpty else { return }
        store.pendingChatPrompt = nil
        if pending.hasSuffix(": ") {
            store.draft = pending
            composerFocused = true
        } else {
            store.draft = pending
            submitDraft()
        }
    }

    private func submitDraft() {
        let text = store.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, let targetID = remote.selectedSessionID else { return }
        let server = remote.selectedServerID
        let mode = deliveryMode
        let pendingReply = replyDraft
        let isQueuedSend = (mode == .queue || mode == .auto) && isStreaming
        store.draft = ""
        replyDraft = nil
        isSending = true
        Task {
            defer { isSending = false }
            guard remote.selectedServerID == server, remote.selectedSessionID == targetID else { return }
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
            guard remote.selectedServerID == server, remote.selectedSessionID == targetID else { return }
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
                if store.draft.isEmpty { store.draft = text }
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

    private var isUser: Bool { message.role == "user" }
    @Environment(\.colorScheme) private var rowScheme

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

    /// Replies in this prompt's thread, for the open conversation only. `TurnThreadReplies` read
    /// this from the model itself until it stopped observing it; this row observes the model.
    private func threadReplyCount(in sessionID: String) -> Int {
        guard let session = remote.selectedSession, session.id == sessionID else { return 0 }
        return session.threadReplies?[message.id] ?? 0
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
                    TurnThreadReplies(remote: remote, message: message, sessionID: sessionID,
                                      count: threadReplyCount(in: sessionID))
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
                .font(.body)
                .foregroundStyle(FamiliarPalette.of(rowScheme).onAccent)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(FamiliarPalette.of(rowScheme).accent, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                .padding(.leading, 32)

                if let sessionID {
                    TurnThreadReplies(remote: remote, message: message, sessionID: sessionID,
                                      count: threadReplyCount(in: sessionID))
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
                        .foregroundStyle(.secondary)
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
                replyParts(fold.answer, placed: split.answer, checkpointsBefore: fold.noteCheckpoints)
            } else {
                replyParts(liveText, placed: placed, inlineReply: placed.isEmpty)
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

            if !isLive { CantripTurnEndLine(end: message.turnEnd) }

            if fold != nil || !placed.isEmpty { replyButton }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var replyButton: some View {
        if let onReply, !isLive, message.role == "assistant",
           !message.presentedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                guard CantripSwipeTaps.allowsTap() else { return }
                onReply(CantripMessageReplyDraft.from(message: message, defaultAuthor: "Familiar"))
            } label: {
                Image(systemName: "arrowshape.turn.up.left")
                    .font(.subheadline)
                    .foregroundStyle(Color.primary.opacity(0.68))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reply to this response")
        }
    }

    @ViewBuilder
    private func replyParts(
        _ text: String,
        placed: [(block: Int, subagents: [CantripRemoteSubagent])],
        size: CantripRichText.Size = .body,
        inlineReply: Bool = false,
        checkpointsBefore: Int = 0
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
                    HStack(alignment: .bottom, spacing: 0) {
                        ChatAssistantText(
                            text: part,
                            images: local ? [] : sessionImages,
                            remote: remote,
                            messageID: local ? nil : message.id,
                            size: size,
                            secondary: size == .small,
                            loadsImages: !local,
                            streaming: isLive,
                            checkpointsBefore: checkpointsBefore + ReplyCheckpoints.count(in: parts[..<index])
                        )
                        .padding(.horizontal, size == .body ? 14 : 0)
                        .padding(.vertical, size == .body ? 11 : 0)
                        // A plain translucent fill, not a blur: it shows the sky without a material per cell.
                        .background(size == .body ? Color.white.opacity(rowScheme == .dark ? 0.10 : 0.62) : .clear,
                                    in: RoundedRectangle(cornerRadius: 19, style: .continuous))
                        if inlineReply {
                            if isLive && onReply != nil { Color.clear.frame(width: 44, height: 1) }
                            else { replyButton }
                        }
                    }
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
                            .foregroundStyle(CantripAgentStyle.accentColor(space.accent))
                            .frame(width: 34, height: 34)
                            .background((CantripAgentStyle.accentColor(space.accent)).opacity(0.18), in: RoundedRectangle(cornerRadius: 9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Open \(space.name)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.forward.app")
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("familiar.chat.spaceLaunch.\(space.id)")
            }
        }
    }
}
