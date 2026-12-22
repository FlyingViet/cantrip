@testable import CantripCluster
import CryptoKit
import XCTest

/// What proves a phone (design section 10.2, "Approving from anywhere"): Apple's own sample passes, and one
/// change to an otherwise good attestation is enough to refuse it, for the reason given.
final class AppAttestXCTests: XCTestCase {
    struct Fixture: Decodable {
        struct Apple: Decodable { var appID, challenge, keyId, object: String; var category: UInt32; var now, expired: Int64 }
        struct Input: Decodable { var host, nonce, id, name, key: String }
        struct Sealed: Decodable { var phonePrivate, key, box, code: String; var expiresAt: Int64 }
        var apple: Apple, input: Input, sealed: Sealed, enrollText, codeText, cardText, answerText: String
    }

    func fixture() throws -> Fixture {
        let url = SettingsSnapshot.configURL.deletingLastPathComponent().appendingPathComponent("app-attest.json")
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func code(_ body: () throws -> Void) -> String {
        do { try body() } catch { return (error as? ClusterError)?.code ?? "\(error)" }
        return "accepted"
    }

    func testApplesSampleIsAcceptedUnderApplesRoot() throws {
        let a = try fixture().apple
        var attest = AppAttest()
        func check(_ challenge: String? = nil, now: Int64? = nil) -> String {
            code { try attest.check(object: a.object, keyId: a.keyId, clientData: Array((challenge ?? a.challenge).utf8), now: now ?? a.now) }
        }
        XCTAssertEqual(check(), "attest-app", "someone else's app")
        attest.appHash = SHA256.hash(data: Data(a.appID.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(check(), "attest-category", "not from TestFlight or the App Store")
        attest.categories = [a.category]
        XCTAssertEqual(check(), "accepted")
        XCTAssertEqual(check("another challenge"), "attest-statement")
        XCTAssertEqual(check(now: a.expired), "attest-chain")
        attest.root = TestAttestation().root
        XCTAssertEqual(check(), "attest-chain", "only Apple's root")
    }

    func testOneWrongPartIsEnoughToRefuse() {
        let apple = TestAttestation(), now: Int64 = 1_800_000_000_000
        var attest = AppAttest()
        XCTAssertEqual(code { try attest.check(apple.make("text", nonce: "n"), text: "text", now: now) }, "attest-chain", "a root of one's own")
        attest.root = apple.root
        func check(_ edit: (inout TestAttestation.Change) -> Void) -> String { code { try attest.check(apple.make("text", nonce: "n", edit), text: "text", now: now) } }
        XCTAssertEqual(check { _ in }, "accepted", "control")
        XCTAssertEqual(check { $0.category = 4 }, "accepted", "the App Store")
        XCTAssertEqual(check { $0.category = 3 }, "attest-category", "a developer's own build")
        XCTAssertEqual(check { $0.category = 6 }, "attest-category")
        XCTAssertEqual(check { $0.category = nil }, "attest-category-missing")
        XCTAssertEqual(check { $0.app = "9M3XNFG4J7.com.example.other" }, "attest-app")
        XCTAssertEqual(check { $0.environment = Array("appattestdevelop".utf8) }, "attest-environment")
        XCTAssertEqual(check { $0.system = "macosx" }, "attest-system", "the app on a Mac")
        XCTAssertEqual(check { $0.system = nil }, "attest-system")
        XCTAssertEqual(check { $0.counter = 1 }, "attest-key")
        XCTAssertEqual(check { $0.otherKeyId = true }, "attest-key")
        XCTAssertEqual(check { $0.text = "another text" }, "attest-statement")
        XCTAssertEqual(check { $0.end = Date(timeIntervalSince1970: 1_750_000_000) }, "attest-chain", "expired")
        var broken = apple.make("text", nonce: "n")
        for object in ["", "AAAA", String(broken.object.dropLast(8)), String(repeating: "A", count: 60_000)] {
            broken.object = object
            XCTAssertEqual(code { try attest.check(broken, text: "text", now: now) }, "attest-format")
        }
    }

    func testAChallengeCountsOnceAndNotForLong() {
        var c = PhoneChallenges()
        let a = c.issue(0), b = c.issue(0)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(code { try c.take(a, 299_999) }, "accepted")
        XCTAssertEqual(code { try c.take(a, 299_999) }, "attest-challenge", "used")
        XCTAssertEqual(code { try c.take(b, 300_000) }, "attest-challenge", "too late")
        XCTAssertEqual(code { try c.take("made up", 0) }, "attest-challenge")
        let first = c.issue(0)
        for _ in 0..<16 { _ = c.issue(0) }
        XCTAssertEqual(code { try c.take(first, 0) }, "attest-challenge", "only the last 16 are kept")
    }

    /// Both hosts and the app read this fixture.
    func testTheTextsAndTheSealAreTheSameEverywhere() throws {
        let f = try fixture(), i = f.input
        XCTAssertEqual(try ClusterText.phoneEnroll(host: i.host, nonce: i.nonce, id: i.id, name: i.name, publicKey: i.key), f.enrollText)
        XCTAssertEqual(try ClusterText.phoneCode(host: i.host, nonce: i.nonce, name: i.name, key: i.key), f.codeText)
        XCTAssertEqual(try ClusterText.phoneCard(host: i.host, nonce: i.nonce, card: "00000000-0000-4000-8000-0000000000C1", revision: 2, digest: "abab", shown: ["h", "r", "Line é"], signerId: i.id), f.cardText)
        XCTAssertEqual(try ClusterText.codeAnswer(text: f.codeText, key: f.sealed.key, box: f.sealed.box, expiresAt: f.sealed.expiresAt), f.answerText)
        let host = ClusterCrypto.generateDeviceKey(), key = try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(base64Encoded: f.sealed.phonePrivate)!)
        let vector: [String: Any] = ["key": f.sealed.key, "box": f.sealed.box, "expiresAt": f.sealed.expiresAt, "signature": ClusterCrypto.sign(f.answerText, secretKey: host.secretKey)]
        let read = try TestCluster.Phone.open(vector, text: f.codeText, key: key, host: host.publicKey)
        XCTAssertEqual(read?.code, f.sealed.code)
        // This host's own answer: only for that key, that request and that expiry.
        let own = try SealedAdoptionCode(code: "135790", expiresAt: 7, text: f.codeText, phoneKey: i.key) { ClusterCrypto.sign($0, secretKey: host.secretKey) }
        XCTAssertEqual(try TestCluster.Phone.open(own.json, text: f.codeText, key: key, host: host.publicKey)?.code, "135790")
        XCTAssertNil(try TestCluster.Phone.open(own.json, text: f.enrollText, key: key, host: host.publicKey), "another request")
        XCTAssertNil(try TestCluster.Phone.open(own.json.merging(["expiresAt": Int64(8)]) { $1 }, text: f.codeText, key: key, host: host.publicKey), "a changed expiry")
        XCTAssertNil(try TestCluster.Phone.open(own.json, text: f.codeText, key: key, host: ClusterCrypto.generateDeviceKey().publicKey), "another host")
        XCTAssertThrowsError(try TestCluster.Phone.open(own.json, text: f.codeText, key: P256.KeyAgreement.PrivateKey(), host: host.publicKey), "another phone")
    }
}
