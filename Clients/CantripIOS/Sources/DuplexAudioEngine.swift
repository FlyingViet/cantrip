import AVFoundation
import Foundation

// Full-duplex hardware-AEC audio engine shared by Cantrip iOS and Familiar.
// Uses DuplexBargeInDetector and DuplexPCMHelper from Shared/DuplexVoiceCore.swift.
// Configures AVAudioSession (.playAndRecord, mode .voiceChat) + hardware voice processing
// (setVoiceProcessingEnabled) so the microphone stays hot during assistant playback without
// feeding speaker audio back into the model, while detecting user barge-in in < 60 ms.

/// Full-duplex 24 kHz mono PCM16 audio capture + streaming playback with iOS hardware AEC.
/// Uses an `AVAudioSinkNode` connected directly to `VoiceProcessingIO`'s `inputNode` so 20 ms
/// hardware I/O buffers flow immediately on iOS 26/27, paired with a self-healing capture watchdog
/// that escalates to `installTap` + VPIO or `.voiceChat` RemoteIO if a route delivers zero buffers.
final class DuplexAudioEngine {
    enum CaptureStrategy: String, CaseIterable, Equatable, Sendable {
        /// Primary: AVAudioSinkNode directly on VoiceProcessingIO inputNode (true 20 ms I/O pull).
        case sinkVoiceProcessing = "sink+vpio"
        /// Fallback 1: installTap(format: nil) on VoiceProcessingIO inputNode.
        case tapVoiceProcessing = "tap+vpio"
        /// Fallback 2: AVAudioSession(.playAndRecord, mode: .voiceChat) without VPIO + installTap.
        case tapVoiceChat = "tap+voiceChat"
        /// Fallback 3: AVAudioSession(.playAndRecord, mode: .spokenAudio) without VPIO (matches VoiceController;
        /// avoids CarPlay/CarAudio double-AEC or VPIO digital-silence locks).
        case tapSpokenAudio = "tap+spokenAudio"

        var nextFallback: CaptureStrategy? {
            switch self {
            case .sinkVoiceProcessing: return .tapVoiceProcessing
            case .tapVoiceProcessing: return .tapVoiceChat
            case .tapVoiceChat: return .tapSpokenAudio
            case .tapSpokenAudio: return nil
            }
        }

