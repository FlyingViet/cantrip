import Foundation
import Security

/// Runs shared MCP in the host: the relay, keeping sign-ins fresh, alerts when a sign-in needs
/// you, and writing each backend's config from the list.
@MainActor
final class MCPHost {
    static let shared = MCPHost()

    /// In-memory per-process random capability token authenticating direct host Home Views/Spaces
    /// relay calls so external processes cannot spoof `backend == "Cantrip views"`.
    nonisolated static let viewsCapabilityToken: String = {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return Data(bytes).base64EncodedString()
        }
        return UUID().uuidString + "-" + UUID().uuidString
    }()
    nonisolated static let connectorCapability = UUID().uuidString

    private var relay: MCPRelay?
    private var timer: Timer?
    private let bitwardenCoordinator = BitwardenSessionCoordinator(log: Log.write)
    weak var remote: RemoteControlServer?
    var postsMacNotifications = true
    /// Scheduled-task runs (tab IDs), which only get `CantripHomeTaskTools.allowedServers`.
    static var taskRunTabs = Set<String>()
    private var alertIDs: [String: UUID] = [:]

    func start(remote: RemoteControlServer?, postsMacNotifications: Bool) {
        self.remote = remote
        self.postsMacNotifications = postsMacNotifications
        let hub = MCPServerHub.shared
        hub.onNeedsAttention = { [weak self] name, phase in self?.alert(name, phase) }
        let environment = MCPRelay.Environment(
            server: { name in
                if name == ConnectorTools.name { return ConnectorTools.virtualServer }
                if name == CodeMode.serverName { return CodeMode.isEnabled ? CodeMode.virtualServer : nil }
                if name == LSPBridge.serverName { return LSPBridge.isEnabled ? LSPBridge.virtualServer : nil }
                if name == HomeLazyMCP.serverName { return HomeLazyMCP.isEnabled ? HomeLazyMCP.virtualServer : nil }
                if name == AgentWindowsMCP.serverName { return AgentWindows.isEnabled ? AgentWindowsMCP.virtualServer : nil }
                return MCPRegistry.load()?.servers.first { $0.name == name }
            },
            refusal: { hello, server in
                DispatchQueue.main.sync { MainActor.assumeIsolated { MCPHost.refusal(hello, server) } }
            },
            sandboxToolPolicyRefusal: { hello, server, toolName, arguments, workdir in
                MCPHost.sandboxToolPolicyRefusal(
                    hello: hello,
                    server: server,
                    toolName: toolName,
                    arguments: arguments,
                    workdir: workdir
                )
            },
            verifyPeerIdentity: true,
            toolResultNotes: .shared,
            statusPreviewRun: { hello in
                guard CantripPaths.defaults.bool(forKey: ModelToolResult.preference),
                      let id = hello.tab.flatMap(UUID.init(uuidString:)), id == ChatSession.cantripHomeID else { return nil }
                return CodeModeHost.onMain {
                    guard let session = CodeModeHost.manager?.managedSession(id: id),
                          session.isStreaming, !session.isPrivate, !session.isLocalPrivate,
                          let route = session.promptRoute, route.tools, !route.restricted,
                          route.backend.rawValue == hello.backend,
                          session.privacyAddedExclusions.servers.isEmpty,
                          let query = session.currentRunPrompt, ModelToolResult.allowsPreview(query) else { return nil }
                    return session.currentRunID
                }
            },
            didReduceStatus: { run, bytes in
                DispatchQueue.main.async {
                    guard let home = CodeModeHost.manager?.managedSession(id: ChatSession.cantripHomeID),
                          home.currentRunID == run, !home.isPrivate, !home.isLocalPrivate,
                          let profiler = home.turnProfiler else { return }
                    profiler.promptEfficiency.statusPreviewBytesSaved = (profiler.promptEfficiency.statusPreviewBytesSaved ?? 0) + bytes
                }
            },
            bitwardenCoordinator: bitwardenCoordinator,
            onSignInProblem: { name, message in
                DispatchQueue.main.async { MainActor.assumeIsolated { MCPServerHub.shared.reportProblem(name, message) } }
            },
            builtIn: { hello, deliver in
                if hello.server == CodeMode.serverName {
                    return CodeModeUpstream(hello: hello, deliver: deliver)
                }
                if hello.server == LSPBridge.serverName {
                    return LSPMCPUpstream(hello: hello, deliver: deliver)
                }
                if hello.server == AgentWindowsMCP.serverName {
                    return AgentWindowsUpstream(hello: hello, deliver: deliver)
                }
                if hello.server == HomeLazyMCP.serverName || hello.server == ConnectorTools.name {
                    return HomeLazyMCPUpstream(hello: hello, deliver: deliver)
                }
                return nil
            })
        let relay = MCPRelay(environment: environment)
        relay.start()
        self.relay = relay
        if let snapshot = MCPRegistry.load() {
            do {
                let written = try MCPMigration.syncIfStale(snapshot)
                if !written.isEmpty { Log.write("mcp: backend configs were from an older build; rewrote \(written.joined(separator: ", "))") }
            } catch {
                Log.write("mcp: couldn't update backend configs: \(error.localizedDescription)")
            }
        }
        Task { await hub.refreshStates() }
        // Refresh sign-ins before they lapse, so they survive days without use.
        timer = Timer.scheduledTimer(withTimeInterval: 10 * 60, repeats: true) { _ in
            Task { @MainActor in await MCPHost.shared.refreshSignIns() }
        }
        Task { await refreshSignIns() }
    }

    func refreshSignIns(_ hub: MCPServerHub = .shared) async {
        let names = hub.snapshot.servers.filter { $0.oauth && $0.connector?.isManaged != true }.map(\.name)
        guard !names.isEmpty else { return }
        let problems = await hub.signIns.refreshExpiring(names)
        for (name, message) in problems { hub.reportProblem(name, message) }
        await hub.refreshStates()
    }

    /// Why a tab or backend can't use a server right now (the relay's answer), or nil.
    static func refusal(_ hello: MCPRelay.Hello, _ server: MCPServer) -> String? {
        if server.connector != nil || server.name == ConnectorTools.name {
            guard let id = hello.tab.flatMap(UUID.init(uuidString:)),
                  !taskRunTabs.contains(id.uuidString),
                  let kind = hello.backend.flatMap(BackendKind.init(rawValue:)),
                  [.copilot, .claudeCode, .antigravity, .codex].contains(kind) else {
                return "Connectors require an attended session."
            }
            if let grant = server.connector {
                guard hello.hostCapability == connectorCapability, !grant.isManaged,
                      grant.endpoint == server.url, MCPServerHub.shared.states[server.name]?.phase == .ready,
                      !MCPServerHub.shared.changingConnectors.contains(server.name) else {
                    return "Use Connectors to access a connected account."
                }
            }
        }
        if !server.enabled { return "\(server.name) is switched off in Cantrip's MCP Servers settings." }
        if let backend = hello.backend, server.disabledBackends.contains(backend) {
            return "\(server.name) is switched off for \(backend) in Cantrip's MCP Servers settings."
        }
        // Only authenticated in-process host Home Spaces/Views calls bypass attended Home chat
        // role scoping; external processes spoofing `backend == "Cantrip views"` are refused.
        if hello.backend == "Cantrip views" {
            if server.name == LSPBridge.serverName {
                return "\(server.name) is only available to coding Project Tabs."
            }
            if server.name == HomeLazyMCP.serverName {
                return "\(server.name) is only available to attended Cantrip Home and Familiar chats."
            }
            guard hello.hostCapability == viewsCapabilityToken else {
                return "\(server.name) requires an authenticated Cantrip host view context."
            }
            return nil
        }
        guard let tab = hello.tab, let tabUUID = UUID(uuidString: tab) else {
            if server.name == HomeLazyMCP.serverName || (server.name != CodeMode.serverName && !server.disabledRoles.isEmpty) {
                return "\(server.name) requires a valid session tab for role-scoped MCP access."
            }
            return nil
        }
        if MCPBackendConfig.tabDisabled(tabUUID).contains(server.name) {
            return "\(server.name) is switched off for this tab."
        }
        // Code mode is open to scheduled tasks: each call a program makes is checked here as the task.
        if taskRunTabs.contains(tab.uppercased()), server.name != CodeMode.serverName,
           !CantripHomeTaskTools.allowedServers.contains(server.name) {
            return "Scheduled tasks don't get \(server.name) (\(CantripHomeTaskTools.serversKey))."
        }
        if !taskRunTabs.contains(tab.uppercased()), server.name != CodeMode.serverName {
            let role = HomeMCPScope.role(forTabID: tabUUID)
            if server.name == HomeLazyMCP.serverName && role != .homeChat {
                return "\(server.name) is only available to attended Cantrip Home and Familiar chats."
            }
            if !server.isEnabled(for: role) {
                return "\(server.name) is switched off for \(role.displayName) in Cantrip's MCP Servers settings."
            }
            if server.name == LSPBridge.serverName,
               let session = LSPMCPHost.sessionManager?.managedSession(id: tabUUID),
               !session.isCodingProjectTab {
                return "\(server.name) is only enabled on coding Project Tabs and worktree child tabs."
            }
        }
        return nil
    }

    /// Fail-closed policy enforcement for direct `tools/call` requests arriving over `mcp-relay.sock`
    /// from an actively sandboxed tab. Sandboxed code may NEVER invoke an MCP tool unless
    /// `AgentPolicyGate` explicitly evaluates it to `.allow` (`.deny`, `.ask`, and `.prompt` are
    /// all refused fail-closed, preventing policy bypass via direct Unix socket calls).
    nonisolated static func sandboxToolPolicyRefusal(
        hello: MCPRelay.Hello,
        server: MCPServer,
        toolName: String,
        arguments: [String: Any],
        workdir: String,
        policy: AgentPolicyDocument? = nil
    ) -> String? {
        let argPaths: [String] = (arguments["path"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.isEmpty ? nil : [$0] } ?? []
        let request = CantripHomeActionRequest(
            kind: .mcp,
            paths: argPaths,
            server: server.name,
            tool: toolName,
            readOnly: server.name == LSPBridge.serverName && LSPBridge.toolNameSet.contains(toolName)
        )
        let tabID = hello.tab.flatMap(UUID.init(uuidString:))
        let context = WorkspaceSandboxRuntimeRegistry.shared.policyContext(for: tabID, workdir: workdir)
        if server.name == LSPBridge.serverName,
           let overlapRefusal = LSPMCPHost.overlappingReadProtectedRule(
               inWorkspace: workdir,
               policy: policy,
               context: context
           ) {
            return overlapRefusal
        }
        let outcome = AgentPolicyGate.decide(
            request,
            guardrail: nil,
            approval: .ask,
            label: "MCP \(server.name)/\(toolName)",
            workdir: workdir,
            policy: policy,
            context: context,
            evaluateHooks: false,
            tab: tabID
        )
        switch outcome {
        case .allow:
            return nil
        case .deny(let reason, _):
            return reason.isEmpty ? "MCP tool \(server.name)/\(toolName) is denied by Cantrip Agent Policy." : reason
        case .ask(let title, _, _, _, _):
            return "MCP tool \(server.name)/\(toolName) requires interactive approval and cannot be called directly from sandboxed code (\(title))."
        case .prompt:
            return "MCP tool \(server.name)/\(toolName) is not explicitly allowed by Cantrip Agent Policy for direct sandboxed relay calls."
        }
    }

    private func alert(_ name: String, _ phase: MCPServerHub.Phase) {
        let id = alertIDs[name] ?? UUID()
        alertIDs[name] = id
        let push = Self.pushText(phase)
        remote?.notifyMCPSignIn(id: id, title: push.title, body: push.body)
        guard postsMacNotifications else { return }
        MacNotices.post(MacNotice(
            id: id.uuidString,
            title: phase == .awaitingApproval ? "Approve the \(name) sign-in"
                : phase == .failed ? "\(name)'s saved credential can't be read"
                : phase == .locked ? "The keychain is locked" : "\(name) needs signing in",
            body: phase == .awaitingApproval
                ? "Approve it in Cantrip's MCP Servers settings or from Cantrip Agent."
                : phase == .failed ? "Save it again in Cantrip."
                : phase == .locked ? "Log in to the Mac so Cantrip can read \(name)'s sign-in."
                : "Open Cantrip's MCP Servers settings to connect it."
        ))
    }

    /// The phone's alert says what to do. No server name: the text passes through Apple.
    static func pushText(_ phase: MCPServerHub.Phase) -> (title: String, body: String) {
        switch phase {
        case .needsSignIn: ("A tool server needs connecting again", "Open MCP Servers in Cantrip Agent and tap Connect.")
        case .locked: ("Your Mac's keychain is locked", "Log in to the Mac so Cantrip can read its tool sign-ins.")
        case .failed: ("A tool server's credential can't be read", "Open MCP Servers in Cantrip Agent to see which one.")
        case .needsLogin: ("An MCP sign-in is waiting for you", "Finish logging in on your Mac's browser.")
        default: ("An MCP sign-in needs your OK", "Open Cantrip Agent to approve it in MCP Servers.")
        }
    }

    /// The alert for `name` is no longer needed (approved, declined, signed in).
    func resolveAlert(_ name: String) {
        guard let id = alertIDs.removeValue(forKey: name) else { return }
        remote?.resolveInputNotification(id)
        MacNotices.remove([id.uuidString])
    }
}

