@testable import CantripCluster
import Foundation
import Network
import XCTest

/// A store without voters: it does what a majority would, and nothing is ever lost unless a test says so.
final class MemoryStore: StoreDatabase, @unchecked Sendable {
    struct Down: Error {}
    private let db = try! ClusterSQLite(path: ":memory:")
    /// Answers nobody hears: the next write counts and fails anyway.
    var loseAnswers = 0, down = false
    /// Keeps the writes to send them again later.
    var record = false, recorded: [[StoreStatement]] = []
    /// Writes are on their way and nobody has heard of them yet.
    var hold = false

    private func value(_ v: StoreValue) -> ClusterSQLite.Value {
        switch v {
        case .text(let s): return .text(s)
        case .int(let n): return .int(n)
        case .null: return .null
        }
    }
    func execute(_ statements: [StoreStatement]) throws -> [Int] {
        if down { throw Down() }
        if record { recorded.append(statements) }
        if hold { throw Down() }
        let out = try db.transaction { try statements.map { try db.run($0.sql, $0.args.map(value)) } }
        if loseAnswers > 0 { loseAnswers -= 1; throw Down() }
        return out
    }
    func query(_ s: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
        if down, agreed { throw Down() }
        let names = s.sql.hasPrefix("SELECT MAX") ? nil : s.sql.dropFirst("SELECT ".count).components(separatedBy: " FROM ")[0].components(separatedBy: ", ")
        return try db.rows(s.sql, s.args.map(value)).map { r in
            (names?.map { r[$0]! } ?? Array(r.values)).map { v in
                switch v {
                case .text(let t): return .text(t)
                case .int(let n): return .int(n)
                case .null: return .null
                }
            }
        }
    }
}

/// A voter that gives one answer to everything.
private final class StubVoter: @unchecked Sendable {
    private let listener: NWListener, queue = DispatchQueue(label: "stub-voter")
    private let status: Int, body: String, first: (body: String, times: Int), firstStatus: Int, delay: Double
    private var count = 0
    /// How often it was asked.
    var asked: Int { queue.sync { count } }

    /// It says `first` that many times before it says `body`.
    init(_ status: Int, _ body: String, first: (String, Int) = ("", 0), firstStatus: Int = 200, delay: Double = 0) throws {
        (self.status, self.body, self.first, self.firstStatus, self.delay) = (status, body, first, firstStatus, delay)
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: p)
    }
    func start() throws -> RqliteDatabase {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [self] c in c.start(queue: queue); read(c, Data()) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else { throw URLError(.cannotConnectToHost) }
        return RqliteDatabase(port: Int(port.rawValue), password: "p")
    }
    func stop() { listener.cancel() }
    /// Answers once the whole request is here.
    private func read(_ c: NWConnection, _ had: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, done, error in
            let all = had + (data ?? Data()), parts = String(decoding: all, as: UTF8.self).components(separatedBy: "\r\n\r\n")
            let length = parts[0].lowercased().components(separatedBy: "content-length: ").dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
            guard parts.count > 1, parts[1].utf8.count >= length else { return done || error != nil ? c.cancel() : read(c, all) }
            count += 1
            let (status, body) = count <= first.times ? (firstStatus, first.body) : (self.status, self.body)
            let reply = "HTTP/1.1 \(status) X\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            queue.asyncAfter(deadline: .now() + delay) { c.send(content: Data(reply.utf8), completion: .contentProcessed { _ in c.cancel() }) } // check:allow-timer: a slow store
        }
    }
}

/// The rules around a lease that changes hands, one at a time. The simulation runs them together.
final class ClusterStoreXCTests: XCTestCase {
    private let keys = (1...3).map { ClusterCrypto.generateDeviceKey(seed: [UInt8](repeating: UInt8($0), count: 32)) }
    private let ids = ["desk-a", "desk-b", "desk-c"]
    private var now = 0.0

    private func sign(_ i: Int) -> (String) throws -> String { let key = keys[i].secretKey; return { ClusterCrypto.sign($0, secretKey: key) } }

