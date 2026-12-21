import Foundation
import Network
import Darwin

private final class RequestLogCapture {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }
    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

extension SessionTabTests {
    @MainActor
    static func testRemoteRequestIsolation() async throws {
        let manager = SessionManager()
        let encoder = DispatchQueue(label: "cantrip.test.remote-encoder")
        let logs = RequestLogCapture()
        let server = RemoteControlServer(manager: manager, encodingQueue: encoder,
                                         requestLog: logs.append)
        let port = Int.random(in: 20_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token)
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        configuration.timeoutIntervalForResource = 3
        let client = URLSession(configuration: configuration)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 300_000_000)

        func request(_ path: String, authenticated: Bool = false, method: String = "GET") -> URLRequest {
            var request = URLRequest(url: base.appendingPathComponent(path))
            request.httpMethod = method
            if authenticated { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            return request
        }
        let ready = request("api/v1/ready", authenticated: true)
        let health = request("health")
        let (_, unauthorized) = try await client.data(for: request("api/v1/ready"))
        precondition((unauthorized as! HTTPURLResponse).statusCode == 401)
        let (_, method) = try await client.data(for: request("api/v1/ready", authenticated: true, method: "POST"))
        precondition((method as! HTTPURLResponse).statusCode == 405)
        let (readyBody, readyResponse) = try await client.data(for: ready)
        let payload = try JSONSerialization.jsonObject(with: readyBody) as! [String: Any]
        precondition((readyResponse as! HTTPURLResponse).statusCode == 200)
        precondition(payload["status"] as? String == "ready" && payload["sessions"] is [[String: Any]])
        precondition((readyResponse as! HTTPURLResponse).value(forHTTPHeaderField: "X-Cantrip-Request-ID") != nil)

        let enteredMain = DispatchSemaphore(value: 0)
        let releaseMain = DispatchSemaphore(value: 0)
        let mainBlock = Task { @MainActor in
            enteredMain.signal()
            precondition(releaseMain.wait(timeout: .now() + 8) == .success)
        }
        let mainProbe = Task.detached {
            precondition(enteredMain.wait(timeout: .now() + 3) == .success)
            defer { releaseMain.signal() }
            let started = Date()
            let (data, response) = try await client.data(for: health)
            precondition(Date().timeIntervalSince(started) < 0.5,
                         "liveness must not wait for MainActor")
            precondition((response as! HTTPURLResponse).statusCode == 200)
            let health = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition(health["status"] as? String == "ok" && health["protocol"] as? Int == 1)
            var timedReady = ready
            timedReady.timeoutInterval = 1.2
            do {
                _ = try await client.data(for: timedReady)
                preconditionFailure("readiness must exercise the blocked MainActor")
            } catch let error as URLError {
                precondition(error.code == .timedOut)
            }
        }
        try await mainProbe.value
        await mainBlock.value

        let enteredEncoder = DispatchSemaphore(value: 0)
        let releaseEncoder = DispatchSemaphore(value: 0)
        encoder.async {
            enteredEncoder.signal()
            precondition(releaseEncoder.wait(timeout: .now() + 8) == .success)
        }
        let encodingProbe = Task.detached {
            precondition(enteredEncoder.wait(timeout: .now() + 3) == .success)
            defer { releaseEncoder.signal() }
            let started = Date()
            let (_, response) = try await client.data(for: health)
            precondition(Date().timeIntervalSince(started) < 0.5,
                         "liveness must not wait for shared JSON encoding")
            precondition((response as! HTTPURLResponse).statusCode == 200)
            var timedReady = ready
            timedReady.timeoutInterval = 1.2
            do {
                _ = try await client.data(for: timedReady)
                preconditionFailure("readiness must exercise the blocked JSON queue")
            } catch let error as URLError {
                precondition(error.code == .timedOut)
            }
        }
        try await encodingProbe.value
        _ = try await client.data(for: ready)
        let lines = logs.snapshot()
        precondition(lines.contains { $0.contains("outcome=slow phase=main_wait") })
        precondition(lines.contains { $0.contains("outcome=slow phase=encode_wait") })
        precondition(lines.contains { $0.contains("snapshot_ms=") && $0.contains("send_ms=") })
        precondition(lines.filter { $0.contains("route=health") }.allSatisfy {
            $0.contains("main_wait_ms=0.00") && $0.contains("encode_wait_ms=0.00")
        })
        precondition(!lines.contains { $0.contains(token) || $0.contains(manager.active.id.uuidString) })

        let privateLog = RequestLogCapture()
        let trace = RemoteRequestTrace(log: privateLog.append)
        trace.identify(HTTPRequest(method: "SECRET_METHOD", path: "/api/v1/sessions/SECRET_ID/SECRET_TEXT",
                                   headers: ["authorization": "Bearer SECRET_TOKEN"],
                                   body: Data("SECRET_BODY".utf8)))
        trace.report(outcome: "sent", terminal: true)
        trace.report(outcome: "duplicate", terminal: true)
        precondition(privateLog.snapshot().count == 1)
        precondition(!privateLog.snapshot()[0].contains("SECRET"))
        try await testResponseWriteFailures()
        try await testLargeLANTLSPSKResponsesFlushCleanly()
    }

