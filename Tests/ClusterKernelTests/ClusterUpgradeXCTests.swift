import CantripCluster
import Foundation
import XCTest

/// The macOS half of cluster-upgrade.test.ts: the same rollouts, step by step.
final class ClusterUpgradeXCTests: XCTestCase {
    private struct Step: Decodable {
        var now: Int64, op: String, facts: [UpgradeFact], state: String, reason: String
        var devices: [String: UpgradeDevice], actions: [UpgradeAction], orders: [String]
    }
    private struct Trace: Decodable { var id: String; var only: String?; var steps: [Step] }
    private struct Fixture: Decodable { var start: Int64, build: UpgradeBuild, timing: UpgradeTiming, traces: [Trace] }

    private func fixture() throws -> Fixture {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path) { dir.deleteLastPathComponent() }
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: dir.appendingPathComponent("Tests/Fixtures/cluster/upgrade.json")))
    }

    func testEveryStepOfARolloutIsTheOneTheWindowsHostTakes() throws {
        let f = try fixture()
        XCTAssertEqual(f.traces.count, 8)
        for trace in f.traces {
            var u = ClusterUpgrade(id: trace.id, build: f.build, only: trace.only, now: f.start)
            for (n, s) in trace.steps.enumerated() {
                switch s.op {
                case "pause": u.pause()
                case "resume": u.resume(now: s.now)
                case "abort": u.abort()
                default: break
                }
                let actions = u.advance(s.facts, now: s.now, timing: f.timing)
                XCTAssertEqual(actions, s.actions, "\(trace.id) step \(n)")
                XCTAssertEqual(u.devices, s.devices, "\(trace.id) step \(n)")
                XCTAssertEqual([u.state.rawValue, u.reason], [s.state, s.reason], "\(trace.id) step \(n)")
                XCTAssertEqual(s.facts.map { u.order(for: $0.id) }, s.orders, "\(trace.id) step \(n)")
            }
        }
    }

    /// Phase 5, item 4.
    func testAVoterIsNotRestartedWithoutAMajorityLeft() {
        func voters(_ up: Int, of all: Int) -> [UpgradeFact] {
            (0..<all).map { UpgradeFact(id: "v\($0)", name: "v\($0)", platform: "macos", coordinator: $0 == 0, voter: true, online: $0 < up, build: "old", date: "", state: "ready", holds: [], idle: true, capabilities: [], checked: true, phase: "fetched", detail: "") }
        }
        XCTAssertNil(ClusterUpgrade.quorumRefusal("v0", voters(1, of: 1)))
        XCTAssertNil(ClusterUpgrade.quorumRefusal("v1", voters(3, of: 3)))
        XCTAssertEqual(ClusterUpgrade.quorumRefusal("v1", voters(2, of: 3)), "Restarting it now would leave 1 of 3 voters, and 2 are needed")
        XCTAssertNotNil(ClusterUpgrade.quorumRefusal("v1", voters(3, of: 5)))
        let build = UpgradeBuild(id: "new", date: "2", digest: "d", platform: "macos")
        var u = ClusterUpgrade(id: "u", build: build, now: 0)
        for n in 0..<20 { XCTAssertEqual(u.advance(voters(2, of: 3), now: Int64(n) * 5000), []) }
        XCTAssertNil(u.active)
        XCTAssertEqual(u.order(for: "v1"), "")
        _ = u.advance(voters(3, of: 3), now: 200_000)
        XCTAssertEqual(u.active, "v1")
        _ = u.advance(voters(3, of: 3), now: 201_000)
        _ = u.advance(voters(3, of: 3), now: 202_000)
        XCTAssertEqual(u.order(for: "v1"), "install")
        // Another one goes while v1 still finishes its turns.
        _ = u.advance(voters(2, of: 3), now: 203_000)
        XCTAssertEqual(u.order(for: "v1"), "fetch")
    }

    func testALinuxMemberSaysWhetherItHasTheBuildAndIsNoProofForAMac() {
        func fact(_ id: String, _ platform: String, build: String = "old", online: Bool = true) -> UpgradeFact {
            UpgradeFact(id: id, name: id, platform: platform, coordinator: id == "a", voter: false, online: online, build: build, date: "", state: "ready", holds: [], idle: true, capabilities: [], checked: true, phase: "", detail: "")
        }
        var u = ClusterUpgrade(id: "u", build: UpgradeBuild(id: "new", date: "2", digest: "d", platform: "macos"), now: 0)
        _ = u.advance([fact("a", "macos"), fact("b", "macos", online: false), fact("n1", "linux"), fact("n2", "linux", build: "new")], now: 0)
        XCTAssertEqual([u.devices["n1"]?.detail, u.devices["n2"]?.detail], ["Update its container image", "It already has this build"])
        XCTAssertEqual([u.devices["n1"]?.step, u.devices["n2"]?.step], [.separate, .separate])
        XCTAssertEqual(u.devices["a"]?.detail, "Waits until another device runs it")
    }

    func testTheKernelKeepsTheRolloutAndTheStateADeviceHadBefore() throws {
        let owner = ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: 1, count: 32)), k = try ClusterKernel(path: ":memory:")
        try k.found(clusterName: "Home", id: "desk-a", name: "Desk A", publicKey: owner.publicKey, capabilities: [], now: 0)
        XCTAssertNil(k.upgrade())
        let build = UpgradeBuild(id: "new", date: "2", digest: "d", platform: "macos"), value = #"{"id":"new","date":"2","digest":"d","platform":"macos"}"#
        XCTAssertThrowsError(try k.setClusterSetting(ClusterUpgrade.key, value: value, baseRevision: 0))
        XCTAssertNil(k.approvedBuild())
        let text = try ClusterText.setting(key: ClusterUpgrade.key, value: value, revision: 1, signerId: "desk-a")
        try k.setClusterSetting(ClusterUpgrade.key, value: value, baseRevision: 0, signerId: "desk-a", signature: ClusterCrypto.sign(text, secretKey: owner.secretKey))
        XCTAssertEqual(k.approvedBuild(), build)
        let u = ClusterUpgrade(id: "u", build: build, now: 5)
        try k.saveUpgrade(u)
        XCTAssertEqual(k.upgrade(), u)
        for prior in ["ready", "cordoned"] {
            try k.apply(.init(.drain, "desk-a"), now: 0)
            XCTAssertEqual(k.device("desk-a")?.state, .drained)
            try k.apply(.init(.trial, "desk-a"), now: 0)
            XCTAssertEqual(k.device("desk-a")?.state, .canary)
            try k.apply(.init(.restore, "desk-a", state: prior), now: 0)
            XCTAssertEqual(k.device("desk-a")?.state.rawValue, prior)
            XCTAssertNil(k.drainDeadline("desk-a"))
        }
    }

    /// A new rollout can begin before a device heard how the last one ended there.
    func testADeviceStillHearsHowARolloutBeforeEndedForIt() throws {
        let k = try ClusterKernel(path: ":memory:"), build = UpgradeBuild(id: "new", date: "2", digest: "d", platform: "macos")
        func order(_ id: String, _ rollout: String, _ phase: String) -> String? { k.upgradeOrder(for: id, rollout: rollout, phase: phase).map { "\($0.rollout.id) \($0.order)" } }
        XCTAssertNil(order("b", "", ""))
        var one = ClusterUpgrade(id: "one", build: build, now: 0)
        one.state = .done
        one.devices = ["b": .init(step: .done, since: 0), "c": .init(step: .failed, since: 0)]
        try k.replaceUpgrade(one)
        XCTAssertEqual(order("b", "one", "restarting"), "one commit")
        XCTAssertNil(order("b", "one", "committed"))
        XCTAssertNil(order("d", "", ""))
        try k.replaceUpgrade(ClusterUpgrade(id: "two", build: build, now: 1))
        XCTAssertEqual(order("b", "one", "restarting"), "one commit")
        XCTAssertEqual(order("c", "one", "restarting"), "one revert")
        XCTAssertEqual(order("b", "one", "committed"), "two ")
        XCTAssertEqual(order("b", "zero", "restarting"), "zero commit")
        // Stopped while a device waited to restart: it is told to let go.
        var two = try XCTUnwrap(k.upgrade())
        two.abort()
        try k.saveUpgrade(two)
        XCTAssertEqual(order("b", "two", "waiting"), "two ")
        XCTAssertNil(order("b", "two", "fetched"))
    }
}
