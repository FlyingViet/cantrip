import SwiftUI
import UIKit
import XCTest
@testable import Hermes

private final class QueueViewRequestProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler)
            let (status, data) = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            ))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}

@MainActor
final class CantripQueueViewTests: XCTestCase {
    private let sessionID = "00000000-0000-0000-0000-000000000001"

    private func sessionJSON(sendNow: Bool?, rich: Bool = false) -> [String: Any] {
        var session: [String: Any] = [
            "id": sessionID, "title": "Release build", "workdir": "/tmp",
            "isStreaming": true, "canResume": false, "councilMode": false,
            "queuedCount": rich ? 4 : 2, "supportsQueueRemoval": true,
            "supportsQueueEdit": true, "supportsQueueMerge": true,
            "supportsQueueReorder": true, "supportsQueuePauseControl": true,
            "supportsChildTabs": true,
            "currentTaskSummary": "Verifying code signing and archive settings",
            "queued": rich ? [
                [
                    "id": "queued-1",
                    "text": "(Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)\n\nGoal: Check why the release build failed on the signing step and verify entitlements.\n\nContext:\n- Archive failed after updating provisioning profiles.\n\nDepends on: Active signing check",
                    "handoffSummary": "Fix release build signing entitlements",
                    "dependsOn": ["Active signing check"],
                    "plan": ["kind": "wait", "title": "Fix release build signing entitlements", "reason": "Waits for the active signing check before modifying profiles."],
                ],
                [
                    "id": "queued-2",
                    "text": "Update the README with the new install steps and screenshots for compact and wide layouts.",
                    "mergedCount": 2,
                    "plan": ["kind": "fork", "title": "Update README install steps", "reason": "Documentation changes can run independently in a child tab."],
                ],
                [
                    "id": "queued-3",
                    "text": "Run the nightly snapshot regression suite once the signing build completes.",
                    "batchedWithCount": 2,
                ],
                [
                    "id": "queued-4",
                    "text": "Scheduled wait finished: Simulator benchmark run exited 0.",
                    "isWaitNotice": true,
                    "waitNoticeTitle": "Simulator benchmark wait",
                ],
            ] : [
                ["id": "queued-1", "text": "Skip the watcher and check why the release build failed on the signing step."],
                ["id": "queued-2", "text": "Then update the README with the new install steps."],
            ],
            "messages": [
                ["id": "reply", "role": "assistant", "text": "Waiting on the build watcher…",
                 "thinking": "", "activities": []] as [String: Any],
            ],
        ]
        if let sendNow { session["supportsQueueSendNow"] = sendNow }
        return session
    }

    private func session(sendNow: Bool?, rich: Bool = false) throws -> CantripRemoteSession {
        try JSONDecoder().decode(
            CantripRemoteSession.self,
            from: JSONSerialization.data(withJSONObject: sessionJSON(sendNow: sendNow, rich: rich))
        )
    }

    private func height(_ view: some View, width: CGFloat = 361, size: DynamicTypeSize = .large) -> CGFloat {
        UIHostingController(rootView: view.environment(\.dynamicTypeSize, size))
            .sizeThatFits(in: CGSize(width: width, height: 2_000)).height
    }

    func testSendNowOnlyChangesTheQueueRowWhenOfferedAndSupported() throws {
        let legacy = try session(sendNow: nil)
        let supported = try session(sendNow: true)
        for size in [DynamicTypeSize.large, .accessibility3] {
            let plain = height(CantripQueueButton(session: legacy) {}, size: size)
            XCTAssertEqual(height(CantripQueueButton(session: legacy, sendNow: {}) {}, size: size), plain,
                           accuracy: 0.5, "Older hosts keep the old row")
            XCTAssertEqual(height(CantripQueueButton(session: supported) {}, size: size), plain,
                           accuracy: 0.5, "No action keeps the old row")
        }
    }

