import CryptoKit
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
        let key = Curve25519.Signing.PrivateKey()
        var publicKey: String { key.publicKey.rawRepresentation.base64EncodedString() }
        /// Whom it names as devices that may coordinate, and what it shows for itself.
        var names = ["desk-a", "desk-b"]
        var proof: [[String: Any]] = []
        /// It keeps a copy and can't reach desk-a.
        var offers = false
        /// It answers with a key that isn't its own.
        var forged = false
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
    /// desk-a's word, in the member list numbered `epoch`, that desk-b may coordinate.
    func grant(epoch: Int) throws -> [String: Any] {
        try lock.withLock {
            let a = devices[0], b = devices[1]
            let text = try ClusterSigned.canonical("role-grant", [("cluster", "c-1"), ("device", b.id), ("key", b.publicKey), ("roles", "coordinator,runner"), ("epoch", String(epoch)), ("signer", a.id)])
            return ["grant": ["deviceId": b.id, "publicKey": b.publicKey, "roles": ["runner", "coordinator"], "epoch": epoch, "signerId": a.id,
                              "signature": try a.key.signature(for: Data(text.utf8)).base64EncodedString()] as [String: Any]]
        }
    }
    /// Only the phone knows that this one was removed.
    static let removed = ["deviceId": "desk-x", "publicKey": "gone"]
    /// Changes what desk-b asks the phone to sign.
    var asks: [String: Any] { get { lock.withLock { changes } } set { lock.withLock { changes = newValue } } }
    private var changes: [String: Any] = [:]
    private var approval: [String: Any]?
    var approved: [String: Any]? { lock.withLock { approval } }
    /// desk-b does it, and its answer never arrives.
    private var losesApproval = false
    func loseApproval() { lock.withLock { losesApproval = true } }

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

    func answer(host: String, method: String, path: String, bearer: String, sent: Data = Data()) throws -> (status: Int, headers: [String: String], body: Data) {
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
                var said: [String: Any] = ["pass": "pass-\(d.id)", "seconds": 3600, "epoch": d.epoch, "leader": d.leader, "leads": d.leads,
                                           "digest": "digest", "members": members]
                if d.leads {
                    let keys = Dictionary(uniqueKeysWithValues: devices.filter { d.names.contains($0.id) }.map { ($0.id, $0.publicKey) })
                    said["knows"] = ["epoch": 5, "revoked": [Self.removed], "keys": keys] as [String: Any]
                }
                if d.leads || d.offers { said["proof"] = d.proof }
                if d.offers { said["takeover"] = ["from": "desk-a", "fromName": "desk-a"] }
                let asked = try JSONSerialization.jsonObject(with: sent) as? [String: Any] ?? [:]
                let text = String(decoding: try JSONSerialization.data(withJSONObject: said), as: UTF8.self)
                let signed = try CantripClusterClientKey.answerText(cluster: "c-1", member: d.id, client: asked["client"] as? String ?? "", nonce: asked["nonce"] as? String ?? "", said: text)
                return try reply(200, ["said": text, "signature": try (d.forged ? .init() : d.key).signature(for: Data(signed.utf8)).base64EncodedString()])
            default: break
            }
            guard bearer == "pass-\(d.id)" || (bearer == token && d.id == "desk-a") else { return try reply(401, ["error": "Not paired."]) }
            let session: [String: Any] = [
                "id": Self.sessionID, "title": "On \(d.id)", "workdir": "/tmp", "isStreaming": false, "canResume": false, "councilMode": false,
                "queuedCount": 0, "supportsAutoDelivery": true, "supportsIdempotentSend": true, "supportsPagedHistory": true, "historyRevision": d.id,
            ]
            let open = session.merging(["messages": [], "queued": []]) { $1 }
            switch (method, path) {
            case ("POST", "/api/v1/cluster/takeover"):
                let signer = (try JSONSerialization.jsonObject(with: sent) as? [String: Any])?["signerId"] as? String ?? ""
                let p: [String: Any] = ["clusterId": "c-1", "deviceId": d.id, "publicKey": d.publicKey, "fromHolder": "desk-a", "fromEpoch": 1, "toEpoch": 2,
                                        "membershipEpoch": 4, "revoked": [[String: Any]](), "nonce": "n", "expiresAt": 1_766_300_300_000, "signerId": signer]
                return try reply(200, ["from": "desk-a", "fromName": "desk-a", "name": d.id, "promotion": p.merging(changes) { $1 }])
            case ("POST", "/api/v1/cluster/takeover/approve"):
                approval = (try JSONSerialization.jsonObject(with: sent) as? [String: Any])?["promotion"] as? [String: Any]
                let at = devices.firstIndex { $0.id == d.id }!
                (devices[at].epoch, devices[at].leader, devices[at].leads, devices[at].offers) = (2, d.id, true, false)
                if losesApproval { throw URLError(.networkConnectionLost) }
                return try reply(200, ["message": "done"])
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
    static let header = "X-Told-Devices"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var known: [String: ToldDevices] = [:]
    /// Each test's requests reach its own devices: an app may still read something after its test is over.
    static func add(_ devices: ToldDevices) { lock.withLock { known[devices.token] = devices } }
    static func forgetAll() { lock.withLock { known = [:] } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let devices = Self.lock.withLock({ Self.known[request.value(forHTTPHeaderField: Self.header) ?? ""] }), let url = request.url else { throw URLError(.badURL) }
            let bearer = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
            let a = try devices.answer(host: url.host ?? "", method: request.httpMethod ?? "GET", path: url.path, bearer: bearer, sent: Self.body(of: request))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: a.status, httpVersion: "HTTP/1.1", headerFields: a.headers)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: a.body)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data(), part = [UInt8](repeating: 0, count: 4_096)
        while case let n = stream.read(&part, maxLength: part.count), n > 0 { data.append(contentsOf: part[..<n]) }
        return data
    }
}

