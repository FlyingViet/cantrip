import Foundation

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
    var queryItems: [URLQueryItem] = []
    /// The request target exactly as sent (path and query), which device signatures cover.
    var rawTarget: String?
    /// Wire HTTP version from the request line (`HTTP/1.1` or `HTTP/1.0`).
    var httpVersion: String = "HTTP/1.1"
    /// Exact number of bytes consumed from the receive buffer (header + CRLFCRLF + body), enabling
    /// clean HTTP/1.1 keep-alive / pipelined request boundary slicing.
    var rawByteCount: Int = 0

    /// True when the client requested (or HTTP/1.1 defaults to) a persistent keep-alive connection.
    var wantsKeepAlive: Bool {
        let tokens = (headers["connection"] ?? "")
            .lowercased()
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if tokens.contains("close") { return false }
        if httpVersion == "HTTP/1.1" { return true }
        if httpVersion == "HTTP/1.0" { return tokens.contains("keep-alive") }
        return false
    }

    var target: String {
        var components = URLComponents()
        components.path = path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        return components.string ?? path
    }

    func query(_ name: String) -> String? {
        queryItems.first { $0.name == name }?.value
    }

    var isHistoryRead: Bool {
        let parts = path.split(separator: "/")
        return method == "GET" && parts.starts(with: ["api", "v1", "sessions"])
            && (parts.count == 4 || (parts.count == 6 && parts[4] == "messages"))
    }

    var json: [String: Any]? {
        guard !body.isEmpty else { return [:] }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    /// Strict cap on HTTP header bytes before `\r\n\r\n` to prevent pre-auth header-flood DoS.
    static let maximumHeaderBytes = 64 * 1024

    static func headersExceedLimit(_ data: Data) -> Bool {
        let delimiter = Data([13, 10, 13, 10])
        if let headerRange = data.range(of: delimiter) {
            return headerRange.upperBound > maximumHeaderBytes
        }
        return data.count > maximumHeaderBytes
    }

    static func parse(_ data: Data) -> HTTPRequest? {
        guard !headersExceedLimit(data) else { return nil }
        let delimiter = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: delimiter),
              let headerText = String(
                data: data[..<headerRange.lowerBound],
                encoding: .utf8
              )
        else { return nil }

        let lines = headerText.components(separatedBy: "\r\n")
        let requestParts = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard requestParts.count == 3 else { return nil }
        let version = String(requestParts[2]).uppercased()
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return nil }
        var headers: [String: String] = [:]
        var sawContentLength = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            // Reject request-smuggling framing headers (Transfer-Encoding or duplicate Content-Length).
            if name == "transfer-encoding" { return nil }
            if name == "content-length" {
                if sawContentLength { return nil }
                sawContentLength = true
            }
            headers[name] = value
        }
        let contentLength: Int
        if let rawLength = headers["content-length"] {
            guard let parsed = Int(rawLength), parsed >= 0 else { return nil }
            contentLength = parsed
        } else {
            contentLength = 0
        }
        let target = String(requestParts[1])
        guard let components = URLComponents(string: target) else { return nil }
        let maxBodyBytes = components.path.hasPrefix("/api/v1/webhooks/") ? 65_536 : 16 * 1_048_576
        guard contentLength <= maxBodyBytes else { return nil }
        let bodyStart = headerRange.upperBound
        // Subtraction-safe framing check prevents Int overflow on adversarial Content-Length.
        guard data.count >= bodyStart, data.count - bodyStart >= contentLength else { return nil }
        return HTTPRequest(
            method: String(requestParts[0]).uppercased(),
            path: components.path,
            headers: headers,
            body: data.subdata(in: bodyStart..<(bodyStart + contentLength)),
            queryItems: components.queryItems ?? [],
            rawTarget: target,
            httpVersion: version,
            rawByteCount: bodyStart + contentLength
        )
    }

    static func needsMoreData(_ data: Data) -> Bool {
        guard !headersExceedLimit(data) else { return false }
        let delimiter = Data([13, 10, 13, 10])
        guard let headerRange = data.range(of: delimiter) else { return true }
        guard let headerText = String(
            data: data[..<headerRange.lowerBound],
            encoding: .utf8
        ) else { return false }
        let lines = headerText.components(separatedBy: "\r\n")
        let isWebhook = (lines.first?.contains(" /api/v1/webhooks/") == true)
        let maxBodyBytes = isWebhook ? 65_536 : 16 * 1_048_576
        var contentLength = 0
        var sawContentLength = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "transfer-encoding" { return false }
            guard name == "content-length" else { continue }
            if sawContentLength { return false }
            sawContentLength = true
            let raw = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
            guard let parsed = Int(raw), parsed >= 0, parsed <= maxBodyBytes else { return false }
            contentLength = parsed
        }
        let bodyStart = headerRange.upperBound
        return data.count >= bodyStart && (data.count - bodyStart) < contentLength
    }
}
