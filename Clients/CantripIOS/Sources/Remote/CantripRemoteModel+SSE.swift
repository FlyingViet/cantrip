import Foundation

@MainActor
extension CantripRemoteModel {
    private static let sseReconnectBackoff: [TimeInterval] = [2, 4, 8, 15, 30]

    /// True when an SSE event stream is actively connected for the currently selected session.
    var isSSEActiveForSelectedSession: Bool {
        guard let selectedSessionID, let connected = sseConnectedSessionID else { return false }
        return connected == selectedSessionID
    }

    func stopSSEStream(clearUnsupported: Bool = false) {
        finishLiveText()
        sseTask?.cancel()
        sseTask = nil
        sseTextFlushTask?.cancel()
        sseTextFlushTask = nil
        ssePendingTextSessionID = nil
        sseTargetSessionID = nil
        sseConnectedSessionID = nil
        liveStreamingText.clear()
        if clearUnsupported {
            sseUnsupportedForPairing = false
            sseLastEventIDBySession.removeAll()
            unreconciledSSEMessageIDsBySession.removeAll()
        }
    }

    /// Ensures one live SSE stream is attached to the active session when the host advertises
    /// `supportsSSE == true` and an HTTP(S) transport is available; falls back seamlessly to
    /// `?afterMessageID=` polling on LAN-only routes, disconnects, or older hosts.
    func syncSSEForActiveSession() {
        guard appIsActive,
              isConfigured,
              !sseUnsupportedForPairing,
              let sessionID = selectedSessionID,
              let token,
              selectedSession?.supportsSSE == true,
              let streamBaseURL = sseBaseURL() else {
            if sseTask != nil { stopSSEStream() }
            return
        }
        let targetKey = "\(configurationGeneration):\(sessionID):\(streamBaseURL.absoluteString)"
        if sseTargetSessionID == targetKey, sseTask != nil { return }

        stopSSEStream()
        sseTargetSessionID = targetKey
        let generation = configurationGeneration
        let access = scopedAccessToken
        let isHome = isHomeSelected || sessionID == homeSummary?.id || sessionID == CantripHomeIdentity.sessionID
        let isFamiliar = isFamiliarSelected || sessionID == familiarSummary?.id || sessionID == CantripFamiliarIdentity.sessionID
        let path: String
        if isHome {
            path = "/api/v1/home/events"
        } else if isFamiliar {
            path = "/api/v1/home/familiar/events"
        } else {
            path = "/api/v1/sessions/\(sessionID)/events"
        }

        sseTask = Task { [weak self] in
            var attempt = 0
            while !Task.isCancelled {
                guard let self,
                      self.appIsActive,
                      generation == self.configurationGeneration,
                      self.selectedSessionID == sessionID else {
                    return
                }
                let lastID = self.sseLastEventIDBySession[sessionID]
                    ?? (self.detailCache[sessionID]?.supportsSeqSync == true
                        ? self.detailCache[sessionID]?.latestSeq.map(String.init)
                        : nil)
                let anchorID = self.deltaAnchorMessageID(for: sessionID)
                do {
                    let req = try CantripSSEClient.makeRequest(
                        baseURL: streamBaseURL,
                        path: path,
                        token: token,
                        lastEventID: lastID,
                        afterMessageID: anchorID,
                        accessToken: access
                    )
                    let stream = CantripSSEClient.stream(request: req, urlSession: self.urlSession) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, generation == self.configurationGeneration,
                                  self.selectedSessionID == sessionID else { return }
                            self.sseConnectedSessionID = sessionID
                        }
                    }
                    for try await event in stream {
                        guard !Task.isCancelled, generation == self.configurationGeneration else { return }
                        attempt = 0
                        if let eventID = event.eventID {
                            self.sseLastEventIDBySession[sessionID] = eventID
                        }
                        self.applySSEEvent(event, expectedSessionID: sessionID)
                    }
                    self.sseConnectedSessionID = nil
                } catch CantripSSEStreamError.unsupported {
                    self.finishLiveText()
                    self.sseConnectedSessionID = nil
                    self.sseUnsupportedForPairing = true
                    return
                } catch is CancellationError {
                    self.sseConnectedSessionID = nil
                    return
                } catch {
                    self.sseConnectedSessionID = nil
                }

                guard !Task.isCancelled, self.appIsActive, generation == self.configurationGeneration else { return }
                self.finishLiveText()
                let delay = Self.sseReconnectBackoff[min(attempt, Self.sseReconnectBackoff.count - 1)]
                attempt += 1
                // check:allow-timer: bounded exponential backoff for SSE stream reconnect (polling covers gap)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
    }

