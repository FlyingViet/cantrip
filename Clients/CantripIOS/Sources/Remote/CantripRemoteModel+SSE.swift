import Foundation

private extension CantripRemoteMessage {
    // The expanded view and the collapsed header both consume the chronological timeline.
    // On older hosts, order untimed frames after the saved tail, not at turn creation.
    mutating func mergeProgress(_ update: CantripTurnActivityEvent, timestamp: TimeInterval?) {
        var events = activityTimeline ?? []
        let next = (events.last?.sequence ?? 0) &+ 1
        let at = max(timestamp ?? 0, events.last?.timelineAt ?? createdAt ?? 0)
        var event = update
        if let index = events.lastIndex(where: { $0.id == update.id }) {
            let existing = events[index]
            guard existing.title != update.title || existing.state != update.state else { return }
            event = existing
            event.title = update.title
            event.state = update.state
            if let tool = update.toolName { event.toolName = tool }
            // Match the host: only a completion moves an existing step in the timeline.
            if !existing.isActive || event.isActive {
                events[index] = event
                activityTimeline = events
                return
            }
            events.remove(at: index)
        }
        event.timelineAt = at
        event.sequence = next
        if event.kind != "reasoning" {
            event.finishedAt = event.isActive ? nil : timestamp
            if let start = event.startedAt, let end = event.finishedAt { event.durationSeconds = max(0, end - start) }
        }
        events.append(event)
        activityTimeline = events
    }
}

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
                let snapshot = self.detailCache[sessionID]
                let lastSeq = max(self.sseLastEventIDBySession[sessionID].flatMap(UInt64.init) ?? 0,
                                  snapshot?.supportsSeqSync == true ? snapshot?.latestSeq ?? 0 : 0)
                let anchorID = self.deltaAnchorMessageID(for: sessionID)
                var proof: CantripClusterProof?
                do {
                    proof = try await CantripClusterFollower.following(token)?.proof(for: .remote(streamBaseURL))
                    let req = try CantripSSEClient.makeRequest(
                        baseURL: streamBaseURL,
                        path: path,
                        token: token,
                        lastEventID: lastSeq > 0 ? String(lastSeq) : nil,
                        afterMessageID: anchorID,
                        accessToken: access,
                        proof: proof
                    )
                    let stream = CantripSSEClient.stream(request: req, urlSession: self.urlSession) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self, generation == self.configurationGeneration,
                                  self.selectedSessionID == sessionID else { return }
                            self.sseConnectedSessionID = sessionID
                            // After a drop, polling relaxes to the heartbeat again: re-check the
                            // open tab once (a conditional read) so a prompt that opened, closed or
                            // was replaced while disconnected shows now.
                            if attempt > 0 { self.requestRefresh() }
                        }
                    }
                    for try await event in stream {
                        guard !Task.isCancelled, generation == self.configurationGeneration,
                              self.selectedSessionID == sessionID else { return }
                        attempt = 0
                        if let eventID = event.eventID, let seq = UInt64(eventID),
                           seq > (self.sseLastEventIDBySession[sessionID].flatMap(UInt64.init) ?? 0) {
                            self.sseLastEventIDBySession[sessionID] = eventID
                        }
                        self.applySSEEvent(event, expectedSessionID: sessionID)
                    }
                    guard !Task.isCancelled else { return }
                    self.sseConnectedSessionID = nil
                } catch CantripSSEStreamError.unsupported {
                    guard !Task.isCancelled else { return }
                    self.finishLiveText()
                    self.sseConnectedSessionID = nil
                    self.sseUnsupportedForPairing = true
                    return
                } catch is CancellationError {
                    if !Task.isCancelled { self.sseConnectedSessionID = nil }
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.sseConnectedSessionID = nil
                    if case CantripSSEStreamError.unauthorized = error, let proof { self.clusterFollower?.forget(proof) }
                    // The next poll may be a minute off, and another device may take over well before that.
                    if self.clusterFollower?.saved?.main == true { self.requestRefresh() }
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
        if clusterFollower?.isAway == true { return currentBaseURL }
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
        guard selectedSessionID == expectedSessionID else { return }
        switch event {
        case .textDelta(_, let payload):
            #if DEBUG && os(iOS)
            if CantripSmoothnessProbe.isEnabled {
                CantripSmoothnessProbe.shared.setStreamingActive(true)
            }
            #endif
            guard payload.sessionID == expectedSessionID else { return }
            if holdForSSEResync(payload, sessionID: expectedSessionID) { return }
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

        case .thinkingSummary(let id, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            guard acceptProgress(id, for: &session, messageID: payload.messageID) else { return }
            var messages = session.transcript
            if let idx = messages.lastIndex(where: { $0.id == payload.messageID }) {
                var steps = messages[idx].reasoning ?? []
                if let existingIdx = steps.indices.last(where: { (steps[$0].number ?? $0 + 1) == payload.stepNumber }) {
                    steps[existingIdx] = CantripRemoteReasoningStep(
                        title: payload.title.isEmpty ? steps[existingIdx].title : payload.title,
                        text: steps[existingIdx].text,
                        number: payload.stepNumber,
                        timestamp: steps[existingIdx].timestamp ?? payload.timestamp
                    )
                } else {
                    steps.append(CantripRemoteReasoningStep(
                        title: payload.title,
                        text: "",
                        number: payload.stepNumber,
                        timestamp: payload.timestamp
                    ))
                }
                messages[idx].reasoning = steps
                messages[idx].reasoningBytes = max(messages[idx].reasoningBytes ?? 0, payload.reasoningBytes)
                messages[idx].mergeProgress(.init(
                    id: "reasoning:\(payload.stepNumber)", kind: "reasoning", title: payload.title,
                    state: "completed", startedAt: payload.timestamp, finishedAt: payload.timestamp,
                    timelineAt: 0, sequence: 0, stepNumber: payload.stepNumber
                ), timestamp: payload.timestamp)
                session.messages = messages
                session.isStreaming = true
                if !payload.title.isEmpty { session.status = payload.title }
                commitSSEMutation(session)
            }

        case .stepDelta(let id, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            guard acceptProgress(id, for: &session, messageID: payload.messageID) else { return }
            var messages = session.transcript
            guard let msgIdx = messages.lastIndex(where: { $0.id == payload.messageID }) else { return }
            var activities = messages[msgIdx].activities
            let activity: CantripRemoteActivity
            if let actIdx = activities.lastIndex(where: { $0.id == payload.id }) {
                let existing = activities[actIdx]
                activity = CantripRemoteActivity(
                    id: existing.id,
                    title: payload.title.isEmpty ? existing.title : payload.title,
                    toolName: payload.toolName.isEmpty ? existing.toolName : payload.toolName,
                    state: payload.state,
                    input: existing.input,
                    output: existing.output,
                    detailBytes: existing.detailBytes,
                    browser: existing.browser,
                    startedAt: existing.startedAt,
                    finishedAt: payload.state == "running" ? nil : existing.finishedAt ?? payload.timestamp
                )
                activities[actIdx] = activity
            } else {
                activity = CantripRemoteActivity(
                    id: payload.id,
                    title: payload.title,
                    toolName: payload.toolName,
                    state: payload.state,
                    input: nil,
                    output: nil,
                    startedAt: payload.state == "running" ? payload.timestamp : nil,
                    finishedAt: payload.state == "running" ? nil : payload.timestamp
                )
                activities.append(activity)
            }
            messages[msgIdx].activities = activities
            let kind: String
            if messages[msgIdx].builds?.contains(where: { $0.id == payload.id }) == true {
                kind = "build"
            } else if messages[msgIdx].subagents?.contains(where: { $0.id == payload.id }) == true {
                kind = "subagent"
            } else {
                kind = "step"
            }
            messages[msgIdx].mergeProgress(.init(
                id: "\(kind):\(payload.id)", kind: kind, title: activity.title,
                detail: activity.input, state: activity.state, startedAt: activity.startedAt,
                finishedAt: activity.finishedAt, timelineAt: 0, sequence: 0, toolName: activity.toolName,
                logText: activity.output, activityID: activity.id, detailBytes: activity.detailBytes
            ), timestamp: payload.timestamp)
            session.messages = messages
            session.isStreaming = true
            if !activity.title.isEmpty {
                session.status = activity.title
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
                } else if (payload.historyRevision != nil && payload.historyRevision != session.historyRevision)
                            || (payload.latestSeq ?? 0) > max(session.latestSeq ?? 0, session.liveProgressSeq ?? 0) {
                    let owner = session.transcript.last(where: \.isAssistantReply)?.id ?? latestID
                    unreconciledSSEMessageIDsBySession[expectedSessionID, default: []].insert(owner)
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

        case .resync(let payload):
            guard payload.sessionID == expectedSessionID else { return }
            beginSSEResync(for: expectedSessionID, messageID: payload.streamingMessageID)

        case .sessionsStatus(let payload):
            applySSESessionsStatus(payload)

        case .homeRevisions(let revisions):
            applySSEHomeRevisions(revisions)
        }
    }

    /// Shows the tab from one batched snapshot (the delta endpoint, which includes the partial text
    /// of a reply still being written) instead of a frame-by-frame replay. Live text that arrives
    /// meanwhile waits in a buffer and is merged by offset once the snapshot is in, so nothing is
    /// dropped or repeated.
    func beginSSEResync(for sessionID: String, messageID: String?) {
        if let cached = detailCache[sessionID], !cached.transcript.isEmpty {
            var pending = unreconciledSSEMessageIDsBySession[sessionID] ?? []
            if let messageID { pending.insert(messageID) }
            if let tail = cached.transcript.last(where: \.isAssistantReply) ?? cached.transcript.last {
                pending.insert(tail.id)
            }
            unreconciledSSEMessageIDsBySession[sessionID] = pending
        } else {
            forceFullResyncSessionIDs.insert(sessionID)
        }
        if sseResyncBuffers[sessionID] == nil {
            sseResyncBuffers[sessionID] = (Date(), [])
        }
        requestRefresh()
    }

    /// True when `delta` was held for a pending resync snapshot.
    private func holdForSSEResync(_ delta: CantripSSEEvent.TextDelta, sessionID: String) -> Bool {
        guard var held = sseResyncBuffers[sessionID] else { return false }
        // A snapshot that never lands must not freeze the reply: fall back to live merging.
        if Date().timeIntervalSince(held.startedAt) > 15 || held.deltas.count >= 4_000 {
            finishSSEResync(for: sessionID)
            return false
        }
        held.deltas.append(delta)
        sseResyncBuffers[sessionID] = held
        return true
    }

    /// Applies text held during a resync, after the snapshot (or its failure). Offsets make
    /// deltas the snapshot already contains no-ops, and a real gap asks for another refresh.
    func finishSSEResync(for sessionID: String) {
        guard let held = sseResyncBuffers.removeValue(forKey: sessionID) else { return }
        for delta in held.deltas {
            applySSEEvent(.textDelta(id: nil, delta), expectedSessionID: sessionID)
        }
    }

    private func acceptProgress(_ id: String?, for session: inout CantripRemoteSession, messageID: String) -> Bool {
        let seq = id.flatMap(UInt64.init)
        if let seq, seq <= max(session.latestSeq ?? 0, session.liveProgressSeq ?? 0) { return false }
        guard let owner = session.transcript.last(where: { $0.id == messageID }) else {
            if forceFullResyncSessionIDs.insert(session.id).inserted { requestRefresh() }
            return false
        }
        guard owner.isAssistantReply, owner.completedAt == nil else { return false }
        if let seq { session.liveProgressSeq = seq }
        return true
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
            var change = CantripListedRowChange.none
            for idx in updated.indices {
                guard let status = incomingByID[updated[idx].id] else { continue }
                change = max(change, Self.applySessionStatusEntry(status, to: &updated[idx]))
            }
            switch change {
            case .visible: sessions = updated
            // Only sequence numbers and revisions moved: kept, with nothing to redraw.
            case .bookkeeping: keepListBookkeeping { sessions = updated }
            case .none: break
            }
        }
        if let homeEntry = payload.home, var home = homeSummary, home.id == homeEntry.id {
            switch Self.applySessionStatusEntry(homeEntry, to: &home) {
            case .visible: homeSummary = home
            case .bookkeeping: keepListBookkeeping { homeSummary = home }
            case .none: break
            }
        }
        if let famEntry = payload.familiar, var fam = familiarSummary, fam.id == famEntry.id {
            switch Self.applySessionStatusEntry(famEntry, to: &fam) {
            case .visible: familiarSummary = fam
            case .bookkeeping: keepListBookkeeping { familiarSummary = fam }
            case .none: break
            }
        }
        liveStatus?.refreshIfDue(
            anyStreaming: sessions.contains { $0.isStreaming }
                || homeSummary?.isStreaming == true
                || selectedSession?.isStreaming == true
        )
        reconcileOpenTabInputs(payload, incomingByID: incomingByID)
        // If a non-private tab was added or closed on the Mac, run a single `/api/v1/sessions` fetch for full titles/sections.
        if !existingPublicIDs.isEmpty, existingPublicIDs != incomingIDs {
            Task { [weak self] in await self?.refresh() }
        }
    }

    /// A question or approval that opens (or closes) on the tab on screen reaches SSE only as that
    /// tab's `pendingInputCount`; the prompt itself comes with the tab's detail. With SSE healthy,
    /// polling relaxes to a 45 s heartbeat, so without this the prompt stayed hidden until the
    /// heartbeat or a tab switch. Also covers the first `sessionsStatus` after a reconnect.
    private func reconcileOpenTabInputs(
        _ payload: CantripSSEEvent.SessionsStatusUpdate,
        incomingByID: [String: CantripSSEEvent.SessionStatusEntry]
    ) {
        guard let selected = selectedSession, selected.id == selectedSessionID else { return }
        let entry = incomingByID[selected.id]
            ?? [payload.home, payload.familiar].compactMap { $0 }.first { $0.id == selected.id }
        guard let entry else { return }
        let shown = selected.pendingInputs?.count
            ?? (inputContext?.sessionID == selected.id ? inputContext?.requests.count : nil)
            ?? selected.pendingInputCount ?? 0
        // Coalesced; once the detail lands, `shown` matches and this stops.
        guard shown != entry.pendingInputCount else { return }
        requestRefresh()
    }

    /// Brings a listed row up to a status entry, and says what kind of change that was: one a
    /// view shows (`visible`), or only the revision and sequence number the sync keeps in the row.
    static func applySessionStatusEntry(
        _ entry: CantripSSEEvent.SessionStatusEntry,
        to session: inout CantripRemoteSession
    ) -> CantripListedRowChange {
        var change = CantripListedRowChange.none
        if session.isStreaming != entry.isStreaming {
            session.isStreaming = entry.isStreaming
            change = .visible
        }
        if session.queuedCount != entry.queuedCount {
            session.queuedCount = entry.queuedCount
            change = .visible
        }
        let nextPending = entry.pendingInputCount > 0 ? entry.pendingInputCount : nil
        if (session.pendingInputCount ?? 0) != entry.pendingInputCount {
            session.pendingInputCount = nextPending
            change = .visible
        }
        let nextWaiting: Bool? = entry.isWaiting ? true : nil
        if (session.isWaiting ?? false) != entry.isWaiting {
            session.isWaiting = nextWaiting
            change = .visible
        }
        let nextWaitCount: Int? = entry.activeWaitCount > 0 ? entry.activeWaitCount : nil
        if (session.activeWaitCount ?? 0) != entry.activeWaitCount {
            session.activeWaitCount = nextWaitCount
            change = .visible
        }
        let nextChecksDetail = entry.checksRunning ? entry.checksDetail : nil
        if (session.checksRunning ?? false) != entry.checksRunning || session.checksDetail != nextChecksDetail {
            session.checksRunning = entry.checksRunning ? true : nil
            session.checksDetail = nextChecksDetail
            change = .visible
        }
        if let rev = entry.historyRevision, !rev.isEmpty, session.historyRevision != rev {
            session.historyRevision = rev
            change = max(change, .bookkeeping)
        }
        if let seq = entry.latestSeq, seq > 0, (session.latestSeq ?? 0) < seq {
            session.latestSeq = seq
            change = max(change, .bookkeeping)
        }
        if let status = entry.status, session.status != status {
            session.status = status
            change = .visible
        } else if !entry.isStreaming, entry.status == nil, session.status != nil {
            session.status = nil
            change = .visible
        }
        return change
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
                || existing.checksRunning != session.checksRunning
                || existing.checksDetail != session.checksDetail
            if sidebarChanged {
                sessions[idx] = session
            }
        }
    }
}

/// What a status entry changed in a row of the tab list.
enum CantripListedRowChange: Int, Comparable {
    case none
    /// `historyRevision` or `latestSeq`: what the sync compares, and no view shows.
    case bookkeeping
    case visible

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
