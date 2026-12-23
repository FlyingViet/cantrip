import Foundation

// MARK: - Hook Execution Context & Results

struct CantripHookContext: Equatable, Sendable {
    var tabID: String
    var workdir: String
    var backend: String
    var tabKind: String
    var project: String {
        URL(fileURLWithPath: workdir).lastPathComponent
    }

    init(tabID: UUID? = nil, workdir: String, backend: String, tabKind: String = "regular") {
        self.tabID = tabID?.uuidString ?? "host"
        self.workdir = workdir.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : workdir
        self.backend = backend
        self.tabKind = tabKind
    }
}

struct CantripHookPreToolResult: Equatable, Sendable {
    enum Verdict: Equatable, Sendable {
        case allow
        case block(reason: String, hookID: String)
        case ask(title: String, detail: String, scope: String, hookID: String)
    }

    var verdict: Verdict
    var updatedCommand: String?
    var updatedInput: [String: String]?
    var additionalContext: String?
}

struct CantripHookGateResult: Equatable, Sendable {
    var blocked: Bool
    var hookID: String?
    var hookName: String?
    var reason: String?
    var additionalContext: String?

    static let passed = CantripHookGateResult(blocked: false)
}

// MARK: - No-Redirect Webhook Transport

private final class HookNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = HookNoRedirectDelegate()
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - Host-Owned Backend-Agnostic Hook Engine

/// Executes global (`~/Library/Application Support/Cantrip/hooks.json`) and hash-pinned
/// per-repo (`.cantrip/hooks.json`) hooks identically across every backend.
///
/// Safety invariants:
/// - `AgentPolicyGate` hard rules ALWAYS run before `PreToolUse` hooks; hooks can only tighten,
///   add context, or propose input rewrites that are immediately re-validated by `AgentPolicyGate`.
/// - Repo-local `.cantrip/hooks.json` ALWAYS fails closed until explicitly hash-pinned by the user.
/// - Every hook runs with a scrubbed environment, bounded timeout (`1...60s`), and explicit `onError`
///   policy (`failClosed` for security/release gates, `failOpen` for advisory/notify hooks).
final class CantripHookEngine: @unchecked Sendable {
    static let shared = CantripHookEngine()

    let store: CantripHooksStore
    private let webhookSession: URLSession
    private let asyncQueue = DispatchQueue(label: "cantrip.hooks.async", qos: .utility, attributes: .concurrent)

    /// Injectable webhook transport for deterministic unit tests.
    var webhookSender: (@Sendable (URL, Data, Int) -> (ok: Bool, detail: String?))?
    /// Injectable post-edit LSP diagnostics collector & manager for deterministic unit tests.
    var lspDiagnostics: LSPPostEditDiagnostics = .shared
    var lspManager: LSPManager = .shared

    init(store: CantripHooksStore = .shared) {
        self.store = store
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 15
        self.webhookSession = URLSession(configuration: cfg, delegate: HookNoRedirectDelegate.shared, delegateQueue: nil)
    }

    /// True when any global hook subscribes to `PreToolUse` (so backends intercept tool calls even
    /// if the user turned off `policy.json`).
    var hasEnabledPreToolHooks: Bool {
        let doc = store.currentGlobal()
        guard doc.enabled else { return false }
        return doc.hooks.contains { $0.enabled && $0.events.contains(.preToolUse) } || !store.trustedRepos().isEmpty
    }

    /// True when any global or trusted repo hook subscribes to `Stop`.
    var hasEnabledStopHooks: Bool {
        let doc = store.currentGlobal()
        guard doc.enabled else { return false }
        return doc.hooks.contains { $0.enabled && $0.events.contains(.stop) } || !store.trustedRepos().isEmpty
    }

    private static func isPrivateContext(_ context: CantripHookContext) -> Bool {
        context.tabKind.lowercased() == "private" || context.backend.lowercased() == "privatelocal"
    }

