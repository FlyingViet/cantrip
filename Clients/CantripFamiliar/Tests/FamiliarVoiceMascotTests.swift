import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// The mascot in a call, on the home screen and in chat: which pose stands for which state, that it
/// moves by itself (and with the voice in a call), and that it holds still with Reduce Motion or
/// while its page is covered.
@MainActor
final class FamiliarVoiceMascotTests: XCTestCase {
    func testEachStateHasItsOwnPoseAndFollowsTheRightVoice() {
        func presence(_ state: DuplexVoiceController.AssistantState, muted: Bool = false, interrupted: Bool = false) -> DuplexVoicePresence {
            .resolve(assistant: state, isMuted: muted, isInterrupted: interrupted)
        }
        XCTAssertEqual(presence(.listening), .listening)
        XCTAssertEqual(presence(.thinking), .thinking)
        XCTAssertEqual(presence(.speaking), .speaking)
        XCTAssertEqual(presence(.speaking, muted: true), .muted)
        XCTAssertEqual(presence(.listening, muted: true, interrupted: true), .interrupted)
        XCTAssertEqual(DuplexVoicePresence.allCases.map(\.mood), [.listening, .thinking, .speaking, .sleeping, .concerned])
        XCTAssertEqual(DuplexVoicePresence.allCases.map { $0.badge != nil }, [false, true, false, true, true])

        func level(_ presence: DuplexVoicePresence) -> Double { presence.level(mic: 0.1, playback: 0.05) }
        XCTAssertEqual(level(.listening), 0.6, accuracy: 0.001, "listening follows the microphone")
        XCTAssertEqual(level(.speaking), 0.3, accuracy: 0.001, "speaking follows the playback")
        XCTAssertEqual([level(.thinking), level(.muted), level(.interrupted)], [0, 0, 0])
        XCTAssertEqual(DuplexVoicePresence.listening.level(mic: 9, playback: 0), 1)
    }

