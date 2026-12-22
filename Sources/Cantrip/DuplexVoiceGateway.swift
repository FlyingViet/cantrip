import Foundation
import Network

// Cantrip Mac Host Full-Duplex Voice Gateway (Option 2):
// - Enforces strictly local / private-network-only Studio MLX worker URLs (never cloud voice APIs).
// - Probes worker `/health` and exposes `/api/v1/voice/duplex/status` + `/config`.
// - Upgrades `/api/v1/voice/duplex` to a bidirectional RFC 6455 WebSocket relay between paired
//   iOS/Familiar clients and the pluggable Studio MLX duplex worker (MiniCPM-o 4.5 MLX or Moshi MLX).
// - Runs an async Cantrip Home delegation bridge so `delegate.request` events execute tools/tasks
//   in Cantrip Home without blocking live audio frames, streaming `delegate.progress` and
//   `delegate.result` back to both the Studio worker and the iOS client.

// MARK: - Binary Audio Frame Header (v1)

struct DuplexVoiceAudioPacket: Equatable, Sendable {
    static let headerBytes = 8
    static let version: UInt8 = 1

    enum Codec: UInt8, Equatable, Sendable {
        case pcm16 = 1
        case opus = 2
    }

    var codec: Codec
    var sampleRate: Int
    var sequence: UInt32
    var payload: Data

    func encode() -> Data {
        var out = Data(capacity: Self.headerBytes + payload.count)
        out.append(Self.version)
        out.append(codec.rawValue)
        var srDiv100 = UInt16(min(max(sampleRate / 100, 80), 480)).bigEndian
        withUnsafeBytes(of: &srDiv100) { out.append(contentsOf: $0) }
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func decode(_ data: Data) -> Self? {
        guard data.count >= headerBytes else { return nil }
        let base = data.startIndex
        guard data[base] == version,
              let codec = Codec(rawValue: data[base + 1]) else { return nil }
        let srDiv100 = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let seq = (UInt32(data[base + 4]) << 24)
            | (UInt32(data[base + 5]) << 16)
            | (UInt32(data[base + 6]) << 8)
            | UInt32(data[base + 7])
        return Self(
            codec: codec,
            sampleRate: Int(srDiv100) * 100,
            sequence: seq,
            payload: Data(data[(base + headerBytes)...])
        )
    }
}

// MARK: - Status & Health Probe

struct DuplexVoiceCapabilities: Codable, Equatable, Sendable {
    var codecs: [String] = ["pcm16"]
    var sampleRates: [Int] = [24_000]
    var fullDuplex: Bool = true
    var bargeIn: Bool = true
    var toolDelegation: Bool = true
    var speechIO: Bool? = nil
}

struct DuplexWorkerHealthResponse: Decodable, Equatable, Sendable {
    var ok: Bool
    var protocolVersion: Int?
    var model: String?
    var capabilities: DuplexVoiceCapabilities?
}

struct DuplexVoiceStatus: Codable, Equatable, Sendable {
    var enabled: Bool
    var configured: Bool
    var reachable: Bool
    var fallbackToOnDevice: Bool
    var workerURL: String?
    var model: String?
    var protocolVersion: Int
    var capabilities: DuplexVoiceCapabilities?
    var latencyMs: Int?
    var reason: String?
    var activeSessions: Int
    var checkedAt: String
    /// Configured Cantrip model option (`AppSettings.duplexVoiceModel`, "" = Fast tier).
    var brainModel: String? = nil
    /// Configured effort override (`AppSettings.duplexVoiceEffort`, "" = tier/model default).
    var brainEffort: String? = nil
    /// Resolved active Cantrip backend/model/effort label (e.g. "Claude Code · haiku · low").
    var resolvedBrain: String? = nil
    /// Available Cantrip model options for Settings pickers (tiers + installed backends/models).
    var brainChoices: [DuplexVoiceModelChoice]? = nil
}

// MARK: - Async Cantrip Home Delegation Bridge

/// Dispatches `delegate.request` events emitted by the duplex voice worker into Cantrip Home
/// asynchronously without blocking live audio frames, streaming `delegate.progress` and
/// `delegate.result` back to both the worker and the connected iOS client.
@MainActor
final class DuplexHomeDelegationBridge {
    static let maximumConcurrentDelegations = 3
    static let maximumPromptLength = 4_000

    struct Request: Sendable {
        let callID: String
        let prompt: String
        let kind: String
        let clientLocation: RemoteClientLocation?

        init(callID: String, prompt: String, kind: String, clientLocation: RemoteClientLocation? = nil) {
            self.callID = callID
            self.prompt = prompt
            self.kind = kind
            self.clientLocation = clientLocation
        }
    }

    struct ResultPayload: Equatable, Sendable {
        let callID: String
        let ok: Bool
        let spoken: String
        let summary: String
        let error: String?
    }

    typealias Executor = @MainActor (
        _ request: Request,
        _ onProgress: @escaping @MainActor (String, String) -> Void
    ) async -> ResultPayload

    private var inFlight: [String: Task<Void, Never>] = [:]
    private let executor: Executor

    init(executor: Executor? = nil) {
        self.executor = executor ?? Self.defaultHomeExecutor
    }

    func handle(
        _ request: Request,
        emit: @escaping @Sendable ([String: Any]) -> Void
    ) {
        let trimmedCallID = request.callID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCallID.isEmpty, !trimmedPrompt.isEmpty, trimmedPrompt.count <= Self.maximumPromptLength else {
            emit([
                "type": "delegate.result",
                "callId": trimmedCallID,
                "ok": false,
                "spoken": "I couldn't send that request to Home.",
                "summary": "",
                "error": "Invalid delegation request.",
            ])
            return
        }
        guard inFlight[trimmedCallID] == nil else { return }
        guard inFlight.count < Self.maximumConcurrentDelegations else {
            emit([
                "type": "delegate.result",
                "callId": trimmedCallID,
                "ok": false,
                "spoken": "Home is already handling a few tasks right now. Try again in a moment.",
                "summary": "",
                "error": "Too many concurrent delegations.",
            ])
            return
        }

        let targetDisplay: String
        switch request.kind {
        case "watch": targetDisplay = "Watch Voice"
        case "familiar": targetDisplay = "Familiar"
        default: targetDisplay = "Cantrip Home"
        }

        emit([
            "type": "delegate.progress",
            "callId": trimmedCallID,
            "status": "queued",
            "detail": "Sent to \(targetDisplay)…",
        ])

        let normalized = Request(
            callID: trimmedCallID,
            prompt: trimmedPrompt,
            kind: request.kind,
            clientLocation: request.clientLocation
        )
        let exec = executor
        inFlight[trimmedCallID] = Task { @MainActor [weak self] in
            defer { self?.inFlight.removeValue(forKey: trimmedCallID) }
            let result = await exec(normalized) { status, detail in
                emit([
                    "type": "delegate.progress",
                    "callId": trimmedCallID,
                    "status": status,
                    "detail": detail,
                ])
            }
            guard !Task.isCancelled else { return }
            var payload: [String: Any] = [
                "type": "delegate.result",
                "callId": result.callID,
                "ok": result.ok,
                "spoken": result.spoken,
                "summary": result.summary,
            ]
            if let error = result.error { payload["error"] = error }
            emit(payload)
        }
    }

    func cancelAll() {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
    }

    /// Runs the prompt through Cantrip Home, Familiar, or the dedicated Watch Voice tab via
    /// `VoiceTurns` without blocking audio.
    static func defaultHomeExecutor(
        _ request: Request,
        _ onProgress: @escaping @MainActor (String, String) -> Void
    ) async -> ResultPayload {
        let targetName: String
        switch request.kind {
        case "watch": targetName = "Watch Voice"
        case "familiar": targetName = "Familiar"
        default: targetName = "Cantrip Home"
        }
        let turns = VoiceTurns()
        turns.home = {
            if let provided = DuplexVoiceGateway.shared.sessionProvider?(request.kind) {
                return provided
            }
            return request.kind == "home" ? VoiceTurns.shared.home() : nil
        }
        let turn: VoiceTurn
        do {
            let namedLocation = await request.clientLocation?.named()
            turn = try turns.start(request.prompt, client: RemoteClientMessage(location: namedLocation))
        } catch {
            return ResultPayload(
                callID: request.callID,
                ok: false,
                spoken: error.localizedDescription,
                summary: "",
                error: error.localizedDescription
            )
        }
        onProgress("thinking", "Working in \(targetName)…")
        var lastStatus = turn.status
        var lastReplyLength = 0
        let deadline = Date().addingTimeInterval(min(VoiceTurns.replyLimit, 180))
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(350))
            guard let current = turns.refresh(turn.id) else {
                return ResultPayload(
                    callID: request.callID,
                    ok: false,
                    spoken: "The \(targetName) request was lost.",
                    summary: "",
                    error: "Voice turn disappeared."
                )
            }
            if current.status == .done {
                let spoken = VoiceSpeech.spokenText(current.reply, limit: 800)
                return ResultPayload(
                    callID: request.callID,
                    ok: true,
                    spoken: spoken.isEmpty ? "Done." : spoken,
                    summary: String(current.reply.prefix(1_200)),
                    error: nil
                )
            }
            if current.status == .failed {
                let err = current.error ?? "\(targetName) couldn't complete that request."
                return ResultPayload(
                    callID: request.callID,
                    ok: false,
                    spoken: err,
                    summary: "",
                    error: err
                )
            }
            if current.status != lastStatus || current.reply.count > lastReplyLength + 80 {
                lastStatus = current.status
                lastReplyLength = current.reply.count
                let snippet = current.reply.trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = snippet.isEmpty ? "Working in \(targetName)…" : String(snippet.suffix(120))
                onProgress(current.status.rawValue, detail)
            }
        }
        return ResultPayload(
            callID: request.callID,
            ok: false,
            spoken: "\(targetName) is still working on that—I'll leave the full reply in your chat.",
            summary: "",
            error: "Timed out waiting for \(targetName)."
        )
    }
}

// MARK: - Bidirectional WebSocket Relay Session

