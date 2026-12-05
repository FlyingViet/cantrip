import Combine
import OSLog
import SwiftUI
import WatchKit

/// One voice session on Apple Watch: prefers Option 2 local full-duplex voice through the Mac
/// host when the Studio MLX duplex worker is online, and automatically falls back to turn-based
/// `/api/v1/voice/turns` whenever the Studio worker is unconfigured or offline.
@MainActor
final class WatchVoiceModel: ObservableObject {
    enum Phase: Equatable {
        case ready
        case listening
        case sending
        case thinking
        case speaking
        case failed(String)

        var title: String {
            switch self {
            case .ready: return "Ready"
            case .listening: return "Listening…"
            case .sending: return "Sending…"
            case .thinking: return "Thinking…"
            case .speaking: return "Speaking"
            case .failed(let message): return message
            }
        }

        var isFailure: Bool {
            if case .failed = self { return true }
            return false
        }

        /// "Talk to Cantrip" starts a turn unless one is already under way: a reply being waited
        /// for keeps going (pressing the Action button again brings it back), and one being spoken
        /// gives way to the new question, as the mic does.
        var listenRequestStartsTurn: Bool {
            switch self {
            case .ready, .failed, .speaking: return true
            case .listening, .sending, .thinking: return false
            }
        }
    }

    @Published private(set) var phase: Phase = .ready {
        didSet { if phase != oldValue { Self.log.debug("phase: \(self.phase.title, privacy: .public)") } }
    }
    @Published private(set) var transcript: String?
    @Published private(set) var reply: String?
    @Published private(set) var level: Float = 0
    @Published private(set) var configuration: CantripWatchConfiguration?
    @Published private(set) var isSettingUp = false
    @Published private(set) var setupError: String?
    /// The Mac no longer knows this watch (401); offer setup again.
    @Published private(set) var needsSetupAgain = false
    @Published private(set) var isDuplexLive = false
    @Published private(set) var duplexModelName: String?
    @Published private(set) var duplexAECActive = false
    @Published private(set) var duplexMuted = false
    @Published private(set) var duplexDelegation: String?
    @Published var speakReplies: Bool {
        didSet { WatchSettings.speakReplies = speakReplies }
    }

    /// How long a turn may take before the watch stops waiting.
    static let answerLimit: TimeInterval = 600

    let duplex = WatchDuplexController()
    private let recorder = WatchRecorder()
    private let speaker = WatchSpeaker()
    private var client: CantripWatchClient?
    private var turnTask: Task<Void, Never>?
    private var turnGeneration = 0
    /// The turn being answered, picked up again if the app was closed while waiting.
    private var pendingTurn: (turn: CantripVoiceTurn, startedAt: Date)?
    private var lastConfigRefresh: Date?
    private var isActive = false
    private var duplexCancellables: Set<AnyCancellable> = []
    #if DEBUG
    private var qaStarted = false
    #endif

    init() {
        configuration = WatchSettings.configuration
        speakReplies = WatchSettings.speakReplies
        recorder.onLevel = { [weak self] level in self?.level = level }
        observeDuplex()
    }

    var isSetUp: Bool { configuration != nil }

    private func observeDuplex() {
        duplex.$mode.sink { [weak self] mode in
            guard let self else { return }
            switch mode {
            case .live(let model):
                self.isDuplexLive = true
                self.duplexModelName = model
                self.syncPhaseFromDuplex(self.duplex.assistantState)
            case .idle, .connecting, .fallback:
                let wasLive = self.isDuplexLive
                self.isDuplexLive = false
                self.duplexModelName = nil
                self.duplexDelegation = nil
                if wasLive && self.pendingTurn == nil {
                    self.phase = .ready
                }
            }
        }.store(in: &duplexCancellables)

        duplex.$assistantState.sink { [weak self] state in
            guard let self, self.isDuplexLive else { return }
            self.syncPhaseFromDuplex(state)
        }.store(in: &duplexCancellables)

        duplex.$userTranscript.sink { [weak self] text in
            guard let self, self.isDuplexLive, let text else { return }
            self.transcript = text
        }.store(in: &duplexCancellables)

        duplex.$assistantTranscript.sink { [weak self] text in
            guard let self, self.isDuplexLive, let text else { return }
            self.reply = text
        }.store(in: &duplexCancellables)

        duplex.$level.sink { [weak self] value in
            guard let self, self.isDuplexLive else { return }
            self.level = value
        }.store(in: &duplexCancellables)

        duplex.$hardwareAECActive.sink { [weak self] aec in
            self?.duplexAECActive = aec
        }.store(in: &duplexCancellables)

        duplex.$isMuted.sink { [weak self] muted in
            self?.duplexMuted = muted
        }.store(in: &duplexCancellables)

        duplex.$activeDelegation.sink { [weak self] delegation in
            self?.duplexDelegation = delegation?.detail
        }.store(in: &duplexCancellables)
    }

