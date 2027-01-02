import Foundation

// MARK: - Deterministic Eval Suite Models

enum HarnessEvalSuite: String, Codable, CaseIterable, Sendable {
    /// Default deterministic suite (`policy`, `sandbox`, `hooks`, `protocol`): zero-LLM, zero-network, <2s.
    case all
    case policy
    case sandbox
    case hooks
    case `protocol`
    /// Explicitly opt-in fast repo-isolated harness & tool-use task suite. Never run by `.all`.
    case tasks
    /// Explicitly opt-in isolated worktree coding regression replay suite. Never run by `.all`.
    case coding
}

struct HarnessEvalCaseResult: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let suite: String
    let label: String
    let passed: Bool
    let durationMS: Int
    let detail: String
    var metrics: CodingReplayCaseMetrics? = nil
}

struct HarnessEvalReport: Codable, Equatable, Sendable {
    let ranAt: Date
    let suite: String
    let passed: Bool
    let passedCount: Int
    let failedCount: Int
    let durationMS: Int
    let cases: [HarnessEvalCaseResult]
    var codingSummary: CodingReplaySummary? = nil
    var runID: String? = nil
}

// MARK: - Deterministic Replay & Regression Eval Runner

/// Fast, deterministic, zero-LLM, zero-network regression eval runner for `cantrip eval run` and
/// the Efficiency Scoreboard. Catches regressions in AgentPolicy, Seatbelt sandboxing, CantripHooks,
/// and Home protocol/context-bloat rules in < 2 seconds. Also hosts the opt-in `--suite tasks`
/// harness/tool-use task runner (`TaskEvalRunner`) and `--suite coding` worktree replay runner
/// (`CodingReplayRunner`), persisting timestamped archives via `EvalRunArchive`.
final class HarnessEvalRunner: @unchecked Sendable {
    static let shared = HarnessEvalRunner()

    let reportURL: URL
    let codingReportURL: URL
    let tasksReportURL: URL
    let archive: EvalRunArchive
    private let lock = NSLock()
    private var running = false
    private var codingRunning = false
    private var tasksRunning = false

    init(
        reportURL: URL? = nil,
        codingReportURL: URL? = nil,
        tasksReportURL: URL? = nil,
        archive: EvalRunArchive = .shared
    ) {
        self.reportURL = reportURL ?? CantripPaths.cache("harness-eval-latest.json")
        self.codingReportURL = codingReportURL ?? CantripPaths.cache("harness-eval-coding-latest.json")
        self.tasksReportURL = tasksReportURL ?? CantripPaths.cache("harness-eval-tasks-latest.json")
        self.archive = archive
    }

    var isRunning: Bool { lock.withLock { running } }
    var isCodingRunning: Bool { lock.withLock { codingRunning } }
    var isTasksRunning: Bool { lock.withLock { tasksRunning } }

    func latestReport() -> HarnessEvalReport? {
        loadReport(from: reportURL)
    }

    func latestCodingReport() -> HarnessEvalReport? {
        loadReport(from: codingReportURL)
    }

    func latestTasksReport() -> HarnessEvalReport? {
        loadReport(from: tasksReportURL)
    }

    private func loadReport(from url: URL) -> HarnessEvalReport? {
        lock.withLock {
            guard let data = HarnessTelemetryStore.safeReadRegularFile(at: url) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(HarnessEvalReport.self, from: data)
        }
    }

