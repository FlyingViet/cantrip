import MapKit
import SwiftUI
import XCTest
@testable import Hermes

/// What Familiar's voice mode has on screen, and the timers that count on this device.
@MainActor
final class FamiliarVoiceDisplayTests: XCTestCase {
    /// A device clock and notification center the test drives.
    private final class Device {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var alerts: [String: TimeInterval] = [:]
        var allowed = true
        let defaults: UserDefaults
        private let suite = "familiar-voice-tests-\(UUID().uuidString)"

        init() { defaults = UserDefaults(suiteName: suite)! }
        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

        @MainActor func timers() -> FamiliarTimers {
            FamiliarTimers(defaults: defaults,
                           alerts: .init(schedule: { [weak self] in self?.alerts[$0.id] = $1 },
                                         cancel: { [weak self] ids in ids.forEach { self?.alerts[$0] = nil } },
                                         authorize: { [weak self] in self?.allowed ?? true }),
                           now: { [weak self] in self?.now ?? .now })
        }
    }

    private func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func recipe(_ id: String = "d1", step: Int = 0, complete: Bool = true) -> [String: Any] {
        ["type": "display.show", "display": [
            "id": id, "kind": "steps", "title": "Garlic butter pasta", "complete": complete, "step": step,
            "blocks": [["type": "list", "title": "Ingredients", "items": [["title": "Butter", "trailing": "3 tbsp"]]],
                       ["type": "steps", "items": [["title": "Boil", "seconds": 600, "timerName": "Pasta"], ["title": "Melt"], ["title": "Toss"]]]]]]
    }

    private func list(_ id: String) -> [String: Any] {
        ["type": "display.show", "display": ["id": id, "kind": "list", "title": id, "blocks": [["type": "text", "text": id]]]]
    }

    // MARK: Displays