/// Phase 3 item 1 and 5 for the iPhone, iPad, Familiar and Home window: the app goes on with the device that takes over.
@MainActor
final class CantripClusterFollowerTests: XCTestCase {
    private let home = CantripTransport.remote(URL(string: "https://desk-a.example.ts.net")!)
    private let next = CantripTransport.remote(URL(string: "https://desk-b.example.ts.net")!)
    private var saved: CantripClusterPairing?
    private var moves = 0

    override func tearDown() {
        ToldDevicesProtocol.forgetAll()
        super.tearDown()
    }

    private func follower(_ devices: ToldDevices, saved: CantripClusterPairing? = nil) -> CantripClusterFollower {
        CantripClusterFollower(saved: saved, .init(
            token: devices.token, name: "Phone\n(Cantrip)", kind: "phone", homeRoutes: { [home] in [home] },
            ask: { transport, proof, path, body in
                let host: String
                switch transport {
                case .remote(let url), .fallbackRemote(let url): host = url.host ?? ""
                case .lan: host = "desk-b"
                }
                do {
                    let a = try devices.answer(host: host, method: "POST", path: path, bearer: proof.bearer, sent: body)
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

    // MARK: Whom to believe

    /// The hosts and the Windows app judge the same grants (Tests/Fixtures/cluster/grants.json).
    func testBelievesExactlyTheSharedGrants() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let f = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/grants.json"))) as? [String: Any])
        let cases = try XCTUnwrap(f["cases"] as? [[String: Any]]), device = try XCTUnwrap(f["device"] as? String)
        XCTAssertEqual(cases.count, 15)
        for c in cases {
            let knows = CantripClusterKnowledge(epoch: c["since"] as! Int, revoked: (c["revoked"] as! [String]).map { .init(deviceId: "x", publicKey: $0) }, keys: c["trusted"] as! [String: String])
            XCTAssertEqual(knows.mayCoordinate(cluster: f["clusterId"] as! String, proof: c["proof"])[device] != nil, c["may"] as? Bool, "\(c["why"] ?? "")")
        }
        let p = try XCTUnwrap(CantripClusterGrant.read(CantripClusterPromotion.self, f["promotion"]!))
        XCTAssertEqual(try p.text(), f["promotionText"] as? String)
        var merged = p
        merged.revoked = [.init(deviceId: p.revoked[1].deviceId, publicKey: "\(p.revoked[1].publicKey),\(p.revoked[0].deviceId)|\(p.revoked[0].publicKey)")]
        XCTAssertThrowsError(try merged.text(), "two removals made one would sign the same")
        XCTAssertNil(CantripClusterKnowledge(["epoch": 1, "revoked": [[String: Any]](), "keys": ["a": 7]] as [String: Any]))
        XCTAssertNil(CantripClusterKnowledge(nil))
    }

    func testFollowsNoDeviceThatNobodyLetCoordinate() async throws {
        for (shown, follows) in [(nil, false), (4, false), (5, true)] as [(Int?, Bool)] {
            let d = ToldDevices()
            d.change("desk-a") { $0.names = ["desk-a"] }
            let f = try await paired(d)
            let proof = try shown.map { [try d.grant(epoch: $0)] } ?? []
            d.takeOver()
            d.change("desk-b") { $0.epoch = 99; $0.proof = proof }
            let moved = await f.findLeader()
            XCTAssertEqual(moved, follows, "\(shown ?? 0)")
            XCTAssertEqual([saved?.at, "\(saved?.epoch ?? -1)"], follows ? ["desk-b", "99"] : ["desk-a", "1"])
        }
    }

    func testUsesNoDeviceThatAnswersWithAnotherKey() async throws {
        let d = ToldDevices(), f = try await paired(d)
        d.takeOver()
        d.change("desk-b") { $0.forged = true; $0.epoch = 99 }
        var moved = await f.findLeader()
        XCTAssertFalse(moved)
        XCTAssertEqual([saved?.at, "\(saved?.epoch ?? -1)"], ["desk-a", "1"])
        d.change("desk-b") { $0.forged = false }
        moved = await f.findLeader()
        XCTAssertTrue(moved)
        // The device in use too, once its key is known.
        d.change("desk-b") { $0.forged = true }
        let later = follower(d, saved: saved)
        do { _ = try await later.proof(for: next); XCTFail("believed") } catch {}
        XCTAssertNil(later.heldProof(for: next))
    }

    // MARK: Taking over

    /// desk-a is gone; desk-b has a copy and offers itself.
    private func offered(_ d: ToldDevices, proof: Bool = true) async throws -> CantripClusterFollower {
        d.change("desk-a") { $0.names = ["desk-a"] }
        let f = try await paired(d)
        XCTAssertNil(f.offer)
        let grant = try d.grant(epoch: 5)
        d.change("desk-a") { $0.up = false }
        d.change("desk-b") { $0.offers = true; $0.proof = proof ? [grant] : [] }
        await f.findLeader()
        return f
    }

    func testTheOwnerLetsTheStandbyTakeOver() async throws {
        for lost in [false, true] {
            let d = ToldDevices(), f = try await offered(d), offer = try XCTUnwrap(f.offer)
            XCTAssertEqual(offer, CantripClusterTakeover(id: "desk-b", name: "desk-b", from: "desk-a", fromName: "desk-a"))
            if lost { d.loseApproval() }
            var texts: [String] = []
            try await f.takeOver(offer, signer: "client:me") { texts.append($0); return "signature" }
            // Once, with the removal and the member list that only this app knew of.
            XCTAssertEqual(texts.count, 1)
            XCTAssertTrue(texts[0].hasPrefix("cantrip-cluster/promotion/v1\ncluster=c-1\ndevice=desk-b\n"), texts[0])
            XCTAssertTrue(texts[0].contains("\nfrom=desk-a\nfrom-epoch=1\nto-epoch=2\nmembership=5\nrevoked=desk-x|gone\n"), texts[0])
            XCTAssertEqual(d.approved?["signature"] as? String, "signature")
            XCTAssertEqual(d.approved?["revoked"] as? [[String: String]], [ToldDevices.removed])
            XCTAssertEqual([saved?.at, "\(saved?.epoch ?? 0)"], ["desk-b", "2"], "lost: \(lost)")
            XCTAssertNil(f.offer)
            XCTAssertFalse(d.seen.contains { $0.device == "desk-b" && $0.bearer == d.token })
        }
    }

    func testSignsNothingButTheTakeoverItOffered() async throws {
        for (key, value) in [("clusterId", "c-2"), ("deviceId", "desk-c"), ("publicKey", "another"), ("fromHolder", "desk-c"), ("fromEpoch", 0), ("toEpoch", 3), ("signerId", "client:other"), ("expiresAt", "soon")] as [(String, Any)] {
            let d = ToldDevices(), f = try await offered(d), offer = try XCTUnwrap(f.offer)
            d.asks = [key: value]
            do {
                try await f.takeOver(offer, signer: "client:me") { _ in XCTFail("signed another \(key)"); return "" }
                XCTFail(key)
            } catch let refused as CantripClusterFollower.Refused { XCTAssertEqual(refused.code, "mismatch", key) }
            XCTAssertNil(d.approved, key)
        }
        let d = ToldDevices(), f = try await offered(d), offer = try XCTUnwrap(f.offer)
        do {
            try await f.takeOver(offer, signer: "client:me") { _ in throw CancellationError() }
            XCTFail("without Face ID")
        } catch is CancellationError {}
        XCTAssertNil(d.approved)
        XCTAssertEqual(saved?.at, "desk-a")
        // desk-a answers again: there is nothing to offer.
        d.change("desk-a") { $0.up = true }
        await f.findLeader()
        XCTAssertNil(f.offer)
    }

    func testADeviceThatNobodyLetCoordinateIsNotOffered() async throws {
        let f = try await offered(ToldDevices(), proof: false)
        XCTAssertNil(f.offer)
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
        XCTAssertEqual(try CantripClusterClientKey.answerText(cluster: "c-1", member: "desk-a", client: "app:1", nonce: "n", said: "{}"),
                       "cantrip-cluster/client-answer/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nnonce=n\nsaid=44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a")
        XCTAssertEqual(CantripClusterFollower.plain(" Phone\n(Cantrip)\u{7} "), "Phone (Cantrip)")
    }

    // MARK: The whole app

    private func app(_ devices: ToldDevices, profiles: ServerProfiles? = nil) async throws -> (model: CantripRemoteModel, profiles: ServerProfiles) {
        ToldDevicesProtocol.add(devices)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ToldDevicesProtocol.self]
        configuration.httpAdditionalHeaders = [ToldDevicesProtocol.header: devices.token]
        let session = URLSession(configuration: configuration) // Never invalidated: a read that begins after the test would crash the run.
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

    #if targetEnvironment(simulator)
    /// The whole way: the app shows the offer, one Face ID signs it, and the list comes from the next device.
    func testTheOfferIsShownAndOneCheckAcceptsIt() async throws {
        let d = ToldDevices(), model = try await pairedApp(d).model
        XCTAssertNil(model.clusterTakeover)
        d.change("desk-a") { $0.up = false }
        d.change("desk-b") { $0.offers = true }
        await model.refresh()
        let offer = try XCTUnwrap(model.clusterTakeover)
        var box: String?, asked: [String] = []
        let none = await model.approveTakeover(offer, key: ClusterApprovalKey(read: { nil }, write: { _ in }, authorize: { _ in }))
        XCTAssertTrue(none?.contains("cantrip cluster promote") == true, none ?? "taken without a key")
        let key = ClusterApprovalKey(read: { box }, write: { box = $0 }, authorize: { asked.append($0) }), me = try key.create(name: "Phone")
        let refused = await model.approveTakeover(offer, key: key)
        XCTAssertNil(refused)
        XCTAssertEqual(asked, ["Let desk-b take over from desk-a"])
        XCTAssertNil(model.clusterTakeover)
        XCTAssertEqual(model.followedDevice, "desk-b")
        let p = try XCTUnwrap(CantripClusterGrant.read(CantripClusterPromotion.self, try XCTUnwrap(d.approved)))
        XCTAssertEqual(p.signerId, me.id)
        XCTAssertTrue(CantripClusterGrant.verify(try p.text(), signature: p.signature ?? "", publicKey: me.publicKey))
        // It reads the new device's list by itself.
        try await until("the list of desk-b") { model.sessions.map(\.title) == ["On desk-b"] }
    }
    #endif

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
