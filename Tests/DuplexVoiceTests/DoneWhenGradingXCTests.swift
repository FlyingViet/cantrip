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
}
