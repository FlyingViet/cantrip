import Foundation
#if canImport(CantripCluster)
import CantripCluster
#endif

/// The three configurations that can make code run and so travel only as signed bundles (design
/// sections 19.2 and 19.6): the agent policy, tool servers and skills. The signed setting carries
/// a bundle's digest; the bundle itself is a blob in the kernel.
///
/// What never leaves the founding Mac: names and private terms in the policy, servers that read
/// private data, anything that looks like a credential, and skills holding one.
struct ClusterBundles {
    static let policyKey = "agentPolicy", mcpKey = "mcp.servers", skillsKey = "skills.library", servicesKey = "services.registry"
    static let labels = [policyKey: "Agent policy", mcpKey: "Tool servers", skillsKey: "Skills", servicesKey: "Services"]
    static let maximumSkillBytes = 2_000_000

    var policy: AgentPolicyStore = .shared
    var mcpFile: URL = (CantripPaths.xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent(".config/cantrip/mcp.json")
    /// Cantrip's own server list, which every backend shares; `mcpFile` only serves local models.
    var registry: () -> [MCPServer] = { MCPRegistry.load()?.servers ?? [] }
    /// Replaces the servers named first with the ones given.
    var saveRegistry: (Set<String>, [MCPServer]) throws -> Void = { old, new in
        func save() throws {
            try MainActor.assumeIsolated {
                try MCPServerHub.shared.update { $0.servers = ($0.servers.filter { !old.contains($0.name) } + new).sorted { $0.name < $1.name } }
            }
        }
        if Thread.isMainThread { try save() } else { try DispatchQueue.main.sync { try save() } }
    }
    /// Whether a server that signs in with OAuth is signed in on this Mac.
    var signedIn: (String) -> Bool = { name in
        func ready() -> Bool { MainActor.assumeIsolated { MCPServerHub.shared.states[name]?.phase == .ready } }
        return Thread.isMainThread ? ready() : DispatchQueue.main.sync { ready() }
    }
    /// Private servers that the owner shares inside this cluster (`cantrip cluster share-tools`).
    var sharedPrivate: () -> [String] = {
        #if canImport(CantripCluster)
        ClusterHost.shared.withKernel { $0.sharedPrivateServers } ?? []
        #else
        []
        #endif
    }
    var skills = SkillsLibrary()
    /// The services as the owner drafted them here (`cantrip cluster service`).
    var servicesFile: URL = (CantripPaths.xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
        .appendingPathComponent(".config/cantrip/services.json")
    /// This device's own copy of the tool server launcher, and its home folder.
    var launcher: () -> String = { CantripInstall.script("mcp-on-demand") }
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    /// Whether a server's command runs on this Mac.
    var hasCommand: (String) -> Bool = { command in
        if command.hasPrefix("/") { return FileManager.default.isExecutableFile(atPath: command) }
        return ProcessRunner.output("/bin/zsh", ["-l", "-c", "command -v \"$0\"", command], timeout: 10)?.isEmpty == false
    }

    static func text(_ object: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    static func object(_ text: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] }

    // MARK: What this Mac offers

    /// Rules, folder overrides and the privacy gate's switches. The owner's names, private terms,
    /// private paths, import records and this Mac's own classifier stay here.
    func policyBody() -> String? {
        guard policy.exists else { return nil }
        let own = policy.current()
        var shared = AgentPolicyDocument(rules: own.rules, projects: own.projects)
        shared.enabled = own.enabled
        shared.privacyGate = own.privacyGate
        shared.privacyGate.ownerNames = []
        shared.privacyGate.contentRouting.privatePaths = [:]
        shared.privacyGate.classifier = PrivacyClassifierSettings()
        shared.privacyGate.tasks = [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(shared)).map { String(decoding: $0, as: UTF8.self) }
    }

    struct Servers {
        var definitions: [String: [String: Any]] = [:]
        /// Sealed-store name → value, for each credential replaced by a reference.
        var credentials: [String: String] = [:]
        /// Servers that stay on this Mac, and why.
        var withheld: [String: String] = [:]
    }

    static func secretName(server: String, key: String) -> String {
        "mcp.\(server).\(key)".replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "-", options: .regularExpression)
    }

    /// The shared list, then any local-model server it doesn't have. Credentials of the shared list
    /// are already in the Keychain: they stay there unread, and only their names travel.
    /// A build without the cluster has no device to offer one to, so it offers none.
    func servers() -> Servers {
        #if canImport(CantripCluster)
        var out = Servers()
        // One the owner shares inside the cluster is offered from here, never copied: only its name leaves.
        let shares = sharedPrivate(), privateServers = TabPin.withheld(policy.current().privacyGate).subtracting(shares).union(ClusterKernel.neverShared)
        let shared = registry().filter { $0.enabled && !$0.servedByHead && $0.connector == nil && !MCPRegistry.isCantripRelayCommand($0.command) }
        for server in shared {
            let served = !MCPShared.staysPerDevice(server)
            offer(server, served ? privateServers : privateServers.union(shares), &out, served: served)
        }
        guard let object = (try? Data(contentsOf: mcpFile)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any],
              let all = (object["mcpServers"] ?? object["servers"]) as? [String: [String: Any]] else { return out }
        let known = Set(shared.map(\.name))
        let imported = MCPRegistry.parse(all.filter { !known.contains($0.key) }, source: "cluster")
        for server in imported.servers where offer(server, privateServers.union(shares), &out) {
            for key in server.secretEnv { out.credentials[Self.secretName(server: server.name, key: key)] = imported.secrets[MCPSecrets.envAccount(server.name, key)] }
            for name in server.secretHeaders { out.credentials[Self.secretName(server: server.name, key: name)] = imported.secrets[MCPSecrets.headerAccount(server.name, name)] }
        }
        return out
        #else
        return Servers()
        #endif
    }

    @discardableResult
    private func offer(_ server: MCPServer, _ privateServers: Set<String>, _ out: inout Servers, served: Bool = false) -> Bool {
        let name = server.name
        guard !privateServers.contains(name.lowercased()) else {
            out.withheld[name] = "reads private data"
            return false
        }
        // A credential in an argument, an address or a plain value can't be replaced by a reference,
        // so the server stays here.
        guard !Self.exposesCredential(server) else {
            out.withheld[name] = "has a credential in its arguments"
            return false
        }
        if served { // Nothing of it leaves but its name and the tools it may offer (`ClusterTools`).
            out.definitions[name] = ["head": true].merging(server.tools.map { ["tools": $0] } ?? [:]) { a, _ in a }
            return true
        }
        var definition: [String: Any] = [:]
        if let command = server.command { definition["command"] = command; definition["args"] = server.args }
        definition["cwd"] = server.cwd
        definition["url"] = server.url
        if !server.env.isEmpty { definition["env"] = server.env }
        if !server.headers.isEmpty { definition["headers"] = server.headers }
        func references(_ keys: [String]) -> [String: String] { Dictionary(keys.map { ($0, Self.secretName(server: name, key: $0)) }) { a, _ in a } }
        if !server.secretEnv.isEmpty { definition["secretEnv"] = references(server.secretEnv) }
        if !server.secretHeaders.isEmpty { definition["secretHeaders"] = references(server.secretHeaders) }
        if server.oauth { definition["oauth"] = true }
        definition["tools"] = server.tools
        out.definitions[name] = definition
        return true
    }

    static func exposesCredential(_ server: MCPServer) -> Bool {
        let values = (server.env.merging(server.headers) { a, _ in a }).map { "\($0.key)=\($0.value)" }
        let line = ([server.command, server.url].compactMap { $0 } + server.args + values).joined(separator: "\n")
        return !SecretScan.scan(text: line, file: server.name).isEmpty || passesCredential(server.args) || carriesCredential(server.url)
    }

    /// A user name, password or secret-looking query value in an address.
    static func carriesCredential(_ url: String?) -> Bool {
        guard let url else { return false }
        guard let parts = URLComponents(string: url) else { return true }
        return parts.user != nil || parts.password != nil || (parts.queryItems ?? []).contains { MCPRegistry.isSecretEnv($0.name) }
    }

    /// `--api-key VALUE` or `--token=VALUE`, whatever VALUE looks like.
    static func passesCredential(_ args: [String]) -> Bool {
        for (i, arg) in args.enumerated() where arg.hasPrefix("-") {
            let parts = arg.drop { $0 == "-" }.split(separator: "=", maxSplits: 1).map(String.init)
            guard let flag = parts.first, MCPRegistry.isSecretEnv(flag.replacingOccurrences(of: "-", with: "_")) else { continue }
            if parts.count == 2 || (i + 1 < args.count && !args[i + 1].hasPrefix("-")) { return true }
        }
        return false
    }

    func skillsBody() -> String? {
        let manifest = skills.loadManifest()
        var out: [String: Any] = [:]
        for name in skills.names() where manifest.skills[name]?.enabled != false {
            let folder = skills.skillFolder(name)
            guard SecretScan.scan(folder: folder).isEmpty, let files = Self.files(in: folder) else { continue }
            out[name] = files
        }
        return out.isEmpty ? nil : Self.text(out)
    }

    /// Every regular file by relative path; nil when the skill is too large to share.
    static func files(in folder: URL) -> [String: Any]? {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return nil }
        var out: [String: Any] = [:]
        var total = 0
        for case let url as URL in enumerator {
            if [".git", ".DS_Store", "__pycache__", "node_modules"].contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true, let data = try? Data(contentsOf: url) else { continue }
            total += data.count
            guard total <= maximumSkillBytes else { return nil }
            var entry: [String: Any] = [:]
            if let text = String(data: data, encoding: .utf8) { entry["text"] = text } else { entry["base64"] = data.base64EncodedString() }
            if FileManager.default.isExecutableFile(atPath: url.path) { entry["run"] = true }
            out[String(url.standardizedFileURL.path.dropFirst(root.path.count + 1))] = entry
        }
        return out
    }

