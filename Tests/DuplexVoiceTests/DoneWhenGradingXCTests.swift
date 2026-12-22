import Foundation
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

    // MARK: The user's own approval

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {}
        func cancel() {}
        func reset() {}
    }

    private func session(_ id: UUID = UUID()) -> ChatSession {
        let backend = TabBackend()
        let made = ChatSession(id: id, copilotBackend: backend,
                               backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
        made.messages = []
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
}
