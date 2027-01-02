import Foundation
import os

/// Measures what keeps the host's main thread from taking work. Two kinds of log line feed the
/// ranking of callers:
///
/// - `main-block: kind=process caller=<file>:<line> exe=<name> ms=<duration>` for every
///   `ProcessRunner.run` made on the main thread, and
/// - `main-stall: start sample=<path>` and `main-stall: end ms=<duration>` around every stretch
///   in which the main thread left a ping unanswered for `stallAfter` or longer, with one
///   `/usr/bin/sample` of this process taken while it lasts. A stall without one says why, in
///   its start line (`sample=skipped reason=…`), its end line (`sample=missed reason=…`) or a
///   `main-stall: sample=failed reason=… file=<name>` line.
///
/// It measures only: nothing here moves work off the main thread.
enum MainThreadWatch {
    @MainActor private static var detector: MainThreadStallDetector?

    /// Where a stall's sample goes: beside Cantrip.log.
    static var sampleDirectory: URL {
        Log.fileURL.deletingLastPathComponent().appendingPathComponent("Cantrip-main-stalls", isDirectory: true)
    }

    /// Starts both measurements. The engine and a headless host call it once at startup.
    @MainActor
    static func install() {
        guard detector == nil else { return }
        ProcessRunner.observeMainThreadBlocks { Log.write($0.logLine) }
        var environment = MainThreadStallDetector.Environment()
        #if canImport(CantripCluster)
        environment.skipSamplingReason = { ClusterHost.shared.voting.votes ? "active-cluster-voter" : nil }
        #endif
        let detector = MainThreadStallDetector(directory: sampleDirectory, environment: environment)
        detector.start()
        self.detector = detector
    }

    /// Stops both, before the host shuts its services down on the main thread on purpose.
    @MainActor
    static func uninstall() {
        ProcessRunner.observeMainThreadBlocks(nil)
        detector?.stop()
        detector = nil
    }
}

/// Decides when to ping the main thread, when a stall starts and ends, and whether it gets a
/// sample. Times are seconds on a clock that stops while the Mac sleeps.
struct MainThreadStallTracker {
    struct Limits: Sendable {
        /// A ping goes to the main queue this often, while the last one has been answered.
        var pingInterval: TimeInterval = 1
        /// A ping unanswered for this long is a stall.
        var stallAfter: TimeInterval = 2
        var samplesPerHour = 24
        var keptSamples = 60
        /// Writing a sample out takes many times the second it covers, so a second stall soon after
        /// the first gets its own while the first is still being written.
        var samplesAtOnce = 2
        /// `sample` gets this long to write its file.
        var sampleTimeout: TimeInterval = 20
    }

    enum Action: Equatable {
        case ping(id: UInt64)
        case stallStarted(Evidence)
        /// A sample finished while this stall waited to be sampled: take its sample now.
        case sampleNow
        /// From the unanswered ping's posting to its answer. `missed`: it ended before its turn to
        /// be sampled came.
        case stallEnded(milliseconds: Double, missed: Bool)
    }

    enum Evidence: Equatable {
        case sample
        /// `samplesAtOnce` are still being written; this stall gets one when the first is done.
        case later
        /// This hour's samples are used up.
        case hourlyLimit
        /// Sampling was intentionally skipped (for instance, on an active cluster voter where
        /// `/usr/bin/sample` calls `task_suspend` across all threads and stalls lease renewals).
        case suppressed(String)
    }

    let limits: Limits
    private var pending: (id: UInt64, sentAt: TimeInterval)?
    private var stalled = false
    private var sampling = 0
    /// The current stall waits for a running sample to finish.
    private var waiting = false
    private var sampleTimes: [TimeInterval] = []
    private var lastID: UInt64 = 0

    init(limits: Limits = Limits()) {
        self.limits = limits
    }

    var hasPendingPing: Bool { pending != nil }

    /// The background timer fired.
    mutating func tick(now: TimeInterval, skipSamplingReason: String? = nil) -> Action? {
        guard let pending else {
            lastID += 1
            self.pending = (lastID, now)
            return .ping(id: lastID)
        }
        guard !stalled, now - pending.sentAt >= limits.stallAfter else { return nil }
        stalled = true
        if let reason = skipSamplingReason, !reason.isEmpty {
            return .stallStarted(.suppressed(reason))
        }
        sampleTimes.removeAll { now - $0 >= 3600 }
        guard sampleTimes.count < limits.samplesPerHour else { return .stallStarted(.hourlyLimit) }
        guard sampling < limits.samplesAtOnce else {
            waiting = true
            return .stallStarted(.later)
        }
        sampling += 1
        sampleTimes.append(now)
        return .stallStarted(.sample)
    }

    /// The main thread ran ping `id`.
    mutating func answered(id: UInt64, now: TimeInterval) -> Action? {
        guard let pending, pending.id == id else { return nil }
        self.pending = nil
        guard stalled else { return nil }
        stalled = false
        defer { waiting = false }
        return .stallEnded(milliseconds: (now - pending.sentAt) * 1000, missed: waiting)
    }