    static func testResponseWriteFailures() async throws {
        for resetPeer in [false, true] {
            let queue = DispatchQueue(label: "cantrip.test.slow-reader")
            let logs = RequestLogCapture()
            let ready = DispatchSemaphore(value: 0)
            let accepted = DispatchSemaphore(value: 0)
            let listener = try NWListener(using: .tcp, on: .any)
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.signal() }
            }
            listener.newConnectionHandler = { socket in
                let connection = RemoteRequestConnection(socket: socket, queue: queue, sendTimeout: 0.3,
                                                         log: logs.append)
                connection.start()
                connection.send(Data(repeating: 65, count: 32 * 1024 * 1024), status: 200,
                                bodyBytes: 32 * 1024 * 1024)
                accepted.signal()
            }
            listener.start(queue: queue)
            defer { listener.cancel() }
            try await Task.detached {
                precondition(ready.wait(timeout: .now() + 3) == .success)
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                precondition(fd >= 0)
                var receiveBuffer: Int32 = 1024
                precondition(setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer,
                                       socklen_t(MemoryLayout<Int32>.size)) == 0)
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = listener.port!.rawValue.bigEndian
                address.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                precondition(connected == 0)
                precondition(accepted.wait(timeout: .now() + 3) == .success)
                if resetPeer {
                    var reset = linger(l_onoff: 1, l_linger: 0)
                    precondition(setsockopt(fd, SOL_SOCKET, SO_LINGER, &reset,
                                           socklen_t(MemoryLayout<linger>.size)) == 0)
                    close(fd)
                }
                try await Task.sleep(nanoseconds: 800_000_000)
                if !resetPeer { close(fd) }
            }.value
            let lines = logs.snapshot()
            precondition(lines.count == 1, "socket failures must complete exactly once")
            if resetPeer {
                precondition(lines[0].contains("error_posix_"), "peer reset must log its numeric error")
            } else {
                precondition(lines[0].contains("outcome=send_timeout"), "slow readers need a bounded send")
            }
        }
    }

    private final class WeakConnectionBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var value: RemoteRequestConnection?
        func set(_ connection: RemoteRequestConnection) {
            lock.lock()
            value = connection
            lock.unlock()
        }
        func isAlive() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return value != nil
        }
    }

    private final class ChunkedTestStreamBody: RemoteStreamBody {
        let data: Data
        var offset = 0
        var length: Int { data.count }
        init(data: Data) { self.data = data }
        func next(maxBytes: Int) throws -> Data? {
            guard offset < data.count else { return nil }
            let end = min(data.count, offset + max(1, maxBytes))
            let chunk = data[offset..<end]
            offset = end
            return Data(chunk)
        }
    }

    /// Deterministic high-entropy bytes so TLS + gzip transfers stay above 256 KB on the wire.
    private static func pseudoRandomBytes(count: Int, seed: UInt64 = 0x5EED_CAFE_1234_5678) -> Data {
        var state = seed
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes[i] = UInt8(truncatingIfNeeded: state >> 56)
        }
        return Data(bytes)
    }

    /// Checks whether a raw HTTP/1.1 response buffer contains complete headers and all `Content-Length` bytes.
    private static func hasCompleteHTTPResponse(_ buffer: Data) -> Bool {
        let sep = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: sep),
              let header = String(data: buffer[..<range.lowerBound], encoding: .utf8) else {
            return false
        }
        for line in header.components(separatedBy: "\r\n").dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2,
               parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "content-length",
               let length = Int(parts[1].trimmingCharacters(in: .whitespaces)) {
                return buffer.count - range.upperBound >= length
            }
        }
        return false
    }

    /// Sends one HTTP request over a real TLS-PSK NWConnection and reads the entire Content-Length
    /// response (optionally throttled to mimic remote Wi-Fi pacing so `.contentProcessed` completes
    /// long before the peer finishes draining the TLS/TCP send buffers).
    private static func lanTLSPSKExchange(
        port: UInt16,
        token: String,
        rawRequest: Data,
        chunkDelayNs: UInt64 = 0,
        chunkSize: Int = 16 * 1024,
        keepOpenAfterRead: Bool = false
    ) async throws -> (response: Data, heldConnection: NWConnection?) {
        let connection = NWConnection(
            host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: port)!,
            using: RemoteLANProtocol.parameters(token: token)
        )
        let queue = DispatchQueue(label: "cantrip.test.lan-tls-client.\(UUID().uuidString)")
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            var buffer = Data()
            func finish(_ result: Result<(Data, NWConnection?), Error>) {
                guard !finished else { return }
                finished = true
                if !keepOpenAfterRead {
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                }
                continuation.resume(with: result.map { (response: $0.0, heldConnection: $0.1) })
            }
            func receiveNext() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: chunkSize) { data, _, isComplete, error in
                    if let data { buffer.append(data) }
                    if Self.hasCompleteHTTPResponse(buffer) {
                        finish(.success((buffer, keepOpenAfterRead ? connection : nil)))
                        return
                    }
                    if let error {
                        finish(.failure(error))
                        return
                    }
                    if isComplete {
                        finish(.failure(NSError(domain: "RemoteRequestTests", code: 2,
                                                userInfo: [NSLocalizedDescriptionKey: "Truncated response (\(buffer.count) bytes)"])))
                        return
                    }
                    if chunkDelayNs > 0 {
                        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(chunkDelayNs))) {
                            receiveNext()
                        }
                    } else {
                        receiveNext()
                    }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: rawRequest, completion: .contentProcessed { error in
                        if let error {
                            finish(.failure(error))
                        } else {
                            receiveNext()
                        }
                    })
                case .failed(let error):
                    finish(.failure(error))
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) {
                finish(.failure(NSError(domain: "RemoteRequestTests", code: 1,
                                        userInfo: [NSLocalizedDescriptionKey: "TLS-PSK exchange timed out"])))
            }
        }
    }

    private static func parseMetric(_ line: String, key: String) -> Double? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let tail = line[range.upperBound...]
        let token = tail.prefix { $0 != " " && $0 != "\n" }
        return Double(token)
    }

    @MainActor
    static func testLargeLANTLSPSKResponsesFlushCleanly() async throws {
        // 1A + 1B: Direct RemoteRequestConnection.send() and sendStream() with >256 KB incompressible
        // responses over real NWConnection TLS-PSK to a throttled reader.
        for useStream in [false, true] {
            let token = UUID().uuidString
            let payload = pseudoRandomBytes(count: useStream ? 320 * 1024 : 384 * 1024,
                                            seed: useStream ? 0x1111_2222_3333_4444 : 0xABCD_EF01_2345_6789)
            let head = Data((
                "HTTP/1.1 200 OK\r\n"
                + "Content-Type: application/octet-stream\r\n"
                + "Content-Length: \(payload.count)\r\n"
                + "Connection: close\r\n\r\n"
            ).utf8)
            let queue = DispatchQueue(label: "cantrip.test.large-tls-\(useStream ? "stream" : "send")")
            let logs = RequestLogCapture()
            let ready = DispatchSemaphore(value: 0)
            let listener = try NWListener(using: RemoteLANProtocol.listenerParameters(token: token), on: .any)
            let tracked = WeakConnectionBox()
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.signal() }
            }
            listener.newConnectionHandler = { socket in
                let conn = RemoteRequestConnection(socket: socket, queue: queue, sendTimeout: 5,
                                                   drainTimeout: 3, log: logs.append)
                tracked.set(conn)
                conn.start()
                socket.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                    if useStream {
                        conn.sendStream(head: head, body: ChunkedTestStreamBody(data: payload),
                                        status: 200, pieceBytes: 64 * 1024)
                    } else {
                        var response = head
                        response.append(payload)
                        conn.send(response, status: 200, bodyBytes: payload.count, wireBytes: payload.count)
                    }
                }
            }
            listener.start(queue: queue)
            defer { listener.cancel() }
            precondition(ready.wait(timeout: .now() + 3) == .success)
            let port = listener.port!.rawValue

            let rawReq = Data("GET /large HTTP/1.1\r\nHost: cantrip.local\r\nConnection: close\r\n\r\n".utf8)
            let started = Date()
            let result = try await lanTLSPSKExchange(
                port: port, token: token, rawRequest: rawReq,
                chunkDelayNs: 4_000_000, chunkSize: 16 * 1024
            )
            let elapsedMs = Date().timeIntervalSince(started) * 1000
            let expected = head + payload
            precondition(result.response.count == expected.count,
                         "Expected \(expected.count) bytes, got \(result.response.count) (useStream=\(useStream))")
            precondition(result.response == expected, "Large TLS-PSK payload bytes must match exactly")

            // Give the server's drainPeer callback a moment to observe EOF and release the connection.
            var released = false
            for _ in 0..<40 {
                if !tracked.isAlive() { released = true; break }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            precondition(released, "RemoteRequestConnection must release cleanly after peer EOF")
            let lines = logs.snapshot()
            precondition(lines.count == 1, "Expected exactly 1 terminal log line, got \(lines)")
            precondition(lines[0].contains("outcome=sent"), "Expected outcome=sent, got \(lines[0])")
            if !useStream, let sendMs = parseMetric(lines[0], key: "send_ms") {
                precondition(sendMs < elapsedMs,
                             "send_ms (\(sendMs) ms) must not be inflated by peer drain time (\(elapsedMs) ms)")
            }
        }

        // 1C: Bounded drainTimeout cleans up connections whose peer never closes after reading.
        do {
            let token = UUID().uuidString
            let payload = pseudoRandomBytes(count: 280 * 1024, seed: 0x9988_7766_5544_3322)
            let head = Data("HTTP/1.1 200 OK\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n".utf8)
            let queue = DispatchQueue(label: "cantrip.test.drain-timeout")
            let logs = RequestLogCapture()
            let ready = DispatchSemaphore(value: 0)
            let listener = try NWListener(using: RemoteLANProtocol.listenerParameters(token: token), on: .any)
            let tracked = WeakConnectionBox()
            listener.stateUpdateHandler = { state in
                if case .ready = state { ready.signal() }
            }
            listener.newConnectionHandler = { socket in
                let conn = RemoteRequestConnection(socket: socket, queue: queue, sendTimeout: 5,
                                                   drainTimeout: 0.25, log: logs.append)
                tracked.set(conn)
                conn.start()
                socket.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                    conn.send(head + payload, status: 200, bodyBytes: payload.count, wireBytes: payload.count)
                }
            }
            listener.start(queue: queue)
            defer { listener.cancel() }
            precondition(ready.wait(timeout: .now() + 3) == .success)

            let rawReq = Data("GET /keep-open HTTP/1.1\r\nHost: cantrip.local\r\nConnection: close\r\n\r\n".utf8)
            let exchange = try await lanTLSPSKExchange(
                port: listener.port!.rawValue, token: token, rawRequest: rawReq,
                chunkDelayNs: 0, chunkSize: 32 * 1024, keepOpenAfterRead: true
            )
            defer { exchange.heldConnection?.cancel() }
            precondition(exchange.response == head + payload)

            var released = false
            for _ in 0..<40 {
                if !tracked.isAlive() { released = true; break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            precondition(released, "drainTimeout must cancel and release connections even if peer never closes")
            let lines = logs.snapshot()
            precondition(lines.count == 1 && lines[0].contains("outcome=sent"))
        }

        // 1D: End-to-end RemoteControlServer LAN TLS-PSK Space GET and POST /refresh (>256 KB wire bytes).
        do {
            let previousHomeEnabled = AppSettings.shared.cantripHomeEnabled
            AppSettings.shared.cantripHomeEnabled = true
            let spaces = HomeSpaces.shared
            let saved = (spaces.tasks, spaces.servers, spaces.callTool, spaces.policy, spaces.privateServers)
            defer {
                (spaces.tasks, spaces.servers, spaces.callTool, spaces.policy, spaces.privateServers) = saved
                spaces.reset()
                AppSettings.shared.cantripHomeEnabled = previousHomeEnabled
            }
            spaces.reset(loading: true)
            spaces.tasks = { [] }
            spaces.servers = { [MCPServer(name: "metrics", command: "relay")] }
            spaces.policy = { _, _ in nil }
            spaces.privateServers = { [] }
            // Generate ~220 KB of high-entropy base64 inside a single JSON object so that legacy
            // (doubled rows+root) gzip wire bytes exceed 256 KB while compact halves the JSON payload.
            let blobA = pseudoRandomBytes(count: 155 * 1024, seed: 0xA1A2_A3A4_A5A6_A7A8).base64EncodedString()
            let largeToolJSON = #"{"status":"ok","items":12,"blob":"\#(blobA)"}"#
            spaces.callTool = { _ in largeToolJSON }

            let proposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
            {
              "id": null,
              "name": "Large Payload Space",
              "html": "<main><h1>Large</h1></main>",
              "data": {
                "metrics": {"tool": {"server": "metrics", "name": "metrics_snapshot", "arguments": {}}}
              }
            }
            """)
            let savedSpace = try spaces.apply(proposal, activities: [], allowCodeEdit: true)
            let spaceID = savedSpace.space!.id
            await spaces.refresh(spaceID)

            let manager = SessionManager()
            let logs = RequestLogCapture()
            let server = RemoteControlServer(manager: manager, requestLog: logs.append)
            server.advertisesLANService = false
            var lanPortReady: Int?
            server.onLANStatus = { status in
                DispatchQueue.main.async { lanPortReady = status?.port }
            }
            let httpPort = Int.random(in: 20_000...30_000)
            let pinnedLAN = Int.random(in: 30_001...40_000)
            let token = UUID().uuidString
            server.start(port: httpPort, token: token, lanPort: pinnedLAN)
            defer { server.stop() }
            for _ in 0..<100 where lanPortReady == nil {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let lanPort = UInt16(lanPortReady!)

            func lanHTTP(method: String, path: String, body: String = "", compact: Bool,
                         extraHeaders: [String: String] = [:]) async throws -> (wireBodyBytes: Int, json: [String: Any]) {
                var extra = compact ? "X-Cantrip-Space-Data: compact\r\n" : ""
                for (k, v) in extraHeaders.sorted(by: { $0.key < $1.key }) {
                    extra += "\(k): \(v)\r\n"
                }
                let bodyData = Data(body.utf8)
                let req = "\(method) \(path) HTTP/1.1\r\n"
                    + "Host: cantrip.local\r\n"
                    + "Authorization: Bearer \(token)\r\n"
                    + "Accept: application/json\r\n"
                    + "Accept-Encoding: gzip\r\n"
                    + "Content-Type: application/json\r\n"
                    + "Content-Length: \(bodyData.count)\r\n"
                    + extra
                    + "Connection: close\r\n\r\n"
                let res = try await lanTLSPSKExchange(
                    port: lanPort, token: token, rawRequest: Data(req.utf8) + bodyData,
                    chunkDelayNs: 2_000_000, chunkSize: 16 * 1024
                )
                let sep = Data("\r\n\r\n".utf8)
                let range = res.response.range(of: sep)!
                let headStr = String(decoding: res.response[..<range.lowerBound], as: UTF8.self)
                precondition(headStr.hasPrefix("HTTP/1.1 200 OK"), "Expected 200 OK, got \(headStr.prefix(64))")
                let wireBody = Data(res.response[range.upperBound...])
                let decoded: Data
                if headStr.lowercased().contains("content-encoding: gzip") {
                    decoded = HTTPCompression.gunzip(wireBody, limit: 32 << 20)!
                } else {
                    decoded = wireBody
                }
                let json = try JSONSerialization.jsonObject(with: decoded) as! [String: Any]
                return (wireBody.count, json)
            }

            // Legacy client (no compact header): >256 KB gzipped wire bytes on BOTH GET and POST /refresh.
            let legacyGet = try await lanHTTP(method: "GET", path: "/api/v1/home/spaces/\(spaceID.uuidString)", compact: false)
            precondition(legacyGet.wireBodyBytes > 256 * 1024,
                         "Expected >256 KB wire bytes for legacy GET, got \(legacyGet.wireBodyBytes)")
            let legacyMetrics = (legacyGet.json["data"] as? [String: Any])?["metrics"] as? [String: Any]
            precondition(legacyMetrics?["rows"] != nil && legacyMetrics?["root"] != nil,
                         "Legacy Space response must preserve both rows and root")

            let legacyRefresh = try await lanHTTP(
                method: "POST", path: "/api/v1/home/spaces/\(spaceID.uuidString)/refresh", body: "{}", compact: false
            )
            precondition(legacyRefresh.wireBodyBytes > 256 * 1024,
                         "Expected >256 KB wire bytes for legacy POST /refresh, got \(legacyRefresh.wireBodyBytes)")

            // Compact client (`X-Cantrip-Space-Data: compact`): omits duplicate rows on single-object output.
            let compactRefresh = try await lanHTTP(
                method: "POST", path: "/api/v1/home/spaces/\(spaceID.uuidString)/refresh", body: "{}", compact: true
            )
            let compactMetrics = (compactRefresh.json["data"] as? [String: Any])?["metrics"] as? [String: Any]
            precondition(compactMetrics?["rows"] == nil && compactMetrics?["root"] != nil,
                         "Compact Space refresh must omit duplicate single-object rows while keeping root")
            precondition(compactRefresh.wireBodyBytes * 10 < legacyRefresh.wireBodyBytes * 7,
                         "Compact wire bytes (\(compactRefresh.wireBodyBytes)) should be substantially smaller than legacy (\(legacyRefresh.wireBodyBytes))")
            precondition(compactRefresh.json["bundle"] != nil,
                         "Refresh without X-Cantrip-Bundle-Revision must keep full bundle for older clients")

            // Data-only refresh (`X-Cantrip-Bundle-Revision` matching): omits unchanged HTML/CSS/JS bundle.
            let currentBundleRev = ((compactRefresh.json["bundle"] as? [String: Any])?["revision"] as? String)!
            let dataOnlyRefresh = try await lanHTTP(
                method: "POST",
                path: "/api/v1/home/spaces/\(spaceID.uuidString)/refresh",
                body: "{}",
                compact: true,
                extraHeaders: ["X-Cantrip-Bundle-Revision": currentBundleRev]
            )
            precondition(dataOnlyRefresh.json["bundle"] == nil,
                         "Matching X-Cantrip-Bundle-Revision must omit bundle HTML/CSS/JS on POST /refresh")
            precondition(dataOnlyRefresh.json["bundleUnchanged"] as? Bool == true,
                         "Matching X-Cantrip-Bundle-Revision must set bundleUnchanged=true")
            precondition(dataOnlyRefresh.json["bundleRevision"] as? String == currentBundleRev,
                         "Data-only refresh must still include bundleRevision")
            precondition(((dataOnlyRefresh.json["data"] as? [String: Any])?["metrics"] as? [String: Any])?["root"] != nil,
                         "Data-only refresh must still return refreshed tool data")

            // Mismatched `X-Cantrip-Bundle-Revision` returns full bundle so clients hot-reload edits.
            let hotReloadRefresh = try await lanHTTP(
                method: "POST",
                path: "/api/v1/home/spaces/\(spaceID.uuidString)/refresh",
                body: "{}",
                compact: true,
                extraHeaders: ["X-Cantrip-Bundle-Revision": UUID().uuidString]
            )
            precondition(hotReloadRefresh.json["bundle"] != nil && hotReloadRefresh.json["bundleUnchanged"] == nil,
                         "Mismatched X-Cantrip-Bundle-Revision must return full bundle")

            // Open stale-while-revalidate over HTTP (`X-Cantrip-Space-Revalidate: 1` + `?maxAge=0`)
            // returns immediately with refreshing=true and omits unchanged bundle when revision matches.
            let swrOpen = try await lanHTTP(
                method: "GET",
                path: "/api/v1/home/spaces/\(spaceID.uuidString)?maxAge=0",
                compact: true,
                extraHeaders: [
                    "X-Cantrip-Bundle-Revision": currentBundleRev,
                    "X-Cantrip-Space-Revalidate": "1",
                ]
            )
            precondition(swrOpen.json["bundle"] == nil && swrOpen.json["bundleUnchanged"] as? Bool == true,
                         "Revalidating GET with matching bundleRevision omits bundle")
            precondition(((swrOpen.json["space"] as? [String: Any])?["refreshing"] as? Bool) == true,
                         "Revalidating GET with stale tool data immediately starts background refresh")
            await spaces.refresh(spaceID)
        }
        print("Large LAN TLS-PSK (>256 KB send/sendStream/Space refresh + graceful drain) tests passed")
    }
}
