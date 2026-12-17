import XCTest

/// Real-touch UI verification of leading-edge swipe-back from an open Space WebView across
/// every Familiar entry point (inline Chat launch card, Today pinned card, and Spaces tab)
/// on iPhone, iPad, and iPhone Duo (folded + unfolded):
/// - taps inside the leading-edge band still reach Space WebView buttons
/// - interior horizontal drags keep working inside the Space without dismissing it
/// - short leading-edge pulls spring back without triggering WebView link/button taps
/// - full leading-edge swipe returns directly to the exact previous screen (Chat, Today, or Spaces)
///
/// Run with `TEST_RUNNER_FAMILIAR_UITEST_SPACE_URL=http://127.0.0.1:<port>`
/// and `TEST_RUNNER_FAMILIAR_UITEST_SPACE_TOKEN=<token>`.
final class FamiliarSpaceSwipeBackUITests: XCTestCase {
    private var app: XCUIApplication!
    private var remoteURL: String!
    private var remoteToken: String!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["FAMILIAR_UITEST_SPACE_URL"],
              let token = env["FAMILIAR_UITEST_SPACE_TOKEN"] else {
            throw XCTSkip("Set FAMILIAR_UITEST_SPACE_URL and FAMILIAR_UITEST_SPACE_TOKEN to run live Familiar Space swipe-back UI tests.")
        }
        continueAfterFailure = false
        remoteURL = url
        remoteToken = token
    }

    private func launch(tab: String) {
        app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", remoteURL,
            "-CantripUITestRemoteToken", remoteToken,
            "-FamiliarUITestTab", tab,
        ]
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"].firstMatch
            guard deny.waitForExistence(timeout: 2) else { break }
            deny.tap()
        }
    }

    private var backButton: XCUIElement { app.buttons["space.back"].firstMatch }
    private var spaceWebView: XCUIElement { app.webViews.firstMatch }

    private func dragInSpace(fromOffsetX x1: CGFloat, toOffsetX x2: CGFloat, yFraction: CGFloat = 0.55, hold: TimeInterval = 0) {
        let frame = spaceWebView.frame
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let y = frame.minY + frame.height * yFraction
        let start = origin.withOffset(CGVector(dx: frame.minX + x1, dy: y))
        let end = origin.withOffset(CGVector(dx: frame.minX + x2, dy: y))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: 420, thenHoldForDuration: hold)
    }

    private func tapInSpace(offsetX: CGFloat, yFraction: CGFloat = 0.55) {
        let frame = spaceWebView.frame
        let origin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let y = frame.minY + frame.height * yFraction
        origin.withOffset(CGVector(dx: frame.minX + offsetX, dy: y)).tap()
    }

    func testLeadingEdgeSwipeBackFromInlineChatCardReturnsToChatWithoutWebViewTaps() {
        launch(tab: "chat")
        let launchCard = app.buttons["familiar.chat.spaceLaunch.trip"].firstMatch
        XCTAssertTrue(launchCard.waitForExistence(timeout: 20), "Inline Familiar Chat Space launch card must render")
        launchCard.tap()

        XCTAssertTrue(backButton.waitForExistence(timeout: 15), "Space must open with Back button")
        XCTAssertTrue(app.webViews.staticTexts["Toronto Trip Hub"].firstMatch.waitForExistence(timeout: 15),
                      "Space WebView content must render")

        // 0. Tap inside leading-edge band still hits Space button.
        tapInSpace(offsetX: 22)
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.waitForExistence(timeout: 5),
                      "Normal taps inside the leading-edge band must reach WebView buttons")

        // 1. Interior horizontal drag keeps Space open and fires no extra tap.
        let interiorStart = min(180, spaceWebView.frame.width * 0.45)
        let interiorEnd = min(spaceWebView.frame.width - 24, interiorStart + 140)
        dragInSpace(fromOffsetX: interiorStart, toOffsetX: interiorEnd, hold: 0.2)
        sleep(1)
        XCTAssertTrue(backButton.exists, "Interior horizontal drag must keep Space open")
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.exists,
                      "Interior drag must not trigger accidental WebView taps")

        // 2. Short leading-edge pull cancels cleanly with 0 extra WebView taps.
        dragInSpace(fromOffsetX: 10, toOffsetX: 68, hold: 0.35)
        sleep(1)
        XCTAssertTrue(backButton.exists, "Short leading-edge pull must spring back without dismissing")
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.exists,
                      "Leading-edge swipe must cancel WebView touches and never fire DOM click handlers")

        // 3. Full leading-edge swipe returns directly to Familiar Chat.
        let fullEnd = min(spaceWebView.frame.width - 16, 260)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(backButton.waitForNonExistence(timeout: 5), "Full leading-edge swipe must close Space")
        XCTAssertTrue(launchCard.waitForExistence(timeout: 8) || app.textFields["familiar.chat.composer"].firstMatch.waitForExistence(timeout: 4),
                      "Swiping back from Space opened via inline Chat card must return directly to Familiar Chat")
    }

    func testLeadingEdgeSwipeBackFromTodayCardReturnsToToday() {
        launch(tab: "today")
        let spaceTile = app.buttons["space.tile.trip"].firstMatch
        XCTAssertTrue(spaceTile.waitForExistence(timeout: 20), "Pinned Space card must appear on Today tab")
        spaceTile.tap()

        XCTAssertTrue(backButton.waitForExistence(timeout: 15), "Space must open from Today card")
        XCTAssertTrue(app.webViews.staticTexts["Toronto Trip Hub"].firstMatch.waitForExistence(timeout: 15))

        let fullEnd = min(spaceWebView.frame.width - 16, 260)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(backButton.waitForNonExistence(timeout: 5), "Full leading-edge swipe must close Space")
        XCTAssertTrue(spaceTile.waitForExistence(timeout: 8),
                      "Swiping back from Space opened on Today tab must return directly to Today")
    }

    func testLeadingEdgeSwipeBackFromSpacesTabReturnsToSpaces() {
        launch(tab: "spaces")
        let spaceTile = app.buttons["familiar.space.tile.trip"].firstMatch
        XCTAssertTrue(spaceTile.waitForExistence(timeout: 20), "Space tile must appear in Spaces tab")
        spaceTile.tap()

        XCTAssertTrue(backButton.waitForExistence(timeout: 15), "Space must open from Spaces tab")
        XCTAssertTrue(app.webViews.staticTexts["Toronto Trip Hub"].firstMatch.waitForExistence(timeout: 15))

        let fullEnd = min(spaceWebView.frame.width - 16, 260)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(backButton.waitForNonExistence(timeout: 5), "Full leading-edge swipe must close Space")
        XCTAssertTrue(spaceTile.waitForExistence(timeout: 8),
                      "Swiping back from Space opened on Spaces tab must return directly to Spaces")
    }
}