    private func syncPhaseFromDuplex(_ state: WatchDuplexController.AssistantState) {
        switch state {
        case .listening: phase = .listening
        case .thinking: phase = .thinking
        case .speaking: phase = .speaking
        }
    }

    // MARK: Talking

    func micTapped() {
        if isDuplexLive {
            if duplex.assistantState == .speaking {
                duplex.triggerBargeIn()
                play(.click)
            } else {
                stopDuplex()
            }
            return
        }
        switch phase {
        case .listening:
            recorder.finish()
        case .sending:
            return
        default:
            speaker.stop()
            pendingTurn = nil
            startTask { [weak self] generation in await self?.startVoiceSession(generation) }
        }
    }

    func toggleDuplexMute() {
        guard isDuplexLive else { return }
        duplex.toggleMute()
        play(.click)
    }

    func stopDuplex() {
        guard isDuplexLive || duplex.mode == .connecting else { return }
        duplex.stop()
        isDuplexLive = false
        duplexDelegation = nil
        phase = .ready
        play(.stop)
    }

    func stopSpeaking() {
        if isDuplexLive {
            duplex.triggerBargeIn()
            return
        }
        speaker.stop()
    }

    /// Runs `body` as the only turn task; `body` gets its generation to tell if it was replaced.
    private func startTask(_ body: @escaping @MainActor (Int) async -> Void) {
        turnTask?.cancel()
        turnGeneration += 1
        let generation = turnGeneration
        turnTask = Task { [weak self] in
            await body(generation)
            guard let self, self.turnGeneration == generation else { return }
            self.turnTask = nil
        }
    }

    /// Tries Option 2 local full-duplex voice first; automatically falls back to turn-based
    /// `/api/v1/voice/turns` whenever the Studio duplex worker is unconfigured or offline.
    private func startVoiceSession(_ generation: Int) async {
        #if DEBUG
        if WatchQA.current?.audioFile != nil {
            await runTurn(generation)
            return
        }
        #endif
        do {
            let client = try currentClient()
            var fellBack = false
            let startedDuplex = await duplex.start(client: client) { [weak self] _ in
                fellBack = true
                guard let self else { return }
                if self.isDuplexLive {
                    self.isDuplexLive = false
                    self.phase = .ready
                }
            }
            if startedDuplex {
                play(.start)
                return
            }
            if fellBack && turnGeneration == generation {
                await runTurn(generation)
            }
        } catch is CancellationError {
            if turnGeneration == generation, pendingTurn == nil { phase = .ready }
        } catch {
            if turnGeneration == generation { fail(error) }
        }
    }

    private func runTurn(_ generation: Int) async {
        transcript = nil
        reply = nil
        do {
            let client = try currentClient()
            phase = .listening
            play(.start)
            guard let (audio, contentType) = try await captureAudio() else {
                phase = .ready
                return
            }
            play(.stop)
            try Task.checkCancellation()
            phase = .sending
            let startedAt = Date()
            let turn = try await client.startTurn(audio: audio, contentType: contentType)
            try await follow(turn, startedAt: startedAt, client: client)
        } catch is CancellationError {
            if turnGeneration == generation, pendingTurn == nil { phase = .ready }
        } catch {
            if turnGeneration == generation { fail(error) }
        }
    }

    private func captureAudio() async throws -> (Data, String)? {
        #if DEBUG
        if let file = WatchQA.current?.audioFile {
            try await Task.sleep(for: .seconds(2))
            guard let data = try? Data(contentsOf: file) else {
                throw CantripWatchError.failed("QA audio file not found.")
            }
            return (data, file.pathExtension.lowercased() == "wav" ? "audio/wav" : "audio/mp4")
        }
        #endif
        switch try await recorder.record() {
        case .clip(let url):
            defer { try? FileManager.default.removeItem(at: url) }
            guard let data = try? Data(contentsOf: url) else { throw CantripWatchError.recordingFailed }
            return (data, "audio/mp4")
        case .noSpeech:
            throw CantripWatchError.noSpeech
        case .cancelled:
            return nil
        }
    }

    private func follow(_ turn: CantripVoiceTurn, startedAt: Date, client: CantripWatchClient) async throws {
        pendingTurn = (turn, startedAt)
        show(turn)
        if !turn.isFinished { phase = .thinking }
        let final = try await client.follow(turn, until: startedAt.addingTimeInterval(Self.answerLimit)) { update in
            await self.show(update)
        }
        pendingTurn = nil
        guard final.isFinished else { throw CantripWatchError.timedOut }
        show(final)
        if final.status == .failed {
            throw CantripWatchError.failed(final.error ?? "Cantrip Home couldn't answer that. Try again.")
        }
        deliver(final)
    }

    private func show(_ turn: CantripVoiceTurn) {
        if let heard = turn.transcript?.trimmingCharacters(in: .whitespacesAndNewlines), !heard.isEmpty {
            transcript = heard
        }
        let text = CantripWatchText.plain(turn.reply ?? "")
        if !text.isEmpty { reply = text }
        if !turn.isFinished, phase == .sending { phase = .thinking }
    }

