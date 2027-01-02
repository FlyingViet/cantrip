import Foundation

// The cluster's records in a replicated store, for three or five voters (design sections 6.3 and 6.4). Mirrors
// store.ts. The coordinator keeps working on its local kernel; a change counts only once a majority of the voters
// has it, together with proof that this device still coordinates. Other hosts follow the same log. A voter can
// withhold entries but not write any: each is signed by the coordinator and names the one before it.

public enum StoreValue: Equatable, Sendable {
    case text(String), int(Int64), null
    public var string: String {
        switch self {
        case .text(let s): return s
        case .int(let n): return String(n)
        case .null: return ""
        }
    }
    public var int: Int64 {
        switch self {
        case .int(let n): return n
        case .text(let s): return Int64(s) ?? 0
        case .null: return 0
        }
    }
}

public struct StoreStatement: Sendable {
    public var sql: String, args: [StoreValue]
    public init(_ sql: String, _ args: [StoreValue] = []) { (self.sql, self.args) = (sql, args) }
}

/// The replicated database (rqlite). Tests replace it.
public protocol StoreDatabase: Sendable {
    /// All of them or none, once a majority has them. The rows each one changed. When this throws, they may still count.
    func execute(_ statements: [StoreStatement]) throws -> [Int]
    /// `agreed`: what a majority has now. Otherwise what this device's own voter has, which may be older.
    func query(_ statement: StoreStatement, agreed: Bool) throws -> [[StoreValue]]
}

/// Who holds the coordinator's lease. The count moves with each renewal.
public struct CoordinatorRow: Equatable, Sendable {
    public var epoch: Int, holder: String, renewals: Int64
    public init(epoch: Int, holder: String, renewals: Int64) { (self.epoch, self.holder, self.renewals) = (epoch, holder, renewals) }
}

/// One entry of the replicated log, or the whole kernel at that point (`KernelStore.base`).
public struct StoreEntry: Equatable, Sendable {
    public var seq: Int64, epoch: Int, holder: String, body: String, prev: String, signature: String

    /// What the coordinator signs; its hash is the next entry's `prev`.
    static func text(cluster: String, kind: String, seq: Int64, epoch: Int, holder: String, body: String, prev: String) throws -> String {
        try ClusterText.canonical("store-\(kind)", [("cluster", cluster), ("seq", String(seq)), ("epoch", String(epoch)), ("holder", holder), ("prev", prev), ("body", ClusterCrypto.hashHex(body))])
    }
}

public struct KernelStore: Sendable {
    public let db: StoreDatabase
    public init(_ db: StoreDatabase) { self.db = db }

    static let mine = "EXISTS (SELECT 1 FROM coordinator WHERE id = 1 AND epoch = ? AND holder = ?)"
    public static let unavailable = ClusterError(code: "no-majority", message: "Most of the cluster's voters can't be reached, so nothing can change right now. Running work goes on.", status: 503)
    public static let deposed = ClusterError(code: "deposed", message: "Another device coordinates the cluster now.", status: 409)
    static let behind = ClusterError(code: "behind", message: "The cluster's records just changed. Try again.", status: 503)

    // MARK: The lease

    public func row(agreed: Bool = false) throws -> CoordinatorRow? {
        try db.query(StoreStatement("SELECT epoch, holder, renew_count FROM coordinator WHERE id = 1"), agreed: agreed).first
            .map { CoordinatorRow(epoch: Int($0[0].int), holder: $0[1].string, renewals: $0[2].int) }
    }

    /// False when another device took over.
    public func renew(epoch: Int, holder: String) throws -> Bool {
        try db.execute([StoreStatement("UPDATE coordinator SET renew_count = renew_count + 1 WHERE id = 1 AND epoch = ? AND holder = ?", [.int(Int64(epoch)), .text(holder)])]).first == 1
    }

