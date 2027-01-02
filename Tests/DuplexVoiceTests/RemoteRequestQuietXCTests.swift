import Foundation
import Network
import XCTest
@testable import Cantrip

final class RemoteRequestQuietXCTests: XCTestCase {
    private final class LogCapture: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ line: String) { lock.withLock { lines.append(line) } }
        func snapshot() -> [String] { lock.withLock { lines } }
    }

    func testClassifiesClusterAndAPIRoutesWithoutUnknownOrLeakingIdentifiers() {
        let cases: [(String, String, Bool)] = [
            // Low-risk high-frequency polling/heartbeat/replication allowlist -> quiet fast 2xx/3xx.
            ("/cluster/v1/heartbeat", "cluster_heartbeat", true),
            ("/cluster/v1/relay/poll", "cluster_relay_poll", true),
            ("/cluster/v1/relay/rows", "cluster_relay_rows", true),
            ("/cluster/v1/relay/notice", "cluster_relay_notice", true),
            ("/cluster/v1/relay/result/req-1", "cluster_relay_result", true),
            ("/cluster/v1/home/delta", "cluster_home_copy", true),
            ("/cluster/v1/standby/events", "cluster_standby", true),
            ("/cluster/v1/leader/vote", "cluster_leader", true),
            ("/cluster/v1/discovery", "cluster_discovery", true),
            ("/cluster/v1/away", "cluster_away", true),
            ("/cluster/v1/drained", "cluster_drained", true),
            ("/api/v1/cluster/members", "cluster_members", true),
            ("/api/v1/actions/open", "actions_open", true),
            ("/api/v1/live-status", "live-status", true),
            ("/api/v1/live-status/subscription", "live-status", true),
            // Security-sensitive, mutating, enrollment, secret/blob, transfer, upgrade, and future routes MUST always log.
            ("/cluster/v1/relay/intent", "cluster_relay_intent", false),
            ("/cluster/v1/relay/ship", "cluster_relay_ship", false),
            ("/cluster/v1/relay/tool", "cluster_relay_tool", false),
            ("/cluster/v1/relay/future", "cluster_relay", false),
            ("/cluster/v1/join", "cluster_join", false),
            ("/cluster/v1/join/req-secret-99", "cluster_join", false),
            ("/cluster/v1/client", "cluster_client", false),
            ("/cluster/v1/secret/token-id", "cluster_secret", false),
            ("/cluster/v1/blob/deadbeef1234", "cluster_blob", false),
            ("/cluster/v1/transfer/move-123/part/0", "cluster_transfer", false),
            ("/cluster/v1/upgrade/sha256/0", "cluster_upgrade", false),
            ("/cluster/v1/future-endpoint", "cluster_other", false),
            ("/api/v1/clients", "clients", false),
            ("/api/v1/clients/challenge", "clients_challenge", false),
            ("/api/v1/clients/session", "clients_session", false),
            ("/api/v1/mcp", "mcp", false),
            ("/api/v1/actions/card-123/approve", "actions", false),
            ("/api/v1/settings", "settings", false),
            ("/api/v1/watch/decisions/card-42", "watch_decisions", false),
            ("/mcp-app/widget-1", "mcp_app", false),
            ("/remote-page.js", "remote_page", false),
            ("/familiar", "familiar", false),
            ("/health", "health", false),
            ("/api/v1/ready", "ready", false),
            ("/api/v1/sessions/SECRET_ID/messages", "session", false),
        ]

        for (path, expectedRoute, expectedQuiet) in cases {
            let classified = RemoteRequestTrace.classifyRoute(path)
            XCTAssertEqual(classified.route, expectedRoute, "path=\(path)")
            XCTAssertEqual(classified.quietRoutineSuccess, expectedQuiet, "path=\(path)")
            XCTAssertFalse(classified.route.contains("SECRET"))
            XCTAssertFalse(classified.route.contains("deadbeef"))
            XCTAssertFalse(classified.route.contains("req-secret"))
        }
    }

    func testRoutineRoutesSuppressFast2xxButAlwaysLogErrorsSlowAndNonRoutine() {
        final class FakeClock: @unchecked Sendable {
            var ns: UInt64 = 1_000_000_000
        }

        // Fast 200 on routine route -> suppressed.
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data()))
            clock.ns += 12_000_000 // 12 ms
            trace.response(status: 200, bytes: 2)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertTrue(logs.snapshot().isEmpty, "Fast routine 200 must stay quiet")
        }

        // Fast 304 on routine route -> suppressed.
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "GET", path: "/api/v1/actions/open", headers: [:], body: Data()))
            clock.ns += 5_000_000 // 5 ms
            trace.response(status: 304, bytes: 0)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertTrue(logs.snapshot().isEmpty)
        }

        // Slow (>= 500 ms) 200 on routine route -> logged with route label!
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data()))
            clock.ns += 550_000_000 // 550 ms
            trace.response(status: 200, bytes: 2)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertEqual(logs.snapshot().count, 1)
            XCTAssertTrue(logs.snapshot()[0].contains("route=cluster_heartbeat"))
            XCTAssertTrue(logs.snapshot()[0].contains("status=200"))
        }

        // 4xx/5xx error on routine route -> always logged!
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data()))
            clock.ns += 3_000_000
            trace.response(status: 500, bytes: 18)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertEqual(logs.snapshot().count, 1)
            XCTAssertTrue(logs.snapshot()[0].contains("route=cluster_heartbeat"))
            XCTAssertTrue(logs.snapshot()[0].contains("status=500"))
        }

        // Watchdog `outcome=slow` on routine route -> always logged!
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/relay/poll", headers: [:], body: Data()))
            clock.ns += 1_100_000_000
            trace.report(outcome: "slow", terminal: false)
            XCTAssertEqual(logs.snapshot().count, 1)
            XCTAssertTrue(logs.snapshot()[0].contains("route=cluster_relay_poll"))
            XCTAssertTrue(logs.snapshot()[0].contains("outcome=slow"))
        }

        // Start request timing resets elapsed time so idle keep-alive time isn't charged to the next request.
        do {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            clock.ns += 25_000_000_000 // 25 seconds idle before bytes arrive
            trace.startRequestTiming()
            trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data()))
            clock.ns += 4_000_000 // 4 ms actual request
            trace.response(status: 200, bytes: 2)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertTrue(logs.snapshot().isEmpty, "Idle time before first byte must not inflate total_ms past 500 ms")
        }

        // Non-routine and security-sensitive cluster routes still log normally on fast 200.
        for (path, expectedRoute) in [
            ("/health", "health"),
            ("/cluster/v1/join", "cluster_join"),
            ("/cluster/v1/secret/mcp.demo.KEY", "cluster_secret"),
            ("/cluster/v1/relay/intent", "cluster_relay_intent"),
            ("/cluster/v1/relay/ship", "cluster_relay_ship"),
            ("/cluster/v1/relay/tool", "cluster_relay_tool"),
            ("/api/v1/clients/challenge", "clients_challenge"),
        ] {
            let clock = FakeClock()
            let logs = LogCapture()
            let trace = RemoteRequestTrace(nowNanoseconds: { clock.ns }, log: logs.append)
            trace.identify(HTTPRequest(method: "POST", path: path, headers: [:], body: Data()))
            clock.ns += 1_000_000
            trace.response(status: 200, bytes: 16)
            trace.report(outcome: "sent", terminal: true)
            XCTAssertEqual(logs.snapshot().count, 1, "Security-sensitive/non-routine route \(path) must log fast 200")
            XCTAssertTrue(logs.snapshot()[0].contains("route=\(expectedRoute)"), logs.snapshot()[0])
        }
    }

    func testIdleKeepAliveConnectionDoesNotArmWatchdogUntilRequestBytesArrive() throws {
        let queue = DispatchQueue(label: "cantrip.test.keepalive-watchdog")
        let logs = LogCapture()
        let listenerReady = DispatchSemaphore(value: 0)
        let acceptedSem = DispatchSemaphore(value: 0)
        let cycleDone = DispatchSemaphore(value: 0)

        final class ConnBox: @unchecked Sendable {
            var connection: RemoteRequestConnection?
        }
        let box = ConnBox()

        let listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { state in
            if case .ready = state { listenerReady.signal() }
        }
        listener.newConnectionHandler = { socket in
            let conn = RemoteRequestConnection(socket: socket, queue: queue, log: logs.append)
            box.connection = conn
            conn.start()
            acceptedSem.signal()
        }
        listener.start(queue: queue)
        defer { listener.cancel() }

        XCTAssertEqual(listenerReady.wait(timeout: .now() + 5), .success)
        let port = listener.port!

        let client = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let clientReady = DispatchSemaphore(value: 0)
        client.stateUpdateHandler = { state in
            if case .ready = state { clientReady.signal() }
        }
        client.start(queue: DispatchQueue(label: "cantrip.test.keepalive-client"))
        defer { client.cancel() }

        XCTAssertEqual(clientReady.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(acceptedSem.wait(timeout: .now() + 5), .success)
        guard let conn = box.connection else {
            return XCTFail("Expected accepted connection")
        }

        // Before any request bytes arrive: watchdog MUST NOT be armed (prevents idle route=unparsed outcome=slow).
        XCTAssertFalse(conn.hasReceivedBytes)
        XCTAssertFalse(conn.hasWatchdogArmed, "Fresh socket with 0 bytes must not arm slow-request watchdog")

        // First request bytes arrive -> watchdog arms.
        queue.sync {
            conn.noteRequestBytesArrived()
            conn.trace.identify(HTTPRequest(method: "POST", path: "/cluster/v1/heartbeat", headers: [:], body: Data()))
        }
        XCTAssertTrue(conn.hasReceivedBytes)
        XCTAssertTrue(conn.hasWatchdogArmed, "Active request after bytes arrive must arm slow-request watchdog")

        // Complete a keep-alive response -> connection resets for next cycle without arming watchdog!
        queue.sync {
            conn.onKeepAliveCycleComplete = {
                conn.armIdleTimeout(45)
                cycleDone.signal()
            }
        }
        let body = Data(#"{"ok":true}"#.utf8)
        let resp = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: keep-alive\r\n\r\n".utf8) + body
        conn.send(resp, status: 200, bodyBytes: body.count, keepAlive: true)

        XCTAssertEqual(cycleDone.wait(timeout: .now() + 5), .success)
        XCTAssertFalse(conn.hasReceivedBytes, "Idle keep-alive socket must reset hasReceivedBytes between requests")
        XCTAssertFalse(conn.hasWatchdogArmed, "Idle keep-alive socket must NOT arm slow-request watchdog while waiting for next request")

        // Closing an idle keep-alive connection logs nothing (and fast routine 200 stayed quiet).
        conn.closeImmediately()
        queue.sync {}
        let recorded = logs.snapshot()
        XCTAssertFalse(recorded.contains { $0.contains("route=unparsed") && $0.contains("outcome=slow") })
        XCTAssertTrue(recorded.isEmpty, "Routine fast 200 + clean idle keep-alive close should produce 0 log lines, got: \(recorded)")
    }
}
