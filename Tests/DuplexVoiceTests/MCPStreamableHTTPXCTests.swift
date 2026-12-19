import XCTest
@testable import Cantrip

/// `HTTPUpstream` against a local fake MCP Streamable HTTP server (Python, 127.0.0.1): replies
/// stream event by event, the idle rule replaces the 300 s cap, the GET stream carries server
/// messages (405 = none), a dropped stream resumes with Last-Event-ID, an expired session (404)
/// renews once, and a 403 insufficient_scope asks for a sign-in with the needed scope.
final class MCPStreamableHTTPXCTests: XCTestCase {
    private static let fakeServer = #"""
import json, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

lock = threading.Lock()
state = {"sessions": set(), "counter": 0, "log": [], "get_mode": "stream", "replay": []}

def note(entry):
    entry["t"] = time.time()
    with lock:
        state["log"].append(entry)

def progress(n):
    return {"jsonrpc": "2.0", "method": "notifications/progress", "params": {"progressToken": "tok", "progress": n, "total": 3}}

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    def log_message(self, *args):
        pass
    def sse_headers(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.flush()
    def event(self, data=None, eid=None, comment=None):
        if comment is not None:
            out = ":" + comment + "\n\n"
        else:
            out = ("id: %s\n" % eid if eid else "") + "data: " + json.dumps(data) + "\n\n"
        self.wfile.write(out.encode())
        self.wfile.flush()
    def reply(self, obj, status=200, headers=None):
        body = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)
    def empty(self, status, headers=None):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def do_DELETE(self):
        note({"verb": "DELETE", "session": self.headers.get("Mcp-Session-Id")})
        self.empty(200)
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length) if length else b""
        if self.path.startswith("/control/"):
            cmd = self.path[len("/control/"):]
            with lock:
                if cmd == "expire":
                    state["sessions"].clear()
                elif cmd == "get405":
                    state["get_mode"] = "405"
            return self.reply({"ok": True})
        msg = json.loads(raw)
        sid = self.headers.get("Mcp-Session-Id")
        method, mid = msg.get("method"), msg.get("id")
        note({"verb": "POST", "method": method, "id": mid, "session": sid,
              "auth": self.headers.get("Authorization") is not None,
              "version": self.headers.get("MCP-Protocol-Version")})
        if method == "initialize":
            with lock:
                state["counter"] += 1
                new = "s%d" % state["counter"]
                state["sessions"].add(new)
            return self.reply({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": "2025-06-18",
                               "capabilities": {"tools": {"listChanged": True}}, "serverInfo": {"name": "fake", "version": "1"}}},
                              headers={"Mcp-Session-Id": new})
        if sid not in state["sessions"]:
            return self.reply({"jsonrpc": "2.0", "error": {"code": -32001, "message": "Session not found"}}, status=404)
        if mid is None or method is None:
            return self.empty(202)
        if method == "tools/list":
            return self.reply({"jsonrpc": "2.0", "id": mid, "result": {"tools": [{"name": "slow"}]}})
        name = msg["params"]["name"]
        args = msg["params"].get("arguments", {})
        if name == "slow":
            self.sse_headers()
            self.event(progress(1), eid="a1")
            end = time.time() + args.get("seconds", 2)
            while time.time() < end:
                time.sleep(args.get("heartbeat", 0.2))
                self.event(comment=" ping")
            return self.event({"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "done"}]}}, eid="a2")
        if name == "silent":
            time.sleep(args.get("seconds", 2))
            return self.reply({"jsonrpc": "2.0", "id": mid, "result": {"content": []}})
        if name == "drop":
            events = [("d1", progress(1)), ("d2", progress(2)), ("d3", progress(3)),
                      ("d4", {"jsonrpc": "2.0", "id": mid, "result": {"content": [{"type": "text", "text": "resumed"}]}})]
            with lock:
                state["replay"] = events
            self.sse_headers()
            for eid, data in events[:2]:
                self.event(data, eid=eid)
            try:
                self.connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            self.close_connection = True
            return
        if name == "admin":
            return self.empty(403, {"WWW-Authenticate": 'Bearer error="insufficient_scope", scope="admin:write files:read", '
                                                         'resource_metadata="http://127.0.0.1/.well-known/oauth-protected-resource"'})
        return self.reply({"jsonrpc": "2.0", "id": mid, "error": {"code": -32601, "message": "no tool"}})
    def do_GET(self):
        if self.path.startswith("/control/log"):
            with lock:
                return self.reply(state["log"])
        sid = self.headers.get("Mcp-Session-Id")
        last = self.headers.get("Last-Event-ID")
        with lock:
            mode = state["get_mode"]
            known = sid in state["sessions"]
            replay = list(state["replay"])
        note({"verb": "GET", "session": sid, "lastEventID": last, "status": 405 if (mode == "405" and not last) else 200})
        if mode == "405" and not last:
            return self.empty(405)
        if not known:
            return self.empty(404)
        self.sse_headers()
        if last:
            ids = [e[0] for e in replay]
            rest = replay[ids.index(last) + 1:] if last in ids else []
            for eid, data in rest:
                self.event(data, eid=eid)
            return
        self.event({"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}, eid="g1")
        self.event({"jsonrpc": "2.0", "id": "srv-1", "method": "ping"}, eid="g2")
        self.event({"jsonrpc": "2.0", "id": "srv-2", "method": "sampling/createMessage", "params": {"messages": [], "maxTokens": 5}}, eid="g3")
        end = time.time() + 3
        try:
            while time.time() < end:
                time.sleep(0.25)
                self.event(comment="")
        except OSError:
            pass

server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(server.server_address[1], flush=True)
server.serve_forever()
"""#

    private var process: Process?
    private var base = ""

    override func setUpWithError() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-c", Self.fakeServer]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process
        var line = Data()
        while !line.contains(0x0A) {
            let chunk = out.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            line.append(chunk)
        }
        let port = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(port.isEmpty, "fake server didn't start")
        base = "http://127.0.0.1:\(port)"
    }

    override func tearDown() {
        process?.terminate()
        process?.waitUntilExit()
    }

    // MARK: - Harness

    /// What the backend receives, with arrival times.
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var items: [(at: Date, object: [String: Any], raw: Data)] = []
        func add(_ data: Data) {
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            lock.withLock { items.append((Date(), object, data)) }
        }
        var all: [(at: Date, object: [String: Any], raw: Data)] { lock.withLock { items } }
        func first(where predicate: ([String: Any]) -> Bool) -> (at: Date, object: [String: Any], raw: Data)? {
            all.first { predicate($0.object) }
        }
        func wait(_ timeout: TimeInterval = 10, for predicate: ([String: Any]) -> Bool) -> (at: Date, object: [String: Any], raw: Data)? {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let hit = first(where: predicate) { return hit }
                Thread.sleep(forTimeInterval: 0.02)
            }
            return first(where: predicate)
        }
        func reply(_ id: Int, timeout: TimeInterval = 10) -> [String: Any]? {
            wait(timeout) { ($0["id"] as? NSNumber)?.intValue == id && $0["method"] == nil }?.object
        }
    }

    private func rpc(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object) }

    private func control(_ command: String) throws {
        var request = URLRequest(url: URL(string: "\(base)/control/\(command)")!)
        request.httpMethod = "POST"
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { _, _, _ in done.signal() }.resume()
        _ = done.wait(timeout: .now() + 5)
    }

    private func serverLog() -> [[String: Any]] {
        var result: [[String: Any]] = []
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "\(base)/control/log")!) { data, _, _ in
            result = (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [[String: Any]]) ?? []
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 5)
        return result
    }

    private func makeUpstream(_ inbox: Inbox, timing: HTTPUpstream.Timing = .init(), oauth: Bool = false,
                              signIns: MCPSignIns = MCPSignIns(secrets: .memory()),
                              onSignInProblem: @escaping (String, String) -> Void = { _, _ in }) throws -> HTTPUpstream {
        var environment = MCPRelay.Environment(server: { _ in nil })
        environment.secrets = .memory()
        environment.signIns = signIns
        environment.onSignInProblem = onSignInProblem
        let server = MCPServer(name: "fake", url: "\(base)/mcp", oauth: oauth)
        return try HTTPUpstream(server: server, environment: environment, timing: timing, deliver: { inbox.add($0) })
    }

    private func handshake(_ upstream: HTTPUpstream, _ inbox: Inbox) {
        upstream.send(rpc(["jsonrpc": "2.0", "id": 1, "method": "initialize",
                           "params": ["protocolVersion": "2025-06-18", "capabilities": [:], "clientInfo": ["name": "t", "version": "1"]]]), id: 1)
        XCTAssertNotNil(inbox.reply(1), "initialize answered")
        upstream.send(rpc(["jsonrpc": "2.0", "method": "notifications/initialized"]), id: nil)
    }

    private func isProgress(_ object: [String: Any]) -> Bool { object["method"] as? String == "notifications/progress" }

    // MARK: - (a) incremental delivery + idle rule

    func testEventsArriveAsSentAndAKeptAliveLongToolOutlastsTheIdleLimit() throws {
        try control("get405")
        let inbox = Inbox()
        // Scaled time: idle limit 0.5 s stands in for the old 300 s cap; the tool runs 2.4 s
        // (almost 5× the limit), talking only through `: ping` heartbeats after its first progress.
        let upstream = try makeUpstream(inbox, timing: .init(idle: 0.5, toolCallIdle: 0.5, reconnectDelay: 0.05))
        defer { upstream.stop() }
        handshake(upstream, inbox)
        let start = Date()
        upstream.send(rpc(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                           "params": ["name": "slow", "arguments": ["seconds": 2.4, "heartbeat": 0.15]]]), id: 2)
        guard let result = inbox.reply(2, timeout: 15) else { return XCTFail("no reply") }
        XCTAssertNotNil(result["result"], "long tool must finish, not time out: \(result)")
        guard let progress = inbox.first(where: isProgress), let final = inbox.first(where: { ($0["id"] as? NSNumber)?.intValue == 2 }) else {
            return XCTFail("missing progress")
        }
        let progressAt = progress.at.timeIntervalSince(start), finalAt = final.at.timeIntervalSince(start)
        print(String(format: "STREAM-TIMESTAMPS progress=+%.3fs result=+%.3fs total=%.3fs idleLimit=0.5s", progressAt, finalAt, finalAt))
        XCTAssertLessThan(progressAt, 1.0, "progress must arrive while the tool runs")
        XCTAssertGreaterThan(finalAt - progressAt, 1.5, "progress came well before the result")
        XCTAssertGreaterThan(finalAt, 0.5 * 4, "the call outlived the idle limit several times over")

        // A call that goes silent past the idle limit is what stops, with a clear reason.
        upstream.send(rpc(["jsonrpc": "2.0", "id": 3, "method": "tools/call",
                           "params": ["name": "silent", "arguments": ["seconds": 2.0]]]), id: 3)
        let silent = inbox.reply(3, timeout: 10)
        let message = (silent?["error"] as? [String: Any])?["message"] as? String ?? ""
        print("IDLE-RULE silent call -> \(message)")
        XCTAssertTrue(message.contains("No reply from the server for 0.5 s"), message)
    }

    /// Real time, default timing: a 320 s tool that sends a heartbeat every 15 s finishes. Opt-in
    /// (`CANTRIP_LONG_MCP_TEST=1`) because it takes over five minutes.
    func testRealTimeToolLongerThan300SecondsFinishesWithDefaultTiming() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CANTRIP_LONG_MCP_TEST"] == "1", "set CANTRIP_LONG_MCP_TEST=1")
        try control("get405")
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox)
        defer { upstream.stop() }
        handshake(upstream, inbox)
        let start = Date()
        upstream.send(rpc(["jsonrpc": "2.0", "id": 2, "method": "tools/call",
                           "params": ["name": "slow", "arguments": ["seconds": 320, "heartbeat": 15]]]), id: 2)
        guard let result = inbox.reply(2, timeout: 400) else { return XCTFail("no reply") }
        let total = Date().timeIntervalSince(start)
        print(String(format: "LONG-TOOL total=%.1fs result=%@", total, String(describing: result["result"] ?? result["error"] ?? "")))
        XCTAssertNotNil(result["result"])
        XCTAssertGreaterThan(total, 300)
    }

    func testDefaultTimingIsIdleBasedWithALongToolAllowance() {
        let timing = HTTPUpstream.Timing()
        XCTAssertEqual(timing.idle, 300)
        XCTAssertGreaterThan(timing.toolCallIdle, 300)
    }

    func testEventParserHandlesSplitChunksCRLFCommentsAndPrimers() {
        let body = ": hello\r\nid: p0\r\ndata:\r\n\r\nid: 7\nevent: message\ndata: {\"a\":1}\n\nretry: 2500\ndata: line1\ndata: line2\n\ndata: tail"
        var whole = MCPStreamableHTTP.EventParser()
        let expected = whole.feed(Data(body.utf8)) + whole.finish()
        var split = MCPStreamableHTTP.EventParser()
        var events: [MCPStreamableHTTP.Event] = []
        for byte in Data(body.utf8) { events += split.feed(Data([byte])) }
        events += split.finish()
        XCTAssertEqual(events, expected)
        XCTAssertEqual(events.map(\.data), ["", "{\"a\":1}", "line1\nline2", "tail"])
        XCTAssertEqual(events.map(\.id), ["p0", "7", nil, nil])
        XCTAssertEqual(events[2].retry, 2500)
    }

    // MARK: - (b) GET stream

    func testServerInitiatedStreamDeliversNotificationsAndServerRequests() throws {
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox, timing: .init(reconnectDelay: 0.05))
        defer { upstream.stop() }
        handshake(upstream, inbox)
        let changed = inbox.wait { $0["method"] as? String == "notifications/tools/list_changed" }
        let ping = inbox.wait { $0["method"] as? String == "ping" && $0["id"] as? String == "srv-1" }
        print("GET-STREAM received: \(changed?.object ?? [:]) and \(ping?.object ?? [:])")
        XCTAssertNotNil(changed, "list_changed from the GET stream")
        XCTAssertNotNil(ping, "server request routed to this backend session")
        // The backend's answer to the server request goes back as a POST (202), with no error reply.
        upstream.send(rpc(["jsonrpc": "2.0", "id": "srv-1", "result": [:]]), id: "srv-1")
        let deadline = Date().addingTimeInterval(5)
        var answered = false
        while Date() < deadline, !answered {
            answered = serverLog().contains { $0["verb"] as? String == "POST" && $0["id"] as? String == "srv-1" && $0["method"] is NSNull }
            if !answered { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertTrue(answered, "server request answer reached the server")
        XCTAssertNil(inbox.first { $0["error"] != nil }, "no error replies")
        // A remote server can't use the model: sampling is answered with an error and never reaches the backend.
        var refused = false
        let until = Date().addingTimeInterval(5)
        while Date() < until, !refused {
            refused = serverLog().contains { $0["verb"] as? String == "POST" && $0["id"] as? String == "srv-2" && $0["method"] is NSNull }
            if !refused { Thread.sleep(forTimeInterval: 0.05) }
        }
        print("GET-STREAM sampling refused upstream=\(refused) reachedBackend=\(inbox.first { ($0["method"] as? String)?.hasPrefix("sampling/") == true } != nil)")
        XCTAssertTrue(refused)
        XCTAssertNil(inbox.first { ($0["method"] as? String)?.hasPrefix("sampling/") == true })
    }

    func testServerWithoutAGetStreamAnswering405IsLeftAlone() throws {
        try control("get405")
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox, timing: .init(reconnectDelay: 0.05))
        defer { upstream.stop() }
        handshake(upstream, inbox)
        Thread.sleep(forTimeInterval: 1.0)
        let gets = serverLog().filter { $0["verb"] as? String == "GET" }
        print("GET-405 attempts: \(gets.map { $0["status"] ?? "" })")
        XCTAssertEqual(gets.count, 1, "one GET, then no retry loop after 405")
        upstream.send(rpc(["jsonrpc": "2.0", "id": 4, "method": "tools/list"]), id: 4)
        XCTAssertNotNil(inbox.reply(4)?["result"], "requests keep working")
        XCTAssertNil(inbox.first { $0["error"] != nil })
    }

    // MARK: - (c) resumability

    func testDroppedReplyStreamResumesWithLastEventIDWithoutDuplicatesOrGaps() throws {
        try control("get405")
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox, timing: .init(reconnectDelay: 0.05))
        defer { upstream.stop() }
        handshake(upstream, inbox)
        upstream.send(rpc(["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "drop"]]), id: 5)
        guard let result = inbox.reply(5) else { return XCTFail("no reply after resume") }
        XCTAssertNotNil(result["result"], "\(result)")
        let progress = inbox.all.filter { isProgress($0.object) }
            .compactMap { (($0.object["params"] as? [String: Any])?["progress"] as? NSNumber)?.intValue }
        let finals = inbox.all.filter { ($0.object["id"] as? NSNumber)?.intValue == 5 }
        let resumes = serverLog().filter { $0["verb"] as? String == "GET" && $0["lastEventID"] as? String != nil }
        print("RESUME progress=\(progress) results=\(finals.count) resumeRequests=\(resumes.map { $0["lastEventID"] ?? "" })")
        XCTAssertEqual(progress, [1, 2, 3], "every event once, in order")
        XCTAssertEqual(finals.count, 1)
        XCTAssertEqual(resumes.first?["lastEventID"] as? String, "d2")
    }

    // MARK: - (d) expired session

    func testExpiredSessionRenewsAndRetriesOnce() throws {
        try control("get405")
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox, timing: .init(reconnectDelay: 0.05))
        defer { upstream.stop() }
        handshake(upstream, inbox)
        Thread.sleep(forTimeInterval: 0.2)
        try control("expire")
        upstream.send(rpc(["jsonrpc": "2.0", "id": 7, "method": "tools/list"]), id: 7)
        guard let reply = inbox.reply(7) else { return XCTFail("no reply") }
        XCTAssertNotNil(reply["result"], "retry after renewal succeeded: \(reply)")
        let posts = serverLog().filter { $0["verb"] as? String == "POST" }
            .map { "\($0["method"] as? String ?? "reply")@\($0["session"] as? String ?? "-")" }
        print("RENEW sequence: \(posts)")
        XCTAssertEqual(Array(posts.suffix(4)), ["tools/list@s1", "initialize@-", "notifications/initialized@s2", "tools/list@s2"])
        XCTAssertEqual(inbox.all.filter { $0.object["result"] != nil && ($0.object["result"] as? [String: Any])?["protocolVersion"] != nil }.count, 1,
                       "the renewal's own initialize answer stays in the relay")
        XCTAssertNil(inbox.first { $0["error"] != nil })
    }

    // MARK: - (e) step-up authorization

    func testInsufficientScopeAsksForAScopedSignIn() async throws {
        try control("get405")
        let token = "tok-\(UUID().uuidString)"
        let signIns = MCPSignIns(secrets: .memory())
        let endpoints = MCPOAuth.Endpoints(resource: "\(base)/mcp", issuer: "https://auth.example", authorizationEndpoint: "https://auth.example/authorize",
                                           tokenEndpoint: "https://auth.example/token", registrationEndpoint: nil, scopes: ["files:read"])
        try await signIns.store(MCPOAuth.Credential(endpoints: endpoints, clientID: "client", clientSecret: nil, redirectURI: "http://127.0.0.1:1/cb",
                                                    accessToken: token, refreshToken: nil, expiresAt: nil, signedInAt: Date()), for: "fake")
        final class Problems: @unchecked Sendable { var items: [(String, String)] = []; let lock = NSLock() }
        let problems = Problems()
        let inbox = Inbox()
        let upstream = try makeUpstream(inbox, oauth: true, signIns: signIns) { name, message in
            problems.lock.withLock { problems.items.append((name, message)) }
        }
        defer { upstream.stop() }
        handshake(upstream, inbox)
        upstream.send(rpc(["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "admin"]]), id: 9)
        let reply = inbox.reply(9)
        let message = (reply?["error"] as? [String: Any])?["message"] as? String ?? ""
        print("STEP-UP error=\(message) signInProblem=\(problems.lock.withLock { problems.items })")
        XCTAssertTrue(message.contains("needs more access (admin:write files:read)"), message)
        XCTAssertEqual(problems.lock.withLock { problems.items.first?.0 }, "fake", "a re-sign-in is requested")
        let saved = try await signIns.credential("fake")
        XCTAssertEqual(saved?.requiredScopes, ["admin:write", "files:read"])
        let scopes = await signIns.scopesForSignIn("fake", discovered: ["files:read"])
        XCTAssertEqual(scopes, ["files:read", "admin:write"])
        var next = endpoints
        next.scopes = scopes
        let authorize = MCPOAuth.authorizeURL(next, clientID: "client", redirectURI: "http://127.0.0.1:1/cb", state: "s", verifier: "v")
        let scopeParam = URLComponents(url: authorize!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "scope" }?.value
        print("STEP-UP next sign-in scope=\(scopeParam ?? "nil")")
        XCTAssertEqual(scopeParam, "files:read admin:write")
        // The token went to the server but never into anything the backend or the sign-in prompt sees.
        XCTAssertTrue(serverLog().contains { $0["auth"] as? Bool == true })
        XCTAssertFalse(inbox.all.contains { String(decoding: $0.raw, as: UTF8.self).contains(token) })
        XCTAssertFalse(problems.lock.withLock { problems.items }.contains { $0.1.contains(token) })
        // A connector requests no scopes: its consent page decides (`prepareConnectorConsent`).
        let connectorScopes = await signIns.scopesForSignIn("fake", discovered: ["files:read", "everything"], connector: true)
        XCTAssertEqual(connectorScopes, [])
    }

    func testInsufficientScopeChallengeParsing() {
        XCTAssertEqual(MCPOAuth.insufficientScope(fromChallenge: #"Bearer error="insufficient_scope", scope="a b", resource_metadata="https://x/y""#), ["a", "b"])
        XCTAssertEqual(MCPOAuth.insufficientScope(fromChallenge: #"Bearer error="insufficient_scope""#), [])
        XCTAssertNil(MCPOAuth.insufficientScope(fromChallenge: #"Bearer error="invalid_token", scope="a""#))
        XCTAssertNil(MCPOAuth.insufficientScope(fromChallenge: nil))
        // Only RFC 6749 scope-tokens, at most 20, each at most 128 characters.
        let long = String(repeating: "x", count: 200)
        XCTAssertEqual(MCPOAuth.insufficientScope(fromChallenge: "Bearer error=\"insufficient_scope\", scope=\"ok bad\u{7f} \(long) fine:1\""), ["ok", "fine:1"])
        let many = (0..<50).map { "s\($0)" }.joined(separator: " ")
        XCTAssertEqual(MCPOAuth.insufficientScope(fromChallenge: "Bearer error=\"insufficient_scope\", scope=\"\(many)\"")?.count, 20)
    }
}