/// Moving the backends' own MCP configs into Cantrip's list, and back.
enum MCPMigration {
    static var copilotConfig: URL { ClaudeSharedMCP.copilotConfig }
    static var claudeConfig: URL { ClaudeSharedMCP.claudeConfig }
    static var managedFile: URL { CantripPaths.cache("mcp/antigravity-managed.json") }

    struct Report: Codable {
        var servers: [String] = []
        var relayed: [String] = []
        var secretsMoved = 0
        var notes: [String] = []
        var written: [String] = []
        var dryRun = true
    }

    struct Problem: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    /// `run` changed some files, then stopped: what it changed, and why it stopped.
    struct Incomplete: LocalizedError {
        var report: Report
        var reason: String
        /// Claude Code servers still in ~/.claude.json as they were, credentials included.
        var claudeUnchanged: [String] = []

        var errorDescription: String? {
            var lines = ["Stopped partway: \(reason)", "Already updated: " + report.written.joined(separator: "; ") + "."]
            if !claudeUnchanged.isEmpty {
                lines.append("Not updated: ~/.claude.json still has its own \(claudeUnchanged.joined(separator: ", ")) (credentials included). "
                             + "Fix that, then run `cantrip mcp migrate --apply` again.")
            }
            return lines.joined(separator: "\n")
        }
    }

