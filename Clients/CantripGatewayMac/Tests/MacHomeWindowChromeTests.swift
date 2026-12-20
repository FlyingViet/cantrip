import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// The Home window's root is drawn again for every change it reads. Each pass used to set the
/// window's background colour, which makes AppKit redraw the whole window.
@MainActor
final class MacHomeWindowChromeTests: XCTestCase {
    private final class CountingWindow: NSWindow {
        var backgroundSets = 0
        var titleSets = 0

        override var backgroundColor: NSColor! {
            get { super.backgroundColor }
            set {
                backgroundSets += 1
                super.backgroundColor = newValue
            }
        }

        override var title: String {
            get { super.title }
            set {
                titleSets += 1
                super.title = newValue
            }
        }
    }

    private func makeWindow() -> CountingWindow {
        let window = CountingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }

    /// What the window's root hands over on every pass: a new `NSColor` from the same theme colour.
    private func canvas(_ scheme: ColorScheme = .dark) -> NSColor {
        NSColor(CantripHomeTheme.canvasSurface(for: scheme))
    }

    func testAnUnchangedPassSetsNothingOnTheWindow() {
        let window = makeWindow()
        let view = MacHomeWindowChrome.ChromeObserverView()

        MacHomeWindowChrome.update(view, window: window, title: "Home", isDark: true, canvasColor: canvas())
        XCTAssertEqual(window.backgroundSets, 1)
        XCTAssertEqual(window.title, "Home")
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(window.backgroundColor, canvas())
        let titleSets = window.titleSets

        for _ in 0..<40 {
            MacHomeWindowChrome.update(view, window: window, title: "Home", isDark: true, canvasColor: canvas())
        }
        XCTAssertEqual(window.backgroundSets, 1, "forty passes with nothing new set the background again")
        XCTAssertEqual(window.titleSets, titleSets)
    }

    func testEachChangeStillReachesTheWindow() {
        let window = makeWindow()
        let view = MacHomeWindowChrome.ChromeObserverView()
        MacHomeWindowChrome.update(view, window: window, title: "Home", isDark: true, canvasColor: canvas())

        MacHomeWindowChrome.update(view, window: window, title: "Tasks", isDark: true, canvasColor: canvas())
        XCTAssertEqual(window.title, "Tasks")

        MacHomeWindowChrome.update(view, window: window, title: "Tasks", isDark: false, canvasColor: canvas(.light))
        XCTAssertEqual(window.appearance?.name, .aqua)
        XCTAssertEqual(window.backgroundColor, canvas(.light))

        let sets = window.backgroundSets
        MacHomeWindowChrome.update(view, window: window, title: "Tasks", isDark: false, canvasColor: .systemPink)
        XCTAssertEqual(window.backgroundSets, sets + 1)
        XCTAssertEqual(window.backgroundColor, .systemPink)
    }

    /// Something else changing the title or the titlebar is still corrected on the next pass, as
    /// before: only the background is left alone.
    func testAPassStillCorrectsWhatSomethingElseChanged() {
        let window = makeWindow()
        let view = MacHomeWindowChrome.ChromeObserverView()
        MacHomeWindowChrome.update(view, window: window, title: "Home", isDark: true, canvasColor: canvas())

        window.title = "Untitled"
        window.titlebarAppearsTransparent = false
        window.appearance = NSAppearance(named: .aqua)
        MacHomeWindowChrome.update(view, window: window, title: "Home", isDark: true, canvasColor: canvas())

        XCTAssertEqual(window.title, "Home")
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.appearance?.name, .darkAqua)
    }

    /// The view's own triggers (a new window, becoming key, leaving full screen) set everything.
    func testAnotherWindowIsConfiguredInFull() {
        let first = makeWindow()
        let second = makeWindow()
        let view = MacHomeWindowChrome.ChromeObserverView()
        MacHomeWindowChrome.update(view, window: first, title: "Home", isDark: true, canvasColor: canvas())
        MacHomeWindowChrome.update(view, window: second, title: "Home", isDark: true, canvasColor: canvas())

        XCTAssertEqual(second.backgroundSets, 1)
        XCTAssertEqual(second.backgroundColor, canvas())
    }
}
