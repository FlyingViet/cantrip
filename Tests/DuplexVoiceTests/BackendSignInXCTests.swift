import Foundation
import XCTest
@testable import Cantrip

/// Signing Claude Code and Antigravity in from a paired client: over the real HTTP server, with stub
/// CLIs that print a link and take a code the way the real ones do. No real CLI, account or Terminal.
@MainActor
final class BackendSignInXCTests: XCTestCase {
    private static let token = "backend-sign-in-test-token-1234567890"
    /// What must never come back: the codes a person pastes and what the CLI gets for them.
    private static let secrets = ["good-pasted-code", "refused-pasted-code", "short-pasted-code", "silent-pasted-code", "stub-access-token"]

    private var folder: URL!
    private var server: RemoteControlServer!
    private var monitor: BackendStatusMonitor!
    private var client: URLSession!
    private var port = 0
    private var opened: [String] = []
    private var logged: [String] = []
    /// Every reply the client got.
    private var replies = ""

    override func setUp() async throws {
        // The server's token and the log live in the home folder, so this only runs in a home of its
        // own, as the verification gate gives it. A skip there counts as a failure.
        let real = String(cString: getpwuid(getuid()).pointee.pw_dir)
        try XCTSkipIf(RemoteTokenFile.url.path.hasPrefix(real + "/Library/"), "needs a throwaway home")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("backend-sign-in-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try stub("claude", login: "auth login --claudeai", address: "https://claude.example/oauth/authorize?code=true&cli",
                 rest: "ent_id=stub&state=one", prompt: "Paste code here if prompted > ",
                 status: #"[ "$*" = "auth status" ] && { [ -f "$0.in" ] && echo '{"loggedIn":true,"authMethod":"claude.ai","email":"person@example.com"}' || echo '{"loggedIn":false}'; exit 0; }"#)
        try stub("agy", login: "login --no-browser", address: "https://accounts.example/o/oauth2/auth?access_type=offline&cli",
                 rest: "ent_id=stub&state=two", prompt: "Paste the authorization code (or full callback URL) and press Enter: ",
                 status: #"[ "$1" = "-p" ] && { [ -f "$0.in" ] && echo '{"status":"SUCCESS"}' || echo '{"status":"ERROR","error":"not logged in"}'; exit 0; }"#)
        let (claude, agy) = (path("claude"), path("agy"))
        monitor = BackendStatusMonitor(store: folder.appendingPathComponent("status.json"), prober: { backend, done in
            DispatchQueue.global().async {
                let auth: BackendProbes.Auth
                switch backend {
                case .claude: auth = BackendProbes.claudeStatus(claude)
                case .antigravity: auth = BackendProbes.antigravityStatus(agy)
                default: return done(BackendProbe(installed: false))
                }
                done(BackendProbe(installed: true, path: backend == .claude ? claude : agy, version: "9.9.9", signedIn: auth.signedIn))
            }
        }, tracker: BackendLimitTracker())
        monitor.terminalOpener = { [weak self] script in
            MainActor.assumeIsolated { self?.opened.append((try? String(contentsOf: script, encoding: .utf8)) ?? "") }
        }
        BackendStatusMonitor.confirmDelay = 0.05
        try RemoteTokenFile.store(Self.token)
        server = RemoteControlServer(manager: SessionManager(), encodingQueue: DispatchQueue(label: "cantrip.xctest.sign-in"),
                                     requestLog: { [weak self] line in
            DispatchQueue.main.async { self?.logged.append(line) }
            Log.write(line)
        })
        server.backendMonitor = monitor
        server.advertisesLANService = false
        port = Int.random(in: 28_000...42_000)
        server.start(port: port, token: Self.token, servesLAN: false)
        client = URLSession(configuration: .ephemeral)
        monitor.check([.claude, .antigravity])
        try await until("the stubs' first check") {
            self.monitor.status(.claude)?.state == .signedOut && self.monitor.status(.antigravity)?.state == .signedOut
        }
        try await until("the server") { (try? await self.call("GET").status) == 200 }
    }

    override func tearDown() async throws {
        guard server != nil else { return }
        for backend in [MonitoredBackend.claude, .antigravity] { monitor.cancelSignIn(backend) }
        BackendStatusMonitor.confirmDelay = 3
        client.invalidateAndCancel()
        server.stop()
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: Done when 1: the link, the code, signed in

    func testClaudeCodeSignsInFromAClientWithALinkAndAPastedCode() async throws {
        try await signsIn("claude", link: "https://claude.example/oauth/authorize?code=true&client_id=stub&state=one")
        XCTAssertEqual(try ran("claude"), ["auth login --claudeai"], "the subscription sign-in, once")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("claude.browser"), encoding: .utf8), "/usr/bin/true\n",
                       "Claude Code opens nothing on the Mac")
    }

    func testAntigravitySignsInFromAClientWithALinkAndAPastedCode() async throws {
        try await signsIn("antigravity", link: "https://accounts.example/o/oauth2/auth?access_type=offline&client_id=stub&state=two")
        XCTAssertEqual(try ran("agy"), ["login --no-browser"])
    }

    private func signsIn(_ id: String, link: String) async throws {
        let started = try await act(["action": "signIn", "id": id, "method": "code"])
        XCTAssertEqual(started.status, 200)
        XCTAssertEqual(try row(started, id)["codeEntry"] as? String, "starting")
        let waiting = try await signIn(id) { $0["codeEntry"] as? String == "waiting" }
        XCTAssertEqual(waiting["url"] as? String, link, "the whole link, though it came in two pieces")
        XCTAssertNil(waiting["code"])
        // One at a time.
        let second = try await act(["action": "signIn", "id": id, "method": "code"])
        XCTAssertTrue((second.json["message"] as? String ?? "").contains("already waiting"))
        let sent = try await act(["action": "submitSignInCode", "id": id, "code": "  good-pasted-code\n"])
        XCTAssertEqual(sent.status, 200)
        try await until("\(id) signed in") { try await self.backend(id)["state"] as? String == "ready" }
        let done = try await signIn(id)
        XCTAssertNil(done["codeEntry"])
        XCTAssertNil(done["offersTerminal"])
        XCTAssertNil(done["message"])
        XCTAssertTrue(opened.isEmpty, "Terminal never opened")
    }

    // MARK: Done when 2: the code and the token stay with the CLI

    func testTheCodeAndTheTokenAppearInNoReplyLogStatusOrFile() async throws {
        for id in ["claude", "antigravity"] {
            for code in ["short-pasted-code", "refused-pasted-code", "good-pasted-code"] {
                if try await signIn(id)["codeEntry"] == nil { _ = try await act(["action": "signIn", "id": id, "method": "code"]) }
                _ = try await signIn(id) { $0["codeEntry"] as? String == "waiting" }
                _ = try await act(["action": "submitSignInCode", "id": id, "code": code])
                _ = try await signIn(id) { $0["codeEntry"] as? String != "checking" }
            }
            try await until("\(id) signed in") { try await self.backend(id)["state"] as? String == "ready" }
        }
        // Refused requests that carry a code say nothing of it either.
        let late = try await act(["action": "submitSignInCode", "id": "claude", "code": "good-pasted-code"])
        XCTAssertEqual(late.status, 409)
        _ = try await act(["action": "submitSignInCode", "id": "nobody", "code": "good-pasted-code"])
        _ = try await act(["action": "check", "code": "good-pasted-code"])

        // The stubs printed both, so a leak had something to leak.
        XCTAssertTrue(try ran("claude.said").contains { $0.contains("printed") })
        let marker = "sign-in-scan-\(UUID())"
        Log.write(marker)
        try await until("the log") { ((try? String(contentsOf: Log.fileURL, encoding: .utf8)) ?? "").contains(marker) }
        let log = try String(contentsOf: Log.fileURL, encoding: .utf8)
        XCTAssertTrue(log.contains("claude pasted-code sign-in ended: codeRefused") && log.contains("claude pasted-code sign-in ended: signedIn"),
                      "the log this reads is the one the sign-in writes")
        var places = ["replies": replies, "request log": logged.joined(separator: "\n"),
                      "snapshot": "\(monitor.remotePayload())", "alerts": "\(monitor.alerts)"]
        for home in [folder!] + Self.testHomes(HOME: ProcessInfo.processInfo.environment["HOME"]) {
            let files = FileManager.default.enumerator(at: home, includingPropertiesForKeys: [.isRegularFileKey])
            while let file = files?.nextObject() as? URL {
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                      !["claude", "agy"].contains(file.lastPathComponent), let data = try? Data(contentsOf: file) else { continue }
                places[file.path] = String(decoding: data, as: UTF8.self)
            }
        }
        XCTAssertNotNil(places[Log.fileURL.path] ?? places["/private" + Log.fileURL.path], "the scan covers the log")
        for (place, text) in places {
            for secret in Self.secrets where text.contains(secret) { XCTFail("\(secret) is in \(place)") }
        }
    }

    /// The homes this run may have written to. Never the account's own: GitHub runs the tests with it as
    /// HOME, and reading every file in it into memory ended the whole test process.
    private static func testHomes(HOME: String?) -> [URL] {
        let real = URL(fileURLWithPath: String(cString: getpwuid(getuid()).pointee.pw_dir)).resolvingSymlinksInPath().path
        return [CantripPaths.xctestHomeDirectory, HOME.map { URL(fileURLWithPath: $0) }].compactMap { $0 }
            .filter { $0.resolvingSymlinksInPath().path != real }
    }

    func testTheScanNeverReadsTheAccountsOwnHome() throws {
        let real = String(cString: getpwuid(getuid()).pointee.pw_dir)
        let own = try XCTUnwrap(CantripPaths.xctestHomeDirectory)
        XCTAssertEqual(Self.testHomes(HOME: real), [own])
        XCTAssertEqual(Self.testHomes(HOME: real + "/"), [own])
        XCTAssertEqual(Self.testHomes(HOME: nil), [own])
        XCTAssertEqual(Self.testHomes(HOME: folder.path).map(\.path), [own.path, folder.path], "a home made for the run is read")
    }

    // MARK: Done when 3: a wrong code, a cancel and a timeout

    func testAWrongCodeEndsWithAMessageAndOffersTerminal() async throws {
        for id in ["claude", "antigravity"] {
            let name = id == "claude" ? "Claude Code" : "Antigravity"
            try await start(id)
            _ = try await act(["action": "submitSignInCode", "id": id, "code": "refused-pasted-code"])
            let ended = try await signIn(id) { $0["codeEntry"] == nil }
            XCTAssertEqual(ended["message"] as? String,
                           "\(name) couldn't sign in with that code. Sign in again for a new link, or use Terminal on the Mac.")
            XCTAssertEqual(ended["offersTerminal"] as? Bool, true)
            // The check that follows the attempt leaves its words up.
            try await until("the check after it") { try await self.backend(id)["checking"] as? Bool == false }
            let after = try await signIn(id)
            XCTAssertEqual(after["offersTerminal"] as? Bool, true)
            try await usesTerminal(id)
        }
    }

    func testACodeTheCLIAsksForAgainCanBePastedAgain() async throws {
        try await start("claude")
        for unusable in ["", "two words", String(repeating: "x", count: 4097)] {
            let reply = try await act(["action": "submitSignInCode", "id": "claude", "code": unusable])
            XCTAssertEqual(reply.status, 200)
            XCTAssertEqual(try row(reply, "claude")["codeEntry"] as? String, "waiting")
            XCTAssertEqual(reply.json["message"] as? String, "That doesn't look like the whole code. Copy it again and paste it here.")
        }
        _ = try await act(["action": "submitSignInCode", "id": "claude", "code": "short-pasted-code"])
        let again = try await signIn("claude") { $0["codeEntry"] as? String == "waiting" }
        XCTAssertEqual(again["message"] as? String, "Claude Code didn't take that code. Copy the whole code and paste it again.")
        XCTAssertNotNil(again["url"], "the link still counts")
        _ = try await act(["action": "submitSignInCode", "id": "claude", "code": "good-pasted-code"])
        try await until("signed in") { try await self.backend("claude")["state"] as? String == "ready" }
    }

    func testACancelEndsWithAMessageAndOffersTerminal() async throws {
        for id in ["claude", "antigravity"] {
            let pid = try await start(id)
            let reply = try await act(["action": "cancelSignIn", "id": id])
            XCTAssertEqual(reply.json["message"] as? String, "Sign-in cancelled.")
            let ended = try row(reply, id)
            XCTAssertEqual(ended["message"] as? String, "Sign-in cancelled.")
            XCTAssertNil(ended["codeEntry"])
            XCTAssertNil(ended["url"])
            XCTAssertEqual(ended["offersTerminal"] as? Bool, true)
            try await until("the CLI to stop") { kill(pid, 0) != 0 }
            let late = try await act(["action": "submitSignInCode", "id": id, "code": "good-pasted-code"])
            XCTAssertEqual(late.status, 409, "nothing waits for a code any more")
            try await usesTerminal(id)
        }
    }

    func testATimeoutEndsWithAMessageAndOffersTerminal() async throws {
        for id in ["claude", "antigravity"] {
            let backend = try XCTUnwrap(MonitoredBackend(rawValue: id))
            let pid = try await start(id)
            monitor.pasteSignInTimedOut(backend)
            let ended = try await signIn(id)
            XCTAssertEqual(ended["message"] as? String,
                           "The \(backend.name) sign-in ran out of time. Sign in again for a new link, or use Terminal on the Mac.")
            XCTAssertNil(ended["codeEntry"])
            XCTAssertEqual(ended["offersTerminal"] as? Bool, true)
            try await until("the CLI to stop") { kill(pid, 0) != 0 }
            try await usesTerminal(id)
        }
    }

    // MARK: The rest

    /// A CLI without the option (or that never prints a link) says so and leaves Terminal.
    func testACLIThatCannotSignInThisWayOffersTerminal() async throws {
        try "#!/bin/sh\necho \"unknown option '--claudeai'. See https://docs.example/help\"\nexit 1\n"
            .write(toFile: path("claude"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path("claude"))
        _ = try await act(["action": "signIn", "id": "claude", "method": "code"])
        let ended = try await signIn("claude") { $0["codeEntry"] == nil }
        XCTAssertEqual(ended["message"] as? String, "Claude Code didn't give a sign-in link. Update it, or use Terminal on the Mac.")
        XCTAssertEqual(ended["offersTerminal"] as? Bool, true)
    }

    /// A client from before pasted codes sends no method and can't take a code: Terminal, as before.
    func testAnOlderClientGetsTerminal() async throws {
        try await start("claude")
        let reply = try await act(["action": "signIn", "id": "claude"])
        XCTAssertEqual(reply.json["message"] as? String, "Finish signing in to Claude Code in Terminal on the Mac.")
        XCTAssertNil(try row(reply, "claude")["codeEntry"], "Terminal ended the sign-in that waited")
        XCTAssertEqual(opened.count, 1)
        XCTAssertTrue(opened[0].contains("'auth' 'login'"))
    }

    /// Without the pairing token nothing starts and no code is taken.
    func testOnlyAPairedClientMaySignIn() async throws {
        for body in [["action": "signIn", "id": "claude", "method": "code"], ["action": "submitSignInCode", "id": "claude", "code": "x"]] {
            let refused = try await call("POST", body: body, token: "someone-elses-token-1234567890")
            XCTAssertEqual(refused.status, 401)
        }
        XCTAssertEqual(try ran("claude"), [])
    }

    func testALateAnswerOpensTheFieldAgainOnlyForItsOwnCode() async throws {
        let paste = PasteCodeSignIn(name: "Claude Code", path: path("claude"), arguments: ["auth", "login", "--claudeai"],
                                    environment: ["PATH": "/usr/bin:/bin"])
        defer { paste.stop() }
        try paste.start()
        try await until("the link") { paste.step == .waiting }
        XCTAssertEqual(paste.submit("silent-pasted-code"), .sent)
        XCTAssertEqual(paste.submit("silent-pasted-code"), .notWaiting)
        paste.answerIsLate(1)
        XCTAssertEqual(paste.step, .waiting)
        XCTAssertEqual(paste.submit("silent-pasted-code"), .sent)
        paste.answerIsLate(1)
        XCTAssertEqual(paste.step, .checking, "the first code's wait doesn't end the second's")
    }

    func testTheLinkIsTakenOnlyWhole() {
        let whole = "https://a.example/authorize?x=1&client_id=abc&state=s"
        XCTAssertNil(PasteCodeSignIn.link(in: "visit: https://a.example/authorize?x=1&client_id=ab"), "a read can end in the middle")
        XCTAssertEqual(PasteCodeSignIn.link(in: "visit: \(whole)\n"), whole)
        XCTAssertEqual(PasteCodeSignIn.link(in: "\u{1B}]8;;\(whole)\u{07}\(whole)\u{1B}]8;;\u{07}\n"), whole)
        XCTAssertNil(PasteCodeSignIn.link(in: "see https://docs.example/help \n"))
        XCTAssertNil(PasteCodeSignIn.link(in: "visit: http://a.example/authorize?client_id=abc \n"))
    }

    // MARK: Helpers

    private struct Reply { let status: Int; let json: [String: Any] }

    private func path(_ name: String) -> String { folder.appendingPathComponent(name).path }

    /// A CLI that prints its link in two pieces, reads lines and repeats what it read, as a real one may.
    private func stub(_ name: String, login: String, address: String, rest: String, prompt: String, status: String) throws {
        try """
        #!/bin/sh
        \(status)
        echo "$*" >> "$0.runs"
        [ "$*" = "\(login)" ] || exit 2
        echo "$BROWSER" > "$0.browser"
        echo $$ > "$0.pid"
        printf 'Opening browser to sign in...\\nSee https://docs.example/help first.\\nvisit: \(address)'
        /bin/sleep 0.2
        printf '\(rest)\\n\\n\(prompt)'
        while IFS= read -r code; do
          echo "read $code, got stub-access-token"
          echo printed >> "$0.said.runs"
          case "$code" in
            good-*) touch "$0.in"; echo "Login successful."; exit 0;;
            short-*) echo "Invalid code. Please make sure the full code was copied";;
            silent-*) ;;
            *) echo "Login failed: $code"; exit 1;;
          esac
        done
        """.write(toFile: path(name), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path(name))
    }

    private func ran(_ name: String) throws -> [String] {
        guard let text = try? String(contentsOfFile: path(name + ".runs"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    /// Starts a sign-in, waits for its link and returns the stub's process.
    @discardableResult
    private func start(_ id: String) async throws -> pid_t {
        _ = try await act(["action": "signIn", "id": id, "method": "code"])
        _ = try await signIn(id) { $0["codeEntry"] as? String == "waiting" }
        let saved = try String(contentsOfFile: path((id == "claude" ? "claude" : "agy") + ".pid"), encoding: .utf8)
        return try XCTUnwrap(pid_t(saved.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    private func usesTerminal(_ id: String) async throws {
        let before = opened.count
        let reply = try await act(["action": "signIn", "id": id, "method": "terminal"])
        XCTAssertTrue((reply.json["message"] as? String ?? "").hasPrefix("Finish signing in to"))
        XCTAssertEqual(opened.count, before + 1)
        XCTAssertFalse(opened.last?.contains("--") ?? true, "Terminal runs the CLI's own interactive sign-in")
    }

    private func act(_ body: [String: String]) async throws -> Reply { try await call("POST", body: body) }

    private func call(_ method: String, body: [String: String]? = nil, token: String = BackendSignInXCTests.token) async throws -> Reply {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/backends")!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await client.data(for: request)
        replies += String(decoding: data, as: UTF8.self) + "\n"
        return Reply(status: (response as? HTTPURLResponse)?.statusCode ?? 0,
                     json: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    private func row(_ reply: Reply, _ id: String) throws -> [String: Any] {
        let backends = try XCTUnwrap(reply.json["backends"] as? [[String: Any]])
        return try XCTUnwrap(backends.first { $0["id"] as? String == id }?["signIn"] as? [String: Any])
    }

    private func backend(_ id: String) async throws -> [String: Any] {
        let reply = try await call("GET")
        return try XCTUnwrap((reply.json["backends"] as? [[String: Any]])?.first { $0["id"] as? String == id })
    }

    /// The backend's sign-in as a client reads it, once it's `ready`.
    private func signIn(_ id: String, when ready: @escaping ([String: Any]) -> Bool = { _ in true }) async throws -> [String: Any] {
        var last: [String: Any] = [:]
        try await until("\(id)'s sign-in") {
            let status = try await self.backend(id)
            last = try XCTUnwrap(status["signIn"] as? [String: Any])
            return ready(last)
        }
        return last
    }

    /// Only ends a hung test; nothing here depends on how long a step took.
    private func until(_ what: String, _ done: @escaping () async throws -> Bool) async throws {
        for _ in 0..<600 {
            if try await done() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("\(what) never came")
        throw CancellationError()
    }
}
