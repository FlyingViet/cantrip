import Foundation

// MARK: - CLI (`cantrip gates plan|run|trust|compact`)

extension CantripCLI {
    static let gatesUsage = """
    Usage:
      cantrip gates plan [--tier inner|ship] [--base REF] [--dir PATH] [--no-cache] [--json]
      cantrip gates run --tier inner|ship [--base REF] [--dir PATH] [--no-cache] [--skip-specialists] [--verbose] [--json]
                        [--snapshot] [--parallel] [--fleet] [--only ID[,ID]] [--headroom-wait SECONDS]
          --snapshot   verify a frozen checkout of HEAD, so edits made meanwhile can't void a pass
          --parallel   overlap independent gates as .cantrip/gate-scheduling.json allows (implies --snapshot)
          --fleet      let gates with a fleet policy run on another machine with headroom (implies --snapshot)
      cantrip gates schedule [--tier inner|ship] [--base REF] [--dir PATH] [--json]
          Where each gate would run right now, and why (lanes, build slots, CPU headroom, fleet machines).
      cantrip gates trust [--dir PATH] [--ref origin/main] [--revoke] [--json]
          Approve .cantrip/gates.json for the repository and all its worktrees: the checked-out file, or
          with --ref the one committed there (no checkout is touched). Shows what changed since the
          version approved last. Versions approved before stay approved; --revoke takes all back.
          Only the owner can approve, in a terminal.
      cantrip gates compact [--runner auto|swift|vitest|jest|pytest|cargo|go] [--exit-code N] [--command CMD] [--json]
    """

    static func gates(_ arguments: [String]) throws -> Int32 {
        let first = arguments.first?.lowercased() ?? "plan"
        if first == "help" || first == "--help" || first == "-h" {
            print(gatesUsage)
            return 0
        }
        let rest = arguments.first == nil ? [] : Array(arguments.dropFirst())
        let json = rest.contains("--json")

        switch first {
        case "plan":
            var tier: VerificationTier = .inner
            var base: String?
            var dir = FileManager.default.currentDirectoryPath
            var useCache = true
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--tier":
                    idx += 1
                    guard idx < rest.count, let parsed = VerificationTier(rawValue: rest[idx].lowercased()) else {
                        throw Failure(message: "--tier must be inner or ship.", code: 2)
                    }
                    tier = parsed
                case "--base":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--base requires a git ref.", code: 2) }
                    base = rest[idx]
                case "--dir":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--dir requires a path.", code: 2) }
                    dir = rest[idx]
                case "--no-cache":
                    useCache = false
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(gatesUsage)", code: 2)
                }
                idx += 1
            }
            let engine = TieredGatesEngine()
            let plan = try engine.plan(in: dir, tier: tier, base: base, useCache: useCache)
            if json {
                printEncodedJSON(plan)
            } else {
                print("Cantrip gates plan (\(plan.tier.rawValue)) — \(plan.repoRoot)")
                print("  Base: \(plan.baseRef) · HEAD: \(plan.headSHA.prefix(8)) · Tree: \(plan.isCleanTree ? "clean" : "dirty") · Trust: \(plan.trusted ? "trusted" : "untrusted (run `cantrip gates trust`)")")
                print("  Changed files (\(plan.changedFiles.count)): \(plan.changedFiles.prefix(8).joined(separator: ", "))\(plan.changedFiles.count > 8 ? " …" : "")")
                for entry in plan.entries {
                    let tag = entry.cached ? "CACHE" : (entry.selected ? "RUN  " : "SKIP ")
                    print("  [\(tag)] \(entry.id) (\(entry.kind)) — \(entry.reason)")
                }
            }
            return 0

