import CantripCluster
import XCTest
@testable import Cantrip

/// What keeps a tab on its Mac, what a tool server's definition becomes on another one, and what the relay believes.
@MainActor
final class ClusterTabRulesXCTests: XCTestCase {
    // MARK: Pins

    func testToolsThatReadPrivateDataPinATabAndOrdinaryOnesDoNot() {
        let policy = PrivacyGateSettings()
        for (tool, input) in [("mcp__personal__mail_search", "{}"), ("personal-messages_read", nil), ("mcp__claude_ai_Gmail__search_threads", nil),
                              ("mcp__claude_ai_Google_Calendar__list_events", nil), ("mcp__cantrip_code__run_tool_script", "await tools.personal.mail_read()"),
                              ("Bash", "~/x/Scripts/messages-send --to someone"), ("Bash", "cantrip records 12 --json"),
                              ("Bash", "osascript -e 'tell application \"Mail\" to get subject of messages'"), ("Bash", "osascript <<E\ntell app \"Calendar\"\nE"),
                              ("Bash", "cantrip tab read $PARENT"), ("Bash", "/Apps/Cantrip tab ask \(ChatSession.cantripHomeID.uuidString) \"what's new\"")] as [(String, String?)] {
            XCTAssertNotNil(TabPin.reason(tool: tool, input: input, policy: policy), "\(tool) \(input ?? "")")
        }
        for (tool, input) in [("Bash", "git status"), ("Read", "/repo/Sources/MailView.swift"), ("Edit", "calendar.swift"), ("mcp__xcode__BuildProject", "{}"),
                              ("Bash", "git commit -m 'Cantrip Home opens faster'"), ("Edit", "run `cantrip records 12` and osascript for Mail"), ("Bash", "osascript -e 'beep'"),
                              ("Bash", "cantrip tab read \(UUID().uuidString) --turns 3"),
                              ("mcp__cantrip_code__run_tool_script", "await tools.github.search()")] as [(String, String?)] {
            XCTAssertNil(TabPin.reason(tool: tool, input: input, policy: policy), "\(tool) \(input ?? "")")
        }
    }

    func testATabThatReadAPinnedTabOrWasGivenPrivateContextStays() async throws {
        let reader = UUID(), other = UUID(), given = ChatSession(id: UUID())
        defer { for id in [reader, other, given.id] { TabDefaults.removeAll(for: id); TabPin.forget(id) } }
        let read = ToolActivity(id: "t", title: "Read a tab", toolName: "Bash", state: .succeeded, input: "cantrip tab read \(other.uuidString)", output: "", fileChanges: [], terminalCommand: nil)
        TabPin.note(read, tab: reader)
        XCTAssertNil(TabPin.reason(reader), "control: the other tab holds nothing private")
        TabPin.pin(other, "It used Mail.")
        TabPin.note(read, tab: reader)
        XCTAssertNotNil(TabPin.reason(reader))

        given.selectionContext = .init(text: "some code", appName: "Xcode")
        _ = given.consumeStagedContext(onto: "What is this?", backendKind: .claudeCode)
        XCTAssertNil(TabPin.reason(given.id), "control")
        given.selectionContext = .init(text: "a letter", appName: "Mail")
        _ = given.consumeStagedContext(onto: "What is this?", backendKind: .claudeCode)
        XCTAssertNotNil(TabPin.reason(given.id))
    }

    // MARK: What arrives

