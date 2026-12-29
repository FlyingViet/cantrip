import CantripCluster
import os
import XCTest
@testable import Cantrip

/// What keeps a tab on its Mac, what a tool server's definition becomes on another one, and what the relay believes.
@MainActor
final class ClusterTabRulesXCTests: XCTestCase {
    /// What a staged tab leaves in the cluster's folder would read as a cluster to the next suite.
    override func tearDown() async throws { ClusterHost.shared.eraseForTests() }

    // MARK: Actions outside the device

    /// What leaves the device and can't be taken back is written down for the cluster; the rest isn't.
    func testOnlyActionsOutsideTheDeviceAreRecorded() {
        func kind(_ command: String) -> String? { CantripHomeActionPolicy.outsideAction(.init(claudeTool: "Bash", input: ["command": command]), workdir: "/tmp")?.kind }
        let send = "push"
        XCTAssertEqual(kind("git \(send) origin main"), "git-push")
        XCTAssertEqual(kind("cd /tmp && make test && git -C repo \(send)"), "git-push")
        XCTAssertEqual(kind("bash -c 'gh workflow run x'"), "github")
        XCTAssertEqual(kind("kubectl apply -f x.yaml"), "deploy")
        XCTAssertEqual(kind("messages-send someone hi"), "message")
        for local in ["git commit -m 'git \(send) later'", "rm -rf build", "swift test", "gh pr view 3", "defaults write a b c", "echo gh workflow run x"] { XCTAssertNil(kind(local), local) }
        func tool(_ name: String) -> String? { CantripHomeActionPolicy.outsideAction(.init(claudeTool: name, input: ["title": "x"]), workdir: "/tmp")?.kind }
        XCTAssertEqual(tool("mcp__tracker__create_issue"), "tool")
        XCTAssertNil(tool("mcp__tracker__get_issue"))
    }

    /// One device: the gate's own word stands.
    func testWithoutAClusterNothingIsRecordedOrRefused() {
        OutsideActions.setRole(nil)
        let call = CantripHomeActionRequest(claudeTool: "Bash", input: ["command": "gh workflow run x"])
        XCTAssertEqual(OutsideActions.gate(call, tab: UUID(), label: "T", workdir: "/tmp", .prompt), .prompt)
    }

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

    /// Two tools that finish at once: neither may go on before the tab is pinned.
    func testATabIsPinnedForEveryoneWhoWasToldSo() {
        let ids = (0..<60).map { _ in UUID() }, missed = OSAllocatedUnfairLock(initialState: 0)
        defer { for id in ids { TabDefaults.removeAll(for: id); TabPin.forget(id) } }
        for id in ids {
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                TabPin.pin(id, "It used Mail.")
                if TabPin.reason(id) == nil { missed.withLock { $0 += 1 } }
            }
        }
        XCTAssertEqual(missed.withLock { $0 }, 0)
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

    /// The Mac that starts a benchmark on another one over SSH isn't the one that measures.
    func testABenchmarkStartedOverSSHMarksTheDeviceItRunsOn() {
        func mark(_ line: String) -> String? { ClusterRunner.protectedProcess(["game_boot", "example_bench"]) { "  12 /usr/sbin/cfprefsd\n  14 \(line)\n" } }
        let work = "rm -f /tmp/x.sock; M=~/Builds/x; cd $M && timeout 500 /opt/bin/python3 tools/example_bench.py run --exe $M/game_boot-1"
        for sent in ["/usr/bin/ssh -F /tmp/lan.conf desk-b \(work)", "ssh desk-b \(work)", "/bin/zsh -c cd /tmp && ssh desk-b '\(work)'", "timeout 900 ssh desk-b \(work)",
                     "/Apps/Cantrip fleet ssh desk-b -- \(work)", "/Apps/Cantrip fleet run --cap perf -- \(work)", "scp /tmp/example_bench.py desk-b:/tmp/",
                     "/usr/bin/rsync -a desk-b:Builds/example_bench/ /tmp/out"] {
            XCTAssertNil(mark(sent), sent)
        }
        // Control: what the other Mac's own list has, and what runs here although a copy or another device is part of it.
        for here in ["zsh -c \(work)", "timeout 500 /opt/bin/python3 tools/example_bench.py run", "./clock game_boot-1 250 /tmp/clock.jsonl",
                     "/bin/sh -c rsync -a desk-b:data /tmp/data; python3 example_bench.py", "python3 example_bench.py --copy-to ssh desk-b", "/usr/bin/ssh-agent -l example_bench"] {
            XCTAssertNotNil(mark(here), here)
        }
    }

    // MARK: Leaving on purpose

