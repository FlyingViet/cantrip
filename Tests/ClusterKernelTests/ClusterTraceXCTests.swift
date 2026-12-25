@testable import CantripCluster
import Foundation
import XCTest

/// What the lease, the takeover and a pair's promotion really do, written down as the states of `Specs/tla/CoordinatorLease`
/// and `StandbyPromotion`: the gate checks that every step is one the model allows.
final class ClusterTraceXCTests: XCTestCase {
    func testTheLeaseUnderRandomFaults() throws {
        var traces: [[String: Any]] = [], takeovers = 0
        for seed in UInt32(1)...16 {
            let w = try StoreWorld(seed: seed, hosts: seed % 2 == 0 ? 3 : 2, recorder: LeaseRecorder())
            try w.run(for: 60, healing: 30)
            XCTAssertEqual(w.problems, [], "seed \(seed)")
            takeovers += w.tally.takeovers
            traces.append(w.recorder!.trace(seed: seed))
        }
        XCTAssertGreaterThan(takeovers, 16)
        try save(traces, "lease_traces.json")
    }

    func testAPairThatIsSplitPromotedAndHealed() throws {
        var traces: [[String: Any]] = [], seen: [String: Int] = [:]
        for seed in UInt32(1)...24 {
            let p = try PairWorld(seed: seed)
            for _ in 0..<120 { try p.step() }
            traces.append(p.trace(seed: seed))
            for s in p.steps { seen[String((s["action"] as! String).prefix { $0 != "(" }), default: 0] += 1 }
        }
        for action in ["Write", "Revoke", "Copy", "Promote", "Settle", "Command"] { XCTAssertGreaterThan(seen[action] ?? 0, 10, action) }
        try save(traces, "standby_traces.json")
    }

    private func save(_ traces: [[String: Any]], _ name: String) throws {
        let data = try JSONSerialization.data(withJSONObject: ["traces": traces], options: [.sortedKeys])
        guard let dir = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"], !dir.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
    }
}

/// Watches a `StoreWorld`. The store's row and jobs are read from what the store did, and who leads from each device's
/// own lease: nothing here is worked out from the model.
final class LeaseRecorder {
    struct Row: Equatable { var epoch = 0, holder = "none", renew = 0 }
    private struct State { var row = Row(), seen: [Row], ripe: [Bool], yes: [Int], mine: [Int], job: [String: Int] = [:], wire: Set<[String]> = [], ran: [String: Int] = [:], highest = 0 }

    private var devices: [String] = [], now: State!, steps: [(String, State)] = [], jobs: [String] = []
    /// When each device first read the row it reads now, by the world's clock.
    private var since: [(row: Row, at: Double)?] = []
    private var heard: [Bool] = []
    private var leads: (Int) -> Int = { _ in 0 }

    /// The cluster turns its records over to the store: its coordinator has the first epoch.
    func begin(_ ids: [String], row: Row, leads: @escaping (Int) -> Int) {
        let n = ids.count
        (devices, self.leads) = (ids, leads)
        (since, heard) = (Array(repeating: nil, count: n), Array(repeating: false, count: n))
        now = State(seen: Array(repeating: Row(), count: n), ripe: Array(repeating: false, count: n), yes: Array(repeating: 0, count: n), mine: Array(repeating: 0, count: n))
        first = now
        let i = ids.firstIndex(of: row.holder)!
        step("Ripen(\(row.holder))") { $0.ripe[i] = true }
        step("TakeOver(\(row.holder))") { ($0.row, $0.yes[i]) = (row, row.epoch) }
    }
    private var first: State!

    private func step(_ action: String, _ change: (inout State) -> Void) {
        change(&now)
        steps.append((action, now))
    }

    /// Who leads by now, by its own clock.
    func sync() {
        guard now != nil else { return }
        let real = devices.indices.map(leads)
        for i in devices.indices where now.mine[i] != 0 && real[i] != now.mine[i] { step("StepDown(\(devices[i]))") { $0.mine[i] = 0 } }
        for i in devices.indices where real[i] != 0 && (now.mine[i] != real[i] || heard[i]) {
            heard[i] = false
            step("Hold(\(devices[i]))") { ($0.mine[i], $0.yes[i], $0.seen[i], $0.ripe[i]) = (real[i], 0, Row(), false) }
        }
    }

    func restarted(_ id: String) { if let i = devices.firstIndex(of: id) { (since[i], heard[i]) = (nil, false) } }

    /// This device's voter shows it the row; `at` nil when it has it but the device didn't look.
    func looked(_ id: String, _ row: Row, at: Double?) {
        guard now != nil, let i = devices.firstIndex(of: id) else { return }
        sync()
        guard now.mine[i] == 0 else { return }
        if let at, since[i]?.row != row { since[i] = (row, at) }
        if now.seen[i] != row { step("Look(\(id))") { ($0.seen[i], $0.ripe[i]) = (row, false) } }
    }

