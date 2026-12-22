@testable import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// The owner's iPhone on another network (design section 10.2, "Approving from anywhere"). Every request goes
/// through the paired client's settings route as one that did not come from this Mac.
extension ClusterAdoptionHostXCTests {
    /// Trusts attestations made under a test root, and returns their maker.
    func phones() -> TestAttestation {
        let apple = TestAttestation()
        adoption.attest.root = apple.root
        return apple
    }

    func result(_ json: [String: Any]) async throws -> [String: Any] { try await c.post(json)["result"] as? [String: Any] ?? [:] }

    func challenge() async throws -> (host: String, nonce: String) {
        let r = try await result(["action": "cluster.challenge"])
        return (try XCTUnwrap(r["host"] as? String), try XCTUnwrap(r["nonce"] as? String))
    }

    func json(_ a: PhoneAttestation) -> [String: Any] { ["nonce": a.nonce, "keyId": a.keyId, "object": a.object] }

    /// *Use This Device to Approve*, as the app sends it.
    @discardableResult
    func enroll(_ phone: TestCluster.Phone, _ apple: TestAttestation, name: String = "Phone", signedBy: TestCluster.Phone? = nil, _ edit: (inout TestAttestation.Change) -> Void = { _ in }) async throws -> [String: Any] {
        let (host, nonce) = try await challenge()
        let text = try ClusterText.phoneEnroll(host: host, nonce: nonce, id: phone.id, name: name, publicKey: phone.publicKey)
        return try await result(["action": "cluster.enroll", "attestation": json(apple.make(text, nonce: nonce, edit)),
                                 "approver": ["id": phone.id, "name": name, "publicKey": phone.publicKey, "signature": (signedBy ?? phone).sign(text)]])
    }

    /// *Get This Device Adopted* on the phone: the answer, and what the phone reads in it.
    func askForCode(_ apple: TestAttestation, _ edit: (inout TestAttestation.Change) -> Void = { _ in }) async throws -> (answer: [String: Any], code: String) {
        let key = P256.KeyAgreement.PrivateKey(), (host, nonce) = try await challenge()
        let shown = key.publicKey.x963Representation.base64EncodedString()
        let text = try ClusterText.phoneCode(host: host, nonce: nonce, name: "Phone", key: shown)
        let r = try await result(["action": "cluster.adoptable.code", "name": "Phone", "key": shown, "attestation": json(apple.make(text, nonce: nonce, edit))])
        let sealed = try XCTUnwrap(r["sealed"] as? [String: Any])
        return (r, try XCTUnwrap(try TestCluster.Phone.open(sealed, text: text, key: key, host: host)).code)
    }

    var approvers: [String] { c.host.withKernel { $0.approvers().map(\.id) } ?? [] }

    // MARK: Done when 1

    /// Nobody is at this Mac: no Touch ID here, and every step comes from the phone.
    func testAPhoneOnAnotherNetworkIsSetUpAdoptsAndApprovesAJoin() async throws {
        let apple = phones(), phone = TestCluster.Phone(), new = try await newDevice()
        c.confirms = false
        let set = try await enroll(phone, apple)
        XCTAssertEqual(set["approves"] as? Bool, true)
        XCTAssertEqual(approvers, [phone.id])
        XCTAssertEqual(noticed.count, 1, "the owner hears about it on this Mac")

        _ = try await result(["action": "cluster.find"])
        let field = try XCTUnwrap(c.fields().first { $0.key.hasPrefix("cluster.adopt.") }?.value)
        let adopt = try TestCluster.approval(field["signed"] as! [String: Any], by: phone, code: new.screen.code)
        _ = try await result(["action": field["key"]!, "approval": adopt])
        try await wait { new.member.agent.membership != nil }

        let join = try await c.request("desk-c")
        let asks = try XCTUnwrap(c.fields()[join.action]?["signed"] as? [String: Any])
        _ = try await result(["action": join.action, "approval": try TestCluster.approval(asks, by: phone, code: join.code)])
        let state = try await join.member.agent.pollJoin()
        XCTAssertEqual(state, "admitted")
        XCTAssertEqual(Set(members), ["desk-a", "desk-b", "desk-c"])
        XCTAssertEqual(c.asked, [], "nothing was confirmed on this Mac")
    }

