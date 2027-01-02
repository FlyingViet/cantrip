import CryptoKit
import Foundation

// Which devices vote, and how that changes one step at a time (design sections 4.4, 4.5 and 5.1). Mirrors voters.ts.

/// What a device offers when it is asked to vote: where the others reach its store, and the certificate they check.
public struct VoterNode: Codable, Equatable, Sendable {
    public var id: String, address: String, cert: String
    public init(id: String, address: String, cert: String) { (self.id, self.address, self.cert) = (id, address, cert) }

    /// `host:port`, and one certificate. It ends up in a command line and a file of trusted certificates.
    /// `$` would also match before a last line break.
    public var isValid: Bool {
        address.range(of: #"^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}\z"#, options: .regularExpression) != nil && !address.hasPrefix("-") && cert.count < 4_096
            && cert.range(of: #"^-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\n\z"#, options: .regularExpression) != nil
    }
}

/// The voters' own list, signed by the coordinator. Each voter runs its store with exactly these.
public struct VoterPlan: Codable, Equatable, Sendable {
    public var generation: Int, nodes: [VoterNode]
    /// Guards each store's door on its own device; the way between them has the certificates.
    public var password: String
    public var signerId: String, signature: String
    public init(generation: Int, nodes: [VoterNode], password: String, signerId: String, signature: String = "") {
        (self.generation, self.nodes, self.password, self.signerId, self.signature) = (generation, nodes, password, signerId, signature)
    }

    /// Why this device doesn't vote with this list; nil when it does. `leader` is the coordinator it follows, and
    /// `mine` what it offered itself. The witness checks the same in Go.
    public func refusal(clusterId: String, leader: (id: String, key: String), mine: VoterNode, current: VoterPlan?) -> String? {
        guard signerId == leader.id, let text = try? ClusterText.voterPlan(self, clusterId: clusterId), ClusterCrypto.verify(text, signature: signature, publicKey: leader.key) else { return "its signature does not verify" }
        if let current, generation < current.generation { return "it is older than the one in use" }
        guard (3...6).contains(nodes.count) else { return "it doesn't name three to five voters" }
        guard nodes.allSatisfy(\.isValid) else { return "it names a voter with a malformed address" }
        return nodes.contains { $0.id == mine.id && $0.cert == mine.cert } ? nil : "this device isn't on it"
    }
}

/// What a voter last said about its store.
public struct VoterReport: Codable, Equatable, Sendable {
    public var node: VoterNode?, generation: Int, ready: Bool
    public init(node: VoterNode?, generation: Int = 0, ready: Bool = false) { (self.node, self.generation, self.ready) = (node, generation, ready) }
}

public extension ClusterText {
    static func voterPlan(_ p: VoterPlan, clusterId: String) throws -> String {
        try canonical("voter-plan", [("cluster", clusterId), ("generation", String(p.generation)),
                                     ("nodes", sortedList(p.nodes.map { "\($0.id)|\($0.address)|\(ClusterCrypto.hashHex($0.cert))" })),
                                     ("password", ClusterCrypto.hashHex(p.password)), ("signer", p.signerId)])
    }
}

/// The next step from the voters there are to the voters the owner wants. Only decides.
public enum VoterChange: Equatable, Sendable {
    case none
    /// Waits for these devices.
    case waiting([String])
    /// Give out a new list.
    case plan([VoterNode])
    /// Every voter of the first list has its store ready: move the records there.
    case replicate
    /// The store forgets this one, whose replacement votes already.
    case remove(String)
    /// The records go back to the coordinator alone.
    case stop

    /// `gone`: devices on the list that an owner removed from the cluster.
    public static func next(wanted: [String], plan: VoterPlan?, replicated: Bool, reports: [String: VoterReport], gone: Set<String> = []) -> VoterChange {
        func settled(_ p: VoterPlan, _ id: String) -> Bool { reports[id].map { $0.generation == p.generation && $0.ready } ?? false }
        guard let plan else {
            guard ClusterKernel.votersRefusal(wanted.count) == nil, wanted.count > 1 else { return .none }
            // What is left of an earlier try goes first: a store starts only once.
            let silent = wanted.filter { reports[$0]?.node?.isValid != true || reports[$0]?.generation != 0 }
            return silent.isEmpty ? .plan(wanted.map { reports[$0]!.node! }) : .waiting(silent)
        }
        if wanted.count <= 1 { return .stop }
        let now = plan.nodes.map(\.id)
        if !replicated {
            guard Set(now) == Set(wanted) else { return .stop }
            let late = now.filter { !settled(plan, $0) }
            return late.isEmpty ? .replicate : .waiting(late)
        }
        // A removed device may be stolen, so it goes at once: nobody waits for its replacement or for the others.
        if let id = now.first(where: gone.contains) { return now.count > 3 ? .remove(id) : .stop }
        // The new one votes before the old one goes, so there are never fewer voters than before.
        let new = wanted.filter { !now.contains($0) }, old = now.filter { !wanted.contains($0) }
        if let id = new.first {
            guard let node = reports[id]?.node, node.isValid else { return .waiting([id]) }
            return .plan(plan.nodes + [node])
        }
        let late = now.filter { wanted.contains($0) && !settled(plan, $0) }
        if let gone = old.first { return late.isEmpty ? .remove(gone) : .waiting(late) }
        return late.isEmpty ? .none : .waiting(late)
    }

    /// Whether a voter may take the list now. A later one restarts its store, so they go one at a time: first those
    /// that already vote, the coordinator last of them, then a new one, which nobody trusts before.
    public static func mayTake(_ id: String, plan: VoterPlan, last: String, reports: [String: VoterReport]) -> Bool {
        guard plan.generation > 1 else { return true }
        func settled(_ id: String) -> Bool { reports[id].map { $0.generation == plan.generation && $0.ready } ?? false }
        let votes = plan.nodes.map(\.id).filter { (reports[$0]?.generation ?? 0) > 0 }
        // One nobody hears from comes last: it may be the lost device that the new one replaces.
        let rest = plan.nodes.map(\.id).filter { !votes.contains($0) }
        let order = votes.filter { $0 != last } + votes.filter { $0 == last } + rest.filter { reports[$0] != nil } + rest.filter { reports[$0] == nil }
        return settled(id) || order.first { !settled($0) } == id
    }
}

public extension ClusterKernel {
    var voterPlan: VoterPlan? { meta("voters.plan").flatMap { $0.isEmpty ? nil : Self.decode(VoterPlan.self, $0) } }
    var wantedVoters: [String] { meta("voters.want").flatMap { Self.decode([String].self, $0) } ?? [] }
    /// Preferred voting host for automatic debounced failback; nil disables automatic failback.
    var preferredCoordinator: String? { meta("coordinator.preferred").flatMap { $0.isEmpty ? nil : $0 } }

    /// Devices on the voters' list that are no longer in the cluster.
    var goneVoters: Set<String> { Set((voterPlan?.nodes ?? []).map(\.id).filter { device($0)?.state ?? .removed == .removed }) }

    internal func savePlan(_ p: VoterPlan?) throws { try setMeta("voters.plan", p.map { Self.json($0) } ?? "") }

    /// Sets or clears (`nil`) the preferred primary coordinator for automatic failback.
    func setPreferredCoordinator(_ id: String?) throws {
        guard let id, !id.isEmpty else {
            try setMeta("coordinator.preferred", "")
            return
        }
        let d = try liveDevice(id)
        guard d.tier == .member else { throw ClusterError(code: "cant-coordinate", message: "\(d.name) can't coordinate the cluster.", status: 409) }
        if let problem = voterProblem(d) { throw ClusterError(code: "cant-vote", message: problem, status: 409) }
        guard id == coordinatorId || successors().contains(where: { $0.deviceId == id }) else {
            throw ClusterError(code: "cant-coordinate", message: "\(d.name) isn't allowed to coordinate the cluster.", status: 409)
        }
        if !wantedVoters.isEmpty, !wantedVoters.contains(id) {
            throw ClusterError(code: "not-voter", message: "\(d.name) isn't one of the voters.", status: 409)
        }
        try setMeta("coordinator.preferred", id)
    }

    /// Why this device can't vote; nil when it can.
    func voterProblem(_ d: DeviceRecord) -> String? {
        if d.state == .removed { return "\(d.name) is no longer in the cluster." }
        if d.tier == .linuxMember { return "\(d.name) is a Linux member, which does work and doesn't vote. Install cantrip-witness on it instead." }
        if d.capabilities.contains("battery") { return "\(d.name) is a laptop. Laptops never vote: they sleep." }
        if !d.capabilities.contains("voter") { return "Update Cantrip on \(d.name) first: its version can't vote." }
        return nil
    }

    /// What the owner wants. One voter means none: the coordinator alone keeps the records.
    func wantVoters(_ ids: [String]) throws {
        let ids = ids.count <= 1 ? [] : ids
        if !ids.isEmpty {
            guard Set(ids).count == ids.count, let me = coordinatorId, ids.contains(me) else { throw ClusterError(code: "bad-voters", message: "The device that coordinates now must be one of the voters.") }
            if let refusal = Self.votersRefusal(ids.count) { throw ClusterError(code: "voter-count", message: refusal, status: 409) }
            for id in ids {
                let d = try liveDevice(id)
                if let problem = voterProblem(d) { throw ClusterError(code: "cant-vote", message: problem, status: 409) }
            }
            let hosts = ids.filter { id in id == me || successors().contains { $0.deviceId == id } }
            guard hosts.count > 1 else { throw ClusterError(code: "no-second-host", message: "Only one of these devices can coordinate, so nothing could take over from it. Two of the voters must be Macs or PCs that run Cantrip.", status: 409) }
        }
        try setMeta("voters.want", Self.json(ids))
        if ids.isEmpty {
            if preferredCoordinator != nil { try setMeta("coordinator.preferred", "") }
        } else if meta("coordinator.preferred") == nil, let me = coordinatorId {
            try setMeta("coordinator.preferred", me)
        } else if let pref = preferredCoordinator, !ids.contains(pref) {
            try setMeta("coordinator.preferred", "")
        }
    }

    /// The coordinator alone keeps the records from now on; its voters hear that they are off.
    func dropVoters(wanted: Bool = false) throws {
        try transaction {
            try savePlan(nil)
            if !wanted { try setMeta("voters.want", "[]") }
        }
    }

    /// Signs and keeps a new list.
    @discardableResult
    func planVoters(_ nodes: [VoterNode], signerId: String, sign: (String) throws -> String) throws -> VoterPlan {
        guard nodes.allSatisfy(\.isValid), Set(nodes.map(\.id)).count == nodes.count, Set(nodes.map(\.address)).count == nodes.count else { throw ClusterError(code: "bad-voters", message: "Two voters name the same address, or one is malformed.") }
        let old = voterPlan
        var p = VoterPlan(generation: (old?.generation ?? 0) + 1, nodes: nodes.sorted { $0.id.utf8.lexicographicallyPrecedes($1.id.utf8) }, password: old?.password ?? ClusterCrypto.hashHex(ClusterCrypto.randomNonceText() + ClusterCrypto.randomNonceText()),
                          signerId: signerId)
        p.signature = try sign(ClusterText.voterPlan(p, clusterId: clusterId ?? ""))
        try savePlan(p)
        return p
    }

    /// The devices that may take over, in the order they try: the tabs' standby first, then by ID.
    func succession(of id: String) -> Int? {
        let ids = voterPlan?.nodes.map(\.id).filter { v in v == coordinatorId || successors().contains { $0.deviceId == v } } ?? []
        return ids.filter { $0 != coordinatorId }.sorted { ($0 != standbyId ? 1 : 0, $0) < ($1 != standbyId ? 1 : 0, $1) }.firstIndex(of: id)
    }
}

/// A voter's own certificate for the way to the others: P-256, self-signed, and trusted by exact copy.
public enum VoterCertificate {
    /// The one name every voter's certificate has. Which device it is follows from the copy, not from a name.
    public static let name = "cantrip-voter"

    public static func make(serial: [UInt8] = (0..<8).map { _ in UInt8.random(in: 1...127) }) -> (cert: String, key: String) {
        let key = P256.Signing.PrivateKey()
        func der(_ tag: UInt8, _ parts: [UInt8]...) -> [UInt8] {
            let body = parts.flatMap { $0 }, n = body.count
            return [tag] + (n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)]) + body
        }
        let ecdsa = der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])) // ecdsa-with-SHA256
        let who = der(0x30, der(0x31, der(0x30, der(0x06, [0x55, 0x04, 0x03]), der(0x0C, Array(name.utf8))))) // CN
        let dates = der(0x30, der(0x17, Array("200101000000Z".utf8)), der(0x17, Array("491231235959Z".utf8)))
        let names = der(0x30, der(0x06, [0x55, 0x1D, 0x11]), der(0x04, der(0x30, der(0x82, Array(name.utf8))))) // subjectAltName
        let signed = der(0x30, der(0xA0, der(0x02, [2])), der(0x02, serial), ecdsa, who, dates, who, Array(key.publicKey.derRepresentation), der(0xA3, der(0x30, names)))
        let signature = try! key.signature(for: Data(signed)).derRepresentation
        let cert = Data(der(0x30, signed, ecdsa, der(0x03, [0], Array(signature))))
        return ("-----BEGIN CERTIFICATE-----\n\(cert.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed]))\n-----END CERTIFICATE-----\n", key.pemRepresentation + "\n")
    }
}
