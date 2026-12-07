import AVFoundation
import XCTest
@testable import Hermes

// MARK: - Deterministic Seeded PRNG & Delta-Debugging Shrinker

private struct DuplexFuzzRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    mutating func nextUInt64() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(nextUInt64() % UInt64(upperBound))
    }

    mutating func nextBool() -> Bool {
        (nextUInt64() & 1) == 1
    }
}

private enum DuplexFuzzShrinker {
    static func shrink<Action>(
        _ sequence: [Action],
        isFailure: @MainActor ([Action]) async -> String?
    ) async -> (minimal: [Action], failure: String?) {
        guard let initialFailure = await isFailure(sequence) else {
            return (sequence, nil)
        }
        var current = sequence
        var lastFailure = initialFailure
        var chunkSize = max(1, current.count / 2)

        while chunkSize >= 1 && current.count > 1 {
            var improved = false
            var index = 0
            while index < current.count && current.count > 1 {
                let end = min(current.count, index + chunkSize)
                var candidate = current
                candidate.removeSubrange(index..<end)
                if !candidate.isEmpty, let failure = await isFailure(candidate) {
                    current = candidate
                    lastFailure = failure
                    improved = true
                } else {
                    index += chunkSize
                }
            }
            if !improved {
                if chunkSize == 1 { break }
                chunkSize = max(1, chunkSize / 2)
            }
        }
        return (current, lastFailure)
    }
}

// MARK: - iOS Duplex Voice State-Machine Fuzz Actions

private enum IOSDuplexFuzzAction: CustomStringConvertible, Equatable {
    case start(studioReachable: Bool)
    case stop
    case toggleMute
    case interruptionBegan(wasSuspended: Bool)
    case interruptionEnded(shouldResume: Bool)
    case routeChange(reasonRaw: UInt) // 1=newDevice, 2=oldDevice (CarAudio/BT), 3=categoryChange
    case sessionReady(epoch: Int)
    case assistantState(state: String, epoch: Int)
    case incomingTTSChunk(loud: Bool)
    case triggerBargeIn
    case delegateStart(callID: String)
    case delegateFinish(callID: String, ok: Bool)
    case wsError(recoverable: Bool, fallback: Bool)

    var description: String {
        switch self {
        case .start(let ok): return "start(reachable:\(ok))"
        case .stop: return "stop"
        case .toggleMute: return "toggleMute"
        case .interruptionBegan(let s): return "interruptionBegan(suspended:\(s))"
        case .interruptionEnded(let r): return "interruptionEnded(shouldResume:\(r))"
        case .routeChange(let r): return "routeChange(\(r))"
        case .sessionReady(let e): return "sessionReady(epoch:\(e))"
        case .assistantState(let s, let e): return "assistantState(\(s),epoch:\(e))"
        case .incomingTTSChunk(let l): return "ttsChunk(loud:\(l))"
        case .triggerBargeIn: return "bargeIn"
        case .delegateStart(let c): return "delegateStart(\(c))"
        case .delegateFinish(let c, let ok): return "delegateFinish(\(c),ok:\(ok))"
        case .wsError(let rec, let fb): return "wsError(rec:\(rec),fb:\(fb))"
        }
    }

    static func random(using rng: inout DuplexFuzzRNG, modelEpoch: Int) -> IOSDuplexFuzzAction {
        switch rng.nextInt(upperBound: 13) {
        case 0: return .start(studioReachable: rng.nextInt(upperBound: 4) != 0)
        case 1: return .stop
        case 2: return .toggleMute
        case 3: return .interruptionBegan(wasSuspended: rng.nextBool())
        case 4: return .interruptionEnded(shouldResume: rng.nextBool())
        case 5:
            let reasons: [UInt] = [1, 2, 3, 4]
            return .routeChange(reasonRaw: reasons[rng.nextInt(upperBound: reasons.count)])
        case 6: return .sessionReady(epoch: max(0, modelEpoch + rng.nextInt(upperBound: 2)))
        case 7:
            let states = ["listening", "thinking", "speaking"]
            let delta = rng.nextInt(upperBound: 3) - 1
            return .assistantState(state: states[rng.nextInt(upperBound: states.count)], epoch: max(0, modelEpoch + delta))
        case 8: return .incomingTTSChunk(loud: rng.nextBool())
        case 9: return .triggerBargeIn
        case 10: return .delegateStart(callID: "c\(rng.nextInt(upperBound: 3))")
        case 11: return .delegateFinish(callID: "c\(rng.nextInt(upperBound: 3))", ok: rng.nextBool())
        default: return .wsError(recoverable: rng.nextBool(), fallback: rng.nextBool())
        }
    }
}