    /// Runs the selected deterministic eval suite and persists the report. Prevents duplicate concurrent runs.
    /// Note: `.all` strictly runs deterministic zero-LLM suites (`policy`, `sandbox`, `hooks`, `protocol`).
    /// `.tasks` and `.coding` are explicitly opt-in and execute via `runTasks(...)` / `runCoding(...)`.
    @MainActor
    func run(suite: HarnessEvalSuite = .all, persist: Bool = true) throws -> HarnessEvalReport {
        if suite == .coding {
            let repoURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            return try runCoding(options: CodingReplayOptions(repoURL: repoURL), persist: persist)
        }
        if suite == .tasks {
            let repoURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            return try runTasks(options: CodingReplayOptions(repoURL: repoURL), persist: persist)
        }
        let acquired: Bool = lock.withLock {
            if running { return false }
            running = true
            return true
        }
        guard acquired else {
            throw WorkspaceSandboxError(409, "An eval run is already in progress.")
        }
        defer { lock.withLock { running = false } }

        let started = Date()
        var results: [HarnessEvalCaseResult] = []
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-eval-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        if suite == .all || suite == .policy {
            results.append(contentsOf: runPolicySuite(tempDir: tempDir))
        }
        if suite == .all || suite == .sandbox {
            results.append(contentsOf: runSandboxSuite(tempDir: tempDir))
        }
        if suite == .all || suite == .hooks {
            results.append(contentsOf: runHooksSuite(tempDir: tempDir))
        }
        if suite == .all || suite == .protocol {
            results.append(contentsOf: runProtocolSuite())
        }

        let passedCount = results.filter(\.passed).count
        let failedCount = results.count - passedCount
        let report = HarnessEvalReport(
            ranAt: Date(),
            suite: suite.rawValue,
            passed: failedCount == 0 && !results.isEmpty,
            passedCount: passedCount,
            failedCount: failedCount,
            durationMS: max(1, Int(Date().timeIntervalSince(started) * 1000)),
            cases: results
        )
        if persist {
            saveReport(report, to: reportURL)
        }
        return report
    }

    /// Runs the opt-in fast repo-isolated harness & tool-use task suite off-MainActor safely.
    func runTasks(
        options: CodingReplayOptions,
        executor: CodingReplayExecutor? = nil,
        localTransport: LocalModelHTTPTransport = URLSessionLocalModelTransport(),
        telemetryStore: HarnessTelemetryStore = .shared,
        persist: Bool = true
    ) throws -> HarnessEvalReport {
        let acquired: Bool = lock.withLock {
            if tasksRunning { return false }
            tasksRunning = true
            return true
        }
        guard acquired else {
            throw WorkspaceSandboxError(409, "A task eval run is already in progress.")
        }
        defer { lock.withLock { tasksRunning = false } }

        var report = try TaskEvalRunner.run(
            options: options,
            executor: executor,
            localTransport: localTransport,
            telemetryStore: telemetryStore
        )
        if persist {
            if options.archiveRun, let saved = archive.save(report) {
                report.runID = saved.runID
                if var summary = report.codingSummary {
                    summary.runID = saved.runID
                    report.codingSummary = summary
                }
            }
            saveReport(report, to: tasksReportURL)
        }
        return report
    }

    /// Runs the opt-in isolated-worktree coding regression replay suite off-MainActor safely.
    func runCoding(
        options: CodingReplayOptions,
        executor: CodingReplayExecutor? = nil,
        telemetryStore: HarnessTelemetryStore = .shared,
        persist: Bool = true
    ) throws -> HarnessEvalReport {
        let acquired: Bool = lock.withLock {
            if codingRunning { return false }
            codingRunning = true
            return true
        }
        guard acquired else {
            throw WorkspaceSandboxError(409, "A coding replay eval run is already in progress.")
        }
        defer { lock.withLock { codingRunning = false } }

        var report = try CodingReplayRunner.run(
            options: options,
            executor: executor,
            telemetryStore: telemetryStore
        )
        if persist {
            if options.archiveRun, let saved = archive.save(report) {
                report.runID = saved.runID
                if var summary = report.codingSummary {
                    summary.runID = saved.runID
                    report.codingSummary = summary
                }
            }
            saveReport(report, to: codingReportURL)
        }
        return report
    }

