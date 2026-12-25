import CantripCluster
import CryptoKit
import Foundation
import XCTest

/// The macOS half of cluster-devices-page.test.ts: the same page from the same view, the same
/// signed texts, and approval by a paired phone's P-256 key with each refusal.
final class ClusterDevicesPageXCTests: XCTestCase {
    let t0: Int64 = 1_766_300_000_000
    let phoneID = "client:0a1b2c3d-0000"

    struct Phone {
        let key = P256.Signing.PrivateKey()
        var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }
        func sign(_ text: String) -> String { try! key.signature(for: Data(text.utf8)).rawRepresentation.base64EncodedString() }
    }

    func fixture() throws -> [String: Any] {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        let data = try Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/devices-page.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testBuildsTheSamePageAsTheWindowsHost() throws {
        let cases = try XCTUnwrap(fixture()["cases"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 16)
        for c in cases {
            let view = try JSONDecoder().decode(DevicesView.self, from: JSONSerialization.data(withJSONObject: c["view"]!))
            let mine = ClusterDevicesPage.sections(view), theirs = try XCTUnwrap(c["sections"] as? [[String: Any]])
            XCTAssertEqual(mine.map { $0["id"] as? String }, theirs.map { $0["id"] as? String })
            for (a, b) in zip(mine, theirs) {
                for (x, y) in zip(a["fields"] as! [[String: Any]], b["fields"] as! [[String: Any]]) { XCTAssertEqual(x as NSDictionary, y as NSDictionary) }
                XCTAssertEqual(a as NSDictionary, b as NSDictionary)
            }
        }
    }

    func testBuildsTheSameAddADeviceSectionAsTheWindowsHost() throws {
        let cases = try XCTUnwrap(fixture()["adoption"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 16)
        for c in cases {
            let view = try JSONDecoder().decode(AdoptionView.self, from: JSONSerialization.data(withJSONObject: c["view"]!))
            XCTAssertEqual(ClusterDevicesPage.adoptionSection(view) as NSDictionary, c["section"] as? NSDictionary)
        }
    }

    func testReadsTheOtherHostsPhoneSignatureAndTexts() throws {
        let f = try fixture()
        let p = try XCTUnwrap(f["p256"] as? [String: String])
        XCTAssertTrue(ClusterCrypto.verify(p["text"]!, signature: p["signature"]!, publicKey: p["publicKey"]!))
        XCTAssertFalse(ClusterCrypto.verify(p["text"]! + " ", signature: p["signature"]!, publicKey: p["publicKey"]!))
        XCTAssertEqual(try ClusterText.approver(id: phoneID, name: "Phone", publicKey: "k", nonce: "n", signerId: "desk-a"), f["approver"] as? String)
        XCTAssertEqual(try ClusterText.approverRevoke(id: phoneID, publicKey: "k", epoch: 3, signerId: "desk-a"), f["revoke"] as? String)
    }

    func kernel() throws -> (ClusterKernel, DeviceKeyPair) {
        let owner = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: 1, count: 32))
        let k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "Home", id: "desk-a", name: "Desk A", publicKey: owner.publicKey, capabilities: ["macos"], now: t0)
        return (k, owner)
    }

    func enroll(_ k: ClusterKernel, _ owner: DeviceKeyPair, _ phone: Phone) throws {
        let r = try k.requestApprover(id: phoneID, name: "Phone", publicKey: phone.publicKey, now: t0)
        let text = try ClusterText.approver(id: r.id, name: r.name, publicKey: r.publicKey, nonce: r.nonce, signerId: "desk-a")
        try k.addApprover(phoneID, signerId: "desk-a", signature: ClusterCrypto.sign(text, secretKey: owner.secretKey), now: t0)
    }

    func request(_ k: ClusterKernel, _ id: String = "nas", seed: UInt8 = 2, tailnet: String? = nil) throws -> JoinRequest {
        let key = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: seed, count: 32))
        return try k.requestJoin(deviceId: id, name: id, publicKey: key.publicKey, tier: .linuxMember, requestedRoles: [.executor], nonce: "n-\(id)-\(seed)", tailnetNode: tailnet, proto: 1, now: t0)
    }

    func approve(_ k: ClusterKernel, _ r: JoinRequest, _ phone: Phone, code: String? = nil, roles: [ClusterRole]? = nil) throws -> JoinApproval {
        var a = k.approvalFor(r, signerId: phoneID, roles: roles ?? r.requestedRoles, now: t0, code: code ?? (r.tailnetNode.isEmpty ? r.code : ""))
        a.signature = phone.sign(try ClusterText.approval(a))
        return a
    }

    func outcome(_ f: () throws -> Void) -> String {
        do { try f() } catch { return (error as? ClusterError)?.code ?? "error" }
        return "accepted"
    }

    func testPhoneApprovalAdmitsAndEveryRefusalHolds() throws {
        let (k, owner) = try kernel()
        let phone = Phone()
        let r = try request(k)
        XCTAssertEqual(outcome { try k.admit(try approve(k, r, phone), now: t0) }, "bad-approver")
        try enroll(k, owner, phone)
        XCTAssertEqual(outcome { try k.admit(try approve(k, r, Phone()), now: t0) }, "bad-signature")
        XCTAssertEqual(outcome { try k.admit(try approve(k, r, phone, roles: [.executor, .storage]), now: t0) }, "widened")
        XCTAssertEqual(outcome { var a = try approve(k, r, phone); a.roles = []; try k.admit(a, now: t0) }, "bad-signature")
        XCTAssertEqual(outcome { try k.admit(try approve(k, r, phone, code: r.code == "000000" ? "111111" : "000000"), now: t0) }, "wrong-code")
        XCTAssertEqual(outcome { try k.admit(try approve(k, r, phone), now: t0 + 6 * 60_000) }, "expired")
        let good = try approve(k, try request(k, seed: 4), phone)
        XCTAssertEqual(outcome { try k.admit(good, now: t0) }, "accepted")
        XCTAssertEqual(outcome { try k.admit(good, now: t0) }, "replayed")
        XCTAssertEqual(outcome { try k.admit(try approve(k, try request(k, "tail", seed: 6, tailnet: "node"), phone), now: t0) }, "accepted")

        let text = try ClusterText.approverRevoke(id: phoneID, publicKey: phone.publicKey, epoch: k.epoch, signerId: "desk-a")
        try k.revokeApprover(phoneID, signerId: "desk-a", signature: ClusterCrypto.sign(text, secretKey: owner.secretKey), now: t0)
        XCTAssertEqual(outcome { try k.admit(try approve(k, try request(k, "late", seed: 5), phone), now: t0) }, "bad-approver")
        XCTAssertEqual(outcome { try k.requestApprover(id: phoneID, name: "Phone", publicKey: phone.publicKey, now: t0) }, "revoked-key")
    }

    func testPhoneCannotEnrollAnotherPhone() throws {
        let (k, owner) = try kernel()
        let phone = Phone(), other = Phone()
        try enroll(k, owner, phone)
        let r = try k.requestApprover(id: "client:other-0001", name: "Other", publicKey: other.publicKey, now: t0)
        for (id, signer) in [(phoneID, phone), (r.id, other)] {
            let text = try ClusterText.approver(id: r.id, name: r.name, publicKey: r.publicKey, nonce: r.nonce, signerId: id)
            XCTAssertEqual(outcome { try k.addApprover(r.id, signerId: id, signature: signer.sign(text), now: t0) }, "bad-approver")
        }
    }

    func testPermissionModesNeedASignatureAndRowsKeepTheirRevision() throws {
        let (k, owner) = try kernel()
        try k.setClusterSetting("backend", value: "s:Codex", baseRevision: 0)
        XCTAssertEqual(outcome { try k.setClusterSetting("claudePermissionMode", value: "s:x", baseRevision: 1) }, "unsigned")
        let sig = ClusterCrypto.sign(try ClusterText.setting(key: "claudePermissionMode", value: "s:plan", revision: 2, signerId: "desk-a"), secretKey: owner.secretKey)
        try k.setClusterSetting("claudePermissionMode", value: "s:plan", baseRevision: 1, signerId: "desk-a", signature: sig)
        XCTAssertEqual(k.settingRows(since: 1).map(\.revision), [2])
        XCTAssertEqual(outcome { try k.setClusterSetting("backend", value: "s:x", baseRevision: 0) }, "stale-revision")
    }

    func testQueuedChangeExpiresUnread() throws {
        let (k, _) = try kernel()
        let id = try k.queueCommand("desk-a", body: "{}", now: t0)
        XCTAssertEqual(k.pendingCommands("desk-a", now: t0 + 10_001).count, 0)
        try k.answerCommand("other", id: id, result: "x")
        XCTAssertNil(k.commandResult(id))
        try k.answerCommand("desk-a", id: id, result: "ok")
        XCTAssertEqual(k.commandResult(id), "ok")
    }
}
