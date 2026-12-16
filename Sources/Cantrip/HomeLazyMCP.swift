import Foundation

/// Lightweight built-in virtual MCP proxy (`cantrip_home_mcp`) served inside `MCPRelay` strictly for
/// attended Home and Familiar chats.
///
/// Keeps heavy infrequent MCP servers (`notion`, `agent_chrome`, `bitwarden`, `forms`) out of Home's
/// default every-turn tool schema payload while preserving seamless on-demand schema discovery and
/// tool execution without manual user toggling. Specialist Agents, Project Tabs, Home Views/Spaces,
/// scheduled background tasks, and `cantrip_code` remain unaffected.
enum HomeLazyMCP {
    static let serverName = "cantrip_home_mcp"
    static let listTool = "list_deferred_tools"
    static let callTool = "call_deferred_tool"
    static let toolNames = [listTool, callTool]
    static let settingKey = "homeLazyMCPEnabled"

    /// Enabled by default so attended Home stays lean; may be overridden via defaults in tests/settings.
    static var isEnabled: Bool {
        if let explicit = CantripPaths.defaults.object(forKey: settingKey) as? Bool {
            return explicit
        }
        return true
    }

    /// Virtual server entry exposed to backends via `MCPRelay` (relayed, limited to its 2 tools).
    static var virtualServer: MCPServer {
        MCPServer(name: serverName, tools: toolNames)
    }

    /// Concise 1-line hints shown inside `list_deferred_tools`'s description so Home immediately
    /// knows which deferred servers exist without paying for their 50+ full JSON schemas up front.
    static let serverSummaries: [String: String] = [
        "agent_chrome": "browser automation (navigate, read pages, click, type, screenshots)",
        "bitwarden": "password vault (status, unlock, search/get/edit items; approval-gated)",
        "forms": "PDF form download, field inspection, preview, and filling",
        "notion": "Notion workspace pages, blocks, comments, and data sources",
    ]
}

/// Hosts `cantrip_home_mcp` inside Cantrip's MCP relay.
final class HomeLazyMCPHost: @unchecked Sendable {
    static let shared = HomeLazyMCPHost()

    struct Caller {
        var hello: MCPRelay.Hello
        var role: MCPRole = .homeChat
        var isTaskRun: Bool = false
        var excludedServers: Set<String> = []
        var tabDisabledServers: Set<String> = []
        var policy = CodeModePolicy()
        /// True when the caller's backend runs Cantrip's pre-call permission/policy hook
        /// (which unwraps `call_deferred_tool` into the target `(server, tool)` and prompts
        /// interactively on `.ask` rules such as `bitwarden-vault-access-ask`).
        var backendEnforcesPolicy: Bool = false
        var serverRefusal: (String) -> String? = { _ in nil }
    }

    private struct CachedCatalog {
        let fingerprint: String
        let fetchedAt: Date
        let tools: [[String: Any]]
    }

    var resolveCaller: (MCPRelay.Hello) -> Caller = { HomeLazyMCPHost.defaultCaller($0) }
    var snapshotProvider: () -> MCPRegistry.Snapshot? = { MCPRegistry.load() }
    var socketPath: () -> String = { MCPRelay.socketPath }
    var catalogTTL: TimeInterval = 5 * 60
    var maxToolOutputBytes: Int = ToolOutputPruner.activeGuardrailSoftBytes
    var spillDirectory: URL? = nil

    /// Test seams for deterministic unit tests without launching real external MCP processes.
    var listServerToolsOverride: ((MCPServer, Caller) async throws -> [[String: Any]])?
    var callServerToolOverride: ((MCPServer, String, [String: Any], Caller) async throws -> (text: String, isError: Bool))?
    var connectorAccess: @MainActor (Caller) -> ConnectorAccess? = { ConnectorAccess.current($0) }

    private let cacheLock = NSLock()
    private var catalogCache: [String: CachedCatalog] = [:]

    func clearCache() {
        cacheLock.withLock { catalogCache.removeAll() }
    }

