import AVFoundation
import Foundation

// Platform-agnostic Option 2 local full-duplex voice wire protocol, binary audio framing,
// PCM16 RMS/buffer utilities, and barge-in detector.
// Shared single source compiled by CantripIOS (Hermes), CantripFamiliar, CantripGatewayMac,
// and CantripWatch.

// MARK: - Binary Audio Frame (v1)

struct DuplexVoiceAudioPacket: Equatable, Sendable {
    static let headerBytes = 8
    static let version: UInt8 = 1
    static let defaultSampleRate = 24_000
    static let defaultFrameMs = 20
    /// 20 ms @ 24 kHz mono PCM16 = 480 samples = 960 bytes.
    static let defaultPCM16FrameBytes = (defaultSampleRate / 1000) * defaultFrameMs * 2

    enum Codec: UInt8, Equatable, Sendable {
        case pcm16 = 1
        case opus = 2

        var wireName: String {
            switch self {
            case .pcm16: return "pcm16"
            case .opus: return "opus"
            }
        }
    }

    var codec: Codec
    var sampleRate: Int
    var sequence: UInt32
    var payload: Data

    func encode() -> Data {
        var out = Data(capacity: Self.headerBytes + payload.count)
        out.append(Self.version)
        out.append(codec.rawValue)
        var srDiv100 = UInt16(min(max(sampleRate / 100, 80), 480)).bigEndian
        withUnsafeBytes(of: &srDiv100) { out.append(contentsOf: $0) }
        var seqBE = sequence.bigEndian
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func decode(_ data: Data) -> Self? {
        guard data.count >= headerBytes else { return nil }
        let base = data.startIndex
        guard data[base] == version,
              let codec = Codec(rawValue: data[base + 1]) else { return nil }
        let srDiv100 = (UInt16(data[base + 2]) << 8) | UInt16(data[base + 3])
        let seq = (UInt32(data[base + 4]) << 24)
            | (UInt32(data[base + 5]) << 16)
            | (UInt32(data[base + 6]) << 8)
            | UInt32(data[base + 7])
        return Self(
            codec: codec,
            sampleRate: Int(srDiv100) * 100,
            sequence: seq,
            payload: Data(data[(base + headerBytes)...])
        )
    }
}

// MARK: - JSON Control Events

enum DuplexVoiceControlEvent: Equatable, Sendable {
    case sessionReady(sessionID: String, model: String, sampleRate: Int, epoch: Int)
    case transcriptDelta(role: String, text: String, isFinal: Bool, turnID: String?)
    case assistantState(state: String, epoch: Int)
    case delegateRequest(callID: String, prompt: String, ackSpoken: String?)
    case delegateProgress(callID: String, status: String, detail: String)
    case delegateResult(callID: String, ok: Bool, spoken: String, summary: String, error: String?)
    case watchSurface(json: String)
    case watchSurfaceState(surfaceID: String, status: String, detail: String?)
    case watchSurfaceRemove(surfaceID: String, reason: String?)
    /// What a client that draws displays puts on screen (`display.*`, `timer.command`): the whole event.
    /// The Mac sends them only to a client that asked in `session.start`; every other client ignores them.
    case screen(json: String)
    case sessionError(code: String, message: String, recoverable: Bool, fallbackToOnDevice: Bool)
    case pong(ts: Int)
    case unknown(type: String)

