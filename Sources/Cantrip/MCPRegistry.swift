import Foundation
import LocalAuthentication
import Security

/// Cantrip's own list of MCP servers, shared by every backend. Copilot's and Claude Code's
/// configs are imported once; from then on Cantrip writes each backend's config from this list.
/// Nothing secret is stored here: header and environment values that are credentials, and OAuth
/// sign-ins, live in the Keychain (`MCPSecrets`), and servers that need them reach backends
/// through Cantrip's relay (`MCPRelay`).
struct MCPServer: Codable, Equatable, Identifiable {
    var id: String { name }
    var name: String
    /// A local server's command; nil for a remote one.
    var command: String?
    var args: [String] = []
    /// Environment values that aren't secret.
    var env: [String: String] = [:]
    /// Environment keys whose values are in the Keychain.
    var secretEnv: [String] = []
    var cwd: String?
    /// A remote (streamable HTTP) server's address.
    var url: String?
    var headers: [String: String] = [:]
    /// Header names whose values are in the Keychain.
    var secretHeaders: [String] = []
    /// Signs in with OAuth, through Cantrip.
    var oauth = false
    /// Tools the models may use; nil means all.
    var tools: [String]?
    /// Where it was imported from: "copilot", "claude" or "cantrip".
    var source = "cantrip"
    var enabled = true
    /// Backends (BackendKind raw values) that don't get it.
    var disabledBackends: [String] = []
    /// Per-role overrides (`MCPRole.rawValue` -> enabled), overriding `HomeMCPScope` built-in defaults.
    var roleOverrides: [String: Bool] = [:]
    var connector: ConnectorGrant?
    /// Overrides which servers run once per session on their own device (`MCPShared`); nil decides by name.
    var perSession: Bool?
    /// Installed on the cluster's main device only: calls go there, and nothing of it is here.
    var servedByHead = false

    var isRemote: Bool { url != nil }
    var hasToolLimit: Bool { tools.map { !$0.contains("*") } ?? false }
    /// Reaches backends through Cantrip's relay: it signs in, adds secrets, limits tools, or uses
    /// Cantrip-native Bitwarden auto-unlock.
    var isRelayed: Bool {
        isRemote || servedByHead || !secretEnv.isEmpty || !secretHeaders.isEmpty || hasToolLimit
            || BitwardenAutoUnlock.isBitwardenServer(name: name, isRemote: isRemote)
    }

    func isEnabled(for backend: String) -> Bool { enabled && !disabledBackends.contains(backend) }
    func isEnabled(for role: MCPRole) -> Bool { HomeMCPScope.isEnabled(server: self, for: role) }
    var disabledRoles: [String] { HomeMCPScope.disabledRoles(for: self) }

    init(
        name: String,
        command: String? = nil,
        args: [String] = [],
        env: [String: String] = [:],
        secretEnv: [String] = [],
        cwd: String? = nil,
        url: String? = nil,
        headers: [String: String] = [:],
        secretHeaders: [String] = [],
        oauth: Bool = false,
        tools: [String]? = nil,
        source: String = "cantrip",
        enabled: Bool = true,
        disabledBackends: [String] = [],
        roleOverrides: [String: Bool] = [:]
    ) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.secretEnv = secretEnv
        self.cwd = cwd
        self.url = url
        self.headers = headers
        self.secretHeaders = secretHeaders
        self.oauth = oauth
        self.tools = tools
        self.source = source
        self.enabled = enabled
        self.disabledBackends = disabledBackends
        self.roleOverrides = roleOverrides
    }

    enum CodingKeys: String, CodingKey {
        case name, command, args, env, secretEnv, cwd, url, headers, secretHeaders
        case oauth, tools, source, enabled, disabledBackends, roleOverrides
        case connector, perSession, servedByHead
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        secretEnv = try c.decodeIfPresent([String].self, forKey: .secretEnv) ?? []
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        headers = try c.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        secretHeaders = try c.decodeIfPresent([String].self, forKey: .secretHeaders) ?? []
        oauth = try c.decodeIfPresent(Bool.self, forKey: .oauth) ?? false
        tools = try c.decodeIfPresent([String].self, forKey: .tools)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "cantrip"
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        disabledBackends = try c.decodeIfPresent([String].self, forKey: .disabledBackends) ?? []
        roleOverrides = try c.decodeIfPresent([String: Bool].self, forKey: .roleOverrides) ?? [:]
        connector = try c.decodeIfPresent(ConnectorGrant.self, forKey: .connector)
        perSession = try c.decodeIfPresent(Bool.self, forKey: .perSession)
        servedByHead = try c.decodeIfPresent(Bool.self, forKey: .servedByHead) ?? false
    }
}