    /// It asks for the next epoch. It may only after a whole lease in which it saw no change.
    func asks(_ id: String, from row: Row, at: Double) {
        guard let i = devices.firstIndex(of: id), let s = since[i], s.row == row, at - s.at >= CoordinatorLease.length else { return }
        sync()
        if now.mine[i] == 0, !now.ripe[i] { step("Ripen(\(id))") { $0.ripe[i] = true } }
    }

    func renewed(_ id: String, _ row: Row) {
        let i = devices.firstIndex(of: id)!
        step("Renew(\(id))") { ($0.row, $0.yes[i]) = (row, row.epoch) }
    }
    func took(_ id: String, _ row: Row) {
        let i = devices.firstIndex(of: id)!
        step("TakeOver(\(id))") { ($0.row, $0.yes[i]) = (row, row.epoch) }
    }
    func hears(_ id: String) { heard[devices.firstIndex(of: id)!] = true }

    func intent(_ id: String, _ job: String, epoch: Int) {
        if !jobs.contains(job) { jobs.append(job) }
        step("Dispatch(\(id),\(job))") { $0.job[job] = epoch; $0.wire.insert([job, String(epoch)]) }
    }
    func delivered(_ job: String, epoch: Int, ran: Int, highest: Int) {
        sync()
        step("Deliver(\(job),\(epoch))") { $0.wire.remove([job, String(epoch)]); $0.ran[job] = ran; $0.highest = highest }
    }

    func trace(seed: UInt32) -> [String: Any] {
        func json(_ r: Row) -> [Any] { [r.epoch, r.holder, r.renew] }
        func json(_ s: State) -> [String: Any] {
            ["row": json(s.row), "seen": s.seen.map(json), "ripe": s.ripe, "yes": s.yes, "mine": s.mine, "job": jobs.map { s.job[$0] ?? 0 }, "ran": jobs.map { s.ran[$0] ?? 0 },
             "wire": ["set": s.wire.sorted { $0.lexicographicallyPrecedes($1) }.map { [$0[0], Int($0[1])!] as [Any] }], "highest": s.highest]
        }
        return ["spec": "CoordinatorLease", "seed": Int(seed), "ghost": ["stale"], "init": json(first), "steps": steps.map { ["action": $0.0, "state": json($0.1)] },
                "constants": ["Devices": devices, "Jobs": jobs, "MaxEpoch": 1_000, "MaxRenew": 1_000_000]]
    }
}