    static func parse(_ jsonText: String) -> Self? {
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        switch type {
        case "session.ready":
            return .sessionReady(
                sessionID: obj["sessionId"] as? String ?? "",
                model: obj["model"] as? String ?? "local-duplex",
                sampleRate: obj["sampleRate"] as? Int ?? DuplexVoiceAudioPacket.defaultSampleRate,
                epoch: obj["epoch"] as? Int ?? 0
            )
        case "transcript.delta":
            return .transcriptDelta(
                role: obj["role"] as? String ?? "assistant",
                text: obj["text"] as? String ?? "",
                isFinal: obj["final"] as? Bool ?? false,
                turnID: obj["turnId"] as? String
            )
        case "assistant.state":
            return .assistantState(
                state: obj["state"] as? String ?? "listening",
                epoch: obj["epoch"] as? Int ?? 0
            )
        case "delegate.request":
            return .delegateRequest(
                callID: obj["callId"] as? String ?? "",
                prompt: obj["prompt"] as? String ?? "",
                ackSpoken: obj["ackSpoken"] as? String
            )
        case "delegate.progress":
            return .delegateProgress(
                callID: obj["callId"] as? String ?? "",
                status: obj["status"] as? String ?? "thinking",
                detail: obj["detail"] as? String ?? "Working in Home…"
            )
        case "delegate.result":
            return .delegateResult(
                callID: obj["callId"] as? String ?? "",
                ok: obj["ok"] as? Bool ?? false,
                spoken: obj["spoken"] as? String ?? "",
                summary: obj["summary"] as? String ?? "",
                error: obj["error"] as? String
            )
        case "watch.surface":
            if let surfaceObj = obj["surface"],
               JSONSerialization.isValidJSONObject(surfaceObj),
               let encoded = try? JSONSerialization.data(withJSONObject: surfaceObj),
               let raw = String(data: encoded, encoding: .utf8) {
                return .watchSurface(json: raw)
            }
            return .unknown(type: type)
        case "watch.surface.state":
            return .watchSurfaceState(
                surfaceID: obj["surfaceId"] as? String ?? "",
                status: obj["status"] as? String ?? "",
                detail: obj["detail"] as? String
            )
        case "watch.surface.remove":
            return .watchSurfaceRemove(
                surfaceID: obj["surfaceId"] as? String ?? "",
                reason: obj["reason"] as? String
            )
        case "display.show", "display.state", "display.clear", "timer.command":
            return .screen(json: jsonText)
        case "session.error":
            return .sessionError(
                code: obj["code"] as? String ?? "error",
                message: obj["message"] as? String ?? "Duplex voice error",
                recoverable: obj["recoverable"] as? Bool ?? false,
                fallbackToOnDevice: obj["fallbackToOnDevice"] as? Bool ?? true
            )
        case "pong":
            return .pong(ts: obj["ts"] as? Int ?? 0)
        default:
            return .unknown(type: type)
        }
    }

    static func encodeJSON(_ payload: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let str = String(data: data, encoding: .utf8) else { return nil }
        return str
    }

    static func sessionStartJSON(sessionID: String, codec: DuplexVoiceAudioPacket.Codec = .pcm16,
                                 sampleRate: Int = DuplexVoiceAudioPacket.defaultSampleRate,
                                 frameMs: Int = DuplexVoiceAudioPacket.defaultFrameMs,
                                 systemHint: String? = nil,
                                 location: [String: Any]? = nil,
                                 displays: Bool = false) -> String {
        var obj: [String: Any] = [
            "type": "session.start",
            "sessionId": sessionID,
            "codec": codec.wireName,
            "sampleRate": sampleRate,
            "channels": 1,
            "frameMs": frameMs,
        ]
        if let systemHint, !systemHint.isEmpty { obj["systemHint"] = systemHint }
        if let location, !location.isEmpty, JSONSerialization.isValidJSONObject(location) {
            obj["location"] = location
        }
        if displays { obj["displays"] = 1 }
        return encodeJSON(obj) ?? #"{"type":"session.start"}"#
    }

    static func clientLocationJSON(_ location: [String: Any]?) -> String {
        var obj: [String: Any] = ["type": "client.location"]
        if let location, !location.isEmpty, JSONSerialization.isValidJSONObject(location) {
            obj["location"] = location
        } else {
            obj["location"] = NSNull()
        }
        return encodeJSON(obj) ?? #"{"type":"client.location","location":null}"#
    }

    static func bargeInJSON(epoch: Int) -> String {
        encodeJSON(["type": "barge_in", "epoch": epoch]) ?? #"{"type":"barge_in"}"#
    }

    static func audioMuteJSON(_ muted: Bool) -> String {
        encodeJSON(["type": "audio.mute", "muted": muted]) ?? #"{"type":"audio.mute"}"#
    }

    static func audioTelemetryJSON(event: String, strategy: String, detail: String) -> String {
        encodeJSON([
            "type": "audio.telemetry",
            "event": event,
            "strategy": strategy,
            "detail": String(detail.prefix(240)),
        ]) ?? #"{"type":"audio.telemetry"}"#
    }

    static func sessionStopJSON(reason: String = "user_ended") -> String {
        encodeJSON(["type": "session.stop", "reason": reason]) ?? #"{"type":"session.stop"}"#
    }

