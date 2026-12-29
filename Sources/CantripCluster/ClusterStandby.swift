import Foundation

// Who coordinates, and how that changes hands (design sections 4.3, 6.4 and 12.1). Mirrors standby.ts.
// An owner grants a device the right to coordinate. A later coordinator shows the grants that lead from
// the one a device already trusts to itself, and of two coordinators the higher (epoch, ID) counts.

/// An owner lets a member hold these roles, `coordinator` among them.
public struct RoleGrant: Codable, Equatable, Sendable {
    public var deviceId: String, publicKey: String, roles: [ClusterRole], epoch: Int
    public var signerId: String, signature: String
    public init(deviceId: String, publicKey: String, roles: [ClusterRole], epoch: Int, signerId: String, signature: String = "") {
        (self.deviceId, self.publicKey, self.roles, self.epoch, self.signerId, self.signature) = (deviceId, publicKey, roles.sorted(), epoch, signerId, signature)
    }
}

public struct RevokedKey: Codable, Equatable, Sendable {
    public var deviceId: String, publicKey: String
    public init(deviceId: String, publicKey: String) { (self.deviceId, self.publicKey) = (deviceId, publicKey) }
}

/// The owner makes the standby the coordinator. It carries every removal the approving device knows of:
/// the copy may have missed the last one.
public struct Promotion: Codable, Equatable, Sendable {
    public var clusterId: String, deviceId: String, publicKey: String
    public var fromHolder: String, fromEpoch: Int, toEpoch: Int
    public var membershipEpoch: Int, revoked: [RevokedKey]
    public var nonce: String, expiresAt: Int64, signerId: String, signature: String
    public init(clusterId: String, deviceId: String, publicKey: String, fromHolder: String, fromEpoch: Int, toEpoch: Int, membershipEpoch: Int,
                revoked: [RevokedKey], nonce: String, expiresAt: Int64, signerId: String, signature: String = "") {
        (self.clusterId, self.deviceId, self.publicKey) = (clusterId, deviceId, publicKey)
        (self.fromHolder, self.fromEpoch, self.toEpoch) = (fromHolder, fromEpoch, toEpoch)
        (self.membershipEpoch, self.revoked, self.nonce, self.expiresAt) = (membershipEpoch, revoked, nonce, expiresAt)
        (self.signerId, self.signature) = (signerId, signature)
    }
}

/// One change of coordinator: the grant that allowed it, and the owner's phone that signed the grant, if one did.
public struct Succession: Codable, Equatable, Sendable {
    public var epoch: Int, grant: RoleGrant, approver: ClusterApprover?
    public init(epoch: Int, grant: RoleGrant, approver: ClusterApprover? = nil) { (self.epoch, self.grant, self.approver) = (epoch, grant, approver) }
}

/// A grant and the phone that signed it, if one did: what an app checks before it believes another device.
public struct GrantProof: Codable, Equatable, Sendable {
    public var grant: RoleGrant, approver: ClusterApprover?
    public init(grant: RoleGrant, approver: ClusterApprover? = nil) { (self.grant, self.approver) = (grant, approver) }
}

/// "I coordinate", answered to one question (`nonce`).
public struct LeaderClaim: Codable, Equatable, Sendable {
    public var clusterId: String, epoch: Int, holder: String, publicKey: String, name: String
    /// Up to where the new coordinator had the old one's changes. Empty for the founder.
    public var since: KernelPosition?
    public var chain: [Succession], nonce: String, signature: String
    public init(clusterId: String, epoch: Int, holder: String, publicKey: String, name: String, since: KernelPosition?, chain: [Succession], nonce: String, signature: String = "") {
        (self.clusterId, self.epoch, self.holder, self.publicKey, self.name) = (clusterId, epoch, holder, publicKey, name)
        (self.since, self.chain, self.nonce, self.signature) = (since, chain, nonce, signature)
    }
}

/// Of two coordinators one counts: the higher epoch, and in the same epoch the higher device ID.
public struct CoordinatorRank: Comparable, Sendable {
    public var epoch: Int, holder: String
    public init(epoch: Int, holder: String) { (self.epoch, self.holder) = (epoch, holder) }
    public static func < (a: Self, b: Self) -> Bool { a.epoch != b.epoch ? a.epoch < b.epoch : a.holder.utf8.lexicographicallyPrecedes(b.holder.utf8) }
}

