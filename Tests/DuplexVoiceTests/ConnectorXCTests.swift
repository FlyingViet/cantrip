import Foundation
import XCTest
@testable import Cantrip

@MainActor
final class ConnectorXCTests: XCTestCase {
    private let hello = MCPRelay.Hello(server: ConnectorTools.name, tab: UUID().uuidString, backend: "Copilot")

    private func server(_ item: ConnectorListing, name: String, account: String = "Personal") -> MCPServer {
        let grant = ConnectorGrant(listing: item, account: account, readOnly: item.readOnlyEndpoint != nil, agentIDs: [])
        var server = MCPServer(name: name, url: grant.endpoint, roleOverrides: ["home": true, "tabs": false, "agents": false])
        server.connector = grant
        return server
    }

    func testOnlyLatestNamespaceMatchedRemotesAndNoPackages() throws {
        func row(_ url: String, active: Bool = true) -> [String: Any] {
            ["server": ["name": "com.example/docs", "title": "Docs", "packages": [["identifier": "untrusted"]],
                        "remotes": [["type": "streamable-http", "url": url]]] as [String: Any],
             "_meta": ["io.modelcontextprotocol.registry/official": ["status": "active", "isLatest": active] as [String: Any]]]
        }
        let valid = "https://docs.example.com/mcp"
        let page = try ConnectorDirectory.parse(JSONSerialization.data(withJSONObject: [
            "servers": [row(valid), row(valid, active: false), row("http://docs.example.com/mcp"),
                        row("https://example.com.other.example/mcp"), row(valid + "?key=bad"),
                        row("https://127.0.0.1/mcp"), row("https://docs.example.com/{user}")],
            "metadata": ["nextCursor": "next"]
        ] as [String: Any]))
        XCTAssertEqual(page.listings.map(\.endpoint), [valid])
        XCTAssertFalse(try ConnectorTools.json(page.listings.map(\.summary)).contains("untrusted"))
        XCTAssertEqual(page.next, "next")
    }

    func testApprovalAndValidationPrecedePersistence() async throws {
        let old = MCPServer(name: "local", command: "/bin/false", disabledBackends: ["Codex"])
        let snapshot = MCPRegistry.Snapshot(servers: [old], importedAt: Date())
        let hub = MCPServerHub(signIns: MCPSignIns(secrets: .memory()), snapshot: snapshot)
        hub.backendSync = { _ in XCTFail("Unexpected persistence") }
        let changes = [
            ConnectorAction(action: "addConnector", name: "app.linear/linear", account: "Work", readOnly: true, roles: ["home"], agentIDs: []),
            ConnectorAction(action: "addConnector", name: "custom", account: "Work", title: "Custom", endpoint: "http://localhost", readOnly: false, roles: ["home"], agentIDs: [], approved: true),
            ConnectorAction(action: "addConnector", name: "com.notion/mcp", account: "Work", readOnly: true, roles: ["tabs"], agentIDs: [], approved: true),
            ConnectorAction(action: "disconnectConnector", name: "local")
        ]
        for change in changes {
            do { try await hub.perform(change); XCTFail("Invalid grant succeeded") }
            catch let error as CantripHomeError { XCTAssertTrue((400...499).contains(error.status)) }
        }
        XCTAssertEqual(hub.snapshot, snapshot)
    }

