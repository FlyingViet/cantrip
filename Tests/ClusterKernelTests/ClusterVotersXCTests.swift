@testable import CantripCluster
import Foundation
import XCTest

/// Who votes, and how that changes: Tests/Fixtures/cluster/voters.json, written by the Windows host's
/// cluster-voters.test.ts, which also says what each case is for. The witness reads it too.
final class ClusterVotersXCTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Hash: Decodable { var length: Int, blake2b: String }
        struct Leader: Decodable { var id: String, key: String }
        struct Case: Decodable { var name: String, plan: VoterPlan, current: VoterPlan?, refusal: String? }
        struct Lists: Decodable { var clusterId: String, leader: Leader, mine: VoterNode, cases: [Case] }
        struct Node: Decodable { var node: VoterNode, valid: Bool }
        struct Change: Decodable {
            var `do`: String, `for`: [String]?, nodes: [VoterNode]?, id: String?
            var value: VoterChange? {
                switch self.do {
                case "none": .some(.none)
                case "wait": .waiting(self.for ?? [])
                case "plan": .plan(nodes ?? [])
                case "replicate": .replicate
                case "remove": .remove(id ?? "")
                case "stop": .stop
                default: nil
                }
            }
        }
        struct Step: Decodable { var name: String, wanted: [String], plan: VoterPlan?, replicated: Bool, reports: [String: VoterReport], gone: Set<String>?, change: Change }
        struct Turn: Decodable { var name: String, plan: VoterPlan, last: String, reports: [String: VoterReport], may: [String] }
        var hashes: [Hash], lists: Lists, nodes: [Node], steps: [Step], turns: [Turn]
    }

    private func fixture() throws -> Fixture {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/voters.json")))
    }

    func testAVoterTakesOnlyItsCoordinatorsList() throws {
        let f = try fixture(), l = f.lists
        XCTAssertGreaterThanOrEqual(l.cases.count, 15)
        for h in f.hashes { XCTAssertEqual(ClusterCrypto.hashHex(String(repeating: "a", count: h.length)), h.blake2b) }
        for c in l.cases {
            XCTAssertEqual(c.plan.refusal(clusterId: l.clusterId, leader: (l.leader.id, l.leader.key), mine: l.mine, current: c.current), c.refusal, c.name)
        }
        for n in f.nodes { XCTAssertEqual(n.node.isValid, n.valid, n.node.id) }
    }

    func testVotersChangeOneStepAtATime() throws {
        let f = try fixture()
        XCTAssertGreaterThanOrEqual(f.steps.count, 22)
        for s in f.steps {
            let expected = try XCTUnwrap(s.change.value, s.name)
            XCTAssertEqual(VoterChange.next(wanted: s.wanted, plan: s.plan, replicated: s.replicated, reports: s.reports, gone: s.gone ?? []), expected, s.name)
        }
        for t in f.turns { XCTAssertEqual(t.plan.nodes.map(\.id).filter { VoterChange.mayTake($0, plan: t.plan, last: t.last, reports: t.reports) }, t.may, t.name) }
    }

    func testPreferredCoordinatorDefaultsSetsClearsAndDropsRemovedDevice() throws {
        let keys = (1...3).map { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: UInt8($0), count: 32)) }
        let k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "t", id: "desk-a", name: "Desk A", publicKey: keys[0].publicKey, capabilities: ["voter"], now: 1)
        try k.insert(DeviceRecord(id: "desk-b", name: "Desk B", publicKey: keys[1].publicKey, tier: .member, roles: [.runner], state: .ready, owner: false, capabilities: ["voter"],
                                  probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
        try k.insert(DeviceRecord(id: "witness", name: "Witness", publicKey: keys[2].publicKey, tier: .witness, roles: [], state: .ready, owner: false, capabilities: ["voter"],
                                  probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
        var g = try k.grantFor("desk-b", roles: [.coordinator, .runner], signerId: "desk-a")
        g.signature = ClusterCrypto.sign(try ClusterText.roleGrant(g, clusterId: k.clusterId!), secretKey: keys[0].secretKey)
        try k.grantRoles(g)

        XCTAssertNil(k.preferredCoordinator)
        try k.wantVoters(["desk-a", "desk-b", "witness"])
        XCTAssertEqual(k.preferredCoordinator, "desk-a", "wantVoters defaults preferred primary to the founding coordinator")

        try k.setPreferredCoordinator("desk-b")
        XCTAssertEqual(k.preferredCoordinator, "desk-b")

        XCTAssertThrowsError(try k.setPreferredCoordinator("witness"), "witness cannot be preferred coordinator")
        XCTAssertThrowsError(try k.setPreferredCoordinator("missing"), "unknown device cannot be preferred coordinator")

        try k.setPreferredCoordinator(nil)
        XCTAssertNil(k.preferredCoordinator)

        try k.setPreferredCoordinator("desk-b")
        try k.wantVoters([])
        XCTAssertNil(k.preferredCoordinator, "turning voters off clears preferred coordinator")
    }
}
