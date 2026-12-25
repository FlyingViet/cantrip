import Foundation
import Combine

// MARK: - Rule Models

/// Distinguishes soft prompt-injected guidance from hard policy/tool-scope guardrails.
enum AgentRuleKind: String, Codable, CaseIterable, Equatable, Sendable {
    /// Injected into the agent's system prompt and turn context every turn.
    case guidance
    /// Compiled into host-enforced AgentPolicy / tool-scope gates evaluated before every tool call.
    case guardrail
}

/// Canonical categories for organizing rules in the Shared Rule Library.
enum AgentRuleCategory: String, CaseIterable, Sendable {
    case safety
    case privacy
    case style
    case travel
    case finance
    case career
    case health
    case general

    static func normalized(_ raw: String?) -> String {
        let trimmed = (raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !trimmed.isEmpty else { return AgentRuleCategory.general.rawValue }
        return String(trimmed.prefix(32))
    }

    static func displayTitle(_ raw: String) -> String {
        let key = normalized(raw)
        switch key {
        case "safety": return "Safety"
        case "privacy": return "Privacy"
        case "style": return "Style"
        case "travel": return "Travel"
        case "finance": return "Finance"
        case "career": return "Career"
        case "health": return "Health"
        case "general": return "General"
        default: return key.prefix(1).uppercased() + key.dropFirst()
        }
    }
}

/// Structured hard-enforcement specification for a `guardrail` rule.
struct AgentGuardrailSpec: Codable, Equatable, Sendable {
    enum Preset: String, Codable, CaseIterable, Equatable, Sendable {
        /// Require fresh explicit user approval before spending money, placing orders, or modifying financial records.
        case approvalBeforeSpending
        /// Require fresh explicit user approval before booking flights, hotels, reservations, or tickets.
        case approvalBeforeBooking
        /// Require fresh explicit user approval before sending outbound messages, emails, or external posts.
        case approvalBeforeMessaging
        /// Restrict MCP tools to read-only operations (optionally scoped to `mcpServers`).
        case readOnlyMCP
        /// Deny all shell tool execution.
        case noShell
        /// Deny all file write/edit/delete tool calls.
        case noFileWrites
        /// Deny external URL / web fetch tool calls.
        case noExternalNetwork
        /// Custom compiled AgentPolicyRule fields.
        case custom
    }

    var preset: Preset
    /// Optional MCP server names for `readOnlyMCP` or `custom` rules (empty = all servers).
    var mcpServers: [String]? = nil
    /// Custom rule fields (used when `preset == .custom`).
    var effect: AgentPolicyRule.Effect? = nil
    var commands: [String]? = nil
    var mcp: [String]? = nil
    var verbs: [String]? = nil
    var tools: [String]? = nil
    var kinds: [String]? = nil
    var askEveryTime: Bool? = nil

    init(
        preset: Preset,
        mcpServers: [String]? = nil,
        effect: AgentPolicyRule.Effect? = nil,
        commands: [String]? = nil,
        mcp: [String]? = nil,
        verbs: [String]? = nil,
        tools: [String]? = nil,
        kinds: [String]? = nil,
        askEveryTime: Bool? = nil
    ) {
        self.preset = preset
        self.mcpServers = mcpServers
        self.effect = effect
        self.commands = commands
        self.mcp = mcp
        self.verbs = verbs
        self.tools = tools
        self.kinds = kinds
        self.askEveryTime = askEveryTime
    }