    private func deliver(_ turn: CantripVoiceTurn) {
        play(.notification)
        let text = turn.speakableText
        guard speakReplies, !text.isEmpty else {
            phase = .ready
            return
        }
        phase = .speaking
        speaker.speak(text) { [weak self] in
            guard let self, self.phase == .speaking else { return }
            self.phase = .ready
        }
    }

    private func fail(_ error: Error) {
        let watchError = error as? CantripWatchError
        if watchError == .unauthorized { needsSetupAgain = true }
        phase = .failed(watchError?.errorDescription ?? error.localizedDescription)
        play(.failure)
    }

    private func currentClient() throws -> CantripWatchClient {
        if let client { return client }
        let made = try CantripWatchClient.current()
        client = made
        return made
    }

    // MARK: App lifecycle

    func scenePhaseChanged(_ scenePhase: ScenePhase) {
        Self.log.debug("scene phase \(String(describing: scenePhase), privacy: .public), listen request \(WatchListenRequest.shared.pending)")
        switch scenePhase {
        case .background:
            isActive = false
            // Closing the app stops recording, speech, duplex stream and waiting; a pending turn resumes on return.
            duplex.stop()
            isDuplexLive = false
            recorder.cancel()
            speaker.stop()
            turnTask?.cancel()
            turnTask = nil
            turnGeneration += 1
            if pendingTurn == nil, phase == .listening || phase == .sending { phase = .ready }
        case .active:
            isActive = true
            configuration = WatchSettings.configuration
            resumePendingTurn()
            refreshConfigIfStale()
            consumeListenRequest()
            #if DEBUG
            if WatchQA.current?.autoStart == true, !qaStarted {
                qaStarted = true
                micTapped()
            }
            #endif
        default:
            break
        }
    }

    /// "Talk to Cantrip" (the Action button, Siri, Shortcuts) asked to listen: once the app is in
    /// front, start a duplex session (falling back to turn-based if Studio is offline). If a live
    /// duplex session is already active, keep it focused instead of restarting it.
    func consumeListenRequest() {
        guard isActive, WatchListenRequest.shared.take() else { return }
        Self.log.info("Talk to Cantrip: set up \(self.isSetUp), duplex \(self.isDuplexLive), phase \(self.phase.title, privacy: .public)")
        guard isSetUp, !isDuplexLive, phase.listenRequestStartsTurn else { return }
        micTapped()
    }

    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "CantripWatch", category: "voice")

    private func resumePendingTurn() {
        guard turnTask == nil, let pending = pendingTurn else { return }
        guard Date().timeIntervalSince(pending.startedAt) < Self.answerLimit else {
            pendingTurn = nil
            fail(CantripWatchError.timedOut)
            return
        }
        phase = .thinking
        startTask { [weak self] generation in
            guard let self else { return }
            do {
                try await self.follow(pending.turn, startedAt: pending.startedAt, client: try self.currentClient())
            } catch is CancellationError {
            } catch where self.turnGeneration == generation {
                self.pendingTurn = nil
                self.fail(error)
            } catch {}
        }
    }

    /// Picks up a changed internet route while the Mac is reachable.
    private func refreshConfigIfStale() {
        guard isSetUp, lastConfigRefresh.map({ Date().timeIntervalSince($0) > 300 }) ?? true,
              let client = try? currentClient() else { return }
        lastConfigRefresh = Date()
        Task { [weak self] in
            _ = try? await client.refreshConfig()
            self?.configuration = WatchSettings.configuration
        }
    }

    // MARK: Setup

    func setUp() {
        guard !isSettingUp else { return }
        isSettingUp = true
        setupError = nil
        Task {
            defer { isSettingUp = false }
            do {
                let signer = try WatchDeviceKey.loadOrCreate()
                let configuration = try await WatchPhoneLink.shared.register(
                    publicKey: signer.publicKeyBase64, name: WKInterfaceDevice.current().name
                )
                WatchSettings.save(configuration)
                self.configuration = WatchSettings.configuration
                client = nil
                lastConfigRefresh = nil
                needsSetupAgain = false
                transcript = nil
                reply = nil
                phase = .ready
                play(.success)
            } catch {
                setupError = (error as? CantripWatchError)?.errorDescription ?? error.localizedDescription
                play(.failure)
            }
        }
    }

    /// Forgets the Mac on this watch. The Mac keeps the device until it's removed in Cantrip there.
    func forget() {
        duplex.stop()
        isDuplexLive = false
        recorder.cancel()
        speaker.stop()
        turnTask?.cancel()
        turnTask = nil
        pendingTurn = nil
        WatchSettings.clear()
        client = nil
        configuration = WatchSettings.configuration
        transcript = nil
        reply = nil
        needsSetupAgain = false
        phase = .ready
    }

    private func play(_ haptic: WKHapticType) {
        WKInterfaceDevice.current().play(haptic)
    }
}
