import Foundation
import XCTest
@testable import Cantrip

/// One process per local tool server for every session of a device in a cluster (`MCPShared`),
/// through the real relay and real child processes.
final class MCPSharedProcessXCTests: XCTestCase {
    /// XCTest makes every test's object before it runs the first one, so this watches the whole run.
    private let isWatched = ToolServerListGuard.install()
    private var dir: URL!
    private var starts: URL { dir.appendingPathComponent("starts") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-shared-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.server.write(to: dir.appendingPathComponent("server.py"), atomically: true, encoding: .utf8)
        // A list of its own, whatever another test left in the home they share.
        setenv("CANTRIP_MCP_REGISTRY", dir.appendingPathComponent("servers.json").path, 1)
    }

    override func tearDown() {
        MCPShared.setClustered(false)
        unsetenv("CANTRIP_MCP_REGISTRY")
        try? FileManager.default.removeItem(at: dir)
    }

    /// Notes its pid at each start. "echo" answers with its pid, "hold" waits for a file before it
    /// answers, "crash" exits, and a call that overlaps another says so.
    static let server = """
    import json, os, sys, threading, time
    folder = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(folder, "starts"), "a") as f: f.write("%d\\n" % os.getpid())
    lock, busy = threading.Lock(), [0]
    def send(m):
        with lock:
            sys.stdout.write(json.dumps(m) + "\\n"); sys.stdout.flush()
    def call(m):
        p = m["params"]; a = p.get("arguments", {})
        busy[0] += 1
        overlap = busy[0] > 1
        if p["name"] == "crash": os._exit(3)
        if p["name"] == "hold":
            open(os.path.join(folder, "held-" + a["file"]), "w").close()
            while not os.path.exists(os.path.join(folder, a["file"])): time.sleep(0.01)
        busy[0] -= 1
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"content": [{"type": "text", "text": "%s %d%s" % (a.get("text", ""), os.getpid(), " overlapped" if overlap else "")}]}})
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m: continue
        if m["method"] == "initialize":
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}, "logging": {}}, "serverInfo": {"name": "fake", "version": "1"}}})
        elif m["method"] == "tools/call": threading.Thread(target=call, args=(m,), daemon=True).start()
        else: send({"jsonrpc": "2.0", "id": m["id"], "result": {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}})
    """

    private func relay(_ name: String = "notes", shared: Bool, processes: MCPSharedProcesses = MCPSharedProcesses()) -> MCPRelay {
        let server = MCPServer(name: name, command: "/usr/bin/python3", args: ["-u", dir.appendingPathComponent("server.py").path])
        var environment = MCPRelay.Environment(server: { $0 == name ? server : nil }, secrets: .memory())
        environment.isShared = { _ in shared }
        environment.sharedProcesses = processes
        let relay = MCPRelay(environment: environment, path: "/tmp/cantrip-shared-\(UUID().uuidString.prefix(8)).sock")
        relay.start()
        return relay
    }

    private func open(_ count: Int, _ relay: MCPRelay, _ name: String = "notes") async throws -> [MCPRelayClient] {
        var all: [MCPRelayClient] = []
        for _ in 0..<count {
            let client = MCPRelayClient(server: name, tab: UUID(), backend: "Copilot", path: relay.path)
            try await client.open(timeout: 20)
            all.append(client)
        }
        return all
    }

    private var pids: [Int32] { ((try? String(contentsOf: starts, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { Int32($0) } }
    private var running: [Int32] { pids.filter { kill($0, 0) == 0 } }

    private func wait(_ what: String, _ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(20)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(20)) } // check:allow-timer: polls the processes under test
        XCTAssertTrue(done(), what)
    }

    func testOneProcessServesEverySession() async throws {
        let sessions = 6
        // Before: the control, each session with a process of its own.
        let apart = relay(shared: false)
        let first = try await open(sessions, apart)
        for client in first { _ = try await client.callTool("echo", arguments: ["text": "a"]) }
        let before = running.count
        XCTAssertEqual(before, sessions)
        first.forEach { $0.close() }
        try await wait("those stop") { self.running.isEmpty }
        apart.stop()
        try FileManager.default.removeItem(at: starts)

        let processes = MCPSharedProcesses(), together = relay(shared: true, processes: processes)
        defer { together.stop() }
        let second = try await open(sessions, together)
        // Every client numbers its requests from 1, so all of these carry the same number.
        let answers = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (n, client) in second.enumerated() { group.addTask { (n, try await client.callTool("echo", arguments: ["text": "session-\(n)"]).text) } }
            var out: [Int: String] = [:]
            for try await (n, text) in group { out[n] = text }
            return out
        }
        let after = running.count, pid = try XCTUnwrap(running.first)
        XCTAssertEqual(after, 1)
        for n in 0..<sessions { XCTAssertTrue(answers[n]?.hasPrefix("session-\(n) \(pid)") == true, "its own answer: \(answers[n] ?? "none")") }
        XCTAssertEqual(processes.names, ["notes"])
        print("SHARED: \(sessions) sessions of one local server: \(before) processes before, \(after) after")

        second.dropLast().forEach { $0.close() }
        try await wait("their seats go") { together.activeSessionCount == 1 }
        let still = try await second.last!.callTool("echo", arguments: ["text": "still"]).text
        XCTAssertEqual(still, "still \(pid)")
        second.last!.close()
        try await wait("it stops with the last session") { self.running.isEmpty }
        XCTAssertEqual(processes.names, [])
    }

