import CryptoKit
import Foundation
import XCTest
@testable import Cantrip

@MainActor
final class HomeAssistantLocationForwarderXCTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testConfigAndEnvFileLoadingAndDevIDMapping() throws {
        let dir = try makeTempDir("ha-loc-cfg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingURL = dir.appendingPathComponent("missing.json")
        XCTAssertNil(HomeAssistantLocationForwarder.loadConfig(from: missingURL))

        // Env file parsing: comments, export prefix, single/double quotes.
        let envURL = dir.appendingPathComponent("ha.env")
        try """
        # Home Assistant test env
        export HA_URL="https://ha.example.internal:8123/"
        HA_TOKEN='test-ha-token-123'
        """.write(to: envURL, atomically: true, encoding: .utf8)

        let parsedEnv = HomeAssistantLocationForwarder.parseEnvFile(try String(contentsOf: envURL, encoding: .utf8))
        XCTAssertEqual(parsedEnv["HA_URL"], "https://ha.example.internal:8123/")
        XCTAssertEqual(parsedEnv["HA_TOKEN"], "test-ha-token-123")

        // Disabled config returns nil.
        let configURL = dir.appendingPathComponent("home-assistant.json")
        try Data("""
        {"enabled":false,"envFile":"\(envURL.path)","defaultDevID":"watch_primary"}
        """.utf8).write(to: configURL)
        XCTAssertNil(HomeAssistantLocationForwarder.loadConfig(from: configURL))

        // Enabled config using envFile + per-device mapping.
        let watchA = UUID().uuidString
        let watchB = UUID().uuidString
        try Data("""
        {
          "enabled": true,
          "envFile": "\(envURL.path)",
          "defaultDevID": "Default-Watch",
          "deviceIDs": { "\(watchA.uppercased())": "Ultra Watch 1" },
          "hostName": "My Apple Watch"
        }
        """.utf8).write(to: configURL)
        let resolved = try XCTUnwrap(HomeAssistantLocationForwarder.loadConfig(from: configURL))
        XCTAssertEqual(resolved.baseURL.absoluteString, "https://ha.example.internal:8123")
        XCTAssertEqual(resolved.token, "test-ha-token-123")
        XCTAssertEqual(resolved.defaultDevID, "default_watch")
        XCTAssertEqual(resolved.hostName, "My Apple Watch")
        XCTAssertEqual(
            HomeAssistantLocationForwarder.resolveDevID(watchDeviceID: watchA.lowercased(), config: resolved),
            "ultra_watch_1"
        )
        XCTAssertEqual(
            HomeAssistantLocationForwarder.resolveDevID(watchDeviceID: watchB, config: resolved),
            "default_watch"
        )

        // Direct JSON baseURL/token override envFile values.
        try Data("""
        {
          "enabled": true,
          "envFile": "\(envURL.path)",
          "baseURL": "http://homeassistant.example.local:8123/",
          "token": "override-token",
          "defaultDevID": "watch_override"
        }
        """.utf8).write(to: configURL)
        let overridden = try XCTUnwrap(HomeAssistantLocationForwarder.loadConfig(from: configURL))
        XCTAssertEqual(overridden.baseURL.absoluteString, "http://homeassistant.example.local:8123")
        XCTAssertEqual(overridden.token, "override-token")
    }

