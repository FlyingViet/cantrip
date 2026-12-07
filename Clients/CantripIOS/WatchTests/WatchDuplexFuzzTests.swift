import AVFoundation
import CryptoKit
import XCTest
@testable import CantripWatch

// MARK: - Deterministic Seeded PRNG & Delta-Debugging Shrinker

private struct WatchFuzzRNG {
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

/// Delta-debugging minimal counterexample shrinker for failing action sequences.
private enum WatchFuzzShrinker {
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
                    // Stay at `index` to keep pruning from the same offset.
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

// MARK: - Deterministic Test Doubles

private final class FuzzWatchAudioBackend: WatchDuplexAudioBackend {
    private let lock = NSLock()
    private var _isEngineRunning = false
    private(set) var startGraphCount = 0
    private(set) var teardownCount = 0
    private(set) var pauseCount = 0
    private(set) var flushCount = 0
    private(set) var scheduledPlaybackCount = 0
    private(set) var activateAsyncCount = 0

    var onConfigChange: (() -> Void)?
    var onRouteChange: ((AVAudioSession.RouteChangeReason) -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((Bool) -> Void)?
    var onMediaReset: (() -> Void)?
    var captureCallback: ((AVAudioPCMBuffer) -> Void)?

    var isEngineRunning: Bool {
        lock.lock(); defer { lock.unlock() }; return _isEngineRunning
    }

    func routeSnapshot() -> WatchAudioRouteSnapshot {
        WatchAudioRouteSnapshot(
            inputs: ["MicrophoneBuiltIn"],
            outputs: ["Watch Speaker"],
            isInputAvailable: true
        )
    }

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {}

    func activateSessionAsync() async throws {
        lock.lock(); activateAsyncCount += 1; lock.unlock()
    }

    func setSessionActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {}

    func startGraph(
        strategy: WatchDuplexAudioEngine.CaptureStrategy,
        playbackSampleRate: Double,
        onCapturedMono: @escaping (AVAudioPCMBuffer) -> Void
    ) throws -> WatchAudioStartedFormats {
        lock.lock()
        _isEngineRunning = true
        startGraphCount += 1
        captureCallback = onCapturedMono
        lock.unlock()
        return WatchAudioStartedFormats(
            outputChannelCount: 1,
            outputSampleRate: 24_000,
            outputCommonFormatRaw: AVAudioCommonFormat.pcmFormatFloat32.rawValue,
            outputInterleaved: false,
            hwChannelCount: 1,
            hwSampleRate: 24_000,
            hardwareAECEnabled: strategy == .sinkVoiceProcessing || strategy == .tapVoiceProcessing,
            voiceProcessingDegraded: false
        )
    }

    func teardownGraph() {
        lock.lock()
        _isEngineRunning = false
        teardownCount += 1
        captureCallback = nil
        lock.unlock()
    }

    func pauseGraph() {
        lock.lock()
        _isEngineRunning = false
        pauseCount += 1
        lock.unlock()
    }

    func schedulePlayback(buffer: AVAudioPCMBuffer, resetPlayer: Bool, completion: @escaping () -> Void) {
        lock.lock()
        scheduledPlaybackCount += 1
        lock.unlock()
        completion()
    }

    func flushPlayback(resumeIfRunning: Bool) {
        lock.lock()
        flushCount += 1
        lock.unlock()
    }

    func installObservers(
        onConfigChange: @escaping () -> Void,
        onRouteChange: @escaping (AVAudioSession.RouteChangeReason) -> Void,
        onInterruptionBegan: @escaping () -> Void,
        onInterruptionEnded: @escaping (Bool) -> Void,
        onMediaReset: @escaping () -> Void
    ) {
        lock.lock()
        self.onConfigChange = onConfigChange
        self.onRouteChange = onRouteChange
        self.onInterruptionBegan = onInterruptionBegan
        self.onInterruptionEnded = onInterruptionEnded
        self.onMediaReset = onMediaReset
        lock.unlock()
    }

    func removeObservers() {
        lock.lock()
        onConfigChange = nil
        onRouteChange = nil
        onInterruptionBegan = nil
        onInterruptionEnded = nil
        onMediaReset = nil
        lock.unlock()
    }

    func fireInterruptionBegan() {
        lock.lock(); let cb = onInterruptionBegan; lock.unlock()
        cb?()
    }

    func fireInterruptionEnded(shouldResume: Bool) {
        lock.lock(); let cb = onInterruptionEnded; lock.unlock()
        cb?(shouldResume)
    }

    func fireRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        lock.lock(); let cb = onRouteChange; lock.unlock()
        cb?(reason)
    }

