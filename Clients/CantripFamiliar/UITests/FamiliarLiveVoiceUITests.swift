import XCTest

/// What a live call shows, on every posture. `Scripts/cantrip-verify run familiar-voice-display*` starts
/// the paired test host (real gateway and weather, scripted speech and model) and passes its address.
final class FamiliarLiveVoiceUITests: XCTestCase {
    private static let recipe = "Give me a recipe for garlic butter pasta"
    private var isUnfolded: Bool { ProcessInfo.processInfo.environment["CANTRIP_FIXTURE_POSE"] == "unfolded" }

    private func call(_ lines: [String], appearance: String = "light", textSize: String? = nil, pace: Int = 2) throws -> XCUIApplication {
        let app = try open(lines, appearance: appearance, textSize: textSize, pace: pace)
        element(app, "familiar.voice").tap()
        return app
    }

    private func open(_ lines: [String] = [], appearance: String = "light", textSize: String? = nil, pace: Int = 2) throws -> XCUIApplication {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["CANTRIP_FIXTURE_URL"], URL(string: endpoint)?.host == "127.0.0.1",
              let key = env["CANTRIP_FIXTURE_TOKEN"], !key.isEmpty else {
            throw XCTSkip("Run through Scripts/cantrip-verify, which starts the test host.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", endpoint, "-CantripUITestRemoteToken", key,
                               "-familiar.appearance", appearance, "-familiar.timers", ""]
        // Not an argument: XCUITest rewrites arguments with an apostrophe in them.
        app.launchEnvironment["FAMILIAR_UITEST_VOICE_SAY"] = lines.joined(separator: "|")
        app.launchEnvironment["FAMILIAR_UITEST_VOICE_PACE"] = "\(pace)"
        if isUnfolded { app.launchArguments += ["-FamiliarUITestUnknownHinge", "YES"] }
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
        XCTAssertTrue(element(app, "familiar.voice").waitForExistence(timeout: 30))
        if isUnfolded { XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600, "the Duo simulator is still folded") }
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func shot(_ name: String) {
        sleep(1) // check:allow-timer: the display's entrance settles
        // Unfolded, the "main" screen is the closed outer one.
        let picture = isUnfolded ? XCUIApplication().windows.firstMatch.screenshot() : XCUIScreen.main.screenshot()
        // Upright pixels: unfolded, a window's come in the panel's own orientation with a note to turn them.
        let attachment = picture.image.imageOrientation == .up ? XCTAttachment(screenshot: picture) : XCTAttachment(image: upright(picture.image))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func upright(_ image: UIImage) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }
    }

    /// The step being followed reads these words.
    private func current(_ app: XCUIApplication, says words: String) -> Bool {
        element(app, "familiar.voice.step.current").staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", words)).firstMatch.waitForExistence(timeout: 20)
    }

