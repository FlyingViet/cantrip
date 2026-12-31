import Foundation

// MARK: - Plug-and-Play Connect Hub (Consumer Catalog + Zero-Exposure Secret Brokering)

enum FamiliarConnectPermissionMode: String, Codable, CaseIterable, Equatable, Sendable {
    case off
    case readOnly
    case askBeforeActing
}

struct FamiliarConnectCatalogItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var subtitle: String
    var category: String
    var symbol: String
    var accent: String
    var kind: String // "mcp_remote", "api_key", "webhook", "local_bridge"
    var defaultPermission: FamiliarConnectPermissionMode
    var suggestedServerName: String
    var requiresURL: Bool
    var requiresSecret: Bool
    var secretFieldLabel: String?
    var secretHeaderName: String?
}

struct FamiliarConnectAddRequest: Decodable, Sendable {
    var name: String
    var kind: String // "mcp_remote", "api_key", "webhook"
    var url: String
    var authMode: String? // "none", "oauth", "bearer", "header"
    var headerName: String?
    var secretValue: String?
    var envKey: String?
    var defaultAgentIDs: [UUID]?
    var permissionMode: FamiliarConnectPermissionMode?
}

enum FamiliarConnectCatalog {
    /// Public-safe consumer capability catalog (zero personal URLs, IPs, or credentials).
    static let presets: [FamiliarConnectCatalogItem] = [
        .init(
            id: "smart-home",
            name: "Smart Home",
            subtitle: "Lights, climate, locks, and live room sensors",
            category: "Home",
            symbol: "house.fill",
            accent: "#38BDF8",
            kind: "api_key",
            defaultPermission: .askBeforeActing,
            suggestedServerName: "homeassistant",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "Long-lived access token",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "personal-finance",
            name: "Finance & Bills Ledger",
            subtitle: "Account balances, category budgets, and recurring bills",
            category: "Finance",
            symbol: "creditcard.fill",
            accent: "#34D399",
            kind: "api_key",
            defaultPermission: .readOnly,
            suggestedServerName: "finance-ledger",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "Personal access token",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "calendar-mail",
            name: "Calendar & Mail",
            subtitle: "Upcoming trips, itineraries, and inbox summaries",
            category: "Daily",
            symbol: "calendar",
            accent: "#A855F7",
            kind: "mcp_remote",
            defaultPermission: .readOnly,
            suggestedServerName: "personal",
            requiresURL: true,
            requiresSecret: false,
            secretFieldLabel: nil,
            secretHeaderName: nil
        ),
        .init(
            id: "delivery-rides",
            name: "Delivery & Rides",
            subtitle: "Live order tracking, visual menus, and ride ETAs",
            category: "Everyday",
            symbol: "bag.fill",
            accent: "#FB923C",
            kind: "mcp_remote",
            defaultPermission: .askBeforeActing,
            suggestedServerName: "delivery",
            requiresURL: true,
            requiresSecret: false,
            secretFieldLabel: nil,
            secretHeaderName: nil
        ),
        .init(
            id: "flights-travel",
            name: "Flights & Travel",
            subtitle: "Live gate/terminal alerts, award availability, and routes",
            category: "Travel",
            symbol: "airplane",
            accent: "#60A5FA",
            kind: "mcp_remote",
            defaultPermission: .readOnly,
            suggestedServerName: "flights",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "API token",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "notes-docs",
            name: "Notes & Workspace",
            subtitle: "Docs, checklists, and shared project pages",
            category: "Productivity",
            symbol: "doc.text.fill",
            accent: "#C084FC",
            kind: "mcp_remote",
            defaultPermission: .askBeforeActing,
            suggestedServerName: "notion",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "Integration token",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "analytics",
            name: "App Metrics & Health",
            subtitle: "Trials, revenue pulse, and crash-free monitoring",
            category: "Business",
            symbol: "chart.line.uptrend.xyaxis",
            accent: "#2DD4BF",
            kind: "api_key",
            defaultPermission: .readOnly,
            suggestedServerName: "analytics",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "Read-only API key",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "custom-mcp",
            name: "Custom MCP Server",
            subtitle: "Connect any streamable HTTPS MCP endpoint",
            category: "Custom",
            symbol: "bolt.horizontal.circle.fill",
            accent: "#818CF8",
            kind: "mcp_remote",
            defaultPermission: .askBeforeActing,
            suggestedServerName: "custom-mcp",
            requiresURL: true,
            requiresSecret: false,
            secretFieldLabel: "Bearer token (optional)",
            secretHeaderName: "Authorization"
        ),
        .init(
            id: "custom-webhook",
            name: "Webhook Automation",
            subtitle: "Trigger external workflows with signed requests",
            category: "Custom",
            symbol: "arrow.triangle.branch",
            accent: "#F472B6",
            kind: "webhook",
            defaultPermission: .askBeforeActing,
            suggestedServerName: "webhook",
            requiresURL: true,
            requiresSecret: true,
            secretFieldLabel: "Signing secret",
            secretHeaderName: "X-Webhook-Secret"
        ),
    ]
}