    func testSendNowKeepsFullSizeTargetsAtEveryTextSize() throws {
        let supported = try session(sendNow: true)
        let legacy = try session(sendNow: nil)
        for width in [320.0, 393] {
            for size in [DynamicTypeSize.large, .xxxLarge, .accessibility3, .accessibility5] {
                let plain = height(CantripQueueButton(session: legacy) {}, width: width, size: size)
                let row = height(CantripQueueButton(session: supported, sendNow: {}) {}, width: width, size: size)
                XCTAssertGreaterThanOrEqual(row, 44, "\(size) at \(width)")
                if size.isAccessibilitySize {
                    XCTAssertGreaterThanOrEqual(row, plain + 44, "Large text moves Send now below the preview")
                } else {
                    XCTAssertGreaterThanOrEqual(row, plain - 0.5, "\(size) at \(width)")
                }
            }
        }
    }

    func testCompactQueueRowIsOneLineUntilAccessibilitySizes() throws {
        let supported = try session(sendNow: true)
        for width in [320.0, 360.0, 434.0] {
            let regular = height(CantripQueueButton(session: supported, sendNow: {}) {}, width: width)
            let compact = height(CantripQueueButton(session: supported, sendNow: {}, compact: true) {}, width: width)
            XCTAssertGreaterThanOrEqual(compact, 44, "Compact bar keeps a 44 pt touch target at \(width)")
            XCTAssertLessThanOrEqual(compact, 50, "Compact bar stays a clean single row at \(width)")
            XCTAssertLessThan(compact, regular, "Compact bar is tighter than regular two-line bar at \(width)")
        }
        for size in [DynamicTypeSize.accessibility3, .accessibility5] {
            XCTAssertEqual(
                height(CantripQueueButton(session: supported, sendNow: {}, compact: true) {}, size: size),
                height(CantripQueueButton(session: supported, sendNow: {}) {}, size: size),
                accuracy: 0.5, "Large text keeps the full row at \(size)"
            )
        }
    }

