import Foundation

/// What a backend does with one tool call.
enum AgentPolicyOutcome: Equatable {
    /// Refuse it. `reason` goes to the agent; `by` names the rule in the tab.
    case deny(reason: String, by: String)
    /// Show Cantrip's approval card. Approving lets the identical call repeat this turn (`scope`).
    case ask(title: String, detail: String, scope: String, source: String, action: String)
    /// Run it without the backend's own prompt.
    case allow(by: String)
    /// No rule decided and "Act on my behalf" is off: the backend's usual approval.
    case prompt

    /// Allowed by one of the policy's allow rules (not just by "Act on my behalf").
    var explicitlyAllowed: Bool {
        if case .allow(let by) = self { return by.hasPrefix("Cantrip policy (") || by == "Cantrip Voice" }
        return false
    }
}

/// Result of `AgentPolicyGate.decideWithHooks`: the policy/hook verdict plus optional safe input
/// rewrite and `additionalContext` from matching `PreToolUse` hooks.
struct AgentPolicyEvaluation: Equatable {
    let outcome: AgentPolicyOutcome
    var updatedCommand: String? = nil
    var updatedInput: [String: String]? = nil
    var additionalContext: String? = nil
}

/// The one host-side check every backend runs before each tool call, for every tab, child tab
/// and Home run: Cantrip's agent policy first, then Cantrip Home's stricter rules for Home and
/// child tabs, then "Act on my behalf", which approves what no rule denies or asks about.
/// Host-owned `CantripHooks` (`PreToolUse`) run strictly AFTER hard policy rules and can never
/// weaken or override a hard denial or required approval.
enum AgentPolicyGate {
    nonisolated(unsafe) static var store = AgentPolicyStore.shared
    nonisolated(unsafe) static var hookEngine = CantripHookEngine.shared

    /// Whether regular tabs check every tool call (the policy file can turn this off).
    static var enforcesEverywhere: Bool { store.current().enabled }

    static func decide(
        _ request: CantripHomeActionRequest, guardrail: CantripHomeGuardrail?, approval: CantripHomeApproval,
        label: String, workdir: String, policy: AgentPolicyDocument? = nil, context: AgentPolicyContext? = nil,
        homeEnvironment: CantripHomeActionPolicy.Environment? = nil, privacy: PrivacyCloudRestriction? = nil,
        agentPolicy: AgentCompiledPolicy? = nil, consultScope: AgentConsultScope? = nil,
        hookContext: CantripHookContext? = nil, evaluateHooks: Bool = true, tab: UUID? = nil
    ) -> AgentPolicyOutcome {
        let outcome = decideWithHooks(
            request,
            guardrail: guardrail,
            approval: approval,
            label: label,
            workdir: workdir,
            policy: policy,
            context: context,
            homeEnvironment: homeEnvironment,
            privacy: privacy,
            agentPolicy: agentPolicy,
            consultScope: consultScope,
            hookContext: hookContext,
            rawArgs: nil,
            evaluateHooks: evaluateHooks
        ).outcome
        return OutsideActions.gate(request, tab: tab, label: label, workdir: workdir, outcome)
    }

    /// The verdict, once what acts outside this device is written down for the cluster (`OutsideActions`).
    static func decideWithHooks(
        _ request: CantripHomeActionRequest, guardrail: CantripHomeGuardrail?, approval: CantripHomeApproval,
        label: String, workdir: String, policy: AgentPolicyDocument? = nil, context: AgentPolicyContext? = nil,
        homeEnvironment: CantripHomeActionPolicy.Environment? = nil, privacy: PrivacyCloudRestriction? = nil,
        agentPolicy: AgentCompiledPolicy? = nil, consultScope: AgentConsultScope? = nil,
        hookContext: CantripHookContext? = nil, rawArgs: [String: String]? = nil,
        evaluateHooks: Bool = true, engine: CantripHookEngine? = nil
    ) -> AgentPolicyEvaluation {
        let verdict = judge(request, guardrail: guardrail, approval: approval, label: label, workdir: workdir, policy: policy, context: context,
                            homeEnvironment: homeEnvironment, privacy: privacy, agentPolicy: agentPolicy, consultScope: consultScope,
                            hookContext: hookContext, rawArgs: rawArgs, evaluateHooks: evaluateHooks, engine: engine)
        guard let tab = hookContext.flatMap({ UUID(uuidString: $0.tabID) }) else { return verdict }
        let runs = applyingHookRewrite(to: request, updatedCommand: verdict.updatedCommand, updatedInput: verdict.updatedInput)
        return AgentPolicyEvaluation(outcome: OutsideActions.gate(runs, tab: tab, label: label, workdir: workdir, verdict.outcome),
                                     updatedCommand: verdict.updatedCommand, updatedInput: verdict.updatedInput, additionalContext: verdict.additionalContext)
    }