/// Where a server's credentials go: Keychain items under one service, never files.
enum MCPSecrets {
    static let service = "Cantrip MCP"

    enum Failure: LocalizedError, Equatable {
        /// The login keychain itself is locked.
        case locked
        /// The keychain is unlocked, but macOS refuses Cantrip this one item: it was saved by a build
        /// signed with another certificate, and its access list still names that one.
        case unreadable(account: String, status: OSStatus)
        case status(OSStatus)

        var errorDescription: String? {
            switch self {
            case .locked:
                return "The login keychain is locked, so Cantrip can't read MCP sign-ins. Unlock it (log in to the Mac) and try again."
            case .unreadable(let account, let status):
                let parts = account.split(separator: "/", omittingEmptySubsequences: false)
                let server = parts.first.map(String.init) ?? account
                let signIn = parts.count == 2 && ["oauth", "client"].contains(String(parts[1]))
                return signIn
                    ? "The saved sign-in for \(server) couldn't be read (keychain error \(status)); the keychain itself is unlocked. "
                        + "Connect again and Cantrip replaces it."
                    : "The saved credential for \(server) couldn't be read (keychain error \(status)); the keychain itself is unlocked. "
                        + "Save it again and Cantrip replaces it."
            case .status(let status):
                let text = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
                return "Cantrip couldn't use the keychain for MCP sign-ins: \(text)"
            }
        }

        var isUnreadable: Bool { if case .unreadable = self { true } else { false } }
    }

    /// Reads and writes secrets; tests use an in-memory one.
    struct Store {
        var read: (_ account: String) throws -> Data?
        var write: (_ account: String, _ value: Data) throws -> Void
        var delete: (_ account: String) throws -> Void

        func string(_ account: String) throws -> String? {
            try read(account).flatMap { String(data: $0, encoding: .utf8) }
        }

        func set(_ value: String, for account: String) throws { try write(account, Data(value.utf8)) }

        static let keychain = Store(Keychain())

        init(_ keychain: Keychain) {
            self.init(read: keychain.load, write: keychain.save, delete: keychain.remove)
        }

        init(read: @escaping (String) throws -> Data?, write: @escaping (String, Data) throws -> Void,
             delete: @escaping (String) throws -> Void) {
            self.read = read
            self.write = write
            self.delete = delete
        }

        static func memory() -> Store {
            final class Box: @unchecked Sendable { var items: [String: Data] = [:]; let lock = NSLock() }
            let box = Box()
            return Store(read: { account in box.lock.withLock { box.items[account] } },
                         write: { account, value in box.lock.withLock { box.items[account] = value } },
                         delete: { account in _ = box.lock.withLock { box.items.removeValue(forKey: account) } })
        }
    }

    /// Account names: "<server>/env/<KEY>", "<server>/header/<Name>", "<server>/oauth".
    static func envAccount(_ server: String, _ key: String) -> String { "\(server)/env/\(key)" }
    static func headerAccount(_ server: String, _ name: String) -> String { "\(server)/header/\(name.lowercased())" }
    static func oauthAccount(_ server: String) -> String { "\(server)/oauth" }
    /// The client Cantrip registered with a server's sign-in server, kept between sign-ins.
    static func clientAccount(_ server: String) -> String { "\(server)/client" }
    static func backupAccount(_ file: String) -> String { "backup/\(file)" }

