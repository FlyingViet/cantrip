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

    static func overrideDefaultsKey(for role: MCPRole) -> String {
        "mcpRoleOverrides.\(role.rawValue)"
    }

    static func normalize(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Built-in default enablement before user overrides.
    static func defaultEnabled(serverName: String, for role: MCPRole) -> Bool {
        let key = normalize(serverName)
        switch role {
        case .homeChat:
            return !defaultHomeExcludedServers.contains(key)
        case .specialistAgents:
            return key != LSPBridge.serverName
        case .projectTabs:
            return true
        }
    }

    /// Effective enablement for a server entry in `MCPRegistry.Snapshot`.
    static func isEnabled(server: MCPServer, for role: MCPRole) -> Bool {
        if let explicit = server.roleOverrides[role.rawValue] {
            return explicit
        }
        return defaultEnabled(serverName: server.name, for: role)
    }

    /// Effective disabled roles for a server entry (for Remote API & Settings UI).
    static func disabledRoles(for server: MCPServer) -> [String] {
        MCPRole.allCases.filter { !isEnabled(server: server, for: $0) }.map(\.rawValue)
    }

    /// Effective enablement by server name, consulting the shared registry first, then `UserDefaults`
    /// fallback overrides (for setups not yet migrated to `MCPRegistry`), then built-in defaults.
    static func isEnabled(
        serverName: String,
        for role: MCPRole,
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Bool {
        let key = normalize(serverName)
        if let server = snapshot?.servers.first(where: { normalize($0.name) == key }) {
            return isEnabled(server: server, for: role)
        }
        if let overrides = defaults.dictionary(forKey: overrideDefaultsKey(for: role)) as? [String: Bool],
           let explicit = overrides[key] ?? overrides[serverName] {
            return explicit
        }
        return defaultEnabled(serverName: serverName, for: role)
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

    /// Exact server names excluded for `role` across both configured Copilot MCP servers and the
    /// Cantrip shared registry. Never excludes `cantrip_code` unless explicitly disabled.
    static func excludedServers(
        for role: MCPRole,
        configured: [String] = CantripHomeTaskTools.configuredServers(),
        snapshot: MCPRegistry.Snapshot? = MCPRegistry.load(),
        defaults: UserDefaults = .standard
    ) -> Set<String> {
        let candidates = Set(configured).union((snapshot?.servers ?? []).map(\.name))
        var excluded = Set<String>()
        for name in candidates {
            if !isEnabled(serverName: name, for: role, snapshot: snapshot, defaults: defaults) {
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
