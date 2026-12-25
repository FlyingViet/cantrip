import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// A tab whose devices are lost at random and come back late, against the main device's real relay routes, kept copies and
/// kernel. Each step is written down as a state of `Specs/tla/SessionOwnership`; the gate checks that the model allows it.
/// Made up here: when a device is lost, and what it does on its own (its last step, and acting once it was allowed to).
@MainActor
final class ClusterRecoveryTraceXCTests: XCTestCase {
    func testALostDevicesTabGoesOnFromItsLastCopy() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        var members: [TestCluster.Member] = []
        for name in ["desk-b", "desk-c", "desk-d"] { members.append(try await cluster.join(name)) }
        var traces: [[String: Any]] = [], seen: [String: Int] = [:], refused = 0, overtaken = 0
        for seed in UInt32(1)...12 {
            let world = try await RecoveryWorld(seed: seed, cluster: cluster, members: members)
            for _ in 0..<90 { try await world.step() }
            world.end()
            traces.append(world.trace())
            refused += world.refused
            overtaken += world.overtaken
            for s in world.steps { seen[String((s["action"] as! String).prefix { $0 != "(" }), default: 0] += 1 }
        }
        for action in ["Intend", "Act", "Confirm", "Append", "Ship", "Recover", "SkipKnown", "Refused"] { XCTAssertGreaterThan(seen[action] ?? 0, 10, action) }
        XCTAssertGreaterThan(refused, 30, "what lost devices still asked for")
        XCTAssertGreaterThan(overtaken, 5, "copies that arrived just too late")
        guard let dir = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !dir.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["traces": traces], options: [.sortedKeys]).write(to: URL(fileURLWithPath: dir).appendingPathComponent("recovery_traces.json"))
    }
}

@MainActor
private final class RecoveryWorld {
    private let names = ["a", "b", "c"], last = 8, seed: UInt32
    private let host: ClusterHost, relay = ClusterRelay(), members: [TestCluster.Member], ids: [String], tab = UUID()
    private var random: Mulberry32
    // What each device knows by itself: the epoch it was given, its last finished step, and the step it was allowed to act for.
    private var has = [1, 0, 0], at = [0, 0, 0], may = [0, 0, 0]
    private var record: [String?] = [nil, nil, nil]
    private var acted: [Int], heard = 0
    /// A copy on its way: who sends it, and as which move.
    private var sending: (device: Int, epoch: Int, move: String)?
    private(set) var steps: [[String: Any]] = [], refused = 0, overtaken = 0
    private var first: [String: Any] = [:]

    init(seed: UInt32, cluster: TestCluster, members: [TestCluster.Member]) async throws {
        (self.seed, random, host, self.members) = (seed, Mulberry32(seed: seed), cluster.host, members)
        ids = try members.map { try XCTUnwrap($0.agent.membership).deviceId }
        acted = Array(repeating: 0, count: last)
        relay.host = host
        let to = ids[0], id = tab.uuidString
        let epoch = host.withKernel { try? $0.moveSession(id, from: $0.coordinatorId!, to: to, epoch: 0) } ?? nil
        XCTAssertEqual(epoch, 1)
        try await begin(0)
        try await commit()
        first = state()
    }

    func end() { TabShips.remove(tab, host: host, relay: relay) }

    private func key(_ step: Int) -> String { OutsideActions.key(tab, "git push origin step-\(step)") }
    private func text(_ step: Int) -> Data { Data("step \(step)".utf8) }

    /// The step the main device's copy has, read from the copy itself.
    private var shipped: Int {
        guard let ship = TabShips.load(tab, host: host) else { return 0 }
        return (0...last).first { SHA256.hash(data: text($0)).map { String(format: "%02x", $0) }.joined() == ship.tab } ?? -1
    }

    private func state() -> [String: Any] {
        let id = tab.uuidString, (row, all) = host.withKernel { ($0.session(id), $0.intents(id)) }!
        let intent = (1...last).map { step -> String in
            let states = Set(all.filter { $0.key == key(step) }.map(\.state))
            return states.contains("unknown") ? "unknown" : !states.isDisjoint(with: ["done", "known"]) ? "done" : states.contains("open") ? "open" : "none"
        }
        return ["owner": names[ids.firstIndex(of: row.deviceId)!], "epoch": row.epoch, "has": has, "at": at, "shipped": shipped, "log": heard, "intent": intent, "may": may, "acted": acted]
    }
    private func wrote(_ action: String, _ i: Int) { steps.append(["action": "\(action)(\(names[i]))", "state": state()]) }

    /// It is told that the tab isn't its own any more, and lets go.
    private func lets(_ i: Int) {
        refused += 1
        has[i] = 0
        wrote("Refused", i)
    }

