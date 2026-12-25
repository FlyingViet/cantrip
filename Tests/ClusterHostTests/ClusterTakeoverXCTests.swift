@testable import CantripCluster
import XCTest
@testable import Cantrip

/// Phase 3 item 8 on the Mac host: the owner's phone, or the owner at the standby, lets it take over. Mirrors cluster-takeover.test.ts.
@MainActor
final class ClusterTakeoverXCTests: XCTestCase {
    private var c: TestCluster!
    override func setUp() async throws { c = TestCluster(); try c.configure() }
    override func tearDown() async throws { c.tearDown() }

    private func code(_ body: () throws -> Any) -> String {
        do { _ = try body(); return "taken" } catch { return (error as? ClusterError)?.code ?? "\(error)" }
    }
    private func status(_ action: String, local: Bool = true) async -> Int {
        do { _ = try await c.post(["action": action], local: local); return 200 } catch { return (error as? SettingsManifestError)?.status ?? 0 }
    }
    private func signIn(_ app: ClientApp, _ host: ClusterHost) throws -> [String: Any] {
        try host.clients.session(try app.session(try host.clients.challenge()))
    }

    /// desk-b can keep a copy and has one, as it is now.
    private func standby(_ b: TestCluster.Member) async throws {
        b.capabilities.append(StandbyFeed.capability)
        b.agent.probeSoon()
        await b.agent.beat()
        let chosen = await status("cluster.standby.desk-b")
        XCTAssertEqual(chosen, 200)
        await b.agent.beat()
        try copy(to: b)
    }
    private func copy(to b: TestCluster.Member) throws {
        let body = try XCTUnwrap(c.host.withKernel { k in try k.setLogging(true); return try k.copy(after: nil) } ?? nil)
        try ClusterKernel(path: b.host.folder.appendingPathComponent("standby.sqlite").path).apply(body)
    }
    private func lose(_ b: TestCluster.Member) async {
        b.cut = true
        for _ in 0..<2 { await b.agent.beat() }
    }
    private func signed(_ json: Any?, by phone: TestCluster.Phone, _ change: (inout Promotion) -> Void = { _ in }) throws -> [String: Any] {
        var body = try XCTUnwrap(json as? [String: Any])
        body["signature"] = ""
        var p = try JSONDecoder().decode(Promotion.self, from: JSONSerialization.data(withJSONObject: body))
        change(&p)
        p.signature = phone.sign(try ClusterText.promotion(p))
        return ["promotion": ClusterTakeover.json(p)]
    }

    func testAPhoneLetsTheStandbyTakeOverOnlyWhileTheMainDeviceIsGone() async throws {
        let b = try await c.join(), phone = try await c.enroll(), app = ClientApp(), takeover = b.host.clients.takeover
        _ = try await c.host.clients.enroll(try app.enrolment(try c.host.clients.challenge()), token: "token-a")
        // Another paired phone, with alerts, that only the owner's phone knows to be removed.
        let lost = ClientApp(name: "Lost")
        _ = try await c.host.clients.enroll(try lost.enrolment(try c.host.clients.challenge()), token: "token-a")
        try c.host.withKernel { try $0.setClientPush(lost.id, ClientPush(installationID: "I", serverID: "S", deviceToken: "ab", environment: "production", topic: "t", mark: "0123456789abcdef", inputNeeded: true)) }
        try await standby(b)
        let main = try signIn(app, c.host), knows = try XCTUnwrap(main["knows"] as? [String: Any])
        XCTAssertEqual(knows["keys"] as? [String: String], ["desk-a": try c.host.deviceKey().publicKey, "desk-b": try b.host.deviceKey().publicKey])
        XCTAssertEqual(knows["epoch"] as? Int, c.host.withKernel { $0.epoch })
        let calm = try signIn(app, b.host)
        XCTAssertNil(calm["takeover"])
        XCTAssertNil(calm["knows"])
        XCTAssertEqual(code { try takeover.ask(["signerId": phone.id]) }, "reachable")
        XCTAssertEqual(code { try self.c.host.clients.takeover.ask(["signerId": phone.id]) }, "coordinates")

        b.cut = true
        await b.agent.beat()
        XCTAssertNil(takeover.offer(), "one lost answer is no reason")
        await b.agent.beat()
        let offered = try signIn(app, b.host)
        XCTAssertEqual(offered["takeover"] as? [String: String], ["from": "desk-a", "fromName": "Desk A"])
        // An app that knew only desk-a believes it by this.
        let proof = try JSONDecoder().decode([GrantProof].self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(offered["proof"])))
        let believed = ClusterSuccession.mayCoordinate(proof, clusterId: try XCTUnwrap(b.agent.membership?.clusterId), trusted: ["desk-a": try c.host.deviceKey().publicKey], revoked: [])
        XCTAssertEqual(believed["desk-b"], try b.host.deviceKey().publicKey)
        XCTAssertEqual(code { try takeover.ask(["signerId": TestCluster.Phone().id]) }, "bad-approver")

