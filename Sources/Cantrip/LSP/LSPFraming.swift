import Foundation

enum LSPFramingError: Error, Equatable, LocalizedError, Sendable {
    case invalidHeader(String)
    case missingContentLength
    case payloadTooLarge(Int)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .invalidHeader(let detail):
            return "Malformed LSP header: \(detail)"
        case .missingContentLength:
            return "LSP message header is missing Content-Length."
        case .payloadTooLarge(let size):
            return "LSP payload size \(size) bytes exceeds limit (\(LSPMessageFramer.maxMessageBytes) bytes)."
        case .encodingFailed:
            return "Could not serialize LSP JSON-RPC payload."
        }
    }
}

/// Incremental LSP Base Protocol (`Content-Length: <N>\r\n...\r\n<UTF-8 JSON>`) framer.
/// Safe across arbitrary TCP/pipe chunk splits, multi-byte UTF-8 payloads, case-insensitive
/// header names, and optional extra headers (`Content-Type`).
struct LSPMessageFramer: Sendable {
    static let maxMessageBytes = 32 * 1024 * 1024
    static let maxHeaderBytes = 16 * 1024
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])

    private var buffer = Data()
    private var expectedContentLength: Int?

    static func encode(_ payload: Data) -> Data {
        var out = Data("Content-Length: \(payload.count)\r\n\r\n".utf8)
        out.append(payload)
        return out
    }

    static func encodeJSON(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw LSPFramingError.encodingFailed
        }
        let payload = try JSONSerialization.data(withJSONObject: object, options: [])
        return encode(payload)
    }

    mutating func append(_ chunk: Data) throws -> [Data] {
        if !chunk.isEmpty {
            buffer.append(chunk)
        }
        var messages: [Data] = []
        while true {
            if expectedContentLength == nil {
                guard let delimiterRange = buffer.range(of: Self.headerDelimiter) else {
                    if buffer.count > Self.maxHeaderBytes {
                        reset()
                        throw LSPFramingError.invalidHeader("Header exceeded \(Self.maxHeaderBytes) bytes without CRLFCRLF terminator.")
                    }
                    break
                }
                let headerData = buffer.subdata(in: buffer.startIndex..<delimiterRange.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<delimiterRange.upperBound)
                let length = try Self.parseContentLength(headerData)
                expectedContentLength = length
            }
            guard let length = expectedContentLength else { break }
            guard buffer.count >= length else { break }
            let end = buffer.index(buffer.startIndex, offsetBy: length)
            let payload = Data(buffer[buffer.startIndex..<end])
            buffer.removeSubrange(buffer.startIndex..<end)
            expectedContentLength = nil
            messages.append(payload)
        }
        if buffer.isEmpty {
            buffer.removeAll(keepingCapacity: false)
        }
        return messages
    }

    mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        expectedContentLength = nil
    }

    private static func parseContentLength(_ headerData: Data) throws -> Int {
        guard let text = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .ascii) else {
            throw LSPFramingError.invalidHeader("Header is not valid UTF-8/ASCII.")
        }
        var parsedLength: Int?
        for rawLine in text.components(separatedBy: "\r\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                throw LSPFramingError.invalidHeader("Line missing ':' separator: \(line.prefix(80))")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-length" {
                guard let length = Int(value), length >= 0 else {
                    throw LSPFramingError.invalidHeader("Invalid Content-Length value: \(value.prefix(40))")
                }
                guard length <= maxMessageBytes else {
                    throw LSPFramingError.payloadTooLarge(length)
                }
                parsedLength = length
            }
        }
        guard let parsedLength else {
            throw LSPFramingError.missingContentLength
        }
        return parsedLength
    }
}
