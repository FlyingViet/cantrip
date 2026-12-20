import XCTest

/// Island home screen against the isolated loopback fixture (`FamiliarIslandSimulatorHost`).
/// Set TEST_RUNNER_FAMILIAR_ISLAND_FIXTURE_URL / _TOKEN. No live Mac pairing.
final class FamiliarIslandUITests: XCTestCase {
    private var app: XCUIApplication!

    private func launch(time: String? = nil) throws {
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
        try launch(time: "22:30")
        XCTAssertTrue(app.descendants(matching: .any)["island.status"].firstMatch.waitForExistence(timeout: 20))
        // Pip stays out at night; bots walk home and their tags disappear once inside.
        XCTAssertTrue(villager(named: "Pip").waitForExistence(timeout: 20))
        let ledger = villager(named: "Ledger")
        let indoors = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false OR isHittable == false"), object: ledger)
        XCTAssertEqual(XCTWaiter.wait(for: [indoors], timeout: 90), .completed, "Bots go indoors at night")
        shot("island-night")
    }
}
