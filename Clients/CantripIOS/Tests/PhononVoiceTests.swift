import CryptoKit
import XCTest
@testable import Hermes

/// Phonon speaking replies: what is said, in which order, and who takes over when it can't.
@MainActor
final class PhononVoiceTests: XCTestCase {
    /// Plays nothing; a test says when each buffer was heard.
    final class FakeOutput: ReplyAudioOutput {
        var played: [Float] = []
        var waiting: [@MainActor () -> Void] = []
        var stops = 0
        func play(_ samples: [Float], done: @escaping @MainActor () -> Void) -> Bool {
            played += samples
            waiting.append(done)
            return true
        }
        func stop() { stops += 1; waiting = [] }
        func hearEverything() {
            let all = waiting
            waiting = []
            all.forEach { $0() }
        }
    }

    /// Four frames per text, whose sample is the text's number (1, 2, …). Fails at text `failAt`.
    final class Log: @unchecked Sendable {
        var texts: [String] = []
        var voices: [String] = []
        var ended = 0
    }
    private struct Broken: Error {}

    private func synth(_ log: Log, failAt: Int? = nil) -> PhononSynth {
        PhononSynth(prepare: { _ in }, speak: { _, voice, texts, onFrame in
            await MainActor.run { log.voices.append(voice) }
            var index = 0
            for await text in texts {
                if index == failAt { throw Broken() }
                await MainActor.run { log.texts.append(text) }
                for _ in 0..<4 { await onFrame([Float(index + 1)], index) }
                index += 1
            }
            await MainActor.run { log.ended += 1 }
        }, unload: {})
    }