    private static func judge(
        _ request: CantripHomeActionRequest, guardrail: CantripHomeGuardrail?, approval: CantripHomeApproval,
        label: String, workdir: String, policy: AgentPolicyDocument? = nil, context: AgentPolicyContext? = nil,
        homeEnvironment: CantripHomeActionPolicy.Environment? = nil, privacy: PrivacyCloudRestriction? = nil,
        agentPolicy: AgentCompiledPolicy? = nil, consultScope: AgentConsultScope? = nil,
        hookContext: CantripHookContext? = nil, rawArgs: [String: String]? = nil,
        evaluateHooks: Bool = true, engine: CantripHookEngine? = nil
    ) -> AgentPolicyEvaluation {
        let core = decideCore(
            request,
            guardrail: guardrail,
            approval: approval,
            label: label,
            workdir: workdir,
            policy: policy,
            context: context,
            homeEnvironment: homeEnvironment,
            privacy: privacy,
            agentPolicy: agentPolicy,
            consultScope: consultScope
        )
        // HARD SAFETY INVARIANT: AgentPolicyGate denials & required approvals ALWAYS win.
        // User/repo hooks may never bypass Privacy Gate, Home guardrails, outbound-messages,
        // deletes-outside-workspace, or any policy deny/ask verdict.
        switch core {
        case .ask where request.kind == .mcp && MCPShared.isServedByHead(request.server):
            // The main device refuses it whatever is answered here, so there is nothing to ask.
            return AgentPolicyEvaluation(outcome: .deny(reason: MCPShared.needsApproval(request.server ?? "", request.tool ?? "this tool"), by: "Cantrip cluster"))
        case .deny, .ask:
            return AgentPolicyEvaluation(outcome: core)
        case .allow, .prompt:
            break
        }
        guard evaluateHooks else {
            return AgentPolicyEvaluation(outcome: core)
        }
        // Read-only consult, voice front-end, and answer-only children stay under strict built-in guardrails only.
        if guardrail == .agentConsult || guardrail == .voiceFrontEnd
            || guardrail == .voiceFrontEndPrivate || guardrail == .answerOnly || guardrail == .conversationOnly {
            return AgentPolicyEvaluation(outcome: core)
        }

        let activeEngine = engine ?? hookEngine
        let resolvedHookContext = hookContext ?? CantripHookContext(
            workdir: workdir,
            backend: "host",
            tabKind: guardrail != nil ? "home" : "regular"
        )
        let hookResult = activeEngine.evaluatePreToolUse(
            request: request,
            context: resolvedHookContext,
            rawArgs: rawArgs
        )
        // If a hook rewrote ANY tool input (command, file path, URL, cwd, or MCP args), rebuild
        // the full CantripHomeActionRequest and RE-RUN hard policy evaluation on BOTH .allow AND
        // .ask so a hook can NEVER smuggle a forbidden action or perform an approval bait-and-switch!
        var validatedCore = core
        if hookResult.updatedCommand != nil || hookResult.updatedInput != nil {
            let rewrittenRequest = Self.applyingHookRewrite(
                to: request,
                updatedCommand: hookResult.updatedCommand,
                updatedInput: hookResult.updatedInput
            )
            let recheck = decideCore(
                rewrittenRequest,
                guardrail: guardrail,
                approval: approval,
                label: label,
                workdir: workdir,
                policy: policy,
                context: context,
                homeEnvironment: homeEnvironment,
                privacy: privacy,
                agentPolicy: agentPolicy,
                consultScope: consultScope
            )
            switch recheck {
            case .deny:
                return AgentPolicyEvaluation(outcome: recheck)
            case .ask:
                return AgentPolicyEvaluation(
                    outcome: recheck,
                    updatedCommand: hookResult.updatedCommand,
                    updatedInput: hookResult.updatedInput,
                    additionalContext: hookResult.additionalContext
                )
            case .allow, .prompt:
                validatedCore = recheck
            }
        }

        switch hookResult.verdict {
        case .block(let reason, let hookID):
            return AgentPolicyEvaluation(
                outcome: .deny(reason: reason, by: "Cantrip hook (\(hookID))"),
                additionalContext: hookResult.additionalContext
            )
        case .ask(let title, let detail, let scope, let hookID):
            return AgentPolicyEvaluation(
                outcome: .ask(title: title, detail: detail, scope: scope, source: "Cantrip hook", action: hookID),
                updatedCommand: hookResult.updatedCommand,
                updatedInput: hookResult.updatedInput,
                additionalContext: hookResult.additionalContext
            )
        case .allow:
            return AgentPolicyEvaluation(
                outcome: validatedCore,
                updatedCommand: hookResult.updatedCommand,
                updatedInput: hookResult.updatedInput,
                additionalContext: hookResult.additionalContext
            )
        }
    }

