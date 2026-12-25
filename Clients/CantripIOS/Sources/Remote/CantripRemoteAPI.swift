import CryptoKit
import Foundation
import Network
import Security
#if canImport(UIKit)
import UIKit
#endif

struct CantripRemoteAPI {
    let transport: CantripTransport
    let token: String
    var urlSession: URLSession?
    /// Where the full answers the launch screens draw first are kept, and the pairing they belong to.
    var savedCopy: (store: CantripSavedCopy, pairing: String)? = nil
    /// Active network profile (defaults to live `NWPathMonitor`); tests may inject `.cellular` or `.normal`.
    var networkProfile: CantripNetworkProfile = CantripNetworkMonitor.shared.currentProfile
    /// Optional override for silent transient GET retries (`nil` uses adaptive policy).
    var readRetryLimit: Int? = nil
    /// Optional origin-scoped Cloudflare Access Service Token (`CF-Access-Client-Id` / `Secret`).
    /// Attached ONLY when the request URL's exact `(https, host, port)` matches `targetOrigin`.
    var accessToken: CantripScopedAccessToken? = nil
    /// What stands for the pairing token once this app has a key of its own in a cluster (`proven`).
    var proof: CantripClusterProof? = nil
    var bearer: String { proof?.bearer ?? token }

    /// Chunked video and file uploads: raw bytes, a longer deadline, and the upload session.
    static func isUploadRoute(_ path: String) -> Bool {
        let parts = (URLComponents(string: path)?.percentEncodedPath ?? "").split(separator: "/")
        return parts.count >= 5 && parts.prefix(3) == ["api", "v1", "sessions"]
            && (parts[4] == "videos" || parts[4] == "files")
    }

    static func browserFramePath(width: Int, after: Int?, onDemand: Bool = false) -> String {
        "/api/v1/browser/frame?width=\(min(max(width, 240), 1920))"
            + (after.map { $0 > 0 ? "&after=\($0)" : "" } ?? "")
            + (onDemand ? "&onDemand=1" : "")
    }

    static func browserDiagnosticsPath(onDemand: Bool = false) -> String {
        "/api/v1/browser/diagnostics" + (onDemand ? "?onDemand=1" : "")
    }

    static let browserPickPath = "/api/v1/browser/pick"

    static func isContentRead(method: String, path: String) -> Bool {
        let parts = (URLComponents(string: path)?.percentEncodedPath ?? "").split(separator: "/")
        return method == "GET" && (
            parts == ["api", "v1", "maintenance"]
                // The Mac holds a live-view request until the agent's page changes (up to about 8 s).
                || parts == ["api", "v1", "browser", "frame"]
                || parts == ["api", "v1", "mascot"]
                || parts.starts(with: ["api", "v1", "mascots"])
                || parts.starts(with: ["api", "v1", "home"])
                || parts.starts(with: ["api", "v1", "agents"])
                || parts.starts(with: ["api", "v1", "rules"])
                || parts == ["api", "v1", "memory"] || parts == ["api", "v1", "memory", "document"]
                || parts == ["api", "v1", "link-previews", "image"]
                || (parts.starts(with: ["api", "v1", "sessions"])
                    && (parts.count == 4 || (parts.count == 6 && (parts[4] == "messages" || parts[4] == "apps"))
                        // A folder's first command discovery can take a few seconds on the Mac.
                        || (parts.count == 5 && parts[4] == "commands")))
        )
    }

