import CarPlay
import CoreLocation
import Foundation
import MapKit
import UIKit
import XCTest
@testable import Hermes

/// Unit tests for Familiar's CarPlay Voice-Based Conversational support (iOS 26.4+):
/// scene manifest, entitlement gating, root voice launch, state limits & transitions,
/// strict audio teardown, off-voice recording pause, 3-level stack ceiling, Guideline 2 & 6
/// driving-safe copy/redaction, verified place pins, display-ready artwork, and exclusive
/// phone/CarPlay voice handoff.
@MainActor
final class FamiliarCarPlayTests: XCTestCase {

    // MARK: - Test Doubles

    @MainActor
    private final class MockCarPlayInterface: FamiliarCarPlayInterface {
        var carTraitCollection: UITraitCollection = UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: .dark),
            UITraitCollection(displayScale: 2),
        ])
        private(set) var templates: [CPTemplate] = []
        var rootTemplate: CPTemplate? { templates.first }
        var topTemplate: CPTemplate? { templates.last }
        var presentedTemplate: CPTemplate?
        weak var delegate: CPInterfaceControllerDelegate?

        var deferRootCompletion = false
        private var pendingRootCompletion: ((Bool, Error?) -> Void)?
        var deferPopToRootCompletion = false
        private var pendingPopToRootCompletion: ((Bool, Error?) -> Void)?
        var onBeforePush: ((CPTemplate) -> Void)?

        func setRootTemplate(
            _ rootTemplate: CPTemplate,
            animated: Bool,
            completion: ((Bool, Error?) -> Void)?
        ) {
            templates = [rootTemplate]
            if deferRootCompletion {
                pendingRootCompletion = completion
            } else {
                completion?(true, nil)
            }
        }

        func fireDeferredRootCompletion(success: Bool = true) {
            let block = pendingRootCompletion
            pendingRootCompletion = nil
            block?(success, nil)
        }

        func pushTemplate(
            _ templateToPush: CPTemplate,
            animated: Bool,
            completion: ((Bool, Error?) -> Void)?
        ) {
            onBeforePush?(templateToPush)
            templates.append(templateToPush)
            completion?(true, nil)
        }

        func popTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
            if templates.count > 1 { templates.removeLast() }
            completion?(true, nil)
        }

        func popToRootTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
            if deferPopToRootCompletion {
                pendingPopToRootCompletion = completion
                return
            }
            if let root = templates.first { templates = [root] }
            completion?(true, nil)
        }

        func fireDeferredPopToRoot(success: Bool = true) {
            if success, let root = templates.first {
                templates = [root]
            }
            let block = pendingPopToRootCompletion
            pendingPopToRootCompletion = nil
            block?(success, nil)
        }

        func presentTemplate(
            _ templateToPresent: CPTemplate,
            animated: Bool,
            completion: ((Bool, Error?) -> Void)?
        ) {
            presentedTemplate = templateToPresent
            completion?(true, nil)
        }

        func dismissTemplate(animated: Bool, completion: ((Bool, Error?) -> Void)?) {
            presentedTemplate = nil
            completion?(true, nil)
        }
    }

    @MainActor
    private final class MockVoiceDriver: FamiliarCarPlayVoiceDriver {
        var isConfigured: Bool
        var snapshot: FamiliarCarPlayVoiceSnapshot = .idle
        var onSnapshotChange: ((FamiliarCarPlayVoiceSnapshot) -> Void)?

        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var setMutedCalls: [Bool] = []
        private(set) var toggleMuteCount = 0
        private(set) var bargeInCount = 0
        private(set) var sentPrompts: [String] = []

        var autoTransitionOnStart: FamiliarCarPlayCopy.VoiceState? = .listening

        init(isConfigured: Bool = true) {
            self.isConfigured = isConfigured
        }

        func start() async {
            startCount += 1
            if let next = autoTransitionOnStart {
                emit(FamiliarCarPlayVoiceSnapshot(
                    state: next,
                    isAudioSessionActive: next != .unavailable && next != .paused,
                    isMuted: next == .paused,
                    isInterrupted: false,
                    unavailableReason: next == .unavailable ? .offline : nil,
                    places: snapshot.places
                ))
            }
        }

        func stop() {
            stopCount += 1
            emit(FamiliarCarPlayVoiceSnapshot(
                state: .paused,
                isAudioSessionActive: false,
                isMuted: false,
                isInterrupted: false,
                unavailableReason: nil,
                places: snapshot.places
            ))
        }

        func setMuted(_ muted: Bool) {
            setMutedCalls.append(muted)
            var next = snapshot
            next.isMuted = muted
            next.state = muted ? .paused : .listening
            emit(next)
        }

        func toggleMute() {
            toggleMuteCount += 1
            setMuted(!snapshot.isMuted)
        }

        func bargeIn() {
            bargeInCount += 1
            var next = snapshot
            next.state = .listening
            next.isMuted = false
            emit(next)
        }

        func sendPrompt(_ prompt: String) {
            sentPrompts.append(prompt)
        }

        func emit(_ next: FamiliarCarPlayVoiceSnapshot) {
            snapshot = next
            onSnapshotChange?(next)
        }
    }

    private func makeServices() -> FamiliarAppServices {
        FamiliarAppServices(
            env: HermesEnv(),
            store: FamiliarStore(),
            remoteModel: CantripRemoteModel()
        )
    }

    private func makeTimers() -> (FamiliarTimers, String) {
        let suite = "familiar-carplay-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let timers = FamiliarTimers(
            defaults: defaults,
            alerts: .init(schedule: { _, _ in }, cancel: { _ in }, authorize: { true }),
            now: { Date(timeIntervalSince1970: 1_800_000_000) }
        )
        return (timers, suite)
    }

    private func flushMainActor(_ hops: Int = 5) async {
        for _ in 0..<hops {
            await Task.yield()
        }
    }

    // MARK: - Scene Manifest & Entitlements

    func testSceneDelegateClassAndInfoPlistManifestMatch() throws {
        let delegateClass: AnyClass? = NSClassFromString("Hermes.FamiliarCarPlaySceneDelegate")
        let resolved = try XCTUnwrap(delegateClass, "FamiliarCarPlaySceneDelegate must resolve in module Hermes")
        XCTAssertTrue(
            resolved.conforms(to: CPTemplateApplicationSceneDelegate.self),
            "FamiliarCarPlaySceneDelegate must conform to CPTemplateApplicationSceneDelegate"
        )

        let manifest = try XCTUnwrap(
            Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any],
            "Info.plist must declare UIApplicationSceneManifest"
        )
        XCTAssertEqual(
            manifest["UIApplicationSupportsMultipleScenes"] as? Bool,
            true,
            "CarPlay apps must declare UIApplicationSupportsMultipleScenes = true so iOS and CarPlay scenes coexist"
        )
        let configs = try XCTUnwrap(manifest["UISceneConfigurations"] as? [String: Any])
        let carPlayConfigs = try XCTUnwrap(
            configs["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: Any]]
        )
        let entry = try XCTUnwrap(carPlayConfigs.first)
        XCTAssertEqual(entry["UISceneClassName"] as? String, "CPTemplateApplicationScene")
        XCTAssertEqual(entry["UISceneConfigurationName"] as? String, "FamiliarCarPlay")
        XCTAssertEqual(entry["UISceneDelegateClassName"] as? String, "Hermes.FamiliarCarPlaySceneDelegate")
    }

    func testActiveEntitlementsDeclareCarPlayVoiceBasedConversation() throws {
        let activeURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Familiar.entitlements")

        let activePlist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: activeURL), format: nil) as? [String: Any]
        )

        XCTAssertEqual(
            activePlist["com.apple.developer.carplay-voice-based-conversation"] as? Bool,
            true,
            "Active Familiar.entitlements must declare com.apple.developer.carplay-voice-based-conversation"
        )
        XCTAssertEqual(activePlist["aps-environment"] as? String, "$(APS_ENVIRONMENT)")
        let groups = try XCTUnwrap(activePlist["keychain-access-groups"] as? [String])
        XCTAssertEqual(groups.count, 2)
    }

    // MARK: - Root Voice Launch, Limits & State Machine

    func testConnectLaunchesStraightIntoVoiceWithBoundedStatesAndButtons() async throws {
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let driver = MockVoiceDriver(isConfigured: true)
        let interface = MockCarPlayInterface()
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver,
            services: services,
            timers: timers,
            supportsVoiceConversationOS: { true }
        )

        coordinator.connect(interface: interface)
        await flushMainActor()

        let root = try XCTUnwrap(interface.rootTemplate as? CPVoiceControlTemplate)
        XCTAssertEqual(interface.templates.count, 1)
        XCTAssertEqual(root.voiceControlStates.count, FamiliarCarPlayCopy.VoiceState.allCases.count)
        XCTAssertLessThanOrEqual(root.voiceControlStates.count, FamiliarCarPlayCoordinator.maxVoiceStates)
        XCTAssertEqual(root.voiceControlStates.first?.identifier, FamiliarCarPlayCopy.VoiceState.listening.identifier)

        for state in root.voiceControlStates {
            let image = try XCTUnwrap(state.image)
            XCTAssertLessThanOrEqual(image.size.width, FamiliarCarPlayArtwork.maxVoiceStateImageSize.width)
            XCTAssertLessThanOrEqual(image.size.height, FamiliarCarPlayArtwork.maxVoiceStateImageSize.height)
            if #available(iOS 26.4, *) {
                XCTAssertLessThanOrEqual(state.actionButtons.count, FamiliarCarPlayCoordinator.maxActionButtons)
                XCTAssertGreaterThanOrEqual(state.actionButtons.count, 1)
            }
        }

        if #available(iOS 26.4, *) {
            XCTAssertEqual(root.trailingNavigationBarButtons.count, 1, "Only Menu appears before verified places exist")
            XCTAssertLessThanOrEqual(root.trailingNavigationBarButtons.count, FamiliarCarPlayCoordinator.maxBarButtons)
        }

        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.startCount, 1)
        XCTAssertEqual(services.activeVoiceOwner, .carPlay)
        XCTAssertEqual(coordinator.activeState, .listening)

        // Verify live driver never sets duplex.onScreenEvent so the Mac gives complete spoken answers.
        let liveDriver = LiveCarPlayVoiceDriver(remote: CantripRemoteModel())
        XCTAssertNil(liveDriver.duplex.onScreenEvent, "CarPlay voice must keep displays=false")

        coordinator.disconnect()
    }

    func testPostPresentationStateTransitionsAndControls() async {
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let driver = MockVoiceDriver(isConfigured: true)
        driver.autoTransitionOnStart = nil
        let interface = MockCarPlayInterface()
        interface.deferRootCompletion = true

        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver,
            services: services,
            timers: timers,
            supportsVoiceConversationOS: { true }
        )

        coordinator.connect(interface: interface)
        await flushMainActor()
        XCTAssertFalse(coordinator.isRootPresented)
        XCTAssertFalse(coordinator.isVoiceRunning, "Mic must not start before CPVoiceControlTemplate is presented")
        XCTAssertEqual(driver.startCount, 0, "Driver start must wait for successful root presentation")
        XCTAssertEqual(coordinator.activeState, .listening, "State stays initial until root template finishes presenting")

        interface.fireDeferredRootCompletion(success: true)
        await flushMainActor()
        XCTAssertTrue(coordinator.isRootPresented)
        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.startCount, 1)
        XCTAssertEqual(coordinator.activeState, .thinking, "Voice begins in thinking state right after presentation")

        driver.emit(FamiliarCarPlayVoiceSnapshot(
            state: .listening, isAudioSessionActive: true, isMuted: false, isInterrupted: false,
            unavailableReason: nil, places: []
        ))
        XCTAssertEqual(coordinator.activeState, .listening)

        driver.emit(FamiliarCarPlayVoiceSnapshot(
            state: .speaking, isAudioSessionActive: true, isMuted: false, isInterrupted: false,
            unavailableReason: nil, places: []
        ))
        XCTAssertEqual(coordinator.activeState, .speaking)

        coordinator.handleStopSpeakingTapped()
        XCTAssertEqual(driver.bargeInCount, 1)
        XCTAssertEqual(coordinator.activeState, .listening)

        coordinator.handleMuteTapped()
        XCTAssertEqual(driver.toggleMuteCount, 1)
        XCTAssertEqual(coordinator.activeState, .paused)

        coordinator.handleTalkTapped()
        XCTAssertEqual(driver.toggleMuteCount, 2)
        XCTAssertEqual(coordinator.activeState, .listening)

        coordinator.endVoiceSession(userInitiated: true)
        XCTAssertFalse(coordinator.isVoiceRunning)
        XCTAssertEqual(coordinator.activeState, .paused)
        XCTAssertEqual(driver.stopCount, 1)

        driver.autoTransitionOnStart = .listening
        coordinator.handleTalkTapped()
        await flushMainActor()
        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.startCount, 2)
        XCTAssertEqual(coordinator.activeState, .listening)

        coordinator.disconnect()

        // Failed root presentation or backgrounding before completion must never start audio.
        let failedDriver = MockVoiceDriver(isConfigured: true)
        let failedInterface = MockCarPlayInterface()
        failedInterface.deferRootCompletion = true
        let failedCoordinator = FamiliarCarPlayCoordinator(
            voiceDriver: failedDriver, services: services, timers: timers, supportsVoiceConversationOS: { true }
        )
        failedCoordinator.connect(interface: failedInterface)
        await flushMainActor()
        failedInterface.fireDeferredRootCompletion(success: false)
        await flushMainActor()
        XCTAssertFalse(failedCoordinator.isVoiceRunning)
        XCTAssertEqual(failedDriver.startCount, 0)
        failedCoordinator.disconnect()

        let bgDriver = MockVoiceDriver(isConfigured: true)
        let bgInterface = MockCarPlayInterface()
        bgInterface.deferRootCompletion = true
        let bgCoordinator = FamiliarCarPlayCoordinator(
            voiceDriver: bgDriver, services: services, timers: timers, supportsVoiceConversationOS: { true }
        )
        bgCoordinator.connect(interface: bgInterface)
        bgCoordinator.sceneDidEnterBackground()
        bgInterface.fireDeferredRootCompletion(success: true)
        await flushMainActor()
        XCTAssertFalse(bgCoordinator.isVoiceRunning)
        XCTAssertEqual(bgDriver.startCount, 0)
        bgCoordinator.disconnect()
    }

    // MARK: - Audio Teardown & Off-Voice Recording Pause

    func testAudioTeardownOnEndBackgroundDisconnectAndCancelledStart() async {
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        let driver = MockVoiceDriver(isConfigured: true)
        let interface = MockCarPlayInterface()
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver,
            services: services,
            timers: timers,
            supportsVoiceConversationOS: { true }
        )

        coordinator.connect(interface: interface)
        await flushMainActor()
        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(services.activeVoiceOwner, .carPlay)

        coordinator.sceneDidEnterBackground()
        XCTAssertFalse(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.stopCount, 1)
        XCTAssertNil(services.activeVoiceOwner)

        coordinator.handleTalkTapped()
        await flushMainActor()
        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(services.activeVoiceOwner, .carPlay)

        coordinator.disconnect()
        XCTAssertFalse(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.stopCount, 2)
        XCTAssertNil(services.activeVoiceOwner)

        // Fail-closed live driver cancellation with real audio engine gating (skipAudioEngineForTests == false):
        // stopping during statusFetcher must abort before socketConnector or audioEngine.start() ever runs.
        let duplexStatusCancel = DuplexVoiceController()
        duplexStatusCancel.skipAudioEngineForTests = false
        duplexStatusCancel.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://example.invalid/duplex")!) }
        duplexStatusCancel.locationProvider = { nil }
        duplexStatusCancel.authorizationClient = VoiceAuthorizationClient(
            microphoneStatus: { .authorized },
            requestMicrophoneAccess: { true },
            speechStatus: { .authorized },
            requestSpeechAccess: { true },
            allowsInteractivePrompts: { false }
        )
        var statusCancelSocketCalled = false
        weak var weakStatusDriver: LiveCarPlayVoiceDriver?
        duplexStatusCancel.statusFetcher = { _ in
            weakStatusDriver?.stop()
            return CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false)
        }
        duplexStatusCancel.socketConnector = { _, _ in
            statusCancelSocketCalled = true
            return nil
        }
        let statusCancelDriver = LiveCarPlayVoiceDriver(remote: CantripRemoteModel(), duplex: duplexStatusCancel)
        weakStatusDriver = statusCancelDriver
        await statusCancelDriver.start()
        XCTAssertFalse(statusCancelSocketCalled, "Cancellation during status probe must abort before WebSocket/audio")
        XCTAssertEqual(duplexStatusCancel.mode, .idle)
        XCTAssertFalse(statusCancelDriver.fallbackVoice.isListening)
        XCTAssertFalse(statusCancelDriver.snapshot.isAudioSessionActive)

        // Stopping during socketConnector must abort BEFORE audioEngine.start() runs and never activate fallback.
        let duplexSocketCancel = DuplexVoiceController()
        duplexSocketCancel.skipAudioEngineForTests = false
        duplexSocketCancel.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://example.invalid/duplex")!) }
        duplexSocketCancel.locationProvider = { nil }
        duplexSocketCancel.authorizationClient = VoiceAuthorizationClient(
            microphoneStatus: { .authorized },
            requestMicrophoneAccess: { true },
            speechStatus: { .authorized },
            requestSpeechAccess: { true },
            allowsInteractivePrompts: { false }
        )
        duplexSocketCancel.statusFetcher = { _ in
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false)
        }
        weak var weakSocketDriver: LiveCarPlayVoiceDriver?
        duplexSocketCancel.socketConnector = { _, _ in
            weakSocketDriver?.stop()
            return nil
        }
        let socketCancelDriver = LiveCarPlayVoiceDriver(remote: CantripRemoteModel(), duplex: duplexSocketCancel)
        weakSocketDriver = socketCancelDriver
        await socketCancelDriver.start()
        XCTAssertEqual(duplexSocketCancel.mode, .idle, "Cancellation in socketConnector must fail closed before audioEngine.start()")
        XCTAssertFalse(socketCancelDriver.fallbackVoice.isListening)
        XCTAssertFalse(socketCancelDriver.snapshot.isAudioSessionActive)
    }

    func testRecordingPausedOffVoiceTemplateAndResumedOnlyWhenNotEnded() async throws {
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        timers.start(id: "t1", name: "Pasta", seconds: 300)

        let driver = MockVoiceDriver(isConfigured: true)
        let interface = MockCarPlayInterface()
        var mutedBeforePush: Bool?
        interface.onBeforePush = { _ in
            mutedBeforePush = driver.snapshot.isMuted
        }
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver,
            services: services,
            timers: timers,
            supportsVoiceConversationOS: { true }
        )

        coordinator.connect(interface: interface)
        await flushMainActor()
        let root = try XCTUnwrap(coordinator.rootVoiceTemplate)

        // Navigating to Menu (depth 2) pauses microphone recording BEFORE pushTemplate executes.
        XCTAssertTrue(coordinator.openMenu())
        XCTAssertEqual(mutedBeforePush, true, "Mic must be muted BEFORE pushing a child template")
        let menu = try XCTUnwrap(interface.topTemplate)
        coordinator.templateWillAppear(menu, animated: true)
        coordinator.templateDidAppear(menu, animated: true)
        XCTAssertEqual(driver.setMutedCalls, [true])

        // Navigating deeper to Timers (depth 3) stays muted.
        XCTAssertTrue(coordinator.openTimers())
        let timersTemplate = try XCTUnwrap(interface.topTemplate)
        coordinator.templateDidAppear(timersTemplate, animated: true)
        XCTAssertEqual(driver.setMutedCalls, [true])

        // Returning to root CPVoiceControlTemplate resumes recording.
        interface.popToRootTemplate(animated: false, completion: nil)
        coordinator.templateDidAppear(root, animated: true)
        XCTAssertEqual(driver.setMutedCalls, [true, false])

        // System-driven templateWillAppear off root also pauses recording before didAppear.
        let externalChild = CPListTemplate(title: "Other", sections: [])
        coordinator.templateWillAppear(externalChild, animated: true)
        XCTAssertEqual(driver.setMutedCalls, [true, false, true])
        coordinator.templateDidAppear(root, animated: true)
        XCTAssertEqual(driver.setMutedCalls, [true, false, true, false])

        // Manual mute before opening Menu is respected on return (never auto-unmuted).
        coordinator.handleMuteTapped()
        let mutedCountBeforeMenu = driver.setMutedCalls.count
        XCTAssertTrue(coordinator.openMenu())
        coordinator.templateDidAppear(try XCTUnwrap(interface.topTemplate), animated: true)
        interface.popToRootTemplate(animated: false, completion: nil)
        coordinator.templateDidAppear(root, animated: true)
        XCTAssertEqual(driver.setMutedCalls.count, mutedCountBeforeMenu)

        // Explicitly ended session never auto-resumes on return to root.
        coordinator.endVoiceSession(userInitiated: true)
        XCTAssertTrue(coordinator.openMenu())
        coordinator.templateDidAppear(try XCTUnwrap(interface.topTemplate), animated: true)
        interface.popToRootTemplate(animated: false, completion: nil)
        coordinator.templateDidAppear(root, animated: true)
        XCTAssertFalse(coordinator.isVoiceRunning)

        coordinator.disconnect()
    }

    // MARK: - Navigation Stack Depth <= 3 & Voice Prompts

    func testNavigationStackDepthStrictlyCappedAtThreeAndAskByVoiceWorks() async throws {
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        timers.start(id: "t1", name: "Tea", seconds: 180)

        let driver = MockVoiceDriver(isConfigured: true)
        driver.snapshot.places = [
            FamiliarCarPlayCopy.PlacePin(
                id: "p1", title: "Harbor Coffee", subtitle: "Cafe", summary: "100 Main St",
                latitude: 37.7749, longitude: -122.4194
            ),
        ]
        let interface = MockCarPlayInterface()
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver,
            services: services,
            timers: timers,
            supportsVoiceConversationOS: { true }
        )

        coordinator.connect(interface: interface)
        await flushMainActor()
        XCTAssertEqual(interface.templates.count, 1)

        // Depth 2: Menu list template.
        XCTAssertTrue(coordinator.openMenu())
        XCTAssertEqual(interface.templates.count, 2)
        XCTAssertTrue(interface.topTemplate is CPListTemplate)

        // Depth 3: Timers information template.
        XCTAssertTrue(coordinator.openTimers())
        XCTAssertEqual(interface.templates.count, 3)
        XCTAssertTrue(interface.topTemplate is CPInformationTemplate)

        // Depth 4 must be refused.
        XCTAssertFalse(coordinator.openPlaces(), "4th template push must be refused")
        XCTAssertFalse(
            coordinator.pushTemplateSafe(CPListTemplate(title: "Overflow", sections: [])),
            "pushTemplateSafe must refuse depth > 3"
        )
        XCTAssertEqual(interface.templates.count, FamiliarCarPlayCoordinator.maxTemplateDepth)

        // askByVoice from a child template must NOT unmute or send until pop completes AND root templateDidAppear fires.
        let root = try XCTUnwrap(coordinator.rootVoiceTemplate)
        coordinator.templateDidAppear(try XCTUnwrap(interface.topTemplate), animated: true)
        interface.deferPopToRootCompletion = true
        coordinator.askByVoice("What's on my schedule today?")
        XCTAssertTrue(driver.snapshot.isMuted, "Mic must remain muted while child template is still popping")
        XCTAssertTrue(driver.sentPrompts.isEmpty, "Prompt must wait until root voice template appears")

        // If popToRootTemplate fails, pending prompt is discarded and mic stays muted.
        interface.fireDeferredPopToRoot(success: false)
        await flushMainActor()
        XCTAssertTrue(driver.snapshot.isMuted)
        XCTAssertTrue(driver.sentPrompts.isEmpty)

        // Successful pop + root templateDidAppear unmutes and delivers the prompt.
        coordinator.askByVoice("What's on my schedule today?")
        interface.fireDeferredPopToRoot(success: true)
        await flushMainActor()
        XCTAssertTrue(driver.snapshot.isMuted, "Wait for templateDidAppear(root) before unmuting")
        coordinator.templateDidAppear(root, animated: true)
        XCTAssertEqual(interface.templates.count, 1)
        XCTAssertEqual(driver.sentPrompts, ["What's on my schedule today?"])
        XCTAssertFalse(driver.snapshot.isMuted)

        // askByVoice after an explicit End stays inactive until root appears, then restarts voice and delivers prompt.
        coordinator.endVoiceSession(userInitiated: true)
        XCTAssertTrue(coordinator.openMenu())
        coordinator.askByVoice("Start a 10 minute timer.")
        XCTAssertFalse(coordinator.isVoiceRunning, "Voice must not restart while Menu is still visible")
        interface.fireDeferredPopToRoot(success: true)
        await flushMainActor()
        XCTAssertFalse(coordinator.isVoiceRunning, "Wait for templateDidAppear(root) before restarting voice")
        coordinator.templateDidAppear(root, animated: true)
        await flushMainActor()
        XCTAssertEqual(interface.templates.count, 1)
        XCTAssertTrue(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.sentPrompts.last, "Start a 10 minute timer.")

        // Backgrounding mid-pop cancels any pending voice prompt.
        XCTAssertTrue(coordinator.openMenu())
        coordinator.askByVoice("Check weather")
        coordinator.sceneDidEnterBackground()
        interface.fireDeferredPopToRoot(success: true)
        coordinator.templateDidAppear(root, animated: true)
        await flushMainActor()
        XCTAssertFalse(coordinator.isVoiceRunning)
        XCTAssertEqual(driver.sentPrompts.count, 2, "Backgrounded pending prompt must be discarded")

        coordinator.disconnect()
    }

    // MARK: - Guideline 2 & 6: Driving-Safe Copy, Redaction & No Transcript Walls

    func testGuideline2And6NoPhoneReferencesRedactionAndNoTranscriptInVoiceStates() async throws {
        for text in FamiliarCarPlayCopy.allStaticVisibleStrings {
            XCTAssertFalse(
                FamiliarCarPlayCopy.containsDisallowedPhoneReference(text),
                "CarPlay copy violates Guideline 2: \(text)"
            )
        }
        XCTAssertFalse(FamiliarCarPlayCopy.containsDisallowedPhoneReference(FamiliarCarPlayCopy.systemHint))

        // Negative control for the phone-reference detector itself.
        XCTAssertTrue(FamiliarCarPlayCopy.containsDisallowedPhoneReference("Open Familiar on your iPhone"))
        XCTAssertTrue(FamiliarCarPlayCopy.containsDisallowedPhoneReference("Check your phone to continue"))
        XCTAssertTrue(FamiliarCarPlayCopy.containsDisallowedPhoneReference("Pick up your device"))

        // Redaction (long numbers + short/alphanumeric labeled codes) and driving-safe sanitization.
        let sanitizedAccount = FamiliarCarPlayCopy.sanitizeForDriving("Account   1234567890\nconfirmed")
        XCTAssertFalse(sanitizedAccount.contains("1234567890"))
        XCTAssertTrue(sanitizedAccount.contains("••••7890"))
        XCTAssertFalse(sanitizedAccount.contains("\n"))

        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Confirmation 12345"), "Confirmation ••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Booking AB12CD"), "Booking ••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Booking KLMNPQ"), "Booking ••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Locator: K7M9PQ"), "Locator: ••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Account #54321"), "Account #••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Account ending in 4321"), "Account ending in ••••")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("PIN 4912"), "PIN ••••")

        // Normal driving phrases around those labels are preserved.
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Booking confirmed for 7pm"), "Booking confirmed for 7pm")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Account status ok"), "Account status ok")
        XCTAssertEqual(FamiliarCarPlayCopy.sanitizeForDriving("Order 2 coffees"), "Order 2 coffees")

        let sanitizedPhoneRef = FamiliarCarPlayCopy.sanitizeForDriving("Please check your iPhone settings")
        XCTAssertFalse(FamiliarCarPlayCopy.containsDisallowedPhoneReference(sanitizedPhoneRef))

        let truncated = FamiliarCarPlayCopy.sanitizeForDriving(String(repeating: "a", count: 120), maxLength: 40)
        XCTAssertLessThanOrEqual(truncated.count, 40)
        XCTAssertTrue(truncated.hasSuffix("…"))

        // Unpaired and unsupported OS never start audio and show Guideline-2-compliant states.
        for (configured, supportedOS, expectedReason) in [
            (false, true, FamiliarCarPlayCopy.UnavailableReason.unpaired),
            (true, false, FamiliarCarPlayCopy.UnavailableReason.unsupportedOS),
        ] {
            let services = makeServices()
            let (timers, suite) = makeTimers()
            defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
            let driver = MockVoiceDriver(isConfigured: configured)
            let interface = MockCarPlayInterface()
            let coordinator = FamiliarCarPlayCoordinator(
                voiceDriver: driver,
                services: services,
                timers: timers,
                supportsVoiceConversationOS: { supportedOS }
            )
            coordinator.connect(interface: interface)
            await flushMainActor()
            XCTAssertFalse(coordinator.isVoiceRunning)
            XCTAssertEqual(driver.startCount, 0)
            XCTAssertEqual(coordinator.activeState, .unavailable)
            let root = try XCTUnwrap(interface.rootTemplate as? CPVoiceControlTemplate)
            let firstTitles = root.voiceControlStates.first?.titleVariants ?? []
            XCTAssertEqual(firstTitles, expectedReason.titleVariants)
            for title in firstTitles {
                XCTAssertFalse(FamiliarCarPlayCopy.containsDisallowedPhoneReference(title))
            }
            coordinator.disconnect()
        }

        // Dashboard glance items emit ONLY allowlisted aggregate counts/status — personal names,
        // email addresses, street addresses, providers, companies, amounts, destinations, and
        // follow-up titles must NEVER reach DashboardGlanceItem.detail or CPListItem.detailText.
        let fixedNow = Date()
        let refTime = fixedNow.timeIntervalSinceReferenceDate
        let iso = ISO8601DateFormatter()
        let futureDeparture = iso.string(from: fixedNow.addingTimeInterval(3600 * 18))
        let futureInterview = iso.string(from: fixedNow.addingTimeInterval(3600 * 24))
        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.dateFormat = "yyyy-MM-dd"
        let dueDay = dayFmt.string(from: fixedNow.addingTimeInterval(3600 * 48))

        func makeTrackerTask(kind: FamiliarDashboardTile.Kind, title: String, values: [String: String]) throws -> CantripHomeTask {
            let taskID = try XCTUnwrap(FamiliarDashboard.sources.first(where: { $0.kind == kind })?.id)
            let obj: [String: Any] = [
                "id": taskID.uuidString,
                "title": title,
                "prompt": "Brief",
                "enabled": true,
                "schedule": [
                    "kind": "weekdays",
                    "summary": "Every day at 7 AM",
                    "timeZone": "America/Los_Angeles",
                    "weekdays": [1, 2, 3, 4, 5, 6, 7],
                    "hour": 7,
                    "minute": 0,
                ],
                "hasSchedule": true,
                "createdAt": refTime,
                "updatedAt": refTime,
                "state": "succeeded",
                "runs": [],
                "workspace": [
                    "recordLabel": title,
                    "icon": "sun.max",
                    "fields": [],
                    "list": [
                        "titleField": "headline",
                        "subtitleFields": [],
                        "badgeField": NSNull(),
                        "dateField": NSNull(),
                    ],
                    "detailSections": [],
                    "records": [[
                        "id": UUID().uuidString,
                        "values": values,
                        "createdAt": refTime,
                        "updatedAt": refTime,
                    ]],
                ],
            ]
            let data = try JSONSerialization.data(withJSONObject: obj)
            return try JSONDecoder().decode(CantripHomeTask.self, from: data)
        }

        let testEmailA = ["person.one", "example.com"].joined(separator: "@")
        let testEmailB = ["person.two", "example.com"].joined(separator: "@")
        let sensitiveTokens = [
            "Jordan Rivera",
            testEmailA,
            "742 Evergreen Terrace",
            "9876543210",
            "AB12CD",
            "12345",
            "Pacific Health Clinic",
            "485.50",
            "$485.50",
            "Alex Chen",
            testEmailB,
            "500 Market St",
            "Northwind Systems",
            "SFO",
            "NRT",
            "All Nippon",
            "NH7",
        ]

        let allTasks = try [
            makeTrackerTask(kind: .today, title: "Today", values: [
                "reportDate": "2026-12-31",
                "headline": "Meet Jordan Rivera (\(testEmailA)) at 742 Evergreen Terrace · Booking AB12CD · Confirmation 12345 · 9876543210",
                "eventsToday": "2",
                "actionsDue": "1",
                "overallStatus": "Calm",
            ]),
            makeTrackerTask(kind: .bills, title: "Bills", values: [
                "provider": "Pacific Health Clinic",
                "service": "Dental Plan",
                "amount": "485.50",
                "currency": "USD",
                "status": "Due soon",
                "nextDueOn": dueDay,
            ]),
            makeTrackerTask(kind: .followUps, title: "Follow-ups", values: [
                "title": "Reply to Alex Chen (\(testEmailB)) about 500 Market St lease",
                "responsibility": "Me",
                "status": "Needs reply",
            ]),
            makeTrackerTask(kind: .interviews, title: "Interviews", values: [
                "company": "Northwind Systems",
                "stage": "Technical interview scheduled",
                "nextInterviewAt": futureInterview,
            ]),
            makeTrackerTask(kind: .trips, title: "Trips", values: [
                "route": "SFO → NRT",
                "airline": "All Nippon",
                "flightNumber": "NH7",
                "departureAt": futureDeparture,
                "flightStatus": "Changed",
            ]),
        ]

        let glance = FamiliarCarPlayCopy.dashboardGlanceItems(tasks: allTasks, error: nil, now: fixedNow)
        XCTAssertEqual(glance.count, 5)
        XCTAssertEqual(glance.first(where: { $0.id == "today" })?.detail, "2 events · 1 action due")
        XCTAssertEqual(glance.first(where: { $0.id == "bills" })?.detail, "1 due in 7 days")
        XCTAssertEqual(glance.first(where: { $0.id == "followUps" })?.detail, "1 needs you")
        XCTAssertEqual(glance.first(where: { $0.id == "interviews" })?.detail, "1 in progress")
        XCTAssertEqual(glance.first(where: { $0.id == "trips" })?.detail, "1 upcoming · Schedule change")
        for row in glance {
            XCTAssertFalse(FamiliarCarPlayCopy.containsDisallowedPhoneReference(row.detail))
            for token in sensitiveTokens {
                XCTAssertFalse(row.title.localizedCaseInsensitiveContains(token), "Leaked \(token) into title: \(row.title)")
                XCTAssertFalse(row.detail.localizedCaseInsensitiveContains(token), "Leaked \(token) into detail: \(row.detail)")
            }
        }

        // End-to-end check: rendered CPListTemplate menu items never carry personal PII in text/detailText.
        let services = makeServices()
        services.store.setDashboardTasksForTesting(allTasks)
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let driver = MockVoiceDriver(isConfigured: true)
        let interface = MockCarPlayInterface()
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver, services: services, timers: timers, supportsVoiceConversationOS: { true }
        )
        coordinator.connect(interface: interface)
        XCTAssertTrue(coordinator.openMenu())
        let menuTemplate = try XCTUnwrap(interface.topTemplate as? CPListTemplate)
        XCTAssertEqual(menuTemplate.sections.count, 2, "Menu should include both Quick Ask and Glance sections")
        let glanceRendered = menuTemplate.sections[1].items.compactMap { $0 as? CPListItem }
        XCTAssertEqual(glanceRendered.count, 4, "Glance section renders capped dashboard rows")
        let renderedItems = menuTemplate.sections.flatMap { $0.items }.compactMap { $0 as? CPListItem }
        for item in renderedItems {
            let text = item.text ?? ""
            let detail = item.detailText ?? ""
            for token in sensitiveTokens {
                XCTAssertFalse(text.localizedCaseInsensitiveContains(token), "CPListItem.text leaked \(token): \(text)")
                XCTAssertFalse(detail.localizedCaseInsensitiveContains(token), "CPListItem.detailText leaked \(token): \(detail)")
            }
        }
        interface.popToRootTemplate(animated: false, completion: nil)

        // Also verify the 5th tracker (Trips) end-to-end through CPListTemplate.
        services.store.setDashboardTasksForTesting([allTasks[4]])
        XCTAssertTrue(coordinator.openMenu())
        let tripsMenu = try XCTUnwrap(interface.topTemplate as? CPListTemplate)
        XCTAssertEqual(tripsMenu.sections.count, 2)
        let tripsItem = try XCTUnwrap(tripsMenu.sections[1].items.first as? CPListItem)
        XCTAssertEqual(tripsItem.text, "Trips")
        XCTAssertEqual(tripsItem.detailText, "1 upcoming · Schedule change")
        for token in sensitiveTokens {
            XCTAssertFalse((tripsItem.detailText ?? "").localizedCaseInsensitiveContains(token))
        }
        interface.popToRootTemplate(animated: false, completion: nil)
        let secretReply = "Long confidential assistant reply body that must never appear on CPVoiceControlTemplate."
        let root = try XCTUnwrap(interface.rootTemplate as? CPVoiceControlTemplate)
        for state in root.voiceControlStates {
            for variant in state.titleVariants ?? [] {
                XCTAssertFalse(variant.contains(secretReply))
                XCTAssertLessThanOrEqual(variant.count, 32)
            }
        }
        coordinator.disconnect()
    }

    // MARK: - Cold CarPlay -> Phone Polling Lifecycle

    func testColdCarPlayAttachThenPhoneAttachStartsPolling() {
        let services = makeServices()
        defer { services.store.stopPolling() }

        // Cold CarPlay connects first: attaches shared store without starting phone foreground polling.
        XCTAssertFalse(services.store.isPolling)
        services.prepareForCarPlay()
        XCTAssertFalse(services.store.isPolling, "CarPlay launch must not start phone foreground polling")

        // Phone scene opens later and calls attach(to: remoteModel) on the same shared remote.
        services.store.attach(to: services.remoteModel, startPolling: true)
        XCTAssertTrue(services.store.isPolling, "Opening phone after cold CarPlay must start polling")

        // Subsequent CarPlay prepare while phone is active must not stop phone polling.
        services.prepareForCarPlay()
        XCTAssertTrue(services.store.isPolling, "CarPlay attach must leave active phone polling running")

        services.store.stopPolling()
        XCTAssertFalse(services.store.isPolling)
    }

    // MARK: - Places, Display-Ready Artwork & Exclusive Voice Handoff

    func testPlaceExtractionArtworkTraitVariantsAndExclusiveVoiceOwnership() async throws {
        // 1. Place extraction from placeCard: filters bad coords, caps at 12, sanitizes text.
        var rawPlaces: [[String: Any]] = [
            ["id": "bad-lat", "name": "Invalid North", "latitude": 120.0, "longitude": -122.0],
            ["id": "bad-lon", "name": "Invalid West", "latitude": 37.7, "longitude": 200.0],
        ]
        for idx in 1...15 {
            rawPlaces.append([
                "id": "pin-\(idx)",
                "name": "Cafe \(idx)",
                "latitude": 37.77 + Double(idx) * 0.001,
                "longitude": -122.41 - Double(idx) * 0.001,
                "category": "Coffee",
                "address": "\(idx)00 Market St, Account 5556667778",
                "hoursSummary": "Open until 6 PM",
            ])
        }
        let placeMsgJSON = try JSONSerialization.data(withJSONObject: [
            "id": "m-places",
            "role": "assistant",
            "text": "Found cafes nearby.",
            "thinking": "",
            "activities": [],
            "placeCard": [
                "query": "coffee",
                "centerLatitude": 37.7749,
                "centerLongitude": -122.4194,
                "latitudeDelta": 0.05,
                "longitudeDelta": 0.05,
                "places": rawPlaces,
            ],
        ])
        let placeMsg = try JSONDecoder().decode(CantripRemoteMessage.self, from: placeMsgJSON)
        let extracted = FamiliarCarPlayCopy.extractPlaces(from: [placeMsg], maxCount: 12)
        XCTAssertEqual(extracted.count, 12)
        XCTAssertEqual(extracted.first?.title, "Cafe 1")
        XCTAssertFalse(extracted.first?.summary?.contains("5556667778") ?? false)
        XCTAssertTrue(extracted.first?.summary?.contains("••••7778") ?? false)

        // 2. Place extraction from generic `cards` with type == "places".
        let cardMsgJSON = try JSONSerialization.data(withJSONObject: [
            "id": "m-card-places",
            "role": "assistant",
            "text": "Here is a park.",
            "thinking": "",
            "activities": [],
            "cards": [[
                "id": "c-places",
                "type": "places",
                "blocks": [[
                    "type": "map",
                    "pins": [
                        ["id": "park-1", "title": "Bayfront Park", "latitude": 37.8044, "longitude": -122.2712],
                    ],
                ]],
            ]],
        ])
        let cardMsg = try JSONDecoder().decode(CantripRemoteMessage.self, from: cardMsgJSON)
        let cardPins = FamiliarCarPlayCopy.extractPlaces(from: [cardMsg], maxCount: 12)
        XCTAssertEqual(cardPins.count, 1)
        XCTAssertEqual(cardPins.first?.title, "Bayfront Park")

        // Opening Places pushes a CPPointOfInterestTemplate with <= 12 POIs and updates trailing bar buttons.
        let services = makeServices()
        let (timers, suite) = makeTimers()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let driver = MockVoiceDriver(isConfigured: true)
        let interface = MockCarPlayInterface()
        let coordinator = FamiliarCarPlayCoordinator(
            voiceDriver: driver, services: services, timers: timers, supportsVoiceConversationOS: { true }
        )
        coordinator.connect(interface: interface)
        await flushMainActor()
        driver.emit(FamiliarCarPlayVoiceSnapshot(
            state: .listening, isAudioSessionActive: true, isMuted: false, isInterrupted: false,
            unavailableReason: nil, places: extracted
        ))
        if #available(iOS 26.4, *) {
            XCTAssertEqual(coordinator.rootVoiceTemplate?.trailingNavigationBarButtons.count, 2)
        }
        XCTAssertTrue(coordinator.openPlaces())
        let poiTemplate = try XCTUnwrap(interface.topTemplate as? CPPointOfInterestTemplate)
        XCTAssertEqual(poiTemplate.pointsOfInterest.count, 12)

        // 3. Display-ready artwork renders within CarPlay limits with light & dark variants.
        let traits = UITraitCollection(traitsFrom: [
            UITraitCollection(displayScale: 2),
            UITraitCollection(userInterfaceStyle: .dark),
        ])
        let mascot = FamiliarCarPlayArtwork.voiceStateImage(for: .listening, traits: traits)
        XCTAssertLessThanOrEqual(mascot.size.width, FamiliarCarPlayArtwork.maxVoiceStateImageSize.width)
        XCTAssertLessThanOrEqual(mascot.size.height, FamiliarCarPlayArtwork.maxVoiceStateImageSize.height)
        XCTAssertNotNil(mascot.imageAsset)
        let lightVariant = mascot.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .light))
        let darkVariant = mascot.imageAsset?.image(with: UITraitCollection(userInterfaceStyle: .dark))
        XCTAssertNotNil(lightVariant?.cgImage)
        XCTAssertNotNil(darkVariant?.cgImage)

        let buttonImg = FamiliarCarPlayArtwork.actionButtonImage(symbol: "mic.fill", tint: .primary, traits: traits)
        XCTAssertLessThanOrEqual(buttonImg.size.width, CPButtonMaximumImageSize.width)
        XCTAssertLessThanOrEqual(buttonImg.size.height, CPButtonMaximumImageSize.height)

        // 4. Exclusive voice ownership yields the previous scene cleanly.
        var phoneYields = 0
        services.onYieldPhoneVoice = { phoneYields += 1 }
        services.claimVoice(for: .phone)
        XCTAssertEqual(services.activeVoiceOwner, .phone)
        XCTAssertFalse(coordinator.isVoiceRunning, "CarPlay voice yielded when phone claimed voice")

        coordinator.handleTalkTapped()
        await flushMainActor()
        XCTAssertEqual(phoneYields, 1, "Phone voice yielded when CarPlay reclaimed voice")
        XCTAssertEqual(services.activeVoiceOwner, .carPlay)
        XCTAssertTrue(coordinator.isVoiceRunning)

        coordinator.disconnect()
    }
}
