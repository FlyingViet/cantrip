import AVFoundation
import Foundation
import XCTest
@testable import Cantrip

/// Times real voice turns: recorded questions into the gateway, the real speech worker, the real model and
/// tools, and back. Opt-in, because it needs the Studio to itself:
///   CANTRIP_VOICE_BENCH=out.jsonl CANTRIP_VOICE_BENCH_WORKER=https://… CANTRIP_MCP_REGISTRY=… swift test --filter VoiceTurnBench
/// Uses only what the gateway had before displays, so the same file measures an older revision.
final class VoiceTurnBenchXCTests: XCTestCase {
    private struct Ask { let key: String; let words: String }
    private static let asks = [
        Ask(key: "recipe", words: "Give me a recipe for garlic butter pasta."),
        Ask(key: "weather", words: "What's the weather in Seattle today?"),
        Ask(key: "timer", words: "Start a ten minute timer."),
        Ask(key: "fact", words: "How many ounces are in a pound?"),
        Ask(key: "uber", words: "Find Thai food on uber eats."),
    ]

    /// Sends the microphone in real time, 20 ms at a time, quiet noise between questions.
    private final class Microphone: @unchecked Sendable {
        private let lock = NSLock()
        private var queued: [Data] = []
        private var lastVoiced = 0
        private var spokenAt: Date?
        private var stopped = false

        func ask(_ frames: [Data], lastVoiced index: Int) {
            lock.withLock { queued = frames; lastVoiced = index; spokenAt = nil }
        }
        /// When the last voiced frame left.
        var endOfSpeech: Date? { lock.withLock { spokenAt } }
        func stop() { lock.withLock { stopped = true } }

        func run(on ws: URLSessionWebSocketTask) async {
            let clock = ContinuousClock()
            var next = clock.now
            var sequence: UInt32 = 0
            while !lock.withLock({ stopped }) {
                let (frame, ends) = lock.withLock { () -> (Data, Bool) in
                    guard !queued.isEmpty else { return (Self.noise(), false) }
                    let frame = queued.removeFirst()
                    lastVoiced -= 1
                    return (frame, lastVoiced == -1)
                }
                sequence &+= 1
                let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: sequence, payload: frame)
                guard (try? await ws.send(.data(packet.encode()))) != nil else { return }
                if ends { lock.withLock { spokenAt = Date() } }
                next += .milliseconds(20)
                try? await clock.sleep(until: next)
            }
        }

