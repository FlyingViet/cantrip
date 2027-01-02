import Foundation
import Network

/// Only fixed route labels and numeric metadata enter the diagnostic log.
final class RemoteRequestTrace {
    enum Phase: String {
        case receive, parse, mainWait = "main_wait", handler, snapshot
        case journalWait = "journal_wait"
        case encodeWait = "encode_wait", encode, compress, sendWait = "send_wait", send
    }

    static let routineSuccessSlowThresholdMs: Double = 500

    private let lock = NSLock()
    private let clock: () -> UInt64
    private var started: UInt64
    private var changed: UInt64
    private var phase = Phase.receive
    private var durations: [Phase: Double] = [:]
    private var route = "unparsed"
    private var method = "unknown"
    private var finished = false
    private var quiet = false
    private var quietRoutineSuccess = false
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

    init(
        nowNanoseconds: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        log: @escaping (String) -> Void = Log.write
    ) {
        self.clock = nowNanoseconds
        let now = nowNanoseconds()
        self.started = now
        self.changed = now
        self.log = log
    }

    /// Resets request timing when the first bytes of a request arrive so idle keep-alive wait
    /// is never charged to `receive_ms` or `total_ms`.
    func startRequestTiming() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        let now = clock()
        started = now
        changed = now
        phase = .receive
        durations.removeAll(keepingCapacity: true)
    }

    var routeLabel: String { lock.withLock { route } }
    var suppressesRoutineSuccess: Bool { lock.withLock { quietRoutineSuccess } }

    static func classifyRoute(_ path: String) -> (route: String, quietRoutineSuccess: Bool) {
        if path.hasPrefix("/cluster/v1/") {
            // Only explicitly allowlisted high-frequency polling/heartbeat/replication routes stay quiet
            // on fast (<500 ms) 2xx/3xx responses; join, enrollment, secret/blob access, upgrades,
            // transfers, and unknown future routes always log for auditability.
            switch path {
            case "/cluster/v1/heartbeat": return ("cluster_heartbeat", true)
            case "/cluster/v1/away": return ("cluster_away", true)
            case "/cluster/v1/drained": return ("cluster_drained", true)
            case "/cluster/v1/discovery": return ("cluster_discovery", true)
            case "/cluster/v1/home": return ("cluster_home_copy", true)
            case "/cluster/v1/standby": return ("cluster_standby", true)
            case "/cluster/v1/relay/poll": return ("cluster_relay_poll", true)
            case "/cluster/v1/relay/rows": return ("cluster_relay_rows", true)
            case "/cluster/v1/relay/notice": return ("cluster_relay_notice", true)
            case "/cluster/v1/relay/intent": return ("cluster_relay_intent", false)
            case "/cluster/v1/relay/ship": return ("cluster_relay_ship", false)
            case "/cluster/v1/relay/tool": return ("cluster_relay_tool", false)
            case "/cluster/v1/client": return ("cluster_client", false)
            case "/cluster/v1/join": return ("cluster_join", false)
            default:
                if path.hasPrefix("/cluster/v1/relay/result/") { return ("cluster_relay_result", true) }
                if path.hasPrefix("/cluster/v1/relay/") { return ("cluster_relay", false) }
                if path.hasPrefix("/cluster/v1/leader/") { return ("cluster_leader", true) }
                if path.hasPrefix("/cluster/v1/home/") { return ("cluster_home_copy", true) }
                if path.hasPrefix("/cluster/v1/standby/") { return ("cluster_standby", true) }
                if path.hasPrefix("/cluster/v1/transfer/") { return ("cluster_transfer", false) }
                if path.hasPrefix("/cluster/v1/join/") { return ("cluster_join", false) }
                if path.hasPrefix("/cluster/v1/blob/") { return ("cluster_blob", false) }
                if path.hasPrefix("/cluster/v1/secret/") { return ("cluster_secret", false) }
                if path.hasPrefix("/cluster/v1/upgrade/") { return ("cluster_upgrade", false) }
                return ("cluster_other", false)
            }
        }

        switch path {
        case "/": return ("web", false)
        case "/health": return ("health", false)
        case "/remote-page.js": return ("remote_page", false)
        case "/familiar": return ("familiar", false)
        case "/api/v1/ready": return ("ready", false)
        case "/api/v1/sessions": return ("sessions", false)
        case "/api/v1/copilot/usage": return ("usage", false)
        case "/api/v1/github/builds", "/api/v1/github/builds/dismiss",
             "/api/v1/github/builds/fix", "/api/v1/github/builds/settings": return ("builds", false)
        case "/api/v1/memory": return ("memory", false)
        case "/api/v1/memory/document": return ("memory_document", false)
        case "/api/v1/voice/vocabulary": return ("voice_vocabulary", false)
        case "/api/v1/voice/config": return ("voice_config", false)
        case "/api/v1/voice/turns": return ("voice_turns", false)
        case "/api/v1/voice/surfaces": return ("voice_surfaces", false)
        case "/api/v1/voice/duplex": return ("voice_duplex", false)
        case "/api/v1/voice/duplex/status": return ("voice_duplex_status", false)
        case "/api/v1/voice/duplex/config": return ("voice_duplex_config", false)
        case "/api/v1/voice/duplex/telemetry": return ("voice_duplex_telemetry", false)
        case "/api/v1/notifications": return ("notifications", false)
        case "/api/v1/notifications/opened": return ("notifications_opened", false)
        case "/api/v1/live-status", "/api/v1/live-status/subscription": return ("live-status", true)
        case "/api/v1/cluster/members": return ("cluster_members", true)
        case "/api/v1/cluster/takeover", "/api/v1/cluster/takeover/approve": return ("cluster_takeover", false)
        case "/api/v1/clients": return ("clients", false)
        case "/api/v1/clients/challenge": return ("clients_challenge", false)
        case "/api/v1/clients/session": return ("clients_session", false)
        case "/api/v1/actions/open": return ("actions_open", true)
        case "/api/v1/actions": return ("actions", false)
        case "/api/v1/pair/exchange": return ("pair_exchange", false)
        case "/api/v1/mcp": return ("mcp", false)
        case "/api/v1/settings": return ("settings", false)
        case "/api/v1/backends": return ("backends", false)
        case "/api/v1/model-tiers": return ("model_tiers", false)
        case "/api/v1/policy", "/api/v1/policy/privacy-test": return ("policy", false)
        case "/api/v1/skills": return ("skills", false)
        case "/api/v1/secrets": return ("secrets", false)
        case "/api/v1/hooks": return ("hooks", false)
        case "/api/v1/maintenance": return ("maintenance", false)
        case "/api/v1/usage-fallback": return ("usage_fallback", false)
        case "/api/v1/acp/profiles": return ("acp_profiles", false)
        case "/api/v1/telemetry/summary": return ("telemetry_summary", false)
        case "/api/v1/map-tile": return ("map_tile", false)
        case "/api/v1/mac-access": return ("mac_access", false)
        case "/api/v1/watch/location": return ("watch_location", false)
        case "/api/v1/home": return ("home", false)
        case "/api/v1/home/familiar": return ("home_familiar", false)
        case "/api/v1/home/tasks": return ("home_tasks", false)
        case "/api/v1/home/artifacts": return ("home_artifacts", false)
        case "/api/v1/home/views": return ("home_views", false)
        case "/api/v1/home/spaces": return ("home_spaces", false)
        case "/api/v1/home/suggestions": return ("home_suggestions", false)
        case "/api/v1/home/live-cards": return ("home_live_cards", false)
        case "/api/v1/mascot": return ("mascot", false)
        default:
            if path.hasPrefix("/api/v1/sessions/") { return ("session", false) }
            if path.hasPrefix("/api/v1/home/") { return ("home_other", false) }
            if path.hasPrefix("/api/v1/voice/turns/") { return ("voice_turns", false) }
            if path.hasPrefix("/api/v1/voice/surfaces/") { return ("voice_surfaces", false) }
            if path.hasPrefix("/api/v1/voice/inputs/") { return ("voice_inputs", false) }
            if path.hasPrefix("/api/v1/voice/mascots") { return ("voice_mascots", false) }
            if path.hasPrefix("/api/v1/actions/") { return ("actions", false) }
            if path.hasPrefix("/api/v1/mcp/") { return ("mcp", false) }
            if path.hasPrefix("/api/v1/sections") { return ("sections", false) }
            if path.hasPrefix("/api/v1/agents") { return ("agents", false) }
            if path.hasPrefix("/api/v1/rules") { return ("rules", false) }
            if path.hasPrefix("/api/v1/runs") { return ("runs", false) }
            if path.hasPrefix("/api/v1/mascots") { return ("mascots", false) }
            if path.hasPrefix("/api/v1/browser") { return ("browser", false) }
            if path.hasPrefix("/api/v1/desktop/") { return ("desktop", false) }
            if path.hasPrefix("/api/v1/muse") { return ("muse", false) }
            if path.hasPrefix("/api/v1/familiar/") { return ("familiar_api", false) }
            if path.hasPrefix("/api/v1/sandbox/") { return ("sandbox", false) }
            if path.hasPrefix("/api/v1/eval/") { return ("eval", false) }
            if path.hasPrefix("/api/v1/watch/decisions") { return ("watch_decisions", false) }
            if path.hasPrefix("/api/v1/watch/devices") { return ("watch_devices", false) }
            if path.hasPrefix("/api/v1/link-previews/") { return ("link_previews", false) }
            if path.hasPrefix("/api/v1/webhooks/") { return ("webhooks", false) }
            if path.hasPrefix("/mcp-app/") { return ("mcp_app", false) }
            return ("unknown", false)
        }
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
        let classified = Self.classifyRoute(request.path)
        route = classified.route
        quietRoutineSuccess = classified.quietRoutineSuccess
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
        let total = Double(clock() - started) / 1_000_000
        if quietRoutineSuccess,
           outcome == "sent",
           (200..<400).contains(status),
           total < Self.routineSuccessSlowThresholdMs {
            lock.unlock()
            return
        }
        let timings = [Phase.receive, .parse, .mainWait, .handler, .snapshot, .journalWait,
                       .encodeWait, .encode, .compress, .sendWait, .send].map {
            "\($0.rawValue)_ms=\(String(format: "%.2f", durations[$0, default: 0]))"
        }.joined(separator: " ")
        let line = "remote-request: id=\(id) method=\(method) route=\(route) "
            + "outcome=\(outcome) phase=\(phase.rawValue) status=\(status) bytes=\(bytes) wire_bytes=\(wireBytes) "
            + "total_ms=\(String(format: "%.2f", total)) \(timings)"
        lock.unlock()
        log(line)
    }

    private func accrue() {
        let now = clock()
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
    /// Whether at least one request byte has arrived for the current HTTP request cycle.
    /// Until bytes arrive, the socket is idle (including between keep-alive requests) and must not
    /// fire the slow-request watchdog. Confined to `queue`.
    private var hasReceivedRequestBytes = false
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
    var hasWatchdogArmed: Bool { onQueueSync { watchdog != nil } }
    var hasReceivedBytes: Bool { onQueueSync { hasReceivedRequestBytes } }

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
        socket.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                if self.idleTimer != nil && !self.hasReceivedRequestBytes {
                    self.closeSocket()
                } else {
                    self.finish("connection_error_\(RemoteRequestTrace.errorCode(error))")
                }
            }
        }
        socket.start(queue: queue)
    }

    /// Marks that the first request bytes arrived for this HTTP cycle, resetting trace timing
    /// (so keep-alive idle wait is excluded) and arming the slow-request watchdog. Called on `queue`.
    func noteRequestBytesArrived() {
        guard state == .active, !hasReceivedRequestBytes else { return }
        hasReceivedRequestBytes = true
        cancelIdleTimeout()
        trace.startRequestTiming()
        armWatchdog()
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
        hasReceivedRequestBytes = false
        configureKeepAlive(allowed: false, remaining: 0, idleTimeoutSeconds: 45)
        onKeepAliveCycleComplete = nil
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
