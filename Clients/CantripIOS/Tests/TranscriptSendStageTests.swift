import XCTest
@testable import Hermes

final class TranscriptSendStageTests: XCTestCase {
    func testNonSendInitialStateHasZeroSpacerAndIsInactive() {
        var stage = TranscriptSendStageState()
        XCTAssertFalse(stage.isActive)
        XCTAssertFalse(stage.isHoldingPromptAtTop)
        XCTAssertEqual(stage.spacerHeight, 0)

        // Layout updates on non-send opens never reserve trailing spacer height.
        stage.updateLayout(realContentHeight: 1400, viewportHeight: 700, visibleMaxY: 1400)
        XCTAssertFalse(stage.isActive)
        XCTAssertEqual(stage.spacerHeight, 0)
    }

    func testSendStageShrinksOneToOneAsStreamedTokensGrowAndCollapsesAtViewportFill() {
        var stage = TranscriptSendStageState()
        let viewport: CGFloat = 700
        let priorRealHeight: CGFloat = 2400
        let anchorID = AnyHashable("outbox:test-1")

        stage.beginSend(
            priorRealContentHeight: priorRealHeight,
            viewportHeight: viewport,
            wasEmpty: false,
            anchorID: anchorID
        )
        XCTAssertTrue(stage.isActive)
        XCTAssertTrue(stage.isHoldingPromptAtTop)
        XCTAssertEqual(stage.anchorID, anchorID)
        XCTAssertEqual(stage.baselineContentHeight, priorRealHeight - TranscriptSendStagePolicy.topMargin)

        let baseline = stage.baselineContentHeight

        // User prompt bubble arrives (~64 pt): total height (real + spacer) stays mathematically invariant.
        let real1 = baseline + 64
        stage.updateLayout(realContentHeight: real1, viewportHeight: viewport, visibleMaxY: baseline + viewport)
        let expectedTotal = baseline + viewport - TranscriptSendStagePolicy.topMargin
        XCTAssertEqual(real1 + stage.spacerHeight, expectedTotal, accuracy: 0.5)
        XCTAssertTrue(stage.isHoldingPromptAtTop)

        // Streamed assistant tokens arrive (+240 pt -> exchangeHeight 304 pt): total height remains constant.
        let real2 = baseline + 304
        stage.updateLayout(realContentHeight: real2, viewportHeight: viewport, visibleMaxY: baseline + viewport)
        XCTAssertEqual(real2 + stage.spacerHeight, expectedTotal, accuracy: 0.5)
        XCTAssertTrue(stage.isHoldingPromptAtTop)

        // Reply grows to fill the viewport (exchangeHeight >= viewport - topMargin): spacer collapses cleanly to 0.
        let real3 = baseline + viewport
        stage.updateLayout(realContentHeight: real3, viewportHeight: viewport, visibleMaxY: real3)
        XCTAssertEqual(stage.spacerHeight, 0)
        XCTAssertFalse(stage.isActive)
        XCTAssertFalse(stage.isHoldingPromptAtTop)
    }

    func testManualScrollAwayImmediatelyDisengagesAndCollapsesSilentlyAboveRealContent() {
        var stage = TranscriptSendStageState()
        stage.beginSend(
            priorRealContentHeight: 3000,
            viewportHeight: 700,
            wasEmpty: false,
            anchorID: AnyHashable(UUID())
        )
        let realHeight = stage.baselineContentHeight + 80
        stage.updateLayout(realContentHeight: realHeight, viewportHeight: 700, visibleMaxY: stage.baselineContentHeight + 700)
        XCTAssertTrue(stage.isHoldingPromptAtTop)
        let spacerBeforeScroll = stage.spacerHeight
        XCTAssertGreaterThan(spacerBeforeScroll, 400)

        // User starts dragging up while the bottom of the viewport still overlaps the trailing spacer:
        // stop holding immediately without yanking the spacer out from under their finger.
        stage.handleUserScroll(visibleMaxY: realHeight + 120, realContentHeight: realHeight)
        XCTAssertTrue(stage.userScrolledAway)
        XCTAssertFalse(stage.isHoldingPromptAtTop)
        XCTAssertEqual(stage.spacerHeight, spacerBeforeScroll)

        // Streaming tokens arrive while the user is scrolled up: spacer never re-engages or steals scroll.
        stage.updateLayout(realContentHeight: realHeight + 60, viewportHeight: 700, visibleMaxY: realHeight + 90)
        XCTAssertTrue(stage.userScrolledAway)
        XCTAssertFalse(stage.isHoldingPromptAtTop)

        // Once the user scrolls up past the end of real content, the offscreen spacer collapses silently to 0.
        stage.updateLayout(realContentHeight: realHeight + 60, viewportHeight: 700, visibleMaxY: realHeight - 50)
        XCTAssertEqual(stage.spacerHeight, 0)
        XCTAssertFalse(stage.isActive)
    }

    func testAdaptsToFoldedIPhoneAndUnfoldedDuoViewportResizesAndEmptyFirstSend() {
        var stage = TranscriptSendStageState()
        // First message in an empty chat starts at baseline 0 even if empty-state view was tall.
        stage.beginSend(
            priorRealContentHeight: 320,
            viewportHeight: 620,
            wasEmpty: true,
            anchorID: AnyHashable("outbox:first")
        )
        XCTAssertEqual(stage.baselineContentHeight, 0)
        stage.updateLayout(realContentHeight: 90, viewportHeight: 620, visibleMaxY: 620)
        XCTAssertEqual(stage.spacerHeight, 620 - 90 - TranscriptSendStagePolicy.topMargin, accuracy: 0.5)

        // Unfolded iPhone Duo landscape viewport is shorter (~420 pt): spacer shrinks immediately.
        stage.updateLayout(realContentHeight: 90, viewportHeight: 420, visibleMaxY: 420)
        XCTAssertEqual(stage.spacerHeight, 420 - 90 - TranscriptSendStagePolicy.topMargin, accuracy: 0.5)

        // Reduce Motion disables animated send transition cleanly.
        XCTAssertNil(TranscriptSendStagePolicy.scrollAnimation(reduceMotion: true))
        XCTAssertNotNil(TranscriptSendStagePolicy.scrollAnimation(reduceMotion: false))
    }
}
