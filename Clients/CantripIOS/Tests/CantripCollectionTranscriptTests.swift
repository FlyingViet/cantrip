import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
private final class CollectionHarnessModel: ObservableObject {
    struct RowItem: Identifiable {
        let id: String
        var height: CGFloat
        var estimate: CGFloat
        var revision: Int = 0
        var isChrome: Bool = false
        var label: String
    }

    @Published var items: [RowItem] = []
    @Published var viewportWidth: CGFloat = 393
    @Published var viewportHeight: CGFloat = 500
    @Published var topInset: CGFloat = 0
    @Published var horizontalMargin: CGFloat = 0
    @Published var scrollRequest: Int = 0
    @Published var sendPromptNonce: Int = 0
    @Published var sendPromptAnchorID: AnyHashable? = nil
    @Published var sendPromptWasEmpty: Bool = false
    @Published var scrollToTargetID: AnyHashable? = nil
    @Published var scrollToTargetNonce: Int = 0
    @Published var prependRevision: Int = 0
    @Published var prependAnchorID: AnyHashable? = nil

    var loadOlderCalls: Int = 0
    var dismissKeyboardCalls: Int = 0
    var renderedRowIDs: Set<String> = []
    var onLoadOlder: (() -> Void)?
}

private struct CollectionTranscriptHarness: View {
    @ObservedObject var model: CollectionHarnessModel

    var body: some View {
        CantripTranscriptCollectionView(
            rows: model.items.map { item in
                CantripTranscriptRow(
                    id: AnyHashable(item.id),
                    revision: item.revision,
                    estimatedHeight: item.estimate,
                    isChrome: item.isChrome
                ) {
                    let _ = model.renderedRowIDs.insert(item.id)
                    Text(item.label)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: item.height)
                }
            },
            scrollRequest: model.scrollRequest,
            sendPromptNonce: model.sendPromptNonce,
            sendPromptAnchorID: model.sendPromptAnchorID,
            sendPromptWasEmpty: model.sendPromptWasEmpty,
            scrollToTargetID: model.scrollToTargetID,
            scrollToTargetNonce: model.scrollToTargetNonce,
            prependRevision: model.prependRevision,
            prependAnchorID: model.prependAnchorID,
            horizontalMargin: model.horizontalMargin,
            dismissKeyboard: { model.dismissKeyboardCalls += 1 },
            loadOlder: {
                model.loadOlderCalls += 1
                model.onLoadOlder?()
            }
        )
        .safeAreaInset(edge: .top, spacing: 0) {
            Color.clear.frame(height: model.topInset)
        }
        .frame(width: model.viewportWidth, height: model.viewportHeight)
    }
}

