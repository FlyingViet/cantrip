import Foundation
import XCTest
@testable import Cantrip

/// Typed messages from a paired phone, through the real session to what the model gets: with no phone
/// location, anything near the user is asked about and the Mac's city is not in the prompt at all.
final class NearMeTextXCTests: XCTestCase {
    private final class RecordingBackend: Backend {
        let kind: BackendKind = .copilot
        var prompts: [String] = []
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            prompts.append(request.prompt)
            onEvent(.textDelta("OK"))
            onEvent(.done)
        }
        func cancel() {}
        func reset() {}
    }

    private static let macCity = "Portland, OR (45.52, -122.68)"

    @MainActor
    private func prompts(_ messages: [(text: String, location: RemoteClientLocation?)]) async throws -> [String] {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.shareLocation, settings.shareCalendar, settings.fileRAGEnabled)
        let mac = RemoteClientContextNote.macLocation
        defer {
            (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.shareLocation, settings.shareCalendar, settings.fileRAGEnabled) = saved
            RemoteClientContextNote.macLocation = mac
        }
        (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.shareCalendar, settings.fileRAGEnabled) = (.copilot, false, false, false, false)
        settings.shareLocation = true // The Mac shares its own location, and still isn't where the user is.
        RemoteClientContextNote.macLocation = { Self.macCity }
        let backend = RecordingBackend()
        let chat = ChatSession(copilotBackend: backend)
        for message in messages {
            let count = backend.prompts.count
            chat.submitRemote(message.text, client: RemoteClientMessage(location: message.location), fromUser: true)
            let deadline = Date().addingTimeInterval(20)
            while backend.prompts.count == count || chat.isStreaming {
                guard Date() < deadline else { XCTFail("No turn for \(message.text)"); break }
                try await Task.sleep(nanoseconds: 10_000_000) // check:allow-timer: waits for the turn to end
            }
        }
        return backend.prompts
    }

    @MainActor
    func testNearMeByTextWithoutALocationAsksAndNeverUsesTheMacsCity() async throws {
        let asks = ["\(VoiceFood.service) near me", "What can I get delivered tonight?", "How much is a ride to the airport?", "Coffee near me?", "Good restaurants around here"]
        for prompt in try await prompts(asks.map { ($0, nil) }) {
            XCTAssertTrue(prompt.contains("isn't sharing its location"), prompt)
            XCTAssertTrue(prompt.contains("If I stated none, don't search; ask me for the city or address, or offer that I turn on Share location"), prompt)
            XCTAssertTrue(prompt.contains("never use the Mac's city"), prompt)
            XCTAssertFalse(prompt.contains("Portland"), "The Mac's city isn't there to be used: \(prompt)")
        }
    }

    @MainActor
    func testWeatherStillFallsBackToTheMacAndSaysSo() async throws {
        let sent = try await prompts([("What's the weather near me?", nil)])
        let prompt = try XCTUnwrap(sent.first)
        XCTAssertTrue(prompt.contains("Only for weather and local time, when I named no place, use the Mac's location, \(Self.macCity)"), prompt)
        XCTAssertTrue(prompt.contains("say in your reply that you used the Mac's location"), prompt)
    }

    /// Every message says a stated place wins, so a later near-me ask doesn't go back to the phone's.
    @MainActor
    func testAStatedPlaceIsToldToWinOverThePhonesLocation() async throws {
        let phone = RemoteClientLocation(label: "San Jose, CA, United States", latitude: 37.34, longitude: -121.89, accuracyMeters: 1_000,
                                         precise: false, timeZone: nil, device: "iPhone")
        let sent = try await prompts([("I'm in Toronto", phone), ("\(VoiceFood.service) near me", phone)])
        XCTAssertEqual(sent.count, 2)
        for prompt in sent {
            XCTAssertTrue(prompt.contains("which is in San Jose, CA, United States (37.34, -121.89)"), prompt)
            XCTAssertTrue(prompt.contains("A city or address I state in this conversation replaces every other location, a saved delivery address included"), prompt)
            XCTAssertTrue(prompt.contains("Pass the place as `address` to uber_eats_search (never in the search words)"), prompt)
            XCTAssertFalse(prompt.contains("Portland"), prompt)
        }
    }
}

/// The card under a typed food search says which address its restaurants are for.
final class UberEatsCardAddressXCTests: XCTestCase {
    func testTheCardNamesItsDeliveryAddressOrIsntShown() throws {
        let near = try XCTUnwrap(UberEatsCards.searchCard(from: VoiceFoodSample.search))
        XCTAssertEqual(near.blocks.first?.lines, ["Near San Jose, CA, US"])
        let exact = VoiceFoodSample.search.replacingOccurrences(of: #""address_approximate":true,"#, with: "")
        XCTAssertEqual(UberEatsCards.searchCard(from: exact)?.blocks.first?.lines, ["Delivering to 200 E Santa Clara St, San Jose, CA"])
        XCTAssertNil(UberEatsCards.searchCard(from: VoiceFoodSample.search.replacingOccurrences(of: #""ok":true"#, with: #""ok":false,"address_not_set":true"#)))
    }
}