/// Bridges one paired client `NWConnection` (upgraded from `/api/v1/voice/duplex`) to the
/// configured local/Tailscale Studio MLX duplex worker (`/v1/duplex`), intercepting
/// `delegate.request` events for async Cantrip Home execution and `barge_in` epochs.
///
/// When the Studio worker advertises `speechIO: true` (Silero VAD + Parakeet STT + Kokoro TTS),
/// this session activates Dual-Brain Streaming Voice orchestration:
///   Studio STT (`stt.partial`/`stt.final`) -> Cantrip Voice Brain (`CantripDuplexVoiceBrain`,
///   using Cantrip's configured model options & backends)
///   -> Sentence-streamed Studio Kokoro TTS (`tts.speak`) + Async Cantrip Home task handoff.
final class DuplexVoiceRelaySession: @unchecked Sendable {
    private struct PendingDelegationAnnouncement {
        let prompt: String
        let ok: Bool
        let spoken: String
        let summary: String
    }

    let id = UUID()
    private let clientSocket: NWConnection
    private let workerURL: URL
    private let queue = DispatchQueue(label: "com.brian.cantrip.duplex-relay")
    private let urlSession: URLSession
    private let onClosed: (UUID) -> Void
    private let delegationExecutor: DuplexHomeDelegationBridge.Executor?
    private let brainFactory: (@MainActor (_ seed: DuplexVoiceBrainSeed) -> any DuplexVoiceBrain)?

    private var parser = WebSocketFrameParser(requireMasked: true)
    private var upstreamTask: URLSessionWebSocketTask?
    private var upstreamReceiveTask: Task<Void, Never>?
    private var keepaliveTimer: DispatchSourceTimer?
    private var closed = false
    private var currentEpoch: Int = 0
    private var bridge: DuplexHomeDelegationBridge?
    private var clientAudioFrames: Int = 0
    private var upstreamAudioFrames: Int = 0
    private var clientAudioBytes: Int = 0
    private var upstreamAudioBytes: Int = 0

    // Dual-Brain Speech I/O orchestration state (queue-isolated)
    struct HoldAckTiming: Equatable, Sendable {
        var specificToolDelay: TimeInterval = 0.90
        var genericToolDelay: TimeInterval = 1.40
        var thinkingDelay: TimeInterval = 6.5

        static let `default` = HoldAckTiming()
    }