    func testAServerThatStopsIsReportedAndStartedAgain() async throws {
        let relay = relay(shared: true)
        defer { relay.stop() }
        let clients = try await open(2, relay)
        defer { clients.forEach { $0.close() } }
        do {
            _ = try await clients[0].callTool("crash", arguments: [:])
            XCTFail("a call whose server stopped has no result")
        } catch { XCTAssertTrue(error.localizedDescription.contains("isn't known whether this finished"), error.localizedDescription) }
        let again = try await clients[1].callTool("echo", arguments: ["text": "again"]).text
        XCTAssertTrue(again.hasPrefix("again "), again)
        XCTAssertEqual(pids.count, 2)
        XCTAssertEqual(running.count, 1)
    }

    /// The cart of one browser session can't take two callers at once; a plain server can.
    func testAOneCallerServerTakesCallsInTurn() async throws {
        for (name, overlaps) in [("uber", false), ("notes", true)] {
            let relay = relay(name, shared: true)
            let clients = try await open(2, relay, name)
            async let held = clients[0].callTool("hold", arguments: ["file": "go-\(name)", "text": "first"])
            try await wait("the first call runs") { FileManager.default.fileExists(atPath: self.dir.appendingPathComponent("held-go-\(name)").path) }
            async let next = clients[1].callTool("echo", arguments: ["text": "second"])
            if overlaps { let text = try await next.text; XCTAssertTrue(text.hasSuffix("overlapped"), "control: \(text)") }
            // Both are at the relay: a question that needs no turn is answered after them.
            _ = try await clients[1].listTools()
            try Data().write(to: dir.appendingPathComponent("go-\(name)"))
            let (first, second) = try await (held.text, next.text)
            XCTAssertTrue(first.hasPrefix("first"), first)
            XCTAssertEqual(second.hasSuffix("overlapped"), overlaps, "\(name): \(second)")
            clients.forEach { $0.close() }
            relay.stop()
        }
    }

    func testOnlyAClusterSharesAndSomeServersNever() {
        let notes = MCPServer(name: "notes", command: "/usr/bin/true", args: ["x"])
        MCPShared.setClustered(false)
        XCTAssertFalse(MCPShared.isShared(notes))
        let alone = MCPBackendConfig.command(notes, backend: .copilot, relay: "/r/cantrip-mcp-relay")
        XCTAssertEqual(alone["command"] as? String, "/usr/bin/true", "a single device's config is as before")
        XCTAssertEqual(alone["args"] as? [String], ["x"])

        MCPShared.setClustered(true)
        XCTAssertTrue(MCPShared.isShared(notes))
        let entry = MCPBackendConfig.command(notes, backend: .copilot, relay: "/r/cantrip-mcp-relay")
        XCTAssertEqual(entry["command"] as? String, "/r/cantrip-mcp-relay")
        XCTAssertEqual(entry["args"] as? [String], ["notes", "--backend", "Copilot", "--", "/usr/bin/true", "x"])
        for name in ["xcode", "agent_chrome", "agent-browser", "rea"] { XCTAssertFalse(MCPShared.isShared(MCPServer(name: name, command: "x")), name) }
        XCTAssertFalse(MCPShared.isShared(MCPServer(name: "pages", command: "npx", args: ["-y", "@example/playwright-mcp", "playwright-mcp"])))
        XCTAssertFalse(MCPShared.isShared(MCPServer(name: "bitwarden", command: "npx")))
        XCTAssertFalse(MCPShared.isShared(MCPServer(name: "web", url: "https://tools.example/mcp")))
        var own = notes
        own.perSession = true
        XCTAssertFalse(MCPShared.isShared(own))
    }

