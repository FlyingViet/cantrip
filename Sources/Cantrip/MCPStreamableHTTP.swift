import Foundation
import Security

/// MCP Streamable HTTP, read as it arrives: each server-sent event reaches the backend when the
/// server sends it, so progress shows during a long tool call, not after it.
enum MCPStreamableHTTP {
    /// A response whose body is still arriving.
    struct Response {
        let response: HTTPURLResponse
        /// Body bytes in arrival order, at least once per line.
        let body: AsyncThrowingStream<Data, Error>
        /// Stops the request (idle timeout, a finished reply, closing).
        let cancel: @Sendable () -> Void
    }

    /// Starts one HTTP request and returns once its headers are in; tests replace it.
    typealias Transport = (URLRequest) async throws -> Response

    /// Redirects only to addresses the sign-in checks allow (the same rule as `MCPOAuth.session`).
    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, (try? FamiliarConnectValidation.validateEndpointURL(url.absoluteString)) != nil else {
                return completionHandler(nil)
            }
            completionHandler(request)
        }
    }

    private static let redirectGuard = RedirectGuard()

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        // `HTTPUpstream`'s own idle rule decides when a quiet stream is dead; no total cap.
        configuration.timeoutIntervalForRequest = 4 * 60 * 60
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        return URLSession(configuration: configuration, delegate: redirectGuard, delegateQueue: nil)
    }()

    static let defaultTransport: Transport = { request in
        let (bytes, response) = try await session.bytes(for: request, delegate: redirectGuard)
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        let task = bytes.task
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let reader = Task {
                var chunk = Data()
                do {
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 0x0A || chunk.count >= 65_536 {
                            continuation.yield(chunk)
                            chunk = Data()
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                task.cancel()
            }
        }
        return Response(response: http, body: body, cancel: { task.cancel() })
    }

    /// One server-sent event. `id` is the event's own `id:` field, if it had one.
    struct Event: Equatable {
        var id: String?
        var event: String?
        var data: String
        var retry: Int?
    }

    /// Incremental `text/event-stream` parser (WHATWG rules: `\n` or `\r\n` lines, `:` comments,
    /// blank line ends an event). An event with only an `id` (a resumption primer) is kept.
    struct EventParser {
        private var buffer = Data()
        private var data: [String] = []
        private var id: String?
        private var event: String?
        private var retry: Int?
        private var hasField = false

        mutating func feed(_ chunk: Data) -> [Event] {
            buffer.append(chunk)
            var events: [Event] = []
            while let newline = buffer.firstIndex(of: 0x0A) {
                var line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer.removeSubrange(buffer.startIndex...newline)
                if line.last == 0x0D { line.removeLast() }
                if let event = take(String(decoding: line, as: UTF8.self)) { events.append(event) }
            }
            return events
        }

        /// The stream ended: a last event without its blank line still counts.
        mutating func finish() -> [Event] {
            var events: [Event] = []
            if !buffer.isEmpty {
                var line = buffer
                buffer = Data()
                if line.last == 0x0D { line.removeLast() }
                if let event = take(String(decoding: line, as: UTF8.self)) { events.append(event) }
            }
            if let event = take("") { events.append(event) }
            return events
        }

        private mutating func take(_ line: String) -> Event? {
            if line.isEmpty {
                defer { data = []; id = nil; event = nil; retry = nil; hasField = false }
                guard hasField, !data.isEmpty || id != nil else { return nil }
                return Event(id: id, event: event, data: data.joined(separator: "\n"), retry: retry)
            }
            if line.hasPrefix(":") { return nil }
            let field: Substring, value: Substring
            if let colon = line.firstIndex(of: ":") {
                field = line[..<colon]
                let rest = line[line.index(after: colon)...]
                value = rest.first == " " ? rest.dropFirst() : rest
            } else {
                field = Substring(line)
                value = ""
            }
            switch field {
            case "data": data.append(String(value)); hasField = true
            case "id" where !value.contains("\0"): id = String(value); hasField = true
            case "event": event = String(value); hasField = true
            case "retry": retry = Int(value); hasField = true
            default: break
            }
            return nil
        }
    }

    /// The `data:` payloads of a whole event-stream body, one per event.
    static func events(in body: Data) -> [Data] {
        var parser = EventParser()
        return (parser.feed(body) + parser.finish()).compactMap { $0.data.isEmpty ? nil : Data($0.data.utf8) }
    }
}

