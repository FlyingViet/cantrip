import CarPlay
import Combine
import CoreLocation
import Foundation
import MapKit
import UIKit

// MARK: - Testable Interface & Voice Seams

/// Thin protocol over `CPInterfaceController` so Familiar's CarPlay coordinator can be exercised
/// deterministically in unit tests without a physical head unit or CarPlay Simulator.
@MainActor
protocol FamiliarCarPlayInterface: AnyObject {
    var carTraitCollection: UITraitCollection { get }
    var rootTemplate: CPTemplate? { get }
    var topTemplate: CPTemplate? { get }
    var templates: [CPTemplate] { get }
    var presentedTemplate: CPTemplate? { get }
    var delegate: CPInterfaceControllerDelegate? { get set }

    func setRootTemplate(_ rootTemplate: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?)
    func pushTemplate(_ templateToPush: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?)
    func popTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?)
    func popToRootTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?)
    func presentTemplate(_ templateToPresent: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?)
    func dismissTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?)
}

@MainActor
final class LiveCarPlayInterface: FamiliarCarPlayInterface {
    private let controller: CPInterfaceController

    init(_ controller: CPInterfaceController) {
        self.controller = controller
    }

    var carTraitCollection: UITraitCollection { controller.carTraitCollection }
    var rootTemplate: CPTemplate? { controller.rootTemplate }
    var topTemplate: CPTemplate? { controller.topTemplate }
    var templates: [CPTemplate] { controller.templates }
    var presentedTemplate: CPTemplate? { controller.presentedTemplate }
    var delegate: CPInterfaceControllerDelegate? {
        get { controller.delegate }
        set { controller.delegate = newValue }
    }

    func setRootTemplate(_ rootTemplate: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.setRootTemplate(rootTemplate, animated: animated, completion: completion)
    }

    func pushTemplate(_ templateToPush: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.pushTemplate(templateToPush, animated: animated, completion: completion)
    }

    func popTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.popTemplate(animated: animated, completion: completion)
    }

    func popToRootTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.popToRootTemplate(animated: animated, completion: completion)
    }

    func presentTemplate(_ templateToPresent: CPTemplate, animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.presentTemplate(templateToPresent, animated: animated, completion: completion)
    }

    func dismissTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
        controller.dismissTemplate(animated: animated, completion: completion)
    }
}

/// Normalized CarPlay voice state emitted by the voice driver.
struct FamiliarCarPlayVoiceSnapshot: Equatable {
    var state: FamiliarCarPlayCopy.VoiceState
    var isAudioSessionActive: Bool
    var isMuted: Bool
    var isInterrupted: Bool
    var unavailableReason: FamiliarCarPlayCopy.UnavailableReason?
    var places: [FamiliarCarPlayCopy.PlacePin]

    static let idle = FamiliarCarPlayVoiceSnapshot(
        state: .paused,
        isAudioSessionActive: false,
        isMuted: false,
        isInterrupted: false,
        unavailableReason: nil,
        places: []
    )
}

/// Voice lifecycle boundary used by `FamiliarCarPlayCoordinator`.
@MainActor
protocol FamiliarCarPlayVoiceDriver: AnyObject {
    var snapshot: FamiliarCarPlayVoiceSnapshot { get }
    var onSnapshotChange: ((FamiliarCarPlayVoiceSnapshot) -> Void)? { get set }
    var isConfigured: Bool { get }

    func start() async
    func stop()
    func setMuted(_ muted: Bool)
    func toggleMute()
    func bargeIn()
    func sendPrompt(_ prompt: String)
}

/// Live CarPlay voice driver backed by `DuplexVoiceController` (with `displays: false` so the Mac
/// gives complete spoken answers instead of referring to an on-screen display) and `VoiceController`
/// on-device fallback.
@MainActor
final class LiveCarPlayVoiceDriver: FamiliarCarPlayVoiceDriver {
    let remote: CantripRemoteModel
    let duplex: DuplexVoiceController
    let fallbackVoice: VoiceController

