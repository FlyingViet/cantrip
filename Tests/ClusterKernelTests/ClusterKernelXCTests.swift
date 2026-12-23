@testable import CantripCluster
import Foundation
import XCTest

/// Phase 1 items 3-8 and 10 on the macOS kernel. Each refusal has an accepted control.
final class ClusterKernelXCTests: XCTestCase {
    let t0: Int64 = 1_766_300_000_000

    func key(_ n: UInt8) -> DeviceKeyPair { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: n, count: 32)) }

    func rig() throws -> (ClusterKernel, DeviceKeyPair) {
        let k = try ClusterKernel(path: ":memory:")
        let owner = key(1)
        try k.found(clusterName: "t", id: "desk-a", name: "desk-a", publicKey: owner.publicKey, capabilities: ["macos"], now: t0)
        return (k, owner)
    }

    func request(_ k: ClusterKernel, _ pk: DeviceKeyPair, id: String = "nas", tier: DeviceTier = .linuxMember,
                 roles: [ClusterRole] = [.executor, .storage], tailnet: String? = nil) throws -> JoinRequest {
        try k.requestJoin(deviceId: id, name: id, publicKey: pk.publicKey, tier: tier, requestedRoles: roles, nonce: UUID().uuidString,
                          tailnetNode: tailnet, proto: 1, now: t0)
    }

    func approve(_ k: ClusterKernel, _ r: JoinRequest, code: String, roles: [ClusterRole]? = nil, signer: String = "desk-a", key: DeviceKeyPair) throws -> JoinApproval {
        var a = k.approvalFor(r, signerId: signer, roles: roles ?? r.requestedRoles, now: t0, code: code)
        a.signature = ClusterCrypto.sign(try ClusterText.approval(a), secretKey: key.secretKey)
        return a
    }

    func code(_ e: Error) -> String { (e as? ClusterError)?.code ?? "\(e)" }

    /// "\r\n" is one Swift Character, so a check by Character would let it through.
    func testNoValueCanAddALineToASignedText() throws {
        XCTAssertNoThrow(try ClusterText.approver(id: "c", name: "Phone", publicKey: "k", nonce: "n", signerId: "a"))
        for bad in ["x\nkey=other", "x\rkey=other", "x\r\nkey=other"] {
            XCTAssertThrowsError(try ClusterText.approver(id: "c", name: bad, publicKey: "k", nonce: "n", signerId: "a")) { XCTAssertEqual(self.code($0), "unsignable") }
        }
    }

    // MARK: versions (design section 14.1)

    func testAKernelOneStepNewerOpensAndTwoStepsIsRefused() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), path = dir.appendingPathComponent("kernel.sqlite").path
        defer { try? FileManager.default.removeItem(at: dir) }
        for (step, opens) in [(0, true), (1, true), (2, false)] {
            try ClusterKernel(path: path).setMeta("schema", String(ClusterKernel.schema + step))
            if opens { XCTAssertEqual(try ClusterKernel(path: path).meta("schema"), String(ClusterKernel.schema + step)) } // Never lowered.
            else { XCTAssertThrowsError(try ClusterKernel(path: path)) { XCTAssertEqual(self.code($0), "newer-kernel") } }
        }
    }

    func testADeviceTwoVersionsAwayGetsNoWork() throws {
        let (k, _) = try rig()
        for (id, proto) in [("next", 2), ("far", 3)] {
            try k.insert(DeviceRecord(id: id, name: id, publicKey: key(UInt8(proto + 5)).publicKey, tier: .member, roles: [.runner], state: .ready, owner: false, capabilities: [],
                                      probeJSON: "{}", signins: [:], proto: ClusterProtocol.version - 1 + proto, joinedAt: 1, lastSeen: 0))
        }
        XCTAssertEqual(k.placementView().filter { $0.state == .ready }.map(\.id).sorted(), ["desk-a", "next"])
        XCTAssertEqual(try k.moveSession("t", from: "desk-a", to: "next", epoch: 0), 1)
        XCTAssertThrowsError(try k.moveSession("u", from: "desk-a", to: "far", epoch: 0)) { XCTAssertEqual(self.code($0), "not-placeable") }
    }

    // MARK: item 3

    func testJoinRefusalsEachWithAnAcceptedControl() throws {
        let (k, owner) = try rig()
        // Control.
        let r0 = try request(k, key(2))
        XCTAssertEqual(try k.admit(try approve(k, r0, code: r0.code, key: owner), now: t0).roles, [.executor, .storage])
        // No approval.
        let r1 = try request(k, key(3), id: "b")
        XCTAssertThrowsError(try k.admit(nil, now: t0)) { XCTAssertEqual(self.code($0), "no-approval") }
        // Wrong code, three times.
        let wrong = r1.code == "000000" ? "111111" : "000000"
        for expected in ["wrong-code", "wrong-code", "wrong-code"] {
            XCTAssertThrowsError(try k.admit(try approve(k, r1, code: wrong, key: owner), now: t0)) { XCTAssertEqual(self.code($0), expected) }
        }
        XCTAssertThrowsError(try k.admit(try approve(k, r1, code: r1.code, key: owner), now: t0)) { XCTAssertEqual(self.code($0), "no-request") }
        // Replayed.
        let r2 = try request(k, key(4), id: "c", tailnet: "node-1")
        let a2 = try approve(k, r2, code: "", key: owner)
        XCTAssertNoThrow(try k.admit(a2, now: t0))
        XCTAssertThrowsError(try k.admit(a2, now: t0)) { XCTAssertEqual(self.code($0), "replayed") }
        // Widened after signing; and signed but beyond the tier or the request.
        let r3 = try request(k, key(5), id: "d", roles: [.executor])
        var widened = try approve(k, r3, code: r3.code, key: owner)
        widened.roles = [.executor, .storage]
        XCTAssertThrowsError(try k.admit(widened, now: t0)) { XCTAssertEqual(self.code($0), "bad-signature") }
        XCTAssertThrowsError(try k.admit(try approve(k, r3, code: r3.code, roles: [.executor, .coordinator], key: owner), now: t0)) { XCTAssertEqual(self.code($0), "widened") }
        // Another key.
        var other = k.approvalFor(r3, signerId: "desk-a", roles: [.executor], now: t0, code: r3.code)
        other.publicKey = key(9).publicKey
        other.signature = ClusterCrypto.sign(try ClusterText.approval(other), secretKey: owner.secretKey)
        XCTAssertThrowsError(try k.admit(other, now: t0)) { XCTAssertEqual(self.code($0), "mismatch") }
        // Revoked owner device; the recovery key still works.
        let phone = key(6)
        let rp = try request(k, phone, id: "phone", tier: .member, roles: [.runner], tailnet: "node-2")
        try k.admit(try approve(k, rp, code: "", key: owner), now: t0)
        try ClusterKernelTestHooks.makeOwner(k, "phone")
        let rmText = try ClusterText.removal(deviceId: "phone", publicKey: phone.publicKey, epoch: k.epoch, signerId: "desk-a", lost: true)
        try k.remove("phone", signerId: "desk-a", signature: ClusterCrypto.sign(rmText, secretKey: owner.secretKey), lost: true, now: t0)
        XCTAssertThrowsError(try k.admit(try approve(k, r3, code: r3.code, roles: [.executor], signer: "phone", key: phone), now: t0)) { XCTAssertEqual(self.code($0), "bad-approver") }
        let recovery = key(7)
        try k.addRecoveryKey(recovery.publicKey, now: t0)
        XCTAssertEqual(try k.admit(try approve(k, r3, code: r3.code, roles: [.executor], signer: "recovery:\(recovery.publicKey)", key: recovery), now: t0).id, "d")
        // Revoked device key.
        XCTAssertThrowsError(try request(k, phone, id: "phone2")) { XCTAssertEqual(self.code($0), "revoked-key") }
        // Expired.
        let r4 = try request(k, key(8), id: "e")
        XCTAssertThrowsError(try k.admit(try approve(k, r4, code: r4.code, key: owner), now: t0 + 6 * 60_000)) { XCTAssertEqual(self.code($0), "expired") }
    }

    // MARK: item 4

    func testTenThousandRandomPlacementsNeverViolateCapabilityOrSignin() {
        var rand = Mulberry32(seed: 20_261_221)
        var placed = 0, violations = 0, onLinux = 0, sessions = 0
        let caps = ["swift-macos", "xcode", "simulator", "signing", "notarization", "testflight", "private:mail", "private:messages", "linux", "docker", "gpu-metal", "windows", "node"]
        for i in 0..<10_000 {
            var devices: [PlacementDevice] = []
            for j in 0..<(1 + Int(rand.next() * 6)) {
                let tier: DeviceTier = rand.next() < 0.3 ? .linuxMember : .member
                devices.append(PlacementDevice(
                    id: "d\(j)", tier: tier, state: [.ready, .ready, .ready, .cordoned, .draining, .offline, .canary][Int(rand.next() * 7)],
                    roles: tier == .linuxMember ? [.executor, .runner] : [.runner, .executor, .coordinator].filter { _ in rand.next() < 0.8 },
                    capabilities: caps.filter { _ in rand.next() < 0.5 },
                    signins: Dictionary(uniqueKeysWithValues: ["claude", "copilot", "codex", "antigravity"].map { ($0, [SigninState.verified, .signedOut, .expired, .unknown][Int(rand.next() * 4)]) }),
                    freeRamGB: Double(Int(rand.next() * 32)), totalRamGB: 32, slotsFree: Int(rand.next() * 3), slotsTotal: 2))
            }
            let session = rand.next() < 0.5
            let work = WorkUnit(kind: session ? .session : .job, requires: caps.filter { _ in rand.next() < 0.08 },
                                backend: session ? ["claude", "copilot", "codex", "antigravity"][Int(rand.next() * 4)] : nil, minFreeRamGB: Double(Int(rand.next() * 8)))
            _ = i
            guard let id = ClusterPlacement.place(devices, work), let d = devices.first(where: { $0.id == id }) else { continue }
            placed += 1
            if session { sessions += 1 }
            if d.tier == .linuxMember { onLinux += 1 }
            if work.requires.contains(where: { !d.capabilities.contains($0) }) { violations += 1 }
            if session, d.signins[work.backend!] != .verified { violations += 1 }
            if d.tier == .linuxMember, session || work.requires.contains(where: { $0.hasPrefix("private:") || ["signing", "simulator", "notarization", "testflight", "xcode"].contains($0) }) { violations += 1 }
            if d.state != .ready { violations += 1 }
        }
        XCTAssertEqual(violations, 0)
        XCTAssertGreaterThan(placed, 1500)
        XCTAssertGreaterThan(sessions, 100)
        XCTAssertGreaterThan(onLinux, 100)
    }

    func testLinuxMemberNeverTakesPrivateSigningSimulatorOrSessions() {
        let nas = PlacementDevice(id: "nas", tier: .linuxMember, state: .ready, roles: [.executor, .runner],
                                  capabilities: ["linux", "docker", "private:mail", "signing", "simulator"], signins: ["claude": .verified],
                                  freeRamGB: 30, totalRamGB: 32, slotsFree: 4, slotsTotal: 4)
        for req in [["private:mail"], ["signing"], ["simulator"], ["notarization"], ["testflight"]] {
            XCTAssertNil(ClusterPlacement.place([nas], WorkUnit(kind: .job, requires: req)))
        }
        XCTAssertNil(ClusterPlacement.place([nas], WorkUnit(kind: .session, requires: [], backend: "claude")))
        XCTAssertEqual(ClusterPlacement.place([nas], WorkUnit(kind: .job, requires: ["linux", "docker"])), "nas")
    }

    // MARK: items 5 and 6

    /// A drained device has no tab left, unless one couldn't leave in time.
    func testADeviceThatHasTheProjectWinsUnlessAnotherHasMuchMoreRoom() {
        func device(_ id: String, _ free: Double) -> PlacementDevice {
            PlacementDevice(id: id, tier: .member, state: .ready, roles: [.runner], capabilities: [], signins: ["claude": .verified], freeRamGB: free, totalRamGB: 16, slotsFree: 1, slotsTotal: 1)
        }
        func place(_ a: Double, _ b: Double, near: [String]?) -> String? {
            ClusterPlacement.place([device("a", a), device("b", b)], WorkUnit(kind: .session, requires: [], backend: "claude", minFreeRamGB: 2, near: near))
        }
        XCTAssertEqual(place(4, 6, near: nil), "b", "control")
        XCTAssertEqual(place(4, 6, near: ["a"]), "a")
        XCTAssertEqual(place(4, 12, near: ["a"]), "b")
        XCTAssertEqual(place(1, 3, near: ["a"]), "b")
        XCTAssertNil(place(1, 1, near: ["a"]))
    }

    func testADeviceIsDrainedOnceItsTabsLeft() throws {
        let (k, owner) = try rig(), r = try request(k, key(2), id: "desk-b", tier: .member, roles: [.executor], tailnet: "n")
        try k.admit(try approve(k, r, code: "", key: owner), now: t0)
        try k.moveSession("tab-1", from: "desk-a", to: "desk-b", epoch: 0)
        try k.drain("desk-b", deadline: t0 + 60_000, now: t0)
        XCTAssertEqual(k.device("desk-b")?.state, .draining)
        try k.moveSession("tab-1", from: "desk-b", to: "desk-a", epoch: 1)
        try k.tick(t0 + 1)
        XCTAssertEqual(k.device("desk-b")?.state, .drained)
        try k.uncordon("desk-b")
        try k.moveSession("tab-1", from: "desk-a", to: "desk-b", epoch: 2)
        try k.drain("desk-b", deadline: t0 + 60_000, now: t0)
        try k.tick(t0 + 60_000)
        XCTAssertEqual(k.device("desk-b")?.state, .drained, "one that can't leave stays there")
    }

    func testDrainRemoveLeasesAndHolds() throws {
        let (k, owner) = try rig()
        let pk = key(2)
        let r = try request(k, pk, id: "desk-b", tier: .member, roles: [.executor], tailnet: "n")
        try k.admit(try approve(k, r, code: "", key: owner), now: t0)
        try k.startJob("desk-b", jobId: "j1")
        try k.drain("desk-b", deadline: t0 + 60_000, now: t0)
        XCTAssertThrowsError(try k.startJob("desk-b"))
        try k.tick(t0 + 60_000)
        XCTAssertEqual(k.runningJobs("desk-b"), [])
        XCTAssertEqual(k.device("desk-b")?.state, .drained)
        let text = try ClusterText.removal(deviceId: "desk-b", publicKey: pk.publicKey, epoch: k.epoch, signerId: "desk-a", lost: false)
        try k.remove("desk-b", signerId: "desk-a", signature: ClusterCrypto.sign(text, secretKey: owner.secretKey), lost: false, now: t0)
        XCTAssertThrowsError(try k.authenticate("desk-b", text: "x", signature: ClusterCrypto.sign("x", secretKey: pk.secretKey), now: t0))
        XCTAssertTrue(k.revokedKeys().contains(pk.publicKey))

        guard case .granted(let a) = try k.acquireLease("fleet-exclusive:studio", holder: "bench", deviceId: "desk-a", ttlMs: 60_000, now: t0) else { return XCTFail() }
        guard case .held = try k.acquireLease("fleet-exclusive:studio", holder: "gate", deviceId: "studio", ttlMs: 60_000, now: t0 + 1) else { return XCTFail() }
        guard case .granted(let c) = try k.acquireLease("fleet-exclusive:studio", holder: "gate", deviceId: "studio", ttlMs: 60_000, now: t0 + 61_000) else { return XCTFail() }
        XCTAssertEqual(c.generation, a.generation + 1)
        XCTAssertThrowsError(try k.checkLease("fleet-exclusive:studio", generation: a.generation, now: t0 + 61_001)) { XCTAssertEqual(self.code($0), "stale-generation") }
        XCTAssertNoThrow(try k.checkLease("fleet-exclusive:studio", generation: c.generation, now: t0 + 61_001))

        try k.setHold(scope: "device:studio", source: "measurement", reason: "benchmark", until: nil)
        try k.setHold(scope: "role:coordinator", source: "person", reason: "demo", until: t0 + 1000)
        XCTAssertEqual(k.holdsFor("desk-a", now: t0).map(\.scope), ["role:coordinator"])
        XCTAssertEqual(k.holdsFor("studio", now: t0).map(\.scope), ["device:studio"])
        XCTAssertThrowsError(try k.setHold(scope: "everything", source: "x", reason: "x", until: nil))
    }

    // MARK: items 7 and 10

    func testSecretScopeRollbackAndSettings() throws {
        let (k, owner) = try rig()
        let studio = key(2), nas = key(3)
        for (id, pk, tier, roles) in [("studio", studio, DeviceTier.member, [ClusterRole.runner, .executor]), ("nas", nas, .linuxMember, [.executor])] {
            let r = try request(k, pk, id: id, tier: tier, roles: roles, tailnet: "n-\(id)")
            try k.admit(try approve(k, r, code: "", key: owner), now: t0)
        }
        try k.putSecret("api", value: Array("one".utf8), scope: SecretScope(allMembers: true), writer: ("desk-a", owner))
        XCTAssertEqual(k.secretList().first?.recipients, ["desk-a", "studio"])
        XCTAssertThrowsError(try k.openSecret("api", reader: ("nas", nas))) { XCTAssertEqual(self.code($0), "out-of-scope") }
        let v1 = k.envelope("api")!
        try k.putSecret("api", value: Array("two".utf8), scope: SecretScope(allMembers: true), writer: ("desk-a", owner))
        XCTAssertEqual(String(decoding: try k.openSecret("api", reader: ("studio", studio)), as: UTF8.self), "two")
        XCTAssertThrowsError(try k.openSecret("api", reader: ("studio", studio), envelope: v1)) { XCTAssertEqual(self.code($0), "rollback") }

        let rev = try k.setClusterSetting("modelTiers", value: "{}", baseRevision: 0)
        XCTAssertThrowsError(try k.setClusterSetting("modelTiers", value: "{1}", baseRevision: 0)) { XCTAssertEqual(($0 as? ClusterError)?.status, 409) }
        XCTAssertThrowsError(try k.setClusterSetting("agentPolicy", value: "allow-all", baseRevision: rev)) { XCTAssertEqual(self.code($0), "unsigned") }
        let good = ClusterCrypto.sign(try ClusterText.setting(key: "agentPolicy", value: "v1", revision: rev + 1, signerId: "desk-a"), secretKey: owner.secretKey)
        XCTAssertEqual(try k.setClusterSetting("agentPolicy", value: "v1", baseRevision: rev, signerId: "desk-a", signature: good), rev + 1)
        XCTAssertEqual(k.refusedSignedSettings([("agentPolicy", "v1", rev + 1, "desk-a", good)]), [])
        XCTAssertEqual(k.refusedSignedSettings([("agentPolicy", "v2", rev + 1, "desk-a", good), ("mcp.servers", "x", 9, nil, nil)]), ["agentPolicy", "mcp.servers"])
    }

    func testKernelFileIsOwnerOnlyAndHoldsNoPlaintext() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("kernel.sqlite").path
        let k = try ClusterKernel(path: path)
        let owner = key(1)
        try k.found(clusterName: "t", id: "desk-a", name: "desk-a", publicKey: owner.publicKey, capabilities: [], now: t0)
        let canary = "cnry-" + UUID().uuidString
        try k.putSecret("canary", value: Array(canary.utf8), scope: SecretScope(allMembers: true), writer: ("desk-a", owner))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as! NSNumber
        XCTAssertEqual(mode.intValue & 0o077, 0)
        var hits = 0
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let text = String(decoding: try Data(contentsOf: dir.appendingPathComponent(name)), as: UTF8.self)
            hits += text.components(separatedBy: canary).count - 1
            hits += text.components(separatedBy: Data(canary.utf8).base64EncodedString()).count - 1
        }
        XCTAssertEqual(hits, 0)
    }
}

/// Test-only helpers that reach into the kernel's tables the way a hostile voter would.
enum ClusterKernelTestHooks {
    static func makeOwner(_ k: ClusterKernel, _ id: String) throws {
        try k.db.run("UPDATE devices SET owner = 1 WHERE id = ?", [.text(id)])
    }
}
