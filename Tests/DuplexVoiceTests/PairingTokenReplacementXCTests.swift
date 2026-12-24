import Foundation
import XCTest
@testable import Cantrip

/// Replacing the pairing token from Cantrip's own Settings window closes every connection but the one
/// that carries the answer; it used to close that one too, so the window lost its connection.
@MainActor
final class PairingTokenReplacementXCTests: XCTestCase {
    func testTheSettingsWindowGetsItsAnswer() async throws {
        // The token lives in the home folder or the Keychain, so this only runs in a home of its own,
        // as the verification gate gives it. A skip there counts as a failure.
        let real = String(cString: getpwuid(getuid()).pointee.pw_dir)
        try XCTSkipIf(RemoteTokenFile.url.path.hasPrefix(real + "/Library/"), "needs a throwaway home")
        let old = "pairing-replacement-test-token-1234567890"
        try RemoteTokenFile.store(old)

        let server = RemoteControlServer(manager: SessionManager(),
                                         encodingQueue: DispatchQueue(label: "cantrip.xctest.token"), requestLog: { _ in })
        server.advertisesLANService = false
        let port = Int.random(in: 28_000...42_000)
        server.start(port: port, token: old, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(300))

        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }
        func call(_ method: String, _ token: String, body: String? = nil) async throws -> Int? {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/settings")!)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(LocalClientKey.value, forHTTPHeaderField: "X-Cantrip-Local-Key")
            request.httpBody = body.map { Data($0.utf8) }
            return (try await client.data(for: request).1 as? HTTPURLResponse)?.statusCode
        }
        let answered = try await call("POST", old, body: #"{"action":"rotatePairingToken"}"#)
        XCTAssertEqual(answered, 200)
        let new = try XCTUnwrap(RemoteTokenFile.load())
        XCTAssertNotEqual(new, old)
        let withOld = try await call("GET", old), withNew = try await call("GET", new)
        XCTAssertEqual(withOld, 401, "the replaced token stops working at once")
        XCTAssertEqual(withNew, 200)
    }
}
