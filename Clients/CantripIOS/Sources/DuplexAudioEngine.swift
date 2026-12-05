import AVFoundation
import Foundation

// Full-duplex hardware-AEC audio engine shared by Cantrip iOS and Familiar.
// Configures AVAudioSession (.playAndRecord, mode .voiceChat) + hardware voice processing
// (setVoiceProcessingEnabled) so the microphone stays hot during assistant playback without
// feeding speaker audio back into the model, while detecting user barge-in in < 60 ms.

/// Pure voice-activity barge-in detector over 20 ms RMS readings (deterministic and unit-testable).
struct DuplexBargeInDetector: Equatable, Sendable {
    var rmsThreshold: Float = 0.045
    var requiredConsecutiveFrames: Int = 3
    var cooldownFrames: Int = 15

    private(set) var activeFrames: Int = 0
    private(set) var cooldownRemaining: Int = 0

    mutating func reset() {
        activeFrames = 0
        cooldownRemaining = 0
    }

    /// Evaluates one captured 20 ms frame's RMS while the assistant is speaking.
    /// Returns `true` on the frame that triggers barge-in.
    mutating func evaluate(rms: Float, assistantSpeaking: Bool, muted: Bool) -> Bool {
        if cooldownRemaining > 0 { cooldownRemaining -= 1 }
        guard assistantSpeaking, !muted else {
            activeFrames = 0
            return false
        }
        if rms >= rmsThreshold {
            activeFrames += 1
            if activeFrames >= requiredConsecutiveFrames, cooldownRemaining == 0 {
                activeFrames = 0
                cooldownRemaining = cooldownFrames
                return true
            }
        } else {
            activeFrames = 0
        }
        return false
    }
}

/// Computes normalized RMS [0...1] from little-endian Int16 PCM bytes.
enum DuplexPCMHelper {
    static func rms(ofPCM16 data: Data) -> Float {
        let count = data.count / 2
        guard count > 0 else { return 0 }
        var sumSquares: Double = 0
        data.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<count {
                let s = Double(samples[i]) / 32768.0
                sumSquares += s * s
            }
        }
        return Float(min(1.0, sqrt(sumSquares / Double(count))))
    }

    static func pcmBuffer(fromPCM16 data: Data, sampleRate: Double) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(data.count / 2)
        guard frameCount > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return nil }
        buffer.frameLength = frameCount
        guard let dst = buffer.floatChannelData?[0] else { return nil }
        data.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<Int(frameCount) {
                dst[i] = Float(src[i]) / 32768.0
            }
        }
        return buffer
    }
}

/// Full-duplex 24 kHz mono PCM16 audio capture + streaming playback with iOS hardware AEC.
final class DuplexAudioEngine {
    let sampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)
    let frameBytes: Int = DuplexVoiceAudioPacket.defaultPCM16FrameBytes

    var onCapturedFrame: ((Data, Float) -> Void)?
    var onPlaybackLevel: ((Float) -> Void)?
    var onBargeIn: (() -> Void)?

    private let audioQueue = DispatchQueue(label: "com.cantrip.duplex-audio", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var playbackFormat: AVAudioFormat?
    private var captureAccumulator = Data()
    private var bargeInDetector = DuplexBargeInDetector()

    private let stateLock = NSLock()
    private var _isRunning = false
    private var _isMuted = false
    private var _isAssistantSpeaking = false
    private(set) var hardwareAECEnabled = false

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
        bargeInDetector.reset()
        stateLock.unlock()

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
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
            throw NSError(domain: "DuplexAudioEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Audio format unavailable."])
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playFloat)

        let inputFormat = input.outputFormat(forBus: 0)
        let conv = AVAudioConverter(from: inputFormat, to: targetPCM16)
        self.engine = engine
        self.playerNode = player
        self.converter = conv
        self.targetFormat = targetPCM16
        self.playbackFormat = playFloat
        self.captureAccumulator.removeAll(keepingCapacity: true)

        let tapBufferFrames = AVAudioFrameCount(max(256, Int(inputFormat.sampleRate * 0.02)))
        input.installTap(onBus: 0, bufferSize: tapBufferFrames, format: inputFormat) { [weak self] buffer, _ in
            self?.handleCaptured(buffer: buffer)
        }

        engine.prepare()
        try engine.start()
        player.play()
    }

    func enqueuePlayback(pcm16Data: Data, sampleRate incomingRate: Int = DuplexVoiceAudioPacket.defaultSampleRate) {
        guard isRunning, !pcm16Data.isEmpty else { return }
        let level = DuplexPCMHelper.rms(ofPCM16: pcm16Data)
        onPlaybackLevel?(level)
        let rate = Double(incomingRate > 0 ? incomingRate : DuplexVoiceAudioPacket.defaultSampleRate)
        guard let buffer = DuplexPCMHelper.pcmBuffer(fromPCM16: pcm16Data, sampleRate: rate) else { return }
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            if !player.isPlaying { player.play() }
            player.scheduleBuffer(buffer, completionHandler: nil)
        }
    }

    /// Immediately cuts assistant playback on barge-in without stopping the audio engine or mic.
    func flushPlayback() {
        audioQueue.async { [weak self] in
            guard let self, let player = self.playerNode, self.isRunning else { return }
            player.stop()
            player.reset()
            player.play()
            self.onPlaybackLevel?(0)
        }
    }

    func stop() {
        stateLock.lock()
        guard _isRunning else { stateLock.unlock(); return }
        _isRunning = false
        _isAssistantSpeaking = false
        bargeInDetector.reset()
        stateLock.unlock()

        engine?.inputNode.removeTap(onBus: 0)
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        converter = nil
        captureAccumulator.removeAll(keepingCapacity: false)
        hardwareAECEnabled = false

        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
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
            guard let self, self.isRunning else { return }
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
