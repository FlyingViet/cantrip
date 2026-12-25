import Foundation
import Network

/// Only fixed route labels and numeric metadata enter the diagnostic log.
final class RemoteRequestTrace {
    enum Phase: String {
        case receive, parse, mainWait = "main_wait", handler, snapshot
        case journalWait = "journal_wait"
        case encodeWait = "encode_wait", encode, compress, sendWait = "send_wait", send
    }

    private let lock = NSLock()
    private let started = DispatchTime.now().uptimeNanoseconds
    private var changed = DispatchTime.now().uptimeNanoseconds
    private var phase = Phase.receive
    private var durations: [Phase: Double] = [:]
    private var route = "unparsed"
    private var method = "unknown"
    private var finished = false
    private var quiet = false
    private var status = 0
    private var bytes = 0
    private var wireBytes = 0
    private(set) var usesPagedHistory = false
    /// The client loads large tool steps on request (`steps=summary`).
    private(set) var usesStepSummaries = false
    /// The client loads a reply's reasoning text on request (`reasoning=summary`).
    private(set) var usesReasoningSummaries = false
    private(set) var acceptsGzip = false
    /// A GET's If-None-Match: the entity tags of the copy the client already has.
    private(set) var ifNoneMatch: String?
    private(set) var isGet = false
    let id = UUID().uuidString
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void = Log.write) {
        self.log = log
    }

    func identify(_ request: HTTPRequest) {
        lock.lock()
        defer { lock.unlock() }
        usesPagedHistory = request.query("history") == "recent"
        usesStepSummaries = request.query("steps") == "summary"
        usesReasoningSummaries = request.query("reasoning") == "summary"
        acceptsGzip = HTTPCompression.acceptsGzip(request.headers["accept-encoding"])
        isGet = request.method == "GET"
        ifNoneMatch = isGet ? request.headers["if-none-match"] : nil
        method = ["GET", "POST", "PUT", "DELETE"].contains(request.method) ? request.method : "other"
        switch request.path {
        case "/": route = "web"
        case "/health": route = "health"
        case "/api/v1/ready": route = "ready"
        case "/api/v1/sessions": route = "sessions"
        case "/api/v1/copilot/usage": route = "usage"
        case "/api/v1/github/builds": route = "builds"
        case "/api/v1/memory": route = "memory"
        case "/api/v1/memory/document": route = "memory_document"
        case "/api/v1/voice/vocabulary": route = "voice_vocabulary"
        case "/api/v1/voice/config": route = "voice_config"
        case "/api/v1/voice/turns": route = "voice_turns"
        case "/api/v1/voice/surfaces": route = "voice_surfaces"
        case "/api/v1/voice/duplex": route = "voice_duplex"
        case "/api/v1/voice/duplex/status": route = "voice_duplex_status"
        case "/api/v1/voice/duplex/config": route = "voice_duplex_config"
        case "/api/v1/voice/duplex/telemetry": route = "voice_duplex_telemetry"
        case "/api/v1/notifications": route = "notifications"
        case "/api/v1/live-status", "/api/v1/live-status/subscription": route = "live-status"
        case "/api/v1/home": route = "home"
        case "/api/v1/home/familiar": route = "home_familiar"
        case "/api/v1/home/tasks": route = "home_tasks"
        case "/api/v1/home/artifacts": route = "home_artifacts"
        case "/api/v1/home/views": route = "home_views"
        case "/api/v1/home/spaces": route = "home_spaces"
        case "/api/v1/home/suggestions": route = "home_suggestions"
        case "/api/v1/home/live-cards": route = "home_live_cards"
        case "/api/v1/mascot": route = "mascot"
        default:
            route = request.path.hasPrefix("/api/v1/sessions/") ? "session"
                : request.path.hasPrefix("/api/v1/home/") ? "home_other"
                : request.path.hasPrefix("/api/v1/voice/turns/") ? "voice_turns"
                : request.path.hasPrefix("/api/v1/voice/surfaces/") ? "voice_surfaces"
                : request.path.hasPrefix("/api/v1/voice/inputs/") ? "voice_inputs" : "unknown"
        }
    }

    func enter(_ next: Phase) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        accrue()
        phase = next
    }

    /// `bytes` is the body as encoded; `wireBytes` is what was sent after compression.
    func response(status: Int, bytes: Int, wireBytes: Int? = nil) {
        lock.lock()
        defer { lock.unlock() }
        self.status = status
        self.bytes = bytes
        self.wireBytes = wireBytes ?? bytes
    }

    /// A request that waits for something to happen is neither slow nor worth a line each time.
    func waitsOnPurpose() { lock.withLock { quiet = true } }

    func report(outcome: String, terminal: Bool) {
        lock.lock()
        guard !quiet else { finished = finished || terminal; lock.unlock(); return }
        guard !finished else { lock.unlock(); return }
        accrue()
        finished = terminal
        let timings = [Phase.receive, .parse, .mainWait, .handler, .snapshot, .journalWait,
                       .encodeWait, .encode, .compress, .sendWait, .send].map {
            "\($0.rawValue)_ms=\(String(format: "%.2f", durations[$0, default: 0]))"
        }.joined(separator: " ")
        let total = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let line = "remote-request: id=\(id) method=\(method) route=\(route) "
            + "outcome=\(outcome) phase=\(phase.rawValue) status=\(status) bytes=\(bytes) wire_bytes=\(wireBytes) "
            + "total_ms=\(String(format: "%.2f", total)) \(timings)"
        lock.unlock()
        log(line)
    }

    private func accrue() {
        let now = DispatchTime.now().uptimeNanoseconds
        durations[phase, default: 0] += Double(now - changed) / 1_000_000
        changed = now
    }

    static func errorCode(_ error: NWError) -> String {
        switch error {
        case .posix(let code): return "posix_\(code.rawValue)"
        case .dns(let code): return "dns_\(code)"
        case .tls(let code): return "tls_\(code)"
        default: return "network_unknown"
        }
    }
}