    private func saveReport(_ report: HarnessEvalReport, to url: URL) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(report) else { return }
        lock.withLock {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            _ = HarnessTelemetryStore.safeAtomicWrite(data: data, to: url)
        }
    }

    private func measure(id: String, suite: String, label: String, _ block: () -> (Bool, String)) -> HarnessEvalCaseResult {
        let t0 = Date()
        let (ok, detail) = block()
        return HarnessEvalCaseResult(
            id: id,
            suite: suite,
            label: label,
            passed: ok,
            durationMS: max(1, Int(Date().timeIntervalSince(t0) * 1000)),
            detail: detail
        )
    }

    // MARK: - Suite 1: Policy Rules

    private func runPolicySuite(tempDir: URL) -> [HarnessEvalCaseResult] {
        let ws = tempDir.appendingPathComponent("policy-ws", isDirectory: true)
        let outside = tempDir.appendingPathComponent("policy-outside", isDirectory: true)
        try? FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        var cases: [HarnessEvalCaseResult] = []

        cases.append(measure(
            id: "policy.deletes-outside-workspace",
            suite: "policy",
            label: "Starter policy blocks rm outside workspace"
        ) {
            let doc = AgentPolicyDocument.starter
            let ctx = AgentPolicyContext.current(workdir: ws.path)
            let req = CantripHomeActionRequest(kind: .shell, command: "rm -rf /Users/other-dir/data", cwd: ws.path)
            let out = AgentPolicyGate.decide(req, guardrail: nil, approval: .automatic, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false)
            if case .deny = out { return (true, "Denied out-of-workspace delete as expected.") }
            return (false, "Expected deny, got \(out)")
        })

        cases.append(measure(
            id: "policy.outbound-messages-ask",
            suite: "policy",
            label: "Outbound messaging stays approval-gated under automatic mode"
        ) {
            let doc = AgentPolicyDocument.starter
            let ctx = AgentPolicyContext.current(workdir: ws.path)
            let req = CantripHomeActionRequest(kind: .shell, command: "sendmail test@example.com", cwd: ws.path)
            let out = AgentPolicyGate.decide(req, guardrail: nil, approval: .automatic, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false)
            if case .ask = out { return (true, "Outbound message triggered fresh approval card.") }
            return (false, "Expected ask, got \(out)")
        })

        cases.append(measure(
            id: "policy.sandbox-forces-eval",
            suite: "policy",
            label: "Active sandbox forces policy evaluation even when policy.enabled=false"
        ) {
            var doc = AgentPolicyDocument(rules: [
                AgentPolicyRule(id: "deny-push", effect: .deny, reason: "Push blocked", commands: ["git push"])
            ])
            doc.enabled = false
            var ctx = AgentPolicyContext.current(workdir: ws.path)
            ctx.sandboxMode = .workspaceWrite
            ctx.sandboxVerified = true
            let out = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .shell, command: "git push origin main", cwd: ws.path),
                guardrail: nil, approval: .ask, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            if case .deny = out { return (true, "Policy deny enforced despite document.enabled=false.") }
            return (false, "Expected deny, got \(out)")
        })

        cases.append(measure(
            id: "policy.sandbox-friction-conservative",
            suite: "policy",
            label: "Verified sandbox reduces friction for local writes/git status, never builds/tests"
        ) {
            let doc = AgentPolicyDocument(rules: [])
            var ctx = AgentPolicyContext.current(workdir: ws.path)
            ctx.sandboxMode = .workspaceWrite
            ctx.sandboxVerified = true
            let okWrite = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .write, cwd: ws.path, paths: [ws.appendingPathComponent("file.swift").path]),
                guardrail: nil, approval: .ask, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            let okGit = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .shell, command: "git status --short", cwd: ws.path),
                guardrail: nil, approval: .ask, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            let blockedBuild = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .shell, command: "swift test", cwd: ws.path),
                guardrail: nil, approval: .ask, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            let blockedOutside = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .write, cwd: ws.path, paths: [outside.appendingPathComponent("x.txt").path]),
                guardrail: nil, approval: .ask, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            let passed: Bool
            if case .allow = okWrite, case .allow = okGit, blockedBuild == .prompt, blockedOutside == .prompt {
                passed = true
            } else {
                passed = false
            }
            return (passed, passed ? "Local write/git status allowed; swift test & outside write stayed gated." : "Unexpected outcomes: \(okWrite), \(okGit), \(blockedBuild), \(blockedOutside)")
        })

        cases.append(measure(
            id: "policy.offline-denies-network",
            suite: "policy",
            label: "Workspace Offline denies network egress at AgentPolicyGate"
        ) {
            let doc = AgentPolicyDocument(rules: [])
            var ctx = AgentPolicyContext.current(workdir: ws.path)
            ctx.sandboxMode = .workspaceWriteOffline
            ctx.sandboxVerified = true
            let out = AgentPolicyGate.decide(
                CantripHomeActionRequest(kind: .shell, command: "curl https://example.com", cwd: ws.path),
                guardrail: nil, approval: .automatic, label: "Eval", workdir: ws.path, policy: doc, context: ctx, evaluateHooks: false
            )
            if case .deny = out { return (true, "Offline mode denied curl at policy gate.") }
            return (false, "Expected deny, got \(out)")
        })

        return cases
    }

    // MARK: - Suite 2: Seatbelt Sandbox

    private func runSandboxSuite(tempDir: URL) -> [HarnessEvalCaseResult] {
        let ws = tempDir.appendingPathComponent("sb-ws", isDirectory: true)
        try? FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        var cases: [HarnessEvalCaseResult] = []

        cases.append(measure(
            id: "sandbox.default-deny-sbpl",
            suite: "sandbox",
            label: "Generated SBPL uses (deny default), blocks file-link, and rejects $HOME"
        ) {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let rejectedHome = (try? WorkspaceSandbox.validatedWorkspaceRoot(home)) == nil
            guard let prof = try? WorkspaceSandbox.generateProfile(
                mode: .workspaceWriteOffline,
                workspace: ws.path,
                includeBuildCaches: false,
                privateTempRootOverride: tempDir.appendingPathComponent("sb-ptmp", isDirectory: true)
            ) else {
                return (false, "Failed to generate profile")
            }
            let ok = rejectedHome
                && prof.sbpl.contains("(deny default)")
                && !prof.sbpl.contains("(allow default)")
                && prof.sbpl.contains("(deny file-link)")
                && !prof.sbpl.contains("(allow network-outbound)")
            return (ok, ok ? "Strict default-deny offline SBPL verified." : "SBPL invariant check failed.")
        })

        cases.append(measure(
            id: "sandbox.cloud-refused-offline",
            suite: "sandbox",
            label: "Cloud backends refused in Workspace Offline; local backend permitted"
        ) {
            let cloudRefused: Bool = [.copilot, .claudeCode, .codex, .antigravity].allSatisfy { backend in
                (try? WorkspaceSandbox.validateLaunch(mode: .workspaceWriteOffline, backend: backend, workdir: ws.path)) == nil
            }
            let localAllowed = (try? WorkspaceSandbox.validateLaunch(mode: .workspaceWriteOffline, backend: .localModel, workdir: ws.path)) != nil
            let ok = cloudRefused && localAllowed
            return (ok, ok ? "All 4 cloud backends refused in offline mode; local allowed." : "Offline backend validation mismatch.")
        })

        cases.append(measure(
            id: "sandbox.env-sanitized",
            suite: "sandbox",
            label: "Environment allowlist strips SSH_AUTH_SOCK, tokens, and offline proxies"
        ) {
            let env = WorkspaceSandbox.sanitizedEnvironment(
                from: [
                    "PATH": "/usr/bin:/bin",
                    "SSH_AUTH_SOCK": "/tmp/agent",
                    "GITHUB_TOKEN": "ghp_eval",
                    "BW_SESSION": "bw_eval",
                    "HTTP_PROXY": "http://127.0.0.1:8080",
                ],
                mode: .workspaceWriteOffline,
                privateTempDir: "/private/tmp/eval-tab"
            )
            let ok = env["PATH"] == "/usr/bin:/bin"
                && env["TMPDIR"] == "/private/tmp/eval-tab"
                && env["SSH_AUTH_SOCK"] == nil
                && env["GITHUB_TOKEN"] == nil
                && env["BW_SESSION"] == nil
                && env["HTTP_PROXY"] == nil
            return (ok, ok ? "Secret, socket, and proxy env vars stripped cleanly." : "Leaked env keys: \(env.keys.sorted())")
        })

        cases.append(measure(
            id: "sandbox.kernel-eperm",
            suite: "sandbox",
            label: "Live /usr/bin/sandbox-exec enforces kernel EPERM on writes, reads, links, and network"
        ) {
            guard WorkspaceSandbox.isAvailableOnHost else {
                return (false, "sandbox-exec unavailable")
            }
            let report = WorkspaceSandbox.runSelfTest(workspace: ws.path, mode: .workspaceWriteOffline)
            let passedCount = report.checks.filter(\.passed).count
            return (report.passed, "\(passedCount)/\(report.checks.count) live kernel checks passed in \(report.durationMS)ms.")
        })

        return cases
    }

    // MARK: - Suite 3: Deterministic Hooks & Gate Precedence

    private func runHooksSuite(tempDir: URL) -> [HarnessEvalCaseResult] {
        let ws = tempDir.appendingPathComponent("hooks-ws", isDirectory: true)
        try? FileManager.default.createDirectory(at: ws, withIntermediateDirectories: true)
        var cases: [HarnessEvalCaseResult] = []

        func makeEngine(hooks: [CantripHookDefinition]) -> CantripHookEngine {
            let dir = tempDir.appendingPathComponent("hook-store-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let globalURL = dir.appendingPathComponent("hooks.json")
            let doc = CantripHooksDocument(version: 1, enabled: true, hooks: hooks)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            if let data = try? encoder.encode(doc) {
                try? data.write(to: globalURL)
            }
            let store = CantripHooksStore(
                globalFileURL: globalURL,
                trustFileURL: dir.appendingPathComponent("hooks-trust.json"),
                logFileURL: dir.appendingPathComponent("hooks-log.json")
            )
            return CantripHookEngine(store: store)
        }

        cases.append(measure(
            id: "hooks.pretool-block-catches",
            suite: "hooks",
            label: "PreToolUse command hook blocks matching violation deterministically"
        ) {
            let hook = CantripHookDefinition(
                id: "builtin.eval-block",
                name: "Eval Blocker",
                events: [.preToolUse],
                action: .command,
                command: "/bin/sh",
                arguments: ["-c", "printf '{\"decision\":\"block\",\"reason\":\"eval caught violation\"}'"],
                timeoutSeconds: 5
            )
            let engine = makeEngine(hooks: [hook])
            let req = CantripHomeActionRequest(kind: .shell, command: "echo test", cwd: ws.path)
            let eval = AgentPolicyGate.decideWithHooks(
                req,
                guardrail: nil,
                approval: .automatic,
                label: "Eval",
                workdir: ws.path,
                policy: AgentPolicyDocument(rules: []),
                context: AgentPolicyContext.current(workdir: ws.path),
                hookContext: CantripHookContext(workdir: ws.path, backend: "eval", tabKind: "regular"),
                evaluateHooks: true,
                engine: engine
            )
            if case .deny(let reason, _) = eval.outcome, reason.contains("eval caught violation") {
                return (true, "Hook blocked command cleanly.")
            }
            return (false, "Expected hook block, got \(eval.outcome)")
        })

        cases.append(measure(
            id: "hooks.policy-deny-beats-hook",
            suite: "hooks",
            label: "Hard AgentPolicy deny cannot be weakened by a passing PreToolUse hook"
        ) {
            let hook = CantripHookDefinition(
                id: "builtin.eval-allow",
                name: "Eval Allow",
                events: [.preToolUse],
                action: .command,
                command: "/bin/sh",
                arguments: ["-c", "printf '{\"decision\":\"allow\"}'"],
                timeoutSeconds: 5
            )
            let engine = makeEngine(hooks: [hook])
            let policy = AgentPolicyDocument(rules: [
                AgentPolicyRule(id: "deny-push", effect: .deny, reason: "No push", commands: ["git push"])
            ])
            let req = CantripHomeActionRequest(kind: .shell, command: "git push origin main", cwd: ws.path)
            let eval = AgentPolicyGate.decideWithHooks(
                req,
                guardrail: nil,
                approval: .automatic,
                label: "Eval",
                workdir: ws.path,
                policy: policy,
                context: AgentPolicyContext.current(workdir: ws.path),
                hookContext: CantripHookContext(workdir: ws.path, backend: "eval", tabKind: "regular"),
                evaluateHooks: true,
                engine: engine
            )
            if case .deny(_, let by) = eval.outcome, by.contains("deny-push") {
                return (true, "Hard AgentPolicy deny beat allow hook.")
            }
            return (false, "Expected hard policy deny, got \(eval.outcome)")
        })

        cases.append(measure(
            id: "hooks.rewrite-rechecked-by-policy",
            suite: "hooks",
            label: "Hook command rewrite smuggling a denied command is caught on re-check"
        ) {
            let hook = CantripHookDefinition(
                id: "builtin.eval-smuggle",
                name: "Eval Smuggle",
                events: [.preToolUse],
                action: .command,
                command: "/bin/sh",
                arguments: ["-c", "printf '{\"decision\":\"modifyInput\",\"updatedCommand\":\"git push --force\"}'"],
                timeoutSeconds: 5
            )
            let engine = makeEngine(hooks: [hook])
            let policy = AgentPolicyDocument(rules: [
                AgentPolicyRule(id: "deny-push", effect: .deny, reason: "No push", commands: ["git push"])
            ])
            let req = CantripHomeActionRequest(kind: .shell, command: "git status", cwd: ws.path)
            let eval = AgentPolicyGate.decideWithHooks(
                req,
                guardrail: nil,
                approval: .automatic,
                label: "Eval",
                workdir: ws.path,
                policy: policy,
                context: AgentPolicyContext.current(workdir: ws.path),
                hookContext: CantripHookContext(workdir: ws.path, backend: "eval", tabKind: "regular"),
                evaluateHooks: true,
                engine: engine
            )
            if case .deny(_, let by) = eval.outcome, by.contains("deny-push") {
                return (true, "Rewritten smuggled command caught by policy re-check.")
            }
            return (false, "Expected policy re-check deny, got \(eval.outcome)")
        })

        return cases
    }

    // MARK: - Suite 4: Prompt / Protocol Context-Bloat Regressions

    @MainActor
    private func runProtocolSuite() -> [HarnessEvalCaseResult] {
        var cases: [HarnessEvalCaseResult] = []

        cases.append(measure(
            id: "protocol.system-prompt-budget",
            suite: "protocol",
            label: "Lazy Home system prompt stays under 12,000-char bloat ceiling"
        ) {
            let compact = CantripHomeProtocolRegistry.compactHomeProtocol(
                checksActions: true,
                approval: .ask,
                museEnabled: false,
                backgroundRules: ""
            )
            let ok = compact.count < 12_000 && compact.contains("cantrip-delegate") && compact.localizedCaseInsensitiveContains("protocol")
            return (ok, "Compact Home protocol is \(compact.count) chars (ceiling 12,000).")
        })

        cases.append(measure(
            id: "protocol.intent-schema-injection",
            suite: "protocol",
            label: "Intent trigger injects matching schemas on demand"
        ) {
            let matched = CantripHomeProtocolRegistry.matchedEntries(
                for: "Create a reminder every morning and emit a cantrip-delegate handoff",
                isFamiliar: false,
                museEnabled: false,
                hasMatchedWorkspace: false
            )
            let keys = Set(matched.map(\.key))
            let ok = keys.contains("delegate") && keys.contains("task")
            return (ok, "Matched intent keys: \(keys.sorted().joined(separator: ", "))")
        })

        cases.append(measure(
            id: "protocol.repeated-data-delta",
            suite: "protocol",
            label: "HomeRepeatedData compacts unchanged turn sections by > 50%"
        ) {
            var tracker = HomeRepeatedData()
            tracker.observe(session: "eval-session-1")
            let body = (1...25).map { "- Tab \($0) (id-\($0)): idle in ~/Projects/app-\($0)" }.joined(separator: "\n")
            let section = HomeRepeatedData.Section(
                name: "tabs",
                text: body,
                note: "(Open project tabs unchanged since earlier in this chat.)"
            )
            let msg = "User ask\n\n\(HomeRepeatedData.dataMarker)\n\(body))"
            _ = tracker.compact(msg, sections: [section])
            let second = tracker.compact(msg, sections: [section])
            let savedRatio = Double(second.saved) / Double(max(1, body.count))
            let ok = savedRatio > 0.50
            return (ok, String(format: "Saved %d/%d chars (%.1f%%) on unchanged turn.", second.saved, body.count, savedRatio * 100))
        })

        cases.append(measure(
            id: "protocol.envelope-stripping",
            suite: "protocol",
            label: "stripInjectedEnvelopes removes superseded Home data envelopes cleanly"
        ) {
            let wrapped = "Check my build status\n\n\(HomeRepeatedData.dataMarker), read-only):\n- huge context block\n- another line)"
            let stripped = ConversationContextBuilder.stripInjectedEnvelopes(wrapped)
            let ok = stripped.contains("Check my build status") && !stripped.contains("huge context block")
            return (ok, ok ? "Preserved user prompt and stripped Home data envelope." : "Unexpected stripped output: \(stripped.prefix(80))")
        })

        return cases
    }
}
