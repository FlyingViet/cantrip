import XCTest

/// Approve on an action card, against `Scripts/action-card-fixture-host.py`: a phone that can't prove itself is told
/// at once how to approve, on the card; one that can sets itself up there and approves after Face ID. Run with
/// `TEST_RUNNER_CANTRIP_UITEST_CARD_URL=http://127.0.0.1:<port>`; `TEST_RUNNER_CANTRIP_UITEST_SHOTS=<folder>` saves screenshots.
@MainActor
final class CantripActionCardUITests: XCTestCase {
    private let card = "7E3C1D52-0A4B-4C9E-8F61-2B7D90A1C3E4"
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

    private func approve() {
        app.buttons["action.broker.approve.\(card)"].firstMatch.tap()
        let confirm = app.buttons["Approve merge checks"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
    }

    private func open(proves: Bool) async throws {
        guard let url = ProcessInfo.processInfo.environment["CANTRIP_UITEST_CARD_URL"] else {
            throw XCTSkip("Start Scripts/action-card-fixture-host.py and set CANTRIP_UITEST_CARD_URL")
        }
        continueAfterFailure = false
        var reset = URLRequest(url: try XCTUnwrap(URL(string: "\(url)/api/v1/qa/reset")))
        reset.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: reset)
        app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", url, "-CantripUITestRemoteToken", "card-qa-token", "-CantripUITestLane", "home"]
        if proves { app.launchArguments.append("-CantripUITestPhoneProof") }
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"]
            guard deny.waitForExistence(timeout: 3) else { break }
            deny.tap()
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
