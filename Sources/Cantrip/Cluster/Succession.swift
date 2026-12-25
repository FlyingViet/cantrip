import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// How a device finds out that another one coordinates now (design sections 4.3 and 12.1), and what the last
/// coordinator does then: it stops at once, keeps what it changed alone for the owner to look at, and joins again.
enum Succession {
    /// A device that may coordinate one day, or did.
    struct Candidate: Codable, Equatable { var id: String, key: String, name: String, address: String }

    static let path = "/cluster/v1/leader/"

    /// Asks one address who coordinates. Nil when nobody answers, or not with proof.
    static func ask(_ address: String, clusterId: String, rank: CoordinatorRank, trusted: [String: String], revoked: Set<String>, over member: ClusterMember, timeout: TimeInterval = 4) async -> LeaderClaim? {
        guard let address = try? ClusterMember.address(address) else { return nil }
        let nonce = UUID().uuidString.lowercased()
        guard let reply = try? await member.request(address, "GET", path + nonce, timeout: timeout), reply.status == 200,
              let data = try? JSONSerialization.data(withJSONObject: reply.json), let claim = try? JSONDecoder().decode(LeaderClaim.self, from: data) else { return nil }
        if let refusal = ClusterSuccession.refusal(claim, clusterId: clusterId, nonce: nonce, rank: rank, trusted: trusted, revoked: revoked) {
            if claim.holder != rank.holder || claim.epoch != rank.epoch { Log.write("cluster-leader: \(claim.holder) says it coordinates, but \(refusal)") }
            return nil
        }
        return claim
    }

    static func address(_ d: DeviceRecord) -> String? {
        ((try? JSONSerialization.jsonObject(with: Data(d.probeJSON.utf8))) as? [String: Any])?["address"] as? String
    }
}

/// On a coordinator with a standby: asks that one whether it took over, at the start and while it isn't heard. With
/// voters it asks every device that may have, for as long as this one doesn't hold the lease.
final class SuccessionWatch: @unchecked Sendable {
    static let shared = SuccessionWatch()
    var everySeconds = 3.0
    private let lock = NSLock()
    private var loop: Task<Void, Never>?

    /// Runs while this device coordinates and has a standby. `ready` says that the first answer, or none, is in.
    func start(_ host: ClusterHost, _ member: ClusterMember, ready: @escaping @Sendable () -> Void, stepped: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task.detached(priority: .userInitiated) { [self] in
                var first = true
                while !Task.isCancelled {
                    guard let (standby, voters) = host.withKernel({ ($0.standbyId != nil, $0.isReplicated) }), standby || voters else { break }
                    if voters ? !host.voting.leads : first || !StandbyFeed.shared.isHeard, await check(host, member) {
                        lock.withLock { loop = nil }
                        return stepped()
                    }
                    if first, !voters || host.voting.leads { first = false; ready() }
                    try? await Task.sleep(for: .seconds(first ? 1 : everySeconds)) // check:allow-timer: bounded; only with a standby or voters, and it asks only while the standby isn't heard or the lease isn't held
                }
                if first { ready() }
                lock.withLock { loop = nil }
            }
        }
    }

    func stop() { lock.withLock { loop?.cancel(); loop = nil } }

    /// True when another device coordinates and this one has stepped down.
    func check(_ host: ClusterHost, _ member: ClusterMember) async -> Bool {
        guard let (addresses, cluster, me, rank, revoked) = host.withKernel({ k -> ([String], String, DeviceRecord, CoordinatorRank, Set<String>)? in
            guard let me = k.coordinatorId.flatMap(k.device) else { return nil }
            let others = k.isReplicated ? k.successors().compactMap { k.device($0.deviceId) } : [k.standbyId.flatMap(k.device)].compactMap { $0 }
            return (others.compactMap(Succession.address), k.clusterId ?? "", me, k.rank, Set(k.revokedKeys()))
        }) ?? nil else { return false }
        var found: (claim: LeaderClaim, address: String)?
        for address in addresses where found == nil {
            if let claim = await Succession.ask(address, clusterId: cluster, rank: rank, trusted: [me.id: me.publicKey], revoked: revoked, over: member) { found = (claim, address) }
        }
        guard let (claim, address) = found else { return false }
        do {
            try host.stepDown(for: claim, at: address)
            member.reload()
            return true
        } catch {
            Log.write("cluster-leader: \(claim.holder) coordinates now, but this device couldn't step down: \(error)")
            return false
        }
    }
}

