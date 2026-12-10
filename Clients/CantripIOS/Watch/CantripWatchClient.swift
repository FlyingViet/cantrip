import Foundation

/// Signed requests from the watch to Cantrip on the Mac, shared by the app and Siri.
/// Tries the tailnet route (through the paired iPhone), then the optional internet route.
actor CantripWatchClient {
    /// Sends one request. watchOS URLSession ignores custom URL protocols, so tests replace this.
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    static let maxAudioBytes = 4 * 1024 * 1024
    static let locationHeader = "X-Cantrip-Location"

    private var configuration: CantripWatchConfiguration
    private let signer: CantripDeviceSigner
    private let transport: Transport
    private var confirmedRoute: (route: CantripWatchRoute, at: Date)?

    init(configuration: CantripWatchConfiguration, signer: CantripDeviceSigner, transport: Transport? = nil) {
        self.configuration = configuration
        self.signer = signer
        self.transport = transport ?? { [session = Self.session] in try await session.data(for: $0) }
    }

    /// The client for the saved setup.
    static func current() throws -> CantripWatchClient {
        guard let configuration = WatchSettings.configuration else { throw CantripWatchError.notSetUp }
        return CantripWatchClient(configuration: configuration, signer: try WatchSettings.signer())
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForResource = 120
        return URLSession(configuration: configuration)
    }()

    // MARK: Voice API

    func startTurn(
        audio: Data,
        contentType: String = "audio/mp4",
        location: CantripWatchLocation? = nil
    ) async throws -> CantripVoiceTurn {
        guard audio.count <= Self.maxAudioBytes else { throw CantripWatchError.clipTooLarge }
        var extraHeaders: [String: String] = [:]
        if let encoded = location?.encodedHeaderValue() {
            extraHeaders[Self.locationHeader] = encoded
        }
        // The Mac transcribes before it answers, so the upload gets a longer deadline.
        return try await startTurn(body: audio, contentType: contentType, extraHeaders: extraHeaders, timeout: 60)
    }

    func startTurn(text: String, location: CantripWatchLocation? = nil) async throws -> CantripVoiceTurn {
        var payload: [String: Any] = ["text": text]
        if let location { payload["location"] = location.jsonObject }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await startTurn(body: body, contentType: "application/json", extraHeaders: [:], timeout: 20)
    }

    func turn(id: String, wait: Int) async throws -> CantripVoiceTurn {
        guard let target = CantripWatchURL.turnTarget(id: id, wait: wait) else {
            throw CantripWatchError.failed("Cantrip on your Mac sent an unexpected answer.")
        }
        let data = try await perform(method: "GET", target: target, body: Data(), contentType: nil,
                                     timeout: TimeInterval(wait) + 10, idempotent: true)
        return try decodeTurn(data)
    }

    /// Long-polls `turn` until it is done or failed, or `deadline` passes (then it is returned unfinished).
    func follow(
        _ turn: CantripVoiceTurn, until deadline: Date,
        onUpdate: @escaping @Sendable (CantripVoiceTurn) async -> Void = { _ in }
    ) async throws -> CantripVoiceTurn {
        var current = turn
        while !current.isFinished {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining >= 1 else { break }
            let started = Date()
            let next = try await self.turn(id: current.id, wait: min(20, Int(remaining)))
            if next != current { await onUpdate(next) }
            current = next
            if !current.isFinished, Date().timeIntervalSince(started) < 1 {
                try await Task.sleep(for: .seconds(1))
            }
        }
        return current
    }

    /// Checks the Mac is reachable (and Home is on), refreshing the internet route.
    @discardableResult
    func refreshConfig() async throws -> CantripVoiceConfig? {
        let routes = CantripWatchRoute.order(
            tailnet: configuration.tailnet, internet: configuration.internet, lastWorking: WatchSettings.lastRoute
        )
        for (route, base) in routes {
            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await attempt(base: base, method: "GET", target: "/api/v1/voice/config",
                                                 body: Data(), contentType: nil, timeout: 8)
            } catch let error as URLError where error.code != .cancelled {
                continue
            }
            remember(route)
            if http.statusCode == 401 { throw CantripWatchError.unauthorized }
            // A Mac without the config endpoint is still reachable on this route.
            guard http.statusCode == 200,
                  let config = try? JSONDecoder().decode(CantripVoiceConfig.self, from: data) else { return nil }
            let internet = CantripWatchURL.origin(config.internet)
            if internet != configuration.internet {
                configuration.internet = internet
                WatchSettings.saveInternet(internet)
            }
            return config
        }
        throw CantripWatchError.unreachable
    }

    /// Sends a lightweight signed location update (`POST /api/v1/watch/location`) over the active
    /// route (Tailscale or `:10000` Funnel). Ignores 404 from older Mac hosts.
    func sendLocation(_ location: CantripWatchLocation) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["location": location.jsonObject])
        do {
            _ = try await perform(
                method: "POST",
                target: "/api/v1/watch/location",
                body: body,
                contentType: "application/json",
                timeout: 8,
                idempotent: true
            )
        } catch CantripWatchError.server(404, _) {
            return
        }
    }

    // MARK: Requests

    func performSignedGET(target: String, timeout: TimeInterval) async throws -> Data {
        try await perform(method: "GET", target: target, body: Data(), contentType: nil, timeout: timeout, idempotent: true)
    }

    // MARK: Host-Synced Mascots (Tailscale + :8799 Funnel LTE)

    func fetchMascotCatalog() async throws -> CantripHostMascotCatalog {
        let data = try await perform(method: "GET", target: "/api/v1/voice/mascots", body: Data(),
                                     contentType: nil, timeout: 10, idempotent: true)
        return try JSONDecoder().decode(CantripHostMascotCatalog.self, from: data)
    }

    func fetchMascotPack(id: String, revision: String? = nil, maxDim: Int = 420) async throws -> CantripHostMascotPackPayload {
        guard let target = CantripWatchURL.mascotPackTarget(id: id, revision: revision, maxDim: maxDim) else {
            throw CantripWatchError.failed("Invalid mascot pack ID.")
        }
        let data = try await perform(method: "GET", target: target, body: Data(),
                                     contentType: nil, timeout: 18, idempotent: true)
        return try JSONDecoder().decode(CantripHostMascotPackPayload.self, from: data)
    }

    func updateMascotProfile(name: String? = nil, activeMascotID: String? = nil) async throws -> CantripHostMascotCatalog {
        var payload: [String: Any] = [:]
        if let name { payload["name"] = name }
        if let activeMascotID { payload["activeMascotID"] = activeMascotID }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await perform(method: "PUT", target: "/api/v1/voice/mascots/profile", body: body,
                                     contentType: "application/json", timeout: 12, idempotent: false)
        return try JSONDecoder().decode(CantripHostMascotCatalog.self, from: data)
    }

    // MARK: Watch Surfaces & Approvals

    /// Fetches active & recently resolved Watch Surfaces (approvals, questions, weather, cards, spaces).
    /// Returns an empty list on 404 (older Mac host).
    func fetchSurfaces() async throws -> WatchSurfacesResponse {
        do {
            let data = try await perform(method: "GET", target: "/api/v1/voice/surfaces", body: Data(),
                                         contentType: nil, timeout: 8, idempotent: true)
            return try JSONDecoder().decode(WatchSurfacesResponse.self, from: data)
        } catch CantripWatchError.server(404, _) {
            return WatchSurfacesResponse(version: 1, pendingInputCount: 0, surfaces: [])
        }
    }

    /// Submits a P-256 signed response (`approve`, `deny`, `submit`, `cancel`) for a pending Cantrip input request.
    func respondToInput(requestID: String, decision: String, text: String? = nil) async throws -> WatchInputResponse {
        guard let target = CantripWatchURL.inputTarget(id: requestID) else {
            throw CantripWatchError.failed("Invalid approval request ID.")
        }
        var payload: [String: Any] = ["decision": decision]
        if let text { payload["text"] = text }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await perform(method: "POST", target: target, body: body,
                                     contentType: "application/json", timeout: 15, idempotent: false)
        return try JSONDecoder().decode(WatchInputResponse.self, from: data)
    }

    /// Fetches pending non-blocking Goal decisions (`GET /api/v1/watch/decisions`).
    /// Returns an empty list on 404 (older Mac host).
    func fetchPendingDecisions() async throws -> WatchDecisionsResponse {
        do {
            let data = try await perform(method: "GET", target: "/api/v1/watch/decisions", body: Data(),
                                         contentType: nil, timeout: 8, idempotent: true)
            return try JSONDecoder().decode(WatchDecisionsResponse.self, from: data)
        } catch CantripWatchError.server(404, _) {
            return WatchDecisionsResponse(decisions: [])
        }
    }

    /// Submits a P-256 signed 1-tap decision resolution (`POST /api/v1/watch/decisions/<id>/resolve`).
    func resolveDecision(id: String, optionID: String) async throws -> WatchDecisionResolveResponse {
        guard let target = CantripWatchURL.decisionResolveTarget(id: id) else {
            throw CantripWatchError.failed("Invalid decision ID.")
        }
        let body = try JSONSerialization.data(withJSONObject: ["optionID": optionID, "source": "Watch"])
        let data = try await perform(method: "POST", target: target, body: body,
                                     contentType: "application/json", timeout: 15, idempotent: false)
        return try JSONDecoder().decode(WatchDecisionResolveResponse.self, from: data)
    }

    /// Invokes a P-256 signed interactive action (toggle, checklist item, stepper, choice, button, dismiss)
    /// on an active Watch Surface.
    func invokeSurfaceAction(
        surfaceID: String,
        actionID: String,
        stateKey: String? = nil,
        value: WatchStateValue? = nil
    ) async throws -> WatchSurfaceActionResponse {
        guard let target = CantripWatchURL.surfaceActionTarget(surfaceID: surfaceID) else {
            throw CantripWatchError.failed("Invalid card ID.")
        }
        var payload: [String: Any] = ["actionId": actionID]
        if let stateKey { payload["stateKey"] = stateKey }
        if let value { payload["value"] = value.jsonObject }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await perform(method: "POST", target: target, body: body,
                                     contentType: "application/json", timeout: 15, idempotent: false)
        return try JSONDecoder().decode(WatchSurfaceActionResponse.self, from: data)
    }

    func buildSignedDuplexRequests() throws -> [(route: CantripWatchRoute, request: URLRequest)] {
        let routes = CantripWatchRoute.order(
            tailnet: configuration.tailnet,
            internet: configuration.internet,
            lastWorking: confirmedRoute?.route ?? WatchSettings.lastRoute
        )
        guard !routes.isEmpty else { throw CantripWatchError.unreachable }

        var built: [(route: CantripWatchRoute, request: URLRequest)] = []
        let target = "/api/v1/voice/duplex"
        for (route, base) in routes {
            guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false),
                  let scheme = components.scheme?.lowercased() else { continue }
            switch scheme {
            case "https": components.scheme = "wss"
            case "http": components.scheme = "ws"
            case "wss", "ws": break
            default: continue
            }
            var basePath = components.path
            while basePath.hasSuffix("/") { basePath.removeLast() }
            components.path = basePath + target
            components.query = nil
            components.fragment = nil
            guard let wsURL = components.url else { continue }

            var request = URLRequest(url: wsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
            request.httpMethod = "GET"
            // Tag stream requests as avStreaming per TN3135 so watchOS permits low-level WebSocket
            // networking alongside the active AVAudioSession.
            request.networkServiceType = .avStreaming
            let headers = try CantripDeviceSignature.headers(
                deviceID: configuration.deviceID,
                method: "GET",
                target: basePath + target,
                body: Data(),
                sign: { try signer.signature(for: $0) }
            )
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            built.append((route: route, request: request))
        }
        guard !built.isEmpty else { throw CantripWatchError.unreachable }
        return built
    }

    func buildSignedDuplexRequest() throws -> URLRequest {
        guard let first = try buildSignedDuplexRequests().first else {
            throw CantripWatchError.unreachable
        }
        return first.request
    }

    func rememberConfirmedRoute(_ route: CantripWatchRoute) {
        remember(route)
    }

    /// Best-effort diagnostic telemetry POST so Cantrip.log captures Watch duplex startup/fallback reasons.
    func reportDuplexTelemetry(
        event: String,
        route: String? = nil,
        reason: String? = nil,
        detail: String? = nil,
        audioRoute: String? = nil
    ) async {
        var payload: [String: Any] = ["event": event]
        if let route, !route.isEmpty { payload["route"] = route }
        if let reason, !reason.isEmpty { payload["reason"] = String(reason.prefix(120)) }
        if let detail, !detail.isEmpty { payload["detail"] = String(detail.prefix(220)) }
        if let audioRoute, !audioRoute.isEmpty { payload["audioRoute"] = String(audioRoute.prefix(80)) }
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        _ = try? await perform(
            method: "POST",
            target: "/api/v1/voice/duplex/telemetry",
            body: body,
            contentType: "application/json",
            timeout: 4,
            idempotent: true
        )
    }

    private func startTurn(
        body: Data,
        contentType: String,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval
    ) async throws -> CantripVoiceTurn {
        let reachedRecently = confirmedRoute.map { Date().timeIntervalSince($0.at) < 60 } ?? false
        if !reachedRecently, try await refreshConfig()?.home?.available == false {
            throw CantripWatchError.homeOff
        }
        let data = try await perform(method: "POST", target: "/api/v1/voice/turns", body: body,
                                     contentType: contentType, extraHeaders: extraHeaders,
                                     timeout: timeout, idempotent: false)
        return try decodeTurn(data)
    }

    private func perform(
        method: String, target: String, body: Data, contentType: String?,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval, idempotent: Bool
    ) async throws -> Data {
        let routes = CantripWatchRoute.order(
            tailnet: configuration.tailnet, internet: configuration.internet,
            lastWorking: confirmedRoute?.route ?? WatchSettings.lastRoute
        )
        for (route, base) in routes {
            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await attempt(base: base, method: method, target: target, body: body,
                                                 contentType: contentType, extraHeaders: extraHeaders, timeout: timeout)
            } catch let error as URLError where Self.canTryNextRoute(error, idempotent: idempotent) {
                if confirmedRoute?.route == route { confirmedRoute = nil }
                continue
            } catch let error as URLError where error.code != .cancelled {
                throw CantripWatchError.unreachable
            }
            remember(route)
            guard (200..<300).contains(http.statusCode) else {
                throw CantripWatchError.http(http.statusCode, body: data)
            }
            return data
        }
        throw CantripWatchError.unreachable
    }

    private func attempt(
        base: URL, method: String, target: String, body: Data, contentType: String?,
        extraHeaders: [String: String] = [:], timeout: TimeInterval
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = CantripWatchURL.url(base: base, target: target) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        if method != "GET" { request.httpBody = body }
        let headers = try CantripDeviceSignature.headers(
            deviceID: configuration.deviceID, method: method, target: target, body: body,
            sign: { try signer.signature(for: $0) }
        )
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await transport(request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    private func remember(_ route: CantripWatchRoute) {
        confirmedRoute = (route, Date())
        if WatchSettings.lastRoute != route { WatchSettings.lastRoute = route }
    }

    private func decodeTurn(_ data: Data) throws -> CantripVoiceTurn {
        guard let envelope = try? JSONDecoder().decode(CantripVoiceTurnEnvelope.self, from: data) else {
            throw CantripWatchError.failed("Cantrip on your Mac sent an unexpected answer. Update Cantrip on the Mac.")
        }
        return envelope.turn
    }

    /// GETs move on after any network failure. A POST moves on only when it surely never reached the
    /// Mac, so a turn is never sent twice.
    private static func canTryNextRoute(_ error: URLError, idempotent: Bool) -> Bool {
        switch error.code {
        case .cancelled:
            return false
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet,
             .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .appTransportSecurityRequiresSecureConnection,
             .internationalRoamingOff, .dataNotAllowed, .badURL:
            return true
        default:
            return idempotent
        }
    }
}
