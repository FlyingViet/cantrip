import XCTest
@testable import Hermes

/// Familiar compiles Cantrip's reply voices but keeps the ones it has.
@MainActor
final class FamiliarReplyVoiceTests: XCTestCase {
    func testPhononIsNotOfferedInFamiliarEvenWhenSavedAsTheEngine() {
        let key = "hermes.voiceEngine"
        let saved = UserDefaults.standard.object(forKey: key)
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.set(PhononVoiceEngine.engineID, forKey: key)

        XCTAssertFalse(PhononVoiceEngine.isOffered)
        XCTAssertFalse(PhononVoiceEngine.shared.routeActive)
        PhononVoiceEngine.shared.downloadModel()
        XCTAssertEqual(PhononVoiceEngine.shared.model, .idle, "nothing downloads")
        let voice = VoiceController()
        voice.beginReply()
        XCTAssertFalse(voice.phononReply)
        voice.stopSpeaking()
    }
}