    func fireMediaReset() {
        lock.lock(); let cb = onMediaReset; lock.unlock()
        cb?()
    }
}

@MainActor
private final class FuzzWatchRuntimeKeeper: WatchExtendedRuntimeKeeping {
    var isActive = false
    var startCount = 0
    var stopCount = 0
    var invalidatedHandler: (@MainActor (String) -> Void)?

    func start(
        onStarted: @escaping @MainActor (Date?) -> Void,
        onWillExpire: @escaping @MainActor () -> Void,
        onInvalidated: @escaping @MainActor (String) -> Void
    ) {
        startCount += 1
        isActive = true
        invalidatedHandler = onInvalidated
        onStarted(Date().addingTimeInterval(3_600))
    }

    func stop() {
        stopCount += 1
        isActive = false
        invalidatedHandler = nil
    }
}

// MARK: - Fuzz Actions & State-Machine Harness

private enum WatchDuplexFuzzAction: CustomStringConvertible, Equatable {
    case start
    case stop
    case toggleMute
    case setSceneActive(Bool)
    case runtimeInvalidated(mustBeActiveError: Bool)
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeChange(Int) // 0=oldDeviceUnavailable, 1=newDeviceAvailable, 2=categoryChange
    case mediaReset
    case sessionReady(epoch: Int)
    case assistantState(state: String, epoch: Int)
    case incomingTTSChunk(loud: Bool)
    case triggerBargeIn
    case wsError(recoverable: Bool, fallback: Bool)

    var description: String {
        switch self {
        case .start: return "start"
        case .stop: return "stop"
        case .toggleMute: return "toggleMute"
        case .setSceneActive(let a): return "sceneActive(\(a))"
        case .runtimeInvalidated(let m): return "runtimeInvalidated(mustBeActive:\(m))"
        case .interruptionBegan: return "interruptionBegan"
        case .interruptionEnded(let r): return "interruptionEnded(shouldResume:\(r))"
        case .routeChange(let k): return "routeChange(\(k))"
        case .mediaReset: return "mediaReset"
        case .sessionReady(let e): return "sessionReady(epoch:\(e))"
        case .assistantState(let s, let e): return "assistantState(\(s),epoch:\(e))"
        case .incomingTTSChunk(let l): return "ttsChunk(loud:\(l))"
        case .triggerBargeIn: return "bargeIn"
        case .wsError(let rec, let fb): return "wsError(rec:\(rec),fb:\(fb))"
        }
    }

    static func random(using rng: inout WatchFuzzRNG, modelEpoch: Int) -> WatchDuplexFuzzAction {
        switch rng.nextInt(upperBound: 14) {
        case 0: return .start
        case 1: return .stop
        case 2: return .toggleMute
        case 3: return .setSceneActive(rng.nextBool())
        case 4: return .runtimeInvalidated(mustBeActiveError: rng.nextBool())
        case 5: return .interruptionBegan
        case 6: return .interruptionEnded(shouldResume: rng.nextBool())
        case 7: return .routeChange(rng.nextInt(upperBound: 3))
        case 8: return .mediaReset
        case 9: return .sessionReady(epoch: max(0, modelEpoch + rng.nextInt(upperBound: 2)))
        case 10:
            let states = ["listening", "thinking", "speaking"]
            let delta = rng.nextInt(upperBound: 3) - 1 // tests stale (epoch-1), current, and newer epochs
            return .assistantState(state: states[rng.nextInt(upperBound: states.count)], epoch: max(0, modelEpoch + delta))
        case 11: return .incomingTTSChunk(loud: rng.nextBool())
        case 12: return .triggerBargeIn
        default: return .wsError(recoverable: rng.nextBool(), fallback: rng.nextBool())
        }
    }
}

// MARK: - Tests

final class WatchDuplexFuzzTests: XCTestCase {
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
        _ actions: [WatchDuplexFuzzAction],
        injectedFault: ((WatchDuplexFuzzAction, WatchDuplexController, WatchDuplexAudioEngine) -> String?)? = nil
    ) async -> String? {
        let backend = FuzzWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(
            backend: backend,
            watchdogInterval: 60,
            sessionRenewalInterval: 600,
            interruptionProbeDelays: [60]
        )
        let keeper = FuzzWatchRuntimeKeeper()
        let controller = WatchDuplexController(audioEngine: engine, runtimeKeeper: keeper)
        var sceneIsActive = true
        controller.applicationIsActiveProvider = { sceneIsActive }
        controller.runtimeSessionRearmCooldown = 0.0
        controller.keepaliveInterval = 60
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(
                enabled: true,
                configured: true,
                reachable: true,
                fallbackToOnDevice: false,
                workerURL: "wss://studio.example:8766",
                model: "Fuzz Duplex",
                capabilities: nil,
                reason: nil
            )
        }
        controller.requestBuilder = {
            URLRequest(url: URL(string: "wss://mac.example/api/v1/voice/duplex")!)
        }
        controller.socketConnector = { _, _ in nil }
        controller.telemetryReporter = { _, _, _, _ in }
        controller.locationProvider = { nil }
        controller.permissionRequester = { true }