    func testPayloadFormattingAccuracyDefaultsBatteryAndOmittedLocationName() throws {
        let preciseWithAccuracyAndBattery = RemoteClientLocation(
            label: "Mountain View, CA",
            latitude: 37.38942,
            longitude: -122.08187,
            accuracyMeters: 11.6,
            precise: true,
            timeZone: TimeZone(identifier: "America/Los_Angeles"),
            device: "Apple Watch",
            battery: 82
        )
        let p1 = HomeAssistantLocationForwarder.buildPayload(
            location: preciseWithAccuracyAndBattery,
            devID: "apple_watch",
            hostName: "Apple Watch"
        )
        XCTAssertEqual(p1["dev_id"] as? String, "apple_watch")
        XCTAssertEqual(p1["host_name"] as? String, "Apple Watch")
        XCTAssertEqual(p1["gps"] as? [Double], [37.38942, -122.08187])
        XCTAssertEqual(p1["gps_accuracy"] as? Int, 12)
        XCTAssertEqual(p1["battery"] as? Int, 82)
        XCTAssertNil(p1["location_name"], "location_name must be omitted so HA resolves zones from gps")

        let preciseNoAccuracy = RemoteClientLocation(
            label: nil, latitude: 37.38942, longitude: -122.08187,
            accuracyMeters: nil, precise: true, timeZone: nil, device: "Apple Watch", battery: nil
        )
        let p2 = HomeAssistantLocationForwarder.buildPayload(location: preciseNoAccuracy, devID: "apple_watch", hostName: nil)
        XCTAssertEqual(p2["gps_accuracy"] as? Int, 15)
        XCTAssertNil(p2["battery"])
        XCTAssertNil(p2["host_name"])
        XCTAssertNil(p2["location_name"])

        let coarseNoAccuracy = RemoteClientLocation(
            label: nil, latitude: 37.39, longitude: -122.08,
            accuracyMeters: nil, precise: false, timeZone: nil, device: "Apple Watch", battery: nil
        )
        let p3 = HomeAssistantLocationForwarder.buildPayload(location: coarseNoAccuracy, devID: "apple_watch", hostName: nil)
        XCTAssertEqual(p3["gps_accuracy"] as? Int, 1_000)
        XCTAssertNil(p3["location_name"])
    }

    func testThrottlingPrecisionUpgradeMovementAndFailureRetry() async throws {
        let dir = try makeTempDir("ha-loc-throttle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("home-assistant.json")
        try Data("""
        {
          "enabled": true,
          "baseURL": "https://ha.example.internal:8123",
          "token": "secret-test-token",
          "defaultDevID": "apple_watch",
          "hostName": "Apple Watch"
        }
        """.utf8).write(to: configURL)

        final class MockTransport: @unchecked Sendable {
            let lock = NSLock()
            var requests: [URLRequest] = []
            var nextStatus = 200
            var failWithError = false

            func handle(_ req: URLRequest) async throws -> (Data, URLResponse) {
                let (status, shouldFail) = lock.withLock { () -> (Int, Bool) in
                    requests.append(req)
                    return (nextStatus, failWithError)
                }
                if shouldFail { throw URLError(.cannotConnectToHost) }
                let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data("[]".utf8), resp)
            }
        }

        let mock = MockTransport()
        var currentNow = Date(timeIntervalSince1970: 1_800_000_000)
        let forwarder = HomeAssistantLocationForwarder(
            configURL: { configURL },
            minimumInterval: 30,
            now: { currentNow },
            transport: { try await mock.handle($0) }
        )

        let coarse = RemoteClientLocation(
            label: nil, latitude: 37.39, longitude: -122.08,
            accuracyMeters: 1_000, precise: false, timeZone: nil, device: "Apple Watch", battery: 75
        )
        let precise = RemoteClientLocation(
            label: nil, latitude: 37.39001, longitude: -122.08001,
            accuracyMeters: 10, precise: true, timeZone: nil, device: "Apple Watch", battery: 75
        )
        let moved = RemoteClientLocation(
            label: nil, latitude: 37.39200, longitude: -122.08001,
            accuracyMeters: 10, precise: true, timeZone: nil, device: "Apple Watch", battery: 74
        )

        // 1. First fix sends.
        let ok1 = await forwarder.forward(coarse)
        XCTAssertTrue(ok1)
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 1)

