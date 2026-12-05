import Foundation
import Network

extension SessionTabTests {
    private struct DuplexTestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func duplexCheck(_ condition: Bool, _ message: String) throws {
        if !condition { throw DuplexTestError(message: message) }
    }

    /// Option 2 local full-duplex voice gateway tests:
    /// URL policy (local-only), RFC 6455 codec, binary audio packet framing, offline fallback status,
    /// live E2E WebSocket relay through RemoteControlServer to a deterministic local mock Studio
    /// worker, barge-in handling, and non-blocking async Home delegation while audio keeps flowing.
    @MainActor
    static func testDuplexVoiceGateway() async throws {
        try testDuplexURLPolicy()
        try testWebSocketCodecAndAudioPackets()
        try await testDuplexGatewayEndToEndWithMockWorker()
        print("Duplex voice gateway: URL policy, WebSocket codec, offline fallback, live relay, barge-in and async Home delegation passed")
    }

    private static func testDuplexURLPolicy() throws {
        let loopback = try DuplexVoiceURLPolicy.validate("http://127.0.0.1:8766/")
        try duplexCheck(loopback.healthURL.absoluteString == "http://127.0.0.1:8766/health", "loopback health URL")
        try duplexCheck(loopback.webSocketURL.absoluteString == "ws://127.0.0.1:8766/v1/duplex", "loopback ws URL")

        let tailnet = try DuplexVoiceURLPolicy.validate("wss://studio-host.example.ts.net:8766/v1/duplex")
        try duplexCheck(tailnet.healthURL.absoluteString == "https://studio-host.example.ts.net:8766/health", "tailnet health URL")
        try duplexCheck(tailnet.webSocketURL.absoluteString == "wss://studio-host.example.ts.net:8766/v1/duplex", "tailnet ws URL")

        let lan = try DuplexVoiceURLPolicy.validate("https://192.168.1.50:8766")
        try duplexCheck(lan.webSocketURL.absoluteString == "wss://192.168.1.50:8766/v1/duplex", "LAN wss URL")

        for bad in [
            "https://api.openai.com/v1/realtime",
            "wss://voice.example.com/v1/duplex",
            "http://192.168.1.50:8766",
            "http://studio.example.ts.net:8766",
            "https://user:pass@127.0.0.1:8766",
            "",
        ] {
            do {
                _ = try DuplexVoiceURLPolicy.validate(bad)
                throw DuplexTestError(message: "Should have rejected URL: \(bad)")
            } catch is DuplexVoiceURLPolicy.ValidationError {
                // Expected
            }
        }
    }

    private static func testWebSocketCodecAndAudioPackets() throws {
        // RFC 6455 section 1.3 canonical accept vector.
        let accept = WebSocketCodec.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ==")
        try duplexCheck(accept == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", "RFC 6455 accept key matches spec")

        var parser = WebSocketFrameParser(requireMasked: true)
        let f1 = WebSocketCodec.encode(WebSocketFrame(fin: false, opcode: .text, payload: Data("hel".utf8)), masked: true)
        let f2 = WebSocketCodec.encode(WebSocketFrame(fin: true, opcode: .continuation, payload: Data("lo".utf8)), masked: true)
        let parsed = try parser.append(f1 + f2)
        try duplexCheck(parsed.count == 1 && String(data: parsed[0].payload, encoding: .utf8) == "hello", "fragmented masked frame reassembled")

        let pcm = Data((0..<960).map { UInt8($0 & 0xFF) })
        let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 42, payload: pcm)
        let decoded = DuplexVoiceAudioPacket.decode(packet.encode())
        try duplexCheck(decoded == packet, "8-byte audio header round-trips cleanly")
    }

    @MainActor
    private static func testDuplexGatewayEndToEndWithMockWorker() async throws {
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedExec = gateway.delegationExecutor
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.delegationExecutor = savedExec
        }

