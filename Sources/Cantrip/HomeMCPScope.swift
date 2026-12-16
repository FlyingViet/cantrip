import Foundation

/// Session role for MCP server scoping: attended Home/Familiar chat vs Specialist Agents vs Project Tabs.
enum MCPRole: String, Codable, CaseIterable, Identifiable {
    case homeChat = "home"
    case specialistAgents = "agents"
    case projectTabs = "tabs"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .homeChat: return "Home"
        case .specialistAgents: return "Agents"
        case .projectTabs: return "Project Tabs"
        }
    }

    static func parse(_ raw: String) -> MCPRole? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "home", "home-chat", "homechat", "familiar":
            return .homeChat
        case "agent", "agents", "specialist", "specialists", "specialist-agents":
            return .specialistAgents
        case "tab", "tabs", "project", "projects", "project-tabs", "projecttabs":
            return .projectTabs
        default:
            return nil
        }
    }
}

/// Configurable per-role MCP server allowlist/denylist.
///
/// Heavy coding, reverse-engineering, and workflow MCP servers (`rea`, `n8n`, `mobbin`, `sentry`,
/// `supabase`, `xcode`, `revenuecat`) are kept OFF attended Home/Familiar chat by default to avoid
/// injecting hundreds of deferred tool definitions into every Home turn, while remaining ON for
/// Specialist Agents (which further scope via `allowedMCPServers`) and Project Tabs.
///
/// Home Spaces and Views invoke their declared read-only MCP tools directly on the host with
/// backend `"Cantrip views"`, so role scoping for attended chat never breaks Space/View data sources.
enum HomeMCPScope {
    /// Per-role loading mode for an MCP server.
    enum Access: String, Codable, Equatable, Sendable {
        /// Loaded directly into the session's MCP tool catalog on every turn.
        case direct
        /// Kept out of the session's default direct every-turn tool catalog and invoked
        /// seamlessly on demand through the lightweight `cantrip_home_mcp` proxy.
        case onDemand
        /// Disabled for this role (neither loaded directly nor reachable via on-demand proxy).
        case disabled
    }

    /// Heavy coding/RE/workflow MCP servers excluded from attended Home chat by default unless the
    /// user explicitly turns them on for Home in Settings.
    static let defaultHomeExcludedServers: Set<String> = [
        "rea",
        "n8n",
        "mobbin",
        "sentry",
        "supabase",
        "xcode",
        "xcodebuild",
        "revenuecat",
        "cantrip-lsp",
    ]

    /// Heavy infrequent MCP servers kept out of Home's default direct every-turn schema payload
    /// and served seamlessly on demand via `cantrip_home_mcp` (unless explicitly overridden in
    /// Settings). Specialist Agents, Project Tabs, and Home Views/Spaces keep direct access.
    static let defaultHomeOnDemandServers: Set<String> = [
        "notion",
        "agent_chrome",
        "bitwarden",
        "forms",
    ]

    static func overrideDefaultsKey(for role: MCPRole) -> String {
        "mcpRoleOverrides.\(role.rawValue)"
    }

    static func normalize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Built-in default access mode before user overrides.
    static func defaultAccess(serverName: String, for role: MCPRole) -> Access {
        let key = normalize(serverName)
        switch role {
        case .homeChat:
            if key == HomeLazyMCP.serverName {
                return HomeLazyMCP.isEnabled ? .direct : .disabled
            }
            if defaultHomeExcludedServers.contains(key) { return .disabled }
            if HomeLazyMCP.isEnabled && defaultHomeOnDemandServers.contains(key) { return .onDemand }
            return .direct
        case .specialistAgents:
            if key == LSPBridge.serverName || key == HomeLazyMCP.serverName { return .disabled }
            return .direct
        case .projectTabs:
            if key == HomeLazyMCP.serverName { return .disabled }
            return .direct
        }
    }

    /// Built-in default enablement before user overrides (true for both `.direct` and `.onDemand`).
    static func defaultEnabled(serverName: String, for role: MCPRole) -> Bool {
        defaultAccess(serverName: serverName, for: role) != .disabled
    }