    private static func invalidatePool(for account: String) {
        guard !account.hasPrefix("backup/"),
              let slash = account.firstIndex(of: "/"),
              slash > account.startIndex else { return }
        HomeRelayPool.shared.invalidate(server: String(account[..<slash]))
    }

    /// The items of one service in one keychain. Never shows a keychain prompt: a background relay
    /// has nobody to answer it, so what macOS refuses fails visibly instead.
    struct Keychain {
        var service = MCPSecrets.service
        /// A keychain file of a test's own; nil is the login keychain.
        var file: SecKeychain?

        private func query(_ account: String, _ context: LAContext? = nil) -> [String: Any] {
            var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: service,
                                        kSecAttrAccount as String: account]
            if let file { query[kSecMatchSearchList as String] = [file] as CFArray }
            if let context { query[kSecUseAuthenticationContext as String] = context }
            return query
        }

        private func withoutPrompt<Value>(_ body: (LAContext) throws -> Value) rethrows -> Value {
            let context = LAContext()
            context.interactionNotAllowed = true
            defer { context.invalidate() }
            return try body(context)
        }

        func load(_ account: String) throws -> Data? {
            try withoutPrompt { context in
                var query = query(account, context)
                query[kSecReturnData as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: AnyObject?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if status == errSecItemNotFound { return nil }
                guard status == errSecSuccess else { throw failure(status, account, "read") }
                return result as? Data
            }
        }

        func save(_ account: String, _ value: Data) throws {
            defer { MCPSecrets.invalidatePool(for: account) }
            let attributes: [String: Any] = [kSecValueData as String: value,
                                             kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            let update = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
            if update == errSecSuccess {
                // macOS updates an item it won't let Cantrip read, and it stays unreadable.
                do { _ = try load(account); return } catch let failure as Failure where failure.isUnreadable {}
                try discard(account)
            } else if update != errSecItemNotFound {
                let failure = failure(update, account, "update")
                guard failure.isUnreadable else { throw failure }
                try discard(account)
            }
            var item: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                       kSecAttrService as String: service, kSecAttrAccount as String: account]
            if let file { item[kSecUseKeychain as String] = file }
            for (key, value) in attributes { item[key] = value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else { throw failure(added, account, "add") }
        }

        func remove(_ account: String) throws {
            defer { MCPSecrets.invalidatePool(for: account) }
            let status = SecItemDelete(query(account) as CFDictionary)
            if status == errSecSuccess || status == errSecItemNotFound { return }
            guard isUnlocked != false else { throw failure(status, account, "delete") }
            try discard(account)
        }

        /// Deletes one item another build saved. macOS refuses that by query (-25244) but not by
        /// reference, which needs neither the secret nor a prompt.
        private func discard(_ account: String) throws {
            try withoutPrompt { context in
                var query = query(account, context)
                query[kSecReturnRef as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var result: AnyObject?
                let found = SecItemCopyMatching(query as CFDictionary, &result)
                if found == errSecItemNotFound { return }
                guard found == errSecSuccess, let result, CFGetTypeID(result) == SecKeychainItemGetTypeID() else {
                    throw failure(found, account, "find")
                }
                let deleted = SecKeychainItemDelete(result as! SecKeychainItem)
                guard deleted == errSecSuccess || deleted == errSecItemNotFound else { throw failure(deleted, account, "delete") }
                Log.write("mcp: \(account): removed the saved item macOS wouldn't let Cantrip read")
            }
        }

        /// nil when macOS doesn't say.
        private var isUnlocked: Bool? {
            var keychain = file
            if keychain == nil, SecKeychainCopyDefault(&keychain) != errSecSuccess { return nil }
            var status: SecKeychainStatus = 0
            guard SecKeychainGetStatus(keychain, &status) == errSecSuccess else { return nil }
            return status & kSecUnlockStateStatus != 0
        }

        /// macOS answers -25293 both for a locked keychain and for one item it refuses, so the
        /// status alone can't name the cause: the keychain's own lock state does.
        private func failure(_ status: OSStatus, _ account: String, _ step: String) -> Failure {
            guard status == errSecInteractionNotAllowed || status == errSecAuthFailed else { return .status(status) }
            let unlocked = isUnlocked ?? (status == errSecAuthFailed)
            Log.write("mcp: \(account): keychain \(step) refused, status \(status), keychain \(unlocked ? "unlocked" : "locked")")
            return unlocked ? .unreadable(account: account, status: status) : .locked
        }
    }
}

enum MCPRegistry {
    static var file: URL {
        ProcessInfo.processInfo.environment["CANTRIP_MCP_REGISTRY"].map { URL(fileURLWithPath: $0) }
            ?? CantripPaths.cache("mcp/servers.json")
    }

    struct Snapshot: Codable, Equatable {
        var servers: [MCPServer] = []
        /// When the backends' configs were imported; nil until then.
        var importedAt: Date?
    }

    static func load(from url: URL = file) -> Snapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard var snapshot = (try? Data(contentsOf: url)).flatMap({ try? decoder.decode(Snapshot.self, from: $0) }) else { return nil }
        snapshot.servers = droppingCantripRelayEntries(snapshot.servers)
        return snapshot
    }

    /// Whether `command` is Cantrip's own relay (`cantrip-mcp-relay` or `cantrip-mcp`).
    static func isCantripRelayCommand(_ command: String?) -> Bool {
        guard let command else { return false }
        return ["cantrip-mcp-relay", "cantrip-mcp"].contains((command as NSString).lastPathComponent)
    }

    /// Drops entries that only run Cantrip's relay: a backend config read back (from an import made
    /// before built-in names were skipped) holds them with that backend's `--backend` baked in
    /// (`cantrip_code … --backend Copilot`), which the relay refuses from every other backend.
    /// Cantrip writes those entries itself from the real server, so none is lost.
    static func droppingCantripRelayEntries(_ servers: [MCPServer]) -> [MCPServer] {
        servers.filter { !isCantripRelayCommand($0.command) }
    }

    static func save(_ snapshot: Snapshot, to url: URL = file) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try PrivateFile.write(try encoder.encode(snapshot), to: url)
    }

