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

    func testInspectorReasoningTabAndInlineChipScreenshots() async throws {
        let suite = "CantripReasoningInspectorTests.\(UUID().uuidString)"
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
            credential: "tok-reasoning",
            tailscaleOnly: true
        ))
        try profiles.select(server)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TurnActivityIOSProtocol.self]
        let remote = CantripRemoteModel(urlSession: URLSession(configuration: config), servers: profiles)

        let msg1ID = "11111111-1111-4111-8111-111111111111"
        let msg2ID = "22222222-2222-4222-8222-222222222222"
        let base = Date().timeIntervalSince1970 - 320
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
                "backend": "Copilot",
                "messages": [
                    [
                        "id": "u1",
                        "role": "user",
                        "text": "Audit the layout constraints and verify why the footer shifted.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base,
                    ],
                    [
                        "id": msg1ID,
                        "role": "assistant",
                        "author": "Copilot",
                        "text": "Found the safe-area propagation gap and fixed the footer inset.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 12,
                        "completedAt": base + 42,
                        "reasoningBytes": 640,
                        "reasoning": [
                            ["number": 1, "title": "Inspect Duo split container safe-area edges", "text": ""],
                            ["number": 2, "title": "Check composer bottom padding against hardware inset", "text": ""],
                        ],
                    ],
                    [
                        "id": "u2",
                        "role": "user",
                        "text": "Now add the Inspector Reasoning tab and check accessibility sizing.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 180,
                    ],
                    [
                        "id": msg2ID,
                        "role": "assistant",
                        "author": "Copilot",
                        "text": "Adding the dedicated Reasoning tab in Inspector with live streaming updates and full untruncated scrolling.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 186,
                        "reasoningBytes": 420,
                        "reasoning": [
                            [
                                "number": 1,
                                "title": "Design comfortable full-text reader layout",
                                "text": "Place a dedicated Reasoning segment beside Activity in the Inspector so turns stay scannable in chat while full untruncated thought steps remain comfortably readable.",
                            ],
                            [
                                "number": 2,
                                "title": "Verify live streaming refresh and Dynamic Type wrapping",
                                "text": "Trigger remote.reasoningSteps with live: true whenever reasoningBytes or step counts advance while streaming.",
                            ],
                        ],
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

        let a1FullPayload = try JSONSerialization.data(withJSONObject: [
            "reasoning": [
                [
                    "number": 1,
                    "title": "Inspect Duo split container safe-area edges",
                    "text": "Traced the unfolded Duo layout and verified the NavigationStack re-applied a 34pt bottom safe area inset inside the inner column. Propagating the measured bottom inset directly lets the background fill edge-to-edge without crowding the home indicator.",
                ],
                [
                    "number": 2,
                    "title": "Check composer bottom padding against hardware inset",
                    "text": "Confirmed composer input padding uses max(10, duoBottomSafeInset) so keyboard lift and hardware home-indicator clearance stay balanced across folded and unfolded states.",
                ],
            ],
        ])

        let a2FullPayload = try JSONSerialization.data(withJSONObject: [
            "reasoning": [
                [
                    "number": 1,
                    "title": "Design comfortable full-text reader layout",
                    "text": "Place a dedicated Reasoning segment beside Activity in the Inspector so turns stay scannable in chat while full untruncated thought steps remain comfortably readable with timestamps, copy support, and selectable text.",
                ],
                [
                    "number": 2,
                    "title": "Verify live streaming refresh and Dynamic Type wrapping",
                    "text": "Trigger remote.reasoningSteps with live: true whenever reasoningBytes or step counts advance while streaming, keeping the segment bar horizontally scrollable so all five Inspector tabs remain clear at 320pt and accessibility sizes.",
                ],
            ],
        ])

        TurnActivityIOSProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/sessions" { return (200, listPayload) }
            if path.hasSuffix("/messages/\(msg1ID)/reasoning") { return (200, a1FullPayload) }
            if path.hasSuffix("/messages/\(msg2ID)/reasoning") { return (200, a2FullPayload) }
            if path.contains(self.tabID) { return (200, tabPayload) }
            return (200, Data("{}".utf8))
        }

        remote.setAppActive(true)
        await remote.refresh()
        if let load = remote.showSession(tabID) {
            await remote.loadSession(load)
        }

        let session = try XCTUnwrap(remote.selectedSession)
        let turns = CantripReasoningTurnModel.turns(in: session)
        XCTAssertEqual(turns.map(\.messageID), [msg1ID, msg2ID])
        XCTAssertEqual(turns.map(\.turnNumber), [1, 2])
        XCTAssertFalse(turns[0].isStreaming)
        XCTAssertTrue(turns[1].isStreaming)
        XCTAssertTrue(turns[0].needsFullFetch)

        let a1 = try XCTUnwrap(session.transcript.first(where: { $0.id == msg1ID }))
        XCTAssertTrue(CantripReasoningTurnModel.hasReasoning(a1))
        XCTAssertEqual(CantripReasoningTurnModel.chipSummary(for: a1, streaming: false), "2 steps")

        let a2 = try XCTUnwrap(session.transcript.first(where: { $0.id == msg2ID }))
        XCTAssertEqual(
            CantripReasoningTurnModel.chipSummary(for: a2, streaming: true),
            "Verify live streaming refresh and Dynamic Type wrapping"
        )

        let fetched = try await remote.reasoningSteps(sessionID: session.id, messageID: msg1ID, live: false)
        let merged = CantripReasoningFormat.merged(titles: turns[0].inlineSteps, loaded: fetched)
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged[0].text.contains("34pt bottom safe area inset"))
        XCTAssertTrue(CantripReasoningTurnModel.plainCopyText(steps: merged).contains("1. Inspect Duo split container"))

        XCTAssertEqual(CantripInspectorSegment.allCases, [.activity, .live, .terminal])
        XCTAssertEqual(CantripAgentInspectorSegment.listed(hasApprovals: false, selected: .activity), [.activity, .profile, .spaces, .comms])
        XCTAssertEqual(CantripAgentInspectorSegment.listed(hasApprovals: true, selected: .activity), [.activity, .profile, .spaces, .comms, .live])

        let env = ProcessInfo.processInfo.environment
        let outPath = env["REASONING_QA_DIR"] ?? env["SIMCTL_CHILD_REASONING_QA_DIR"] ?? env["TEST_RUNNER_REASONING_QA_DIR"]
        guard let outPath, !outPath.isEmpty else { return }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let outDir = URL(fileURLWithPath: outPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        try await renderPNG(Option1IOSChatHarness(remote: remote, sessionID: session.id), size: CGSize(width: 393, height: 852), scene: scene)
            .write(to: outDir.appendingPathComponent("ios-chat-reasoning-chip-dark.png"))
        try await renderPNG(Option1IOSSheetHarness(remote: remote, inspectedID: msg1ID, segment: .activity), size: CGSize(width: 393, height: 852), scene: scene, style: .dark)
            .write(to: outDir.appendingPathComponent("ios-inspector-activity-dark.png"))
        try await renderPNG(Option1IOSSheetHarness(remote: remote, inspectedID: msg1ID, segment: .activity), size: CGSize(width: 393, height: 852), scene: scene, style: .light)
            .write(to: outDir.appendingPathComponent("ios-inspector-activity-light.png"))
        try await renderPNG(Option1DuoUnfoldedHarness(remote: remote, sessionID: session.id, inspectedID: msg2ID, segment: .activity), size: CGSize(width: 960, height: 820), scene: scene, style: .dark)
            .write(to: outDir.appendingPathComponent("duo-unfolded-activity-dark.png"))
        try await renderPNG(Option1IOSAX3Harness(remote: remote, sessionID: session.id), size: CGSize(width: 393, height: 852), scene: scene, contentSize: .accessibilityExtraLarge)
            .write(to: outDir.appendingPathComponent("ios-ax3-reasoning-dark.png"))
        try await renderPNG(Option1IOSSheetHarness(remote: remote, inspectedID: msg1ID, segment: .activity), size: CGSize(width: 393, height: 852), scene: scene, style: .dark, contentSize: .accessibilityExtraLarge)
            .write(to: outDir.appendingPathComponent("ios-inspector-activity-ax3-dark.png"))
        try await renderPNG(AgentInspectorReasoningHarness(remote: remote, inspectedID: msg1ID), size: CGSize(width: 340, height: 820), scene: scene, style: .dark)
            .write(to: outDir.appendingPathComponent("duo-agent-inspector-activity-dark.png"))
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
                        onOpenReasoning: {},
                        foldedConsultations: folded.byOwner[msg.id] ?? [],
                        isActivityInspected: false,
                        isReasoningInspected: msg.id == "a2"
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
                        onOpenReasoning: {},
                        foldedConsultations: [],
                        isActivityInspected: false,
                        isReasoningInspected: false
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
    @State var segment: CantripInspectorSegment
    @State var spaceID: String? = nil
    @State var inspectedID: String?

    init(remote: CantripRemoteModel, inspectedID: String?, segment: CantripInspectorSegment = .activity) {
        self.remote = remote
        _inspectedID = State(initialValue: inspectedID)
        _segment = State(initialValue: segment)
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
    @State var segment: CantripInspectorSegment
    @State var spaceID: String? = nil
    @State var inspectedID: String?

    init(remote: CantripRemoteModel, sessionID: String, inspectedID: String?, segment: CantripInspectorSegment = .activity) {
        self.remote = remote
        self.sessionID = sessionID
        _inspectedID = State(initialValue: inspectedID)
        _segment = State(initialValue: segment)
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            Option1IOSChatHarness(remote: remote, sessionID: sessionID)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Rectangle()
                .fill(CantripHomeTheme.hairline(for: colorScheme))
                .frame(width: 1)
            Option1IOSSheetHarness(remote: remote, inspectedID: inspectedID, segment: segment)
                .frame(width: 340)
        }
    }
}