        let asked = try takeover.ask(["signerId": phone.id]), p = asked["promotion"] as? [String: Any]
        XCTAssertEqual([asked["name"] as? String, asked["fromName"] as? String], ["desk-b", "Desk A"])
        XCTAssertNil(p?["signature"])
        let good = try signed(p, by: phone)
        var altered = try XCTUnwrap(good["promotion"] as? [String: Any])
        altered["membershipEpoch"] = try XCTUnwrap(altered["membershipEpoch"] as? Int) + 1
        for (why, body, expected) in [
            ("unsigned", ["promotion": p as Any], "bad-request"), ("another phone", try signed(p, by: TestCluster.Phone()), "bad-signature"), ("changed", ["promotion": altered], "bad-signature"),
            ("another device", try signed(p, by: phone) { $0.deviceId = "desk-c" }, "mismatch"), ("late", try signed(p, by: phone) { $0.expiresAt = takeover.now() - 1 }, "expired"),
            ("older", try signed(p, by: phone) { $0.fromEpoch = 0; $0.toEpoch = 1 }, "stale-promotion"), ("its own word", try signed(p, by: phone) { $0.signerId = "desk-b" }, "bad-approver"),
        ] as [(String, [String: Any], String)] {
            XCTAssertEqual(code { try takeover.approve(body) }, expected, why)
        }
        XCTAssertFalse(b.host.hasCluster)
        XCTAssertEqual(b.agent.membership?.coordinatorId, "desk-a")

