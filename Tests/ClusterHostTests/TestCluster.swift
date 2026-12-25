import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// A throwaway coordinator (this process's Settings) and full members that talk to it over the
/// real routes, in a temporary folder. Nothing here can reach the live host.
@MainActor
final class TestCluster {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cluster-settings-\(UUID().uuidString)")
    let host: ClusterHost
    /// How often the Mac asked for Touch ID, and what it answers.
    var asked: [String] = []
    var confirms = true
    var verified: [String] = []
    /// The coordinator's shared server list.
    var servers: [MCPServer] = []
    private var saved: () -> Void = {}

    /// A paired phone: its own P-256 key, as the Secure Enclave would hold it.
    struct Phone {
        let id = "client:\(UUID().uuidString.lowercased())"
        let key = P256.Signing.PrivateKey()
        var publicKey: String { key.publicKey.x963Representation.base64EncodedString() }
        func sign(_ text: String) -> String { try! key.signature(for: Data(text.utf8)).rawRepresentation.base64EncodedString() }
    }

    /// A member with its own files and a dictionary for settings.
    final class Member {
        let host: ClusterHost
        let agent: ClusterMember
        let folder: URL
        var values: [String: String] = [:]
        var commands: [[String: Any]] = []
        var answer: [String: Any] = ["result": [String: Any]()]
        /// Changes the coordinator's reply before the member reads it.
        var tamper: ((inout [String: Any]) -> Void)?
        var installed: Set<String> = ["example-notes"]
        /// Its own shared server list, and what it is signed in to.
        var servers: [MCPServer] = []
        var signedIn: Set<String> = []
        /// What its Cantrip can do.
        var capabilities = ["macos"]
        /// The coordinator can't be reached.
        var cut = false

        @MainActor
        init(_ name: String, in dir: URL, coordinator: ClusterHost) {
            folder = dir.appendingPathComponent(name)
            host = ClusterHost(kernelPath: folder.appendingPathComponent("cluster/kernel.sqlite").path,
                               keyStore: .file(folder.appendingPathComponent("cluster/device-key.json")), deviceName: { name })
            weak var me: Member?
            agent = ClusterMember(host: host) { request in
                if me?.cut == true { throw URLError(.cannotConnectToHost) }
                let headers = Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
                let reply = coordinator.handle(method: request.httpMethod ?? "GET", path: request.url!.path, headers: headers, body: request.httpBody ?? Data())
                var body = reply.body
                me?.tamper?(&body)
                return (try JSONSerialization.data(withJSONObject: body), reply.status)
            }
            me = self
            var bundles = ClusterBundles()
            bundles.policy = AgentPolicyStore(url: folder.appendingPathComponent("policy.json"))
            bundles.mcpFile = folder.appendingPathComponent("mcp.json")
            bundles.skills = SkillsLibrary(home: folder)
            bundles.registry = { me?.servers ?? [] }
            bundles.saveRegistry = { old, new in me?.servers = (me!.servers.filter { !old.contains($0.name) } + new).sorted { $0.name < $1.name } }
            bundles.signedIn = { me?.signedIn.contains($0) == true }
            bundles.hasCommand = { me?.installed.contains($0) == true }
            agent.local = .init(
                apply: { key, value in me?.values[key] = value; return value },
                settings: { ("r1", ["version": 1, "pages": [["id": "home", "title": "Home & tabs", "sections": [["id": "builds", "title": "Builds", "fields":
                    [["key": "buildQueueSlots", "type": "integer", "label": "Slots", "value": 2, "scope": "device"]]] as [String: Any]]] as [String: Any]]]) },
                run: { command in me?.commands.append(command); return me?.answer ?? [:] },
                probe: { ClusterProbe(capabilities: me?.capabilities ?? [], signins: ["claude": .verified], details: ["os": "macOS", "arch": "arm64", "totalRamGB": 16, "freeRamGB": 8]) },
                bundles: bundles)
        }

        var bundles: ClusterBundles { agent.local!.bundles }

