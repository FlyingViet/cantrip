import AVFoundation
import Foundation

// Full-duplex hardware-AEC audio engine shared by Cantrip iOS and Familiar.
// Uses DuplexBargeInDetector and DuplexPCMHelper from Shared/DuplexVoiceCore.swift.
// Configures AVAudioSession (.playAndRecord, mode .voiceChat) + hardware voice processing
// (setVoiceProcessingEnabled) so the microphone stays hot during assistant playback without
// feeding speaker audio back into the model, while detecting user barge-in in < 60 ms.

/// Full-duplex 24 kHz mono PCM16 audio capture + streaming playback with iOS hardware AEC.
final class DuplexAudioEngine {
    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes
    private static let maxQueuedPlaybackBuffers = 20 // ~400 ms cap to prevent latency drift

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool) -> Void)?

    private let audioQueue = DispatchQueue(label: "com.cantrip.duplex-audio", qos: .userInteractive)
    private let pcmResampler: DuplexPCMResampler
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()
    private var queuedPlaybackBuffers = 0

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

    func start() throws {
        stateLock.lock()
        guard !_isRunning else { stateLock.unlock(); return }
        _isRunning = true
        _isInterrupted = false
        bargeInDetector.reset()
        stateLock.unlock()

        do {
            try configureAndStartEngine()
            installObservers()
        } catch {
            stop()
            throw error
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
        _isAssistantSpeaking = false
        _isInterrupted = false
        bargeInDetector.reset()
        stateLock.unlock()

        removeObservers()
        teardownEngine()
        hardwareAECEnabled = false

        #if os(iOS)
        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    // MARK: - Engine & Session lifecycle

    private func configureAndStartEngine() throws {
        teardownEngine()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
        try? session.setPreferredSampleRate(sampleRate)
        try? session.setPreferredIOBufferDuration(Double(DuplexVoiceAudioPacket.defaultFrameMs) / 1000.0)
        try session.setActive(true, options: [])
        #endif

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let player = AVAudioPlayerNode()

        // Enable Apple hardware acoustic echo cancellation (AEC) so the mic stays hot while playing.
        do {
            try input.setVoiceProcessingEnabled(true)
            hardwareAECEnabled = true
        } catch {
            // Simulators without voice-processing audio units fall back cleanly without throwing.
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

        let inputFormat = input.outputFormat(forBus: 0)
        self.engine = engine
        self.playerNode = player
        self.playbackFormat = playFloat
        self.pcmResampler.reset()
        self.captureAccumulator.removeAll(keepingCapacity: true)
        self.queuedPlaybackBuffers = 0

        // Pass `format: nil` so the tap always matches the live VoiceProcessingIO bus format
        // (including 3–9 channel iPhone VP layouts); DuplexPCMResampler extracts mono safely.
        let tapSampleRate = inputFormat.sampleRate > 0 ? inputFormat.sampleRate : 48_000
        let tapBufferFrames = AVAudioFrameCount(max(256, Int(tapSampleRate * 0.02)))
        input.installTap(onBus: 0, bufferSize: tapBufferFrames, format: nil) { [weak self] buffer, _ in
            self?.handleCaptured(buffer: buffer)
        }

        engine.prepare()
        try engine.start()
        player.play()
    }

    private func teardownEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        playbackFormat = nil
        pcmResampler.reset()
        captureAccumulator.removeAll(keepingCapacity: false)
        queuedPlaybackBuffers = 0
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
                self?.recoverEngineAfterRouteOrConfigChange()
            }
        }
        #if os(iOS)
        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            guard let self, self.isRunning else { return }
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
            guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable else { return }
            self.recoverEngineAfterRouteOrConfigChange()
        }
        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            self?.handleInterruption(notification)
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
        routeObserver = nil
        interruptionObserver = nil
        #endif
    }

    private func recoverEngineAfterRouteOrConfigChange() {
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            do {
                try self.configureAndStartEngine()
                self.installObservers()
                self.onRouteChanged?(self.hardwareAECEnabled)
            } catch {
                // Keep session alive; next route change or user retry can recover.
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
                self.playerNode?.pause()
                self.engine?.pause()
            case .ended:
                self._isInterrupted = false
                let optsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume) {
                    try? self.configureAndStartEngine()
                    self.installObservers()
                    self.onRouteChanged?(self.hardwareAECEnabled)
                }
            @unknown default:
                break
            }
        }
    }
    #endif

    private func handleCaptured(buffer: AVAudioPCMBuffer) {
        guard isRunning else { return }
        guard let chunk = pcmResampler.convertCaptureToPCM16(buffer), !chunk.isEmpty else { return }

        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            self.captureAccumulator.append(chunk)
            while self.captureAccumulator.count >= self.frameBytes {
                let frame = Data(self.captureAccumulator.prefix(self.frameBytes))
                self.captureAccumulator.removeFirst(self.frameBytes)
                let muted = self.isMuted
                let rms = muted ? Float(0) : DuplexPCMHelper.rms(ofPCM16: frame)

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
