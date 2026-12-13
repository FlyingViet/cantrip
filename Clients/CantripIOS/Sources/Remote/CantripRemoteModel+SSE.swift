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
        sseTask?.cancel()
        sseTask = nil
        sseTargetSessionID = nil
        sseConnectedSessionID = nil
        if clearUnsupported {
            sseUnsupportedForPairing = false
            sseLastEventIDBySession.removeAll()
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
            guard payload.sessionID == expectedSessionID else { return }
            guard var session = detailCache[expectedSessionID] ?? selectedSession,
                  session.id == expectedSessionID else { return }
            var messages = session.transcript
            if let idx = messages.lastIndex(where: { $0.id == payload.messageID }) {
                switch CantripSSETextMerge.apply(existing: messages[idx].text, delta: payload.delta, offset: payload.offset) {
                case .applied(let updated):
                    messages[idx].text = updated
                case .duplicate:
                    return
                case .gapDetected:
                    Task { [weak self] in await self?.refresh() }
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
                Task { [weak self] in await self?.refresh() }
                return
            }
            session.messages = messages
            session.isStreaming = true
            commitSSEMutation(session)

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
            // If host reports a newer revision or longer tail on connect, trigger one delta reconcile.
            if let latestID = payload.latestMessageID {
                let localLast = session.transcript.last
                if localLast?.id != latestID || (payload.latestTextLength ?? 0) > (localLast?.text.count ?? 0) {
                    Task { [weak self] in await self?.refresh() }
                }
            }

        case .turnComplete(_, let payload):
            guard payload.sessionID == expectedSessionID else { return }
            if var session = detailCache[expectedSessionID] ?? selectedSession,
               session.id == expectedSessionID {
                session.isStreaming = payload.isStreaming
                session.queuedCount = payload.queuedCount
                if !payload.isStreaming { session.status = nil }
                commitSSEMutation(session)
            }
            // Run one lightweight `?afterMessageID=` reconciliation poll to pick up final cards/diffs/outbox.
            Task { [weak self] in await self?.refresh() }
        }
    }

    private func commitSSEMutation(_ session: CantripRemoteSession) {
        detailCache[session.id] = session
        if selectedSessionID == session.id, selectedSession != session {
            selectedSession = session
            transcriptRevision += 1
        }
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[idx] = session
        }
    }
}