        var sentControls: [String] = []
        controller.controlMessageSink = { sentControls.append($0) }

        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: "6F1C2A4E-0000-4000-8000-000000000042",
                tailnet: URL(string: "https://mac.example")!,
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: P256.Signing.PrivateKey()),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        var lastEpochInLiveSession = 0
        var seq: UInt32 = 1
        let loudPacket = makePCM16Packet(loud: true, sequence: 1)
        let silentPacket = makePCM16Packet(loud: false, sequence: 2)

        defer { controller.stop() }

        for (stepIdx, action) in actions.enumerated() {
            let keeperStartsBefore = keeper.startCount
            let bargeInsBefore = controller.bargeInCount
            let flushesBefore = backend.flushCount
            let controlsBefore = sentControls.count

            switch action {
            case .start:
                _ = await controller.start(client: client, onFallback: { _ in })
                lastEpochInLiveSession = controller.currentEpochForTests
                // Invariant 1: fresh start MUST never inherit stale mute state (441b74a3).
                if controller.isMuted || engine.isMuted {
                    return "step \(stepIdx) (\(action)): stuck mute after start (ctrl=\(controller.isMuted), engine=\(engine.isMuted))"
                }
                if controller.mode.isLive && !engine.isRunning {
                    return "step \(stepIdx) (\(action)): live mode entered without running audio engine"
                }

            case .stop:
                controller.stop()
                lastEpochInLiveSession = 0
                // Invariant 1 & teardown: stop MUST clear live mode, mute, runtime session, and audio engine.
                if controller.mode.isLive {
                    return "step \(stepIdx) (\(action)): still live after stop"
                }
                if controller.isMuted || engine.isMuted {
                    return "step \(stepIdx) (\(action)): stuck mute after stop"
                }
                if keeper.isActive {
                    return "step \(stepIdx) (\(action)): WKExtendedRuntimeSession stayed active after stop"
                }
                if engine.isRunning {
                    return "step \(stepIdx) (\(action)): audio engine stayed running after stop"
                }

            case .toggleMute:
                let before = controller.isMuted
                controller.toggleMute()
                if controller.mode.isLive {
                    if controller.isMuted == before || engine.isMuted != controller.isMuted {
                        return "step \(stepIdx) (\(action)): mute state desynced (ctrl=\(controller.isMuted), engine=\(engine.isMuted))"
                    }
                }

            case .setSceneActive(let active):
                sceneIsActive = active
                if active && controller.mode.isLive {
                    controller.resumeAudioIfInterrupted()
                }
                // Invariant 2: transitioning to inactive MUST never start WKExtendedRuntimeSession.
                if !active && keeper.startCount > keeperStartsBefore {
                    return "step \(stepIdx) (\(action)): runtime session started while inactive"
                }

            case .runtimeInvalidated(let mustBeActiveError):
                let msg = mustBeActiveError
                    ? "The app must be active and before applicationWillResignActive to start or schedule a WKExtendedRuntimeSession."
                    : "expired"
                keeper.invalidatedHandler?(msg)
                let delta = keeper.startCount - keeperStartsBefore
                // Invariant 2 (29a95d86): NEVER spin-loop or re-arm while inactive / on must-be-active error.
                if (!sceneIsActive || mustBeActiveError) && delta > 0 {
                    return "step \(stepIdx) (\(action)): runtime session re-armed while inactive or on must-be-active error (delta=\(delta))"
                }
                if delta > 1 {
                    return "step \(stepIdx) (\(action)): runtime session spin-looped (delta=\(delta))"
                }

            case .interruptionBegan:
                backend.fireInterruptionBegan()
                await Task.yield()

            case .interruptionEnded(let shouldResume):
                backend.fireInterruptionEnded(shouldResume: shouldResume)
                await Task.yield()

            case .routeChange(let kind):
                let reason: AVAudioSession.RouteChangeReason = kind == 0 ? .oldDeviceUnavailable : (kind == 1 ? .newDeviceAvailable : .categoryChange)
                backend.fireRouteChange(reason)
                await Task.yield()

            case .mediaReset:
                backend.fireMediaReset()
                await Task.yield()

            case .sessionReady(let epoch):
                controller.handleControlEvent(.sessionReady(sessionID: "fuzz", model: "Fuzz Duplex", sampleRate: 24_000, epoch: epoch))

            case .assistantState(let rawState, let stateEpoch):
                let prevState = controller.assistantState
                let currentEpoch = controller.currentEpochForTests
                controller.handleControlEvent(.assistantState(state: rawState, epoch: stateEpoch))
                // Invariant 3: stale assistant.state (epoch < currentEpoch) MUST NOT overwrite state.
                if stateEpoch < currentEpoch && controller.assistantState != prevState {
                    return "step \(stepIdx) (\(action)): stale epoch \(stateEpoch) < \(currentEpoch) mutated assistantState"
                }

            case .incomingTTSChunk(let loud):
                seq &+= 1
                controller.handleIncomingAudio(loud ? loudPacket : silentPacket)

            case .triggerBargeIn:
                let wasLive = controller.mode.isLive
                let engineWasRunning = engine.isRunning
                controller.triggerBargeIn()
                if wasLive {
                    if controller.bargeInCount != bargeInsBefore + 1 {
                        return "step \(stepIdx) (\(action)): bargeInCount did not increment"
                    }
                    if engineWasRunning {
                        for _ in 0..<25 where backend.flushCount <= flushesBefore {
                            try? await Task.sleep(for: .milliseconds(2))
                        }
                        if backend.flushCount <= flushesBefore {
                            return "step \(stepIdx) (\(action)): barge-in did not flush playback"
                        }
                        if !sentControls.dropFirst(controlsBefore).contains(where: { $0.contains(#""type":"barge_in""#) }) {
                            return "step \(stepIdx) (\(action)): barge-in did not emit control frame"
                        }
                    }
                }

            case .wsError(let recoverable, let fallback):
                controller.handleControlEvent(.sessionError(code: "fuzz_err", message: "fuzz", recoverable: recoverable, fallbackToOnDevice: fallback))
                if !recoverable || fallback {
                    if controller.mode.isLive || controller.isMuted || engine.isMuted {
                        return "step \(stepIdx) (\(action)): fallback error left live or muted state behind"
                    }
                }
            }

            // Global invariant: epoch monotonicity within a live session.
            if controller.mode.isLive {
                if controller.currentEpochForTests < lastEpochInLiveSession {
                    return "step \(stepIdx) (\(action)): epoch regressed (\(controller.currentEpochForTests) < \(lastEpochInLiveSession))"
                }
                lastEpochInLiveSession = controller.currentEpochForTests
                if controller.isMuted != engine.isMuted {
                    return "step \(stepIdx) (\(action)): controller/engine mute mismatch"
                }
            }

            if let fault = injectedFault?(action, controller, engine) {
                return fault
            }
        }

        // End-of-sequence recovery check: if live with a started engine, delivering interruptionEnded(shouldResume: false)
        // must cleanly recover the audio engine (c7f20e8d).
        if controller.mode.isLive && engine.isRunning {
            backend.fireInterruptionEnded(shouldResume: false)
            // Poll briefly for async recovery dispatch to settle.
            for _ in 0..<25 where !backend.isEngineRunning {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if !backend.isEngineRunning {
                return "post-sequence recovery failed: backend.isEngineRunning remained false after interruptionEnded(shouldResume: false)"
            }
        }
        return nil
    }

    @MainActor
    func testWatchDuplexLifecycleModelFuzz_1500Transitions() async {
        let baseSeed: UInt64 = ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(UInt64.init) ?? 0xCA77_2026
        let seedCount = 30
        let stepsPerSeed = 50 // 30 * 50 = 1,500 deterministic transitions
        var totalTransitions = 0

        for offset in 0..<seedCount {
            let seed = baseSeed &+ UInt64(offset)
            var rng = WatchFuzzRNG(seed: seed)
            var actions: [WatchDuplexFuzzAction] = [.start]
            var approxEpoch = 0
            for _ in 1..<stepsPerSeed {
                let next = WatchDuplexFuzzAction.random(using: &rng, modelEpoch: approxEpoch)
                if case .sessionReady(let e) = next { approxEpoch = max(approxEpoch, e) }
                if case .stop = next { approxEpoch = 0 }
                actions.append(next)
            }
            totalTransitions += actions.count

            if let failure = await Self.runSequence(actions) {
                let shrunk = await WatchFuzzShrinker.shrink(actions) { candidate in
                    await Self.runSequence(candidate)
                }
                XCTFail(
                    "Watch duplex fuzz failed (seed=\(seed), shrunk \(actions.count) -> \(shrunk.minimal.count) steps): "
                    + "\(shrunk.failure ?? failure)\nMinimal trace: \(shrunk.minimal.map(\.description).joined(separator: " -> "))"
                )
                return
            }
        }
        XCTAssertEqual(totalTransitions, 1_500)
    }

    @MainActor
    func testWatchAudioEngineDirectFuzz_1000Transitions() async {
        let baseSeed: UInt64 = ProcessInfo.processInfo.environment["CANTRIP_FUZZ_SEED"].flatMap(UInt64.init) ?? 0xA0D1_2026
        let loudPCM = Data(repeating: 0x22, count: 960)
        var totalTransitions = 0

        for offset in 0..<25 {
            var rng = WatchFuzzRNG(seed: baseSeed &+ UInt64(offset))
            let backend = FuzzWatchAudioBackend()
            let engine = WatchDuplexAudioEngine(
                backend: backend,
                watchdogInterval: 60,
                sessionRenewalInterval: 600,
                interruptionProbeDelays: [60]
            )
            defer { engine.stop() }

            for _ in 0..<40 {
                totalTransitions += 1
                switch rng.nextInt(upperBound: 8) {
                case 0:
                    try? await engine.start()
                    XCTAssertFalse(engine.isMuted, "start() must always reset isMuted")
                    XCTAssertTrue(engine.isRunning)
                case 1:
                    engine.stop()
                    XCTAssertFalse(engine.isMuted, "stop() must always reset isMuted")
                    XCTAssertFalse(engine.isRunning)
                case 2:
                    engine.isMuted.toggle()
                case 3:
                    engine.enqueuePlayback(pcm16Data: loudPCM, sampleRate: 24_000)
                case 4:
                    engine.flushPlayback()
                case 5:
                    backend.fireInterruptionBegan()
                case 6:
                    backend.fireInterruptionEnded(shouldResume: rng.nextBool())
                default:
                    backend.fireRouteChange(rng.nextBool() ? .oldDeviceUnavailable : .newDeviceAvailable)
                }
            }
        }
        XCTAssertEqual(totalTransitions, 1_000)
    }

    @MainActor
    func testWatchFuzzShrinkerMinimizesInjectedInvariantViolation() async {
        // Generate a noisy 40-step sequence that contains a live `start -> toggleMute` transition,
        // inject a synthetic violation when muted while live, and verify shrinking collapses 40 -> 2 steps.
        var rng = WatchFuzzRNG(seed: 0xDEAD_BEEF)
        var actions: [WatchDuplexFuzzAction] = [.start]
        for _ in 1..<40 {
            actions.append(WatchDuplexFuzzAction.random(using: &rng, modelEpoch: 1))
        }
        actions.append(.start)
        actions.append(.toggleMute)

        let fault: (WatchDuplexFuzzAction, WatchDuplexController, WatchDuplexAudioEngine) -> String? = { _, ctrl, _ in
            if ctrl.mode.isLive && ctrl.isMuted {
                return "injected-violation: live-while-muted"
            }
            return nil
        }

        let shrunk = await WatchFuzzShrinker.shrink(actions) { candidate in
            await Self.runSequence(candidate, injectedFault: fault)
        }
        XCTAssertEqual(shrunk.failure, "injected-violation: live-while-muted")
        XCTAssertEqual(
            shrunk.minimal,
            [.start, .toggleMute],
            "Delta-debugging shrinker must collapse \(actions.count)-step failing sequence to minimal [.start, .toggleMute]"
        )
    }
}
