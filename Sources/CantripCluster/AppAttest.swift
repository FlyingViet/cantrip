import CryptoKit
import Foundation
import Security

// What an iPhone proves about itself before it may do an owner's work from anywhere (design section
// 10.2, "Approving from anywhere"): Apple's App Attest, checked offline against Apple's root.
// Mirrors appAttest.ts; both are checked against Tests/Fixtures/cluster/app-attest.json.

/// What a phone sends with a request it attested.
public struct PhoneAttestation: Equatable, Sendable {
    public var nonce, keyId, object: String
    public init(nonce: String, keyId: String, object: String) { (self.nonce, self.keyId, self.object) = (nonce, keyId, object) }

    public init?(_ json: Any?) {
        guard let json = json as? [String: Any], let nonce = json["nonce"] as? String, let keyId = json["keyId"] as? String, let object = json["object"] as? String else { return nil }
        self.init(nonce: nonce, keyId: keyId, object: object)
    }
}

public struct AppAttest: Sendable {
    /// SHA-256 of the team and bundle ID of Cantrip for iPhone and iPad (Clients/CantripIOS/project.yml), as an attestation carries it.
    public var appHash = "226aaad82aeca5044f96be52275698ba6df5037680ae9c1ee1d0c4f2841266cf"
    /// TestFlight and App Store. A build signed with a developer certificate is 3: an agent on a developer's Mac could make one.
    public var categories: Set<UInt32> = [2, 4]
    /// DER of the only root accepted.
    public var root = AppAttest.appleRoot
    public init() {}

    /// The part that failed goes in `code` for the log; the owner reads what to do.
    static func refusal(_ part: String) -> ClusterError {
        let message = part == "category-missing" ? "This iPhone's iOS is too old for this. Update iOS, or use the device's own screen."
            : part == "challenge" ? "That took too long. Try again."
            : "Apple didn't confirm that this is Cantrip on an iPhone, so nothing changed. Update Cantrip from TestFlight, or use the device's own screen."
        return ClusterError(code: "attest-\(part)", message: message, status: 403)
    }

    static let maximumObject = 32_768
    static let nonceOID: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x02]
    static let systemOID: [UInt8] = [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x08, 0x07]
    /// The OCTET STRING "iphoneos".
    static let phoneSystem: [UInt8] = [0x04, 0x08] + Array("iphoneos".utf8)

    /// Throws unless Apple certified that this app, on an iPhone or iPad, made a key for exactly `text`.
    public func check(_ a: PhoneAttestation, text: String, now: Int64) throws {
        try check(object: a.object, keyId: a.keyId, clientData: [UInt8](SHA256.hash(data: Data(text.utf8))), now: now)
    }

    func check(object: String, keyId: String, clientData: [UInt8], now: Int64) throws {
        guard object.utf8.count <= Self.maximumObject * 4 / 3 + 4, let data = Data(base64Encoded: object), let keyId = Data(base64Encoded: keyId).map({ [UInt8]($0) }), keyId.count == 32,
              let top = CBOR.read([UInt8](data)), top["fmt"]?.text == "apple-appattest", let auth = top["authData"]?.bytes,
              let chain = top["attStmt"]?["x5c"]?.items?.map(\.bytes), chain.count == 2, let leafDER = chain[0], let middleDER = chain[1] else { throw Self.refusal("format") }

        // The chain, up to the one root and on its dates.
        guard let leaf = SecCertificateCreateWithData(nil, Data(leafDER) as CFData), let middle = SecCertificateCreateWithData(nil, Data(middleDER) as CFData),
              let root = SecCertificateCreateWithData(nil, root as CFData) else { throw Self.refusal("format") }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates([leaf, middle] as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust,
              SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess, SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetVerifyDate(trust, Date(timeIntervalSince1970: Double(now) / 1000) as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil), (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.count == 3 else { throw Self.refusal("chain") }

        // It covers exactly this statement.
        guard let extensions = DER.extensions(of: leafDER) else { throw Self.refusal("format") }
        let nonce = [UInt8](SHA256.hash(data: Data(auth + clientData)))
        guard extensions[Self.nonceOID] == [0x30, 0x24, 0xa1, 0x22, 0x04, 0x20] + nonce else { throw Self.refusal("statement") }

        // The key, the credential and the app.
        guard let key = SecCertificateCopyKey(leaf), let point = SecKeyCopyExternalRepresentation(key, nil).map({ [UInt8]($0 as Data) }), point.count == 65,
              [UInt8](SHA256.hash(data: Data(point))) == keyId, auth.count > 87 else { throw Self.refusal("key") }
        guard auth[0..<32].map({ String(format: "%02x", $0) }).joined() == appHash else { throw Self.refusal("app") }
        guard Array(auth[33..<37]) == [0, 0, 0, 0], Array(auth[53..<55]) == [0, 32], Array(auth[55..<87]) == keyId else { throw Self.refusal("key") }
        guard Array(auth[37..<53]) == Array("appattest".utf8) + [UInt8](repeating: 0, count: 7) else { throw Self.refusal("environment") }
        guard let system = extensions[Self.systemOID], Self.contains(system, Self.phoneSystem) else { throw Self.refusal("system") }

        // The signed data ends with the public key again, then what kind of build this is.
        var rest = auth[87...]
        guard let cose = CBOR.next(&rest), cose[-2]?.bytes == Array(point[1..<33]), cose[-3]?.bytes == Array(point[33..<65]) else { throw Self.refusal("key") }
        guard !rest.isEmpty, let more = CBOR.next(&rest), rest.isEmpty, let category = more["apple_validation_category_01"]?.bytes, category.count == 4 else { throw Self.refusal("category-missing") }
        guard categories.contains(category.reversed().reduce(0) { $0 << 8 | UInt32($1) }) else { throw Self.refusal("category") }
    }

    private static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        bytes.count >= part.count && (0...(bytes.count - part.count)).contains { bytes[$0..<($0 + part.count)].elementsEqual(part) }
    }

    /// "Apple App Attestation Root CA", from https://www.apple.com/certificateauthority/private/ (valid to 2045-03-15).
    public static let appleRoot = Data(base64Encoded: """
    MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw
    JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK
    QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa
    Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv
    biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y
    bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh
    NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au
    Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/
    MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw
    CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn
    53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV
    oyFraWVIyd/dganmrduC1bmTBGwD
    """, options: .ignoreUnknownCharacters)!
}