    private func intent(_ i: Int, _ body: [String: Any]) async throws -> (status: Int, json: [String: Any]) {
        try await members[i].ask(relay, "relay/intent", body.merging(["session": tab.uuidString]) { $1 })
    }
    private func ship(_ i: Int, _ body: [String: Any]) async throws -> (status: Int, json: [String: Any]) {
        try await members[i].ask(relay, "relay/ship", body.merging(["id": tab.uuidString]) { $1 })
    }

    private func begin(_ i: Int) async throws {
        let place = try await ship(i, ["op": "begin", "epoch": has[i]])
        guard place.status == 200 else {
            XCTAssertEqual(place.json["code"] as? String, "stale-session")
            return lets(i)
        }
        sending = (i, has[i], try XCTUnwrap(place.json["move"] as? String))
    }
    private func commit() async throws {
        guard let s = sending else { return }
        sending = nil
        let file = ClusterRunner.file(s.move, "tab"), before = shipped
        try PrivateFile.write(text(at[s.device]), to: file)
        // Sometimes the tab goes on elsewhere just as its copy arrives.
        let meanwhile = random.next() < 0.3 ? plan() : nil, lost = Lost()
        TabShips.at = { stage, _ in if stage == .keeping { lost.epoch = meanwhile?.recover() } }
        defer { TabShips.at = nil }
        let kept = try await ship(s.device, ["op": "commit", "epoch": s.epoch, "move": s.move, "tab": try ClusterRunner.hash(file), "running": true])
        if let meanwhile, let epoch = lost.epoch { overtaken += 1; went(meanwhile, epoch) }
        guard kept.status == 200 else {
            XCTAssertEqual(kept.json["code"] as? String, "stale-session")
            XCTAssertEqual(shipped, before, "the copy the tab went on from stays")
            if has[s.device] == s.epoch { lets(s.device) } else { refused += 1 }
            return
        }
        wrote("Ship", s.device)
    }

    func step() async throws {
        let holders = names.indices.filter { has[$0] != 0 }
        let i = holders[min(holders.count - 1, Int(random.next() * Double(holders.count)))], next = at[i] + 1
        switch random.next() {
        case ..<0.40:
            if may[i] != 0 { // It was allowed to; nothing tells it to stop any more.
                acted[may[i] - 1] += 1
                (at[i], may[i]) = (may[i], 0)
                return wrote("Act", i)
            }
            guard next <= last else { return }
            let record = UUID().uuidString
            let answer = try await intent(i, ["op": "begin", "id": record, "epoch": has[i], "kind": "git-push", "key": key(next)])
            guard answer.status == 200 else {
                XCTAssertEqual(answer.json["code"] as? String, "stale-session")
                return lets(i)
            }
            guard answer.json["earlier"] == nil else {
                // It may have happened already: the tab asks, is told no, and goes past it.
                _ = try await intent(i, ["op": "finish", "id": record, "state": "failed"])
                (at[i], self.record[i]) = (next, nil)
                return wrote("SkipKnown", i)
            }
            (may[i], self.record[i]) = (next, record)
            wrote("Intend", i)
        case ..<0.55:
            guard let done = record[i], may[i] == 0 else { return }
            record[i] = nil
            if try await intent(i, ["op": "finish", "id": done, "state": "done"]).status == 200 { wrote("Confirm", i) } else { refused += 1 }
        case ..<0.70:
            guard at[i] > 0 else { return }
            guard TabMoves.takes(tab, from: ids[i], epoch: has[i], host) else { return lets(i) }
            heard = at[i]
            wrote("Append", i)
        case ..<0.90:
            if sending == nil { try await begin(i) } else { try await commit() }
        default:
            // Its device was silent for too long: another one goes on, from the copy the lost one sent while the tab was its own.
            guard let p = plan() else { return }
            went(p, try XCTUnwrap(p.recover()))
        }
    }

    private struct Recovery { var to: Int, from: Int, recover: @Sendable () -> Int? }
    private final class Lost: @unchecked Sendable { var epoch: Int? }

    private func plan() -> Recovery? {
        let id = tab.uuidString, row = host.withKernel { $0.session(id) }!, lost = ids.firstIndex(of: row.deviceId)!
        guard let copy = TabShips.load(tab, of: row, host: host) else { return nil }
        let to = (lost + (random.next() < 0.5 ? 1 : 2)) % 3, target = ids[to], host = host
        return Recovery(to: to, from: shipped) { host.withKernel { try? $0.recoverSession(id, from: row.deviceId, to: target, epoch: row.epoch, shippedAt: copy.at) } ?? nil }
    }
    private func went(_ p: Recovery, _ epoch: Int) {
        (has[p.to], at[p.to], may[p.to], record[p.to]) = (epoch, p.from, 0, nil)
        wrote("Recover", p.to)
    }

    func trace() -> [String: Any] {
        ["spec": "SessionOwnership", "seed": Int(seed), "ghost": ["stale", "behind"], "init": first, "steps": steps, "constants": ["MaxEpoch": 1_000, "MaxStep": last]]
    }
}
