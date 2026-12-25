import CryptoKit
import Foundation

// Paired clients with a key of their own (design section 12.5). A phone, a browser or another PC is known to the
// cluster by its public key, so it reaches the next coordinator without pairing again, and one of them can be
// removed without the others noticing. The records hold no secret. Mirrors clients.ts.

public struct ClusterClient: Codable, Equatable, Sendable {
    /// Which device a client paired with, and with which of its pairing tokens (a digest).
    public struct Via: Codable, Equatable, Sendable {
        public var member, grant: String
        public init(member: String, grant: String) { (self.member, self.grant) = (member, grant) }
    }

    public var id, name, kind, publicKey: String
    public var via: [Via]
    /// It paired with the coordinator, so it may use every full member.
    public var main: Bool
    public var createdAt: Int64
    /// Kept after a removal, so that no older copy brings the client back.
    public var revokedAt: Int64?

    public init(id: String, name: String, kind: String, publicKey: String, via: [Via], main: Bool, createdAt: Int64, revokedAt: Int64? = nil) {
        (self.id, self.name, self.kind, self.publicKey) = (id, name, kind, publicKey)
        (self.via, self.main, self.createdAt, self.revokedAt) = (via, main, createdAt, revokedAt)
    }

    public var json: [String: Any] {
        ["id": id, "name": name, "kind": kind, "publicKey": publicKey, "via": via.map { ["member": $0.member, "grant": $0.grant] },
         "main": main, "createdAt": createdAt, "revokedAt": revokedAt as Any? ?? NSNull()]
    }
}

/// Where a client's app hears about its tabs, whichever device coordinates. `mark` is what it recognises its alerts by.
public struct ClientPush: Codable, Equatable, Sendable {
    public var installationID, serverID, deviceToken, environment, topic, mark: String
    public var inputNeeded: Bool
    public init(installationID: String, serverID: String, deviceToken: String, environment: String, topic: String, mark: String, inputNeeded: Bool) {
        (self.installationID, self.serverID, self.deviceToken, self.environment) = (installationID, serverID, deviceToken, environment)
        (self.topic, self.mark, self.inputNeeded) = (topic, mark, inputNeeded)
    }
}

/// A full member as a client reaches it.
public struct ClientHost: Codable, Equatable, Sendable {
    public var id, name, url: String
    public var direct: [String]
    public init(id: String, name: String, url: String, direct: [String]) { (self.id, self.name, self.url, self.direct) = (id, name, url, direct) }
    public var json: [String: Any] { ["id": id, "name": name, "url": url, "direct": direct] }
}

public enum ClusterClients {
    /// Not `client:`, which is for keys that approve.
    public static let prefix = "app:"
    public static let kinds: Set = ["phone", "tablet", "watch", "mac", "windows", "browser"]
    static let most = 200

    public struct Enrolment: Equatable, Sendable { public var name, kind, publicKey: String }

