import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// Regression tests verifying macOS Home window startup and repeated view appearances
/// never trigger microphone or speech-recognition authorization requests.
@MainActor
final class MacVoiceAuthorizationTests: XCTestCase {
    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        var micStatusCalls = 0
        var micPromptCalls = 0
        var speechStatusCalls = 0
        var speechPromptCalls = 0

        func client() -> VoiceAuthorizationClient {
            VoiceAuthorizationClient(
                microphoneStatus: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    micStatusCalls += 1
                    return .notDetermined
                },
                requestMicrophoneAccess: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    micPromptCalls += 1
                    return false
                },
                speechStatus: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    speechStatusCalls += 1
                    return .notDetermined
                },
                requestSpeechAccess: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    speechPromptCalls += 1
                    return false
                },
                allowsInteractivePrompts: { true }
            )
        }
    }

    /// Simulates app launch plus repeated test/window appearances: MacHomeWindow.onAppear must
    /// never request microphone or speech permissions automatically.
    func testMacHomeWindowAppearNeverTriggersMicrophoneOrSpeechAuthorization() throws {
        let counter = CallCounter()
        let memory = ServerCredentialStore(read: { _ in nil }, write: { _, _ in }, remove: { _ in })

        for iteration in 0..<3 {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
            let remote = CantripRemoteModel(servers: ServerProfiles(kind: .cantrip, defaults: defaults, credentials: memory))
            let env = HermesEnv(servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: memory),
                                defaults: defaults)
            let navigation = MacHomeNavigation()
            let voice = VoiceController(authorizationClient: counter.client())
            let localStore = DirectLocalStore(
                directory: FileManager.default.temporaryDirectory
                    .appendingPathComponent("voice-auth-mac-\(iteration)-\(UUID().uuidString)"),
                defaults: defaults
            )
            let root = MacHomeWindow(
                env: env,
                remote: remote,
                voice: voice,
                navigation: navigation,
                directLocal: DirectLocalChat(store: localStore)
            )
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 1100, height: 760),
                styleMask: [.titled, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentViewController = NSHostingController(rootView: root)
            window.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))

            navigation.showingInspector.toggle()
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            window.close()

            XCTAssertFalse(voice.hasInitializedAudioResources)
        }

        XCTAssertEqual(counter.micStatusCalls, 0, "Window startup must not query microphone TCC status")
        XCTAssertEqual(counter.micPromptCalls, 0, "Window startup must never request microphone access")
        XCTAssertEqual(counter.speechStatusCalls, 0, "Window startup must not query speech TCC status")
        XCTAssertEqual(counter.speechPromptCalls, 0, "Window startup must never request speech access")
    }
}