/// A main device and its standby with their real kernels. Which of them runs, and whether they reach each other, is made up.
final class PairWorld {
    private let ids = ["desk-a", "desk-b"], keys = (1...3).map { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: UInt8($0), count: 32)) }
    private var kernels: [ClusterKernel] = [], random: Mulberry32
    private var up = [true, true], linked = true, written: [Int] = [], obeyed = false, missed = false
    private var kept: [Set<Int>] = [[], []], phone: (epoch: Int, revoked: [RevokedKey])?
    private var runner = CoordinatorRank(epoch: 1, holder: "desk-a")
    private(set) var steps: [[String: Any]] = []
    private var first: [String: Any] = [:]

    init(seed: UInt32) throws {
        random = Mulberry32(seed: seed)
        let a = try ClusterKernel(path: ":memory:")
        try a.found(clusterName: "pair", id: "desk-a", name: "desk-a", publicKey: keys[0].publicKey, capabilities: [], now: 1)
        for (i, id) in ["desk-b", "desk-c"].enumerated() {
            try a.insert(DeviceRecord(id: id, name: id, publicKey: keys[i + 1].publicKey, tier: .member, roles: [.runner, .executor], state: .ready, owner: false, capabilities: [],
                                      probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
        }
        var g = try a.grantFor("desk-b", roles: [.coordinator, .runner, .executor], signerId: "desk-a")
        g.signature = try sign(0)(ClusterText.roleGrant(g, clusterId: a.clusterId!))
        try a.grantRoles(g)
        try a.setStandby("desk-b")
        kernels = [a, try ClusterKernel(path: ":memory:")]
        try copy(from: 0)
        first = state()
    }

    private func sign(_ i: Int) -> (String) throws -> String { { [keys] in ClusterCrypto.sign($0, secretKey: keys[i].secretKey) } }
    private func holds(_ i: Int) -> Set<Int> { Set(kernels[i].holds(now: 1).compactMap { Int($0.reason) }) }
    private func gone(_ i: Int) -> Bool { kernels[i].isKeyRevoked(keys[2].publicKey) }
    private func coordinates(_ i: Int) -> Bool { up[i] && kernels[i].coordinatorId == ids[i] }

    private func copy(from i: Int) throws {
        try kernels[i].setLogging(true)
        try kernels[1 - i].apply(try XCTUnwrap(try kernels[i].copy(after: kernels[1 - i].copied)))
    }

    private func state() -> [String: Any] {
        func set(_ s: Set<Int>) -> [String: Any] { ["set": s.sorted()] }
        return ["epoch": kernels.map(\.coordinatorEpoch), "holder": kernels.map { ids.firstIndex(of: $0.coordinatorId ?? "")! + 1 }, "up": up, "linked": linked, "kernel": [0, 1].map { set(holds($0)) },
                "snapshot": kept.map(set), "written": set(Set(written)), "revoked": [gone(0), gone(1)], "phone": phone != nil,
                "runner": [runner.epoch, ids.firstIndex(of: runner.holder)! + 1], "obeyed": obeyed, "missed": missed]
    }
    private func record(_ action: String) { steps.append(["action": action, "state": state()]) }

    func step() throws {
        let i = random.next() < 0.5 ? 0 : 1, o = 1 - i, k = kernels[i], d = i + 1
        // Seen again: the lower one steps down at once, before anything else happens between them.
        if linked, up[0], up[1], random.next() < 0.6 {
            for (lower, higher) in [(0, 1), (1, 0)] where kernels[lower].coordinatorId == ids[lower] && kernels[higher].coordinatorId == ids[higher] {
                if try settle(lower, higher) { return record("Settle(\(lower + 1))") }
            }
        }
        switch random.next() {
        case ..<0.25 where coordinates(i) && written.count < 40:
            _ = try k.setHold(scope: "cluster", source: "person", reason: String(written.count + 1), until: nil)
            written.append(written.count + 1)
            record("Write(\(d))")
        case ..<0.30 where coordinates(i) && phone == nil:
            let text = try ClusterText.removal(deviceId: "desk-c", publicKey: keys[2].publicKey, epoch: k.epoch, signerId: ids[i], lost: true)
            try k.remove("desk-c", signerId: ids[i], signature: try sign(i)(text), lost: true, now: 5)
            phone = (k.epoch, k.revocations())
            record("Revoke(\(d))")
        case ..<0.50 where coordinates(i) && up[o] && linked && kernels[o].copied != nil && kernels[o].rank == k.rank:
            try copy(from: i)
            record("Copy(\(d))")
        case ..<0.60:
            up[i].toggle()
            record(up[i] ? "Return(\(d))" : "Fail(\(d))")
        case ..<0.70:
            linked.toggle()
            record("Link")
        case ..<0.85 where up[i] && k.coordinatorId != ids[i] && !(linked && up[o]):
            var p = try k.promotionFor(ids[i], signerId: ids[i], knows: phone, now: 10)
            p.signature = try sign(i)(ClusterText.promotion(p))
            try k.promote(p, me: (ids[i], keys[i].publicKey), now: 10, sign: sign(i))
            missed = missed || (phone != nil && !gone(i))
            record("Promote(\(d))")
        default:
            guard coordinates(i) else { return }
            // A runner that either of them reaches: it obeys the one it follows, or a newer one that proves it.
            let c = try k.leaderClaim(nonce: "q", sign: sign(i)), rank = k.rank
            if rank != runner, refusal(c, rank: runner) == nil {
                obeyed = obeyed || rank < runner
                runner = rank
            }
            record("Command(\(d))")
        }
    }

    private func refusal(_ c: LeaderClaim, rank: CoordinatorRank) -> String? {
        ClusterSuccession.refusal(c, clusterId: kernels[0].clusterId ?? "", nonce: "q", rank: rank, trusted: ["desk-a": keys[0].publicKey], revoked: [])
    }

    /// As `stepDown` does it: the proof, the review copy, and then a copy of the other one's records.
    private func settle(_ i: Int, _ o: Int) throws -> Bool {
        let claim = try kernels[o].leaderClaim(nonce: "q", sign: sign(o))
        guard refusal(claim, rank: kernels[i].rank) == nil else { return false }
        let body = try kernels[i].divergence(since: claim).body
        // What the owner can read there and the winner doesn't have.
        let rows = (body["changes"] as? [[String: Any]])?.filter { $0["o"] as? String == "put" }.map { ($0["t"] as! String, $0["r"] as! [String: Any]) }
            ?? (body["tables"] as! [String: [[String: Any]]]).flatMap { t, all in all.map { (t, $0) } }
        for (table, row) in rows {
            if table == "holds", let n = (row["reason"] as? String).flatMap(Int.init), !holds(o).contains(n) { kept[i].insert(n) }
            if table == "revoked_keys", row["public_key"] as? String == keys[2].publicKey, !gone(o) { kept[i].insert(0) }
        }
        kernels[i] = try ClusterKernel(path: ":memory:")
        try copy(from: o)
        return true
    }

    func trace(seed: UInt32) -> [String: Any] {
        ["spec": "StandbyPromotion", "seed": Int(seed), "ghost": [String](), "init": first, "steps": steps, "constants": ["MaxEpoch": 1_000, "Writes": Array(1...40)]]
    }
}
