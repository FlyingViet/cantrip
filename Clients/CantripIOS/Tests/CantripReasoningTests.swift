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
            CantripRemoteReasoningStep(title: "Check child cards", text: "", number: 2),
            CantripRemoteReasoningStep(title: "Verify scroll", text: "", number: 3),
        ]
        let preserved = CantripReasoningFormat.merged(titles: summarizedTitles, loaded: inlineSteps)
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
}
