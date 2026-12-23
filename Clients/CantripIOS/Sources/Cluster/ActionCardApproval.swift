import Foundation
import LocalAuthentication

/// What tapping Approve on an action card came to, said on the card itself.
enum CantripActionCardOutcome: Equatable {
    case approved
    /// The Mac has the question on its screen.
    case asking
    case notApproved(String, canSetUp: Bool = false, canAskMac: Bool = false)
}

/// Approving an action card (docs/cluster.md, "Action cards"). An iPhone or iPad proves itself: its approval key signs the
/// card, its revision and digest after Face ID, and Apple vouches for the app. Cantrip's own window on the
/// Mac uses that Mac's key. Anything else is told at once how to approve.
extension CantripRemoteModel {
    private struct Challenge: Decodable { var nonce: String?; var host: String?; var approves: Bool?; var setup: Bool?; var message: String? }
    private struct Reply: Decodable { struct Card: Decodable { var approvalNonce: String?; var confirming: Bool?; var revision: Int?; var state: String?; var detail: String? }; var action: Card? }
    private struct Proof: Encodable { let signerId: String; let signature: String; let attestation: ClusterPhoneProof.Attestation }
    private struct Body: Encodable {
        let revision: Int
        let payloadDigest: String
        let executor: String
        var approvalNonce: String?
        var confirm: String?
        var proof: Proof?
    }
    private struct Refusal: LocalizedError { let status: Int; let message: String; var errorDescription: String? { message } }

    func approveActionCard(_ card: CantripRemoteActionCard, key: ClusterApprovalKey? = nil, proof: ClusterPhoneProof? = nil) async -> CantripActionCardOutcome {
        let key = key ?? ClusterApprovalKey(), proof = proof ?? ClusterPhoneProof()
        var body = Self.body(card)
        do {
            if proof.isAvailable() {
                let me = key.approver(name: CantripSettingsStore.deviceName)
                let asked: Challenge = try await cardCall(card.id, "challenge", ["signerId": me?.id].compactMapValues { $0 })
                guard asked.approves == true, let nonce = asked.nonce, let host = asked.host else {
                    return .notApproved(asked.message ?? "This device can't approve yet.", canSetUp: asked.setup == true, canAskMac: true)
                }
                try ClusterHostPin().check(host, for: pairing)
                let challenge = ClusterPhoneProof.Challenge(nonce: nonce, host: host)
                let signed = try await key.sign(reason: "Approve on \(pairedName): \(card.headline)") { try ClusterPhoneProof.cardText(challenge, card, signerId: $0) }
                body.proof = Proof(signerId: signed.id, signature: signed.signature, attestation: try await proof.attest(signed.text, challenge))
            }
            return try await send(body, card)
        } catch {
            return Self.refused(error)
        }
    }

    /// Puts the question on the Mac's screen; the card says what came of it.
    func askOnMac(_ card: CantripRemoteActionCard) async -> CantripActionCardOutcome {
        var body = Self.body(card)
        body.confirm = "mac"
        do { return try await send(body, card) } catch { return Self.refused(error) }
    }

    /// *Use This Device to Approve* from the card. The next Approve asks for Face ID.
    func setUpToApprove() async -> CantripActionCardOutcome {
        do {
            let result = try await enrollToApprove(key: ClusterApprovalKey(), proof: ClusterPhoneProof()).result
            return .notApproved(result?.approves == true ? "This device can approve now. Tap Approve." : result?.message ?? "That didn't work.")
        } catch {
            return Self.refused(error, canSetUp: true)
        }
    }

    /// Makes this device an approver of the host, proving itself where it can; otherwise it waits for the owner there.
    func enrollToApprove(key: ClusterApprovalKey, proof: ClusterPhoneProof) async throws -> CantripSettingsReply {
        let name = CantripSettingsStore.deviceName, change: CantripSettingsChange
        // An older host has no challenge.
        if proof.isAvailable(), let given = await updateSettings(.action("cluster.challenge"))?.result, let nonce = given.nonce, let host = given.host {
            try ClusterHostPin().check(host, for: pairing)
            let challenge = ClusterPhoneProof.Challenge(nonce: nonce, host: host)
            let (me, text) = try await key.enroll(name: name, reason: "Use this device to approve") { try ClusterPhoneProof.enrollText(challenge, $0) }
            change = .enroll(me, proof: try await proof.attest(text, challenge))
        } else {
            change = .enroll(try key.approver(name: name) ?? key.create(name: name))
        }
        guard let reply = await updateSettings(change) else { throw ServerConfigurationError(message: lastSettingsError ?? "That didn't work.") }
        return reply
    }

    private var pairing: String { selectedServerID?.uuidString ?? configuredURL }
    private var pairedName: String { servers.servers.first { $0.id == selectedServerID }?.name ?? "this Mac" }

    private static func body(_ card: CantripRemoteActionCard) -> Body {
        #if os(macOS)
        let executor = "Cantrip Home window"
        #else
        let executor = "Cantrip iOS"
        #endif
        return Body(revision: card.revision, payloadDigest: card.payloadDigest, executor: executor)
    }

    private func send(_ body: Body, _ card: CantripRemoteActionCard) async throws -> CantripActionCardOutcome {
        let reply: Reply = try await cardCall(card.id, "approve", body) { api, body in
            // The Mac's own window gets the card's one-time value from the card, not from the transcript.
            guard api.isOwnMac, body.confirm == nil else { return body }
            var body = body
            let current: Reply = try await api.actionBrokerCard(id: card.id)
            body.approvalNonce = current.action?.approvalNonce
            return body
        }
        await refreshNow()
        return reply.action?.confirming == true ? .asking : .approved
    }

    private func cardCall<B: Encodable, T: Decodable>(_ id: String, _ action: String, _ body: B, prepare: @escaping (CantripRemoteAPI, B) async throws -> B = { $1 }) async throws -> T {
        let result: Result<T, Refusal>? = await mutate(prepare: { _ in () }, { api, _ in
            do {
                return .success(try await api.actionBrokerAction(id: id, action: action, body: JSONEncoder().encode(prepare(api, body))))
            } catch CantripRemoteError.http(let status, let message) where (400..<500).contains(status) && status != 401 {
                // A refusal, not a lost route: say why without disconnecting.
                return .failure(Refusal(status: status, message: message))
            }
        })
        guard let result else { throw ServerConfigurationError(message: errorMessage ?? "That didn't work. Try again.") }
        return try result.get()
    }

    private static func refused(_ error: Error, canSetUp: Bool = false) -> CantripActionCardOutcome {
        if error is CancellationError { return .notApproved("Not confirmed, so nothing ran.", canSetUp: canSetUp) }
        if let error = error as? LAError, [.userCancel, .systemCancel, .appCancel].contains(error.code) { return .notApproved("Not confirmed, so nothing ran.", canSetUp: canSetUp) }
        return .notApproved(error.localizedDescription, canSetUp: canSetUp, canAskMac: (error as? Refusal)?.status == 403)
    }
}
