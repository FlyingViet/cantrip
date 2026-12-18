import Darwin
import Foundation

// MARK: - Transport Failure Classification & Execution Engines

struct FleetCommandOutput: Equatable, Sendable {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let transportError: String?
    var notDispatched = false
    var route: FleetSSHRoute.Kind?
}

enum FleetTransportClassifier {
    /// Remote stderr is application data. Even exit 255 cannot prove a job didn't run.
    static func transportFailureReason(worker: FleetWorkerConfig, exitCode: Int32, stderr: String) -> String? {
        guard worker.transport == .ssh, exitCode == 255 else { return nil }
        return "SSH exited 255; remote outcome unknown"
    }
}

/// Only pre-dispatch failures may move work to another worker.
enum FleetRunEngine {
    typealias Executor = @Sendable (FleetWorkerConfig, String, [String: String], TimeInterval) -> FleetCommandOutput

    static let defaultRunTimeoutSeconds: TimeInterval = 1800
    static let defaultFanoutShardTimeoutSeconds: TimeInterval = 600
    static let maxCapturedOutputBytes = 2 * 1024 * 1024

    struct Request: Equatable, Sendable {
        var capabilities: [String]
        var command: String
        var windowsCommand: String?
        var minRAMGB: Double = 0
        var minDiskGB: Double = 0
        var maxRetries: Int = 3
        var timeoutSeconds: TimeInterval = defaultRunTimeoutSeconds
        var excludeIDs: Set<String> = []
        var environment: [String: String] = [:]
    }

    struct Attempt: Codable, Equatable, Sendable {
        var workerID: String
        var exitCode: Int32
        var transportError: String?
        var durationSeconds: Double
        var route: FleetSSHRoute.Kind?
    }

    struct ResultSummary: Codable, Equatable, Sendable {
        var succeeded: Bool
        var workerID: String?
        var exitCode: Int32
        var stdout: String
        var stderr: String
        var attempts: [Attempt]
    }

    static func defaultExecute(
        worker: FleetWorkerConfig,
        command: String,
        environment: [String: String],
        timeoutSeconds: TimeInterval = defaultRunTimeoutSeconds
    ) -> FleetCommandOutput {
        switch worker.transport {
        case .local:
            return runLocal(command: command, environment: environment, timeoutSeconds: timeoutSeconds)
        case .ssh:
            guard worker.hasSafeSSHTarget, let target = worker.sshTarget else {
                return FleetCommandOutput(exitCode: 255, stdout: "", stderr: "Invalid SSH target", transportError: "Invalid SSH target", notDispatched: true)
            }
            let remoteCmd: String
            switch worker.os {
            case .windows:
                let envPrefix = environment.sorted(by: { $0.key < $1.key })
                    .map { "$env:\($0.key) = '\($0.value.replacingOccurrences(of: "'", with: "''"))'" }
                    .joined(separator: "; ")
                let ps = "$ProgressPreference='SilentlyContinue'; " + (envPrefix.isEmpty ? "" : envPrefix + "; ") + command
                let encoded = FleetProbeRunner.encodePowerShellUTF16LE(ps)
                remoteCmd = "powershell -NoProfile -NonInteractive -EncodedCommand \(encoded)"
            case .macos, .linux:
                let envPrefix = environment.sorted(by: { $0.key < $1.key })
                    .map { "\($0.key)=\(posixSingleQuote($0.value))" }
                    .joined(separator: " ")
                remoteCmd = envPrefix.isEmpty ? command : "\(envPrefix) \(command)"
            }
            let router = FleetSSHRouter()
            let route: FleetSSHRoute?
            do { route = try worker.activeRoutes.map { try router.select($0) } }
            catch {
                return FleetCommandOutput(exitCode: 69, stdout: "", stderr: error.localizedDescription,
                                          transportError: error.localizedDescription, notDispatched: true)
            }
            let args = (route?.options ?? []) + [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=\(FleetProbeRunner.sshConnectTimeoutSeconds)",
                "-o", "ServerAliveInterval=5",
                "-o", "ServerAliveCountMax=2",
                "-o", "LogLevel=ERROR",
                "--",
                target,
                remoteCmd,
            ]
            var result = runProcess("/usr/bin/ssh", arguments: args, environment: nil, worker: worker, timeoutSeconds: timeoutSeconds)
            result.route = route?.route
            if result.transportError != nil, let route, let profile = worker.activeRoutes {
                router.invalidate(route, profile: profile)
            }
            return result
        }
    }

    private static func runLocal(command: String, environment: [String: String], timeoutSeconds: TimeInterval) -> FleetCommandOutput {
        var env = ProcessInfo.processInfo.environment
        for (k, v) in environment { env[k] = v }
        return runProcess("/bin/sh", arguments: ["-c", command], environment: env, worker: nil, timeoutSeconds: timeoutSeconds)
    }

    /// Reads up to `maxBytes` from `handle` and drains any remaining bytes without buffering them,
    /// preventing verbose workers from exhausting controller memory or blocking on a full pipe.
    static func readBoundedPipe(_ handle: FileHandle, maxBytes: Int = maxCapturedOutputBytes) -> (data: Data, truncated: Bool) {
        var buffer = Data()
        var truncated = false
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            if buffer.count < maxBytes {
                let remaining = maxBytes - buffer.count
                if chunk.count <= remaining {
                    buffer.append(chunk)
                } else {
                    buffer.append(chunk.prefix(remaining))
                    truncated = true
                }
            } else {
                truncated = true
            }
        }
        return (buffer, truncated)
    }

