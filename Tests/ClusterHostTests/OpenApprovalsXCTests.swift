import CryptoKit
import XCTest
@testable import Cantrip

/// The open approvals every client lists in its Live pane (docs/cluster.md, "Action cards"), over HTTP.
@MainActor
final class OpenApprovalsXCTests: XCTestCase {
    private struct Executor: ActionBrokerExecutor {
        func execute(card: ActionBrokerCard, config: ActionBrokerConfig) async throws -> ActionBrokerExecutionReceipt {
            ActionBrokerExecutionReceipt(detail: "Done.", reference: nil)
        }
    }

    private var c: TestCluster!
    private var server: RemoteControlServer!
    private var manager: SessionManager!
    private let token = UUID().uuidString
    private var port = 0
    private var clock = Date()
    private var broker: ActionBroker { .shared }

    override func setUp() async throws {
        c = TestCluster()
        try c.configure()
        broker.resetForTesting(storageDir: c.dir.appendingPathComponent("broker"), config: ActionBrokerConfig(), executor: Executor())
        clock = Date().addingTimeInterval(-600)
        broker.now = { self.clock }
        manager = SessionManager()
        let before = (broker.manager, broker.onRaised, broker.onResolved)
        broker.attach(manager: manager)
        addTeardownBlock { @MainActor in
            let broker = ActionBroker.shared
            broker.now = Date.init
            (broker.manager, broker.onRaised, broker.onResolved) = before
        }
        server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        let end = Date().addingTimeInterval(10)
        while !server.isHTTPListenerReady {
            guard Date() < end else { return XCTFail("the server didn't start") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    override func tearDown() async throws {
        server.stop()
        c.tearDown()
    }

    private func get(_ path: String, ownWindow: Bool = false) async throws -> (json: [String: Any], text: String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if ownWindow { request.setValue(LocalClientKey.value, forHTTPHeaderField: LocalClientKey.header) }
        let (data, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        return (try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]), String(decoding: data, as: UTF8.self))
    }

    private func status(_ path: String) async throws -> Int? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
    }

    private func listed(ownWindow: Bool = false) async throws -> [[String: Any]] {
        let reply = try await get("actions/open", ownWindow: ownWindow)
        return try XCTUnwrap(reply.json["actions"] as? [[String: Any]])
    }

    private func ids(ownWindow: Bool = false) async throws -> [String] { try await listed(ownWindow: ownWindow).compactMap { $0["id"] as? String } }

    /// Each card is a second newer than the one before.
    private func propose(_ title: String = "Water the plants", in session: ChatSession? = nil, minutes: Int? = nil) throws -> ActionBrokerCard {
        clock.addTimeInterval(1)
        return try broker.propose(ActionBrokerProposal(kind: .reminderCreate, title: nil, payload: ActionBrokerPayload(title: title), expiresInMinutes: minutes),
                                  attachTo: session)
    }

    private func mergeChecks() throws -> ActionBrokerCard {
        clock.addTimeInterval(1)
        var payload = ActionBrokerPayload(subject: "1 line added", body: "+ make test")
        payload.title = "sample-app"
        payload.args = GatesApproval.Version(repo: "/tmp/sample-app", commit: "abc1234", sha256: String(repeating: "a", count: 64)).arguments
        return try broker.propose(ActionBrokerProposal(kind: .gatesTrust, title: "Merge checks changed", payload: payload, expiresInMinutes: nil), fromHost: true)
    }

    func testTheListKeepsAnOldPendingCardDropsResolvedOnesAndOmitsTheOneTimeValue() async throws {
        let old = try propose("The old one")
        for n in 0..<210 {
            let card = try propose("Newer \(n)")
            _ = try broker.cancel(id: card.id, actor: "test")
        }
        XCTAssertFalse(broker.allCards().contains { $0.id == old.id }, "the recent list has lost it, as the chat has")
        let approved = try propose("Approved"), newest = try propose("Newest")
        _ = try await broker.approve(id: approved.id, revision: approved.revision, payloadDigest: approved.payloadDigest,
                                     approvalNonce: approved.approvalNonce, gesture: "human_ui", executorLabel: "test")
        let open = try await ids()
        XCTAssertEqual(open, [newest.id.uuidString, old.id.uuidString], "newest first, only what still waits")

        // Not even this Mac's own window gets the one-time value from the list; it's on the card itself.
        for ownWindow in [false, true] {
            let reply = try await get("actions/open", ownWindow: ownWindow)
            XCTAssertFalse(reply.text.contains("approvalNonce"))
            for card in [old, newest] { XCTAssertFalse(reply.text.contains(card.approvalNonce)) }
        }
        let own = try await get("actions/\(old.id.uuidString)", ownWindow: true)
        XCTAssertTrue(own.text.contains(old.approvalNonce), "the check above can see one")

        // It is still there after a restart: 200 newer finished cards don't push it out of the file.
        let folder = c.dir.appendingPathComponent("broker")
        broker.resetForTesting(storageDir: folder, config: ActionBrokerConfig(), executor: Executor())
        broker.loadFromDisk()
        let after = try await ids()
        XCTAssertEqual(after, open)
    }

    func testACardLeavesTheListWhenItsTimeIsUpAndTheRevisionMoves() async throws {
        var resolved: [UUID] = []
        broker.onResolved = { resolved.append($0.id) }
        let card = try propose(minutes: 5)
        let before = try await get("actions/open").json["revision"] as? String
        let listing = try await get("sessions").json["approvalsRevision"] as? String
        XCTAssertEqual(before, listing, "clients learn from the tab list that it moved")
        clock.addTimeInterval(301)
        let open = try await ids()
        XCTAssertEqual(open, [])
        XCTAssertEqual(resolved, [card.id])
        let after = try await get("actions/open").json["revision"] as? String
        XCTAssertNotEqual(before, after)
    }

    func testTheListIsServedWithCantripHomeTurnedOff() async throws {
        let was = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = false
        defer { AppSettings.shared.cantripHomeEnabled = was }
        XCTAssertEqual(server.homeSectionRevisions(), ["approvalsRevision": broker.revision.uuidString])
    }

    func testCardsSayWhereTheyCameFromAndAPrivateTabsStayOnThisMac() async throws {
        let tab = manager.active
        tab.isPrivate = false
        let home = try propose("From Home", in: manager.homeSession), shared = try propose("From a tab", in: tab)
        let all = try await listed()
        XCTAssertEqual(all.compactMap { $0["id"] as? String }, [shared.id.uuidString, home.id.uuidString])
        XCTAssertEqual(all.compactMap { $0["originSessionID"] as? String }, [tab.id.uuidString, manager.homeSession.id.uuidString])
        XCTAssertEqual(all.first?["originTitle"] as? String, tab.title)
        XCTAssertNotNil(HostServices.approvalNotice(shared, in: tab))
        tab.isPrivate = true
        let remote = try await ids(), own = try await ids(ownWindow: true)
        XCTAssertEqual(remote, [home.id.uuidString])
        XCTAssertEqual(own, [shared.id.uuidString, home.id.uuidString])
        XCTAssertNil(HostServices.approvalNotice(shared, in: tab), "no notification either")
        let whileOpen = try propose("While private", in: tab)

        // Its tab closes: nothing says any more that they came from a private one, except the cards.
        tab.isPrivate = false
        for card in [shared, whileOpen] {
            let listed = try await ids()
            XCTAssertFalse(listed.contains(card.id.uuidString))
            let recent = try await get("actions")
            XCTAssertTrue(recent.text.contains(home.id.uuidString))
            XCTAssertFalse(recent.text.contains(card.id.uuidString), "nor in the older list")
            let one = try await status("actions/\(card.id.uuidString)")
            XCTAssertEqual(one, 404)
        }
        let shown = try await status("actions/\(home.id.uuidString)"), mine = try await ids(ownWindow: true)
        XCTAssertEqual(shown, 200)
        XCTAssertEqual(mine.count, 3)
    }

    func testOnlyAMergeCheckCardSaysThatCancelMeansNeverAskedAgain() async throws {
        let plain = try propose(), checks = try mergeChecks()
        let cards = try await listed()
        XCTAssertEqual(cards.compactMap { $0["id"] as? String }, [checks.id.uuidString, plain.id.uuidString])
        XCTAssertTrue((cards[0]["cancelNote"] as? String ?? "").contains("won't ask again about this version"), "\(cards[0])")
        XCTAssertNil(cards[1]["cancelNote"])
        let cancelled = try broker.cancel(id: checks.id, actor: "test")
        XCTAssertNil(cancelled.cancelNote, "it's said before Cancel, not after")
        XCTAssertFalse(checks.shown.contains { $0.contains("won't ask again") }, "what a phone signs is unchanged")
    }

    func testRaisingACardTellsTheHostOnceAndItsNotificationNamesTheCard() throws {
        var raised: [UUID] = [], resolved: [UUID] = []
        broker.onRaised = { raised.append($0.id) }
        broker.onResolved = { resolved.append($0.id) }
        let card = try propose()
        XCTAssertEqual(raised, [card.id])
        XCTAssertEqual(resolved, [])
        _ = try broker.cancel(id: card.id, actor: "test")
        XCTAssertEqual(resolved, [card.id])
        let notice = try XCTUnwrap(HostServices.approvalNotice(card, in: manager.homeSession))
        XCTAssertEqual(notice.actionID, card.id.uuidString)

        let phone = RemotePushRegistration(installationID: UUID(), serverID: UUID(), deviceToken: String(repeating: "a", count: 64),
                                           environment: "development", inputNeeded: true)
        let event = RemoteCompletion(id: card.id, sessionID: manager.homeSession.id, title: "must-not-appear", summary: "must-not-appear", completedAt: Date(),
                                     kind: RemoteCompletion.approvalKind, expiresAt: card.expiresAt)
        let push = try RemoteNotifications.request(deliveryID: UUID(), completion: event, registration: phone, fingerprint: "paired", authorization: "fixture")
        let data = try XCTUnwrap(push.httpBody), body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let target = try XCTUnwrap(body["cantrip"] as? [String: String])
        XCTAssertEqual(target["kind"], "approval")
        XCTAssertEqual(target["eventID"], card.id.uuidString)
        XCTAssertEqual(((body["aps"] as? [String: Any])?["alert"] as? [String: String])?["title"], "Approval needed")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("must-not-appear"), "Apple sees no detail of the card")
    }

    func testAChildTabSaysWhenItWaitsForAnApproval() {
        var child = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: "Fix", prompt: "Fix", parentTitle: "Parent",
                             createdAt: Date(), updatedAt: Date())
        child.state = .finished
        child.note = "Waiting"
        child.lastGateLabel = "make check"
        XCTAssertFalse(child.waitsForApproval)
        XCTAssertNil(child.snapshot["waitsForApproval"])
        child.lastGateLabel = GatesApproval.label
        XCTAssertEqual(child.snapshot["waitsForApproval"] as? Bool, true)
        child.checksRunning = "Checking"
        XCTAssertFalse(child.waitsForApproval, "a retry is under way")
        child.checksRunning = nil
        child.state = .merged
        XCTAssertFalse(child.waitsForApproval)
    }
}
