@testable import CantripCluster
import Foundation
import XCTest

/// Phase 3, item 2: random faults against the code both hosts run (the lease, the seat, the commit of every kernel write
/// and the takeover). Only the store itself, the clock and the network are made up, and everything follows from the seed.
final class ClusterStoreSimulationXCTests: XCTestCase {
    func testAThousandRandomFaultSchedules() throws {
        let env = ProcessInfo.processInfo.environment
        let first = env["CANTRIP_FUZZ_SEED"].flatMap(UInt32.init) ?? 1, count = env["CANTRIP_FUZZ_COUNT"].flatMap(UInt32.init) ?? 1_000
        // Four at a time: each has a world of its own.
        let lock = NSLock()
        var sum = StoreWorld.Tally(), found: [String] = []
        DispatchQueue.concurrentPerform(iterations: 4) { lane in
            for seed in stride(from: first + UInt32(lane), to: first + count, by: 4) where lock.withLock({ found.isEmpty }) {
                do {
                    let w = try StoreWorld(seed: seed, hosts: seed % 2 == 0 ? 3 : 2)
                    try w.run()
                    lock.withLock { sum.add(w.tally); found += w.problems.map { "seed \(seed): \($0)" } }
                } catch { lock.withLock { found.append("seed \(seed): \(error)") } }
            }
        }
        XCTAssertEqual(found, [])
        print("cluster-store simulation: \(count) schedules, \(sum)")
        // It must have been hard enough to mean something.
        XCTAssertGreaterThan(sum.takeovers, Int(count))
        XCTAssertGreaterThan(sum.refusedStale, Int(count) / 20)
        XCTAssertGreaterThan(sum.lostAnswers, Int(count))
        XCTAssertGreaterThan(sum.executed, Int(count) * 5)
    }

    /// The same checks must notice when a rule is missing.
    func testTheSimulationNoticesEachMissingRule() throws {
        for flaw in StoreWorld.Flaw.allCases {
            var found: String?
            for seed in 1...200 where found == nil {
                let w = try StoreWorld(seed: UInt32(seed), hosts: seed % 2 == 0 ? 3 : 2, flaw: flaw)
                try w.run()
                found = w.problems.first.map { "\(flaw), seed \(seed): \($0)" }
            }
            XCTAssertNotNil(found, "nothing noticed: \(flaw)")
            print("cluster-store simulation without a rule: \(found ?? "-")")
        }
    }
}

/// The store as its voters agree on it, and each device's way to it.
final class StoreWorld {
    enum Flaw: CaseIterable {
        /// Writes don't name the epoch in the store.
        case unfencedWrites
        /// A candidate doesn't check what it last saw.
        case blindTake
        /// A lost answer is taken for "nothing happened".
        case trustLostAnswers
        /// Runners obey any epoch, and a coordinator sends before the store has the job.
        case dispatchFirst
    }

    struct Tally: CustomStringConvertible {
        var takeovers = 0, refusedStale = 0, lostAnswers = 0, executed = 0, acknowledged = 0, crashes = 0
        mutating func add(_ o: Tally) {
            takeovers += o.takeovers; refusedStale += o.refusedStale; lostAnswers += o.lostAnswers; executed += o.executed; acknowledged += o.acknowledged; crashes += o.crashes
        }
        var description: String { "\(takeovers) takeovers, \(crashes) crashes, \(lostAnswers) lost answers, \(refusedStale) writes of a deposed coordinator refused, \(acknowledged) writes acknowledged, \(executed) jobs run" }
    }

    final class Host {
        let id: String, key: DeviceKeyPair, place: Bool
        var kernel: ClusterKernel, coordinates = false, seat: CoordinatorSeat!
        /// The coordinator it follows.
        var knows = CoordinatorRank(epoch: 1, holder: "desk-a"), keys: [String: String] = [:]
        var downUntil = 0.0, cutUntil = 0.0, busy = false, nextTick = 0.0
        /// What its own voter had when it was cut off.
        var stale: (row: [StoreValue], seq: Int64)?
        init(_ id: String, _ key: DeviceKeyPair, _ kernel: ClusterKernel, place: Bool) { (self.id, self.key, self.kernel, self.place) = (id, key, kernel, place) }
    }

