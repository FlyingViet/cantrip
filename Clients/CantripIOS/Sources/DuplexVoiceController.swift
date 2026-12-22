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
    @Published private(set) var capturedFrameCount: Int = 0
    @Published private(set) var isMuted: Bool = false
    @Published private(set) var isAudioInterrupted: Bool = false
    @Published private(set) var hardwareAECActive: Bool = false
    @Published private(set) var bargeInCount: Int = 0
    @Published private(set) var statusSnapshot: CantripDuplexVoiceStatus?

    /// Set by an app that draws what the assistant shows (Familiar): the session then asks for displays
    /// and passes each `display.*` / `timer.command` event here. Nil: none are asked for, any are ignored.
    var onScreenEvent: ((String) -> Void)?

    /// Injectable seams for unit tests (never touch real hardware or network in unit tests).
    var statusFetcher: ((CantripRemoteModel) async throws -> CantripDuplexVoiceStatus)?
    var webSocketRequestBuilder: ((CantripRemoteModel) -> URLRequest?)?
    var locationProvider: (() async -> CantripClientLocation?)?
    /// Maximum time `start(...)` waits for an initial GPS fix before sending `session.start`.
    /// Any fix arriving later is sent mid-session via `client.location`.
    var initialLocationWaitBudget: Duration = .milliseconds(450)
    /// Optional test seam to intercept WebSocket handshake (`session.start`) without a live server.
    var socketConnector: ((URLRequest, String) async throws -> URLSessionWebSocketTask?)?
    /// Optional test seam to observe outgoing control JSON frames (`client.location`, `barge_in`, etc.).
    var controlTextSender: ((String) -> Void)?
    /// Preflight-first microphone authorization boundary (defaults to live OS APIs).
    var authorizationClient: VoiceAuthorizationClient = .live
    var skipAudioEngineForTests = false
    private var hasAttemptedMicrophonePrompt = false

    private final class AudioSendTransport {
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

        func sendPCM16Frame(_ pcmData: Data, onError: @escaping (Error) -> Void) -> UInt32? {
            lock.lock()
            guard let ws = socket else {
                lock.unlock()
                return nil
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
            ws.send(.data(packet.encode())) { error in
                if let error { onError(error) }
            }
            return seq
        }

        func sendControlText(_ json: String) {
            lock.lock()
            let ws = socket
            lock.unlock()
            ws?.send(.string(json)) { _ in }
        }

        func shouldReportLevel(now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if now - lastLevelReportTime >= 0.04 {
                lastLevelReportTime = now
                return true
            }
            return false
        }
    }

    private let audioEngine: DuplexAudioEngine
    private let audioTransport = AudioSendTransport()
    private let playbackIngress = DuplexPlaybackIngressGate()
    private let wsSession: URLSession
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pendingLocationTask: Task<CantripClientLocation?, Never>?
    private var lateLocationTask: Task<Void, Never>?
    private var locationRefreshTask: Task<Void, Never>?
    private var locationCancellable: AnyCancellable?
    private var lastSentLocation: CantripClientLocation?
    private var epoch: Int = 0
    /// Exposed internally for deterministic state-machine fuzz assertions.
    var currentEpochForTests: Int { epoch }
    private var workerControlsAssistantState = false
    private var bargeInSuppressUntil: Date?
    private var onFallbackCallback: (() -> Void)?
    private var sessionID = UUID().uuidString

    init(audioEngine: DuplexAudioEngine = DuplexAudioEngine()) {
        self.audioEngine = audioEngine
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3_600
        self.wsSession = URLSession(configuration: config, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
        wireAudioCallbacks()
    }

    private func wireAudioCallbacks() {
        let transport = audioTransport
        audioEngine.onCapturedFrame = { [weak self] pcmData, rms in
            guard let seq = transport.sendPCM16Frame(pcmData, onError: { err in
                transport.sendControlText(
                    DuplexVoiceControlEvent.audioTelemetryJSON(
                        event: "ws_send_error",
                        strategy: "ws",
                        detail: err.localizedDescription
                    )
                )
            }) else { return }
            if seq == 1 || transport.shouldReportLevel() {
                Task { @MainActor [weak self] in
                    guard let self, self.mode.isLiveDuplex else { return }
                    self.capturedFrameCount = Int(seq)
                    self.micLevel = rms
                }
            }
        }
        let ingress = playbackIngress
        audioEngine.onPlaybackLevel = { [weak self] rms in
            guard ingress.shouldReportPlaybackLevel(interval: 0.075, forceZero: rms == 0) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLiveDuplex else { return }
                self.playbackLevel = rms
            }
        }
        audioEngine.onBargeIn = { [weak self] in
            Task { @MainActor [weak self] in
                self?.triggerBargeIn()
            }
        }
        audioEngine.onRouteChanged = { [weak self] aecActive in
            Task { @MainActor [weak self] in
                self?.hardwareAECActive = aecActive
            }
        }
        audioEngine.onInterruptionChanged = { [weak self] interrupted in
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLiveDuplex else { return }
                self.isAudioInterrupted = interrupted
                if interrupted {
                    self.micLevel = 0
                    self.playbackLevel = 0
                }
            }
        }
        audioEngine.onTelemetry = { event, strategy, detail in
            transport.sendControlText(
                DuplexVoiceControlEvent.audioTelemetryJSON(event: event, strategy: strategy, detail: detail)
            )
        }
        audioEngine.onCaptureFailed = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, self.mode.isLiveDuplex else { return }
                self.activateFallback(reason)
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
        isMuted = false
        audioEngine.isMuted = false
        onFallbackCallback = onFallbackToOnDevice
        mode = .checking
        userTranscript = ""
        assistantTranscript = ""
        activeDelegation = nil
        lastDelegationSummary = nil

        guard remote.isConfigured || webSocketRequestBuilder != nil else {
            activateFallback("Pair a Cantrip Mac for local duplex voice.")
            return
        }

        let resolveLocation = locationProvider ?? { await CantripLocationSharing.provider() }
        let locationFetch = Task<CantripClientLocation?, Never> {
            await resolveLocation()
        }
        pendingLocationTask = locationFetch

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

        // Preflight (and at most once interactively prompt) for mic permission before starting AVAudioEngine.
        if !skipAudioEngineForTests {
            let granted = await requestMicrophonePermission()
            guard granted else {
                activateFallback("Microphone permission needed for live duplex.")
                return
            }
        }

        sessionID = UUID().uuidString
        let currentSessionID = sessionID
        epoch = 0
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil
        lastSentLocation = nil

        let initialLocationOutcome = await awaitInitialLocation(locationFetch, budget: initialLocationWaitBudget)
        let initialLocation: CantripClientLocation?
        let shouldSendLateLocation: Bool
        switch initialLocationOutcome {
        case .resolved(let resolved):
            initialLocation = resolved
            shouldSendLateLocation = false
            pendingLocationTask = nil
        case .timedOut:
            initialLocation = nil
            shouldSendLateLocation = true
        }

        let startJSON = DuplexVoiceControlEvent.sessionStartJSON(
            sessionID: sessionID,
            codec: .pcm16,
            sampleRate: DuplexVoiceAudioPacket.defaultSampleRate,
            frameMs: DuplexVoiceAudioPacket.defaultFrameMs,
            systemHint: systemHint,
            location: initialLocation?.jsonObject,
            displays: onScreenEvent != nil
        )
        let connectedTask: URLSessionWebSocketTask?
        do {
            if let connector = socketConnector {
                connectedTask = try await connector(wsRequest, startJSON)
                webSocket = connectedTask
            } else {
                let task = wsSession.webSocketTask(with: wsRequest)
                webSocket = task
                task.resume()
                try await task.send(.string(startJSON))
                connectedTask = task
            }
        } catch {
            activateFallback("Studio duplex connection failed — using on-device voice.")
            return
        }

        lastSentLocation = initialLocation
        if let connectedTask {
            audioTransport.attach(connectedTask)
        }
        isMuted = false
        audioEngine.isMuted = false

        if !skipAudioEngineForTests {
            do {
                try audioEngine.start()
                hardwareAECActive = audioEngine.hardwareAECEnabled
            } catch {
                audioTransport.detach()
                connectedTask?.cancel(with: .goingAway, reason: nil)
                webSocket = nil
                activateFallback("Audio hardware unavailable — using on-device voice.")
                return
            }
        }

        mode = .liveDuplex(model: status.model ?? "Local Studio Duplex")
        assistantState = .listening
        playbackIngress.reset(markActiveNow: true)
        if let connectedTask {
            startDetachedReceiveLoop(for: connectedTask)
        }

        if shouldSendLateLocation {
            lateLocationTask = Task { [weak self] in
                let resolved = await locationFetch.value
                guard let self, !Task.isCancelled, self.mode.isLiveDuplex, self.sessionID == currentSessionID else { return }
                self.pendingLocationTask = nil
                guard let resolved else { return }
                self.sendClientLocationIfChanged(resolved)
            }
        }

        if locationProvider == nil {
            observeLiveLocationUpdates(for: currentSessionID)
        }
    }

    func toggleMute() {
        if isAudioInterrupted {
            resumeFromInterruption()
            return
        }
        isMuted.toggle()
        audioEngine.isMuted = isMuted
        if isMuted { micLevel = 0 }
        sendControl(DuplexVoiceControlEvent.audioMuteJSON(isMuted))
    }

    func resumeFromInterruption() {
        guard mode.isLiveDuplex else { return }
        audioEngine.resumeFromInterruption()
    }

    #if DEBUG
    /// Holds the call in one state for a UI test's screenshot. Nothing is sent and no audio runs.
    func showForTests(_ presence: DuplexVoicePresence, level: Float) {
        isMuted = presence == .muted
        isAudioInterrupted = presence == .interrupted
        assistantState = presence == .thinking ? .thinking : presence == .speaking ? .speaking : .listening
        micLevel = presence == .listening ? level : 0
        playbackLevel = presence == .speaking ? level : 0
    }
    #endif

    /// Manual tap-to-interrupt or automatic AEC barge-in: cuts playback immediately and advances epoch.
    func triggerBargeIn() {
        guard mode.isLiveDuplex else { return }
        epoch += 1
        bargeInCount += 1
        let suppressUntil = Date().addingTimeInterval(0.35)
        bargeInSuppressUntil = suppressUntil
        playbackIngress.setBargeInSuppression(until: suppressUntil)
        assistantState = .listening
        playbackLevel = 0
        audioEngine.isAssistantSpeaking = false
        audioEngine.flushPlayback()
        sendControl(DuplexVoiceControlEvent.bargeInJSON(epoch: epoch))
    }

    func stop(notifyFallback: Bool = false) {
        receiveTask?.cancel()
        receiveTask = nil
        pendingLocationTask?.cancel()
        pendingLocationTask = nil
        lateLocationTask?.cancel()
        lateLocationTask = nil
        locationRefreshTask?.cancel()
        locationRefreshTask = nil
        locationCancellable?.cancel()
        locationCancellable = nil
        lastSentLocation = nil
        audioTransport.detach()
        if let ws = webSocket {
            let stopText = DuplexVoiceControlEvent.sessionStopJSON()
            ws.send(.string(stopText)) { _ in
                ws.cancel(with: .normalClosure, reason: nil)
            }
            webSocket = nil
        }
        audioEngine.stop()
        audioEngine.isMuted = false
        hardwareAECActive = false
        workerControlsAssistantState = false
        bargeInSuppressUntil = nil
        playbackIngress.reset()
        micLevel = 0
        playbackLevel = 0
        capturedFrameCount = 0
        isMuted = false
        isAudioInterrupted = false
        assistantState = .listening
        activeDelegation = nil
        if !notifyFallback {
            onFallbackCallback = nil
            mode = .idle
        }
    }

    // MARK: - Internal transport & event handling

    private enum InitialLocationOutcome: Sendable {
        case resolved(CantripClientLocation?)
        case timedOut
    }

    private func awaitInitialLocation(
        _ task: Task<CantripClientLocation?, Never>,
        budget: Duration
    ) async -> InitialLocationOutcome {
        await withTaskGroup(of: InitialLocationOutcome.self) { group in
            group.addTask {
                .resolved(await task.value)
            }
            group.addTask {
                try? await Task.sleep(for: budget)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
    }

    private func observeLiveLocationUpdates(for activeSessionID: String) {
        locationCancellable = CantripLocationSharing.shared.$latestLocation
            .dropFirst()
            .sink { [weak self] location in
                guard let self, self.mode.isLiveDuplex, self.sessionID == activeSessionID else { return }
                if let location {
                    self.sendClientLocationIfChanged(location)
                } else if !CantripLocationSharing.shared.isEnabled, self.lastSentLocation != nil {
                    self.lastSentLocation = nil
                    self.sendControl(DuplexVoiceControlEvent.clientLocationJSON(nil))
                }
            }

        locationRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(90))
                guard let self, !Task.isCancelled, self.mode.isLiveDuplex, self.sessionID == activeSessionID else { return }
                guard CantripLocationSharing.shared.isEnabled, CantripLocationSharing.shared.isPrecise else { continue }
                if let fresh = await CantripLocationSharing.provider() {
                    self.sendClientLocationIfChanged(fresh)
                }
            }
        }
    }

    private func sendClientLocationIfChanged(_ location: CantripClientLocation) {
        guard location != lastSentLocation else { return }
        lastSentLocation = location
        sendControl(DuplexVoiceControlEvent.clientLocationJSON(location.jsonObject))
    }

    private func activateFallback(_ reason: String) {
        let cb = onFallbackCallback
        stop(notifyFallback: true)
        mode = .fallbackOnDevice(reason: reason)
        cb?()
    }

    /// Tells the Mac what happened on the screen (a step tapped, a timer started or finished).
    func sendScreenMessage(_ object: [String: Any]) {
        guard mode.isLiveDuplex, let json = DuplexVoiceControlEvent.encodeJSON(object) else { return }
        sendControl(json)
    }

    /// Says `text` for the user (a button on a display): stops what is being spoken, then asks.
    func say(_ text: String) {
        guard mode.isLiveDuplex else { return }
        if assistantState == .speaking { triggerBargeIn() }
        sendScreenMessage(["type": "display.say", "text": text])
    }

    private func sendControl(_ json: String) {
        controlTextSender?(json)
        webSocket?.send(.string(json)) { _ in }
    }

    private func startDetachedReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveTask?.cancel()
        let ingress = playbackIngress
        let engine = audioEngine
        let skipAudio = skipAudioEngineForTests
        receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    ingress.markInboundActivity()
                    switch message {
                    case .data(let data):
                        switch ingress.evaluateIncomingAudio(data) {
                        case .enqueue(let payload, let sampleRate, let flipToSpeaking):
                            if !skipAudio {
                                engine.enqueuePlayback(pcm16Data: payload, sampleRate: sampleRate)
                            }
                            if flipToSpeaking {
                                await MainActor.run { [weak self] in
                                    guard let self, self.webSocket === task else { return }
                                    self.assistantState = .speaking
                                    self.audioEngine.isAssistantSpeaking = true
                                }
                            }
                        case .drop(let clearPlaybackLevel):
                            if clearPlaybackLevel, ingress.shouldReportPlaybackLevel(interval: 0.075, forceZero: true) {
                                await MainActor.run { [weak self] in
                                    guard let self, self.webSocket === task else { return }
                                    self.playbackLevel = 0
                                }
                            }
                        }
                    case .string(let text):
                        if let event = DuplexVoiceControlEvent.parse(text) {
                            await MainActor.run { [weak self] in
                                guard let self, self.webSocket === task else { return }
                                self.handleControlEvent(event)
                            }
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled, self.mode.isLiveDuplex, self.webSocket === task else { return }
                        self.activateFallback("Studio duplex disconnected — switched to on-device voice.")
                    }
                    return
                }
            }
        }
    }

    /// Exposed internally for unit testing incoming audio packet state & barge-in gating.
    func handleIncomingAudio(_ data: Data) {
        guard let packet = DuplexVoiceAudioPacket.decode(data),
              packet.codec == .pcm16 else { return }
        if let until = bargeInSuppressUntil {
            if Date() < until { return }
            bargeInSuppressUntil = nil
        }
        let rms = DuplexPCMHelper.rms(ofPCM16: packet.payload)
        // Full-duplex models (e.g. Moshi) stream continuous frames even while silent/listening.
        // Never flip to `.speaking` on silent frames—doing so triggers false barge-in loops
        // whenever the user speaks. Trust worker `assistant.state` when present; otherwise require speech RMS.
        if !workerControlsAssistantState, rms >= DuplexPCMHelper.speechActivityRMSThreshold, assistantState != .speaking {
            assistantState = .speaking
            audioEngine.isAssistantSpeaking = true
        }
        if assistantState != .speaking, rms < DuplexPCMHelper.idleSilenceRMSThreshold {
            playbackLevel = 0
            return
        }
        if !skipAudioEngineForTests {
            audioEngine.enqueuePlayback(pcm16Data: packet.payload, sampleRate: packet.sampleRate)
        }
    }

    /// Exposed internally for unit testing control-event transitions deterministically.
    func handleControlEvent(_ event: DuplexVoiceControlEvent) {
        switch event {
        case .sessionReady(_, let model, _, let readyEpoch):
            guard !mode.isFallback else { return }
            mode = .liveDuplex(model: model)
            epoch = max(epoch, readyEpoch)
        case .transcriptDelta(let role, let text, let isFinal, _):
            if role == "user" {
                userTranscript = isFinal ? text : (userTranscript.isEmpty ? text : text)
            } else {
                assistantTranscript = text
            }
        case .assistantState(let rawState, let stateEpoch):
            workerControlsAssistantState = true
            if stateEpoch >= epoch, let parsed = AssistantState(rawValue: rawState) {
                bargeInSuppressUntil = nil
                assistantState = parsed
                audioEngine.isAssistantSpeaking = (parsed == .speaking)
                playbackIngress.setWorkerAssistantState(speaking: parsed == .speaking)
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
        case .screen(let json):
            onScreenEvent?(json)
        case .watchSurface, .watchSurfaceState, .watchSurfaceRemove, .pong, .unknown:
            break
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch authorizationClient.microphoneStatus() {
        case .authorized:
            return true
        case .denied:
            return false
        case .notDetermined:
            guard authorizationClient.allowsInteractivePrompts(),
                  !hasAttemptedMicrophonePrompt else {
                return false
            }
            hasAttemptedMicrophonePrompt = true
            return await authorizationClient.requestMicrophoneAccess()
        }
    }
}
