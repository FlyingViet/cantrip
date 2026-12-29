import Foundation
import Combine
import os

// MARK: - Specialist Agent Models

/// Where APNs push alerts for a Specialist Agent (and its owned scheduled tasks) are delivered.
enum AgentNotificationTarget: String, Codable, CaseIterable, Equatable, Sendable {
    /// Deliver only to Familiar (`RemotePushTopic.familiar`). Default to prevent double pushes.
    case familiar
    /// Deliver only to Cantrip Agent (`RemotePushTopic.cantripAgent`).
    case cantrip
    /// Deliver to both Familiar and Cantrip Agent.
    case both

    var pushTopics: [String] {
        switch self {
        case .familiar: return [RemotePushTopic.familiar]
        case .cantrip: return [RemotePushTopic.cantripAgent]
        case .both: return [RemotePushTopic.familiar, RemotePushTopic.cantripAgent]
        }
    }
}

/// Persisted specialist agent definition stored in `~/.cache/Cantrip/home/agents.json`.
struct SpecialistAgent: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    /// Only the owner-facing bot creation endpoint opts in. Existing specialists keep their policy.
    var isFamiliarBot: Bool? = nil
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    /// Optional illustrated companion mascot preset or custom mascot ID (Familiar Atmosphere).
    var mascotID: String? = nil
    var expertise: String
    var sharedRuleLinks: [AgentRuleLink]
    var customRules: [AgentCustomRule]
    /// Scoped MCP server names (empty = personal default scope).
    var allowedMCPServers: [String]
    /// Per-connection Familiar Connect permission mode ("readOnly" | "askBeforeActing").
    var connectPermissions: [String: String]? = nil
    var ownedSpaceIDs: [UUID]
    var ownedTaskIDs: [UUID]
    /// Enables read-only consults and handoffs with collaborators.
    var collaborateWithAgents: Bool
    /// Explicit collaborator agent IDs this agent is permitted to mention/consult.
    var allowedCollaborators: [UUID]
    /// Visible under the collapsible Agents section in Cantrip (Mac & iOS).
    var showInCantrip: Bool
    /// Personal Agents firewall: false by default so personal agents never access dev repos or coding tabs.
    var canAccessCodingProjects: Bool
    /// Model tier hint ("auto", "fast", "standard", "deep", "local").
    var modelTier: String
    /// Privacy routing preference ("cloudAllowed" or "localOnly").
    var privacyMode: String
    /// Notification destination to prevent duplicate pushes across apps.
    var notificationTarget: AgentNotificationTarget
    var lastActivityAt: Date?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        subtitle: String = "",
        icon: String = "sparkles",
        accent: String = "#4C9DFF",
        mascotID: String? = nil,
        expertise: String = "",
        sharedRuleLinks: [AgentRuleLink] = [],
        customRules: [AgentCustomRule] = [],
        allowedMCPServers: [String] = [],
        connectPermissions: [String: String]? = nil,
        ownedSpaceIDs: [UUID] = [],
        ownedTaskIDs: [UUID] = [],
        collaborateWithAgents: Bool = true,
        allowedCollaborators: [UUID] = [],
        showInCantrip: Bool = true,
        canAccessCodingProjects: Bool = false,
        modelTier: String = "standard",
        privacyMode: String = "cloudAllowed",
        notificationTarget: AgentNotificationTarget = .familiar,
        lastActivityAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.subtitle = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        self.icon = icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "sparkles" : icon
        self.accent = Self.validatedAccent(accent) ?? "#4C9DFF"
        self.mascotID = mascotID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? mascotID?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        self.expertise = expertise.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sharedRuleLinks = sharedRuleLinks
        self.customRules = customRules
        self.allowedMCPServers = allowedMCPServers
        self.connectPermissions = connectPermissions
        self.ownedSpaceIDs = ownedSpaceIDs
        self.ownedTaskIDs = ownedTaskIDs
        self.collaborateWithAgents = collaborateWithAgents
        self.allowedCollaborators = allowedCollaborators.filter { $0 != id }
        self.showInCantrip = showInCantrip
        self.canAccessCodingProjects = canAccessCodingProjects
        self.modelTier = modelTier.isEmpty ? "standard" : modelTier
        self.privacyMode = privacyMode == "localOnly" ? "localOnly" : "cloudAllowed"
        self.notificationTarget = notificationTarget
        self.lastActivityAt = lastActivityAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    static func validatedAccent(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              trimmed.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }
}

/// Logged inter-agent activity surfaced in the macOS Inspector's Profile & Comms views.
struct AgentCommsEvent: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case consult
        case delegate
        case handoff
    }

    var id: UUID
    var kind: Kind
    var fromID: UUID?
    var fromLabel: String
    var toID: UUID
    var toLabel: String
    var summary: String
    var hopDepth: Int
    var status: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        kind: Kind,
        fromID: UUID?,
        fromLabel: String,
        toID: UUID,
        toLabel: String,
        summary: String,
        hopDepth: Int = 1,
        status: String = "completed",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.fromID = fromID
        self.fromLabel = fromLabel
        self.toID = toID
        self.toLabel = toLabel
        self.summary = String(summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280))
        self.hopDepth = hopDepth
        self.status = status
        self.createdAt = createdAt
    }
}

// MARK: - Thread-safe Runtime Registry (used by AgentPolicyGate & Backends off MainActor)

struct AgentConsultScope: Equatable, Sendable {
    var targetAgentID: UUID
    var targetAgentName: String
    var allowedMCPServers: Set<String>
    var compiledPolicy: AgentCompiledPolicy
}

/// Thread-safe snapshot of active Specialist Agent runtime policies and consult scopes so
/// `AgentPolicyGate.decide` and backend configuration on background queues can enforce hard rules
/// synchronously without hopping to the MainActor.
enum SpecialistAgentRuntimeRegistry {
    private struct State {
        /// Maps a session ID (either an agent's own session ID or a hidden task-run session ID
        /// owned by an agent) to the agent's compiled policy.
        var sessionPolicies: [UUID: AgentCompiledPolicy] = [:]
        /// Agent session IDs themselves (distinct from hidden task runs) so backends skip FolderInstructions.
        var agentSessionIDs: Set<UUID> = []
        /// Temporary agent-consult child session IDs -> target read-only MCP consult scope.
        var consultScopes: [UUID: AgentConsultScope] = [:]
        /// Open coding project workdirs (canonical paths) for enforcing the Personal Agents firewall.
        var projectWorkdirs: [String] = []
    }

    private nonisolated static let lock = OSAllocatedUnfairLock(initialState: State())

    nonisolated static func registerAgentSession(_ sessionID: UUID, policy: AgentCompiledPolicy) {
        lock.withLock {
            $0.agentSessionIDs.insert(sessionID)
            $0.sessionPolicies[sessionID] = policy
            if policy.botPermissions != nil {
                for id in $0.sessionPolicies.keys where $0.sessionPolicies[id]?.agentID == policy.agentID {
                    $0.sessionPolicies[id] = policy
                }
            }
        }
    }

    nonisolated static func unregisterAgentSession(_ sessionID: UUID) {
        lock.withLock {
            $0.agentSessionIDs.remove(sessionID)
            $0.sessionPolicies[sessionID] = nil
        }
    }

    nonisolated static func registerTaskRunSession(_ sessionID: UUID, policy: AgentCompiledPolicy) {
        lock.withLock {
            $0.sessionPolicies[sessionID] = policy
        }
    }

    nonisolated static func unregisterTaskRunSession(_ sessionID: UUID) {
        lock.withLock {
            $0.sessionPolicies[sessionID] = nil
        }
    }

    nonisolated static func registerConsultScope(childID: UUID, scope: AgentConsultScope) {
        lock.withLock {
            $0.consultScopes[childID] = scope
        }
    }

    nonisolated static func unregisterConsultScope(childID: UUID) {
        lock.withLock {
            $0.consultScopes[childID] = nil
        }
    }

    nonisolated static func setProjectWorkdirs(_ paths: [String]) {
        let canonical = paths
            .map { AgentPolicyMatcher.canonical($0) }
            .filter { !$0.isEmpty }
        lock.withLock { $0.projectWorkdirs = canonical }
    }

    nonisolated static func projectWorkdirs() -> [String] {
        lock.withLock { $0.projectWorkdirs }
    }