    /// Of several devices that saw the same expired lease, one gets it.
    public func take(from seen: CoordinatorRow, holder: String) throws -> Bool {
        try db.execute([StoreStatement("UPDATE coordinator SET epoch = epoch + 1, holder = ?, renew_count = 0 WHERE id = 1 AND epoch = ? AND holder = ? AND renew_count = ?",
                                       [.text(holder), .int(Int64(seen.epoch)), .text(seen.holder), .int(seen.renewals)])]).first == 1
    }

    /// Voluntarily hands the coordinator's lease to a chosen successor at epoch + 1.
    /// Epoch-fenced: only succeeds if `from` still holds `epoch` on an open store, preserving single-leader safety.
    public func transfer(epoch: Int, from: String, to: String) throws -> Bool {
        guard !from.isEmpty, !to.isEmpty, to != from else { return false }
        return try db.execute([StoreStatement("UPDATE coordinator SET epoch = epoch + 1, holder = ?, renew_count = 0 WHERE id = 1 AND epoch = ? AND holder = ? AND holder != ''",
                                              [.text(to), .int(Int64(epoch)), .text(from)])]).first == 1
    }

    // MARK: The log

    /// Creates the tables for a coordinator that already is one. Safe to repeat.
    public func prepare(epoch: Int, holder: String) throws {
        _ = try db.execute([
            StoreStatement("CREATE TABLE IF NOT EXISTS coordinator (id INTEGER PRIMARY KEY, epoch INTEGER NOT NULL, holder TEXT NOT NULL, renew_count INTEGER NOT NULL)"),
            StoreStatement("CREATE TABLE IF NOT EXISTS entries (seq INTEGER PRIMARY KEY, epoch INTEGER NOT NULL, holder TEXT NOT NULL, body TEXT NOT NULL, prev TEXT NOT NULL, signature TEXT NOT NULL)"),
            StoreStatement("CREATE TABLE IF NOT EXISTS base (id INTEGER PRIMARY KEY, seq INTEGER NOT NULL, epoch INTEGER NOT NULL, holder TEXT NOT NULL, body TEXT NOT NULL, prev TEXT NOT NULL, signature TEXT NOT NULL)"),
            StoreStatement("INSERT OR IGNORE INTO coordinator VALUES (1, ?, ?, 0)", [.int(Int64(epoch)), .text(holder)]),
        ])
        guard let row = try row(agreed: true), row.epoch == epoch, row.holder == holder else { throw Self.deposed }
    }

    /// Nobody can take this store's lease any more: the cluster goes on without it.
    /// `proof` is signed: any voter could write the rest.
    func close(_ proof: StoreEntry) throws {
        let own: [StoreValue] = [.int(Int64(proof.epoch)), .text(proof.holder)]
        let changed = try db.execute([
            StoreStatement("INSERT OR REPLACE INTO base (id, seq, epoch, holder, body, prev, signature) SELECT 2, ?, ?, ?, ?, ?, ? WHERE \(Self.mine)",
                           [.int(proof.seq), .int(Int64(proof.epoch)), .text(proof.holder), .text(proof.body), .text(proof.prev), .text(proof.signature)] + own),
            StoreStatement("UPDATE coordinator SET epoch = epoch + 1, holder = '' WHERE id = 1 AND epoch = ? AND holder = ?", own),
        ])
        guard changed.last == 1 else { throw Self.deposed }
    }

    /// What the coordinator signed when it closed the store.
    func closing() throws -> StoreEntry? {
        try db.query(StoreStatement("SELECT seq, epoch, holder, body, prev, signature FROM base WHERE id = 2"), agreed: true).first.map(entry)
    }

