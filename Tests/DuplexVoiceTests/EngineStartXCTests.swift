import XCTest
@testable import Cantrip

/// The window app asks launchd for the background engine from its 2 s timer on the main thread.
/// The request (registering the agent, `launchctl kickstart`) must run elsewhere, one at a time,
/// and a kickstart that exits 0 must not count as a running engine.
final class EngineStartXCTests: XCTestCase {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _threads: [Bool] = []
        private var _errors: [String?] = []
        func ranOnMain(_ value: Bool) { lock.lock(); _threads.append(value); lock.unlock() }
        func saved(_ value: String?) { lock.lock(); _errors.append(value); lock.unlock() }
        var threads: [Bool] { lock.lock(); defer { lock.unlock() }; return _threads }
        var errors: [String?] { lock.lock(); defer { lock.unlock() }; return _errors }
    }

    private struct Refused: LocalizedError {
        var errorDescription: String? { "macOS didn't register the agent" }
    }

    /// The start blocks (a slow launchd) until this thread lets it go: `begin` must return before
    /// that, with the start running on another thread.
    @MainActor
    func testStartRunsOffTheMainThreadAndOneAtATime() async {
        let recorder = Recorder()
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let starter = EngineStart(start: {
            recorder.ranOnMain(Thread.isMainThread)
            entered.signal()
            // Bounded, so a start that runs on the caller's thread fails the test instead of hanging it.
            _ = release.wait(timeout: .now() + 5)
        }, saveError: { recorder.saved($0) })

        let done = expectation(description: "the start reported")
        var outcome: EngineStart.Outcome?
        let began = Date()
        XCTAssertTrue(starter.begin { outcome = $0; done.fulfill() })
        XCTAssertLessThan(Date().timeIntervalSince(began), 1, "begin waited for the start")
        XCTAssertTrue(starter.running)
        XCTAssertNil(outcome, "the start reported before it was let go")

        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success, "the start never ran")
        XCTAssertEqual(recorder.threads, [false], "the start ran on the main thread")
        // A second request while the first hasn't returned runs nothing.
        XCTAssertFalse(starter.begin { _ in XCTFail("an overlapping start reported") })

        release.signal()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(outcome, .requested)
        XCTAssertFalse(starter.running)
        XCTAssertEqual(recorder.threads, [false], "the overlapping request ran a second start")

        // And the next one runs again.
        let again = expectation(description: "the second start reported")
        release.signal()
        XCTAssertTrue(starter.begin { _ in again.fulfill() })
        await fulfillment(of: [again], timeout: 5)
        XCTAssertEqual(recorder.threads, [false, false])
    }

    /// launchd reports every kickstart as a success, also when it can't spawn the engine: the
    /// error from an earlier start stays until an engine holds the host lock.
    @MainActor
    func testARequestedStartIsNotASuccessUntilTheEngineAppears() async {
        let recorder = Recorder()
        let fails = ManagedFlag(true)
        let starter = EngineStart(start: { if fails.value { throw Refused() } }, saveError: { recorder.saved($0) })

        let failed = expectation(description: "the failing start reported")
        var outcomes: [EngineStart.Outcome] = []
        starter.begin { outcomes.append($0); failed.fulfill() }
        await fulfillment(of: [failed], timeout: 5)
        XCTAssertEqual(outcomes, [.failed("macOS didn't register the agent")])
        XCTAssertEqual(recorder.errors, ["macOS didn't register the agent"])

        fails.value = false
        let requested = expectation(description: "the accepted start reported")
        starter.begin { outcomes.append($0); requested.fulfill() }
        await fulfillment(of: [requested], timeout: 5)
        XCTAssertEqual(outcomes.last, .requested)
        XCTAssertEqual(recorder.errors, ["macOS didn't register the agent"], "an accepted kickstart cleared the error")

        starter.engineAppeared()
        XCTAssertEqual(recorder.errors, ["macOS didn't register the agent", nil])
    }

    private final class ManagedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
}