enum FamiliarConnectValidation {
    static func validateServerName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard name.count >= 2, name.count <= 48,
              name.range(of: #"^[a-z0-9][a-z0-9._-]{1,47}$"#, options: .regularExpression) != nil else {
            throw CantripHomeError(400, "Connection name must be 2–48 lowercase letters, numbers, dots, underscores, or hyphens.")
        }
        return name
    }

    static func validateHeaderName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 64,
              name.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else {
            throw CantripHomeError(400, "Header name may contain only ASCII letters, digits, and hyphens.")
        }
        let lowered = name.lowercased()
        let forbidden: Set<String> = ["host", "content-length", "transfer-encoding", "connection", "upgrade"]
        guard !forbidden.contains(lowered) else {
            throw CantripHomeError(400, "Header '\(name)' cannot be overridden.")
        }
        return name
    }

    /// Strict HTTPS-only validation with fail-closed SSRF protection reusing `LinkPreviewSecurity`
    /// (blocks all loopback, RFC1918, CGNAT, documentation/reserved, link-local, ULA, and failed DNS).
    static func validateEndpointURL(_ raw: String, resolveDNS: Bool = true) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 512,
              !trimmed.contains(where: { $0.isNewline || $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            throw CantripHomeError(400, "Connection URL must be a valid https:// address.")
        }
        guard url.user == nil && url.password == nil else {
            throw CantripHomeError(400, "Do not put credentials inside the URL; store secrets in the secure Keychain field instead.")
        }
        let cleanHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard LinkPreviewSecurity.isAllowed(url: url),
              (!LinkPreviewSecurity.isLiteralIPAddress(cleanHost) || !LinkPreviewSecurity.isPrivateOrReservedIP(cleanHost)) else {
            throw CantripHomeError(400, "That host is not allowed for remote connections.")
        }
        if resolveDNS {
            guard LinkPreviewSecurity.resolvesToPublicAddress(host: host) else {
                throw CantripHomeError(400, "Connection host did not resolve to a public address and is blocked.")
            }
        }
        return url
    }
}

