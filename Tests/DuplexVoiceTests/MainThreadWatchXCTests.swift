import XCTest
@testable import Cantrip

/// The two measurements behind the main-thread ranking: `main-block` lines for commands run on the
/// main thread, and `main-stall` lines with one sample per stall.
final class MainThreadWatchXCTests: XCTestCase {
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [String] = []
        func add(_ line: String) { lock.withLock { kept.append(line) } }
        var all: [String] { lock.withLock { kept } }
    }

    private final class Blocks: @unchecked Sendable {
        private let lock = NSLock()
        private var kept: [ProcessRunner.MainThreadBlock] = []
        func add(_ block: ProcessRunner.MainThreadBlock) { lock.withLock { kept.append(block) } }
        var all: [ProcessRunner.MainThreadBlock] { lock.withLock { kept } }
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("main-stall-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        ProcessRunner.observeMainThreadBlocks(nil)
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Commands on the main thread

    func testACommandRunOnTheMainThreadIsReportedWithItsCaller() throws {
        XCTAssertTrue(Thread.isMainThread)
        let blocks = Blocks()
        ProcessRunner.observeMainThreadBlocks { blocks.add($0) }

        let line: UInt = #line + 1
        let result = try ProcessRunner.run("/bin/sh", ["-c", "sleep 0.2; echo secret-argument"], timeout: 20)

        XCTAssertEqual(result.text, "secret-argument")
        let block = try XCTUnwrap(blocks.all.first)
        XCTAssertEqual(blocks.all.count, 1)
        XCTAssertEqual(block.file, "MainThreadWatchXCTests.swift")
        XCTAssertEqual(block.line, line)
        XCTAssertEqual(block.executable, "sh")
        XCTAssertGreaterThanOrEqual(block.milliseconds, 200)
        XCTAssertLessThan(block.milliseconds, 15_000)
        XCTAssertTrue(block.logLine.hasPrefix("main-block: kind=process caller=MainThreadWatchXCTests.swift:\(line) exe=sh ms="),
                      block.logLine)
        XCTAssertFalse(block.logLine.contains("secret-argument"), "arguments stay out of the log")
    }

    func testTheOutputShorthandNamesItsOwnCaller() {
        let blocks = Blocks()
        ProcessRunner.observeMainThreadBlocks { blocks.add($0) }

        let line: UInt = #line + 1
        XCTAssertEqual(ProcessRunner.output("/bin/echo", ["hello"], timeout: 20), "hello")

        XCTAssertEqual(blocks.all.map(\.line), [line])
        XCTAssertEqual(blocks.all.first?.file, "MainThreadWatchXCTests.swift")
        XCTAssertEqual(blocks.all.first?.executable, "echo")
    }

    func testACommandRunOffTheMainThreadIsNotReported() {
        let blocks = Blocks()
        ProcessRunner.observeMainThreadBlocks { blocks.add($0) }
        let done = expectation(description: "ran off the main thread")

        Thread.detachNewThread {
            XCTAssertFalse(Thread.isMainThread)
            _ = try? ProcessRunner.run("/bin/echo", ["hello"], timeout: 20)
            done.fulfill()
        }

        wait(for: [done], timeout: 30)
        XCTAssertEqual(blocks.all, [])
    }

    func testACommandThatCannotStartIsStillReported() {
        let blocks = Blocks()
        ProcessRunner.observeMainThreadBlocks { blocks.add($0) }

        XCTAssertThrowsError(try ProcessRunner.run("/nonexistent/cantrip-no-such-tool"))

        XCTAssertEqual(blocks.all.map(\.executable), ["cantrip-no-such-tool"])
    }

    func testTheLogLineFormat() {
        let block = ProcessRunner.MainThreadBlock(file: "Cantrip/HomeUpcoming.swift", line: 42,
                                                  executable: "/bin/launchctl", milliseconds: 1234.56)
        XCTAssertEqual(block.logLine, "main-block: kind=process caller=HomeUpcoming.swift:42 exe=launchctl ms=1234.6")
    }

    // MARK: When a stall starts and ends

    func testAnAnsweredPingIsFollowedByTheNextOneAndNoStall() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(tracker.tick(now: 0), .ping(id: 1))
        XCTAssertNil(tracker.answered(id: 1, now: 0.4))
        XCTAssertEqual(tracker.tick(now: 1), .ping(id: 2))
        // Answered late, but inside the two seconds: not a stall.
        XCTAssertNil(tracker.tick(now: 2))
        XCTAssertNil(tracker.answered(id: 2, now: 2.9))
        XCTAssertEqual(tracker.tick(now: 3), .ping(id: 3))
    }

    func testAPingUnansweredForTwoSecondsIsOneStallUntilItIsAnswered() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(tracker.tick(now: 10), .ping(id: 1))
        XCTAssertNil(tracker.tick(now: 11))
        XCTAssertEqual(tracker.tick(now: 12), .stallStarted(.sample))
        // No second ping and no second start while it lasts.
        XCTAssertNil(tracker.tick(now: 13))
        XCTAssertNil(tracker.tick(now: 40))
        XCTAssertEqual(tracker.answered(id: 1, now: 80.5), .stallEnded(milliseconds: 70_500, missed: false))
        XCTAssertEqual(tracker.tick(now: 81), .ping(id: 2))
        XCTAssertNil(tracker.answered(id: 2, now: 81.1))
    }

    func testAnAnswerForAnotherPingChangesNothing() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(tracker.tick(now: 0), .ping(id: 1))
        XCTAssertNil(tracker.answered(id: 7, now: 0.1))
        XCTAssertNil(tracker.tick(now: 1), "ping 1 is still out")
        XCTAssertEqual(tracker.tick(now: 2), .stallStarted(.sample))
    }

    /// One stall at `start`: ping, two silent seconds, the start (returned), then the answer.
    private func stall(_ tracker: inout MainThreadStallTracker, at start: TimeInterval, sampleDone: Bool = true) -> MainThreadStallTracker.Action? {
        guard case .ping(let id) = tracker.tick(now: start) else { return nil }
        let started = tracker.tick(now: start + 2)
        _ = tracker.answered(id: id, now: start + 3)
        if sampleDone { XCTAssertNil(tracker.sampleFinished(now: start + 3)) }
        return started
    }

    func testTheHourlyLimitAndTheStallsAfterItAreStillCounted() {
        var limits = MainThreadStallTracker.Limits()
        limits.samplesPerHour = 6
        var tracker = MainThreadStallTracker(limits: limits)
        for index in 0..<6 {
            XCTAssertEqual(stall(&tracker, at: TimeInterval(index) * 60), .stallStarted(.sample), "stall \(index)")
        }
        XCTAssertEqual(stall(&tracker, at: 600), .stallStarted(.hourlyLimit))
        XCTAssertEqual(stall(&tracker, at: 3000), .stallStarted(.hourlyLimit))
        // The first sample was taken at 2 s: an hour later there is room for one more.
        XCTAssertEqual(stall(&tracker, at: 3601), .stallStarted(.sample))
        XCTAssertEqual(stall(&tracker, at: 3610), .stallStarted(.hourlyLimit))
    }

    /// Six of the ten unexplained stalls of 2026-12-21 came seconds after another, while its sample
    /// was still being written.
    func testAStallWhileSamplesAreBeingWrittenGetsItsOwnWhenOneIsDone() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(stall(&tracker, at: 0, sampleDone: false), .stallStarted(.sample))
        XCTAssertEqual(stall(&tracker, at: 5, sampleDone: false), .stallStarted(.sample), "one still being written doesn't stop the next")

        XCTAssertEqual(tracker.tick(now: 10), .ping(id: 3))
        XCTAssertEqual(tracker.tick(now: 12), .stallStarted(.later), "no third at once")
        XCTAssertEqual(tracker.sampleFinished(now: 13), .sampleNow, "still stalled: sampled now")
        XCTAssertEqual(tracker.answered(id: 3, now: 14), .stallEnded(milliseconds: 4_000, missed: false))

        XCTAssertEqual(tracker.tick(now: 20), .ping(id: 4))
        XCTAssertEqual(tracker.tick(now: 22), .stallStarted(.later))
        XCTAssertEqual(tracker.answered(id: 4, now: 22.5), .stallEnded(milliseconds: 2_500, missed: true), "it says it has none")
        XCTAssertNil(tracker.sampleFinished(now: 23), "a stall that is over isn't sampled")
        XCTAssertNil(tracker.sampleFinished(now: 24))
        XCTAssertEqual(stall(&tracker, at: 30), .stallStarted(.sample))
    }

    // MARK: Against the real main queue

    func testABlockedMainThreadLogsOneStartWithASampleAndOneEnd() throws {
        XCTAssertTrue(Thread.isMainThread)
        let lines = Lines()
        let sampled = Lines()
        let ended = expectation(description: "the stall ended")
        var environment = MainThreadStallDetector.Environment()
        environment.log = { line in
            lines.add(line)
            if line.hasPrefix("main-stall: end") { ended.fulfill() }
        }
        environment.sample = { pid, file, _ in
            sampled.add("\(pid) \(file.path)")
            try? Data("sample".utf8).write(to: file)
            return nil
        }
        var limits = MainThreadStallTracker.Limits()
        limits.pingInterval = 0.1
        limits.stallAfter = 0.4
        let detector = MainThreadStallDetector(directory: directory, limits: limits, environment: environment)
        detector.start()
        defer { detector.stop() }

        // Let the first pings be answered, then keep the main thread busy for well over the limit.
        let warm = expectation(description: "pings answered")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) { warm.fulfill() }
        wait(for: [warm], timeout: 10)
        XCTAssertEqual(lines.all, [], "an answering main thread is not a stall")
        Thread.sleep(forTimeInterval: 1.5)
        wait(for: [ended], timeout: 10)

        let all = lines.all
        XCTAssertEqual(all.count, 2, "\(all)")
        let start = try XCTUnwrap(all.first)
        let path = try XCTUnwrap(start.components(separatedBy: "main-stall: start sample=").last)
        XCTAssertTrue(start.hasPrefix("main-stall: start sample=\(directory.path)/main-stall-"), start)
        XCTAssertTrue(path.hasSuffix(".txt"), path)
        let end = try XCTUnwrap(all.last)
        let milliseconds = try XCTUnwrap(Double(end.replacingOccurrences(of: "main-stall: end ms=", with: "")), end)
        XCTAssertGreaterThanOrEqual(milliseconds, 400)
        XCTAssertLessThan(milliseconds, 9_000)

        // The sample is of this process, taken once, off the main thread, into the named file.
        let written = expectation(description: "sample written")
        DispatchQueue.global().async {
            while !FileManager.default.fileExists(atPath: path) { usleep(20_000) }
            written.fulfill()
        }
        wait(for: [written], timeout: 10)
        XCTAssertEqual(sampled.all, ["\(getpid()) \(path)"])
    }

    /// Every stall on the real main queue leaves a sample's path or the reason it has none.
    func testEveryStallLogsASampleOrTheReasonItHasNone() throws {
        let lines = Lines()
        let failing = Lines()
        var environment = MainThreadStallDetector.Environment()
        environment.log = { lines.add($0) }
        environment.sample = { _, file, _ in
            failing.add(file.path)
            return failing.all.count == 1 ? "timed-out-after-20-s" : nil
        }
        var limits = MainThreadStallTracker.Limits()
        limits.pingInterval = 0.05
        limits.stallAfter = 0.2
        limits.samplesPerHour = 2
        let detector = MainThreadStallDetector(directory: directory, limits: limits, environment: environment)
        detector.start()
        defer { detector.stop() }
        for stall in 1...3 {
            let answered = expectation(description: "answering before stall \(stall)")
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { answered.fulfill() }
            wait(for: [answered], timeout: 10)
            Thread.sleep(forTimeInterval: 0.6)
        }
        let settled = expectation(description: "last answer logged")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { settled.fulfill() }
        wait(for: [settled], timeout: 10)

        let starts = lines.all.filter { $0.hasPrefix("main-stall: start ") }
        XCTAssertEqual(starts.count, 3, "\(lines.all)")
        for start in starts.prefix(2) { XCTAssertTrue(start.hasPrefix("main-stall: start sample=\(directory.path)/main-stall-"), start) }
        XCTAssertEqual(starts.last, "main-stall: start sample=skipped reason=2-taken-in-the-last-hour")
        let failed = lines.all.filter { $0.hasPrefix("main-stall: sample=failed reason=timed-out-after-20-s file=main-stall-") }
        XCTAssertEqual(failed.count, 1, "\(lines.all)")
        XCTAssertFalse(lines.all.contains { $0.contains("sample=none") })
        print("stall evidence: " + lines.all.map { $0.replacingOccurrences(of: directory.path, with: "…") }.joined(separator: " | "))
    }

    func testASampleThatCannotBeWrittenSaysWhy() {
        let nowhere = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/x.txt")
        XCTAssertNotNil(MainThreadStallDetector.runSample(pid: getpid(), file: nowhere, timeout: 30))
    }

    func testSampleWritesEveryThreadsStackOfThisProcess() throws {
        let file = MainThreadStallDetector.sampleFile(in: directory, at: Date())

        XCTAssertNil(MainThreadStallDetector.runSample(pid: getpid(), file: file, timeout: 60))

        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("Call graph:"), String(text.prefix(300)))
        XCTAssertTrue(text.contains("com.apple.main-thread"), "the main thread is in the sample")
    }

    func testOnlyTheNewestSamplesAreKept() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var files: [URL] = []
        for index in 0..<25 {
            let file = MainThreadStallDetector.sampleFile(in: directory, at: start.addingTimeInterval(TimeInterval(index) * 61))
            try Data("x".utf8).write(to: file)
            files.append(file)
        }
        let other = directory.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: other)

        MainThreadStallDetector.prune(directory, keeping: 20)

        let left = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertEqual(left, Set(files.suffix(20).map(\.lastPathComponent) + ["notes.txt"]))
    }

    func testSampleFilesSitBesideTheLog() {
        XCTAssertEqual(MainThreadWatch.sampleDirectory.deletingLastPathComponent().path,
                       Log.fileURL.deletingLastPathComponent().path)
        XCTAssertEqual(MainThreadWatch.sampleDirectory.lastPathComponent, "Cantrip-main-stalls")
    }

    /// On an active cluster voter, `/usr/bin/sample` (`task_suspend`) freezes lease renewal threads.
    /// Suppressing sampling logs the explicit skip reason without invoking `sample` or burning hourly quota.
    func testSamplingIsSuppressedWhileActiveClusterVoter() throws {
        var limits = MainThreadStallTracker.Limits()
        limits.samplesPerHour = 1
        var tracker = MainThreadStallTracker(limits: limits)
        XCTAssertEqual(tracker.tick(now: 0), .ping(id: 1))
        XCTAssertTrue(tracker.hasPendingPing)
        XCTAssertEqual(tracker.tick(now: 2, skipSamplingReason: "active-cluster-voter"), .stallStarted(.suppressed("active-cluster-voter")))
        XCTAssertEqual(tracker.answered(id: 1, now: 3.5), .stallEnded(milliseconds: 3_500, missed: false))
        // Suppressing did not consume the hourly sample limit: a later non-voter stall still gets sampled.
        XCTAssertEqual(tracker.tick(now: 10), .ping(id: 2))
        XCTAssertEqual(tracker.tick(now: 12), .stallStarted(.sample))
        XCTAssertEqual(tracker.answered(id: 2, now: 13), .stallEnded(milliseconds: 3_000, missed: false))

        let lines = Lines()
        let sampled = Lines()
        let ended = expectation(description: "suppressed stall ended")
        var environment = MainThreadStallDetector.Environment()
        environment.log = { line in
            lines.add(line)
            if line.hasPrefix("main-stall: end") { ended.fulfill() }
        }
        environment.sample = { pid, file, _ in
            sampled.add("\(pid) \(file.path)")
            return nil
        }
        environment.skipSamplingReason = { "active-cluster-voter" }
        var detectorLimits = MainThreadStallTracker.Limits()
        detectorLimits.pingInterval = 0.05
        detectorLimits.stallAfter = 0.2
        let detector = MainThreadStallDetector(directory: directory, limits: detectorLimits, environment: environment)
        detector.start()
        defer { detector.stop() }
        let warm = expectation(description: "pings answered")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { warm.fulfill() }
        wait(for: [warm], timeout: 10)
        Thread.sleep(forTimeInterval: 0.6)
        wait(for: [ended], timeout: 10)

        XCTAssertEqual(sampled.all, [], "sample must never run while active cluster voter")
        XCTAssertTrue(lines.all.contains("main-stall: start sample=skipped reason=active-cluster-voter"), "\(lines.all)")
        XCTAssertTrue(lines.all.contains { $0.hasPrefix("main-stall: end ms=") && !$0.contains("missed") }, "\(lines.all)")
    }

    /// Historical finished activities must be skipped by `finalizeRunningActivities` so ending a turn
    /// does not rewrite every prior message's timeline or flood SwiftUI `objectWillChange`.
    @MainActor
    func testFinalizeRunningActivitiesSkipsUnchangedHistoricalActivities() {
        let session = ChatSession()
        let doneActivity = ToolActivity(
            id: "old-1",
            title: "Read file",
            toolName: "view",
            state: .succeeded,
            input: nil,
            output: "ok",
            fileChanges: []
        )
        let runningActivity = ToolActivity(
            id: "cur-1",
            title: "Run test",
            toolName: "bash",
            state: .running,
            input: nil,
            output: nil,
            fileChanges: []
        )
        var oldMessage = ChatMessage(role: .assistant, text: "earlier")
        oldMessage.completedAt = Date(timeIntervalSince1970: 1_700_000_000)
        oldMessage.activities = [doneActivity]
        var currentMessage = ChatMessage(role: .assistant, text: "now")
        currentMessage.activities = [doneActivity, runningActivity]
        session.messages = [oldMessage, currentMessage]

        session.finalizeRunningActivities(as: .cancelled)

        XCTAssertEqual(session.messages[0].activities[0].state, .succeeded)
        XCTAssertTrue(session.messages[0].activityTimeline.isEmpty, "historical completed activity must not be re-recorded")
        XCTAssertEqual(session.messages[1].activities[0].state, .succeeded)
        XCTAssertEqual(session.messages[1].activities[1].state, .cancelled)
        XCTAssertEqual(session.messages[1].activityTimeline.count, 1, "only the newly finalized running activity records a step")

        // A second call with zero running activities must not emit objectWillChange at all.
        var changeEvents = 0
        let cancellable = session.objectWillChange.sink { changeEvents += 1 }
        defer { cancellable.cancel() }
        session.finalizeRunningActivities(as: .succeeded)
        XCTAssertEqual(changeEvents, 0, "no-op finalizeRunningActivities must not mutate @Published state")
    }
}
