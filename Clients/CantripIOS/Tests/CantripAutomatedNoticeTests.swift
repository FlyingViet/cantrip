import XCTest
@testable import Hermes

final class CantripAutomatedNoticeTests: XCTestCase {
    private let waitPrompt = """
    (Automated: your wait “Waits for nightly build to finish” ended: process 77469 exited with status 0 after 23 min.)

    Its last output (/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log):
    ```
    1390.83 real   4544.44 user   1168.60 sys
         17215143936 maximum resident set size
    ```

    Do the step it was waiting for now, or say why not.
    """

    func testParsesWaitWakeUpExitZeroWithDurationAndLogPath() throws {
        let notice = try XCTUnwrap(CantripAutomatedNotice.parse(waitPrompt))
        XCTAssertEqual(notice.kind, .wait)
        XCTAssertEqual(notice.title, "Waits for nightly build to finish")
        XCTAssertEqual(notice.summary, "Automated follow-up ran after wait: Waits for nightly build to finish")
        XCTAssertEqual(notice.statusChip, "exit 0")
        XCTAssertEqual(notice.durationChip, "23 min")
        XCTAssertEqual(notice.tone, .success)
        XCTAssertEqual(notice.logPath, "/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log")
        XCTAssertEqual(notice.rawText, waitPrompt)
    }

    func testParsesWarningStatesNonZeroDeadlineAndStopped() throws {
        let failed = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: your wait \"Build archive\" ended: process 42 exited with status 1 after 45 s.)\n\n(This notice replaces 3 earlier ones from waits with the same title that ended while you worked: a; b; c.)"
        ))
        XCTAssertEqual(failed.title, "Build archive")
        XCTAssertEqual(failed.statusChip, "Failed · exit 1")
        XCTAssertEqual(failed.durationChip, "45 s")
        XCTAssertEqual(failed.earlierChip, "+3 earlier")
        XCTAssertEqual(failed.tone, .warning)

        let timeout = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: your wait “CI deploy (prod)” ended: it was still waiting at its deadline (14:30), so Cantrip stopped it.)"
        ))
        XCTAssertEqual(timeout.title, "CI deploy (prod)")
        XCTAssertEqual(timeout.statusChip, "Timed out")
        XCTAssertEqual(timeout.tone, .warning)

        let killed = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: your wait “Benchmark” ended: process 14125 ended without an exit status (it was stopped or killed) after about 8 min.)"
        ))
        XCTAssertEqual(killed.statusChip, "Stopped")
        XCTAssertEqual(killed.durationChip, "8 min")
        XCTAssertEqual(killed.tone, .warning)
    }

    func testParsesScheduledStepAndGenericAutomatedMessages() throws {
        let onTime = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\nCompare against baseline."
        ))
        XCTAssertEqual(onTime.kind, .scheduledStep)
        XCTAssertEqual(onTime.title, "Check run 32")
        XCTAssertEqual(onTime.summary, "Automated scheduled step: Check run 32")
        XCTAssertEqual(onTime.statusChip, "19:00")
        XCTAssertEqual(onTime.tone, .neutral)

        let late = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\n(Delivered late: Cantrip wasn't running at 19:00.)"
        ))
        XCTAssertEqual(late.statusChip, "Late · 19:00")
        XCTAssertEqual(late.tone, .warning)

        let generic = try XCTUnwrap(CantripAutomatedNotice.parse(
            "(Automated: Cantrip v2 is live.) Run the proofs."
        ))
        XCTAssertEqual(generic.kind, .automated)
        XCTAssertEqual(generic.title, "Cantrip v2 is live")
        XCTAssertEqual(generic.summary, "Automated follow-up: Cantrip v2 is live")
    }

    func testDoesNotHijackOrdinaryUserPrompts() {
        XCTAssertNil(CantripAutomatedNotice.parse("Can we turn (Automated: your wait “foo” ended: process 1 exited with status 0) into a small pill?"))
        XCTAssertNil(CantripAutomatedNotice.parse("(Automated: missing closing paren"))
        XCTAssertNil(CantripAutomatedNotice.parse("Ship the release build"))
    }

    func testRemoteMessageDecodesWithAndWithoutAdditiveMetadata() throws {
        let withMetaJSON = #"""
        {
          "id": "m-1",
          "role": "user",
          "text": "(Automated: your wait “Benchmark” ended: process 7 exited with status 0 after 5 min.)",
          "thinking": "",
          "activities": [],
          "automatedNotice": {
            "kind": "wait",
            "title": "Benchmark",
            "detail": "process 7 exited with status 0 after 5 min",
            "exitCode": 0,
            "duration": "5 min"
          }
        }
        """#
        let withMeta = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(withMetaJSON.utf8))
        let resolvedMeta = try XCTUnwrap(CantripAutomatedNotice.resolve(text: withMeta.presentedText, metadata: withMeta.automatedNotice))
        XCTAssertEqual(resolvedMeta.title, "Benchmark")
        XCTAssertEqual(resolvedMeta.statusChip, "exit 0")
        XCTAssertEqual(resolvedMeta.durationChip, "5 min")
        XCTAssertEqual(withMeta.presentedText, "(Automated: your wait “Benchmark” ended: process 7 exited with status 0 after 5 min.)")

        let legacyJSON = #"""
        {
          "id": "m-legacy",
          "role": "user",
          "text": "(Automated: your wait “Legacy wait” ended: process 9 exited with status 1 after 2 min.)",
          "thinking": "",
          "activities": []
        }
        """#
        let legacy = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.automatedNotice)
        let resolvedLegacy = try XCTUnwrap(CantripAutomatedNotice.resolve(text: legacy.presentedText, metadata: legacy.automatedNotice))
        XCTAssertEqual(resolvedLegacy.title, "Legacy wait")
        XCTAssertEqual(resolvedLegacy.statusChip, "Failed · exit 1")
        XCTAssertEqual(resolvedLegacy.tone, .warning)
    }

    func testQueueSummaryUsesParsedWaitTitleAndDetailWhenWaitTitleMissing() {
        let item = CantripRemoteQueuedPrompt(id: "q-wait", text: waitPrompt)
        let summary = CantripQueueItemSummary.make(for: item)
        XCTAssertTrue(summary.isWaitNotice)
        XCTAssertEqual(summary.title, "Waits for nightly build to finish")
        XCTAssertFalse(summary.excerpt?.contains("Its last output") ?? false)
        XCTAssertTrue(summary.excerpt?.contains("exited with status 0") ?? false)
    }
}
