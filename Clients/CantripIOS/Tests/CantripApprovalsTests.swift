import XCTest
@testable import Hermes

private final class ApprovalsURLProtocol: URLProtocol {
    @MainActor static var handler: ((String) -> (Int, [String: Any]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Task { @MainActor in
            let (status, json) = Self.handler?(request.url?.path ?? "") ?? (500, [:])
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil),
                  let data = try? JSONSerialization.data(withJSONObject: json) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

/// Every approval waiting on the Mac, in the Inspector's Live pane.
@MainActor
final class CantripApprovalsTests: XCTestCase {
    private var open: [[String: Any]] = []
    private var revision = "r1"
    private var listReads = 0

    private func card(_ id: String, created: Double, state: String = "pending") -> [String: Any] {
        ["id": id, "kind": "gates_trust", "symbol": "checkmark.shield", "verbTitle": "Approve merge checks", "title": "Checks", "headline": "Card \(id)",
         "targetSummary": "repo-\(id)", "previewLines": ["Adds: make test"], "revision": 1, "payloadDigest": "abab", "state": state,
         "isHighRisk": true, "riskLabel": "Runs commands", "requiresConfirm": true, "statusLine": "Waiting", "expiresAt": 0, "updatedAt": 99,
         "createdAt": created, "cancelNote": "If you cancel, Cantrip won't ask again.", "originTitle": "Cantrip Home",
         "actions": state == "pending" ? ["approve", "cancel"] : []]
    }

    private func model() async -> CantripRemoteModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApprovalsURLProtocol.self]
        ApprovalsURLProtocol.handler = { [unowned self] path in
            switch path {
            case "/api/v1/actions/open":
                listReads += 1
                return (200, ["actions": open, "revision": revision])
            case let path where path.hasPrefix("/api/v1/actions/"):
                return (200, ["action": card(String(path.split(separator: "/").last!), created: 5, state: "succeeded")])
            default: return (404, [:])
            }
        }
        let suite = "CantripApprovalsTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults,
                                      credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in }))
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration), servers: profiles)
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "approvals-test", tailscaleOnly: true,
                                               startPollingImmediately: false)
        XCTAssertTrue(configured)
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            defaults.removePersistentDomain(forName: suite)
            ApprovalsURLProtocol.handler = nil
        }
        return model
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testTheListIsReadWhenItsRevisionMovesAndShownNewestFirst() async {
        let model = await model()
        open = [card("old", created: 1), card("new", created: 5)]
        model.observeHostHomeRevisions(CantripHomeSectionRevisions(tasks: "t"))
        XCTAssertEqual(listReads, 0, "an older Mac lists nothing and is asked for nothing")
        model.observeHostHomeRevisions(CantripHomeSectionRevisions(approvals: "r1"))
        await settle { model.openApprovals.count == 2 }
        model.observeHostHomeRevisions(CantripHomeSectionRevisions(approvals: "r1"))
        await Task.yield()
        XCTAssertEqual(listReads, 1)
        XCTAssertEqual(model.shownApprovals.map(\.id), ["new", "old"])
        XCTAssertEqual(model.shownApprovals.first?.cancelNote, "If you cancel, Cantrip won't ask again.")
        XCTAssertEqual(model.shownApprovals.first?.originTitle, "Cantrip Home")
        XCTAssertEqual(CantripInspectorState.attentionCount(sessions: [], homeSummary: nil, background: nil, approvals: model.openApprovals.count), 2)
        XCTAssertEqual(CantripInspectorCountBadge.spoken(2), "2 waiting for you")
        XCTAssertEqual(CantripInspectorCountBadge.spoken(0), "")
    }

    func testAnAnsweredCardKeepsItsReceiptUntilThePaneCloses() async {
        let model = await model()
        open = [card("new", created: 5), card("old", created: 1)]
        await model.refreshOpenApprovals()
        model.setHomeInspectorShown(true)
        open = [card("old", created: 1)]
        revision = "r2"
        await model.refreshOpenApprovals()
        XCTAssertEqual(model.shownApprovals.map(\.id), ["new", "old"])
        XCTAssertEqual(model.shownApprovals.first?.state, "succeeded")
        XCTAssertEqual(model.openApprovals.count, 1)
        model.setHomeInspectorShown(false)
        XCTAssertEqual(model.shownApprovals.map(\.id), ["old"])
    }

    func testAnAlertForACardAlreadyAnsweredShowsItsReceipt() async {
        let model = await model()
        model.openApproval("answered")
        XCTAssertNotNil(model.approvalRequest)
        await settle { !model.shownApprovals.isEmpty }
        XCTAssertEqual(model.shownApprovals.map(\.id), ["answered"])
        XCTAssertTrue(model.openApprovals.isEmpty)
    }

    func testAChildTabOpensItsOwnRepositorysCard() async {
        let model = await model()
        open = [card("new", created: 5), card("old", created: 1)]
        await model.refreshOpenApprovals()
        model.openApproval(forRepository: "repo-old")
        XCTAssertEqual(model.approvalFocus, "old")
        model.openApproval(forRepository: "elsewhere")
        XCTAssertEqual(model.approvalFocus, "new")
    }

    func testTheMacsRevisionAndTheChildsLabelDecode() throws {
        XCTAssertEqual(CantripSSEEvent.decode(event: "homeRevisions", data: #"{"approvalsRevision":"r9"}"#, eventID: nil),
                       .homeRevisions(CantripHomeSectionRevisions(approvals: "r9")))
        let listing = try JSONDecoder().decode(CantripSessionsResponse.self, from: Data(#"{"sessions":[],"approvalsRevision":"r9"}"#.utf8))
        XCTAssertEqual(listing.homeRevisions?.approvals, "r9")
        func child(_ more: String) throws -> CantripRemoteChildTab {
            try JSONDecoder().decode(CantripRemoteChildTab.self, from: Data(#"{"state":"finished","title":"a","parentTitle":"b"\#(more)}"#.utf8))
        }
        XCTAssertTrue(try child(#","waitsForApproval":true"#).waitsForApproval)
        XCTAssertFalse(try child("").waitsForApproval)
    }

    func testAnApprovalAlertNamesItsCard() throws {
        let id = UUID()
        let target = try XCTUnwrap(CantripNotificationTarget(userInfo: ["cantrip": [
            "kind": "approval", "eventID": id.uuidString, "sessionID": UUID().uuidString, "serverID": UUID().uuidString, "fingerprint": "f",
        ]]))
        XCTAssertEqual(target.kind, CantripNotificationTarget.approvalKind)
        XCTAssertEqual(target.eventID, id)
    }
}
