import Foundation

// MARK: - Local-only worker URL policy

enum DuplexVoiceURLPolicy {
    struct ValidatedURLs: Equatable, Sendable {
        /// Normalized base HTTP/HTTPS URL (no trailing slash), e.g. `https://studio.tailnet.ts.net:8766`
        /// or `http://127.0.0.1:8766`.
        let baseURL: URL
        let healthURL: URL
        let webSocketURL: URL
    }

    struct ValidationError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static func validate(_ raw: String) throws -> ValidatedURLs {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError(message: "Enter a local or Tailscale URL for the Studio duplex voice worker.")
        }
        guard var components = URLComponents(string: trimmed),
              let rawScheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty else {
            throw ValidationError(message: "Invalid worker URL. Use https://your-studio.example.ts.net:8766 or http://127.0.0.1:8766.")
        }
        guard components.user == nil, components.password == nil, components.fragment == nil,
              components.queryItems == nil else {
            throw ValidationError(message: "Worker URL cannot include credentials, query parameters, or fragments.")
        }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        let isPrivateNetwork = isLoopback || isPrivateHost(host)
        guard isPrivateNetwork else {
            throw ValidationError(message: "Voice audio stays strictly local/private: use loopback, LAN, or a Tailscale (.ts.net) host, never a public cloud endpoint.")
        }
        let httpScheme: String
        let wsScheme: String
        switch rawScheme {
        case "https", "wss":
            httpScheme = "https"
            wsScheme = "wss"
        case "http", "ws":
            guard isLoopback else {
                throw ValidationError(message: "Use https:// or wss:// for non-loopback local/Tailscale hosts.")
            }
            httpScheme = "http"
            wsScheme = "ws"
        default:
            throw ValidationError(message: "Unsupported scheme \(rawScheme). Use https:// or wss:// (or http:// on loopback).")
        }

        // Normalize path: strip trailing slash and any explicit `/v1/duplex` or `/health` suffix.
        var basePath = components.path
        while basePath.hasSuffix("/") { basePath.removeLast() }
        for suffix in ["/v1/duplex", "/health"] {
            if basePath.hasSuffix(suffix) {
                basePath = String(basePath.dropLast(suffix.count))
            }
        }

        components.scheme = httpScheme
        components.path = basePath
        guard let baseURL = components.url else {
            throw ValidationError(message: "Could not normalize worker base URL.")
        }

        var healthComponents = components
        healthComponents.path = basePath + "/health"
        var wsComponents = components
        wsComponents.scheme = wsScheme
        wsComponents.path = basePath + "/v1/duplex"

        guard let healthURL = healthComponents.url, let webSocketURL = wsComponents.url else {
            throw ValidationError(message: "Could not derive worker health and WebSocket endpoints.")
        }
        return ValidatedURLs(baseURL: baseURL, healthURL: healthURL, webSocketURL: webSocketURL)
    }

    static func isPrivateHost(_ host: String) -> Bool {
        if host.hasSuffix(".ts.net") || host.hasSuffix(".local") || host.hasSuffix(".internal") || host.hasSuffix(".lan") {
            return true
        }
        if host.hasPrefix("10.") || host.hasPrefix("192.168.") { return true }
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) { return true }
        }
        if host.hasPrefix("100.") {
            // Tailscale CGNAT range, 100.64/10
            let parts = host.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (64...127).contains(second) { return true }
        }
        return false
    }
}