/// Socket lifecycle is confined to the listener queue, not MainActor.
final class RemoteRequestConnection {
    private enum State {
        case active
        case draining
        case closed
    }

    let socket: NWConnection
    private(set) var trace: RemoteRequestTrace
    private let queue: DispatchQueue
    private let sendTimeout: TimeInterval
    private let drainTimeout: TimeInterval
    private let log: (String) -> Void
    private static let queueIdentityKey = DispatchSpecificKey<ObjectIdentifier>()
    private var watchdog: DispatchSourceTimer?
    private var sendDeadline: DispatchWorkItem?
    private var drainTimer: DispatchSourceTimer?
    private var idleTimer: DispatchSourceTimer?
    private var requestReadTimer: DispatchSourceTimer?
    private var state: State = .active
    private var peerReadClosed = false
    private var closeRequested = false
    /// Set synchronously on `queue` when a terminal error/timeout fires so late receive callbacks
    /// cannot parse or route a timed-out request while the error reply is being encoded.
    private(set) var isTerminated = false

    func markTerminated() {
        isTerminated = true
        closeRequested = true
        keepAliveLock.withLock { _allowsKeepAlive = false }
        onKeepAliveCycleComplete = nil
        cancelIdleTimeout()
        cancelRequestReadDeadline()
    }

    /// Per-request HTTP/1.1 Keep-Alive negotiation state (read from response pools under lock).
    private let keepAliveLock = NSLock()
    private var _allowsKeepAlive = false
    private var _keepAliveRemaining = 0
    private var _keepAliveIdleSeconds = 45
    /// Number of HTTP requests parsed on this persistent connection (confined to `queue`).
    var requestsServed = 0
    /// Invoked on `queue` after a keep-alive response finishes sending so the server can read the
    /// next request on the same socket.
    var onKeepAliveCycleComplete: (() -> Void)?
    /// Invoked on `queue` once the connection transitions to `.closed` so connection tables stay exact.
    var onClosed: (() -> Void)?
    /// Whose request this is: a paired client's ID, "token" for the shared pairing token, nil for this Mac's own app
    /// or nobody known. On `queue`, before the request is routed.
    var caller: String?
    /// The paired client's ID, when it came with a key of its own.
    var client: String? { caller.flatMap { $0.hasPrefix("app:") ? $0 : nil } }
    /// `X-Cantrip-Coordinator` for such a client: who coordinates, as this device knows it.
    var coordinator: String?
    /// Header lines that let the page of another member of the cluster read this answer; empty for every other request.
    var crossOrigin = ""
    /// Invoked on `queue` with the socket when a stream takes it over.
    var onDetached: ((NWConnection) -> Void)?

