import SwiftUI
import UIKit
import XCTest
@testable import Hermes

private final class TurnActivityIOSProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Task { @MainActor in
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
}

/// Verifies Option 1 Activity Strip & Inspector -> Activity across Cantrip iOS (folded iPhone,
/// folded Inspector sheet, AX3 dynamic type) and unfolded iPhone Duo without altering Familiar.
@MainActor
final class CantripTurnActivityRenderTests: XCTestCase {
    private let tabID = "60000000-0000-0000-0000-000000000202"

    private func fixture() async throws -> CantripRemoteModel {
        let suite = "CantripTurnActivityRenderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var store: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { store[$0] },
            write: { store[$0] = $1 },
            remove: { store.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let server = try profiles.add(ServerDraft(
            name: "work-mac.cantrip.example",
            url: "https://work-mac.cantrip.example",
            credential: "tok-ios",
            tailscaleOnly: true
        ))
        try profiles.select(server)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TurnActivityIOSProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)

        let base: TimeInterval = Date().timeIntervalSince1970 - 690
        var timeline2: [[String: Any]] = [
            [
                "id": "reasoning:1",
                "kind": "reasoning",
                "title": "Audit transcript row spacing & Inspector binding",
                "detail": "Check desktop, Web, Windows, and Cantrip iOS/Duo.",
                "state": "completed",
                "startedAt": base + 420,
                "finishedAt": base + 420,
                "timelineAt": base + 420,
                "sequence": 1,
                "stepNumber": 1,
            ],
        ]
        for i in 1...4 {
            timeline2.append([
                "id": "build:fail-\(i)",
                "kind": "build",
                "title": "swift test",
                "project": "SampleRepo",
                "state": "failed",
                "startedAt": base + 420 + Double(i * 4),
                "finishedAt": base + 420 + Double(i * 4 + 3),
                "timelineAt": base + 420 + Double(i * 4 + 3),
                "sequence": i + 1,
                "durationSeconds": 3.0,
                "exitCode": 1,
                "logText": "Test Case 'Attempt\(i)' failed.",
            ])
        }
        timeline2.append(contentsOf: [
            [
                "id": "build:pass-1",
                "kind": "build",
                "title": "swift test",
                "project": "SampleRepo",
                "state": "succeeded",
                "startedAt": base + 465,
                "finishedAt": base + 519,
                "timelineAt": base + 519,
                "sequence": 10,
                "durationSeconds": 54.0,
                "exitCode": 0,
                "logText": "Executed 184 tests, with 0 failures.",
            ],
            [
                "id": "consult:c-ui-1",
                "kind": "consultation",
                "title": "Consulted @Design Critic",
                "detail": "Review folded & unfolded Duo screenshots",
                "state": "completed",
                "startedAt": base + 470,
                "finishedAt": base + 583,
                "timelineAt": base + 583,
                "sequence": 11,
                "durationSeconds": 113.0,
                "agentName": "Design Critic",
                "delegationID": "c-ui-1",
                "tabID": "tab-ui",
                "isAsk": true,
                "fullOutput": "**GO** — Clean hierarchy and zero clipping.",
            ],
            [
                "id": "consult:c-sec-2",
                "kind": "consultation",
                "title": "Consulted @Security Auditor",
                "detail": "Re-verify commit diff before pushing to main",
                "state": "working",
                "startedAt": base + 630,
                "timelineAt": base + 630,
                "sequence": 12,
                "agentName": "Security Auditor",
                "delegationID": "c-sec-2",
                "tabID": "tab-sec",
                "isAsk": true,
            ],
        ])

        let tabPayload = try JSONSerialization.data(withJSONObject: [
            "session": [
                "id": tabID,
                "title": "Cantrip",
                "workdir": "/tmp/sample-repo",
                "isStreaming": true,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": false,
                "isCantripHome": false,
                "backend": "Copilot",
                "supportsMessageReplies": true,
                "messages": [
                    [
                        "id": "u1",
                        "role": "user",
                        "text": "Clean up Cantrip's turn activity chrome and add timestamps everywhere.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base - 30,
                    ],
                    [
                        "id": "a1",
                        "role": "assistant",
                        "text": "Consolidated Reasoning, Working, Smart Build cards, and Agent Consultations into one quiet Activity strip per turn.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base,
                        "completedAt": base + 95,
                        "activityTimeline": [
                            [
                                "id": "reasoning:1",
                                "kind": "reasoning",
                                "title": "Inspect transcript layouts",
                                "state": "completed",
                                "startedAt": base + 2,
                                "finishedAt": base + 2,
                                "timelineAt": base + 2,
                                "sequence": 1,
                            ],
                            [
                                "id": "consult:c-1",
                                "kind": "consultation",
                                "title": "Consulted @Design Critic",
                                "detail": "Initial review",
                                "state": "completed",
                                "startedAt": base + 10,
                                "finishedAt": base + 90,
                                "timelineAt": base + 90,
                                "sequence": 2,
                                "durationSeconds": 80.0,
                                "agentName": "Design Critic",
                                "delegationID": "c-1",
                                "tabID": "tab-ui",
                                "isAsk": true,
                                "fullOutput": "Looks clean.",
                            ],
                        ],
                    ],
                    [
                        "id": "u2",
                        "role": "user",
                        "text": "Run swift test and re-verify before pushing.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 400,
                    ],
                    [
                        "id": "a2",
                        "role": "assistant",
                        "text": "Tests are green and updated screenshots are captured. Waiting on final review sign-off now.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 418,
                        "activityTimeline": timeline2,
                    ],
                ],
            ],
        ])

        let listPayload = try JSONSerialization.data(withJSONObject: [
            "sessions": [[
                "id": tabID,
                "title": "Cantrip",
                "workdir": "/tmp/sample-repo",
                "isStreaming": true,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": false,
                "backend": "Copilot",
            ]],
            "sections": [],
            "home": [
                "id": "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D",
                "title": "Cantrip Home",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": true,
                "isCantripHome": true,
                "backend": "Copilot",
            ],
        ])

        TurnActivityIOSProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/sessions" { return (200, listPayload) }
            if path.contains(self.tabID) { return (200, tabPayload) }
            return (200, Data("{}".utf8))
        }

