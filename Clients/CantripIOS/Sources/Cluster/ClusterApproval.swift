import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// What an owner device signs for a change to the cluster (design section 10.2), as the host's
/// `signed` payload describes it. The canonical text is the hosts' own (`ClusterText`,
/// `protocol.ts`); `ClusterApprovalTests` checks it against `Tests/Fixtures/cluster/parity.json`.
struct ClusterSigned: Decodable, Equatable {
    /// A setting signed along with an approval, so a new device gets the owner's policy and tools.
    struct Item: Decodable, Equatable {
        let key: String
        let label: String
        let value: String
        let revision: Int
    }

    let kind: String
    /// The host's own window: the host signs after Touch ID or Windows Hello there.
    var byHost: Bool?
    var requestId: String?
    var deviceId: String?
    var id: String?
    var name: String?
    var publicKey: String?
    var tailnetNode: String?
    var tier: String?
    var roles: [String]?
    var nonce: String?
    var expiresAt: Int64?
    var needsCode: Bool?
    /// Found on the local network: the code is on its *Ready to adopt* screen.
    var adopt: Bool?
    var epoch: Int?
    var lost: Bool?
    var key: String?
    var revision: Int?
    var host: String?
    var also: [Item]?

    var isDestructive: Bool { kind == "remove" || kind == "revoke" || kind == "standbyOff" }

    /// The exact text the main signature covers.
    func text(signerId: String, code: String = "", value: CantripSettingValue? = nil) throws -> String {
        switch kind {
        case "join":
            guard let requestId, let publicKey, let tier, let roles, let nonce, let expiresAt else { throw Self.incomplete }
            return try Self.canonical("join-approval", [
                ("request", requestId), ("key", publicKey), ("tailnet", tailnetNode ?? ""), ("tier", tier),
                ("roles", Self.sortedList(roles)), ("nonce", nonce), ("expires", String(expiresAt)), ("code", code), ("signer", signerId),
            ])
        case "remove":
            guard let deviceId, let publicKey, let epoch else { throw Self.incomplete }
            return try Self.canonical("remove", [("device", deviceId), ("key", publicKey), ("epoch", String(epoch)), ("lost", lost == true ? "1" : "0"), ("signer", signerId)])
        case "revoke":
            guard let id, let publicKey, let epoch else { throw Self.incomplete }
            return try Self.canonical("approver-revoke", [("id", id), ("key", publicKey), ("epoch", String(epoch)), ("signer", signerId)])
        case "setting":
            guard let key, let revision, let value else { throw Self.incomplete }
            return try Self.setting(key: key, value: value.signedText, revision: revision, signerId: signerId)
        case "share":
            guard let first = also?.first else { throw Self.incomplete }
            return try Self.setting(key: first.key, value: first.value, revision: first.revision, signerId: signerId)
        default: throw Self.incomplete
        }
    }

    static func setting(key: String, value: String, revision: Int, signerId: String) throws -> String {
        try canonical("setting", [("key", key), ("value", value), ("revision", String(revision)), ("signer", signerId)])
    }

    static func canonical(_ domain: String, _ fields: [(String, String)]) throws -> String {
        var lines = ["cantrip-cluster/\(domain)/v1"]
        for (key, value) in fields {
            guard !value.utf8.contains(where: { $0 == 10 || $0 == 13 }) else { throw incomplete }
            lines.append("\(key)=\(value)")
        }
        return lines.joined(separator: "\n")
    }

    static func sortedList(_ values: [String]) -> String {
        values.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.joined(separator: ",")
    }

    static var incomplete: ServerConfigurationError {
        ServerConfigurationError(message: "Update Cantrip on this device to approve this.")
    }
}

extension CantripSettingValue {
    /// The value as both hosts sign it.
    var signedText: String {
        switch self {
        case .bool(let value): return "b:\(value)"
        case .int(let value): return "i:\(value)"
        case .double(let value): return value == value.rounded() ? "i:\(Int(value))" : "d:\(value)"
        case .string(let value): return "s:\(value)"
        }
    }
}

/// What this device answers a `signed` payload with.
struct ClusterApproval: Encodable, Equatable {
    var signerId: String?
    var code: String?
    var signature: String?
    var also: [String: String]?
}

/// This device's approver as `cluster.enroll` sends it.
struct ClusterApprover: Encodable, Equatable {
    let id: String
    let name: String
    let publicKey: String
    /// Over the text it attested, when it proves itself.
    var signature: String?
}