    public static func id(_ publicKey: String) -> String {
        prefix + SHA256.hash(data: Data(publicKey.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// As a browser writes it in `Origin`; nil for an address without encryption, except this machine's own.
    public static func origin(_ url: String) -> String? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(), !host.isEmpty,
              scheme == "https" || (scheme == "http" && host == "127.0.0.1") else { return nil }
        let port = c.port.flatMap { $0 == (scheme == "https" ? 443 : 80) ? nil : ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    public static func grant(_ token: String) -> String { String(ClusterCrypto.hashHex("cantrip-pairing-grant|\(token)").prefix(24)) }

    public static func enrollText(cluster: String, member: String, name: String, kind: String, publicKey: String, challenge: String) throws -> String {
        try ClusterText.canonical("client-enroll", [("cluster", cluster), ("member", member), ("name", name), ("kind", kind), ("key", publicKey), ("challenge", challenge)])
    }

    /// What a device signs so that an app knows who answers: a LAN key says less, since every device that coordinated has held it.
    public static func answerText(cluster: String, member: String, client: String, nonce: String, said: String) throws -> String {
        try ClusterText.canonical("client-answer", [("cluster", cluster), ("member", member), ("client", client), ("nonce", nonce), ("said", SHA256.hash(data: Data(said.utf8)).map { String(format: "%02x", $0) }.joined())])
    }

    public static func sessionText(cluster: String, member: String, client: String, challenge: String) throws -> String {
        try ClusterText.canonical("client-session", [("cluster", cluster), ("member", member), ("client", client), ("challenge", challenge)])
    }

    /// What a client asks to be known as. Throws when its key doesn't prove it.
    public static func checkEnroll(_ body: [String: Any], cluster: String, member: String) throws -> Enrolment {
        func text(_ key: String) -> String { body[key] as? String ?? "" }
        let e = Enrolment(name: text("name"), kind: text("kind"), publicKey: text("publicKey"))
        guard let bytes = ClusterCrypto.bytes(e.publicKey), [32, 65].contains(bytes.count), ClusterCrypto.b64(bytes) == e.publicKey else {
            throw ClusterError(code: "bad-key", message: "Malformed client key.")
        }
        guard !e.name.isEmpty, e.name == ClusterKernel.plainName(e.name), kinds.contains(e.kind) else {
            throw ClusterError(code: "bad-request", message: "Send the device's name and kind.")
        }
        let signed = try enrollText(cluster: cluster, member: member, name: e.name, kind: e.kind, publicKey: e.publicKey, challenge: String(text("challenge").prefix(200)))
        guard ClusterCrypto.verify(signed, signature: text("signature"), publicKey: e.publicKey) else {
            throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 403)
        }
        return e
    }
}

public extension ClusterKernel {
    /// Removed ones too.
    func clients() -> [ClusterClient] {
        ((try? db.rows("SELECT * FROM clients ORDER BY created_at, id")) ?? []).map { r in
            ClusterClient(id: r["id"]!.string, name: r["name"]!.string, kind: r["kind"]!.string, publicKey: r["public_key"]!.string,
                          via: Self.decode([ClusterClient.Via].self, r["via"]!.string) ?? [], main: r["main"]!.int == 1,
                          createdAt: r["created_at"]!.int, revokedAt: r["revoked_at"]!.isNull ? nil : r["revoked_at"]!.int)
        }
    }

    /// `via` is the device that saw the pairing token: this coordinator, or the member whose signed request brought it.
    @discardableResult
    func enrollClient(_ e: ClusterClients.Enrolment, via: ClusterClient.Via, now: Int64) throws -> ClusterClient {
        try db.transaction {
            let gone = ClusterError(code: "revoked", message: "This device was removed from the cluster.", status: 403)
            guard !isKeyRevoked(e.publicKey), !devices(includeRemoved: true).contains(where: { $0.publicKey == e.publicKey }) else { throw gone }
            let all = clients(), id = ClusterClients.id(e.publicKey), old = all.first { $0.id == id }
            if old?.revokedAt != nil { throw gone }
            if old == nil, all.filter({ $0.revokedAt == nil }).count >= ClusterClients.most {
                throw ClusterError(code: "too-many", message: "Too many devices are paired. Remove one in Settings › Devices first.", status: 429)
            }
            let vias = ((old?.via ?? []).filter { $0.member != via.member } + [via]).sorted { $0.member.utf8.lexicographicallyPrecedes($1.member.utf8) }
            let main = old?.main == true || via.member == coordinatorId
            try db.run("""
            INSERT INTO clients (id, name, kind, public_key, via, main, push, created_at, revoked_at) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, NULL)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, kind = excluded.kind, via = excluded.via, main = excluded.main
            """, [.text(id), .text(e.name), .text(e.kind), .text(e.publicKey), .text(Self.json(vias)), .int(main ? 1 : 0), .int(now)])
            return clients().first { $0.id == id }!
        }
    }

    private func bury(_ c: ClusterClient, now: Int64) throws {
        let next = try bumpEpoch()
        try db.run("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)", [.text(c.publicKey), .text(c.id), .int(Int64(next)), .int(now)])
        try db.run("UPDATE clients SET revoked_at = ?, push = NULL WHERE id = ?", [.int(now), .text(c.id)])
    }

    /// Only an owner's signature removes a client: one client can't remove the others. Returns those that were added
    /// with the same pairing token, which may be the same person's second key.
    @discardableResult
    func revokeClient(_ id: String, signerId: String, signature: String, now: Int64) throws -> [ClusterClient] {
        try db.transaction {
            let all = clients().filter { $0.revokedAt == nil }
            guard let c = all.first(where: { $0.id == id }) else { throw ClusterError(code: "no-client", message: "That device is no longer paired.", status: 404) }
            guard let key = approverKey(signerId),
                  ClusterCrypto.verify(try ClusterText.approverRevoke(id: id, publicKey: c.publicKey, epoch: epoch, signerId: signerId), signature: signature, publicKey: key) else {
                throw ClusterError(code: "bad-signature", message: "The signature does not verify.", status: 403)
            }
            try bury(c, now: now)
            return all.filter { other in other.id != id && other.via.contains(where: c.via.contains) }
        }
    }

    /// Removals a member heard of from the last coordinator and this one missed. They only add up.
    func mergeRevokedClients(_ keys: [String], now: Int64) throws {
        guard !keys.isEmpty else { return }
        try db.transaction {
            for c in clients() where c.revokedAt == nil && keys.contains(c.publicKey) { try bury(c, now: now) }
        }
    }

    /// One app holds one key, so it has one registration. Nil: no more alerts.
    func setClientPush(_ id: String, _ push: ClientPush?) throws {
        try db.transaction {
            guard clients().contains(where: { $0.id == id && $0.revokedAt == nil }) else {
                throw ClusterError(code: "no-client", message: "That device is no longer paired.", status: 404)
            }
            // An app that was set up again has a new key, and its old one would bring every alert twice.
            if let push {
                for (other, p) in clientPush() where other != id && p.deviceToken == push.deviceToken && p.topic == push.topic && p.serverID == push.serverID {
                    try db.run("UPDATE clients SET push = NULL WHERE id = ?", [.text(other)])
                }
            }
            try db.run("UPDATE clients SET push = ? WHERE id = ?", [push.map { .text(Self.json($0)) } ?? .null, .text(id)])
        }
    }

    func clientPush() -> [String: ClientPush] {
        let rows = (try? db.rows("SELECT id, push FROM clients WHERE revoked_at IS NULL AND push IS NOT NULL")) ?? []
        return Dictionary(uniqueKeysWithValues: rows.compactMap { r in Self.decode(ClientPush.self, r["push"]!.string).map { (r["id"]!.string, $0) } })
    }

    func clientHosts() -> [ClientHost] {
        devices().filter { $0.tier == .member }.map { d in
            let probe = (try? JSONSerialization.jsonObject(with: Data(d.probeJSON.utf8))) as? [String: Any]
            let direct = (probe?["direct"] as? [Any] ?? []).compactMap { $0 as? String }.prefix(4)
            return ClientHost(id: d.id, name: d.name, url: probe?["address"] as? String ?? "", direct: Array(direct))
        }
    }
}
