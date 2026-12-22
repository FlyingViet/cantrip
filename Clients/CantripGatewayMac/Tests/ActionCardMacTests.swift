import XCTest
@testable import Hermes

private final class ActionCardRequestProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest, [String: Any]) -> (Int, [String: Any]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
        }
        let sent = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        Task { @MainActor in
            let (status, json) = Self.handler?(request, sent) ?? (500, [:])
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
                  let data = try? JSONSerialization.data(withJSONObject: json) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

/// Approve on an action card in Cantrip's own window. A transcript never carries the card's one-time value, so
/// the window asks its own Mac for it; from any other Mac it is told how to approve.
@MainActor
final class ActionCardMacTests: XCTestCase {
    private func model(_ url: String) async -> CantripRemoteModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ActionCardRequestProtocol.self]
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration))
        let configured = await model.configure(url: url, pairingToken: "action-card-test", tailscaleOnly: true)
        XCTAssertTrue(configured, model.errorMessage ?? "Configuration failed")
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            ActionCardRequestProtocol.handler = nil
        }
        return model
    }

    private func card() throws -> CantripRemoteActionCard {
        try JSONDecoder().decode(CantripRemoteActionCard.self, from: JSONSerialization.data(withJSONObject: [
            "id": "c1", "kind": "reminder_create", "symbol": "bell", "verbTitle": "Create reminder", "title": "Reminder", "headline": "Water the plants",
            "targetSummary": "Reminders", "previewLines": ["Reminder: Water the plants"], "revision": 1, "payloadDigest": "abab", "state": "pending",
            "isHighRisk": false, "riskLabel": "Adds a reminder", "requiresConfirm": false, "statusLine": "Waiting", "expiresAt": 0, "updatedAt": 0,
            "actions": ["approve", "cancel"],
        ]))
    }

    func testTheMacsOwnWindowFetchesTheOneTimeValueAndApproves() async throws {
        let url = "http://127.0.0.1:48765"
        CantripLocalClientKey.register("local", for: url)
        addTeardownBlock { CantripLocalClientKey.register(nil, for: url) }
        let model = await model(url), card = try card()
        var sent: [String: Any] = [:]
        ActionCardRequestProtocol.handler = { request, body in
            switch request.url?.path ?? "" {
            case let path where path.hasSuffix("/actions/c1"): return (200, ["action": ["approvalNonce": "once"]])
            case let path where path.hasSuffix("/actions/c1/approve"):
                sent = body
                return body["approvalNonce"] as? String == "once" ? (200, ["ok": true, "action": ["state": "succeeded"]]) : (403, ["error": "Missing"])
            default: return (404, [:])
            }
        }
        let outcome = await model.approveActionCard(card)
        XCTAssertEqual(outcome, .approved)
        XCTAssertEqual(sent["payloadDigest"] as? String, "abab")
        XCTAssertNil(sent["proof"])
    }

    func testAnotherMacSaysHowToApproveAndIsNotAskedForTheValue() async throws {
        let model = await model("https://cantrip.example"), card = try card()
        var fetched = false
        ActionCardRequestProtocol.handler = { request, body in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/actions/c1") { fetched = true }
            return path.hasSuffix("/approve") ? (403, ["error": "Not approved yet. Approve on your iPhone.", "code": "needs-proof"]) : (404, [:])
        }
        let outcome = await model.approveActionCard(card)
        XCTAssertEqual(outcome, .notApproved("Not approved yet. Approve on your iPhone.", canAskMac: true))
        XCTAssertFalse(fetched)
    }
}
