import XCTest
@testable import CantripCluster

/// Local adoption without a network: both sides exchange real frames, and every refusal has a control.
final class ClusterAdoptionXCTests: XCTestCase {
    let mainKey = ClusterCrypto.generateDeviceKey(), deviceKey = ClusterCrypto.generateDeviceKey()
    let now: Int64 = 1_800_000_000_000

    func device(signedBy key: DeviceKeyPair? = nil) -> AdoptableDevice {
        AdoptableDevice(offer: AdoptionOffer(deviceId: "desk-b", name: "Desk B", system: "macOS 26.1", publicKey: deviceKey.publicKey, nonce: "", expiresAt: 0), now: now) {
            ClusterCrypto.sign($0, secretKey: (key ?? self.deviceKey).secretKey)
        }
    }

    /// Through the wire format, as the sockets send it.
    func wire(_ m: AdoptionMessage) throws -> AdoptionMessage {
        let data = try ClusterAdoption.frame(m)
        XCTAssertEqual(ClusterAdoption.length(data.prefix(4)), data.count - 4)
        return try ClusterAdoption.read(Data(data.dropFirst(4)))
    }

    /// One adoption from hello to done; throws what the main device would show.
    func adopt(_ d: AdoptableDevice, code: String, at: Int64? = nil, seen: ((AdoptionOffer) -> AdoptionOffer)? = nil,
               edit: ((inout AdoptionMessage) -> Void)? = nil) throws -> AdoptableDevice.Attempt {
        let at = at ?? now, attempt = d.attempt()
        defer { attempt.end(at) }
        let hello = try attempt.receive(wire(AdoptionMessage("hello")), now: at).reply!.expect("offer")
        let offer = hello.offer!
        let main = try AdoptionByMain(offer: seen?(offer) ?? offer, code: code, mainKey: mainKey.publicKey)
        let answer = try XCTUnwrap(attempt.receive(wire(main.start()), now: at).reply)
        var invite = try main.invite(wire(answer), address: "https://desk-a.example.ts.net", requestId: "r1")
        edit?(&invite)
        let refused = try attempt.receive(wire(invite), now: at).reply
        if let refused { _ = try refused.expect("accept") }
        try main.accepted(wire(attempt.accept()))
        XCTAssertTrue(try attempt.receive(wire(main.done()), now: at).close)
        return attempt
    }

    func code(_ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) -> String {
        do { try body() } catch { return (error as? ClusterError)?.code ?? "\(error)" }
        return "accepted"
    }

    func wrong(_ d: AdoptableDevice) -> String { d.code == "000000" ? "111111" : "000000" }

    func testTheRightCodeAdopts() throws {
        let d = device()
        let attempt = try adopt(d, code: d.code)
        XCTAssertTrue(attempt.isDone)
        XCTAssertEqual(attempt.invitation, AdoptionInvitation(address: "https://desk-a.example.ts.net", requestId: "r1", mainKey: mainKey.publicKey))
    }

    func testAWrongCodeEndsTheAttempt() throws {
        let d = device(), before = d.code
        let attempt = d.attempt()
        XCTAssertEqual(code { _ = try adopt(d, code: wrong(d)) }, "wrong-code")
        XCTAssertNil(attempt.invitation)
        XCTAssertEqual(d.code, before, "one wrong code keeps the code")
        XCTAssertEqual(code { _ = try adopt(d, code: d.code) }, "accepted", "control: the right one still works")
    }

    func testTheThirdWrongCodeReplacesItAndTheTenthClosesTheScreen() throws {
        let d = device(), first = d.offer.nonce
        for i in 1...10 {
            XCTAssertTrue(d.isOpen, "\(i)")
            let nonce = d.offer.nonce
            XCTAssertEqual(code { _ = try adopt(d, code: wrong(d)) }, "wrong-code")
            XCTAssertEqual(d.isOpen && d.offer.nonce != nonce, i % 3 == 0, "\(i)")
        }
        XCTAssertFalse(d.isOpen)
        XCTAssertEqual(d.code, "")
        XCTAssertNotEqual(d.offer.nonce, first)
        XCTAssertEqual(code { _ = try adopt(d, code: d.code) }, "closed")
    }