// MARK: - Tests

final class DuplexVoiceFuzzTests: XCTestCase {
    private static func makePCM16Packet(loud: Bool, sequence: UInt32) -> Data {
        let samples = 480
        var pcm = Data(count: samples * 2)
        if loud {
            pcm.withUnsafeMutableBytes { raw in
                let ptr = raw.bindMemory(to: Int16.self)
                for i in 0..<samples {
                    ptr[i] = Int16(sin(2.0 * .pi * 440.0 * Double(i) / 24_000.0) * 14_000.0).littleEndian
                }
            }
        }
        return DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: sequence, payload: pcm).encode()
    }

    @MainActor
    private static func runSequence(
        _ actions: [IOSDuplexFuzzAction],
        injectedFault: ((IOSDuplexFuzzAction, DuplexVoiceController, DuplexAudioEngine) -> String?)? = nil
    ) async -> String? {
        let engine = DuplexAudioEngine()
        var graphStartCount = 0
        engine.testGraphStarter = { _, _ in
            graphStartCount += 1
        }
        let controller = DuplexVoiceController(audioEngine: engine)
        controller.skipAudioEngineForTests = true
        controller.locationProvider = { nil }

        var sentControls: [String] = []
        controller.controlTextSender = { sentControls.append($0) }

        let remote = CantripRemoteModel(liveStatus: .shared, savedCopy: .onDevice())
        let loudPacket = makePCM16Packet(loud: true, sequence: 1)
        let silentPacket = makePCM16Packet(loud: false, sequence: 2)

        var lastEpochInLiveSession = 0
        defer {
            controller.stop()
            engine.stop()
        }

        for (stepIdx, action) in actions.enumerated() {
            let bargeInsBefore = controller.bargeInCount

            switch action {
            case .start(let reachable):
                controller.statusFetcher = { _ in
                    CantripDuplexVoiceStatus(
                        enabled: true,
                        configured: true,
                        reachable: reachable,
                        fallbackToOnDevice: true,
                        workerURL: "https://studio.example:8766",
                        model: "Fuzz iOS Duplex",
                        reason: reachable ? nil : "Studio worker offline"
                    )
                }
                if reachable {
                    // Simulate clean audio engine start + session ready transition.
                    try? engine.start()
                    controller.handleControlEvent(.sessionReady(sessionID: "s-\(stepIdx)", model: "Fuzz iOS Duplex", sampleRate: 24_000, epoch: 0))
                    controller.stop()
                    try? engine.start()
                    controller.handleControlEvent(.sessionReady(sessionID: "s-\(stepIdx)", model: "Fuzz iOS Duplex", sampleRate: 24_000, epoch: 0))
                    lastEpochInLiveSession = controller.currentEpochForTests
                } else {
                    await controller.start(remote: remote) {}
                    lastEpochInLiveSession = 0
                }
                // Invariant 1 (441b74a3): fresh start MUST clear mute on both controller & engine.
                if controller.isMuted || engine.isMuted {
                    return "step \(stepIdx) (\(action)): stuck mute after start (ctrl=\(controller.isMuted), engine=\(engine.isMuted))"
                }

            case .stop:
                controller.stop()
                engine.stop()
                lastEpochInLiveSession = 0
                if controller.mode.isLiveDuplex || controller.isMuted || engine.isMuted {
                    return "step \(stepIdx) (\(action)): dirty state after stop (live=\(controller.mode.isLiveDuplex), ctrlMuted=\(controller.isMuted), engMuted=\(engine.isMuted))"
                }

            case .toggleMute:
                let before = controller.isMuted
                let wasInterrupted = controller.isAudioInterrupted
                controller.toggleMute()
                if wasInterrupted {
                    // Tapping mic while interrupted resumes audio instead of muting.
                    if controller.isMuted || engine.isMuted {
                        return "step \(stepIdx) (\(action)): toggleMute while interrupted should resume unmuted"
                    }
                } else {
                    if controller.isMuted == before {
                        return "step \(stepIdx) (\(action)): toggleMute did not flip controller.isMuted"
                    }
                }
                if engine.isMuted != controller.isMuted {
                    return "step \(stepIdx) (\(action)): engine.isMuted desynced from controller.isMuted"
                }

            case .interruptionBegan(let wasSuspended):
                engine.handleInterruptionEvent(began: true, wasSuspended: wasSuspended, shouldResume: false)
                await Task.yield()

            case .interruptionEnded(let shouldResume):
                engine.handleInterruptionEvent(began: false, wasSuspended: false, shouldResume: shouldResume)
                await Task.yield()

            case .routeChange(let reasonRaw):
                engine.handleRouteChangeEvent(reasonRaw: reasonRaw)
                await Task.yield()

            case .sessionReady(let epoch):
                controller.handleControlEvent(.sessionReady(sessionID: "s-fuzz", model: "Fuzz iOS Duplex", sampleRate: 24_000, epoch: epoch))

            case .assistantState(let rawState, let stateEpoch):
                let prevState = controller.assistantState
                let currentEpoch = controller.currentEpochForTests
                controller.handleControlEvent(.assistantState(state: rawState, epoch: stateEpoch))
                // Invariant 2: stale assistant.state (epoch < currentEpoch) MUST NOT mutate state.
                if stateEpoch < currentEpoch && controller.assistantState != prevState {
                    return "step \(stepIdx) (\(action)): stale epoch \(stateEpoch) < \(currentEpoch) overwrote assistantState"
                }

            case .incomingTTSChunk(let loud):
                controller.handleIncomingAudio(loud ? loudPacket : silentPacket)

            case .triggerBargeIn:
                let wasLive = controller.mode.isLiveDuplex
                controller.triggerBargeIn()
                if wasLive {
                    if controller.bargeInCount != bargeInsBefore + 1 {
                        return "step \(stepIdx) (\(action)): bargeInCount did not increment"
                    }
                    if sentControls.last?.contains(#""type":"barge_in""#) != true {
                        return "step \(stepIdx) (\(action)): triggerBargeIn did not emit barge_in control JSON"
                    }
                    if controller.assistantState == .speaking {
                        return "step \(stepIdx) (\(action)): assistant remained speaking immediately after barge-in"
                    }
                }

            case .delegateStart(let callID):
                controller.handleControlEvent(.delegateRequest(callID: callID, prompt: "Check", ackSpoken: "Checking…"))
                if controller.activeDelegation?.callID != callID {
                    return "step \(stepIdx) (\(action)): activeDelegation did not track \(callID)"
                }

            case .delegateFinish(let callID, let ok):
                let activeID = controller.activeDelegation?.callID
                controller.handleControlEvent(.delegateResult(callID: callID, ok: ok, spoken: "Done", summary: "Summary", error: ok ? nil : "err"))
                if activeID == callID && controller.activeDelegation != nil {
                    return "step \(stepIdx) (\(action)): activeDelegation was not cleared on matching result"
                }

            case .wsError(let recoverable, let fallback):
                controller.handleControlEvent(.sessionError(code: "fuzz_err", message: "Worker drop", recoverable: recoverable, fallbackToOnDevice: fallback))
                if !recoverable || fallback {
                    if !controller.mode.isFallback {
                        return "step \(stepIdx) (\(action)): non-recoverable error did not enter fallback mode"
                    }
                    if controller.isMuted || engine.isMuted {
                        return "step \(stepIdx) (\(action)): fallback left mute stuck true"
                    }
                }
            }

            if controller.mode.isLiveDuplex {
                if controller.currentEpochForTests < lastEpochInLiveSession {
                    return "step \(stepIdx) (\(action)): epoch regressed (\(controller.currentEpochForTests) < \(lastEpochInLiveSession))"
                }
                lastEpochInLiveSession = controller.currentEpochForTests
            }

            if let fault = injectedFault?(action, controller, engine) {
                return fault
            }
        }

        // End-of-sequence CarAudio/BT route-change recovery verification (5b24c660):
        // if engine is still running, ending any interruption and triggering a CarAudio route
        // change must invoke graph recovery without getting wedged.
        if controller.mode.isLiveDuplex && engine.isRunning && graphStartCount > 0 {
            let beforeRecover = graphStartCount
            engine.handleInterruptionEvent(began: false, wasSuspended: false, shouldResume: false)
            engine.handleRouteChangeEvent(reasonRaw: 2) // oldDeviceUnavailable (CarAudio/BT disconnect)
            for _ in 0..<25 where graphStartCount == beforeRecover {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if graphStartCount <= beforeRecover {
                return "post-sequence CarAudio/BT route recovery did not restart capture graph"
            }
        }

        return nil
    }

    @MainActor
    func testIOSDuplexVoiceLifecycleModelFuzz_1200Transitions() async {
        let baseSeed: UInt64 = ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(UInt64.init) ?? 0x1050_2026
        let seedCount = 30
        let stepsPerSeed = 40 // 30 * 40 = 1,200 deterministic transitions
        var totalTransitions = 0

        for offset in 0..<seedCount {
            let seed = baseSeed &+ UInt64(offset)
            var rng = DuplexFuzzRNG(seed: seed)
            var actions: [IOSDuplexFuzzAction] = [.start(studioReachable: true)]
            var approxEpoch = 0
            for _ in 1..<stepsPerSeed {
                let next = IOSDuplexFuzzAction.random(using: &rng, modelEpoch: approxEpoch)
                if case .sessionReady(let e) = next { approxEpoch = max(approxEpoch, e) }
                if case .stop = next { approxEpoch = 0 }
                actions.append(next)
            }
            totalTransitions += actions.count

            if let failure = await Self.runSequence(actions) {
                let shrunk = await DuplexFuzzShrinker.shrink(actions) { candidate in
                    await Self.runSequence(candidate)
                }
                XCTFail(
                    "iOS duplex fuzz failed (seed=\(seed), shrunk \(actions.count) -> \(shrunk.minimal.count) steps): "
                    + "\(shrunk.failure ?? failure)\nMinimal trace: \(shrunk.minimal.map(\.description).joined(separator: " -> "))"
                )
                return
            }
        }
        XCTAssertEqual(totalTransitions, 1_200)
    }

    @MainActor
    func testIOSDuplexFuzzShrinkerMinimizesInjectedInvariantViolation() async {
        var rng = DuplexFuzzRNG(seed: 0xBEEF_CAFE)
        var actions: [IOSDuplexFuzzAction] = [.start(studioReachable: true)]
        for _ in 1..<40 {
            actions.append(IOSDuplexFuzzAction.random(using: &rng, modelEpoch: 1))
        }
        actions.append(.start(studioReachable: true))
        actions.append(.toggleMute)

        let fault: (IOSDuplexFuzzAction, DuplexVoiceController, DuplexAudioEngine) -> String? = { _, ctrl, _ in
            if ctrl.mode.isLiveDuplex && ctrl.isMuted {
                return "injected-violation: ios-live-while-muted"
            }
            return nil
        }

        let shrunk = await DuplexFuzzShrinker.shrink(actions) { candidate in
            await Self.runSequence(candidate, injectedFault: fault)
        }
        XCTAssertEqual(shrunk.failure, "injected-violation: ios-live-while-muted")
        XCTAssertEqual(
            shrunk.minimal,
            [.start(studioReachable: true), .toggleMute],
            "Delta-debugging shrinker must reduce \(actions.count)-step failing sequence to minimal 2-step reproducer"
        )
    }
}
