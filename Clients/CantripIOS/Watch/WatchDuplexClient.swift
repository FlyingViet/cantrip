import Foundation
import OSLog

// Apple Watch Option 2 local full-duplex voice client.
// Uses strictly URLSession (URLSessionWebSocketTask) per TN3135 (no NWConnection on watchOS),
// signs the /api/v1/voice/duplex handshake with Secure Enclave P-256 (`cantrip-device-v1`),
// drives WatchDuplexAudioEngine (.voiceChat + hardware AEC), and falls back cleanly to
// turn-based /api/v1/voice/turns whenever the Studio duplex worker is offline.

// MARK: - CantripWatchClient Duplex Extensions

extension CantripWatchClient {
    /// Checks `/api/v1/voice/duplex/status` using the Watch's P-256 signature over the active route
    /// (iPhone Tailscale or LTE Funnel :10000). Returns `.offline` on 404 (older Mac host).
    func duplexStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        let target = refresh ? "/api/v1/voice/duplex/status?refresh=1" : "/api/v1/voice/duplex/status"
        do {
            let data = try await performSignedGET(target: target, timeout: 6)
            return try JSONDecoder().decode(CantripDuplexVoiceStatus.self, from: data)
        } catch CantripWatchError.server(404, _) {
            return .offline
        }
    }

    /// Builds a P-256-signed WebSocket URLRequest (`wss://` or loopback `ws://`) for `/api/v1/voice/duplex`.
    func signedDuplexWebSocketRequest() throws -> URLRequest {
        try buildSignedDuplexRequest()
    }
}

/// Coordinates a live Watch full-duplex WebSocket + hardware-AEC audio session with seamless
/// fallback to turn-based `/api/v1/voice/turns` when Studio duplex is unavailable or drops.
@MainActor
final class WatchDuplexController: ObservableObject {
    enum Mode: Equatable {
        case idle
        case connecting
        case live(model: String)
        case fallback(reason: String)

        var isLive: Bool {
            if case .live = self { return true }
            return false
        }
    }

    enum AssistantState: String, Equatable {
        case listening
        case thinking
        case speaking
    }

    struct ActiveDelegation: Equatable {
        let callID: String
        var status: String
        var detail: String
    }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var assistantState: AssistantState = .listening
    @Published private(set) var userTranscript: String?
    @Published private(set) var assistantTranscript: String?
    @Published private(set) var activeDelegation: ActiveDelegation?
    @Published private(set) var level: Float = 0
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var hardwareAECActive: Bool = false
    @Published private(set) var routeDegraded: Bool = false
    @Published private(set) var bargeInCount: Int = 0

    /// Live Watch Surface push callbacks from `/api/v1/voice/duplex`.
    var onSurfaceUpsert: ((WatchSurface) -> Void)?
    var onSurfaceState: ((String, String, String?) -> Void)?
    var onSurfaceRemove: ((String, String?) -> Void)?

    /// Injectable seams for unit tests.
    var statusFetcher: (() async throws -> CantripDuplexVoiceStatus)?
    var requestBuilder: (() async throws -> URLRequest)?
    var skipAudioEngineForTests = false

    private final class WatchAudioSendTransport {
        private let lock = NSLock()
        private var socket: URLSessionWebSocketTask?
        private var sequence: UInt32 = 0
        private var lastLevelReportTime: CFAbsoluteTime = 0

        func attach(_ task: URLSessionWebSocketTask) {
            lock.lock()
            socket = task
            sequence = 0
            lastLevelReportTime = 0
            lock.unlock()
        }

        func detach() {
            lock.lock()
            socket = nil
            lock.unlock()
        }

        func sendPCM16Frame(_ pcmData: Data) -> Bool {
            lock.lock()
            guard let ws = socket else {
                lock.unlock()
                return false
            }
            sequence &+= 1
            let seq = sequence
            lock.unlock()

            let packet = DuplexVoiceAudioPacket(
                codec: .pcm16,
                sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
                sequence: seq,
                payload: pcmData
            )
            ws.send(.data(packet.encode())) { _ in }
            return true
        }