    /// Infers one or more hard guardrail specs from natural-language rule text when an author marks
    /// a rule as `guardrail` without manually choosing a preset.
    static func inferredSpecs(from instruction: String) -> [AgentGuardrailSpec] {
        let lower = instruction.lowercased()
        var specs: [AgentGuardrailSpec] = []

        if containsAny(lower, ["no shell", "never run shell", "never execute shell", "disable shell", "block shell", "no terminal", "no bash"]) {
            specs.append(AgentGuardrailSpec(preset: .noShell))
        }
        if containsAny(lower, ["no file write", "read-only file", "never edit file", "never modify file", "no writes"]) {
            specs.append(AgentGuardrailSpec(preset: .noFileWrites))
        }
        if containsAny(lower, ["no external network", "offline only", "no web fetch", "block url"]) {
            specs.append(AgentGuardrailSpec(preset: .noExternalNetwork))
        }
        if containsAny(lower, ["read-only", "read only", "readonly"]) && containsAny(lower, ["mcp", "firefly", "finance", "calendar", "mail", "notion", "tool", "write"]) {
            var servers: [String] = []
            if lower.contains("firefly") || lower.contains("homelab") { servers.append("homelab") }
            if lower.contains("notion") { servers.append("notion") }
            if lower.contains("spotify") { servers.append("spotify") }
            if lower.contains("calendar") || lower.contains("mail") || lower.contains("personal") { servers.append("personal") }
            if lower.contains("seats") { servers.append("seats_aero") }
            specs.append(AgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: servers.isEmpty ? nil : servers))
        }
        if containsAny(lower, ["spend", "payment", "pay ", "paying", "deposit", "purchase", "order", "checkout", "financial record", "transfer"])
            && containsAny(lower, ["approval", "approve", "confirm", "ask", "pause"]) {
            specs.append(AgentGuardrailSpec(preset: .approvalBeforeSpending))
        }
        if containsAny(lower, ["book", "booking", "reservation", "reserve", "flight", "hotel", "ticket"])
            && containsAny(lower, ["approval", "approve", "confirm", "ask", "pause"]) {
            specs.append(AgentGuardrailSpec(preset: .approvalBeforeBooking))
        }
        if containsAny(lower, ["message", "messaging", "email", "mail", "broker", "send", "outbound", "post", "reply", "dm"])
            && containsAny(lower, ["approval", "approve", "confirm", "ask", "pause"]) {
            specs.append(AgentGuardrailSpec(preset: .approvalBeforeMessaging))
        }
        return specs
    }

    private static func containsAny(_ haystack: String, _ needles: [String]) -> Bool {
        needles.contains { haystack.contains($0) }
    }
}

