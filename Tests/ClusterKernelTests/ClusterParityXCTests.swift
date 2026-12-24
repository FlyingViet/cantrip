@testable import CantripCluster
import Foundation
import XCTest

/// Phase 1 item 9: the macOS kernel agrees with the TypeScript kernel (Windows host and
/// Linux member) on Tests/Fixtures/cluster/parity.json, written by
/// Clients/CantripGatewayMac/windows/tests/cluster-fixtures.test.ts.
final class ClusterParityXCTests: XCTestCase {
    struct Fixture: Decodable {
        struct Keys: Decodable { let ownerSeed, memberSeed, ownerPublic, memberPublic: String }
        struct Hash: Decodable { let text, blake2b: String }
        struct Proto: Decodable { let local, remote: Int; let ok: Bool }
        struct PlacementCase: Decodable { let devices: [PlacementDevice]; let work: WorkUnit; let expected: String? }
        struct Sealed: Decodable { let envelope: SecretEnvelope; let plaintext: String; let audit: [AuditEntry] }
        struct SessionStep: Decodable { let op, id: String; let from, to, device: String?; let epoch: Int?; let intent, key, state: String?; let at: Int64?; let result, after: String; let placed, intents: [String] }
        struct Remote: Decodable { let text: String; let expected: RepositoryRemote? }
        struct Migration: Decodable { let input: String }
        let keys: Keys
        let approval: JoinApproval
        let texts: [String: String]
        let signatures: [String: String]
        let hashes: [Hash]
        let `protocol`: [Proto]
        let sanitize: [String]
        let prng: [Double]
        let placements: [PlacementCase]
        let sealed: Sealed
        let sessions: [SessionStep]
        let remotes: [Remote]
    }

    static func fixture() throws -> Fixture {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        let data = try Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/parity.json"))
        return try JSONDecoder().decode(Fixture.self, from: data)
    }

    static func seed(_ hex: String) -> [UInt8] {
        stride(from: 0, to: hex.count, by: 2).map { i in
            UInt8(hex[hex.index(hex.startIndex, offsetBy: i)..<hex.index(hex.startIndex, offsetBy: i + 2)], radix: 16)!
        }
    }

    func testKeysTextsAndSignaturesAreByteIdentical() throws {
        let f = try Self.fixture()
        let owner = ClusterCrypto.generateDeviceKey(seed: Self.seed(f.keys.ownerSeed))
        let member = ClusterCrypto.generateDeviceKey(seed: Self.seed(f.keys.memberSeed))
        XCTAssertEqual(owner.publicKey, f.keys.ownerPublic)
        XCTAssertEqual(member.publicKey, f.keys.memberPublic)
        var a = f.approval
        a.signature = ""
        let texts: [String: String] = [
            "approval": try ClusterText.approval(a),
            "removal": try ClusterText.removal(deviceId: "nas", publicKey: member.publicKey, epoch: 7, signerId: "desk-a", lost: true),
            "request": try ClusterText.requestAuth(deviceId: "nas", method: "post", path: "/cluster/v1/heartbeat", timestamp: 1_766_300_000_000, nonce: "n1", bodyHash: ClusterCrypto.hashHex("{}")),
            "setting": try ClusterText.setting(key: "agentPolicy", value: "v1", revision: 4, signerId: "desk-a"),
            "audit": try ClusterText.audit(seq: 1, prev: "genesis", secret: "s", version: 1, device: "nas", job: "j", at: 1_766_300_000_000),
        ]
        XCTAssertEqual(texts, f.texts)
        for (k, text) in texts {
            // Ed25519 is deterministic: the same key and text give the same signature on both hosts.
            XCTAssertEqual(ClusterCrypto.sign(text, secretKey: owner.secretKey), f.signatures[k], k)
            XCTAssertTrue(ClusterCrypto.verify(text, signature: f.signatures[k]!, publicKey: owner.publicKey), k)
        }
        for h in f.hashes { XCTAssertEqual(ClusterCrypto.hashHex(h.text), h.blake2b) }
    }

    func testProtocolTableAndTierFilter() throws {
        let f = try Self.fixture()
        for p in f.protocol {
            XCTAssertEqual(ClusterText.checkProtocol(local: p.local, remote: p.remote, remoteName: "pc").isOK, p.ok, "\(p.local) vs \(p.remote)")
        }
        XCTAssertEqual(ClusterCapabilities.sanitize(["linux", "signing", "backend:claude", "private:mail", "simulator", "docker", "arch:amd64", "xcode"], tier: .linuxMember), f.sanitize)
    }

    func testPlacementCorpusAgrees() throws {
        let f = try Self.fixture()
        var prng = Mulberry32(seed: 7)
        XCTAssertEqual((0..<5).map { _ in prng.next() }, f.prng)
        XCTAssertEqual(f.placements.count, 300)
        var mismatches = 0
        for c in f.placements where ClusterPlacement.place(c.devices, c.work) != c.expected { mismatches += 1 }
        XCTAssertEqual(mismatches, 0)
        XCTAssertGreaterThan(f.placements.filter { $0.expected != nil }.count, 30)
    }

