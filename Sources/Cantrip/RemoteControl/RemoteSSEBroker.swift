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
        let id = UUID()
        let sessionID: UUID
        let socket: NWConnection
        let queue: DispatchQueue
        let maxBufferedFrames: Int
        let maxBufferedBytes: Int
        var pending: [Data] = []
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

        func start(headers: Data, initialChunks: [Data]) {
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
            enqueueRaw(headers)
            for chunk in initialChunks {
                enqueueRaw(chunk)
            }
        }

        func enqueueChunk(_ chunk: Data) {
            enqueueRaw(chunk)
        }

        private func enqueueRaw(_ data: Data) {
            guard !closed else { return }
            if pending.count >= maxBufferedFrames || pendingBytes + data.count > maxBufferedBytes {
                // Slow or wedged consumer: drop subscriber cleanly rather than backpressuring host.
                close(sendTerminator: false)
                return
            }
            pending.append(data)
            pendingBytes += data.count
            drain()
        }

        private func drain() {
            guard !closed, !sending, !pending.isEmpty else { return }
            let next = pending.removeFirst()
            pendingBytes = max(0, pendingBytes - next.count)
            sending = true
            socket.send(
                content: next,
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

    private let queue = DispatchQueue(label: "cantrip.remote-sse", qos: .userInitiated)
    private var subscribersBySession: [UUID: [UUID: Subscriber]] = [:]
    private var totalSubscribers = 0
    private var replayBySession: [UUID: [Frame]] = [:]
    private var nextEventID: UInt64 = 1
    private var keepaliveTimer: DispatchSourceTimer?
    private var lastThinkingSummaryAt: [UUID: Date] = [:]
    private var lastThinkingStepKey: [UUID: String] = [:]

    var keepaliveInterval: TimeInterval = 15
    var maxSubscribers: Int = 64
    var maxBufferedFramesPerSubscriber: Int = 128
    var maxBufferedBytesPerSubscriber: Int = 512 * 1024
    var maxReplayFramesPerSession: Int = 64
    var maxReplayBytesPerSession: Int = 128 * 1024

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

    static let pingChunk: Data = httpChunk(Data(": ping\n\n".utf8))
    static let connectedChunk: Data = httpChunk(Data(": connected\n\n".utf8))

    /// Attaches a detached HTTP `NWConnection` as a live SSE subscriber for `sessionID`.
    /// Returns `false` if the global subscriber cap is reached.
    @discardableResult
    func subscribe(
        sessionID: UUID,
        connection: NWConnection,
        requestID: String,
        lastEventID: UInt64? = nil,
        initialStatus: [String: Any]
    ) -> Bool {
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
        let headers = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        return queue.sync {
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

            var initialChunks: [Data] = [Self.connectedChunk]
            let statusID = allocateEventIDLocked()
            if let statusFrame = Self.sseFrame(id: statusID, event: "status", jsonObject: initialStatus) {
                initialChunks.append(statusFrame.chunk)
            }
            if let lastEventID, let replay = replayBySession[sessionID] {
                for frame in replay where frame.id > lastEventID {
                    initialChunks.append(frame.chunk)
                }
            }
            subscriber.start(headers: headers, initialChunks: initialChunks)
            return true
        }
    }

    // MARK: - Typed Session Event Emitters

    func publishTextDelta(
        sessionID: UUID,
        messageID: UUID,
        delta: String,
        offset: Int
    ) {
        guard !delta.isEmpty else { return }
        publish(
            sessionID: sessionID,
            event: "textDelta",
            jsonObject: [
                "sessionID": sessionID.uuidString,
                "messageID": messageID.uuidString,
                "delta": delta,
                "offset": max(0, offset),
            ]
        )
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
        let trimmed = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        let stepKey = "\(stepNumber)|\(trimmed)"
        queue.async { [self] in
            let now = Date()
            let sameStep = self.lastThinkingStepKey[messageID] == stepKey
            if sameStep, let last = self.lastThinkingSummaryAt[messageID], now.timeIntervalSince(last) < 0.5 {
                return
            }
            self.lastThinkingStepKey[messageID] = stepKey
            self.lastThinkingSummaryAt[messageID] = now
            self.publishLocked(
                sessionID: sessionID,
                event: "thinkingSummary",
                jsonObject: [
                    "sessionID": sessionID.uuidString,
                    "messageID": messageID.uuidString,
                    "stepNumber": max(1, stepNumber),
                    "title": trimmed,
                    "reasoningBytes": max(0, reasoningBytes),
                ]
            )
        }
    }

    func publishStepDelta(
        sessionID: UUID,
        messageID: UUID,
        activityID: String,
        title: String,
        toolName: String,
        state: String
    ) {
        publish(
            sessionID: sessionID,
            event: "stepDelta",
            jsonObject: [
                "sessionID": sessionID.uuidString,
                "messageID": messageID.uuidString,
                "id": activityID,
                "title": String(title.prefix(240)),
                "toolName": toolName,
                "state": state,
            ]
        )
    }

    func publishStatus(
        sessionID: UUID,
        isStreaming: Bool,
        status: String?,
        queuedCount: Int,
        historyRevision: String? = nil
    ) {
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "isStreaming": isStreaming,
            "queuedCount": max(0, queuedCount),
        ]
        if let status, !status.isEmpty { obj["status"] = String(status.prefix(240)) }
        if let historyRevision, !historyRevision.isEmpty { obj["historyRevision"] = historyRevision }
        publish(sessionID: sessionID, event: "status", jsonObject: obj)
    }

    func publishTurnComplete(
        sessionID: UUID,
        messageID: UUID?,
        outcome: String,
        isStreaming: Bool,
        queuedCount: Int,
        historyRevision: String? = nil
    ) {
        var obj: [String: Any] = [
            "sessionID": sessionID.uuidString,
            "outcome": outcome,
            "isStreaming": isStreaming,
            "queuedCount": max(0, queuedCount),
        ]
        if let messageID { obj["messageID"] = messageID.uuidString }
        if let historyRevision, !historyRevision.isEmpty { obj["historyRevision"] = historyRevision }
        queue.async { [self] in
            if let messageID {
                self.lastThinkingSummaryAt.removeValue(forKey: messageID)
                self.lastThinkingStepKey.removeValue(forKey: messageID)
            }
            self.publishLocked(sessionID: sessionID, event: "turnComplete", jsonObject: obj)
        }
    }

    func publish(sessionID: UUID, event: String, jsonObject: [String: Any]) {
        queue.async { [self] in
            self.publishLocked(sessionID: sessionID, event: event, jsonObject: jsonObject)
        }
    }

    /// Terminates every active subscriber for `sessionID` and purges its buffered replay ring
    /// (called on private-mode activation and tab closure so sensitive/closed content cannot stream
    /// further or be replayed via `Last-Event-ID`).
    func disconnectAndClear(sessionID: UUID, sendTerminator: Bool = true) {
        queue.sync {
            replayBySession.removeValue(forKey: sessionID)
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
    }

    func closeAll(sendTerminator: Bool = true) {
        queue.sync {
            stopKeepaliveTimerLocked()
            let all = subscribersBySession.values.flatMap { $0.values }
            subscribersBySession.removeAll()
            replayBySession.removeAll()
            lastThinkingSummaryAt.removeAll()
            lastThinkingStepKey.removeAll()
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
            } else {
                replayBySession.removeAll()
                lastThinkingSummaryAt.removeAll()
                lastThinkingStepKey.removeAll()
            }
        }
    }

    // MARK: - Internals (queue-confined)

    private func allocateEventIDLocked() -> UInt64 {
        let id = nextEventID
        nextEventID &+= 1
        if nextEventID == 0 { nextEventID = 1 }
        return id
    }

    private func publishLocked(sessionID: UUID, event: String, jsonObject: [String: Any]) {
        let id = allocateEventIDLocked()
        guard let frame = Self.sseFrame(id: id, event: event, jsonObject: jsonObject) else { return }

        // Keep a bounded replay ring so brief Last-Event-ID reconnects recover missed deltas.
        var ring = replayBySession[sessionID] ?? []
        ring.append(frame)
        var ringBytes = ring.reduce(0) { $0 + $1.payload.count }
        while ring.count > maxReplayFramesPerSession || (ring.count > 1 && ringBytes > maxReplayBytesPerSession) {
            let dropped = ring.removeFirst()
            ringBytes -= dropped.payload.count
        }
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
