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
    @Published private(set) var isDuplexConnecting = false
    @Published private(set) var duplexModelName: String?
    @Published private(set) var duplexAECActive = false
    @Published private(set) var duplexMuted = false
    @Published private(set) var duplexDelegation: String?
    @Published private(set) var duplexReady = false
    @Published private(set) var duplexFallbackReason: String?
    @Published private(set) var duplexCheckStatusText: String?
    @Published private(set) var workingTabCount: Int = 0
    @Published private(set) var totalTabCount: Int = 0
    @Published private(set) var mascotProfile: CantripHostMascotProfile = WatchSettings.cachedMascotProfile
    @Published private(set) var mascotCatalog: [CantripHostMascotSummary] = WatchSettings.cachedMascotCatalog
    @Published private(set) var activeMascotSprite: CantripDecodedSpriteMascot?
    /// Live declarative Watch Surfaces (approvals, ask_user choices, weather, places, cards, micro-spaces).
    @Published private(set) var surfaces: [WatchSurface] = []
    @Published private(set) var busySurfaceIDs: Set<String> = []
    /// Non-blocking Goal Decision Queue items awaiting a 1-tap choice.
    @Published private(set) var pendingDecisions: [WatchPendingDecision] = []
    @Published private(set) var busyDecisionIDs: Set<String> = []
    @Published private(set) var surfaceFeedback: String?
    @Published private(set) var isCelebrating = false
    /// Incremented whenever a surface is newly presented or re-pushed so WatchActiveFaceView scrolls to it.
    @Published private(set) var surfacePresentationToken: Int = 0
    /// When true, Watch Face Mode displays Active Card / Voice mode even while idle so pinned/arrived
    /// surfaces remain visible until dismissed or returned to the clock.
    @Published var isCardModeExpanded = false
    @Published var speakReplies: Bool {
        didSet { WatchSettings.speakReplies = speakReplies }
    }
    @Published var faceModeEnabled: Bool {
        didSet { WatchSettings.faceModeEnabled = faceModeEnabled }
    }
    @Published var pendantAlwaysOnEnabled: Bool {
        didSet { WatchSettings.pendantAlwaysOnEnabled = pendantAlwaysOnEnabled }
    }

    var mascotName: String {
        CantripHostMascotProfile.sanitizeName(mascotProfile.name)
    }

    var activeMascotSummary: CantripHostMascotSummary? {
        if let match = mascotCatalog.first(where: { $0.id == mascotProfile.activeMascotID }) {
            return match
        }
        return mascotProfile.activeMascotID == "luma" ? .lumaSummary : nil
    }

    var hasPendingApproval: Bool {
        surfaces.contains(where: \.isPendingApprovalOrQuestion) || !pendingDecisions.isEmpty
    }

    var hasActiveSurfaces: Bool {
        surfaces.contains(where: \.isActive) || !pendingDecisions.isEmpty
    }

    var mascotMood: WatchMascotMood {
        WatchMascotMood.resolve(
            phase: phase,
            hasPendingApproval: hasPendingApproval,
            isCelebrating: isCelebrating
        )
    }

    func faceDisplayState(isLuminanceReduced: Bool) -> WatchFaceDisplayState {
        WatchFaceDisplayState.resolve(
            isLuminanceReduced: isLuminanceReduced,
            isDuplexLive: isDuplexLive,
            isDuplexConnecting: isDuplexConnecting,
            phase: phase,
            hasPendingApproval: hasPendingApproval,
            hasExpandedSurface: isCardModeExpanded,
            hasActiveSurfaces: !surfaces.isEmpty
        )
    }

    func dismissFallbackBanner() {
        duplexFallbackReason = nil
    }

    func openCardMode() {
        guard !surfaces.isEmpty || reply != nil || transcript != nil else { return }
        isCardModeExpanded = true
        play(.click)
    }

    func returnToClockFace() {
        guard !hasPendingApproval else { return }
        if isDuplexLive || isDuplexConnecting {
            stopDuplex()
        }
        isCardModeExpanded = false
        play(.click)
    }

    func checkDuplexStatusNow() async {
        guard isSetUp, let client = try? currentClient() else { return }
        duplexCheckStatusText = "Checking Familiar duplex…"
        do {
            let status = try await client.duplexStatus(refresh: true)
            duplexReady = status.enabled && status.reachable && !status.fallbackToOnDevice
            duplexModelName = status.model
            if duplexReady {
                duplexFallbackReason = nil
                let model = status.model ?? "Familiar Duplex"
                let ms = status.latencyMs.map { " (\($0) ms)" } ?? ""
                duplexCheckStatusText = "Ready · \(model)\(ms)"
            } else {
                duplexCheckStatusText = status.reason ?? "Studio duplex offline"
            }
        } catch {
            duplexReady = false
            duplexCheckStatusText = (error as? CantripWatchError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// How long a turn may take before the watch stops waiting.
    static let answerLimit: TimeInterval = 600

    let duplex = WatchDuplexController()
    private let recorder = WatchRecorder()
    private let speaker = WatchSpeaker()
    private var client: CantripWatchClient?
    private var turnTask: Task<Void, Never>?
    private var surfacePollTask: Task<Void, Never>?
    private var turnGeneration = 0
    /// The turn being answered, picked up again if the app was closed while waiting.
    private var pendingTurn: (turn: CantripVoiceTurn, startedAt: Date)?
    private var lastConfigRefresh: Date?
    private var lastLocationPing: (at: Date, latitude: Double, longitude: Double, precise: Bool)?
    private var isActive = false
    private var duplexCancellables: Set<AnyCancellable> = []
    private var knownApprovalIDs: Set<String> = []
    private var presentedTurnSurfaceKeys: Set<String> = []
    #if DEBUG
    private var qaStarted = false
    #endif

    init() {
        configuration = WatchSettings.configuration
        speakReplies = WatchSettings.speakReplies
        faceModeEnabled = WatchSettings.faceModeEnabled
        pendantAlwaysOnEnabled = WatchSettings.pendantAlwaysOnEnabled
        restoreCachedMascotSprite()
        recorder.onLevel = { [weak self] level in self?.level = level }
        WatchLocationSharing.shared.onFixUpdated = { [weak self] location in
            self?.pushLocationIfNeeded(location)
        }
        observeDuplex()
        #if DEBUG
        applyQAFixturesIfNeeded()
        #endif
    }

    private func restoreCachedMascotSprite() {
        let activeID = mascotProfile.activeMascotID
        if let payload = WatchSettings.loadMascotPackPayload(id: activeID),
           let decoded = CantripDecodedSpriteMascot(payload: payload) {
            activeMascotSprite = decoded
        } else {
            activeMascotSprite = nil
        }
    }

    /// Hot-syncs mascot name, active mascot ID, and any newly generated host packs over Tailscale
    /// or the Watch `:8799` Funnel LTE route without requiring an app reinstall.
    func syncMascotsNow(force: Bool = false) async {
        guard isSetUp, let client = try? currentClient() else { return }
        do {
            let snapshot = try await client.fetchMascotCatalog()
            applyHostMascotCatalog(snapshot)
            if force || activeMascotSummary?.isSprite == true {
                await loadActiveMascotSpriteIfNeeded(client: client)
            }
        } catch {
            // Keep cached mascot rendered cleanly when offline
        }
    }

    /// Switches active mascot from Watch Settings and syncs back to the Mac host.
    func selectMascot(_ id: String) {
        let updated = CantripHostMascotProfile(
            name: mascotProfile.name,
            activeMascotID: id,
            updatedAt: Date().timeIntervalSince1970,
            revision: mascotProfile.revision
        )
        mascotProfile = updated
        WatchSettings.cachedMascotProfile = updated
        if let outfit = WatchMascotOutfit(rawValue: id) {
            UserDefaults.standard.set(outfit.rawValue, forKey: WatchMascotOutfit.storageKey)
        }
        restoreCachedMascotSprite()
        Task { [weak self] in
            guard let self, let client = try? self.currentClient() else { return }
            if let snapshot = try? await client.updateMascotProfile(activeMascotID: id) {
                self.applyHostMascotCatalog(snapshot)
                await self.loadActiveMascotSpriteIfNeeded(client: client)
            }
        }
    }

    private func applyHostMascotCatalog(_ snapshot: CantripHostMascotCatalog) {
        mascotProfile = snapshot.profile
        mascotCatalog = snapshot.packs.isEmpty ? [.lumaSummary] : snapshot.packs
        WatchSettings.cachedMascotProfile = snapshot.profile
        WatchSettings.cachedMascotCatalog = mascotCatalog
        WatchSettings.cachedMascotCatalogRevision = snapshot.catalogRevision
        if let outfit = WatchMascotOutfit(rawValue: snapshot.profile.activeMascotID) {
            UserDefaults.standard.set(outfit.rawValue, forKey: WatchMascotOutfit.storageKey)
        }
        restoreCachedMascotSprite()
    }

    private func loadActiveMascotSpriteIfNeeded(client: CantripWatchClient) async {
        guard let summary = activeMascotSummary, summary.isSprite else {
            activeMascotSprite = nil
            return
        }
        if let cached = activeMascotSprite, cached.id == summary.id, cached.revision == summary.revision {
            return
        }
        if let payload = try? await client.fetchMascotPack(id: summary.id, revision: summary.revision, maxDim: 420),
           let decoded = CantripDecodedSpriteMascot(payload: payload) {
            WatchSettings.saveMascotPackPayload(payload)
            if mascotProfile.activeMascotID == summary.id {
                activeMascotSprite = decoded
            }
        }
    }

    func setClientForTests(_ testClient: CantripWatchClient?) {
        client = testClient
    }

    var isSetUp: Bool { configuration != nil }

    private func observeDuplex() {
        duplex.onSurfaceUpsert = { [weak self] surface in
            self?.upsertSurface(surface, notifyIfNewApproval: true, origin: .livePush)
        }
        duplex.onSurfaceState = { [weak self] surfaceID, status, detail in
            self?.applySurfaceState(surfaceID: surfaceID, status: status, detail: detail)
        }
        duplex.onSurfaceRemove = { [weak self] surfaceID, _ in
            self?.surfaces.removeAll { $0.id == surfaceID }
        }

        duplex.$mode.sink { [weak self] mode in
            guard let self else { return }
            switch mode {
            case .connecting:
                self.isDuplexConnecting = true
            case .live(let model):
                self.isDuplexConnecting = false
                self.isDuplexLive = true
                self.duplexReady = true
                self.duplexFallbackReason = nil
                self.duplexModelName = model
                self.syncPhaseFromDuplex(self.duplex.assistantState)
            case .fallback(let reason):
                let wasLive = self.isDuplexLive
                self.isDuplexConnecting = false
                self.isDuplexLive = false
                self.duplexDelegation = nil
                self.duplexFallbackReason = reason
                if wasLive && self.pendingTurn == nil {
                    self.phase = .ready
                }
            case .idle:
                let wasLive = self.isDuplexLive
                self.isDuplexConnecting = false
                self.isDuplexLive = false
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

    /// Tries Familiar's Option 2 local full-duplex voice first; only falls back to legacy
    /// turn-based `/api/v1/voice/turns` as a last resort when Studio duplex is genuinely
    /// unreachable, and always surfaces/logs the exact fallback reason so failures never hide.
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
            var fallbackReason: String?
            let startedDuplex = await duplex.start(client: client) { [weak self] reason in
                fellBack = true
                fallbackReason = reason
                guard let self else { return }
                self.duplexFallbackReason = reason
                if self.isDuplexLive {
                    self.isDuplexLive = false
                    self.phase = .ready
                }
            }
            if startedDuplex {
                duplexFallbackReason = nil
                duplexReady = true
                // Avoid playing WKHapticType.start AFTER AVAudioEngine is live — its system sound
                // triggers watchOS AVAudioEngineConfigurationChange restarts right as speech begins.
                return
            }
            if let reason = fallbackReason {
                duplexFallbackReason = reason
                Self.log.notice("Familiar duplex unavailable; falling back to /api/v1/voice/turns: \(reason, privacy: .public)")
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
            WatchLocationSharing.shared.warmIfEnabled()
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
            let location = await WatchLocationSharing.provider()
            let turn = try await client.startTurn(audio: audio, contentType: contentType, location: location)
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
        if !turn.surfaces.isEmpty {
            if presentedTurnSurfaceKeys.count > 64 {
                presentedTurnSurfaceKeys.removeAll(keepingCapacity: true)
            }
            for surface in turn.surfaces {
                let key = "\(turn.id):\(surface.id)"
                let isFirstForTurn = presentedTurnSurfaceKeys.insert(key).inserted
                upsertSurface(
                    surface,
                    notifyIfNewApproval: true,
                    origin: isFirstForTurn ? .livePush : .localMutation
                )
            }
        }
        if !turn.isFinished, phase == .sending { phase = .thinking }
    }

    private func deliver(_ turn: CantripVoiceTurn) {
        play(.notification)
        triggerCelebration()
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

    // MARK: Interactive Watch Surfaces

    enum SurfaceUpdateOrigin {
        /// Live push from `/api/v1/voice/duplex` WebSocket or first surface delivery for a voice turn.
        case livePush
        /// Periodic background sync from `GET /api/v1/voice/surfaces`.
        case backgroundSync
        /// Local control mutation response, rollback, or duplicate poll tick within the same turn.
        case localMutation
    }

    func upsertSurface(
        _ surface: WatchSurface,
        notifyIfNewApproval: Bool = false,
        origin: SurfaceUpdateOrigin = .livePush
    ) {
        if notifyIfNewApproval, !isDuplexLive, surface.isPendingApprovalOrQuestion, knownApprovalIDs.insert(surface.id).inserted {
            play(.notification)
        }
        let existingIndex = surfaces.firstIndex(where: { $0.id == surface.id })
        let previous = existingIndex.map { surfaces[$0] }
        if let index = existingIndex {
            surfaces[index] = surface
        } else {
            surfaces.insert(surface, at: 0)
        }
        sortSurfaces()

        let isNew = previous == nil
        let updatedTimestampChanged: Bool = {
            guard let previous,
                  let nextUpdated = surface.updatedAt, !nextUpdated.isEmpty else { return false }
            return nextUpdated != previous.updatedAt
        }()
        let voiceActive = isDuplexLive || phase != .ready
        let eligible = surface.isPendingApprovalOrQuestion || (surface.isActive && voiceActive)
        let shouldExpand: Bool
        switch origin {
        case .livePush:
            shouldExpand = eligible
        case .backgroundSync:
            shouldExpand = eligible && (isNew || updatedTimestampChanged)
        case .localMutation:
            shouldExpand = false
        }
        if shouldExpand {
            isCardModeExpanded = true
            surfacePresentationToken &+= 1
        }
    }

    func applySurfaceState(surfaceID: String, status: String, detail: String?) {
        guard let index = surfaces.firstIndex(where: { $0.id == surfaceID }) else { return }
        surfaces[index].applyResolvedStatus(status, detail: detail)
        sortSurfaces()
        scheduleAutoReturnToClockIfIdle()
    }

    func resolveDecision(id: String, optionID: String) {
        guard !busyDecisionIDs.contains(id), isSetUp, let client = try? currentClient() else { return }
        busyDecisionIDs.insert(id)
        Task {
            defer { busyDecisionIDs.remove(id) }
            do {
                let response = try await client.resolveDecision(id: id, optionID: optionID)
                if let remaining = response.decisions {
                    pendingDecisions = remaining
                } else {
                    pendingDecisions.removeAll { $0.id == id }
                }
                WKInterfaceDevice.current().play(.success)
                showFeedback("Decision sent")
                scheduleAutoReturnToClockIfIdle()
            } catch CantripWatchError.unauthorized {
                needsSetupAgain = true
            } catch {
                WKInterfaceDevice.current().play(.failure)
                showFeedback(error.localizedDescription)
            }
        }
    }

    func syncSurfaces() async {
        guard isSetUp, let client = try? currentClient() else { return }
        do {
            let response = try await client.fetchSurfaces()
            if let working = response.workingTabCount { workingTabCount = working }
            if let total = response.totalTabCount { totalTabCount = total }
            mergeFetchedSurfaces(response.surfaces)
            if let decisionResp = try? await client.fetchPendingDecisions() {
                let hadPending = !pendingDecisions.isEmpty
                pendingDecisions = decisionResp.decisions
                if !decisionResp.decisions.isEmpty, !hadPending {
                    isCardModeExpanded = true
                    WKInterfaceDevice.current().play(.notification)
                }
            }
        } catch CantripWatchError.unauthorized {
            needsSetupAgain = true
        } catch {
            // Silent retry on transient network drops while active.
        }
    }

    private func mergeFetchedSurfaces(_ fetched: [WatchSurface]) {
        guard !fetched.isEmpty else {
            // If host reports zero active approvals, expire/resolve any stale local active approvals.
            for idx in surfaces.indices where surfaces[idx].isPendingApprovalOrQuestion {
                surfaces[idx].applyResolvedStatus("resolved", detail: "Resolved on another device")
            }
            sortSurfaces()
            return
        }
        let fetchedIDs = Set(fetched.map(\.id))
        for idx in surfaces.indices where surfaces[idx].isPendingApprovalOrQuestion && !fetchedIDs.contains(surfaces[idx].id) {
            surfaces[idx].applyResolvedStatus("resolved", detail: "Resolved on another device")
        }
        for surface in fetched {
            upsertSurface(surface, notifyIfNewApproval: true, origin: .backgroundSync)
        }
    }

    func approveInput(requestID: String) {
        respondToInput(requestID: requestID, decision: "approve", text: nil)
    }

    func denyInput(requestID: String) {
        respondToInput(requestID: requestID, decision: "deny", text: nil)
    }

    func selectChoice(surfaceID: String, optionID: String, requestID: String?) {
        guard !busySurfaceIDs.contains(surfaceID) else { return }
        if let requestID {
            let label = surfaces
                .first(where: { $0.id == surfaceID })?
                .blocks
                .compactMap(\.options)
                .flatMap { $0 }
                .first(where: { $0.id == optionID })?
                .label
            guard let label else { return }
            respondToInput(requestID: requestID, decision: "submit", text: label, surfaceIDOverride: surfaceID)
            return
        }
        invokeAction(surfaceID: surfaceID, actionID: optionID)
    }

    func toggleControl(surfaceID: String, actionID: String, stateKey: String, isOn: Bool) {
        guard !busySurfaceIDs.contains(surfaceID),
              let idx = surfaces.firstIndex(where: { $0.id == surfaceID }) else { return }
        let previous = surfaces[idx]
        play(.click)
        var state = surfaces[idx].state ?? [:]
        state[stateKey] = .bool(isOn)
        surfaces[idx].state = state
        for bIdx in surfaces[idx].blocks.indices {
            if surfaces[idx].blocks[bIdx].stateKey == stateKey {
                surfaces[idx].blocks[bIdx].isOn = isOn
            }
            if var items = surfaces[idx].blocks[bIdx].checklistItems {
                for i in items.indices where items[i].stateKey == stateKey {
                    items[i].checked = isOn
                }
                surfaces[idx].blocks[bIdx].checklistItems = items
            }
        }
        busySurfaceIDs.insert(surfaceID)
        Task {
            defer { self.busySurfaceIDs.remove(surfaceID) }
            do {
                let client = try self.currentClient()
                let response = try await client.invokeSurfaceAction(
                    surfaceID: surfaceID, actionID: actionID, stateKey: stateKey, value: .bool(isOn)
                )
                if let updated = response.surface { self.upsertSurface(updated, origin: .localMutation) }
                if let msg = response.message { self.showFeedback(msg) }
                if let turn = response.turn { self.followActionTurn(turn, client: client) }
            } catch {
                self.upsertSurface(previous, origin: .localMutation)
                self.showFeedback((error as? CantripWatchError)?.errorDescription ?? error.localizedDescription)
                self.play(.failure)
            }
        }
    }

    func stepControl(surfaceID: String, actionID: String, stateKey: String, value: Double) {
        guard !busySurfaceIDs.contains(surfaceID),
              let idx = surfaces.firstIndex(where: { $0.id == surfaceID }) else { return }
        let previous = surfaces[idx]
        play(.click)
        var state = surfaces[idx].state ?? [:]
        state[stateKey] = .number(value)
        surfaces[idx].state = state
        for bIdx in surfaces[idx].blocks.indices where surfaces[idx].blocks[bIdx].stateKey == stateKey {
            surfaces[idx].blocks[bIdx].numericValue = value
        }
        busySurfaceIDs.insert(surfaceID)
        Task {
            defer { self.busySurfaceIDs.remove(surfaceID) }
            do {
                let client = try self.currentClient()
                let response = try await client.invokeSurfaceAction(
                    surfaceID: surfaceID, actionID: actionID, stateKey: stateKey, value: .number(value)
                )
                if let updated = response.surface { self.upsertSurface(updated, origin: .localMutation) }
                if let msg = response.message { self.showFeedback(msg) }
                if let turn = response.turn { self.followActionTurn(turn, client: client) }
            } catch {
                self.upsertSurface(previous, origin: .localMutation)
                self.showFeedback((error as? CantripWatchError)?.errorDescription ?? error.localizedDescription)
                self.play(.failure)
            }
        }
    }

    func invokeAction(surfaceID: String, actionID: String) {
        guard !busySurfaceIDs.contains(surfaceID) else { return }
        play(.click)
        busySurfaceIDs.insert(surfaceID)
        Task {
            defer { self.busySurfaceIDs.remove(surfaceID) }
            do {
                let client = try self.currentClient()
                let response = try await client.invokeSurfaceAction(surfaceID: surfaceID, actionID: actionID)
                if response.status == "dismissed" {
                    self.surfaces.removeAll { $0.id == surfaceID }
                    return
                }
                if let updated = response.surface { self.upsertSurface(updated, origin: .localMutation) }
                if let msg = response.message { self.showFeedback(msg) }
                if let turn = response.turn { self.followActionTurn(turn, client: client) }
            } catch {
                self.showFeedback((error as? CantripWatchError)?.errorDescription ?? error.localizedDescription)
                self.play(.failure)
            }
        }
    }

    func dismissSurface(surfaceID: String) {
        play(.click)
        surfaces.removeAll { $0.id == surfaceID }
        if surfaces.isEmpty && !isDuplexLive && phase == .ready {
            isCardModeExpanded = false
        }
        Task {
            guard let client = try? self.currentClient() else { return }
            _ = try? await client.invokeSurfaceAction(surfaceID: surfaceID, actionID: "dismiss")
        }
    }

    private func scheduleAutoReturnToClockIfIdle() {
        guard faceModeEnabled, !hasPendingApproval, !isDuplexLive, phase == .ready else { return }
        // If no active surfaces remain after an approval/question resolves, glide smoothly back to the clock.
        guard !hasActiveSurfaces else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.6))
            guard let self, !self.hasPendingApproval, !self.hasActiveSurfaces,
                  !self.isDuplexLive, self.phase == .ready else { return }
            self.isCardModeExpanded = false
        }
    }

    private func respondToInput(requestID: String, decision: String, text: String?, surfaceIDOverride: String? = nil) {
        let surfaceID = surfaceIDOverride ?? "input-\(requestID)"
        guard !busySurfaceIDs.contains(surfaceID) else { return }
        if let existing = surfaces.first(where: { $0.id == surfaceID }), !existing.isActive {
            return
        }
        busySurfaceIDs.insert(surfaceID)
        Task {
            defer { self.busySurfaceIDs.remove(surfaceID) }
            do {
                let client = try self.currentClient()
                let result = try await client.respondToInput(requestID: requestID, decision: decision, text: text)
                let resolvedStatus = result.status ?? (decision == "approve" ? "approved" : (decision == "deny" ? "denied" : "submitted"))
                self.applySurfaceState(surfaceID: surfaceID, status: resolvedStatus, detail: text)
                if decision == "approve" || decision == "submit" {
                    self.play(.success)
                    self.triggerCelebration()
                } else {
                    self.play(.directionDown)
                }
                self.showFeedback(resolvedStatus.capitalized)
            } catch CantripWatchError.server(409, let message) {
                self.applySurfaceState(surfaceID: surfaceID, status: "expired", detail: message ?? "Already resolved")
                self.showFeedback(message ?? "Already resolved")
                self.play(.failure)
            } catch {
                if (error as? CantripWatchError) == .unauthorized { self.needsSetupAgain = true }
                self.showFeedback((error as? CantripWatchError)?.errorDescription ?? error.localizedDescription)
                self.play(.failure)
            }
        }
    }

    private func followActionTurn(_ turn: CantripVoiceTurn, client: CantripWatchClient) {
        guard !isDuplexLive else { return }
        startTask { [weak self] generation in
            guard let self else { return }
            do {
                try await self.follow(turn, startedAt: Date(), client: client)
            } catch is CancellationError {
            } catch where self.turnGeneration == generation {
                self.fail(error)
            } catch {}
        }
    }

    private func sortSurfaces() {
        surfaces.sort { lhs, rhs in
            let lPending = lhs.isPendingApprovalOrQuestion
            let rPending = rhs.isPendingApprovalOrQuestion
            if lPending != rPending { return lPending }
            if lhs.isActive != rhs.isActive { return lhs.isActive }
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return (lhs.updatedAt ?? "") > (rhs.updatedAt ?? "")
        }
        if surfaces.count > 10 {
            surfaces = Array(surfaces.prefix(10))
        }
    }

    private func triggerCelebration() {
        isCelebrating = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            self?.isCelebrating = false
        }
    }

    private func showFeedback(_ text: String) {
        surfaceFeedback = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            if self?.surfaceFeedback == text { self?.surfaceFeedback = nil }
        }
    }

    private func startSurfacePollingIfNeeded() {
        surfacePollTask?.cancel()
        #if DEBUG
        if WatchQA.current?.surfaces.isEmpty == false { return }
        #endif
        guard isSetUp else { return }
        surfacePollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isActive else { return }
                await self.syncSurfaces()
                let interval: UInt64 = self.hasPendingApproval ? 2_500_000_000 : 5_000_000_000
                try? await Task.sleep(nanoseconds: interval)
            }
        }
    }

    #if DEBUG
    private func applyQAFixturesIfNeeded() {
        guard let qa = WatchQA.current else { return }
        if let face = qa.faceMode { faceModeEnabled = face }
        if let pendant = qa.pendantAlwaysOn { pendantAlwaysOnEnabled = pendant }
        if let working = qa.workingTabCount { workingTabCount = working }
        if let total = qa.totalTabCount { totalTabCount = total }
        if let ready = qa.duplexReady { duplexReady = ready }
        if let fallback = qa.fallbackReason { duplexFallbackReason = fallback }
        if let qaPack = qa.mascotPack {
            mascotCatalog = [qaPack, .lumaSummary]
            mascotProfile = CantripHostMascotProfile(
                name: qa.mascotName ?? qaPack.title,
                activeMascotID: qa.activeMascotID ?? qaPack.id,
                updatedAt: Date().timeIntervalSince1970,
                revision: qaPack.revision
            )
        } else if qa.mascotName != nil || qa.activeMascotID != nil {
            mascotProfile = CantripHostMascotProfile(
                name: qa.mascotName ?? mascotProfile.name,
                activeMascotID: qa.activeMascotID ?? mascotProfile.activeMascotID,
                updatedAt: Date().timeIntervalSince1970,
                revision: mascotProfile.revision
            )
            if let activeID = qa.activeMascotID, let outfit = WatchMascotOutfit(rawValue: activeID) {
                UserDefaults.standard.set(outfit.rawValue, forKey: WatchMascotOutfit.storageKey)
            }
        }
        if !qa.surfaces.isEmpty {
            surfaces = qa.surfaces
            sortSurfaces()
            if qa.dockHint == nil && !qa.luminanceReduced {
                isCardModeExpanded = true
            }
        }
        if let t = qa.transcript { transcript = t }
        if let r = qa.reply { reply = r }
        if qa.duplexLive {
            isDuplexLive = true
            duplexReady = true
            duplexAECActive = true
            duplexMuted = qa.duplexMuted
        }
        if let rawPhase = qa.phase {
            switch rawPhase {
            case "listening": phase = .listening; level = 0.55
            case "thinking": phase = .thinking
            case "speaking": phase = .speaking; level = 0.65
            case "failed": phase = .failed("Connection lost")
            default: phase = .ready
            }
        }
    }
    #endif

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

    /// Live full-duplex voice relies on `UIBackgroundModes: [audio]` so conversations stay active
    /// while the Watch dims off-wrist (e.g., worn as a pendant). Never tear down duplex on background.
    static func shouldKeepDuplexAliveInBackground(isDuplexLive: Bool, isDuplexConnecting: Bool) -> Bool {
        isDuplexLive || isDuplexConnecting
    }

    func scenePhaseChanged(_ scenePhase: ScenePhase) {
        Self.log.debug("scene phase \(String(describing: scenePhase), privacy: .public), listen request \(WatchListenRequest.shared.pending)")
        switch scenePhase {
        case .background:
            isActive = false
            surfacePollTask?.cancel()
            surfacePollTask = nil
            // Keep active full-duplex audio sessions alive while dimmed/off-wrist (pendant wear).
            if Self.shouldKeepDuplexAliveInBackground(isDuplexLive: isDuplexLive, isDuplexConnecting: isDuplexConnecting) {
                Self.log.info("Keeping active duplex voice session alive while backgrounded/dimmed")
                return
            }
            // Closing the app while idle stops legacy recording/speech; a pending turn resumes on return.
            duplex.stop()
            isDuplexLive = false
            recorder.cancel()
            speaker.stop()
            turnTask?.cancel()
            turnTask = nil
            turnGeneration += 1
            if pendingTurn == nil, phase == .listening || phase == .sending { phase = .ready }
        case .inactive:
            // Display dimmed into Always-On Display (isLuminanceReduced): keep active duplex audio
            // and pending state intact; pause only non-essential background UI polling when idle.
            if !Self.shouldKeepDuplexAliveInBackground(isDuplexLive: isDuplexLive, isDuplexConnecting: isDuplexConnecting) {
                surfacePollTask?.cancel()
                surfacePollTask = nil
            }
        case .active:
            isActive = true
            configuration = WatchSettings.configuration
            if isDuplexLive {
                duplex.resumeAudioIfInterrupted()
            }
            WatchLocationSharing.shared.warmIfEnabled()
            Task { [weak self] in
                if let loc = await WatchLocationSharing.provider() {
                    self?.pushLocationIfNeeded(loc)
                }
            }
            resumePendingTurn()
            refreshConfigIfStale()
            startSurfacePollingIfNeeded()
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

    /// Picks up a changed internet route, active tab counts, and Familiar duplex readiness.
    private func refreshConfigIfStale() {
        #if DEBUG
        if WatchQA.current != nil { return }
        #endif
        guard isSetUp, lastConfigRefresh.map({ Date().timeIntervalSince($0) > 60 }) ?? true,
              let client = try? currentClient() else { return }
        lastConfigRefresh = Date()
        Task { [weak self] in
            if let config = try? await client.refreshConfig() {
                if let tabs = config.tabs {
                    self?.workingTabCount = tabs.working
                    self?.totalTabCount = tabs.total
                }
                if let duplex = config.duplex {
                    self?.duplexReady = duplex.enabled && duplex.reachable
                    if let model = duplex.model, !model.isEmpty {
                        self?.duplexModelName = model
                    }
                }
                if let mascot = config.mascot, let self {
                    let nameChanged = mascot.name != self.mascotProfile.name
                    let activeChanged = mascot.activeMascotID != self.mascotProfile.activeMascotID
                    let catalogChanged = mascot.catalogRevision != WatchSettings.cachedMascotCatalogRevision
                    if nameChanged || activeChanged || catalogChanged {
                        await self.syncMascotsNow(force: activeChanged)
                    }
                }
            }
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
        surfacePollTask?.cancel()
        surfacePollTask = nil
        isDuplexLive = false
        recorder.cancel()
        speaker.stop()
        turnTask?.cancel()
        turnTask = nil
        pendingTurn = nil
        WatchSettings.clear()
        WatchLocationSharing.shared.clearCache()
        lastLocationPing = nil
        client = nil
        configuration = WatchSettings.configuration
        transcript = nil
        reply = nil
        surfaces = []
        busySurfaceIDs = []
        knownApprovalIDs = []
        needsSetupAgain = false
        phase = .ready
    }

    /// Best-effort throttled location ping to `POST /api/v1/watch/location` on foreground or fresh
    /// fix, silently ignored on error so it never disrupts voice or UI.
    func pushLocationIfNeeded(_ location: CantripWatchLocation, minimumInterval: TimeInterval = 120, now: Date = Date()) {
        guard isSetUp, let client = try? currentClient() else { return }
        if let previous = lastLocationPing {
            let elapsed = now.timeIntervalSince(previous.at)
            let precisionUpgraded = !previous.precise && location.precise
            let moved = abs(previous.latitude - location.latitude) > 0.0005
                || abs(previous.longitude - location.longitude) > 0.0005
            if elapsed < minimumInterval && !precisionUpgraded && !moved {
                return
            }
        }
        lastLocationPing = (now, location.latitude, location.longitude, location.precise)
        Task {
            try? await client.sendLocation(location)
        }
    }

    private func play(_ haptic: WKHapticType) {
        WKInterfaceDevice.current().play(haptic)
    }
}