    /// Undoes a close that nobody signed. Only while no later coordinator wrote anything.
    func reopen(epoch: Int, holder: String) throws {
        let e = StoreValue.int(Int64(epoch))
        _ = try db.execute([StoreStatement("""
        UPDATE coordinator SET epoch = ?, holder = ?, renew_count = renew_count + 1 WHERE id = 1 AND epoch = ? AND holder = ''
        AND NOT EXISTS (SELECT 1 FROM entries WHERE epoch > ?) AND NOT EXISTS (SELECT 1 FROM base WHERE epoch > ?)
        """, [e, .text(holder), .int(Int64(epoch + 1)), e, e])])
    }

    func head() throws -> Int64 {
        try db.query(StoreStatement("SELECT MAX(COALESCE((SELECT MAX(seq) FROM entries), 0), COALESCE((SELECT seq FROM base WHERE id = 1), 0))"), agreed: true).first?.first?.int ?? 0
    }

    /// Adds the next entry if this device still coordinates and nothing else came first.
    func append(_ e: StoreEntry) throws {
        let changed: Int?
        do {
            changed = try db.execute([StoreStatement("""
            INSERT INTO entries (seq, epoch, holder, body, prev, signature) SELECT ?, ?, ?, ?, ?, ? WHERE \(Self.mine)
            AND MAX(COALESCE((SELECT MAX(seq) FROM entries), 0), COALESCE((SELECT seq FROM base WHERE id = 1), 0)) = ?
            """, [.int(e.seq), .int(Int64(e.epoch)), .text(e.holder), .text(e.body), .text(e.prev), .text(e.signature), .int(Int64(e.epoch)), .text(e.holder), .int(e.seq - 1)])]).first
        } catch { throw Self.unavailable }
        guard changed != 1 else { return }
        guard let now = try? row(agreed: true) else { throw Self.unavailable }
        throw now.epoch == e.epoch && now.holder == e.holder ? Self.behind : Self.deposed
    }

    /// Replaces what the log starts from, and drops the entries it covers but the newest `keep`. It only ever moves
    /// forward: a request that arrives late would put back an older start, whose next entries are gone.
    func rebase(_ e: StoreEntry, keep: Int64 = 0) throws {
        let own: [StoreValue] = [.int(Int64(e.epoch)), .text(e.holder)]
        let changed: [Int]
        do {
            changed = try db.execute([
                StoreStatement("INSERT OR REPLACE INTO base (id, seq, epoch, holder, body, prev, signature) SELECT 1, ?, ?, ?, ?, ?, ? WHERE \(Self.mine) AND ? > COALESCE((SELECT seq FROM base WHERE id = 1), -1)",
                               [.int(e.seq), .int(Int64(e.epoch)), .text(e.holder), .text(e.body), .text(e.prev), .text(e.signature)] + own + [.int(e.seq)]),
                StoreStatement("DELETE FROM entries WHERE seq <= ? AND \(Self.mine)", [.int(e.seq - keep)] + own),
            ])
        } catch { throw Self.unavailable }
        guard changed.first != 1 else { return }
        guard let now = try? row(agreed: true) else { throw Self.unavailable }
        guard now.epoch == e.epoch, now.holder == e.holder else { throw Self.deposed }
    }

    private func entry(_ r: [StoreValue]) -> StoreEntry { StoreEntry(seq: r[0].int, epoch: Int(r[1].int), holder: r[2].string, body: r[3].string, prev: r[4].string, signature: r[5].string) }

    func base(agreed: Bool) throws -> StoreEntry? {
        try db.query(StoreStatement("SELECT seq, epoch, holder, body, prev, signature FROM base WHERE id = 1"), agreed: agreed).first.map(entry)
    }

    /// Where the log starts, without the records themselves.
    func start(agreed: Bool) throws -> Int64 { try db.query(StoreStatement("SELECT seq FROM base WHERE id = 1"), agreed: agreed).first?.first?.int ?? 0 }

    func entries(after seq: Int64, agreed: Bool, limit: Int = 200) throws -> [StoreEntry] {
        try db.query(StoreStatement("SELECT seq, epoch, holder, body, prev, signature FROM entries WHERE seq > ? ORDER BY seq LIMIT ?", [.int(seq), .int(Int64(limit))]), agreed: agreed).map(entry)
    }
}