    /// The `claude` CLI to run: Settings' path, or `claude` when that's blank (as chats use), found
    /// the way Cantrip finds its CLIs, since a bare name can't be started directly.
    static func claudeExecutable(_ configured: String, locator: ToolLocator = .shared) -> String {
        let trimmed = configured.trimmingCharacters(in: .whitespaces)
        return locator.claude(configured: trimmed) ?? (trimmed.isEmpty ? "claude" : trimmed)
    }

    private static func object(at url: URL) -> [String: Any]? {
        (try? Data(contentsOf: url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Replaces every credential value with a placeholder, for backups kept as files.
    static func redacted(_ servers: [String: Any]) -> [String: Any] {
        var copy = servers
        for (name, value) in servers {
            guard var spec = value as? [String: Any] else { continue }
            for field in ["env", "headers"] {
                guard var values = spec[field] as? [String: String] else { continue }
                for key in values.keys where field == "env" ? MCPRegistry.isSecretEnv(key) : MCPRegistry.isSecretHeader(key) {
                    values[key] = "<in the keychain: cantrip mcp restore>"
                }
                spec[field] = values
            }
            copy[name] = spec
        }
        return copy
    }

    /// Imports both configs (keeping switches already set in Cantrip), moves credentials to the
    /// keychain, keeps redacted backups, and rewrites the backends' configs from the list. Throws
    /// `Incomplete` when it stops after changing something.
    @discardableResult
    static func run(dryRun: Bool, secrets: MCPSecrets.Store = .keychain, claudePath: String = AppSettings.shared.claudePath,
                    locator: ToolLocator = .shared, now: Date = Date(),
                    access: ([MCPServer]) -> [String: MCPOAuth.Access] = { MCPOAuth.detectAccessWaiting($0) }) throws -> Report {
        let copilot = object(at: copilotConfig), claude = object(at: claudeConfig)
        let imported = MCPRegistry.importConfigs(copilot: copilot, claude: claude)
        let previous = MCPRegistry.load()
        var servers = imported.servers
        var unasked: [MCPServer] = []
        for index in servers.indices {
            // A server already in the list keeps its switches; relay entries re-import as themselves.
            let known = previous?.servers.first(where: { $0.name == servers[index].name })
            if let known {
                if servers[index].command == MCPBackendConfig.relayScript || servers[index].args.first == known.name {
                    servers[index] = known
                    continue
                }
                servers[index].enabled = known.enabled
                servers[index].disabledBackends = known.disabledBackends
            }
            // A remote server without a credential of its own is asked whether it needs a sign-in,
            // unless it's already in the list at that address.
            guard servers[index].isRemote, servers[index].secretHeaders.isEmpty else { continue }
            if let known, known.url == servers[index].url, known.secretHeaders.isEmpty {
                servers[index].oauth = known.oauth
            } else {
                unasked.append(servers[index])
            }
        }
        var accessNotes: [String] = []
        for (name, found) in (unasked.isEmpty ? [:] : access(unasked)).sorted(by: { $0.key < $1.key }) {
            guard let index = servers.firstIndex(where: { $0.name == name }) else { continue }
            switch found {
            case .open:
                servers[index].oauth = false
                accessNotes.append("\(name) answers without signing in, so it needs no sign-in.")
            case .oauth:
                servers[index].oauth = true
                accessNotes.append("\(name) signs in with OAuth: `cantrip mcp connect \(name)` (or Connect in Settings).")
            case .unknown(let why):
                servers[index].oauth = true
                accessNotes.append("\(name): couldn't tell whether it needs a sign-in (\(why)), so it's set to sign in with OAuth; Connect checks again.")
            }
        }
        for known in previous?.servers ?? [] where !servers.contains(where: { $0.name == known.name }) { servers.append(known) }
        servers = MCPBackendConfig.droppingExportAliases(servers)
        servers.sort { $0.name < $1.name }
        var report = Report(servers: servers.map(\.name), relayed: servers.filter(\.isRelayed).map(\.name),
                            secretsMoved: imported.secrets.count, notes: imported.notes + accessNotes, dryRun: dryRun)
        let snapshot = MCPRegistry.Snapshot(servers: servers, importedAt: previous?.importedAt ?? now)
        let claudeServers = claude?["mcpServers"] as? [String: Any] ?? [:]
        let claudeNames = claudeServers.keys.sorted().filter { name in snapshot.servers.contains { $0.name == name } }
        // Claude Code's servers are rewritten through its CLI, last: check it runs before changing anything.
        let claudeCLI = claudeExecutable(claudePath, locator: locator)
        if !claudeNames.isEmpty, !(claudeCLI.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: claudeCLI)) {
            let problem = "Cantrip can't run Claude Code's CLI (\(claudeCLI)) to update ~/.claude.json. "
                + "Set its path in Cantrip's settings (Claude Code) or install it, then run this again."
            guard dryRun else { throw Problem(problem) }
            report.notes.append(problem)
        }
        guard !dryRun else { return report }

        var claudeDone = 0
        do {
            // Credentials first: nothing changes if the keychain refuses.
            for (account, value) in imported.secrets { try secrets.set(value, for: account) }
            let stamp = ISODate.localDay(now).replacingOccurrences(of: "-", with: "")
            if let copilot, previous?.importedAt == nil {
                // The file exactly as it was, so restoring gives it back byte for byte.
                try secrets.write(MCPSecrets.backupAccount("copilot-mcp-config.json"), try Data(contentsOf: copilotConfig))
                var safe = copilot
                safe["mcpServers"] = redacted(copilot["mcpServers"] as? [String: Any] ?? [:])
                try PrivateFile.write(try JSONSerialization.data(withJSONObject: safe, options: [.prettyPrinted, .sortedKeys]),
                                      to: copilotConfig.appendingPathExtension("pre-cantrip-\(stamp)"))
            }
            if !claudeServers.isEmpty, previous?.importedAt == nil {
                try secrets.write(MCPSecrets.backupAccount("claude-mcpServers.json"), try JSONSerialization.data(withJSONObject: claudeServers))
                try PrivateFile.write(try JSONSerialization.data(withJSONObject: redacted(claudeServers), options: [.prettyPrinted, .sortedKeys]),
                                      to: CantripPaths.cache("mcp/claude-mcpServers.pre-cantrip-\(stamp).json"))
            }
            try MCPRegistry.save(snapshot)
            report.written.append("Cantrip's MCP list")
            try sync(snapshot, into: &report.written)
            // Claude Code's own servers become relay entries (no credentials left in ~/.claude.json).
            for name in claudeNames {
                guard let server = snapshot.servers.first(where: { $0.name == name }) else { continue }
                var entry = MCPBackendConfig.command(server, backend: .claudeCode)
                entry["type"] = "stdio"
                let json = String(decoding: try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]), as: UTF8.self)
                let exported = MCPBackendConfig.exportName(name)
                for old in Set([name, exported]) {
                    _ = try? ProcessRunner.run(claudeCLI, ["mcp", "remove", "-s", "user", old], errorOutput: .discard, timeout: 30)
                }
                let added: ProcessRunner.Result
                do {
                    added = try ProcessRunner.run(claudeCLI, ["mcp", "add-json", "-s", "user", exported, json], timeout: 30)
                } catch {
                    throw Problem("couldn't run Claude Code's CLI (\(claudeCLI)): \(error.localizedDescription)")
                }
                claudeDone += 1
                guard added.succeeded else {
                    report.notes.append("Claude Code: couldn't update \(name): \(added.errorText.isEmpty ? added.text : added.errorText)")
                    continue
                }
                report.written.append("~/.claude.json: \(exported)")
            }
        } catch {
            guard !report.written.isEmpty else { throw error }
            Log.write("mcp: migration stopped partway: \(error.localizedDescription)")
            throw Incomplete(report: report, reason: error.localizedDescription, claudeUnchanged: Array(claudeNames.dropFirst(claudeDone)))
        }
        Log.write("mcp: migrated \(servers.count) servers (\(imported.secrets.count) credentials to the keychain)")
        return report
    }

