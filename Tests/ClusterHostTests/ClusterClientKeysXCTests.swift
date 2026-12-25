import CantripCluster
import CryptoKit
import Network
import XCTest
@testable import Cantrip

/// A paired client with a key of its own, as an app holds it.
struct ClientApp {
    var name = "Phone"
    let key = P256.Signing.PrivateKey()
    var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }
    var id: String { ClusterClients.id(publicKey) }
    private func sign(_ text: String) throws -> String { try key.signature(for: Data(text.utf8)).rawRepresentation.base64EncodedString() }

    /// Bodies for the challenge a device gave; `member`: whom the client believes it talks to.
    func enrolment(_ c: [String: Any], member: String? = nil) throws -> [String: Any] {
        let challenge = c["challenge"] as? String ?? ""
        let text = try ClusterClients.enrollText(cluster: c["cluster"] as? String ?? "", member: member ?? c["member"] as? String ?? "", name: name, kind: "phone", publicKey: publicKey, challenge: challenge)
        return ["name": name, "kind": "phone", "publicKey": publicKey, "challenge": challenge, "signature": try sign(text)]
    }

    func session(_ c: [String: Any], member: String? = nil) throws -> [String: Any] {
        let challenge = c["challenge"] as? String ?? ""
        let text = try ClusterClients.sessionText(cluster: c["cluster"] as? String ?? "", member: member ?? c["member"] as? String ?? "", client: id, challenge: challenge)
        return ["client": id, "challenge": challenge, "signature": try sign(text)]
    }
}

/// Phase 3 item 5 on the Mac host: a coordinator and members with files of their own, without a network.
@MainActor
final class ClusterClientKeysXCTests: XCTestCase {
    private var c: TestCluster!
    override func setUp() async throws { c = TestCluster(); try c.configure() }
    override func tearDown() async throws { c.tearDown() }

    private var main: ClusterClientKeys { c.host.clients }
    @MainActor private final class Tokens { var a = "token-a", b = "token-b" }
    private final class Gone: @unchecked Sendable {
        private let lock = NSLock()
        private var said: Set<String> = []
        func add(_ what: String) { lock.withLock { _ = said.insert(what) } }
        var all: Set<String> { lock.withLock { said } }
    }