    func testATabFromAMemberIsCheckedBeforeItIsSaved() async throws {
        let id = UUID(), run = UUID(), d = UserDefaults.standard
        defer { TabDefaults.removeAll(for: id); d.removeObject(forKey: TabDefaults.queuePaused(id)); d.removeObject(forKey: "sessionTab-\(id.uuidString)") }
        func bundle(_ kinds: [RunJournal.EventKind]) throws -> TabBundle {
            let events = try kinds.enumerated().map { n, kind in
                var e = RunJournal.Event(sessionID: id, runID: run, kind: kind)
                if kind == .turnStarted { (e.prompt, e.workdir) = ("Do it", "/elsewhere") }
                if kind == .interruption { e.reason = "The backend failed" }
                return TabBundle.Event(seq: UInt64(n + 1), at: 1_800_000_000, run: run, kind: kind.rawValue, payload: String(decoding: try RunJournal.encoder.encode(e), as: UTF8.self))
            }
            return TabBundle(id: id, fromDevice: "desk-b", fromPath: "/elsewhere", fromCache: "/c", settings: try PropertyListSerialization.data(fromPropertyList: ["sandboxMode": "off"], format: .xml, options: 0),
                             messages: [], events: events, lastSeq: 9, queuePaused: false, outcome: nil, deleted: [], work: nil, stayed: [], backend: "claudeCode", backendInherited: false, attachments: [], checkedAt: 0)
        }
        func stage(_ b: TabBundle, _ more: [String: Any]) async throws -> String? {
            let move = UUID().uuidString, file = ClusterRunner.file(move, "tab")
            try PrivateFile.write(try JSONEncoder().encode(b), to: file)
            do {
                _ = try await ClusterRunner.shared.perform("stage", ["id": id.uuidString, "move": move, "epoch": 2, "tab": try ClusterRunner.hash(file)].merging(more) { $1 })
                let goesOn = ClusterRunner.shared.state.staged[id.uuidString]?.runKnown
                _ = try await ClusterRunner.shared.perform("discard", ["id": id.uuidString])
                return goesOn == true ? nil : "waits"
            } catch { return (error as? ClusterError)?.code ?? "\(error)" }
        }
        let open = try bundle([.turnStarted]), failed = try bundle([.turnStarted, .interruption]), done = try bundle([.turnStarted, .result])
        // Its open run goes on here only when the coordinator knows who asked for it.
        let known = try await stage(open, ["known": [TabBundle.fingerprint("Do it ")]]), another = try await stage(open, ["known": [TabBundle.fingerprint("Do that")]])
        XCTAssertEqual([known, another], [nil, "waits"])
        let codes = [try await stage(open, [:]), try await stage(open, ["trusted": true]), try await stage(failed, [:]), try await stage(done, [:]), try await stage(done, ["key": "github.com/a/b"])]
        XCTAssertEqual(codes, ["waits", nil, nil, nil, "other-project"])

        d.set(["sandboxMode": "workspaceWrite"], forKey: "sessionTab-\(id.uuidString)")
        try failed.save(folder: "/here", keepsBackend: false, sectionID: nil, trusted: false)
        XCTAssertEqual(d.dictionary(forKey: "sessionTab-\(id.uuidString)")?["sandboxMode"] as? String, "workspaceWrite")
        XCTAssertTrue(d.bool(forKey: TabDefaults.queuePaused(id)))
        let saved = try XCTUnwrap(try StateStore.shared.sessionEvents(sessionID: id).first.flatMap { TabPin.decode($0.payload) })
        XCTAssertEqual(saved.workdir, "/here", "a run that waits for Continue goes on in the folder it has here")
        try failed.save(folder: "/here", keepsBackend: false, sectionID: nil, trusted: true)
        XCTAssertEqual(d.dictionary(forKey: "sessionTab-\(id.uuidString)")?["sandboxMode"] as? String, "off", "control: the coordinator's word counts")
        XCTAssertFalse(d.bool(forKey: TabDefaults.queuePaused(id)))
    }

    func testARelayedRequestCarriesNoProofOfWhoAsks() {
        let sent = ["Authorization": "Bearer x", "cookie": "a", LocalClientKey.header: "k", "x-cantrip-approval-nonce": "n", "x-cantrip-signature": "s", "x-forwarded-for": "192.0.2.1",
                    "x-real-ip": "192.0.2.1", "x-new-secret": "?", "Content-Type": "application/json", "last-event-id": "4", "idempotency-key": "i"]
        XCTAssertEqual(Set(RemoteControlServer.relayedHeaders(sent).keys), ["Content-Type", "last-event-id", "idempotency-key"])
    }

    // MARK: Tool servers

    func testAToolServersPathsBecomeThisMacs() {
        let there: [String: Any] = ["command": "/opt/tools/bin/python3", "cwd": "/Users/first/work",
                                    "args": ["/Users/first/code/app/Scripts/mcp-on-demand", "--", "/Users/first/work/server.py", "/Users/firsthand", "--flag"],
                                    "env": ["DATA": "/Users/first/data", "MODE": "x"]]
        let here = ClusterBundles.localized(there, launcher: "/Apps/Cantrip/mcp-on-demand", home: "/Users/second") { $0 == "/usr/bin/python3" }
        XCTAssertEqual(here["args"] as? [String], ["/Apps/Cantrip/mcp-on-demand", "--", "/Users/second/work/server.py", "/Users/second", "--flag"])
        XCTAssertEqual(here["command"] as? String, "/usr/bin/python3", "the launcher runs on the system's Python")
        XCTAssertEqual(here["cwd"] as? String, "/Users/second/work")
        XCTAssertEqual(here["env"] as? [String: String], ["DATA": "/Users/second/data", "MODE": "x"])

        // A server with a runtime of its own keeps naming it, so a missing one is reported.
        let own = ClusterBundles.localized(["command": "/Users/first/music/.venv/bin/python", "args": ["/Users/first/music/server.py"]],
                                           launcher: "/L", home: "/Users/second") { _ in false }
        XCTAssertEqual(own["command"] as? String, "/Users/second/music/.venv/bin/python")
        let node = ClusterBundles.localized(["command": "/usr/bin/python3", "args": ["/opt/homebrew/opt/node@22/bin/node", "/Users/first/x/cli.mjs"]],
                                            launcher: "/L", home: "/Users/second") { $0 == "/usr/local/bin/node" }
        XCTAssertEqual(node["args"] as? [String], ["/usr/local/bin/node", "/Users/second/x/cli.mjs"])
        let remote = ClusterBundles.localized(["url": "https://example.com/Users/first/mcp"], launcher: "/L", home: "/Users/second")
        XCTAssertEqual(remote["url"] as? String, "https://example.com/Users/first/mcp")
    }