    struct GroupProcessOutcome {
        let exitCode: Int32
        let stdout: String
        let stderr: String
        let timedOut: Bool
        let launchError: String?
    }

    /// Spawns `executable` in its own dedicated POSIX process group (`POSIX_SPAWN_SETPGROUP`, pgid == pid)
    /// so timeout termination (`kill(-pid, SIGTERM)` then `kill(-pid, SIGKILL)`) reliably cleans up all
    /// descendant processes and closes inherited stdout/stderr pipes with bounded memory capture.
    static func runProcessInOwnGroup(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int = maxCapturedOutputBytes
    ) -> GroupProcessOutcome {
        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else {
            return GroupProcessOutcome(exitCode: 255, stdout: "", stderr: "Failed to create stdout pipe", timedOut: false, launchError: "pipe failed")
        }
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            return GroupProcessOutcome(exitCode: 255, stdout: "", stderr: "Failed to create stderr pipe", timedOut: false, launchError: "pipe failed")
        }
        let devNull = open("/dev/null", O_RDONLY)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if devNull >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, devNull)
        }
        posix_spawn_file_actions_adddup2(&fileActions, outFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errFDs[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, outFDs[1])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[0])
        posix_spawn_file_actions_addclose(&fileActions, errFDs[1])

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executable] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in cArgv { free(ptr) } }

        let envDict = environment ?? ProcessInfo.processInfo.environment
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in cEnvp { free(ptr) } }

        var childPID: pid_t = 0
        let spawnStatus = posix_spawn(&childPID, executable, &fileActions, &attr, &cArgv, &cEnvp)
        // Close parent-side write ends and /dev/null immediately so readers hit EOF once process group exits.
        close(outFDs[1])
        close(errFDs[1])
        if devNull >= 0 { close(devNull) }

        guard spawnStatus == 0, childPID > 0 else {
            close(outFDs[0]); close(errFDs[0])
            let msg = String(cString: strerror(spawnStatus))
            return GroupProcessOutcome(exitCode: 255, stdout: "", stderr: msg, timedOut: false, launchError: "Failed to launch \(executable): \(msg)")
        }

        let outHandle = FileHandle(fileDescriptor: outFDs[0], closeOnDealloc: true)
        let errHandle = FileHandle(fileDescriptor: errFDs[0], closeOnDealloc: true)
        var outRes: (data: Data, truncated: Bool) = (Data(), false)
        var errRes: (data: Data, truncated: Bool) = (Data(), false)
        let ioGroup = DispatchGroup()
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outRes = readBoundedPipe(outHandle, maxBytes: maxOutputBytes)
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errRes = readBoundedPipe(errHandle, maxBytes: maxOutputBytes)
            ioGroup.leave()
        }

        let waitSem = DispatchSemaphore(value: 0)
        var waitStatus: Int32 = 0
        DispatchQueue.global(qos: .userInitiated).async {
            var st: Int32 = 0
            while waitpid(childPID, &st, 0) < 0 && errno == EINTR {}
            waitStatus = st
            waitSem.signal()
        }

        let boundedTimeout = max(1.0, timeoutSeconds)
        var timedOut = false
        if waitSem.wait(timeout: .now() + boundedTimeout) == .timedOut {
            timedOut = true
            // Signal the entire dedicated process group (leader + all descendants), then escalate to
            // SIGKILL whenever EITHER the leader OR any descendant in `-childPID` survives SIGTERM.
            _ = kill(-childPID, SIGTERM)
            let leaderExitedOnTerm = waitSem.wait(timeout: .now() + 0.5) == .success
            let groupStillAlive: () -> Bool = {
                kill(-childPID, 0) == 0 || errno == EPERM
            }
            if !leaderExitedOnTerm || groupStillAlive() {
                _ = kill(-childPID, SIGKILL)
                if !leaderExitedOnTerm {
                    _ = waitSem.wait(timeout: .now() + 2.0)
                }
            }
        }
        _ = ioGroup.wait(timeout: .now() + 2.0)

        var stdout = String(data: outRes.data, encoding: .utf8) ?? ""
        if outRes.truncated { stdout += "\n[output truncated at \(maxOutputBytes / 1024) KiB]\n" }
        var stderr = String(data: errRes.data, encoding: .utf8) ?? ""
        if errRes.truncated { stderr += "\n[stderr truncated at \(maxOutputBytes / 1024) KiB]\n" }
        if timedOut {
            return GroupProcessOutcome(exitCode: 124, stdout: stdout, stderr: "Command timed out after \(Int(boundedTimeout))s", timedOut: true, launchError: nil)
        }
        let exitCode: Int32
        if (waitStatus & 0x7f) == 0 {
            exitCode = (waitStatus >> 8) & 0xff
        } else {
            exitCode = 128 + (waitStatus & 0x7f)
        }
        return GroupProcessOutcome(exitCode: exitCode, stdout: stdout, stderr: stderr, timedOut: false, launchError: nil)
    }

    private static func runProcess(
        _ executable: String,
        arguments: [String],
        environment: [String: String]?,
        worker: FleetWorkerConfig?,
        timeoutSeconds: TimeInterval
    ) -> FleetCommandOutput {
        let outcome = runProcessInOwnGroup(
            executable,
            arguments: arguments,
            environment: environment,
            timeoutSeconds: timeoutSeconds,
            maxOutputBytes: maxCapturedOutputBytes
        )
        if let launchError = outcome.launchError {
            return FleetCommandOutput(exitCode: 255, stdout: outcome.stdout, stderr: outcome.stderr, transportError: launchError, notDispatched: true)
        }
        if outcome.timedOut {
            return FleetCommandOutput(
                exitCode: 124,
                stdout: outcome.stdout,
                stderr: outcome.stderr,
                transportError: worker?.transport == .ssh ? outcome.stderr : nil
            )
        }
        let transportErr = worker.flatMap {
            FleetTransportClassifier.transportFailureReason(worker: $0, exitCode: outcome.exitCode, stderr: outcome.stderr)
        }
        return FleetCommandOutput(exitCode: outcome.exitCode, stdout: outcome.stdout, stderr: outcome.stderr, transportError: transportErr)
    }

    static func run(
        _ request: Request,
        coordinator: FleetCoordinator = .shared,
        executor: Executor = { defaultExecute(worker: $0, command: $1, environment: $2, timeoutSeconds: $3) }
    ) -> ResultSummary {
        guard !request.capabilities.isEmpty else {
            return ResultSummary(succeeded: false, workerID: nil, exitCode: 64, stdout: "",
                                 stderr: "At least one --cap capability is required for fleet run.", attempts: [])
        }
        var excluded = request.excludeIDs
        var attempts: [Attempt] = []
        let maxAttempts = max(1, request.maxRetries + 1)
        let combinedCommandForPolicy = [request.command, request.windowsCommand].compactMap { $0 }.joined(separator: " ")

        while attempts.count < maxAttempts {
            let pickReq = FleetCoordinator.PickRequest(
                capabilities: request.capabilities,
                command: combinedCommandForPolicy,
                minRAMGB: request.minRAMGB,
                minDiskGB: request.minDiskGB,
                excludeIDs: excluded
            )
            guard let picked = coordinator.pick(pickReq) else {
                let reason = attempts.isEmpty
                    ? "No online capable fleet workers match capabilities \(request.capabilities)"
                    : "All eligible online fleet workers failed transport or were exhausted"
                return ResultSummary(succeeded: false, workerID: nil, exitCode: 69, stdout: "", stderr: reason, attempts: attempts)
            }
            let worker = picked.config
            let lease = coordinator.slots.acquire(workerID: worker.id, maxSlots: worker.clampedMaxSlots)
            defer { lease?.release() }
            if lease == nil {
                excluded.insert(worker.id)
                continue
            }

            let effectiveCmd = (worker.os == .windows ? (request.windowsCommand ?? request.command) : request.command)
            let started = Date()
            let output = executor(worker, effectiveCmd, request.environment, request.timeoutSeconds)
            let duration = (Date().timeIntervalSince(started) * 1000).rounded() / 1000

            let transportErr = output.transportError
                ?? FleetTransportClassifier.transportFailureReason(worker: worker, exitCode: output.exitCode, stderr: output.stderr)
            attempts.append(Attempt(workerID: worker.id, exitCode: output.exitCode, transportError: transportErr,
                                    durationSeconds: duration, route: output.route))

            if let transportErr {
                coordinator.markTransportFailure(workerID: worker.id, reason: transportErr)
                guard output.notDispatched else {
                    return ResultSummary(succeeded: false, workerID: worker.id, exitCode: output.exitCode,
                                         stdout: output.stdout, stderr: output.stderr + "\nRemote outcome unknown; not replayed.",
                                         attempts: attempts)
                }
                excluded.insert(worker.id)
                continue
            }

            return ResultSummary(
                succeeded: output.exitCode == 0,
                workerID: worker.id,
                exitCode: output.exitCode,
                stdout: output.stdout,
                stderr: output.stderr,
                attempts: attempts
            )
        }

        return ResultSummary(
            succeeded: false,
            workerID: attempts.last?.workerID,
            exitCode: attempts.last?.exitCode ?? 69,
            stdout: "",
            stderr: "Exceeded maximum fleet failback attempts (\(maxAttempts))",
            attempts: attempts
        )
    }

    static func posixSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - Dynamic Weighted Shard Fanout with Automatic Node-Drop Recovery

