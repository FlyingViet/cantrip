import CryptoKit
import Foundation
import XCTest
@testable import Cantrip

@MainActor
final class WatchInternetRouteXCTests: XCTestCase {
    func testCLIEnvironmentForcesTailscaleCLIModeUnderLaunchd() {
        let launchdEnv: [String: String] = [
            "HOME": "/Users/example",
            "USER": "example",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "XPC_SERVICE_NAME": "com.cantrip.engine",
        ]
        let env = WatchInternetRoute.cliEnvironment(from: launchdEnv)
        XCTAssertEqual(env["TAILSCALE_BE_CLI"], "1")
        XCTAssertEqual(env["HOME"], "/Users/example")
        XCTAssertEqual(env["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        XCTAssertNil(env["SHLVL"])
    }

    func testMacAppTailscaleCLIExitsPromptlyWithoutSHLVLWhenUsingCLIEnvironment() throws {
        let macAppCLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: macAppCLI),
            "Tailscale.app not installed on this Mac"
        )
        // Reproduces the exact launchd engine environment (no SHLVL). Without TAILSCALE_BE_CLI=1,
        // Tailscale.app launches in GUI mode and times out instead of returning JSON.
        let strippedLaunchdEnv = WatchInternetRoute.cliEnvironment(from: [
            "HOME": NSHomeDirectory(),
            "USER": NSUserName(),
            "LOGNAME": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TMPDIR": NSTemporaryDirectory(),
            "XPC_SERVICE_NAME": "com.cantrip.test.engine",
            "XPC_FLAGS": "0x0",
        ])
        let result = try ProcessRunner.run(
            macAppCLI,
            ["serve", "status", "--json"],
            environment: strippedLaunchdEnv,
            errorOutput: .merge,
            timeout: 8
        )
        XCTAssertFalse(result.timedOut, "Tailscale CLI must not hang in GUI mode under launchd env")
        XCTAssertTrue(result.succeeded, "Expected serve status exit 0, got status=\(result.status) out=\(result.text)")
        let parsed = try JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any]
        XCTAssertNotNil(parsed, "Expected valid JSON from tailscale serve status --json")
    }

    func testLaunchApplyKeepsVoiceListenerBoundAndStrictScopingWhenFunnelMatches() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-route-xctest-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let registry = WatchDeviceRegistry(file: folder.appendingPathComponent("watch-devices.json"))
        let key = P256.Signing.PrivateKey()
        _ = try registry.register(
            name: "Test Watch",
            publicKey: key.publicKey.x963Representation.base64EncodedString()
        )

        let server = RemoteControlServer(
            manager: SessionManager(),
            watchDevices: registry,
            encodingQueue: DispatchQueue(label: "cantrip.xctest.watch-route"),
            requestLog: { _ in }
        )
        server.advertisesLANService = false
        let mainPort = Int.random(in: 28_000...42_000)
        let voicePort = mainPort + 1
        let token = "watch-route-test-token-123456789012345"
        server.start(port: mainPort, token: token, servesLAN: false)
        defer {
            server.stopVoiceListener()
            server.stop()
        }

        var commands: [[String]] = []
        let route = WatchInternetRoute()
        route.server = server
        route.localPort = voicePort
        route.run = { args in
            commands.append(args)
            switch args.first {
            case "serve":
                return (true, #"{"AllowFunnel":{"mac.example.test:10000":true},"Web":{"mac.example.test:10000":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:\#(voicePort)"}}}}}"#)
            case "status":
                return (true, #"{"Self":{"DNSName":"mac.example.test."}}"#)
            default:
                return (false, "unexpected command \(args)")
            }
        }

        await route.apply(on: true, switched: false)
        XCTAssertEqual(route.url, "https://mac.example.test:10000")
        XCTAssertEqual(server.internetVoiceURL, "https://mac.example.test:10000")
        XCTAssertFalse(commands.contains { $0.first == "funnel" }, "Launch check must not invoke funnel when already configured")

        try await Task.sleep(for: .milliseconds(200))
        let http = URLSession(configuration: .ephemeral)
        defer { http.invalidateAndCancel() }

        // Unsigned request to voice endpoint returns 401 (proving the listener is bound and enforcing Watch auth).
        let (_, unsignedResp) = try await http.data(from: URL(string: "http://127.0.0.1:\(voicePort)/api/v1/voice/duplex/status")!)
        XCTAssertEqual((unsignedResp as? HTTPURLResponse)?.statusCode, 401)

        // Non-voice route returns 404 even with pairing token (least-privilege scoping preserved).
        var sessionsReq = URLRequest(url: URL(string: "http://127.0.0.1:\(voicePort)/api/v1/sessions")!)
        sessionsReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, sessionsResp) = try await http.data(for: sessionsReq)
        XCTAssertEqual((sessionsResp as? HTTPURLResponse)?.statusCode, 404)

        // Main listener's /api/v1/voice/config advertises the internet route URL.
        var cfgReq = URLRequest(url: URL(string: "http://127.0.0.1:\(mainPort)/api/v1/voice/config")!)
        cfgReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (cfgData, cfgResp) = try await http.data(for: cfgReq)
        XCTAssertEqual((cfgResp as? HTTPURLResponse)?.statusCode, 200)
        let cfgJSON = try JSONSerialization.jsonObject(with: cfgData) as? [String: Any]
        XCTAssertEqual(cfgJSON?["internet"] as? String, "https://mac.example.test:10000")

        // When Funnel fails, the listener stops cleanly and clears url/internetVoiceURL.
        route.run = { args in
            if args.first == "serve" { return (false, "timed out after 30 s") }
            if args.first == "funnel" { return (false, "timed out after 30 s") }
            return (false, "unexpected")
        }
        await route.apply(on: true, switched: false)
        XCTAssertNil(route.url)
        XCTAssertNil(server.internetVoiceURL)
        XCTAssertTrue(route.status?.contains("timed out after 30 s") == true)
    }

    /// Turning the route off ends the connections that came in on it, not only the listener: a
    /// kept-alive one was still answered by the voice API. One on the main port stays open.
    func testTurningTheRouteOffClosesItsOpenConnections() async throws {
        let server = RemoteControlServer(
            manager: SessionManager(),
            watchDevices: WatchDeviceRegistry(file: FileManager.default.temporaryDirectory
                .appendingPathComponent("watch-route-close-\(UUID())/watch-devices.json")),
            encodingQueue: DispatchQueue(label: "cantrip.xctest.watch-route-close"),
            requestLog: { _ in }
        )
        server.advertisesLANService = false
        let mainPort = Int.random(in: 28_000...42_000)
        server.start(port: mainPort, token: "watch-route-test-token-123456789012345", servesLAN: false)
        defer { server.stop() }
        try server.startVoiceListener(port: mainPort + 1)
        try await Task.sleep(for: .milliseconds(300))

        let kept = try KeptAliveClient(port: mainPort + 1), main = try KeptAliveClient(port: mainPort)
        defer { kept.end(); main.end() }
        let before = await Task.detached { (kept.ask("/health"), main.ask("/health")) }.value
        XCTAssertTrue(before.0?.hasPrefix("HTTP/1.1 404") == true, before.0 ?? "no answer")
        XCTAssertTrue(before.1?.hasPrefix("HTTP/1.1 200") == true, before.1 ?? "no answer")
        server.stopVoiceListener()
        try await Task.sleep(for: .milliseconds(300))
        let after = await Task.detached { (kept.ask("/health"), main.ask("/health")) }.value
        XCTAssertNil(after.0, "a connection from the internet route is still answered after the route is off")
        XCTAssertTrue(after.1?.hasPrefix("HTTP/1.1 200") == true, "the main port's connection stays")
    }
}

/// One TCP connection asked more than once, which URLSession doesn't promise.
private final class KeptAliveClient: @unchecked Sendable {
    private let descriptor: Int32

    init(port: Int) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
        var limit = timeval(tv_sec: 5, tv_usec: 0), on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// The start of the answer, or nil when the connection is closed.
    func ask(_ path: String) -> String? {
        let request = Array("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        guard send(descriptor, request, request.count, 0) == request.count else { return nil }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        return count > 0 ? String(decoding: buffer[..<count], as: UTF8.self) : nil
    }

    func end() { close(descriptor) }
}