/// This device's own approval key: P-256 in the Secure Enclave, unusable without Face ID or Touch ID
/// (or, on a Mac without Touch ID, its password). It never leaves the device, isn't backed up, and
/// stops working when the enrolled faces or fingers change, so set the device up again after that.
/// The simulator has no Secure Enclave and uses a software key behind the same prompt.
@MainActor
struct ClusterApprovalKey {
    private struct Saved: Codable { let id: String; let key: Data; let software: Bool }

    static let account = "cluster-approval-key"
    var read: () throws -> String? = { try Keychain.loadCredential(account) }
    var write: (String) throws -> Void = { try Keychain.saveCredential($0, for: account) }
    var authorize: (String) async throws -> Void = ClusterApprovalKey.softwareAuthorize

    /// Cantrip's own Home window keeps nothing in the Keychain; there the Mac signs for itself.
    static var isAvailable: Bool {
        #if CANTRIP_EMBEDDED
        return false
        #elseif targetEnvironment(simulator)
        return true
        #else
        return SecureEnclave.isAvailable
        #endif
    }

    static let softwareAuthorize: (String) async throws -> Void = { reason in
        #if DEBUG
        try await CantripUITestFixtures.authorizeSensitiveAction(reason)
        #else
        try await CantripBiometrics.authorize(reason)
        #endif
    }

    private func saved() -> Saved? {
        guard Self.isAvailable, let text = try? read() else { return nil }
        return try? JSONDecoder().decode(Saved.self, from: Data(text.utf8))
    }

    private static func publicKey(_ saved: Saved) throws -> String {
        let key = saved.software ? try P256.Signing.PrivateKey(rawRepresentation: saved.key).publicKey
            : try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: saved.key).publicKey
        return key.x963Representation.base64EncodedString()
    }

    /// This device as an approver, once it has a key.
    func approver(name: String) -> ClusterApprover? {
        saved().flatMap { saved in (try? Self.publicKey(saved)).map { ClusterApprover(id: saved.id, name: name, publicKey: $0) } }
    }

    /// A new key and ID, replacing any earlier one.
    func create(name: String) throws -> ClusterApprover {
        let id = "client:\(UUID().uuidString.lowercased())"
        let saved: Saved
        #if targetEnvironment(simulator)
        saved = Saved(id: id, key: P256.Signing.PrivateKey().rawRepresentation, software: true)
        #else
        guard Self.isAvailable else { throw ServerConfigurationError(message: "This device has no Secure Enclave, so it can't approve. Approve on another device.") }
        #if os(macOS)
        let gate: SecAccessControlCreateFlags = [.privateKeyUsage, .userPresence]
        #else
        let gate: SecAccessControlCreateFlags = [.privateKeyUsage, .biometryCurrentSet]
        #endif
        var failure: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, gate, &failure) else {
            throw failure?.takeRetainedValue() ?? ServerConfigurationError(message: "This device couldn't create its approval key.")
        }
        do {
            saved = Saved(id: id, key: try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation, software: false)
        } catch {
            throw ServerConfigurationError(message: "This device couldn't create its approval key. Set up Face ID or Touch ID in its Settings, then try again.")
        }
        #endif
        try write(String(decoding: JSONEncoder().encode(saved), as: UTF8.self))
        return ClusterApprover(id: id, name: name, publicKey: try Self.publicKey(saved))
    }

    /// Signs `signed` and everything it carries, after one Face ID or Touch ID check.
    func approve(_ signed: ClusterSigned, code: String = "", value: CantripSettingValue? = nil, reason: String) async throws -> ClusterApproval {
        guard let saved = saved() else { throw ServerConfigurationError(message: "Set up this device to approve first.") }
        let main = try signed.text(signerId: saved.id, code: code, value: value)
        let also = try (signed.also ?? []).map { ($0.key, try ClusterSigned.setting(key: $0.key, value: $0.value, revision: $0.revision, signerId: saved.id)) }
        let sign = try await signer(saved, reason: reason)
        return ClusterApproval(signerId: saved.id, code: code, signature: try sign(main), also: Dictionary(uniqueKeysWithValues: try also.map { ($0.0, try sign($0.1)) }))
    }

    /// Signs one text, which names this key, after one Face ID or Touch ID check.
    func sign(reason: String, _ text: (_ signerId: String) throws -> String) async throws -> (id: String, text: String, signature: String) {
        guard let saved = saved() else { throw ServerConfigurationError(message: "Set up this device to approve first.") }
        let said = try text(saved.id)
        return (saved.id, said, try await signer(saved, reason: reason)(said))
    }

    /// This device as an approver, with its signature over `text`. A key that stopped working is replaced: asking to be set up is how it's mended.
    func enroll(name: String, reason: String, text: (ClusterApprover) throws -> String) async throws -> (approver: ClusterApprover, text: String) {
        var me = try approver(name: name) ?? create(name: name)
        guard let saved = saved() else { throw ServerConfigurationError(message: "This device couldn't save its approval key. Try again.") }
        var said = try text(me)
        do { me.signature = try await signer(saved, reason: reason)(said) } catch is DeadKey {
            me = try create(name: name)
            guard let new = self.saved() else { throw DeadKey() }
            said = try text(me)
            me.signature = try await signer(new, reason: reason)(said)
        }
        return (me, said)
    }

    private struct DeadKey: LocalizedError {
        var errorDescription: String? { "This device's approval key no longer works, for example after Face ID was set up again. Stop it from approving on another device, then set it up again." }
    }

    /// Signs any number of texts after one Face ID or Touch ID check.
    private func signer(_ saved: Saved, reason: String) async throws -> (String) throws -> String {
        if saved.software {
            let key = try P256.Signing.PrivateKey(rawRepresentation: saved.key)
            try await authorize(reason)
            return { try key.signature(for: Data($0.utf8)).rawRepresentation.base64EncodedString() }
        } else {
            // The Secure Enclave itself refuses to sign without this check; one covers every signature.
            let context = LAContext()
            context.localizedFallbackTitle = ""
            context.localizedReason = reason
            #if os(macOS)
            let policy = LAPolicy.deviceOwnerAuthentication
            #else
            let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
            #endif
            guard try await context.evaluatePolicy(policy, localizedReason: reason) else { throw CancellationError() }
            let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: saved.key, authenticationContext: context)
            return { text in
                do { return try key.signature(for: Data(text.utf8)).rawRepresentation.base64EncodedString() } catch { throw DeadKey() }
            }
        }
    }

    /// What people compare on two screens; the hosts' `fingerprint`.
    static func fingerprint(_ publicKey: String) -> String {
        let hex = Array(SHA256.hash(data: Data(publicKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<min($0 + 4, hex.count)]) }.joined(separator: " ")
    }

    /// "Face ID", "Touch ID", "Optic ID", or the Mac's password.
    nonisolated static var gateName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default:
            #if os(macOS)
            return "Password"
            #else
            return "Face ID"
            #endif
        }
    }
}