    // MARK: - Import

    /// Environment keys and headers that hold credentials.
    static func isSecretEnv(_ key: String) -> Bool {
        let upper = key.uppercased()
        guard !["PATH", "HOME", "NODE_PATH", "PYTHONPATH"].contains(upper), !upper.hasSuffix("_PATH"),
              !upper.hasSuffix("_URL"), !upper.hasSuffix("_HOST"), !upper.hasSuffix("_PORT") else { return false }
        return ["TOKEN", "SECRET", "KEY", "PASSWORD", "PASSWD", "AUTH", "CREDENTIAL", "COOKIE", "SESSION"]
            .contains { upper.contains($0) }
    }

    static func isSecretHeader(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["authorization", "cookie", "proxy-authorization"].contains(lower)
            || ["token", "key", "secret", "auth", "session"].contains { lower.contains($0) }
    }

    struct Imported: Equatable {
        var servers: [MCPServer] = []
        /// Keychain account → value, for every credential found.
        var secrets: [String: String] = [:]
        /// Notes for the import report ("notion: kept Copilot's; Claude's NOTION_TOKEN saved").
        var notes: [String] = []
    }

    /// One config's `mcpServers` in Cantrip's form, credentials split off.
    static func parse(_ servers: [String: [String: Any]], source: String) -> Imported {
        var imported = Imported()
        for (name, spec) in servers.sorted(by: { $0.key < $1.key }) {
            let type = (spec["type"] as? String ?? (spec["url"] != nil ? "http" : "stdio")).lowercased()
            var server = MCPServer(name: name, source: source)
            if ["http", "sse", "streamable-http", "streamablehttp"].contains(type) {
                guard let url = spec["url"] as? String, !url.isEmpty else { continue }
                server.url = url
                for (header, value) in spec["headers"] as? [String: String] ?? [:] {
                    if isSecretHeader(header) {
                        server.secretHeaders.append(header)
                        imported.secrets[MCPSecrets.headerAccount(name, header)] = value
                    } else {
                        server.headers[header] = value
                    }
                }
                // A remote server with no credential of its own signs in with OAuth, until it's
                // asked (`MCPMigration.run` probes it; Connect asks again).
                server.oauth = server.secretHeaders.isEmpty
            } else {
                guard let command = spec["command"] as? String, !command.isEmpty, !isCantripRelayCommand(command) else { continue }
                server.command = command
                server.args = spec["args"] as? [String] ?? []
                server.cwd = spec["cwd"] as? String
            }
            for (key, value) in spec["env"] as? [String: String] ?? [:] {
                if isSecretEnv(key) {
                    server.secretEnv.append(key)
                    imported.secrets[MCPSecrets.envAccount(name, key)] = value
                } else {
                    server.env[key] = value
                }
            }
            server.secretEnv.sort()
            server.secretHeaders.sort()
            if let tools = spec["tools"] as? [String], !tools.contains("*") { server.tools = tools }
            imported.servers.append(server)
        }
        return imported
    }