    static func pingJSON(ts: Int = Int(Date().timeIntervalSince1970)) -> String {
        encodeJSON(["type": "ping", "ts": ts]) ?? #"{"type":"ping"}"#
    }
}

// MARK: - Host Status & Capability Models

struct CantripDuplexVoiceCapabilities: Codable, Equatable, Sendable {
    var codecs: [String] = ["pcm16"]
    var sampleRates: [Int] = [24_000]
    var fullDuplex: Bool = true
    var bargeIn: Bool = true
    var toolDelegation: Bool = true
}

struct CantripDuplexBrainChoice: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var label: String
    var detail: String? = nil
}

struct CantripDuplexVoiceStatus: Decodable, Equatable, Sendable {
    var enabled: Bool
    var configured: Bool
    var reachable: Bool
    var fallbackToOnDevice: Bool
    var workerURL: String?
    var model: String?
    var protocolVersion: Int
    var capabilities: CantripDuplexVoiceCapabilities?
    var latencyMs: Int?
    var reason: String?
    var activeSessions: Int
    var checkedAt: String?
    var brainModel: String?
    var brainEffort: String?
    var resolvedBrain: String?
    var brainChoices: [CantripDuplexBrainChoice]?

    init(enabled: Bool = false, configured: Bool = false, reachable: Bool = false,
         fallbackToOnDevice: Bool = true, workerURL: String? = nil, model: String? = nil,
         protocolVersion: Int = 1, capabilities: CantripDuplexVoiceCapabilities? = nil,
         latencyMs: Int? = nil, reason: String? = nil, activeSessions: Int = 0, checkedAt: String? = nil,
         brainModel: String? = nil, brainEffort: String? = nil, resolvedBrain: String? = nil,
         brainChoices: [CantripDuplexBrainChoice]? = nil) {
        self.enabled = enabled
        self.configured = configured
        self.reachable = reachable
        self.fallbackToOnDevice = fallbackToOnDevice
        self.workerURL = workerURL
        self.model = model
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.latencyMs = latencyMs
        self.reason = reason
        self.activeSessions = activeSessions
        self.checkedAt = checkedAt
        self.brainModel = brainModel
        self.brainEffort = brainEffort
        self.resolvedBrain = resolvedBrain
        self.brainChoices = brainChoices
    }

    static let offline = CantripDuplexVoiceStatus(
        enabled: false, configured: false, reachable: false, fallbackToOnDevice: true,
        reason: "Studio duplex voice worker is offline."
    )
}

// MARK: - Barge-in & PCM16 Audio Helpers

/// Pure voice-activity barge-in detector over 20 ms RMS readings (shared by iOS, Familiar & Watch).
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

/// Detects dead/wedged iOS audio-capture paths (e.g. CarAudio + VoiceProcessingIO or iOS 27
/// AVAudioEngine all-zero capture stalls) that emit exact `0.0000` digital silence continuously
/// without throwing an error. Real microphones always carry a hardware noise floor (`rms > 1e-5`).
struct DuplexCaptureSilenceWatchdog: Equatable, Sendable {
    static let nonZeroFloorRMS: Float = 0.00002
    var midCallZeroFrameLimit: Int = 150 // 3.0 s @ 20 ms frames

    private(set) var emittedFrames: Int = 0
    private(set) var nonZeroFrames: Int = 0
    private(set) var consecutiveZeroFrames: Int = 0
    private(set) var maxRMS: Float = 0

    mutating func reset() {
        emittedFrames = 0
        nonZeroFrames = 0
        consecutiveZeroFrames = 0
        maxRMS = 0
    }

    /// Records one 20 ms frame. Returns `true` when an active mic abruptly drops to exact
    /// digital silence for `midCallZeroFrameLimit` consecutive unmuted frames.
    mutating func record(rms: Float, muted: Bool) -> Bool {
        emittedFrames += 1
        if muted {
            consecutiveZeroFrames = 0
            return false
        }
        if rms > maxRMS { maxRMS = rms }
        if rms >= Self.nonZeroFloorRMS {
            nonZeroFrames += 1
            consecutiveZeroFrames = 0
            return false
        }
        consecutiveZeroFrames += 1
        if nonZeroFrames > 0, consecutiveZeroFrames >= midCallZeroFrameLimit {
            consecutiveZeroFrames = 0
            return true
        }
        return false
    }

    /// True if startup produced either zero frames or 100% exact-zero silence while unmuted.
    func isStalledAtStartup(muted: Bool) -> Bool {
        if emittedFrames == 0 { return true }
        return !muted && nonZeroFrames == 0
    }
}

