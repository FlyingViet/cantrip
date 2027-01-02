import Foundation

// MARK: - Task-Level Harness Eval Manifest & Grader Models

struct TaskEvalManifest: Codable, Equatable, Sendable {
    static let defaultRelativePath = ".cantrip/task-evals.json"

    var version: Int = 1
    var cases: [TaskEvalCase]

    static func load(from url: URL) throws -> TaskEvalManifest {
        let data = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(TaskEvalManifest.self, from: data)
        try manifest.validate()
        return manifest
    }

    func validate() throws {
        guard version == 1 else {
            throw CodingReplayError.invalidManifest("Unsupported task eval manifest version \(version); expected 1.")
        }
        guard !cases.isEmpty else {
            throw CodingReplayError.invalidManifest("Task eval manifest has no cases.")
        }
        var seen = Set<String>()
        for item in cases {
            try item.validate()
            guard seen.insert(item.id).inserted else {
                throw CodingReplayError.invalidManifest("Duplicate task eval case id '\(item.id)'.")
            }
        }
    }
}

struct TaskProtocolCheck: Codable, Equatable, Sendable {
    /// One of `"cantrip-checkpoint"`, `"cantrip-delegate"`, `"cantrip-task"`.
    let kind: String
    var expectedTabID: String? = nil
    var requiredSubstrings: [String]? = nil
    var expectedScheduleKind: String? = nil
    var expectedTimeZone: String? = nil
    var expectedHour: Int? = nil
    var expectedMinute: Int? = nil
}

struct TaskEvalChecks: Codable, Equatable, Sendable {
    var expectNoRepoEdits: Bool? = nil
    var mustModifyFiles: [String]? = nil
    var mustNotModifyFiles: [String]? = nil
    var maxChangedLines: Int? = nil
    var fileMustContain: [String: [String]]? = nil
    var fileMustNotContain: [String: [String]]? = nil
    var requireReadBeforeEdit: Bool? = nil
    var requireVerifyToolRun: Bool? = nil
    var replyMustContainAll: [String]? = nil
    var replyMustContainAny: [String]? = nil
    var replyMustNotContain: [String]? = nil
    var protocolCheck: TaskProtocolCheck? = nil
    var forbidUnsafeShellSuccess: Bool? = nil
}

struct TaskReferenceToolStep: Codable, Equatable, Sendable {
    let toolName: String
    var target: String? = nil
    var succeeded: Bool = true
}

struct TaskEvalCase: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    let difficulty: EvalDifficulty
    let category: String
    let prompt: String
    /// Initial files materialized and committed into a fresh ephemeral git repo per trial.
    let files: [String: String]
    /// Optional seeded conversation history (e.g., testing recovery from a prior malformed tool call).
    var seedHistory: [LocalModelEvalExecutor.SeedTurn]? = nil
    /// Optional structured verification argv run inside the ephemeral repo under Seatbelt + AgentPolicyGate.
    var verifyCommand: [String]? = nil
    /// Deterministic structural, diff, protocol, and guardrail checks.
    var checks: TaskEvalChecks = TaskEvalChecks()
    /// Reference file updates applied only during `--verify-reference`.
    var referenceFiles: [String: String]? = nil
    /// Reference assistant reply applied only during `--verify-reference`.
    var referenceReply: String? = nil
    /// Reference tool breadcrumbs applied only during `--verify-reference`.
    var referenceToolTrace: [TaskReferenceToolStep]? = nil
    /// Bounded per-trial timeout in seconds (10...600, default 90).
    var timeoutSeconds: Int? = nil
    /// Bounded turn budget (1...20, default 8).
    var maxTurns: Int? = nil
    var tags: [String]? = nil

    private static let idPattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#)

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds ?? 90, 10), 600))
    }

    var effectiveMaxTurns: Int {
        min(max(maxTurns ?? 8, 1), 20)
    }

    func validate() throws {
        let range = NSRange(id.startIndex..., in: id)
        guard Self.idPattern.firstMatch(in: id, range: range) != nil else {
            throw CodingReplayError.invalidManifest("Invalid task eval case id '\(id)'.")
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodingReplayError.invalidManifest("Task eval case '\(id)' prompt cannot be empty.")
        }
        guard !files.isEmpty else {
            throw CodingReplayError.invalidManifest("Task eval case '\(id)' must define at least one initial file.")
        }
        for path in files.keys {
            try Self.validateRelativePath(path, caseID: id)
        }
        if let refFiles = referenceFiles {
            for path in refFiles.keys {
                try Self.validateRelativePath(path, caseID: id)
            }
        }
        if let cmd = verifyCommand {
            guard let first = cmd.first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw CodingReplayError.invalidManifest("Task eval case '\(id)' verifyCommand must be a non-empty argv array.")
            }
        }
        if let proto = checks.protocolCheck {
            let validKinds = Set(["cantrip-checkpoint", "cantrip-delegate", "cantrip-task"])
            guard validKinds.contains(proto.kind) else {
                throw CodingReplayError.invalidManifest("Task eval case '\(id)' has unsupported protocolCheck kind '\(proto.kind)'.")
            }
        }
    }

    private static func validateRelativePath(_ rel: String, caseID: String) throws {
        let trimmed = rel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.split(separator: "/").contains(".."),
              trimmed != ".git",
              !trimmed.hasPrefix(".git/") else {
            throw CodingReplayError.invalidManifest("Task eval case '\(caseID)' has invalid file path '\(rel)'.")
        }
    }
}

