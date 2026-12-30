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

    // MARK: Everything else that waits for the user (`WaitingPrompts`)

    private func post(_ path: String, _ body: [String: Any]? = nil) async throws -> Int? {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/\(path)")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        return (try await URLSession.shared.data(for: request).1 as? HTTPURLResponse)?.statusCode
    }

    private func prompts() async throws -> [[String: Any]] {
        // The tab list is published right after a change, so it may be a moment behind.
        var reply = try await get("actions/open"), told: String?
        let end = Date().addingTimeInterval(5)
        repeat {
            reply = try await get("actions/open")
            told = try await get("sessions").json["approvalsRevision"] as? String
            if told == reply.json["revision"] as? String { break }
            try await Task.sleep(for: .milliseconds(20))
        } while Date() < end
        XCTAssertEqual(reply.json["revision"] as? String, told, "clients learn from the tab list that it moved")
        return try XCTUnwrap(reply.json["prompts"] as? [[String: Any]])
    }

    /// Sample tabs in this throwaway manager; what they ask comes in as a backend's request does.
    private func ask(_ kind: InputRequestSnapshot.Kind, _ title: String, in tab: ChatSession,
                     answered: @escaping (InputRequestAnswer) -> Void = { _ in }) -> UUID {
        tab.isStreaming = true
        let request = BackendInputRequest(kind: kind, source: "fixture", title: title, detail: "", choices: kind == .question ? ["Red", "Blue"] : [],
                                          allowsFreeform: false, handler: answered)
        tab.receiveInput(request)
        return request.snapshot.id
    }

    /// Not Private Local, which can be the active one; left as it was for the next test's manager.
    private func ordinaryTab() -> ChatSession {
        let tab = manager.sessions.first { !$0.isLocalPrivate && !$0.isPrivate && !$0.isMuseTab } ?? manager.newSession()
        addTeardownBlock { @MainActor in (tab.isStreaming, tab.isPrivate) = (false, false) }
        return tab
    }

    private func child(of parent: UUID, state: ChildTab.State, change: (inout ChildTab) -> Void = { _ in }) -> UUID {
        var child = ChildTab(id: UUID(), parentID: parent, queueItemID: UUID(), title: "Sample child", prompt: "Sample", parentTitle: "Sample parent",
                             createdAt: Date(), updatedAt: Date())
        child.state = state
        change(&child)
        ChildTabStore.shared.upsert(child)
        let id = child.id
        addTeardownBlock { @MainActor in ChildTabStore.shared.remove(id) }
        return id
    }

    func testAQuestionAPermissionAskAndAChildActionAreListedAndLeaveOnceAnswered() async throws {
        let tab = ordinaryTab()
        let quiet = try await get("actions/open")
        XCTAssertEqual((quiet.json["prompts"] as? [Any])?.count, 0)
        XCTAssertEqual(quiet.json["revision"] as? String, broker.revision.uuidString, "nothing waits: the approvals' own revision")

        var answers: [String] = []
        let question = ask(.question, "Which color?", in: tab) { answers.append("question \($0.decision.rawValue) \($0.text ?? "")") }
        let permission = ask(.approval, "Run make test?", in: tab) { answers.append("permission \($0.decision.rawValue)") }
        // Not one held open for a handoff: none exists here, so Home's next look at its handoffs would close it.
        let done = child(of: tab.id, state: .failed)
        manager.childTabs?.handoffsChanged()
        var revisions: [String?] = [quiet.json["revision"] as? String]
        func open() async throws -> Set<String> {
            revisions.append(try await get("actions/open").json["revision"] as? String)
            return Set(try await prompts().compactMap { $0["id"] as? String })
        }
        let all = try await prompts()
        XCTAssertEqual(all.map { $0["type"] as? String }, ["input", "input", "child"], "what stops work comes first")
        XCTAssertEqual(Set(all.compactMap { $0["sessionID"] as? String }), [tab.id.uuidString])
        XCTAssertEqual(all.first?["originTitle"] as? String, tab.title)
        // The chat's own cards, byte for byte: a client draws them with the same views and buttons.
        let asked = try XCTUnwrap(all.first { $0["id"] as? String == question.uuidString }?["input"] as? NSDictionary)
        XCTAssertEqual(asked, RemoteControlServer.inputObject(try XCTUnwrap(tab.pendingInputs.first { $0.id == question })) as NSDictionary)
        XCTAssertEqual((all.last?["child"] as? [String: Any])?["actions"] as? [String], ["open", "discard"])
        let before = try await open()
        XCTAssertEqual(before, [question.uuidString, permission.uuidString, done.uuidString])

        // Each is answered at the route its chat card uses.
        var status = try await post("sessions/\(tab.id.uuidString)/input/\(question.uuidString)", ["decision": "submit", "text": "Blue"])
        XCTAssertEqual(status, 200)
        var left = try await open()
        XCTAssertEqual(left, [permission.uuidString, done.uuidString])
        // Answered somewhere else (here: on the Mac itself), it leaves for everyone.
        try tab.respondToInput(id: permission, answer: .init(decision: .deny))
        left = try await open()
        XCTAssertEqual(left, [done.uuidString])
        status = try await post("sessions/\(tab.id.uuidString)/children/\(done.uuidString)/discard")
        XCTAssertEqual(status, 200)
        left = try await open()
        XCTAssertEqual(left, [])
        XCTAssertEqual(answers, ["question submit Blue", "permission deny"])
        XCTAssertEqual(ChildTabStore.shared.record(done)?.state, .discarded)
        XCTAssertEqual(Set(revisions).count, 4, "each answer moves the revision: \(revisions)")
        XCTAssertEqual(revisions.first, revisions.last, "with nothing left it is the approvals' own again")
    }

    func testOnlyChildrenThatNeedTheUserAreListed() {
        func waits(_ state: ChildTab.State, _ note: String? = nil, _ change: (inout ChildTab) -> Void = { _ in }) -> Bool {
            var child = ChildTab(id: UUID(), parentID: UUID(), queueItemID: UUID(), title: "Fix", prompt: "Fix", parentTitle: "Parent", createdAt: Date(), updatedAt: Date())
            (child.state, child.note) = (state, note)
            change(&child)
            return child.waitsForUser
        }
        for state in [ChildTab.State.conflict, .failed, .stopped, .unmerged] { XCTAssertTrue(waits(state), state.rawValue) }
        for state in [ChildTab.State.working, .needsInput, .finished, .merging, .merged, .noChanges, .discarded, .requeued] { XCTAssertFalse(waits(state), state.rawValue) }
        XCTAssertTrue(waits(.finished, "Waiting: pre-merge check (make check) failed: 1 error. Fix in the child tab and commit, or choose Try Again."))
        XCTAssertTrue(waits(.finished, "Waiting: " + ChildTabMerge.PreMergeCheckResult.timedOut(label: "make check", detail: ChildTabMerge.timeoutDetail(60)).heldNote), "its time ran out: Try Again is the user's")
        XCTAssertFalse(waits(.finished, ChildTabMerge.deferredNote(label: "make check", detail: "busy")), "Cantrip tries it again by itself")
        XCTAssertFalse(waits(.finished, "Waiting: uncommitted changes in sample-app. \(ChildTabMerge.retryNote)"))
        XCTAssertFalse(waits(.finished, "Waiting: pre-merge check (gates) failed: x. y") { $0.lastGateLabel = GatesApproval.label }, "its approval card is listed instead")
        XCTAssertFalse(waits(.finished, "Waiting: pre-merge check (a) failed: x. y") { $0.checksRunning = "Checking" }, "a retry is under way")
        XCTAssertFalse(waits(.unmerged, "\(ChildTab.leftUnmergedPrefix)its branch."), "the user already chose Leave")
        XCTAssertTrue(waits(.finished, ChildTab.keptOpenUnconfirmed) { $0.keepOpen = ChildTab.keptOpenUnconfirmed })
        let held = "Nothing to merge; open until its handoff is done"
        XCTAssertFalse(waits(.finished, held) { $0.keepOpen = held })
    }

    func testAHandoffThatWaitsOnTheUserIsListedUntilItsCheckSaysOtherwise() async throws {
        let delegations = CantripHomeDelegations.shared, home = manager.homeSession, tab = ordinaryTab()
        delegations.attach(manager: manager)
        // Or they go on watching this test's tabs and close a later test's sample child, which no handoff keeps open.
        addTeardownBlock { @MainActor in delegations.attach(manager: SessionManager()) }
        var handoff = CantripHomeDelegation(id: UUID(), tabID: tab.id, tabTitle: "Sample tab", summary: "Water the plants", prompt: "Water them.\n\nDone when: they are wet.",
                                            createdAt: Date().addingTimeInterval(-60))
        handoff.status = .completed
        handoff.finishedAt = Date()
        handoff.doneWhenState = .notMet
        handoff.doneWhenWaiting = .user
        var message = ChatMessage(role: .assistant, text: "Handed off.")
        func set(_ change: (inout CantripHomeDelegation) -> Void) {
            change(&handoff)
            message.delegations = [handoff]
            home.messages.removeAll { $0.id == message.id }
            home.messages.append(message)
        }
        defer { home.messages.removeAll { $0.id == message.id } }
        set { _ in }
        let listed = try await prompts()
        XCTAssertEqual(listed.map { $0["type"] as? String }, ["handoff"])
        XCTAssertEqual((listed.first?["handoff"] as? [String: Any])?["tabID"] as? String, tab.id.uuidString)
        for (what, change) in [("an install", { $0.doneWhenWaiting = .install }), ("more work", { $0.doneWhenWaiting = nil }),
                               ("done", { $0.doneWhenState = .met })] as [(String, (inout CantripHomeDelegation) -> Void)] {
            set(change)
            let now = try await prompts()
            XCTAssertTrue(now.isEmpty, what)
        }
        XCTAssertFalse({ var old = handoff; (old.doneWhenState, old.doneWhenWaiting) = (.notMet, .user)
            return old.waitsForUser(now: Date().addingTimeInterval(CantripHomeDoneWhen.recheckWindow + 60)) }(), "nothing reads its tab any more")
        set { ($0.doneWhenState, $0.doneWhenWaiting) = (.notMet, .user) }
        tab.isPrivate = true
        let hidden = try await prompts()
        XCTAssertTrue(hidden.isEmpty, "a private tab's handoff")
    }

    func testAPrivateTabsPromptsAreInNoListEvenForThisMacsOwnWindow() async throws {
        let tab = ordinaryTab()
        _ = ask(.question, "Which color?", in: tab)
        let waiting = child(of: tab.id, state: .conflict)
        let shown = try await prompts()
        XCTAssertEqual(shown.count, 2, "control: they are listed while the tab isn't private")
        tab.isPrivate = true
        let question = ask(.question, "Which private-thing?", in: tab)
        for ownWindow in [false, true] {
            let reply = try await get("actions/open", ownWindow: ownWindow)
            XCTAssertEqual((reply.json["prompts"] as? [Any])?.count, 0)
            for secret in ["private-thing", question.uuidString, waiting.uuidString] { XCTAssertFalse(reply.text.contains(secret)) }
        }
        XCTAssertEqual(tab.pendingInputs.map(\.id), [question], "it still waits in its tab")
    }
}
