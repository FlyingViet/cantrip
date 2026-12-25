import Foundation
#if canImport(CantripCluster)
import CantripCluster
import CryptoKit

/// Paired clients with a key of their own, on every full member (design section 12.5): who may connect, the pass
/// each gets for its signature, and what ends with a removal. The records are in CantripCluster (`ClusterClient`).
/// Without a cluster nothing here opens a file or keeps anything. Mirrors clients.ts.
final class ClusterClientKeys: @unchecked Sendable {
    static let challengeMs: UInt64 = 60_000
    static let passMs: UInt64 = 60 * 60_000
    /// A member that hasn't heard its coordinator for this long can't know who was removed since.
    static let cutOffMs: UInt64 = 5 * 60_000
    private static let passesEach = 8
    /// Whose forwarded request it is when it came from the coordinator's own app.
    static let ownApp = "local"

    weak var host: ClusterHost!
    weak var member: ClusterMember?
    var ticks: () -> UInt64 = ServiceRunner.clock

    /// Its open connections, streams, watches and notifications end now.
    var gone: (@Sendable (_ client: String) -> Void)?
    /// This device's pairing tokens, the one that counts first, and how it gets a new one.
    var tokens: (@MainActor () -> [String])?
    var replaceToken: (@MainActor () -> Void)?
    /// The list is new.
    var onChange: (@Sendable () -> Void)?

    private struct Pass { var client: String, until: UInt64 }
    private let secret = SymmetricKey(size: .bits256)
    // Under `lock`, which is never held while the host or the member is asked anything.
    private let lock = NSLock()
    private var used: [String: UInt64] = [:]
    private var passes: [String: Pass] = [:]
    /// The other members' LAN keys by client: never written down.
    private var lan: [String: [String: String]] = [:]
    private var lanSent: [String]?
    private var notLeading: UInt64?

    private struct Role {
        var me, cluster: String
        var epoch: Int
        var leader: String
        var leads: Bool
        /// Who was removed may be out of date.
        var stale: Bool
        var clients: [ClusterClient]
        var revoked: Set<String>
        var hosts: [ClientHost]
        func removed(_ c: ClusterClient) -> Bool { c.revokedAt != nil || revoked.contains(c.publicKey) }
    }

    struct Caller {
        var client: ClusterClient
        /// Only who coordinates: this device doesn't know whether the client was removed.
        var limited: Bool
    }

    private func role() -> Role? {
        if let m = member?.membership {
            let silence = member?.silence()
            return Role(me: m.deviceId, cluster: m.clusterId, epoch: m.coordinatorEpoch ?? 1, leader: m.coordinatorId, leads: false,
                        stale: silence.map { $0 > Self.cutOffMs } ?? true, clients: m.clients ?? [], revoked: Set(m.revoked ?? []), hosts: m.hosts ?? [])
        }
        guard host.hasCluster, let (found, replicated) = host.withKernel({ k -> (Role, Bool)? in
            guard let me = k.coordinatorId else { return nil }
            return (Role(me: me, cluster: k.clusterId ?? "", epoch: k.coordinatorEpoch, leader: me, leads: true, stale: false,
                         clients: k.clients(), revoked: Set(k.revokedKeys()), hosts: k.clientHosts()), k.isReplicated)
        }) ?? nil else { return nil }
        var r = found
        r.leads = !replicated || host.voting.leads
        let since = lock.withLock { () -> UInt64? in
            notLeading = r.leads ? nil : notLeading ?? ticks()
            return notLeading
        }
        r.stale = since.map { ticks() - $0 > Self.cutOffMs } ?? false
        return r
    }

    var isActive: Bool { role() != nil }

    /// Whether a browser page at `origin` came from a full member of this cluster.
    func isPage(_ origin: String) -> Bool {
        guard let r = role(), r.hosts.count > 1 else { return false }
        return r.hosts.contains { ClusterClients.origin($0.url) == origin }
    }

    private func need() throws -> Role {
        guard let r = role() else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
        return r
    }

