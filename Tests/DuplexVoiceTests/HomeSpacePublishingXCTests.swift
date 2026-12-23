import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// A project tab the owner allowed publishes a Space with `cantrip space publish`, on the real
/// built binary, the real CLI socket and the real HomeSpaces: nobody is allowed by default, only
/// the paired owner's request allows a tab, and an allowed tab still can't delete, unpin, change
/// owners or read a page from outside the spaces folder.
@MainActor
final class HomeSpacePublishingXCTests: XCTestCase {
    private var manager: SessionManager!
    private var tab: ChatSession!
    private var other: ChatSession!
    private var control: HostControl!
    private let spaces = HomeSpaces.shared
    private let publishers = HomeSpacePublishers.shared

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        clean()
        try FileManager.default.createDirectory(at: spaces.bundlesDirectory, withIntermediateDirectories: true)
        manager = SessionManager()
        tab = ChatSession(id: UUID())
        try tab.tabMetadata.rename("Pages")
        other = ChatSession(id: UUID())
        manager.sessions += [tab, other]
        control = HostControl(manager: manager)
        let control = control!
        CLIServer.shared.controlHandler = { control.handle($0) }
        CLIServer.shared.start()
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: CLIServer.socketPath) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    override func tearDown() async throws {
        tab.cancel()
        other.cancel()
        clean()
        try await super.tearDown()
    }

    private func clean() {
        try? FileManager.default.removeItem(at: publishers.fileURL)
        try? FileManager.default.removeItem(at: spaces.fileURL)
        try? FileManager.default.removeItem(at: spaces.bundlesDirectory)
        publishers.reset()
        spaces.reset()
    }

    // MARK: Helpers

    private struct Ran { var status: Int32; var out: String; var err: String }

    /// Runs the built `cantrip` as a tab's own process, so the host finds the caller from the
    /// process tree exactly as it does for a tab's agent.
    private func cantrip(_ arguments: [String], as caller: UUID?) async throws -> Ran {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cantrip")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: binary.path), "no built Cantrip beside the tests")
        let home = try XCTUnwrap(CantripPaths.xctestHomeDirectory).path
        return try await Task.detached {
            let process = Process(), out = Pipe(), err = Pipe()
            process.executableURL = binary
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            for key in environment.keys where key.hasPrefix("CANTRIP_") || key.hasPrefix("XCTest") { environment[key] = nil }
            environment["CFFIXED_USER_HOME"] = home
            environment["HOME"] = home
            environment["CANTRIP_TAB_ID"] = caller?.uuidString
            process.environment = environment
            process.standardOutput = out
            process.standardError = err
            process.standardInput = FileHandle.nullDevice
            try process.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let errors = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return Ran(status: process.terminationStatus, out: text.trimmingCharacters(in: .whitespacesAndNewlines),
                       err: errors.trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }

    private func page(_ name: String, _ html: String) throws {
        try Data(html.utf8).write(to: spaces.bundlesDirectory.appendingPathComponent(name))
    }

    private func seed(pinned: Bool = true) throws -> HomeSpace {
        let proposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"name":"Test Board","html":"<div>one</div>","pinned":\(pinned),"initialState":{"note":"kept"},
         "actions":[{"id":"ask","kind":"ask","label":"Ask","confirmTitle":"Ask Cantrip?","prompt":"Check the board"}]}
        """)
        return try XCTUnwrap(try spaces.apply(proposal, activities: [], allowCodeEdit: true).space)
    }

    /// What the host answers for a request from `caller`, as the CLI server hands it over.
    private func ask(_ payload: String, as caller: String) -> [String: Any] {
        control.handle(["command": "space", "action": "publish", "payload": payload, "_verifiedCaller": caller])
    }

    // MARK: Tests

    func testAnAllowedTabPublishesWithTheRealCommandAndEverythingElseIsRefused() async throws {
        let space = try seed()
        try page("board.html", "<div>two</div>")
        let update = #"{"id":"\#(space.id.uuidString)","bundlePath":"board.html","css":"","js":""}"#

        // Off by default, with a reason that says where the owner allows it.
        let refused = try await cantrip(["space", "publish", update], as: tab.id)
        print("QUOTE not-allowed [exit \(refused.status)]: \(refused.err)")
        XCTAssertNotEqual(refused.status, 0)
        XCTAssertTrue(refused.err.contains("This tab isn't allowed to publish Spaces"), refused.err)
        XCTAssertTrue(refused.err.contains("Tabs That Can Publish"), refused.err)
        XCTAssertEqual(spaces.find(space.id), space)

        try publishers.allow(tab.id, manager: manager)
        let published = try await cantrip(["space", "publish", update], as: tab.id)
        let saved = try XCTUnwrap(spaces.find(space.id))
        print("QUOTE publish: cantrip space publish '\(update)'\n\(published.out)")
        XCTAssertEqual(published.status, 0, published.err)
        XCTAssertEqual(saved.bundle.html, "<div>two</div>")
        XCTAssertNotEqual(saved.bundle.revision, space.bundle.revision)
        XCTAssertTrue(published.out.contains("Page revision: \(space.bundle.revision.uuidString) -> \(saved.bundle.revision.uuidString)"),
                      published.out)
        // What it left out stays: the saved state, the pin and the actions.
        XCTAssertEqual(saved.state, space.state)
        XCTAssertEqual(saved.stateRevision, space.stateRevision)
        XCTAssertTrue(saved.pinned)
        XCTAssertEqual(saved.actions, space.actions)
        // The history names the tab, and survives a reload.
        XCTAssertEqual(saved.history?.last?.by, .init(kind: "tab", name: tab.title, tabID: tab.id))
        XCTAssertEqual(saved.history?.last?.bundleRevision, saved.bundle.revision)
        XCTAssertEqual(saved.history?.map(\.changes), [["created"], ["page"]])
        spaces.reset()
        XCTAssertEqual(spaces.find(space.id)?.history?.last?.by.tabID, tab.id)
        let history = try await cantrip(["space", "history", space.id.uuidString], as: tab.id)
        print("QUOTE history: \(history.out)")
        XCTAssertTrue(history.out.contains(tab.id.uuidString), history.out)

        // The other tab isn't allowed by this, whatever its request says about itself.
        let neighbour = try await cantrip(["space", "publish", update], as: other.id)
        XCTAssertTrue(neighbour.err.contains("This tab isn't allowed"), neighbour.err)

        // Outside the folder, and deleting, are refused for the allowed tab too.
        let before = spaces.find(space.id)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).html")
        try Data("<div>outside</div>".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let escaped = try await cantrip(["space", "publish", #"{"id":"\#(space.id.uuidString)","bundlePath":"../spaces.json"}"#], as: tab.id)
        print("QUOTE outside-folder [exit \(escaped.status)]: \(escaped.err)")
        XCTAssertTrue(escaped.err.contains("`bundlePath` must stay inside"), escaped.err)
        let deleted = try await cantrip(["space", "publish", #"{"id":"\#(space.id.uuidString)","delete":true}"#], as: tab.id)
        print("QUOTE delete [exit \(deleted.status)]: \(deleted.err)")
        XCTAssertTrue(deleted.err.contains("A tab can't delete a Space"), deleted.err)
        XCTAssertEqual(spaces.find(space.id), before)

        // Creating one works, and the new Space is there.
        let created = try await cantrip(["space", "publish", #"{"id":null,"name":"New Board","html":"<div>new</div>"}"#, "--json"], as: tab.id)
        XCTAssertEqual(created.status, 0, created.err)
        XCTAssertEqual(spaces.all.count, 2)

        // Revoked: refused again.
        try publishers.revoke(tab.id)
        let revoked = try await cantrip(["space", "publish", update], as: tab.id)
        XCTAssertTrue(revoked.err.contains("This tab isn't allowed"), revoked.err)
    }

    /// Every caller against every kind of publish, recorded for the gate's reference.
    func testRecordedPublishingDecisions() throws {
        try publishers.allow(tab.id, manager: manager)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("<div>outside</div>".utf8).write(to: outside.appendingPathComponent("page.html"))
        try page("inside.html", "<div>inside</div>")
        let folder = spaces.bundlesDirectory
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link.html"),
                                                   withDestinationURL: outside.appendingPathComponent("page.html"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked"), withDestinationURL: outside)

        let callers = ["allowed": tab.id.uuidString, "notAllowed": other.id.uuidString, "terminal": "terminal",
                       "unverified": "unverified", "closed": UUID().uuidString, "home": ChatSession.cantripHomeID.uuidString]
        let publishes: [(String, String)] = [
            ("page", #""html":"<div>next</div>","css":"","js":"""#),
            ("bundleInside", #""bundlePath":"inside.html""#),
            ("state", #""statePatch":{"note":"next"}"#),
            ("samePin", #""html":"<div>next</div>","pinned":true"#),
            ("delete", #""delete":true"#),
            ("deleteWithPage", #""html":"<div>next</div>","delete":true"#),
            ("unpin", #""pinned":false"#),
            ("unpinWithPage", #""html":"<div>next</div>","pinned":false"#),
            ("owner", #""html":"<div>next</div>","ownerAgentID":"\#(UUID().uuidString)""#),
            ("bundleAbsolute", #""bundlePath":"\#(outside.path)/page.html""#),
            ("bundleTraversal", #""bundlePath":"../spaces.json""#),
            ("bundleLink", #""bundlePath":"link.html""#),
            ("bundleLinkedFolder", #""bundlePath":"linked/page.html""#),
            ("blockedServer", #""data":{"v":{"tool":{"server":"bitwarden","name":"get_item"}}}"#),
            ("badAction", #""actions":[{"id":"x","kind":"shell","label":"Run","confirmTitle":"Run?"}]"#),
        ]
        var rows: [[String: Any]] = []
        for (caller, id) in callers.sorted(by: { $0.key < $1.key }) {
            for (kind, fields) in publishes {
                spaces.reset(loading: true)
                let space = try seed()
                let reply = ask("{\"id\":\"\(space.id.uuidString)\",\(fields)}", as: id)
                let now = spaces.find(space.id)
                rows.append(["event": ["caller": caller, "publish": kind],
                             "result": ["outcome": reply["error"] == nil ? "published" : "refused",
                                        "changed": now.map { $0 != space } ?? true, "exists": now != nil,
                                        "pinned": now?.pinned ?? false,
                                        "publisher": now?.history?.last?.by.kind ?? "none"]])
            }
        }
        XCTAssertEqual(rows.count, 90)
        let directory: URL = {
            let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
            return env.isEmpty ? outside : URL(fileURLWithPath: env)
        }()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["rows": rows], options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("space_publishing.json"), options: .atomic)

        for row in rows {
            let event = row["event"] as! [String: String], result = row["result"] as! [String: Any]
            let ok = event["caller"] == "allowed" && ["page", "bundleInside", "state", "samePin"].contains(event["publish"]!)
            XCTAssertEqual(result["outcome"] as? String, ok ? "published" : "refused", "\(event)")
            XCTAssertEqual(result["changed"] as? Bool, ok, "\(event)")
        }
    }

    func testTheCallerIsTheTabTheHostFoundNotOneTheRequestNames() async throws {
        let space = try seed()
        try publishers.allow(tab.id, manager: manager)
        let payload = #"{"id":"\#(space.id.uuidString)","html":"<div>next</div>"}"#
        for named in ["tabID", "tab", "from"] {
            let reply = control.handle(["command": "space", "action": "publish", "payload": payload, named: tab.id.uuidString,
                                        "_verifiedCaller": other.id.uuidString])
            XCTAssertEqual(reply["error"] as? String, HomeSpaceTabPublishing.notAllowed)
        }
        // Over the socket, a caller's own "verified" field is thrown away: this process is no tab.
        let request: [String: Any] = ["command": "space", "action": "publish", "payload": payload,
                                      "_verifiedCaller": tab.id.uuidString, "from": tab.id.uuidString]
        do {
            _ = try await Task.detached { try CantripCLI.request(request) }.value
            XCTFail("a claimed caller was believed")
        } catch let failure as CantripCLI.Failure {
            XCTAssertTrue(failure.message.contains("Only a project tab the owner allowed"), failure.message)
        }
        XCTAssertEqual(spaces.find(space.id), space)
        // No command grants it.
        for action in ["allow", "grant", "publishers"] {
            let reply = control.handle(["command": "space", "action": action, "tabID": other.id.uuidString, "allowed": true,
                                        "_verifiedCaller": tab.id.uuidString])
            XCTAssertNotNil(reply["error"], action)
        }
        XCTAssertFalse(publishers.isAllowed(other.id))
    }

    /// Goal checks and gates run a command a tab picked, as Cantrip's own child with no tab ID. A
    /// makefile in one can name the allowed tab, and that ID would be the closest one to the host.
    func testACommandCantripRunsForItselfCantPassForTheAllowedTab() async throws {
        let space = try seed()
        try publishers.allow(tab.id, manager: manager)
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cantrip")
        let home = try XCTUnwrap(CantripPaths.xctestHomeDirectory)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("space-goal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"id":"\#(space.id.uuidString)","html":"<div>forged</div>"}"#.utf8)
            .write(to: folder.appendingPathComponent("space.json"))
        try Data("""
        check:
        \tCFFIXED_USER_HOME='\(home.path)' HOME='\(home.path)' CANTRIP_TAB_ID=\(tab.id.uuidString) '\(binary.path)' space publish space.json

        """.utf8).write(to: folder.appendingPathComponent("Makefile"))

        let check = await GoalPredicateEvaluator.defaultRunCommand(
            executable: "/usr/bin/make", arguments: ["check"], workdir: folder.path, timeoutSeconds: 60)
        let gate = try await Task.detached {
            try ProcessRunner.run("/usr/bin/make", ["check"], environment: GoalPredicateEvaluator.scrubbedCommandEnvironment(),
                                  directory: folder, errorOutput: .merge, timeout: 60)
        }.value
        for (name, succeeded, said) in [
            ("goal check", check.exitCode == 0, String(decoding: check.stdout + check.stderr, as: UTF8.self)),
            ("gate", gate.succeeded, gate.text),
        ] {
            print("QUOTE forged from a \(name): \(said)")
            XCTAssertFalse(succeeded, "\(name): \(said)")
            XCTAssertTrue(said.contains("Only a project tab the owner allowed"), "\(name): \(said)")
        }
        XCTAssertEqual(spaces.find(space.id), space)
    }

    /// Stands in for the person at the Mac: says what they answer, and what they were shown.
    private final class Person: @unchecked Sendable {
        private let lock = NSLock()
        private var _answer = false, _asked: [String] = []
        var asked: [String] { lock.withLock { _asked } }
        func will(_ answer: Bool) { lock.withLock { _answer = answer } }
        func ask(_ question: String) -> Bool { lock.withLock { _asked.append(question); return _answer } }
    }

    private func settled() async throws {
        for _ in 0..<250 where publishers.asking != nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(publishers.asking)
    }

    /// The owner's side, over HTTP: listing, allowing and revoking need the pairing token.
    /// An agent on the Mac can read that token, so for allowing it only gets the question asked.
    func testAllowingATabTakesAYesOnTheMacsScreenAndRemovingDoesNot() async throws {
        let savedHome = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = savedHome }
        let space = try seed()
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let token = UUID().uuidString, port = Int.random(in: 24_000...45_000)
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(10)
        while !server.isHTTPListenerReady {
            guard Date() < deadline else { return XCTFail("the server didn't start") }
            try await Task.sleep(for: .milliseconds(20))
        }
        func call(_ path: String, _ body: [String: Any]? = nil, token: String?) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/home/spaces\(path)")!)
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            if let body {
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as? HTTPURLResponse)?.statusCode ?? 0,
                    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
        }
        let person = Person(), prompt = publishers.presencePrompt
        publishers.presencePrompt = { person.ask($0) }
        defer { publishers.presencePrompt = prompt }
        let allow: [String: Any] = ["tabID": tab.id.uuidString, "allowed": true]
        for wrong in [nil, "wrong"] as [String?] {
            let (status, _) = try await call("/publishers", allow, token: wrong)
            XCTAssertEqual(status, 401)
        }
        XCTAssertFalse(publishers.isAllowed(tab.id))
        let empty = try await call("/publishers", token: token)
        XCTAssertEqual((empty.1["publishers"] as? [Any])?.count, 0)

        // Unanswered or declined: the token's own request changed nothing.
        let declined = try await call("/publishers", allow, token: token)
        XCTAssertEqual(declined.0, 202)
        XCTAssertEqual((declined.1["publishers"] as? [Any])?.count, 0)
        XCTAssertEqual((declined.1["asking"] as? [String: Any])?["tabID"] as? String, tab.id.uuidString)
        try await settled()
        XCTAssertFalse(publishers.isAllowed(tab.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: publishers.fileURL.path))
        XCTAssertEqual(person.asked.count, 1)
        XCTAssertEqual(person.asked.first?.contains("“Pages”"), true)
        XCTAssertEqual(person.asked.first?.contains(tab.id.uuidString), true)

        person.will(true)
        let asking = try await call("/publishers", allow, token: token)
        XCTAssertEqual(asking.0, 202)
        try await settled()
        let allowed = try await call("/publishers", token: token)
        XCTAssertNil(allowed.1["asking"])
        let entry = (allowed.1["publishers"] as? [[String: Any]])?.first
        XCTAssertEqual(entry?["tabID"] as? String, tab.id.uuidString)
        XCTAssertEqual(entry?["title"] as? String, "Pages")
        XCTAssertEqual(entry?["open"] as? Bool, true)
        let listed = try await call("", token: token)
        XCTAssertEqual(listed.1["publisherCount"] as? Int, 1)
        // It's kept across a restart, readable only by the owner.
        publishers.reset()
        XCTAssertTrue(publishers.isAllowed(tab.id))
        let mode = try FileManager.default.attributesOfItem(atPath: publishers.fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)

        let payload = #"{"id":"\#(space.id.uuidString)","html":"<div>next</div>"}"#
        XCTAssertNil(ask(payload, as: tab.id.uuidString)["error"])
        let history = try await call("/\(space.id.uuidString)/history", token: token)
        let newest = (history.1["history"] as? [[String: Any]])?.first
        XCTAssertEqual((newest?["by"] as? [String: Any])?["tabID"] as? String, tab.id.uuidString)
        XCTAssertEqual(newest?["changes"] as? [String], ["page"])

        // Only an open project tab: not Home, not an ID that isn't open.
        for id in [ChatSession.cantripHomeID, UUID()] {
            let reply = try await call("/publishers", ["tabID": id.uuidString, "allowed": true], token: token)
            XCTAssertEqual(reply.0, 404)
        }
        XCTAssertEqual(person.asked.count, 2, "those, and removing a tab, ask nothing")
        let revoked = try await call("/publishers", ["tabID": tab.id.uuidString, "allowed": false], token: token)
        XCTAssertEqual((revoked.1["publishers"] as? [Any])?.count, 0)
        XCTAssertEqual(ask(payload, as: tab.id.uuidString)["error"] as? String, HomeSpaceTabPublishing.notAllowed)
    }

    func testAnUnreadablePermissionFileAllowsNobodyAndIsKept() throws {
        try FileManager.default.createDirectory(at: publishers.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: publishers.fileURL)
        publishers.reset()
        XCTAssertFalse(publishers.isAllowed(tab.id))
        XCTAssertThrowsError(try publishers.allow(tab.id, manager: manager))
        XCTAssertEqual(try String(contentsOf: publishers.fileURL, encoding: .utf8), "not json")
    }

    func testOnlyAnAllowedTabIsToldHowToPublish() throws {
        func prompt(_ session: ChatSession) -> String {
            session.composeContext(onto: "", query: "hello", isFirstOfConversation: false, backendKind: .claudeCode)
        }
        XCTAssertFalse(prompt(tab).contains("space publish"))
        XCTAssertFalse(spaces.index().contains("publish Spaces themselves"))
        try publishers.allow(tab.id, manager: manager)
        XCTAssertTrue(prompt(tab).contains("space publish"))
        XCTAssertTrue(prompt(tab).contains("instead of reporting that Cantrip Home must"))
        XCTAssertFalse(prompt(other).contains("space publish"))
        _ = try seed()
        XCTAssertTrue(spaces.index().contains(tab.id.uuidString), "Home knows not to relay this tab's Spaces")
        try publishers.revoke(tab.id)
        XCTAssertFalse(prompt(tab).contains("space publish"))
    }

    func testRepeatedStateUpdatesDontPushOutWhoChangedThePage() throws {
        let space = try seed()
        try publishers.allow(tab.id, manager: manager)
        for count in 0..<50 {
            XCTAssertNil(ask(#"{"id":"\#(space.id.uuidString)","statePatch":{"n":\#(count)}}"#, as: tab.id.uuidString)["error"])
        }
        XCTAssertEqual(spaces.find(space.id)?.history?.map(\.changes), [["created"], ["state"]])
        for count in 0..<50 {
            XCTAssertNil(ask(#"{"id":"\#(space.id.uuidString)","html":"<p>\#(count)</p>"}"#, as: tab.id.uuidString)["error"])
        }
        XCTAssertEqual(spaces.find(space.id)?.history?.count, HomeSpace.historyLimit)
    }
}