    /// Ends the connection. A request still at work gets its answer first: it may be the one that removed the client.
    func closeAfterAnswer() {
        queue.async { [self] in
            guard idleTimer != nil || requestReadTimer != nil else {
                keepAliveLock.withLock { _allowsKeepAlive = false }
                closeRequested = true
                return
            }
            closeImmediately()
        }
    }

    var allowsKeepAlive: Bool {
        keepAliveLock.withLock { _allowsKeepAlive }
    }

    var keepAliveRemainingRequests: Int {
        keepAliveLock.withLock { _keepAliveRemaining }
    }

    var keepAliveIdleTimeoutSeconds: Int {
        keepAliveLock.withLock { _keepAliveIdleSeconds }
    }

    var isPeerReadClosed: Bool { peerReadClosed }
    var hasRequestReadDeadline: Bool { requestReadTimer != nil }

    init(socket: NWConnection, queue: DispatchQueue, sendTimeout: TimeInterval = 15,
         drainTimeout: TimeInterval = 3,
         log: @escaping (String) -> Void = Log.write) {
        self.socket = socket
        self.queue = queue
        self.sendTimeout = sendTimeout
        self.drainTimeout = drainTimeout
        self.log = log
        queue.setSpecific(key: Self.queueIdentityKey, value: ObjectIdentifier(queue))
        trace = RemoteRequestTrace(log: log)
    }