    static func spokenToolAck(for label: String) -> String {
        switch label.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "Checking Uber Eats…": return "One sec, checking Uber Eats."
        case "Checking Uber…": return "One sec, checking Uber."
        case "Checking your calendar…": return "Let me check your calendar."
        case "Checking email…": return "Let me check your email."
        case "Checking messages…": return "Let me check your messages."
        case "Checking your contacts…": return "Let me check your contacts."
        case "Checking finances…": return "Let me check your finances."
        case "Checking your smart home…": return "Let me check your smart home."
        case "Checking Spotify…": return "Let me check Spotify."
        case "Updating Spotify…": return "On it, updating Spotify."
        case "Checking flights…": return "Let me check flights."
        case "Checking award flights…": return "Let me check award flights."
        case "Checking Notion…": return "Let me check Notion."
        case "Checking your notes…": return "Let me check your notes."
        case "Checking Cantrip…": return "Let me check Cantrip."
        case "Searching the web…": return "Let me take a quick look."
        case "Searching documents…": return "Let me check your documents."
        default: return "One sec, let me take a look."
        }
    }

    private let isWatchClient: Bool
    private let watchDeviceID: String?
    private let watchName: String?
    private let haLocationForwarder: HomeAssistantLocationForwarder
    private let holdAckTiming: HoldAckTiming
    private var speechIOMode = false
    private var delegationKind: String
    private var clientLocation: RemoteClientLocation?
    private var lastSeededClientLocation: RemoteClientLocation?
    private var targetFreshStartCount = 0
    /// The city or address the user said, else the phone's location: every client's call has it.
    private let whereabouts = VoiceWhereabouts()
    private var seededPriorTurns: [DuplexVoiceTurn] = []
    private var sessionTurns: [DuplexVoiceTurn] = []
    private var brain: (any DuplexVoiceBrain)?
    private var brainBusy = false
    private var userSpeaking = false
    private var assistantSpeaking = false
    private var activeTurnToken: UUID?
    private var activeTurnUserUtterance: String?
    private var activeTurnIsDelegationAnnouncement = false
    private var activeTurnDidDelegate = false
    private var activeTurnSpokeAck = false
    private var activeTurnDispatchedWatchWeather = false
    private var lastWatchWeatherPlace: String?
    private var activeTurnAckWorkItem: DispatchWorkItem?
    private var activeTurnParser: DuplexVoiceStreamParser
    private var activeTurnTTSSeq = 0
    private var activeTurnToolOutputs: [(name: String, output: String)] = []
    private var activeToolBannerID: String?
    private var delegationPrompts: [String: String] = [:]
    private var pendingAnnouncements: [PendingDelegationAnnouncement] = []
    private var watchSurfaceSubscriptionID: UUID?
    /// What the client has on screen; nil for a client that doesn't draw displays (Watch, Cantrip Agent, older apps).
    private var displays: VoiceDisplaySession?
    private var pendingHostWords: [String] = []
    /// The latest restaurant or menu look-up (an older one's answer is dropped), and cart changes in order.
    private var foodLookup: UUID?
    private var foodQueue: [VoiceFoodCall] = []
    private var isChangingCart = false
    private var timing = VoiceTurnTiming()

    private var defaultDelegationTarget: DuplexVoiceStreamParser.Delegation.Target {
        delegationKind == "watch" ? .watch : .cantrip
    }

    init(
        clientSocket: NWConnection,
        workerURL: URL,
        urlSession: URLSession,
        isWatchClient: Bool = false,
        watchDeviceID: String? = nil,
        watchName: String? = nil,
        haLocationForwarder: HomeAssistantLocationForwarder = .shared,
        holdAckTiming: HoldAckTiming = .default,
        delegationExecutor: DuplexHomeDelegationBridge.Executor? = nil,
        brainFactory: (@MainActor (_ seed: DuplexVoiceBrainSeed) -> any DuplexVoiceBrain)? = nil,
        onClosed: @escaping (UUID) -> Void
    ) {
        self.clientSocket = clientSocket
        self.workerURL = workerURL
        self.urlSession = urlSession
        self.isWatchClient = isWatchClient
        self.watchDeviceID = watchDeviceID
        self.watchName = watchName
        self.haLocationForwarder = haLocationForwarder
        self.holdAckTiming = holdAckTiming
        self.delegationKind = isWatchClient ? "watch" : "home"
        self.activeTurnParser = DuplexVoiceStreamParser(defaultDelegationTarget: isWatchClient ? .watch : .cantrip)
        self.delegationExecutor = delegationExecutor
        self.brainFactory = brainFactory
        self.onClosed = onClosed
    }

    func start(handshakeResponse: Data) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.bridge = DuplexHomeDelegationBridge(executor: self.delegationExecutor)
            let subID = WatchSurfaceStore.shared.subscribe { [weak self] event in
                self?.forwardWatchSurfaceEvent(event)
            }
            self.queue.async { [weak self] in
                guard let self else { return }
                if self.closed {
                    Task { @MainActor in WatchSurfaceStore.shared.unsubscribe(subID) }
                } else {
                    self.watchSurfaceSubscriptionID = subID
                }
            }
        }
        queue.async { [self] in
            self.clientSocket.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.close(code: 1006, reason: "client failed") }
                if case .cancelled = state { self?.close(code: 1000, reason: "client closed") }
            }
            self.clientSocket.send(content: handshakeResponse, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard !self.closed else { return }
                    if let error {
                        Log.write("duplex-voice: handshake send failed: \(error.localizedDescription)")
                        self.closeOnQueue(code: 1011, reason: "handshake error")
                        return
                    }
                    self.connectUpstream()
                    self.receiveFromClient()
                }
            })
        }
    }

    private func connectUpstream() {
        var request = URLRequest(url: workerURL)
        request.timeoutInterval = 15
        let task = urlSession.webSocketTask(with: request)
        upstreamTask = task
        task.resume()
        upstreamReceiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
        startKeepaliveTimerLocked()
    }

    private func startKeepaliveTimerLocked() {
        keepaliveTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.sendToClient(WebSocketFrame(opcode: .ping, payload: Data()))
            self.upstreamTask?.sendPing { _ in }
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func receiveFromClient() {
        clientSocket.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.closed else { return }
                if let data, !data.isEmpty {
                    do {
                        let frames = try self.parser.append(data)
                        for frame in frames {
                            self.handleClientFrame(frame)
                            if self.closed { return }
                        }
                    } catch {
                        Log.write("duplex-voice: client frame error: \(error.localizedDescription)")
                        self.sendClientJSON([
                            "type": "session.error",
                            "code": "frame_error",
                            "message": error.localizedDescription,
                            "recoverable": false,
                        ])
                        self.closeOnQueue(code: 1002, reason: "protocol error")
                        return
                    }
                }
                if isComplete || error != nil {
                    self.closeOnQueue(code: 1000, reason: "client disconnected")
                    return
                }
                if !self.closed {
                    self.receiveFromClient()
                }
            }
        }
    }

    private func handleClientFrame(_ frame: WebSocketFrame) {
        switch frame.opcode {
        case .binary:
            clientAudioFrames += 1
            clientAudioBytes += frame.payload.count
            // Stream binary PCM/Opus audio frames directly to Studio worker without main-actor hops.
            upstreamTask?.send(.data(frame.payload)) { [weak self] error in
                if let error {
                    self?.queue.async {
                        self?.handleUpstreamFailure("Studio worker audio send failed: \(error.localizedDescription)")
                    }
                }
            }
        case .text:
            guard let text = String(data: frame.payload, encoding: .utf8) else { return }
            var outboundText = text
            if let obj = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
               let type = obj["type"] as? String {
                if type == "session.start" {
                    let hint = (obj["systemHint"] as? String) ?? ""
                    if isWatchClient || hint.localizedCaseInsensitiveContains("watch") {
                        delegationKind = "watch"
                    } else if hint.localizedCaseInsensitiveContains("familiar") {
                        delegationKind = "familiar"
                    } else {
                        delegationKind = "home"
                    }
                    if delegationKind != "watch", (obj["displays"] as? Int ?? 0) > 0 {
                        displays = VoiceDisplaySession()
                        displays?.food.whereabouts = whereabouts
                        loadSpacesLocked()
                    }
                    activeTurnParser = DuplexVoiceStreamParser(defaultDelegationTarget: defaultDelegationTarget)
                    if obj.keys.contains("location") {
                        updateClientLocationLocked(raw: obj["location"])
                        var stripped = obj
                        stripped.removeValue(forKey: "location")
                        if let cleanedData = try? JSONSerialization.data(withJSONObject: stripped),
                           let cleanedText = String(data: cleanedData, encoding: .utf8) {
                            outboundText = cleanedText
                        }
                    }
                } else if type == "client.location" {
                    updateClientLocationLocked(raw: obj["location"])
                    return
                } else if type == "barge_in" {
                    let nextEpoch = (obj["epoch"] as? Int) ?? (currentEpoch + 1)
                    currentEpoch = max(currentEpoch + 1, nextEpoch)
                    if speechIOMode {
                        abortBrainTurnLocked()
                        assistantSpeaking = false
                    }
                } else if type == "session.stop" {
                    upstreamTask?.send(.string(text)) { _ in }
                    closeOnQueue(code: 1000, reason: "session stopped")
                    return
                } else if type == "ping" {
                    sendClientJSON(["type": "pong", "ts": obj["ts"] ?? Int(Date().timeIntervalSince1970)])
                } else if type == "audio.telemetry" {
                    let event = (obj["event"] as? String) ?? "info"
                    let strategy = (obj["strategy"] as? String) ?? "-"
                    let detail = (obj["detail"] as? String) ?? ""
                    Log.write("duplex-voice: client telemetry [\(id.uuidString.prefix(8))] event=\(event) strategy=\(strategy) \(detail)")
                    return
                } else if displays != nil, handleDisplayEventLocked(type, obj) {
                    return
                }
            }
            upstreamTask?.send(.string(outboundText)) { [weak self] error in
                if let error {
                    self?.queue.async {
                        self?.handleUpstreamFailure("Studio worker control send failed: \(error.localizedDescription)")
                    }
                }
            }
        case .ping:
            sendToClient(WebSocketFrame(opcode: .pong, payload: frame.payload))
        case .pong:
            break
        case .close:
            closeOnQueue(code: 1000, reason: "client close")
        case .continuation:
            break
        }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .data(let data):
                    queue.async { [weak self] in
                        guard let self, !self.closed else { return }
                        self.upstreamAudioFrames += 1
                        if self.activeTurnTTSSeq > 0 { self.timing.mark(.firstAudio) }
                        self.upstreamAudioBytes += data.count
                        self.sendToClient(WebSocketFrame(opcode: .binary, payload: data))
                    }
                case .string(let text):
                    queue.async { [weak self] in
                        self?.handleWorkerTextLocked(text)
                    }
                @unknown default:
                    break
                }
            } catch {
                queue.async { [weak self] in
                    self?.handleUpstreamFailure("Studio duplex worker disconnected: \(error.localizedDescription)")
                }
                return
            }
        }
    }

    private func handleWorkerTextLocked(_ text: String) {
        guard !closed else { return }
        let data = Data(text.utf8)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            sendToClient(WebSocketFrame(opcode: .text, payload: data))
            return
        }

        if type == "session.ready", (obj["speechIO"] as? Bool) == true {
            speechIOMode = true
            let kind = delegationKind
            let factory = brainFactory
            let initialLocation = clientLocation
            let showsDisplays = displays != nil
            var readyPayload = obj
            Task { @MainActor [weak self] in
                guard let self else { return }
                let namedLocation = await initialLocation?.named()
                let seedAndFreshStarts = DuplexVoiceGateway.shared.buildBrainSeed(
                    for: kind,
                    clientLocation: namedLocation
                )
                var seed = seedAndFreshStarts.seed
                seed.showsDisplays = showsDisplays
                if showsDisplays { Self.prefetchForecast(at: namedLocation) }
                let freshStarts = seedAndFreshStarts.freshStartCount
                let created: any DuplexVoiceBrain = factory?(seed) ?? CantripDuplexVoiceBrain.makeDefault(seed: seed)
                created.warmUp()
                readyPayload["model"] = created.modelLabel
                self.queue.async { [weak self] in
                    guard let self, !self.closed else { return }
                    if let namedLocation, self.clientLocation == initialLocation {
                        self.clientLocation = namedLocation
                    }
                    self.lastSeededClientLocation = namedLocation
                    self.targetFreshStartCount = freshStarts
                    self.seededPriorTurns = seed.priorTurns
                    self.whereabouts.hear(earlier: seed.priorTurns)
                    self.brain = created
                    self.sendClientJSON(readyPayload)
                    self.pushInitialWatchSurfacesLocked()
                    Log.write("duplex-voice: Dual-Brain Speech I/O active [\(self.id.uuidString.prefix(8))] model=\(created.modelLabel) target=\(kind) seededTurns=\(seed.priorTurns.count) coreMemoryChars=\(seed.coreMemory?.count ?? 0) clientLocation=\(namedLocation != nil)")
                }
            }
            return
        }

        if type == "session.ready" {
            sendToClient(WebSocketFrame(opcode: .text, payload: data))
            pushInitialWatchSurfacesLocked()
            return
        }

        if speechIOMode {
            switch type {
            case "stt.speech_start":
                userSpeaking = true
                return
            case "stt.partial":
                if let partial = obj["text"] as? String, !partial.isEmpty {
                    sendClientJSON([
                        "type": "transcript.delta",
                        "role": "user",
                        "text": partial,
                        "final": false,
                    ])
                    // The forecast is fetched while the question is still being asked.
                    if displays != nil, partial.localizedCaseInsensitiveContains("weather")
                        || partial.localizedCaseInsensitiveContains("forecast") {
                        let place = clientLocation
                        Task { @MainActor in Self.prefetchForecast(at: place) }
                    }
                }
                return
            case "stt.final":
                userSpeaking = false
                let msgEpoch = (obj["epoch"] as? Int) ?? currentEpoch
                guard msgEpoch >= currentEpoch,
                      let utterance = obj["text"] as? String,
                      !utterance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return
                }
                sendClientJSON([
                    "type": "transcript.delta",
                    "role": "user",
                    "text": utterance,
                    "final": true,
                ])
                sendClientJSON([
                    "type": "assistant.state",
                    "state": "thinking",
                    "epoch": currentEpoch,
                ])
                logTimingLocked()
                timing = VoiceTurnTiming(final: obj)
                startUtteranceTurnLocked(utterance, epoch: currentEpoch)
                return
            case "barge_in":
                // Studio VAD detected user interrupting playback.
                let nextEpoch = max(currentEpoch + 1, (obj["epoch"] as? Int) ?? (currentEpoch + 1))
                currentEpoch = nextEpoch
                abortBrainTurnLocked()
                assistantSpeaking = false
                sendClientJSON([
                    "type": "assistant.state",
                    "state": "listening",
                    "epoch": currentEpoch,
                ])
                return
            case "tts.done":
                assistantSpeaking = false
                logTimingLocked()
                maybeAnnouncePendingDelegationLocked()
                return
            case "assistant.state":
                if let state = obj["state"] as? String {
                    assistantSpeaking = (state == "speaking")
                }
                sendToClient(WebSocketFrame(opcode: .text, payload: data))
                return
            default:
                break
            }
        }

        if type == "delegate.request",
           let callID = obj["callId"] as? String,
           let prompt = obj["prompt"] as? String {
            let kind = (obj["kind"] as? String) ?? delegationKind
            sendToClient(WebSocketFrame(opcode: .text, payload: data))
            launchDelegationLocked(callID: callID, prompt: prompt, kind: kind)
            return
        }

        sendToClient(WebSocketFrame(opcode: .text, payload: data))
    }

    // MARK: - Dual-Brain Turn & Delegation Orchestration (queue-isolated)

    private func recordTurnLocked(_ turn: DuplexVoiceTurn) {
        let user = turn.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let assistant = turn.assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty || !assistant.isEmpty else { return }
        let clipped = DuplexVoiceTurn(
            user: DuplexVoiceConversationContext.clip(turn.source == .voice ? whereabouts.remembered(user) : user, to: 260),
            assistant: DuplexVoiceConversationContext.clip(assistant, to: 420),
            source: turn.source,
            timestamp: turn.timestamp
        )
        sessionTurns.append(clipped)
        if sessionTurns.count > DuplexVoiceHistoryStore.maximumTurnsPerTarget {
            sessionTurns = Array(sessionTurns.suffix(DuplexVoiceHistoryStore.maximumTurnsPerTarget))
        }
        DuplexVoiceHistoryStore.shared.record(
            clipped,
            for: delegationKind,
            freshStartCount: targetFreshStartCount
        )
    }

    private func recordInterruptedTurnIfNeededLocked() {
        guard !activeTurnIsDelegationAnnouncement,
              let rawUser = activeTurnUserUtterance?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawUser.isEmpty else {
            return
        }
        let partial = activeTurnParser.visibleTranscript
        let assistantText = partial.isEmpty ? "[Interrupted before reply]" : "\(partial) [interrupted]"
        activeTurnUserUtterance = nil
        recordTurnLocked(DuplexVoiceTurn(user: rawUser, assistant: assistantText, source: .voice))
    }

    private func recentContextTurnsLocked() -> [DuplexVoiceTurn] {
        Array((seededPriorTurns + sessionTurns).suffix(DuplexVoiceConversationContext.maxTurnContextTurns))
    }

    private func recentVoiceOnlyTurnsLocked() -> [DuplexVoiceTurn] {
        let priorVoice = seededPriorTurns.filter { $0.source != .chat }
        return Array((priorVoice + sessionTurns).suffix(DuplexVoiceConversationContext.maxDelegationContextTurns))
    }

    private func cancelSpokenAckLocked() {
        activeTurnAckWorkItem?.cancel()
        activeTurnAckWorkItem = nil
    }

    private func scheduleSpokenAckLocked(text: String, delay: TimeInterval, token: UUID, epoch: Int) {
        guard !closed, !activeTurnSpokeAck, activeTurnTTSSeq == 0,
              !activeTurnIsDelegationAnnouncement, activeTurnToken == token, epoch == currentEpoch else {
            return
        }
        cancelSpokenAckLocked()
        let work = DispatchWorkItem { [weak self] in
            self?.emitSpokenAckLocked(text: text, token: token, epoch: epoch)
        }
        activeTurnAckWorkItem = work
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    private func emitSpokenAckLocked(text: String, token: UUID, epoch: Int) {
        activeTurnAckWorkItem = nil
        guard !closed, activeTurnToken == token, epoch == currentEpoch,
              !activeTurnSpokeAck, activeTurnTTSSeq == 0,
              !activeTurnIsDelegationAnnouncement,
              activeTurnParser.visibleTranscript.isEmpty else {
            return
        }
        activeTurnSpokeAck = true
        activeTurnTTSSeq += 1
        assistantSpeaking = true
        sendUpstreamJSON([
            "type": "tts.speak",
            "text": text,
            "epoch": epoch,
            "seq": activeTurnTTSSeq,
            "final": false,
        ])
        Log.write("duplex-voice: spoke hold ack [\(id.uuidString.prefix(8))] text=\(text)")
    }

    private func abortBrainTurnLocked() {
        cancelSpokenAckLocked()
        recordInterruptedTurnIfNeededLocked()
        activeTurnToken = nil
        activeTurnUserUtterance = nil
        activeTurnIsDelegationAnnouncement = false
        activeTurnDidDelegate = false
        activeTurnSpokeAck = false
        activeTurnDispatchedWatchWeather = false
        brainBusy = false
        activeTurnParser = DuplexVoiceStreamParser(defaultDelegationTarget: defaultDelegationTarget)
        activeTurnTTSSeq = 0
        activeTurnToolOutputs = []
        if let displays { sendFramesLocked(displays.endTurn() + displays.dropLoading()) }
        brain?.abortCurrentTurn()
    }

    /// Answers what the host can by itself (a step, a timer, a plain forecast) at once; the rest goes to the brain.
    private func startUtteranceTurnLocked(_ utterance: String, epoch: Int, isSpeech: Bool = true) {
        abortBrainTurnLocked()
        whereabouts.isSpeech = isSpeech
        whereabouts.usePhone(clientLocation)
        whereabouts.hear(utterance)
        guard let displays else { return startBrainUtteranceTurnLocked(utterance, epoch: epoch) }
        switch displays.handle(utterance) {
        case .pass:
            startBrainUtteranceTurnLocked(utterance, epoch: epoch)
        case .reply(let reply):
            timing.route = "command"
            sendFramesLocked(reply.frames)
            speakHostReplyLocked(reply.spoken, user: reply.isRecorded ? utterance : nil, epoch: epoch)
        case .weather(let question):
            answerWeatherLocked(question, utterance: utterance, epoch: epoch)
        case .food(let step):
            answerFoodLocked(step, user: utterance, epoch: epoch)
        }
    }

    private func answerFoodLocked(_ step: VoiceFood.Step, user: String, epoch: Int) {
        timing.route = "food"
        applyFoodStepLocked(step)
        speakHostReplyLocked(step.spoken, user: user, epoch: epoch)
    }

    private func startBrainUtteranceTurnLocked(_ utterance: String, epoch: Int) {
        guard let brain else {
            sendUpstreamJSON([
                "type": "tts.speak",
                "text": "The voice assistant is still warming up. Say that again in a second.",
                "epoch": epoch,
                "seq": 1,
                "final": true,
            ])
            return
        }
        let rawUtterance = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        var contextualized = DuplexVoiceConversationContext.composeTurnPrompt(
            utterance: rawUtterance,
            recentTurns: recentContextTurnsLocked()
        )
        if clientLocation != lastSeededClientLocation {
            lastSeededClientLocation = clientLocation
            contextualized += "\n\n" + RemoteClientContextNote.note(for: clientLocation, macLocation: nil)
        }
        if let note = whereabouts.note { contextualized += "\n\n" + note }
        if let note = displays?.contextNote() { contextualized += "\n\n" + note }
        let token = UUID()
        activeTurnToken = token
        activeTurnUserUtterance = rawUtterance
        activeTurnIsDelegationAnnouncement = false
        activeTurnDidDelegate = false
        activeTurnSpokeAck = false
        activeTurnDispatchedWatchWeather = false
        brainBusy = true
        activeTurnParser = DuplexVoiceStreamParser(defaultDelegationTarget: defaultDelegationTarget)
        activeTurnTTSSeq = 0
        activeTurnToolOutputs = []

        // Guarantee the user never stares at silent "Thinking" for >2.4 s without a brief spoken ack.
        scheduleSpokenAckLocked(
            text: "One sec, let me take a look.",
            delay: holdAckTiming.thinkingDelay,
            token: token,
            epoch: epoch
        )

        brain.respond(utterance: contextualized, epoch: epoch) { [weak self] event in
            self?.queue.async {
                self?.handleBrainEventLocked(event, token: token, epoch: epoch, allowDelegation: true)
            }
        }
    }

    private func startDelegationAnnouncementLocked(_ announcement: PendingDelegationAnnouncement, epoch: Int) {
        guard let brain else {
            let fallback = announcement.spoken.isEmpty ? "Your Cantrip task finished." : announcement.spoken
            sendClientJSON([
                "type": "transcript.delta",
                "role": "assistant",
                "text": fallback,
                "final": true,
            ])
            sendUpstreamJSON([
                "type": "tts.speak",
                "text": fallback,
                "epoch": epoch,
                "seq": 1,
                "final": true,
            ])
            return
        }
        let token = UUID()
        activeTurnToken = token
        activeTurnUserUtterance = nil
        activeTurnIsDelegationAnnouncement = true
        activeTurnDidDelegate = false
        activeTurnDispatchedWatchWeather = false
        brainBusy = true
        activeTurnParser = DuplexVoiceStreamParser(defaultDelegationTarget: defaultDelegationTarget)
        activeTurnTTSSeq = 0
        sendClientJSON([
            "type": "assistant.state",
            "state": "thinking",
            "epoch": epoch,
        ])

        brain.summarizeDelegation(
            prompt: announcement.prompt,
            ok: announcement.ok,
            spoken: announcement.spoken,
            summary: announcement.summary,
            epoch: epoch
        ) { [weak self] event in
            self?.queue.async {
                self?.handleBrainEventLocked(event, token: token, epoch: epoch, allowDelegation: false)
            }
        }
    }

    private func handleBrainEventLocked(
        _ event: DuplexVoiceBrainEvent,
        token: UUID,
        epoch: Int,
        allowDelegation: Bool
    ) {
        guard !closed, activeTurnToken == token, epoch == currentEpoch else { return }

        switch event {
        case .toolActivity(let label):
            timing.mark(.toolStart)
            if activeTurnParser.visibleTranscript.isEmpty {
                sendClientJSON([
                    "type": "transcript.delta",
                    "role": "assistant",
                    "text": "*\(label)*",
                    "final": false,
                ])
                if !activeTurnSpokeAck, activeTurnTTSSeq == 0 {
                    let isGeneric = label.trimmingCharacters(in: .whitespacesAndNewlines) == "Looking that up…"
                    scheduleSpokenAckLocked(
                        text: Self.spokenToolAck(for: label),
                        delay: isGeneric ? holdAckTiming.genericToolDelay : holdAckTiming.specificToolDelay,
                        token: token,
                        epoch: epoch
                    )
                }
            }
        case .toolResult(let name, let output):
            timing.mark(.toolResult)
            if activeTurnToolOutputs.count < 16 {
                activeTurnToolOutputs.append((name: name, output: output))
            }
        case .delta(let chunk):
            timing.mark(.brainFirstText)
            let parsed = activeTurnParser.append(chunk)
            if !parsed.sentences.isEmpty { timing.mark(.firstSentence) }
            if !parsed.visibleTranscript.isEmpty {
                cancelSpokenAckLocked()
                sendClientJSON([
                    "type": "transcript.delta",
                    "role": "assistant",
                    "text": parsed.visibleTranscript,
                    "final": false,
                ])
            }
            for sentence in parsed.sentences {
                cancelSpokenAckLocked()
                activeTurnTTSSeq += 1
                assistantSpeaking = true
                sendUpstreamJSON([
                    "type": "tts.speak",
                    "text": sentence,
                    "epoch": epoch,
                    "seq": activeTurnTTSSeq,
                    "final": false,
                ])
            }
            applyDisplayTagsLocked(parsed, epoch: epoch)
            if allowDelegation {
                for item in parsed.delegationItems {
                    activeTurnDidDelegate = true
                    dispatchVoiceDelegationLocked(prompt: item.prompt, targetKind: item.target.rawValue)
                }
            }
            for place in parsed.watchWeatherPlaces {
                dispatchWatchWeatherLocked(place: place, source: "tag")
            }
            for rawJSON in parsed.watchSurfaces {
                dispatchWatchSurfaceLocked(
                    rawJSON: rawJSON,
                    userPrompt: activeTurnUserUtterance ?? "",
                    toolOutputs: activeTurnToolOutputs
                )
            }
        case .finished:
            cancelSpokenAckLocked()
            let parsed = activeTurnParser.finish()
            applyDisplayTagsLocked(parsed, epoch: epoch)
            if let displays { sendFramesLocked(displays.endTurn()) }
            var emittedDelegation = false
            if allowDelegation {
                for item in parsed.delegationItems {
                    emittedDelegation = true
                    activeTurnDidDelegate = true
                    dispatchVoiceDelegationLocked(prompt: item.prompt, targetKind: item.target.rawValue)
                }
            }
            for place in parsed.watchWeatherPlaces {
                dispatchWatchWeatherLocked(place: place, source: "tag")
            }
            for rawJSON in parsed.watchSurfaces {
                dispatchWatchSurfaceLocked(
                    rawJSON: rawJSON,
                    userPrompt: activeTurnUserUtterance ?? "",
                    toolOutputs: activeTurnToolOutputs
                )
            }
            var finalSentences = parsed.sentences
            var transcript = parsed.visibleTranscript
            if !activeTurnIsDelegationAnnouncement,
               !activeTurnDispatchedWatchWeather,
               !activeTurnDidDelegate,
               (isWatchClient || delegationKind == "watch" || displays != nil) {
                if let toolPlace = DuplexVoiceWeatherBridge.extractPlace(fromToolOutputs: activeTurnToolOutputs) {
                    dispatchWatchWeatherLocked(place: toolPlace, source: "tool-fallback")
                } else if let rawUser = activeTurnUserUtterance,
                          let inferredPlace = DuplexVoiceWeatherBridge.fallbackPlace(
                              utterance: rawUser,
                              reply: transcript,
                              lastPlace: lastWatchWeatherPlace
                          ) {
                    dispatchWatchWeatherLocked(place: inferredPlace, source: "reply-fallback")
                }
            }
            if finalSentences.isEmpty, (activeTurnTTSSeq == 0 || (activeTurnSpokeAck && transcript.isEmpty)) {
                if emittedDelegation || activeTurnDidDelegate || !delegationPrompts.isEmpty {
                    let ack = "On it, I'm handing that off to Cantrip now."
                    finalSentences = [ack]
                    if transcript.isEmpty { transcript = ack }
                }
            }
            // A display with nothing said about it still gets a word.
            if finalSentences.isEmpty, activeTurnTTSSeq == 0, transcript.isEmpty, timing[.displayFrame] != nil {
                finalSentences = ["Here you go."]
                transcript = finalSentences[0]
            }
            if finalSentences.isEmpty {
                if activeTurnTTSSeq > 0 {
                    activeTurnTTSSeq += 1
                    sendUpstreamJSON([
                        "type": "tts.speak",
                        "text": "",
                        "epoch": epoch,
                        "seq": activeTurnTTSSeq,
                        "final": true,
                    ])
                } else {
                    assistantSpeaking = false
                    sendClientJSON([
                        "type": "assistant.state",
                        "state": "listening",
                        "epoch": epoch,
                    ])
                }
            } else {
                for (index, sentence) in finalSentences.enumerated() {
                    activeTurnTTSSeq += 1
                    assistantSpeaking = true
                    sendUpstreamJSON([
                        "type": "tts.speak",
                        "text": sentence,
                        "epoch": epoch,
                        "seq": activeTurnTTSSeq,
                        "final": index == finalSentences.count - 1,
                    ])
                }
            }
            if !transcript.isEmpty {
                sendClientJSON([
                    "type": "transcript.delta",
                    "role": "assistant",
                    "text": transcript,
                    "final": true,
                ])
            }
            let didDelegate = activeTurnDidDelegate
            if !activeTurnIsDelegationAnnouncement,
               let rawUser = activeTurnUserUtterance?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawUser.isEmpty {
                activeTurnUserUtterance = nil
                let completedTurn = DuplexVoiceTurn(user: rawUser, assistant: transcript, source: .voice)
                recordTurnLocked(completedTurn)
                let cleanedAssistant = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if completedTurn.source == .voice, !didDelegate, !cleanedAssistant.isEmpty {
                    let targetKind = delegationKind, user = whereabouts.remembered(rawUser)
                    Task { @MainActor in
                        DuplexVoiceGateway.shared.logDirectVoiceTurn(
                            user: user,
                            assistant: cleanedAssistant,
                            targetKind: targetKind
                        )
                    }
                }
            }
            activeTurnToken = nil
            activeTurnIsDelegationAnnouncement = false
            activeTurnDidDelegate = false
            activeTurnSpokeAck = false
            activeTurnDispatchedWatchWeather = false
            brainBusy = false
            if !assistantSpeaking {
                maybeAnnouncePendingDelegationLocked()
            }
        case .cancelled:
            cancelSpokenAckLocked()
            activeTurnToken = nil
            activeTurnUserUtterance = nil
            activeTurnIsDelegationAnnouncement = false
            activeTurnDidDelegate = false
            activeTurnSpokeAck = false
            activeTurnDispatchedWatchWeather = false
            brainBusy = false
        case .failed(let message):
            cancelSpokenAckLocked()
            Log.write("duplex-voice: brain turn failed: \(message)")
            activeTurnToken = nil
            activeTurnUserUtterance = nil
            activeTurnIsDelegationAnnouncement = false
            activeTurnDidDelegate = false
            activeTurnSpokeAck = false
            activeTurnDispatchedWatchWeather = false
            brainBusy = false
            let spoken = "Sorry, I hit a quick snag talking to Cantrip. Try saying that again."
            sendClientJSON([
                "type": "transcript.delta",
                "role": "assistant",
                "text": spoken,
                "final": true,
            ])
            activeTurnTTSSeq += 1
            assistantSpeaking = true
            sendUpstreamJSON([
                "type": "tts.speak",
                "text": spoken,
                "epoch": epoch,
                "seq": activeTurnTTSSeq,
                "final": true,
            ])
        }
    }

    private func dispatchVoiceDelegationLocked(prompt: String, targetKind: String = "home") {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let callID = "voice-\(UUID().uuidString.prefix(8))"
        let kind: String
        let targetDisplay: String
        switch targetKind.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "watch":
            kind = "watch"
            targetDisplay = "Watch Voice"
        case "familiar":
            kind = "familiar"
            targetDisplay = "Familiar"
        default:
            kind = "home"
            targetDisplay = "Cantrip Home"
        }
        delegationPrompts[callID] = trimmed
        var enrichedPrompt = DuplexVoiceConversationContext.composeDelegationPrompt(
            prompt: trimmed,
            recentVoiceTurns: recentVoiceOnlyTurnsLocked()
        )
        if !DuplexVoiceConversationContext.isDelegated(enrichedPrompt) { enrichedPrompt = DuplexVoiceConversationContext.requestLead + enrichedPrompt }
        sendClientJSON([
            "type": "delegate.request",
            "callId": callID,
            "prompt": trimmed,
            "kind": kind,
            "ackSpoken": "Working in \(targetDisplay): \(String(trimmed.prefix(80)))",
        ])
        let place = whereabouts.note.map { "\n\n" + $0 } ?? ""
        launchDelegationLocked(callID: callID, prompt: enrichedPrompt.prefix(DuplexHomeDelegationBridge.maximumPromptLength - place.count) + place, kind: kind)
    }

    private func updateClientLocationLocked(raw: Any?) {
        guard let raw, !(raw is NSNull) else {
            clientLocation = nil
            return
        }
        guard let parsed = try? RemoteClientLocation.parse(raw) else {
            Log.write("duplex-voice: ignored invalid client location payload [\(id.uuidString.prefix(8))]")
            return
        }
        clientLocation = parsed
        if isWatchClient || watchDeviceID != nil || parsed.device == "Apple Watch" {
            haLocationForwarder.forwardAsync(parsed, watchDeviceID: watchDeviceID, watchName: watchName)
        }
        if parsed.label == nil {
            Task { @MainActor [weak self] in
                let named = await parsed.named()
                self?.queue.async { [weak self] in
                    guard let self, !self.closed, self.clientLocation == parsed else { return }
                    self.clientLocation = named
                }
            }
        }
    }

    private func launchDelegationLocked(callID: String, prompt: String, kind: String) {
        let req = DuplexHomeDelegationBridge.Request(
            callID: callID,
            prompt: prompt,
            kind: kind,
            clientLocation: clientLocation
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.bridge == nil {
                self.bridge = DuplexHomeDelegationBridge(executor: self.delegationExecutor)
            }
            self.bridge?.handle(req) { [weak self] event in
                self?.handleDelegationBridgeEvent(event)
            }
        }
    }

    private func handleDelegationBridgeEvent(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.sendToClient(WebSocketFrame(opcode: .text, payload: data))
            if self.speechIOMode {
                if (event["type"] as? String) == "delegate.result",
                   let callID = event["callId"] as? String {
                    let prompt = self.delegationPrompts.removeValue(forKey: callID) ?? "your request"
                    let ok = (event["ok"] as? Bool) ?? false
                    let spoken = (event["spoken"] as? String) ?? ""
                    let summary = (event["summary"] as? String) ?? ""
                    let resultText = summary.isEmpty ? spoken : summary
                    self.recordTurnLocked(
                        DuplexVoiceTurn(user: prompt, assistant: resultText, source: .delegation)
                    )
                    self.pendingAnnouncements.append(
                        PendingDelegationAnnouncement(prompt: prompt, ok: ok, spoken: spoken, summary: summary)
                    )
                    self.maybeAnnouncePendingDelegationLocked()
                }
            } else {
                self.upstreamTask?.send(.string(text)) { _ in }
            }
        }
    }

    private func maybeAnnouncePendingDelegationLocked() {
        guard speechIOMode, !closed, !userSpeaking, !brainBusy, !assistantSpeaking else { return }
        if !pendingHostWords.isEmpty {
            speakHostReplyLocked(pendingHostWords.joined(separator: " "), user: nil, epoch: currentEpoch)
            pendingHostWords.removeAll()
            return
        }
        guard !pendingAnnouncements.isEmpty else { return }
        let next = pendingAnnouncements.removeFirst()
        startDelegationAnnouncementLocked(next, epoch: currentEpoch)
    }

    // MARK: - Watch Surface Push & Grounded Resolution

    private func forwardWatchSurfaceEvent(_ event: WatchSurfaceEvent) {
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            switch event {
            case .upsert(let surface):
                self.sendClientJSON([
                    "type": "watch.surface",
                    "surface": surface.jsonObject,
                ])
            case .state(let surfaceID, let status, let detail):
                var payload: [String: Any] = [
                    "type": "watch.surface.state",
                    "surfaceId": surfaceID,
                    "status": status,
                ]
                if let detail { payload["detail"] = detail }
                self.sendClientJSON(payload)
            case .remove(let surfaceID, let reason):
                var payload: [String: Any] = [
                    "type": "watch.surface.remove",
                    "surfaceId": surfaceID,
                ]
                if let reason { payload["reason"] = reason }
                self.sendClientJSON(payload)
            }
        }
    }

    private func pushInitialWatchSurfacesLocked() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let liveInputs = DuplexVoiceGateway.shared.pendingInputsProvider?() ?? []
            let surfaces = WatchSurfaceStore.shared.snapshot(liveInputs: liveInputs)
                .filter { $0.status == "active" && ($0.kind == "approval" || $0.kind == "question") }
            guard !surfaces.isEmpty else { return }
            self.queue.async { [weak self] in
                guard let self, !self.closed else { return }
                for surface in surfaces {
                    self.sendClientJSON([
                        "type": "watch.surface",
                        "surface": surface.jsonObject,
                    ])
                }
            }
        }
    }

    private func dispatchWatchWeatherLocked(place: String, source: String = "tag") {
        let named = place.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = named.isEmpty ? whereabouts.stated ?? "" : named
        activeTurnDispatchedWatchWeather = true
        lastWatchWeatherPlace = cleaned
        let proposal = WeatherBlockProposal(place: cleaned.isEmpty ? nil : cleaned)
        let deviceLocation = clientLocation
        let sessionPrefix = String(id.uuidString.prefix(8))
        let asked = activeTurnUserUtterance.flatMap { VoiceCommands.weather($0) }.map(VoiceWeatherAnswer.focus)
        Task { @MainActor in
            let card = await WeatherCardResolver.shared.resolve(proposal, context: await Self.weatherContext(deviceLocation))
            self.queue.async { [weak self] in
                guard let self, let displays = self.displays else { return }
                self.sendFramesLocked(displays.showWeather(card, focus: asked ?? "now"))
            }
            let surface = WatchSurfaceBuilder.fromWeather(card)
            WatchSurfaceStore.shared.publish(surface)
            Log.write("duplex-voice: published watch weather surface [\(sessionPrefix)] id=\(surface.id) place=\(card.place) via=\(source)")
        }
    }

    // MARK: - Displays (clients that asked for them in `session.start`)

    private func loadSpacesLocked() {
        Task { @MainActor [weak self] in
            let spaces = HomeSpaces.shared.all.map { VoiceDisplaySession.Space(id: $0.id.uuidString, name: $0.name, subtitle: $0.subtitle) }
            self?.queue.async { [weak self] in self?.displays?.spaces = spaces }
        }
    }

    private func sendFramesLocked(_ frames: [[String: Any]]) {
        for frame in frames {
            if let display = frame["display"] as? [String: Any] {
                timing.mark(.displayFrame)
                if display["complete"] as? Bool == true { timing.mark(.displayReady) }
            }
            sendClientJSON(frame)
        }
    }

    private func logTimingLocked() {
        guard let line = timing.line() else { return }
        Log.write("duplex-voice: turn timing [\(id.uuidString.prefix(8))] \(line)")
    }

    /// Says one host-written line as this turn's whole reply.
    private func speakHostReplyLocked(_ text: String?, user: String?, epoch: Int) {
        guard let text, !text.isEmpty else {
            sendClientJSON(["type": "assistant.state", "state": "listening", "epoch": epoch])
            return
        }
        sendClientJSON(["type": "transcript.delta", "role": "assistant", "text": text, "final": true])
        activeTurnTTSSeq = 1
        assistantSpeaking = true
        sendUpstreamJSON(["type": "tts.speak", "text": text, "epoch": epoch, "seq": 1, "final": true])
        if let user { recordTurnLocked(DuplexVoiceTurn(user: user, assistant: text, source: .voice)) }
    }

    private func applyDisplayTagsLocked(_ parsed: DuplexVoiceStreamParser.Output, epoch: Int) {
        guard let displays, !parsed.displayEvents.isEmpty || !parsed.timerTags.isEmpty || !parsed.foodTags.isEmpty else { return }
        for tag in parsed.timerTags { sendFramesLocked(displays.runTimerTag(tag)) }
        for tag in parsed.foodTags {
            // The brain already said it is looking.
            if let step = displays.food.handleTag(tag, said: activeTurnUserUtterance ?? "") { applyFoodStepLocked(step) }
        }
        // With tools behind the answer, its figures have to come from them (or from what was said).
        let sources = activeTurnToolOutputs.isEmpty ? [] : activeTurnToolOutputs.map(\.output)
            + [activeTurnUserUtterance ?? "", activeTurnParser.visibleTranscript, displays.contextNote() ?? ""]
        let reply = displays.apply(parsed.displayEvents, sources: sources)
        sendFramesLocked(reply.frames)
        guard let spoken = reply.spoken else { return }
        cancelSpokenAckLocked()
        activeTurnTTSSeq += 1
        assistantSpeaking = true
        sendUpstreamJSON(["type": "tts.speak", "text": spoken, "epoch": epoch, "seq": activeTurnTTSSeq, "final": false])
    }

    /// The forecast straight from the weather command's own resolver: shown and said without a model call.
    private func answerWeatherLocked(_ question: VoiceWeatherQuestion, utterance: String, epoch: Int) {
        guard let displays else { return }
        var question = question
        question.place = question.place ?? whereabouts.stated
        let token = UUID()
        activeTurnToken = token
        activeTurnUserUtterance = utterance
        brainBusy = true
        timing.route = "weather"
        timing.mark(.toolStart)
        sendFramesLocked(displays.showWeatherLoading(place: question.place))
        let location = clientLocation
        Task { @MainActor [weak self] in
            let card = await WeatherCardResolver.shared.resolve(.init(place: question.place), context: await Self.weatherContext(location))
            let spoken = VoiceWeatherAnswer.spoken(question, card: card)
            if spoken != nil { WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromWeather(card)) }
            self?.queue.async { [weak self] in
                guard let self, !self.closed, self.activeTurnToken == token, epoch == self.currentEpoch else { return }
                self.activeTurnToken = nil
                self.activeTurnUserUtterance = nil
                self.brainBusy = false
                self.timing.mark(.toolResult)
                guard let spoken else {
                    // A place it couldn't find, or hours this forecast doesn't reach: the brain answers.
                    self.timing.route = "brain"
                    self.sendFramesLocked(displays.dropLoading())
                    self.startBrainUtteranceTurnLocked(utterance, epoch: epoch)
                    return
                }
                self.lastWatchWeatherPlace = card.place
                self.sendFramesLocked(displays.showWeather(card, focus: VoiceWeatherAnswer.focus(question)))
                self.speakHostReplyLocked(spoken, user: utterance, epoch: epoch)
                let kind = self.delegationKind
                Task { @MainActor in
                    DuplexVoiceGateway.shared.logDirectVoiceTurn(user: utterance, assistant: spoken, targetKind: kind)
                }
            }
        }
    }

    // MARK: Food (Uber Eats by voice)

    private func applyFoodStepLocked(_ step: VoiceFood.Step) {
        guard let displays else { return }
        if let display = step.display {
            sendFramesLocked(displays.showFood(display))
            loadFoodPhotosLocked(display.id)
        }
        guard let call = step.call else { return }
        if call.isLookup {
            let token = UUID()
            foodLookup = token
            runFoodCallLocked(call) { [weak self] in self?.foodLookup == token }
        } else if !foodQueue.contains(call) || call != .cart {
            foodQueue.append(call)
            runNextCartChangeLocked()
        }
    }

    private func runNextCartChangeLocked() {
        // One look at the cart after the last change is enough.
        while foodQueue.count > 1, foodQueue[0] == .cart { foodQueue.removeFirst() }
        guard !isChangingCart, !foodQueue.isEmpty else { return }
        isChangingCart = true
        runFoodCallLocked(foodQueue.removeFirst()) { true }
    }

    private func runFoodCallLocked(_ call: VoiceFoodCall, isWanted: @escaping () -> Bool) {
        timing.mark(.toolStart)
        let tools = VoiceFoodTools.current
        Task { [weak self] in
            let output = await tools.run(call)
            self?.queue.async { [weak self] in
                guard let self, !self.closed else { return }
                self.timing.mark(.toolResult)
                if !call.isLookup { self.isChangingCart = false }
                if isWanted(), let displays = self.displays {
                    let step = displays.food.apply(call, output: output)
                    if step.display == nil { self.sendFramesLocked(displays.dropLoading(food: true)) }
                    self.applyFoodStepLocked(step)
                    if let spoken = step.spoken { self.pendingHostWords.append(spoken) }
                    self.maybeAnnouncePendingDelegationLocked()
                }
                self.runNextCartChangeLocked()
            }
        }
    }

    /// Photos follow the words, all in one update, so the list doesn't flicker.
    private func loadFoodPhotosLocked(_ id: String) {
        guard let urls = displays?.pendingImages(id), !urls.isEmpty else { return }
        let tools = VoiceFoodTools.current
        Task { [weak self] in
            let images = await withTaskGroup(of: (String, String?).self) { group in
                for raw in urls { if let url = URL(string: raw) { group.addTask { (raw, await tools.image(url)) } } }
                return await group.reduce(into: [String: String]()) { if let image = $1.1 { $0[$1.0] = image } }
            }
            self?.queue.async { [weak self] in
                guard let self, !self.closed, let displays = self.displays, !images.isEmpty else { return }
                self.sendFramesLocked(displays.fillImages(images, in: id))
            }
        }
    }

    /// Taps and timers on the client's side. Returns whether it was one of these.
    private func handleDisplayEventLocked(_ type: String, _ obj: [String: Any]) -> Bool {
        guard let displays else { return false }
        switch type {
        case "display.step":
            if let id = obj["id"] as? String, let step = obj["step"] as? Int { displays.clientMoved(to: step, id: id) }
        case "display.focus":
            if let id = obj["id"] as? String { displays.focus(id) }
        case "display.drawn":
            timing.mark(.displayDrawn)
        case "display.say":
            // A button is the same as saying its words, with the same limits, except one drawn from a
            // restaurant's page: that does what it was drawn for, and its words are never the user's.
            guard speechIOMode, let raw = obj["text"] as? String else { return true }
            let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(VoiceFood.maximumSaid))
            guard !text.isEmpty else { return true }
            currentEpoch += 1
            sendUpstreamJSON(["type": "barge_in", "epoch": currentEpoch])
            sendClientJSON(["type": "transcript.delta", "role": "user", "text": text, "final": true])
            sendClientJSON(["type": "assistant.state", "state": "thinking", "epoch": currentEpoch])
            logTimingLocked()
            timing = VoiceTurnTiming()
            guard let tap = displays.food.tap(text) else {
                startUtteranceTurnLocked(text, epoch: currentEpoch, isSpeech: false)
                return true
            }
            abortBrainTurnLocked()
            answerFoodLocked(tap.step, user: tap.heard, epoch: currentEpoch)
        case "client.timers":
            displays.updateTimers(obj["timers"] as? [[String: Any]] ?? [])
        case "timer.finished":
            guard let id = obj["id"] as? String else { return true }
            pendingHostWords.append(displays.timerFinished(id: id, name: obj["name"] as? String, duration: obj["duration"] as? Int))
            maybeAnnouncePendingDelegationLocked()
        default:
            return false
        }
        return true
    }

    private func dispatchWatchSurfaceLocked(
        rawJSON: String,
        userPrompt: String,
        toolOutputs: [(name: String, output: String)]
    ) {
        guard let proposal = WatchSurfaceBlock.decode(rawJSON),
              let verified = WatchSurfaceValidator.verified(
                proposal,
                toolOutputs: toolOutputs,
                userPrompt: userPrompt
              ) else {
            Log.write("duplex-voice: rejected ungrounded or invalid watch surface payload")
            return
        }
        Task { @MainActor in
            WatchSurfaceStore.shared.publish(verified)
        }
    }

    private func sendUpstreamJSON(_ event: [String: Any]) {
        guard !closed,
              let data = try? JSONSerialization.data(withJSONObject: event),
              let text = String(data: data, encoding: .utf8) else { return }
        upstreamTask?.send(.string(text)) { _ in }
    }

    private func sendClientJSON(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
        sendToClient(WebSocketFrame(opcode: .text, payload: data))
    }

    private func sendToClient(_ frame: WebSocketFrame) {
        guard !closed else { return }
        let encoded = WebSocketCodec.encode(frame, masked: false)
        clientSocket.send(content: encoded, completion: .contentProcessed { _ in })
    }

    private func handleUpstreamFailure(_ message: String) {
        guard !closed else { return }
        Log.write("duplex-voice: \(message)")
        sendClientJSON([
            "type": "session.error",
            "code": "worker_offline",
            "message": message,
            "recoverable": false,
            "fallbackToOnDevice": true,
        ])
        closeOnQueue(code: 1011, reason: "worker offline")
    }

    func close(code: UInt16 = 1000, reason: String = "") {
        queue.async { [self] in
            self.closeOnQueue(code: code, reason: reason)
        }
    }

    private func closeOnQueue(code: UInt16, reason: String) {
        guard !closed else { return }
        closed = true
        Log.write("duplex-voice: closed session \(id.uuidString) (reason=\(reason), speechIO=\(speechIOMode), clientFrames=\(clientAudioFrames), upstreamFrames=\(upstreamAudioFrames), clientBytes=\(clientAudioBytes), upstreamBytes=\(upstreamAudioBytes))")
        logTimingLocked()
        cancelSpokenAckLocked()
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        activeTurnToken = nil
        activeTurnUserUtterance = nil
        activeTurnIsDelegationAnnouncement = false
        activeTurnDidDelegate = false
        activeTurnSpokeAck = false
        activeTurnDispatchedWatchWeather = false
        brainBusy = false
        pendingAnnouncements.removeAll()
        brain?.stop()
        brain = nil
        upstreamReceiveTask?.cancel()
        upstreamReceiveTask = nil
        upstreamTask?.cancel(with: .normalClosure, reason: nil)
        upstreamTask = nil
        let closeBytes = WebSocketCodec.closeFrame(code: code, reason: reason, masked: false)
        clientSocket.send(content: closeBytes, completion: .contentProcessed { _ in
            self.clientSocket.cancel()
        })
        let id = self.id
        let subID = self.watchSurfaceSubscriptionID
        self.watchSurfaceSubscriptionID = nil
        Task { @MainActor [weak self] in
            if let subID { WatchSurfaceStore.shared.unsubscribe(subID) }
            self?.bridge?.cancelAll()
            self?.bridge = nil
        }
        onClosed(id)
    }
}

