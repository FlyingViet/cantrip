import Foundation
import Network

/// Non-blocking Server-Sent Events (SSE) fan-out broker for live session streaming (`GET …/events`).
///
/// Design invariants:
/// - Runs strictly on its own dedicated serial `DispatchQueue` (never touches
///   `DispatchQueue.global(qos: .userInitiated)` or `RemoteControlServer.encodingQueue`).
/// - Uses HTTP/1.1 `Transfer-Encoding: chunked` + `X-Accel-Buffering: no` + periodic `: ping`
///   keepalives so Tailscale Serve and Cloudflare Tunnel flush every token immediately without
///   buffering or dropping idle connections.
/// - Enforces bounded per-subscriber queues and a global subscriber cap so slow or abandoned
///   clients are dropped cleanly and can never backpressure `ChatSession` or healthy HTTP routes.
final class RemoteSSEBroker: @unchecked Sendable {
    static let shared = RemoteSSEBroker()

    struct Frame: Sendable {
        let id: UInt64
        let event: String
        let payload: Data
        let chunk: Data
    }

    private final class Subscriber: @unchecked Sendable {
        struct PendingItem {
            let data: Data
            let broadcastKey: String?
        }

        let id = UUID()
        let sessionID: UUID
        let socket: NWConnection
        let queue: DispatchQueue
        let maxBufferedFrames: Int
        let maxBufferedBytes: Int
        var pending: [PendingItem] = []
        var pendingBytes = 0
        var sending = false
        var closed = false
        var onClose: ((UUID, UUID) -> Void)?

        init(
            sessionID: UUID,
            socket: NWConnection,
            queue: DispatchQueue,
            maxBufferedFrames: Int,
            maxBufferedBytes: Int
        ) {
            self.sessionID = sessionID
            self.socket = socket
            self.queue = queue
            self.maxBufferedFrames = maxBufferedFrames
            self.maxBufferedBytes = maxBufferedBytes
        }