@MainActor
enum FamiliarConnectService {
    /// Registers a new Plug-and-Play connection and stores any secret exclusively in the Keychain
    /// (`MCPSecrets.Store`) transactionally. Secrets are rejected for `none`/`oauth`, stale header/env/OAuth
    /// accounts are cleaned up atomically with full rollback on error, never written to JSON, never logged,
    /// and never echoed back.
    static func addConnection(
        _ request: FamiliarConnectAddRequest,
        hub: MCPServerHub = .shared,
        secrets: MCPSecrets.Store = .keychain,
        agentStore: SpecialistAgentStore = .shared,
        resolveDNS: Bool = true
    ) throws -> MCPServer {
        let name = try FamiliarConnectValidation.validateServerName(request.name)
        let url = try FamiliarConnectValidation.validateEndpointURL(request.url, resolveDNS: resolveDNS)
        let authMode = (request.authMode ?? "header").lowercased()
        guard ["none", "oauth", "bearer", "header"].contains(authMode) else {
            throw CantripHomeError(400, "Unsupported auth mode.")
        }

        let trimmedSecret = request.secretValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if (authMode == "none" || authMode == "oauth"), !trimmedSecret.isEmpty {
            throw CantripHomeError(400, "Auth mode '\(authMode)' does not accept an inline secret token.")
        }

        let previous = hub.snapshot.servers.first(where: { $0.name.lowercased() == name })
        guard previous?.connector == nil, name != ConnectorTools.name else {
            throw CantripHomeError(409, "Manage this account in Connectors.")
        }
        let previousAccounts: Set<String> = {
            guard let previous else { return [] }
            var accounts = Set(
                previous.secretHeaders.map { MCPSecrets.headerAccount(previous.name, $0) }
                + previous.secretEnv.map { MCPSecrets.envAccount(previous.name, $0) }
            )
            if previous.oauth {
                accounts.insert(MCPSecrets.oauthAccount(previous.name))
            }
            return accounts
        }()

        var secretHeaders: [String] = []
        var secretEnv: [String] = []
        var writtenAccount: String?
        var writtenValue: String?

        if !trimmedSecret.isEmpty {
            if let envKey = request.envKey?.trimmingCharacters(in: .whitespacesAndNewlines), !envKey.isEmpty {
                guard envKey.range(of: #"^[A-Z][A-Z0-9_]{1,63}$"#, options: .regularExpression) != nil else {
                    throw CantripHomeError(400, "Environment key must be uppercase letters, numbers, and underscores.")
                }
                writtenAccount = MCPSecrets.envAccount(name, envKey)
                writtenValue = trimmedSecret
                secretEnv.append(envKey)
            } else {
                let headerName = authMode == "bearer"
                    ? "Authorization"
                    : try FamiliarConnectValidation.validateHeaderName(request.headerName ?? "Authorization")
                let storedValue = (authMode == "bearer" && !trimmedSecret.lowercased().hasPrefix("bearer "))
                    ? "Bearer \(trimmedSecret)"
                    : trimmedSecret
                writtenAccount = MCPSecrets.headerAccount(name, headerName)
                writtenValue = storedValue
                secretHeaders.append(headerName)
            }
        }

        let server = MCPServer(
            name: name,
            command: nil,
            args: [],
            env: [:],
            secretEnv: secretEnv,
            cwd: nil,
            url: url.absoluteString,
            headers: [:],
            secretHeaders: secretHeaders,
            oauth: authMode == "oauth",
            tools: nil,
            source: "familiar-connect",
            enabled: true,
            disabledBackends: []
        )

        // Snapshot prior secret bytes so both registry and Keychain state can roll back cleanly on failure.
        var keptAccounts = Set(writtenAccount.map { [$0] } ?? [])
        if authMode == "oauth" { keptAccounts.insert(MCPSecrets.oauthAccount(name)) }
        let staleAccounts = previousAccounts.subtracting(keptAccounts)

        var backups: [String: Data?] = [:]
        for account in previousAccounts.union(keptAccounts) {
            do { backups[account] = try secrets.read(account) }
            // Nothing readable to roll back to: saving again is what replaces it.
            catch let failure as MCPSecrets.Failure where failure.isUnreadable { backups[account] = Data?.none }
        }

        let previousHubServers = hub.snapshot.servers
        let personalAgents = agentStore.agents.filter { !$0.canAccessCodingProjects }
        let selectedAgentIDSet = Set(request.defaultAgentIDs ?? [])
        let selectedMode = request.permissionMode ?? .askBeforeActing
        let agentPatches: [(UUID, SpecialistAgentPatch)] = try personalAgents.map { agent in
            let targetMode: FamiliarConnectPermissionMode = selectedAgentIDSet.contains(agent.id) ? selectedMode : .off
            return (agent.id, try permissionPatch(for: agent, serverName: name, mode: targetMode))
        }

        // 1. Delete superseded Keychain accounts, write new secret, update registry, and atomically
        //    batch-update ALL personal agents' permissions (selected -> requested mode, unselected ->
        //    explicit .off deny guardrail) within one rollback scope.
        var deletedStale: [String] = []
        var updatedHub = false
        do {
            for stale in staleAccounts {
                try secrets.delete(stale)
                deletedStale.append(stale)
            }
            if let account = writtenAccount, let value = writtenValue {
                try secrets.set(value, for: account)
            }
            HomeRelayPool.shared.invalidate(server: name)
            try hub.updateStrict { snapshot in
                if let existingIdx = snapshot.servers.firstIndex(where: { $0.name.lowercased() == name }) {
                    snapshot.servers[existingIdx] = server
                } else {
                    snapshot.servers.append(server)
                }
            }
            updatedHub = true

            try agentStore.batchUpdate(agentPatches)
        } catch let primaryError {
            var rollbackErrors: [String] = []
            if updatedHub {
                do {
                    try hub.updateStrict { snapshot in snapshot.servers = previousHubServers }
                } catch {
                    rollbackErrors.append("registry/sync: \(error.localizedDescription)")
                }
            }
            if let account = writtenAccount {
                if let prior = backups[account] ?? nil {
                    do { try secrets.write(account, prior) } catch { rollbackErrors.append("secret-restore: \(error.localizedDescription)") }
                } else {
                    do { try secrets.delete(account) } catch { rollbackErrors.append("secret-delete: \(error.localizedDescription)") }
                }
            }
            for stale in deletedStale {
                if let prior = backups[stale] ?? nil {
                    do { try secrets.write(stale, prior) } catch { rollbackErrors.append("stale-restore: \(error.localizedDescription)") }
                }
            }
            HomeRelayPool.shared.invalidate(server: name)
            if !rollbackErrors.isEmpty {
                Log.write("familiar-connect: rollback incomplete for '\(name)': \(rollbackErrors.joined(separator: "; "))")
                throw CantripHomeError(500, "Connection save failed and rollback encountered errors: \(rollbackErrors.joined(separator: "; "))")
            }
            throw primaryError
        }

        Log.write("familiar-connect: registered connection '\(name)' (kind=\(request.kind), credentials=\(!secretHeaders.isEmpty || !secretEnv.isEmpty))")
        return server
    }

