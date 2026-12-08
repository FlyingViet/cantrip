import Foundation
import XCTest
@testable import Hermes

/// Regression tests proving microphone and speech-recognition authorization is strictly
/// preflight-first, never requested automatically on startup or under QA/UI-test/test flags,
/// and never retried in a loop.
@MainActor
final class VoiceAuthorizationTests: XCTestCase {
    private final class MockAuthState: @unchecked Sendable {
        private let lock = NSLock()
        var micStatus: VoicePermissionState = .notDetermined
        var speechStatus: VoicePermissionState = .notDetermined
        var allowsPrompts = true
        var nextMicGrant = false
        var nextSpeechGrant = false
        var updateStatusOnPrompt = true
        var micStatusChecks = 0
        var micPromptCount = 0
        var speechStatusChecks = 0
        var speechPromptCount = 0
        private var pendingMicContinuation: CheckedContinuation<Bool, Never>?
        private var promptEnteredWaiter: CheckedContinuation<Void, Never>?
        var suspendMicPrompt = false

        func client() -> VoiceAuthorizationClient {
            VoiceAuthorizationClient(
                microphoneStatus: { [self] in
                    lock.lock()
                    defer { lock.unlock() }
                    micStatusChecks += 1
                    return micStatus
                },
                requestMicrophoneAccess: { [self] in
                    let shouldSuspend: Bool = {
                        lock.lock()
                        defer { lock.unlock() }
                        micPromptCount += 1
                        return suspendMicPrompt
                    }()
                    if shouldSuspend {
                        return await withCheckedContinuation { cont in
                            let waiter: CheckedContinuation<Void, Never>? = {
                                lock.lock()
                                defer { lock.unlock() }
                                pendingMicContinuation = cont
                                let w = promptEnteredWaiter
                                promptEnteredWaiter = nil
                                return w
                            }()
                            waiter?.resume()
                        }
                    }
                    lock.lock()
                    defer { lock.unlock() }
                    let granted = nextMicGrant
                    if updateStatusOnPrompt {
                        micStatus = granted ? .authorized : .denied
                    }
                    return granted
                },
                speechStatus: { [self] in
                    lock.lock()
                    defer { lock.unlock() }
                    speechStatusChecks += 1
                    return speechStatus
                },
                requestSpeechAccess: { [self] in
                    lock.lock()
                    defer { lock.unlock() }
                    speechPromptCount += 1
                    let granted = nextSpeechGrant
                    if updateStatusOnPrompt {
                        speechStatus = granted ? .authorized : .denied
                    }
                    return granted
                },
                allowsInteractivePrompts: { [self] in
                    lock.lock()
                    defer { lock.unlock() }
                    return allowsPrompts
                }
            )
        }

        func waitForSuspendedMicPrompt() async {
            await withCheckedContinuation { cont in
                let alreadySuspended: Bool = {
                    lock.lock()
                    defer { lock.unlock() }
                    if pendingMicContinuation != nil {
                        return true
                    }
                    promptEnteredWaiter = cont
                    return false
                }()
                if alreadySuspended {
                    cont.resume()
                }
            }
        }

        func finishSuspendedMicPrompt(granted: Bool) {
            lock.lock()
            if updateStatusOnPrompt {
                micStatus = granted ? .authorized : .denied
            }
            let cont = pendingMicContinuation
            pendingMicContinuation = nil
            lock.unlock()
            cont?.resume(returning: granted)
        }
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAutomatedLaunchDetectionCoversUITestQAAndTestFlags() {
        XCTAssertFalse(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["/Applications/Cantrip.app/Contents/MacOS/Cantrip"],
                environment: [:],
                directLocalQAActive: false,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app", "-CantripUITestRemoteURL", "http://127.0.0.1:9999"],
                environment: [:],
                directLocalQAActive: false,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app", "-DirectLocalQA", "YES"],
                environment: [:],
                directLocalQAActive: false,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app"],
                environment: [:],
                directLocalQAActive: true,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app"],
                environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"],
                directLocalQAActive: false,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app"],
                environment: ["CANTRIP_HEADLESS": "1"],
                directLocalQAActive: false,
                isRunningXCTest: false
            )
        )
        XCTAssertTrue(
            VoiceAuthorizationClient.isAutomatedLaunch(
                arguments: ["app"],
                environment: [:],
                directLocalQAActive: false,
                isRunningXCTest: true
            )
        )
    }