@MainActor
final class CantripCollectionTranscriptTests: XCTestCase {
    private func host(
        _ model: CollectionHarnessModel
    ) throws -> (UIWindow, UIHostingController<CollectionTranscriptHarness>) {
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: max(393, model.viewportWidth), height: max(600, model.viewportHeight + 100))
        let controller = UIHostingController(rootView: CollectionTranscriptHarness(model: model))
        controller.safeAreaRegions = []
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (window, controller)
    }

    private func findCollectionView(in view: UIView) -> UICollectionView? {
        if let cv = view as? UICollectionView { return cv }
        return view.subviews.lazy.compactMap { self.findCollectionView(in: $0) }.first
    }

    private func settle(_ controller: UIViewController, ms: Int = 220) async throws -> UICollectionView {
        try await Task.sleep(for: .milliseconds(ms))
        controller.view.layoutIfNeeded()
        let cv = try XCTUnwrap(findCollectionView(in: controller.view))
        cv.layoutIfNeeded()
        return cv
    }

    private func maxOffsetY(of cv: UICollectionView) -> CGFloat {
        max(
            -cv.adjustedContentInset.top,
            cv.contentSize.height - cv.bounds.height + cv.adjustedContentInset.bottom
        )
    }

    private func assertAtBottom(
        _ cv: UICollectionView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(cv.contentOffset.y, maxOffsetY(of: cv), accuracy: 3, file: file, line: line)
    }

    // MARK: - Pure Policy & Cache Unit Tests

    func testPrefetchPolicyTriggersEarlyAtTwoPointSevenFiveViewports() {
        // 2.75x viewport height, minimum 1200pt.
        XCTAssertEqual(CantripTranscriptPrefetchPolicy.prefetchDistance(visibleHeight: 400), 1_200)
        XCTAssertEqual(CantripTranscriptPrefetchPolicy.prefetchDistance(visibleHeight: 800), 2_200)

        // Never triggers on programmatic movement or downward scroll.
        XCTAssertFalse(CantripTranscriptPrefetchPolicy.isReadingHistory(
            was: false, previousOffsetY: 3_000, currentOffsetY: 2_500, topInset: 0, distanceFromBottom: 2_000, userDriven: false
        ))
        XCTAssertTrue(CantripTranscriptPrefetchPolicy.isReadingHistory(
            was: false, previousOffsetY: 3_000, currentOffsetY: 2_900, topInset: 0, distanceFromBottom: 2_000, userDriven: true
        ))
        XCTAssertFalse(CantripTranscriptPrefetchPolicy.isReadingHistory(
            was: true, previousOffsetY: 1_000, currentOffsetY: 1_200, topInset: 0, distanceFromBottom: 2_000, userDriven: true
        ))
        // Springing back from negative top rubber-band bounce keeps readingHistory active.
        XCTAssertTrue(CantripTranscriptPrefetchPolicy.isReadingHistory(
            was: true, previousOffsetY: -40, currentOffsetY: -5, topInset: 0, distanceFromBottom: 2_000, userDriven: true
        ))

        // Early prefetch triggers at 2,100pt from top on an 800pt viewport (threshold = 2,200pt).
        XCTAssertTrue(CantripTranscriptPrefetchPolicy.shouldLoad(
            readingHistory: true, previousOffsetY: 2_180, currentOffsetY: 2_100, topInset: 0, visibleHeight: 800, userDriven: true
        ))
        XCTAssertFalse(CantripTranscriptPrefetchPolicy.shouldLoad(
            readingHistory: true, previousOffsetY: 2_400, currentOffsetY: 2_300, topInset: 0, visibleHeight: 800, userDriven: true
        ))
    }

    func testHeightCacheKeysByIDWidthAndRevisionWithSmoothFallbacks() {
        let cache = CantripTranscriptHeightCache(maxEntries: 128)
        cache.store(id: "m1", width: 361.2, revision: 1, height: 142.5)
        let exact = cache.height(for: "m1", width: 361.4, revision: 1)
        XCTAssertEqual(exact?.height, 142.5)
        XCTAssertEqual(exact?.exact, true)

        // Streaming revision bump inherits same-width measured height instead of flashing to estimate.
        let streamingFallback = cache.height(for: "m1", width: 361.0, revision: 2)
        XCTAssertEqual(streamingFallback?.height, 142.5)
        XCTAssertEqual(streamingFallback?.exact, false)

        // Live Duo width drag inherits previous measured height smoothly.
        let widthFallback = cache.height(for: "m1", width: 631.0, revision: 1)
        XCTAssertEqual(widthFallback?.height, 142.5)
        XCTAssertEqual(widthFallback?.exact, false)
    }

    // MARK: - Live UIKit UICollectionView Simulator Verification

    func testRecycledCellFitsCompletedAnswerAndThreadQuoteOnFirstPass() async throws {
        let model = CollectionHarnessModel()
        model.items = [.init(id: "earlier", height: 80, estimate: 80, label: "Earlier message")]
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        let cv = try await settle(controller)
        let path = IndexPath(item: 0, section: 0)
        let cell = try XCTUnwrap(cv.cellForItem(at: path) as? CantripTranscriptHostingCell)
        let attributes = try XCTUnwrap(cv.layoutAttributesForItem(at: path))
        let env = CantripTranscriptEnvironmentSnapshot(from: EnvironmentValues())
        let remote = CantripRemoteModel()
        let answer = CantripRemoteMessage(
            id: "answer", role: "assistant", text: "The checks are complete.\n\nThe results are ready for review.",
            thinking: "", author: nil,
            activities: [.init(id: "step", title: "Check results", toolName: "bash", state: "completed")],
            apps: nil
        )
        let handoff = CantripRemoteMessage(
            id: "handoff", role: "handoff", text: "Done in tab", thinking: "", author: nil, activities: [], apps: nil,
            handoffResult: .init(tabID: "tab", tabTitle: "Cantrip", summary: "Check message layout",
                                 state: .completed, detail: "The transcript is ready for review."),
            thread: .init(id: "other", prompt: "Review the conversation layout and make sure all the controls remain visible above the next message while scrolling.")
        )
        for message in [answer, handoff] {
            let turn = ChatTurn(role: .assistant, text: message.text, streaming: false, executionLane: .home)
            let row = CantripTranscriptRow(id: message.id, revision: 1, estimatedHeight: 90) {
                TurnView(turn: turn, remote: remote, cantripSessionID: "home", remoteMessage: message,
                         onOpenTab: { _ in }, onReply: { _ in })
            }
            cell.prepareForReuse()
            cell.bind(row: row, effectiveRevision: row.revision, env: env, envSignature: env.visualSignature)
            let first = cell.preferredLayoutAttributesFitting(attributes).frame.height
            _ = try await settle(controller)
            let settled = try XCTUnwrap(cell.measureHeight(forWidth: attributes.frame.width))
            XCTAssertGreaterThan(settled, 100)
            XCTAssertEqual(first, settled, accuracy: 1, "\(message.id) must not inherit the previous row's height")
        }
    }

    func testReturningToChangedReplyDoesNotReuseOldHeightAboveStatusCard() async throws {
        let model = CollectionHarnessModel()
        let short = CollectionHarnessModel.RowItem(id: "reply", height: 44, estimate: 90, label: "Preview")
        let card = CollectionHarnessModel.RowItem(id: "notice", height: 74, estimate: 90, label: "Timed out")
        model.items = [short, card]
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        let cv = try await settle(controller)
        let replyPath = IndexPath(item: 0, section: 0)
        let noticePath = IndexPath(item: 1, section: 0)
        XCTAssertEqual(try XCTUnwrap(cv.cellForItem(at: replyPath)).frame.height, short.height, accuracy: 1)
        model.items = [.init(id: "other", height: 62, estimate: 90, label: "Other conversation")]
        _ = try await settle(controller)
        model.items = [.init(id: short.id, height: 320, estimate: 90, revision: 1, label: "Full response"), card]
        controller.view.layoutIfNeeded()
        cv.layoutIfNeeded()
        let reply = try XCTUnwrap(cv.cellForItem(at: replyPath))
        let notice = try XCTUnwrap(cv.cellForItem(at: noticePath))
        XCTAssertEqual(reply.frame.height, 320, accuracy: 1)
        XCTAssertGreaterThanOrEqual(notice.frame.minY, reply.frame.minY + 320)
    }

    func testLongTabReopenFitsMarkdownNoticesAndLiveProgress() async throws {
        final class Tabs: ObservableObject {
            @Published var rows: [CantripTranscriptRow] = []
        }
        struct Transcript: View {
            @ObservedObject var tabs: Tabs
            var body: some View { CantripTranscriptCollectionView(rows: tabs.rows) }
        }
        let tabs = Tabs()
        let remote = CantripRemoteModel()
        let usage = try JSONDecoder().decode(CantripPromptUsage.self, from: Data(
            #"{"contextTokens":38500,"contextLimit":200000}"#.utf8
        ))
        let answer = """
        **Review results**

        1. Compare `prepare_transcript_layout` with the previous run.
        2. Measure `resolve_message_width` for the longer paragraphs.
        3. Recheck `render_status_indicator` after the last update.
        4. Verify that **every row** has room for its contents.

        The report includes the measurements for each step.
        """
        let notice = "(Automated: your wait \"Check the latest report\" ended: it was still waiting at its deadline (14:30), so Cantrip stopped it.)"
        let live = "Reviewing the latest measurements."
        let ids = (0..<8).map { _ in UUID() }
        func rows(_ tab: String, preview: Bool = false) -> [CantripTranscriptRow] {
            let running = tab == "active"
            var rows = (0..<80).map { i in
                CantripTranscriptRow(id: "\(tab)-\(i)", revision: 1, estimatedHeight: 80) {
                    Text("Earlier exchange \(i)").frame(height: 80)
                }
            }
            for (i, text) in ["Show the report", preview ? "Review results" : answer, notice,
                              running ? live : "Checks complete. The report is ready."].enumerated() {
                let stream = running && i == 3
                let id = "\(tab)-message-\(i)"
                let turn = ChatTurn(id: ids[running ? i : i + 4], role: i.isMultiple(of: 2) ? .user : .assistant,
                                    text: text, streaming: stream, executionLane: .cantrip)
                var message = CantripRemoteMessage(id: id, role: turn.role.rawValue, text: text, thinking: "",
                                                   author: nil, activities: [], apps: nil)
                if turn.role == .user { message.promptUsage = usage }
                if i == 3 {
                    message.reasoning = [.init(title: "Review results", number: 1)]
                    message.activities = [.init(id: "tool", title: running ? "Checking layout" : "Verified",
                                                toolName: "check", state: running ? "running" : "succeeded")]
                }
                rows.append(CantripTranscriptRow(
                    id: id, revision: text.hashValue, renderKey: CantripTranscriptRenderKey(message),
                    estimatedHeight: CantripTranscriptRow.estimateHeight(forTurn: turn, remoteMessage: message)
                ) {
                    TurnView(turn: turn, remote: remote, cantripSessionID: tab, remoteMessage: message,
                             onReply: { _ in }).equatable()
                })
            }
            return rows
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: Transcript(tabs: tabs))
        window.overrideUserInterfaceStyle = .dark
        window.backgroundColor = .systemBackground
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let cv = try await settle(controller)
        func textViews(in view: UIView) -> [UITextView] {
            if let text = view as? UITextView { return [text] }
            return view.subviews.flatMap { textViews(in: $0) }
        }
        func verify(_ phase: String, expected: String? = nil) throws {
            let paths = cv.indexPathsForVisibleItems.sorted()
            XCTAssertTrue(paths.contains(IndexPath(item: 83, section: 0)), phase)
            XCTAssertTrue(paths.contains(IndexPath(item: 82, section: 0)), phase)
            for path in paths where path.item >= 80 {
                let cell = try XCTUnwrap(cv.cellForItem(at: path) as? CantripTranscriptHostingCell)
                let fit = try XCTUnwrap(cell.measureHeight(forWidth: cell.bounds.width))
                XCTAssertGreaterThanOrEqual(cell.bounds.height + 1, fit, "\(phase) row \(path.item)")
                let texts = textViews(in: cell)
                if path.item == 83, let expected {
                    XCTAssertTrue(texts.contains { $0.text.contains(expected) }, "\(phase) stale reply")
                }
                for text in texts {
                    let frame = text.convert(text.bounds, to: cell)
                    XCTAssertGreaterThanOrEqual(frame.minY, -1, "\(phase) row \(path.item)")
                    XCTAssertLessThanOrEqual(frame.maxY, cell.bounds.height + 1, "\(phase) row \(path.item)")
                }
                if let next = cv.cellForItem(at: IndexPath(item: path.item + 1, section: 0)) {
                    XCTAssertLessThanOrEqual(cell.frame.minY + fit, next.frame.minY, "\(phase) row \(path.item)")
                }
            }
        }
        func capture(_ label: String) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            let shot = XCTAttachment(image: image)
            shot.name = label
            shot.lifetime = .keepAlways
            add(shot)
        }
        for (index, tab) in ["active", "completed", "active", "completed", "active"].enumerated() {
            remote.liveStreamingText.clear()
            tabs.rows = rows(tab, preview: index == 0)
            controller.view.layoutIfNeeded()
            cv.layoutIfNeeded()
            let expected = tab == "active" ? "Reviewing" : "Checks complete"
            try verify("first layout \(index)", expected: expected)
            _ = try await settle(controller)
            try verify("formatted \(index)", expected: expected)
            if index == 2 {
                capture("reopened")
                remote.liveStreamingText.set(live + "\n\nChecking the final `message_height` after streaming.", for: "active-message-3")
                _ = try await settle(controller, ms: 420)
                try verify("streamed", expected: "after streaming.")
                capture("streaming")
            }
            if index == 3 { capture("completed") }
        }
    }

    func testHydratingCachedTabBeforeDraggingKeepsLiveFooterInView() async throws {
        let model = CollectionHarnessModel()
        model.items = (0..<16).map { i in
            .init(id: "turn-\(i)", height: 100, estimate: 100, label: "Turn \(i)")
        }
        let (window, controller) = try host(model)
        defer { window.isHidden = true }
        assertAtBottom(try await settle(controller))
        model.items.insert(.init(id: "chrome.history", height: 28, estimate: 28, isChrome: true, label: "History"), at: 0)
        _ = try await settle(controller)
        model.items[16].height = 260
        model.items[16].revision += 1
        assertAtBottom(try await settle(controller))
    }

    func testColdTranscriptReceivesHistoryAndFirstReplyBeforeLayout() async throws {
        let model = CollectionHarnessModel()
        model.viewportWidth = 0
        model.viewportHeight = 0
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let collection = try XCTUnwrap(findCollectionView(in: controller.view))
        XCTAssertTrue(collection.bounds.isEmpty)
        // As at initial mount, UIKit has not yet read the data source after reloadData().
        collection.reloadData()
        model.items = [.init(id: "history", height: 24, estimate: 24, isChrome: true, label: "Earlier")]
        controller.view.layoutIfNeeded()
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
        model.items.append(.init(id: "first", height: 80, estimate: 60, label: "First reply"))
        controller.view.layoutIfNeeded()
        model.viewportWidth = 393
        model.viewportHeight = 500
        let visible = try await settle(controller)
        XCTAssertEqual(visible.numberOfItems(inSection: 0), 2)
        XCTAssertTrue(model.renderedRowIDs.contains("first"))
        assertAtBottom(visible)
    }

    func testTrueCellVirtualizationMountsOnlyVisibleRowsOutOf120Messages() async throws {
        let model = CollectionHarnessModel()
        model.items = (0..<120).map { i in
            .init(id: "msg-\(i)", height: 120, estimate: 120, label: "Message \(i)")
        }
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        assertAtBottom(cv)
        XCTAssertEqual(cv.keyboardDismissMode, .interactive, "Native interactive keyboard dismissal must be enabled")
        XCTAssertEqual(model.loadOlderCalls, 0, "Opening at bottom must never trigger history prefetch")
        XCTAssertLessThanOrEqual(
            cv.visibleCells.count, 12,
            "UICollectionView must virtualize 120 messages down to visible cells only (visible=\(cv.visibleCells.count))"
        )
        XCTAssertLessThan(
            model.renderedRowIDs.count, 30,
            "Off-screen rows must not eagerly build SwiftUI views on open (rendered=\(model.renderedRowIDs.count))"
        )
        XCTAssertFalse(model.renderedRowIDs.contains("msg-0"), "Far-above msg-0 must stay virtualized off-screen")
        XCTAssertTrue(model.renderedRowIDs.contains("msg-119"), "Bottom tail message must be visible")
    }

    func testZeroJumpSynchronousPrependPreservesVisualAnchorUnderHeaderInset() async throws {
        let model = CollectionHarnessModel()
        model.topInset = 110
        model.items = [
            .init(id: "chrome.history", height: 28, estimate: 28, isChrome: true, label: "History"),
            .init(id: "msg-10", height: 220, estimate: 120, label: "Message 10"),
            .init(id: "msg-11", height: 340, estimate: 120, label: "Message 11"),
            .init(id: "msg-12", height: 260, estimate: 120, label: "Message 12"),
            .init(id: "msg-13", height: 300, estimate: 120, label: "Message 13"),
        ]
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        XCTAssertEqual(cv.adjustedContentInset.top, 110, accuracy: 1)

        // Scroll up to read msg-10 partially under the 110pt header.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: -cv.adjustedContentInset.top + 80), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 150)

        let beforeFrame = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: 1, section: 0))?.frame)
        let beforeScreenY = beforeFrame.minY - cv.contentOffset.y

        // Prepend 10 older messages AFTER chrome.history (index 1), with deliberately varied heights!
        let older: [CollectionHarnessModel.RowItem] = (0..<10).map { i in
            .init(id: "msg-\(i)", height: CGFloat(140 + (i % 4) * 70), estimate: 100, label: "Older \(i)")
        }
        model.prependAnchorID = AnyHashable("msg-10")
        model.items.insert(contentsOf: older, at: 1)
        model.prependRevision += 1

        let updated = try await settle(controller, ms: 200)
        // msg-10 moved from index 1 -> index 11.
        let afterFrame = try XCTUnwrap(updated.layoutAttributesForItem(at: IndexPath(item: 11, section: 0))?.frame)
        let afterScreenY = afterFrame.minY - updated.contentOffset.y
        XCTAssertEqual(
            afterScreenY, beforeScreenY, accuracy: 2.0,
            "Synchronous prepend must keep the visible anchor message pixel-locked under the header"
        )

        // Appending new streaming messages below must NOT pull the scrolled-up reader back to bottom.
        let scrolledOffset = updated.contentOffset.y
        model.items.append(.init(id: "msg-14", height: 420, estimate: 420, label: "New streaming reply"))
        let afterStream = try await settle(controller, ms: 150)
        XCTAssertEqual(
            afterStream.contentOffset.y, scrolledOffset, accuracy: 2.0,
            "Streaming appends below must never steal a scrolled-up reader's position"
        )
    }

    func testEarlyUpwardPrefetchTriggersWithinThreeViewportsAndChainsWithoutOverlap() async throws {
        let model = CollectionHarnessModel()
        model.viewportHeight = 500
        // Total height ~ 4,000pt (30 rows * 134pt) so we start well below the 1,375pt prefetch band.
        model.items = [.init(id: "chrome.history", height: 28, estimate: 28, isChrome: true, label: "History")]
            + (20..<50).map { i in
                .init(id: "msg-\(i)", height: 120, estimate: 120, label: "Message \(i)")
            }

        var nextBatchStart = 15
        var isLoading = false
        var overlaps = 0
        model.onLoadOlder = { [weak model] in
            guard let model, nextBatchStart >= 0 else { return }
            if isLoading { overlaps += 1; return }
            isLoading = true
            let start = nextBatchStart
            nextBatchStart -= 5
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(25))
                let batch = (start..<(start + 5)).map { i in
                    CollectionHarnessModel.RowItem(id: "msg-\(i)", height: 120, estimate: 120, label: "Older \(i)")
                }
                model.prependAnchorID = AnyHashable(model.items[1].id)
                model.items.insert(contentsOf: batch, at: 1)
                model.prependRevision += 1
                isLoading = false
            }
        }

        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        assertAtBottom(cv)
        XCTAssertEqual(model.loadOlderCalls, 0)

        // Scroll upward to y = 1,100 (inside 2.75 * 500 = 1,375pt early prefetch band, well before top!).
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: 1_800), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        XCTAssertEqual(model.loadOlderCalls, 0, "Above prefetch band (1,800 > 1,375) must not prefetch yet")

        cv.setContentOffset(CGPoint(x: 0, y: 1_100), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)

        try await Task.sleep(for: .milliseconds(350))
        controller.view.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(model.loadOlderCalls, 1, "Entering 2.75x viewport band while scrolling up must trigger early prefetch")
        XCTAssertEqual(overlaps, 0, "Prefetch must never fire overlapping loads")
        XCTAssertGreaterThan(model.items.count, 31, "Prepend batch must splice seamlessly into transcript")
    }

    func testStreamingFollowUnfollowJumpAndSendToTopWorkCleanlyInCollectionView() async throws {
        let model = CollectionHarnessModel()
        model.viewportWidth = 393
        model.viewportHeight = 560
        model.items = [
            .init(id: "m0", height: 300, estimate: 300, label: "Msg 0"),
            .init(id: "m1", height: 480, estimate: 480, label: "Msg 1"),
            .init(id: "m2", height: 320, estimate: 320, label: "Msg 2"),
        ]
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        assertAtBottom(cv)

        // 1. Streaming in-place growth follows bottom automatically.
        model.items[2].height = 460
        model.items[2].revision += 1
        assertAtBottom(try await settle(controller, ms: 160))

        // 2. Keyboard resize (viewport shrinks -> grows) keeps bottom pinned.
        model.viewportHeight = 280
        assertAtBottom(try await settle(controller, ms: 160))
        model.viewportHeight = 560
        assertAtBottom(try await settle(controller, ms: 160))

        // 3. Upward user drag disengages auto-follow immediately.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let scrolledUpY = max(0, cv.contentOffset.y - 260)
        cv.setContentOffset(CGPoint(x: 0, y: scrolledUpY), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 120)

        model.items[2].height = 540
        model.items[2].revision += 1
        let afterUnfollowedStream = try await settle(controller, ms: 160)
        XCTAssertEqual(afterUnfollowedStream.contentOffset.y, scrolledUpY, accuracy: 3,
                       "Disengaged upward scroll must stay pinned across streaming updates")

        // 4. Explicit scrollRequest ("Latest") returns to bottom.
        model.scrollRequest += 1
        assertAtBottom(try await settle(controller, ms: 160))

        // 5. Send-to-top reserves trailing space, pins prompt near top, and collapses once reply fills viewport.
        let baselineHeight = cv.contentSize.height
        model.items.append(.init(id: "prompt-new", height: 64, estimate: 64, label: "New Prompt"))
        model.sendPromptAnchorID = AnyHashable("prompt-new")
        model.sendPromptWasEmpty = false
        model.sendPromptNonce += 1
        let afterSend = try await settle(controller, ms: 480)
        XCTAssertGreaterThan(afterSend.contentSize.height, baselineHeight + 180,
                             "Send stage must reserve trailing answer space")
        XCTAssertGreaterThan(afterSend.contentOffset.y, baselineHeight - 90,
                             "Newly sent prompt must scroll to the top of the viewport")

        model.items.append(.init(id: "reply-new", height: 680, estimate: 680, label: "Full Reply"))
        let afterFill = try await settle(controller, ms: 200)
        assertAtBottom(afterFill)

        // 6. Jump-to-turn centers target message m0.
        model.scrollToTargetID = AnyHashable("m0")
        model.scrollToTargetNonce += 1
        let afterJump = try await settle(controller, ms: 350)
        XCTAssertLessThan(afterJump.contentOffset.y, 200, "Jump-to-turn must scroll up to target message m0")
    }

    func testUnfoldedDuoWidthSlideAndReasoningDisclosureStayStableDuringStreaming() async throws {
        final class LiveDisclosureModel: ObservableObject {
            @Published var width: CGFloat = 663
            @Published var tick: Int = 0
        }
        let remote = CantripRemoteModel()
        let base = Date().timeIntervalSince1970 - 20
        func makeMsg(tick: Int) throws -> CantripRemoteMessage {
            let dict: [String: Any] = [
                "id": "m-duo-stream",
                "role": "assistant",
                "text": "Streaming tick \(tick) with **markdown** and `code`.",
                "thinking": "",
                "createdAt": base,
                "reasoning": [
                    ["number": 1, "title": "Inspecting layout tick \(tick)", "text": "Checking UICollectionView virtualization.", "timestamp": base + 1],
                ],
                "activities": [
                    ["id": "a1", "title": "Run tests", "toolName": "bash", "state": "running", "startedAt": base + 2],
                ],
            ]
            return try JSONDecoder().decode(CantripRemoteMessage.self, from: JSONSerialization.data(withJSONObject: dict))
        }

        struct DuoStreamingHarness: View {
            @ObservedObject var state: LiveDisclosureModel
            let remote: CantripRemoteModel
            let makeMessage: (Int) -> CantripRemoteMessage

            var body: some View {
                let msg = makeMessage(state.tick)
                let activity = CantripTurnActivityModel.make(
                    message: msg, sessionID: "s-duo", foldedConsultations: [], streaming: true, isLocalPrivate: false
                )
                CantripTranscriptCollectionView(
                    rows: [
                        CantripTranscriptRow(id: AnyHashable("u1"), revision: 1, estimatedHeight: 60) {
                            Text("Run full verification on Duo").frame(maxWidth: .infinity, alignment: .leading)
                        },
                        CantripTranscriptRow(id: AnyHashable("m-duo-stream"), revision: state.tick, estimatedHeight: 160) {
                            CantripInlineTurnReasoningDisclosure(
                                message: msg,
                                sessionID: "s-duo",
                                remote: remote,
                                streaming: true,
                                activityModel: activity,
                                initiallyExpanded: true
                            )
                        },
                    ],
                    horizontalMargin: state.width >= 620 ? 20 : 0
                )
                .frame(width: state.width, height: 600)
            }
        }

        let liveModel = LiveDisclosureModel()
        let fallbackMsg = try makeMsg(tick: 0)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: DuoStreamingHarness(state: liveModel, remote: remote) { tick in
            (try? makeMsg(tick: tick)) ?? fallbackMsg
        })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 669)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        _ = try await settle(controller, ms: 200)
        // Simulate unfolded iPhone Duo sidebar retracting 663 -> 807 -> 951 while streaming ticks arrive.
        for (i, w) in [CGFloat(735), 807, 879, 951].enumerated() {
            liveModel.width = w
            liveModel.tick = i + 1
            let cv = try await settle(controller, ms: 80)
            XCTAssertEqual(cv.bounds.width, w, accuracy: 2)
            assertAtBottom(cv)
        }
    }

    func testPrewarmMessagesPopulatesRichTextCacheOffMainThread() async {
        let token = UUID().uuidString
        let markdown = "Checking **pre-warmed older page \(token)** with `UICollectionView` cache hit."
        let style = CantripRichText.Style(size: CantripRichText.currentBodyPointSize)
        let isDark = CantripRichText.currentAppearanceIsDark

        XCTAssertNil(CantripRichText.cachedAttributed(markdown, style: style, isDark: isDark, messageID: "pre-\(token)"))
        await CantripRichText.prewarmMessages(
            [(id: "pre-\(token)", text: markdown)],
            style: style,
            tableStyle: CantripRichText.Style(size: CantripRichText.currentTablePointSize),
            isDark: isDark
        )
        XCTAssertNotNil(
            CantripRichText.cachedAttributed(markdown, style: style, isDark: isDark, messageID: "pre-\(token)"),
            "Older page Markdown must be pre-parsed into CantripRichText cache off the main thread before splicing"
        )
    }

    func testSelfSizingPrependedRowAboveViewportCompensatesOffsetWithoutVisualJump() async throws {
        let model = CollectionHarnessModel()
        model.viewportHeight = 500
        model.items = [
            .init(id: "chrome.history", height: 28, estimate: 28, isChrome: true, label: "History"),
            .init(id: "msg-10", height: 180, estimate: 180, label: "Message 10"),
            .init(id: "msg-11", height: 220, estimate: 220, label: "Message 11"),
            .init(id: "msg-12", height: 240, estimate: 240, label: "Message 12"),
            .init(id: "msg-13", height: 240, estimate: 240, label: "Message 13"),
        ]
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        // Scroll up to read msg-11 near the top of the viewport.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let msg11Start = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))?.frame.minY)
        cv.setContentOffset(CGPoint(x: 0, y: msg11Start), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 120)

        let beforeFrame11 = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: 2, section: 0))?.frame)
        let beforeScreenY11 = beforeFrame11.minY - cv.contentOffset.y

        // Simulate streaming growth strictly above the reader (msg-10 grows by +160pt while off-screen/above).
        model.items[1].height = 340
        model.items[1].revision += 1
        // Also prepend 6 older items whose real heights (310pt) differ dramatically from their initial estimates (90pt).
        let older = (4..<10).map { i in
            CollectionHarnessModel.RowItem(id: "msg-\(i)", height: 310, estimate: 90, label: "Older \(i)")
        }
        model.prependAnchorID = AnyHashable("msg-11")
        model.items.insert(contentsOf: older, at: 1)
        model.prependRevision += 1

        let updated = try await settle(controller, ms: 200)
        // msg-11 moved from index 2 -> index 8.
        let afterFrame11 = try XCTUnwrap(updated.layoutAttributesForItem(at: IndexPath(item: 8, section: 0))?.frame)
        let afterScreenY11 = afterFrame11.minY - updated.contentOffset.y
        XCTAssertEqual(
            afterScreenY11, beforeScreenY11, accuracy: 2.0,
            "Visible message must remain pixel-locked even when prepended rows have wildly different actual vs estimated heights"
        )
    }

    func testPrependDuringActiveDragKeepsReadingAnchorAndPanTrackingIntact() async throws {
        let model = CollectionHarnessModel()
        model.viewportHeight = 500
        model.items = [
            .init(id: "chrome.history", height: 28, estimate: 28, isChrome: true, label: "History"),
        ] + (10..<22).map { i in
            .init(id: "msg-\(i)", height: 140, estimate: 140, label: "Message \(i)")
        }
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller)
        // Begin dragging upward into the early prefetch band.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        _ = try await settle(controller, ms: 80)

        let anchorFrameBefore = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: 3, section: 0))?.frame)
        let screenYBefore = anchorFrameBefore.minY - cv.contentOffset.y

        // Prepend arrives mid-drag (before scrollViewDidEndDragging!).
        let older = (0..<10).map { i in
            CollectionHarnessModel.RowItem(id: "msg-\(i)", height: 150, estimate: 150, label: "Older \(i)")
        }
        model.prependAnchorID = AnyHashable("msg-12")
        model.items.insert(contentsOf: older, at: 1)
        model.prependRevision += 1

        let midDrag = try await settle(controller, ms: 160)
        // msg-12 moved from index 3 -> index 13.
        let anchorFrameAfter = try XCTUnwrap(midDrag.layoutAttributesForItem(at: IndexPath(item: 13, section: 0))?.frame)
        let screenYAfter = anchorFrameAfter.minY - midDrag.contentOffset.y
        XCTAssertEqual(screenYAfter, screenYBefore, accuracy: 2.0,
                       "Prepending while finger is dragging must keep visible anchor pixel-locked")
        XCTAssertGreaterThan(midDrag.contentOffset.y, 1_500,
                             "Content offset must shift synchronously by the exact inserted height")
        cv.delegate?.scrollViewDidEndDragging?(midDrag, willDecelerate: false)
    }

    func testRenderKeyDetectsEqualLengthMutationsAndRebindsVisibleCell() async throws {
        final class MutationModel: ObservableObject {
            @Published var payload: String = "AAAA"
            @Published var renderCount: Int = 0
        }
        struct MutationHarness: View {
            @ObservedObject var state: MutationModel
            var body: some View {
                CantripTranscriptCollectionView(
                    rows: [
                        CantripTranscriptRow(
                            id: AnyHashable("mut-1"),
                            revision: 42, // Deliberately unchanged hash!
                            renderKey: CantripTranscriptRenderKey(state.payload),
                            estimatedHeight: 80
                        ) {
                            let _ = { state.renderCount += 1 }()
                            Text(state.payload).frame(maxWidth: .infinity).frame(height: 80)
                        }
                    ]
                )
                .frame(width: 393, height: 400)
            }
        }
        let state = MutationModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: MutationHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 400)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        _ = try await settle(controller, ms: 160)
        let initialRenders = state.renderCount
        XCTAssertGreaterThan(initialRenders, 0)

        // Mutate payload to equal-length different string while numeric `revision` stays 42:
        state.payload = "BBBB"
        _ = try await settle(controller, ms: 160)
        XCTAssertGreaterThan(
            state.renderCount, initialRenders,
            "Exact Equatable renderKey must trigger visible cell rebind even on equal-length / same-hash mutations"
        )
    }

    func testScrolledUpWidthTransitionPreservesVisibleAnchorScreenY() async throws {
        final class WidthAnchorModel: ObservableObject {
            @Published var width: CGFloat = 393
        }
        let longText = String(repeating: "Wrapped transcript paragraph testing Duo fold and unfold width transitions. ", count: 14)
        struct WidthAnchorHarness: View {
            @ObservedObject var state: WidthAnchorModel
            let text: String
            var body: some View {
                CantripTranscriptCollectionView(
                    rows: (0..<20).map { i in
                        CantripTranscriptRow(
                            id: AnyHashable("w-\(i)"),
                            revision: 1,
                            estimatedHeight: 140
                        ) {
                            Text("Row \(i): \(text)")
                                .font(.body)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                )
                .frame(width: state.width, height: 500)
            }
        }
        let state = WidthAnchorModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: WidthAnchorHarness(state: state, text: longText))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 951, height: 600)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let cv = try await settle(controller, ms: 220)
        // Scroll up into the middle of the transcript and let visible cells settle their real heights.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let midFrame = try XCTUnwrap(cv.layoutAttributesForItem(at: IndexPath(item: 8, section: 0))?.frame)
        cv.setContentOffset(CGPoint(x: 0, y: midFrame.minY), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 200)

        // Identify the actual top-most visible row after self-sizing settles.
        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let anchorPath = try XCTUnwrap(
            cv.indexPathsForVisibleItems
                .sorted { $0.item < $1.item }
                .first { (cv.layoutAttributesForItem(at: $0)?.frame.maxY ?? 0) > visibleTop + 1 }
        )
        let beforeFrame = try XCTUnwrap(cv.layoutAttributesForItem(at: anchorPath)?.frame)
        let beforeScreenY = beforeFrame.minY - cv.contentOffset.y

        for nextWidth: CGFloat in [663, 951, 393] {
            state.width = nextWidth
            let resized = try await settle(controller, ms: 160)
            let afterFrame = try XCTUnwrap(resized.layoutAttributesForItem(at: anchorPath)?.frame)
            let afterScreenY = afterFrame.minY - resized.contentOffset.y
            XCTAssertEqual(
                afterScreenY, beforeScreenY, accuracy: 4.0,
                "Scrolled-up top visible anchor row \(anchorPath.item) must stay pinned at its screen Y across width transition to \(nextWidth)pt"
            )
        }
    }

    func testStreamingMarkdownPast512BytesAppendsDownwardWithoutPushUpOrBounceWhileDraggingAndParked() async throws {
        final class StreamingMarkdownModel: ObservableObject {
            @Published var markdown: String
            @Published var revision: Int = 0
            init(markdown: String) { self.markdown = markdown }
        }
        struct StreamingMarkdownHarness: View {
            @ObservedObject var state: StreamingMarkdownModel
            var body: some View {
                CantripTranscriptCollectionView(
                    rows: [
                        CantripTranscriptRow(id: AnyHashable("u1"), revision: 1, estimatedHeight: 60) {
                            Text("Explain the scrolling architecture in detail.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: 60)
                        },
                        CantripTranscriptRow(id: AnyHashable("a0"), revision: 1, estimatedHeight: 360) {
                            Text("Earlier response context occupying the upper part of the conversation.")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: 360)
                        },
                        CantripTranscriptRow(
                            id: AnyHashable("a-live"),
                            revision: state.revision,
                            renderKey: CantripTranscriptRenderKey(state.markdown),
                            estimatedHeight: 220
                        ) {
                            CantripMarkdownText(
                                markdown: state.markdown,
                                size: .body,
                                messageID: "a-live",
                                streaming: true
                            )
                            .frame(maxWidth: .infinity, alignment: .leading)
                        },
                    ]
                )
                .frame(width: 393, height: 500)
            }
        }

        CantripRichText.clearCaches()
        defer { CantripRichText.clearCaches() }

        let initial = """
        ## Scrolling Architecture

        - **Virtualization:** Only visible cells mount inside `UICollectionView`.
        - **Prepend anchoring:** Shifts `bounds.origin.y` synchronously in the same CoreAnimation commit.
        - **Markdown stability:** Keeps already-parsed rich prefixes while new tokens stream in at the tail so line height never reverts to plain fallback text.
        """
        XCTAssertLessThan(initial.utf8.count, CantripRichText.asyncParseThresholdBytes)

        let state = StreamingMarkdownModel(markdown: initial)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: StreamingMarkdownHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 560)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let cv = try await settle(controller, ms: 220)
        assertAtBottom(cv)
        let startBottomY = cv.contentOffset.y

        // Phase A: User touches screen and nudges slightly UP (10pt) while streaming crosses 512 bytes.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let draggedY = max(0, startBottomY - 10)
        cv.setContentOffset(CGPoint(x: 0, y: draggedY), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)

        let startHeight = cv.contentSize.height
        var previousHeight = startHeight
        for tick in 1...5 {
            state.markdown += "\n\n### Streaming chunk \(tick)\n- Appending **rich token \(tick)** with `code_\(tick)` cleanly downward below the reader's current viewport."
            state.revision += 1
            let liveCV = try await settle(controller, ms: 90)
            XCTAssertEqual(
                liveCV.contentOffset.y, draggedY, accuracy: 1.0,
                "Active drag tick \(tick) must NEVER push visible text up or yank offset"
            )
            XCTAssertGreaterThanOrEqual(
                liveCV.contentSize.height, previousHeight - 1.0,
                "Streaming past 512 bytes on tick \(tick) must grow monotonically without plainFallback height bounce"
            )
            previousHeight = liveCV.contentSize.height
        }
        XCTAssertGreaterThan(state.markdown.utf8.count, CantripRichText.asyncParseThresholdBytes)

        // Phase B: User lifts finger right after that modest 10pt upward drag -> stays parked while more tokens stream!
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        let parkedY = cv.contentOffset.y
        for tick in 6...10 {
            state.markdown += "\n\nParagraph \(tick): Additional **streamed explanation** appending strictly downward below the viewport without bouncing or stealing reading position."
            state.revision += 1
            let liveCV = try await settle(controller, ms: 90)
            XCTAssertEqual(
                liveCV.contentOffset.y, parkedY, accuracy: 1.0,
                "Parked reader tick \(tick) must stay rock-steady (text appends downward, never pushes up)"
            )
            XCTAssertGreaterThanOrEqual(
                liveCV.contentSize.height, previousHeight - 1.0,
                "Parked streaming tick \(tick) must never bounce height downward"
            )
            previousHeight = liveCV.contentSize.height
        }
        XCTAssertGreaterThan(state.markdown.utf8.count, CantripRichText.asyncParseThresholdBytes * 2)
        XCTAssertGreaterThan(cv.contentSize.height, startHeight + 250,
                             "Streamed Markdown must actually grow substantially downward while viewport stayed locked")

        // Phase C: User intentionally scrolls all the way back to bottom -> resumes smooth bottom follow.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let bottomTarget = maxOffsetY(of: cv)
        cv.setContentOffset(CGPoint(x: 0, y: bottomTarget), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 80)

        state.markdown += "\n\nFinal **closing paragraph** appended while parked at the bottom."
        state.revision += 1
        let finalCV = try await settle(controller, ms: 160)
        assertAtBottom(finalCV)
    }

    func testBottomFollowStateReengagesAfterScrollUpAndBackDownWithRubberBandAndSingleGesture() {
        let minY: CGFloat = 0
        let maxY: CGFloat = 1_000

        // 1. Scroll up slightly (80pt) -> disengages; scroll back down with bottom rubber-band overscroll
        //    rebound (maxY + 35 -> maxY + 12 -> maxY) -> MUST re-engage and NOT re-latch upward!
        var state = CantripTranscriptBottomFollowState()
        XCTAssertTrue(state.followsBottom)

        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 1_000, currentOffsetY: 920, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertFalse(state.followsBottom, "Scrolling up 80pt must disengage follow and show Latest")
        state.finishUserScroll(currentOffsetY: 920, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertFalse(state.followsBottom, "Settling 80pt above bottom after upward drag stays disengaged")

        // Drag/flick downward all the way to bottom and overshoot by +35pt into rubber-band bounce.
        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 920, currentOffsetY: 985, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertTrue(state.followsBottom, "Scrolling down within 24pt of bottom re-engages live")
        _ = state.handleScrollTick(previousOffsetY: 985, currentOffsetY: 1_035, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertTrue(state.followsBottom)
        // Spring rebounds back from 1035 -> 1012 -> 1000 (currentY < prevY, but rebounding from bottom overscroll!).
        let rebound1 = state.handleScrollTick(previousOffsetY: 1_035, currentOffsetY: 1_012, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        let rebound2 = state.handleScrollTick(previousOffsetY: 1_012, currentOffsetY: 1_000, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertFalse(rebound1, "Bottom rubber-band rebound must NOT be classified as upward scroll")
        XCTAssertFalse(rebound2, "Final bottom rubber-band rebound frame must NOT be classified as upward scroll")
        XCTAssertTrue(state.followsBottom)
        state.finishUserScroll(currentOffsetY: 1_000, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertTrue(state.followsBottom, "Settling at bottom after rubber-band bounce must keep followsBottom=true")

        // 2. Single continuous gesture: scroll up 120pt then right back down to bottom without lifting finger.
        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 1_000, currentOffsetY: 880, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertFalse(state.followsBottom)
        _ = state.handleScrollTick(previousOffsetY: 880, currentOffsetY: 998, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertTrue(state.followsBottom, "Reversing downward to bottom in same gesture clears upward latch")
        state.finishUserScroll(currentOffsetY: 998, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertTrue(state.followsBottom)

        // 3. Soft downward deceleration landing 28pt from bottom (<= 36pt settled threshold) re-engages.
        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 1_000, currentOffsetY: 700, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        state.finishUserScroll(currentOffsetY: 700, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertFalse(state.followsBottom)

        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 700, currentOffsetY: 972, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        state.finishUserScroll(currentOffsetY: 972, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertTrue(state.followsBottom, "Scrolling down to rest within 36pt of bottom must hide Latest")

        // 4. Modest upward scroll (10pt above bottom) during streaming stays disengaged at rest.
        state.beginUserDrag()
        _ = state.handleScrollTick(previousOffsetY: 1_000, currentOffsetY: 990, minOffsetY: minY, maxOffsetY: maxY, isUserActive: true)
        XCTAssertFalse(state.followsBottom)
        state.finishUserScroll(currentOffsetY: 990, minOffsetY: minY, maxOffsetY: maxY)
        XCTAssertFalse(state.followsBottom, "Intentional upward nudge of 10pt must stay disengaged so streaming won't yank")

        // 5. Prefetch policy also ignores bottom rubber-band rebound.
        XCTAssertFalse(CantripTranscriptPrefetchPolicy.isReadingHistory(
            was: false, previousOffsetY: 1_030, currentOffsetY: 1_000, topInset: 0, distanceFromBottom: 0, userDriven: true
        ))
    }

    func testScrollUpSlightlyThenBackDownWithRubberBandHidesLatestAndResumesFollow() async throws {
        final class FollowTrackingModel: ObservableObject {
            @Published var items: [CollectionHarnessModel.RowItem] = (0..<12).map { i in
                .init(id: "row-\(i)", height: 140, estimate: 140, label: "Message \(i)")
            }
            var followStates: [Bool] = []
        }
        struct FollowTrackingHarness: View {
            @ObservedObject var state: FollowTrackingModel
            var body: some View {
                CantripTranscriptCollectionView(
                    rows: state.items.map { item in
                        CantripTranscriptRow(
                            id: AnyHashable(item.id),
                            revision: item.revision,
                            estimatedHeight: item.estimate
                        ) {
                            Text(item.label)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: item.height)
                        }
                    },
                    onFollowStateChanged: { following in
                        state.followStates.append(following)
                    }
                )
                .frame(width: 393, height: 500)
            }
        }

        let state = FollowTrackingModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: FollowTrackingHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 560)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let cv = try await settle(controller, ms: 220)
        assertAtBottom(cv)
        let bottomY = maxOffsetY(of: cv)

        // 1. Scroll up a little bit (90pt) -> Latest button appears (`following == false`).
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: bottomY - 90), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 120)
        XCTAssertEqual(state.followStates.last, false, "Scrolling up slightly must show Latest button")

        // 2. Scroll all the way back down with realistic rubber-band overscroll (+32pt) and rebound to bottom!
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: bottomY + 32), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: bottomY + 12), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.setContentOffset(CGPoint(x: 0, y: bottomY), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: true)
        cv.delegate?.scrollViewDidEndDecelerating?(cv)
        _ = try await settle(controller, ms: 120)
        XCTAssertEqual(state.followStates.last, true, "Scrolling all the way back down with rubber-band rebound must hide Latest button")

        // 3. Subsequent streaming growth automatically follows the bottom again!
        state.items[11].height = 280
        state.items[11].revision += 1
        assertAtBottom(try await settle(controller, ms: 160))
    }

    func testTurnViewSuppressesInlineThinkingMascotByDefaultAndAllowsStandaloneDirectLocal() throws {
        let remote = CantripRemoteModel(urlSession: URLSession(configuration: .ephemeral))
        let streamingEmpty = ChatTurn(role: .assistant, text: "", streaming: true, executionLane: .cantrip)

        XCTAssertFalse(
            TurnView.shouldShowInlineThinkingIndicator(
                turn: streamingEmpty,
                liveText: "",
                showsWork: false,
                hasApps: false,
                hasSubagents: false,
                allowsInlineIndicator: false
            ),
            "ChatView and MacHomeChatView already show the single bottom activity-bar mascot"
        )
        XCTAssertTrue(
            TurnView.shouldShowInlineThinkingIndicator(
                turn: streamingEmpty,
                liveText: "",
                showsWork: false,
                hasApps: false,
                hasSubagents: false,
                allowsInlineIndicator: true
            ),
            "Standalone surfaces without a bottom mascot bar (Mac Direct Local) keep the inline mascot"
        )

        let defaultTurn = TurnView(turn: streamingEmpty, remote: remote, cantripSessionID: "tab-1")
        let standaloneTurn = TurnView(
            turn: streamingEmpty,
            remote: remote,
            cantripSessionID: "tab-1",
            showsInlineThinkingIndicator: true
        )
        XCTAssertNotEqual(defaultTurn, standaloneTurn)

        let defaultHost = UIHostingController(rootView: defaultTurn)
        let standaloneHost = UIHostingController(rootView: standaloneTurn)
        let defaultHeight = defaultHost.sizeThatFits(in: CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)).height
        let standaloneHeight = standaloneHost.sizeThatFits(in: CGSize(width: 393, height: CGFloat.greatestFiniteMagnitude)).height
        XCTAssertGreaterThan(
            standaloneHeight - defaultHeight,
            16,
            "Default TurnView must omit the duplicate 22pt upper ThinkingView while standalone Direct Local renders it"
        )
    }

    func testSelfSizingPolicyCompensatesColdTopCellsAboveMeasuredContentWithoutHeightCap() {
        // 1. Cold unmeasured cell entering from top while scrolling upward with measured rows below:
        //    even when oldFrame.maxY is 320pt below visibleTopY (far past old 160pt cap), MUST compensate upward!
        let largeTopAdj = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
            oldFrame: CGRect(x: 16, y: 900, width: 361, height: 420),
            heightDelta: 260,
            currentOffsetY: 1_000,
            minOffsetY: 0,
            maxOffsetYAfterResize: 1_660,
            visibleTopY: 1_000,
            isUserActivelyScrolling: true,
            followsBottom: false,
            isHoldingPromptAtTop: false,
            isScrollingUpward: true,
            wasAlreadyMeasured: false,
            hasMeasuredContentBelow: true
        )
        XCTAssertEqual(largeTopAdj, 260, accuracy: 0.5)

        // 2. Cold unmeasured cell that jumped wholly into top half during a fast upward flick:
        //    because measured content sits below it, still compensates upward so lower rows stay locked!
        let fastFlickTopAdj = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
            oldFrame: CGRect(x: 16, y: 1_020, width: 361, height: 120),
            heightDelta: 240,
            currentOffsetY: 1_000,
            minOffsetY: 0,
            maxOffsetYAfterResize: 1_640,
            visibleTopY: 1_000,
            isUserActivelyScrolling: true,
            followsBottom: false,
            isHoldingPromptAtTop: false,
            isScrollingUpward: true,
            wasAlreadyMeasured: false,
            hasMeasuredContentBelow: true
        )
        XCTAssertEqual(fastFlickTopAdj, 240, accuracy: 0.5)

        // 3. Live streaming tail cell (`hasMeasuredContentBelow == false`) while dragging or parked:
        //    MUST return 0 so streaming text appends cleanly downward with 0pt viewport drift.
        let streamingTailAdj = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
            oldFrame: CGRect(x: 16, y: 1_200, width: 361, height: 220),
            heightDelta: 180,
            currentOffsetY: 1_000,
            minOffsetY: 0,
            maxOffsetYAfterResize: 1_580,
            visibleTopY: 1_000,
            isUserActivelyScrolling: true,
            followsBottom: false,
            isHoldingPromptAtTop: false,
            isScrollingUpward: true,
            wasAlreadyMeasured: true,
            hasMeasuredContentBelow: false
        )
        XCTAssertEqual(streamingTailAdj, 0, accuracy: 0.01)

        // 4. Downward scroll (`isScrollingUpward == false`): bottom-entering cell grows purely downward.
        let downwardAdj = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
            oldFrame: CGRect(x: 16, y: 1_300, width: 361, height: 120),
            heightDelta: 200,
            currentOffsetY: 1_000,
            minOffsetY: 0,
            maxOffsetYAfterResize: 1_600,
            visibleTopY: 1_000,
            isUserActivelyScrolling: true,
            followsBottom: false,
            isHoldingPromptAtTop: false,
            isScrollingUpward: false,
            wasAlreadyMeasured: false,
            hasMeasuredContentBelow: true
        )
        XCTAssertEqual(downwardAdj, 0, accuracy: 0.01)

        // 5. Shrinking cell near top clamps so offset never goes below minOffsetY.
        let clampedShrink = CantripTranscriptSelfSizingPolicy.offsetAdjustment(
            oldFrame: CGRect(x: 16, y: 10, width: 361, height: 300),
            heightDelta: -220,
            currentOffsetY: 80,
            minOffsetY: 0,
            maxOffsetYAfterResize: 800,
            visibleTopY: 80,
            isUserActivelyScrolling: true,
            followsBottom: false,
            isHoldingPromptAtTop: false,
            isScrollingUpward: true,
            wasAlreadyMeasured: false,
            hasMeasuredContentBelow: true
        )
        XCTAssertEqual(clampedShrink, -80, accuracy: 0.5)
    }

    func testTabEntryImmediateUpwardScrollThroughColdVariableHeightCellsNeverSnapsBackToBottom() async throws {
        final class ColdTabModel: ObservableObject {
            @Published var items: [CollectionHarnessModel.RowItem] = (0..<24).map { i in
                // Wildly mismatched cold estimates vs real heights (tall 340pt & short 65pt alternating)
                // reproducing real Markdown / card transcripts on fresh tab entry.
                let realHeight: CGFloat = (i % 2 == 0) ? 340 : 65
                let estimate: CGFloat = (i % 2 == 0) ? 105 : 210
                return .init(id: "cold-\(i)", height: realHeight, estimate: estimate, label: "Cold row \(i)")
            }
            var followStates: [Bool] = []
        }
        struct ColdTabHarness: View {
            @ObservedObject var state: ColdTabModel
            var body: some View {
                CantripTranscriptCollectionView(
                    rows: state.items.map { item in
                        CantripTranscriptRow(
                            id: AnyHashable(item.id),
                            revision: item.revision,
                            estimatedHeight: item.estimate
                        ) {
                            Text(item.label)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(height: item.height)
                        }
                    },
                    onFollowStateChanged: { following in
                        state.followStates.append(following)
                    }
                )
                .frame(width: 393, height: 500)
            }
        }

        let state = ColdTabModel()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: ColdTabHarness(state: state))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 560)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        let cv = try await settle(controller, ms: 200)
        assertAtBottom(cv)

        // Immediately start dragging upward just 18pt from the bottom (inside the old 24pt trap!)
        // and continue scrolling upward through cold unmeasured cells.
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let initialBottomY = maxOffsetY(of: cv)
        cv.setContentOffset(CGPoint(x: 0, y: initialBottomY - 18), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        cv.layoutIfNeeded()

        for step in 1...8 {
            let currentMax = maxOffsetY(of: cv)
            let distBefore = currentMax - cv.contentOffset.y
            // Pick the bottom-most currently visible row as our reference: as new unmeasured rows
            // enter above and self-size, this row's screen Y must shift purely by our upward drag
            // (never snapping downward toward the bottom!).
            let stepDelta: CGFloat = 110
            let nextY = max(0, cv.contentOffset.y - stepDelta)
            cv.setContentOffset(CGPoint(x: 0, y: nextY), animated: false)
            cv.delegate?.scrollViewDidScroll?(cv)
            cv.layoutIfNeeded()
            let distAfter = maxOffsetY(of: cv) - cv.contentOffset.y
            XCTAssertGreaterThanOrEqual(
                distAfter, distBefore + stepDelta - 6.0,
                "Step \(step): scrolling upward into cold unmeasured cells must progress monotonically away from bottom without snapping back"
            )
        }
        cv.delegate?.scrollViewDidEndDragging?(cv, willDecelerate: false)
        _ = try await settle(controller, ms: 160)

        XCTAssertEqual(
            state.followStates.last, false,
            "After scrolling up from tab entry through cold cells, follow state must stay false (never flipped back by layout compensation)"
        )
        XCTAssertGreaterThan(
            maxOffsetY(of: cv) - cv.contentOffset.y, 700,
            "Viewport must stay scrolled up after finger lifts and never snap back to the bottom message"
        )
    }

    func testTabEntryCachedToLiveGeneralReloadDuringActiveUpwardDragPreservesAnchorAndNeverSnapsToBottom() async throws {
        let model = CollectionHarnessModel()
        model.viewportHeight = 500
        model.items = (10..<22).map { i in
            .init(id: "msg-\(i)", height: 150, estimate: 150, label: "Cached \(i)")
        }
        let (window, controller) = try host(model)
        defer { window.isHidden = true }

        let cv = try await settle(controller, ms: 200)
        assertAtBottom(cv)

        // Immediately start scrolling upward right after entering the tab (finger still down).
        cv.delegate?.scrollViewWillBeginDragging?(cv)
        let targetStart = max(0, maxOffsetY(of: cv) - 420)
        cv.setContentOffset(CGPoint(x: 0, y: targetStart), animated: false)
        cv.delegate?.scrollViewDidScroll?(cv)
        _ = try await settle(controller, ms: 60)

        let visibleTop = cv.contentOffset.y + cv.adjustedContentInset.top
        let anchorPath = try XCTUnwrap(
            cv.indexPathsForVisibleItems
                .sorted { $0.item < $1.item }
                .first { (cv.layoutAttributesForItem(at: $0)?.frame.maxY ?? 0) > visibleTop + 1 }
        )
        let anchorID = model.items[anchorPath.item].id
        let beforeFrame = try XCTUnwrap(cv.layoutAttributesForItem(at: anchorPath)?.frame)
        let beforeScreenY = beforeFrame.minY - cv.contentOffset.y

        // Live HTTP hydration lands mid-drag with a non-prepend, non-tail-append structural diff
        // (inserts `chrome.history` at top AND replaces tail outbox row with confirmed server row)
        // which routes directly through `applyGeneralReload`.
        var hydrated = model.items
        hydrated.insert(.init(id: "chrome.history", height: 32, estimate: 32, isChrome: true, label: "Load older"), at: 0)
        hydrated.removeLast()
        hydrated.append(.init(id: "msg-21-server", height: 260, estimate: 160, label: "Hydrated tail"))
        model.items = hydrated

        let afterReload = try await settle(controller, ms: 160)
        let newAnchorIdx = try XCTUnwrap(model.items.firstIndex { $0.id == anchorID })
        let afterFrame = try XCTUnwrap(afterReload.layoutAttributesForItem(at: IndexPath(item: newAnchorIdx, section: 0))?.frame)
        let afterScreenY = afterFrame.minY - afterReload.contentOffset.y

        XCTAssertEqual(
            afterScreenY, beforeScreenY, accuracy: 2.0,
            "Cached-to-live general reload mid-drag right after tab entry must keep the visible anchor locked and never snap to bottom"
        )
        cv.delegate?.scrollViewDidEndDragging?(afterReload, willDecelerate: false)
    }

    func testRichTextHoldsBackTrailingPartialFenceLineWhileStreamingOnly() {
        for partial in ["`", "``", "~", "~~"] {
            XCTAssertEqual(
                CantripRichText.strippingHiddenProtocolFences("Working on it.\n\n\(partial)", streaming: true),
                "Working on it.",
                "Trailing \(partial) opening fence line must be held back while streaming"
            )
            XCTAssertEqual(
                CantripRichText.strippingHiddenProtocolFences("Working on it.\n\n\(partial)", streaming: false),
                "Working on it.\n\n\(partial)",
                "Non-streaming text ending in \(partial) must remain intact"
            )
        }
    }
}