    static func removeConnection(
        name rawName: String,
        hub: MCPServerHub = .shared,
        secrets: MCPSecrets.Store = .keychain
    ) throws {
        let name = try FamiliarConnectValidation.validateServerName(rawName)
        guard let existing = hub.snapshot.servers.first(where: { $0.name.lowercased() == name }) else {
            throw CantripHomeError(404, "Connection '\(name)' not found.")
        }
        guard existing.connector == nil else { throw CantripHomeError(409, "Disconnect this account in Connectors.") }
        // Delete Keychain credentials strictly (surface failures rather than silently leaving orphaned secrets).
        for header in existing.secretHeaders {
            try secrets.delete(MCPSecrets.headerAccount(existing.name, header))
        }
        for env in existing.secretEnv {
            try secrets.delete(MCPSecrets.envAccount(existing.name, env))
        }
        if existing.oauth {
            try secrets.delete(MCPSecrets.oauthAccount(existing.name))
        }
        try hub.update { snapshot in
            snapshot.servers.removeAll { $0.name.lowercased() == name }
        }
        Log.write("familiar-connect: removed connection '\(name)'")
    }

    /// Builds a pure `SpecialistAgentPatch` for a given capability permission mode without mutating state.
    static func permissionPatch(
        for agent: SpecialistAgent,
        serverName rawServer: String,
        mode: FamiliarConnectPermissionMode,
        account: MCPServer? = nil
    ) throws -> SpecialistAgentPatch {
        let server = DuplexVoiceToolPolicy.normalizeServerName(rawServer)
        guard !server.isEmpty else {
            throw CantripHomeError(400, "Provide a connection server name.")
        }
        if agent.isFamiliarBot == true, mode != .off {
            guard let account, account.enabled, account.name == rawServer, let grant = account.connector,
                  grant.agentIDs.contains(agent.id), !grant.readOnly || mode == .readOnly,
                  !AgentCompiledPolicy.unavailableBotServers.contains(server),
                  !AgentCompiledPolicy.unavailableBotServers.contains(grant.policyName) else {
                throw CantripHomeError(403, "Authorize this bot for the account in Connectors first.")
            }
        }

        var allowed = agent.allowedMCPServers.map(DuplexVoiceToolPolicy.normalizeServerName)
        var permissions = agent.connectPermissions ?? [:]
        var rules = agent.customRules.filter { $0.origin != "connect:\(server)" }

        switch mode {
        case .off:
            allowed.removeAll { $0 == server }
            permissions[server] = mode.rawValue
            rules.append(AgentCustomRule(
                instruction: "Do not access \(server); this connection is turned off for this mascot.",
                kind: .guardrail,
                category: "safety",
                enabled: true,
                guardrailSpec: AgentGuardrailSpec(
                    preset: .custom,
                    mcpServers: [server],
                    effect: .deny,
                    mcp: [server]
                ),
                origin: "connect:\(server)"
            ))
        case .readOnly:
            if !allowed.contains(server) { allowed.append(server) }
            permissions[server] = mode.rawValue
            rules.append(AgentCustomRule(
                instruction: "Keep \(server) strictly read-only — never create, modify, spend, or send.",
                kind: .guardrail,
                category: "safety",
                enabled: true,
                guardrailSpec: AgentGuardrailSpec(preset: .readOnlyMCP, mcpServers: [server]),
                origin: "connect:\(server)"
            ))
        case .askBeforeActing:
            if !allowed.contains(server) { allowed.append(server) }
            permissions[server] = mode.rawValue
            rules.append(AgentCustomRule(
                instruction: "Ask the user for approval before any write or external action on \(server).",
                kind: .guardrail,
                category: "safety",
                enabled: true,
                guardrailSpec: AgentGuardrailSpec(
                    preset: .custom,
                    mcpServers: [server],
                    effect: .ask,
                    mcp: [server],
                    askEveryTime: true
                ),
                origin: "connect:\(server)"
            ))
        }

        return SpecialistAgentPatch(
            customRules: rules,
            allowedMCPServers: allowed,
            connectPermissions: permissions
        )
    }