/// Computes normalized RMS [0...1] and converts PCM16 little-endian mono frames to Float32 playback buffers.
enum DuplexPCMHelper {
    /// Minimum RMS considered active speech when inferring state from incoming audio packets.
    static let speechActivityRMSThreshold: Float = 0.015
    /// Below this RMS while idle/listening, incoming comfort-silence packets are skipped to prevent playback backlog.
    static let idleSilenceRMSThreshold: Float = 0.003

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

/// Converts arbitrary hardware/VoiceProcessingIO capture buffers (including 3–9 channel iOS AEC
/// layouts that AVAudioConverter silently zeroes when downmixing directly) into 24 kHz mono PCM16,
/// and adapts incoming PCM16 playback packets to the engine's playback sample rate.
final class DuplexPCMResampler {
    let targetSampleRate: Double
    private let lock = NSLock()
    private var captureConverter: AVAudioConverter?
    private var captureSourceRate: Double = 0
    private let targetPCM16Format: AVAudioFormat?

    init(targetSampleRate: Double = Double(DuplexVoiceAudioPacket.defaultSampleRate)) {
        self.targetSampleRate = targetSampleRate
        self.targetPCM16Format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        )
    }

    func reset() {
        lock.lock()
        captureConverter = nil
        captureSourceRate = 0
        lock.unlock()
    }

    /// Extracts a 1-channel Float32 buffer at the input buffer's native sample rate.
    /// When `setVoiceProcessingEnabled(true)` is active on iOS/watchOS, `AVAudioInputNode`
    /// commonly exposes 3, 5, or 9 discrete channels with the AEC uplink on channel 0.
    /// Feeding that multi-channel layout directly into `AVAudioConverter` yields all-zero silence.
    static func extractMonoFloat32(from buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        let sampleRate = buffer.format.sampleRate
        guard frames > 0, channels > 0, sampleRate > 0 else { return nil }
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength) else {
            return nil
        }
        mono.frameLength = buffer.frameLength
        guard let dst = mono.floatChannelData?[0] else { return nil }

        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            if buffer.format.isInterleaved {
                let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let raw = abl.first?.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                if channels == 1 {
                    dst.update(from: raw, count: frames)
                } else {
                    extractBestMono(channels: channels, frames: frames, dst: dst) { ch, idx in
                        raw[idx * channels + ch]
                    }
                }
            } else {
                guard let chData = buffer.floatChannelData else { return nil }
                if channels == 1 {
                    dst.update(from: chData[0], count: frames)
                } else {
                    var channelRMS = [Float](repeating: 0, count: channels)
                    var maxRMS: Float = 0
                    var maxChannel = 0
                    for c in 0..<channels {
                        let ptr = chData[c]
                        var sumSq: Float = 0
                        for i in 0..<frames {
                            let s = ptr[i]
                            sumSq += s * s
                        }
                        let rms = sqrt(sumSq / Float(frames))
                        channelRMS[c] = rms
                        if rms > maxRMS {
                            maxRMS = rms
                            maxChannel = c
                        }
                    }
                    if maxRMS <= 1e-7 {
                        dst.initialize(repeating: 0, count: frames)
                    } else if channels == 2, channelRMS[0] >= maxRMS * 0.1, channelRMS[1] >= maxRMS * 0.1 {
                        let p0 = chData[0]
                        let p1 = chData[1]
                        for i in 0..<frames { dst[i] = (p0[i] + p1[i]) * 0.5 }
                    } else if channels >= 3, channelRMS[0] >= 1e-5 || channelRMS[0] >= maxRMS * 0.25 {
                        // VoiceProcessingIO places the echo-cancelled uplink on channel 0.
                        dst.update(from: chData[0], count: frames)
                    } else {
                        dst.update(from: chData[maxChannel], count: frames)
                    }
                }
            }

        case .pcmFormatInt16:
            if buffer.format.isInterleaved {
                let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let raw = abl.first?.mData?.assumingMemoryBound(to: Int16.self) else { return nil }
                if channels == 1 {
                    for i in 0..<frames { dst[i] = Float(raw[i]) / 32768.0 }
                } else {
                    extractBestMono(channels: channels, frames: frames, dst: dst) { ch, idx in
                        Float(raw[idx * channels + ch]) / 32768.0
                    }
                }
            } else if let chData = buffer.int16ChannelData {
                if channels == 1 {
                    let src = chData[0]
                    for i in 0..<frames { dst[i] = Float(src[i]) / 32768.0 }
                } else {
                    extractBestMono(channels: channels, frames: frames, dst: dst) { ch, idx in
                        Float(chData[ch][idx]) / 32768.0
                    }
                }
            } else {
                return nil
            }

