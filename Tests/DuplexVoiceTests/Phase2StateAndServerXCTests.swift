import Foundation
import Network
import XCTest
@testable import Cantrip

final class Phase2StateAndServerXCTests: XCTestCase {

    // MARK: - Helpers

    /// Minimal raw HTTP/1.1 client over a single `NWConnection` so tests can verify true
    /// single-socket Keep-Alive reuse, pipelining, `Connection: close`, and idle timeouts.
    private final class RawHTTPClient: @unchecked Sendable {
        struct Response {
            let status: Int
            let headers: [String: String]
            let body: Data
        }

        let connection: NWConnection
        private let queue = DispatchQueue(label: "cantrip.test.raw-http")
        private let lock = NSLock()
        private var buffer = Data()
        private var closed = false
        private var waiters: [() -> Void] = []

        init(port: Int, tlsPSKToken: String? = nil) throws {
            let params: NWParameters
            if let token = tlsPSKToken {
                params = RemoteLANProtocol.parameters(token: token)
            } else {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                params = NWParameters(tls: nil, tcp: tcp)
            }
            let conn = NWConnection(
                host: NWEndpoint.Host("127.0.0.1"),
                port: NWEndpoint.Port(rawValue: UInt16(port))!,
                using: params
            )
            self.connection = conn

            let readySem = DispatchSemaphore(value: 0)
            var readyError: Error?
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    readySem.signal()
                case .failed(let err):
                    readyError = err
                    self?.markClosed()
                    readySem.signal()
                case .cancelled:
                    self?.markClosed()
                    readySem.signal()
                default:
                    break
                }
            }
            conn.start(queue: queue)
            guard readySem.wait(timeout: .now() + 5) == .success else {
                conn.cancel()
                throw NSError(domain: "RawHTTPClient", code: 1, userInfo: [NSLocalizedDescriptionKey: "connect timeout"])
            }
            if let readyError {
                conn.cancel()
                throw readyError
            }
            startReceive()
        }

        deinit {
            connection.cancel()
        }

        func close() {
            connection.cancel()
            markClosed()
        }

        private func markClosed() {
            let pending: [() -> Void] = lock.withLock {
                closed = true
                let list = waiters
                waiters.removeAll()
                return list
            }
            for w in pending { w() }
        }

        private func notifyWaiters() {
            let pending: [() -> Void] = lock.withLock {
                let list = waiters
                waiters.removeAll()
                return list
            }
            for w in pending { w() }
        }

        private func startReceive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    self.lock.withLock { self.buffer.append(data) }
                    self.notifyWaiters()
                }
                if isComplete || error != nil {
                    self.markClosed()
                    return
                }
                self.startReceive()
            }
        }

        func sendRaw(_ text: String) throws {
            let data = Data(text.utf8)
            let sem = DispatchSemaphore(value: 0)
            var sendErr: Error?
            connection.send(content: data, completion: .contentProcessed { err in
                sendErr = err
                sem.signal()
            })
            guard sem.wait(timeout: .now() + 5) == .success else {
                throw NSError(domain: "RawHTTPClient", code: 2, userInfo: [NSLocalizedDescriptionKey: "send timeout"])
            }
            if let sendErr { throw sendErr }
        }

        func readResponse(timeout: TimeInterval = 5) throws -> Response {
            let deadline = Date().addingTimeInterval(timeout)
            let sep = Data("\r\n\r\n".utf8)
            while true {
                let parsed: Response? = lock.withLock {
                    guard let range = buffer.range(of: sep) else { return nil }
                    let headData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                    guard let headStr = String(data: headData, encoding: .utf8) else { return nil }
                    let lines = headStr.components(separatedBy: "\r\n")
                    guard let statusLine = lines.first else { return nil }
                    let parts = statusLine.split(separator: " ")
                    guard parts.count >= 2, let code = Int(parts[1]) else { return nil }
                    var headers: [String: String] = [:]
                    for line in lines.dropFirst() {
                        guard let colon = line.firstIndex(of: ":") else { continue }
                        let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                        let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                    let bodyStart = range.upperBound
                    let contentLength = headers["content-length"].flatMap(Int.init) ?? 0
                    if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                        // Read until first chunk for SSE or simple chunked inspection.
                        guard buffer.count > bodyStart else { return nil }
                        let body = buffer.subdata(in: bodyStart..<buffer.endIndex)
                        buffer.removeAll()
                        return Response(status: code, headers: headers, body: body)
                    }
                    guard buffer.count - bodyStart >= contentLength else { return nil }
                    let bodyEnd = bodyStart + contentLength
                    let body = buffer.subdata(in: bodyStart..<bodyEnd)
                    buffer.removeSubrange(buffer.startIndex..<bodyEnd)
                    return Response(status: code, headers: headers, body: body)
                }
                if let parsed { return parsed }
                let isClosed = lock.withLock { closed }
                if isClosed {
                    throw NSError(domain: "RawHTTPClient", code: 3, userInfo: [NSLocalizedDescriptionKey: "connection closed before response"])
                }
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 {
                    throw NSError(domain: "RawHTTPClient", code: 4, userInfo: [NSLocalizedDescriptionKey: "response timeout"])
                }
                let sem = DispatchSemaphore(value: 0)
                lock.withLock {
                    if closed {
                        sem.signal()
                    } else {
                        waiters.append { sem.signal() }
                    }
                }
                _ = sem.wait(timeout: .now() + min(remaining, 0.2))
            }
        }

        func waitForEOF(timeout: TimeInterval = 3) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if lock.withLock({ closed }) { return true }
                let sem = DispatchSemaphore(value: 0)
                lock.withLock {
                    if closed {
                        sem.signal()
                    } else {
                        waiters.append { sem.signal() }
                    }
                }
                _ = sem.wait(timeout: .now() + 0.1)
            }
            return lock.withLock { closed }
        }
    }

    // MARK: - Pillar 1: Lock-Free MVCC Snapshots Off @MainActor

    @MainActor
    func testMVCCReadsNeverBlockWhenMainActorIsStalled() throws {
        let prevHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = prevHomeEnabled }

        let manager = SessionManager()
        let chat = ChatSession()
        let userMsg = ChatMessage(role: .user, text: "Verify lock-free MVCC read path")
        let act = ToolActivity(
            id: "act-mvcc-1",
            title: "Inspecting snapshot",
            toolName: "view",
            state: .succeeded,
            input: "RemoteMVCCSnapshots.swift",
            output: "OK",
            fileChanges: []
        )
        let assistantMsg = ChatMessage(
            role: .assistant,
            text: String(repeating: "Immutable MVCC snapshot payload line for gzip and ETag verification.\n", count: 80),
            activities: [act],
            thinking: "Confirming off-MainActor read isolation"
        )
        chat.messages = [userMsg, assistantMsg]
        manager.sessions.append(chat)
        let chatID = chat.id
        let assistantMsgID = assistantMsg.id

        let logsLock = NSLock()
        var traceLogs: [String] = []
        let server = RemoteControlServer(manager: manager, requestLog: { line in
            logsLock.withLock { traceLogs.append(line) }
        })
        server.advertisesLANService = false
        let port = Int.random(in: 24_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        server.publishMVCCSnapshot()

        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        let routes = [
            "/api/v1/sessions",
            "/api/v1/sessions/\(chatID.uuidString)?history=recent",
            "/api/v1/sessions/\(chatID.uuidString)?history=recent&afterSeq=0",
            "/api/v1/sessions/\(chatID.uuidString)/messages/\(assistantMsgID.uuidString)/reasoning",
            "/api/v1/home",
            "/api/v1/home/tasks",
        ]

        // Now stall @MainActor synchronously on `group.wait` while background threads fire all 6
        // HTTP GET routes + SSE + ETag/304! Any handler that hops onto @MainActor would deadlock
        // until the wait times out — proving zero MainActor stalls on the read path.
        let group = DispatchGroup()
        let resultsLock = NSLock()
        var failures: [String] = []
        var capturedETag: String?
        let started = Date()

        for path in routes {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    let client = try RawHTTPClient(port: port)
                    defer { client.close() }
                    let req = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nAccept-Encoding: gzip\r\nConnection: close\r\n\r\n"
                    try client.sendRaw(req)
                    let resp = try client.readResponse(timeout: 2.0)
                    if resp.status != 200 {
                        resultsLock.withLock { failures.append("\(path) returned \(resp.status)") }
                    }
                    if path == "/api/v1/sessions", let etag = resp.headers["etag"] {
                        resultsLock.withLock { capturedETag = etag }
                    }
                } catch {
                    resultsLock.withLock { failures.append("\(path) error: \(error)") }
                }
            }
        }

        // Also open an SSE stream while @MainActor is frozen and assert it immediately replies 200!
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            do {
                let client = try RawHTTPClient(port: port)
                defer { client.close() }
                let req = "GET /api/v1/sessions/\(chatID.uuidString)/events HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nAccept: text/event-stream\r\n\r\n"
                try client.sendRaw(req)
                let resp = try client.readResponse(timeout: 2.0)
                if resp.status != 200 {
                    resultsLock.withLock { failures.append("SSE returned \(resp.status)") }
                }
            } catch {
                resultsLock.withLock { failures.append("SSE error: \(error)") }
            }
        }

        // Main thread is completely stalled here (no RunLoop pump, no MainActor drain)!
        XCTAssertEqual(group.wait(timeout: .now() + 4.0), .success, "MVCC reads must complete without needing MainActor")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(failures.isEmpty, "All MVCC reads must succeed while MainActor is blocked: \(failures)")
        XCTAssertLessThan(elapsed, 2.5, "Concurrent MVCC reads must finish promptly while MainActor is stalled (elapsed=\(elapsed)s)")

        // Verify ETag 304 also works off @MainActor while MainActor is STILL blocked!
        if let etag = capturedETag {
            let etagGroup = DispatchGroup()
            var etagStatus = 0
            etagGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { etagGroup.leave() }
                if let client = try? RawHTTPClient(port: port) {
                    defer { client.close() }
                    try? client.sendRaw("GET /api/v1/sessions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nIf-None-Match: \(etag)\r\nConnection: close\r\n\r\n")
                    if let resp = try? client.readResponse(timeout: 2.0) {
                        etagStatus = resp.status
                    }
                }
            }
            XCTAssertEqual(etagGroup.wait(timeout: .now() + 3.0), .success)
            XCTAssertEqual(etagStatus, 304, "ETag/304 must work on off-MainActor MVCC responses")
        }

        // Brief yield for async trace logging, then assert main_wait_ms=0.00 across MVCC reads.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let logs = logsLock.withLock { traceLogs }
        let mvccLogs = logs.filter { $0.contains("main_wait_ms=0.00") }
        XCTAssertGreaterThanOrEqual(mvccLogs.count, routes.count, "MVCC reads must record main_wait_ms=0.00: \(logs)")

        // Switch session to private and verify synchronous MVCC revocation immediately yields 404 (even while MainActor is stalled)!
        chat.isPrivate = true
        let privGroup = DispatchGroup()
        var privStatus = 0
        privGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { privGroup.leave() }
            if let privClient = try? RawHTTPClient(port: port) {
                defer { privClient.close() }
                try? privClient.sendRaw("GET /api/v1/sessions/\(chatID.uuidString)?history=recent HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n")
                if let resp = try? privClient.readResponse(timeout: 2.0) {
                    privStatus = resp.status
                }
            }
        }
        XCTAssertEqual(privGroup.wait(timeout: .now() + 3.0), .success)
        XCTAssertEqual(privStatus, 404, "Private session must be synchronously evicted from MVCC snapshot hub")

        // Verify Private Local transcripts NEVER enter the MVCC snapshot hub!
        let localPriv = ChatSession(id: ChatSession.privateLocalID)
        localPriv.messages = [ChatMessage(role: .user, text: "Local private secret")]
        manager.sessions.append(localPriv)
        server.publishMVCCSnapshot()
        XCTAssertNil(
            server.mvccHub.currentSnapshot()?.sessionsByID[ChatSession.privateLocalID],
            "Private Local transcripts must never be cached inside RemoteMVCCSnapshotHub"
        )
    }

    // MARK: - Pillar 2: Bounded HTTP/1.1 Keep-Alive (Loopback + TLS-PSK LAN)

    func testImmediateCloseSurvivesLastOwnerRelease() {
        let queue = DispatchQueue(label: "cantrip.test.remote-close")
        let socket = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { socket.cancel() }
        let closed = expectation(description: "Remote socket closure completes")

        queue.sync {
            var request: RemoteRequestConnection? = RemoteRequestConnection(
                socket: socket, queue: queue, log: { _ in }
            )
            request?.onClosed = { closed.fulfill() }
            request?.closeImmediately()
            request = nil
        }

        wait(for: [closed], timeout: 2)
    }

    func testAbandonedActiveConnectionCancelsSocket() {
        let queue = DispatchQueue(label: "cantrip.test.remote-abandoned")
        let socket = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        defer { socket.cancel() }
        let cancelled = expectation(description: "Abandoned remote socket is cancelled")
        socket.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.fulfill() }
        }

        queue.sync {
            socket.start(queue: queue)
            _ = RemoteRequestConnection(socket: socket, queue: queue, log: { _ in })
        }

        wait(for: [cancelled], timeout: 2)
    }

    @MainActor
    func testHTTP11KeepAliveSequentialPipelinedMaxAndIdleClose() async throws {
        let manager = SessionManager()
        let chat = ChatSession()
        chat.messages = [ChatMessage(role: .user, text: "Keep-alive test")]
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        server.keepAliveEnabled = true
        server.keepAliveMaxRequests = 4
        server.keepAliveIdleTimeout = 0.5
        server.requestReadTimeout = 0.6
        server.maxActiveConnections = 4
        let port = Int.random(in: 25_000...46_000)
        let lanPort = port + 1
        let token = UUID().uuidString
        server.start(port: port, token: token, lanPort: lanPort, servesLAN: true)
        defer { server.stop() }
        server.publishMVCCSnapshot()

        let readyDeadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < readyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        // Wait briefly for TLS-PSK LAN listener too.
        let lanDeadline = Date().addingTimeInterval(5)
        while server.activeLANPort == nil && Date() < lanDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let boundLANPort = server.activeLANPort

        try await Task.detached(priority: .userInitiated) {
            // 1. Single TCP socket: 2 sequential requests + 2 pipelined requests in one write -> closes cleanly at max=4.
            do {
                let client = try RawHTTPClient(port: port)
                defer { client.close() }

                try client.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
                let r1 = try client.readResponse()
                XCTAssertEqual(r1.status, 200)
                XCTAssertEqual(r1.headers["connection"]?.lowercased(), "keep-alive")
                XCTAssertTrue((r1.headers["keep-alive"] ?? "").contains("max=3"), "headers=\(r1.headers)")

                try client.sendRaw("GET /api/v1/sessions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
                let r2 = try client.readResponse()
                XCTAssertEqual(r2.status, 200)
                XCTAssertEqual(r2.headers["connection"]?.lowercased(), "keep-alive")
                XCTAssertTrue((r2.headers["keep-alive"] ?? "").contains("max=2"), "headers=\(r2.headers)")

                // Send 2 pipelined requests back-to-back in a single TCP write.
                let pipelined =
                    "GET /api/v1/ready HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n" +
                    "GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n"
                try client.sendRaw(pipelined)

                let r3 = try client.readResponse()
                XCTAssertEqual(r3.status, 200)
                XCTAssertEqual(r3.headers["connection"]?.lowercased(), "keep-alive")
                XCTAssertTrue((r3.headers["keep-alive"] ?? "").contains("max=1"), "headers=\(r3.headers)")

                let r4 = try client.readResponse()
                XCTAssertEqual(r4.status, 200)
                XCTAssertEqual(r4.headers["connection"]?.lowercased(), "close", "4th request must hit max=4 and close")
                XCTAssertTrue(client.waitForEOF(timeout: 2.0), "Server must close socket after hitting keepAliveMaxRequests")
            }

            // 2. Idle timeout closes persistent keep-alive socket cleanly after 0.5s of inactivity.
            do {
                let client = try RawHTTPClient(port: port)
                defer { client.close() }
                try client.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
                let r1 = try client.readResponse()
                XCTAssertEqual(r1.status, 200)
                XCTAssertEqual(r1.headers["connection"]?.lowercased(), "keep-alive")
                XCTAssertTrue(client.waitForEOF(timeout: 2.5), "Idle keep-alive socket must close after idle timeout")
            }

            // 3. Explicit `Connection: close` closes immediately.
            do {
                let client = try RawHTTPClient(port: port)
                defer { client.close() }
                try client.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nConnection: close\r\n\r\n")
                let r1 = try client.readResponse()
                XCTAssertEqual(r1.status, 200)
                XCTAssertEqual(r1.headers["connection"]?.lowercased(), "close")
                XCTAssertTrue(client.waitForEOF(timeout: 2.0))
            }

            // 4. Auth error (401) always closes socket cleanly instead of leaving an unauthenticated keep-alive open.
            do {
                let client = try RawHTTPClient(port: port)
                defer { client.close() }
                try client.sendRaw("GET /api/v1/sessions HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer wrong\r\n\r\n")
                let r1 = try client.readResponse()
                XCTAssertEqual(r1.status, 401)
                XCTAssertEqual(r1.headers["connection"]?.lowercased(), "close")
                XCTAssertTrue(client.waitForEOF(timeout: 2.0))
            }

            // 5. Slowloris partial-request stall hits absolute read deadline (408) and closes cleanly!
            do {
                let slowClient = try RawHTTPClient(port: port)
                defer { slowClient.close() }
                try slowClient.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n")
                Thread.sleep(forTimeInterval: 0.2)
                try slowClient.sendRaw("X-Drip: 1\r\n")
                let resp = try slowClient.readResponse(timeout: 2.5)
                XCTAssertEqual(resp.status, 408, "Partial-request Slowloris stall must return 408 Request Timeout")
                XCTAssertEqual(resp.headers["connection"]?.lowercased(), "close")
                XCTAssertTrue(slowClient.waitForEOF(timeout: 2.0))
            }

            // 6. Oversized headers (> 64 KiB) return 431 and close cleanly!
            do {
                let bigClient = try RawHTTPClient(port: port)
                defer { bigClient.close() }
                let hugeHeader = "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: " + String(repeating: "A", count: 70_000) + "\r\n\r\n"
                try bigClient.sendRaw(hugeHeader)
                let resp = try bigClient.readResponse(timeout: 2.0)
                XCTAssertEqual(resp.status, 431, "Headers over 64 KiB must return 431")
                XCTAssertEqual(resp.headers["connection"]?.lowercased(), "close")
                XCTAssertTrue(bigClient.waitForEOF(timeout: 2.0))
            }

            // 7. Immediate token rotation closes existing keep-alive sockets and rejects old token with 0ms delay!
            do {
                let keptClient = try RawHTTPClient(port: port)
                defer { keptClient.close() }
                try keptClient.sendRaw("GET /api/v1/ready HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\n\r\n")
                let okResp = try keptClient.readResponse()
                XCTAssertEqual(okResp.status, 200)
                let newToken = UUID().uuidString
                server.revokeTokenImmediately(newToken: newToken)
                XCTAssertTrue(keptClient.waitForEOF(timeout: 2.0), "Active keep-alive socket must close immediately on token rotation")

                let oldTokClient = try RawHTTPClient(port: port)
                defer { oldTokClient.close() }
                try oldTokClient.sendRaw("GET /api/v1/ready HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n")
                let oldResp = try oldTokClient.readResponse()
                XCTAssertEqual(oldResp.status, 401, "Old token must fail immediately after revokeTokenImmediately")

                let newTokClient = try RawHTTPClient(port: port)
                defer { newTokClient.close() }
                try newTokClient.sendRaw("GET /api/v1/ready HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(newToken)\r\nConnection: close\r\n\r\n")
                let newResp = try newTokClient.readResponse()
                XCTAssertEqual(newResp.status, 200, "New token must succeed immediately after revokeTokenImmediately")
                // Restore original token for TLS-PSK LAN test below.
                server.revokeTokenImmediately(newToken: token)
            }

            // 7b. Enforced concurrent connection cap (`maxActiveConnections = 4`) rejects the 5th socket with 503!
            do {
                var held: [RawHTTPClient] = []
                for _ in 0..<4 {
                    let c = try RawHTTPClient(port: port)
                    try c.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
                    let r = try c.readResponse()
                    XCTAssertEqual(r.status, 200)
                    held.append(c)
                }
                let fifth = try RawHTTPClient(port: port)
                try? fifth.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\r\n")
                let r5 = try fifth.readResponse(timeout: 2.0)
                XCTAssertEqual(r5.status, 503, "Connections beyond maxActiveConnections must receive 503")
                XCTAssertEqual(r5.headers["connection"]?.lowercased(), "close")
                fifth.close()
                held.forEach { $0.close() }
                // Allow the server's listener queue to observe the 4 client FINs before opening the LAN socket.
                Thread.sleep(forTimeInterval: 0.15)
            }

            // 8. TLS-PSK LAN listener also reuses a single encrypted socket across multiple requests!
            if let boundLANPort {
                let lanClient = try RawHTTPClient(port: boundLANPort, tlsPSKToken: token)
                defer { lanClient.close() }
                try lanClient.sendRaw("GET /health HTTP/1.1\r\nHost: 127.0.0.1:\(boundLANPort)\r\n\r\n")
                let l1 = try lanClient.readResponse()
                XCTAssertEqual(l1.status, 200)
                XCTAssertEqual(l1.headers["connection"]?.lowercased(), "keep-alive")

                try lanClient.sendRaw("GET /api/v1/ready HTTP/1.1\r\nHost: 127.0.0.1:\(boundLANPort)\r\nAuthorization: Bearer \(token)\r\n\r\n")
                let l2 = try lanClient.readResponse()
                XCTAssertEqual(l2.status, 200)
                XCTAssertEqual(l2.headers["connection"]?.lowercased(), "keep-alive")
            }
        }.value
    }

    // MARK: - Pillar 3: Durable State Split, Disposable Cache Pruning, & Online SQLite Backup

    func testDurableStateMigrationDisposableCachePruningAndOnlineSQLiteBackup() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("cantrip-phase2-\(UUID().uuidString)", isDirectory: true)
        let cacheRoot = tempRoot.appendingPathComponent("cache", isDirectory: true)
        let appSupportRoot = tempRoot.appendingPathComponent("app-support", isDirectory: true)
        let backupDir = tempRoot.appendingPathComponent("backups", isDirectory: true)
        let memoryDir = tempRoot.appendingPathComponent("Cantrip Memory", isDirectory: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: memoryDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // 1. Seed legacy state in `cacheRoot` (state.sqlite + blobs + home/artifacts) + durable user files + disposable caches.
        let legacyDBURL = cacheRoot.appendingPathComponent("state.sqlite")
        let legacyBlobs = cacheRoot.appendingPathComponent("blobs/ab", isDirectory: true)
        let legacyArtifacts = cacheRoot.appendingPathComponent("home/artifacts", isDirectory: true)
        let legacyChats = cacheRoot.appendingPathComponent("chats", isDirectory: true)
        let legacyWorktrees = cacheRoot.appendingPathComponent("worktrees/w1", isDirectory: true)
        try fm.createDirectory(at: legacyBlobs, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyArtifacts, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyChats, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyWorktrees, withIntermediateDirectories: true)

        let sessionID = UUID()
        let runID = UUID()
        do {
            let legacyStore = try StateStore(url: legacyDBURL, blobsDirectory: cacheRoot.appendingPathComponent("blobs", isDirectory: true))
            try legacyStore.upsertSession(StateStore.SessionRow(
                id: sessionID,
                title: "Migrated durable tab",
                customTitle: nil,
                workdir: "/tmp",
                backend: nil,
                sectionID: nil,
                isLocked: false,
                isHomeRun: false,
                specialistAgentID: nil,
                metadataJSON: "{}",
                lastSeq: 0,
                createdAt: Date(),
                updatedAt: Date()
            ))
            let _ = try legacyStore.appendSessionEvent(
                sessionID: sessionID,
                runID: runID,
                kind: "turn_done",
                payloadData: Data("{}".utf8)
            )
            legacyStore.close()
        }
        let blobFile = legacyBlobs.appendingPathComponent("test.bin")
        try Data("durable-blob-payload".utf8).write(to: blobFile)
        let userArtifact = legacyArtifacts.appendingPathComponent("important-report.pdf")
        try Data("%PDF-1.4 user artifact".utf8).write(to: userArtifact)
        let privateLocalChat = legacyChats.appendingPathComponent("\(ChatSession.privateLocalID.uuidString).json")
        try Data("{\"privateLocal\":true}".utf8).write(to: privateLocalChat)
        let worktreeFile = legacyWorktrees.appendingPathComponent("README.md")
        try Data("active worktree".utf8).write(to: worktreeFile)
        let memoryNote = memoryDir.appendingPathComponent("MEMORY.md")
        try Data("# Important user memory".utf8).write(to: memoryNote)

        // Seed disposable cache entries (expired TTL + fresh over-cap LRU).
        let now = Date()
        let oldDate = now.addingTimeInterval(-14 * 86_400)
        let midDate = now.addingTimeInterval(-2 * 86_400)
        let freshDate = now.addingTimeInterval(-3600)

        let deployDir = cacheRoot.appendingPathComponent("deploy", isDirectory: true)
        let previewsDir = cacheRoot.appendingPathComponent("remote-previews", isDirectory: true)
        let browserDir = cacheRoot.appendingPathComponent("browser", isDirectory: true)
        try fm.createDirectory(at: deployDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: previewsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: browserDir, withIntermediateDirectories: true)

        let expiredDeploy = deployDir.appendingPathComponent("old-build.dmg")
        try Data(repeating: 0xAA, count: 4096).write(to: expiredDeploy)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: expiredDeploy.path)

        let expiredPreview = previewsDir.appendingPathComponent("old-preview.png")
        try Data(repeating: 0xBB, count: 2048).write(to: expiredPreview)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: expiredPreview.path)

        let lruOlder = browserDir.appendingPathComponent("older-frame.bin")
        try Data(repeating: 0xCC, count: 2048).write(to: lruOlder)
        try fm.setAttributes([.modificationDate: midDate], ofItemAtPath: lruOlder.path)

        let lruNewest = browserDir.appendingPathComponent("newest-frame.bin")
        try Data(repeating: 0xDD, count: 1024).write(to: lruNewest)
        try fm.setAttributes([.modificationDate: freshDate], ofItemAtPath: lruNewest.path)

        // 2. Run durable state upgrade migration (cacheRoot -> appSupportRoot).
        let migrated = CantripPaths.migrateDurableStateIfNeeded(
            cacheRoot: cacheRoot,
            appSupportRoot: appSupportRoot,
            force: true
        )
        XCTAssertTrue(migrated.movedDatabase)
        XCTAssertTrue(migrated.movedBlobs)
        XCTAssertTrue(migrated.movedHome)
        XCTAssertTrue(migrated.createdHomeSymlink)

        let newDBURL = appSupportRoot.appendingPathComponent("state.sqlite")
        XCTAssertTrue(fm.fileExists(atPath: newDBURL.path))
        XCTAssertTrue(fm.fileExists(atPath: appSupportRoot.appendingPathComponent("blobs/ab/test.bin").path))
        XCTAssertTrue(fm.fileExists(atPath: appSupportRoot.appendingPathComponent("home/artifacts/important-report.pdf").path))

        // Verify legacy `~/.cache/Cantrip/home` compatibility symlink resolves transparently!
        let symlinkPath = cacheRoot.appendingPathComponent("home").path
        let dest = try fm.destinationOfSymbolicLink(atPath: symlinkPath)
        XCTAssertEqual(URL(fileURLWithPath: dest).standardizedFileURL.path,
                       appSupportRoot.appendingPathComponent("home").standardizedFileURL.path)
        XCTAssertTrue(fm.fileExists(atPath: userArtifact.path), "Legacy home/artifacts path must stay readable via symlink")

        // Second migration call is a safe idempotent no-op.
        let second = CantripPaths.migrateDurableStateIfNeeded(
            cacheRoot: cacheRoot,
            appSupportRoot: appSupportRoot,
            force: true
        )
        XCTAssertFalse(second.movedDatabase)
        XCTAssertFalse(second.movedHome)

        // 3. Run disposable cache TTL + LRU pruning and assert ONLY disposable caches are pruned.
        let pruneReport = StorageUpkeep.sweepDisposableCaches(
            .init(cacheRoot: cacheRoot, maxAge: 7 * 86_400, maxTotalBytes: 1536),
            now: now
        )
        let expiredRemovals = pruneReport.removed.filter { $0.reason == "expired TTL" }
        let capRemovals = pruneReport.removed.filter { $0.reason == "over size cap" }
        XCTAssertEqual(expiredRemovals.count, 2, "Both 14-day-old deploy & preview files must be TTL-pruned: \(pruneReport.removed)")
        XCTAssertEqual(capRemovals.count, 1, "Older 2048B browser file must be LRU-evicted under 1536B cap: \(pruneReport.removed)")
        XCTAssertLessThanOrEqual(pruneReport.bytesAfter, 1536)
        XCTAssertFalse(fm.fileExists(atPath: expiredDeploy.path))
        XCTAssertFalse(fm.fileExists(atPath: expiredPreview.path))
        XCTAssertFalse(fm.fileExists(atPath: lruOlder.path))
        XCTAssertTrue(fm.fileExists(atPath: lruNewest.path), "Newest disposable file under cap stays")

        // Protected durable files and symlinks MUST NEVER be touched!
        XCTAssertTrue(fm.fileExists(atPath: newDBURL.path))
        XCTAssertTrue(fm.fileExists(atPath: appSupportRoot.appendingPathComponent("home/artifacts/important-report.pdf").path))
        XCTAssertTrue(fm.fileExists(atPath: privateLocalChat.path))
        XCTAssertTrue(fm.fileExists(atPath: worktreeFile.path))
        XCTAssertTrue(fm.fileExists(atPath: memoryNote.path))
        XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: symlinkPath), dest)

        // 4. Online SQLite backup (`sqlite3_backup_*`) while concurrent WAL writes execute.
        let testDefaults = UserDefaults(suiteName: "cantrip.test.backup.\(UUID().uuidString)")!
        let liveStore = try StateStore(
            url: newDBURL,
            blobsDirectory: appSupportRoot.appendingPathComponent("blobs", isDirectory: true)
        )
        defer { liveStore.close() }
        let writeDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            for i in 0..<25 {
                _ = try? liveStore.appendSessionEvent(
                    sessionID: sessionID,
                    runID: runID,
                    kind: "concurrent_write_\(i)",
                    payloadData: Data("{\"i\":\(i)}".utf8)
                )
            }
            writeDone.signal()
        }

        let b1 = try StateBackup.runBackup(
            store: liveStore,
            into: backupDir,
            retentionCount: 2,
            now: now.addingTimeInterval(-120),
            defaults: testDefaults
        )
        _ = writeDone.wait(timeout: .now() + 5)

        // Verify permissions (0600) and SQLite integrity + migrated session data inside backup snapshot!
        let attrs = try fm.attributesOfItem(atPath: b1.destinationPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "SQLite backup file must be 0600")
        let b1URL = URL(fileURLWithPath: b1.destinationPath)
        let verifyDB = try StateDatabase(url: b1URL)
        defer { verifyDB.close() }
        var checkResult: String?
        try verifyDB.query("PRAGMA quick_check;") { row in
            checkResult = StateDatabase.columnText(row, 0)
        }
        XCTAssertEqual(checkResult, "ok")
        let backedUpStore = try StateStore(url: b1URL, blobsDirectory: appSupportRoot.appendingPathComponent("blobs", isDirectory: true))
        defer { backedUpStore.close() }
        let archived = backedUpStore.listArchivedSessions(excluding: [])
        XCTAssertTrue(archived.contains(where: { $0.id == sessionID && $0.title == "Migrated durable tab" }))

        // Place an unrelated user file matching the broad prefix; manifest-anchored retention must NEVER touch it!
        let unrelatedUserFile = backupDir.appendingPathComponent("cantrip-state-important-notes.sqlite")
        try Data("user file".utf8).write(to: unrelatedUserFile)

        // Retention pruning: create 2 more backups with retainCount = 2 -> oldest managed snapshot pruned cleanly.
        let b2 = try StateBackup.runBackup(
            store: liveStore, into: backupDir, retentionCount: 2, now: now.addingTimeInterval(-60), defaults: testDefaults
        )
        let b3 = try StateBackup.runBackup(
            store: liveStore, into: backupDir, retentionCount: 2, now: now, defaults: testDefaults
        )
        XCTAssertEqual(b3.prunedCount, 1)
        XCTAssertFalse(fm.fileExists(atPath: b1.destinationPath))
        XCTAssertTrue(fm.fileExists(atPath: b2.destinationPath))
        XCTAssertTrue(fm.fileExists(atPath: b3.destinationPath))
        XCTAssertTrue(fm.fileExists(atPath: unrelatedUserFile.path), "Unrelated user file must never be pruned by retention")

        // Security: refuse leaf symlink, ancestor symlink, and self-overwrite backup destinations.
        let symlinkBackupDir = tempRoot.appendingPathComponent("symlink-backup-dir")
        try fm.createSymbolicLink(at: symlinkBackupDir, withDestinationURL: backupDir)
        XCTAssertThrowsError(try StateBackup.runBackup(store: liveStore, into: symlinkBackupDir, retentionCount: 2, defaults: testDefaults))
        let ancestorSymlinkChild = symlinkBackupDir.appendingPathComponent("nested-child", isDirectory: true)
        XCTAssertThrowsError(try StateBackup.runBackup(store: liveStore, into: ancestorSymlinkChild, retentionCount: 2, defaults: testDefaults))
        XCTAssertThrowsError(try liveStore.database.onlineBackup(to: newDBURL))
    }
}