public extension ClusterText {
    static func roleGrant(_ g: RoleGrant, clusterId: String) throws -> String {
        try canonical("role-grant", [("cluster", clusterId), ("device", g.deviceId), ("key", g.publicKey), ("roles", sortedList(g.roles.map(\.rawValue))),
                                     ("epoch", String(g.epoch)), ("signer", g.signerId)])
    }

    static func promotion(_ p: Promotion) throws -> String {
        // One entry that holds the separators would sign like two.
        guard !p.revoked.contains(where: { r in [r.deviceId, r.publicKey].contains { $0.contains("|") || $0.contains(",") } }) else {
            throw ClusterError(code: "unsignable", message: "a removed key cannot be signed: it contains a separator")
        }
        return try canonical("promotion", [("cluster", p.clusterId), ("device", p.deviceId), ("key", p.publicKey), ("from", p.fromHolder), ("from-epoch", String(p.fromEpoch)),
                                    ("to-epoch", String(p.toEpoch)), ("membership", String(p.membershipEpoch)),
                                    ("revoked", sortedList(p.revoked.map { "\($0.deviceId)|\($0.publicKey)" })), ("nonce", p.nonce),
                                    ("expires", String(p.expiresAt)), ("signer", p.signerId)])
    }

    static func leader(_ c: LeaderClaim) throws -> String {
        try canonical("leader", [("cluster", c.clusterId), ("epoch", String(c.epoch)), ("holder", c.holder), ("key", c.publicKey), ("name", c.name),
                                 ("log", c.since?.log ?? ""), ("seq", String(c.since?.seq ?? 0)), ("nonce", c.nonce)])
    }
}

public enum ClusterSuccession {
    /// Why a claim doesn't count; nil when the device that asked `nonce` may follow it. `trusted` are the keys of the
    /// coordinators this device has followed, by ID; `revoked` every removal it knows of.
    public static func refusal(_ c: LeaderClaim, clusterId: String, nonce: String, rank: CoordinatorRank, trusted: [String: String], revoked: Set<String>) -> String? {
        guard c.clusterId == clusterId else { return "it belongs to another cluster" }
        guard c.nonce == nonce, let text = try? ClusterText.leader(c), ClusterCrypto.verify(text, signature: c.signature, publicKey: c.publicKey) else { return "its signature does not verify" }
        guard !revoked.contains(c.publicKey) else { return "it was removed from the cluster" }
        guard mayCoordinate(c.chain.map { GrantProof(grant: $0.grant, approver: $0.approver) }, clusterId: clusterId, trusted: trusted, revoked: revoked)[c.holder] == c.publicKey else { return "no owner let it coordinate" }
        return CoordinatorRank(epoch: c.epoch, holder: c.holder) > rank ? nil : "a newer coordinator is known"
    }

    /// The keys of every device that may coordinate: the `trusted` ones, and those the grants lead to from there. A grant from
    /// before the member list numbered `since` doesn't count: whoever has that list knows which of the older ones still hold.
    public static func mayCoordinate(_ chain: [GrantProof], clusterId: String, trusted: [String: String], revoked: Set<String>, since: Int = 0) -> [String: String] {
        var keys = trusted.filter { !revoked.contains($0.value) }
        for step in chain.prefix(256) {
            let g = step.grant
            guard g.roles.contains(.coordinator), !revoked.contains(g.publicKey), g.epoch >= since else { continue }
            var signer = keys[g.signerId]
            if g.signerId.hasPrefix(ClusterKernel.clientPrefix), let a = step.approver, a.id == g.signerId, !revoked.contains(a.publicKey), let root = keys[a.signerId],
               let text = try? ClusterText.approver(id: a.id, name: a.name, publicKey: a.publicKey, nonce: a.nonce, signerId: a.signerId),
               ClusterCrypto.verify(text, signature: a.signature, publicKey: root) { signer = a.publicKey }
            guard let signer, let text = try? ClusterText.roleGrant(g, clusterId: clusterId), ClusterCrypto.verify(text, signature: g.signature, publicKey: signer) else { continue }
            keys[g.deviceId] = g.publicKey
        }
        return keys
    }
}

public extension ClusterKernel {
    static let promotionTTL: Int64 = 5 * 60_000
    private static let chainKept = 64

    /// How often the cluster changed its coordinator, from 1. Every later one has a higher number.
    var coordinatorEpoch: Int { Int(meta("coordinator_epoch") ?? "") ?? 1 }
    var rank: CoordinatorRank { CoordinatorRank(epoch: coordinatorEpoch, holder: coordinatorId ?? "") }