    private(set) var snapshot: FamiliarCarPlayVoiceSnapshot = .idle
    var onSnapshotChange: ((FamiliarCarPlayVoiceSnapshot) -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private var lastSpokenMessageID: String?
    private var isActive = false
    private var isFallbackActive = false
    private var wasStreaming = false
    private var sessionGeneration: UInt64 = 0
    private let wsSession: URLSession
    private var pendingSocketTask: URLSessionWebSocketTask?
    private let baseStatusFetcher: ((CantripRemoteModel) async throws -> CantripDuplexVoiceStatus)?
    private let baseSocketConnector: ((URLRequest, String) async throws -> URLSessionWebSocketTask?)?

    var isConfigured: Bool { remote.isConfigured || duplex.webSocketRequestBuilder != nil }

    init(
        remote: CantripRemoteModel,
        duplex: DuplexVoiceController? = nil,
        fallbackVoice: VoiceController? = nil
    ) {
        self.remote = remote
        let resolvedDuplex = duplex ?? DuplexVoiceController()
        self.duplex = resolvedDuplex
        self.fallbackVoice = fallbackVoice ?? VoiceController()
        self.baseStatusFetcher = resolvedDuplex.statusFetcher
        self.baseSocketConnector = resolvedDuplex.socketConnector
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3_600
        self.wsSession = URLSession(
            configuration: config,
            delegate: CantripNoRedirectDelegate.shared,
            delegateQueue: nil
        )
        // CarPlay is voice-first: never request phone display walls ("the rest is on screen").
        self.duplex.onScreenEvent = nil
        observeState()
    }

    deinit {
        wsSession.invalidateAndCancel()
    }

    func start() async {
        guard remote.isConfigured || duplex.webSocketRequestBuilder != nil else {
            stop()
            publish(FamiliarCarPlayVoiceSnapshot(
                state: .unavailable,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: .unpaired,
                places: currentPlaces()
            ))
            return
        }

        sessionGeneration &+= 1
        let generation = sessionGeneration
        isActive = true
        isFallbackActive = false
        configureFallbackCallbacks()
        installCancellationGates(for: generation)
        publishState()

        await withTaskCancellationHandler {
            await duplex.start(remote: remote, systemHint: FamiliarCarPlayCopy.systemHint) { [weak self] in
                self?.activateOnDeviceFallback(for: generation)
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.stop()
            }
        }

        if !isActive || sessionGeneration != generation || Task.isCancelled {
            teardownAudioOnly()
            publishState()
            return
        }
        publishState()
    }

    func stop() {
        sessionGeneration &+= 1
        isActive = false
        isFallbackActive = false
        teardownAudioOnly()
        publish(FamiliarCarPlayVoiceSnapshot(
            state: .paused,
            isAudioSessionActive: false,
            isMuted: false,
            isInterrupted: false,
            unavailableReason: nil,
            places: currentPlaces()
        ))
    }

    private func teardownAudioOnly() {
        pendingSocketTask?.cancel(with: .goingAway, reason: nil)
        pendingSocketTask = nil
        duplex.stop()
        fallbackVoice.handsFree = false
        fallbackVoice.stopListening(finalize: false)
        fallbackVoice.stopSpeaking()
    }

    /// Wraps `DuplexVoiceController`'s pre-audio async boundaries (`statusFetcher` and `socketConnector`)
    /// so any `stop()`, background, or disconnect aborts with `CancellationError` BEFORE `audioEngine.start()`
    /// can ever execute.
    private func installCancellationGates(for generation: UInt64) {
        let baseStatus = baseStatusFetcher
        duplex.statusFetcher = { [weak self] remote in
            guard let self, self.isActive, self.sessionGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            let status: CantripDuplexVoiceStatus
            if let baseStatus {
                status = try await baseStatus(remote)
            } else {
                status = try await remote.fetchDuplexVoiceStatus(refresh: true)
            }
            guard self.isActive, self.sessionGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            return status
        }

        let baseConnector = baseSocketConnector
        duplex.socketConnector = { [weak self] request, startJSON in
            guard let self, self.isActive, self.sessionGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            let task: URLSessionWebSocketTask?
            if let baseConnector {
                task = try await baseConnector(request, startJSON)
            } else {
                let liveTask = self.wsSession.webSocketTask(with: request)
                self.pendingSocketTask = liveTask
                liveTask.resume()
                do {
                    try await liveTask.send(.string(startJSON))
                } catch {
                    if self.pendingSocketTask === liveTask { self.pendingSocketTask = nil }
                    liveTask.cancel(with: .goingAway, reason: nil)
                    throw error
                }
                if self.pendingSocketTask === liveTask { self.pendingSocketTask = nil }
                task = liveTask
            }
            guard self.isActive, self.sessionGeneration == generation, !Task.isCancelled else {
                task?.cancel(with: .goingAway, reason: nil)
                throw CancellationError()
            }
            return task
        }
    }

    func setMuted(_ muted: Bool) {
        guard isActive else { return }
        if duplex.mode.isLiveDuplex {
            if muted != duplex.isMuted {
                duplex.toggleMute()
            }
        } else if isFallbackActive {
            if muted {
                fallbackVoice.handsFree = false
                fallbackVoice.stopListening(finalize: false)
            } else {
                fallbackVoice.handsFree = true
                fallbackVoice.startListening()
            }
        }
        publishState()
    }

    func toggleMute() {
        guard isActive else { return }
        if duplex.mode.isLiveDuplex {
            duplex.toggleMute()
        } else if isFallbackActive {
            if fallbackVoice.isListening {
                fallbackVoice.handsFree = false
                fallbackVoice.stopListening(finalize: false)
            } else {
                fallbackVoice.handsFree = true
                fallbackVoice.startListening()
            }
        }
        publishState()
    }

    func bargeIn() {
        guard isActive else { return }
        if duplex.mode.isLiveDuplex {
            duplex.triggerBargeIn()
        } else if isFallbackActive {
            fallbackVoice.stopSpeaking()
            fallbackVoice.handsFree = true
            fallbackVoice.startListening()
        }
        publishState()
    }

    func sendPrompt(_ prompt: String) {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, remote.isConfigured else { return }
        if duplex.mode.isLiveDuplex {
            if duplex.isMuted { duplex.toggleMute() }
            duplex.say(cleaned)
            return
        }
        if isFallbackActive {
            fallbackVoice.stopSpeaking()
            fallbackVoice.stopListening(finalize: false)
        }
        let server = remote.selectedServerID
        Task { [weak self] in
            guard let self, self.remote.selectedServerID == server else { return }
            if !self.remote.isFamiliarSelected && !self.remote.isHomeSelected {
                await self.remote.selectFamiliar()
            }
            _ = await self.remote.send(
                cleaned,
                mode: .auto,
                sessionID: self.remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
            )
        }
    }

    // MARK: - Private wiring

    private func configureFallbackCallbacks() {
        lastSpokenMessageID = latestAssistantMessage()?.id
        let server = remote.selectedServerID
        fallbackVoice.onFinalTranscript = { [weak self] text in
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty, let self else { return }
            Task { [weak self] in
                guard let self, self.remote.selectedServerID == server else { return }
                if !self.remote.isFamiliarSelected && !self.remote.isHomeSelected {
                    await self.remote.selectFamiliar()
                }
                _ = await self.remote.send(
                    cleaned,
                    mode: .auto,
                    sessionID: self.remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
                )
            }
        }
    }

    private func activateOnDeviceFallback(for generation: UInt64) {
        guard isActive, sessionGeneration == generation, !Task.isCancelled else { return }
        isFallbackActive = true
        fallbackVoice.handsFree = true
        fallbackVoice.startListening()
        publishState()
    }

    private func observeState() {
        duplex.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.publishState() }
            }
            .store(in: &cancellables)

