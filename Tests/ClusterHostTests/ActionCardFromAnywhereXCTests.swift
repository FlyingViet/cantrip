@testable import CantripCluster
import XCTest
@testable import Cantrip

/// Approving an action card from a paired device (docs/cluster.md, "Action cards"). Every request is a real HTTP
/// request with the pairing token and without this Mac's own key, which is what makes one remote.
@MainActor
final class ActionCardFromAnywhereXCTests: XCTestCase {
    private struct Executor: ActionBrokerExecutor {
        let ran: @Sendable (ActionBrokerCard) -> Void
        func execute(card: ActionBrokerCard, config: ActionBrokerConfig) async throws -> ActionBrokerExecutionReceipt {
            ran(card)
            return ActionBrokerExecutionReceipt(detail: "Done.", reference: nil)
        }
    }

    /// The owner at this Mac. Like the real dialog, asking blocks its thread until `answer`.
    private final class Owner: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: DispatchSemaphore?
        private var reply = false
        private(set) var asked = 0, onMain = false
        func ask() -> Bool {
            let open = DispatchSemaphore(value: 0)
            lock.withLock { waiting = open; asked += 1; onMain = onMain || Thread.isMainThread }
            // On the main thread this would stop every other request, as the bug did; it ends so the test can say so.
            _ = open.wait(timeout: .now() + 8)
            return lock.withLock { waiting = nil; defer { reply = false }; return reply }
        }
        var isAsking: Bool { lock.withLock { waiting != nil } }
        func answer(_ yes: Bool) { lock.withLock { reply = yes; waiting?.signal() } }
    }

    private var c: TestCluster!
    private var server: RemoteControlServer!
    private let owner = Owner(), token = UUID().uuidString
    private var port = 0
    private var ran: [UUID] = []
    private let apple = TestAttestation()
    private var broker: ActionBroker { .shared }

    override func setUp() async throws {
        c = TestCluster()
        try c.configure()
        let adoption = ClusterAdoptionHost.shared, before = (adoption.attest, adoption.notify), prompt = broker.presencePrompt
        adoption.reset()
        adoption.attest.root = apple.root
        adoption.notify = { _, _ in }
        broker.resetForTesting(storageDir: c.dir.appendingPathComponent("broker"), config: ActionBrokerConfig(), executor: Executor { card in
            Task { @MainActor in self.ran.append(card.id) }
        })
        broker.presencePrompt = { [owner] _ in owner.ask() }
        addTeardownBlock { @MainActor in
            (adoption.attest, adoption.notify) = before
            adoption.reset()
            ActionBroker.shared.presencePrompt = prompt
        }
        server = RemoteControlServer(manager: SessionManager())
        server.advertisesLANService = false
        port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        try await wait { self.server.isHTTPListenerReady }
    }

    override func tearDown() async throws {
        owner.answer(false)
        server.stop()
        c.tearDown()
    }

    private func wait(_ seconds: Double = 10, _ done: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < end else { return XCTFail("timed out", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func call(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> (status: Int, json: [String: Any]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:])
    }

    private func propose(_ title: String = "Water the plants") throws -> ActionBrokerCard {
        try broker.propose(ActionBrokerProposal(kind: .reminderCreate, title: nil, payload: ActionBrokerPayload(title: title), expiresInMinutes: nil))
    }

    @discardableResult
    private func approve(_ card: ActionBrokerCard, _ more: [String: Any] = [:]) async throws -> (status: Int, json: [String: Any]) {
        try await call("POST", "actions/\(card.id.uuidString)/approve", ["revision": card.revision, "payloadDigest": card.payloadDigest].merging(more) { $1 })
    }

    private func enroll(_ phone: TestCluster.Phone) async throws {
        let given = try await call("POST", "settings", ["action": "cluster.challenge"]).json["result"] as? [String: Any] ?? [:]
        let host = try XCTUnwrap(given["host"] as? String), nonce = try XCTUnwrap(given["nonce"] as? String)
        let text = try ClusterText.phoneEnroll(host: host, nonce: nonce, id: phone.id, name: "Pat's iPhone", publicKey: phone.publicKey)
        let reply = try await call("POST", "settings", ["action": "cluster.enroll", "attestation": attestation(apple.make(text, nonce: nonce)),
                                                        "approver": ["id": phone.id, "name": "Pat's iPhone", "publicKey": phone.publicKey, "signature": phone.sign(text)]])
        XCTAssertEqual((reply.json["result"] as? [String: Any])?["approves"] as? Bool, true, "\(reply)")
    }

    private func attestation(_ a: PhoneAttestation) -> [String: Any] { ["nonce": a.nonce, "keyId": a.keyId, "object": a.object] }

    private func challenge(_ card: ActionBrokerCard, _ phone: TestCluster.Phone) async throws -> [String: Any] {
        let reply = try await call("POST", "actions/\(card.id.uuidString)/challenge", ["signerId": phone.id])
        XCTAssertEqual(reply.status, 200)
        return reply.json
    }

    /// What the phone sends after Face ID. `card` is the one it showed.
    private func proof(_ card: ActionBrokerCard, by phone: TestCluster.Phone, signedBy: TestCluster.Phone? = nil, host: String? = nil, shown: [String]? = nil, apple: TestAttestation? = nil,
                       _ edit: (inout TestAttestation.Change) -> Void = { _ in }) async throws -> [String: Any] {
        let given = try await challenge(card, phone), nonce = try XCTUnwrap(given["nonce"] as? String)
        let text = try ClusterText.phoneCard(host: host ?? XCTUnwrap(given["host"] as? String), nonce: nonce, card: card.id.uuidString, revision: card.revision,
                                             digest: card.payloadDigest, shown: shown ?? card.shown, signerId: phone.id)
        return ["proof": ["signerId": phone.id, "signature": (signedBy ?? phone).sign(text), "attestation": attestation((apple ?? self.apple).make(text, nonce: nonce, edit))]]
    }

    // MARK: Feedback

    func testARemoteApproveWithoutProofAnswersAtOnceAndNamesTheWaysToApprove() async throws {
        let card = try propose(), started = Date()
        let reply = try await approve(card)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(reply.status, 403)
        XCTAssertEqual(reply.json["code"] as? String, "needs-proof")
        let message = try XCTUnwrap(reply.json["error"] as? String)
        for way in ["iPhone", "Face ID", "Apple Watch", SettingsManifest.displayName] { XCTAssertTrue(message.contains(way), message) }
        XCTAssertEqual(owner.asked, 0, "nothing opens on this Mac unless it was asked for")
        XCTAssertEqual(broker.card(id: card.id)?.state, .pending)
        XCTAssertEqual(ran, [])
    }

    // MARK: No freeze

    func testTheHostAnswersOtherRequestsWhileTheMacConfirmationIsOpen() async throws {
        let card = try propose(), other = try propose("Feed the cat")
        let asked = try await approve(card, ["confirm": "mac"])
        XCTAssertEqual(asked.status, 202, "it doesn't wait for the answer")
        try await wait { self.owner.isAsking }
        XCTAssertFalse(owner.onMain)
        // The main thread answers this one, and says what the card is waiting for.
        let seen = try await call("GET", "actions/\(card.id.uuidString)")
        let shown = try XCTUnwrap(seen.json["action"] as? [String: Any])
        XCTAssertEqual(shown["confirming"] as? Bool, true)
        XCTAssertTrue((shown["confirmation"] as? String ?? "").contains("Waiting for you to confirm on"))
        XCTAssertTrue(owner.isAsking, "it is still open")
        let second = try await approve(other, ["confirm": "mac"])
        XCTAssertEqual(second.status, 409, "one dialog at a time")
        owner.answer(true)
        try await wait { self.broker.card(id: card.id)?.state == .succeeded }
        XCTAssertEqual(owner.asked, 1)
        XCTAssertEqual(ran, [card.id])
    }

    func testNoAnswerOnTheMacIsSaidOnTheCardAndAnEditVoidsTheQuestion() async throws {
        let card = try propose()
        try await approve(card, ["confirm": "mac"])
        try await wait { self.owner.isAsking }
        owner.answer(false)
        try await wait { self.broker.asking == nil }
        let seen = try await call("GET", "actions/\(card.id.uuidString)"), shown = try XCTUnwrap(seen.json["action"] as? [String: Any])
        XCTAssertEqual(shown["confirming"] as? Bool, false)
        XCTAssertTrue((shown["confirmation"] as? String ?? "").contains("nothing ran"))
        try await approve(card, ["confirm": "mac"])
        try await wait { self.owner.isAsking }
        _ = try broker.edit(id: card.id, newPayload: ActionBrokerPayload(title: "Something else"))
        owner.answer(true)
        try await wait { self.broker.asking == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(broker.card(id: card.id)?.state, .pending, "yes was for what the dialog showed")
        XCTAssertEqual(ran, [])
    }

    func testTheMacAsksOnlyAboutWhatItCanShowInFull() async throws {
        func mail(_ body: String) throws -> ActionBrokerCard {
            try broker.propose(ActionBrokerProposal(kind: .mailDraft, title: nil, payload: ActionBrokerPayload(
                to: ["a@example.com"], cc: ["b@example.com"], bcc: ["c@example.com"], subject: "Lunch", body: body), expiresInMinutes: nil))
        }
        let short = try mail("The last line counts.")
        XCTAssertTrue(try XCTUnwrap(ActionBroker.dialogText(short)).hasSuffix("The last line counts."))
        for body in [String(repeating: "x", count: 2_001), "seen" + String(repeating: "\n", count: 60) + "hidden"] {
            let reply = try await approve(try mail(body), ["confirm": "mac"])
            XCTAssertEqual(reply.status, 409, "\(reply.json)")
        }
        XCTAssertEqual(owner.asked, 0)
    }

    // MARK: Phone proof

    func testAnAttestedPhoneApprovesACardFromAnotherNetwork() async throws {
        let phone = TestCluster.Phone(), card = try propose()
        let before = try await challenge(card, phone)
        XCTAssertEqual(before["approves"] as? Bool, false)
        XCTAssertEqual(before["setup"] as? Bool, true)
        XCTAssertNil(before["nonce"])
        try await enroll(phone)
        let reply = try await approve(card, try await proof(card, by: phone))
        XCTAssertEqual(reply.status, 200, "\(reply.json)")
        let done = try XCTUnwrap(broker.card(id: card.id))
        XCTAssertEqual(done.state, .succeeded)
        XCTAssertEqual(done.executor, "Pat's iPhone (Face ID or Touch ID)")
        XCTAssertEqual(owner.asked, 0, "nobody was at this Mac")
        XCTAssertEqual(c.asked, [])
        try await wait { self.ran == [card.id] }
        let audit = try String(contentsOf: broker.auditLogURL, encoding: .utf8)
        XCTAssertTrue(audit.contains("\"actor\":\"phone\""), audit)
    }

    func testATokenAReplayAndAProofForAnotherCardAreRefused() async throws {
        let phone = TestCluster.Phone(), card = try propose(), other = try propose("Feed the cat")
        try await enroll(phone)
        func refused(_ card: ActionBrokerCard, _ body: [String: Any], _ why: String, line: UInt = #line) async throws {
            let reply = try await approve(card, body)
            XCTAssertEqual(reply.status, 403, why, line: line)
            XCTAssertFalse((reply.json["error"] as? String ?? "operation").contains("operation"), "it says why: \(reply.json)", line: line)
            XCTAssertEqual(broker.card(id: card.id)?.state, .pending, why, line: line)
        }
        try await refused(card, [:], "a token alone")
        try await refused(card, ["approvalNonce": card.approvalNonce, "gesture": "phone"], "a token and the card's own nonce")
        try await refused(other, try await proof(card, by: phone), "a proof for another card")
        var earlier = card
        earlier.revision += 1
        try await refused(card, try await proof(earlier, by: phone), "a proof for another revision")
        try await refused(card, try await proof(card, by: phone, host: ClusterCrypto.generateDeviceKey().publicKey), "a proof for another Mac")
        try await refused(card, try await proof(card, by: phone, shown: ["Water the plants"]), "a card that said something else on the phone")
        try await refused(card, try await proof(card, by: phone, signedBy: TestCluster.Phone()), "another key's signature")
        try await refused(card, try await proof(card, by: phone, apple: TestAttestation()), "not certified by Apple")
        try await refused(card, try await proof(card, by: phone) { $0.category = 3 }, "a developer's build")
        var bare = try await proof(card, by: phone)
        bare["proof"] = (bare["proof"] as! [String: Any]).filter { $0.key != "attestation" }
        try await refused(card, bare, "a signature without Apple's statement")

        let good = try await proof(card, by: phone)
        let approved = try await approve(card, good)
        XCTAssertEqual(approved.status, 200, "control: \(approved.json)")
        // The same proof again: on the finished card, and with its challenge on an open one.
        let again = try await approve(card, good)
        XCTAssertNotEqual(again.status, 200)
        try await refused(other, good, "a replayed challenge")
        let spent = try await proof(other, by: phone), broken = ["proof": (spent["proof"] as! [String: Any]).merging(["signature": "AA=="]) { $1 }]
        try await refused(other, broken, "a broken signature")
        try await refused(other, spent, "the challenge was spent by the failed try")
        try await wait { self.ran == [card.id] }
        XCTAssertEqual(owner.asked, 0)
    }

    func testOnlyACurrentApproverCounts() async throws {
        let phone = TestCluster.Phone(), card = try propose()
        try await enroll(phone)
        let ready = try await proof(card, by: phone)
        // A key put in the list without the founding device's signature.
        let stranger = TestCluster.Phone()
        let refusedStranger = try await challenge(card, stranger)
        XCTAssertEqual(refusedStranger["approves"] as? Bool, false)
        let revoke = try XCTUnwrap(c.fields()["cluster.revoke.\(phone.id)"]?["signed"] as? [String: Any])
        _ = try await c.post(["action": "cluster.revoke.\(phone.id)", "approval": try TestCluster.approval(revoke, by: phone)])
        let reply = try await approve(card, ready)
        XCTAssertEqual(reply.status, 403)
        XCTAssertTrue((reply.json["error"] as? String ?? "").contains("may not approve"), "\(reply.json)")
        let after = try await challenge(card, phone)
        XCTAssertEqual(after["approves"] as? Bool, false)
        XCTAssertEqual(ran, [])
    }

    /// The other Mac of a cluster knows the phone from the main one, and forgets it when it is stopped.
    func testAMemberMacAcceptsThePhoneItsMainDeviceLetIn() async throws {
        let phone = TestCluster.Phone(), card = try propose()
        try await enroll(phone)
        let member = try await c.join("desk-b")
        await member.agent.beat()
        XCTAssertEqual(member.agent.membership?.approvers?.map(\.id), [phone.id])
        let main = (ClusterSettings.host, ClusterSettings.member)
        (ClusterSettings.host, ClusterSettings.member) = (member.host, member.agent)
        let given = try await challenge(card, phone)
        XCTAssertEqual(given["host"] as? String, try member.host.deviceKey().publicKey)
        let stranger = try await challenge(card, TestCluster.Phone())
        XCTAssertNil(stranger["setup"], "a member can't set one up")
        let reply = try await approve(card, try await proof(card, by: phone))
        XCTAssertEqual(reply.status, 200, "\(reply.json)")
        (ClusterSettings.host, ClusterSettings.member) = main
        let revoke = try XCTUnwrap(c.fields()["cluster.revoke.\(phone.id)"]?["signed"] as? [String: Any])
        _ = try await c.post(["action": "cluster.revoke.\(phone.id)", "approval": try TestCluster.approval(revoke, by: phone)])
        await member.agent.beat()
        XCTAssertEqual(member.agent.membership?.approvers, [])
        // A coordinator can't add one: only the founding device's signature counts.
        member.tamper = { reply in
            reply["approvers"] = [["id": phone.id, "name": "x", "publicKey": phone.publicKey, "nonce": "n", "signerId": "x", "signature": phone.sign("x")]]
        }
        await member.agent.beat()
        XCTAssertEqual(member.agent.membership?.approvers, [])
    }
}
