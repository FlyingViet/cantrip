import Foundation
import XCTest
@testable import Cantrip

/// Dec 29, 2026: host-swift-ship (`swift test`, limit 240 s) was stopped twice while it was still
/// compiling beside other builds, before one test had run. Its tests take under a minute.
final class GateBuildStepXCTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-gate-build-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try WorkspaceSandbox.canonicalRealPath(root.path, requireExisting: true))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// `swift` on a clock of its own: compiling and testing take the seconds they are given, once
    /// compiled nothing compiles again, and a command that needs more than its limit is stopped at it.
    private final class FakeSwift: @unchecked Sendable {
        let compile: TimeInterval, tests: TimeInterval, broken: Bool
        private let lock = NSLock()
        private var compiled = false
        private(set) var calls: [(command: [String], limit: TimeInterval)] = []

        init(compile: TimeInterval, tests: TimeInterval, broken: Bool = false) { (self.compile, self.tests, self.broken) = (compile, tests, broken) }

        func run(_ arguments: [String], limit: TimeInterval) -> ProcessRunner.Result {
            lock.withLock {
                calls.append((arguments, limit))
                let testing = arguments.first == "test"
                let needs = (compiled ? 0 : compile) + (testing ? tests : 0)
                guard needs <= limit else {
                    return .init(status: 15, output: Data("warning: still compiling".utf8), errorOutput: Data(), timedOut: true, signal: 15)
                }
                if broken { return .init(status: 1, output: Data("App.swift:1:1: error: broken by \(arguments[0])".utf8), errorOutput: Data()) }
                compiled = true
                return .init(status: 0, output: Data((testing ? "Executed 80 tests, with 0 failures" : "Build complete!").utf8), errorOutput: Data())
            }
        }
    }

    private func outcome(_ swift: FakeSwift) -> TieredGatesEngine.CommandExecOutcome {
        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: root.appendingPathComponent("trust")),
            stampStore: TieredGateStampStore(directoryURL: root.appendingPathComponent("stamps")),
            telemetryStore: HarnessTelemetryStore(fileURL: root.appendingPathComponent("telemetry"), keyURL: root.appendingPathComponent("key")),
            testLogDirOverride: root.appendingPathComponent("logs"), approvalOverride: .automatic, sandboxModeOverride: .off)
        engine.cantripBinary = nil
        engine.runCommand = { _, arguments, _, _, limit in swift.run(arguments, limit: limit) }
        let gate = TieredCommandGate(id: "host", label: "Host", paths: ["**"], executable: "swift", arguments: ["test", "--filter", "A|B"],
                                     runner: .swift, timeoutSeconds: 240)
        return engine.executeCommandGate(gate, repoRoot: root.path, tier: .ship, baseCommit: nil, verbose: false)
    }

    func testASlowCompileDoesNotUseUpTheTimeOfTheTests() {
        let swift = FakeSwift(compile: 300, tests: 54)
        let result = outcome(swift)
        XCTAssertEqual(result.status, .passed, result.summary)
        XCTAssertEqual(swift.calls.map(\.command), [["build", "--build-tests"], ["test", "--filter", "A|B"]])
        XCTAssertEqual(swift.calls.last?.limit, 240, "the tests' own limit stays what gates.json says")
        XCTAssertNotNil(result.buildMS)
    }

    func testTestsThatRunPastTheLimitAreStillStopped() {
        let result = outcome(FakeSwift(compile: 10, tests: 241))
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.limit, 240)
    }

    func testACompileThatNeverEndsIsStoppedAndNoTestsRun() {
        let swift = FakeSwift(compile: .infinity, tests: 1)
        let result = outcome(swift)
        XCTAssertEqual(result.status, .failed)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(swift.calls.count, 1)
        XCTAssertTrue(result.summary.contains("while compiling"), result.summary)
    }

    func testABrokenBuildIsReportedByTheGatesOwnCommand() {
        let swift = FakeSwift(compile: 10, tests: 1, broken: true)
        let result = outcome(swift)
        XCTAssertEqual(result.status, .failed)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 1)
        XCTAssertTrue(result.output?.contains("broken by test") == true, result.output ?? "")
    }

    func testOnlyASwiftTestWhoseBuildIsKnownGetsTheStep() {
        func step(_ executable: String?, _ arguments: [String], script: String? = nil) -> [String]? {
            GateBuildStep.step(for: TieredCommandGate(id: "g", label: "G", paths: [], executable: executable, script: script, arguments: arguments))?.arguments
        }
        XCTAssertEqual(step("/usr/bin/swift", ["test", "-c", "release", "--skip=Slow", "--parallel", "-Xswiftc", "-DX", "--build-system=native", "--filter", "A"]),
                       ["build", "--build-tests", "-c", "release", "-Xswiftc", "-DX", "--build-system=native"])
        XCTAssertNil(step("swift", ["test", "--skip-build"]))
        XCTAssertNil(step("swift", ["test", "--enable-code-coverage"]))
        XCTAssertNil(step("swift", ["test", "--filter"]))
        XCTAssertNil(step("swift", ["build"]))
        XCTAssertNil(step("make", ["test"]))
        XCTAssertNil(step(nil, ["test"], script: "Scripts/check.sh"))
    }

    func testTheLogLineSaysWhereTheTimeWent() {
        let outcome = TieredGatesEngine.CommandExecOutcome(status: .passed, durationMS: 184_600, exitCode: 0, summary: "", output: nil, rawLogPath: nil, buildMS: 131_100)
        XCTAssertEqual(TieredGatesEngine.timeParts(waited: 12.4, outcome: outcome), " (waited 12s, build 131.1s, tests 53.5s)")
        XCTAssertEqual(TieredGatesEngine.timeParts(waited: 0.2, outcome: .init(status: .passed, durationMS: 9, exitCode: 0, summary: "", output: nil, rawLogPath: nil)), "")
    }
}