// MARK: - The coordinator's side

/// Turns each write of a kernel into one entry of the store: the entry first, then the local change, or neither.
final class StoreCommitter {
    let store: KernelStore, epoch: Int, me: String
    private unowned let kernel: ClusterKernel
    let sign: (String) throws -> String
    /// An entry may have arrived that this kernel doesn't have: after an unknown answer, and at the start.
    var uncertain = true
    /// Fails at once, without asking the store, while the lease isn't held.
    var leads: () -> Bool = { true }
    /// The proof that goes with a new coordinator's first entry.
    var claim: LeaderClaim?

    init(_ kernel: ClusterKernel, _ store: KernelStore, epoch: Int, me: String, sign: @escaping (String) throws -> String) {
        (self.kernel, self.store, self.epoch, self.me, self.sign) = (kernel, store, epoch, me, sign)
    }

    /// Before a write: everything the store has is here.
    func begin() throws {
        guard leads() else { throw KernelStore.unavailable }
        guard uncertain else { return }
        try catchUp()
    }

    func catchUp() throws {
        let list: [StoreEntry]
        do { list = try store.entries(after: kernel.storeSeq, agreed: true, limit: 10_000) } catch { throw KernelStore.unavailable }
        if !list.isEmpty { try kernel.adoptOwn(list, epoch: epoch, me: me, key: kernel.device(me)?.publicKey ?? "") }
        uncertain = false
    }

    /// Inside the local transaction, just before it counts.
    func commit() throws {
        let rows = try kernel.db.rows("SELECT tbl, op, row FROM kernel_log ORDER BY seq")
        guard !rows.isEmpty else { return }
        var body: [String: Any] = ["changes": try rows.map { ["t": $0["tbl"]!.string, "o": $0["op"]!.string, "r": try JSONSerialization.jsonObject(with: Data($0["row"]!.string.utf8))] }]
        if let claim { body["claim"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(claim)) }
        let e = try kernel.signedEntry(body, kind: "entry", seq: kernel.storeSeq + 1, epoch: epoch, me: me, sign: sign)
        do { try store.append(e.entry) } catch {
            uncertain = true
            throw error
        }
        try kernel.db.run("DELETE FROM kernel_log")
        try kernel.setStorePosition(e.entry.seq, e.hash)
        claim = nil
    }
}

public extension ClusterKernel {
    /// Whether this cluster's records count only with a majority of voters.
    var isReplicated: Bool { meta("replicated") == "1" }
    /// Up to which entry of the store this kernel goes.
    internal var storeSeq: Int64 { meta("local.store.seq").flatMap(Int64.init) ?? 0 }
    internal var storeHash: String { meta("local.store.hash") ?? "" }
    internal func setStorePosition(_ seq: Int64, _ hash: String) throws {
        try setMeta("local.store.seq", String(seq))
        try setMeta("local.store.hash", hash)
    }

    internal func signedEntry(_ body: [String: Any], kind: String, seq: Int64, epoch: Int, me: String, prev: String? = nil, sign: (String) throws -> String) throws -> (entry: StoreEntry, hash: String) {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        let signed = try StoreEntry.text(cluster: clusterId ?? "", kind: kind, seq: seq, epoch: epoch, holder: me, body: text, prev: prev ?? storeHash)
        return (StoreEntry(seq: seq, epoch: epoch, holder: me, body: text, prev: prev ?? storeHash, signature: try sign(signed)), ClusterCrypto.hashHex(signed))
    }

    /// From now on every write needs the store. `leads` says whether this device still holds the lease.
    func attach(_ store: KernelStore, me: String, leads: @escaping () -> Bool, sign: @escaping (String) throws -> String) {
        let c = StoreCommitter(self, store, epoch: coordinatorEpoch, me: me, sign: sign)
        c.leads = leads
        attach(c)
    }