    struct Lost: Error {}

    /// One device's voter, with everything that can go wrong on the way.
    final class Link: StoreDatabase, @unchecked Sendable {
        unowned let world: StoreWorld, host: Host
        init(_ world: StoreWorld, _ host: Host) { (self.world, self.host) = (world, host) }

        func execute(_ statements: [StoreStatement]) throws -> [Int] {
            if statements[0].sql.contains(StoreWorld.taking) {
                let a = statements[0].args
                world.recorder?.asks(host.id, from: .init(epoch: Int(a[1].int), holder: a[2].string, renew: Int(a[3].int)), at: world.now)
            }
            world.stall(host)
            if world.now < host.cutUntil || world.now < host.downUntil { throw Lost() }
            let r = world.chance()
            if r < 0.03 { throw Lost() } // Never arrived.
            if r < 0.06 { // Arrives after the sender gave up on it.
                world.tally.lostAnswers += 1
                world.late.append((world.now + world.chance() * 12, statements))
                throw Lost()
            }
            let out = try world.apply(statements)
            if r < 0.10 { // It counts, but nobody hears so. Sometimes because the device just died.
                world.tally.lostAnswers += 1
                if r < 0.075 { world.crash(host) }
                throw Lost()
            }
            if out == [1], statements[0].sql.contains(StoreWorld.renewing) { world.recorder?.hears(host.id) }
            return out
        }

        func query(_ s: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
            if world.now < host.downUntil { throw Lost() }
            if agreed {
                world.stall(host)
                if world.now < host.cutUntil || world.chance() < 0.03 { throw Lost() }
            } else if world.now < host.cutUntil, let old = host.stale {
                if s.sql.contains("FROM coordinator") {
                    world.recorder?.looked(host.id, .init(old.row), at: world.now)
                    return [old.row]
                }
                return try world.rows(s).filter { $0[0].int <= old.seq }
            }
            let out = try world.rows(s)
            if s.sql.contains("FROM coordinator") { world.recorder?.looked(host.id, .init(out[0]), at: world.now) }
            return out
        }
    }

    static let taking = "epoch = epoch + 1, holder = ?", renewing = "renew_count = renew_count + 1"

    var now = 0.0, problems: [String] = [], tally = Tally()
    var late: [(at: Double, statements: [StoreStatement])] = []
    private var random: Mulberry32
    private let store: ClusterSQLite, flaw: Flaw?
    let recorder: LeaseRecorder?
    private var hosts: [Host] = [], depth = 0, calm = false
    private var holders: [Int: String] = [:], acknowledged: [String] = [], nextWrite = 0, nextJob = 0
    private var orders: [(at: Double, job: String, epoch: Int)] = [], runnerEpoch = 0, runs: [String: Int] = [:]