    /// A sample has been written (or given up on).
    mutating func sampleFinished(now: TimeInterval) -> Action? {
        sampling = max(0, sampling - 1)
        guard waiting else { return nil }
        waiting = false
        sampling += 1
        sampleTimes.append(now)
        return .sampleNow
    }
}

/// Runs `MainThreadStallTracker` against the real main queue: a background timer posts the
/// pings, the main thread answers them, and a stall gets one sample of this process.
final class MainThreadStallDetector: @unchecked Sendable {
    struct Environment: Sendable {
        var postToMain: @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
        /// Nil once the file is written, else why it wasn't.
        var sample: @Sendable (_ pid: Int32, _ file: URL, _ timeout: TimeInterval) -> String? = MainThreadStallDetector.runSample
        var log: @Sendable (String) -> Void = { Log.write($0) }
        /// Non-nil reason suppresses `/usr/bin/sample` when a stall begins while still logging start/end.
        var skipSamplingReason: @Sendable () -> String? = { nil }
    }

    private let directory: URL
    private let environment: Environment
    private let tracker: OSAllocatedUnfairLock<MainThreadStallTracker>
    private let queue = DispatchQueue(label: "main-stall", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "main-stall.sample", qos: .userInitiated, attributes: .concurrent)
    private var timer: DispatchSourceTimer?

    init(directory: URL, limits: MainThreadStallTracker.Limits = .init(), environment: Environment = .init()) {
        self.directory = directory
        self.environment = environment
        tracker = OSAllocatedUnfairLock(initialState: MainThreadStallTracker(limits: limits))
    }

    /// Seconds of uptime; the clock stands still while the Mac sleeps, so a sleep is not a stall.
    static func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    func start() {
        let interval = tracker.withLock { $0.limits.pingInterval }
        queue.async { [self] in
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(20))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let skipReason = tracker.withLock { $0.hasPendingPing } ? environment.skipSamplingReason() : nil
        switch tracker.withLock({ $0.tick(now: Self.now(), skipSamplingReason: skipReason) }) {
        case .ping(let id):
            // The answer is recorded on the main thread itself, so a late background queue can't
            // make an answered ping look unanswered.
            environment.postToMain { [weak self] in self?.answered(id) }
        case .stallStarted(.sample):
            takeSample(logging: "main-stall: start sample=")
        case .stallStarted(.later):
            environment.log("main-stall: start sample=later reason=earlier-samples-still-being-written")
        case .stallStarted(.hourlyLimit):
            environment.log("main-stall: start sample=skipped reason=\(tracker.withLock { $0.limits.samplesPerHour })-taken-in-the-last-hour")
        case .stallStarted(.suppressed(let reason)):
            environment.log("main-stall: start sample=skipped reason=\(reason)")
        case .stallEnded, .sampleNow, .none:
            break
        }
    }

    private func takeSample(logging prefix: String) {
        let file = Self.sampleFile(in: directory, at: Date())
        environment.log(prefix + file.path)
        let limits = tracker.withLock { $0.limits }
        sampleQueue.async { [self] in
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let reason = environment.sample(getpid(), file, limits.sampleTimeout) {
                environment.log("main-stall: sample=failed reason=\(reason) file=\(file.lastPathComponent)")
            }
            Self.prune(directory, keeping: limits.keptSamples)
            if case .sampleNow = tracker.withLock({ $0.sampleFinished(now: Self.now()) }) {
                takeSample(logging: "main-stall: sample=")
            }
        }
    }

    private func answered(_ id: UInt64) {
        guard case .stallEnded(let milliseconds, let missed) = tracker.withLock({ $0.answered(id: id, now: Self.now()) }) else { return }
        environment.log("main-stall: end ms=\(String(format: "%.0f", milliseconds))"
            + (missed ? " sample=missed reason=ended-before-earlier-samples-were-written" : ""))
    }

    // MARK: Sample files

    static let samplePrefix = "main-stall-"

    static func sampleFile(in directory: URL, at date: Date) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return directory.appendingPathComponent(samplePrefix + formatter.string(from: date) + ".txt")
    }

    /// `/usr/bin/sample <pid> 1 -file <path>`: one second of every thread's stack. Never called on
    /// the main thread, which is the one that isn't answering.
    /// Nil once the file is there, else why it isn't.
    static func runSample(pid: Int32, file: URL, timeout: TimeInterval) -> String? {
        guard let result = try? ProcessRunner.run("/usr/bin/sample", [String(pid), "1", "-file", file.path],
                                                  errorOutput: .discard, timeout: timeout, outputLimit: 64_000)
        else { return "sample-could-not-start" }
        if FileManager.default.fileExists(atPath: file.path) { return nil }
        return result.timedOut ? "timed-out-after-\(Int(timeout))-s" : "sample-exited-\(result.status)-without-a-file"
    }

    /// Keeps the newest `count` samples (their names sort by time) and deletes the rest.
    static func prune(_ directory: URL, keeping count: Int) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(samplePrefix) }
            .sorted()
        for name in names.dropLast(max(0, count)) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