        // 2. Identical fix 5s later is throttled.
        currentNow = currentNow.addingTimeInterval(5)
        let ok2 = await forwarder.forward(coarse)
        XCTAssertFalse(ok2)
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 1)

        // 3. Precision upgrade (coarse -> precise) bypasses throttle immediately.
        currentNow = currentNow.addingTimeInterval(2)
        let ok3 = await forwarder.forward(precise)
        XCTAssertTrue(ok3)
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 2)

        // 4. Significant movement (> 50 m) bypasses throttle.
        currentNow = currentNow.addingTimeInterval(2)
        let ok4 = await forwarder.forward(moved)
        XCTAssertTrue(ok4)
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 3)

        // 5. After minimumInterval, next fix sends; HTTP 500 returns false and releases slot so retry works.
        currentNow = currentNow.addingTimeInterval(35)
        mock.lock.withLock { mock.nextStatus = 500 }
        let ok5 = await forwarder.forward(moved)
        XCTAssertFalse(ok5)
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 4)

        mock.lock.withLock { mock.nextStatus = 200 }
        let ok6 = await forwarder.forward(moved)
        XCTAssertTrue(ok6, "Failed delivery must release throttle slot for retry")
        XCTAssertEqual(mock.lock.withLock { mock.requests.count }, 5)

        // 6. Transport error is isolated and returns false cleanly.
        currentNow = currentNow.addingTimeInterval(35)
        mock.lock.withLock { mock.failWithError = true }
        let ok7 = await forwarder.forward(moved)
        XCTAssertFalse(ok7)

        // Verify request URL, auth header, and body shape.
        let firstReq = try XCTUnwrap(mock.lock.withLock { mock.requests.first })
        XCTAssertEqual(firstReq.url?.absoluteString, "https://ha.example.internal:8123/api/services/device_tracker/see")
        XCTAssertEqual(firstReq.value(forHTTPHeaderField: "Authorization"), "Bearer secret-test-token")
        let bodyObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(firstReq.httpBody)) as? [String: Any])
        XCTAssertEqual(bodyObj["dev_id"] as? String, "apple_watch")
        XCTAssertEqual(bodyObj["battery"] as? Int, 75)
        XCTAssertNil(bodyObj["location_name"])
    }

    func testWatchLocationEndpointAndVoiceTurnAndDuplexForwardingWithFailureIsolation() async throws {
        let dir = try makeTempDir("ha-loc-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let registry = WatchDeviceRegistry(file: dir.appendingPathComponent("watch-devices.json"))
        let watchKey = P256.Signing.PrivateKey()
        let watchDevice = try registry.register(
            name: "Example Watch",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        ).device

        let configURL = dir.appendingPathComponent("home-assistant.json")
        try Data("""
        {
          "enabled": true,
          "baseURL": "https://ha.example.internal:8123",
          "token": "e2e-ha-token",
          "defaultDevID": "fallback_watch",
          "deviceIDs": { "\(watchDevice.id.uuidString)": "mapped_watch" },
          "hostName": "Example Apple Watch"
        }
        """.utf8).write(to: configURL)

        final class Collector: @unchecked Sendable {
            let lock = NSLock()
            var bodies: [[String: Any]] = []
            var shouldFail = false
            func handle(_ req: URLRequest) async throws -> (Data, URLResponse) {
                let fail = lock.withLock { () -> Bool in
                    if let data = req.httpBody,
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        bodies.append(obj)
                    }
                    return shouldFail
                }
                if fail { throw URLError(.timedOut) }
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (Data("[]".utf8), resp)
            }
            func count() -> Int { lock.withLock { bodies.count } }
            func snapshot() -> [[String: Any]] { lock.withLock { bodies } }
        }

        let collector = Collector()
        let forwarder = HomeAssistantLocationForwarder(
            configURL: { configURL },
            minimumInterval: 0,
            transport: { try await collector.handle($0) }
        )

        let manager = SessionManager()
        let home = ChatSession(id: ChatSession.cantripHomeID)
        manager.sessions = [home]
        let server = RemoteControlServer(manager: manager, watchDevices: registry)
        server.advertisesLANService = false
        server.haLocationForwarder = forwarder
        server.voiceTurns.home = { home }
        server.voiceTurns.submit = { session, text in session.messages.append(ChatMessage(role: .user, text: text)) }
        server.transcribe = { _, _ in "Where am I?" }

        let token = "ha-loc-e2e-token-1234567890"
        let mainPort = Int.random(in: 22_000...42_000)
        let voicePort = mainPort + 1
        server.start(port: mainPort, token: token, servesLAN: false)
        try server.startVoiceListener(port: voicePort)
        defer { server.stop(); server.stopVoiceListener() }
        try await Task.sleep(for: .milliseconds(150))

        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }

        func signedRequest(port: Int, method: String, target: String, contentType: String? = nil,
                           body: Data = Data(), extraHeaders: [String: String] = [:]) throws -> URLRequest {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(target)")!)
            req.httpMethod = method
            if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
            if method != "GET" { req.httpBody = body }
            let ts = String(Int(Date().timeIntervalSince1970))
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let msg = DeviceSignature.canonical(method: method, target: target, time: ts, nonce: nonce, body: body)
            let sig = try watchKey.signature(for: Data(msg.utf8)).derRepresentation.base64EncodedString()
            req.setValue(watchDevice.id.uuidString, forHTTPHeaderField: "X-Cantrip-Device")
            req.setValue(ts, forHTTPHeaderField: "X-Cantrip-Time")
            req.setValue(nonce, forHTTPHeaderField: "X-Cantrip-Nonce")
            req.setValue(sig, forHTTPHeaderField: "X-Cantrip-Signature")
            return req
        }

        // 1. Signed POST /api/v1/watch/location on :8799 Funnel voice-only listener succeeds & forwards.
        let pingBody = Data(#"{"location":{"latitude":37.38942,"longitude":-122.08187,"accuracy":14,"precise":true,"timeZone":"America/Los_Angeles","age":3,"device":"Apple Watch","battery":88}}"#.utf8)
        let (_, pingResp) = try await client.data(for: try signedRequest(
            port: voicePort, method: "POST", target: "/api/v1/watch/location",
            contentType: "application/json", body: pingBody
        ))
        XCTAssertEqual((pingResp as? HTTPURLResponse)?.statusCode, 202)

        // Unsigned request on :8799 Funnel is rejected with 401; GET returns 405; /api/v1/watch/devices stays 404.
        var unsignedReq = URLRequest(url: URL(string: "http://127.0.0.1:\(voicePort)/api/v1/watch/location")!)
        unsignedReq.httpMethod = "POST"
        unsignedReq.httpBody = pingBody
        let (_, unsignedResp) = try await client.data(for: unsignedReq)
        XCTAssertEqual((unsignedResp as? HTTPURLResponse)?.statusCode, 401)

        let (_, getResp) = try await client.data(for: try signedRequest(
            port: voicePort, method: "GET", target: "/api/v1/watch/location"
        ))
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 405)

        let (_, devicesResp) = try await client.data(for: try signedRequest(
            port: voicePort, method: "GET", target: "/api/v1/watch/devices"
        ))
        XCTAssertEqual((devicesResp as? HTTPURLResponse)?.statusCode, 404)

        // 2. Direct listener audio voice turn with X-Cantrip-Location still returns 202 even when HA fails!
        collector.lock.withLock { collector.shouldFail = true }
        let headerLoc = Data(#"{"latitude":37.77493,"longitude":-122.41942,"accuracy":9,"precise":true,"timeZone":"America/Los_Angeles","age":1,"device":"Apple Watch","battery":61}"#.utf8)
        let (_, voiceResp) = try await client.data(for: try signedRequest(
            port: mainPort, method: "POST", target: "/api/v1/voice/turns",
            contentType: "audio/mp4", body: Data("aac-bytes".utf8),
            extraHeaders: ["X-Cantrip-Location": headerLoc.base64EncodedString()]
        ))
        XCTAssertEqual((voiceResp as? HTTPURLResponse)?.statusCode, 202, "HA outage must never fail Watch voice turns")

        // Wait briefly for detached forwarding tasks.
        let deadline = Date().addingTimeInterval(3)
        while collector.count() < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }

        let forwarded = collector.snapshot()
        XCTAssertEqual(forwarded.count, 2)
        XCTAssertEqual(forwarded[0]["dev_id"] as? String, "mapped_watch")
        XCTAssertEqual(forwarded[0]["host_name"] as? String, "Example Apple Watch")
        XCTAssertEqual(forwarded[0]["gps"] as? [Double], [37.38942, -122.08187])
        XCTAssertEqual(forwarded[0]["gps_accuracy"] as? Int, 14)
        XCTAssertEqual(forwarded[0]["battery"] as? Int, 88)
        XCTAssertNil(forwarded[0]["location_name"])

        XCTAssertEqual(forwarded[1]["dev_id"] as? String, "mapped_watch")
        XCTAssertEqual(forwarded[1]["gps"] as? [Double], [37.77493, -122.41942])
        XCTAssertEqual(forwarded[1]["gps_accuracy"] as? Int, 9)
        XCTAssertEqual(forwarded[1]["battery"] as? Int, 61)
        XCTAssertNil(forwarded[1]["location_name"])
    }
}