/// Challenges a host gave out: random, once, for five minutes, in memory only.
public struct PhoneChallenges: Sendable {
    static let lifetime: Int64 = 300_000, most = 16
    private var open: [(nonce: String, until: Int64)] = []
    public init() {}

    public mutating func issue(_ now: Int64) -> String {
        open.removeAll { $0.until <= now }
        if open.count >= Self.most { open.removeFirst() }
        let nonce = ClusterCrypto.randomNonceText()
        open.append((nonce, now + Self.lifetime))
        return nonce
    }

    /// Takes it out whatever follows, so nothing can be tried twice with one.
    public mutating func take(_ nonce: String, _ now: Int64) throws {
        guard let i = open.firstIndex(where: { $0.nonce == nonce }) else { throw AppAttest.refusal("challenge") }
        guard open.remove(at: i).until > now else { throw AppAttest.refusal("challenge") }
    }
}

/// The adoption code on its way to one phone: readable only with the key that phone made for it.
public struct SealedAdoptionCode: Codable, Equatable, Sendable {
    /// This answer's own public key, then nonce, ciphertext and tag, and the host's signature over all of it.
    public var key, box, signature: String
    public var expiresAt: Int64

    struct Plain: Codable { var code: String; var expiresAt: Int64 }

    static func secret(_ shared: SharedSecret, _ text: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("cantrip-adopt-code/v1\n\(text)".utf8), outputByteCount: 32)
    }

    /// `text` is the statement the phone attested; `phoneKey` is the key it names.
    public init(code: String, expiresAt: Int64, text: String, phoneKey: String, sign: (String) throws -> String) throws {
        guard let raw = Data(base64Encoded: phoneKey), let to = try? P256.KeyAgreement.PublicKey(x963Representation: raw) else { throw ClusterError(code: "bad-key", message: "Malformed key.") }
        let own = P256.KeyAgreement.PrivateKey()
        let plain = try JSONEncoder().encode(Plain(code: code, expiresAt: expiresAt))
        let sealed = try AES.GCM.seal(plain, using: Self.secret(own.sharedSecretFromKeyAgreement(with: to), text)).combined!
        (key, box, self.expiresAt) = (own.publicKey.x963Representation.base64EncodedString(), sealed.base64EncodedString(), expiresAt)
        signature = ""
        signature = try sign(ClusterText.codeAnswer(text: text, key: key, box: box, expiresAt: expiresAt))
    }

    public var json: [String: Any] { ["key": key, "box": box, "signature": signature, "expiresAt": expiresAt] }
}

public extension ClusterText {
    /// What a phone attests, and signs with its approval key, to be set up as an approver.
    static func phoneEnroll(host: String, nonce: String, id: String, name: String, publicKey: String) throws -> String {
        try canonical("phone-enroll", [("host", host), ("nonce", nonce), ("id", id), ("name", name), ("key", publicKey)])
    }

    /// What a phone attests to get this device's adoption code, sealed to `key`.
    static func phoneCode(host: String, nonce: String, name: String, key: String) throws -> String {
        try canonical("phone-code", [("host", host), ("nonce", nonce), ("name", name), ("key", key)])
    }

    /// What a phone attests, and signs with its approval key, to approve one revision of one action card. `shown` is what
    /// the card said on the phone, so another device can't get this approval by showing it as something else.
    static func phoneCard(host: String, nonce: String, card: String, revision: Int, digest: String, shown: [String], signerId: String) throws -> String {
        try canonical("phone-card", [("host", host), ("nonce", nonce), ("card", card), ("revision", String(revision)), ("digest", digest),
                                     ("shown", SHA256.hash(data: Data(shown.map { "\($0.utf8.count):\($0)" }.joined().utf8)).map { String(format: "%02x", $0) }.joined()), ("signer", signerId)])
    }