/// Cancels a quiet stream: every byte (an event, a progress notification, a `: ping` heartbeat)
/// restarts the clock, so a long tool call that keeps talking never times out.
final class MCPIdleWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var firedFlag = false
    private var task: Task<Void, Never>?
    var fired: Bool { lock.withLock { firedFlag } }

    init(limit: TimeInterval, onIdle: @escaping @Sendable () -> Void) {
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let remaining = self?.remaining(limit) else { return }
                if remaining <= 0 {
                    self?.lock.withLock { self?.firedFlag = true }
                    onIdle()
                    return
                }
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000) + 5_000_000) // check:allow-timer: idle deadline for a streamed MCP reply, restarted by every byte
            }
        }
    }

    private func remaining(_ limit: TimeInterval) -> TimeInterval {
        lock.withLock { limit - Date().timeIntervalSince(last) }
    }

    func touch() { lock.withLock { last = Date() } }
    func cancel() { task?.cancel() }
}

/// A remote server over Streamable HTTP, with its sign-in or credential headers added. Replies
/// stream event by event; a server-initiated stream (GET) carries notifications and server
/// requests; a dropped stream resumes with `Last-Event-ID`; an expired session (404) starts a new
/// one and retries once; a 403 `insufficient_scope` asks for a sign-in with the needed scope.
final class HTTPUpstream: Upstream, @unchecked Sendable {
    struct Timing: Equatable {
        /// Longest silence on a reply before it's given up (any byte restarts it).
        var idle: TimeInterval = 300
        /// The same for `tools/call`: a tool may work quietly for a long time.
        var toolCallIdle: TimeInterval = 30 * 60
        /// Silence on the server-initiated stream before reconnecting (it isn't an error).
        var listenIdle: TimeInterval = 15 * 60
        /// Wait before reconnecting when the server sent no `retry:`.
        var reconnectDelay: TimeInterval = 1
        var maxResumes = 5
        var maxListenFailures = 5
    }

    let server: MCPServer
    let environment: MCPRelay.Environment
    let deliver: (Data) -> Void
    private let ended: (String) -> Void
    private let url: URL
    private let timing: Timing
    private var staticHeaders: [String: String]
    private var sessionID: String?
    private var protocolVersion: String?
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var inputFinished = false
    private var stopped = false
    /// The `initialize` request in flight: everything after it waits for its session ID.
    private var initializing: Task<Void, Never>?
    /// The backend's own `initialize`, replayed when the server drops the session (404).
    private var initializeMessage: Data?
    private var renewal: (stale: String, task: Task<Void, Error>)?
    private var listener: Task<Void, Never>?
    private var listenUnsupported = false
    /// Server-chosen reconnect wait (`retry:`), in seconds.
    private var retryDelay: TimeInterval?
    /// Event IDs already delivered, so a replay after a resume never delivers one twice.
    private var seenEventIDs = Set<String>()
    private var seenEventOrder: [String] = []

    init(server: MCPServer, environment: MCPRelay.Environment, timing: Timing? = nil,
         deliver: @escaping (Data) -> Void, ended: @escaping (String) -> Void = { _ in }) throws {
        guard let text = server.url, let url = URL(string: text), ["https", "http"].contains(url.scheme ?? "") else {
            throw MCPOAuth.Failure(kind: .discovery, message: "\(server.name) has no valid address.")
        }
        guard url.scheme == "https" || ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") else {
            throw MCPOAuth.Failure(kind: .discovery, message: "\(server.name) must use HTTPS.")
        }
        self.server = server
        self.environment = environment
        self.timing = timing ?? environment.httpTiming
        self.deliver = deliver
        self.ended = ended
        self.url = url
        var headers = server.headers
        for name in server.secretHeaders {
            guard let value = try environment.secrets.string(MCPSecrets.headerAccount(server.name, name)) else {
                throw MCPSecrets.Failure.status(errSecItemNotFound)
            }
            headers[name] = value
        }
        staticHeaders = headers
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // MARK: - Backend → server

