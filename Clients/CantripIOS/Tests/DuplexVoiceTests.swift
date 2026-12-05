import AVFoundation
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

    /// Regression test for iOS VoiceProcessingIO multi-channel capture silence bug:
    /// `AVAudioInputNode.setVoiceProcessingEnabled(true)` yields 3–9 discrete channels (voice on ch 0);
    /// feeding that directly to AVAudioConverter outputs all-zero silence, whereas DuplexPCMResampler
    /// preserves full signal amplitude across 1/2/5/9 channels and 16/24/44.1/48 kHz sample rates.
    func testPCMResamplerPreservesVoiceFromMultiChannelVoiceProcessingBuffers() throws {
        let resampler = DuplexPCMResampler(targetSampleRate: 24_000)

        for channels in [1, 2, 5, 9] {
            for sampleRate in [16_000.0, 24_000.0, 44_100.0, 48_000.0] {
                resampler.reset()
                let format: AVAudioFormat
                if channels <= 2 {
                    format = try XCTUnwrap(AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: sampleRate,
                        channels: AVAudioChannelCount(channels),
                        interleaved: false
                    ))
                } else {
                    let layout = try XCTUnwrap(AVAudioChannelLayout(
                        layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
                    ))
                    format = AVAudioFormat(
                        commonFormat: .pcmFormatFloat32,
                        sampleRate: sampleRate,
                        interleaved: false,
                        channelLayout: layout
                    )
                }

                let chunkFrames = AVAudioFrameCount(Int(sampleRate * 0.02))
                var combined = Data()
                var phase: Double = 0
                for _ in 0..<8 {
                    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames))
                    buffer.frameLength = chunkFrames
                    let chData = try XCTUnwrap(buffer.floatChannelData)
                    // Signal on channel 0 (AEC uplink); leave other channels silent (or faint noise).
                    for c in 1..<channels {
                        for i in 0..<Int(chunkFrames) { chData[c][i] = 0 }
                    }
                    for i in 0..<Int(chunkFrames) {
                        chData[0][i] = Float(sin(2.0 * .pi * 440.0 * phase / sampleRate)) * 0.5
                        phase += 1
                    }
                    let pcm16 = try XCTUnwrap(resampler.convertCaptureToPCM16(buffer))
                    combined.append(pcm16)
                }

                let rms = DuplexPCMHelper.rms(ofPCM16: combined)
                XCTAssertGreaterThan(
                    rms, 0.25,
                    "Expected full voice amplitude for \(channels)ch @ \(Int(sampleRate))Hz, got RMS \(rms)"
                )
            }
        }

        // Also verify incoming 16 kHz playback audio resamples cleanly to 24 kHz Float32.
        var tone16k = Data(count: 320 * 2) // 20 ms @ 16 kHz
        tone16k.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<320 {
                dst[i] = Int16(sin(2.0 * .pi * 440.0 * Double(i) / 16_000.0) * 16_000.0).littleEndian
            }
        }
        let playback = try XCTUnwrap(DuplexPCMResampler.playbackBuffer(
            fromPCM16: tone16k,
            sourceSampleRate: 16_000,
            targetSampleRate: 24_000
        ))
        XCTAssertEqual(playback.format.sampleRate, 24_000)
        XCTAssertEqual(playback.format.channelCount, 1)
        XCTAssertGreaterThan(playback.frameLength, 400)
    }

    /// Regression test for false barge-in loop: full-duplex workers (like Moshi) emit continuous
    /// silent PCM16 frames while listening. Receiving silent packets must NOT flip assistantState
    /// to `.speaking`, while loud audio from a worker that doesn't emit `assistant.state` still does.
    @MainActor
    func testIncomingSilentAudioFramesDoNotFlipToSpeakingOrBreakBargeIn() {
        let controller = DuplexVoiceController()
        controller.skipAudioEngineForTests = true
        controller.handleControlEvent(.sessionReady(sessionID: "s1", model: "moshika-mlx-q4", sampleRate: 24_000, epoch: 0))
        controller.handleControlEvent(.assistantState(state: "listening", epoch: 0))
        XCTAssertEqual(controller.assistantState, .listening)

        let silentPayload = Data(repeating: 0, count: DuplexVoiceAudioPacket.defaultPCM16FrameBytes)
        let silentPacket = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 1, payload: silentPayload).encode()
        controller.handleIncomingAudio(silentPacket)
        XCTAssertEqual(controller.assistantState, .listening, "Silent full-duplex frames must not force .speaking")

        // Authoritative worker speaking state + barge-in resets cleanly to listening.
        controller.handleControlEvent(.assistantState(state: "speaking", epoch: 0))
        XCTAssertEqual(controller.assistantState, .speaking)
        controller.triggerBargeIn()
        XCTAssertEqual(controller.assistantState, .listening)
        XCTAssertEqual(controller.bargeInCount, 1)

        // Even loud stale in-flight audio arriving right after barge-in stays suppressed until epoch ack.
        var loudPayload = Data(count: DuplexVoiceAudioPacket.defaultPCM16FrameBytes)
        loudPayload.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<(DuplexVoiceAudioPacket.defaultPCM16FrameBytes / 2) {
                dst[i] = Int16(sin(Double(i) * 0.2) * 20_000.0).littleEndian
            }
        }
        let loudPacket = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 2, payload: loudPayload).encode()
        controller.handleIncomingAudio(loudPacket)
        XCTAssertEqual(controller.assistantState, .listening)

        // Worker without assistant.state events still flips to .speaking on real speech audio (not silence).
        let statelessController = DuplexVoiceController()
        statelessController.skipAudioEngineForTests = true
        statelessController.handleControlEvent(.sessionReady(sessionID: "s2", model: "mock", sampleRate: 24_000, epoch: 0))
        statelessController.handleIncomingAudio(silentPacket)
        XCTAssertEqual(statelessController.assistantState, .listening)
        statelessController.handleIncomingAudio(loudPacket)
        XCTAssertEqual(statelessController.assistantState, .speaking)
    }
}
