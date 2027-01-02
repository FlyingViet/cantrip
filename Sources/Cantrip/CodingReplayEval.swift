import CryptoKit
import Foundation

// MARK: - Coding Regression Replay Manifest & Metrics

/// Local manifest of real past repository bugfix/feature cases replayed in clean ephemeral git
/// worktrees by `cantrip eval run --suite coding`.
struct CodingReplayManifest: Codable, Equatable, Sendable {
    static let defaultRelativePath = ".cantrip/coding-evals.json"

    var version: Int = 1
    var cases: [CodingReplayCase]

    static func load(from url: URL) throws -> CodingReplayManifest {
        let data = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(CodingReplayManifest.self, from: data)
        try manifest.validate()
        return manifest
    }

    func validate() throws {
        guard version == 1 else {
            throw CodingReplayError.invalidManifest("Unsupported coding eval manifest version \(version); expected 1.")
        }
        guard !cases.isEmpty else {
            throw CodingReplayError.invalidManifest("Coding eval manifest has no cases.")
        }
        var seen = Set<String>()
        for item in cases {
            try item.validate()
            guard seen.insert(item.id).inserted else {
                throw CodingReplayError.invalidManifest("Duplicate coding eval case id '\(item.id)'.")
            }
        }
    }
}

struct CodingReplayCase: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    /// Git commit SHA or ref checked out into a clean detached ephemeral worktree.
    let baseCommit: String
    /// Coding task prompt given to the agent inside the isolated worktree.
    let prompt: String
    /// Structured verification argv (never shell-interpolated). Element 0 is resolved via ToolPath if relative.
    let verifyCommand: [String]
    /// Optional repo-relative subdirectory for `verifyCommand` (defaults to worktree root).
    var verifyCwd: String? = nil
    /// Bounded total per-case timeout in seconds (10...1800, default 300).
    var timeoutSeconds: Int? = nil
    /// Bounded agent turn budget (1...30, default 8).
    var maxTurns: Int? = nil
    var tags: [String]? = nil
    /// Optional expected tier hint (`fast`, `standard`, `deep`).
    var expectedTier: String? = nil
    /// Optional known-good fix commit SHA used only when `--verify-reference` validates the manifest itself.
    var referenceCommit: String? = nil
    /// Optional difficulty tier (`easy`, `medium`, `hard`) for stratified pass-rate reporting.
    var difficulty: EvalDifficulty? = nil
    /// Optional repo-relative test file paths from `referenceCommit` applied before grading so
    /// newly-added regression tests grade the model's fix accurately without leaking the solution.
    var testPaths: [String]? = nil

    private static let idPattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#)

    var effectiveTimeout: TimeInterval {
        TimeInterval(min(max(timeoutSeconds ?? 300, 10), 1_800))
    }

    var effectiveMaxTurns: Int {
        min(max(maxTurns ?? 8, 1), 30)
    }

    func validate() throws {
        let range = NSRange(id.startIndex..., in: id)
        guard Self.idPattern.firstMatch(in: id, range: range) != nil else {
            throw CodingReplayError.invalidManifest("Invalid case id '\(id)' (must match [A-Za-z0-9][A-Za-z0-9._-]{0,63}).")
        }
        let trimmedCommit = baseCommit.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommit.isEmpty,
              !trimmedCommit.hasPrefix("-"),
              trimmedCommit.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              trimmedCommit.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CodingReplayError.invalidManifest("Case '\(id)' has an invalid baseCommit '\(baseCommit)'.")
        }
        if let ref = referenceCommit {
            let trimmedRef = ref.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedRef.isEmpty,
                  !trimmedRef.hasPrefix("-"),
                  trimmedRef.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                  trimmedRef.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw CodingReplayError.invalidManifest("Case '\(id)' has an invalid referenceCommit '\(ref)'.")
            }
        }
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodingReplayError.invalidManifest("Case '\(id)' prompt cannot be empty.")
        }
        guard let first = verifyCommand.first, !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodingReplayError.invalidManifest("Case '\(id)' verifyCommand must be a non-empty argv array.")
        }
        if let cwd = verifyCwd {
            let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCwd.hasPrefix("/"),
                  !trimmedCwd.split(separator: "/").contains("..") else {
                throw CodingReplayError.invalidManifest("Case '\(id)' verifyCwd must stay inside the worktree.")
            }
        }
        if let paths = testPaths {
            for rel in paths {
                let trimmedPath = rel.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedPath.isEmpty,
                      !trimmedPath.hasPrefix("/"),
                      !trimmedPath.hasPrefix("-"),
                      !trimmedPath.split(separator: "/").contains(".."),
                      trimmedPath.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw CodingReplayError.invalidManifest("Case '\(id)' has invalid testPath '\(rel)'.")
                }
            }
        }
    }
}

struct CodingReplayCaseMetrics: Codable, Equatable, Sendable {
    let turns: Int
    let wallClockMS: Int
    let verifyDurationMS: Int
    let inputTokens: Int?
    let cachedTokens: Int?
    let outputTokens: Int?
    let costUSD: Double?
    let toolCallCount: Int?
    let backend: String?
    let model: String?
    let tier: String?
    let filesChanged: Int
    let verifyExitCode: Int32
    var difficulty: EvalDifficulty? = nil
    var category: String? = nil
    var trialsRun: Int? = nil
    var trialsPassed: Int? = nil
    var passAt1: Double? = nil
    var passPowK: Double? = nil
    var toolErrorCount: Int? = nil
    var malformedToolCallCount: Int? = nil
    var readBeforeEditViolations: Int? = nil
    var policyDenials: Int? = nil
    var trials: [EvalTrialResult]? = nil
}

struct CodingReplaySummary: Codable, Equatable, Sendable {
    let passRate: Double
    let avgTurnsToDone: Double?
    let totalWallClockMS: Int
    let medianWallClockMS: Int?
    let totalInputTokens: Int?
    let totalCachedTokens: Int?
    let totalOutputTokens: Int?
    let cacheHitRate: Double?
    let totalCostUSD: Double?
    let costPerSolvedCaseUSD: Double?
    let backend: String?
    let model: String?
    let tier: String?
    let dryRun: Bool
    var runID: String? = nil
    var trials: Int? = nil
    var passAt1: Double? = nil
    var passPowK: Double? = nil
    var totalToolCalls: Int? = nil
    var avgToolCallsPerCase: Double? = nil
    var totalToolErrors: Int? = nil
    var totalMalformedToolCalls: Int? = nil
    var toolErrorRate: Double? = nil
    var malformedToolCallRate: Double? = nil
    var totalReadBeforeEditViolations: Int? = nil
    var totalPolicyDenials: Int? = nil
    var perDifficultyPassRate: [String: Double]? = nil
    var sampling: EvalSamplingConfig? = nil
}

struct CodingReplayOptions: Equatable, Sendable {
    var repoURL: URL
    var manifestURL: URL? = nil
    var caseFilterIDs: Set<String> = []
    var backend: BackendKind? = nil
    var model: String? = nil
    var effort: String? = nil
    var tier: ModelTier? = nil
    /// Skips invoking an LLM backend; checks out each worktree and runs `verifyCommand` only.
    var dryRun: Bool = false
    /// In dry-run mode, applies `referenceCommit` diff against `baseCommit` before running `verifyCommand`.
    var verifyReference: Bool = false
    /// Records anonymized turn rows (zero prompt/path/repo text) into `HarnessTelemetryStore` for live runs.
    var recordTelemetry: Bool = true
    /// Kernel Seatbelt sandbox confinement applied to coding replay agents and verification commands.
    /// Defaults to `.workspaceWrite` so ephemeral worktree runs cannot write outside the worktree or inherit secret env vars.
    var sandboxMode: WorkspaceSandboxMode = .workspaceWrite
    /// Enforces `AgentPolicyGate` on verification commands before execution.
    var enforcePolicy: Bool = true
    /// Number of independent trials per case for `pass@1` and `pass^k` consistency scoring (1...20).
    var trials: Int = 1
    /// Optional local OpenAI-compatible model endpoint and sampling overrides (`--backend local`).
    var localConfig: LocalModelEvalConfig? = nil
    /// Persist timestamped run report under `~/.cache/Cantrip/eval-runs/` for `cantrip eval list` / `compare`.
    var archiveRun: Bool = true

    static func isValidModelOrEffortToken(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80, !trimmed.hasPrefix("-") else { return false }
        return trimmed.range(
            of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]*(\[[0-9a-z]+\])?$"#,
            options: .regularExpression
        ) != nil
    }

    static func parseBackend(_ raw: String) -> BackendKind? {
        if let exact = BackendKind(rawValue: raw) { return exact }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "copilot": return .copilot
        case "claude", "claude-code", "claudecode": return .claudeCode
        case "codex": return .codex
        case "antigravity", "agy": return .antigravity
        case "acp", "copilot-remote", "copilotremote": return .copilotRemote
        case "local", "local-model", "localmodel": return .localModel
        default: return nil
        }
    }
}