    // MARK: Who may coordinate

    private func grant(from r: [String: ClusterSQLite.Value]) -> RoleGrant {
        RoleGrant(deviceId: r["device_id"]!.string, publicKey: r["public_key"]!.string, roles: (Self.decode([String].self, r["roles"]!.string) ?? []).compactMap(ClusterRole.init(rawValue:)),
                  epoch: Int(r["epoch"]!.int), signerId: r["signer"]!.string, signature: r["signature"]!.string)
    }

    func grants() -> [RoleGrant] { ((try? db.rows("SELECT * FROM role_grants ORDER BY device_id")) ?? []).map(grant(from:)) }

    /// What an owner signs to give a member these roles. It counts once: accepting it raises the epoch it names.
    func grantFor(_ id: String, roles: [ClusterRole], signerId: String) throws -> RoleGrant {
        RoleGrant(deviceId: id, publicKey: try liveDevice(id).publicKey, roles: roles, epoch: epoch, signerId: signerId)
    }

    private func save(_ g: RoleGrant) throws {
        try db.run("INSERT OR REPLACE INTO role_grants (device_id, public_key, roles, epoch, signer, signature) VALUES (?, ?, ?, ?, ?, ?)",
                   [.text(g.deviceId), .text(g.publicKey), .text(Self.json(g.roles.map(\.rawValue))), .int(Int64(g.epoch)), .text(g.signerId), .text(g.signature)])
    }

