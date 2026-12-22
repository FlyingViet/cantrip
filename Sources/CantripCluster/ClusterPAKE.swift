import Clibsodium
import Foundation

// The six-digit code of local adoption (design section 10.2, "Adopting on the local network").
// CPace (draft-irtf-cfrg-cpace-21) over X25519 with SHA-512, the draft's main variant: both sides prove the code and get
// one shared key. A recording of the exchange can't be tested against guesses, and a side that
// guesses learns only whether that one guess was right. Mirrors pake.ts; both run the draft's vectors.

/// One side's run of CPace. Use it once.
public struct ClusterPAKE {
    public enum Side: Sendable { case main, device }

    static let dsi = [UInt8]("CPace255".utf8)
    static let pointBytes = 32
    static let scalarBytes = 32
    static let macBytes = 32

    let side: Side
    let sid: [UInt8]
    private let scalar: [UInt8]
    /// This side's message.
    public let message: [UInt8]

    /// `context` is what both sides must agree on (the draft's channel identifier).
    public init(side: Side, code: String, context: [UInt8], sid: [UInt8]) throws {
        try self.init(side: side, password: [UInt8](code.utf8), context: context, sid: sid, scalar: nil)
    }

    init(side: Side, password: [UInt8], context: [UInt8], sid: [UInt8], scalar fixed: [UInt8]?) throws {
        ClusterCrypto.ready()
        self.side = side
        self.sid = sid
        var x = fixed ?? [UInt8](repeating: 0, count: Self.scalarBytes)
        if fixed == nil { randombytes_buf(&x, x.count) }
        scalar = x
        guard let y = Self.multiply(x, Self.generator(password: password, context: context, sid: sid)) else { throw Self.failed }
        message = y
    }

    static var failed: ClusterError { ClusterError(code: "wrong-code", message: "The two devices couldn't agree. Check the code and try again.", status: 403) }

    /// Each part with its length in front (LEB128), so no two lists of parts read the same.
    static func lengths(_ parts: [[UInt8]]) -> [UInt8] {
        var out: [UInt8] = []
        for part in parts {
            var n = part.count
            while n >= 128 { out.append(UInt8(n & 127) | 128); n >>= 7 }
            out.append(UInt8(n))
            out += part
        }
        return out
    }

    public static func context(_ parts: [String]) -> [UInt8] { lengths(parts.map { [UInt8]($0.utf8) }) }

    static func sha512(_ bytes: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(crypto_hash_sha512_BYTES))
        _ = crypto_hash_sha512(&out, bytes, UInt64(bytes.count))
        return out
    }

    static func generator(password: [UInt8], context: [UInt8], sid: [UInt8]) -> [UInt8] {
        let pad = max(0, 128 - 1 - lengths([password]).count - lengths([dsi]).count)
        let text = lengths([dsi, password, [UInt8](repeating: 0, count: pad), context, sid])
        return Curve25519Map.u(Array(sha512(text).prefix(pointBytes)))
    }

    /// Nil for a point of small order, as the draft's scalar_mult_vfy demands.
    static func multiply(_ scalar: [UInt8], _ point: [UInt8]) -> [UInt8]? {
        guard point.count == pointBytes, scalar.count == scalarBytes else { return nil }
        var q = [UInt8](repeating: 0, count: pointBytes)
        guard crypto_scalarmult(&q, scalar, point) == 0, sodium_is_zero(q, q.count) == 0 else { return nil }
        return q
    }

    static func sharedKey(sid: [UInt8], secret: [UInt8], transcript: [UInt8]) -> [UInt8] {
        sha512(lengths([dsi + [UInt8]("_ISK".utf8), sid, secret]) + transcript)
    }

    static let mainLabel = [UInt8]("cantrip-main".utf8), deviceLabel = [UInt8]("cantrip-device".utf8)

    /// The key both sides hold if, and only if, they used the same code and context.
    public func finish(_ peer: [UInt8]) throws -> ClusterPAKESession {
        try ClusterPAKESession(side: side, key: rawKey(peer, main: Self.mainLabel, device: Self.deviceLabel), sid: sid)
    }

    func rawKey(_ peer: [UInt8], main: [UInt8], device: [UInt8]) throws -> [UInt8] {
        guard let secret = Self.multiply(scalar, peer) else { throw Self.failed }
        let ya = side == .main ? message : peer, yb = side == .main ? peer : message
        return Self.sharedKey(sid: sid, secret: secret, transcript: Self.lengths([ya, main]) + Self.lengths([yb, device]))
    }
}

/// What follows the exchange: each side's proof, then sealed messages in order.
public final class ClusterPAKESession {
    private let sendKey: [UInt8], receiveKey: [UInt8]
    /// This side's proof that it holds the key, and the one it expects back.
    public let proof: [UInt8]
    private let expected: [UInt8]
    private var sent: UInt64 = 0, received: UInt64 = 0
    private var proven = false

    init(side: ClusterPAKE.Side, key: [UInt8], sid: [UInt8]) throws {
        func derive(_ label: String) -> [UInt8] {
            Array(ClusterPAKE.sha512(ClusterPAKE.lengths([[UInt8]("cantrip-adopt-v1".utf8), [UInt8](label.utf8), sid, key])).prefix(32))
        }
        let main = side == .main
        proof = derive(main ? "proof-main" : "proof-device")
        expected = derive(main ? "proof-device" : "proof-main")
        sendKey = derive(main ? "from-main" : "from-device")
        receiveKey = derive(main ? "from-device" : "from-main")
    }

