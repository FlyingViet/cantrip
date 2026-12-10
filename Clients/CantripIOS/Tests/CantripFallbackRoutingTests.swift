import Network
import XCTest
@testable import Hermes

private final class FallbackTestURLProtocol: URLProtocol {
    struct StubResponse {
        let status: Int
        let body: Data
        let headers: [String: String]
        init(status: Int, body: Data, headers: [String: String] = ["Content-Type": "application/json"]) {
            self.status = status
            self.body = body
            self.headers = headers
        }
    }

    static var handler: ((URLRequest) throws -> StubResponse)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let reply = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: reply.status,
                httpVersion: "HTTP/1.1",
                headerFields: reply.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class CantripFallbackRoutingTests: XCTestCase {
    private let sessionID = "55555555-5555-5555-5555-555555555555"

    override func tearDown() {
        FallbackTestURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeClient() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FallbackTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeProfiles() throws -> (ServerProfiles, UserDefaults, () -> [String: String]) {
        let suite = "CantripFallbackRoutingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets[$0] = nil }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        return (profiles, defaults, { secrets })
    }

    private func sessionJSON(revision: String = "rev-1", messages: [[String: Any]] = []) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "session": [
                "id": sessionID,
                "title": "Workspace",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "supportsAutoDelivery": true,
                "supportsIdempotentSend": true,
                "supportsPagedHistory": true,
                "historyRevision": revision,
                "messages": messages,
                "queued": [],
            ] as [String: Any],
        ])
    }

    private func listingJSON(revision: String = "rev-1") -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "sessions": [[
                "id": sessionID,
                "title": "Workspace",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "supportsAutoDelivery": true,
                "supportsIdempotentSend": true,
                "supportsPagedHistory": true,
                "historyRevision": revision,
            ] as [String: Any]],
        ])
    }

    // MARK: - 1. Server Profile Validation, Keychain Isolation & Redaction

    func testFallbackURLAndAccessTokenValidationKeychainScopingAndCleanup() throws {
        let (profiles, defaults, secretsSnapshot) = try makeProfiles()

        // Non-HTTPS fallback URL rejected (even loopback HTTP).
        XCTAssertThrowsError(try CantripRemoteModel.normalizedFallbackURL("http://127.0.0.1:8765"))
        XCTAssertThrowsError(try CantripRemoteModel.normalizedFallbackURL("http://cantrip.example.com"))
        XCTAssertEqual(
            try CantripRemoteModel.normalizedFallbackURL("https://Cantrip.Example.com:443/")?.absoluteString,
            "https://cantrip.example.com"
        )

        // Half-filled token, CRLF, spaces, or non-ASCII rejected.
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "id-only", clientSecret: ""))
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "", clientSecret: "secret-only"))
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "id\r\nX-Bad: 1", clientSecret: "sec"))
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "id with space", clientSecret: "sec"))
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "id", clientSecret: "sec\u{0000}null"))
        XCTAssertThrowsError(try CantripAccessServiceToken.validated(clientID: "id", clientSecret: "café"))

        // Redaction prevents secret leakage in logs/diagnostics.
        let tok = try XCTUnwrap(try CantripAccessServiceToken.validated(clientID: "cid-123", clientSecret: "csec-999"))
        XCTAssertFalse("\(tok)".contains("cid-123"))
        XCTAssertFalse("\(tok)".contains("csec-999"))
        XCTAssertFalse(String(reflecting: tok).contains("csec-999"))

        // Fallback URL matching primary URL rejected; Access token without Fallback URL rejected.
        XCTAssertThrowsError(try profiles.add(ServerDraft(
            name: "Mac",
            url: "https://cantrip.example.com",
            credential: "pair-tok",
            fallbackURL: "https://cantrip.example.com"
        )))
        XCTAssertThrowsError(try profiles.add(ServerDraft(
            name: "Mac",
            url: "https://primary.example.net",
            credential: "pair-tok",
            accessClientID: "cid",
            accessClientSecret: "csec"
        )))

        // Valid profile saves fallbackURL in UserDefaults and Access token ONLY in Keychain.
        let server = try profiles.add(ServerDraft(
            name: "Studio",
            url: "https://primary.example.net",
            credential: "pair-tok",
            fallbackURL: "https://cantrip.example.com",
            accessClientID: "cf-id-abc.access",
            accessClientSecret: "cf-secret-xyz"
        ))
        XCTAssertEqual(server.fallbackURL, "https://cantrip.example.com")
        XCTAssertEqual(try profiles.accessToken(for: server),
                       CantripAccessServiceToken(clientID: "cf-id-abc.access", clientSecret: "cf-secret-xyz"))

        // Verify UserDefaults snapshot contains ZERO Access credentials!
        let storedBlob = try XCTUnwrap(defaults.data(forKey: "cantrip.saved-servers.v1"))
        let storedText = String(decoding: storedBlob, as: UTF8.self)
        XCTAssertFalse(storedText.contains("cf-id-abc.access"))
        XCTAssertFalse(storedText.contains("cf-secret-xyz"))
        XCTAssertFalse(storedText.contains("pair-tok"))

        // Changing fallbackURL to a DIFFERENT host without entering a new token automatically clears
        // the old Keychain Access token so credentials can never silently leak to another host.
        let changedHost = try profiles.updateFallback(
            for: server,
            fallbackURL: "https://backup2.example.com",
            accessClientID: nil,
            accessClientSecret: nil
        )
        XCTAssertEqual(changedHost.id, server.id)
        XCTAssertEqual(changedHost.fallbackURL, "https://backup2.example.com")
        XCTAssertNil(try profiles.accessToken(for: changedHost),
                     "Changing fallback host without re-entering credentials must clear old Access token")

        // Saving token on new host then clearing fallbackURL clears the token (never re-binds to primary HTTPS).
        let withNewToken = try profiles.updateFallback(
            for: changedHost,
            fallbackURL: "https://backup2.example.com",
            accessClientID: "cid-new",
            accessClientSecret: "csec-new"
        )
        XCTAssertNotNil(try profiles.accessToken(for: withNewToken))
        let clearedFallback = try profiles.updateFallback(
            for: withNewToken,
            fallbackURL: "",
            accessClientID: nil,
            accessClientSecret: nil
        )
        XCTAssertNil(clearedFallback.fallbackURL)
        XCTAssertNil(try profiles.accessToken(for: clearedFallback),
                     "Clearing fallbackURL must remove saved Access token rather than falling back to primary HTTPS")

        // Removing server deletes all Keychain entries.
        let restored = try profiles.updateFallback(
            for: clearedFallback,
            fallbackURL: "https://backup2.example.com",
            accessClientID: "cid-new",
            accessClientSecret: "csec-new"
        )
        XCTAssertEqual(secretsSnapshot().count, 3)
        try profiles.remove(restored)
        XCTAssertTrue(secretsSnapshot().isEmpty, "Removing server must clear pairing + Access Keychain entries")

        // Genuine 200 OK HTML Home artifact attachment is NOT falsely rejected as a Cloudflare Access login page.
        let htmlAttachmentResp = HTTPURLResponse(
            url: URL(string: "https://cantrip.example.com/api/v1/home/artifacts/1/file")!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "text/html; charset=utf-8",
                "Content-Disposition": #"attachment; filename="report.html""#,
            ]
        )!
        XCTAssertNil(CantripCloudflareAccessDetector.accessError(
            http: htmlAttachmentResp,
            data: Data("<html><body>Report</body></html>".utf8),
            isFallbackOrAccessScoped: true,
            isArtifactDownload: true
        ))
    }

    // MARK: - 2. Strict Host-Scoped Headers & Redirect Blocking

    func testAccessHeadersSentOnlyToExactFallbackHTTPSOriginNeverOtherHostsOrRedirects() async throws {
        let fallbackOrigin = URL(string: "https://cantrip.example.com")!
        let primaryOrigin = URL(string: "https://primary.example.net")!
        let scoped = CantripScopedAccessToken(
            targetOrigin: fallbackOrigin,
            token: CantripAccessServiceToken(clientID: "id-1", clientSecret: "sec-1")
        )

        // Exact origin matches; other host, different port, and HTTP never match.
        XCTAssertEqual(scoped.headers(for: URL(string: "https://cantrip.example.com/api/v1/sessions")!),
                       ["CF-Access-Client-Id": "id-1", "CF-Access-Client-Secret": "sec-1"])
        XCTAssertTrue(scoped.headers(for: URL(string: "https://primary.example.net/api/v1/sessions")!).isEmpty)
        XCTAssertTrue(scoped.headers(for: URL(string: "https://cantrip.example.com:8443/api/v1/sessions")!).isEmpty)
        XCTAssertTrue(scoped.headers(for: URL(string: "http://cantrip.example.com/api/v1/sessions")!).isEmpty)

        // Verify live CantripRemoteAPI sends headers ONLY on fallbackOrigin and NEVER on primaryOrigin.
        let client = makeClient()
        defer { client.invalidateAndCancel() }
        var seenHeadersByHost: [String: [String: String]] = [:]
        FallbackTestURLProtocol.handler = { [unowned self] request in
            let host = request.url?.host ?? ""
            seenHeadersByHost[host] = request.allHTTPHeaderFields ?? [:]
            return .init(status: 200, body: self.listingJSON())
        }

        _ = try await CantripRemoteAPI(
            transport: .remote(primaryOrigin), token: "t", urlSession: client, accessToken: scoped
        ).sessions()
        _ = try await CantripRemoteAPI(
            transport: .fallbackRemote(fallbackOrigin), token: "t", urlSession: client, accessToken: scoped
        ).sessions()

        XCTAssertNil(seenHeadersByHost["primary.example.net"]?["CF-Access-Client-Id"])
        XCTAssertNil(seenHeadersByHost["primary.example.net"]?["CF-Access-Client-Secret"])
        XCTAssertEqual(seenHeadersByHost["cantrip.example.com"]?["CF-Access-Client-Id"], "id-1")
        XCTAssertEqual(seenHeadersByHost["cantrip.example.com"]?["CF-Access-Client-Secret"], "sec-1")

        // Verify CantripNoRedirectDelegate blocks HTTP redirects (passes nil to completionHandler).
        let redirected = expectation(description: "Redirect blocked")
        let dummyResponse = HTTPURLResponse(
            url: fallbackOrigin, statusCode: 302, httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://team.cloudflareaccess.com/cdn-cgi/access/login"]
        )!
        let dummyTask = URLSession.shared.dataTask(with: fallbackOrigin)
        CantripNoRedirectDelegate.shared.urlSession(
            URLSession.shared,
            task: dummyTask,
            willPerformHTTPRedirection: dummyResponse,
            newRequest: URLRequest(url: URL(string: "https://team.cloudflareaccess.com/cdn-cgi/access/login")!)
        ) { nextRequest in
            XCTAssertNil(nextRequest, "Redirect must be cancelled so headers never cross origins")
            redirected.fulfill()
        }
        await fulfillment(of: [redirected], timeout: 1)
    }

    // MARK: - 3. Ordered Failover (Bonjour LAN -> Primary -> Direct -> Fallback), Sticky & Failback

    func testOrderedFailoverStickyFallbackAndBackgroundFailback() async throws {
        let bonjour = CantripTransport.lan(.service(name: "Studio", type: "_cantrip-remote._tcp", domain: "local.", interface: nil))
        let primary = CantripTransport.remote(URL(string: "https://primary.example.net")!)
        let direct = CantripTransport.lan(.hostPort(host: "203.0.113.10", port: 8766))
        let fallback = CantripTransport.fallbackRemote(URL(string: "https://cantrip.example.com")!)

        let router = CantripRemoteRouter()
        var now = Date(timeIntervalSince1970: 10_000)
        router.now = { now }
        // Even if added out of order, priorityRank enforces Bonjour (0) -> Primary (1) -> Direct (2) -> Fallback (3).
        router.available = [fallback, direct, primary, bonjour]

        var attempted: [CantripTransport] = []
        let first = try await router.perform(readOnly: true) { route in
            attempted.append(route)
            if route != fallback { throw CantripRemoteError.transport("Blocked on airplane Wi-Fi") }
            return "ok"
        }
        XCTAssertEqual(first, "ok")
        XCTAssertEqual(attempted, [bonjour, primary, direct, fallback])
        XCTAssertEqual(router.preferred, fallback)

        // Sticky fallback: subsequent requests go straight to Fallback without re-paying dead timeouts.
        attempted = []
        _ = try await router.perform(readOnly: true) { route in
            attempted.append(route)
            return "ok2"
        }
        XCTAssertEqual(attempted, [fallback])

        // Cooldown expires (away from home: Bonjour disappeared, Primary + Fallback remain).
        router.available = [primary, fallback]
        now = now.addingTimeInterval(20)
        var probed: [CantripTransport] = []
        let probe1 = router.recoverHigherPriorityRoute { route in
            probed.append(route)
        }
        await probe1?.value
        XCTAssertEqual(probed, [primary])
        XCTAssertEqual(router.preferred, fallback, "One healthy probe is not yet stable failback")

        now = now.addingTimeInterval(4)
        let probe2 = router.recoverHigherPriorityRoute { route in
            probed.append(route)
        }
        await probe2?.value
        XCTAssertEqual(probed, [primary, primary])
        XCTAssertEqual(router.preferred, primary, "Two healthy probes promote back to Primary Remote")

        // Return to Home Wi-Fi (Bonjour appears): two healthy probes promote back to Bonjour LAN!
        router.available = [bonjour, primary, fallback]
        now = now.addingTimeInterval(35)
        probed = []
        await router.recoverHigherPriorityRoute { probed.append($0) }?.value
        now = now.addingTimeInterval(4)
        await router.recoverHigherPriorityRoute { probed.append($0) }?.value
        XCTAssertEqual(probed, [bonjour, bonjour])
        XCTAssertEqual(router.preferred, bonjour)
    }

    // MARK: - 4. Cloudflare Access 302/403/HTML Detection & Outbox Pause/Resume Without Burning Idempotency Key

    func testCloudflareAccessAuthErrorsPauseOutboxWithoutBurningIdempotencyKey() async throws {
        let client = makeClient()
        defer { client.invalidateAndCancel() }
        let fallbackURL = URL(string: "https://cantrip.example.com")!
        let api = CantripRemoteAPI(
            transport: .fallbackRemote(fallbackURL),
            token: "pair-tok",
            urlSession: client
        )

        // 1) 302 Cloudflare Access redirect -> actionable accessAuthentication (not decoding).
        FallbackTestURLProtocol.handler = { _ in
            .init(
                status: 302,
                body: Data(),
                headers: ["Location": "https://org.cloudflareaccess.com/cdn-cgi/access/login/cantrip.example.com"]
            )
        }
        do {
            _ = try await api.sessions()
            XCTFail("Expected accessAuthentication")
        } catch CantripRemoteError.accessAuthentication(let msg) {
            XCTAssertTrue(msg.contains("Cloudflare Access"))
        }

        // 2) 403 HTML Access denial -> actionable accessAuthentication.
        FallbackTestURLProtocol.handler = { _ in
            .init(
                status: 403,
                body: Data("<html><title>Access Denied</title>Cloudflare Access</html>".utf8),
                headers: ["Content-Type": "text/html", "CF-RAY": "abc123-SJC"]
            )
        }
        do {
            _ = try await api.sessions()
            XCTFail("Expected accessAuthentication")
        } catch CantripRemoteError.accessAuthentication(let msg) {
            XCTAssertTrue(msg.contains("HTTP 403"))
        }

        // 3) 200 HTML login page -> actionable accessAuthentication (never cryptic decoding error).
        FallbackTestURLProtocol.handler = { _ in
            .init(
                status: 200,
                body: Data("<html><body>Sign in with Cloudflare Access</body></html>".utf8),
                headers: ["Content-Type": "text/html; charset=utf-8"]
            )
        }
        do {
            _ = try await api.sessions()
            XCTFail("Expected accessAuthentication")
        } catch CantripRemoteError.accessAuthentication(let msg) {
            XCTAssertTrue(msg.contains("sign-in page"))
        }

        // 4) Outbox paused on Access error keeps exact same clientMessageID and flushes once token is updated!
        let (profiles, _, _) = try makeProfiles()
        let monitor = CantripNetworkMonitor(startMonitoring: false)
        let model = CantripRemoteModel(
            urlSession: client,
            servers: profiles,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: nil),
            networkMonitor: monitor
        )
        let server = try profiles.add(ServerDraft(
            name: "Mac",
            url: "https://primary.example.net",
            credential: "pair-tok",
            tailscaleOnly: true,
            fallbackURL: "https://cantrip.example.com",
            accessClientID: "old-id",
            accessClientSecret: "old-secret"
        ))
        try await model.selectServer(server)
        let seeded = try JSONDecoder().decode(CantripSessionResponse.self, from: sessionJSON()).session
        model.apply(seeded)
        model.selectedSessionID = sessionID
        model.setAppActive(true)

        var seenClientMessageIDs: [String] = []
        let acceptedServerID = "66666666-6666-6666-6666-666666666666"
        FallbackTestURLProtocol.handler = { [unowned self] request in
            let host = request.url?.host ?? ""
            if host == "primary.example.net" {
                throw URLError(.cannotConnectToHost)
            }
            let clientSecret = request.value(forHTTPHeaderField: "CF-Access-Client-Secret")
            if clientSecret != "fresh-secret" {
                return .init(
                    status: 403,
                    body: Data("<html>Cloudflare Access denied</html>".utf8),
                    headers: ["Content-Type": "text/html", "CF-RAY": "xyz-SFO"]
                )
            }
            if request.httpMethod == "POST", request.url?.path.hasSuffix("/messages") == true {
                if let key = request.value(forHTTPHeaderField: "Idempotency-Key") {
                    seenClientMessageIDs.append(key)
                }
                let ack: [String: Any] = [
                    "ok": true, "accepted": true, "deduplicated": false,
                    "sessionID": self.sessionID, "messageID": acceptedServerID,
                    "queued": false, "isStreaming": true, "queuedCount": 0, "historyRevision": "rev-2",
                ]
                return .init(status: 202, body: try JSONSerialization.data(withJSONObject: ack))
            }
            if request.url?.path.hasSuffix("/sessions/\(self.sessionID)") == true {
                return .init(status: 200, body: self.sessionJSON(
                    revision: "rev-2",
                    messages: [["id": acceptedServerID, "role": "user", "text": "From airplane Wi-Fi", "thinking": "", "activities": []]]
                ))
            }
            return .init(status: 200, body: self.listingJSON(revision: "rev-2"))
        }

        let outcome = await model.sendWithOutbox("From airplane Wi-Fi", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let outboxID) = outcome else {
            XCTFail("Expected .enqueued")
            return
        }

        // Wait until the Outbox item pauses cleanly on the Cloudflare Access 403.
        let deadline1 = Date().addingTimeInterval(3)
        while model.outboxItems.first?.lastError == nil && Date() < deadline1 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.outboxItems.first?.id, outboxID, "Idempotency key must never be dropped or rotated")
        XCTAssertEqual(model.outboxItems.first?.status, .queued, "Access auth error must pause item in .queued, not permanent .failed")
        XCTAssertNil(model.outboxItems.first?.nextRetryAt, "Paused Access error must not spam backoff retries")
        XCTAssertTrue(model.outboxItems.first?.lastError?.contains("Cloudflare Access") == true)

        // User updates Access Service Token in Settings -> Outbox flushes automatically with the EXACT SAME clientMessageID!
        try await model.updateServerFallback(
            for: server,
            fallbackURL: "https://cantrip.example.com",
            accessClientID: "fresh-id",
            accessClientSecret: "fresh-secret"
        )
        let deadline2 = Date().addingTimeInterval(3)
        while !model.outboxItems.isEmpty && Date() < deadline2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.outboxItems.isEmpty, "Updated Access token must flush paused Outbox item cleanly")
        XCTAssertEqual(seenClientMessageIDs, [outboxID.uuidString],
                       "Resumed Outbox send must preserve the exact original clientMessageID")
        XCTAssertEqual(model.routeLabel, "Fallback HTTPS")
        XCTAssertTrue(model.isUsingFallbackRemote)
        model.setAppActive(false)
    }
}