struct CodingReplayExecutionResult: Equatable, Sendable {
    var turns: Int
    var inputTokens: Int? = nil
    var cachedTokens: Int? = nil
    var outputTokens: Int? = nil
    var costUSD: Double? = nil
    var toolCallCount: Int? = nil
    var backend: String? = nil
    var model: String? = nil
    var tier: String? = nil
    var note: String? = nil
    var succeeded: Bool
    var toolErrorCount: Int = 0
    var malformedToolCallCount: Int = 0
    var readBeforeEditViolations: Int = 0
    var policyDenials: Int = 0
    var finalReply: String? = nil
    var toolTrace: [EvalToolTraceEntry] = []
}

enum CodingReplayError: Error, LocalizedError, Equatable {
    case manifestNotFound(String)
    case invalidManifest(String)
    case notAGitRepository(String)
    case commitNotFound(String)
    case worktreeCreationFailed(String)
    case noMatchingCases(String)
    case backendUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .manifestNotFound(let msg),
             .invalidManifest(let msg),
             .notAGitRepository(let msg),
             .commitNotFound(let msg),
             .worktreeCreationFailed(let msg),
             .noMatchingCases(let msg),
             .backendUnavailable(let msg):
            return msg
        }
    }
}

// MARK: - Executor Protocol & Built-In Implementations

protocol CodingReplayExecutor: Sendable {
    func execute(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult
}

/// Zero-LLM executor used for `--dry-run` (and optional `--verify-reference` manifest validation).
struct CodingReplayDryRunExecutor: CodingReplayExecutor {
    let repoURL: URL
    let applyReferenceCommit: Bool

    func execute(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        if applyReferenceCommit, let ref = evalCase.referenceCommit {
            let baseRev = try ProcessRunner.run(
                "/usr/bin/git",
                ["-C", repoURL.path, "rev-parse", "--verify", "--quiet", "\(evalCase.baseCommit)^{commit}"],
                errorOutput: .capture,
                timeout: 15
            )
            let refRev = try ProcessRunner.run(
                "/usr/bin/git",
                ["-C", repoURL.path, "rev-parse", "--verify", "--quiet", "\(ref)^{commit}"],
                errorOutput: .capture,
                timeout: 15
            )
            guard baseRev.succeeded, !baseRev.text.isEmpty, refRev.succeeded, !refRev.text.isEmpty else {
                return CodingReplayExecutionResult(
                    turns: 0,
                    note: "Could not resolve referenceCommit \(ref)",
                    succeeded: false
                )
            }
            let diff = try ProcessRunner.run(
                "/usr/bin/git",
                ["-C", repoURL.path, "diff", "--binary", baseRev.text, refRev.text, "--"],
                errorOutput: .capture,
                timeout: 60
            )
            guard diff.succeeded else {
                return CodingReplayExecutionResult(
                    turns: 0,
                    note: "Could not diff referenceCommit \(ref): \(diff.errorText.prefix(200))",
                    succeeded: false
                )
            }
            if !diff.output.isEmpty {
                let applied = try ProcessRunner.run(
                    "/usr/bin/git",
                    ["-C", worktreeURL.path, "apply", "--whitespace=nowarn", "-"],
                    input: diff.output,
                    errorOutput: .capture,
                    timeout: 60
                )
                guard applied.succeeded else {
                    return CodingReplayExecutionResult(
                        turns: 0,
                        note: "Could not apply referenceCommit \(ref): \(applied.errorText.prefix(200))",
                        succeeded: false
                    )
                }
            }
            return CodingReplayExecutionResult(
                turns: 1,
                backend: "reference",
                model: "reference",
                note: "Applied referenceCommit \(String(ref.prefix(9)))",
                succeeded: true
            )
        }
        return CodingReplayExecutionResult(
            turns: 0,
            backend: "dry-run",
            model: "dry-run",
            note: "Dry run (worktree verified without LLM invocation)",
            succeeded: true
        )
    }
}

/// Real coding-agent replay executor supporting Cantrip's configured CLI and ACP backends inside
/// an isolated ephemeral worktree.
struct CodingReplayCLIExecutor: CodingReplayExecutor {
    struct Configuration: Sendable {
        var defaultBackend: BackendKind = .copilot
        var copilotPath: String = ""
        var claudePath: String = ""
        var codexPath: String = ""
        var agyPath: String = ""
        var acpAddress: String = ""
        var allowActions: Bool = false
        var copilotAllowTools: Bool = false
        var claudePermissionMode: String = "default"
        var codexPermissionMode: String = "default"
        var agyPermissionMode: String = "default"

        @MainActor
        static func current(_ settings: AppSettings = .shared) -> Configuration {
            Configuration(
                defaultBackend: settings.backend,
                copilotPath: settings.copilotPath,
                claudePath: settings.claudePath,
                codexPath: settings.codexPath,
                agyPath: settings.agyPath,
                acpAddress: settings.acpAddress,
                allowActions: settings.allowActions,
                copilotAllowTools: settings.copilotAllowTools,
                claudePermissionMode: settings.claudePermissionMode,
                codexPermissionMode: settings.codexPermissionMode,
                agyPermissionMode: settings.agyPermissionMode
            )
        }
    }

    let config: Configuration
    let repoGitDirPath: String?

    init(config: Configuration, repoGitDirPath: String? = nil) {
        self.config = config
        self.repoGitDirPath = repoGitDirPath
    }

    func execute(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        let backend = options.backend ?? config.defaultBackend
        var model = options.model?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var effort = options.effort?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !model.isEmpty, !CodingReplayOptions.isValidModelOrEffortToken(model) {
            throw CodingReplayError.invalidManifest("Invalid model identifier '\(model)'.")
        }
        if !effort.isEmpty, !CodingReplayOptions.isValidModelOrEffortToken(effort) {
            throw CodingReplayError.invalidManifest("Invalid effort value '\(effort)'.")
        }
        let tier = options.tier ?? evalCase.expectedTier.flatMap { ModelTier(model: $0) }
        if model.isEmpty, let tier, AppSettings.tierBackends.contains(backend) {
            let resolved: ModelTierResolution = Thread.isMainThread
                ? MainActor.assumeIsolated { AppSettings.shared.resolveTier(tier, on: backend, effort: effort) }
                : DispatchQueue.main.sync { MainActor.assumeIsolated { AppSettings.shared.resolveTier(tier, on: backend, effort: effort) } }
            model = resolved.model
            if effort.isEmpty { effort = resolved.effort }
        }
        let tierName = tier?.rawValue

        if options.sandboxMode.isActive {
            try WorkspaceSandbox.validateLaunch(
                mode: options.sandboxMode,
                backend: backend,
                workdir: worktreeURL.path
            )
        }

        switch backend {
        case .claudeCode:
            return try runClaudeCode(evalCase: evalCase, worktreeURL: worktreeURL, model: model, tier: tierName, options: options)
        case .copilot:
            return try runCopilot(evalCase: evalCase, worktreeURL: worktreeURL, model: model, effort: effort, tier: tierName, options: options)
        case .codex:
            return try runCodex(evalCase: evalCase, worktreeURL: worktreeURL, model: model, effort: effort, tier: tierName, options: options)
        case .antigravity:
            return try runAntigravity(evalCase: evalCase, worktreeURL: worktreeURL, model: model, tier: tierName, options: options)
        case .copilotRemote:
            return try runACP(evalCase: evalCase, worktreeURL: worktreeURL, model: model, tier: tierName)
        case .acp:
            throw CodingReplayError.backendUnavailable(
                "Generic ACP stdio profiles are not yet wired into `--suite coding`; pass --backend copilot|claude|codex|antigravity|copilot-remote|local."
            )
        case .localModel:
            let localCfg = TaskEvalRunner.resolveLocalConfig(options: options)
            let localExec = LocalModelEvalExecutor(config: localCfg, repoGitDirPath: repoGitDirPath)
            return try localExec.execute(evalCase: evalCase, worktreeURL: worktreeURL, options: options)
        }
    }

    private func sanitizedBaseEnvironment(mode: WorkspaceSandboxMode, privateTempDir: String) -> [String: String] {
        var base = ProcessInfo.processInfo.environment
        base["PATH"] = ToolPath.value(inherited: base["PATH"])
        base["NO_COLOR"] = "1"
        base["PYTHONDONTWRITEBYTECODE"] = "1"
        return WorkspaceSandbox.sanitizedEnvironment(
            from: base,
            mode: mode,
            privateTempDir: privateTempDir,
            extraAllowedKeys: ["NO_COLOR", "PYTHONDONTWRITEBYTECODE"]
        )
    }

    /// Launches a coding CLI inside Seatbelt when `options.sandboxMode.isActive`, always with a
    /// sanitized allowlisted environment (stripping SSH/GPG sockets, tokens, and secrets).
    private func runPreparedCLI(
        executable: String,
        arguments: [String],
        backend: BackendKind,
        worktreeURL: URL,
        options: CodingReplayOptions,
        timeout: TimeInterval
    ) throws -> ProcessRunner.Result {
        if options.sandboxMode.isActive {
            var base = ProcessInfo.processInfo.environment
            base["PATH"] = ToolPath.value(inherited: base["PATH"])
            base["NO_COLOR"] = "1"
            base["PYTHONDONTWRITEBYTECODE"] = "1"
            let extraRO = repoGitDirPath.map { [$0] } ?? []
            let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: executable,
                arguments: arguments,
                baseEnvironment: base,
                workspace: worktreeURL.path,
                mode: options.sandboxMode,
                backend: backend,
                extraAllowedEnvKeys: ["NO_COLOR", "PYTHONDONTWRITEBYTECODE"],
                extraReadOnlySubpaths: extraRO
            )
            defer { wrapped.materializedProfile.cleanup() }
            return try ProcessRunner.run(
                wrapped.executableURL.path,
                wrapped.arguments,
                environment: wrapped.environment,
                directory: worktreeURL,
                errorOutput: .capture,
                timeout: timeout
            )
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-coding-tmp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        return try ProcessRunner.run(
            executable,
            arguments,
            environment: sanitizedBaseEnvironment(mode: .workspaceWrite, privateTempDir: tempDir.path),
            directory: worktreeURL,
            errorOutput: .capture,
            timeout: timeout
        )
    }