    /// Entries that this device wrote itself and lost the answer to.
    internal func adoptOwn(_ list: [StoreEntry], epoch: Int, me: String, key: String) throws {
        let hooks = db.hooks
        db.hooks = nil
        defer { db.hooks = hooks }
        try transaction {
            for e in list {
                guard e.epoch == epoch, e.holder == me else { throw KernelStore.deposed }
                try take(e, key: key)
            }
            try db.run("DELETE FROM kernel_log")
        }
    }

    /// One verified entry's changes, in order. The caller checked whose key counts.
    private func take(_ e: StoreEntry, key: String) throws {
        let text = try StoreEntry.text(cluster: clusterId ?? "", kind: "entry", seq: e.seq, epoch: e.epoch, holder: e.holder, body: e.body, prev: e.prev)
        guard e.seq == storeSeq + 1, e.prev == storeHash, ClusterCrypto.verify(text, signature: e.signature, publicKey: key) else {
            throw ClusterError(code: "bad-entry", message: "An entry in the cluster's store doesn't belong there, so this device ignores it.", status: 409)
        }
        guard let body = (try? JSONSerialization.jsonObject(with: Data(e.body.utf8))) as? [String: Any] else { throw ClusterError(code: "bad-entry", message: "Malformed entry.") }
        try applyChanges(body)
        try setStorePosition(e.seq, ClusterCrypto.hashHex(text))
    }

    /// Puts this coordinator's records into a store that is ready, in one step: from then on they count only there.
    func replicate(_ store: KernelStore, me: String, sign: @escaping (String) throws -> String) throws {
        guard !isReplicated, coordinatorId == me else { throw ClusterError(code: "exists", message: "This cluster's records are replicated already.", status: 409) }
        try store.prepare(epoch: coordinatorEpoch, holder: me)
        let seq = try store.head() + 1, claim = try leaderClaim(nonce: Self.storeNonce(coordinatorEpoch), sign: sign)
        try setLogging(true)
        try transaction {
            try setMeta("replicated", "1")
            try store.rebase(baseEntry(seq, claim, me: me, sign: sign))
            try db.run("DELETE FROM kernel_log")
        }
    }

    /// After a write whose answer got lost: what the store made of it, without waiting for the next write. It may still
    /// arrive after this device asked once, so its own voter is asked each time.
    func settleStore() throws {
        guard let c = committer, c.leads() else { return }
        if !c.uncertain { c.uncertain = try !c.store.entries(after: storeSeq, agreed: false, limit: 1).isEmpty }
        if c.uncertain { try c.catchUp() }
    }

    private func baseEntry(_ seq: Int64, _ claim: LeaderClaim, me: String, sign: (String) throws -> String) throws -> StoreEntry {
        let e = try signedEntry(["tables": everything(), "claim": JSONSerialization.jsonObject(with: JSONEncoder().encode(claim))], kind: "base", seq: seq, epoch: coordinatorEpoch, me: me, sign: sign)
        try setStorePosition(seq, e.hash)
        return e.entry
    }

    /// Starts the log from here once it got long, or when another coordinator signed its start: a voter that joins later
    /// knows only this one, and an earlier one may be removed. Between writes, on the coordinator.
    func shortenStore(after entries: Int64 = 1_000, me: String, sign: @escaping (String) throws -> String) throws {
        guard let c = committer, let base = try? c.store.db.query(StoreStatement("SELECT seq, holder FROM base WHERE id = 1"), agreed: false).first,
              storeSeq - base[0].int > (base[1].string == me ? entries : 0) else { return }
        try c.begin()
        try c.store.rebase(signedEntry(["tables": everything(), "claim": JSONSerialization.jsonObject(with: JSONEncoder().encode(leaderClaim(nonce: Self.storeNonce(coordinatorEpoch), sign: sign))), "at": storeHash],
                                       kind: "base", seq: storeSeq, epoch: coordinatorEpoch, me: me, sign: sign).entry, keep: base[1].string == me ? entries / 2 : 0)
    }