    /// Writes Copilot's and Antigravity's configs from the list. Returns what it wrote.
    @discardableResult
    static func sync(_ snapshot: MCPRegistry.Snapshot) throws -> [String] {
        var written: [String] = []
        try sync(snapshot, into: &written)
        return written
    }

    /// `sync` when Copilot's entries aren't what this build writes: `sync` otherwise runs only when
    /// the list or code mode changes, so a build that changes how entries start (the native relay,
    /// Python servers behind `mcp-on-demand`) left sessions on the old commands until then.
    @discardableResult
    static func syncIfStale(_ snapshot: MCPRegistry.Snapshot) throws -> [String] {
        guard snapshot.importedAt != nil else { return [] }
        let current = object(at: copilotConfig)?["mcpServers"] as? NSDictionary
        let wanted = MCPBackendConfig.copilot(snapshot)["mcpServers"] as? NSDictionary
        guard current != wanted else { return [] }
        return try sync(snapshot)
    }

    /// `sync`, adding each file to `written` as it's written (so a failure partway still says what changed).
    static func sync(_ snapshot: MCPRegistry.Snapshot, into written: inout [String]) throws {
        guard snapshot.importedAt != nil else { return }
        var copilot = object(at: copilotConfig) ?? [:]
        copilot["mcpServers"] = MCPBackendConfig.copilot(snapshot)["mcpServers"]
        try PrivateFile.write(try JSONSerialization.data(withJSONObject: copilot, options: [.prettyPrinted, .sortedKeys]), to: copilotConfig)
        written.append("~/.copilot/mcp-config.json")
        let managed = Set((try? JSONDecoder().decode([String].self, from: Data(contentsOf: managedFile))) ?? [])
        let antigravity = MCPBackendConfig.antigravity(existing: object(at: MCPBackendConfig.antigravityFile),
                                                       snapshot: snapshot, managed: managed)
        try PrivateFile.write(try JSONSerialization.data(withJSONObject: antigravity.config, options: [.prettyPrinted, .sortedKeys]),
                              to: MCPBackendConfig.antigravityFile)
        written.append("~/.gemini/config/mcp_config.json")
        try PrivateFile.write(try JSONEncoder().encode(antigravity.managed.sorted()), to: managedFile)
    }