    /// Nil while there is no draft, or one that can't be used: the last approved version stays.
    func servicesBody() -> String? {
        guard let data = try? Data(contentsOf: servicesFile), let all = Self.object(String(decoding: data, as: UTF8.self)) else { return nil }
        let body = Self.text(all)
        #if canImport(CantripCluster)
        guard ClusterServices.parse(body) != nil, serviceProblem(body) == nil else { return nil }
        #endif
        return body
    }

    /// Definitions go to every device, so nothing in them may be a secret.
    func serviceProblem(_ body: String) -> String? {
        for (name, value) in Self.object(body) ?? [:] {
            let d = value as? [String: Any] ?? [:], env = d["env"] as? [String: String] ?? [:]
            if let key = env.keys.sorted().first(where: { MCPRegistry.isSecretEnv($0) }) { return "\(name) has a credential in \(key). Keep it in a file the program reads on each device." }
            if Self.passesCredential(d["args"] as? [String] ?? []) || !SecretScan.scan(text: Self.text(d), file: name).isEmpty { return "\(name) has a credential in it. Keep it in a file the program reads on each device." }
        }
        return nil
    }

    /// Key → bundle, for whatever this Mac has.
    func bodies() -> [String: String] {
        var out: [String: String] = [:]
        out[Self.policyKey] = policyBody()
        let definitions = servers().definitions
        if !definitions.isEmpty { out[Self.mcpKey] = Self.text(definitions) }
        out[Self.skillsKey] = skillsBody()
        out[Self.servicesKey] = servicesBody()
        return out
    }

