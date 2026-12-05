import AVFoundation
import Combine
import Foundation

// Shared Option 2 full-duplex voice coordinator used by BOTH Cantrip iOS and Familiar.
// Connects to the Mac host's `/api/v1/voice/duplex` WebSocket when the local Studio MLX worker is
// reachable, drives DuplexAudioEngine (.voiceChat hardware AEC + barge-in), surfaces live Home
// delegation progress, and seamlessly falls back to existing on-device VoiceController whenever
// the Studio worker is unconfigured, offline, or disconnects mid-call.

@MainActor
final class DuplexVoiceController: ObservableObject {
    enum Mode: Equatable {
        case idle
        case checking
        case liveDuplex(model: String)
        case fallbackOnDevice(reason: String)

        var isLiveDuplex: Bool {
            if case .liveDuplex = self { return true }
            return false
        }

        var isFallback: Bool {
            if case .fallbackOnDevice = self { return true }
            return false
        }
    }

    enum AssistantState: String, Equatable {
        case listening
        case thinking
        case speaking
    }

    struct ActiveDelegation: Equatable, Identifiable {
        let callID: String
        var status: String
        var detail: String
        var id: String { callID }
    }

    @Published private(set) var mode: Mode = .idle
    @Published private(set) var assistantState: AssistantState = .listening
    @Published private(set) var userTranscript: String = ""
    @Published private(set) var assistantTranscript: String = ""
    @Published private(set) var activeDelegation: ActiveDelegation?
    @Published private(set) var lastDelegationSummary: String?
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var playbackLevel: Float = 0
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var hardwareAECActive: Bool = false
    @Published private(set) var bargeInCount: Int = 0
    @Published private(set) var statusSnapshot: CantripDuplexVoiceStatus?

    /// Injectable seams for unit tests (never touch real hardware or network in unit tests).
    var statusFetcher: ((CantripRemoteModel) async throws -> CantripDuplexVoiceStatus)?
    var webSocketRequestBuilder: ((CantripRemoteModel) -> URLRequest?)?
    var skipAudioEngineForTests = false

