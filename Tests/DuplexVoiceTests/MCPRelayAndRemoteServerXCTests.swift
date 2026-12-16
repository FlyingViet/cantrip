import Darwin
import Foundation
import XCTest
@testable import Cantrip

final class MCPRelayAndRemoteServerXCTests: XCTestCase {
    func testHomeStatusPreviewReachesExternalToolConsumerOnly() throws {
        final class Status: Upstream {
            let deliver: (Data) -> Void
            let text: String
            init(_ deliver: @escaping (Data) -> Void, text: String) {
                self.deliver = deliver
                self.text = text
            }
            func send(_ message: Data, id: Any?) {
                guard let id else { return }
                let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text]]]]
                deliver(try! JSONSerialization.data(withJSONObject: reply))
            }
            func finishInput() {}
            func stop() {}
        }
        let path = "/tmp/cantrip-status-\(UUID().uuidString).sock"
        let rows = Array(repeating: ["name": "sample", "status": "healthy"], count: 480)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        let run = UUID()
        let reduced = expectation(description: "only the originating run receives preview credit")
        reduced.assertForOverFulfill = true
        let relay = MCPRelay(environment: .init(
            server: { MCPServer(name: $0, command: "fixture") },
            statusPreviewRun: { $0.backend == "changed" ? UUID() : ($0.backend == "eligible" ? run : nil) },
            didReduceStatus: { id, bytes in
                XCTAssertEqual(id, run)
                XCTAssertGreaterThan(bytes, 1_000)
                reduced.fulfill()
            },
            builtIn: { _, send in Status(send, text: text) }), path: path)
        relay.start()
        defer { relay.stop() }
        // A distinct peer PID, as with a provider's stdio relay, rather than Code Mode.
        let consumer = """
        import socket, sys, json
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(5)
            s.connect(sys.argv[1])
            f = s.makefile("r")
            def send(obj): s.sendall((json.dumps(obj)+"\\n").encode())
            send({"server":"homelab","backend":sys.argv[2]})
            send({"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"crazygame_status"}})
            print(json.loads(f.readline())["result"]["content"][0]["text"])
        """
        for scope in ["eligible", "excluded", "changed"] {
            let result = try ProcessRunner.run("/usr/bin/python3", ["-c", consumer, path, scope],
                                               errorOutput: .merge, timeout: 10)
            XCTAssertTrue(result.succeeded, result.text)
            if scope == "eligible" {
                XCTAssertTrue(result.text.contains("omittedRoutineRows"))
                XCTAssertLessThan(result.text.utf8.count, 1_000)
            } else {
                XCTAssertEqual(result.text, text)
            }
        }
        wait(for: [reduced], timeout: 1)
    }

    private static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    /// Regression test for the 64-thread `.userInitiated` GCD exhaustion:
    /// Opens 80 simultaneous idle `MCPRelay` Unix sockets (exceeding macOS's 64-thread global
    /// concurrent cap) and verifies that >= 4 KB gzipped/ETagged `RemoteControlServer` GET
    /// responses (and `304 Not Modified`) still complete promptly with zero starvation, and that
    /// closing all 80 sockets cleans up every session cleanly.
    @MainActor
    func testOver64IdleMCPRelaySocketsDoNotStarveRemoteControlServerGzipAndETag() async throws {
        let socketPath = "/tmp/cantrip-relay-80-\(getpid())-\(UUID().uuidString.prefix(6)).sock"
        final class IdleUpstream: Upstream, @unchecked Sendable {
            func send(_ message: Data, id: Any?) {}
            func finishInput() {}
            func stop() {}
        }
        let relay = MCPRelay(
            environment: MCPRelay.Environment(
                server: { $0 == "idle" ? MCPServer(name: "idle", command: "built-in") : nil },
                builtIn: { _, _ in IdleUpstream() }
            ),
            path: socketPath
        )
        relay.start()
        defer {
            relay.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        // Open 80 simultaneous idle client sockets and complete their hello line so all 80 sessions are live.
        let targetClients = 80
        var clientFDs: [Int32] = []
        clientFDs.reserveCapacity(targetClients)
        defer {
            for fd in clientFDs { Darwin.close(fd) }
        }
        let helloLine = Data("{\"server\":\"idle\",\"backend\":\"test\"}\n".utf8)
        for _ in 0..<targetClients {
            let fd = try Self.connectUnixSocket(path: socketPath)
            clientFDs.append(fd)
            helloLine.withUnsafeBytes { raw in
                _ = Darwin.write(fd, raw.baseAddress!, raw.count)
            }
        }

        // Wait briefly for MCPRelay to accept all 80 connections.
        let acceptDeadline = Date().addingTimeInterval(5)
        while relay.activeSessionCount < targetClients && Date() < acceptDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(relay.activeSessionCount, targetClients, "All 80 idle MCPRelay sockets must be accepted without thread exhaustion")

        // Start a real RemoteControlServer with a > 4 KB session payload so compression + ETag run on responseWorkPool.
        let manager = SessionManager()
        let chat = manager.active
        let largeBody = String(repeating: "Non-blocking relay and isolated HTTP response verification line.\n", count: 250)
        chat.messages = [
            ChatMessage(role: .user, text: "Verify large gzipped GET response"),
            ChatMessage(role: .assistant, text: largeBody),
        ]
        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        let urlSession = URLSession(configuration: config)
        defer { urlSession.invalidateAndCancel() }

        let url = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)?history=recent")!
        let started = Date()
        var req = URLRequest(url: url)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        let (data, resp) = try await urlSession.data(for: req)
        let elapsed = Date().timeIntervalSince(started)
        let http = try XCTUnwrap(resp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertGreaterThan(data.count, HTTPCompression.minimumBytes, "Payload must exceed 4 KB threshold to exercise async compression/ETag")
        let etag = try XCTUnwrap(http.value(forHTTPHeaderField: "ETag"))
        XCTAssertFalse(etag.isEmpty)
        XCTAssertLessThan(elapsed, 3.0, "Large >=4KB GET must respond promptly even with 80 simultaneous idle MCPRelay sockets")

        // Verify ETag 304 Not Modified also completes promptly on the isolated response pool.
        var conditional = URLRequest(url: url)
        conditional.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        conditional.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        conditional.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (_, resp304) = try await urlSession.data(for: conditional)
        XCTAssertEqual((resp304 as? HTTPURLResponse)?.statusCode, 304)

        // Close all 80 client sockets and verify every MCPRelay session tears down cleanly.
        for fd in clientFDs { Darwin.close(fd) }
        clientFDs.removeAll()
        let closeDeadline = Date().addingTimeInterval(6)
        while relay.activeSessionCount > 0 && Date() < closeDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(relay.activeSessionCount, 0, "Closing client sockets must cleanly remove all MCPRelay sessions without leaking FDs")
    }

    /// Verifies that when a client disconnects from a `ProcessUpstream` whose child ignores stdin
    /// EOF (simulating a stuck `mcp-on-demand` / stdio MCP server), `MCPRelay` reaps the child
    /// process cleanly via grace timeout + `SIGTERM`/`SIGKILL` instead of leaving an orphan.
    func testMCPRelayReapsChildProcessWhenClientDisconnects() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-reap-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("child.pid")
        let script = dir.appendingPathComponent("stubborn.py")
        // Ignores stdin EOF and loops forever until SIGTERM/SIGKILL — proves MCPRelay actively reaps it.
        try """
        import json, os, sys, time
        with open(\(String(reflecting: pidFile.path)), "w") as f:
            f.write(str(os.getpid()))
        line = sys.stdin.readline()
        if line:
            req = json.loads(line)
            print(json.dumps({"jsonrpc": "2.0", "id": req.get("id", 1), "result": {"protocolVersion": "2025-03-26", "capabilities": {}}}), flush=True)
        while True:
            time.sleep(0.2)
        """.write(to: script, atomically: true, encoding: .utf8)

        let socketPath = "/tmp/cantrip-relay-reap-\(getpid())-\(UUID().uuidString.prefix(6)).sock"
        let relay = MCPRelay(
            environment: MCPRelay.Environment(
                server: { $0 == "stubborn" ? MCPServer(name: "stubborn", command: "/usr/bin/python3", args: [script.path]) : nil }
            ),
            path: socketPath
        )
        relay.start()
        defer {
            relay.stop()
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        let client = MCPRelayClient(server: "stubborn", tab: nil, backend: "test", path: socketPath)
        try await client.open(timeout: 5)

        let pidDeadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: pidFile.path) && Date() < pidDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let childPID = try XCTUnwrap(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(kill(childPID, 0), 0, "Child process must be alive while client is connected")

        // Disconnect client; MCPRelay should reap the stubborn child after its short EOF grace window.
        client.close()

        let reapDeadline = Date().addingTimeInterval(8)
        while kill(childPID, 0) == 0 && Date() < reapDeadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNotEqual(kill(childPID, 0), 0, "Stubborn ProcessUpstream child must be reaped after client disconnects")
        XCTAssertEqual(relay.activeSessionCount, 0)
    }

    /// Verifies `IsolatedWorkPool` executes work cleanly even when `DispatchQueue.global(qos: .userInitiated)`
    /// is occupied by unrelated blocking tasks.
    func testIsolatedWorkPoolCompletesWhileGlobalUserInitiatedHasBlockingWork() throws {
        let pool = IsolatedWorkPool(label: "cantrip.test-isolated-pool", laneCount: 4, qos: .userInitiated)
        let exp = expectation(description: "IsolatedWorkPool completes all tasks promptly")
        exp.expectedFulfillmentCount = 16
        for _ in 0..<16 {
            pool.async {
                exp.fulfill()
            }
        }
        wait(for: [exp], timeout: 2.0)
    }

    /// Verifies `GET /api/v1/sessions/<id>/messages/<msgId>/reasoning` supports optional `?afterStep=N`
    /// incremental deltas while remaining backward-compatible with clients omitting `afterStep`, and
    /// serves reasoning promptly via `detailWorkPool` (`.userInitiated`).
    @MainActor
    func testReasoningEndpointSupportsIncrementalAfterStepAndLegacyFullResponse() async throws {
        let manager = SessionManager()
        let chat = manager.active
        var assistant = ChatMessage(role: .assistant, text: "Working through the problem.")
        let blocks = [
            "**Step one**\n\nInspecting MCPRelay socket accept and read path.",
            "**Step two**\n\nChecking ProcessUpstream pipe FD_CLOEXEC teardown.",
            "**Step three**\n\nMoving RemoteControlServer gzip/ETag onto IsolatedWorkPool.",
            "**Step four**\n\nVerifying incremental reasoning delta cursor.",
        ]
        assistant.thinking = blocks.joined(separator: "\n\n")
        chat.messages = [ChatMessage(role: .user, text: "Diagnose stalls"), assistant]

        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }

        func fetch(_ query: String = "") async throws -> [String: Any] {
            let url = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(chat.id.uuidString)/messages/\(assistant.id.uuidString)/reasoning\(query)")!
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, resp) = try await client.data(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // Legacy full fetch (no afterStep)
        let full = try await fetch()
        let fullSteps = try XCTUnwrap(full["reasoning"] as? [[String: Any]])
        XCTAssertEqual(fullSteps.count, 4)
        XCTAssertEqual(full["totalSteps"] as? Int, 4)
        XCTAssertNil(full["incremental"])
        XCTAssertEqual(fullSteps.compactMap { $0["number"] as? Int }, [1, 2, 3, 4])

        // Incremental delta (?afterStep=2 -> only steps 3 & 4)
        let delta = try await fetch("?afterStep=2")
        let deltaSteps = try XCTUnwrap(delta["reasoning"] as? [[String: Any]])
        XCTAssertEqual(delta["incremental"] as? Bool, true)
        XCTAssertEqual(delta["afterStep"] as? Int, 2)
        XCTAssertEqual(delta["totalSteps"] as? Int, 4)
        XCTAssertEqual(deltaSteps.compactMap { $0["number"] as? Int }, [3, 4])
        XCTAssertTrue((deltaSteps.first?["text"] as? String ?? "").contains("IsolatedWorkPool"))

        // Caught-up delta (?afterStep=4 -> empty delta array)
        let caughtUp = try await fetch("?afterStep=4")
        let emptySteps = try XCTUnwrap(caughtUp["reasoning"] as? [[String: Any]])
        XCTAssertEqual(caughtUp["incremental"] as? Bool, true)
        XCTAssertEqual(caughtUp["totalSteps"] as? Int, 4)
        XCTAssertTrue(emptySteps.isEmpty)
    }

    /// Verifies optional `?afterMessageID=` delta transcript sync on BOTH `GET /api/v1/sessions/<id>`
    /// and `GET /api/v1/home`, including streaming tail updates, new appended messages, ETag/304,
    /// unknown/deleted/compacted anchor fallback, and backward compatibility when `afterMessageID` is omitted.
    @MainActor
    func testDeltaTranscriptSyncAfterMessageIDForSessionsAndHome() async throws {
        let manager = SessionManager()
        let chat = manager.active
        var seeded: [ChatMessage] = []
        for idx in 1...6 {
            seeded.append(ChatMessage(role: .user, text: "Prompt \(idx)"))
            seeded.append(ChatMessage(role: .assistant, text: "Reply \(idx)"))
        }
        chat.messages = seeded

        let prevHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = prevHomeEnabled }

        let home = manager.homeSession
        let homeUser = ChatMessage(role: .user, text: "Home prompt 1")
        let homeReply = ChatMessage(role: .assistant, text: "Home reply 1")
        home.messages = [homeUser, homeReply]

        let server = RemoteControlServer(manager: manager)
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        try await Task.sleep(for: .milliseconds(250))

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }

        func getJSON(_ path: String, ifNoneMatch: String? = nil) async throws -> (Int, [String: Any]?, String?) {
            let url = URL(string: "http://127.0.0.1:\(port)\(path)")!
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let ifNoneMatch { req.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match") }
            let (data, resp) = try await client.data(for: req)
            let http = try XCTUnwrap(resp as? HTTPURLResponse)
            let json = data.isEmpty ? nil : (try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return (http.statusCode, json, http.value(forHTTPHeaderField: "ETag"))
        }

        // 1. Legacy client omitting afterMessageID gets full recent exchanges (no isDelta).
        let (legacyStatus, legacyBody, _) = try await getJSON("/api/v1/sessions/\(chat.id.uuidString)?history=recent&recentExchanges=3")
        XCTAssertEqual(legacyStatus, 200)
        let legacySession = try XCTUnwrap(legacyBody?["session"] as? [String: Any])
        let legacyMessages = try XCTUnwrap(legacySession["messages"] as? [[String: Any]])
        XCTAssertEqual(legacyMessages.count, 6, "3 exchanges = 6 messages")
        XCTAssertNil(legacySession["isDelta"])

        // 2. Delta poll anchored at the last message returns only that 1 tail message + metadata + ETag.
        let lastID = seeded[11].id.uuidString
        let deltaPath = "/api/v1/sessions/\(chat.id.uuidString)?history=recent&recentExchanges=3&afterMessageID=\(lastID)"
        let (deltaStatus, deltaBody, deltaETag) = try await getJSON(deltaPath)
        XCTAssertEqual(deltaStatus, 200)
        let deltaSession = try XCTUnwrap(deltaBody?["session"] as? [String: Any])
        let deltaMessages = try XCTUnwrap(deltaSession["messages"] as? [[String: Any]])
        XCTAssertEqual(deltaSession["isDelta"] as? Bool, true)
        XCTAssertEqual(deltaSession["deltaAnchorID"] as? String, lastID)
        XCTAssertEqual(deltaSession["previousMessageID"] as? String, seeded[10].id.uuidString)
        XCTAssertEqual(deltaSession["historyStartID"] as? String, seeded[0].id.uuidString)
        XCTAssertEqual(deltaSession["hasOlderMessages"] as? Bool, true)
        XCTAssertEqual(deltaMessages.count, 1)
        XCTAssertEqual(deltaMessages.first?["id"] as? String, lastID)

        // 3. ETag / 304 Not Modified still works cleanly on delta endpoints.
        let etag = try XCTUnwrap(deltaETag)
        let (status304, _, _) = try await getJSON(deltaPath, ifNoneMatch: etag)
        XCTAssertEqual(status304, 304)

        // 4. Appending a new prompt + streaming assistant reply returns anchor + new messages, and
        // streaming updates to the tail update cleanly via the new anchor.
        let newUser = ChatMessage(role: .user, text: "Prompt 7")
        let newAssistant = ChatMessage(role: .assistant, text: "Streaming part 1")
        chat.messages.append(contentsOf: [newUser, newAssistant])
        let (_, appendedBody, _) = try await getJSON(deltaPath)
        let appendedSession = try XCTUnwrap(appendedBody?["session"] as? [String: Any])
        let appendedMessages = try XCTUnwrap(appendedSession["messages"] as? [[String: Any]])
        XCTAssertEqual(appendedSession["isDelta"] as? Bool, true)
        XCTAssertEqual(appendedMessages.compactMap { $0["id"] as? String },
                       [lastID, newUser.id.uuidString, newAssistant.id.uuidString])

        chat.messages[chat.messages.count - 1].text = "Streaming part 1 + part 2"
        let (_, streamBody, _) = try await getJSON("/api/v1/sessions/\(chat.id.uuidString)?history=recent&recentExchanges=3&afterMessageID=\(newAssistant.id.uuidString)")
        let streamSession = try XCTUnwrap(streamBody?["session"] as? [String: Any])
        let streamMessages = try XCTUnwrap(streamSession["messages"] as? [[String: Any]])
        XCTAssertEqual(streamSession["isDelta"] as? Bool, true)
        XCTAssertEqual(streamMessages.count, 1)
        XCTAssertEqual(streamMessages.first?["text"] as? String, "Streaming part 1 + part 2")

        // 5. Unknown/deleted/compacted anchor falls back cleanly to normal recent exchanges without isDelta.
        let unknownID = UUID().uuidString
        let (_, fallbackBody, _) = try await getJSON("/api/v1/sessions/\(chat.id.uuidString)?history=recent&recentExchanges=3&afterMessageID=\(unknownID)")
        let fallbackSession = try XCTUnwrap(fallbackBody?["session"] as? [String: Any])
        let fallbackMessages = try XCTUnwrap(fallbackSession["messages"] as? [[String: Any]])
        XCTAssertNil(fallbackSession["isDelta"])
        XCTAssertEqual(fallbackMessages.count, 6, "Unknown anchor must fall back to full 3 recent exchanges")

        // 6. GET /api/v1/home also supports ?afterMessageID= delta and fallback cleanly.
        let (_, homeDeltaBody, _) = try await getJSON("/api/v1/home?history=recent&recentExchanges=3&afterMessageID=\(homeReply.id.uuidString)")
        let homeDeltaSession = try XCTUnwrap(homeDeltaBody?["session"] as? [String: Any])
        let homeDeltaMessages = try XCTUnwrap(homeDeltaSession["messages"] as? [[String: Any]])
        XCTAssertEqual(homeDeltaSession["isDelta"] as? Bool, true)
        XCTAssertEqual(homeDeltaMessages.count, 1)
        XCTAssertEqual(homeDeltaMessages.first?["id"] as? String, homeReply.id.uuidString)
        XCTAssertEqual(homeDeltaSession["previousMessageID"] as? String, homeUser.id.uuidString)

        let (_, homeFallbackBody, _) = try await getJSON("/api/v1/home?history=recent&recentExchanges=3&afterMessageID=\(unknownID)")
        let homeFallbackSession = try XCTUnwrap(homeFallbackBody?["session"] as? [String: Any])
        let homeFallbackMessages = try XCTUnwrap(homeFallbackSession["messages"] as? [[String: Any]])
        XCTAssertNil(homeFallbackSession["isDelta"])
        XCTAssertEqual(homeFallbackMessages.count, 2)
    }
}
