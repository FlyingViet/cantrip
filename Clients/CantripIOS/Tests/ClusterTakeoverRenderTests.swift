import SwiftUI
import UIKit
import XCTest
@testable import Hermes

/// The takeover above the chat and the sheet that asks for Face ID: what each device may do, large text, review renders.
@MainActor
final class ClusterTakeoverRenderTests: XCTestCase {
    private static let takeover = CantripClusterTakeover(id: "desk-b", name: "Studio", from: "desk-a", fromName: "Mac mini")

    private func key(approves: Bool) throws -> ClusterApprovalKey {
        final class Box { var text: String? }
        let box = Box()
        var key = ClusterApprovalKey()
        (key.read, key.write) = ({ box.text }, { box.text = $0 })
        if approves { _ = try key.create(name: "Phone") }
        return key
    }
    private func notice(approves: Bool) throws -> ClusterTakeoverNotice {
        ClusterTakeoverNotice(remote: CantripRemoteModel(), takeover: Self.takeover, key: try key(approves: approves))
    }
    private func shown(_ view: some View, width: CGFloat = 393, height: CGFloat = 640, style: UIUserInterfaceStyle = .light, size: DynamicTypeSize = .large,
                       _ look: (UIWindow) throws -> Void) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: height)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = UIHostingController(rootView: view.dynamicTypeSize(size))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(500)) // check:allow-timer: a render needs a moment to settle
        window.layoutIfNeeded()
        try look(window)
    }
    private func labels(_ root: NSObject) -> [String] {
        let here = [root.accessibilityLabel].compactMap { $0 }
        let inside = (root.accessibilityElements ?? []).compactMap { $0 as? NSObject } + ((root as? UIView)?.subviews ?? [])
        return here + inside.flatMap(labels)
    }

    func testOnlyADeviceThatApprovesGetsTheButton() async throws {
        for approves in [true, false] {
            try await shown(try notice(approves: approves).padding()) { window in
                let said = labels(window)
                XCTAssertTrue(said.contains { $0.contains("Mac mini doesn't answer") }, "\(said)")
                XCTAssertEqual(said.contains { $0.contains("Take Over") }, approves, "\(said)")
                XCTAssertEqual(said.contains { $0.contains("cantrip cluster promote") }, !approves, "\(said)")
            }
        }
    }

    func testTheNoticeWrapsAtTheLargestText() throws {
        func size(_ width: CGFloat, _ type: DynamicTypeSize) throws -> CGSize {
            UIHostingController(rootView: try notice(approves: true).dynamicTypeSize(type)).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        }
        let plain = try size(361, .large), large = try size(288, .accessibility5)
        XCTAssertLessThan(plain.height, 130)
        XCTAssertLessThanOrEqual(large.width, 288.5)
        XCTAssertGreaterThan(large.height, plain.height * 2)
    }

    /// Set TEST_RUNNER_TAKEOVER_ARTIFACT_DIR to keep the images as files too.
    func testRenders() async throws {
        let folder = ProcessInfo.processInfo.environment["TAKEOVER_ARTIFACT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        func keep(_ name: String, _ view: some View, width: CGFloat = 393, height: CGFloat = 640, style: UIUserInterfaceStyle = .light, size: DynamicTypeSize = .large) async throws {
            try await shown(view, width: width, height: height, style: style, size: size) { window in
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let data = try XCTUnwrap(image.pngData())
                XCTAssertGreaterThan(data.count, 5_000, name)
                try folder.map { try data.write(to: $0.appendingPathComponent("takeover-\(name).png")) }
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                (attachment.name, attachment.lifetime) = ("takeover-\(name)", .keepAlways)
                add(attachment)
            }
        }
        let sheet = ClusterTakeoverSheet(remote: CantripRemoteModel(), takeover: Self.takeover, key: try key(approves: true))
        func form(_ approves: Bool) throws -> some View { Form { try! notice(approves: approves) }.formStyle(.grouped) }
        try await keep("notice", try form(true), height: 220)
        try await keep("notice-no-key", try form(false), height: 220, style: .dark)
        try await keep("notice-large", try form(true), width: 320, height: 760, size: .accessibility5)
        try await keep("sheet", sheet)
        try await keep("sheet-dark", sheet, style: .dark)
        try await keep("sheet-large", sheet, width: 320, height: 1100, size: .accessibility5)
        try await keep("sheet-wide", sheet, width: 744, height: 640)
    }
}
