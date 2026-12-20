import XCTest

/// Only the isolated, loopback XCTest fixture may create profiles. No live Mac pairing.
final class FamiliarBotUITests: XCTestCase {
    func testCreateSwitchAndRestoreBot() throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["FAMILIAR_BOT_FIXTURE_URL"], let url = URL(string: endpoint),
              url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              let key = env["FAMILIAR_BOT_FIXTURE_TOKEN"] else {
            throw XCTSkip("Start the isolated bot fixture host first.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", endpoint, "-CantripUITestRemoteToken", key,
                               "-familiar.appearance", "light", "-FamiliarUITestTab", "home"]
        func shot(_ name: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        func tap(_ id: String) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), id)
            button.tap()
        }
        func input(_ id: String, _ text: String) {
            let field = app.descendants(matching: .any)[id].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10), id)
            field.tap()
            field.typeText(text)
        }
        let title = app.buttons["familiar.bot.switch"].firstMatch
        func expectBot(_ name: String) {
            XCTAssertTrue(title.waitForExistence(timeout: 15))
            let predicate = NSPredicate(format: "label CONTAINS %@", name)
            let match = XCTNSPredicateExpectation(predicate: predicate, object: title)
            XCTAssertEqual(XCTWaiter.wait(for: [match], timeout: 10), .completed)
        }
        func create(_ name: String, _ focus: String) {
            tap("familiar.bot.switch")
            tap("New bot")
            input("bot.name", name)
            input("bot.focus", focus)
            tap("bot.save")
            expectBot(name)
        }
        app.launch()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"].firstMatch
        if deny.waitForExistence(timeout: 2) { deny.tap() }
        create("Sage", "Editorial planning")
        tap("familiar.more")
        tap("Bot settings")
        tap("bot.memory")
        input("bot.memory.text", "Keep outlines to three points.")
        tap("bot.editor.save")
        tap("Done")
        let composer = app.textFields["familiar.chat.composer"].firstMatch
        input("familiar.chat.composer", "Outline a field guide.")
        tap("familiar.chat.send")
        let response = app.textViews.matching(NSPredicate(format: "label CONTAINS 'Field notes' OR value CONTAINS 'Field notes'")).firstMatch
        XCTAssertTrue(response.waitForExistence(timeout: 15))
        app.terminate()
        app.launch()
        expectBot("Sage")
        XCTAssertTrue(response.waitForExistence(timeout: 10))
        shot("bot-conversation")
        input("familiar.chat.composer", "Unsent idea")
        create("Pip", "Weekend planning")
        XCTAssertFalse((composer.value as? String)?.contains("Unsent idea") == true)
        XCTAssertTrue(response.waitForNonExistence(timeout: 5))
        tap("familiar.bot.switch")
        XCTAssertTrue(app.buttons["Sage"].firstMatch.waitForExistence(timeout: 5))
        shot("bot-switcher")
        tap("Sage")
        expectBot("Sage")
        XCTAssertEqual(composer.value as? String, "Unsent idea")
        tap("familiar.more")
        tap("Bot settings")
        XCTAssertTrue(app.buttons["bot.memory"].waitForExistence(timeout: 10))
        shot("bot-controls")
        tap("bot.memory")
        let memory = app.descendants(matching: .any)["bot.memory.text"].firstMatch
        XCTAssertTrue(memory.waitForExistence(timeout: 5))
        XCTAssertEqual(memory.value as? String, "Keep outlines to three points.")
    }
}
