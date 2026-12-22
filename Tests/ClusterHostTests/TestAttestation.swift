@testable import CantripCluster
import CryptoKit
import Foundation

/// App attestations under a root made here, shaped like Apple's (Tests/Fixtures/cluster/app-attest.json has
/// a real one). `AppAttest.root` is the only thing a test has to change for a host to accept them.
struct TestAttestation {
    let rootKey = P256.Signing.PrivateKey(), middleKey = P256.Signing.PrivateKey()
    let root: Data
    private let middle: [UInt8]
    static let start = Date(timeIntervalSince1970: 1_700_000_000), end = Date(timeIntervalSince1970: 2_000_000_000)

    init() {
        let ca: [[UInt8]] = [Self.ext([0x55, 0x1d, 0x13], [0x30, 0x03, 0x01, 0x01, 0xff], critical: true), Self.ext([0x55, 0x1d, 0x0f], [0x03, 0x02, 0x01, 0x06], critical: true)]
        root = Data(Self.certificate("Test Root", rootKey.publicKey, by: "Test Root", rootKey, ca))
        middle = Self.certificate("Test Middle", middleKey.publicKey, by: "Test Root", rootKey, ca)
    }

    /// The iPhone app as it is built, so the hash the hosts accept can't be another app's.
    static let cantrip: String = {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Clients/CantripIOS/project.yml")
        let lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        func first(_ key: String) -> String { lines.first { $0.hasPrefix("\(key): ") }.map { $0.dropFirst(key.count + 2).trimmingCharacters(in: ["\""]) } ?? "" }
        return "\(first("DEVELOPMENT_TEAM")).\(first("PRODUCT_BUNDLE_IDENTIFIER"))"
    }()

    /// What one test changes about an otherwise good attestation.
    struct Change {
        var app = TestAttestation.cantrip
        var category: UInt32? = 2
        var environment = Array("appattest".utf8) + [UInt8](repeating: 0, count: 7)
        var system: String? = "iphoneos"
        var counter: UInt8 = 0
        var text: String?
        var otherKeyId = false
        var end = TestAttestation.end
    }

    func make(_ text: String, nonce: String, _ edit: (inout Change) -> Void = { _ in }) -> PhoneAttestation {
        var c = Change()
        edit(&c)
        let key = P256.Signing.PrivateKey(), point = [UInt8](key.publicKey.x963Representation)
        let id = [UInt8](SHA256.hash(data: Data(c.otherKeyId ? [1] : point)))
        var auth = [UInt8](SHA256.hash(data: Data(c.app.utf8))) + [0x40, 0, 0, 0, c.counter] + c.environment + [0, 32] + id
        // {1: 2, 3: -7, -1: 1, -2: x, -3: y}
        auth += [0xa5, 1, 2, 3, 0x26, 0x20, 1, 0x21, 0x58, 32] + point[1..<33] + [0x22, 0x58, 32] + point[33..<65]
        if let category = c.category {
            auth += [0xa1] + Self.text("apple_validation_category_01") + [0x44] + (0..<4).map { UInt8(truncatingIfNeeded: category >> (8 * $0)) }
        }
        let hash = [UInt8](SHA256.hash(data: Data((c.text ?? text).utf8)))
        var extensions = [Self.ext(AppAttest.nonceOID, [0x30, 0x24, 0xa1, 0x22, 0x04, 0x20] + SHA256.hash(data: Data(auth + hash)))]
        if let system = c.system { extensions.append(Self.ext(AppAttest.systemOID, Self.tlv(0x30, Self.tlv(0x04, Array(system.utf8))))) }
        let leaf = Self.certificate("Test Leaf", key.publicKey, by: "Test Middle", middleKey, extensions, end: c.end)
        let object = [0xa3] + Self.text("fmt") + Self.text("apple-appattest")
            + Self.text("attStmt") + [0xa2] + Self.text("x5c") + [0x82] + Self.data(leaf) + Self.data(middle) + Self.text("receipt") + Self.data([0])
            + Self.text("authData") + Self.data(auth)
        return PhoneAttestation(nonce: nonce, keyId: Data(id).base64EncodedString(), object: Data(object).base64EncodedString())
    }

    // MARK: CBOR and DER

    private static func head(_ major: UInt8, _ n: Int) -> [UInt8] {
        n < 24 ? [major << 5 | UInt8(n)] : n < 256 ? [major << 5 | 24, UInt8(n)] : [major << 5 | 25, UInt8(n >> 8), UInt8(n & 255)]
    }
    private static func text(_ t: String) -> [UInt8] { head(3, t.utf8.count) + Array(t.utf8) }
    private static func data(_ d: [UInt8]) -> [UInt8] { head(2, d.count) + d }

    private static func tlv(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        let n = body.count
        return [tag] + (n < 128 ? [UInt8(n)] : n < 256 ? [0x81, UInt8(n)] : [0x82, UInt8(n >> 8), UInt8(n & 255)]) + body
    }

    private static func ext(_ oid: [UInt8], _ value: [UInt8], critical: Bool = false) -> [UInt8] {
        tlv(0x30, tlv(0x06, oid) + (critical ? [0x01, 0x01, 0xff] : []) + tlv(0x04, value))
    }

    private static func name(_ n: String) -> [UInt8] { tlv(0x30, tlv(0x31, tlv(0x30, tlv(0x06, [0x55, 0x04, 0x03]) + tlv(0x0c, Array(n.utf8))))) }

    private static func time(_ d: Date) -> [UInt8] {
        let f = DateFormatter()
        (f.locale, f.timeZone, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), TimeZone(identifier: "UTC"), "yyMMddHHmmss'Z'")
        return tlv(0x17, Array(f.string(from: d).utf8))
    }

    private static func certificate(_ subject: String, _ key: P256.Signing.PublicKey, by issuer: String, _ signer: P256.Signing.PrivateKey, _ extensions: [[UInt8]], end: Date = TestAttestation.end) -> [UInt8] {
        let algorithm = tlv(0x30, tlv(0x06, [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let serial = tlv(0x02, [1] + (0..<8).map { _ in UInt8.random(in: 0...255) })
        let tbs = tlv(0x30, tlv(0xa0, [0x02, 0x01, 0x02]) + serial + algorithm + name(issuer) + tlv(0x30, time(start) + time(end)) + name(subject)
            + [UInt8](key.derRepresentation) + tlv(0xa3, tlv(0x30, extensions.flatMap { $0 })))
        let signature = try! signer.signature(for: Data(tbs)).derRepresentation
        return tlv(0x30, tbs + algorithm + tlv(0x03, [0] + signature))
    }
}

extension TestCluster.Phone {
    /// Opens the sealed code as the app does, after checking who sealed it.
    static func open(_ sealed: [String: Any], text: String, key: P256.KeyAgreement.PrivateKey, host: String) throws -> (code: String, expiresAt: Int64)? {
        guard let from = sealed["key"] as? String, let box = sealed["box"] as? String, let signature = sealed["signature"] as? String, let at = sealed["expiresAt"] as? Int64,
              ClusterCrypto.verify(try ClusterText.codeAnswer(text: text, key: from, box: box, expiresAt: at), signature: signature, publicKey: host) else { return nil }
        let shared = try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: Data(base64Encoded: from)!))
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(base64Encoded: box)!), using: SealedAdoptionCode.secret(shared, text))
        let answer = try JSONDecoder().decode(SealedAdoptionCode.Plain.self, from: plain)
        return (answer.code, answer.expiresAt)
    }
}