    /// Nothing is sealed or opened before the other side proved the code.
    public func check(_ peerProof: [UInt8]) throws {
        guard peerProof.count == expected.count, sodium_memcmp(peerProof, expected, expected.count) == 0 else {
            throw ClusterError(code: "wrong-code", message: "Wrong code.", status: 403)
        }
        proven = true
    }

    private static func nonce(_ n: UInt64) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: Int(crypto_secretbox_NONCEBYTES))
        for i in 0..<8 { out[i] = UInt8(truncatingIfNeeded: n >> (8 * UInt64(i))) }
        return out
    }

    public func seal(_ plain: Data) throws -> [UInt8] {
        guard proven else { throw ClusterPAKE.failed }
        let bytes = [UInt8](plain)
        var out = [UInt8](repeating: 0, count: bytes.count + Int(crypto_secretbox_MACBYTES))
        guard crypto_secretbox_easy(&out, bytes, UInt64(bytes.count), Self.nonce(sent), sendKey) == 0 else { throw ClusterPAKE.failed }
        sent += 1
        return out
    }

    /// Refuses an edited, replayed, reordered or reflected message.
    public func open(_ sealed: [UInt8]) throws -> Data {
        guard proven, sealed.count >= Int(crypto_secretbox_MACBYTES) else { throw ClusterPAKE.failed }
        var out = [UInt8](repeating: 0, count: sealed.count - Int(crypto_secretbox_MACBYTES))
        guard crypto_secretbox_open_easy(&out, sealed, UInt64(sealed.count), Self.nonce(received), receiveKey) == 0 else {
            throw ClusterError(code: "bad-message", message: "A message in the adoption was changed on the way.", status: 403)
        }
        received += 1
        return Data(out)
    }
}

/// Elligator 2 (RFC 9380; the draft's appendix A.5): a hash to a point's u coordinate on Curve25519.
/// Arithmetic modulo 2^255 - 19 on sixteen 16-bit limbs, with no branch on a value.
enum Curve25519Map {
    typealias Field = [Int64]
    static let one: Field = [1] + Field(repeating: 0, count: 15)
    static let a: Field = [486_662 & 0xffff, 486_662 >> 16] + Field(repeating: 0, count: 14)

    static func carry(_ o: inout Field) {
        for i in 0..<16 {
            let c = o[i] >> 16
            o[i] -= c << 16
            if i < 15 { o[i + 1] += c } else { o[0] += 38 * c }
        }
    }

    static func add(_ x: Field, _ y: Field) -> Field { zip(x, y).map { $0 + $1 } }
    static func sub(_ x: Field, _ y: Field) -> Field { zip(x, y).map { $0 - $1 } }

    static func mul(_ x: Field, _ y: Field) -> Field {
        var t = Field(repeating: 0, count: 31)
        for i in 0..<16 { for j in 0..<16 { t[i + j] += x[i] * y[j] } }
        for i in 0..<15 { t[i] += 38 * t[i + 16] }
        var o = Array(t.prefix(16))
        carry(&o)
        carry(&o)
        return o
    }

    /// `x` to a public exponent of 255 bits: ones everywhere but in `zeroBits`.
    static func power(_ x: Field, zeroBits: Set<Int>, top: Int) -> Field {
        var r = one
        for bit in stride(from: top, through: 0, by: -1) {
            r = mul(r, r)
            if !zeroBits.contains(bit) { r = mul(r, x) }
        }
        return r
    }

    /// x^(p-2).
    static func inverse(_ x: Field) -> Field { power(x, zeroBits: [2, 4], top: 254) }
    /// x^((p-1)/2): 1 for a square, -1 for a non-square.
    static func legendre(_ x: Field) -> Field { power(x, zeroBits: [0, 3], top: 253) }

    static func unpack(_ bytes: [UInt8]) -> Field {
        var o = (0..<16).map { Int64(bytes[2 * $0]) | Int64(bytes[2 * $0 + 1]) << 8 }
        o[15] &= 0x7fff
        return o
    }

    static func pack(_ x: Field) -> [UInt8] {
        var t = x
        for _ in 0..<3 { carry(&t) }
        for _ in 0..<2 {
            var m = Field(repeating: 0, count: 16)
            m[0] = t[0] - 0xffed
            for i in 1..<15 {
                m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1)
                m[i - 1] &= 0xffff
            }
            m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1)
            m[14] &= 0xffff
            let keep = -((m[15] >> 16) & 1) // all ones when t was already below p
            for i in 0..<16 { t[i] = (t[i] & keep) | (m[i] & ~keep) }
        }
        return t.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    static func u(_ hash: [UInt8]) -> [UInt8] {
        let r = unpack(hash), rr = mul(r, r)
        let v = mul(sub(Field(repeating: 0, count: 16), a), inverse(add(one, add(rr, rr))))
        let vv = mul(v, v)
        let e = legendre(add(add(mul(vv, v), mul(a, vv)), v))
        // e*v - (1 - e)*A/2
        let half: Field = [243_331 & 0xffff, 243_331 >> 16] + Field(repeating: 0, count: 14)
        return pack(sub(mul(e, v), mul(sub(one, e), half)))
    }
}