    static func pathComponent(_ raw: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard !raw.isEmpty,
              let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed),
              !encoded.isEmpty else { throw CantripRemoteError.invalidResponse }
        return encoded
    }

    /// A view or Space refresh (and its buttons/actions, Refresh among them) waits up to 20 s for its tools on the Mac.
    /// Mascot generation/import runs an LLM SVG design + 6-state rasterization or Vision cutout (up to ~60 s).
    static func isSlowWrite(method: String, path: String) -> Bool {
        let parts = (URLComponents(string: path)?.percentEncodedPath ?? "").split(separator: "/")
        if method == "POST", parts.count == 4, parts.prefix(3) == ["api", "v1", "mascots"],
           parts[3] == "generate" || parts[3] == "import" {
            return true
        }
        if method == "POST", (parts == ["api", "v1", "agents", "draft"] || parts == ["api", "v1", "rules", "polish"]) {
            return true
        }
        return method == "POST" && parts.count >= 6
            && (parts.prefix(4) == ["api", "v1", "home", "views"]
                || parts.prefix(4) == ["api", "v1", "home", "spaces"])
            && (parts[5] == "refresh" || parts[5] == "actions")
    }

    /// Time limits (seconds). URLSession's request limit is how long a response may go without a
    /// byte (a stall); the resource limit caps the whole transfer. On a slow link a full tab's
    /// recent history (~200 KB compressed for the busiest tabs) takes longer than 20 s while still
    /// arriving: capping the transfer threw it away and the next poll started over, so the tab
    /// never loaded. Reads now fail on a stall, and only a very long transfer is cut off.
    enum Limits {
        /// The tab list and other small reads: a new connection over a 1 s round trip needs ~3 s
        /// before its first byte.
        static let readStall: TimeInterval = 8
        static let readTotal: TimeInterval = 20
        /// Conversations, Home's lists and other content reads.
        static let contentStall: TimeInterval = 20
        static let contentTotal: TimeInterval = 300
        /// Changes: a send's reply carries the tab's recent history.
        static let writeStall: TimeInterval = 12
        static let writeTotal: TimeInterval = 120
    }

    static let readSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = Limits.readStall
        configuration.timeoutIntervalForResource = Limits.readTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let contentSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = Limits.contentStall
        configuration.timeoutIntervalForResource = Limits.contentTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = Limits.writeStall
        configuration.timeoutIntervalForResource = Limits.writeTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// Artifact downloads: a stall (no bytes for 30 s) fails, a long transfer doesn't.
    static let downloadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60 * 60
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let imageSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 95
        configuration.timeoutIntervalForResource = 120
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// Short-timeout session for background server reachability probes so offline machines settle
    /// quickly without sharing connection pools with active polling.
    static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CantripNetworkLimits.normal.probeStall
        configuration.timeoutIntervalForResource = CantripNetworkLimits.normal.probeTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// Cellular / constrained-path pools: wider stall & resource budgets for DERP/TLS handshakes,
    /// with `waitsForConnectivity = true` on idempotent read/content sessions so brief cell handoffs
    /// wait cleanly inside the bounded resource deadline instead of failing immediately.
    static let cellularReadSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CantripNetworkLimits.cellular.readStall
        configuration.timeoutIntervalForResource = CantripNetworkLimits.cellular.readTotal
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let cellularContentSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CantripNetworkLimits.cellular.contentStall
        configuration.timeoutIntervalForResource = CantripNetworkLimits.cellular.contentTotal
        configuration.waitsForConnectivity = true
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let cellularWriteSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CantripNetworkLimits.cellular.writeStall
        configuration.timeoutIntervalForResource = CantripNetworkLimits.cellular.writeTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    static let cellularProbeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = CantripNetworkLimits.cellular.probeStall
        configuration.timeoutIntervalForResource = CantripNetworkLimits.cellular.probeTotal
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration, delegate: CantripNoRedirectDelegate.shared, delegateQueue: nil)
    }()

    /// Drops idle keep-alive sockets after extended backgrounding or path switches so recovery
    /// opens a fresh connection immediately instead of stalling on a dead TCP flow.
    static func flushIdleConnections() {
        readSession.flush {}
        contentSession.flush {}
        session.flush {}
        probeSession.flush {}
        cellularReadSession.flush {}
        cellularContentSession.flush {}
        cellularWriteSession.flush {}
        cellularProbeSession.flush {}
    }

    /// Lightweight reachability check (`GET /health`). Over LAN/direct TLS-PSK the handshake also
    /// verifies the pairing token; over HTTPS/loopback it confirms a live Cantrip host answered
    /// with `{"status":"ok"}`.
    func probeHealth() async -> Bool {
        struct HealthPayload: Decodable { let status: String }
        let limits = networkProfile.limits
        switch transport {
        case .lan(let endpoint):
            do {
                let response = try await CantripLANRequest(
                    endpoint: endpoint,
                    token: token,
                    method: "GET",
                    path: "/health",
                    body: nil,
                    networkProfile: networkProfile,
                    proof: proof
                ).run()
                guard response.statusCode == 200,
                      let payload = try? JSONDecoder().decode(HealthPayload.self, from: response.body) else {
                    return false
                }
                return payload.status == "ok"
            } catch {
                return false
            }
        case .remote(let baseURL), .fallbackRemote(let baseURL):
            do {
                let url = try endpoint(path: "/health", baseURL: baseURL)
                var request = URLRequest(
                    url: url,
                    cachePolicy: .reloadIgnoringLocalCacheData,
                    timeoutInterval: limits.probeStall
                )
                request.httpMethod = "GET"
                request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                if let localKey = CantripLocalClientKey.key(for: url) {
                    request.setValue(localKey, forHTTPHeaderField: "X-Cantrip-Local-Key")
                }
                if let accessToken {
                    for (header, value) in accessToken.headers(for: url) {
                        request.setValue(value, forHTTPHeaderField: header)
                    }
                }
                let probePool = networkProfile.usesWeakSignalTuning ? Self.cellularProbeSession : Self.probeSession
                let (data, response) = try await (urlSession ?? probePool).data(for: request)
                guard let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let payload = try? JSONDecoder().decode(HealthPayload.self, from: data) else {
                    return false
                }
                return payload.status == "ok"
            } catch {
                return false
            }
        }
    }

    /// Calm background `/health` check used by failback probes (single request). Succeeds on HTTP 200
    /// `{"status":"ok"}`, fails fast on transport/auth/5xx errors, and falls back to `/api/v1/sessions`
    /// only if an older host answers 404 on `/health`.
    func probeRouteHealth() async throws {
        try await proven { try await $0.probeRouteHealthOnce() }
    }

    private func probeRouteHealthOnce() async throws {
        struct HealthPayload: Decodable { let status: String }
        switch transport {
        case .lan(let endpoint):
            let response = try await CantripLANRequest(
                endpoint: endpoint,
                token: token,
                method: "GET",
                path: "/health",
                body: nil,
                networkProfile: networkProfile,
                proof: proof
            ).run()
            if response.statusCode == 200,
               let payload = try? JSONDecoder().decode(HealthPayload.self, from: response.body),
               payload.status == "ok" {
                return
            }
            if response.statusCode == 404 {
                _ = try await sessions()
                return
            }
            throw CantripRemoteError.transport("Local route health check returned HTTP \(response.statusCode).")
        case .remote(let baseURL), .fallbackRemote(let baseURL):
            let url = try endpoint(path: "/health", baseURL: baseURL)
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: networkProfile.limits.probeStall
            )
            request.httpMethod = "GET"
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let localKey = CantripLocalClientKey.key(for: url) {
                request.setValue(localKey, forHTTPHeaderField: "X-Cantrip-Local-Key")
            }
            if let accessToken {
                for (header, value) in accessToken.headers(for: url) {
                    request.setValue(value, forHTTPHeaderField: header)
                }
            }
            let probePool = networkProfile.usesWeakSignalTuning ? Self.cellularProbeSession : Self.probeSession
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await (urlSession ?? probePool).data(for: request)
            } catch let error as URLError {
                throw CantripRemoteError.transport(error.localizedDescription)
            }
            guard let http = response as? HTTPURLResponse else {
                throw CantripRemoteError.invalidResponse
            }
            let isFallbackOrScoped = transport.isFallbackRemote || accessToken?.matches(url) == true
            if let accessErr = CantripCloudflareAccessDetector.accessError(
                http: http, data: data, isFallbackOrAccessScoped: isFallbackOrScoped
            ) {
                throw accessErr
            }
            if http.statusCode == 200,
               let payload = try? JSONDecoder().decode(HealthPayload.self, from: data),
               payload.status == "ok" {
                return
            }
            if http.statusCode == 200,
               (try? JSONDecoder().decode(CantripSessionsResponse.self, from: data)) != nil {
                return
            }
            if http.statusCode == 404 {
                _ = try await sessions()
                return
            }
            throw CantripRemoteError.transport("Higher-priority route health check returned HTTP \(http.statusCode).")
        }
    }

    func sessions() async throws -> [CantripRemoteSession] {
        try await sessionListing().sessions
    }

    func sessionListing() async throws -> CantripSessionsResponse {
        try await request(path: "/api/v1/sessions", revalidating: CantripSavedCopy.Part.sessions,
                          keepAs: { _ in CantripSavedCopy.Part.sessions })
    }

    func completionNotifications(method: String = "GET", body: Data? = nil, topic: String? = nil) async throws -> CantripPushStatus {
        var path = "/api/v1/notifications"
        if method == "GET", let topic, topic != CantripNotifications.cantripAgentTopic,
           let encoded = topic.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?topic=\(encoded)"
        }
        do {
            return try await request(path: path, method: method, body: body)
        } catch CantripRemoteError.http(404, _) {
            throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to enable completion alerts.")
        }
    }

    /// The app opened: the Mac counts only newer alerts toward this device's badge.
    func notificationsOpened(body: Data) async throws {
        struct Response: Decodable { let badge: Int }
        let _: Response = try await request(path: "/api/v1/notifications/opened", method: "POST", body: body)
    }

    /// Tells the Mac the tab is on screen; returns the app icon's badge count afterwards.
    func markSeen(sessionID: String) async throws -> Int {
        struct Response: Decodable { let badge: Int }
        let response: Response = try await request(path: "/api/v1/sessions/\(sessionID)/seen", method: "POST")
        return response.badge
    }

    func liveStatus() async throws -> CantripLiveStatusSnapshot {
        try await request(path: "/api/v1/live-status")
    }

    func liveStatusSubscription(body: Data) async throws -> CantripLiveStatusSubscriptionStatus {
        try await request(path: "/api/v1/live-status/subscription", method: "POST", body: body)
    }

    func githubBuilds() async throws -> CantripBuildSnapshot {
        do {
            return try await request(path: "/api/v1/github/builds")
        } catch CantripRemoteError.http(404, _) {
            throw CantripRemoteError.githubBuildsUnsupported
        }
    }

    func maintenance(_ action: CantripMaintenanceRequest? = nil) async throws -> CantripMaintenanceSnapshot {
        do {
            return try await request(path: "/api/v1/maintenance",
                method: action == nil ? "GET" : "POST",
                body: try action.map { try JSONEncoder().encode($0) })
        } catch CantripRemoteError.http(404, _) {
            throw CantripRemoteError.maintenanceUnsupported
        }
    }

    func usageFallback() async throws -> CantripUsageFallback {
        do {
            return try await request(path: "/api/v1/usage-fallback")
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.usageFallbackUnsupported
        }
    }

    func updateUsageFallback(body: Data) async throws -> CantripUsageFallback {
        try await request(path: "/api/v1/usage-fallback", method: "POST", body: body)
    }

    func modelTiers() async throws -> CantripModelTiers {
        do {
            return try await request(path: "/api/v1/model-tiers")
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.modelTiersUnsupported
        }
    }

    func updateModelTiers(body: Data) async throws -> CantripModelTiers {
        try await request(path: "/api/v1/model-tiers", method: "POST", body: body)
    }

    func settings(device: String? = nil) async throws -> CantripSettingsManifest {
        do {
            return try await request(path: try Self.settingsPath(device))
        } catch CantripRemoteError.http(let status, _) where device == nil && (status == 404 || status == 405) {
            throw CantripRemoteError.settingsUnsupported
        }
    }

    /// `?device=` only for another cluster member, so a single device's requests stay as they were.
    static func settingsPath(_ device: String?) throws -> String {
        try "/api/v1/settings" + (device.map { "?device=\(try pathComponent($0))" } ?? "")
    }

    func updateSettings(body: Data, device: String? = nil) async throws -> CantripSettingsReply {
        try await request(path: try Self.settingsPath(device), method: "POST", body: body)
    }

    func agentPolicy() async throws -> CantripPolicySnapshot {
        try await request(path: "/api/v1/policy")
    }

    func updateAgentPolicy(body: Data) async throws -> CantripPolicySnapshot {
        try await request(path: "/api/v1/policy", method: "POST", body: body)
    }

    func testPrivacyClassifier(body: Data) async throws -> CantripPrivacyTestResult {
        try await request(path: "/api/v1/policy/privacy-test", method: "POST", body: body)
    }

    func secrets() async throws -> CantripSecretsSnapshot {
        try await request(path: "/api/v1/secrets")
    }

    func secretsAction(body: Data) async throws -> CantripSecretsSnapshot {
        try await request(path: "/api/v1/secrets", method: "POST", body: body)
    }

    func mcpServers(tab: String?) async throws -> CantripMCPSnapshot {
        do {
            return try await request(path: "/api/v1/mcp" + (tab.map { "?tab=\($0)" } ?? ""))
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.mcpUnsupported
        }
    }

    func mcpAction(body: Data) async throws -> CantripMCPSnapshot {
        try await request(path: "/api/v1/mcp", method: "POST", body: body)
    }

    func backends() async throws -> CantripBackendsSnapshot {
        do {
            return try await request(path: "/api/v1/backends")
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.backendsUnsupported
        }
    }

    func backendsAction(body: Data) async throws -> CantripBackendsSnapshot {
        try await request(path: "/api/v1/backends", method: "POST", body: body)
    }

    func skills() async throws -> CantripSkillsSnapshot {
        do {
            return try await request(path: "/api/v1/skills")
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.skillsUnsupported
        }
    }

    func skillsAction(_ action: CantripSkillsAction) async throws -> CantripSkillsSnapshot {
        do {
            return try await request(path: "/api/v1/skills", method: "POST", body: try JSONEncoder().encode(action))
        } catch CantripRemoteError.http(400, let message) {
            throw CantripRemoteError.rejected(message)
        } catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw CantripRemoteError.skillsUnsupported
        }
    }

    func copilotUsage() async throws -> CopilotUsageSnapshot {
        do {
            return try await request(path: "/api/v1/copilot/usage")
        } catch CantripRemoteError.http(404, _) {
            throw CantripRemoteError.copilotUsageUnsupported
        }
    }

    func memoryCatalog(query: String, after: String?) async throws -> CantripMemoryCatalog {
        var target = URLComponents()
        target.path = "/api/v1/memory"
        target.queryItems = [URLQueryItem(name: "q", value: query)]
        if let after { target.queryItems?.append(URLQueryItem(name: "after", value: after)) }
        guard let path = target.string else { throw CantripRemoteError.invalidResponse }
        do {
            return try await request(path: path)
        } catch CantripRemoteError.http(404, _) {
            throw CantripRemoteError.memoryUnsupported
        }
    }

    func memoryDocument(id: String, offset: Int, revision: String?) async throws -> CantripMemoryPage {
        var target = URLComponents()
        target.path = "/api/v1/memory/document"
        target.queryItems = [URLQueryItem(name: "id", value: id), URLQueryItem(name: "offset", value: String(offset))]
        if let revision { target.queryItems?.append(URLQueryItem(name: "revision", value: revision)) }
        guard let path = target.string else { throw CantripRemoteError.invalidResponse }
        let page: CantripMemoryPage = try await request(path: path)
        guard page.document.id == id, page.offset == offset,
              page.nextOffset.map({ $0 > offset && $0 <= page.document.bytes }) ?? true,
              revision == nil || revision == page.revision else { throw CantripRemoteError.invalidResponse }
        return page
    }

    /// Names and terms the Mac knows for dictation; nil on hosts without the route.
    func voiceVocabulary() async throws -> CantripVoiceVocabulary? {
        do {
            return try await request(path: "/api/v1/voice/vocabulary")
        } catch CantripRemoteError.http(404, _) {
            return nil
        }
    }

    /// Current Agent Chrome status, including whether an open non-private page can be inspected on demand.
    func browserStatus() async throws -> CantripBrowserStatus {
        try await request(path: "/api/v1/browser")
    }

    /// A JPEG of the tab the Mac's agent-only Chrome is working in (`GET /api/v1/browser/frame`).
    /// With `after` (the `seq` of the picture already shown) the Mac answers as soon as the page
    /// changes, or with the same picture after about 8 s.
    func browserFrame(width: Int, after: Int? = nil, onDemand: Bool = false) async throws -> CantripBrowserFrame {
        let frame: CantripBrowserFrame = try await request(
            path: Self.browserFramePath(width: width, after: after, onDemand: onDemand)
        )
        guard !frame.data.isEmpty, frame.data.count <= 8_000_000 else { throw CantripRemoteError.invalidResponse }
        return frame
    }

    /// Read-only DOM element pick at normalized `[0, 1]` viewport coordinates (`POST /api/v1/browser/pick`).
    func browserPick(x: Double, y: Double, onDemand: Bool = true) async throws -> CantripBrowserPickedElement {
        struct Body: Encodable {
            let x: Double
            let y: Double
            let onDemand: Bool
        }
        let body = try JSONEncoder().encode(Body(x: x, y: y, onDemand: onDemand))
        return try await request(path: Self.browserPickPath, method: "POST", body: body)
    }

    /// Scrubbed in-memory console & 4xx/5xx network error diagnostics (`GET /api/v1/browser/diagnostics`).
    func browserDiagnostics(onDemand: Bool = false) async throws -> CantripBrowserDiagnosticsSnapshot {
        try await request(path: Self.browserDiagnosticsPath(onDemand: onDemand))
    }

    func privateMascot(revision: String) async throws -> CantripPrivateMascot.Payload {
        guard CantripPrivateMascot.validRevision(revision) else { throw CantripRemoteError.invalidResponse }
        return try await request(path: "/api/v1/mascot?revision=\(revision)")
    }

    func mascotCatalog() async throws -> CantripHostMascotCatalog {
        try await request(path: "/api/v1/mascots")
    }

    func mascotPack(id: String, revision: String? = nil) async throws -> CantripHostMascotPackPayload {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let query = revision.map { "?revision=\($0)" } ?? ""
        return try await request(path: "/api/v1/mascots/\(encoded)\(query)")
    }

    func updateMascotProfile(name: String? = nil, activeMascotID: String? = nil) async throws -> CantripHostMascotCatalog {
        var payload: [String: Any] = [:]
        if let name { payload["name"] = name }
        if let activeMascotID { payload["activeMascotID"] = activeMascotID }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/mascots/profile", method: "PUT", body: body)
    }

    func generateMascot(
        prompt: String,
        title: String? = nil,
        style: CantripHostMascotStyle = .auto,
        mode: String = "ai",
        activate: Bool = true
    ) async throws -> CantripHostMascotGenerateResponse {
        var payload: [String: Any] = [
            "prompt": prompt,
            "style": style.rawValue,
            "mode": mode,
            "activate": activate,
        ]
        if let title, !title.isEmpty { payload["title"] = title }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/mascots/generate", method: "POST", body: body)
    }

    func importMascot(
        imageData: Data,
        title: String,
        removeBackground: Bool = true,
        activate: Bool = true
    ) async throws -> CantripHostMascotImportResponse {
        let payload: [String: Any] = [
            "image": imageData.base64EncodedString(),
            "title": title,
            "removeBackground": removeBackground,
            "activate": activate,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/mascots/import", method: "POST", body: body)
    }

    func deleteMascot(id: String) async throws -> CantripHostMascotCatalog {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await request(path: "/api/v1/mascots/\(encoded)", method: "DELETE")
    }

    func imageData(sessionID: String, imageID: String, thumbnail: Bool) async throws -> Data {
        guard UUID(uuidString: sessionID) != nil, ChatMessageImage.validRemoteID(imageID) else {
            throw CantripRemoteError.invalidResponse
        }
        struct ImageResponse: Decodable { let data: Data }
        let isPreview = ChatMessageImage.validPreviewID(imageID)
        let response: ImageResponse = try await request(
            path: "/api/v1/sessions/\(sessionID)/" + (isPreview ? imageID : "attachments/\(imageID)")
                + (thumbnail ? "/thumbnail" : "")
        )
        guard !response.data.isEmpty,
              response.data.count <= (isPreview ? GeneratedImagePreview.maximumImageBytes
                                               : ImageAttachmentProcessor.maximumImageBytes) else {
            throw ImageAttachmentError.invalidImage
        }
        return response.data
    }

    func linkPreviewImageData(id: String) async throws -> Data {
        guard CantripLinkPreview.validImageID(id) else {
            throw CantripRemoteError.invalidResponse
        }
        struct ImageResponse: Decodable { let data: Data }
        let response: ImageResponse = try await request(
            path: "/api/v1/link-previews/image?id=\(id)"
        )
        guard !response.data.isEmpty,
              response.data.count <= GeneratedImagePreview.maximumImageBytes else {
            throw ImageAttachmentError.invalidImage
        }
        return response.data
    }

    func session(id: String, afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession {
        let part = CantripSavedCopy.Part.tab(id)
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        let path: String
        if !items.isEmpty {
            var components = URLComponents()
            components.path = "/api/v1/sessions/\(id)"
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        } else {
            path = "/api/v1/sessions/\(id)"
        }
        let response: CantripSessionResponse = try await request(
            path: path, includeRecentExchanges: true,
            revalidating: (anchor == nil && afterSeq == nil) ? part : nil,
            keepAs: { $0.session.isDelta == true ? nil : Self.savedPart(for: $0.session) }
        )
        return response.session
    }

    /// Home, Familiar, and tabs keep their last recent-history answer for the next launch.
    static func savedPart(for session: CantripRemoteSession?) -> String? {
        guard let session else { return nil }
        if session.isCantripHome == true { return CantripSavedCopy.Part.home }
        if session.isFamiliar == true { return CantripSavedCopy.Part.familiar }
        return CantripSavedCopy.Part.tab(session.id)
    }

    func homeSession(afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession {
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        let path: String
        if !items.isEmpty {
            var components = URLComponents()
            components.path = "/api/v1/home"
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        } else {
            path = "/api/v1/home"
        }
        let response: CantripSessionResponse = try await request(
            path: path, includeRecentExchanges: true,
            revalidating: (anchor == nil && afterSeq == nil) ? CantripSavedCopy.Part.home : nil,
            keepAs: { ($0.session.isCantripHome == true && $0.session.isDelta != true) ? CantripSavedCopy.Part.home : nil }
        )
        guard response.session.isCantripHome == true else {
            throw CantripRemoteError.invalidResponse
        }
        return response.session
    }

    func homeSessionUpdate(revision: String?, afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession? {
        var path = "/api/v1/home"
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let revision { items.append(URLQueryItem(name: "revision", value: revision)) }
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        if !items.isEmpty {
            var components = URLComponents()
            components.path = path
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        }
        let response: CantripSessionUpdate = try await request(
            path: path, includeRecentExchanges: true,
            revalidating: (revision == nil && anchor == nil && afterSeq == nil) ? CantripSavedCopy.Part.home : nil,
            keepAs: { ($0.session?.isCantripHome == true && $0.session?.isDelta != true) ? CantripSavedCopy.Part.home : nil }
        )
        if let session = response.session {
            guard session.isCantripHome == true else { throw CantripRemoteError.invalidResponse }
            return session
        }
        guard response.unchanged == true, revision != nil else {
            throw CantripRemoteError.invalidResponse
        }
        return nil
    }

    func familiarSession(afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession {
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        let path: String
        if !items.isEmpty {
            var components = URLComponents()
            components.path = "/api/v1/home/familiar"
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        } else {
            path = "/api/v1/home/familiar"
        }
        let response: CantripSessionResponse = try await request(
            path: path, includeRecentExchanges: true,
            revalidating: (anchor == nil && afterSeq == nil) ? CantripSavedCopy.Part.familiar : nil,
            keepAs: { ($0.session.isFamiliar == true && $0.session.isDelta != true) ? CantripSavedCopy.Part.familiar : nil }
        )
        guard response.session.isFamiliar == true else {
            throw CantripRemoteError.invalidResponse
        }
        return response.session
    }

    func familiarSessionUpdate(revision: String?, afterMessageID: String? = nil, afterSeq: UInt64? = nil) async throws -> CantripRemoteSession? {
        var path = "/api/v1/home/familiar"
        let anchor = afterMessageID.flatMap { UUID(uuidString: $0) != nil ? $0 : nil }
        var items: [URLQueryItem] = []
        if let revision { items.append(URLQueryItem(name: "revision", value: revision)) }
        if let afterSeq { items.append(URLQueryItem(name: "afterSeq", value: String(afterSeq))) }
        if let anchor { items.append(URLQueryItem(name: "afterMessageID", value: anchor)) }
        if !items.isEmpty {
            var components = URLComponents()
            components.path = path
            components.queryItems = items
            guard let target = components.string else { throw CantripRemoteError.invalidResponse }
            path = target
        }
        let response: CantripSessionUpdate = try await request(
            path: path, includeRecentExchanges: true,
            revalidating: (revision == nil && anchor == nil && afterSeq == nil) ? CantripSavedCopy.Part.familiar : nil,
            keepAs: { ($0.session?.isFamiliar == true && $0.session?.isDelta != true) ? CantripSavedCopy.Part.familiar : nil }
        )
        if let session = response.session {
            guard session.isFamiliar == true else { throw CantripRemoteError.invalidResponse }
            return session
        }
        guard response.unchanged == true, revision != nil else {
            throw CantripRemoteError.invalidResponse
        }
        return nil
    }

    func homeTasks() async throws -> CantripHomeTasksSnapshot {
        guard let snapshot = try await homeTasks(ifChangedFrom: nil) else { throw CantripRemoteError.invalidResponse }
        return snapshot
    }

    /// Live run cards come as stored and `homeLiveCards` has their current versions, so a rebuilt
    /// forecast doesn't change the list. Older Macs ignore it and send them current.
    static let separateLiveCards = URLQueryItem(name: "liveCards", value: "separate")

    /// nil when the Mac's tasks still match `revision`; older hosts always send the full list.
    func homeTasks(ifChangedFrom revision: String?) async throws -> CantripHomeTasksSnapshot? {
        let response: CantripHomeTasksResponse = try await request(
            path: Self.path("/api/v1/home/tasks", revision: revision, query: [Self.separateLiveCards]),
            revalidating: revision == nil ? CantripSavedCopy.Part.tasks : nil,
            keepAs: { $0.unchanged == true ? nil : CantripSavedCopy.Part.tasks }
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let snapshot = Self.tasksSnapshot(response) else { throw CantripRemoteError.invalidResponse }
        return snapshot
    }

    static func tasksSnapshot(_ response: CantripHomeTasksResponse) -> CantripHomeTasksSnapshot? {
        guard response.unchanged != true, let tasks = response.tasksWithCards else { return nil }
        return (tasks, response.revision, response.error, response.supportsReordering == true, response.supportsViews == true)
    }

    /// The saved copy's answers, read the way the Mac's are.
    static func savedTasks(_ data: Data) -> CantripHomeTasksSnapshot? {
        (try? JSONDecoder().decode(CantripHomeTasksResponse.self, from: data)).flatMap(tasksSnapshot)
    }

    static func savedArtifacts(_ data: Data) -> (artifacts: [CantripHomeArtifact], supportsDownloads: Bool)? {
        guard let response = try? JSONDecoder().decode(CantripHomeArtifactsResponse.self, from: data),
              response.unchanged != true, let artifacts = response.artifacts else { return nil }
        return (artifacts, response.supportsDownloads == true)
    }

    static func savedViews(_ data: Data) -> [CantripHomeViewSummary]? {
        guard let response = try? JSONDecoder().decode(CantripHomeViewsResponse.self, from: data),
              response.unchanged != true, let views = response.views else { return nil }
        return views.compactMap(\.value)
    }

    static func savedSession(_ data: Data) -> CantripRemoteSession? {
        (try? JSONDecoder().decode(CantripSessionUpdate.self, from: data))?.session
    }

    static func savedListing(_ data: Data) -> CantripSessionsResponse? {
        try? JSONDecoder().decode(CantripSessionsResponse.self, from: data)
    }

    /// A record's weather and map cards, and how many seconds until they're worth asking for again.
    func homeRecordCards(taskID: UUID, recordID: UUID) async throws -> (cards: [CantripCard], refreshAfter: Int) {
        let response: CantripHomeRecordCardsResponse = try await request(
            path: "/api/v1/home/tasks/\(taskID.uuidString)/records/\(recordID.uuidString)/cards"
        )
        return (response.cards ?? [], max(30, response.refreshAfter ?? 300))
    }

    /// Home's views, pinned first (docs/views.md); nil when they still match `revision`.
    func homeViews(ifChangedFrom revision: String?) async throws -> CantripHomeViewsSnapshot? {
        let response: CantripHomeViewsResponse = try await request(
            path: Self.path("/api/v1/home/views", revision: revision),
            revalidating: revision == nil ? CantripSavedCopy.Part.views : nil,
            keepAs: { $0.unchanged == true ? nil : CantripSavedCopy.Part.views }
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let views = response.views else { throw CantripRemoteError.invalidResponse }
        return CantripHomeViewsSnapshot(views: views.compactMap(\.value), revision: response.revision,
                                        supportsActions: response.supportsViewActions == true)
    }

    /// A view resolved now: its summary and card. The Mac never sends bindings, only values.
    func homeView(id: String) async throws -> CantripHomeViewDetail {
        try await request(path: try Self.homeViewPath(id))
    }

    /// Reads the view's tool sources again (the Mac waits up to 20 s), then answers like `homeView`.
    func refreshHomeView(id: String) async throws -> CantripHomeViewDetail {
        try await request(path: try Self.homeViewPath(id, "refresh"), method: "POST")
    }

    func pinHomeView(id: String, pinned: Bool) async throws -> CantripHomeViewSummary {
        let response: CantripHomeViewPinResponse = try await request(
            path: try Self.homeViewPath(id, "pin"), method: "POST",
            body: JSONSerialization.data(withJSONObject: ["pinned": pinned])
        )
        return response.view
    }

    func deleteHomeView(id: String) async throws {
        struct Response: Decodable { let deleted: Bool }
        let response: Response = try await request(path: try Self.homeViewPath(id), method: "DELETE")
        guard response.deleted else { throw CantripRemoteError.invalidResponse }
    }

    /// Runs a view's button the person has confirmed; the Mac refuses one sent without `confirmed`.
    func runHomeViewAction(viewID: String, actionID: String) async throws -> CantripHomeViewActionResult {
        try await request(
            path: try Self.homeViewPath(viewID, "actions", actionID), method: "POST",
            body: JSONSerialization.data(withJSONObject: ["confirmed": true])
        )
    }

    static func homeViewPath(_ id: String, _ rest: String...) throws -> String {
        try (["/api/v1/home/views", pathComponent(id)] + rest.map(pathComponent)).joined(separator: "/")
    }

    /// Everything set to run later (Tasks → Upcoming), sorted by the Mac; nil when it still matches `revision`.
    func homeUpcoming(ifChangedFrom revision: String?) async throws -> CantripHomeUpcomingSnapshot? {
        let response: CantripHomeUpcomingResponse = try await request(
            path: Self.path("/api/v1/home/upcoming", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        return try Self.upcomingSnapshot(response)
    }

    /// Cancels (a recurring item pauses) or resumes one item; the Mac answers the new list and what it did.
    func changeHomeUpcoming(_ action: CantripHomeUpcoming.Action, id: String) async throws -> CantripHomeUpcomingSnapshot {
        let response: CantripHomeUpcomingResponse = try await request(
            path: "/api/v1/home/upcoming/\(action.rawValue)", method: "POST",
            body: JSONSerialization.data(withJSONObject: ["id": id])
        )
        return try Self.upcomingSnapshot(response)
    }

    static func upcomingSnapshot(_ response: CantripHomeUpcomingResponse) throws -> CantripHomeUpcomingSnapshot {
        guard let items = response.items else { throw CantripRemoteError.invalidResponse }
        return CantripHomeUpcomingSnapshot(items: items.compactMap(\.value), revision: response.revision ?? "",
                                           message: response.message)
    }

    static func path(_ path: String, revision: String?, query: [URLQueryItem] = []) -> String {
        let items = query + (revision.map { [URLQueryItem(name: "revision", value: $0)] } ?? [])
        guard !items.isEmpty else { return path }
        var components = URLComponents()
        components.path = path
        components.queryItems = items
        return components.string ?? path
    }

    /// nil when the live cards still match `revision`.
    func homeLiveCards(ifChangedFrom revision: String?) async throws -> CantripHomeLiveCards? {
        let response: CantripHomeLiveCardsResponse = try await request(
            path: Self.path("/api/v1/home/live-cards", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let entries = response.cards else { throw CantripRemoteError.invalidResponse }
        var live = CantripHomeLiveCards(revision: response.revision)
        if let staleAfter = response.staleAfter, staleAfter > 0 { live.staleAfter = staleAfter }
        if let liveWindow = response.liveWindow, liveWindow > 0 { live.liveWindow = liveWindow }
        for entry in entries.compactMap(\.value) {
            live.cards[CantripHomeLiveCards.key(runID: entry.runID, cardID: entry.card.id)] = entry.card
        }
        return live
    }

    func moveHomeTask(id: UUID, targetID: UUID, after: Bool) async throws -> CantripHomeTasksSnapshot {
        let response: CantripHomeTasksResponse = try await request(
            path: Self.path("/api/v1/home/tasks/\(id.uuidString)/move", revision: nil, query: [Self.separateLiveCards]),
            method: "POST",
            body: JSONSerialization.data(withJSONObject: [
                "targetID": targetID.uuidString, "placement": after ? "after" : "before",
            ])
        )
        guard let tasks = response.tasksWithCards else { throw CantripRemoteError.invalidResponse }
        return (tasks, response.revision, response.error, response.supportsReordering == true, response.supportsViews == true)
    }

    func homeBackground() async throws -> CantripHomeBackgroundSnapshot {
        try await request(path: "/api/v1/home/background")
    }

    func stopHomeBackgroundRun(id: UUID) async throws -> CantripHomeBackgroundSnapshot {
        try await request(path: "/api/v1/home/background/\(id.uuidString)/stop", method: "POST")
    }

    func homeArtifacts() async throws
        -> (artifacts: [CantripHomeArtifact], revision: String, supportsDownloads: Bool) {
        guard let snapshot = try await homeArtifacts(ifChangedFrom: nil) else { throw CantripRemoteError.invalidResponse }
        return snapshot
    }

    /// nil when the Mac's artifacts still match `revision`.
    func homeArtifacts(ifChangedFrom revision: String?) async throws
        -> (artifacts: [CantripHomeArtifact], revision: String, supportsDownloads: Bool)? {
        let response: CantripHomeArtifactsResponse = try await request(
            path: Self.path("/api/v1/home/artifacts", revision: revision),
            revalidating: revision == nil ? CantripSavedCopy.Part.artifacts : nil,
            keepAs: { $0.unchanged == true ? nil : CantripSavedCopy.Part.artifacts }
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let artifacts = response.artifacts else { throw CantripRemoteError.invalidResponse }
        return (artifacts, response.revision, response.supportsDownloads == true)
    }

    func homeBuilds() async throws -> CantripOTABuildsSnapshot {
        try await request(path: "/api/v1/home/builds")
    }

    /// nil when the build has no icon on the Mac.
    func homeBuildIcon(id: String) async throws -> Data? {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw CantripRemoteError.invalidResponse
        }
        do {
            let response: CantripOTAIconResponse = try await request(
                path: "/api/v1/home/builds/\(try Self.pathComponent(parts[0]))/\(try Self.pathComponent(parts[1]))/icon"
            )
            guard !response.data.isEmpty, response.data.count <= 2 * 1024 * 1024 else {
                throw CantripRemoteError.invalidResponse
            }
            return response.data
        } catch CantripRemoteError.http(404, _) {
            return nil
        }
    }

    func updateHomeTask(id: UUID, title: String? = nil, prompt: String? = nil,
                        enabled: Bool? = nil) async throws -> CantripHomeTask {
        var object: [String: Any] = [:]
        if let title { object["title"] = title }
        if let prompt { object["prompt"] = prompt }
        if let enabled { object["enabled"] = enabled }
        guard !object.isEmpty else { throw CantripRemoteError.invalidResponse }
        return try await request(
            path: "/api/v1/home/tasks/\(id.uuidString)", method: "PATCH",
            body: JSONSerialization.data(withJSONObject: object)
        )
    }

    func deleteHomeTask(id: UUID) async throws {
        struct Response: Decodable { let deleted: Bool }
        let response: Response = try await request(
            path: "/api/v1/home/tasks/\(id.uuidString)", method: "DELETE"
        )
        guard response.deleted else { throw CantripRemoteError.invalidResponse }
    }

    func createHomeTaskRecord(
        taskID: UUID, values: [String: String]
    ) async throws -> CantripHomeTask {
        try await request(
            path: "/api/v1/home/tasks/\(taskID.uuidString)/records",
            method: "POST",
            body: JSONSerialization.data(withJSONObject: ["values": values])
        )
    }

    func updateHomeTaskRecord(
        taskID: UUID, recordID: UUID, values: [String: String]
    ) async throws -> CantripHomeTask {
        try await request(
            path: "/api/v1/home/tasks/\(taskID.uuidString)/records/\(recordID.uuidString)",
            method: "PATCH",
            body: JSONSerialization.data(withJSONObject: ["values": values])
        )
    }

    func deleteHomeTaskRecord(
        taskID: UUID, recordID: UUID
    ) async throws -> CantripHomeTask {
        try await request(
            path: "/api/v1/home/tasks/\(taskID.uuidString)/records/\(recordID.uuidString)",
            method: "DELETE"
        )
    }

    func homeArtifactData(id: UUID) async throws -> Data {
        let response: CantripHomeArtifactDataResponse = try await request(
            path: "/api/v1/home/artifacts/\(id.uuidString)"
        )
        guard response.artifact.id == id, !response.data.isEmpty,
              response.data.count <= 20 * 1024 * 1024 else {
            throw CantripRemoteError.invalidResponse
        }
        return response.data
    }

    /// nil when the Mac has no thumbnail for it: documents, audio, unreadable media, or a
    /// Mac that predates thumbnails.
    func homeArtifactThumbnail(id: UUID) async throws -> CantripHomeArtifactThumbnailPayload? {
        do {
            let response: CantripHomeArtifactThumbnailPayload = try await request(
                path: "/api/v1/home/artifacts/\(id.uuidString)/thumbnail"
            )
            guard !response.data.isEmpty, response.data.count <= CantripArtifactThumbnailStore.maximumBytes,
                  response.width > 0, response.height > 0 else { throw CantripRemoteError.invalidResponse }
            return response
        } catch CantripRemoteError.http(404, _) {
            return nil
        }
    }

    /// Streams a Home artifact's original file (or, with `folder`, a zip of its top-level folder)
    /// to disk in `directory`, named by the Mac; it never sits whole in memory on either route.
    func downloadHomeArtifact(id: UUID, folder: Bool, fallbackName: String, into directory: URL) async throws -> URL {
        try await proven { try await $0.downloadHomeArtifactOnce(id: id, folder: folder, fallbackName: fallbackName, into: directory) }
    }

    private func downloadHomeArtifactOnce(id: UUID, folder: Bool, fallbackName: String, into directory: URL) async throws -> URL {
        try Task.checkCancellation()
        let path = "/api/v1/home/artifacts/\(id.uuidString)/\(folder ? "folder" : "file")"
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let partial = directory.appendingPathComponent(".download-\(UUID().uuidString)")
        let status: Int
        let disposition: String?
        var errorBody = Data()
        switch transport {
        case .lan(let endpoint):
            let response = try await CantripLANDownload(
                endpoint: endpoint, token: token, proof: proof, path: path, destination: partial
            ).run()
            status = response.statusCode
            disposition = response.fields["content-disposition"]
            errorBody = response.errorBody
        case .remote(let baseURL), .fallbackRemote(let baseURL):
            let url = try endpoint(path: path, baseURL: baseURL)
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30
            )
            request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
            if let accessToken {
                for (header, value) in accessToken.headers(for: url) {
                    request.setValue(value, forHTTPHeaderField: header)
                }
            }
            let temporary: URL
            let response: URLResponse
            do {
                (temporary, response) = try await (urlSession ?? Self.downloadSession).download(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as URLError {
                throw CantripRemoteError.transport(error.localizedDescription)
            }
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temporary)
                throw CantripRemoteError.invalidResponse
            }
            let isFallbackOrScoped = transport.isFallbackRemote || accessToken?.matches(url) == true
            status = http.statusCode
            disposition = http.value(forHTTPHeaderField: "Content-Disposition")
            if (200..<300).contains(status) {
                let preview = (try? Data(contentsOf: temporary, options: .mappedIfSafe).prefix(2048)) ?? Data()
                if let accessErr = CantripCloudflareAccessDetector.accessError(
                    http: http, data: preview, isFallbackOrAccessScoped: isFallbackOrScoped, isArtifactDownload: true
                ) {
                    try? FileManager.default.removeItem(at: temporary)
                    throw accessErr
                }
                try FileManager.default.moveItem(at: temporary, to: partial)
            } else {
                errorBody = (try? Data(contentsOf: temporary, options: .mappedIfSafe).prefix(64 * 1024)) ?? Data()
                try? FileManager.default.removeItem(at: temporary)
                if let accessErr = CantripCloudflareAccessDetector.accessError(
                    http: http, data: errorBody, isFallbackOrAccessScoped: isFallbackOrScoped, isArtifactDownload: true
                ) {
                    throw accessErr
                }
            }
        }
        if status == 401 { throw CantripRemoteError.authentication }
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: partial)
            let message = (try? JSONDecoder().decode(CantripErrorResponse.self, from: errorBody))?.error
                ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw CantripRemoteError.http(status, message)
        }
        let name = CantripContentDisposition.fileName(disposition)
            ?? CantripContentDisposition.sanitized(fallbackName) ?? "Artifact"
        let destination = directory.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: partial, to: destination)
        return destination
    }

    func deleteHomeArtifact(id: UUID) async throws {
        struct Response: Decodable { let deleted: Bool }
        let response: Response = try await request(
            path: "/api/v1/home/artifacts/\(id.uuidString)", method: "DELETE"
        )
        guard response.deleted else { throw CantripRemoteError.invalidResponse }
    }

}
