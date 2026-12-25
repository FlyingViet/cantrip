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
        try XCTUnwrap(try keys.session(try app.session(try keys.challenge()))["pass"] as? String)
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