    static func defaultCaller(_ hello: MCPRelay.Hello) -> Caller {
        var caller = Caller(hello: hello)
        let tabUUID = hello.tab.flatMap(UUID.init(uuidString:))
        if let tabUUID {
            caller.role = CodeModeHost.onMain {
                HomeMCPScope.role(forTabID: tabUUID)
            }
            caller.isTaskRun = CodeModeHost.onMain {
                MCPHost.taskRunTabs.contains(tabUUID.uuidString.uppercased())
            }
            caller.tabDisabledServers = MCPBackendConfig.tabDisabled(tabUUID)
        } else {
            caller.role = .projectTabs
        }

        let found: (policy: CodeModePolicy, enforcesPolicy: Bool)? = CodeModeHost.onMain {
            guard let tabUUID,
                  let session = CodeModeHost.manager?.managedSession(id: tabUUID) else { return nil }
            let backend = session.codeModeBackend
            let policy = (backend as? CodeModePolicySource)?.codeModePolicy
                ?? CodeModePolicy(privacy: PrivacyRunRestrictions.restriction(for: backend))
            let enforces = (backend as? CantripHomeGuardedBackend)?.guardrail != nil
            return (policy, enforces)
        }
        if let found {
            caller.policy = found.policy
            caller.excludedServers = found.policy.privacy?.excludedServers ?? []
            caller.backendEnforcesPolicy = found.enforcesPolicy
        } else if !CodeModeHost.localBackends.contains(hello.backend ?? "") {
            let restriction = CodeModeHost.onMain { PrivacyCloudRestriction(PrivacyGate.shared.settings.cloudRuns) }
            caller.excludedServers = restriction.excludedServers
            caller.policy.privacy = restriction
        }

        caller.serverRefusal = { name in
            CodeModeHost.onMain {
                guard let server = MCPRegistry.load()?.servers.first(where: { $0.name == name }) else {
                    return "Cantrip has no MCP server called \(name)."
                }
                return MCPHost.refusal(MCPRelay.Hello(server: name, tab: hello.tab, backend: hello.backend), server)
            }
        }
        return caller
    }

    /// Deferred servers currently reachable on demand by `caller`.
    func availableServers(for caller: Caller) -> [MCPServer] {
        guard caller.role == .homeChat, !caller.isTaskRun else { return [] }
        guard let snapshot = snapshotProvider() else { return [] }
        return snapshot.servers.filter { server in
            guard server.enabled else { return false }
            if let backend = caller.hello.backend, !server.isEnabled(for: backend) { return false }
            guard HomeMCPScope.access(server: server, for: .homeChat) == .onDemand else { return false }
            guard !caller.tabDisabledServers.contains(server.name) else { return false }
            guard !caller.excludedServers.contains(HomeMCPScope.normalize(server.name)) else { return false }
            guard caller.serverRefusal(server.name) == nil else { return false }
            return true
        }.sorted { $0.name < $1.name }
    }

    // MARK: - MCP JSON-RPC Handlers