    /// Without the proof the phone waits for the owner here, and a failed proof isn't treated as none.
    func testOnlyAPhoneThatProvesItselfSkipsTheMainDevice() async throws {
        let apple = phones(), phone = TestCluster.Phone()
        await refused(403, "Apple didn't confirm") { try await enroll(phone, TestAttestation()) }
        await refused(403, "Apple didn't confirm") { try await enroll(phone, apple) { $0.category = 3 } }
        await refused(403, "Update iOS") { try await enroll(phone, apple) { $0.category = nil } }
        await refused(403, "does not verify") { try await enroll(phone, apple, signedBy: TestCluster.Phone()) }
        XCTAssertFalse(c.host.hasCluster, "nothing was founded")
        // The same proof again, and one made for another device.
        let (host, nonce) = try await challenge(), text = try ClusterText.phoneEnroll(host: host, nonce: nonce, id: phone.id, name: "Phone", publicKey: phone.publicKey)
        let who = ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey, "signature": phone.sign(text)]
        await refused(403, "Apple didn't confirm") { _ = try await result(["action": "cluster.enroll", "approver": who, "attestation": json(TestAttestation().make(text, nonce: nonce))]) }
        await refused(403, "too long") { _ = try await result(["action": "cluster.enroll", "approver": who, "attestation": json(apple.make(text, nonce: nonce))]) }
        let (_, second) = try await challenge(), other = try ClusterText.phoneEnroll(host: ClusterCrypto.generateDeviceKey().publicKey, nonce: second, id: phone.id, name: "Phone", publicKey: phone.publicKey)
        await refused(403, "Apple didn't confirm") { _ = try await result(["action": "cluster.enroll", "approver": who, "attestation": json(apple.make(other, nonce: second))]) }
        XCTAssertFalse(c.host.hasCluster)