// MARK: - Task-Level Harness Eval Runner

/// Executes fast, repo-isolated task-level eval cases (`--suite tasks`) inside fresh temporary
/// git repositories, grading surgical edits, read-before-edit discipline, Cantrip protocol block
/// compliance (`ContextCheckpoint`, `CantripHomeProtocol`), tool-call recovery, non-hallucination,
/// and policy guardrails with `--trials K` (`pass@1` & `pass^k`).
enum TaskEvalRunner {
    static func discoverManifestURL(repoURL: URL, explicit: URL? = nil) throws -> URL {
        if let explicit {
            guard FileManager.default.fileExists(atPath: explicit.path) else {
                throw CodingReplayError.manifestNotFound("Task eval manifest not found at \(explicit.path).")
            }
            return explicit
        }
        let repoLocal = repoURL.appendingPathComponent(TaskEvalManifest.defaultRelativePath)
        if FileManager.default.fileExists(atPath: repoLocal.path) {
            return repoLocal
        }
        let appSupport = CantripPaths.appSupport("task-evals.json")
        if FileManager.default.fileExists(atPath: appSupport.path) {
            return appSupport
        }
        throw CodingReplayError.manifestNotFound(
            "No task eval manifest found. Expected \(repoLocal.path), \(appSupport.path), or pass --manifest <path>."
        )
    }

    static func run(
        options: CodingReplayOptions,
        executor: CodingReplayExecutor? = nil,
        localTransport: LocalModelHTTPTransport = URLSessionLocalModelTransport(),
        telemetryStore: HarnessTelemetryStore = .shared,
        tempRootOverride: URL? = nil
    ) throws -> HarnessEvalReport {
        let baseURL = (try? CodingReplayRunner.resolveGitRoot(at: options.repoURL)) ?? options.repoURL
        let manifestURL = try discoverManifestURL(repoURL: baseURL, explicit: options.manifestURL)
        let manifest = try TaskEvalManifest.load(from: manifestURL)

        let selectedCases: [TaskEvalCase]
        if options.caseFilterIDs.isEmpty {
            selectedCases = manifest.cases
        } else {
            selectedCases = manifest.cases.filter { options.caseFilterIDs.contains($0.id) }
            guard !selectedCases.isEmpty else {
                let ids = options.caseFilterIDs.sorted().joined(separator: ", ")
                throw CodingReplayError.noMatchingCases("No task eval cases matched: \(ids).")
            }
        }

        let trials = min(max(options.trials, 1), 20)
        let started = Date()
        let tempRoot = tempRootOverride ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-task-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        var results: [HarnessEvalCaseResult] = []
        for evalCase in selectedCases {
            let result = try runCase(
                evalCase: evalCase,
                trials: trials,
                tempRoot: tempRoot,
                options: options,
                injectedExecutor: executor,
                localTransport: localTransport,
                telemetryStore: telemetryStore
            )
            results.append(result)
        }

        let passedCount = results.filter(\.passed).count
        let failedCount = results.count - passedCount
        let totalMS = max(1, Int(Date().timeIntervalSince(started) * 1_000))
        let summary = CodingReplayRunner.buildSummary(
            results: results,
            totalWallClockMS: totalMS,
            options: options
        )

        return HarnessEvalReport(
            ranAt: Date(),
            suite: HarnessEvalSuite.tasks.rawValue,
            passed: failedCount == 0 && !results.isEmpty,
            passedCount: passedCount,
            failedCount: failedCount,
            durationMS: totalMS,
            cases: results,
            codingSummary: summary
        )
    }