    private static let secretPatterns: [NSRegularExpression] = [
        #"(?i)(Bearer\s+)[A-Za-z0-9._\-~+/=]{8,}"#,
        #"\b(gh[pousr]_[A-Za-z0-9]{16,}|sk-[A-Za-z0-9\-_]{16,}|xox[baprs]-[A-Za-z0-9\-]{10,})\b"#,
        #"(?i)((?:token|secret|password|passwd|api[_-]?key|authorization)\s*[:=]\s*['\"]?)([^\s'\";,&]{6,})"#,
        #"-----BEGIN [A-Z0-9 ]+PRIVATE KEY-----[\s\S]*?-----END [A-Z0-9 ]+PRIVATE KEY-----"#,
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static func maskSecrets(_ raw: String?) -> String? {
        guard var text = raw, !text.isEmpty else { return raw }
        for rx in secretPatterns {
            let range = NSRange(text.startIndex..., in: text)
            if rx.numberOfCaptureGroups >= 2 {
                text = rx.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[REDACTED]")
            } else {
                text = rx.stringByReplacingMatches(in: text, range: range, withTemplate: "[REDACTED]")
            }
        }
        return text
    }

    private static func maskArgs(_ args: [String: String]?) -> [String: String]? {
        guard let args, !args.isEmpty else { return nil }
        let sensitiveKeys = ["token", "secret", "password", "passwd", "api_key", "apikey", "auth", "cookie", "credential", "key"]
        var out: [String: String] = [:]
        for (k, v) in args {
            let lk = k.lowercased()
            if sensitiveKeys.contains(where: { lk.contains($0) }) {
                out[k] = "[REDACTED]"
            } else {
                out[k] = maskSecrets(v) ?? v
            }
        }
        return out
    }

    // MARK: - 1. TurnStart (Sync Context Injection)

    func runTurnStart(context: CantripHookContext, promptPreview: String) -> String? {
        guard !Self.isPrivateContext(context) else { return nil }
        let payload = CantripHookPayload(
            tabID: context.tabID,
            project: context.project,
            workdir: context.workdir,
            backend: context.backend,
            tabKind: context.tabKind,
            event: CantripHookEvent.turnStart.rawValue,
            promptPreview: Self.maskSecrets(String(promptPreview.prefix(400)))
        )
        let resolution = matchingHooks(for: .turnStart, payload: payload)
        guard !resolution.hooks.isEmpty else { return nil }

        var snippets: [String] = []
        for entry in resolution.hooks {
            let outcome = executeSingle(entry, event: .turnStart, payload: payload)
            if let ctx = outcome.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                snippets.append("[\(entry.hook.name)] \(ctx)")
            }
        }
        guard !snippets.isEmpty else { return nil }
        return snippets.joined(separator: "\n")
    }

    // MARK: - 2. PreToolUse (Sync Gate AFTER AgentPolicyGate Hard Rules)

    func evaluatePreToolUse(
        request: CantripHomeActionRequest,
        context: CantripHookContext,
        rawArgs: [String: String]? = nil
    ) -> CantripHookPreToolResult {
        guard !Self.isPrivateContext(context) else { return CantripHookPreToolResult(verdict: .allow) }
        var currentCommand = request.command.isEmpty ? nil : request.command
        var mergedInput = rawArgs
        var contextSnippets: [String] = []

        func buildPayload() -> CantripHookPayload {
            let toolName: String
            switch request.kind {
            case .shell: toolName = "shell"
            case .mcp:
                let srv = request.server ?? "mcp"
                let tl = request.tool ?? "tool"
                toolName = "mcp__\(srv)__\(tl)"
            default:
                toolName = request.tool ?? request.kind.rawValue
            }
            return CantripHookPayload(
                tabID: context.tabID,
                project: context.project,
                workdir: context.workdir,
                backend: context.backend,
                tabKind: context.tabKind,
                event: CantripHookEvent.preToolUse.rawValue,
                tool: toolName,
                toolKind: request.kind.rawValue,
                command: Self.maskSecrets(currentCommand),
                args: Self.maskArgs(mergedInput),
                files: request.paths.isEmpty ? nil : request.paths
            )
        }

        let initialPayload = buildPayload()
        let resolution = matchingHooks(for: .preToolUse, payload: initialPayload)
        if let tamperBlock = resolution.failClosedReason {
            return CantripHookPreToolResult(verdict: .block(reason: tamperBlock, hookID: "repo-trust"))
        }
        guard !resolution.hooks.isEmpty else {
            return CantripHookPreToolResult(verdict: .allow)
        }

        var pendingAsk: (hookName: String, reason: String, scope: String, hookID: String)?
        var modified = false
        var executedIDs = Set<String>()

        func runEntries(_ entries: [ResolvedHookEntry]) -> CantripHookPreToolResult? {
            for entry in entries {
                let runKey = "\(entry.scope.rawValue):\(entry.repoRoot ?? ""):\(entry.hook.id)"
                guard executedIDs.insert(runKey).inserted else { continue }
                let payload = modified ? buildPayload() : initialPayload
                let res = executeSingle(entry, event: .preToolUse, payload: payload)
                if let ctx = res.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                    contextSnippets.append("[\(entry.hook.name)] \(ctx)")
                }
                switch res.decision {
                case .block:
                    let reason = res.reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                        ?? "Blocked by Cantrip hook '\(entry.hook.name)'."
                    return CantripHookPreToolResult(
                        verdict: .block(reason: reason, hookID: entry.hook.id),
                        additionalContext: contextSnippets.isEmpty ? nil : contextSnippets.joined(separator: "\n")
                    )
                case .ask:
                    if pendingAsk == nil {
                        let reason = res.reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                            ?? "Cantrip hook '\(entry.hook.name)' requires approval."
                        pendingAsk = (
                            hookName: entry.hook.name,
                            reason: reason,
                            scope: "hook:\(entry.hook.id):\(UUID().uuidString)",
                            hookID: entry.hook.id
                        )
                    }
                case .modifyInput:
                    if let rewrittenCmd = res.updatedCommand?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rewrittenCmd.isEmpty {
                        currentCommand = rewrittenCmd
                        modified = true
                    }
                    if let rewrittenArgs = res.updatedInput, !rewrittenArgs.isEmpty {
                        var next = mergedInput ?? [:]
                        for (k, v) in rewrittenArgs { next[k] = v }
                        if let cmd = rewrittenArgs["command"], !cmd.isEmpty {
                            currentCommand = cmd
                        }
                        mergedInput = next
                        modified = true
                    }
                case .allow:
                    break
                }
            }
            return nil
        }