    /// The client when this device takes it: any that paired with the coordinator, or with this device itself.
    private func accepted(_ r: Role, _ id: String) throws -> Caller {
        guard let client = r.clients.first(where: { $0.id == id }) else { throw ClusterError(code: "unknown-client", message: "This device isn't paired here.", status: 401) }
        guard !r.removed(client) else { throw ClusterError(code: "revoked", message: "This device was removed from the cluster. Pair it again.", status: 401) }
        let own = client.via.contains { $0.member == r.me }
        guard client.main || own else { throw ClusterError(code: "elsewhere", message: "This device is paired with another device of the cluster only.", status: 403) }
        // Paired here, it has this device's token anyway, which a removal can't change while nobody hears of it.
        return Caller(client: client, limited: r.stale && !own)
    }

    // MARK: Proof

    private static func url(_ bytes: some Sequence<UInt8>) -> String {
        Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func random(_ count: Int) -> String { url((0..<count).map { _ in UInt8.random(in: .min ... .max) }) }

    /// Good for one answer within a minute, from this run of Cantrip only. Nothing is kept until it is used.
    func challenge() throws -> [String: Any] {
        let r = try need(), body = "\(ticks()).\(Self.random(16))"
        let mac = HMAC<SHA256>.authenticationCode(for: Data(body.utf8), using: secret)
        return ["cluster": r.cluster, "member": r.me, "challenge": "\(body).\(Self.url(mac))"]
    }

    private func use(_ challenge: String) throws {
        let refused = ClusterError(code: "challenge", message: "Ask for a new challenge.", status: 409)
        let parts = challenge.split(separator: ".", omittingEmptySubsequences: false).map(String.init), now = ticks()
        guard parts.count == 3, let at = UInt64(parts[0]), at <= now, now - at <= Self.challengeMs else { throw refused }
        let padded = parts[2].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let mac = Data(base64Encoded: padded + String(repeating: "=", count: (4 - padded.count % 4) % 4)),
              HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Data("\(parts[0]).\(parts[1])".utf8), using: secret) else { throw refused }
        // By what was signed: the same code has more than one spelling in base64.
        let fresh = lock.withLock { () -> Bool in
            used = used.filter { now - min(now, $0.value) <= 2 * Self.challengeMs }
            return used.updateValue(now, forKey: "\(parts[0]).\(parts[1])") == nil
        }
        guard fresh else { throw refused }
    }

    // MARK: What clients ask