    private var folder: URL!
    private var saved: [(String, Any?)] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("phonon-\(UUID().uuidString)")
        saved = ["hermes.voiceEngine", "hermes.phononVoice"].map { ($0, UserDefaults.standard.object(forKey: $0)) }
        UserDefaults.standard.set("phonon", forKey: "hermes.voiceEngine")
        UserDefaults.standard.removeObject(forKey: "hermes.phononVoice")
    }

    override func tearDown() async throws {
        for (key, value) in saved { UserDefaults.standard.set(value, forKey: key) }
        try? FileManager.default.removeItem(at: folder)
    }

    private func readyFiles() throws -> PhononModelFiles {
        let files = PhononModelFiles(directory: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.markComplete()
        return files
    }

    /// Lets the engine's tasks run until `condition` holds. The limit only ends a hung test.
    private func settle(_ what: String, _ condition: () -> Bool) async {
        let limit = ContinuousClock.now + .seconds(30)
        while !condition(), ContinuousClock.now < limit {
            try? await Task.sleep(for: .milliseconds(1))   // check:allow-timer: polls for state
        }
        XCTAssertTrue(condition(), what)
    }

    func testAReplyIsSpokenInOrderAndEndsOnlyWhenEverythingWasHeard() async throws {
        let log = Log(), output = FakeOutput()
        let engine = PhononVoiceEngine(synth: synth(log), output: output, files: try readyFiles(), isOffered: true)
        engine.beginReply()
        engine.enqueue("Done.")
        await settle("the first text plays before the reply has finished") { output.played.count == 4 }
        output.hearEverything()
        XCTAssertTrue(engine.speaking, "a pause while the reply is still being written isn't its end")
        engine.enqueue("I’m on it 🎉")
        engine.enqueue("---")
        engine.finishReply()
        await settle("the second text plays") { output.played.count == 8 && log.ended == 1 }
        await settle("synthesis ended") { !output.waiting.isEmpty }
        XCTAssertTrue(engine.speaking)
        output.hearEverything()
        await settle("the reply is over") { !engine.speaking }
        XCTAssertEqual(log.texts, ["Done.", "I'm on it"])
        XCTAssertEqual(output.played, [1, 1, 1, 1, 2, 2, 2, 2])
        XCTAssertEqual(log.voices, ["en_us_Juniper"], "one session, in the default voice")
        XCTAssertTrue(engine.takeUnspoken().isEmpty)
    }

    func testStoppingDropsTheRestAndTheNextReplyStartsClean() async throws {
        let log = Log(), output = FakeOutput()
        let engine = PhononVoiceEngine(synth: synth(log), output: output, files: try readyFiles(), isOffered: true)
        engine.beginReply()
        engine.enqueue("One.")
        await settle("speaking") { output.played.count == 4 }
        let late = output.waiting
        engine.stop()
        XCTAssertFalse(engine.speaking)
        UserDefaults.standard.set("en_us_Harper", forKey: "hermes.phononVoice")
        engine.beginReply()
        engine.enqueue("Two.")
        await settle("the next reply plays") { output.played.count == 8 }
        late.forEach { $0() }
        engine.finishReply()
        await settle("synthesis ended") { log.ended >= 1 }
        XCTAssertTrue(engine.speaking, "callbacks of the interrupted reply don't end this one")
        output.hearEverything()
        await settle("over") { !engine.speaking }
        XCTAssertEqual(log.voices, ["en_us_Juniper", "en_us_Harper"])
    }

    func testWhatPhononCannotSayGoesToTheSystemVoice() async throws {
        let log = Log(), output = FakeOutput()
        let engine = PhononVoiceEngine(synth: synth(log, failAt: 1), output: output, files: try readyFiles(), isOffered: true)
        XCTAssertTrue(engine.routeActive)
        engine.beginReply()
        engine.enqueue("One.")
        engine.enqueue("Two.")
        await settle("the failure is known") { engine.failure != nil }
        XCTAssertTrue(engine.speaking, "what was already made is heard first")
        engine.enqueue("Three.")
        output.hearEverything()
        await settle("handed over") { !engine.speaking }
        XCTAssertEqual(engine.takeUnspoken(), ["One.", "Two.", "Three."])
        XCTAssertTrue(engine.takeUnspoken().isEmpty, "handed over once")
        XCTAssertFalse(engine.routeActive, "the next reply uses the system voice")
    }

    func testTheVoiceControllerKeepsOneEngineForAWholeReplyAndTakesOverAfterAFailure() async throws {
        let output = FakeOutput()
        let engine = PhononVoiceEngine(synth: synth(Log(), failAt: 0), output: output, files: try readyFiles(), isOffered: true)
        let voice = VoiceController(authorizationClient: .live, phonon: engine)
        voice.beginReply()
        XCTAssertTrue(voice.phononReply)
        voice.enqueue("🎉")
        XCTAssertFalse(voice.isSpeaking, "nothing to say yet")
        voice.enqueue("Hello.")
        XCTAssertTrue(voice.isSpeaking)
        await settle("the system voice took over") { !voice.phononReply }
        XCTAssertTrue(voice.isSpeaking)
        XCTAssertTrue(voice.hasInitializedAudioResources)
        voice.stopSpeaking()

        let working = PhononVoiceEngine(synth: synth(Log()), output: output, files: try readyFiles(), isOffered: true)
        let other = VoiceController(authorizationClient: .live, phonon: working)
        UserDefaults.standard.set("system", forKey: "hermes.voiceEngine")
        other.beginReply()
        UserDefaults.standard.set("phonon", forKey: "hermes.voiceEngine")
        XCTAssertFalse(other.phononReply, "a reply that began with the system voice ends with it")
        other.stopSpeaking()
        other.speak("Hello.")
        await settle("played") { output.waiting.count == 4 }
        output.hearEverything()
        await settle("the controller hears the end") { !other.isSpeaking }
    }

    func testStoppingAndSpeakingAgainAtOnceDoesNotEndTheNewReply() async throws {
        let output = FakeOutput()
        let engine = PhononVoiceEngine(synth: synth(Log()), output: output, files: try readyFiles(), isOffered: true)
        let voice = VoiceController(authorizationClient: .live, phonon: engine)
        voice.speak("One.")
        await settle("the first reply plays") { output.waiting.count == 4 }
        voice.stopSpeaking()
        voice.speak("Two.")
        await settle("the second reply plays") { output.waiting.count == 4 }
        XCTAssertTrue(voice.isSpeaking, "the stop's own event arrives after the new reply began")
        output.hearEverything()
        await settle("over") { !voice.isSpeaking }
    }

    func testFamiliarNeverUsesPhonon() async throws {
        XCTAssertFalse(PhononVoiceEngine.isOffered(bundleID: CantripNotifications.familiarTopic))
        XCTAssertFalse(PhononVoiceEngine.isOffered(bundleID: CantripNotifications.familiarTopic + ".tests"))
        XCTAssertTrue(PhononVoiceEngine.isOffered(bundleID: CantripNotifications.cantripAgentTopic))
        let engine = PhononVoiceEngine(synth: synth(Log()), output: FakeOutput(), files: try readyFiles(), isOffered: false)
        XCTAssertFalse(engine.routeActive, "even with the model on disk and Phonon saved as the engine")
        engine.downloadModel()
        XCTAssertEqual(engine.model, .idle)
    }

    func testSystemAndQwenStayWhatTheyWere() async throws {
        let engine = PhononVoiceEngine(synth: synth(Log()), output: FakeOutput(), files: try readyFiles(), isOffered: true)
        for choice in ["system", "qwen", nil] {
            UserDefaults.standard.set(choice, forKey: "hermes.voiceEngine")
            XCTAssertFalse(engine.routeActive)
        }
        UserDefaults.standard.set("phonon", forKey: "hermes.voiceEngine")
        let empty = PhononVoiceEngine(synth: synth(Log()), output: FakeOutput(),
                                      files: PhononModelFiles(directory: folder.appendingPathComponent("none")), isOffered: true)
        XCTAssertFalse(empty.routeActive, "the system voice speaks until the model is downloaded")
    }

    // MARK: Download

    private func smallFiles(sending contents: Data, asked: @escaping @Sendable (URL) -> Void = { _ in }) -> PhononModelFiles {
        let good = Data("weights".utf8)
        let digest = SHA256.hash(data: good).map { String(format: "%02x", $0) }.joined()
        return PhononModelFiles(directory: folder, files: [.init("a/one.bin", Int64(good.count), digest)]) { url, _ in
            asked(url)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try contents.write(to: file)
            return file
        }
    }

    func testAnIntactDownloadIsReadyAndADamagedOneNeverIs() async throws {
        let damaged = PhononVoiceEngine(synth: synth(Log()), output: FakeOutput(),
                                        files: smallFiles(sending: Data("weightz".utf8)), isOffered: true)
        damaged.downloadModel()
        await settle("refused") { if case .failed = damaged.model { true } else { false } }
        XCTAssertFalse(damaged.routeActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a/one.bin").path))

        let intact = smallFiles(sending: Data("weights".utf8))
        let engine = PhononVoiceEngine(synth: synth(Log()), output: FakeOutput(), files: intact, isOffered: true)
        engine.downloadModel()
        await settle("ready") { engine.model == .ready }
        XCTAssertTrue(engine.routeActive)
        XCTAssertTrue(intact.isComplete)
        engine.deleteModel()
        XCTAssertFalse(engine.routeActive)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testAModelThatDoesNotLoadIsNotUsed() async throws {
        var broken = synth(Log())
        broken.prepare = { _ in throw Broken() }
        let files = smallFiles(sending: Data("weights".utf8))
        let engine = PhononVoiceEngine(synth: broken, output: FakeOutput(), files: files, isOffered: true)
        engine.downloadModel()
        await settle("failed") { if case .failed = engine.model { true } else { false } }
        XCTAssertFalse(files.isComplete)
        XCTAssertFalse(engine.routeActive)
    }

    func testTheDownloadIsPinnedAndHoldsEveryVoice() {
        XCTAssertTrue(PhononModelFiles.source.absoluteString.contains("/resolve/c2e998e269e4d4b51f74061faddb8450cd8f9a9a/"))
        for voice in PhononVoiceEngine.voices {
            XCTAssertTrue(PhononModelFiles.all.contains { $0.path == "voices/\(voice.id).safetensors" })
        }
        XCTAssertTrue(PhononModelFiles.all.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 })
        XCTAssertLessThan(PhononModelFiles.totalBytes, 150_000_000)
    }

    // MARK: The real model

    /// The shipped file list, loaded and spoken by the real model. Only where a copy of the files is
    /// given: `TEST_RUNNER_PHONON_PACK=/path/to/phonon-31m-en`.
    func testTheRealModelSpeaksFromTheShippedFiles() async throws {
        guard let path = ProcessInfo.processInfo.environment["PHONON_PACK"] else {
            throw XCTSkip("no model files given")
        }
        let pack = URL(fileURLWithPath: path)
        let files = PhononModelFiles(directory: folder) { url, _ in
            let relative = url.path.components(separatedBy: "phonon-31m-en/").last!
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: pack.appendingPathComponent(relative), to: copy)
            return copy
        }
        let output = FakeOutput()
        let engine = PhononVoiceEngine(output: output, files: files, isOffered: true)
        engine.downloadModel()
        while engine.model != .ready {
            if case .failed(let why) = engine.model { return XCTFail(why) }
            try await Task.sleep(for: .milliseconds(20))   // check:allow-timer: waits on the real model's load
        }
        for voice in PhononVoiceEngine.voices {
            UserDefaults.standard.set(voice.id, forKey: "hermes.phononVoice")
            output.played = []
            engine.beginReply()
            engine.enqueue("The build finished and all the tests passed.")
            engine.finishReply()
            while engine.speaking {
                output.hearEverything()
                try await Task.sleep(for: .milliseconds(20))   // check:allow-timer: waits on the real model's speech
            }
            XCTAssertNil(engine.failure)
            let seconds = Double(output.played.count) / 24_000
            XCTAssertTrue((1.5...6).contains(seconds), "\(voice.name): \(seconds) s")
            XCTAssertGreaterThan(output.played.map(abs).max() ?? 0, 0.05)
            print("PHONON-REAL \(voice.name) \(seconds) s")
        }
    }
}