    func testSessionMovesAgree() throws {
        let k = try ClusterKernel(path: ":memory:")
        func key(_ n: UInt8) -> String { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: n, count: 32)).publicKey }
        try k.found(clusterName: "f", id: "desk-a", name: "desk-a", publicKey: key(1), capabilities: [], now: 0)
        for (id, n, state) in [("desk-b", UInt8(2), DeviceState.ready), ("desk-c", 3, .cordoned), ("desk-d", 4, .ready)] {
            try k.insert(DeviceRecord(id: id, name: id, publicKey: key(n), tier: .member, roles: [.runner], state: state, owner: false, capabilities: [],
                                      probeJSON: "{}", signins: [:], proto: 1, joinedAt: Int64(n), lastSeen: 0))
        }
        let steps = try Self.fixture().sessions
        XCTAssertEqual(steps.count, 62)
        // What another device did before the removed one, and what was done at home, which the tab knows of.
        XCTAssertEqual(steps.suffix(2).map(\.result), ["known", "ok"])
        for (i, s) in steps.enumerated() {
            var result = "ok"
            do {
                switch s.op {
                case "move": try k.moveSession(s.id, from: s.from!, to: s.to!, epoch: s.epoch!)
                case "check": try k.checkSession(s.id, deviceId: s.device!, epoch: s.epoch!)
                case "recover": try k.recoverSession(s.id, from: s.from!, to: s.to!, epoch: s.epoch!, shippedAt: s.at!)
                case "begin": result = try k.beginIntent(s.intent!, session: s.id, deviceId: s.device!, epoch: s.epoch!, kind: "deploy", key: s.key!, now: s.at!) ?? "ok"
                case "finish": try k.finishIntent(s.intent!, session: s.id, deviceId: s.device!, state: s.state!, now: s.at!)
                case "close": try k.setSessionClosed(s.id, true)
                case "return": try k.returnSessions(of: s.device!)
                default: XCTFail("unknown step \(s.op)")
                }
            } catch let e as ClusterError { result = e.code }
            let after = k.session(s.id)
            XCTAssertEqual(result, s.result, "step \(i)")
            XCTAssertEqual("\(after.deviceId)@\(after.epoch)\(after.closed ? " closed" : "")", s.after, "step \(i)")
            XCTAssertEqual(k.placedSessions().map(\.id), s.placed, "step \(i)")
            XCTAssertEqual(k.intents(s.id).map { "\($0.id) \($0.state)" }, s.intents, "step \(i)")
        }
        try k.moveSession("tab-1", from: "desk-a", to: "desk-b", epoch: 11)
        _ = try k.beginIntent("i-30", session: "tab-1", deviceId: "desk-b", epoch: 12, kind: "deploy", key: String(repeating: "a", count: 64), now: 3_000_000_060)
        // A removed device's tabs come back under a newer epoch, so an old copy there never counts again.
        try k.returnSessions(of: "desk-b")
        XCTAssertEqual(k.session("tab-1"), SessionPlacement(id: "tab-1", deviceId: "desk-a", epoch: 13, closed: false))
        XCTAssertEqual(k.intents("tab-1").last?.state, "unknown", "what a removed device began and never reported")
        XCTAssertEqual(k.placedSessions(), [])
    }

    func testRepositoryRemotesAgree() throws {
        for r in try Self.fixture().remotes { XCTAssertEqual(RepositoryRemote(r.text), r.expected, r.text) }
        let k = try ClusterKernel(path: ":memory:")
        try k.recordRepository("k", remote: "https://user:canary-token\u{40}github.com/example/repo", deviceId: "desk-b", path: "/work/repo")
        XCTAssertEqual(k.repository("k").remote, "https://github.com/example/repo")
        XCTAssertEqual(k.repository("k").paths, ["desk-b": "/work/repo"])
    }

    func testOpensTheWindowsSealedEnvelopeAndVerifiesItsAuditChain() throws {
        let f = try Self.fixture()
        let owner = ClusterCrypto.generateDeviceKey(seed: Self.seed(f.keys.ownerSeed))
        let member = ClusterCrypto.generateDeviceKey(seed: Self.seed(f.keys.memberSeed))
        let plain = try ClusterSecrets.open(f.sealed.envelope, reader: ("nas", member), signerKey: owner.publicKey, seenVersion: 0)
        XCTAssertEqual(String(decoding: plain, as: UTF8.self), f.sealed.plaintext)
        // Control: the owner is outside this secret's scope and cannot open it.
        XCTAssertThrowsError(try ClusterSecrets.open(f.sealed.envelope, reader: ("desk-a", owner), signerKey: owner.publicKey, seenVersion: 0))
        var swapped = f.sealed.envelope
        swapped.cipher = String(swapped.cipher.reversed())
        XCTAssertThrowsError(try ClusterSecrets.open(swapped, reader: ("nas", member), signerKey: owner.publicKey, seenVersion: 0))
        XCTAssertNil(ClusterKernel.verifyAudit(f.sealed.audit) { $0 == "nas" ? member.publicKey : nil })
        var edited = f.sealed.audit
        edited[1].job = "innocent"
        XCTAssertEqual(ClusterKernel.verifyAudit(edited) { $0 == "nas" ? member.publicKey : nil }?.reason, "entry edited")
    }

    func testAnEnvelopeSealedOnMacOSHasTheSameShape() throws {
        // The reverse direction: what the Mac writes, the TypeScript fixture test can decode (same keys).
        let k = try ClusterKernel(path: ":memory:")
        let owner = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: 1, count: 32))
        try k.found(clusterName: "t", id: "desk-a", name: "desk-a", publicKey: owner.publicKey, capabilities: [], now: 0)
        let env = try k.putSecret("x", value: Array("v".utf8), scope: SecretScope(allMembers: true), writer: ("desk-a", owner))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(env)) as! [String: Any]
        XCTAssertEqual(Set(json.keys), ["name", "version", "scope", "nonce", "cipher", "sealed", "signerId", "signature"])
        XCTAssertEqual(String(decoding: try k.openSecret("x", reader: ("desk-a", owner)), as: UTF8.self), "v")
    }
}