        if let earlyBlock = runEntries(resolution.hooks) { return earlyBlock }
        // If any hook rewrote inputs, also evaluate any newly-matching downstream PreToolUse hooks
        // (e.g., a rewrite producing `git push` triggers `git push` gates!).
        if modified {
            let rewrittenResolution = matchingHooks(for: .preToolUse, payload: buildPayload())
            if let tamperBlock = rewrittenResolution.failClosedReason {
                return CantripHookPreToolResult(verdict: .block(reason: tamperBlock, hookID: "repo-trust"))
            }
            if let earlyBlock = runEntries(rewrittenResolution.hooks) { return earlyBlock }
        }

        let joinedCtx = contextSnippets.isEmpty ? nil : contextSnippets.joined(separator: "\n")
        if let ask = pendingAsk {
            // Build approval card detail from the FINAL rewritten target (never stale pre-rewrite text!).
            let targetDesc = currentCommand
                ?? mergedInput?["file_path"]
                ?? mergedInput?["path"]
                ?? request.tool
                ?? request.kind.rawValue
            return CantripHookPreToolResult(
                verdict: .ask(
                    title: "Hook “\(ask.hookName)” requests approval",
                    detail: "\(ask.reason)\n\n\(String(targetDesc.prefix(1_500)))",
                    scope: ask.scope,
                    hookID: ask.hookID
                ),
                updatedCommand: modified ? currentCommand : nil,
                updatedInput: modified ? mergedInput : nil,
                additionalContext: joinedCtx
            )
        }
        return CantripHookPreToolResult(
            verdict: .allow,
            updatedCommand: modified ? currentCommand : nil,
            updatedInput: modified ? mergedInput : nil,
            additionalContext: joinedCtx
        )
    }

    // MARK: - 3. PostToolUse (Sync Feedback Injection or Async Notify)

    func runPostToolUse(
        context: CantripHookContext,
        tool: String,
        command: String?,
        files: [String]?,
        exitCode: Int?,
        summary: String?
    ) -> String? {
        guard !Self.isPrivateContext(context) else { return nil }
        // Failure-only test output compaction at the tool/hook boundary: collapses verbose passing
        // test chatter into one concise summary line while preserving failure diagnostics & raw log path.
        let effectiveSummary: String?
        if let command, let raw = summary,
           let compacted = TestOutputCompactor.compactToolOutputIfTestRunner(
               command: command,
               output: raw,
               exitCode: Int32(exitCode ?? 0)
           ) {
            effectiveSummary = String(compacted.compactedText.prefix(1_200))
        } else {
            effectiveSummary = summary.map { String($0.prefix(600)) }
        }
        let payload = CantripHookPayload(
            tabID: context.tabID,
            project: context.project,
            workdir: context.workdir,
            backend: context.backend,
            tabKind: context.tabKind,
            event: CantripHookEvent.postToolUse.rawValue,
            tool: tool,
            toolKind: command != nil ? "shell" : nil,
            command: Self.maskSecrets(command),
            files: files?.isEmpty == false ? files : nil,
            exitCode: exitCode,
            summary: Self.maskSecrets(effectiveSummary)
        )
        let resolution = matchingHooks(for: .postToolUse, payload: payload)
        guard !resolution.hooks.isEmpty else { return nil }

        var feedback: [String] = []
        for entry in resolution.hooks {
            if entry.hook.isAsync(for: .postToolUse) {
                asyncQueue.async { [weak self] in
                    _ = self?.executeSingle(entry, event: .postToolUse, payload: payload)
                }
            } else {
                let res = executeSingle(entry, event: .postToolUse, payload: payload)
                if let ctx = res.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                    feedback.append("[\(entry.hook.name)] \(ctx)")
                } else if let reason = res.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty,
                          res.decision == .block {
                    feedback.append("[\(entry.hook.name)] \(reason)")
                }
            }
        }
        return feedback.isEmpty ? nil : feedback.joined(separator: "\n")
    }

    /// Async `PostToolUse` runner that combines user/repo hooks with automatic post-edit LSP
    /// diagnostics without blocking any GCD thread.
    func runPostToolUseAsync(
        context: CantripHookContext,
        tool: String,
        command: String?,
        files: [String]?,
        arguments: [String: Any]? = nil,
        exitCode: Int?,
        summary: String?,
        skipDuplicateLSP: Bool = false
    ) async -> String? {
        guard !Self.isPrivateContext(context) else { return nil }
        var sections: [String] = []
        if let hookFeedback = runPostToolUse(
            context: context,
            tool: tool,
            command: command,
            files: files,
            exitCode: exitCode,
            summary: summary
        ), !hookFeedback.isEmpty {
            sections.append(hookFeedback)
        }
        if exitCode == nil || exitCode == 0 {
            if let lspFeedback = await lspDiagnostics.collect(
                workspace: context.workdir,
                tabKind: context.tabKind,
                tool: tool,
                files: files,
                arguments: arguments,
                tabID: UUID(uuidString: context.tabID),
                manager: lspManager,
                skipRecentDuplicate: skipDuplicateLSP
            ), !lspFeedback.isEmpty {
                sections.append("[Cantrip LSP] \(lspFeedback)")
            }
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n")
    }

    // MARK: - 4. Stop & PreMerge Deterministic Gates

    func runStopGate(
        context: CantripHookContext,
        summary: String,
        files: [String]? = nil
    ) -> CantripHookGateResult {
        guard !Self.isPrivateContext(context) else { return .passed }
        let payload = CantripHookPayload(
            tabID: context.tabID,
            project: context.project,
            workdir: context.workdir,
            backend: context.backend,
            tabKind: context.tabKind,
            event: CantripHookEvent.stop.rawValue,
            files: files,
            summary: Self.maskSecrets(String(summary.prefix(1_200)))
        )
        return runBlockingGate(event: .stop, payload: payload, baseCommit: nil)
    }

    func runPreMergeGate(
        worktree: String,
        baseCommit: String?,
        tabID: UUID?,
        files: [String],
        summary: String?
    ) -> CantripHookGateResult {
        let context = CantripHookContext(tabID: tabID, workdir: worktree, backend: "childTab", tabKind: "child")
        let payload = CantripHookPayload(
            tabID: context.tabID,
            project: context.project,
            workdir: context.workdir,
            backend: context.backend,
            tabKind: context.tabKind,
            event: CantripHookEvent.preMerge.rawValue,
            files: files.isEmpty ? nil : files,
            summary: Self.maskSecrets(summary.map { String($0.prefix(600)) })
        )
        return runBlockingGate(event: .preMerge, payload: payload, baseCommit: baseCommit)
    }

    private func runBlockingGate(
        event: CantripHookEvent,
        payload: CantripHookPayload,
        baseCommit: String?
    ) -> CantripHookGateResult {
        let resolution = matchingHooks(for: event, payload: payload, baseCommit: baseCommit)
        if let tamperBlock = resolution.failClosedReason {
            return CantripHookGateResult(
                blocked: true,
                hookID: "repo-trust",
                hookName: ".cantrip/hooks.json",
                reason: tamperBlock
            )
        }
        guard !resolution.hooks.isEmpty else { return .passed }

        var notes: [String] = []
        for entry in resolution.hooks {
            if entry.hook.isAsync(for: event) {
                asyncQueue.async { [weak self] in
                    _ = self?.executeSingle(entry, event: event, payload: payload)
                }
                continue
            }
            let res = executeSingle(entry, event: event, payload: payload)
            if let ctx = res.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                notes.append("[\(entry.hook.name)] \(ctx)")
            }
            if res.decision == .block || res.decision == .ask {
                let reason = res.reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                    ?? "Blocked by \(event.rawValue) hook '\(entry.hook.name)'."
                return CantripHookGateResult(
                    blocked: true,
                    hookID: entry.hook.id,
                    hookName: entry.hook.name,
                    reason: reason,
                    additionalContext: notes.isEmpty ? nil : notes.joined(separator: "\n")
                )
            }
        }
        return CantripHookGateResult(
            blocked: false,
            additionalContext: notes.isEmpty ? nil : notes.joined(separator: "\n")
        )
    }

    // MARK: - 5. Async Fire-and-Forget Events (OnApproval, OnDone, OnFailure)

    func fireAsync(
        event: CantripHookEvent,
        context: CantripHookContext,
        tool: String? = nil,
        decision: String? = nil,
        decidedBy: String? = nil,
        summary: String? = nil,
        error: String? = nil
    ) {
        guard !Self.isPrivateContext(context) else { return }
        let payload = CantripHookPayload(
            tabID: context.tabID,
            project: context.project,
            workdir: context.workdir,
            backend: context.backend,
            tabKind: context.tabKind,
            event: event.rawValue,
            tool: tool,
            summary: Self.maskSecrets(summary.map { String($0.prefix(600)) }),
            error: Self.maskSecrets(error.map { String($0.prefix(600)) }),
            decision: decision,
            decidedBy: decidedBy
        )
        let resolution = matchingHooks(for: event, payload: payload)
        guard !resolution.hooks.isEmpty else { return }
        for entry in resolution.hooks {
            asyncQueue.async { [weak self] in
                _ = self?.executeSingle(entry, event: event, payload: payload)
            }
        }
    }

    // MARK: - 6. Dry-Run Test (CLI `cantrip hooks test` & Settings UI)

    struct DryRunResult: Codable, Equatable, Sendable {
        let hookID: String
        let hookName: String
        let scope: CantripHookScope
        let event: String
        let matched: Bool
        let outcome: String
        let decision: String?
        let reason: String?
        let additionalContext: String?
        let updatedCommand: String?
        let durationMs: Int
    }

    func dryRunTest(
        hookID: String,
        event: CantripHookEvent,
        workdir: String,
        backend: String = "copilot",
        tabKind: String = "regular",
        tool: String? = "shell",
        command: String? = nil
    ) throws -> DryRunResult {
        let global = store.currentGlobal()
        var found: ResolvedHookEntry?
        if let h = global.hooks.first(where: { $0.id == hookID }) {
            found = ResolvedHookEntry(hook: h, scope: .global, repoRoot: nil)
        } else if case .trusted(let root, let doc, _, _) = store.inspectRepoHooks(forWorkdir: workdir),
                  let h = doc.hooks.first(where: { $0.id == hookID }) {
            found = ResolvedHookEntry(hook: h, scope: .repo, repoRoot: root)
        }
        guard let entry = found else {
            throw CantripHomeError(404, "Hook '\(hookID)' not found (or its repo .cantrip/hooks.json is not yet trusted).")
        }
        let ctx = CantripHookContext(workdir: workdir, backend: backend, tabKind: tabKind)
        let payload = CantripHookPayload(
            tabID: ctx.tabID,
            project: ctx.project,
            workdir: ctx.workdir,
            backend: ctx.backend,
            tabKind: ctx.tabKind,
            event: event.rawValue,
            tool: tool,
            toolKind: command != nil ? "shell" : tool,
            command: command
        )
        let matched = entry.hook.events.contains(event) && (entry.hook.matcher?.matches(payload) ?? true)
        let started = Date()
        // Never fire live external notify webhooks during a dry-run test.
        if entry.hook.action == .notify {
            let target = entry.hook.url ?? entry.hook.command ?? "notify"
            return DryRunResult(
                hookID: entry.hook.id,
                hookName: entry.hook.name,
                scope: entry.scope,
                event: event.rawValue,
                matched: matched,
                outcome: "notify",
                decision: "allow",
                reason: "Dry-run simulated notify (\(target)) — no live webhook fired.",
                additionalContext: nil,
                updatedCommand: nil,
                durationMs: 0
            )
        }
        let exec = executeSingle(entry, event: event, payload: payload)
        let elapsedMs = max(0, Int(Date().timeIntervalSince(started) * 1000))
        return DryRunResult(
            hookID: entry.hook.id,
            hookName: entry.hook.name,
            scope: entry.scope,
            event: event.rawValue,
            matched: matched,
            outcome: exec.logOutcome.rawValue,
            decision: exec.decision.rawValue,
            reason: exec.reason,
            additionalContext: exec.additionalContext,
            updatedCommand: exec.updatedCommand,
            durationMs: elapsedMs
        )
    }

    // MARK: - Internal Hook Resolution & Execution

    struct ResolvedHookEntry {
        let hook: CantripHookDefinition
        let scope: CantripHookScope
        let repoRoot: String?
    }

    private struct MatchResolution {
        var hooks: [ResolvedHookEntry] = []
        /// Set when a previously trusted repo's hooks were tampered with or deleted relative to
        /// `baseCommit`, forcing blocking gates to fail closed WITHOUT running tampered scripts.
        var failClosedReason: String? = nil
    }

    private struct SingleExecutionResult {
        var decision: CantripHookDecision
        var logOutcome: CantripHookFireRecord.Outcome
        var reason: String?
        var additionalContext: String?
        var updatedInput: [String: String]?
        var updatedCommand: String?
    }

    private func matchingHooks(
        for event: CantripHookEvent,
        payload: CantripHookPayload,
        baseCommit: String? = nil
    ) -> MatchResolution {
        let globalDoc = store.currentGlobal()
        guard globalDoc.enabled else { return MatchResolution() }

        var resolution = MatchResolution()
        for hook in globalDoc.hooks where hook.enabled && hook.events.contains(event) {
            if hook.matcher?.matches(payload) ?? true {
                resolution.hooks.append(ResolvedHookEntry(hook: hook, scope: .global, repoRoot: nil))
            }
        }

        switch store.inspectRepoHooks(forWorkdir: payload.workdir, baseCommit: baseCommit) {
        case .none:
            break
        case .trusted(let repoRoot, let doc, _, let disabledIDs):
            if doc.enabled {
                for hook in doc.hooks where hook.enabled && !disabledIDs.contains(hook.id) && hook.events.contains(event) {
                    if hook.matcher?.matches(payload) ?? true {
                        resolution.hooks.append(ResolvedHookEntry(hook: hook, scope: .repo, repoRoot: repoRoot))
                    }
                }
            }
        case .untrusted(let pending):
            store.appendLog(CantripHookFireRecord(
                id: UUID(),
                timestamp: Date(),
                hookID: "repo-trust",
                hookName: "\(pending.repoName) (.cantrip/hooks.json)",
                scope: .repo,
                event: event.rawValue,
                backend: payload.backend,
                tabID: payload.tabID,
                tabKind: payload.tabKind,
                project: payload.project,
                tool: payload.tool,
                outcome: .skippedUntrusted,
                reason: pending.reason,
                durationMs: 0
            ))
            // Fail closed on blocking gates when a PREVIOUSLY trusted repo's hook file/script was tampered with!
            if pending.previousSHA256 != nil,
               (event == .preMerge || event == .stop || event == .preToolUse) {
                resolution.failClosedReason = pending.reason
            }
        case .invalid(let repoRoot, let reason):
            store.appendLog(CantripHookFireRecord(
                id: UUID(),
                timestamp: Date(),
                hookID: "repo-config-invalid",
                hookName: URL(fileURLWithPath: repoRoot).lastPathComponent,
                scope: .repo,
                event: event.rawValue,
                backend: payload.backend,
                tabID: payload.tabID,
                tabKind: payload.tabKind,
                project: payload.project,
                tool: payload.tool,
                outcome: .error,
                reason: reason,
                durationMs: 0
            ))
            // Invalid/tampered/deleted repo hook config fails closed on blocking gates!
            if event == .preMerge || event == .stop || event == .preToolUse {
                resolution.failClosedReason = reason
            }
        }
        return resolution
    }

    private func executeSingle(
        _ entry: ResolvedHookEntry,
        event: CantripHookEvent,
        payload: CantripHookPayload
    ) -> SingleExecutionResult {
        let started = Date()
        let hook = entry.hook
        let onError = hook.effectiveOnError(for: event)
        let timeout = hook.effectiveTimeout(for: event)

        func finish(_ result: SingleExecutionResult) -> SingleExecutionResult {
            let elapsed = max(0, Int(Date().timeIntervalSince(started) * 1000))
            store.appendLog(CantripHookFireRecord(
                id: UUID(),
                timestamp: Date(),
                hookID: hook.id,
                hookName: hook.name,
                scope: entry.scope,
                event: event.rawValue,
                backend: payload.backend,
                tabID: payload.tabID,
                tabKind: payload.tabKind,
                project: payload.project,
                tool: payload.tool,
                outcome: result.logOutcome,
                reason: result.reason.map { String($0.prefix(240)) },
                durationMs: elapsed
            ))
            return result
        }

        func handleError(_ message: String) -> SingleExecutionResult {
            Log.write("hooks: \(hook.id) (\(event.rawValue)) error (\(onError.rawValue)): \(message)")
            if onError == .failClosed {
                return finish(SingleExecutionResult(
                    decision: .block,
                    logOutcome: .error,
                    reason: "Hook '\(hook.name)' failed closed: \(message)"
                ))
            }
            return finish(SingleExecutionResult(
                decision: .allow,
                logOutcome: .error,
                reason: "Warning (fail-open): \(message)"
            ))
        }

        // Static inject action without external command.
        if hook.action == .inject, (hook.command?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
            let text = hook.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return finish(SingleExecutionResult(
                decision: .allow,
                logOutcome: .inject,
                reason: nil,
                additionalContext: text.isEmpty ? nil : text
            ))
        }

        // Notify webhook POST (HTTPS or loopback HTTP for global hooks, zero redirects, never blocks agent turn).
        if hook.action == .notify, let rawURL = hook.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            do {
                let url = try CantripHooksStore.validateWebhookURL(rawURL, allowLoopback: entry.scope == .global)
                let body = try JSONEncoder().encode(payload)
                let sendRes = sendWebhook(url: url, body: body, timeoutSeconds: timeout)
                if sendRes.ok {
                    return finish(SingleExecutionResult(decision: .allow, logOutcome: .notify, reason: sendRes.detail))
                }
                return handleError(sendRes.detail ?? "Webhook request failed.")
            } catch {
                return handleError(error.localizedDescription)
            }
        }

        // Command execution (used by `command`, command-backed `inject`, or command-backed `notify`).
        guard let rawCommand = hook.command?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCommand.isEmpty else {
            return handleError("Hook has no executable command configured.")
        }

        let resolvedExe: String
        var tempVerifiedCopy: URL? = nil
        defer {
            if let tempVerifiedCopy {
                try? FileManager.default.removeItem(at: tempVerifiedCopy.deletingLastPathComponent())
            }
        }
        do {
            let (exePath, snapshotCopy) = try resolveExecutable(
                rawCommand,
                arguments: hook.arguments ?? [],
                scope: entry.scope,
                repoRoot: entry.repoRoot
            )
            resolvedExe = exePath
            tempVerifiedCopy = snapshotCopy
        } catch {
            return handleError(error.localizedDescription)
        }

        let args = hook.arguments ?? []
        for arg in args where arg.contains("\0") {
            return handleError("Hook argument contains NUL byte.")
        }

        guard let stdinData = try? JSONEncoder().encode(payload) else {
            return handleError("Could not encode hook payload JSON.")
        }

        let execResult = runProcess(
            executable: resolvedExe,
            arguments: args,
            workdir: entry.repoRoot ?? payload.workdir,
            stdinData: stdinData,
            timeoutSeconds: timeout
        )

        if execResult.timedOut {
            return handleError("timed out after \(timeout)s")
        }
        if let launchErr = execResult.launchError {
            return handleError("could not start (\(launchErr))")
        }

        if hook.action == .notify {
            if execResult.exitCode == 0 {
                return finish(SingleExecutionResult(decision: .allow, logOutcome: .notify))
            }
            let stderrMsg = execResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return handleError(stderrMsg.isEmpty ? "exited with status \(execResult.exitCode)" : stderrMsg)
        }

        if hook.action == .inject {
            if execResult.exitCode != 0 {
                let stderrMsg = execResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return handleError(stderrMsg.isEmpty ? "exited with status \(execResult.exitCode)" : stderrMsg)
            }
            let trimmedOut = execResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = trimmedOut.data(using: .utf8),
               let parsed = try? JSONDecoder().decode(CantripHookCommandOutput.self, from: data),
               let ctx = parsed.additionalContext?.trimmingCharacters(in: .whitespacesAndNewlines), !ctx.isEmpty {
                return finish(SingleExecutionResult(decision: .allow, logOutcome: .inject, additionalContext: ctx))
            }
            let combined = [hook.text, trimmedOut.isEmpty ? nil : trimmedOut]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            return finish(SingleExecutionResult(
                decision: .allow,
                logOutcome: .inject,
                additionalContext: combined.isEmpty ? nil : String(combined.prefix(4_000))
            ))
        }

        // Standard `command` gate: parse stdout JSON `{decision, reason, additionalContext, updatedInput}`
        // and treat non-zero exit as a deterministic block with stderr fed back to the agent!
        let stdoutTrimmed = execResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrTrimmed = execResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)

        if !stdoutTrimmed.isEmpty,
           let outData = stdoutTrimmed.data(using: .utf8),
           let parsed = try? JSONDecoder().decode(CantripHookCommandOutput.self, from: outData) {
            let decision = parsed.decision ?? (execResult.exitCode == 0 ? .allow : .block)
            let reason = parsed.reason?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
                ?? (stderrTrimmed.isEmpty ? nil : stderrTrimmed)
            let outcome: CantripHookFireRecord.Outcome
            switch decision {
            case .allow: outcome = .pass
            case .block: outcome = .block
            case .ask: outcome = .ask
            case .modifyInput: outcome = .modify
            }
            return finish(SingleExecutionResult(
                decision: decision,
                logOutcome: outcome,
                reason: reason,
                additionalContext: parsed.additionalContext,
                updatedInput: parsed.updatedInput,
                updatedCommand: parsed.updatedCommand ?? parsed.updatedInput?["command"]
            ))
        }

        if execResult.exitCode != 0 {
            let detail = !stderrTrimmed.isEmpty ? stderrTrimmed
                : (!stdoutTrimmed.isEmpty ? stdoutTrimmed : "Hook exited with status \(execResult.exitCode).")
            return finish(SingleExecutionResult(
                decision: .block,
                logOutcome: .block,
                reason: String(detail.prefix(1_500))
            ))
        }

        // Exit 0 with plain text or empty stdout -> pass (and surface short plain text as context for TurnStart/PostToolUse).
        let plainContext: String? = (event == .turnStart || event == .postToolUse) && !stdoutTrimmed.isEmpty
            ? String(stdoutTrimmed.prefix(2_000))
            : nil
        return finish(SingleExecutionResult(
            decision: .allow,
            logOutcome: plainContext != nil ? .inject : .pass,
            additionalContext: plainContext
        ))
    }

    private func resolveExecutable(
        _ raw: String,
        arguments: [String],
        scope: CantripHookScope,
        repoRoot: String?
    ) throws -> (executable: String, tempSnapshot: URL?) {
        guard !raw.contains("\0") else {
            throw CantripHomeError(400, "Hook command contains invalid NUL byte.")
        }
        let fm = FileManager.default
        if scope == .repo {
            guard let repoRoot else { throw CantripHomeError(400, "Missing repository root for repo hook.") }
            // Re-verify repo trust right before execution to close async/multi-hook TOCTOU windows.
            guard case .trusted = store.inspectRepoHooks(forWorkdir: repoRoot) else {
                throw CantripHomeError(403, "Repo hook trust was revoked or modified before execution.")
            }
            if !raw.hasPrefix("/") && !raw.hasPrefix("~") {
                let resolved = try PreMergeGateLoader.resolveRepoScript(raw, worktreeRoot: repoRoot)
                // Copy verified bytes via O_NOFOLLOW into a private 0700 temp directory before exec
                // so a concurrent write/symlink swap inside the repo cannot race execution.
                let fd = open(resolved, O_RDONLY | O_NOFOLLOW)
                guard fd >= 0 else {
                    throw CantripHomeError(403, "Repo hook script could not be opened safely (symlink/TOCTOU rejected).")
                }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                let bytes = (try? handle.readToEnd()) ?? Data()
                let snapDir = fm.temporaryDirectory.appendingPathComponent("cantrip-hook-exec-\(UUID().uuidString)", isDirectory: true)
                try fm.createDirectory(at: snapDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let snapFile = snapDir.appendingPathComponent(URL(fileURLWithPath: resolved).lastPathComponent)
                try bytes.write(to: snapFile, options: [.atomic])
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapFile.path)
                return (snapFile.path, snapFile)
            }
            // Absolute executables in repo hooks must pass GoalPredicateEvaluator's strict
            // non-shell/non-interpreter allowlist + AgentPolicyGate check!
            let validated = try GoalPredicateEvaluator.validateExecutable(raw, arguments: arguments, workdir: repoRoot)
            return (validated, nil)
        }
        // Global user hooks (authored in ~/Library/Application Support/Cantrip/hooks.json):
        let canonical = CantripHooksStore.canonicalPath(raw)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: canonical, isDirectory: &isDir), !isDir.boolValue,
              fm.isExecutableFile(atPath: canonical) else {
            throw CantripHomeError(400, "Global hook executable '\(raw)' does not exist or is not executable.")
        }
        return (canonical, nil)
    }

    private struct ProcessExecResult {
        var exitCode: Int32 = -1
        var stdout: String = ""
        var stderr: String = ""
        var timedOut: Bool = false
        var launchError: String?
    }

    /// Scrubbed subprocess environment passed to hook child processes.
    static func hookEnvironment() -> [String: String] {
        var env = GoalPredicateEvaluator.scrubbedCommandEnvironment()
        env["CANTRIP_HOOK"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        return env
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        workdir: String,
        stdinData: Data,
        timeoutSeconds: Int
    ) -> ProcessExecResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = Self.hookEnvironment()
        if FileManager.default.fileExists(atPath: workdir) {
            process.currentDirectoryURL = URL(fileURLWithPath: workdir)
        }

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
        } catch {
            return ProcessExecResult(launchError: error.localizedDescription)
        }
        HostCommands.started(process)
        defer { HostCommands.ended(process) }

        // Write stdin asynchronously and close EOF so short scripts never deadlock on pipe buffers.
        DispatchQueue.global(qos: .utility).async {
            try? inPipe.fileHandleForWriting.write(contentsOf: stdinData)
            try? inPipe.fileHandleForWriting.close()
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBox.set(Self.readBounded(outPipe.fileHandleForReading, limit: 65_536))
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.set(Self.readBounded(errPipe.fileHandleForReading, limit: 32_768))
            group.leave()
        }

        var timedOut = false
        let stateLock = NSLock()
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        if done.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
            stateLock.withLock { timedOut = true }
            process.terminate()
            _ = done.wait(timeout: .now() + .seconds(2))
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        _ = group.wait(timeout: .now() + .seconds(2))

        return ProcessExecResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outBox.get(), as: UTF8.self),
            stderr: String(decoding: errBox.get(), as: UTF8.self),
            timedOut: stateLock.withLock { timedOut }
        )
    }

    private func sendWebhook(url: URL, body: Data, timeoutSeconds: Int) -> (ok: Bool, detail: String?) {
        if let webhookSender { return webhookSender(url, body, timeoutSeconds) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: TimeInterval(timeoutSeconds))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Cantrip-Hooks/1", forHTTPHeaderField: "User-Agent")
        req.httpBody = body

        let sem = DispatchSemaphore(value: 0)
        let box = LockedWebhookBox()
        let task = webhookSession.dataTask(with: req) { _, response, error in
            if let error {
                box.set(ok: false, detail: error.localizedDescription)
            } else if let http = response as? HTTPURLResponse {
                if (200..<300).contains(http.statusCode) {
                    box.set(ok: true, detail: "HTTP \(http.statusCode)")
                } else {
                    box.set(ok: false, detail: "HTTP \(http.statusCode)")
                }
            } else {
                box.set(ok: false, detail: "No HTTP response")
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
            task.cancel()
            return (false, "Webhook timed out after \(timeoutSeconds)s")
        }
        return box.get()
    }

    private static func readBounded(_ handle: FileHandle, limit: Int) -> Data {
        var collected = Data()
        while true {
            let chunk = (try? handle.read(upToCount: 8_192)) ?? Data()
            if chunk.isEmpty { break }
            if collected.count < limit {
                collected.append(chunk.prefix(limit - collected.count))
            }
        }
        return collected
    }
}

private final class LockedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

private final class LockedWebhookBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ok = false
    private var detail: String?
    func set(ok: Bool, detail: String?) { lock.withLock { self.ok = ok; self.detail = detail } }
    func get() -> (ok: Bool, detail: String?) { lock.withLock { (ok, detail) } }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
