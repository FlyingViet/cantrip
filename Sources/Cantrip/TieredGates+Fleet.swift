import CryptoKit
import Darwin
import Foundation

// MARK: - Toolchains

/// The tools a gate's result depends on, on this Mac or a fleet worker. A pass on another machine
/// counts here only when the one its gate names (`GateFleetPolicy.Toolchain`) is equivalent.
struct GateToolchain: Codable, Equatable, Sendable {
    struct Xcode: Codable, Equatable, Sendable {
        /// `…/Xcode.app/Contents/Developer`
        var developerDirectory: String
        /// "27A9275": the build decides the SDKs and compiler, the marketing version doesn't.
        var build: String
        var version: String

        var summary: String { "Xcode \(version) (\(build))" }
    }

    /// Here: the selected Xcode. On a worker: every installed one, any of which a gate may use.
    var xcodes: [Xcode] = []
    /// "v26.12.0"
    var node: String?
    /// "3.14.8"
    var python: String?

    static func numbers(_ version: String?) -> [Int] {
        (version ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    func describe(_ kind: GateFleetPolicy.Toolchain) -> String {
        switch kind {
        case .xcode: xcodes.first?.summary ?? "no Xcode"
        case .node: node.map { "node \($0)" } ?? "no node"
        case .python: python.map { "python \($0)" } ?? "no python"
        }
    }

    struct Match: Equatable, Sendable {
        /// What the gate uses there, with what this Mac has: "node v26.13.0 (here v26.12.0)".
        var description: String
        /// `DEVELOPER_DIR` for the gate there, when it needs a particular Xcode.
        var developerDirectory: String?
    }

    /// The worker's equivalent of this Mac's `kind` toolchain, or why it has none.
    func equivalent(_ kind: GateFleetPolicy.Toolchain, on worker: GateToolchain) -> Result<Match, GateFleetDispatcher.Skip> {
        switch kind {
        case .xcode:
            guard let mine = xcodes.first else { return .failure(.init("this Mac has no Xcode selected")) }
            guard let theirs = worker.xcodes.first(where: { $0.build == mine.build }) else {
                let have = worker.xcodes.map(\.summary).joined(separator: ", ")
                return .failure(.init("its Xcode differs (\(have.isEmpty ? "none" : have); this Mac uses \(mine.summary)), "
                    + "so a pass there wouldn't count for this SDK"))
            }
            return .success(Match(description: theirs.summary, developerDirectory: theirs.developerDirectory))
        case .node:
            guard let mine = node, let major = Self.numbers(mine).first else { return .failure(.init("this Mac has no node")) }
            guard let theirs = worker.node, Self.numbers(theirs).first == major else {
                return .failure(.init("its node differs (\(worker.node ?? "none"); this Mac uses \(mine))"))
            }
            return .success(Match(description: "node \(theirs) (here \(mine))", developerDirectory: nil))
        case .python:
            let mineNumbers = Array(Self.numbers(python).prefix(2))
            guard let mine = python, mineNumbers.count == 2 else { return .failure(.init("this Mac has no python3")) }
            guard let theirs = worker.python, Array(Self.numbers(theirs).prefix(2)) == mineNumbers else {
                return .failure(.init("its python differs (\(worker.python ?? "none"); this Mac uses \(mine))"))
            }
            return .success(Match(description: "python \(theirs) (here \(mine))", developerDirectory: nil))
        }
    }

    static func local(environment: GateFleetEnvironment) -> GateToolchain { environment.localToolchain() }

    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cached: (at: Date, value: GateToolchain)?

    /// This Mac's toolchain as gates see it (their `PATH`, the selected Xcode), read at most every 5 minutes.
    static func detectLocal() -> GateToolchain {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached, Date().timeIntervalSince(cached.at) < 300 { return cached.value }
        let environment = TieredGatesEngine.commandGateEnvironment(tier: .ship, gateID: "toolchain", sandboxActive: false)
        func firstLine(_ arguments: [String]) -> String? {
            guard let res = try? ProcessRunner.run("/usr/bin/env", arguments, environment: environment,
                                                   errorOutput: .merge, timeout: 10, outputLimit: 4_096),
                  res.succeeded else { return nil }
            return res.text.split(separator: "\n").first.map(String.init)
        }
        var toolchain = GateToolchain()
        if let xcode = selectedXcode() ?? firstLine(["xcode-select", "-p"]).flatMap(xcode(developerDirectory:)) {
            toolchain.xcodes = [xcode]
        }
        toolchain.node = firstLine(["node", "--version"])
        toolchain.python = firstLine(["python3", "--version"]).map { $0.replacingOccurrences(of: "Python ", with: "") }
        cached = (Date(), toolchain)
        return toolchain
    }

    /// The Xcode gates on this Mac build with: `DEVELOPER_DIR` when set, else `xcode-select`'s choice.
    static func selectedXcode() -> Xcode? {
        if let chosen = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !chosen.isEmpty {
            return xcode(developerDirectory: chosen)
        }
        guard let linked = try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link") else { return nil }
        return xcode(developerDirectory: linked)
    }

    static func xcode(developerDirectory: String) -> Xcode? {
        let plist = URL(fileURLWithPath: developerDirectory).deletingLastPathComponent().appendingPathComponent("version.plist")
        guard let data = try? Data(contentsOf: plist),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let build = values["ProductBuildVersion"] as? String, !build.isEmpty else { return nil }
        return Xcode(developerDirectory: developerDirectory, build: build,
                     version: values["CFBundleShortVersionString"] as? String ?? "")
    }
}

// MARK: - Workers

/// What one round trip to a worker found, just before a gate would start there.
struct GateWorkerProbe: Equatable, Sendable {
    var toolchain: GateToolchain
    /// A running process the worker must never be slowed for (a benchmark, a game), if any.
    var protectedProcess: String?
    /// How long the round trip took: a slow link makes syncing and streaming a gate not worth it.
    var roundTripSeconds: Double
    /// 1-minute load per core, capped at 1.
    var cpuBusy: Double
    var freeDiskGB: Double
}

struct GateRemoteRequest: Equatable, Sendable {
    var worker: FleetWorkerConfig
    var snapshotPath: String
    var commit: String
    var repoKey: String
    var gateID: String
    var tier: String
    /// The gate's command as its repository names it (`make`, `test-windows`), run in `workdir`.
    var command: [String]
    /// Relative to the repository; "." for its root.
    var workdir: String
    var timeout: TimeInterval
    var developerDirectory: String?
    var dependencies: [String]
    var dependencyFingerprint: String
    var protectedProcesses: [String]
}

enum GateRemoteResult: Equatable, Sendable {
    /// The gate ran there to an end of its own (or its timeout).
    case completed(exitCode: Int32, output: String, seconds: Double, syncSeconds: Double, timedOut: Bool, changedFiles: [String])
    /// It didn't run, or was stopped to make way: run it here instead.
    case unavailable(String)
}

/// What gate offload needs from the outside world; tests replace each part.
struct GateFleetEnvironment: Sendable {
    var coordinator: FleetCoordinator
    var localToolchain: @Sendable () -> GateToolchain
    /// Active `cantrip lease` leases (`~/.cache/Cantrip/resource-leases.json`).
    var activeLeases: @Sendable () -> [ResourceLease]
    var probe: @Sendable (FleetWorkerConfig) -> GateWorkerProbe?
    var execute: @Sendable (GateRemoteRequest, @escaping @Sendable (String) -> Void) -> GateRemoteResult

    static let live = GateFleetEnvironment(
        coordinator: .shared,
        localToolchain: { GateToolchain.detectLocal() },
        activeLeases: { GateFleetDispatcher.persistedLeases() },
        probe: { GateRemoteExecutor.probe($0) },
        execute: { GateRemoteExecutor.execute($0, log: $1) }
    )
}

// MARK: - Choosing a worker

enum GateFleetDispatcher {
    struct Skip: Error, Equatable, Sendable {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    struct RemoteRun {
        var outcome: TieredGatesEngine.CommandExecOutcome
        var machine: String
        var toolchain: String
        var syncSeconds: Double
    }

    enum Decision {
        /// It passed there.
        case ran(RemoteRun)
        /// It has to run here: no worker qualified, or the one that ran it didn't pass it.
        case stayLocal(String)
    }

    struct Choice: Equatable, Sendable {
        var worker: FleetWorkerConfig
        var match: GateToolchain.Match
        var probe: GateWorkerProbe
    }

    /// A round trip slower than this means a slow link (a laptop away from home): stay here.
    static let maximumRoundTripSeconds = 1.0
    /// A worker busier than this has no headroom to give.
    static let maximumWorkerCPUBusy = 0.75
    static let minimumFreeDiskGB = 20.0
    static let minimumFreeRAMGB = 4.0

    /// Leases that keep gates off a worker: whoever runs a benchmark or another exclusive job on
    /// it takes `fleet-exclusive:<worker>` (`cantrip lease acquire`), or a name its
    /// `gateOffload.exclusiveLeases` lists.
    static func exclusiveLeaseNames(for worker: FleetWorkerConfig) -> Set<String> {
        var names: Set<String> = ["fleet-exclusive:\(worker.id.lowercased())"]
        for name in worker.gateOffload?.exclusiveLeases ?? [] {
            if let normalized = ResourceDefinition.normalizedName(name) { names.insert(normalized) }
        }
        return names
    }

    static func protectedProcesses(for worker: FleetWorkerConfig) -> [String] {
        let all = (worker.neverInterruptProcesses ?? []) + (worker.gateOffload?.protectedProcesses ?? [])
        var seen: Set<String> = []
        return all.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && $0.count <= 64 && $0.unicodeScalars.allSatisfy(Self.patternCharacters.contains) && seen.insert($0).inserted }
    }

    private static let patternCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

    /// Leases as the host last saved them, without asking it (gates also run from `cantrip gates`).
    static func persistedLeases(file: URL = CantripPaths.cache("resource-leases.json"), now: Date = Date()) -> [ResourceLease] {
        struct Saved: Decodable { var leases: [ResourceLease] }
        guard let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        return saved.leases.filter { $0.expiresAt > now }
    }

    /// The best worker for `policy` right now, or every reason none qualifies. A worker is used
    /// only when gate offload is switched on for it, no exclusive lease is held on it, nothing
    /// protected runs there, its link and headroom are good, and its toolchain is equivalent.
    static func choose(policy: GateFleetPolicy, environment: GateFleetEnvironment) -> Result<Choice, Skip> {
        let config = environment.coordinator.loadConfig()
        let remote = config.workers.filter { $0.transport == .ssh }
        guard !remote.isEmpty else { return .failure(Skip("no other fleet machine is configured")) }
        let status = environment.coordinator.status()
        let snapshots = Dictionary(status.workers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let leases = environment.activeLeases()
        let local = environment.localToolchain()
        var reasons: [String] = []
        let ordered = remote.sorted { (snapshots[$0.id]?.headroomScore ?? 0) > (snapshots[$1.id]?.headroomScore ?? 0) }
        for worker in ordered {
            func skip(_ why: String) { reasons.append("\(worker.id): \(why)") }
            guard worker.gateOffload?.enabled == true else { skip("gate offload isn't switched on for it"); continue }
            guard worker.os == .macos, worker.hasSafeSSHTarget else { skip("it isn't a Mac reachable over SSH"); continue }
            guard FleetCapabilityPolicy.satisfies(worker: worker, requiredCapabilities: [policy.capability]) else {
                skip("it lacks the \(policy.capability) capability"); continue
            }
            let held = exclusiveLeaseNames(for: worker)
            if let lease = leases.first(where: { held.contains($0.resource) }) {
                skip("lease \(lease.resource) is held by \(lease.ownerLabel)"); continue
            }
            guard let snapshot = snapshots[worker.id], snapshot.state == .online else {
                let state = snapshots[worker.id]
                skip(state?.state == .busyProtected ? "a protected workload is running there (\(state?.protectedProcess ?? "?"))"
                    : "it is \(state?.state.rawValue ?? "unknown")\(state?.note.map { " (\($0))" } ?? "")")
                continue
            }
            guard snapshot.availableSlots > 0 else { skip("all its fleet slots are in use"); continue }
            let ramFloor = max(policy.minRAMGB ?? minimumFreeRAMGB, worker.minFreeRAMGB ?? 0)
            guard snapshot.freeRAMGB >= ramFloor else {
                skip("it has \(String(format: "%.1f", snapshot.freeRAMGB)) GB of memory free (needs \(String(format: "%.0f", ramFloor)))"); continue
            }
            guard let probe = environment.probe(worker) else { skip("it didn't answer"); continue }
            let roundTripLimit = worker.gateOffload?.maxProbeSeconds ?? maximumRoundTripSeconds
            guard probe.roundTripSeconds <= roundTripLimit else {
                skip("its link is slow (\(String(format: "%.1f", probe.roundTripSeconds)) s round trip; limit \(String(format: "%.1f", roundTripLimit)) s)"); continue
            }
            if let protected = probe.protectedProcess {
                skip("a protected workload is running there (\(protected))"); continue
            }
            guard probe.cpuBusy <= maximumWorkerCPUBusy else {
                skip("it is busy (CPU \(Int(probe.cpuBusy * 100))%)"); continue
            }
            let diskFloor = max(minimumFreeDiskGB, worker.minFreeDiskGB ?? 0)
            guard probe.freeDiskGB >= diskFloor else {
                skip("it is low on disk (\(Int(probe.freeDiskGB)) GB free; needs \(Int(diskFloor)))"); continue
            }
            switch local.equivalent(policy.toolchain, on: probe.toolchain) {
            case .success(let match):
                return .success(Choice(worker: worker, match: match, probe: probe))
            case .failure(let mismatch):
                skip(mismatch.reason)
            }
        }
        return .failure(Skip(reasons.joined(separator: "; ")))
    }

    /// Runs `gate` on the best worker, or says why it has to run here. Nothing here fails a gate:
    /// a worker that is missing, busy, leased or drops out only means the gate runs on this Mac.
    static func run(
        gate: TieredCommandGate,
        policy: GateFleetPolicy,
        snapshot: GateSnapshot,
        tier: VerificationTier,
        verbose: Bool = false,
        engine: TieredGatesEngine,
        environment: GateFleetEnvironment,
        log: @escaping @Sendable (String) -> Void
    ) -> Decision {
        let choice: Choice
        switch choose(policy: policy, environment: environment) {
        case .success(let chosen): choice = chosen
        case .failure(let skip): return .stayLocal(skip.reason)
        }
        let worker = choice.worker
        // The same checks a local run makes on the command (allowlist, containment, policy).
        guard (try? engine.resolveValidatedCommand(gate, repoRoot: snapshot.path, sandboxMode: .off)) != nil else {
            return .stayLocal("its command didn't pass validation")
        }
        let command: [String]
        if let script = gate.script?.trimmingCharacters(in: .whitespacesAndNewlines), !script.isEmpty {
            command = ["./" + script] + (gate.arguments ?? [])
        } else {
            let executable = gate.executable?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // A bare tool name resolves on the worker's own PATH; never a path from this Mac.
            guard !executable.isEmpty, !executable.contains("/") else {
                return .stayLocal("its executable is a path on this Mac")
            }
            command = [executable] + (gate.arguments ?? [])
        }
        guard let slot = environment.coordinator.slots.acquire(workerID: worker.id, maxSlots: worker.clampedMaxSlots) else {
            return .stayLocal("\(worker.id): all its fleet slots are in use")
        }
        defer { slot.release() }
        let request = GateRemoteRequest(
            worker: worker,
            snapshotPath: snapshot.path,
            commit: snapshot.commit,
            repoKey: snapshot.repoKey,
            gateID: gate.id,
            tier: tier.rawValue,
            command: command,
            workdir: gate.cwd?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmptyValue ?? ".",
            timeout: gate.effectiveTimeout,
            developerDirectory: choice.match.developerDirectory,
            dependencies: policy.dependencies ?? [],
            dependencyFingerprint: GateSnapshotPool.lockfileFingerprint(slot: snapshot.path, commit: snapshot.commit),
            protectedProcesses: protectedProcesses(for: worker)
        )
        log("sending to \(worker.id) (\(choice.match.description); round trip \(String(format: "%.2f", choice.probe.roundTripSeconds)) s, "
            + "CPU \(Int(choice.probe.cpuBusy * 100))% busy)")
        switch environment.execute(request, log) {
        case .unavailable(let reason):
            return .stayLocal("\(worker.id): \(reason)")
        case .completed(let exitCode, let output, let seconds, let syncSeconds, let timedOut, let changedFiles):
            let ms = max(1, Int((seconds * 1000).rounded()))
            let outcome = engine.compactedOutcome(gate: gate, text: output, exitCode: exitCode, timedOut: timedOut,
                                                  durationMS: ms, verbose: verbose,
                                                  commandDescription: command.joined(separator: " "))
            // Only a clean pass there counts. Anything else is decided here, as it was before gates
            // could leave this Mac: another machine never fails a gate, it only saves this one the work.
            guard outcome.status == .passed, changedFiles.isEmpty else {
                let what = timedOut ? "ran out of time" : (outcome.status == .passed ? "changed files in its checkout" : "failed (exit \(exitCode))")
                log("\(what) on \(worker.id) after \(String(format: "%.1f", seconds))s"
                    + (outcome.rawLogPath.map { " (log \($0))" } ?? "") + "; this Mac decides")
                return .stayLocal("\(worker.id): it \(what) there, so the verdict is this Mac's")
            }
            return .ran(RemoteRun(outcome: outcome, machine: worker.id, toolchain: choice.match.description, syncSeconds: syncSeconds))
        }
    }
}

private extension String {
    var nonEmptyValue: String? { isEmpty ? nil : self }
}

extension TieredGatesEngine {
    /// A gate's output as a pass or failure with the usual compacted summary and raw log.
    func compactedOutcome(gate: TieredCommandGate, text: String, exitCode: Int32, timedOut: Bool, durationMS: Int,
                          verbose: Bool, commandDescription: String) -> CommandExecOutcome {
        if timedOut {
            return CommandExecOutcome(status: .failed, durationMS: durationMS, exitCode: 124,
                                      summary: "✗ [\(gate.id)] timed out after \(Int(gate.effectiveTimeout))s",
                                      output: TestOutputCompactor.redactSecrets(String(text.suffix(2_000))), rawLogPath: nil,
                                      timedOut: true, limit: gate.effectiveTimeout)
        }
        let compacted = TestOutputCompactor.compact(output: text, command: commandDescription, exitCode: exitCode,
                                                    durationMS: durationMS, runnerHint: gate.runner ?? .auto,
                                                    saveRawLog: true, logDirOverride: testLogDirOverride)
        let passed = exitCode == 0
        return CommandExecOutcome(status: passed ? .passed : .failed, durationMS: durationMS, exitCode: exitCode,
                                  summary: compacted.summaryLine,
                                  output: verbose ? TestOutputCompactor.redactSecrets(text) : (passed ? nil : compacted.compactedText),
                                  rawLogPath: compacted.rawLogPath)
    }
}

// MARK: - Running on a worker over SSH

/// Runs one gate in the worker's own copy of the snapshot (`~/.cache/Cantrip/gate-remote/<repo>`):
/// pushes the commit there, syncs the dependency folders the gate needs, checks the commit out and
/// runs the command at low priority under a watchdog. The watchdog stops the gate, never anything
/// else, the moment a protected process appears on the worker, and the gate then runs on this Mac.
enum GateRemoteExecutor {
    static let workerPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let resultMarker = "__CANTRIP_GATE__"
    static let syncTimeout: TimeInterval = 300
    /// The receiving end of a dependency sync runs as a background task there (efficiency cores,
    /// throttled disk), so a copy in flight doesn't weigh on a workload that starts meanwhile.
    static let syncReceiver = "/usr/sbin/taskpolicy -b /usr/bin/rsync"

    static func quote(_ value: String) -> String { FleetRunEngine.posixSingleQuote(value) }

    /// `ssh` options for `worker`: its pinned route when it has one, else its alias as configured.
    static func sshOptions(for worker: FleetWorkerConfig) -> [String]? {
        guard worker.hasSafeSSHTarget, worker.sshTarget != nil else { return nil }
        if let routes = worker.activeRoutes {
            guard let route = try? FleetSSHRouter().select(routes) else { return nil }
            return route.options + ["-oServerAliveInterval=5", "-oServerAliveCountMax=3", "-oLogLevel=ERROR"]
        }
        return ["-oBatchMode=yes", "-oConnectTimeout=4", "-oServerAliveInterval=5", "-oServerAliveCountMax=3", "-oLogLevel=ERROR"]
    }

    private static func ssh(_ worker: FleetWorkerConfig, options: [String], script: String,
                            timeout: TimeInterval) -> ProcessRunner.Result? {
        guard let target = worker.sshTarget else { return nil }
        return try? ProcessRunner.run("/usr/bin/ssh", options + ["--", target, "/bin/bash -s"],
                                      environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                                      input: Data(script.utf8), errorOutput: .merge, timeout: timeout, outputLimit: 2_000_000)
    }

    /// A shell function printing the first running process whose command line holds one of
    /// `patterns` (its program, and its script when it is one: `Python_bench.py`), or nothing.
    /// Whole command lines, so a benchmark's driver script counts between the runs it starts. The
    /// process list is taken before it is searched, so the search never finds itself.
    static func protectedCheck(_ patterns: [String]) -> String {
        guard !patterns.isEmpty else { return "protected() { :; }" }
        let flags = patterns.map { "-e \(quote($0))" }.joined(separator: " ")
        return """
        protected() {
          _procs=$(ps -axo pid=,command= 2>/dev/null)
          printf '%s\\n' "$_procs" | grep -i -F -m1 \(flags) \
            | awk '{ n = split($2, a, "/"); m = split($3, b, "/"); print a[n] (m && $3 !~ /^-/ ? "_" b[m] : "") }'
        }
        """
    }

    static func probeScript(protectedProcesses: [String]) -> String {
        """
        shopt -s nullglob
        export PATH=\(quote(workerPath))
        \(protectedCheck(protectedProcesses))
        for x in /Applications/Xcode*.app "$HOME"/Applications/Xcode*.app "$HOME"/Applications/Xcode*/Xcode.app; do
          [ -f "$x/Contents/version.plist" ] || continue
          b=$(/usr/libexec/PlistBuddy -c 'Print :ProductBuildVersion' "$x/Contents/version.plist" 2>/dev/null)
          v=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$x/Contents/version.plist" 2>/dev/null)
          echo "xcode=$x/Contents/Developer|$b|$v"
        done
        echo "node=$(node --version 2>/dev/null | head -1)"
        echo "python=$(python3 --version 2>/dev/null | awk '{print $2}')"
        echo "cores=$(sysctl -n hw.ncpu 2>/dev/null)"
        echo "load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')"
        echo "disk_kb=$(df -k "$HOME" 2>/dev/null | awk 'NR==2 {print $4}')"
        echo "protected=$(protected)"
        echo "probe=ok"
        """
    }

    static func parseProbe(_ text: String, roundTripSeconds: Double) -> GateWorkerProbe? {
        var values: [String: String] = [:]
        var xcodes: [GateToolchain.Xcode] = []
        for line in text.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<equals]), value = String(line[line.index(after: equals)...])
            if key == "xcode" {
                let parts = value.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                if parts.count == 3, !parts[1].isEmpty, parts[0].hasPrefix("/") {
                    xcodes.append(.init(developerDirectory: parts[0], build: parts[1], version: parts[2]))
                }
            } else {
                values[key] = value.trimmingCharacters(in: .whitespaces)
            }
        }
        guard values["probe"] == "ok" else { return nil }
        let cores = max(Double(values["cores"] ?? "") ?? 1, 1)
        let load = Double(values["load"] ?? "") ?? 0
        let protected = values["protected"].flatMap { $0.isEmpty ? nil : $0 }
        return GateWorkerProbe(
            toolchain: GateToolchain(xcodes: xcodes, node: values["node"].flatMap { $0.isEmpty ? nil : $0 },
                                     python: values["python"].flatMap { $0.isEmpty ? nil : $0 }),
            protectedProcess: protected,
            roundTripSeconds: roundTripSeconds,
            cpuBusy: min(max(load / cores, 0), 1),
            freeDiskGB: (Double(values["disk_kb"] ?? "") ?? 0) * 1024 / 1_073_741_824
        )
    }