/// What a deposed coordinator changed after the other device took over: sealed to this device's own key, never sent
/// anywhere or applied, gone after 30 days.
enum SplitSnapshot {
    struct Saved: Codable {
        var id: String, at: Int64, epoch: Int, holder: String, holderName: String
        var key: String, nonce: String, cipher: String
    }
    struct Item: Equatable { var kind: String, what: String }
    static let keepMs: Int64 = 30 * 86_400_000

    static func folder(_ host: ClusterHost) -> URL { host.folder.appendingPathComponent("snapshots") }

    static func save(_ d: ClusterKernel.Divergence, for claim: LeaderClaim, host: ClusterHost, now: Int64) throws -> Saved {
        var key = ClusterCrypto.randomKey()
        defer { ClusterCrypto.wipe(&key) }
        let plain = try JSONSerialization.data(withJSONObject: d.body, options: [.sortedKeys])
        guard let sealed = ClusterCrypto.seal(key, to: try host.deviceKey().publicKey) else { throw ClusterError(code: "seal", message: "Couldn't seal what this device changed alone.", status: 500) }
        let (nonce, cipher) = ClusterCrypto.secretboxEncrypt([UInt8](plain), key: key)
        let saved = Saved(id: "\(now)", at: now, epoch: d.epoch, holder: claim.holder, holderName: claim.name, key: sealed, nonce: nonce, cipher: cipher)
        try PrivateFile.write(saved, to: folder(host).appendingPathComponent("\(saved.id).json"))
        return saved
    }

    /// Newest first; removes the ones that are too old.
    static func all(_ host: ClusterHost, now: Int64) -> [Saved] {
        let names = (try? FileManager.default.contentsOfDirectory(at: folder(host), includingPropertiesForKeys: nil)) ?? []
        return names.compactMap { file in
            guard let s = try? PrivateFile.read(Saved.self, from: file) else { return nil }
            guard now - s.at < keepMs else { try? FileManager.default.removeItem(at: file); return nil }
            return s
        }.sorted { $0.at > $1.at }
    }

    static func forget(_ id: String, _ host: ClusterHost) throws {
        guard Int64(id) != nil else { throw ClusterError(code: "no-snapshot", message: "No such snapshot.", status: 404) }
        try FileManager.default.removeItem(at: folder(host).appendingPathComponent("\(id).json"))
    }

    static func open(_ s: Saved, _ host: ClusterHost) throws -> [String: Any] {
        guard var key = ClusterCrypto.openSealed(s.key, device: try host.deviceKey()) else { throw ClusterError(code: "sealed", message: "This device can't open that snapshot any more: its cluster key changed.", status: 409) }
        defer { ClusterCrypto.wipe(&key) }
        guard let plain = ClusterCrypto.secretboxDecrypt(cipher: s.cipher, nonce: s.nonce, key: key),
              let body = try JSONSerialization.jsonObject(with: Data(plain)) as? [String: Any] else { throw ClusterError(code: "damaged", message: "That snapshot is damaged.", status: 409) }
        return body
    }