    // MARK: What a member does with a verified bundle

    /// Names this device got from the cluster, so its own servers and skills are never replaced.
    struct Managed: Codable, Equatable {
        var servers: [String] = []
        var skills: [String] = []
    }

    /// Applies one verified bundle; returns what still needs a person on this device.
    func apply(_ key: String, body: String, managed: inout Managed) throws -> [String] {
        switch key {
        case Self.policyKey: try applyPolicy(body); return []
        case Self.mcpKey: return try applyServers(body, managed: &managed)
        case Self.skillsKey: return try applySkills(body, managed: &managed)
        default: return []
        }
    }

    private func applyPolicy(_ body: String) throws {
        guard Self.object(body)?["platform"] == nil else {
            throw ClusterBundleError("The shared agent policy is written for a Windows PC. This Mac keeps its own rules; review them here.")
        }
        let shared = try AgentPolicyStore.decoder.decode(AgentPolicyDocument.self, from: Data(body.utf8))
        func merged(_ own: AgentPolicyDocument) -> AgentPolicyDocument {
            var next = own
            next.enabled = shared.enabled
            next.rules = shared.rules
            next.projects = shared.projects
            next.privacyGate = shared.privacyGate
            next.privacyGate.ownerNames = own.privacyGate.ownerNames
            next.privacyGate.contentRouting.privatePaths = own.privacyGate.contentRouting.privatePaths
            next.privacyGate.classifier = own.privacyGate.classifier
            next.privacyGate.tasks = own.privacyGate.tasks
            return next
        }
        guard !policy.exists || merged(policy.current()) != policy.current() else { return }
        try policy.update { $0 = merged($0) }
    }