    func grantRoles(_ g: RoleGrant) throws {
        let d = try liveDevice(g.deviceId)
        guard g.publicKey == d.publicKey, g.epoch == epoch else { throw ClusterError(code: "stale-grant", message: "The cluster changed since this was approved. Try again.", status: 409) }
        guard let key = approverKey(g.signerId) else { throw ClusterError(code: "bad-approver", message: "Only a current owner device can change what a device may do.", status: 403) }
        guard ClusterCrypto.verify(try ClusterText.roleGrant(g, clusterId: clusterId ?? ""), signature: g.signature, publicKey: key) else {
            throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 403)
        }
        if let role = g.roles.first(where: { !d.tier.allowedRoles.contains($0) }) {
            throw ClusterError(code: "widened", message: "\(d.name) can never be a \(role.rawValue).", status: 403)
        }
        try transaction {
            try save(g)
            try db.run("UPDATE devices SET roles = ? WHERE id = ?", [.text(Self.json(g.roles.map(\.rawValue))), .text(d.id)])
            try bumpEpoch()
        }
    }

    // MARK: The standby of a pair

    /// The device that keeps a copy and can be promoted. Nil without one.
    var standbyId: String? { meta("standby").flatMap { $0.isEmpty ? nil : $0 } }

    /// Its first request starts the change log, so a standby that never comes costs nothing.
    func setStandby(_ id: String?) throws {
        guard let id else {
            try setMeta("standby", "")
            return try setLogging(false)
        }
        let d = try liveDevice(id)
        guard id != coordinatorId else { throw ClusterError(code: "same-device", message: "\(d.name) already coordinates this cluster.", status: 409) }
        guard d.tier == .member, d.roles.contains(.coordinator), grants().contains(where: { $0.deviceId == id && $0.publicKey == d.publicKey && $0.roles.contains(.coordinator) }) else {
            throw ClusterError(code: "no-grant", message: "\(d.name) may not coordinate this cluster yet.", status: 403)
        }
        try setMeta("standby", id)
    }

    /// The owner's choice: `id` keeps a copy from now on, and may coordinate one day.
    func chooseStandby(_ id: String, me: String, sign: (String) throws -> String) throws {
        let d = try liveDevice(id)
        if !successors().contains(where: { $0.deviceId == id }) {
            var g = try grantFor(id, roles: Array(Set(d.roles + [.coordinator])).sorted(), signerId: me)
            g.signature = try sign(ClusterText.roleGrant(g, clusterId: clusterId ?? ""))
            try grantRoles(g)
        }
        try setStandby(id)
    }

    /// Only these numbers of voters can replace a lost one by themselves. Nil when `count` is one of them.
    static func votersRefusal(_ count: Int) -> String? {
        switch count {
        case 1, 3, 5: return nil
        case 2: return "Two voters can't replace each other: a majority of two is two, so losing either one would stop both. Pair a witness (a Raspberry Pi, an old Mac, a PC or a NAS) as the third voter, "
            + "or keep one device as a standby that you promote yourself."
        case 4: return "Four voters survive no more failures than three. Use three or five, and keep the fourth as a spare."
        default: return "A cluster has one, three or five voters."
        }
    }

    /// Everything signed under the last coordinator, signed again by this one, so a device that trusts this one alone can check it.
    /// What didn't verify is dropped, or left for each device to refuse.
    private func vouch(as me: String, sign: (String) throws -> String) throws {
        let cluster = clusterId ?? ""
        let approvers = approvers(), keys = Dictionary(uniqueKeysWithValues: devices(includeRemoved: true).filter(\.owner).map { ($0.id, $0.publicKey) })
        for var a in approvers where a.signerId != me {
            guard let key = keys[a.signerId], ClusterCrypto.verify(try ClusterText.approver(id: a.id, name: a.name, publicKey: a.publicKey, nonce: a.nonce, signerId: a.signerId), signature: a.signature, publicKey: key) else {
                try db.run("DELETE FROM approvers WHERE id = ?", [.text(a.id)])
                continue
            }
            a.signature = try sign(ClusterText.approver(id: a.id, name: a.name, publicKey: a.publicKey, nonce: a.nonce, signerId: me))
            try db.run("UPDATE approvers SET signer = ?, signature = ? WHERE id = ?", [.text(me), .text(a.signature), .text(a.id)])
        }
        for row in settingRows() where row.signerId != nil && row.signerId != me {
            guard let signer = row.signerId, let key = keys[signer], let signature = row.signature,
                  ClusterCrypto.verify(try ClusterText.setting(key: row.key, value: row.value, revision: row.revision, signerId: signer), signature: signature, publicKey: key) else { continue }
            try db.run("UPDATE settings SET signer = ?, signature = ? WHERE key = ?",
                       [.text(me), .text(try sign(ClusterText.setting(key: row.key, value: row.value, revision: row.revision, signerId: me))), .text(row.key)])
        }
        for var g in grants() where g.signerId != me {
            let key = keys[g.signerId] ?? approvers.first { $0.id == g.signerId }?.publicKey
            guard let key, ClusterCrypto.verify(try ClusterText.roleGrant(g, clusterId: cluster), signature: g.signature, publicKey: key) else {
                try db.run("DELETE FROM role_grants WHERE device_id = ?", [.text(g.deviceId)])
                continue
            }
            g.signerId = me
            g.signature = try sign(ClusterText.roleGrant(g, clusterId: cluster))
            try save(g)
        }
        if var p = voterPlan, p.signerId != me {
            p.signerId = me
            p.signature = try sign(ClusterText.voterPlan(p, clusterId: cluster))
            try savePlan(p)
        }
    }

    // MARK: Promotion

    /// What the owner signs to promote this copy's device. `knows` is what the approving device has seen of removals.
    func promotionFor(_ id: String, signerId: String, knows: (epoch: Int, revoked: [RevokedKey])? = nil, now: Int64) throws -> Promotion {
        let mine = revocations()
        return Promotion(clusterId: clusterId ?? "", deviceId: id, publicKey: try liveDevice(id).publicKey, fromHolder: coordinatorId ?? "", fromEpoch: coordinatorEpoch, toEpoch: coordinatorEpoch + 1,
                         membershipEpoch: max(epoch, knows?.epoch ?? 0), revoked: mine + (knows?.revoked ?? []).filter { !mine.contains($0) },
                         nonce: ClusterCrypto.randomNonceText(), expiresAt: now + Self.promotionTTL, signerId: signerId)
    }

    func revocations() -> [RevokedKey] {
        ((try? db.rows("SELECT device_id, public_key FROM revoked_keys ORDER BY public_key")) ?? []).map { RevokedKey(deviceId: $0["device_id"]!.string, publicKey: $0["public_key"]!.string) }
    }

    /// Makes this copy the cluster's kernel, with `me` as its coordinator, or changes nothing.
    func promote(_ p: Promotion, me: (id: String, publicKey: String), now: Int64, sign: (String) throws -> String) throws {
        func refuse(_ code: String, _ message: String, _ status: Int = 403) -> ClusterError { ClusterError(code: code, message: message, status: status) }
        guard let copy = copied, clusterId != nil else { throw refuse("no-copy", "This device has no copy of the cluster to go on from.", 404) }
        guard p.clusterId == clusterId, p.deviceId == me.id, p.publicKey == me.publicKey, let d = device(me.id), d.state != .removed, d.publicKey == me.publicKey, !isKeyRevoked(me.publicKey) else {
            throw refuse("mismatch", "This approval is for another device.")
        }
        guard d.roles.contains(.coordinator), let grant = coordinatorGrant(me) else {
            throw refuse("no-grant", "\(d.name) may not coordinate this cluster.")
        }
        guard p.fromHolder == coordinatorId, p.fromHolder != me.id, p.fromEpoch == coordinatorEpoch, p.toEpoch == p.fromEpoch + 1 else {
            throw refuse("stale-promotion", "Another device coordinates by now. Check which one, and try again.", 409)
        }
        guard now <= p.expiresAt, p.expiresAt <= now + Self.promotionTTL + 60_000 else { throw refuse("expired", "The approval expired. Try again.", 410) }
        if nonceUsed(p.nonce) { throw refuse("replayed", "This approval was already used.") }
        // At its own console the standby signs for itself: the owner let it coordinate, and is there now.
        guard let key = p.signerId == me.id ? me.publicKey : approverKey(p.signerId), !p.revoked.contains(where: { $0.publicKey == key || $0.publicKey == me.publicKey }) else {
            throw refuse("bad-approver", "The approval is not from a current owner device.")
        }
        guard ClusterCrypto.verify(try ClusterText.promotion(p), signature: p.signature, publicKey: key) else { throw refuse("bad-signature", "The signature does not verify.") }
        try transaction {
            try db.run("INSERT INTO used_nonces (nonce, at) VALUES (?, ?)", [.text(p.nonce), .int(now)])
            try become(me.id, grant: grant, since: copy, at: p.toEpoch, sign: sign)
            try setMeta("membership_epoch", String(max(epoch, p.membershipEpoch)))
            let next = try bumpEpoch()
            for r in p.revoked where !isKeyRevoked(r.publicKey) { try drop(r, epoch: next, now: now) }
            // It comes back as the standby, unless it was removed.
            let old = device(p.fromHolder)
            try setMeta("standby", old != nil && old?.state != .removed ? p.fromHolder : "")
        }
    }

    /// The owner's word that this member may coordinate.
    func coordinatorGrant(_ me: (id: String, publicKey: String)) -> RoleGrant? {
        grants().first { $0.deviceId == me.id && $0.publicKey == me.publicKey && $0.roles.contains(.coordinator) }
    }

    /// The grants that led to this copy's coordinator, and the one `me` has: what an app checks before it believes `me`.
    func proof(of me: (id: String, publicKey: String)? = nil) -> [GrantProof] {
        chain.map { GrantProof(grant: $0.grant, approver: $0.approver) } + (me.flatMap(coordinatorGrant).map { [GrantProof(grant: $0, approver: approver($0.signerId))] } ?? [])
    }

    /// The step every change of coordinator takes, whoever decided it.
    func become(_ me: String, grant: RoleGrant, since: KernelPosition?, at epoch: Int, sign: (String) throws -> String) throws {
        let old = coordinatorId
        let approver = approvers().first { $0.id == grant.signerId }
        try setMeta("chain", Self.json(Array((chain + [Succession(epoch: epoch, grant: grant, approver: approver)]).suffix(Self.chainKept))))
        try vouch(as: me, sign: sign)
        if let old, let d = device(old), d.state != .removed, d.roles.contains(.coordinator) {
            var back = RoleGrant(deviceId: old, publicKey: d.publicKey, roles: d.roles, epoch: self.epoch, signerId: me)
            back.signature = try sign(ClusterText.roleGrant(back, clusterId: clusterId ?? ""))
            try save(back)
        }
        // It reported to nobody. It was there until now, and from here on it is a device like the others.
        if let old, old != me { try db.run("UPDATE devices SET last_seen = MAX(last_seen, ?) WHERE id = ?", [.int(Int64(Date().timeIntervalSince1970 * 1000)), .text(old)]) }
        try setMeta("coordinator", me)
        try setMeta("coordinator_epoch", String(epoch))
        try db.run("UPDATE devices SET owner = 1 WHERE id = ?", [.text(me)])
        // What the last coordinator kept of a tab that left it isn't here.
        try db.run("DELETE FROM session_homes")
        if let since { try setMeta("since", Self.json(since)) } else { try db.run("DELETE FROM meta WHERE key = 'since'") }
        try db.run("DELETE FROM meta WHERE key LIKE 'local.%'")
        if let old { try setMeta("local.deposed", old) }
    }

    /// The last coordinator, until it is heard from as a member: its tabs go on elsewhere without a grace period.
    var deposedId: String? { meta("local.deposed") }
    func heardDeposed() throws { try db.run("DELETE FROM meta WHERE key = 'local.deposed'") }

    /// When the standby last asked, and up to where it has everything.
    var standbyHeard: (at: Int64, seq: Int64)? {
        guard let parts = meta("local.standby")?.split(separator: " ").compactMap({ Int64($0) }), parts.count == 2 else { return nil }
        return (parts[0], parts[1])
    }
    func hearStandby(seq: Int64, now: Int64) throws { try setMeta("local.standby", "\(now) \(seq)") }

    /// Says that the coordinator runs this tab. Without a row that is true of whichever device coordinates, also after a change.
    func claimOwn(_ id: String) throws {
        guard let me = coordinatorId else { return }
        try db.run("INSERT INTO sessions (id, device_id, epoch, state) VALUES (?, ?, 0, 'open') ON CONFLICT(id) DO UPDATE SET state = 'open' WHERE device_id = excluded.device_id AND state <> 'open'", [.text(id), .text(me)])
    }

    /// Whether the kernel has a word of its own about the tab.
    func knowsSession(_ id: String) -> Bool { ((try? db.rows("SELECT 1 AS n FROM sessions WHERE id = ?", [.text(id)])) ?? []).isEmpty == false }

    /// Open tabs a device runs, as far as the kernel says so itself.
    func sessions(on device: String) -> [SessionPlacement] {
        ((try? db.rows("SELECT * FROM sessions WHERE state = 'open' AND device_id = ? ORDER BY id", [.text(device)])) ?? []).map(sessionPlacement(from:))
    }

    private var chain: [Succession] { meta("chain").flatMap { Self.decode([Succession].self, $0) } ?? [] }

    /// A removal another owner device signed that this copy missed.
    func drop(_ r: RevokedKey, epoch: Int, now: Int64) throws {
        try db.run("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)", [.text(r.publicKey), .text(r.deviceId), .int(Int64(epoch)), .int(now)])
        if let d = devices().first(where: { $0.publicKey == r.publicKey }) { try dropDevice(d.id, now: now) }
        try db.run("DELETE FROM approvers WHERE public_key = ?", [.text(r.publicKey)])
        // A paired client gets no more alerts either.
        try db.run("UPDATE clients SET revoked_at = ?, push = NULL WHERE public_key = ? AND revoked_at IS NULL", [.int(now), .text(r.publicKey)])
    }

    /// Every device that coordinated so far and wasn't removed, by ID: a device that steps down still checks what they signed.
    func coordinatorKeys() -> [String: String] { Dictionary(uniqueKeysWithValues: devices().filter { $0.owner && $0.state != .removed }.map { ($0.id, $0.publicKey) }) }

    /// Answers one question with proof that this device coordinates.
    func leaderClaim(nonce: String, sign: (String) throws -> String) throws -> LeaderClaim {
        guard let clusterId, let me = coordinatorId.flatMap(device) else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
        var c = LeaderClaim(clusterId: clusterId, epoch: coordinatorEpoch, holder: me.id, publicKey: me.publicKey, name: me.name,
                            since: meta("since").flatMap { Self.decode(KernelPosition.self, $0) }, chain: chain, nonce: nonce)
        c.signature = try sign(ClusterText.leader(c))
        return c
    }

    /// A change that a device made after another one took over. Never applied anywhere: the owner reads it.
    struct Divergence {
        public var clusterId: String, epoch: Int, since: KernelPosition?
        /// The changes alone, or every table when they can't be told apart any more.
        public var body: [String: Any]
    }

    func divergence(since claim: LeaderClaim) throws -> Divergence {
        let since = claim.since.flatMap { $0.log == logHead?.log ? $0 : nil }
        var body = try since.flatMap { try copy(after: $0) } ?? [:]
        if body["changes"] == nil { body = ["tables": try everything()] }
        return Divergence(clusterId: clusterId ?? "", epoch: coordinatorEpoch, since: since, body: body)
    }

    /// The member list as another device may need it to find the next coordinator: who could be one.
    func successors() -> [RoleGrant] {
        grants().filter { g in g.roles.contains(.coordinator) && g.deviceId != coordinatorId && device(g.deviceId).map { $0.state != .removed && $0.publicKey == g.publicKey } == true }
    }
}
