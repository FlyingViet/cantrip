import Foundation

/// Cantrip's MCP server list in each backend's own config format. Relayed servers become a
/// `cantrip-mcp-relay NAME` (or `cantrip-mcp NAME`) command; plain local servers keep their own command,
/// behind that relay on a device in a cluster (`MCPShared`). No entry carries a
/// secret: the relay adds those in the host.
enum MCPBackendConfig {
    /// The relay a relayed server's entry runs. Every session starts one per relayed server, so the
    /// app's native `cantrip-mcp-relay` (about 1 MB a copy) goes first; else the `cantrip-mcp` script
    /// (about 8 MB): the checkout's in a source install, otherwise the app's own copy.
    static var relayScript: String {
        CantripInstall.bundledHelper("cantrip-mcp-relay") ?? CantripInstall.script("cantrip-mcp")
    }

    /// Tool namespaces OpenAI keeps for its own tools. Copilot and Codex name an MCP tool
    /// `<server>-<tool>`, and a GPT model refuses the whole request when a server is called one of
    /// these ("Function 'browser.browser-browser_status' is not allowed in reserved namespace").
    static let reservedServerNames: Set<String> = ["browser", "python", "container", "functions", "multi_tool_use",
                                                    "image_gen", "web_search", "code_interpreter"]

    /// The name a server gets in every backend's config: its own, or `<name>_mcp` for a name OpenAI
    /// reserves, so a tab keeps the same tool names when it falls back between backends.
    static func exportName(_ name: String) -> String {
        guard reservedServerNames.contains(name.lowercased()) else { return name }
        let renamed = name + "_mcp"
        warnOnce(name, renamed)
        return renamed
    }

    /// Drops servers that are only another server's export name read back from a backend's
    /// config (`browser_mcp` when the list has `browser`), so re-importing doesn't duplicate them.
    static func droppingExportAliases(_ servers: [MCPServer]) -> [MCPServer] {
        servers.filter { server in !servers.contains { $0.name != server.name && exportName($0.name) == server.name } }
    }

    private static let warnedLock = NSLock()
    nonisolated(unsafe) private static var warned = Set<String>()

    private static func warnOnce(_ name: String, _ renamed: String) {
        let first = warnedLock.withLock { warned.insert(name).inserted }
        if first {
            Log.write("mcp: server \"\(name)\" is a tool namespace OpenAI models reserve; backends get it as \"\(renamed)\"")
        }
    }

    /// Per-tab switches, `TabDefaults`-style.
    static func tabDisabledKey(_ tab: UUID) -> String { "mcpDisabledServers.\(tab.uuidString)" }

    static func tabDisabled(_ tab: UUID?, defaults: UserDefaults = .standard) -> Set<String> {
        guard let tab else { return [] }
        return Set(defaults.stringArray(forKey: tabDisabledKey(tab)) ?? [])
    }

    /// A Copilot run's disabled servers: the run's own (a scheduled task's) plus the tab's switches.
    static func disabledForRun(_ run: [String]?, tab: UUID?) -> [String]? {
        let all = Set((run ?? []).map(exportName)).union(tabDisabled(tab).map(exportName))
        return all.isEmpty ? nil : all.sorted()
    }

    /// The servers a backend gets, minus `excluded` (a tab's switches or a scheduled task's limits).
    static func included(_ snapshot: MCPRegistry.Snapshot, backend: BackendKind, excluded: Set<String> = []) -> [MCPServer] {
        var servers = snapshot.servers.filter { $0.connector == nil && $0.isEnabled(for: backend.rawValue) && !excluded.contains($0.name) }
        // Present before the first connection, so an existing session can discover new grants.
        if snapshot.importedAt != nil, !excluded.contains(ConnectorTools.name),
           !servers.contains(where: { $0.name == ConnectorTools.name }) {
            servers.append(ConnectorTools.virtualServer)
        }
        if CodeMode.isEnabled, !excluded.contains(CodeMode.serverName), !servers.contains(where: { $0.name == CodeMode.serverName }) {
            servers.append(CodeMode.virtualServer)
        }
        if LSPBridge.isEnabled, !excluded.contains(LSPBridge.serverName), !servers.contains(where: { $0.name == LSPBridge.serverName }) {
            servers.append(LSPBridge.virtualServer)
        }
        if HomeLazyMCP.isEnabled,
           !excluded.contains(HomeLazyMCP.serverName),
           !servers.contains(where: { $0.name == HomeLazyMCP.serverName }),
           snapshot.servers.contains(where: { $0.isEnabled(for: backend.rawValue) && HomeMCPScope.access(server: $0, for: .homeChat) == .onDemand }) {
            servers.append(HomeLazyMCP.virtualServer)
        }
        if AgentWindows.isEnabled, !excluded.contains(AgentWindowsMCP.serverName), !servers.contains(where: { $0.name == AgentWindowsMCP.serverName }) {
            servers.append(AgentWindowsMCP.virtualServer)
        }
        return servers
    }

    /// A stdio command entry: the relay for relayed servers, the server itself otherwise (behind
    /// `mcp-on-demand` when it runs on Python: `lazyStart`).
    static func command(_ server: MCPServer, backend: BackendKind, relay: String = relayScript,
                        onDemand: String = onDemandScript) -> [String: Any] {
        if server.isRelayed {
            return ["command": relay, "args": [server.name, "--backend", backend.rawValue]]
        }
        let started = lazyStart(server, onDemand: onDemand) ?? (server.command ?? "", server.args)
        var entry: [String: Any] = ["command": started.command, "args": started.args]
        if MCPShared.isShared(server) {
            // One process in the host serves every session. The server's own command goes along for a
            // session the host can't share with (started in a terminal, or sandboxed), or while it isn't running.
            entry = ["command": relay, "args": [server.name, "--backend", backend.rawValue, "--", started.command] + started.args]
        }
        if !server.env.isEmpty { entry["env"] = server.env }
        if let cwd = server.cwd { entry["cwd"] = cwd }
        return entry
    }