        fallbackVoice.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.publishState() }
            }
            .store(in: &cancellables)

        remote.$selectedSession
            .receive(on: RunLoop.main)
            .sink { [weak self] session in
                guard let self else { return }
                let streaming = session?.isStreaming == true
                if self.isActive, self.isFallbackActive, self.wasStreaming, !streaming {
                    self.speakLatestReplyIfNew()
                }
                self.wasStreaming = streaming
                self.publishState()
            }
            .store(in: &cancellables)
    }

    private func latestAssistantMessage() -> CantripRemoteMessage? {
        remote.selectedSession?.messages?.last(where: \.isAssistantReply)
    }

    private func speakLatestReplyIfNew() {
        guard let message = latestAssistantMessage(),
              message.id != lastSpokenMessageID else { return }
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        lastSpokenMessageID = message.id
        fallbackVoice.speak(text)
    }

    private func currentPlaces() -> [FamiliarCarPlayCopy.PlacePin] {
        FamiliarCarPlayCopy.extractPlaces(
            from: remote.selectedSession?.messages ?? [],
            maxCount: FamiliarCarPlayCoordinator.maxPointOfInterestCount
        )
    }

    private func publishState() {
        let places = currentPlaces()
        guard isConfigured else {
            publish(FamiliarCarPlayVoiceSnapshot(
                state: .unavailable,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: .unpaired,
                places: places
            ))
            return
        }

        guard isActive else {
            publish(FamiliarCarPlayVoiceSnapshot(
                state: .paused,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: nil,
                places: places
            ))
            return
        }

        if duplex.mode == .checking {
            publish(FamiliarCarPlayVoiceSnapshot(
                state: .thinking,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: nil,
                places: places
            ))
            return
        }

        if duplex.mode.isLiveDuplex {
            let state: FamiliarCarPlayCopy.VoiceState
            if duplex.isAudioInterrupted || duplex.isMuted {
                state = .paused
            } else {
                switch duplex.assistantState {
                case .listening: state = .listening
                case .thinking: state = .thinking
                case .speaking: state = .speaking
                }
            }
            publish(FamiliarCarPlayVoiceSnapshot(
                state: state,
                isAudioSessionActive: true,
                isMuted: duplex.isMuted,
                isInterrupted: duplex.isAudioInterrupted,
                unavailableReason: nil,
                places: places
            ))
            return
        }

        // On-device fallback mode.
        if !fallbackVoice.canAttemptListening, fallbackVoice.recognitionError != nil {
            publish(FamiliarCarPlayVoiceSnapshot(
                state: .unavailable,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: .microphoneDenied,
                places: places
            ))
            return
        }

        let state: FamiliarCarPlayCopy.VoiceState
        if fallbackVoice.isSpeaking {
            state = .speaking
        } else if remote.selectedSession?.isStreaming == true || fallbackVoice.isPreparingRecognition {
            state = .thinking
        } else if fallbackVoice.isListening {
            state = .listening
        } else {
            state = .paused
        }

        publish(FamiliarCarPlayVoiceSnapshot(
            state: state,
            isAudioSessionActive: fallbackVoice.isListening || fallbackVoice.isSpeaking,
            isMuted: !fallbackVoice.isListening && !fallbackVoice.isSpeaking,
            isInterrupted: false,
            unavailableReason: nil,
            places: places
        ))
    }

    private func publish(_ next: FamiliarCarPlayVoiceSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        onSnapshotChange?(next)
    }
}

