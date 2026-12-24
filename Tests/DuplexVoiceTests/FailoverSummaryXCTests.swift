import Foundation
import XCTest
@testable import Cantrip

/// A resumed run that fails again on the same backend and model is one target tried twice. It used to
/// end with "All configured backends failed: 1. Copilot 2. Copilot" instead of the error itself.
@MainActor
final class FailoverSummaryXCTests: XCTestCase {
    private func decision(firstTried first: BackendKind) -> ChatSession.FailoverDecision {
        let settings = AppSettings.shared, saved = settings.limitFallbackEntries
        settings.limitFallbackEntries = []
        defer {
            settings.limitFallbackEntries = saved
            BackendLimitTracker.shared.clear()
        }
        let chat = ChatSession()
        chat.currentRunPrompt = "Carry on"
        chat.currentRunMode = .single
        chat.currentRunBackend = .copilot
        chat.currentRunAttempts = [.init(backend: first, model: chat.runModel(for: first), label: first.rawValue, reason: "HTTP 503")]
        return chat.automaticFailover(after: "HTTP 503 Service Unavailable")
    }

    func testOneTargetTwiceKeepsItsOwnError() {
        guard case .none = decision(firstTried: .copilot) else {
            return XCTFail("one backend failing twice was summed up as every backend failing")
        }
    }

    func testTwoTargetsAreStillSummedUp() {
        guard case .exhausted(let summary) = decision(firstTried: .claudeCode) else {
            return XCTFail("two failed backends need the summary")
        }
        XCTAssertTrue(summary.hasPrefix("All configured backends failed:"), summary)
    }
}
