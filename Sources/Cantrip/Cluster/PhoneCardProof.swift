#if canImport(CantripCluster)
import CantripCluster
#endif
import Foundation

/// The owner's iPhone approving an action card from any network (docs/cluster.md, "Action cards"): it
/// takes the host's challenge once, Apple's statement that this is Cantrip on an iPhone, and the signature of an
/// approval key behind Face ID, all over one text that names the card, its revision and its digest.
@MainActor
enum PhoneCardProof {
    static func answer(_ error: Error) -> (status: Int, message: String) {
        #if canImport(CantripCluster)
        if let error = error as? ClusterError { return (error.status, error.message) }
        #endif
        return ((error as? SettingsManifestError)?.status ?? 500, error.localizedDescription)
    }

    #if canImport(CantripCluster)
    /// Who may approve here: phones this cluster's founding device let in, with that device's own signature.
    private static func approvers() throws -> (trust: ClusterTrust, all: [ClusterApprover]) {
        if let m = ClusterSettings.membership {
            let all = m.approvers ?? []
            return (ClusterTrust(founderId: m.coordinatorId, founderKey: m.coordinatorKey, approvers: all, revoked: []), all)
        }
        let host = ClusterSettings.host
        guard host.hasCluster, let k = host.withKernel({ ($0.coordinatorId ?? "", $0.approvers(), $0.revokedKeys()) }) else {
            return (ClusterTrust(founderId: "", founderKey: "", approvers: [], revoked: []), [])
        }
        return (ClusterTrust(founderId: k.0, founderKey: try host.deviceKey().publicKey, approvers: k.1, revoked: k.2), k.1)
    }

    /// A challenge, and how this phone stands: it may approve, can be set up from here, or on the main device.
    static func challenge(signerId: String?) throws -> [String: Any] {
        let approves = try signerId.map { try approvers().trust.approver($0) != nil } ?? false
        var answer: [String: Any] = ["host": try ClusterSettings.host.deviceKey().publicKey, "approves": approves]
        if approves {
            answer["nonce"] = ClusterAdoptionHost.shared.challenges.issue(ClusterSettings.now())
        } else if let m = ClusterSettings.membership {
            answer["message"] = "This device can't approve yet. Choose \(m.coordinatorName) in Cantrip, then Settings › Devices › Use This Device to Approve."
        } else {
            answer["setup"] = true
            answer["message"] = "This device can't approve yet. Set it up once, then approve with Face ID or Touch ID from anywhere."
        }
        return answer
    }

    /// The approver's name; throws unless all of it holds. The challenge is spent whatever follows.
    static func check(_ proof: Any, card: ActionBrokerCard, revision: Int, digest: String) throws -> String {
        guard let proof = proof as? [String: Any], let signerId = proof["signerId"] as? String, let signature = proof["signature"] as? String else {
            throw SettingsManifestError(status: 422, message: "Update Cantrip on this device to approve with it.")
        }
        let text = try ClusterAdoptionHost.shared.proven(proof) {
            try ClusterText.phoneCard(host: $0, nonce: $1, card: card.id.uuidString, revision: revision, digest: digest, shown: card.shown, signerId: signerId)
        }
        let (trust, all) = try approvers()
        guard let key = trust.approver(signerId), let who = all.first(where: { $0.id == signerId }) else {
            throw ClusterError(code: "bad-approver", message: "This device may not approve here, so nothing ran.", status: 403)
        }
        guard ClusterCrypto.verify(text, signature: signature, publicKey: key) else {
            throw ClusterError(code: "bad-signature", message: "That approval does not verify, so nothing ran.", status: 403)
        }
        Log.write("action broker: \(signerId) proved itself for \(card.id.uuidString)")
        return "\(who.name) (Face ID or Touch ID)"
    }
    #else
    static func challenge(signerId: String?) throws -> [String: Any] { throw SettingsManifestError(status: 404, message: "not found") }
    static func check(_ proof: Any, card: ActionBrokerCard, revision: Int, digest: String) throws -> String {
        throw SettingsManifestError(status: 403, message: ActionBroker.waysToApprove)
    }
    #endif
}