    init(seed: UInt32, hosts n: Int, flaw: Flaw? = nil, recorder: LeaseRecorder? = nil) throws {
        (random, self.flaw, store, self.recorder) = (Mulberry32(seed: seed), flaw, try ClusterSQLite(path: ":memory:"), recorder)
        let keys = (1...5).map { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: UInt8($0), count: 32)) }
        let a = try ClusterKernel(path: ":memory:"), sign = { ClusterCrypto.sign($0, secretKey: keys[0].secretKey) }
        try a.found(clusterName: "sim", id: "desk-a", name: "desk-a", publicKey: keys[0].publicKey, capabilities: [], now: 1)
        for (i, id) in ["desk-b", "desk-c", "runner"].enumerated() {
            try a.insert(DeviceRecord(id: id, name: id, publicKey: keys[i + 1].publicKey, tier: .member, roles: [.runner, .executor], state: .ready, owner: false, capabilities: [],
                                      probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
            guard i < n - 1 else { continue }
            var g = try a.grantFor(id, roles: [.coordinator, .runner, .executor], signerId: "desk-a")
            g.signature = sign(try ClusterText.roleGrant(g, clusterId: a.clusterId!))
            try a.grantRoles(g)
        }
        hosts = try (0..<n).map { i in Host(["desk-a", "desk-b", "desk-c"][i], keys[i], i == 0 ? a : try ClusterKernel(path: ":memory:"), place: true) }
        (calm, trustKeys, cluster) = (true, Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.key.publicKey) }), a.clusterId!)
        try a.replicate(KernelStore(Link(self, hosts[0])), me: "desk-a", sign: sign)
        for h in hosts { start(h) }
        hosts[0].coordinates = true
        attach(hosts[0])
        recorder?.begin(hosts.map(\.id), row: .init(try rows(Self.row)[0])) { [unowned self] i in hosts[i].seat.leads ? hosts[i].seat.lease.epoch ?? 0 : 0 }
        calm = false
    }
    static let row = StoreStatement("SELECT epoch, holder, renew_count FROM coordinator WHERE id = 1")
    private var trustKeys: [String: String] = [:], cluster = ""

    func chance() -> Double { calm ? 1 : random.next() }

    private func signer(_ h: Host) -> (String) throws -> String { { ClusterCrypto.sign($0, secretKey: h.key.secretKey) } }
    private func start(_ h: Host) { h.seat = CoordinatorSeat(KernelStore(Link(self, h)), me: h.id, clock: { [unowned self] in now }) }
    private func attach(_ h: Host) {
        let seat = h.seat!
        h.kernel.attach(seat.store, me: h.id, leads: { seat.leads }, sign: signer(h))
    }

    // MARK: The store

    private func value(_ v: StoreValue) -> ClusterSQLite.Value {
        switch v {
        case .text(let s): return .text(s)
        case .int(let n): return .int(n)
        case .null: return .null
        }
    }

    func apply(_ statements: [StoreStatement]) throws -> [Int] {
        recorder?.sync()
        let before = try store.rows("SELECT name FROM sqlite_master WHERE name = 'coordinator'").isEmpty ? nil : store.rows("SELECT * FROM coordinator").first
        let out = try store.transaction {
            try statements.map { s -> Int in
                var (sql, args) = (s.sql, s.args.map(value))
                if flaw == .unfencedWrites, sql.hasPrefix("INSERT INTO entries") { sql = sql.replacingOccurrences(of: KernelStore.mine, with: "(? = ? OR 1)") }
                if flaw == .blindTake, sql.contains("epoch = epoch + 1, holder = ?") { (sql, args) = ("UPDATE coordinator SET holder = ?, renew_count = 0 WHERE id = 1", [args[0]]) }
                let changed = try store.run(sql, args)
                return sql.hasPrefix("CREATE") ? 0 : changed
            }
        }
        if let recorder, statements.count == 1, out == [1] {
            let s = statements[0], after = LeaseRecorder.Row(try rows(Self.row)[0])
            if s.sql.contains(Self.renewing) { recorder.renewed(s.args[1].string, after) }
            if s.sql.contains(Self.taking) { recorder.took(s.args[0].string, after) }
            if s.sql.hasPrefix("INSERT INTO entries"), let body = try JSONSerialization.jsonObject(with: Data(s.args[3].string.utf8)) as? [String: Any] {
                for c in body["changes"] as? [[String: Any]] ?? [] where c["t"] as? String == "jobs" && c["o"] as? String == "put" {
                    recorder.intent(s.args[2].string, (c["r"] as! [String: Any])["id"] as! String, epoch: Int(s.args[1].int))
                }
            }
        }
        if let before, let last = try store.rows("SELECT seq, epoch, holder FROM entries ORDER BY seq DESC LIMIT 1").first, statements.count == 1, statements[0].sql.hasPrefix("INSERT INTO entries") {
            if out == [1] {
                if last["epoch"]!.int != before["epoch"]!.int || last["holder"]!.string != before["holder"]!.string { problems.append("a write of epoch \(last["epoch"]!.int) counted in epoch \(before["epoch"]!.int)") }
            } else if statements[0].args[1].int < before["epoch"]!.int { tally.refusedStale += 1 }
        }
        return out
    }

    func rows(_ s: StoreStatement) throws -> [[StoreValue]] {
        // Columns by name, as the statement lists them.
        let names = s.sql.hasPrefix("SELECT MAX") ? nil : s.sql.dropFirst("SELECT ".count).components(separatedBy: " FROM ")[0].components(separatedBy: ", ")
        return try store.rows(s.sql, s.args.map(value)).map { r in
            (names?.map { r[$0]! } ?? Array(r.values)).map { v in
                switch v {
                case .text(let t): return .text(t)
                case .int(let n): return .int(n)
                case .null: return .null
                }
            }
        }
    }

    // MARK: Time and faults

    /// The world goes on while a device waits, or sleeps in the middle of a step.
    func stall(_ h: Host) {
        guard !calm, depth == 0, chance() < 0.12 else { return }
        depth += 1
        h.busy = true
        try? advance(to: now + chance() * (chance() < 0.3 ? 25 : 3))
        h.busy = false
        depth -= 1
    }

    func crash(_ h: Host) {
        guard !calm, h.downUntil <= now else { return }
        tally.crashes += 1
        h.downUntil = now + 1 + chance() * 25
    }

    private func advance(to end: Double) throws {
        while true {
            let due = hosts.filter { !$0.busy }.min { $0.nextTick < $1.nextTick }
            let next = min(due?.nextTick ?? .infinity, late.map(\.at).min() ?? .infinity, orders.map(\.at).min() ?? .infinity)
            guard next <= end else { now = max(now, end); return }
            now = max(now, next)
            if let i = late.firstIndex(where: { $0.at <= now }) {
                _ = try apply(late.remove(at: i).statements)
            } else if let i = orders.firstIndex(where: { $0.at <= now }) {
                let o = orders.remove(at: i)
                if o.epoch >= runnerEpoch || flaw == .dispatchFirst {
                    runnerEpoch = max(runnerEpoch, o.epoch)
                    runs[o.job, default: 0] += 1
                    tally.executed += 1
                }
                recorder?.delivered(o.job, epoch: o.epoch, ran: runs[o.job] ?? 0, highest: runnerEpoch)
            } else if let h = due, h.nextTick <= now {
                h.nextTick = now + 0.8 + chance() * 0.6
                try tick(h)
            }
        }
    }

    // MARK: What each device does

    private func tick(_ h: Host) throws {
        if now < h.downUntil { return }
        if h.downUntil > 0 { // Back again: only what was on disk is left.
            h.downUntil = 0
            start(h)
            recorder?.restarted(h.id)
            if h.coordinates { attach(h) }
        }
        if !calm, now >= h.cutUntil, chance() < 0.02 {
            h.stale = (try rows(Self.row)[0], try rows(StoreStatement("SELECT MAX(seq) FROM entries")).first?.first?.int ?? 0)
            recorder?.looked(h.id, .init(h.stale!.row), at: nil)
            h.cutUntil = now + chance() * 40
        }
        if !calm, chance() < 0.012 { return crash(h) }
        if h.coordinates {
            if h.seat.hold(epoch: h.kernel.coordinatorEpoch) == .deposed {
                h.keys = h.kernel.coordinatorKeys()
                (h.coordinates, h.kernel) = (false, try ClusterKernel(path: ":memory:"))
                // It follows whoever took over from now on, as far as that one could prove it.
                if let last = holders.max(by: { $0.key < $1.key }), last.value != h.id, last.key > h.knows.epoch { h.knows = CoordinatorRank(epoch: last.key, holder: last.value) }
                return
            }
            if h.seat.leads {
                if flaw != .trustLostAnswers { try? h.kernel.settleStore() }
                try work(h)
            }
            return
        }
        let trust = StoreTrust(clusterId: cluster, rank: h.knows, keys: h.keys.merging([h.knows.holder: trustKeys[h.knows.holder]!]) { $1 }, revoked: [])
        let place = ["desk-a", "desk-b", "desk-c"].firstIndex(of: h.id)
        if case .took(let epoch) = h.seat.watch(h.kernel, trust: trust, place: place) {
            if h.downUntil > now { return }
            let seat = h.seat!
            do {
                try h.kernel.takeOver(seat.store, epoch: epoch, me: (h.id, h.key.publicKey), leads: { seat.leads }, sign: signer(h))
                h.coordinates = true
                seat.succeeded()
                tally.takeovers += 1
            } catch { seat.failed() }
        }
    }

    /// A coordinator that thinks it is one: it acknowledges writes and hands out each job once.
    private func work(_ h: Host) throws {
        let epoch = h.kernel.coordinatorEpoch
        if let other = holders[epoch], other != h.id { problems.append("\(other) and \(h.id) both coordinate in epoch \(epoch)") }
        holders[epoch] = h.id
        if flaw == .trustLostAnswers, let c = h.kernel.committer { c.uncertain = false }
        if chance() < 0.6 {
            nextWrite += 1
            let reason = "w\(nextWrite)"
            if (try? h.kernel.setHold(scope: "cluster", source: "sim", reason: reason, until: nil)) != nil { acknowledged.append(reason); tally.acknowledged += 1 }
        }
        if chance() < 0.4 {
            let known = Set(try h.kernel.db.rows("SELECT id FROM jobs").map { $0["id"]!.string })
            guard let job = (0...nextJob).map({ "job-\($0)" }).first(where: { !known.contains($0) }) else { return }
            if flaw == .dispatchFirst { orders.append((now, job, epoch)) }
            guard (try? h.kernel.startJob("runner", jobId: job)) != nil else { return }
            nextJob = max(nextJob, Int(job.dropFirst(4))! + 1)
            if flaw != .dispatchFirst, chance() > 0.1 { orders.append((now + chance() * 15, job, epoch)) }
        }
        if chance() < 0.03 { try? h.kernel.shortenStore(after: chance() < 0.2 ? 0 : 5, me: h.id, sign: signer(h)) }
    }

    func run(for length: Double = 150, healing: Double = 60) throws {
        try advance(to: length)
        // Everything heals: one coordinator, with all that was ever acknowledged, and equal copies.
        calm = true
        late.removeAll()
        for h in hosts { h.cutUntil = 0; h.downUntil = min(h.downUntil, now + 1); h.nextTick = now + 0.1 }
        try advance(to: now + healing)
        let leaders = hosts.filter { $0.coordinates && $0.seat.leads }
        guard leaders.count == 1, let k = leaders.first?.kernel else { return problems.append("\(leaders.count) coordinators after healing") }
        let have = Set(k.holds(now: 1).map(\.reason))
        for w in acknowledged where !have.contains(w) { problems.append("the acknowledged write \(w) is lost") }
        for (job, n) in runs where n > 1 { problems.append("\(job) ran \(n) times") }
        let digest = try k.contentDigest()
        for h in hosts where !h.coordinates {
            if try h.kernel.contentDigest() != digest { problems.append("\(h.id)'s copy differs") }
        }
    }
}

extension LeaseRecorder.Row {
    init(_ r: [StoreValue]) { self.init(epoch: Int(r[0].int), holder: r[1].string, renew: Int(r[2].int)) }
}
