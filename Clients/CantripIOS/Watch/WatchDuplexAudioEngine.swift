import AVFoundation
import Foundation
import OSLog

// watchOS full-duplex audio engine using AVAudioSession + AVAudioEngine with hardware voice
// processing (AVAudioSinkNode on VoiceProcessingIO) and a self-healing capture fallback chain:
//   sink+vpio -> tap+vpio -> tap+voiceChat -> tap+default (matching WatchRecorder).
//
// Per Apple TN3135, watchOS requires asynchronous `AVAudioSession.activate(options:completionHandler:)`
// and active audio streaming BEFORE opening a `URLSessionWebSocketTask` on real Watch hardware.
// On real watchOS hardware, async `activate(options:)` can bring up the speaker route without
// attaching a microphone input (`currentRoute.inputs.isEmpty`, i.e. `none->Speaker`); after async
// activation we verify `currentRoute.inputs` and explicitly call `setActive(true)` / re-activate
// when empty, backed by a ~1.5 s zero-frame & digital-silence watchdog that escalates automatically.
// Uses shared DuplexBargeInDetector, DuplexCaptureSilenceWatchdog, DuplexPCMHelper, and
// DuplexPCMResampler from Shared/DuplexVoiceCore.swift.

struct WatchAudioRouteSnapshot: Equatable, Sendable {
    let inputs: [String]
    let outputs: [String]
    let isInputAvailable: Bool

    var hasInputs: Bool { !inputs.isEmpty }
    var inputsSummary: String { inputs.isEmpty ? "none" : inputs.joined(separator: ",") }
    var outputsSummary: String { outputs.isEmpty ? "none" : outputs.joined(separator: ",") }
    var routeSummary: String { "\(inputsSummary)->\(outputsSummary)" }
    var primaryOutputName: String { outputs.first ?? "Audio" }
}

struct WatchAudioStartedFormats: Equatable, Sendable {
    let outputChannelCount: Int
    let outputSampleRate: Int
    let outputCommonFormatRaw: UInt
    let outputInterleaved: Bool
    let hwChannelCount: Int
    let hwSampleRate: Int
    let hardwareAECEnabled: Bool
    let voiceProcessingDegraded: Bool

    var outFormatDescription: String {
        "\(outputChannelCount)ch/\(outputSampleRate)Hz/cf\(outputCommonFormatRaw)/int\(outputInterleaved ? 1 : 0)"
    }

    var hwFormatDescription: String {
        "\(hwChannelCount)ch/\(hwSampleRate)Hz"
    }
}

protocol WatchDuplexAudioBackend: AnyObject {
    var isEngineRunning: Bool { get }
    func routeSnapshot() -> WatchAudioRouteSnapshot
    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws
    func setPrefersNoInterruptionsFromSystemAlerts(_ prefers: Bool)
    func activateSessionAsync() async throws
    func setSessionActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    func startGraph(
        strategy: WatchDuplexAudioEngine.CaptureStrategy,
        playbackSampleRate: Double,
        onCapturedMono: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> WatchAudioStartedFormats
    func teardownGraph()
    func pauseGraph()
    func schedulePlayback(buffer: AVAudioPCMBuffer, resetPlayer: Bool, completion: @escaping () -> Void)
    func flushPlayback(resumeIfRunning: Bool)
    func installObservers(
        onConfigChange: @escaping () -> Void,
        onRouteChange: @escaping (AVAudioSession.RouteChangeReason) -> Void,
        onInterruptionBegan: @escaping () -> Void,
        onInterruptionEnded: @escaping (Bool) -> Void,
        onMediaReset: @escaping () -> Void
    )
    func removeObservers()
}

extension WatchDuplexAudioBackend {
    func setPrefersNoInterruptionsFromSystemAlerts(_ prefers: Bool) {}
}

private final class LiveWatchDuplexAudioBackend: WatchDuplexAudioBackend {
    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch",
        category: "duplex-audio"
    )

    private var engine: AVAudioEngine?
    private var sinkNode: AVAudioSinkNode?
    private var playerNode: AVAudioPlayerNode?
    private var configChangeObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var deactivationObserver: NSObjectProtocol?
    private var resumptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?

    var isEngineRunning: Bool {
        engine?.isRunning == true
    }

    func routeSnapshot() -> WatchAudioRouteSnapshot {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        return WatchAudioRouteSnapshot(
            inputs: route.inputs.map(\.portType.rawValue),
            outputs: route.outputs.map(\.portType.rawValue),
            isInputAvailable: session.isInputAvailable
        )
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        try AVAudioSession.sharedInstance().setCategory(category, mode: mode, options: options)
    }

    func setPrefersNoInterruptionsFromSystemAlerts(_ prefers: Bool) {
        do {
            try AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(prefers)
        } catch {
            Self.log.notice(
                "watchOS setPrefersNoInterruptionsFromSystemAlerts(\(prefers)) failed: \(error.localizedDescription, privacy: .public)"
            )
        }
    }

