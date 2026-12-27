import XCTest
@testable import Hermes

private final class ApprovalsURLProtocol: URLProtocol {
    @MainActor static var handler: ((String, String, [String: Any]?) -> (Int, [String: Any]))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        // URLSession hands a protocol the body as a stream.
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            var buffer = [UInt8](repeating: 0, count: 4096)
            stream.open()
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        Task { @MainActor in
            let sent = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            let (status, json) = Self.handler?(request.httpMethod ?? "GET", request.url?.path ?? "", sent) ?? (500, [:])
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
    /// Nil: a Mac that lists only action cards.
    private var prompts: [[String: Any]]?
    private var posts: [String] = []
    private var confirmations = 0
    private let tab = UUID().uuidString, question = UUID().uuidString, permission = UUID().uuidString, child = UUID().uuidString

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
        ApprovalsURLProtocol.handler = { [unowned self] method, path, body in
            switch path {
            case "/api/v1/actions/open":
                listReads += 1
                return (200, ["actions": open, "revision": revision].merging(prompts.map { ["prompts": $0] } ?? [:]) { $1 })
            case let path where path.hasPrefix("/api/v1/actions/"):
                return (200, ["action": card(String(path.split(separator: "/").last!), created: 5, state: "succeeded")])
            case let path where method == "POST":
                let answer = (body ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
                posts.append("\(path) \(answer)")
                // The Mac's list loses an answered prompt.
                prompts?.removeAll { path.contains($0["id"] as! String) }
                return (200, ["accepted": true, "session": session()])
            case "/api/v1/sessions/\(tab)/input": return (200, ["requests": inputs()])
            case "/api/v1/sessions/\(tab)": return (200, ["session": session()])
            default: return (404, [:])
            }
        }
        let suite = "CantripApprovalsTests.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults,
                                      credentials: ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in }))
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration), servers: profiles,
                                       authorizeSensitiveAction: { [unowned self] _ in confirmations += 1 })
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

    private func inputs() -> [[String: Any]] {
        let common: [String: Any] = ["source": "Agent", "detail": "", "expiresAt": Date().timeIntervalSince1970 + 600]
        return [["id": question, "kind": "question", "title": "Which color?", "choices": ["Blue", "Red"], "allowsFreeform": true],
                ["id": permission, "kind": "approval", "title": "Run make test?", "choices": [String](), "allowsFreeform": false]]
            .map { $0.merging(common) { $1 } }
    }

    private func session() -> [String: Any] {
        ["id": tab, "title": "Asking tab", "workdir": "/tmp", "isStreaming": false, "canResume": false, "councilMode": false, "queuedCount": 0,
         "messages": [[String: Any]]()]
    }

    /// A question, a permission ask and a child tab of one tab, and a kind this build doesn't know.
    private func waiting() -> [[String: Any]] {
        let from: [String: Any] = ["sessionID": tab, "originTitle": "Asking tab"]
        let card: [String: Any] = ["id": child, "state": "finished", "title": "Fix the build", "prompt": "Fix it", "statusLine": "Finished", "updatedAt": 1,
                                   "branch": "child/fix", "actions": ["open", "discard"]]
        return (inputs().map { ["id": $0["id"]!, "type": "input", "input": $0] } + [["id": child, "type": "child", "child": card], ["id": UUID().uuidString, "type": "later-kind"]])
            .map { $0.merging(from) { $1 } }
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

    func testAQuestionAPermissionAskAndAChildActionShowInLiveAndAreGoneAfterTheAnswer() async throws {
        let model = await model()
        prompts = waiting()
        await model.refreshOpenApprovals()
        XCTAssertEqual(model.openPrompts.map(\.id), [question, permission, child], "a kind this build can't draw is left out")
        XCTAssertEqual(model.openPrompts.map(\.isInput), [true, true, false])
        XCTAssertEqual(Set(model.openPrompts.map(\.sessionID)), [tab])
        guard case .input(let asked) = model.openPrompts[0].content, case .child(let card) = model.openPrompts[2].content else { return XCTFail("wrong cards") }
        XCTAssertEqual(asked.choices, ["Blue", "Red"])
        XCTAssertEqual(card.actions, ["open", "discard"])

        let answered = await model.answer(model.openPrompts[0], asked, .init(decision: "submit", text: "Blue"))
        XCTAssertTrue(answered, model.errorMessage ?? "")
        XCTAssertEqual(model.openPrompts.map(\.id), [permission, child])
        // Answered on another device: the Mac's revision moves.
        prompts?.removeAll { $0["id"] as? String == permission }
        revision = "r2"
        model.observeHostHomeRevisions(CantripHomeSectionRevisions(approvals: "r2"))
        await settle { model.openPrompts.count == 1 }
        XCTAssertEqual(model.openPrompts.map(\.id), [child])
        _ = await model.performChildAction("discard", childID: child, parentID: tab)
        revision = "r3"
        model.observeHostHomeRevisions(CantripHomeSectionRevisions(approvals: "r3"))
        await settle { model.openPrompts.isEmpty }
        XCTAssertTrue(model.openPrompts.isEmpty)
        XCTAssertEqual(posts.map { $0.components(separatedBy: " ")[0] }, ["/api/v1/sessions/\(tab)/input/\(question)", "/api/v1/sessions/\(tab)/children/\(child)/discard"])
    }

    func testAnAnswerInLiveIsTheOneTheChatSends() async throws {
        let model = await model()
        for (index, answer) in [(0, CantripInputAnswer(decision: "submit", text: "Blue")), (1, .init(decision: "approve", text: nil)), (1, .init(decision: "deny", text: nil))] {
            prompts = waiting()
            await model.refreshOpenApprovals()
            let prompt = model.openPrompts[index]
            guard case .input(let request) = prompt.content else { return XCTFail("wrong card") }
            (posts, confirmations) = ([], 0)
            let live = await model.answer(prompt, request, answer)
            let fromLive = (posts, confirmations)
            (posts, confirmations) = ([], 0)
            let chat = await model.respondToInput(sessionID: tab, id: request.id, answer: answer, identity: model.usageIdentity, questionOnly: request.kind == "question")
            XCTAssertTrue(live && chat, model.errorMessage ?? "")
            XCTAssertEqual(fromLive.0.count, 1)
            XCTAssertEqual(fromLive.0, posts)
            XCTAssertEqual(fromLive.1, confirmations, "approving asks for the same confirmation")
            XCTAssertEqual(confirmations, answer.decision == "approve" ? 1 : 0)
        }
    }

    func testAListedPromptIsCountedOnceAndNeedsNoRowThatOnlyOpensItsTab() async throws {
        let model = await model()
        func tabs(_ more: [String: Any]) throws -> [CantripRemoteSession] {
            [try JSONDecoder().decode(CantripRemoteSession.self, from: JSONSerialization.data(withJSONObject: session().merging(more) { $1 }))]
        }
        let asking = try tabs(["pendingInputCount": 2])
        func rows() -> Int { CantripInspectorState.attentionItems(sessions: asking, homeSummary: nil, background: nil, errorMessage: nil, prompts: model.openPrompts).count }
        func count() -> Int { CantripInspectorState.attentionCount(sessions: asking, homeSummary: nil, background: nil, prompts: model.openPrompts) }
        await model.refreshOpenApprovals()
        XCTAssertTrue(model.openPrompts.isEmpty, "an older Mac lists none")
        XCTAssertEqual([rows(), count()], [1, 2], "its tabs keep their row and count")
        prompts = waiting()
        await model.refreshOpenApprovals()
        XCTAssertEqual([rows(), count()], [0, 3])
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