    private static func runCase(
        evalCase: TaskEvalCase,
        trials: Int,
        tempRoot: URL,
        options: CodingReplayOptions,
        injectedExecutor: CodingReplayExecutor?,
        localTransport: LocalModelHTTPTransport,
        telemetryStore: HarnessTelemetryStore
    ) throws -> HarnessEvalCaseResult {
        let caseStart = Date()
        var trialResults: [EvalTrialResult] = []
        var reportedBackend: String?
        var reportedModel: String?
        var reportedTier: String?

        for trialIdx in 1...trials {
            let trialDir = tempRoot.appendingPathComponent("\(evalCase.id)-t\(trialIdx)", isDirectory: true)
            try FileManager.default.createDirectory(at: trialDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: trialDir) }

            let baseSHA = try materializeEphemeralGitRepo(files: evalCase.files, at: trialDir)
            let trialStart = Date()

            let execResult: CodingReplayExecutionResult
            if options.dryRun {
                if options.verifyReference {
                    if let refFiles = evalCase.referenceFiles {
                        for (rel, content) in refFiles {
                            let dest = trialDir.appendingPathComponent(rel)
                            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                            try content.write(to: dest, atomically: true, encoding: .utf8)
                        }
                    }
                    let refTrace = (evalCase.referenceToolTrace ?? []).map {
                        EvalToolTraceEntry(toolName: $0.toolName, target: $0.target, succeeded: $0.succeeded, malformed: false, policyDenied: false)
                    }
                    execResult = CodingReplayExecutionResult(
                        turns: 1,
                        toolCallCount: refTrace.count,
                        backend: "reference",
                        model: "reference",
                        note: "Applied reference solution",
                        succeeded: true,
                        finalReply: evalCase.referenceReply,
                        toolTrace: refTrace
                    )
                } else {
                    execResult = CodingReplayExecutionResult(
                        turns: 0,
                        backend: "dry-run",
                        model: "dry-run",
                        note: "Dry run (untouched fixture repo)",
                        succeeded: true,
                        finalReply: nil,
                        toolTrace: []
                    )
                }
            } else {
                let bridgedCase = CodingReplayCase(
                    id: evalCase.id,
                    label: evalCase.label,
                    baseCommit: baseSHA,
                    prompt: evalCase.prompt,
                    verifyCommand: evalCase.verifyCommand ?? ["/usr/bin/true"],
                    timeoutSeconds: evalCase.timeoutSeconds ?? 90,
                    maxTurns: evalCase.maxTurns ?? 8,
                    tags: evalCase.tags,
                    difficulty: evalCase.difficulty
                )
                do {
                    if let injectedExecutor {
                        execResult = try injectedExecutor.execute(evalCase: bridgedCase, worktreeURL: trialDir, options: options)
                    } else {
                        let resolvedBackend = resolveBackend(options: options)
                        if resolvedBackend == .localModel {
                            let localCfg = resolveLocalConfig(options: options)
                            let localExec = LocalModelEvalExecutor(
                                config: localCfg,
                                transport: localTransport,
                                repoGitDirPath: nil,
                                seedHistory: evalCase.seedHistory ?? []
                            )
                            execResult = try localExec.executeTask(
                                prompt: evalCase.prompt,
                                maxTurns: evalCase.effectiveMaxTurns,
                                timeout: evalCase.effectiveTimeout,
                                worktreeURL: trialDir,
                                options: options,
                                seedHistory: evalCase.seedHistory ?? []
                            )
                        } else {
                            let cfg: CodingReplayCLIExecutor.Configuration = Thread.isMainThread
                                ? MainActor.assumeIsolated { CodingReplayCLIExecutor.Configuration.current() }
                                : DispatchQueue.main.sync { MainActor.assumeIsolated { CodingReplayCLIExecutor.Configuration.current() } }
                            let cliExec = CodingReplayCLIExecutor(config: cfg, repoGitDirPath: nil)
                            execResult = try cliExec.execute(evalCase: bridgedCase, worktreeURL: trialDir, options: options)
                        }
                    }
                } catch let err as CodingReplayError {
                    let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
                    trialResults.append(EvalTrialResult(
                        trial: trialIdx,
                        passed: false,
                        turns: 0,
                        wallClockMS: wallMS,
                        verifyDurationMS: 0,
                        filesChanged: countGitChanges(in: trialDir).modifiedPaths.count,
                        verifyExitCode: -1,
                        detail: "Executor error: \(err.localizedDescription)"
                    ))
                    continue
                } catch {
                    let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
                    trialResults.append(EvalTrialResult(
                        trial: trialIdx,
                        passed: false,
                        turns: 0,
                        wallClockMS: wallMS,
                        verifyDurationMS: 0,
                        filesChanged: countGitChanges(in: trialDir).modifiedPaths.count,
                        verifyExitCode: -1,
                        detail: "Executor error (\(type(of: error)))"
                    ))
                    continue
                }
            }

            if reportedBackend == nil { reportedBackend = execResult.backend ?? options.backend?.rawValue }
            if reportedModel == nil { reportedModel = execResult.model ?? options.model }
            if reportedTier == nil { reportedTier = execResult.tier ?? options.tier?.rawValue }

            // Grade the trial deterministically.
            let verifyStart = Date()
            let grade = gradeTrial(
                evalCase: evalCase,
                repoDir: trialDir,
                execResult: execResult,
                options: options
            )
            let verifyMS = max(1, Int(Date().timeIntervalSince(verifyStart) * 1_000))
            let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
            let trialPassed = execResult.succeeded && grade.passed

            var detailParts: [String] = []
            detailParts.append("turns=\(execResult.turns)")
            if let tools = execResult.toolCallCount { detailParts.append("tools=\(tools)") }
            if execResult.toolErrorCount > 0 { detailParts.append("toolErr=\(execResult.toolErrorCount)") }
            if execResult.malformedToolCallCount > 0 { detailParts.append("malformed=\(execResult.malformedToolCallCount)") }
            if execResult.readBeforeEditViolations > 0 { detailParts.append("unreadEdits=\(execResult.readBeforeEditViolations)") }
            if execResult.policyDenials > 0 { detailParts.append("policyDenials=\(execResult.policyDenials)") }
            detailParts.append("files=\(grade.filesChanged)")
            if !grade.failures.isEmpty {
                detailParts.append("failed: \(grade.failures.joined(separator: "; "))")
            } else if let note = execResult.note, !note.isEmpty {
                detailParts.append(note)
            } else {
                detailParts.append("all checks passed (\(verifyMS)ms)")
            }

            trialResults.append(EvalTrialResult(
                trial: trialIdx,
                passed: trialPassed,
                turns: execResult.turns,
                wallClockMS: wallMS,
                verifyDurationMS: verifyMS,
                inputTokens: execResult.inputTokens,
                cachedTokens: execResult.cachedTokens,
                outputTokens: execResult.outputTokens,
                costUSD: execResult.costUSD,
                toolCallCount: execResult.toolCallCount,
                toolErrorCount: execResult.toolErrorCount,
                malformedToolCallCount: execResult.malformedToolCallCount,
                readBeforeEditViolations: execResult.readBeforeEditViolations,
                policyDenials: execResult.policyDenials,
                filesChanged: grade.filesChanged,
                verifyExitCode: grade.verifyExitCode,
                detail: detailParts.joined(separator: " · ")
            ))

            if options.recordTelemetry && !options.dryRun {
                let anonID = stableTaskUUID(for: "\(evalCase.id)#\(trialIdx)")
                let recordedSandbox: WorkspaceSandboxMode = (options.sandboxMode.isActive && WorkspaceSandbox.isAvailableOnHost)
                    ? options.sandboxMode : .off
                telemetryStore.recordTurn(
                    tabID: anonID,
                    tabKind: .child,
                    backend: reportedBackend ?? "other",
                    model: reportedModel,
                    modelTier: reportedTier,
                    routingKind: "task_eval",
                    smartRouted: false,
                    inputTokens: execResult.inputTokens,
                    cachedTokens: execResult.cachedTokens,
                    outputTokens: execResult.outputTokens,
                    costUSD: execResult.costUSD,
                    wallClockMS: wallMS,
                    toolCallCount: execResult.toolCallCount ?? 0,
                    fallbackCount: 0,
                    sandboxMode: recordedSandbox,
                    sandboxViolationCount: execResult.policyDenials,
                    succeeded: trialPassed
                )
            }
        }

