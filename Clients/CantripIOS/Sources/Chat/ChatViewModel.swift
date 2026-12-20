import SwiftUI

@MainActor
final class ChatViewModel: ObservableObject {
    @Published var turns: [ChatTurn] = []
    @Published var sending = false
    @Published var runStatusText: String?
    @Published var activeLane: ExecutionLane
    @Published var remoteIsStreaming = false
    @Published var remoteDeliveryMode: CantripDeliveryMode = .auto
    @Published var scrollToLatestRequest = 0
    @Published var sendPromptScrollNonce = 0
    var sendPromptAnchorID: AnyHashable?
    var sendPromptWasEmpty = false
    @Published var historyPrependRevision = 0
    @Published var tabMetadata = ChatTabMetadata()
    @Published var tabActionError: String?

    func triggerSendPromptScroll(anchorID: AnyHashable?, wasEmpty: Bool) {
        sendPromptAnchorID = anchorID
        sendPromptWasEmpty = wasEmpty
        sendPromptScrollNonce += 1
    }

    var tabTitle: String {
        if activeLane.usesCantripRemote {
            return activeLane == .home ? "Cantrip Home"
                : remote.selectedSession?.title ?? "Cantrip Remote"
        }
        return tabMetadata.customTitle
            ?? turns.first(where: { $0.role == .user }).map { turn in
                if let notice = CantripAutomatedNotice.parse(turn.text) {
                    let short = notice.title.isEmpty ? notice.headline : notice.title
                    return String(short.prefix(34))
                }
                return String(CantripTabMentions.plain(turn.text).prefix(34))
            }
            ?? activeLane.title
    }

    var isTabLocked: Bool {
        activeLane.usesCantripRemote
            ? activeLane == .home || remote.selectedSession?.isLocked == true
            : tabMetadata.isLocked
    }

    func renameTab(_ name: String) {
        do {
            try tabMetadata.rename(name)
            persist()
        } catch {
            tabActionError = error.localizedDescription
        }
    }

    func setTabLocked(_ locked: Bool) {
        tabMetadata.isLocked = locked
        persist()
    }

    let env: HermesEnv
    let remote: CantripRemoteModel
    let voice: VoiceController
    var conversationID: String
    var gatewayIdentity: String?
    var chatStorageID: UUID?
    var pendingRun: PendingHermesRun?
    var activeRun: ActiveHermesRun?
    var observationTask: Task<Void, Never>?
    var observationGeneration = 0
    var remoteSessionID: String?
    var remoteMessageIDs: [String: UUID] = [:] {
        didSet { transcriptLookupInputs &+= 1 }
    }
    /// Changes whenever `remoteMessageIDs` or `reportedHandoffIDs` does, so the transcript
    /// index built from them is rebuilt.
    private var transcriptLookupInputs = 0
    /// Per-transcript lookups for the transcript build; see `ChatTranscriptCaches`.
    let transcriptCaches = ChatTranscriptCaches()
    private var lastSyncedKey: (revision: Int, sessionID: String?, prependRevision: Int, lane: ExecutionLane, count: Int, streaming: Bool, status: String?, historyRev: String?)?
    /// Handoffs whose result card is in the transcript; their reply cards are hidden.
    var reportedHandoffIDs: Set<String> = [] {
        didSet { transcriptLookupInputs &+= 1 }
    }
    var remoteSpeechBaseline: Set<String> = []
    var remoteSpeechTargetID: String?
    var remoteSpeechActive = false
    var spokenReplyTurnID: UUID?

    var isWorking: Bool {
        sending || remoteIsStreaming
    }

    init(env: HermesEnv, remote: CantripRemoteModel, voice: VoiceController) {
        self.env = env
        self.remote = remote
        self.voice = voice
        activeLane = env.executionLane
        conversationID = UUID().uuidString
        if activeLane.usesCantripRemote {
            gatewayIdentity = nil
        } else {
            chatStorageID = env.chatStorageID
            let snapshot = ChatStore.load(for: activeLane, serverID: chatStorageID)
            turns = snapshot.turns
            gatewayIdentity = env.gatewayIdentity
            if let storedGateway = snapshot.gatewayIdentity,
               storedGateway != env.gatewayIdentity {
                turns = []
            } else {
                tabMetadata = snapshot.tabMetadata ?? ChatTabMetadata()
                conversationID = snapshot.conversationID ?? UUID().uuidString
                pendingRun = snapshot.pendingRun
                activeRun = snapshot.activeRun
            }
        }
        sending = pendingRun != nil || activeRun != nil
        if sending {
            runStatusText = "Reconnecting to the run on your Mac…"
        }
        voice.onFinalTranscript = { [weak self] text in self?.send(text, spoken: true) }
        voice.polishContext = { [weak self] in self?.dictationContext() ?? DictationPolishContext() }
        remote.onTranscriptRevisionDidChange = { [weak self] in
            self?.syncRemoteTranscript()
        }
        Task { [weak self] in
            guard let self else { return }
            if self.activeLane.usesCantripRemote {
                if self.activeLane == .home { await self.remote.selectHome() }
                self.syncRemoteTranscript()
            } else {
                self.resumeActiveRun()
            }
        }
    }