        /// A signed request to the coordinator's relay, by its real route.
        @MainActor
        func ask(_ relay: ClusterRelay, _ route: String, _ body: [String: Any], signer: Member? = nil) async throws -> (status: Int, json: [String: Any]) {
            let m = try XCTUnwrap(agent.membership)
            let agent = ClusterMember(host: (signer ?? self).host) { request in
                await withCheckedContinuation { done in
                    relay.handle(method: request.httpMethod ?? "GET", path: request.url!.path,
                                 headers: Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }), body: request.httpBody ?? Data()) {
                        done.resume(returning: ((try? JSONSerialization.data(withJSONObject: $0.body)) ?? Data(), $0.status))
                    }
                }
            }
            let reply = try await agent.request(m.address, "POST", "/cluster/v1/\(route)", body: try JSONSerialization.data(withJSONObject: body), signedAs: m.deviceId)
            return (reply.status, reply.json)
        }
    }

    init() {
        host = ClusterHost(kernelPath: dir.appendingPathComponent("a/cluster/kernel.sqlite").path,
                           keyStore: .file(dir.appendingPathComponent("a/cluster/device-key.json")), deviceName: { "Desk A" })
        let before = (ClusterSettings.host, ClusterSettings.member, ClusterSettings.bundles, ClusterSettings.confirmOwner, ClusterSettings.probe,
                      ClusterSettings.checkBackend, ClusterSettings.workersFile, ClusterSettings.commandSeconds)
        let keys = ClusterSettingScope.allCases.flatMap { ClusterSettingScope.keys($0) } + ClusterSettings.unlisted
        let d = CantripPaths.defaults, defaults = keys.map { ($0, d.object(forKey: $0)) }
        let s = AppSettings.shared, permissions = (s.allowActions, s.copilotAllowTools, s.smartTierRoutingEnabled, s.claudePermissionMode)
        saved = {
            (ClusterSettings.host, ClusterSettings.member, ClusterSettings.bundles, ClusterSettings.confirmOwner, ClusterSettings.probe,
             ClusterSettings.checkBackend, ClusterSettings.workersFile, ClusterSettings.commandSeconds) = before
            ClusterSettings.refresh()
            (s.allowActions, s.copilotAllowTools, s.smartTierRoutingEnabled, s.claudePermissionMode) = permissions
            for (key, value) in defaults { value == nil ? d.removeObject(forKey: key) : d.set(value, forKey: key) }
        }
        ClusterSettings.forgetBundles()
        ClusterSettings.host = host
        ClusterSettings.member = ClusterMember(host: host)
        ClusterSettings.workersFile = dir.appendingPathComponent("workers.json")
        ClusterSettings.commandSeconds = 2
        ClusterSettings.confirmOwner = { [unowned self] reason in asked.append(reason); return confirms }
        ClusterSettings.checkBackend = { [unowned self] in verified.append($0) }
        ClusterSettings.probe = { ClusterProbe(capabilities: ["macos", "xcode"], signins: [:], details: ["os": "macOS"]) }
        ClusterSettings.bundles.policy = AgentPolicyStore(url: dir.appendingPathComponent("a/policy.json"))
        ClusterSettings.bundles.mcpFile = dir.appendingPathComponent("a/mcp.json")
        ClusterSettings.bundles.registry = { [unowned self] in servers }
        ClusterSettings.bundles.saveRegistry = { _, _ in XCTFail("a coordinator's own list is never written") }
        ClusterSettings.bundles.skills = SkillsLibrary(home: dir.appendingPathComponent("a/home"))
    }

    func tearDown() {
        saved()
        try? FileManager.default.removeItem(at: dir)
    }

    /// The coordinator's own configuration to migrate.
    func configure() throws {
        var policy = AgentPolicyDocument(rules: AgentPolicyRule.starter)
        policy.privateTerms = ["private-term"]
        policy.privacyGate.ownerNames = ["Pat Example"]
        try ClusterSettings.bundles.policy.save(policy, basedOn: nil)
        servers = [
            MCPServer(name: "notes", command: "example-notes", args: ["--fast"], env: ["NOTES_DIR": "/tmp/notes"], source: "copilot"),
            MCPServer(name: "keyed", command: "example-notes", secretEnv: ["KEYED_TOKEN"]),
            MCPServer(name: "remote", url: "https://tools.example/mcp", oauth: true, tools: ["search"]),
            MCPServer(name: "leaky", url: "https://tools.example/mcp?api_key=canary-url-31"),
            MCPServer(name: "homelab", command: "example-notes"),
            MCPServer(name: "off", command: "example-notes", enabled: false),
            MCPServer(name: "script", command: "example-notes", args: ["/nonexistent/server.py"]),
        ]
        let servers: [String: Any] = ["mcpServers": [
            "tickets": ["command": "example-tickets", "args": [String](), "env": ["TICKETS_API_KEY": "canary-4f1d9c2b7a"]],
            "inline": ["command": "example-inline", "args": ["--api-key", "canary-inline-88"]],
            "personal": ["command": "example-personal", "args": [String]()],
        ]]
        let url = ClusterSettings.bundles.mcpFile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: servers).write(to: url)
        let skill = ClusterSettings.bundles.skills.skillFolder("greeting")
        try FileManager.default.createDirectory(at: skill.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        try "---\nname: greeting\ndescription: Says hello\n---\nHello".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "#!/bin/sh\necho hello\n".write(to: skill.appendingPathComponent("scripts/hi.sh"), atomically: true, encoding: .utf8)
        chmod(skill.appendingPathComponent("scripts/hi.sh").path, 0o755)
        try FileManager.default.copyItem(at: SettingsSnapshot.configURL, to: dir.appendingPathComponent("config.json"))
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: SettingsSnapshot.configURL)) as! [String: Any]
        try JSONSerialization.data(withJSONObject: config["workers"]!).write(to: ClusterSettings.workersFile)
    }

    func post(_ json: [String: Any], local: Bool = false) async throws -> [String: Any] {
        try await SettingsManifest.handle(json, local: local)
    }

    func fields(local: Bool = false) -> [String: [String: Any]] { Self.fields(SettingsManifest.manifest(local: local)) }

    static func fields(_ manifest: [String: Any]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for page in manifest["pages"] as? [[String: Any]] ?? [] {
            for section in page["sections"] as? [[String: Any]] ?? [] {
                for field in section["fields"] as? [[String: Any]] ?? [] { out[field["key"] as! String] = field }
            }
        }
        return out
    }

    /// A member that asked to join, with the code its screen shows.
    func request(_ name: String = "desk-b") async throws -> (member: Member, code: String, action: String) {
        let member = Member(name, in: dir, coordinator: host)
        let code = try await member.agent.requestJoin("http://127.0.0.1:1", name: name)
        let action = try XCTUnwrap(fields().keys.first { $0.hasPrefix("cluster.approve.") })
        return (member, try XCTUnwrap(code), action)
    }

    func join(_ name: String = "desk-b") async throws -> Member {
        let r = try await request(name)
        _ = try await post(["action": r.action, "approval": ["code": r.code]], local: true)
        let state = try await r.member.agent.pollJoin()
        XCTAssertEqual(state, "admitted")
        await r.member.agent.beat()
        return r.member
    }

    /// Enrolls a phone the way a person does: ask on the phone, confirm on the Mac.
    func enroll() async throws -> Phone {
        let phone = Phone()
        _ = try await post(["action": "cluster.enroll", "approver": ["id": phone.id, "name": "Phone", "publicKey": phone.publicKey]])
        _ = try await post(["action": "cluster.trust.\(phone.id)"], local: true)
        return phone
    }

    /// Signs what a field's `signed` payload describes, exactly as a client does.
    static func approval(_ signed: [String: Any], by phone: Phone, code: String = "", roles: [String]? = nil, value: String = "") throws -> [String: Any] {
        func text(_ key: String) -> String { signed[key] as? String ?? "" }
        let main: String
        switch text("kind") {
        case "join":
            main = try ClusterText.approval(JoinApproval(requestId: text("requestId"), publicKey: text("publicKey"), tailnetNode: text("tailnetNode"),
                                                         tier: DeviceTier(rawValue: text("tier"))!, roles: (roles ?? signed["roles"] as! [String]).compactMap(ClusterRole.init(rawValue:)),
                                                         nonce: text("nonce"), expiresAt: (signed["expiresAt"] as! NSNumber).int64Value, code: code, signerId: phone.id))
        case "remove":
            main = try ClusterText.removal(deviceId: text("deviceId"), publicKey: text("publicKey"), epoch: signed["epoch"] as! Int, signerId: phone.id, lost: signed["lost"] as! Bool)
        case "revoke":
            main = try ClusterText.approverRevoke(id: text("id"), publicKey: text("publicKey"), epoch: signed["epoch"] as! Int, signerId: phone.id)
        case "setting":
            main = try ClusterText.setting(key: text("key"), value: value, revision: signed["revision"] as! Int, signerId: phone.id)
        default: main = "share"
        }
        let also = (signed["also"] as? [[String: Any]] ?? []).map { item in
            (item["key"] as! String, phone.sign(try! ClusterText.setting(key: item["key"] as! String, value: item["value"] as! String, revision: item["revision"] as! Int, signerId: phone.id)))
        }
        return ["signerId": phone.id, "code": code, "signature": phone.sign(main), "also": Dictionary(uniqueKeysWithValues: also)]
    }

    static func make() async throws -> TestCluster {
        let c = TestCluster()
        try c.configure()
        _ = try await c.join()
        return c
    }
}
