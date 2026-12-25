@testable import CantripCluster
import Foundation
import XCTest

/// Phase 3: a standby becomes the coordinator only as an owner signed it, and other devices follow only that one.
final class ClusterStandbyXCTests: XCTestCase {
    private func key(_ n: UInt8) -> DeviceKeyPair { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: n, count: 32)) }
    private func signer(_ n: UInt8) -> (String) throws -> String { { ClusterCrypto.sign($0, secretKey: self.key(n).secretKey) } }

    private struct Made: Decodable {
        var promotion: Promotion, claim: LeaderClaim, now: Int64, digest: String
    }

    /// Tests/Fixtures/cluster/standby.json: a copy, the promotion the TypeScript kernel took, and what it had then.
    private func fixture() throws -> (Made, ClusterKernel) {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        let data = try Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/standby.json"))
        let k = try ClusterKernel(path: ":memory:")
        try k.apply(try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["copy"] as? [String: Any]))
        return (try JSONDecoder().decode(Made.self, from: data), k)
    }

    private var me: (id: String, publicKey: String) { ("desk-b", key(2).publicKey) }

    func testBothHostsEndWithTheSameRowsAfterAPromotion() throws {
        let (made, k) = try fixture()
        try k.promote(made.promotion, me: me, now: made.now, sign: signer(2))
        XCTAssertEqual(try k.leaderClaim(nonce: "q", sign: signer(2)), made.claim, "the same proof, to the signature")
        XCTAssertEqual(k.standbyId, "desk-a")
        XCTAssertEqual(k.device("desk-c")?.state, .removed, "the removal the copy had missed")
        XCTAssertNil(k.copied)
        XCTAssertEqual(k.deposedId, "desk-a")
        XCTAssertThrowsError(try k.apply(["log": "late", "seq": 1, "tables": [String: Any]()]), "a late answer of the old one") { XCTAssertEqual(($0 as? ClusterError)?.code, "not-a-copy") }
        XCTAssertEqual(k.coordinatorId, "desk-b")
        try k.db.exec("DELETE FROM meta WHERE key IN ('chain', 'since')") // JSON: compared above.
        XCTAssertEqual(try k.contentDigest(), made.digest)
    }

    /// Tests/Fixtures/cluster/grants.json: what the Windows app, the iPhone app and both hosts must make of the same grants.
    func testBelievesExactlyTheSharedGrants() throws {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        let f = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/grants.json"))) as? [String: Any])
        let cases = try XCTUnwrap(f["cases"] as? [[String: Any]]), device = try XCTUnwrap(f["device"] as? String)
        XCTAssertEqual(cases.count, 15)
        for c in cases {
            let chain = (try? JSONDecoder().decode([GrantProof].self, from: JSONSerialization.data(withJSONObject: c["proof"]!))) ?? []
            let may = ClusterSuccession.mayCoordinate(chain, clusterId: f["clusterId"] as! String, trusted: c["trusted"] as! [String: String], revoked: Set(c["revoked"] as! [String]), since: c["since"] as! Int)
            XCTAssertEqual(may[device] != nil, c["may"] as? Bool, "\(c["why"] ?? "")")
        }
        let p = try JSONDecoder().decode(Promotion.self, from: JSONSerialization.data(withJSONObject: f["promotion"]!))
        XCTAssertEqual(try ClusterText.promotion(p), f["promotionText"] as? String)
        var merged = p
        merged.revoked = [RevokedKey(deviceId: p.revoked[1].deviceId, publicKey: "\(p.revoked[1].publicKey),\(p.revoked[0].deviceId)|\(p.revoked[0].publicKey)")]
        XCTAssertThrowsError(try ClusterText.promotion(merged), "two removals made one would sign the same")
    }

    func testADeviceFollowsOnlyWhomAnOwnerLetCoordinate() throws {
        let (made, k) = try fixture()
        func said(_ c: LeaderClaim, rank: CoordinatorRank = .init(epoch: 1, holder: "desk-a"), nonce: String = "q", revoked: Set<String> = []) -> String? {
            ClusterSuccession.refusal(c, clusterId: "cluster-1", nonce: nonce, rank: rank, trusted: ["desk-a": key(1).publicKey], revoked: revoked)
        }
        func resign(_ c: LeaderClaim, _ n: UInt8) throws -> LeaderClaim { var c = c; c.signature = try signer(n)(ClusterText.leader(c)); return c }
        XCTAssertNil(said(made.claim))
        XCTAssertNotNil(said(made.claim, nonce: "old"))
        XCTAssertNotNil(said(made.claim, revoked: [key(2).publicKey]))
        XCTAssertNotNil(said(made.claim, rank: .init(epoch: 2, holder: "desk-b")), "not newer")
        XCTAssertNil(said(made.claim, rank: .init(epoch: 2, holder: "desk-a")), "a tie goes to the higher ID")
        var c = made.claim
        c.epoch = 9
        XCTAssertNotNil(said(c))
        (c.holder, c.publicKey) = ("desk-c", key(3).publicKey)
        XCTAssertEqual(said(try resign(c, 3)), "no owner let it coordinate")
        var own = RoleGrant(deviceId: "desk-c", publicKey: key(3).publicKey, roles: [.coordinator], epoch: 3, signerId: "desk-a")
        own.signature = try signer(3)(ClusterText.roleGrant(own, clusterId: "cluster-1"))
        c.chain = [Succession(epoch: 9, grant: own)]
        XCTAssertEqual(said(try resign(c, 3)), "no owner let it coordinate", "signed by itself")
        own.signature = try signer(1)(ClusterText.roleGrant(own, clusterId: "cluster-1"))
        c.chain = [Succession(epoch: 9, grant: own)]
        XCTAssertNil(said(try resign(c, 3)), "the same with the owner's signature")
        // A device that trusts the new one alone can check what the old one had signed.
        try k.promote(made.promotion, me: me, now: made.now, sign: signer(2))
        let trust = ClusterTrust(founderId: "desk-b", founderKey: key(2).publicKey, approvers: k.approvers(), revoked: k.revokedKeys())
        XCTAssertEqual(k.settingRows().filter { $0.signerId != nil }.count, 1)
        for row in k.settingRows() { XCTAssertNil(trust.refusal(row, applied: 0)) }
        XCTAssertNotNil(trust.approver("client:phone-0001"))
    }

    func testAnythingElseIsRefusedAndChangesNothing() throws {
        let (made, k) = try fixture()
        let before = try k.contentDigest()
        func no(_ code: String, by n: UInt8 = 2, as id: String = "desk-b", now: Int64? = nil, _ change: (inout Promotion) -> Void = { _ in }) throws {
            var p = try k.promotionFor("desk-b", signerId: id, now: made.now)
            change(&p)
            p.signature = try signer(n)(ClusterText.promotion(p))
            XCTAssertThrowsError(try k.promote(p, me: me, now: now ?? made.now, sign: signer(2)), code) { XCTAssertEqual(($0 as? ClusterError)?.code, code) }
            XCTAssertEqual(try k.contentDigest(), before)
        }
        try no("bad-approver", by: 3, as: "desk-c")
        try no("bad-signature", by: 3)
        try no("mismatch") { $0.clusterId = "other" }
        try no("stale-promotion") { $0.toEpoch = 5 }
        try no("stale-promotion") { $0.fromHolder = "desk-c" }
        try no("expired", now: made.now + ClusterKernel.promotionTTL + 1)
        try no("bad-approver", by: 9, as: "client:phone-0001") { $0.revoked = [RevokedKey(deviceId: "client:phone-0001", publicKey: self.key(9).publicKey)] }
        // A step that fails late leaves no half-made coordinator.
        struct NoKey: Error {}
        var signed = 0
        XCTAssertThrowsError(try k.promote(made.promotion, me: me, now: made.now) { signed += 1; if signed > 2 { throw NoKey() }; return try self.signer(2)($0) })
        XCTAssertEqual(try k.contentDigest(), before)
        XCTAssertNotNil(k.copied)
        try k.promote(made.promotion, me: me, now: made.now, sign: signer(2))
        XCTAssertThrowsError(try k.promote(made.promotion, me: me, now: made.now, sign: signer(2)))
    }

    func testARoleGrowsOnlyWithAnOwnersFreshSignatureAndRemovalEndsTheCopy() throws {
        let k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "f", id: "desk-a", name: "Desk A", publicKey: key(1).publicKey, capabilities: [], now: 1)
        for (id, n, tier) in [("desk-b", 2, DeviceTier.member), ("pi", 5, .linuxMember)] as [(String, UInt8, DeviceTier)] {
            try k.insert(DeviceRecord(id: id, name: id, publicKey: key(n).publicKey, tier: tier, roles: [.executor], state: .ready, owner: false, capabilities: [], probeJSON: "{}",
                                      signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
        }
        func grant(_ id: String, by n: UInt8 = 1, as signerId: String = "desk-a") throws -> RoleGrant {
            var g = try k.grantFor(id, roles: [.coordinator, .runner], signerId: signerId)
            g.signature = try signer(n)(ClusterText.roleGrant(g, clusterId: k.clusterId!))
            return g
        }
        for (g, code) in [(try grant("desk-b", by: 2), "bad-signature"), (try grant("desk-b", by: 2, as: "desk-b"), "bad-approver"), (try grant("pi"), "widened")] {
            XCTAssertThrowsError(try k.grantRoles(g)) { XCTAssertEqual(($0 as? ClusterError)?.code, code) }
        }
        XCTAssertThrowsError(try k.setStandby("desk-b"), "not allowed to coordinate yet")
        let good = try grant("desk-b")
        try k.grantRoles(good)
        XCTAssertThrowsError(try k.grantRoles(good), "it counts once") { XCTAssertEqual(($0 as? ClusterError)?.code, "stale-grant") }
        try k.setStandby("desk-b")
        XCTAssertFalse(k.isLogging, "until it asks")
        XCTAssertEqual(k.successors().map(\.deviceId), ["desk-b"])
        try k.setLogging(true)
        let removal = try ClusterText.removal(deviceId: "desk-b", publicKey: key(2).publicKey, epoch: k.epoch, signerId: "desk-a", lost: true)
        try k.remove("desk-b", signerId: "desk-a", signature: try signer(1)(removal), lost: true, now: 5)
        XCTAssertNil(k.standbyId)
        XCTAssertFalse(k.isLogging)
        XCTAssertTrue(k.successors().isEmpty)
        XCTAssertNil(ClusterKernel.votersRefusal(3))
        XCTAssertTrue(ClusterKernel.votersRefusal(2)?.contains("a majority of two is two") == true)
    }

    /// Without a row of its own a tab would be the next coordinator's after a change.
    func testATabTheMainDeviceRunsStaysItsOwnAfterAChange() throws {
        let k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "f", id: "desk-a", name: "Desk A", publicKey: key(1).publicKey, capabilities: [], now: 1)
        try k.claimOwn("T1")
        try k.claimOwn("T1")
        try k.setMeta("coordinator", "desk-b")
        XCTAssertEqual(k.placedSessions().map(\.id), ["T1"])
        XCTAssertEqual(k.session("T1").deviceId, "desk-a")
        try k.claimOwn("T1")
        XCTAssertEqual(k.session("T1").deviceId, "desk-a", "claiming takes nothing from another device")
        XCTAssertFalse(k.knowsSession("T2"))
    }

    /// While the standby is away the log stays small, without anyone asking for a copy.
    func testTheLogStaysSmallWhileTheStandbyIsAway() throws {
        let (_, k) = try fixture()
        try k.setLogging(true)
        for i in 0...Int(2 * ClusterKernel.logKept + 1) { try k.setMeta("n", "\(i)") }
        try k.tick(5)
        XCTAssertEqual(try k.db.rows("SELECT COUNT(*) AS n FROM kernel_log").first?["n"]?.int, ClusterKernel.logKept)
    }
}