    /// Back to records that this device alone keeps. `closed`: the store says that this was decided already, and the
    /// answer or this process got lost before the rest.
    func unreplicate(me: String, closed: Bool = false) throws {
        guard let c = committer else { return }
        if closed {
            try c.catchUp()
            guard let p = try c.store.closing(), p.seq == storeSeq, p.prev == storeHash, p.epoch == coordinatorEpoch, p.holder == me, let key = device(me)?.publicKey,
                  let text = try? StoreEntry.text(cluster: clusterId ?? "", kind: "close", seq: p.seq, epoch: p.epoch, holder: p.holder, body: p.body, prev: p.prev),
                  ClusterCrypto.verify(text, signature: p.signature, publicKey: key) else {
                try c.store.reopen(epoch: coordinatorEpoch, holder: me)
                throw ClusterError(code: "not-closed", message: "A voter says that this device closed the cluster's store, and it didn't. It goes on.", status: 409)
            }
        } else {
            try c.begin()
            try c.store.close(signedEntry([:], kind: "close", seq: storeSeq, epoch: coordinatorEpoch, me: me, sign: c.sign).entry)
        }
        (committer, db.hooks) = (nil, nil)
        try transaction {
            try setMeta("replicated", "0")
            try db.run("DELETE FROM meta WHERE key LIKE 'local.store.%'")
        }
        try setLogging(false)
    }

    internal static func storeNonce(_ epoch: Int) -> String { "store-epoch-\(epoch)" }
}

// MARK: - A follower's side

/// What a follower trusts before it has a copy: the coordinators it followed, by ID, and every removal it knows of.
public struct StoreTrust: Sendable {
    public var clusterId: String, rank: CoordinatorRank, keys: [String: String], revoked: Set<String>
    public init(clusterId: String, rank: CoordinatorRank, keys: [String: String], revoked: Set<String>) { (self.clusterId, self.rank, self.keys, self.revoked) = (clusterId, rank, keys, revoked) }
}

public extension ClusterKernel {
    /// Brings this copy up to what the store has. `agreed` for a device about to take over. Returns whether anything came.
    @discardableResult
    func follow(_ store: KernelStore, trust: StoreTrust, agreed: Bool = false) throws -> Bool {
        var came = false
        while true {
            var list = copied?.log == Self.storeLog ? try store.entries(after: storeSeq, agreed: agreed) : []
            // With no entries after this copy's last one, the log may have been shortened past it.
            let gap = try copied?.log != Self.storeLog || (list.first.map { $0.seq > storeSeq + 1 } ?? (store.start(agreed: agreed) > storeSeq))
            if gap {
                guard let base = try store.base(agreed: agreed), base.seq > storeSeq || copied?.log != Self.storeLog else { return came }
                try takeBase(base, trust)
                came = true
                list = try store.entries(after: storeSeq, agreed: agreed)
            }
            guard !list.isEmpty else { return came }
            for e in list {
                try transaction {
                    let key = try holderKey(e, claimIn: e.body, trust)
                    try take(e, key: key)
                    try setMeta("local.copy.seq", String(e.seq))
                }
                came = true
            }
        }
    }

    /// Whether this copy knows of the coordinator this device follows, or a later one.
    func isCurrent(_ trust: StoreTrust) -> Bool { copied?.log == Self.storeLog && !(rank < trust.rank) }

    internal static let storeLog = "store"