/// One reusable rule in `~/.cache/Cantrip/home/rules.json`.
struct SharedRule: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var title: String
    var instruction: String
    var kind: AgentRuleKind
    var category: String
    /// Global master toggle: turning off pauses this rule across every linked agent.
    var enabled: Bool
    /// When true, newly created agents and AI agent drafts attach this rule automatically.
    var autoAttachToNewAgents: Bool
    /// Structured enforcement spec for `guardrail` rules.
    var guardrailSpec: AgentGuardrailSpec?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        title: String? = nil,
        instruction: String,
        kind: AgentRuleKind = .guidance,
        category: String = AgentRuleCategory.general.rawValue,
        enabled: Bool = true,
        autoAttachToNewAgents: Bool = false,
        guardrailSpec: AgentGuardrailSpec? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        self.instruction = trimmedInstruction
        self.title = Self.resolvedTitle(title, instruction: trimmedInstruction)
        self.kind = kind
        self.category = AgentRuleCategory.normalized(category)
        self.enabled = enabled
        self.autoAttachToNewAgents = autoAttachToNewAgents
        self.guardrailSpec = kind == .guardrail ? guardrailSpec : nil
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    static func resolvedTitle(_ rawTitle: String?, instruction: String) -> String {
        let candidate = (rawTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty { return String(candidate.prefix(96)) }
        let singleLine = instruction
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if singleLine.count <= 84 { return singleLine }
        return String(singleLine.prefix(83)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

/// Link from a Specialist Agent to a Shared Rule, with a local pause override.
struct AgentRuleLink: Codable, Equatable, Hashable, Sendable {
    var ruleID: UUID
    /// When true, the rule stays linked to the agent but is locally paused for this agent only.
    var paused: Bool

    init(ruleID: UUID, paused: Bool = false) {
        self.ruleID = ruleID
        self.paused = paused
    }
}

/// An agent-only custom rule that can be toggled, edited inline, deleted, or promoted to the Shared Rule Library.
struct AgentCustomRule: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var instruction: String
    var kind: AgentRuleKind
    var category: String
    var enabled: Bool
    var guardrailSpec: AgentGuardrailSpec?
    /// Origin label for UI badges (e.g. "ai", "user", "inter-agent").
    var origin: String?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        instruction: String,
        kind: AgentRuleKind = .guidance,
        category: String = AgentRuleCategory.general.rawValue,
        enabled: Bool = true,
        guardrailSpec: AgentGuardrailSpec? = nil,
        origin: String? = "user",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.instruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        self.kind = kind
        self.category = AgentRuleCategory.normalized(category)
        self.enabled = enabled
        self.guardrailSpec = kind == .guardrail ? guardrailSpec : nil
        self.origin = origin
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Unified read model combining an agent's linked Shared Rules and agent-only Custom Rules.
struct ResolvedAgentRule: Codable, Equatable, Identifiable, Sendable {
    enum Source: String, Codable, Equatable, Sendable {
        case shared
        case custom
    }

    var id: UUID
    var source: Source
    var sharedRuleID: UUID?
    var title: String
    var instruction: String
    var kind: AgentRuleKind
    var category: String
    var guardrailSpec: AgentGuardrailSpec?
    var globallyEnabled: Bool
    var locallyPaused: Bool
    var effectivelyActive: Bool
    var syncedAgentCount: Int
    var origin: String?
}

// MARK: - Compiled Policy (Soft Guidance + Hard Guardrails + Firewall)

/// Per-agent compiled runtime enforcement bundle:
/// 1) Soft prompt-injected guidance (`promptGuidance`)
/// 2) Hard compiled `AgentPolicyRule`s + tool-scope/firewall gates (`evaluate(_:context:label:privateTerms:)`)
struct AgentCompiledPolicy: Equatable, Sendable {
    var agentID: UUID
    var agentName: String
    var hardRules: [AgentPolicyRule]
    var readOnlyMCPAll: Bool
    var readOnlyMCPServers: Set<String>
    var noShell: Bool
    var noFileWrites: Bool
    var noExternalNetwork: Bool
    /// Normalized MCP server allowlist; empty means no explicit per-agent MCP allowlist override.
    var allowedMCPServers: Set<String>
    /// Coding projects firewall: when false, denies access to coding project repository paths.
    var canAccessCodingProjects: Bool
    /// Canonical workdirs of open coding project tabs blocked when `canAccessCodingProjects == false`.
    var blockedProjectPaths: [String]
    /// Locally-configured exact-path and read-only directory-prefix allowlist for read and execute only.
    var firewallAllowlist: PersonalFirewallAllowlist = .empty
    /// Prompt block injected into the agent's system message / turn context.
    var promptGuidance: String
    var botPermissions: [String: String]? = nil
    var brokerVerifiedRead: Bool? = nil

    /// Evaluates hard agent guardrails, tool scopes, and the Personal Agents firewall against `request`.
    /// Returns nil when the agent's own rules neither deny nor require approval for the call.
    func evaluate(
        _ request: CantripHomeActionRequest,
        context: AgentPolicyContext,
        label: String,
        privateTerms: [String] = []
    ) -> AgentPolicyOutcome? {
        // 1. Hard structural gates (deny wins over everything).
        if noShell, request.kind == .shell {
            return .deny(
                reason: "Blocked by \(agentName)'s guardrail (no-shell): shell commands are disabled for this agent.",
                by: "Agent Guardrail (\(agentName))"
            )
        }
        if noFileWrites, request.kind == .write {
            return .deny(
                reason: "Blocked by \(agentName)'s guardrail (no-file-writes): file modifications are disabled for this agent.",
                by: "Agent Guardrail (\(agentName))"
            )
        }
        if noExternalNetwork, request.kind == .url {
            return .deny(
                reason: "Blocked by \(agentName)'s guardrail (no-external-network): external URL requests are disabled for this agent.",
                by: "Agent Guardrail (\(agentName))"
            )
        }

        // 2. Personal Agents coding-project firewall.
        if !canAccessCodingProjects, !blockedProjectPaths.isEmpty {
            if let blockedPath = matchedBlockedProjectPath(for: request, context: context) {
                return .deny(
                    reason: "Blocked by \(agentName)'s personal-agent firewall: coding project repository access (\(blockedPath)) is disabled for this agent.",
                    by: "Agent Firewall (\(agentName))"
                )
            }
        }

        // 3. Per-agent MCP allowlist & read-only MCP guardrails.
        if request.kind == .mcp {
            let normalizedServer = DuplexVoiceToolPolicy.normalizeServerName(request.server ?? "")
            let connectorSearch = request.server == ConnectorTools.name && request.tool == HomeLazyMCP.listTool
            if !connectorSearch, !allowedMCPServers.isEmpty, !normalizedServer.isEmpty, !allowedMCPServers.contains(normalizedServer) {
                return .deny(
                    reason: "Blocked by \(agentName)'s tool scope: MCP server '\(request.server ?? normalizedServer)' is not enabled for this agent.",
                    by: "Agent Tool Scope (\(agentName))"
                )
            }
            let enforcesReadOnlyHere = readOnlyMCPAll
                || (!normalizedServer.isEmpty && readOnlyMCPServers.contains(normalizedServer))
            if !connectorSearch, enforcesReadOnlyHere, !AgentConsultPolicy.isReadOnlyMCPTool(server: request.server, tool: request.tool) {
                return .deny(
                    reason: "Blocked by \(agentName)'s read-only MCP guardrail: mutating MCP tool '\(request.server ?? "mcp")/\(request.tool ?? "tool")' is not permitted.",
                    by: "Agent Guardrail (\(agentName))"
                )
            }
        }

        // 4. Compiled AgentPolicyRule evaluation (approval-before-spending/booking/messaging + custom rules).
        let botOutcome = botDecision(request, label: label)
        if case .deny = botOutcome { return botOutcome }
        guard !hardRules.isEmpty else { return botOutcome }
        let doc = AgentPolicyDocument(rules: hardRules)
        // A payment word in text, a search or a git command, or in a read-only tool's name, spends
        // nothing. Only the spending rules are left out; every other rule still decides.
        let settled = Set(hardRules.map(\.id).filter { Self.spendsNothing(request, ruleID: $0) })
        let decision = doc.evaluate(request, context: context, excluding: settled)
        switch decision.verdict {
        case .deny:
            return .deny(
                reason: "Blocked by \(agentName)'s guardrail (\(decision.ruleID)): \(decision.reason)",
                by: "Agent Guardrail (\(agentName))"
            )
        case .ask:
            // Avoid false positives on known read-only MCP search endpoints whose name includes "post".
            if request.kind == .mcp,
               DuplexVoiceToolPolicy.isKnownReadOnlyMCPTool(server: request.server, tool: request.tool),
               decision.ruleID.hasPrefix("agent-guardrail-messaging") {
                return botOutcome
            }
            let scope = decision.rule?.askEveryTime == true
                ? "\(decision.scope)|\(UUID().uuidString)"
                : decision.scope
            return .ask(
                title: "\(label) wants to \(decision.action)",
                detail: AgentPolicyGate.detail(decision, request: request, privateTerms: privateTerms),
                scope: scope,
                source: "Agent Guardrail (\(agentName))",
                action: decision.action
            )
        case .allow, .none:
            return botOutcome
        }
    }

    static let spendingShellRulePrefix = "agent-guardrail-spending-shell-"
    static let spendingMCPRulePrefix = "agent-guardrail-spending-mcp-"

    /// Look-up tools whose names hold a spending word as a noun. Listed by name: a tool that only
    /// sounds like a look-up keeps asking.
    private static let spendingLookups: [String: Set<String>] = [
        "seats_aero": ["list_transfer_partners", "list_transfer_program_mileage_programs"],
        "uber": ["uber_eats_track_order"],
    ]

    private static func spendsNothing(_ request: CantripHomeActionRequest, ruleID: String) -> Bool {
        if ruleID.hasPrefix(spendingShellRulePrefix) {
            // Text typed into a running program isn't a command line that can be read here.
            return request.kind == .shell && !request.taskInput && SpendingShellCommand.isHarmless(request.command)
        }
        if ruleID.hasPrefix(spendingMCPRulePrefix) {
            guard request.kind == .mcp else { return false }
            let server = DuplexVoiceToolPolicy.normalizeServerName(request.server ?? "")
            return spendingLookups[server]?.contains((request.tool ?? "").lowercased()) == true
        }
        return false
    }

    private func matchedBlockedProjectPath(
        for request: CantripHomeActionRequest,
        context: AgentPolicyContext
    ) -> String? {
        PersonalAgentFirewall.matchedBlockedProjectPath(
            for: request,
            context: context,
            blockedProjectPaths: blockedProjectPaths,
            allowlist: firewallAllowlist
        )
    }
}

/// Compiles an agent's linked Shared Rules and Custom Rules into soft prompt guidance and hard policy gates.
enum SharedRuleCompiler {
    static func resolve(
        agent: SpecialistAgent,
        library: [SharedRule],
        allAgents: [SpecialistAgent]
    ) -> [ResolvedAgentRule] {
        let rulesByID = Dictionary(uniqueKeysWithValues: library.map { ($0.id, $0) })
        var usageCounts: [UUID: Int] = [:]
        for candidate in allAgents {
            for link in candidate.sharedRuleLinks {
                usageCounts[link.ruleID, default: 0] += 1
            }
        }

        var resolved: [ResolvedAgentRule] = []
        for link in agent.sharedRuleLinks {
            guard let shared = rulesByID[link.ruleID] else { continue }
            let active = shared.enabled && !link.paused
            resolved.append(ResolvedAgentRule(
                id: shared.id,
                source: .shared,
                sharedRuleID: shared.id,
                title: shared.title,
                instruction: shared.instruction,
                kind: shared.kind,
                category: shared.category,
                guardrailSpec: shared.guardrailSpec,
                globallyEnabled: shared.enabled,
                locallyPaused: link.paused,
                effectivelyActive: active,
                syncedAgentCount: usageCounts[shared.id] ?? 1,
                origin: "library"
            ))
        }
        for custom in agent.customRules {
            resolved.append(ResolvedAgentRule(
                id: custom.id,
                source: .custom,
                sharedRuleID: nil,
                title: SharedRule.resolvedTitle(nil, instruction: custom.instruction),
                instruction: custom.instruction,
                kind: custom.kind,
                category: custom.category,
                guardrailSpec: custom.guardrailSpec,
                globallyEnabled: custom.enabled,
                locallyPaused: !custom.enabled,
                effectivelyActive: custom.enabled,
                syncedAgentCount: 1,
                origin: custom.origin ?? "user"
            ))
        }
        return resolved
    }

    static func compile(
        agent: SpecialistAgent,
        library: [SharedRule],
        allAgents: [SpecialistAgent] = [],
        blockedProjectPaths: [String] = [],
        firewallAllowlist: PersonalFirewallAllowlist = .empty
    ) -> AgentCompiledPolicy {
        let resolved = resolve(agent: agent, library: library, allAgents: allAgents.isEmpty ? [agent] : allAgents)
        var hardRules: [AgentPolicyRule] = []
        var readOnlyMCPAll = false
        var readOnlyMCPServers = Set<String>()
        var noShell = false
        var noFileWrites = false
        var noExternalNetwork = false
        var guidanceLines: [String] = []
        var guardrailSummaryLines: [String] = []

        for rule in resolved where rule.effectivelyActive {
            switch rule.kind {
            case .guidance:
                guidanceLines.append("- [\(AgentRuleCategory.displayTitle(rule.category))] \(rule.instruction)")
            case .guardrail:
                guardrailSummaryLines.append("- [\(AgentRuleCategory.displayTitle(rule.category)) · Enforced] \(rule.instruction)")
                let specs: [AgentGuardrailSpec]
                if let explicit = rule.guardrailSpec {
                    specs = [explicit]
                } else {
                    let inferred = AgentGuardrailSpec.inferredSpecs(from: rule.instruction)
                    specs = inferred
                }
                for (offset, spec) in specs.enumerated() {
                    let suffix = "\(rule.id.uuidString.prefix(8))-\(offset)"
                    switch spec.preset {
                    case .noShell:
                        noShell = true
                    case .noFileWrites:
                        noFileWrites = true
                    case .noExternalNetwork:
                        noExternalNetwork = true
                    case .readOnlyMCP:
                        let servers = (spec.mcpServers ?? [])
                            .map { DuplexVoiceToolPolicy.normalizeServerName($0) }
                            .filter { !$0.isEmpty }
                        if servers.isEmpty {
                            readOnlyMCPAll = true
                        } else {
                            readOnlyMCPServers.formUnion(servers)
                        }
                    case .approvalBeforeSpending:
                        hardRules.append(contentsOf: spendingApprovalRules(idSuffix: suffix, reason: rule.instruction))
                    case .approvalBeforeBooking:
                        hardRules.append(contentsOf: bookingApprovalRules(idSuffix: suffix, reason: rule.instruction))
                    case .approvalBeforeMessaging:
                        hardRules.append(contentsOf: messagingApprovalRules(idSuffix: suffix, reason: rule.instruction))
                    case .custom:
                        let customRule = AgentPolicyRule(
                            id: "agent-guardrail-custom-\(suffix)",
                            effect: spec.effect ?? .ask,
                            reason: rule.instruction,
                            enabled: true,
                            source: "agent:\(agent.id.uuidString)",
                            commands: spec.commands,
                            mcp: spec.mcp,
                            verbs: spec.verbs,
                            tools: spec.tools,
                            kinds: spec.kinds,
                            askEveryTime: spec.askEveryTime
                        )
                        if customRule.hasTarget {
                            hardRules.append(customRule)
                        }
                    }
                }
            }
        }

        var promptParts: [String] = []
        if !guidanceLines.isEmpty {
            promptParts.append("STANDING GUIDANCE RULES (follow every turn):\n" + guidanceLines.joined(separator: "\n"))
        }
        if !guardrailSummaryLines.isEmpty {
            promptParts.append("HARD GUARDRAILS (host-enforced by AgentPolicy; do not attempt to bypass):\n" + guardrailSummaryLines.joined(separator: "\n"))
        }

        let allowedServers = Set(
            agent.allowedMCPServers
                .map { DuplexVoiceToolPolicy.normalizeServerName($0) }
                .filter { !$0.isEmpty }
        )

        return AgentCompiledPolicy(
            agentID: agent.id,
            agentName: agent.name,
            hardRules: hardRules,
            readOnlyMCPAll: readOnlyMCPAll,
            readOnlyMCPServers: readOnlyMCPServers,
            noShell: noShell,
            noFileWrites: noFileWrites,
            noExternalNetwork: noExternalNetwork,
            allowedMCPServers: allowedServers,
            canAccessCodingProjects: agent.canAccessCodingProjects,
            blockedProjectPaths: agent.canAccessCodingProjects ? [] : blockedProjectPaths,
            firewallAllowlist: agent.canAccessCodingProjects ? .empty : firewallAllowlist,
            promptGuidance: promptParts.joined(separator: "\n\n"),
            botPermissions: agent.isFamiliarBot == true ? (agent.connectPermissions ?? [:]) : nil
        )
    }

    private static func spendingApprovalRules(idSuffix: String, reason: String) -> [AgentPolicyRule] {
        [
            AgentPolicyRule(
                id: AgentCompiledPolicy.spendingMCPRulePrefix + idSuffix,
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                mcp: ["*/*"],
                verbs: ["pay", "payment", "spend", "purchase", "buy", "checkout", "order", "place_order", "rides_request", "transfer", "charge", "deposit", "withdraw", "add_to_cart"],
                askEveryTime: true
            ),
            AgentPolicyRule(
                id: AgentCompiledPolicy.spendingShellRulePrefix + idSuffix,
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                commands: ["re:" + SpendingShellCommand.pattern],
                askEveryTime: true
            ),
        ]
    }

    private static func bookingApprovalRules(idSuffix: String, reason: String) -> [AgentPolicyRule] {
        [
            AgentPolicyRule(
                id: "agent-guardrail-booking-mcp-\(idSuffix)",
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                mcp: ["*/*"],
                verbs: ["book", "booking", "reserve", "reservation", "ticket", "confirm_booking", "rides_request"],
                askEveryTime: true
            ),
        ]
    }

    private static func messagingApprovalRules(idSuffix: String, reason: String) -> [AgentPolicyRule] {
        [
            AgentPolicyRule(
                id: "agent-guardrail-messaging-mcp-\(idSuffix)",
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                mcp: ["*/*"],
                verbs: ["send", "post", "reply", "comment", "publish", "tweet", "dm", "message", "email"],
                askEveryTime: true
            ),
            AgentPolicyRule(
                id: "agent-guardrail-messaging-browser-\(idSuffix)",
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                mcp: ["agent_chrome/*send*"],
                askEveryTime: true
            ),
            AgentPolicyRule(
                id: "agent-guardrail-messaging-shell-\(idSuffix)",
                effect: .ask,
                reason: reason,
                enabled: true,
                source: "agent-guardrail",
                commands: ["sendmail", "msmtp", "mail", "mailx", "messages-send"],
                askEveryTime: true
            ),
        ]
    }
}

// MARK: - Persistence Store (`rules.json`)

struct SharedRuleDocument: Codable, Equatable {
    var version = 1
    var revision = UUID()
    var rules: [SharedRule] = []
}

enum SharedRuleLibraryError: LocalizedError {
    case invalid(String)
    case notFound(String)

    var status: Int {
        switch self {
        case .invalid: return 400
        case .notFound: return 404
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalid(let msg), .notFound(let msg): return msg
        }
    }
}

@MainActor
final class SharedRuleLibrary: ObservableObject {
    static let shared = SharedRuleLibrary()

    nonisolated static let maximumRules = 200
    nonisolated static let maximumInstructionLength = 1_200

    @Published private(set) var rules: [SharedRule] = []
    @Published private(set) var revision = UUID()

    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? CantripHomeStore.rootDirectory.appendingPathComponent("rules.json")
        load()
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            rules = []
            return
        }
        do {
            if let doc = try PrivateFile.read(SharedRuleDocument.self, from: fileURL, decoder: Self.makeDecoder()) {
                rules = doc.rules
                revision = doc.revision
            }
        } catch {
            Log.write("rules: failed to read \(fileURL.path): \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        revision = UUID()
        let doc = SharedRuleDocument(version: 1, revision: revision, rules: rules)
        try PrivateFile.write(doc, to: fileURL, encoder: Self.makeEncoder())
    }

    func rule(id: UUID) -> SharedRule? {
        rules.first { $0.id == id }
    }

    func autoAttachRules() -> [SharedRule] {
        rules.filter(\.autoAttachToNewAgents)
    }

    @discardableResult
    func create(
        title: String? = nil,
        instruction: String,
        kind: AgentRuleKind = .guidance,
        category: String = AgentRuleCategory.general.rawValue,
        enabled: Bool = true,
        autoAttachToNewAgents: Bool = false,
        guardrailSpec: AgentGuardrailSpec? = nil,
        now: Date = Date()
    ) throws -> SharedRule {
        let cleaned = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= Self.maximumInstructionLength else {
            throw SharedRuleLibraryError.invalid("Rule instruction must be 1 to \(Self.maximumInstructionLength) characters.")
        }
        guard rules.count < Self.maximumRules else {
            throw SharedRuleLibraryError.invalid("Rule Library limit reached (\(Self.maximumRules) rules).")
        }
        let effectiveSpec: AgentGuardrailSpec?
        if kind == .guardrail {
            effectiveSpec = guardrailSpec ?? AgentGuardrailSpec.inferredSpecs(from: cleaned).first
        } else {
            effectiveSpec = nil
        }
        let rule = SharedRule(
            id: UUID(),
            title: title,
            instruction: cleaned,
            kind: kind,
            category: category,
            enabled: enabled,
            autoAttachToNewAgents: autoAttachToNewAgents,
            guardrailSpec: effectiveSpec,
            createdAt: now,
            updatedAt: now
        )
        rules.insert(rule, at: 0)
        try persist()
        return rule
    }

    @discardableResult
    func update(
        id: UUID,
        title: String? = nil,
        instruction: String? = nil,
        kind: AgentRuleKind? = nil,
        category: String? = nil,
        enabled: Bool? = nil,
        autoAttachToNewAgents: Bool? = nil,
        guardrailSpec: AgentGuardrailSpec?? = nil,
        now: Date = Date()
    ) throws -> SharedRule {
        guard let index = rules.firstIndex(where: { $0.id == id }) else {
            throw SharedRuleLibraryError.notFound("Shared rule not found.")
        }
        var current = rules[index]
        if let instruction {
            let cleaned = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, cleaned.count <= Self.maximumInstructionLength else {
                throw SharedRuleLibraryError.invalid("Rule instruction must be 1 to \(Self.maximumInstructionLength) characters.")
            }
            current.instruction = cleaned
            if title == nil {
                current.title = SharedRule.resolvedTitle(nil, instruction: cleaned)
            }
        }
        if let title {
            current.title = SharedRule.resolvedTitle(title, instruction: current.instruction)
        }
        if let kind {
            current.kind = kind
            if kind == .guidance {
                current.guardrailSpec = nil
            } else if current.guardrailSpec == nil {
                current.guardrailSpec = AgentGuardrailSpec.inferredSpecs(from: current.instruction).first
            }
        }
        if let category {
            current.category = AgentRuleCategory.normalized(category)
        }
        if let enabled {
            current.enabled = enabled
        }
        if let autoAttachToNewAgents {
            current.autoAttachToNewAgents = autoAttachToNewAgents
        }
        if let guardrailSpec {
            current.guardrailSpec = current.kind == .guardrail ? guardrailSpec : nil
        }
        current.updatedAt = now
        rules[index] = current
        try persist()
        return current
    }

    /// Deletes a shared rule from `rules.json` and unlinks it from every agent in `agentStore`.
    @discardableResult
    func delete(id: UUID, agentStore: SpecialistAgentStore? = nil) throws -> Int {
        guard let index = rules.firstIndex(where: { $0.id == id }) else {
            throw SharedRuleLibraryError.notFound("Shared rule not found.")
        }
        rules.remove(at: index)
        try persist()
        let store = agentStore ?? SpecialistAgentStore.shared
        let unlinked = store.unlinkSharedRule(id)
        return unlinked
    }
}