    func activateSessionAsync() async throws {
        let session = AVAudioSession.sharedInstance()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            session.activate(options: []) { activated, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if !activated {
                    continuation.resume(throwing: CantripWatchError.recordingFailed)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func setSessionActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        try AVAudioSession.sharedInstance().setActive(active, options: options)
    }

    func startGraph(
        strategy: WatchDuplexAudioEngine.CaptureStrategy,
        playbackSampleRate: Double,
        onCapturedMono: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> WatchAudioStartedFormats {
        teardownGraph()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let player = AVAudioPlayerNode()

        // Enable Apple hardware voice processing (AEC + AGC + noise suppression) on the stopped
        // engine BEFORE reading input formats or connecting graph nodes.
        let hardwareAECEnabled: Bool
        let voiceProcessingDegraded: Bool
        if strategy.wantsVoiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.isVoiceProcessingInputMuted = false
                input.isVoiceProcessingAGCEnabled = true
                hardwareAECEnabled = true
                voiceProcessingDegraded = false
            } catch {
                hardwareAECEnabled = false
                voiceProcessingDegraded = true
                Self.log.notice(
                    "watchOS voice processing unavailable for \(strategy.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        } else {
            hardwareAECEnabled = false
            voiceProcessingDegraded = true
        }

        guard let playFloat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: playbackSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw CantripWatchError.recordingFailed
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFloat)
        // Explicitly wire mainMixerNode -> outputNode with automatic format negotiation so VPIO
        // input/output formats stay consistent after voice processing is toggled.
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        let inputFormat = input.outputFormat(forBus: 0)
        let hwInputFormat = input.inputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(
                domain: "WatchDuplexAudioEngine",
                code: -3,
                userInfo: [
                    NSLocalizedDescriptionKey: "Watch microphone input format invalid (\(inputFormat.channelCount)ch @ \(Int(inputFormat.sampleRate))Hz).",
                ]
            )
        }

        self.engine = engine
        self.playerNode = player

        if strategy.usesSinkNode {
            let capturedFormat = inputFormat
            let sink = AVAudioSinkNode { _, frameCount, audioBufferList in
                guard let mono = DuplexPCMResampler.extractMonoFloat32(
                    from: audioBufferList,
                    frameCount: frameCount,
                    format: capturedFormat
                ) else { return noErr }
                onCapturedMono(mono)
                return noErr
            }
            engine.attach(sink)
            engine.connect(input, to: sink, format: inputFormat)
            self.sinkNode = sink
        } else {
            let tapFormat: AVAudioFormat? = strategy.wantsVoiceProcessing ? nil : inputFormat
            let tapFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate * 0.02)))
            input.installTap(onBus: 0, bufferSize: tapFrames, format: tapFormat) { buffer, _ in
                guard let mono = DuplexPCMResampler.extractMonoFloat32(from: buffer) else { return }
                onCapturedMono(mono)
            }
        }

        do {
            engine.prepare()
            try engine.start()
            player.play()
        } catch {
            teardownGraph()
            throw error
        }

        return WatchAudioStartedFormats(
            outputChannelCount: Int(inputFormat.channelCount),
            outputSampleRate: Int(inputFormat.sampleRate),
            outputCommonFormatRaw: inputFormat.commonFormat.rawValue,
            outputInterleaved: inputFormat.isInterleaved,
            hwChannelCount: Int(hwInputFormat.channelCount),
            hwSampleRate: Int(hwInputFormat.sampleRate),
            hardwareAECEnabled: hardwareAECEnabled,
            voiceProcessingDegraded: voiceProcessingDegraded
        )
    }

    func teardownGraph() {
        if let engine {
            if sinkNode == nil {
                engine.inputNode.removeTap(onBus: 0)
            }
            if let sink = sinkNode {
                engine.disconnectNodeInput(sink)
                engine.detach(sink)
            }
            playerNode?.stop()
            engine.stop()
        }
        sinkNode = nil
        playerNode = nil
        engine = nil
    }

    func pauseGraph() {
        playerNode?.pause()
        engine?.pause()
    }

    func schedulePlayback(buffer: AVAudioPCMBuffer, resetPlayer: Bool, completion: @escaping () -> Void) {
        guard let engine, engine.isRunning, let player = playerNode else { return }
        if resetPlayer {
            player.stop()
            player.reset()
        }
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer) {
            completion()
        }
    }

    func flushPlayback(resumeIfRunning: Bool) {
        guard let player = playerNode else { return }
        player.stop()
        player.reset()
        if resumeIfRunning, engine?.isRunning == true {
            player.play()
        }
    }

    func installObservers(
        onConfigChange: @escaping () -> Void,
        onRouteChange: @escaping (AVAudioSession.RouteChangeReason) -> Void,
        onInterruptionBegan: @escaping () -> Void,
        onInterruptionEnded: @escaping (Bool) -> Void,
        onMediaReset: @escaping () -> Void
    ) {
        removeObservers()
        let nc = NotificationCenter.default
        if let engine {
            configChangeObserver = nc.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { _ in
                onConfigChange()
            }
        }
        let session = AVAudioSession.sharedInstance()
        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
            onRouteChange(reason)
        }
        if #available(watchOS 27.0, *) {
            deactivationObserver = nc.addObserver(
                forName: AVAudioSession.didBecomeInactiveNotification,
                object: session,
                queue: nil
            ) { notification in
                guard let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                    as? AVAudioSession.DeactivationContext,
                    context.source == .system
                else { return }
                onInterruptionBegan()
            }
            resumptionObserver = nc.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: session,
                queue: nil
            ) { notification in
                let context = notification.userInfo?[AVAudioSession.resumptionContextKey]
                    as? AVAudioSession.ResumptionContext
                let shouldResume = (context?.recommendation == .shouldResume)
                onInterruptionEnded(shouldResume)
            }
        } else {
            interruptionObserver = nc.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: nil
            ) { notification in
                guard let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
                switch type {
                case .began:
                    onInterruptionBegan()
                case .ended:
                    let optsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume)
                    onInterruptionEnded(shouldResume)
                @unknown default:
                    break
                }
            }
        }
        mediaResetObserver = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { _ in
            onMediaReset()
        }
    }

    func removeObservers() {
        let nc = NotificationCenter.default
        if let configChangeObserver { nc.removeObserver(configChangeObserver) }
        if let routeObserver { nc.removeObserver(routeObserver) }
        if let interruptionObserver { nc.removeObserver(interruptionObserver) }
        if let deactivationObserver { nc.removeObserver(deactivationObserver) }
        if let resumptionObserver { nc.removeObserver(resumptionObserver) }
        if let mediaResetObserver { nc.removeObserver(mediaResetObserver) }
        configChangeObserver = nil
        routeObserver = nil
        interruptionObserver = nil
        deactivationObserver = nil
        resumptionObserver = nil
        mediaResetObserver = nil
    }
}

