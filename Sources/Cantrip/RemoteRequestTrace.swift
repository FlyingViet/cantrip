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

    func report(outcome: String, terminal: Bool) {
        lock.lock()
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
    let trace: RemoteRequestTrace
    private let queue: DispatchQueue
    private let sendTimeout: TimeInterval
    private let drainTimeout: TimeInterval
    private var watchdog: DispatchSourceTimer?
    private var sendDeadline: DispatchWorkItem?
    private var drainTimer: DispatchSourceTimer?
    private var state: State = .active
    private var peerReadClosed = false

    init(socket: NWConnection, queue: DispatchQueue, sendTimeout: TimeInterval = 15,
         drainTimeout: TimeInterval = 3,
         log: @escaping (String) -> Void = Log.write) {
        self.socket = socket
        self.queue = queue
        self.sendTimeout = sendTimeout
        self.drainTimeout = drainTimeout
        trace = RemoteRequestTrace(log: log)
    }

    /// Notes that the peer already sent EOF while transmitting its request, so post-send
    /// draining cannot rely on an immediate receive EOF to tell when the peer finished reading.
    func markPeerReadClosed() {
        peerReadClosed = true
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.trace.report(outcome: "slow", terminal: false)
        }
        watchdog = timer
        timer.resume()
        socket.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                self.finish("connection_error_\(RemoteRequestTrace.errorCode(error))")
            }
        }
        socket.start(queue: queue)
    }

    func send(_ response: Data, status: Int, bodyBytes: Int, wireBytes: Int? = nil) {
        trace.response(status: status, bytes: bodyBytes, wireBytes: wireBytes)
        trace.enter(.sendWait)
        queue.async { [self] in
            guard self.state == .active else { return }
            self.trace.enter(.send)
            let deadline = DispatchWorkItem { [weak self] in
                self?.finish("send_timeout")
            }
            self.sendDeadline = deadline
            self.queue.asyncAfter(deadline: .now() + self.sendTimeout, execute: deadline)
            self.socket.send(
                content: response,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { error in
                    if let error {
                        self.finish("send_error_\(RemoteRequestTrace.errorCode(error))")
                    } else {
                        self.finishSent()
                    }
                }
            )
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
        queue.sync {
            guard state == .active else { return nil }
            state = .closed
            watchdog?.cancel()
            watchdog = nil
            sendDeadline?.cancel()
            sendDeadline = nil
            drainTimer?.cancel()
            drainTimer = nil
            socket.stateUpdateHandler = nil
            trace.response(status: status, bytes: 0)
            trace.report(outcome: outcome, terminal: true)
            return socket
        }
    }

    /// Final write has entered the TLS/TCP stack with `.finalMessage`. Report `"sent"` immediately
    /// so latency metrics are not inflated, then let the peer finish reading and close its side
    /// (bounded by `drainTimeout`) before cancelling `socket`.
    private func finishSent() {
        guard state == .active else { return }
        state = .draining
        watchdog?.cancel()
        watchdog = nil
        sendDeadline?.cancel()
        sendDeadline = nil
        trace.report(outcome: "sent", terminal: true)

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
        trace.report(outcome: outcome, terminal: true)
        socket.stateUpdateHandler = nil
        socket.cancel()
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
        socket.stateUpdateHandler = nil
        socket.cancel()
    }

    deinit {
        watchdog?.cancel()
        sendDeadline?.cancel()
        drainTimer?.cancel()
    }
}
