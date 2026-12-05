import XCTest
@testable import Hermes

final class DuplexVoiceTests: XCTestCase {
    func testBinaryAudioPacketRoundTrip() {
        let payload = Data((0..<DuplexVoiceAudioPacket.defaultPCM16FrameBytes).map { UInt8($0 & 0xFF) })
        let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 77, payload: payload)
        let encoded = packet.encode()
        XCTAssertEqual(encoded.count, DuplexVoiceAudioPacket.headerBytes + payload.count)
        let decoded = DuplexVoiceAudioPacket.decode(encoded)
        XCTAssertEqual(decoded, packet)

        let opus = DuplexVoiceAudioPacket(codec: .opus, sampleRate: 24_000, sequence: 99, payload: Data([1, 2, 3, 4]))
        XCTAssertEqual(DuplexVoiceAudioPacket.decode(opus.encode()), opus)
        XCTAssertNil(DuplexVoiceAudioPacket.decode(Data([1, 2, 3])))
    }

    func testControlEventParsingAndEncoding() {
        let start = DuplexVoiceControlEvent.sessionStartJSON(sessionID: "abc", codec: .pcm16, sampleRate: 24_000, frameMs: 20)
        XCTAssertTrue(start.contains(#""type":"session.start""#))
        XCTAssertTrue(start.contains(#""sampleRate":24000"#))

        let ready = DuplexVoiceControlEvent.parse(#"{"type":"session.ready","sessionId":"abc","model":"minicpm-o-4.5-mlx","sampleRate":24000,"epoch":1}"#)
        XCTAssertEqual(ready, .sessionReady(sessionID: "abc", model: "minicpm-o-4.5-mlx", sampleRate: 24_000, epoch: 1))

        let delReq = DuplexVoiceControlEvent.parse(#"{"type":"delegate.request","callId":"c1","prompt":"Check weather","ackSpoken":"Checking now"}"#)
        XCTAssertEqual(delReq, .delegateRequest(callID: "c1", prompt: "Check weather", ackSpoken: "Checking now"))

        let delRes = DuplexVoiceControlEvent.parse(#"{"type":"delegate.result","callId":"c1","ok":true,"spoken":"Sunny 72","summary":"Sunny 72F"}"#)
        XCTAssertEqual(delRes, .delegateResult(callID: "c1", ok: true, spoken: "Sunny 72", summary: "Sunny 72F", error: nil))
    }

    func testBargeInDetectorRequiresSustainedVoiceWhileSpeaking() {
        var detector = DuplexBargeInDetector(rmsThreshold: 0.05, requiredConsecutiveFrames: 3, cooldownFrames: 5)

        // Ignored when assistant is not speaking or mic is muted.
        XCTAssertFalse(detector.evaluate(rms: 0.2, assistantSpeaking: false, muted: false))
        XCTAssertFalse(detector.evaluate(rms: 0.2, assistantSpeaking: true, muted: true))

        // Needs 3 consecutive frames above threshold while assistant speaks.
        XCTAssertFalse(detector.evaluate(rms: 0.08, assistantSpeaking: true, muted: false))
        XCTAssertFalse(detector.evaluate(rms: 0.09, assistantSpeaking: true, muted: false))
        XCTAssertTrue(detector.evaluate(rms: 0.10, assistantSpeaking: true, muted: false))

        // Cooldown prevents double firing on subsequent frames.
        XCTAssertFalse(detector.evaluate(rms: 0.12, assistantSpeaking: true, muted: false))
    }

    @MainActor
    func testControllerFallsBackAutomaticallyWhenStudioOffline() async {
        let remote = CantripRemoteModel(liveStatus: .shared, savedCopy: .onDevice())
        let controller = DuplexVoiceController()
        controller.skipAudioEngineForTests = true
        controller.statusFetcher = { _ in
            CantripDuplexVoiceStatus(
                enabled: true,
                configured: true,
                reachable: false,
                fallbackToOnDevice: true,
                workerURL: "https://studio.example.ts.net:8766",
                reason: "Studio worker offline"
            )
        }
        var fellBack = false
        await controller.start(remote: remote) { fellBack = true }
        XCTAssertTrue(fellBack)
        XCTAssertTrue(controller.mode.isFallback)
    }

    @MainActor
    func testControllerTracksDelegationLifecycleAndErrorFallback() {
        let controller = DuplexVoiceController()
        controller.handleControlEvent(.sessionReady(sessionID: "s1", model: "moshi-mlx", sampleRate: 24_000, epoch: 0))
        XCTAssertEqual(controller.mode, .liveDuplex(model: "moshi-mlx"))

        controller.handleControlEvent(.delegateRequest(callID: "c1", prompt: "Check flight", ackSpoken: "Checking flight…"))
        XCTAssertEqual(controller.activeDelegation?.callID, "c1")

        controller.handleControlEvent(.delegateProgress(callID: "c1", status: "thinking", detail: "Reading Home tracker…"))
        XCTAssertEqual(controller.activeDelegation?.status, "thinking")

        controller.handleControlEvent(.delegateResult(callID: "c1", ok: true, spoken: "On time", summary: "Flight on time", error: nil))
        XCTAssertNil(controller.activeDelegation)
        XCTAssertEqual(controller.lastDelegationSummary, "Flight on time")

        controller.handleControlEvent(.sessionError(code: "worker_offline", message: "Worker stopped", recoverable: false, fallbackToOnDevice: true))
        XCTAssertEqual(controller.mode, .fallbackOnDevice(reason: "Worker stopped"))
    }
}