    /// The tab and its last messages, so dictation cleanup can judge context.
    func dictationContext() -> DictationPolishContext {
        let title: String? = switch activeLane {
        case .home: "Cantrip Home"
        case .cantrip: remote.selectedSession?.title
        default: activeLane.title
        }
        let recent = turns.suffix(4).map(\.text)
            .map { CantripTabMentions.plain($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return DictationPolishContext(title: title, recentMessages: Array(recent.suffix(2)))
    }

    func send(_ raw: String, spoken: Bool = false) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Paused → drop every send (text, voice, skill, button) so we never fire
        // an unintentional request at the agent.
        guard !UserDefaults.standard.bool(forKey: "hermes.paused") else { return }
        guard !text.isEmpty else { return }
        if activeLane.usesCantripRemote {
            let sessionID = remote.selectedSessionID
            Task {
                await sendRemote(text, spoken: spoken, sessionID: sessionID)
            }
            return
        }
        guard !sending else { return }
        let lane = activeLane
        guard lane != .local || env.isAvailable(.local) else {
            appendLocalFailure(
                "The local-private route is not configured on the gateway.",
                for: text,
                lane: lane
            )
            return
        }
        guard let client = env.client(for: lane) else {
            appendLocalFailure(
                env.configurationIssue ?? "Configure the gateway before sending.",
                for: text,
                lane: lane
            )
            return
        }

        let wasEmpty = turns.isEmpty
        let userTurn = ChatTurn(role: .user, text: text, executionLane: lane)
        turns.append(userTurn)
        let assistant = ChatTurn(
            role: .assistant,
            streaming: true,
            executionLane: lane
        )
        turns.append(assistant)
        triggerSendPromptScroll(anchorID: AnyHashable(userTurn.id), wasEmpty: wasEmpty)
        let pending = PendingHermesRun(
            idempotencyKey: "ios-\(UUID().uuidString)",
            assistantTurnID: assistant.id,
            input: text,
            history: conversationHistory(),
            sessionID: conversationID,
            executionLane: lane,
            showSteps: UserDefaults.standard.bool(forKey: "hermes.showSteps"),
            startedAt: Date()
        )
        pendingRun = pending
        sending = true
        runStatusText = "Sending to your Mac…"
        persist()

        // Speak the reply aloud sentence-by-sentence as it streams when this turn
        // was voice-initiated or we're in hands-free voice mode.
        let speakReply = spoken || voice.handsFree
        spokenCount = 0
        speechTableHeader = nil
        spokenReplyTurnID = speakReply ? assistant.id : nil
        if speakReply {
            voice.beginReply()
        }

        startObservation {
            await self.dispatchAndObserve(pending, client: client)
        }
    }

    @discardableResult
    func sendRemote(
        _ text: String,
        spoken: Bool = false,
        images: [ChatImageAttachment] = [],
        video: ChatVideoAttachment? = nil,
        files: [ChatFileAttachment] = [],
        sessionID: String? = nil,
        macContext: CantripMacContext? = nil,
        replyTo: CantripMessageBody.ReplyTo? = nil,
        replyPreview: CantripRemoteMessageReply? = nil
    ) async -> Bool {
        guard activeLane.usesCantripRemote,
              !UserDefaults.standard.bool(forKey: "hermes.paused"),
              !sending, !remote.isMutating else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !images.isEmpty || video != nil || !files.isEmpty else { return false }
        guard remote.isConfigured else {
            appendRemoteFailure("Configure Cantrip Remote in Settings.", for: text)
            return false
        }
        guard let targetSessionID = sessionID ?? remote.selectedSessionID else {
            appendRemoteFailure("Choose or create a Cantrip session first.", for: text)
            return false
        }
        guard targetSessionID == remote.selectedSessionID else { return false }

        let speakReply = spoken || voice.handsFree
        remoteSpeechBaseline = Set(
            remote.selectedSession?.transcript.map(\.id) ?? []
        )
        remoteSpeechTargetID = nil
        remoteSpeechActive = speakReply
        spokenCount = 0
        speechTableHeader = nil
        if speakReply { voice.beginReply() }

        let wasEmpty = turns.isEmpty && remote.outboxItems(forSession: targetSessionID).isEmpty
        let isQueuedSend = (remoteDeliveryMode == .queue || remoteDeliveryMode == .auto)
            && remote.selectedSession?.isStreaming == true
        let canQueueImages = !images.isEmpty
            && images.count <= ImageAttachmentProcessor.maximumCount
            && remote.supportsImageOutbox(forSession: targetSessionID, mode: remoteDeliveryMode, replyTo: replyTo)
        let usesOutbox = (images.isEmpty || canQueueImages) && video == nil && files.isEmpty && macContext == nil
            && !(remoteDeliveryMode == .auto && targetSessionID == remote.selectedSessionID && remote.chatInputRequest != nil)
            && (canQueueImages || remote.supportsOutbox(forSession: targetSessionID))
        if usesOutbox {
            let outboxPreview = replyPreview.map {
                CantripOutboxReplyPreview(author: $0.author ?? "Cantrip", excerpt: $0.excerpt)
            }
            let outcome = await remote.sendWithOutbox(
                text,
                mode: remoteDeliveryMode,
                images: images,
                sessionID: targetSessionID,
                replyTo: replyTo,
                replyPreview: outboxPreview
            )
            if case .enqueued(let outboxID) = outcome {
                remoteDeliveryMode = .auto
                if isQueuedSend {
                    scrollToLatestRequest += 1
                } else {
                    triggerSendPromptScroll(
                        anchorID: AnyHashable("outbox:\(outboxID.uuidString)"),
                        wasEmpty: wasEmpty
                    )
                }
                return true
            }
            if outcome == .sentImmediately {
                scrollToLatestRequest += 1
                return true
            }
            return false
        }

        if !isQueuedSend {
            let userTurn = ChatTurn(
                role: .user,
                text: text + (video.map { "\n\nVideo: \($0.name)" } ?? "")
                    + files.map { "\n\n📎 \($0.name)" }.joined(),
                executionLane: activeLane,
                images: images.map(ChatMessageImage.init),
                replyTo: replyPreview
            )
            turns.append(userTurn)
            turns.append(
                ChatTurn(
                    role: .assistant,
                    streaming: true,
                    executionLane: activeLane
                )
            )
            triggerSendPromptScroll(anchorID: AnyHashable(userTurn.id), wasEmpty: wasEmpty)
        } else {
            scrollToLatestRequest += 1
        }
        sending = true
        runStatusText = "Sending to Cantrip…"

        let sent = await remote.send(
            text,
            mode: remoteDeliveryMode,
            images: images,
            video: video,
            files: files,
            sessionID: targetSessionID,
            macContext: macContext,
            replyTo: replyTo
        )
        sending = false
        if sent {
            remoteDeliveryMode = .auto
            syncRemoteTranscript()
        } else {
            if isQueuedSend {
                appendRemoteFailure(
                    remote.errorMessage ?? "Cantrip did not accept the prompt.",
                    for: text
                )
            } else if let index = turns.lastIndex(where: {
                $0.role == .assistant && $0.streaming
            }) {
                turns[index].streaming = false
                turns[index].error = remote.errorMessage
                    ?? "Cantrip did not accept the prompt."
            }
            remoteIsStreaming = false
            runStatusText = nil
            finishRemoteSpeech()
        }
        return sent
    }

    func appendRemoteFailure(_ message: String, for input: String) {
        turns.append(
            ChatTurn(role: .user, text: input, executionLane: activeLane)
        )
        turns.append(
            ChatTurn(
                role: .assistant,
                error: message,
                executionLane: activeLane
            )
        )
    }

    func remoteMessage(for turnID: UUID) -> CantripRemoteMessage? {
        // The detail cache is ahead of `selectedSession` while a reply streams.
        let activeSession = remote.selectedSessionID.flatMap { remote.detailCache[$0] } ?? remote.selectedSession
        guard let transcript = activeSession?.transcript else { return nil }
        return transcriptCaches.message(for: turnID, in: transcript, messageIDs: remoteMessageIDs,
                                        reported: reportedHandoffIDs, inputs: transcriptLookupInputs)
    }

    func turnID(forRemoteMessageID messageID: String) -> UUID? {
        remoteMessageIDs[messageID]
    }

    var historyPrependAnchor: UUID? {
        remote.historyPrependAnchor.flatMap { remoteMessageIDs[$0] }
    }

    func syncRemoteTranscript() {
        #if DEBUG && os(iOS)
        let _probeStart = CantripSmoothnessProbe.isEnabled ? CACurrentMediaTime() : 0
        defer {
            if _probeStart > 0 {
                CantripSmoothnessProbe.shared.recordPhase("syncTurns", ms: (CACurrentMediaTime() - _probeStart) * 1000)
            }
        }
        #endif
        guard activeLane.usesCantripRemote else { return }
        let session = remote.selectedSession
        let syncKey = (
            revision: remote.transcriptRevision,
            sessionID: session?.id,
            prependRevision: remote.historyPrependRevision,
            lane: activeLane,
            count: session?.transcript.count ?? 0,
            streaming: session?.isStreaming == true,
            status: session?.status,
            historyRev: session?.historyRevision
        )
        if let prev = lastSyncedKey,
           prev.revision == syncKey.revision,
           prev.sessionID == syncKey.sessionID,
           prev.prependRevision == syncKey.prependRevision,
           prev.lane == syncKey.lane,
           prev.count == syncKey.count,
           prev.streaming == syncKey.streaming,
           prev.status == syncKey.status,
           prev.historyRev == syncKey.historyRev {
            return
        }
        lastSyncedKey = syncKey
        if remoteSessionID != session?.id {
            let changedExistingSession = remoteSessionID != nil
            remoteSessionID = session?.id
            remoteMessageIDs.removeAll()
            if changedExistingSession, remoteSpeechActive {
                voice.stopSpeaking()
                remoteSpeechActive = false
            }
        }

        let transcript = session?.transcript ?? []
        reportedHandoffIDs = CantripHandoffCards.reportedIDs(in: transcript)
        let liveReplyID = session?.liveReplyID
        turns = transcript.map { message in
            let id = remoteMessageIDs[message.id] ?? UUID()
            remoteMessageIDs[message.id] = id
            let isError = message.role == "error"
            return ChatTurn(
                isLocalPrivate: session?.isLocalPrivate == true || message.isLocalPrivate == true,
                id: id,
                role: message.role == "user" ? .user : message.isFreshStart ? .freshStart : .assistant,
                text: isError ? "" : message.presentedText,
                tools: message.activities.map { activity in
                    ToolActivity(
                        id: activity.id,
                        name: activity.toolName,
                        arguments: [activity.title, activity.input].compactMap { $0 }.joined(separator: "\n"),
                        output: activity.output
                            ?? (activity.state == "running" || activity.detailBytes != nil ? nil : activity.state.capitalized),
                        done: activity.state != "running",
                        remoteDetails: activity.detailBytes.flatMap { bytes in
                            session.map { CantripRemoteStepRef(sessionID: $0.id, messageID: message.id,
                                                               stepID: activity.id, bytes: bytes) }
                        }
                    )
                },
                streaming: message.id == liveReplyID,
                error: isError ? message.text : nil,
                executionLane: activeLane,
                thinking: message.thinking.isEmpty ? nil : message.thinking,
                author: message.author,
                images: message.images?.map { $0.inSession(session?.id ?? "") },
                linkPreviews: message.linkPreviews,
                placeCard: message.placeCard,
                weatherCard: message.weatherCard,
                cards: message.cards,
                replyTo: message.replyTo,
                isRepeatedError: isError && message.id == session?.repeatedErrorMessageID ? true : nil,
                isContinuable: isError && session?.continuableMessageIDs?.contains(message.id) == true ? true : nil
            )
        }
        // Publish prepends with the mapped turns, not a frame before their layout.
        if historyPrependRevision != remote.historyPrependRevision {
            historyPrependRevision = remote.historyPrependRevision
        }

        let nextStreaming = session?.isStreaming ?? false
        if remoteIsStreaming != nextStreaming {
            remoteIsStreaming = nextStreaming
        }
        let nextStatus = nextStreaming ? (session?.status ?? "Cantrip is working…") : nil
        if runStatusText != nextStatus {
            runStatusText = nextStatus
        }

        guard remoteSpeechActive else { return }
        if remoteSpeechTargetID == nil {
            remoteSpeechTargetID = transcript.last(where: {
                $0.isAssistantReply && !remoteSpeechBaseline.contains($0.id)
            })?.id
        }
        if let targetID = remoteSpeechTargetID,
           let targetUUID = remoteMessageIDs[targetID],
           let index = turnIndex(targetUUID) {
            speakReady(at: index)
        }
        if !remoteIsStreaming, !remote.isMutating {
            finishRemoteSpeech()
        }
    }

    func finishRemoteSpeech() {
        guard remoteSpeechActive else { return }
        if let targetID = remoteSpeechTargetID,
           let targetUUID = remoteMessageIDs[targetID],
           let index = turnIndex(targetUUID) {
            speakReady(at: index, force: true)
        }
        remoteSpeechActive = false
        remoteSpeechBaseline.removeAll()
        remoteSpeechTargetID = nil
        voice.finishReply()
    }

    func appendLocalFailure(
        _ message: String,
        for input: String,
        lane: ExecutionLane
    ) {
        turns.append(ChatTurn(role: .user, text: input, executionLane: lane))
        turns.append(
            ChatTurn(
                role: .assistant,
                error: message,
                executionLane: lane
            )
        )
        ChatStore.save(
            turns: turns,
            conversationID: conversationID,
            gatewayIdentity: gatewayIdentity,
            pendingRun: pendingRun,
            activeRun: activeRun,
            tabMetadata: tabMetadata,
            for: lane,
            serverID: chatStorageID
        )
    }

    func resumeActiveRun() {
        guard !activeLane.usesCantripRemote else {
            syncRemoteTranscript()
            return
        }
        guard observationTask == nil else { return }
        guard let resumableLane = activeRun?.executionLane
                ?? pendingRun?.executionLane else {
            return
        }
        guard let client = env.client(for: resumableLane) else {
            runStatusText = env.configurationIssue
                ?? "Configure the gateway to reconnect to this run."
            return
        }
        if let pendingRun {
            startObservation {
                await self.dispatchAndObserve(pendingRun, client: client)
            }
        } else if let activeRun {
            startObservation {
                await self.observe(
                    activeRun,
                    client: client,
                    triesEventStream: false
                )
            }
        }
    }

    func setAppActive(_ active: Bool) {
        if active {
            if pendingRun != nil || activeRun != nil {
                runStatusText = "Reconnecting to the run on your Mac…"
            }
            resumeActiveRun()
        } else {
            suspendRunObservation()
        }
    }

    func startObservation(
        _ operation: @escaping @MainActor () async -> Void
    ) {
        guard observationTask == nil else { return }
        observationGeneration += 1
        let generation = observationGeneration
        observationTask = Task { [weak self] in
            await operation()
            guard let self, self.observationGeneration == generation else {
                return
            }
            self.observationTask = nil
        }
    }

    func suspendRunObservation() {
        guard !activeLane.usesCantripRemote else { return }
        cancelObservation()
        persist()
    }

    func cancelObservation() {
        observationGeneration += 1
        observationTask?.cancel()
        observationTask = nil
    }

    func dispatchAndObserve(
        _ pending: PendingHermesRun,
        client: HermesClient
    ) async {
        while !Task.isCancelled, pendingRun?.idempotencyKey == pending.idempotencyKey {
            do {
                let run = try await client.startRun(pending)
                pendingRun = nil
                activeRun = run
                runStatusText = "Running on your Mac · safe to close the app"
                persist()
                await observe(
                    run,
                    client: client,
                    triesEventStream: true
                )
                return
            } catch is CancellationError {
                return
            } catch let error as HermesError where !error.isRetryable {
                finishRun(
                    pending.assistantTurnID,
                    error: error.localizedDescription
                )
                return
            } catch {
                runStatusText = "Waiting to reconnect · the request will not be duplicated"
                try? await Task.sleep(for: .seconds(3)) // check:allow-timer: bounded reconnect backoff
            }
        }
    }

    func observe(
        _ run: ActiveHermesRun,
        client: HermesClient,
        triesEventStream: Bool
    ) async {
        if triesEventStream {
            do {
                var terminalError: String?
                var completed = false
                for try await event in client.streamRunEvents(run.runID) {
                    switch event {
                    case .completed:
                        completed = true
                    case .failed(let message):
                        terminalError = message
                    default:
                        apply(event, to: run.assistantTurnID)
                        if shouldSpeakReply(for: run.assistantTurnID),
                           let index = turnIndex(run.assistantTurnID) {
                            speakReady(at: index)
                        }
                    }
                    if completed || terminalError != nil {
                        break
                    }
                }
                if completed || terminalError != nil {
                    finishRun(
                        run.assistantTurnID,
                        error: terminalError
                    )
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                // The gateway intentionally drops a disconnected event queue.
                // Polling remains authoritative and never restarts the run.
            }
        }
        await poll(run, client: client)
    }

    func poll(
        _ run: ActiveHermesRun,
        client: HermesClient
    ) async {
        while !Task.isCancelled, activeRun?.runID == run.runID {
            if Date().timeIntervalSince(run.startedAt) > 86_400 {
                finishRun(
                    run.assistantTurnID,
                    error: "This run exceeded the 24-hour recovery window."
                )
                return
            }
            do {
                let status = try await client.runStatus(run.runID)
                let hadApproval = turnIndex(run.assistantTurnID).map {
                    turns[$0].approval != nil
                } ?? false
                if let approval = status.approval,
                   status.status == "waiting_for_approval" {
                    setApproval(approval, on: run.assistantTurnID)
                    runStatusText = "Waiting for your approval"
                    persist()
                } else {
                    clearApproval(on: run.assistantTurnID)
                    runStatusText = Self.statusText(for: status.status)
                    if hadApproval {
                        persist()
                    }
                }
                switch status.status {
                case "completed":
                    finishRun(
                        run.assistantTurnID,
                        output: status.output
                    )
                    return
                case "failed", "cancelled":
                    finishRun(
                        run.assistantTurnID,
                        error: status.error ?? "Run \(status.status)."
                    )
                    return
                default:
                    break
                }
            } catch is CancellationError {
                return
            } catch let error as HermesError {
                if case .http(404) = error {
                    finishRun(
                        run.assistantTurnID,
                        error: "The saved run result expired before it could be recovered."
                    )
                    return
                }
                runStatusText = "Reconnecting · the run is still on your Mac"
            } catch {
                runStatusText = "Reconnecting · the run is still on your Mac"
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// Barge-in: stop the in-flight reply + its speech and start listening for a
    /// new prompt — for talking over a long answer you've already read.
    func interruptAndListen() {
        stop()
        voice.startListening()
    }

    func enterVoiceMode() {
        voice.handsFree = true
        resumeVoiceModeIfIdle()
    }

    func leaveVoiceMode() {
        voice.handsFree = false
        spokenReplyTurnID = nil
        remoteSpeechActive = false
        remoteSpeechBaseline.removeAll()
        remoteSpeechTargetID = nil
        voice.stopListening(finalize: false)
        voice.stopSpeaking()
    }

    func resumeVoiceModeIfIdle() {
        guard voice.handsFree,
              !isWorking,
              !voice.isListening,
              !voice.isSpeaking,
              !voice.isPreparingRecognition else {
            return
        }
        voice.startListening()
    }

    func approveRun(_ choice: String, for turnID: UUID) {
        guard let run = activeRun,
              run.assistantTurnID == turnID,
              let client = env.client(for: run.executionLane) else {
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await client.approveRun(run.runID, choice: choice)
                self.clearApproval(on: turnID)
                if let index = self.turnIndex(turnID) {
                    self.turns[index].error = nil
                }
                self.runStatusText = "Running on your Mac · safe to close the app"
                self.persist()
            } catch {
                if let index = self.turnIndex(turnID) {
                    self.turns[index].error = (error as? LocalizedError)?
                        .errorDescription ?? error.localizedDescription
                }
                self.persist()
            }
        }
    }

    func persist() {
        guard !activeLane.usesCantripRemote else { return }
        ChatStore.save(
            turns: turns,
            conversationID: conversationID,
            gatewayIdentity: gatewayIdentity,
            pendingRun: pendingRun,
            activeRun: activeRun,
            tabMetadata: tabMetadata,
            for: activeLane,
            serverID: chatStorageID
        )
    }

    func conversationHistory(
        maxCharacters: Int = 24_000,
        maxPairs: Int = 12
    ) -> [HermesConversationMessage] {
        var pairs: [(String, String)] = []
        var pendingUser: String?
        for turn in turns {
            switch turn.role {
            case .user:
                pendingUser = turn.text
            case .assistant:
                guard let user = pendingUser,
                      turn.error == nil,
                      !turn.text.isEmpty else {
                    pendingUser = nil
                    continue
                }
                pairs.append((user, turn.text))
                pendingUser = nil
            case .freshStart:
                // Nothing before a fresh start is sent to the model.
                pairs.removeAll()
                pendingUser = nil
            }
        }

        guard let anchor = pairs.first else { return [] }
        var selected: [(String, String)] = []
        var characters = anchor.0.count + anchor.1.count
        for pair in pairs.dropFirst().suffix(max(0, maxPairs - 1)).reversed() {
            let pairCount = pair.0.count + pair.1.count
            if characters + pairCount > maxCharacters {
                break
            }
            selected.append(pair)
            characters += pairCount
        }
        let boundedPairs = [anchor] + selected.reversed()
        return boundedPairs.flatMap { pair in
            [
                HermesConversationMessage(role: "user", content: pair.0),
                HermesConversationMessage(role: "assistant", content: pair.1),
            ]
        }
    }

    func finishRun(
        _ assistantTurnID: UUID,
        output: String? = nil,
        error: String? = nil
    ) {
        guard let index = turnIndex(assistantTurnID) else { return }
        let speakReply = shouldSpeakReply(for: assistantTurnID)
        if let output, !output.isEmpty {
            turns[index].text = output
        }
        turns[index].streaming = false
        turns[index].approval = nil
        turns[index].error = error
        if turns[index].text.isEmpty, error == nil {
            turns[index].error = "The run completed without a response."
        }
        turns[index].actions = ChatTurn.parseActions(turns[index].text)
        pendingRun = nil
        activeRun = nil
        sending = false
        runStatusText = nil
        persist()
        if speakReply {
            if turns[index].error == nil {
                speakReady(at: index, force: true)
            }
            voice.finishReply()
        }
        if spokenReplyTurnID == assistantTurnID {
            spokenReplyTurnID = nil
        }
    }

    func shouldSpeakReply(for assistantTurnID: UUID) -> Bool {
        spokenReplyTurnID == assistantTurnID
    }

    func setApproval(_ approval: HermesRunApproval, on turnID: UUID) {
        guard let index = turnIndex(turnID) else { return }
        turns[index].approval = approval
    }

    func clearApproval(on turnID: UUID) {
        guard let index = turnIndex(turnID) else { return }
        turns[index].approval = nil
    }

    func turnIndex(_ id: UUID) -> Int? {
        turns.firstIndex { $0.id == id }
    }

    static func statusText(for status: String) -> String {
        switch status {
        case "queued": "Queued on your Mac · safe to close the app"
        case "waiting_for_approval": "Waiting for your approval"
        case "stopping": "Stopping on your Mac…"
        default: "Running on your Mac · safe to close the app"
        }
    }

    // How many characters of the current reply have already been queued for
    // speech, so we only speak each new sentence once.
    var spokenCount = 0

    /// Enqueue any newly-completed sentences/paragraphs of the streaming reply for
    /// speech. `force` flushes whatever remains (called once the reply ends).
    func speakReady(at idx: Int, force: Bool = false) {
        guard turns.indices.contains(idx) else { return }
        let full = Array(turns[idx].text)
        guard full.count > spokenCount else { return }
        let tail = Array(full[spokenCount...])
        let cut = force ? tail.count : (Self.lastSpeakableCut(tail) ?? 0)
        guard cut > 0 else { return }
        let chunk = cleanForSpeech(String(tail[0..<cut]))
        if !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { voice.enqueue(chunk) }
        spokenCount += cut
    }

    /// Offset just past the last sentence (`. ! ?`) or paragraph (newline) break.
    /// Sentence breaks inside a table row are NOT cuts: a "." inside a cell
    /// ("Morning clouds. Sunny after.") would otherwise split the row into two
    /// fragments that each look like (misaligned) table rows to
    /// tableRowToSpeech — heard as skipped/doubled words. A row only ships
    /// once its newline arrives.
    static func lastSpeakableCut(_ chars: [Character]) -> Int? {
        var cut: Int? = nil
        var lineHasPipe = false
        for i in chars.indices {
            let c = chars[i]
            if c == "|" { lineHasPipe = true }
            if c == "\n" {
                cut = i + 1                                   // paragraph / "thinking break"
                lineHasPipe = false
            } else if c == "." || c == "!" || c == "?" {
                if !lineHasPipe, i + 1 >= chars.count || chars[i + 1] == " " || chars[i + 1] == "\n" { cut = i + 1 }
            }
        }
        return cut
    }

    /// The first table row of the reply being spoken — column names used to
    /// label later cells. Per-reply state because table rows stream in across
    /// separate speech chunks. nil = not currently inside a table.
    var speechTableHeader: [String]? = nil

    /// Rewrite markdown for the EAR (on-screen reply untouched): table rows
    /// become labeled sentences via `tableRowToSpeech` (the symbols vanish,
    /// the content reads); horizontal rules are dropped whole (nothing to say,
    /// and a punctuation-only chunk can crash the neural decode); bullet/
    /// numbered items keep their text but lose the marker; markdown links keep
    /// their title; bare URLs vanish; →/~/digit-ranges become words.
    func cleanForSpeech(_ s: String) -> String {
        var out: [String] = []
        for rawLine in s.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            if line.lazy.filter({ $0 == "|" }).count >= 2 {
                if let spoken = tableRowToSpeech(line) { out.append(spoken) }
            } else {
                if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    speechTableHeader = nil          // left the table block
                }
                out.append(line)
            }
        }
        var t = out.joined(separator: "\n")
        t = t.replacingOccurrences(of: #"(?m)^\s*[-_*=·•~\s]{2,}$"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"(?m)^\s*(?:[-*+•·‣◦]|\d{1,3}[.)])\s+"#, with: "", options: .regularExpression)
        for tok in ["**", "__", "*", "`", "#", ">"] { t = t.replacingOccurrences(of: tok, with: "") }
        t = t.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        t = t.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        // Symbols → words, so the voice says what the symbols mean instead of
        // skipping (or worse, vocalizing) them.
        t = t.replacingOccurrences(of: "→", with: " to ")
        t = t.replacingOccurrences(of: "~", with: "about ")
        // En-dash ranges only ("10–20 mph") — a plain hyphen would also catch
        // ISO dates (2026-06-10 → "2026 to 06 to 10").
        t = t.replacingOccurrences(of: #"(?<=\d)\s*–\s*(?=\d)"#, with: " to ", options: .regularExpression)
        return t
    }

    /// One markdown table row → one spoken sentence. The first content row is
    /// remembered as the header; later rows pair each cell with its column:
    /// "| High | ~75°F | ~79°F |" → "High: Santa Clara ~75°F, Mountain View ~79°F."
    /// Separator rows (|---|---|) say nothing. Falls back to comma-joined
    /// cells when the shape doesn't line up.
    func tableRowToSpeech(_ line: String) -> String? {
        var parts = line.components(separatedBy: "|")
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("|"), !parts.isEmpty { parts.removeFirst() }
        if trimmed.hasSuffix("|"), !parts.isEmpty { parts.removeLast() }
        let cells = parts.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cells.isEmpty else { return nil }
        if cells.allSatisfy({ $0.isEmpty || $0.allSatisfy { "-: ".contains($0) } }) {
            return nil                                   // |---|---| separator
        }
        guard let header = speechTableHeader else {
            speechTableHeader = cells
            let named = cells.filter { !$0.isEmpty }
            return named.isEmpty ? nil : named.joined(separator: ", ") + "."
        }
        let label = cells[0]
        var pieces: [String] = []
        for i in 1..<cells.count where !cells[i].isEmpty {
            let h = i < header.count ? header[i] : ""
            pieces.append(h.isEmpty ? cells[i] : "\(h) \(cells[i])")
        }
        if pieces.isEmpty { return label.isEmpty ? nil : label + "." }
        return (label.isEmpty ? "" : label + ": ") + pieces.joined(separator: ", ") + "."
    }

    func stop() {
        if activeLane.usesCantripRemote {
            guard let sessionID = remote.selectedSessionID else { return }
            stopRemote(sessionID: sessionID)
            return
        }
        guard sending else { return }
        spokenReplyTurnID = nil
        voice.stopSpeaking()
        cancelObservation()
        runStatusText = "Stopping on your Mac…"
        let savedActiveRun = activeRun
        let savedPendingRun = pendingRun
        let lane = savedActiveRun?.executionLane
            ?? savedPendingRun?.executionLane
            ?? activeLane
        guard let client = env.client(for: lane) else {
            runStatusText = "Could not reach the gateway to stop this run."
            return
        }
        startObservation { [self] in
            do {
                let run: ActiveHermesRun
                if let savedActiveRun {
                    run = savedActiveRun
                } else if let savedPendingRun {
                    run = try await client.startRun(savedPendingRun)
                    pendingRun = nil
                    activeRun = run
                    persist()
                } else {
                    sending = false
                    runStatusText = nil
                    return
                }
                try await client.stopRun(run.runID)
                runStatusText = "Stopping on your Mac…"
                await poll(run, client: client)
            } catch {
                runStatusText = "Stop failed; reconnecting to the run on your Mac…"
                if let savedActiveRun {
                    await observe(
                        savedActiveRun,
                        client: client,
                        triesEventStream: false
                    )
                } else if let savedPendingRun {
                    await dispatchAndObserve(savedPendingRun, client: client)
                }
            }
        }
    }

    func stopRemote(sessionID: String) {
        guard activeLane.usesCantripRemote,
              remote.selectedSession?.id == sessionID,
              remote.selectedSession?.isStreaming == true,
              !remote.isMutating else { return }
        remoteSpeechActive = false
        remoteSpeechBaseline.removeAll()
        remoteSpeechTargetID = nil
        voice.stopSpeaking()
        runStatusText = "Stopping Cantrip…"
        Task { [weak self] in
            guard let self else { return }
            _ = await self.remote.stop(sessionID: sessionID)
            self.syncRemoteTranscript()
        }
    }

    func newConversation() {
        guard !isTabLocked else {
            tabActionError = ChatTabError.locked.localizedDescription
            return
        }
        if activeLane.usesCantripRemote {
            guard !remote.isMutating else { return }
            Task { [weak self] in
                guard let self else { return }
                _ = await self.remote.newConversation()
                self.syncRemoteTranscript()
            }
            return
        }
        guard !sending else { return }
        turns.removeAll()
        conversationID = UUID().uuidString
        pendingRun = nil
        activeRun = nil
        tabMetadata = ChatTabMetadata()
        ChatStore.clear(for: activeLane, serverID: chatStorageID)
    }

    func switchLane(to lane: ExecutionLane) {
        guard lane != activeLane, !sending else { return }
        if activeLane.usesCantripRemote {
            remoteSpeechActive = false
            voice.stopSpeaking()
        } else {
            persist()
        }
        activeLane = lane
        tabMetadata = ChatTabMetadata()
        remoteIsStreaming = false
        runStatusText = nil
        if lane.usesCantripRemote {
            pendingRun = nil
            activeRun = nil
            gatewayIdentity = nil
            conversationID = UUID().uuidString
            // A switch the remote already shows (the Mac's sidebar selects first) keeps its
            // conversation on screen instead of blanking it until the select below returns.
            if remote.selectedSession != nil, remote.isHomeSelected == (lane == .home) {
                syncRemoteTranscript()
            } else {
                turns = []
            }
            Task { [weak self] in
                guard let self else { return }
                if lane == .home {
                    await self.remote.selectHome()
                } else {
                    await self.remote.selectRegularSession()
                }
                guard self.activeLane == lane else { return }
                self.syncRemoteTranscript()
            }
            return
        }
        chatStorageID = env.chatStorageID
        let snapshot = ChatStore.load(for: lane, serverID: chatStorageID)
        turns = snapshot.turns
        gatewayIdentity = env.gatewayIdentity
        if let storedGateway = snapshot.gatewayIdentity,
           storedGateway != gatewayIdentity {
            turns = []
            conversationID = UUID().uuidString
            pendingRun = nil
            activeRun = nil
        } else {
            tabMetadata = snapshot.tabMetadata ?? ChatTabMetadata()
            conversationID = snapshot.conversationID ?? UUID().uuidString
            pendingRun = snapshot.pendingRun
            activeRun = snapshot.activeRun
        }
        sending = pendingRun != nil || activeRun != nil
        if sending {
            runStatusText = "Reconnecting to the run on your Mac…"
            resumeActiveRun()
        } else {
            runStatusText = nil
        }
    }

    func gatewayDidChange() {
        guard !activeLane.usesCantripRemote else { return }
        guard !sending,
              gatewayIdentity != env.gatewayIdentity || chatStorageID != env.chatStorageID else { return }
        persist()
        cancelObservation()
        leaveVoiceMode()
        chatStorageID = env.chatStorageID
        gatewayIdentity = env.gatewayIdentity
        let snapshot = ChatStore.load(for: activeLane, serverID: chatStorageID)
        let matchesGateway = snapshot.gatewayIdentity == nil
            || snapshot.gatewayIdentity == gatewayIdentity
        turns = matchesGateway ? snapshot.turns : []
        conversationID = matchesGateway ? snapshot.conversationID ?? UUID().uuidString : UUID().uuidString
        pendingRun = matchesGateway ? snapshot.pendingRun : nil
        activeRun = matchesGateway ? snapshot.activeRun : nil
        tabMetadata = matchesGateway ? snapshot.tabMetadata ?? ChatTabMetadata() : ChatTabMetadata()
        sending = pendingRun != nil || activeRun != nil
        runStatusText = sending ? "Reconnecting to the run on your Mac..." : nil
        if sending { resumeActiveRun() }
    }

    func apply(_ ev: HermesStreamEvent, to turnID: UUID) {
        guard let index = turnIndex(turnID) else { return }
        switch ev {
        case .textDelta(let t):
            turns[index].text += t
        case .finalText(let t):
            turns[index].text = t
        case .toolStarted(let id, let name):
            turns[index].tools.append(ToolActivity(id: id, name: name))
        case .toolCompleted(let id):
            if let i = toolIndex(id, in: index) {
                turns[index].tools[i].done = true
            }
        case .approvalRequested(let approval):
            turns[index].approval = approval
            persist()
        case .approvalResponded:
            turns[index].approval = nil
            persist()
        case .completed:
            break
        case .failed(let m):
            turns[index].error = m
        }
    }

    /// Run events currently omit call IDs on completion, so fall back to the
    /// most recent unfinished tool when no exact ID exists.
    func toolIndex(_ id: String, in idx: Int) -> Int? {
        if let i = turns[idx].tools.firstIndex(where: { $0.id == id }) { return i }
        return turns[idx].tools.lastIndex(where: { !$0.done })
    }
}