    func testTheMacAndATapMoveTheStep() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        var sent: [[String: Any]] = []
        store.send = { sent.append($0) }
        store.handle(try json(recipe()))
        XCTAssertEqual(store.current?.steps.count, 3)
        XCTAssertEqual(store.current?.steps.first?.seconds, 600)
        XCTAssertEqual(store.current?.step, 0)
        store.handle(try json(["type": "display.state", "id": "d1", "step": 1]))
        XCTAssertEqual(store.current?.step, 1)
        XCTAssertTrue(sent.isEmpty, "The Mac already knows its own step")
        store.tapStep(2)
        XCTAssertEqual(store.current?.step, 2)
        XCTAssertEqual(sent.last?["type"] as? String, "display.step")
        XCTAssertEqual(sent.last?["step"] as? Int, 2)
        store.tapStep(7)
        store.handle(try json(["type": "display.state", "id": "d1", "step": 9]))
        XCTAssertEqual(store.current?.step, 2, "A step that isn't there changes nothing")
        XCTAssertEqual(sent.count, 1)
    }

    func testAnUpdateReplacesItsOwnDisplayAndATopicChangeKeepsTheLast() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        store.handle(try json(recipe(complete: false)))
        store.handle(try json(recipe()))
        XCTAssertTrue(store.recent.isEmpty, "The same display filling in isn't a new one")
        for id in ["a", "b", "c", "d", "e"] { store.handle(try json(list(id))) }
        XCTAssertEqual(store.current?.id, "e")
        XCTAssertEqual(store.recent.map(\.id), ["d", "c", "b", "a"])
        store.open("b")
        XCTAssertEqual(store.current?.id, "b")
        XCTAssertEqual(store.recent.map(\.id), ["e", "d", "c", "a"])
        store.handle(try json(["type": "display.clear"]))
        XCTAssertNil(store.current)
        XCTAssertEqual(store.recent.first?.id, "b")
    }

    /// A display or block from a newer Mac draws as the nearest general block, never raw data or nothing.
    func testAnUnknownKindAndBlockFallBackToGeneralBlocks() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        store.handle(try json(["type": "display.show", "display": [
            "id": "n", "kind": "hologram", "title": "Something new",
            "blocks": [["type": "orbit", "items": [["title": "One"]]],
                       ["type": "matrix", "rows": [["a", "b"]]],
                       ["type": "sparkle", "title": "Read this", "text": "It works"],
                       ["type": "steps"],
                       ["type": "stat", "plain": "Forty two"]]]]))
        let display = try XCTUnwrap(store.current)
        XCTAssertEqual(display.blocks.map(\.drawnType), ["list", "table", "plain", "plain", "plain"])
        XCTAssertEqual(display.blocks[2].plain, "Read this\nIt works")
        XCTAssertEqual(display.blocks[4].plain, "Forty two")
        XCTAssertFalse(display.isLoading)
        store.handle("not json")
        store.handle(try json(["type": "display.later", "id": "n"]))
        store.handle(try json(["type": "display.show", "display": ["title": "No id"]]))
        XCTAssertEqual(store.current, display)
    }

    /// Recommendations: grouped rows with web pages, and the map under them. An address that isn't a web page is only text.
    func testAnAnswersLinksAndMapDecode() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        store.handle(try json(["type": "display.show", "display": [
            "id": "answer-1", "kind": "answer", "title": "This weekend",
            "blocks": [["type": "list", "title": "Saturday", "items": [["title": "Market", "link": "https://example.com/a"], ["title": "Call", "link": "tel:123"]]]],
            "cards": [["id": "places-1", "type": "places", "blocks": [["type": "map", "latitude": 43.6, "longitude": -79.4,
                      "pins": [["id": "p", "title": "Market", "latitude": 43.6, "longitude": -79.4]]]]]]]]))
        let display = try XCTUnwrap(store.current)
        XCTAssertEqual(display.blocks[0].items.map(\.link), [URL(string: "https://example.com/a"), nil])
        XCTAssertEqual(display.cards.first?.blocks.first?.pins?.count, 1)
        XCTAssertEqual(display.symbol, "map")
    }

    /// A kind of answer no code here names (two options side by side) draws from the general blocks: pixels, not just data.
    func testATwoOptionComparisonDrawsFromGeneralBlocks() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        func picture(_ ferry: String) throws -> UIImage {
            store.handle(try json(["type": "display.show", "display": [
                "id": "c", "kind": "ferry-or-bridge", "title": "Ferry or bridge",
                "blocks": [["type": "table", "columns": ["", "Ferry", "Bridge"], "rows": [["Time", ferry, "20 min"], ["Cost", "$9.85", "$0"]]],
                           ["type": "facts", "title": "Good to know", "items": [["title": "Last boat", "trailing": "11:15 PM"]]]]]]))
            let display = try XCTUnwrap(store.current)
            XCTAssertEqual(display.blocks.map(\.drawnType), ["table", "facts"])
            let remote = CantripRemoteModel()
            let view = VStack(spacing: 16) {
                ForEach(Array(display.blocks.enumerated()), id: \.offset) { _, block in
                    FamiliarBlockView(block: block, step: nil, isCompact: false, remote: remote, timers: store.timers, tapStep: { _ in }, say: { _ in })
                }
            }.frame(width: 380).background(.white)
            return try XCTUnwrap(ImageRenderer(content: view).uiImage)
        }
        let first = try picture("35 min"), same = try picture("35 min"), other = try picture("50 min")
        XCTAssertGreaterThan(first.size.height, 180, "the table and the facts take room")
        XCTAssertEqual(first.pngData(), same.pngData())
        XCTAssertNotEqual(first.pngData(), other.pngData(), "a cell's value is what is drawn")
        let attachment = XCTAttachment(image: first)
        attachment.name = "comparison"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testTimesAndPricesStandOutInARow() {
        let text = FamiliarListRow.emphasized("Open from 10 AM. Entry is $16 after 4 PM; kids 9 and under are free, 5:30 PM, from about $32.")
        let strong = text.runs.filter { $0.inlinePresentationIntent == .stronglyEmphasized }.map { String(text[$0.range].characters) }
        XCTAssertEqual(strong, ["from 10 AM", "$16", "4 PM", "5:30 PM", "about $32"])
    }

    func testWeatherDecodesTheToolsNumbers() throws {
        let store = FamiliarVoiceDisplays(timers: Device().timers())
        store.handle(try json(["type": "display.show", "display": ["id": "w", "kind": "weather", "title": "Portland", "complete": false]]))
        XCTAssertEqual(store.current?.isLoading, true)
        store.handle(try json(["type": "display.show", "display": ["id": "w", "kind": "weather", "title": "Portland", "complete": true,
            "weather": ["place": "Portland", "status": "ok", "unit": "F",
                        "current": ["temperature": 47, "feelsLike": 43, "condition": "Light rain", "symbol": "cloud.rain", "precipitationChance": 80],
                        "hourly": [], "daily": []]]]))
        XCTAssertEqual(store.current?.weather?.current?.temperature, 47)
        XCTAssertEqual(store.current?.isLoading, false)
    }

    // MARK: Timers

    func testATimerStartsPausesTakesTimeAndFinishes() async throws {
        let device = Device()
        let timers = device.timers()
        var finished: [String] = []
        timers.onFinish = { finished.append($0.id) }
        timers.run(["op": "start", "id": "t1", "name": "Pasta", "seconds": 600])
        XCTAssertEqual(device.alerts["t1"], 600, "It rings even if the app is asleep")
        device.now += 60
        XCTAssertEqual(timers.timers[0].left(device.now), 540)

        timers.run(["op": "pause", "id": "t1"])
        XCTAssertNil(device.alerts["t1"], "A paused timer never rings")
        device.now += 3_000
        timers.settle()
        XCTAssertEqual(timers.timers[0].left(device.now), 540)

        timers.run(["op": "adjust", "id": "t1", "seconds": 120])
        XCTAssertEqual(timers.timers[0].left(device.now), 660)
        XCTAssertTrue(timers.timers[0].isPaused)
        timers.run(["op": "resume", "id": "t1"])
        XCTAssertEqual(device.alerts["t1"], 660)

        device.now += 659
        timers.settle()
        XCTAssertTrue(finished.isEmpty)
        device.now += 1
        timers.settle()
        XCTAssertEqual(finished, ["t1"])
        XCTAssertTrue(timers.timers[0].isDone)
        timers.settle()
        XCTAssertEqual(finished, ["t1"], "Said once")

        timers.run(["op": "restart", "id": "t1"])
        XCTAssertEqual(timers.timers[0].left(device.now), 600)
        timers.run(["op": "cancel", "id": "t1"])
        XCTAssertTrue(timers.timers.isEmpty)
        XCTAssertNil(device.alerts["t1"])
    }

    func testNamedTimersRunTogetherAndSurviveARelaunch() throws {
        let device = Device()
        let timers = device.timers()
        timers.start(id: "a", name: "Pasta", seconds: 600)
        timers.start(id: "b", name: "Garlic", seconds: 180)
        XCTAssertEqual(timers.summary, "2 running")
        timers.pause("b")
        XCTAssertEqual(timers.summary, "1 running, 1 paused")
        device.now += 100
        let reopened = device.timers()
        XCTAssertEqual(reopened.timers.map { $0.left(device.now) }, [500, 180])
        let sent = try XCTUnwrap(reopened.snapshot["timers"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["remaining"] as? Int }, [500, 180])
        XCTAssertEqual(sent.map { $0["paused"] as? Bool }, [false, true])
        device.now += 7_200
        XCTAssertEqual(device.timers().timers.map(\.id), ["b"], "One that ended long ago is gone; a paused one stays")
        reopened.cancelAll()
        XCTAssertTrue(device.timers().timers.isEmpty)
    }

    func testWithoutNotificationsTheScreenSaysSo() async throws {
        let device = Device()
        device.allowed = false
        let timers = device.timers()
        timers.start(id: "a", name: nil, seconds: 60)
        for _ in 0..<50 where !timers.alertsAreOff { await Task.yield() }
        XCTAssertTrue(timers.alertsAreOff)
    }

    func testTheChimeShipsInTheApp() {
        XCTAssertNotNil(Bundle.main.url(forResource: "FamiliarTimer", withExtension: "caf"))
    }

    /// The map frames its places at whatever size it ends up, also when its row first lays out narrower or shorter.
    func testAPlacesMapFramesItsPinsAfterItsSizeChanges() async throws {
        let places = [("Distillery", 43.6503, -79.3596), ("Bentway", 43.6379, -79.4060), ("Museum", 43.6677, -79.3948), ("Arena", 43.6435, -79.3791)]
        let pins = places.map { ["id": $0.0, "title": $0.0, "latitude": $0.1, "longitude": $0.2] as [String: Any] }
        let block = try JSONDecoder().decode(CantripCard.Block.self, from: JSONSerialization.data(withJSONObject: ["type": "map", "pins": pins]))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        func mapView(_ view: UIView) -> MKMapView? { (view as? MKMapView) ?? view.subviews.lazy.compactMap(mapView).first }
        let points = places.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.1, longitude: $0.2)) }
        var opened: [Double: Double] = [:]
        for sizes in [[370.0], [900], [60, 370], [200, 370], [900, 370], [370, 900]] {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: sizes[0], height: 300)
            window.rootViewController = UIHostingController(rootView: CantripCardMapView(block: block, legend: nil))
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            for size in sizes.dropFirst() {
                window.layoutIfNeeded()
                window.frame.size.width = size
            }
            try await Task.sleep(for: .seconds(2.5))
            let map = try XCTUnwrap(mapView(window), "no map at \(sizes)")
            let shown = map.visibleMapRect
            XCTAssertTrue(points.allSatisfy(shown.contains), "a place is off the map at \(sizes)")
            guard sizes.count > 1 else { opened[sizes[0]] = shown.width; continue }
            XCTAssertEqual(shown.width / (try XCTUnwrap(opened[sizes[1]])), 1, accuracy: 0.1, "zoomed differently than a map opened at that size: \(sizes)")
        }
    }
}
