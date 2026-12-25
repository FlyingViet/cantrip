import XCTest
@testable import Hermes

private final class ResilienceTestURLProtocol: URLProtocol {
    struct StubResponse {
        let status: Int
        let body: Data
        let headers: [String: String]
        init(status: Int, body: Data, headers: [String: String] = [:]) {
            self.status = status
            self.body = body
            self.headers = headers
        }
    }

    static var handler: ((URLRequest) throws -> StubResponse)?
    static var asyncHandler: ((URLRequest) async throws -> StubResponse)?
    private var loadingTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let asyncHandler = Self.asyncHandler {
            let capturedRequest = request
            loadingTask = Task { [weak self] in
                guard let self else { return }
                do {
                    let reply = try await asyncHandler(capturedRequest)
                    try Task.checkCancellation()
                    var headers = ["Content-Type": "application/json"]
                    for (k, v) in reply.headers { headers[k] = v }
                    let response = HTTPURLResponse(
                        url: capturedRequest.url!,
                        statusCode: reply.status,
                        httpVersion: "HTTP/1.1",
                        headerFields: headers
                    )!
                    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    self.client?.urlProtocol(self, didLoad: reply.body)
                    self.client?.urlProtocolDidFinishLoading(self)
                } catch is CancellationError {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                } catch {
                    self.client?.urlProtocol(self, didFailWithError: error)
                }
            }
            return
        }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let reply = try handler(request)
            var headers = ["Content-Type": "application/json"]
            for (k, v) in reply.headers { headers[k] = v }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: reply.status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {
        loadingTask?.cancel()
        loadingTask = nil
    }
}

private extension URLSession {
    /// Not `invalidateAndCancel`: a read that the app begins after a test would then crash the whole run.
    func cancelRequests() { getAllTasks { $0.forEach { $0.cancel() } } }
}

@MainActor
final class CantripResilienceTests: XCTestCase {
    private let sessionID = "11111111-1111-1111-1111-111111111111"

    override func tearDown() {
        ResilienceTestURLProtocol.handler = nil
        ResilienceTestURLProtocol.asyncHandler = nil
        super.tearDown()
    }

