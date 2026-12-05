import Foundation

// Shared Option 2 local full-duplex voice wire protocol and Cantrip Mac host API bindings.
// Compiled into CantripIOS, CantripFamiliar, and CantripGatewayMac from this single source.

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
                                 systemHint: String? = nil) -> String {
        var obj: [String: Any] = [
            "type": "session.start",
            "sessionId": sessionID,
            "codec": codec.wireName,
            "sampleRate": sampleRate,
            "channels": 1,
            "frameMs": frameMs,
        ]
        if let systemHint, !systemHint.isEmpty { obj["systemHint"] = systemHint }
        return encodeJSON(obj) ?? #"{"type":"session.start"}"#
    }

    static func bargeInJSON(epoch: Int) -> String {
        encodeJSON(["type": "barge_in", "epoch": epoch]) ?? #"{"type":"barge_in"}"#
    }

    static func audioMuteJSON(_ muted: Bool) -> String {
        encodeJSON(["type": "audio.mute", "muted": muted]) ?? #"{"type":"audio.mute"}"#
    }

    static func sessionStopJSON(reason: String = "user_ended") -> String {
        encodeJSON(["type": "session.stop", "reason": reason]) ?? #"{"type":"session.stop"}"#
    }
}

// MARK: - Host Status & Config Models

struct CantripDuplexVoiceCapabilities: Codable, Equatable, Sendable {
    var codecs: [String] = ["pcm16"]
    var sampleRates: [Int] = [24_000]
    var fullDuplex: Bool = true
    var bargeIn: Bool = true
    var toolDelegation: Bool = true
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

    init(enabled: Bool = false, configured: Bool = false, reachable: Bool = false,
         fallbackToOnDevice: Bool = true, workerURL: String? = nil, model: String? = nil,
         protocolVersion: Int = 1, capabilities: CantripDuplexVoiceCapabilities? = nil,
         latencyMs: Int? = nil, reason: String? = nil, activeSessions: Int = 0, checkedAt: String? = nil) {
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
    }

    static let offline = CantripDuplexVoiceStatus(
        enabled: false, configured: false, reachable: false, fallbackToOnDevice: true,
        reason: "Studio duplex voice worker is offline."
    )
}

// MARK: - CantripRemoteAPI & CantripRemoteModel Extensions

extension CantripRemoteAPI {
    func duplexVoiceStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        let path = refresh ? "/api/v1/voice/duplex/status?refresh=1" : "/api/v1/voice/duplex/status"
        return try await request(path: path)
    }

    func updateDuplexVoiceConfig(enabled: Bool?, workerURL: String?) async throws -> CantripDuplexVoiceStatus {
        var payload: [String: Any] = [:]
        if let enabled { payload["enabled"] = enabled }
        if let workerURL { payload["workerURL"] = workerURL }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/voice/duplex/config", method: "POST", body: body)
    }
}

extension CantripRemoteModel {
    func fetchDuplexVoiceStatus(refresh: Bool = false) async throws -> CantripDuplexVoiceStatus {
        try await performHistoryRead { try await $0.duplexVoiceStatus(refresh: refresh) }
    }

    func updateDuplexVoiceConfig(enabled: Bool?, workerURL: String?) async throws -> CantripDuplexVoiceStatus {
        try await performIndependentWrite {
            try await $0.updateDuplexVoiceConfig(enabled: enabled, workerURL: workerURL)
        }
    }
}
