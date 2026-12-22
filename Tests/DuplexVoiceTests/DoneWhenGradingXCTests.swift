import Foundation
import Network
import XCTest
@preconcurrency @testable import Cantrip

/// What the Done when checker reads and who may answer it, on the real input builder, router and
/// verdict parser. The router CLIs and model servers are fakes; every other step is the app's own.
@MainActor
final class DoneWhenGradingXCTests: XCTestCase {
    var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("grading-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    /// A tool-free Claude Code router that always answers with `verdict`.
    func router(_ name: String, answering verdict: [String: Any]) throws -> MessageRouter.Provider {
        let answer = directory.appendingPathComponent(name + ".json")
        try JSONSerialization.data(withJSONObject: verdict).write(to: answer)
        return .claude(command: try script(name, "cat '\(answer.path)'"))
    }

    func script(_ name: String, _ body: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    // MARK: Reading window

    private let proofs = ["1) QueueXCTests.testEmptyKey: failed before the fix, passes now (0.012 s).",
                          "2) make check: passed, 0 issues in 3320 ms."]
    private let doneWhen = "1) An empty key test fails before the fix and passes after.\n2) make check passes."

    /// A long reply whose proof ends well before the last 3,000 characters (the notes after it use
    /// the whole 9,000 a single reply can get).
    private func longReply(heading: String) -> String {
        "Started on the queue.\n\nOutcome: Fixed the empty key.\n" + proofs.joined(separator: "\n")
            + "\n\n\(heading)\n" + (1...400).map { "Follow-up idea \($0): look at the retry timer." }.joined(separator: "\n")
    }

    func testProofBeforeTheCutInTheOutcomeBlockGradesMet() async throws {
        let reply = longReply(heading: "## Notes")
        XCTAssertFalse(reply.suffix(9_000).contains("testEmptyKey"), "the proof is before every cut")
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: [reply]))
        let provider = try router("met", answering: ["met": true, "confidence": 0.9, "evidence": proofs])
        let verdict = try await CantripHomeDoneWhen.check(input, provider)
        XCTAssertEqual(CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0), .met)
        let read = try XCTUnwrap(input.replies.first)
        XCTAssertTrue(read.contains(proofs.joined(separator: "\n")), "the block is whole")
        XCTAssertLessThan(read.count, 9_400, "the rest of the reply stays cut")
    }

    /// The block is found by its label only: proof elsewhere before the cut is still not read, nor
    /// is a block inside a code fence, and an endless block is bounded.
    func testOnlyALabelledOutcomeBlockIsReadPastTheCut() throws {
        let unlabelled = longReply(heading: "## Notes").replacingOccurrences(of: "Outcome: Fixed", with: "Fixed")
        let fenced = longReply(heading: "```").replacingOccurrences(of: "Outcome:", with: "```\nOutcome:")
        for reply in [unlabelled, fenced] {
            let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: [reply]))
            XCTAssertFalse(input.replies.joined().contains("testEmptyKey"))
        }
        let endless = "Outcome: x\n" + String(repeating: "word ", count: 20_000)
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: [endless]))
        XCTAssertLessThan(input.replies.joined().count, 21_200)
        for label in ["**Outcome:** done", "## Outcome", "**Outcome for Home:** done", "outcome: done"] {
            XCTAssertNotNil(CantripHomeDoneWhen.outcomeBlock(in: "Text.\n\n\(label)\n1) proof"), label)
        }
        XCTAssertNil(CantripHomeDoneWhen.outcomeBlock(in: "The outcome: nothing.\nOutcomes vary."))
    }

    /// Every handoff asks for the block, and prompts stored by earlier builds still give the same
    /// criteria. Home's card shows the block's sentence, not its proof lines.
    func testHandoffsAskForTheBlockAndOldPromptsStillParse() throws {
        let prompt = try CantripHomeHandoffBrief(goal: "Fix the queue", context: [], constraints: [],
                                                 doneWhen: doneWhen, provedLater: []).composed(origin: .home(request: nil))
        for text in [prompt, AdaptivePrompt.compactHandoff(prompt, guided: false),
                     AdaptivePrompt.compactHandoff(prompt, guided: true),
                     CantripHomeDoneWhen.sendBack(missing: "No test.", doneWhen: doneWhen, attempt: 1)] {
            XCTAssertTrue(text.contains("End your final reply with an \"Outcome:\" block"), text)
        }
        for closing in CantripHomeHandoffBrief.closings {
            XCTAssertEqual(CantripHomeDoneWhen.criteria(in: "Goal: x\n\nDone when: \(doneWhen)\n\n\(closing)"), doneWhen)
        }
        XCTAssertEqual(CantripHomeDelegations.briefOutcome("Work.\n\nOutcome: Fixed the empty key.\n" + proofs.joined(separator: "\n\n")),
                       "Fixed the empty key.")
    }

    /// A child tab's record keeps a few shortened paragraphs; the checker reads its saved chat.
    func testAnArchivedChildsWholeReplyIsRead() throws {
        let childID = UUID(), run = UUID()
        let prompt = "Goal: x\n\nDone when: \(doneWhen)"
        var asked = ChatMessage(role: .user, text: prompt, runID: run)
        asked.threadID = asked.id
        var reply = ChatMessage(role: .assistant, text: "Fixed.\n\n" + proofs.joined(separator: "\n"), runID: run)
        reply.threadID = asked.id
        try StateStore.shared.saveMessages(sessionID: childID, messages: [asked, reply])
        var child = ChildTab(id: childID, parentID: UUID(), queueItemID: UUID(), title: "Queue", prompt: prompt,
                             parentTitle: "Project", createdAt: Date(), updatedAt: Date())
        child.summary = "Fixed…"
        var handoff = CantripHomeDelegation(tabID: childID, tabTitle: "Queue", summary: "Queue", prompt: prompt,
                                            createdAt: Date(), anchorMessageID: nil)
        XCTAssertEqual(CantripHomeDelegations.savedReplies(handoff, child: child, waitsForAnswer: true).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines), "Fixed…", "without its message, the record")
        handoff.tabMessageID = asked.id
        XCTAssertEqual(CantripHomeDelegations.savedReplies(handoff, child: child, waitsForAnswer: true), [reply.text])
    }

    /// The router copies the proof out of the text it was sent, as models do: what it copies has to be
    /// what the reply says, slashes included.
    func testAProofWithSlashesCopiedFromTheInputIsAccepted() async throws {
        let received = directory.appendingPathComponent("received").path
        let copy = try script("copier", """
        { printf '%s ' "$@"; cat; } > '\(received)'
        proof=$(grep -o 'Pushed 1a2b3c4d..5e6f7a8b HEAD to origin[^ ]*main' '\(received)' | head -1 | sed 's/\\\\/\\\\\\\\/g')
        printf '{"met":true,"confidence":0.9,"evidence":["%s"]}' "$proof"
        """)
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(
            doneWhen: "The fix is on origin/main.", goal: nil, replies: ["Pushed 1a2b3c4d..5e6f7a8b HEAD to origin/main ok."]))
        let verdict = try await CantripHomeDoneWhen.check(input, .claude(command: copy))
        XCTAssertEqual(verdict.evidence, ["Pushed 1a2b3c4d..5e6f7a8b HEAD to origin/main"])
        XCTAssertTrue(verdict.met)
    }

    // MARK: The user's own approval

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {}
        func cancel() {}
        func reset() {}
    }

    private func session(_ id: UUID = UUID(), keepingTranscript: Bool = false) -> ChatSession {
        let backend = TabBackend()
        let made = ChatSession(id: id, copilotBackend: backend,
                               backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
        if !keepingTranscript { made.messages = [] }
        return made
    }

    private let venueDoneWhen = "1) Set times are imported.\n2) The venue change stays unapplied until the user approves it."
    private let venueReply = "Set times imported: 41 rows read back. The user approved the venue change, so I applied it."

    /// Runs the real re-check of a finished handoff whose tab later applied a change the brief ruled
    /// out, after `message` arrived in the tab. The router says met, relying on `approval`.
    private func recheck(message: String, fromUser: Bool, approval: String) async throws -> CantripHomeDelegation {
        let home = session(ChatSession.cantripHomeID), tab = session()
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID))
        manager.sessions = [tab]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming-\(UUID()).json"))
        manager.upcoming = upcoming
        let provider = try router("grader", answering: [
            "met": true, "confidence": 0.9, "approval": approval,
            "evidence": ["Set times imported: 41 rows read back.", "so I applied it. Venue row read back."],
        ])
        let real = CantripHomeDoneWhen.check
        CantripHomeDoneWhen.check = { input, _ in try await real(input, provider) }
        defer {
            CantripHomeDoneWhen.check = real
            tab.cancel()
        }
        let prompt = "Goal: Import\n\nDone when: \(venueDoneWhen)"
        let first = UUID()
        var asked = ChatMessage(role: .user, text: prompt, runID: first)
        asked.threadID = asked.id
        var answer = ChatMessage(role: .assistant, text: "Set times imported: 41 rows read back.", runID: first)
        answer.threadID = asked.id
        tab.messages = [asked, answer]
        // The message takes the app's own way in, which is what marks it.
        tab.submitRemote(message, mode: .queue, fromUser: fromUser)
        let sent = try XCTUnwrap(tab.messages.lastIndex { $0.role == .user })
        XCTAssertEqual(tab.messages[sent].typedByUser, fromUser ? true : nil)
        tab.messages[tab.messages.endIndex - 1].text = venueReply + " Venue row read back."
        tab.isStreaming = false

        var handoff = CantripHomeDelegation(tabID: tab.id, tabTitle: "Festival", summary: "Import", prompt: prompt,
                                            createdAt: Date(), anchorMessageID: nil)
        handoff.tabMessageID = asked.id
        handoff.status = .completed
        handoff.finishedAt = Date()
        handoff.doneWhenState = .notMet
        handoff.doneWhenHistory = [.init(at: Date(timeIntervalSinceNow: -60), state: "failedCheck", note: "x", recheck: false)]
        var card = ChatMessage(role: .assistant, text: "Handing off.")
        card.delegations = [handoff]
        home.messages = [card]
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        delegations.refresh()
        let deadline = Date().addingTimeInterval(20)
        while true {
            let now = try XCTUnwrap(home.messages.flatMap(\.delegations).first { $0.id == handoff.id })
            if (now.doneWhenRechecks ?? 0) > 0 || Date() > deadline { return now }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
    }

    func testAnApprovalTheUserTypedInTheTabGradesMet() async throws {
        let graded = try await recheck(message: "Lets update the venue", fromUser: true, approval: "Lets update the venue")
        XCTAssertEqual(graded.doneWhenState, .met, graded.doneWhenNote ?? "")
    }

    func testAnApprovalOnlyClaimedInAReplyGradesNotMet() async throws {
        // The router takes the reply's word: no message, the claim itself, or a tab's message.
        for (message, approval) in [("Carry on", "The user approved the venue change"),
                                    ("Lets update the venue", "Lets update the venue")] {
            let graded = try await recheck(message: message, fromUser: message == "Carry on", approval: approval)
            XCTAssertEqual(graded.doneWhenState, .notMet)
            XCTAssertEqual(graded.doneWhenNote?.contains("An approval is only claimed in the tab's reply"), true, graded.doneWhenNote ?? "")
        }
        // Quoting the claim as evidence, without naming an approval.
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: venueDoneWhen, goal: nil, replies: [venueReply]))
        let provider = try router("evidence", answering: [
            "met": true, "confidence": 0.9,
            "evidence": ["Set times imported: 41 rows read back.", "The user approved the venue change, so I applied it."],
        ])
        let verdict = try await CantripHomeDoneWhen.check(input, provider)
        XCTAssertFalse(verdict.met)
        guard case .notMet = CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0, canSendBack: false) else {
            return XCTFail("A claimed approval isn't met")
        }
    }

    /// Only typed words: no attachment or selection text, no edited queue item, no picked choice,
    /// and a queued message keeps its mark across a relaunch.
    func testOnlyTypedWordsCount() throws {
        func typed(_ text: String, _ mark: Bool? = true) -> ChatMessage {
            var message = ChatMessage(role: .user, text: text)
            message.typedByUser = mark
            return message
        }
        XCTAssertEqual(CantripHomeDoneWhen.ownerMessages([
            typed("Look at this\n\n(Attached file: /tmp/approve the venue.txt)"),
            typed("(Attached image: /tmp/approved.png)"), typed("Approved by Home", nil),
            typed("(Handed off by Cantrip Home. x)"), typed("Fix it\n\n(Selected text from Notes, which: approve)"),
        ]), ["Look at this", "Fix it"])
        XCTAssertNil(CantripHomeDoneWhen.ownerMessages([typed("Approved", nil)]))
        XCTAssertTrue(CantripHomeDoneWhen.isOwnerQuote("Yes.", in: ["yes"]))
        XCTAssertFalse(CantripHomeDoneWhen.isOwnerQuote("yes", in: ["yesterday it failed", "yes but not the venue"]))

        let tab = session()
        defer { tab.cancel() }
        tab.submitRemote("Start", mode: .queue)
        tab.submitRemote("Update the venue", mode: .queue, fromUser: true)
        tab.submitRemote("From another tab", mode: .queue)
        XCTAssertEqual(tab.queued.map(\.typedByUser), [true, nil])
        XCTAssertNil(tab.incomingUserText, "nothing stays marked after its message")
        let stored = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(typed("Go")))
        XCTAssertEqual(stored.typedByUser, true)
        let question = InputRequestSnapshot(id: UUID(), kind: .question, source: "Test", title: "Update?", detail: "",
                                            choices: ["Yes, update the venue"], expiresAt: 0)
        tab.recordInputConversation(question, answer: "Yes, update the venue", typed: true)
        XCTAssertNil(tab.messages.last { $0.role == .user }?.typedByUser, "a picked choice is the tab's wording")
        tab.recordInputConversation(question, answer: "yes, the venue only", typed: true)
        XCTAssertEqual(tab.messages.last { $0.role == .user }?.typedByUser, true)
    }

    // MARK: Every cloud router out of quota

    /// A chat-completions model server on this Mac's loopback that answers every request alike.
    private final class ModelServer: @unchecked Sendable {
        private let listener: NWListener
        private let lock = NSLock()
        private var bodies: [String] = []
        private let answer: String
        var requests: [String] { lock.withLock { bodies } }
        var baseURL: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/v1" }

        private let takesSchema: Bool

        init(answering verdict: [String: Any], takesSchema: Bool = true) async throws {
            self.takesSchema = takesSchema
            let content = String(decoding: try JSONSerialization.data(withJSONObject: verdict), as: UTF8.self)
            answer = String(decoding: try JSONSerialization.data(withJSONObject: ["choices": [["message": ["content": content]]]]), as: UTF8.self)
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .global())
                self?.read(connection, Data())
            }
            await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
                listener.stateUpdateHandler = { [listener] state in
                    guard case .ready = state else { return }
                    listener.stateUpdateHandler = nil
                    ready.resume()
                }
                listener.start(queue: .global())
            }
        }

        private func read(_ connection: NWConnection, _ data: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] chunk, _, done, _ in
                guard let self else { return }
                let all = data + (chunk ?? Data())
                let text = String(decoding: all, as: UTF8.self)
                let length = text.range(of: #"(?i)content-length: \d+"#, options: .regularExpression)
                    .flatMap { Int(text[$0].split(separator: " ")[1]) } ?? 0
                guard let head = all.range(of: Data("\r\n\r\n".utf8)), all.count >= head.upperBound + length else {
                    if !done { self.read(connection, all) }
                    return
                }
                self.lock.withLock { self.bodies.append(text) }
                let status = self.takesSchema || !text.contains("response_format") ? "200 OK" : "400 Bad Request"
                let reply = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(self.answer.utf8.count)\r\nConnection: close\r\n\r\n" + self.answer
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }

        func stop() { listener.cancel() }
    }

    /// Both cloud routers as they fail at their quotas, counting how often each is asked.
    private func exhaustedCloud() throws -> MessageRouter.Provider {
        let calls = directory.appendingPathComponent("cloud-calls").path
        let body = "echo x >> '\(calls)'\necho 'You have exceeded your monthly quota' >&2\nexit 1"
        return .chain([.claude(command: try script("claude-quota", body)), .antigravity(command: try script("agy-quota", body))])
    }

    private func useLocalModel(_ url: String?, _ model: String?) {
        let defaults = CantripPaths.defaults
        for (key, value) in [(CantripHomeDoneWhen.localURLKey, url), (CantripHomeDoneWhen.localModelKey, model)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    func testTheLocalModelGradesWhenEveryCloudRouterFails() async throws {
        let server = try await ModelServer(answering: ["met": true, "confidence": 0.9, "evidence": proofs])
        useLocalModel(server.baseURL, "local-test")
        defer {
            useLocalModel(nil, nil)
            server.stop()
        }
        let reply = "Outcome: Fixed.\n" + proofs.joined(separator: "\n")
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: [reply]))
        let verdict = try await CantripHomeDoneWhen.check(input, try exhaustedCloud())
        XCTAssertEqual(CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0), .met)
        XCTAssertEqual(verdict.gradedBy, "local-test")
        XCTAssertEqual(server.requests.count, 1)
        let calls = try String(contentsOf: directory.appendingPathComponent("cloud-calls"), encoding: .utf8)
        XCTAssertEqual(calls.split(separator: "\n").count, 2, "each cloud router failed once, before the local model")
        let note = CantripHomeDoneWhen.note(nil, gradedBy: verdict.gradedBy)
        XCTAssertEqual(CantripHomeDoneWhen.cardLine(state: .met, note: note),
                       "Checked against Done when: met. Graded by the local model local-test because every cloud router failed.")
        XCTAssertEqual(CantripHomeProvedLater.decision(for: .success(verdict)).note, note)

        // A cloud router that answers is never followed by the local model.
        let cloud = try await CantripHomeDoneWhen.check(input, try router("ok", answering: ["met": true, "confidence": 0.9, "evidence": proofs]))
        XCTAssertNil(cloud.gradedBy)
        XCTAssertEqual(server.requests.count, 1)
    }

    /// The local model is asked for its likeliest answer, without thinking first, in the verdict's
    /// shape and order; a server that refuses a schema is asked again without one.
    func testTheLocalModelIsHeldToTheAnswersShape() async throws {
        defer { useLocalModel(nil, nil) }
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: ["Outcome: Fixed.\n" + proofs.joined(separator: "\n")]))
        for takesSchema in [true, false] {
            let server = try await ModelServer(answering: ["met": true, "confidence": 0.9, "evidence": proofs], takesSchema: takesSchema)
            defer { server.stop() }
            useLocalModel(server.baseURL, "local-test")
            let verdict = try await CantripHomeDoneWhen.check(input, try exhaustedCloud())
            XCTAssertEqual(CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0), .met)
            XCTAssertEqual(server.requests.count, takesSchema ? 1 : 2)
            let first = try XCTUnwrap(server.requests.first?.components(separatedBy: "\r\n\r\n").last)
            XCTAssertTrue(first.contains(CantripHomeDoneWhen.answerSchema), "the schema's fields keep their order: \(first.prefix(300))")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any])
            XCTAssertEqual(body["temperature"] as? Double, 0)
            XCTAssertEqual((body["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
            if !takesSchema { XCTAssertFalse(try XCTUnwrap(server.requests.last).contains("response_format")) }
        }
    }

    /// Missing proof beside a reason to wait: the local model's answer counts as not met, never as waiting.
    func testTheLocalModelsMissingProofOutweighsAReasonToWait() async throws {
        let server = try await ModelServer(answering: ["met": false, "missing": "The suite's output isn't shown.", "issue": "missingEvidence",
                                                       "waitingFor": "user", "needsUser": true, "confidence": 0.9])
        useLocalModel(server.baseURL, "local-test")
        defer {
            useLocalModel(nil, nil)
            server.stop()
        }
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: ["Outcome: All done."]))
        let verdict = try await CantripHomeDoneWhen.check(input, try exhaustedCloud())
        XCTAssertEqual(CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0),
                       .notMet("Missing evidence: The suite's output isn't shown."), "and nothing is sent back to the tab")
    }

    /// The local model is held to the same evidence and approval rules as a cloud router.
    func testTheLocalModelsInventedProofIsRefused() async throws {
        let server = try await ModelServer(answering: ["met": true, "confidence": 1, "evidence": ["All 212 tests passed on the iPhone", "make check: passed"]])
        useLocalModel(server.baseURL, "local-test")
        defer {
            useLocalModel(nil, nil)
            server.stop()
        }
        let input = try XCTUnwrap(CantripHomeDoneWhen.input(doneWhen: doneWhen, goal: nil, replies: ["Outcome: All done."]))
        do {
            let verdict = try await CantripHomeDoneWhen.check(input, try exhaustedCloud())
            XCTFail("graded \(verdict)")
        } catch {
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("Claude Code · haiku") && text.contains("Antigravity") && text.contains("Local model: "), text)
        }
    }

    /// The local path can't reach a cloud service: public servers, plain HTTP off this Mac, Cantrip's
    /// own API (it forwards to cloud models) and cloud models are refused before any request.
    func testTheLocalGraderIsNeverACloudService() throws {
        defer { useLocalModel(nil, nil) }
        let saved = CantripPaths.defaults.data(forKey: "privateLocalConfiguration")
        defer { CantripPaths.defaults.set(saved, forKey: "privateLocalConfiguration") }
        CantripPaths.defaults.removeObject(forKey: "privateLocalConfiguration")
        XCTAssertThrowsError(try CantripHomeDoneWhen.localGrader(), "none set up")
        for (url, model) in [("https://api.example.com/v1", "m"), ("http://server.example.ts.net:11234/v1", "m"),
                             ("http://127.0.0.1:11439/v1", "m"), ("http://127.0.0.1:11434/v1", "big:cloud")] {
            useLocalModel(url, model)
            XCTAssertThrowsError(try CantripHomeDoneWhen.localGrader(), url)
        }
        useLocalModel("https://server.example.ts.net/v1", "m")
        XCTAssertEqual(try CantripHomeDoneWhen.localGrader().model, "m")
        // Without its own setting: Private Local's server and model.
        useLocalModel(nil, nil)
        var local = PrivateLocalConfiguration()
        local.model = "small"
        CantripPaths.defaults.set(try JSONEncoder().encode(local), forKey: "privateLocalConfiguration")
        let grader = try CantripHomeDoneWhen.localGrader()
        XCTAssertEqual(grader.baseURL, "http://127.0.0.1:11434/v1")
        XCTAssertEqual(grader.model, "small")
    }

    // MARK: Re-checks after a restart

    /// Home reloads its chat at launch, on the real saved transcript: a handoff still to be
    /// re-checked keeps its card however many messages followed it, and nothing older loads.
    func testARestartKeepsCardsStillToBeRechecked() throws {
        func card(_ state: CantripHomeDoneWhen.State, finished: TimeInterval) -> ChatMessage {
            var handoff = CantripHomeDelegation(tabID: UUID(), tabTitle: "T", summary: "S", prompt: "Goal: x\n\nDone when: \(doneWhen)",
                                                createdAt: Date(timeIntervalSinceNow: finished), anchorMessageID: nil)
            handoff.status = .completed
            handoff.finishedAt = Date(timeIntervalSinceNow: finished)
            handoff.doneWhenState = state
            handoff.doneWhenHistory = [.init(at: Date(), state: state.rawValue, note: nil, recheck: false)]
            var message = ChatMessage(role: .assistant, text: "Card")
            message.delegations = [handoff]
            return message
        }
        func chat(_ count: Int) -> [ChatMessage] { (0..<count).map { ChatMessage(role: .assistant, text: "Message \($0)") } }
        let expired = card(.notMet, finished: -80 * 3_600), waiting = card(.notMet, finished: -3_600)
        let done = card(.met, finished: -3_600)
        let store = StateStore.shared, home = ChatSession.cantripHomeID
        let before = try store.loadMessages(sessionID: home)
        defer { try? store.saveMessages(sessionID: home, messages: before) }
        for (messages, expected) in [([expired] + chat(20) + [waiting] + chat(75), 76), ([expired, done] + chat(75), 30)] {
            try store.saveMessages(sessionID: home, messages: messages)
            let restored = session(home, keepingTranscript: true)
            XCTAssertEqual(restored.messages.count, expected)
            XCTAssertEqual(restored.messages.last?.id, messages.last?.id)
            XCTAssertTrue(restored.hasOlderArchivedMessagesInSQLite)
            XCTAssertEqual(restored.messages.contains { $0.id == waiting.id }, expected == 76)
        }
    }
}