    /// Copilot's servers first, then Claude Code's. On a name both define differently, the one
    /// without credentials in its config wins; the other's credentials are still kept (for
    /// `cantrip mcp restore`).
    static func importConfigs(copilot: [String: Any]?, claude: [String: Any]?) -> Imported {
        let builtInVirtualNames: Set<String> = [CodeMode.serverName, LSPBridge.serverName, HomeLazyMCP.serverName, ConnectorTools.name,
                                                AgentWindowsMCP.serverName]
        func servers(_ object: [String: Any]?) -> [String: [String: Any]] {
            let raw = (object?["mcpServers"] ?? object?["servers"]) as? [String: [String: Any]] ?? [:]
            return raw.filter { !builtInVirtualNames.contains($0.key) }
        }
        var result = parse(servers(copilot), source: "copilot")
        let fromClaude = parse(servers(claude), source: "claude")
        result.secrets.merge(fromClaude.secrets) { current, _ in current }
        for server in fromClaude.servers {
            guard let index = result.servers.firstIndex(where: { $0.name == server.name }) else {
                result.servers.append(server)
                continue
            }
            let existing = result.servers[index]
            let same = existing.command == server.command && existing.args == server.args && existing.url == server.url
            if same {
                result.servers[index].source = "copilot+claude"
                continue
            }
            let claudeHasSecrets = !(server.secretEnv.isEmpty && server.secretHeaders.isEmpty)
            let copilotHasSecrets = !(existing.secretEnv.isEmpty && existing.secretHeaders.isEmpty)
            if claudeHasSecrets && !copilotHasSecrets || !claudeHasSecrets {
                result.notes.append("\(server.name): kept Copilot's definition"
                    + (claudeHasSecrets ? "; Claude Code's credentials are saved in the keychain." : " over Claude Code's."))
            } else {
                // Both carry credentials: Claude's version stays available under its own name.
                var renamed = server
                renamed.name = server.name + "-claude"
                for key in server.secretEnv {
                    result.secrets[MCPSecrets.envAccount(renamed.name, key)] = fromClaude.secrets[MCPSecrets.envAccount(server.name, key)]
                }
                for header in server.secretHeaders {
                    result.secrets[MCPSecrets.headerAccount(renamed.name, header)] = fromClaude.secrets[MCPSecrets.headerAccount(server.name, header)]
                }
                result.servers.append(renamed)
                result.notes.append("\(server.name): both had credentials; Claude Code's is now \(renamed.name).")
            }
        }
        result.servers.sort { $0.name < $1.name }
        return result
    }
}