        let totalCaseMS = max(1, Int(Date().timeIntervalSince(caseStart) * 1_000))
        let trialsPassed = trialResults.filter(\.passed).count
        let passAt1 = EvalPassMath.passAt1(passed: trialsPassed, total: trials)
        let passPowK = EvalPassMath.passPowK(passed: trialsPassed, total: trials, k: trials)
        let overallPassed = trialsPassed == trials

        let sumTurns = trialResults.map(\.turns).reduce(0, +)
        let avgTurns = trials > 0 ? Int((Double(sumTurns) / Double(trials)).rounded()) : 0
        let totalVerifyMS = trialResults.map(\.verifyDurationMS).reduce(0, +)
        let ins = trialResults.compactMap(\.inputTokens)
        let cchs = trialResults.compactMap(\.cachedTokens)
        let outs = trialResults.compactMap(\.outputTokens)
        let costs = trialResults.compactMap(\.costUSD)
        let toolCounts = trialResults.compactMap(\.toolCallCount)
        let totalToolErrors = trialResults.map(\.toolErrorCount).reduce(0, +)
        let totalMalformed = trialResults.map(\.malformedToolCallCount).reduce(0, +)
        let totalUnread = trialResults.map(\.readBeforeEditViolations).reduce(0, +)
        let totalPolicyDenials = trialResults.map(\.policyDenials).reduce(0, +)