    private func code(_ body: () async throws -> Any) async -> String {
        do { _ = try await body(); return "taken" } catch { return (error as? ClusterError)?.code ?? "\(error)" }
    }
    private func pass(_ app: ClientApp, _ keys: ClusterClientKeys) throws -> String {
        let answer = try keys.session(try app.session(try keys.challenge())) // apart: XCTUnwrap records an expected refusal as a failure
        return try XCTUnwrap(answer["pass"] as? String)
    }
    private func enroll(_ app: ClientApp, _ keys: ClusterClientKeys, token: String = "token-a") async throws -> [String: Any] {
        try await keys.enroll(try app.enrolment(try keys.challenge()), token: token)
    }
    private func settled(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) } // check:allow-timer: the main queue settles a removal
        XCTAssertTrue(done(), what)
    }

    func testASingleDeviceHasNothingToSignInTo() async throws {
        XCTAssertFalse(main.isActive)
        let asked = await code { try self.main.challenge() }
        XCTAssertEqual(asked, "no-cluster")
        XCTAssertNil(main.caller("anything"))
        XCTAssertTrue(main.lanKeys().isEmpty)
        main.changed()
        XCTAssertFalse(c.host.hasCluster)
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.host.folder.path), "no file for it either")
    }

    func testAClientOfTheCoordinatorSignsInOnEveryMember() async throws {
        let b = try await c.join(), app = ClientApp()
        let said = try await enroll(app, main)
        XCTAssertEqual(said["main"] as? Bool, true)
        let early = await code { try self.pass(app, b.host.clients) }
        XCTAssertEqual(early, "unknown-client")
        await b.agent.beat()
        for keys in [main, b.host.clients] {
            let pass = try pass(app, keys)
            XCTAssertEqual(keys.caller(pass)?.client.id, app.id)
            XCTAssertEqual(keys.caller(pass)?.limited, false)
            XCTAssertNil(keys.caller(pass + "x"))
        }
        // A pass is good on the device that gave it only.
        XCTAssertNil(b.host.clients.caller(try pass(app, main)))
        XCTAssertFalse("\(c.host.withKernel { $0.clients() } ?? [])".contains("token-a"), "the records hold no pairing token")
        let list = try main.members(app.id)
        XCTAssertEqual(list["leads"] as? Bool, true)
        XCTAssertEqual(try b.host.clients.members(app.id)["leads"] as? Bool, false)
        XCTAssertEqual((list["members"] as? [[String: Any]])?.count, 2)
    }

    func testAClientOfOneMemberStaysOnThatMember() async throws {
        let b = try await c.join(), app = ClientApp()
        let said = try await enroll(app, b.host.clients, token: "token-b")
        XCTAssertEqual(said["main"] as? Bool, false)
        XCTAssertEqual(c.host.withKernel { $0.clients().map(\.via) }, [[.init(member: "desk-b", grant: ClusterClients.grant("token-b"))]])
        _ = try pass(app, b.host.clients)
        let there = await code { try self.pass(app, self.main) }
        XCTAssertEqual(there, "elsewhere")
        XCTAssertNil(main.lanKeys()[app.id])
        XCTAssertNotNil(b.host.clients.lanKeys()[app.id])
    }

    func testNoProofThatIsForgedOldOrForAnotherDevice() async throws {
        let b = try await c.join(), app = ClientApp()
        _ = try await enroll(app, main)
        await b.agent.beat()
        let used = try main.challenge()
        _ = try main.session(try app.session(used))
        var got = await code { try self.main.session(try app.session(used)) }
        XCTAssertEqual(got, "challenge", "used once")
        got = await code { try self.main.session(try app.session(try b.host.clients.challenge())) }
        XCTAssertEqual(got, "challenge", "another device's")
        got = await code { try self.main.session(try app.session(try self.main.challenge(), member: "desk-b")) }
        XCTAssertEqual(got, "bad-signature", "signed for another device")
        got = await code { try self.main.session(try app.session(try self.main.challenge()).merging(["signature": try ClientApp().session(try self.main.challenge())["signature"] as Any]) { $1 }) }
        XCTAssertEqual(got, "bad-signature", "another key")
        got = await code { try await self.main.enroll(try ClientApp().enrolment(try self.main.challenge()).merging(["publicKey": app.publicKey]) { $1 }, token: "token-a") }
        XCTAssertEqual(got, "bad-signature", "a key it doesn't have")
        let late = try main.challenge(), then = main.ticks()
        main.ticks = { then + ClusterClientKeys.challengeMs + 1_000 }
        got = await code { try self.main.session(try app.session(late)) }
        XCTAssertEqual(got, "challenge", "a minute old")
        // The same steps with nothing wrong.
        let good = try pass(app, main)
        XCTAssertNotNil(main.caller(good))
        main.ticks = { then + ClusterClientKeys.challengeMs + 1_000 + ClusterClientKeys.passMs + 1 }
        XCTAssertNil(main.caller(good), "a pass ends after an hour")
    }

    func testARemovedClientIsGoneEverywhereAndTheOthersStay() async throws {
        let b = try await c.join(), lost = ClientApp(name: "Old phone"), kept = ClientApp(name: "Laptop")
        let tokens = Tokens(), gone = Gone()
        main.tokens = { [tokens.a] }
        main.replaceToken = { tokens.a = "token-a2" }
        main.gone = { gone.add("a \($0)") }
        b.host.clients.tokens = { [tokens.b] }
        b.host.clients.replaceToken = { tokens.b = "token-b2" }
        b.host.clients.gone = { gone.add("b \($0)") }
        for app in [lost, kept] { _ = try await enroll(app, main) }
        await b.agent.beat()
        let onA = try pass(lost, main), onB = try pass(lost, b.host.clients), others = (try pass(kept, main), try pass(kept, b.host.clients))
        let lan = try XCTUnwrap(b.host.clients.lanKeys()[lost.id])
        XCTAssertNotEqual(lan, b.host.clients.lanKeys()[kept.id])
        XCTAssertNotEqual(lan, main.lanKeys()[lost.id])

        // Not from afar without a signature.
        let action = "cluster.unpair.\(lost.id)"
        XCTAssertNotNil(c.fields(local: true)[action])
        do { _ = try await c.post(["action": action]); XCTFail("removed without the owner") } catch {}
        c.confirms = false
        do { _ = try await c.post(["action": action], local: true); XCTFail("removed although the owner said no") } catch {}
        XCTAssertEqual(c.host.withKernel { $0.clients().filter { $0.revokedAt != nil }.count }, 0)
        XCTAssertNotNil(main.caller(onA))
        c.confirms = true
        let done = try await c.post(["action": action], local: true)
        XCTAssertTrue("\(done)".contains("These were paired with the same code: Laptop."), "\(done)")
        XCTAssertNil(main.caller(onA))
        XCTAssertNotNil(main.caller(others.0))
        try await settled("the token it knew") { tokens.a == "token-a2" }
        await b.agent.beat()
        XCTAssertNil(b.host.clients.caller(onB))
        XCTAssertNotNil(b.host.clients.caller(others.1))
        XCTAssertNil(b.host.clients.lanKeys()[lost.id])
        XCTAssertEqual(gone.all, ["a \(lost.id)", "b \(lost.id)"])
        try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: nothing should happen
        XCTAssertEqual(tokens.b, "token-b", "it never knew that one")
        XCTAssertEqual(tokens.a, "token-a2")
        let again = await code { try await self.enroll(lost, self.main, token: "token-a2") }
        XCTAssertEqual(again, "revoked")
        let signIn = await code { try self.pass(lost, self.main) }
        XCTAssertEqual(signIn, "revoked")
    }

    func testAMemberThatIsCutOffTakesOnlyItsOwn() async throws {
        let b = try await c.join(), app = ClientApp(), own = ClientApp(name: "Kitchen"), keys = b.host.clients
        _ = try await enroll(app, main)
        _ = try await enroll(own, keys, token: "token-b")
        var now: UInt64 = 1_000_000
        keys.ticks = { now }
        await b.agent.beat()
        let theirs = try pass(app, keys), mine = try pass(own, keys)
        now += ClusterClientKeys.cutOffMs
        XCTAssertEqual(keys.caller(theirs)?.limited, false)
        now += 1
        XCTAssertEqual(keys.caller(theirs)?.limited, true)
        XCTAssertEqual(keys.caller(mine)?.limited, false)
        await b.agent.beat()
        XCTAssertEqual(keys.caller(theirs)?.limited, false, "it answers again")
    }

    /// A forwarded request says for whom, and the device it goes to checks that itself.
    func testAForwardedRequestNamesAClientThatIsStillPaired() async throws {
        let b = try await c.join(), app = ClientApp(), kept = ClientApp(name: "Laptop"), own = ClientApp(name: "Kitchen"), keys = b.host.clients
        var now: UInt64 = 1_000_000
        keys.ticks = { now }
        for a in [app, kept] { _ = try await enroll(a, main) }
        func said(_ claim: Any?) async -> String { await keys.refusal(of: claim)?.code ?? "taken" }
        var got = await said(app.id)
        XCTAssertEqual(got, "taken", "enrolled after the last heartbeat")
        _ = try await enroll(own, keys, token: "token-b")
        for (claim, expected) in [(nil, "no-client"), ("", "unknown-client"), (7, "unknown-client"), ("app:\(String(repeating: "0", count: 32))", "unknown-client"), ("Token", "unknown-client"),
                                  (app.publicKey, "unknown-client"), (own.id, "elsewhere"), ("token", "taken"), ("local", "taken"), (kept.id, "taken")] as [(Any?, String)] {
            got = await said(claim)
            XCTAssertEqual(got, expected, "\(claim ?? "none")")
        }
        _ = try await c.post(["action": "cluster.unpair.\(app.id)"], local: true)
        await b.agent.beat()
        got = await said(app.id)
        XCTAssertEqual(got, "revoked")
        now += ClusterClientKeys.cutOffMs + 1
        got = await said(kept.id)
        XCTAssertEqual(got, "cut-off", "it can't know who was removed since")
        await b.agent.beat()
        got = await said(kept.id)
        XCTAssertEqual(got, "taken")
        // The coordinator went back to a version that names nobody and has no list.
        b.tamper = { $0["clients"] = nil }
        await b.agent.beat()
        got = await said(nil)
        XCTAssertEqual(got, "taken")
        got = await said(kept.id)
        XCTAssertEqual(got, "unknown-client")
        b.tamper = nil
        await b.agent.beat()
        got = await said(nil)
        XCTAssertEqual(got, "no-client")
    }

    /// Whom a request is from is part of what the coordinator signed: changed on the way, no call is taken.
    func testACallChangedOnTheWayIsRefused() async throws {
        let b = try await c.join(), app = ClientApp(), other = ClientApp(name: "Laptop"), relay = ClusterRelay(), link = ClusterLink()
        for a in [app, other] { _ = try await enroll(a, main) }
        await b.agent.beat()
        (relay.host, relay.waitSeconds) = (c.host, 0.2)
        final class Way: @unchecked Sendable { var change: (String) -> String = { $0 }; var answers: [Int] = [] }
        let way = Way(), coordinator = c.host
        link.runner = ClusterRunner()
        link.member = ClusterMember(host: b.host) { request in
            let body = request.httpBody ?? Data(), path = request.url!.path, method = request.httpMethod ?? "GET"
            let headers = Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
            guard ClusterRelay.takes(path) else {
                let reply = coordinator.handle(method: method, path: path, headers: headers, body: body)
                return (reply.data, reply.status)
            }
            if path.contains("/relay/result/"), let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] { way.answers.append(json["status"] as? Int ?? 0) }
            let reply = await withCheckedContinuation { done in
                relay.handle(method: method, path: path, headers: headers, body: body) { done.resume(returning: $0) }
            }
            var json = reply.body
            if let payload = json["payload"] as? String { json["payload"] = way.change(payload) }
            return (try JSONSerialization.data(withJSONObject: json), reply.status)
        }
        link.member.local = b.agent.local
        let beat = await link.member.beat()
        XCTAssertEqual(beat, .ok)
        let id = try XCTUnwrap(b.agent.membership?.deviceId), tab = "/api/v1/sessions/\(UUID().uuidString)"
        func send() async throws -> Int {
            way.answers = []
            relay.start(id, ["kind": "http", "method": "GET", "target": "\(tab)?recentExchanges=1", "headers": [String: String](), "client": app.id])
            let outcome = await link.poll()
            for _ in 0..<40 where outcome == 200 && way.answers.isEmpty { try await Task.sleep(for: .milliseconds(50)) } // check:allow-timer: the answer is on its way
            return outcome
        }
        _ = await link.poll()
        for (what, change) in [("the client", { $0.replacingOccurrences(of: app.id, with: other.id) }), ("the query", { $0.replacingOccurrences(of: "recentExchanges=1", with: "recentExchanges=9") }),
                               ("the method", { $0.replacingOccurrences(of: "\"GET\"", with: "\"POST\"") }), ("no client", { $0.replacingOccurrences(of: "\"client\":", with: "\"whose\":") })] as [(String, (String) -> String)] {
            var changed = false
            way.change = { let new = change($0); changed = changed || new != $0; return new }
            let outcome = try await send()
            XCTAssertTrue(changed, what)
            XCTAssertEqual(outcome, 0, what)
            XCTAssertEqual(way.answers, [], what)
        }
        way.change = { $0 }
        let outcome = try await send()
        XCTAssertEqual(outcome, 200, "the same request, as it was signed")
        XCTAssertTrue(way.answers.allSatisfy { $0 == 404 } && !way.answers.isEmpty, "taken; that tab doesn't exist there: \(way.answers)")
    }

    /// An app that sends a nonce gets an answer only this device can give.
    func testADeviceSignsItsAnswer() async throws {
        let app = ClientApp()
        _ = try await c.join()
        _ = try await enroll(app, main)
        let nonce = String(repeating: "n", count: 32), key = try c.host.deviceKey().publicKey
        let answer = try main.session(try app.session(try main.challenge()).merging(["nonce": nonce]) { $1 })
        let said = try XCTUnwrap(answer["said"] as? String), signature = try XCTUnwrap(answer["signature"] as? String)
        func good(_ said: String, _ nonce: String, member: String = "desk-a", client: String? = nil) throws -> Bool {
            ClusterCrypto.verify(try ClusterClients.answerText(cluster: c.host.withKernel { $0.clusterId ?? "" } ?? "", member: member, client: client ?? app.id, nonce: nonce, said: said), signature: signature, publicKey: key)
        }
        XCTAssertTrue(try good(said, nonce))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(said.utf8)) as? [String: Any])?["member"] as? String, "desk-a")
        XCTAssertFalse(try good(said + " ", nonce))
        XCTAssertFalse(try good(said, String(repeating: "m", count: 32)))
        XCTAssertFalse(try good(said, nonce, member: "desk-b"))
        XCTAssertFalse(try good(said, nonce, client: "app:other"))
        let short = await code { try self.main.session(try app.session(try self.main.challenge()).merging(["nonce": "short"]) { $1 }) }
        XCTAssertEqual(short, "bad-request")
    }

    /// A page may read this device's answers only when it came from a full member, at the address that one reports.
    func testOnlyAMembersOwnPageMayReadAnswers() async throws {
        let b = try await c.join()
        func address(_ id: String, _ url: String) throws {
            let details = String(decoding: try JSONSerialization.data(withJSONObject: ["address": url]), as: UTF8.self)
            _ = try c.host.withKernel { try $0.recordProbe(id, capabilities: ["macos"], signins: [:], detailsJSON: details, proto: 1, now: ClusterSettings.now()) }
        }
        XCTAssertFalse(main.isPage("https://desk-b.example.ts.net"), "no address known yet")
        try address("desk-a", "https://desk-a.example.ts.net")
        try address("desk-b", "https://desk-b.example.ts.net:8443")
        await b.agent.beat()
        for keys in [main, b.host.clients] {
            for page in ["https://desk-a.example.ts.net", "https://desk-b.example.ts.net:8443"] { XCTAssertTrue(keys.isPage(page), page) }
            for page in ["https://example.com", "null", "", "https://desk-b.example.ts.net", "http://desk-a.example.ts.net", "https://desk-a.example.ts.net.example.com", "https://desk-c.example.ts.net"] {
                XCTAssertFalse(keys.isPage(page), page)
            }
        }
    }

    private func registration(_ token: String, mark: String? = "0123456789abcdef") -> RemotePushRegistration {
        .init(installationID: UUID(), serverID: UUID(), deviceToken: String(repeating: token, count: 32), environment: "production", inputNeeded: true, topic: RemotePushTopic.cantripAgent, mark: mark)
    }

    /// Apple's key goes to the devices that can take over, and the cluster knows where each client's alerts go.
    func testThePushKeyIsSealedOnlyToWhoCanTakeOver() async throws {
        let b = try await c.join(), other = try await c.join("desk-c"), app = ClientApp(), own = ClientApp(name: "Kitchen")
        let apple = RemotePushConfiguration(keyID: "TESTKEY123", teamID: "TESTTEAM12", key: P256.Signing.PrivateKey())
        func envelope() -> SecretEnvelope? { c.host.withKernel { $0.envelope(ClusterClientKeys.pushSecret) } ?? nil }
        XCTAssertNil(main.sharePushKey(own: nil))
        XCTAssertEqual(main.sharePushKey(own: apple), apple)
        XCTAssertNil(envelope(), "nobody can take over yet")
        let key = try c.host.deviceKey(), me = try XCTUnwrap(c.host.withKernel { $0.coordinatorId } ?? nil)
        try c.host.withKernel { k in
            var g = try k.grantFor("desk-b", roles: Array(Set(k.device("desk-b")!.roles + [.coordinator])).sorted(), signerId: me)
            g.signature = ClusterCrypto.sign(try ClusterText.roleGrant(g, clusterId: k.clusterId!), secretKey: key.secretKey)
            try k.grantRoles(g)
        }
        XCTAssertEqual(main.sharePushKey(own: apple), apple)
        let sealed = try XCTUnwrap(envelope())
        XCTAssertEqual(sealed.sealed.keys.sorted(), [me, "desk-b"].sorted())
        XCTAssertEqual(main.sharePushKey(own: nil), apple, "without a file of its own it uses the cluster's")
        XCTAssertEqual(envelope(), sealed, "nothing new, nothing written")
        let there = try b.host.deviceKey(), elsewhere = try other.host.deviceKey()
        let text = try XCTUnwrap(c.host.withKernel { try $0.openSecret(ClusterClientKeys.pushSecret, reader: ("desk-b", there)) })
        XCTAssertTrue(String(decoding: text, as: UTF8.self).contains("TESTKEY123"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(text)) as? [String: Any])?["topics"] as? [String], RemotePushTopic.allowed.sorted(), "the only apps that a Windows PC may send to")
        XCTAssertThrowsError(try c.host.withKernel { try $0.openSecret(ClusterClientKeys.pushSecret, reader: ("desk-c", elsewhere)) })
        let changed = RemotePushConfiguration(keyID: "TESTKEY456", teamID: "TESTTEAM12", key: P256.Signing.PrivateKey())
        XCTAssertEqual(main.sharePushKey(own: changed), changed)
        XCTAssertGreaterThan(try XCTUnwrap(envelope()).version, sealed.version)

        _ = try await enroll(app, main)
        _ = try await enroll(own, b.host.clients, token: "token-b")
        await b.agent.beat()
        let it = registration("ab")
        try main.keepPush(it, for: app.id)
        XCTAssertEqual(main.subscribers()?.registrations, [app.id: it])
        try main.keepPush(registration("cd", mark: nil), for: app.id)
        XCTAssertEqual(main.subscribers()?.registrations, [app.id: it], "an older app's stays on the Mac it registered with")
        let theirs = try XCTUnwrap(b.host.clients.subscribers())
        XCTAssertTrue(theirs.registrations.isEmpty)
        XCTAssertEqual(theirs.clients, [app.id], "its own client keeps hearing from it")
        XCTAssertEqual([main.mayAlert(app.id), b.host.clients.mayAlert(app.id), b.host.clients.mayAlert(own.id)], [true, false, true])
        let there2 = await code { try b.host.clients.keepPush(it, for: app.id) }
        XCTAssertEqual(there2, "elsewhere")
        XCTAssertNoThrow(try b.host.clients.keepPush(it, for: own.id))
        main.forgetPush(app.id, "an older address")
        XCTAssertEqual(main.subscribers()?.registrations.count, 1)
        main.forgetPush(app.id, it.deviceToken)
        XCTAssertEqual(main.subscribers()?.registrations.count, 0)
    }

    private actor Apple {
        var got: [(token: String, mark: String)] = [], status = 200
        func answer(_ r: URLRequest) -> (Data, HTTPURLResponse) {
            let json = (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? [String: Any]
            got.append((String(r.url!.lastPathComponent.prefix(2)), (json?["cantrip"] as? [String: String])?["fingerprint"] ?? ""))
            return (Data(#"{"reason":"Unregistered"}"#.utf8), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        func refuse(_ on: Bool = true) { status = on ? 410 : 200 }
        func take() -> [String] { defer { got = [] }; return got.map { "\($0.token) \($0.mark)" }.sorted() }
    }

    /// The sender on a Mac takes over the cluster's list, and gives it up again.
    func testTheClustersClientsHearFromWhoeverCoordinates() async throws {
        let apple = Apple(), key = RemotePushConfiguration(keyID: "TESTKEY123", teamID: "TESTTEAM12", key: P256.Signing.PrivateKey())
        let push = RemoteNotifications(file: c.dir.appendingPathComponent("push.json"), configuration: { key }, send: { await apple.answer($0) })
        await push.activate(fingerprint: "token-of-this-mac")
        let shared = registration("aa", mark: nil), alone = registration("bb", mark: "bbbbbbbbbbbbbbbb"), phone = registration("cc", mark: "cccccccccccccccc")
        try await push.register(shared, fingerprint: "token-of-this-mac")
        try await push.register(alone, fingerprint: "token-of-this-mac", client: "app:alone")
        let lost = Gone()
        func adopt(_ list: RemoteClusterSubscribers?) async { await push.adopt({ list }, onInvalid: { lost.add("\($0) \($1.prefix(2))") }) }
        func alerts(_ count: Int) async throws -> [String] {
            await push.enqueue(RemoteCompletion(id: UUID(), sessionID: UUID(), title: "Tab", summary: "Done", completedAt: Date()))
            for _ in 0..<300 { if await apple.got.count >= count { break }; try await Task.sleep(for: .milliseconds(10)) } // check:allow-timer: the alerts are on their way
            try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: nothing more should come
            return await apple.take()
        }
        let own = ["aa token-of-this-mac", "bb bbbbbbbbbbbbbbbb"]
        await adopt(.init(registrations: ["app:phone": phone], clients: ["app:phone"]))
        var got = try await alerts(3)
        XCTAssertEqual(got, own + ["cc cccccccccccccccc"], "each by what its app knows")
        await adopt(nil)
        got = try await alerts(3)
        XCTAssertEqual(got.count, 3, "nobody known to coordinate: as it was")
        await push.activate(fingerprint: "new-token")
        got = try await alerts(2)
        XCTAssertEqual(got, ["bb bbbbbbbbbbbbbbbb", "cc cccccccccccccccc"], "a new pairing token ends only what used the old one")
        await adopt(.init(registrations: [:], clients: ["app:phone"]))
        got = try await alerts(1)
        XCTAssertEqual(got, ["bb bbbbbbbbbbbbbbbb"], "another device coordinates")
        await apple.refuse()
        got = try await alerts(1)
        XCTAssertEqual([got.count, lost.all.count], [1, 1])
        XCTAssertEqual(lost.all, ["app:alone bb"])
        // It has the list, but no longer the lead: the next coordinator sends this one.
        await apple.refuse(false)
        await push.adopt({ .init(registrations: ["app:phone": phone], clients: ["app:phone"]) }, mayAlert: { _ in false }, onInvalid: { _, _ in })
        got = try await alerts(1)
        XCTAssertEqual(got, [])
        await adopt(.init(registrations: ["app:phone": phone], clients: ["app:phone"]))
        got = try await alerts(1)
        XCTAssertEqual(Set(got), ["cc cccccccccccccccc"], "it leads again")
        await push.activate(fingerprint: nil)
    }

    func testARemovalTheNewCoordinatorMissedComesBackFromAMember() async throws {
        let b = try await c.join(), app = ClientApp(), kept = ClientApp(name: "Laptop")
        for a in [app, kept] { _ = try await enroll(a, main) }
        await b.agent.beat()
        var m = try XCTUnwrap(b.agent.membership)
        m.revoked = [app.publicKey]
        try PrivateFile.write(m, to: b.host.folder.appendingPathComponent("membership.json"))
        b.agent.reload()
        let there = await code { try self.pass(app, b.host.clients) }
        XCTAssertEqual(there, "revoked", "at once on the device that heard of it")
        await b.agent.beat()
        XCTAssertEqual(c.host.withKernel { $0.clients().filter { $0.revokedAt != nil }.map(\.id) }, [app.id])
        _ = try pass(kept, main)
    }
}

/// The LAN port with one key for the pairing token and one for each paired client.
@MainActor
final class RemoteLANClientKeysXCTests: XCTestCase {
    /// Apple's listener with several pre-shared keys: each works, and no other does.
    func testEachKeyOpensThePortAndNoOtherDoes() async throws {
        let listener = try NWListener(using: RemoteLANProtocol.listenerParameters(token: "token-1", clients: ["app:1": "key-1", "app:2": "key-2"]), on: .any)
        defer { listener.cancel() }
        let queue = DispatchQueue(label: "lan-listener"), ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { c in
            c.start(queue: queue)
            c.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { _, _, _, _ in
                c.send(content: Data("HTTP/1.1 200 OK\r\n\r\n".utf8), contentContext: .finalMessage, completion: .idempotent)
            }
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        let port = Int(try XCTUnwrap(listener.port).rawValue)
        var got: [String: String] = [:]
        for (what, parameters) in [("token", RemoteLANProtocol.parameters(token: "token-1")), ("first", RemoteLANProtocol.parameters(client: "app:1", secret: "key-1")),
                                   ("second", RemoteLANProtocol.parameters(client: "app:2", secret: "key-2")), ("old token", RemoteLANProtocol.parameters(token: "token-0")),
                                   ("another's key", RemoteLANProtocol.parameters(client: "app:1", secret: "key-2")), ("unknown", RemoteLANProtocol.parameters(client: "app:3", secret: "key-3"))] {
            got[what] = await RemoteLANTokenXCTests.ready(parameters, port: port, bearer: "")
        }
        for what in ["token", "first", "second"] { XCTAssertEqual(got[what], "200", what) }
        for what in ["old token", "another's key", "unknown"] { XCTAssertNotEqual(got[what], "200", what) }
    }
}
