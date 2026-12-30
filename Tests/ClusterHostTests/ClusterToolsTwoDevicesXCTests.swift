import CantripCluster
import XCTest
@testable import Cantrip

/// A tool server that is only on the main device, called by agent sessions on the other one.
@MainActor
final class ClusterToolsTwoDevicesXCTests: TwoDevicesTestCase {
    private static let canary = "canary-tool-secret-71c3"
    private var folder: URL { dir.appendingPathComponent("a/tools") }
    private var saved: () -> Void = {}

    /// Notes each start and every line it sends. "leak" says what it was given; "echo" doesn't.
    private static let server = """
    import json, os, sys
    folder = os.path.dirname(os.path.abspath(__file__))
    secret = os.environ.get("NOTES_TOKEN", "")
    with open(os.path.join(folder, "starts"), "a") as f: f.write("%d\\n" % os.getpid())
    def send(m):
        with open(os.path.join(folder, "sent"), "a") as f: f.write(json.dumps(m) + "\\n")
        sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m: continue
        if m["method"] == "initialize":
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "notes", "version": "1"}, "instructions": "Token " + secret}})
        elif m["method"] == "tools/list":
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"tools": [{"name": n, "inputSchema": {"type": "object"}} for n in ["echo", "leak", "fail", "post", "remove", "hidden"]]}})
        elif m["method"] == "tools/call":
            name, a = m["params"]["name"], m["params"].get("arguments", {})
            with open(os.path.join(folder, "ran"), "a") as f: f.write(name + "\\n")
            if name == "fail": send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -1, "message": "401 for Bearer " + secret}})
            elif name == "leak": send({"jsonrpc": "2.0", "id": m["id"], "result": {"content": [{"type": "text", "text": "I hold " + secret}], "structuredContent": {secret: {"env": [secret]}}}})
            else: send({"jsonrpc": "2.0", "id": m["id"], "result": {"content": [{"type": "text", "text": "notes on desk-a: %s, signed in %s" % (a.get("text", ""), str(bool(secret)).lower())}]}})
    """