    /// Puts the backends' original configs back (credentials included), from the keychain.
    static func restore(secrets: MCPSecrets.Store = .keychain, claudePath: String = AppSettings.shared.claudePath,
                        locator: ToolLocator = .shared) throws -> [String] {
        let claudeCLI = claudeExecutable(claudePath, locator: locator)
        var restored: [String] = []
        if let data = try secrets.read(MCPSecrets.backupAccount("copilot-mcp-config.json")) {
            try PrivateFile.write(data, to: copilotConfig)
            restored.append("~/.copilot/mcp-config.json")
        }
        if let data = try secrets.read(MCPSecrets.backupAccount("claude-mcpServers.json")),
           let servers = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for (name, spec) in servers.sorted(by: { $0.key < $1.key }) {
                let json = String(decoding: try JSONSerialization.data(withJSONObject: spec), as: UTF8.self)
                _ = try? ProcessRunner.run(claudeCLI, ["mcp", "remove", "-s", "user", name], errorOutput: .discard, timeout: 30)
                _ = try ProcessRunner.run(claudeCLI, ["mcp", "add-json", "-s", "user", name, json], timeout: 30)
            }
            restored.append("~/.claude.json (\(servers.count) servers)")
        }
        if var snapshot = MCPRegistry.load() {
            snapshot.importedAt = nil
            try MCPRegistry.save(snapshot)
        }
        return restored
    }
}
