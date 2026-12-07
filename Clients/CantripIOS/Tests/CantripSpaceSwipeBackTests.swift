import SwiftUI
#if os(iOS)
import UIKit
import WebKit
#endif
import XCTest
@testable import Hermes

@MainActor
final class CantripSpaceSwipeBackTests: XCTestCase {
    func testLeadingEdgeBandRejectsInteriorHorizontalDrags() {
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        XCTAssertTrue(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 0, y: 300), in: bounds))
        XCTAssertTrue(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 16, y: 300), in: bounds))
        XCTAssertTrue(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 36, y: 300), in: bounds))

        // Interior drags (tables, sliders, maps, carousels) must never trigger swipe-back.
        XCTAssertFalse(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 37, y: 300), in: bounds))
        XCTAssertFalse(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 180, y: 300), in: bounds))
        XCTAssertFalse(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: -5, y: 300), in: bounds))
        XCTAssertFalse(CantripSpaceSwipeLogic.isInLeadingEdge(CGPoint(x: 10, y: 300), in: .zero))
    }

    func testSwipeDirectionRequiresRightwardHorizontalDominance() {
        XCTAssertTrue(CantripSpaceSwipeLogic.shouldBegin(
            translation: CGSize(width: 22, height: 4),
            velocity: CGPoint(x: 240, y: 20)
        ))
        // Vertical scroll near the leading edge must NOT hijack scrollView.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldBegin(
            translation: CGSize(width: 10, height: 28),
            velocity: CGPoint(x: 40, y: 320)
        ))
        // Leftward drag must not begin swipe-back.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldBegin(
            translation: CGSize(width: -30, height: 2),
            velocity: CGPoint(x: -260, y: 0)
        ))
        // Diagonal 45-degree drag is ambiguous; require clear horizontal dominance.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldBegin(
            translation: CGSize(width: 20, height: 20),
            velocity: CGPoint(x: 150, y: 150)
        ))
    }

    func testCompletionThresholdAndFinishDuration() {
        // Short pull cancels back cleanly.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldComplete(offset: 80, velocityX: 60, width: 400))
        // Drag past 30% completes.
        XCTAssertTrue(CantripSpaceSwipeLogic.shouldComplete(offset: 120, velocityX: 0, width: 400))
        // Brisk flick completes even on shorter drag.
        XCTAssertTrue(CantripSpaceSwipeLogic.shouldComplete(offset: 32, velocityX: 700, width: 400))
        // Tiny twitch at the edge with high noise velocity does not falsely dismiss.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldComplete(offset: 10, velocityX: 900, width: 400))
        // Unfolded Duo / iPad wide canvases cap the distance threshold at 180pt for one-handed reach.
        XCTAssertFalse(CantripSpaceSwipeLogic.shouldComplete(offset: 90, velocityX: 40, width: 951))
        XCTAssertTrue(CantripSpaceSwipeLogic.shouldComplete(offset: 185, velocityX: 0, width: 951))

        let fast = CantripSpaceSwipeLogic.finishDuration(offset: 160, width: 400, velocityX: 2400)
        let slow = CantripSpaceSwipeLogic.finishDuration(offset: 200, width: 400, velocityX: 0)
        XCTAssertEqual(fast, CantripSpaceSwipeLogic.minFinishDuration, accuracy: 0.001)
        XCTAssertEqual(slow, CantripSpaceSwipeLogic.maxFinishDuration * 0.5, accuracy: 0.001)
    }

    #if os(iOS)
    func testEdgePanRecognizerAttachesCooperatesWithWebViewAndDetachesOnDismiss() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let state = Box(true)

        struct Harness: View {
            let showSpace: Bool
            let onDismiss: () -> Void
            var body: some View {
                ZStack {
                    Color.black
                    if showSpace {
                        Color.blue
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .cantripSpaceSwipeBack(onDismissBySwipe: onDismiss)
                    }
                }
            }
        }

        let controller = UIHostingController(rootView: Harness(showSpace: true, onDismiss: {}))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: 466, height: 678))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(350))
        let recognizers = (window.gestureRecognizers ?? []).compactMap { $0 as? CantripSpaceEdgePanRecognizer }
        XCTAssertEqual(recognizers.count, 1, "Open Space overlay must install exactly one leading-edge pan recognizer")

        let gr = try XCTUnwrap(recognizers.first)
        XCTAssertTrue(gr.cancelsTouchesInView, "Must cancel WebView/SwiftUI touches when edge swipe begins")
        XCTAssertFalse(gr.delaysTouchesBegan, "Must never delay normal taps or WebView scrolls")

        // Verify WKWebView's scrollView pan gesture yields to our leading-edge pan recognizer.
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 466, height: 600))
        let delegate = try XCTUnwrap(gr.delegate)
        let webPanYields = delegate.gestureRecognizer?(
            gr,
            shouldBeRequiredToFailBy: webView.scrollView.panGestureRecognizer
        ) ?? false
        XCTAssertTrue(webPanYields, "WKWebView scrollView pan must wait for leading-edge swipe-back when touch starts on edge")
        let simultaneous = delegate.gestureRecognizer?(
            gr,
            shouldRecognizeSimultaneouslyWith: webView.scrollView.panGestureRecognizer
        ) ?? true
        XCTAssertFalse(simultaneous, "Edge swipe-back must not scroll WKWebView simultaneously")

        // Dismiss Space overlay -> recognizer must detach cleanly with zero leaks.
        state.value = false
        controller.rootView = Harness(showSpace: false, onDismiss: {})
        try await Task.sleep(for: .milliseconds(350))
        let remaining = (window.gestureRecognizers ?? []).compactMap { $0 as? CantripSpaceEdgePanRecognizer }
        XCTAssertEqual(remaining.count, 0, "Closing the Space must detach the leading-edge recognizer from the window")
    }

    func testModalSheetBlocksEdgeSwipeBack() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let root = UIViewController()
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: CGSize(width: 393, height: 852))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }

        let rootAnchor = UIView()
        root.view.addSubview(rootAnchor)
        XCTAssertFalse(CantripSpaceEdgePanRecognizer.hasModalAbove(rootAnchor, in: window))

        let sheet = UIViewController()
        let sheetAnchor = UIView()
        sheet.view.addSubview(sheetAnchor)
        root.present(sheet, animated: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(CantripSpaceEdgePanRecognizer.hasModalAbove(rootAnchor, in: window),
                      "Presented sheets/alerts above a Space must pause its leading-edge swipe-back")
        XCTAssertFalse(CantripSpaceEdgePanRecognizer.hasModalAbove(sheetAnchor, in: window),
                       "A Space hosted inside the topmost sheet (e.g. compact Inspector) must remain swipeable")

        let nestedAlert = UIViewController()
        sheet.present(nestedAlert, animated: false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(CantripSpaceEdgePanRecognizer.hasModalAbove(sheetAnchor, in: window),
                      "A modal presented above the topmost sheet must pause that sheet's Space swipe-back")
    }

    private final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }
    #endif
}