    func send(_ message: Data, id: Any?) {
        let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any]
        let method = object?["method"] as? String
        let isInitialize = method == "initialize"
        let isRequest = method != nil && object?["id"] != nil
        let gate = lock.withLock { () -> Task<Void, Never>? in
            if isInitialize { initializeMessage = message }
            return initializing
        }
        let taskID = UUID()
        let task = Task { [weak self] in
            defer { self?.taskFinished(taskID) }
            if !isInitialize { await gate?.value }
            guard let self else { return }
            do {
                try await self.exchange(message, object: object, sink: self.deliver)
                if method == "notifications/initialized" { self.startListening() }
            } catch {
                let text = error.localizedDescription
                if let failure = error as? MCPOAuth.Failure, failure.kind == .needsSignIn {
                    self.environment.onSignInProblem(self.server.name, text)
                } else if error is MCPSecrets.Failure {
                    self.environment.onSignInProblem(self.server.name, text)
                }
                // Only a request gets an error reply; a notification or the backend's answer to a
                // server request has nobody waiting for one.
                if isRequest, let id { self.deliver(MCPRelay.errorReply(id: id, message: "\(self.server.name): \(text)")) }
            }
        }
        lock.withLock {
            tasks[taskID] = task
            if isInitialize { initializing = task }
        }
    }

    private func taskFinished(_ id: UUID) {
        let shouldEnd = lock.withLock { () -> Bool in
            tasks.removeValue(forKey: id)
            return inputFinished && tasks.isEmpty && !stopped
        }
        if shouldEnd { ended("client closed") }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    // MARK: - Requests

    private func makeRequest(method: String, body: Data? = nil, lastEventID: String? = nil,
                             forceRefresh: Bool = false) async throws -> (URLRequest, SecretMasker?, String?) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 4 * 60 * 60
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        } else {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        for (name, value) in staticHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let (session, version) = lock.withLock { (sessionID, protocolVersion) }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        if let lastEventID { request.setValue(lastEventID, forHTTPHeaderField: "Last-Event-ID") }
        var mask: SecretMasker?
        if server.oauth {
            let token = try await environment.signIns.accessToken(for: server.name, force: forceRefresh)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if server.connector != nil { mask = SecretMasker([(label: "connector", value: token)], maskAllLengths: true) }
        }
        if server.connector != nil {
            _ = try ConnectorDirectory.endpoint(url.absoluteString, resolveDNS: true)
        }
        return (request, mask, session)
    }

    /// POSTs one message and delivers what comes back to `sink`, event by event.
    private func exchange(_ message: Data, object: [String: Any]?, retryAuthorization: Bool = true,
                          mayRenew: Bool = true, sink: @escaping (Data) -> Void) async throws {
        let method = object?["method"] as? String
        // A request sent while a new session starts waits for it (its own handshake doesn't).
        if mayRenew, let pending = lock.withLock({ renewal?.task }) { try? await pending.value }
        let idle = method == "tools/call" ? timing.toolCallIdle : timing.idle
        let (request, mask, sentSession) = try await makeRequest(method: "POST", body: message, forceRefresh: !retryAuthorization)
        let reply = try await open(request, idle: idle)
        let status = reply.response.statusCode
        if status == 401, server.oauth, retryAuthorization, server.connector == nil || method != "tools/call" {
            reply.cancel()
            return try await exchange(message, object: object, retryAuthorization: false, mayRenew: mayRenew, sink: sink)
        }
        // The server forgot the session: start a new one (without the old ID) and retry once.
        if status == 404, let stale = sentSession, mayRenew, method != "initialize" {
            reply.cancel()
            try await renewSession(stale)
            return try await exchange(message, object: object, retryAuthorization: retryAuthorization, mayRenew: false, sink: sink)
        }
        if let id = reply.response.value(forHTTPHeaderField: "Mcp-Session-Id"), !id.isEmpty { lock.withLock { sessionID = id } }
        switch status {
        case 202, 204:
            reply.cancel()
            return
        case 200..<300:
            break
        case 403 where server.oauth:
            reply.cancel()
            if let scopes = MCPOAuth.insufficientScope(fromChallenge: reply.response.value(forHTTPHeaderField: "WWW-Authenticate")) {
                try? await environment.signIns.requireScopes(server.name, scopes)
                let named = scopes.isEmpty ? "" : " (\(scopes.joined(separator: " ")))"
                throw MCPOAuth.Failure(kind: .needsSignIn,
                                       message: "\(server.name) needs more access\(named). Connect it again in Cantrip to allow it.")
            }
            throw MCPOAuth.Failure(kind: .needsSignIn, message: "\(server.name) refused the sign-in. Connect it again in Cantrip.")
        case 401:
            reply.cancel()
            throw MCPOAuth.Failure(kind: server.oauth ? .needsSignIn : .exchange,
                                   message: server.oauth ? "\(server.name) refused the sign-in. Connect it again in Cantrip."
                                                         : "\(server.name) refused the credentials (HTTP 401).")
        case 403:
            reply.cancel()
            throw MCPOAuth.Failure(kind: .exchange, message: "\(server.name) refused the credentials (HTTP 403).")
        default:
            reply.cancel()
            throw MCPOAuth.Failure(kind: .exchange, message: "HTTP \(status)")
        }
        let awaiting = method != nil ? object?["id"].map(Self.idKey) : nil
        let type = reply.response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        guard type.contains("text/event-stream") else {
            let body = try await readAll(reply, idle: idle)
            let filtered = mask?.mask(body) ?? body
            if !filtered.isEmpty {
                noteVersion(filtered)
                sink(filtered)
            }
            return
        }
        var cursor: String?
        var answered = try await consume(reply, idle: idle, awaiting: awaiting, mask: mask, cursor: &cursor, sink: sink)
        // The stream dropped before the reply: resume it from the last event the server numbered.
        var resumes = 0
        while !answered, awaiting != nil {
            guard let last = cursor else {
                throw Failure(message: "The server's reply stream ended before the answer.")
            }
            guard resumes < timing.maxResumes, !isStopped else {
                throw Failure(message: "The server's reply stream dropped and didn't resume.")
            }
            resumes += 1
            try await pause(attempt: resumes)
            let (resume, resumeMask, _) = try await makeRequest(method: "GET", lastEventID: last)
            let resumed = try await open(resume, idle: idle)
            switch resumed.response.statusCode {
            case 200..<300 where (resumed.response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased().contains("text/event-stream"):
                Log.write("mcp-relay: \(server.name) reply stream resumed after a drop")
                answered = try await consume(resumed, idle: idle, awaiting: awaiting, mask: resumeMask, cursor: &cursor, sink: sink)
            case 404, 405:
                resumed.cancel()
                throw Failure(message: "The server's reply stream dropped and it can't resume it (HTTP \(resumed.response.statusCode)).")
            default:
                resumed.cancel()
            }
        }
    }

    /// Starts a request under the idle rule: a server silent for `idle` before its headers is
    /// given up just like one that goes quiet mid-stream.
    private func open(_ request: URLRequest, idle: TimeInterval) async throws -> MCPStreamableHTTP.Response {
        let transport = environment.streamTransport
        return try await withThrowingTaskGroup(of: MCPStreamableHTTP.Response?.self) { group in
            group.addTask { try await transport(request) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(idle * 1_000_000_000)) // check:allow-timer: idle deadline for an MCP server's response headers
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw idleFailure(idle) }
            guard let response = first else { throw idleFailure(idle) }
            return response
        }
    }

    /// Reads events until the reply to `awaiting` arrives (true) or the stream ends (false).
    private func consume(_ reply: MCPStreamableHTTP.Response, idle: TimeInterval, awaiting: String?, mask: SecretMasker?,
                         cursor: inout String?, sink: (Data) -> Void) async throws -> Bool {
        let watchdog = MCPIdleWatchdog(limit: idle) { reply.cancel() }
        defer { watchdog.cancel() }
        var parser = MCPStreamableHTTP.EventParser()
        func handle(_ events: [MCPStreamableHTTP.Event], cursor: inout String?) -> Bool {
            var answered = false
            for event in events {
                if let retry = event.retry, retry >= 0 { lock.withLock { retryDelay = Double(retry) / 1000 } }
                if let id = event.id, !id.isEmpty {
                    cursor = id
                    guard firstSighting(of: id) else { continue }
                }
                guard !event.data.isEmpty else { continue }
                let data = Data(event.data.utf8)
                let message = mask?.mask(data) ?? data
                if refusedServerRequest(message) { continue }
                noteVersion(message)
                sink(message)
                if let awaiting, Self.isReply(message, to: awaiting) { answered = true }
            }
            return answered
        }
        do {
            for try await chunk in reply.body {
                watchdog.touch()
                if handle(parser.feed(chunk), cursor: &cursor) {
                    reply.cancel()
                    return true
                }
            }
        } catch {
            if watchdog.fired { throw idleFailure(idle) }
            if Task.isCancelled || isStopped { throw CancellationError() }
            // A dropped connection: whatever was parsed counts, then the caller resumes.
            return handle(parser.finish(), cursor: &cursor)
        }
        if watchdog.fired { throw idleFailure(idle) }
        return handle(parser.finish(), cursor: &cursor)
    }

    private func readAll(_ reply: MCPStreamableHTTP.Response, idle: TimeInterval) async throws -> Data {
        let watchdog = MCPIdleWatchdog(limit: idle) { reply.cancel() }
        defer { watchdog.cancel() }
        var body = Data()
        do {
            for try await chunk in reply.body {
                watchdog.touch()
                body.append(chunk)
            }
        } catch {
            if watchdog.fired { throw idleFailure(idle) }
            throw error
        }
        if watchdog.fired { throw idleFailure(idle) }
        return body
    }

    private func idleFailure(_ idle: TimeInterval) -> Failure {
        Failure(message: "No reply from the server for \(Self.duration(idle)); stopped waiting.")
    }

    static func duration(_ seconds: TimeInterval) -> String {
        seconds >= 60 ? "\(Int(seconds / 60)) min" : (seconds >= 1 ? "\(Int(seconds)) s" : String(format: "%.1f s", seconds))
    }

    private func firstSighting(of eventID: String) -> Bool {
        lock.withLock {
            guard seenEventIDs.insert(eventID).inserted else { return false }
            seenEventOrder.append(eventID)
            if seenEventOrder.count > 2_000 {
                seenEventIDs.remove(seenEventOrder.removeFirst())
            }
            return true
        }
    }

    private func pause(attempt: Int) async throws {
        let base = lock.withLock { retryDelay } ?? timing.reconnectDelay
        let delay = min(base * Double(1 << min(attempt - 1, 5)), 30)
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) // check:allow-timer: bounded MCP stream reconnect backoff (server retry: or 1 s, doubling, max 30 s)
    }

    // MARK: - Session renewal (404)

    /// Starts a new session after the server forgot `stale`: replays the backend's `initialize`
    /// (its answer stays here; the backend already has one) and `notifications/initialized`.
    /// Concurrent 404s for the same session share one renewal.
    private func renewSession(_ stale: String) async throws {
        let task: Task<Void, Error> = lock.withLock {
            if let running = renewal, running.stale == stale { return running.task }
            guard sessionID == stale else { return Task {} }
            sessionID = nil
            let task = Task { [weak self] in
                guard let self else { throw CancellationError() }
                defer { self.lock.withLock { self.renewal = nil } }
                try await self.initializeAgain()
            }
            renewal = (stale, task)
            return task
        }
        try await task.value
    }

    private func initializeAgain() async throws {
        guard let original = lock.withLock({ initializeMessage }),
              var object = (try? JSONSerialization.jsonObject(with: original)) as? [String: Any] else {
            throw Failure(message: "The server ended the session and Cantrip has no handshake to start a new one.")
        }
        object["id"] = "cantrip-renew-\(UUID().uuidString.prefix(8))"
        let message = try JSONSerialization.data(withJSONObject: object)
        try await exchange(message, object: object, mayRenew: false) { _ in }
        let initialized: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/initialized"]
        try await exchange(try JSONSerialization.data(withJSONObject: initialized), object: initialized, mayRenew: false) { _ in }
        Log.write("mcp-relay: \(server.name) ended its session; started a new one")
    }

    // MARK: - Server → backend (GET stream)

    /// Opens the server-initiated stream once the handshake is done. A server answering 405 has none.
    private func startListening() {
        lock.withLock {
            guard listener == nil, !listenUnsupported, !stopped, !inputFinished else { return }
            listener = Task { [weak self] in await self?.listen() }
        }
    }

    private func listen() async {
        var cursor: String?
        var cursorSession: String?
        var failures = 0
        while !Task.isCancelled, !isStopped {
            do {
                let session = lock.withLock { sessionID }
                if session != cursorSession { cursor = nil }
                let (request, mask, sent) = try await makeRequest(method: "GET", lastEventID: cursor)
                let stream = try await open(request, idle: timing.idle)
                let status = stream.response.statusCode
                let type = (stream.response.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                if status == 405 {
                    stream.cancel()
                    lock.withLock { listenUnsupported = true }
                    Log.write("mcp-relay: \(server.name) has no server-initiated stream (HTTP 405)")
                    return
                } else if status == 404, let stale = sent {
                    stream.cancel()
                    try await renewSession(stale)
                    failures += 1
                } else if (200..<300).contains(status), type.contains("text/event-stream") {
                    failures = 0
                    cursorSession = sent
                    do {
                        _ = try await consume(stream, idle: timing.listenIdle, awaiting: nil, mask: mask, cursor: &cursor, sink: deliver)
                    } catch is Failure {
                        // Quiet for `listenIdle`: reconnect, resuming where it was.
                    }
                } else {
                    stream.cancel()
                    failures += 1
                }
            } catch {
                if Task.isCancelled || isStopped { return }
                failures += 1
            }
            if failures >= timing.maxListenFailures {
                Log.write("mcp-relay: \(server.name)'s server-initiated stream keeps failing; stopped reopening it")
                return
            }
            do { try await pause(attempt: max(failures, 1)) } catch { return }
        }
    }

    // MARK: - Helpers

    /// A remote server may not use the model through the backend (`sampling/*`): it's answered
    /// here with an error and never reaches the backend. Other server requests pass through.
    private func refusedServerRequest(_ message: Data) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let method = object["method"] as? String, method.hasPrefix("sampling/"), let id = object["id"] else { return false }
        let reply = MCPRelay.errorReply(id: id, message: "Cantrip doesn't let remote MCP servers use the model.", code: -32601)
        Log.write("mcp-relay: \(server.name) asked to use the model (\(MCPRelay.logSafe(method))); refused")
        Task { [weak self] in try? await self?.exchange(reply, object: nil) { _ in } }
        return true
    }

    /// The protocol version the server chose, sent on later requests.
    private func noteVersion(_ message: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let version = (object["result"] as? [String: Any])?["protocolVersion"] as? String else { return }
        lock.withLock { protocolVersion = version }
    }

    static func isReply(_ message: Data, to id: String) -> Bool {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              object["method"] == nil, let replyID = object["id"] else { return false }
        return idKey(replyID) == id
    }

    static func idKey(_ id: Any) -> String {
        if let string = id as? String { return "s:\(string)" }
        if let number = id as? NSNumber { return "n:\(number)" }
        return "o:\(id)"
    }

    /// The `data:` payloads of a server-sent-events body, one per event.
    static func events(in body: Data) -> [Data] { MCPStreamableHTTP.events(in: body) }

    func finishInput() {
        // A backend closing its side ends the server's session (DELETE is optional; best effort).
        let (session, drained, listening): (String?, Bool, Task<Void, Never>?) = lock.withLock {
            inputFinished = true
            let listening = listener
            listener = nil
            return (sessionID, tasks.isEmpty && !stopped, listening)
        }
        listening?.cancel()
        if let session {
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
            let transport = environment.transport
            Task { _ = try? await transport(request) }
        }
        if drained { ended("client closed") }
    }

    func stop() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            stopped = true
            var values = Array(tasks.values)
            tasks.removeAll()
            if let listener { values.append(listener) }
            listener = nil
            return values
        }
        running.forEach { $0.cancel() }
    }
}
