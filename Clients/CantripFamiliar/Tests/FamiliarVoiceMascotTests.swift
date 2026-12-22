import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// The mascot in a call: which pose stands for which state, that it moves by itself and with the
/// voice, and that it holds still with Reduce Motion.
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

    private func window(_ mascot: DuplexVoiceMascot, reduceMotion: Bool) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 200, height: 200)
        window.rootViewController = UIHostingController(rootView: mascot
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

    /// Pixels that differ between frames a moment apart, for a mascot nobody is talking to.
    private func drift(_ presence: DuplexVoicePresence, reduceMotion: Bool) async throws -> Int {
        let window = try window(DuplexVoiceMascot(presence: presence, size: 168), reduceMotion: reduceMotion)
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
            let moving = try await drift(presence, reduceMotion: false)
            let still = try await drift(presence, reduceMotion: true)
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
}