    /// Installs into Cantrip's shared list, so every backend here gets them.
    private func applyServers(_ body: String, managed: inout Managed) throws -> [String] {
        guard let definitions = Self.object(body) as? [String: [String: Any]] else { throw ClusterBundleError("The tool servers couldn't be read.") }
        let current = registry(), previous = Set(managed.servers)
        let own = Set(current.map(\.name)).subtracting(current.filter { previous.contains($0.name) && $0.source == Self.source }.map(\.name))
        var steps: [String] = [], install: [MCPServer] = []
        for (name, definition) in definitions.sorted(by: { $0.key < $1.key }) where !own.contains(name) { // This device's own server keeps its name.
            if definition["head"] as? Bool == true {
                var server = MCPServer(name: name, source: Self.source)
                server.servedByHead = true
                server.tools = definition["tools"] as? [String]
                if let mine = current.first(where: { $0.name == name }) {
                    (server.enabled, server.disabledBackends, server.roleOverrides) = (mine.enabled, mine.disabledBackends, mine.roleOverrides)
                }
                install.append(server)
                continue
            }
            let needs = ["secretEnv", "secretHeaders"].flatMap { (definition[$0] as? [String: String] ?? [:]).keys }.sorted()
            guard needs.isEmpty else {
                steps.append("Tool server \(name) needs its credential (\(needs.joined(separator: ", "))), which stays on the first device")
                continue
            }
            let definition = Self.localized(definition, launcher: launcher(), home: home)
            var server = MCPServer(name: name, source: Self.source)
            server.args = definition["args"] as? [String] ?? []
            if let command = definition["command"] as? String, !command.isEmpty {
                guard hasCommand(command) else {
                    steps.append("Tool server \(name) isn't installed here (\(command))")
                    continue
                }
                let missing = server.args.filter { $0.hasPrefix("/") && !FileManager.default.fileExists(atPath: $0) }
                if !missing.isEmpty {
                    steps.append("Tool server \(name) needs \(missing.count == 1 ? "a file" : "files") this device doesn't have (\(missing.joined(separator: ", ")))")
                    continue
                }
                server.command = command
            } else if let url = definition["url"] as? String, !url.isEmpty {
                server.url = url
            } else { continue }
            server.env = definition["env"] as? [String: String] ?? [:]
            server.headers = definition["headers"] as? [String: String] ?? [:]
            server.cwd = definition["cwd"] as? String
            server.oauth = definition["oauth"] as? Bool ?? false
            server.tools = definition["tools"] as? [String]
            if let mine = current.first(where: { $0.name == name }) { // Choices made on this device stay.
                (server.enabled, server.disabledBackends, server.roleOverrides) = (mine.enabled, mine.disabledBackends, mine.roleOverrides)
            }
            if server.oauth, !signedIn(name) { steps.append("Sign in to the tool server \(name) on this device") }
            install.append(server)
        }
        let replaced = previous.subtracting(own)
        if current.filter({ replaced.contains($0.name) }).sorted(by: { $0.name < $1.name }) != install { try saveRegistry(replaced, install) }
        managed.servers = install.map(\.name)
        return steps
    }

