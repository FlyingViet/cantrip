import CryptoKit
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
        try testDuplexVoiceStreamParser()
        try await testDuplexGatewayEndToEndWithMockWorker()
        try await testDualBrainSpeechIOPipeline()
        try await testWatchSignedDuplexAndVoiceOnlyListener()
        print("Duplex voice gateway: URL policy, WebSocket codec, stream parser, offline fallback, live relay, Dual-Brain Speech I/O + delegation + barge-in, and Watch P-256 auth passed")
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

    private static func testDuplexVoiceStreamParser() throws {
        var parser = DuplexVoiceStreamParser()
        var sentences: [String] = []
        var delegations: [String] = []
        let raw = "Sure thing, Dr. Smith! Check **this** [doc](https://example.com) at 3.5 meters. [[DELEGATE: Inspect the project build logs and report errors]]"
        // Feed 1 character at a time to stress-test split markers and punctuation boundaries.
        for ch in raw {
            let out = parser.append(String(ch))
            sentences += out.sentences
            delegations += out.delegations
            try duplexCheck(!out.visibleTranscript.contains("[[DELEGATE"), "delegate tag never leaks to visible transcript")
        }
        let tail = parser.finish()
        sentences += tail.sentences
        delegations += tail.delegations

        try duplexCheck(sentences.count == 2, "split into 2 natural spoken sentences (got \(sentences))")
        try duplexCheck(sentences[0] == "Sure thing, Dr. Smith!", "kept Dr. abbreviation intact: \(sentences[0])")
        try duplexCheck(sentences[1] == "Check this doc at 3.5 meters.", "sanitized markdown/link cleanly: \(sentences[1])")
        try duplexCheck(delegations == ["Inspect the project build logs and report errors"], "extracted delegation prompt: \(delegations)")
        try duplexCheck(!tail.visibleTranscript.contains("DELEGATE"), "final transcript excludes delegation syntax")

        // Regression test: stopping and releasing CopilotDuplexVoiceBrain must never resurrect `self` in `deinit`.
        var brain: CopilotDuplexVoiceBrain? = CopilotDuplexVoiceBrain(
            config: .init(
                copilotCommand: "/nonexistent/copilot",
                workdir: "/tmp",
                model: "claude-haiku-5.5",
                effort: "low",
                delegationKind: "home",
                systemPrompt: "Test"
            )
        )
        weak var weakBrain = brain
        brain?.stop()
        brain = nil
        let deadline = Date().addingTimeInterval(2.0)
        while weakBrain != nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        try duplexCheck(weakBrain == nil, "CopilotDuplexVoiceBrain deallocated cleanly after stop()")
    }

    @MainActor
    private static func testDualBrainSpeechIOPipeline() async throws {
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedExec = gateway.delegationExecutor
        let savedBrain = gateway.brainFactory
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
            gateway.brainFactory = savedBrain
        }

        let mockWorker = LocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        let manager = SessionManager()
        let token = "duplex-dual-brain-token-12345678901234"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        // Configure gateway to talk to the local Speech I/O mock worker.
        let cfgStatus = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")
        try duplexCheck(cfgStatus.reachable && cfgStatus.capabilities?.speechIO == true, "Speech I/O worker reported speechIO=true")

        let delegatedPrompt = LockedBox<String?>(nil)
        let delegatedKind = LockedBox<String?>(nil)
        gateway.delegationExecutor = { req, onProgress in
            delegatedPrompt.set(req.prompt)
            delegatedKind.set(req.kind)
            onProgress("thinking", "Analyzing in main Copilot…")
            try? await Task.sleep(for: .milliseconds(180))
            return DuplexHomeDelegationBridge.ResultPayload(
                callID: req.callID,
                ok: true,
                spoken: "Build 100250 succeeded with zero warnings.",
                summary: "Build 100250 succeeded with zero warnings.",
                error: nil
            )
        }

        let mockBrain = MockDuplexVoiceBrain()
        gateway.brainFactory = { kind in
            mockBrain.lastTargetKind.set(kind)
            return mockBrain
        }

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let wsSession = URLSession(configuration: .ephemeral)
        let ws = wsSession.webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        try await ws.send(.string(#"{"type":"session.start","sessionId":"dual-s1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar personal voice assistant"}"#))
        let ready = try await receiveTextEvent(ws, matching: "session.ready")
        try duplexCheck(ready["model"] as? String == "Copilot · mock-fast", "session.ready reports Fast Brain model label: \(ready)")
        try duplexCheck(mockBrain.warmCount.get() == 1, "Fast Brain pre-warmed on session.ready")
        try duplexCheck(mockBrain.lastTargetKind.get() == "familiar", "Familiar hint selects familiar delegation target")

        // Trigger simulated STT final utterance from mock Studio Speech I/O worker.
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"Check the latest build for me","epoch":0}"#))

        // Wait for user transcript, delegation request, delegation result, and spoken summary readout!
        var sawUserFinal = false
        var sawDelegateResult = false
        var sawSummaryTranscript = false
        for _ in 0..<40 {
            let msg = try await ws.receive()
            if case .string(let text) = msg,
               let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               let type = obj["type"] as? String {
                if type == "transcript.delta", obj["role"] as? String == "user", obj["final"] as? Bool == true {
                    sawUserFinal = true
                }
                if type == "delegate.result", obj["ok"] as? Bool == true {
                    sawDelegateResult = true
                }
                if type == "transcript.delta", obj["role"] as? String == "assistant",
                   let body = obj["text"] as? String, body.contains("Build 100250 succeeded") {
                    sawSummaryTranscript = true
                }
                if sawUserFinal && sawDelegateResult && sawSummaryTranscript { break }
            }
        }
        try duplexCheck(sawUserFinal, "received final user transcript from Speech I/O worker")
        try duplexCheck(delegatedPrompt.get() == "Check latest TestFlight build status", "main Copilot received clean delegated prompt")
        try duplexCheck(delegatedKind.get() == "familiar", "delegation routed to familiar session")
        try duplexCheck(sawDelegateResult, "client received main Copilot delegate.result")
        try duplexCheck(sawSummaryTranscript, "Fast Brain summarized main Copilot result aloud")

        let ttsReceived = mockWorker.receivedTTSTexts
        try duplexCheck(ttsReceived.contains(where: { $0.contains("On it, having Copilot check") }), "Studio TTS received fast ack sentence: \(ttsReceived)")
        try duplexCheck(ttsReceived.allSatisfy { !$0.contains("[[DELEGATE") }, "Studio TTS never received raw DELEGATE tag")
        try duplexCheck(ttsReceived.contains(where: { $0.contains("Build 100250 succeeded") }), "Studio TTS received spoken summary readout: \(ttsReceived)")

        // Test barge-in aborts active Fast Brain turn and returns listening at epoch 1.
        try await ws.send(.string(#"{"type":"barge_in","epoch":1}"#))
        var sawListeningEpoch1 = false
        for _ in 0..<20 {
            let ev = try await receiveTextEvent(ws, matching: "assistant.state")
            if ev["state"] as? String == "listening", (ev["epoch"] as? Int) == 1 {
                sawListeningEpoch1 = true
                break
            }
        }
        try duplexCheck(sawListeningEpoch1, "barge_in returns assistant to listening at epoch 1")
        try duplexCheck(mockBrain.abortCount.get() >= 1, "barge_in aborted Fast Brain turn")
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

    /// Verifies Apple Watch P-256 (`cantrip-device-v1`) authentication on `/api/v1/voice/duplex`
    /// across BOTH the main host listener and the `:8799` voice-only Funnel listener, plus strict
    /// scoping (non-voice routes and duplex config blocked on voice-only listener) and replay/bad-sig rejection.
    @MainActor
    private static func testWatchSignedDuplexAndVoiceOnlyListener() async throws {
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

        let mockWorker = LocalMockDuplexWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }
        memEnabled = true
        memWorkerURL = "http://127.0.0.1:\(mockPort)"

        let tmpRegistryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-duplex-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRegistryDir, withIntermediateDirectories: true)
        let tmpRegistryURL = tmpRegistryDir.appendingPathComponent("watch-devices.json")
        defer { try? FileManager.default.removeItem(at: tmpRegistryDir) }
        let registry = WatchDeviceRegistry(file: tmpRegistryURL)
        let watchKey = P256.Signing.PrivateKey()
        let registered = try registry.register(
            name: "Test Watch Ultra",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        ).device

        let manager = SessionManager()
        let token = "watch-duplex-pair-token-1234567890123456"
        let server = RemoteControlServer(manager: manager, watchDevices: registry)
        server.advertisesLANService = false
        let mainPort = try pickFreePort()
        let voicePort = try pickFreePort()
        server.start(port: mainPort, token: token, servesLAN: false)
        try server.startVoiceListener(port: voicePort)
        defer {
            server.stopVoiceListener()
            server.stop()
        }
        try await Task.sleep(for: .milliseconds(150))

        func signedHeaders(
            method: String, target: String, body: Data = Data(),
            deviceID: UUID = registered.id, key: P256.Signing.PrivateKey = watchKey,
            nonce: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        ) throws -> [String: String] {
            let time = String(Int(Date().timeIntervalSince1970))
            let canonical = DeviceSignature.canonical(method: method, target: target, time: time, nonce: nonce, body: body)
            let sig = try key.signature(for: Data(canonical.utf8)).derRepresentation.base64EncodedString()
            return [
                "X-Cantrip-Device": deviceID.uuidString,
                "X-Cantrip-Time": time,
                "X-Cantrip-Nonce": nonce,
                "X-Cantrip-Signature": sig,
            ]
        }

        let http = URLSession(configuration: .ephemeral)
        func sendHTTP(port: Int, method: String = "GET", target: String, headers: [String: String], body: Data = Data()) async throws -> (Int, Data) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(target)")!)
            req.httpMethod = method
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if method != "GET" {
                req.httpBody = body
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await http.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        }

        // 1. Voice-only listener (:voicePort) blocks non-voice routes and duplex config with 404 even with valid Watch signature or pairing token.
        for blocked in ["/api/v1/sessions", "/api/v1/home", "/", "/api/v1/voice/vocabulary"] {
            let hdrs = try signedHeaders(method: "GET", target: blocked)
            let (code, _) = try await sendHTTP(port: voicePort, target: blocked, headers: hdrs)
            try duplexCheck(code == 404, "voice-only listener blocks \(blocked) with 404 (got \(code))")
        }
        let cfgBody = Data(#"{"enabled":false}"#.utf8)
        let (cfgVoiceCode, _) = try await sendHTTP(
            port: voicePort, method: "POST", target: "/api/v1/voice/duplex/config",
            headers: try signedHeaders(method: "POST", target: "/api/v1/voice/duplex/config", body: cfgBody),
            body: cfgBody
        )
        try duplexCheck(cfgVoiceCode == 404, "voice-only listener blocks duplex config with 404 (got \(cfgVoiceCode))")

        // Watch-signed duplex config on main listener is forbidden (403); pairing token stays required.
        let (cfgMainWatchCode, _) = try await sendHTTP(
            port: mainPort, method: "POST", target: "/api/v1/voice/duplex/config",
            headers: try signedHeaders(method: "POST", target: "/api/v1/voice/duplex/config", body: cfgBody),
            body: cfgBody
        )
        try duplexCheck(cfgMainWatchCode == 403, "main listener blocks Watch-signed duplex config with 403 (got \(cfgMainWatchCode))")

        // 2. Missing or bad signatures on /api/v1/voice/duplex and /status get 401 on BOTH listeners.
        for port in [mainPort, voicePort] {
            let (unauthCode, _) = try await sendHTTP(port: port, target: "/api/v1/voice/duplex", headers: [:])
            try duplexCheck(unauthCode == 401, "unauthenticated duplex on port \(port) rejected with 401 (got \(unauthCode))")

            let wrongKey = P256.Signing.PrivateKey()
            let badHdrs = try signedHeaders(method: "GET", target: "/api/v1/voice/duplex", key: wrongKey)
            let (badCode, _) = try await sendHTTP(port: port, target: "/api/v1/voice/duplex", headers: badHdrs)
            try duplexCheck(badCode == 401, "wrong-key duplex on port \(port) rejected with 401 (got \(badCode))")

            let unknownHdrs = try signedHeaders(method: "GET", target: "/api/v1/voice/duplex", deviceID: UUID())
            let (unkCode, _) = try await sendHTTP(port: port, target: "/api/v1/voice/duplex", headers: unknownHdrs)
            try duplexCheck(unkCode == 401, "unknown-device duplex on port \(port) rejected with 401 (got \(unkCode))")
        }

        // 3. Valid Watch-signed GET /api/v1/voice/duplex/status succeeds on voice-only listener.
        let statusHdrs = try signedHeaders(method: "GET", target: "/api/v1/voice/duplex/status?refresh=1")
        let (stCode, stData) = try await sendHTTP(port: voicePort, target: "/api/v1/voice/duplex/status?refresh=1", headers: statusHdrs)
        try duplexCheck(stCode == 200, "Watch-signed duplex status on voice-only listener returns 200")
        let st = try JSONDecoder().decode(DuplexVoiceStatus.self, from: stData)
        try duplexCheck(st.reachable && st.model == "mock-duplex-v1", "Watch sees reachable mock duplex worker")

        // Replaying the exact same signature headers must be rejected with 401.
        let (replayCode, _) = try await sendHTTP(port: voicePort, target: "/api/v1/voice/duplex/status?refresh=1", headers: statusHdrs)
        try duplexCheck(replayCode == 401, "replayed Watch signature rejected with 401")

        // 4. Valid Watch-signed WebSocket upgrade + full-duplex round-trip works on BOTH main and voice-only (:8799) listeners.
        for port in [voicePort, mainPort] {
            var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/v1/voice/duplex")!)
            for (k, v) in try signedHeaders(method: "GET", target: "/api/v1/voice/duplex") {
                wsReq.setValue(v, forHTTPHeaderField: k)
            }
            let wsSession = URLSession(configuration: .ephemeral)
            let ws = wsSession.webSocketTask(with: wsReq)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            try await ws.send(.string(#"{"type":"session.start","sessionId":"watch-s1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
            let ready = try await receiveTextEvent(ws, matching: "session.ready")
            try duplexCheck(ready["model"] as? String == "mock-duplex-v1", "Watch WS session.ready on port \(port)")

            let frame = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 7, payload: Data(repeating: 0x3C, count: 960))
            try await ws.send(.data(frame.encode()))
            let echoed = DuplexVoiceAudioPacket.decode(try await receiveBinary(ws))
            try duplexCheck(echoed?.sequence == 7 && echoed?.payload.count == 960, "Watch WS binary PCM16 round-trip on port \(port)")
        }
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

private final class MockDuplexVoiceBrain: DuplexVoiceBrain, @unchecked Sendable {
    var modelLabel: String { "Copilot · mock-fast" }
    let warmCount = LockedBox(0)
    let abortCount = LockedBox(0)
    let lastTargetKind = LockedBox("")

    func warmUp() {
        warmCount.set(warmCount.get() + 1)
    }

    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        DispatchQueue.global().async {
            onEvent(.toolActivity("Checking build status…"))
            onEvent(.delta("On it, having Copilot check that right now. "))
            onEvent(.delta("[[DELEGATE: Check latest TestFlight build status]]"))
            onEvent(.finished)
        }
    }

    func summarizeDelegation(
        prompt: String,
        ok: Bool,
        spoken: String,
        summary: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        DispatchQueue.global().async {
            onEvent(.delta("Good news: \(summary)"))
            onEvent(.finished)
        }
    }

    func abortCurrentTurn() {
        abortCount.set(abortCount.get() + 1)
    }

    func stop() {}
}

/// Deterministic mock Studio Speech I/O worker (`speechIO: true`) for testing Dual-Brain orchestration.
private final class LocalMockSpeechIOWorker: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "cantrip.test.mock-speech-io-worker")
    private var sockets: [NWConnection] = []
    private let lock = NSLock()
    private var _receivedTTSTexts: [String] = []
    var receivedTTSTexts: [String] {
        lock.lock(); defer { lock.unlock() }; return _receivedTTSTexts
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
            listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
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
                    let body = Data(#"{"ok":true,"protocolVersion":1,"model":"parakeet-kokoro","capabilities":{"codecs":["pcm16"],"sampleRates":[24000],"fullDuplex":true,"bargeIn":true,"toolDelegation":true,"speechIO":true}}"#.utf8)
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
                    if frame.opcode == .text {
                        self.handleJSON(frame.payload, on: conn)
                    } else if frame.opcode == .close {
                        conn.cancel()
                        return
                    }
                }
            }
            if isComplete || err != nil { conn.cancel(); return }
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
                "sessionId": obj["sessionId"] as? String ?? "dual-s1",
                "model": "parakeet-kokoro",
                "codec": "pcm16",
                "sampleRate": 24_000,
                "epoch": 0,
                "speechIO": true,
            ])
        case "test.emit_stt":
            send([
                "type": "stt.final",
                "text": obj["text"] as? String ?? "hello",
                "epoch": obj["epoch"] as? Int ?? 0,
            ])
        case "tts.speak":
            if let text = obj["text"] as? String, !text.isEmpty {
                lock.lock(); _receivedTTSTexts.append(text); lock.unlock()
            }
            let ep = obj["epoch"] as? Int ?? 0
            send(["type": "assistant.state", "state": "speaking", "epoch": ep])
            if (obj["final"] as? Bool) == true {
                send(["type": "assistant.state", "state": "listening", "epoch": ep])
                send(["type": "tts.done", "epoch": ep])
            }
        case "barge_in":
            send(["type": "assistant.state", "state": "listening", "epoch": obj["epoch"] as? Int ?? 1])
        default:
            break
        }
    }
}

