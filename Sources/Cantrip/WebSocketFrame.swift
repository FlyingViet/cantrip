import CryptoKit
import Foundation

// Minimal RFC 6455 WebSocket handshake and frame codec for Cantrip's duplex voice gateway.
// Runs directly on an upgraded NWConnection with zero external dependencies.

enum WebSocketOpcode: UInt8, Equatable, Sendable {
    case continuation = 0x0
    case text = 0x1
    case binary = 0x2
    case close = 0x8
    case ping = 0x9
    case pong = 0xA
}

struct WebSocketFrame: Equatable, Sendable {
    var fin: Bool = true
    var opcode: WebSocketOpcode
    var payload: Data
}

enum WebSocketError: LocalizedError, Equatable {
    case invalidHandshake(String)
    case frameTooLarge(Int)
    case protocolError(String)

    var errorDescription: String? {
        switch self {
        case .invalidHandshake(let msg): return "Invalid WebSocket handshake: \(msg)"
        case .frameTooLarge(let size): return "WebSocket frame exceeds limit (\(size) bytes)."
        case .protocolError(let msg): return "WebSocket protocol error: \(msg)"
        }
    }
}

enum WebSocketCodec {
    static let guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
    static let maximumFrameBytes = 1_048_576

    /// Validates an HTTP Upgrade request and returns the `101 Switching Protocols` response bytes.
    static func handshakeResponse(for request: HTTPRequest) throws -> Data {
        guard request.method == "GET" else {
            throw WebSocketError.invalidHandshake("expected GET")
        }
        let upgrade = (request.headers["upgrade"] ?? "").lowercased()
        let connection = (request.headers["connection"] ?? "").lowercased()
        guard upgrade == "websocket", connection.contains("upgrade") else {
            throw WebSocketError.invalidHandshake("missing Upgrade: websocket header")
        }
        guard let key = request.headers["sec-websocket-key"]?.trimmingCharacters(in: .whitespaces),
              !key.isEmpty else {
            throw WebSocketError.invalidHandshake("missing Sec-WebSocket-Key")
        }
        let accept = acceptKey(for: key)
        let response = [
            "HTTP/1.1 101 Switching Protocols",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Accept: \(accept)",
            "\r\n",
        ].joined(separator: "\r\n")
        return Data(response.utf8)
    }

    static func acceptKey(for clientKey: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data((clientKey + guid).utf8))
        return Data(digest).base64EncodedString()
    }

    /// Encodes a WebSocket frame. Server-to-client frames are unmasked; client-to-server frames are masked.
    static func encode(_ frame: WebSocketFrame, masked: Bool = false) -> Data {
        var out = Data()
        let firstByte: UInt8 = (frame.fin ? 0x80 : 0x00) | (frame.opcode.rawValue & 0x0F)
        out.append(firstByte)

        let length = frame.payload.count
        let maskBit: UInt8 = masked ? 0x80 : 0x00
        if length < 126 {
            out.append(maskBit | UInt8(length))
        } else if length <= Int(UInt16.max) {
            out.append(maskBit | 126)
            var len16 = UInt16(length).bigEndian
            withUnsafeBytes(of: &len16) { out.append(contentsOf: $0) }
        } else {
            out.append(maskBit | 127)
            var len64 = UInt64(length).bigEndian
            withUnsafeBytes(of: &len64) { out.append(contentsOf: $0) }
        }

        if masked {
            var mask: [UInt8] = (0..<4).map { _ in UInt8.random(in: 0...255) }
            out.append(contentsOf: mask)
            var maskedBytes = [UInt8](repeating: 0, count: length)
            frame.payload.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self)
                for i in 0..<length {
                    maskedBytes[i] = ptr[i] ^ mask[i & 3]
                }
            }
            out.append(contentsOf: maskedBytes)
        } else {
            out.append(frame.payload)
        }
        return out
    }

    static func closeFrame(code: UInt16 = 1000, reason: String = "", masked: Bool = false) -> Data {
        var payload = Data()
        var bigCode = code.bigEndian
        withUnsafeBytes(of: &bigCode) { payload.append(contentsOf: $0) }
        if !reason.isEmpty {
            payload.append(Data(reason.prefix(120).utf8))
        }
        return encode(WebSocketFrame(opcode: .close, payload: payload), masked: masked)
    }
}