    private func onQueueSync<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: Self.queueIdentityKey) == ObjectIdentifier(queue) {
            return body()
        }
        return queue.sync(execute: body)
    }

    func configureKeepAlive(allowed: Bool, remaining: Int, idleTimeoutSeconds: Int) {
        keepAliveLock.withLock {
            _allowsKeepAlive = allowed
            _keepAliveRemaining = max(0, remaining)
            _keepAliveIdleSeconds = max(1, idleTimeoutSeconds)
        }
    }

    /// Notes that the peer already sent EOF while transmitting its request, so post-send
    /// draining cannot rely on an immediate receive EOF to tell when the peer finished reading.
    func markPeerReadClosed() {
        peerReadClosed = true
        keepAliveLock.withLock { _allowsKeepAlive = false }
    }

    /// For an answer that may take long: `gone` runs on `queue` if the peer hangs up before it is sent. Nothing
    /// reads the socket meanwhile, so nobody else would notice. The connection takes no further request, whose
    /// first bytes this read would swallow.
    func whenPeerHangsUp(_ gone: @escaping () -> Void) {
        keepAliveLock.withLock { _allowsKeepAlive = false }
        queue.async { [self] in
            guard state == .active else { return }
            closeRequested = true
            socket.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, isComplete, error in
                guard let self, self.state == .active, isComplete || error != nil else { return }
                self.markPeerReadClosed()
                gone()
            }
        }
    }

    func start() {
        armWatchdog()
        socket.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                self.finish("connection_error_\(RemoteRequestTrace.errorCode(error))")
            }
        }
        socket.start(queue: queue)
    }

    /// Arms a bounded idle timeout between keep-alive requests on `queue`.
    func armIdleTimeout(_ timeout: TimeInterval) {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self] in
            self?.closeImmediately()
        }
        idleTimer = timer
        timer.resume()
    }

    func cancelIdleTimeout() {
        idleTimer?.cancel()
        idleTimer = nil
    }

    /// Arms an absolute deadline for receiving one complete HTTP request (headers + body).
    /// Unlike `idleTimer`, this is NOT cancelled on partial bytes, preventing pre-auth Slowloris stalls.
    func armRequestReadDeadline(_ timeout: TimeInterval, onTimeout: @escaping () -> Void) {
        requestReadTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0.05, timeout))
        timer.setEventHandler { [weak self] in
            guard let self, self.state == .active else { return }
            self.requestReadTimer = nil
            onTimeout()
        }
        requestReadTimer = timer
        timer.resume()
    }

    func cancelRequestReadDeadline() {
        requestReadTimer?.setEventHandler {}
        requestReadTimer?.cancel()
        requestReadTimer = nil
    }

    /// Closes an idle or shutting-down socket immediately without logging a request error.
    func closeImmediately() {
        // A peer EOF can release the last receive callback before this queued close runs.
        queue.async { [self] in
            self.closeRequested = true
            self.keepAliveLock.withLock { self._allowsKeepAlive = false }
            self.onKeepAliveCycleComplete = nil
            self.closeSocket()
        }
    }

    private func armWatchdog() {
        watchdog?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.trace.report(outcome: "slow", terminal: false)
        }
        watchdog = timer
        timer.resume()
    }

    private func beginNextRequest() {
        trace = RemoteRequestTrace(log: log)
        configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 45)
        onKeepAliveCycleComplete = nil
        armWatchdog()
    }

    func send(_ response: Data, status: Int, bodyBytes: Int, wireBytes: Int? = nil, keepAlive: Bool = false) {
        let currentTrace = trace
        currentTrace.response(status: status, bytes: bodyBytes, wireBytes: wireBytes)
        currentTrace.enter(.sendWait)
        queue.async { [self] in
            guard self.state == .active else { return }
            self.cancelIdleTimeout()
            self.cancelRequestReadDeadline()
            currentTrace.enter(.send)
            let deadline = DispatchWorkItem { [weak self] in
                self?.finish("send_timeout")
            }
            self.sendDeadline = deadline
            self.queue.asyncAfter(deadline: .now() + self.sendTimeout, execute: deadline)
            let persist = keepAlive && !self.closeRequested && !self.peerReadClosed
            // `isComplete: true` flushes the full HTTP message immediately on TCP & TLS;
            // `.defaultMessage` keeps the socket open while `.finalMessage` sends TCP FIN.
            self.socket.send(
                content: response,
                contentContext: persist ? .defaultMessage : .finalMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        self.finish("send_error_\(RemoteRequestTrace.errorCode(error))")
                    } else if persist {
                        self.finishKeepAliveSent(trace: currentTrace)
                    } else {
                        self.finishSent(trace: currentTrace)
                    }
                }
            )
        }
    }

    private func finishKeepAliveSent(trace currentTrace: RemoteRequestTrace) {
        guard state == .active else { return }
        watchdog?.cancel()
        watchdog = nil
        sendDeadline?.cancel()
        sendDeadline = nil
        currentTrace.report(outcome: "sent", terminal: true)
        let nextCycle = onKeepAliveCycleComplete
        onKeepAliveCycleComplete = nil
        if let nextCycle, !closeRequested, !peerReadClosed {
            beginNextRequest()
            nextCycle()
        } else {
            closeSocket()
        }
    }

    /// Sends `head`, then `body` one piece at a time: each piece waits until the previous one
    /// left, and the send deadline applies per piece, so only a stalled client (not a long
    /// download) times out. Pieces are read off the listener queue, and the final chunk closes
    /// the write side cleanly with `.finalMessage`.
    func sendStream(head: Data, body: RemoteStreamBody, status: Int, pieceBytes: Int = 256 * 1024) {
        trace.response(status: status, bytes: body.length, wireBytes: head.count + body.length)
        trace.enter(.sendWait)
        queue.async { [self] in
            guard self.state == .active else { return }
            self.trace.enter(.send)
            self.watchdog?.cancel()
            self.watchdog = nil
            self.readAndSendStream(current: head, body: body, pieceBytes: pieceBytes)
        }
    }

    private static let streamReadQueue = DispatchQueue(
        label: "cantrip.remote.stream-read", qos: .userInitiated, attributes: .concurrent
    )

    private func readAndSendStream(current: Data, body: RemoteStreamBody, pieceBytes: Int) {
        Self.streamReadQueue.async { [self] in
            let next = Result { try body.next(maxBytes: pieceBytes) }
            self.queue.async { [self] in
                guard self.state == .active else { return }
                switch next {
                case .success(let data?) where !data.isEmpty:
                    self.sendPiece(current, isFinal: false) {
                        self.readAndSendStream(current: data, body: body, pieceBytes: pieceBytes)
                    }
                case .success:
                    self.sendPiece(current, isFinal: true) {
                        self.finishSent()
                    }
                case .failure:
                    self.finish("stream_read_error")
                }
            }
        }
    }

    private func sendPiece(_ piece: Data, isFinal: Bool, onProcessed: @escaping () -> Void) {
        sendDeadline?.cancel()
        let deadline = DispatchWorkItem { [weak self] in
            self?.finish("send_timeout")
        }
        sendDeadline = deadline
        queue.asyncAfter(deadline: .now() + sendTimeout, execute: deadline)
        socket.send(
            content: piece,
            contentContext: isFinal ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [self] error in
                if let error {
                    self.finish("send_error_\(RemoteRequestTrace.errorCode(error))")
                    return
                }
                guard self.state == .active else { return }
                onProcessed()
            }
        )
    }

    /// Hands ownership of the live NWConnection to a WebSocket session without closing it.
    func detachForUpgrade() -> NWConnection? {
        detachForStreaming(status: 101, outcome: "upgraded")
    }

    /// Hands ownership of the live NWConnection to a non-blocking Server-Sent Events stream.
    func detachForSSE() -> NWConnection? {
        detachForStreaming(status: 200, outcome: "sse_stream")
    }

    private func detachForStreaming(status: Int, outcome: String) -> NWConnection? {
        onQueueSync {
            guard state == .active else { return nil }
            state = .closed
            watchdog?.cancel()
            watchdog = nil
            sendDeadline?.cancel()
            sendDeadline = nil
            drainTimer?.cancel()
            drainTimer = nil
            idleTimer?.cancel()
            idleTimer = nil
            requestReadTimer?.cancel()
            requestReadTimer = nil
            onKeepAliveCycleComplete = nil
            let closedHandler = onClosed
            onClosed = nil
            onDetached?(socket)
            socket.stateUpdateHandler = nil
            trace.response(status: status, bytes: 0)
            trace.report(outcome: outcome, terminal: true)
            closedHandler?()
            return socket
        }
    }

    /// Final write has entered the TLS/TCP stack with `.finalMessage`. Report `"sent"` immediately
    /// so latency metrics are not inflated, then let the peer finish reading and close its side
    /// (bounded by `drainTimeout`) before cancelling `socket`.
    private func finishSent(trace currentTrace: RemoteRequestTrace? = nil) {
        guard state == .active else { return }
        state = .draining
        watchdog?.cancel()
        watchdog = nil
        sendDeadline?.cancel()
        sendDeadline = nil
        idleTimer?.cancel()
        idleTimer = nil
        onKeepAliveCycleComplete = nil
        (currentTrace ?? trace).report(outcome: "sent", terminal: true)

        socket.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.closeSocket()
            default:
                break
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + max(0.05, drainTimeout))
        timer.setEventHandler { [self] in
            self.closeSocket()
        }
        drainTimer = timer
        timer.resume()

        if !peerReadClosed {
            drainPeer()
        }
    }

    private func drainPeer(discardedBytes: Int = 0) {
        guard state == .draining else { return }
        socket.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, isComplete, error in
            guard self.state == .draining else { return }
            let total = discardedBytes + (data?.count ?? 0)
            if isComplete || error != nil || total > 16 * 1024 {
                self.closeSocket()
            } else {
                self.drainPeer(discardedBytes: total)
            }
        }
    }

    private func finish(_ outcome: String) {
        guard state == .active else { return }
        state = .closed
        watchdog?.cancel()
        watchdog = nil
        sendDeadline?.cancel()
        sendDeadline = nil
        drainTimer?.cancel()
        drainTimer = nil
        idleTimer?.cancel()
        idleTimer = nil
        requestReadTimer?.cancel()
        requestReadTimer = nil
        onKeepAliveCycleComplete = nil
        let closedHandler = onClosed
        onClosed = nil
        trace.report(outcome: outcome, terminal: true)
        socket.stateUpdateHandler = nil
        socket.cancel()
        closedHandler?()
    }

    private func closeSocket() {
        guard state != .closed else { return }
        state = .closed
        watchdog?.cancel()
        watchdog = nil
        sendDeadline?.cancel()
        sendDeadline = nil
        drainTimer?.setEventHandler {}
        drainTimer?.cancel()
        drainTimer = nil
        idleTimer?.setEventHandler {}
        idleTimer?.cancel()
        idleTimer = nil
        requestReadTimer?.setEventHandler {}
        requestReadTimer?.cancel()
        requestReadTimer = nil
        onKeepAliveCycleComplete = nil
        let closedHandler = onClosed
        onClosed = nil
        socket.stateUpdateHandler = nil
        socket.cancel()
        closedHandler?()
    }

    deinit {
        watchdog?.cancel()
        sendDeadline?.cancel()
        drainTimer?.cancel()
        idleTimer?.cancel()
        requestReadTimer?.cancel()
        // Detached SSE/WebSocket sockets have a new owner; all others must be cancelled.
        if state != .closed { socket.cancel() }
    }
}
