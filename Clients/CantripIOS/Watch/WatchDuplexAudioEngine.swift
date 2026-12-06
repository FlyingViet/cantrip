import AVFoundation
import Foundation
import OSLog

// watchOS full-duplex audio engine using AVAudioSession (.playAndRecord + .voiceChat) and
// AVAudioEngine with hardware voice processing (setVoiceProcessingEnabled(true)).
// Per Apple TN3135, watchOS requires asynchronous `AVAudioSession.activate(options:completionHandler:)`
// and active audio streaming BEFORE opening a `URLSessionWebSocketTask` on real Watch hardware.
// Handles route changes (e.g. built-in speaker <-> AirPods) and audio interruptions cleanly,
// degrading gracefully if voice processing is unavailable on a route.
// Uses shared DuplexBargeInDetector and DuplexPCMHelper from Shared/DuplexVoiceCore.swift.

final class WatchDuplexAudioEngine {
    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes
    private static let maxQueuedPlaybackBuffers = 20

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool, String) -> Void)?
    var onTelemetry: ((String, String, String) -> Void)?

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "duplex-audio")

    private let audioQueue = DispatchQueue(label: "com.cantrip.watch.duplex-audio", qos: .userInteractive)
    private let pcmResampler: DuplexPCMResampler
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()
    private var silenceWatchdog = DuplexCaptureSilenceWatchdog()
    private var queuedPlaybackBuffers = 0
    private var reportedFirstFrame = false
    private var reportedHealth = false

    private let stateLock = NSLock()
    private var _isRunning = false
    private var _isMuted = false
    private var _isAssistantSpeaking = false
    private var _isInterrupted = false
    private(set) var hardwareAECEnabled = false
    private(set) var voiceProcessingDegraded = false
    private(set) var activeAudioModeLabel: String = "voiceChat"

    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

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

    var currentRouteSummary: String {
        let route = AVAudioSession.sharedInstance().currentRoute
        let ins = route.inputs.map(\.portName).joined(separator: ",")
        let outs = route.outputs.map(\.portName).joined(separator: ",")
        return "\(ins.isEmpty ? "none" : ins)->\(outs.isEmpty ? "none" : outs)"
    }

    /// Asynchronously activates watchOS `AVAudioSession` (`activate(options:completionHandler:)`)
    /// and starts `AVAudioEngine` so low-level WebSocket networking is unlocked per TN3135.
    func start() async throws {
        stateLock.lock()
        guard !_isRunning else { stateLock.unlock(); return }
        _isRunning = true
        _isInterrupted = false
        bargeInDetector.reset()
        stateLock.unlock()

        do {
            try await activateAndStartEngine()
            installSessionObservers()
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

    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            player.stop()
            player.reset()
            self.queuedPlaybackBuffers = 0
            if self.engine?.isRunning == true, !self._isInterrupted { player.play() }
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

        removeSessionObservers()
        audioQueue.sync {
            self.teardownEngine()
        }
        hardwareAECEnabled = false
        voiceProcessingDegraded = false

        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Engine & Session lifecycle

    private static func activateAudioSession(_ session: AVAudioSession) async throws {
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

    private func configureAudioSessionAsync() async throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
            try await Self.activateAudioSession(session)
            activeAudioModeLabel = "voiceChat"
        } catch {
            Self.log.notice("watchOS .voiceChat activation failed (\(error.localizedDescription, privacy: .public)); retrying .default")
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP])
                try await Self.activateAudioSession(session)
                activeAudioModeLabel = "default+hfp"
            } catch {
                try session.setCategory(.playAndRecord, mode: .default, options: [])
                try await Self.activateAudioSession(session)
                activeAudioModeLabel = "default"
            }
        }
    }

    private func activateAndStartEngine() async throws {
        try await configureAudioSessionAsync()
        guard isRunning else { return }
        var startError: Error?
        audioQueue.sync {
            do {
                try self.configureAndStartGraphLocked()
            } catch {
                startError = error
            }
        }
        if let startError { throw startError }
    }

    private func configureAndStartGraphLocked() throws {
        teardownEngine()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let player = AVAudioPlayerNode()

        // Enable hardware voice processing (AEC + noise suppression); degrade cleanly if route rejects it.
        do {
            try input.setVoiceProcessingEnabled(true)
            hardwareAECEnabled = true
            voiceProcessingDegraded = false
        } catch {
            hardwareAECEnabled = false
            voiceProcessingDegraded = true
            Self.log.notice("watchOS voice processing unavailable on route; continuing degraded: \(error.localizedDescription, privacy: .public)")
        }

        guard let playFloat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw CantripWatchError.recordingFailed
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFloat)
        engine.connect(engine.mainMixerNode, to: engine.outputNode, format: nil)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CantripWatchError.recordingFailed
        }
        self.engine = engine
        self.playerNode = player
        self.pcmResampler.reset()
        self.captureAccumulator.removeAll(keepingCapacity: true)
        self.queuedPlaybackBuffers = 0
        self.reportedFirstFrame = false
        self.reportedHealth = false
        self.silenceWatchdog.reset()

        let tapFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate * 0.02)))
        input.installTap(onBus: 0, bufferSize: tapFrames, format: nil) { [weak self] buffer, _ in
            self?.handleCaptured(buffer: buffer)
        }

        engine.prepare()
        try engine.start()
        player.play()

        let routeDesc = currentRouteSummary
        Self.log.info("watchOS duplex audio active: mode=\(self.activeAudioModeLabel, privacy: .public) aec=\(self.hardwareAECEnabled) in=\(inputFormat.channelCount)ch/\(Int(inputFormat.sampleRate))Hz route=\(routeDesc, privacy: .public)")
        onTelemetry?(
            "started",
            "watch-\(activeAudioModeLabel)",
            "aec=\(hardwareAECEnabled) in=\(inputFormat.channelCount)ch/\(Int(inputFormat.sampleRate))Hz route=\(routeDesc)"
        )
    }

    private func teardownEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        pcmResampler.reset()
        captureAccumulator.removeAll(keepingCapacity: false)
        queuedPlaybackBuffers = 0
    }

    private func installSessionObservers() {
        removeSessionObservers()
        let nc = NotificationCenter.default
        routeObserver = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            self?.handleRouteChange(notification)
        }
        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    private func removeSessionObservers() {
        let nc = NotificationCenter.default
        if let routeObserver { nc.removeObserver(routeObserver) }
        if let interruptionObserver { nc.removeObserver(interruptionObserver) }
        routeObserver = nil
        interruptionObserver = nil
    }

    private func handleRouteChange(_ notification: Notification) {
        guard isRunning else { return }
        let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
        let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw) ?? .unknown
        guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override || reason == .routeConfigurationChange else {
            return
        }
        Task { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            do {
                try await self.activateAndStartEngine()
                let label = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "Audio"
                self.onRouteChanged?(self.hardwareAECEnabled, label)
            } catch {
                Self.log.error("watchOS route change recovery failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard isRunning,
              let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            audioQueue.async { [weak self] in
                guard let self, self.isRunning else { return }
                self._isInterrupted = true
                self.playerNode?.pause()
                self.engine?.pause()
            }
        case .ended:
            let optsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optsRaw).contains(.shouldResume)
            Task { [weak self] in
                guard let self, self.isRunning else { return }
                self.audioQueue.sync { self._isInterrupted = false }
                if shouldResume {
                    try? await self.activateAndStartEngine()
                }
            }
        @unknown default:
            break
        }
    }

    private func handleCaptured(buffer: AVAudioPCMBuffer) {
        guard isRunning else { return }
        let srcRate = Int(buffer.format.sampleRate)
        guard let chunk = pcmResampler.convertCaptureToPCM16(buffer), !chunk.isEmpty else { return }

        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            self.captureAccumulator.append(chunk)
            while self.captureAccumulator.count >= self.frameBytes {
                let frame = Data(self.captureAccumulator.prefix(self.frameBytes))
                self.captureAccumulator.removeFirst(self.frameBytes)
                let muted = self.isMuted
                let rms = muted ? Float(0) : DuplexPCMHelper.rms(ofPCM16: frame)

                if !self.reportedFirstFrame {
                    self.reportedFirstFrame = true
                    self.onTelemetry?(
                        "first_frame",
                        "watch-\(self.activeAudioModeLabel)",
                        String(format: "srcRate=%dHz rms=%.4f", srcRate, rms)
                    )
                }
                _ = self.silenceWatchdog.record(rms: rms, muted: muted)
                if !self.reportedHealth, self.silenceWatchdog.emittedFrames >= 150 {
                    self.reportedHealth = true
                    self.onTelemetry?(
                        "audio_health",
                        "watch-\(self.activeAudioModeLabel)",
                        String(
                            format: "frames=%d nonZero=%d maxRMS=%.4f route=%@",
                            self.silenceWatchdog.emittedFrames,
                            self.silenceWatchdog.nonZeroFrames,
                            self.silenceWatchdog.maxRMS,
                            self.currentRouteSummary
                        )
                    )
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
