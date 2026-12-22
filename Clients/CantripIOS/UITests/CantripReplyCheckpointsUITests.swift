import XCTest

/// Real touches on a checkpoint's row: collapsed at first, a tap opens the whole text, another closes it.
final class CantripReplyCheckpointsUITests: XCTestCase {
    func testATapOpensAndClosesTheRowAndVoiceOverHearsWhich() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestCheckpointRows", "collapsed"]
        app.launch()
        let row = app.descendants(matching: .any)["cantrip.checkpoint.1"].firstMatch
        let text = app.descendants(matching: .any)["cantrip.checkpoint.text.1"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertEqual(row.label, "Checkpoint, part 1")
        XCTAssertEqual(row.value as? String, "Collapsed")
        XCTAssertFalse(text.exists)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'cantrip-checkpoint'")).count, 0)
        XCTAssertEqual(app.descendants(matching: .any)["cantrip.checkpoint.2"].firstMatch.label, "Checkpoint, part 2, being written")
        row.tap()
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        XCTAssertTrue(text.label.contains("Next steps: run step 25"))
        XCTAssertEqual(row.value as? String, "Expanded")
        row.tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
        XCTAssertEqual(row.value as? String, "Collapsed")
    }
}