/// Incremental RFC 6455 frame reader with fragmented text/binary message reassembly.
struct WebSocketFrameParser {
    private var buffer = Data()
    private var fragmentedOpcode: WebSocketOpcode?
    private var fragmentedPayload = Data()
    let requireMasked: Bool

    init(requireMasked: Bool = true) {
        self.requireMasked = requireMasked
    }

    mutating func append(_ data: Data) throws -> [WebSocketFrame] {
        buffer.append(data)
        var results: [WebSocketFrame] = []
        while let rawFrame = try popRawFrame() {
            switch rawFrame.opcode {
            case .ping, .pong, .close:
                // Control frames may be interleaved inside fragmented data messages.
                results.append(rawFrame)
            case .text, .binary:
                if rawFrame.fin {
                    guard fragmentedOpcode == nil else {
                        throw WebSocketError.protocolError("new data frame while fragmented message open")
                    }
                    results.append(rawFrame)
                } else {
                    guard fragmentedOpcode == nil else {
                        throw WebSocketError.protocolError("nested fragmented message")
                    }
                    fragmentedOpcode = rawFrame.opcode
                    fragmentedPayload = rawFrame.payload
                }
            case .continuation:
                guard let op = fragmentedOpcode else {
                    throw WebSocketError.protocolError("unexpected continuation frame")
                }
                guard fragmentedPayload.count + rawFrame.payload.count <= WebSocketCodec.maximumFrameBytes else {
                    throw WebSocketError.frameTooLarge(fragmentedPayload.count + rawFrame.payload.count)
                }
                fragmentedPayload.append(rawFrame.payload)
                if rawFrame.fin {
                    results.append(WebSocketFrame(fin: true, opcode: op, payload: fragmentedPayload))
                    fragmentedOpcode = nil
                    fragmentedPayload.removeAll(keepingCapacity: true)
                }
            }
        }
        return results
    }

    private mutating func popRawFrame() throws -> WebSocketFrame? {
        guard buffer.count >= 2 else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.startIndex + 1]
        let fin = (b0 & 0x80) != 0
        guard let opcode = WebSocketOpcode(rawValue: b0 & 0x0F) else {
            throw WebSocketError.protocolError("unknown opcode \(b0 & 0x0F)")
        }
        let masked = (b1 & 0x80) != 0
        if requireMasked && !masked {
            throw WebSocketError.protocolError("client frame must be masked")
        }
        var offset = 2
        var payloadLength = Int(b1 & 0x7F)
        if payloadLength == 126 {
            guard buffer.count >= offset + 2 else { return nil }
            let hi = Int(buffer[buffer.startIndex + offset])
            let lo = Int(buffer[buffer.startIndex + offset + 1])
            payloadLength = (hi << 8) | lo
            offset += 2
        } else if payloadLength == 127 {
            guard buffer.count >= offset + 8 else { return nil }
            var length64: UInt64 = 0
            for i in 0..<8 {
                length64 = (length64 << 8) | UInt64(buffer[buffer.startIndex + offset + i])
            }
            guard length64 <= UInt64(WebSocketCodec.maximumFrameBytes) else {
                throw WebSocketError.frameTooLarge(Int(min(length64, UInt64(Int.max))))
            }
            payloadLength = Int(length64)
            offset += 8
        }
        guard payloadLength <= WebSocketCodec.maximumFrameBytes else {
            throw WebSocketError.frameTooLarge(payloadLength)
        }
        let maskLength = masked ? 4 : 0
        let totalLength = offset + maskLength + payloadLength
        guard buffer.count >= totalLength else { return nil }

        let payloadStart = buffer.startIndex + offset + maskLength
        let payloadEnd = payloadStart + payloadLength
        var payload = Data(buffer[payloadStart..<payloadEnd])
        if masked {
            let m0 = buffer[buffer.startIndex + offset]
            let m1 = buffer[buffer.startIndex + offset + 1]
            let m2 = buffer[buffer.startIndex + offset + 2]
            let m3 = buffer[buffer.startIndex + offset + 3]
            let mask = [m0, m1, m2, m3]
            payload.withUnsafeMutableBytes { raw in
                let ptr = raw.bindMemory(to: UInt8.self)
                for i in 0..<payloadLength {
                    ptr[i] ^= mask[i & 3]
                }
            }
        }
        buffer.removeFirst(totalLength)
        return WebSocketFrame(fin: fin, opcode: opcode, payload: payload)
    }
}