enum FleetFanoutEngine {
    struct Request: Equatable, Sendable {
        var capabilities: [String]
        var shards: [String]
        var workerCommand: String
        var windowsWorkerCommand: String?
        var minRAMGB: Double = 0
        var minDiskGB: Double = 0
        var shardTimeoutSeconds: TimeInterval = FleetRunEngine.defaultFanoutShardTimeoutSeconds
        var excludeIDs: Set<String> = []
        var maxShardRetries: Int = 3
    }

    struct ShardResult: Codable, Equatable, Sendable {
        var index: Int
        var shard: String
        var workerID: String?
        var attempts: Int
        var exitCode: Int32
        var durationSeconds: Double
        var stdout: String
        var stderr: String
        var route: FleetSSHRoute.Kind?
    }

    struct Summary: Codable, Equatable, Sendable {
        var succeeded: Bool
        var totalShards: Int
        var completedShards: Int
        var failedShards: Int
        var workersUsed: [String]
        var droppedWorkers: [String]
        var results: [ShardResult]
    }

    /// Distributes shards concurrently across ALL currently online capable workers weighted by live
    /// free slots/cores/RAM. A dropped worker loses future shards, never another lane's in-flight job.
    static func fanout(
        _ request: Request,
        coordinator: FleetCoordinator = .shared,
        executor: @escaping FleetRunEngine.Executor = { FleetRunEngine.defaultExecute(worker: $0, command: $1, environment: $2, timeoutSeconds: $3) }
    ) -> Summary {
        guard !request.capabilities.isEmpty else {
            let errResults = request.shards.enumerated().map { idx, shard in
                ShardResult(index: idx, shard: shard, workerID: nil, attempts: 0, exitCode: 64,
                            durationSeconds: 0, stdout: "", stderr: "At least one --cap capability is required for fleet fanout.")
            }
            return Summary(succeeded: false, totalShards: request.shards.count, completedShards: 0,
                           failedShards: request.shards.count, workersUsed: [], droppedWorkers: [], results: errResults)
        }
        guard !request.shards.isEmpty else {
            return Summary(succeeded: true, totalShards: 0, completedShards: 0, failedShards: 0,
                           workersUsed: [], droppedWorkers: [], results: [])
        }
        let combinedCommandForPolicy = [request.workerCommand, request.windowsWorkerCommand].compactMap { $0 }.joined(separator: " ")
        let candidates = coordinator.rankCandidates(FleetCoordinator.PickRequest(
            capabilities: request.capabilities,
            command: combinedCommandForPolicy,
            minRAMGB: request.minRAMGB,
            minDiskGB: request.minDiskGB,
            excludeIDs: request.excludeIDs
        ))
        guard !candidates.isEmpty else {
            let emptyResults = request.shards.enumerated().map { idx, shard in
                ShardResult(index: idx, shard: shard, workerID: nil, attempts: 0, exitCode: 69,
                            durationSeconds: 0, stdout: "", stderr: "No online capable fleet workers available")
            }
            return Summary(succeeded: false, totalShards: request.shards.count, completedShards: 0,
                           failedShards: request.shards.count, workersUsed: [], droppedWorkers: [], results: emptyResults)
        }

        final class SharedState: @unchecked Sendable {
            let condition = NSCondition()
            var pending: [(index: Int, shard: String, attempts: Int)]
            var inFlight = 0
            var dropped: Set<String> = []
            var used: Set<String> = []
            var results: [Int: ShardResult] = [:]

            init(shards: [String]) {
                pending = shards.enumerated().map { ($0.offset, $0.element, 0) }
            }

            /// Waits until a shard is available OR all in-flight shards have settled (preventing
            /// surviving workers from exiting early before a peer drops and re-queues unfinished work).
            func popNextOrWait(forWorker workerID: String) -> (index: Int, shard: String, attempts: Int)? {
                condition.lock()
                defer { condition.unlock() }
                while true {
                    if dropped.contains(workerID) { return nil }
                    if !pending.isEmpty {
                        inFlight += 1
                        return pending.removeFirst()
                    }
                    if inFlight == 0 {
                        return nil
                    }
                    condition.wait()
                }
            }

            func requeueTemporary(_ item: (index: Int, shard: String, attempts: Int)) {
                condition.lock()
                inFlight = max(0, inFlight - 1)
                pending.insert(item, at: 0)
                condition.broadcast()
                condition.unlock()
            }

            func markDroppedAndRequeue(workerID: String, item: (index: Int, shard: String, attempts: Int), maxRetries: Int, reason: String) {
                condition.lock()
                inFlight = max(0, inFlight - 1)
                dropped.insert(workerID)
                if item.attempts < maxRetries {
                    // Re-queue unfinished shard at the front so surviving workers pick it up immediately.
                    pending.insert((item.index, item.shard, item.attempts), at: 0)
                } else {
                    results[item.index] = ShardResult(
                        index: item.index, shard: item.shard, workerID: workerID,
                        attempts: item.attempts, exitCode: 255, durationSeconds: 0,
                        stdout: "", stderr: "Shard exceeded retries after worker drops (\(reason))"
                    )
                }
                condition.broadcast()
                condition.unlock()
            }

            func recordCompletion(_ result: ShardResult, drop: Bool = false) {
                condition.lock()
                inFlight = max(0, inFlight - 1)
                if let wid = result.workerID {
                    used.insert(wid)
                    if drop { dropped.insert(wid) }
                }
                results[result.index] = result
                condition.broadcast()
                condition.unlock()
            }
        }

        let shared = SharedState(shards: request.shards)
        let group = DispatchGroup()

        for (worker, snapshot) in candidates {
            let lanes = max(1, FleetHeadroomScorer.fanoutConcurrency(for: snapshot))
            for _ in 0..<lanes {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    while let item = shared.popNextOrWait(forWorker: worker.id) {
                        guard let lease = coordinator.slots.acquire(workerID: worker.id, maxSlots: worker.clampedMaxSlots) else {
                            // Slot saturated temporarily — re-queue and yield lane to surviving lanes.
                            shared.requeueTemporary(item)
                            return
                        }
                        let template = worker.os == .windows ? (request.windowsWorkerCommand ?? request.workerCommand) : request.workerCommand
                        let cmd = substitutePlaceholders(template: template, shard: item.shard, index: item.index, os: worker.os)
                        let env = [
                            "CANTRIP_SHARD": item.shard,
                            "CANTRIP_SHARD_INDEX": "\(item.index)",
                            "CANTRIP_FLEET_WORKER": worker.id,
                        ]
                        let started = Date()
                        let out = executor(worker, cmd, env, request.shardTimeoutSeconds)
                        let duration = (Date().timeIntervalSince(started) * 1000).rounded() / 1000
                        lease.release()

                        let transportErr = out.transportError
                            ?? FleetTransportClassifier.transportFailureReason(worker: worker, exitCode: out.exitCode, stderr: out.stderr)
                        if let transportErr {
                            coordinator.markTransportFailure(workerID: worker.id, reason: transportErr)
                            guard out.notDispatched else {
                                shared.recordCompletion(ShardResult(
                                    index: item.index, shard: item.shard, workerID: worker.id, attempts: item.attempts + 1,
                                    exitCode: out.exitCode, durationSeconds: duration, stdout: String(out.stdout.suffix(4096)),
                                    stderr: String(out.stderr.suffix(4096)) + "\nRemote outcome unknown; not replayed.",
                                    route: out.route), drop: true)
                                return
                            }
                            shared.markDroppedAndRequeue(
                                workerID: worker.id,
                                item: (item.index, item.shard, item.attempts + 1),
                                maxRetries: max(1, request.maxShardRetries),
                                reason: transportErr
                            )
                            // Stop all lanes on this dropped worker; surviving workers drain its re-queued shards.
                            return
                        }

                        shared.recordCompletion(ShardResult(
                            index: item.index,
                            shard: item.shard,
                            workerID: worker.id,
                            attempts: item.attempts + 1,
                            exitCode: out.exitCode,
                            durationSeconds: duration,
                            stdout: String(out.stdout.suffix(4096)),
                            stderr: String(out.stderr.suffix(4096)),
                            route: out.route
                        ))
                    }
                }
            }
        }
        group.wait()

