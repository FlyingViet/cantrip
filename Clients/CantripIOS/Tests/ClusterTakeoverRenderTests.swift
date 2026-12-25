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
    /// Pixels in the notice's one colour, the button's: its words are grey. (A hosted view in a unit test has no accessibility tree to read.)
    private func green(_ window: UIWindow, below top: Int = 0) throws -> Int {
        let format = UIGraphicsImageRendererFormat()
        (format.scale, format.preferredRange) = (1, .standard)
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let drawn = try XCTUnwrap(image.cgImage), (width, height) = (drawn.width, drawn.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(drawn, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return stride(from: top * width * 4, to: bytes.count, by: 4).filter { Int(bytes[$0 + 1]) - max(Int(bytes[$0]), Int(bytes[$0 + 2])) > 40 }.count
    }

    func testOnlyADeviceThatApprovesGetsTheButton() async throws {
        for approves in [true, false] {
            try await shown(try notice(approves: approves).padding().tint(Color(red: 0, green: 0.7, blue: 0))) { window in
                let pixels = try green(window)
                if approves { XCTAssertGreaterThan(pixels, 100) } else { XCTAssertEqual(pixels, 0) }
            }
        }
        // The sheet: nothing left to press once the offer has ended.
        for open in [true, false] {
            let remote = CantripRemoteModel()
            if open { remote.clusterTakeover = Self.takeover }
            try await shown(ClusterTakeoverSheet(remote: remote, takeover: Self.takeover, key: try key(approves: true)).tint(Color(red: 0, green: 0.7, blue: 0))) { window in
                let pixels = try green(window, below: 120) // The bar's Close button has the colour too.
                if open { XCTAssertGreaterThan(pixels, 100) } else { XCTAssertEqual(pixels, 0) }
            }
        }
        XCTAssertFalse(ClusterTakeoverNotice.detail(Self.takeover, approves: true).contains("cantrip cluster promote"))
        XCTAssertTrue(ClusterTakeoverNotice.detail(Self.takeover, approves: false).contains("cantrip cluster promote"))
    }

    func testAnOpenSheetSaysWhyItIsNoLongerNeeded() {
        let t = Self.takeover, remote = CantripRemoteModel()
        XCTAssertNil(ClusterTakeoverSheet.over(t, offer: t, working: false, follows: nil))
        XCTAssertNil(ClusterTakeoverSheet.over(t, offer: nil, working: true, follows: nil), "its own approval ends the offer too")
        XCTAssertTrue(ClusterTakeoverSheet.over(t, offer: nil, working: false, follows: nil)?.hasPrefix("Mac mini is answering") == true)
        XCTAssertTrue(ClusterTakeoverSheet.over(t, offer: nil, working: false, follows: "Studio")?.hasPrefix("Studio is answering") == true)
        (remote.clusterTakeover, remote.takeoverOpen) = (nil, t)
        XCTAssertEqual(remote.takeoverShown, t, "the notice that holds the sheet stays")
        remote.takeoverOpen = nil
        XCTAssertNil(remote.takeoverShown)
    }

    func testTheNoticeWrapsAtTheLargestText() throws {
        func size(_ width: CGFloat, _ type: DynamicTypeSize) throws -> CGSize {
            UIHostingController(rootView: try notice(approves: true).dynamicTypeSize(type)).sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        }
        let plain = try size(361, .large), large = try size(288, .accessibility5)
        XCTAssertLessThan(plain.height, 130)
        XCTAssertGreaterThanOrEqual(plain.height, 44, "the button is at least 44 pt tall")
        XCTAssertLessThanOrEqual(large.width, 288.5)
        XCTAssertGreaterThan(large.height, plain.height * 2)
        // As large as the chat lets it get, on the narrowest phone: a keyboard leaves about 400 pt.
        XCTAssertLessThan(try size(288, .accessibility2).height, 300)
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
        let remote = CantripRemoteModel()
        remote.clusterTakeover = Self.takeover
        let sheet = ClusterTakeoverSheet(remote: remote, takeover: Self.takeover, key: try key(approves: true))
        func form(_ approves: Bool) throws -> some View { Form { try! notice(approves: approves) }.formStyle(.grouped) }
        try await keep("notice", try form(true), height: 220)
        try await keep("notice-no-key", try form(false), height: 220, style: .dark)
        try await keep("notice-large", try form(true), width: 320, height: 760, size: .accessibility5)
        try await keep("sheet", sheet)
        try await keep("sheet-dark", sheet, style: .dark)
        try await keep("sheet-large", sheet, width: 320, height: 1100, size: .accessibility5)
        try await keep("sheet-wide", sheet, width: 744, height: 640)
        try await keep("sheet-over", ClusterTakeoverSheet(remote: CantripRemoteModel(), takeover: Self.takeover, key: try key(approves: true)))
    }
}