final class WatchDuplexAudioEngine {
    enum CaptureStrategy: String, CaseIterable, Equatable, Sendable {
        /// Primary: AVAudioSinkNode directly on VoiceProcessingIO inputNode (.playAndRecord, .voiceChat).
        case sinkVoiceProcessing = "sink+vpio"
        /// Fallback 1: installTap(format: nil) on VoiceProcessingIO inputNode (.playAndRecord, .voiceChat).
        case tapVoiceProcessing = "tap+vpio"
        /// Fallback 2: AVAudioSession(.playAndRecord, mode: .voiceChat) without VPIO + installTap.
        case tapVoiceChat = "tap+voiceChat"
        /// Fallback 3: AVAudioSession(.playAndRecord, mode: .default) without VPIO (matches WatchRecorder).
        case tapDefault = "tap+default"

        var nextFallback: CaptureStrategy? {
            switch self {
            case .sinkVoiceProcessing: return .tapVoiceProcessing
            case .tapVoiceProcessing: return .tapVoiceChat
            case .tapVoiceChat: return .tapDefault
            case .tapDefault: return nil
            }
        }

        var wantsVoiceProcessing: Bool {
            self == .sinkVoiceProcessing || self == .tapVoiceProcessing
        }

        var usesSinkNode: Bool {
            self == .sinkVoiceProcessing
        }

        var sessionMode: AVAudioSession.Mode {
            switch self {
            case .sinkVoiceProcessing, .tapVoiceProcessing, .tapVoiceChat:
                return .voiceChat
            case .tapDefault:
                return .default
            }
        }