    private func runClaudeCode(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        model: String,
        tier: String?,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        guard let executable = ToolLocator.shared.claude(configured: config.claudePath) else {
            throw CodingReplayError.backendUnavailable("Couldn't find the `claude` CLI.")
        }
        var args = [
            "-p", evalCase.prompt,
            "--output-format", "stream-json",
            "--verbose",
            "--max-turns", String(evalCase.effectiveMaxTurns),
            "--settings", CommitAttribution.claudeSettingsJSON(),
        ]
        // Respect configured permission mode; never force bypassPermissions outside configured settings.
        let permMode = config.claudePermissionMode.trimmingCharacters(in: .whitespacesAndNewlines)
        if !permMode.isEmpty && permMode != "default" {
            args += ["--permission-mode", permMode]
        } else if options.sandboxMode.isActive && config.allowActions {
            args += ["--permission-mode", "acceptEdits"]
        }
        if !model.isEmpty { args += ["--model", model] }

        let proc = try runPreparedCLI(
            executable: executable,
            arguments: args,
            backend: .claudeCode,
            worktreeURL: worktreeURL,
            options: options,
            timeout: evalCase.effectiveTimeout
        )
        return Self.parseClaudeStream(
            output: proc.output,
            status: proc.status,
            timedOut: proc.timedOut,
            errorText: proc.errorText,
            requestedModel: model,
            tier: tier
        )
    }

    static func parseClaudeStream(
        output: Data,
        status: Int32,
        timedOut: Bool,
        errorText: String,
        requestedModel: String,
        tier: String?
    ) -> CodingReplayExecutionResult {
        var turns = 0
        var toolCalls = 0
        var inputTokens: Int?
        var cachedTokens: Int?
        var outputTokens: Int?
        var costUSD: Double?
        var reportedModel = requestedModel
        var lastText = ""

        for line in output.split(separator: 0x0A) where !line.isEmpty {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            if type == "assistant" {
                turns += 1
                if let message = event["message"] as? [String: Any] {
                    if let m = message["model"] as? String, !m.isEmpty { reportedModel = m }
                    if let content = message["content"] as? [[String: Any]] {
                        toolCalls += content.filter { ($0["type"] as? String) == "tool_use" }.count
                        let texts = content.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
                        if !texts.isEmpty { lastText = texts.joined(separator: "\n") }
                    }
                }
            } else if type == "result" {
                if let n = (event["num_turns"] as? NSNumber)?.intValue, n > 0 { turns = n }
                if let r = event["result"] as? String, !r.isEmpty { lastText = r }
                if let c = (event["total_cost_usd"] as? NSNumber)?.doubleValue, c.isFinite, c >= 0 {
                    costUSD = c
                }
                if let usage = event["usage"] as? [String: Any] {
                    let inp = (usage["input_tokens"] as? NSNumber)?.intValue
                    let cached = (usage["cache_read_input_tokens"] as? NSNumber)?.intValue
                    let out = (usage["output_tokens"] as? NSNumber)?.intValue
                    if let inp { inputTokens = (inputTokens ?? 0) + inp }
                    if let cached { cachedTokens = (cachedTokens ?? 0) + cached }
                    if let out { outputTokens = (outputTokens ?? 0) + out }
                }
            }
        }
        let ok = !timedOut && status == 0
        let note = timedOut ? "Claude Code timed out" : (ok ? nil : "Claude Code exited \(status): \(errorText.prefix(200))")
        return CodingReplayExecutionResult(
            turns: max(turns, ok ? 1 : 0),
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            costUSD: costUSD,
            toolCallCount: toolCalls,
            backend: BackendKind.claudeCode.rawValue,
            model: reportedModel.isEmpty ? nil : reportedModel,
            tier: tier,
            note: note,
            succeeded: ok,
            finalReply: lastText.isEmpty ? nil : lastText
        )
    }

    private func runCopilot(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        model: String,
        effort: String,
        tier: String?,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        guard let executable = ToolLocator.shared.copilot(configured: config.copilotPath) else {
            throw CodingReplayError.backendUnavailable("Couldn't find the `copilot` CLI.")
        }
        var args = [
            "-p", evalCase.prompt,
            "-s",
            "--stream", "on",
            "--output-format", "json",
            "--no-ask-user",
            "--no-auto-update",
            "--sync-session=off",
            "--log-level", "none",
        ]
        if config.copilotAllowTools && options.sandboxMode.isActive {
            args.append("--allow-all-tools")
        }
        if !model.isEmpty { args += ["--model", model] }
        if !effort.isEmpty { args += ["--reasoning-effort", effort] }

        let proc = try runPreparedCLI(
            executable: executable,
            arguments: args,
            backend: .copilot,
            worktreeURL: worktreeURL,
            options: options,
            timeout: evalCase.effectiveTimeout
        )
        return Self.parseCopilotStream(
            output: proc.output,
            status: proc.status,
            timedOut: proc.timedOut,
            errorText: proc.errorText,
            requestedModel: model,
            tier: tier
        )
    }

    static func parseCopilotStream(
        output: Data,
        status: Int32,
        timedOut: Bool,
        errorText: String,
        requestedModel: String,
        tier: String?
    ) -> CodingReplayExecutionResult {
        var turns = 0
        var toolCalls = 0
        var inputTokens: Int?
        var cachedTokens: Int?
        var outputTokens: Int?
        var reportedModel = requestedModel
        var lastText = ""

        for line in output.split(separator: 0x0A) where !line.isEmpty {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            let data = event["data"] as? [String: Any] ?? [:]
            switch type {
            case "assistant.message":
                turns += 1
                if let m = data["model"] as? String, !m.isEmpty { reportedModel = m }
                if let content = (data["content"] as? String) ?? (data["text"] as? String), !content.isEmpty {
                    lastText = content
                }
            case "tool.execution_start":
                toolCalls += 1
            case "assistant.usage", "session.usage_checkpoint", "result":
                let usage = (event["usage"] as? [String: Any]) ?? data
                if let inp = (usage["inputTokens"] as? NSNumber)?.intValue ?? (usage["input_tokens"] as? NSNumber)?.intValue {
                    inputTokens = max(inputTokens ?? 0, inp)
                }
                if let cch = (usage["cachedInputTokens"] as? NSNumber)?.intValue ?? (usage["cacheReadTokens"] as? NSNumber)?.intValue {
                    cachedTokens = max(cachedTokens ?? 0, cch)
                }
                if let out = (usage["outputTokens"] as? NSNumber)?.intValue ?? (usage["output_tokens"] as? NSNumber)?.intValue {
                    outputTokens = max(outputTokens ?? 0, out)
                }
            default:
                break
            }
        }
        let ok = !timedOut && status == 0
        let note = timedOut ? "Copilot timed out" : (ok ? nil : "Copilot exited \(status): \(errorText.prefix(200))")
        return CodingReplayExecutionResult(
            turns: max(turns, ok ? 1 : 0),
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            costUSD: nil,
            toolCallCount: toolCalls,
            backend: BackendKind.copilot.rawValue,
            model: reportedModel.isEmpty ? nil : reportedModel,
            tier: tier,
            note: note,
            succeeded: ok,
            finalReply: lastText.isEmpty ? nil : lastText
        )
    }

    private func runCodex(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        model: String,
        effort: String,
        tier: String?,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        guard let executable = ToolLocator.shared.codex(configured: config.codexPath) else {
            throw CodingReplayError.backendUnavailable("Couldn't find the `codex` CLI.")
        }
        let proc = try runPreparedCLI(
            executable: executable,
            arguments: Self.codexArguments(prompt: evalCase.prompt, model: model, effort: effort),
            backend: .codex,
            worktreeURL: worktreeURL,
            options: options,
            timeout: evalCase.effectiveTimeout
        )
        return Self.parseCodexStream(proc, model: model, tier: tier)
    }

    static func codexArguments(prompt: String, model: String, effort: String, pilot: Bool = false) -> [String] {
        // --sandbox would override the pilot's stricter named profile (including its read boundary).
        var args = ["exec", "--json"] + (pilot ? ["--strict-config", "--ephemeral", "-c", "default_permissions=\"pilot\""]
                                                : ["--sandbox", "workspace-write"])
        if !model.isEmpty { args += ["-m", model] }
        if !effort.isEmpty { args += ["-c", "model_reasoning_effort=\"\(effort)\""] }
        return args + ["--", prompt]
    }

