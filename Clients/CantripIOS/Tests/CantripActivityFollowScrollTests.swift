import SwiftUI
import XCTest
@testable import Hermes
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Reasoning & Steps / Inspector → Activity: tool input/output stays collapsed, and the view
/// opens on the newest step, follows new steps while streaming, stops when the user scrolls up,
/// and "Jump to latest" re-pins it.
final class CantripActivityFollowScrollTests: XCTestCase {
    // MARK: Step details policy

    func testToolStepsCollapseInputOutputByDefault() {
        XCTAssertTrue(CantripStepDetailPolicy.collapsesByDefault(kind: "step"))
        XCTAssertTrue(CantripStepDetailPolicy.collapsesByDefault(kind: "build"))
        // Reasoning narrative, consultations, subagents and notes keep showing their text.
        for kind in ["reasoning", "consultation", "subagent", "note"] {
            XCTAssertFalse(CantripStepDetailPolicy.collapsesByDefault(kind: kind), kind)
        }
    }

    func testFailedStepErrorSummaryIsOneLine() {
        let output = """
        Compiling Foo.swift
        Foo.swift:12:5: error: cannot find 'bar' in scope
        1 error generated.
        """
        XCTAssertEqual(CantripStepDetailPolicy.errorSummary(output), "1 error generated.")
        XCTAssertEqual(CantripStepDetailPolicy.errorSummary(nil, "  \n", "fatal: not a git repository\n"), "fatal: not a git repository")
        XCTAssertEqual(CantripStepDetailPolicy.errorSummary("exit 1\nwarming up\n"), "warming up")
        XCTAssertNil(CantripStepDetailPolicy.errorSummary(nil, ""))
        let long = String(repeating: "x", count: 400) + " error"
        let summary = CantripStepDetailPolicy.errorSummary(long)
        XCTAssertEqual(summary?.count, 160)
        XCTAssertTrue(summary?.hasSuffix("…") == true)
        XCTAssertFalse(summary?.contains("\n") == true)
    }

    // MARK: Follow-the-newest-step scroll

