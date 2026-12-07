import AVFoundation
import Foundation
#if os(iOS)
import UIKit
#endif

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
    private static let maxQueuedPlaybackBuffers = 120 // ~4.8 s @ 40 ms coalesced chunks for cellular/Tailscale jitter
    private static let playbackPreRollFrames = 3      // 60 ms client jitter cushion on start/underrun
    private static let playbackCoalesceFrames = 2     // 40 ms coalesced playback chunks
    private static let playbackTailFlushDelay: TimeInterval = 0.065
    private static let watchdogInterval: TimeInterval = 1.8
    private static let recoveryDelays: [TimeInterval] = [0.15, 0.35, 0.75, 1.5]
    private static let interruptionProbeDelays: [TimeInterval] = [2.0, 4.0, 8.0]

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool) -> Void)?
    var onInterruptionChanged: ((Bool) -> Void)?
    var onTelemetry: ((String, String, String) -> Void)?
    var onCaptureFailed: ((String) -> Void)?
    /// Optional test seam replacing hardware AVAudioSession/AVAudioEngine setup while exercising
    /// the real start/stop mute lifecycle, capture pipeline, silence watchdog, and telemetry.
    var testGraphStarter: ((CaptureStrategy, @escaping (AVAudioPCMBuffer) -> Void) throws -> Void)?
    /// Overrideable in tests to verify foreground auto-recovery from dropped `.ended` interruptions quickly.
    var interruptionProbeDelaysForTests: [TimeInterval]?
    /// Overrideable in tests to control whether foreground interruption auto-recovery is permitted.
    var foregroundCheckForTests: (() -> Bool)?

    private let audioQueue = DispatchQueue(label: "com.cantrip.duplex-audio", qos: .userInteractive)
    private let pcmResampler: DuplexPCMResampler
    private var engine: AVAudioEngine?
    private var sinkNode: AVAudioSinkNode?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()
    private var silenceWatchdog = DuplexCaptureSilenceWatchdog()
    private var playbackAccumulator = DuplexPlaybackBufferAccumulator(
        preRollFrames: DuplexAudioEngine.playbackPreRollFrames,
        coalesceFrames: DuplexAudioEngine.playbackCoalesceFrames
    )
    private var playbackTailFlushWorkItem: DispatchWorkItem?
    private var queuedPlaybackBuffers = 0
    private var watchdogWorkItem: DispatchWorkItem?
    private var recoveryWorkItem: DispatchWorkItem?
    private var interruptionProbeWorkItem: DispatchWorkItem?
    private var engineGeneration: Int = 0
    private var activeStrategy: CaptureStrategy = .sinkVoiceProcessing
    private var buffersInCurrentSegment: Int = 0
    private var convertDropsInCurrentSegment: Int = 0
    private var consecutiveRecoveriesWithoutAudio: Int = 0
    private var isReconfiguring = false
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

    var isAudioInterrupted: Bool {
        audioQueue.sync { _isInterrupted }
    }

    func start() throws {
        stateLock.lock()
        guard !_isRunning else {
            _isMuted = false
            stateLock.unlock()
            return
        }
        _isRunning = true
        _isMuted = false
        _isInterrupted = false
        bargeInDetector.reset()
        stateLock.unlock()

        var startError: Error?
        audioQueue.sync {
            self.activeStrategy = .sinkVoiceProcessing
            self.consecutiveRecoveriesWithoutAudio = 0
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

    /// Manually resumes audio capture after an interruption (e.g., tapping the mic or returning to foreground).
    func resumeFromInterruption() {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, self._isInterrupted else { return }
            self.interruptionProbeWorkItem?.cancel()
            self.interruptionProbeWorkItem = nil
            self._isInterrupted = false
            self.onInterruptionChanged?(false)
            self.onTelemetry?("interruption_manual_resume", self.activeStrategy.rawValue, "route=\(self.currentRouteSummary())")
            self.scheduleRecovery(reason: "manual_resume", attempt: 0, resetSession: false, immediate: true)
        }
    }

    func enqueuePlayback(pcm16Data: Data, sampleRate incomingRate: Int = DuplexVoiceAudioPacket.defaultSampleRate) {
        guard isRunning, !pcm16Data.isEmpty else { return }
        let level = DuplexPCMHelper.rms(ofPCM16: pcm16Data)
        onPlaybackLevel?(level)
        let rate = Double(incomingRate > 0 ? incomingRate : DuplexVoiceAudioPacket.defaultSampleRate)
        audioQueue.async { [weak self] in
            guard let self, let engine = self.engine, engine.isRunning,
                  self.playerNode != nil, self.isRunning, !self._isInterrupted else { return }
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
        guard let engine = self.engine, engine.isRunning,
              let player = self.playerNode, self.isRunning, !self._isInterrupted else { return }
        if queuedPlaybackBuffers >= Self.maxQueuedPlaybackBuffers {
            player.stop()
            player.reset()
            queuedPlaybackBuffers = 0
        }
        if !player.isPlaying { player.play() }
        queuedPlaybackBuffers += 1
        player.scheduleBuffer(buffer) { [weak self] in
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
            guard let self, self.isRunning, !self._isInterrupted else { return }
            self.playbackTailFlushWorkItem = nil
            if let remaining = self.playbackAccumulator.drain() {
                self.schedulePlaybackBufferLocked(remaining)
            }
        }
        playbackTailFlushWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + Self.playbackTailFlushDelay, execute: item)
    }

    /// Immediately cuts assistant playback on barge-in without stopping the audio engine or mic.
    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            self.playbackTailFlushWorkItem?.cancel()
            self.playbackTailFlushWorkItem = nil
            self.playbackAccumulator.reset()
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
            self.interruptionProbeWorkItem?.cancel()
            self.interruptionProbeWorkItem = nil
            self.consecutiveRecoveriesWithoutAudio = 0
            self.isReconfiguring = false
            self.engineGeneration += 1
            self.removeObservers()
            self.teardownEngine()
            self.hardwareAECEnabled = false
        }

        #if os(iOS)
        if wasRunning, testGraphStarter == nil {
            try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(false)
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
        // Detach observers BEFORE tearing down the engine or touching AVAudioSession so our own
        // category/active transitions never trigger self-inflicted recovery loops.
        isReconfiguring = true
        defer { isReconfiguring = false }
        removeObservers()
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
            // Deactivate WITHOUT `.notifyOthersOnDeactivation`: notifying other apps mid-call
            // causes CarPlay / music apps to immediately reclaim the audio session and interrupt us.
            try? session.setActive(false, options: [])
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
        // Ask iOS not to interrupt live duplex speech with system alert/notification chimes.
        try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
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
        playbackTailFlushWorkItem?.cancel()
        playbackTailFlushWorkItem = nil
        playbackAccumulator.reset()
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
        let observedGeneration = engineGeneration
        if let engine {
            configChangeObserver = nc.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: engine,
                queue: nil
            ) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    guard let self, self.isRunning, !self._isInterrupted,
                          !self.isReconfiguring, self.engineGeneration == observedGeneration else { return }
                    self.scheduleRecovery(reason: "config_change", attempt: 0, resetSession: false)
                }
            }
        }
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: nil
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            self?.handleRouteChangeEvent(reasonRaw: reasonRaw, observedGeneration: observedGeneration)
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
            self?.scheduleRecovery(reason: "media_reset", attempt: 0, resetSession: true)
        }
        #endif
    }

    /// Exposed internally for deterministic route-change recovery testing (CarAudio/Bluetooth).
    func handleRouteChangeEvent(reasonRaw: UInt, observedGeneration: Int? = nil) {
        guard isRunning else { return }
        #if os(iOS)
        let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
        let needsRebuild = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override
        let isCategoryOrConfig = reason == .categoryChange || reason == .routeConfigurationChange
        #else
        let needsRebuild = reasonRaw == 1 || reasonRaw == 2 || reasonRaw == 4
        let isCategoryOrConfig = reasonRaw == 3 || reasonRaw == 8
        #endif
        let gen = observedGeneration ?? engineGeneration
        if needsRebuild {
            audioQueue.async { [weak self] in
                guard let self, self.isRunning, !self._isInterrupted,
                      !self.isReconfiguring, self.engineGeneration == gen else { return }
                self.scheduleRecovery(reason: "route_\(reasonRaw)", attempt: 0, resetSession: false, immediate: true)
            }
        } else if isCategoryOrConfig {
            audioQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, self.isRunning, !self._isInterrupted,
                      !self.isReconfiguring, self.engineGeneration == gen else { return }
                if self.engine?.isRunning != true {
                    self.scheduleRecovery(reason: "route_stopped_\(reasonRaw)", attempt: 0, resetSession: false)
                }
            }
        }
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

    private func scheduleRecovery(
        reason: String,
        attempt: Int,
        resetSession: Bool = false,
        immediate: Bool = false
    ) {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            guard attempt < Self.recoveryDelays.count else {
                self.onTelemetry?("recovery_failed", self.activeStrategy.rawValue, "reason=\(reason)")
                self.onCaptureFailed?("Audio route interrupted — switched to on-device voice.")
                return
            }
            self.recoveryWorkItem?.cancel()
            let delay = immediate ? 0.0 : Self.recoveryDelays[attempt]
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.isRunning, !self._isInterrupted else { return }
                let hadAudio = self.silenceWatchdog.nonZeroFrames > 0
                if !hadAudio {
                    self.consecutiveRecoveriesWithoutAudio += 1
                } else {
                    self.consecutiveRecoveriesWithoutAudio = 0
                }
                let shouldEscalate = !hadAudio && self.consecutiveRecoveriesWithoutAudio >= 2
                let targetStrategy: CaptureStrategy
                let shouldResetSession: Bool
                if shouldEscalate, let next = self.activeStrategy.nextFallback {
                    targetStrategy = next
                    shouldResetSession = true
                    self.consecutiveRecoveriesWithoutAudio = 0
                } else {
                    targetStrategy = self.activeStrategy
                    shouldResetSession = resetSession || attempt > 0
                }
                do {
                    try self.startWithFallbackChain(startingAt: targetStrategy, resetSession: shouldResetSession)
                    self.onTelemetry?("recovered", self.activeStrategy.rawValue, "reason=\(reason) attempt=\(attempt) escalated=\(shouldEscalate)")
                    self.onRouteChanged?(self.hardwareAECEnabled)
                } catch {
                    self.onTelemetry?("recovery_retry", targetStrategy.rawValue, "reason=\(reason) attempt=\(attempt) err=\(error.localizedDescription)")
                    self.scheduleRecovery(reason: reason, attempt: attempt + 1, resetSession: true)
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
        let reasonRaw = notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt
        let wasSuspended = (notification.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) ?? false
        let optsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
        let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume)
        handleInterruptionEvent(
            began: type == .began,
            reasonRaw: reasonRaw,
            wasSuspended: wasSuspended,
            shouldResume: shouldResume
        )
    }
    #endif

    /// Exposed internally for unit testing interruption handling, deduplication, and foreground auto-recovery.
    func handleInterruptionEvent(
        began: Bool,
        reasonRaw: UInt? = nil,
        wasSuspended: Bool = false,
        shouldResume: Bool = false
    ) {
        guard isRunning else { return }
        audioQueue.async { [weak self] in
            guard let self, self.isRunning else { return }
            if began {
                #if os(iOS)
                let appSuspendedReason = AVAudioSession.InterruptionReason.appWasSuspended.rawValue
                #else
                let appSuspendedReason: UInt = 1
                #endif
                if wasSuspended || reasonRaw == appSuspendedReason {
                    self.onTelemetry?(
                        "interrupted",
                        self.activeStrategy.rawValue,
                        "began_ignored_suspended reason=\(reasonRaw.map(String.init) ?? "-") route=\(self.currentRouteSummary())"
                    )
                    return
                }
                // Deduplicate bursty iOS/CarPlay `.began` notifications while already interrupted.
                guard !self._isInterrupted else { return }
                self._isInterrupted = true
                self.watchdogWorkItem?.cancel()
                self.recoveryWorkItem?.cancel()
                self.playerNode?.pause()
                self.engine?.pause()
                self.onInterruptionChanged?(true)
                self.onTelemetry?(
                    "interrupted",
                    self.activeStrategy.rawValue,
                    "began reason=\(reasonRaw.map(String.init) ?? "-") route=\(self.currentRouteSummary())"
                )
                self.scheduleInterruptionAutoResumeProbe(generation: self.engineGeneration, attempt: 0)
            } else {
                self.interruptionProbeWorkItem?.cancel()
                self.interruptionProbeWorkItem = nil
                let wasInterrupted = self._isInterrupted
                self._isInterrupted = false
                if wasInterrupted {
                    self.onInterruptionChanged?(false)
                }
                self.onTelemetry?(
                    "interrupted",
                    self.activeStrategy.rawValue,
                    "ended shouldResume=\(shouldResume) route=\(self.currentRouteSummary())"
                )
                // Always recover an active live duplex call when an interruption ends — iOS and
                // CarPlay routinely omit `.shouldResume` after brief nav/Siri/route chimes.
                self.scheduleRecovery(reason: "interruption_ended", attempt: 0, resetSession: false, immediate: true)
            }
        }
    }

    private func scheduleInterruptionAutoResumeProbe(generation: Int, attempt: Int) {
        let delays = interruptionProbeDelaysForTests ?? Self.interruptionProbeDelays
        guard attempt < delays.count else { return }
        interruptionProbeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, self._isInterrupted, self.engineGeneration == generation else { return }
            self.checkForegroundActive { [weak self] isForeground in
                guard let self else { return }
                self.audioQueue.async { [weak self] in
                    guard let self, self.isRunning, self._isInterrupted, self.engineGeneration == generation else { return }
                    guard isForeground else {
                        self.scheduleInterruptionAutoResumeProbe(generation: generation, attempt: attempt + 1)
                        return
                    }
                    #if os(iOS)
                    if self.testGraphStarter == nil {
                        do {
                            try AVAudioSession.sharedInstance().setActive(true, options: [])
                        } catch {
                            // Genuine phone call or Siri still holds priority; wait and probe again.
                            self.onTelemetry?(
                                "interruption_probe_busy",
                                self.activeStrategy.rawValue,
                                "attempt=\(attempt) err=\(error.localizedDescription)"
                            )
                            self.scheduleInterruptionAutoResumeProbe(generation: generation, attempt: attempt + 1)
                            return
                        }
                    }
                    #endif
                    self.interruptionProbeWorkItem = nil
                    self._isInterrupted = false
                    self.onInterruptionChanged?(false)
                    // If the interruption hit before we received any live audio (e.g. CarAudio VPIO lock),
                    // escalate to the next capture strategy so we don't repeat the same failure.
                    let previousStrategy = self.activeStrategy
                    let hadAudio = self.silenceWatchdog.nonZeroFrames > 0
                    let targetStrategy = (!hadAudio ? previousStrategy.nextFallback : nil) ?? previousStrategy
                    let escalated = targetStrategy != previousStrategy
                    do {
                        try self.startWithFallbackChain(startingAt: targetStrategy, resetSession: escalated)
                        self.onTelemetry?(
                            "interruption_auto_resumed",
                            self.activeStrategy.rawValue,
                            "attempt=\(attempt) escalated=\(escalated) route=\(self.currentRouteSummary())"
                        )
                        self.onRouteChanged?(self.hardwareAECEnabled)
                    } catch {
                        self._isInterrupted = true
                        self.onInterruptionChanged?(true)
                        self.scheduleInterruptionAutoResumeProbe(generation: generation, attempt: attempt + 1)
                    }
                }
            }
        }
        interruptionProbeWorkItem = item
        audioQueue.asyncAfter(deadline: .now() + delays[attempt], execute: item)
    }

    private func checkForegroundActive(_ completion: @escaping (Bool) -> Void) {
        if let custom = foregroundCheckForTests {
            completion(custom())
            return
        }
        if testGraphStarter != nil {
            completion(true)
            return
        }
        #if os(iOS)
        DispatchQueue.main.async {
            completion(UIApplication.shared.applicationState == .active)
        }
        #else
        completion(true)
        #endif
    }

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
                    self.consecutiveRecoveriesWithoutAudio = 0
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
