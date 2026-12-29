import XCTest

/// Settings › Voice engine as a person uses it: choose Phonon, download the real model (135 MB, from
/// its public source), hear both voices, then go back to System. Needs the internet, so it is not part
/// of the gate; `Scripts/cantrip-verify run ios-reply-voice-ui`.
final class CantripReplyVoiceUITests: XCTestCase {
    func testPhononIsChosenDownloadedHeardAndLeftAgain() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-CantripUITestVoiceEngine", "YES"]
        app.launch()

        let system = app.buttons["System"].firstMatch, phonon = app.buttons["Phonon"].firstMatch
        XCTAssertTrue(system.waitForExistence(timeout: 40))
        XCTAssertTrue(app.buttons["Qwen3"].firstMatch.exists, "Qwen3 stays a choice")
        system.tap()
        keep(app, "system")
        phonon.tap()

        let ready = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Model ready'")).firstMatch
        let download = app.buttons["voice.phonon.download"].firstMatch
        if download.waitForExistence(timeout: 5) {
            keep(app, "before-download")
            download.tap()
        }
        XCTAssertTrue(ready.waitForExistence(timeout: 300), "the shipped file list downloads and loads")

        for name in ["harper", "juniper"] {
            let voice = app.buttons["voice.phonon.\(name)"].firstMatch
            voice.tap()
            wait(for: [expectation(for: NSPredicate(format: "value == 'Playing'"), evaluatedWith: voice)], timeout: 60)
            if name == "juniper" { keep(app, "ready") }
            wait(for: [expectation(for: NSPredicate(format: "value != 'Playing'"), evaluatedWith: voice)], timeout: 60)
            XCTAssertTrue(voice.isSelected)
        }
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Phonon stopped working'")).firstMatch.exists)

        system.tap()
        XCTAssertTrue(ready.waitForNonExistence(timeout: 10))
        XCTAssertTrue(system.isSelected)
    }

    private func keep(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