    static func parseCodexStream(_ proc: ProcessRunner.Result, model: String, tier: String?) -> CodingReplayExecutionResult {
        var turns = 0
        var toolCalls = 0
        var inputTokens: Int?
        var cachedTokens: Int?
        var outputTokens: Int?
        var lastText = ""
        for line in proc.output.split(separator: 0x0A) where !line.isEmpty {
            guard let event = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            if type == "turn.completed" {
                turns += 1
                if let usage = event["usage"] as? [String: Any] {
                    if let inp = (usage["input_tokens"] as? NSNumber)?.intValue { inputTokens = (inputTokens ?? 0) + inp }
                    if let cch = (usage["cached_input_tokens"] as? NSNumber)?.intValue { cachedTokens = (cachedTokens ?? 0) + cch }
                    if let out = (usage["output_tokens"] as? NSNumber)?.intValue { outputTokens = (outputTokens ?? 0) + out }
                }
            } else if type == "item.completed",
                      let item = event["item"] as? [String: Any],
                      let itemType = item["type"] as? String {
                if itemType.contains("command") || itemType.contains("tool") || itemType.contains("file") {
                    toolCalls += 1
                } else if itemType == "agent_message" || itemType == "message",
                          let text = item["text"] as? String, !text.isEmpty {
                    lastText = text
                }
            }
        }
        let ok = !proc.timedOut && proc.status == 0
        return CodingReplayExecutionResult(
            turns: max(turns, ok ? 1 : 0),
            inputTokens: inputTokens,
            cachedTokens: cachedTokens,
            outputTokens: outputTokens,
            costUSD: nil,
            toolCallCount: toolCalls,
            backend: BackendKind.codex.rawValue,
            model: model.isEmpty ? nil : model,
            tier: tier,
            note: proc.timedOut ? "Codex timed out" : (ok ? nil : "Codex exited \(proc.status): \(proc.errorText.prefix(200))"),
            succeeded: ok,
            finalReply: lastText.isEmpty ? nil : lastText
        )
    }

    private func runAntigravity(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        model: String,
        tier: String?,
        options: CodingReplayOptions
    ) throws -> CodingReplayExecutionResult {
        guard let executable = AntigravityBackend.resolveExecutable(customPath: config.agyPath) else {
            throw CodingReplayError.backendUnavailable("Couldn't find the `agy` CLI.")
        }
        var args = ["-p", evalCase.prompt, "--output-format", "stream-json"]
        if config.agyPermissionMode == "sandbox" || options.sandboxMode.isActive {
            args.append("--sandbox")
        }
        if !model.isEmpty { args += ["--model", model] }

        let proc = try runPreparedCLI(
            executable: executable,
            arguments: args,
            backend: .antigravity,
            worktreeURL: worktreeURL,
            options: options,
            timeout: evalCase.effectiveTimeout
        )
        let ok = !proc.timedOut && proc.status == 0
        let rawText = proc.text
        return CodingReplayExecutionResult(
            turns: ok ? 1 : 0,
            backend: BackendKind.antigravity.rawValue,
            model: model.isEmpty ? nil : model,
            tier: tier,
            note: proc.timedOut ? "Antigravity timed out" : (ok ? nil : "Antigravity exited \(proc.status): \(proc.errorText.prefix(200))"),
            succeeded: ok,
            finalReply: rawText.isEmpty ? nil : rawText
        )
    }

    private func runACP(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        model: String,
        tier: String?
    ) throws -> CodingReplayExecutionResult {
        guard !config.acpAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CodingReplayError.backendUnavailable("Copilot Remote (ACP) server address (`acpAddress`) is not configured.")
        }
        let acp = CopilotACPBackend()
        acp.readOnly = !config.allowActions
        let done = DispatchSemaphore(value: 0)
        let stateLock = NSLock()
        var succeeded = false
        var note: String?
        var inputTokens = 0
        var cachedTokens = 0
        var outputTokens = 0
        var costUSD = 0.0
        var sawUsage = false
        var toolIDs = Set<String>()
        var replyText = ""

        let request = BackendRequest(
            prompt: evalCase.prompt,
            userMessage: evalCase.prompt,
            previousTurns: []
        )
        acp.send(request, workdir: worktreeURL.path) { event in
            stateLock.lock()
            defer { stateLock.unlock() }
            switch event {
            case .textDelta(let chunk):
                replyText += chunk
            case .usage(let usage):
                sawUsage = true
                inputTokens += usage.inputTokens
                cachedTokens += usage.cachedInputTokens
                outputTokens += usage.outputTokens
                costUSD += usage.costUSD
            case .activity(let act):
                toolIDs.insert(act.id)
            case .done:
                succeeded = true
                done.signal()
            case .failure(let msg):
                succeeded = false
                note = msg
                done.signal()
            default:
                break
            }
        }
        if done.wait(timeout: .now() + evalCase.effectiveTimeout) == .timedOut {
            acp.cancel()
            return CodingReplayExecutionResult(
                turns: 1,
                backend: BackendKind.copilotRemote.rawValue,
                model: model.isEmpty ? nil : model,
                tier: tier,
                note: "ACP backend timed out",
                succeeded: false,
                finalReply: replyText.isEmpty ? nil : replyText
            )
        }
        return stateLock.withLock {
            CodingReplayExecutionResult(
                turns: 1,
                inputTokens: sawUsage ? inputTokens : nil,
                cachedTokens: sawUsage && cachedTokens > 0 ? cachedTokens : nil,
                outputTokens: sawUsage ? outputTokens : nil,
                costUSD: sawUsage && costUSD > 0 ? costUSD : nil,
                toolCallCount: toolIDs.count,
                backend: BackendKind.copilotRemote.rawValue,
                model: model.isEmpty ? nil : model,
                tier: tier,
                note: note,
                succeeded: succeeded,
                finalReply: replyText.isEmpty ? nil : replyText
            )
        }
    }
}

// MARK: - Ephemeral Git Worktree Coding Replay Runner

/// Executes `CodingReplayManifest` cases inside clean, isolated, detached git worktrees and
/// unconditionally tears down every worktree on pass, failure, or error without ever touching the
/// live repository checkout.
enum CodingReplayRunner {
    static func discoverManifestURL(repoURL: URL, explicit: URL? = nil) throws -> URL {
        if let explicit {
            guard FileManager.default.fileExists(atPath: explicit.path) else {
                throw CodingReplayError.manifestNotFound("Coding eval manifest not found at \(explicit.path).")
            }
            return explicit
        }
        let repoLocal = repoURL.appendingPathComponent(CodingReplayManifest.defaultRelativePath)
        if FileManager.default.fileExists(atPath: repoLocal.path) {
            return repoLocal
        }
        let appSupport = CantripPaths.appSupport("coding-evals.json")
        if FileManager.default.fileExists(atPath: appSupport.path) {
            return appSupport
        }
        throw CodingReplayError.manifestNotFound(
            "No coding eval manifest found. Expected \(repoLocal.path), \(appSupport.path), or pass --manifest <path>."
        )
    }

    static func resolveGitRoot(at url: URL) throws -> URL {
        let res = try ProcessRunner.run(
            "/usr/bin/git",
            ["-C", url.path, "rev-parse", "--show-toplevel"],
            errorOutput: .capture,
            timeout: 15
        )
        guard res.succeeded, !res.text.isEmpty else {
            throw CodingReplayError.notAGitRepository("Not a git repository: \(url.path)")
        }
        return URL(fileURLWithPath: res.text, isDirectory: true)
    }

    static func run(
        options: CodingReplayOptions,
        executor: CodingReplayExecutor? = nil,
        telemetryStore: HarnessTelemetryStore = .shared,
        tempRootOverride: URL? = nil
    ) throws -> HarnessEvalReport {
        let repoRoot = try resolveGitRoot(at: options.repoURL)
        let manifestURL = try discoverManifestURL(repoURL: repoRoot, explicit: options.manifestURL)
        let manifest = try CodingReplayManifest.load(from: manifestURL)

        let selectedCases: [CodingReplayCase]
        if options.caseFilterIDs.isEmpty {
            selectedCases = manifest.cases
        } else {
            selectedCases = manifest.cases.filter { options.caseFilterIDs.contains($0.id) }
            guard !selectedCases.isEmpty else {
                let ids = options.caseFilterIDs.sorted().joined(separator: ", ")
                throw CodingReplayError.noMatchingCases("No coding eval cases matched: \(ids).")
            }
        }

        let resolvedExecutor: CodingReplayExecutor
        let repoGitDir = repoRoot.appendingPathComponent(".git").resolvingSymlinksInPath().path
        if let executor {
            resolvedExecutor = executor
        } else if options.dryRun {
            resolvedExecutor = CodingReplayDryRunExecutor(
                repoURL: repoRoot,
                applyReferenceCommit: options.verifyReference
            )
        } else {
            let cfg: CodingReplayCLIExecutor.Configuration = Thread.isMainThread
                ? MainActor.assumeIsolated { CodingReplayCLIExecutor.Configuration.current() }
                : DispatchQueue.main.sync { MainActor.assumeIsolated { CodingReplayCLIExecutor.Configuration.current() } }
            resolvedExecutor = CodingReplayCLIExecutor(config: cfg, repoGitDirPath: repoGitDir)
        }

        let started = Date()
        let tempRoot = tempRootOverride ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-coding-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            _ = try? ProcessRunner.run("/usr/bin/git", ["-C", repoRoot.path, "worktree", "prune"], errorOutput: .discard, timeout: 15)
        }