        var wantsVoiceProcessing: Bool {
            self == .sinkVoiceProcessing || self == .tapVoiceProcessing
        }
    }

    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes
    private static let maxQueuedPlaybackBuffers = 60 // ~1.2 s ceiling for cellular/Tailscale jitter
    private static let watchdogInterval: TimeInterval = 1.8
    private static let recoveryDelays: [TimeInterval] = [0.0, 0.15, 0.4, 1.0]

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool) -> Void)?
    var onTelemetry: ((String, String, String) -> Void)?
    var onCaptureFailed: ((String) -> Void)?
    /// Optional test seam replacing hardware AVAudioSession/AVAudioEngine setup while exercising
    /// the real start/stop mute lifecycle, capture pipeline, silence watchdog, and telemetry.
    var testGraphStarter: ((CaptureStrategy, @escaping (AVAudioPCMBuffer) -> Void) throws -> Void)?

    private let audioQueue = DispatchQueue(label: "com.cantrip.duplex-audio", qos: .userInteractive)
    private let pcmResampler: DuplexPCMResampler
    private var engine: AVAudioEngine?
    private var sinkNode: AVAudioSinkNode?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()
    private var silenceWatchdog = DuplexCaptureSilenceWatchdog()
    private var queuedPlaybackBuffers = 0
    private var watchdogWorkItem: DispatchWorkItem?
    private var recoveryWorkItem: DispatchWorkItem?
    private var engineGeneration: Int = 0
    private var activeStrategy: CaptureStrategy = .sinkVoiceProcessing
    private var buffersInCurrentSegment: Int = 0
    private var convertDropsInCurrentSegment: Int = 0
    private var reportedFirstFrame = false
    private var reportedHealthInSegment = false

    private let stateLock = NSLock()
    private var _isRunning = false
    private var _isMuted = false
    private var _isAssistantSpeaking = false
    private var _isInterrupted = false
    private(set) var hardwareAECEnabled = false

    private var configChangeObserver: NSObjectProtocol?
    #if os(iOS)
    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    #endif

    init() {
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
        audioQueue.sync { activeStrategy }
    }

    func start() throws {
        stateLock.lock()
        guard !_isRunning else { stateLock.unlock(); return }
        _isRunning = true
        _isMuted = false
        _isInterrupted = false
        bargeInDetector.reset()
        stateLock.unlock()

        var startError: Error?
        audioQueue.sync {
            self.activeStrategy = .sinkVoiceProcessing
            self.reportedFirstFrame = false
            do {
                try self.startWithFallbackChain(startingAt: .sinkVoiceProcessing)
            } catch {
                startError = error
            }
        }
        if let startError {
            stop()
            throw startError
        }
    }

    func enqueuePlayback(pcm16Data: Data, sampleRate incomingRate: Int = DuplexVoiceAudioPacket.defaultSampleRate) {
        guard isRunning, !pcm16Data.isEmpty else { return }
        let level = DuplexPCMHelper.rms(ofPCM16: pcm16Data)
        onPlaybackLevel?(level)
        let rate = Double(incomingRate > 0 ? incomingRate : DuplexVoiceAudioPacket.defaultSampleRate)
        guard let buffer = DuplexPCMResampler.playbackBuffer(
            fromPCM16: pcm16Data,
            sourceSampleRate: rate,
            targetSampleRate: sampleRate
        ) else { return }
        audioQueue.async { [weak self] in
            guard let self, let engine = self.engine, engine.isRunning,
                  let player = self.playerNode, self.isRunning, !self._isInterrupted else { return }
            if self.queuedPlaybackBuffers >= Self.maxQueuedPlaybackBuffers {
                player.stop()
                player.reset()
                self.queuedPlaybackBuffers = 0
            }
            if !player.isPlaying { player.play() }
            self.queuedPlaybackBuffers += 1
            player.scheduleBuffer(buffer) { [weak self] in
                self?.audioQueue.async {
                    guard let self else { return }
                    self.queuedPlaybackBuffers = max(0, self.queuedPlaybackBuffers - 1)
                }
            }
        }
    }

    /// Immediately cuts assistant playback on barge-in without stopping the audio engine or mic.
    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            player.stop()
            player.reset()
            self.queuedPlaybackBuffers = 0
            if self.engine?.isRunning == true, !self._isInterrupted {
                player.play()
            }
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
        bargeInDetector.reset()
        stateLock.unlock()

        audioQueue.sync {
            self.watchdogWorkItem?.cancel()
            self.watchdogWorkItem = nil
            self.recoveryWorkItem?.cancel()
            self.recoveryWorkItem = nil
            self.engineGeneration += 1
            self.removeObservers()
            self.teardownEngine()
            self.hardwareAECEnabled = false
        }

        #if os(iOS)
        if wasRunning, testGraphStarter == nil {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    // MARK: - Engine & Session lifecycle (called on audioQueue)

    private func startWithFallbackChain(startingAt initial: CaptureStrategy, resetSession: Bool = false) throws {
        var candidate: CaptureStrategy? = initial
        var lastError: Error?
        var shouldResetSession = resetSession
        while let strategy = candidate {
            do {
                try configureAndStartEngine(strategy: strategy, resetSession: shouldResetSession)
                if testGraphStarter == nil {
                    installObservers()
                }
                scheduleCaptureWatchdog(generation: engineGeneration, strategy: strategy)
                return
            } catch {
                lastError = error
                onTelemetry?("start_failed", strategy.rawValue, "err=\(error.localizedDescription)")
                candidate = strategy.nextFallback
                shouldResetSession = true
            }
        }
        throw lastError ?? NSError(domain: "DuplexAudioEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "Audio capture unavailable."])
    }

    private func configureAndStartEngine(strategy: CaptureStrategy, resetSession: Bool) throws {
        teardownEngine()
        engineGeneration += 1
        let generation = engineGeneration
        activeStrategy = strategy
        buffersInCurrentSegment = 0
        convertDropsInCurrentSegment = 0
        reportedHealthInSegment = false
        silenceWatchdog.reset()

        if let starter = testGraphStarter {
            self.pcmResampler.reset()
            self.captureAccumulator.removeAll(keepingCapacity: true)
            self.queuedPlaybackBuffers = 0
            try starter(strategy) { [weak self] mono in
                self?.enqueueCapturedMono(mono, generation: generation)
            }
            return
        }

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        if resetSession || !strategy.wantsVoiceProcessing {
            // Deactivating briefly clears wedged VPIO / CarAudio all-zero capture states on iOS.
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
        if strategy == .tapSpokenAudio {
            try session.setCategory(
                .playAndRecord,
                mode: .spokenAudio,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
        } else {
            try session.setCategory(
                .playAndRecord,
                mode: .voiceChat,
                options: [.defaultToSpeaker, .allowBluetoothHFP]
            )
        }
        // Prefer native 48 kHz on built-in iPhone hardware (HFP/CarAudio negotiate 16/24 kHz automatically).
        try? session.setPreferredSampleRate(48_000)
        try? session.setPreferredIOBufferDuration(Double(DuplexVoiceAudioPacket.defaultFrameMs) / 1000.0)
        try session.setActive(true, options: [])
        #endif

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let player = AVAudioPlayerNode()

        // Enable Apple hardware acoustic echo cancellation (AEC) on the stopped engine BEFORE
        // reading input formats or connecting graph nodes.
        if strategy.wantsVoiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.isVoiceProcessingInputMuted = false
                input.isVoiceProcessingAGCEnabled = true
                hardwareAECEnabled = true
            } catch {
                hardwareAECEnabled = false
            }
        } else {
            // CarAudio already performs hardware AEC in the head unit; mode .voiceChat also applies system VP.
            hardwareAECEnabled = false
        }

        guard let playFloat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "DuplexAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Audio format unavailable."])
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
                domain: "DuplexAudioEngine",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Microphone input format invalid (\(inputFormat.channelCount)ch @ \(Int(inputFormat.sampleRate))Hz)."]
            )
        }

        self.engine = engine
        self.playerNode = player
        self.playbackFormat = playFloat
        self.pcmResampler.reset()
        self.captureAccumulator.removeAll(keepingCapacity: true)
        self.queuedPlaybackBuffers = 0

        if strategy == .sinkVoiceProcessing {
            let capturedFormat = inputFormat
            let sink = AVAudioSinkNode { [weak self] _, frameCount, audioBufferList in
                guard let self, self.isRunning else { return noErr }
                guard let mono = DuplexPCMResampler.extractMonoFloat32(
                    from: audioBufferList,
                    frameCount: frameCount,
                    format: capturedFormat
                ) else { return noErr }
                self.enqueueCapturedMono(mono, generation: generation)
                return noErr
            }
            engine.attach(sink)
            engine.connect(input, to: sink, format: inputFormat)
            self.sinkNode = sink
        } else {
            let tapFormat: AVAudioFormat? = strategy.wantsVoiceProcessing ? nil : inputFormat
            let tapBufferFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate * 0.02)))
            input.installTap(onBus: 0, bufferSize: tapBufferFrames, format: tapFormat) { [weak self] buffer, _ in
                guard let self, self.isRunning else { return }
                guard let mono = DuplexPCMResampler.extractMonoFloat32(from: buffer) else { return }
                self.enqueueCapturedMono(mono, generation: generation)
            }
        }

        engine.prepare()
        try engine.start()
        player.play()

        let routeDesc = currentRouteSummary()
        onTelemetry?(
            "started",
            strategy.rawValue,
            "aec=\(hardwareAECEnabled) outFmt=\(inputFormat.channelCount)ch/\(Int(inputFormat.sampleRate))Hz/cf\(inputFormat.commonFormat.rawValue)/int\(inputFormat.isInterleaved ? 1 : 0) hwFmt=\(hwInputFormat.channelCount)ch/\(Int(hwInputFormat.sampleRate))Hz route=\(routeDesc)"
        )
    }

    private func teardownEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        if let sink = sinkNode, let engine {
            engine.disconnectNodeInput(sink)
            engine.detach(sink)
        }
        sinkNode = nil
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        playbackFormat = nil
        pcmResampler.reset()
        captureAccumulator.removeAll(keepingCapacity: false)
        queuedPlaybackBuffers = 0
    }

    private func scheduleCaptureWatchdog(generation: Int, strategy: CaptureStrategy) {
        watchdogWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted, self.engineGeneration == generation else { return }
            let muted = self.isMuted
            guard self.silenceWatchdog.isStalledAtStartup(muted: muted) else { return }
            let eventName = self.silenceWatchdog.emittedFrames == 0 ? "watchdog_stall" : "watchdog_zero_audio"
            let detail = "frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) buffers=\(self.buffersInCurrentSegment) drops=\(self.convertDropsInCurrentSegment) running=\(self.engine?.isRunning == true) route=\(self.currentRouteSummary())"
            self.onTelemetry?(eventName, strategy.rawValue, detail)
            if let next = strategy.nextFallback {
                do {
                    try self.startWithFallbackChain(startingAt: next, resetSession: true)
                    self.onRouteChanged?(self.hardwareAECEnabled)
                } catch {
                    self.onTelemetry?("watchdog_exhausted", next.rawValue, "err=\(error.localizedDescription)")
                    self.onCaptureFailed?("Microphone capture unavailable — switched to on-device voice.")
                }
            } else {
                self.onTelemetry?("watchdog_exhausted", strategy.rawValue, detail)
                self.onCaptureFailed?("Microphone didn't deliver audio — switched to on-device voice.")
            }
        }
        watchdogWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + Self.watchdogInterval, execute: item)
    }

    private func installObservers() {
        removeObservers()
        let nc = NotificationCenter.default
        if let engine {
            configChangeObserver = nc.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.scheduleRecovery(reason: "config_change", attempt: 0)
            }
        }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            guard let self, self.isRunning else { return }
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
            let needsRebuild = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override
            if needsRebuild {
                self.scheduleRecovery(reason: "route_\(reason.rawValue)", attempt: 0)
            } else if reason == .categoryChange || reason == .routeConfigurationChange {
                self.audioQueue.async { [weak self] in
                    guard let self, self.isRunning, !self._isInterrupted else { return }
                    if self.engine?.isRunning != true {
                        self.scheduleRecovery(reason: "route_stopped_\(reason.rawValue)", attempt: 0)
                    }
                }
            }
        }
        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
        mediaResetObserver = nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRecovery(reason: "media_reset", attempt: 0)
        }
        #endif
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        if let configChangeObserver { nc.removeObserver(configChangeObserver) }
        configChangeObserver = nil
        #if os(iOS)
        if let routeObserver { nc.removeObserver(routeObserver) }
        if let interruptionObserver { nc.removeObserver(interruptionObserver) }
        if let mediaResetObserver { nc.removeObserver(mediaResetObserver) }
        routeObserver = nil
        interruptionObserver = nil
        mediaResetObserver = nil
        #endif
    }

    private func scheduleRecovery(reason: String, attempt: Int) {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            guard attempt < Self.recoveryDelays.count else {
                self.onTelemetry?("recovery_failed", self.activeStrategy.rawValue, "reason=\(reason)")
                self.onCaptureFailed?("Audio route interrupted — switched to on-device voice.")
                return
            }
            self.recoveryWorkItem?.cancel()
            let delay = Self.recoveryDelays[attempt]
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning, !self._isInterrupted else { return }
                do {
                    try self.startWithFallbackChain(startingAt: self.activeStrategy, resetSession: true)
                    self.onTelemetry?("recovered", self.activeStrategy.rawValue, "reason=\(reason) attempt=\(attempt)")
                    self.onRouteChanged?(self.hardwareAECEnabled)
                } catch {
                    self.onTelemetry?("recovery_retry", self.activeStrategy.rawValue, "reason=\(reason) attempt=\(attempt) err=\(error.localizedDescription)")
                    self.scheduleRecovery(reason: reason, attempt: attempt + 1)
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

    #if os(iOS)
    private func handleInterruption(_ notification: Notification) {
        guard isRunning,
              let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            switch type {
            case .began:
                self._isInterrupted = true
                self.watchdogWorkItem?.cancel()
                self.recoveryWorkItem?.cancel()
                self.playerNode?.pause()
                self.engine?.pause()
                self.onTelemetry?("interrupted", self.activeStrategy.rawValue, "began")
            case .ended:
                self._isInterrupted = false
                let optsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume) {
                    self.scheduleRecovery(reason: "interruption_ended", attempt: 0)
                }
            @unknown default:
                break
            }
        }
    }
    #endif

    private func enqueueCapturedMono(_ mono: AVAudioPCMBuffer, generation: Int) {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted, self.engineGeneration == generation else { return }
            self.buffersInCurrentSegment += 1
            guard let chunk = self.pcmResampler.convertMonoFloat32ToPCM16(mono), !chunk.isEmpty else {
                self.convertDropsInCurrentSegment += 1
                return
            }
            self.captureAccumulator.append(chunk)
            while self.captureAccumulator.count >= self.frameBytes {
                let frame = Data(self.captureAccumulator.prefix(self.frameBytes))
                self.captureAccumulator.removeFirst(self.frameBytes)
                let muted = self.isMuted
                let rms = muted ? Float(0) : DuplexPCMHelper.rms(ofPCM16: frame)
                let midCallZeroStall = self.silenceWatchdog.record(rms: rms, muted: muted)

                if !self.reportedFirstFrame {
                    self.reportedFirstFrame = true
                    self.onTelemetry?(
                        "first_frame",
                        self.activeStrategy.rawValue,
                        "srcRate=\(Int(mono.format.sampleRate))Hz rms=\(String(format: "%.4f", rms))"
                    )
                }
                if self.silenceWatchdog.nonZeroFrames == 1 {
                    self.watchdogWorkItem?.cancel()
                }
                if !self.reportedHealthInSegment, self.silenceWatchdog.emittedFrames >= 150 {
                    self.reportedHealthInSegment = true
                    self.onTelemetry?(
                        "audio_health",
                        self.activeStrategy.rawValue,
                        "frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) maxRMS=\(String(format: "%.4f", self.silenceWatchdog.maxRMS)) muted=\(muted) route=\(self.currentRouteSummary())"
                    )
                }
                if midCallZeroStall {
                    self.onTelemetry?(
                        "midcall_zero_stall",
                        self.activeStrategy.rawValue,
                        "frames=\(self.silenceWatchdog.emittedFrames) nonZero=\(self.silenceWatchdog.nonZeroFrames) route=\(self.currentRouteSummary())"
                    )
                    let next = self.activeStrategy.nextFallback ?? self.activeStrategy
                    try? self.startWithFallbackChain(startingAt: next, resetSession: true)
                    self.onRouteChanged?(self.hardwareAECEnabled)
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

    private func currentRouteSummary() -> String {
        #if os(iOS)
        let route = AVAudioSession.sharedInstance().currentRoute
        let ins = route.inputs.map(\.portType.rawValue).joined(separator: ",")
        let outs = route.outputs.map(\.portType.rawValue).joined(separator: ",")
        return "\(ins.isEmpty ? "none" : ins)->\(outs.isEmpty ? "none" : outs)"
        #else
        return "mac"
        #endif
    }
}
