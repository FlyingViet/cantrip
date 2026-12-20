import XCTest

/// Island home screen against the isolated loopback fixture (`FamiliarIslandSimulatorHost`).
/// Set TEST_RUNNER_FAMILIAR_ISLAND_FIXTURE_URL / _TOKEN. No live Mac pairing.
final class FamiliarIslandUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(time: String? = nil, theme: String? = nil, extra: [String] = []) throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["FAMILIAR_ISLAND_FIXTURE_URL"], let url = URL(string: endpoint),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              let key = env["FAMILIAR_ISLAND_FIXTURE_TOKEN"] else {
            throw XCTSkip("Start the isolated island fixture host first.")
        }
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", endpoint, "-CantripUITestRemoteToken", key,
                               "-familiar.appearance", "light"]
        if let time { app.launchArguments += ["-FamiliarIslandTime", time] }
        // Pinning the theme in the argument domain makes the in-app switch a no-op, so only tests
        // that don't switch themes pin it.
        if let theme { app.launchArguments += ["-familiar.island.theme", theme] }
        app.launchArguments += extra
        app.launch()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"].firstMatch
        if deny.waitForExistence(timeout: 2) { deny.tap() }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func villager(named name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'island.bot.' AND label BEGINSWITH %@", name)).firstMatch
    }

    func testTappingAVillagerOpensItsChat() throws {
        try launch(time: "13:00")
        XCTAssertTrue(app.descendants(matching: .any)["island.view"].firstMatch.waitForExistence(timeout: 20), "Island is the home screen")
        let ledger = villager(named: "Ledger")
        XCTAssertTrue(ledger.waitForExistence(timeout: 30), "Fixture bot walks on the island")
        shot("island-day")
        // Tap the villager itself (its tag follows it as it walks).
        ledger.tap()
        let title = app.buttons["familiar.bot.switch"].firstMatch
        if !title.waitForExistence(timeout: 5) {
            // Tags restack as bots crowd the plaza; under load the tag can move between the
            // query and the tap. Re-resolve it and tap once more.
            villager(named: "Ledger").tap()
        }
        XCTAssertTrue(title.waitForExistence(timeout: 10), "Chat opened")
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Ledger'"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed, "Tapping Ledger opens Ledger's chat")
        XCTAssertTrue(app.textFields["familiar.chat.composer"].firstMatch.waitForExistence(timeout: 10))
        shot("island-chat")
        let back = app.buttons["familiar.back.island"].firstMatch
        XCTAssertTrue(back.exists)
        back.tap()
        XCTAssertTrue(villager(named: "Ledger").waitForExistence(timeout: 10), "Back returns to the island")
    }

    func testPipOpensMainConversation() throws {
        try launch(time: "13:00")
        let talk = app.buttons["island.talk"].firstMatch
        XCTAssertTrue(talk.waitForExistence(timeout: 20))
        talk.tap()
        let title = app.buttons["familiar.bot.switch"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let opened = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Familiar'"), object: title)
        XCTAssertEqual(XCTWaiter.wait(for: [opened], timeout: 10), .completed)
    }

    func testNightSkySendsBotsIndoors() throws {
        try launch(time: "22:30", theme: "village")
        XCTAssertTrue(app.descendants(matching: .any)["island.status"].firstMatch.waitForExistence(timeout: 20))
        // Pip stays out at night; bots walk home and their tags disappear once inside.
        XCTAssertTrue(villager(named: "Pip").waitForExistence(timeout: 20))
        let ledger = villager(named: "Ledger")
        let indoors = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false OR isHittable == false"), object: ledger)
        XCTAssertEqual(XCTWaiter.wait(for: [indoors], timeout: 90), .completed, "Bots go indoors at night")
        shot("island-night")
    }

    /// Optional pause so unfolded-Duo screenshots of the inner display can be taken mid-test.
    private func holdForCapture(_ marker: String) {
        guard let seconds = ProcessInfo.processInfo.environment["FAMILIAR_ISLAND_HOLD"].flatMap(Double.init) else { return }
        print("island-hold \(marker)")
        let never = XCTNSPredicateExpectation(predicate: NSPredicate(value: false), object: nil)
        _ = XCTWaiter.wait(for: [never], timeout: seconds)
    }

    func testTappingABuildingOpensItsRoomAndChat() throws {
        try launch(time: "13:00")
        let level = app.descendants(matching: .any)["island.level"].firstMatch
        XCTAssertTrue(level.waitForExistence(timeout: 20))
        XCTAssertTrue(level.label.contains("Level"), "Level card: \(level.label)")
        XCTAssertTrue(level.label.contains("team-chat messages counted on your Mac"), "Level names its data source")
        let building = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'island.building.' AND label CONTAINS 'Weekend planning'")).firstMatch
        XCTAssertTrue(building.waitForExistence(timeout: 30), "The fixture's group chat is a building")
        XCTAssertTrue(building.label.contains("3 members"), "Building shows its member count: \(building.label)")
        shot("island-buildings")
        holdForCapture("island")
        building.tap()
        let sign = app.descendants(matching: .any)["island.room.sign"].firstMatch
        XCTAssertTrue(sign.waitForExistence(timeout: 15), "The building's room opens")
        XCTAssertTrue(sign.label.contains("3 members"), "Room sign: \(sign.label)")
        XCTAssertTrue(app.descendants(matching: .any)["familiar.team.composer"].firstMatch.waitForExistence(timeout: 10),
                      "The group chat opens with the room")
        XCTAssertTrue(app.descendants(matching: .any)["island.room.member.pip"].firstMatch.waitForExistence(timeout: 10),
                      "Pip sits at the table")
        shot("island-room-chat")
        holdForCapture("room")
        let back = app.buttons["familiar.back.island"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        back.tap()
        XCTAssertTrue(building.waitForExistence(timeout: 15), "Back returns to the island")
    }

    func testThemeSwitchKeepsTheLevel() throws {
        try launch(time: "13:00")
        let level = app.descendants(matching: .any)["island.level"].firstMatch
        XCTAssertTrue(level.waitForExistence(timeout: 20))
        let before = level.label
        let settings = app.buttons["island.settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let fest = app.buttons["island.theme.fest"].firstMatch
        XCTAssertTrue(fest.waitForExistence(timeout: 5))
        fest.tap()
        app.buttons["island.settings.done"].firstMatch.tap()
        let status = app.descendants(matching: .any)["island.status"].firstMatch
        let festTitle = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Fest'"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [festTitle], timeout: 10), .completed, "Status shows the Fest: \(status.label)")
        XCTAssertEqual(level.label, before, "The level is the same in both themes")
        let booth = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'island.building.' AND label CONTAINS 'Token Booth'")).firstMatch
        XCTAssertTrue(booth.waitForExistence(timeout: 15), "Buildings take their Fest names")
        shot("island-fest")
        holdForCapture("fest")
        // Back to the Village so later tests start from the default.
        settings.tap()
        app.buttons["island.theme.village"].firstMatch.tap()
        app.buttons["island.settings.done"].firstMatch.tap()
        let villageTitle = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Isle'"), object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [villageTitle], timeout: 10), .completed)
        XCTAssertEqual(level.label, before)
    }

    /// Pulls the settings sheet up to full height (a half-height sheet hides the autonomy rows).
    private func expandSheet() {
        let grabber = app.buttons["Sheet Grabber"].firstMatch
        guard grabber.waitForExistence(timeout: 3) else { return }
        for _ in 0..<2 where (grabber.value as? String)?.lowercased().contains("half") == true {
            grabber.tap()
            Thread.sleep(forTimeInterval: 0.8) // check:allow-timer: let the sheet finish resizing before reading its detent
        }
    }

    /// The form builds rows lazily: scroll up in small steps (never down, which would pull the
    /// sheet closed) until the row exists. Taps scroll a loaded row into view by themselves.
    private func reveal(_ element: XCUIElement) -> Bool {
        for _ in 0..<8 where !element.waitForExistence(timeout: 1) {
            let pip = app.buttons["island.autonomy.pip"].firstMatch
            let from = pip.exists ? pip.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
                : app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -140)),
                       withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        return element.exists
    }

    func testAutonomyIsSavedOnTheMac() throws {
        try launch(time: "13:00")
        let settings = app.buttons["island.settings"].firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        XCTAssertTrue(app.buttons["island.autonomy.pip"].firstMatch.waitForExistence(timeout: 15), "Autonomy rows come from the Mac")
        expandSheet()
        let ledger = app.buttons["island.autonomy.Ledger"].firstMatch
        XCTAssertTrue(reveal(ledger), "Each bot has an autonomy row")
        shot("autonomy-before")
        holdForCapture("autonomy-before")
        ledger.tap()
        let roundUpsOnly = app.buttons["Round-ups only"].firstMatch
        XCTAssertTrue(roundUpsOnly.waitForExistence(timeout: 5))
        roundUpsOnly.tap()
        let saved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Round-ups only' OR value CONTAINS 'Round-ups only'"),
                                              object: app.buttons["island.autonomy.Ledger"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [saved], timeout: 10), .completed, "Ledger now waits for round-ups")
        app.buttons["island.settings.done"].firstMatch.tap()
        // Reopen: the sheet asks the Mac again, so what shows is what the Mac saved.
        settings.tap()
        XCTAssertTrue(app.buttons["island.autonomy.pip"].firstMatch.waitForExistence(timeout: 15))
        expandSheet()
        let reopened = app.buttons["island.autonomy.Ledger"].firstMatch
        XCTAssertTrue(reveal(reopened))
        let persisted = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Round-ups only' OR value CONTAINS 'Round-ups only'"),
                                                  object: reopened)
        XCTAssertEqual(XCTWaiter.wait(for: [persisted], timeout: 10), .completed, "Autonomy persists on the Mac: \(reopened.label)")
        shot("autonomy-after")
        holdForCapture("autonomy-after")
        // Back to the default so later runs start clean.
        reopened.tap()
        let knock = app.buttons["Knock when urgent"].firstMatch
        XCTAssertTrue(knock.waitForExistence(timeout: 5))
        knock.tap()
        let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Knock when urgent' OR value CONTAINS 'Knock when urgent'"),
                                                 object: app.buttons["island.autonomy.Ledger"].firstMatch)
        XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 10), .completed)
        app.buttons["island.settings.done"].firstMatch.tap()
    }

    func testDraggingAToyOntoABotInvitesThemToPlay() throws {
        // Bots hold still so the drop lands on a tag that isn't walking away.
        try launch(time: "13:00", theme: "village", extra: ["-FamiliarIslandHold", "YES"])
        let island = app.descendants(matching: .any)["island.view"].firstMatch
        XCTAssertTrue(island.waitForExistence(timeout: 20))
        let ball = app.buttons["island.toy.volleyball"].firstMatch
        XCTAssertTrue(villager(named: "Pip").waitForExistence(timeout: 30), "Island is drawn")
        // Toy tags hide while their toy is off screen (portrait iPhone crops the near-left beach).
        if !ball.waitForExistence(timeout: 5) || !ball.isHittable {
            // Portrait iPhone crops the near-left beach: orbit the camera toward it.
            let start = island.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.62))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 150, dy: 0)))
        }
        let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hittable == true"), object: ball)
        XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 10), .completed, "Volleyball tag on screen")
        XCTAssertTrue(ball.label.contains("Nobody's playing"), "Empty toys say so: \(ball.label)")
        let ledger = villager(named: "Ledger")
        XCTAssertTrue(ledger.waitForExistence(timeout: 20))
        shot("toys-before")
        holdForCapture("toys-before")
        ball.press(forDuration: 0.6, thenDragTo: ledger)
        let invited = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Ledger · volleyball'"), object: ball)
        XCTAssertEqual(XCTWaiter.wait(for: [invited], timeout: 10), .completed, "Dropping the ball on Ledger invites them: \(ball.label)")
        shot("toys-invited")
        holdForCapture("toys-invited")
    }
}