    private static func applyingHookRewrite(
        to request: CantripHomeActionRequest,
        updatedCommand: String?,
        updatedInput: [String: String]?
    ) -> CantripHomeActionRequest {
        var next = request
        if let cmd = updatedCommand, !cmd.isEmpty {
            next.command = cmd
        }
        if let pairs = updatedInput {
            if let cmd = pairs["command"], !cmd.isEmpty { next.command = cmd }
            if let cwd = pairs["cwd"], !cwd.isEmpty { next.cwd = cwd }
            if let url = pairs["url"], !url.isEmpty { next.url = url }
            var newPaths: [String] = []
            for key in ["file_path", "path", "target_file", "destination", "directory", "folder"] {
                if let p = pairs[key], !p.isEmpty { newPaths.append(p) }
            }
            if !newPaths.isEmpty {
                next.paths = newPaths
            }
            if next.kind == .mcp {
                let rendered = pairs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
                if !rendered.isEmpty { next.mcpArguments = rendered }
            }
        }
        return next
    }

    private static func decideCore(
        _ request: CantripHomeActionRequest, guardrail: CantripHomeGuardrail?, approval: CantripHomeApproval,
        label: String, workdir: String, policy: AgentPolicyDocument? = nil, context: AgentPolicyContext? = nil,
        homeEnvironment: CantripHomeActionPolicy.Environment? = nil, privacy: PrivacyCloudRestriction? = nil,
        agentPolicy: AgentCompiledPolicy? = nil, consultScope: AgentConsultScope? = nil
    ) -> AgentPolicyOutcome {
        // The Privacy Gate's cloud runs (enforce mode) can't reach private servers or folders.
        if let privacy, let reason = privacy.denial(for: request) {
            Log.write("privacy: denied \(request.kind.rawValue) in a cloud run: \((request.server ?? request.command).prefix(120))")
            return .deny(reason: reason, by: "Privacy Gate")
        }
        let document = policy ?? store.current()
        // Agent-to-agent read-only consult: permits read-only MCP tools inside target scope only.
        if guardrail == .agentConsult {
            let evalContext = context ?? .current(workdir: workdir)
            if let reason = AgentConsultPolicy.denial(for: request, scope: consultScope, context: evalContext) {
                Log.write("agent-consult policy: denied \(request.kind.rawValue): \((request.server ?? request.tool ?? request.command).prefix(160))")
                return .deny(reason: reason, by: "Agent Consult")
            }
            if document.enabled {
                let user = document.evaluate(request, context: evalContext)
                if user.verdict == .deny {
                    return .deny(reason: user.denial, by: "Cantrip policy (\(user.ruleID))")
                }
                if user.verdict == .ask {
                    let benignReadOnly = user.ruleID == "outbound-messages"
                        && request.kind == .mcp
                        && DuplexVoiceToolPolicy.isKnownReadOnlyMCPTool(server: request.server, tool: request.tool)
                    if !benignReadOnly {
                        return .deny(
                            reason: "Agent consult cannot pause for interactive approval (\(user.reason)).",
                            by: "Agent Consult (\(user.ruleID))"
                        )
                    }
                }
            }
            return .allow(by: "Agent Consult")
        }
        // Full-Duplex Voice front-end: fast read-only & safe everyday tools only; never asks interactively.
        if guardrail == .voiceFrontEnd || guardrail == .voiceFrontEndPrivate {
            let readRoots = guardrail == .voiceFrontEnd
                ? DuplexVoiceToolPolicy.defaultReadRoots()
                : DuplexVoiceToolPolicy.ReadRoots()
            if let reason = DuplexVoiceToolPolicy.denial(for: request, workdir: workdir, allowedReadRoots: readRoots) {
                Log.write("voice policy: denied \(request.kind.rawValue): \((request.server ?? request.command).prefix(160))")
                return .deny(reason: reason, by: "Cantrip Voice")
            }
            if document.enabled {
                let user = document.evaluate(request, context: context ?? .current(workdir: workdir))
                if user.verdict == .deny {
                    return .deny(reason: user.denial, by: "Cantrip policy (\(user.ruleID))")
                }
                if user.verdict == .ask {
                    // Notion's read-only search tool (`API-post-search`) uses HTTP POST in its name,
                    // which trips the starter `outbound-messages` verb rule on "post". Never bypass
                    // any other approval-gated rule on the fast voice front-end.
                    let benignReadOnlyMatch = user.ruleID == "outbound-messages"
                        && request.kind == .mcp
                        && DuplexVoiceToolPolicy.isKnownReadOnlyMCPTool(server: request.server, tool: request.tool)
                    if !benignReadOnlyMatch {
                        Log.write("voice policy: denied approval-gated \(request.kind.rawValue) (\(user.ruleID))")
                        return .deny(
                            reason: "This action requires explicit approval (\(user.reason)). Hand it off to Cantrip using [[DELEGATE: ...]].",
                            by: "Cantrip Voice (\(user.ruleID))"
                        )
                    }
                }
            }
            return .allow(by: "Cantrip Voice")
        }
        if guardrail == .conversationOnly {
            return .deny(reason: TabAskPolicy.conversationOnlyRefusal, by: "Question from another device")
        }
        // A question's temporary child only looks; nobody is there to approve anything.
        if guardrail == .answerOnly {
            if let reason = TabAskPolicy.denial(for: request) {
                Log.write("tab-ask policy: denied \(request.kind.rawValue): \((request.command.isEmpty ? request.tool ?? "" : request.command).prefix(160))")
                return .deny(reason: reason, by: "Answer-only question")
            }
            if document.enabled {
                let user = document.evaluate(request, context: context ?? .current(workdir: workdir))
                if user.verdict == .deny { return .deny(reason: user.denial, by: "Cantrip policy (\(user.ruleID))") }
            }
            return .allow(by: "Answer-only question")
        }
        // Home's rules are the stricter layer: its refusals come first in Home and child tabs.
        var home: CantripHomeActionDecision?
        if let guardrail {
            home = CantripHomeActionPolicy.evaluate(request, mode: guardrail, approval: approval,
                                                    environment: homeEnvironment ?? .current(workdir: workdir))
        }
        if let home, home.verdict == .deny {
            Log.write("home policy: denied \(request.kind.rawValue): \(request.command.prefix(160))")
            return .deny(reason: home.reason, by: "Cantrip Home policy")
        }
        let context = context ?? .current(workdir: workdir)
        // When Seatbelt sandbox mode is active, policy enforcement fails closed if policy.json failed to parse,
        // and runs even if document.enabled was toggled off.
        if context.sandboxMode.isActive, policy == nil, let loadError = store.loadError {
            return .deny(
                reason: "Agent Policy failed to load while sandbox mode is active (\(loadError)). Fix policy.json before continuing.",
                by: "Cantrip policy (fail-closed)"
            )
        }
        // Defense-in-depth for Workspace Offline: block network/URL egress at policy gate in addition to kernel deny.
        if context.sandboxMode.isOffline, WorkspaceSandbox.isNetworkEgressRequest(request) {
            Log.write("sandbox policy: denied network egress in offline mode: \((request.url ?? request.command).prefix(120))")
            return .deny(
                reason: "Blocked by Workspace Offline sandbox: outbound network access is disabled for this tab.",
                by: "Workspace Offline sandbox"
            )
        }
        // Per-agent compiled hard guardrails, tool scopes, and coding-projects firewall.
        let agentOutcome = agentPolicy?.evaluate(request, context: context, label: label, privateTerms: document.privateTerms)
        if case .deny = agentOutcome {
            Log.write("agent policy: denied \(request.kind.rawValue) for \(agentPolicy?.agentName ?? "agent")")
            return agentOutcome!
        }
        var user = AgentPolicyDecision()
        if document.enabled || context.sandboxMode.isActive {
            user = document.evaluate(request, context: context)
        }
        // An ask rule with a privacy scan (pushes to public repositories) settles the push itself:
        // a clean scan of every outgoing commit lets it run, logged with the scan for the record,
        // and the call is checked again without that rule; findings or a scan that can't finish ask.
        var cleared: [String] = []
        while user.verdict == .ask, user.rule?.privacyScan == true, let folder = user.directory {
            let scan = AgentPolicyPrivacyScan.scan(
                folder: folder, push: user.words, privateTerms: document.privateTerms,
                newBranches: AgentPolicyPrivacyScan.newBranches(before: user.words, in: request, folder: folder, context: context))
            guard scan.isClean else {
                Log.write("policy: \(user.ruleID) privacy scan isn't clean (\(scan.logLine)); asking before \(user.action)")
                return .ask(title: "\(label) wants to \(user.action)",
                            detail: detail(user, request: request, privateTerms: document.privateTerms, scan: scan),
                            scope: user.scope, source: "Cantrip policy", action: user.action)
            }
            Log.write("policy: \(user.ruleID) auto-approved \(user.action) after a clean privacy scan: \(scan.summary)")
            cleared.append(user.ruleID)
            user = document.evaluate(request, context: context, excluding: Set(cleared))
        }
        if user.verdict == .deny {
            Log.write("policy: \(user.ruleID) denied \(request.kind.rawValue): \(user.matched.prefix(160))")
            return .deny(reason: user.denial, by: "Cantrip policy (\(user.ruleID))")
        }
        if request.kind == .shell, let card = ApprovedDeletion.card(for: request.command, label: label) {
            switch card {
            case .refuse(let problem):
                return .deny(reason: "Nothing was deleted. \(problem)", by: "Cantrip's delete list")
            case .ask(let title, let detail):
                // A new scope each time: a yes covers one list, once.
                return .ask(title: title, detail: detail, scope: "delete|\(UUID().uuidString)", source: "Cantrip policy",
                            action: String(title.dropFirst("\(label) wants to ".count)))
            }
        }
        if case .ask = agentOutcome {
            return agentOutcome!
        }
        if user.verdict == .ask {
            let scope = user.rule?.askEveryTime == true ? "\(user.scope)|\(UUID().uuidString)" : user.scope
            return .ask(title: "\(label) wants to \(user.action)", detail: detail(user, request: request, privateTerms: document.privateTerms),
                        scope: scope, source: "Cantrip policy", action: user.action)
        }
        if let home, home.verdict == .ask {
            return .ask(title: "\(label) wants to \(home.action)", detail: home.detail, scope: home.scope,
                        source: "Cantrip Home", action: home.action)
        }
        if user.verdict == .allow { return .allow(by: "Cantrip policy (\(user.ruleID))") }
        if let rule = cleared.last { return .allow(by: "Cantrip policy (\(rule), privacy scan clean)") }
        // Background windows ask the user themselves, naming the exact control (AgentWindows): a card
        // here would only say which tool runs. Every refusal and every rule that asks came before this.
        if AgentWindows.isEnabled, request.kind == .mcp, request.server == AgentWindowsMCP.serverName, let tool = request.tool, AgentWindowsMCP.toolNames.contains(tool),
           guardrail == nil || guardrail == .attended, !context.sandboxMode.isActive {
            return .allow(by: "Background windows ask for each action")
        }
        if !approval.runsWithoutAsking(request) {
            // Inside a verified Seatbelt sandbox, reduce approval friction ONLY for provably safe
            // local workspace reads/writes and deterministic read-only inspection argv commands.
            // All policy denies/asks, builds/tests, pushes, network, and out-of-workspace actions stay gated.
            if WorkspaceSandbox.isProvablySafeLocalWorkspaceOperation(request, context: context) {
                return .allow(by: "Verified Seatbelt sandbox (\(context.sandboxMode.rawValue))")
            }
            return .prompt
        }
        if home?.automatic == true {
            Log.write("home policy: approved \(home?.action ?? "") automatically (Act on my behalf)")
        }
        return .allow(by: approval == .automatic ? "Act on my behalf" : guardrail != nil ? "Cantrip Home policy" : "Read-only")
    }

