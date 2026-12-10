import CryptoKit
import XCTest
@testable import CantripWatch

final class WatchDecisionsTests: XCTestCase {
    private let key = P256.Signing.PrivateKey()
    private let deviceID = "6F1C2A4E-0000-4000-8000-000000000001"

    override func setUp() {
        WatchSettings.lastRoute = nil
    }

    override func tearDown() {
        WatchSettings.lastRoute = nil
    }

    func testDecisionResolveTargetValidatesUUID() {
        let validID = "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"
        XCTAssertEqual(
            CantripWatchURL.decisionResolveTarget(id: validID),
            "/api/v1/watch/decisions/\(validID)/resolve"
        )
        XCTAssertNil(CantripWatchURL.decisionResolveTarget(id: "../etc/passwd"))
        XCTAssertNil(CantripWatchURL.decisionResolveTarget(id: "not-a-uuid"))
    }

    func testFetchAndResolveDecisionsAreP256Signed() async throws {
        let decisionID = "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC"
        var capturedPaths: [String] = []
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { request in
                let url = try XCTUnwrap(request.url)
                capturedPaths.append("\(request.httpMethod ?? "") \(url.path)")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Cantrip-Device"), self.deviceID)
                XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Cantrip-Signature"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                let body: Data
                if request.httpMethod == "GET", url.path == "/api/v1/watch/decisions" {
                    body = Data(#"{"decisions":[{"id":"\#(decisionID)","goalTitle":"Release","title":"Pick target","contextSummary":"Fastest track","options":[{"id":"a","label":"Option A","recommended":true}],"recommendedOptionID":"a","riskLevel":"low"}]}"#.utf8)
                } else {
                    body = Data(#"{"resolved":true,"decisions":[]}"#.utf8)
                }
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                ))
                return (body, response)
            }
        )

        let list = try await client.fetchPendingDecisions()
        XCTAssertEqual(list.decisions.count, 1)
        XCTAssertEqual(list.decisions.first?.id, decisionID)

        let resolved = try await client.resolveDecision(id: decisionID, optionID: "a")
        XCTAssertEqual(resolved.resolved, true)
        XCTAssertEqual(resolved.decisions?.isEmpty, true)
        XCTAssertEqual(capturedPaths, [
            "GET /api/v1/watch/decisions",
            "POST /api/v1/watch/decisions/\(decisionID)/resolve",
        ])
    }

    func testOlderHost404ReturnsEmptyDecisions() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { request in
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url),
                    statusCode: 404,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                ))
                return (Data(#"{"error":"not found"}"#.utf8), response)
            }
        )
        let list = try await client.fetchPendingDecisions()
        XCTAssertTrue(list.decisions.isEmpty)
    }
}
