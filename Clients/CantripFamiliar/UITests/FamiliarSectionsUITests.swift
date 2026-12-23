import XCTest

/// Drives Suggestions, Dashboard and Companion against a paired host. Skips unless the runner
/// passes `FAMILIAR_QA_URL` and `FAMILIAR_QA_TOKEN` (loopback only), so CI never pairs a live Mac.
/// `FAMILIAR_QA_APPROVE_TOPIC` / `FAMILIAR_QA_DISMISS_TOPIC` act on the card with that topic key.
/// `FAMILIAR_QA_OUTCOME_ENDING` is text only the end of a long result has (FamiliarSuggestionSimulatorHost).
final class FamiliarSectionsUITests: XCTestCase {
    private func launch(section: String?) throws -> XCUIApplication {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["FAMILIAR_QA_URL"], let url = URL(string: endpoint),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              let key = env["FAMILIAR_QA_TOKEN"], !key.isEmpty else {
            throw XCTSkip("Pass FAMILIAR_QA_URL and FAMILIAR_QA_TOKEN to drive a paired host.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", endpoint, "-CantripUITestRemoteToken", key,
                               "-familiar.appearance", "light"]
        if let section { app.launchArguments += ["-FamiliarUITestSection", section] }
        app.launch()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"].firstMatch
        if deny.waitForExistence(timeout: 2) { deny.tap() }
        return app
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    func testHomeAndSections() throws {
        let app = try launch(section: nil)
        XCTAssertTrue(element(app, "familiar.home.suggestions").waitForExistence(timeout: 30))
        sleep(4) // check:allow-timer: let the first host refresh land before the screenshot
        shot("home")
        for section in ["suggestions", "dashboard", "companion"] {
            element(app, "familiar.home.\(section)").tap()
            XCTAssertTrue(element(app, "familiar.back").waitForExistence(timeout: 10))
            sleep(3) // check:allow-timer: thumbnails and transcript load after the page opens
            shot(section)
            element(app, "familiar.back").tap()
            XCTAssertTrue(element(app, "familiar.home.\(section)").waitForExistence(timeout: 10))
        }
    }

    func testDashboardTileDetail() throws {
        let app = try launch(section: "dashboard")
        XCTAssertTrue(element(app, "familiar.dashboard").waitForExistence(timeout: 30))
        sleep(3) // check:allow-timer: records arrive with the first refresh
        let tile = element(app, "familiar.tile.bills")
        tile.swipeUpUntilVisible(app) // the tracker grid is lazy and sits below This week
        XCTAssertTrue(tile.waitForExistence(timeout: 10))
        shot("dashboard-tiles")
        tile.tap()
        sleep(2) // check:allow-timer: sheet animation
        shot("dashboard-bills-detail")
    }

    /// Read-only: This week on the home screen, Coming up on the Dashboard page (without the week
    /// or the removed live views); never taps Pause or Cancel.
    func testHomeWeekAndDashboardComingUp() throws {
        let app = try launch(section: nil)
        let companion = element(app, "familiar.home.companion")
        XCTAssertTrue(companion.waitForExistence(timeout: 30))
        XCTAssertTrue(companion.label.hasPrefix("Talk to "), companion.label)
        XCTAssertFalse(companion.label.hasPrefix("Talk to Familiar"), "the companion takes the mascot's name")
        let week = element(app, "familiar.week")
        XCTAssertTrue(week.waitForExistence(timeout: 20), "This week isn't on the home screen")
        XCTAssertTrue(element(app, "familiar.week.now").waitForExistence(timeout: 10))
        sleep(3) // check:allow-timer: Home's upcoming list arrives with the first refresh
        week.swipeUpUntilVisible(app)
        shot("home-week")
        for _ in 0..<4 { app.swipeDown() }
        element(app, "familiar.home.dashboard").tap()
        XCTAssertTrue(element(app, "familiar.back").waitForExistence(timeout: 10))
        let comingUp = element(app, "familiar.comingUp")
        comingUp.swipeUpUntilVisible(app, attempts: 10)
        XCTAssertTrue(comingUp.waitForExistence(timeout: 10), "Coming up never appeared")
        XCTAssertFalse(element(app, "familiar.week").exists, "the Dashboard page leaves This week to the home screen")
        app.swipeUp()
        XCTAssertFalse(app.staticTexts["Live from your Mac"].exists, "the live views section was removed")
        shot("dashboard-coming-up")
    }

    /// The companion goes back to the home screen with a swipe from the left edge, like the other pages.
    func testCompanionSwipesBack() throws {
        let app = try launch(section: nil)
        let companion = element(app, "familiar.home.companion")
        XCTAssertTrue(companion.waitForExistence(timeout: 30))
        companion.tap()
        XCTAssertTrue(element(app, "familiar.back").waitForExistence(timeout: 10))
        shot("companion-open")
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.52)))
        XCTAssertTrue(companion.waitForExistence(timeout: 10), "an edge swipe didn't leave the companion")
        XCTAssertFalse(element(app, "familiar.back").exists)
    }

    func testApproveSuggestion() throws {
        guard let topic = ProcessInfo.processInfo.environment["FAMILIAR_QA_APPROVE_TOPIC"] else {
            throw XCTSkip("Pass FAMILIAR_QA_APPROVE_TOPIC to approve a live card.")
        }
        let app = try launch(section: "suggestions")
        let card = element(app, "familiar.suggestion.\(topic)")
        XCTAssertTrue(card.waitForExistence(timeout: 30), topic)
        card.swipeUpUntilVisible(app)
        shot("approve-before")
        card.buttons["familiar.suggestion.approve"].firstMatch.tap()
        let outcome = element(app, "familiar.approval.outcome")
        XCTAssertTrue(outcome.waitForExistence(timeout: 600), "outcome never reached the card")
        let finished = NSPredicate(format: "label CONTAINS[c] %@", "Done")
        let state = element(app, "familiar.approval.state")
        _ = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: finished, object: state)], timeout: 600)
        outcome.swipeUpUntilVisible(app)
        shot("approve-after")
        // A long result is folded on the card, and "Show all" opens the whole of it there.
        let showAll = element(app, "familiar.approval.showAll")
        if let ending = ProcessInfo.processInfo.environment["FAMILIAR_QA_OUTCOME_ENDING"] {
            XCTAssertFalse(outcome.label.contains(ending))
            showAll.swipeUpUntilVisible(app)
            XCTAssertTrue(showAll.exists, "a long result has no Show all")
            showAll.tap()
            let whole = NSPredicate(format: "label CONTAINS %@", ending)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: whole, object: outcome)], timeout: 10), .completed)
            showAll.swipeUpUntilVisible(app)
            shot("approve-after-show-all")
        }
    }

    func testDismissSuggestion() throws {
        guard let topic = ProcessInfo.processInfo.environment["FAMILIAR_QA_DISMISS_TOPIC"] else {
            throw XCTSkip("Pass FAMILIAR_QA_DISMISS_TOPIC to dismiss a live card.")
        }
        let app = try launch(section: "suggestions")
        let card = element(app, "familiar.suggestion.\(topic)")
        XCTAssertTrue(card.waitForExistence(timeout: 30), topic)
        card.swipeUpUntilVisible(app)
        shot("dismiss-before")
        let menu = card.buttons["familiar.suggestion.dismiss"].firstMatch
        menu.tap()
        let dismiss = app.buttons["Dismiss"].firstMatch
        if dismiss.waitForExistence(timeout: 3) { dismiss.tap() }
        let gone = NSPredicate(format: "exists == false")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: gone, object: card)], timeout: 20),
                       .completed)
        element(app, "familiar.refresh").tap()
        sleep(4) // check:allow-timer: wait for the refreshed list from the host
        XCTAssertFalse(card.exists, "dismissed card came back after refresh")
        shot("dismiss-after-refresh")
    }
}

private extension XCUIElement {
    func swipeUpUntilVisible(_ app: XCUIApplication, attempts: Int = 6) {
        var left = attempts
        while !(exists && isHittable) && left > 0 {
            app.swipeUp()
            left -= 1
        }
    }
}