    /// One line per change that means something to a person. Values of settings aren't repeated.
    static func items(_ body: [String: Any]) -> [Item] {
        let changes: [(String, Bool, [String: Any])] = (body["changes"] as? [[String: Any]])?.map { ($0["t"] as? String ?? "", $0["o"] as? String == "del", $0["r"] as? [String: Any] ?? [:]) }
            ?? (body["tables"] as? [String: [[String: Any]]] ?? [:]).sorted { $0.key < $1.key }.flatMap { t, rows in rows.map { (t, false, $0) } }
        func s(_ r: [String: Any], _ k: String) -> String { r[k].map { "\($0)" } ?? "" }
        var out: [Item] = []
        for (table, gone, r) in changes {
            let item: Item
            switch table {
            case "holds": item = Item(kind: "Hold", what: gone ? "lifted \(s(r, "id"))" : "\(s(r, "scope")): \(s(r, "reason")) (from \(s(r, "source")))")
            case "settings": item = Item(kind: "Setting", what: s(r, "key"))
            case "devices": item = Item(kind: "Device", what: gone ? "\(s(r, "id")) removed" : "\(s(r, "name")): \(s(r, "state"))")
            case "revoked_keys": item = Item(kind: "Removed key", what: s(r, "device_id"))
            case "approvers": item = Item(kind: "Approver", what: gone ? "\(s(r, "id")) removed" : s(r, "name"))
            case "sessions": item = Item(kind: "Tab", what: "\(s(r, "id").prefix(8)) on \(s(r, "device_id")), \(s(r, "state"))")
            case "intents": item = Item(kind: "Outside action", what: "\(s(r, "kind")) in tab \(s(r, "session_id").prefix(8)): \(s(r, "state"))")
            case "services": item = Item(kind: "Service", what: "\(s(r, "name")) \(s(r, "state"))")
            case "secrets": item = Item(kind: "Secret", what: "\(s(r, "name")) (value not shown)")
            default: continue
            }
            if out.last != item { out.append(item) }
        }
        return out
    }
}

extension ClusterHost {
    /// Another device coordinates: this one stops within this call. What it changed alone is saved first, then it is a member, then its records go.
    func stepDown(for claim: LeaderClaim, at address: String, now: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) throws {
        let lines = try retireKernel { k in
            guard let me = k.coordinatorId.flatMap(k.device) else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
            // With voters nothing changed here alone: what the others don't have was never acknowledged.
            let saved = k.isReplicated ? "none" : try SplitSnapshot.save(k.divergence(since: claim), for: claim, host: self, now: now).id
            // The tabs it ran are the cluster's to give: the new coordinator says which of them are still its own.
            let runner = ClusterRunner(), folder = folder
            runner.folder = { folder }
            let mine = k.sessions(on: me.id)
            try runner.change { s in for t in mine { s.hosted[t.id] = .init(epoch: t.epoch) } }
            let others = k.successors().compactMap { g in k.device(g.deviceId).flatMap { d in Succession.address(d).map { Succession.Candidate(id: d.id, key: d.publicKey, name: d.name, address: $0) } } }
            var m = ClusterMember.Membership(address: address, clusterId: claim.clusterId, clusterName: k.clusterName, deviceId: me.id, coordinatorId: claim.holder, coordinatorName: claim.name,
                                             coordinatorKey: claim.publicKey, roles: me.roles.map(\.rawValue))
            m.coordinatorEpoch = claim.epoch
            m.followed = k.coordinatorKeys()
            m.revoked = k.revokedKeys()
            m.clients = k.clients()
            m.hosts = k.clientHosts()
            m.candidates = others.filter { $0.id != claim.holder }
            m.seeded = true
            try PrivateFile.write(m, to: folder.appendingPathComponent("membership.json"))
            return saved
        }
        TabShipper.copyOwn(false)
        TabShips.removeAll(host: self)
        Log.write("cluster-leader: \(claim.holder) coordinates since epoch \(claim.epoch); this device stepped down and kept its own changes as snapshot \(lines)")
    }

    /// A change of role that was cut off after its last file but one: the newer of the two counts.
    func settleFiles() {
        guard hasCluster else { return }
        let file = folder.appendingPathComponent("membership.json")
        guard let m = try? PrivateFile.read(ClusterMember.Membership.self, from: file), let k = openKernel(), k.clusterId == m.clusterId, let me = k.coordinatorId else { return }
        if CoordinatorRank(epoch: m.coordinatorEpoch ?? 1, holder: m.coordinatorId) < k.rank, me == m.deviceId {
            try? FileManager.default.removeItem(at: file)
        } else if CoordinatorRank(epoch: m.coordinatorEpoch ?? 1, holder: m.coordinatorId) > k.rank {
            try? retireKernel { _ in }
        }
    }
}
#endif