    private let audioEngine = DuplexAudioEngine()
    private let wsSession: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var sendSequence: UInt32 = 0
    private var epoch: Int = 0
    private var onFallbackCallback: (() -> Void)?
    private var sessionID = UUID().uuidString

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 3_600
        self.wsSession = URLSession(configuration: config)
        wireAudioCallbacks()
    }

    private func wireAudioCallbacks() {
        audioEngine.onCapturedFrame = { [weak self] pcmData, rms in
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLiveDuplex else { return }
                self.micLevel = rms
                self.sendAudioFrame(pcmData)
            }
        }
        audioEngine.onPlaybackLevel = { [weak self] rms in
            Task { @MainActor [weak self] in
                self?.playbackLevel = rms
            }
        }
        audioEngine.onBargeIn = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerBargeIn()
            }
        }
    }

    /// Probes the Mac host for Studio duplex availability and either connects full-duplex
    /// or cleanly activates the existing on-device voice fallback.
    func start(
        remote: CantripRemoteModel,
        systemHint: String? = nil,
        onFallbackToOnDevice: @escaping () -> Void
    ) async {
        stop(notifyFallback: false)
        onFallbackCallback = onFallbackToOnDevice
        mode = .checking
        userTranscript = ""
        assistantTranscript = ""
        activeDelegation = nil
        lastDelegationSummary = nil

        guard remote.isConfigured else {
            activateFallback("Pair a Cantrip Mac for local duplex voice.")
            return
        }

        let status: CantripDuplexVoiceStatus
        do {
            if let fetcher = statusFetcher {
                status = try await fetcher(remote)
            } else {
                status = try await remote.fetchDuplexVoiceStatus(refresh: true)
            }
            statusSnapshot = status
        } catch {
            statusSnapshot = .offline
            activateFallback("Mac host unreachable — using on-device voice.")
            return
        }

        guard status.enabled, status.reachable, !status.fallbackToOnDevice else {
            let reason = status.reason ?? (status.configured ? "Studio worker offline — using on-device voice." : "On-device voice active.")
            activateFallback(reason)
            return
        }

        let request = webSocketRequestBuilder?(remote) ?? remote.duplexVoiceWebSocketRequest()
        guard let wsRequest = request else {
            activateFallback("Using on-device voice (connect via Tailscale HTTPS for live duplex).")
            return
        }

        // Request mic permission before starting AVAudioEngine.
        #if os(iOS)
        if !skipAudioEngineForTests {
            let granted = await requestMicrophonePermission()
            guard granted else {
                activateFallback("Microphone permission needed for live duplex.")
                return
            }
        }
        #endif

        sessionID = UUID().uuidString
        sendSequence = 0
        epoch = 0

        let task = wsSession.webSocketTask(with: wsRequest)
        webSocket = task
        task.resume()

        let startJSON = DuplexVoiceControlEvent.sessionStartJSON(
            sessionID: sessionID,
            codec: .pcm16,
            sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
            frameMs: DuplexVoiceAudioPacket.defaultFrameMs,
            systemHint: systemHint
        )
        do {
            try await task.send(.string(startJSON))
        } catch {
            activateFallback("Studio duplex connection failed — using on-device voice.")
            return
        }

        if !skipAudioEngineForTests {
            do {
                try audioEngine.start()
                hardwareAECActive = audioEngine.hardwareAECEnabled
            } catch {
                task.cancel(with: .goingAway, reason: nil)
                webSocket = nil
                activateFallback("Audio hardware unavailable — using on-device voice.")
                return
            }
        }

        mode = .liveDuplex(model: status.model ?? "Local Studio Duplex")
        assistantState = .listening
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task)
        }
    }

    func toggleMute() {
        isMuted.toggle()
        audioEngine.isMuted = isMuted
        if isMuted { micLevel = 0 }
        sendControl(DuplexVoiceControlEvent.audioMuteJSON(isMuted))
    }

    /// Manual tap-to-interrupt or automatic AEC barge-in: cuts playback immediately and advances epoch.
    func triggerBargeIn() {
        guard mode.isLiveDuplex else { return }
        epoch += 1
        bargeInCount += 1
        assistantState = .listening
        audioEngine.isAssistantSpeaking = false
        audioEngine.flushPlayback()
        sendControl(DuplexVoiceControlEvent.bargeInJSON(epoch: epoch))
    }

    func stop(notifyFallback: Bool = false) {
        receiveTask?.cancel()
        receiveTask = nil
        if let ws = webSocket {
            let stopText = DuplexVoiceControlEvent.sessionStopJSON()
            ws.send(.string(stopText)) { _ in
                ws.cancel(with: .normalClosure, reason: nil)
            }
            webSocket = nil
        }
        audioEngine.stop()
        hardwareAECActive = false
        micLevel = 0
        playbackLevel = 0
        isMuted = false
        assistantState = .listening
        activeDelegation = nil
        if !notifyFallback {
            onFallbackCallback = nil
            mode = .idle
        }
    }

    // MARK: - Internal transport & event handling

    private func activateFallback(_ reason: String) {
        let cb = onFallbackCallback
        stop(notifyFallback: true)
        mode = .fallbackOnDevice(reason: reason)
        cb?()
    }

    private func sendAudioFrame(_ pcmData: Data) {
        guard let ws = webSocket, mode.isLiveDuplex else { return }
        sendSequence &+= 1
        let packet = DuplexVoiceAudioPacket(
            codec: .pcm16,
            sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
            sequence: sendSequence,
            payload: pcmData
        )
        ws.send(.data(packet.encode())) { _ in }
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
                guard !Task.isCancelled, mode.isLiveDuplex else { return }
                activateFallback("Studio duplex disconnected — switched to on-device voice.")
                return
            }
        }
    }

    private func handleIncomingAudio(_ data: Data) {
        guard let packet = DuplexVoiceAudioPacket.decode(data),
              packet.codec == .pcm16 else { return }
        if assistantState != .speaking {
            assistantState = .speaking
            audioEngine.isAssistantSpeaking = true
        }
        if !skipAudioEngineForTests {
            audioEngine.enqueuePlayback(pcm16Data: packet.payload, sampleRate: packet.sampleRate)
        }
    }

    /// Exposed internally for unit testing control-event transitions deterministically.
    func handleControlEvent(_ event: DuplexVoiceControlEvent) {
        switch event {
        case .sessionReady(_, let model, _, let readyEpoch):
            mode = .liveDuplex(model: model)
            epoch = max(epoch, readyEpoch)
        case .transcriptDelta(let role, let text, let isFinal, _):
            if role == "user" {
                userTranscript = isFinal ? text : (userTranscript.isEmpty ? text : text)
            } else {
                assistantTranscript = text
            }
        case .assistantState(let rawState, let stateEpoch):
            if stateEpoch >= epoch, let parsed = AssistantState(rawValue: rawState) {
                assistantState = parsed
                audioEngine.isAssistantSpeaking = (parsed == .speaking)
                if parsed != .speaking { playbackLevel = 0 }
            }
        case .delegateRequest(let callID, let prompt, let ackSpoken):
            activeDelegation = ActiveDelegation(
                callID: callID,
                status: "queued",
                detail: ackSpoken ?? "Working in Home: \(String(prompt.prefix(60)))"
            )
        case .delegateProgress(let callID, let status, let detail):
            activeDelegation = ActiveDelegation(callID: callID, status: status, detail: detail)
        case .delegateResult(let callID, let ok, let spoken, let summary, let error):
            if activeDelegation?.callID == callID { activeDelegation = nil }
            lastDelegationSummary = ok ? (summary.isEmpty ? spoken : summary) : (error ?? spoken)
        case .sessionError(_, let message, let recoverable, let fallback):
            if !recoverable || fallback {
                activateFallback(message)
            }
        case .pong, .unknown:
            break
        }
    }

    #if os(iOS)
    private func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        case .undetermined:
            return await withCheckedContinuation { cont in
                AVAudioApplication.requestRecordPermission { granted in
                    cont.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }
    #endif
}
