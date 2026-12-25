import Network
import XCTest
@testable import Hermes

/// Two devices of a cluster that answer as told, over HTTP or by hand.
private final class ToldDevices: @unchecked Sendable {
    struct Device {
        let id: String
        var epoch = 1
        var leader = "desk-a"
        var leads = false
        var up = true
        var url = ""
        var direct: [String] = []
        var refuses: String?
    }
    struct Seen: Equatable { let device: String, method: String, path: String, bearer: String }

    static let sessionID = "55555555-5555-5555-5555-555555555555"
    let token = "pairing-token-\(UUID().uuidString)"
    private let lock = NSLock()
    private var devices: [Device]
    private var log: [Seen] = []
    /// The device takes the change, and its answer never arrives.
    private var losing: String?
    private let cluster: Bool

    init(cluster: Bool = true) {
        self.cluster = cluster
        devices = ["desk-a", "desk-b"].map { Device(id: $0, leads: $0 == "desk-a", url: "https://\($0).example.ts.net", direct: $0 == "desk-b" ? ["192.0.2.7:8766"] : []) }
    }

    func change(_ id: String, _ body: (inout Device) -> Void) {
        lock.withLock { body(&devices[devices.firstIndex { $0.id == id }!]) }
    }
    func loseAnswer(to path: String) { lock.withLock { losing = path } }
    /// desk-a is gone and desk-b coordinates in the next epoch.
    func takeOver() {
        change("desk-a") { $0.up = false }
        change("desk-b") { $0.epoch = 2; $0.leader = "desk-b"; $0.leads = true }
    }
    var seen: [Seen] { lock.withLock { log } }
    func count(_ device: String, _ method: String, _ path: String) -> Int {
        seen.filter { $0.device == device && $0.method == method && $0.path == path }.count
    }

    func answer(host: String, method: String, path: String, bearer: String) throws -> (status: Int, headers: [String: String], body: Data) {
        let lose = lock.withLock { () -> Bool in
            guard losing == path, method == "POST" else { return false }
            losing = nil
            return true
        }
        if lose {
            lock.withLock { log.append(Seen(device: "desk-a", method: method, path: path, bearer: bearer)) }
            takeOver()
            throw URLError(.networkConnectionLost)
        }
        return try lock.withLock {
            guard let d = devices.first(where: { host == $0.id || host == URL(string: $0.url)?.host }) else { throw URLError(.cannotFindHost) }
            guard d.up else { throw URLError(.cannotConnectToHost) }
            log.append(Seen(device: d.id, method: method, path: path, bearer: bearer))
            func reply(_ status: Int, _ json: [String: Any]) throws -> (Int, [String: String], Data) {
                (status, ["Content-Type": "application/json", "X-Cantrip-Coordinator": "\(d.epoch);\(d.leader);digest"], try JSONSerialization.data(withJSONObject: json))
            }
            if path.hasPrefix("/api/v1/clients"), !cluster { return try reply(404, ["error": "This device has no cluster."]) }
            switch path {
            case "/api/v1/clients/challenge":
                return try reply(200, ["cluster": "c-1", "member": d.id, "challenge": "1.a.b"])
            case "/api/v1/clients":
                guard bearer == token, d.id == "desk-a" else { return try reply(401, ["error": "Not paired."]) }
                return try reply(200, ["client": "app:1", "cluster": "c-1", "member": d.id, "main": true])
            case "/api/v1/clients/session":
                if let code = d.refuses { return try reply(403, ["error": "Refused.", "code": code]) }
                let members = devices.map { ["id": $0.id, "name": $0.id, "url": $0.url, "direct": $0.direct, "lan": "lan-\($0.id)"] as [String: Any] }
                return try reply(200, ["pass": "pass-\(d.id)", "seconds": 3600, "epoch": d.epoch, "leader": d.leader, "leads": d.leads,
                                       "digest": "digest", "members": members])
            default: break
            }
            guard bearer == "pass-\(d.id)" || (bearer == token && d.id == "desk-a") else { return try reply(401, ["error": "Not paired."]) }
            let session: [String: Any] = [
                "id": Self.sessionID, "title": "On \(d.id)", "workdir": "/tmp", "isStreaming": false, "canResume": false, "councilMode": false,
                "queuedCount": 0, "supportsAutoDelivery": true, "supportsIdempotentSend": true, "supportsPagedHistory": true, "historyRevision": d.id,
            ]
            let open = session.merging(["messages": [], "queued": []]) { $1 }
            switch (method, path) {
            case ("GET", "/api/v1/sessions"): return try reply(200, ["sessions": [session]].merging(cluster ? ["clusterClients": true] : [:]) { $1 })
            case ("POST", "/api/v1/sessions"), ("GET", "/api/v1/sessions/\(Self.sessionID)"): return try reply(200, ["session": open])
            case ("POST", "/api/v1/sessions/\(Self.sessionID)/messages"):
                return try reply(202, ["ok": true, "accepted": true, "deduplicated": false, "sessionID": Self.sessionID, "queued": false,
                                       "messageID": "66666666-6666-6666-6666-666666666666", "isStreaming": true, "queuedCount": 0, "historyRevision": "r2"])
            case ("GET", "/health"): return try reply(200, ["status": "ok"])
            default: return try reply(404, ["error": "Not here."])
            }
        }
    }
}

