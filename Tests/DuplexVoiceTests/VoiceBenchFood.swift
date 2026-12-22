import Foundation
import XCTest
@testable import Cantrip

/// `VoiceTurnBenchXCTests`' way to the real food tools: the registry's own server behind a relay started here,
/// since the running Cantrip's relay only serves its own process.
@objc(VoiceBenchFood)
final class VoiceBenchFood: NSObject {
    nonisolated(unsafe) private static var relay: MCPRelay?

    @objc static func install() {
        let path = "/tmp/voice-bench-\(UUID().uuidString.prefix(8)).sock"
        let relay = MCPRelay(environment: .init(server: { name in MCPRegistry.load()?.servers.first { $0.name == name } }), path: path)
        relay.start()
        self.relay = relay
        VoiceFoodTools.current = .relay(path: path)
    }
}

/// Opt-in: the food displays against the real tools, look-ups only (nothing is added or ordered).
///   CANTRIP_VOICE_FOOD_LIVE=1 swift test --filter VoiceFoodLiveXCTests
final class VoiceFoodLiveXCTests: XCTestCase {
    func testRealSearchAndMenuFillTheScreen() async throws {
        guard ProcessInfo.processInfo.environment["CANTRIP_VOICE_FOOD_LIVE"] == "1" else { throw XCTSkip("Opt-in: set CANTRIP_VOICE_FOOD_LIVE=1") }
        VoiceBenchFood.install()
        defer { VoiceFoodTools.current = .live }
        let food = VoiceFood()
        let search = try XCTUnwrap(food.handle("Find thai food in San Jose, California on uber eats", onScreen: nil)?.call)
        let started = Date()
        let found = food.apply(search, output: await VoiceFoodTools.current.run(search))
        print("food-live: search \(Int(Date().timeIntervalSince(started) * 1_000)) ms, \(found.display?.blocks.first?.items.count ?? 0) places; \(found.spoken ?? "")")
        XCTAssertGreaterThan(found.display?.blocks.first?.items.count ?? 0, 2)
        let menu = try XCTUnwrap(food.handle("the first one", onScreen: VoiceFood.searchID)?.call)
        let asked = Date()
        let shown = food.apply(menu, output: await VoiceFoodTools.current.run(menu))
        let items = shown.display?.blocks.flatMap(\.items) ?? []
        print("food-live: menu \(Int(Date().timeIntervalSince(asked) * 1_000)) ms, sections \(shown.display?.blocks.compactMap(\.title) ?? []), \(items.count) dishes, \(items.filter { $0.imageURL != nil }.count) photos; \(shown.spoken ?? "")")
        XCTAssertGreaterThan(items.count, 5)
        XCTAssertTrue(items.contains { $0.trailing?.hasPrefix("$") == true })
        let photo = try XCTUnwrap(items.compactMap(\.imageURL).first.flatMap(URL.init))
        let id = await VoiceFoodTools.current.image(photo)
        XCTAssertNotNil(id, "A dish's photo is cached for the app")
    }
}