        remote.setAppActive(true)
        await remote.refresh()
        if let load = remote.showSession(tabID) {
            await remote.loadSession(load)
        }
        return remote
    }

    private func renderPNG<V: View>(
        _ view: V,
        size: CGSize,
        scene: UIWindowScene,
        style: UIUserInterfaceStyle = .dark,
        contentSize: UIContentSizeCategory = .large
    ) async throws -> Data {
        let host = UIHostingController(rootView: view.preferredColorScheme(style == .dark ? .dark : .light))
        host.overrideUserInterfaceStyle = style
        host.traitOverrides.preferredContentSizeCategory = contentSize
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = style
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(500))
        host.view.layoutIfNeeded()
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        let img = renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        return try XCTUnwrap(img.pngData())
    }

    func testIOSAndDuoOption1ActivityScreenshots() async throws {
        let remote = try await fixture()
        let session = try XCTUnwrap(remote.selectedSession)
        let a2 = try XCTUnwrap(session.transcript.first(where: { $0.id == "a2" }))
        let model = CantripTurnActivityModel.make(
            message: a2,
            sessionID: session.id,
            foldedConsultations: [],
            streaming: true,
            isLocalPrivate: false
        )
        XCTAssertEqual(model.resolvedEarlierFailedBuilds.count, 4)
        XCTAssertTrue(model.isRunning)

        let env = ProcessInfo.processInfo.environment
        let outPath = env["OPTION1_QA_DIR"] ?? env["SIMCTL_CHILD_OPTION1_QA_DIR"]
        guard let outPath, !outPath.isEmpty else { return }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let outDir = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        try await renderPNG(Option1IOSChatHarness(remote: remote, sessionID: session.id), size: CGSize(width: 393, height: 852), scene: scene)
            .write(to: outDir.appendingPathComponent("ios-folded-chat-dark.png"))
        try await renderPNG(Option1IOSSheetHarness(remote: remote, inspectedID: "a2"), size: CGSize(width: 393, height: 852), scene: scene)
            .write(to: outDir.appendingPathComponent("ios-folded-sheet-dark.png"))
        try await renderPNG(Option1DuoUnfoldedHarness(remote: remote, sessionID: session.id, inspectedID: "a2"), size: CGSize(width: 960, height: 820), scene: scene)
            .write(to: outDir.appendingPathComponent("ios-duo-unfolded-dark.png"))
        try await renderPNG(Option1IOSAX3Harness(remote: remote, sessionID: session.id), size: CGSize(width: 393, height: 852), scene: scene, contentSize: .accessibilityExtraLarge)
            .write(to: outDir.appendingPathComponent("ios-ax3-strip-dark.png"))
    }
}

