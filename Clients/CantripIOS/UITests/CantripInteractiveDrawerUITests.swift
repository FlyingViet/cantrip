import XCTest

/// Real-touch UI verification that swiping the left menu in and away tracks the finger smoothly:
/// - a short slow right pull springs back closed (does not pop open on small drags)
/// - a full right drag (or quick flick) smoothly slides the menu open
/// - a short slow left pull over the open menu springs back open
/// - a full left drag over the open menu smoothly slides it away
///
/// Works on Standard iPhone, Folded iPhone Duo (`cantrip-tab-drawer`), and Unfolded iPhone Duo
/// (`duo.sidebar` in both landscape side-by-side and upright overlay modes).
///
/// Run with `TEST_RUNNER_CANTRIP_UITEST_MENU_URL=http://127.0.0.1:<port>`
/// and `TEST_RUNNER_CANTRIP_UITEST_MENU_TOKEN=<token>`.
final class CantripInteractiveDrawerUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["CANTRIP_UITEST_MENU_URL"],
              let token = env["CANTRIP_UITEST_MENU_TOKEN"] else {
            throw XCTSkip("Set CANTRIP_UITEST_MENU_URL and CANTRIP_UITEST_MENU_TOKEN to run interactive left-menu UI tests.")
        }
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", url,
            "-CantripUITestRemoteToken", token,
            "-CantripUITestLane", "home",
            "-CantripUITestHomeSection", "chat",
        ]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"].firstMatch
            guard deny.waitForExistence(timeout: 2) else { break }
            deny.tap()
        }
    }

    private func drag(fromX x1: CGFloat, toX x2: CGFloat, yFraction: CGFloat = 0.52, velocity: XCUIGestureVelocity = 420, hold: TimeInterval = 0) {
        let win = app.windows.firstMatch
        let origin = win.coordinate(withNormalizedOffset: .zero)
        let y = win.frame.height * yFraction
        let start = origin.withOffset(CGVector(dx: x1, dy: y))
        let end = origin.withOffset(CGVector(dx: x2, dy: y))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: hold)
    }

    private var activeMenu: XCUIElement {
        let sidebar = app.descendants(matching: .any)["duo.sidebar"].firstMatch
        if sidebar.exists { return sidebar }
        return app.descendants(matching: .any)["cantrip-tab-drawer"].firstMatch
    }

    func testLeftMenuTracksFingerInAndAwayWithCancelOnShortPull() {
        let composer = app.textFields["chat.composer"].firstMatch
        let homeReply = app.textViews.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                                           "Ready in Home Chat.", "Ready in Home Chat.")).firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 20) || homeReply.waitForExistence(timeout: 5),
                      "Home Chat must load")
        sleep(1)

        // If unfolded Duo starts with the sidebar already open, close it cleanly first so we test open + close.
        let duoSidebarToggle = app.buttons["duo.rail.sidebar"].firstMatch
        let isUnfoldedDuo = duoSidebarToggle.exists
        let menu = isUnfoldedDuo
            ? app.descendants(matching: .any)["duo.sidebar"].firstMatch
            : app.descendants(matching: .any)["cantrip-tab-drawer"].firstMatch

        if menu.exists {
            // Swipe it closed first so we test starting from closed.
            let menuWidth = menu.frame.width
            drag(fromX: min(menuWidth - 24, 240), toX: 16, velocity: 700)
            XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "Initial swipe left must close open sidebar")
            sleep(1)
        }

        // 1. Short slow pull right (held at end so velocity=0): must spring back closed, NOT pop open.
        drag(fromX: 40, toX: 100, velocity: 220, hold: 0.35)
        sleep(1)
        XCTAssertFalse(menu.exists, "Short slow right pull must spring back closed instead of popping open")

        // 2. Full drag right: must smoothly track open and settle open.
        drag(fromX: 40, toX: 280, velocity: 550)
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Full right drag must open the left menu")
        sleep(1)

        // 3. Short slow pull left over the open menu (held so velocity=0): must spring back open.
        let openRight = min(menu.frame.maxX - 24, 240)
        drag(fromX: openRight, toX: openRight - 55, velocity: 220, hold: 0.35)
        sleep(1)
        XCTAssertTrue(menu.exists, "Short slow left pull over the open menu must spring back open")

        // 4. Full drag left over the open menu: must smoothly track closed and dismiss.
        drag(fromX: openRight, toX: 16, velocity: 650)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "Full left drag over the open menu must close it")
        sleep(1)

        // 5. Fast short flick right (~100pt, high velocity): must still glide open smoothly.
        drag(fromX: 60, toX: 170, velocity: 1800)
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Fast short right flick must open the left menu")
    }
}