    /// Learning the answer and hanging up costs the same as finishing with a wrong proof.
    func testHangingUpAfterAGuessCounts() throws {
        let d = device(), first = d.offer.nonce
        for _ in 0..<3 {
            let attempt = d.attempt()
            let main = try AdoptionByMain(offer: d.offer, code: wrong(d), mainKey: mainKey.publicKey)
            XCTAssertEqual(attempt.receive(main.start(), now: now).reply?.type, "answer")
            XCTAssertEqual(d.attempt().receive(main.start(), now: now).reply?.code, "busy", "no guesses side by side")
            XCTAssertEqual(attempt.receive(main.start(), now: now).reply?.type, "refused", "and none twice on one connection")
            attempt.end(now)
        }
        XCTAssertNotEqual(d.offer.nonce, first)
        let main = try AdoptionByMain(offer: d.offer, code: d.code, mainKey: mainKey.publicKey)
        XCTAssertEqual(d.attempt().receive(main.start(), now: now).reply?.type, "answer", "control: the new code is open to a new attempt")
    }

    func testARightCodeCostsNothing() throws {
        let d = device(), nonce = d.offer.nonce
        for _ in 0..<12 { XCTAssertTrue(try adopt(d, code: d.code).isDone) }
        XCTAssertTrue(d.isOpen)
        XCTAssertEqual(d.offer.nonce, nonce)
    }

    func testTheCodeChangesEveryFiveMinutes() throws {
        let d = device(), old = d.offer
        XCTAssertEqual(code { _ = try adopt(d, code: d.code, at: now + ClusterAdoption.codeTTL - 1) }, "accepted", "control: just before")
        XCTAssertEqual(code { _ = try adopt(d, code: d.code, at: now + ClusterAdoption.codeTTL, seen: { _ in old }) }, "stale")
        XCTAssertNotEqual(d.offer.nonce, old.nonce)
    }

    /// What the owner saw is what gets adopted: any change on the way makes a right code fail.
    func testAChangedOfferFails() throws {
        let other = ClusterCrypto.generateDeviceKey().publicKey
        let edits: [(String, (inout AdoptionOffer) -> Void)] = [
            ("key", { $0.publicKey = other }), ("name", { $0.name = "Desk C" }), ("id", { $0.deviceId = "desk-c" }), ("system", { $0.system = "x" }),
            ("roles", { $0.roles.append("coordinator") }), ("tier", { $0.tier = "linux-member" }), ("expiry", { $0.expiresAt += 1 }), ("protocol", { $0.protocol += 1 })]
        for (name, edit) in edits {
            let d = device()
            XCTAssertEqual(code { _ = try adopt(d, code: d.code, seen: { var o = $0; edit(&o); return o }) }, "wrong-code", name)
        }
        let d = device()
        XCTAssertEqual(code { _ = try adopt(d, code: d.code, seen: { $0 }) }, "accepted", "control")
    }

    func testAnEditedInvitationAndAKeyNobodyHoldsFail() throws {
        var d = device()
        XCTAssertEqual(code { _ = try adopt(d, code: d.code, edit: { $0.sealed = Data(repeating: 1, count: 80).base64EncodedString() }) }, "adoption")
        XCTAssertEqual(code { _ = try adopt(d, code: d.code, edit: { $0.proof = Data(repeating: 1, count: 32).base64EncodedString() }) }, "wrong-code")
        d = device(signedBy: ClusterCrypto.generateDeviceKey())
        XCTAssertEqual(code { _ = try adopt(d, code: d.code) }, "adoption", "it offered a key it can't sign with")
    }