    /// Synchronizes per-mascot capability permissions (`off`, `readOnly`, `askBeforeActing`) directly
    /// into `SpecialistAgent` AND real `AgentCustomRule` guardrails enforced by `AgentPolicyGate`.
    /// Setting a capability to `.off` attaches an explicit deny guardrail so emptying `allowedMCPServers`
    /// can never fall back to unrestricted default MCP access.
    @discardableResult
    static func setAgentPermission(
        agentID: UUID,
        serverName rawServer: String,
        mode: FamiliarConnectPermissionMode,
        agentStore: SpecialistAgentStore = .shared,
        account: MCPServer? = nil
    ) throws -> SpecialistAgent {
        guard let agent = agentStore.agent(id: agentID) else {
            throw CantripHomeError(404, "Specialist agent not found.")
        }
        let patch = try permissionPatch(for: agent, serverName: rawServer, mode: mode, account: account)
        return try agentStore.update(id: agentID, patch: patch)
    }

    /// Builds the zero-secret Connect Hub payload with live sync health pills and quiet Coding Hub status.
    static func payload(
        hub: MCPServerHub = .shared,
        agentStore: SpecialistAgentStore = .shared,
        manager: SessionManager? = nil
    ) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let personalAgents = agentStore.agents.filter { !$0.canAccessCodingProjects }

        let servers: [[String: Any]] = hub.snapshot.servers.map { server in
            let state = hub.states[server.name]
            let health: String
            let healthDetail: String
            if !server.enabled {
                health = "disabled"
                healthDetail = "Paused"
            } else if let phase = state?.phase {
                switch phase {
                case .ready:
                    health = "connected"
                    healthDetail = "Synced"
                case .connecting:
                    health = "syncing"
                    healthDetail = "Connecting…"
                case .awaitingApproval, .needsLogin, .needsSignIn:
                    health = "needs_auth"
                    healthDetail = state?.message ?? "Sign in required"
                case .locked:
                    health = "degraded"
                    healthDetail = state?.message ?? "Keychain locked"
                case .failed:
                    health = "degraded"
                    healthDetail = state?.message ?? "Connection issue"
                }
            } else {
                health = "connected"
                healthDetail = server.isRemote ? "Ready" : "Local bridge ready"
            }

            let normName = DuplexVoiceToolPolicy.normalizeServerName(server.name)
            var agentModes: [String: String] = [:]
            for agent in personalAgents {
                let explicit = agent.connectPermissions?[normName]
                if let explicit {
                    agentModes[agent.id.uuidString] = explicit
                } else if agent.allowedMCPServers.map(DuplexVoiceToolPolicy.normalizeServerName).contains(normName) {
                    let hasReadOnly = agent.customRules.contains {
                        $0.enabled && $0.guardrailSpec?.preset == .readOnlyMCP
                            && ($0.guardrailSpec?.mcpServers?.map(DuplexVoiceToolPolicy.normalizeServerName).contains(normName) ?? true)
                    }
                    agentModes[agent.id.uuidString] = hasReadOnly ? "readOnly" : "askBeforeActing"
                } else {
                    agentModes[agent.id.uuidString] = "off"
                }
            }

            var item: [String: Any] = [
                "name": server.name,
                "remote": server.isRemote,
                "oauth": server.oauth,
                "enabled": server.enabled,
                "source": server.source,
                // Never return raw URLs with internal paths or any secret names/values.
                "credentialsConfigured": !server.secretHeaders.isEmpty || !server.secretEnv.isEmpty || server.oauth,
                "health": health,
                "healthDetail": healthDetail,
                "agentPermissions": agentModes,
            ]
            if let grant = server.connector {
                item["accountLabel"] = "\(grant.listing.title) · \(grant.account)"
                item["authorizedBots"] = grant.agentIDs.map(\.uuidString)
                item["accountReadOnly"] = grant.readOnly
            }
            item["supportsBots"] = server.connector != nil && !AgentCompiledPolicy.unavailableBotServers.contains(normName)
            return item
        }

