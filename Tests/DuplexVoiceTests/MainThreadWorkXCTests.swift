import XCTest
@testable import Cantrip

/// Long steps on the main thread are named in the log, so a stall whose stack sample came too late
/// can still be told apart from the others.
final class MainThreadWorkXCTests: XCTestCase {
    private var original: ((StaticString, Int) -> Void)!
    private let lock = NSLock()
    private var reported: [(step: String, ms: Int)] = []
    private var steps: [String] { lock.withLock { reported.map(\.step) } }

    override func setUp() {
        super.setUp()
        original = MainThreadWork.report
        MainThreadWork.report = { [weak self] step, ms in
            guard let self else { return }
            self.lock.withLock { self.reported.append(("\(step)", ms)) }
        }
    }

    override func tearDown() {
        MainThreadWork.report = original
        super.tearDown()
    }

    func testOnlyALongStepOnTheMainThreadIsReported() throws {
        XCTAssertTrue(Thread.isMainThread)
        XCTAssertEqual(MainThreadWork.step("quick") { 7 }, 7)
        XCTAssertEqual(steps, [])
        MainThreadWork.step("slow") { Thread.sleep(forTimeInterval: 0.3) }
        XCTAssertEqual(steps, ["slow"])
        XCTAssertGreaterThanOrEqual(lock.withLock { reported[0].ms }, 300)

        struct Failed: Error {}
        XCTAssertThrowsError(try MainThreadWork.step("throws", limit: 0) { throw Failed() })
        XCTAssertEqual(steps, ["slow", "throws"], "a step that fails is reported too")

        let done = expectation(description: "background")
        DispatchQueue.global().async {
            MainThreadWork.step("background", limit: 0) {}
            done.fulfill()
        }
        wait(for: [done], timeout: 10)
        XCTAssertEqual(steps, ["slow", "throws"], "work off the main thread isn't")
    }

    /// The 3:34 AM stall's situation: a finished background run's transcript is deleted on the main
    /// thread and something in it is slow. Here another writer holds the database for a while.
    @MainActor
    func testASlowRetireNamesTheStepThatWasSlow() throws {
        let store = StateStore.shared  // a scratch store under XCTest
        let runID = UUID()
        try store.saveMessages(sessionID: runID, messages: [ChatMessage(role: .assistant, text: "done")],
                               sessionTitle: "Background run")
        let run = ChatSession(id: runID, cantripHomeRun: true)  // opened first: it reads the store too
        let holding = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            try? store.database.inTransaction {
                holding.signal()
                Thread.sleep(forTimeInterval: 0.6)
            }
        }
        holding.wait()
        MainThreadWork.step("home-run.discard") { run.discardCantripHomeRun() }
        XCTAssertTrue(steps.contains("home-run.discard"), "\(steps)")
        XCTAssertTrue(steps.contains { $0.hasPrefix("delete-session.") }, "the slow part is named: \(steps)")
        XCTAssertFalse(steps.contains("blob-scan"), "the scan no longer runs on the main thread")
        store.waitForBackgroundMaintenance()
    }
}