        case .pcmFormatInt32:
            if buffer.format.isInterleaved {
                let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                guard let raw = abl.first?.mData?.assumingMemoryBound(to: Int32.self) else { return nil }
                extractBestMono(channels: channels, frames: frames, dst: dst) { ch, idx in
                    Float(raw[idx * channels + ch]) / Float(Int32.max)
                }
            } else if let chData = buffer.int32ChannelData {
                extractBestMono(channels: channels, frames: frames, dst: dst) { ch, idx in
                    Float(chData[ch][idx]) / Float(Int32.max)
                }
            } else {
                return nil
            }

        default:
            return nil
        }
        return mono
    }

    private static func extractBestMono(
        channels: Int,
        frames: Int,
        dst: UnsafeMutablePointer<Float>,
        sample: (_ channel: Int, _ frame: Int) -> Float
    ) {
        var channelRMS = [Float](repeating: 0, count: channels)
        var maxRMS: Float = 0
        var maxChannel = 0
        for c in 0..<channels {
            var sumSq: Float = 0
            for i in 0..<frames {
                let s = sample(c, i)
                sumSq += s * s
            }
            let rms = sqrt(sumSq / Float(frames))
            channelRMS[c] = rms
            if rms > maxRMS {
                maxRMS = rms
                maxChannel = c
            }
        }
        if maxRMS <= 1e-7 {
            dst.initialize(repeating: 0, count: frames)
        } else if channels == 2, channelRMS[0] >= maxRMS * 0.1, channelRMS[1] >= maxRMS * 0.1 {
            for i in 0..<frames { dst[i] = (sample(0, i) + sample(1, i)) * 0.5 }
        } else if channels >= 3, channelRMS[0] >= 1e-5 || channelRMS[0] >= maxRMS * 0.25 {
            for i in 0..<frames { dst[i] = sample(0, i) }
        } else {
            for i in 0..<frames { dst[i] = sample(maxChannel, i) }
        }
    }

    /// Extracts a 1-channel Float32 buffer straight from a real-time `AVAudioSinkNode` `AudioBufferList`.
    /// Works across planar and interleaved Float32 / Int16 / Int32 layouts, including 3–9 channel
    /// VoiceProcessingIO layouts (selecting channel 0 uplink when present).
    static func extractMonoFloat32(
        from audioBufferList: UnsafePointer<AudioBufferList>,
        frameCount: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        let frames = Int(frameCount)
        let channels = Int(format.channelCount)
        let sampleRate = format.sampleRate
        guard frames > 0, channels > 0, sampleRate > 0 else { return nil }
        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ), let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: frameCount) else {
            return nil
        }
        mono.frameLength = frameCount
        guard let dst = mono.floatChannelData?[0] else { return nil }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
        guard !abl.isEmpty else { return nil }

        switch format.commonFormat {
        case .pcmFormatFloat32:
            if format.isInterleaved || abl.count == 1 {
                guard let mData = abl[0].mData else { return nil }
                let raw = mData.assumingMemoryBound(to: Float.self)
                let availChannels = max(1, Int(abl[0].mNumberChannels))
                let availFrames = Int(abl[0].mDataByteSize) / (MemoryLayout<Float>.size * availChannels)
                let count = min(frames, availFrames)
                guard count > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(count)
                if availChannels == 1 {
                    dst.update(from: raw, count: count)
                } else {
                    extractBestMono(channels: availChannels, frames: count, dst: dst) { ch, idx in
                        raw[idx * availChannels + ch]
                    }
                }
            } else {
                let availChannels = min(channels, abl.count)
                guard availChannels > 0 else { return nil }
                var minFrames = frames
                var ptrs: [UnsafePointer<Float>] = []
                ptrs.reserveCapacity(availChannels)
                for c in 0..<availChannels {
                    guard let mData = abl[c].mData else { return nil }
                    let f = Int(abl[c].mDataByteSize) / MemoryLayout<Float>.size
                    minFrames = min(minFrames, f)
                    ptrs.append(UnsafePointer(mData.assumingMemoryBound(to: Float.self)))
                }
                guard minFrames > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(minFrames)
                if availChannels == 1 {
                    dst.update(from: ptrs[0], count: minFrames)
                } else {
                    extractBestMono(channels: availChannels, frames: minFrames, dst: dst) { ch, idx in
                        ptrs[ch][idx]
                    }
                }
            }

        case .pcmFormatInt16:
            if format.isInterleaved || abl.count == 1 {
                guard let mData = abl[0].mData else { return nil }
                let raw = mData.assumingMemoryBound(to: Int16.self)
                let availChannels = max(1, Int(abl[0].mNumberChannels))
                let availFrames = Int(abl[0].mDataByteSize) / (MemoryLayout<Int16>.size * availChannels)
                let count = min(frames, availFrames)
                guard count > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(count)
                if availChannels == 1 {
                    for i in 0..<count { dst[i] = Float(raw[i]) / 32768.0 }
                } else {
                    extractBestMono(channels: availChannels, frames: count, dst: dst) { ch, idx in
                        Float(raw[idx * availChannels + ch]) / 32768.0
                    }
                }
            } else {
                let availChannels = min(channels, abl.count)
                guard availChannels > 0 else { return nil }
                var minFrames = frames
                var ptrs: [UnsafePointer<Int16>] = []
                ptrs.reserveCapacity(availChannels)
                for c in 0..<availChannels {
                    guard let mData = abl[c].mData else { return nil }
                    let f = Int(abl[c].mDataByteSize) / MemoryLayout<Int16>.size
                    minFrames = min(minFrames, f)
                    ptrs.append(UnsafePointer(mData.assumingMemoryBound(to: Int16.self)))
                }
                guard minFrames > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(minFrames)
                if availChannels == 1 {
                    for i in 0..<minFrames { dst[i] = Float(ptrs[0][i]) / 32768.0 }
                } else {
                    extractBestMono(channels: availChannels, frames: minFrames, dst: dst) { ch, idx in
                        Float(ptrs[ch][idx]) / 32768.0
                    }
                }
            }

        case .pcmFormatInt32:
            if format.isInterleaved || abl.count == 1 {
                guard let mData = abl[0].mData else { return nil }
                let raw = mData.assumingMemoryBound(to: Int32.self)
                let availChannels = max(1, Int(abl[0].mNumberChannels))
                let availFrames = Int(abl[0].mDataByteSize) / (MemoryLayout<Int32>.size * availChannels)
                let count = min(frames, availFrames)
                guard count > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(count)
                extractBestMono(channels: availChannels, frames: count, dst: dst) { ch, idx in
                    Float(raw[idx * availChannels + ch]) / Float(Int32.max)
                }
            } else {
                let availChannels = min(channels, abl.count)
                guard availChannels > 0 else { return nil }
                var minFrames = frames
                var ptrs: [UnsafePointer<Int32>] = []
                ptrs.reserveCapacity(availChannels)
                for c in 0..<availChannels {
                    guard let mData = abl[c].mData else { return nil }
                    let f = Int(abl[c].mDataByteSize) / MemoryLayout<Int32>.size
                    minFrames = min(minFrames, f)
                    ptrs.append(UnsafePointer(mData.assumingMemoryBound(to: Int32.self)))
                }
                guard minFrames > 0 else { return nil }
                mono.frameLength = AVAudioFrameCount(minFrames)
                extractBestMono(channels: availChannels, frames: minFrames, dst: dst) { ch, idx in
                    Float(ptrs[ch][idx]) / Float(Int32.max)
                }
            }

        default:
            return nil
        }

        return mono
    }

    /// Converts any captured microphone `AVAudioPCMBuffer` into little-endian mono PCM16 bytes at `targetSampleRate`.
    func convertCaptureToPCM16(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let mono = Self.extractMonoFloat32(from: buffer) else { return nil }
        return convertMonoFloat32ToPCM16(mono)
    }

    /// Converts a pre-extracted 1-channel Float32 `AVAudioPCMBuffer` into little-endian mono PCM16 bytes.
    func convertMonoFloat32ToPCM16(_ mono: AVAudioPCMBuffer) -> Data? {
        let sourceRate = mono.format.sampleRate
        let frames = Int(mono.frameLength)
        guard frames > 0, sourceRate > 0 else { return nil }

        // Direct fast path when hardware already delivers target sample rate (avoids converter prime delay).
        if abs(sourceRate - targetSampleRate) < 1.0, let src = mono.floatChannelData?[0] {
            var data = Data(count: frames * MemoryLayout<Int16>.size)
            data.withUnsafeMutableBytes { raw in
                let dst = raw.bindMemory(to: Int16.self)
                for i in 0..<frames {
                    let clamped = max(-1.0, min(1.0, src[i]))
                    let scaled = clamped >= 1.0 ? 32767.0 : (clamped * 32768.0)
                    dst[i] = Int16(max(-32768.0, min(32767.0, scaled))).littleEndian
                }
            }
            return data
        }

        guard let targetPCM16Format else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if captureConverter == nil || abs(captureSourceRate - sourceRate) >= 1.0 {
            captureConverter = AVAudioConverter(from: mono.format, to: targetPCM16Format)
            captureSourceRate = sourceRate
        }
        guard let converter = captureConverter else { return nil }

        let ratio = targetSampleRate / sourceRate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(frames) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetPCM16Format, frameCapacity: estimatedFrames) else {
            return nil
        }
        var consumed = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return mono
        }
        guard convError == nil, outBuffer.frameLength > 0,
              let int16Ptr = outBuffer.int16ChannelData?[0] else { return nil }
        return Data(bytes: int16Ptr, count: Int(outBuffer.frameLength) * MemoryLayout<Int16>.size)
    }

    /// Converts incoming PCM16 mono bytes at `sourceSampleRate` into a Float32 playback buffer at `targetSampleRate`.
    static func playbackBuffer(
        fromPCM16 data: Data,
        sourceSampleRate: Double,
        targetSampleRate: Double
    ) -> AVAudioPCMBuffer? {
        let rate = sourceSampleRate > 0 ? sourceSampleRate : targetSampleRate
        guard let sourceBuffer = DuplexPCMHelper.pcmBuffer(fromPCM16: data, sampleRate: rate) else { return nil }
        if abs(rate - targetSampleRate) < 1.0 {
            return sourceBuffer
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: sourceBuffer.format, to: targetFormat) else {
            return nil
        }
        let ratio = targetSampleRate / rate
        let estimatedFrames = AVAudioFrameCount(ceil(Double(sourceBuffer.frameLength) * ratio)) + 32
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else {
            return nil
        }
        var consumed = false
        var convError: NSError?
        converter.convert(to: outBuffer, error: &convError) { _, outStatus in
            if consumed {
                outStatus.pointee = .endOfStream
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return sourceBuffer
        }
        guard convError == nil, outBuffer.frameLength > 0 else { return nil }
        return outBuffer
    }
}