        func start(headers: Data, initialChunks: [PendingItem]) {
            socket.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .failed, .cancelled:
                    self.queue.async { self.close(sendTerminator: false) }
                default:
                    break
                }
            }
            watchForPeerClose()
            enqueueRaw(headers, broadcastKey: nil)
            for item in initialChunks {
                enqueueRaw(item.data, broadcastKey: item.broadcastKey)
            }
        }

        func enqueueChunk(_ chunk: Data, broadcastKey: String? = nil) {
            enqueueRaw(chunk, broadcastKey: broadcastKey)
        }

        /// Strips any unsent queued broadcasts matching `broadcastKey` (e.g. `sessionsStatus` on
        /// private-mode activation or tab closure) so revoked metadata never drains to other streams.
        func dropPendingBroadcasts(matching broadcastKey: String) {
            guard !closed, !pending.isEmpty else { return }
            var removedBytes = 0
            pending.removeAll { item in
                guard item.broadcastKey == broadcastKey else { return false }
                removedBytes += item.data.count
                return true
            }
            if removedBytes > 0 {
                pendingBytes = max(0, pendingBytes - removedBytes)
            }
        }

        private func enqueueRaw(_ data: Data, broadcastKey: String?) {
            guard !closed else { return }
            if pending.count >= maxBufferedFrames || pendingBytes + data.count > maxBufferedBytes {
                // Slow or wedged consumer: drop subscriber cleanly rather than backpressuring host.
                close(sendTerminator: false)
                return
            }
            pending.append(PendingItem(data: data, broadcastKey: broadcastKey))
            pendingBytes += data.count
            drain()
        }

        private func drain() {
            guard !closed, !sending, !pending.isEmpty else { return }
            let next = pending.removeFirst()
            pendingBytes = max(0, pendingBytes - next.data.count)
            sending = true
            socket.send(
                content: next.data,
                contentContext: .defaultMessage,
                isComplete: false,
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    self.queue.async {
                        self.sending = false
                        if error != nil {
                            self.close(sendTerminator: false)
                            return
                        }
                        self.drain()
                    }
                }
            )
        }

        private func watchForPeerClose() {
            guard !closed else { return }
            socket.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
                guard let self else { return }
                self.queue.async {
                    guard !self.closed else { return }
                    if isComplete || error != nil {
                        self.close(sendTerminator: false)
                    } else {
                        self.watchForPeerClose()
                    }
                }
            }
        }

        func close(sendTerminator: Bool) {
            guard !closed else { return }
            closed = true
            pending.removeAll(keepingCapacity: false)
            pendingBytes = 0
            socket.stateUpdateHandler = nil
            let callback = onClose
            onClose = nil
            if sendTerminator {
                let endChunk = Data("0\r\n\r\n".utf8)
                socket.send(
                    content: endChunk,
                    contentContext: .finalMessage,
                    isComplete: true,
                    completion: .contentProcessed { [socket] _ in
                        socket.cancel()
                    }
                )
            } else {
                socket.cancel()
            }
            callback?(id, sessionID)
        }
    }

    private let stateStore: StateStore?
    private let queue = DispatchQueue(label: "cantrip.remote-sse", qos: .userInitiated)
    private let persistQueue = DispatchQueue(label: "cantrip.remote-sse.persist", qos: .utility)
    private let fallbackSeqLock = NSLock()
    private var subscribersBySession: [UUID: [UUID: Subscriber]] = [:]
    private var totalSubscribers = 0
    private var replayBySession: [UUID: [Frame]] = [:]
    /// Highest `seq` known to be missing from the replay ring (frames trimmed off its front, or
    /// published before the ring existed). The ring holds every frame above it.
    private var replayFloorBySession: [UUID: UInt64] = [:]
    private var revocationGenerations: [UUID: UInt64] = [:]
    private var fallbackEventID: UInt64 = 1
    private var keepaliveTimer: DispatchSourceTimer?
    private var lastThinkingSummaryAt: [UUID: Date] = [:]
    private var lastThinkingStepKey: [UUID: String] = [:]
    private var lastBroadcastPayload: [String: Data] = [:]

    var keepaliveInterval: TimeInterval = 15
    var maxSubscribers: Int = 64
    var maxBufferedFramesPerSubscriber: Int = 128
    var maxBufferedBytesPerSubscriber: Int = 512 * 1024
    var maxReplayFramesPerSession: Int = 64
    var maxReplayBytesPerSession: Int = 128 * 1024
    /// A reconnect further behind than this many `seq`s gets one `resync` event (the client then
    /// fetches a batched snapshot) instead of a frame-by-frame replay.
    var maxReplaySeqGap: UInt64 = 128

    init(stateStore: StateStore? = .shared) {
        self.stateStore = stateStore
    }

    var subscriberCount: Int {
        queue.sync { totalSubscribers }
    }

    func subscriberCount(for sessionID: UUID) -> Int {
        queue.sync { subscribersBySession[sessionID]?.count ?? 0 }
    }

    func replayCount(for sessionID: UUID) -> Int {
        queue.sync { replayBySession[sessionID]?.count ?? 0 }
    }

    /// Wraps a complete SSE frame in an HTTP/1.1 chunked-encoding frame.
    static func httpChunk(_ payload: Data) -> Data {
        var out = Data("\(String(payload.count, radix: 16))\r\n".utf8)
        out.append(payload)
        out.append(contentsOf: [0x0D, 0x0A])
        return out
    }

    /// Encodes a single SSE event block (`id`, `event`, `data`, blank line).
    static func sseFrame(id: UInt64, event: String, jsonObject: [String: Any]) -> Frame? {
        guard let data = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys]),
              let jsonText = String(data: data, encoding: .utf8) else {
            return nil
        }
        let body = Data("id: \(id)\nevent: \(event)\ndata: \(jsonText)\n\n".utf8)
        return Frame(id: id, event: event, payload: body, chunk: httpChunk(body))
    }

    /// Encodes an ephemeral multiplexed SSE frame WITHOUT an `id:` field so clients never
    /// overwrite their active session's durable monotonic `Last-Event-ID` `seq` cursor.
    static func broadcastChunk(event: String, payloadJSON: Data) -> Data? {
        guard let jsonText = String(data: payloadJSON, encoding: .utf8), !jsonText.isEmpty else {
            return nil
        }
        let body = Data("event: \(event)\ndata: \(jsonText)\n\n".utf8)
        return httpChunk(body)
    }

    static let pingChunk: Data = httpChunk(Data(": ping\n\n".utf8))
    static let connectedChunk: Data = httpChunk(Data(": connected\n\n".utf8))

    private func isBlocked(_ sessionID: UUID) -> Bool {
        if StateStore.isExcludedSession(sessionID) { return true }
        return stateStore?.isRevoked(sessionID) == true
    }

    private func currentRevocationGeneration(for sessionID: UUID) -> UInt64 {
        fallbackSeqLock.lock()
        defer { fallbackSeqLock.unlock() }
        return revocationGenerations[sessionID, default: 0]
    }

    /// Attaches a detached HTTP `NWConnection` as a live SSE subscriber for `sessionID`.
    /// Returns `false` if the global subscriber cap is reached or the session is private/excluded.
    @discardableResult
    func subscribe(
        sessionID: UUID,
        connection: NWConnection,
        requestID: String,
        crossOrigin: String = "",
        lastEventID: UInt64? = nil,
        initialStatus: [String: Any],
        initialBroadcasts: [(event: String, payloadJSON: Data)] = []
    ) -> Bool {
        guard !isBlocked(sessionID) else { return false }
        let headerLines = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/event-stream; charset=utf-8",
            "Cache-Control: no-cache, no-store",
            "X-Accel-Buffering: no",
            "Transfer-Encoding: chunked",
            "X-Cantrip-Request-ID: \(requestID)",
            "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer",
            "Connection: keep-alive",
        ]
        let headers = Data((headerLines.joined(separator: "\r\n") + "\r\n" + crossOrigin + "\r\n").utf8)

        let preSubscribeGen = currentRevocationGeneration(for: sessionID)
        return queue.sync {
            // Re-verify blocked/revoked status and revocation generation inside the serialized
            // broker queue to close any TOCTOU race with concurrent `disconnectAndClear`.
            guard !isBlocked(sessionID),
                  currentRevocationGeneration(for: sessionID) == preSubscribeGen else {
                return false
            }
            if totalSubscribers >= maxSubscribers {
                return false
            }
            let subscriber = Subscriber(
                sessionID: sessionID,
                socket: connection,
                queue: queue,
                maxBufferedFrames: maxBufferedFramesPerSubscriber,
                maxBufferedBytes: maxBufferedBytesPerSubscriber
            )
            subscriber.onClose = { [weak self] subID, sessID in
                self?.removeSubscriberLocked(id: subID, sessionID: sessID)
            }
            subscribersBySession[sessionID, default: [:]][subscriber.id] = subscriber
            totalSubscribers += 1
            ensureKeepaliveTimerLocked()

            var initialChunks: [Subscriber.PendingItem] = [
                Subscriber.PendingItem(data: Self.connectedChunk, broadcastKey: nil),
            ]
            var statusPayload = initialStatus
            if statusPayload["latestSeq"] == nil, let store = stateStore, !StateStore.isExcludedSession(sessionID) {
                statusPayload["latestSeq"] = store.latestSeq(for: sessionID)
            }
            let statusID: UInt64 = lastEventID ?? allocateEventID(for: sessionID)
            if let statusFrame = Self.sseFrame(id: statusID, event: "status", jsonObject: statusPayload) {
                initialChunks.append(Subscriber.PendingItem(data: statusFrame.chunk, broadcastKey: nil))
            }
            var broadcastChunks: [Subscriber.PendingItem] = []
            for broadcast in initialBroadcasts {
                if let chunk = Self.broadcastChunk(event: broadcast.event, payloadJSON: broadcast.payloadJSON) {
                    broadcastChunks.append(Subscriber.PendingItem(data: chunk, broadcastKey: broadcast.event))
                }
            }
            if let lastEventID {
                // Catch-up may use at most half of the subscriber's queue, so a long gap can never
                // overflow it (which would close the stream and start a reconnect loop).
                let fixedFrames = initialChunks.count + broadcastChunks.count + 1
                let fixedBytes = headers.count + initialChunks.reduce(0) { $0 + $1.data.count }
                    + broadcastChunks.reduce(0) { $0 + $1.data.count }
                let latestSeq = (statusPayload["latestSeq"] as? NSNumber)?.uint64Value ?? 0
                let plan = catchUpLocked(
                    sessionID: sessionID,
                    afterSeq: lastEventID,
                    latestSeq: latestSeq,
                    frameBudget: max(0, maxBufferedFramesPerSubscriber / 2 - fixedFrames),
                    byteBudget: max(0, maxBufferedBytesPerSubscriber / 2 - fixedBytes)
                )
                switch plan {
                case .replay(let missed):
                    for frame in missed {
                        initialChunks.append(Subscriber.PendingItem(data: frame.chunk, broadcastKey: nil))
                    }
                case .resync(let reason, let latest):
                    Log.write("sse: resync \(sessionID.uuidString.prefix(8)) after=\(lastEventID) latest=\(latest) (\(reason))")
                    if let chunk = Self.resyncChunk(
                        sessionID: sessionID,
                        latestSeq: latest,
                        reason: reason,
                        status: statusPayload
                    ) {
                        initialChunks.append(Subscriber.PendingItem(data: chunk, broadcastKey: nil))
                    }
                }
            }
            initialChunks.append(contentsOf: broadcastChunks)
            subscriber.start(headers: headers, initialChunks: initialChunks)
            return true
        }
    }

    /// A client's stream for a tab another device runs. Its frames come from there; keepalives and
    /// host-wide ticks are this host's own. Nil when there are too many streams.
    func subscribeRelayed(sessionID: UUID, connection: NWConnection, requestID: String, crossOrigin: String = "", initialBroadcasts: [(event: String, payloadJSON: Data)],
                          onClose: @escaping () -> Void) -> (send: (Data) -> Void, close: () -> Void)? {
        let head = ["HTTP/1.1 200 OK", "Content-Type: text/event-stream; charset=utf-8", "Cache-Control: no-cache, no-store", "X-Accel-Buffering: no",
                    "Transfer-Encoding: chunked", "X-Cantrip-Request-ID: \(requestID)", "X-Content-Type-Options: nosniff",
                    "Referrer-Policy: no-referrer", "Connection: keep-alive"].joined(separator: "\r\n") + "\r\n" + crossOrigin + "\r\n"
        return queue.sync {
            guard totalSubscribers < maxSubscribers else { return nil }
            let subscriber = Subscriber(sessionID: sessionID, socket: connection, queue: queue,
                                        maxBufferedFrames: maxBufferedFramesPerSubscriber, maxBufferedBytes: maxBufferedBytesPerSubscriber)
            subscriber.onClose = { [weak self] id, session in
                self?.removeSubscriberLocked(id: id, sessionID: session)
                onClose()
            }
            subscribersBySession[sessionID, default: [:]][subscriber.id] = subscriber
            totalSubscribers += 1
            ensureKeepaliveTimerLocked()
            subscriber.start(headers: Data(head.utf8), initialChunks: initialBroadcasts.compactMap { b in
                Self.broadcastChunk(event: b.event, payloadJSON: b.payloadJSON).map { .init(data: $0, broadcastKey: b.event) }
            })
            return ({ [queue] data in queue.async { subscriber.enqueueChunk(Self.httpChunk(data)) } },
                    { [queue] in queue.async { subscriber.close(sendTerminator: true) } })
        }
    }

    /// Tests: sees each host-wide tick as it is sent, before deduplication. Set before use.
    var broadcastObserver: ((_ event: String, _ payloadJSON: Data) -> Void)?

    /// Multiplexes a lightweight host-wide state tick (such as `sessionsStatus` or `homeRevisions`)
    /// onto every currently connected SSE stream without blocking callers or advancing any session's
    /// durable `Last-Event-ID` `seq` cursor. Deduplicates unchanged payloads by `deduplicateKey`.
    func publishBroadcast(event: String, payloadJSON: Data, deduplicateKey: String? = nil) {
        guard !payloadJSON.isEmpty else { return }
        broadcastObserver?(event, payloadJSON)
        queue.async { [self] in
            let dedupKey = deduplicateKey ?? event
            if self.lastBroadcastPayload[dedupKey] == payloadJSON {
                return
            }
            self.lastBroadcastPayload[dedupKey] = payloadJSON
            guard self.totalSubscribers > 0,
                  let chunk = Self.broadcastChunk(event: event, payloadJSON: payloadJSON) else {
                return
            }
            for subs in self.subscribersBySession.values {
                for sub in subs.values {
                    sub.dropPendingBroadcasts(matching: dedupKey)
                    sub.enqueueChunk(chunk, broadcastKey: dedupKey)
                }
            }
        }
    }

    // MARK: - Typed Session Event Emitters

    /// Publishes a raw streamed `textDelta` immediately over SSE with a unified monotonic `seq`.
    /// Returns the allocated `seq` so callers can associate their coalesced SQLite checkpoint with it.
    @discardableResult
    func publishTextDelta(
        sessionID: UUID,
        messageID: UUID,
        delta: String,
        offset: Int,
        persistCoalescedRunID: UUID? = nil
    ) -> UInt64 {
        guard !delta.isEmpty, !isBlocked(sessionID) else { return 0 }
        let seq = allocateEventID(for: sessionID)
        guard seq > 0 else { return 0 }
        if let runID = persistCoalescedRunID, let store = stateStore, !store.isWriteBlocked(sessionID) {
            store.bufferStreamedText(
                sessionID: sessionID,
                runID: runID,
                messageID: messageID,
                delta: delta,
                offset: max(0, offset),
                seq: seq
            )
        }
        publish(
            sessionID: sessionID,
            event: "textDelta",
            jsonObject: [
                "sessionID": sessionID.uuidString,
                "messageID": messageID.uuidString,
                "delta": delta,
                "offset": max(0, offset),
                "seq": seq,
            ],
            explicitID: seq
        )
        return seq
    }

    /// Emits ONLY compact reasoning progress (latest step number, step title <= 160 chars, and
    /// byte count) — never dumps raw multi-KB thinking text over the live SSE stream.
    func publishThinkingSummary(
        sessionID: UUID,
        messageID: UUID,
        stepNumber: Int,
        title: String,
        reasoningBytes: Int
    ) {
        guard !isBlocked(sessionID) else { return }
        let capturedGen = currentRevocationGeneration(for: sessionID)
        let trimmed = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        let stepKey = "\(stepNumber)|\(trimmed)"
        queue.async { [self] in
            guard self.currentRevocationGeneration(for: sessionID) == capturedGen,
                  !self.isBlocked(sessionID) else { return }
            let now = Date()
            let sameStep = self.lastThinkingStepKey[messageID] == stepKey
            if sameStep, let last = self.lastThinkingSummaryAt[messageID], now.timeIntervalSince(last) < 0.5 {
                return
            }
            self.lastThinkingStepKey[messageID] = stepKey
            self.lastThinkingSummaryAt[messageID] = now
            let seq = self.allocateEventID(for: sessionID)
            guard seq > 0 else { return }
            self.publishLocked(
                sessionID: sessionID,
                event: "thinkingSummary",
                jsonObject: [
                    "sessionID": sessionID.uuidString,
                    "messageID": messageID.uuidString,
                    "stepNumber": max(1, stepNumber),
                    "title": trimmed,
                    "reasoningBytes": max(0, reasoningBytes),
                    "timestamp": now.timeIntervalSince1970,
                    "seq": seq,
                ],
                explicitID: seq,
                expectedGeneration: capturedGen
            )
        }
    }

    @discardableResult
    func publishStepDelta(
        sessionID: UUID,
        messageID: UUID,
        activityID: String,
        title: String,
        toolName: String,
        state: String
    ) -> UInt64 {
        guard !isBlocked(sessionID) else { return 0 }
        let seq = allocateEventID(for: sessionID)
        guard seq > 0 else { return 0 }
        let obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "messageID": messageID.uuidString,
            "id": activityID,
            "title": String(title.prefix(240)),
            "toolName": toolName,
            "state": state,
            "timestamp": Date().timeIntervalSince1970,
            "seq": seq,
        ]
        persistDurableSSEEvent(
            sessionID: sessionID,
            seq: seq,
            kind: "sse_step_delta",
            sseEvent: "stepDelta",
            messageID: messageID,
            jsonObject: obj
        )
        publish(sessionID: sessionID, event: "stepDelta", jsonObject: obj, explicitID: seq)
        return seq
    }

    func publishStatus(
        sessionID: UUID,
        isStreaming: Bool,
        status: String?,
        queuedCount: Int,
        historyRevision: String? = nil
    ) {
        guard !isBlocked(sessionID) else { return }
        let seq = allocateEventID(for: sessionID)
        guard seq > 0 else { return }
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "isStreaming": isStreaming,
            "queuedCount": max(0, queuedCount),
            "seq": seq,
            "latestSeq": seq,
        ]
        if let status, !status.isEmpty { obj["status"] = String(status.prefix(240)) }
        if let historyRevision, !historyRevision.isEmpty { obj["historyRevision"] = historyRevision }
        publish(sessionID: sessionID, event: "status", jsonObject: obj, explicitID: seq)
    }

    @discardableResult
    func publishTurnComplete(
        sessionID: UUID,
        messageID: UUID?,
        outcome: String,
        isStreaming: Bool,
        queuedCount: Int,
        historyRevision: String? = nil
    ) -> UInt64 {
        guard !isBlocked(sessionID) else { return 0 }
        let capturedGen = currentRevocationGeneration(for: sessionID)
        let seq = allocateEventID(for: sessionID)
        guard seq > 0 else { return 0 }
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "outcome": outcome,
            "isStreaming": isStreaming,
            "queuedCount": max(0, queuedCount),
            "seq": seq,
            "latestSeq": seq,
        ]
        if let messageID { obj["messageID"] = messageID.uuidString }
        if let historyRevision, !historyRevision.isEmpty { obj["historyRevision"] = historyRevision }
        persistDurableSSEEvent(
            sessionID: sessionID,
            seq: seq,
            kind: "sse_turn_complete",
            sseEvent: "turnComplete",
            messageID: messageID,
            jsonObject: obj
        )
        queue.async { [self] in
            if let messageID {
                self.lastThinkingSummaryAt.removeValue(forKey: messageID)
                self.lastThinkingStepKey.removeValue(forKey: messageID)
            }
            self.publishLocked(
                sessionID: sessionID,
                event: "turnComplete",
                jsonObject: obj,
                explicitID: seq,
                expectedGeneration: capturedGen
            )
        }
        return seq
    }

    /// Durable SSE notification for post-turn message updates (for example, async smart-card,
    /// weather, place, or link-preview resolution attaching to an earlier message while a queued
    /// turn is already streaming).
    @discardableResult
    func publishMessageUpdated(
        sessionID: UUID,
        messageID: UUID,
        isStreaming: Bool,
        queuedCount: Int,
        historyRevision: String? = nil
    ) -> UInt64 {
        guard !isBlocked(sessionID) else { return 0 }
        let capturedGen = currentRevocationGeneration(for: sessionID)
        let seq = allocateEventID(for: sessionID)
        guard seq > 0 else { return 0 }
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "messageID": messageID.uuidString,
            "isStreaming": isStreaming,
            "queuedCount": max(0, queuedCount),
            "seq": seq,
            "latestSeq": seq,
        ]
        if let historyRevision, !historyRevision.isEmpty { obj["historyRevision"] = historyRevision }
        persistDurableSSEEvent(
            sessionID: sessionID,
            seq: seq,
            kind: "sse_message_updated",
            sseEvent: "messageUpdated",
            messageID: messageID,
            jsonObject: obj
        )
        queue.async { [self] in
            self.publishLocked(
                sessionID: sessionID,
                event: "messageUpdated",
                jsonObject: obj,
                explicitID: seq,
                expectedGeneration: capturedGen
            )
        }
        return seq
    }

    func publish(sessionID: UUID, event: String, jsonObject: [String: Any], explicitID: UInt64? = nil) {
        guard !isBlocked(sessionID) else { return }
        let capturedGen = currentRevocationGeneration(for: sessionID)
        let seq = explicitID ?? allocateEventID(for: sessionID)
        guard seq > 0 else { return }
        queue.async { [self] in
            self.publishLocked(
                sessionID: sessionID,
                event: event,
                jsonObject: jsonObject,
                explicitID: seq,
                expectedGeneration: capturedGen
            )
        }
    }

    /// Terminates every active subscriber for `sessionID`, bumps its revocation generation so no
    /// queued durable SSE write can recreate rows, drains `persistQueue`, and purges its buffered
    /// replay ring (called on private-mode activation and tab closure).
    func disconnectAndClear(sessionID: UUID, sendTerminator: Bool = true) {
        fallbackSeqLock.lock()
        revocationGenerations[sessionID, default: 0] &+= 1
        fallbackSeqLock.unlock()
        queue.sync {
            replayBySession.removeValue(forKey: sessionID)
            replayFloorBySession.removeValue(forKey: sessionID)
            lastBroadcastPayload.removeValue(forKey: "sessionsStatus")
            // Strip any unsent queued `sessionsStatus` broadcast frames on other subscribers so
            // metadata for a revoked/private/closed tab can never drain afterward.
            for subs in subscribersBySession.values {
                for sub in subs.values {
                    sub.dropPendingBroadcasts(matching: "sessionsStatus")
                }
            }
            guard let subs = subscribersBySession.removeValue(forKey: sessionID) else { return }
            totalSubscribers = max(0, totalSubscribers - subs.count)
            if totalSubscribers == 0 {
                stopKeepaliveTimerLocked()
            }
            for sub in subs.values {
                sub.onClose = nil
                sub.close(sendTerminator: sendTerminator)
            }
        }
        // Drain any in-flight durable SSE writes before caller scrubs SQLite.
        persistQueue.sync {}
    }

    func closeAll(sendTerminator: Bool = true) {
        queue.sync {
            stopKeepaliveTimerLocked()
            let all = subscribersBySession.values.flatMap { $0.values }
            subscribersBySession.removeAll()
            replayBySession.removeAll()
            replayFloorBySession.removeAll()
            lastThinkingSummaryAt.removeAll()
            lastThinkingStepKey.removeAll()
            lastBroadcastPayload.removeAll()
            totalSubscribers = 0
            for sub in all {
                sub.onClose = nil
                sub.close(sendTerminator: sendTerminator)
            }
        }
    }

    func clearReplay(for sessionID: UUID? = nil) {
        queue.sync {
            if let sessionID {
                replayBySession.removeValue(forKey: sessionID)
                replayFloorBySession.removeValue(forKey: sessionID)
            } else {
                replayBySession.removeAll()
                replayFloorBySession.removeAll()
                lastThinkingSummaryAt.removeAll()
                lastThinkingStepKey.removeAll()
            }
        }
    }

    // MARK: - Internals

    private func allocateEventID(for sessionID: UUID) -> UInt64 {
        if let store = stateStore, !StateStore.isExcludedSession(sessionID) {
            return store.allocateSeq(for: sessionID)
        }
        fallbackSeqLock.lock()
        defer { fallbackSeqLock.unlock() }
        let id = fallbackEventID
        fallbackEventID &+= 1
        if fallbackEventID == 0 { fallbackEventID = 1 }
        return id
    }

    private func persistDurableSSEEvent(
        sessionID: UUID,
        seq: UInt64,
        kind: String,
        sseEvent: String,
        messageID: UUID?,
        jsonObject: [String: Any]
    ) {
        guard let store = stateStore, !store.isWriteBlocked(sessionID),
              let data = try? JSONSerialization.data(withJSONObject: jsonObject, options: [.sortedKeys]),
              let sseJSON = String(data: data, encoding: .utf8) else { return }
        fallbackSeqLock.lock()
        let capturedGen = revocationGenerations[sessionID, default: 0]
        fallbackSeqLock.unlock()
        // Keep SSE broker non-blocking while preserving strict FIFO durability order and revocation safety.
        persistQueue.async { [weak self] in
            guard let self else { return }
            self.fallbackSeqLock.lock()
            let currentGen = self.revocationGenerations[sessionID, default: 0]
            self.fallbackSeqLock.unlock()
            guard currentGen == capturedGen, !store.isWriteBlocked(sessionID) else { return }
            _ = try? store.appendSessionEvent(
                sessionID: sessionID,
                runID: sessionID,
                kind: kind,
                messageID: messageID,
                payloadData: data,
                sseEvent: sseEvent,
                sseJSON: sseJSON,
                explicitSeq: seq,
                flushPendingStream: true
            )
        }
    }

    /// Blocks until any in-flight durable SSE markers have been committed to SQLite (tests/shutdown).
    func flushDurablePersistence() {
        persistQueue.sync {}
    }

    enum CatchUp: Equatable {
        case replay([UInt64])
        case resync(reason: String, latestSeq: UInt64)
    }

    private enum CatchUpPlan {
        case replay([Frame])
        case resync(reason: String, latestSeq: UInt64)
    }

    /// The catch-up a reconnect at `afterSeq` would get right now (tests).
    func catchUpPreview(sessionID: UUID, afterSeq: UInt64, frameBudget: Int = .max, byteBudget: Int = .max) -> CatchUp {
        queue.sync {
            let latest = stateStore.map { $0.latestSeq(for: sessionID) } ?? 0
            switch catchUpLocked(sessionID: sessionID, afterSeq: afterSeq, latestSeq: latest,
                                 frameBudget: frameBudget, byteBudget: byteBudget) {
            case .replay(let frames): return .replay(frames.map(\.id))
            case .resync(let reason, let latest): return .resync(reason: reason, latestSeq: latest)
            }
        }
    }

    /// Decides how a client reconnecting with `Last-Event-ID: afterSeq` catches up. It never
    /// replays a gapped sequence: frames come either all from the in-memory ring (when the ring
    /// holds everything after `afterSeq`) or all from durable SQLite rows (restart-safe, coalesced
    /// text), never a mix of the two, whose differently-sized text deltas share `seq`s. A gap
    /// larger than `maxReplaySeqGap`, a truncated SQLite read, or a replay too large for the
    /// budget becomes one `resync` event instead, and the client fetches a batched snapshot.
    private func catchUpLocked(
        sessionID: UUID,
        afterSeq: UInt64,
        latestSeq: UInt64,
        frameBudget: Int,
        byteBudget: Int
    ) -> CatchUpPlan {
        guard !isBlocked(sessionID) else { return .replay([]) }
        let ring = replayBySession[sessionID] ?? []
        let durable = stateStore.map { $0.latestSeq(for: sessionID) } ?? 0
        let latest = max(latestSeq, durable, ring.map(\.id).max() ?? 0)
        // The client saw numbers of a device the tab was lost with, or of before a restart.
        if afterSeq > latest { return .resync(reason: "ahead", latestSeq: latest) }
        guard afterSeq < latest else { return .replay([]) }
        if latest - afterSeq > maxReplaySeqGap {
            return .resync(reason: "gap", latestSeq: latest)
        }
        func fits(_ frames: [Frame]) -> Bool {
            frames.count <= frameBudget && frames.reduce(0) { $0 + $1.chunk.count } <= byteBudget
        }
        if !ring.isEmpty, let floor = replayFloorBySession[sessionID], floor <= afterSeq {
            let frames = ring.filter { $0.id > afterSeq }.sorted { $0.id < $1.id }
            return fits(frames) ? .replay(frames) : .resync(reason: "budget", latestSeq: latest)
        }
        guard let store = stateStore, !store.isWriteBlocked(sessionID) else {
            return .resync(reason: "truncated", latestSeq: latest)
        }
        // Durable markers are written off-queue; wait for them so the read is complete (the
        // persist queue never waits on this queue).
        persistQueue.sync {}
        let limit = min(max(0, frameBudget), 4_096)
        guard let stored = try? store.sessionEvents(sessionID: sessionID, afterSeq: afterSeq, limit: limit + 1),
              stored.count <= limit else {
            return .resync(reason: "truncated", latestSeq: latest)
        }
        var frames: [Frame] = []
        for ev in stored {
            guard let sseEvent = ev.sseEvent, let sseJSON = ev.sseJSON else { continue }
            let body = Data("id: \(ev.seq)\nevent: \(sseEvent)\ndata: \(sseJSON)\n\n".utf8)
            frames.append(Frame(id: ev.seq, event: sseEvent, payload: body, chunk: Self.httpChunk(body)))
        }
        // Frames newer than every stored row (text the journal has not written yet, ephemeral
        // progress) come from the ring, which must then hold everything after that boundary.
        let boundary = max(afterSeq, stored.last?.seq ?? 0)
        let tail = ring.filter { $0.id > boundary }.sorted { $0.id < $1.id }
        if !tail.isEmpty {
            guard let floor = replayFloorBySession[sessionID], floor <= boundary else {
                return .resync(reason: "truncated", latestSeq: latest)
            }
            frames.append(contentsOf: tail)
        }
        return fits(frames) ? .replay(frames) : .resync(reason: "budget", latestSeq: latest)
    }

    /// One `resync` event (no `id:`, so the client's cursor only moves once it has the snapshot):
    /// the client fetches a batched snapshot, including the partial text of a reply still being
    /// written (`streamingMessageID`), then keeps applying live frames from `latestSeq` on.
    static func resyncChunk(sessionID: UUID, latestSeq: UInt64, reason: String, status: [String: Any]) -> Data? {
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "latestSeq": latestSeq,
            "reason": reason,
            "isStreaming": status["isStreaming"] as? Bool ?? false,
        ]
        if status["isStreaming"] as? Bool == true, let latestID = status["latestMessageID"] as? String {
            obj["streamingMessageID"] = latestID
        }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return httpChunk(Data("event: resync\ndata: \(json)\n\n".utf8))
    }

    private func publishLocked(
        sessionID: UUID,
        event: String,
        jsonObject: [String: Any],
        explicitID: UInt64,
        expectedGeneration: UInt64
    ) {
        guard currentRevocationGeneration(for: sessionID) == expectedGeneration,
              !isBlocked(sessionID) else { return }
        guard let frame = Self.sseFrame(id: explicitID, event: event, jsonObject: jsonObject) else { return }

        // Keep a bounded replay ring so brief Last-Event-ID reconnects recover missed deltas.
        var ring = replayBySession[sessionID] ?? []
        if ring.isEmpty {
            // Everything before the ring's first frame is not in memory.
            replayFloorBySession[sessionID] = explicitID &- 1
        }
        ring.append(frame)
        var ringBytes = ring.reduce(0) { $0 + $1.payload.count }
        var floor = replayFloorBySession[sessionID] ?? 0
        while ring.count > maxReplayFramesPerSession || (ring.count > 1 && ringBytes > maxReplayBytesPerSession) {
            let dropped = ring.removeFirst()
            ringBytes -= dropped.payload.count
            floor = max(floor, dropped.id)
        }
        replayFloorBySession[sessionID] = floor
        replayBySession[sessionID] = ring

        guard let subs = subscribersBySession[sessionID], !subs.isEmpty else { return }
        for sub in subs.values {
            sub.enqueueChunk(frame.chunk)
        }
    }

    private func removeSubscriberLocked(id: UUID, sessionID: UUID) {
        guard var subs = subscribersBySession[sessionID], subs.removeValue(forKey: id) != nil else { return }
        if subs.isEmpty {
            subscribersBySession.removeValue(forKey: sessionID)
        } else {
            subscribersBySession[sessionID] = subs
        }
        totalSubscribers = max(0, totalSubscribers - 1)
        if totalSubscribers == 0 {
            stopKeepaliveTimerLocked()
        }
    }

    private func ensureKeepaliveTimerLocked() {
        guard keepaliveTimer == nil else { return }
        let interval = max(0.05, keepaliveInterval)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.sendKeepalivesLocked()
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func stopKeepaliveTimerLocked() {
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
    }

    private func sendKeepalivesLocked() {
        guard totalSubscribers > 0 else {
            stopKeepaliveTimerLocked()
            return
        }
        for subs in subscribersBySession.values {
            for sub in subs.values {
                sub.enqueueChunk(Self.pingChunk)
            }
        }
    }
}