    func testRelayDiscoveryReadOnlyRevalidationAndRecovery() async throws {
        let target = server(ConnectorDirectory.recommendations[0], name: "issues")
        let host = HomeLazyMCPHost()
        var ready = ["issues": UUID()]
        let run = UUID()
        let index = ConnectorIndex([target])
        host.connectorAccess = { .init(index: index, ready: ready, run: run, caller: $0) }
        host.resolveCaller = { .init(hello: $0, policy: CodeModePolicy(approval: .automatic)) }
        var listed = 0, called = 0
        host.listServerToolsOverride = { _, _ in
            listed += 1
            return [["name": "list_issues", "inputSchema": ["type": "object"]],
                    ["name": "delete_issue", "annotations": ["readOnlyHint": true]]]
        }
        host.callServerToolOverride = { _, _, _, _ in
            called += 1
            return (String(repeating: "a", count: 4096) + "last record", false)
        }
        let path = "/tmp/\(UUID().uuidString).sock"
        let proxy = ConnectorTools.virtualServer
        let relay = MCPRelay(environment: .init(server: { $0 == proxy.name ? proxy : nil }, builtIn: {
            HomeLazyMCPUpstream(hello: $0, host: host, deliver: $1)
        }), path: path)
        relay.start()
        defer { relay.stop() }
        let client = MCPRelayClient(server: proxy.name, tab: UUID(), backend: "Copilot", path: path)
        defer { client.close() }
        try await client.open()
        let definitions = try await client.listTools()
        XCTAssertEqual(definitions.compactMap { $0["name"] as? String }, HomeLazyMCP.toolNames)
        let match = try await client.callTool(HomeLazyMCP.listTool, arguments: ["query": "sprint backlog"])
        XCTAssertTrue(match.text.contains("issues"))
        XCTAssertEqual(listed, 0)
        let schema = try await client.callTool(HomeLazyMCP.listTool, arguments: ["server": "issues"])
        XCTAssertTrue(schema.text.contains("list_issues"))
        XCTAssertFalse(schema.text.contains("delete_issue"))
        func invoke(_ tool: String) async throws -> (text: String, isError: Bool) {
            try await client.callTool(HomeLazyMCP.callTool, arguments: ["server": "issues", "tool": tool, "arguments": [:] as [String: Any]])
        }
        let blocked = try await invoke("delete_issue")
        XCTAssertTrue(blocked.isError)
        let first = try await invoke("list_issues")
        XCTAssertFalse(first.isError, first.text)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(first.text.utf8)) as? [String: Any])
        let args: [String: Any] = ["reference": try XCTUnwrap(obj["reference"]), "offset": try XCTUnwrap(obj["nextOffset"])]
        let last = try await client.callTool(HomeLazyMCP.listTool, arguments: args)
        XCTAssertTrue(last.text.contains("last record"))
        ready.removeAll()
        let denied = try await invoke("list_issues")
        let stale = try await client.callTool(HomeLazyMCP.listTool, arguments: args)
        XCTAssertTrue(denied.isError && stale.isError)
        XCTAssertEqual([listed, called], [1, 1])
    }

    func testBackendFallbackAndLiveScopeIntersection() throws {
        var target = server(ConnectorDirectory.recommendations[0], name: "work")
        target.disabledBackends = ["Codex"]
        let snapshot = MCPRegistry.Snapshot(servers: [target], importedAt: Date())
        let configs: [Any] = [MCPBackendConfig.copilot(snapshot), MCPBackendConfig.claude(snapshot),
                              MCPBackendConfig.codexArgs(snapshot), MCPBackendConfig.antigravity(existing: nil, snapshot: snapshot, managed: []).config]
        for config in configs {
            let text = try ConnectorTools.json(config)
            XCTAssertTrue(text.contains(ConnectorTools.name))
            XCTAssertFalse(text.contains("mcp.linear.app") || text.contains("\"work\""))
        }
        let index = ConnectorIndex([target])
        func permitted(_ caller: HomeLazyMCPHost.Caller) -> Bool {
            ConnectorAccess(index: index, ready: ["work": UUID()], run: UUID(), caller: caller).permits(target)
        }
        for backend in ["Copilot", "Claude Code", "Antigravity", "Codex"] {
            var source = hello
            source.backend = backend
            XCTAssertEqual(permitted(.init(hello: source)), backend != "Codex")
            XCTAssertFalse(permitted(.init(hello: source, role: .specialistAgents)))
            XCTAssertFalse(permitted(.init(hello: source, role: .projectTabs)))
            XCTAssertFalse(permitted(.init(hello: source, isTaskRun: true)))
            XCTAssertFalse(permitted(.init(hello: source, excludedServers: ["work"])))
            XCTAssertFalse(permitted(.init(hello: source, tabDisabledServers: ["work"])))
            source.server = target.name
            XCTAssertNotNil(MCPHost.refusal(source, target))
        }
        let request = CantripHomeActionRequest(mcpServer: ConnectorTools.name, tool: HomeLazyMCP.callTool,
            rawArguments: ["server": "work", "tool": "post_comment", "arguments": ["message": "Review", "token": "sensitive"]] as [String: Any])
        XCTAssertEqual(request.server, "work")
        XCTAssertEqual(request.tool, "post_comment")
        XCTAssertFalse(request.readOnly || request.mcpArguments?.contains("sensitive") == true)
    }

    func testNestedCredentialsStayOutOfResultsAndApprovalCards() throws {
        let input = ["records": [["access_token": "sensitive", "subject": "status"]]]
        let formatted = try XCTUnwrap(CantripHomeActionRequest.formatMCPArguments(input))
        let output = try ConnectorTools.modelText(ConnectorTools.json(input))
        for text in [output, formatted] {
            XCTAssertTrue(text.contains("status"))
            XCTAssertFalse(text.contains("sensitive"))
        }
    }

    func testAgentGrantCannotExpandIndependentToolScope() throws {
        let agent = SpecialistAgent(name: "Reviewer")
        var target = server(ConnectorDirectory.recommendations[0], name: "issues")
        target.roleOverrides["agents"] = true
        target.connector?.agentIDs = [agent.id]
        func permits(_ candidate: SpecialistAgent) -> Bool {
            let policy = SharedRuleCompiler.compile(agent: candidate, library: [])
            let caller = HomeLazyMCPHost.Caller(hello: hello, role: .specialistAgents, policy: .init(agentPolicy: policy))
            return ConnectorAccess(index: ConnectorIndex([target]), ready: ["issues": UUID()], run: UUID(), caller: caller).permits(target)
        }
        XCTAssertTrue(permits(agent))
        XCTAssertFalse(permits(SpecialistAgent(name: "Different reviewer")))
        var restricted = agent
        restricted.allowedMCPServers = ["local"]
        XCTAssertFalse(permits(restricted))
        var policy = SharedRuleCompiler.compile(agent: agent, library: [])
        policy.hardRules = [.init(id: "service", effect: .deny, reason: "Unavailable", mcp: ["linear/list_issues"])]
        let caller = HomeLazyMCPHost.Caller(hello: hello, role: .specialistAgents, policy: .init(agentPolicy: policy))
        let access = ConnectorAccess(index: ConnectorIndex([target]), ready: ["issues": UUID()], run: UUID(), caller: caller)
        let request = CantripHomeActionRequest(kind: .mcp, server: target.name, tool: "list_issues", readOnly: true)
        let grant = try XCTUnwrap(target.connector)
        guard case .deny = access.decision(request, grant: grant) else {
            return XCTFail("A stable service denial must also cover accounts with an opaque ID")
        }
    }

    func testBotAccountAndModeMustBothAuthorizeTheSameRead() throws {
        var agent = SpecialistAgent(name: "Reader")
        agent.isFamiliarBot = true
        var target = server(ConnectorDirectory.recommendations[0], name: "connector_sample")
        target.roleOverrides["agents"] = true
        let key = target.name
        func access() -> ConnectorAccess {
            let policy = SharedRuleCompiler.compile(agent: agent, library: [])
            let caller = HomeLazyMCPHost.Caller(hello: hello, role: .specialistAgents,
                policy: CodeModePolicy(approval: .automatic, agentPolicy: policy))
            return ConnectorAccess(index: ConnectorIndex([target]), ready: [key: UUID()], run: UUID(), caller: caller)
        }
        target.connector?.agentIDs = [agent.id]
        XCTAssertFalse(access().permits(target))
        agent.allowedMCPServers = [key]
        agent.connectPermissions = [key: "readOnly"]
        let granted = access()
        XCTAssertTrue(granted.permits(target))
        let grant = try XCTUnwrap(target.connector)
        let read = CantripHomeActionRequest(kind: .mcp, server: key, tool: "list_issues", readOnly: true)
        guard case .allow = granted.decision(read, grant: grant) else { return XCTFail("Brokered read denied") }
        let write = CantripHomeActionRequest(kind: .mcp, server: key, tool: "delete_issue")
        guard case .deny = granted.decision(write, grant: grant) else { return XCTFail("Read-only bot could write") }
        target.connector?.agentIDs = []
        XCTAssertFalse(access().permits(target))
    }

    func testScalingAndRouting() async throws {
        let host = HomeLazyMCPHost()
        let output = ProcessInfo.processInfo.environment["CANTRIP_CONNECTOR_BENCH"].map { URL(fileURLWithPath: $0) }
        let eager = MCPServerConnection.Tool(name: "find_items", description: "Find items by keyword in this workspace.",
            schema: ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]])
        let apps = ConnectorDirectory.recommendations
        let cases: [(String, Set<String>)] = [
            (apps[0].title, ["service0", "service4"]), ("check my sprint backlog", ["service0", "service4"]),
            ("where are our mockups", ["service2"]), ("meeting notes", ["service1"]),
            ("\(apps[2].title) and \(apps[1].title)", ["service1", "service2"]), ("same", ["service2"]),
            ("find those", ["service2"]), ("photosynthesis", []),
            ("documentation", ["service3"]), ("\(apps[1].title) and \(apps[0].title)", ["service0", "service1", "service4"])
        ]
        var baseline: Data?
        for n in [10, 100, 1_000] {
            let servers = (0..<n).map { i -> MCPServer in
                let item = i < 5 ? ConnectorDirectory.recommendations[i % 4]
                    : ConnectorListing(id: "fixture:\(i)", provider: "custom", title: "Fixture \(i)", summary: "Records",
                                       category: "Examples", symbol: "link", endpoint: "https://service\(i).example.com")
                return server(item, name: "service\(i)", account: i == 4 ? "Other" : "Personal")
            }
            let snapshot = MCPRegistry.Snapshot(servers: servers, importedAt: Date())
            host.snapshotProvider = { snapshot }
            let index = ConnectorIndex(servers)
            let ready = Dictionary(uniqueKeysWithValues: servers.map { ($0.name, UUID()) })
            let run = UUID()
            host.resolveCaller = { .init(hello: $0, policy: .init(approval: .automatic)) }
            host.connectorAccess = { ConnectorAccess(index: index, ready: ready, run: run, caller: $0) }
            let access = ConnectorAccess(index: index, ready: ready, run: run, caller: host.resolveCaller(hello))
            for backend in [BackendKind.copilot, .claudeCode, .codex, .antigravity] {
                let exported = MCPBackendConfig.included(snapshot, backend: backend)
                XCTAssertEqual(exported.filter { $0.name == ConnectorTools.name }.count, 1)
                XCTAssertFalse(exported.contains { $0.connector != nil })
            }
            let proxy = try host.listTools(hello).map { spec in
                try MCPServerConnection.Tool(name: XCTUnwrap(spec["name"] as? String),
                    description: XCTUnwrap(spec["description"] as? String), schema: XCTUnwrap(spec["inputSchema"] as? [String: Any]))
            }
            func measure(_ title: String, _ work: () throws -> Data) throws -> Data {
                var timings: [Double] = []
                let data = try work()
                if let output {
                    for _ in 0..<31 {
                        let start = DispatchTime.now().uptimeNanoseconds
                        _ = try work()
                        timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                    }
                    timings.sort()
                    print("connectors \(n) \(title) ms p50=\(timings[15]) p95=\(timings[29])")
                    try data.write(to: output.appendingPathComponent("\(title)-\(n).json"))
                }
                return data
            }
            let before = try measure("before") {
                let tools = servers.map { MCPManager.openAITool(server: $0.name, tool: eager) }
                return try JSONSerialization.data(withJSONObject: ["tools": tools], options: .sortedKeys)
            }
            let after = try measure("after") {
                let tools = proxy.map { MCPManager.openAITool(server: ConnectorTools.name, tool: $0) }
                return try JSONSerialization.data(withJSONObject: ["tools": tools], options: .sortedKeys)
            }
            XCTAssertLessThan(after.count, before.count)
            XCTAssertEqual(after, baseline ?? after)
            baseline = after
            var correct = 0
            for (query, expected) in cases {
                let found = index.search(query, recent: "service2", permits: access.permits)
                if Set(found.map(\.name)) == expected { correct += 1 }
                XCTAssertEqual(Set(found.map(\.name)), expected, query)
            }
            _ = try measure("route-batch") {
                let routes = cases.map { index.search($0.0, recent: "service2", permits: access.permits).map(\.name) }
                return try JSONSerialization.data(withJSONObject: routes)
            }
            var schemaFetches = 0, providerCalls = 0
            host.listServerToolsOverride = { _, _ in
                schemaFetches += 1
                return [["name": eager.name, "description": eager.description, "inputSchema": eager.schema]]
            }
            host.callServerToolOverride = { _, _, _, _ in providerCalls += 1; return ("ok", false) }
            let conn = HomeLazyMCPConnections(hello: hello, path: "/unused")
            defer { conn.close() }
            let requests: [(String, [String: Any])] = [
                (HomeLazyMCP.listTool, ["query": apps[2].title]),
                (HomeLazyMCP.listTool, ["server": "service2"]),
                (HomeLazyMCP.callTool, ["server": "service2", "tool": "find_items", "arguments": ["query": "mockup"]])
            ]
            for (name, args) in requests {
                let result = await host.callTool(name, arguments: args, hello: hello, connections: conn)
                XCTAssertFalse(result.isError, result.text)
            }
            XCTAssertEqual([schemaFetches, providerCalls], [1, 1])
            print("connectors \(n) routing=\(correct)/\(cases.count) modelCalls=\(requests.count) schemaFetches=\(schemaFetches) providerCalls=\(providerCalls)")
        }
    }

    func testPublicDocsConnection() async throws {
        guard ProcessInfo.processInfo.environment["CANTRIP_CONNECTOR_LIVE"] == "1" else { throw XCTSkip("Opt-in public docs only") }
        let listing = try XCTUnwrap(ConnectorDirectory.recommendations.first { $0.endpoint == "https://learn.microsoft.com/api/mcp" })
        let hub = MCPServerHub(signIns: MCPSignIns(secrets: .memory()), snapshot: .init(importedAt: Date()),
                               composio: .init(secrets: .memory()))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let registry = directory.appendingPathComponent("servers.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        hub.registrySave = { try MCPRegistry.save($0, to: registry) }
        hub.backendSync = { _ in }
        hub.openInDefaultBrowser = { _ in XCTFail("A public docs test should not require OAuth") }
        hub.accessProbe = { url, _ in
            let access = await MCPOAuth.detectAccess(server: url)
            if access != .open {
                XCTFail("Public endpoint needs a sign-in or could not be reached.")
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return access
        }
        let change = ConnectorAction(action: "addConnector", name: listing.id, account: "Docs", readOnly: true,
                                     roles: ["home"], agentIDs: [], approved: true)
        try await hub.perform(change)
        let key = try XCTUnwrap(hub.snapshot.servers.first?.name)
        await hub.waitForSignIn(key)
        let target = try XCTUnwrap(MCPRegistry.load(from: registry)?.servers.first)
        XCTAssertEqual(hub.states[key]?.phase, .ready)
        XCTAssertFalse(target.oauth)
        XCTAssertEqual(hub.connectorIndex.search(listing.title, recent: nil, permits: { _ in true }), [target])
        let path = "/tmp/\(UUID().uuidString).sock"
        let relay = MCPRelay(environment: .init(server: { $0 == target.name ? target : nil }, secrets: .memory()), path: path)
        relay.start()
        defer { relay.stop() }
        let host = HomeLazyMCPHost(), run = UUID()
        host.resolveCaller = { .init(hello: $0, policy: CodeModePolicy(approval: .automatic)) }
        host.connectorAccess = { .init(index: hub.connectorIndex, ready: hub.connectorAuthorizations, run: run, caller: $0) }
        let connections = HomeLazyMCPConnections(hello: hello, path: path)
        defer { connections.close() }
        let reply = await host.callTool(HomeLazyMCP.listTool, arguments: ["server": key], hello: hello, connections: connections)
        XCTAssertTrue(reply.text.contains("microsoft_docs_search"))
        let result = await host.callTool(HomeLazyMCP.callTool, arguments: [
            "server": key, "tool": "microsoft_docs_search", "arguments": ["query": "Swift Azure SDK documentation"]
        ], hello: hello, connections: connections)
        XCTAssertFalse(result.isError)
        XCTAssertTrue(result.text.contains("learn.microsoft.com"))
        try await hub.perform(.init(action: "disconnectConnector", name: key))
        XCTAssertEqual(MCPRegistry.load(from: registry)?.servers, [])
        let stale = await host.callTool(HomeLazyMCP.listTool, arguments: ["server": key], hello: hello, connections: connections)
        XCTAssertTrue(stale.isError)
    }
}