    private func cluster() throws -> (ClusterKernel, MemoryStore, KernelStore) {
        let k = try ClusterKernel(path: ":memory:"), m = MemoryStore(), s = KernelStore(m)
        try k.found(clusterName: "t", id: ids[0], name: ids[0], publicKey: keys[0].publicKey, capabilities: [], now: 1)
        for i in 1...2 {
            try k.insert(DeviceRecord(id: ids[i], name: ids[i], publicKey: keys[i].publicKey, tier: .member, roles: [.runner], state: .ready, owner: false, capabilities: [],
                                      probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
            var g = try k.grantFor(ids[i], roles: [.coordinator, .runner], signerId: ids[0])
            g.signature = try sign(0)(ClusterText.roleGrant(g, clusterId: k.clusterId!))
            try k.grantRoles(g)
        }
        try k.setStandby(ids[1])
        try k.replicate(s, me: ids[0], sign: sign(0))
        k.attach(s, me: ids[0], leads: { true }, sign: sign(0))
        return (k, m, s)
    }
    private func trust(_ k: ClusterKernel) -> StoreTrust { StoreTrust(clusterId: k.clusterId!, rank: CoordinatorRank(epoch: 1, holder: ids[0]), keys: [ids[0]: keys[0].publicKey], revoked: []) }
    private func copy(_ s: KernelStore, _ t: StoreTrust) throws -> ClusterKernel {
        let c = try ClusterKernel(path: ":memory:")
        try c.follow(s, trust: t)
        return c
    }
    private func seat(_ s: KernelStore, _ i: Int) -> CoordinatorSeat { CoordinatorSeat(s, me: ids[i], clock: { [unowned self] in now }) }

    /// A voter that hides the newest entries can't make a device that knows better go on from old records.
    func testACopyThatIsBehindWhatTheDeviceKnowsNeverCounts() throws {
        let (k, _, s) = try cluster(), t = trust(k), c = seat(s, 2)
        let later = StoreTrust(clusterId: t.clusterId, rank: CoordinatorRank(epoch: 2, holder: ids[1]), keys: t.keys, revoked: [])
        let old = try copy(s, later)
        XCTAssertFalse(old.isCurrent(later))
        for _ in 0..<40 { now += 1; if case .took = c.watch(old, trust: later, place: 0) { return XCTFail("took over with old records") } }
    }

    /// One that joined under the second coordinator knows only that one's key.
    func testANewVoterReadsALogThatStartsWithItsOwnCoordinator() throws {
        let (k, _, s) = try cluster(), t = trust(k), b = try copy(s, t)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        let new = StoreTrust(clusterId: t.clusterId, rank: b.rank, keys: [ids[1]: keys[1].publicKey], revoked: [])
        XCTAssertThrowsError(try copy(s, new))
        try b.shortenStore(me: ids[1], sign: sign(1))
        XCTAssertEqual(try copy(s, new).contentDigest(), try b.contentDigest())
        XCTAssertEqual(try copy(s, t).contentDigest(), try b.contentDigest())
    }

    /// The device in between got the lease and died before its first entry, so the founder goes on. It has no grant from anyone.
    func testTheFounderGoesOnAfterADeviceThatNeverWrote() throws {
        let (k, _, s) = try cluster(), t = trust(k)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        XCTAssertThrowsError(try k.setHold(scope: "cluster", source: "t", reason: "late", until: nil))
        let mine = try copy(s, t), other = try copy(s, t)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[0]))
        try mine.takeOver(s, epoch: 3, me: (ids[0], keys[0].publicKey), leads: { true }, sign: sign(0))
        XCTAssertEqual(mine.coordinatorEpoch, 3)
        XCTAssertEqual(mine.standbyId, ids[1], "the tabs' standby stays")
        try mine.setHold(scope: "cluster", source: "t", reason: "after", until: nil)
        try other.follow(s, trust: t)
        XCTAssertEqual(try other.contentDigest(), try mine.contentDigest(), "the others accept it")
        // Any other device still needs the owner's word.
        let stranger = try copy(s, t)
        try stranger.db.run("DELETE FROM role_grants WHERE device_id = 'desk-b'")
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        XCTAssertThrowsError(try stranger.takeOver(s, epoch: 4, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))) { XCTAssertEqual(($0 as? ClusterError)?.code, "no-grant") }
    }

    func testADeviceThatCannotTakeOverLetsAnotherOne() throws {
        let (k, _, s) = try cluster(), t = trust(k)
        let b = seat(s, 1), c = seat(s, 2), copyB = try copy(s, t), copyC = try copy(s, t)
        var took: Double?
        while took == nil, now < 90 {
            now += 1
            if case .took = b.watch(copyB, trust: t, place: 0) { b.failed() } // Its disk is full, say.
            if case .took(let epoch) = c.watch(copyC, trust: t, place: 1) {
                try copyC.takeOver(s, epoch: epoch, me: (ids[2], keys[2].publicKey), leads: { c.leads }, sign: sign(2))
                c.succeeded()
                took = now
            }
        }
        XCTAssertNotNil(took, "the cluster stayed without a coordinator")
        XCTAssertLessThan(took ?? 99, 30)
        XCTAssertEqual(try s.row()?.holder, ids[2])
        XCTAssertFalse(b.leads)
    }

    /// Its copy can't be used, so it must not keep the lease from a device whose copy is good.
    func testADeviceWhoseCopyIsBadLetsAnotherOneTakeOver() throws {
        final class Damaged: StoreDatabase, @unchecked Sendable {
            let real: MemoryStore, next: () -> Int64
            init(_ real: MemoryStore, _ next: @escaping () -> Int64) { (self.real, self.next) = (real, next) }
            func execute(_ s: [StoreStatement]) throws -> [Int] { try real.execute(s) }
            func query(_ s: StoreStatement, agreed: Bool) throws -> [[StoreValue]] {
                agreed && s.sql.contains("FROM entries WHERE") ? [[.int(next()), .int(1), .text("desk-a"), .text("{}"), .text("x"), .text("x")]] : try real.query(s, agreed: agreed)
            }
        }
        let (k, m, s) = try cluster(), t = trust(k), copyB = try copy(s, t), copyC = try copy(s, t), c = seat(s, 2), b = seat(KernelStore(Damaged(m) { copyB.storeSeq + 1 }), 1)
        var took: Double?, said = Set<String>()
        while took == nil, now < 90 {
            now += 1
            if case .took = b.watch(copyB, trust: t, place: 0) { return XCTFail("took over with a copy it can't use") }
            if let p = b.problem { said.insert(p) }
            if case .took = c.watch(copyC, trust: t, place: 1) { took = now }
        }
        XCTAssertLessThan(took ?? 99, 45)
        XCTAssertTrue(said.contains { $0.contains("doesn't belong there") }, "\(said)")
        XCTAssertFalse(b.leads)
    }

    /// A voter holds the log, and may only withhold it.
    func testWhatAVoterWroteItselfIsIgnored() throws {
        let (k, m, s) = try cluster(), t = trust(k), honest = try copy(s, t)
        try k.setHold(scope: "cluster", source: "t", reason: "real", until: nil)
        var e = try XCTUnwrap(s.entries(after: honest.storeSeq, agreed: true).first)
        e.body = e.body.replacingOccurrences(of: "real", with: "fake")
        let forged = try sign(1)(StoreEntry.text(cluster: t.clusterId, kind: "entry", seq: e.seq, epoch: e.epoch, holder: e.holder, body: e.body, prev: e.prev))
        for change in [StoreStatement("UPDATE entries SET body = ?", [.text(e.body)]), StoreStatement("UPDATE entries SET signature = ?", [.text(forged)]), StoreStatement("UPDATE entries SET holder = 'desk-b', epoch = 2")] {
            _ = try m.execute([change])
            XCTAssertThrowsError(try honest.follow(s, trust: t)) { XCTAssertEqual(($0 as? ClusterError)?.code, "bad-entry") }
            XCTAssertEqual(honest.holds(now: 1).count, 0)
        }
        _ = try m.execute([StoreStatement("UPDATE base SET body = replace(body, 'desk-c', 'desk-x')")])
        XCTAssertThrowsError(try copy(s, t)) { XCTAssertEqual(($0 as? ClusterError)?.code, "bad-entry") }
    }

    /// Only an owner's promotion says that the last coordinator is gone; its tabs keep their grace period otherwise.
    func testAnAutomaticTakeoverDoesNotDeclareTheLastOneGone() throws {
        let (k, _, s) = try cluster(), t = trust(k), b = try copy(s, t)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        XCTAssertNil(b.deposedId)
        XCTAssertEqual(b.standbyId, ids[0])
    }

    func testOnlyTheLastCoordinatorGoesOnFromAClosedStore() throws {
        // Closed, and the answer got lost.
        let (k, m, s) = try cluster(), a = seat(s, 0)
        XCTAssertEqual(a.hold(epoch: 1), .none)
        m.loseAnswers = 1
        XCTAssertThrowsError(try k.unreplicate(me: ids[0]))
        XCTAssertTrue(k.isReplicated)
        now = 5
        XCTAssertEqual(a.hold(epoch: 1), .closed)
        try k.unreplicate(me: ids[0], closed: true)
        XCTAssertFalse(k.isReplicated)
        m.down = true
        try k.setHold(scope: "cluster", source: "t", reason: "alone", until: nil)

        // Another took over first and closed it later: the first one must step down instead.
        let (k2, _, s2) = try cluster(), t2 = trust(k2), old = seat(s2, 0), b = try copy(s2, t2)
        now = 0
        XCTAssertEqual(old.hold(epoch: 1), .none)
        XCTAssertTrue(try s2.take(from: s2.row()!, holder: ids[1]))
        try b.takeOver(s2, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        try b.unreplicate(me: ids[1])
        now = 5
        XCTAssertEqual(old.hold(epoch: 1), .deposed)
        XCTAssertFalse(old.leads)
    }

    /// A voter can write the lease itself. Without the coordinator's signature that never ends the voting.
    func testAVoterCannotCloseTheStore() throws {
        let (k, m, s) = try cluster(), a = seat(s, 0), t = trust(k)
        XCTAssertEqual(a.hold(epoch: 1), .none)
        let close = StoreStatement("UPDATE coordinator SET epoch = epoch + 1, holder = ''")
        func forged() throws -> StoreStatement {
            let text = try StoreEntry.text(cluster: t.clusterId, kind: "close", seq: k.storeSeq, epoch: 1, holder: ids[0], body: "{}", prev: k.storeHash)
            return StoreStatement("INSERT OR REPLACE INTO base VALUES (2, ?, 1, 'desk-a', '{}', ?, ?)", [.int(k.storeSeq), .text(k.storeHash), .text(try sign(2)(text))])
        }
        for write in [{ [close] }, { [try forged(), close] }] as [() throws -> [StoreStatement]] {
            _ = try m.execute(write())
            now += 5
            XCTAssertEqual(a.hold(epoch: 1), .closed)
            XCTAssertThrowsError(try k.unreplicate(me: ids[0], closed: true)) { XCTAssertEqual(($0 as? ClusterError)?.code, "not-closed") }
            XCTAssertTrue(k.isReplicated)
            XCTAssertEqual(a.hold(epoch: 1), .none)
            XCTAssertTrue(a.leads, "it goes on")
            try k.setHold(scope: "cluster", source: "t", reason: "after", until: nil)
        }
        // Another device coordinated in between and wrote: its records stay.
        let b = try copy(s, t)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        _ = try m.execute([StoreStatement("UPDATE coordinator SET holder = ''")])
        try s.reopen(epoch: 1, holder: ids[0])
        XCTAssertEqual(try s.row()?.holder, "")
    }

    /// A voter may keep the newest entries to itself. The one that takes over heard of a removal all the same.
    func testARemovalThatAVoterKeptBackStillCounts() throws {
        let (k, _, s) = try cluster(), t = trust(k), b = try copy(s, t)
        try b.setMeta("voters.want", ClusterKernel.json(ids))
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), revoked: [keys[2].publicKey], leads: { true }, sign: sign(1))
        XCTAssertTrue(b.isKeyRevoked(keys[2].publicKey))
        XCTAssertEqual(b.device(ids[2])?.state, .removed)
        XCTAssertEqual(b.wantedVoters, [], "two can't vote")
        let other = try copy(s, t)
        XCTAssertTrue(other.isKeyRevoked(keys[2].publicKey), "the others hear it from the store")
        let gone = try copy(s, t)
        XCTAssertThrowsError(try gone.takeOver(s, epoch: 3, me: (ids[0], keys[0].publicKey), revoked: [keys[0].publicKey], leads: { true }, sign: sign(0)))
    }

    /// A stolen witness must not go on getting the records.
    func testARemovedDeviceVotesNoMore() throws {
        func node(_ id: String) -> VoterNode { VoterNode(id: id, address: "\(id):7788", cert: "") }
        for (voters, left) in [(ids, []), (ids + ["x", "y"], ["desk-a", "desk-b", "x", "y"]), (["desk-a", "desk-b", "x"], ["desk-a", "desk-b", "x"])] {
            let (k, _, _) = try cluster()
            try k.setMeta("voters.want", ClusterKernel.json(voters))
            try k.savePlan(VoterPlan(generation: 1, nodes: (ids + (voters.contains("y") ? ["x", "y"] : [])).map(node), password: "", signerId: "desk-a"))
            for id in ["x", "y"] {
                try k.insert(DeviceRecord(id: id, name: id, publicKey: "key-\(id)", tier: .witness, roles: [.voter], state: .ready, owner: false, capabilities: [], probeJSON: "{}", signins: [:], proto: 1, joinedAt: 2, lastSeen: 2))
            }
            XCTAssertEqual(k.goneVoters, [])
            let text = try ClusterText.removal(deviceId: ids[2], publicKey: keys[2].publicKey, epoch: k.epoch, signerId: ids[0], lost: true)
            try k.remove(ids[2], signerId: ids[0], signature: sign(0)(text), lost: true, now: 5)
            XCTAssertEqual(k.wantedVoters, left)
            XCTAssertEqual(k.goneVoters, [ids[2]])
            let next = VoterChange.next(wanted: k.wantedVoters, plan: k.voterPlan, replicated: true, reports: [:], gone: k.goneVoters)
            XCTAssertEqual(next, voters.contains("y") ? .remove(ids[2]) : .stop)
        }
    }

    /// It heard of the new coordinator from that one, before its own store told it: its old lease must not keep it from its next turn.
    func testADeviceThatSteppedDownEarlyStillTakesItsTurn() throws {
        let (k, _, s) = try cluster(), t = trust(k), a = seat(s, 0), b = try copy(s, t)
        XCTAssertEqual(a.hold(epoch: 1), .none)
        XCTAssertTrue(try s.take(from: s.row()!, holder: ids[1]))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        // It follows epoch 2 from now on, and the log still starts in epoch 1.
        let t2 = StoreTrust(clusterId: t.clusterId, rank: b.rank, keys: [ids[0]: keys[0].publicKey, ids[1]: keys[1].publicKey], revoked: [])
        let mine = try copy(s, t2)
        XCTAssertEqual(mine.rank, b.rank)
        var took = false
        while !took, now < 60 {
            now += 1
            if case .took = a.watch(mine, trust: t2, place: 0) { took = true }
        }
        XCTAssertTrue(took)
        XCTAssertLessThan(now, 15)
    }

    /// Shortened up to its newest entry, the log has no entry left that shows a copy what it lacks.
    func testACopyNoticesAChangeThatOnlyTheStartOfTheLogStillHas() throws {
        let (k, _, s) = try cluster(), t = trust(k), behind = try copy(s, t)
        try k.setHold(scope: "cluster", source: "t", reason: "acknowledged", until: nil)
        try k.shortenStore(after: 0, me: ids[0], sign: sign(0))
        XCTAssertEqual(try s.entries(after: 0, agreed: true), [])
        try behind.follow(s, trust: t, agreed: true)
        XCTAssertEqual(behind.holds(now: 1).map(\.reason), ["acknowledged"])
    }

    func testNothingChangesWithoutAMajority() throws {
        let (k, m, _) = try cluster()
        try k.setHold(scope: "cluster", source: "t", reason: "over", until: 5)
        XCTAssertEqual(k.holds(now: 4).count, 1)
        _ = try k.acquireLease("r", holder: "h", deviceId: ids[0], ttlMs: 4, now: 1)
        m.down = true
        XCTAssertEqual(k.leases(now: 4).count, 1)
        XCTAssertEqual(k.leases(now: 6).count, 0, "what ran out is over, though it can't be cleared away")
        XCTAssertThrowsError(try k.setHold(scope: "cluster", source: "t", reason: "x", until: nil)) { XCTAssertEqual(($0 as? ClusterError)?.code, "no-majority") }
        XCTAssertEqual(k.holds(now: 6).count, 0)
        m.down = false
        // The write counted, but its answer got lost: the next one finds it, and it is there once.
        m.loseAnswers = 1
        XCTAssertThrowsError(try k.setHold(scope: "cluster", source: "t", reason: "y", until: nil))
        XCTAssertEqual(k.holds(now: 6).count, 0)
        try k.settleStore()
        XCTAssertEqual(k.holds(now: 6).count, 1)
        try k.setHold(scope: "cluster", source: "t", reason: "z", until: nil)
        XCTAssertEqual(Set(k.holds(now: 6).map(\.reason)), ["y", "z"])
    }

    func testAWriteThatArrivesLateIsNoticed() throws {
        let (k, m, s) = try cluster(), t = trust(k)
        (m.record, m.hold) = (true, true)
        XCTAssertThrowsError(try k.setHold(scope: "cluster", source: "t", reason: "late", until: nil))
        (m.record, m.hold) = (false, false)
        try k.settleStore()
        for late in m.recorded { _ = try m.execute(late) }
        XCTAssertEqual(k.holds(now: 1).count, 0)
        try k.settleStore()
        XCTAssertEqual(k.holds(now: 1).count, 1)
        XCTAssertEqual(try copy(s, t).contentDigest(), try k.contentDigest())
    }

    /// A request to shorten the log that arrives after a newer one would leave a gap that no copy gets over.
    func testTheStartOfTheLogOnlyMovesForward() throws {
        let (k, m, s) = try cluster(), t = trust(k), behind = try copy(s, t)
        func write(_ n: Int) throws { for i in 0..<n { try k.setHold(scope: "cluster", source: "t", reason: "r\(k.storeSeq)-\(i)", until: nil) } }
        try write(6)
        m.record = true
        try k.shortenStore(after: 2, me: ids[0], sign: sign(0))
        m.record = false
        try write(6)
        try k.shortenStore(after: 2, me: ids[0], sign: sign(0))
        let start = try s.base(agreed: true)?.seq
        XCTAssertEqual(m.recorded.count, 1)
        for late in m.recorded { _ = try m.execute(late) }
        XCTAssertEqual(try s.base(agreed: true)?.seq, start)
        try behind.follow(s, trust: t)
        XCTAssertEqual(try behind.contentDigest(), try k.contentDigest())
        XCTAssertEqual(try copy(s, t).contentDigest(), try k.contentDigest())
    }

    /// A store without a leader says 200 and an error. Taken for "no rows", that would be a cluster without records.
    func testAnErrorOfTheStoreIsNeverAnEmptyAnswer() throws {
        let read = StoreStatement("SELECT seq FROM base WHERE id = ?", [.int(1)])
        for (status, body) in [(200, #"{"error":"leader not found"}"#), (200, #"{"results":[],"error":"leadership lost"}"#), (200, #"{"results":[{"error":"no such table: base"}]}"#),
                               (200, #"{"results":[]}"#), (200, "{}"), (200, "x"), (503, "leader not found"), (401, "")] {
            let voter = try StubVoter(status, body), db = try voter.start()
            defer { voter.stop() }
            XCTAssertThrowsError(try db.query(read, agreed: true), body)
            XCTAssertThrowsError(try db.execute([read]), body)
        }
        let voter = try StubVoter(200, #"{"results":[{"columns":["seq"],"types":["integer"],"values":[[7]]}]}"#), db = try voter.start()
        defer { voter.stop() }
        XCTAssertEqual(try db.query(read, agreed: true).first?.first?.int, 7)
        let none = try StubVoter(200, #"{"results":[{"columns":["seq"],"types":["integer"]}]}"#), empty = try none.start()
        defer { none.stop() }
        XCTAssertEqual(try empty.query(read, agreed: true).count, 0, "no rows is an answer too")
    }

    /// A hand-over of the store's lead refuses writes for a moment. What wrote nothing is asked again; what may have isn't.
    func testAWriteDuringAHandOverIsAskedAgainOnlyWhenNothingWasWritten() throws {
        let write = StoreStatement("UPDATE base SET seq = ?", [.int(1)]), done = #"{"results":[{"rows_affected":1}]}"#
        func refusal(_ text: String) -> String { #"{"results":[],"error":"\#(text)"}"# }
        for text in ["leadership transfer in progress", "not leader", "store not ready"] {
            let voter = try StubVoter(200, done, first: (refusal(text), 3)), db = try voter.start()
            defer { voter.stop() }
            XCTAssertEqual(try db.execute([write]), [1], text)
            XCTAssertEqual(voter.asked, 4)
        }
        let unsure = try StubVoter(200, done, first: (refusal("leadership lost while committing log"), 1)), db = try unsure.start()
        defer { unsure.stop() }
        XCTAssertThrowsError(try db.execute([write]))
        XCTAssertEqual(unsure.asked, 1, "it may have been written")
        // Each answer takes 200 ms here: the host stands still, so the time counts and not the number of tries.
        let never = try StubVoter(200, refusal("not leader"), delay: 0.2), stuck = try never.start(), from = Date()
        defer { never.stop() }
        XCTAssertThrowsError(try stuck.execute([write]))
    }

    /// A slow computer takes longer than five tries to find the next leader; without one the host doesn't wait for ever.
    func testAWriteWaitsForTheNextLeaderAndThenGivesUp() throws {
        let write = StoreStatement("UPDATE base SET seq = ?", [.int(1)])
        let voter = try StubVoter(200, #"{"results":[{"rows_affected":1}]}"#, first: ("leader not found\n", 10), firstStatus: 503), db = try voter.start()
        defer { voter.stop() }
        XCTAssertEqual(try db.execute([write]), [1])
        XCTAssertEqual(voter.asked, 11)
        let never = try StubVoter(503, "leader not found"), stuck = try never.start(), from = Date()
        defer { never.stop() }
        XCTAssertThrowsError(try stuck.execute([write]))
        let waited = Date().timeIntervalSince(from)
        XCTAssertGreaterThan(waited, 2.5)
        // One outage: the host stood still for it once, and not again for each question.
        for _ in 1...3 { XCTAssertThrowsError(try stuck.query(write, agreed: true)) }
        XCTAssertLessThan(waited, 4.5)
    }

    /// An outage that lasts takes the host's time once in ten seconds, and never makes it impatient for good.
    func testOutagesShareTheHostsPatienceAndItComesBack() {
        var p = StorePatience()
        func refused(_ now: Double) -> Bool { p.again(refused: true, answered: false, now: now) }
        XCTAssertEqual([100, 102.9, 103, 109.9, 110, 112.9, 113].map(refused), [true, true, false, false, true, true, false])
        XCTAssertFalse(p.again(refused: false, answered: false, now: 114), "no answer at all")
        XCTAssertFalse(refused(114.1))
        XCTAssertFalse(p.again(refused: false, answered: true, now: 115))
        XCTAssertTrue(refused(115.1), "it had answered, so this is another outage")
    }

    /// The first thing a coordinator that takes over does is an agreed read, often in the middle of a hand-over. A read
    /// writes nothing, so it is asked again also where a write may have counted.
    func testAnAgreedReadDuringAHandOverIsAskedAgain() throws {
        let read = StoreStatement("SELECT seq FROM base", [])
        for (status, text) in [(503, "leader not found"), (200, "leadership transfer in progress"), (200, "not leader"), (200, "store not ready"), (200, "leadership lost while committing log")] {
            let said = status == 503 ? text : #"{"results":[],"error":"\#(text)"}"#
            let voter = try StubVoter(200, #"{"results":[{"columns":["seq"],"types":["integer"],"values":[[7]]}]}"#, first: (said, 3), firstStatus: status), db = try voter.start()
            defer { voter.stop() }
            XCTAssertEqual(try db.query(read, agreed: true).first?.first?.int, 7, text)
            XCTAssertEqual(voter.asked, 4)
        }
    }

    /// A lost voter is replaced: its successor votes before the store forgets the old one, though that one never answers.
    func testALostVoterDoesNotHoldUpTheOneThatReplacesIt() {
        func node(_ id: String) -> VoterNode { VoterNode(id: id, address: "\(id):7788", cert: "") }
        let plan = VoterPlan(generation: 2, nodes: ["a", "b", "lost", "new"].map(node), password: "", signerId: "a")
        var reports = ["a": VoterReport(node: nil, generation: 1, ready: true), "b": VoterReport(node: nil, generation: 1, ready: true), "new": VoterReport(node: node("new"))]
        func turn() -> [String] { plan.nodes.map(\.id).filter { VoterChange.mayTake($0, plan: plan, last: "a", reports: reports) && reports[$0]?.generation != 2 } }
        for next in ["b", "a", "new"] {
            XCTAssertEqual(turn(), [next])
            reports[next] = VoterReport(node: nil, generation: 2, ready: true)
        }
        XCTAssertEqual(turn(), ["lost"], "it may still come back")
        XCTAssertEqual(VoterChange.next(wanted: ["a", "b", "new"], plan: plan, replicated: true, reports: reports), .remove("lost"))
    }

    /// Graceful 3-voter handover atomically advances epoch and transfers the lease to the target, fencing the old leader.
    func testTransferHandsLeaseToTargetAtNextEpochAndRejectsInvalidTransfers() throws {
        let (k, _, s) = try cluster()
        XCTAssertEqual(try s.row(agreed: true)?.epoch, 1)
        XCTAssertEqual(try s.row(agreed: true)?.holder, ids[0])

        // Invalid transfers never mutate the lease.
        XCTAssertFalse(try s.transfer(epoch: 1, from: ids[0], to: ids[0]), "cannot transfer to self")
        XCTAssertFalse(try s.transfer(epoch: 1, from: ids[0], to: ""), "cannot close store via transfer")
        XCTAssertFalse(try s.transfer(epoch: 1, from: ids[1], to: ids[2]), "non-holder cannot transfer")
        XCTAssertFalse(try s.transfer(epoch: 2, from: ids[0], to: ids[1]), "wrong epoch cannot transfer")
        XCTAssertEqual(try s.row(agreed: true)?.epoch, 1)
        XCTAssertEqual(try s.row(agreed: true)?.holder, ids[0])

        // Valid handover atomically increments epoch and hands lease to target.
        XCTAssertTrue(try s.transfer(epoch: 1, from: ids[0], to: ids[1]))
        let moved = try XCTUnwrap(try s.row(agreed: true))
        XCTAssertEqual(moved.epoch, 2)
        XCTAssertEqual(moved.holder, ids[1])

        // Stale epoch is fenced immediately: double transfer and further writes by the old coordinator fail.
        XCTAssertFalse(try s.transfer(epoch: 1, from: ids[0], to: ids[2]))
        XCTAssertThrowsError(try k.setHold(scope: "cluster", source: "t", reason: "after-handover", until: nil)) {
            XCTAssertEqual(($0 as? ClusterError)?.code, "deposed")
        }

        // A closed store refuses transfers.
        let b = try copy(s, trust(k))
        try b.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { true }, sign: sign(1))
        try b.unreplicate(me: ids[1])
        XCTAssertFalse(try s.transfer(epoch: 3, from: "", to: ids[0]))
    }

    /// `CoordinatorSeat.handOver` releases `leads` immediately and the target takes epoch+1 on its very next `watch`.
    func testCoordinatorSeatHandOverReleasesLeadershipAndReceiverTakesOverOnWatch() throws {
        let (k, _, s) = try cluster(), t = trust(k)
        let seatA = seat(s, 0), seatB = seat(s, 1), copyB = try copy(s, t)
        XCTAssertEqual(seatA.hold(epoch: 1), .none)
        XCTAssertTrue(seatA.leads)

        XCTAssertFalse(try seatA.handOver(epoch: 1, to: ids[0]), "self-handover rejected")
        XCTAssertTrue(seatA.leads)

        XCTAssertTrue(try seatA.handOver(epoch: 1, to: ids[1]))
        XCTAssertFalse(seatA.leads, "old coordinator releases leads immediately")
        XCTAssertEqual(seatA.hold(epoch: 1), .deposed)

        // Target takes over immediately without waiting for the 15s lease to expire.
        XCTAssertEqual(seatB.watch(copyB, trust: t, place: 0), .took(epoch: 2))
        XCTAssertTrue(seatB.leads)
        try copyB.takeOver(s, epoch: 2, me: (ids[1], keys[1].publicKey), leads: { seatB.leads }, sign: sign(1))
        XCTAssertEqual(copyB.coordinatorId, ids[1])
        XCTAssertEqual(copyB.coordinatorEpoch, 2)
    }
}
