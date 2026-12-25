import Foundation

// Cluster wire protocol for the macOS host. Mirrors
// Clients/CantripGatewayMac/windows/src/main/host/cluster/protocol.ts; both are checked
// against Tests/Fixtures/cluster/parity.json (design section 16, phase 1 item 9).

public enum ClusterProtocol {
    /// Bumped on any incompatible change. A peer one version away works; two away is refused.
    public static let version = 1
}

public enum DeviceTier: String, Codable, Sendable, CaseIterable {
    case member
    case linuxMember = "linux-member"
    /// Votes in the cluster's store and does nothing else (`cantrip-witness`).
    case witness

    /// Roles a tier may ever hold, whatever an approval says (design section 5).
    public var allowedRoles: [ClusterRole] {
        switch self {
        case .member: return [.coordinator, .runner, .executor, .service, .storage]
        case .linuxMember: return [.executor, .storage]
        case .witness: return [.voter]
        }
    }
}

public enum ClusterRole: String, Codable, Sendable, CaseIterable, Comparable {
    case coordinator, runner, executor, service, storage, voter
    public static func < (a: ClusterRole, b: ClusterRole) -> Bool { a.rawValue < b.rawValue }
}

public enum ClusterCapabilities {
    static let linuxForbidden: Set<String> = ["signing", "notarization", "testflight", "simulator", "xcode", "gui-session"]
    static let linuxForbiddenPrefixes = ["backend:", "private:"]

    public static func isForbidden(_ capability: String, for tier: DeviceTier) -> Bool {
        if tier == .witness { return capability != "voter" }
        guard tier == .linuxMember else { return false }
        return linuxForbidden.contains(capability) || linuxForbiddenPrefixes.contains { capability.hasPrefix($0) }
    }

    public static func sanitize(_ capabilities: [String], tier: DeviceTier) -> [String] {
        let cleaned = capabilities.map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !isForbidden($0, for: tier) }
        return Array(Set(cleaned)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }
}

public enum Compatibility: Equatable, Sendable {
    case ok
    case refused(String)
    public var isOK: Bool { self == .ok }
}

public enum ClusterText {
    /// A member one protocol version behind (or ahead) works; two or more is refused with the fix.
    public static func checkProtocol(local: Int, remote: Int, remoteName: String) -> Compatibility {
        if remote < 1 {
            return .refused("\(remoteName) sent no protocol version. Update Cantrip on \(remoteName), then run the join again.")
        }
        if remote < local - 1 {
            return .refused("\(remoteName) speaks cluster protocol \(remote), but this cluster needs \(local - 1) or newer. Update Cantrip on \(remoteName), then run the join again.")
        }
        if remote > local + 1 {
            return .refused("\(remoteName) speaks cluster protocol \(remote), newer than this cluster supports (\(local + 1) at most). Update Cantrip on the coordinator first.")
        }
        return .ok
    }

    /// `cantrip-cluster/<domain>/v1` then one `key=value` line per field. Values may not contain a line break.
    public static func canonical(_ domain: String, _ fields: [(String, String)]) throws -> String {
        var lines = ["cantrip-cluster/\(domain)/v1"]
        for (key, value) in fields {
            // Bytes, not Characters: "\r\n" is one Character, so `contains("\n")` misses it.
            if value.utf8.contains(where: { $0 == 10 || $0 == 13 }) || key.contains("=") || key.utf8.contains(10) {
                throw ClusterError(code: "unsignable", message: "field \(key) cannot be signed: contains a line break")
            }
            lines.append("\(key)=\(value)")
        }
        return lines.joined(separator: "\n")
    }

