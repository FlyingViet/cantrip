import XCTest

/// This week with calendar events beside a bill, on every posture. `Scripts/cantrip-verify run
/// familiar-week*` starts the paired test host (real server, made-up calendar) and passes its address.
final class FamiliarWeekUITests: XCTestCase {
    private var isUnfolded: Bool { ProcessInfo.processInfo.environment["CANTRIP_FIXTURE_POSE"] == "unfolded" }

    func testWeekListsEventsBesideBills() throws { try check(appearance: "light") }

    func testWeekInDark() throws { try check(appearance: "dark") }

    private func check(appearance: String) throws {
        let env = ProcessInfo.processInfo.environment
        guard let endpoint = env["CANTRIP_FIXTURE_URL"], URL(string: endpoint)?.host == "127.0.0.1",
              let key = env["CANTRIP_FIXTURE_TOKEN"], !key.isEmpty else {
            throw XCTSkip("Run through Scripts/cantrip-verify, which starts the test host.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestRemoteURL", endpoint, "-CantripUITestRemoteToken", key, "-familiar.appearance", appearance]
        // Unfolded, the week is on the left pane's Dashboard; otherwise it's on the home screen.
        if isUnfolded { app.launchArguments += ["-FamiliarUITestUnknownHinge", "YES", "-FamiliarUITestSection", "dashboard"] }
        app.launch()
        let week = app.descendants(matching: .any)["familiar.week"].firstMatch
        XCTAssertTrue(week.waitForExistence(timeout: 30))
        if isUnfolded { XCTAssertGreaterThan(app.windows.firstMatch.frame.width, 600, "the Duo simulator is still folded") }
        let items = app.descendants(matching: .any).matching(identifier: "familiar.week.item")
        XCTAssertTrue(items.matching(NSPredicate(format: "label CONTAINS 'Dinner with the climbing group'")).firstMatch
            .waitForExistence(timeout: 20), "the calendar's events never came")
        let labels = items.allElementsBoundByIndex.map(\.label)
        func rows(_ text: String) -> [String] { labels.filter { $0.contains(text) } }
        XCTAssertEqual(rows("Lantern Festival").count, 2, "a two-day event shows on both days: \(labels)")
        XCTAssertTrue(rows("Lantern Festival").first?.contains("Day 1 of 2") == true, "\(labels)")
        XCTAssertTrue(rows("Dinner").first?.contains("The Copper Table") == true, "\(labels)")
        XCTAssertEqual(rows("Flight to Oslo").count, 1, "\(labels)")
        XCTAssertEqual(rows("Midsummer Day").count, 1, "a holiday kept in two calendars shows once: \(labels)")
        XCTAssertEqual(rows("Example Energy").count, 1, "bills stay: \(labels)")
        XCTAssertTrue(rows("Example Energy").first?.contains("Due") == true, "\(labels)")
        XCTAssertTrue(rows("Called off").isEmpty, "\(labels)")
        XCTAssertFalse(app.descendants(matching: .any)["familiar.week.calendarNote"].exists)
        let last = items.matching(NSPredicate(format: "label CONTAINS 'Midsummer Day'")).firstMatch
        let bottom = app.windows.firstMatch.frame.maxY
        for _ in 0..<6 where last.frame.maxY > bottom { week.swipeUp(velocity: .slow) }
        XCTAssertLessThanOrEqual(last.frame.maxY, bottom, "the week's last day can't be scrolled to")
        shot("week-\(appearance)")
    }

    private func shot(_ name: String) {
        sleep(1) // check:allow-timer: the scroll settles
        // Unfolded, the "main" screen is the closed outer one, and a window's pixels need turning upright.
        let picture = isUnfolded ? XCUIApplication().windows.firstMatch.screenshot() : XCUIScreen.main.screenshot()
        let image = picture.image
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        let attachment = image.imageOrientation == .up ? XCTAttachment(screenshot: picture)
            : XCTAttachment(image: UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) })
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