        // It brings a removal along that the standby has not heard of.
        let done = try takeover.approve(try signed(p, by: phone) { $0.revoked.append(RevokedKey(deviceId: "desk-x", publicKey: "gone")); $0.revoked.append(RevokedKey(deviceId: lost.id, publicKey: lost.publicKey)); $0.membershipEpoch += 5 })
        XCTAssertEqual(done["message"] as? String, "desk-b coordinates now. Desk A joins again as the standby when it is back.")
        XCTAssertNil(b.agent.membership)
        let (leader, epoch, next, gone) = try XCTUnwrap(b.host.withKernel { ($0.coordinatorId, $0.coordinatorEpoch, $0.standbyId, $0.isKeyRevoked("gone")) })
        XCTAssertEqual([leader, next], ["desk-b", "desk-a"])
        XCTAssertEqual(epoch, 2)
        XCTAssertTrue(gone)
        XCTAssertEqual(b.host.withKernel { $0.clientPush().count }, 0, "a removed phone hears nothing any more")
        XCTAssertNotNil(b.host.withKernel { $0.clients().first { $0.id == lost.id }?.revokedAt } ?? nil)
        let after = try signIn(app, b.host)
        XCTAssertEqual([after["leads"] as? Bool, after["takeover"] == nil], [true, true])
        XCTAssertTrue(b.host.clients.mayAlert(app.id))
        XCTAssertEqual(code { try takeover.approve(good) }, "coordinates")
    }

    /// A standby that takes over ends its long wait. Counted as heard until that wait runs out, it wouldn't be asked
    /// whether it did.
    func testAStandbyThatHangsUpIsNoLongerHeard() async throws {
        final class Said: @unchecked Sendable { var gone: (() -> Void)?, replies: [ClusterHost.Reply] = [] }
        let b = try await c.join(), said = Said(), feed = StandbyFeed(), host = c.host
        try await standby(b)
        feed.waitSeconds = 600
        defer { said.gone?() }
        // It has all there is, so the answer waits for a change.
        let (id, now) = ("desk-b", ClusterSettings.now()), head = try XCTUnwrap(host.withKernel { $0.logHead } ?? nil)
        let body = try JSONSerialization.data(withJSONObject: ["nonce": "n", "log": head.log, "seq": head.seq, "tabs": TabShips.digest(TabShips.manifest(host))] as [String: Any])
        let text = try ClusterText.requestAuth(deviceId: id, method: "POST", path: StandbyFeed.route, timestamp: now, nonce: "once", bodyHash: ClusterCrypto.hashHex(String(decoding: body, as: UTF8.self)))
        XCTAssertFalse(feed.isHeard)
        feed.handle(host, method: "POST", path: StandbyFeed.route,
                    headers: ["x-cantrip-device": id, "x-cantrip-ts": String(now), "x-cantrip-nonce": "once", "x-cantrip-signature": try b.host.sign(text)], body: body, now: now,
                    onGone: { said.gone = $0 }, reply: { said.replies.append($0) })
        XCTAssertEqual(said.replies.map(\.status), [], "it waits")
        XCTAssertTrue(feed.isHeard)
        try XCTUnwrap(said.gone)()
        XCTAssertFalse(feed.isHeard)
        XCTAssertEqual(said.replies.count, 1)
    }

    func testADeviceWithoutACopyOffersNothing() async throws {
        let b = try await c.join(), phone = try await c.enroll()
        await lose(b)
        XCTAssertTrue(b.agent.isLost)
        XCTAssertNil(b.host.clients.takeover.offer())
        XCTAssertEqual(code { try b.host.clients.takeover.ask(["signerId": phone.id]) }, "no-copy")
        b.cut = false
        await b.agent.beat()
        XCTAssertFalse(b.agent.isLost)
    }

    func testTheOwnerChoosesTheStandbyAndTakesOverInSettings() async throws {
        let b = try await c.join()
        func chosen() -> String? { c.host.withKernel { $0.standbyId } ?? nil }
        func row() -> String? { c.fields(local: true)["cluster.succession"]?["value"] as? String }
        XCTAssertEqual(row(), "The cluster waits for it. Make another device the standby, on its page here")
        XCTAssertNil(c.fields(local: true)["cluster.standby.desk-b"])
        var got = await status("cluster.standby.desk-b")
        XCTAssertEqual(got, 409, "its version can't")
        b.capabilities.append(StandbyFeed.capability)
        b.agent.probeSoon()
        await b.agent.beat()
        XCTAssertNotNil(c.fields()["cluster.standby.desk-b"]?["readOnlyReason"])
        got = await status("cluster.standby.desk-b", local: false)
        XCTAssertEqual(got, 403)
        c.confirms = false
        got = await status("cluster.standby.desk-b")
        XCTAssertEqual(got, 403)
        XCTAssertNil(chosen())
        c.confirms = true
        try await standby(b)
        XCTAssertEqual(chosen(), "desk-b")
        XCTAssertTrue(row()?.hasPrefix("desk-b ") == true, row() ?? "none")
        got = await status("cluster.standbyOff", local: false)
        XCTAssertEqual(got, 403)
        got = await status("cluster.standbyOff")
        XCTAssertEqual(got, 200)
        XCTAssertNil(chosen())
        got = await status("cluster.standby.desk-b")
        XCTAssertEqual(got, 200)
        await b.agent.beat()
        try copy(to: b)

        // The window of desk-b.
        (ClusterSettings.host, ClusterSettings.member) = (b.host, b.agent)
        XCTAssertNil(c.fields(local: true)["cluster.takeOver"])
        got = await status("cluster.takeOver")
        XCTAssertEqual(got, 409, "desk-a answers")
        await lose(b)
        let button = try XCTUnwrap(c.fields(local: true)["cluster.takeOver"]), signed = button["signed"] as? [String: Any]
        XCTAssertEqual(button["label"] as? String, "Take Over From Desk A…")
        XCTAssertEqual([signed?["kind"] as? String, signed?["name"] as? String], ["takeOver", "Desk A"])
        XCTAssertEqual(c.fields()["cluster.takeOver"]?["type"] as? String, "info")
        got = await status("cluster.takeOver", local: false)
        XCTAssertEqual(got, 403)
        c.confirms = false
        got = await status("cluster.takeOver")
        XCTAssertEqual(got, 403)
        XCTAssertFalse(b.host.hasCluster)
        c.confirms = true
        got = await status("cluster.takeOver")
        XCTAssertEqual(got, 200)
        XCTAssertEqual(b.host.withKernel { "\($0.coordinatorId ?? "") \($0.coordinatorEpoch)" }, "desk-b 2")
        XCTAssertEqual(c.asked.last, "take over from Desk A")
    }

    /// A voter that names another one would put that one on the list twice.
    func testAVoterSpeaksForItselfOnly() throws {
        let k = try ClusterKernel(path: ":memory:"), key = ClusterCrypto.generateDeviceKey()
        try k.found(clusterName: "t", id: "desk-a", name: "desk-a", publicKey: key.publicKey, capabilities: [], now: 1)
        try k.setMeta("voters.want", #"["desk-a","desk-b","witness"]"#)
        func said(_ id: String) -> [String: Any] { ["node": ["id": id, "address": "192.0.2.1:7788", "cert": ""], "generation": 0, "ready": false] }
        XCTAssertNil(ClusterVoting().heard("witness", said("witness"), k))
        XCTAssertEqual(ClusterVoting().heard("witness", said("desk-b"), k)?["offer"] as? Bool, true, "asked again")
    }
}
