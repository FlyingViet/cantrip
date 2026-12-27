import XCTest

/// Approve on an action card, against `Scripts/action-card-fixture-host.py`: a phone that can't prove itself is told
/// at once how to approve, on the card; one that can sets itself up there and approves after Face ID. Run with
/// `TEST_RUNNER_CANTRIP_UITEST_CARD_URL=http://127.0.0.1:<port>`; `TEST_RUNNER_CANTRIP_UITEST_SHOTS=<folder>` saves screenshots.
@MainActor
final class CantripActionCardUITests: XCTestCase {
    private let card = "7E3C1D52-0A4B-4C9E-8F61-2B7D90A1C3E4"
    private let older = "1B0F6A77-93D2-4E15-A6C8-5D2E7F4B8091"
    private let child = "5C9D2E10-7B36-4F8A-9E41-6A0B3D7C2F58"
    private let tab = "00000000-0000-4000-8000-000000000002"
    private var app: XCUIApplication!

    func testApproveWithoutProofSaysHowToApproveOnTheCard() async throws {
        try await open(proves: false)
        let started = Date()
        approve()
        let message = app.staticTexts["action.broker.message.\(card)"].firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 5), "the card says what happened")
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        for way in ["Not approved yet", "iPhone", "Face ID", "Apple Watch", "Desk Mac"] { XCTAssertTrue(message.label.contains(way), message.label) }
        XCTAssertFalse(message.label.contains("HTTP"), message.label)
        XCTAssertFalse(app.buttons["action.broker.edit.\(card)"].exists, "these checks can't be edited")
        save("refused")
        app.buttons["action.broker.askmac.\(card)"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Waiting for you to confirm on Desk Mac'")).firstMatch.waitForExistence(timeout: 10))
        save("asking")
    }

    func testAPhoneSetsItselfUpOnTheCardAndApproves() async throws {
        try await open(proves: true)
        approve()
        let setUp = app.buttons["action.broker.setup.\(card)"].firstMatch
        XCTAssertTrue(setUp.waitForExistence(timeout: 10))
        save("setup")
        setUp.tap()
        XCTAssertTrue(app.staticTexts["This device can approve now. Tap Approve."].firstMatch.waitForExistence(timeout: 15))
        save("ready")
        approve()
        XCTAssertTrue(app.staticTexts["Approved. The waiting merge goes on."].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["action.broker.approve.\(card)"].exists)
        save("approved")
    }

    /// The card is in Home's chat, far from the open tab: the Inspector's Live pane has it first.
    func testLiveShowsThePendingCardFromAnotherTabWithoutScrollingTheChat() async throws {
        try await open(proves: false, lane: "tab")
        let toggle = app.buttons["Show Inspector"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        XCTAssertFalse(app.buttons["action.broker.approve.\(card)"].exists, "the open tab's own chat doesn't have the card")
        XCTAssertTrue(waits { toggle.value as? String == "2 waiting for you" }, "the count: \(String(describing: toggle.value))")
        save("live-count")
        toggle.tap()
        let approve = app.buttons["action.broker.approve.\(card)"].firstMatch, older = app.buttons["action.broker.approve.\(older)"].firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        XCTAssertTrue(waits { approve.isHittable }, "reached without scrolling anything")
        XCTAssertTrue(app.staticTexts["From Cantrip Home"].firstMatch.exists)
        XCTAssertTrue(older.exists)
        XCTAssertLessThan(approve.frame.minY, older.frame.minY, "newest first")
        let note = app.staticTexts["action.broker.cancelnote.\(card)"].firstMatch
        XCTAssertTrue(note.label.contains("won't ask again"), note.label)
        XCTAssertLessThan(note.frame.minY, app.buttons["action.broker.cancel.\(card)"].firstMatch.frame.minY)
        save("live")
    }

    /// Home asks a question and for permission, and a finished child tab waits there: each is answered in Live, from another tab.
    func testAQuestionAPermissionAskAndAChildActionAreAnsweredInLive() async throws {
        try await open(proves: false, lane: "tab", prompts: true)
        let toggle = app.buttons["Show Inspector"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 30))
        XCTAssertTrue(waits { toggle.value as? String == "5 waiting for you" }, "the count: \(String(describing: toggle.value))")
        toggle.tap()
        let blue = app.buttons["Blue"].firstMatch, deny = app.buttons["Deny"].firstMatch
        XCTAssertTrue(blue.waitForExistence(timeout: 10))
        XCTAssertTrue(waits { blue.isHittable }, "what stops work is first, reached without scrolling")
        XCTAssertLessThan(blue.frame.minY, app.buttons["action.broker.approve.\(card)"].firstMatch.frame.minY)
        save("live-prompts")
        blue.tap()
        XCTAssertTrue(waits { !blue.exists }, "the answered question is gone")
        XCTAssertTrue(waits { deny.isHittable && deny.isEnabled })
        deny.tap()
        XCTAssertTrue(waits { !deny.exists }, "the answered ask is gone")
        let discard = app.buttons["Discard"].firstMatch
        for _ in 0..<8 where !(discard.exists && discard.isHittable) {
            // By the pane's edge, so no button is pressed.
            let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.7))
            edge.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.4)))
        }
        save("live-child-prompt")
        discard.tap()
        let confirm = app.alerts.buttons["Discard"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(waits { !app.buttons["Discard"].firstMatch.exists }, "the discarded child tab is gone")
        save("live-prompts-answered")
        let (data, _) = try await URLSession.shared.data(from: XCTUnwrap(URL(string: try url() + "/api/v1/qa/answers")))
        let answers = try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: Any])?["answers"] as? [String])
        XCTAssertEqual(answers.map { $0.lowercased().components(separatedBy: "/").dropFirst().joined(separator: "/") }, [
            "input/2f6b8c31-4d7e-4a95-b1c0-9e3d5a7f1b24 submit blue", "input/8a4e1d93-6c2b-4f70-a5d8-3b9c7e0f2a61 deny",
            "children/c3d7f2a5-1e84-4b69-9f3c-7a6e0d5b8c12/discard"], "each at its chat card's own route")
    }

    func testAChildTabsWaitingLabelOpensItsCard() async throws {
        try await open(proves: false, lane: "tab")
        let label = app.buttons["cantrip-child-approval-\(child)"].firstMatch
        XCTAssertTrue(label.waitForExistence(timeout: 30))
        label.tap()
        let approve = app.buttons["action.broker.approve.\(card)"].firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 10))
        XCTAssertTrue(waits { approve.isHittable })
        save("live-child")
    }

    func testANotificationOpensItsCardInLive() async throws {
        try await open(proves: false, lane: "tab", more: ["-CantripUITestNotifyApproval", older])
        let approve = app.buttons["action.broker.approve.\(older)"].firstMatch
        XCTAssertTrue(approve.waitForExistence(timeout: 30))
        XCTAssertTrue(waits { approve.isHittable }, "scrolled to the card it names, not the first")
        save("live-notification")
    }

    private func waits(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        return condition()
    }

    private func approve() {
        app.buttons["action.broker.approve.\(card)"].firstMatch.tap()
        let confirm = app.buttons["Approve merge checks"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }

    private func url() throws -> String {
        guard let url = ProcessInfo.processInfo.environment["CANTRIP_UITEST_CARD_URL"] else {
            throw XCTSkip("Start Scripts/action-card-fixture-host.py and set CANTRIP_UITEST_CARD_URL")
        }
        return url
    }

    private func open(proves: Bool, lane: String = "home", more: [String] = [], prompts: Bool = false) async throws {
        let url = try url()
        continueAfterFailure = false
        for step in ["reset"] + (prompts ? ["prompts"] : []) {
            var request = URLRequest(url: try XCTUnwrap(URL(string: "\(url)/api/v1/qa/\(step)")))
            request.httpMethod = "POST"
            request.setValue("Bearer card-qa-token", forHTTPHeaderField: "Authorization")
            _ = try await URLSession.shared.data(for: request)
        }
        app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", url, "-CantripUITestRemoteToken", "card-qa-token", "-CantripUITestLane", "home"] + more
        // A tab's own notification opens it, wherever the app was left.
        if lane == "tab" { app.launchArguments += ["-CantripUITestNotifyTab", tab, "-CantripUITestNotifyAfter", "1"] }
        if proves { app.launchArguments.append("-CantripUITestPhoneProof") }
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"]
            guard deny.waitForExistence(timeout: 3) else { break }
            deny.tap()
        }
        guard lane == "home" else {
            XCTAssertTrue(app.buttons["Tab menu"].firstMatch.waitForExistence(timeout: 30), "a tab is open, not Home")
            return
        }
        XCTAssertTrue(app.buttons["action.broker.approve.\(card)"].firstMatch.waitForExistence(timeout: 30), "the card is at the end of Home")
    }

    private func save(_ name: String) {
        let shot = XCUIScreen.main.screenshot(), attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let folder = ProcessInfo.processInfo.environment["CANTRIP_UITEST_SHOTS"] {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: folder).appendingPathComponent("card-\(name).png"))
        }
    }
}
