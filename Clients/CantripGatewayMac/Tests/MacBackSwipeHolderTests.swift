import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// ChatView holds the back-swipe transition without observing it: a drag moves the tab through
/// the `cantripTabBackSwipe` modifier and never re-runs the view that owns the transition.
@MainActor
private final class HolderCounts {
    var held = 0
    var observed = 0
}

/// Holds the transition the way ChatView does.
private struct HeldHolder: View {
    @State var transition: CantripTabBackTransition
    let counts: HolderCounts

    var body: some View {
        let _ = { counts.held += 1 }()
        Color.clear
            .cantripTabBackSwipe(transition, isEnabled: true, isHomeReady: true, pop: {})
            .frame(width: 400, height: 300)
    }
}

/// Holds it the way ChatView did before.
private struct ObservingHolder: View {
    @StateObject var transition: CantripTabBackTransition
    let counts: HolderCounts

    var body: some View {
        let _ = { counts.observed += 1 }()
        Color.clear
            .cantripTabBackSwipe(transition, isEnabled: true, isHomeReady: true, pop: {})
            .frame(width: 400, height: 300)
    }
}

@MainActor
final class MacBackSwipeHolderTests: XCTestCase {
    private var windows: [NSWindow] = []

    override func tearDown() {
        windows.forEach { $0.close() }
        windows = []
        super.tearDown()
    }

    private func show<Content: View>(_ view: Content) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFront(nil)
        windows.append(window)
    }

    private func settle(_ seconds: TimeInterval = 0.3) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            windows.forEach { $0.layoutIfNeeded() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testADragMovesTheTabWithoutReRunningTheViewThatHoldsTheTransition() {
        let counts = HolderCounts()
        let held = CantripTabBackTransition()
        let observed = CantripTabBackTransition()
        show(HeldHolder(transition: held, counts: counts))
        show(ObservingHolder(transition: observed, counts: counts))
        settle(0.8)
        XCTAssertEqual(held.width, 400, "The modifier is installed and measuring")

        let heldBefore = counts.held
        let observedBefore = counts.observed
        for step in 1...20 {
            held.track(CGFloat(step) * 8)
            observed.track(CGFloat(step) * 8)
            settle(0.03)
        }
        XCTAssertEqual(held.offset, 160)
        XCTAssertEqual(held.phase, .tracking)
        XCTAssertEqual(counts.held, heldBefore, "No finger move re-runs the view that holds the transition")
        XCTAssertGreaterThanOrEqual(counts.observed - observedBefore, 10,
                                    "Observing it re-runs the holder as the finger moves")
    }
}