private struct Option1IOSChatHarness: View {
    @ObservedObject var remote: CantripRemoteModel
    let sessionID: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let messages = remote.selectedSession?.transcript ?? []
        let folded = CantripTurnActivityModel.foldConsultations(in: messages)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ForEach(messages.filter { !folded.foldedIDs.contains($0.id) }) { msg in
                    let turn = ChatTurn(
                        role: msg.role == "user" ? .user : .assistant,
                        text: msg.presentedText,
                        streaming: msg.id == "a2",
                        executionLane: .cantrip
                    )
                    TurnView(
                        turn: turn,
                        remote: remote,
                        cantripSessionID: sessionID,
                        remoteMessage: msg,
                        onOpenActivity: {},
                        foldedConsultations: folded.byOwner[msg.id] ?? [],
                        isActivityInspected: false
                    )
                }
            }
            .padding(16)
        }
        .background(CantripHomeTheme.canvasSurface(for: colorScheme))
    }
}

private struct Option1IOSAX3Harness: View {
    @ObservedObject var remote: CantripRemoteModel
    let sessionID: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let messages = (remote.selectedSession?.transcript ?? []).suffix(2)
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(messages)) { msg in
                    let turn = ChatTurn(
                        role: msg.role == "user" ? .user : .assistant,
                        text: msg.role == "user" ? "Run swift test." : "Tests passed cleanly.",
                        streaming: msg.id == "a2",
                        executionLane: .cantrip
                    )
                    TurnView(
                        turn: turn,
                        remote: remote,
                        cantripSessionID: sessionID,
                        remoteMessage: msg,
                        onOpenActivity: {},
                        foldedConsultations: [],
                        isActivityInspected: false
                    )
                }
            }
            .padding(14)
        }
        .background(CantripHomeTheme.canvasSurface(for: colorScheme))
    }
}

private struct Option1IOSSheetHarness: View {
    @ObservedObject var remote: CantripRemoteModel
    @State var segment: CantripInspectorSegment = .activity
    @State var spaceID: String? = nil
    @State var inspectedID: String?

    init(remote: CantripRemoteModel, inspectedID: String?) {
        self.remote = remote
        _inspectedID = State(initialValue: inspectedID)
    }

    var body: some View {
        CantripHomeInspectorView(
            remote: remote,
            segment: $segment,
            selectedSpaceID: $spaceID,
            inspectedActivityMessageID: $inspectedID,
            onOpenTab: { _ in },
            onOpenHomeChat: { _ in },
            onSendToHomeChat: { _ in },
            onOpenBackground: { _ in },
            onOpenTasks: {},
            onOpenSpaceFullScreen: { _ in },
            onClose: {},
            showsCloseButton: true
        )
    }
}

private struct Option1DuoUnfoldedHarness: View {
    @ObservedObject var remote: CantripRemoteModel
    let sessionID: String
    @State var segment: CantripInspectorSegment = .activity
    @State var spaceID: String? = nil
    @State var inspectedID: String?

    init(remote: CantripRemoteModel, sessionID: String, inspectedID: String?) {
        self.remote = remote
        self.sessionID = sessionID
        _inspectedID = State(initialValue: inspectedID)
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            Option1IOSChatHarness(remote: remote, sessionID: sessionID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle()
                .fill(CantripHomeTheme.hairline(for: colorScheme))
                .frame(width: 1)
            Option1IOSSheetHarness(remote: remote, inspectedID: inspectedID)
                .frame(width: 340)
        }
    }
}
