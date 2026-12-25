@testable import CantripCluster
import CryptoKit
import Foundation
import XCTest

/// Phase 3 item 5: a paired client's own key in the cluster's records. The texts are the ones Windows signs and checks
/// (`Clients/CantripGatewayMac/windows/tests/cluster-app.test.ts` has the same values).
final class ClusterClientsXCTests: XCTestCase {
    private let t0: Int64 = 1_766_300_000_000
    private let owner = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: 1, count: 32))

    private func kernel() throws -> ClusterKernel {
        let k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "t", id: "desk-a", name: "desk-a", publicKey: owner.publicKey, capabilities: ["macos"], now: t0)
        return k
    }

    private struct App {
        var name = "Phone"
        let key = P256.Signing.PrivateKey()
        var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }
        var id: String { ClusterClients.id(publicKey) }
        var enrolment: ClusterClients.Enrolment { .init(name: name, kind: "phone", publicKey: publicKey) }
    }

    private func code(_ body: () throws -> Void) -> String {
        do { try body(); return "taken" } catch { return (error as? ClusterError)?.code ?? "\(error)" }
    }

    private func revoke(_ k: ClusterKernel, _ app: App, epoch: Int? = nil, by key: DeviceKeyPair? = nil) throws -> [ClusterClient] {
        let text = try ClusterText.approverRevoke(id: app.id, publicKey: app.publicKey, epoch: epoch ?? k.epoch, signerId: "desk-a")
        return try k.revokeClient(app.id, signerId: "desk-a", signature: ClusterCrypto.sign(text, secretKey: (key ?? owner).secretKey), now: t0 + 1)
    }

    func testTheTextsAreTheOnesTheWindowsHostSigns() throws {
        XCTAssertEqual(ClusterClients.id("a2V5"), "app:aedbcece349eeb048bcf19b4a6ac8e74")
        XCTAssertEqual(ClusterClients.grant("example-token"), "4f768d3c398eadfefe951ac2")
        XCTAssertEqual(try ClusterClients.enrollText(cluster: "c-1", member: "desk-a", name: "Phone", kind: "phone", publicKey: "a2V5", challenge: "1.a.b"),
                       "cantrip-cluster/client-enroll/v1\ncluster=c-1\nmember=desk-a\nname=Phone\nkind=phone\nkey=a2V5\nchallenge=1.a.b")
        XCTAssertEqual(try ClusterClients.sessionText(cluster: "c-1", member: "desk-a", client: "app:1", challenge: "1.a.b"),
                       "cantrip-cluster/client-session/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nchallenge=1.a.b")
        XCTAssertEqual(try ClusterClients.answerText(cluster: "c-1", member: "desk-a", client: "app:1", nonce: "n", said: "{}"),
                       "cantrip-cluster/client-answer/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nnonce=n\nsaid=44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a")
        XCTAssertThrowsError(try ClusterClients.sessionText(cluster: "c-1", member: "desk-a", client: "app:1\nchallenge=x", challenge: "1.a.b"))
    }

    func testAnEnrolmentNeedsTheKeyItNames() throws {
        let app = App()
        func body(_ change: [String: Any] = [:], signedBy key: P256.Signing.PrivateKey? = nil, member: String = "desk-a") throws -> [String: Any] {
            let text = try ClusterClients.enrollText(cluster: "c-1", member: member, name: app.name, kind: "phone", publicKey: app.publicKey, challenge: "1.a.b")
            let signature = try (key ?? app.key).signature(for: Data(text.utf8)).rawRepresentation.base64EncodedString()
            return ["name": app.name, "kind": "phone", "publicKey": app.publicKey, "challenge": "1.a.b", "signature": signature].merging(change) { $1 }
        }
        func check(_ b: [String: Any]) -> String { code { _ = try ClusterClients.checkEnroll(b, cluster: "c-1", member: "desk-a") } }
        XCTAssertEqual(check(try body()), "taken")
        XCTAssertEqual(check(try body(signedBy: P256.Signing.PrivateKey())), "bad-signature")
        XCTAssertEqual(check(try body(member: "desk-b")), "bad-signature", "signed for another device")
        XCTAssertEqual(check(try body(["name": "Other"])), "bad-signature")
        XCTAssertEqual(check(try body(["challenge": "2.a.b"])), "bad-signature")
        XCTAssertEqual(check(try body(["kind": "toaster"])), "bad-request")
        XCTAssertEqual(check(try body(["name": ""])), "bad-request")
        XCTAssertEqual(check(try body(["publicKey": "a2V5"])), "bad-key")
    }

    func testWhoPairedWithTheCoordinatorReachesEveryMember() throws {
        let k = try kernel(), app = App()
        let there = try k.enrollClient(app.enrolment, via: .init(member: "desk-b", grant: "g1"), now: t0)
        XCTAssertFalse(there.main)
        let both = try k.enrollClient(app.enrolment, via: .init(member: "desk-a", grant: "g2"), now: t0 + 5)
        XCTAssertTrue(both.main)
        XCTAssertEqual(both.via, [.init(member: "desk-a", grant: "g2"), .init(member: "desk-b", grant: "g1")])
        XCTAssertEqual(both.createdAt, t0, "the same client")
        // Paired again with a new token: only the last one counts, and it stays a client of the cluster.
        let again = try k.enrollClient(app.enrolment, via: .init(member: "desk-b", grant: "g3"), now: t0 + 6)
        XCTAssertEqual(again.via.last, .init(member: "desk-b", grant: "g3"))
        XCTAssertTrue(again.main)
        XCTAssertEqual(k.clients().count, 1)
    }

    func testOnlyAnOwnerRemovesAClientAndItsKeyIsRefusedForGood() throws {
        let k = try kernel(), lost = App(name: "Old phone"), kept = App(name: "Laptop"), other = App(name: "Tablet")
        for app in [lost, kept] { try k.enrollClient(app.enrolment, via: .init(member: "desk-a", grant: "same"), now: t0) }
        try k.enrollClient(other.enrolment, via: .init(member: "desk-a", grant: "other"), now: t0)
        XCTAssertEqual(code { _ = try self.revoke(k, lost, by: ClusterCrypto.generateDeviceKey()) }, "bad-signature")
        XCTAssertEqual(code { _ = try self.revoke(k, lost, epoch: k.epoch - 1) }, "bad-signature", "an old signature")
        XCTAssertTrue(k.clients().allSatisfy { $0.revokedAt == nil })
        let before = k.epoch
        XCTAssertEqual(try revoke(k, lost).map(\.name), ["Laptop"], "who knew the same pairing token")
        XCTAssertGreaterThan(k.epoch, before)
        XCTAssertEqual(k.clients().filter { $0.revokedAt != nil }.map(\.id), [lost.id])
        XCTAssertTrue(k.revokedKeys().contains(lost.publicKey))
        XCTAssertEqual(code { try k.enrollClient(lost.enrolment, via: .init(member: "desk-a", grant: "new"), now: self.t0 + 9) }, "revoked")
        XCTAssertEqual(code { _ = try self.revoke(k, lost) }, "no-client")
    }

    func testARemovalThisCoordinatorMissedIsMergedAndNothingElse() throws {
        let k = try kernel(), a = App(), b = App()
        for app in [a, b] { try k.enrollClient(app.enrolment, via: .init(member: "desk-a", grant: "g"), now: t0) }
        let before = k.epoch
        try k.mergeRevokedClients([owner.publicKey, "unknown"], now: t0)
        XCTAssertEqual(k.epoch, before, "a member can't remove a device this way")
        try k.mergeRevokedClients([a.publicKey], now: t0)
        XCTAssertEqual(k.clients().filter { $0.revokedAt == nil }.map(\.id), [b.id])
    }

    func testWhereAClientsAlertsGoIsItsOwnAndEndsWithIt() throws {
        let k = try kernel(), first = App(name: "First"), second = App(name: "Second"), b = try ClusterKernel(path: ":memory:")
        func push(_ token: String, server: String = "S1") -> ClientPush {
            .init(installationID: "I", serverID: server, deviceToken: token, environment: "production", topic: "t", mark: "0123456789abcdef", inputNeeded: true)
        }
        for app in [first, second] { try k.enrollClient(app.enrolment, via: .init(member: "desk-a", grant: "g"), now: t0) }
        XCTAssertEqual(code { try k.setClientPush("app:none", push("aa")) }, "no-client")
        try k.setClientPush(first.id, push("aa"))
        try k.setClientPush(second.id, push("aa", server: "S2"))
        XCTAssertEqual(k.clientPush().count, 2, "one phone, two saved servers")
        try k.setLogging(true) // there is a copy only for a standby
        let copy = try XCTUnwrap(try k.copy(after: nil))
        try b.apply(try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: copy)) as? [String: Any]))
        XCTAssertEqual(b.clientPush(), k.clientPush(), "the next coordinator has them")
        // Set up again, the app has a new key: its old one no longer brings the same alert twice.
        try k.setClientPush(second.id, push("aa"))
        XCTAssertEqual(Array(k.clientPush().keys), [second.id])
        // Enrolling again keeps it; a removal ends it.
        try k.enrollClient(second.enrolment, via: .init(member: "desk-a", grant: "g2"), now: t0 + 1)
        XCTAssertEqual(k.clientPush()[second.id], push("aa"))
        _ = try revoke(k, second)
        XCTAssertTrue(k.clientPush().isEmpty)
        XCTAssertEqual(try k.db.rows("SELECT id FROM clients WHERE push IS NOT NULL").count, 0, "not only hidden: the address is gone")
        XCTAssertEqual(code { try k.setClientPush(second.id, push("bb")) }, "no-client")
    }

    /// The next coordinator knows them: they are in the copy a standby keeps.
    func testTheStandbysCopyHasTheClients() throws {
        let a = try kernel(), b = try ClusterKernel(path: ":memory:"), first = App(name: "First"), second = App(name: "Second")
        func send() throws {
            let body = try XCTUnwrap(try a.copy(after: b.copied))
            try b.apply(try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: body)) as? [String: Any]))
        }
        try a.enrollClient(first.enrolment, via: .init(member: "desk-a", grant: "g"), now: t0)
        try a.setLogging(true)
        try send()
        XCTAssertEqual(b.clients().map(\.name), ["First"])
        try a.enrollClient(second.enrolment, via: .init(member: "desk-a", grant: "g"), now: t0 + 1)
        _ = try revoke(a, first)
        try send()
        XCTAssertEqual(b.clients(), a.clients())
        XCTAssertEqual(b.clients().map { $0.revokedAt == nil }, [false, true])
    }

    func testTheListHasALimitAndARemovalMakesRoom() throws {
        let k = try kernel(), first = App()
        try k.enrollClient(first.enrolment, via: .init(member: "desk-a", grant: "g"), now: t0)
        for _ in 1..<ClusterClients.most { try k.enrollClient(App().enrolment, via: .init(member: "desk-a", grant: "g"), now: t0) }
        let late = App()
        XCTAssertEqual(code { try k.enrollClient(late.enrolment, via: .init(member: "desk-a", grant: "g"), now: self.t0) }, "too-many")
        XCTAssertEqual(code { try k.enrollClient(first.enrolment, via: .init(member: "desk-a", grant: "g2"), now: self.t0) }, "taken", "one that is known already")
        _ = try revoke(k, first)
        XCTAssertEqual(code { try k.enrollClient(late.enrolment, via: .init(member: "desk-a", grant: "g"), now: self.t0) }, "taken")
    }
}