        var results: [HarnessEvalCaseResult] = []
        for evalCase in selectedCases {
            let caseResult = try runSingleCase(
                evalCase: evalCase,
                repoRoot: repoRoot,
                tempRoot: tempRoot,
                options: options,
                executor: resolvedExecutor,
                telemetryStore: telemetryStore
            )
            results.append(caseResult)
        }

        let passedCount = results.filter(\.passed).count
        let failedCount = results.count - passedCount
        let totalMS = max(1, Int(Date().timeIntervalSince(started) * 1_000))
        let summary = buildSummary(results: results, totalWallClockMS: totalMS, options: options)

        return HarnessEvalReport(
            ranAt: Date(),
            suite: HarnessEvalSuite.coding.rawValue,
            passed: failedCount == 0 && !results.isEmpty,
            passedCount: passedCount,
            failedCount: failedCount,
            durationMS: totalMS,
            cases: results,
            codingSummary: summary
        )
    }

    private static func runSingleCase(
        evalCase: CodingReplayCase,
        repoRoot: URL,
        tempRoot: URL,
        options: CodingReplayOptions,
        executor: CodingReplayExecutor,
        telemetryStore: HarnessTelemetryStore
    ) throws -> HarnessEvalCaseResult {
        let caseStart = Date()

        // Verify baseCommit resolves to a real commit before creating any worktree.
        let revCheck = try ProcessRunner.run(
            "/usr/bin/git",
            ["-C", repoRoot.path, "rev-parse", "--verify", "--quiet", "\(evalCase.baseCommit)^{commit}"],
            errorOutput: .capture,
            timeout: 15
        )
        guard revCheck.succeeded, !revCheck.text.isEmpty else {
            throw CodingReplayError.commitNotFound(
                "Case '\(evalCase.id)' baseCommit '\(evalCase.baseCommit)' does not exist in \(repoRoot.path)."
            )
        }
        let resolvedSHA = revCheck.text
        let trials = min(max(options.trials, 1), 20)

        var trialResults: [EvalTrialResult] = []
        var reportedBackend: String?
        var reportedModel: String?
        var reportedTier: String?

        for trialIdx in 1...trials {
            let trialStart = Date()
            let worktreeName = trials == 1 ? evalCase.id : "\(evalCase.id)-t\(trialIdx)"
            let worktreeURL = tempRoot.appendingPathComponent(worktreeName, isDirectory: true)
            var worktreeCreated = false
            defer {
                if worktreeCreated {
                    _ = try? ProcessRunner.run(
                        "/usr/bin/git",
                        ["-C", repoRoot.path, "worktree", "remove", "--force", worktreeURL.path],
                        errorOutput: .discard,
                        timeout: 30
                    )
                }
                if FileManager.default.fileExists(atPath: worktreeURL.path) {
                    try? FileManager.default.removeItem(at: worktreeURL)
                }
                _ = try? ProcessRunner.run(
                    "/usr/bin/git",
                    ["-C", repoRoot.path, "worktree", "prune"],
                    errorOutput: .discard,
                    timeout: 15
                )
            }

            let addResult = try ProcessRunner.run(
                "/usr/bin/git",
                ["-C", repoRoot.path, "worktree", "add", "--detach", worktreeURL.path, resolvedSHA],
                errorOutput: .capture,
                timeout: 120
            )
            guard addResult.succeeded else {
                throw CodingReplayError.worktreeCreationFailed(
                    "Failed to create ephemeral worktree for '\(evalCase.id)' at \(resolvedSHA.prefix(9)): \(addResult.errorText.prefix(240))"
                )
            }
            worktreeCreated = true

            // Step 1: Execute coding agent (or injected/dry-run executor) strictly inside the ephemeral worktree.
            let execResult: CodingReplayExecutionResult
            do {
                execResult = try executor.execute(evalCase: evalCase, worktreeURL: worktreeURL, options: options)
            } catch let err as CodingReplayError {
                let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
                trialResults.append(EvalTrialResult(
                    trial: trialIdx,
                    passed: false,
                    turns: 0,
                    wallClockMS: wallMS,
                    verifyDurationMS: 0,
                    filesChanged: countChangedFiles(in: worktreeURL),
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
                    filesChanged: countChangedFiles(in: worktreeURL),
                    verifyExitCode: -1,
                    detail: "Executor error (\(type(of: error)))"
                ))
                continue
            }

            if reportedBackend == nil { reportedBackend = execResult.backend ?? options.backend?.rawValue }
            if reportedModel == nil { reportedModel = execResult.model ?? options.model }
            if reportedTier == nil { reportedTier = execResult.tier ?? options.tier?.rawValue ?? evalCase.expectedTier }

            let filesChanged = countChangedFiles(in: worktreeURL)

            // For cases whose regression tests were added in referenceCommit, overlay those exact test files
            // before verification (only when --verify-reference didn't already apply the full reference diff).
            // Fail closed if any overlay fails so we never silently grade against stale base tests.
            if !options.verifyReference,
               let testPaths = evalCase.testPaths, !testPaths.isEmpty,
               let refCommit = evalCase.referenceCommit {
                let overlaid = overlayReferenceTestPaths(
                    testPaths: testPaths,
                    referenceCommit: refCommit,
                    repoRoot: repoRoot,
                    worktreeURL: worktreeURL
                )
                if !overlaid {
                    let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
                    trialResults.append(EvalTrialResult(
                        trial: trialIdx,
                        passed: false,
                        turns: execResult.turns,
                        wallClockMS: wallMS,
                        verifyDurationMS: 0,
                        inputTokens: execResult.inputTokens,
                        cachedTokens: execResult.cachedTokens,
                        outputTokens: execResult.outputTokens,
                        costUSD: execResult.costUSD,
                        toolCallCount: execResult.toolCallCount,
                        toolErrorCount: execResult.toolErrorCount,
                        malformedToolCallCount: execResult.malformedToolCallCount,
                        readBeforeEditViolations: execResult.readBeforeEditViolations,
                        policyDenials: execResult.policyDenials,
                        filesChanged: filesChanged,
                        verifyExitCode: 126,
                        detail: "Failed to overlay reference testPaths from \(refCommit.prefix(9))"
                    ))
                    continue
                }
            }

            // Stage any read-only node_modules COW snapshot AFTER agent execution (removing any
            // agent-planted node_modules first) and fail closed on staging error so neither host
            // mutation nor an untrusted agent can poison verification dependencies.
            let snapshotRoot = tempRoot.appendingPathComponent(".nm-snapshots", isDirectory: true)
            let extraRO: [String]
            switch stageReadOnlyNodeModulesSnapshot(
                evalCase: evalCase,
                repoRoot: repoRoot,
                worktreeURL: worktreeURL,
                snapshotRoot: snapshotRoot
            ) {
            case .notNeeded:
                extraRO = []
            case .staged(let paths):
                extraRO = paths
            case .failed(let reason):
                let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
                trialResults.append(EvalTrialResult(
                    trial: trialIdx,
                    passed: false,
                    turns: execResult.turns,
                    wallClockMS: wallMS,
                    verifyDurationMS: 0,
                    inputTokens: execResult.inputTokens,
                    cachedTokens: execResult.cachedTokens,
                    outputTokens: execResult.outputTokens,
                    costUSD: execResult.costUSD,
                    toolCallCount: execResult.toolCallCount,
                    toolErrorCount: execResult.toolErrorCount,
                    malformedToolCallCount: execResult.malformedToolCallCount,
                    readBeforeEditViolations: execResult.readBeforeEditViolations,
                    policyDenials: execResult.policyDenials,
                    filesChanged: filesChanged,
                    verifyExitCode: 126,
                    detail: "Failed to stage read-only node_modules snapshot: \(reason)"
                ))
                continue
            }

            // Step 2: Run the case's structured verification command inside the ephemeral worktree
            // with AgentPolicyGate validation and Seatbelt kernel confinement when enabled.
            let verifyStart = Date()
            let verifyOutcome = runVerifyCommand(
                evalCase: evalCase,
                worktreeURL: worktreeURL,
                repoRoot: repoRoot,
                options: options,
                extraReadOnlySubpaths: extraRO
            )
            let verifyMS = max(1, Int(Date().timeIntervalSince(verifyStart) * 1_000))
            let wallMS = max(1, Int(Date().timeIntervalSince(trialStart) * 1_000))
            let trialPassed = execResult.succeeded && verifyOutcome.passed

            // Record strictly privacy-safe, real telemetry for live (non-dry-run) coding replay executions.
            if options.recordTelemetry && !options.dryRun {
                let anonymizedNamespaceID = stableEvalUUID(for: trials == 1 ? evalCase.id : "\(evalCase.id)#\(trialIdx)")
                let recordedSandboxMode: WorkspaceSandboxMode = (options.sandboxMode.isActive && WorkspaceSandbox.isAvailableOnHost)
                    ? options.sandboxMode
                    : .off
                telemetryStore.recordTurn(
                    tabID: anonymizedNamespaceID,
                    tabKind: .child,
                    backend: reportedBackend ?? "other",
                    model: reportedModel,
                    modelTier: reportedTier,
                    routingKind: "coding_eval",
                    smartRouted: false,
                    inputTokens: execResult.inputTokens,
                    cachedTokens: execResult.cachedTokens,
                    outputTokens: execResult.outputTokens,
                    costUSD: execResult.costUSD,
                    wallClockMS: wallMS,
                    toolCallCount: execResult.toolCallCount ?? 0,
                    fallbackCount: 0,
                    sandboxMode: recordedSandboxMode,
                    sandboxViolationCount: execResult.policyDenials,
                    succeeded: trialPassed
                )
            }

            var parts: [String] = [
                "base=\(String(resolvedSHA.prefix(9)))",
                "turns=\(execResult.turns)",
                "files=\(filesChanged)",
                "verify=\(verifyOutcome.passed ? "exit 0" : "exit \(verifyOutcome.exitCode)") (\(verifyMS)ms)",
            ]
            if let cost = execResult.costUSD {
                parts.append(String(format: "cost=$%.4f", cost))
            }
            if let note = execResult.note, !note.isEmpty {
                parts.append(note)
            }
            if !verifyOutcome.passed, !verifyOutcome.tail.isEmpty {
                parts.append("tail: \(verifyOutcome.tail)")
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
                filesChanged: filesChanged,
                verifyExitCode: verifyOutcome.exitCode,
                detail: parts.joined(separator: " · ")
            ))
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
            backend: reportedBackend ?? options.backend?.rawValue,
            model: reportedModel ?? options.model,
            tier: reportedTier ?? options.tier?.rawValue ?? evalCase.expectedTier,
            filesChanged: trialResults.last?.filesChanged ?? 0,
            verifyExitCode: trialResults.last?.verifyExitCode ?? -1,
            difficulty: evalCase.difficulty,
            category: nil,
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

        let diffPrefix = evalCase.difficulty.map { "[\($0.rawValue)] " } ?? ""
        let detailText: String
        if trials == 1, let single = trialResults.first {
            detailText = "\(diffPrefix)\(single.detail)"
        } else {
            let pct1 = String(format: "%.0f%%", passAt1 * 100)
            let pctK = String(format: "%.0f%%", passPowK * 100)
            let sampleNote = trialResults.first(where: { !$0.passed })?.detail ?? trialResults.last?.detail ?? ""
            detailText = "\(diffPrefix)trials=\(trialsPassed)/\(trials) · pass@1=\(pct1) · pass^\(trials)=\(pctK) · \(sampleNote)"
        }

        return HarnessEvalCaseResult(
            id: "coding.\(evalCase.id)",
            suite: HarnessEvalSuite.coding.rawValue,
            label: evalCase.label,
            passed: overallPassed,
            durationMS: totalCaseMS,
            detail: detailText,
            metrics: metrics
        )
    }

    enum NodeModulesStageResult: Equatable {
        case notNeeded
        case staged([String])
        case failed(String)
    }

    /// Recursively removes `name` beneath an already-pinned directory file descriptor `parentFD`
    /// using strictly descriptor-relative `fstatat(..., AT_SYMLINK_NOFOLLOW)`, `openat(..., O_NOFOLLOW)`,
    /// and `unlinkat`, so a concurrent rename/symlink swap on any ancestor path can never redirect
    /// deletion outside the pinned directory inode.
    private static func removeEntryAt(parentFD: Int32, name: String) -> Bool {
        var st = stat()
        guard fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT
        }
        if (st.st_mode & S_IFMT) != S_IFDIR {
            return unlinkat(parentFD, name, 0) == 0
        }
        let childFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard childFD >= 0 else { return false }
        // fdopendir takes ownership of childFD on success; close manually on failure.
        guard let dir = fdopendir(childFD) else {
            close(childFD)
            return false
        }
        var ok = true
        while let entryPtr = readdir(dir) {
            let entryName = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if entryName == "." || entryName == ".." { continue }
            if !removeEntryAt(parentFD: dirfd(dir), name: entryName) {
                ok = false
            }
        }
        closedir(dir)
        guard ok else { return false }
        return unlinkat(parentFD, name, AT_REMOVEDIR) == 0
    }

    /// Walks `relPath` beneath `rootFD` strictly with `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)`,
    /// returning a pinned directory file descriptor (caller closes) or `-1` if any component is missing
    /// or a symlink.
    private static func openSubdirectoryNoFollow(rootPath: String, relPath: String) -> Int32 {
        var currentFD = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard currentFD >= 0 else { return -1 }
        for rawComponent in relPath.split(separator: "/") {
            let component = String(rawComponent)
            guard !component.isEmpty, component != ".", component != ".." else {
                close(currentFD)
                return -1
            }
            let nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            close(currentFD)
            guard nextFD >= 0 else { return -1 }
            currentFD = nextFD
        }
        return currentFD
    }

    /// Stages an isolated `0700` APFS copy-on-write snapshot of `repoRoot/<verifyCwd>/node_modules`
    /// under `snapshotRoot` (completely detached from the mutable host `node_modules` tree), then
    /// pins `worktreeURL/<verifyCwd>` with descriptor-relative `openat(..., O_DIRECTORY | O_NOFOLLOW)`
    /// and replaces `node_modules` solely via `unlinkat`/`mkdirat`/`symlinkat` so neither host mutation,
    /// an agent-planted link farm, nor a concurrent directory-to-symlink swap can redirect writes or
    /// deletions outside the worktree. Fails closed on ownership, mode, clone, symlink, or link errors.
    static func stageReadOnlyNodeModulesSnapshot(
        evalCase: CodingReplayCase,
        repoRoot: URL,
        worktreeURL: URL,
        snapshotRoot: URL,
        beforeDestMutationForTesting: (() -> Void)? = nil
    ) -> NodeModulesStageResult {
        guard let rel = evalCase.verifyCwd?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rel.isEmpty, rel != "." else { return .notNeeded }
        let hostNM = repoRoot.appendingPathComponent(rel, isDirectory: true).appendingPathComponent("node_modules", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: hostNM.path, isDirectory: &isDir), isDir.boolValue else { return .notNeeded }

        let canonicalHostNM = hostNM.resolvingSymlinksInPath()
        // Verify host node_modules is owner-owned and not group/world-writable before snapshotting.
        var st = stat()
        guard lstat(canonicalHostNM.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == getuid(),
              (st.st_mode & 0o022) == 0 else {
            return .failed("host node_modules failed owner/mode check")
        }

        // Perform the potentially slow COW snapshot clone BEFORE pinning/mutating the worktree
        // so the worktree mutation itself is strictly descriptor-pinned with zero path TOCTOU window.
        let key = SHA256.hash(data: Data(canonicalHostNM.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let snapshotBucket = snapshotRoot.appendingPathComponent("nm-\(key)", isDirectory: true)
        // Leaf directory MUST be named `node_modules` so Node's ESM resolver finds sibling packages
        // when walking ancestors of realpath-resolved symlinks inside the read-only snapshot.
        let snapshotDir = snapshotBucket.appendingPathComponent("node_modules", isDirectory: true)
        let fm = FileManager.default
        let canonicalSnapshot: URL
        let snapshotEntries: [String]
        do {
            try fm.createDirectory(at: snapshotBucket, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshotRoot.path)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshotBucket.path)
            for securedDir in [snapshotRoot.path, snapshotBucket.path] {
                var dirSt = stat()
                guard lstat(securedDir, &dirSt) == 0,
                      (dirSt.st_mode & S_IFMT) == S_IFDIR,
                      dirSt.st_uid == getuid(),
                      (dirSt.st_mode & 0o077) == 0 else {
                    return .failed("snapshot root failed 0700 owner/mode verification")
                }
            }
            if !fm.fileExists(atPath: snapshotDir.path) {
                // Prefer APFS clonefile copy-on-write (`/bin/cp -cR`); fall back to regular copyItem on non-APFS.
                let clone = try? ProcessRunner.run(
                    "/bin/cp",
                    ["-cR", canonicalHostNM.path, snapshotDir.path],
                    errorOutput: .discard,
                    timeout: 60
                )
                if clone?.succeeded != true {
                    try? fm.removeItem(at: snapshotDir)
                    try fm.copyItem(at: canonicalHostNM, to: snapshotDir)
                }
            }
            canonicalSnapshot = snapshotDir.resolvingSymlinksInPath()
            snapshotEntries = try fm.contentsOfDirectory(atPath: canonicalSnapshot.path)
        } catch {
            return .failed("snapshot copy failed")
        }

        // Pin `worktreeURL/<rel>` strictly via O_NOFOLLOW directory descriptors; fail closed if any component is a symlink.
        let canonicalWorktree = worktreeURL.resolvingSymlinksInPath().path
        let destParentFD = openSubdirectoryNoFollow(rootPath: canonicalWorktree, relPath: rel)
        guard destParentFD >= 0 else {
            return .failed("verifyCwd '\(rel)' missing or symlinked inside worktree")
        }
        defer { close(destParentFD) }

        // Test hook to simulate a concurrent directory->symlink swap AFTER openat pinned destParentFD.
        beforeDestMutationForTesting?()

        // Re-check that `rel` under `canonicalWorktree` still refers to the exact same (dev, ino)
        // pinned by `destParentFD` before mutating, catching any race swap even before unlinkat/mkdirat.
        var pinnedSt = stat()
        var pathSt = stat()
        let currentCheckFD = openSubdirectoryNoFollow(rootPath: canonicalWorktree, relPath: rel)
        if currentCheckFD < 0 {
            return .failed("verifyCwd '\(rel)' changed or replaced by symlink during staging")
        }
        let sameInode = fstat(destParentFD, &pinnedSt) == 0
            && fstat(currentCheckFD, &pathSt) == 0
            && pinnedSt.st_dev == pathSt.st_dev
            && pinnedSt.st_ino == pathSt.st_ino
        close(currentCheckFD)
        guard sameInode else {
            return .failed("verifyCwd '\(rel)' inode changed during staging (TOCTOU refusal)")
        }

        // Remove any agent-planted `node_modules` strictly relative to the pinned `destParentFD`.
        guard removeEntryAt(parentFD: destParentFD, name: "node_modules") else {
            return .failed("failed to clear pre-existing worktree node_modules")
        }
        guard mkdirat(destParentFD, "node_modules", 0o700) == 0 else {
            return .failed("failed to create fresh worktree node_modules directory")
        }
        let destNMFD = openat(destParentFD, "node_modules", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard destNMFD >= 0 else {
            return .failed("failed to open freshly created worktree node_modules")
        }
        defer { close(destNMFD) }

        let skippedWritableCaches: Set<String> = [".vite", ".vite-temp", ".cache", ".vitest"]
        for entry in snapshotEntries where !skippedWritableCaches.contains(entry) {
            let src = canonicalSnapshot.appendingPathComponent(entry).path
            guard symlinkat(src, destNMFD, entry) == 0 else {
                _ = removeEntryAt(parentFD: destParentFD, name: "node_modules")
                return .failed("failed to link snapshot entry '\(entry)'")
            }
        }
        return .staged([canonicalSnapshot.path])
    }

    private static func overlayReferenceTestPaths(
        testPaths: [String],
        referenceCommit: String,
        repoRoot: URL,
        worktreeURL: URL
    ) -> Bool {
        guard let refRev = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", repoRoot.path, "rev-parse", "--verify", "--quiet", "\(referenceCommit)^{commit}"],
            errorOutput: .discard,
            timeout: 15
        ), refRev.succeeded, !refRev.text.isEmpty else { return false }
        let canonicalRoot = worktreeURL.resolvingSymlinksInPath().path
        var allOK = true
        for rel in testPaths {
            guard let shown = try? ProcessRunner.run(
                "/usr/bin/git",
                ["-C", repoRoot.path, "show", "\(refRev.text):\(rel)"],
                errorOutput: .discard,
                timeout: 15
            ), shown.succeeded else {
                allOK = false
                continue
            }
            let dest = worktreeURL.appendingPathComponent(rel)
            let parent = dest.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let canonicalDestParent = parent.resolvingSymlinksInPath().path
            guard canonicalDestParent == canonicalRoot || canonicalDestParent.hasPrefix(canonicalRoot + "/") else {
                allOK = false
                continue
            }
            do {
                try shown.output.write(to: dest, options: .atomic)
            } catch {
                allOK = false
            }
        }
        return allOK
    }

    private static func countChangedFiles(in worktreeURL: URL) -> Int {
        guard let res = try? ProcessRunner.run(
            "/usr/bin/git",
            ["-C", worktreeURL.path, "status", "--porcelain"],
            errorOutput: .discard,
            timeout: 15
        ), res.succeeded else { return 0 }
        return res.text.split(whereSeparator: \.isNewline).filter { line in
            !line.isEmpty && !line.hasSuffix("/node_modules") && !line.hasSuffix(" node_modules")
        }.count
    }

    static func runVerifyCommand(
        evalCase: CodingReplayCase,
        worktreeURL: URL,
        repoRoot: URL,
        options: CodingReplayOptions,
        extraReadOnlySubpaths: [String] = []
    ) -> (passed: Bool, exitCode: Int32, tail: String) {
        let canonicalRoot = worktreeURL.resolvingSymlinksInPath().path
        let targetDir: URL
        if let rel = evalCase.verifyCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rel.isEmpty, rel != "." {
            let candidate = worktreeURL.appendingPathComponent(rel, isDirectory: true).resolvingSymlinksInPath()
            guard candidate.path == canonicalRoot || candidate.path.hasPrefix(canonicalRoot + "/") else {
                return (false, 126, "verifyCwd escaped worktree root")
            }
            targetDir = candidate
        } else {
            targetDir = worktreeURL
        }

        guard let rawExecutable = evalCase.verifyCommand.first,
              let executable = resolveExecutable(rawExecutable) else {
            return (false, 127, "Could not resolve verify executable '\(evalCase.verifyCommand.first ?? "")'")
        }
        let args = Array(evalCase.verifyCommand.dropFirst())

        if options.enforcePolicy {
            var policyCtx = AgentPolicyContext.current(workdir: worktreeURL.path)
            policyCtx.sandboxMode = options.sandboxMode
            policyCtx.sandboxVerified = options.sandboxMode.isActive && WorkspaceSandbox.isAvailableOnHost
            let commandText = ([executable] + args).joined(separator: " ")
            let req = CantripHomeActionRequest(kind: .shell, command: commandText, cwd: targetDir.path)
            let decision = AgentPolicyGate.decide(
                req,
                guardrail: nil,
                approval: .automatic,
                label: "CodingReplayEval",
                workdir: worktreeURL.path,
                context: policyCtx,
                evaluateHooks: false
            )
            switch decision {
            case .deny(let reason, _):
                return (false, 126, "Blocked by AgentPolicy: \(reason)")
            case .ask(let title, let detail, _, _, _):
                return (false, 126, "Approval-gated by AgentPolicy: \(title) (\(detail))")
            case .allow, .prompt:
                break
            }
        }

        var baseEnv = ProcessInfo.processInfo.environment
        // Strip Cantrip build-queue wrapper shims from PATH so Seatbelt-confined verification
        // commands resolve directly to /usr/bin/swiftc, /usr/bin/swift, /usr/bin/make, etc.
        baseEnv["PATH"] = Self.sandboxSafePATH(inherited: baseEnv["PATH"])
        baseEnv["NO_COLOR"] = "1"
        baseEnv["PYTHONDONTWRITEBYTECODE"] = "1"

        do {
            let res: ProcessRunner.Result
            if options.sandboxMode.isActive {
                guard WorkspaceSandbox.isAvailableOnHost else {
                    return (false, 126, "Seatbelt sandbox is required when sandbox mode is active.")
                }
                var extraRO = [repoRoot.appendingPathComponent(".git").resolvingSymlinksInPath().path]
                extraRO.append(contentsOf: extraReadOnlySubpaths)
                var launchArgs = args
                var extraEnvKeys: Set<String> = [
                    "NO_COLOR", "PYTHONDONTWRITEBYTECODE",
                    "CLANG_MODULE_CACHE_PATH", "SWIFTPM_MODULECACHE_OVERRIDE",
                ]
                var extraWritableSubpaths: [String] = []
                var extraExecSubpaths: [String] = []
                var extraWritableRegexes: [String] = []
                var allowManifestExec = false
                if URL(fileURLWithPath: executable).lastPathComponent == "swift",
                   let sub = args.first, (sub == "build" || sub == "test"),
                   let aug = try? TieredGatesEngine.toolchainSandboxAugmentation(
                       executable: executable,
                       arguments: args,
                       repoRoot: worktreeURL.path,
                       workdir: targetDir.path
                   ) {
                    launchArgs = aug.arguments
                    for (k, v) in aug.extraEnvironment { baseEnv[k] = v }
                    extraEnvKeys.formUnion(aug.extraAllowedEnvKeys)
                    extraRO.append(contentsOf: aug.extraReadOnlySubpaths)
                    extraWritableSubpaths.append(contentsOf: aug.extraWritableSubpaths)
                    extraExecSubpaths.append(contentsOf: aug.extraExecSubpaths)
                    extraWritableRegexes.append(contentsOf: aug.extraWritableRegexes)
                    allowManifestExec = aug.allowPrivateTempManifestExec
                }
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: executable,
                    arguments: launchArgs,
                    baseEnvironment: baseEnv,
                    workspace: worktreeURL.path,
                    mode: options.sandboxMode,
                    extraAllowedEnvKeys: extraEnvKeys,
                    extraReadOnlySubpaths: extraRO,
                    extraWritableSubpaths: extraWritableSubpaths,
                    extraWritableRegexes: extraWritableRegexes,
                    extraExecSubpaths: extraExecSubpaths,
                    includeDirHelperMachLookup: false,
                    allowPrivateTempManifestExec: allowManifestExec
                )
                defer { wrapped.materializedProfile.cleanup() }
                let privateTmpURL = URL(fileURLWithPath: wrapped.materializedProfile.profile.privateTempDir, isDirectory: true)
                let scratchHome = privateTmpURL.appendingPathComponent("home", isDirectory: true)
                let modCache = privateTmpURL.appendingPathComponent("mod-cache", isDirectory: true)
                try? FileManager.default.createDirectory(at: scratchHome, withIntermediateDirectories: true)
                try? FileManager.default.createDirectory(at: modCache, withIntermediateDirectories: true)
                var verifyEnv = wrapped.environment
                verifyEnv["HOME"] = scratchHome.path
                verifyEnv["CFFIXED_USER_HOME"] = scratchHome.path
                if verifyEnv["CLANG_MODULE_CACHE_PATH"] == nil {
                    verifyEnv["CLANG_MODULE_CACHE_PATH"] = modCache.path
                }
                if verifyEnv["SWIFTPM_MODULECACHE_OVERRIDE"] == nil {
                    verifyEnv["SWIFTPM_MODULECACHE_OVERRIDE"] = modCache.path
                }
                res = try ProcessRunner.run(
                    wrapped.executableURL.path,
                    wrapped.arguments,
                    environment: verifyEnv,
                    directory: targetDir,
                    errorOutput: .merge,
                    timeout: evalCase.effectiveTimeout
                )
            } else {
                let ptmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("cantrip-verify-tmp-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: ptmp, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: ptmp) }
                let scratchHome = ptmp.appendingPathComponent("home", isDirectory: true)
                try? FileManager.default.createDirectory(at: scratchHome, withIntermediateDirectories: true)
                var safeEnv = WorkspaceSandbox.sanitizedEnvironment(
                    from: baseEnv,
                    mode: .workspaceWrite,
                    privateTempDir: ptmp.path,
                    extraAllowedKeys: ["NO_COLOR", "PYTHONDONTWRITEBYTECODE"]
                )
                safeEnv["HOME"] = scratchHome.path
                safeEnv["CFFIXED_USER_HOME"] = scratchHome.path
                res = try ProcessRunner.run(
                    executable,
                    args,
                    environment: safeEnv,
                    directory: targetDir,
                    errorOutput: .merge,
                    timeout: evalCase.effectiveTimeout
                )
            }
            let tail = String(res.text.suffix(600)).replacingOccurrences(of: "\n", with: " | ")
            if res.timedOut {
                return (false, 124, "verification timed out after \(Int(evalCase.effectiveTimeout))s")
            }
            return (res.succeeded, res.status, tail)
        } catch {
            return (false, 127, error.localizedDescription)
        }
    }

    static func sandboxSafePATH(inherited: String?) -> String {
        let full = ToolPath.value(inherited: inherited)
        let filtered = full.split(separator: ":").filter { entry in
            let s = String(entry)
            return !s.contains("/.cache/Cantrip/build-queue") && !s.hasSuffix("/build-queue/bin")
        }
        return filtered.isEmpty ? "/usr/bin:/bin:/usr/sbin:/sbin" : filtered.joined(separator: ":")
    }

    private static func resolveExecutable(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        if trimmed.hasPrefix("/") {
            guard !trimmed.split(separator: "/").contains("..") else { return nil }
            let canonical = URL(fileURLWithPath: trimmed).standardizedFileURL.path
            return FileManager.default.isExecutableFile(atPath: canonical) ? canonical : nil
        }
        // Bare command names must never contain path separators (prevents ../../ traversal via PATH).
        guard !trimmed.contains("/") else { return nil }
        let searchPath = sandboxSafePATH(inherited: ProcessInfo.processInfo.environment["PATH"])
        for dir in searchPath.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(trimmed).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func stableEvalUUID(for caseID: String) -> UUID {
        var bytes = [UInt8](repeating: 0, count: 16)
        let utf8 = Array("cantrip-coding-eval:\(caseID)".utf8)
        for (i, b) in utf8.enumerated() {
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

    static func buildSummary(
        results: [HarnessEvalCaseResult],
        totalWallClockMS: Int,
        options: CodingReplayOptions
    ) -> CodingReplaySummary {
        let trials = min(max(options.trials, 1), 20)
        let passedCases = results.filter(\.passed)
        let passRate = results.isEmpty ? 0.0 : Double(passedCases.count) / Double(results.count)

        let perCasePassAt1: [Double] = results.map { item in
            if let p1 = item.metrics?.passAt1 { return p1 }
            return item.passed ? 1.0 : 0.0
        }
        let perCasePassPowK: [Double] = results.map { item in
            if let pk = item.metrics?.passPowK { return pk }
            return item.passed ? 1.0 : 0.0
        }
        let avgPassAt1 = perCasePassAt1.isEmpty ? 0.0 : perCasePassAt1.reduce(0, +) / Double(perCasePassAt1.count)
        let avgPassPowK = perCasePassPowK.isEmpty ? 0.0 : perCasePassPowK.reduce(0, +) / Double(perCasePassPowK.count)

        let solvedTurns = passedCases.compactMap { $0.metrics?.turns }.filter { $0 > 0 }
        let avgTurnsToDone: Double? = solvedTurns.isEmpty
            ? nil
            : Double(solvedTurns.reduce(0, +)) / Double(solvedTurns.count)

        let walls = results.map(\.durationMS).sorted()
        let medianWall: Int? = walls.isEmpty ? nil : walls[(walls.count - 1) / 2]

        let metricsList = results.compactMap(\.metrics)
        let ins = metricsList.compactMap(\.inputTokens)
        let cch = metricsList.compactMap(\.cachedTokens)
        let outs = metricsList.compactMap(\.outputTokens)
        let totalIn: Int? = ins.isEmpty ? nil : ins.reduce(0, +)
        let totalCached: Int? = cch.isEmpty ? nil : cch.reduce(0, +)
        let totalOut: Int? = outs.isEmpty ? nil : outs.reduce(0, +)
        let cacheHitRate: Double? = (totalIn != nil && totalCached != nil && totalIn! > 0)
            ? min(1.0, Double(totalCached!) / Double(totalIn!))
            : nil

        let costedResults = results.filter { $0.metrics?.costUSD != nil }
        let totalCost: Double? = costedResults.isEmpty
            ? nil
            : costedResults.compactMap { $0.metrics?.costUSD }.reduce(0, +)
        let solvedCosted = costedResults.filter(\.passed).count
        let costPerSolved: Double? = (totalCost != nil && solvedCosted > 0)
            ? totalCost! / Double(solvedCosted)
            : nil

        let toolCounts = metricsList.compactMap(\.toolCallCount)
        let totalToolCalls: Int? = toolCounts.isEmpty ? nil : toolCounts.reduce(0, +)
        let avgToolCalls: Double? = (totalToolCalls != nil && !results.isEmpty)
            ? Double(totalToolCalls!) / Double(results.count)
            : nil
        let toolErrors = metricsList.compactMap(\.toolErrorCount).reduce(0, +)
        let malformedCalls = metricsList.compactMap(\.malformedToolCallCount).reduce(0, +)
        let unreadEdits = metricsList.compactMap(\.readBeforeEditViolations).reduce(0, +)
        let policyDenials = metricsList.compactMap(\.policyDenials).reduce(0, +)

        let toolDenominator = max(totalToolCalls ?? 0, toolErrors + malformedCalls)
        let toolErrorRate: Double? = totalToolCalls == nil ? nil : (toolDenominator > 0 ? Double(toolErrors) / Double(toolDenominator) : 0.0)
        let malformedRate: Double? = totalToolCalls == nil ? nil : (toolDenominator > 0 ? Double(malformedCalls) / Double(toolDenominator) : 0.0)

        var diffBuckets: [String: [Double]] = [:]
        for item in results {
            guard let diff = item.metrics?.difficulty else { continue }
            let rate = item.metrics?.passAt1 ?? (item.passed ? 1.0 : 0.0)
            diffBuckets[diff.rawValue, default: []].append(rate)
        }
        let perDifficulty: [String: Double]? = diffBuckets.isEmpty
            ? nil
            : diffBuckets.mapValues { vals in vals.reduce(0, +) / Double(vals.count) }

        let reportedBackend = metricsList.compactMap(\.backend).first ?? options.backend?.rawValue
        let reportedModel = metricsList.compactMap(\.model).first ?? options.model
        let reportedTier = metricsList.compactMap(\.tier).first ?? options.tier?.rawValue
        let sampling: EvalSamplingConfig?
        if let localCfg = options.localConfig {
            sampling = localCfg.toSamplingConfig(trials: trials, effort: options.effort, tier: reportedTier)
        } else if !options.dryRun || trials > 1 || reportedModel != nil {
            sampling = EvalSamplingConfig(
                endpoint: nil,
                model: reportedModel,
                temperature: nil,
                maxTokens: nil,
                promptProfile: nil,
                systemPromptHash: nil,
                toolMode: nil,
                trials: trials,
                effort: options.effort,
                tier: reportedTier
            )
        } else {
            sampling = nil
        }

        return CodingReplaySummary(
            passRate: passRate,
            avgTurnsToDone: avgTurnsToDone,
            totalWallClockMS: totalWallClockMS,
            medianWallClockMS: medianWall,
            totalInputTokens: totalIn,
            totalCachedTokens: totalCached,
            totalOutputTokens: totalOut,
            cacheHitRate: cacheHitRate,
            totalCostUSD: totalCost,
            costPerSolvedCaseUSD: costPerSolved,
            backend: reportedBackend,
            model: reportedModel,
            tier: reportedTier,
            dryRun: options.dryRun,
            runID: nil,
            trials: trials,
            passAt1: avgPassAt1,
            passPowK: avgPassPowK,
            totalToolCalls: totalToolCalls,
            avgToolCallsPerCase: avgToolCalls,
            totalToolErrors: totalToolCalls == nil ? nil : toolErrors,
            totalMalformedToolCalls: totalToolCalls == nil ? nil : malformedCalls,
            toolErrorRate: toolErrorRate,
            malformedToolCallRate: malformedRate,
            totalReadBeforeEditViolations: unreadEdits > 0 ? unreadEdits : nil,
            totalPolicyDenials: policyDenials > 0 ? policyDenials : nil,
            perDifficultyPassRate: perDifficulty,
            sampling: sampling
        )
    }
}