extension CantripSettingsManifest {
    static let enrollKey = "cluster.enroll"

    /// *Get This Device Adopted* on a paired device: live only where this one can prove what it is.
    func forPhone(proves: Bool) -> CantripSettingsManifest {
        guard proves, fields.contains(where: { $0.signed?.kind == "code" }) else { return self }
        var copy = self
        for p in copy.pages.indices {
            for s in copy.pages[p].sections.indices {
                for f in copy.pages[p].sections[s].fields.indices where copy.pages[p].sections[s].fields[f].signed?.kind == "code" {
                    copy.pages[p].sections[s].fields[f].readOnly = nil
                    copy.pages[p].sections[s].fields[f].readOnlyReason = nil
                }
            }
        }
        return copy
    }

    /// The same manifest as this device may use it: with its key approved, what needs an approval is
    /// a live control; until then the lock says where to set that up, and only setting it up is live. Unchanged without a cluster.
    func forApprover(_ id: String?, available: Bool) -> CantripSettingsManifest {
        guard cluster != nil else { return self }
        let known = Set(fields.map(\.key))
        let approves = id.map { known.contains("cluster.approver.\($0)") } ?? false
        let waiting = id.map { known.contains("cluster.waiting.\($0)") } ?? false
        var copy = self
        copy.pages = pages.map { page in
            var page = page
            page.sections = page.sections.map { section in
                var section = section
                section.fields = section.fields.compactMap { field in
                    guard let signed = field.signed, signed.byHost != true else { return field }
                    if field.key == Self.enrollKey, !available || approves || waiting { return nil }
                    var field = field
                    if approves || field.key == Self.enrollKey {
                        field.readOnly = nil
                        field.readOnlyReason = nil
                    } else if waiting {
                        field.readOnlyReason = "Waiting for you to let this device approve, on the coordinator."
                    } else if available {
                        field.readOnlyReason = section.fields.contains { $0.key == Self.enrollKey }
                            ? "Tap Use This Device to Approve below, or use one that can." : "Set up this device under Who can approve, or use one that can."
                    }
                    return field
                }
                return section
            }
            return page
        }
        return copy
    }
}
