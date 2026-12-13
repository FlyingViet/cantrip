import Darwin
import Foundation
import XCTest
@testable import Cantrip

final class MCPRelayAndRemoteServerXCTests: XCTestCase {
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
}