        static func noise() -> Data {
            var data = Data(capacity: 960)
            for _ in 0..<480 { withUnsafeBytes(of: Int16.random(in: -8...8).littleEndian) { data.append(contentsOf: $0) } }
            return data
        }
    }

    private final class Events: @unchecked Sendable {
        struct Event { let at: Date; let json: [String: Any]? }
        private let lock = NSLock()
        private var all: [Event] = []
        private(set) var isClosed = false
        func since(_ start: Int) -> [Event] { lock.withLock { Array(all.dropFirst(start)) } }
        var count: Int { lock.withLock { all.count } }
        func read(_ ws: URLSessionWebSocketTask) async {
            while let message = try? await ws.receive() {
                let now = Date()
                let json: [String: Any]? = if case .string(let text) = message {
                    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
                } else { nil }
                lock.withLock { all.append(Event(at: now, json: json)) }
            }
            lock.withLock { isClosed = true }
        }
    }

    /// `say` at 24 kHz mono as 20 ms frames, and the last frame with speech in it.
    private static func recording(_ words: String) throws -> (frames: [Data], lastVoiced: Int) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("voice-bench-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", file.path, "--data-format=LEI16@24000", words]
        try say.run()
        say.waitUntilExit()
        let audio = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)))
        try audio.read(into: buffer)
        let samples = Array(UnsafeBufferPointer(start: try XCTUnwrap(buffer.int16ChannelData)[0], count: Int(buffer.frameLength)))
        var frames: [Data] = []
        var lastVoiced = 0
        for start in stride(from: 0, to: samples.count, by: 480) {
            var chunk = Array(samples[start..<min(start + 480, samples.count)])
            if chunk.contains(where: { abs(Int($0)) > 500 }) { lastVoiced = frames.count }
            chunk += Array(repeating: 0, count: 480 - chunk.count)
            frames.append(chunk.withUnsafeBufferPointer { Data(buffer: $0) })
        }
        return (frames, lastVoiced)
    }

    /// The deeper lookup an old session hands off: a full model with the same read-only voice tools.
    @MainActor
    private static func lookUp(_ request: DuplexHomeDelegationBridge.Request, backends: inout [ClaudeCodeBackend]) async
        -> DuplexHomeDelegationBridge.ResultPayload {
        let claude = ClaudeCodeBackend(persistKey: "voice-bench.\(UUID().uuidString)", persistsSession: false)
        claude.tabID = UUID()
        claude.modelOverride = "opus"
        claude.guardrail = .voiceFrontEndPrivate
        claude.disallowedTools = DuplexVoiceToolPolicy.disallowedClaudeTools(allowMemoryReads: false)
        claude.strictMCPConfig = true
        claude.excludedMcpServers = DuplexVoiceToolPolicy.excludedMCPServers(from: MCPRegistry.load())
        backends.append(claude)
        let reply: String = await withCheckedContinuation { done in
            var text = ""
            var isDone = false
            claude.send(BackendRequest(prompt: request.prompt, userMessage: request.prompt, previousTurns: []),
                        workdir: CantripDuplexVoiceBrain.voiceWorkdir(memoryVaultPath: nil)) { event in
                switch event {
                case .textDelta(let delta): text += delta
                case .done, .failure: if !isDone { isDone = true; done.resume(returning: text) }
                default: break
                }
            }
        }
        claude.cancel()
        return .init(callID: request.callID, ok: !reply.isEmpty, spoken: VoiceSpeech.spokenText(reply, limit: 800),
                     summary: String(reply.prefix(1_200)), error: nil)
    }

    @MainActor
    func testTimeRealVoiceTurns() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let output = environment["CANTRIP_VOICE_BENCH"], let worker = environment["CANTRIP_VOICE_BENCH_WORKER"] else {
            throw XCTSkip("Opt-in: set CANTRIP_VOICE_BENCH and CANTRIP_VOICE_BENCH_WORKER")
        }
        let only = environment["CANTRIP_VOICE_BENCH_ASKS"]?.split(separator: ",").map(String.init)
        let asks = Self.asks.filter { only?.contains($0.key) ?? true }
        let sessions = Int(environment["CANTRIP_VOICE_BENCH_SESSIONS"] ?? "") ?? 3
        let showsDisplays = environment["CANTRIP_VOICE_BENCH_DISPLAYS"] == "1"
        let recordings = try Dictionary(uniqueKeysWithValues: asks.map { ($0.key, try Self.recording($0.words)) })

        let gateway = DuplexVoiceGateway.shared
        gateway.resetForTests()
        gateway.readConfig = { (true, worker) }
        gateway.writeConfig = { _, _ in }
        gateway.locationLabelProvider = { nil }
        gateway.readMemoryConfig = { (environment["CANTRIP_VOICE_BENCH_MEMORY"] != nil, environment["CANTRIP_VOICE_BENCH_MEMORY"] ?? "") }
        AppSettings.shared.duplexVoiceModel = "claude:fast"
        var backends: [ClaudeCodeBackend] = []
        gateway.delegationExecutor = { request, _ in await Self.lookUp(request, backends: &backends) }
        defer { backends.forEach { $0.cancel() } }
        // Newer revisions reach the food tools through Cantrip's relay, which only serves the real host.
        (NSClassFromString("VoiceBenchFood") as? NSObject.Type)?.perform(NSSelectorFromString("install"))
        let server = RemoteControlServer(manager: SessionManager())
        server.advertisesLANService = false
        let port = 20_000 + Int.random(in: 0..<20_000)
        let token = "voice-bench-\(UUID().uuidString)"
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop(); gateway.resetForTests() }
        try await Task.sleep(for: .milliseconds(200))

        FileManager.default.createFile(atPath: output, contents: nil)
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: output))
        for session in 0..<sessions {
            var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/v1/voice/duplex")!)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let ws = URLSession(configuration: .ephemeral).webSocketTask(with: request)
            ws.maximumMessageSize = 4 << 20
            ws.resume()
            let events = Events()
            let microphone = Microphone()
            var start: [String: Any] = ["type": "session.start", "sessionId": "bench-\(session)", "codec": "pcm16", "sampleRate": 24_000,
                                        "channels": 1, "frameMs": 20, "systemHint": "Familiar personal voice assistant"]
            if showsDisplays { start["displays"] = 1 }
            try await ws.send(.string(String(decoding: JSONSerialization.data(withJSONObject: start), as: UTF8.self)))
            let reading = Task.detached { await events.read(ws) }
            func waitFor(_ seconds: Double, from: Int, _ done: ([Events.Event]) -> Bool) async -> Bool {
                let end = Date().addingTimeInterval(seconds)
                while Date() < end, !events.isClosed {
                    if done(events.since(from)) { return true }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return false
            }
            let isReady = await waitFor(20, from: 0) { $0.contains { $0.json?["type"] as? String == "session.ready" } }
            XCTAssertTrue(isReady, "No session.ready from the worker")
            guard isReady else { break }
            let sending = Task.detached { await microphone.run(on: ws) }
            try await Task.sleep(for: .milliseconds(1_000))

            var epoch = 0
            for index in asks.indices {
                let ask = asks[(index + session) % asks.count]
                let from = events.count
                let audio = recordings[ask.key]!
                microphone.ask(audio.frames, lastVoiced: audio.lastVoiced)
                let isSaid = await waitFor(15, from: from) { _ in microphone.endOfSpeech != nil }
                guard isSaid, let ended = microphone.endOfSpeech else { XCTFail("\(ask.key) wasn't sent"); continue }
                func isFinal(_ event: Events.Event) -> Bool {
                    event.json?["type"] as? String == "transcript.delta" && event.json?["role"] as? String == "assistant"
                        && event.json?["final"] as? Bool == true
                }
                func display(_ event: Events.Event) -> [String: Any]? { event.json?["display"] as? [String: Any] }
                func isWhole(_ event: Events.Event) -> Bool { display(event)?["complete"] as? Bool == true }
                var isDelegated = false
                // The answer: a whole display when there is one, otherwise the final text (after a handoff, the one that follows its result).
                func answer(_ seen: [Events.Event]) -> Events.Event? {
                    isDelegated = seen.contains { $0.json?["type"] as? String == "delegate.progress" }
                    let after = isDelegated ? seen.firstIndex { $0.json?["type"] as? String == "delegate.result" } : 0
                    guard let after else { return nil }
                    return seen[after...].first(where: isFinal)
                }
                let isAnswered = await waitFor(ask.key == "uber" ? 150 : 45, from: from) { seen in
                    guard let final = answer(seen) else { return false }
                    // Food says it is looking at once; its answer is the list that follows.
                    if ask.key == "uber", showsDisplays, !seen.contains(where: isWhole) { return false }
                    // A handoff's request can follow the acknowledgement by a moment.
                    return Date().timeIntervalSince(final.at) > 1.2 && seen.contains { $0.json == nil }
                }
                let seen = events.since(from)
                func ms(_ event: Events.Event?) -> Any { event.map { Int($0.at.timeIntervalSince(ended) * 1_000) } ?? NSNull() }
                let line: [String: Any] = [
                    "ask": ask.key, "session": session, "turn": index, "answered": isAnswered, "delegated": isDelegated,
                    "transcript": ms(seen.first { $0.json?["role"] as? String == "user" && $0.json?["final"] as? Bool == true }),
                    "firstAudio": ms(seen.first { $0.json == nil }),
                    "firstText": ms(seen.first { $0.json?["role"] as? String == "assistant" }),
                    "answerText": ms(answer(seen)),
                    "displayFrame": ms(seen.first { display($0) != nil }),
                    "displayFilled": ms(seen.first { (display($0)?["blocks"] as? [Any])?.isEmpty == false }),
                    "displayWhole": ms(seen.first(where: isWhole)),
                    "heard": seen.last { $0.json?["role"] as? String == "user" }?.json?["text"] as? String ?? "",
                    "reply": String((answer(seen)?.json?["text"] as? String ?? "").prefix(160)),
                ]
                file.write(try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) + Data("\n".utf8))
                // Cut the answer short: only its start is timed.
                epoch = max(epoch, seen.compactMap { $0.json?["epoch"] as? Int }.max() ?? 0) + 1
                try await ws.send(.string("{\"type\":\"barge_in\",\"epoch\":\(epoch)}"))
                try await Task.sleep(for: .milliseconds(1_200))
            }
            microphone.stop()
            sending.cancel()
            try? await ws.send(.string(#"{"type":"session.stop","reason":"done"}"#))
            ws.cancel(with: .normalClosure, reason: nil)
            reading.cancel()
        }
        try file.close()
    }
}
