import Foundation
import XCTest
@testable import Cantrip

/// Dec 23, 2026: `make check` printed "make check passed" at 59.6 s on a Mac with a load above 200, was
/// stopped at its 60 s limit before it had exited, and the merge was refused as if the check had failed.
final class GateBusyLimitXCTests: XCTestCase {
    private var root: URL!
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.withLock { lines.append(line) } }
        func take() -> [String] { lock.withLock { defer { lines = [] }; return lines } }
    }
    private let logged = Lines()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-gate-busy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try WorkspaceSandbox.canonicalRealPath(root.path, requireExisting: true))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    /// The real engine on a scratch repository whose one light gate has a 5 s limit.
    private func gate(_ script: String, load: Double, lane: GateSchedule.Lane = .light) throws -> () async throws -> (TieredGateRunEntry, GateWarmth) {
        let repo = root.appendingPathComponent("repo-\(UUID().uuidString.prefix(8))", isDirectory: true), fm = FileManager.default
        func git(_ args: String...) throws {
            let ran = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path, "-c", "user.name=Test Bot", "-c", "user.email=test@example.com"] + args, errorOutput: .merge, timeout: 20)
            XCTAssertTrue(ran.succeeded, ran.text)
        }
        for folder in [".cantrip", "Scripts", "src"] { try fm.createDirectory(at: repo.appendingPathComponent(folder), withIntermediateDirectories: true) }
        let config = TieredGatesConfig(shipGate: [TieredCommandGate(id: "check", label: "Check", paths: ["src/**"], script: "Scripts/check.sh", timeoutSeconds: 5)])
        try JSONEncoder().encode(config).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        try JSONEncoder().encode(GateSchedulingConfig(gates: ["check": GateSchedule(lane: lane)])).write(to: repo.appendingPathComponent(GateSchedulingConfig.relativePath))
        let file = repo.appendingPathComponent("Scripts/check.sh")
        try "#!/bin/sh\n\(script)\n".write(to: file, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        try git("init", "-q", "-b", "main")
        for text in ["one", "two"] {
            try text.write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
            try git("add", "-A")
            try git("commit", "-q", "-m", text)
        }
        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: repo.appendingPathExtension("trust")),
            stampStore: TieredGateStampStore(directoryURL: repo.appendingPathExtension("stamps")),
            telemetryStore: HarnessTelemetryStore(fileURL: repo.appendingPathExtension("telemetry"), keyURL: repo.appendingPathExtension("key")),
            testLogDirOverride: repo.appendingPathExtension("logs"), approvalOverride: .automatic, sandboxModeOverride: .off)
        engine.snapshotRoot = repo.appendingPathExtension("snapshots")
        engine.buildSlots = { _, _, _, _ in GateBuildSlots.Hold(index: 0, descriptors: []) }
        engine.loadPerCore = { load }
        engine.cantripBinary = nil
        let logged = self.logged
        engine.logSink = { logged.add($0) }
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
        return {
            let options = TieredGateRunOptions(snapshot: true, parallel: true)
            let report = try await engine.run(in: repo.path, tier: .ship, base: "HEAD~1", useCache: true, includeSpecialists: false, requireTrust: true, options: options)
            return (try XCTUnwrap(report.entries.first), GateWarmth(cacheDirectory: GateSnapshotPool.cacheDirectory(for: try XCTUnwrap(report.snapshotPath)), gateID: "check"))
        }
    }

    /// Fails quickly the first time, so its folders in the checkout aren't cold any more; then says it passed and doesn't exit in time.
    private var stoppedAsItFinishes: String {
        let ran = root.appendingPathComponent("ran-\(UUID().uuidString)").path
        return "[ -f '\(ran)' ] || { touch '\(ran)'; exit 1; }\necho 'make check passed (0 issues in 59615 ms)'\nexec sleep 60"
    }

    func testABusyMacGivesALightCheckMoreTime() async throws {
        let slow = "sleep 7; echo 'make check passed'"
        let busy = try await gate(slow, load: 20)().0
        XCTAssertEqual(busy.status, .passed, busy.summary)
        let limit = TieredCommandGate(id: "check", label: "Check", paths: [], timeoutSeconds: 60)
        XCTAssertEqual([0.2, 1.4, 1.5, 3, 20].map { GateBusyLimit.stretched(limit, loadPerCore: $0).effectiveTimeout }, [60, 60, 60, 120, 240])
    }

    func testACheckStoppedByItsLimitOnABusyMacRunsAgainAFewTimes() async throws {
        let run = try gate(stoppedAsItFinishes, load: 1.5)
        let first = try await run().0
        XCTAssertEqual(first.status, .failed, "its own exit status stays a failure, however busy the Mac: \(first.summary)")
        XCTAssertEqual(first.exitCode, 1)
        let (stopped, warmth) = try await run()
        XCTAssertEqual(stopped.status, .deferred, stopped.summary)
        XCTAssertTrue(stopped.summary.contains("try 1 of \(GateWarmth.coldTimeoutsAllowed)"), stopped.summary)
        // One that never ends is still a failure, once its tries are used up.
        for attempt in 2...GateWarmth.coldTimeoutsAllowed { XCTAssertEqual(warmth.noteBusyTimeout(), attempt) }
        let last = try await run().0
        XCTAssertEqual(last.status, .failed, last.summary)
        XCTAssertEqual(last.exitCode, 124)
        warmth.markWarm()
        XCTAssertEqual(warmth.noteBusyTimeout(), 1, "a gate that finished starts the count again")
    }

    func testAQuietMacOrAnotherLaneFailsAtTheLimitAsBefore() async throws {
        for (load, lane) in [(0.3, GateSchedule.Lane.light), (20, .build)] {
            let run = try gate(stoppedAsItFinishes, load: load, lane: lane)
            let broken = try await run().0
            XCTAssertNil(broken.timedOut)
            XCTAssertTrue(logged.take().contains { $0.hasPrefix("[check] failed on ") })
            let stopped = try await run().0
            XCTAssertEqual(stopped.status, .failed, "\(lane) at \(load): \(stopped.summary)")
            XCTAssertEqual(stopped.exitCode, 124)
            // Shown as what it is: nothing failed, it was stopped.
            XCTAssertEqual(stopped.statusText, "timed out")
            let lines = logged.take()
            XCTAssertTrue(lines.contains { $0.hasPrefix("[check] timed out on ") }, "\(lines)")
            XCTAssertTrue(lines.contains { $0.hasPrefix("timed out for ") && $0.hasSuffix(", 1 timed out") }, "\(lines)")
            XCTAssertFalse(lines.contains { $0.contains("failed") }, "\(lines)")
        }
    }
}