    static func probe(_ worker: FleetWorkerConfig) -> GateWorkerProbe? {
        guard let options = sshOptions(for: worker) else { return nil }
        let started = Date()
        guard let res = ssh(worker, options: options,
                            script: probeScript(protectedProcesses: GateFleetDispatcher.protectedProcesses(for: worker)),
                            timeout: 12), res.succeeded else { return nil }
        return parseProbe(res.text, roundTripSeconds: Date().timeIntervalSince(started))
    }

    /// The worker's folder for this repository, relative to its home.
    static func remoteDirectory(repoKey: String) -> String { ".cache/Cantrip/gate-remote/\(repoKey)" }

    static func dependencyMarker(_ path: String) -> String {
        ".git/cantrip-dep-" + SHA256.hash(data: Data(path.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// The script that checks the commit out and runs the gate under the watchdog.
    static func runScript(_ request: GateRemoteRequest, syncedDependencies: [String]) -> String {
        let directory = remoteDirectory(repoKey: request.repoKey)
        let command = request.command.map(quote).joined(separator: " ")
        let markers = syncedDependencies.map {
            "printf %s \(quote(request.dependencyFingerprint)) > \(quote(dependencyMarker($0)))"
        }.joined(separator: "\n")
        let developer = request.developerDirectory.map { "export DEVELOPER_DIR=\(quote($0))" } ?? ""
        let timeout = max(Int(request.timeout.rounded(.up)), 1)
        return """
        set -u
        export PATH=\(quote(workerPath))
        export LANG=en_US.UTF-8 PYTHONDONTWRITEBYTECODE=1 CANTRIP_GATE_TIER=\(quote(request.tier)) CANTRIP_GATE_ID=\(quote(request.gateID))
        \(developer)
        \(protectedCheck(request.protectedProcesses))
        give_up() { echo; echo "\(resultMarker) state=unavailable reason=$1"; exit 0; }
        cd "$HOME"/\(quote(directory)) 2>/dev/null || give_up no-checkout
        root=$(pwd)
        if [ "$(git rev-parse HEAD 2>/dev/null)" != \(quote(request.commit)) ] || [ -n "$(git status --porcelain -uall 2>/dev/null | head -1)" ]; then
          git checkout --quiet --detach --force \(quote(request.commit)) 2>/dev/null || give_up checkout-failed
          git clean -fdq
        fi
        [ "$(git rev-parse HEAD 2>/dev/null)" = \(quote(request.commit)) ] || give_up wrong-commit
        [ -z "$(git status --porcelain -uall 2>/dev/null | head -1)" ] || give_up checkout-not-clean
        \(markers)
        p=$(protected); [ -z "$p" ] || give_up "protected-workload:$p"
        cd \(quote(request.workdir)) 2>/dev/null || give_up no-workdir
        log=$(mktemp -t cantrip-gate) || give_up no-temp
        start=$(date +%s)
        /usr/bin/perl -e 'setpgrp(0,0); exec @ARGV or exit 127' -- /usr/bin/nice -n 10 \(command) >"$log" 2>&1 </dev/null &
        pid=$!
        state=done
        while kill -0 "$pid" 2>/dev/null; do
          sleep 2
          now=$(date +%s)
          p=$(protected)
          if [ -n "$p" ]; then state="protected-workload:$p"
          elif [ $((now - start)) -ge \(timeout) ]; then state=timeout
          else continue
          fi
          kill -TERM -- "-$pid" 2>/dev/null; sleep 2; kill -KILL -- "-$pid" 2>/dev/null
          break
        done
        wait "$pid" 2>/dev/null; code=$?
        end=$(date +%s)
        tail -c 400000 "$log"; rm -f "$log"
        cd "$root"
        dirty=$(git status --porcelain -uall 2>/dev/null | head -5 | cut -c4- | tr '\\n' '|')
        echo
        echo "\(resultMarker) state=$state exit=$code seconds=$((end - start)) dirty=$dirty"
        """
    }

    struct ParsedRun: Equatable {
        var state: String
        var exitCode: Int32
        var seconds: Double
        var changedFiles: [String]
        var reason: String?
        var output: String
    }

    /// Splits what the run script printed into the gate's own output and the result line.
    static func parseRun(_ text: String) -> ParsedRun? {
        guard let range = text.range(of: "\(resultMarker) ", options: .backwards) else { return nil }
        let line = text[range.upperBound...].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        var values: [String: String] = [:]
        // `dirty=` is last and may hold spaces.
        var rest = Substring(line)
        if let dirty = rest.range(of: " dirty=") {
            values["dirty"] = String(rest[dirty.upperBound...])
            rest = rest[..<dirty.lowerBound]
        }
        for part in rest.split(separator: " ") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            values[String(part[..<equals])] = String(part[part.index(after: equals)...])
        }
        guard let state = values["state"] else { return nil }
        let output = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedRun(state: state, exitCode: Int32(values["exit"] ?? "") ?? 1, seconds: Double(values["seconds"] ?? "") ?? 0,
                         changedFiles: (values["dirty"] ?? "").split(separator: "|").map(String.init).filter { !$0.isEmpty },
                         reason: values["reason"], output: output)
    }

    static func execute(_ request: GateRemoteRequest, log: @escaping @Sendable (String) -> Void) -> GateRemoteResult {
        let worker = request.worker
        guard let target = worker.sshTarget, let options = sshOptions(for: worker) else {
            return .unavailable("no SSH route to it")
        }
        func lost(_ what: String) -> GateRemoteResult {
            FleetCoordinator.shared.markTransportFailure(workerID: worker.id, reason: what)
            return .unavailable(what)
        }
        let syncStart = Date()
        let directory = remoteDirectory(repoKey: request.repoKey)
        let dependencies = request.dependencies.filter(GateFleetPolicy.isSafeRelativePath)
        // 1. Its copy of the repository, and which dependency folders are already current there.
        let markers = dependencies.map { "echo \"dep=\($0)|$(cat \(quote(dependencyMarker($0))) 2>/dev/null)\"" }.joined(separator: "\n")
        let prepare = """
        set -u
        \(protectedCheck(request.protectedProcesses))
        p=$(protected); [ -z "$p" ] || { echo "busy=$p"; exit 0; }
        mkdir -p "$HOME"/\(quote(directory)) && cd "$HOME"/\(quote(directory)) || exit 3
        [ -d .git ] || git init --quiet . || exit 4
        \(markers)
        echo ready=ok
        """
        guard let prepared = ssh(worker, options: options, script: prepare, timeout: 30), prepared.succeeded else {
            return lost("couldn't prepare its checkout")
        }
        // Started since the probe: nothing is sent there, and the link is fine.
        if let busy = prepared.text.split(separator: "\n").first(where: { $0.hasPrefix("busy=") }) {
            return .unavailable("a protected workload started there (\(busy.dropFirst(5)))")
        }
        guard prepared.text.contains("ready=ok") else { return lost("couldn't prepare its checkout") }
        var current: Set<String> = []
        for line in prepared.text.split(separator: "\n") where line.hasPrefix("dep=") {
            let parts = line.dropFirst(4).split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, parts[1] == request.dependencyFingerprint { current.insert(parts[0]) }
        }
        // 2. The exact commit. Only what the worker lacks travels.
        var environment = GoalPredicateEvaluator.scrubbedCommandEnvironment()
        let sshCommand = (["/usr/bin/ssh"] + options).joined(separator: " ")
        environment["GIT_SSH_COMMAND"] = sshCommand
        guard let pushed = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", request.snapshotPath, "push", "--quiet", "--force", "\(target):\(directory)", "\(request.commit):refs/cantrip/gate"],
            environment: environment, errorOutput: .merge, timeout: syncTimeout, outputLimit: 64_000), pushed.succeeded else {
            return lost("couldn't send the commit to it")
        }
        // 3. Dependency folders git doesn't carry, when its copy is for other lockfiles.
        var synced: [String] = []
        for dependency in dependencies where !current.contains(dependency) {
            let source = (request.snapshotPath as NSString).appendingPathComponent(dependency)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source, isDirectory: &isDirectory), isDirectory.boolValue,
                  let real = try? WorkspaceSandbox.canonicalRealPath(source, requireExisting: true),
                  real.hasPrefix(request.snapshotPath + "/") else {
                return .unavailable("this Mac has no \(dependency) to send")
            }
            let parent = (dependency as NSString).deletingLastPathComponent
            _ = ssh(worker, options: options, script: "mkdir -p \"$HOME\"/\(quote(directory + "/" + parent))", timeout: 30)
            log("syncing \(dependency) to \(worker.id)")
            guard let copied = try? ProcessRunner.run(
                "/usr/bin/rsync",
                ["-a", "--delete", "-e", sshCommand, "--rsync-path=\(syncReceiver)", real + "/", "\(target):\(directory)/\(dependency)/"],
                environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(), errorOutput: .merge,
                timeout: syncTimeout, outputLimit: 64_000), copied.succeeded else {
                return lost("couldn't sync \(dependency) to it")
            }
            synced.append(dependency)
        }
        let syncSeconds = Date().timeIntervalSince(syncStart)
        // 4. The gate itself. The worker enforces the timeout; this side only outlasts it.
        guard let ran = ssh(worker, options: options, script: runScript(request, syncedDependencies: synced),
                            timeout: request.timeout + 90) else {
            return lost("couldn't start the gate on it")
        }
        guard let parsed = parseRun(ran.text) else {
            return lost(ran.timedOut ? "it stopped answering during the gate" : "the connection dropped during the gate")
        }
        switch parsed.state {
        case "done":
            return .completed(exitCode: parsed.exitCode, output: parsed.output, seconds: parsed.seconds, syncSeconds: syncSeconds,
                              timedOut: false, changedFiles: parsed.changedFiles)
        case "timeout":
            return .completed(exitCode: 124, output: parsed.output, seconds: parsed.seconds, syncSeconds: syncSeconds,
                              timedOut: true, changedFiles: [])
        case "unavailable":
            return .unavailable((parsed.reason ?? "it couldn't run the gate").replacingOccurrences(of: "-", with: " "))
        default:
            // A protected workload started there: the watchdog stopped the gate to leave it the machine.
            return .unavailable("the gate was stopped there to make way (\(parsed.state.replacingOccurrences(of: "-", with: " ")))")
        }
    }
}