    func testVoiceControllerInitAndSettingsRefreshNeverTouchTCC() {
        let auth = MockAuthState()
        let voice = VoiceController(authorizationClient: auth.client())

        XCTAssertEqual(auth.micStatusChecks, 0)
        XCTAssertEqual(auth.micPromptCount, 0)
        XCTAssertEqual(auth.speechStatusChecks, 0)
        XCTAssertEqual(auth.speechPromptCount, 0)
        XCTAssertFalse(voice.hasInitializedAudioResources)
        XCTAssertTrue(voice.canAttemptListening, "Mic button stays interactive before first tap")

        // Changing settings before any voice action must not trigger preflight or prompts.
        voice.refreshAuthorizationStatusIfChecked()
        XCTAssertEqual(auth.micStatusChecks, 0)
        XCTAssertEqual(auth.micPromptCount, 0)
        XCTAssertEqual(auth.speechPromptCount, 0)
    }

    func testAutomatedModeNeverPromptsEvenIfStartListeningIsCalled() async {
        let auth = MockAuthState()
        auth.micStatus = .notDetermined
        auth.allowsPrompts = false

        let voice = VoiceController(authorizationClient: auth.client())
        var started = 0
        voice.onBeginListeningForTests = { _, _ in started += 1 }

        voice.startListening()
        voice.startListening()
        await waitUntil { voice.recognitionError != nil }

        XCTAssertEqual(auth.micPromptCount, 0, "Automated/QA launches must never trigger TCC prompts")
        XCTAssertEqual(auth.speechPromptCount, 0)
        XCTAssertEqual(started, 0)
        XCTAssertFalse(voice.hasInitializedAudioResources)
        XCTAssertNotNil(voice.recognitionError)
    }

    func testDeniedPermissionPreflightsAndNeverPrompts() async {
        let auth = MockAuthState()
        auth.micStatus = .denied
        auth.allowsPrompts = true

        let voice = VoiceController(authorizationClient: auth.client())
        var started = 0
        voice.onBeginListeningForTests = { _, _ in started += 1 }

        voice.startListening()
        await waitUntil { voice.recognitionError != nil }

        XCTAssertEqual(auth.micStatusChecks, 1)
        XCTAssertEqual(auth.micPromptCount, 0)
        XCTAssertEqual(auth.speechPromptCount, 0)
        XCTAssertEqual(started, 0)
        XCTAssertFalse(voice.canAttemptListening)
        XCTAssertNotNil(voice.recognitionError)
    }

    func testExplicitUserActionPromptsOnceAndNeverRetriesEvenIfStatusStaysUndetermined() async {
        let previousEngine = UserDefaults.standard.object(forKey: "hermes.sttEngine")
        UserDefaults.standard.set(SpeechInputEngine.parakeet.rawValue, forKey: "hermes.sttEngine")
        defer {
            if let previousEngine {
                UserDefaults.standard.set(previousEngine, forKey: "hermes.sttEngine")
            } else {
                UserDefaults.standard.removeObject(forKey: "hermes.sttEngine")
            }
        }

        let auth = MockAuthState()
        auth.micStatus = .notDetermined
        auth.nextMicGrant = false
        auth.updateStatusOnPrompt = false // Simulate unreplied/mismatched TCC leaving status undetermined.
        auth.allowsPrompts = true

        let voice = VoiceController(authorizationClient: auth.client())
        var started = 0
        voice.onBeginListeningForTests = { _, _ in started += 1 }

        voice.startListening()
        await waitUntil { voice.recognitionError != nil && !voice.canAttemptListening }
        for _ in 0..<4 {
            voice.startListening()
        }
        try? await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(auth.micPromptCount, 1, "Must prompt at most once; never enter a retry loop")
        XCTAssertEqual(auth.speechPromptCount, 0, "Parakeet must not prompt for Apple Speech")
        XCTAssertEqual(started, 0)
        XCTAssertFalse(voice.canAttemptListening)

        // If the user later grants permission in System Settings, preflight re-enables voice without prompting.
        auth.micStatus = .authorized
        voice.refreshAuthorizationStatusIfChecked()
        XCTAssertTrue(voice.authorized)
        XCTAssertTrue(voice.canAttemptListening)

        voice.startListening()
        XCTAssertEqual(started, 1)
        XCTAssertEqual(auth.micPromptCount, 1)
    }