// MARK: - Gateway Singleton

@MainActor
final class DuplexVoiceGateway {
    static let shared = DuplexVoiceGateway()
    static let protocolVersion = 1
    static let healthCacheTTL: TimeInterval = 5

    private var activeSessions: [UUID: DuplexVoiceRelaySession] = [:]
    private var cachedStatus: (status: DuplexVoiceStatus, at: Date, key: String)?
    private let probeSession: URLSession
    private let relaySession: URLSession

    /// Resolves the live target session (`"home"` or `"familiar"`) for async voice delegation and context seeding.
    var sessionProvider: (@MainActor (_ kind: String) -> ChatSession?)?
    /// Collects live non-private pending inputs across sessions so newly connected Watch duplex
    /// sessions immediately display waiting approval or choice prompts.
    var pendingInputsProvider: (@MainActor () -> [(sessionID: UUID, sessionTitle: String?, request: InputRequestSnapshot)])?
    /// Tests swap this to verify async delegation without launching a real backend CLI.
    var delegationExecutor: DuplexHomeDelegationBridge.Executor?
    /// Tests swap this to verify Dual-Brain Speech I/O orchestration without calling live Copilot.
    var brainFactory: (@MainActor (_ seed: DuplexVoiceBrainSeed) -> any DuplexVoiceBrain)?
    /// Optional Home Assistant GPS forwarder (tests replace to assert payload without network).
    var haLocationForwarder: HomeAssistantLocationForwarder = .shared
    /// Delays before speaking an automatic hold acknowledgment during slow tool/thinking turns (tests may shorten).
    var holdAckTiming: DuplexVoiceRelaySession.HoldAckTiming = .default
    /// Resolves an optional approximate city/region label when location sharing is enabled.
    var locationLabelProvider: (@MainActor () -> String?)? = {
        guard AppSettings.shared.shareLocation else { return nil }
        if LocationProvider.shared.placeName == nil {
            LocationProvider.shared.refresh()
        }
        return LocationProvider.shared.placeName
    }
    /// Tests override settings reads/writes when isolated from UserDefaults.
    var readConfig: () -> (enabled: Bool, workerURL: String) = {
        (AppSettings.shared.duplexVoiceEnabled, AppSettings.shared.duplexVoiceWorkerURL)
    }
    var writeConfig: (Bool, String) -> Void = { enabled, workerURL in
        AppSettings.shared.duplexVoiceEnabled = enabled
        AppSettings.shared.duplexVoiceWorkerURL = workerURL
    }
    /// Reads/writes Cantrip's Full-Duplex Voice brain model option (tests may override).
    var readBrainConfig: () -> (model: String, effort: String) = {
        (AppSettings.shared.duplexVoiceModel, AppSettings.shared.duplexVoiceEffort)
    }
    var writeBrainConfig: (String, String) -> Void = { model, effort in
        AppSettings.shared.duplexVoiceModel = model
        AppSettings.shared.duplexVoiceEffort = effort
    }
    /// Reads Cantrip's memory vault setting + path (tests override to isolate from UserDefaults / live vault).
    var readMemoryConfig: () -> (enabled: Bool, path: String) = {
        (AppSettings.shared.memoryEnabled, AppSettings.shared.memoryPath)
    }
    /// Provides Cantrip Home tasks for compact read-only voice seeding (tests override for isolation).
    var tasksProvider: @MainActor () -> [CantripHomeTask] = {
        CantripHomeStore.shared.tasks
    }

