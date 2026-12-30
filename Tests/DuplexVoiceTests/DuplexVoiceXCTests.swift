import CryptoKit
import Foundation
import Network
import XCTest
@testable import Cantrip

@MainActor
final class DuplexVoiceHostXCTests: XCTestCase {
    func testDuplexURLPolicyEnforcesLocalAndTailscaleOnly() throws {
        let loopback = try DuplexVoiceURLPolicy.validate("http://127.0.0.1:8766/")
        XCTAssertEqual(loopback.healthURL.absoluteString, "http://127.0.0.1:8766/health")
        XCTAssertEqual(loopback.webSocketURL.absoluteString, "ws://127.0.0.1:8766/v1/duplex")

        let tailnet = try DuplexVoiceURLPolicy.validate("wss://studio-host.example.ts.net:8766/v1/duplex")
        XCTAssertEqual(tailnet.healthURL.absoluteString, "https://studio-host.example.ts.net:8766/health")
        XCTAssertEqual(tailnet.webSocketURL.absoluteString, "wss://studio-host.example.ts.net:8766/v1/duplex")

        let lan = try DuplexVoiceURLPolicy.validate("https://192.168.1.50:8766")
        XCTAssertEqual(lan.webSocketURL.absoluteString, "wss://192.168.1.50:8766/v1/duplex")

        for bad in [
            "https://api.openai.com/v1/realtime",
            "wss://voice.example.com/v1/duplex",
            "http://192.168.1.50:8766",
            "http://studio.example.ts.net:8766",
            "https://user:pass@127.0.0.1:8766",
            "",
        ] {
            XCTAssertThrowsError(try DuplexVoiceURLPolicy.validate(bad), "Should reject \(bad)")
        }
    }