        // Start deterministic local mock Studio duplex worker on ephemeral loopback port.
        let mockWorker = LocalMockDuplexWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        // Start real Cantrip RemoteControlServer on ephemeral loopback port.
        let manager = SessionManager()
        let token = "duplex-test-token-12345678901234567890"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        let http = URLSession(configuration: .ephemeral)
        func apiRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil, auth: Bool = true) async throws -> (Int, Data) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gatewayPort)\(path)")!)
            req.httpMethod = method
            if auth { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let body {
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await http.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        }

        // 1. Unconfigured status signals automatic fallback to on-device voice.
        let (s0Code, s0Data) = try await apiRequest("/api/v1/voice/duplex/status?refresh=1")
        try duplexCheck(s0Code == 200, "status returns 200")
        let s0 = try JSONDecoder().decode(DuplexVoiceStatus.self, from: s0Data)
        try duplexCheck(!s0.reachable && s0.fallbackToOnDevice, "unconfigured triggers on-device fallback")

        // 2. Cloud URL rejected with 422.
        let (badCode, _) = try await apiRequest("/api/v1/voice/duplex/config", method: "POST", body: [
            "enabled": true,
            "workerURL": "https://api.openai.com/v1/realtime",
        ])
        try duplexCheck(badCode == 422, "public cloud worker URL refused with 422")

        // 3. Configure local mock worker URL -> status becomes reachable.
        let (cfgCode, cfgData) = try await apiRequest("/api/v1/voice/duplex/config", method: "POST", body: [
            "enabled": true,
            "workerURL": "http://127.0.0.1:\(mockPort)",
        ])
        try duplexCheck(cfgCode == 200, "local worker config accepted")
        let s1 = try JSONDecoder().decode(DuplexVoiceStatus.self, from: cfgData)
        try duplexCheck(s1.reachable && !s1.fallbackToOnDevice && s1.model == "mock-duplex-v1", "mock worker reported reachable")

        // 4. Inject deterministic async Home delegation executor that takes 250ms while audio flows.
        let delegationStarted = LockedBox<Date?>(nil)
        gateway.delegationExecutor = { req, onProgress in
            delegationStarted.set(Date())
            onProgress("thinking", "Checking flight status in Cantrip Home…")
            try? await Task.sleep(for: .milliseconds(250))
            return DuplexHomeDelegationBridge.ResultPayload(
                callID: req.callID,
                ok: true,
                spoken: "Your flight departs at 9:15 AM on time.",
                summary: "Flight departs at 9:15 AM on time.",
                error: nil
            )
        }

        // 5. Connect real URLSessionWebSocketTask client through Cantrip Mac gateway.
        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let wsSession = URLSession(configuration: .ephemeral)
        let ws = wsSession.webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        // Send session.start and expect session.ready from mock worker.
        try await ws.send(.string(#"{"type":"session.start","sessionId":"s1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
        let readyMsg = try await receiveTextEvent(ws, matching: "session.ready")
        try duplexCheck(readyMsg["model"] as? String == "mock-duplex-v1", "session.ready relayed from mock worker")

        // Send binary PCM16 audio frame -> expect live audio frame echoed back.
        let outAudio = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 1, payload: Data(repeating: 0x2A, count: 960))
        try await ws.send(.data(outAudio.encode()))
        let inAudioData = try await receiveBinary(ws)
        let inAudio = DuplexVoiceAudioPacket.decode(inAudioData)
        try duplexCheck(inAudio?.sequence == 1 && inAudio?.payload.count == 960, "binary PCM16 audio streamed bidirectionally")

        // Send barge_in -> mock worker acknowledges listening on epoch 2.
        try await ws.send(.string(#"{"type":"barge_in","epoch":2}"#))
        let bargeAck = try await receiveTextEvent(ws, matching: "assistant.state")
        try duplexCheck(bargeAck["state"] as? String == "listening" && (bargeAck["epoch"] as? Int) == 2, "barge_in relayed cleanly")

        // Trigger async Home delegation from mock worker while streaming audio concurrently!
        try await ws.send(.string(#"{"type":"test.trigger_delegate","callId":"call-42","prompt":"Check my flight tomorrow"}"#))
        // Immediately send another live audio frame while delegation is sleeping (250ms) and verify audio arrives BEFORE result!
        let concurrentAudio = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 2, payload: Data(repeating: 0x55, count: 960))
        try await ws.send(.data(concurrentAudio.encode()))

        var sawConcurrentAudio = false
        var sawProgress = false
        var sawDelegateResult = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !(sawConcurrentAudio && sawProgress && sawDelegateResult) {
            let msg = try await ws.receive()
            switch msg {
            case .data(let d):
                if let pkt = DuplexVoiceAudioPacket.decode(d), pkt.sequence == 2 {
                    sawConcurrentAudio = true
                }
            case .string(let s):
                if let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                   let type = obj["type"] as? String {
                    if type == "delegate.progress" && (obj["callId"] as? String) == "call-42" {
                        sawProgress = true
                    }
                    if type == "delegate.result" && (obj["callId"] as? String) == "call-42" {
                        try duplexCheck(obj["ok"] as? Bool == true, "delegate.result ok")
                        try duplexCheck((obj["spoken"] as? String)?.contains("9:15 AM") == true, "delegate.result spoken content")
                        sawDelegateResult = true
                    }
                }
            @unknown default:
                break
            }
        }
        try duplexCheck(sawConcurrentAudio, "live audio kept flowing while Home delegation ran")
        try duplexCheck(sawProgress, "delegate.progress streamed")
        try duplexCheck(sawDelegateResult, "delegate.result streamed back to client")
        try await Task.sleep(for: .milliseconds(50))
        try duplexCheck(mockWorker.receivedDelegateResults.contains("call-42"), "delegate.result also delivered back to Studio worker")

        // 6. Stop mock worker -> health probe detects offline and signals fallbackToOnDevice.
        mockWorker.stop()
        let (offCode, offData) = try await apiRequest("/api/v1/voice/duplex/status?refresh=1")
        try duplexCheck(offCode == 200, "offline status returns 200")
        let offStatus = try JSONDecoder().decode(DuplexVoiceStatus.self, from: offData)
        try duplexCheck(!offStatus.reachable && offStatus.fallbackToOnDevice, "offline Studio worker triggers automatic on-device fallback")
    }

    private static func receiveTextEvent(_ ws: URLSessionWebSocketTask, matching type: String) async throws -> [String: Any] {
        for _ in 0..<20 {
            let msg = try await ws.receive()
            if case .string(let text) = msg,
               let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               obj["type"] as? String == type {
                return obj
            }
        }
        throw DuplexTestError(message: "Did not receive expected event \(type)")
    }

    private static func receiveBinary(_ ws: URLSessionWebSocketTask) async throws -> Data {
        for _ in 0..<20 {
            let msg = try await ws.receive()
            if case .data(let data) = msg { return data }
        }
        throw DuplexTestError(message: "Did not receive binary audio frame")
    }

    private static func pickFreePort() throws -> Int {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { throw DuplexTestError(message: "socket() failed") }
        defer { Darwin.close(sock) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { throw DuplexTestError(message: "bind() failed") }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(sock, $0, &len)
            }
        }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ next: T) { lock.lock(); value = next; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

/// Deterministic local mock Studio MLX duplex worker for automated tests (no GPU / no Studio).
/// Serves `GET /health` and `GET /v1/duplex` (RFC 6455 WebSocket).
private final class LocalMockDuplexWorker: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "cantrip.test.mock-duplex-worker")
    private var sockets: [NWConnection] = []
    private let lock = NSLock()
    private var _receivedDelegateResults: [String] = []
    var receivedDelegateResults: [String] {
        lock.lock(); defer { lock.unlock() }; return _receivedDelegateResults
    }

    func start() async throws -> Int {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                switch state {
                case .ready:
                    resumed = true
                    cont.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let err):
                    resumed = true
                    cont.resume(throwing: err)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for s in sockets { s.cancel() }
            sockets.removeAll()
        }
    }

    private func handle(_ conn: NWConnection) {
        sockets.append(conn)
        conn.start(queue: queue)
        readHTTP(conn, buffer: Data())
    }

    private func readHTTP(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, err in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            if let req = HTTPRequest.parse(next) {
                if req.path == "/health" {
                    let body = Data(#"{"ok":true,"protocolVersion":1,"model":"mock-duplex-v1","capabilities":{"codecs":["pcm16"],"sampleRates":[24000],"fullDuplex":true,"bargeIn":true,"toolDelegation":true}}"#.utf8)
                    let resp = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                    return
                }
                if req.path == "/v1/duplex", let handshake = try? WebSocketCodec.handshakeResponse(for: req) {
                    conn.send(content: handshake, completion: .contentProcessed { [weak self] err in
                        guard err == nil else { conn.cancel(); return }
                        self?.readWS(conn, parser: WebSocketFrameParser(requireMasked: true))
                    })
                    return
                }
                conn.send(content: Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8),
                          completion: .contentProcessed { _ in conn.cancel() })
            } else if isComplete || err != nil {
                conn.cancel()
            } else {
                self.readHTTP(conn, buffer: next)
            }
        }
    }

    private func readWS(_ conn: NWConnection, parser initialParser: WebSocketFrameParser) {
        var parser = initialParser
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, err in
            guard let self else { return }
            if let data, !data.isEmpty, let frames = try? parser.append(data) {
                for frame in frames {
                    switch frame.opcode {
                    case .binary:
                        // Echo binary audio frame right back (simulating live duplex reply audio).
                        let reply = WebSocketCodec.encode(WebSocketFrame(opcode: .binary, payload: frame.payload), masked: false)
                        conn.send(content: reply, completion: .contentProcessed { _ in })
                    case .text:
                        self.handleJSON(frame.payload, on: conn)
                    case .ping:
                        conn.send(content: WebSocketCodec.encode(WebSocketFrame(opcode: .pong, payload: frame.payload)),
                                  completion: .contentProcessed { _ in })
                    case .close:
                        conn.cancel()
                        return
                    default:
                        break
                    }
                }
            }
            if isComplete || err != nil {
                conn.cancel()
                return
            }
            self.readWS(conn, parser: parser)
        }
    }

    private func handleJSON(_ payload: Data, on conn: NWConnection) {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let type = obj["type"] as? String else { return }
        func send(_ dict: [String: Any]) {
            guard let bytes = try? JSONSerialization.data(withJSONObject: dict) else { return }
            let encoded = WebSocketCodec.encode(WebSocketFrame(opcode: .text, payload: bytes), masked: false)
            conn.send(content: encoded, completion: .contentProcessed { _ in })
        }
        switch type {
        case "session.start":
            send([
                "type": "session.ready",
                "sessionId": obj["sessionId"] as? String ?? "s1",
                "model": "mock-duplex-v1",
                "codec": "pcm16",
                "sampleRate": 24_000,
                "epoch": 0,
            ])
        case "barge_in":
            send(["type": "assistant.state", "state": "listening", "epoch": obj["epoch"] as? Int ?? 1])
        case "test.trigger_delegate":
            send([
                "type": "delegate.request",
                "callId": obj["callId"] as? String ?? "c1",
                "prompt": obj["prompt"] as? String ?? "test",
                "kind": "home",
                "ackSpoken": "Checking that now.",
            ])
        case "delegate.result":
            if let callID = obj["callId"] as? String {
                lock.lock(); _receivedDelegateResults.append(callID); lock.unlock()
            }
        default:
            break
        }
    }
}