    nonisolated static func isSpecialistAgentSession(_ sessionID: UUID?) -> Bool {
        guard let sessionID else { return false }
        return lock.withLock { $0.agentSessionIDs.contains(sessionID) }
    }

    nonisolated static func policy(forSessionID sessionID: UUID?) -> AgentCompiledPolicy? {
        guard let sessionID else { return nil }
        return lock.withLock { $0.sessionPolicies[sessionID] }
    }

    nonisolated static func consultScope(forChildID childID: UUID?) -> AgentConsultScope? {
        guard let childID else { return nil }
        return lock.withLock { $0.consultScopes[childID] }
    }

    nonisolated static func resetForTests() {
        lock.withLock { $0 = State() }
    }
}

// MARK: - Agent Consult Policy (Read-only MCP in target scope, Hop Depth 1)

/// Host-enforced policy for `.agentConsult` temporary read-only agent-to-agent consults.
/// Permits ONLY read-only MCP tools inside the target agent's allowed MCP scope (and the Space/Task
/// context already injected into the consult prompt). Denies shell, file writes, external URLs,
/// mutating MCP calls, interactive approval prompts, and nested consults (max hop depth 1).
enum AgentConsultPolicy {
    static let maxHopDepth = 1

    /// Servers excluded from personal agent consults when the target agent has no explicit allowlist.
    static let excludedDefaultServers: Set<String> = [
        "agent_chrome", "bitwarden", "cantrip_code", "cantrip_windows", "forms", "mobbin", "n8n",
        "rea", "revenuecat", "sentry", "supabase", "xcode",
    ]

    /// Fail-closed mutating/write tool verbs blocked in read-only MCP consults and readOnlyMCP guardrails.
    private static let mutatingToolVerbs: Set<String> = [
        "create", "delete", "remove", "update", "patch", "put", "post", "send", "reply",
        "comment", "publish", "tweet", "dm", "message", "book", "booking", "reserve",
        "pay", "payment", "spend", "buy", "purchase", "order", "place", "checkout",
        "transfer", "charge", "deposit", "withdraw", "add", "set", "edit", "write",
        "clear", "expire", "cancel", "archive", "move", "mutate", "restore", "request",
        "upload", "type", "click", "press", "submit", "unlock", "lock", "login", "execute",
        "run", "start", "stop", "restart", "toggle", "call", "trigger", "approve", "decline",
        "revoke", "reset", "drop", "insert", "dedupe", "save", "close", "unlink", "link",
        "revert", "migrate", "import", "rename", "assign", "switch", "invoke", "open",
    ]

    /// Fail-closed allowlist for read-only Xcode MCP diagnostic/listing tools.
    private static let allowedXcodeReadOnlyTools: Set<String> = [
        "getbuildlog", "getconsoleoutput", "getcrashissuelogs",
        "getfieldperformanceissuelogs", "getfilecompilerflags",
        "gettargetbuildsettings", "gettestlist", "gettopcrashissues",
        "gettopfieldperformanceissues", "xcodelistrundestinations",
        "xcodelistschemes", "xcodelisttargets", "xcodelisttestplans",
        "xcodelistworkspaces", "xcoderefreshcodeissuesinfile",
    ]

