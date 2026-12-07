import XCTest

/// Real-touch UI verification of leading-edge swipe-back from an open Space WebView across
/// Cantrip Agent entry points (inline Chat launch card, Spaces tab, and Inspector Space) and
/// form factors (iPhone, iPad split detail, iPhone Duo folded + unfolded):
/// - taps inside the leading-edge band still reach Space WebView buttons
/// - interior horizontal drags keep working inside the Space without dismissing it
/// - short leading-edge pulls spring back without triggering WebView link/button taps
/// - full leading-edge swipe returns directly to the exact previous screen
///
/// Run with `TEST_RUNNER_CANTRIP_UITEST_SPACE_URL=http://127.0.0.1:<port>`
/// and `TEST_RUNNER_CANTRIP_UITEST_SPACE_TOKEN=<token>`.
final class CantripSpaceSwipeBackUITests: XCTestCase {
    private var app: XCUIApplication!
    private var remoteURL: String!
    private var remoteToken: String!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["CANTRIP_UITEST_SPACE_URL"],
              let token = env["CANTRIP_UITEST_SPACE_TOKEN"] else {
            throw XCTSkip("Set CANTRIP_UITEST_SPACE_URL and CANTRIP_UITEST_SPACE_TOKEN to run live Space swipe-back UI tests.")
        }
        continueAfterFailure = false
        remoteURL = url
        remoteToken = token
    }

    private func launch(extraArgs: [String]) {
        app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", remoteURL,
            "-CantripUITestRemoteToken", remoteToken,
            "-CantripUITestLane", "home",
        ] + extraArgs
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"].firstMatch
            guard deny.waitForExistence(timeout: 2) else { break }
            deny.tap()
        }
    }

    private var backButton: XCUIElement { app.buttons["home.space.back"].firstMatch }
    private var spaceWebView: XCUIElement { app.webViews.firstMatch }
    private var homeChatReply: XCUIElement {
        app.textViews.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@",
                                           "Ready in Home Chat.", "Ready in Home Chat.")).firstMatch
    }
    private var composerField: XCUIElement { app.textFields["chat.composer"].firstMatch }

    /// Drag relative to the open Space WebView's own leading edge so standard iPhone, Duo folded,
    /// Duo unfolded, and iPad NavigationSplitView detail columns all drag from the Space's true left edge.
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

    private func assertLiveWebViewSwipeBehavior(dismissTarget: XCUIElement) {
        XCTAssertTrue(dismissTarget.waitForExistence(timeout: 20), "Space must launch with visible Back button")
        let spaceTitle = app.webViews.staticTexts["Toronto Trip Hub"].firstMatch
        XCTAssertTrue(spaceTitle.waitForExistence(timeout: 15), "Space WebView content must render")

        // 0. Tapping inside the leading-edge band (offset x=22) must still work normally for WebView buttons.
        tapInSpace(offsetX: 22)
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.waitForExistence(timeout: 5),
                      "Normal taps inside the leading-edge band must still reach Space WebView buttons")

        // 1. Interior horizontal drag must NOT dismiss the Space (leaves tables/sliders/maps working).
        let interiorStart = min(180, spaceWebView.frame.width * 0.45)
        let interiorEnd = min(spaceWebView.frame.width - 24, interiorStart + 140)
        dragInSpace(fromOffsetX: interiorStart, toOffsetX: interiorEnd, hold: 0.2)
        sleep(1)
        XCTAssertTrue(dismissTarget.exists, "Interior horizontal drag must keep the Space open")
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.exists,
                      "Interior drag must not fire accidental WebView taps")

        // 2. Short leading-edge drag (held so no flick) must spring back and NOT trigger edge taps.
        dragInSpace(fromOffsetX: 10, toOffsetX: 68, hold: 0.35)
        sleep(1)
        XCTAssertTrue(dismissTarget.exists, "Short leading-edge pull must spring back without dismissing")
        XCTAssertTrue(app.webViews.staticTexts["TAPS:1"].firstMatch.exists,
                      "Leading-edge swipe must cancel WebView touches and never fire DOM click handlers")

        // 3. Full leading-edge swipe must smoothly dismiss the Space back to the previous screen.
        let fullEnd = min(spaceWebView.frame.width - 16, 260)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(dismissTarget.waitForNonExistence(timeout: 5),
                      "Full leading-edge swipe must dismiss the open Space")
    }

    func testLeadingEdgeSwipeBackFromInlineChatCardReturnsToChat() {
        launch(extraArgs: ["-CantripUITestHomeSection", "chat"])
        let launchCard = app.buttons["chat.spaceLaunch.trip"].firstMatch
        XCTAssertTrue(launchCard.waitForExistence(timeout: 20), "Inline chat Space launch card must render")
        launchCard.tap()

        assertLiveWebViewSwipeBehavior(dismissTarget: backButton)
        XCTAssertTrue(homeChatReply.waitForExistence(timeout: 8) || composerField.waitForExistence(timeout: 4),
                      "Swiping back from a Space launched via inline Chat card must return directly to Home Chat")
    }

    func testLeadingEdgeSwipeBackFromSpacesTabReturnsToSpacesGrid() {
        launch(extraArgs: ["-CantripUITestHomeSection", "spaces"])
        let spaceCard = app.buttons["home.space.trip"].firstMatch
        XCTAssertTrue(spaceCard.waitForExistence(timeout: 20), "Space card must appear in Spaces grid")
        spaceCard.tap()

        XCTAssertTrue(backButton.waitForExistence(timeout: 15), "Space must launch from Spaces grid")
        XCTAssertTrue(app.webViews.staticTexts["Toronto Trip Hub"].firstMatch.waitForExistence(timeout: 15))

        let fullEnd = min(spaceWebView.frame.width - 16, 260)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(backButton.waitForNonExistence(timeout: 5), "Full leading-edge swipe must close Space")
        XCTAssertTrue(spaceCard.waitForExistence(timeout: 8),
                      "Swiping back from a Space opened in Spaces tab must return directly to the Spaces grid")
    }

    func testLeadingEdgeSwipeBackFromInspectorSpaceReturnsToInspectorList() {
        launch(extraArgs: [
            "-CantripUITestHomeSection", "chat",
            "-CantripUITestInspector", "YES",
            "-CantripUITestInspectorSegment", "spaces",
        ])
        let inspectorSpaceTile = app.buttons["inspector.space.trip"].firstMatch
        XCTAssertTrue(inspectorSpaceTile.waitForExistence(timeout: 20), "Space tile must appear in Inspector Spaces segment")
        inspectorSpaceTile.tap()

        let inspectorBack = app.buttons["inspector.space.back"].firstMatch
        XCTAssertTrue(inspectorBack.waitForExistence(timeout: 15), "Embedded Inspector Space must show < Spaces button")
        XCTAssertTrue(app.webViews.staticTexts["Toronto Trip Hub"].firstMatch.waitForExistence(timeout: 15))

        let fullEnd = min(spaceWebView.frame.width - 16, 240)
        dragInSpace(fromOffsetX: 10, toOffsetX: fullEnd, hold: 0)
        XCTAssertTrue(inspectorBack.waitForNonExistence(timeout: 5), "Leading-edge swipe must close inline Inspector Space")
        XCTAssertTrue(inspectorSpaceTile.waitForExistence(timeout: 8),
                      "Swiping back from an Inspector Space must return to the Inspector Spaces list")
    }
}