    /// The caller showed `token`, this device's pairing token.
    func enroll(_ body: [String: Any], token: String) async throws -> [String: Any] {
        let r = try need(), challenge = body["challenge"] as? String ?? ""
        try use(challenge)
        let e = try ClusterClients.checkEnroll(body, cluster: r.cluster, member: r.me), grant = ClusterClients.grant(token), id = ClusterClients.id(e.publicKey)
        if let member, let m = member.membership {
            let said: [String: Any] = ["name": e.name, "kind": e.kind, "publicKey": e.publicKey, "challenge": challenge, "signature": body["signature"] as? String ?? "", "grant": grant]
            let offline = ClusterError(code: "offline", message: "The device that coordinates the cluster doesn't answer right now.", status: 503)
            guard let data = try? JSONSerialization.data(withJSONObject: said),
                  let reply = try? await member.request(m.address, "POST", "/cluster/v1/client", body: data, signedAs: m.deviceId) else { throw offline }
            guard reply.status == 200 else {
                throw ClusterError(code: reply.json["code"] as? String ?? "refused", message: reply.json["error"] as? String ?? "The cluster refused this device.", status: reply.status)
            }
            // Heartbeats bring the list one after the other: once this client is on it, every later one has it too.
            let until = ticks() + 5_000
            while role()?.clients.contains(where: { $0.id == id }) != true {
                guard ticks() <= until else { throw offline }
                if await member.beat() != .ok { try await Task.sleep(for: .milliseconds(50)) } // check:allow-timer: another heartbeat is on its way; five seconds at most
            }
        } else {
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            guard try host.withKernel({ try $0.enrollClient(e, via: .init(member: r.me, grant: grant), now: now) }) != nil else {
                throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404)
            }
            changed()
        }
        return ["client": id, "cluster": r.cluster, "member": r.me, "main": try need().clients.first { $0.id == id }?.main ?? false]
    }

    /// No token: the client's key is the proof, for this device only.
    func session(_ body: [String: Any]) throws -> [String: Any] {
        let r = try need(), id = body["client"] as? String ?? "", challenge = body["challenge"] as? String ?? ""
        try use(challenge)
        let caller = try accepted(r, id)
        guard ClusterCrypto.verify(try ClusterClients.sessionText(cluster: r.cluster, member: r.me, client: id, challenge: challenge),
                                   signature: body["signature"] as? String ?? "", publicKey: caller.client.publicKey) else {
            throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 401)
        }
        let pass = Self.random(32), now = ticks()
        lock.withLock {
            passes = passes.filter { $0.value.until > now }
            let mine = passes.filter { $0.value.client == id }.sorted { $0.value.until < $1.value.until }
            for old in mine.dropLast(Self.passesEach - 1) { passes[old.key] = nil }
            passes[ClusterCrypto.hashHex(pass)] = Pass(client: id, until: now + Self.passMs)
        }
        return members(r, id).merging(["digest": digest(r, id), "pass": pass, "seconds": Int(Self.passMs / 1000), "limited": caller.limited]) { $1 }
    }

    /// Who coordinates and how to reach every full member. `leads` is only true on the coordinator itself.
    func members(_ client: String?) throws -> [String: Any] { members(try need(), client) }

    private func members(_ r: Role, _ client: String?) -> [String: Any] {
        let others = lock.withLock { lan }
        return ["cluster": r.cluster, "member": r.me, "epoch": r.epoch, "leader": r.leader, "leads": r.leads,
                "members": r.hosts.map { h -> [String: Any] in
                    guard let client, let key = h.id == r.me ? lanKey(client) : others[h.id]?[client] else { return h.json }
                    return h.json.merging(["lan": key]) { $1 }
                }]
    }

    private func digest(_ r: Role, _ client: String) -> String {
        let list = members(r, client)["members"] ?? []
        return String(ClusterCrypto.hashHex(String(decoding: (try? JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])) ?? Data(), as: UTF8.self)).prefix(12))
    }

    /// The client behind a pass, looked up anew each time: a removal counts at once. Without a pass nothing is opened.
    func caller(_ pass: String) -> Caller? { admitted(pass)?.caller }

    /// `rank`: epoch and ID of the coordinator this device knows and a digest of the list; a client that has others signs in again.
    func admitted(_ pass: String) -> (caller: Caller, rank: String)? {
        guard !pass.isEmpty, lock.withLock({ !passes.isEmpty }) else { return nil }
        let hash = ClusterCrypto.hashHex(pass), now = ticks()
        guard let held = lock.withLock({ passes[hash] }), held.until > now, let r = role(), let caller = try? accepted(r, held.client) else { return nil }
        return (caller, "\(r.epoch);\(r.leader);\(digest(r, held.client))")
    }

    // MARK: The LAN port

    private func lanKey(_ client: String) -> String? {
        guard let key = (try? host.deviceKey()).flatMap({ Data(base64Encoded: $0.secretKey) }) else { return nil }
        return Self.url(HMAC<SHA256>.authenticationCode(for: Data("cantrip-client-lan/v1|\(client)".utf8), using: SymmetricKey(data: key)))
    }

    /// Each client's key for its connections to the LAN port. It opens the way only: every request still needs a pass.
    func lanKeys() -> [String: String] {
        guard let r = role() else { return [:] }
        return Dictionary(uniqueKeysWithValues: r.clients.compactMap { c in (try? accepted(r, c.id)).flatMap { _ in lanKey(c.id) }.map { (c.id, $0) } })
    }

    // MARK: Between the members

    /// Why this member doesn't take a request the coordinator forwards. `claim` is whom it says it asks for: part of what
    /// it signed, together with the method, the target with its query and the body (design section 12.2).
    func refusal(of claim: Any?) async -> ClusterError? {
        guard let member, let m = member.membership else { return ClusterError(code: "not-member", message: "This device left the cluster.", status: 403) }
        guard let claim else {
            // An older coordinator has no list of clients and names none.
            return m.clients == nil ? nil : ClusterError(code: "no-client", message: "The request doesn't say which device it is from.", status: 403)
        }
        let id = claim as? String ?? ""
        if id == Self.ownApp || id == RemoteControlServer.tokenCaller { return nil }
        // Enrolled a moment ago: the next heartbeat brings it.
        for _ in 0..<40 where id.hasPrefix(ClusterClients.prefix) && role()?.clients.contains(where: { $0.id == id }) != true {
            guard await member.beat() == .busy else { break }
            try? await Task.sleep(for: .milliseconds(50)) // check:allow-timer: another heartbeat is on its way; two seconds at most
        }
        do {
            let r = try need(), caller = try accepted(r, id)
            guard caller.client.main || caller.client.via.contains(where: { $0.member == r.leader }) else { throw ClusterError(code: "elsewhere", message: "This device is paired with another device of the cluster only.", status: 403) }
            return caller.limited ? ClusterError(code: "cut-off", message: "\(host.ownName) can't check right now that this device is still paired.", status: 503) : nil
        } catch {
            // Not 401: the client's pass is the coordinator's, and still good there.
            let e = error as? ClusterError
            return ClusterError(code: e?.code ?? "refused", message: e?.message ?? "The request was refused.", status: 403)
        }
    }

    /// What this member's heartbeat says: its LAN keys, and removals the coordinator has missed.
    func report(_ m: ClusterMember.Membership, probing: Bool) -> [String: Any]? {
        let live = (m.clients ?? []).filter { $0.revokedAt == nil }, heard = Set(m.revoked ?? [])
        let revoked = live.filter { heard.contains($0.publicKey) }.map(\.publicKey)
        let ids = live.filter { $0.main && !heard.contains($0.publicKey) }.map(\.id)
        let news = lock.withLock { () -> Bool in
            defer { lanSent = ids }
            return lanSent != ids
        }
        guard probing || news || !revoked.isEmpty else { return nil }
        return ["lan": Dictionary(uniqueKeysWithValues: ids.compactMap { id in lanKey(id).map { (id, $0) } }), "revoked": revoked]
    }

    /// The next heartbeat says everything again: it goes to another coordinator, or the last one didn't arrive.
    func reportAgain() { lock.withLock { lanSent = nil } }

    /// On the coordinator: a full member's heartbeat. True when the list changed; `changed` then has to wait until the kernel is free.
    func heard(_ device: String, _ said: Any?, _ k: ClusterKernel, now: Int64) throws -> Bool {
        guard let said = said as? [String: Any] else { return false }
        if let keys = said["lan"] as? [String: Any] {
            let kept = keys.compactMapValues { $0 as? String }.filter { $0.value.count < 100 }.prefix(200)
            lock.withLock { lan[device] = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) }) }
        }
        let before = k.epoch
        try k.mergeRevokedClients(said["revoked"] as? [String] ?? [], now: now)
        return k.epoch != before
    }

    /// After any change of the list: a removed client's connections end, and so does a pairing token it knew.
    func changed() {
        if let r = role() { enforce(r) }
        onChange?()
    }

    private func enforce(_ r: Role) {
        let removed = r.clients.filter(r.removed), ids = Set(removed.map(\.id))
        guard !ids.isEmpty else { return }
        lock.withLock { passes = passes.filter { !ids.contains($0.value.client) } }
        ids.forEach { gone?($0) }
        let grants = Set(removed.flatMap(\.via).filter { $0.member == r.me }.map(\.grant))
        guard !grants.isEmpty else { return }
        let settle: @MainActor () -> Void = { [self] in
            guard let tokens, let replaceToken, tokens().contains(where: { grants.contains(ClusterClients.grant($0)) }) else { return }
            replaceToken()
            Log.write("cluster-clients: a removed device knew this device's pairing token, so it was replaced")
        }
        if Thread.isMainThread { MainActor.assumeIsolated(settle) } else { DispatchQueue.main.async { MainActor.assumeIsolated(settle) } }
    }
}
#endif