    func testInFlightPromptCoalescesAndStartsOnGrantUnlessCancelled() async {
        let previousEngine = UserDefaults.standard.object(forKey: "hermes.sttEngine")
        UserDefaults.standard.set(SpeechInputEngine.parakeet.rawValue, forKey: "hermes.sttEngine")
        defer {
            if let previousEngine {
                UserDefaults.standard.set(previousEngine, forKey: "hermes.sttEngine")
            } else {
                UserDefaults.standard.removeObject(forKey: "hermes.sttEngine")
            }
        }

        let auth = MockAuthState()
        auth.micStatus = .notDetermined
        auth.suspendMicPrompt = true
        auth.allowsPrompts = true

        let voice = VoiceController(authorizationClient: auth.client())
        var started = 0
        voice.onBeginListeningForTests = { _, _ in started += 1 }

        voice.startListening()
        await auth.waitForSuspendedMicPrompt()
        // A second tap while the first OS modal is still awaiting user input must not fire another prompt.
        voice.startListening()
        XCTAssertEqual(auth.micPromptCount, 1)

        auth.finishSuspendedMicPrompt(granted: true)
        await waitUntil { started == 1 && voice.authorized }
        XCTAssertEqual(started, 1)
        XCTAssertTrue(voice.authorized)

        // Cancelling mid-prompt updates authorization when granted without unexpectedly starting capture.
        let cancelledAuth = MockAuthState()
        cancelledAuth.micStatus = .notDetermined
        cancelledAuth.suspendMicPrompt = true
        cancelledAuth.allowsPrompts = true
        let cancelledVoice = VoiceController(authorizationClient: cancelledAuth.client())
        var cancelledStarts = 0
        cancelledVoice.onBeginListeningForTests = { _, _ in cancelledStarts += 1 }

        cancelledVoice.startListening()
        await cancelledAuth.waitForSuspendedMicPrompt()
        cancelledVoice.stopListening(finalize: false)
        cancelledAuth.finishSuspendedMicPrompt(granted: true)
        await waitUntil { cancelledVoice.authorized }
        XCTAssertTrue(cancelledVoice.authorized)
        XCTAssertEqual(cancelledStarts, 0)
    }

    func testDuplexControllerPreflightsAndNeverPromptsInAutomatedModeOrRetries() async {
        let remote = CantripRemoteModel()
        let auth = MockAuthState()
        auth.micStatus = .notDetermined
        auth.allowsPrompts = false

        let controller = DuplexVoiceController()
        controller.authorizationClient = auth.client()
        controller.statusFetcher = { _ in
            CantripDuplexVoiceStatus(
                enabled: true,
                configured: true,
                reachable: true,
                fallbackToOnDevice: false,
                workerURL: "https://example.invalid:8766",
                reason: nil
            )
        }
        controller.webSocketRequestBuilder = { _ in
            URLRequest(url: URL(string: "wss://example.invalid/api/v1/voice/duplex")!)
        }

        var fallbacks = 0
        await controller.start(remote: remote) { fallbacks += 1 }

        XCTAssertEqual(auth.micStatusChecks, 1)
        XCTAssertEqual(auth.micPromptCount, 0, "Duplex voice must not prompt under automated launch")
        XCTAssertEqual(fallbacks, 1)
        XCTAssertTrue(controller.mode.isFallback)

        // Interactive mode with denied prompt still prompts at most once across repeated starts.
        auth.allowsPrompts = true
        auth.nextMicGrant = false
        auth.updateStatusOnPrompt = false
        await controller.start(remote: remote) { fallbacks += 1 }
        await controller.start(remote: remote) { fallbacks += 1 }

        XCTAssertEqual(auth.micPromptCount, 1, "Duplex voice must never retry microphone prompts in a loop")
        XCTAssertEqual(fallbacks, 3)
    }
}
