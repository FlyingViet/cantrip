import Foundation
import XCTest

/// Types into the message box of a long project tab, one key at a time, and reads the DEBUG
/// smoothness probe before and after: hitch time, main-thread stalls and how often the transcript's
/// rows were rebuilt while typing. A keystroke changes nothing in the transcript, so it must not
/// rebuild it.
///
/// Needs `Scripts/ui-smoothness-fixture-host.py` (start it with `CANTRIP_QA_TAB_EXCHANGES=<n>` for a
/// long tab) and:
///   TEST_RUNNER_CANTRIP_UITEST_REMOTE_URL=http://127.0.0.1:<port>
///   TEST_RUNNER_CANTRIP_UITEST_REMOTE_TOKEN=smoothness-qa-token
///   TEST_RUNNER_CANTRIP_UITEST_TAB_EXCHANGES=<n>           (the same n; 18 when unset)
///   TEST_RUNNER_CANTRIP_UITEST_SMOOTHNESS_OUTPUT=<file>    (optional; the probe's JSON)
///   TEST_RUNNER_CANTRIP_UITEST_TYPING_OUTPUT=<file>        (optional; this test's numbers)
final class CantripTypingSmoothnessUITests: XCTestCase {
    private struct Stall: Decodable {
        let t: Double
        let ms: Double
    }

    private struct Probe: Decodable {
        let totalFrames: Int
        let elapsedSeconds: Double
        let hitchFrames: Int
        let totalHitchMs: Double
        let droppedFrames8ms: Int
        let droppedFrames16ms: Int
        let interactiveWindowStarted: Bool
        let stalls: [Stall]
        let phaseTotalsMs: [String: Double]
        let phaseMaxMs: [String: Double]
        let phaseCounts: [String: Int]
    }

    private static let rowsPhase = "transcriptRows"
    private static let typed = "typing in a long tab should never rebuild the transcript rows"