    private func allowNotifications(timeout: TimeInterval) {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: timeout) { allow.tap() }
    }

    private func checkPanes(_ app: XCUIApplication) {
        guard isUnfolded else { return }
        let (left, right) = (element(app, "familiar.voice.pane.display"), element(app, "familiar.voice.pane.voice"))
        XCTAssertTrue(left.exists && right.exists, "the unfolded Duo uses both sides")
        XCTAssertEqual(left.frame.width, right.frame.width, accuracy: 24, "the two sides are even")
    }

    /// A swipe away from the chat, then back into it: the conversation and the composer are there again.
    func testChatIsThereAgainAfterSwipingAway() throws {
        try XCTSkipIf(isUnfolded, "unfolded, the chat is always beside the other pages")
        let app = try open()
        let tile = element(app, "familiar.home.companion"), composer = element(app, "familiar.chat.composer")
        for round in 1...2 {
            tile.tap()
            XCTAssertTrue(element(app, "familiar.back").waitForExistence(timeout: 10))
            XCTAssertTrue(composer.waitForExistence(timeout: 10))
            XCTAssertTrue(composer.isHittable, "the composer is off-screen when the chat opens, time \(round)")
            XCTAssertTrue(app.windows.firstMatch.frame.contains(composer.frame), "\(composer.frame)")
            shot("chat-open-\(round)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.52)))
            XCTAssertTrue(tile.waitForExistence(timeout: 10), "an edge swipe didn't leave the chat")
        }
    }

    /// The Cantrip mascot on the home screen and above the chat, light and dark. Unfolded, both show at once.
    func testMascotOnHomeAndChat() throws {
        for appearance in ["light", "dark"] {
            let app = try open(appearance: appearance)
            let suffix = appearance == "dark" ? "-dark" : ""
            if !isUnfolded {
                let tile = element(app, "familiar.home.companion")
                XCTAssertTrue(tile.waitForExistence(timeout: 20))
                shot("mascot-home\(suffix)")
                tile.tap()
            }
            let composer = element(app, "familiar.chat.composer")
            XCTAssertTrue(composer.waitForExistence(timeout: 20))
            XCTAssertTrue(composer.isHittable)
            shot("mascot-chat\(suffix)")
            app.terminate()
        }
    }

    private func mascot(_ app: XCUIApplication, becomes state: String) {
        let mascot = element(app, "duplex.mascot")
        let shows = NSPredicate(format: "exists == true AND value == %@", state)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shows, object: mascot)], timeout: 40), .completed, state)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(mascot.frame), "\(state): \(mascot.frame)")
        for control in ["duplex.mute", "duplex.end"] {
            XCTAssertFalse(mascot.frame.intersects(element(app, control).frame), "\(state): the mascot covers \(control)")
        }
    }

    /// The Cantrip mascot stands for the call, and looks different in each state.
    func testMascotListensThinksAndSpeaks() throws {
        let app = try call(["@listening", "@thinking", "@speaking", "@muted", "@interrupted"], pace: 7)
        for (state, name) in [("Listening", "listening"), ("Thinking", "thinking"), ("Speaking", "speaking"),
                              ("Muted", "muted"), ("Paused by another app", "interrupted")] {
            mascot(app, becomes: state)
            shot("mascot-\(name)")
        }
        checkPanes(app)
    }

    func testMascotBesideADisplay() throws {
        let app = try call([Self.recipe, "@thinking", "@speaking"], pace: 7)
        XCTAssertTrue(current(app, says: "Bring a large pot"))
        for (state, name) in [("Thinking", "thinking"), ("Speaking", "speaking")] {
            mascot(app, becomes: state)
            XCTAssertFalse(element(app, "duplex.mascot").frame.intersects(element(app, "familiar.voice.step.current").frame))
            shot("mascot-display-\(name)")
        }
    }

    func testMascotDark() throws {
        let app = try call(["@listening", "@speaking"], appearance: "dark", pace: 6)
        mascot(app, becomes: "Speaking")
        shot("mascot-dark")
    }

    func testRecipeMarksTheStepAndNextAndTapsMoveIt() throws {
        let app = try call([Self.recipe])
        XCTAssertTrue(element(app, "familiar.voice.display.steps").waitForExistence(timeout: 20))
        XCTAssertTrue(current(app, says: "Bring a large pot"))
        checkPanes(app)
        shot("recipe")
        let third = element(app, "familiar.voice.step.3")
        for _ in 0..<4 where !third.isHittable { element(app, "familiar.voice.display.steps").swipeUp() }
        third.staticTexts.element(boundBy: 0).tap()
        XCTAssertTrue(current(app, says: "Melt the butter"))
        shot("recipe-step-3")
    }

    func testNextByVoiceMovesTheStep() throws {
        let app = try call([Self.recipe, "next"])
        XCTAssertTrue(current(app, says: "Cook the spaghetti"))
        XCTAssertTrue(element(app, "familiar.voice.step.timer.2").exists, "a step with a duration offers its timer")
        shot("recipe-next")
    }

    func testWeather() throws {
        let app = try call(["What's the weather in Portland, Oregon?"])
        XCTAssertTrue(element(app, "familiar.weather.now").waitForExistence(timeout: 25))
        checkPanes(app)
        shot("weather")
    }

    func testTimerStartsPausesAndTakesTime() throws {
        let app = try call(["Start a 10 minute pasta timer"])
        let left = element(app, "familiar.timer.left")
        XCTAssertTrue(left.waitForExistence(timeout: 20))
        allowNotifications(timeout: 4)
        checkPanes(app)
        shot("timer")
        element(app, "familiar.timer.pause").tap()
        XCTAssertTrue(element(app, "familiar.timer.resume").waitForExistence(timeout: 5))
        let paused = left.label
        element(app, "familiar.timer.1 min").tap()
        let changed = NSPredicate(format: "label != %@", paused)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: changed, object: left)], timeout: 5), .completed)
        shot("timer-paused")
        element(app, "familiar.timer.cancel").tap()
        XCTAssertTrue(app.staticTexts["No timers running"].waitForExistence(timeout: 5))
    }

    func testRecipeWithItsTimerAndRecentDisplays() throws {
        let app = try call(["What's the weather in Portland, Oregon?", Self.recipe, "next", "Start a 10 minute pasta timer", "show the recipe"])
        XCTAssertTrue(element(app, "familiar.timer.chip").waitForExistence(timeout: 40))
        allowNotifications(timeout: 4)
        XCTAssertTrue(current(app, says: "Cook the spaghetti"), "the recipe comes back at the step it was left at")
        let row = element(app, "familiar.voice.step.current").frame
        let floor = isUnfolded ? element(app, "familiar.voice.pane.display").frame.maxY : element(app, "familiar.voice.shelf").frame.minY
        XCTAssertLessThan(row.maxY, floor + 1, "the whole step is in view")
        shot("recipe-with-timer")
    }

    /// The menu with its photos and picks, a dish added by tap, the choice it needs, and the cart's own figures.
    func testUberEatsMenuAndCart() throws {
        let app = try call(["Find thai food on uber eats", "Show me the menu for Lotus Kitchen"])
        let add = app.buttons["Add the Pad Thai"]
        XCTAssertTrue(add.waitForExistence(timeout: 40))
        XCTAssertTrue(app.staticTexts["Recommended"].exists)
        checkPanes(app)
        shot("menu")
        add.tap()
        let medium = app.buttons["Medium"]
        XCTAssertTrue(medium.waitForExistence(timeout: 20), "a required choice is asked for")
        shot("menu-choice")
        medium.tap()
        XCTAssertTrue(element(app, "familiar.voice.display.cart").waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "$2.39")).firstMatch.waitForExistence(timeout: 20))
        shot("cart")
    }

    // MARK: Answers with places, links and a map

    private static let weekend = "What's on in Toronto this weekend?"

    /// Drags `area` until `target`'s top sits near `share` of its height, so what comes before it shows too.
    /// No drag starts on the map at the top of `target`: that would move the map instead.
    private func bring(_ target: XCUIElement, to share: CGFloat, of area: XCUIElement) {
        for _ in 0..<16 {
            let frame = area.frame
            let top = target.exists && !target.frame.isEmpty ? target.frame.minY : nil
            // Not laid out yet: it's further down.
            let away = top.map { $0 - (frame.minY + frame.height * share) } ?? frame.height
            if abs(away) < 30 { return }
            // Wide cards have a taller map.
            let map = (top ?? 0) - 12...(top ?? 0) + (target.exists && target.frame.width > 560 ? 320 : 210)
            let moves = [0.3, 0.2, 0.1].lazy.flatMap { reach -> [(start: CGFloat, step: CGFloat)] in
                let step = max(-reach, min(reach, away / frame.height))
                return stride(from: 0.2, through: 0.85, by: 0.05).map { ($0, step) }
            }
            let move = moves.first { move in
                (0.05...0.95).contains(move.start - move.step) && (top == nil || !map.contains(frame.minY + frame.height * move.start))
            }
            guard let (start, step) = move else { return XCTFail("nowhere to drag from: \(frame), \(target.frame)") }
            area.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: start))
                .press(forDuration: 0.05, thenDragTo: area.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: start - step)),
                       withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertLessThan(abs(target.frame.minY - (area.frame.minY + area.frame.height * share)), 60, "never scrolled there: \(target.frame) in \(area.frame)")
    }

    /// Places that can be seen on the map, not only named somewhere in it.
    private func checkPins(_ app: XCUIApplication, on map: XCUIElement) {
        let pins = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Pin for ")).allElementsBoundByIndex
        let visible = pins.filter { map.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY)) }
        XCTAssertGreaterThanOrEqual(visible.count, 5, "pins on the map: \(pins.map { "\($0.label) \($0.frame)" }), map \(map.frame)")
    }

    /// Cantrip's recommendations beside a call: a list per day with links, and the map with its pins.
    func testRecommendationsBesideACall() throws {
        let app = try call([Self.weekend], pace: 3)
        let answer = element(app, "familiar.voice.display.answer")
        XCTAssertTrue(answer.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Saturday, December 26"].waitForExistence(timeout: 10))
        let links = app.descendants(matching: .any).matching(identifier: "familiar.voice.link")
        XCTAssertGreaterThanOrEqual(links.count, 1)
        XCTAssertGreaterThanOrEqual(links.firstMatch.frame.height, 44)
        checkPanes(app)
        shot("answer")
        let map = element(app, "familiar.voice.card.0")
        XCTAssertTrue(map.waitForExistence(timeout: 20), "the map joins the list")
        bring(map, to: 0.4, of: answer)
        sleep(3) // check:allow-timer: map tiles load from the network
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Distillery Winter Village")).firstMatch.exists)
        checkPins(app, on: map)
        shot("answer-map")
    }

    func testRecommendationsBesideACallInTheDark() throws {
        let app = try call([Self.weekend], appearance: "dark", pace: 3)
        XCTAssertTrue(element(app, "familiar.voice.card.0").waitForExistence(timeout: 40))
        shot("answer-dark")
    }

    func testRecommendationsInChat() throws {
        let app = try open()
        if !isUnfolded { element(app, "familiar.home.companion").tap() }
        XCTAssertTrue(element(app, "familiar.chat.composer").waitForExistence(timeout: 20))
        let transcript = element(app, "cantrip.transcript"), map = element(app, "chat.placeCard")
        XCTAssertTrue(map.waitForExistence(timeout: 20))
        bring(map, to: 0.45, of: transcript)
        sleep(3) // check:allow-timer: map tiles load from the network
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Royal Ontario Museum")).firstMatch.exists)
        checkPins(app, on: map)
        shot("chat-answer-map")
        bring(map, to: 1.6, of: transcript)
        XCTAssertTrue(app.links["Distillery Winter Village"].exists || transcript.links.firstMatch.exists, "the list's links open")
        shot("chat-answer")
    }

    /// Two options side by side: a kind no code names, from the general blocks.
    func testComparison() throws {
        let app = try call(["compare the train and the plane to Seattle"])
        XCTAssertTrue(element(app, "familiar.voice.display.compare").waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["3 h 30 min"].waitForExistence(timeout: 10))
        for heading in ["Train", "Plane"] { XCTAssertTrue(app.staticTexts[heading].exists, "the \(heading) column has no heading") }
        shot("comparison")
    }

    func testDark() throws {
        let app = try call([Self.recipe], appearance: "dark")
        XCTAssertTrue(current(app, says: "Bring a large pot"))
        shot("recipe-dark")
    }

    func testDarkWeather() throws {
        let app = try call(["What's the weather in Portland, Oregon?"], appearance: "dark")
        XCTAssertTrue(element(app, "familiar.weather.now").waitForExistence(timeout: 25))
        shot("weather-dark")
    }

    func testLargeText() throws {
        let app = try call([Self.recipe], textSize: "UICTContentSizeCategoryAccessibilityL")
        XCTAssertTrue(element(app, "familiar.voice.display.steps").waitForExistence(timeout: 20))
        shot("recipe-large-text")
    }

    func testIdleOffersThingsToAsk() throws {
        let app = try call(["-"])
        XCTAssertTrue(app.buttons["Start a 10 minute timer"].waitForExistence(timeout: 20))
        checkPanes(app)
        shot("idle")
        element(app, "familiar.voice.close").tap()
        XCTAssertTrue(element(app, "familiar.voice").waitForExistence(timeout: 10))
    }
}