    func testOpensAtNewestStep() {
        var follow = CantripScrollFollowState()
        XCTAssertTrue(follow.isFollowing)
        XCTAssertFalse(follow.showsJumpToLatest)
        // First layout: content taller than the viewport, laid out at the top → scroll to bottom.
        XCTAssertTrue(follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 1_800))
        // Our own scroll lands at the bottom: still following, nothing more to do.
        XCTAssertFalse(follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 0))
        XCTAssertTrue(follow.isFollowing)
    }

    func testAutoFollowsNewStepsWhileStreaming() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 1_000, distanceFromBottom: 0)
        for step in 1...5 {
            let height = 1_000 + CGFloat(step) * 180
            XCTAssertTrue(follow.geometryChanged(contentHeight: height, distanceFromBottom: 180), "step \(step) should pin to bottom")
            XCTAssertFalse(follow.geometryChanged(contentHeight: height, distanceFromBottom: 0))
            XCTAssertFalse(follow.showsJumpToLatest)
        }
    }

    func testScrollingUpStopsFollowingAndShowsJumpToLatest() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        follow.setUserScrolling(true)
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 30))
        XCTAssertTrue(follow.isFollowing, "a small nudge within the threshold keeps following")
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 600))
        follow.setUserScrolling(false)
        XCTAssertFalse(follow.isFollowing)
        XCTAssertTrue(follow.showsJumpToLatest)
        // New steps stream in while scrolled up: the view stays where the user put it.
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_400, distanceFromBottom: 1_000))
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_800, distanceFromBottom: 1_400))
        XCTAssertTrue(follow.showsJumpToLatest)
    }

    func testLazyRowMeasurementWhileUserScrollsNeverSnapsBack() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        follow.setUserScrolling(true)
        // A lazy stack re-measures rows as they scroll into view: content height changes mid-drag.
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_120, distanceFromBottom: 400))
        XCTAssertFalse(follow.isFollowing)
    }

    func testJumpToLatestRepins() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 900)
        XCTAssertTrue(follow.showsJumpToLatest)
        XCTAssertTrue(follow.jumpToLatest())
        XCTAssertTrue(follow.isFollowing)
        XCTAssertFalse(follow.showsJumpToLatest)
        XCTAssertFalse(follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0))
        // Following again: the next streamed step pins to the bottom.
        XCTAssertTrue(follow.geometryChanged(contentHeight: 3_300, distanceFromBottom: 300))
    }

    /// A sub-point gap never triggers a follow scroll: on a lazily measured list that correction
    /// re-estimates every row height and repeats forever.
    func testSubPointGapWhilePinnedIssuesNoScroll() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 4_803, distanceFromBottom: 0)
        XCTAssertFalse(follow.geometryChanged(contentHeight: 4_804, distanceFromBottom: 0.5))
        XCTAssertFalse(follow.geometryChanged(contentHeight: 4_806, distanceFromBottom: CantripScrollFollowState.followSlack))
        XCTAssertTrue(follow.isFollowing)
        XCTAssertTrue(follow.geometryChanged(contentHeight: 4_900, distanceFromBottom: 94))
    }

    /// Very long reasoning opens at its first step and isn't kept pinned to its newest one.
    func testVeryLongReasoningDoesNotFollowNewestStep() {
        let limit = CantripInlineTurnReasoningDisclosure.followNewestStepMaxReasoningCharacters
        XCTAssertTrue(CantripInlineTurnReasoningDisclosure.followsNewestStep(reasoningCharacterCounts: []))
        XCTAssertTrue(CantripInlineTurnReasoningDisclosure.followsNewestStep(reasoningCharacterCounts: [limit / 2, limit / 2]))
        XCTAssertFalse(CantripInlineTurnReasoningDisclosure.followsNewestStep(reasoningCharacterCounts: [limit / 2, limit / 2, 1]))
        XCTAssertFalse(CantripInlineTurnReasoningDisclosure.followsNewestStep(reasoningCharacterCounts: [275_000]))
    }

    func testScrollingBackToBottomRepins() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        follow.setUserScrolling(true)
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 700)
        XCTAssertFalse(follow.isFollowing)
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 10)
        follow.setUserScrolling(false)
        XCTAssertTrue(follow.isFollowing)
        XCTAssertTrue(follow.geometryChanged(contentHeight: 3_250, distanceFromBottom: 250))
    }

    func testOpeningStepDetailsDoesNotJumpToBottom() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 2_000, distanceFromBottom: 0)
        follow.noteUserLayoutChange()
        // The opened step's input/output adds 400 pt below the viewport: keep the user's place.
        XCTAssertFalse(follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 400))
        XCTAssertTrue(follow.showsJumpToLatest)
        // Only that one change is the user's: after Jump to latest, streaming follows again.
        follow.jumpToLatest()
        XCTAssertFalse(follow.geometryChanged(contentHeight: 2_400, distanceFromBottom: 0))
        XCTAssertTrue(follow.geometryChanged(contentHeight: 2_600, distanceFromBottom: 200))
    }

    func testResetStartsOverAtBottom() {
        var follow = CantripScrollFollowState()
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 0)
        _ = follow.geometryChanged(contentHeight: 3_000, distanceFromBottom: 900)
        XCTAssertFalse(follow.isFollowing)
        follow.reset()
        XCTAssertTrue(follow.isFollowing)
        XCTAssertTrue(follow.geometryChanged(contentHeight: 1_500, distanceFromBottom: 900))
    }

    // MARK: Rendered Reasoning & Steps (iPhone and the Mac Home window)

    /// A turn shaped like the reported one: reasoning narrative between Shell steps, each step with a
    /// JSON command as input and a tool result as output, plus progress notes.
    static func shellTurn(steps: Int, streaming: Bool, failedStep: Int? = nil) throws -> CantripRemoteMessage {
        // Anchored to now so a streaming turn's live clock reads like a real one.
        let t0 = (Date().timeIntervalSince1970 - Double(steps) * 30 - 30).rounded()
        var reasoning: [[String: Any]] = []
        var activities: [[String: Any]] = []
        for i in 1...steps {
            let at = t0 + Double(i) * 30
            reasoning.append([
                "number": i,
                "title": "Rep batch \(i): all submits ran synchronously",
                "text": "All submits in batch \(i) ran synchronously and went past the point where async runs corrupt memory. Running the next reps to make the result conclusive.",
                "timestamp": at,
            ])
            let failed = failedStep == i
            activities.append([
                "id": "act-\(i)",
                "title": "Launch sync-GPU rep batch \(i) and prepare waiter",
                "toolName": "Shell",
                "state": failed ? "failed" : (streaming && i == steps ? "running" : "succeeded"),
                "input": "{\n  \"command\" : \"ssh studio 'cd ~/Builds/Bench && CG_SYNC_GPU=1 nohup python3 tools/fixed_scene_bench.py run --tag batch\(i) --reps 6'\",\n  \"description\" : \"Launch sync-GPU rep batch \(i)\"\n}",
                "output": failed
                    ? "[bench] starting batch \(i)\nTraceback (most recent call last):\nRuntimeError: fixed scene socket closed before the first frame"
                    : "[verify-gate] PASS (62/62 obligations, cache hit=True)\n[bench] batch \(i) launched, pid 4\(i)21",
                "startedAt": at + 2,
                "finishedAt": at + 22,
            ])
        }
        let json: [String: Any] = [
            "id": "m-shell",
            "role": "assistant",
            "thinking": "",
            "text": "With every submit synchronous, the run passed 3 of 3 with no failures.\n\nWhile that runs, I'm looking for a switch between full sync and full async.\n\nDone.",
            "createdAt": t0,
            "completedAt": t0 + Double(steps) * 30 + 25,
            "reasoning": reasoning,
            "activities": activities,
            "work": ["noteBlocks": 2, "notes": 2, "steps": steps, "hasAnswer": !streaming],
        ]
        return try JSONDecoder().decode(CantripRemoteMessage.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @MainActor
    final class TurnBox: ObservableObject {
        @Published var message: CantripRemoteMessage
        @Published var streaming: Bool
        init(message: CantripRemoteMessage, streaming: Bool) {
            self.message = message
            self.streaming = streaming
        }
    }

    struct DisclosureHarness: View {
        @ObservedObject var box: TurnBox
        var openStepIDs: Set<String> = []
        let remote = CantripRemoteModel()

        var body: some View {
            let activity = CantripTurnActivityModel.make(
                message: box.message,
                sessionID: nil,
                foldedConsultations: [],
                streaming: box.streaming,
                isLocalPrivate: false
            )
            VStack(alignment: .leading, spacing: 0) {
                CantripInlineTurnReasoningDisclosure(
                    message: box.message,
                    sessionID: nil,
                    remote: remote,
                    streaming: box.streaming,
                    activityModel: activity,
                    initiallyExpanded: true,
                    initiallyOpenStepIDs: openStepIDs
                )
                Spacer(minLength: 0)
            }
            .padding(12)
        }
    }

    private static var artifactDirectory: URL? {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TEST_RUNNER_REASONING_ARTIFACT_DIR"] ?? env["REASONING_ARTIFACT_DIR"]
            ?? env["REASONING_QA_DIR"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testStepTimelineInterleavesShellStepsWithTheirIOAvailable() throws {
        let message = try Self.shellTurn(steps: 5, streaming: false, failedStep: 3)
        let activity = CantripTurnActivityModel.make(message: message, sessionID: nil, foldedConsultations: [], streaming: false, isLocalPrivate: false)
        let shells = activity.timeline.filter { $0.kind == "step" }
        XCTAssertEqual(shells.count, 5)
        XCTAssertTrue(shells.allSatisfy { $0.toolName == "Shell" && ($0.detail ?? "").contains("ssh studio") })
        XCTAssertTrue(shells.allSatisfy { CantripStepDetailPolicy.collapsesByDefault(kind: $0.kind) })
        let failed = try XCTUnwrap(shells.first { $0.state == "failed" })
        XCTAssertEqual(CantripStepDetailPolicy.errorSummary(failed.logText), "RuntimeError: fixed scene socket closed before the first frame")
        XCTAssertFalse((activity.notesText ?? "").isEmpty, "progress notes stay visible")
    }

    #if os(iOS)
    @MainActor
    private func largestScrollView(in view: UIView) -> UIScrollView? {
        var best: UIScrollView?
        func walk(_ v: UIView) {
            if let sv = v as? UIScrollView, sv.contentSize.height > sv.bounds.height + 1,
               sv.contentSize.height > (best?.contentSize.height ?? 0) { best = sv }
            v.subviews.forEach(walk)
        }
        walk(view)
        return best
    }

    @MainActor
    private func distanceFromBottom(_ sv: UIScrollView) -> CGFloat {
        sv.contentSize.height + sv.adjustedContentInset.bottom - (sv.contentOffset.y + sv.bounds.height)
    }

    @MainActor
    private func snapshot(_ window: UIWindow, _ name: String) throws {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = Self.artifactDirectory {
            try XCTUnwrap(image.pngData()).write(to: dir.appendingPathComponent("\(name).png"))
        }
    }

    @MainActor
    private func settle(_ controller: UIViewController, ms: Int = 350) async throws {
        try await Task.sleep(for: .milliseconds(ms))
        controller.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
    }

    /// iPhone: opens on the newest step with INPUT/OUTPUT hidden, follows new steps while streaming,
    /// stops following once scrolled up, and resumes when scrolled back down.
    @MainActor
    func testPhoneOpensOnNewestStepFollowsStreamingAndStopsWhenScrolledUp() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let box = TurnBox(message: try Self.shellTurn(steps: 5, streaming: true), streaming: true)
        let controller = UIHostingController(rootView: DisclosureHarness(box: box))
        controller.overrideUserInterfaceStyle = .dark
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await settle(controller, ms: 600)

        let scroll = try XCTUnwrap(largestScrollView(in: controller.view), "the expanded timeline scrolls inside its bounded viewport")
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "opens scrolled to the newest step")
        try snapshot(window, "iphone-steps-collapsed-newest")

        // Streaming: two more steps arrive → still pinned to the bottom.
        box.message = try Self.shellTurn(steps: 7, streaming: true)
        try await settle(controller)
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "auto-follows new steps while streaming")

        // The user scrolls up → following stops; more steps don't move the view.
        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        try await settle(controller)
        let parkedY = scroll.contentOffset.y
        box.message = try Self.shellTurn(steps: 9, streaming: true)
        try await settle(controller)
        XCTAssertEqual(scroll.contentOffset.y, parkedY, accuracy: 2, "stops following once the user scrolled up")
        XCTAssertGreaterThan(distanceFromBottom(scroll), 200)
        try snapshot(window, "iphone-steps-jump-to-latest")

        // Scrolling back to the bottom re-pins: the next step follows again.
        scroll.setContentOffset(CGPoint(x: 0, y: scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height), animated: false)
        try await settle(controller)
        box.message = try Self.shellTurn(steps: 10, streaming: true)
        try await settle(controller)
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "re-pins after scrolling back to the newest step")
    }

    /// iPhone: one opened step shows its INPUT and OUTPUT; the others stay collapsed.
    @MainActor
    func testPhoneOpenedStepShowsInputAndOutput() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let box = TurnBox(message: try Self.shellTurn(steps: 5, streaming: false, failedStep: 3), streaming: false)
        let controller = UIHostingController(rootView: DisclosureHarness(box: box, openStepIDs: ["step:act-5"]))
        controller.overrideUserInterfaceStyle = .dark
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await settle(controller, ms: 600)
        try snapshot(window, "iphone-step-expanded")
    }
    #endif

    #if os(macOS)
    @MainActor
    private func largestScrollView(in view: NSView) -> NSScrollView? {
        var best: NSScrollView?
        func walk(_ v: NSView) {
            if let sv = v as? NSScrollView, let doc = sv.documentView,
               doc.frame.height > sv.contentView.bounds.height + 1,
               doc.frame.height > (best?.documentView?.frame.height ?? 0) { best = sv }
            v.subviews.forEach(walk)
        }
        walk(view)
        return best
    }

    @MainActor
    private func distanceFromBottom(_ sv: NSScrollView) -> CGFloat {
        guard let doc = sv.documentView else { return .infinity }
        let visible = sv.contentView.documentVisibleRect
        return doc.isFlipped ? doc.frame.height - visible.maxY : visible.minY
    }

    @MainActor
    private func snapshot(_ window: NSWindow, _ name: String) throws {
        guard let dir = Self.artifactDirectory, let root = window.contentView else { return }
        let rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent("\(name).png"))
    }

    @MainActor
    private func macWindow<V: View>(_ view: V) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 760, height: 760),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = NSHostingController(rootView: view.preferredColorScheme(.dark))
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(NSSize(width: 760, height: 760))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// Mac Home window: same rules as the phone.
    @MainActor
    func testMacHomeOpensOnNewestStepFollowsStreamingAndStopsWhenScrolledUp() async throws {
        let box = TurnBox(message: try Self.shellTurn(steps: 5, streaming: true), streaming: true)
        let window = macWindow(DisclosureHarness(box: box))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(700))
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(largestScrollView(in: root), "the expanded timeline scrolls inside its bounded viewport")
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "opens scrolled to the newest step")
        try snapshot(window, "mac-steps-collapsed-newest")

        box.message = try Self.shellTurn(steps: 7, streaming: true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "auto-follows new steps while streaming")

        // A real scroll-wheel/trackpad event moving toward the top, as a user would.
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: 900, wheel2: 0, wheel3: 0))
        scroll.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
        try await Task.sleep(for: .milliseconds(450))
        let parked = scroll.contentView.bounds.origin.y
        box.message = try Self.shellTurn(steps: 9, streaming: true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(scroll.contentView.bounds.origin.y, parked, accuracy: 2, "keeps the reader's place while new steps stream in")
        XCTAssertGreaterThan(distanceFromBottom(scroll), 200, "stops following once the user scrolled up")
        try snapshot(window, "mac-steps-jump-to-latest")

        // Click "Jump to latest" (centred at the bottom of the scroll area) with a real mouse event.
        let frame = scroll.convert(scroll.bounds, to: nil)
        let point = NSPoint(x: frame.midX, y: frame.minY + 8 + 13)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                         windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            window.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "Jump to latest scrolls to the newest step")
        box.message = try Self.shellTurn(steps: 10, streaming: true)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertLessThanOrEqual(distanceFromBottom(scroll), 2, "Jump to latest re-pins: the next step follows again")
        try snapshot(window, "mac-steps-after-jump")
    }

    @MainActor
    func testMacHomeOpenedStepShowsInputAndOutput() async throws {
        let box = TurnBox(message: try Self.shellTurn(steps: 5, streaming: false, failedStep: 3), streaming: false)
        let window = macWindow(DisclosureHarness(box: box, openStepIDs: ["step:act-5"]))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(700))
        try snapshot(window, "mac-step-expanded")
    }
    #endif
}