        // Any shards left unexecuted because EVERY worker dropped mid-batch are marked failed cleanly.
        let finalResults: [ShardResult] = (0..<request.shards.count).map { idx in
            if let done = shared.results[idx] { return done }
            return ShardResult(
                index: idx, shard: request.shards[idx], workerID: nil, attempts: 0, exitCode: 69,
                durationSeconds: 0, stdout: "", stderr: "All fleet workers dropped before shard could finish"
            )
        }
        let completed = finalResults.filter { $0.exitCode == 0 }.count
        let failed = finalResults.count - completed
        return Summary(
            succeeded: failed == 0,
            totalShards: finalResults.count,
            completedShards: completed,
            failedShards: failed,
            workersUsed: Array(shared.used).sorted(),
            droppedWorkers: Array(shared.dropped).sorted(),
            results: finalResults
        )
    }

    /// Substitutes `{shard}` strictly as a single-quoted literal and `{index}` as an integer.
    /// Raw unquoted shard interpolation is intentionally forbidden to prevent shell injection;
    /// scripts that need the unquoted string can read `$CANTRIP_SHARD` / `$env:CANTRIP_SHARD`.
    static func substitutePlaceholders(template: String, shard: String, index: Int, os: FleetWorkerConfig.OS) -> String {
        let quotedShard = os == .windows
            ? "'\(shard.replacingOccurrences(of: "'", with: "''"))'"
            : FleetRunEngine.posixSingleQuote(shard)
        return template
            .replacingOccurrences(of: "{shard}", with: quotedShard)
            .replacingOccurrences(of: "{index}", with: "\(index)")
    }
}