    func testTypingInALongTabDoesNotRebuildTheTranscript() throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlStr = env["CANTRIP_UITEST_REMOTE_URL"], !urlStr.isEmpty else {
            throw XCTSkip("Start Scripts/ui-smoothness-fixture-host.py and set CANTRIP_UITEST_REMOTE_URL")
        }
        let token = env["CANTRIP_UITEST_REMOTE_TOKEN"] ?? "smoothness-qa-token"
        let baseURL = try XCTUnwrap(URL(string: urlStr))
        let exchanges = env["CANTRIP_UITEST_TAB_EXCHANGES"].flatMap(Int.init) ?? 18

        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", urlStr,
            "-CantripUITestRemoteToken", token,
            "-CantripUITestSmoothnessProbe", "YES",
        ]
        if let outputPath = env["CANTRIP_UITEST_SMOOTHNESS_OUTPUT"], !outputPath.isEmpty {
            app.launchArguments += ["-CantripUITestSmoothnessOutput", outputPath]
        }
        app.launch()
        dismissSystemAlerts()

        // Home opens first: the fixture's one project tab is in the tab drawer, and opens at its
        // newest exchange.
        let tabs = app.buttons.matching(NSPredicate(format: "label == 'Tabs'")).firstMatch
        XCTAssertTrue(tabs.waitForExistence(timeout: 30), "The Tabs button must exist")
        tabs.tap()
        // A tab that isn't working is listed under a collapsed "Idle" group.
        let idle = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'drawer.idle'")).firstMatch
        if idle.waitForExistence(timeout: 5), (idle.value as? String) == "Collapsed" {
            idle.tap()
        }
        let row = app.buttons
            .matching(NSPredicate(format: "identifier BEGINSWITH 'drawer.tab.' AND label BEGINSWITH 'Cantrip'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "The drawer must list the Cantrip tab")
        row.tap()
        let lastPrompt = app.staticTexts["Tab prompt \(exchanges): inspect cold scroll stability \(exchanges)"]
        XCTAssertTrue(lastPrompt.waitForExistence(timeout: 40), "The tab must open at exchange \(exchanges)")

        // The probe starts counting at the first scroll or streamed reply: scroll a little, then return.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.40))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        from.press(forDuration: 0.04, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.05)
        let latest = app.buttons["Scroll to latest message"]
        if latest.waitForExistence(timeout: 3), latest.isHittable {
            latest.tap()
        }

        let message = messageBox(in: app)
        XCTAssertTrue(message.waitForExistence(timeout: 10), "The message box must exist")
        message.tap()
        // One key first: it brings up the keyboard and takes the one pass SwiftUI gives a new view.
        app.typeText("a")
        Thread.sleep(forTimeInterval: 1.5)

        let before = try readProbe(env: env, app: app)
        XCTAssertTrue(before.interactiveWindowStarted, "The probe must be counting before typing starts")
        let started = Date()
        for character in Self.typed {
            app.typeText(String(character))
        }
        let typingSeconds = Date().timeIntervalSince(started)
        Thread.sleep(forTimeInterval: 1.5)
        let after = try readProbe(env: env, app: app)

        let keystrokes = Self.typed.count
        let windowSeconds = after.elapsedSeconds - before.elapsedSeconds
        let hitchMs = after.totalHitchMs - before.totalHitchMs
        let rebuilds = after.phaseCounts[Self.rowsPhase, default: 0] - before.phaseCounts[Self.rowsPhase, default: 0]
        let rebuildMs = after.phaseTotalsMs[Self.rowsPhase, default: 0] - before.phaseTotalsMs[Self.rowsPhase, default: 0]
        let stallsInWindow = after.stalls.filter { $0.t >= before.elapsedSeconds }.map(\.ms)
        let numbers: [String: Any] = [
            "tabExchanges": exchanges,
            "keystrokes": keystrokes,
            "typingSeconds": round2(typingSeconds),
            "windowSeconds": round2(windowSeconds),
            "frames": after.totalFrames - before.totalFrames,
            "hitchMs": round2(hitchMs),
            "hitchMsPerSec": round2(hitchMs / max(0.001, windowSeconds)),
            "hitchFrames": after.hitchFrames - before.hitchFrames,
            "droppedFrames8ms": after.droppedFrames8ms - before.droppedFrames8ms,
            "droppedFrames16ms": after.droppedFrames16ms - before.droppedFrames16ms,
            "maxStallMs": stallsInWindow.max() ?? 0,
            // The probe keeps its first 40 stalls: a full list means later ones are missing.
            "stallListFull": after.stalls.count >= 40,
            "rowRebuilds": rebuilds,
            "rowRebuildMs": round2(rebuildMs),
            "rowRebuildMaxMsWholeRun": after.phaseMaxMs[Self.rowsPhase, default: 0],
        ]
        let json = try JSONSerialization.data(withJSONObject: numbers, options: [.sortedKeys, .prettyPrinted])
        let text = String(decoding: json, as: UTF8.self)
        print("TYPING-PROBE \(String(decoding: try JSONSerialization.data(withJSONObject: numbers, options: [.sortedKeys]), as: UTF8.self))")
        let attachment = XCTAttachment(string: text)
        attachment.name = "typing-probe.json"
        attachment.lifetime = .keepAlways
        add(attachment)
        if let target = outputURL(env: env) {
            try? json.write(to: target, options: .atomic)
        }

        let value = (messageBox(in: app).value as? String) ?? ""
        XCTAssertTrue(value.hasSuffix(String(Self.typed.suffix(12))), "The typed text must be in the message box: \(value)")
        XCTAssertGreaterThan(after.totalFrames - before.totalFrames, 30, "The probe must sample frames while typing")

        // The counter is live: a new message in the tab does rebuild the rows.
        try post(baseURL: baseURL, path: "api/v1/qa/start-tab-thinking")
        XCTAssertTrue(app.staticTexts["Verify single bottom thinking mascot"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.2)
        let live = try readProbe(env: env, app: app)
        XCTAssertGreaterThan(live.phaseCounts[Self.rowsPhase, default: 0], after.phaseCounts[Self.rowsPhase, default: 0],
                             "A new message must rebuild the rows, or the rebuild counter isn't measuring")
        try post(baseURL: baseURL, path: "api/v1/qa/finish-tab-thinking")

        // A poll that changes the model may rebuild the rows; a keystroke may not.
        XCTAssertLessThanOrEqual(rebuilds * 4, keystrokes,
                                 "\(keystrokes) keystrokes rebuilt the transcript rows \(rebuilds) times (\(round2(rebuildMs)) ms)")
    }

    // MARK: - Helpers

    private func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }

    private func messageBox(in app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["chat.composer"]
        return field.exists ? field : app.textViews["chat.composer"]
    }

    private func outputURL(env: [String: String]) -> URL? {
        if let path = env["CANTRIP_UITEST_TYPING_OUTPUT"], !path.isEmpty { return URL(fileURLWithPath: path) }
        guard let probe = env["CANTRIP_UITEST_SMOOTHNESS_OUTPUT"], !probe.isEmpty else { return nil }
        return URL(fileURLWithPath: probe).deletingLastPathComponent().appendingPathComponent("typing-probe.json")
    }

    private func dismissSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"]
            guard deny.waitForExistence(timeout: 2) else { return }
            deny.tap()
        }
    }

    private func readProbe(env: [String: String], app: XCUIApplication) throws -> Probe {
        if let outputPath = env["CANTRIP_UITEST_SMOOTHNESS_OUTPUT"], !outputPath.isEmpty,
           let data = try? Data(contentsOf: URL(fileURLWithPath: outputPath)),
           let decoded = try? JSONDecoder().decode(Probe.self, from: data) {
            return decoded
        }
        let readout = app.otherElements["cantrip.qa.smoothnessMetrics"]
        XCTAssertTrue(readout.waitForExistence(timeout: 5), "The in-app smoothness readout must exist")
        let text = try XCTUnwrap(readout.value as? String, "The smoothness readout must hold JSON")
        return try JSONDecoder().decode(Probe.self, from: Data(text.utf8))
    }

    private func post(baseURL: URL, path: String) throws {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let done = DispatchSemaphore(value: 0)
        var status = 0
        URLSession.shared.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 5)
        XCTAssertEqual(status, 200, "POST /\(path) must return 200")
    }
}
