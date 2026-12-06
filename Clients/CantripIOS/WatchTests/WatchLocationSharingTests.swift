import CoreLocation
import CryptoKit
import Foundation
import XCTest
@testable import CantripWatch

@MainActor
final class WatchLocationSharingTests: XCTestCase {
    private let pacific = TimeZone(identifier: "America/Los_Angeles")!

    private func sampleFix(age: TimeInterval = 45) -> CLLocation {
        CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.389_42, longitude: -122.081_87),
            altitude: 0,
            horizontalAccuracy: 12,
            verticalAccuracy: -1,
            timestamp: Date(timeIntervalSinceNow: -age)
        )
    }

    func testCoarseFixRoundsBeforeLeavingWatchAndPrecisePreservesCoordinates() throws {
        let coarse = CantripWatchLocation.make(
            sampleFix(),
            label: "Mountain View, CA, United States",
            precise: false,
            timeZone: pacific
        )
        XCTAssertEqual(coarse.latitude, 37.39)
        XCTAssertEqual(coarse.longitude, -122.08)
        XCTAssertEqual(coarse.accuracy, 1_000)
        XCTAssertFalse(coarse.precise)
        XCTAssertEqual(coarse.device, "Apple Watch")
        XCTAssertEqual(coarse.timeZone, "America/Los_Angeles")
        XCTAssertEqual(coarse.age, 45, accuracy: 2)

        let precise = CantripWatchLocation.make(
            sampleFix(),
            label: "Mountain View, CA, United States",
            precise: true,
            battery: 83,
            timeZone: pacific
        )
        XCTAssertEqual(precise.latitude, 37.389_42)
        XCTAssertEqual(precise.longitude, -122.081_87)
        XCTAssertEqual(precise.accuracy, 12)
        XCTAssertTrue(precise.precise)
        XCTAssertEqual(precise.device, "Apple Watch")
        XCTAssertEqual(precise.battery, 83)

        let invalidBattery = CantripWatchLocation.make(sampleFix(), label: nil, precise: false, battery: 150, timeZone: pacific)
        XCTAssertNil(invalidBattery.battery)

        let header = try XCTUnwrap(precise.encodedHeaderValue())
        let decodedData = try XCTUnwrap(Data(base64Encoded: header))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: decodedData) as? [String: Any])
        XCTAssertEqual(json["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(json["longitude"] as? Double, -122.081_87)
        XCTAssertEqual(json["precise"] as? Bool, true)
        XCTAssertEqual(json["device"] as? String, "Apple Watch")
        XCTAssertEqual(json["battery"] as? Int, 83)
    }

    func testPrivacyDefaultsAreOffAndStatusTextMatchesStates() {
        let suiteName = "cantrip.watch.location.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sharing = WatchLocationSharing(defaults: defaults)
        XCTAssertFalse(sharing.isEnabled, "Share location must be off by default")
        XCTAssertFalse(sharing.isPrecise, "Precise location must be off by default")
        XCTAssertEqual(WatchLocationSharing.statusText(.off), "Off")
        XCTAssertEqual(WatchLocationSharing.statusText(.found("Mountain View, CA")), "Mountain View, CA")
        XCTAssertEqual(WatchLocationSharing.statusText(.denied), "Location access is off in Watch Settings")
    }

    func testVoiceTurnAttachesLocationOverTailnetAndFunnelInternetRoutes() async throws {
        let tailnet = try XCTUnwrap(URL(string: "https://mac.example.ts.net"))
        let internet = try XCTUnwrap(URL(string: "https://mac.example.ts.net:10000"))
        let signer = SoftwareDeviceSigner(key: P256.Signing.PrivateKey())
        let config = CantripWatchConfiguration(deviceID: UUID().uuidString, tailnet: tailnet, internet: internet, serverName: "Mac")

        final class State: @unchecked Sendable {
            private let lock = NSLock()
            private var seenRequests: [URLRequest] = []
            private var failTailnet = false

            func recordAndShouldFailTailnet(_ request: URLRequest) -> Bool {
                lock.withLock {
                    seenRequests.append(request)
                    return failTailnet
                }
            }

            func setFailTailnet(_ value: Bool) {
                lock.withLock { failTailnet = value }
            }

            func voiceTurnPosts() -> [URLRequest] {
                lock.withLock {
                    seenRequests.filter { $0.httpMethod == "POST" && $0.url?.path == "/api/v1/voice/turns" }
                }
            }
        }
        let state = State()

        let client = CantripWatchClient(configuration: config, signer: signer) { @Sendable request in
            let shouldFailTailnet = state.recordAndShouldFailTailnet(request)

            if shouldFailTailnet, request.url?.host == "mac.example.ts.net", request.url?.port == nil {
                throw URLError(.cannotConnectToHost)
            }
            let url = request.url!
            if url.path == "/api/v1/voice/config" {
                let body = Data(#"{"home":{"available":true},"internet":"https://mac.example.ts.net:10000","supportsClientLocation":true}"#.utf8)
                return (body, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            let body = Data(#"{"turn":{"id":"turn-1","status":"done","transcript":"Uber","reply":"OK","spoken":"OK"}}"#.utf8)
            return (body, HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!)
        }

        let precise = CantripWatchLocation.make(sampleFix(), label: "Mountain View, CA", precise: true, timeZone: pacific)

        // 1. Tailnet audio upload carries X-Cantrip-Location header.
        _ = try await client.startTurn(audio: Data("clip".utf8), location: precise)
        // 2. Tailnet text turn carries location in JSON body; nil omits it.
        _ = try await client.startTurn(text: "Order an Uber", location: precise)
        _ = try await client.startTurn(text: "Hello", location: nil)
        // 3. Tailnet fails -> failover to :10000 Funnel still carries X-Cantrip-Location header.
        state.setFailTailnet(true)
        _ = try await client.startTurn(audio: Data("clip-lte".utf8), location: precise)

        let posts = state.voiceTurnPosts()

        XCTAssertGreaterThanOrEqual(posts.count, 4)

        // Check audio post on Tailnet.
        let tailnetAudio = posts[0]
        let headerVal = try XCTUnwrap(tailnetAudio.value(forHTTPHeaderField: CantripWatchClient.locationHeader))
        let headerObj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try XCTUnwrap(Data(base64Encoded: headerVal))) as? [String: Any]
        )
        XCTAssertEqual(headerObj["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(headerObj["device"] as? String, "Apple Watch")
        XCTAssertEqual(headerObj["precise"] as? Bool, true)

        // Check text post with location vs without location.
        let textWithLoc = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(posts[1].httpBody)) as? [String: Any])
        let locField = try XCTUnwrap(textWithLoc["location"] as? [String: Any])
        XCTAssertEqual(locField["label"] as? String, "Mountain View, CA")
        XCTAssertEqual(locField["device"] as? String, "Apple Watch")

        let textWithoutLoc = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(posts[2].httpBody)) as? [String: Any])
        XCTAssertNil(textWithoutLoc["location"])

        // Check Funnel :10000 audio post.
        let funnelAudio = try XCTUnwrap(posts.last)
        XCTAssertEqual(funnelAudio.url?.port, 10_000)
        XCTAssertNotNil(funnelAudio.value(forHTTPHeaderField: CantripWatchClient.locationHeader))
    }

    func testDuplexSessionStartAttachesLocationOnlyWhenEnabledAndSupportsUpdates() async throws {
        let tailnet = try XCTUnwrap(URL(string: "https://mac.example.ts.net"))
        let signer = SoftwareDeviceSigner(key: P256.Signing.PrivateKey())
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(deviceID: UUID().uuidString, tailnet: tailnet, internet: nil, serverName: "Mac"),
            signer: signer
        )
        let precise = CantripWatchLocation.make(sampleFix(), label: "Mountain View, CA", precise: true, timeZone: pacific)

        var capturedStarts: [String] = []
        var capturedControls: [String] = []

        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "Claude · haiku")
        }
        controller.requestsBuilder = {
            [(route: .tailnet, request: URLRequest(url: URL(string: "wss://mac.example.ts.net/api/v1/voice/duplex")!))]
        }
        controller.socketConnector = { _, startJSON in
            capturedStarts.append(startJSON)
            return nil
        }
        controller.controlMessageSink = { msg in
            capturedControls.append(msg)
        }
        controller.locationProvider = { precise }

        let ok1 = await controller.start(client: client) { _ in }
        XCTAssertTrue(ok1)
        let startObj1 = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(capturedStarts.last).utf8)) as? [String: Any]
        )
        let startLoc = try XCTUnwrap(startObj1["location"] as? [String: Any])
        XCTAssertEqual(startLoc["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(startLoc["longitude"] as? Double, -122.081_87)
        XCTAssertEqual(startLoc["precise"] as? Bool, true)
        XCTAssertEqual(startLoc["device"] as? String, "Apple Watch")

        // Mid-session location update emits client.location JSON event.
        controller.sendLocationUpdate(precise)
        let updateJSON = try XCTUnwrap(capturedControls.last(where: { $0.contains(#""client.location""#) }))
        let updateObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(updateJSON.utf8)) as? [String: Any])
        XCTAssertEqual(updateObj["type"] as? String, "client.location")
        XCTAssertEqual((updateObj["location"] as? [String: Any])?["device"] as? String, "Apple Watch")
        controller.stop()

        // When sharing is off (nil location), session.start must omit "location".
        controller.locationProvider = { nil }
        let ok2 = await controller.start(client: client) { _ in }
        XCTAssertTrue(ok2)
        let startObj2 = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(capturedStarts.last).utf8)) as? [String: Any]
        )
        XCTAssertNil(startObj2["location"])
        controller.stop()
    }

    func testWatchClientSendLocationUsesSignedEndpointOverTailnetAndFunnelAndIgnores404() async throws {
        let tailnet = try XCTUnwrap(URL(string: "https://mac.example.ts.net"))
        let internet = try XCTUnwrap(URL(string: "https://mac.example.ts.net:10000"))
        let signer = SoftwareDeviceSigner(key: P256.Signing.PrivateKey())
        let config = CantripWatchConfiguration(deviceID: UUID().uuidString, tailnet: tailnet, internet: internet, serverName: "Mac")

        final class Capture: @unchecked Sendable {
            private let lock = NSLock()
            var requests: [URLRequest] = []
            var failTailnet = false
            var return404 = false

            func record(_ req: URLRequest) -> (Bool, Bool) {
                lock.withLock {
                    requests.append(req)
                    return (failTailnet, return404)
                }
            }
            func set(failTailnet: Bool, return404: Bool) {
                lock.withLock {
                    self.failTailnet = failTailnet
                    self.return404 = return404
                }
            }
            func all() -> [URLRequest] { lock.withLock { requests } }
        }

        let capture = Capture()
        let client = CantripWatchClient(configuration: config, signer: signer) { @Sendable request in
            let (shouldFailTailnet, should404) = capture.record(request)
            if shouldFailTailnet, request.url?.port == nil {
                throw URLError(.cannotConnectToHost)
            }
            let status = should404 ? 404 : 202
            let body = Data(#"{"ok":true,"accepted":true}"#.utf8)
            return (body, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }

        let precise = CantripWatchLocation.make(sampleFix(), label: "Mountain View, CA", precise: true, battery: 79, timeZone: pacific)
        try await client.sendLocation(precise)

        capture.set(failTailnet: true, return404: false)
        try await client.sendLocation(precise)

        capture.set(failTailnet: true, return404: true)
        try await client.sendLocation(precise)

        let requests = capture.all()
        XCTAssertGreaterThanOrEqual(requests.count, 3)
        let first = requests[0]
        XCTAssertEqual(first.httpMethod, "POST")
        XCTAssertEqual(first.url?.path, "/api/v1/watch/location")
        XCTAssertNotNil(first.value(forHTTPHeaderField: CantripDeviceSignature.signatureHeader))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: try XCTUnwrap(first.httpBody)) as? [String: Any])
        let loc = try XCTUnwrap(body["location"] as? [String: Any])
        XCTAssertEqual(loc["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(loc["battery"] as? Int, 79)
        XCTAssertEqual(loc["device"] as? String, "Apple Watch")
        XCTAssertTrue(requests.contains { $0.url?.port == 10_000 && $0.url?.path == "/api/v1/watch/location" })
    }
}