    /// A definition with the first device's paths turned into this one's: its home folder, and the
    /// launcher Cantrip ships, which sits wherever Cantrip is installed here.
    static func localized(_ definition: [String: Any], launcher: String, home: String, exists: (String) -> Bool = FileManager.default.fileExists) -> [String: Any] {
        func path(_ text: String) -> String {
            guard let r = text.range(of: "^/Users/[^/]+(?=/|$)", options: .regularExpression), text[r] != home[...] else { return text }
            return home + text[r.upperBound...]
        }
        var out = definition
        var args = (definition["args"] as? [String] ?? []).map(path)
        let starter = args.firstIndex { $0.hasPrefix("/") && $0.hasSuffix("/mcp-on-demand") }
        if let starter { args[starter] = launcher }
        // Node wherever it is installed here, when the first device's place for it is empty.
        for (index, arg) in args.enumerated() where arg.hasPrefix("/") && arg.hasSuffix("/bin/node") && !exists(arg) {
            args[index] = ["/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: exists) ?? arg
        }
        if definition["args"] != nil { out["args"] = args }
        if let command = definition["command"] as? String {
            out["command"] = path(command)
            // The launcher needs only the system's Python, whichever one the first device named.
            if starter == 0, command.hasPrefix("/"), !exists(path(command)) { out["command"] = "/usr/bin/python3" }
        }
        if let cwd = definition["cwd"] as? String { out["cwd"] = path(cwd) }
        if let env = definition["env"] as? [String: String] { out["env"] = env.mapValues(path) }
        return out
    }

    /// `MCPServer.source` of a server the cluster installed.
    static let source = "cluster"

    /// A relative path that stays inside its folder.
    static func isSafe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.contains("\0")
            && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0 != ".git" }
    }

    private func applySkills(_ body: String, managed: inout Managed) throws -> [String] {
        guard let shared = Self.object(body) as? [String: [String: [String: Any]]] else { throw ClusterBundleError("The skills couldn't be read.") }
        let fm = FileManager.default
        try skills.prepare()
        let present = Set(skills.names())
        var installed: [String] = [], changed = false
        for (name, files) in shared.sorted(by: { $0.key < $1.key }) {
            guard SkillsLibrary.isValidName(name), files["SKILL.md"] != nil, files.keys.allSatisfy(Self.isSafe) else {
                throw ClusterBundleError("The skill \(name.prefix(64)) has an unsafe file name.")
            }
            guard !present.contains(name) || managed.skills.contains(name) else { continue } // This device's own skill.
            installed.append(name)
            let destination = skills.skillFolder(name)
            if let own = Self.files(in: destination), NSDictionary(dictionary: own).isEqual(to: files) { continue }
            let staged = skills.folder.deletingLastPathComponent().appendingPathComponent("skill-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staged) }
            for (path, entry) in files {
                let data = (entry["text"] as? String).map { Data($0.utf8) } ?? (entry["base64"] as? String).flatMap { Data(base64Encoded: $0) }
                guard let data else { throw ClusterBundleError("The skill \(name) is damaged.") }
                let url = staged.appendingPathComponent(path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
                if entry["run"] as? Bool == true { chmod(url.path, 0o755) }
            }
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: staged, to: destination)
            changed = true
        }
        for name in managed.skills where !installed.contains(name) && present.contains(name) {
            try fm.removeItem(at: skills.skillFolder(name))
            changed = true
        }
        managed.skills = installed
        if changed { try skills.sync() }
        return []
    }
}

struct ClusterBundleError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
