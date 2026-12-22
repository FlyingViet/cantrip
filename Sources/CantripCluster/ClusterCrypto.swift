import Clibsodium
import CryptoKit
import Foundation

// libsodium only (design section 11.2, owner decision 5): Ed25519 device keys, their
// X25519 form for sealed boxes, XSalsa20-Poly1305 secretbox for values, BLAKE2b for digests.
// Byte-compatible with libsodium-wrappers on the Windows host and the Linux member.

public struct DeviceKeyPair: Codable, Equatable, Sendable {
    public var publicKey: String // base64, 32 bytes
    public var secretKey: String // base64, 64 bytes
    public init(publicKey: String, secretKey: String) {
        self.publicKey = publicKey
        self.secretKey = secretKey
    }
}

public enum ClusterCrypto {
    private static let initialized: Bool = sodium_init() >= 0

    static func ready() {
        precondition(initialized, "libsodium failed to initialise")
    }

    static func bytes(_ base64: String) -> [UInt8]? {
        Data(base64Encoded: base64).map { [UInt8]($0) }
    }

    /// A phone's P-256 key, as X9.63; a device's own keys are shorter.
    public static func isClientKey(_ base64: String) -> Bool { bytes(base64)?.count == 65 }

    static func b64(_ bytes: [UInt8]) -> String {
        Data(bytes).base64EncodedString()
    }

    public static func generateDeviceKey(seed: [UInt8]? = nil) -> DeviceKeyPair {
        ready()
        var pk = [UInt8](repeating: 0, count: Int(crypto_sign_PUBLICKEYBYTES))
        var sk = [UInt8](repeating: 0, count: Int(crypto_sign_SECRETKEYBYTES))
        if let seed {
            precondition(seed.count == Int(crypto_sign_SEEDBYTES))
            _ = crypto_sign_seed_keypair(&pk, &sk, seed)
        } else {
            _ = crypto_sign_keypair(&pk, &sk)
        }
        defer { sodium_memzero(&sk, sk.count) }
        return DeviceKeyPair(publicKey: b64(pk), secretKey: b64(sk))
    }

    public static func sign(_ message: String, secretKey: String) -> String {
        ready()
        guard var sk = bytes(secretKey), sk.count == Int(crypto_sign_SECRETKEYBYTES) else { return "" }
        defer { sodium_memzero(&sk, sk.count) }
        let m = [UInt8](message.utf8)
        var sig = [UInt8](repeating: 0, count: Int(crypto_sign_BYTES))
        _ = crypto_sign_detached(&sig, nil, m, UInt64(m.count), sk)
        return b64(sig)
    }