    // MARK: Benchmarks

    func testABenchmarkIsSeenByItsScriptAndAnUnreadableListCountsAsOne() throws {
        let idle = "  12 /usr/sbin/cfprefsd\n  13 /opt/bin/python3 server.py\n"
        XCTAssertNil(ClusterRunner.protectedProcess(["example_bench"]) { idle })
        XCTAssertEqual(ClusterRunner.protectedProcess(["example_bench"]) { idle + "  14 /opt/bin/python3 tools/Example_Bench.py run\n" }, "example_bench")
        XCTAssertNotNil(ClusterRunner.protectedProcess(["example_bench"]) { nil })
        XCTAssertNil(ClusterRunner.protectedProcess([]) { nil }, "no names, nothing to protect")

        // The real process list: a script under another program's name.
        let name = "bench-\(UUID().uuidString.lowercased())"
        // A busy Mac can take longer than the check waits, which counts as running: ask again then.
        func check() -> String? {
            var found = ClusterRunner.protectedProcess([name])
            for _ in 0..<5 where found != nil && found != name { found = ClusterRunner.protectedProcess([name]) }
            return found
        }
        XCTAssertNil(check())
        let script = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).sh")
        try "sleep 20\n".write(to: script, atomically: true, encoding: .utf8)
        let process = Process()
        (process.executableURL, process.arguments) = (URL(fileURLWithPath: "/bin/sh"), [script.path])
        try process.run()
        defer { process.terminate(); try? FileManager.default.removeItem(at: script) }
        XCTAssertEqual(check(), name)
    }

    // MARK: The relay

    private func ask(_ member: TestCluster.Member, _ relay: ClusterRelay, _ route: String, _ body: [String: Any], signer: TestCluster.Member? = nil) async throws -> (status: Int, json: [String: Any]) {
        let m = try XCTUnwrap(member.agent.membership)
        let agent = ClusterMember(host: (signer ?? member).host) { request in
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

    func testTheRelayAnswersOnlyItsMemberAndTakesEachResultOnce() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b"), c = try await cluster.join("desk-c")
        let relay = ClusterRelay()
        (relay.host, relay.waitSeconds, relay.protected) = (cluster.host, 0.2, { ["example-bench"] })
        let id = b.agent.membership!.deviceId, key = b.agent.membership!.coordinatorKey

        let stranger = try await ask(b, relay, "relay/poll", ["nonce": "n"], signer: c)
        XCTAssertNotEqual(stranger.status, 200, "signed with another device's key")

        var nonce = ClusterCrypto.randomNonceText()
        let first = try await ask(b, relay, "relay/poll", ["nonce": nonce, "busy": "example-bench"])
        func calls(_ json: [String: Any]) throws -> [String: Any] {
            let payload = try XCTUnwrap(json["payload"] as? String), signature = try XCTUnwrap(json["signature"] as? String)
            XCTAssertTrue(ClusterCrypto.verify(try ClusterRelay.signedText(id, nonce, payload), signature: signature, publicKey: key))
            XCTAssertFalse(ClusterCrypto.verify(try ClusterRelay.signedText(id, "another", payload), signature: signature, publicKey: key), "an old answer can't be replayed")
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
        }
        let hello = try calls(first.json)
        XCTAssertEqual(hello["protected"] as? [String], ["example-bench"])
        XCTAssertEqual(relay.busy(id), "example-bench")

        var got: [String] = []
        let call = relay.start(id, ["kind": "step", "op": "describe"]) { got.append(String(decoding: $0.data, as: UTF8.self)); return true }
        nonce = ClusterCrypto.randomNonceText()
        let next = try calls(try await ask(b, relay, "relay/poll", ["nonce": nonce, "session": hello["session"]!, "seen": 0]).json)
        XCTAssertEqual((next["calls"] as? [[String: Any]])?.first?["call"] as? String, call)
        XCTAssertNil(relay.busy(id))
        func result(_ from: TestCluster.Member, _ seq: Int, _ text: String, end: Bool) async throws {
            _ = try await ask(from, relay, "relay/result/\(call)", ["seq": seq, "status": 200, "data": Data(text.utf8).base64EncodedString(), "end": end])
        }
        try await result(c, 0, "forged", end: true)
        try await result(b, 0, "one", end: false)
        try await result(b, 0, "one", end: false) // Its answer was lost, so it is sent again.
        try await result(b, 1, "two", end: true)
        XCTAssertEqual(got, ["one", "two"])

        // Files of a move: only its source writes.
        let move = UUID().uuidString, data = ["data": Data("x".utf8).base64EncodedString()]
        relay.beginTransfer(move, writer: id, reader: "desk-a")
        defer { relay.endTransfer(move) }
        let mine = try await ask(b, relay, "transfer/\(move)/tab/0", data), other = try await ask(c, relay, "transfer/\(move)/tab/0", data)
        XCTAssertEqual(mine.status, 200, "\(mine.json)")
        XCTAssertEqual(other.status, 404)
    }
}