    /// The approval card's text: which rule asks and why, what would run, and for a push to a
    /// public repository, what the privacy scan found in the outgoing commits (`scan`, when it ran).
    static func detail(_ decision: AgentPolicyDecision, request: CantripHomeActionRequest, privateTerms: [String],
                       scan: AgentPolicyPrivacyScan.Result? = nil) -> String {
        let what: String
        switch request.kind {
        case .shell: what = request.command
        case .mcp:
            let head = "\(request.server ?? "MCP") · \(request.tool ?? "tool")"
            what = request.mcpArguments.map { "\(head)\n\($0)" } ?? head
        default: what = (request.paths + [request.url, request.tool].compactMap { $0 }).joined(separator: "\n")
        }
        var text = "Cantrip's policy asks first (rule \(decision.ruleID)): \(decision.reason)\n\n\(what.prefix(2_000))"
        if let scan {
            text += "\n\n" + scan.summary
        } else if decision.rule?.privacyScan == true, let folder = decision.directory {
            text += "\n\n" + AgentPolicyPrivacyScan.scan(folder: folder, push: decision.words, privateTerms: privateTerms).summary
        }
        return text
    }

    /// A failed step that says why Cantrip refused a call, shown in the tab on every client.
    static func denialActivity(_ request: CantripHomeActionRequest, reason: String, by: String) -> ToolActivity {
        let what = request.kind == .shell ? request.command
            : request.kind == .mcp ? "\(request.server ?? "MCP") \(request.tool ?? "")"
            : (request.paths + [request.url, request.tool].compactMap { $0 }).joined(separator: " ")
        let shown = reason.replacingOccurrences(of: " Don't try another way to do this; tell the user it was blocked if it matters.", with: "")
        return ToolActivity(id: "policy-\(UUID().uuidString)", title: "Blocked by \(by)", toolName: "Cantrip policy",
                            state: .failed, input: String(what.prefix(2_000)), output: shown, fileChanges: [])
    }

