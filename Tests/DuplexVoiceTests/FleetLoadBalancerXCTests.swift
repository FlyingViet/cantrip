import Foundation
import XCTest
@testable import Cantrip

final class FleetLoadBalancerXCTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-fleet-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    private func writeConfig(_ workers: [FleetWorkerConfig], ttl: Double = 15) throws -> URL {
        let url = tempDir.appendingPathComponent("workers.json")
        let cfg = FleetConfigFile(version: 1, probeTTLSeconds: ttl, workers: workers)
        let data = try JSONEncoder().encode(cfg)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeCoordinator(
        workers: [FleetWorkerConfig],
        ttl: Double = 15,
        now: @escaping @Sendable () -> Date = Date.init,
        probe: @escaping FleetProbeRunner.ProbeClosure
    ) throws -> FleetCoordinator {
        let cfgURL = try writeConfig(workers, ttl: ttl)
        return FleetCoordinator(
            configURL: cfgURL,
            slots: FleetSlotStore(directory: tempDir.appendingPathComponent("slots", isDirectory: true)),
            backoff: FleetBackoffStore(url: tempDir.appendingPathComponent("backoff.json")),
            cache: FleetTelemetryCache(url: tempDir.appendingPathComponent("cache.json")),
            probeFn: probe,
            clock: now
        )
    }

    private func sampleWorkers() -> [FleetWorkerConfig] {
        [
            FleetWorkerConfig(
                id: "node-local", label: "Local Mac", transport: .local, sshTarget: nil,
                os: .macos, arch: "arm64", maxSlots: 2,
                capabilities: ["xcode", "swift-macos", "swift-ios", "llvm-arm64", "metal-shaders", "node", "python", "repack", "simulator", "signing", "notarization", "testflight"],
                neverInterruptProcesses: nil, diskPaths: ["~"], minFreeRAMGB: 2, minFreeDiskGB: 10, enabled: true
            ),
            FleetWorkerConfig(
                id: "node-big-mac", label: "Workstation Mac", transport: .ssh, sshTarget: "workstation-a",
                os: .macos, arch: "arm64", maxSlots: 4,
                capabilities: ["xcode", "swift-macos", "swift-ios", "llvm-arm64", "metal-shaders", "node", "python", "repack", "gpu-metal"],
                neverInterruptProcesses: nil, diskPaths: ["~"], minFreeRAMGB: 4, minFreeDiskGB: 20, enabled: true
            ),
            FleetWorkerConfig(
                id: "node-laptop", label: "Laptop Mac", transport: .ssh, sshTarget: "laptop-b",
                os: .macos, arch: "arm64", maxSlots: 2,
                capabilities: ["swift-macos", "llvm-arm64", "node", "python", "repack"],
                neverInterruptProcesses: ["game_runtime"], diskPaths: ["~"], minFreeRAMGB: 2, minFreeDiskGB: 10, enabled: true
            ),
            FleetWorkerConfig(
                id: "node-win-x64", label: "Windows Build Box", transport: .ssh, sshTarget: "buildbox-c",
                os: .windows, arch: "x64", maxSlots: 4,
                capabilities: ["llvm-arm64", "metal-shaders", "swift-ios-cross", "cpp-macos-cross", "node", "python", "repack", "gpu-cuda", "signing", "simulator"],
                neverInterruptProcesses: nil, diskPaths: ["C", "D"], minFreeRAMGB: 4, minFreeDiskGB: 20, enabled: true
            ),
        ]
    }

    // MARK: - 1. Headroom Scoring Dynamically Adapts to Live Free Resources