        case "run":
            var tier: VerificationTier = .inner
            var base: String?
            var dir = FileManager.default.currentDirectoryPath
            var useCache = true
            var includeSpecialists = true
            var verbose = false
            var options = TieredGateRunOptions.live
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--tier":
                    idx += 1
                    guard idx < rest.count, let parsed = VerificationTier(rawValue: rest[idx].lowercased()) else {
                        throw Failure(message: "--tier must be inner or ship.", code: 2)
                    }
                    tier = parsed
                case "--base":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--base requires a git ref.", code: 2) }
                    base = rest[idx]
                case "--dir":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--dir requires a path.", code: 2) }
                    dir = rest[idx]
                case "--no-cache":
                    useCache = false
                case "--skip-specialists":
                    includeSpecialists = false
                case "--verbose":
                    verbose = true
                case "--snapshot":
                    options.snapshot = true
                case "--parallel":
                    options.snapshot = true
                    options.parallel = true
                case "--fleet":
                    options.snapshot = true
                    options.fleet = true
                case "--only":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--only requires gate IDs.", code: 2) }
                    options.snapshot = true
                    options.only = Set(rest[idx].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
                case "--headroom-wait":
                    idx += 1
                    guard idx < rest.count, let seconds = Double(rest[idx]), seconds >= 0 else {
                        throw Failure(message: "--headroom-wait requires seconds.", code: 2)
                    }
                    options.headroomWait = seconds
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(gatesUsage)", code: 2)
                }
                idx += 1
            }
            let engine = TieredGatesEngine()
            if !json {
                // Scheduling decisions as they happen (machine, toolchain, waits), and in Cantrip.log.
                engine.logSink = { line in
                    FileHandle.standardError.write(Data("  · \(line)\n".utf8))
                    Log.write("gates: \(line)")
                }
            }
            // Stopped from the keyboard or by a kill: the Simulators its gates leased go back first.
            var stopSources: [DispatchSourceSignal] = []
            if options.snapshot || options.parallel || options.fleet {
                for stop in [SIGINT, SIGTERM] {
                    signal(stop, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: stop, queue: .global(qos: .userInitiated))
                    source.setEventHandler {
                        engine.releaseLiveSimulatorLeases()
                        exit(128 + stop)
                    }
                    source.resume()
                    stopSources.append(source)
                }
            }
            defer { stopSources.forEach { $0.cancel() } }
            let capturedDir = dir
            let capturedTier = tier
            let capturedBase = base
            let capturedUseCache = useCache
            let capturedSpecialists = includeSpecialists
            let capturedVerbose = verbose
            let capturedOptions = options
            let resolvedSandboxMode = Self.resolveGateSandboxModeForCLI(repoDir: capturedDir)
            let report = try runAsyncSync {
                try await engine.run(
                    in: capturedDir,
                    tier: capturedTier,
                    base: capturedBase,
                    useCache: capturedUseCache,
                    includeSpecialists: capturedSpecialists,
                    requireTrust: true,
                    verbose: capturedVerbose,
                    sandboxModeOverride: resolvedSandboxMode,
                    options: capturedOptions
                )
            }
            let deferred = report.deferredCount
            if json {
                printEncodedJSON(report)
            } else {
                let verdict = report.passed ? "PASS" : (report.failedCount == 0 && deferred > 0 ? "DEFERRED" : report.onlyTimedOut ? "TIMED OUT" : "FAIL")
                print("Cantrip gates (\(report.tier.rawValue)) — \(verdict) in \(report.durationMS)ms · ran=\(report.ranCount) cached=\(report.cachedCount) skipped=\(report.skippedCount) failed=\(report.failedCount)"
                    + (deferred > 0 ? " deferred=\(deferred)" : "")
                    + (report.snapshotPath.map { " · commit \(report.headSHA.prefix(10)) in \($0)" } ?? ""))
                for entry in report.entries {
                    let badge: String
                    switch entry.status {
                    case .passed: badge = "PASS "
                    case .failed: badge = entry.timedOut == true ? "TIME " : "FAIL "
                    case .cached: badge = "CACHE"
                    case .skipped: badge = "SKIP "
                    case .deferred: badge = "WAIT "
                    }
                    let place = entry.machine.map { " @\($0)\(entry.toolchain.map { " · \($0)" } ?? "")" } ?? ""
                    let time = entry.durationMS > 0 ? " · \(String(format: "%.1f", Double(entry.durationMS) / 1000))s" : ""
                    print("  [\(badge)] \(entry.id)\(place)\(time) — \(entry.summary)")
                    if let out = entry.output, !out.isEmpty {
                        print(out)
                    }
                }
            }
            // 75 (EX_TEMPFAIL): nothing failed, but a gate has to wait for room; run it again.
            return report.passed ? 0 : (report.failedCount == 0 && deferred > 0 ? 75 : 1)

        case "schedule":
            var tier: VerificationTier = .ship
            var base: String?
            var dir = FileManager.default.currentDirectoryPath
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--tier":
                    idx += 1
                    guard idx < rest.count, let parsed = VerificationTier(rawValue: rest[idx].lowercased()) else {
                        throw Failure(message: "--tier must be inner or ship.", code: 2)
                    }
                    tier = parsed
                case "--base":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--base requires a git ref.", code: 2) }
                    base = rest[idx]
                case "--dir":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--dir requires a path.", code: 2) }
                    dir = rest[idx]
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(gatesUsage)", code: 2)
                }
                idx += 1
            }
            let preview = try TieredGatesEngine().schedulePreview(in: dir, tier: tier, base: base)
            if json {
                printEncodedJSON(preview)
            } else {
                print("Cantrip gates schedule (\(tier.rawValue)) — \(preview.repoRoot) @ \(preview.headSHA.prefix(10))")
                print("  This Mac (\(preview.localMachine)): \(preview.headroom) · timing gates start at \(preview.timingLimit) or less")
                print("  Build slots: \(preview.buildSlots)")
                for gate in preview.gates {
                    print("  [\(gate.state)] \(gate.id) — lane \(gate.lane)\(gate.simulator ? " · own Simulator lease" : "") · \(gate.placement)")
                }
            }
            return 0

        case "trust":
            var dir = FileManager.default.currentDirectoryPath
            var ref: String?
            var revoke = false
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--dir", "--ref":
                    guard idx + 1 < rest.count else { throw Failure(message: "\(rest[idx]) requires a value.", code: 2) }
                    if rest[idx] == "--dir" { dir = rest[idx + 1] } else { ref = rest[idx + 1] }
                    idx += 1
                case "--revoke":
                    revoke = true
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(gatesUsage)", code: 2)
                }
                idx += 1
            }
            let engine = TieredGatesEngine()
            let root = try engine.resolveRepoRoot(from: dir)
            if revoke {
                try engine.trustStore.revoke(repoRoot: root)
                try ProtectedFileApproval.store.revoke(repo: ProtectedFileApproval.repository(root))
                if json {
                    printJSON(["repoRoot": root, "trusted": false])
                } else {
                    print("Took back every approved .cantrip/gates.json of \(root)")
                }
                return 0
            }
            if let refusal = GatesApproval.consoleRefusal() { throw Failure(message: refusal, code: 2) }
            let sha256: String
            if let ref {
                guard let commit = GatesApproval.commit(root, ref) else { throw Failure(message: "\(ref) isn't a commit in \(root).", code: 1) }
                guard let version = GatesApproval.committed(root, commit) else {
                    throw Failure(message: "\(ref) (\(commit.prefix(9))) has no readable .cantrip/gates.json.", code: 1)
                }
                sha256 = version.sha256
                if !json { print(GatesApproval.change(repo: root, commit: commit, store: engine.trustStore).text) }
            } else {
                sha256 = try engine.loadConfig(in: root).sha256
            }
            try engine.trustStore.trust(repoRoot: root, configSHA256: sha256)
            if json {
                printJSON(["repoRoot": root, "trusted": true, "sha256": sha256])
            } else {
                print("Approved \(ref.map { "\($0)'s " } ?? "")\(root)/.cantrip/gates.json (sha256: \(sha256.prefix(16))). Waiting merges continue within 2 minutes.")
            }
            return 0

        case "compact":
            var runner: TestRunnerKind = .auto
            var exitCode: Int32 = 0
            var command: String?
            var idx = 0
            while idx < rest.count {
                switch rest[idx] {
                case "--runner":
                    idx += 1
                    guard idx < rest.count, let parsed = TestRunnerKind(rawValue: rest[idx].lowercased()) else {
                        throw Failure(message: "--runner must be auto, swift, vitest, jest, pytest, cargo, go, or generic.", code: 2)
                    }
                    runner = parsed
                case "--exit-code":
                    idx += 1
                    guard idx < rest.count, let code = Int32(rest[idx]) else {
                        throw Failure(message: "--exit-code must be an integer.", code: 2)
                    }
                    exitCode = code
                case "--command":
                    idx += 1
                    guard idx < rest.count else { throw Failure(message: "--command requires text.", code: 2) }
                    command = rest[idx]
                case "--json":
                    break
                default:
                    throw Failure(message: "Unknown option \(rest[idx]).\n\(gatesUsage)", code: 2)
                }
                idx += 1
            }
            let raw = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            let result = TestOutputCompactor.compact(
                output: raw,
                command: command,
                exitCode: exitCode,
                runnerHint: runner,
                saveRawLog: true
            )
            if json {
                printEncodedJSON(result)
            } else {
                print(result.compactedText)
            }
            return exitCode == 0 ? 0 : 1

        default:
            throw Failure(message: "Unknown gates action \(first).\n\(gatesUsage)", code: 2)
        }
    }

    /// Resolves authoritative sandbox mode for `cantrip gates run` by querying the live Cantrip host
    /// over authenticated Unix-socket IPC (which identifies the calling tab from kernel `peerPID`).
    /// Fails closed to `.workspaceWriteOffline` when running inside a tab (`CANTRIP_TAB_ID` set) and
    /// host IPC is unreachable; standalone terminal callers fall back to project-level policy resolution.
    static func resolveGateSandboxModeForCLI(
        repoDir: String,
        requestOverride: (([String: Any]) throws -> [String: Any])? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> WorkspaceSandboxMode {
        let sender = requestOverride ?? { try request($0) }
        if let reply = try? sender(["command": "sandbox", "action": "effective-mode", "path": repoDir]),
           let rawMode = reply["mode"] as? String,
           let parsed = WorkspaceSandboxMode(rawValue: rawMode) {
            return parsed
        }
        // Fail closed if this CLI process appears to be running inside a Cantrip tab and could not
        // verify its tab-specific sandbox state with the host.
        if let rawTab = environment["CANTRIP_TAB_ID"], !rawTab.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .workspaceWriteOffline
        }
        return TieredGatesEngine().effectiveSandboxMode(for: repoDir)
    }

    private static func printEncodedJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) {
            print(text)
        }
    }

    private static func runAsyncSync<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
        let sem = DispatchSemaphore(value: 0)
        let box = AsyncResultBox<T>()
        Task.detached {
            do { box.result = .success(try await work()) }
            catch { box.result = .failure(error) }
            sem.signal()
        }
        sem.wait()
        return try box.result!.get()
    }
}

private final class AsyncResultBox<V>: @unchecked Sendable {
    var result: Result<V, Error>?
}