    init() {
        let probeConfig = URLSessionConfiguration.ephemeral
        probeConfig.timeoutIntervalForRequest = 2.5
        probeConfig.timeoutIntervalForResource = 3.0
        probeSession = URLSession(configuration: probeConfig)

        let relayConfig = URLSessionConfiguration.ephemeral
        relayConfig.timeoutIntervalForRequest = 60
        relayConfig.timeoutIntervalForResource = 3_600
        relaySession = URLSession(configuration: relayConfig)
    }

    var activeSessionCount: Int { activeSessions.count }

    private static func normalizeTargetKind(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "familiar": return "familiar"
        case "watch": return "watch"
        default: return "home"
        }
    }

    private func isTargetPrivate(_ normalizedKind: String) -> Bool {
        guard let session = sessionProvider?(normalizedKind) else { return false }
        return session.isPrivate || session.isLocalPrivate
    }

    /// Builds a bounded, strictly target-isolated seed (`"home"` vs `"familiar"`) from the target
    /// `ChatSession`'s recent messages (post-`freshStart`), recent voice turns for that same target,
    /// and Cantrip's core memory (`MEMORY.md` + `USER.md`) when memory is enabled and the target is not private.
    func buildBrainSeed(
        for targetKind: String,
        clientLocation: RemoteClientLocation? = nil
    ) -> (seed: DuplexVoiceBrainSeed, freshStartCount: Int) {
        let normalizedKind = Self.normalizeTargetKind(targetKind)
        let targetSession = sessionProvider?(normalizedKind)
        let isPrivateTarget = (targetSession?.isPrivate == true)
            || (targetSession?.isLocalPrivate == true)
        var chatTurns: [DuplexVoiceTurn] = []
        var freshStarts = 0
        if let session = targetSession, !isPrivateTarget {
            freshStarts = DuplexVoiceConversationContext.freshStartCount(in: session.messages)
            chatTurns = DuplexVoiceConversationContext.extractChatTurns(
                from: session.messages,
                limit: DuplexVoiceConversationContext.maxSeedChatTurns
            )
        }
        let voiceTurns = DuplexVoiceHistoryStore.shared.recentTurns(
            for: normalizedKind,
            freshStartCount: freshStarts,
            limit: DuplexVoiceConversationContext.maxSeedVoiceTurns
        )
        let merged = DuplexVoiceConversationContext.mergeSeedTurns(
            chatTurns: chatTurns,
            voiceTurns: voiceTurns,
            limit: DuplexVoiceConversationContext.maxSeedTotalTurns
        )
        let memoryConfig = readMemoryConfig()
        let memoryAllowed = memoryConfig.enabled && !isPrivateTarget
        let coreMemory: String? = memoryAllowed
            ? MemoryStore.coreMemorySnapshot(path: memoryConfig.path)
            : nil
        let memoryVaultPath: String? = memoryAllowed
            ? DuplexVoiceToolPolicy.canonicalPath(memoryConfig.path)
            : nil
        let notesIndex: String? = memoryAllowed
            ? MemoryStore.notesIndexSnapshot(path: memoryConfig.path, maxChars: 700)
            : nil
        let tasksSummary: String? = (!isPrivateTarget && AppSettings.shared.cantripHomeEnabled)
            ? Self.compactTasksSummary(tasks: tasksProvider())
            : nil
        let seed = DuplexVoiceBrainSeed(
            delegationKind: normalizedKind,
            priorTurns: merged,
            locationLabel: locationLabelProvider?(),
            clientLocation: isPrivateTarget ? nil : clientLocation,
            coreMemory: coreMemory,
            memoryVaultPath: memoryVaultPath,
            notesIndex: notesIndex,
            tasksSummary: tasksSummary,
            mascotName: MascotLibrary.shared.profile().name
        )
        return (seed, freshStarts)
    }

    /// Compact, bounded summary of Cantrip Home tasks (titles + schedules + latest run status)
    /// so the fast voice brain can answer "what tasks/trackers do I have?" without a handoff.
    static func compactTasksSummary(tasks: [CantripHomeTask], maxChars: Int = 700) -> String? {
        guard !tasks.isEmpty, maxChars > 80 else { return nil }
        var lines: [String] = []
        var used = 0
        for task in tasks.prefix(15) {
            let mode = task.isScheduled ? task.schedule.summary : "workspace"
            let last = task.runs.first.map { "; last: \($0.status)" } ?? ""
            let line = "- \(DuplexVoiceConversationContext.clip(task.title, to: 60)) (\(mode)\(last))"
            let cost = line.count + (lines.isEmpty ? 0 : 1)
            if used + cost > maxChars, !lines.isEmpty { break }
            lines.append(line)
            used += cost
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// Appends a completed direct voice-only turn (`source == .voice`) to Cantrip Memory's daily
    /// markdown session log via `MemoryStore.logExchange`, skipping disabled or private sessions.
    @discardableResult
    func logDirectVoiceTurn(user: String, assistant: String, targetKind: String) -> Bool {
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAssistant = assistant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !trimmedAssistant.isEmpty else { return false }
        let normalizedKind = Self.normalizeTargetKind(targetKind)
        let memoryConfig = readMemoryConfig()
        guard memoryConfig.enabled, !isTargetPrivate(normalizedKind) else { return false }
        let backendTag: String
        switch normalizedKind {
        case "watch": backendTag = "Cantrip Voice (Watch)"
        case "familiar": backendTag = "Cantrip Voice (Familiar)"
        default: backendTag = "Cantrip Voice (Home)"
        }
        MemoryStore.logExchange(
            user: trimmedUser,
            assistant: trimmedAssistant,
            backend: backendTag,
            at: memoryConfig.path
        )
        return true
    }

    func resetForTests() {
        for session in activeSessions.values { session.close() }
        activeSessions.removeAll()
        cachedStatus = nil
        delegationExecutor = nil
        brainFactory = nil
        sessionProvider = nil
        pendingInputsProvider = nil
        haLocationForwarder = .shared
        holdAckTiming = .default
        DuplexVoiceHistoryStore.shared.resetForTests()
    }

    func updateConfiguration(
        enabled: Bool?,
        workerURL: String?,
        brainModel: String? = nil,
        brainEffort: String? = nil
    ) async throws -> DuplexVoiceStatus {
        let current = readConfig()
        let nextEnabled = enabled ?? current.enabled
        let nextURL: String
        if let workerURL {
            let trimmed = workerURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                nextURL = ""
            } else {
                let validated = try DuplexVoiceURLPolicy.validate(trimmed)
                nextURL = validated.baseURL.absoluteString
            }
        } else {
            nextURL = current.workerURL
        }

        let currentBrain = readBrainConfig()
        let nextBrainModel: String
        if let brainModel {
            let trimmed = brainModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard DuplexVoiceBrainPlanner.isValidModelSpec(trimmed) else {
                throw DuplexVoiceURLPolicy.ValidationError(
                    message: "Unsupported voice brain model “\(trimmed)”. Choose a Cantrip tier (fast, standard, deep, auto) or a Cantrip backend/model."
                )
            }
            nextBrainModel = trimmed
        } else {
            nextBrainModel = currentBrain.model
        }
        let nextBrainEffort = brainEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? currentBrain.effort

        writeConfig(nextEnabled, nextURL)
        if brainModel != nil || brainEffort != nil {
            writeBrainConfig(nextBrainModel, nextBrainEffort)
        }
        cachedStatus = nil
        return await status(forceRefresh: true)
    }

    func status(forceRefresh: Bool = false, now: Date = Date()) async -> DuplexVoiceStatus {
        let config = readConfig()
        let brainCfg = readBrainConfig()
        let resolvedBrain = DuplexVoiceBrainPlanner.resolvedLabel(
            modelSpec: brainCfg.model,
            effortOverride: brainCfg.effort,
            now: now
        )
        let brainChoices = DuplexVoiceBrainPlanner.choices(now: now)
        let cacheKey = "\(config.enabled)|\(config.workerURL)|\(brainCfg.model)|\(brainCfg.effort)|\(resolvedBrain)"
        if !forceRefresh, let cached = cachedStatus, cached.key == cacheKey,
           now.timeIntervalSince(cached.at) < Self.healthCacheTTL {
            var copy = cached.status
            copy.activeSessions = activeSessions.count
            copy.brainChoices = brainChoices
            return copy
        }
        let iso = ISO8601DateFormatter().string(from: now)
        let trimmedURL = config.workerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            let result = DuplexVoiceStatus(
                enabled: config.enabled,
                configured: false,
                reachable: false,
                fallbackToOnDevice: true,
                workerURL: nil,
                model: nil,
                protocolVersion: Self.protocolVersion,
                capabilities: nil,
                latencyMs: nil,
                reason: "No Studio duplex voice worker URL configured.",
                activeSessions: activeSessions.count,
                checkedAt: iso,
                brainModel: brainCfg.model,
                brainEffort: brainCfg.effort,
                resolvedBrain: resolvedBrain,
                brainChoices: brainChoices
            )
            cachedStatus = (result, now, cacheKey)
            return result
        }

        let validated: DuplexVoiceURLPolicy.ValidatedURLs
        do {
            validated = try DuplexVoiceURLPolicy.validate(trimmedURL)
        } catch {
            let result = DuplexVoiceStatus(
                enabled: config.enabled,
                configured: false,
                reachable: false,
                fallbackToOnDevice: true,
                workerURL: trimmedURL,
                model: nil,
                protocolVersion: Self.protocolVersion,
                capabilities: nil,
                latencyMs: nil,
                reason: error.localizedDescription,
                activeSessions: activeSessions.count,
                checkedAt: iso,
                brainModel: brainCfg.model,
                brainEffort: brainCfg.effort,
                resolvedBrain: resolvedBrain,
                brainChoices: brainChoices
            )
            cachedStatus = (result, now, cacheKey)
            return result
        }

        guard config.enabled else {
            let result = DuplexVoiceStatus(
                enabled: false,
                configured: true,
                reachable: false,
                fallbackToOnDevice: true,
                workerURL: validated.baseURL.absoluteString,
                model: nil,
                protocolVersion: Self.protocolVersion,
                capabilities: nil,
                latencyMs: nil,
                reason: "Local duplex voice is turned off.",
                activeSessions: activeSessions.count,
                checkedAt: iso,
                brainModel: brainCfg.model,
                brainEffort: brainCfg.effort,
                resolvedBrain: resolvedBrain,
                brainChoices: brainChoices
            )
            cachedStatus = (result, now, cacheKey)
            return result
        }

        let probe = await Self.probeHealth(url: validated.healthURL, session: probeSession)
        // When connected to a Speech I/O worker (Dual-Brain mode), report Cantrip's resolved
        // model option instead of the worker's static label (e.g. legacy "copilot-voice").
        let advertisedModel = (probe.capabilities?.speechIO == true) ? resolvedBrain : probe.model
        let result = DuplexVoiceStatus(
            enabled: true,
            configured: true,
            reachable: probe.reachable,
            fallbackToOnDevice: !probe.reachable,
            workerURL: validated.baseURL.absoluteString,
            model: advertisedModel,
            protocolVersion: probe.protocolVersion ?? Self.protocolVersion,
            capabilities: probe.capabilities,
            latencyMs: probe.latencyMs,
            reason: probe.reason,
            activeSessions: activeSessions.count,
            checkedAt: iso,
            brainModel: brainCfg.model,
            brainEffort: brainCfg.effort,
            resolvedBrain: resolvedBrain,
            brainChoices: brainChoices
        )
        cachedStatus = (result, now, cacheKey)
        return result
    }

    struct ProbeOutcome: Sendable {
        var reachable: Bool
        var model: String?
        var protocolVersion: Int?
        var capabilities: DuplexVoiceCapabilities?
        var latencyMs: Int?
        var reason: String?
    }

    private nonisolated static func probeHealth(url: URL, session: URLSession) async -> ProbeOutcome {
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let latency = Int((Date().timeIntervalSince(started) * 1000).rounded())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                return ProbeOutcome(reachable: false, latencyMs: latency, reason: "Studio worker returned HTTP \(code).")
            }
            let decoded = try JSONDecoder().decode(DuplexWorkerHealthResponse.self, from: data)
            guard decoded.ok else {
                return ProbeOutcome(reachable: false, model: decoded.model, latencyMs: latency,
                                    reason: "Studio worker reported not ready.")
            }
            return ProbeOutcome(
                reachable: true,
                model: decoded.model,
                protocolVersion: decoded.protocolVersion,
                capabilities: decoded.capabilities ?? DuplexVoiceCapabilities(),
                latencyMs: latency,
                reason: nil
            )
        } catch {
            return ProbeOutcome(reachable: false, reason: "Studio worker offline: \(error.localizedDescription)")
        }
    }

    /// Validates upgrade request + worker config, detaches the socket, and starts the duplex relay.
    func upgrade(
        request: HTTPRequest,
        connection: RemoteRequestConnection,
        isWatchClient: Bool = false,
        watchDeviceID: String? = nil,
        watchName: String? = nil
    ) throws -> UUID {
        let config = readConfig()
        guard config.enabled else {
            throw CantripHomeError(503, "Local duplex voice is turned off on this Mac.")
        }
        let validated: DuplexVoiceURLPolicy.ValidatedURLs
        do {
            validated = try DuplexVoiceURLPolicy.validate(config.workerURL)
        } catch {
            throw CantripHomeError(503, error.localizedDescription)
        }
        let handshake: Data
        do {
            handshake = try WebSocketCodec.handshakeResponse(for: request)
        } catch {
            throw CantripHomeError(400, error.localizedDescription)
        }
        guard let socket = connection.detachForUpgrade() else {
            throw CantripHomeError(409, "Connection closed before WebSocket upgrade.")
        }
        let session = DuplexVoiceRelaySession(
            clientSocket: socket,
            workerURL: validated.webSocketURL,
            urlSession: relaySession,
            isWatchClient: isWatchClient,
            watchDeviceID: watchDeviceID,
            watchName: watchName,
            haLocationForwarder: haLocationForwarder,
            holdAckTiming: holdAckTiming,
            delegationExecutor: delegationExecutor,
            brainFactory: brainFactory,
            onClosed: { [weak self] closedID in
                Task { @MainActor in
                    self?.activeSessions.removeValue(forKey: closedID)
                }
            }
        )
        activeSessions[session.id] = session
        session.start(handshakeResponse: handshake)
        Log.write("duplex-voice: upgraded session \(session.id.uuidString) (watch=\(isWatchClient)) -> \(validated.webSocketURL.absoluteString)")
        return session.id
    }
}