    /// The key that must have signed an entry: this copy's coordinator, or a later one with proof.
    private func holderKey(_ e: StoreEntry, claimIn body: String, _ trust: StoreTrust) throws -> String {
        let known = copied?.log == Self.storeLog
        // The log may start under an earlier coordinator than the one this device follows. That is fine for reading;
        // before anything counts, `isCurrent` asks that the copy got as far as this device already knew.
        let now = known ? rank : e.epoch < trust.rank.epoch ? CoordinatorRank(epoch: 0, holder: "") : trust.rank
        if known, e.epoch == now.epoch, e.holder == now.holder, let key = device(e.holder)?.publicKey, !trust.revoked.contains(key) { return key }
        if !known, e.epoch == now.epoch, e.holder == now.holder, let key = trust.keys[e.holder], !trust.revoked.contains(key) { return key }
        struct Proof: Decodable { var claim: LeaderClaim? }
        guard let claim = (try? JSONDecoder().decode(Proof.self, from: Data(body.utf8)))?.claim, claim.epoch == e.epoch, claim.holder == e.holder else {
            throw ClusterError(code: "bad-entry", message: "The cluster's store names a coordinator without proof, so this device ignores it.", status: 409)
        }
        var keys = trust.keys
        if known, let c = coordinatorId.flatMap(device) { keys[c.id] = c.publicKey }
        if let refusal = ClusterSuccession.refusal(claim, clusterId: trust.clusterId, nonce: Self.storeNonce(e.epoch), rank: now, trusted: keys, revoked: trust.revoked.union(known ? revokedKeys() : [])) {
            throw ClusterError(code: "bad-entry", message: "The cluster's store names a coordinator that doesn't count: \(refusal).", status: 409)
        }
        return claim.publicKey
    }

    private func takeBase(_ e: StoreEntry, _ trust: StoreTrust) throws {
        let key = try holderKey(e, claimIn: e.body, trust)
        let text = try StoreEntry.text(cluster: trust.clusterId, kind: "base", seq: e.seq, epoch: e.epoch, holder: e.holder, body: e.body, prev: e.prev)
        guard ClusterCrypto.verify(text, signature: e.signature, publicKey: key), let body = (try? JSONSerialization.jsonObject(with: Data(e.body.utf8))) as? [String: Any], let tables = body["tables"] else {
            throw ClusterError(code: "bad-entry", message: "The cluster's store holds records that don't verify, so this device ignores them.", status: 409)
        }
        try transaction {
            _ = try apply(["log": Self.storeLog, "seq": e.seq, "tables": tables])
            try setStorePosition(e.seq, body["at"] as? String ?? ClusterCrypto.hashHex(text))
        }
    }

    /// Makes this copy the coordinator's kernel in `epoch`, which this device just got from the store. `revoked`: the keys
    /// it heard were removed, which a voter may have kept out of the store.
    func takeOver(_ store: KernelStore, epoch: Int, me: (id: String, publicKey: String), revoked: Set<String> = [], now: Int64 = Int64(Date().timeIntervalSince1970 * 1000), leads: @escaping () -> Bool, sign: @escaping (String) throws -> String) throws {
        guard copied?.log == Self.storeLog, let d = device(me.id), d.state != .removed, d.publicKey == me.publicKey, !isKeyRevoked(me.publicKey), !revoked.contains(me.publicKey) else {
            throw ClusterError(code: "no-copy", message: "This device has no copy of the cluster to go on from.", status: 404)
        }
        let c = StoreCommitter(self, store, epoch: epoch, me: me.id, sign: sign)
        c.leads = leads
        // Its first entry counted, but the answer or this process got lost: it coordinates in this copy already.
        if coordinatorId == me.id, coordinatorEpoch == epoch {
            let (seq, hash) = (storeSeq, storeHash)
            try setLogging(true)
            try db.transaction {
                try db.run("DELETE FROM meta WHERE key LIKE 'local.copy.%'")
                try db.run("DELETE FROM kernel_log")
                try setStorePosition(seq, hash)
            }
            return attach(c)
        }
        let (seq, hash, old, standby) = (storeSeq, storeHash, coordinatorId, meta("standby") ?? "")
        // The founder has no grant from anyone. It gets the lease back when the device in between never wrote anything.
        var own = RoleGrant(deviceId: me.id, publicKey: me.publicKey, roles: d.roles, epoch: self.epoch, signerId: me.id)
        if old == me.id { own.signature = try sign(ClusterText.roleGrant(own, clusterId: clusterId ?? "")) }
        guard let grant = coordinatorGrant(me) ?? (old == me.id ? own : nil) else { throw ClusterError(code: "no-grant", message: "\(d.name) may not coordinate this cluster.", status: 403) }
        try setLogging(true)
        let log = meta("local.log") ?? ""
        try db.run("DELETE FROM kernel_log")
        try transaction {
            try become(me.id, grant: grant, since: nil, at: epoch, sign: sign)
            // Nobody decided that the last one is gone, so its tabs get the usual grace period.
            try db.run("DELETE FROM meta WHERE key = 'local.deposed'")
            try setMeta("local.log", log)
            try setStorePosition(seq, hash)
            let next = try bumpEpoch()
            for key in revoked.sorted() where !isKeyRevoked(key) {
                let id = devices(includeRemoved: true).first { $0.publicKey == key }?.id ?? clients().first { $0.publicKey == key }?.id ?? "unknown"
                try drop(RevokedKey(deviceId: id, publicKey: key), epoch: next, now: now)
            }
            // It votes on, and the tabs that may move are copied to it again.
            try setMeta("standby", old == me.id ? standby : old.flatMap(device).map { $0.state != .removed } == true ? old! : "")
            c.claim = try leaderClaim(nonce: Self.storeNonce(epoch), sign: sign)
            try c.commit()
        }
        attach(c)
    }

