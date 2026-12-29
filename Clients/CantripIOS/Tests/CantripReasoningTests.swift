import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class CantripReasoningTests: XCTestCase {
    func testRemoteMessageDecodesReasoningSteps() throws {
        let message = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(#"""
        {"id":"m1","role":"assistant","text":"Done","thinking":"Look.\n\nCheck.","activities":[],
         "reasoning":[{"title":"Look for the parser","text":"It is in Backends/.","number":1},{"title":"Check"},{}],
         "subagents":[{"id":"call_1","agentID":"agent-1","status":"running",
           "reasoning":[{"title":"Exploring local repository options","text":"I'm considering rg.","number":9}]}]}
        """#.utf8))

        XCTAssertEqual(message.reasoning, [
            CantripRemoteReasoningStep(title: "Look for the parser", text: "It is in Backends/.", number: 1),
            CantripRemoteReasoningStep(title: "Check"),
            CantripRemoteReasoningStep(title: ""),
        ])
        XCTAssertEqual(CantripReasoningFormat.steps(for: message, thinking: message.thinking).map(\.title),
                       ["Look for the parser", "Check"], "empty steps are dropped")
        XCTAssertEqual(message.subagents?.first?.reasoning, [
            CantripRemoteReasoningStep(title: "Exploring local repository options", text: "I'm considering rg.", number: 9)
        ])
    }

    func testOlderHostsShowTheirReasoningAsOneStep() throws {
        let message = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(#"""
        {"id":"m2","role":"assistant","text":"","thinking":"  All in one block. ","activities":[],
         "subagents":[{"id":"call_2","agentID":"agent-2"}]}
        """#.utf8))

        XCTAssertNil(message.reasoning)
        XCTAssertEqual(CantripReasoningFormat.steps(for: message, thinking: message.thinking), [
            CantripRemoteReasoningStep(title: "Reasoning", text: "All in one block.")
        ])
        XCTAssertEqual(CantripReasoningFormat.steps(for: nil, thinking: " \n"), [])
        XCTAssertEqual(message.subagents?.first?.reasoning, [])
    }

    func testInlineMarkdownKeepsValidFormattingOnPartialMidStreamTokensAndCaches() {
        let partial = "Checking **valid bold** and `code_span` before trailing **unclosed"
        let first = CantripReasoningFormat.markdown(partial)
        let second = CantripReasoningFormat.markdown(partial)
        XCTAssertEqual(first, second)
        let plain = String(first.characters)
        XCTAssertTrue(plain.contains("valid bold"), plain)
        XCTAssertFalse(plain.contains("**valid bold**"), "Valid bold span must stay formatted even with a partial trailing token: \(plain)")
        XCTAssertTrue(plain.contains("code_span"), plain)
        XCTAssertFalse(plain.contains("`code_span`"), "Valid code span must stay formatted: \(plain)")
    }

    func testMergedReasoningPreservesInlineAndLoadedDetailsAcrossSummaryTransition() {
        let inlineSteps = [
            CantripRemoteReasoningStep(title: "Inspect cache", text: "Checking `CantripRichText`.", number: 1),
            CantripRemoteReasoningStep(title: "Check child cards", text: "Child cards serialize as assistant.", number: 2),
        ]
        let summarizedTitles = [
            CantripRemoteReasoningStep(title: "Inspect cache", text: "", number: 1),
            CantripRemoteReasoningStep(title: "Check live status", text: "", number: 2),
            CantripRemoteReasoningStep(title: "Verify scroll", text: "", number: 3),
        ]
        let preserved = CantripReasoningFormat.merged(titles: summarizedTitles, loaded: inlineSteps)
        XCTAssertEqual(preserved[1].title, "Check live status")
        XCTAssertEqual(preserved.map(\.text), [
            "Checking `CantripRichText`.",
            "Child cards serialize as assistant.",
            "",
        ])
        let updatedInline = [
            CantripRemoteReasoningStep(title: "Inspect cache", text: "Updated inline text.", number: 1),
            CantripRemoteReasoningStep(title: "Check child cards", text: "", number: 2),
        ]
        let mergedNewer = CantripReasoningFormat.merged(titles: updatedInline, loaded: inlineSteps)
        XCTAssertEqual(mergedNewer[0].text, "Updated inline text.", "Newer inline text must not be overwritten by older loaded text")
        XCTAssertEqual(mergedNewer[1].text, "Child cards serialize as assistant.", "Title-only steps still inherit loaded text")
    }

    func testIncrementalCursorAndMergeDeltaHandlesStreamingAndLegacyHosts() {
        let existing = [
            CantripRemoteReasoningStep(title: "Step 1", text: "Completed step 1.", number: 1),
            CantripRemoteReasoningStep(title: "Step 2", text: "Completed step 2.", number: 2),
            CantripRemoteReasoningStep(title: "Step 3", text: "Partial step 3…", number: 3),
        ]
        // Cursor stops at step 2 so in-progress tail step 3 is always refreshed.
        let cursor = CantripReasoningFormat.incrementalCursor(for: existing)
        XCTAssertEqual(cursor, 2)

        // Incremental response updates step 3 and appends step 4.
        let delta = [
            CantripRemoteReasoningStep(title: "Step 3", text: "Completed step 3.", number: 3),
            CantripRemoteReasoningStep(title: "Step 4", text: "New step 4.", number: 4),
        ]
        let merged = CantripReasoningFormat.mergeDelta(
            existing: existing, delta: delta, afterStep: cursor, totalSteps: 4, incremental: true
        )
        XCTAssertEqual(merged.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(merged[0].text, "Completed step 1.")
        XCTAssertEqual(merged[2].text, "Completed step 3.")
        XCTAssertEqual(merged[3].text, "New step 4.")

        // Older host ignores ?afterStep= and returns full steps without `incremental: true`.
        let legacyFull = [
            CantripRemoteReasoningStep(title: "Step 1", text: "Completed step 1.", number: 1),
            CantripRemoteReasoningStep(title: "Step 2", text: "Completed step 2.", number: 2),
            CantripRemoteReasoningStep(title: "Step 3", text: "Finalized step 3.", number: 3),
        ]
        let mergedLegacy = CantripReasoningFormat.mergeDelta(
            existing: existing, delta: legacyFull, afterStep: cursor, totalSteps: nil, incremental: false
        )
        XCTAssertEqual(mergedLegacy, legacyFull)
    }

    func testRefreshCoalescerDoesNotCancelInFlightFetchAndCoalescesBurstUpdates() async {
        let coalescer = CantripReasoningRefreshCoalescer()
        var startedCount = 0
        var cancelledCount = 0
        var firstFetchGate: CheckedContinuation<Void, Never>?

        let runFetch: @MainActor () async -> Bool = {
            startedCount += 1
            let callIndex = startedCount
            if callIndex == 1 {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    firstFetchGate = cont
                }
            }
            if Task.isCancelled {
                cancelledCount += 1
                return false
            }
            return true
        }

        // Start fetch #1
        coalescer.schedule(messageID: "msg-1", revision: "rev-1", force: true, run: runFetch)
        await Task.yield()
        XCTAssertEqual(startedCount, 1)

        // Burst 5 live reasoningBytes poll ticks while fetch #1 is still in flight — MUST NOT cancel #1!
        for tick in 2...6 {
            coalescer.schedule(messageID: "msg-1", revision: "rev-\(tick)", force: true, run: runFetch)
        }
        await Task.yield()
        XCTAssertEqual(startedCount, 1, "In-flight fetch must never be cancelled or duplicated during live poll bursts")

        // Let fetch #1 finish; coalescer should run exactly ONE follow-up fetch covering rev-2..rev-6.
        firstFetchGate?.resume()
        for _ in 0..<20 where startedCount < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(startedCount, 2, "Burst of 5 updates during in-flight fetch must coalesce into exactly 1 follow-up fetch")
        XCTAssertEqual(cancelledCount, 0, "Zero in-flight fetches should be cancelled by live revision ticks")
    }

    func testPrepareRenderedStepsPreWarmsMarkdownCacheOffMainThread() async {
        let uniqueBody = "Inspecting **\(UUID().uuidString)** and `IsolatedWorkPool` off main thread."
        XCTAssertNil(CantripReasoningFormat.cachedMarkdown(uniqueBody), "Uncached text must return nil without synchronous parsing")
        let steps = [
            CantripRemoteReasoningStep(title: "Checking `MCPRelay`", text: uniqueBody, number: 1),
        ]
        let rendered = await CantripReasoningFormat.prepareRenderedSteps(steps)
        XCTAssertEqual(rendered.count, 1)
        XCTAssertEqual(rendered[0].number, 1)
        XCTAssertTrue(rendered[0].showHeading)
        XCTAssertNotNil(CantripReasoningFormat.cachedMarkdown(uniqueBody), "Background pre-render must warm markdownCache")
        XCTAssertFalse(String(rendered[0].body.characters).contains("`IsolatedWorkPool`"))
    }

    func testInlineFullDetailReasoningAndDiffBlockPreserveChronologicalTimelineAndSpeedOptimizations() async throws {
        // 1. Unified diff rendering highlights +, -, and @@ lines cleanly while keeping exact content.
        let diff = """
        diff --git a/Foo.swift b/Foo.swift
        @@ -10,2 +10,3 @@
        -let oldValue = 1
        +let newValue = 2
        +let extra = 3
        """
        let highlighted = CantripDiffCodeBlockView.attributedDiff(diff, dark: true)
        XCTAssertEqual(String(highlighted.characters), diff)

        // 2. CantripReasoningStepList defaults to expandAllDetails == true so full step details
        // render directly without per-step tapping.
        let steps = [
            CantripRemoteReasoningStep(title: "Inspect timeline", text: "Chronological reasoning detail.", number: 1),
            CantripRemoteReasoningStep(title: "Verify diff", text: "Checked command output.", number: 2),
        ]
        let list = CantripReasoningStepList(steps: steps, streaming: false)
        XCTAssertTrue(list.expandAllDetails, "Reasoning steps should expand full details by default")

        // 3. CantripInlineTurnReasoningDisclosure renders expanded full-detail reasoning + tool steps
        // chronologically inline without requiring an Inspector modal hop.
        let msg = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(#"""
        {
          "id": "m-inline-1",
          "role": "assistant",
          "text": "Done.",
          "thinking": "",
          "createdAt": 1765500000,
          "completedAt": 1765500018,
          "reasoning": [
            {"number": 1, "title": "Inspect build config", "text": "Checking `Package.swift` targets.", "timestamp": 1765500002},
            {"number": 2, "title": "Confirm tests pass", "text": "All unit tests succeeded cleanly.", "timestamp": 1765500015}
          ],
          "activities": [
            {
              "id": "act-1",
              "title": "Run swift test",
              "toolName": "bash",
              "state": "succeeded",
              "input": "swift test --filter CantripReasoningTests",
              "output": "Test Suite passed (9/9)",
              "startedAt": 1765500004,
              "finishedAt": 1765500012
            }
          ]
        }
        """#.utf8))
        let activity = CantripTurnActivityModel.make(
            message: msg,
            sessionID: "s-1",
            foldedConsultations: [],
            streaming: false,
            isLocalPrivate: false
        )
        XCTAssertEqual(activity.timeline.map(\.id), ["reasoning:1", "step:act-1", "reasoning:2"],
                       "Inline disclosure timeline must interleave reasoning and tool calls chronologically")

        #if os(iOS)
        let view = CantripInlineTurnReasoningDisclosure(
            message: msg,
            sessionID: "s-1",
            remote: CantripRemoteModel(),
            streaming: false,
            activityModel: activity,
            initiallyExpanded: true
        )
        let host = UIHostingController(rootView: view.frame(width: 393))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(150))
        host.view.layoutIfNeeded()
        XCTAssertGreaterThan(host.view.frame.height, 100)
        #endif
    }

    #if os(iOS)
    /// Steps and summaries that arrive while a turn runs change the closed row's title, never open it.
    func testLiveProgressNeverOpensTheClosedReasoningSection() async throws {
        func view(steps: Int, open: Bool = false) throws -> CantripInlineTurnReasoningDisclosure {
            let reasoning = (0..<steps).map { ["number": $0 + 1, "title": "Step \($0 + 1)", "text": "What this step found.",
                                               "timestamp": 10 + $0] as [String: Any] }
            let message = try JSONDecoder().decode(CantripRemoteMessage.self, from: JSONSerialization.data(withJSONObject: [
                "id": "progress", "role": "assistant", "text": "", "thinking": "", "activities": [String](), "createdAt": 1,
                "reasoning": reasoning] as [String: Any]))
            let activity = CantripTurnActivityModel.make(message: message, sessionID: "s", foldedConsultations: [], streaming: true,
                                                         isLocalPrivate: false)
            XCTAssertEqual(activity.timeline.last?.title, "Step \(steps)")
            return CantripInlineTurnReasoningDisclosure(message: message, sessionID: "s", remote: CantripRemoteModel(), streaming: true,
                                                        activityModel: activity, initiallyExpanded: open)
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        defer { window.isHidden = true }
        let size = CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)
        let host = UIHostingController(rootView: try view(steps: 1))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        let closed = host.sizeThatFits(in: size).height
        for steps in 2...6 {
            host.rootView = try view(steps: steps)
            host.view.layoutIfNeeded()
            await Task.yield()
            XCTAssertEqual(host.sizeThatFits(in: size).height, closed, accuracy: 1, "Opened by progress at step \(steps)")
        }
        let opened = UIHostingController(rootView: try view(steps: 6, open: true))
        XCTAssertGreaterThan(opened.sizeThatFits(in: size).height, closed + 100, "An open section is taller, so the check can tell")
    }
    #endif

    func testReasoningScreenshotsAtPhoneWidth() async throws {
        let artifactDirectory = ProcessInfo.processInfo.environment["TEST_RUNNER_REASONING_ARTIFACT_DIR"]
        guard let artifactDirectory, !artifactDirectory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_REASONING_ARTIFACT_DIR to write reasoning screenshots.")
        }
        let output = URL(fileURLWithPath: artifactDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let steps = [
            CantripRemoteReasoningStep(title: "Checking which indicators exist for subagents",
                                       text: "The Mac strip, the Progress pane and the Remote cards all read the same monitor data."),
            CantripRemoteReasoningStep(title: "Looking for a spawn notification", text: ""),
            CantripRemoteReasoningStep(title: "Exploring local repository options",
                                       text: "I'm considering `rg` for the parser, then reading the tests."),
        ]
        let running = CantripRemoteSubagent(
            id: "call_running", agentID: "agent-running", name: "find-parser", agentType: "explore",
            summary: "Find the parser", model: "gpt-5.4-mini", status: .running,
            startedAt: Date().timeIntervalSince1970 - 42, intent: "Searching Sources/", steps: 9,
            tokens: 8_400, canCancel: true, reasoning: [
                CantripRemoteReasoningStep(title: "Looking for a spawn notification", number: 11),
                CantripRemoteReasoningStep(title: "Exploring local repository options",
                                           text: "I'm considering `rg` for the parser.", number: 12),
            ]
        )

        for (name, style) in [("light", UIUserInterfaceStyle.light), ("dark", UIUserInterfaceStyle.dark)] {
            let controller = UIHostingController(rootView:
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        CantripReasoningSteps(steps: steps, streaming: true)
                        CantripReasoningSteps(steps: steps, streaming: false, initiallyExpanded: true)
                        CantripSubagentCard(remote: CantripRemoteModel(), sessionID: "s", subagent: running)
                        CantripReasoningStepList(steps: running.reasoning, streaming: true)
                    }
                    .padding()
                }
                .frame(width: 393)
                .background(Color(.systemBackground))
            )
            controller.overrideUserInterfaceStyle = style
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: CGSize(width: 393, height: 852))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(250))
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let url = output.appendingPathComponent("reasoning-steps-\(name).png")
            try XCTUnwrap(image.pngData()).write(to: url)
            let attachment = XCTAttachment(image: image)
            attachment.name = "reasoning-steps-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testCodeBlockPreviewChunksAndReasoningParagraphSplittingBoundOversizedPayloads() {
        // 1. Collapsed preview bounds both tall multi-thousand-line diffs and giant single-line JSON.
        let hugeDiff = (0..<2_400).map { i in
            i % 3 == 0 ? "+let line\(i) = \(i)" : (i % 3 == 1 ? "-let old\(i) = \(i)" : " context \(i)")
        }.joined(separator: "\n")
        let preview = CantripDiffCodeBlockView.collapsedPreview(of: hugeDiff)
        XCTAssertTrue(preview.truncated)
        XCTAssertLessThanOrEqual(preview.shownLines, CantripDiffCodeBlockView.collapsedPreviewMaxLines)
        XCTAssertLessThanOrEqual(preview.text.count, CantripDiffCodeBlockView.collapsedPreviewMaxChars + 48)

        let minified = String(repeating: "{\"k\":\"value_1234567890\"},", count: 1_000)
        let minifiedPreview = CantripDiffCodeBlockView.collapsedPreview(of: minified)
        XCTAssertTrue(minifiedPreview.truncated)
        XCTAssertLessThanOrEqual(minifiedPreview.text.count, CantripDiffCodeBlockView.maxVisualLineChars + 2)

        // 2. Virtualized displayChunks wrap giant single lines and chunk tall logs without dropping characters.
        let minifiedChunks = CantripDiffCodeBlockView.displayChunks(of: minified)
        XCTAssertFalse(minifiedChunks.isEmpty)
        let rejoinedMinified = minifiedChunks.joined(separator: "\n").replacingOccurrences(of: "\n", with: "")
        XCTAssertEqual(rejoinedMinified, minified)
        for chunk in minifiedChunks {
            for visualLine in chunk.split(separator: "\n", omittingEmptySubsequences: false) {
                XCTAssertLessThanOrEqual(visualLine.count, CantripDiffCodeBlockView.maxVisualLineChars)
            }
        }

        let diffChunks = CantripDiffCodeBlockView.displayChunks(of: hugeDiff)
        XCTAssertEqual(diffChunks.count, 80, "2,400 lines / 30 lines per chunk == 80 virtualized chunks")

        // 3. Linear attributedDiff preserves exact characters including headers, CRLF, and emoji.
        let trickyDiff = "diff --git a/A.swift b/A.swift\r\n--- a/A.swift\n+++ b/A.swift\n@@ -1,2 +1,3 @@\n-old 🚀\n+new ✨\n context"
        let highlighted = CantripDiffCodeBlockView.attributedDiff(trickyDiff, dark: false)
        XCTAssertEqual(String(highlighted.characters), trickyDiff)

        // 4. Oversized reasoning bodies split cleanly on paragraph boundaries; normal bodies stay unsplit.
        let normal = "Short reasoning body."
        XCTAssertEqual(CantripReasoningFormat.bodyParagraphs(of: normal), [normal])
        let giantParagraphs = (0..<12).map { "Paragraph \($0): " + String(repeating: "word ", count: 220) }.joined(separator: "\n\n")
        let bodyChunks = CantripReasoningFormat.bodyParagraphs(of: giantParagraphs, maxChunkChars: 3_000)
        XCTAssertGreaterThan(bodyChunks.count, 3)
        XCTAssertTrue(bodyChunks.allSatisfy { $0.count <= 3_000 })
    }

    func testStreamingDuplicateIDsDuplicateStepNumbersAndCoalescerLatestClosure() async throws {
        // 1. CantripTurnActivityModel.make deduplicates duplicate activityTimeline IDs keeping latest state.
        let dupPayload = Data(#"""
        {
          "id": "m-dup-1",
          "role": "assistant",
          "text": "Streaming…",
          "thinking": "",
          "activities": [],
          "activityTimeline": [
            {"id": "reasoning:1", "kind": "reasoning", "title": "Draft 1", "state": "running", "timelineAt": 100, "sequence": 1, "stepNumber": 1},
            {"id": "reasoning:1", "kind": "reasoning", "title": "Updated 1", "state": "completed", "timelineAt": 100, "sequence": 2, "stepNumber": 1},
            {"id": "step:s1", "kind": "step", "title": "Running", "state": "running", "timelineAt": 101, "sequence": 3, "activityID": "s1"},
            {"id": "step:s1", "kind": "step", "title": "Done", "state": "succeeded", "timelineAt": 102, "sequence": 4, "activityID": "s1"}
          ]
        }
        """#.utf8)
        let dupMsg = try JSONDecoder().decode(CantripRemoteMessage.self, from: dupPayload)
        let model = CantripTurnActivityModel.make(
            message: dupMsg, sessionID: "s-dup", foldedConsultations: [], streaming: true, isLocalPrivate: false
        )
        XCTAssertEqual(model.timeline.map(\.id), ["reasoning:1", "step:s1"])
        XCTAssertEqual(model.timeline[0].title, "Updated 1")
        XCTAssertEqual(model.timeline[1].state, "succeeded")

        // 2. Refresh coalescer always executes the latest closure on coalesced follow-ups (never a stale struct copy).
        let coalescer = CantripReasoningRefreshCoalescer()
        var executedTags: [String] = []
        var firstGate: CheckedContinuation<Void, Never>?

        coalescer.schedule(messageID: "m-coalesce", revision: "rev-1", force: true) {
            executedTags.append("v1")
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in firstGate = c }
            return true
        }
        await Task.yield()
        coalescer.schedule(messageID: "m-coalesce", revision: "rev-2", force: false) {
            executedTags.append("v2")
            return true
        }
        coalescer.schedule(messageID: "m-coalesce", revision: "rev-3", force: false) {
            executedTags.append("v3")
            return true
        }
        firstGate?.resume()
        for _ in 0..<25 where executedTags.count < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(25))
        XCTAssertEqual(executedTags, ["v1", "v3"], "Coalesced follow-up must execute the latest scheduled closure")

        // 3. CantripReasoningStepList handles duplicate/unnumbered steps without duplicate ForEach IDs.
        #if os(iOS)
        let dupSteps = [
            CantripRemoteReasoningStep(title: "First", text: "Body **partial", number: 1),
            CantripRemoteReasoningStep(title: "Nil colliding with 1", text: "More `code", number: nil),
            CantripRemoteReasoningStep(title: "Duplicate 1", text: "Updated body", number: 1),
            CantripRemoteReasoningStep(title: "", text: "", number: 2),
        ]
        let listHost = UIHostingController(rootView: CantripReasoningStepList(steps: dupSteps, streaming: true).frame(width: 360))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = listHost
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(100))
        listHost.view.layoutIfNeeded()
        XCTAssertGreaterThan(listHost.view.frame.height, 40)
        #endif
    }

    func testStreamingLargeCodeAndReasoningExpansionStaysBoundedInMemoryAndTime() async throws {
        #if os(iOS)
        final class StreamingReproProtocol: URLProtocol {
            @MainActor static var reasoningCalls = 0
            @MainActor static var stepCalls = 0
            @MainActor static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let req = request
                Task { @MainActor in
                    do {
                        guard let handler = Self.handler else { throw URLError(.badServerResponse) }
                        let (status, data) = try handler(req)
                        let resp = HTTPURLResponse(
                            url: req.url!, statusCode: status, httpVersion: "HTTP/1.1",
                            headerFields: ["Content-Type": "application/json"]
                        )!
                        self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                        self.client?.urlProtocol(self, didLoad: data)
                        self.client?.urlProtocolDidFinishLoading(self)
                    } catch {
                        self.client?.urlProtocol(self, didFailWithError: error)
                    }
                }
            }
        }

        let suite = "CantripReasoningStreamingRepro.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var store: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { store[$0] }, write: { store[$0] = $1 }, remove: { store.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let server = try profiles.add(ServerDraft(
            name: "repro-mac.cantrip.example",
            url: "https://repro-mac.cantrip.example",
            credential: "tok-repro",
            tailscaleOnly: true
        ))
        try profiles.select(server)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StreamingReproProtocol.self]
        let remote = CantripRemoteModel(urlSession: URLSession(configuration: config), servers: profiles)

        let largeDiff = (0..<2_400).map { idx in
            switch idx % 4 {
            case 0: return "@@ -\(idx),4 +\(idx),5 @@ func step\(idx)()"
            case 1: return "-let oldLine\(idx) = computeSomethingBeforeChange(\(idx))"
            case 2: return "+let newLine\(idx) = computeSomethingAfterChange(\(idx))"
            default: return " let unchangedContextLine\(idx) = \(idx)"
            }
        }.joined(separator: "\n")
        let largeLog = (0..<2_200).map { "[20:06:29.\(String(format: "%03d", $0 % 1000))] compiling Swift module file \($0) /Users/dev/project/Sources/File\($0).swift" }.joined(separator: "\n")
        let largeReasoningBody = String(repeating: "Checking **streaming state** and `CantripInlineTurnReasoningDisclosure` layout pass with unclosed **marker. ", count: 250)

        let sessionID = "60000000-0000-0000-0000-000000000303"
        let msgID = "60000000-0000-0000-0000-000000000404"
        let base = Date().timeIntervalSince1970 - 30

        StreamingReproProtocol.reasoningCalls = 0
        StreamingReproProtocol.stepCalls = 0
        StreamingReproProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/reasoning") {
                StreamingReproProtocol.reasoningCalls += 1
                let count = min(10, 4 + StreamingReproProtocol.reasoningCalls)
                let steps: [[String: Any]] = (1...count).map { n in
                    [
                        "number": n,
                        "title": "Reasoning step \(n) with `code_\(n)`",
                        "text": "Step \(n): " + largeReasoningBody,
                        "timestamp": base + Double(n)
                    ]
                }
                let payload: [String: Any] = ["reasoning": steps, "totalSteps": count, "incremental": false]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            }
            if path.contains("/steps/") {
                StreamingReproProtocol.stepCalls += 1
                let stepID = URL(fileURLWithPath: path).lastPathComponent
                let out = stepID.hasSuffix("1") ? largeDiff : largeLog
                let payload: [String: Any] = [
                    "step": [
                        "id": stepID,
                        "title": "Tool step \(stepID)",
                        "toolName": "bash",
                        "state": "succeeded",
                        "input": "git diff Sources/ && swift test",
                        "output": out,
                        "detailBytes": out.utf8.count
                    ]
                ]
                return (200, try JSONSerialization.data(withJSONObject: payload))
            }
            if path == "/api/v1/sessions" {
                let listPayload: [String: Any] = ["sessions": [], "sections": []]
                return (200, try JSONSerialization.data(withJSONObject: listPayload))
            }
            return (200, Data("{}".utf8))
        }
        remote.setAppActive(true)
        await remote.refresh()

        final class StreamHostModel: ObservableObject {
            @Published var message: CantripRemoteMessage
            @Published var streaming: Bool = true
            @Published var expandedDirect: Bool = false
            init(message: CantripRemoteMessage) { self.message = message }
        }

        func makeMessage(tick: Int) throws -> CantripRemoteMessage {
            var timeline: [[String: Any]] = []
            for n in 1...(3 + (tick % 4)) {
                timeline.append([
                    "id": "reasoning:\(n)",
                    "kind": "reasoning",
                    "title": "Thinking step \(n) (tick \(tick))",
                    "detail": "",
                    "state": "completed",
                    "startedAt": base + Double(n),
                    "finishedAt": base + Double(n),
                    "timelineAt": base + Double(n),
                    "sequence": n,
                    "stepNumber": n,
                ])
            }
            for s in 1...4 {
                let finishedVal: Any = s == 4 ? NSNull() : (base + Double(11 + s))
                let detailBytesVal: Int = s == 1 ? 191_046 : (s == 2 ? 167_376 : 84_025)
                let stepEntry: [String: Any] = [
                    "id": "step:act-\(s)",
                    "kind": "step",
                    "title": "Run tool \(s)",
                    "detail": "swift test --filter Suite\(s)",
                    "state": s == 4 ? "running" : "succeeded",
                    "startedAt": base + Double(10 + s),
                    "finishedAt": finishedVal,
                    "timelineAt": base + Double(10 + s),
                    "sequence": 10 + s,
                    "toolName": "bash",
                    "activityID": "act-\(s)",
                    "detailBytes": detailBytesVal,
                ]
                timeline.append(stepEntry)
            }
            let activities: [[String: Any]] = (1...4).map { s in
                let detailBytesVal: Int = s == 1 ? 191_046 : (s == 2 ? 167_376 : 84_025)
                return [
                    "id": "act-\(s)",
                    "title": "Run tool \(s)",
                    "toolName": "bash",
                    "state": s == 4 ? "running" : "succeeded",
                    "input": "swift test --filter Suite\(s)",
                    "detailBytes": detailBytesVal,
                    "startedAt": base + Double(10 + s),
                ]
            }
            let reasoning: [[String: Any]] = (1...(3 + (tick % 4))).map { n in
                [
                    "number": n,
                    "title": "Thinking step \(n) (tick \(tick))",
                    "text": "",
                    "timestamp": base + Double(n),
                ]
            }
            let dict: [String: Any] = [
                "id": msgID,
                "role": "assistant",
                "text": "Investigating streaming crash tick \(tick).\n\nStreaming output chunk \(tick) with **markdown** and `code`.",
                "thinking": "",
                "createdAt": base,
                "reasoning": reasoning,
                "reasoningBytes": 116_390 + tick * 256,
                "activities": activities,
                "activityTimeline": timeline,
                "work": ["notes": 1, "noteBlocks": 1, "steps": 4, "hasAnswer": true],
            ]
            return try JSONDecoder().decode(CantripRemoteMessage.self, from: JSONSerialization.data(withJSONObject: dict))
        }

        let hostModel = StreamHostModel(message: try makeMessage(tick: 0))

        struct ReproWrapper: View {
            @ObservedObject var model: StreamHostModel
            let remote: CantripRemoteModel
            let sessionID: String
            var body: some View {
                ChatTranscriptScrollView {
                    let msg = model.message
                    let turn = ChatTurn(
                        id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                        role: .assistant,
                        text: msg.text,
                        streaming: model.streaming,
                        executionLane: .cantrip
                    )
                    if model.expandedDirect {
                        CantripInlineTurnReasoningDisclosure(
                            message: msg,
                            sessionID: sessionID,
                            remote: remote,
                            streaming: model.streaming,
                            activityModel: CantripTurnActivityModel.make(
                                message: msg,
                                sessionID: sessionID,
                                foldedConsultations: [],
                                streaming: model.streaming,
                                isLocalPrivate: false
                            ),
                            initiallyExpanded: true
                        )
                    } else {
                        TurnView(
                            turn: turn,
                            remote: remote,
                            cantripSessionID: sessionID,
                            remoteMessage: msg
                        )
                        .equatable()
                    }
                }
            }
        }

        func currentFootprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size) / 4
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return kr == KERN_SUCCESS ? Double(info.phys_footprint) / (1024 * 1024) : 0
        }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: ReproWrapper(model: hostModel, remote: remote, sessionID: sessionID))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(200))
        controller.view.layoutIfNeeded()
        let startMB = currentFootprintMB()
        XCTAssertGreaterThan(startMB, 0, "task_info phys_footprint collection must succeed")

        let streamTask = Task { @MainActor in
            for t in 1...30 {
                if Task.isCancelled { break }
                if let next = try? makeMessage(tick: t) {
                    hostModel.message = next
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }

        try await Task.sleep(for: .milliseconds(120))
        hostModel.expandedDirect = true
        controller.view.layoutIfNeeded()

        var peakMB = startMB
        for step in 0..<25 {
            try await Task.sleep(for: .milliseconds(100))
            let mb = currentFootprintMB()
            if mb > peakMB { peakMB = mb }
            if step == 8 {
                // Collapse mid-stream and immediately reopen on unfolded Duo width (951x800).
                hostModel.expandedDirect = false
                controller.view.layoutIfNeeded()
                window.frame = CGRect(x: 0, y: 0, width: 951, height: 800)
                hostModel.expandedDirect = true
                controller.view.layoutIfNeeded()
            } else if step % 5 == 0 {
                controller.view.layoutIfNeeded()
            }
        }
        streamTask.cancel()

        // Also mount Inspector Activity + Reasoning segments & a 2,400-line diff block to verify parity.
        let inspectorHost = UIHostingController(rootView:
            VStack(spacing: 12) {
                CantripDiffCodeBlockView(text: largeDiff, label: "Diff", collapsedMaxHeight: 220).equatable()
                CantripActivityInspectorSegmentView(remote: remote, selectedMessageID: .constant(msgID), onOpenTab: { _ in })
                CantripReasoningInspectorSegmentView(remote: remote, selectedMessageID: .constant(msgID))
            }
            .frame(width: 420)
        )
        window.rootViewController = inspectorHost
        try await Task.sleep(for: .milliseconds(150))
        inspectorHost.view.layoutIfNeeded()
        peakMB = max(peakMB, currentFootprintMB())
        let peakGrowthMB = peakMB - startMB

        XCTAssertGreaterThan(StreamingReproProtocol.reasoningCalls, 0, "Expanded streaming view must load remote reasoning")
        XCTAssertLessThanOrEqual(StreamingReproProtocol.reasoningCalls, 12, "300ms live coalescing must prevent burst reasoning storms")
        // Tool input/output stays collapsed until a step is opened, so streaming fetches no step details.
        XCTAssertEqual(StreamingReproProtocol.stepCalls, 0, "Collapsed tool steps don't fetch their input/output while streaming")
        XCTAssertLessThan(peakGrowthMB, 250, "Expanding 558 KB of tool outputs + 275 KB reasoning while streaming must never spike into iOS Jetsam OOM territory (grew by \(String(format: "%.1f", peakGrowthMB)) MB)")
        #endif
    }
}