        func shouldReportLevel(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if now - lastLevelReportTime >= 0.05 {
                lastLevelReportTime = now
                return true
            }
            return false
        }
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "watch-duplex")
    private let audioEngine = WatchDuplexAudioEngine()
    private let audioTransport = WatchAudioSendTransport()
    private let wsSession: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var epoch: Int = 0
    private var workerControlsAssistantState = false
    private var bargeInSuppressUntil: Date?
    private var sessionID = UUID().uuidString
    private var onFallbackCallback: ((String) -> Void)?

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 1_800
        self.wsSession = URLSession(configuration: config)
        wireAudioCallbacks()
    }

    private func wireAudioCallbacks() {
        let transport = audioTransport
        audioEngine.onCapturedFrame = { [weak self] pcmData, rms in
            guard transport.sendPCM16Frame(pcmData) else { return }
            if transport.shouldReportLevel() {
                Task { @MainActor [weak self] in
                    guard let self, self.mode.isLive else { return }
                    self.level = min(1, rms * 5)
                }
            }
        }
        audioEngine.onPlaybackLevel = { [weak self] rms in
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLive else { return }
                self.level = min(1, rms * 4)
            }
        }
        audioEngine.onBargeIn = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerBargeIn()
            }
        }
        audioEngine.onRouteChanged = { [weak self] aecActive, _ in
            Task { @MainActor [weak self] in
                self?.hardwareAECActive = aecActive
                self?.routeDegraded = !aecActive
            }
        }
    }

    /// Attempts to start a live full-duplex Watch session. Returns `true` when live duplex is active,
    /// or `false` after triggering `onFallback` so WatchVoiceModel runs turn-based `/api/v1/voice/turns`.
    @discardableResult
    func start(
        client: CantripWatchClient,
        onFallback: @escaping (String) -> Void
    ) async -> Bool {
        stop(clearFallback: true)
        onFallbackCallback = onFallback
        mode = .connecting
        userTranscript = nil
        assistantTranscript = nil
        activeDelegation = nil

        let status: CantripDuplexVoiceStatus
        do {
            if let fetcher = statusFetcher {
                status = try await fetcher()
            } else {
                status = try await client.duplexStatus(refresh: false)
            }
        } catch {
            activateFallback("Studio check unavailable")
            return false
        }

        guard status.enabled, status.reachable, !status.fallbackToOnDevice else {
            activateFallback(status.reason ?? "Studio duplex offline")
            return false
        }

        if !skipAudioEngineForTests {
            let granted = await WatchRecorder.requestPermission()
            guard granted else {
                activateFallback("Microphone permission required")
                return false
            }
        }

        let wsRequest: URLRequest
        do {
            if let builder = requestBuilder {
                wsRequest = try await builder()
            } else {
                wsRequest = try await client.signedDuplexWebSocketRequest()
            }
        } catch {
            activateFallback("Couldn't sign duplex request")
            return false
        }

        sessionID = UUID().uuidString
        epoch = 0
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil

        let task = wsSession.webSocketTask(with: wsRequest)
        webSocket = task
        task.resume()

        let startJSON = DuplexVoiceControlEvent.sessionStartJSON(
            sessionID: sessionID,
            codec: .pcm16,
            sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
            frameMs: DuplexVoiceAudioPacket.defaultFrameMs,
            systemHint: "Watch voice assistant — keep answers concise and spoken-friendly."
        )
        do {
            try await task.send(.string(startJSON))
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            webSocket = nil
            activateFallback("Duplex handshake failed")
            return false
        }

        audioTransport.attach(task)

        if !skipAudioEngineForTests {
            do {
                try audioEngine.start()
                hardwareAECActive = audioEngine.hardwareAECEnabled
                routeDegraded = audioEngine.voiceProcessingDegraded
            } catch {
                audioTransport.detach()
                task.cancel(with: .goingAway, reason: nil)
                webSocket = nil
                activateFallback("Watch duplex audio failed to start")
                return false
            }
        }

        mode = .live(model: status.model ?? "Studio Duplex")
        assistantState = .listening
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
        Self.log.info("watch duplex live: model=\(status.model ?? "local", privacy: .public), aec=\(self.hardwareAECActive)")
        return true
    }

    func toggleMute() {
        isMuted.toggle()
        audioEngine.isMuted = isMuted
        if isMuted { level = 0 }
        sendControl(DuplexVoiceControlEvent.audioMuteJSON(isMuted))
    }

    func triggerBargeIn() {
        guard mode.isLive else { return }
        epoch += 1
        bargeInCount += 1
        bargeInSuppressUntil = Date().addingTimeInterval(0.35)
        assistantState = .listening
        audioEngine.isAssistantSpeaking = false
        audioEngine.flushPlayback()
        sendControl(DuplexVoiceControlEvent.bargeInJSON(epoch: epoch))
    }

    func stop(clearFallback: Bool = true) {
        receiveTask?.cancel()
        receiveTask = nil
        audioTransport.detach()
        if let ws = webSocket {
            let stopText = DuplexVoiceControlEvent.sessionStopJSON()
            ws.send(.string(stopText)) { _ in
                ws.cancel(with: .normalClosure, reason: nil)
            }
            webSocket = nil
        }
        audioEngine.stop()
        hardwareAECActive = false
        routeDegraded = false
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil
        level = 0
        isMuted = false
        assistantState = .listening
        activeDelegation = nil
        if clearFallback {
            onFallbackCallback = nil
            mode = .idle
        }
    }

    // MARK: - Internal event handling

    private func activateFallback(_ reason: String) {
        let cb = onFallbackCallback
        stop(clearFallback: false)
        mode = .fallback(reason: reason)
        onFallbackCallback = nil
        cb?(reason)
    }

    private func sendControl(_ json: String) {
        webSocket?.send(.string(json)) { _ in }
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                switch message {
                case .data(let data):
                    handleIncomingAudio(data)
                case .string(let text):
                    if let event = DuplexVoiceControlEvent.parse(text) {
                        handleControlEvent(event)
                    }
                @unknown default:
                    break
                }
            } catch {
                guard !Task.isCancelled, mode.isLive else { return }
                activateFallback("Studio duplex disconnected")
                return
            }
        }
    }

    func handleIncomingAudio(_ data: Data) {
        guard let packet = DuplexVoiceAudioPacket.decode(data),
              packet.codec == .pcm16 else { return }
        if let until = bargeInSuppressUntil {
            if Date() < until { return }
            bargeInSuppressUntil = nil
        }
        let rms = DuplexPCMHelper.rms(ofPCM16: packet.payload)
        if !workerControlsAssistantState, rms >= DuplexPCMHelper.speechActivityRMSThreshold, assistantState != .speaking {
            assistantState = .speaking
            audioEngine.isAssistantSpeaking = true
        }
        if assistantState != .speaking, rms < DuplexPCMHelper.idleSilenceRMSThreshold {
            return
        }
        if !skipAudioEngineForTests {
            audioEngine.enqueuePlayback(pcm16Data: packet.payload, sampleRate: packet.sampleRate)
        }
    }

    func handleControlEvent(_ event: DuplexVoiceControlEvent) {
        switch event {
        case .sessionReady(_, let model, _, let readyEpoch):
            mode = .live(model: model)
            epoch = max(epoch, readyEpoch)
        case .transcriptDelta(let role, let text, _, _):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            if role == "user" {
                userTranscript = cleaned
            } else {
                assistantTranscript = CantripWatchText.plain(cleaned)
            }
        case .assistantState(let rawState, let stateEpoch):
            workerControlsAssistantState = true
            if stateEpoch >= epoch, let parsed = AssistantState(rawValue: rawState) {
                bargeInSuppressUntil = nil
                assistantState = parsed
                audioEngine.isAssistantSpeaking = (parsed == .speaking)
            }
        case .delegateRequest(let callID, let prompt, let ackSpoken):
            activeDelegation = ActiveDelegation(
                callID: callID,
                status: "queued",
                detail: ackSpoken ?? String(prompt.prefix(50))
            )
        case .delegateProgress(let callID, let status, let detail):
            activeDelegation = ActiveDelegation(callID: callID, status: status, detail: detail)
        case .delegateResult(let callID, let ok, let spoken, let summary, let error):
            if activeDelegation?.callID == callID { activeDelegation = nil }
            let text = ok ? (spoken.isEmpty ? summary : spoken) : (error ?? spoken)
            if !text.isEmpty { assistantTranscript = CantripWatchText.plain(text) }
        case .watchSurface(let json):
            if let surface = WatchSurface.decode(from: json) {
                onSurfaceUpsert?(surface)
            }
        case .watchSurfaceState(let surfaceID, let status, let detail):
            onSurfaceState?(surfaceID, status, detail)
        case .watchSurfaceRemove(let surfaceID, let reason):
            onSurfaceRemove?(surfaceID, reason)
        case .sessionError(_, let message, let recoverable, let fallback):
            if !recoverable || fallback {
                activateFallback(message)
            }
        case .pong, .unknown:
            break
        }
    }
}