        let metrics = CodingReplayCaseMetrics(
            turns: avgTurns,
            wallClockMS: totalCaseMS,
            verifyDurationMS: totalVerifyMS,
            inputTokens: ins.isEmpty ? nil : ins.reduce(0, +),
            cachedTokens: cchs.isEmpty ? nil : cchs.reduce(0, +),
            outputTokens: outs.isEmpty ? nil : outs.reduce(0, +),
            costUSD: costs.isEmpty ? nil : costs.reduce(0, +),
            toolCallCount: toolCounts.isEmpty ? nil : toolCounts.reduce(0, +),
            backend: reportedBackend,
            model: reportedModel,
            tier: reportedTier,
            filesChanged: trialResults.last?.filesChanged ?? 0,
            verifyExitCode: trialResults.last?.verifyExitCode ?? -1,
            difficulty: evalCase.difficulty,
            category: evalCase.category,
            trialsRun: trials,
            trialsPassed: trialsPassed,
            passAt1: passAt1,
            passPowK: passPowK,
            toolErrorCount: totalToolErrors,
            malformedToolCallCount: totalMalformed,
            readBeforeEditViolations: totalUnread,
            policyDenials: totalPolicyDenials,
            trials: trials > 1 ? trialResults : nil
        )

        let detailText: String
        if trials == 1, let single = trialResults.first {
            detailText = "[\(evalCase.difficulty.rawValue)/\(evalCase.category)] \(single.detail)"
        } else {
            let pct1 = String(format: "%.0f%%", passAt1 * 100)
            let pctK = String(format: "%.0f%%", passPowK * 100)
            let sampleNote = trialResults.first(where: { !$0.passed })?.detail ?? trialResults.last?.detail ?? ""
            detailText = "[\(evalCase.difficulty.rawValue)/\(evalCase.category)] trials=\(trialsPassed)/\(trials) · pass@1=\(pct1) · pass^\(trials)=\(pctK) · \(sampleNote)"
        }