/// Client-side jitter pre-roll and frame coalescer for streaming 20 ms Float32 mono playback buffers.
/// - On cold start or after an underrun (`queuedBuffers == 0`), holds `preRollFrames` (e.g. 4 frames
///   = 80 ms on Watch, 3 frames = 60 ms on iOS) before releasing audio so Wi-Fi/Tailscale/LTE jitter
///   does not starve `AVAudioPlayerNode` into repeated skips.
/// - While playback is active (`queuedBuffers > 0`), coalesces `coalesceFrames` (2 frames = 40 ms)
///   into a single contiguous `AVAudioPCMBuffer`, halving `AVAudioPlayerNode` scheduling overhead.
/// - Pairs with a short tail-flush timer so sentence endings never clip, and clears instantly on barge-in.
struct DuplexPlaybackBufferAccumulator {
    let preRollFrames: Int
    let coalesceFrames: Int
    private var pending: [AVAudioPCMBuffer] = []
    private var primed: Bool = false

    init(preRollFrames: Int = 4, coalesceFrames: Int = 2) {
        self.preRollFrames = max(1, preRollFrames)
        self.coalesceFrames = max(1, coalesceFrames)
    }

    var isEmpty: Bool { pending.isEmpty }
    var pendingCount: Int { pending.count }