    /// Ed25519 for device keys. A 65-byte key is a paired client's P-256 key (Secure Enclave or
    /// Windows Hello), which signs approvals only: ECDSA over SHA-256, raw r||s.
    public static func verify(_ message: String, signature: String, publicKey: String) -> Bool {
        ready()
        if let pk = bytes(publicKey), pk.count == 65 {
            guard let raw = bytes(signature), raw.count == 64, let key = try? P256.Signing.PublicKey(x963Representation: pk),
                  let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return false }
            return key.isValidSignature(sig, for: Data(message.utf8))
        }
        guard let sig = bytes(signature), sig.count == Int(crypto_sign_BYTES),
              let pk = bytes(publicKey), pk.count == Int(crypto_sign_PUBLICKEYBYTES) else { return false }
        let m = [UInt8](message.utf8)
        return crypto_sign_verify_detached(sig, m, UInt64(m.count), pk) == 0
    }

    /// crypto_box_seal to the X25519 form of an Ed25519 device key.
    public static func seal(_ plain: [UInt8], to devicePublicKey: String) -> String? {
        ready()
        guard let edpk = bytes(devicePublicKey), edpk.count == 32 else { return nil }
        var xpk = [UInt8](repeating: 0, count: Int(crypto_box_PUBLICKEYBYTES))
        guard crypto_sign_ed25519_pk_to_curve25519(&xpk, edpk) == 0 else { return nil }
        var out = [UInt8](repeating: 0, count: plain.count + crypto_box_sealbytes())
        guard crypto_box_seal(&out, plain, UInt64(plain.count), xpk) == 0 else { return nil }
        return b64(out)
    }

    public static func openSealed(_ sealed: String, device: DeviceKeyPair) -> [UInt8]? {
        ready()
        guard let c = bytes(sealed), c.count >= crypto_box_sealbytes(),
              let edpk = bytes(device.publicKey), var edsk = bytes(device.secretKey), edsk.count == 64 else { return nil }
        defer { sodium_memzero(&edsk, edsk.count) }
        var xpk = [UInt8](repeating: 0, count: 32)
        var xsk = [UInt8](repeating: 0, count: 32)
        defer { sodium_memzero(&xsk, xsk.count) }
        guard crypto_sign_ed25519_pk_to_curve25519(&xpk, edpk) == 0,
              crypto_sign_ed25519_sk_to_curve25519(&xsk, edsk) == 0 else { return nil }
        var out = [UInt8](repeating: 0, count: c.count - crypto_box_sealbytes())
        guard crypto_box_seal_open(&out, c, UInt64(c.count), xpk, xsk) == 0 else { return nil }
        return out
    }

    public static func randomKey() -> [UInt8] {
        ready()
        var key = [UInt8](repeating: 0, count: Int(crypto_secretbox_KEYBYTES))
        crypto_secretbox_keygen(&key)
        return key
    }

    public static func secretboxEncrypt(_ plain: [UInt8], key: [UInt8]) -> (nonce: String, cipher: String) {
        ready()
        var nonce = [UInt8](repeating: 0, count: Int(crypto_secretbox_NONCEBYTES))
        randombytes_buf(&nonce, nonce.count)
        var out = [UInt8](repeating: 0, count: plain.count + Int(crypto_secretbox_MACBYTES))
        _ = crypto_secretbox_easy(&out, plain, UInt64(plain.count), nonce, key)
        return (b64(nonce), b64(out))
    }

    public static func secretboxDecrypt(cipher: String, nonce: String, key: [UInt8]) -> [UInt8]? {
        ready()
        guard let c = bytes(cipher), c.count >= Int(crypto_secretbox_MACBYTES),
              let n = bytes(nonce), n.count == Int(crypto_secretbox_NONCEBYTES) else { return nil }
        var out = [UInt8](repeating: 0, count: c.count - Int(crypto_secretbox_MACBYTES))
        guard crypto_secretbox_open_easy(&out, c, UInt64(c.count), n, key) == 0 else { return nil }
        return out
    }

    /// BLAKE2b-256 of the UTF-8 text, lowercase hex.
    public static func hashHex(_ text: String) -> String {
        ready()
        let m = [UInt8](text.utf8)
        var out = [UInt8](repeating: 0, count: 32)
        _ = crypto_generichash(&out, 32, m, UInt64(m.count), nil, 0)
        return out.map { String(format: "%02x", $0) }.joined()
    }

    /// What people compare on two screens: the first 16 hex digits of the key's SHA-256, in fours
    /// (SHA-256 so a phone or browser can show its own without libsodium).
    public static func fingerprint(_ publicKey: String) -> String {
        let hex = Array(SHA256.hash(data: Data(publicKey.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined())
        return stride(from: 0, to: hex.count, by: 4).map { String(hex[$0..<min($0 + 4, hex.count)]) }.joined(separator: " ")
    }

    public static func randomNonceText() -> String {
        ready()
        var b = [UInt8](repeating: 0, count: 16)
        randombytes_buf(&b, b.count)
        return b64(b)
    }

    public static func wipe(_ bytes: inout [UInt8]) {
        sodium_memzero(&bytes, bytes.count)
    }
}