    func listTools(_ hello: MCPRelay.Hello) -> [[String: Any]] {
        if hello.server == ConnectorTools.name { return ConnectorTools.schemas }
        let caller = resolveCaller(hello)
        let servers = availableServers(for: caller)
        let serverNames = servers.map(\.name)
        let serverListText = servers.map { server -> String in
            let key = HomeMCPScope.normalize(server.name)
            if let summary = HomeLazyMCP.serverSummaries[key] {
                return "\(server.name) (\(summary))"
            }
            return server.name
        }.joined(separator: "; ")

        let listDescription: String
        if serverListText.isEmpty {
            listDescription = "Inspect tool schemas for deferred on-demand Home MCP servers. No deferred servers are currently active."
        } else {
            listDescription = "Inspect tool names and input schemas for Cantrip Home's on-demand MCP servers without manual settings changes. Available on demand: \(serverListText). Call this first to get exact tool names and parameter schemas before calling \(HomeLazyMCP.callTool)."
        }

        let callDescription = "Invoke a tool on one of Cantrip Home's on-demand MCP servers (\(serverNames.isEmpty ? "none active" : serverNames.joined(separator: ", "))) through Cantrip's relay with full auth, Bitwarden auto-unlock, and Cantrip approval policy. Call \(HomeLazyMCP.listTool) first if you need a tool's exact name or input schema."

        var serverProp: [String: Any] = [
            "type": "string",
            "description": "On-demand MCP server name (optional for listing; required for calling).",
        ]
        if !serverNames.isEmpty {
            serverProp["enum"] = serverNames
        }

        return [
            [
                "name": HomeLazyMCP.listTool,
                "description": listDescription,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "server": serverProp,
                        "query": [
                            "type": "string",
                            "description": "Optional keyword filter to return only matching tools.",
                        ],
                    ] as [String: Any],
                ] as [String: Any],
                "annotations": [
                    "readOnlyHint": true,
                    "openWorldHint": false,
                ] as [String: Any],
            ],
            [
                "name": HomeLazyMCP.callTool,
                "description": callDescription,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "server": serverProp,
                        "tool": [
                            "type": "string",
                            "description": "Exact tool name returned by \(HomeLazyMCP.listTool).",
                        ],
                        "arguments": [
                            "type": "object",
                            "description": "JSON arguments object for the target tool.",
                        ],
                    ] as [String: Any],
                    "required": ["server", "tool"],
                ] as [String: Any],
                "annotations": [
                    "readOnlyHint": false,
                    "openWorldHint": true,
                ] as [String: Any],
            ],
        ]
    }

    func callTool(
        _ name: String,
        arguments: [String: Any],
        hello: MCPRelay.Hello,
        connections: HomeLazyMCPConnections
    ) async -> (text: String, isError: Bool) {
        let caller = resolveCaller(hello)
        if hello.server == ConnectorTools.name {
            return await connectorCall(name, arguments: arguments, caller: caller, connections: connections)
        }
        guard caller.role == .homeChat, !caller.isTaskRun else {
            return ("cantrip_home_mcp is only available to attended Cantrip Home and Familiar chats.", true)
        }
        let available = availableServers(for: caller)

        switch name {
        case HomeLazyMCP.listTool:
            return await handleListDeferredTools(
                arguments: arguments,
                available: available,
                caller: caller,
                connections: connections
            )
        case HomeLazyMCP.callTool:
            return await handleCallDeferredTool(
                arguments: arguments,
                available: available,
                caller: caller,
                connections: connections
            )
        default:
            return ("cantrip_home_mcp has no tool '\(name)'. Available: \(HomeLazyMCP.toolNames.joined(separator: ", ")).", true)
        }
    }

    private func handleListDeferredTools(
        arguments: [String: Any],
        available: [MCPServer],
        caller: Caller,
        connections: HomeLazyMCPConnections
    ) async -> (text: String, isError: Bool) {
        let requestedServer = (arguments["server"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (arguments["query"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let targets: [MCPServer]
        if let requestedServer, !requestedServer.isEmpty {
            let norm = HomeMCPScope.normalize(requestedServer)
            guard let matched = available.first(where: { HomeMCPScope.normalize($0.name) == norm }) else {
                let reason = explainUnavailable(serverName: requestedServer, caller: caller, available: available)
                return (reason, true)
            }
            targets = [matched]
        } else {
            guard !available.isEmpty else {
                return ("No on-demand MCP servers are currently enabled for Home.", false)
            }
            targets = available
        }

        let queryTokens = query.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }

        var payloadServers: [[String: Any]] = []
        for server in targets {
            do {
                let tools = try await discoverTools(for: server, caller: caller, connections: connections)
                let filtered: [[String: Any]]
                if queryTokens.isEmpty {
                    filtered = tools
                } else {
                    filtered = tools.filter { tool in
                        let tName = (tool["name"] as? String ?? "").lowercased()
                        let tDesc = (tool["description"] as? String ?? "").lowercased()
                        let haystack = tName + " " + tDesc
                        return queryTokens.contains { haystack.contains($0) }
                    }
                }
                let compactTools: [[String: Any]] = filtered.map { tool in
                    var item: [String: Any] = [
                        "name": tool["name"] as? String ?? "",
                    ]
                    if let desc = tool["description"] as? String, !desc.isEmpty {
                        item["description"] = desc.count > 360 ? String(desc.prefix(359)) + "…" : desc
                    }
                    if let schema = tool["inputSchema"] {
                        item["inputSchema"] = schema
                    }
                    return item
                }
                payloadServers.append([
                    "server": server.name,
                    "totalTools": tools.count,
                    "returnedTools": compactTools.count,
                    "tools": compactTools,
                ])
            } catch {
                payloadServers.append([
                    "server": server.name,
                    "error": error.localizedDescription,
                ])
            }
        }

        let response: [String: Any] = ["servers": payloadServers]
        guard let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) else {
            return ("Failed to encode deferred tool catalog.", true)
        }
        return (String(decoding: data, as: UTF8.self), false)
    }

    private func handleCallDeferredTool(
        arguments: [String: Any],
        available: [MCPServer],
        caller: Caller,
        connections: HomeLazyMCPConnections
    ) async -> (text: String, isError: Bool) {
        let serverName = (arguments["server"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let toolName = (arguments["tool"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !serverName.isEmpty, !toolName.isEmpty else {
            return ("call_deferred_tool requires both non-empty `server` and `tool` strings.", true)
        }

        let norm = HomeMCPScope.normalize(serverName)
        guard let target = available.first(where: { HomeMCPScope.normalize($0.name) == norm }) else {
            return (explainUnavailable(serverName: serverName, caller: caller, available: available), true)
        }

        if target.hasToolLimit, let allowed = target.tools, !allowed.contains(toolName) {
            return ("Cantrip doesn't allow the tool '\(toolName)' on \(target.name).", true)
        }

        let toolArgs = arguments["arguments"] as? [String: Any] ?? [:]

        // Defense-in-depth policy gate on the unwrapped target (server, tool).
        let actionRequest = CantripHomeActionRequest(
            kind: .mcp,
            server: target.name,
            tool: toolName,
            mcpArguments: CantripHomeActionRequest.formatMCPArguments(toolArgs),
            readOnly: false
        )
        switch caller.policy.decide(actionRequest) {
        case .deny(let reason, let by):
            Log.write("home-lazy-mcp: \(by) denied \(target.name)/\(toolName)")
            return ("\(by) denied \(target.name)/\(toolName): \(reason)", true)
        case .ask(let title, _, _, _, _):
            if !caller.backendEnforcesPolicy {
                return ("\(target.name)/\(toolName) requires interactive approval (\(title)), which this backend did not verify.", true)
            }
        case .allow, .prompt:
            break
        }

        if let refusal = caller.serverRefusal(target.name) {
            return (refusal, true)
        }

        do {
            let result: (text: String, isError: Bool)
            if let override = callServerToolOverride {
                result = try await override(target, toolName, toolArgs, caller)
            } else {
                result = try await invokeViaRelay(server: target.name, tool: toolName, arguments: toolArgs, connections: connections)
            }
            let guarded = ToolOutputPruner.guardrailActiveOutput(
                result.text,
                toolName: "\(target.name)/\(toolName)",
                maxBytes: maxToolOutputBytes,
                spillDirectory: spillDirectory
            )
            if guarded.savedBytes > 0 {
                Log.write("home-lazy-mcp: guardrailed oversized output from \(target.name)/\(toolName) (saved \(guarded.savedBytes) bytes)")
            }
            return (guarded.text.isEmpty ? "(no output)" : guarded.text, result.isError)
        } catch is CancellationError {
            return ("Cancelled.", true)
        } catch {
            connections.drop(target.name)
            return ("The \(target.name) server failed on '\(toolName)': \(error.localizedDescription)", true)
        }
    }

    private func invokeViaRelay(
        server: String,
        tool: String,
        arguments: [String: Any],
        connections: HomeLazyMCPConnections
    ) async throws -> (text: String, isError: Bool) {
        do {
            let client = try await connections.client(server)
            return try await client.callTool(tool, arguments: arguments)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // One clean retry if a pooled connection went stale between turns.
            connections.drop(server)
            let fresh = try await connections.client(server)
            return try await fresh.callTool(tool, arguments: arguments)
        }
    }

    func discoverTools(
        for server: MCPServer,
        caller: Caller,
        connections: HomeLazyMCPConnections,
        authorization: UUID? = nil
    ) async throws -> [[String: Any]] {
        let fingerprint = HomeRelayPool.fingerprint(for: server) + (authorization?.uuidString ?? "")
        let now = Date()
        if let cached = cacheLock.withLock({ catalogCache[server.name] }),
           cached.fingerprint == fingerprint,
           now.timeIntervalSince(cached.fetchedAt) < catalogTTL {
            return cached.tools
        }

        let rawTools: [[String: Any]]
        if let override = listServerToolsOverride {
            rawTools = try await override(server, caller)
        } else if let grant = server.connector, grant.isManaged {
            rawTools = try await ComposioConnector().tools(server: server.name, listing: grant.listing, readOnly: grant.readOnly)
        } else {
            let client = try await connections.client(server.name, authorization: authorization)
            rawTools = try await client.listTools()
        }

        let filtered: [[String: Any]]
        if server.hasToolLimit, let allowed = server.tools {
            let allowSet = Set(allowed)
            filtered = rawTools.filter { allowSet.contains($0["name"] as? String ?? "") }
        } else {
            filtered = rawTools
        }

        cacheLock.withLock {
            catalogCache[server.name] = CachedCatalog(fingerprint: fingerprint, fetchedAt: now, tools: filtered)
        }
        return filtered
    }

    private func explainUnavailable(
        serverName: String,
        caller: Caller,
        available: [MCPServer]
    ) -> String {
        let norm = HomeMCPScope.normalize(serverName)
        if caller.excludedServers.contains(norm) {
            return "The Privacy Gate keeps this cloud run from \(serverName)."
        }
        if caller.tabDisabledServers.contains(where: { HomeMCPScope.normalize($0) == norm }) {
            return "\(serverName) is switched off for this tab."
        }
        if let server = snapshotProvider()?.servers.first(where: { HomeMCPScope.normalize($0.name) == norm }) {
            if !server.enabled {
                return "\(server.name) is switched off in Cantrip's MCP Servers settings."
            }
            let access = HomeMCPScope.access(server: server, for: .homeChat)
            if access == .direct {
                return "\(server.name) is already loaded directly in this session; call its tools directly."
            }
            if access == .disabled {
                return "\(server.name) is switched off for Home in Cantrip's MCP Servers settings."
            }
            if let refusal = caller.serverRefusal(server.name) {
                return refusal
            }
        }
        let names = available.map(\.name).joined(separator: ", ")
        return "'\(serverName)' is not an active on-demand Home server. Available: \(names.isEmpty ? "none" : names)."
    }
}

/// Persistent per-Home-session relay connections owned by `HomeLazyMCPUpstream` so stateful
/// deferred servers (`agent_chrome` browser tabs, warm `bitwarden` sessions) stay alive across
/// sequential tool calls and close cleanly when the Home session ends.
final class HomeLazyMCPConnections: @unchecked Sendable {
    private let hello: MCPRelay.Hello
    private let path: String
    private let lock = NSLock()
    private var clients: [String: MCPRelayClient] = [:]
    private var authorizations = [String: UUID]()
    let connectorResults = ConnectorResults()
    private var closed = false

    init(hello: MCPRelay.Hello, path: String) {
        self.hello = hello
        self.path = path
    }

    func client(_ server: String, authorization: UUID? = nil) async throws -> MCPRelayClient {
        if let authorization {
            let old = lock.withLock { () -> MCPRelayClient? in
                guard authorizations[server] != authorization else { return nil }
                authorizations[server] = authorization
                return clients.removeValue(forKey: server)
            }
            old?.close()
        }
        if let existing = lock.withLock({ clients[server] }), !existing.isClosed {
            return existing
        }
        let client = MCPRelayClient(
            server: server,
            tab: hello.tab.flatMap(UUID.init(uuidString:)),
            backend: hello.backend ?? "",
            path: path,
            hostCapability: hello.server == ConnectorTools.name ? MCPHost.connectorCapability : nil
        )
        do {
            try await client.open()
        } catch {
            client.close()
            throw error
        }
        let (chosen, duplicate): (MCPRelayClient?, MCPRelayClient?) = lock.withLock {
            if closed || authorization != authorizations[server] { return (nil, client) }
            if let existing = clients[server], !existing.isClosed { return (existing, client) }
            let stale = clients[server]
            clients[server] = client
            return (client, stale)
        }
        duplicate?.close()
        guard let chosen else {
            throw MCPRelayClient.Failure(message: "The MCP connection closed.")
        }
        return chosen
    }

    func drop(_ server: String) {
        lock.withLock { clients.removeValue(forKey: server) }?.close()
    }

    func close() {
        let open = lock.withLock { () -> [MCPRelayClient] in
            closed = true
            defer { clients = [:] }
            return Array(clients.values)
        }
        open.forEach { $0.close() }
    }
}

/// Built-in relay upstream serving `cantrip_home_mcp` directly in the Cantrip host process.
final class HomeLazyMCPUpstream: Upstream, @unchecked Sendable {
    private let hello: MCPRelay.Hello
    private let host: HomeLazyMCPHost
    private let connections: HomeLazyMCPConnections
    private let deliver: (Data) -> Void
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]

    init(
        hello: MCPRelay.Hello,
        host: HomeLazyMCPHost = .shared,
        deliver: @escaping (Data) -> Void
    ) {
        self.hello = hello
        self.host = host
        self.connections = HomeLazyMCPConnections(hello: hello, path: host.socketPath())
        self.deliver = deliver
    }

    func send(_ message: Data, id: Any?) {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let method = object["method"] as? String,
              let id = object["id"] else { return }
        let params = object["params"] as? [String: Any] ?? [:]
        switch method {
        case "initialize":
            reply(id, [
                "protocolVersion": params["protocolVersion"] as? String ?? "2025-03-26",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": hello.server, "version": "1"],
            ])
        case "ping":
            reply(id, [:])
        case "tools/list":
            reply(id, ["tools": host.listTools(hello)])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            start(id: id) { [host, hello, connections] in
                let (text, isError) = await host.callTool(name, arguments: arguments, hello: hello, connections: connections)
                return ["content": [["type": "text", "text": text]], "isError": isError]
            }
        default:
            deliver(MCPRelay.errorReply(id: id, message: "cantrip_home_mcp doesn't support \(method).", code: -32601))
        }
    }

    private func start(id: Any, _ work: @escaping @Sendable () async -> [String: Any]) {
        let idBox = IDBox(id)
        let taskID = UUID()
        let task = Task { [weak self] in
            defer { self?.lock.withLock { _ = self?.tasks.removeValue(forKey: taskID) } }
            let result = await work()
            self?.reply(idBox.id, result)
        }
        lock.withLock { tasks[taskID] = task }
    }

    private func reply(_ id: Any, _ result: [String: Any]) {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        if let data = try? JSONSerialization.data(withJSONObject: object) { deliver(data) }
    }

    func finishInput() { stop() }

    func stop() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            let values = Array(tasks.values)
            tasks.removeAll()
            return values
        }
        running.forEach { $0.cancel() }
        connections.close()
    }

    private final class IDBox: @unchecked Sendable {
        let id: Any
        init(_ id: Any) { self.id = id }
    }
}