    /// Sorted by UTF-8 bytes, matching JavaScript's default sort for ASCII names.
    public static func sortedList(_ values: [String]) -> String {
        values.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: ",")
    }

    public static func approval(_ a: JoinApproval) throws -> String {
        try canonical("join-approval", [
            ("request", a.requestId), ("key", a.publicKey), ("tailnet", a.tailnetNode), ("tier", a.tier.rawValue),
            ("roles", sortedList(a.roles.map(\.rawValue))), ("nonce", a.nonce), ("expires", String(a.expiresAt)),
            ("code", a.code), ("signer", a.signerId),
        ])
    }

    public static func removal(deviceId: String, publicKey: String, epoch: Int, signerId: String, lost: Bool) throws -> String {
        try canonical("remove", [("device", deviceId), ("key", publicKey), ("epoch", String(epoch)), ("lost", lost ? "1" : "0"), ("signer", signerId)])
    }

    public static func requestAuth(deviceId: String, method: String, path: String, timestamp: Int64, nonce: String, bodyHash: String) throws -> String {
        try canonical("request", [("device", deviceId), ("method", method.uppercased()), ("path", path), ("ts", String(timestamp)), ("nonce", nonce), ("body", bodyHash)])
    }

    public static func secretEnvelope(name: String, version: Int, scope: String, cipherHash: String, recipients: String, signerId: String) throws -> String {
        try canonical("secret", [("name", name), ("version", String(version)), ("scope", scope), ("cipher", cipherHash), ("recipients", recipients), ("signer", signerId)])
    }

    public static func audit(seq: Int, prev: String, secret: String, version: Int, device: String, job: String, at: Int64) throws -> String {
        try canonical("audit", [("seq", String(seq)), ("prev", prev), ("secret", secret), ("version", String(version)), ("device", device), ("job", job), ("at", String(at))])
    }

    public static func setting(key: String, value: String, revision: Int, signerId: String) throws -> String {
        try canonical("setting", [("key", key), ("value", value), ("revision", String(revision)), ("signer", signerId)])
    }

    /// Lets a paired client's own key sign approvals. Signed by an owner device (or a current approver).
    public static func approver(id: String, name: String, publicKey: String, nonce: String, signerId: String) throws -> String {
        try canonical("approver", [("id", id), ("name", name), ("key", publicKey), ("nonce", nonce), ("signer", signerId)])
    }

    public static func approverRevoke(id: String, publicKey: String, epoch: Int, signerId: String) throws -> String {
        try canonical("approver-revoke", [("id", id), ("key", publicKey), ("epoch", String(epoch)), ("signer", signerId)])
    }

    public static func scope(_ s: SecretScope) -> String {
        "devices:\(sortedList(s.devices ?? []));roles:\(sortedList(s.roles ?? []));all:\(s.allMembers == true ? 1 : 0)"
    }
}

public struct SecretScope: Codable, Equatable, Sendable {
    public var devices: [String]?
    public var roles: [String]?
    public var allMembers: Bool?
    public init(devices: [String]? = nil, roles: [String]? = nil, allMembers: Bool? = nil) {
        self.devices = devices
        self.roles = roles
        self.allMembers = allMembers
    }
}

public struct JoinApproval: Codable, Equatable, Sendable {
    public var requestId: String
    public var publicKey: String
    public var tailnetNode: String
    public var tier: DeviceTier
    public var roles: [ClusterRole]
    public var nonce: String
    public var expiresAt: Int64
    public var code: String
    public var signerId: String
    public var signature: String

    public init(requestId: String, publicKey: String, tailnetNode: String, tier: DeviceTier, roles: [ClusterRole], nonce: String,
                expiresAt: Int64, code: String, signerId: String, signature: String = "") {
        self.requestId = requestId
        self.publicKey = publicKey
        self.tailnetNode = tailnetNode
        self.tier = tier
        self.roles = roles
        self.nonce = nonce
        self.expiresAt = expiresAt
        self.code = code
        self.signerId = signerId
        self.signature = signature
    }

    enum CodingKeys: String, CodingKey { case requestId, publicKey, tailnetNode, tier, roles, nonce, expiresAt, code, signerId, signature }

    /// An unsigned approval (what the owner device is asked to sign) decodes with an empty signature.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(requestId: try c.decode(String.self, forKey: .requestId), publicKey: try c.decode(String.self, forKey: .publicKey),
                  tailnetNode: try c.decode(String.self, forKey: .tailnetNode), tier: try c.decode(DeviceTier.self, forKey: .tier),
                  roles: try c.decode([ClusterRole].self, forKey: .roles), nonce: try c.decode(String.self, forKey: .nonce),
                  expiresAt: try c.decode(Int64.self, forKey: .expiresAt), code: try c.decode(String.self, forKey: .code),
                  signerId: try c.decode(String.self, forKey: .signerId), signature: try c.decodeIfPresent(String.self, forKey: .signature) ?? "")
    }
}

public struct ClusterError: Error, Equatable, CustomStringConvertible, Sendable {
    public var code: String
    public var message: String
    public var status: Int
    public init(code: String, message: String, status: Int = 400) {
        self.code = code
        self.message = message
        self.status = status
    }
    public var description: String { message }
}