        _ = try await result(["action": "cluster.enroll", "approver": ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey]])
        XCTAssertEqual(approvers, [])
        XCTAssertTrue((c.fields()["cluster.waiting.\(phone.id)"]?["value"] as? String ?? "").hasPrefix("Unverified"))
        await refused(403, "Confirm this once") { _ = try await result(["action": "cluster.trust.\(phone.id)"]) }
        // Control: the same phone with its proof.
        try await enroll(phone, apple)
        XCTAssertEqual(approvers, [phone.id])
    }

    /// The door closes for good with the first one, and isn't open once there are two devices.
    func testOnlyTheFirstPhoneEverSkipsTheMainDevice() async throws {
        let apple = phones(), phone = TestCluster.Phone(), second = TestCluster.Phone()
        try await enroll(phone, apple)
        let waits = try await enroll(second, apple, name: "Second")
        XCTAssertNil(waits["approves"])
        XCTAssertEqual(approvers, [phone.id])
        let asked = try XCTUnwrap(c.fields()["cluster.waiting.\(second.id)"]?["value"] as? String)
        XCTAssertTrue(asked.hasPrefix("Asks to approve"), asked)
        // Its ID is on that page; a client without the proof can't put its own key in its place.
        let thief = TestCluster.Phone()
        await refused(409, "already waiting") { _ = try await result(["action": "cluster.enroll", "approver": ["id": second.id, "name": "Second", "publicKey": thief.publicKey]]) }
        _ = try await result(["action": "cluster.enroll", "approver": ["id": second.id, "name": "Second", "publicKey": second.publicKey]])
        XCTAssertEqual(c.fields()["cluster.waiting.\(second.id)"]?["value"] as? String, asked, "the same key keeps what it proved")
        // Stopping the first one doesn't make the next one the first.
        let revoke = try XCTUnwrap(c.fields()["cluster.revoke.\(phone.id)"]?["signed"] as? [String: Any])
        _ = try await result(["action": "cluster.revoke.\(phone.id)", "approval": try TestCluster.approval(revoke, by: phone)])
        let third = try await enroll(TestCluster.Phone(), apple, name: "Third")
        XCTAssertNil(third["approves"])
        XCTAssertEqual(approvers, [])
        // The owner still can, here.
        _ = try await c.post(["action": "cluster.trust.\(second.id)"], local: true)
        XCTAssertEqual(approvers, [second.id])
        XCTAssertTrue(c.asked.last?.contains(ClusterCrypto.fingerprint(second.publicKey)) == true, "Touch ID names the key")
        XCTAssertFalse(c.asked.last?.contains("unverified") == true)
        _ = try await result(["action": "cluster.enroll", "approver": ["id": thief.id, "name": "Other", "publicKey": thief.publicKey]])
        _ = try await c.post(["action": "cluster.trust.\(thief.id)"], local: true)
        XCTAssertTrue(c.asked.last?.contains("the unverified device Other") == true, "and says what isn't proven")
    }

    func testAPhoneAskingAClusterOfTwoWaitsForTheMainDevice() async throws {
        _ = try await c.join("desk-b")
        let r = try await enroll(TestCluster.Phone(), phones())
        XCTAssertNil(r["approves"])
        XCTAssertEqual(approvers, [])
    }

    // MARK: Done when 2

    func testAPhoneGetsTheCodeAwayFromTheScreen() async throws {
        let apple = phones(), screen = AdoptionScreen.shared
        addTeardownBlock { @MainActor in screen.close() }
        c.confirms = false
        let field = try XCTUnwrap(c.fields()["cluster.adoptable.code"])
        XCTAssertEqual(field["readOnly"] as? Bool, true, "locked for a client that can't prove itself")
        await refused(403, "Use Cantrip on your iPhone") { _ = try await result(["action": "cluster.adoptable.code", "name": "Phone", "key": TestCluster.Phone().publicKey]) }
        await refused(403, "Apple didn't confirm") { _ = try await askForCode(TestAttestation()) }
        await refused(403, "Apple didn't confirm") { _ = try await askForCode(apple) { $0.system = "macosx" } }
        XCTAssertEqual(screen.state, .off, "nothing opened")

        let (_, code) = try await askForCode(apple)
        XCTAssertEqual(code, screen.code)
        XCTAssertEqual(code.count, 6)
        XCTAssertEqual(c.asked, [], "Face ID on the phone was the confirmation")
        XCTAssertFalse(screen.confirmedHere, "this Mac's own window still asks before it shows the code")
        XCTAssertEqual(noticed.map(\.0), ["Code sent to Phone"])
        let state = try XCTUnwrap(c.fields()["cluster.adoptable.state"]?["value"] as? String)
        XCTAssertTrue(state.hasPrefix("Ready to adopt · code sent to Phone"), state)
        await refused(409, "Stop that first") { try await enroll(TestCluster.Phone(), apple) }
        await refused(403, "Not confirmed") { try await screen.open() }
        XCTAssertFalse(screen.confirmedHere)
        // Not in a device that is part of a cluster, or whose owner turned this off.
        screen.close()
        try ClusterAdoptable(folder: c.host.folder).set(false)
        XCTAssertNil(c.fields()["cluster.adoptable.code"])
        await refused(409, "turned off") { _ = try await askForCode(apple) }
    }

    /// Everything an agent can read while the phone has the code: the log, the settings of this Mac and of a
    /// paired client, the sealed answer, the notices, and a picture of the screen.
    func testTheCodeNeverReachesTheLogAnAgentOrACapture() async throws {
        let apple = phones(), screen = AdoptionScreen.shared
        addTeardownBlock { @MainActor in screen.close() }
        let logged = (try? Data(contentsOf: Log.fileURL).count) ?? 0
        let (answer, code) = try await askForCode(apple)
        func holds(_ text: String) -> Bool { text.range(of: "(?<![0-9])\(code)(?![0-9])", options: .regularExpression) != nil }
        XCTAssertTrue(holds("the code is \(code)."), "control: this is how it would be noticed")
        try await wait { ((try? Data(contentsOf: Log.fileURL)) ?? Data()).dropFirst(logged).range(of: Data("sent the adoption code to Phone".utf8)) != nil }
        let log = String(decoding: try Data(contentsOf: Log.fileURL).dropFirst(logged), as: UTF8.self)
        XCTAssertFalse(holds(log.replacingOccurrences(of: "\\[[0-9:.]+\\]", with: "", options: .regularExpression)))
        for local in [true, false] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: SettingsManifest.manifest(local: local)), as: UTF8.self)
            XCTAssertTrue(text.contains("Ready to adopt"), "control: the page does say what is going on")
            XCTAssertFalse(holds(text))
        }
        XCTAssertFalse(holds("\(answer)"))
        XCTAssertFalse(holds("\(noticed)"))
        // The phone's request opens no window here; the one that can show the code is left out of every capture.
        XCTAssertFalse(NSApp?.windows.contains { $0.title == AdoptionWindow.title && $0.isVisible } ?? false)
        XCTAssertTrue(ScreenCapture.isNeverCaptured(title: AdoptionWindow.title, bundleID: Bundle.main.bundleIdentifier))
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Cantrip/Cluster/AdoptionScreen.swift")
        XCTAssertTrue(try String(contentsOf: source, encoding: .utf8).contains("w.sharingType = .none"), "also out of older capture methods")
    }

    func testAnOfferStopsFromAnywhereAndByItself() async throws {
        let apple = phones(), screen = AdoptionScreen.shared
        var at = ClusterSettings.now()
        screen.now = { at }
        addTeardownBlock { @MainActor in
            screen.close()
            screen.now = { ClusterSettings.now() }
        }
        let quiet = ClusterSettings.stamp()
        XCTAssertNil(c.fields()["cluster.adoptable.stop"])
        _ = try await askForCode(apple)
        XCTAssertNotEqual(ClusterSettings.stamp(), quiet, "an open page reloads")
        XCTAssertNotNil(c.fields()["cluster.adoptable.stop"])
        _ = try await result(["action": "cluster.adoptable.stop"])
        XCTAssertEqual(screen.state, .off)
        XCTAssertNil(screen.publicKey, "it no longer answers")
        XCTAssertEqual(ClusterSettings.stamp(), quiet)

        _ = try await askForCode(apple)
        at += AdoptionScreen.offersFor - 1
        screen.tick()
        XCTAssertEqual(screen.state, .ready, "control: not a moment earlier")
        _ = try await askForCode(apple) // Asking again starts the 15 minutes over.
        at += AdoptionScreen.offersFor - 1
        screen.tick()
        XCTAssertEqual(screen.state, .ready)
        at += 1
        screen.tick()
        XCTAssertEqual(screen.state, .off)
        XCTAssertNil(c.fields()["cluster.adoptable.state"])
    }
}