    static func codeAnswer(text: String, key: String, box: String, expiresAt: Int64) throws -> String {
        let hash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        return try canonical("phone-code-answer", [("request", hash), ("key", key), ("box", box), ("expires", String(expiresAt))])
    }
}

/// As much CBOR as an attestation uses: definite lengths, no tags, no floats.
indirect enum CBOR: Equatable {
    case int(Int64), bytes([UInt8]), text(String), array([CBOR]), map([(CBOR, CBOR)])

    static func == (a: CBOR, b: CBOR) -> Bool {
        switch (a, b) {
        case (.int(let x), .int(let y)): return x == y
        case (.bytes(let x), .bytes(let y)): return x == y
        case (.text(let x), .text(let y)): return x == y
        case (.array(let x), .array(let y)): return x == y
        case (.map(let x), .map(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        default: return false
        }
    }

    var bytes: [UInt8]? { if case .bytes(let b) = self { return b }; return nil }
    var text: String? { if case .text(let t) = self { return t }; return nil }
    var items: [CBOR]? { if case .array(let a) = self { return a }; return nil }
    subscript(_ key: String) -> CBOR? { self[.text(key)] }
    subscript(_ key: Int64) -> CBOR? { self[.int(key)] }
    private subscript(_ key: CBOR) -> CBOR? { if case .map(let m) = self { return m.first { $0.0 == key }?.1 }; return nil }

    /// One value that fills `bytes`.
    static func read(_ bytes: [UInt8]) -> CBOR? {
        var rest = bytes[...]
        guard let value = next(&rest), rest.isEmpty else { return nil }
        return value
    }

    static func next(_ s: inout ArraySlice<UInt8>, depth: Int = 0) -> CBOR? {
        guard depth < 8, let head = s.popFirst() else { return nil }
        var n = UInt64(head & 31)
        if n >= 24 {
            guard n <= 27 else { return nil }
            let size = 1 << (n - 24)
            guard s.count >= size else { return nil }
            n = s.prefix(size).reduce(0) { $0 << 8 | UInt64($1) }
            s = s.dropFirst(size)
        }
        guard n <= UInt64(Int32.max) else { return nil }
        let count = Int(n)
        switch head >> 5 {
        case 0: return .int(Int64(n))
        case 1: return .int(-1 - Int64(n))
        case 2, 3:
            guard s.count >= count else { return nil }
            let part = Array(s.prefix(count))
            s = s.dropFirst(count)
            return head >> 5 == 2 ? .bytes(part) : String(bytes: part, encoding: .utf8).map { .text($0) }
        case 4:
            guard count <= s.count else { return nil }
            var out: [CBOR] = []
            for _ in 0..<count {
                guard let v = next(&s, depth: depth + 1) else { return nil }
                out.append(v)
            }
            return .array(out)
        case 5:
            guard count <= s.count else { return nil }
            var out: [(CBOR, CBOR)] = []
            for _ in 0..<count {
                guard let k = next(&s, depth: depth + 1), !out.contains(where: { $0.0 == k }), let v = next(&s, depth: depth + 1) else { return nil }
                out.append((k, v))
            }
            return .map(out)
        default: return nil
        }
    }
}

/// As much DER as finding a certificate's extensions takes. The certificate's signature was checked before.
enum DER {
    static func next(_ s: inout ArraySlice<UInt8>) -> (tag: UInt8, body: ArraySlice<UInt8>)? {
        guard let tag = s.popFirst(), tag & 31 != 31, let first = s.popFirst() else { return nil }
        var n = Int(first)
        if first >= 128 {
            let size = Int(first & 127)
            guard (1...3).contains(size), s.count >= size else { return nil }
            n = s.prefix(size).reduce(0) { $0 << 8 | Int($1) }
            s = s.dropFirst(size)
        }
        guard s.count >= n else { return nil }
        defer { s = s.dropFirst(n) }
        return (tag, s.prefix(n))
    }

    /// OID bytes to value bytes; nil when it isn't a certificate, or names one twice.
    static func extensions(of certificate: [UInt8]) -> [[UInt8]: [UInt8]]? {
        var all = certificate[...]
        guard var outer = next(&all), outer.tag == 0x30, let tbs = next(&outer.body), tbs.tag == 0x30 else { return nil }
        var fields = tbs.body
        while let field = next(&fields) {
            guard field.tag == 0xa3 else { continue }
            var wrapped = field.body
            guard var list = next(&wrapped), list.tag == 0x30 else { return nil }
            var out: [[UInt8]: [UInt8]] = [:]
            while !list.body.isEmpty {
                guard var one = next(&list.body), one.tag == 0x30, let oid = next(&one.body), oid.tag == 6, var value = next(&one.body) else { return nil }
                if value.tag == 1 {
                    guard let after = next(&one.body) else { return nil }
                    value = after
                }
                guard value.tag == 4, out.updateValue(Array(value.body), forKey: Array(oid.body)) == nil else { return nil }
            }
            return out
        }
        return nil
    }
}