    /// Effective access mode for a server entry in `MCPRegistry.Snapshot`.
    static func access(server: MCPServer, for role: MCPRole) -> Access {
        if let explicit = server.roleOverrides[role.rawValue] {
            return explicit ? .direct : .disabled
        }
        return defaultAccess(serverName: server.name, for: role)
    }

    /// Effective enablement for a server entry in `MCPRegistry.Snapshot` (true for `.direct` and `.onDemand`).
    static func isEnabled(server: MCPServer, for role: MCPRole) -> Bool {
        access(server: server, for: role) != .disabled
    }

    /// Effective disabled roles for a server entry (for Remote API & Settings UI).
    static func disabledRoles(for server: MCPServer) -> [String] {
        MCPRole.allCases.filter { !isEnabled(server: server, for: $0) }.map(\.rawValue)
    }

    /// Effective access mode by server name, consulting the shared registry first, then `UserDefaults`
    /// fallback overrides (for setups not yet migrated to `MCPRegistry`), then built-in defaults.
    static func access(
        serverName: String,
        for role: MCPRole,
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Access {
        let key = normalize(serverName)
        if let server = snapshot?.servers.first(where: { normalize($0.name) == key }) {
            return access(server: server, for: role)
        }
        if let overrides = defaults.dictionary(forKey: overrideDefaultsKey(for: role)) as? [String: Bool],
           let explicit = overrides[key] ?? overrides[serverName] {
            return explicit ? .direct : .disabled
        }
        return defaultAccess(serverName: serverName, for: role)
    }

    /// Effective enablement by server name (true for both `.direct` and `.onDemand`).
    static func isEnabled(
        serverName: String,
        for role: MCPRole,
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Bool {
        access(serverName: serverName, for: role, snapshot: snapshot, defaults: defaults) != .disabled
    }

    /// Stores a fallback role override in `UserDefaults` (used when `MCPRegistry` does not manage the server).
    static func setFallbackOverride(
        serverName: String,
        role: MCPRole,
        enabled: Bool,
        defaults: UserDefaults = .standard
    ) {
        let defaultsKey = overrideDefaultsKey(for: role)
        var overrides = defaults.dictionary(forKey: defaultsKey) as? [String: Bool] ?? [:]
        overrides[normalize(serverName)] = enabled
        defaults.set(overrides, forKey: defaultsKey)
    }

    /// Exact server names deferred on demand for `role` (reachable via `cantrip_home_mcp` instead of
    /// loading their full tool schemas on every turn). Always empty outside `.homeChat`.
    static func onDemandServers(
        for role: MCPRole,
        configured: [String] = CantripHomeTaskTools.configuredServers(),
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        guard role == .homeChat, HomeLazyMCP.isEnabled else { return [] }
        let candidates = Set(configured).union((snapshot?.servers ?? []).filter { $0.connector == nil }.map(\.name))
        var deferred = Set<String>()
        for name in candidates {
            if let server = snapshot?.servers.first(where: { normalize($0.name) == normalize(name) }),
               !server.enabled {
                continue
            }
            if access(serverName: name, for: role, snapshot: snapshot, defaults: defaults) == .onDemand {
                deferred.insert(name)
            }
        }
        return deferred
    }

    /// Exact server names excluded from direct every-turn loading for `role` across both configured
    /// Copilot MCP servers and the Cantrip shared registry (includes both `.disabled` and `.onDemand`
    /// servers). Never excludes `cantrip_code` unless explicitly disabled.
    static func excludedServers(
        for role: MCPRole,
        configured: [String] = CantripHomeTaskTools.configuredServers(),
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        let candidates = Set(configured).union((snapshot?.servers ?? []).filter { $0.connector == nil }.map(\.name))
        var excluded = Set<String>()
        for name in candidates {
            if access(serverName: name, for: role, snapshot: snapshot, defaults: defaults) != .direct {
                excluded.insert(name)
            }
        }
        return excluded
    }

    /// Resolves the MCP role for a live session/tab ID.
    static func role(forTabID tabID: UUID, isSpecialistAgent: Bool = false) -> MCPRole {
        if tabID == ChatSession.cantripHomeID || tabID == ChatSession.familiarID {
            return .homeChat
        }
        if isSpecialistAgent || SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID) {
            return .specialistAgents
        }
        return .projectTabs
    }
}
