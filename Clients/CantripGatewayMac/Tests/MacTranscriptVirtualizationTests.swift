import AppKit
import SwiftUI
import XCTest
@testable import Hermes

@MainActor
private final class MacVirtualizationModel: ObservableObject {
    struct Item: Identifiable {
        let id: String
        let text: String
        let copyTable: String?
        var minHeight: CGFloat
    }

    @Published var items: [Item]
    @Published var panelHeight: CGFloat = 0
    @Published var scrollRequest = 0
    @Published var sendPromptNonce = 0
    @Published var sendPromptAnchorID: AnyHashable? = nil
    @Published var sendPromptWasEmpty = false
    @Published var scrollToTargetID: AnyHashable? = nil
    @Published var scrollToTargetNonce = 0
    @Published var prependRevision = 0
    @Published var prependAnchorID: AnyHashable? = nil

    var loadOlderCalls = 0
    var returnedToBottomIdleCalls = 0
    var followStates: [Bool] = []

    init(count: Int, minHeight: CGFloat = 88) {
        self.items = (0..<count).map { idx in
            Item(
                id: "turn-\(idx)",
                text: "Message \(idx): Sample transcript content verifying virtualized macOS row mounting and NSTextView lifecycle.",
                copyTable: idx % 10 == 0 ? "ColA\tColB\nVal1\tVal2" : nil,
                minHeight: minHeight
            )
        }
    }
}

private struct MacVirtualizationHarness: View {
    @ObservedObject var model: MacVirtualizationModel

    var body: some View {
        VStack(spacing: 0) {
            CantripMacTranscriptView(
                rows: model.items.map { item in
                    let attr = NSMutableAttributedString(
                        string: item.text,
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 13),
                            .foregroundColor: NSColor.labelColor,
                        ]
                    )
                    if let range = item.text.range(of: "Sample") {
                        let nsRange = NSRange(range, in: item.text)
                        attr.addAttribute(.link, value: URL(string: "https://example.com/\(item.id)")!, range: nsRange)
                    }
                    return CantripTranscriptRow(
                        id: AnyHashable(item.id),
                        revision: item.text.hashValue ^ Int(item.minHeight),
                        estimatedHeight: item.minHeight
                    ) {
                        VStack(alignment: .leading, spacing: 4) {
                            CantripSelectableText(text: attr, copyTable: item.copyTable)
                        }
                        .frame(maxWidth: .infinity, minHeight: item.minHeight, alignment: .leading)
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
                loadOlder: { model.loadOlderCalls += 1 },
                onFollowStateChanged: { model.followStates.append($0) },
                onReturnedToBottomIdle: { model.returnedToBottomIdleCalls += 1 }
            )
            Color.clear.frame(height: model.panelHeight)
        }
        .frame(width: 640, height: 720)
    }
}

@MainActor
final class MacTranscriptVirtualizationTests: XCTestCase {
    private var window: NSWindow?

    override func tearDown() {
        window?.close()
        window = nil
        super.tearDown()
    }

