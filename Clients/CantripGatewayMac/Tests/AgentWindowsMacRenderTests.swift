import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// The Background Windows sheet at the Mac's size, for review. Set TEST_RUNNER_AGENT_WINDOWS_SHOTS
/// (pass TEST_RUNNER_TEST_RUNNER_… to xcodebuild) to a folder.
@MainActor
final class AgentWindowsMacRenderTests: XCTestCase {
    func testBackgroundWindowsMacScreenshots() async throws {
        guard let directory = ProcessInfo.processInfo.environment["TEST_RUNNER_AGENT_WINDOWS_SHOTS"], !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_AGENT_WINDOWS_SHOTS to render the sheet.")
        }
        for screen in ["windows", "one", "off", "locked"] {
            let size = CGSize(width: 860, height: 660)
            let host = NSHostingView(rootView: CantripAgentWindowsFixtureScreen(screen: screen, remote: CantripRemoteModel())
                .frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = host
            defer { window.close() }
            window.orderFront(nil)
            try await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let output = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: output.appendingPathComponent("mac-\(screen).png"))
        }
    }
}
