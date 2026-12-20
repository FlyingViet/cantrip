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
        XCTAssertEqual(tracker.tick(now: 12), .stallStarted(sample: true))
        // No second ping and no second start while it lasts.
        XCTAssertNil(tracker.tick(now: 13))
        XCTAssertNil(tracker.tick(now: 40))
        XCTAssertEqual(tracker.answered(id: 1, now: 80.5), .stallEnded(milliseconds: 70_500))
        XCTAssertEqual(tracker.tick(now: 81), .ping(id: 2))
        XCTAssertNil(tracker.answered(id: 2, now: 81.1))
    }

    func testAnAnswerForAnotherPingChangesNothing() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(tracker.tick(now: 0), .ping(id: 1))
        XCTAssertNil(tracker.answered(id: 7, now: 0.1))
        XCTAssertNil(tracker.tick(now: 1), "ping 1 is still out")
        XCTAssertEqual(tracker.tick(now: 2), .stallStarted(sample: true))
    }

    /// One stall at `start`: ping, two silent seconds, the start (returned), then the answer.
    private func stall(_ tracker: inout MainThreadStallTracker, at start: TimeInterval, sampleDone: Bool = true) -> MainThreadStallTracker.Action? {
        guard case .ping(let id) = tracker.tick(now: start) else { return nil }
        let started = tracker.tick(now: start + 2)
        _ = tracker.answered(id: id, now: start + 3)
        if sampleDone { tracker.sampleFinished() }
        return started
    }

    func testSixSamplesAnHourAndTheStallsAfterThemAreStillCounted() {
        var tracker = MainThreadStallTracker()
        for index in 0..<6 {
            XCTAssertEqual(stall(&tracker, at: TimeInterval(index) * 60), .stallStarted(sample: true), "stall \(index)")
        }
        XCTAssertEqual(stall(&tracker, at: 600), .stallStarted(sample: false))
        XCTAssertEqual(stall(&tracker, at: 3000), .stallStarted(sample: false))
        // The first sample was taken at 2 s: an hour later there is room for one more.
        XCTAssertEqual(stall(&tracker, at: 3601), .stallStarted(sample: true))
        XCTAssertEqual(stall(&tracker, at: 3610), .stallStarted(sample: false))
    }

    func testNoSecondSampleWhileOneIsStillBeingWritten() {
        var tracker = MainThreadStallTracker()
        XCTAssertEqual(stall(&tracker, at: 0, sampleDone: false), .stallStarted(sample: true))
        XCTAssertEqual(stall(&tracker, at: 10, sampleDone: false), .stallStarted(sample: false))
        tracker.sampleFinished()
        XCTAssertEqual(stall(&tracker, at: 20), .stallStarted(sample: true))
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

    func testSampleWritesEveryThreadsStackOfThisProcess() throws {
        let file = MainThreadStallDetector.sampleFile(in: directory, at: Date())

        MainThreadStallDetector.runSample(pid: getpid(), file: file, timeout: 60)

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
}