    private func configuredModel(rich: Bool = false, waitHeld: Bool = false) async throws -> CantripRemoteModel {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueViewRequestProtocol.self]
        let model = CantripRemoteModel(urlSession: URLSession(configuration: configuration))
        var session = sessionJSON(sendNow: true, rich: rich)
        if waitHeld {
            session["isStreaming"] = false
            session["activeWaitCount"] = 2
            session["activeWaitTitles"] = ["Wait for archive build", "Wait for test runner"]
            session["queueHoldReason"] = "waiting on 2 active waits"
        }
        QueueViewRequestProtocol.handler = { request in
            let list = request.httpMethod == "GET" && request.url?.path == "/api/v1/sessions"
            return (200, try JSONSerialization.data(withJSONObject: list ? ["sessions": [session]] : ["session": session]))
        }
        let configured = await model.configure(
            url: "https://cantrip.example", pairingToken: "unit-queue-token", tailscaleOnly: true
        )
        XCTAssertTrue(configured, model.errorMessage ?? "Configuration failed")
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            QueueViewRequestProtocol.handler = nil
        }
        model.setAppActive(true)
        var attempts = 0
        while !(model.isConnected && model.selectedSession != nil), attempts < 300 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        await model.selectSession(sessionID)
        XCTAssertTrue(model.isConnected, model.errorMessage ?? "Not connected")
        XCTAssertEqual(model.selectedSession?.queued?.count, rich ? 4 : 2)
        return model
    }

    /// The queue row above a stand-in composer, as the chat's input bar shows it.
    private func composer(
        _ session: CantripRemoteSession, compact: Bool = false, isSending: Bool = false, size: DynamicTypeSize = .large
    ) -> some View {
        VStack(spacing: 0) {
            Spacer()
            VStack(spacing: 8) {
                CantripQueueButton(session: session, sendNow: {}, isSendingNow: isSending,
                                   canSendNow: !isSending, compact: compact) {}
                RoundedRectangle(cornerRadius: 22)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 44)
                    .overlay(alignment: .leading) {
                        Text("Message").foregroundStyle(.secondary).padding(.horizontal, 14)
                    }
            }
            .padding(.horizontal).padding(.vertical, 8)
            .background(.bar)
        }
        .dynamicTypeSize(size)
        .background(Color(.systemBackground))
    }

    /// Renders the queue sheet and the composer's queue row across iPhone and iPhone Duo form factors.
    func testQueueSendNowScreenshots() async throws {
        let environment = ProcessInfo.processInfo.environment
        let directory = environment["QUEUE_SEND_NOW_ARTIFACT_DIR"]
            ?? environment["TEST_RUNNER_QUEUE_SEND_NOW_ARTIFACT_DIR"]
        guard let directory, !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_QUEUE_SEND_NOW_ARTIFACT_DIR to render the queue screens.")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let model = try await configuredModel(rich: true)
        let session = try XCTUnwrap(model.selectedSession)

        func capture<V: View>(_ name: String, width: CGFloat = 393, height: CGFloat = 852,
                              style: UIUserInterfaceStyle = .dark, _ view: V) async throws {
            let size = CGSize(width: width, height: height)
            let sizeClass: UIUserInterfaceSizeClass = width < 500 ? .compact : .regular
            let controller = UIHostingController(rootView: view)
            controller.overrideUserInterfaceStyle = style
            controller.traitOverrides.horizontalSizeClass = sizeClass
            let host = UIViewController()
            host.overrideUserInterfaceStyle = style
            host.traitOverrides.horizontalSizeClass = sizeClass
            host.view.backgroundColor = style == .dark ? .black : .systemBackground
            host.addChild(controller)
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.autoresizingMask = []
            host.view.addSubview(controller.view)
            controller.didMove(toParent: host)
            let window = UIWindow(windowScene: scene)
            window.overrideUserInterfaceStyle = style
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            controller.view.frame = CGRect(origin: .zero, size: size)
            try await Task.sleep(for: .milliseconds(600))
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: CGRect(origin: .zero, size: size)).image { _ in
                controller.view.drawHierarchy(in: CGRect(origin: .zero, size: size), afterScreenUpdates: true)
            }
            try XCTUnwrap(image.pngData()).write(to: output.appendingPathComponent("\(name).png"))
        }

        // Standard compact iPhone (393x852)
        try await capture("iphone-queue-sheet-dark", width: 393, height: 852, CantripQueueView(remote: model, sessionID: sessionID))
        try await capture("iphone-queue-sheet-light", width: 393, height: 852, style: .light, CantripQueueView(remote: model, sessionID: sessionID))
        try await capture("iphone-queue-sheet-ax3", width: 393, height: 852, CantripQueueView(remote: model, sessionID: sessionID)
            .dynamicTypeSize(.accessibility3))
        try await capture("iphone-composer-dark", width: 393, height: 260, composer(session))
        try await capture("iphone-composer-light", width: 393, height: 260, style: .light, composer(session))

        // Folded iPhone Duo cover display (360x780)
        try await capture("duo-folded-queue-sheet-dark", width: 360, height: 780, CantripQueueView(remote: model, sessionID: sessionID))
        try await capture("duo-folded-composer-dark", width: 360, height: 220, composer(session, compact: true))

        // Unfolded iPhone Duo wide display (744x640)
        try await capture("duo-unfolded-queue-sheet-dark", width: 744, height: 640, CantripQueueView(remote: model, sessionID: sessionID))
        try await capture("duo-unfolded-queue-sheet-light", width: 744, height: 640, style: .light, CantripQueueView(remote: model, sessionID: sessionID))

        // Active-wait hold banner state
        let waitModel = try await configuredModel(rich: true, waitHeld: true)
        try await capture("iphone-wait-hold-dark", width: 393, height: 852, CantripQueueView(remote: waitModel, sessionID: sessionID))
    }
}