    private func makeClient() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ResilienceTestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func readBody(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    private func sessionJSON(
        id: String? = nil,
        supportsIdempotentSend: Bool = true,
        isLocalPrivate: Bool = false,
        messages: [[String: Any]] = [],
        revision: String = "rev-1"
    ) -> Data {
        var session: [String: Any] = [
            "id": id ?? sessionID,
            "title": "Test Tab",
            "workdir": "/tmp",
            "isStreaming": false,
            "canResume": false,
            "councilMode": false,
            "queuedCount": 0,
            "supportsAutoDelivery": true,
            "supportsMessageReplies": true,
            "supportsPagedHistory": true,
            "historyRevision": revision,
            "messages": messages,
            "queued": [],
        ]
        if supportsIdempotentSend { session["supportsIdempotentSend"] = true }
        if isLocalPrivate { session["isLocalPrivate"] = true }
        return try! JSONSerialization.data(withJSONObject: ["session": session])
    }

    private func sessionsListingJSON(supportsIdempotentSend: Bool = true, revision: String = "rev-1") -> Data {
        var session: [String: Any] = [
            "id": sessionID,
            "title": "Test Tab",
            "workdir": "/tmp",
            "isStreaming": false,
            "canResume": false,
            "councilMode": false,
            "queuedCount": 0,
            "supportsAutoDelivery": true,
            "supportsMessageReplies": true,
            "supportsPagedHistory": true,
            "historyRevision": revision,
        ]
        if supportsIdempotentSend { session["supportsIdempotentSend"] = true }
        return try! JSONSerialization.data(withJSONObject: ["sessions": [session]])
    }

    private func makeModel(
        client: URLSession,
        outboxDirectory: URL? = nil,
        monitor: CantripNetworkMonitor = CantripNetworkMonitor(startMonitoring: false)
    ) async throws -> CantripRemoteModel {
        let suite = "CantripResilienceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets[$0] = nil }
        )
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let model = CantripRemoteModel(
            urlSession: client,
            servers: servers,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: outboxDirectory),
            networkMonitor: monitor
        )
        let configured = await model.configure(
            url: "https://cantrip.example",
            pairingToken: "resilience-token",
            tailscaleOnly: true,
            startPollingImmediately: false
        )
        XCTAssertTrue(configured)
        return model
    }

    private func until(timeout: TimeInterval = 3, _ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    // MARK: - 1. Cellular Timeouts & Silent GET Retries

    func testCellularProfileScalesTimeoutsAndRetriesTransientGETs() async throws {
        XCTAssertEqual(CantripNetworkProfile.normal.limits.probeStall, 3)
        XCTAssertEqual(CantripNetworkProfile.normal.limits.readStall, 8)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.probeStall, 8)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.readStall, 15)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.contentStall, 30)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.writeStall, 20)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.lanDirectConnect, 8)
        XCTAssertEqual(CantripNetworkProfile.cellular.limits.lanDirectRead, 10)
        XCTAssertTrue(CantripRemoteAPI.cellularReadSession.configuration.waitsForConnectivity)
        XCTAssertTrue(CantripRemoteAPI.cellularContentSession.configuration.waitsForConnectivity)

        let client = makeClient()
        defer { client.cancelRequests() }
        var observedTimeouts: [TimeInterval] = []
        var getAttempts = 0
        ResilienceTestURLProtocol.handler = { [unowned self] request in
            observedTimeouts.append(request.timeoutInterval)
            if request.url?.path == "/health" {
                return .init(status: 200, body: Data(#"{"status":"ok"}"#.utf8))
            }
            getAttempts += 1
            if getAttempts == 1 { throw URLError(.networkConnectionLost) }
            if getAttempts == 2 { return .init(status: 503, body: Data(#"{"error":"DERP blip"}"#.utf8)) }
            return .init(status: 200, body: self.sessionsListingJSON())
        }

        let api = CantripRemoteAPI(
            transport: .remote(URL(string: "https://cantrip.example")!),
            token: "t",
            urlSession: client,
            networkProfile: .cellular
        )
        let healthy = await api.probeHealth()
        XCTAssertTrue(healthy)
        XCTAssertEqual(observedTimeouts.first, 8, "Cellular probe must use 8s timeout")

        let sessions = try await api.sessions()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(getAttempts, 3, "Cellular GET must silently retry twice on transient failures")
        XCTAssertEqual(observedTimeouts.last, 15, "Cellular read must use 15s stall timeout")

        // POST mutations must NEVER silently retry inside requestData.
        var postAttempts = 0
        ResilienceTestURLProtocol.handler = { request in
            XCTAssertEqual(request.timeoutInterval, 20, "Cellular write must use 20s stall timeout")
            postAttempts += 1
            throw URLError(.networkConnectionLost)
        }
        do {
            _ = try await api.sendMessageCompact(Data(#"{"text":"hi","mode":"auto"}"#.utf8), sessionID: sessionID)
            XCTFail("Expected transport error")
        } catch {
            XCTAssertTrue(CantripRemoteError.isRouteFailure(error))
        }
        XCTAssertEqual(postAttempts, 1, "POST must never retry implicitly in CantripRemoteAPI")
    }

    // MARK: - 2. Smart Background Socket Flush

    func testSmartBackgroundSocketFlushAvoidsChurnOnBriefSwitch() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }
        ResilienceTestURLProtocol.handler = { [unowned self] _ in
            .init(status: 200, body: self.sessionsListingJSON())
        }
        let monitor = CantripNetworkMonitor(startMonitoring: false)
        let model = try await makeModel(client: client, monitor: monitor)
        var clock = Date(timeIntervalSince1970: 1_000)
        model.now = { clock }
        var flushes = 0
        model.onFlushIdleConnections = { flushes += 1 }

        model.setAppActive(true)
        // Brief 10s app switch on same interface: keep warm sockets alive.
        model.setAppActive(false)
        XCTAssertEqual(flushes, 0, "Backgrounding itself must not eagerly flush sockets")
        clock = clock.addingTimeInterval(10)
        model.setAppActive(true)
        XCTAssertEqual(flushes, 0, "Brief 10s switch on same path must not flush sockets")

        // Extended 30s backgrounding: flush stale sockets on resume.
        model.setAppActive(false)
        clock = clock.addingTimeInterval(30)
        model.setAppActive(true)
        XCTAssertEqual(flushes, 1, "Extended >=25s backgrounding must flush stale sockets on resume")

        // Brief 5s switch with interface change: flush dead sockets on resume.
        model.setAppActive(false)
        clock = clock.addingTimeInterval(5)
        monitor.simulateTransition(to: .cellular)
        model.setAppActive(true)
        XCTAssertEqual(flushes, 2, "Network path change while backgrounded must flush sockets on resume")
        model.setAppActive(false)
    }

    // MARK: - 3. Transient Cellular Poll-Blip Absorption on Saved Copy

    func testCellularPollBlipsAbsorbedQuietlyBeforeFlashingError() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }
        var shouldFail = false
        ResilienceTestURLProtocol.handler = { [unowned self] request in
            if shouldFail { throw URLError(.timedOut) }
            if request.url?.path.hasSuffix("/sessions") == true {
                return .init(status: 200, body: self.sessionsListingJSON())
            }
            return .init(status: 200, body: self.sessionJSON())
        }

        let monitor = CantripNetworkMonitor(startMonitoring: false)
        monitor.setProfileOverride(.cellular)
        let model = try await makeModel(client: client, monitor: monitor)
        model.appIsActive = true
        await model.refresh()
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertNil(model.errorMessage)

        // Blips 1 and 2 are absorbed quietly while cached content stays on screen.
        shouldFail = true
        await model.refresh()
        XCTAssertNil(model.errorMessage, "1st cellular blip must be absorbed quietly")
        XCTAssertEqual(model.connectionState, .reconnecting)
        XCTAssertTrue(model.isRetryingTransientBlip)

        await model.refresh()
        XCTAssertNil(model.errorMessage, "2nd cellular blip must be absorbed quietly")
        XCTAssertEqual(model.connectionState, .reconnecting)

        // 3rd consecutive failure surfaces the error.
        await model.refresh()
        XCTAssertNotNil(model.errorMessage, "3rd consecutive failure must surface error")
        XCTAssertFalse(model.isRetryingTransientBlip)

        // Authentication failures are NEVER absorbed.
        model.transientPollFailures = 0
        model.errorMessage = nil
        ResilienceTestURLProtocol.handler = { _ in
            .init(status: 401, body: Data(#"{"error":"Unauthorized"}"#.utf8))
        }
        await model.refresh()
        XCTAssertNotNil(model.errorMessage, "401 auth failure must never be absorbed")
        XCTAssertEqual(model.connectionState, .disconnected)
    }

    // MARK: - 4. Persistent Outbox, Compact ACK, Dedup Retry, NWPathMonitor Flush & Privacy

    func testOutboxCompactAckQueueRetryPersistenceAndPathRecovery() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-outbox-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }

        let client = makeClient()
        defer { client.cancelRequests() }

        let monitor = CantripNetworkMonitor(startMonitoring: false)
        monitor.setProfileOverride(.cellular)
        let model = try await makeModel(client: client, outboxDirectory: folder, monitor: monitor)

        // Seed cached session confirming host supports idempotent sends.
        let initialSession = try JSONDecoder().decode(CantripSessionResponse.self, from: sessionJSON()).session
        model.apply(initialSession)
        model.selectedSessionID = sessionID
        model.appIsActive = true

        var postClientIDs: [String] = []
        var sawCompactHeader = false
        var sawCompactQuery = false
        var sawPreflightGet = false
        var failPosts = true
        let acceptedServerMsgID = "22222222-2222-2222-2222-222222222222"

        ResilienceTestURLProtocol.handler = { [unowned self] request in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            if request.httpMethod == "POST", path.hasSuffix("/messages") {
                sawCompactHeader = request.value(forHTTPHeaderField: "X-Cantrip-Ack") == "compact"
                sawCompactQuery = query.contains("ack=compact")
                let body = try JSONSerialization.jsonObject(with: self.readBody(request)) as? [String: Any]
                if let cid = body?["clientMessageID"] as? String {
                    postClientIDs.append(cid)
                }
                if failPosts {
                    throw URLError(.networkConnectionLost)
                }
                let ack: [String: Any] = [
                    "ok": true,
                    "accepted": true,
                    "deduplicated": postClientIDs.count > 1,
                    "sessionID": self.sessionID,
                    "clientMessageID": postClientIDs.last ?? "",
                    "messageID": acceptedServerMsgID,
                    "queued": false,
                    "isStreaming": true,
                    "queuedCount": 0,
                    "historyRevision": "rev-2",
                ]
                return .init(status: 202, body: try JSONSerialization.data(withJSONObject: ack))
            }
            if request.httpMethod == "GET", path.hasSuffix("/sessions/\(self.sessionID)") {
                if postClientIDs.isEmpty { sawPreflightGet = true }
                return .init(status: 200, body: self.sessionJSON(
                    messages: [["id": acceptedServerMsgID, "role": "user", "text": "Meet at 5pm", "thinking": "", "activities": []]],
                    revision: "rev-2"
                ))
            }
            return .init(status: 200, body: self.sessionsListingJSON(revision: "rev-2"))
        }

        // Enqueue while signal drops: immediately returns .enqueued, skips preflight GET, stays queued.
        let outcome = await model.sendWithOutbox("Meet at 5pm", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let outboxID) = outcome else {
            XCTFail("Expected .enqueued, got \(outcome)")
            return
        }
        try await until { model.outboxItems.first?.status == .queued && model.outboxItems.first?.attemptCount == 1 }
        XCTAssertFalse(sawPreflightGet, "Outbox idempotent send must skip extra preflight GET")
        XCTAssertTrue(sawCompactHeader && sawCompactQuery, "Outbox must request compact ACK")
        XCTAssertEqual(postClientIDs, [outboxID.uuidString])
        XCTAssertNil(model.errorMessage, "Queued weak-signal prompt must not flash global error")

        // Verify persistence across relaunch (stale .sending resets to .queued, same clientMessageID).
        model.outboxStore.flush()
        let pairingKey = try XCTUnwrap(model.savedCopyPairing)
        let reloaded = CantripOutboxStore(directory: folder).open(pairing: pairingKey)
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded.first?.id, outboxID)
        XCTAssertEqual(reloaded.first?.text, "Meet at 5pm")

        // Signal recovers via NWPathMonitor transition: auto-flushes with EXACT same clientMessageID!
        failPosts = false
        monitor.simulateTransition(to: .normal)
        try await until { model.outboxItems.isEmpty && model.selectedSession?.transcript.contains(where: { $0.id == acceptedServerMsgID }) == true }
        XCTAssertEqual(postClientIDs, [outboxID.uuidString, outboxID.uuidString],
                       "Retry after path recovery must reuse identical clientMessageID for host dedup")

        // Persisted outbox file is cleaned up once accepted.
        model.outboxStore.flush()
        XCTAssertTrue(CantripOutboxStore(directory: folder).open(pairing: pairingKey).isEmpty)

        // Private Local prompts remain strictly memory-only and never touch disk.
        let privateID = "33333333-3333-3333-3333-333333333333"
        let privateSession = try JSONDecoder().decode(
            CantripSessionResponse.self,
            from: sessionJSON(id: privateID, supportsIdempotentSend: true, isLocalPrivate: true)
        ).session
        model.apply(privateSession)
        model.selectedSessionID = privateID
        failPosts = true
        _ = await model.sendWithOutbox("Private health note", mode: .auto, sessionID: privateID)
        try await until { model.outboxItems.first?.sessionID == privateID && model.outboxItems.first?.status == .queued }
        XCTAssertEqual(model.outboxItems.first?.isEphemeral, true)
        model.outboxStore.flush()
        XCTAssertTrue(CantripOutboxStore(directory: folder).open(pairing: pairingKey).isEmpty,
                      "Private Local outbox prompts must NEVER be persisted to disk")

        // Terminal 400 rejection marks item .failed (no infinite retry) and discard removes it.
        ResilienceTestURLProtocol.handler = { _ in
            .init(status: 400, body: Data(#"{"error":"Bad prompt"}"#.utf8))
        }
        let failedItemID = try XCTUnwrap(model.outboxItems.first?.id)
        model.retryOutboxItem(id: failedItemID)
        try await until { model.outboxItems.first?.status == .failed }
        XCTAssertTrue(model.outboxItems.first?.lastError?.contains("Bad prompt") == true)
        model.discardOutboxItem(id: failedItemID)
        XCTAssertTrue(model.outboxItems.isEmpty)
        model.setAppActive(false)
    }

    func testCompactAckDecodesLegacyFullSessionFallbackCleanly() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }
        let msgID = "44444444-4444-4444-4444-444444444444"
        ResilienceTestURLProtocol.handler = { [unowned self] _ in
            .init(status: 202, body: self.sessionJSON(
                supportsIdempotentSend: false,
                messages: [["id": msgID, "role": "user", "text": "Legacy host reply", "thinking": "", "activities": []]]
            ))
        }
        let api = CantripRemoteAPI(
            transport: .remote(URL(string: "https://cantrip.example")!),
            token: "t",
            urlSession: client
        )
        let ack = try await api.sendMessageCompact(
            Data(#"{"text":"Legacy host reply","mode":"auto"}"#.utf8),
            sessionID: sessionID
        )
        XCTAssertTrue(ack.ok && ack.accepted)
        XCTAssertEqual(ack.messageID, msgID)
        XCTAssertNotNil(ack.fallbackSession)
    }

    func testPrivateLocalFailClosedOutboxAndStalePairingPruning() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-outbox-privacy-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }

        let client = makeClient()
        defer { client.cancelRequests() }
        ResilienceTestURLProtocol.handler = { _ in throw URLError(.notConnectedToInternet) }

        let model = try await makeModel(client: client, outboxDirectory: folder)
        model.appIsActive = true
        // Cold launch with NO cached session metadata for Private Local fixed UUID: must fail closed.
        let outcome = await model.sendWithOutbox(
            "Sensitive cold-launch private note",
            mode: .auto,
            sessionID: CantripPrivateLocalIdentity.sessionID
        )
        guard case .enqueued = outcome else {
            XCTFail("Expected .enqueued")
            return
        }
        XCTAssertEqual(model.outboxItems.first?.isEphemeral, true,
                       "Private Local or uncached cold-launch prompts must stay memory-only")
        model.outboxStore.flush()
        let pairingKey = try XCTUnwrap(model.savedCopyPairing)
        XCTAssertTrue(CantripOutboxStore(directory: folder).open(pairing: pairingKey).isEmpty)

        // Defense-in-depth: CantripOutboxStore refuses to persist Private Local UUID even if isEphemeral is false.
        let directStore = CantripOutboxStore(directory: folder)
        let forbidden = CantripOutboxItem(
            id: UUID(),
            pairingKey: "pairing-a",
            sessionID: CantripPrivateLocalIdentity.sessionID,
            text: "Must never touch disk",
            displayText: nil,
            mode: .auto,
            replyTo: nil,
            replyPreview: nil,
            createdAt: Date(),
            status: .queued,
            attemptCount: 0,
            nextRetryAt: nil,
            lastError: nil,
            acceptedMessageID: nil,
            isEphemeral: false
        )
        directStore.save([forbidden], pairing: "pairing-a")
        directStore.flush()
        XCTAssertTrue(directStore.open(pairing: "pairing-a").isEmpty)

        // Stale other-pairing outbox plist (> 24h old) is pruned when opening a new pairing.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let staleURL = folder.appendingPathComponent("oldpairing.plist")
        try Data("stale".utf8).write(to: staleURL)
        let twoDaysAgo = Date().addingTimeInterval(-48 * 60 * 60)
        try FileManager.default.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: staleURL.path)
        _ = directStore.open(pairing: "newpairing")
        directStore.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleURL.path),
                       "Stale outbox files from rotated tokens must be pruned after TTL")

        // CantripLANRequest strips reserved & malformed extra headers.
        let lanReq = CantripLANRequest(
            endpoint: .hostPort(host: "127.0.0.1", port: 9999),
            token: "tok",
            method: "POST",
            path: "/api/v1/sessions/\(sessionID)/messages?ack=compact",
            body: Data("{}".utf8),
            extraHeaders: [
                "X-Cantrip-Ack": "compact",
                "Authorization": "Bearer evil",
                "Bad Header\r\nX-Injected": "1",
            ]
        )
        let wire = String(decoding: lanReq.requestData, as: UTF8.self)
        XCTAssertTrue(wire.contains("X-Cantrip-Ack: compact\r\n"))
        XCTAssertFalse(wire.contains("Bearer evil"))
        XCTAssertFalse(wire.contains("X-Injected"))
        model.setAppActive(false)
    }

    func testPostAckSyncFailuresSurfaceWarningAndManualRetryRecovers() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-outbox-sync-warn-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }

        let client = makeClient()
        defer { client.cancelRequests() }

        let acceptedID = "99999999-9999-9999-9999-999999999999"
        let prevID = "88888888-8888-8888-8888-888888888888"
        var failDetailReads = true
        var detailReads = 0

        ResilienceTestURLProtocol.handler = { [unowned self] request in
            let path = request.url?.path ?? ""
            if request.httpMethod == "POST", path.hasSuffix("/messages") {
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(acceptedID)","queued":false,"isStreaming":true,"queuedCount":0,"historyRevision":"r2"}
                """.utf8))
            }
            if path == "/api/v1/sessions" {
                return .init(status: 200, body: self.sessionsListingJSON(revision: failDetailReads ? "r2" : "r3"))
            }
            detailReads += 1
            if failDetailReads {
                throw URLError(.networkConnectionLost)
            }
            return .init(status: 200, body: self.sessionJSON(
                supportsIdempotentSend: true,
                messages: [
                    ["id": prevID, "role": "user", "text": "Earlier", "thinking": "", "activities": []],
                    ["id": acceptedID, "role": "user", "text": "Sync warning test", "thinking": "", "activities": []],
                ],
                revision: "r3"
            ))
        }

        let model = try await makeModel(client: client, outboxDirectory: folder)
        model.appIsActive = true
        // Seed initial cached session supporting idempotent outbox sends.
        model.apply(try JSONDecoder().decode(
            CantripSessionResponse.self,
            from: sessionJSON(
                supportsIdempotentSend: true,
                messages: [["id": prevID, "role": "user", "text": "Earlier", "thinking": "", "activities": []]],
                revision: "r1"
            )
        ).session)
        model.selectedSessionID = sessionID

        let outcome = await model.sendWithOutbox("Sync warning test", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let itemID) = outcome else {
            XCTFail("Expected .enqueued")
            return
        }

        // Wait for compact POST ACK + 1st post-ACK GET failure (still below threshold -> calm "Sent · Syncing…").
        try await until {
            model.outboxItems.first(where: { $0.id == itemID })?.acceptedMessageID == acceptedID
                && (model.outboxItems.first(where: { $0.id == itemID })?.postAckSyncFailureCount ?? 0) >= 1
        }
        XCTAssertEqual(model.outboxItems.first(where: { $0.id == itemID })?.postAckSyncFailureCount, 1)
        XCTAssertEqual(model.outboxItems.first(where: { $0.id == itemID })?.hasPostAckSyncDelay, false,
                       "A single transient post-ACK GET blip must stay calm on Sent · Syncing…")

        // 2nd consecutive GET failure triggers the explicit "Sent · Sync delayed" warning badge + error reason.
        await model.refresh()
        try await until {
            (model.outboxItems.first(where: { $0.id == itemID })?.postAckSyncFailureCount ?? 0) >= 2
        }
        let delayed = try XCTUnwrap(model.outboxItems.first(where: { $0.id == itemID }))
        XCTAssertTrue(delayed.hasPostAckSyncDelay)
        XCTAssertNotNil(delayed.postAckSyncError)
        XCTAssertFalse(delayed.isRetryingPostAckSync)

        // One-tap manual retry recovers the transcript and clears the outbox bubble cleanly.
        failDetailReads = false
        model.retryPostAckSync(forSession: sessionID)
        try await until {
            model.outboxItems.isEmpty
                && model.selectedSession?.transcript.contains(where: { $0.id == acceptedID }) == true
        }
        XCTAssertTrue(model.outboxItems.isEmpty)
        XCTAssertGreaterThanOrEqual(detailReads, 3)
        model.setAppActive(false)
    }

    // MARK: - 5. Independent Outbox Write Lane, Hedged Failover, Background Task & 1-RTT Attachments

    func testOutboxWriteLaneBypassesStalledRequestGateGetPollInFIFOOrder() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }

        let model = try await makeModel(client: client)
        model.appIsActive = true
        model.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: sessionJSON()).session)
        model.selectedSessionID = sessionID

        // Hold `requestGate` to simulate a stalled 15-45s GET poll on airplane Wi-Fi.
        await model.requestGate.lock()
        var releasedGate = false
        defer {
            if !releasedGate {
                Task { await model.requestGate.unlock() }
            }
        }

        var deliveredTexts: [String] = []
        let msg1 = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa1"
        let msg2 = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaa2"
        ResilienceTestURLProtocol.handler = { [unowned self] request in
            if request.httpMethod == "POST", request.url?.path.hasSuffix("/messages") == true {
                let body = try JSONSerialization.jsonObject(with: self.readBody(request)) as? [String: Any]
                let text = body?["text"] as? String ?? ""
                deliveredTexts.append(text)
                let serverID = deliveredTexts.count == 1 ? msg1 : msg2
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(serverID)","queued":false,"isStreaming":true,"queuedCount":0,"historyRevision":"r\(deliveredTexts.count)"}
                """.utf8))
            }
            return .init(status: 200, body: self.sessionJSON(
                messages: deliveredTexts.enumerated().map { idx, text in
                    ["id": idx == 0 ? msg1 : msg2, "role": "user", "text": text, "thinking": "", "activities": []]
                },
                revision: "r\(deliveredTexts.count)"
            ))
        }

        let first = await model.sendWithOutbox("First", mode: .auto, sessionID: sessionID)
        let second = await model.sendWithOutbox("Second", mode: .auto, sessionID: sessionID)
        guard case .enqueued = first, case .enqueued = second else {
            XCTFail("Expected both prompts to enqueue")
            return
        }

        try await until(timeout: 2) {
            deliveredTexts == ["First", "Second"] && model.outboxItems.isEmpty
        }
        XCTAssertEqual(deliveredTexts, ["First", "Second"], "Outbox POSTs must bypass stalled GET polls in strict FIFO order")

        await model.requestGate.unlock()
        releasedGate = true
        model.setAppActive(false)
    }

    func testHedgedOutboxSendFailsOverWithIdenticalClientMessageID() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }

        let suite = "CantripResilienceTests.Hedge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let servers = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { secrets[$0] }, write: { secrets[$0] = $1 }, remove: { secrets[$0] = nil })
        )
        let model = CantripRemoteModel(
            urlSession: client,
            servers: servers,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: nil),
            networkMonitor: CantripNetworkMonitor(startMonitoring: false)
        )
        let configured = await model.configure(
            url: "https://primary.cantrip.example",
            pairingToken: "hedge-token",
            tailscaleOnly: true,
            fallbackURL: "https://fallback.cantrip.example",
            startPollingImmediately: false
        )
        XCTAssertTrue(configured)
        model.router.hedgeDelay = .milliseconds(80)
        model.appIsActive = true
        model.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: sessionJSON()).session)
        model.selectedSessionID = sessionID

        let acceptedID = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
        let lock = NSLock()
        var postRecords: [(host: String, headerKey: String?, bodyKey: String?)] = []

        ResilienceTestURLProtocol.asyncHandler = { [unowned self] request in
            let host = request.url?.host ?? ""
            if request.httpMethod == "POST", request.url?.path.hasSuffix("/messages") == true {
                let body = try JSONSerialization.jsonObject(with: self.readBody(request)) as? [String: Any]
                let record = (
                    host: host,
                    headerKey: request.value(forHTTPHeaderField: "Idempotency-Key"),
                    bodyKey: body?["clientMessageID"] as? String
                )
                lock.withLock { postRecords.append(record) }
                if host == "primary.cantrip.example" {
                    // Simulate black-holed Tailscale socket on airplane Wi-Fi.
                    try await Task.sleep(for: .seconds(10))
                }
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(acceptedID)","queued":false,"isStreaming":true,"queuedCount":0,"historyRevision":"r-hedge"}
                """.utf8))
            }
            return .init(status: 200, body: self.sessionJSON(
                messages: [["id": acceptedID, "role": "user", "text": "Hedged airplane prompt", "thinking": "", "activities": []]],
                revision: "r-hedge"
            ))
        }

        let start = Date()
        let outcome = await model.sendWithOutbox("Hedged airplane prompt", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let outboxID) = outcome else {
            XCTFail("Expected .enqueued")
            return
        }
        try await until(timeout: 2) {
            model.outboxItems.isEmpty
                && model.selectedSession?.transcript.contains(where: { $0.id == acceptedID }) == true
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.0)

        let captured = lock.withLock { postRecords }
        XCTAssertEqual(captured.map(\.host), ["primary.cantrip.example", "fallback.cantrip.example"])
        for entry in captured {
            XCTAssertEqual(entry.headerKey, outboxID.uuidString)
            XCTAssertEqual(entry.bodyKey, outboxID.uuidString)
        }
        XCTAssertEqual(model.router.preferred, .fallbackRemote(URL(string: "https://fallback.cantrip.example")!))
        XCTAssertEqual(model.activeTransport, .fallbackRemote(URL(string: "https://fallback.cantrip.example")!))
        model.setAppActive(false)
    }

    func testOutboxBackgroundTaskAssertionBeginsEndsAndHandlesExpirationCleanly() async throws {
        let client = makeClient()
        defer { client.cancelRequests() }
        let model = try await makeModel(client: client)
        model.appIsActive = true
        model.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: sessionJSON()).session)
        model.selectedSessionID = sessionID

        var begins = 0
        var ends = 0
        var expireCallback: (@MainActor () -> Void)?
        model.beginOutboxBackgroundTask = { _, onExpire in
            begins += 1
            expireCallback = onExpire
            var ended = false
            return {
                guard !ended else { return }
                ended = true
                ends += 1
            }
        }

        // 1. Normal delivery acquires once and releases cleanly on completion.
        let msgID = "cccccccc-cccc-cccc-cccc-cccccccccccc"
        ResilienceTestURLProtocol.handler = { [unowned self] request in
            if request.httpMethod == "POST" {
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(msgID)","queued":false,"isStreaming":false,"queuedCount":0,"historyRevision":"r2"}
                """.utf8))
            }
            return .init(status: 200, body: self.sessionJSON(
                messages: [["id": msgID, "role": "user", "text": "Quick send", "thinking": "", "activities": []]],
                revision: "r2"
            ))
        }
        _ = await model.sendWithOutbox("Quick send", mode: .auto, sessionID: sessionID)
        try await until { model.outboxFlushTask == nil && ends == 1 }
        XCTAssertEqual(begins, 1)
        XCTAssertEqual(ends, 1)

        // 2. OS background expiration cancels in-flight flush, ends assertion, and parks item as .queued.
        ResilienceTestURLProtocol.handler = nil
        let postStarted = expectation(description: "Stalled Outbox POST started")
        ResilienceTestURLProtocol.asyncHandler = { _ in
            postStarted.fulfill()
            try await Task.sleep(for: .seconds(10))
            return .init(status: 202, body: Data("{}".utf8))
        }
        let outcome = await model.sendWithOutbox("Locked phone mid-send", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let itemID) = outcome else {
            XCTFail("Expected .enqueued")
            return
        }
        await fulfillment(of: [postStarted], timeout: 1)
        XCTAssertEqual(begins, 2)
        expireCallback?()
        try await until {
            model.outboxFlushTask == nil
                && ends == 2
                && model.outboxItems.first(where: { $0.id == itemID })?.status == .queued
        }
        XCTAssertEqual(begins, 2)
        XCTAssertEqual(ends, 2)

        // 3. Rapid cancel + restart: cancelled flush #1's defer must never erase flush #2's handle.
        let firstStarted = expectation(description: "First flush POST started")
        let secondStarted = expectation(description: "Second flush POST started")
        let callLock = NSLock()
        var callCount = 0
        ResilienceTestURLProtocol.asyncHandler = { [unowned self] request in
            if request.httpMethod == "POST" {
                let current = callLock.withLock { () -> Int in
                    callCount += 1
                    return callCount
                }
                if current == 1 {
                    firstStarted.fulfill()
                    try await Task.sleep(for: .seconds(10))
                }
                secondStarted.fulfill()
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(msgID)","queued":false,"isStreaming":false,"queuedCount":0,"historyRevision":"r3"}
                """.utf8))
            }
            return .init(status: 200, body: self.sessionJSON(
                messages: [["id": msgID, "role": "user", "text": "Locked phone mid-send", "thinking": "", "activities": []]],
                revision: "r3"
            ))
        }
        model.flushOutbox(immediate: true)
        await fulfillment(of: [firstStarted], timeout: 2)
        model.cancelOutboxTasks()
        model.flushOutbox(immediate: true)
        await fulfillment(of: [secondStarted], timeout: 2)
        try await until { model.outboxFlushTask == nil && ends == 4 }
        XCTAssertEqual(begins, 4)
        XCTAssertEqual(ends, 4)
        XCTAssertNil(model.endActiveOutboxBackgroundTask)
        model.setAppActive(false)
    }

    func testOneRttAttachmentSendAndImageOutboxSkipRedundantPrepareMessageGet() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-outbox-images-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }

        let client = makeClient()
        defer { client.cancelRequests() }
        let model = try await makeModel(client: client, outboxDirectory: folder)
        model.appIsActive = true
        model.connectionState = .connected

        let fullCapJSON = try JSONSerialization.data(withJSONObject: [
            "session": [
                "id": sessionID,
                "title": "Test Tab",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "supportsAutoDelivery": true,
                "supportsIdempotentSend": true,
                "supportsImageAttachments": true,
                "supportsVideoAttachments": true,
                "supportsFileAttachments": true,
                "supportsMixedAttachments": true,
                "supportsMessageReplies": true,
                "supportsPagedHistory": true,
                "historyRevision": "rev-cap",
                "messages": [],
                "queued": [],
            ] as [String: Any],
        ])
        model.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: fullCapJSON).session)
        model.selectedSessionID = sessionID

        let photo = ChatImageAttachment(data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]))
        let imgMsgID = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        var methodsBeforeFirstPost: [String] = []
        var postClientIDs: [String] = []
        var failFirstPost = true

        ResilienceTestURLProtocol.handler = { [unowned self] request in
            let method = request.httpMethod ?? ""
            if method == "POST", request.url?.path.hasSuffix("/messages") == true {
                let body = try JSONSerialization.jsonObject(with: self.readBody(request)) as? [String: Any]
                if let cid = body?["clientMessageID"] as? String {
                    postClientIDs.append(cid)
                }
                let sentImages = body?["images"] as? [[String: Any]] ?? []
                XCTAssertEqual(sentImages.count, 1, "Image attachment must be included in Outbox POST body")
                if failFirstPost {
                    failFirstPost = false
                    throw URLError(.networkConnectionLost)
                }
                return .init(status: 202, body: Data("""
                {"ok":true,"accepted":true,"deduplicated":false,"sessionID":"\(self.sessionID)","messageID":"\(imgMsgID)","queued":false,"isStreaming":true,"queuedCount":0,"historyRevision":"rev-img"}
                """.utf8))
            }
            if postClientIDs.isEmpty {
                methodsBeforeFirstPost.append(method)
            }
            return .init(status: 200, body: self.sessionJSON(
                messages: [["id": imgMsgID, "role": "user", "text": "Look at this", "thinking": "", "activities": []]],
                revision: "rev-img"
            ))
        }

        // Part A: Image send routes through in-memory Outbox with 0 preflight GETs and idempotent retry.
        let outcome = await model.sendWithOutbox("Look at this", mode: .auto, images: [photo], sessionID: sessionID)
        guard case .enqueued(let outboxID) = outcome else {
            XCTFail("Expected confirmed-capable image send to route through Outbox, got \(outcome)")
            return
        }
        try await until { model.outboxItems.first?.status == .queued && model.outboxItems.first?.attemptCount == 1 }
        XCTAssertTrue(methodsBeforeFirstPost.isEmpty, "Image Outbox send must not issue a preflight prepareMessage GET")
        XCTAssertEqual(model.outboxItems.first?.isEphemeral, true, "Image Outbox items stay strictly in memory")
        model.outboxStore.flush()
        let pairingKey = try XCTUnwrap(model.savedCopyPairing)
        XCTAssertTrue(CantripOutboxStore(directory: folder).open(pairing: pairingKey).isEmpty,
                      "Raw image bytes must never be persisted into the Caches outbox plist")

        model.retryOutboxItem(id: outboxID)
        try await until {
            model.outboxItems.isEmpty
                && model.selectedSession?.transcript.contains(where: { $0.id == imgMsgID }) == true
        }
        XCTAssertEqual(postClientIDs, [outboxID.uuidString, outboxID.uuidString],
                       "Retried image Outbox send must reuse identical clientMessageID")

        // Part B: Direct `send(...)` with live cached capabilities also skips redundant prepareMessage GET (1 RTT).
        model.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: fullCapJSON).session)
        model.connectionState = .connected
        var directMethods: [String] = []
        ResilienceTestURLProtocol.handler = { request in
            directMethods.append(request.httpMethod ?? "")
            return .init(status: 200, body: fullCapJSON)
        }
        let sentDirect = await model.send("Direct 1-RTT photo", mode: .auto, images: [photo], sessionID: sessionID)
        XCTAssertTrue(sentDirect, model.errorMessage ?? "direct send failed")
        XCTAssertEqual(directMethods, ["POST"], "Cached capabilities must allow 1-RTT POST without redundant prepareMessage GET")

        // Part C: Non-idempotent cold/legacy host must NEVER hedge across routes.
        let legacySuite = "CantripResilienceTests.NoHedge.\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        addTeardownBlock { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        var legacySecrets: [String: String] = [:]
        let legacyServers = ServerProfiles(
            kind: .cantrip,
            defaults: legacyDefaults,
            credentials: ServerCredentialStore(
                read: { legacySecrets[$0] },
                write: { legacySecrets[$0] = $1 },
                remove: { legacySecrets[$0] = nil }
            )
        )
        let legacyModel = CantripRemoteModel(
            urlSession: client,
            servers: legacyServers,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: nil),
            networkMonitor: CantripNetworkMonitor(startMonitoring: false)
        )
        let legacyOK = await legacyModel.configure(
            url: "https://primary.cantrip.example",
            pairingToken: "legacy-token",
            tailscaleOnly: true,
            fallbackURL: "https://fallback.cantrip.example",
            startPollingImmediately: false
        )
        XCTAssertTrue(legacyOK)
        legacyModel.router.hedgeDelay = .milliseconds(50)
        legacyModel.appIsActive = true
        // Cold/unconfirmed session (no cached supportsIdempotentSend == true): must NOT hedge.
        let hostsLock = NSLock()
        var legacyPostHosts: [String] = []
        ResilienceTestURLProtocol.handler = nil
        ResilienceTestURLProtocol.asyncHandler = { request in
            if request.httpMethod == "POST" {
                hostsLock.withLock { legacyPostHosts.append(request.url?.host ?? "") }
                try await Task.sleep(for: .milliseconds(160))
                throw URLError(.networkConnectionLost)
            }
            return .init(status: 200, body: fullCapJSON)
        }
        let legacyOutcome = await legacyModel.sendWithOutbox("Uncertain write", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let legacyID) = legacyOutcome else {
            XCTFail("Expected cold-launch .enqueued")
            return
        }
        try await until { legacyModel.outboxItems.first(where: { $0.id == legacyID })?.status == .failed }
        XCTAssertEqual(hostsLock.withLock { legacyPostHosts }, ["primary.cantrip.example"],
                       "Unconfirmed/non-idempotent hosts must never hedge or replay POST across routes")

        // Part D: Stale SavedCopy snapshot with supportsIdempotentSend == true must ALSO refuse hedging.
        legacyModel.apply(try JSONDecoder().decode(CantripSessionResponse.self, from: fullCapJSON).session)
        legacyModel.savedCopyParts = [CantripSavedCopy.Part.tab(sessionID)]
        XCTAssertTrue(legacyModel.isSavedCopy(forSession: sessionID))
        legacyModel.router.clearCooldowns()
        hostsLock.withLock { legacyPostHosts.removeAll() }
        let savedCopyOutcome = await legacyModel.sendWithOutbox("Saved copy cold send", mode: .auto, sessionID: sessionID)
        guard case .enqueued(let savedCopyID) = savedCopyOutcome else {
            XCTFail("Expected .enqueued")
            return
        }
        try await until { legacyModel.outboxItems.first(where: { $0.id == savedCopyID })?.status == .failed }
        XCTAssertEqual(hostsLock.withLock { legacyPostHosts }, ["primary.cantrip.example"],
                       "Stale SavedCopy capabilities must never authorize hedged failover before live confirmation")

        legacyModel.setAppActive(false)
        model.setAppActive(false)
    }
}