    func testDynamicHeadroomRankingPrefersFreeResourcesOverStaticOrder() throws {
        let workers = sampleWorkers()

        // Scenario A: Big workstation is idle (34 GB free, 18c 90% idle) -> wins over local & laptop & Windows.
        let coordA = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-local":
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 4, freeDiskGB: 30, cpuBusyRatio: 0.70, memoryPressure: 1))
            case "node-big-mac":
                return .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 48, freeRAMGB: 34, freeDiskGB: 400, cpuBusyRatio: 0.10, memoryPressure: 1))
            case "node-laptop":
                return .success(FleetWorkerTelemetry(cores: 12, totalRAMGB: 16, freeRAMGB: 8, freeDiskGB: 150, cpuBusyRatio: 0.25, memoryPressure: 1))
            case "node-win-x64":
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 20, freeDiskGB: 1200, cpuBusyRatio: 0.10))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "unknown"))
            }
        }
        let bestA = try XCTUnwrap(coordA.pick(.init(capabilities: ["llvm-arm64"])))
        XCTAssertEqual(bestA.config.id, "node-big-mac")

        // Scenario B: Big workstation is now loaded (5 GB free, 95% CPU busy) while Windows node is idle (24 GB free, 24t 95% idle) -> Windows dynamically wins!
        let coordB = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-local":
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 5, freeDiskGB: 30, cpuBusyRatio: 0.60, memoryPressure: 1))
            case "node-big-mac":
                return .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 48, freeRAMGB: 5, freeDiskGB: 400, cpuBusyRatio: 0.95, memoryPressure: 2))
            case "node-laptop":
                return .success(FleetWorkerTelemetry(cores: 12, totalRAMGB: 16, freeRAMGB: 6, freeDiskGB: 150, cpuBusyRatio: 0.50, memoryPressure: 1))
            case "node-win-x64":
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 24, freeDiskGB: 1200, cpuBusyRatio: 0.05))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "unknown"))
            }
        }
        let bestB = try XCTUnwrap(coordB.pick(.init(capabilities: ["llvm-arm64"], forceRefresh: true)))
        XCTAssertEqual(bestB.config.id, "node-win-x64", "Idle Windows node must dynamically outrank saturated Mac workstation")
    }

    // MARK: - 2. Strictly macOS-Only Capabilities (Signing, Notarization, Simulator, TestFlight, Xcode)

    func testMacOSOnlyCapabilitiesNeverRouteToWindowsEvenIfMisconfigured() throws {
        let workers = sampleWorkers()
        let win = try XCTUnwrap(workers.first { $0.id == "node-win-x64" })
        // Even though the fixture deliberately included "signing" and "simulator" in win.capabilities, policy strips them!
        let effective = FleetCapabilityPolicy.effectiveCapabilities(for: win)
        XCTAssertFalse(effective.contains("signing"))
        XCTAssertFalse(effective.contains("simulator"))
        XCTAssertFalse(effective.contains("notarization"))
        XCTAssertFalse(effective.contains("testflight"))
        XCTAssertFalse(effective.contains("xcode"))
        XCTAssertTrue(effective.contains("llvm-arm64"))
        XCTAssertTrue(effective.contains("metal-shaders"))
        XCTAssertTrue(effective.contains("swift-ios-cross"))

        let coord = try makeCoordinator(workers: workers) { worker in
            if worker.id == "node-win-x64" {
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 28, freeDiskGB: 1200, cpuBusyRatio: 0.02))
            }
            if worker.id == "node-local" {
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 6, freeDiskGB: 40, cpuBusyRatio: 0.30, memoryPressure: 1))
            }
            return .failure(FleetProbeRunner.ProbeError(message: "offline"))
        }
        let pickedSim = try XCTUnwrap(coord.pick(.init(capabilities: ["simulator"])))
        XCTAssertEqual(pickedSim.config.id, "node-local")
        let pickedSign = try XCTUnwrap(coord.pick(.init(capabilities: ["signing"])))
        XCTAssertEqual(pickedSign.config.id, "node-local")
    }

    // MARK: - 3. Protected Workload Guard (`neverInterruptProcesses`)

    func testNeverInterruptProcessesMarksWorkerBusyProtectedAndSkipsSelection() throws {
        let workers = sampleWorkers()
        let coord = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-laptop":
                return .success(FleetWorkerTelemetry(
                    cores: 12, totalRAMGB: 16, freeRAMGB: 12, freeDiskGB: 200,
                    cpuBusyRatio: 0.15, memoryPressure: 1, protectedProcess: "game_runtime"
                ))
            case "node-local":
                return .success(FleetWorkerTelemetry(
                    cores: 10, totalRAMGB: 16, freeRAMGB: 6, freeDiskGB: 40,
                    cpuBusyRatio: 0.40, memoryPressure: 1
                ))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "asleep"))
            }
        }
        let snap = coord.status(forceRefresh: true)
        let laptop = try XCTUnwrap(snap.workers.first { $0.id == "node-laptop" })
        XCTAssertEqual(laptop.state, .busyProtected)
        XCTAssertEqual(laptop.protectedProcess, "game_runtime")
        XCTAssertEqual(laptop.headroomScore, 0)

        let picked = try XCTUnwrap(coord.pick(.init(capabilities: ["swift-macos"])))
        XCTAssertEqual(picked.config.id, "node-local", "Protected worker must NEVER be selected while protected process is running")
    }

    // MARK: - 4. Pre-dispatch failback and ambiguous outcomes

    func testRunFailsBackOnlyBeforeDispatchAndNotOnNormalCommandError() throws {
        let workers = sampleWorkers()
        let coord = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-big-mac":
                return .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 48, freeRAMGB: 36, freeDiskGB: 500, cpuBusyRatio: 0.05, memoryPressure: 1))
            case "node-win-x64":
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 22, freeDiskGB: 1200, cpuBusyRatio: 0.10))
            case "node-local":
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 6, freeDiskGB: 50, cpuBusyRatio: 0.30, memoryPressure: 1))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "sleeping"))
            }
        }

        // Neither remote worker received the job.
        let result = FleetRunEngine.run(
            FleetRunEngine.Request(
                capabilities: ["llvm-arm64"],
                command: "echo compiled",
                windowsCommand: "Write-Output compiled",
                maxRetries: 4
            ),
            coordinator: coord
        ) { worker, cmd, _, _ in
            switch worker.id {
            case "node-big-mac":
                return FleetCommandOutput(exitCode: 69, stdout: "", stderr: "offline", transportError: "preflight failed", notDispatched: true)
            case "node-win-x64":
                XCTAssertEqual(cmd, "Write-Output compiled", "Windows worker must receive --windows-cmd when specified")
                return FleetCommandOutput(exitCode: 255, stdout: "", stderr: "spawn failed", transportError: "spawn failed", notDispatched: true)
            case "node-local":
                return FleetCommandOutput(exitCode: 0, stdout: "compiled\n", stderr: "", transportError: nil)
            default:
                return FleetCommandOutput(exitCode: 1, stdout: "", stderr: "unexpected", transportError: nil)
            }
        }

        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.workerID, "node-local")
        XCTAssertEqual(result.attempts.map(\.workerID), ["node-big-mac", "node-win-x64", "node-local"])
        XCTAssertNotNil(coord.backoff.activeEntry(for: "node-big-mac"), "Dropped worker must enter exponential backoff")
        XCTAssertNotNil(coord.backoff.activeEntry(for: "node-win-x64"), "Dropped worker must enter exponential backoff")
        XCTAssertNil(coord.backoff.activeEntry(for: "node-local"))

        // Non-transport command error (exit 1 compiler error) must NOT mark healthy worker offline or loop retries.
        let compileErr = FleetRunEngine.run(
            FleetRunEngine.Request(capabilities: ["llvm-arm64"], command: "clang bad.c", maxRetries: 3),
            coordinator: coord
        ) { worker, _, _, _ in
            XCTAssertEqual(worker.id, "node-local")
            return FleetCommandOutput(exitCode: 1, stdout: "", stderr: "bad.c:1: error: syntax error", transportError: nil)
        }
        XCTAssertFalse(compileErr.succeeded)
        XCTAssertEqual(compileErr.exitCode, 1)
        XCTAssertEqual(compileErr.attempts.count, 1)
        XCTAssertNil(coord.backoff.activeEntry(for: "node-local"))
    }

    func testAmbiguousOutcomesNeverDispatchTwiceOrRequeueShard() throws {
        let workers = sampleWorkers()
        func coordinator() throws -> FleetCoordinator {
            try makeCoordinator(workers: workers) { worker in
                .success(.init(cores: 8, totalRAMGB: 48, freeRAMGB: worker.id == "node-big-mac" ? 44 : 8,
                               freeDiskGB: 500, cpuBusyRatio: 0.1))
            }
        }
        let coord = try coordinator()
        let result = FleetRunEngine.run(.init(capabilities: ["llvm-arm64"], command: "publish"), coordinator: coord) { _, _, _, _ in
            .init(exitCode: 255, stdout: "published", stderr: "Connection reset by peer", transportError: nil)
        }
        XCTAssertEqual(result.attempts.count, 1)
        XCTAssertEqual(result.stdout, "published")
        XCTAssertFalse(result.succeeded)
        XCTAssertTrue(result.stderr.contains("not replayed"))
        coord.backoff.clear(workerID: "node-big-mac")
        let timed = FleetRunEngine.run(.init(capabilities: ["llvm-arm64"], command: "publish"), coordinator: coord) { _, _, _, _ in
            .init(exitCode: 124, stdout: "", stderr: "timeout", transportError: "timeout")
        }
        XCTAssertEqual(timed.attempts.count, 1)
        coord.backoff.clear(workerID: "node-big-mac")
        let summary = FleetFanoutEngine.fanout(.init(capabilities: ["llvm-arm64"], shards: ["one"],
            workerCommand: "publish {shard}", excludeIDs: ["node-local"]), coordinator: coord) { _, _, _, _ in
            .init(exitCode: 255, stdout: "committed", stderr: "Broken pipe", transportError: nil)
        }
        XCTAssertEqual(summary.failedShards, 1)
        XCTAssertEqual(summary.results.first?.attempts, 1)
        XCTAssertEqual(summary.results.first?.stdout, "committed")
        XCTAssertTrue(summary.results.first?.stderr.contains("not replayed") == true)
        XCTAssertNil(FleetTransportClassifier.transportFailureReason(worker: workers[1], exitCode: 0, stderr: "broken pipe"))
    }

    // MARK: - 5. Mid-Fanout Node Drop + Automatic Unstarted Shard Re-Queuing

    func testFanoutDistributesAcrossOnlineWorkersAndRequeuesUnfinishedShardsWhenANodeDropsMidBatch() throws {
        let workers = sampleWorkers()
        let coord = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-big-mac":
                return .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 48, freeRAMGB: 32, freeDiskGB: 500, cpuBusyRatio: 0.10, memoryPressure: 1))
            case "node-win-x64":
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 24, freeDiskGB: 1200, cpuBusyRatio: 0.10))
            case "node-local":
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 8, freeDiskGB: 60, cpuBusyRatio: 0.20, memoryPressure: 1))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "offline"))
            }
        }

        let shards = (0..<10).map { "slab-\($0).bc" }
        let dropLock = NSLock()
        var bigMacCompleted = 0

        let summary = FleetFanoutEngine.fanout(
            FleetFanoutEngine.Request(
                capabilities: ["llvm-arm64"],
                shards: shards,
                workerCommand: "compile {shard}",
                windowsWorkerCommand: "compile.exe {shard}"
            ),
            coordinator: coord
        ) { worker, cmd, env, _ in
            if worker.id == "node-big-mac" {
                let count: Int = dropLock.withLock {
                    bigMacCompleted += 1
                    return bigMacCompleted
                }
                if count >= 2 {
                    return FleetCommandOutput(exitCode: 69, stdout: "", stderr: "offline",
                                              transportError: "preflight failed", notDispatched: true)
                }
            }
            return FleetCommandOutput(exitCode: 0, stdout: "ok \(env["CANTRIP_SHARD"] ?? "") via \(cmd)", stderr: "", transportError: nil)
        }

        XCTAssertTrue(summary.succeeded, "Every shard must finish cleanly via surviving workers after node drop")
        XCTAssertEqual(summary.completedShards, 10)
        XCTAssertEqual(summary.failedShards, 0)
        XCTAssertTrue(summary.droppedWorkers.contains("node-big-mac"), "Dropped node must be recorded")
        XCTAssertNotNil(coord.backoff.activeEntry(for: "node-big-mac"), "Dropped node must enter backoff")
        XCTAssertGreaterThanOrEqual(summary.workersUsed.count, 2, "Work must spread across multiple workers")
        // Verify zero duplicate or missing shards.
        XCTAssertEqual(summary.results.map(\.shard), shards)
        XCTAssertTrue(summary.results.allSatisfy { $0.exitCode == 0 })
    }

    // MARK: - 6. SSH Target Safety & BuildQueue / HardwareLeaseGate Offload Integration

    func testSSHTargetSafetyAndBuildQueueOffloadPolicy() throws {
        let badFlagTarget = FleetWorkerConfig(
            id: "bad", label: nil, transport: .ssh, sshTarget: "-oProxyCommand=id",
            os: .macos, arch: "arm64", maxSlots: 1, capabilities: ["llvm-arm64"],
            neverInterruptProcesses: nil, diskPaths: nil, minFreeRAMGB: nil, minFreeDiskGB: nil, enabled: true
        )
        XCTAssertFalse(badFlagTarget.hasSafeSSHTarget, "Leading '-' SSH flag injection must be rejected")

        let workers = sampleWorkers()
        let coord = try makeCoordinator(workers: workers) { worker in
            switch worker.id {
            case "node-big-mac":
                return .success(FleetWorkerTelemetry(cores: 18, totalRAMGB: 48, freeRAMGB: 32, freeDiskGB: 500, cpuBusyRatio: 0.10, memoryPressure: 1))
            case "node-local":
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 3, freeDiskGB: 25, cpuBusyRatio: 0.85, memoryPressure: 2))
            default:
                return .failure(FleetProbeRunner.ProbeError(message: "offline"))
            }
        }

        // When local Mac is completely idle and gate admits, offload stays nil (runs locally).
        let idleResources = BuildQueue.Resources(load: 1.0, cores: 10, memoryPressure: 1)
        let normalMem = SimulatorPool.Memory(pressureLevel: 1, availableBytes: 10 * 1_073_741_824)
        XCTAssertNil(BuildQueue.fleetOffloadCandidate(
            forTool: "swift", resources: idleResources, localSlotsFull: false,
            coordinator: coord, leaseGate: nil, memory: normalMem
        ))

        // When local hits memory pressure or HardwareLeaseGate blocks RAM, recommends online remote worker!
        let stressedResources = BuildQueue.Resources(load: 18.0, cores: 10, memoryPressure: 2)
        let strictGate = HardwareLeaseGate(resource: "build-slot", minFreeRAMGB: 6.0)
        let lowMem = SimulatorPool.Memory(pressureLevel: 2, availableBytes: 2 * 1_073_741_824)
        let offload = BuildQueue.fleetOffloadCandidate(
            forTool: "xcodebuild", resources: stressedResources, localSlotsFull: false,
            coordinator: coord, leaseGate: strictGate, memory: lowMem
        )
        XCTAssertEqual(offload?.id, "node-big-mac", "Must offload to highest-headroom online macOS worker under local memory/gate pressure")
    }

    // MARK: - 7. Security Hardening Regression Tests

    func testEmptyCapRejectedAndMacOSOnlyCommandsCannotBypassToWindows() throws {
        let workers = sampleWorkers()
        let coord = try makeCoordinator(workers: workers) { worker in
            if worker.id == "node-win-x64" {
                return .success(FleetWorkerTelemetry(cores: 24, totalRAMGB: 32, freeRAMGB: 28, freeDiskGB: 1200, cpuBusyRatio: 0.02))
            }
            if worker.id == "node-local" {
                return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 6, freeDiskGB: 40, cpuBusyRatio: 0.40, memoryPressure: 1))
            }
            return .failure(FleetProbeRunner.ProbeError(message: "offline"))
        }

        // Empty capabilities MUST fail closed everywhere (pick, run, fanout).
        XCTAssertNil(coord.pick(.init(capabilities: [])))
        let emptyRun = FleetRunEngine.run(.init(capabilities: [], command: "echo hi"), coordinator: coord)
        XCTAssertFalse(emptyRun.succeeded)
        XCTAssertEqual(emptyRun.exitCode, 64)

        // Even with generic `--cap python`, quote-spliced `"xcode"build`, or backslash-newline `xco\\\ndebuild`, restricted macOS commands MUST route ONLY to macOS!
        XCTAssertTrue(FleetCapabilityPolicy.inferredMacOSOnlyCapabilities(forCommand: #" "xcode"build -version "#).contains("xcode"))
        XCTAssertTrue(FleetCapabilityPolicy.inferredMacOSOnlyCapabilities(forCommand: "xco\\\ndebuild -version").contains("xcode"))
        XCTAssertTrue(FleetCapabilityPolicy.inferredMacOSOnlyCapabilities(forCommand: #" code\sign --verify App.app "#).contains("signing"))
        let signRun = FleetRunEngine.run(
            .init(capabilities: ["python"], command: "codesign --verify App.app"),
            coordinator: coord
        ) { worker, _, _, _ in
            XCTAssertEqual(worker.os, .macos, "Restricted macOS signing command must NEVER route to Windows")
            return FleetCommandOutput(exitCode: 0, stdout: "ok", stderr: "", transportError: nil)
        }
        XCTAssertTrue(signRun.succeeded)
        XCTAssertEqual(signRun.workerID, "node-local")
    }

    func testFanoutShardSubstitutionPreventsShellInjectionAndRejectsRawShard() throws {
        let evil = "safe; printf INJECTED"
        let posixCmd = FleetFanoutEngine.substitutePlaceholders(template: "printf '%s' {shard}", shard: evil, index: 0, os: .macos)
        XCTAssertEqual(posixCmd, "printf '%s' 'safe; printf INJECTED'")

        // Actually execute via /bin/sh to prove `; printf INJECTED` stays literal data and never runs!
        let local = sampleWorkers()[0]
        let out = FleetRunEngine.defaultExecute(worker: local, command: posixCmd, environment: [:], timeoutSeconds: 5)
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertEqual(out.stdout, evil)

        // CLI rejects `{raw_shard}` explicitly.
        let coord = try makeCoordinator(workers: [local]) { _ in
            .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 8, freeDiskGB: 50, cpuBusyRatio: 0.2))
        }
        XCTAssertThrowsError(try FleetCLI.main(
            ["fanout", "--cap", "python", "--shards", "[\"a\"]", "--worker-cmd", "echo {raw_shard}"],
            coordinator: coord
        ))
    }

    func testExecutionTimeoutAndBoundedOutputAndNonBlockingBackgroundSnapshotAndPrivateFileModes() throws {
        let workers = sampleWorkers()
        let probeCounter = NSLock()
        var probeCalls = 0
        let coord = try makeCoordinator(workers: workers) { _ in
            probeCounter.withLock { probeCalls += 1 }
            return .success(FleetWorkerTelemetry(cores: 10, totalRAMGB: 16, freeRAMGB: 8, freeDiskGB: 50, cpuBusyRatio: 0.2))
        }

        // cachedBackgroundSnapshot MUST be strictly cache-only (zero synchronous probes!).
        let bg = coord.cachedBackgroundSnapshot()
        XCTAssertNotNil(bg)
        XCTAssertEqual(probeCounter.withLock { probeCalls }, 0, "cachedBackgroundSnapshot must never spawn synchronous probes")

        // Backoff and cache files must be mode 0600.
        coord.markTransportFailure(workerID: "node-win-x64", reason: "timeout")
        let attrs = try FileManager.default.attributesOfItem(atPath: coord.backoff.url.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "Fleet state files must be mode 0600")

        // Execution timeout kills the entire dedicated process group — including a SIGTERM-ignoring descendant holding stdout open!
        let local = workers[0]
        let childPIDFile = tempDir.appendingPathComponent("descendant.pid")
        let timedOut = FleetRunEngine.defaultExecute(
            worker: local,
            command: "/bin/sh -c 'trap \"\" TERM; sleep 30' & echo $! > \(FleetRunEngine.posixSingleQuote(childPIDFile.path)); wait",
            environment: [:],
            timeoutSeconds: 1.0
        )
        XCTAssertEqual(timedOut.exitCode, 124)
        if let pidStr = try? String(contentsOf: childPIDFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let descendantPID = Int32(pidStr), descendantPID > 0 {
            // Brief grace for kernel reap after SIGKILL.
            usleep(50_000)
            XCTAssertNotEqual(kill(descendantPID, 0), 0, "SIGTERM-ignoring descendant must be killed by process-group SIGKILL escalation")
        }

        // Non-blocking HTTP background snapshot MUST return immediately even when another process/fd holds LOCK_EX on cache.lock!
        let cacheLockPath = coord.cache.url.appendingPathExtension("lock").path
        let heldFD = open(cacheLockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(heldFD, 0)
        XCTAssertEqual(flock(heldFD, LOCK_EX), 0)
        defer { flock(heldFD, LOCK_UN); close(heldFD) }
        let start = Date()
        let contendedSnap = coord.cachedBackgroundSnapshot()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNotNil(contendedSnap)
        XCTAssertLessThan(elapsed, 0.2, "cachedBackgroundSnapshot must never block on LOCK_EX contention")

        // Bounded pipe reader caps memory cleanly.
        let pipe = Pipe()
        let payload = Data(repeating: 0x41, count: 256)
        pipe.fileHandleForWriting.write(payload)
        pipe.fileHandleForWriting.closeFile()
        let bounded = FleetRunEngine.readBoundedPipe(pipe.fileHandleForReading, maxBytes: 64)
        XCTAssertEqual(bounded.data.count, 64)
        XCTAssertTrue(bounded.truncated)
    }

    // MARK: - 8. Agent Guidance & BuildQueue Waiting Offload Surfacing

    func testAgentGuidanceIsOmittedOnSingleMacAndPresentWhenMultiWorkerFleetConfigured() throws {
        let missingURL = tempDir.appendingPathComponent("does-not-exist.json")
        XCTAssertNil(FleetCoordinator.agentGuidance(command: "cantrip", configURL: missingURL),
                     "Single-Mac installs without workers.json must incur zero prompt tokens")

        let singleURL = try writeConfig([sampleWorkers()[0]])
        XCTAssertNil(FleetCoordinator.agentGuidance(command: "cantrip", configURL: singleURL),
                     "Single-worker fleet must omit multi-device guidance")

        let multiURL = try writeConfig(sampleWorkers())
        let guidance = try XCTUnwrap(FleetCoordinator.agentGuidance(command: "cantrip", configURL: multiURL))
        XCTAssertTrue(guidance.contains("cantrip fleet pick --cap"))
        XCTAssertTrue(guidance.contains("cantrip fleet run --cap"))
        XCTAssertTrue(guidance.contains("cantrip fleet fanout --cap"))
        XCTAssertTrue(guidance.contains("busy-protected"))

        let remoteSnap = FleetWorkerSnapshot(
            id: "node-big-mac", label: "Workstation Mac", transport: .ssh, os: .macos, arch: "arm64",
            state: .online, capabilities: ["xcode", "swift-macos"], maxSlots: 4, activeSlots: 0,
            cores: 18, totalRAMGB: 48, freeRAMGB: 34.5, freeDiskGB: 400, cpuIdlePct: 88, headroomScore: 91,
            protectedProcess: nil, backoffUntil: nil, note: nil, probedAt: Date().timeIntervalSince1970
        )
        let line = BuildQueue.waitingLine(
            running: [], ahead: 0, limit: 1, reason: "macOS reports memory pressure",
            offloadCandidate: remoteSnap, capability: "xcode"
        )
        XCTAssertTrue(line.contains("fleet offload available: node-big-mac"))
        XCTAssertTrue(line.contains("cantrip fleet run --cap xcode"))
    }
}