private final class ToldDevicesProtocol: URLProtocol {
    nonisolated(unsafe) static var devices: ToldDevices?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let devices = Self.devices, let url = request.url else { throw URLError(.badURL) }
            let bearer = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
            let a = try devices.answer(host: url.host ?? "", method: request.httpMethod ?? "GET", path: url.path, bearer: bearer)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: a.headers)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: a.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

/// Phase 3 item 1 and 5 for the iPhone, iPad, Familiar and Home window: the app goes on with the device that takes over.
@MainActor
final class CantripClusterFollowerTests: XCTestCase {
    private let home = CantripTransport.remote(URL(string: "https://desk-a.example.ts.net")!)
    private let next = CantripTransport.remote(URL(string: "https://desk-b.example.ts.net")!)
    private var saved: CantripClusterPairing?
    private var moves = 0

    override func tearDown() {
        ToldDevicesProtocol.devices = nil
        super.tearDown()
    }

    private func follower(_ devices: ToldDevices, saved: CantripClusterPairing? = nil) -> CantripClusterFollower {
        CantripClusterFollower(saved: saved, .init(
            token: devices.token, name: "Phone\n(Cantrip)", kind: "phone", homeRoutes: { [home] in [home] },
            ask: { transport, proof, path, _ in
                let host: String
                switch transport {
                case .remote(let url), .fallbackRemote(let url): host = url.host ?? ""
                case .lan: host = "desk-b"
                }
                do {
                    let a = try devices.answer(host: host, method: "POST", path: path, bearer: proof.bearer)
                    return (a.status, a.body)
                } catch let error as URLError { throw CantripRemoteError.from(error) }
            },
            save: { [weak self] in self?.saved = $0 }, onMove: { [weak self] in self?.moves += 1 }, settle: .milliseconds(30)
        ))
    }

    private func paired(_ devices: ToldDevices) async throws -> CantripClusterFollower {
        let f = follower(devices)
        f.enrollIfOffered(true)
        await f.settled()
        XCTAssertEqual(saved?.home, "desk-a")
        XCTAssertEqual(saved?.main, true)
        return f
    }

