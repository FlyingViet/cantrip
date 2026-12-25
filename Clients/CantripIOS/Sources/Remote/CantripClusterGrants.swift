import CryptoKit
import Foundation

/// What the device that coordinates said last: who else may. A member that claims to coordinate must be in `keys`, or
/// show a grant since `epoch` that one of them signed. The same rule as `mayCoordinate` in leader.ts and
/// ClusterStandby.swift; `Tests/Fixtures/cluster/grants.json` is checked by all three.
struct CantripClusterKnowledge: Codable, Equatable {
    struct Revoked: Codable, Hashable {
        let deviceId: String
        let publicKey: String
    }

    var epoch = 0
    var revoked: [Revoked] = []
    var keys: [String: String] = [:]

    init(epoch: Int = 0, revoked: [Revoked] = [], keys: [String: String] = [:]) {
        (self.epoch, self.revoked, self.keys) = (epoch, revoked, keys)
    }

    /// Nil when it can't be read as a whole: half of it would believe too much or too little.
    init?(_ value: Any?) {
        guard let value, let read = CantripClusterGrant.read(Self.self, value), read.epoch >= 0 else { return nil }
        self = read
    }

    /// The devices that may coordinate, with their keys.
    func mayCoordinate(cluster: String, proof: Any?) -> [String: String] {
        let steps = proof.flatMap { CantripClusterGrant.read([CantripClusterGrant.Step].self, $0) } ?? []
        return CantripClusterGrant.mayCoordinate(steps, cluster: cluster, trusted: keys, revoked: Set(revoked.map(\.publicKey)), since: epoch)
    }
}

/// One owner's word that a device may coordinate.
struct CantripClusterGrant: Decodable, Equatable {
    struct Approver: Decodable, Equatable {
        let id, name, publicKey, nonce, signerId, signature: String
    }
    struct Step: Decodable, Equatable {
        let grant: CantripClusterGrant
        let approver: Approver?
    }

    let deviceId, publicKey: String
    let roles: [String]
    let epoch: Int
    let signerId, signature: String

    static func read<T: Decodable>(_ type: T.Type, _ value: Any) -> T? {
        guard JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func text(cluster: String) throws -> String {
        try ClusterSigned.canonical("role-grant", [
            ("cluster", cluster), ("device", deviceId), ("key", publicKey), ("roles", ClusterSigned.sortedList(roles)),
            ("epoch", String(epoch)), ("signer", signerId),
        ])
    }

    /// The `trusted` devices, and those the grants lead to from there. A grant from before the member list numbered
    /// `since` doesn't count: whoever has that list knows which of the older ones still hold.
    static func mayCoordinate(_ chain: [Step], cluster: String, trusted: [String: String], revoked: Set<String>, since: Int) -> [String: String] {
        var keys = trusted.filter { !revoked.contains($0.value) }
        for step in chain.prefix(256) {
            let g = step.grant
            guard g.roles.contains("coordinator"), !revoked.contains(g.publicKey), g.epoch >= since else { continue }
            var signer = keys[g.signerId]
            if g.signerId.hasPrefix("client:"), let a = step.approver, a.id == g.signerId, !revoked.contains(a.publicKey), let root = keys[a.signerId],
               let text = try? ClusterSigned.canonical("approver", [("id", a.id), ("name", a.name), ("key", a.publicKey), ("nonce", a.nonce), ("signer", a.signerId)]),
               verify(text, signature: a.signature, publicKey: root) { signer = a.publicKey }
            guard let signer, let text = try? g.text(cluster: cluster), verify(text, signature: g.signature, publicKey: signer) else { continue }
            keys[g.deviceId] = g.publicKey
        }
        return keys
    }

    /// 32 bytes are a device's Ed25519 key; 65 are a phone's P-256 key, which approves.
    static func verify(_ text: String, signature: String, publicKey: String) -> Bool {
        guard let key = Data(base64Encoded: publicKey), let signature = Data(base64Encoded: signature) else { return false }
        if key.count == 65 {
            guard let key = try? P256.Signing.PublicKey(x963Representation: key), let signature = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
            return key.isValidSignature(signature, for: Data(text.utf8))
        }
        return (try? Curve25519.Signing.PublicKey(rawRepresentation: key))?.isValidSignature(signature, for: Data(text.utf8)) == true
    }
}

/// What the owner signs so that the standby takes over (design section 4.3). The hosts' `Promotion`.
struct CantripClusterPromotion: Codable, Equatable {
    let clusterId, deviceId, publicKey: String
    let fromHolder: String
    let fromEpoch, toEpoch: Int
    var membershipEpoch: Int
    var revoked: [CantripClusterKnowledge.Revoked]
    let nonce: String
    let expiresAt: Int64
    let signerId: String
    var signature: String?

    func text() throws -> String {
        // One entry that holds the separators would sign like two.
        guard !revoked.contains(where: { r in [r.deviceId, r.publicKey].contains { $0.contains("|") || $0.contains(",") } }) else {
            throw CantripRemoteError.invalidResponse
        }
        return try ClusterSigned.canonical("promotion", [
            ("cluster", clusterId), ("device", deviceId), ("key", publicKey), ("from", fromHolder), ("from-epoch", String(fromEpoch)),
            ("to-epoch", String(toEpoch)), ("membership", String(membershipEpoch)),
            ("revoked", ClusterSigned.sortedList(revoked.map { "\($0.deviceId)|\($0.publicKey)" })), ("nonce", nonce),
            ("expires", String(expiresAt)), ("signer", signerId),
        ])
    }

    /// With what this app heard from the coordinator later than the standby did: a removal must outlive it.
    func knowing(_ knows: CantripClusterKnowledge) -> Self {
        var next = self
        next.membershipEpoch = max(membershipEpoch, knows.epoch)
        next.revoked += knows.revoked.filter { !revoked.contains($0) }
        return next
    }
}

/// A standby that can't reach the main device and could take over.
struct CantripClusterTakeover: Identifiable, Equatable {
    /// The device that would coordinate.
    let id: String
    let name: String
    /// The one that is gone.
    let from: String
    let fromName: String
}