    /// Appends one decoded playback frame and returns a contiguous buffer once the pre-roll
    /// (cold start / post-underrun) or steady-state coalescing threshold is reached.
    mutating func append(_ buffer: AVAudioPCMBuffer, queuedBuffers: Int) -> AVAudioPCMBuffer? {
        if queuedBuffers == 0 {
            primed = false
        }
        if let first = pending.first, abs(first.format.sampleRate - buffer.format.sampleRate) >= 1.0 {
            let previous = drain()
            pending.append(buffer)
            primed = true
            return previous
        }
        pending.append(buffer)
        let needed = primed ? coalesceFrames : preRollFrames
        guard pending.count >= needed else { return nil }
        primed = true
        return drain()
    }

    /// Combines any buffered frames into one contiguous Float32 mono buffer (for tail flush).
    mutating func drain() -> AVAudioPCMBuffer? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll(keepingCapacity: true) }
        if pending.count == 1 {
            primed = true
            return pending[0]
        }
        let format = pending[0].format
        let totalFrames = pending.reduce(0) { $0 + Int($1.frameLength) }
        guard totalFrames > 0,
              let combined = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let dst = combined.floatChannelData?[0] else {
            return pending.last
        }
        var offset = 0
        for chunk in pending {
            let count = Int(chunk.frameLength)
            if count > 0, let src = chunk.floatChannelData?[0] {
                dst.advanced(by: offset).update(from: src, count: count)
                offset += count
            }
        }
        combined.frameLength = AVAudioFrameCount(offset)
        primed = true
        return combined
    }

    /// Discards all buffered frames immediately (on barge-in, flush, interruption, or stop).
    mutating func reset() {
        pending.removeAll(keepingCapacity: false)
        primed = false
    }
}