    private func until(_ what: String, _ done: () -> Bool) async throws {
        let limit = Date().addingTimeInterval(10)
        while !done() {
            if Date() > limit { return XCTFail("Timed out: \(what)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Choosing

    func testGoesOnWithTheNextCoordinatorAndNeverBackToAnOlderOne() async throws {
        let d = ToldDevices(), f = try await paired(d)
        d.change("desk-a") { $0.up = false }
        var moved = await f.findLeader()
        XCTAssertFalse(moved, "nobody coordinates yet")
        XCTAssertTrue(f.lost)
        d.takeOver()
        await f.recover()
        XCTAssertEqual([saved?.at, f.device], ["desk-b", "desk-b"])
        XCTAssertEqual([saved?.epoch, moves], [2, 1])
        XCTAssertFalse(f.lost)
        // desk-a is back and still thinks it coordinates; desk-b is away for a moment.
        d.change("desk-a") { $0.up = true }
        d.change("desk-b") { $0.up = false }
        moved = await f.findLeader()
        XCTAssertFalse(moved)
        XCTAssertEqual(saved?.at, "desk-b")
        // Both answer and both say they coordinate: the newer epoch counts.
        d.change("desk-b") { $0.up = true }
        moved = await f.findLeader()
        XCTAssertFalse(moved)
        XCTAssertEqual([saved?.at, f.awayURL?.host], ["desk-b", "desk-b.example.ts.net"])
        // Opened again later, it starts there.
        XCTAssertTrue(follower(d, saved: saved).routes.contains(next))
    }

    func testMovesWhenTheDeviceInUseNamesAnotherCoordinator() async throws {
        let d = ToldDevices(), f = try await paired(d)
        d.change("desk-a") { $0.epoch = 2; $0.leader = "desk-b"; $0.leads = false }
        d.change("desk-b") { $0.epoch = 2; $0.leader = "desk-b"; $0.leads = true }
        f.heard("1;desk-a;digest", from: home)
        await f.settled()
        XCTAssertEqual(saved?.at, "desk-a")
        f.heard("2;desk-b;digest", from: home)
        try await until("the move") { self.saved?.at == "desk-b" }
    }

    // MARK: What each device is shown

    func testThePairingTokenGoesToNoOtherDevice() async throws {
        let d = ToldDevices(), f = try await paired(d)
        d.takeOver()
        await f.findLeader()
        let lan = try XCTUnwrap(CantripDirectAddress.endpoint("192.0.2.7:8766"))
        XCTAssertEqual(f.routes, [next, .lan(lan)])
        for route in f.routes {
            let proof = try await f.proof(for: route)
            XCTAssertEqual(proof, CantripClusterProof(bearer: "pass-desk-b", lanIdentity: "cantrip-client-v1:app:1", lanSecret: "lan-desk-b"))
        }
        XCTAssertFalse(d.seen.contains { $0.device == "desk-b" && $0.bearer == d.token })
        let early = d.seen.filter { $0.device == "desk-b" }.map(\.bearer)
        XCTAssertTrue(early.allSatisfy(\.isEmpty), "signing in shows no pass and no token")
    }

    func testUsesNoAddressWithoutEncryption() async throws {
        let d = ToldDevices()
        d.change("desk-b") { $0.url = "http://desk-b.example"; $0.direct = [] }
        let f = try await paired(d)
        XCTAssertEqual(saved?.members.map(\.url), ["https://desk-a.example.ts.net", ""])
        d.takeOver()
        let moved = await f.findLeader()
        XCTAssertFalse(moved)
        XCTAssertFalse(d.seen.contains { $0.device == "desk-b" })
    }

    func testARemovedAppIsBackToItsTokenAndTellsNoOtherDeviceAboutIt() async throws {
        for away in [false, true] {
            let d = ToldDevices(), f = try await paired(d)
            moves = 0
            if away { d.takeOver(); await f.findLeader() }
            let id = away ? "desk-b" : "desk-a", route = away ? next : home
            d.change(id) { $0.refuses = "revoked" }
            f.forget(CantripClusterProof(bearer: "pass-\(id)", lanIdentity: "", lanSecret: ""))
            do {
                let proof = try await f.proof(for: route)
                XCTAssertFalse(away)
                XCTAssertEqual(proof, .token(d.token), "the device it paired with decides by the token")
            } catch { XCTAssertTrue(away, "\(error)") }
            XCTAssertNil(saved)
            XCTAssertNil(CantripClusterFollower.following(d.token))
            XCTAssertEqual(moves, away ? 2 : 1)
            XCTAssertFalse(d.seen.contains { $0.device == "desk-b" && $0.bearer == d.token })
            f.enrollIfOffered(true)
            await f.settled()
            XCTAssertNil(saved, "a removed app doesn't enrol again by itself at once")
        }
    }

    /// The hosts check the same values (ClusterClientsXCTests, cluster-app.test.ts).
    func testSignsTheTextsTheHostsCheck() throws {
        XCTAssertEqual(try CantripClusterClientKey.enrollText(cluster: "c-1", member: "desk-a", name: "Phone", kind: "phone", publicKey: "a2V5", challenge: "1.a.b"),
                       "cantrip-cluster/client-enroll/v1\ncluster=c-1\nmember=desk-a\nname=Phone\nkind=phone\nkey=a2V5\nchallenge=1.a.b")
        XCTAssertEqual(try CantripClusterClientKey.sessionText(cluster: "c-1", member: "desk-a", client: "app:1", challenge: "1.a.b"),
                       "cantrip-cluster/client-session/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nchallenge=1.a.b")
        XCTAssertEqual(CantripClusterFollower.plain(" Phone\n(Cantrip)\u{7} "), "Phone (Cantrip)")
    }

    // MARK: The whole app

    private func app(_ devices: ToldDevices, profiles: ServerProfiles? = nil) async throws -> (model: CantripRemoteModel, profiles: ServerProfiles) {
        ToldDevicesProtocol.devices = devices
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ToldDevicesProtocol.self]
        let session = URLSession(configuration: configuration)
        addTeardownBlock { session.invalidateAndCancel() }
        let kept: ServerProfiles
        if let profiles { kept = profiles } else {
            let suite = "CantripClusterFollowerTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
            var secrets: [String: String] = [:]
            kept = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: ServerCredentialStore(
                read: { secrets[$0] }, write: { secrets[$0] = $1 }, remove: { secrets[$0] = nil }))
        }
        let model = CantripRemoteModel(urlSession: session, servers: kept, savedCopy: CantripSavedCopy(directory: nil),
                                       outboxStore: CantripOutboxStore(directory: nil), networkMonitor: CantripNetworkMonitor(startMonitoring: false))
        model.appIsActive = true // refresh() reads nothing for an app in the background; set directly, so nothing polls by itself.
        addTeardownBlock { @MainActor in model.setAppActive(false) }
        if profiles == nil {
            try await model.selectServer(try kept.add(ServerDraft(name: "Desk", url: "https://desk-a.example.ts.net", credential: devices.token, tailscaleOnly: true)))
        }
        return (model, kept)
    }

    private func pairedApp(_ devices: ToldDevices) async throws -> (model: CantripRemoteModel, profiles: ServerProfiles) {
        let made = try await app(devices)
        await made.model.refresh()
        await made.model.clusterFollower?.settled()
        XCTAssertEqual(made.model.clusterFollower?.saved?.at, "desk-a")
        return made
    }

    func testTheAppReadsFromTheNextDeviceAndStaysThereAfterARestart() async throws {
        let d = ToldDevices(), (model, profiles) = try await pairedApp(d)
        XCTAssertEqual(model.sessions.map(\.title), ["On desk-a"])
        XCTAssertNil(model.followedDevice)
        d.takeOver()
        await model.refresh()
        XCTAssertEqual(model.sessions.map(\.title), ["On desk-b"], "one read was enough")
        XCTAssertEqual(model.followedDevice, "desk-b")
        XCTAssertEqual(model.currentBaseURL?.host, "desk-b.example.ts.net")
        XCTAssertFalse(d.seen.contains { $0.device == "desk-b" && $0.bearer == d.token })

        let before = d.seen.count
        let again = try await app(d, profiles: profiles).model
        XCTAssertEqual(again.followedDevice, "desk-b")
        await again.refresh()
        XCTAssertEqual(again.sessions.map(\.title), ["On desk-b"])
        XCTAssertTrue(d.seen.dropFirst(before).allSatisfy { $0.device == "desk-b" })
        // The pairing goes with the saved device.
        let server = try XCTUnwrap(profiles.selected)
        XCTAssertNotNil(profiles.clusterPairing(for: server))
        try profiles.remove(server)
        XCTAssertNil(profiles.clusterPairing(for: server))
    }

    func testAChangeThatMayHaveArrivedIsNotMadeAgainOnTheNextDevice() async throws {
        for lost in [true, false] {
            let d = ToldDevices(), model = try await pairedApp(d).model
            if lost { d.loseAnswer(to: "/api/v1/sessions") } else { d.takeOver() }
            let made = await model.createSession()
            XCTAssertEqual(made, !lost)
            XCTAssertEqual(d.count("desk-b", "POST", "/api/v1/sessions"), lost ? 0 : 1)
            await model.refresh()
            XCTAssertEqual(model.followedDevice, "desk-b")
            XCTAssertEqual(d.count("desk-b", "POST", "/api/v1/sessions"), lost ? 0 : 1)
        }
    }

    func testAMessageTheOldDeviceMayHaveIsHeldForALook() async throws {
        let d = ToldDevices(), model = try await pairedApp(d).model, path = "/api/v1/sessions/\(ToldDevices.sessionID)/messages"
        d.loseAnswer(to: path)
        guard case .enqueued(let id) = await model.sendWithOutbox("Hello", mode: .auto, sessionID: ToldDevices.sessionID) else { return XCTFail("not queued") }
        try await until("the lost answer") { d.count("desk-a", "POST", path) == 1 }
        await model.refresh()
        try await until("the takeover") { model.followedDevice == "desk-b" }
        model.flushOutbox(immediate: true)
        try await until("the held message") { model.outboxItems.first?.status == .failed }
        XCTAssertTrue(model.outboxItems.first?.lastError?.contains("desk-a may have received this") == true, model.outboxItems.first?.lastError ?? "none")
        XCTAssertEqual(d.count("desk-b", "POST", path), 0)
        model.retryOutboxItem(id: id)
        try await until("the second look's send") { d.count("desk-b", "POST", path) == 1 }
    }

    func testASingleDeviceGetsNoExtraRequest() async throws {
        let d = ToldDevices(cluster: false), model = try await app(d).model
        await model.refresh()
        await model.refresh()
        await model.clusterFollower?.settled()
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertNil(model.clusterFollower?.saved)
        XCTAssertFalse(d.seen.contains { $0.path.contains("/clients") })
        XCTAssertTrue(d.seen.allSatisfy { $0.bearer == d.token })
    }
}
