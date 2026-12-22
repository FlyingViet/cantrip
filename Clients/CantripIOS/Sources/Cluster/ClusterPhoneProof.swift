import CryptoKit
import DeviceCheck
import Foundation

/// What this iPhone or iPad shows a host about itself, so its owner can approve and get a new device's code from
/// any network (design section 10.2, "Approving from anywhere"): Apple's App Attest over one text the host's
/// challenge is in. The hosts check it (`AppAttest.swift`, `appAttest.ts`); all three share
/// `Tests/Fixtures/cluster/app-attest.json`.
@MainActor
struct ClusterPhoneProof {
    struct Challenge: Equatable { let nonce: String; let host: String }
    struct Attestation: Encodable, Equatable { let nonce: String; let keyId: String; let object: String }

    /// Cantrip itself on an iPhone or iPad: hosts accept no other app, and no iPhone app running on a Mac.
    var isAvailable: () -> Bool = {
        #if DEBUG
        if CantripUITestFixtures.stubsPhoneProof { return true }
        #endif
        #if os(iOS)
        return Bundle.main.bundleIdentifier?.hasSuffix(".hermbot") == true && DCAppAttestService.shared.isSupported && !ProcessInfo.processInfo.isiOSAppOnMac
        #else
        return false
        #endif
    }
    /// Face ID or Touch ID, never the passcode.
    var confirm: (String) async throws -> Void = ClusterApprovalKey.softwareAuthorize
    /// The key's ID and Apple's statement about it. Only called after `confirm`, or after the approval key signed.
    var certify: (_ hash: Data) async throws -> (keyId: String, object: Data) = { hash in
        #if DEBUG
        if CantripUITestFixtures.stubsPhoneProof { return ("stub", Data(hash)) }
        #endif
        #if os(iOS)
        do {
            let service = DCAppAttestService.shared, key = try await service.generateKey()
            return (key, try await service.attestKey(key, clientDataHash: hash))
        } catch {
            throw ServerConfigurationError(message: "Apple couldn't confirm Cantrip on this device just now. Check its internet connection, then try again.")
        }
        #else
        throw ServerConfigurationError(message: "Use Cantrip on an iPhone or iPad for this.")
        #endif
    }

    func attest(_ text: String, _ challenge: Challenge) async throws -> Attestation {
        let made = try await certify(Data(SHA256.hash(data: Data(text.utf8))))
        return Attestation(nonce: challenge.nonce, keyId: made.keyId, object: made.object.base64EncodedString())
    }

    static func enrollText(_ c: Challenge, _ me: ClusterApprover) throws -> String {
        try ClusterSigned.canonical("phone-enroll", [("host", c.host), ("nonce", c.nonce), ("id", me.id), ("name", me.name), ("key", me.publicKey)])
    }

    /// One revision of one action card, for one host, and what the card said here.
    static func cardText(_ c: Challenge, _ card: CantripRemoteActionCard, signerId: String) throws -> String {
        let shown = ([card.headline, card.riskLabel] + card.previewLines).map { "\($0.utf8.count):\($0)" }.joined()
        return try ClusterSigned.canonical("phone-card", [
            ("host", c.host), ("nonce", c.nonce), ("card", card.id), ("revision", String(card.revision)), ("digest", card.payloadDigest),
            ("shown", SHA256.hash(data: Data(shown.utf8)).map { String(format: "%02x", $0) }.joined()), ("signer", signerId),
        ])
    }

    static func codeText(_ c: Challenge, name: String, key: String) throws -> String {
        try ClusterSigned.canonical("phone-code", [("host", c.host), ("nonce", c.nonce), ("name", name), ("key", key)])
    }
}

/// The key each paired Mac first showed this device. A Mac that passes on another Mac's challenge would get an
/// approval meant for that other one, so a different key signs nothing until the Mac is paired again.
struct ClusterHostPin {
    static let defaultsKey = "cluster-host-keys"
    var defaults = UserDefaults.standard

    private var saved: [String: String] { defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:] }

    func check(_ host: String, for pairing: String) throws {
        if let known = saved[pairing] {
            guard known == host else {
                throw ServerConfigurationError(message: "This isn't the Mac this device approved on before, so nothing was signed. If you set Cantrip up again there, remove the Mac here and pair it again.")
            }
        } else {
            defaults.set(saved.merging([pairing: host]) { $1 }, forKey: Self.defaultsKey)
        }
    }

    func forget(_ pairing: String) { defaults.set(saved.filter { $0.key != pairing }, forKey: Self.defaultsKey) }
}

/// A new device's code as its host seals it for this phone.
struct ClusterSealedCode: Decodable, Equatable {
    let key: String
    let box: String
    let signature: String
    let expiresAt: Int64

    private struct Plain: Decodable { let code: String; let expiresAt: Int64 }

    /// Only from the host the challenge named, for exactly this request.
    func open(text: String, with key: P256.KeyAgreement.PrivateKey, host: String) throws -> ClusterAdoptionCode {
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        let answer = try ClusterSigned.canonical("phone-code-answer", [("request", hash), ("key", self.key), ("box", box), ("expires", String(expiresAt))])
        guard let hostKey = Data(base64Encoded: host).flatMap({ try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }), let signed = Data(base64Encoded: signature),
              hostKey.isValidSignature(signed, for: Data(answer.utf8)), let from = Data(base64Encoded: self.key), let sealed = Data(base64Encoded: box) else {
            throw ServerConfigurationError(message: "The answer didn't come from that device, so there's no code to show. Try again.")
        }
        let shared = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: from))
        let secret = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("cantrip-adopt-code/v1\n\(text)".utf8), outputByteCount: 32)
        let plain = try JSONDecoder().decode(Plain.self, from: AES.GCM.open(AES.GCM.SealedBox(combined: sealed), using: secret))
        return ClusterAdoptionCode(code: plain.code, expires: Date(timeIntervalSince1970: Double(plain.expiresAt) / 1000), device: host)
    }
}

/// A code this phone was given. In memory only, until it expires or is used.
struct ClusterAdoptionCode: Equatable {
    let code: String
    let expires: Date
    /// The new device's key, the same one its *Adopt* names.
    let device: String

    /// Never in a log or a crash report by accident.
    var description: String { "adoption code" }

    @MainActor private static var latest: ClusterAdoptionCode?
    @MainActor static func keep(_ code: ClusterAdoptionCode?) { latest = code }

    /// The code for the device with `key`, while it still counts.
    @MainActor static func current(for key: String?, now: Date = Date()) -> String? {
        if let latest, latest.expires <= now { self.latest = nil }
        return latest?.device == key ? latest?.code : nil
    }
}

extension ClusterAdoptionCode: CustomStringConvertible, CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: []) }
}