    nonisolated static func carry(to coordinator: ClusterHost) -> ClusterMember.Transport {
        { request in
            let headers = Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) })
            let reply = coordinator.handle(method: request.httpMethod ?? "GET", path: request.url!.path, headers: headers, body: request.httpBody ?? Data())
            return (try JSONSerialization.data(withJSONObject: reply.body), reply.status)
        }
    }

    /// What Cantrip calls before it starts itself again, from a real member to a real coordinator.
    @MainActor
    func testAMemberSaysItRestartsBeforeCantripRelaunches() async throws {
        let cluster = TestCluster(), hook = RemoteMaintenance.willRelaunch
        defer { RemoteMaintenance.willRelaunch = hook; cluster.tearDown() }
        let b = try await cluster.join("desk-b"), id = b.agent.membership!.deviceId
        func away() -> ClusterOutages.Away? { cluster.host.withKernel { $0.outages.away[id]?.kind } ?? nil }
        XCTAssertNil(away())
        // The app waits on its main thread, so neither the request nor what carries it may need that thread.
        let quitting = ClusterMember(host: b.host, send: Self.carry(to: cluster.host))
        RemoteMaintenance.willRelaunch = { quitting.leavesNow(.restart) }
        RemoteMaintenance.willRelaunch?()
        XCTAssertEqual(away(), .restart)
        let answered = DispatchSemaphore(value: 0)
        Task.detached { _ = try? await ClusterMember.http(URLRequest(url: URL(string: "http://127.0.0.1:1")!)); answered.signal() }
        XCTAssertEqual(answered.wait(timeout: .now() + 20), .success, "the real one comes back while the main thread waits")
        let slept = await b.agent.leaves(.sleep)
        XCTAssertTrue(slept)
        XCTAssertEqual(away(), .sleep)
        b.cut = true
        let reached = await b.agent.leaves(.restart)
        XCTAssertFalse(reached, "a coordinator that is away stops nothing")
    }

    // MARK: The relay

    /// A coordinator that just started has heard heartbeats, but not whether anyone measures.
    func testADeviceThatHasNotLookedForABenchmarkIsNotTakenForAFreeOne() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b"), relay = ClusterRelay(), id = b.agent.membership!.deviceId
        (relay.host, relay.waitSeconds, relay.protected) = (cluster.host, 0.2, { ["example-bench"] })
        XCTAssertFalse(relay.knowsBusy(id), "it never asked")
        let first = try await ask(b, relay, "relay/poll", ["nonce": "n1"])
        XCTAssertNil(relay.busy(id), "it doesn't know the names yet, so it says nothing")
        XCTAssertFalse(relay.knowsBusy(id))
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data((first.json["payload"] as! String).utf8)) as? [String: Any])
        _ = try await ask(b, relay, "relay/poll", ["nonce": "n2", "session": payload["session"]!, "seen": 0])
        XCTAssertTrue(relay.knowsBusy(id), "control: it looked, and nothing runs")
        relay.protected = { [] }
        XCTAssertTrue(ClusterRelay().knowsBusy(id), "no names, nothing to wait for")
    }

    private func ask(_ member: TestCluster.Member, _ relay: ClusterRelay, _ route: String, _ body: [String: Any], signer: TestCluster.Member? = nil) async throws -> (status: Int, json: [String: Any]) {
        try await member.ask(relay, route, body, signer: signer)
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
        let far = try await ask(b, relay, "transfer/\(move)/tab/9000000000000000", data)
        XCTAssertEqual(far.status, 404, "a number that would overflow")
    }

    /// Only the device that runs a tab now, under its newest epoch, may say it is about to act for it.
    func testADeviceThatLostATabCannotActForIt() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b"), c = try await cluster.join("desk-c")
        let relay = ClusterRelay()
        relay.host = cluster.host
        let tab = UUID(), bID = b.agent.membership!.deviceId, cID = c.agent.membership!.deviceId, key = OutsideActions.key(tab, "gh workflow run x")
        let first = try XCTUnwrap(cluster.host.withKernel { try $0.moveSession(tab.uuidString, from: $0.coordinatorId!, to: bID, epoch: 0) })
        func begin(_ from: TestCluster.Member, _ id: String, _ epoch: Int) async throws -> (status: Int, json: [String: Any]) {
            try await ask(from, relay, "relay/intent", ["op": "begin", "id": id, "session": tab.uuidString, "epoch": epoch, "kind": "github", "key": key])
        }
        let allowed = try await begin(b, "one", first)
        XCTAssertEqual(allowed.status, 200, "\(allowed.json)")
        XCTAssertNil(allowed.json["earlier"])
        // The device is lost; the tab goes on elsewhere from a copy made before that action.
        let second = try XCTUnwrap(cluster.host.withKernel { try $0.recoverSession(tab.uuidString, from: bID, to: cID, epoch: first, shippedAt: 0) })
        let late = try await begin(b, "two", first), forged = try await begin(b, "three", second)
        XCTAssertEqual([late.json["code"] as? String, forged.json["code"] as? String], ["stale-session", "stale-session"])
        let again = try await begin(c, "four", second)
        XCTAssertEqual(again.json["earlier"] as? String, "unknown", "the new device is told it may repeat one")
        XCTAssertEqual(cluster.host.withKernel { $0.intents(tab.uuidString).map(\.id).sorted() }, ["four", "one"])
    }

    /// The main device's copy of a tab is the newest whole one, and only from the device that runs the tab now.
    func testACopyIsKeptOnlyWholeAndOnlyFromTheDeviceThatRunsTheTab() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b").agent.membership!.deviceId, c = try await cluster.join("desk-c").agent.membership!.deviceId
        let relay = ClusterRelay(), id = UUID(), host = cluster.host
        relay.host = host
        let first = try XCTUnwrap(host.withKernel { try $0.moveSession(id.uuidString, from: $0.coordinatorId!, to: b, epoch: 0) })
        /// Sends a copy; says how it was refused.
        func ship(_ text: String, hash: String? = nil, from: String, epoch: Int, at: Int64, between: () throws -> Void = {}) throws -> String? {
            do {
                let place = try TabShips.handle(host, relay: relay, device: from, ["op": "begin", "id": id.uuidString, "epoch": epoch], now: at)
                let move = try XCTUnwrap(place["move"] as? String), file = ClusterRunner.file(move, "tab")
                defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                try PrivateFile.write(Data(text.utf8), to: file)
                try between()
                _ = try TabShips.handle(host, relay: relay, device: from, ["op": "commit", "id": id.uuidString, "epoch": epoch, "move": move, "tab": try hash ?? ClusterRunner.hash(file), "running": true], now: at)
                return nil
            } catch let e as ClusterError { return e.code }
        }
        XCTAssertNil(try ship("one", from: b, epoch: first, at: 10))
        let one = try XCTUnwrap(TabShips.load(id, host: host))
        XCTAssertEqual([one.epoch, Int(one.at)], [first, 10])
        XCTAssertEqual(try ship("half", hash: one.tab, from: b, epoch: first, at: 20), "damaged")
        XCTAssertEqual(try ship("other", from: c, epoch: first, at: 30), "stale-session")
        XCTAssertEqual(TabShips.load(id, host: host), one, "the last whole one stays")
        // Taken over while a copy is on its way: the one the tab goes on from stays.
        var second = 0
        XCTAssertEqual(try ship("late", from: b, epoch: first, at: 40) { second = try XCTUnwrap(host.withKernel { try $0.recoverSession(id.uuidString, from: b, to: c, epoch: first, shippedAt: 10) }) }, "stale-session")
        XCTAssertEqual(TabShips.load(id, host: host), one)
        XCTAssertNil(try ship("two", from: c, epoch: second, at: 50), "control: the new device sends its own")
        XCTAssertEqual(TabShips.load(id, host: host)?.epoch, second)
        TabShips.remove(id, host: host, relay: relay)
        XCTAssertNil(TabShips.load(id, host: host))
    }

    /// A step that still reads Mail isn't in the conversation yet; no copy is made while it runs.
    func testARunningPrivateStepHoldsBackACopy() {
        func step(_ tool: String, _ state: ToolActivityState) -> ToolActivity { ToolActivity(id: "t", title: "Step", toolName: tool, state: state, input: "{}", output: nil, fileChanges: [], terminalCommand: nil) }
        XCTAssertTrue(TabPin.readsPrivateNow(step("mcp__personal__mail_search", .running)))
        XCTAssertFalse(TabPin.readsPrivateNow(step("mcp__xcode__BuildProject", .running)))
        XCTAssertFalse(TabPin.readsPrivateNow(step("mcp__personal__mail_search", .succeeded)), "control: a finished one pins the tab instead")
    }

    /// Copies of more tabs than this device has cores, in projects where Git takes long: the heartbeat, which runs beside them, goes on.
    func testCopiesOfManyTabsLeaveRoomForTheHeartbeat() async throws {
        let (folder, _, manager, session) = try desk(), runner = ClusterRunner(), repository = folder.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try "one".write(to: repository.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let made = try ProcessRunner.run("/bin/sh", ["-c", "git init -q && git add . && git -c user.name=T -c user.email=t@example.com commit -qm one"], directory: repository, timeout: 20)
        XCTAssertTrue(made.succeeded, made.errorText)
        let tabs = (0..<ProcessInfo.processInfo.activeProcessorCount * 2).map { _ in session(UUID()) }
        (manager.sessions, runner.folder, runner.manager) = (tabs, { folder }, { manager })
        defer { for t in tabs { t.cancel(); TabDefaults.removeAll(for: t.id) } }
        let inside = OSAllocatedUnfairLock(initialState: 0), go = DispatchSemaphore(value: 0), released = OSAllocatedUnfairLock(initialState: false)
        runner.packing = { inside.withLock { $0 += 1 }; _ = go.wait(timeout: .now() + 20); go.signal() }
        let heads = tabs.map { tab -> (ChatSession, TabBundle.Head) in tab.workdir = repository.path; return (tab, TabBundle.Head(tab)) }
        let packs = heads.map { tab, head in
            Task.detached(priority: .utility) { try await runner.pack(tab, head, move: UUID().uuidString, have: [], device: "desk-b", standard: folder.path) }
        }
        let end = Date().addingTimeInterval(10)
        while inside.withLock({ $0 }) < tabs.count, Date() < end { try await Task.sleep(for: .milliseconds(20)) } // check:allow-timer: polls the state under test
        XCTAssertEqual(inside.withLock { $0 }, tabs.count, "every copy is being made")
        let beat = expectation(description: "the heartbeat")
        Task.detached(priority: .utility) { if !released.withLock({ $0 }) { beat.fulfill() } }
        await fulfillment(of: [beat], timeout: 5)
        released.withLock { $0 = true }
        go.signal()
        for pack in packs { let parts = try await pack.value.hashes.map(\.0); XCTAssertEqual(parts, ["work", "tab"], "control: each copy is whole") }
    }

    /// A member says that it acts, with no word of what, even for a tab that read private data: from then on nobody has a copy to go on from.
    func testAPrivateTabOnAMemberStillAsksBeforeItActs() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b"), relay = ClusterRelay(), id = UUID(), device = b.agent.membership!.deviceId, host = cluster.host
        relay.host = host
        let epoch = try XCTUnwrap(host.withKernel { try $0.moveSession(id.uuidString, from: $0.coordinatorId!, to: device, epoch: 0) })
        func copy() throws {
            let move = try XCTUnwrap(try TabShips.handle(host, relay: relay, device: device, ["op": "begin", "id": id.uuidString, "epoch": epoch], now: 1)["move"] as? String), file = ClusterRunner.file(move, "tab")
            try PrivateFile.write(Data("x".utf8), to: file)
            _ = try TabShips.handle(host, relay: relay, device: device, ["op": "commit", "id": id.uuidString, "epoch": epoch, "move": move, "tab": ClusterRunner.hash(file)], now: 1)
        }
        try copy()
        func begin(_ intent: String, _ more: [String: Any]) async throws -> Int {
            try await ask(b, relay, "relay/intent", ["op": "begin", "id": intent, "session": id.uuidString, "epoch": epoch, "kind": "github", "key": OutsideActions.key(id, intent)].merging(more) { $1 }).status
        }
        let open = try await begin("one", [:])
        XCTAssertEqual(open, 200)
        XCTAssertNotNil(TabShips.load(id, host: host), "control: an ordinary action leaves the copy")
        defer { TabShips.at = nil }
        let early = OSAllocatedUnfairLock(initialState: [String]())
        TabShips.at = { moment, _ in if moment == .removed { let now = host.withKernel { $0.intents(id.uuidString).map(\.id) } ?? []; early.withLock { $0 = now } } }
        let own = try await begin("two", ["private": true])
        XCTAssertEqual(own, 200)
        XCTAssertNil(TabShips.load(id, host: host))
        XCTAssertEqual(early.withLock { $0 }, ["one"], "the copy goes before the action is written down, so nobody takes over in between")
        // A device that lost the tab can't take the new one's copy away.
        TabShips.at = nil
        try copy()
        let late = try await begin("three", ["private": true, "epoch": epoch - 1])
        XCTAssertEqual(late, 409)
        XCTAssertNotNil(TabShips.load(id, host: host))
        // The action comes while the main device still reads a copy from before it: that copy isn't kept.
        let gone = DispatchSemaphore(value: 0), kept = DispatchSemaphore(value: 0), over = DispatchSemaphore(value: 0)
        TabShips.at = { moment, _ in
            switch moment {
            case .keeping:
                DispatchQueue.global().async { TabShips.remove(id, host: host, relay: relay); over.signal() }
                gone.wait()
            case .removed: gone.signal(); _ = kept.wait(timeout: .now() + 5)
            case .takingOver: break
            }
        }
        XCTAssertThrowsError(try copy()) { XCTAssertEqual(($0 as? ClusterError)?.code, "no-transfer") }
        kept.signal()
        XCTAssertEqual(over.wait(timeout: .now() + 10), .success)
        TabShips.at = nil
        XCTAssertNil(TabShips.load(id, host: host), "no old copy is back")

        // The member's side: with no main device to ask, neither tab acts.
        let runner = ClusterRunner(), call = CantripHomeActionRequest(claudeTool: "Bash", input: ["command": "gh workflow run x"])
        runner.folder = { host.folder }
        try runner.change { $0.hosted[id.uuidString] = .init(epoch: epoch) }
        OutsideActions.setRole(.member(b.agent, runner))
        defer { OutsideActions.setRole(nil); TabPin.forget(id); TabDefaults.removeAll(for: id) }
        b.agent.erase()
        func denied() async -> Bool { await Task.detached { if case .deny = OutsideActions.gate(call, tab: id, label: "T", workdir: "/tmp", .allow(by: "test")) { return true }; return false }.value }
        let before = await denied()
        TabPin.pin(id, "It used Calendar.")
        let after = await denied()
        XCTAssertEqual([before, after], [true, true])
        // Handed over mid-turn: what the turn left behind still tries is refused; a tab that never came here is not ours to stop.
        TabPin.forget(id)
        try runner.change { $0.hosted[id.uuidString] = nil; $0.left[id.uuidString] = .init(epoch: epoch + 1, device: "main", index: 0, sectionID: nil, files: nil) }
        let leftHere = await denied()
        try runner.change { $0.left[id.uuidString] = nil }
        let stranger = await denied()
        XCTAssertEqual([leftHere, stranger], [true, false])
        // Stopped because the device left: denied until the user starts something new.
        OutsideActions.setRole(nil)
        let free = await denied()
        OutsideActions.fence([id])
        let fenced = await denied()
        OutsideActions.turnStarted(id)
        let again = await denied()
        XCTAssertEqual([free, fenced, again], [false, true, false])
        // A tab that had moved on before this device was removed: its last turn's leftovers stay refused too.
        OutsideActions.setRole(.member(b.agent, runner))
        try runner.change { $0.left[id.uuidString] = .init(epoch: epoch + 1, device: "main", index: 0, sectionID: nil, files: nil) }
        runner.leaveCluster()
        OutsideActions.setRole(nil)
        let leftover = await denied()
        OutsideActions.turnStarted(id)
        let mine = await denied()
        XCTAssertEqual([leftover, mine], [true, false])
        // And a tab this device still ran when it was removed.
        OutsideActions.setRole(.member(b.agent, runner))
        try runner.change { $0.left[id.uuidString] = nil; $0.hosted[id.uuidString] = .init(epoch: epoch) }
        runner.leaveCluster()
        OutsideActions.setRole(nil)
        let running = await denied()
        OutsideActions.turnStarted(id)
        let asked = await denied()
        XCTAssertEqual([running, asked], [true, false])
        XCTAssertNil(runner.state.hosted[id.uuidString])
    }

    /// What a lost device did is still asked about when the tab has read private data since, on the main device and on a member.
    /// The main device isn't told which it was, and once allowed and done it doesn't ask again.
    func testATabPinnedAfterATakeOverStillAsksAboutWhatWasDone() async throws {
        let cluster = TestCluster()
        defer { cluster.tearDown() }
        let b = try await cluster.join("desk-b"), id = UUID(), host = cluster.host, device = b.agent.membership!.deviceId, relay = ClusterRelay(), runner = ClusterRunner(), key = id.uuidString
        relay.host = host
        runner.folder = { b.host.folder }
        defer { OutsideActions.setRole(nil); TabPin.forget(id); TabDefaults.removeAll(for: id); TabPlacements.setGuests([:]) }
        func call(_ command: String) -> CantripHomeActionRequest { CantripHomeActionRequest(claudeTool: "Bash", input: ["command": command]) }
        func text(_ command: String) throws -> String { try XCTUnwrap(CantripHomeActionPolicy.outsideAction(call(command), workdir: "/tmp")).text }
        func gate(_ command: String) async -> (asks: Bool, scope: String) {
            let call = call(command)
            return await Task.detached {
                let said = OutsideActions.gate(call, tab: id, label: "T", workdir: "/tmp", .allow(by: "test"))
                if case .ask(_, _, let scope, _, _) = said { return (true, scope) }
                if case .allow = said { return (false, "") }
                return (false, "\(said)")
            }.value
        }
        func done(_ command: String) { OutsideActions.note(ToolActivity(id: "t", title: "Run", toolName: "Bash", state: .succeeded, input: nil, output: "", fileChanges: [], terminalCommand: command), tab: id) }
        let first = "gh workflow run one", second = "gh workflow run two", other = "gh workflow run three"
        let actions = [OutsideActions.key(id, try text(first)), OutsideActions.key(id, try text(second))]
        try host.withKernel { k in
            let me = k.coordinatorId!
            try k.moveSession(key, from: me, to: device, epoch: 0)
            for (n, action) in actions.enumerated() {
                _ = try k.beginIntent("i-\(n)", session: key, deviceId: device, epoch: 1, kind: "github", key: action, now: 10)
                try k.finishIntent("i-\(n)", session: key, deviceId: device, state: "done", now: 11)
            }
            try k.recoverSession(key, from: device, to: me, epoch: 1, shippedAt: 5)
        }
        TabPin.pin(id, "It used Mail.")

        OutsideActions.setRole(.coordinator(host))
        let fresh = await gate(other), again = await gate(first), approved = await gate(first)
        XCTAssertEqual([fresh.asks, again.asks], [false, true])
        XCTAssertEqual(again.scope, approved.scope, "an allowed call is known when it comes again")
        done(first)
        let settled = await gate(first)
        XCTAssertFalse(settled.asks, "allowed and done")
        XCTAssertEqual(host.withKernel { $0.intents(key).count }, 2, "nothing more is written down for a private tab")

        // On a member, whose main device has the records.
        try host.withKernel { k in _ = try k.moveSession(key, from: k.coordinatorId!, to: device, epoch: 2) }
        try runner.change { $0.hosted[key] = .init(epoch: 3) }
        let sent = OSAllocatedUnfairLock(initialState: "")
        let member = ClusterMember(host: b.host) { request in
            sent.withLock { $0 += String(decoding: request.httpBody ?? Data(), as: UTF8.self) }
            return await withCheckedContinuation { answer in
                relay.handle(method: request.httpMethod ?? "GET", path: request.url!.path, headers: Dictionary(uniqueKeysWithValues: (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }), body: request.httpBody ?? Data()) {
                    answer.resume(returning: ((try? JSONSerialization.data(withJSONObject: $0.body)) ?? Data(), $0.status))
                }
            }
        }
        OutsideActions.setRole(.member(member, runner))
        let there = await gate(other), asked = await gate(second)
        XCTAssertEqual([there.scope, "\(there.asks)", "\(asked.asks)"], ["", "false", "true"])
        done(second)
        let after = await gate(second)
        XCTAssertFalse(after.asks)
        let bodies = sent.withLock { $0 }
        XCTAssertTrue(bodies.contains("\"begin\""), "control: it asked")
        XCTAssertFalse(actions.contains(where: bodies.contains) || bodies.contains("workflow"), "not even a hash of what it does leaves the device")
    }

    /// A folder and a list of tabs of its own, with the scripted backend, which logs each prompt.
    private func desk() throws -> (folder: URL, log: URL, manager: SessionManager, session: (UUID) -> ChatSession) {
        let folder = URL(fileURLWithPath: String(cString: realpath(NSTemporaryDirectory(), nil))).appendingPathComponent("cluster-desk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let s = AppSettings.shared, before = (s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork)
        (s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork) = (.claudeCode, false, false, false, false)
        addTeardownBlock { @MainActor in
            (s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork) = before
            try? FileManager.default.removeItem(at: folder)
        }
        let log = folder.appendingPathComponent("prompts.jsonl")
        let session: (UUID) -> ChatSession = { id in
            let backend = ScriptedBackend(log: log, tab: id), made = ChatSession(id: id, backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
            made.workdir = folder.path
            made.messages = [] // Home always has the same ID, so it would bring back what an earlier test of this process said there.
            return made
        }
        return (folder, log, SessionManager(homeSession: session(ChatSession.cantripHomeID), familiarSession: session(ChatSession.familiarID), homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID)), session)
    }

    /// A client that asks for a tab while it opens here is told to try again. "Not found" would make it drop the tab.
    func testATabThatIsStillOpeningIsNeverMissing() async throws {
        let (folder, _, manager, session) = try desk(), runner = ClusterRunner(), id = UUID(), key = id.uuidString, move = UUID().uuidString
        var seen: [ClusterRunner.Presence] = []
        (runner.folder, runner.manager, runner.makeSession) = ({ folder }, { manager }, session)
        runner.onAttach = { seen.append(runner.presence($0)) } // It counts as this device's here, and isn't open yet.
        defer {
            for t in manager.sessions + [manager.homeSession] { t.cancel() }
            TabPlacements.setGuests([:]); TabPlacements.setLeft([:]); TabPlacements.setUnconfirmed([])
            TabDefaults.removeAll(for: id); StateStore.shared.unrevokeSession(id)
        }
        let bundle = TabBundle(id: id, fromDevice: "desk-b", fromPath: "/elsewhere", fromCache: "/c", settings: try PropertyListSerialization.data(fromPropertyList: [String: String](), format: .xml, options: 0),
                               messages: [], events: [], lastSeq: 1, queuePaused: false, outcome: nil, deleted: [], work: nil, stayed: [], backend: "claudeCode", backendInherited: true, attachments: [], checkedAt: 0)
        try PrivateFile.write(try JSONEncoder().encode(bundle), to: ClusterRunner.file(move, "tab"))
        seen.append(runner.presence(id))
        try runner.change { $0.staged[key] = .init(epoch: 2, move: move, restored: nil, stayed: [], trusted: true) }
        seen.append(runner.presence(id))
        _ = try await runner.perform("activate", ["id": key, "epoch": 2])
        seen.append(runner.presence(id))
        _ = try await runner.perform("retire", ["id": key, "epoch": 3, "device": "main"])
        seen.append(runner.presence(id))
        XCTAssertEqual(seen, [.absent, .opening, .opening, .open, .absent])
    }

    /// From the moment a tab's copy is made until the move is over, the Private switch says no: the copy that leaves wouldn't know of it.
    func testATabCannotTurnPrivateWhileItsCopyIsOnItsWay() async throws {
        let (folder, _, manager, session) = try desk(), runner = ClusterRunner(), repository = folder.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        try "one".write(to: repository.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { try ClusterWorkspace.git(repository.path, arguments) }
        let tab = session(UUID()), id = tab.id
        tab.workdir = repository.path
        manager.sessions.append(tab)
        (runner.folder, runner.manager) = ({ folder }, { manager })
        defer {
            for t in manager.sessions { t.cancel() }
            TabPlacements.setLeft([:]); TabPlacements.setLeaving(id, false)
            TabDefaults.removeAll(for: id)
        }
        SecretRedaction.update([])
        func turnOn() -> Bool { tab.isPrivate = true; defer { tab.isPrivate = false }; return tab.isPrivate }
        XCTAssertTrue(turnOn(), "control: before the move")
        let sending = OSAllocatedUnfairLock(initialState: [Bool]()), move = UUID().uuidString
        let files = ClusterRunner.Files(get: ClusterRunner.Files.here.get) { _, _, _ in
            let on = await MainActor.run { turnOn() }
            sending.withLock { $0.append(on) }
        }
        _ = try await runner.perform("export", ["id": id.uuidString, "move": move], files: files)
        defer { try? FileManager.default.removeItem(at: ClusterRunner.file(move, "tab").deletingLastPathComponent()) }
        let during = sending.withLock { $0 }
        XCTAssertFalse(during.isEmpty)
        XCTAssertFalse(during.contains(true), "while it is sent")
        XCTAssertFalse(turnOn(), "sent, and the hand-over is still to come")
        XCTAssertTrue(tab.tabActionError?.contains("is moving") == true, tab.tabActionError ?? "nothing said")
        _ = try await runner.perform("release", ["id": id.uuidString])
        XCTAssertTrue(turnOn(), "the move came to nothing")
        _ = try await runner.perform("export", ["id": id.uuidString, "move": move])
        XCTAssertFalse(turnOn())
        _ = try await runner.perform("retire", ["id": id.uuidString, "epoch": 1, "device": "desk-b"])
        XCTAssertFalse(TabPlacements.isLeaving(id), "it left")
    }

    /// The tab's own folder comes back as a link that leads out of the project: the tab opens in the project.
    func testATabThatComesBackDoesntFollowALinkOutOfItsProject() async throws {
        let (folder, _, manager, _) = try desk(), id = UUID(), runner = ClusterRunner(), fm = FileManager.default
        let a = folder.appendingPathComponent("a").path, b = folder.appendingPathComponent("b").path, outside = folder.appendingPathComponent("outside")
        func git(_ root: String, _ arguments: String...) throws { try ClusterWorkspace.git(root, arguments) }
        for f in ["a/app", "a/lib", "outside"] { try fm.createDirectory(at: folder.appendingPathComponent(f), withIntermediateDirectories: true) }
        for f in ["app", "lib"] { try "one\n".write(toFile: "\(a)/\(f)/main.txt", atomically: true, encoding: .utf8) }
        try git(a, "init", "-q", "-b", "main"); try git(a, "add", "."); try git(a, "commit", "-qm", "first"); try git(folder.path, "clone", "-q", a, b)
        let gone = try ClusterWorkspace.export(a + "/app", id: id, have: [], to: folder.appendingPathComponent("unused")).work
        try fm.removeItem(atPath: b + "/app"); try fm.createSymbolicLink(atPath: b + "/app", withDestinationPath: outside.path)
        try git(b, "add", "-A"); try git(b, "commit", "-qm", "a link")
        (runner.folder, runner.manager, runner.makeSession) = ({ folder }, { manager }, { ChatSession(id: $0) })
        defer {
            for t in manager.sessions { t.cancel() }
            TabPlacements.setGuests([:]); TabPlacements.setLeft([:])
            TabDefaults.removeAll(for: id)
        }
        func comeBack(_ sub: String, epoch: Int) async throws -> String? {
            let move = UUID().uuidString, file = ClusterRunner.file(move, "tab")
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var work = try ClusterWorkspace.export(b, id: id, have: ClusterWorkspace.commits(a), to: ClusterRunner.file(move, "work")).work
            work.folder = sub
            let bundle = TabBundle(id: id, fromDevice: "desk-b", fromPath: b, fromCache: "/c", settings: try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0),
                                   messages: [], events: [], lastSeq: 9, queuePaused: false, outcome: nil, deleted: [], work: work, stayed: [], backend: "claudeCode", backendInherited: true, attachments: [], checkedAt: 0)
            try PrivateFile.write(try JSONEncoder().encode(bundle), to: file)
            _ = try await runner.perform("stage", ["id": id.uuidString, "move": move, "epoch": epoch, "tab": try ClusterRunner.hash(file), "key": work.key, "root": a, "work": try ClusterRunner.hash(ClusterRunner.file(move, "work"))])
            return try await runner.perform("activate", ["id": id.uuidString, "epoch": epoch, "home": true])["folder"] as? String
        }
        try runner.change { $0.left[id.uuidString] = .init(epoch: 1, device: "desk-b", index: 0, sectionID: nil, files: .init(root: a, work: gone, actualBranch: "main")) }
        let opened = try await comeBack("app", epoch: 2)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: a + "/app"), outside.path, "control: it came back in place, with the link")
        XCTAssertEqual(opened, a)
        XCTAssertEqual(manager.sessions.first { $0.id == id }?.workdir, a)
    }

    /// A tab whose numbers no tab has isn't taken in, and one a lost device claimed doesn't count.
    func testImpossibleEventNumbersAreRefused() throws {
        let id = UUID()
        func bundle(_ last: UInt64, _ event: UInt64) -> TabBundle {
            TabBundle(id: id, fromDevice: "desk-b", fromPath: "/x", fromCache: "/c", settings: Data(), messages: [], events: [.init(seq: event, at: 0, run: UUID(), kind: "result", payload: "{}")],
                      lastSeq: last, queuePaused: false, outcome: nil, deleted: [], work: nil, stayed: [], backend: "claudeCode", backendInherited: true, attachments: [], checkedAt: 0)
        }
        func reads(_ last: UInt64, _ event: UInt64) throws -> Bool { (try? TabBundle.read(try JSONEncoder().encode(bundle(last, event)), id: id)) != nil }
        XCTAssertEqual([try reads(9, 9), try reads(.max, 9), try reads(9, .max)], [true, false, false])
        var lost = bundle(9, 9)
        try lost.recovered(seq: .max, reason: "gone") // As saved by a build that believed it.
        XCTAssertLessThan(lost.lastSeq, TabBundle.largestSeq)
        XCTAssertEqual(TabPlacements.seq(["latestSeq": 41]), 41, "control")
    }

    /// A wait that ends and a step that comes due start a turn by themselves: neither may outlive the tab's stay on this device.
    func testATabThatMayRunNothingHereLosesItsWaitsAndSteps() async throws {
        let (folder, log, manager, session) = try desk()
        let removed = session(UUID()), taken = session(UUID()), own = session(UUID())
        manager.sessions = [removed, taken, own]
        let upcoming = HomeUpcoming(), runner = ClusterRunner()
        upcoming.store = UpcomingStore(url: folder.appendingPathComponent("upcoming.json"))
        upcoming.start(manager: manager)
        (runner.folder, runner.manager, runner.upcoming) = ({ folder }, { manager }, { upcoming })
        var waiters: [Process] = []
        defer {
            upcoming.stop()
            for w in waiters where w.isRunning { w.terminate() }
            for t in manager.sessions + [manager.homeSession, removed, taken] { t.cancel() }
            TabPlacements.setGuests([:]); TabPlacements.setLeft([:]); TabPlacements.setUnconfirmed([])
            for id in [removed.id, taken.id, own.id] { TabDefaults.removeAll(for: id); StateStore.shared.unrevokeSession(id) }
        }
        for tab in [removed, taken, own] {
            let p = Process()
            (p.executableURL, p.arguments) = (URL(fileURLWithPath: "/bin/sleep"), ["300"])
            try p.run()
            waiters.append(p)
            var wait = RegisteredWait(title: "The build ends", pid: p.processIdentifier, processStart: try XCTUnwrap(HomeUpcoming.processStart(p.processIdentifier)))
            wait.tabID = tab.id
            _ = try upcoming.addWait(wait)
            _ = try upcoming.addStep(ScheduledStep(title: "Later", message: "Go on", tabID: tab.id, runAt: Date().addingTimeInterval(600)))
        }
        try runner.change { for tab in [removed, taken] { $0.hosted[tab.id.uuidString] = .init(epoch: 1) } }
        // Another device took this one over; then this device is removed from the cluster.
        _ = try await runner.perform("retire", ["id": taken.id.uuidString, "epoch": 2, "device": "main"])
        XCTAssertEqual(upcoming.registeredWaits.compactMap(\.tabID), [removed.id, own.id])
        runner.leaveCluster()
        XCTAssertEqual(upcoming.registeredWaits.compactMap(\.tabID), [own.id], "control: a tab of this device keeps its wait")
        XCTAssertEqual(upcoming.records.steps.filter { $0.status == .scheduled }.map(\.tabID), [own.id])
        let stop = Date().addingTimeInterval(5)
        while waiters.prefix(2).contains(where: \.isRunning), Date() < stop { try await Task.sleep(for: .milliseconds(20)) } // check:allow-timer: polls the state under test
        XCTAssertEqual(waiters.map(\.isRunning), [false, false, true], "what they waited with stops too")
        upcoming.now = { Date().addingTimeInterval(700) }
        waiters[2].terminate(); waiters[2].waitUntilExit()
        upcoming.tick()
        let end = Date().addingTimeInterval(10)
        while ScriptedBackend.prompts(log).isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(50)) } // check:allow-timer: polls the state under test
        try await Task.sleep(for: .milliseconds(500)) // check:allow-timer: gives a turn that must not start the time to
        XCTAssertFalse(own.messages.isEmpty, "control: the tab that stays is woken")
        XCTAssertFalse(removed.isStreaming)
        XCTAssertEqual([removed, manager.homeSession].map { $0.messages.filter { $0.role == .user }.count + $0.queued.count }, [0, 0], "neither the stopped tab nor Home goes on: \([removed, manager.homeSession].map { $0.messages.map(\.text) + $0.queued.map(\.text) })")
    }

    // MARK: Rows of tabs other devices run

    /// A device that takes over lists the lost device's tabs from what it knows, which may be a title only. The iPhone, iPad and
    /// Mac apps read the list as a whole: one row without a value they need left them without any tab until that device came back.
    func testATabItsDeviceNeverDescribedHasEverythingTheAppsNeed() throws {
        let models = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Clients/CantripIOS/Sources/Remote/CantripRemoteModels.swift")
        let type = try XCTUnwrap(String(contentsOf: models, encoding: .utf8).components(separatedBy: "struct CantripRemoteSession: Decodable").last?.components(separatedBy: "\n}").first)
        // Stored, not optional and without a value of its own.
        let needed = type.split(separator: "\n").compactMap { line -> (String, String)? in
            let words = line.split(separator: " ")
            guard line.hasPrefix("    let ") || line.hasPrefix("    var "), words.count == 3, words[1].hasSuffix(":"), !words[2].hasSuffix("?") else { return nil }
            return (String(words[1].dropLast()), String(words[2]))
        }
        XCTAssertEqual(Set(needed.map(\.0)), ["id", "title", "workdir", "isStreaming", "canResume", "councilMode", "queuedCount"], "control: what the apps' type needs")
        let bare: [String: Any] = ["title": "Tab on desk-b", "customTitle": "", "isStreaming": false]
        let own: [String: Any] = ["title": "Its own", "workdir": "/repo", "isStreaming": true, "canResume": true, "councilMode": true, "queuedCount": 2]
        let (unknown, known) = (UUID(), UUID())
        TabPlacements.setAway([unknown: .init(deviceID: "b", deviceName: "desk-b", index: 0, online: false, row: bare),
                               known: .init(deviceID: "b", deviceName: "desk-b", index: 1, row: own)])
        defer { TabPlacements.setAway([:]) }
        let rows = TabPlacements.merge(into: [])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, [unknown.uuidString, known.uuidString])
        for row in rows {
            for (name, type) in needed {
                switch type {
                case "String": XCTAssertTrue(row[name] is String, name)
                case "Bool": XCTAssertTrue(row[name] is Bool, name)
                case "Int": XCTAssertTrue(row[name] is Int, name)
                default: XCTFail("\(name) is a \(type): say here what a tab without one has")
                }
            }
        }
        XCTAssertEqual(rows.first?["title"] as? String, "Tab on desk-b")
        XCTAssertEqual((own as NSDictionary).filter { (rows.last?[$0.key as? String ?? ""] as? NSObject) != ($0.value as? NSObject) }.count, 0, "what its device said stays")
    }
}
