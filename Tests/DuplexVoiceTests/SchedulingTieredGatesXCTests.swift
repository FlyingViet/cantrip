import Foundation
import XCTest
@testable import Cantrip

/// Ship-gate scheduling: frozen verification checkouts, kept passes, CPU headroom for timing
/// gates, one Simulator per gate, overlapping gates, and gates on other fleet machines.
final class SchedulingTieredGatesXCTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-gate-scheduling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        tempRoot = URL(fileURLWithPath: try WorkspaceSandbox.canonicalRealPath(tempRoot.path, requireExisting: true))
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
    }

    // MARK: - Helpers

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String] = []
        func add(_ line: String) { lock.withLock { values.append(line) } }
        var all: [String] { lock.withLock { values } }
    }

    @discardableResult
    private func git(_ args: [String], in repo: URL) throws -> String {
        let res = try ProcessRunner.run("/usr/bin/git", ["-C", repo.path] + args, errorOutput: .merge, timeout: 20)
        XCTAssertTrue(res.succeeded, "git \(args) failed: \(res.text)")
        return res.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A repository whose second commit touches `src/`, so every `src/**` ship gate is selected
    /// against `HEAD~1`. `scripts` are committed executable; `scheduling` becomes
    /// `.cantrip/gate-scheduling.json`.
    private func makeRepo(gates: [TieredCommandGate], scripts: [String: String],
                          scheduling: [String: GateSchedule] = [:]) throws -> URL {
        let repo = tempRoot.appendingPathComponent("repo-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: repo.appendingPathComponent(".cantrip"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent("src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: repo.appendingPathComponent("Scripts"), withIntermediateDirectories: true)
        try git(["init", "-q", "-b", "main"], in: repo)
        try git(["config", "user.name", "Test Bot"], in: repo)
        try git(["config", "user.email", "test@example.com"], in: repo)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(TieredGatesConfig(shipGate: gates)).write(to: repo.appendingPathComponent(".cantrip/gates.json"))
        if !scheduling.isEmpty {
            try encoder.encode(GateSchedulingConfig(gates: scheduling))
                .write(to: repo.appendingPathComponent(GateSchedulingConfig.relativePath))
        }
        for (name, body) in scripts {
            let url = repo.appendingPathComponent("Scripts/\(name)")
            try body.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try "one\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "initial"], in: repo)
        try "two\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "change src"], in: repo)
        return repo
    }

    private func worker(_ id: String, transport: FleetWorkerConfig.Transport, capabilities: [String],
                        offload: FleetGateOffloadConfig? = nil, protected: [String]? = nil) -> FleetWorkerConfig {
        var config = FleetWorkerConfig(
            id: id, label: id, transport: transport, sshTarget: transport == .ssh ? "\(id)-host" : nil,
            os: .macos, arch: "arm64", maxSlots: 2, capabilities: capabilities,
            neverInterruptProcesses: protected, diskPaths: ["~"], minFreeRAMGB: 2, minFreeDiskGB: 10, enabled: true)
        config.gateOffload = offload
        return config
    }

    private static let miniToolchain = GateToolchain(
        xcodes: [.init(developerDirectory: "/Applications/Xcode.app/Contents/Developer", build: "27A9275", version: "27.1")],
        node: "v26.12.0", python: "3.14.8")

    /// A fleet of this Mac ("mini") and `workers`, all online, with injected probes and runs.
    private func fleet(
        _ workers: [FleetWorkerConfig],
        leases: [ResourceLease] = [],
        probe: @escaping @Sendable (FleetWorkerConfig) -> GateWorkerProbe?,
        execute: @escaping @Sendable (GateRemoteRequest) -> GateRemoteResult = { _ in .unavailable("not expected to run") }
    ) throws -> GateFleetEnvironment {
        let folder = tempRoot.appendingPathComponent("fleet-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let all = [worker("mini", transport: .local, capabilities: ["xcode", "node", "python", "simulator"])] + workers
        let url = folder.appendingPathComponent("workers.json")
        try JSONEncoder().encode(FleetConfigFile(version: 1, probeTTLSeconds: 15, workers: all)).write(to: url)
        let coordinator = FleetCoordinator(
            configURL: url,
            slots: FleetSlotStore(directory: folder.appendingPathComponent("slots", isDirectory: true)),
            backoff: FleetBackoffStore(url: folder.appendingPathComponent("backoff.json")),
            cache: FleetTelemetryCache(url: folder.appendingPathComponent("cache.json")),
            probeFn: { _ in .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 64, freeRAMGB: 40, freeDiskGB: 60,
                                                         cpuBusyRatio: 0.1, memoryPressure: 1, protectedProcess: nil, note: nil)) }
        )
        return GateFleetEnvironment(coordinator: coordinator, localToolchain: { Self.miniToolchain },
                                    activeLeases: { leases }, probe: probe, execute: { request, _ in execute(request) })
    }

    private func quietProbe(node: String = "v26.13.0", xcodeBuild: String = "27A9275", protected: String? = nil,
                            roundTrip: Double = 0.26, busy: Double = 0.1, disk: Double = 67) -> GateWorkerProbe {
        GateWorkerProbe(
            toolchain: GateToolchain(xcodes: [.init(developerDirectory: "/Applications/Xcode.app/Contents/Developer",
                                                    build: xcodeBuild, version: "27.x")], node: node, python: "3.14.2"),
            protectedProcess: protected, roundTripSeconds: roundTrip, cpuBusy: busy, freeDiskGB: disk)
    }

    private func makeEngine(log: Lines = Lines(), fleet: GateFleetEnvironment? = nil) throws -> TieredGatesEngine {
        let engine = TieredGatesEngine(
            trustStore: TieredGatesTrustStore(fileURL: tempRoot.appendingPathComponent("gates-trust.json")),
            stampStore: TieredGateStampStore(directoryURL: tempRoot.appendingPathComponent("stamps", isDirectory: true)),
            telemetryStore: HarnessTelemetryStore(
                fileURL: tempRoot.appendingPathComponent("telemetry.jsonl"),
                keyURL: tempRoot.appendingPathComponent("hmac.key")),
            testLogDirOverride: tempRoot.appendingPathComponent("test-logs", isDirectory: true),
            approvalOverride: .automatic,
            sandboxModeOverride: .off
        )
        engine.snapshotRoot = tempRoot.appendingPathComponent("snapshots", isDirectory: true)
        engine.buildSlots = { _, _, _, _ in GateBuildSlots.Hold(index: 0, descriptors: []) }
        engine.headroomSampler = { _ in GateHeadroomSample(cpuBusy: 0.05, memoryPressure: 1, load: 1, cores: 10) }
        engine.loadPerCore = { 0.1 }
        engine.headroomPolicy = GateHeadroomPolicy(maxCPUBusy: 0.6, consecutiveSamples: 2, sampleWindow: 0.01)
        engine.leaseSimulator = { _, _, _, _ in nil }
        engine.releaseSimulatorLeases = { _ in }
        engine.cantripBinary = nil
        engine.logSink = { log.add($0) }
        engine.fleetEnvironment = try fleet ?? self.fleet([], probe: { _ in nil })
        return engine
    }

    private func trust(_ engine: TieredGatesEngine, _ repo: URL) throws {
        let loaded = try engine.loadConfig(in: repo.path)
        try engine.trustStore.trust(repoRoot: loaded.repoRoot, configSHA256: loaded.sha256)
    }

    private func runShip(_ engine: TieredGatesEngine, _ repo: URL, _ options: TieredGateRunOptions) async throws -> TieredGateRunReport {
        try await engine.run(in: repo.path, tier: .ship, base: "HEAD~1", useCache: true, includeSpecialists: false,
                             requireTrust: true, options: options)
    }

    private func lineCount(_ url: URL) -> Int {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").count
    }

    private func entry(_ report: TieredGateRunReport, _ id: String) throws -> TieredGateRunEntry {
        try XCTUnwrap(report.entries.first { $0.id == id }, "no entry for \(id)")
    }

    // MARK: - 1. Frozen checkout: a pass is kept, and edits during the run don't void it

    func testPassOnFrozenCheckoutSurvivesWorktreeEditsAndIsNotRunAgainForTheSameCommit() async throws {
        let runs = tempRoot.appendingPathComponent("slow-runs.log")
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "slow-check", label: "Slow check", paths: ["src/**"], script: "Scripts/slow.sh")],
            scripts: ["slow.sh": "#!/bin/sh\necho run >> '\(runs.path)'\ncat src/app.swift\nsleep 1.5\n"])
        let log = Lines()
        let engine = try makeEngine(log: log)
        try trust(engine, repo)
        let commit = try git(["rev-parse", "HEAD"], in: repo)

        // An agent edits a tracked file and adds one while the gate runs, as on Dec 19.
        let editor = Task.detached {
            try await Task.sleep(nanoseconds: 500_000_000)
            try "edited while the gate ran\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
            try "new\n".write(to: repo.appendingPathComponent("src/added.swift"), atomically: true, encoding: .utf8)
        }
        let first = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true))
        try await editor.value
        XCTAssertFalse(try git(["status", "--porcelain"], in: repo).isEmpty, "the worktree was edited during the run")

        XCTAssertTrue(first.passed, "edits in the worktree must not void the pass: \(first.entries.map(\.summary))")
        XCTAssertEqual(try entry(first, "slow-check").status, .passed)
        XCTAssertEqual(first.headSHA, commit)
        XCTAssertNotNil(first.snapshotPath)
        XCTAssertEqual(lineCount(runs), 1)
        let snapshot = try XCTUnwrap(first.snapshotPath)
        XCTAssertEqual(try String(contentsOfFile: snapshot + "/src/app.swift", encoding: .utf8), "two\n",
                       "the gate saw the commit, not the edit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot + "/src/added.swift"))

        // The same commit again (worktree still dirty): the pass is kept, the gate doesn't run.
        let second = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true))
        XCTAssertTrue(second.passed)
        XCTAssertEqual(try entry(second, "slow-check").status, .cached)
        XCTAssertEqual(second.cachedCount, 1)
        XCTAssertEqual(second.ranCount, 0)
        XCTAssertEqual(lineCount(runs), 1, "a passed gate must not run again for the same commit")
        XCTAssertTrue(log.all.contains { $0.contains("[slow-check] kept its pass") }, "\(log.all)")

        // Before this change (the live checkout): the dirty tree means no stamp is read, so the gate runs again.
        let live = try await runShip(engine, repo, .live)
        XCTAssertEqual(try entry(live, "slow-check").status, .passed)
        XCTAssertEqual(lineCount(runs), 2, "the live path re-runs on a dirty tree, which is what the frozen checkout avoids")

        // A new commit that changes the gate's inputs runs it again.
        try git(["add", "-A"], in: repo)
        try git(["commit", "-q", "-m", "the edit"], in: repo)
        let third = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true))
        XCTAssertEqual(try entry(third, "slow-check").status, .passed)
        XCTAssertEqual(lineCount(runs), 3)
    }

    func testGateThatChangesItsCheckoutFailsAndTheCheckoutIsRestored() async throws {
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "writer", label: "Writes a file", paths: ["src/**"], script: "Scripts/write.sh")],
            scripts: ["write.sh": "#!/bin/sh\necho changed > src/app.swift\necho x > left-behind.txt\n"])
        let engine = try makeEngine()
        try trust(engine, repo)
        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true))
        XCTAssertFalse(report.passed)
        let writer = try entry(report, "writer")
        XCTAssertEqual(writer.status, .failed)
        XCTAssertTrue(writer.summary.contains("changed files in its verification checkout"), writer.summary)
        let snapshot = try XCTUnwrap(report.snapshotPath)
        XCTAssertEqual(try String(contentsOfFile: snapshot + "/src/app.swift", encoding: .utf8), "two\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot + "/left-behind.txt"))
        XCTAssertEqual(try String(contentsOf: repo.appendingPathComponent("src/app.swift"), encoding: .utf8), "two\n",
                       "the real worktree is never written by a gate on a frozen checkout")
    }

    func testOutsideSignalDefersButExitCodeTwoFails() async throws {
        let repo = try makeRepo(
            gates: [
                TieredCommandGate(id: "killed", label: "Killed from outside", paths: ["src/**"], script: "Scripts/killed.sh"),
                TieredCommandGate(id: "exit-two", label: "Fails like make", paths: ["src/**"], script: "Scripts/exit2.sh"),
            ],
            scripts: ["killed.sh": "#!/bin/sh\nkill -TERM $$\nsleep 2\n", "exit2.sh": "#!/bin/sh\necho 'make: *** [x] Error 1'\nexit 2\n"])
        let engine = try makeEngine()
        try trust(engine, repo)
        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true))
        XCTAssertFalse(report.passed)
        let killed = try entry(report, "killed")
        XCTAssertEqual(killed.status, .deferred, killed.summary)
        XCTAssertEqual(killed.exitCode, TieredGatesEngine.interruptedExitCode)
        XCTAssertTrue(killed.summary.contains("signal 15"), killed.summary)
        let failed = try entry(report, "exit-two")
        XCTAssertEqual(failed.status, .failed, "exit status 2 is a test result, never an interruption")
        XCTAssertEqual(failed.exitCode, 2)
        XCTAssertEqual(report.failedCount, 1)
        XCTAssertEqual(report.deferredCount, 1)
    }

    func testTimeoutWithColdBuildFoldersIsRetriedThenFailsAndAWarmGateFailsAtOnce() async throws {
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "slow-build", label: "Slow build", paths: ["src/**"], script: "Scripts/build.sh", timeoutSeconds: 5)],
            scripts: ["build.sh": "#!/bin/sh\nsleep 30\n"])
        let engine = try makeEngine()
        try trust(engine, repo)
        let options = TieredGateRunOptions(snapshot: true)
        let first = try await runShip(engine, repo, options)
        let gate = try entry(first, "slow-build")
        XCTAssertEqual(gate.status, .deferred, gate.summary)
        XCTAssertTrue(gate.summary.contains("try 1 of \(GateWarmth.coldTimeoutsAllowed)"), gate.summary)
        XCTAssertEqual(first.failedCount, 0)
        // Its remaining cold tries used up the same way.
        let checkout = try XCTUnwrap(first.snapshotPath)
        let used = GateWarmth(cacheDirectory: GateSnapshotPool.cacheDirectory(for: checkout), gateID: "slow-build")
        for attempt in 2...GateWarmth.coldTimeoutsAllowed { XCTAssertEqual(used.noteColdTimeout(), attempt) }
        // Still timing out after them: a failure, as a timeout always was.
        let last = try await runShip(engine, repo, options)
        XCTAssertEqual(try entry(last, "slow-build").status, .failed)
        XCTAssertEqual(try entry(last, "slow-build").exitCode, 124)

        // A gate that has ever finished in the checkout is warm: its next timeout fails at once.
        let warmth = GateWarmth(cacheDirectory: tempRoot.appendingPathComponent("warmth").path, gateID: "host swift/ship")
        XCTAssertEqual(warmth.noteColdTimeout(), 1)
        warmth.markWarm()
        XCTAssertTrue(warmth.isWarm)
        XCTAssertNil(warmth.noteColdTimeout(), "a warm gate's timeout is a failure")
    }

    // MARK: - 2. Timing gates wait for CPU headroom, and are deferred instead of failing

    func testTimingGateIsDeferredWhileTheMacIsBusyAndRunsOnceItIsQuiet() async throws {
        let runs = tempRoot.appendingPathComponent("stall-runs.log")
        let repo = try makeRepo(
            gates: [
                TieredCommandGate(id: "quick", label: "Quick", paths: ["src/**"], executable: "true"),
                TieredCommandGate(id: "stall-check", label: "Stall check", paths: ["src/**"], script: "Scripts/stall.sh"),
            ],
            scripts: ["stall.sh": "#!/bin/sh\necho run >> '\(runs.path)'\n"],
            scheduling: ["quick": GateSchedule(lane: .light), "stall-check": GateSchedule(lane: .timing)])
        let log = Lines()
        let engine = try makeEngine(log: log)
        try trust(engine, repo)
        // The Mac as it was at 12:13 on Dec 19: load 44 on 10 cores.
        engine.headroomSampler = { _ in GateHeadroomSample(cpuBusy: 0.97, memoryPressure: 1, load: 44, cores: 10) }
        var options = TieredGateRunOptions(snapshot: true, parallel: true, headroomWait: 0.3)

        let busy = try await runShip(engine, repo, options)
        let stall = try entry(busy, "stall-check")
        XCTAssertEqual(stall.status, .deferred, "a busy Mac defers a timing gate; it doesn't fail it")
        XCTAssertEqual(stall.exitCode, TieredGatesEngine.deferredExitCode)
        XCTAssertTrue(stall.summary.contains("too busy for a timing gate"), stall.summary)
        XCTAssertEqual(lineCount(runs), 0, "the gate must not measure anything while the Mac is busy")
        XCTAssertFalse(busy.passed, "a deferred gate is not a pass: nothing merges")
        XCTAssertEqual(busy.failedCount, 0, "and not a failure: nothing is held for a fix")
        XCTAssertEqual(try entry(busy, "quick").status, .passed)
        XCTAssertTrue(log.all.contains { $0.contains("[stall-check] waiting for CPU headroom") && $0.contains("load 44.0 on 10 cores") },
                      "\(log.all)")

        // Quiet again: the gate that passed is kept, only the deferred one runs.
        engine.headroomSampler = { _ in GateHeadroomSample(cpuBusy: 0.2, memoryPressure: 1, load: 2, cores: 10) }
        options.headroomWait = 5
        let quiet = try await runShip(engine, repo, options)
        XCTAssertTrue(quiet.passed)
        XCTAssertEqual(try entry(quiet, "stall-check").status, .passed)
        XCTAssertEqual(try entry(quiet, "quick").status, .cached)
        XCTAssertEqual(lineCount(runs), 1)
        XCTAssertTrue(log.all.contains { $0.contains("[stall-check] CPU headroom OK") }, "\(log.all)")
    }

    func testTimingGateChecksHeadroomAgainOnceItsSimulatorIsLeased() async throws {
        let runs = tempRoot.appendingPathComponent("stall-sim-runs")
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "stall-check", label: "Stall check", paths: ["src/**"], script: "Scripts/stall.sh")],
            scripts: ["stall.sh": "#!/bin/sh\necho run >> '\(runs.path)'\n"],
            scheduling: ["stall-check": GateSchedule(lane: .timing, simulator: true, simulatorDevice: "iPhone Duo")])
        let log = Lines()
        let engine = try makeEngine(log: log)
        try trust(engine, repo)
        // Quiet until the Simulator is leased (its start-up, or whatever began during the wait for it), busy after.
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var leased = false
            var released: [String] = []
        }
        let state = State()
        engine.leaseSimulator = { _, _, _, _ in
            state.lock.withLock { state.leased = true }
            return "DUO-1"
        }
        engine.releaseSimulatorLeases = { owner in state.lock.withLock { state.released.append(owner) } }
        engine.headroomSampler = { _ in
            state.lock.withLock { state.leased }
                ? GateHeadroomSample(cpuBusy: 0.95, memoryPressure: 1, load: 250, cores: 10)
                : GateHeadroomSample(cpuBusy: 0.1, memoryPressure: 1, load: 2, cores: 10)
        }
        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true, parallel: true, headroomWait: 0.3))
        let stall = try entry(report, "stall-check")
        XCTAssertEqual(stall.status, .deferred, stall.summary)
        XCTAssertTrue(stall.summary.contains("too busy for a timing gate"), stall.summary)
        XCTAssertEqual(lineCount(runs), 0, "the gate must not measure while its Simulator's start-up keeps the Mac busy")
        XCTAssertEqual(state.released.count, 1, "the Simulator goes back when the gate is put off")
        XCTAssertTrue(log.all.contains { $0.contains("[stall-check] leased Simulator") }, "\(log.all)")
    }

    func testGateWaitingForASimulatorHoldsNoBuildSlot() async throws {
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "stall-check", label: "Stall check", paths: ["src/**"], executable: "true")],
            scripts: [:],
            scheduling: ["stall-check": GateSchedule(lane: .timing, simulator: true, simulatorDevice: "iPhone Duo")])
        let engine = try makeEngine()
        try trust(engine, repo)
        // Dec 19: a timing gate took every build slot, then queued 11 minutes for a Simulator while
        // another tab's build sat behind it.
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var steps: [String] = []
            func note(_ step: String) { lock.withLock { steps.append(step) } }
        }
        let state = State()
        engine.leaseSimulator = { _, _, _, _ in
            state.note("simulator")
            return "DUO-1"
        }
        engine.releaseSimulatorLeases = { _ in state.note("simulator released") }
        engine.buildSlots = { _, exclusive, _, _ in
            state.note(exclusive ? "every slot" : "one slot")
            return GateBuildSlots.Hold(index: 0, descriptors: [])
        }
        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true, parallel: true, headroomWait: 2))
        XCTAssertEqual(try entry(report, "stall-check").status, .passed)
        XCTAssertEqual(state.steps, ["simulator", "every slot", "simulator released"])
    }

    func testPassIsKeptTheMomentItsGateFinishesNotWhenTheRunEnds() async throws {
        // Dec 19: a run stopped while its last gate queued for a Simulator had kept none of the six
        // passes before it; the next try ran them all again.
        let stamps = tempRoot.appendingPathComponent("stamps", isDirectory: true)
        let seen = tempRoot.appendingPathComponent("stamps-seen-by-the-last-gate")
        let repo = try makeRepo(
            gates: [
                TieredCommandGate(id: "quick", label: "Quick", paths: ["src/**"], executable: "true"),
                TieredCommandGate(id: "unit", label: "Unit", paths: ["src/**"], executable: "true"),
                TieredCommandGate(id: "launch", label: "Launch", paths: ["src/**"], script: "Scripts/last.sh"),
            ],
            scripts: ["last.sh": "#!/bin/sh\nls '\(stamps.path)' | grep -c json > '\(seen.path)'\nexit 1\n"],
            scheduling: ["quick": GateSchedule(lane: .light), "unit": GateSchedule(lane: .light), "launch": GateSchedule(lane: .serial)])
        let engine = try makeEngine()
        try trust(engine, repo)
        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true, parallel: true))
        XCTAssertEqual(try entry(report, "launch").status, .failed)
        let count = try String(contentsOf: seen, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(count, "2", "both earlier passes were already on disk while the last gate ran")
    }

    func testSimulatorLeaseOfARunThatWasCutShortIsReleasedByTheNextRun() async throws {
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "launch", label: "Launch", paths: ["src/**"], executable: "true")],
            scripts: [:],
            scheduling: ["launch": GateSchedule(lane: .serial, simulator: true, simulatorDevice: "iPhone Duo")])
        let log = Lines()
        let engine = try makeEngine(log: log)
        try trust(engine, repo)
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var leased: [String] = []
            var released: [String] = []
        }
        let state = State()
        engine.leaseSimulator = { _, owner, _, _ in
            state.lock.withLock { state.leased.append(owner) }
            return "DUO-1"
        }
        engine.releaseSimulatorLeases = { owner in state.lock.withLock { state.released.append(owner) } }

        // Dec 19: a run killed while its gate held a Simulator left the lease in place for hours.
        let options = TieredGateRunOptions(snapshot: true, parallel: true)
        let first = try await runShip(engine, repo, options)
        let cache = GateSnapshotPool.cacheDirectory(for: try XCTUnwrap(first.snapshotPath))
        let journal = GateSimulatorOwners(cacheDirectory: cache)
        XCTAssertEqual(journal.drain(), [], "a run that ends on its own leaves no owner on record")
        XCTAssertEqual(state.released, state.leased)

        let orphan = UUID().uuidString
        journal.add(orphan)
        journal.add("not-an-owner; rm -rf /")
        try "change\n".write(to: repo.appendingPathComponent("src/again.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "-A"], in: repo)
        _ = try git(["commit", "-q", "-m", "again"], in: repo)
        _ = try await runShip(engine, repo, options)
        XCTAssertTrue(state.released.contains(orphan), "\(state.released)")
        XCTAssertFalse(state.released.contains { $0.contains("rm -rf") }, "only lease owners Cantrip made are released")
        XCTAssertEqual(journal.drain(), [])
        XCTAssertTrue(log.all.contains { $0.contains("an earlier run that was cut short left behind") }, "\(log.all)")
    }

    func testHeadroomWaitNeedsConsecutiveQuietSamplesWithinItsBudget() {
        var clock = Date(timeIntervalSince1970: 1_000)
        func sampler(_ values: [Double]) -> (TimeInterval) -> GateHeadroomSample {
            var index = 0
            return { window in
                clock.addTimeInterval(window)
                defer { index += 1 }
                return GateHeadroomSample(cpuBusy: values[min(index, values.count - 1)], memoryPressure: 1, load: 3, cores: 10)
            }
        }
        let policy = GateHeadroomPolicy(maxCPUBusy: 0.6, consecutiveSamples: 2, sampleWindow: 2)
        // One quiet second between two builds doesn't count; two quiet samples in a row do.
        let admitted = GateHeadroom.wait(policy: policy, budget: 120, sampler: sampler([0.9, 0.3, 0.95, 0.4, 0.5]),
                                         pause: { clock.addTimeInterval($0) }, now: { clock })
        XCTAssertTrue(admitted.admitted)
        XCTAssertEqual(admitted.last.cpuBusy, 0.5)
        XCTAssertGreaterThanOrEqual(admitted.waited, 10)

        clock = Date(timeIntervalSince1970: 1_000)
        let refused = GateHeadroom.wait(policy: policy, budget: 30, sampler: sampler([0.99]),
                                        pause: { clock.addTimeInterval($0) }, now: { clock })
        XCTAssertFalse(refused.admitted)
        XCTAssertGreaterThanOrEqual(refused.waited, 30)

        // Memory pressure refuses even an idle CPU.
        XCTAssertFalse(policy.admits(GateHeadroomSample(cpuBusy: 0.1, memoryPressure: 2, load: 1, cores: 10)))
        XCTAssertTrue(policy.admits(GateHeadroomSample(cpuBusy: 0.6, memoryPressure: 1, load: 1, cores: 10)))
    }

    func testBuildSlotsAreTakenBeforeAGateStartsAndATimingGateTakesThemAll() throws {
        let store = BuildQueue.Store(directory: tempRoot.appendingPathComponent("queue", isDirectory: true))
        let policy = BuildQueue.Policy(slots: 2)
        let idle: () -> BuildQueue.Resources = { BuildQueue.Resources(load: 1, cores: 10, memoryPressure: 1) }
        func acquire(exclusive: Bool, budget: TimeInterval) -> GateBuildSlots.Hold? {
            GateBuildSlots.acquire(title: "gate test", exclusive: exclusive, budget: budget, store: store,
                                   policy: policy, resources: idle, poll: 0.05)
        }
        let first = try XCTUnwrap(acquire(exclusive: false, budget: 1))
        let second = try XCTUnwrap(acquire(exclusive: false, budget: 1))
        XCTAssertNotEqual(first.index, second.index)
        XCTAssertNil(acquire(exclusive: false, budget: 0.2), "both slots are taken: a third build waits, then is deferred")
        XCTAssertNil(acquire(exclusive: true, budget: 0.2), "a timing gate never starts beside a running build")
        first.release()
        second.release()
        let alone = try XCTUnwrap(acquire(exclusive: true, budget: 1))
        XCTAssertNil(acquire(exclusive: false, budget: 0.2), "no build starts beside a timing gate")
        alone.release()
        XCTAssertNotNil(acquire(exclusive: false, budget: 1))
    }

    // MARK: - 3. Simulator gates never share a Simulator

    func testTwoSimulatorGatesGetTheirOwnLeaseOwnersAndNeverTheSameSimulator() async throws {
        let seen = tempRoot.appendingPathComponent("owners", isDirectory: true)
        try FileManager.default.createDirectory(at: seen, withIntermediateDirectories: true)
        let script = "#!/bin/sh\nprintf '%s' \"$CANTRIP_TAB_ID\" > '\(seen.path)'/$CANTRIP_GATE_ID\nsleep 0.7\n"
        let repo = try makeRepo(
            gates: [
                TieredCommandGate(id: "launch", label: "Launch", paths: ["src/**"], script: "Scripts/sim.sh"),
                TieredCommandGate(id: "smoothness", label: "Smoothness", paths: ["src/**"], script: "Scripts/sim.sh"),
            ],
            scripts: ["sim.sh": script],
            scheduling: [
                "launch": GateSchedule(lane: .build, simulator: true, simulatorDevice: "iPhone Duo"),
                "smoothness": GateSchedule(lane: .build, simulator: true, simulatorDevice: "iPhone Duo"),
            ])
        let engine = try makeEngine()
        try trust(engine, repo)

        /// A pool like `SimulatorPool`: an owner asking again gets its lease back, another owner
        /// gets another Simulator (the pool's, then a copy), and no Simulator has two owners.
        final class Pool: @unchecked Sendable {
            let lock = NSLock()
            var held: [String: String] = [:]      // owner → UDID
            var everShared = false
            var leased: [(owner: String, udid: String)] = []
            var released: [String] = []
            func lease(_ owner: String) -> String {
                lock.withLock {
                    if let mine = held[owner] { return mine }
                    let udid = ["POOL-DUO", "COPY-1", "COPY-2"].first { !held.values.contains($0) } ?? "NONE"
                    if held.values.contains(udid) { everShared = true }
                    held[owner] = udid
                    leased.append((owner, udid))
                    return udid
                }
            }
            func release(_ owner: String) {
                lock.withLock {
                    held[owner] = nil
                    released.append(owner)
                }
            }
        }
        let pool = Pool()
        engine.leaseSimulator = { device, owner, _, _ in
            XCTAssertEqual(device, "iPhone Duo")
            return pool.lease(owner)
        }
        engine.releaseSimulatorLeases = { pool.release($0) }

        let report = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true, parallel: true))
        XCTAssertTrue(report.passed, "\(report.entries.map(\.summary))")
        let launchOwner = try String(contentsOf: seen.appendingPathComponent("launch"), encoding: .utf8)
        let smoothOwner = try String(contentsOf: seen.appendingPathComponent("smoothness"), encoding: .utf8)
        XCTAssertNotNil(UUID(uuidString: launchOwner), "each gate leases as its own owner (CANTRIP_TAB_ID)")
        XCTAssertNotNil(UUID(uuidString: smoothOwner))
        XCTAssertNotEqual(launchOwner, smoothOwner, "two gates never lease as the same owner")
        XCTAssertEqual(pool.leased.count, 2)
        XCTAssertEqual(Set(pool.leased.map(\.udid)).count, 2, "two gates running together never get the same Simulator")
        XCTAssertFalse(pool.everShared)
        XCTAssertEqual(Set(pool.leased.map(\.owner)), [launchOwner, smoothOwner])
        XCTAssertEqual(Set(pool.released), [launchOwner, smoothOwner], "each gate's lease ends with the gate")
        XCTAssertTrue(pool.held.isEmpty)

        // No Simulator free in time: the gate is deferred before its clock starts, not failed.
        try "three\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "another change"], in: repo)
        engine.leaseSimulator = { _, _, _, _ in nil }
        let none = try await runShip(engine, repo, TieredGateRunOptions(snapshot: true, parallel: true, slotWait: 0.1))
        XCTAssertEqual(try entry(none, "launch").status, .deferred)
        XCTAssertTrue(try entry(none, "launch").summary.contains("no iPhone Duo Simulator came free"))
        XCTAssertEqual(none.failedCount, 0)
    }

    func testSimulatorGatesNeverLeaveThisMac() {
        let schedule = GateSchedule(lane: .build, simulator: true, simulatorDevice: "iPhone Duo",
                                    fleet: GateFleetPolicy(capability: "xcode", toolchain: .xcode)).validated
        XCTAssertNil(schedule.fleet, "a Simulator gate stays where the Simulator pool is")
        XCTAssertEqual(schedule.simulatorDevice, "iPhone Duo")
        XCTAssertNil(GateSchedule(simulator: true, simulatorDevice: "--exact").validated.simulatorDevice)
        XCTAssertFalse(GateFleetPolicy(capability: "simulator", toolchain: .xcode).isValid)
        XCTAssertFalse(GateFleetPolicy(capability: "node", toolchain: .node, dependencies: ["../outside"]).isValid)
        XCTAssertFalse(GateFleetPolicy(capability: "node", toolchain: .node, dependencies: ["/etc"]).isValid)
        XCTAssertTrue(GateFleetPolicy(capability: "node", toolchain: .node, dependencies: ["web/node_modules"]).isValid)
    }

    // MARK: - 4. Independent gates overlap

    func testIndependentGatesOverlapAndUnscheduledGatesRunOneAtATime() async throws {
        let marks = tempRoot.appendingPathComponent("marks", isDirectory: true)
        try FileManager.default.createDirectory(at: marks, withIntermediateDirectories: true)
        // Each gate notes how many gates were running when it started.
        let script = """
        #!/bin/sh
        touch '\(marks.path)'/running-$CANTRIP_GATE_ID
        sleep 0.8
        ls '\(marks.path)' | grep -c '^running-' > '\(marks.path)'/seen-$CANTRIP_GATE_ID
        sleep 0.6
        rm -f '\(marks.path)'/running-$CANTRIP_GATE_ID
        """
        let ids = ["alpha", "beta", "gamma"]
        let gates = ids.map { TieredCommandGate(id: $0, label: $0, paths: ["src/**"], script: "Scripts/mark.sh", cacheable: false) }
        func seen() throws -> [Int] {
            try ids.map { Int(try String(contentsOf: marks.appendingPathComponent("seen-\($0)"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1 }
        }

        let parallelRepo = try makeRepo(gates: gates, scripts: ["mark.sh": script + "\n"],
                                        scheduling: Dictionary(uniqueKeysWithValues: ids.map { ($0, GateSchedule(lane: .light)) }))
        let engine = try makeEngine()
        try trust(engine, parallelRepo)
        let parallel = try await runShip(engine, parallelRepo, TieredGateRunOptions(snapshot: true, parallel: true))
        XCTAssertTrue(parallel.passed, "\(parallel.entries.map(\.summary))")
        XCTAssertEqual(try seen(), [3, 3, 3], "all three independent gates ran at the same time")

        // The same gates without a schedule (and with one but `parallel` off): one at a time, in order.
        let serialRepo = try makeRepo(gates: gates, scripts: ["mark.sh": script + "\n"])
        try trust(engine, serialRepo)
        let serial = try await runShip(engine, serialRepo, TieredGateRunOptions(snapshot: true, parallel: true))
        XCTAssertTrue(serial.passed)
        XCTAssertEqual(try seen(), [1, 1, 1], "gates without a schedule never overlap")
        XCTAssertGreaterThanOrEqual(serial.durationMS, 4_200, "three 1.4 s gates in a row")
        XCTAssertLessThan(parallel.durationMS * 10, serial.durationMS * 7, "together they take about as long as one")
        XCTAssertEqual(serial.entries.map(\.id), ids, "the report keeps the order gates.json lists")
    }

    func testScheduleComesFromTheBaseCommitSoABranchCannotLoosenItsOwnRun() throws {
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "stall-check", label: "Stall", paths: ["src/**"], executable: "true")],
            scripts: [:], scheduling: ["stall-check": GateSchedule(lane: .timing)])
        let base = try git(["rev-parse", "HEAD"], in: repo)
        // The branch rewrites the schedule to skip the headroom wait.
        let encoder = JSONEncoder()
        try encoder.encode(GateSchedulingConfig(gates: ["stall-check": GateSchedule(lane: .light)]))
            .write(to: repo.appendingPathComponent(GateSchedulingConfig.relativePath))
        try git(["commit", "-q", "-am", "loosen schedule"], in: repo)
        XCTAssertEqual(GateSchedulingConfig.load(repoRoot: repo.path, commit: nil).schedule(for: "stall-check").effectiveLane, .light)
        XCTAssertEqual(GateSchedulingConfig.load(repoRoot: repo.path, commit: base).schedule(for: "stall-check").effectiveLane, .timing,
                       "a merge reads the schedule from its base commit")
        // No file, or a broken one: every gate runs alone, on this Mac.
        try "{ not json".write(to: repo.appendingPathComponent(GateSchedulingConfig.relativePath), atomically: true, encoding: .utf8)
        let broken = GateSchedulingConfig.load(repoRoot: repo.path, commit: nil).schedule(for: "stall-check")
        XCTAssertEqual(broken.effectiveLane, .serial)
        XCTAssertNil(broken.fleet)
    }

    func testRepositorySchedulingFileNamesOnlyRealShipGatesAndKeepsSimulatorGatesHere() throws {
        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = try makeEngine()
        let loaded = try engine.loadConfig(in: repoRoot.path)
        let data = try Data(contentsOf: repoRoot.appendingPathComponent(GateSchedulingConfig.relativePath))
        let scheduling = try JSONDecoder().decode(GateSchedulingConfig.self, from: data)
        let shipIDs = Set(loaded.config.shipGate.map(\.id))
        XCTAssertFalse(scheduling.gates.isEmpty)
        for (id, raw) in scheduling.gates {
            XCTAssertTrue(shipIDs.contains(id), "\(id) in gate-scheduling.json is not a ship gate")
            XCTAssertEqual(raw.validated, raw, "\(id)'s schedule has a part that would be dropped")
        }
        XCTAssertEqual(scheduling.schedule(for: "ios-ui-smoothness-ship").effectiveLane, .serial,
                       "its hitch numbers are informational, so it doesn't wait for a quiet Mac")
        for id in ["ios-ui-smoothness-ship", "ios-release-launch-ship"] {
            let schedule = scheduling.schedule(for: id)
            XCTAssertTrue(schedule.usesSimulator, "\(id) leases its own Simulator")
            XCTAssertNotNil(schedule.simulatorDevice)
            XCTAssertNil(schedule.fleet)
        }
    }

    // MARK: - 5. Gates on other fleet machines

    private var nodePolicy: GateFleetPolicy { GateFleetPolicy(capability: "node", toolchain: .node) }
    private var studio: FleetWorkerConfig {
        worker("studio", transport: .ssh, capabilities: ["xcode", "node", "python"],
               offload: FleetGateOffloadConfig(enabled: true, protectedProcesses: ["bench_runner"], exclusiveLeases: ["bench-lab"]))
    }

    private func lease(_ resource: String, owner: String) -> ResourceLease {
        ResourceLease(id: UUID(), resource: resource, ownerLabel: owner, ownerTabID: nil, ownerGoalID: nil, ownerMilestoneID: nil,
                      ownerPID: nil, acquiredAt: Date(), expiresAt: Date().addingTimeInterval(3_600), ttlSeconds: 3_600)
    }

    private func reason(_ result: Result<GateFleetDispatcher.Choice, GateFleetDispatcher.Skip>) -> String {
        if case .failure(let skip) = result { return skip.reason }
        return "chosen"
    }

    func testWorkerIsChosenOnlyWithHeadroomNoLeaseNoBenchmarkAndAnEquivalentToolchain() throws {
        // Eligible: gate offload on, quiet, fast link, same Node major.
        let chosen = GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe() }))
        guard case .success(let choice) = chosen else { return XCTFail(reason(chosen)) }
        XCTAssertEqual(choice.worker.id, "studio")
        XCTAssertEqual(choice.match.description, "node v26.13.0 (here v26.12.0)", "the toolchain it used is recorded")

        // Gate offload is opt-in per worker.
        var plain = studio
        plain.gateOffload = nil
        XCTAssertTrue(reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([plain], probe: { _ in self.quietProbe() })))
            .contains("gate offload isn't switched on"))

        // A lease held on the worker (a benchmark's, or the generic exclusive one) keeps gates off it.
        for held in ["bench-lab", "fleet-exclusive:studio"] {
            let environment = try fleet([studio], leases: [lease(held, owner: "benchmark run")], probe: { _ in
                XCTFail("a leased worker must not even be probed")
                return nil
            })
            let why = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: environment))
            XCTAssertTrue(why.contains("lease \(held) is held by benchmark run"), why)
        }
        XCTAssertEqual(GateFleetDispatcher.exclusiveLeaseNames(for: studio), ["fleet-exclusive:studio", "bench-lab"])

        // A benchmark process running there, lease or not.
        let bench = reason(GateFleetDispatcher.choose(policy: nodePolicy,
                                                       environment: try fleet([studio], probe: { _ in self.quietProbe(protected: "bench_runner-pt15") })))
        XCTAssertTrue(bench.contains("a protected workload is running there (bench_runner-pt15)"), bench)
        XCTAssertEqual(GateFleetDispatcher.protectedProcesses(for: worker("w", transport: .ssh, capabilities: [],
            offload: .init(enabled: true, protectedProcesses: ["Bench_Runner", "bad pattern; rm"]), protected: ["game"])), ["game", "bench_runner"])

        // A slow link, a busy CPU, a full disk.
        let slow = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe(roundTrip: 1.36) })))
        XCTAssertTrue(slow.contains("its link is slow (1.4 s round trip"), slow)
        let busy = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe(busy: 0.9) })))
        XCTAssertTrue(busy.contains("it is busy (CPU 90%)"), busy)
        let full = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe(disk: 12) })))
        XCTAssertTrue(full.contains("low on disk (12 GB free"), full)
        let silent = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in nil })))
        XCTAssertTrue(silent.contains("it didn't answer"), silent)

        // Node 18 there, Node 26 here: not equivalent.
        let node = reason(GateFleetDispatcher.choose(policy: nodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe(node: "v18.15.0") })))
        XCTAssertTrue(node.contains("its node differs (v18.15.0; this Mac uses v26.12.0)"), node)
    }

    func testAPassOnAnotherSDKNeverCounts() throws {
        let xcodePolicy = GateFleetPolicy(capability: "xcode", toolchain: .xcode)
        // The worker only has Xcode 27.3 (27C47); this Mac builds with 27.1 (27A9275).
        let other = reason(GateFleetDispatcher.choose(policy: xcodePolicy, environment: try fleet([studio], probe: { _ in self.quietProbe(xcodeBuild: "27C47") })))
        XCTAssertTrue(other.contains("its Xcode differs") && other.contains("27C47") && other.contains("27A9275")
            && other.contains("wouldn't count for this SDK"), other)

        // The same build installed there, beside another: that one is used, by DEVELOPER_DIR.
        let both = GateToolchain(xcodes: [
            .init(developerDirectory: "/Applications/Xcode-27.3.app/Contents/Developer", build: "27C47", version: "27.3"),
            .init(developerDirectory: "/Users/x/Applications/Xcode-27.1.app/Contents/Developer", build: "27A9275", version: "27.1"),
        ], node: nil, python: nil)
        guard case .success(let match) = Self.miniToolchain.equivalent(.xcode, on: both) else { return XCTFail("same build must match") }
        XCTAssertEqual(match.developerDirectory, "/Users/x/Applications/Xcode-27.1.app/Contents/Developer")
        XCTAssertEqual(match.description, "Xcode 27.1 (27A9275)")

        // Python must match to the minor version; Node to the major.
        XCTAssertNotNil(try? Self.miniToolchain.equivalent(.python, on: GateToolchain(python: "3.14.2")).get())
        XCTAssertNil(try? Self.miniToolchain.equivalent(.python, on: GateToolchain(python: "3.15.2")).get())
        XCTAssertNil(try? Self.miniToolchain.equivalent(.node, on: GateToolchain(node: nil)).get())
    }

    func testGateRunsOnTheWorkerRecordsMachineAndToolchainAndFallsBackHereWhenItCannot() async throws {
        let localRuns = tempRoot.appendingPathComponent("local-runs.log")
        let repo = try makeRepo(
            gates: [TieredCommandGate(id: "web-tests", label: "Web tests", paths: ["src/**"], script: "Scripts/web.sh", timeoutSeconds: 60)],
            scripts: ["web.sh": "#!/bin/sh\necho run >> '\(localRuns.path)'\n"],
            scheduling: ["web-tests": GateSchedule(lane: .light, fleet: GateFleetPolicy(
                capability: "node", toolchain: .node, dependencies: ["web/node_modules"]))])
        let commit = try git(["rev-parse", "HEAD"], in: repo)
        let requests = Lines()
        let options = TieredGateRunOptions(snapshot: true, parallel: true, fleet: true)

        // 1. The worker has room: the gate runs there, and the pass says where and on what.
        let log = Lines()
        let engine = try makeEngine(log: log, fleet: try fleet([studio], probe: { _ in self.quietProbe() }, execute: { request in
            requests.add("\(request.worker.id)|\(request.commit)|\(request.command.joined(separator: " "))|\(request.dependencies.joined(separator: ","))|\(Int(request.timeout))|\(request.protectedProcesses.joined(separator: ","))")
            return .completed(exitCode: 0, output: "12 tests passed", seconds: 14.2, syncSeconds: 1.5, timedOut: false, changedFiles: [])
        }))
        try trust(engine, repo)
        let remote = try await runShip(engine, repo, options)
        XCTAssertTrue(remote.passed, "\(remote.entries.map(\.summary))")
        let ran = try entry(remote, "web-tests")
        XCTAssertEqual(ran.status, .passed)
        XCTAssertEqual(ran.machine, "studio")
        XCTAssertEqual(ran.toolchain, "node v26.13.0 (here v26.12.0)")
        XCTAssertEqual(ran.durationMS, 14_200)
        XCTAssertEqual(lineCount(localRuns), 0, "it didn't also run here")
        XCTAssertEqual(requests.all, ["studio|\(commit)|./Scripts/web.sh|web/node_modules|60|bench_runner"])
        XCTAssertTrue(log.all.contains { $0.contains("[web-tests] passed on studio · node v26.13.0 (here v26.12.0) · 14.2s") }, "\(log.all)")
        let stamp = try XCTUnwrap(engine.stampStore.lookup(key: try XCTUnwrap(ran.stampKey)))
        XCTAssertEqual(stamp.machine, "studio")
        XCTAssertEqual(stamp.toolchain, "node v26.13.0 (here v26.12.0)")

        // 2. A benchmark's lease is held: the gate stays here, and passes here.
        try "three\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "second change"], in: repo)
        let leasedLog = Lines()
        let leased = try makeEngine(log: leasedLog, fleet: try fleet([studio], leases: [lease("bench-lab", owner: "benchmark run")],
                                                                    probe: { _ in self.quietProbe() }, execute: { _ in
            XCTFail("nothing may run on a leased worker")
            return .unavailable("leased")
        }))
        try trust(leased, repo)
        let stayed = try await runShip(leased, repo, options)
        XCTAssertTrue(stayed.passed)
        XCTAssertEqual(try entry(stayed, "web-tests").machine, "mini")
        XCTAssertEqual(lineCount(localRuns), 1)
        XCTAssertTrue(leasedLog.all.contains { $0.contains("[web-tests] stays on mini: studio: lease bench-lab is held by benchmark run") },
                      "\(leasedLog.all)")

        // 3. The worker drops out mid-run (or a benchmark starts there): the gate runs here instead of failing.
        try "four\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "third change"], in: repo)
        let droppedLog = Lines()
        let dropped = try makeEngine(log: droppedLog, fleet: try fleet([studio], probe: { _ in self.quietProbe() }, execute: { _ in
            .unavailable("the gate was stopped there to make way (protected workload:bench_runner)")
        }))
        try trust(dropped, repo)
        let fellBack = try await runShip(dropped, repo, options)
        XCTAssertTrue(fellBack.passed, "a worker that can't run the gate never fails it")
        XCTAssertEqual(try entry(fellBack, "web-tests").machine, "mini")
        XCTAssertEqual(lineCount(localRuns), 2)
        XCTAssertTrue(droppedLog.all.contains { $0.contains("stays on mini: studio: the gate was stopped there to make way") }, "\(droppedLog.all)")

        // 4. Only a pass there counts. A failure or a timeout there is decided here, exactly as
        // before gates could leave this Mac: another machine can't fail a gate (or pass a failing one).
        try "five\n".write(to: repo.appendingPathComponent("src/app.swift"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho run >> '\(localRuns.path)'\necho 'really broken'\nexit 1\n"
            .write(to: repo.appendingPathComponent("Scripts/web.sh"), atomically: true, encoding: .utf8)
        try git(["commit", "-q", "-am", "fourth change, breaks the gate"], in: repo)
        let failingLog = Lines()
        let failing = try makeEngine(log: failingLog, fleet: try fleet([studio], probe: { _ in self.quietProbe() }, execute: { _ in
            .completed(exitCode: 1, output: "1 test failed", seconds: 3, syncSeconds: 0.2, timedOut: false, changedFiles: [])
        }))
        try trust(failing, repo)
        let failed = try await runShip(failing, repo, options)
        XCTAssertFalse(failed.passed)
        XCTAssertEqual(try entry(failed, "web-tests").status, .failed)
        XCTAssertEqual(try entry(failed, "web-tests").machine, "mini", "the failing verdict is this Mac's own run")
        XCTAssertEqual(lineCount(localRuns), 3)
        XCTAssertTrue(failingLog.all.contains { $0.contains("[web-tests] failed (exit 1) on studio after 3.0s") && $0.contains("this Mac decides") },
                      "\(failingLog.all)")

        // 5. Without `fleet` in the options nothing leaves this Mac.
        let home = try await runShip(failing, repo, TieredGateRunOptions(snapshot: true, parallel: true))
        XCTAssertEqual(try entry(home, "web-tests").machine, "mini")
        XCTAssertEqual(lineCount(localRuns), 4)
    }

    func testRemoteRunnerScriptProtectsTheWorkerAndItsOutputParses() throws {
        let request = GateRemoteRequest(
            worker: studio, snapshotPath: "/tmp/snap", commit: String(repeating: "a", count: 40), repoKey: "abc123", gateID: "web-tests",
            tier: "ship", command: ["make", "test-web's"], workdir: ".", timeout: 120,
            developerDirectory: "/Applications/Xcode.app/Contents/Developer", dependencies: ["web/node_modules"],
            dependencyFingerprint: "f00d", protectedProcesses: ["bench_runner"])
        let script = GateRemoteExecutor.runScript(request, syncedDependencies: ["web/node_modules"])
        XCTAssertTrue(script.contains("/usr/bin/nice -n 10 'make' 'test-web'\\''s'"), "the gate runs at low priority, arguments quoted")
        XCTAssertTrue(script.contains("grep -i -F -m1 -e 'bench_runner'"), "the watchdog looks for the protected workload")
        XCTAssertTrue(script.contains("kill -TERM -- \"-$pid\""), "and stops only the gate's own process group")
        XCTAssertFalse(script.contains("pkill") || script.contains("killall"), "nothing else on the worker is ever signalled")
        XCTAssertTrue(script.contains("export DEVELOPER_DIR='/Applications/Xcode.app/Contents/Developer'"))
        XCTAssertTrue(script.contains("-ge 120"))
        XCTAssertTrue(GateRemoteExecutor.probeScript(protectedProcesses: ["bench_runner"]).contains("protected=$(protected)"))
        XCTAssertEqual(GateRemoteExecutor.syncReceiver, "/usr/sbin/taskpolicy -b /usr/bin/rsync", "a sync is a background task on the worker")

        let done = try XCTUnwrap(GateRemoteExecutor.parseRun("ok 12 tests\n\n\(GateRemoteExecutor.resultMarker) state=done exit=0 seconds=14 dirty=\n"))
        XCTAssertEqual(done, .init(state: "done", exitCode: 0, seconds: 14, changedFiles: [], reason: nil, output: "ok 12 tests"))
        let dirty = try XCTUnwrap(GateRemoteExecutor.parseRun("x\n\(GateRemoteExecutor.resultMarker) state=done exit=0 seconds=3 dirty=a file.txt|b.txt|"))
        XCTAssertEqual(dirty.changedFiles, ["a file.txt", "b.txt"])
        let stopped = try XCTUnwrap(GateRemoteExecutor.parseRun("\(GateRemoteExecutor.resultMarker) state=protected-workload:bench_runner exit=143 seconds=9 dirty="))
        XCTAssertEqual(stopped.state, "protected-workload:bench_runner")
        let gaveUp = try XCTUnwrap(GateRemoteExecutor.parseRun("\n\(GateRemoteExecutor.resultMarker) state=unavailable reason=checkout-failed"))
        XCTAssertEqual(gaveUp.reason, "checkout-failed")
        XCTAssertNil(GateRemoteExecutor.parseRun("connection reset by peer"), "no result line means the run can't be trusted")

        let probe = try XCTUnwrap(GateRemoteExecutor.parseProbe("""
        xcode=/Applications/Xcode.app/Contents/Developer|27C47|27.3
        xcode=/Users/x/Applications/Xcode-27.2.app/Contents/Developer|27B52|27.2
        node=v26.13.0
        python=3.15.2
        cores=18
        load=4.5
        disk_kb=70254592
        protected=Python_bench_runner.py
        probe=ok
        """, roundTripSeconds: 0.26))
        XCTAssertEqual(probe.toolchain.xcodes.map(\.build), ["27C47", "27B52"])
        XCTAssertEqual(probe.toolchain.node, "v26.13.0")
        XCTAssertEqual(probe.protectedProcess, "Python_bench_runner.py")
        XCTAssertEqual(probe.cpuBusy, 0.25, accuracy: 0.001)
        XCTAssertEqual(probe.freeDiskGB, 67, accuracy: 0.1)
        XCTAssertNil(GateRemoteExecutor.parseProbe("node=v26.13.0\n", roundTripSeconds: 0.2), "a probe that didn't finish is no probe")
    }

    /// Runs the worker-side script for real under bash, with `home` standing in for the worker's
    /// home folder, and returns what Cantrip would parse from it.
    private func runWorkerScript(_ request: GateRemoteRequest, home: URL) throws -> GateRemoteExecutor.ParsedRun? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-s"]
        process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": NSTemporaryDirectory()]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = output
        try process.run()
        input.fileHandleForWriting.write(Data(GateRemoteExecutor.runScript(request, syncedDependencies: []).utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return GateRemoteExecutor.parseRun(String(decoding: data, as: UTF8.self))
    }

    func testWorkerScriptReallyRunsTheGateAtTheCommitAndStopsOnlyItsOwnProcesses() throws {
        // The worker's checkout as Cantrip prepares it: a repository holding the pushed commit.
        let source = try makeRepo(gates: [], scripts: ["gate.sh": "#!/bin/sh\necho \"gate ran at $(git rev-parse --short HEAD) as $CANTRIP_GATE_ID\"\nexit ${GATE_EXIT:-0}\n"])
        let commit = try git(["rev-parse", "HEAD"], in: source)
        let home = tempRoot.appendingPathComponent("worker-home", isDirectory: true)
        let checkout = home.appendingPathComponent(GateRemoteExecutor.remoteDirectory(repoKey: "abc123"), isDirectory: true)
        try FileManager.default.createDirectory(at: checkout.deletingLastPathComponent(), withIntermediateDirectories: true)
        let clone = try ProcessRunner.run("/usr/bin/git", ["clone", "-q", source.path, checkout.path], errorOutput: .merge, timeout: 30)
        XCTAssertTrue(clone.succeeded, clone.text)
        // Left dirty and on another commit by whatever ran there before: the script must put that right.
        try git(["checkout", "-q", "--detach", "HEAD~1"], in: checkout)
        try "stale\n".write(to: checkout.appendingPathComponent("leftover.txt"), atomically: true, encoding: .utf8)

        func request(_ command: [String], timeout: TimeInterval = 60, protected: [String] = []) -> GateRemoteRequest {
            GateRemoteRequest(worker: studio, snapshotPath: source.path, commit: commit, repoKey: "abc123", gateID: "web-tests",
                              tier: "ship", command: command, workdir: ".", timeout: timeout, developerDirectory: nil,
                              dependencies: [], dependencyFingerprint: "", protectedProcesses: protected)
        }

        let passed = try XCTUnwrap(runWorkerScript(request(["/bin/sh", "Scripts/gate.sh"]), home: home))
        XCTAssertEqual(passed.state, "done")
        XCTAssertEqual(passed.exitCode, 0)
        XCTAssertEqual(passed.changedFiles, [])
        XCTAssertTrue(passed.output.contains("gate ran at \(commit.prefix(7)) as web-tests"), passed.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("leftover.txt").path))

        let failed = try XCTUnwrap(runWorkerScript(request(["/bin/sh", "-c", "echo boom; exit 3"]), home: home))
        XCTAssertEqual(failed.exitCode, 3, "the gate's own verdict comes back as it is")
        XCTAssertEqual(failed.state, "done")

        let dirtied = try XCTUnwrap(runWorkerScript(request(["/bin/sh", "-c", "echo x > made-by-the-gate.txt"]), home: home))
        XCTAssertEqual(dirtied.changedFiles, ["made-by-the-gate.txt"], "a pass from a checkout the gate changed can be told apart")

        // Too long: only the gate's own process group is stopped, children included.
        let child = tempRoot.appendingPathComponent("gate-child.pid")
        let began = Date()
        let slow = try XCTUnwrap(runWorkerScript(
            request(["/bin/sh", "-c", "/bin/sleep 300 & echo $! > '\(child.path)'; wait"], timeout: 1), home: home))
        XCTAssertEqual(slow.state, "timeout")
        XCTAssertLessThan(Date().timeIntervalSince(began), 30)
        let childPID = try XCTUnwrap(Int32(try String(contentsOf: child, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertNotEqual(kill(childPID, 0), 0, "nothing of the gate keeps running on the worker")

        // A protected workload (found by its command line) is there: the gate doesn't start at all.
        let token = "bench_runner_\(UUID().uuidString.prefix(8))"
        let bench = tempRoot.appendingPathComponent("\(token).sh")
        try "#!/bin/sh\nsleep 120\n".write(to: bench, atomically: true, encoding: .utf8)
        let benchmark = Process()
        benchmark.executableURL = URL(fileURLWithPath: "/bin/sh")
        benchmark.arguments = [bench.path]
        try benchmark.run()
        defer { benchmark.terminate() }
        let ran = tempRoot.appendingPathComponent("gate-ran-beside-the-benchmark")
        let yielded = try XCTUnwrap(runWorkerScript(
            request(["/bin/sh", "-c", "touch '\(ran.path)'"], protected: [token]), home: home))
        XCTAssertEqual(yielded.state, "unavailable")
        XCTAssertTrue(yielded.reason?.hasPrefix("protected-workload:") == true, "\(yielded)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))
        XCTAssertTrue(benchmark.isRunning, "the benchmark is never signalled")
    }

    func testProtectedProcessCheckFindsADriverScriptByItsCommandLineAndNeverItself() throws {
        // A stand-in for a benchmark's driver: an interpreter whose script name holds the pattern.
        let marker = "gatebench\(UUID().uuidString.prefix(8).lowercased())"
        let driver = tempRoot.appendingPathComponent("\(marker)_driver.sh")
        try "#!/bin/sh\nsleep 30\n".write(to: driver, atomically: true, encoding: .utf8)
        func check(_ pattern: String) throws -> String {
            let script = GateRemoteExecutor.protectedCheck([pattern]) + "\nprotected\n"
            let res = try ProcessRunner.run("/bin/bash", ["-s"], input: Data(script.utf8), errorOutput: .merge, timeout: 20)
            return res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        XCTAssertEqual(try check(marker), "", "nothing runs yet, and the check doesn't find its own search")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [driver.path]
        try process.run()
        defer { process.terminate() }
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(try check(marker.uppercased()), "sh_\(marker)_driver.sh", "matched by command line, any case")
        process.terminate()
        process.waitUntilExit()
        XCTAssertEqual(try check(marker), "")
        XCTAssertEqual(GateRemoteExecutor.protectedCheck([]), "protected() { :; }")
    }

    func testLeasesAreReadFromTheSavedFileAndExpiredOnesIgnored() throws {
        let file = tempRoot.appendingPathComponent("resource-leases.json")
        let now = Date()
        let live = ResourceLease(id: UUID(), resource: "bench-lab", ownerLabel: "benchmark", ownerTabID: nil, ownerGoalID: nil,
                                 ownerMilestoneID: nil, ownerPID: nil, acquiredAt: now, expiresAt: now.addingTimeInterval(600), ttlSeconds: 600)
        var stale = live
        stale.expiresAt = now.addingTimeInterval(-5)
        struct Saved: Encodable { var schemaVersion = 1; var leases: [ResourceLease] }
        try JSONEncoder().encode(Saved(leases: [live, stale])).write(to: file)
        XCTAssertEqual(GateFleetDispatcher.persistedLeases(file: file, now: now).map(\.resource), ["bench-lab"])
        XCTAssertTrue(GateFleetDispatcher.persistedLeases(file: tempRoot.appendingPathComponent("missing.json")).isEmpty)
    }

    // MARK: - The merge's side

    func testDeferredMergeNoteSaysItRetriesAndIsNotAFailureHold() {
        let note = ChildTabMerge.deferredNote(label: "gates:ios-ui-smoothness-ship", detail: "mini stayed too busy for a timing gate")
        XCTAssertTrue(note.hasPrefix("Waiting: "), "the merge stays in line (`isWaiting`) and is tried again")
        XCTAssertTrue(note.contains("tries again on its own"))
        XCTAssertFalse(note.contains("failed"))
        XCTAssertEqual(TieredGateRunOptions.preMerge.snapshot && TieredGateRunOptions.preMerge.parallel && TieredGateRunOptions.preMerge.fleet, true)
        XCTAssertEqual(TieredGateRunOptions.live, TieredGateRunOptions(), "main-tab gates and `cantrip gates run` keep the live checkout by default")
    }
}
