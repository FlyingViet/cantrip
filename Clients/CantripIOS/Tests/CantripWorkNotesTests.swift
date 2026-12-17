import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// Progress notes fold above a reply's answer, and reply text selects across paragraphs.
@MainActor
final class CantripWorkNotesTests: XCTestCase {
    private let sessionID = "00000000-0000-0000-0000-0000000000a7"

    private let notes = "Checking the build log first.\n\nFound the failing step; reading the test output."
    private let answer = """
    The build passed after one fix.

    - **Cause:** a stale cache in `DerivedData`.
    - **Fix:** the pruner now removes it.

    | Step | Time |
    |---|---:|
    | Build | 4 min |
    | Tests | 12 min |
    """

    // MARK: - Fold

    func testWorkFoldSplitsNotesFromTheAnswer() throws {
        let message = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(#"""
        {"id":"m1","role":"assistant","text":"x","thinking":"","activities":[],
         "work":{"noteBlocks":2,"notes":2,"steps":5,"hasAnswer":true}}
        """#.utf8))
        let work = try XCTUnwrap(message.work)
        XCTAssertEqual(work, CantripRemoteWork(noteBlocks: 2, notes: 2, steps: 5, hasAnswer: true))

        let text = notes + "\n\n" + answer
        let fold = try XCTUnwrap(CantripWorkFold.make(text: text, work: work, streaming: false))
        XCTAssertEqual(fold.notes, notes)
        XCTAssertEqual(fold.answer, answer)
        XCTAssertEqual(fold.summary, "2 notes · 5 steps")
        XCTAssertEqual(fold.latestNote, "Found the failing step; reading the test output.")
        XCTAssertEqual(CantripWorkFold.previewLine("### Heading\n- First **bullet**\n> Quoted note"),
                       "Heading First **bullet** Quoted note")
        XCTAssertFalse(fold.working)

        let agent = CantripRemoteSubagent(id: "a", agentID: "a", status: .completed)
        let split = fold.place([(block: 1, subagents: [agent]), (block: 4, subagents: [agent])])
        XCTAssertEqual(split.notes.map(\.block), [1], "A card placed within the notes stays with them")
        XCTAssertEqual(split.answer.map(\.block), [2], "Answer cards count blocks from the answer")

        let streaming = CantripRemoteWork(noteBlocks: 2, notes: 2, steps: 3, hasAnswer: false)
        XCTAssertEqual(CantripWorkFold.make(text: notes, work: streaming, streaming: true)?.working, true,
                       "While running, the notes fold behind Working")
        XCTAssertNil(CantripWorkFold.make(text: notes, work: streaming, streaming: false),
                     "A finished run with no answer after its notes shows them in full")
        XCTAssertNil(CantripWorkFold.make(text: text, work: nil, streaming: false), "Older Macs send no split")
    }

    func testStartStatusBeforeNextReplyDoesNotReopenFinishedTurn() async throws {
        let (_, vm) = try await transcript([
            ["id": "p1", "role": "user", "text": "Start", "thinking": "", "activities": []],
            ["id": "r1", "role": "assistant", "text": "Done", "thinking": "", "activities": [], "completedAt": 12]
        ], streaming: true)
        XCTAssertEqual(vm.turns.last?.streaming, false)
    }

    func testTrailingChildTabCardDoesNotStealStreamingOrUnfoldLongRunningWorkNotes() async throws {
        let childCard: [String: Any] = [
            "id": "child-card-1",
            "role": "assistant",
            "text": "Child tab “Shader prep”: Merged into main.",
            "thinking": "",
            "activities": [],
            "childResult": [
                "id": "22222222-2222-2222-2222-222222222222",
                "parentID": sessionID,
                "title": "Shader prep",
                "prompt": "Prepare shader cache",
                "parentTitle": "Long Task",
                "state": "merged",
                "statusLine": "Merged into main",
                "summary": "Merged cleanly.",
                "replies": [],
                "files": [],
                "added": 10,
                "removed": 2,
                "conflictFiles": [],
                "cleanFileCount": 1,
                "actions": [],
                "createdAt": 1_790_000_000.0,
                "updatedAt": 1_790_000_060.0,
            ] as [String: Any],
        ]
        // Phase 1: agent is mid-tool-call (`hasAnswer: false`) while a merged child card sits below it.
        let runningReplyDuringTool: [String: Any] = [
            "id": "r-live",
            "role": "assistant",
            "text": notes,
            "thinking": "",
            "activities": [[
                "id": "a1", "title": "Running benchmark", "toolName": "bash", "state": "running",
            ]],
            "work": ["noteBlocks": 2, "notes": 2, "steps": 42, "hasAnswer": false],
        ]
        let phase1Messages: [[String: Any]] = [
            ["id": "p1", "role": "user", "text": "Run the long benchmark", "thinking": "", "activities": []],
            runningReplyDuringTool,
            childCard,
        ]
        let (model, vm) = try await transcript(phase1Messages, streaming: true)
        XCTAssertEqual(vm.turns.count, 3)
        XCTAssertTrue(vm.turns[1].streaming, "The active assistant reply must stay streaming even when child cards follow it")
        XCTAssertFalse(vm.turns[2].streaming, "A trailing child-tab card must never steal streaming from the live reply")
        let msg1 = try XCTUnwrap(vm.remoteMessage(for: vm.turns[1].id))
        let fold1 = try XCTUnwrap(CantripWorkFold.make(text: vm.turns[1].text, work: msg1.work, streaming: vm.turns[1].streaming),
                                  "Work notes must remain stably folded during tool calls instead of exploding out of the dropdown")
        XCTAssertTrue(fold1.working)
        XCTAssertEqual(fold1.latestNote, "Found the failing step; reading the test output.")
        XCTAssertEqual(CantripMascotActivity.current(status: "Running…", transcript: model.selectedSession?.transcript ?? []), .working)

        // Phase 2: agent emits a note before the next tool (`hasAnswer: true`); fold stays stably mounted.
        var runningReplyWithNote = runningReplyDuringTool
        runningReplyWithNote["text"] = notes + "\n\nStarting pass 2 now."
        runningReplyWithNote["work"] = ["noteBlocks": 2, "notes": 2, "steps": 42, "hasAnswer": true]
        let (_, vm2) = try await transcript([phase1Messages[0], runningReplyWithNote, childCard], streaming: true)
        XCTAssertTrue(vm2.turns[1].streaming)
        let msg2 = try XCTUnwrap(vm2.remoteMessage(for: vm2.turns[1].id))
        let fold2 = try XCTUnwrap(CantripWorkFold.make(text: vm2.turns[1].text, work: msg2.work, streaming: vm2.turns[1].streaming))
        XCTAssertTrue(fold2.working)
    }

    /// Simulates a long-running multi-step streaming turn (120 KB+ notes, 80 reasoning steps,
    /// trailing child-tab cards) hosted in a real `ChatTranscriptScrollView` on iOS: verifies zero
    /// work-fold unmount/explosion across `hasAnswer` toggles, preserved scrolled-up position, and
    /// bounded per-tick layout latency.
    func testLongRunningTranscriptWithChildCardsStaysFoldedAnchoredAndFastOnSimulator() async throws {
        let baseParagraphs = (0..<240).map { i in
            "**Pass \(i):** Verified `shader_\(i)` frame timing (`16.2 ms` p50, zero `[slow-sync]` stalls) and checked memory headroom."
        }
        let baseNotes = baseParagraphs.joined(separator: "\n\n")
        let reasoningSteps = (1...80).map { n -> [String: Any] in
            ["title": "Inspecting **pass \(n)** in `renderer_\(n).metal`", "text": "", "number": n]
        }
        let childCards: [[String: Any]] = (1...3).map { n in
            let childResult: [String: Any] = [
                "id": "22222222-2222-2222-2222-22222222220\(n)",
                "parentID": sessionID,
                "title": "Child work \(n)",
                "prompt": "Run parallel optimization \(n)",
                "parentTitle": "Long Task",
                "state": n == 1 ? "finished" : "merged",
                "statusLine": n == 1 ? "Waiting to merge" : "Merged into main",
                "summary": "Completed `opt_\(n)` cleanly with **all tests passing**.",
                "replies": [] as [String],
                "files": [] as [[String: Any]],
                "added": 40 * n,
                "removed": 5,
                "conflictFiles": [] as [String],
                "cleanFileCount": 2,
                "actions": [] as [String],
                "createdAt": 1_790_000_000.0,
                "updatedAt": 1_790_000_060.0 + Double(n),
            ]
            return [
                "id": "child-card-\(n)",
                "role": "assistant",
                "text": "Child tab \(n): Merged into main.",
                "thinking": "",
                "activities": [] as [[String: Any]],
                "childResult": childResult,
            ]
        }

        func payload(noteCount: Int, hasAnswer: Bool, extraNote: String?, reasoningCount: Int) -> [[String: Any]] {
            let text = extraNote.map { baseNotes + "\n\n" + $0 } ?? baseNotes
            let steps = reasoningSteps + (81..<(81 + reasoningCount)).map { n -> [String: Any] in
                ["title": "Streaming step \(n) with **bold** and `token_\(n)`", "text": "", "number": n]
            }
            let reply: [String: Any] = [
                "id": "r-long",
                "role": "assistant",
                "text": text,
                "thinking": "",
                "reasoning": steps,
                "reasoningBytes": 64_000,
                "activities": [[
                    "id": "a1", "title": "Running long task", "toolName": "bash", "state": "running",
                ]],
                "work": [
                    "noteBlocks": noteCount,
                    "notes": noteCount,
                    "steps": 1_500 + reasoningCount,
                    "hasAnswer": hasAnswer,
                ],
            ]
            return [
                ["id": "p0", "role": "user", "text": String(repeating: "Earlier context line.\n", count: 25), "thinking": "", "activities": []],
                ["id": "a0", "role": "assistant", "text": String(repeating: "Earlier detailed analysis paragraph.\n\n", count: 16), "thinking": "", "activities": []],
                ["id": "p1", "role": "user", "text": "Optimize live 3D throughput.", "thinking": "", "activities": []],
                reply,
            ] + childCards
        }

        var currentMessages = payload(noteCount: baseParagraphs.count, hasAnswer: false, extraNote: nil, reasoningCount: 0)
        let model = try StartFreshFixture.model(for: self)
        let detailData: () throws -> Data = {
            let session: [String: Any] = [
                "id": self.sessionID, "title": "Long Task", "workdir": "/tmp", "isStreaming": true,
                "canResume": false, "councilMode": false, "queuedCount": 0, "messages": currentMessages,
            ]
            return try JSONSerialization.data(withJSONObject: ["session": session])
        }
        let listData: () throws -> Data = {
            let summary: [String: Any] = [
                "id": self.sessionID, "title": "Long Task", "workdir": "/tmp", "isStreaming": true,
                "canResume": false, "councilMode": false, "queuedCount": 0,
            ]
            return try JSONSerialization.data(withJSONObject: ["sessions": [summary]])
        }
        StartFreshRequestProtocol.handler = { request in
            (200, request.url?.path == "/api/v1/sessions" ? try listData() : try detailData())
        }
        await model.selectSession(sessionID)
        let vm = try StartFreshFixture.chat(model, for: self)
        XCTAssertTrue(vm.turns[3].streaming)

        let window = try await hosted(AnchoredWorkNotesTranscript(remote: model, vm: vm), width: 393, height: 640)
        defer { window.isHidden = true }

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let s = view as? UIScrollView, !(view is UITextView) { return s }
            return view.subviews.lazy.compactMap(findScrollView(in:)).first
        }
        let scroll = try XCTUnwrap(findScrollView(in: window))
        // Scroll up to read earlier messages (away from bottom).
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        try await Task.sleep(for: .milliseconds(100))
        scroll.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        try await Task.sleep(for: .milliseconds(250))
        let anchorOffset = scroll.contentOffset.y
        let initialContentHeight = scroll.contentSize.height
        XCTAssertLessThan(initialContentHeight, 4_000,
                          "120 KB of progress notes must stay folded, not exploded into the transcript")

        // Drive 4 alternating streaming ticks (`hasAnswer: true` / `false`) while scrolled up.
        for tick in 1...4 {
            let hasAnswer = tick % 2 == 1
            currentMessages = payload(
                noteCount: baseParagraphs.count,
                hasAnswer: hasAnswer,
                extraNote: hasAnswer ? "Streaming progress update #\(tick) with `code` and **unclosed" : nil,
                reasoningCount: tick
            )
            let updatedSession = try JSONDecoder().decode(CantripSessionResponse.self, from: try detailData()).session
            let started = CFAbsoluteTimeGetCurrent()
            model.apply(updatedSession)
            vm.syncRemoteTranscript()
            window.rootViewController?.view.layoutIfNeeded()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1_000
            XCTAssertLessThan(elapsedMs, 250, "Streaming tick \(tick) must not stall the main thread (took \(elapsedMs) ms)")
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(vm.turns[3].streaming, "Active reply must remain streaming on tick \(tick)")
            XCTAssertLessThan(scroll.contentSize.height, 4_500,
                              "Work notes must never explode out of the fold on tick \(tick) (height=\(scroll.contentSize.height))")
            XCTAssertEqual(scroll.contentOffset.y, anchorOffset, accuracy: 4,
                           "Scrolled-up reading position must stay put across streaming tick \(tick)")
        }
    }

    // MARK: - Rendering

    private func transcript(_ messages: [[String: Any]], streaming: Bool = false) async throws
        -> (CantripRemoteModel, ChatViewModel) {
        let model = try StartFreshFixture.model(for: self)
        var session: [String: Any] = [
            "id": sessionID, "title": "Studio Builds", "workdir": "/tmp", "isStreaming": streaming,
            "canResume": false, "councilMode": false, "queuedCount": 0, "messages": messages,
        ]
        let detail = try JSONSerialization.data(withJSONObject: ["session": session])
        session.removeValue(forKey: "messages")
        let list = try JSONSerialization.data(withJSONObject: ["sessions": [session]])
        StartFreshRequestProtocol.handler = { request in
            (200, request.url?.path == "/api/v1/sessions" ? list : detail)
        }
        await model.selectSession(sessionID)
        XCTAssertEqual(model.selectedSession?.id, sessionID, model.errorMessage ?? "Tab not selected")
        return (model, try StartFreshFixture.chat(model, for: self))
    }

    private func messages(work: Bool, streaming: Bool = false) -> [[String: Any]] {
        var reply: [String: Any] = [
            "id": "r1", "role": "assistant", "thinking": "", "activities": [],
            "text": streaming ? notes : notes + "\n\n" + answer,
        ]
        if work {
            reply["work"] = ["noteBlocks": 2, "notes": 2, "steps": streaming ? 3 : 5, "hasAnswer": !streaming]
        }
        return [["id": "p1", "role": "user", "text": "Why did the build fail?", "thinking": "", "activities": []], reply]
    }

    private func hosted(_ view: some View, width: CGFloat = 393, height: CGFloat = 760,
                        style: UIUserInterfaceStyle = .light) async throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: view)
        controller.overrideUserInterfaceStyle = style
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: width, height: height))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(500))
        controller.view.layoutIfNeeded()
        return window
    }

    private func textViews(in view: UIView) -> [UITextView] {
        (view as? UITextView).map { [$0] } ?? view.subviews.flatMap(textViews(in:))
    }

    func testAnswerIsOneSelectableTextAndNotesFold() async throws {
        let (model, vm) = try await transcript(messages(work: true))
        let window = try await hosted(WorkNotesTranscript(remote: model, vm: vm))
        defer { window.isHidden = true }
        let views = textViews(in: window)
        let texts = views.map { $0.attributedText.string }
        XCTAssertFalse(texts.contains { $0.contains("Checking the build log") }, "Notes stay folded: \(texts)")
        let reply = try XCTUnwrap(views.first { $0.attributedText.string.hasPrefix("The build passed") }, "\(texts)")
        XCTAssertTrue(reply.isSelectable && !reply.isEditable)
        XCTAssertTrue(reply.attributedText.string.contains("the pruner now removes it"), "Paragraphs and the list share one view")
        XCTAssertFalse(reply.attributedText.string.contains("12 min"), "The table is a grid of its own")
        XCTAssertGreaterThan(reply.bounds.height, 60)
        let tests = try XCTUnwrap(views.first { $0.attributedText.string == "Tests" }, "\(texts)")
        let time = try XCTUnwrap(views.first { $0.attributedText.string == "12 min" }, "\(texts)")
        XCTAssertTrue(tests.isSelectable && time.isSelectable)
        XCTAssertEqual(tests.convert(tests.bounds, to: window).midY, time.convert(time.bounds, to: window).midY, accuracy: 0.5,
                       "A row's cells line up")

        // A selection across paragraphs and list items copies as plain lines.
        reply.selectedRange = NSRange(location: 0, length: (reply.attributedText.string as NSString).range(of: "pruner").location)
        reply.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string,
                       "The build passed after one fix.\n•\tCause: a stale cache in DerivedData.\n•\tFix: the ")
    }

    /// Renders replies for review. Set TEST_RUNNER_WORK_NOTES_ARTIFACT_DIR (pass
    /// TEST_RUNNER_TEST_RUNNER_… to xcodebuild).
    func testWorkNotesScreenshots() async throws {
        let directory = ProcessInfo.processInfo.environment["TEST_RUNNER_WORK_NOTES_ARTIFACT_DIR"]
        guard let directory, !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_WORK_NOTES_ARTIFACT_DIR to render the replies.")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        func capture(_ view: some View, _ name: String, style: UIUserInterfaceStyle, width: CGFloat = 393,
                     height: CGFloat = 760, size: DynamicTypeSize = .large,
                     select: ((UITextView) -> Void)? = nil) async throws {
            let window = try await hosted(view.dynamicTypeSize(size), width: width, height: height, style: style)
            defer { window.isHidden = true }
            if let select, let reply = textViews(in: window).first(where: { $0.attributedText.string.hasPrefix("The build") }) {
                reply.becomeFirstResponder()
                select(reply)
                try await Task.sleep(for: .milliseconds(300))
            }
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let data = try XCTUnwrap(image.pngData())
            try data.write(to: output.appendingPathComponent("ios-\(name).png"))
        }
        let (folded, foldedVM) = try await transcript(messages(work: true))
        let (expanded, expandedVM) = try await transcript(messages(work: true))
        let (running, runningVM) = try await transcript(messages(work: true, streaming: true), streaming: true)
        let (older, olderVM) = try await transcript(messages(work: false))
        for (name, style) in [("light", UIUserInterfaceStyle.light), ("dark", .dark)] {
            try await capture(WorkNotesTranscript(remote: folded, vm: foldedVM), "folded-\(name)", style: style)
            try await capture(WorkNotesTranscript(remote: expanded, vm: expandedVM, expanded: true), "expanded-\(name)", style: style)
            try await capture(WorkNotesTranscript(remote: running, vm: runningVM), "working-\(name)", style: style)
        }
        try await capture(WorkNotesTranscript(remote: older, vm: olderVM), "no-split-light", style: .light)
        try await capture(WorkNotesTranscript(remote: folded, vm: foldedVM), "selection-light", style: .light) { reply in
            reply.selectedRange = NSRange(location: 0, length: (reply.attributedText.string as NSString).range(of: "pruner").location)
        }
        try await capture(WorkNotesTranscript(remote: folded, vm: foldedVM), "folded-ax-dark", style: .dark,
                          width: 320, height: 1300, size: .accessibility3)
    }
}

private struct WorkNotesTranscript: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var vm: ChatViewModel
    var expanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(vm.turns) { turn in
                    TurnView(turn: turn, remote: remote, cantripSessionID: remote.selectedSessionID,
                             remoteMessage: vm.remoteMessage(for: turn.id))
                }
            }
            .padding()
        }
        .environment(\.cantripWorkNotesExpanded, expanded)
        .background(Color(.systemBackground))
    }
}

private struct AnchoredWorkNotesTranscript: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var vm: ChatViewModel

    var body: some View {
        ChatTranscriptScrollView {
            ForEach(vm.turns) { turn in
                TurnView(
                    turn: turn,
                    remote: remote,
                    cantripSessionID: remote.selectedSessionID,
                    remoteMessage: vm.remoteMessage(for: turn.id)
                )
                .equatable()
                .id(turn.id)
            }
        }
        .background(Color(.systemBackground))
    }
}