        var sessionOptions: AVAudioSession.CategoryOptions {
            switch self {
            case .sinkVoiceProcessing, .tapVoiceProcessing, .tapVoiceChat:
                return [.allowBluetoothHFP]
            case .tapDefault:
                return []
            }
        }
    }

    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes
    /// 120 coalesced buffers (~4.8 s @ 40 ms chunks) so multi-sentence replies and Watch
    /// Wi-Fi/LTE jitter never prematurely reset AVAudioPlayerNode and skip mid-sentence speech.
    private static let maxQueuedPlaybackBuffers = 120
    private static let playbackPreRollFrames = 4   // 80 ms client jitter cushion on start/underrun
    private static let playbackCoalesceFrames = 2  // 40 ms coalesced playback chunks (25 Hz vs 50 Hz)
    private static let playbackTailFlushDelay: TimeInterval = 0.065
    private static let defaultWatchdogInterval: TimeInterval = 1.5
    /// watchOS revokes the TN3135 audio-session low-level networking grant ~34–36 s after
    /// `AVAudioSession.activate(options:completionHandler:)`, silently black-holing open
    /// WebSockets even while audio is actively streaming. Renewing every 24 s resets the
    /// grant in-place without interrupting `AVAudioEngine` or open connections.
    private static let defaultSessionRenewalInterval: TimeInterval = 24.0
    private static let defaultInterruptionProbeDelays: [TimeInterval] = [1.2, 2.5, 5.0]
    private static let recoveryDelays: [TimeInterval] = [0.0, 0.15, 0.4, 1.0]
    private static let maxBufferedTelemetry = 32
    /// Calibrated for Apple Watch's ~1 cm speaker-to-mic enclosure: human voice on Watch hits
    /// ~0.17–0.29 RMS while brief notification pings/speaker transients stay shorter or softer.
    private static let aecActiveBargeInRMS: Float = 0.075
    private static let aecActiveBargeInFrames: Int = 5
    private static let aecActiveBargeInCooldown: Int = 20
    private static let aecDegradedBargeInRMS: Float = 0.14
    private static let aecDegradedBargeInFrames: Int = 8
    private static let aecDegradedBargeInCooldown: Int = 25

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool, String) -> Void)?
    var onCaptureFailed: ((String) -> Void)?

    private let telemetryLock = NSLock()
    private var _onTelemetry: ((String, String, String) -> Void)?
    private var bufferedTelemetry: [(String, String, String)] = []

    var onTelemetry: ((String, String, String) -> Void)? {
        get {
            telemetryLock.lock()
            defer { telemetryLock.unlock() }
            return _onTelemetry
        }
        set {
            telemetryLock.lock()
            _onTelemetry = newValue
            let pending: [(String, String, String)]
            if newValue != nil {
                pending = bufferedTelemetry
                bufferedTelemetry.removeAll(keepingCapacity: false)
            } else {
                pending = []
            }
            telemetryLock.unlock()

            if let handler = newValue {
                for (event, strategy, detail) in pending {
                    handler(event, strategy, detail)
                }
            }
        }
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "duplex-audio")

    private let backend: WatchDuplexAudioBackend
    private let watchdogInterval: TimeInterval
    private let sessionRenewalInterval: TimeInterval
    private let interruptionProbeDelays: [TimeInterval]
    private let audioQueue = DispatchQueue(label: "com.cantrip.watch.duplex-audio", qos: .userInteractive)
    private let pcmResampler: DuplexPCMResampler
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector(
        rmsThreshold: WatchDuplexAudioEngine.aecActiveBargeInRMS,
        requiredConsecutiveFrames: WatchDuplexAudioEngine.aecActiveBargeInFrames,
        cooldownFrames: WatchDuplexAudioEngine.aecActiveBargeInCooldown
    )
    private var silenceWatchdog: DuplexCaptureSilenceWatchdog
    private var playbackAccumulator = DuplexPlaybackBufferAccumulator(
        preRollFrames: WatchDuplexAudioEngine.playbackPreRollFrames,
        coalesceFrames: WatchDuplexAudioEngine.playbackCoalesceFrames
    )
    private var playbackTailFlushWorkItem: DispatchWorkItem?
    private var queuedPlaybackBuffers = 0
    private var segmentGeneration: Int = 0
    private var buffersInCurrentSegment: Int = 0
    private var convertDropsInCurrentSegment: Int = 0
    private var reportedFirstFrameInSegment = false
    private var reportedHealthInSegment = false
    private var watchdogWorkItem: DispatchWorkItem?
    private var recoveryWorkItem: DispatchWorkItem?
    private var interruptionProbeWorkItem: DispatchWorkItem?
    private var sessionRenewalTask: Task<Void, Never>?
    private var transitionTask: Task<Void, Never>?
    private var sessionRenewalCount: Int = 0

    private let stateLock = NSLock()
    private var _isRunning = false
    private var _isMuted = false
    private var _isAssistantSpeaking = false
    private var _isInterrupted = false
    private var _runToken: Int = 0
    private var _activeStrategy: CaptureStrategy = .sinkVoiceProcessing
    private var _hardwareAECEnabled = false
    private var _voiceProcessingDegraded = false

    convenience init() {
        self.init(
            backend: LiveWatchDuplexAudioBackend(),
            watchdogInterval: Self.defaultWatchdogInterval,
            midCallZeroFrameLimit: DuplexCaptureSilenceWatchdog().midCallZeroFrameLimit,
            sessionRenewalInterval: Self.defaultSessionRenewalInterval,
            interruptionProbeDelays: Self.defaultInterruptionProbeDelays
        )
    }

    init(
        backend: WatchDuplexAudioBackend,
        watchdogInterval: TimeInterval = WatchDuplexAudioEngine.defaultWatchdogInterval,
        midCallZeroFrameLimit: Int = DuplexCaptureSilenceWatchdog().midCallZeroFrameLimit,
        sessionRenewalInterval: TimeInterval = WatchDuplexAudioEngine.defaultSessionRenewalInterval,
        interruptionProbeDelays: [TimeInterval] = WatchDuplexAudioEngine.defaultInterruptionProbeDelays
    ) {
        self.backend = backend
        self.watchdogInterval = watchdogInterval
        self.sessionRenewalInterval = sessionRenewalInterval
        self.interruptionProbeDelays = interruptionProbeDelays
        self.silenceWatchdog = DuplexCaptureSilenceWatchdog(midCallZeroFrameLimit: midCallZeroFrameLimit)
        self.pcmResampler = DuplexPCMResampler(targetSampleRate: Double(DuplexVoiceAudioPacket.defaultSampleRate))
    }

    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _isRunning
    }

    var isMuted: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isMuted }
        set { stateLock.lock(); _isMuted = newValue; stateLock.unlock() }
    }

    var isAssistantSpeaking: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _isAssistantSpeaking }
        set {
            stateLock.lock()
            _isAssistantSpeaking = newValue
            if !newValue { bargeInDetector.reset() }
            stateLock.unlock()
        }
    }

    var currentStrategy: CaptureStrategy {
        stateLock.lock(); defer { stateLock.unlock() }; return _activeStrategy
    }

    var hardwareAECEnabled: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _hardwareAECEnabled
    }

    var voiceProcessingDegraded: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _voiceProcessingDegraded
    }

    var activeAudioModeLabel: String {
        currentStrategy.rawValue
    }

    var currentInputsSummary: String {
        backend.routeSnapshot().inputsSummary
    }

    var currentRouteSummary: String {
        backend.routeSnapshot().routeSummary
    }

    /// Asynchronously activates watchOS `AVAudioSession` (`activate(options:completionHandler:)`)
    /// and starts `AVAudioEngine` using the multi-strategy fallback chain (`sink+vpio` -> `tap+vpio`
    /// -> `tap+voiceChat` -> `tap+default`), verifying active mic input so low-level WebSocket
    /// networking is unlocked per TN3135 and real Watch hardware streams mic frames cleanly.
    func start() async throws {
        stateLock.lock()
        guard !_isRunning else {
            _isMuted = false
            stateLock.unlock()
            return
        }
        _isRunning = true
        _isMuted = false
        _isInterrupted = false
        _runToken += 1
        let runToken = _runToken
        _activeStrategy = .sinkVoiceProcessing
        _hardwareAECEnabled = false
        _voiceProcessingDegraded = false
        bargeInDetector.reset()
        stateLock.unlock()

        clearBufferedTelemetry()

        do {
            try await startWithFallbackChain(
                startingAt: .sinkVoiceProcessing,
                resetSession: false,
                runToken: runToken
            )
            startSessionRenewalLoop(runToken: runToken)
        } catch {
            stop()
            throw error
        }
    }

    /// Renews the watchOS TN3135 audio-session network grant in-place without disturbing
    /// `AVAudioEngine` capture/playback or open WebSockets.
    func renewNetworkGrant() async {
        guard isRunning, !isInterrupted else { return }
        do {
            try await backend.activateSessionAsync()
            audioQueue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self.sessionRenewalCount += 1
                let count = self.sessionRenewalCount
                if count == 1 || count % 4 == 0 {
                    self.emitTelemetry(
                        event: "session_renewed",
                        strategy: self.currentStrategy.rawValue,
                        detail: "count=\(count) running=\(self.backend.isEngineRunning)"
                    )
                }
            }
        } catch {
            emitTelemetry(
                event: "session_renew_failed",
                strategy: currentStrategy.rawValue,
                detail: "err=\(error.localizedDescription)"
            )
        }
    }

    /// Recovers immediately if watchOS paused the audio engine for a notification banner and
    /// never delivered a resumption callback before the Watch returned to foreground active state.
    func resumeFromInterruptionIfNeeded() {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            let token = self.currentRunToken
            if self.isInterrupted {
                self.interruptionProbeWorkItem?.cancel()
                self.interruptionProbeWorkItem = nil
                self.stateLock.lock()
                self._isInterrupted = false
                self.stateLock.unlock()
                self.emitTelemetry(
                    event: "interruption_manual_resume",
                    strategy: self.currentStrategy.rawValue,
                    detail: "reason=scene_active"
                )
                self.scheduleRecovery(reason: "scene_active_resume", attempt: 0, runToken: token)
            } else if !self.backend.isEngineRunning, self.recoveryWorkItem == nil, self.transitionTask == nil {
                self.scheduleRecovery(reason: "scene_active_stopped", attempt: 0, runToken: token)
            }
        }
    }

    func enqueuePlayback(pcm16Data: Data, sampleRate incomingRate: Int = DuplexVoiceAudioPacket.defaultSampleRate) {
        guard isRunning, !pcm16Data.isEmpty else { return }
        let level = DuplexPCMHelper.rms(ofPCM16: pcm16Data)
        onPlaybackLevel?(level)
        let rate = Double(incomingRate > 0 ? incomingRate : DuplexVoiceAudioPacket.defaultSampleRate)
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self.isInterrupted else { return }
            guard let frameBuffer = DuplexPCMResampler.playbackBuffer(
                fromPCM16: pcm16Data,
                sourceSampleRate: rate,
                targetSampleRate: self.sampleRate
            ) else { return }
            if let ready = self.playbackAccumulator.append(frameBuffer, queuedBuffers: self.queuedPlaybackBuffers) {
                self.schedulePlaybackBufferLocked(ready)
            }
            self.schedulePlaybackTailFlushLocked()
        }
    }

    private func schedulePlaybackBufferLocked(_ buffer: AVAudioPCMBuffer) {
        let resetPlayer = queuedPlaybackBuffers >= Self.maxQueuedPlaybackBuffers
        if resetPlayer {
            queuedPlaybackBuffers = 0
            emitTelemetry(
                event: "playback_overflow_reset",
                strategy: currentStrategy.rawValue,
                detail: "limit=\(Self.maxQueuedPlaybackBuffers)"
            )
        }
        queuedPlaybackBuffers += 1
        backend.schedulePlayback(buffer: buffer, resetPlayer: resetPlayer) { [weak self] in
            self?.audioQueue.async {
                guard let self else { return }
                self.queuedPlaybackBuffers = max(0, self.queuedPlaybackBuffers - 1)
            }
        }
    }

    private func schedulePlaybackTailFlushLocked() {
        playbackTailFlushWorkItem?.cancel()
        playbackTailFlushWorkItem = nil
        guard !playbackAccumulator.isEmpty else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, !self.isInterrupted else { return }
            self.playbackTailFlushWorkItem = nil
            if let remaining = self.playbackAccumulator.drain() {
                self.schedulePlaybackBufferLocked(remaining)
            }
        }
        playbackTailFlushWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + Self.playbackTailFlushDelay, execute: item)
    }

    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            self.playbackTailFlushWorkItem?.cancel()
            self.playbackTailFlushWorkItem = nil
            self.playbackAccumulator.reset()
            self.queuedPlaybackBuffers = 0
            self.backend.flushPlayback(resumeIfRunning: !self.isInterrupted)
            self.onPlaybackLevel?(0)
        }
    }

    func stop() {
        stateLock.lock()
        let wasRunning = _isRunning
        _isRunning = false
        _isMuted = false
        _isAssistantSpeaking = false
        _isInterrupted = false
        _runToken += 1
        _hardwareAECEnabled = false
        _voiceProcessingDegraded = false
        bargeInDetector.reset()
        stateLock.unlock()

        audioQueue.sync {
            self.watchdogWorkItem?.cancel()
            self.watchdogWorkItem = nil
            self.recoveryWorkItem?.cancel()
            self.recoveryWorkItem = nil
            self.interruptionProbeWorkItem?.cancel()
            self.interruptionProbeWorkItem = nil
            self.sessionRenewalTask?.cancel()
            self.sessionRenewalTask = nil
            self.sessionRenewalCount = 0
            self.transitionTask?.cancel()
            self.transitionTask = nil
            self.segmentGeneration += 1
            self.backend.removeObservers()
            self.teardownEngineLocked()
        }

        clearBufferedTelemetry()

        if wasRunning {
            backend.setPrefersNoInterruptionsFromSystemAlerts(false)
            try? backend.setSessionActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Session & Strategy Lifecycle

    private var isInterrupted: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _isInterrupted
    }

    private var currentRunToken: Int {
        stateLock.lock(); defer { stateLock.unlock() }; return _runToken
    }

    private func isRunTokenCurrent(_ token: Int) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _isRunning && _runToken == token
    }

    private func startSessionRenewalLoop(runToken: Int) {
        let interval = sessionRenewalInterval
        guard interval > 0 else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken) else { return }
            self.sessionRenewalTask?.cancel()
            self.sessionRenewalCount = 0
            self.sessionRenewalTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(interval))
                    guard !Task.isCancelled, let self, self.isRunTokenCurrent(runToken) else { return }
                    if self.isInterrupted { continue }
                    await self.renewNetworkGrant()
                }
            }
        }
    }

    private func emitTelemetry(event: String, strategy: String, detail: String) {
        telemetryLock.lock()
        let handler = _onTelemetry
        if handler == nil {
            if bufferedTelemetry.count >= Self.maxBufferedTelemetry {
                bufferedTelemetry.removeFirst()
            }
            bufferedTelemetry.append((event, strategy, detail))
        }
        telemetryLock.unlock()
        handler?(event, strategy, detail)
    }

    private func clearBufferedTelemetry() {
        telemetryLock.lock()
        bufferedTelemetry.removeAll(keepingCapacity: false)
        telemetryLock.unlock()
    }

    private func startWithFallbackChain(
        startingAt initial: CaptureStrategy,
        resetSession: Bool,
        runToken: Int
    ) async throws {
        var candidate: CaptureStrategy? = initial
        var lastError: Error?
        var shouldResetSession = resetSession
        while let strategy = candidate {
            guard isRunTokenCurrent(runToken) else { return }
            do {
                try await configureAndStartStrategy(
                    strategy,
                    resetSession: shouldResetSession,
                    runToken: runToken
                )
                return
            } catch {
                lastError = error
                emitTelemetry(
                    event: "start_failed",
                    strategy: strategy.rawValue,
                    detail: "err=\(error.localizedDescription)"
                )
                candidate = strategy.nextFallback
                shouldResetSession = true
            }
        }
        throw lastError ?? CantripWatchError.recordingFailed
    }

    private func configureAudioSessionAsync(
        for strategy: CaptureStrategy,
        resetSession: Bool
    ) async throws -> String {
        if resetSession {
            try? backend.setSessionActive(false, options: [])
        }

        try backend.setCategory(.playAndRecord, mode: strategy.sessionMode, options: strategy.sessionOptions)
        // Tell watchOS not to interrupt live duplex speech with notification chimes or system alerts.
        backend.setPrefersNoInterruptionsFromSystemAlerts(true)
        // TN3135: always activate asynchronously so watchOS unlocks URLSessionWebSocketTask.
        try await backend.activateSessionAsync()

        var activationNote = "async"
        var route = backend.routeSnapshot()
        if !route.hasInputs {
            Self.log.notice(
                "watchOS async activate left inputs empty for \(strategy.rawValue, privacy: .public) (route=\(route.routeSummary, privacy: .public)); forcing setActive(true)"
            )
            do {
                try backend.setSessionActive(true, options: [])
                activationNote = "async+setActive"
            } catch {
                Self.log.notice(
                    "watchOS setActive(true) after async activate failed for \(strategy.rawValue, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
            route = backend.routeSnapshot()
        }

        if !route.hasInputs {
            // One clean deactivate -> configure -> setActive(true) -> async activate recycle to
            // nudge watchOS into attaching the microphone route while keeping TN3135 intact.
            try? backend.setSessionActive(false, options: [])
            try backend.setCategory(.playAndRecord, mode: strategy.sessionMode, options: strategy.sessionOptions)
            try? backend.setSessionActive(true, options: [])
            try await backend.activateSessionAsync()
            if !backend.routeSnapshot().hasInputs {
                try? backend.setSessionActive(true, options: [])
            }
            activationNote = backend.routeSnapshot().hasInputs ? "async+recycle" : "async+noInput"
        }

        return activationNote
    }

    private func configureAndStartStrategy(
        _ strategy: CaptureStrategy,
        resetSession: Bool,
        runToken: Int
    ) async throws {
        // Tear down any previous graph and detach observers before reconfiguring AVAudioSession.
        let generation: Int = audioQueue.sync {
            self.watchdogWorkItem?.cancel()
            self.watchdogWorkItem = nil
            self.backend.removeObservers()
            self.teardownEngineLocked()
            self.segmentGeneration += 1
            self.buffersInCurrentSegment = 0
            self.convertDropsInCurrentSegment = 0
            self.reportedFirstFrameInSegment = false
            self.reportedHealthInSegment = false
            self.silenceWatchdog.reset()
            return self.segmentGeneration
        }

        let activationNote = try await configureAudioSessionAsync(for: strategy, resetSession: resetSession)
        guard isRunTokenCurrent(runToken), !isInterrupted else { return }

        var startError: Error?

        audioQueue.sync {
            guard self.isRunTokenCurrent(runToken), !self.isInterrupted, self.segmentGeneration == generation else {
                return
            }
            do {
                let formats = try self.backend.startGraph(
                    strategy: strategy,
                    playbackSampleRate: self.sampleRate
                ) { [weak self] mono in
                    self?.enqueueCapturedMono(mono, runToken: runToken, generation: generation)
                }

                var route = self.backend.routeSnapshot()
                var finalActNote = activationNote
                if !route.hasInputs {
                    try? self.backend.setSessionActive(true, options: [])
                    route = self.backend.routeSnapshot()
                    if route.hasInputs {
                        finalActNote += "+postStart"
                    }
                }

                self.stateLock.lock()
                self._activeStrategy = strategy
                self._hardwareAECEnabled = formats.hardwareAECEnabled
                self._voiceProcessingDegraded = formats.voiceProcessingDegraded
                self.bargeInDetector.rmsThreshold = formats.hardwareAECEnabled
                    ? Self.aecActiveBargeInRMS
                    : Self.aecDegradedBargeInRMS
                self.bargeInDetector.requiredConsecutiveFrames = formats.hardwareAECEnabled
                    ? Self.aecActiveBargeInFrames
                    : Self.aecDegradedBargeInFrames
                self.bargeInDetector.cooldownFrames = formats.hardwareAECEnabled
                    ? Self.aecActiveBargeInCooldown
                    : Self.aecDegradedBargeInCooldown
                self.bargeInDetector.reset()
                self.stateLock.unlock()

                self.installObserversLocked(runToken: runToken)
                self.scheduleCaptureWatchdogLocked(
                    runToken: runToken,
                    generation: generation,
                    strategy: strategy
                )

                let detail = "aec=\(formats.hardwareAECEnabled) inFmt=\(formats.outFormatDescription) hwFmt=\(formats.hwFormatDescription) inputs=\(route.inputsSummary) route=\(route.routeSummary) act=\(finalActNote)"
                Self.log.info(
                    "watchOS duplex audio active: strategy=\(strategy.rawValue, privacy: .public) \(detail, privacy: .public)"
                )
                // Emit strictly inside audioQueue before any queued capture callback or watchdog timer
                // can run so `started` always precedes `first_frame` and `watchdog_escalate`.
                self.emitTelemetry(event: "started", strategy: strategy.rawValue, detail: detail)
            } catch {
                startError = error
            }
        }

        if let startError { throw startError }
    }

    private func teardownEngineLocked() {
        playbackTailFlushWorkItem?.cancel()
        playbackTailFlushWorkItem = nil
        playbackAccumulator.reset()
        backend.teardownGraph()
        pcmResampler.reset()
        captureAccumulator.removeAll(keepingCapacity: false)
        queuedPlaybackBuffers = 0
    }

    // MARK: - Watchdog & Recovery

    private func scheduleCaptureWatchdogLocked(
        runToken: Int,
        generation: Int,
        strategy: CaptureStrategy
    ) {
        watchdogWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted, self.segmentGeneration == generation else {
                return
            }
            let muted = self.isMuted
            guard self.silenceWatchdog.isStalledAtStartup(muted: muted) else { return }

            let reason = self.silenceWatchdog.emittedFrames == 0 ? "zero_frames" : "zero_audio"
            let route = self.backend.routeSnapshot()
            let baseDetail = "reason=\(reason) frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) buffers=\(self.buffersInCurrentSegment) drops=\(self.convertDropsInCurrentSegment) running=\(self.backend.isEngineRunning) inputs=\(route.inputsSummary) route=\(route.routeSummary)"

            // Advance segmentGeneration immediately so stale capture callbacks cannot race escalation.
            self.segmentGeneration += 1
            self.watchdogWorkItem = nil

            if let next = strategy.nextFallback {
                let escalateDetail = "next=\(next.rawValue) \(baseDetail)"
                Self.log.notice(
                    "watchOS capture watchdog escalating \(strategy.rawValue, privacy: .public) -> \(next.rawValue, privacy: .public): \(baseDetail, privacy: .public)"
                )
                self.emitTelemetry(event: "watchdog_escalate", strategy: strategy.rawValue, detail: escalateDetail)
                self.launchEscalationLocked(to: next, runToken: runToken)
            } else {
                Self.log.error("watchOS capture watchdog exhausted at \(strategy.rawValue, privacy: .public): \(baseDetail, privacy: .public)")
                self.emitTelemetry(event: "watchdog_exhausted", strategy: strategy.rawValue, detail: baseDetail)
                self.onCaptureFailed?("Watch microphone didn't deliver audio — switched to voice turns.")
            }
        }
        watchdogWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + watchdogInterval, execute: item)
    }

    private func launchEscalationLocked(to next: CaptureStrategy, runToken: Int) {
        recoveryWorkItem?.cancel()
        recoveryWorkItem = nil
        transitionTask?.cancel()
        transitionTask = Task { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted else { return }
            do {
                try await self.startWithFallbackChain(startingAt: next, resetSession: true, runToken: runToken)
                guard self.isRunTokenCurrent(runToken) else { return }
                let route = self.backend.routeSnapshot()
                self.onRouteChanged?(self.hardwareAECEnabled, route.primaryOutputName)
            } catch {
                guard self.isRunTokenCurrent(runToken) else { return }
                self.emitTelemetry(
                    event: "watchdog_exhausted",
                    strategy: next.rawValue,
                    detail: "err=\(error.localizedDescription)"
                )
                self.onCaptureFailed?("Watch microphone capture unavailable — switched to voice turns.")
            }
        }
    }

    private func installObserversLocked(runToken: Int) {
        backend.installObservers(
            onConfigChange: { [weak self] in
                self?.scheduleRecovery(reason: "config_change", attempt: 0, runToken: runToken)
            },
            onRouteChange: { [weak self] reason in
                guard let self, self.isRunTokenCurrent(runToken) else { return }
                let needsRebuild = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override
                if needsRebuild {
                    self.scheduleRecovery(reason: "route_\(reason.rawValue)", attempt: 0, runToken: runToken)
                } else if reason == .categoryChange || reason == .routeConfigurationChange {
                    self.audioQueue.async { [weak self] in
                        guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted else { return }
                        if !self.backend.isEngineRunning {
                            self.scheduleRecovery(reason: "route_stopped_\(reason.rawValue)", attempt: 0, runToken: runToken)
                        }
                    }
                }
            },
            onInterruptionBegan: { [weak self] in
                guard let self else { return }
                self.audioQueue.async { [weak self] in
                    guard let self, self.isRunTokenCurrent(runToken) else { return }
                    self.stateLock.lock()
                    let alreadyInterrupted = self._isInterrupted
                    self._isInterrupted = true
                    self.stateLock.unlock()
                    guard !alreadyInterrupted else { return }
                    self.watchdogWorkItem?.cancel()
                    self.recoveryWorkItem?.cancel()
                    self.playbackTailFlushWorkItem?.cancel()
                    self.playbackTailFlushWorkItem = nil
                    self.playbackAccumulator.reset()
                    self.transitionTask?.cancel()
                    self.backend.pauseGraph()
                    self.emitTelemetry(event: "interrupted", strategy: self.currentStrategy.rawValue, detail: "began")
                    self.scheduleInterruptionAutoResumeProbeLocked(runToken: runToken, attempt: 0)
                }
            },
            onInterruptionEnded: { [weak self] shouldResume in
                guard let self else { return }
                self.audioQueue.async { [weak self] in
                    guard let self, self.isRunTokenCurrent(runToken) else { return }
                    self.interruptionProbeWorkItem?.cancel()
                    self.interruptionProbeWorkItem = nil
                    self.stateLock.lock()
                    let wasInterrupted = self._isInterrupted
                    self._isInterrupted = false
                    self.stateLock.unlock()
                    self.emitTelemetry(
                        event: "interrupted",
                        strategy: self.currentStrategy.rawValue,
                        detail: "ended shouldResume=\(shouldResume)"
                    )
                    // Always recover an active Watch duplex call when a notification/system
                    // interruption ends — watchOS routinely omits `.shouldResume` after brief alerts.
                    if wasInterrupted || !self.backend.isEngineRunning {
                        self.scheduleRecovery(reason: "interruption_ended", attempt: 0, runToken: runToken)
                    }
                }
            },
            onMediaReset: { [weak self] in
                self?.scheduleRecovery(reason: "media_reset", attempt: 0, runToken: runToken)
            }
        )
    }

    /// Probes recovery if watchOS paused the audio session for a brief notification banner and
    /// never delivered an `.ended` / `resumptionRecommendation` callback.
    private func scheduleInterruptionAutoResumeProbeLocked(runToken: Int, attempt: Int) {
        guard attempt < interruptionProbeDelays.count else { return }
        interruptionProbeWorkItem?.cancel()
        let delay = interruptionProbeDelays[attempt]
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken), self.isInterrupted else { return }
            self.emitTelemetry(
                event: "interruption_probe",
                strategy: self.currentStrategy.rawValue,
                detail: "attempt=\(attempt)"
            )
            self.transitionTask?.cancel()
            self.transitionTask = Task { [weak self] in
                guard let self, self.isRunTokenCurrent(runToken), self.isInterrupted else { return }
                let strategy = self.currentStrategy
                do {
                    self.stateLock.lock()
                    self._isInterrupted = false
                    self.stateLock.unlock()
                    try await self.startWithFallbackChain(startingAt: strategy, resetSession: false, runToken: runToken)
                    guard self.isRunTokenCurrent(runToken) else { return }
                    let route = self.backend.routeSnapshot()
                    self.emitTelemetry(
                        event: "recovered",
                        strategy: self.currentStrategy.rawValue,
                        detail: "reason=interruption_probe attempt=\(attempt) inputs=\(route.inputsSummary) route=\(route.routeSummary)"
                    )
                    self.onRouteChanged?(self.hardwareAECEnabled, route.primaryOutputName)
                } catch {
                    self.audioQueue.async { [weak self] in
                        guard let self, self.isRunTokenCurrent(runToken) else { return }
                        self.stateLock.lock()
                        self._isInterrupted = true
                        self.stateLock.unlock()
                        self.scheduleInterruptionAutoResumeProbeLocked(runToken: runToken, attempt: attempt + 1)
                    }
                }
            }
        }
        interruptionProbeWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleRecovery(reason: String, attempt: Int, runToken: Int) {
        audioQueue.async { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted else { return }
            guard attempt < Self.recoveryDelays.count else {
                self.emitTelemetry(
                    event: "recovery_failed",
                    strategy: self.currentStrategy.rawValue,
                    detail: "reason=\(reason)"
                )
                self.onCaptureFailed?("Watch audio route interrupted — switched to voice turns.")
                return
            }
            self.recoveryWorkItem?.cancel()
            let delay = Self.recoveryDelays[attempt]
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted else { return }
                self.transitionTask?.cancel()
                self.transitionTask = Task { [weak self] in
                    guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted else { return }
                    let strategy = self.currentStrategy
                    do {
                        try await self.startWithFallbackChain(startingAt: strategy, resetSession: true, runToken: runToken)
                        guard self.isRunTokenCurrent(runToken) else { return }
                        let route = self.backend.routeSnapshot()
                        self.emitTelemetry(
                            event: "recovered",
                            strategy: self.currentStrategy.rawValue,
                            detail: "reason=\(reason) attempt=\(attempt) inputs=\(route.inputsSummary) route=\(route.routeSummary)"
                        )
                        self.onRouteChanged?(self.hardwareAECEnabled, route.primaryOutputName)
                    } catch {
                        guard self.isRunTokenCurrent(runToken) else { return }
                        self.emitTelemetry(
                            event: "recovery_retry",
                            strategy: strategy.rawValue,
                            detail: "reason=\(reason) attempt=\(attempt) err=\(error.localizedDescription)"
                        )
                        self.scheduleRecovery(reason: reason, attempt: attempt + 1, runToken: runToken)
                    }
                }
            }
            self.recoveryWorkItem = item
            if delay <= 0 {
                self.audioQueue.async(execute: item)
            } else {
                self.audioQueue.asyncAfter(deadline: .now() + delay, execute: item)
            }
        }
    }

    // MARK: - Capture Pipeline

    private func enqueueCapturedMono(_ mono: AVAudioPCMBuffer, runToken: Int, generation: Int) {
        audioQueue.async { [weak self] in
            guard let self, self.isRunTokenCurrent(runToken), !self.isInterrupted, self.segmentGeneration == generation else {
                return
            }
            self.buffersInCurrentSegment += 1
            guard let chunk = self.pcmResampler.convertMonoFloat32ToPCM16(mono), !chunk.isEmpty else {
                self.convertDropsInCurrentSegment += 1
                return
            }
            self.captureAccumulator.append(chunk)
            let strategy = self.currentStrategy

            while self.captureAccumulator.count >= self.frameBytes {
                let frame = Data(self.captureAccumulator.prefix(self.frameBytes))
                self.captureAccumulator.removeFirst(self.frameBytes)
                let muted = self.isMuted
                let rms = muted ? Float(0) : DuplexPCMHelper.rms(ofPCM16: frame)
                let midCallZeroStall = self.silenceWatchdog.record(rms: rms, muted: muted)

                if !self.reportedFirstFrameInSegment {
                    self.reportedFirstFrameInSegment = true
                    self.emitTelemetry(
                        event: "first_frame",
                        strategy: strategy.rawValue,
                        detail: String(
                            format: "srcRate=%dHz rms=%.4f inputs=%@",
                            Int(mono.format.sampleRate),
                            rms,
                            self.currentInputsSummary
                        )
                    )
                }
                if self.silenceWatchdog.nonZeroFrames == 1 {
                    self.watchdogWorkItem?.cancel()
                    self.watchdogWorkItem = nil
                }
                if !self.reportedHealthInSegment, self.silenceWatchdog.emittedFrames >= 150 {
                    self.reportedHealthInSegment = true
                    let route = self.backend.routeSnapshot()
                    self.emitTelemetry(
                        event: "audio_health",
                        strategy: strategy.rawValue,
                        detail: "frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) maxRMS=\(String(format: "%.4f", self.silenceWatchdog.maxRMS)) muted=\(muted) inputs=\(route.inputsSummary) route=\(route.routeSummary)"
                    )
                }
                if midCallZeroStall {
                    let next = strategy.nextFallback ?? strategy
                    let route = self.backend.routeSnapshot()
                    self.segmentGeneration += 1
                    self.watchdogWorkItem?.cancel()
                    self.watchdogWorkItem = nil
                    self.emitTelemetry(
                        event: "watchdog_escalate",
                        strategy: strategy.rawValue,
                        detail: "reason=midcall_zero_stall next=\(next.rawValue) frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) inputs=\(route.inputsSummary) route=\(route.routeSummary)"
                    )
                    self.launchEscalationLocked(to: next, runToken: runToken)
                    return
                }

                self.stateLock.lock()
                let triggeredBargeIn = self.bargeInDetector.evaluate(
                    rms: rms,
                    assistantSpeaking: self._isAssistantSpeaking,
                    muted: muted
                )
                if triggeredBargeIn { self._isAssistantSpeaking = false }
                self.stateLock.unlock()

                if triggeredBargeIn {
                    self.flushPlayback()
                    self.onBargeIn?()
                }
                if !muted {
                    self.onCapturedFrame?(frame, rms)
                }
            }
        }
    }
}

