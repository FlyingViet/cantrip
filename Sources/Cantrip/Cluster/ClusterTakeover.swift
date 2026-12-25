import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A paired phone lets the standby take over (design section 4.3): the standby says that it could, the phone signs exactly
/// that with its Face ID key, and the standby checks it like the owner's word at its console. Works for a client that this
/// device otherwise tells nothing any more, because the coordinator is gone: what counts is the approver's signature.
/// Mirrors takeover.ts.
final class ClusterTakeover: @unchecked Sendable {
    struct Offer: Equatable { var from, fromName: String }

    weak var host: ClusterHost!
    private var member: ClusterMember? { host.clients.member }
    private let lock = NSLock()
    private var busy = false
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    /// This device coordinates now: what the app holds of the old role goes.
    var onPromoted: (@Sendable () -> Void)?

    /// What a client hears as it signs in: whose place this device could take. Nil while the coordinator answers.
    func offer() -> Offer? {
        // `isLost` first: it is false on every device that still hears its coordinator, and costs nothing.
        guard let member, member.isLost, let m = member.membership, !host.voting.votes, member.copy.position != nil else { return nil }
        return Offer(from: m.coordinatorId, fromName: m.coordinatorName)
    }

    /// The same for an app that signs in, with the grant that lets it believe this device.
    func forClient() -> [String: Any]? {
        guard let offer = offer(), let member else { return nil }
        return ["takeover": ["from": offer.from, "fromName": offer.fromName], "proof": Self.json(member.copy.proof())]
    }

    static func json<T: Encodable>(_ value: T) -> Any {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? [Any]()
    }

    private func need() throws -> Offer {
        if let offer = offer() { return offer }
        let here = host.ownName
        guard let member, let m = member.membership else { throw ClusterError(code: "coordinates", message: "\(here) already coordinates its cluster.", status: 409) }
        guard !host.voting.votes else { throw ClusterError(code: "voters", message: "This cluster's voters choose the next main device by themselves, so there is nothing to promote.", status: 409) }
        guard member.copy.position != nil else { throw ClusterError(code: "no-copy", message: "\(here) keeps no copy of the cluster, so it can't take over.", status: 409) }
        throw ClusterError(code: "reachable", message: "\(here) still reaches \(m.coordinatorName), so nothing has to take over.", status: 409)
    }

    /// What the phone with `signerId` would sign, good for five minutes.
    func ask(_ json: [String: Any]) throws -> [String: Any] {
        let offer = try need(), signerId = json["signerId"] as? String ?? ""
        guard let copy = member?.copy, !signerId.isEmpty, copy.canApprove(signerId) else {
            throw ClusterError(code: "bad-approver", message: "This device isn't set up to approve for your cluster. On \(host.ownName), run: cantrip cluster promote", status: 403)
        }
        var promotion = Self.json(try copy.promotion(signerId: signerId, now: now())) as? [String: Any] ?? [:]
        promotion["signature"] = nil
        return ["from": offer.from, "fromName": offer.fromName, "name": host.ownName, "promotion": promotion]
    }

    /// The owner is at this device, and `confirm` proves it.
    func atConsole(_ confirm: (_ from: String) async throws -> Void) async throws -> [String: Any] {
        try await confirm(try need().fromName)
        return try take {
            guard let member, let m = member.membership else { throw ClusterError(code: "not-member", message: "This device left the cluster.", status: 409) }
            var p = try member.copy.promotion(signerId: m.deviceId, knows: (m.epoch, []), now: now())
            p.signature = try host.sign(ClusterText.promotion(p))
            return p
        }
    }

    /// The phone's answer. Everything in it is checked against the copy; what the phone knows beyond that comes along.
    func approve(_ json: [String: Any]) throws -> [String: Any] {
        try take {
            guard let body = json["promotion"] as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: body), let p = try? JSONDecoder().decode(Promotion.self, from: data),
                  p.revoked.count <= 1_000, min(p.fromEpoch, p.toEpoch, p.membershipEpoch) >= 0, max(p.fromEpoch, p.toEpoch, p.membershipEpoch) < 1 << 53 else {
                throw ClusterError(code: "bad-request", message: "That approval can't be read.", status: 400)
            }
            // Never the device's own signature here: that one is for its console.
            guard p.signerId != member?.membership?.deviceId else { throw ClusterError(code: "bad-approver", message: "The approval is not from a paired device.", status: 403) }
            return p
        }
    }

    private func take(_ approved: () throws -> Promotion) throws -> [String: Any] {
        let offer = try need(), here = host.ownName
        guard lock.withLock({ () -> Bool in defer { busy = true }; return !busy }) else { throw ClusterError(code: "busy", message: "\(here) is already taking over.", status: 409) }
        defer { lock.withLock { busy = false } }
        let p = try approved()
        try member?.copy.promote(p, now: now())
        member?.reload()
        Log.write("cluster-standby: \(p.signerId) approved that this device takes over from \(p.fromHolder), epoch \(p.toEpoch)")
        onPromoted?()
        return ["message": "\(here) coordinates now. \(offer.fromName) joins again as the standby when it is back."]
    }
}
#endif
