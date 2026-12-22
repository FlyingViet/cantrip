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

    func testSinkAudioBufferListExtractionAndStrategyFallbackOrder() throws {
        // 1. Capture strategy escalation chain includes spokenAudio CarPlay fallback and ends cleanly with nil.
        XCTAssertEqual(DuplexAudioEngine.CaptureStrategy.sinkVoiceProcessing.nextFallback, .tapVoiceProcessing)
        XCTAssertEqual(DuplexAudioEngine.CaptureStrategy.tapVoiceProcessing.nextFallback, .tapVoiceChat)
        XCTAssertEqual(DuplexAudioEngine.CaptureStrategy.tapVoiceChat.nextFallback, .tapSpokenAudio)
        XCTAssertNil(DuplexAudioEngine.CaptureStrategy.tapSpokenAudio.nextFallback)

        // 1b. Silence watchdog detects all-zero startup silence and mid-call digital-silence stalls without
        // false positives on normal microphone noise floor or intentional mute.
        var watchdog = DuplexCaptureSilenceWatchdog(midCallZeroFrameLimit: 5)
        XCTAssertTrue(watchdog.isStalledAtStartup(muted: false))
        for _ in 0..<20 {
            XCTAssertFalse(watchdog.record(rms: 0.0, muted: false))
        }
        XCTAssertTrue(watchdog.isStalledAtStartup(muted: false), "20 frames of exact 0.0 must be flagged stalled")
        XCTAssertFalse(watchdog.isStalledAtStartup(muted: true), "Muted mic must not trigger stall")

        // Real hardware noise floor clears startup stall; abrupt drop to 5 exact-zero frames triggers mid-call recovery.
        XCTAssertFalse(watchdog.record(rms: 0.0005, muted: false))
        XCTAssertFalse(watchdog.isStalledAtStartup(muted: false))
        for _ in 0..<4 {
            XCTAssertFalse(watchdog.record(rms: 0.0, muted: false))
        }
        XCTAssertTrue(watchdog.record(rms: 0.0, muted: false), "Mid-call drop to exact 0.0 must trigger recovery")

        // 2. Planar 5-channel VoiceProcessingIO AudioBufferList (voice on ch 0) extracts full signal.
        let sampleRate = 48_000.0
        let frameCount: AVAudioFrameCount = 960
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 5))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        pcm.frameLength = frameCount
        let chData = try XCTUnwrap(pcm.floatChannelData)
        for c in 1..<5 {
            for i in 0..<Int(frameCount) { chData[c][i] = 0 }
        }
        for i in 0..<Int(frameCount) {
            chData[0][i] = Float(sin(2.0 * .pi * 440.0 * Double(i) / sampleRate)) * 0.5
        }

        let mono = try XCTUnwrap(DuplexPCMResampler.extractMonoFloat32(
            from: pcm.audioBufferList,
            frameCount: frameCount,
            format: format
        ))
        XCTAssertEqual(mono.format.channelCount, 1)
        XCTAssertEqual(mono.frameLength, frameCount)
        let resampler = DuplexPCMResampler(targetSampleRate: 24_000)
        let out = try XCTUnwrap(resampler.convertMonoFloat32ToPCM16(mono))
        XCTAssertGreaterThan(DuplexPCMHelper.rms(ofPCM16: out), 0.25)

        // 3. Interleaved stereo Int16 AudioBufferList extracts full signal too.
        let stereoInt16 = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 2, interleaved: true))
        let iBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoInt16, frameCapacity: 480))
        iBuf.frameLength = 480
        let abl = UnsafeMutableAudioBufferListPointer(iBuf.mutableAudioBufferList)
        let raw = try XCTUnwrap(abl[0].mData?.assumingMemoryBound(to: Int16.self))
        for i in 0..<480 {
            let v = Int16(sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 16_000.0)
            raw[i * 2] = v
            raw[i * 2 + 1] = v
        }
        let monoInt16 = try XCTUnwrap(DuplexPCMResampler.extractMonoFloat32(
            from: iBuf.audioBufferList,
            frameCount: 480,
            format: stereoInt16
        ))
        let outInt16 = try XCTUnwrap(resampler.convertMonoFloat32ToPCM16(monoInt16))
        XCTAssertGreaterThan(DuplexPCMHelper.rms(ofPCM16: outInt16), 0.25)

        // 4. Telemetry JSON encodes type/event/strategy/detail.
        let telemetry = DuplexVoiceControlEvent.audioTelemetryJSON(event: "started", strategy: "sink+vpio", detail: "aec=true")
        XCTAssertTrue(telemetry.contains(#""type":"audio.telemetry""#))
        XCTAssertTrue(telemetry.contains(#""strategy":"sink+vpio""#))
    }

    func testDuplexStatusDecodesCantripBrainModelOptionsAndLegacyPayloads() throws {
        let modernJSON = Data("""
        {
          "enabled": true,
          "configured": true,
          "reachable": true,
          "fallbackToOnDevice": false,
          "workerURL": "https://studio.example.ts.net:8766",
          "model": "Claude Code · haiku · low",
          "protocolVersion": 1,
          "activeSessions": 0,
          "brainModel": "claude:fast",
          "brainEffort": "low",
          "resolvedBrain": "Claude Code · haiku · low",
          "brainChoices": [
            {"id": "", "label": "Fast tier (Cantrip default)", "detail": "Claude Code · haiku · low"},
            {"id": "claude:fast", "label": "Claude Code · Fast", "detail": "haiku · low"},
            {"id": "antigravity:fast", "label": "Antigravity · Fast", "detail": "Gemini 3.8 Flash (Medium)"}
          ]
        }
        """.utf8)
        let modern = try JSONDecoder().decode(CantripDuplexVoiceStatus.self, from: modernJSON)
        XCTAssertEqual(modern.brainModel, "claude:fast")
        XCTAssertEqual(modern.brainEffort, "low")
        XCTAssertEqual(modern.resolvedBrain, "Claude Code · haiku · low")
        XCTAssertEqual(modern.brainChoices?.count, 3)

        // Older Mac host payload without brainModel/brainChoices still decodes cleanly.
        let legacyJSON = Data("""
        {
          "enabled": true,
          "configured": true,
          "reachable": true,
          "fallbackToOnDevice": false,
          "protocolVersion": 1,
          "activeSessions": 0
        }
        """.utf8)
        let legacy = try JSONDecoder().decode(CantripDuplexVoiceStatus.self, from: legacyJSON)
        XCTAssertNil(legacy.brainModel)
        XCTAssertNil(legacy.brainChoices)
    }

    func testDuplexAudioEngineResetsMutedStateOnStopAndStartAndReportsMutedInAudioHealth() throws {
        let engine = DuplexAudioEngine()
        var captureCallback: ((AVAudioPCMBuffer) -> Void)?
        engine.testGraphStarter = { _, onCapturedMono in
            captureCallback = onCapturedMono
        }

        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 24_000,
            channels: 1,
            interleaved: false
        ))
        let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        tone.frameLength = 480
        let samples = try XCTUnwrap(tone.floatChannelData?[0])
        for i in 0..<480 {
            samples[i] = Float(sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0)) * 0.4
        }

        let lock = NSLock()
        var capturedFrames = 0
        var maxCapturedRMS: Float = 0
        var healthDetails: [String] = []
        var activeExpectation: XCTestExpectation?

        engine.onCapturedFrame = { _, rms in
            lock.lock()
            capturedFrames += 1
            if rms > maxCapturedRMS { maxCapturedRMS = rms }
            lock.unlock()
        }
        engine.onTelemetry = { event, _, detail in
            guard event == "audio_health" else { return }
            lock.lock()
            healthDetails.append(detail)
            let exp = activeExpectation
            activeExpectation = nil
            lock.unlock()
            exp?.fulfill()
        }

        // Session 1: mute during session -> frames dropped and audio_health reports muted=true.
        try engine.start()
        XCTAssertFalse(engine.isMuted)
        engine.isMuted = true
        let mutedHealth = expectation(description: "iOS session 1 muted audio_health")
        lock.lock(); activeExpectation = mutedHealth; lock.unlock()
        let emit1 = try XCTUnwrap(captureCallback)
        for _ in 0..<155 {
            emit1(tone)
        }
        wait(for: [mutedHealth], timeout: 3.0)

        lock.lock()
        let session1Frames = capturedFrames
        let session1Health = healthDetails.last ?? ""
        lock.unlock()
        XCTAssertEqual(session1Frames, 0)
        XCTAssertTrue(session1Health.contains("muted=true"), "audio_health should report muted=true: \(session1Health)")
        XCTAssertTrue(session1Health.contains("nonZero=0"))

        engine.stop()
        XCTAssertFalse(engine.isMuted, "stop() must reset audioEngine.isMuted")

        // Even if muted before start(), start() must clear mute and deliver non-zero frames.
        engine.isMuted = true
        try engine.start()
        defer { engine.stop() }
        XCTAssertFalse(engine.isMuted, "start() must reset stale audioEngine.isMuted")

        let unmutedHealth = expectation(description: "iOS session 2 unmuted audio_health")
        lock.lock(); activeExpectation = unmutedHealth; lock.unlock()
        let emit2 = try XCTUnwrap(captureCallback)
        for _ in 0..<155 {
            emit2(tone)
        }
        wait(for: [unmutedHealth], timeout: 3.0)

        lock.lock()
        let session2Frames = capturedFrames
        let session2MaxRMS = maxCapturedRMS
        let session2Health = healthDetails.last ?? ""
        lock.unlock()
        XCTAssertGreaterThanOrEqual(session2Frames, 150)
        XCTAssertGreaterThan(session2MaxRMS, 0.1)
        XCTAssertTrue(session2Health.contains("muted=false"), "audio_health should report muted=false: \(session2Health)")
        XCTAssertTrue(session2Health.contains("nonZero=150"))
        XCTAssertFalse(session2Health.contains("maxRMS=0.0000"))
    }

    @MainActor
    func testDuplexVoiceControllerResetsAudioEngineMuteOnStopAndStart() async {
        let engine = DuplexAudioEngine()
        let controller = DuplexVoiceController(audioEngine: engine)
        controller.skipAudioEngineForTests = true

        controller.handleControlEvent(.sessionReady(sessionID: "s1", model: "cantrip-voice", sampleRate: 24_000, epoch: 0))
        controller.toggleMute()
        XCTAssertTrue(controller.isMuted)
        XCTAssertTrue(engine.isMuted)

        controller.stop()
        XCTAssertFalse(controller.isMuted)
        XCTAssertFalse(engine.isMuted, "controller.stop() must clear audioEngine.isMuted")

        // Stale mute set before a new start() must also be cleared.
        engine.isMuted = true
        let remote = CantripRemoteModel(liveStatus: .shared, savedCopy: .onDevice())
        controller.statusFetcher = { _ in .offline }
        await controller.start(remote: remote) {}
        XCTAssertFalse(controller.isMuted)
        XCTAssertFalse(engine.isMuted, "controller.start() must clear stale audioEngine.isMuted")
    }

    @MainActor
    func testDuplexControllerAttachesPreciseLocationOnSessionStartAndLateClientLocation() async throws {
        let remote = CantripRemoteModel(liveStatus: .shared, savedCopy: .onDevice())
        let pacific = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let sampleLocation = CantripClientLocation(
            latitude: 37.389_42,
            longitude: -122.081_87,
            label: "Mountain View, CA, United States",
            accuracy: 12,
            precise: true,
            timeZone: pacific.identifier,
            age: 4,
            device: "iPhone"
        )
        let healthyStatus = CantripDuplexVoiceStatus(
            enabled: true,
            configured: true,
            reachable: true,
            fallbackToOnDevice: false,
            workerURL: "https://studio.example:8766",
            model: "Claude Code · haiku"
        )

        // 1. Immediate fix is attached directly to session.start.
        let fastController = DuplexVoiceController()
        fastController.skipAudioEngineForTests = true
        fastController.statusFetcher = { _ in healthyStatus }
        fastController.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://cantrip.example/api/v1/voice/duplex")!) }
        fastController.locationProvider = { sampleLocation }
        var capturedStartJSON: String?
        fastController.socketConnector = { _, startJSON in
            capturedStartJSON = startJSON
            return nil
        }

        await fastController.start(remote: remote, systemHint: "Familiar personal voice assistant") {}
        XCTAssertTrue(fastController.mode.isLiveDuplex)
        let startObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(capturedStartJSON).utf8)) as? [String: Any]
        )
        XCTAssertEqual(startObj["type"] as? String, "session.start")
        let locObj = try XCTUnwrap(startObj["location"] as? [String: Any])
        XCTAssertEqual(locObj["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(locObj["longitude"] as? Double, -122.081_87)
        XCTAssertEqual(locObj["precise"] as? Bool, true)
        XCTAssertEqual(locObj["accuracy"] as? Double, 12)
        XCTAssertEqual(locObj["device"] as? String, "iPhone")
        fastController.stop()

        // 2. Slow GPS fix does not block session.start and is sent via client.location once ready.
        let slowController = DuplexVoiceController()
        slowController.skipAudioEngineForTests = true
        slowController.initialLocationWaitBudget = .milliseconds(30)
        slowController.statusFetcher = { _ in healthyStatus }
        slowController.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://cantrip.example/api/v1/voice/duplex")!) }
        slowController.locationProvider = {
            try? await Task.sleep(for: .milliseconds(120))
            return sampleLocation
        }
        var slowStartJSON: String?
        var followUpFrames: [String] = []
        slowController.socketConnector = { _, startJSON in
            slowStartJSON = startJSON
            return nil
        }
        slowController.controlTextSender = { json in
            followUpFrames.append(json)
        }

        await slowController.start(remote: remote, systemHint: "Familiar personal voice assistant") {}
        XCTAssertTrue(slowController.mode.isLiveDuplex)
        let slowStartObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(slowStartJSON).utf8)) as? [String: Any]
        )
        XCTAssertNil(slowStartObj["location"], "session.start should not stall waiting on cold GPS")

        try? await Task.sleep(for: .milliseconds(250))
        let locationFrame = try XCTUnwrap(followUpFrames.first { $0.contains(#""type":"client.location""#) })
        let updateObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(locationFrame.utf8)) as? [String: Any]
        )
        let updatedLoc = try XCTUnwrap(updateObj["location"] as? [String: Any])
        XCTAssertEqual(updatedLoc["precise"] as? Bool, true)
        XCTAssertEqual(updatedLoc["latitude"] as? Double, 37.389_42)
        slowController.stop()

        // 3. Sharing off omits location from session.start.
        let offController = DuplexVoiceController()
        offController.skipAudioEngineForTests = true
        offController.statusFetcher = { _ in healthyStatus }
        offController.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://cantrip.example/api/v1/voice/duplex")!) }
        offController.locationProvider = { nil }
        var offStartJSON: String?
        offController.socketConnector = { _, startJSON in
            offStartJSON = startJSON
            return nil
        }
        await offController.start(remote: remote, systemHint: "Familiar personal voice assistant") {}
        let offStartObj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(offStartJSON).utf8)) as? [String: Any]
        )
        XCTAssertNil(offStartObj["location"])
        offController.stop()
    }

    func testInterruptionEndedWithoutShouldResumeRecoversAndDeduplicatesBegan() throws {
        let engine = DuplexAudioEngine()
        engine.interruptionProbeDelaysForTests = [5.0] // keep auto-probe out of the way of explicit .ended test

        let lock = NSLock()
        var startCount = 0
        var captureCallback: ((AVAudioPCMBuffer) -> Void)?
        var telemetry: [(String, String, String)] = []
        var interruptionStates: [Bool] = []
        var recoveredExp: XCTestExpectation?

        engine.testGraphStarter = { _, onCapturedMono in
            lock.lock()
            startCount += 1
            captureCallback = onCapturedMono
            lock.unlock()
        }
        engine.onTelemetry = { event, strategy, detail in
            lock.lock()
            telemetry.append((event, strategy, detail))
            let exp = (event == "recovered") ? recoveredExp : nil
            if exp != nil { recoveredExp = nil }
            lock.unlock()
            exp?.fulfill()
        }
        engine.onInterruptionChanged = { interrupted in
            lock.lock()
            interruptionStates.append(interrupted)
            lock.unlock()
        }

        try engine.start()
        defer { engine.stop() }

        // 1. Suspended-app wake `.began` is ignored and never freezes a live session.
        engine.handleInterruptionEvent(began: true, reasonRaw: 1, wasSuspended: true)
        XCTAssertFalse(engine.isAudioInterrupted)

        // 2. Duplicate `.began` burst (e.g. CarPlay 3x burst) deduplicates cleanly.
        engine.handleInterruptionEvent(began: true, reasonRaw: 0, wasSuspended: false)
        engine.handleInterruptionEvent(began: true, reasonRaw: 0, wasSuspended: false)
        engine.handleInterruptionEvent(began: true, reasonRaw: 0, wasSuspended: false)
        XCTAssertTrue(engine.isAudioInterrupted)

        lock.lock()
        let beganEvents = telemetry.filter { $0.0 == "interrupted" && $0.2.hasPrefix("began ") }
        let statesAfterBegan = interruptionStates
        lock.unlock()
        XCTAssertEqual(beganEvents.count, 1, "Duplicate .began notifications should be deduplicated")
        XCTAssertEqual(statesAfterBegan, [true])

        // 3. `.ended` WITHOUT `.shouldResume` still recovers the live duplex engine immediately.
        let exp = expectation(description: "Engine recovers on interruption ended even with shouldResume=false")
        lock.lock(); recoveredExp = exp; lock.unlock()
        engine.handleInterruptionEvent(began: false, shouldResume: false)
        wait(for: [exp], timeout: 2.0)

        XCTAssertFalse(engine.isAudioInterrupted)
        lock.lock()
        let startsAfterRecover = startCount
        let statesAfterEnd = interruptionStates
        let cb = captureCallback
        lock.unlock()
        XCTAssertGreaterThanOrEqual(startsAfterRecover, 2)
        XCTAssertEqual(statesAfterEnd, [true, false])
        XCTAssertNotNil(cb)
    }

    func testDroppedInterruptionEndedAutoRecoversInForegroundAndEscalatesWithoutAudio() throws {
        let engine = DuplexAudioEngine()
        engine.interruptionProbeDelaysForTests = [0.05]
        engine.foregroundCheckForTests = { true }

        let lock = NSLock()
        var strategiesStarted: [DuplexAudioEngine.CaptureStrategy] = []
        var autoResumedDetail: String?
        let autoResumedExp = expectation(description: "Foreground auto-resume probe recovers and escalates")

        engine.testGraphStarter = { strategy, _ in
            lock.lock()
            strategiesStarted.append(strategy)
            lock.unlock()
        }
        engine.onTelemetry = { event, _, detail in
            guard event == "interruption_auto_resumed" else { return }
            lock.lock()
            autoResumedDetail = detail
            lock.unlock()
            autoResumedExp.fulfill()
        }

        try engine.start()
        defer { engine.stop() }
        XCTAssertEqual(engine.currentStrategy, .sinkVoiceProcessing)

        // Simulate CarAudio interruption hitting before any non-zero audio arrived, with no `.ended` ever sent.
        engine.handleInterruptionEvent(began: true, reasonRaw: 0, wasSuspended: false)
        wait(for: [autoResumedExp], timeout: 2.0)

        XCTAssertFalse(engine.isAudioInterrupted)
        XCTAssertEqual(engine.currentStrategy, .tapVoiceProcessing, "Should escalate past sink+vpio when interrupted before any audio")
        lock.lock()
        let started = strategiesStarted
        let detail = autoResumedDetail ?? ""
        lock.unlock()
        XCTAssertEqual(started, [.sinkVoiceProcessing, .tapVoiceProcessing])
        XCTAssertTrue(detail.contains("escalated=true"), "Expected escalated=true telemetry, got: \(detail)")
    }

    @MainActor
    func testControllerSurfacesAudioInterruptionAndTapMicResumesInsteadOfMuting() async throws {
        let engine = DuplexAudioEngine()
        engine.interruptionProbeDelaysForTests = [10.0]
        engine.testGraphStarter = { _, _ in }

        let controller = DuplexVoiceController(audioEngine: engine)
        controller.skipAudioEngineForTests = true
        controller.handleControlEvent(.sessionReady(sessionID: "s-int", model: "cantrip-voice", sampleRate: 24_000, epoch: 0))
        try engine.start()
        defer { controller.stop() }

        engine.handleInterruptionEvent(began: true, reasonRaw: 0, wasSuspended: false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(controller.isAudioInterrupted)
        XCTAssertFalse(controller.isMuted)

        // Tapping mic while interrupted resumes listening instead of flipping muted=true.
        controller.toggleMute()
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(controller.isAudioInterrupted)
        XCTAssertFalse(controller.isMuted)
        XCTAssertFalse(engine.isAudioInterrupted)
    }

    func testPlaybackBufferAccumulatorPreRollsCoalescesRePrimesOnUnderrunAndResetsOnBargeIn() throws {
        func makeFrame(_ value: Float, sampleRate: Double = 24_000, frames: AVAudioFrameCount = 480) throws -> AVAudioPCMBuffer {
            let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false))
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buf.frameLength = frames
            let ptr = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<Int(frames) { ptr[i] = value }
            return buf
        }

        var acc = DuplexPlaybackBufferAccumulator(preRollFrames: 4, coalesceFrames: 2)

        // Cold start (queuedBuffers == 0): holds 3 frames, releases all 4 coalesced (1,920 samples = 80 ms) on frame 4.
        XCTAssertNil(acc.append(try makeFrame(0.1), queuedBuffers: 0))
        XCTAssertNil(acc.append(try makeFrame(0.2), queuedBuffers: 0))
        XCTAssertNil(acc.append(try makeFrame(0.3), queuedBuffers: 0))
        let first = try XCTUnwrap(acc.append(try makeFrame(0.4), queuedBuffers: 0))
        XCTAssertEqual(first.frameLength, 4 * 480)
        let firstData = try XCTUnwrap(first.floatChannelData?[0])
        XCTAssertEqual(firstData[0], 0.1, accuracy: 1e-5)
        XCTAssertEqual(firstData[480], 0.2, accuracy: 1e-5)
        XCTAssertEqual(firstData[960], 0.3, accuracy: 1e-5)
        XCTAssertEqual(firstData[1440], 0.4, accuracy: 1e-5)

        // Steady-state playback (queuedBuffers > 0): coalesces 2 frames (960 samples = 40 ms) per release.
        XCTAssertNil(acc.append(try makeFrame(0.5), queuedBuffers: 1))
        let second = try XCTUnwrap(acc.append(try makeFrame(0.6), queuedBuffers: 1))
        XCTAssertEqual(second.frameLength, 2 * 480)

        // Trailing single frame flushes cleanly via drain() so sentence endings never clip.
        XCTAssertNil(acc.append(try makeFrame(0.7), queuedBuffers: 1))
        let tail = try XCTUnwrap(acc.drain())
        XCTAssertEqual(tail.frameLength, 480)
        XCTAssertTrue(acc.isEmpty)

        // Mid-stream underrun (queuedBuffers drops back to 0) re-arms full 4-frame pre-roll instead of stuttering.
        XCTAssertNil(acc.append(try makeFrame(0.1), queuedBuffers: 0))
        XCTAssertNil(acc.append(try makeFrame(0.2), queuedBuffers: 0))
        XCTAssertEqual(acc.pendingCount, 2)

        // Instant barge-in reset drops all buffered frames immediately.
        acc.reset()
        XCTAssertTrue(acc.isEmpty)
        XCTAssertNil(acc.drain())
    }

    func testPlaybackIngressGateDecodesOffMainActorThrottlesLevelAndHonorsBargeInSuppression() {
        let gate = DuplexPlaybackIngressGate()
        gate.reset(markActiveNow: true)

        // Non-silent audio without explicit worker state flips to speaking and enqueues.
        var samples = [Int16](repeating: 4_000, count: 480)
        let speechPayload = Data(bytes: &samples, count: samples.count * 2)
        let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 1, payload: speechPayload).encode()

        let decision = gate.evaluateIncomingAudio(packet)
        if case .enqueue(let payload, let sr, let flip) = decision {
            XCTAssertEqual(payload, speechPayload)
            XCTAssertEqual(sr, 24_000)
            XCTAssertTrue(flip)
        } else {
            XCTFail("Expected enqueue decision, got \(decision)")
        }

        // Barge-in suppression window drops stale in-flight audio packets cleanly.
        let now = Date()
        gate.setBargeInSuppression(until: now.addingTimeInterval(0.35))
        XCTAssertEqual(gate.evaluateIncomingAudio(packet, now: now.addingTimeInterval(0.1)), .drop(clearPlaybackLevel: false))

        // Playback level reporting throttles rapid 20 ms bursts to ~13 Hz (75 ms) while allowing immediate zero clears.
        XCTAssertTrue(gate.shouldReportPlaybackLevel(interval: 0.075, forceZero: false, now: 100.00))
        XCTAssertFalse(gate.shouldReportPlaybackLevel(interval: 0.075, forceZero: false, now: 100.02))
        XCTAssertFalse(gate.shouldReportPlaybackLevel(interval: 0.075, forceZero: false, now: 100.06))
        XCTAssertTrue(gate.shouldReportPlaybackLevel(interval: 0.075, forceZero: false, now: 100.08))
        XCTAssertTrue(gate.shouldReportPlaybackLevel(interval: 0.075, forceZero: true, now: 100.09))
    }

    /// Cantrip Agent draws no displays: it doesn't ask for them, and one that arrives changes nothing.
    /// Familiar sets `onScreenEvent`, asks, and gets each event whole.
    @MainActor
    func testDisplaysAreAskedForAndDeliveredOnlyWhereTheyAreDrawn() async throws {
        let show = #"{"type":"display.show","display":{"id":"a","kind":"steps","title":"Pasta"}}"#
        for draws in [false, true] {
            let controller = DuplexVoiceController()
            controller.skipAudioEngineForTests = true
            controller.statusFetcher = { _ in
                .init(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false,
                      workerURL: "https://studio.example:8766", model: "Claude Code · haiku")
            }
            controller.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://cantrip.example/api/v1/voice/duplex")!) }
            var started: String?
            controller.socketConnector = { _, json in started = json; return nil }
            var shown: [String] = []
            if draws { controller.onScreenEvent = { shown.append($0) } }
            await controller.start(remote: CantripRemoteModel(liveStatus: .shared, savedCopy: .onDevice())) {}
            let start = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(started).utf8)) as? [String: Any])
            XCTAssertEqual(start["displays"] as? Int, draws ? 1 : nil)

            let state = controller.assistantState
            for json in [show, #"{"type":"timer.command","op":"start","id":"t","seconds":60}"#, #"{"type":"display.clear"}"#] {
                controller.handleControlEvent(try XCTUnwrap(DuplexVoiceControlEvent.parse(json)))
            }
            XCTAssertEqual(shown.count, draws ? 3 : 0)
            XCTAssertEqual(shown.first, draws ? show : nil)
            XCTAssertEqual(controller.assistantState, state)
            XCTAssertTrue(controller.mode.isLiveDuplex)
            controller.stop()
        }
    }
}