// MARK: - CLI Subcommand (`cantrip fleet status|pick|run|fanout`)

enum FleetCLI {
    static let usage = """
    Usage:
      cantrip fleet status [--refresh] [--json]
      cantrip fleet route ID [--via thunderbolt|ethernet|tailscale] [--refresh] [--json]
      cantrip fleet ssh ID [--via LINK] -- CMD [ARGS...]
      cantrip fleet scp|rsync ID [--via LINK] -- SOURCE DESTINATION  (one remote :path)
      cantrip fleet pick --cap CAP [--cap CAP ...] [--min-ram-gb N] [--min-disk-gb N] [--exclude ID ...] [--refresh] [--json]
      cantrip fleet run --cap CAP [--min-ram-gb N] [--min-disk-gb N] [--retries N] [--exclude ID ...] [--windows-cmd CMD] [--json] -- CMD [ARGS…]
      cantrip fleet fanout --cap CAP --shards JSON|@FILE --worker-cmd CMD [--windows-worker-cmd CMD] [--min-ram-gb N] [--min-disk-gb N] [--json]

    Worker inventory lives outside git at ~/.cache/Cantrip/fleet/workers.json.
    """

    static func main(_ arguments: [String], coordinator: FleetCoordinator = .shared) throws -> Int32 {
        let sub = arguments.first ?? "status"
        let rest = Array(arguments.dropFirst())
        switch sub {
        case "help", "-h", "--help":
            print(usage)
            return 0
        case "status":
            return try runStatus(rest, coordinator: coordinator)
        case "route", "ssh", "scp", "rsync":
            return try FleetRouteCLI.run(sub, rest, coordinator: coordinator)
        case "pick":
            return try runPick(rest, coordinator: coordinator)
        case "run":
            return try runExec(rest, coordinator: coordinator)
        case "fanout":
            return try runFanout(rest, coordinator: coordinator)
        default:
            throw CantripCLI.Failure(message: "Unknown fleet subcommand '\(sub)'.\n\(usage)", code: 64)
        }
    }