    /// Splits snake_case, kebab-case, and camelCase tool names into lowercase word tokens.
    private nonisolated static func toolNameWords(_ raw: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(raw)
        for index in chars.indices {
            let ch = chars[index]
            if !ch.isLetter && !ch.isNumber {
                if !current.isEmpty {
                    words.append(current.lowercased())
                    current = ""
                }
                continue
            }
            if ch.isUppercase && !current.isEmpty {
                let prev = chars[index - 1]
                let nextIsLower = (index + 1 < chars.count) && chars[index + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    words.append(current.lowercased())
                    current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty {
            words.append(current.lowercased())
        }
        return words
    }

    /// Strict fail-closed check: returns true only for read-only MCP tools.
    nonisolated static func isReadOnlyMCPTool(server: String?, tool: String?) -> Bool {
        guard let server, !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        let normalizedServer = DuplexVoiceToolPolicy.normalizeServerName(server)
        if DuplexVoiceToolPolicy.isKnownReadOnlyMCPTool(server: server, tool: tool) {
            return true
        }
        var rawName = (tool ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else { return false }
        let lowered = rawName.lowercased()
        let mcpPrefix = "mcp__\(normalizedServer)__"
        let dashPrefix = "\(normalizedServer)-"
        if lowered.hasPrefix(mcpPrefix) {
            rawName = String(rawName.dropFirst(mcpPrefix.count))
        } else if lowered.hasPrefix(dashPrefix) {
            rawName = String(rawName.dropFirst(dashPrefix.count))
        }
        let name = rawName.lowercased()
        if normalizedServer == "xcode" {
            let compact = name.filter { $0.isLetter || $0.isNumber }
            return allowedXcodeReadOnlyTools.contains(compact)
        }
        let words = toolNameWords(rawName)
        guard !words.isEmpty else { return false }
        if words.first == "build" || words.first == "render" {
            return false
        }
        let tokens = Set(words)
        if !tokens.isDisjoint(with: mutatingToolVerbs) {
            return false
        }
        // Specific compound blocks even if verbs change.
        if normalizedServer == "uber" && DuplexVoiceToolPolicy.blockedUberTools.contains(name) { return false }
        if normalizedServer == "spotify" && DuplexVoiceToolPolicy.blockedSpotifyTools.contains(name) { return false }
        if normalizedServer == "kiwi" && DuplexVoiceToolPolicy.blockedKiwiTools.contains(name) { return false }
        if normalizedServer == "seats_aero" && DuplexVoiceToolPolicy.blockedSeatsAeroTools.contains(name) { return false }
        if normalizedServer == "notion" && !DuplexVoiceToolPolicy.allowedNotionTools.contains(name) { return false }
        return true
    }

    /// Evaluates a tool call inside an `.agentConsult` session. Returns nil when allowed, or a denial reason.
    /// Personal agents (`canAccessCodingProjects == false`) may only use read-only MCP tools in their
    /// allowed scope. Coding agents (`canAccessCodingProjects == true`) may also perform read-only file
    /// reads and read-only inspection shell commands while still enforcing all compiled guardrails
    /// (including `noFileWrites`, `noShell`, and MCP scope) and never modifying files or chaining consults.
    nonisolated static func denial(
        for request: CantripHomeActionRequest,
        scope: AgentConsultScope?,
        context: AgentPolicyContext
    ) -> String? {
        let isCodingAgent = scope?.compiledPolicy.canAccessCodingProjects == true
        if scope?.compiledPolicy.botPermissions != nil {
            return "Team and bot consultations are limited to the supplied request."
        }
        if let scope,
           let outcome = scope.compiledPolicy.evaluate(request, context: context, label: scope.targetAgentName) {
            switch outcome {
            case .deny(let reason, _):
                return reason
            case .ask(_, _, _, _, let action):
                return "Agent consult cannot pause for interactive approval to \(action)."
            case .allow, .prompt:
                break
            }
        }
        switch request.kind {
        case .mcp:
            let normalizedServer = DuplexVoiceToolPolicy.normalizeServerName(request.server ?? "")
            guard !normalizedServer.isEmpty else {
                return "Agent consult requires a named read-only MCP server."
            }
            if let scope {
                if !scope.allowedMCPServers.isEmpty {
                    guard scope.allowedMCPServers.contains(normalizedServer) else {
                        return "Consult on \(scope.targetAgentName) cannot use MCP server '\(request.server ?? normalizedServer)' outside its allowed scope."
                    }
                } else if excludedDefaultServers.contains(normalizedServer) {
                    return "Consult on \(scope.targetAgentName) cannot use privileged or coding MCP server '\(request.server ?? normalizedServer)'."
                }
            } else if excludedDefaultServers.contains(normalizedServer) {
                return "Agent consult cannot use privileged or coding MCP server '\(request.server ?? normalizedServer)'."
            }
            guard isReadOnlyMCPTool(server: request.server, tool: request.tool) else {
                return "Agent consult is read-only: mutating MCP tool '\(request.server ?? "mcp")/\(request.tool ?? "tool")' is denied."
            }
            return nil
        case .read:
            if isCodingAgent { return nil }
            return "Agent-to-agent consults are read-only and may only use read-only MCP tools in the target agent's scope plus the provided Space/Task context."
        case .shell:
            if isCodingAgent {
                if !request.taskInput && !request.writesFiles && TabAskPolicy.isReadOnlyCommand(request.command) {
                    return nil
                }
                return "Coding agent consult is read-only: only read-only inspection shell commands are permitted (no writes, builds, or nested tab asks)."
            }
            return "Agent-to-agent consults are read-only and may only use read-only MCP tools in the target agent's scope plus the provided Space/Task context."
        case .write:
            return "Agent consult is read-only: file modifications are not permitted."
        case .url, .other:
            return "Agent-to-agent consults are read-only and may only use read-only MCP tools in the target agent's scope plus the provided Space/Task context."
        }
    }
}

// MARK: - Persistence Store (`agents.json`)

struct SpecialistAgentDocument: Codable, Equatable {
    var version = 1
    var revision = UUID()
    var agents: [SpecialistAgent] = []
    var comms: [AgentCommsEvent] = []
    var botNotebooks: [UUID: FamiliarBotNotebook]? = nil
}

enum SpecialistAgentError: LocalizedError {
    case invalid(String)
    case notFound(String)
    case forbidden(String)

    var status: Int {
        switch self {
        case .invalid: return 400
        case .notFound: return 404
        case .forbidden: return 403
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalid(let msg), .notFound(let msg), .forbidden(let msg): return msg
        }
    }
}

struct SpecialistAgentCreateInput: Sendable {
    var name: String
    var subtitle: String = ""
    var icon: String = "sparkles"
    var accent: String = "#4C9DFF"
    var mascotID: String? = nil
    var expertise: String = ""
    var sharedRuleLinks: [AgentRuleLink]? = nil
    var customRules: [AgentCustomRule] = []
    var allowedMCPServers: [String] = []
    var connectPermissions: [String: String]? = nil
    var ownedSpaceIDs: [UUID] = []
    var ownedTaskIDs: [UUID] = []
    var collaborateWithAgents: Bool = true
    var allowedCollaborators: [UUID] = []
    var showInCantrip: Bool = true
    var canAccessCodingProjects: Bool = false
    var modelTier: String = "standard"
    var privacyMode: String = "cloudAllowed"
    var notificationTarget: AgentNotificationTarget = .familiar
    var isFamiliarBot = false
}

struct SpecialistAgentPatch: Sendable {
    var name: String? = nil
    var subtitle: String? = nil
    var icon: String? = nil
    var accent: String? = nil
    var mascotID: String? = nil
    var expertise: String? = nil
    var sharedRuleLinks: [AgentRuleLink]? = nil
    var customRules: [AgentCustomRule]? = nil
    var allowedMCPServers: [String]? = nil
    var connectPermissions: [String: String]? = nil
    var ownedSpaceIDs: [UUID]? = nil
    var ownedTaskIDs: [UUID]? = nil
    var collaborateWithAgents: Bool? = nil
    var allowedCollaborators: [UUID]? = nil
    var showInCantrip: Bool? = nil
    var canAccessCodingProjects: Bool? = nil
    var modelTier: String? = nil
    var privacyMode: String? = nil
    var notificationTarget: AgentNotificationTarget? = nil
}

@MainActor
final class SpecialistAgentStore: ObservableObject {
    static let shared = SpecialistAgentStore()

    static let maximumAgents = 40
    static let maximumComms = 200

    @Published private(set) var agents: [SpecialistAgent] = []
    @Published private(set) var comms: [AgentCommsEvent] = []
    private(set) var botNotebooks: [UUID: FamiliarBotNotebook] = [:]
    @Published private(set) var revision = UUID()

    let fileURL: URL
    let ruleLibrary: SharedRuleLibrary
    let allowlistStore: PersonalFirewallAllowlistStore

    /// Called whenever the agent list or rules change so `SessionManager` keeps `agentSessions` in sync.
    var onAgentsChanged: (([SpecialistAgent]) -> Void)?

    init(
        fileURL: URL? = nil,
        ruleLibrary: SharedRuleLibrary? = nil,
        allowlistStore: PersonalFirewallAllowlistStore? = nil
    ) {
        let resolvedURL = fileURL ?? CantripHomeStore.rootDirectory.appendingPathComponent("agents.json")
        self.fileURL = resolvedURL
        self.ruleLibrary = ruleLibrary ?? .shared
        if let allowlistStore {
            self.allowlistStore = allowlistStore
        } else if fileURL == nil {
            self.allowlistStore = .shared
        } else {
            self.allowlistStore = PersonalFirewallAllowlistStore(
                fileURL: resolvedURL
                    .deletingLastPathComponent()
                    .appendingPathComponent(PersonalFirewallAllowlistStore.defaultFileName)
            )
        }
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
            agents = []
            comms = []
            botNotebooks = [:]
            return
        }
        do {
            if let doc = try PrivateFile.read(SpecialistAgentDocument.self, from: fileURL, decoder: Self.makeDecoder()) {
                agents = doc.agents
                comms = doc.comms
                botNotebooks = doc.botNotebooks ?? [:]
                revision = doc.revision
                refreshRuntimeRegistry()
            }
        } catch {
            Log.write("agents: failed to read \(fileURL.path): \(error.localizedDescription)")
        }
    }

    private func persist(staged: [SpecialistAgent]? = nil) throws {
        let nextRevision = UUID()
        let doc = SpecialistAgentDocument(version: 1, revision: nextRevision, agents: staged ?? agents, comms: comms,
                                           botNotebooks: botNotebooks.isEmpty ? nil : botNotebooks)
        try PrivateFile.write(doc, to: fileURL, encoder: Self.makeEncoder())
        if let staged { agents = staged }
        revision = nextRevision
        refreshRuntimeRegistry()
        onAgentsChanged?(agents)
    }

    func agent(id: UUID) -> SpecialistAgent? {
        agents.first { $0.id == id }
    }

    func saveBotNotebook(_ notebook: FamiliarBotNotebook, for id: UUID, replacing revision: UUID) throws {
        guard agent(id: id)?.isFamiliarBot == true, let previous = botNotebooks[id] else {
            throw CantripHomeError(404, "Bot not found.")
        }
        guard previous.revision == revision else {
            throw CantripHomeError(409, "This bot changed. Reload before saving.")
        }
        try notebook.validate(owner: id, agents: agents)
        var updated = notebook
        updated.revision = UUID()
        botNotebooks[id] = updated
        do { try persist() }
        catch { botNotebooks[id] = previous; throw error }
    }

    func resolvedRules(for agent: SpecialistAgent) -> [ResolvedAgentRule] {
        SharedRuleCompiler.resolve(agent: agent, library: ruleLibrary.rules, allAgents: agents)
    }

    func compiledPolicy(
        for agentID: UUID,
        blockedProjectPaths: [String]? = nil,
        firewallAllowlist: PersonalFirewallAllowlist? = nil
    ) -> AgentCompiledPolicy? {
        guard let agent = agent(id: agentID) else { return nil }
        return SharedRuleCompiler.compile(
            agent: agent,
            library: ruleLibrary.rules,
            allAgents: agents,
            blockedProjectPaths: blockedProjectPaths ?? SpecialistAgentRuntimeRegistry.projectWorkdirs(),
            firewallAllowlist: firewallAllowlist ?? allowlistStore.current()
        )
    }

    func refreshRuntimeRegistry() {
        let blocked = SpecialistAgentRuntimeRegistry.projectWorkdirs()
        let allowlist = allowlistStore.current()
        for agent in agents {
            let compiled = SharedRuleCompiler.compile(
                agent: agent,
                library: ruleLibrary.rules,
                allAgents: agents,
                blockedProjectPaths: blocked,
                firewallAllowlist: allowlist
            )
            SpecialistAgentRuntimeRegistry.registerAgentSession(agent.id, policy: compiled)
        }
    }

    @discardableResult
    func create(_ input: SpecialistAgentCreateInput, now: Date = Date()) throws -> SpecialistAgent {
        let name = input.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60 else {
            throw SpecialistAgentError.invalid("Agent name must be 1 to 60 characters.")
        }
        guard agents.count < Self.maximumAgents else {
            throw SpecialistAgentError.invalid("Specialist Agent limit reached (\(Self.maximumAgents)).")
        }
        let validRuleIDs = Set(ruleLibrary.rules.map(\.id))
        let links: [AgentRuleLink]
        if let explicit = input.sharedRuleLinks {
            var seen = Set<UUID>()
            links = explicit.filter { validRuleIDs.contains($0.ruleID) && seen.insert($0.ruleID).inserted }
        } else {
            links = ruleLibrary.autoAttachRules().map { AgentRuleLink(ruleID: $0.id, paused: false) }
        }
        let validAgentIDs = Set(agents.map(\.id))
        let collaborators = Array(Set(input.allowedCollaborators).intersection(validAgentIDs))

        var agent = SpecialistAgent(
            id: UUID(),
            name: name,
            subtitle: String(input.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120)),
            icon: input.icon,
            accent: input.accent,
            mascotID: input.mascotID,
            expertise: String(input.expertise.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000)),
            sharedRuleLinks: links,
            customRules: input.customRules,
            allowedMCPServers: normalizedServers(input.allowedMCPServers),
            connectPermissions: input.connectPermissions,
            ownedSpaceIDs: uniqueUUIDs(input.ownedSpaceIDs),
            ownedTaskIDs: uniqueUUIDs(input.ownedTaskIDs),
            collaborateWithAgents: input.collaborateWithAgents,
            allowedCollaborators: collaborators,
            showInCantrip: input.showInCantrip,
            canAccessCodingProjects: input.canAccessCodingProjects,
            modelTier: input.modelTier,
            privacyMode: input.privacyMode,
            notificationTarget: input.notificationTarget,
            lastActivityAt: now,
            createdAt: now,
            updatedAt: now
        )
        if input.isFamiliarBot {
            agent.isFamiliarBot = true
            try FamiliarBotNotebook.validateProfile(agent)
            botNotebooks[agent.id] = FamiliarBotNotebook()
        }
        agents.append(agent)
        do { try persist() }
        catch {
            agents.removeLast()
            botNotebooks[agent.id] = nil
            throw error
        }
        return agent
    }

    @discardableResult
    func update(id: UUID, patch: SpecialistAgentPatch, now: Date = Date()) throws -> SpecialistAgent {
        guard let index = agents.firstIndex(where: { $0.id == id }) else {
            throw SpecialistAgentError.notFound("Specialist agent not found.")
        }
        var current = agents[index]
        if let name = patch.name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60 else {
                throw SpecialistAgentError.invalid("Agent name must be 1 to 60 characters.")
            }
            current.name = trimmed
        }
        if let subtitle = patch.subtitle {
            current.subtitle = String(subtitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        }
        if let icon = patch.icon, !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            current.icon = icon.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let accent = patch.accent, let valid = SpecialistAgent.validatedAccent(accent) {
            current.accent = valid
        }
        if let mascotID = patch.mascotID {
            let trimmed = mascotID.trimmingCharacters(in: .whitespacesAndNewlines)
            current.mascotID = trimmed.isEmpty ? nil : String(trimmed.prefix(48))
        }
        if let expertise = patch.expertise {
            current.expertise = String(expertise.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
        }
        if let links = patch.sharedRuleLinks {
            let validRuleIDs = Set(ruleLibrary.rules.map(\.id))
            var seen = Set<UUID>()
            current.sharedRuleLinks = links.filter { validRuleIDs.contains($0.ruleID) && seen.insert($0.ruleID).inserted }
        }
        if let customRules = patch.customRules {
            current.customRules = customRules.filter { !$0.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        if let servers = patch.allowedMCPServers {
            current.allowedMCPServers = normalizedServers(servers)
        }
        if let connectPermissions = patch.connectPermissions {
            current.connectPermissions = connectPermissions
        }
        if let spaceIDs = patch.ownedSpaceIDs {
            current.ownedSpaceIDs = uniqueUUIDs(spaceIDs)
        }
        if let taskIDs = patch.ownedTaskIDs {
            current.ownedTaskIDs = uniqueUUIDs(taskIDs)
        }
        if let collaborate = patch.collaborateWithAgents {
            current.collaborateWithAgents = collaborate
        }
        if let collaborators = patch.allowedCollaborators {
            let validIDs = Set(agents.map(\.id)).subtracting([id])
            current.allowedCollaborators = uniqueUUIDs(collaborators).filter { validIDs.contains($0) }
        }
        if let show = patch.showInCantrip {
            current.showInCantrip = show
        }
        if let coding = patch.canAccessCodingProjects {
            current.canAccessCodingProjects = coding
        }
        if let tier = patch.modelTier, !tier.isEmpty {
            current.modelTier = tier
        }
        if let privacy = patch.privacyMode {
            current.privacyMode = privacy == "localOnly" ? "localOnly" : "cloudAllowed"
        }
        if let target = patch.notificationTarget {
            current.notificationTarget = target
        }
        current.updatedAt = now
        if current.isFamiliarBot == true { try FamiliarBotNotebook.validateProfile(current) }
        let previous = agents[index]
        agents[index] = current
        do {
            try persist()
        } catch {
            agents[index] = previous
            throw error
        }
        return current
    }

    /// Atomically applies patches to multiple agents in a single disk write; if validation or
    /// persistence fails, in-memory `agents` and runtime policy registry remain completely unchanged.
    func batchUpdate(_ updates: [(UUID, SpecialistAgentPatch)], now: Date = Date()) throws {
        guard !updates.isEmpty else { return }
        var staged = agents
        let validRuleIDs = Set(ruleLibrary.rules.map(\.id))
        let allIDs = Set(staged.map(\.id))

        for (id, patch) in updates {
            guard let index = staged.firstIndex(where: { $0.id == id }) else {
                throw SpecialistAgentError.notFound("Specialist agent not found.")
            }
            var current = staged[index]
            if let name = patch.name {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.count <= 60 else {
                    throw SpecialistAgentError.invalid("Agent name must be 1 to 60 characters.")
                }
                current.name = trimmed
            }
            if let subtitle = patch.subtitle {
                current.subtitle = String(subtitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
            }
            if let icon = patch.icon, !icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                current.icon = icon.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let accent = patch.accent, let valid = SpecialistAgent.validatedAccent(accent) {
                current.accent = valid
            }
            if let mascotID = patch.mascotID {
                let trimmed = mascotID.trimmingCharacters(in: .whitespacesAndNewlines)
                current.mascotID = trimmed.isEmpty ? nil : String(trimmed.prefix(48))
            }
            if let expertise = patch.expertise {
                current.expertise = String(expertise.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_000))
            }
            if let links = patch.sharedRuleLinks {
                var seen = Set<UUID>()
                current.sharedRuleLinks = links.filter { validRuleIDs.contains($0.ruleID) && seen.insert($0.ruleID).inserted }
            }
            if let customRules = patch.customRules {
                current.customRules = customRules.filter { !$0.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
            if let servers = patch.allowedMCPServers {
                current.allowedMCPServers = normalizedServers(servers)
            }
            if let connectPermissions = patch.connectPermissions {
                current.connectPermissions = connectPermissions
            }
            if let spaceIDs = patch.ownedSpaceIDs { current.ownedSpaceIDs = uniqueUUIDs(spaceIDs) }
            if let taskIDs = patch.ownedTaskIDs { current.ownedTaskIDs = uniqueUUIDs(taskIDs) }
            if let collaborate = patch.collaborateWithAgents { current.collaborateWithAgents = collaborate }
            if let collaborators = patch.allowedCollaborators {
                let valid = allIDs.subtracting([id])
                current.allowedCollaborators = uniqueUUIDs(collaborators).filter { valid.contains($0) }
            }
            if let show = patch.showInCantrip { current.showInCantrip = show }
            if let coding = patch.canAccessCodingProjects { current.canAccessCodingProjects = coding }
            if let tier = patch.modelTier, !tier.isEmpty { current.modelTier = tier }
            if let privacy = patch.privacyMode {
                current.privacyMode = privacy == "localOnly" ? "localOnly" : "cloudAllowed"
            }
            if let target = patch.notificationTarget { current.notificationTarget = target }
            current.updatedAt = now
            if current.isFamiliarBot == true { try FamiliarBotNotebook.validateProfile(current) }
            staged[index] = current
        }

        try persist(staged: staged)
    }

    func delete(id: UUID) throws {
        guard let index = agents.firstIndex(where: { $0.id == id }) else {
            throw SpecialistAgentError.notFound("Specialist agent not found.")
        }
        let previousAgents = agents
        let previousNotebooks = botNotebooks
        if agents[index].isFamiliarBot == true {
            guard !CantripHomeStore.shared.tasks.contains(where: { $0.ownerAgentID == id }),
                  !EventTriggerEngine.shared.list().contains(where: { $0.targetAgentID == id }) else {
                throw SpecialistAgentError.forbidden("Remove the bot's routines and event watches before deleting it.")
            }
            botNotebooks[id] = nil
            for owner in Array(botNotebooks.keys) {
                botNotebooks[owner]?.revoke(id)
            }
        }
        agents.remove(at: index)
        for i in agents.indices {
            agents[i].allowedCollaborators.removeAll { $0 == id }
        }
        do { try persist() }
        catch {
            agents = previousAgents
            botNotebooks = previousNotebooks
            throw error
        }
        SpecialistAgentRuntimeRegistry.unregisterAgentSession(id)
    }

    /// Promotes a custom agent-only rule into `ruleLibrary`, replacing it on the agent with a shared link.
    func promoteCustomRule(
        agentID: UUID,
        customRuleID: UUID,
        autoAttachToNewAgents: Bool = false,
        now: Date = Date()
    ) throws -> (rule: SharedRule, agent: SpecialistAgent) {
        guard let agentIndex = agents.firstIndex(where: { $0.id == agentID }) else {
            throw SpecialistAgentError.notFound("Specialist agent not found.")
        }
        guard let ruleIndex = agents[agentIndex].customRules.firstIndex(where: { $0.id == customRuleID }) else {
            throw SpecialistAgentError.notFound("Custom rule not found on this agent.")
        }
        let custom = agents[agentIndex].customRules[ruleIndex]
        let shared = try ruleLibrary.create(
            instruction: custom.instruction,
            kind: custom.kind,
            category: custom.category,
            enabled: true,
            autoAttachToNewAgents: autoAttachToNewAgents,
            guardrailSpec: custom.guardrailSpec,
            now: now
        )
        agents[agentIndex].customRules.remove(at: ruleIndex)
        agents[agentIndex].sharedRuleLinks.insert(AgentRuleLink(ruleID: shared.id, paused: !custom.enabled), at: 0)
        agents[agentIndex].updatedAt = now
        try persist()
        return (shared, agents[agentIndex])
    }

    /// Removes links to a deleted SharedRule from every agent and persists if any changed.
    @discardableResult
    func unlinkSharedRule(_ ruleID: UUID) -> Int {
        var count = 0
        for index in agents.indices {
            let before = agents[index].sharedRuleLinks.count
            agents[index].sharedRuleLinks.removeAll { $0.ruleID == ruleID }
            if agents[index].sharedRuleLinks.count != before {
                count += 1
            }
        }
        if count > 0 {
            try? persist()
        } else {
            refreshRuntimeRegistry()
        }
        return count
    }

    /// Updates which agents have `ruleID` attached (preserving existing `paused` override for still-linked agents).
    func setRuleAssignment(ruleID: UUID, assignedAgentIDs: Set<UUID>, now: Date = Date()) throws {
        guard ruleLibrary.rule(id: ruleID) != nil else {
            throw SharedRuleLibraryError.notFound("Shared rule not found.")
        }
        var changed = false
        for index in agents.indices {
            let agentID = agents[index].id
            let hasLink = agents[index].sharedRuleLinks.contains { $0.ruleID == ruleID }
            let shouldHave = assignedAgentIDs.contains(agentID)
            if shouldHave && !hasLink {
                agents[index].sharedRuleLinks.append(AgentRuleLink(ruleID: ruleID, paused: false))
                agents[index].updatedAt = now
                changed = true
            } else if !shouldHave && hasLink {
                agents[index].sharedRuleLinks.removeAll { $0.ruleID == ruleID }
                agents[index].updatedAt = now
                changed = true
            }
        }
        if changed { try persist() }
    }

    func markActivity(agentID: UUID, at date: Date = Date()) {
        guard let index = agents.firstIndex(where: { $0.id == agentID }) else { return }
        agents[index].lastActivityAt = date
        try? persist()
    }

    func recordComms(_ event: AgentCommsEvent) {
        comms.insert(event, at: 0)
        if comms.count > Self.maximumComms {
            comms = Array(comms.prefix(Self.maximumComms))
        }
        if let index = agents.firstIndex(where: { $0.id == event.toID }) {
            agents[index].lastActivityAt = event.createdAt
        }
        try? persist()
    }

    func updateCommsStatus(id: UUID, status: String) {
        guard let index = comms.firstIndex(where: { $0.id == id }) else { return }
        comms[index].status = status
        try? persist()
    }

    func commsEvents(for agentID: UUID, limit: Int = 25) -> [AgentCommsEvent] {
        Array(comms.filter { $0.toID == agentID || $0.fromID == agentID }.prefix(limit))
    }

    /// Checks whether `askerAgentID` is allowed to consult `targetAgentID`.
    func canConsult(from askerAgentID: UUID, to targetAgentID: UUID) -> (allowed: Bool, reason: String?) {
        guard askerAgentID != targetAgentID else {
            return (false, "An agent cannot consult itself.")
        }
        guard let asker = agent(id: askerAgentID) else {
            return (false, "Asking agent not found.")
        }
        guard let target = agent(id: targetAgentID) else {
            return (false, "Target agent not found.")
        }
        guard asker.collaborateWithAgents else {
            return (false, "\(asker.name) has agent-to-agent collaboration turned off.")
        }
        guard target.collaborateWithAgents else {
            return (false, "\(target.name) does not accept agent-to-agent consults.")
        }
        guard asker.allowedCollaborators.contains(targetAgentID) else {
            return (false, "\(target.name) is not in \(asker.name)'s allowed collaborators list.")
        }
        if asker.isFamiliarBot == true || target.isFamiliarBot == true {
            guard asker.isFamiliarBot == true, target.isFamiliarBot == true,
                  target.allowedCollaborators.contains(askerAgentID) else {
                return (false, "Both bots must explicitly allow each other.")
            }
        }
        return (true, nil)
    }

    /// Synchronizes Space ownership (`ownerAgentID`) with `HomeSpaces`.
    func syncSpaceOwnership(for agent: SpecialistAgent, spacesStore: HomeSpaces = .shared) {
        guard agent.isFamiliarBot != true else { return }
        let owned = Set(agent.ownedSpaceIDs)
        spacesStore.syncOwner(agentID: agent.id, spaceIDs: owned)
    }

    /// Synchronizes Task ownership (`ownerAgentID`) with `CantripHomeStore`.
    func syncTaskOwnership(for agent: SpecialistAgent, homeStore: CantripHomeStore = .shared) {
        guard agent.isFamiliarBot != true else { return }
        let owned = Set(agent.ownedTaskIDs)
        homeStore.syncOwner(agentID: agent.id, taskIDs: owned)
    }

    private func normalizedServers(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in list {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = DuplexVoiceToolPolicy.normalizeServerName(trimmed)
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private func uniqueUUIDs(_ ids: [UUID]) -> [UUID] {
        var seen = Set<UUID>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - AI-Assisted Agent Creator & Rule Polisher

struct AgentDraftPayload: Codable, Equatable, Sendable {
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    var expertise: String
    var sharedRuleLinks: [AgentRuleLink]
    var customRules: [AgentCustomRule]
    var allowedMCPServers: [String]
    var ownedSpaceIDs: [UUID]
    var ownedTaskIDs: [UUID]
    var collaborateWithAgents: Bool
    var allowedCollaborators: [UUID]
    var showInCantrip: Bool
    var canAccessCodingProjects: Bool
    var modelTier: String
    var privacyMode: String
    var notificationTarget: AgentNotificationTarget
}

struct AgentDraftResponsePayload: Codable, Equatable, Sendable {
    var draft: AgentDraftPayload
    var assistantMessage: String
    var badges: [String]
    var usedBackend: String
}

struct RulePolishResponsePayload: Codable, Equatable, Sendable {
    var instruction: String
    var title: String
    var kind: AgentRuleKind
    var category: String
    var guardrailSpec: AgentGuardrailSpec?
    var summary: String
    var usedBackend: String
}

/// Runs AI-assisted Agent drafting (`/api/v1/agents/draft`) and Rule polishing (`/api/v1/rules/polish`)
/// using Cantrip's existing host LLM backends (`OneShotCompletion`), with a deterministic local
/// fallback when no backend CLI is available.
enum AgentDraftEngine {
    struct Turn: Codable, Equatable, Sendable {
        var role: String
        var text: String
    }

    /// Injectable runner for tests; nil uses live `OneShotCompletion`.
    nonisolated(unsafe) static var runnerOverride: OneShotRunning? = nil

    @MainActor
    static func preferredTargets(settings: AppSettings = .shared) -> [OneShotTarget] {
        let primary = settings.backend
        let candidates: [BackendKind] = [primary, .copilot, .claudeCode, .antigravity, .localModel]
        var seen = Set<BackendKind>()
        var targets: [OneShotTarget] = []
        for kind in candidates where seen.insert(kind).inserted && OneShotCompletion.unsupportedReason(kind) == nil {
            switch kind {
            case .copilot:
                targets.append(OneShotTarget(backend: .copilot, model: settings.copilotModel, effort: "low"))
            case .claudeCode:
                targets.append(OneShotTarget(backend: .claudeCode, model: settings.claudeModel, effort: "low"))
            case .antigravity:
                targets.append(OneShotTarget(backend: .antigravity, model: settings.agyModel, effort: ""))
            case .localModel:
                if !settings.localBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    targets.append(OneShotTarget(backend: .localModel, model: settings.localModel, effort: ""))
                }
            default:
                break
            }
        }
        return targets
    }

    private static func runOneShot(
        _ prompt: OneShotPrompt,
        targets: [OneShotTarget],
        configuration: OneShotConfiguration
    ) async -> (text: String, backend: String)? {
        let runner: OneShotRunning = runnerOverride ?? OneShotCompletion(configuration: configuration)
        for target in targets {
            do {
                let result = try await runner.run(prompt, on: target, timeout: 45)
                let trimmed = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return (trimmed, target.backend.rawValue)
                }
            } catch {
                Log.write("agent-draft: \(target.backend.rawValue) one-shot failed: \(error.localizedDescription)")
                continue
            }
        }
        return nil
    }

    /// Strips optional markdown ```json fences and extracts the outermost JSON object.
    static func extractJSONObject(from text: String) -> Data? {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            let lines = cleaned.split(separator: "\n", omittingEmptySubsequences: false)
            if lines.count >= 2 {
                let inner = lines.dropFirst().prefix { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }
                cleaned = inner.joined(separator: "\n")
            }
        }
        guard let start = cleaned.firstIndex(of: "{"),
              let end = cleaned.lastIndex(of: "}") else { return nil }
        return Data(String(cleaned[start...end]).utf8)
    }

    @MainActor
    static func draftAgent(
        prompt userPrompt: String,
        currentDraft: AgentDraftPayload?,
        history: [Turn],
        availableRules: [SharedRule],
        availableAgents: [SpecialistAgent],
        availableSpaces: [HomeSpaceSummary],
        availableMCPServers: [String],
        settings: AppSettings = .shared
    ) async -> AgentDraftResponsePayload {
        let targets = preferredTargets(settings: settings)
        let config = OneShotConfiguration.current(settings)

        let rulesCatalog = availableRules.prefix(40).map { rule in
            "{\"id\":\"\(rule.id.uuidString)\",\"kind\":\"\(rule.kind.rawValue)\",\"category\":\"\(rule.category)\",\"autoAttach\":\(rule.autoAttachToNewAgents),\"instruction\":\(jsonString(rule.instruction))}"
        }.joined(separator: ",\n")
        let agentsCatalog = availableAgents.prefix(25).map { agent in
            "{\"id\":\"\(agent.id.uuidString)\",\"name\":\(jsonString(agent.name)),\"subtitle\":\(jsonString(agent.subtitle))}"
        }.joined(separator: ",\n")
        let spacesCatalog = availableSpaces.prefix(25).map { space in
            "{\"id\":\"\(space.id)\",\"name\":\(jsonString(space.name))}"
        }.joined(separator: ",\n")

        let currentDraftJSON: String
        if let currentDraft,
           let data = try? JSONEncoder().encode(currentDraft),
           let text = String(data: data, encoding: .utf8) {
            currentDraftJSON = text
        } else {
            currentDraftJSON = "null"
        }

        let system = """
        You design Specialist Agents for Cantrip & Familiar. Reply with ONLY one valid JSON object matching this exact schema (no markdown, no prose outside JSON):
        {
          "name": "Short agent name (<= 40 chars)",
          "subtitle": "Concise specialty summary (<= 80 chars)",
          "icon": "SF Symbol name (airplane, creditcard, briefcase, heart.fill, house, sparkles, cart, calendar, map)",
          "accent": "#RRGGBB hex color",
          "expertise": "2-3 sentence expertise and Main Feed routing description",
          "sharedRuleIDs": ["UUID strings from availableRules that fit; always include autoAttach rules on initial draft"],
          "customRules": [
            {
              "instruction": "Actionable standalone rule text",
              "kind": "guidance" or "guardrail",
              "category": "safety|privacy|style|travel|finance|career|health|general",
              "preset": null or "approvalBeforeSpending|approvalBeforeBooking|approvalBeforeMessaging|readOnlyMCP|noShell|noFileWrites|noExternalNetwork"
            }
          ],
          "allowedMCPServers": ["server names from availableMCPServers"],
          "ownedSpaceIDs": ["UUID strings from availableSpaces"],
          "allowedCollaborators": ["UUID strings from availableAgents"],
          "modelTier": "standard|fast|deep|local",
          "privacyMode": "cloudAllowed|localOnly",
          "assistantMessage": "1-2 concise sentences summarizing what was drafted or updated"
        }
        Rules:
        - Keep canAccessCodingProjects false (personal agent firewall).
        - Use kind="guardrail" for hard enforcement gates (approval before spending/booking/messaging, read-only MCP, no shell) and kind="guidance" for preferences/style/routing.
        - If currentDraft is provided, preserve user edits and apply only the requested refinements.
        """

        let userBody = """
        User request: \(userPrompt)

        currentDraft: \(currentDraftJSON)

        availableRules: [\(rulesCatalog)]
        availableAgents: [\(agentsCatalog)]
        availableSpaces: [\(spacesCatalog)]
        availableMCPServers: \(availableMCPServers.joined(separator: ", "))
        """

        var turns = history.suffix(6).map { OneShotPrompt.Turn(role: $0.role, text: $0.text) }
        turns.append(OneShotPrompt.Turn(role: "user", text: userBody))
        let oneShot = OneShotPrompt(system: system, turns: turns, maxTokens: 1_800)

        if let response = await runOneShot(oneShot, targets: targets, configuration: config),
           let parsed = parseDraftJSON(
            response.text,
            currentDraft: currentDraft,
            availableRules: availableRules,
            availableAgents: availableAgents,
            availableSpaces: availableSpaces,
            availableMCPServers: availableMCPServers,
            backendName: response.backend
           ) {
            return parsed
        }

        return deterministicDraft(
            prompt: userPrompt,
            currentDraft: currentDraft,
            availableRules: availableRules,
            availableAgents: availableAgents,
            availableSpaces: availableSpaces,
            availableMCPServers: availableMCPServers
        )
    }

    @MainActor
    static func polishRule(
        instruction: String,
        kind: AgentRuleKind?,
        category: String?,
        settings: AppSettings = .shared
    ) async -> RulePolishResponsePayload {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = preferredTargets(settings: settings)
        let config = OneShotConfiguration.current(settings)

        let system = """
        Tighten and clarify one agent rule for Cantrip's Shared Rule Library. Reply with ONLY one JSON object:
        {
          "instruction": "Clear, concise, unambiguous rule instruction (1-2 sentences, <= 240 chars)",
          "title": "Short headline (<= 72 chars)",
          "kind": "guidance" or "guardrail",
          "category": "safety|privacy|style|travel|finance|career|health|general",
          "preset": null or "approvalBeforeSpending|approvalBeforeBooking|approvalBeforeMessaging|readOnlyMCP|noShell|noFileWrites|noExternalNetwork",
          "summary": "Brief note on how the rule was tightened"
        }
        Use kind="guardrail" whenever the rule enforces an approval gate, read-only tool constraint, or blocked capability.
        """
        let userBody = "Original rule: \(trimmed)\nCurrent kind: \(kind?.rawValue ?? "auto")\nCurrent category: \(category ?? "auto")"
        let prompt = OneShotPrompt(system: system, turns: [.init(role: "user", text: userBody)], maxTokens: 500)

        if let response = await runOneShot(prompt, targets: targets, configuration: config),
           let data = extractJSONObject(from: response.text),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let polished = (obj["instruction"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !polished.isEmpty {
            let resolvedKind = (obj["kind"] as? String).flatMap(AgentRuleKind.init(rawValue:)) ?? kind ?? .guidance
            let resolvedCategory = AgentRuleCategory.normalized((obj["category"] as? String) ?? category)
            let preset = (obj["preset"] as? String).flatMap(AgentGuardrailSpec.Preset.init(rawValue:))
            let spec: AgentGuardrailSpec? = resolvedKind == .guardrail
                ? (preset.map { AgentGuardrailSpec(preset: $0) } ?? AgentGuardrailSpec.inferredSpecs(from: polished).first)
                : nil
            let title = SharedRule.resolvedTitle(obj["title"] as? String, instruction: polished)
            let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Tightened rule wording for clarity."
            return RulePolishResponsePayload(
                instruction: polished,
                title: title,
                kind: resolvedKind,
                category: resolvedCategory,
                guardrailSpec: spec,
                summary: summary,
                usedBackend: response.backend
            )
        }

        return deterministicPolish(instruction: trimmed, kind: kind, category: category)
    }

    // MARK: - Parsing & Deterministic Fallback

    private struct RawDraftJSON: Decodable {
        struct RawCustomRule: Decodable {
            var instruction: String
            var kind: String?
            var category: String?
            var preset: String?
        }

        var name: String?
        var subtitle: String?
        var icon: String?
        var accent: String?
        var expertise: String?
        var sharedRuleIDs: [String]?
        var customRules: [RawCustomRule]?
        var allowedMCPServers: [String]?
        var ownedSpaceIDs: [String]?
        var allowedCollaborators: [String]?
        var modelTier: String?
        var privacyMode: String?
        var assistantMessage: String?
    }

    private static func parseDraftJSON(
        _ rawText: String,
        currentDraft: AgentDraftPayload?,
        availableRules: [SharedRule],
        availableAgents: [SpecialistAgent],
        availableSpaces: [HomeSpaceSummary],
        availableMCPServers: [String],
        backendName: String
    ) -> AgentDraftResponsePayload? {
        guard let data = extractJSONObject(from: rawText),
              let raw = try? JSONDecoder().decode(RawDraftJSON.self, from: data) else {
            return nil
        }
        let validRuleIDs = Set(availableRules.map(\.id))
        let validAgentIDs = Set(availableAgents.map(\.id))
        let validSpaceIDs = Set(availableSpaces.compactMap { UUID(uuidString: $0.id) })
        let validServers = Set(availableMCPServers.map { DuplexVoiceToolPolicy.normalizeServerName($0) })

        var links: [AgentRuleLink] = currentDraft?.sharedRuleLinks ?? []
        if let rawIDs = raw.sharedRuleIDs {
            var seen = Set<UUID>()
            links = rawIDs.compactMap { UUID(uuidString: $0) }
                .filter { validRuleIDs.contains($0) && seen.insert($0).inserted }
                .map { id in
                    let existingPaused = currentDraft?.sharedRuleLinks.first(where: { $0.ruleID == id })?.paused ?? false
                    return AgentRuleLink(ruleID: id, paused: existingPaused)
                }
        }
        if currentDraft == nil {
            let linked = Set(links.map(\.ruleID))
            for autoRule in availableRules where autoRule.autoAttachToNewAgents && !linked.contains(autoRule.id) {
                links.insert(AgentRuleLink(ruleID: autoRule.id, paused: false), at: 0)
            }
        }

        var customRules = currentDraft?.customRules ?? []
        if let rawRules = raw.customRules, !rawRules.isEmpty {
            customRules = rawRules.compactMap { item in
                let text = item.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let kind = item.kind.flatMap(AgentRuleKind.init(rawValue:)) ?? .guidance
                let preset = item.preset.flatMap(AgentGuardrailSpec.Preset.init(rawValue:))
                let spec: AgentGuardrailSpec? = kind == .guardrail
                    ? (preset.map { AgentGuardrailSpec(preset: $0) } ?? AgentGuardrailSpec.inferredSpecs(from: text).first)
                    : nil
                return AgentCustomRule(
                    instruction: text,
                    kind: kind,
                    category: AgentRuleCategory.normalized(item.category),
                    enabled: true,
                    guardrailSpec: spec,
                    origin: "ai"
                )
            }
        }

        let servers = (raw.allowedMCPServers ?? currentDraft?.allowedMCPServers ?? [])
            .filter { validServers.isEmpty || validServers.contains(DuplexVoiceToolPolicy.normalizeServerName($0)) }
        let spaces = (raw.ownedSpaceIDs?.compactMap(UUID.init(uuidString:)) ?? currentDraft?.ownedSpaceIDs ?? [])
            .filter { validSpaceIDs.contains($0) }
        let collaborators = (raw.allowedCollaborators?.compactMap(UUID.init(uuidString:)) ?? currentDraft?.allowedCollaborators ?? [])
            .filter { validAgentIDs.contains($0) }

        let draft = AgentDraftPayload(
            name: (raw.name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? currentDraft?.name ?? "Specialist Agent",
            subtitle: raw.subtitle ?? currentDraft?.subtitle ?? "Focused personal specialist",
            icon: raw.icon ?? currentDraft?.icon ?? "sparkles",
            accent: SpecialistAgent.validatedAccent(raw.accent) ?? currentDraft?.accent ?? "#4C9DFF",
            expertise: raw.expertise ?? currentDraft?.expertise ?? "",
            sharedRuleLinks: links,
            customRules: customRules,
            allowedMCPServers: servers,
            ownedSpaceIDs: spaces,
            ownedTaskIDs: currentDraft?.ownedTaskIDs ?? [],
            collaborateWithAgents: currentDraft?.collaborateWithAgents ?? true,
            allowedCollaborators: collaborators,
            showInCantrip: currentDraft?.showInCantrip ?? true,
            canAccessCodingProjects: currentDraft?.canAccessCodingProjects ?? false,
            modelTier: raw.modelTier ?? currentDraft?.modelTier ?? "standard",
            privacyMode: raw.privacyMode == "localOnly" ? "localOnly" : (currentDraft?.privacyMode ?? "cloudAllowed"),
            notificationTarget: currentDraft?.notificationTarget ?? .familiar
        )

        var badges: [String] = []
        if !draft.customRules.isEmpty { badges.append("+\(draft.customRules.count) custom rule\(draft.customRules.count == 1 ? "" : "s")") }
        if !draft.sharedRuleLinks.isEmpty { badges.append("+\(draft.sharedRuleLinks.count) library rule\(draft.sharedRuleLinks.count == 1 ? "" : "s")") }
        if !draft.allowedCollaborators.isEmpty { badges.append("\(draft.allowedCollaborators.count) agent link\(draft.allowedCollaborators.count == 1 ? "" : "s")") }

        let message = raw.assistantMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "Drafted \(draft.name) with \(draft.sharedRuleLinks.count + draft.customRules.count) rules. Toggle, edit, or delete any rule on the right."

        return AgentDraftResponsePayload(
            draft: draft,
            assistantMessage: message,
            badges: badges,
            usedBackend: backendName
        )
    }

    static func deterministicDraft(
        prompt: String,
        currentDraft: AgentDraftPayload?,
        availableRules: [SharedRule],
        availableAgents: [SpecialistAgent],
        availableSpaces: [HomeSpaceSummary],
        availableMCPServers: [String]
    ) -> AgentDraftResponsePayload {
        let lower = prompt.lowercased()

        // If refining an existing draft, append or refine rules while preserving profile.
        if var draft = currentDraft {
            let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            let inferredSpecs = AgentGuardrailSpec.inferredSpecs(from: trimmed)
            let kind: AgentRuleKind = inferredSpecs.isEmpty ? .guidance : .guardrail
            let category = inferCategory(from: lower)
            let cleanedRule = trimmed
                .replacingOccurrences(of: #"(?i)^(also\s+)?(add\s+a\s+rule\s+to\s+|please\s+|make\s+sure\s+to\s+)"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let sentence = cleanedRule.prefix(1).uppercased() + cleanedRule.dropFirst()
            let newRule = AgentCustomRule(
                instruction: sentence.isEmpty ? trimmed : sentence,
                kind: kind,
                category: category,
                enabled: true,
                guardrailSpec: inferredSpecs.first,
                origin: "ai"
            )
            draft.customRules.append(newRule)
            let ruleNumber = draft.sharedRuleLinks.count + draft.customRules.count
            return AgentDraftResponsePayload(
                draft: draft,
                assistantMessage: "Added the new rule and enabled it in your draft. Want to save it to your Shared Rule Library too?",
                badges: ["Added Rule #\(ruleNumber)"],
                usedBackend: "deterministic"
            )
        }

        // Fresh draft: choose icon, accent, name, scopes, collaborators, and auto-attached rules.
        let (name, subtitle, icon, accent, defaultCategory): (String, String, String, String, String)
        if lower.contains("travel") || lower.contains("flight") || lower.contains("trip") {
            (name, subtitle, icon, accent, defaultCategory) = ("Travel Planner", "Flights, award points, itineraries & packing", "airplane", "#4C9DFF", "travel")
        } else if lower.contains("finance") || lower.contains("budget") || lower.contains("bill") || lower.contains("spend") {
            (name, subtitle, icon, accent, defaultCategory) = ("Finance Coach", "Budgets, recurring bills & spending analysis", "creditcard", "#26C281", "finance")
        } else if lower.contains("apartment") || lower.contains("housing") || lower.contains("rent") || lower.contains("home search") {
            (name, subtitle, icon, accent, defaultCategory) = ("Apartment Scout", "Listings, rent cap filtering & tour scheduling", "house", "#5B7CFA", "general")
        } else if lower.contains("career") || lower.contains("interview") || lower.contains("prep") || lower.contains("job") {
            (name, subtitle, icon, accent, defaultCategory) = ("Career Coach", "Interview prep, scheduling & role research", "target", "#8B7CFF", "career")
        } else if lower.contains("health") || lower.contains("sleep") || lower.contains("workout") || lower.contains("fitness") {
            (name, subtitle, icon, accent, defaultCategory) = ("Health & Recovery", "Sleep insights, workouts & daily habits", "heart.fill", "#E05A8D", "health")
        } else {
            (name, subtitle, icon, accent, defaultCategory) = ("Personal Specialist", "Focused personal domain assistant", "sparkles", "#4C9DFF", "general")
        }

        let autoLinks = availableRules
            .filter { $0.autoAttachToNewAgents || ($0.enabled && $0.category == defaultCategory) }
            .map { AgentRuleLink(ruleID: $0.id, paused: false) }

        let matchedCollaborators = availableAgents.filter { candidate in
            let tokens = candidate.name.lowercased().split(separator: " ")
            return tokens.contains { $0.count >= 4 && lower.contains($0) }
        }.map(\.id)

        let matchedSpaces = availableSpaces.compactMap { space -> UUID? in
            let tokens = space.name.lowercased().split(separator: " ")
            guard tokens.contains(where: { $0.count >= 4 && lower.contains($0) }) else { return nil }
            return UUID(uuidString: space.id)
        }

        var customRules: [AgentCustomRule] = [
            AgentCustomRule(
                instruction: "Stay strictly within \(name)'s scope and keep responses concise with clear next actions.",
                kind: .guidance,
                category: defaultCategory,
                enabled: true,
                origin: "ai"
            ),
        ]
        let inferredSpecs = AgentGuardrailSpec.inferredSpecs(from: prompt)
        if let firstSpec = inferredSpecs.first {
            customRules.insert(AgentCustomRule(
                instruction: "Enforce \(firstSpec.preset.rawValue) guardrail before external side effects.",
                kind: .guardrail,
                category: "safety",
                enabled: true,
                guardrailSpec: firstSpec,
                origin: "ai"
            ), at: 0)
        }
        if !matchedCollaborators.isEmpty,
           let firstCollab = availableAgents.first(where: { $0.id == matchedCollaborators[0] }) {
            customRules.append(AgentCustomRule(
                instruction: "Consult @\(firstCollab.name) read-only before recommending plans that cross into their domain.",
                kind: .guidance,
                category: "general",
                enabled: true,
                origin: "inter-agent"
            ))
        }

        let matchedServers = availableMCPServers.filter { server in
            let s = DuplexVoiceToolPolicy.normalizeServerName(server)
            if defaultCategory == "travel" { return ["personal", "seats_aero", "kiwi"].contains(s) }
            if defaultCategory == "finance" { return ["homelab", "personal"].contains(s) }
            return ["personal"].contains(s)
        }

        let draft = AgentDraftPayload(
            name: name,
            subtitle: subtitle,
            icon: icon,
            accent: accent,
            expertise: "Owns \(subtitle.lowercased()). Main Feed delegates matching requests here automatically.",
            sharedRuleLinks: autoLinks,
            customRules: customRules,
            allowedMCPServers: matchedServers,
            ownedSpaceIDs: matchedSpaces,
            ownedTaskIDs: [],
            collaborateWithAgents: true,
            allowedCollaborators: matchedCollaborators,
            showInCantrip: true,
            canAccessCodingProjects: false,
            modelTier: "standard",
            privacyMode: defaultCategory == "finance" ? "localOnly" : "cloudAllowed",
            notificationTarget: .familiar
        )

        var badges: [String] = []
        if !customRules.isEmpty { badges.append("+\(customRules.count) custom rule\(customRules.count == 1 ? "" : "s")") }
        if !autoLinks.isEmpty { badges.append("+\(autoLinks.count) library rule\(autoLinks.count == 1 ? "" : "s")") }
        if !matchedCollaborators.isEmpty { badges.append("\(matchedCollaborators.count) agent link\(matchedCollaborators.count == 1 ? "" : "s")") }

        return AgentDraftResponsePayload(
            draft: draft,
            assistantMessage: "Drafted \(draft.name) with \(autoLinks.count + customRules.count) rules (\(autoLinks.count) from your Shared Library + \(customRules.count) custom). Toggle, edit, or delete any rule on the right.",
            badges: badges,
            usedBackend: "deterministic"
        )
    }

    static func deterministicPolish(
        instruction: String,
        kind: AgentRuleKind?,
        category: String?
    ) -> RulePolishResponsePayload {
        var text = instruction
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            text = text.prefix(1).uppercased() + text.dropFirst()
            if !text.hasSuffix(".") && !text.hasSuffix("!") && !text.hasSuffix("?") {
                text += "."
            }
        }
        let specs = AgentGuardrailSpec.inferredSpecs(from: text)
        let resolvedKind = kind ?? (specs.isEmpty ? .guidance : .guardrail)
        let resolvedCategory = category.map { AgentRuleCategory.normalized($0) } ?? inferCategory(from: text.lowercased())
        return RulePolishResponsePayload(
            instruction: text,
            title: SharedRule.resolvedTitle(nil, instruction: text),
            kind: resolvedKind,
            category: resolvedCategory,
            guardrailSpec: resolvedKind == .guardrail ? specs.first : nil,
            summary: resolvedKind == .guardrail
                ? "Tightened wording and mapped to a host-enforced guardrail."
                : "Tightened wording for clear, consistent agent guidance.",
            usedBackend: "deterministic"
        )
    }

    private static func inferCategory(from lower: String) -> String {
        if lower.contains("approval") || lower.contains("confirm") || lower.contains("delete") || lower.contains("shell") { return "safety" }
        if lower.contains("private") || lower.contains("secret") || lower.contains("token") || lower.contains("account number") { return "privacy" }
        if lower.contains("flight") || lower.contains("trip") || lower.contains("hotel") || lower.contains("travel") { return "travel" }
        if lower.contains("budget") || lower.contains("bill") || lower.contains("spend") || lower.contains("firefly") || lower.contains("rent") { return "finance" }
        if lower.contains("interview") || lower.contains("career") || lower.contains("resume") { return "career" }
        if lower.contains("sleep") || lower.contains("workout") || lower.contains("health") { return "health" }
        if lower.contains("concise") || lower.contains("bullet") || lower.contains("table") || lower.contains("tone") { return "style" }
        return "general"
    }

    private static func jsonString(_ value: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let raw = String(data: data, encoding: .utf8),
              raw.count >= 2 else { return "\"\"" }
        return String(raw.dropFirst().dropLast())
    }
}