    /// What a user's answer tells the agent when they decline.
    static func declined(_ action: String, answered: Bool) -> String {
        let what = action.isEmpty ? "this action" : action
        return answered
            ? "The user declined to \(what). Don't retry it another way; say in your reply that it was skipped."
            : "No approval arrived to \(what), so it was skipped. Say so in your reply."
    }
}

/// Before a push to a public repository: the outgoing commits' authors and added lines, checked
/// for email addresses, private network addresses, tailnet names and the user's own private terms.
enum AgentPolicyPrivacyScan {
    /// Commits one scan reads; a push with more can't be cleared by the scan alone.
    static let commitLimit = 50
    /// `git log` text one scan reads.
    static let textLimit = 4_000_000

    struct Result: Equatable {
        var commits = 0
        var findings: [String] = []
        var failure: String?
        /// The push has more outgoing commits (or text) than one scan reads.
        var truncated = false

        /// Every outgoing commit was read and nothing private turned up: the push may run.
        var isClean: Bool { failure == nil && !truncated && findings.isEmpty }

        var summary: String {
            if let failure { return "Privacy scan: couldn't run (\(failure)). Check the outgoing commits yourself before approving." }
            if !findings.isEmpty {
                return "Privacy scan found \(findings.count) possible private detail(s) in \(commits) outgoing commit(s)"
                    + (truncated ? " (only the latest \(commitLimit) were checked)" : "") + ":\n"
                    + findings.prefix(12).map { "- \($0)" }.joined(separator: "\n")
            }
            if truncated {
                return "Privacy scan: more than \(commitLimit) outgoing commits, and only the latest \(commitLimit) were checked "
                    + "(nothing private in those). Check the rest yourself before approving."
            }
            if commits == 0 { return "Privacy scan: no outgoing commits found." }
            return "Privacy scan: \(commits) outgoing commit(s), nothing private found."
        }

