import CoreLocation
import Foundation
import XCTest
@testable import Hermes

private final class LocationRequestProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest, Data?) async throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4_096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            body = data
        }
        let captured = body
        Task { @MainActor in
            do {
                let handler = try XCTUnwrap(Self.handler)
                let (status, data) = try await handler(request, captured)
                let response = try XCTUnwrap(HTTPURLResponse(
                    url: try XCTUnwrap(request.url), statusCode: status,
                    httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
                ))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

@MainActor
final class CantripLocationSharingTests: XCTestCase {
    private let sessionID = "00000000-0000-0000-0000-000000000001"
    private let pacific = TimeZone(identifier: "America/Los_Angeles")!

    private func fix(age: TimeInterval = 120) -> CLLocation {
        CLLocation(coordinate: CLLocationCoordinate2D(latitude: 37.389_42, longitude: -122.081_87),
                   altitude: 0, horizontalAccuracy: 35, verticalAccuracy: -1,
                   timestamp: Date(timeIntervalSinceNow: -age))
    }

    func testCoarseFixIsRoundedBeforeItLeavesTheDevice() {
        let coarse = CantripClientLocation.make(fix(), label: "Mountain View, CA, United States", precise: false,
                                                device: "iPhone", timeZone: pacific)
        XCTAssertEqual(coarse.latitude, 37.39)
        XCTAssertEqual(coarse.longitude, -122.08)
        XCTAssertEqual(coarse.accuracy, 1_000, "a coarse fix never claims better than about 1 km")
        XCTAssertEqual(coarse.age, 120, accuracy: 1)
        XCTAssertEqual(coarse.timeZone, "America/Los_Angeles")
        XCTAssertFalse(coarse.precise)
        let precise = CantripClientLocation.make(fix(), label: nil, precise: true, device: "Mac", timeZone: pacific)
        XCTAssertEqual(precise.latitude, 37.389_42)
        XCTAssertEqual(precise.longitude, -122.081_87)
        XCTAssertEqual(precise.accuracy, 35)
        XCTAssertTrue(precise.precise)
    }

    func testMessageBodyCarriesTheLocationOnlyWhenShared() throws {
        let location = CantripClientLocation.make(fix(), label: "Mountain View, CA", precise: false,
                                                  device: "iPhone", timeZone: pacific)
        let shared = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            CantripMessageBody(text: "Weather?", mode: .auto, images: [], location: location)
        )) as? [String: Any]
        let sent = try XCTUnwrap(shared?["location"] as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["latitude", "longitude", "label", "accuracy", "precise", "timeZone", "age", "device"])
        XCTAssertEqual(sent["label"] as? String, "Mountain View, CA")
        let off = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
            CantripMessageBody(text: "Weather?", mode: .auto, images: [])
        )) as? [String: Any]
        XCTAssertNil(off?["location"], "no location key while sharing is off")
    }

    func testSendAttachesThisDevicesLocationToTheMessage() async throws {
        let original = CantripLocationSharing.provider
        let location = CantripClientLocation.make(fix(), label: "Mountain View, CA", precise: false,
                                                  device: "iPhone", timeZone: pacific)
        var shared: CantripClientLocation? = location
        CantripLocationSharing.provider = { shared }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocationRequestProtocol.self]
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration))
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "unit-location-token",
                                               tailscaleOnly: true)
        XCTAssertTrue(configured)
        addTeardownBlock { @MainActor in
            CantripLocationSharing.provider = original
            model.setAppActive(false)
            model.clearConfiguration()
            LocationRequestProtocol.handler = nil
        }
        let snapshot = Data("""
        {"session":{"id":"\(sessionID)","title":"Home","workdir":"/tmp","isStreaming":false,"canResume":false,
         "councilMode":false,"queuedCount":0,"supportsAutoDelivery":true,"supportsClientLocation":true,"messages":[]}}
        """.utf8)
        var bodies: [[String: Any]] = []
        LocationRequestProtocol.handler = { request, body in
            if request.httpMethod == "POST", let body,
               let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                bodies.append(object)
            }
            return (200, snapshot)
        }
        let first = await model.send("What's the weather today?", mode: .auto, sessionID: sessionID)
        XCTAssertTrue(first, model.errorMessage ?? "send failed")
        struct Envelope: Decodable { let session: CantripRemoteSession }
        XCTAssertEqual(try JSONDecoder().decode(Envelope.self, from: snapshot).session.supportsClientLocation, true)
        let sent = try XCTUnwrap(bodies.last?["location"] as? [String: Any])
        XCTAssertEqual(sent["label"] as? String, "Mountain View, CA")
        XCTAssertEqual(sent["latitude"] as? Double, 37.39)
        XCTAssertEqual(sent["device"] as? String, "iPhone")

        shared = nil
        let second = await model.send("And tomorrow?", mode: .auto, sessionID: sessionID)
        XCTAssertTrue(second)
        XCTAssertEqual(bodies.count, 2)
        XCTAssertNil(bodies.last?["location"], "sharing off sends no location; the Mac's stands in")
    }

    func testSettingsPageListsLocationAndDescribesEachState() {
        XCTAssertTrue(SettingsPage.available.contains(.location))
        XCTAssertEqual(SettingsPage.location, .privacy)
        XCTAssertEqual(SettingsPage.location.title, "Privacy & Safety")
        XCTAssertEqual(SettingsLocationPage.status(.found("Mountain View, CA")), "Mountain View, CA")
        XCTAssertEqual(SettingsLocationPage.status(.denied), "Location access is off for this app")
        XCTAssertEqual(SettingsLocationPage.status(.off), "Off")
        // The default, whatever an earlier run on this simulator saved.
        let key = CantripLocationSharing.enabledKey
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        XCTAssertFalse(UserDefaults.standard.bool(forKey: key), "off by default")
    }

    func testPrecisionGatingCacheAgeAndJSONPayload() {
        XCTAssertTrue(CantripLocationSharing.effectivePrecision(requested: true, hasFullAccuracy: true))
        XCTAssertFalse(CantripLocationSharing.effectivePrecision(requested: true, hasFullAccuracy: false))
        XCTAssertFalse(CantripLocationSharing.effectivePrecision(requested: false, hasFullAccuracy: true))

        XCTAssertEqual(CantripLocationSharing.cacheAgeLimit(precise: true), CantripLocationSharing.preciseMaximumAge)
        XCTAssertEqual(CantripLocationSharing.cacheAgeLimit(precise: false), CantripLocationSharing.maximumAge)
        XCTAssertLessThan(CantripLocationSharing.preciseMaximumAge, CantripLocationSharing.maximumAge)

        let precise = CantripClientLocation.make(fix(), label: "Mountain View, CA, United States", precise: true,
                                                 device: "iPhone", timeZone: pacific)
        let json = precise.jsonObject
        XCTAssertEqual(json["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(json["longitude"] as? Double, -122.081_87)
        XCTAssertEqual(json["precise"] as? Bool, true)
        XCTAssertEqual(json["accuracy"] as? Double, 35)
        XCTAssertEqual(json["device"] as? String, "iPhone")
        XCTAssertEqual(json["label"] as? String, "Mountain View, CA, United States")

        XCTAssertEqual(
            CantripLocationSharing.accuracySummary(for: precise, preciseRequested: true, hasFullAccuracy: true),
            "Precise (~35 m)"
        )
        XCTAssertEqual(
            CantripLocationSharing.accuracySummary(for: precise, preciseRequested: true, hasFullAccuracy: false),
            "Reduced by iOS Settings (~1 km)"
        )
        let coarse = CantripClientLocation.make(fix(), label: "Mountain View, CA, United States", precise: false,
                                                device: "iPhone", timeZone: pacific)
        XCTAssertEqual(
            CantripLocationSharing.accuracySummary(for: coarse, preciseRequested: false, hasFullAccuracy: true),
            "Approximate (~1 km)"
        )
    }

    func testLocationForMessageNeverBlocksOnStaleOrMissingFixAndRefreshesInBackground() async {
        let sharing = CantripLocationSharing()
        let enabledKey = CantripLocationSharing.enabledKey
        let preciseKey = CantripLocationSharing.preciseKey
        let savedEnabled = UserDefaults.standard.object(forKey: enabledKey)
        let savedPrecise = UserDefaults.standard.object(forKey: preciseKey)
        defer {
            UserDefaults.standard.set(savedEnabled, forKey: enabledKey)
            UserDefaults.standard.set(savedPrecise, forKey: preciseKey)
        }
        UserDefaults.standard.set(true, forKey: enabledKey)
        UserDefaults.standard.set(true, forKey: preciseKey)
        sharing.authorizationOverrideForTesting = true

        var clock = Date(timeIntervalSince1970: 10_000)
        sharing.nowProvider = { clock }
        var backgroundRefreshes = 0
        sharing.backgroundRefreshOverrideForTesting = { backgroundRefreshes += 1 }

        // 1. Fresh precise cached fix (< 60s): returned immediately, 0 background refresh.
        let freshFix = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 37.389_42, longitude: -122.081_87),
            altitude: 0, horizontalAccuracy: 20, verticalAccuracy: -1,
            timestamp: clock.addingTimeInterval(-30)
        )
        sharing.setCachedFixForTesting(location: freshFix, label: "Mountain View, CA", precise: true)
        let t0 = Date()
        let first = await sharing.locationForMessage()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.25)
        XCTAssertEqual(first?.label, "Mountain View, CA")
        XCTAssertEqual(first?.age, 30)
        XCTAssertEqual(backgroundRefreshes, 0)

        // 2. Stale-but-usable precise fix (120s old, < 15m Mac window): returned immediately + async refresh.
        clock = clock.addingTimeInterval(90)
        let second = await sharing.locationForMessage()
        XCTAssertEqual(second?.label, "Mountain View, CA")
        XCTAssertEqual(second?.age, 120)
        XCTAssertEqual(backgroundRefreshes, 1)

        // 3. Expired fix (> 15m): returns nil immediately without blocking + kicks off async refresh.
        clock = clock.addingTimeInterval(15 * 60)
        let t1 = Date()
        let third = await sharing.locationForMessage()
        XCTAssertLessThan(Date().timeIntervalSince(t1), 0.25)
        XCTAssertNil(third)
        XCTAssertEqual(backgroundRefreshes, 2)

        // 4. Missing fix: returns nil immediately without blocking + kicks off async refresh.
        sharing.setCachedFixForTesting(location: nil, label: nil, precise: true)
        let fourth = await sharing.locationForMessage()
        XCTAssertNil(fourth)
        XCTAssertEqual(backgroundRefreshes, 3)
    }

    func testPrivateLocalDirectSendNeverAttachesLocation() async throws {
        let original = CantripLocationSharing.provider
        let location = CantripClientLocation.make(fix(), label: "Mountain View, CA", precise: false,
                                                  device: "iPhone", timeZone: pacific)
        var providerCalls = 0
        CantripLocationSharing.provider = {
            providerCalls += 1
            return location
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocationRequestProtocol.self]
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration))
        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "unit-location-token",
                                               tailscaleOnly: true)
        XCTAssertTrue(configured)
        addTeardownBlock { @MainActor in
            CantripLocationSharing.provider = original
            model.setAppActive(false)
            model.clearConfiguration()
            LocationRequestProtocol.handler = nil
        }

        let privateID = CantripPrivateLocalIdentity.sessionID
        let snapshot = Data("""
        {"session":{"id":"\(privateID)","title":"Private Local","workdir":"/tmp","isStreaming":false,"canResume":false,
         "councilMode":false,"queuedCount":0,"isLocalPrivate":true,"supportsAutoDelivery":true,"supportsClientLocation":true,"messages":[]}}
        """.utf8)
        var postBodies: [[String: Any]] = []
        LocationRequestProtocol.handler = { request, body in
            if request.httpMethod == "POST", let body,
               let object = try JSONSerialization.jsonObject(with: body) as? [String: Any] {
                postBodies.append(object)
            }
            return (200, snapshot)
        }
        let ok = await model.send("Private medical note", mode: .auto, sessionID: privateID)
        XCTAssertTrue(ok, model.errorMessage ?? "send failed")
        XCTAssertEqual(providerCalls, 0, "Private Local direct sends must never query or attach device location")
        XCTAssertEqual(postBodies.count, 1)
        XCTAssertNil(postBodies.first?["location"])
    }
}