    private func attach(_ c: StoreCommitter) {
        committer = c
        db.hooks = (begin: { try c.begin() }, commit: { try c.commit() })
    }
}

// MARK: - The lease

/// When a device renews, steps back or takes over, by its own clock alone (design section 6.4). It only decides:
/// whoever owns it does the asking, and the simulation runs these same rules.
public struct CoordinatorLease: Sendable {
    public static let length = 10.0, renewEvery = 3.0, delayPerRank = 1.0

    public enum Step: Equatable, Sendable { case wait, renew(epoch: Int), take(from: CoordinatorRow) }

    public let me: String
    /// Its place among the devices that may coordinate, from 0; nil when it may not.
    public var place: Int?
    /// The epoch this device coordinates in, and until when it may act.
    public private(set) var epoch: Int?
    private var renewed = -Double.infinity
    private var seen: CoordinatorRow?
    private var since = 0.0

    public init(me: String, place: Int?) { (self.me, self.place) = (me, place) }

    /// May this device act as the coordinator at `now`?
    public func leads(_ now: Double) -> Bool { epoch != nil && now - renewed < Self.length }

    /// The lease is this device's: it was renewed or taken by a request sent at `sent`. The answer's time doesn't count.
    public mutating func held(epoch: Int, sent: Double) {
        (self.epoch, renewed, seen) = (epoch, max(sent, self.epoch == epoch ? renewed : sent), nil)
    }

    /// Another device has it.
    public mutating func lost() { (epoch, seen) = (nil, nil) }

    /// It follows another device's records, so whatever lease it had is over, also when nobody told it.
    public mutating func follows() { epoch = nil }

    /// What this device's voter says.
    public mutating func saw(_ row: CoordinatorRow, _ now: Double) {
        if row != seen { (seen, since) = (row, now) }
    }

    /// Another device renewed it just now.
    public func isRenewed(_ now: Double) -> Bool { seen?.holder.isEmpty == false && now - since < 2 * Self.renewEvery }

    public func next(_ now: Double) -> Step {
        if let epoch { return now - renewed >= Self.renewEvery ? .renew(epoch: epoch) : .wait }
        guard let place, let seen, !seen.holder.isEmpty, now - since >= Self.length + Self.delayPerRank * Double(place) else { return .wait }
        return .take(from: seen)
    }
}