        /// For Cantrip's log: counts only, never the private details themselves.
        var logLine: String {
            if let failure { return "couldn't run: \(failure)" }
            return "\(findings.count) finding(s) in \(commits) commit(s)" + (truncated ? ", more commits than one scan reads" : "")
        }
    }

    /// What a `git push` sends: the revisions to read, and the remote whose branches already have
    /// what's on them (nil for a URL or path, whose commits can't be told apart).
    struct PushRange: Equatable {
        var revisions: [String]
        var remote: String?
    }

    /// Reads a `git push` command's words (`git [-C dir] push [options] [remote] [refspecs]`).
    static func pushRange(_ words: [String]) -> PushRange {
        guard let push = words.firstIndex(of: "push") else { return PushRange(revisions: ["HEAD"], remote: nil) }
        let valued: Set<String> = ["-o", "--push-option", "--repo", "--receive-pack", "--exec"]
        var positional: [String] = []
        var repo: String?
        var all = false, mirror = false, tags = false, delete = false
        var index = words.index(after: push)
        while index < words.endIndex {
            let word = words[index]
            index += 1
            if word == "--" {
                positional += words[index...]
                break
            }
            guard word.hasPrefix("-"), word.count > 1 else {
                positional.append(word)
                continue
            }
            if valued.contains(word) {
                if word == "--repo", index < words.endIndex { repo = words[index] }
                index += 1
                continue
            }
            if word.hasPrefix("--repo=") { repo = String(word.dropFirst("--repo=".count)) }
            switch word {
            case "--all", "--branches": all = true
            case "--mirror": mirror = true
            case "--tags": tags = true
            case "-d", "--delete": delete = true
            default: break
            }
        }
        let remote = positional.first ?? repo
        var revisions: [String] = []
        if mirror { revisions.append("--all") }
        if all { revisions.append("--branches") }
        if tags { revisions.append("--tags") }
        let refspecs = Array(positional.dropFirst())
        if !delete {
            var position = 0
            while position < refspecs.count {
                var spec = refspecs[position]
                position += 1
                if spec == "tag", position < refspecs.count {
                    revisions.append("refs/tags/" + refspecs[position])
                    position += 1
                    continue
                }
                if spec.hasPrefix("+") { spec.removeFirst() }
                let source = String(spec.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                // A source that reads as an option is never handed to `git log`.
                if !source.isEmpty, !source.hasPrefix("-") { revisions.append(source) }
            }
            if refspecs.isEmpty, revisions.isEmpty { revisions.append("HEAD") }
        }
        return PushRange(revisions: revisions, remote: remote)
    }

    /// Branches the same command line makes before it pushes (`git switch -c fix && git push -u origin fix`),
    /// with where each starts: the push is checked before the line runs, so they don't exist yet. Empty when
    /// anything else runs first, since that could commit or move a branch and the scan would miss it.
    static func newBranches(before push: [String], in request: CantripHomeActionRequest, folder: String,
                            context: AgentPolicyContext) -> [String: String] {
        guard request.kind == .shell, !request.taskInput,
              request.command.range(of: #"\b(for|while|until|function|trap|alias)\b|\(\s*\)"#, options: .regularExpression) == nil
        else { return [:] }
        let runs = AgentPolicyMatcher(request: request, context: context).runs
        guard let last = runs.firstIndex(where: { AgentPolicyMatcher.variants($0.words).contains(push) }) else { return [:] }
        var branches: [String: String] = [:]
        for run in runs[..<last] {
            guard !run.isCompletedElsewhere, !run.segment.contains("$"),
                  ShellCommandText.redirectTargets(run.segment).allSatisfy({ $0 == "/dev/null" || $0.hasPrefix("&") }),
                  let name = run.words.first else { return [:] }
            if ["cd", "echo", "printf", "date", "pwd", "true"].contains(name) { continue }
            guard name == "git", run.words.count > 1 else { return [:] }
            // `-qb` is `-q -b`.
            let options = run.words.dropFirst(2).filter { $0.hasPrefix("-") }
                .flatMap { $0.hasPrefix("--") || $0.count == 2 ? [$0] : $0.dropFirst().map { "-\($0)" } }
            var names = run.words.dropFirst(2).filter { !$0.hasPrefix("-") }
            // `-` and `@{-1}` are the branch before this one, which the line may have changed.
            guard !run.words.contains(where: { $0 == "-" || $0.contains("@{") }) else { return [:] }
            let ignored: Set<String> = ["-q", "--quiet", "-t", "--track", "--no-track"]
            switch run.words[1] {
            case "status", "rev-parse":
                continue
            case "checkout" where options.filter({ !ignored.contains($0) }) == ["-b"],
                 "switch" where [["-c"], ["--create"]].contains(options.filter { !ignored.contains($0) }),
                 "branch" where !names.isEmpty && options.allSatisfy(ignored.contains):
                guard run.directory == folder, (1...2).contains(names.count) else { return [:] }
                let branch = names.removeFirst()
                // Made twice, only one of them counts, and which one isn't known here.
                guard branches[branch] == nil else { return [:] }
                branches[branch] = names.first ?? "HEAD"
            default:
                return [:]
            }
        }
        // One made from another starts where that one does.
        for _ in branches { branches = branches.mapValues { branches[$0] ?? $0 } }
        return branches
    }

    /// Scans the commits `push` (a `git push` command's words; empty: a plain `git push`) would
    /// send from `folder`: those reachable from what it pushes and not yet on the remote's branches.
    /// `newBranches`: branches the push's own command line makes first, with where each starts.
    static func scan(folder: String, push: [String] = [], privateTerms: [String], newBranches: [String: String] = [:]) -> Result {
        var range = pushRange(push)
        guard !range.revisions.isEmpty else { return Result() }
        if !newBranches.isEmpty {
            // Where they start is read whatever the push names: `HEAD` is the new branch by then.
            range.revisions = range.revisions.filter { revision in
                let name = revision.hasPrefix("refs/heads/") ? String(revision.dropFirst("refs/heads/".count)) : revision
                return newBranches[name] == nil
                    || AgentPolicyGit.git(["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], in: folder) != nil
            } + Set(newBranches.values).sorted()
        }
        var remote = range.remote
        if remote == nil {
            let upstream = AgentPolicyGit.git(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: folder)
            remote = upstream?.split(separator: "/").first.map(String.init) ?? "origin"
        }
        var arguments = ["log", "--format=%x00%H%x01%an <%ae>", "-p", "--no-color", "--unified=0", "-n", String(commitLimit + 1)]
            + range.revisions
        if let remote, !remote.isEmpty, !remote.contains("/"), !remote.contains(":"), !remote.hasPrefix("-") {
            arguments += ["--not", "--remotes=\(remote)"]
        }
        guard let log = AgentPolicyGit.git(arguments, in: folder) else {
            return Result(failure: "git log failed")
        }
        var result = scan(log: String(log.prefix(textLimit)), privateTerms: privateTerms)
        if result.commits > commitLimit || log.count > textLimit { result.truncated = true }
        return result
    }

    /// `log` is `git log --format=%x00%H%x01%an <%ae> -p` output.
    static func scan(log: String, privateTerms: [String]) -> Result {
        var result = Result()
        var seen: Set<String> = []
        func note(_ finding: String) {
            if seen.insert(finding).inserted { result.findings.append(finding) }
        }
        let patterns: [(String, String)] = [
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "email address"),
            (#"\b(?:10|127)\.\d{1,3}\.\d{1,3}\.\d{1,3}\b|\b192\.168\.\d{1,3}\.\d{1,3}\b|\b172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b|\b100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}\b"#, "private network address"),
            (#"\b[a-z0-9-]+\.ts\.net\b|\btail[0-9a-f]{6}\b"#, "tailnet name"),
            (#"\(?\b\d{3}\)?[ .-]\d{3}[ .-]\d{4}\b"#, "phone number"),
        ]
        let regexes = patterns.compactMap { pattern, label in (try? NSRegularExpression(pattern: pattern)).map { ($0, label) } }
        let terms = privateTerms.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.count >= 3 }
        for commit in log.components(separatedBy: "\u{0}") where !commit.isEmpty {
            result.commits += 1
            let lines = commit.components(separatedBy: "\n")
            let header = lines.first ?? ""
            let author = header.components(separatedBy: "\u{1}").dropFirst().first ?? ""
            let sha = String(header.prefix(9))
            for term in terms where author.range(of: term, options: .caseInsensitive) != nil {
                note("\(sha) author: \"\(term)\"")
            }
            for line in lines.dropFirst() where line.hasPrefix("+") && !line.hasPrefix("+++") {
                let added = String(line.dropFirst())
                let range = NSRange(added.startIndex..., in: added)
                for (regex, label) in regexes {
                    for match in regex.matches(in: added, range: range) {
                        guard let found = Range(match.range, in: added) else { continue }
                        let value = String(added[found])
                        if label == "email address", value.lowercased().hasSuffix("noreply.github.com") || value.lowercased().hasSuffix("@example.com") { continue }
                        if label == "private network address", value.hasPrefix("127.") || value == "10.0.0.0" { continue }
                        if label == "tailnet name", ["tailnet.ts.net", "example.ts.net"].contains(value.lowercased()) { continue }
                        note("\(sha) \(label): \(value)")
                    }
                }
                for term in terms where added.range(of: term, options: .caseInsensitive) != nil {
                    note("\(sha) private term: \"\(term)\"")
                }
            }
        }
        return result
    }
}

/// Startup and saves: import each CLI's rules once, report overlaps, and write the deny rules
/// back into each CLI's own configuration.
enum AgentPolicySetup {
    nonisolated(unsafe) static var files = AgentPolicyFiles.current
    private static let lock = NSLock()

    static func run(store: AgentPolicyStore = AgentPolicyGate.store) {
        lock.withLock {
            var document = store.current()
            let revision = store.exists ? document.revision : nil
            let before = document
            AgentPolicyImport.importMissing(into: &document, files: files).forEach(Log.write)
            document.conflicts = AgentPolicyImport.conflicts(document)
            AgentPolicyBackstop.apply(&document, files: files, executable: Bundle.main.executablePath).forEach(Log.write)
            guard document != before || !store.exists else { return }
            do { try store.save(document, basedOn: revision) } catch { Log.write("policy: couldn't save after setup: \(error.localizedDescription)") }
        }
    }

    /// Saves an edited policy and brings each CLI's deny rules in line with it.
    @discardableResult
    static func save(_ document: AgentPolicyDocument, basedOn revision: Int?,
                     store: AgentPolicyStore = AgentPolicyGate.store) throws -> AgentPolicyDocument {
        try lock.withLock {
            var updated = document
            updated.conflicts = AgentPolicyImport.conflicts(updated)
            // Imports and backstop records belong to Cantrip, not to whoever edited the rules.
            let current = store.current()
            updated.imports = current.imports
            updated.backstops = current.backstops
            let saved = try store.save(updated, basedOn: revision)
            var synced = saved
            AgentPolicyBackstop.apply(&synced, files: files, executable: Bundle.main.executablePath).forEach(Log.write)
            return synced.backstops == saved.backstops ? saved : try store.save(synced, basedOn: saved.revision)
        }
    }
}