// MARK: - CarPlay Voice-Based Conversational Coordinator

/// Drives Familiar's CarPlay template hierarchy and voice lifecycle strictly within Apple's
/// Voice-Based Conversational rules (iOS 26.4+):
/// - Root `CPVoiceControlTemplate` launching straight into voice (<= 5 states, <= 2 action buttons)
/// - Audio session active only while voice is active; recording paused when away from voice root
/// - Navigation stack depth strictly capped at 3 templates (root -> list -> info/POI)
/// - No transcript text walls, no message/email bodies, and no prompts to use an iPhone.
@MainActor
final class FamiliarCarPlayCoordinator: NSObject, CPInterfaceControllerDelegate, CPPointOfInterestTemplateDelegate {
    static let maxTemplateDepth = 3
    static let maxVoiceStates = 5
    static let maxActionButtons = 2
    static let maxBarButtons = 2
    static let maxPointOfInterestCount = 12
    static let maxInformationItems = 10
    static let maxInformationActions = 3

    private let voiceDriver: FamiliarCarPlayVoiceDriver
    private let services: FamiliarAppServices
    private let timers: FamiliarTimers
    private let supportsVoiceConversationOS: () -> Bool

    private var interface: FamiliarCarPlayInterface?
    private(set) var rootVoiceTemplate: CPVoiceControlTemplate?
    private(set) var activeState: FamiliarCarPlayCopy.VoiceState = .listening
    private(set) var isRootPresented = false
    private(set) var isVoiceRunning = false

    private var pendingState: FamiliarCarPlayCopy.VoiceState?
    private var pendingAutoStartOnRootPresent = false
    private var pendingVoicePromptOnRootAppear: String?
    private var pausedForChildTemplate = false
    private var userExplicitlyEnded = false
    private var startTask: Task<Void, Never>?
    private var displayedPlaces: [FamiliarCarPlayCopy.PlacePin] = []
    private var lastBarPlacesEmpty = true
    private var activePOITemplate: CPPointOfInterestTemplate?

    init(
        voiceDriver: FamiliarCarPlayVoiceDriver,
        services: FamiliarAppServices? = nil,
        timers: FamiliarTimers? = nil,
        supportsVoiceConversationOS: @escaping () -> Bool = {
            if #available(iOS 26.4, *) { return true }
            return false
        }
    ) {
        self.voiceDriver = voiceDriver
        self.services = services ?? .shared
        self.timers = timers ?? .shared
        self.supportsVoiceConversationOS = supportsVoiceConversationOS
        super.init()
    }

    // MARK: - Scene Lifecycle

