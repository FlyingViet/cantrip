import Foundation
import XCTest

/// End-to-end live SSE streaming smoothness, scroll-anchor stability, pagination, and post-turn
/// protocol/smart-card reconciliation UI test driven against `Scripts/ui-smoothness-fixture-host.py`.
///
/// Requires:
///   TEST_RUNNER_CANTRIP_UITEST_REMOTE_URL=http://127.0.0.1:<port>
///   TEST_RUNNER_CANTRIP_UITEST_REMOTE_TOKEN=smoothness-qa-token
final class CantripStreamingSmoothnessUITests: XCTestCase {
    private struct SmoothnessMetrics: Decodable {
        let totalFrames: Int
        let elapsedSeconds: Double
        let totalHitchMs: Double
        let hitchTimeRatioMsPerSec: Double
        let streamingElapsedSeconds: Double
        let streamingHitchTimeRatioMsPerSec: Double
        let droppedFrames8ms: Int
        let droppedFrames16ms: Int
        let maxMainThreadStallMs: Double
        let streamingSamples: Int
        let maxStreamingAnchorDriftPt: Double
        let prependSamples: Int
        let maxPrependAnchorDriftPt: Double
        let unexpectedScrollReversals: Int
    }

    func testLiveSSEStreamingSmoothnessScrollStabilityAndCardReconciliation() throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlStr = env["CANTRIP_UITEST_REMOTE_URL"], !urlStr.isEmpty else {
            throw XCTSkip("Start Scripts/ui-smoothness-fixture-host.py and set CANTRIP_UITEST_REMOTE_URL")
        }
        let token = env["CANTRIP_UITEST_REMOTE_TOKEN"] ?? "smoothness-qa-token"
        let baseURL = try XCTUnwrap(URL(string: urlStr))

        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-CantripUITestRemoteURL", urlStr,
            "-CantripUITestRemoteToken", token,
            "-CantripUITestLane", "home",
            "-CantripUITestSmoothnessProbe", "YES",
        ]
        if let outputPath = env["CANTRIP_UITEST_SMOOTHNESS_OUTPUT"], !outputPath.isEmpty {
            app.launchArguments += ["-CantripUITestSmoothnessOutput", outputPath]
        }
        app.launch()
        dismissSystemAlerts()

        // 1. Confirm Home transcript opened cleanly at latest exchange (Prompt 20).
        let prompt20 = app.staticTexts["Prompt 20: verify transcript scroll step 20"]
        XCTAssertTrue(prompt20.waitForExistence(timeout: 30), "Home transcript must open at Prompt 20")

        let transcript = transcriptElement(in: app)
        XCTAssertTrue(transcript.waitForExistence(timeout: 10), "Native UICollectionView transcript must exist")

        // Wait until the app's SSE stream is connected to the fixture host so tokens stream over real SSE.
        let sseConnected = waitUntil(timeout: 12) {
            (self.fetchQAStatus(baseURL: baseURL)?["sse_clients"] as? Int ?? 0) >= 1
        }
        XCTAssertTrue(sseConnected, "App must connect live SSE stream before starting streaming phase")

        // Ensure transcript is pinned to latest before starting Phase A so live SSE tokens stream
        // directly on screen in full view of `sim-watch`.
        let preLatestButton = app.buttons["Scroll to latest message"]
        if preLatestButton.exists && preLatestButton.isHittable {
            preLatestButton.tap()
            Thread.sleep(forTimeInterval: 0.35)
        }

        // Phase A — Pure live SSE streaming + post-turn protocol strip & card mount.
        try postEndpoint(baseURL: baseURL, path: "api/v1/qa/start-stream")
        let finished = waitUntil(timeout: 25) {
            self.fetchQAStatus(baseURL: baseURL)?["stream_finished"] as? Bool == true
        }
        XCTAssertTrue(finished, "Loopback SSE fixture stream 1 must finish cleanly")
        Thread.sleep(forTimeInterval: 0.9)

        // Phase B — Second live SSE stream with real mid-stream finger drag, parked anchor check,
        // and human-paced upward drags triggering `?before=` older-message pagination prepend.
        try postEndpoint(baseURL: baseURL, path: "api/v1/qa/start-stream-2")
        Thread.sleep(forTimeInterval: 0.65)
        let dragFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        // Leave the growing tail on screen and avoid flinging it out of the reuse window.
        let dragTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        dragFrom.press(forDuration: 0.04, thenDragTo: dragTo, withVelocity: .slow, thenHoldForDuration: 0.35)

        let finished2 = waitUntil(timeout: 20) {
            self.fetchQAStatus(baseURL: baseURL)?["stream2_finished"] as? Bool == true
        }
        XCTAssertTrue(finished2, "Loopback SSE fixture stream 2 must finish cleanly")
        Thread.sleep(forTimeInterval: 0.4)

        let pageDragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let pageDragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        for _ in 0..<6 {
            if ((fetchQAStatus(baseURL: baseURL)?["older_pages_served"] as? Int) ?? 0) >= 1 {
                break
            }
            pageDragStart.press(forDuration: 0.04, thenDragTo: pageDragEnd, withVelocity: .default, thenHoldForDuration: 0.02)
            Thread.sleep(forTimeInterval: 0.3)
        }
        let olderServed = (fetchQAStatus(baseURL: baseURL)?["older_pages_served"] as? Int) ?? 0
        XCTAssertGreaterThanOrEqual(olderServed, 1, "Scrolling upward must prefetch and splice older message page")
        Thread.sleep(forTimeInterval: 0.5)

        // Phase C — Scroll smoothly back down to bottom and verify post-turn clean text, rendered
        // structured smart card / handoff card, and ZERO leaked raw protocol/card JSON.
        let downFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.66))
        let downTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let finalMarker = app.textViews
            .matching(NSPredicate(format: "value CONTAINS 'Streamed reply complete' OR label CONTAINS 'Streamed reply complete'"))
            .firstMatch
        // At the bottom the hidden button stays in the accessibility tree, disabled: `exists` alone
        // is always true there, and the look back up below would never run.
        func isAboveBottom() -> Bool { preLatestButton.exists && preLatestButton.isEnabled }
        for _ in 0..<3 where !finalMarker.exists {
            if !isAboveBottom() { break }
            downFrom.press(forDuration: 0.04, thenDragTo: downTo, withVelocity: .slow, thenHoldForDuration: 0.04)
            Thread.sleep(forTimeInterval: 0.30)
        }
        // A folded viewport can fit the second turn but not the first turn's footer.
        let looksBackUp = !finalMarker.exists && !isAboveBottom()
        if looksBackUp {
            for _ in 0..<3 where !finalMarker.exists {
                downTo.press(forDuration: 0.04, thenDragTo: downFrom, withVelocity: .slow, thenHoldForDuration: 0.15)
            }
        }
        Thread.sleep(forTimeInterval: 0.35)

        XCTAssertTrue(
            finalMarker.waitForExistence(timeout: 10),
            "Post-turn stripped final text must render after SSE turnComplete"
        )
        let cardRendered = app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS 'Smoothness check card' OR label CONTAINS 'Option A UIKit smoothness check'"))
            .firstMatch
        XCTAssertTrue(
            cardRendered.waitForExistence(timeout: 6),
            "Structured smart card or handoff card must render after turn completion"
        )
        // Inspect the rendered text view value directly to confirm zero leaked protocol/card JSON
        // without triggering two extra full-window XCTAutomationSupport AX tree walks.
        let renderedProse = (finalMarker.value as? String) ?? finalMarker.label
        XCTAssertFalse(
            renderedProse.contains("cantrip-delegate") || renderedProse.contains("\"tabID\""),
            "Raw cantrip-delegate/card protocol JSON leaked into rendered reply text"
        )
        XCTAssertFalse(
            app.staticTexts["cantrip-delegate"].exists,
            "Raw cantrip-delegate block leaked into StaticText"
        )

        // Verify the in-app accessibility telemetry readout is mounted and readable, then enforce
        // the anchor-drift and zero-reversal limits
        // directly from the single genuine `smoothness-probe.json` written by the app itself.
        let metricsElement = app.otherElements["cantrip.qa.smoothnessMetrics"]
        XCTAssertTrue(metricsElement.waitForExistence(timeout: 5), "In-app smoothness probe readout must exist")
        let (metrics, rawJSON) = try readProbeFromFileOrAX(env: env, app: app)
        let attachment = XCTAttachment(string: rawJSON)
        attachment.name = "smoothness-probe-metrics.json"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertGreaterThan(metrics.totalFrames, 0, "The probe must have run")
        XCTAssertGreaterThan(metrics.streamingElapsedSeconds, 2.0, "Probe must measure >= 2s of active streaming & scrolling")
        // Information only: hitch time follows how busy the Mac is (the same commit measured 11.05
        // ms/s loaded and 6.18 quiet), so it is never pass/fail (owner's decision, 2026-12-21).
        print("smoothness, not pass/fail: streaming hitch \(metrics.streamingHitchTimeRatioMsPerSec) ms/s, "
            + "full run \(metrics.hitchTimeRatioMsPerSec) ms/s, longest stall \(metrics.maxMainThreadStallMs) ms")
        XCTAssertGreaterThan(metrics.streamingSamples, 0, "Measure a live resize while dragging or parked")
        XCTAssertLessThanOrEqual(
            metrics.maxStreamingAnchorDriftPt,
            2.0,
            "Streaming anchor drift must stay <= 2 pt (observed \(metrics.maxStreamingAnchorDriftPt) pt across \(metrics.streamingSamples) samples)"
        )
        XCTAssertLessThanOrEqual(
            metrics.maxPrependAnchorDriftPt,
            2.0,
            "Pagination prepend anchor drift must stay <= 2 pt (observed \(metrics.maxPrependAnchorDriftPt) pt across \(metrics.prependSamples) samples)"
        )
        XCTAssertEqual(
            metrics.unexpectedScrollReversals,
            0,
            "Must observe 0 unexpected programmatic scroll reversals while user is scrolling"
        )

        // Phase D — Scroll up slightly (Latest button must appear and be hittable), then scroll
        // all the way back down to the bottom (Latest button must automatically disappear).
        let latestBtn = app.buttons["Scroll to latest message"]
        if looksBackUp {
            // The button goes to the bottom at once; from this far up the recording counts that as a jump.
            for _ in 0..<4 where isAboveBottom() {
                downFrom.press(forDuration: 0.04, thenDragTo: downTo, withVelocity: .slow, thenHoldForDuration: 0.04)
                Thread.sleep(forTimeInterval: 0.30)
            }
        }
        if latestBtn.exists && latestBtn.isHittable {
            latestBtn.tap()
            XCTAssertTrue(waitUntil(timeout: 5) { !latestBtn.exists || !latestBtn.isHittable })
        }
        let nudgeUpFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.36))
        let nudgeUpTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
        nudgeUpFrom.press(forDuration: 0.04, thenDragTo: nudgeUpTo, withVelocity: .slow, thenHoldForDuration: 0.04)
        let latestShown = waitUntil(timeout: 5) { latestBtn.exists && latestBtn.isHittable }
        XCTAssertTrue(
            latestShown,
            "Scrolling up slightly from the bottom must show the hittable Latest button"
        )

        let backDownFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.68))
        let backDownTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24))
        for _ in 0..<2 where latestBtn.exists && latestBtn.isHittable {
            backDownFrom.press(forDuration: 0.04, thenDragTo: backDownTo, withVelocity: .slow, thenHoldForDuration: 0.04)
            Thread.sleep(forTimeInterval: 0.35)
        }
        let latestDismissed = waitUntil(timeout: 5) { !latestBtn.exists || !latestBtn.isHittable }
        XCTAssertTrue(
            latestDismissed,
            "Scrolling all the way back down to the bottom must automatically hide the Latest button"
        )

        let quote = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'cantrip-thread-tag-'")).firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 5))
        let activity = app.descendants(matching: .any)["cantrip.reasoning.chip.20000000-0000-0000-0000-000000000202"]
        let resultHeader = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH 'Handoff. Done in tab, Cantrip'")).firstMatch
        let replies = app.buttons.matching(NSPredicate(format: "label == 'Reply to this response'"))
        let spacingShot = XCTAttachment(screenshot: app.screenshot())
        spacingShot.name = "home-thread-spacing"
        spacingShot.lifetime = .keepAlways
        add(spacingShot)
        XCTAssertTrue(activity.exists)
        XCTAssertTrue(resultHeader.exists)
        let replyButton = try XCTUnwrap(replies.allElementsBoundByIndex.last)
        XCTAssertGreaterThanOrEqual(replyButton.frame.minY, activity.frame.maxY)
        XCTAssertGreaterThan(quote.frame.minY, replyButton.frame.maxY, "Thread quote covered the previous answer's footer")
        XCTAssertGreaterThan(resultHeader.frame.minY, quote.frame.maxY, "Handoff covered its own thread quote")

        // Phase E — Enter the project tab ("Cantrip") with 18 varied-height cold unmeasured
        // exchanges and IMMEDIATELY scroll upward across cold self-sizing rows (verifying zero
        // snap-to-bottom-and-back-up jumps), then verify only the single bottom thinking mascot
        // renders while thinking/sending.
        let openTabQuery = app.buttons.matching(NSPredicate(format: "label == 'Open Cantrip tab'"))
        let foundOpenTab = waitUntil(timeout: 8) {
            openTabQuery.allElementsBoundByIndex.contains { $0.exists && $0.isHittable }
        }
        XCTAssertTrue(
            foundOpenTab,
            "Handoff card Open Cantrip tab button must be visible and hittable at bottom of Home for Phase E"
        )
        let openTabBtn = openTabQuery.allElementsBoundByIndex.last { $0.exists && $0.isHittable } ?? openTabQuery.firstMatch
        openTabBtn.tap()
        let tabBottomReply = app.textViews
            .matching(NSPredicate(format: "value CONTAINS 'Summary paragraph for tab exchange 18' OR label CONTAINS 'Summary paragraph for tab exchange 18'"))
            .firstMatch
        XCTAssertTrue(
            tabBottomReply.waitForExistence(timeout: 12),
            "Opening Cantrip tab must mount its transcript at the latest message"
        )

        // Immediately start continuous upward drags right after tab entry through cold cells!
        let tabDragFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.34))
        let tabDragTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        for _ in 0..<3 {
            tabDragFrom.press(forDuration: 0.03, thenDragTo: tabDragTo, withVelocity: .default, thenHoldForDuration: 0.02)
            Thread.sleep(forTimeInterval: 0.16)
        }
        let tabLatestVisible = waitUntil(timeout: 4) { latestBtn.exists && latestBtn.isHittable }
        XCTAssertTrue(
            tabLatestVisible,
            "Scrolling upward immediately after entering a tab must stay scrolled up (never snap back to bottom)"
        )

        // Scroll smoothly back to the bottom of the tab, then enter empty thinking state and
        // verify ONLY the single bottom mascot+status row appears (no duplicate upper inline mascot).
        let tabDownFrom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.66))
        let tabDownTo = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28))
        for _ in 0..<10 where latestBtn.exists && latestBtn.isHittable {
            tabDownFrom.press(forDuration: 0.04, thenDragTo: tabDownTo, withVelocity: .slow, thenHoldForDuration: 0.04)
            Thread.sleep(forTimeInterval: 0.18)
        }
        let tabLatestDismissed = waitUntil(timeout: 5) { !latestBtn.exists || !latestBtn.isHittable }
        XCTAssertTrue(
            tabLatestDismissed,
            "Scrolling smoothly back to the bottom of the tab must auto-dismiss Latest"
        )

        try postEndpoint(baseURL: baseURL, path: "api/v1/qa/start-tab-thinking")
        let sendingStatus = app.staticTexts["Sending to Cantrip…"]
        let workingRow = app.otherElements["cantrip.activityBar.workingRow"]
        let thinkingPrompt = app.staticTexts["Verify single bottom thinking mascot"]
        XCTAssertTrue(
            sendingStatus.waitForExistence(timeout: 8),
            "Bottom activity bar status row must appear while sending/thinking"
        )
        XCTAssertTrue(
            workingRow.exists || sendingStatus.exists,
            "Single bottom thinking indicator row must be mounted while thinking"
        )
        XCTAssertTrue(
            thinkingPrompt.waitForExistence(timeout: 8),
            "Empty streaming turn prompt must mount above the bottom thinking indicator"
        )
        XCTAssertFalse(
            app.otherElements["cantrip.turn.inlineThinkingMascot"].exists,
            "Upper duplicate inline thinking mascot must NOT render inside TurnView when bottom activity bar is active"
        )
        let shot = XCUIScreen.main.screenshot()
        let shotAttachment = XCTAttachment(screenshot: shot)
        shotAttachment.name = "thinking-single-mascot.png"
        shotAttachment.lifetime = .keepAlways
        add(shotAttachment)
        if let shotPath = env["CANTRIP_UITEST_THINKING_SCREENSHOT"], !shotPath.isEmpty {
            try? shot.pngRepresentation.write(to: URL(fileURLWithPath: shotPath))
        }
        let progressID = "30000000-0000-0000-0000-000000000002"
        let chipID = "cantrip.reasoning.chip.\(progressID)"
        func progressChip(_ title: String) -> XCUIElement {
            app.descendants(matching: .any).matching(
                NSPredicate(format: "identifier == %@ AND label CONTAINS %@", chipID, title)
            ).firstMatch
        }
        let expanded = app.descendants(matching: .any)["cantrip.reasoning.inline.expanded.\(progressID)"]
        for (phase, title) in [("step", "Checking files"), ("summary", "Review in progress")] {
            try postEndpoint(baseURL: baseURL, path: "api/v1/qa/\(phase)")
            XCTAssertTrue(progressChip(title).waitForExistence(timeout: 5), "Missing live title: \(title)")
            XCTAssertFalse(expanded.exists, "Progress must not open the disclosure")
        }
        let before = try XCTUnwrap(fetchQAStatus(baseURL: baseURL))
        let connections = try XCTUnwrap(before["tab_connections"] as? Int)
        let cursor = try XCTUnwrap(before["tab_seq"] as? Int)
        XCTAssertGreaterThan(connections, 0)
        try postEndpoint(baseURL: baseURL, path: "api/v1/qa/reconnect")
        // Wait on the fixture during the retry backoff, not repeated full-window AX snapshots.
        XCTAssertTrue(waitUntil(timeout: 12) { self.fetchQAStatus(baseURL: baseURL)?["recovered_delta"] as? Bool == true })
        let after = try XCTUnwrap(fetchQAStatus(baseURL: baseURL))
        XCTAssertGreaterThan(try XCTUnwrap(after["tab_connections"] as? Int), connections)
        XCTAssertEqual(after["tab_last_event_id"] as? String, String(cursor))
        let chip = progressChip("Review complete")
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        XCTAssertTrue(chip.label.contains("1 step"))
        XCTAssertFalse(expanded.exists)
        XCTAssertTrue(app.textViews.matching(NSPredicate(format: "value CONTAINS 'Waiting for checks.' OR label CONTAINS 'Waiting for checks.'")).firstMatch.exists)
        let progressShot = XCTAttachment(screenshot: app.screenshot())
        progressShot.name = "reconnected-progress"
        progressShot.lifetime = .keepAlways
        add(progressShot)
        try postEndpoint(baseURL: baseURL, path: "api/v1/qa/finish-tab-thinking")
        Thread.sleep(forTimeInterval: 0.25)

        let (postTabMetrics, _) = try readProbeFromFileOrAX(env: env, app: app)
        XCTAssertEqual(
            postTabMetrics.unexpectedScrollReversals,
            0,
            "Tab-entry immediate upward scroll must record 0 unexpected scroll reversals"
        )
    }

    // MARK: - Helpers

    private func transcriptElement(in app: XCUIApplication) -> XCUIElement {
        let collection = app.collectionViews["cantrip.transcript"]
        if collection.exists { return collection }
        return app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.scrollViews.firstMatch
    }

    private func visiblePromptLabel(in app: XCUIApplication) -> String? {
        let screen = app.windows.firstMatch.frame
        let prompts = app.staticTexts
            .matching(NSPredicate(format: "label BEGINSWITH 'Prompt '"))
            .allElementsBoundByIndex
        return prompts.first { $0.frame.minY > screen.minY + 120 && $0.frame.maxY < screen.maxY - 180 }?.label
    }

    private func assertNoLeakedProtocolJSON(in app: XCUIApplication, stage: String) {
        let leakedTextView = app.textViews
            .matching(NSPredicate(
                format: "value CONTAINS 'cantrip-delegate' OR value CONTAINS '\"tabID\"' OR label CONTAINS 'cantrip-delegate'"
            ))
            .firstMatch
        XCTAssertFalse(
            leakedTextView.exists,
            "Raw cantrip-delegate/card protocol JSON leaked into UITextView during \(stage)"
        )
        let leakedStatic = app.staticTexts
            .matching(NSPredicate(
                format: "label CONTAINS 'cantrip-delegate' OR label CONTAINS '\"tabID\"'"
            ))
            .firstMatch
        XCTAssertFalse(
            leakedStatic.exists,
            "Raw cantrip-delegate/card protocol JSON leaked into StaticText during \(stage)"
        )
    }

    private func dismissSystemAlerts() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 {
            let deny = springboard.buttons["Don’t Allow"]
            guard deny.waitForExistence(timeout: 2) else { return }
            deny.tap()
        }
    }

    private func readProbeFromFileOrAX(env: [String: String], app: XCUIApplication) throws -> (SmoothnessMetrics, String) {
        if let outputPath = env["CANTRIP_UITEST_SMOOTHNESS_OUTPUT"],
           !outputPath.isEmpty,
           let fileData = try? Data(contentsOf: URL(fileURLWithPath: outputPath)),
           let decoded = try? JSONDecoder().decode(SmoothnessMetrics.self, from: fileData) {
            return (decoded, String(decoding: fileData, as: UTF8.self))
        }
        let metricsElement = app.otherElements["cantrip.qa.smoothnessMetrics"]
        XCTAssertTrue(metricsElement.waitForExistence(timeout: 5), "In-app smoothness probe readout must exist")
        let text = try XCTUnwrap(metricsElement.value as? String, "Smoothness probe must expose JSON accessibilityValue")
        return (try JSONDecoder().decode(SmoothnessMetrics.self, from: Data(text.utf8)), text)
    }

    private func postEndpoint(baseURL: URL, path: String) throws {
        var req = URLRequest(url: baseURL.appendingPathComponent(path))
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let sem = DispatchSemaphore(value: 0)
        var statusCode = 0
        URLSession.shared.dataTask(with: req) { _, resp, _ in
            statusCode = (resp as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 5)
        XCTAssertEqual(statusCode, 200, "POST /\(path) must return HTTP 200")
    }

    private func fetchQAStatus(baseURL: URL) -> [String: Any]? {
        let req = URLRequest(url: baseURL.appendingPathComponent("api/v1/qa/status"))
        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any]?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                result = obj
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 3)
        return result
    }

    private func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.15)
        }
        return condition()
    }
}