    static var onDemandScript: String { CantripInstall.script("mcp-on-demand") }

    /// Backends start every listed server in every session (each tab, Home turn and task run), so a
    /// plain local server costs its memory once per session even when nothing calls it (homelab:
    /// 56 MB). One that runs on Python goes behind `mcp-on-demand`, on that same Python, which
    /// answers the handshake and tool list from a cache and starts the server at its first tool
    /// call. Servers on other runtimes, and ones already behind it, keep their command.
    static func lazyStart(_ server: MCPServer, onDemand: String = onDemandScript) -> (command: String, args: [String])? {
        guard let command = server.command, !command.isEmpty,
              (command as NSString).lastPathComponent.hasPrefix("python"),
              !server.args.contains(where: { ($0 as NSString).lastPathComponent == "mcp-on-demand" }),
              FileManager.default.isExecutableFile(atPath: onDemand) else { return nil }
        return (command, [onDemand, "--", command] + server.args)
    }

    // MARK: - Claude Code (--mcp-config)

    static func claude(_ snapshot: MCPRegistry.Snapshot, excluded: Set<String> = [], tab: UUID? = nil,
                       relay: String = relayScript) -> [String: Any] {
        var servers: [String: Any] = [:]
        for server in included(snapshot, backend: .claudeCode, excluded: excluded) {
            var entry = command(server, backend: .claudeCode, relay: relay)
            // The config is this tab's own: built-in host MCPs learn the tab from it, not only from the environment.
            if (server.name == CodeMode.serverName || server.name == LSPBridge.serverName || server.name == HomeLazyMCP.serverName || server.name == ConnectorTools.name
                || server.name == AgentWindowsMCP.serverName),
               let tab, var args = entry["args"] as? [String] {
                args += ["--tab", tab.uuidString]
                entry["args"] = args
            }
            entry["type"] = "stdio"
            servers[exportName(server.name)] = entry
        }
        return ["mcpServers": servers]
    }

    /// Writes this run's Claude config (one file per tab, so tabs' switches don't collide).
    static func claudeConfigPath(tab: UUID?, excluded: Set<String>, snapshot: MCPRegistry.Snapshot) -> String? {
        let config = claude(snapshot, excluded: excluded, tab: tab)
        guard let servers = config["mcpServers"] as? [String: Any], !servers.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        let file = CantripPaths.cache("mcp/claude-\(tab?.uuidString ?? "shared").json")
        if (try? Data(contentsOf: file)) != data {
            do { try PrivateFile.write(data, to: file) } catch {
                Log.write("mcp: couldn't write Claude's MCP config: \(error.localizedDescription)")
                return nil
            }
        }
        return file.path
    }

    // MARK: - Copilot (~/.copilot/mcp-config.json, read by the CLI and the SDK)

    static func copilot(_ snapshot: MCPRegistry.Snapshot, relay: String = relayScript) -> [String: Any] {
        var servers: [String: Any] = [:]
        for server in included(snapshot, backend: .copilot) {
            var entry = command(server, backend: .copilot, relay: relay)
            entry["type"] = "local"
            // The relay limits tools itself; Copilot needs the field.
            entry["tools"] = server.isRelayed || MCPShared.isShared(server) ? ["*"] : (server.tools ?? ["*"])
            servers[exportName(server.name)] = entry
        }
        return ["mcpServers": servers]
    }

    // MARK: - Codex (-c overrides)

    static func codexArgs(_ snapshot: MCPRegistry.Snapshot, excluded: Set<String> = [], relay: String = relayScript) -> [String] {
        var args: [String] = []
        for server in included(snapshot, backend: .codex, excluded: excluded) {
            let entry = command(server, backend: .codex, relay: relay)
            let key = "mcp_servers.\(tomlKey(exportName(server.name)))"
            args += ["-c", "\(key).command=\(toml(entry["command"] as? String ?? ""))"]
            let list = (entry["args"] as? [String] ?? []).map(toml).joined(separator: ",")
            args += ["-c", "\(key).args=[\(list)]"]
            if let env = entry["env"] as? [String: String], !env.isEmpty {
                let table = env.sorted { $0.key < $1.key }.map { "\(tomlKey($0.key))=\(toml($0.value))" }.joined(separator: ",")
                args += ["-c", "\(key).env={\(table)}"]
            }
        }
        return args
    }

    static func toml(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }

    static func tomlKey(_ key: String) -> String {
        key.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? key : toml(key)
    }

    // MARK: - Antigravity (~/.gemini/config/mcp_config.json; agy has no per-run option)

    static var antigravityFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config/mcp_config.json")
    }

    /// Antigravity's config with Cantrip's servers in it; servers Antigravity has that Cantrip
    /// doesn't manage stay. `managed` names what Cantrip wrote last time (to remove dropped ones).
    static func antigravity(existing: [String: Any]?, snapshot: MCPRegistry.Snapshot, managed: Set<String>,
                            relay: String = relayScript) -> (config: [String: Any], managed: Set<String>) {
        var config = existing ?? [:]
        var servers = config["mcpServers"] as? [String: Any] ?? [:]
        for name in managed { servers[name] = nil }
        var written = Set<String>()
        for server in included(snapshot, backend: .antigravity) {
            servers[exportName(server.name)] = command(server, backend: .antigravity, relay: relay)
            written.insert(exportName(server.name))
        }
        config["mcpServers"] = servers
        return (config, written)
    }
}