private struct AgentInspectorReasoningHarness: View {
    @ObservedObject var remote: CantripRemoteModel
    @State var segment: CantripAgentInspectorSegment = .activity
    @State var inspectedID: String?

    init(remote: CantripRemoteModel, inspectedID: String?) {
        self.remote = remote
        _inspectedID = State(initialValue: inspectedID)
    }

    private var sampleAgent: CantripSpecialistAgent {
        CantripSpecialistAgent(
            id: "agent-sample",
            name: "Design Reviewer",
            subtitle: "UI & Layout Specialist",
            icon: "sparkles",
            accent: "#58A6FF",
            expertise: "Reviews cross-platform layouts and accessibility.",
            sharedRuleLinks: [],
            customRules: [],
            allowedMCPServers: [],
            ownedSpaceIDs: [],
            ownedTaskIDs: [],
            collaborateWithAgents: true,
            allowedCollaborators: [],
            showInCantrip: true,
            canAccessCodingProjects: false,
            modelTier: "standard",
            privacyMode: "standard",
            notificationTarget: .cantrip
        )
    }

    var body: some View {
        CantripAgentInspectorView(
            remote: remote,
            agent: sampleAgent,
            segment: $segment,
            inspectedActivityMessageID: $inspectedID,
            onEditProfile: {},
            onOpenRuleLibrary: {},
            onOpenSpace: { _ in },
            onSelectAgent: { _ in },
            onClose: {},
            showsCloseButton: true
        )
    }
}
