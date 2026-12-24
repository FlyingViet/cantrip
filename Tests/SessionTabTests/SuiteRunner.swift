import Foundation

/// Runs the full suite so that a failing test can't hide the ones after it. A failed precondition
/// ends the process, so every test gets a process and a home of its own: the parent starts one, which
/// runs the test after the last one and ends. What a test leaves behind (a saved tab with a queued
/// message, a setting) can't decide whether a later one passes. The run fails if any test did.
///
/// `CANTRIP_TAB_TEST_BREAK=<test>` makes that test fail: the runner's own negative control.
struct SuiteRunner {
    static let progressKey = "CANTRIP_TAB_TEST_PROGRESS", resumeKey = "CANTRIP_TAB_TEST_AFTER"
    static let breakKey = "CANTRIP_TAB_TEST_BREAK", pickKey = "CANTRIP_TAB_TEST_NAMES"
    /// How far a process got: in its test, past it with tests left to run, or past the last one.
    private enum Stage: String { case running, more, finished }

    // MARK: In the test process

    private let progress: URL?
    private let picked: Set<String>?
    private let broken: String?
    private var skippingTo: String?
    private var ran: String?
    private var more = false
    private var known: Set<String> = []

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        progress = environment[Self.progressKey].map(URL.init(fileURLWithPath:))
        skippingTo = environment[Self.resumeKey]
        broken = environment[Self.breakKey]
        picked = environment[Self.pickKey].map { Set($0.split(separator: ",").map(String.init)) }
    }

    @MainActor
    mutating func run(_ name: String, _ body: @MainActor () async throws -> Void) async throws {
        known.insert(name)
        if let last = skippingTo {
            if last == name { skippingTo = nil }
            return
        }
        if let picked, !picked.contains(name) { return }
        if ran != nil {
            more = true
            return
        }
        ran = name
        try note(.running)
        precondition(broken != name, "\(name) fails because \(Self.breakKey) names it")
        do { try await body() } catch { preconditionFailure("\(name) threw: \(error)") }
    }

    /// A test that ends the process with status 0 would otherwise look like a finished suite.
    func finish() throws {
        let unknown = (picked ?? []).union([skippingTo, broken].compactMap { $0 }).subtracting(known)
        precondition(unknown.isEmpty, "No such test: \(unknown.sorted().joined(separator: ", "))")
        try note(more ? .more : .finished)
    }

    private func note(_ stage: Stage) throws {
        try progress.map { try Data("\(stage.rawValue)\n\(ran ?? "")".utf8).write(to: $0, options: .atomic) }
    }

    // MARK: In the parent

    struct Outcome {
        var passed = 0
        var failed: [String] = []
        var summary: String {
            failed.isEmpty ? "Session tab suite: \(passed) tests passed"
                : "Session tab suite: FAILED \(failed.count) of \(passed + failed.count): \(failed.joined(separator: ", "))"
        }
    }

    /// `start` runs the next test in a new process and home with the given environment and returns it with its clean-up.
    static func runAll(quietLimit: TimeInterval = 600,
                       start: ([String: String]) throws -> (Process, () -> Void)) throws -> Outcome {
        var outcome = Outcome()
        var last: String?
        while true {
            let progress = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-tab-progress-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: progress) }
            var extra = [progressKey: progress.path]
            extra[resumeKey] = last
            let (process, cleanUp) = try start(extra)
            defer { cleanUp() }
            // A test that never ends would hide the later ones as well.
            let started = Date()
            var hung = false
            while process.isRunning {
                Thread.sleep(forTimeInterval: 0.05)
                if !hung, Date().timeIntervalSince(started) > quietLimit {
                    hung = true
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            let lines = (try? String(contentsOf: progress, encoding: .utf8))?.components(separatedBy: "\n") ?? []
            let stage = lines.first.flatMap(Stage.init(rawValue:)), name = lines.count == 2 ? lines[1] : ""
            let clean = !hung && process.terminationStatus == 0 && process.terminationReason == .exit
            if name.isEmpty {
                // No test was left to run, or the process ended before it got to one.
                if stage != .finished || !clean { outcome.failed.append("(outside a test)") }
                return outcome
            }
            if clean, stage != .running {
                outcome.passed += 1
            } else {
                outcome.failed.append(name)
                let why = hung ? "no end after \(Int(quietLimit)) s" : "status \(process.terminationStatus)"
                print("FAILED \(name) (\(why)); going on with the test after it")
                fflush(stdout)
            }
            if stage == .finished { return outcome }
            last = name
        }
    }
}