    private func sseBaseURL() -> URL? {
        if let active = activeTransport {
            switch active {
            case .remote(let url), .fallbackRemote(let url):
                return url
            case .lan:
                // Prefer primary remote URL if available; otherwise LAN stays on fast 2ms delta polling.
                return baseURL
            }
        }
        return baseURL ?? fallbackBaseURL
    }

    /// Applies one decoded SSE event directly into `detailCache` and `selectedSession`, preserving
    /// zero duplicate/dropped tokens and triggering delta reconciliation on gaps or turn completion.
    func applySSEEvent(_ event: CantripSSEEvent, expectedSessionID: String) {
        switch event {
        case .textDelta(_, let payload):
            #if DEBUG && os(iOS)
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.setStreamingActive(true)
            }
            #endif
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            var messages = session.transcript
            let previousMessageCount = messages.count
            if let idx = messages.lastIndex(where: { $0.id == payload.messageID }) {
                switch CantripSSETextMerge.apply(existing: messages[idx].text, delta: payload.delta, offset: payload.offset) {
                case .applied(let updated):
                    messages[idx].text = updated
                case .duplicate:
                    return
                case .gapDetected:
                    unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(payload.messageID)
                    requestRefresh()
                    return
                }
            } else if payload.offset == 0 {
                messages.append(CantripRemoteMessage(
                    id: payload.messageID,
                    role: "assistant",
                    text: payload.delta,
                    thinking: "",
                    author: nil,
                    activities: [],
                    apps: nil
                ))
            } else {
                unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(payload.messageID)
                requestRefresh()
                return
            }
            unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(payload.messageID)
            session.messages = messages
            session.isStreaming = true
            let live = messages.last(where: \.isAssistantReply)
            let isPureInPlaceAppend = messages.count == previousMessageCount
                && payload.offset > 0
                && live?.id == payload.messageID
                && selectedSessionID == session.id
                && selectedSession?.id == session.id
                && selectedSession?.isStreaming == true
            if isPureInPlaceAppend, let live {
                commitSSETextMutation(session, message: live)
            } else {
                lastSSETextPublishTime = ProcessInfo.processInfo.systemUptime
                commitSSEMutation(session)
                if selectedSessionID == session.id, let live, live.id == payload.messageID {
                    liveStreamingText.set(live.presentedText, for: live.id)
                }
            }

        case .thinkingSummary(_, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            var messages = session.transcript
            if let idx = messages.lastIndex(where: { $0.id == payload.messageID }) {
                var steps = messages[idx].reasoning ?? []
                if let existingIdx = steps.firstIndex(where: { $0.number == payload.stepNumber }) {
                    steps[existingIdx] = CantripRemoteReasoningStep(
                        title: payload.title,
                        text: steps[existingIdx].text,
                        number: payload.stepNumber,
                        timestamp: steps[existingIdx].timestamp
                    )
                } else {
                    steps.append(CantripRemoteReasoningStep(
                        title: payload.title,
                        text: "",
                        number: payload.stepNumber
                    ))
                }
                messages[idx].reasoning = steps
                messages[idx].reasoningBytes = max(messages[idx].reasoningBytes ?? 0, payload.reasoningBytes)
                session.messages = messages
                session.isStreaming = true
                if session.status == nil || session.status?.isEmpty == true {
                    session.status = payload.title
                }
                commitSSEMutation(session)
            }

        case .stepDelta(_, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            var messages = session.transcript
            guard let msgIdx = messages.lastIndex(where: { $0.id == payload.messageID }) else { return }
            var activities = messages[msgIdx].activities
            if let actIdx = activities.firstIndex(where: { $0.id == payload.id }) {
                let existing = activities[actIdx]
                activities[actIdx] = CantripRemoteActivity(
                    id: existing.id,
                    title: payload.title.isEmpty ? existing.title : payload.title,
                    toolName: payload.toolName.isEmpty ? existing.toolName : payload.toolName,
                    state: payload.state,
                    input: existing.input,
                    output: existing.output,
                    detailBytes: existing.detailBytes,
                    browser: existing.browser,
                    startedAt: existing.startedAt,
                    finishedAt: existing.finishedAt
                )
            } else {
                activities.append(CantripRemoteActivity(
                    id: payload.id,
                    title: payload.title,
                    toolName: payload.toolName,
                    state: payload.state,
                    input: nil,
                    output: nil
                ))
            }
            messages[msgIdx].activities = activities
            session.messages = messages
            session.isStreaming = true
            if payload.state == "running", !payload.title.isEmpty {
                session.status = payload.title
            }
            commitSSEMutation(session)

        case .status(_, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            let changed = session.isStreaming != payload.isStreaming
                || session.status != payload.status
                || session.queuedCount != payload.queuedCount
            if changed {
                session.isStreaming = payload.isStreaming
                session.status = payload.status
                session.queuedCount = payload.queuedCount
                commitSSEMutation(session)
            }
            // If host reports a newer tail message OR a different text length (including shorter
            // post-strip text after protocol/card removal), trigger one delta reconcile.
            if let latestID = payload.latestMessageID {
                let localLast = session.transcript.last
                if localLast?.id != latestID || (payload.latestTextLength ?? localLast?.text.count) != localLast?.text.count {
                    unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(latestID)
                    requestRefresh()
                }
            }

        case .turnComplete(_, let payload):
            #if DEBUG && os(iOS)
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.setStreamingActive(false)
            }
            #endif
            guard payload.sessionID == expectedSessionID else { return }
            if let mid = payload.messageID {
                unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(mid)
            }
            if var session = detailCache[expectedSessionID] ?? selectedSession,
               session.id == expectedSessionID {
                session.isStreaming = payload.isStreaming
                session.queuedCount = payload.queuedCount
                if !payload.isStreaming { session.status = nil }
                commitSSEMutation(session)
            }
            // Coalesced reconciliation poll (never dropped if a refresh or queued-message POST is in flight).
            requestRefresh()

        case .messageUpdated(_, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(payload.messageID)
            if var session = detailCache[expectedSessionID] ?? selectedSession,
               session.id == expectedSessionID {
                session.isStreaming = payload.isStreaming
                session.queuedCount = payload.queuedCount
                commitSSEMutation(session)
            }
            requestRefresh()

        case .sessionsStatus(let payload):
            applySSESessionsStatus(payload)

        case .homeRevisions(let revisions):
            applySSEHomeRevisions(revisions)
        }
    }

    private func applySSESessionsStatus(_ payload: CantripSSEEvent.SessionsStatusUpdate) {
        let incomingByID = Dictionary(uniqueKeysWithValues: payload.sessions.map { ($0.id, $0) })
        // Private Local is intentionally excluded from shared SSE `sessionsStatus` broadcasts.
        let existingPublicIDs = Set(
            sessions
                .filter { $0.isLocalPrivate != true && !CantripPrivateLocalIdentity.isPrivateLocal($0.id) }
                .map(\.id)
        )
        let incomingIDs = Set(incomingByID.keys)

        // Update matching sidebar tabs in-place without firing an HTTP poll.
        if !sessions.isEmpty {
            var updated = sessions
            var changed = false
            for idx in updated.indices {
                guard let status = incomingByID[updated[idx].id] else { continue }
                if applySessionStatusEntry(status, to: &updated[idx]) {
                    changed = true
                }
            }
            if changed {
                sessions = updated
            }
        }
        if let homeEntry = payload.home, var home = homeSummary, home.id == homeEntry.id {
            if applySessionStatusEntry(homeEntry, to: &home) {
                homeSummary = home
            }
        }
        if let famEntry = payload.familiar, var fam = familiarSummary, fam.id == famEntry.id {
            if applySessionStatusEntry(famEntry, to: &fam) {
                familiarSummary = fam
            }
        }
        liveStatus?.refreshIfDue(
            anyStreaming: sessions.contains { $0.isStreaming }
                || homeSummary?.isStreaming == true
                || selectedSession?.isStreaming == true
        )
        // If a non-private tab was added or closed on the Mac, run a single `/api/v1/sessions` fetch for full titles/sections.
        if !existingPublicIDs.isEmpty, existingPublicIDs != incomingIDs {
            Task { [weak self] in await self?.refresh() }
        }
    }

    private func applySessionStatusEntry(
        _ entry: CantripSSEEvent.SessionStatusEntry,
        to session: inout CantripRemoteSession
    ) -> Bool {
        var changed = false
        if session.isStreaming != entry.isStreaming {
            session.isStreaming = entry.isStreaming
            changed = true
        }
        if session.queuedCount != entry.queuedCount {
            session.queuedCount = entry.queuedCount
            changed = true
        }
        let nextPending = entry.pendingInputCount > 0 ? entry.pendingInputCount : nil
        if (session.pendingInputCount ?? 0) != entry.pendingInputCount {
            session.pendingInputCount = nextPending
            changed = true
        }
        let nextWaiting: Bool? = entry.isWaiting ? true : nil
        if (session.isWaiting ?? false) != entry.isWaiting {
            session.isWaiting = nextWaiting
            changed = true
        }
        let nextWaitCount: Int? = entry.activeWaitCount > 0 ? entry.activeWaitCount : nil
        if (session.activeWaitCount ?? 0) != entry.activeWaitCount {
            session.activeWaitCount = nextWaitCount
            changed = true
        }
        if let rev = entry.historyRevision, !rev.isEmpty, session.historyRevision != rev {
            session.historyRevision = rev
            changed = true
        }
        if let seq = entry.latestSeq, seq > 0, (session.latestSeq ?? 0) < seq {
            session.latestSeq = seq
            changed = true
        }
        if let status = entry.status, session.status != status {
            session.status = status
            changed = true
        } else if !entry.isStreaming, entry.status == nil, session.status != nil {
            session.status = nil
            changed = true
        }
        return changed
    }

    private func applySSEHomeRevisions(_ revisions: CantripHomeSectionRevisions) {
        let previous = hostHomeRevisions
        observeHostHomeRevisions(revisions)
        guard previous != revisions else { return }

        // Only trigger targeted HTTP fetches when a currently visible Home section actually changed;
        // off-screen sections stay dirty in `hostHomeRevisions` and lazy-load on open.
        let visibleTasksChanged = homeTasksViewers > 0 && (
            (revisions.tasks != nil && syncedHomeRevisions.tasks != revisions.tasks)
                || (revisions.views != nil && syncedHomeRevisions.views != revisions.views)
                || (revisions.goals != nil && syncedHomeRevisions.goals != revisions.goals)
                || (revisions.decisions != nil && syncedHomeRevisions.decisions != revisions.decisions)
                || (revisions.leases != nil && syncedHomeRevisions.leases != revisions.leases)
                || (revisions.liveCards != nil && syncedHomeRevisions.liveCards != revisions.liveCards)
        )
        let visibleArtifactsChanged = homeArtifactsViewers > 0
            && revisions.artifacts != nil && syncedHomeRevisions.artifacts != revisions.artifacts
        let visibleSpacesChanged = (homeSpacesViewers > 0 || homeInspectorViewers > 0 || isFamiliarSelected)
            && revisions.spaces != nil && syncedHomeRevisions.spaces != revisions.spaces
        let visibleInspectorAutonomyChanged = homeInspectorViewers > 0 && (
            (revisions.goals != nil && syncedHomeRevisions.goals != revisions.goals)
                || (revisions.decisions != nil && syncedHomeRevisions.decisions != revisions.decisions)
                || (revisions.leases != nil && syncedHomeRevisions.leases != revisions.leases)
        )

        if isHomeSelected, visibleTasksChanged || visibleArtifactsChanged || visibleSpacesChanged {
            Task { [weak self] in await self?.refreshHomeData() }
        } else if homeInspectorViewers > 0, visibleSpacesChanged || visibleInspectorAutonomyChanged {
            Task { [weak self] in await self?.refreshInspectorData() }
        } else if visibleSpacesChanged {
            Task { [weak self] in await self?.refreshHomeSpaces() }
        }
    }

    /// Merge every event immediately. Limit Markdown work independently of the live segment's
    /// display clock, and never wait to insert a row or show the first text.
    private func commitSSETextMutation(_ session: CantripRemoteSession, message: CantripRemoteMessage) {
        detailCache[session.id] = session
        let now = ProcessInfo.processInfo.systemUptime
        let interval: TimeInterval = message.text.utf8.count > 16_384 ? 0.10 : 0.05
        if now - lastSSETextPublishTime >= interval {
            sseTextFlushTask?.cancel()
            sseTextFlushTask = nil
            ssePendingTextSessionID = nil
            lastSSETextPublishTime = now
            liveStreamingText.set(message.presentedText, for: message.id)
            return
        }
        ssePendingTextSessionID = session.id
        guard sseTextFlushTask == nil else { return }
        let waitSec = max(0.01, interval - (now - lastSSETextPublishTime))
        sseTextFlushTask = Task { @MainActor [weak self] in
            // check:allow-timer: bound rich-text work during high-rate SSE bursts
            try? await Task.sleep(nanoseconds: UInt64(waitSec * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            self.sseTextFlushTask = nil
            self.flushPendingSSETextPublish()
        }
    }

    /// The last fast-path publish may have drained the coalescer without updating selectedSession.
    private func finishLiveText() {
        guard let id = selectedSessionID, let cached = detailCache[id],
              ssePendingTextSessionID == id ||
                liveStreamingText.text(for: cached.transcript.last(where: \.isAssistantReply)?.id) != nil else { return }
        commitSSEMutation(cached)
    }

    private func flushPendingSSETextPublish() {
        guard let pendingID = ssePendingTextSessionID else { return }
        ssePendingTextSessionID = nil
        sseTextFlushTask?.cancel()
        sseTextFlushTask = nil
        guard let cached = detailCache[pendingID] else { return }
        lastSSETextPublishTime = ProcessInfo.processInfo.systemUptime
        if selectedSessionID == cached.id,
           selectedSession?.id == cached.id,
           selectedSession?.isStreaming == true,
           selectedSession?.transcript.count == cached.transcript.count,
           let lastMsg = cached.transcript.last(where: \.isAssistantReply) {
            liveStreamingText.set(lastMsg.presentedText, for: lastMsg.id)
        } else {
            commitSSEMutation(cached)
        }
    }

    private func commitSSEMutation(_ session: CantripRemoteSession) {
        if ssePendingTextSessionID == session.id {
            ssePendingTextSessionID = nil
            sseTextFlushTask?.cancel()
            sseTextFlushTask = nil
        }
        if selectedSessionID == session.id { liveStreamingText.clear() }
        detailCache[session.id] = session
        if selectedSessionID == session.id, selectedSession != session {
            selectedSession = session
            transcriptRevision += 1
            onTranscriptRevisionDidChange?()
        }
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            let existing = sessions[idx]
            let sidebarChanged = existing.isStreaming != session.isStreaming
                || existing.queuedCount != session.queuedCount
                || existing.status != session.status
                || existing.title != session.title
                || existing.pendingInputCount != session.pendingInputCount
                || existing.isWaiting != session.isWaiting
                || existing.activeWaitCount != session.activeWaitCount
            if sidebarChanged {
                sessions[idx] = session
            }
        }
    }
}