    private func host(_ model: MacVirtualizationModel) throws -> (NSScrollView, CantripMacTranscriptDocumentView) {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 720),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: MacVirtualizationHarness(model: model))
        window.contentView = hosting
        window.orderFront(nil)
        self.window = window
        pumpRunLoop()
        let scroll = try XCTUnwrap(Self.findScrollView(in: hosting), "expected NSScrollView")
        let doc = try XCTUnwrap(scroll.documentView as? CantripMacTranscriptDocumentView,
                                "expected CantripMacTranscriptDocumentView")
        return (scroll, doc)
    }

    private func pumpRunLoop(passes: Int = 12) {
        for _ in 0..<passes {
            window?.layoutIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private static func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView, scroll.documentView is CantripMacTranscriptDocumentView {
            return scroll
        }
        return view.subviews.lazy.compactMap(findScrollView).first
    }

    private static func findTextViews(in view: NSView) -> [NSTextView] {
        var result: [NSTextView] = []
        if let tv = view as? NSTextView { result.append(tv) }
        for sub in view.subviews {
            result.append(contentsOf: findTextViews(in: sub))
        }
        return result
    }

    private func distanceFromBottom(_ scroll: NSScrollView) -> CGFloat {
        let docHeight = scroll.documentView?.frame.height ?? 0
        let clip = scroll.contentView.bounds
        let bottomInset = scroll.contentView.contentInsets.bottom
        return docHeight + bottomInset - clip.maxY
    }

    private func scrollTo(_ y: CGFloat, in scroll: NSScrollView) {
        let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentView.bounds.height)
        let clamped = min(max(0, y), maxY)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: clamped))
        scroll.reflectScrolledClipView(scroll.contentView)
        pumpRunLoop()
    }

    func testLargeTranscriptMountsBoundedRowsAndUnmountsOffscreenTextViews() throws {
        let model = MacVirtualizationModel(count: 260, minHeight: 88)
        let (scroll, doc) = try host(model)

        XCTAssertEqual(doc.totalRowCount, 260)
        XCTAssertLessThan(distanceFromBottom(scroll), 2, "opens pinned to latest message")
        XCTAssertGreaterThan(doc.mountedRowCount, 0)
        XCTAssertLessThan(doc.mountedRowCount, 45, "only visible + overscan rows should mount")
        XCTAssertLessThan(doc.liveTextViewCount, 45, "offscreen NSTextViews must not be mounted")
        XCTAssertTrue(doc.mountedRowIDs.contains(AnyHashable("turn-259")))
        XCTAssertFalse(doc.mountedRowIDs.contains(AnyHashable("turn-0")))

        // Scroll to top: top rows mount and bottom rows unmount.
        scrollTo(0, in: scroll)
        XCTAssertFalse(doc.isFollowingBottom)
        XCTAssertTrue(doc.mountedRowIDs.contains(AnyHashable("turn-0")))
        XCTAssertFalse(doc.mountedRowIDs.contains(AnyHashable("turn-259")))
        XCTAssertLessThan(doc.mountedRowCount, 45)
        XCTAssertLessThan(doc.liveTextViewCount, 45)

        // Scroll to middle: both ends unmount while middle rows mount.
        let midY = doc.frame.height / 2
        scrollTo(midY, in: scroll)
        XCTAssertFalse(doc.mountedRowIDs.contains(AnyHashable("turn-0")))
        XCTAssertFalse(doc.mountedRowIDs.contains(AnyHashable("turn-259")))
        XCTAssertLessThan(doc.mountedRowCount, 45)
        XCTAssertLessThan(doc.liveTextViewCount, 45)

        // Return to bottom via scrollRequest ("Latest"): bottom remounts, offscreen unmounts, idle callback fires.
        let idleBefore = model.returnedToBottomIdleCalls
        model.scrollRequest += 1
        pumpRunLoop()
        XCTAssertLessThan(distanceFromBottom(scroll), 2)
        XCTAssertTrue(doc.isFollowingBottom)
        XCTAssertTrue(doc.mountedRowIDs.contains(AnyHashable("turn-259")))
        XCTAssertFalse(doc.mountedRowIDs.contains(AnyHashable("turn-0")))
        XCTAssertLessThan(doc.mountedRowCount, 45)
        XCTAssertLessThan(doc.liveTextViewCount, 45)
        XCTAssertGreaterThan(model.returnedToBottomIdleCalls, idleBefore)
    }

    func testBottomFollowPanelResizeUpwardPrependJumpToTurnSendStageAndTextSelection() throws {
        let model = MacVirtualizationModel(count: 180, minHeight: 90)
        let (scroll, doc) = try host(model)
        XCTAssertLessThan(distanceFromBottom(scroll), 2)

        // Panel opening and closing below keeps bottom pinned while following.
        model.panelHeight = 280
        pumpRunLoop()
        XCTAssertLessThan(distanceFromBottom(scroll), 2, "panel opening below keeps latest visible")

        model.items.append(.init(id: "turn-180", text: "New streaming message", copyTable: nil, minHeight: 90))
        pumpRunLoop()
        XCTAssertLessThan(distanceFromBottom(scroll), 2, "new tail message keeps following")

        model.panelHeight = 0
        pumpRunLoop()
        XCTAssertLessThan(distanceFromBottom(scroll), 2)

        // Scroll up well above bottom: disengages follow, leaves reader in place on panel resize & tail append.
        scrollTo(600, in: scroll)
        XCTAssertFalse(doc.isFollowingBottom)
        let offsetWhileReading = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(distanceFromBottom(scroll), 500)

        model.panelHeight = 240
        pumpRunLoop()
        XCTAssertEqual(scroll.contentView.bounds.minY, offsetWhileReading, accuracy: 2,
                       "panel opening below must not yank a scrolled-up reader")
        model.panelHeight = 0
        pumpRunLoop()

        // Upward prepend preserves visual anchor position without jumping.
        let visibleBefore = doc.subviews
            .filter { $0.frame.maxY > scroll.contentView.bounds.minY + 1 }
            .min { $0.frame.minY < $1.frame.minY }
        let anchorView = try XCTUnwrap(visibleBefore)
        let visualYBefore = anchorView.frame.minY - scroll.contentView.bounds.minY
        let oldCount = model.items.count
        let prepended = (0..<40).map { idx in
            MacVirtualizationModel.Item(
                id: "older-\(idx)",
                text: "Older message \(idx) loaded from history.",
                copyTable: nil,
                minHeight: 90
            )
        }
        model.items.insert(contentsOf: prepended, at: 0)
        model.prependRevision += 1
        pumpRunLoop()
        XCTAssertEqual(doc.totalRowCount, oldCount + 40)
        XCTAssertFalse(doc.isFollowingBottom)
        // The exact same anchored hosting view stays mounted at the same screen-relative visual Y.
        let visualYAfter = anchorView.frame.minY - scroll.contentView.bounds.minY
        XCTAssertEqual(visualYAfter, visualYBefore, accuracy: 4,
                       "prepending older rows must preserve the anchored row's visual Y")
        XCTAssertLessThan(doc.mountedRowCount, 45)

        // Jump-to-turn brings an offscreen row into the mounted viewport.
        model.scrollToTargetID = AnyHashable("turn-120")
        model.scrollToTargetNonce += 1
        pumpRunLoop()
        XCTAssertTrue(doc.mountedRowIDs.contains(AnyHashable("turn-120")),
                      "jump-to-turn must mount and scroll to the target row")

        // Native NSTextView selection & Copy Table menu delegate remain intact on mounted rows.
        let mountedTextViews = Self.findTextViews(in: doc)
        XCTAssertFalse(mountedTextViews.isEmpty)
        for tv in mountedTextViews {
            XCTAssertTrue(tv.isSelectable, "mounted CantripTextView must stay selectable")
            XCTAssertFalse(tv.isEditable)
            XCTAssertNotNil(tv.delegate)
        }
        // Jump to a row with copyTable (turn-120 is divisible by 10) and verify Copy Table menu item.
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
        let hasCopyTable = mountedTextViews.contains { tv in
            let base = NSMenu(title: "Context")
            base.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
            let built = tv.delegate?.textView?(tv, menu: base, for: event, at: 0)
            return built?.items.contains { $0.title == "Copy Table" } == true
        }
        XCTAssertTrue(hasCopyTable, "Copy Table context menu must remain wired on mounted table cells")

        // Send-prompt staging adds a trailing spacer and anchors the newly sent prompt.
        let sentID = "sent-prompt-1"
        model.items.append(.init(id: sentID, text: "Fresh prompt", copyTable: nil, minHeight: 80))
        model.sendPromptAnchorID = AnyHashable(sentID)
        model.sendPromptWasEmpty = false
        model.sendPromptNonce += 1
        pumpRunLoop()
        XCTAssertGreaterThan(doc.sendStageSpacerHeight, 0, "send-prompt staging must allocate trailing spacer")
        XCTAssertTrue(doc.mountedRowIDs.contains(AnyHashable(sentID)))
    }
}
