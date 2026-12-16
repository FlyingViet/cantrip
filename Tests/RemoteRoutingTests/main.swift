import CryptoKit
import Foundation
import JavaScriptCore
import Network

private var failures = 0
private func expect(_ condition: Bool, _ message: String) {
    if !condition {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private final class Clock {
    var value = Date()
}

private actor ProbeGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var started: Bool { continuation != nil }
    func wait() async {
        await withCheckedContinuation { continuation = $0 }
    }
    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private actor Stub {
    var calls: [(RemoteRoute, String)] = []
    var failLAN = false
    var failFallback = false
    var status = 200
    func setLANFailure(_ value: Bool) { failLAN = value }
    func setFallbackFailure(_ value: Bool) { failFallback = value }
    func setStatus(_ value: Int) { status = value }
    func clear() { calls = [] }
    func send(_ route: RemoteRoute, _ request: HTTPRequest) throws -> RemoteHTTPResponse {
        calls.append((route, request.method))
        if route.isLAN && failLAN { throw RemoteRouteError.transport("Offline") }
        if !route.isLAN && failFallback { throw RemoteRouteError.transport("Offline") }
        return RemoteHTTPResponse(
            status: status, contentType: "application/json", body: Data(#"{"sessions":[]}"#.utf8)
        )
    }
}

private final class TestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cantrip-routing-test-server")
    private var connections: [NWConnection] = []
    private let respond: Bool

    init(tls: Bool, respond: Bool = true) throws {
        listener = try NWListener(using: tls ? RemoteLANProtocol.listenerParameters(token: "test-token") : .tcp)
        self.respond = respond
    }

    func start() async throws -> NWEndpoint {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(returning: .hostPort(host: "127.0.0.1", port: self.listener.port!))
                case .failed(let error):
                    self.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.connections.append(connection)
                connection.stateUpdateHandler = { state in
                    if case .ready = state, self.respond { self.receive(connection, buffer: Data()) }
                }
                connection.start(queue: self.queue)
            }
            listener.start(queue: queue)
        }
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            let buffer = buffer + (data ?? Data())
            if let request = HTTPRequest.parse(buffer) {
                if request.path == "/gzip" {
                    // Compressed only when the request asks for it, like Cantrip's server.
                    let accepts = HTTPCompression.acceptsGzip(request.headers["accept-encoding"])
                    let payload = accepts ? HTTPCompression.gzip(gzipTestBody)! : gzipTestBody
                    let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                        + "Content-Length: \(payload.count)\r\n"
                        + (accepts ? "Content-Encoding: gzip\r\n" : "") + "Connection: close\r\n\r\n"
                    connection.send(content: Data(header.utf8) + payload,
                                    completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
                let authorized = request.headers["authorization"] == "Bearer test-token"
                let response = RemoteHTTPResponse(
                    status: authorized ? 200 : 401, contentType: "application/json",
                    body: Data((authorized
                        ? (request.path == "/echo" ? request.target : #"{"sessions":[]}"#)
                        : #"{"error":"Unauthorized"}"#).utf8)
                )
                connection.send(content: response.data, completion: .contentProcessed { _ in connection.cancel() })
            } else if !complete && error == nil {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }
}

private let gzipTestBody = Data(String(repeating: #"{"text":"compressible ✦"},"#, count: 400).utf8)

private func shell(_ command: String, input: Data) throws -> Data {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    let stdin = Pipe(), stdout = Pipe()
    process.standardInput = stdin
    process.standardOutput = stdout
    try process.run()
    stdin.fileHandleForWriting.write(input)
    try stdin.fileHandleForWriting.close()
    let output = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return output
}

private func testHTTPCompression() throws {
    for (header, expected) in [("gzip, deflate, br", true), ("GZIP", true), ("*", true), ("br;q=1, gzip;q=0.5", true),
                               ("deflate", false), ("gzip;q=0", false), ("", false)] {
        expect(HTTPCompression.acceptsGzip(header) == expected, "Accept-Encoding \(header) -> \(expected)")
    }
    expect(!HTTPCompression.acceptsGzip(nil), "a missing Accept-Encoding means no gzip")
    expect(HTTPCompression.isCompressible(contentType: "application/json; charset=utf-8")
           && HTTPCompression.isCompressible(contentType: "text/html; charset=utf-8")
           && !HTTPCompression.isCompressible(contentType: "image/jpeg"), "only text-like types are compressed")
    let gzipped = HTTPCompression.gzip(gzipTestBody)!
    expect(gzipped.count < gzipTestBody.count / 10, "repetitive JSON compresses well")
    expect(HTTPCompression.gunzip(gzipped, limit: 1 << 20) == gzipTestBody, "gzip round trips")
    expect(try shell("/usr/bin/gunzip -c", input: gzipped) == gzipTestBody, "the system gunzip reads Cantrip's gzip")
    let system = try shell("/usr/bin/gzip -c", input: gzipTestBody)
    expect(HTTPCompression.gunzip(system, limit: 1 << 20) == gzipTestBody, "Cantrip reads the system gzip")
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-gzip-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("named.json")
    try gzipTestBody.write(to: file)
    let named = try shell("/usr/bin/gzip -c '\(file.path)'", input: Data())
    expect(named[3] & 0x08 != 0, "the system gzip stored a file name")
    expect(HTTPCompression.gunzip(named, limit: 1 << 20) == gzipTestBody, "gzip header fields are skipped")
    var corrupt = gzipped
    corrupt[corrupt.count / 2] ^= 0xFF
    expect(HTTPCompression.gunzip(corrupt, limit: 1 << 20) == nil, "corrupt gzip is rejected")
    expect(HTTPCompression.gunzip(gzipped.prefix(gzipped.count - 3), limit: 1 << 20) == nil, "truncated gzip is rejected")
    expect(HTTPCompression.gunzip(gzipped, limit: 100) == nil, "gzip over the size limit is rejected")
    expect(HTTPCompression.gunzip(Data("not gzip at all, really".utf8), limit: 1 << 20) == nil, "non-gzip is rejected")
    let empty = try shell("/usr/bin/gzip -c", input: Data())
    expect(HTTPCompression.gunzip(empty, limit: 10) == Data(), "an empty gzip body decodes to nothing")

    func raw(_ encoding: String?, _ body: Data) -> Data {
        Data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
              + (encoding.map { "Content-Encoding: \($0)\r\n" } ?? "") + "\r\n").utf8) + body
    }
    expect(try RemoteHTTPResponse.parse(raw("gzip", gzipped))?.body == gzipTestBody, "the relay decodes gzip")
    expect(try RemoteHTTPResponse.parse(raw(nil, gzipTestBody))?.body == gzipTestBody, "plain bodies pass through")
    do {
        _ = try RemoteHTTPResponse.parse(raw("br", gzipped))
        expect(false, "an unsupported encoding must not reach the web view as text")
    } catch is RemoteRouteError {}
    do {
        _ = try RemoteHTTPResponse.parse(raw("gzip", corrupt))
        expect(false, "a corrupt gzip body must fail")
    } catch is RemoteRouteError {}
    let relayed = try RemoteHTTPResponse.parse(raw("gzip", gzipped))!.data
    expect(!String(decoding: relayed.prefix(200), as: UTF8.self).lowercased().contains("content-encoding"),
           "the relay serves decoded bodies without a Content-Encoding header")
}

private func runTests() async throws {
    try testHTTPCompression()
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 8765)
    let lan = RemoteRoute.lan(endpoint)
    let url = URL(string: "http://127.0.0.1:9876")!
    let fallback = RemoteRoute.fallback(url)
    let read = HTTPRequest(method: "GET", path: "/api/v1/sessions",
                           headers: ["authorization": "Bearer test-token"], body: Data())
    let write = HTTPRequest(method: "POST", path: "/api/v1/sessions",
                            headers: read.headers, body: Data())
    for path in ["/api/v1/sessions/tab", "/api/v1/sessions/tab/messages/message"] {
        expect(HTTPRequest(method: "GET", path: path, headers: [:], body: Data()).isHistoryRead,
               "complete history reads get the longer response budget")
        expect(!HTTPRequest(method: "POST", path: path, headers: [:], body: Data()).isHistoryRead,
               "history read budgets must not change mutation routing")
    }
    for path in ["/api/v1/sessions", "/api/v1/sessions/tab/attachments/image/thumbnail", "/health"] {
        expect(!HTTPRequest(method: "GET", path: path, headers: [:], body: Data()).isHistoryRead,
               "lightweight reads retain fast failure deadlines")
    }
    let stub = Stub()
    let clock = Clock()
    let client = RemoteRouteClient(token: "test-token", now: { clock.value }, send: { route, request in
        try await stub.send(route, request)
    })
    await client.update(endpoints: [endpoint], fallback: url)
    _ = try await client.request(read)
    expect(await stub.calls.map(\.0) == [fallback], "Tailscale is preferred even when LAN is healthy")
    expect(await client.probeTask == nil, "healthy Tailscale never probes LAN")
    await stub.clear()
    await client.update(endpoints: [], fallback: url)
    await client.update(endpoints: [endpoint], fallback: url)
    _ = try await client.request(read)
    expect(await stub.calls.map(\.0) == [fallback], "Bonjour churn cannot displace healthy Tailscale")
    clock.value = clock.value.addingTimeInterval(31)
    _ = try await client.request(read)
    expect(await stub.calls.map(\.0) == [fallback, fallback], "cooldown expiry never promotes LAN")
    expect(await client.probeTask == nil, "no LAN recovery probe after cooldown expiry")
    await stub.clear()
    _ = try await client.request(write)
    expect(await stub.calls.map(\.0) == [fallback], "Tailscale handles mutations")
    await client.update(endpoints: [], fallback: url)
    await stub.clear()
    _ = try await client.request(read)
    expect(await stub.calls.map(\.0) == [fallback], "Tailscale only bypasses LAN")
    await client.update(endpoints: [endpoint], fallback: nil)
    await stub.clear()
    _ = try await client.request(read)
    expect(await stub.calls.map(\.0) == [lan], "LAN-only connections still work without a URL")
    expect(await client.probeTask == nil, "LAN-only connections have no Tailscale probes")
    await client.stop()

    let recoveryStub = Stub()
    await recoveryStub.setFallbackFailure(true)
    let recoveryClient = RemoteRouteClient(token: "test-token", now: { clock.value }, send: { route, request in
        try await recoveryStub.send(route, request)
    })
    await recoveryClient.update(endpoints: [endpoint], fallback: url)
    _ = try await recoveryClient.request(read)
    expect(await recoveryStub.calls.map(\.0) == [fallback, lan], "failed Tailscale falls back to LAN")
    expect(await recoveryClient.probeTask == nil, "failed Tailscale backs off before probing")
    await recoveryStub.clear()
    await recoveryClient.update(endpoints: [], fallback: url)
    await recoveryClient.update(endpoints: [endpoint], fallback: url)
    _ = try await recoveryClient.request(read)
    expect(await recoveryStub.calls.map(\.0) == [lan], "Bonjour churn cannot reset Tailscale cooldown")
    clock.value = clock.value.addingTimeInterval(16)
    _ = try await recoveryClient.request(read)
    let failedProbe = await recoveryClient.probeTask
    await failedProbe?.value
    expect(await recoveryClient.preferred == lan, "failed Tailscale probe leaves LAN healthy")
    expect(await recoveryStub.calls.map(\.0) == [lan, lan, fallback], "recovery is a separate Tailscale read")
    await recoveryStub.clear()
    _ = try await recoveryClient.request(read)
    expect(await recoveryStub.calls.map(\.0) == [lan], "failed probe backs off without disrupting LAN")
    clock.value = clock.value.addingTimeInterval(16)
    await recoveryStub.setFallbackFailure(false)
    _ = try await recoveryClient.request(read)
    let probe = await recoveryClient.probeTask
    await probe?.value
    expect(await recoveryClient.preferred == lan, "one probe cannot promote intermittent Tailscale")
    _ = try await recoveryClient.request(read)
    expect(await recoveryClient.probeTask == nil, "recovery confirmations must be spaced apart")
    clock.value = clock.value.addingTimeInterval(4)
    _ = try await recoveryClient.request(read)
    let confirmation = await recoveryClient.probeTask
    await confirmation?.value
    expect(await recoveryClient.preferred == fallback, "two authenticated probes restore Tailscale")
    expect(await recoveryStub.calls.map(\.1).allSatisfy { $0 == "GET" } == true, "recovery only performs reads")
    await recoveryStub.clear()
    _ = try await recoveryClient.request(write)
    expect(await recoveryStub.calls.map(\.0) == [fallback], "recovered Tailscale handles the next mutation")
    await recoveryClient.stop()

    for outcome in ["recover", "remove", "stop"] {
        let gate = ProbeGate()
        let probeStub = Stub()
        let probeClient = RemoteRouteClient(token: "test-token", now: { clock.value }, send: { route, request in
            if !route.isLAN, await probeStub.calls.filter({ !$0.0.isLAN }).isEmpty { await gate.wait() }
            return try await probeStub.send(route, request)
        })
        await probeClient.update(endpoints: [endpoint], fallback: nil)
        _ = try await probeClient.request(read)
        await probeClient.update(endpoints: [endpoint], fallback: url)
        _ = try await probeClient.request(read)
        for _ in 0..<100 {
            if await gate.started { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        expect(await gate.started, "Tailscale recovery starts independently")
        let pendingProbe = await probeClient.probeTask
        _ = try await probeClient.request(write)
        expect(await probeStub.calls.map(\.0) == [lan, lan, lan],
               "reads and mutations continue on LAN while Tailscale probe waits")
        if outcome == "remove" { await probeClient.update(endpoints: [endpoint], fallback: nil) }
        if outcome == "stop" { await probeClient.stop() }
        await gate.resume()
        await pendingProbe?.value
        expect(await probeClient.preferred == lan, "first probe leaves LAN preferred")
        if outcome == "recover" {
            clock.value = clock.value.addingTimeInterval(4)
            _ = try await probeClient.request(read)
            let confirmation = await probeClient.probeTask
            await confirmation?.value
        }
        expect(await probeClient.preferred == (outcome == "recover" ? fallback : lan),
               "only a current, successful probe can promote Tailscale (\(outcome))")
        await probeClient.stop()
    }

    let failedLANStub = Stub()
    await failedLANStub.setLANFailure(true)
    let failedLANClient = RemoteRouteClient(token: "test-token", send: { route, request in
        try await failedLANStub.send(route, request)
    })
    await failedLANClient.update(endpoints: [endpoint], fallback: nil)
    do {
        _ = try await failedLANClient.request(read)
        expect(false, "failed LAN must surface without a Tailscale URL")
    } catch is RemoteRouteError {}
    await failedLANClient.update(endpoints: [endpoint], fallback: url)
    _ = try await failedLANClient.request(read)
    expect(await failedLANStub.calls.map(\.0) == [lan, fallback], "saved Tailscale bypasses failed LAN")
    await failedLANClient.stop()

    let mutationStub = Stub()
    await mutationStub.setFallbackFailure(true)
    let mutationClient = RemoteRouteClient(token: "test-token", send: { route, request in
        try await mutationStub.send(route, request)
    })
    await mutationClient.update(endpoints: [endpoint], fallback: url)
    do {
        _ = try await mutationClient.request(write)
        expect(false, "failed mutation must surface")
    } catch is RemoteRouteError {}
    expect(await mutationStub.calls.count == 1, "uncertain POST is never replayed")
    _ = try await mutationClient.request(read)
    expect(await mutationStub.calls.map(\.0) == [fallback, lan], "later read uses LAN after failed Tailscale send")
    await mutationClient.stop()

    for mode in ["lan", "fallback", "both"] {
        let retryStub = Stub()
        await retryStub.setLANFailure(true)
        await retryStub.setFallbackFailure(true)
        let retryClient = RemoteRouteClient(token: "test-token", send: { route, request in
            try await retryStub.send(route, request)
        })
        await retryClient.update(endpoints: mode == "fallback" ? [] : [endpoint], fallback: mode == "lan" ? nil : url)
        do {
            _ = try await retryClient.request(read)
            expect(false, "offline routes must fail")
        } catch is RemoteRouteError {}
        await retryStub.clear()
        do {
            _ = try await retryClient.request(write)
            expect(false, "mutations must wait for a healthy route")
        } catch is RemoteRouteError {}
        expect(await retryStub.calls.isEmpty, "no writes on routes still in cooldown")
        await retryStub.setLANFailure(false)
        await retryStub.setFallbackFailure(false)
        _ = try await retryClient.request(read)
        expect(await retryStub.calls.count == 1, "all-down recovery retries one route without waiting 30 seconds")
        await retryClient.stop()
    }

    let intermittentStub = Stub()
    let intermittent = RemoteRouteClient(token: "test-token", now: { clock.value }, send: { route, request in
        try await intermittentStub.send(route, request)
    })
    await intermittent.update(endpoints: [endpoint], fallback: nil)
    _ = try await intermittent.request(read)
    await intermittent.update(endpoints: [endpoint], fallback: url)
    for (index, succeeds) in [true, false, true, true].enumerated() {
        await intermittentStub.setFallbackFailure(!succeeds)
        _ = try await intermittent.request(read)
        let probe = await intermittent.probeTask
        expect(probe != nil, "intermittent recovery starts a probe")
        await probe?.value
        expect(await intermittent.preferred == (index == 3 ? fallback : lan),
               "Tailscale recovery requires consecutive successful probes")
        clock.value = clock.value.addingTimeInterval(16)
    }
    await intermittent.stop()

    let lateGate = ProbeGate()
    let lateStub = Stub()
    let lateClient = RemoteRouteClient(token: "test-token", send: { route, request in
        if request.path == "/old" {
            guard !route.isLAN else { throw RemoteRouteError.transport("Unexpected LAN fallback") }
            await lateGate.wait()
            throw RemoteRouteError.transport("Late failure")
        }
        return try await lateStub.send(route, request)
    })
    await lateClient.update(endpoints: [endpoint], fallback: url)
    let lateRequest = Task {
        try await lateClient.request(HTTPRequest(method: "GET", path: "/old", headers: read.headers, body: Data()))
    }
    for _ in 0..<100 {
        if await lateGate.started { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    expect(await lateGate.started, "old request started")
    _ = try await lateClient.request(read)
    await lateGate.resume()
    do {
        _ = try await lateRequest.value
        expect(false, "old failure must surface")
    } catch is CancellationError {}
    expect(await lateClient.preferred == fallback, "late failure cannot demote a newer successful route")
    expect(await lateStub.calls.map(\.0) == [fallback], "stale failure must not switch to healthy LAN")
    _ = try await lateClient.request(write)
    await lateClient.stop()

    for status in [401, 409] {
        let errorStub = Stub()
        await errorStub.setStatus(status)
        let errorClient = RemoteRouteClient(token: "test-token", send: { route, request in
            try await errorStub.send(route, request)
        })
        await errorClient.update(endpoints: [endpoint], fallback: url)
        let response = try await errorClient.request(read)
        expect(response.status == status, "host error passes through unchanged")
        expect(await errorStub.calls.count == 1, "authentication/application errors do not fail over")
        await errorClient.stop()
    }

    let blackhole = try TestServer(tls: false, respond: false)
    let blackholeEndpoint = try await blackhole.start()
    defer { blackhole.stop() }
    let server = try TestServer(tls: false)
    let serverEndpoint = try await server.start()
    defer { server.stop() }
    guard case .hostPort(_, let port) = serverEndpoint else { fatalError("Expected host/port") }
    let liveFallback = URL(string: "http://127.0.0.1:\(port.rawValue)")!
    let live = RemoteRouteClient(token: "test-token")
    await live.update(endpoints: [blackholeEndpoint], fallback: liveFallback)
    let start = Date()
    let response = try await live.request(read)
    expect(response.status == 200, "Tailscale HTTP is used ahead of stalled LAN")
    expect(Date().timeIntervalSince(start) < 1, "initial read never waits for stalled LAN")
    let historyRequest = HTTPRequest(method: "GET", path: "/echo", headers: read.headers, body: Data(),
                                    queryItems: [URLQueryItem(name: "history", value: "recent"),
                                                 URLQueryItem(name: "before", value: UUID().uuidString),
                                                 URLQueryItem(name: "revision", value: "safe&encoded")])
    expect(String(decoding: try await live.request(historyRequest).body, as: UTF8.self) == historyRequest.target,
           "HTTPS forwarding must preserve and encode history cursors and revisions")
    let gzipRequest = HTTPRequest(method: "GET", path: "/gzip", headers: read.headers, body: Data())
    expect(try await live.request(gzipRequest).body == gzipTestBody, "the HTTPS route decodes gzip")
    await live.update(endpoints: [blackholeEndpoint], fallback: nil)
    let lanStart = Date()
    do {
        _ = try await live.request(read)
        expect(false, "stalled LAN-only read must fail")
    } catch is RemoteRouteError {}
    expect(Date().timeIntervalSince(lanStart) < 3.5, "LAN read deadline stays below stale threshold")
    await live.update(endpoints: [blackholeEndpoint], fallback: liveFallback)
    let next = Date()
    _ = try await live.request(read)
    expect(Date().timeIntervalSince(next) < 1, "next read bypasses stalled LAN")
    await live.stop()

    let tls = try TestServer(tls: true)
    let tlsEndpoint = try await tls.start()
    defer { tls.stop() }
    guard case .hostPort(_, let blackholePort) = blackholeEndpoint else { fatalError("Expected host/port") }
    let slowHTTPS = RemoteRouteClient(token: "test-token")
    await slowHTTPS.update(
        endpoints: [tlsEndpoint],
        fallback: URL(string: "https://127.0.0.1:\(blackholePort.rawValue)")!
    )
    let httpsStart = Date()
    expect(try await slowHTTPS.request(read).status == 200, "stalled HTTPS falls back to authenticated LAN")
    let httpsElapsed = Date().timeIntervalSince(httpsStart)
    expect(httpsElapsed >= 2.5, "exercise the HTTPS deadline, not an immediate setup failure")
    expect(httpsElapsed < 4.5, "HTTPS fallback is bounded, not a 12-second stall")
    expect(await slowHTTPS.preferred == .lan(tlsEndpoint), "LAN remains healthy after HTTPS timeout")
    await slowHTTPS.stop()
    let secure = RemoteRouteClient(token: "test-token")
    await secure.update(endpoints: [tlsEndpoint], fallback: nil)
    expect(try await secure.request(read).status == 200, "real authenticated TLS-PSK request succeeds")
    expect(String(decoding: try await secure.request(historyRequest).body, as: UTF8.self) == historyRequest.target,
           "TLS-PSK forwarding must preserve history query parameters")
    expect(try await secure.request(gzipRequest).body == gzipTestBody, "the LAN route asks for gzip and decodes it")
    await secure.stop()
    expect(await negotiatedSuite(at: tlsEndpoint, suites: [0xCCAC], token: "test-token") == 0xCCAC,
           "the listener accepts ECDHE-PSK-ChaCha20 for BoringSSL clients (Windows app)")
    expect(await negotiatedSuite(at: tlsEndpoint, suites: [0xCCAC], token: "wrong-token") == nil,
           "ECDHE-PSK still requires the pairing token")

    let bridge = RemoteLANBridge(token: "test-token")
    await bridge.update(endpoints: [tlsEndpoint], fallback: nil)
    let bridgeURL: URL = try await withCheckedThrowingContinuation { continuation in
        bridge.onReady = { continuation.resume(returning: $0) }
        bridge.onFailure = { continuation.resume(throwing: RemoteRouteError.transport($0)) }
        bridge.start()
    }
    bridge.onReady = nil
    bridge.onFailure = nil
    defer { bridge.stop() }
    var localRequest = URLRequest(url: bridgeURL.appendingPathComponent("api/v1/sessions"))
    localRequest.setValue("Bearer test-token", forHTTPHeaderField: "Authorization")
    let (_, localResponse) = try await URLSession.shared.data(for: localRequest)
    expect((localResponse as? HTTPURLResponse)?.statusCode == 200, "web bridge forwards authenticated LAN request")
    await bridge.update(endpoints: [blackholeEndpoint], fallback: liveFallback)
    let (_, switchedResponse) = try await URLSession.shared.data(for: localRequest)
    expect((switchedResponse as? HTTPURLResponse)?.statusCode == 200,
           "same web origin survives failed LAN and switches to fallback without reload")
    localRequest.setValue(nil, forHTTPHeaderField: "Authorization")
    let (_, unpairedResponse) = try await URLSession.shared.data(for: localRequest)
    expect((unpairedResponse as? HTTPURLResponse)?.statusCode == 401,
           "bridge never injects its pairing token into unauthenticated local requests")

    let raw = RemoteHTTPResponse(status: 200, contentType: "application/json", body: Data("{}".utf8)).data
    expect(String(decoding: raw, as: UTF8.self).contains("Content-Security-Policy:"),
           "bridge preserves the web client's content security policy")
    expect(try RemoteHTTPResponse.parse(raw.dropLast()) == nil, "partial HTTP response waits for body")
    expect(try RemoteHTTPResponse.parse(raw)?.body == Data("{}".utf8), "complete HTTP response round-trips")
    let viewPolicy = "default-src 'none'; script-src https://mobbin.com; frame-ancestors 'self'; sandbox allow-scripts allow-forms"
    let hostView = Data("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Security-Policy: \(viewPolicy)\r\nContent-Length: 2\r\n\r\nok".utf8)
    let bridgedView = String(decoding: try RemoteHTTPResponse.parse(hostView)?.data ?? Data(), as: UTF8.self)
    expect(bridgedView.contains("Content-Security-Policy: \(viewPolicy)\r\n") && !bridgedView.contains("frame-ancestors 'none'"),
           "bridge keeps the host's own policy so sandboxed MCP App views can be framed")
    let injected = RemoteHTTPResponse(status: 200, contentType: "text/html", body: Data(),
                                      contentSecurityPolicy: "default-src *\r\nX-Evil: 1").data
    expect(String(decoding: injected, as: UTF8.self).contains(
        "Content-Security-Policy: \(RemoteHTTPResponse.defaultContentSecurityPolicy)\r\n")
           && !String(decoding: injected, as: UTF8.self).contains("X-Evil"),
           "unsafe policy values fall back to the default instead of splitting headers")
    do {
        _ = try RemoteHTTPResponse.parse(Data("HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n".utf8))
        expect(false, "invalid response length rejected")
    } catch is RemoteRouteError {}

    try await MainActor.run {
        let source = try String(contentsOfFile: "Sources/Cantrip/RemoteControl/RemoteWebApp.swift", encoding: .utf8)
        let start = source.range(of: "    let refreshTask=null,refreshRequested=false,")!
        let end = source.range(of: "    function renderSessions", range: start.upperBound..<source.endIndex)!
        let refresh = String(source[start.lowerBound..<end.lowerBound])
        let context = JSContext()!
        context.exceptionHandler = { _, error in expect(false, "web refresh JavaScript: \(error?.toString() ?? "unknown")") }
        context.evaluateScript("""
        let token="test",selected="a",pending=[],rendered=[],connections=[],timer=null,renderedSession="a";
        // The rest of the page's globals the sliced code touches (sidebar layout off, no navigation).
        let sidebarLayout=false,uiNavigating=false,uiActiveWrites=0,uiMutationWarning=null,tabLink=null;
        let personalConnectionEpoch=0,tokenHandoff=false;
        const history={replaceState(){}},location={pathname:"/",search:""};
        function setText(node,text){node.textContent=text}
        function observeUIRevision(){}
        function observePersonalMascot(){}
        function renderHomeStartFresh(){}
        function scheduleUIReload(){}
        const elements=new Map(),document={hidden:true,addEventListener(){},querySelector(){return null},documentElement:{dataset:{}}};
        const $=id=>{if(!elements.has(id))elements.set(id,{textContent:"",value:"",dataset:{},children:[],append(){},setAttribute(){},
          classList:{toggle(){},add(){},remove(){},contains(){return false}}});return elements.get(id)};
        function api(path){return new Promise((resolve,reject)=>pending.push({path,resolve,reject}))}
        function renderSessions(items){}
        function finishWebReply(){}
        function render(session){if(session)rendered.push(session.id)}
        function connection(active){connections.push(active)}
        function pair(show){}
        \(refresh)
        refresh();refresh();refresh();
        """)
        expect(context.evaluateScript("pending.length")!.toInt32() == 1, "web refreshes coalesce while stalled")
        context.evaluateScript(#"pending.shift().resolve({sessions:[{id:"a"},{id:"b"}]})"#)
        expect(context.evaluateScript("pending[0].path")!.toString() == "/api/v1/sessions/a", "web loads selected session")
        context.evaluateScript(#"selected="b";refresh();pending.shift().resolve({session:{id:"a"}})"#)
        expect(context.evaluateScript("rendered.length")!.toInt32() == 0, "old selected session cannot overwrite new selection")
        context.evaluateScript(#"pending.shift().resolve({sessions:[{id:"a"},{id:"b"}]})"#)
        context.evaluateScript(#"pending.shift().resolve({session:{id:"b"}})"#)
        expect(context.evaluateScript("rendered.join(',')")!.toString() == "b", "coalesced refresh loads current selection")
        expect(context.evaluateScript("pending.length")!.toInt32() == 0, "coalesced refresh drains without a request backlog")
        context.evaluateScript(#"refresh();pending.shift().reject(new Error("Offline"))"#)
        expect(context.evaluateScript("refreshTask === null && connections.at(-1) === false")!.toBool() == true,
               "failed refresh releases the single-flight gate and reports disconnection")
        context.evaluateScript(#"refresh();pending.shift().resolve({sessions:[{id:"b",title:"Updated"}]})"#)
        context.evaluateScript(#"pending.shift().reject(new Error("Large detail timed out"))"#)
        expect(context.evaluateScript("connections.at(-1) === true")!.toBool(),
               "a detail failure must not hide a successful authenticated list refresh")
        expect(context.evaluateScript("$('historyError').textContent.includes('conversation')")!.toBool(),
               "detail failures need a separate visible error")
        context.evaluateScript("""
        historyCache.clear();
        cacheSession({id:"b",historyStartID:"start",messages:[{id:"3"},{id:"4"}],hasOlderMessages:true});
        cacheSession({id:"b",historyStartID:"start",messages:[{id:"1"},{id:"2"},{id:"3"},{id:"4"}],hasOlderMessages:false},false);
        cacheSession({id:"b",historyStartID:"start",messages:[{id:"4"},{id:"5"}],hasOlderMessages:true});
        """)
        expect(context.evaluateScript("historyCache.get('b').messages.map(m=>m.id).join(',')")!.toString() == "1,2,3,4,5",
               "latest windows merge with manually loaded history without duplicates")
        context.evaluateScript("""
        historyCache.clear();
        expandedHistory.clear();
        selected="b";
        cacheSession({id:"b",historyStartID:"u1",supportsPagedHistory:true,hasOlderMessages:false,
          messages:[{id:"u1",role:"user"},{id:"a1",role:"assistant"},{id:"u2",role:"user"},{id:"a2",role:"assistant"}]});
        // Oversized reply (>128KB) causes host to return only [u3, a3] with previousMessageID="a2".
        cacheSession({id:"b",historyStartID:"u1",supportsPagedHistory:true,hasOlderMessages:true,previousMessageID:"a2",
          messages:[{id:"u3",role:"user"},{id:"a3",role:"assistant"}]});
        // Sending a 4th exchange in the open tab preserves exchange 1 without scrolling up first.
        cacheSession({id:"b",historyStartID:"u1",supportsPagedHistory:true,hasOlderMessages:true,previousMessageID:"a1",
          messages:[{id:"u2",role:"user"},{id:"a2",role:"assistant"},{id:"u3",role:"user"},{id:"a3",role:"assistant"},{id:"u4",role:"user"},{id:"a4",role:"assistant"}]});
        """)
        expect(context.evaluateScript("historyCache.get('b').messages.map(m=>m.id).join(',')")!.toString() == "u1,a1,u2,a2,u3,a3,u4,a4",
               "Web cacheSession stitches via previousMessageID and keeps shown exchanges in the open tab")
        expect(context.evaluateScript("historyCache.get('b').hasOlderMessages === false")!.toBool(),
               "Web cacheSession preserves hasOlderMessages=false across previousMessageID stitching")
        context.evaluateScript("""
        // Rolling host trim shifts historyStartID from u1 to u2 while appending [u5, a5].
        cacheSession({id:"b",historyStartID:"u2",supportsPagedHistory:true,hasOlderMessages:true,previousMessageID:"a4",
          messages:[{id:"u5",role:"user"},{id:"a5",role:"assistant"}]});
        """)
        expect(context.evaluateScript("historyCache.get('b').messages.map(m=>m.id).join(',')")!.toString() == "u2,a2,u3,a3,u4,a4,u5,a5",
               "Web cacheSession preserves surviving suffix on rolling historyStartID shift")
        context.evaluateScript(#"cacheSession({id:"b",historyStartID:"reset",messages:[{id:"6"}],hasOlderMessages:false})"#)
        expect(context.evaluateScript("historyCache.get('b').messages.length")!.toInt32() == 1,
               "conversation resets cannot retain unrelated older messages")
        context.evaluateScript("""
        cacheSession({id:"b",historyStartID:"reset",supportsPagedHistory:true,
          messages:Array.from({length:150},(_,id)=>({id:String(id)})),hasOlderMessages:false},false);
        """)
        expect(context.evaluateScript("historyCache.get('b').messages.length")!.toInt32() == 120,
               "unattended browser history remains bounded")
        context.evaluateScript("""
        historyCache.clear();
        cacheSession({id:"d",historyStartID:"start",messages:[{id:"1"},{id:"2"},{id:"3"},{id:"4"}],hasOlderMessages:false},false);
        cacheSession({id:"d",historyStartID:"start",messages:[{id:"3"},{id:"4"},{id:"5"}],deletedMessageIDs:["2","4"],hasOlderMessages:true});
        """)
        expect(context.evaluateScript("historyCache.get('d').messages.map(m=>m.id).join(',')")!.toString() == "1,3,5",
               "messages deleted on another device leave older pages loaded earlier")
        context.evaluateScript("""
        historyCache.clear();
        const watcher={id:"w",agentID:"aw",background:true,status:"running",canCancel:true};
        const side={id:"s",agentID:"as",background:true,status:"idle",canCancel:true};
        const helper={id:"f",agentID:"af",background:false,status:"running",canCancel:true};
        cacheSession({id:"e",historyStartID:"start",backgroundTaskIDs:["w","s"],
          messages:[{id:"1",subagents:[watcher,side,helper]},{id:"2"}],hasOlderMessages:false},false);
        cacheSession({id:"e",historyStartID:"start",backgroundTaskIDs:["s"],messages:[{id:"2"},{id:"3"}],hasOlderMessages:true});
        """)
        expect(context.evaluateScript("historyCache.get('e').messages[0].subagents.map(a=>a.status+':'+a.canCancel).join(',')")!
                   .toString() == "completed:false,idle:true,running:true",
               "a cached background agent the Mac no longer runs settles; running ones and foreground helpers stay")
        context.evaluateScript(#"cacheSession({id:"e",historyStartID:"start",messages:[{id:"3"}],hasOlderMessages:true})"#)
        expect(context.evaluateScript("historyCache.get('e').messages[0].subagents[1].status")!.toString() == "idle",
               "older Macs send no list, so nothing settles")

        let apiStart = source.range(of: "    async function api(")!
        let apiEnd = source.range(of: "    function pair(", range: apiStart.upperBound..<source.endIndex)!
        context.evaluateScript("""
        let deadlines=[],cleared=[],aborted=false,fetches=[];
        const revalidatedReads=new Map();
        function keepRead(){}
        class AbortController {
          constructor(){this.signal={}}
          abort(){aborted=true;this.signal.onabort?.()}
        }
        function setTimeout(callback,ms){deadlines.push({callback,ms});return deadlines.length}
        function clearTimeout(id){cleared.push(id)}
        function fetch(path,options){return new Promise((resolve,reject)=>{
          fetches.push({resolve,reject});if(options.signal)options.signal.onabort=()=>reject(new Error("Timed out"));
        })}
        \(source[apiStart.lowerBound..<apiEnd.lowerBound])
        api("/api/v1/sessions").catch(()=>{});
        """)
        expect(context.evaluateScript("deadlines[0].ms")!.toInt32() == 8000, "web reads have a bounded fallback-aware deadline")
        context.evaluateScript("deadlines[0].callback()")
        expect(context.evaluateScript("aborted && cleared.length === 1")!.toBool() == true,
               "web read timeout aborts the fetch and cleans up its timer")
        context.evaluateScript(#"api("/api/v1/sessions",{method:"POST"}).catch(()=>{})"#)
        expect(context.evaluateScript("deadlines.length")!.toInt32() == 1, "web mutations retain their longer response lifetime")
        context.evaluateScript(#"fetches.at(-1).resolve({ok:true,status:200,text:async()=>"{}",json:async()=>({})})"#)
        context.evaluateScript(#"api("/api/v1/sessions/tab?before=message").catch(()=>{})"#)
        expect(context.evaluateScript("deadlines.at(-1).ms")!.toInt32() == 20000,
               "web recent and older pages allow complete messages to finish downloading")
        context.evaluateScript(#"fetches.at(-1).resolve({ok:true,status:200,text:async()=>"{}",json:async()=>({})})"#)
    }
}

/// Handshakes with only `suites` offered; the negotiated suite, or nil when the handshake fails.
private func negotiatedSuite(at endpoint: NWEndpoint, suites: [UInt16], token: String) async -> UInt16? {
    let tls = NWProtocolTLS.Options()
    let key = Data(SHA256.hash(data: Data(token.utf8))).withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data("cantrip-remote-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, key as dispatch_data_t,
                                            identity as dispatch_data_t)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)
    sec_protocol_options_set_tls_tickets_enabled(tls.securityProtocolOptions, false)
    for suite in suites {
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: suite)!)
    }
    let connection = NWConnection(to: endpoint, using: NWParameters(tls: tls, tcp: NWProtocolTCP.Options()))
    let queue = DispatchQueue(label: "cantrip-routing-test-suite")
    let result: UInt16? = await withCheckedContinuation { continuation in
        var finished = false
        func finish(_ value: UInt16?) {
            guard !finished else { return }
            finished = true
            continuation.resume(returning: value)
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let metadata = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata
                finish(metadata.map {
                    sec_protocol_metadata_get_negotiated_tls_ciphersuite($0.securityProtocolMetadata).rawValue
                })
            case .failed, .waiting, .cancelled: finish(nil)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { finish(nil) }
    }
    connection.cancel()
    return result
}

Task {
    do { try await runTests() } catch {
        failures += 1
        fputs("ERROR: \(error)\n", stderr)
    }
    print(failures == 0 ? "Remote routing tests passed" : "\(failures) remote routing tests failed")
    exit(failures == 0 ? 0 : 1)
}
dispatchMain()