    func testTheHelloNeverHoldsTheCode() throws {
        let d = device()
        let reply = try XCTUnwrap(d.attempt().receive(AdoptionMessage("hello"), now: now).reply)
        var text = String(decoding: try ClusterAdoption.frame(reply).dropFirst(4), as: UTF8.self)
        for part in [d.offer.publicKey, d.offer.nonce, String(d.offer.expiresAt)] { text = text.replacingOccurrences(of: part, with: "") }
        XCTAssertFalse(text.contains(d.code))
        XCTAssertTrue((text + d.code).contains(d.code), "control")
    }

    func testFramesAreBounded() {
        XCTAssertEqual(ClusterAdoption.length(Data([0, 0, 0, 5])), 5)
        for bad in [[0, 0, 0, 0], [0, 0, 64, 1], [255, 255, 255, 255], [0, 0, 5]] as [[UInt8]] { XCTAssertNil(ClusterAdoption.length(Data(bad))) }
        var big = AdoptionMessage("x")
        big.error = String(repeating: "a", count: ClusterAdoption.maximumFrame)
        XCTAssertThrowsError(try ClusterAdoption.frame(big))
        XCTAssertThrowsError(try ClusterAdoption.read(Data("[]".utf8)))
    }

    struct Fixture: Codable {
        struct Case: Codable { var own, peer: String; var local: Bool; var why: String }
        var interfaces: [String: Int]
        var cases: [Case]
        var offer: AdoptionOffer
        var mainKey, context, possession: String
    }

    static func fixture() throws -> Fixture {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: root.appendingPathComponent("Tests/Fixtures/cluster/adoption.json")))
    }

    /// The same cases run in cluster-adoption.test.ts.
    func testOnlyTheSameSubnetIsLocal() throws {
        let f = try Self.fixture()
        let interfaces = f.interfaces.map { ClusterAdoption.Interface(address: ClusterAdoption.address($0.key)!, prefix: $0.value) }
        for c in f.cases { XCTAssertEqual(ClusterAdoption.isLocal(own: c.own, peer: c.peer, interfaces: interfaces), c.local, c.why) }
        XCTAssertTrue(f.cases.contains { $0.local } && f.cases.contains { !$0.local })
    }

    func testBothHostsBindTheSameThings() throws {
        let f = try Self.fixture()
        XCTAssertEqual(ClusterCrypto.hashHex(Data(f.offer.context(mainKey: f.mainKey)).base64EncodedString()), f.context)
        XCTAssertEqual(ClusterCrypto.hashHex(try ClusterAdoption.possession(sid: "c2lk", mainKey: f.mainKey, publicKey: f.offer.publicKey, requestId: "r1")), f.possession)
    }

    /// On a phone, what unlocks a found device is in the same section, also in a cluster.
    func testAFoundDeviceComesWithWhatUnlocksIt() throws {
        let offer = AdoptionOffer(deviceId: "desk-b", name: "desk-b", system: "macOS 27.0", publicKey: "k", nonce: "n", expiresAt: 1)
        func enroll(local: Bool, clustered: Bool, found: Bool = true) throws -> [String: Any]? {
            let section = ClusterDevicesPage.adoptionSection(AdoptionView(local: local, alone: false, allowed: true, clustered: clustered, host: "desk-a", also: [],
                                                                          found: found ? [.init(id: "r1", offer: offer)] : []))
            return try XCTUnwrap(section["fields"] as? [[String: Any]]).first { $0["key"] as? String == "cluster.enroll" }
        }
        XCTAssertEqual(try enroll(local: false, clustered: true)?["readOnly"] as? Bool, true, "locked for a client without a key, as under Who can approve")
        XCTAssertNotNil(try enroll(local: false, clustered: false))
        XCTAssertNil(try enroll(local: false, clustered: false)?["readOnly"], "the first phone starts the cluster")
        XCTAssertNil(try enroll(local: false, clustered: true, found: false), "control: nothing to unlock")
        XCTAssertNil(try enroll(local: true, clustered: true), "control: the host's own window confirms by itself")
    }
}