/// Lock-protected playback ingress gate shared by `WatchDuplexController` and `DuplexVoiceController`
/// so incoming binary WebSocket audio frames decode and enqueue onto the audio engine completely off
/// `@MainActor` (zero SwiftUI main-thread blocking) while keeping UI level updates throttled.
final class DuplexPlaybackIngressGate: @unchecked Sendable {
    enum AudioDecision: Equatable {
        case enqueue(payload: Data, sampleRate: Int, flipToSpeaking: Bool)
        case drop(clearPlaybackLevel: Bool)
    }

    private let lock = NSLock()
    private var workerControlsAssistantState = false
    private var isAssistantSpeaking = false
    private var bargeInSuppressUntil: Date?
    private var lastInboundActivityAt: Date = .distantPast
    private var lastPlaybackLevelReportAt: CFAbsoluteTime = 0

    func reset(markActiveNow: Bool = false) {
        lock.lock()
        workerControlsAssistantState = false
        isAssistantSpeaking = false
        bargeInSuppressUntil = nil
        lastPlaybackLevelReportAt = 0
        if markActiveNow {
            lastInboundActivityAt = Date()
        }
        lock.unlock()
    }

    func markInboundActivity(now: Date = Date()) {
        lock.lock()
        lastInboundActivityAt = now
        lock.unlock()
    }

    func secondsSinceLastInboundActivity(now: Date = Date()) -> TimeInterval {
        lock.lock()
        let last = lastInboundActivityAt
        lock.unlock()
        return now.timeIntervalSince(last)
    }

    func setBargeInSuppression(until date: Date?) {
        lock.lock()
        bargeInSuppressUntil = date
        if date != nil {
            isAssistantSpeaking = false
        }
        lock.unlock()
    }

    func setWorkerAssistantState(speaking: Bool) {
        lock.lock()
        workerControlsAssistantState = true
        isAssistantSpeaking = speaking
        bargeInSuppressUntil = nil
        lock.unlock()
    }

    func shouldReportPlaybackLevel(
        interval: CFAbsoluteTime = 0.075,
        forceZero: Bool = false,
        now: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if forceZero || (now - lastPlaybackLevelReportAt) >= interval {
            lastPlaybackLevelReportAt = now
            return true
        }
        return false
    }

    func evaluateIncomingAudio(_ data: Data, now: Date = Date()) -> AudioDecision {
        guard let packet = DuplexVoiceAudioPacket.decode(data),
              packet.codec == .pcm16 else {
            return .drop(clearPlaybackLevel: false)
        }
        let rms = DuplexPCMHelper.rms(ofPCM16: packet.payload)
        lock.lock()
        if let until = bargeInSuppressUntil {
            if now < until {
                lock.unlock()
                return .drop(clearPlaybackLevel: false)
            }
            bargeInSuppressUntil = nil
        }
        var flipToSpeaking = false
        if !workerControlsAssistantState,
           rms >= DuplexPCMHelper.speechActivityRMSThreshold,
           !isAssistantSpeaking {
            isAssistantSpeaking = true
            flipToSpeaking = true
        }
        let speaking = isAssistantSpeaking
        lock.unlock()

        if !speaking, rms < DuplexPCMHelper.idleSilenceRMSThreshold {
            return .drop(clearPlaybackLevel: true)
        }
        return .enqueue(payload: packet.payload, sampleRate: packet.sampleRate, flipToSpeaking: flipToSpeaking)
    }
}
