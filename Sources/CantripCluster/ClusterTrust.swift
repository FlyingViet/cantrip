import Foundation

/// Whose signatures a member accepts on settings that can make code run (design 10.3): the
/// founding device's key, pinned when this device joined, and approval keys that key enrolled.
/// The coordinator only carries these; it can't add one. Mirrors `ClusterTrust` in trust.ts.
public struct ClusterTrust: Sendable {
    private var keys: [String: String] = [:]

    public init(founderId: String, founderKey: String, approvers: [ClusterApprover], revoked: [String]) {
        guard !founderId.isEmpty, !revoked.contains(founderKey) else { return }
        keys[founderId] = founderKey
        for a in approvers where a.signerId == founderId && a.id.hasPrefix(ClusterKernel.clientPrefix) && !revoked.contains(a.publicKey) {
            guard let text = try? ClusterText.approver(id: a.id, name: a.name, publicKey: a.publicKey, nonce: a.nonce, signerId: founderId),
                  ClusterCrypto.verify(text, signature: a.signature, publicKey: founderKey) else { continue }
            keys[a.id] = a.publicKey
        }
    }

    /// The key of an owner's phone or PC that may approve, never a device's own.
    public func approver(_ id: String) -> String? { id.hasPrefix(ClusterKernel.clientPrefix) ? keys[id] : nil }

    /// Why a synced row must not be applied; nil when it may. `applied` is the newest revision
    /// of this key the device already took, so an old signed value can't be replayed.
    public func refusal(_ row: ClusterSettingRow, applied: Int) -> String? {
        guard ClusterKernel.isSignedSetting(row.key) else { return nil }
        guard let signerId = row.signerId, let signature = row.signature else { return "not signed" }
        guard let key = keys[signerId] else { return "signed by a device that may not approve" }
        guard let text = try? ClusterText.setting(key: row.key, value: row.value, revision: row.revision, signerId: signerId),
              ClusterCrypto.verify(text, signature: signature, publicKey: key) else { return "its signature does not verify" }
        return row.revision < applied ? "older than the version already applied" : nil
    }
}
