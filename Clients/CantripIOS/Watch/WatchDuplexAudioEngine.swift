import AVFoundation
import Foundation
import OSLog

// watchOS full-duplex audio engine using AVAudioSession (.playAndRecord + .voiceChat) and
// AVAudioEngine with hardware voice processing (setVoiceProcessingEnabled(true)).
// Handles route changes (e.g. built-in speaker <-> AirPods) and audio interruptions cleanly,
// degrading gracefully if voice processing is unavailable on a route.
// Uses shared DuplexBargeInDetector and DuplexPCMHelper from Shared/DuplexVoiceCore.swift.

final class WatchDuplexAudioEngine {
    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?
    var onRouteChanged: ((Bool, String) -> Void)?

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "duplex-audio")

    private let audioQueue = DispatchQueue(label: "com.cantrip.watch.duplex-audio", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()

    private let stateLock = NSLock()
    private var _isRunning = false
    private var _isMuted = false
    private var _isAssistantSpeaking = false
    private var _isInterrupted = false
    private(set) var hardwareAECEnabled = false
    private(set) var voiceProcessingDegraded = false

    private var routeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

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

        installSessionObservers()
        do {
            try configureAndStartEngine()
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
        guard let buffer = DuplexPCMHelper.pcmBuffer(fromPCM16: pcm16Data, sampleRate: rate) else { return }
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning, !self._isInterrupted else { return }
            if !player.isPlaying { player.play() }
            player.scheduleBuffer(buffer, completionHandler: nil)
        }
    }

    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            player.stop()
            player.reset()
            if !self._isInterrupted { player.play() }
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
        teardownEngine()
        hardwareAECEnabled = false
        voiceProcessingDegraded = false

        if wasRunning {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Engine & Session lifecycle

    private func configureAndStartEngine() throws {
        teardownEngine()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
        try session.setActive(true)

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

        guard let targetPCM16 = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: true
        ), let playFloat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw CantripWatchError.recordingFailed
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFloat)

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CantripWatchError.recordingFailed
        }
        let conv = AVAudioConverter(from: inputFormat, to: targetPCM16)
        self.engine = engine
        self.playerNode = player
        self.converter = conv
        self.targetFormat = targetPCM16
        self.captureAccumulator.removeAll(keepingCapacity: true)

        let tapFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate * 0.02)))
        input.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { [weak self] buffer, _ in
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
        converter = nil
        captureAccumulator.removeAll(keepingCapacity: false)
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
        audioQueue.async { [weak self] in
            guard let self, self.isRunning, !self._isInterrupted else { return }
            do {
                try self.configureAndStartEngine()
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
                }
            @unknown default:
                break
            }
        }
    }

    private func handleCaptured(buffer: AVAudioPCMBuffer) {
        guard isRunning, let targetFormat, let converter else { return }
        let ratio = targetFormat.sampleRate / max(1, buffer.format.sampleRate)
        let estimatedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else { return }

        var consumed = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard convError == nil, outBuffer.frameLength > 0,
              let int16Ptr = outBuffer.int16ChannelData?[0] else { return }

        let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
        let chunk = Data(bytes: int16Ptr, count: byteCount)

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