    /// A connector that can run the server itself is told which it is; one that can't gets no such line.
    func testAConnectorHearsWhetherItsServerIsShared() throws {
        for (shared, fallback, word) in [(true, true, "shared"), (false, true, "local"), (true, false, "")] {
            let relay = relay(shared: shared)
            defer { relay.stop() }
            // In a process of its own, like a real connector.
            let script = """
            import json, socket, sys
            s = socket.socket(socket.AF_UNIX); s.settimeout(15); s.connect(sys.argv[1])
            hello = {"server": "notes", "backend": "Copilot"}
            if sys.argv[2] == "1": hello["fallback"] = True
            s.sendall((json.dumps(hello) + "\\n" + json.dumps({"jsonrpc": "2.0", "id": 5, "method": "tools/list"}) + "\\n").encode())
            print(json.loads(s.makefile("r").readline()).get("cantripRelay", ""))
            """
            let result = try ProcessRunner.run("/usr/bin/python3", ["-c", script, relay.path, fallback ? "1" : "0"], errorOutput: .merge, timeout: 20)
            XCTAssertEqual(result.text.trimmingCharacters(in: .whitespacesAndNewlines), word)
        }
    }

    /// Nothing says which tab a terminal's process is: it may run its own copy. A false claim may not.
    func testAnUnknownCallerRunsItsOwnAndAFalseOneIsRefused() {
        let tab = UUID()
        func ask(_ caller: CLIServer.VerifiedCaller, claims: UUID?) -> MCPRelay.PeerAuthError? {
            let hello = MCPRelay.Hello(server: "notes", tab: claims?.uuidString, backend: "Copilot", fallback: true)
            guard case .failure(let error) = MCPRelay.authenticatePeer(hello, peerPID: 99_999, hostPID: 1, resolveCaller: { _ in caller }, resolveBackend: { _ in nil }) else { return nil }
            return error
        }
        XCTAssertEqual(ask(.terminal, claims: nil)?.isUnknown, true)
        XCTAssertEqual(ask(.unverified, claims: nil)?.isUnknown, true)
        XCTAssertEqual(ask(.tab(tab), claims: UUID())?.isUnknown, false)
    }

    /// The main device can't take an approval from elsewhere, so nobody is asked for one that won't count.
    func testAnAskForAServerOnTheMainDeviceIsRefusedUpFront() throws {
        let file = MCPRegistry.file
        XCTAssertEqual(file.deletingLastPathComponent().path, dir.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "a test's own home")
        var there = MCPServer(name: "notes", source: "cluster")
        there.servedByHead = true
        try MCPRegistry.save(.init(servers: [there, MCPServer(name: "mine", command: "x")]))
        defer { try? FileManager.default.removeItem(at: file) }
        MCPShared.setClustered(true)
        let policy = AgentPolicyDocument(rules: [AgentPolicyRule(id: "ask", effect: .ask, reason: "Ask first", mcp: ["*/post"])])
        func outcome(_ server: String, _ tool: String) -> AgentPolicyOutcome {
            AgentPolicyGate.decide(CantripHomeActionRequest(kind: .mcp, server: server, tool: tool), guardrail: nil, approval: .automatic, label: "A tab", workdir: dir.path, policy: policy, evaluateHooks: false)
        }
        guard case .deny(let reason, _) = outcome("notes", "post") else { return XCTFail("\(outcome("notes", "post"))") }
        XCTAssertTrue(reason.contains("tab on the main device"), reason)
        guard case .ask = outcome("mine", "post") else { return XCTFail("its own server still asks") }
        guard case .allow = outcome("notes", "read") else { return XCTFail("\(outcome("notes", "read"))") }
    }

    /// The control of `ToolServerListGuard`: a list left in the shared home fails the test that left it.
    func testAListLeftInTheSharedHomeIsNamedAndRemoved() throws {
        XCTAssertTrue(isWatched)
        let shared = ToolServerListGuard.sharedList
        ToolServerListGuard.check("nothing left")
        try MCPRegistry.save(.init(servers: [MCPServer(name: "left", command: "x")]), to: shared)
        // This test's own list is empty all the same.
        XCTAssertNil(MCPRegistry.load())
        XCTExpectFailure("the guard's own failure") { ToolServerListGuard.check("a test that leaves one") }
        let left = FileManager.default.fileExists(atPath: shared.path)
        XCTAssertFalse(left)
        print("tool server list guard: a list left in the shared home is \(left ? "still there" : "refused and removed")")
    }
}