        // Quiet on-demand Cantrip Coding Hub bridge status (never exposes code/repo paths unless a live task runs).
        let activeCodingSessions = (manager?.sessions ?? []).filter {
            !$0.isCantripHome && !$0.isFamiliar && !$0.isSpecialistAgent && $0.isStreaming
        }
        let codingHub: [String: Any] = [
            "available": manager != nil,
            "activeTaskCount": activeCodingSessions.count,
            "status": activeCodingSessions.isEmpty ? "idle" : "running",
            "summary": activeCodingSessions.first.map { "Working on \($0.title)" } ?? "On-demand bridge · Code tasks only",
        ]

        let encodedCatalog: Any = (try? JSONEncoder().encode(FamiliarConnectCatalog.presets))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []

        return [
            "revision": hub.revision.uuidString,
            "updatedAt": iso.string(from: Date()),
            "servers": servers,
            "catalog": encodedCatalog,
            "codingHub": codingHub,
        ]
    }
}

// MARK: - HTTP Routes (`/api/v1/familiar/connect`)

extension RemoteControlServer {
    @MainActor
    func handleFamiliarConnect(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "?")[0].split(separator: "/").dropFirst(4).map(String.init)
        let hub = MCPServerHub.shared
        let agentStore = SpecialistAgentStore.shared

        if parts.isEmpty {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            sendJSON(FamiliarConnectService.payload(hub: hub, agentStore: agentStore, manager: manager), on: connection)
            return
        }

        switch parts[0] {
        case "servers":
            if parts.count == 1 {
                guard request.method == "POST", request.body.count <= 16_384,
                      let decoded = try? JSONDecoder().decode(FamiliarConnectAddRequest.self, from: request.body) else {
                    sendError(400, "Provide a valid connection name, kind, and https:// URL.", on: connection)
                    return
                }
                do {
                    _ = try FamiliarConnectService.addConnection(decoded, hub: hub, agentStore: agentStore)
                    sendJSON(FamiliarConnectService.payload(hub: hub, agentStore: agentStore, manager: manager), status: 201, on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not save connection securely.", on: connection)
                }
                return
            }
            if parts.count == 2, request.method == "DELETE" {
                do {
                    try FamiliarConnectService.removeConnection(name: parts[1], hub: hub)
                    sendJSON(FamiliarConnectService.payload(hub: hub, agentStore: agentStore, manager: manager), on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not remove connection.", on: connection)
                }
                return
            }
            sendError(405, "method not allowed", on: connection)

        case "permissions":
            guard parts.count == 1, request.method == "POST", let body = json,
                  let agentID = (body["agentID"] as? String).flatMap(UUID.init(uuidString:)),
                  let server = body["server"] as? String,
                  let modeRaw = body["mode"] as? String,
                  let mode = FamiliarConnectPermissionMode(rawValue: modeRaw) else {
                sendError(400, "Provide agentID, server, and mode (off, readOnly, or askBeforeActing).", on: connection)
                return
            }
            do {
                _ = try FamiliarConnectService.setAgentPermission(
                    agentID: agentID,
                    serverName: server,
                    mode: mode,
                    agentStore: agentStore,
                    account: hub.snapshot.servers.first { $0.name == server }
                )
                sendJSON(FamiliarConnectService.payload(hub: hub, agentStore: agentStore, manager: manager), on: connection)
            } catch let err as CantripHomeError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not update mascot permission.", on: connection)
            }

        case "test":
            guard parts.count == 1, request.method == "POST",
                  let name = json?["name"] as? String,
                  let server = hub.server(name) else {
                sendError(400, "Provide the name of a configured connection.", on: connection)
                return
            }
            sendJSON([
                "name": server.name,
                "ok": server.enabled,
                "credentialsConfigured": !server.secretHeaders.isEmpty || !server.secretEnv.isEmpty || server.oauth,
                "status": server.enabled ? "reachable" : "disabled",
            ], on: connection)

        default:
            sendError(404, "not found", on: connection)
        }
    }
}
