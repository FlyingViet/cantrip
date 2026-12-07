import XCTest

/// Real-touch UI verification that swiping Familiar's left menu in and away tracks the finger
/// smoothly across Folded iPhone Duo (`cantrip-tab-drawer`) and Unfolded iPhone Duo
/// (`familiar.sidebar` / `familiar.drawer`), with cancel-on-short-pull and velocity flick support.
///
/// Run with `TEST_RUNNER_FAMILIAR_UITEST_MENU_URL=http://127.0.0.1:<port>`
/// and `TEST_RUNNER_FAMILIAR_UITEST_MENU_TOKEN=<token>`.
final class FamiliarInteractiveMenuUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["FAMILIAR_UITEST_MENU_URL"],
              let token = env["FAMILIAR_UITEST_MENU_TOKEN"] else {
            throw XCTSkip("Set FAMILIAR_UITEST_MENU_URL and FAMILIAR_UITEST_MENU_TOKEN to run Familiar interactive menu UI tests.")
        }
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", url,
            "-CantripUITestRemoteToken", token,
            "-FamiliarUITestTab", "chat",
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

    func testFamiliarLeftMenuTracksFingerInAndAwayWithCancelOnShortPull() {
        let composer = app.textFields["familiar.chat.composer"].firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 20), "Familiar Chat must load")
        sleep(1)

        let isUnfolded = app.buttons["familiar.duo.sidebar"].firstMatch.exists
        let menu = isUnfolded
            ? app.descendants(matching: .any)["familiar.sidebar"].firstMatch
            : app.descendants(matching: .any)["cantrip-tab-drawer"].firstMatch

        if menu.exists {
            let openRight = min(menu.frame.maxX - 20, 210)
            drag(fromX: openRight, toX: 16, velocity: 700)
            XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "Initial swipe left must close open sidebar")
            sleep(1)
        }

        // 1. Short slow pull right (held so velocity=0): springs back closed.
        drag(fromX: 40, toX: 95, velocity: 220, hold: 0.35)
        sleep(1)
        XCTAssertFalse(menu.exists, "Short slow right pull must spring back closed")

        // 2. Full drag right: smoothly slides menu open.
        drag(fromX: 40, toX: 270, velocity: 550)
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Full right drag must open Familiar left menu")
        sleep(1)

        // 3. Short slow pull left over the open menu (held so velocity=0): springs back open.
        let openRight = min(menu.frame.maxX - 20, 210)
        drag(fromX: openRight, toX: openRight - 48, velocity: 220, hold: 0.35)
        sleep(1)
        XCTAssertTrue(menu.exists, "Short slow left pull must spring back open")

        // 4. Full drag left over the open menu: smoothly slides menu closed.
        drag(fromX: openRight, toX: 16, velocity: 650)
        XCTAssertTrue(menu.waitForNonExistence(timeout: 5), "Full left drag must close Familiar left menu")
        sleep(1)

        // 5. Fast short flick right: smoothly glides open.
        drag(fromX: 60, toX: 170, velocity: 1800)
        XCTAssertTrue(menu.waitForExistence(timeout: 5), "Fast short right flick must open Familiar left menu")
    }
}