    private func window(_ view: some View, reduceMotion: Bool, size: CGSize = CGSize(width: 200, height: 200)) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view
            .environment(\._accessibilityReduceMotion, reduceMotion)
            .environment(\.scenePhase, .active))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            window.rootViewController = nil
        }
        return window
    }

    private func frame(_ window: UIWindow) throws -> [UInt8] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let source = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: source.width * source.height)
        pixels.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: source.width, height: source.height, bitsPerComponent: 8,
                      bytesPerRow: source.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?
                .draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        }
        return pixels
    }

    private func changed(_ a: [UInt8], _ b: [UInt8]) -> Int {
        zip(a, b).filter { abs(Int($0) - Int($1)) > 6 }.count
    }

    /// Pixels that differ between frames a moment apart, for a view nobody touches.
    private func drift(_ view: some View, reduceMotion: Bool, size: CGSize = CGSize(width: 200, height: 200)) async throws -> Int {
        let window = try window(view, reduceMotion: reduceMotion, size: size)
        try await Task.sleep(for: .milliseconds(500)) // check:allow-timer: the first frame draws
        let first = try frame(window)
        XCTAssertGreaterThan(Set(first).count, 20, "the mascot isn't drawn")
        var most = 0
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(230)) // check:allow-timer: time passing is what is measured
            most = max(most, changed(first, try frame(window)))
        }
        return most
    }

    func testMascotMovesOverTimeAndHoldsStillWithReduceMotion() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled)
        for presence in DuplexVoicePresence.allCases {
            let moving = try await drift(DuplexVoiceMascot(presence: presence, size: 168), reduceMotion: false)
            let still = try await drift(DuplexVoiceMascot(presence: presence, size: 168), reduceMotion: true)
            print("mascot \(presence): \(moving) pixels change over time, \(still) with Reduce Motion")
            XCTAssertGreaterThan(moving, 60, "\(presence) doesn't move")
            XCTAssertEqual(still, 0, "\(presence) moves with Reduce Motion")
        }
    }

    func testMascotMovesWithTheVoiceAndHoldsStillWithReduceMotion() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled)
        for presence in [DuplexVoicePresence.listening, .speaking] {
            for reduceMotion in [false, true] {
                // The same moment and no halo, so only the mascot's own answer to the level is counted.
                var frames: [[UInt8]] = []
                for level in [0, 0.5, 1] {
                    let window = try window(DuplexVoiceMascot(presence: presence, level: level, size: 168, tint: .clear, frameTime: 1.3),
                                            reduceMotion: reduceMotion)
                    try await Task.sleep(for: .milliseconds(400)) // check:allow-timer: the frame draws
                    frames.append(try frame(window))
                }
                let (half, full) = (changed(frames[0], frames[1]), changed(frames[0], frames[2]))
                print("mascot \(presence), Reduce Motion \(reduceMotion): \(half) pixels differ at half level, \(full) at full")
                if reduceMotion {
                    XCTAssertEqual([half, full], [0, 0], "\(presence) follows the voice with Reduce Motion")
                } else {
                    XCTAssertGreaterThan(half, 60, "\(presence) ignores the voice")
                    XCTAssertGreaterThan(full, half, "a louder voice moves \(presence) more")
                }
            }
        }
    }

    // MARK: - Home screen and chat

    private static func session(streaming: Bool = false, waiting: Int = 0, lastRole: String? = nil) throws -> CantripRemoteSession {
        let messages: [[String: Any]] = lastRole.map { [["id": UUID().uuidString, "role": $0, "text": "Hi", "thinking": "", "activities": []]] } ?? []
        let object: [String: Any] = ["id": CantripFamiliarIdentity.sessionID, "title": "Familiar", "workdir": "/tmp",
                                     "isStreaming": streaming, "canResume": false, "councilMode": false, "queuedCount": 0,
                                     "isFamiliar": true, "pendingInputCount": waiting, "messages": messages]
        return try JSONDecoder().decode(CantripRemoteSession.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testCompanionPoseFollowsTheConversation() throws {
        func mood(_ session: CantripRemoteSession?, connected: Bool = true, error: Bool = false) -> CantripMascotMood {
            FamiliarMascot.mood(session: session, isConnected: connected, hasError: error)
        }
        XCTAssertEqual(mood(nil), .idle)
        XCTAssertEqual(mood(try Self.session()), .idle)
        XCTAssertEqual(mood(try Self.session(), connected: false), .sleeping)
        XCTAssertEqual(mood(try Self.session(streaming: true, lastRole: "user")), .thinking)
        XCTAssertEqual(mood(try Self.session(streaming: true, lastRole: "assistant")), .writing)
        XCTAssertEqual(mood(try Self.session(waiting: 1)), .curious, "it's waiting for an answer")
        XCTAssertEqual(mood(try Self.session(lastRole: "error")), .concerned)
        XCTAssertEqual(mood(try Self.session(), error: true), .concerned)
    }

    /// The real home screen and chat, open and idle: their mascot moves, and stops with Reduce Motion
    /// or once a call or another page covers it.
    func testHomeAndChatShowAMovingMascotOnlyWhileVisible() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled)
        let remote = CantripRemoteModel()
        let size = CGSize(width: 393, height: 760)
        func store(chatVisible: Bool = false, inCall: Bool = false) -> FamiliarStore {
            let store = FamiliarStore()
            store.isCompanionVisible = chatVisible
            store.showingVoiceMode = inCall
            return store
        }
        func home(_ store: FamiliarStore) -> some View { FamiliarHomeScreen(store: store, remote: remote) }
        func chat(_ store: FamiliarStore) -> some View { FamiliarCompanionBand(store: store, remote: remote) }

        let homeMoves = try await drift(home(store()), reduceMotion: false, size: size)
        let homeStill = try await drift(home(store()), reduceMotion: true, size: size)
        let homeCovered = try await drift(home(store(inCall: true)), reduceMotion: false, size: size)
        print("home: \(homeMoves) pixels change over time, \(homeStill) with Reduce Motion, \(homeCovered) under a call")
        let chatMoves = try await drift(chat(store(chatVisible: true)), reduceMotion: false)
        let chatStill = try await drift(chat(store(chatVisible: true)), reduceMotion: true)
        let chatHidden = try await drift(chat(store()), reduceMotion: false)
        let chatCovered = try await drift(chat(store(chatVisible: true, inCall: true)), reduceMotion: false)
        print("chat: \(chatMoves) pixels change over time, \(chatStill) with Reduce Motion, \(chatHidden) under home, \(chatCovered) under a call")
        XCTAssertGreaterThan(homeMoves, 20, "the home screen has no living mascot")
        XCTAssertGreaterThan(chatMoves, 10, "the chat has no living mascot")
        XCTAssertEqual([homeStill, homeCovered, chatStill, chatHidden, chatCovered], [0, 0, 0, 0, 0])
    }

    private func picture(_ window: UIWindow, _ name: String) {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// An empty chat keeps its mascot when the keyboard or a short pane leaves little room.
    /// Counted below the chat's header, which has a mascot of its own.
    func testEmptyChatKeepsItsMascotWhenShort() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.isLowPowerModeEnabled)
        for height in [760.0, 330] {
            let remote = CantripRemoteModel()
            remote.selectedSessionID = CantripFamiliarIdentity.sessionID
            remote.apply(try Self.session())
            let store = FamiliarStore()
            store.isCompanionVisible = true
            let window = try window(FamiliarChatView(store: store, remote: remote).background(Color.white),
                                    reduceMotion: false, size: CGSize(width: 393, height: height))
            try await Task.sleep(for: .milliseconds(900)) // check:allow-timer: the chat lays out and draws
            let skipped = 393 * 90
            let first = try frame(window)
            var most = 0
            for _ in 0..<4 {
                try await Task.sleep(for: .milliseconds(230)) // check:allow-timer: time passing is what is measured
                most = max(most, changed(Array(first.dropFirst(skipped)), Array(try frame(window).dropFirst(skipped))))
            }
            picture(window, "empty-chat-\(Int(height))")
            print("empty chat, \(Int(height)) pt tall: \(most) pixels change over time")
            XCTAssertGreaterThan(most, 20, "an empty chat \(Int(height)) pt tall has no living mascot")
        }
    }
}