    func connect(interface: FamiliarCarPlayInterface) {
        self.interface = interface
        interface.delegate = self
        isRootPresented = false
        pausedForChildTemplate = false
        userExplicitlyEnded = false

        services.onYieldCarPlayVoice = { [weak self] in
            self?.endVoiceSession(userInitiated: false)
        }
        voiceDriver.onSnapshotChange = { [weak self] snapshot in
            self?.handleVoiceSnapshot(snapshot)
        }

        let initialState: FamiliarCarPlayCopy.VoiceState
        let initialReason: FamiliarCarPlayCopy.UnavailableReason?
        if !supportsVoiceConversationOS() {
            initialState = .unavailable
            initialReason = .unsupportedOS
        } else if !voiceDriver.isConfigured {
            initialState = .unavailable
            initialReason = .unpaired
        } else {
            initialState = .listening
            initialReason = nil
        }

        let root = buildVoiceControlTemplate(
            initialState: initialState,
            unavailableReason: initialReason,
            traits: interface.carTraitCollection
        )
        rootVoiceTemplate = root
        activeState = initialState
        pendingState = nil
        pendingAutoStartOnRootPresent = (initialState != .unavailable)
        displayedPlaces = voiceDriver.snapshot.places
        updateRootNavigationButtons(for: root, traits: interface.carTraitCollection)

        interface.setRootTemplate(root, animated: false) { [weak self] success, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if success {
                    self.markRootPresented()
                } else {
                    self.handleRootPresentationFailed()
                }
            }
        }
    }

    func sceneDidEnterBackground() {
        // Tear down audio when the driver switches away from Familiar in CarPlay.
        pendingAutoStartOnRootPresent = false
        pendingVoicePromptOnRootAppear = nil
        endVoiceSession(userInitiated: false)
    }

    func disconnect() {
        pendingAutoStartOnRootPresent = false
        pendingVoicePromptOnRootAppear = nil
        startTask?.cancel()
        startTask = nil
        endVoiceSession(userInitiated: false)
        services.onYieldCarPlayVoice = nil
        services.finishCarPlayRefresh()
        voiceDriver.onSnapshotChange = nil
        interface?.delegate = nil
        interface = nil
        rootVoiceTemplate = nil
        activePOITemplate = nil
        isRootPresented = false
        pausedForChildTemplate = false
    }

    // MARK: - Voice Control Actions

    func beginVoiceSession(pendingPrompt: String? = nil) {
        pendingAutoStartOnRootPresent = false
        guard supportsVoiceConversationOS() else {
            transition(to: .unavailable)
            return
        }
        guard voiceDriver.isConfigured else {
            voiceDriver.stop()
            isVoiceRunning = false
            transition(to: .unavailable)
            return
        }

        userExplicitlyEnded = false
        pausedForChildTemplate = false
        isVoiceRunning = true
        services.claimVoice(for: .carPlay)
        transition(to: .thinking)

        startTask?.cancel()
        startTask = Task { [weak self] in
            guard let self else { return }
            await self.voiceDriver.start()
            guard !Task.isCancelled, self.isVoiceRunning, let pendingPrompt else { return }
            if self.voiceDriver.snapshot.isMuted {
                self.voiceDriver.setMuted(false)
            }
            self.voiceDriver.sendPrompt(pendingPrompt)
        }
    }

    func endVoiceSession(userInitiated: Bool) {
        pendingAutoStartOnRootPresent = false
        pendingVoicePromptOnRootAppear = nil
        startTask?.cancel()
        startTask = nil
        if userInitiated { userExplicitlyEnded = true }
        pausedForChildTemplate = false
        isVoiceRunning = false
        voiceDriver.stop()
        services.releaseVoice(for: .carPlay)
        if supportsVoiceConversationOS(), voiceDriver.isConfigured {
            transition(to: .paused)
        }
    }

    func handleMuteTapped() {
        guard isVoiceRunning else { return }
        voiceDriver.toggleMute()
    }

    func handleStopSpeakingTapped() {
        guard isVoiceRunning else { return }
        voiceDriver.bargeIn()
    }

    func handleTalkTapped() {
        if !isVoiceRunning {
            beginVoiceSession()
        } else if voiceDriver.snapshot.isMuted || voiceDriver.snapshot.isInterrupted {
            voiceDriver.toggleMute()
        }
    }

    func handleRetryTapped() {
        beginVoiceSession()
    }

    // MARK: - Navigation & Templates (max depth 3)

    /// Opens the Menu `CPListTemplate` (depth 2) with driving-safe voice shortcuts and glance rows.
    @discardableResult
    func openMenu() -> Bool {
        guard let interface else { return false }
        let list = buildMenuListTemplate(traits: interface.carTraitCollection)
        return pushTemplateSafe(list)
    }

    /// Opens verified place pins on a `CPPointOfInterestTemplate` (depth 2 from root, or depth 3 from Menu).
    @discardableResult
    func openPlaces() -> Bool {
        guard let interface else { return false }
        let places = Array(displayedPlaces.prefix(Self.maxPointOfInterestCount))
        guard !places.isEmpty else { return false }
        let template = buildPointOfInterestTemplate(places: places, traits: interface.carTraitCollection)
        activePOITemplate = template
        return pushTemplateSafe(template)
    }

    /// Opens a concise `CPInformationTemplate` (depth 3 from Menu) listing active timers.
    @discardableResult
    func openTimers() -> Bool {
        guard let interface else { return false }
        let template = buildTimersInformationTemplate()
        return pushTemplateSafe(template)
    }

    /// Pops back to the root `CPVoiceControlTemplate` and speaks/sends `prompt` aloud only once
    /// CarPlay confirms the root voice template has appeared (never activating mic on a child screen).
    func askByVoice(_ prompt: String) {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let interface else { return }
        if interface.topTemplate === rootVoiceTemplate, isRootPresented {
            pausedForChildTemplate = false
            deliverVoicePromptOnRoot(cleaned)
            return
        }
        pendingVoicePromptOnRootAppear = cleaned
        interface.popToRootTemplate(animated: true) { [weak self] success, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !success {
                    self.pendingVoicePromptOnRootAppear = nil
                }
            }
        }
    }

    private func deliverVoicePromptOnRoot(_ prompt: String) {
        if !isVoiceRunning {
            beginVoiceSession(pendingPrompt: prompt)
            return
        }
        if voiceDriver.snapshot.isMuted {
            voiceDriver.setMuted(false)
        }
        voiceDriver.sendPrompt(prompt)
    }

    /// Enforces CarPlay's strict 3-template navigation depth ceiling for Voice-Based Conversational apps
    /// and mutes microphone recording BEFORE pushing any child template off `CPVoiceControlTemplate`.
    @discardableResult
    func pushTemplateSafe(_ template: CPTemplate, animated: Bool = true) -> Bool {
        guard let interface else { return false }
        guard interface.templates.count < Self.maxTemplateDepth else { return false }
        if template !== rootVoiceTemplate {
            pauseRecordingForChildTemplate()
        }
        interface.pushTemplate(template, animated: animated, completion: nil)
        return true
    }

    // MARK: - CPInterfaceControllerDelegate

    func templateWillAppear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate !== rootVoiceTemplate {
            pauseRecordingForChildTemplate()
        }
    }

    func templateDidAppear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate === rootVoiceTemplate {
            markRootPresented()
            if let pendingPrompt = pendingVoicePromptOnRootAppear,
               interface?.topTemplate === rootVoiceTemplate {
                pendingVoicePromptOnRootAppear = nil
                pausedForChildTemplate = false
                deliverVoicePromptOnRoot(pendingPrompt)
                return
            }
            if pausedForChildTemplate && isVoiceRunning && !userExplicitlyEnded {
                pausedForChildTemplate = false
                voiceDriver.setMuted(false)
            }
        } else {
            pauseRecordingForChildTemplate()
        }
    }

    func templateDidDisappear(_ aTemplate: CPTemplate, animated: Bool) {
        if aTemplate === activePOITemplate {
            activePOITemplate = nil
        }
    }

    private func pauseRecordingForChildTemplate() {
        // Apple CarPlay guideline: microphone recording is only permitted on CPVoiceControlTemplate.
        if isVoiceRunning, !voiceDriver.snapshot.isMuted {
            pausedForChildTemplate = true
            voiceDriver.setMuted(true)
        }
    }

    // MARK: - CPPointOfInterestTemplateDelegate

    func pointOfInterestTemplate(
        _ pointOfInterestTemplate: CPPointOfInterestTemplate,
        didChangeMapRegion region: MKCoordinateRegion
    ) {
        // Pins reflect Familiar's verified voice reply; keep existing pins intact while panning.
    }

    func pointOfInterestTemplate(
        _ pointOfInterestTemplate: CPPointOfInterestTemplate,
        didSelectPointOfInterest pointOfInterest: CPPointOfInterest
    ) {
        // Detail card renders title, subtitle, summary, and the "Ask Familiar" button.
    }

    // MARK: - Snapshot & State Transitions

    private func markRootPresented() {
        guard !isRootPresented else { return }
        isRootPresented = true
        if pendingAutoStartOnRootPresent {
            pendingAutoStartOnRootPresent = false
            if !userExplicitlyEnded, interface != nil {
                beginVoiceSession()
                return
            }
        }
        if let pending = pendingState {
            pendingState = nil
            applyStateActivation(pending)
        }
    }

    private func handleRootPresentationFailed() {
        pendingAutoStartOnRootPresent = false
        isRootPresented = false
        isVoiceRunning = false
        voiceDriver.stop()
        services.releaseVoice(for: .carPlay)
    }

    private func handleVoiceSnapshot(_ snapshot: FamiliarCarPlayVoiceSnapshot) {
        displayedPlaces = Array(snapshot.places.prefix(Self.maxPointOfInterestCount))
        if let root = rootVoiceTemplate, let traits = interface?.carTraitCollection {
            let nowEmpty = displayedPlaces.isEmpty
            if nowEmpty != lastBarPlacesEmpty {
                updateRootNavigationButtons(for: root, traits: traits)
            }
        }

        if !supportsVoiceConversationOS() {
            transition(to: .unavailable)
            return
        }
        if snapshot.state == .unavailable {
            isVoiceRunning = false
            services.releaseVoice(for: .carPlay)
        }
        transition(to: snapshot.state)
    }

    private func transition(to next: FamiliarCarPlayCopy.VoiceState) {
        guard next != activeState || pendingState != nil else { return }
        if !isRootPresented {
            pendingState = next
            return
        }
        applyStateActivation(next)
    }

    private func applyStateActivation(_ next: FamiliarCarPlayCopy.VoiceState) {
        guard next != activeState else { return }
        activeState = next
        rootVoiceTemplate?.activateVoiceControlState(withIdentifier: next.identifier)
    }

    // MARK: - Template Builders

    private func buildVoiceControlTemplate(
        initialState: FamiliarCarPlayCopy.VoiceState,
        unavailableReason: FamiliarCarPlayCopy.UnavailableReason?,
        traits: UITraitCollection
    ) -> CPVoiceControlTemplate {
        // Place the initial state first so CarPlay displays it on frame 1 before any post-present activation.
        var orderedStates = FamiliarCarPlayCopy.VoiceState.allCases
        if let idx = orderedStates.firstIndex(of: initialState), idx != 0 {
            orderedStates.remove(at: idx)
            orderedStates.insert(initialState, at: 0)
        }
        let capped = Array(orderedStates.prefix(Self.maxVoiceStates))
        let cpStates = capped.map { state in
            makeVoiceControlState(state, unavailableReason: unavailableReason, traits: traits)
        }
        return CPVoiceControlTemplate(voiceControlStates: cpStates)
    }

    private func makeVoiceControlState(
        _ state: FamiliarCarPlayCopy.VoiceState,
        unavailableReason: FamiliarCarPlayCopy.UnavailableReason?,
        traits: UITraitCollection
    ) -> CPVoiceControlState {
        let titles: [String]
        if state == .unavailable, let unavailableReason {
            titles = unavailableReason.titleVariants
        } else {
            titles = state.titleVariants
        }
        let image = FamiliarCarPlayArtwork.voiceStateImage(for: state, traits: traits)
        let cpState: CPVoiceControlState
        if #available(iOS 27.0, *) {
            let background = FamiliarCarPlayArtwork.voiceBackgroundImage(traits: traits)
            cpState = CPVoiceControlState(
                identifier: state.identifier,
                titleVariants: titles,
                image: image,
                backgroundImage: background,
                repeats: false
            )
        } else {
            cpState = CPVoiceControlState(
                identifier: state.identifier,
                titleVariants: titles,
                image: image,
                repeats: false
            )
        }

        if #available(iOS 26.4, *) {
            let limit = min(Self.maxActionButtons, max(0, CPVoiceControlState.maximumActionButtonCount))
            let buttons = actionButtons(for: state, traits: traits)
            cpState.actionButtons = Array(buttons.prefix(limit))
        }
        return cpState
    }

    @available(iOS 26.4, *)
    private func actionButtons(
        for state: FamiliarCarPlayCopy.VoiceState,
        traits: UITraitCollection
    ) -> [CPButton] {
        switch state {
        case .listening, .thinking:
            return [
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.mute,
                    symbol: "mic.slash.fill",
                    tint: .neutral,
                    traits: traits
                ) { [weak self] in self?.handleMuteTapped() },
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.end,
                    symbol: "phone.down.fill",
                    tint: .destructive,
                    traits: traits
                ) { [weak self] in self?.endVoiceSession(userInitiated: true) },
            ]
        case .speaking:
            return [
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.stopSpeaking,
                    symbol: "hand.raised.fill",
                    tint: .primary,
                    traits: traits
                ) { [weak self] in self?.handleStopSpeakingTapped() },
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.end,
                    symbol: "phone.down.fill",
                    tint: .destructive,
                    traits: traits
                ) { [weak self] in self?.endVoiceSession(userInitiated: true) },
            ]
        case .paused:
            return [
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.talk,
                    symbol: "mic.fill",
                    tint: .primary,
                    traits: traits
                ) { [weak self] in self?.handleTalkTapped() },
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.end,
                    symbol: "phone.down.fill",
                    tint: .destructive,
                    traits: traits
                ) { [weak self] in self?.endVoiceSession(userInitiated: true) },
            ]
        case .unavailable:
            return [
                makeActionButton(
                    title: FamiliarCarPlayCopy.ButtonTitle.retry,
                    symbol: "arrow.clockwise",
                    tint: .primary,
                    traits: traits
                ) { [weak self] in self?.handleRetryTapped() },
            ]
        }
    }

    private func makeActionButton(
        title: String,
        symbol: String,
        tint: FamiliarCarPlayArtwork.ActionTint,
        traits: UITraitCollection,
        handler: @escaping () -> Void
    ) -> CPButton {
        let image = FamiliarCarPlayArtwork.actionButtonImage(symbol: symbol, tint: tint, traits: traits)
        let button = CPButton(image: image) { _ in
            Task { @MainActor in handler() }
        }
        button.title = title
        return button
    }

    private func updateRootNavigationButtons(for template: CPVoiceControlTemplate, traits: UITraitCollection) {
        lastBarPlacesEmpty = displayedPlaces.isEmpty
        guard #available(iOS 26.4, *) else { return }

        var trailing: [CPBarButton] = []
        let menuButton = CPBarButton(title: FamiliarCarPlayCopy.ButtonTitle.menu) { [weak self] _ in
            Task { @MainActor [weak self] in self?.openMenu() }
        }
        trailing.append(menuButton)

        if !displayedPlaces.isEmpty {
            let placesButton = CPBarButton(
                image: FamiliarCarPlayArtwork.barButtonImage(symbol: "mappin.and.ellipse", traits: traits)
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.openPlaces() }
            }
            trailing.append(placesButton)
        }
        template.trailingNavigationBarButtons = Array(trailing.prefix(Self.maxBarButtons))
    }

    private func buildMenuListTemplate(traits: UITraitCollection) -> CPListTemplate {
        var sections: [CPListSection] = []

        // Section 1: Driving-safe voice shortcuts.
        let quickItems: [CPListItem] = FamiliarCarPlayCopy.quickPrompts.map { prompt in
            let item = CPListItem(
                text: prompt.title,
                detailText: prompt.detail,
                image: FamiliarCarPlayArtwork.barButtonImage(symbol: prompt.symbol, traits: traits)
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.askByVoice(prompt.prompt)
                    completion()
                }
            }
            return item
        }
        sections.append(CPListSection(
            items: quickItems,
            header: FamiliarCarPlayCopy.TemplateTitle.quickAskSection,
            sectionIndexTitle: nil
        ))

        // Section 2: Real timers, verified places, and redacted dashboard glance items.
        var glanceItems: [CPListItem] = []

        if !timers.timers.isEmpty {
            let timerRow = CPListItem(
                text: FamiliarCarPlayCopy.TemplateTitle.timers,
                detailText: FamiliarCarPlayCopy.sanitizeForDriving(timers.summary, maxLength: 60),
                image: FamiliarCarPlayArtwork.barButtonImage(symbol: "timer", traits: traits)
            )
            timerRow.accessoryType = .disclosureIndicator
            timerRow.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.openTimers()
                    completion()
                }
            }
            glanceItems.append(timerRow)
        }

        if !displayedPlaces.isEmpty {
            let placesRow = CPListItem(
                text: FamiliarCarPlayCopy.TemplateTitle.places,
                detailText: "\(displayedPlaces.count) \(displayedPlaces.count == 1 ? "place" : "places") on map",
                image: FamiliarCarPlayArtwork.barButtonImage(symbol: "mappin.and.ellipse", traits: traits)
            )
            placesRow.accessoryType = .disclosureIndicator
            placesRow.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.openPlaces()
                    completion()
                }
            }
            glanceItems.append(placesRow)
        }

        let dashboardRows = FamiliarCarPlayCopy.dashboardGlanceItems(
            tasks: services.store.dashboardTasks,
            error: services.store.dashboardError
        )
        for row in dashboardRows.prefix(4) {
            let item = CPListItem(
                text: row.title,
                detailText: row.detail,
                image: FamiliarCarPlayArtwork.barButtonImage(symbol: row.symbol, traits: traits)
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor [weak self] in
                    self?.askByVoice(row.askPrompt)
                    completion()
                }
            }
            glanceItems.append(item)
        }

        if !glanceItems.isEmpty {
            sections.append(CPListSection(
                items: glanceItems,
                header: FamiliarCarPlayCopy.TemplateTitle.glanceSection,
                sectionIndexTitle: nil
            ))
        }

        return CPListTemplate(title: FamiliarCarPlayCopy.TemplateTitle.menu, sections: sections)
    }

    private func buildPointOfInterestTemplate(
        places: [FamiliarCarPlayCopy.PlacePin],
        traits: UITraitCollection
    ) -> CPPointOfInterestTemplate {
        let pois = places.prefix(Self.maxPointOfInterestCount).map { place -> CPPointOfInterest in
            let mapItem = MKMapItem(
                location: CLLocation(latitude: place.latitude, longitude: place.longitude),
                address: nil
            )
            mapItem.name = place.title
            let poi = CPPointOfInterest(
                location: mapItem,
                title: place.title,
                subtitle: place.subtitle,
                summary: place.summary,
                detailTitle: place.title,
                detailSubtitle: place.subtitle,
                detailSummary: place.summary,
                pinImage: nil
            )
            poi.primaryButton = CPTextButton(
                title: FamiliarCarPlayCopy.ButtonTitle.askAboutPlace,
                textStyle: .confirm
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.askByVoice(place.askPrompt)
                }
            }
            return poi
        }
        let template = CPPointOfInterestTemplate(
            title: FamiliarCarPlayCopy.TemplateTitle.places,
            pointsOfInterest: pois,
            selectedIndex: NSNotFound
        )
        template.pointOfInterestDelegate = self
        return template
    }

    private func buildTimersInformationTemplate() -> CPInformationTemplate {
        let now = Date()
        let items: [CPInformationItem] = timers.timers.prefix(Self.maxInformationItems).map { timer in
            let status: String
            if timer.isDone {
                status = "Done"
            } else if timer.isPaused {
                status = "\(FamiliarTimer.clock(timer.left(now))) paused"
            } else {
                status = "\(FamiliarTimer.clock(timer.left(now))) left"
            }
            return CPInformationItem(
                title: FamiliarCarPlayCopy.sanitizeForDriving(timer.title, maxLength: 40),
                detail: status
            )
        }
        let safeItems = items.isEmpty
            ? [CPInformationItem(title: FamiliarCarPlayCopy.TemplateTitle.timers, detail: "None running")]
            : items

        var actions: [CPTextButton] = [
            CPTextButton(
                title: FamiliarCarPlayCopy.ButtonTitle.backToVoice,
                textStyle: .confirm
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.interface?.popToRootTemplate(animated: true, completion: nil)
                }
            },
        ]
        if !timers.timers.isEmpty {
            actions.append(CPTextButton(
                title: FamiliarCarPlayCopy.ButtonTitle.cancelTimers,
                textStyle: .cancel
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.timers.cancelAll()
                    self?.interface?.popToRootTemplate(animated: true, completion: nil)
                }
            })
        }

        return CPInformationTemplate(
            title: FamiliarCarPlayCopy.TemplateTitle.timers,
            layout: .leading,
            items: Array(safeItems.prefix(Self.maxInformationItems)),
            actions: Array(actions.prefix(Self.maxInformationActions))
        )
    }
}

// MARK: - Scene Delegate

/// Registered in `Info.plist` under `CPTemplateApplicationSceneSessionRoleApplication`
/// as `$(PRODUCT_MODULE_NAME).FamiliarCarPlaySceneDelegate`.
@MainActor
final class FamiliarCarPlaySceneDelegate: NSObject, CPTemplateApplicationSceneDelegate {
    private var coordinator: FamiliarCarPlayCoordinator?

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        let services = FamiliarAppServices.shared
        services.prepareForCarPlay()
        let driver = LiveCarPlayVoiceDriver(remote: services.remoteModel)
        let coordinator = FamiliarCarPlayCoordinator(voiceDriver: driver, services: services)
        self.coordinator = coordinator
        coordinator.connect(interface: LiveCarPlayInterface(interfaceController))
    }

    func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        coordinator?.disconnect()
        coordinator = nil
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        coordinator?.sceneDidEnterBackground()
    }
}