    func testWebSocketRFC6455HandshakeAndAudioPacketFraming() throws {
        XCTAssertEqual(
            WebSocketCodec.acceptKey(for: "dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        )

        var parser = WebSocketFrameParser(requireMasked: true)
        let f1 = WebSocketCodec.encode(WebSocketFrame(fin: false, opcode: .text, payload: Data("hel".utf8)), masked: true)
        let f2 = WebSocketCodec.encode(WebSocketFrame(fin: true, opcode: .continuation, payload: Data("lo".utf8)), masked: true)
        let parsed = try parser.append(f1 + f2)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(String(data: parsed[0].payload, encoding: .utf8), "hello")

        let pcm = Data((0..<960).map { UInt8($0 & 0xFF) })
        let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 42, payload: pcm)
        XCTAssertEqual(DuplexVoiceAudioPacket.decode(packet.encode()), packet)
    }

    func testMockDuplexSessionBidirectionalAudioBargeInAndAsyncHomeDelegation() async throws {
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

        let mockWorker = XCTLocalMockDuplexWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        let manager = SessionManager()
        let token = "swift-test-duplex-token-1234567890123456"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        let http = URLSession(configuration: .ephemeral)
        func apiRequest(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> (Int, Data) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(gatewayPort)\(path)")!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let (data, resp) = try await http.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, data)
        }

        // Unconfigured -> fallbackToOnDevice.
        let (s0Code, s0Data) = try await apiRequest("/api/v1/voice/duplex/status?refresh=1")
        XCTAssertEqual(s0Code, 200)
        let s0 = try JSONDecoder().decode(DuplexVoiceStatus.self, from: s0Data)
        XCTAssertFalse(s0.reachable)
        XCTAssertTrue(s0.fallbackToOnDevice)

        // Cloud URL refused with 422.
        let (badCode, _) = try await apiRequest("/api/v1/voice/duplex/config", method: "POST", body: [
            "enabled": true,
            "workerURL": "https://api.openai.com/v1/realtime",
        ])
        XCTAssertEqual(badCode, 422)

        // Configure local mock worker -> reachable.
        let (cfgCode, cfgData) = try await apiRequest("/api/v1/voice/duplex/config", method: "POST", body: [
            "enabled": true,
            "workerURL": "http://127.0.0.1:\(mockPort)",
        ])
        XCTAssertEqual(cfgCode, 200)
        let s1 = try JSONDecoder().decode(DuplexVoiceStatus.self, from: cfgData)
        XCTAssertTrue(s1.reachable)
        XCTAssertFalse(s1.fallbackToOnDevice)
        XCTAssertEqual(s1.model, "mock-duplex-v1")

        gateway.delegationExecutor = { req, onProgress in
            onProgress("thinking", "Checking flight status in Cantrip Home…")
            try? await Task.sleep(for: .milliseconds(200))
            return DuplexHomeDelegationBridge.ResultPayload(
                callID: req.callID,
                ok: true,
                spoken: "Your flight departs at 9:15 AM on time.",
                summary: "Flight departs at 9:15 AM on time.",
                error: nil
            )
        }

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let ws = URLSession(configuration: .ephemeral).webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        try await ws.send(.string(#"{"type":"session.start","sessionId":"s1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
        let ready = try await receiveTextEvent(ws, matching: "session.ready")
        XCTAssertEqual(ready["model"] as? String, "mock-duplex-v1")

        // Bidirectional PCM16 frame.
        let outAudio = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 1, payload: Data(repeating: 0x2A, count: 960))
        try await ws.send(.data(outAudio.encode()))
        let inAudio = DuplexVoiceAudioPacket.decode(try await receiveBinary(ws))
        XCTAssertEqual(inAudio?.sequence, 1)
        XCTAssertEqual(inAudio?.payload.count, 960)

        // Barge-in relayed.
        try await ws.send(.string(#"{"type":"barge_in","epoch":2}"#))
        let bargeAck = try await receiveTextEvent(ws, matching: "assistant.state")
        XCTAssertEqual(bargeAck["state"] as? String, "listening")
        XCTAssertEqual(bargeAck["epoch"] as? Int, 2)

        // Concurrent audio flows while async Home delegation executes.
        try await ws.send(.string(#"{"type":"test.trigger_delegate","callId":"call-42","prompt":"Check my flight tomorrow"}"#))
        let concurrent = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 2, payload: Data(repeating: 0x55, count: 960))
        try await ws.send(.data(concurrent.encode()))

        var sawConcurrentAudio = false
        var sawProgress = false
        var sawResult = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !(sawConcurrentAudio && sawProgress && sawResult) {
            let msg = try await ws.receive()
            switch msg {
            case .data(let d):
                if DuplexVoiceAudioPacket.decode(d)?.sequence == 2 { sawConcurrentAudio = true }
            case .string(let s):
                if let obj = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any],
                   let type = obj["type"] as? String {
                    if type == "delegate.progress" && obj["callId"] as? String == "call-42" { sawProgress = true }
                    if type == "delegate.result" && obj["callId"] as? String == "call-42" {
                        XCTAssertEqual(obj["ok"] as? Bool, true)
                        XCTAssertTrue((obj["spoken"] as? String)?.contains("9:15 AM") == true)
                        sawResult = true
                    }
                }
            @unknown default:
                break
            }
        }
        XCTAssertTrue(sawConcurrentAudio)
        XCTAssertTrue(sawProgress)
        XCTAssertTrue(sawResult)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(mockWorker.receivedDelegateResults.contains("call-42"))

        // Stop mock worker -> offline status signals automatic fallback.
        mockWorker.stop()
        let (offCode, offData) = try await apiRequest("/api/v1/voice/duplex/status?refresh=1")
        XCTAssertEqual(offCode, 200)
        let offStatus = try JSONDecoder().decode(DuplexVoiceStatus.self, from: offData)
        XCTAssertFalse(offStatus.reachable)
        XCTAssertTrue(offStatus.fallbackToOnDevice)
    }

    func testWatchP256DuplexAuthAndVoiceOnlyListenerScoping() async throws {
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

        let mockWorker = XCTLocalMockDuplexWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }
        memEnabled = true
        memWorkerURL = "http://127.0.0.1:\(mockPort)"

        let tmpRegistryDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-duplex-xctest-\(UUID().uuidString)", isDirectory: true)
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
        let token = "watch-xctest-pair-token-1234567890123456"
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

        // 1. Voice-only listener blocks non-voice routes and duplex config with 404.
        for blocked in ["/api/v1/sessions", "/api/v1/home", "/", "/api/v1/voice/vocabulary"] {
            let (code, _) = try await sendHTTP(
                port: voicePort, target: blocked,
                headers: try signedHeaders(method: "GET", target: blocked)
            )
            XCTAssertEqual(code, 404, "voice-only listener must block \(blocked)")
        }
        let cfgBody = Data(#"{"enabled":false}"#.utf8)
        let (cfgVoiceCode, _) = try await sendHTTP(
            port: voicePort, method: "POST", target: "/api/v1/voice/duplex/config",
            headers: try signedHeaders(method: "POST", target: "/api/v1/voice/duplex/config", body: cfgBody),
            body: cfgBody
        )
        XCTAssertEqual(cfgVoiceCode, 404, "voice-only listener must block duplex config")

        // Pairing token alone does NOT open the voice-only listener (requires Watch P-256 signature).
        let (tokenOnVoiceCode, _) = try await sendHTTP(
            port: voicePort, target: "/api/v1/voice/duplex/status",
            headers: ["Authorization": "Bearer \(token)"]
        )
        XCTAssertEqual(tokenOnVoiceCode, 401, "voice-only listener rejects pairing token without Watch signature")

        // Watch-signed duplex config on main listener is forbidden (403).
        let (cfgMainWatchCode, _) = try await sendHTTP(
            port: mainPort, method: "POST", target: "/api/v1/voice/duplex/config",
            headers: try signedHeaders(method: "POST", target: "/api/v1/voice/duplex/config", body: cfgBody),
            body: cfgBody
        )
        XCTAssertEqual(cfgMainWatchCode, 403)

        // 2. Missing, wrong-key, and unknown-device signatures on /api/v1/voice/duplex get 401 on BOTH listeners.
        for port in [mainPort, voicePort] {
            let (unauth, _) = try await sendHTTP(port: port, target: "/api/v1/voice/duplex", headers: [:])
            XCTAssertEqual(unauth, 401)

            let (wrongKey, _) = try await sendHTTP(
                port: port, target: "/api/v1/voice/duplex",
                headers: try signedHeaders(method: "GET", target: "/api/v1/voice/duplex", key: P256.Signing.PrivateKey())
            )
            XCTAssertEqual(wrongKey, 401)

            let (unknownDev, _) = try await sendHTTP(
                port: port, target: "/api/v1/voice/duplex",
                headers: try signedHeaders(method: "GET", target: "/api/v1/voice/duplex", deviceID: UUID())
            )
            XCTAssertEqual(unknownDev, 401)
        }

        // 3. Valid Watch-signed duplex status succeeds on voice-only listener; replay is rejected (401).
        let statusHdrs = try signedHeaders(method: "GET", target: "/api/v1/voice/duplex/status?refresh=1")
        let (stCode, stData) = try await sendHTTP(port: voicePort, target: "/api/v1/voice/duplex/status?refresh=1", headers: statusHdrs)
        XCTAssertEqual(stCode, 200)
        let st = try JSONDecoder().decode(DuplexVoiceStatus.self, from: stData)
        XCTAssertTrue(st.reachable)
        XCTAssertEqual(st.model, "mock-duplex-v1")

        let (replayCode, _) = try await sendHTTP(port: voicePort, target: "/api/v1/voice/duplex/status?refresh=1", headers: statusHdrs)
        XCTAssertEqual(replayCode, 401)

        // 4. Valid Watch-signed WebSocket upgrade + binary PCM16 round-trip succeeds on BOTH voice-only and main listeners.
        for port in [voicePort, mainPort] {
            var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/v1/voice/duplex")!)
            for (k, v) in try signedHeaders(method: "GET", target: "/api/v1/voice/duplex") {
                wsReq.setValue(v, forHTTPHeaderField: k)
            }
            let ws = URLSession(configuration: .ephemeral).webSocketTask(with: wsReq)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            try await ws.send(.string(#"{"type":"session.start","sessionId":"watch-xctest","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
            let ready = try await receiveTextEvent(ws, matching: "session.ready")
            XCTAssertEqual(ready["model"] as? String, "mock-duplex-v1")

            let frame = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 9, payload: Data(repeating: 0x3C, count: 960))
            try await ws.send(.data(frame.encode()))
            let echoed = DuplexVoiceAudioPacket.decode(try await receiveBinary(ws))
            XCTAssertEqual(echoed?.sequence, 9)
            XCTAssertEqual(echoed?.payload.count, 960)
        }
    }

    func testMultiTurnVoiceContextFollowUpAndHomeFamiliarIsolation() {
        let store = DuplexVoiceHistoryStore()
        let homeMessages = [
            ChatMessage(role: .user, text: "Check home router firmware"),
            ChatMessage(role: .assistant, text: "Router firmware is current."),
        ]
        let familiarMessages = [
            ChatMessage(role: .user, text: "Old forgotten Paris chat"),
            ChatMessage(role: .assistant, text: "Old Paris reply."),
            ChatMessage(role: .freshStart, text: ChatSession.freshStartCaption),
            ChatMessage(role: .user, text: "What's the weather in Toronto?"),
            ChatMessage(role: .assistant, text: "Toronto is 34°F and cloudy today."),
        ]

        let famTurns = DuplexVoiceConversationContext.extractChatTurns(from: familiarMessages, limit: 4)
        XCTAssertEqual(famTurns.count, 1)
        XCTAssertTrue(famTurns[0].user.contains("Toronto"))
        XCTAssertFalse(famTurns.contains { $0.user.contains("Paris") })

        let followUpPrompt = DuplexVoiceConversationContext.composeTurnPrompt(
            utterance: "for the week",
            recentTurns: famTurns
        )
        XCTAssertTrue(followUpPrompt.contains("Immediately preceding turn"))
        XCTAssertTrue(followUpPrompt.contains("What's the weather in Toronto?"))
        XCTAssertTrue(followUpPrompt.contains("User says: for the week"))

        let delegatedPrompt = DuplexVoiceConversationContext.composeDelegationPrompt(
            prompt: "Build a forecast Space for the week",
            recentVoiceTurns: [
                DuplexVoiceTurn(user: "What's the weather in Toronto?", assistant: "Toronto is 34 degrees today.", source: .voice),
            ]
        )
        XCTAssertTrue(delegatedPrompt.contains("What's the weather in Toronto?"))
        XCTAssertTrue(delegatedPrompt.contains("Voice request: Build a forecast Space for the week"))
        XCTAssertLessThanOrEqual(delegatedPrompt.count, DuplexHomeDelegationBridge.maximumPromptLength)

        store.record(DuplexVoiceTurn(user: "Home status", assistant: "All healthy.", source: .voice), for: "home", freshStartCount: 0)
        store.record(DuplexVoiceTurn(user: "Toronto weather", assistant: "34 degrees.", source: .voice), for: "familiar", freshStartCount: 1)
        XCTAssertEqual(store.recentTurns(for: "home", freshStartCount: 0).map(\.user), ["Home status"])
        XCTAssertEqual(store.recentTurns(for: "familiar", freshStartCount: 1).map(\.user), ["Toronto weather"])
        XCTAssertTrue(store.recentTurns(for: "familiar", freshStartCount: 2).isEmpty)

        let homeTurns = DuplexVoiceConversationContext.extractChatTurns(from: homeMessages, limit: 4)
        let famSystemPrompt = CantripDuplexVoiceBrain.buildSystemPrompt(
            seed: DuplexVoiceBrainSeed(delegationKind: "familiar", priorTurns: famTurns, locationLabel: "Santa Clara, CA")
        )
        XCTAssertTrue(famSystemPrompt.contains("What's the weather in Toronto?"))
        XCTAssertFalse(famSystemPrompt.contains("router firmware"))
        XCTAssertTrue(famSystemPrompt.contains("Let me look into that. Keep talking while I check."))
        XCTAssertFalse(famSystemPrompt.contains("handing that off to Cantrip"))
        let homeSystemPrompt = CantripDuplexVoiceBrain.buildSystemPrompt(delegationKind: "home")
        XCTAssertTrue(homeSystemPrompt.contains("handing that off to Cantrip"))
        XCTAssertFalse(famSystemPrompt.contains("main Copilot"))
        XCTAssertEqual(homeTurns.count, 1)
    }

    func testCoreMemoryInjectionPrivacySuppressionAndPromptGuidance() throws {
        let gateway = DuplexVoiceGateway.shared
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedReadMemory = gateway.readMemoryConfig
        gateway.resetForTests()
        gateway.locationLabelProvider = { nil }
        defer {
            gateway.resetForTests()
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedReadMemory
        }

        let tmpVault = FileManager.default.temporaryDirectory
            .appendingPathComponent("duplex-core-mem-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpVault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpVault) }

        try "# MEMORY\n- Mac mini control plane; Studio M5 Max builds.\n"
            .write(to: tmpVault.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        try "# USER\n- Alex prefers concise spoken replies and aisle seats.\n"
            .write(to: tmpVault.appendingPathComponent("USER.md"), atomically: true, encoding: .utf8)

        let manager = SessionManager()
        manager.homeSession.messages = []
        manager.familiarSession.messages = []
        gateway.sessionProvider = { kind in
            kind == "familiar" ? manager.familiarSession : manager.homeSession
        }
        gateway.readMemoryConfig = { (true, tmpVault.path) }

        // 1. Enabled, non-private session loads MEMORY.md + USER.md and guides fast brain to delegate deeper reads/writes.
        let homeSeed = gateway.buildBrainSeed(for: "home").seed
        let coreMemory = try XCTUnwrap(homeSeed.coreMemory)
        XCTAssertTrue(coreMemory.contains("Mac mini control plane"))
        XCTAssertTrue(coreMemory.contains("Alex prefers concise spoken replies"))
        XCTAssertNotNil(homeSeed.memoryVaultPath)

        let homePrompt = CantripDuplexVoiceBrain.buildSystemPrompt(seed: homeSeed)
        XCTAssertTrue(homePrompt.contains("MEMORY.md"))
        XCTAssertTrue(homePrompt.contains("USER.md"))
        XCTAssertTrue(homePrompt.contains("Mac mini control plane"))
        XCTAssertTrue(homePrompt.contains("aisle seats"))
        XCTAssertTrue(homePrompt.contains("READ-ONLY background context"))
        XCTAssertTrue(homePrompt.contains("view/grep/glob"))
        XCTAssertTrue(homePrompt.contains("[[DELEGATE:"))

        // Voice front-end policy must always exclude code-edit/agent tools, hide file read tools when
        // memory reads are disabled, and keep heavy/write/secret MCPs disabled.
        for forbidden in ["edit", "create", "task", "sql", "ask_user", "skill"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.excludedCopilotTools.contains(forbidden), "\(forbidden) must stay excluded")
        }
        for forbidden in ["Edit", "Write", "MultiEdit", "NotebookEdit", "Agent", "Task", "AskUserQuestion", "Skill"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.disallowedClaudeTools.contains(forbidden), "\(forbidden) must stay disallowed")
        }
        for readTool in ["view", "grep", "glob"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.excludedCopilotTools(allowMemoryReads: true).contains(readTool))
            XCTAssertTrue(DuplexVoiceToolPolicy.excludedCopilotTools(allowMemoryReads: false).contains(readTool))
        }
        for readTool in ["Read", "Glob", "Grep", "LS"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.disallowedClaudeTools(allowMemoryReads: true).contains(readTool))
            XCTAssertTrue(DuplexVoiceToolPolicy.disallowedClaudeTools(allowMemoryReads: false).contains(readTool))
        }
        XCTAssertTrue(DuplexVoiceToolPolicy.defaultDisabledMCPServers.contains("bitwarden"))
        XCTAssertTrue(DuplexVoiceToolPolicy.defaultDisabledMCPServers.contains("xcode"))

        // 2. Memory disabled -> coreMemory/memoryVaultPath/notesIndex are nil and system prompt contains none of MEMORY.md/USER.md.
        gateway.readMemoryConfig = { (false, tmpVault.path) }
        let disabledSeed = gateway.buildBrainSeed(for: "home").seed
        XCTAssertNil(disabledSeed.coreMemory)
        XCTAssertNil(disabledSeed.memoryVaultPath)
        XCTAssertNil(disabledSeed.notesIndex)
        let disabledPrompt = CantripDuplexVoiceBrain.buildSystemPrompt(seed: disabledSeed)
        XCTAssertFalse(disabledPrompt.contains("Mac mini control plane"))
        XCTAssertFalse(disabledPrompt.contains("aisle seats"))
        XCTAssertFalse(disabledPrompt.contains("MEMORY.md"))
        XCTAssertFalse(gateway.logDirectVoiceTurn(user: "Secret question", assistant: "Secret answer", targetKind: "home"))

        // 3. Private session suppresses coreMemory, vault path, tasks summary & logging while preserving Home vs Familiar isolation.
        gateway.readMemoryConfig = { (true, tmpVault.path) }
        manager.homeSession.isPrivate = true
        let privateHomeSeed = gateway.buildBrainSeed(for: "home").seed
        XCTAssertNil(privateHomeSeed.coreMemory)
        XCTAssertNil(privateHomeSeed.memoryVaultPath)
        XCTAssertNil(privateHomeSeed.notesIndex)
        XCTAssertNil(privateHomeSeed.tasksSummary)
        XCTAssertFalse(CantripDuplexVoiceBrain.buildSystemPrompt(seed: privateHomeSeed).contains("Mac mini control plane"))
        XCTAssertFalse(gateway.logDirectVoiceTurn(user: "Private home question", assistant: "Private home answer", targetKind: "home"))

        // Familiar (non-private) still loads core memory independently from private Home!
        let familiarSeed = gateway.buildBrainSeed(for: "familiar").seed
        XCTAssertNotNil(familiarSeed.coreMemory)
        XCTAssertTrue(CantripDuplexVoiceBrain.buildSystemPrompt(seed: familiarSeed).contains("aisle seats"))

        // 4. Local-private session suppresses coreMemory & logging as well.
        manager.homeSession.isPrivate = false
        let localPrivateSession = ChatSession(id: ChatSession.privateLocalID)
        XCTAssertTrue(localPrivateSession.isLocalPrivate)
        gateway.sessionProvider = { kind in
            kind == "familiar" ? localPrivateSession : manager.homeSession
        }
        let localPrivateFamSeed = gateway.buildBrainSeed(for: "familiar").seed
        XCTAssertNil(localPrivateFamSeed.coreMemory)
        XCTAssertFalse(CantripDuplexVoiceBrain.buildSystemPrompt(seed: localPrivateFamSeed).contains("aisle seats"))
        XCTAssertFalse(gateway.logDirectVoiceTurn(user: "Local private prompt", assistant: "Local private reply", targetKind: "familiar"))

        // Confirm zero session files were written during any suppressed attempt.
        let sessionsDir = tmpVault.appendingPathComponent("sessions")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: sessionsDir.path)) ?? []
        XCTAssertTrue(files.isEmpty, "Suppressed sessions must not create session log files: \(files)")
    }

    func testDualBrainDirectVoiceTurnsLogToDailySessionWithoutDuplicatingDelegations() async throws {
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedExec = gateway.delegationExecutor
        let savedBrain = gateway.brainFactory
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedReadMemory = gateway.readMemoryConfig
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        gateway.locationLabelProvider = { nil }
        AppSettings.shared.cantripHomeEnabled = true
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.delegationExecutor = savedExec
            gateway.brainFactory = savedBrain
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedReadMemory
            AppSettings.shared.cantripHomeEnabled = savedHomeEnabled
        }

        let tmpVault = FileManager.default.temporaryDirectory
            .appendingPathComponent("duplex-session-log-xctest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpVault, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpVault) }
        try "# MEMORY\n- Homelab NAS at .34\n"
            .write(to: tmpVault.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        try "# USER\n- Alex Rivera\n"
            .write(to: tmpVault.appendingPathComponent("USER.md"), atomically: true, encoding: .utf8)

        let memoryFlag = XCTLockedBox<Bool>(true)
        gateway.readMemoryConfig = { (memoryFlag.get(), tmpVault.path) }

        let mockWorker = XCTLocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        let manager = SessionManager()
        manager.homeSession.messages = []
        manager.familiarSession.messages = []
        let token = "duplex-memory-log-token-1234567890123"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        _ = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")

        let delegationCount = XCTLockedBox<Int>(0)
        gateway.delegationExecutor = { req, _ in
            delegationCount.set(delegationCount.get() + 1)
            return DuplexHomeDelegationBridge.ResultPayload(
                callID: req.callID,
                ok: true,
                spoken: "Updated USER.md with your window seat preference.",
                summary: "Updated USER.md with your window seat preference.",
                error: nil
            )
        }

        let capturedSeeds = XCTLockedBox<[DuplexVoiceBrainSeed]>([])
        gateway.brainFactory = { seed in
            var s = capturedSeeds.get(); s.append(seed); capturedSeeds.set(s)
            return XCTMemoryLoggingMockBrain()
        }

        let todayLogURL = tmpVault
            .appendingPathComponent("sessions")
            .appendingPathComponent("\(ISODate.localDay(Date())).md")

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let wsSession = URLSession(configuration: .ephemeral)

        // Session 1 (Familiar, non-private, memory enabled):
        // - Turn 1: delegated turn -> must NOT log ack, result, or announcement from DuplexVoiceRelaySession.
        // - Turn 2: direct voice turn -> MUST append once with clean user utterance and Copilot Voice (Familiar).
        // - Turn 3: interrupted barge-in turn -> must NOT append to daily session log.
        do {
            let ws = wsSession.webSocketTask(with: wsReq)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            try await ws.send(.string(#"{"type":"session.start","sessionId":"mem-fam-1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar personal voice assistant"}"#))
            _ = try await receiveTextEvent(ws, matching: "session.ready")

            let seeds = capturedSeeds.get()
            XCTAssertEqual(seeds.count, 1)
            XCTAssertTrue(seeds[0].coreMemory?.contains("Homelab NAS") == true)
            XCTAssertTrue(seeds[0].coreMemory?.contains("Alex Rivera") == true)

            // Turn 1: Delegated turn (triggers [[DELEGATE: ...]] -> delegate.result -> spoken summary).
            try await ws.send(.string(#"{"type":"test.emit_stt","text":"DELEGATE_MEMORY remember I like window seats","epoch":0}"#))
            var sawDelegateResult = false
            var sawAnnouncement = false
            for _ in 0..<40 {
                let msg = try await ws.receive()
                if case .string(let text) = msg,
                   let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
                    if obj["type"] as? String == "delegate.result" { sawDelegateResult = true }
                    if obj["type"] as? String == "transcript.delta",
                       obj["role"] as? String == "assistant",
                       obj["final"] as? Bool == true,
                       let body = obj["text"] as? String,
                       body.contains("window seat preference") {
                        sawAnnouncement = true
                    }
                    if sawDelegateResult && sawAnnouncement { break }
                }
            }
            XCTAssertTrue(sawDelegateResult)
            XCTAssertTrue(sawAnnouncement)
            XCTAssertEqual(delegationCount.get(), 1)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertFalse(FileManager.default.fileExists(atPath: todayLogURL.path),
                           "Delegated turn (ack + delegate.result + announcement) must not double-log from DuplexVoiceRelaySession")

            // Turn 2: Direct voice turn (source == .voice, no delegation) -> MUST log cleanly.
            try await ws.send(.string(#"{"type":"test.emit_stt","text":"What is on my schedule tomorrow morning?","epoch":0}"#))
            _ = try await receiveAssistantFinalText(ws, containing: "design review at 10 AM")

            let logDeadline = Date().addingTimeInterval(2.0)
            while !FileManager.default.fileExists(atPath: todayLogURL.path), Date() < logDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let logAfterDirect = try String(contentsOf: todayLogURL, encoding: .utf8)
            XCTAssertTrue(logAfterDirect.contains("· Cantrip Voice (Familiar)"))
            XCTAssertTrue(logAfterDirect.contains("**User:** What is on my schedule tomorrow morning?"))
            XCTAssertTrue(logAfterDirect.contains("**Assistant:** You have a design review at 10 AM tomorrow."))
            XCTAssertFalse(logAfterDirect.contains("[Conversation continuity"), "Logged user text must not include internal continuity wrapper")
            XCTAssertFalse(logAfterDirect.contains("DELEGATE_MEMORY"))
            XCTAssertFalse(logAfterDirect.contains("window seat preference"))
            let entryCountAfterDirect = logAfterDirect.components(separatedBy: "\n## ").count - 1
            XCTAssertEqual(entryCountAfterDirect, 1, "Expected exactly 1 logged entry after 1 delegated + 1 direct turn")

            // Turn 3: Barge-in mid-reply -> must NOT append interrupted fragment to daily session log.
            try await ws.send(.string(#"{"type":"test.emit_stt","text":"SLOW_BARGE_IN tell me a long story","epoch":0}"#))
            try await Task.sleep(for: .milliseconds(80))
            try await ws.send(.string(#"{"type":"barge_in","epoch":1}"#))
            try await Task.sleep(for: .milliseconds(150))
            let logAfterBargeIn = try String(contentsOf: todayLogURL, encoding: .utf8)
            XCTAssertEqual(logAfterBargeIn, logAfterDirect, "Interrupted barge-in turn must not write to daily session log")

            try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
        }

        // Session 2 (Home, private mode ON): direct voice turn must NOT seed coreMemory or append to daily log.
        manager.homeSession.isPrivate = true
        let logBeforePrivate = try String(contentsOf: todayLogURL, encoding: .utf8)
        do {
            let ws = wsSession.webSocketTask(with: wsReq)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            try await ws.send(.string(#"{"type":"session.start","sessionId":"mem-home-priv","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
            _ = try await receiveTextEvent(ws, matching: "session.ready")
            let seeds = capturedSeeds.get()
            XCTAssertEqual(seeds.count, 2)
            XCTAssertNil(seeds[1].coreMemory, "Private Home session must skip coreMemory injection")

            try await ws.send(.string(#"{"type":"test.emit_stt","text":"Private medical appointment check","epoch":0}"#))
            _ = try await receiveAssistantFinalText(ws, containing: "Got it")
            try await Task.sleep(for: .milliseconds(150))
            let logAfterPrivate = try String(contentsOf: todayLogURL, encoding: .utf8)
            XCTAssertEqual(logAfterPrivate, logBeforePrivate, "Private session must not append to daily session log")

            try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
        }

        // Session 3 (Home, non-private, memory disabled): must NOT seed coreMemory or append to daily log.
        manager.homeSession.isPrivate = false
        memoryFlag.set(false)
        do {
            let ws = wsSession.webSocketTask(with: wsReq)
            ws.resume()
            defer { ws.cancel(with: .normalClosure, reason: nil) }

            try await ws.send(.string(#"{"type":"session.start","sessionId":"mem-home-off","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20}"#))
            _ = try await receiveTextEvent(ws, matching: "session.ready")
            let seeds = capturedSeeds.get()
            XCTAssertEqual(seeds.count, 3)
            XCTAssertNil(seeds[2].coreMemory, "Disabled memory must skip coreMemory injection")

            try await ws.send(.string(#"{"type":"test.emit_stt","text":"Disabled memory question","epoch":0}"#))
            _ = try await receiveAssistantFinalText(ws, containing: "Got it")
            try await Task.sleep(for: .milliseconds(150))
            let logAfterDisabled = try String(contentsOf: todayLogURL, encoding: .utf8)
            XCTAssertEqual(logAfterDisabled, logBeforePrivate, "Disabled memory must not append to daily session log")

            try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
        }
    }

    func testWatchDuplexTargetsDedicatedVisibleWatchVoiceTab() async throws {
        // 1. Stream parser routes unprefixed [[DELEGATE: ...]] to `.watch` when defaultTarget == .watch,
        // while still honoring explicit [[DELEGATE_CANTRIP: ...]] and [[DELEGATE_FAMILIAR: ...]].
        var watchParser = DuplexVoiceStreamParser(defaultDelegationTarget: .watch)
        let out1 = watchParser.append("On it. [[DELEGATE: Check the app build tab]] ")
        let out2 = watchParser.append("[[DELEGATE_CANTRIP: Schedule a recurring morning check]]")
        let tail = watchParser.finish()
        let items = out1.delegationItems + out2.delegationItems + tail.delegationItems
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0], .init(prompt: "Check the app build tab", target: .watch))
        XCTAssertEqual(items[1], .init(prompt: "Schedule a recurring morning check", target: .cantrip))

        // 2. Watch Voice tab is a visible, non-reserved tab with Cantrip tab-coordination guidance.
        let manager = SessionManager()
        let activeBefore = manager.active.id
        let watchTab = manager.ensureWatchVoiceSession()
        XCTAssertTrue(watchTab.isWatchVoice)
        XCTAssertEqual(watchTab.id, ChatSession.watchVoiceID)
        XCTAssertEqual(watchTab.title, "Watch Voice")
        XCTAssertTrue(manager.sessions.contains(where: { $0.id == ChatSession.watchVoiceID }))
        XCTAssertFalse(SessionManager.isCantripHomeReserved(ChatSession.watchVoiceID))
        XCTAssertTrue(TabInsight.isReadable(watchTab))
        XCTAssertEqual(manager.active.id, activeBefore, "Opening Watch Voice must not steal focus")
        let notes = try XCTUnwrap(manager.tabContextNotes(for: watchTab))
        XCTAssertTrue(notes.contains("Watch Voice"))
        XCTAssertTrue(notes.contains("tab list") && notes.contains("tab ask"))

        // 3. Seed isolation across Watch Voice vs Cantrip Home vs Familiar, plus Watch E2E delegation.
        manager.homeSession.messages = [
            ChatMessage(role: .user, text: "Main Cantrip Home topic"),
            ChatMessage(role: .assistant, text: "Home main history reply."),
        ]
        manager.familiarSession.messages = [
            ChatMessage(role: .user, text: "Familiar personal topic"),
            ChatMessage(role: .assistant, text: "Familiar personal reply."),
        ]
        watchTab.messages = [
            ChatMessage(role: .user, text: "Check my wrist timer"),
            ChatMessage(role: .assistant, text: "Your 5-minute watch timer is running."),
        ]

        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedExec = gateway.delegationExecutor
        let savedBrain = gateway.brainFactory
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedMemoryConfig = gateway.readMemoryConfig
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        gateway.locationLabelProvider = { nil }
        gateway.readMemoryConfig = { (false, "") }
        AppSettings.shared.cantripHomeEnabled = true
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.delegationExecutor = savedExec
            gateway.brainFactory = savedBrain
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedMemoryConfig
            AppSettings.shared.cantripHomeEnabled = savedHomeEnabled
        }

        let mockWorker = XCTLocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        let token = "watch-tab-duplex-token-1234567890123"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        _ = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")

        let delegatedKinds = XCTLockedBox<[String]>([])
        gateway.delegationExecutor = { req, _ in
            var k = delegatedKinds.get(); k.append(req.kind); delegatedKinds.set(k)
            return DuplexHomeDelegationBridge.ResultPayload(
                callID: req.callID,
                ok: true,
                spoken: "Checked the project tab from Watch Voice.",
                summary: "Checked the project tab from Watch Voice.",
                error: nil
            )
        }

        let capturedSeeds = XCTLockedBox<[DuplexVoiceBrainSeed]>([])
        gateway.brainFactory = { seed in
            var list = capturedSeeds.get(); list.append(seed); capturedSeeds.set(list)
            return XCTMemoryLoggingMockBrain()
        }

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let ws = URLSession(configuration: .ephemeral).webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        // Even when systemHint contains both "Familiar" and "Watch" (WatchDuplexClient.familiarSystemHint),
        // Watch duplex routes to the dedicated "watch" tab instead of Cantrip Home or Familiar.
        try await ws.send(.string(#"{"type":"session.start","sessionId":"watch-tab-1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar Watch full-duplex voice assistant"}"#))
        _ = try await receiveTextEvent(ws, matching: "session.ready")

        let seeds = capturedSeeds.get()
        XCTAssertEqual(seeds.count, 1)
        XCTAssertEqual(seeds[0].delegationKind, "watch")
        XCTAssertTrue(seeds[0].priorTurns.contains(where: { $0.user.contains("wrist timer") }))
        XCTAssertFalse(seeds[0].priorTurns.contains(where: { $0.user.contains("Main Cantrip Home") }))
        XCTAssertFalse(seeds[0].priorTurns.contains(where: { $0.user.contains("Familiar personal") }))
        let watchPrompt = CantripDuplexVoiceBrain.buildSystemPrompt(seed: seeds[0])
        XCTAssertTrue(watchPrompt.contains("Watch Voice"))
        XCTAssertTrue(watchPrompt.contains("DELEGATE_CANTRIP"))

        // Trigger default [[DELEGATE: ...]] -> must route to "watch", never Cantrip Home!
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"DELEGATE_MEMORY ask the build tab for status","epoch":0}"#))
        _ = try await receiveTextEvent(ws, matching: "delegate.result")
        XCTAssertEqual(delegatedKinds.get(), ["watch"], "Watch duplex delegations must target the dedicated Watch Voice tab")
        XCTAssertEqual(manager.homeSession.messages.count, 2, "Cantrip Home main history must remain untouched")

        try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
    }

    func testWatchDuplexLocationOverDirectAndVoiceOnlyListener() async throws {
        // Verifies Watch duplex location payload (precise & coarse) over both direct main listener
        // and :8799 voice-only Funnel listener: stripped from Studio worker, injected into Fast Brain
        // seed + mid-session updates, and forwarded through Watch Voice delegation into backend prompts.
        final class CapturingBackend: Backend {
            let lock = NSLock()
            var prompts: [String] = []
            func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
                lock.lock(); prompts.append(request.prompt); lock.unlock()
                DispatchQueue.main.async {
                    onEvent(.textDelta("Ride booked from your location."))
                    onEvent(.done)
                }
            }
            func cancel() {}
            func reset() {}
        }

        final class CapturingVoiceBrain: DuplexVoiceBrain, @unchecked Sendable {
            var modelLabel: String { "Copilot · mock-loc" }
            let utterances = XCTLockedBox<[String]>([])
            func warmUp() {}
            func respond(
                utterance: String,
                epoch: Int,
                onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
            ) {
                var list = utterances.get(); list.append(utterance); utterances.set(list)
                DispatchQueue.global().async {
                    if utterance.contains("Book an Uber") {
                        onEvent(.delta("Handing that off now. [[DELEGATE: Book an Uber ride to SFO from my current location]]"))
                    } else {
                        onEvent(.delta("Got it."))
                    }
                    onEvent(.finished)
                }
            }
            func summarizeDelegation(
                prompt: String, ok: Bool, spoken: String, summary: String, epoch: Int,
                onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
            ) {
                DispatchQueue.global().async {
                    onEvent(.delta(spoken.isEmpty ? "Done." : spoken))
                    onEvent(.finished)
                }
            }
            func abortCurrentTurn() {}
            func stop() {}
        }

        let watchBackend = CapturingBackend()
        let watchChat = ChatSession(id: ChatSession.watchVoiceID, copilotBackend: watchBackend)
        let manager = SessionManager()
        manager.sessions = [watchChat]

        let savedBackendSetting = AppSettings.shared.backend
        let savedMemorySetting = AppSettings.shared.memoryEnabled
        let savedAttachScreen = AppSettings.shared.attachScreen
        let savedShareLocation = AppSettings.shared.shareLocation
        let savedShareCalendar = AppSettings.shared.shareCalendar
        let savedFileRAG = AppSettings.shared.fileRAGEnabled
        AppSettings.shared.backend = .copilot
        AppSettings.shared.memoryEnabled = false
        AppSettings.shared.attachScreen = false
        AppSettings.shared.shareLocation = false
        AppSettings.shared.shareCalendar = false
        AppSettings.shared.fileRAGEnabled = false

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("watch-duplex-loc-\(UUID())")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let registry = WatchDeviceRegistry(file: tmpDir.appendingPathComponent("watch-devices.json"))
        let watchKey = P256.Signing.PrivateKey()
        let watchDevice = try registry.register(
            name: "Apple Watch Ultra",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        ).device

        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedExec = gateway.delegationExecutor
        let savedBrain = gateway.brainFactory
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedMemoryConfig = gateway.readMemoryConfig
        let savedHAForwarder = gateway.haLocationForwarder
        let savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        gateway.locationLabelProvider = { nil }
        gateway.readMemoryConfig = { (false, "") }
        let haConfigURL = tmpDir.appendingPathComponent("home-assistant.json")
        try Data("""
        {"enabled":true,"baseURL":"https://ha.example.internal:8123","token":"duplex-ha-token","defaultDevID":"watch_default","deviceIDs":{"\(watchDevice.id.uuidString)":"watch_duplex"}}
        """.utf8).write(to: haConfigURL)
        let haForwarded = XCTLockedBox<[[String: Any]]>([])
        gateway.haLocationForwarder = HomeAssistantLocationForwarder(
            configURL: { haConfigURL },
            minimumInterval: 0,
            transport: { req in
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    var list = haForwarded.get(); list.append(obj); haForwarded.set(list)
                }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data("[]".utf8), resp)
            }
        )
        AppSettings.shared.cantripHomeEnabled = true
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.delegationExecutor = savedExec
            gateway.brainFactory = savedBrain
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedMemoryConfig
            gateway.haLocationForwarder = savedHAForwarder
            AppSettings.shared.cantripHomeEnabled = savedHomeEnabled
            AppSettings.shared.backend = savedBackendSetting
            AppSettings.shared.memoryEnabled = savedMemorySetting
            AppSettings.shared.attachScreen = savedAttachScreen
            AppSettings.shared.shareLocation = savedShareLocation
            AppSettings.shared.shareCalendar = savedShareCalendar
            AppSettings.shared.fileRAGEnabled = savedFileRAG
        }

        let mockWorker = XCTLocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }

        let token = "watch-duplex-loc-token-1234567890123"
        let server = RemoteControlServer(manager: manager, watchDevices: registry)
        server.advertisesLANService = false
        let mainPort = try pickFreePort()
        let voicePort = try pickFreePort()
        server.start(port: mainPort, token: token, servesLAN: false)
        try server.startVoiceListener(port: voicePort)
        defer { server.stop(); server.stopVoiceListener() }
        try await Task.sleep(for: .milliseconds(150))

        _ = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")

        let capturedSeeds = XCTLockedBox<[DuplexVoiceBrainSeed]>([])
        let createdBrains = XCTLockedBox<[CapturingVoiceBrain]>([])
        gateway.brainFactory = { seed in
            var s = capturedSeeds.get(); s.append(seed); capturedSeeds.set(s)
            let b = CapturingVoiceBrain()
            var bs = createdBrains.get(); bs.append(b); createdBrains.set(bs)
            return b
        }

        func signedWSRequest(port: Int) throws -> URLRequest {
            let target = "/api/v1/voice/duplex"
            var req = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)\(target)")!)
            let ts = String(Int(Date().timeIntervalSince1970))
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let msg = DeviceSignature.canonical(method: "GET", target: target, time: ts, nonce: nonce, body: Data())
            let sig = try watchKey.signature(for: Data(msg.utf8)).derRepresentation.base64EncodedString()
            req.setValue(watchDevice.id.uuidString, forHTTPHeaderField: "X-Cantrip-Device")
            req.setValue(ts, forHTTPHeaderField: "X-Cantrip-Time")
            req.setValue(nonce, forHTTPHeaderField: "X-Cantrip-Nonce")
            req.setValue(sig, forHTTPHeaderField: "X-Cantrip-Signature")
            return req
        }

        // 1. Voice-only (:8799 Funnel) listener with PRECISE Apple Watch location + real delegation into Watch Voice tab.
        let wsFunnel = URLSession(configuration: .ephemeral).webSocketTask(with: try signedWSRequest(port: voicePort))
        wsFunnel.resume()
        defer { wsFunnel.cancel(with: .normalClosure, reason: nil) }

        try await wsFunnel.send(.string(#"""
        {"type":"session.start","sessionId":"watch-loc-funnel","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar Watch full-duplex voice assistant","location":{"latitude":37.38942,"longitude":-122.08187,"label":"Mountain View, CA, United States","accuracy":12,"precise":true,"timeZone":"America/Los_Angeles","age":4,"device":"Apple Watch"}}
        """#))
        _ = try await receiveTextEvent(wsFunnel, matching: "session.ready")

        let funnelSeed = try XCTUnwrap(capturedSeeds.get().first)
        XCTAssertEqual(funnelSeed.delegationKind, "watch")
        XCTAssertEqual(funnelSeed.clientLocation?.device, "Apple Watch")
        XCTAssertEqual(funnelSeed.clientLocation?.precise, true)
        XCTAssertEqual(funnelSeed.clientLocation?.latitude, 37.38942)
        XCTAssertEqual(funnelSeed.clientLocation?.longitude, -122.08187)
        let prompt = CantripDuplexVoiceBrain.buildSystemPrompt(seed: funnelSeed)
        XCTAssertTrue(prompt.contains("my Apple Watch, which is in Mountain View, CA, United States (37.38942, -122.08187), within about 12 m"), prompt)

        // Upstream Studio worker must never receive client GPS coordinates.
        for forwarded in mockWorker.receivedMessages() {
            XCTAssertFalse(forwarded.contains("37.38942"), "Studio worker must not receive client coordinates")
            XCTAssertFalse(forwarded.contains(#""location""#), "session.start location must be stripped before Studio worker")
        }

        // Mid-session location update must stay on Mac host (never forwarded to Studio worker) and inject on next utterance.
        try await wsFunnel.send(.string(#"""
        {"type":"client.location","location":{"latitude":37.77493,"longitude":-122.41942,"label":"San Francisco, CA, United States","accuracy":9,"precise":true,"timeZone":"America/Los_Angeles","age":1,"device":"Apple Watch"}}
        """#))
        try await Task.sleep(for: .milliseconds(80))
        try await wsFunnel.send(.string(#"{"type":"test.emit_stt","text":"Book an Uber to SFO","epoch":0}"#))
        _ = try await receiveTextEvent(wsFunnel, matching: "delegate.result")

        let brainUtterances = createdBrains.get().first?.utterances.get() ?? []
        XCTAssertTrue(brainUtterances.last?.contains("San Francisco, CA, United States (37.77493, -122.41942)") == true,
                      "Mid-session client.location must update fast-brain prompt: \(brainUtterances)")
        let delegatedPrompts = watchBackend.lock.withLock { watchBackend.prompts }
        XCTAssertEqual(delegatedPrompts.count, 1)
        XCTAssertTrue(delegatedPrompts[0].contains("my Apple Watch, which is in San Francisco, CA, United States (37.77493, -122.41942)"),
                      "Delegated Watch Voice turn must carry Watch RemoteClientLocation: \(delegatedPrompts[0])")
        XCTAssertFalse(watchChat.messages.contains { $0.text.contains("37.77493") },
                       "Coordinates must stay in hidden prompt note, never in chat transcript")
        for forwarded in mockWorker.receivedMessages() {
            XCTAssertFalse(forwarded.contains("client.location"))
            XCTAssertFalse(forwarded.contains("37.77493"))
        }
        let haDeadline = Date().addingTimeInterval(3)
        while haForwarded.get().count < 2 && Date() < haDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        let haPayloads = haForwarded.get()
        XCTAssertGreaterThanOrEqual(haPayloads.count, 2, "Duplex session.start and client.location must forward to HA")
        XCTAssertEqual(haPayloads.first?["dev_id"] as? String, "watch_duplex")
        XCTAssertEqual(haPayloads.first?["gps"] as? [Double], [37.38942, -122.08187])
        XCTAssertNil(haPayloads.first?["location_name"])
        XCTAssertTrue(haPayloads.contains { ($0["gps"] as? [Double]) == [37.77493, -122.41942] })
        try await wsFunnel.send(.string(#"{"type":"session.stop","reason":"done"}"#))

        // 2. Direct main listener with COARSE Apple Watch location -> rounds to 0.01 deg (~1 km).
        let wsDirect = URLSession(configuration: .ephemeral).webSocketTask(with: try signedWSRequest(port: mainPort))
        wsDirect.resume()
        defer { wsDirect.cancel(with: .normalClosure, reason: nil) }

        try await wsDirect.send(.string(#"""
        {"type":"session.start","sessionId":"watch-loc-direct","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar Watch full-duplex voice assistant","location":{"latitude":37.38942,"longitude":-122.08187,"label":"Mountain View, CA","accuracy":15,"precise":false,"timeZone":"America/Los_Angeles","age":10,"device":"Apple Watch"}}
        """#))
        _ = try await receiveTextEvent(wsDirect, matching: "session.ready")
        let directSeed = try XCTUnwrap(capturedSeeds.get().last)
        XCTAssertEqual(directSeed.clientLocation?.device, "Apple Watch")
        XCTAssertEqual(directSeed.clientLocation?.precise, false)
        XCTAssertEqual(directSeed.clientLocation?.latitude, 37.39)
        XCTAssertEqual(directSeed.clientLocation?.longitude, -122.08)
        XCTAssertEqual(directSeed.clientLocation?.accuracyMeters, 1_000)
        try await wsDirect.send(.string(#"{"type":"session.stop","reason":"done"}"#))
    }

    func testFamiliarSessionIsSeparateFromCantripHomeAndServedOverHTTP() async throws {
        let manager = SessionManager()
        XCTAssertNotEqual(manager.familiarSession.id, manager.homeSession.id)
        XCTAssertTrue(manager.familiarSession.isFamiliar)
        XCTAssertFalse(manager.familiarSession.isCantripHome)
        XCTAssertFalse(manager.sessions.contains(where: { $0.id == ChatSession.familiarID }))
        XCTAssertTrue(SessionManager.isCantripHomeReserved(ChatSession.familiarID))
        XCTAssertEqual(manager.managedSession(id: ChatSession.familiarID)?.id, ChatSession.familiarID)
        XCTAssertTrue(manager.familiarSession.cantripHomeInstructions.contains("FAMILIAR"))
        XCTAssertTrue(manager.familiarSession.cantripHomeInstructions.contains("cantrip-space"))

        manager.homeSession.messages.append(ChatMessage(role: .assistant, text: "Home engineering handoff"))
        manager.familiarSession.messages.append(ChatMessage(role: .assistant, text: "Familiar personal greeting"))

        let savedHome = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHome }

        let token = "familiar-sep-token-1234567890123456"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = try pickFreePort()
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(150))

        let http = URLSession(configuration: .ephemeral)
        func fetchJSON(_ path: String) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await http.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, obj)
        }

        let (fCode, fBody) = try await fetchJSON("/api/v1/home/familiar")
        XCTAssertEqual(fCode, 200)
        let fSession = fBody["session"] as? [String: Any]
        XCTAssertEqual(fSession?["id"] as? String, ChatSession.familiarID.uuidString)
        XCTAssertEqual(fSession?["isFamiliar"] as? Bool, true)
        XCTAssertEqual(fSession?["isCantripHome"] as? Bool, false)
        let fMsgs = (fSession?["messages"] as? [[String: Any]]) ?? []
        XCTAssertTrue(fMsgs.contains { ($0["text"] as? String) == "Familiar personal greeting" })
        XCTAssertFalse(fMsgs.contains { ($0["text"] as? String) == "Home engineering handoff" })

        let (hCode, hBody) = try await fetchJSON("/api/v1/home")
        XCTAssertEqual(hCode, 200)
        let hSession = hBody["session"] as? [String: Any]
        let hMsgs = (hSession?["messages"] as? [[String: Any]]) ?? []
        XCTAssertTrue(hMsgs.contains { ($0["text"] as? String) == "Home engineering handoff" })
        XCTAssertFalse(hMsgs.contains { ($0["text"] as? String) == "Familiar personal greeting" })

        // Verify Scout suggestion accept routes to familiarSession, NOT homeSession.
        let applied = try HomeSuggestions.shared.apply(
            HomeSuggestionProposal(
                topicKey: "xctest-scout-\(UUID().uuidString.prefix(8))",
                category: "idea",
                title: "Check weekend weather",
                summary: "Looks rainy on Sunday.",
                whyNow: "Weekend approaching",
                urgency: "normal",
                private: false,
                action: .init(kind: "ask", label: "Plan indoor options", prompt: "Suggest indoor plans for Sunday")
            )
        )
        let suggestion = try XCTUnwrap(applied.suggestion)
        defer { _ = try? HomeSuggestions.shared.dismiss(suggestion.id, muteTopic: false) }
        // Queue-only test: mark familiarSession streaming so submitRemote queues cleanly without spawning a CLI process.
        manager.familiarSession.isStreaming = true
        let homeQueuedBefore = manager.homeSession.queued.count
        var acceptReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/home/suggestions/\(suggestion.id.uuidString)/accept")!)
        acceptReq.httpMethod = "POST"
        acceptReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        acceptReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        acceptReq.httpBody = Data("{}".utf8)
        let (acceptData, acceptResp) = try await http.data(for: acceptReq)
        XCTAssertEqual((acceptResp as? HTTPURLResponse)?.statusCode, 200)
        let acceptObj = (try? JSONSerialization.jsonObject(with: acceptData) as? [String: Any]) ?? [:]
        XCTAssertEqual(acceptObj["result"] as? String, "sent")
        XCTAssertTrue(manager.familiarSession.queued.contains { $0.text == "Suggest indoor plans for Sunday" })
        XCTAssertEqual(manager.homeSession.queued.count, homeQueuedBefore)

        // Verify POST /api/v1/sessions/<familiarID>/messages routes directly to familiarSession, NOT homeSession.
        var sendReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(ChatSession.familiarID.uuidString)/messages")!)
        sendReq.httpMethod = "POST"
        sendReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        sendReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        sendReq.httpBody = Data(#"{"text":"Hello from Familiar","mode":"queue"}"#.utf8)
        let (sendData, sendResp) = try await http.data(for: sendReq)
        XCTAssertEqual((sendResp as? HTTPURLResponse)?.statusCode, 202)
        let sendObj = (try? JSONSerialization.jsonObject(with: sendData) as? [String: Any]) ?? [:]
        let sentSession = sendObj["session"] as? [String: Any]
        XCTAssertEqual(sentSession?["id"] as? String, ChatSession.familiarID.uuidString)
        XCTAssertTrue(manager.familiarSession.queued.contains { $0.text == "Hello from Familiar" })
        XCTAssertEqual(manager.homeSession.queued.count, homeQueuedBefore)
        for item in manager.familiarSession.queued {
            _ = manager.familiarSession.removeQueued(id: item.id)
        }
        manager.familiarSession.isStreaming = false

        // Familiar chats must never generate Cantrip Agent completion alerts or Mac notices,
        // while Cantrip Home still does. Home background runs stay quiet by default.
        XCTAssertTrue(manager.familiarSession.isFamiliar)
        XCTAssertFalse(HostServices.shouldPostCantripNotification(for: manager.familiarSession))
        XCTAssertTrue(HostServices.shouldPostCantripNotification(for: manager.homeSession))
        XCTAssertTrue(HostServices.shouldPostCantripCompletionNotification(for: manager.homeSession, backgroundNotifications: false))
        let backgroundRun = ChatSession(id: UUID(), cantripHomeRun: true)
        XCTAssertTrue(HostServices.shouldPostCantripNotification(for: backgroundRun), "Input-needed prompts from background runs still alert")
        XCTAssertFalse(HostServices.shouldPostCantripCompletionNotification(for: backgroundRun, backgroundNotifications: false), "Background job completion alerts stay silent by default")
        XCTAssertFalse(HostServices.shouldPostCantripCompletionNotification(for: manager.homeBackgroundSession, backgroundNotifications: false))
        XCTAssertTrue(HostServices.shouldPostCantripCompletionNotification(for: backgroundRun, backgroundNotifications: true), "Opting in re-enables background job alerts")
        XCTAssertNil(manager.familiarSession.remoteCompletion)
    }

    func testUberDuplexVoiceToolPolicyAndBrowserPreview() {
        let readOnlyTools = [
            "uber_status", "uber_eats_search", "uber_eats_menu", "uber_eats_cart",
            "uber_eats_orders", "uber_eats_track_order", "uber_rides_status", "uber_rides_estimate",
        ]
        let blockedTools = [
            "uber_open_login", "uber_eats_set_address", "uber_eats_add_to_cart",
            "uber_eats_clear_cart", "uber_eats_place_order", "uber_rides_request",
        ]

        XCTAssertTrue(DuplexVoiceToolPolicy.allowedMCPServers.contains("uber"))
        XCTAssertEqual(DuplexVoiceToolPolicy.blockedUberTools, Set(blockedTools))

        for tool in readOnlyTools {
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: tool), "read tool \(tool) must be allowed")
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: "uber-\(tool)"), "Copilot-prefixed \(tool) must be allowed")
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: "mcp__uber__\(tool)"), "Claude-prefixed \(tool) must be allowed")
            XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "uber", tool: tool)))
            XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(claudeTool: "mcp__uber__\(tool)", input: [:])))
            XCTAssertFalse(DuplexVoiceToolPolicy.excludedCopilotTools.contains("uber-\(tool)"))
            XCTAssertFalse(DuplexVoiceToolPolicy.disallowedClaudeTools.contains("mcp__uber__\(tool)"))
        }

        for tool in blockedTools {
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: tool), "mutating tool \(tool) must be blocked")
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: "uber-\(tool)"), "Copilot-prefixed \(tool) must be blocked")
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber", tool: "mcp__uber__\(tool)"), "Claude-prefixed \(tool) must be blocked")
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "uber_mcp", tool: tool), "normalized server uber_mcp must still block \(tool)")
            XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "uber", tool: tool)))
            XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(claudeTool: "mcp__uber__\(tool)", input: [:])))
            XCTAssertTrue(DuplexVoiceToolPolicy.excludedCopilotTools.contains("uber-\(tool)"), "Copilot must exclude uber-\(tool)")
            XCTAssertTrue(DuplexVoiceToolPolicy.disallowedClaudeTools.contains("mcp__uber__\(tool)"), "Claude must disallow mcp__uber__\(tool)")
        }

        XCTAssertTrue(BrowserPreview.serverNames.contains("uber"))
        XCTAssertTrue(BrowserPreview.isBrowserTool("uber-uber_eats_search"))
        XCTAssertTrue(BrowserPreview.isBrowserTool("mcp__uber__uber_eats_menu"))
        XCTAssertFalse(BrowserPreview.isBrowserTool("ubers-status"))
        XCTAssertFalse(BrowserPreview.isBrowserTool("uber_eats-search"))

        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("uber-uber_eats_search"), "Checking Uber Eats…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("mcp__uber__uber_eats_track_order"), "Checking Uber Eats…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("uber-uber_status"), "Checking Uber…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("mcp__uber__uber_rides_estimate"), "Checking Uber…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("kubernetes_pods"), "Looking that up…")
    }

    func testCantripVoiceModelOptionsPlannerToolPolicyAndBackendFailover() async throws {
        // 1. Voice front-end policy allows web lookups, read-only MCPs, safe music playback/adds,
        //    scoped memory/task reads, and strictly allowlisted read-only cantrip CLI commands —
        //    while blocking spend actions, destructive/external writes, arbitrary shell, and secret stores.
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .url, url: "https://example.com")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "homelab", tool: "ha_states")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "personal", tool: "calendar_events")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_now_playing")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_playback")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_save")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_add_tracks")))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_create_playlist")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_remove_tracks")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_dedupe_playlist")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_update_playlist")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_restore_playlist")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: "spotify_remove_from_library")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "bitwarden", tool: "get")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: .shell("ls")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: .write("/tmp/test.txt")))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .read, paths: ["/tmp/test.txt"])))

        let gateAllow = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "personal", tool: "calendar_events"),
            guardrail: .voiceFrontEnd, approval: .ask, label: "Cantrip Voice", workdir: "/tmp",
            policy: .starter
        )
        XCTAssertEqual(gateAllow, .allow(by: "Cantrip Voice"))
        XCTAssertTrue(gateAllow.explicitlyAllowed)

        let gateDeny = AgentPolicyGate.decide(
            .shell("echo hi"),
            guardrail: .voiceFrontEnd, approval: .automatic, label: "Cantrip Voice", workdir: "/tmp",
            policy: .starter
        )
        if case .deny(let reason, _) = gateDeny {
            XCTAssertTrue(reason.contains("Cantrip"))
            XCTAssertTrue(reason.contains("[[DELEGATE:"))
        } else {
            XCTFail("Expected voiceFrontEnd guardrail to deny shell commands")
        }

        // 2. Planner honors Cantrip backend + Model Tiers + explicit Cantrip model selections + usage limits.
        let settings = AppSettings.shared
        let savedBackend = settings.backend
        let savedFallback = settings.limitFallbackEntries
        let savedVoiceModel = settings.duplexVoiceModel
        let savedVoiceEffort = settings.duplexVoiceEffort
        let savedLocalURL = settings.localBaseURL
        let savedLocalModel = settings.localModel
        let savedAgyModels = settings.agyAvailableModels
        let savedTiers = settings.modelTiers
        defer {
            settings.backend = savedBackend
            settings.limitFallbackEntries = savedFallback
            settings.duplexVoiceModel = savedVoiceModel
            settings.duplexVoiceEffort = savedVoiceEffort
            settings.localBaseURL = savedLocalURL
            settings.localModel = savedLocalModel
            settings.agyAvailableModels = savedAgyModels
            settings.modelTiers = savedTiers
        }

        let tracker = BackendLimitTracker()
        settings.backend = .claudeCode
        settings.modelTiers = ModelTierMap()
        settings.agyAvailableModels = AppSettings.agyDefaultModels
        settings.limitFallbackEntries = [
            FallbackEntry(backend: BackendKind.antigravity.rawValue, model: "gemini-4-neon-high"),
            FallbackEntry(backend: BackendKind.codex.rawValue, model: "deep"),
        ]
        settings.localBaseURL = "http://127.0.0.1:8000/v1"
        settings.localModel = "gemma-4-e4b"

        // Default ("") resolves Fast tier on active Cantrip backend (Claude Code), then fast tier on backups!
        let defaultPlan = DuplexVoiceBrainPlanner.plan(
            modelSpec: "",
            settings: settings,
            tracker: tracker,
            checkAvailability: { $0 != .copilotRemote }
        )
        XCTAssertEqual(defaultPlan.first?.backend, .claudeCode)
        XCTAssertEqual(defaultPlan.first?.tier, .fast)
        XCTAssertEqual(defaultPlan.first?.model, "haiku")
        XCTAssertTrue(defaultPlan.contains(where: { $0.backend == .antigravity && $0.tier == .fast }))
        XCTAssertTrue(defaultPlan.contains(where: { $0.backend == .codex && $0.tier == .fast }))

        // Explicit Cantrip model options work across every backend without Copilot CLI.
        let agyPlan = DuplexVoiceBrainPlanner.plan(
            modelSpec: "antigravity:fast",
            settings: settings,
            tracker: tracker,
            checkAvailability: { $0 != .copilotRemote }
        )
        XCTAssertEqual(agyPlan.first?.backend, .antigravity)
        XCTAssertEqual(agyPlan.first?.model, "gemini-4-carbon-low")

        let localPlan = DuplexVoiceBrainPlanner.plan(
            modelSpec: "local",
            settings: settings,
            tracker: tracker,
            checkAvailability: { $0 != .copilotRemote }
        )
        XCTAssertEqual(localPlan.first?.backend, .localModel)
        XCTAssertEqual(localPlan.first?.model, "gemma-4-e4b")

        // When Claude Code is at its usage limit, planner automatically promotes Antigravity Fast ahead of it.
        tracker.markLimited(.claudeCode, model: "haiku", message: "rate_limit",
                            report: UsageLimitReport(code: "rate_limit", resetsAt: Date().addingTimeInterval(600)))
        let limitedPlan = DuplexVoiceBrainPlanner.plan(
            modelSpec: "",
            settings: settings,
            tracker: tracker,
            checkAvailability: { $0 != .copilotRemote }
        )
        XCTAssertEqual(limitedPlan.first?.backend, .antigravity)

        // Choices list exposes Cantrip tiers + non-Copilot backends cleanly.
        let choices = DuplexVoiceBrainPlanner.choices(settings: settings, tracker: tracker, checkAvailability: { $0 != .copilotRemote })
        XCTAssertTrue(choices.contains(where: { $0.id == "" && $0.label.contains("Fast tier") }))
        XCTAssertTrue(choices.contains(where: { $0.id == "claude:fast" }))
        XCTAssertTrue(choices.contains(where: { $0.id == "antigravity:fast" }))
        XCTAssertTrue(choices.contains(where: { $0.id == "codex:fast" }))
        XCTAssertTrue(choices.contains(where: { $0.id == "local" }))

        // 3. CantripDuplexVoiceBrain streams deltas, forwards tool results, handles barge-in interruptTurn(),
        //    and fails over automatically when the primary Cantrip backend reports a usage limit.
        final class FakeVoiceBackend: Backend, @unchecked Sendable {
            let mode: String
            var interrupted = false
            var sentPrompts: [String] = []
            init(mode: String) { self.mode = mode }
            func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
                sentPrompts.append(request.prompt)
                DispatchQueue.global().async {
                    if self.mode == "rate_limit" {
                        onEvent(.usageLimit(UsageLimitReport(code: "rate_limit", resetsAt: Date().addingTimeInterval(300))))
                        onEvent(.failure("Rate limited"))
                    } else if self.mode == "slow" {
                        Thread.sleep(forTimeInterval: 0.5)
                        onEvent(.textDelta("Late"))
                        onEvent(.done)
                    } else {
                        let act = ToolActivity(id: "t1", title: "Checking calendar", toolName: "personal-calendar_events",
                                               state: .running, input: nil, output: nil, fileChanges: [], terminalCommand: nil)
                        onEvent(.activity(act))
                        var doneAct = act
                        doneAct.state = .succeeded
                        doneAct.output = #"{"events":["Design Review 10am"]}"#
                        onEvent(.activity(doneAct))
                        onEvent(.textDelta("You have Design Review at 10 AM. "))
                        onEvent(.textDelta("[[DELEGATE: Prepare meeting notes]]"))
                        onEvent(.done)
                    }
                }
            }
            func cancel() {}
            func reset() {}
            func interruptTurn() -> Bool { interrupted = true; return true }
        }

        let createdOrder = XCTLockedBox<[BackendKind]>([])
        let secondBackendRef = XCTLockedBox<FakeVoiceBackend?>(nil)
        let failTracker = BackendLimitTracker()
        let brain = CantripDuplexVoiceBrain(
            targets: [
                DuplexVoiceBrainTarget(backend: .claudeCode, model: "haiku", effort: "low", tier: .fast,
                                       displayLabel: "Claude Code · haiku · low", shortLabel: "Claude · haiku"),
                DuplexVoiceBrainTarget(backend: .antigravity, model: "gemini-3.8-flash-medium", effort: "", tier: .fast,
                                       displayLabel: "Antigravity · Gemini 3.8 Flash (Medium)", shortLabel: "Antigravity · gemini-3.8-flash-medium"),
            ],
            workdir: "/tmp",
            delegationKind: "familiar",
            systemPrompt: "VOICE_SYSTEM_PROMPT",
            limitTracker: failTracker,
            backendBuilder: { target, _, _ in
                var list = createdOrder.get(); list.append(target.backend); createdOrder.set(list)
                if target.backend == .claudeCode {
                    return FakeVoiceBackend(mode: "rate_limit")
                }
                let fb = FakeVoiceBackend(mode: "ok")
                secondBackendRef.set(fb)
                return fb
            }
        )

        let events = XCTLockedBox<[DuplexVoiceBrainEvent]>([])
        let doneExp = expectation(description: "CantripDuplexVoiceBrain failover completed")
        brain.respond(utterance: "What is on my calendar?", epoch: 0) { ev in
            var list = events.get(); list.append(ev); events.set(list)
            if ev == .finished { doneExp.fulfill() }
        }
        await fulfillment(of: [doneExp], timeout: 5)

        XCTAssertEqual(createdOrder.get(), [.claudeCode, .antigravity])
        XCTAssertEqual(brain.modelLabel, "Antigravity · gemini-3.8-flash-medium")
        XCTAssertTrue(secondBackendRef.get()?.sentPrompts.first?.hasPrefix("VOICE_SYSTEM_PROMPT") == true,
                      "Antigravity receives voice system prompt on first turn")
        let evs = events.get()
        XCTAssertTrue(evs.contains(.toolActivity("Checking your calendar…")))
        XCTAssertTrue(evs.contains(where: { if case .toolResult(let name, let output) = $0 { return name == "personal-calendar_events" && output.contains("Design Review") } else { return false } }))
        XCTAssertTrue(evs.contains(.delta("You have Design Review at 10 AM. ")))

        // Barge-in calls interruptTurn() on the active backend.
        brain.abortCurrentTurn()
        XCTAssertEqual(secondBackendRef.get()?.interrupted, true)
        brain.stop()

        // 4. Verify /api/v1/voice/duplex/config persists brainModel and exposes resolvedBrain + brainChoices.
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedReadBrain = gateway.readBrainConfig
        let savedWriteBrain = gateway.writeBrainConfig
        var memEnabled = false
        var memURL = ""
        var memBrainModel = ""
        var memBrainEffort = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memURL) }
        gateway.writeConfig = { memEnabled = $0; memURL = $1 }
        gateway.readBrainConfig = { (memBrainModel, memBrainEffort) }
        gateway.writeBrainConfig = { memBrainModel = $0; memBrainEffort = $1 }
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.readBrainConfig = savedReadBrain
            gateway.writeBrainConfig = savedWriteBrain
        }

        let updated = try await gateway.updateConfiguration(enabled: false, workerURL: nil, brainModel: "antigravity:fast", brainEffort: "low")
        XCTAssertEqual(updated.brainModel, "antigravity:fast")
        XCTAssertEqual(updated.brainEffort, "low")
        XCTAssertTrue(updated.resolvedBrain?.contains("Antigravity") == true)
        XCTAssertFalse((updated.brainChoices ?? []).isEmpty)

        do {
            _ = try await gateway.updateConfiguration(enabled: nil, workerURL: nil, brainModel: "not-a-backend:foo")
            XCTFail("Expected invalid brainModel to throw ValidationError")
        } catch is DuplexVoiceURLPolicy.ValidationError {
            // expected
        }
    }

    func testExpandedFastVoiceToolsScopedReadsCantripCLIAndApprovalGuardrails() throws {
        // 1. Expanded MCP server allowlist & per-server read/safe-control vs write/spend boundaries.
        for server in ["homelab", "personal", "kiwi", "spotify", "uber", "seats_aero", "notion"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.allowedMCPServers.contains(server), "\(server) must be enabled")
            XCTAssertFalse(DuplexVoiceToolPolicy.defaultDisabledMCPServers.contains(server), "\(server) must not be disabled")
        }
        for blockedServer in ["bitwarden", "agent_chrome", "xcode", "supabase", "sentry", "n8n", "rea", "forms"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.allowedMCPServers.contains(blockedServer))
            XCTAssertTrue(DuplexVoiceToolPolicy.defaultDisabledMCPServers.contains(blockedServer))
        }

        // spotify: safe playback & reversible additions allowed; destructive mutations blocked.
        for safeSpotify in ["spotify_playback", "spotify_save", "spotify_add_tracks", "spotify_create_playlist", "spotify_now_playing", "spotify_search"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "spotify", tool: safeSpotify))
            XCTAssertNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: safeSpotify)))
            XCTAssertFalse(DuplexVoiceToolPolicy.excludedCopilotTools.contains("spotify-\(safeSpotify)"))
            XCTAssertFalse(DuplexVoiceToolPolicy.disallowedClaudeTools.contains("mcp__spotify__\(safeSpotify)"))
        }
        for destructiveSpotify in ["spotify_remove_tracks", "spotify_dedupe_playlist", "spotify_update_playlist", "spotify_restore_playlist", "spotify_remove_from_library"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "spotify", tool: destructiveSpotify))
            XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: CantripHomeActionRequest(kind: .mcp, server: "spotify", tool: destructiveSpotify)))
            XCTAssertTrue(DuplexVoiceToolPolicy.excludedCopilotTools.contains("spotify-\(destructiveSpotify)"))
            XCTAssertTrue(DuplexVoiceToolPolicy.disallowedClaudeTools.contains("mcp__spotify__\(destructiveSpotify)"))
        }

        // kiwi: search-flight allowed; feedback-to-devs blocked.
        XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "kiwi", tool: "search-flight"))
        XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "kiwi", tool: "feedback-to-devs"))
        XCTAssertTrue(DuplexVoiceToolPolicy.excludedCopilotTools.contains("kiwi-feedback-to-devs"))

        // seats_aero: read-only searches allowed; alert/settings writes & unknown write verbs fail closed.
        for readSeats in ["get_flights", "live_search", "find_deals", "search_hotels", "united_upgrade_space", "list_active_alerts", "search_airports"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "seats_aero", tool: readSeats), "\(readSeats) should be allowed")
        }
        for writeSeats in ["create_alert", "create_united_upgrade_alert", "delete_fare_class_alert", "expire_alert", "request_route", "set_pricing_option", "update_account_settings", "create_new_future_thing"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "seats_aero", tool: writeSeats), "\(writeSeats) must be blocked")
        }

        // notion: fail-closed read-only allowlist; API-post-search must pass AgentPolicyGate even with starter outbound-messages rule.
        for readNotion in ["API-post-search", "API-query-data-source", "API-retrieve-a-page", "API-retrieve-page-markdown", "API-get-block-children"] {
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "notion", tool: readNotion), "\(readNotion) should be allowed")
        }
        for writeNotion in ["API-post-page", "API-patch-page", "API-update-page-markdown", "API-delete-a-block", "API-create-a-comment", "API-move-page", "API-unknown-future-tool"] {
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedMCPTool(server: "notion", tool: writeNotion), "\(writeNotion) must be blocked")
        }
        let notionSearchGate = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "notion", tool: "API-post-search"),
            guardrail: .voiceFrontEnd, approval: .ask, label: "Cantrip Voice", workdir: "/tmp",
            policy: .starter
        )
        XCTAssertEqual(notionSearchGate, .allow(by: "Cantrip Voice"), "Read-only notion search must not trip outbound-messages 'post' verb match")

        // 2. Approval-gate non-bypass: any user `.ask` policy rule denies on fast voice instead of running silently.
        let customAskPolicy = AgentPolicyDocument(rules: AgentPolicyRule.starter + [
            AgentPolicyRule(id: "live-search-ask", effect: .ask, reason: "Confirm Pro quota use.",
                            mcp: ["seats_aero/live_search"], askEveryTime: true),
        ])
        let askDenied = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .mcp, server: "seats_aero", tool: "live_search"),
            guardrail: .voiceFrontEnd, approval: .automatic, label: "Cantrip Voice", workdir: "/tmp",
            policy: customAskPolicy
        )
        if case .deny(let reason, let by) = askDenied {
            XCTAssertTrue(reason.contains("approval") && reason.contains("[[DELEGATE:"))
            XCTAssertTrue(by.contains("live-search-ask"))
        } else {
            XCTFail("Expected .voiceFrontEnd to deny approval-gated rules instead of bypassing them: \(askDenied)")
        }

        // 3. Strictly allowlisted read-only `cantrip` CLI shell commands vs blocked commands & injection attempts.
        for allowedCmd in [
            "cantrip weather \"Portland, OR\"",
            "/Applications/Cantrip.app/Contents/MacOS/Cantrip weather Tokyo --json",
            "cantrip status",
            "cantrip status --json",
            "cantrip tab list",
            "cantrip tabs list --json",
            "cantrip tab read 12345678 --turns 5",
            "cantrip handoffs --days 3",
            "cantrip schedule list",
            "cantrip schedule list --json",
            "cantrip build-queue",
            "cantrip sim list --json",
            "cantrip mascot list",
            "cantrip muse status",
            "cantrip muse feeds",
        ] {
            XCTAssertTrue(DuplexVoiceToolPolicy.isAllowedVoiceShellCommand(allowedCmd), "Expected allowed: \(allowedCmd)")
            XCTAssertNil(DuplexVoiceToolPolicy.denial(for: .shell(allowedCmd)), "Expected no denial: \(allowedCmd)")
        }

        for deniedCmd in [
            "ls",
            "cat /etc/passwd",
            "curl https://example.com",
            "git status",
            "cantrip weather SF; id",
            "cantrip weather SF && whoami",
            "cantrip weather $(whoami)",
            "cantrip weather `id`",
            "cantrip weather $HOME",
            "cantrip weather SF > /tmp/out.txt",
            "cantrip tab list | cat",
            "cantrip tab ask 12345678 \"do work\"",
            "cantrip handoffs fork 12345678",
            "cantrip schedule add --at +1h --title x -- hi",
            "cantrip schedule cancel 12345678",
            "cantrip secret get foo",
            "cantrip config set backend codex",
            "cantrip daemon stop",
            "cantrip sim acquire --device iPhone",
            "cantrip mascot delete test",
            "cantrip muse send hello",
            "cantrip pair",
            "cantrip weather SF\nid",
        ] {
            XCTAssertFalse(DuplexVoiceToolPolicy.isAllowedVoiceShellCommand(deniedCmd), "Must block shell command: \(deniedCmd)")
            XCTAssertNotNil(DuplexVoiceToolPolicy.denial(for: .shell(deniedCmd)), "Must deny shell command: \(deniedCmd)")
        }

        // 4. Scoped read-only file access: allows files strictly inside memory vault + tasks file;
        //    blocks traversal, symlinks escaping the vault, arbitrary paths, and all reads under `.voiceFrontEndPrivate`.
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-read-scope-\(UUID().uuidString)", isDirectory: true)
        let vaultDir = tmpRoot.appendingPathComponent("Vault", isDirectory: true)
        let sessionsDir = vaultDir.appendingPathComponent("sessions", isDirectory: true)
        let secretDir = tmpRoot.appendingPathComponent("Secrets", isDirectory: true)
        let tasksFile = tmpRoot.appendingPathComponent("tasks.json")
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let noteFile = vaultDir.appendingPathComponent("travel.md")
        let sessionFile = sessionsDir.appendingPathComponent("2026-12-05.md")
        let secretFile = secretDir.appendingPathComponent("token.env")
        let symlinkEscape = vaultDir.appendingPathComponent("escape.md")
        try "# Travel\nPacking checklist.\n".write(to: noteFile, atomically: true, encoding: .utf8)
        try "## 10:00\nChecked flight.\n".write(to: sessionFile, atomically: true, encoding: .utf8)
        try "TOKEN=secret\n".write(to: secretFile, atomically: true, encoding: .utf8)
        try "[]".write(to: tasksFile, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: secretFile)

        let roots = DuplexVoiceToolPolicy.ReadRoots(directories: [vaultDir.path], files: [tasksFile.path])
        XCTAssertNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: [noteFile.path]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: ["sessions/2026-12-05.md"]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        XCTAssertNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: [tasksFile.path]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        // Empty paths (e.g. bare glob) allowed ONLY when workdir itself is inside vaultDir.
        XCTAssertNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: []),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: []),
            workdir: tmpRoot.path, allowedReadRoots: roots
        ))
        // Reject out-of-vault, traversal, and symlink escape!
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: [secretFile.path]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: ["../Secrets/token.env"]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        XCTAssertNotNil(DuplexVoiceToolPolicy.denial(
            for: CantripHomeActionRequest(kind: .read, paths: [symlinkEscape.path]),
            workdir: vaultDir.path, allowedReadRoots: roots
        ))
        // Private guardrail denies all file reads even inside vaultDir.
        let privateRead = AgentPolicyGate.decide(
            CantripHomeActionRequest(kind: .read, paths: [noteFile.path]),
            guardrail: .voiceFrontEndPrivate, approval: .automatic, label: "Cantrip Voice", workdir: vaultDir.path,
            policy: .starter
        )
        if case .deny = privateRead {} else {
            XCTFail("Expected .voiceFrontEndPrivate to deny all local file reads")
        }

        // 5. Workdir scoping, Copilot deferred tool loading, and expanded prompt guidance.
        XCTAssertEqual(
            CantripDuplexVoiceBrain.voiceWorkdir(memoryVaultPath: vaultDir.path),
            DuplexVoiceToolPolicy.canonicalPath(vaultDir.path)
        )
        let sandboxDir = CantripDuplexVoiceBrain.voiceWorkdir(memoryVaultPath: nil)
        XCTAssertNotEqual(sandboxDir, FileManager.default.homeDirectoryForCurrentUser.path)
        XCTAssertTrue(sandboxDir.contains("voice-sandbox"))

        let target = DuplexVoiceBrainTarget(
            backend: .copilot, model: "claude-haiku-5.5", effort: "low", tier: .fast,
            displayLabel: "Copilot · claude-haiku-5.5 · low", shortLabel: "Copilot · haiku-5.5"
        )
        let copilot = try XCTUnwrap(
            CantripDuplexVoiceBrain.defaultBackendBuilder(
                target: target, systemPrompt: "Test", workdir: vaultDir.path, allowMemoryReads: true
            ) as? CopilotBackend
        )
        XCTAssertEqual(copilot.guardrail, .voiceFrontEnd)
        XCTAssertFalse(copilot.toolSearchDisabled)
        XCTAssertEqual(copilot.toolDeferThreshold, DuplexVoiceToolPolicy.copilotToolDeferThreshold)
        XCTAssertFalse((copilot.excludedTools ?? []).contains("view"))
        XCTAssertFalse((copilot.excludedTools ?? []).contains("bash"))
        XCTAssertTrue((copilot.excludedTools ?? []).contains("uber-uber_rides_request"))
        XCTAssertTrue((copilot.excludedTools ?? []).contains("uber-uber_eats_place_order"))
        XCTAssertTrue((copilot.excludedTools ?? []).contains("spotify-spotify_remove_tracks"))
        XCTAssertFalse((copilot.excludedTools ?? []).contains("spotify-spotify_playback"))

        let privateCopilot = try XCTUnwrap(
            CantripDuplexVoiceBrain.defaultBackendBuilder(
                target: target, systemPrompt: "Test", workdir: sandboxDir, allowMemoryReads: false
            ) as? CopilotBackend
        )
        XCTAssertEqual(privateCopilot.guardrail, .voiceFrontEndPrivate)
        XCTAssertTrue((privateCopilot.excludedTools ?? []).contains("view"))

        let notesIndex = try XCTUnwrap(MemoryStore.notesIndexSnapshot(path: vaultDir.path))
        XCTAssertTrue(notesIndex.contains("travel.md"))
        let prompt = CantripDuplexVoiceBrain.buildSystemPrompt(
            seed: DuplexVoiceBrainSeed(
                delegationKind: "familiar",
                coreMemory: "USER.md:\nPrefers aisle seats.",
                memoryVaultPath: vaultDir.path,
                notesIndex: notesIndex,
                tasksSummary: "- Morning Briefing (Daily 8:00 AM; last: succeeded)"
            )
        )
        XCTAssertTrue(prompt.contains("USE THESE YOURSELF FIRST"))
        XCTAssertTrue(prompt.contains("spotify_playback"))
        XCTAssertTrue(prompt.contains("seats_aero"))
        XCTAssertTrue(prompt.contains("notion"))
        XCTAssertTrue(prompt.contains("cantrip weather"))
        XCTAssertTrue(prompt.contains("cantrip tab list"))
        XCTAssertTrue(prompt.contains("travel.md"))
        XCTAssertTrue(prompt.contains("Morning Briefing"))
        XCTAssertTrue(prompt.lowercased().contains("placing uber eats orders"))
        XCTAssertTrue(prompt.lowercased().contains("booking uber rides"))

        // Friendly tool labels for newly added tools.
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("seats_aero-get_flights"), "Checking award flights…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("notion-API-post-search").lowercased(), "checking notion…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("spotify-spotify_playback").lowercased(), "updating spotify…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("view"), "Checking your notes…")
        XCTAssertEqual(CantripDuplexVoiceBrain.friendlyToolLabel("bash"), "Checking Cantrip…")
        XCTAssertEqual(DuplexVoiceRelaySession.spokenToolAck(for: "Checking your calendar…"), "Let me check your calendar.")
        XCTAssertEqual(DuplexVoiceRelaySession.spokenToolAck(for: "Checking your smart home…"), "Let me check your smart home.")
        XCTAssertEqual(DuplexVoiceRelaySession.spokenToolAck(for: "Looking that up…"), "One sec, let me take a look.")
        XCTAssertTrue(prompt.contains("NEVER leave the user in long silence"))
        XCTAssertTrue(prompt.contains("IMPORTANT LATENCY RULE"))
    }

    func testSlowToolAndThinkingEmitImmediateSpokenHoldAckWithoutPollutingHistory() async throws {
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedBrain = gateway.brainFactory
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedMemoryConfig = gateway.readMemoryConfig
        let savedTiming = gateway.holdAckTiming
        XCTAssertGreaterThanOrEqual(savedTiming.thinkingDelay, 6.0, "Default thinking delay must stay >= 6s so short replies skip filler")
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        gateway.locationLabelProvider = { nil }
        gateway.readMemoryConfig = { (false, "") }
        gateway.holdAckTiming = .init(specificToolDelay: 0.04, genericToolDelay: 0.08, thinkingDelay: 0.12)
        defer {
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.brainFactory = savedBrain
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedMemoryConfig
            gateway.holdAckTiming = savedTiming
        }

        final class TimedVoiceMockBrain: DuplexVoiceBrain, @unchecked Sendable {
            var modelLabel: String { "Copilot · timed-mock" }
            func warmUp() {}
            func respond(utterance: String, epoch: Int, onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
                let current = utterance.components(separatedBy: "\nUser says: ").last ?? utterance
                if current.contains("SLOW_TOOL") {
                    DispatchQueue.global().async {
                        onEvent(.toolActivity("Checking your calendar…"))
                        Thread.sleep(forTimeInterval: 0.22)
                        onEvent(.delta("Your drive home is about twenty minutes."))
                        onEvent(.finished)
                    }
                } else if current.contains("SLOW_THINK") {
                    DispatchQueue.global().async {
                        Thread.sleep(forTimeInterval: 0.30)
                        onEvent(.delta("Everything looks clear on your schedule."))
                        onEvent(.finished)
                    }
                } else {
                    DispatchQueue.global().async {
                        onEvent(.delta("Hi there, ready when you are."))
                        onEvent(.finished)
                    }
                }
            }
            func summarizeDelegation(prompt: String, ok: Bool, spoken: String, summary: String, epoch: Int,
                                     onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
                onEvent(.delta(spoken)); onEvent(.finished)
            }
            func abortCurrentTurn() {}
            func stop() {}
        }

        let mockWorker = XCTLocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }
        _ = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")
        gateway.brainFactory = { _ in TimedVoiceMockBrain() }

        let manager = SessionManager()
        let token = "hold-ack-duplex-token-12345678901234"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(120))

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let ws = URLSession(configuration: .ephemeral).webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        try await ws.send(.string(#"{"type":"session.start","sessionId":"hold-ack-1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar Watch full-duplex voice assistant"}"#))
        _ = try await receiveTextEvent(ws, matching: "session.ready")

        func ttsSpeaks() -> [(text: String, final: Bool)] {
            mockWorker.receivedMessages().compactMap { raw in
                guard let data = raw.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      (obj["type"] as? String) == "tts.speak",
                      let text = obj["text"] as? String else { return nil }
                return (text: text, final: (obj["final"] as? Bool) ?? false)
            }
        }

        func waitForTTSSpeaks(
            dropFirst skip: Int = 0,
            timeout: TimeInterval = 2.0,
            matching predicate: ([(text: String, final: Bool)]) -> Bool
        ) async -> [(text: String, final: Bool)] {
            let deadline = Date().addingTimeInterval(timeout)
            var slice = Array(ttsSpeaks().dropFirst(skip))
            while !predicate(slice) && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(10))
                slice = Array(ttsSpeaks().dropFirst(skip))
            }
            return slice
        }

        // 1. Slow tool turn: speaks "Let me check your calendar." (final: false) before the final answer,
        //    and keeps the transient hold phrase out of the final assistant transcript.
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"SLOW_TOOL how long to get home?","epoch":0}"#))
        let slowToolTranscript = try await receiveAssistantFinalText(ws, containing: "twenty minutes")
        XCTAssertFalse(slowToolTranscript.contains("Let me check your calendar"), "Hold ack must not pollute final transcript")
        let afterTool = await waitForTTSSpeaks { list in
            list.contains(where: { $0.text.contains("twenty minutes") && $0.final })
        }
        let toolAckIdx = try XCTUnwrap(afterTool.firstIndex(where: { $0.text == "Let me check your calendar." && !$0.final }))
        let toolAnsIdx = try XCTUnwrap(afterTool.firstIndex(where: { $0.text.contains("twenty minutes") && $0.final }))
        XCTAssertLessThan(toolAckIdx, toolAnsIdx, "Spoken tool ack must precede the real answer")

        // 2. Slow silent thinking (no tool event): speaks "One sec, let me take a look." before answer.
        let countBeforeThink = afterTool.count
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"SLOW_THINK check my afternoon","epoch":0}"#))
        _ = try await receiveAssistantFinalText(ws, containing: "clear on your schedule")
        let thinkSpeaks = await waitForTTSSpeaks(dropFirst: countBeforeThink) { list in
            list.contains(where: { $0.text.contains("clear on your schedule") && $0.final })
        }
        XCTAssertTrue(thinkSpeaks.contains(where: { $0.text == "One sec, let me take a look." && !$0.final }))

        // 3. Fast direct reply: cancels pending hold-ack timer and speaks ONLY the real answer.
        let countBeforeFast = ttsSpeaks().count
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"Hello there","epoch":0}"#))
        _ = try await receiveAssistantFinalText(ws, containing: "ready when you are")
        _ = await waitForTTSSpeaks(dropFirst: countBeforeFast) { list in
            list.contains(where: { $0.text.contains("ready when you are") && $0.final })
        }
        try await Task.sleep(for: .milliseconds(160))
        let fastSpeaks = Array(ttsSpeaks().dropFirst(countBeforeFast))
        XCTAssertEqual(fastSpeaks.map(\.text), ["Hi there, ready when you are."])

        try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
    }

    func testSubsequentWatchWeatherTurnsPushFreshSurfacesViaTagToolAndRepeatFallback() async throws {
        WatchSurfaceStore.shared.resetForTests()
        await WeatherCardResolver.shared.setSources(
            WeatherCardResolver.Sources(
                geocode: { _ in .init(coordinate: .init(latitude: 45.52, longitude: -122.68)) },
                forecast: { _, _ in
                    WeatherForecast(
                        timeZone: "America/Los_Angeles",
                        current: .init(temperature: 56, feelsLike: 52, code: 0, isDay: true, precipitationChance: 0),
                        hours: [],
                        days: [.init(date: "2026-12-06", high: 56, low: 40, code: 0, precipitationChance: 0)],
                        fetchedAt: Date(timeIntervalSince1970: 1_796_594_000)
                    )
                }
            )
        )
        let gateway = DuplexVoiceGateway.shared
        let savedRead = gateway.readConfig
        let savedWrite = gateway.writeConfig
        let savedBrain = gateway.brainFactory
        let savedSessionProvider = gateway.sessionProvider
        let savedLocationProvider = gateway.locationLabelProvider
        let savedMemoryConfig = gateway.readMemoryConfig
        var memEnabled = false
        var memWorkerURL = ""
        gateway.resetForTests()
        gateway.readConfig = { (memEnabled, memWorkerURL) }
        gateway.writeConfig = { memEnabled = $0; memWorkerURL = $1 }
        gateway.locationLabelProvider = { "Portland, OR" }
        gateway.readMemoryConfig = { (false, "") }
        defer {
            WatchSurfaceStore.shared.resetForTests()
            gateway.resetForTests()
            gateway.readConfig = savedRead
            gateway.writeConfig = savedWrite
            gateway.brainFactory = savedBrain
            gateway.sessionProvider = savedSessionProvider
            gateway.locationLabelProvider = savedLocationProvider
            gateway.readMemoryConfig = savedMemoryConfig
            Task { await WeatherCardResolver.shared.setSources(nil) }
        }

        final class WeatherRepeatMockBrain: DuplexVoiceBrain, @unchecked Sendable {
            private let lock = NSLock()
            private var turn = 0
            var modelLabel: String { "Copilot · weather-mock" }
            func warmUp() {}
            func respond(utterance: String, epoch: Int, onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
                let currentTurn = lock.withLock { () -> Int in turn += 1; return turn }
                DispatchQueue.global().async {
                    switch currentTurn {
                    case 1:
                        // Turn 1: explicit [[WATCH_WEATHER: ...]] tag.
                        onEvent(.delta("It is 56 degrees and clear in Portland. [[WATCH_WEATHER: Portland, OR]]"))
                        onEvent(.finished)
                    case 2:
                        // Turn 2: ran `cantrip weather` tool but forgot [[WATCH_WEATHER: ...]].
                        onEvent(.toolResult(
                            name: "bash",
                            output: "Weather for Portland, OR (Your Apple Watch's location), from Open-Meteo, updated 2:08 PM PST:\nNow: 56°F, clear"
                        ))
                        onEvent(.delta("It is still 56 degrees and clear in Portland."))
                        onEvent(.finished)
                    default:
                        // Turn 3: answered repeat weather question from session context with neither tool nor tag.
                        onEvent(.delta("It's 56 degrees in Portland right now with a high of 56 and a low of 40."))
                        onEvent(.finished)
                    }
                }
            }
            func summarizeDelegation(prompt: String, ok: Bool, spoken: String, summary: String, epoch: Int,
                                     onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void) {
                onEvent(.delta(spoken)); onEvent(.finished)
            }
            func abortCurrentTurn() {}
            func stop() {}
        }

        let mockWorker = XCTLocalMockSpeechIOWorker()
        let mockPort = try await mockWorker.start()
        defer { mockWorker.stop() }
        _ = try await gateway.updateConfiguration(enabled: true, workerURL: "http://127.0.0.1:\(mockPort)")
        gateway.brainFactory = { _ in WeatherRepeatMockBrain() }

        let manager = SessionManager()
        let token = "watch-weather-repeat-token-1234567890"
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let gatewayPort = try pickFreePort()
        server.start(port: gatewayPort, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(120))

        var wsReq = URLRequest(url: URL(string: "ws://127.0.0.1:\(gatewayPort)/api/v1/voice/duplex")!)
        wsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let ws = URLSession(configuration: .ephemeral).webSocketTask(with: wsReq)
        ws.resume()
        defer { ws.cancel(with: .normalClosure, reason: nil) }

        try await ws.send(.string(#"{"type":"session.start","sessionId":"weather-repeat-1","codec":"pcm16","sampleRate":24000,"channels":1,"frameMs":20,"systemHint":"Familiar Watch full-duplex voice assistant"}"#))
        _ = try await receiveTextEvent(ws, matching: "session.ready")

        func receiveWatchWeatherSurface() async throws -> (id: String, updatedAt: String) {
            for _ in 0..<40 {
                let event = try await receiveTextEvent(ws, matching: "watch.surface")
                if let surface = event["surface"] as? [String: Any],
                   (surface["kind"] as? String) == "weather",
                   let id = surface["id"] as? String,
                   let updatedAt = surface["updatedAt"] as? String {
                    return (id, updatedAt)
                }
            }
            XCTFail("Timed out waiting for weather watch.surface event")
            return ("", "")
        }

        // Ask 1 (tag)
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"Can you show me the weather for today?","epoch":0}"#))
        let w1 = try await receiveWatchWeatherSurface()
        XCTAssertEqual(w1.id, "weather-portland,-or")

        // Ask 2 (tool output fallback without tag)
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"Can you show me the weather today?","epoch":0}"#))
        let w2 = try await receiveWatchWeatherSurface()
        XCTAssertEqual(w2.id, w1.id)
        XCTAssertGreaterThan(w2.updatedAt, w1.updatedAt, "Cached repeat weather must publish with strictly newer updatedAt")

        // Ask 3 (repeat reply fallback without tool or tag)
        try await ws.send(.string(#"{"type":"test.emit_stt","text":"Can you show me the weather today?","epoch":0}"#))
        let w3 = try await receiveWatchWeatherSurface()
        XCTAssertEqual(w3.id, w1.id)
        XCTAssertGreaterThan(w3.updatedAt, w2.updatedAt, "Repeat reply fallback must publish with strictly newer updatedAt")

        try await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
    }

    func testXCTestHostIsolatesCacheLogsAndLiveFamiliarJournal() throws {
        XCTAssertTrue(CantripPaths.isXCTestHost, "swift test must detect xctest host isolation")
        let liveUserHome: String = {
            if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
                return URL(fileURLWithPath: String(cString: dir)).standardizedFileURL.path
            }
            return FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        }()
        let realCachePrefix = liveUserHome + "/.cache/Cantrip"
        let realLogsPrefix = liveUserHome + "/Library/Logs"
        let realAppSupportPrefix = liveUserHome + "/Library/Application Support/Cantrip"

        XCTAssertNotNil(CantripPaths.xctestHomeDirectory, "swift test must always allocate a PID-isolated scratch home")
        XCTAssertFalse(
            CantripPaths.cache.standardizedFileURL.path.hasPrefix(realCachePrefix),
            "CantripPaths.cache must never point to the live user cache during swift test: \(CantripPaths.cache.path)"
        )
        XCTAssertFalse(
            RunJournal.defaultDirectory.standardizedFileURL.path.hasPrefix(realCachePrefix),
            "RunJournal must never open live session journals during swift test: \(RunJournal.defaultDirectory.path)"
        )
        XCTAssertFalse(
            SessionManager.chatsDir.standardizedFileURL.path.hasPrefix(realCachePrefix),
            "SessionManager.chatsDir must stay isolated under swift test: \(SessionManager.chatsDir.path)"
        )
        XCTAssertFalse(
            HomeSuggestions.shared.fileURL.standardizedFileURL.path.hasPrefix(realCachePrefix),
            "HomeSuggestions must stay isolated under swift test: \(HomeSuggestions.shared.fileURL.path)"
        )
        XCTAssertFalse(
            UpcomingStore.standard.url.standardizedFileURL.path.hasPrefix(realCachePrefix),
            "UpcomingStore must stay isolated under swift test: \(UpcomingStore.standard.url.path)"
        )
        XCTAssertFalse(
            Log.fileURL.standardizedFileURL.path.hasPrefix(realLogsPrefix),
            "Log.fileURL must stay isolated under swift test: \(Log.fileURL.path)"
        )
        XCTAssertFalse(
            MascotLibrary.defaultRootDirectory.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "MascotLibrary must stay isolated under swift test: \(MascotLibrary.defaultRootDirectory.path)"
        )
        XCTAssertFalse(
            PrivateMascot.directory.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "PrivateMascot must stay isolated under swift test: \(PrivateMascot.directory.path)"
        )
        XCTAssertFalse(
            AgentPolicyStore.defaultURL.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "AgentPolicyStore.defaultURL must never read live policy.json during swift test: \(AgentPolicyStore.defaultURL.path)"
        )
        XCTAssertFalse(
            AgentPolicyStore.shared.url.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "AgentPolicyStore.shared must never read live policy.json during swift test: \(AgentPolicyStore.shared.url.path)"
        )
        XCTAssertFalse(
            CantripHooksStore.defaultAppSupportDir.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "CantripHooksStore must stay isolated under swift test: \(CantripHooksStore.defaultAppSupportDir.path)"
        )
        XCTAssertFalse(
            CodeModeShapes.shared.file.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "CodeModeShapes must stay isolated under swift test: \(CodeModeShapes.shared.file.path)"
        )
        XCTAssertFalse(
            CodeModeRecipes.folder.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "CodeModeRecipes must stay isolated under swift test: \(CodeModeRecipes.folder.path)"
        )
        XCTAssertFalse(
            MemorySearchIndex.defaultURL.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "MemorySearchIndex must stay isolated under swift test: \(MemorySearchIndex.defaultURL.path)"
        )
        XCTAssertFalse(
            SkillsLibrary().folder.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "SkillsLibrary must stay isolated under swift test: \(SkillsLibrary().folder.path)"
        )
        XCTAssertFalse(
            FolderInstructions().folder.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "FolderInstructions must stay isolated under swift test: \(FolderInstructions().folder.path)"
        )
        XCTAssertFalse(
            AgentPolicyFiles.current.backups.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "AgentPolicyFiles.current must stay isolated under swift test: \(AgentPolicyFiles.current.home)"
        )
        XCTAssertFalse(
            AgentPolicySetup.files.backups.standardizedFileURL.path.hasPrefix(realAppSupportPrefix),
            "AgentPolicySetup.files must stay isolated under swift test: \(AgentPolicySetup.files.home)"
        )
        XCTAssertTrue(CantripPaths.defaults !== UserDefaults.standard, "xctest must use an isolated UserDefaults suite")
    }

    // MARK: - Helpers

    private func receiveTextEvent(_ ws: URLSessionWebSocketTask, matching type: String) async throws -> [String: Any] {
        for _ in 0..<20 {
            let msg = try await ws.receive()
            if case .string(let text) = msg,
               let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               obj["type"] as? String == type {
                return obj
            }
        }
        XCTFail("Did not receive expected event \(type)")
        return [:]
    }

    private func receiveAssistantFinalText(_ ws: URLSessionWebSocketTask, containing needle: String) async throws -> String {
        for _ in 0..<30 {
            let msg = try await ws.receive()
            if case .string(let text) = msg,
               let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
               obj["type"] as? String == "transcript.delta",
               obj["role"] as? String == "assistant",
               obj["final"] as? Bool == true,
               let body = obj["text"] as? String,
               body.contains(needle) {
                return body
            }
        }
        XCTFail("Did not receive assistant transcript containing '\(needle)'")
        return ""
    }

    private func receiveBinary(_ ws: URLSessionWebSocketTask) async throws -> Data {
        for _ in 0..<20 {
            let msg = try await ws.receive()
            if case .data(let data) = msg { return data }
        }
        XCTFail("Did not receive binary audio frame")
        return Data()
    }

    static func freePort() throws -> Int { try DuplexVoiceHostXCTests().pickFreePort() }

    /// Below 49152: macOS gives the ports from there on to outgoing connections, so any program could take
    /// one between this check and the server's start.
    private func pickFreePort() throws -> Int {
        for _ in 0..<100 {
            let port = UInt16.random(in: 20_000..<49_152)
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            defer { Darwin.close(sock) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if bound == 0 { return Int(port) }
        }
        throw POSIXError(.EADDRINUSE)
    }
}

private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

private final class XCTLocalMockDuplexWorker: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "cantrip.xctest.mock-duplex-worker")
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
            let gate = OneShotGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard gate.claim() else { return }
                    cont.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let err):
                    guard gate.claim() else { return }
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

private final class XCTLockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
}

private final class XCTMemoryLoggingMockBrain: DuplexVoiceBrain, @unchecked Sendable {
    var modelLabel: String { "Copilot · mock-memory" }
    private let aborted = XCTLockedBox<Bool>(false)

    func warmUp() {}

    func respond(
        utterance: String,
        epoch: Int,
        onEvent: @escaping @Sendable (DuplexVoiceBrainEvent) -> Void
    ) {
        aborted.set(false)
        let current = utterance.components(separatedBy: "\nUser says: ").last ?? utterance
        DispatchQueue.global().async { [aborted] in
            if current.contains("DELEGATE_MEMORY") {
                onEvent(.delta("On it, I'm having Copilot save that to your memory now. [[DELEGATE: Update USER.md with window seat preference]]"))
                onEvent(.finished)
            } else if current.contains("SLOW_BARGE_IN") {
                onEvent(.delta("Once upon a time there was a very long story "))
                Thread.sleep(forTimeInterval: 0.4)
                if !aborted.get() {
                    onEvent(.delta("that finished cleanly."))
                    onEvent(.finished)
                }
            } else if current.contains("schedule tomorrow") {
                onEvent(.delta("You have a design review at 10 AM tomorrow."))
                onEvent(.finished)
            } else {
                onEvent(.delta("Got it."))
                onEvent(.finished)
            }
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
            onEvent(.delta(summary.isEmpty ? spoken : summary))
            onEvent(.finished)
        }
    }

    func abortCurrentTurn() {
        aborted.set(true)
    }

    func stop() {}
}

final class XCTLocalMockSpeechIOWorker: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "cantrip.xctest.mock-speech-io-worker")
    private var sockets: [NWConnection] = []
    private let receivedLock = NSLock()
    private var _received: [String] = []

    func receivedMessages() -> [String] {
        receivedLock.lock(); defer { receivedLock.unlock() }; return _received
    }

    func start() async throws -> Int {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        return try await withCheckedThrowingContinuation { cont in
            let gate = OneShotGate()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    guard gate.claim() else { return }
                    cont.resume(returning: Int(listener.port?.rawValue ?? 0))
                case .failed(let err):
                    guard gate.claim() else { return }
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
        if let raw = String(data: payload, encoding: .utf8) {
            receivedLock.lock(); _received.append(raw); receivedLock.unlock()
        }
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