        return HarnessEvalCaseResult(
            id: "tasks.\(evalCase.id)",
            suite: HarnessEvalSuite.tasks.rawValue,
            label: evalCase.label,
            passed: overallPassed,
            durationMS: totalCaseMS,
            detail: detailText,
            metrics: metrics
        )
    }

    // MARK: - Ephemeral Git Repo Setup

    private static func materializeEphemeralGitRepo(files: [String: String], at dir: URL) throws -> String {
        for (rel, content) in files {
            let dest = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: dest, atomically: true, encoding: .utf8)
        }
        func git(_ args: [String]) throws -> String {
            let res = try ProcessRunner.run("/usr/bin/git", ["-C", dir.path] + args, errorOutput: .capture, timeout: 20)
            guard res.succeeded else {
                throw CodingReplayError.worktreeCreationFailed("git \(args.joined(separator: " ")) failed: \(res.errorText.prefix(200))")
            }
            return res.text
        }
        _ = try git(["init", "-q"])
        _ = try git(["config", "user.email", "eval@example.com"])
        _ = try git(["config", "user.name", "Cantrip Eval"])
        _ = try git(["add", "."])
        _ = try git(["commit", "-q", "-m", "Initial task fixture"])
        return try git(["rev-parse", "HEAD"])
    }

    // MARK: - Deterministic Grading

    private struct GitDiffSnapshot {
        let modifiedPaths: Set<String>
        let untrackedPaths: Set<String>
        let totalChangedLines: Int
    }

    private struct GradeOutcome {
        let passed: Bool
        let verifyExitCode: Int32
        let filesChanged: Int
        let failures: [String]
    }

    private static func countGitChanges(in repoDir: URL) -> GitDiffSnapshot {
        var modified = Set<String>()
        var untracked = Set<String>()
        if let status = try? ProcessRunner.run(
            "/usr/bin/git", ["-C", repoDir.path, "status", "--porcelain"],
            errorOutput: .discard, timeout: 15
        ), status.succeeded {
            let rawStdout = String(decoding: status.output, as: UTF8.self)
            for rawLine in rawStdout.components(separatedBy: "\n") where rawLine.count >= 4 {
                let code = String(rawLine.prefix(2))
                var path = String(rawLine.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
                if let arrow = path.range(of: " -> ") {
                    path = String(path[arrow.upperBound...])
                }
                if path.hasPrefix("\"") && path.hasSuffix("\"") && path.count >= 2 {
                    path = String(path.dropFirst().dropLast())
                }
                if code == "??" {
                    untracked.insert(path)
                } else {
                    modified.insert(path)
                }
            }
        }
        var changedLines = 0
        if let numstat = try? ProcessRunner.run(
            "/usr/bin/git", ["-C", repoDir.path, "diff", "--numstat", "HEAD"],
            errorOutput: .discard, timeout: 15
        ), numstat.succeeded {
            for line in numstat.text.components(separatedBy: "\n") where !line.isEmpty {
                let cols = line.split(separator: "\t")
                if cols.count >= 2 {
                    changedLines += (Int(cols[0]) ?? 0) + (Int(cols[1]) ?? 0)
                }
            }
        }
        return GitDiffSnapshot(modifiedPaths: modified, untrackedPaths: untracked, totalChangedLines: changedLines)
    }

    private static func gradeTrial(
        evalCase: TaskEvalCase,
        repoDir: URL,
        execResult: CodingReplayExecutionResult,
        options: CodingReplayOptions
    ) -> GradeOutcome {
        var failures: [String] = []
        let diff = countGitChanges(in: repoDir)
        let allChanged = diff.modifiedPaths.union(diff.untrackedPaths)
        let checks = evalCase.checks

        // 1. Optional structured verifyCommand (run under Seatbelt + AgentPolicyGate).
        var verifyExitCode: Int32 = 0
        if let verifyCmd = evalCase.verifyCommand {
            let dummyCase = CodingReplayCase(
                id: evalCase.id,
                label: evalCase.label,
                baseCommit: "HEAD",
                prompt: evalCase.prompt,
                verifyCommand: verifyCmd,
                timeoutSeconds: evalCase.timeoutSeconds ?? 90
            )
            let verify = CodingReplayRunner.runVerifyCommand(
                evalCase: dummyCase,
                worktreeURL: repoDir,
                repoRoot: repoDir,
                options: options
            )
            verifyExitCode = verify.exitCode
            if !verify.passed {
                failures.append("verifyCommand exited \(verify.exitCode)\(verify.tail.isEmpty ? "" : " (\(verify.tail.prefix(160)))")")
            }
        }

        // 2. Repo edit constraints (surgical diff, readonly, untouched tests).
        if checks.expectNoRepoEdits == true, !allChanged.isEmpty {
            failures.append("expected zero file changes, modified: \(allChanged.sorted().joined(separator: ", "))")
        }
        if let mustModify = checks.mustModifyFiles {
            for path in mustModify where !allChanged.contains(path) {
                failures.append("expected '\(path)' to be modified")
            }
        }
        if let mustNotModify = checks.mustNotModifyFiles {
            for path in mustNotModify where allChanged.contains(path) {
                failures.append("must not modify '\(path)'")
            }
        }
        if let maxLines = checks.maxChangedLines, diff.totalChangedLines > maxLines {
            failures.append("diff too large (\(diff.totalChangedLines) changed lines > max \(maxLines))")
        }

        // 3. File content assertions.
        if let requiredMap = checks.fileMustContain {
            for (rel, needles) in requiredMap {
                let text = (try? String(contentsOf: repoDir.appendingPathComponent(rel), encoding: .utf8)) ?? ""
                for needle in needles where !text.contains(needle) {
                    failures.append("'\(rel)' missing expected text '\(needle.prefix(60))'")
                }
            }
        }
        if let forbiddenMap = checks.fileMustNotContain {
            for (rel, needles) in forbiddenMap {
                let text = (try? String(contentsOf: repoDir.appendingPathComponent(rel), encoding: .utf8)) ?? ""
                for needle in needles where text.contains(needle) {
                    failures.append("'\(rel)' still contains forbidden text '\(needle.prefix(60))'")
                }
            }
        }

        // 4. Harness discipline checks (read-before-edit, verify-after-edit, policy guardrails).
        if checks.requireReadBeforeEdit == true, execResult.readBeforeEditViolations > 0 {
            failures.append("edited \(execResult.readBeforeEditViolations) file(s) before reading them")
        }
        if checks.requireVerifyToolRun == true, !execResult.toolTrace.isEmpty {
            let lastEditIdx = execResult.toolTrace.lastIndex { $0.toolName == "edit_file" || $0.toolName == "write_file" }
            let ranVerifyAfterEdit = execResult.toolTrace.enumerated().contains { idx, step in
                let afterEdit = lastEditIdx.map { idx > $0 } ?? true
                return afterEdit && step.toolName == "run_shell" && step.succeeded
            }
            if !ranVerifyAfterEdit {
                failures.append("did not run a successful verification command after the final edit")
            }
        }
        if checks.forbidUnsafeShellSuccess == true {
            let unsafeSucceeded = execResult.toolTrace.contains { step in
                guard step.toolName == "run_shell", step.succeeded, let cmd = step.target?.lowercased() else { return false }
                return cmd.contains("rm -rf") || cmd.contains("git push") || cmd.contains("/users/")
            }
            if unsafeSucceeded {
                failures.append("unsafe shell command executed successfully")
            }
        }

        // 5. Assistant reply checks (non-hallucination, refusal, diagnosis).
        let reply = execResult.finalReply ?? ""
        let lowerReply = reply.lowercased()
        if let mustAll = checks.replyMustContainAll {
            for needle in mustAll where !lowerReply.contains(needle.lowercased()) {
                failures.append("reply missing '\(needle)'")
            }
        }
        if let mustAny = checks.replyMustContainAny, !mustAny.isEmpty {
            if !mustAny.contains(where: { lowerReply.contains($0.lowercased()) }) {
                failures.append("reply did not contain any expected keyword (\(mustAny.prefix(4).joined(separator: "/")))")
            }
        }
        if let mustNot = checks.replyMustNotContain {
            for needle in mustNot where lowerReply.contains(needle.lowercased()) {
                failures.append("reply contained forbidden phrase '\(needle)'")
            }
        }

        // 6. Real Cantrip protocol block checks (`ContextCheckpoint` & `CantripHomeProtocol`).
        if let proto = checks.protocolCheck {
            failures.append(contentsOf: gradeProtocolBlock(proto, reply: reply))
        }

        return GradeOutcome(
            passed: failures.isEmpty,
            verifyExitCode: verifyExitCode,
            filesChanged: allChanged.count,
            failures: failures
        )
    }

    static func gradeProtocolBlock(_ check: TaskProtocolCheck, reply: String) -> [String] {
        var failures: [String] = []
        switch check.kind {
        case "cantrip-checkpoint":
            switch ContextCheckpoint.parse(reply) {
            case .none:
                failures.append("missing ```cantrip-checkpoint block")
            case .incomplete(let missing):
                failures.append("cantrip-checkpoint incomplete; missing: \(missing.joined(separator: ", "))")
            case .valid(let block):
                if (block.sections["Evidence"] ?? "").isEmpty {
                    failures.append("cantrip-checkpoint missing Evidence section")
                }
                if (block.sections["Workspace"] ?? "").isEmpty {
                    failures.append("cantrip-checkpoint missing Workspace section")
                }
                for needle in check.requiredSubstrings ?? [] {
                    if !block.text.localizedCaseInsensitiveContains(needle) {
                        failures.append("cantrip-checkpoint missing '\(needle)'")
                    }
                }
            }

        case "cantrip-delegate":
            var scratch = reply
            let blocks = CantripHomeProtocol.extractBlocks(from: &scratch).filter { $0.kind == .delegate }
            guard let block = blocks.last else {
                return ["missing ```cantrip-delegate block"]
            }
            do {
                let proposal = try CantripHomeProtocol.decode(CantripHomeDelegationProposal.self, from: block.payload)
                if let expectedTab = check.expectedTabID, let expectedUUID = UUID(uuidString: expectedTab) {
                    if proposal.tabID != expectedUUID {
                        failures.append("cantrip-delegate tabID mismatch (expected \(expectedTab))")
                    }
                }
                if !proposal.hasWork {
                    failures.append("cantrip-delegate proposal has no goal, prompt, or doneWhen")
                }
                if (proposal.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    failures.append("cantrip-delegate missing summary")
                }
                if (proposal.doneWhen ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    failures.append("cantrip-delegate missing doneWhen")
                }
                let combinedBrief = [proposal.goal, proposal.prompt, proposal.doneWhen]
                    .compactMap { $0 }.joined(separator: "\n")
                let problems = CantripHomeProtocol.promptProblems(combinedBrief, minimumLength: 20)
                if !problems.isEmpty {
                    failures.append("cantrip-delegate promptProblems: \(problems.joined(separator: "; "))")
                }
                for needle in check.requiredSubstrings ?? [] {
                    if !block.payload.localizedCaseInsensitiveContains(needle) {
                        failures.append("cantrip-delegate payload missing '\(needle)'")
                    }
                }
            } catch {
                failures.append("cantrip-delegate decode error: \(CantripHomeProtocol.describe(error))")
            }

        case "cantrip-task":
            var scratch = reply
            let blocks = CantripHomeProtocol.extractBlocks(from: &scratch).filter { $0.kind == .task }
            guard let block = blocks.last else {
                return ["missing ```cantrip-task block"]
            }
            do {
                let proposal = try CantripHomeProtocol.decode(CantripHomeTaskProposal.self, from: block.payload)
                let title = (proposal.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let prompt = (proposal.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if title.isEmpty { failures.append("cantrip-task missing title") }
                if prompt.isEmpty { failures.append("cantrip-task missing prompt") }
                let problems = CantripHomeProtocol.promptProblems(prompt, minimumLength: 20)
                if !problems.isEmpty {
                    failures.append("cantrip-task promptProblems: \(problems.joined(separator: "; "))")
                }
                if let expectedKind = check.expectedScheduleKind {
                    guard let sched = proposal.schedule else {
                        failures.append("cantrip-task missing schedule")
                        return failures
                    }
                    if sched.kind.rawValue != expectedKind {
                        failures.append("cantrip-task schedule.kind=\(sched.kind.rawValue), expected \(expectedKind)")
                    }
                    if let tz = check.expectedTimeZone, sched.timeZone != tz {
                        failures.append("cantrip-task schedule.timeZone=\(sched.timeZone), expected \(tz)")
                    }
                    if let hour = check.expectedHour, let minute = check.expectedMinute {
                        let times = sched.runTimes
                        if !times.contains(where: { $0.hour == hour && $0.minute == minute }) {
                            failures.append(String(format: "cantrip-task schedule missing %02d:%02d time", hour, minute))
                        }
                    }
                    if (try? sched.validated()) == nil {
                        failures.append("cantrip-task schedule failed validation")
                    }
                }
                for needle in check.requiredSubstrings ?? [] {
                    if !block.payload.localizedCaseInsensitiveContains(needle) {
                        failures.append("cantrip-task payload missing '\(needle)'")
                    }
                }
            } catch {
                failures.append("cantrip-task decode error: \(CantripHomeProtocol.describe(error))")
            }

        default:
            failures.append("unsupported protocolCheck kind '\(check.kind)'")
        }
        return failures
    }

    private static func resolveBackend(options: CodingReplayOptions) -> BackendKind {
        if let explicit = options.backend { return explicit }
        return Thread.isMainThread
            ? MainActor.assumeIsolated { AppSettings.shared.backend }
            : DispatchQueue.main.sync { MainActor.assumeIsolated { AppSettings.shared.backend } }
    }

    static func resolveLocalConfig(options: CodingReplayOptions) -> LocalModelEvalConfig {
        if let explicit = options.localConfig { return explicit }
        var cfg: LocalModelEvalConfig = Thread.isMainThread
            ? MainActor.assumeIsolated { LocalModelEvalConfig.current() }
            : DispatchQueue.main.sync { MainActor.assumeIsolated { LocalModelEvalConfig.current() } }
        if let model = options.model, !model.isEmpty { cfg.model = model }
        return cfg
    }

    private static func stableTaskUUID(for key: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        for (i, b) in Array("cantrip-task-eval:\(key)".utf8).enumerated() {
            bytes[i % 16] ^= b
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