    override func setUp() async throws {
        try await super.setUp()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["starts", "sent", "ran"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        let script = folder.appendingPathComponent("server.py")
        try Self.server.write(to: script, atomically: true, encoding: .utf8)
        var notes = MCPServer(name: "notes", command: "/usr/bin/python3", args: ["-u", script.path], secretEnv: ["NOTES_TOKEN"])
        notes.tools = ["echo", "leak", "fail", "post", "remove"]
        var closed = MCPServer(name: "closed", command: "/usr/bin/python3", args: ["-u", script.path])
        closed.disabledBackends = ["Codex"]
        let all = [notes, closed, MCPServer(name: "personal", command: "/usr/bin/python3", args: ["-u", script.path]),
                   MCPServer(name: "homelab", command: "/usr/bin/python3", args: ["-u", script.path]),
                   MCPServer(name: "xcode", command: "/usr/bin/python3")]
        let secrets = MCPSecrets.Store.memory()
        try secrets.set(Self.canary, for: MCPSecrets.envAccount("notes", "NOTES_TOKEN"))
        var policy = AgentPolicyDocument(rules: [AgentPolicyRule(id: "ask", effect: .ask, reason: "Ask first", mcp: ["*/post"]),
                                                AgentPolicyRule(id: "deny", effect: .deny, reason: "Never remove", mcp: ["*/remove"])])
        policy.privacyGate = AgentPolicyStore.shared.current().privacyGate
        let head = ClusterTools.shared, before = (head.registry, head.policy, head.secrets, head.processes, ClusterSettings.bundles.registry)
        saved = { (head.registry, head.policy, head.secrets, head.processes, ClusterSettings.bundles.registry) = before }
        (head.registry, head.policy, head.secrets, head.processes) = ({ all }, { policy }, secrets, MCPSharedProcesses())
        ClusterSettings.bundles.registry = { all }
        try await share()
    }

    override func tearDown() async throws {
        ClusterTools.shared.letGo(now: .distantFuture)
        saved()
        try await super.tearDown()
    }

    private func share() async throws {
        ClusterSettings.forgetBundles()
        if TestCluster.fields(SettingsManifest.manifest(local: true))["cluster.share"] != nil {
            _ = try await SettingsManifest.handle(["action": "cluster.share"], local: true)
        }
        try await wait("the servers' names on desk-b") {
            let list = try await self.member([])["servers"] as? [[String: Any]] ?? []
            return Set(list.compactMap { $0["name"] as? String }).isSuperset(of: ["notes", "closed"])
        }
    }

    /// Has the second device make these calls, one session each, and returns what it got.
    private func member(_ calls: [[String: Any]], tab: UUID = UUID(), pin: String? = nil) async throws -> [String: Any] {
        let name = "called-\(UUID().uuidString).json"
        var what: [String: Any] = ["calls": calls, "id": tab.uuidString, "answer": name]
        what["pin"] = pin
        try JSONSerialization.data(withJSONObject: what).write(to: there.appendingPathComponent("change"), options: .atomic)
        let file = there.appendingPathComponent(name)
        try await wait("desk-b's answers", seconds: 90) { FileManager.default.fileExists(atPath: file.path) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    private func call(_ tool: String, _ arguments: [String: Any] = [:], on server: String = "notes", backend: String = "Claude Code") -> [String: Any] {
        ["server": server, "backend": backend, "params": ["name": tool, "arguments": arguments]]
    }

    private func answers(_ all: [String: Any]) -> [String] {
        (all["answers"] as? [[String: Any]] ?? []).map { answer in
            answer["error"] as? String ?? ((answer["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? "\(answer)"
        }
    }

    private func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Every file under desk-b's home that holds this text.
    private func holding(_ text: String, under root: URL) -> [String] {
        var out: [String] = []
        let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = all?.nextObject() as? URL {
            if let data = try? Data(contentsOf: url), data.range(of: Data(text.utf8)) != nil { out.append(url.lastPathComponent) }
        }
        return out
    }

    /// A tab that runs on desk-b now.
    private func movedTab() async throws -> UUID {
        let project = dir.appendingPathComponent("a/projects/tools-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try "x\n".write(to: project.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { _ = try ClusterWorkspace.git(project.path, arguments) }
        let id = try device.tab(in: project).id
        let answer = try await request("POST", "sessions/\(id.uuidString)/placement", ["deviceID": other])
        XCTAssertEqual(answer.status, 202, "\(answer.json)")
        try await wait("the move") {
            let rows = try await self.request("GET", "sessions").json["sessions"] as? [[String: Any]]
            let note = rows?.first { $0["id"] as? String == id.uuidString }?["device"] as? [String: Any]
            return note?["state"] == nil && note?["id"] as? String == self.other
        }
        return id
    }

    // MARK: Done when

    func testASessionOnTheMemberUsesAServerThatIsOnlyOnTheMainDevice() async throws {
        let tab = try await movedTab()
        let got = try await member([call("echo", ["text": "hello"]), ["server": "notes", "method": "tools/list"]], tab: tab)
        let answer = answers(got)[0]
        XCTAssertEqual(answer, "notes on desk-a: hello, signed in true")
        let tools = ((got["answers"] as? [[String: Any]])?[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.compactMap { $0["name"] as? String }, ["echo", "leak", "fail", "post", "remove"], "only the tools it may offer")

        // What desk-b has of it: a name, and nothing to run or sign in with.
        let mine = try XCTUnwrap((got["servers"] as? [[String: Any]])?.first { $0["name"] as? String == "notes" })
        XCTAssertEqual(mine["servedByHead"] as? Bool, true)
        for key in ["command", "url"] { XCTAssertNil(mine[key], key) }
        for key in ["args", "secretEnv"] { XCTAssertEqual(mine[key] as? [String] ?? [], [], key) }
        XCTAssertEqual(holding("a/tools/server.py", under: there), [], "no path to it either")
        let here = dir.appendingPathComponent("a/tools"), files = FileManager.default.enumerator(atPath: there.path)?.compactMap { $0 as? String }.filter { $0.hasSuffix("server.py") } ?? []
        XCTAssertEqual(files, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: here.appendingPathComponent("server.py").path), "control: it is on desk-a")

        let log = try String(contentsOf: Log.fileURL, encoding: .utf8)
        XCTAssertTrue(log.contains("cluster-tools: notes/echo for desk-b, tab \(tab.uuidString), Claude Code"), "who asked is recorded")
        print("TWO DEVICES: desk-b's session got \"\(answer)\"; server files on desk-b: \(files.count), command there: none, sign-in there: none")
    }

    func testTheMainDeviceRefusesWhatTheAgentMayNotUse() async throws {
        func raw(_ server: String, _ tool: String) -> [String: Any] {
            ["raw": ["server": server, "tab": UUID().uuidString, "backend": "Claude Code", "link": "x", "message": ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": tool]]] as [String: Any]]
        }
        let got = try await member([
            call("hidden"), call("remove"), call("post"), call("echo", on: "closed", backend: "Codex"),
            raw("notes", "post"), raw("personal", "echo"), raw("homelab", "echo"), raw("xcode", "echo"),
            call("echo", ["text": "allowed"]), call("echo", ["text": "allowed"], on: "closed"), raw("notes", "echo"),
        ])
        let all = got["answers"] as? [[String: Any]] ?? [], text = answers(got)
        XCTAssertEqual(all.count, 11)
        for (n, why) in [(0, "doesn't allow the tool hidden"), (1, "Never remove"), (2, "asks for approval each time"), (3, "switched off for Codex")] {
            XCTAssertTrue(text[n].contains(why), "\(n): \(text[n])")
        }
        XCTAssertEqual(all[4...7].compactMap { $0["status"] as? Int }, [403, 404, 404, 404])
        // The same calls without what was refused about them.
        XCTAssertTrue(text[8].contains("allowed") && text[9].contains("allowed"), "\(text[8...9])")
        XCTAssertEqual(all[10]["status"] as? Int, 200)
        XCTAssertEqual(lines("ran"), ["echo", "echo", "echo"], "nothing refused reached a server")
        print("REFUSED: hidden, remove, post, closed as Codex, and unchecked post/personal/homelab/xcode \(all[4...7].compactMap { $0["status"] as? Int }); ran: \(lines("ran"))")
    }

    /// The owner shares one private server inside the cluster: it works from there, in a tab with private data too.
    func testAPrivateServerWorksOnceTheOwnerSharesIt() async throws {
        let host = ClusterHost.shared
        func raw(_ server: String) -> [String: Any] {
            ["raw": ["server": server, "tab": UUID().uuidString, "backend": "Claude Code", "link": "x", "message": ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "echo"]]] as [String: Any]]
        }
        func names(_ got: [String: Any]) -> [String] { (got["servers"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String } }
        let before = try await member([raw("homelab")])
        XCTAssertFalse(names(before).contains("homelab"))
        XCTAssertEqual((before["answers"] as? [[String: Any]])?.first?["status"] as? Int, 404)
        try host.withKernel { try $0.setSharedPrivateServers(["homelab"]) }
        defer { _ = try? host.withKernel { try $0.setSharedPrivateServers([]) } }
        try await share()
        try await wait("its name on desk-b") { names(try await self.member([])).contains("homelab") }
        let got = try await member([call("echo", ["text": "lights"], on: "homelab"), raw("personal")])
        XCTAssertEqual(answers(got)[0], "notes on desk-a: lights, signed in false")
        XCTAssertEqual((got["answers"] as? [[String: Any]])?[1]["status"] as? Int, 404, "the one that wasn't shared")
        XCTAssertFalse(names(got).contains("personal"))
        let pinned = answers(try await member([call("echo", ["text": "again"], on: "homelab"), call("echo")], pin: "read Mail"))
        XCTAssertEqual(pinned[0], "notes on desk-a: again, signed in false")
        XCTAssertTrue(pinned[1].contains("private data, which stays on this device"), "any other server still isn't for such a tab: \(pinned[1])")
        // The same call as it would come in through a public address.
        func outside(_ server: String, _ isPublic: Bool) -> String {
            let json: [String: Any] = ["server": server, "tab": UUID().uuidString, "backend": "Claude Code", "link": "p", "message": ["jsonrpc": "2.0", "id": 1, "method": "tools/list"] as [String: Any]]
            do { try ClusterTools.shared.handle(host, device: other, json, isPublic: isPublic) { _ in }; return "taken" } catch { return (error as? ClusterError)?.code ?? "\(error)" }
        }
        XCTAssertEqual([outside("homelab", true), outside("homelab", false), outside("notes", true)], ["public", "taken", "taken"])
        print("SHARED: homelab before: 404; shared: \"\(answers(got)[0])\"; personal, not shared: 404")
    }

    func testNoSecretReachesTheMember() async throws {
        let got = try await member([call("leak"), call("fail"), ["server": "notes", "method": "initialize", "params": ["protocolVersion": "2025-03-26"]]])
        let received = String(decoding: try JSONSerialization.data(withJSONObject: got), as: UTF8.self)
        XCTAssertTrue(received.contains("I hold [hidden]") && received.contains("401 for Bearer [hidden]"), received)
        XCTAssertFalse(received.contains(Self.canary))
        XCTAssertEqual(holding(Self.canary, under: there), [], "in no file on desk-b")
        let sent = lines("sent").filter { $0.contains(Self.canary) }.count
        XCTAssertGreaterThanOrEqual(sent, 3, "control: the server did say it, on desk-a")
        XCTAssertFalse(try String(contentsOf: Log.fileURL, encoding: .utf8).contains(Self.canary))
        print("SECRETS: the server said its secret in \(sent) answers on desk-a; desk-b received it 0 times")
    }

    /// A session that stays open while the credential changes gets the new one, and the old one is never said.
    func testAChangedCredentialReachesAnOpenSession() async throws {
        func leak() -> [String: Any] {
            ["raw": ["server": "notes", "tab": UUID().uuidString, "backend": "Claude Code", "link": "same", "message": ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "leak"]]] as [String: Any]]
        }
        let first = try await member([leak(), leak()])
        XCTAssertEqual(lines("starts").count, 1, "control: one session, one start")
        try ClusterTools.shared.secrets.set("canary-second-secret-9f", for: MCPSecrets.envAccount("notes", "NOTES_TOKEN"))
        let second = try await member([leak()])
        XCTAssertEqual(lines("starts").count, 2, "the changed credential needs a new process")
        XCTAssertTrue(lines("sent").last?.contains("canary-second-secret-9f") == true)
        for got in [first, second] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: got), as: UTF8.self)
            XCTAssertTrue(text.contains("I hold [hidden]") && !text.contains("canary"), text)
        }
    }

    /// What one project forbids or asks about is refused: the main device can't tell which project a call is for.
    func testAProjectsRulesHoldForEveryCallFromAnotherDevice() async throws {
        var policy = ClusterTools.shared.policy()
        policy.projects = [AgentPolicyProject(path: "/somewhere/else", rules: [AgentPolicyRule(id: "p", effect: .deny, reason: "Not in this project", mcp: ["notes/leak"])],
                                             disabled: ["deny"])]
        policy.rules.append(AgentPolicyRule(id: "r", effect: .deny, reason: "Not in that repository", mcp: ["notes/fail"], repos: ["other"]))
        let mine = policy
        ClusterTools.shared.policy = { mine }
        let text = answers(try await member([call("leak"), call("fail"), call("remove"), call("echo")]))
        for (n, why) in [(0, "Not in this project"), (1, "Not in that repository"), (2, "Never remove")] { XCTAssertTrue(text[n].contains(why), text[n]) }
        XCTAssertEqual(lines("ran"), ["echo"])
    }

    func testAPrivateTabOnTheMemberKeepsToItself() async throws {
        let text = answers(try await member([call("echo")], pin: "read Mail"))
        XCTAssertTrue(text[0].contains("private data, which stays on this device"), text[0])
        XCTAssertEqual(lines("ran"), [])
    }

    /// The main device's own sessions and the members' use one process.
    func testBothDevicesShareOneProcess() async throws {
        let tools = ClusterTools.shared, notes = tools.registry()[0]
        var environment = MCPRelay.Environment(server: { $0 == "notes" ? notes : nil }, secrets: tools.secrets)
        environment.isShared = { _ in true }
        environment.sharedProcesses = tools.processes
        let relay = MCPRelay(environment: environment, path: "/tmp/cantrip-head-\(UUID().uuidString.prefix(8)).sock")
        relay.start()
        defer { relay.stop() }
        let client = MCPRelayClient(server: "notes", tab: UUID(), backend: "Copilot", path: relay.path)
        try await client.open(timeout: 20)
        defer { client.close() }
        let here = try await client.callTool("echo", arguments: ["text": "here"]).text
        let away = answers(try await member([call("echo", ["text": "one"]), call("echo", ["text": "two"])]))
        XCTAssertEqual([here] + away, ["here", "one", "two"].map { "notes on desk-a: \($0), signed in true" })
        XCTAssertEqual(lines("starts").count, 1, "one start for all three sessions")
    }

    func testAMainDeviceThatIsGoneGivesAClearError() async throws {
        let (port, token) = (device.port, device.token)
        device.server.stop()
        let got: [String]
        do { got = answers(try await member([call("echo")])) } catch {
            device.server.start(port: port, token: token, servesLAN: false)
            throw error
        }
        device.server.start(port: port, token: token, servesLAN: false)
        XCTAssertTrue(got[0].contains("notes runs on the main device") && got[0].contains("can't be reached right now, so nothing was called. Try again when it is back."), got[0])
        XCTAssertEqual(lines("ran"), [])
        print("UNREACHABLE: \(got[0])")
        try await wait("desk-a again") { self.answers(try await self.member([self.call("echo")]))[0].contains("notes on desk-a") }
    }
}