    private static func runStatus(_ args: [String], coordinator: FleetCoordinator) throws -> Int32 {
        let json = args.contains("--json")
        let refresh = args.contains("--refresh")
        let snap = coordinator.status(forceRefresh: refresh)
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(snap)
            print(String(data: data, encoding: .utf8) ?? "{}")
            return 0
        }
        print("Fleet (\(snap.onlineCount)/\(snap.totalCount) online):")
        for w in snap.workers {
            let slots = "\(w.activeSlots)/\(w.maxSlots)"
            let score = String(format: "%5.1f", w.headroomScore)
            let ram = String(format: "%.1f/%.1fG", w.freeRAMGB, w.totalRAMGB)
            let disk = String(format: "%.0fG", w.freeDiskGB)
            let cpu = String(format: "%.0f%% idle", w.cpuIdlePct)
            let note = w.note.map { " · \($0)" } ?? ""
            print("  \(w.id.padding(toLength: 10, withPad: " ", startingAt: 0)) [\(w.state.rawValue)]  score=\(score)  slots=\(slots)  RAM=\(ram)  disk=\(disk)  CPU=\(cpu) (\(w.cores)c)\(note)")
        }
        return 0
    }

    private static func runPick(_ args: [String], coordinator: FleetCoordinator) throws -> Int32 {
        var caps: [String] = []
        var minRAM: Double = 0
        var minDisk: Double = 0
        var exclude: Set<String> = []
        var json = false
        var refresh = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--cap":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--cap requires a value", code: 64) }
                caps.append(args[i])
            case "--min-ram-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-ram-gb requires a number", code: 64) }
                minRAM = v
            case "--min-disk-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-disk-gb requires a number", code: 64) }
                minDisk = v
            case "--exclude":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--exclude requires a worker id", code: 64) }
                exclude.insert(args[i])
            case "--json": json = true
            case "--refresh": refresh = true
            default:
                throw CantripCLI.Failure(message: "Unknown option '\(args[i])'", code: 64)
            }
            i += 1
        }
        guard !caps.isEmpty else {
            throw CantripCLI.Failure(message: "At least one --cap capability is required for `cantrip fleet pick`.", code: 64)
        }
        let ranked = coordinator.rankCandidates(FleetCoordinator.PickRequest(
            capabilities: caps, minRAMGB: minRAM, minDiskGB: minDisk, excludeIDs: exclude, forceRefresh: refresh
        ))
        guard let best = ranked.first?.snapshot else {
            throw CantripCLI.Failure(message: "No eligible online worker found for capabilities \(caps).", code: 69)
        }
        if json {
            let payload: [String: Any] = [
                "selected": best.id,
                "score": best.headroomScore,
                "candidates": ranked.map { [
                    "id": $0.snapshot.id,
                    "os": $0.snapshot.os.rawValue,
                    "transport": $0.snapshot.transport.rawValue,
                    "headroomScore": $0.snapshot.headroomScore,
                    "freeRAMGB": $0.snapshot.freeRAMGB,
                    "freeDiskGB": $0.snapshot.freeDiskGB,
                    "cpuIdlePct": $0.snapshot.cpuIdlePct,
                    "availableSlots": $0.snapshot.availableSlots,
                ] as [String: Any] },
            ]
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8) ?? "{}")
        } else {
            print(best.id)
        }
        return 0
    }

    private static func runExec(_ args: [String], coordinator: FleetCoordinator) throws -> Int32 {
        var caps: [String] = []
        var minRAM: Double = 0
        var minDisk: Double = 0
        var retries = 3
        var timeoutSeconds = FleetRunEngine.defaultRunTimeoutSeconds
        var exclude: Set<String> = []
        var windowsCmd: String?
        var json = false
        var cmdParts: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "--" {
                cmdParts = Array(args[(i + 1)...])
                break
            }
            switch args[i] {
            case "--cap":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--cap requires a value", code: 64) }
                caps.append(args[i])
            case "--min-ram-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-ram-gb requires a number", code: 64) }
                minRAM = v
            case "--min-disk-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-disk-gb requires a number", code: 64) }
                minDisk = v
            case "--retries":
                i += 1; guard i < args.count, let v = Int(args[i]) else { throw CantripCLI.Failure(message: "--retries requires an integer", code: 64) }
                retries = max(0, v)
            case "--timeout":
                i += 1; guard i < args.count, let v = Double(args[i]), v >= 1 else { throw CantripCLI.Failure(message: "--timeout requires seconds >= 1", code: 64) }
                timeoutSeconds = v
            case "--exclude":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--exclude requires a worker id", code: 64) }
                exclude.insert(args[i])
            case "--windows-cmd":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--windows-cmd requires a command", code: 64) }
                windowsCmd = args[i]
            case "--json": json = true
            default:
                throw CantripCLI.Failure(message: "Unknown option '\(args[i])' (put the command after `--`).", code: 64)
            }
            i += 1
        }
        guard !caps.isEmpty else {
            throw CantripCLI.Failure(message: "At least one --cap capability is required for `cantrip fleet run`.\n\(usage)", code: 64)
        }
        guard !cmdParts.isEmpty else {
            throw CantripCLI.Failure(message: "Provide a command after `--`.\n\(usage)", code: 64)
        }
        let command = cmdParts.count == 1 ? cmdParts[0] : cmdParts.map(FleetRunEngine.posixSingleQuote).joined(separator: " ")
        let result = FleetRunEngine.run(
            FleetRunEngine.Request(
                capabilities: caps,
                command: command,
                windowsCommand: windowsCmd,
                minRAMGB: minRAM,
                minDiskGB: minDisk,
                maxRetries: retries,
                timeoutSeconds: timeoutSeconds,
                excludeIDs: exclude
            ),
            coordinator: coordinator
        )
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(result)
            print(String(data: data, encoding: .utf8) ?? "{}")
        } else {
            if !result.stdout.isEmpty { FileHandle.standardOutput.write(Data(result.stdout.utf8)) }
            if !result.stderr.isEmpty { FileHandle.standardError.write(Data(result.stderr.utf8)) }
        }
        return result.exitCode
    }

    private static func runFanout(_ args: [String], coordinator: FleetCoordinator) throws -> Int32 {
        var caps: [String] = []
        var shardsArg: String?
        var workerCmd: String?
        var windowsWorkerCmd: String?
        var minRAM: Double = 0
        var minDisk: Double = 0
        var timeoutSeconds = FleetRunEngine.defaultFanoutShardTimeoutSeconds
        var exclude: Set<String> = []
        var json = false
        var i = 0
        while i < args.count {
            switch args[i] {
            case "--cap":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--cap requires a value", code: 64) }
                caps.append(args[i])
            case "--shards":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--shards requires JSON array or @file", code: 64) }
                shardsArg = args[i]
            case "--worker-cmd":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--worker-cmd requires a command template", code: 64) }
                workerCmd = args[i]
            case "--windows-worker-cmd":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--windows-worker-cmd requires a command template", code: 64) }
                windowsWorkerCmd = args[i]
            case "--min-ram-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-ram-gb requires a number", code: 64) }
                minRAM = v
            case "--min-disk-gb":
                i += 1; guard i < args.count, let v = Double(args[i]) else { throw CantripCLI.Failure(message: "--min-disk-gb requires a number", code: 64) }
                minDisk = v
            case "--timeout":
                i += 1; guard i < args.count, let v = Double(args[i]), v >= 1 else { throw CantripCLI.Failure(message: "--timeout requires seconds >= 1", code: 64) }
                timeoutSeconds = v
            case "--exclude":
                i += 1; guard i < args.count else { throw CantripCLI.Failure(message: "--exclude requires a worker id", code: 64) }
                exclude.insert(args[i])
            case "--json": json = true
            default:
                throw CantripCLI.Failure(message: "Unknown option '\(args[i])'", code: 64)
            }
            i += 1
        }
        guard !caps.isEmpty else {
            throw CantripCLI.Failure(message: "At least one --cap capability is required for `cantrip fleet fanout`.\n\(usage)", code: 64)
        }
        guard let shardsArg, let workerCmd else {
            throw CantripCLI.Failure(message: "--shards and --worker-cmd are required.\n\(usage)", code: 64)
        }
        guard !workerCmd.contains("{raw_shard}"), !(windowsWorkerCmd?.contains("{raw_shard}") ?? false) else {
            throw CantripCLI.Failure(message: "Unquoted `{raw_shard}` is disabled for shell safety; use `{shard}` or `$CANTRIP_SHARD`.", code: 64)
        }
        let rawData: Data
        if shardsArg.hasPrefix("@") {
            let path = String(shardsArg.dropFirst())
            rawData = try Data(contentsOf: URL(fileURLWithPath: path))
        } else {
            rawData = Data(shardsArg.utf8)
        }
        guard let parsed = try JSONSerialization.jsonObject(with: rawData) as? [Any] else {
            throw CantripCLI.Failure(message: "--shards must decode to a JSON array.", code: 64)
        }
        let shards: [String] = try parsed.map { item in
            if let s = item as? String { return s }
            let d = try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys])
            return String(data: d, encoding: .utf8) ?? ""
        }
        let summary = FleetFanoutEngine.fanout(
            FleetFanoutEngine.Request(
                capabilities: caps,
                shards: shards,
                workerCommand: workerCmd,
                windowsWorkerCommand: windowsWorkerCmd,
                minRAMGB: minRAM,
                minDiskGB: minDisk,
                shardTimeoutSeconds: timeoutSeconds,
                excludeIDs: exclude
            ),
            coordinator: coordinator
        )
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(summary)
            print(String(data: data, encoding: .utf8) ?? "{}")
        } else {
            print("Fanout: \(summary.completedShards)/\(summary.totalShards) succeeded across [\(summary.workersUsed.joined(separator: ", "))]"
                + (summary.droppedWorkers.isEmpty ? "" : " (dropped workers: \(summary.droppedWorkers.joined(separator: ", ")))"))
            for failure in summary.results where failure.exitCode != 0 {
                FileHandle.standardError.write(Data("Shard \(failure.index): \(failure.stderr)\n".utf8))
            }
        }
        return summary.succeeded ? 0 : 1
    }
}
