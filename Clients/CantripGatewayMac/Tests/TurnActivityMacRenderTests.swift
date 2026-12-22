import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// Unit + real AppKit/SwiftUI render verification for Option 1 Turn Activity Strip & Inspector -> Activity
/// across Dark and Light Appearance on macOS Cantrip Home Window.
@MainActor
final class TurnActivityMacRenderTests: XCTestCase {
    private let tabID = "60000000-0000-0000-0000-000000000101"

    private func makeFixture() async throws -> (CantripRemoteModel, HermesEnv, UserDefaults) {
        let suite = "TurnActivityMacRenderTests.\(UUID().uuidString)"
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
            credential: "tok-test",
            tailscaleOnly: true
        ))
        try profiles.select(server)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StartFreshRequestProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )

        let base: TimeInterval = Date().timeIntervalSince1970 - 690
        var timeline2: [[String: Any]] = [
            [
                "id": "reasoning:1",
                "kind": "reasoning",
                "title": "Audit transcript row spacing & Inspector binding",
                "detail": "Check desktop, Web, Windows, and Cantrip iOS/Duo turn activity chrome.",
                "state": "completed",
                "startedAt": base + 420,
                "finishedAt": base + 420,
                "timelineAt": base + 420,
                "sequence": 1,
                "stepNumber": 1,
            ],
        ]
        for i in 1...9 {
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
                "logText": "Test Case 'Attempt\(i)' failed (0.042 seconds).",
            ])
        }
        timeline2.append(contentsOf: [
            [
                "id": "reasoning:2",
                "kind": "reasoning",
                "title": "Fix test fixture and re-run full suite",
                "detail": "Updated fixture assertions and ran swift test cleanly.",
                "state": "completed",
                "startedAt": base + 462,
                "finishedAt": base + 462,
                "timelineAt": base + 462,
                "sequence": 12,
                "stepNumber": 2,
            ],
            [
                "id": "build:pass-1",
                "kind": "build",
                "title": "swift test",
                "project": "SampleRepo",
                "state": "succeeded",
                "startedAt": base + 465,
                "finishedAt": base + 519,
                "timelineAt": base + 519,
                "sequence": 13,
                "durationSeconds": 54.0,
                "exitCode": 0,
                "logText": "Test Suite 'All tests' passed at 21:26:39.\nExecuted 184 tests, with 0 failures.",
            ],
            [
                "id": "consult:c-ui-1",
                "kind": "consultation",
                "title": "Consulted @Design Critic",
                "detail": "Review Option 1 layout screenshots across desktop and foldable poses",
                "state": "completed",
                "startedAt": base + 470,
                "finishedAt": base + 583,
                "timelineAt": base + 583,
                "sequence": 14,
                "durationSeconds": 113.0,
                "agentName": "Design Critic",
                "delegationID": "c-ui-1",
                "tabID": "tab-ui",
                "isAsk": true,
                "fullOutput": "**GO** — Strip height, neutral border contrast, and Inspector hierarchy look clean.",
            ],
            [
                "id": "consult:c-sec-1",
                "kind": "consultation",
                "title": "Consulted @Security Auditor",
                "detail": "Audit privacy boundaries and timeline serialization before push",
                "state": "completed",
                "startedAt": base + 470,
                "finishedAt": base + 625,
                "timelineAt": base + 625,
                "sequence": 15,
                "durationSeconds": 155.0,
                "agentName": "Security Auditor",
                "delegationID": "c-sec-1",
                "tabID": "tab-sec",
                "isAsk": true,
                "fullOutput": "**GO** — Zero private identifiers or auth regressions found.",
            ],
            [
                "id": "consult:c-sec-2",
                "kind": "consultation",
                "title": "Consulted @Security Auditor",
                "detail": "Re-verify final commit diff before pushing to main",
                "state": "working",
                "startedAt": base + 630,
                "timelineAt": base + 630,
                "sequence": 16,
                "agentName": "Security Auditor",
                "delegationID": "c-sec-2",
                "tabID": "tab-sec",
                "isAsk": true,
            ],
            [
                "id": "consult:c-ui-2",
                "kind": "consultation",
                "title": "Consulted @Design Critic",
                "detail": "Re-review updated macOS and foldable screenshots",
                "state": "working",
                "startedAt": base + 632,
                "timelineAt": base + 632,
                "sequence": 17,
                "agentName": "Design Critic",
                "delegationID": "c-ui-2",
                "tabID": "tab-ui",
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
                        "text": "Finish the transcript UI cleanup in Cantrip, run swift test, and get final sign-off from @Design Critic and @Security Auditor.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base - 30,
                    ],
                    [
                        "id": "a1",
                        "role": "assistant",
                        "text": "Cleaned up the message row layout and synced desktop, Web, Windows, and Cantrip iOS/Duo. Running the first review pass now.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base,
                        "completedAt": base + 155,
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
                                "id": "consult:c-prev-1",
                                "kind": "consultation",
                                "title": "Consulted @Design Critic",
                                "detail": "Initial layout check",
                                "state": "completed",
                                "startedAt": base + 10,
                                "finishedAt": base + 80,
                                "timelineAt": base + 80,
                                "sequence": 2,
                                "durationSeconds": 70.0,
                                "agentName": "Design Critic",
                                "delegationID": "c-prev-1",
                                "tabID": "tab-ui",
                                "isAsk": true,
                                "fullOutput": "Initial pass looks promising.",
                            ],
                            [
                                "id": "consult:c-prev-2",
                                "kind": "consultation",
                                "title": "Consulted @Security Auditor",
                                "detail": "Initial privacy scan",
                                "state": "completed",
                                "startedAt": base + 12,
                                "finishedAt": base + 150,
                                "timelineAt": base + 150,
                                "sequence": 3,
                                "durationSeconds": 138.0,
                                "agentName": "Security Auditor",
                                "delegationID": "c-prev-2",
                                "tabID": "tab-sec",
                                "isAsk": true,
                                "fullOutput": "Clean.",
                            ],
                        ],
                    ],
                    [
                        "id": "u2",
                        "role": "user",
                        "text": "Apply their feedback and re-verify before pushing.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 400,
                    ],
                    [
                        "id": "a2",
                        "role": "assistant",
                        "text": "Addressed both review items, captured updated macOS + Duo screenshots, and `swift test` is green. Requesting final sign-off from the Design Critic and Security Auditor now.",
                        "thinking": "",
                        "activities": [],
                        "createdAt": base + 418,
                        "activityTimeline": timeline2,
                    ],
                    [
                        "id": "h-ask-folded",
                        "role": "handoff",
                        "text": "Consulted @Design Critic",
                        "thinking": "",
                        "activities": [],
                        "activityOwnerMessageID": "a2",
                        "handoffResult": [
                            "delegationID": "c-ui-1",
                            "tabID": "tab-ui",
                            "tabTitle": "Design Critic",
                            "summary": "Review Option 1 layout screenshots across desktop and foldable poses",
                            "state": "completed",
                            "detail": "GO",
                            "fullOutput": "**GO** — Strip height, neutral border contrast, and Inspector hierarchy look clean.",
                            "startedAt": base + 470,
                            "updatedAt": base + 583,
                            "finishedAt": base + 583,
                            "kind": "ask",
                            "isAgent": true,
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

        let emptyJSON = Data("{}".utf8)
        StartFreshRequestProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/sessions" { return (200, listPayload) }
            if path.contains(self.tabID) { return (200, tabPayload) }
            if path.contains("/home") { return (200, tabPayload) }
            return (200, emptyJSON)
        }

        remote.setAppActive(true)
        await remote.refresh()
        if let load = remote.showSession(tabID) {
            await remote.loadSession(load)
        }
        return (remote, env, defaults)
    }

    func testActivityFoldingTimelineOrderingAndMacScreenshots() async throws {
        let (remote, _, _) = try await makeFixture()
        let session = try XCTUnwrap(remote.selectedSession)
        let folded = CantripTurnActivityModel.foldConsultations(in: session.transcript)
        XCTAssertTrue(folded.foldedIDs.contains("h-ask-folded"))
        XCTAssertEqual(folded.byOwner["a2"]?.count, 1)

        let a2 = try XCTUnwrap(session.transcript.first(where: { $0.id == "a2" }))
        let model = CantripTurnActivityModel.make(
            message: a2,
            sessionID: session.id,
            foldedConsultations: folded.byOwner["a2"] ?? [],
            streaming: true,
            isLocalPrivate: false
        )
        XCTAssertEqual(model.resolvedEarlierFailedBuilds.count, 9)
        XCTAssertFalse(model.hasUnresolvedFailure)
        XCTAssertTrue(model.isRunning)
        let ids = model.timeline.map(\.id)
        let r2Idx = try XCTUnwrap(ids.firstIndex(of: "reasoning:2"))
        let buildIdx = try XCTUnwrap(ids.firstIndex(of: "build:pass-1"))
        let uiIdx = try XCTUnwrap(ids.firstIndex(of: "consult:c-ui-1"))
        let secIdx = try XCTUnwrap(ids.firstIndex(of: "consult:c-sec-1"))
        XCTAssertLessThan(r2Idx, buildIdx)
        XCTAssertLessThan(buildIdx, uiIdx)
        XCTAssertLessThan(uiIdx, secIdx)

        let outDir = ProcessInfo.processInfo.environment["OPTION1_QA_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        guard let outDir else { return }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        for (label, scheme, appearanceName) in [
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua),
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
        ] {
            let view = Option1MacHarness(remote: remote, sessionID: session.id, inspectedID: "a2")
                .preferredColorScheme(scheme)
            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.appearance = NSAppearance(named: appearanceName)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 1280, height: 760))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            try await Task.sleep(for: .milliseconds(300))
            guard let rootView = window.contentView else { XCTFail("Missing contentView"); return }
            let rep = try XCTUnwrap(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
            rootView.cacheDisplay(in: rootView.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: outDir.appendingPathComponent("mac-option1-\(label).png"))
        }
    }

    func testInspectorActivityMergesReasoningAndMacScreenshots() async throws {
        let (remote, _, _) = try await makeFixture()
        let session = try XCTUnwrap(remote.selectedSession)
        let turns = CantripReasoningTurnModel.turns(in: session)
        XCTAssertEqual(CantripInspectorSegment.allCases, [.activity, .live, .terminal])
        XCTAssertEqual(CantripAgentInspectorSegment.listed(hasApprovals: false, selected: .activity), [.activity, .profile, .spaces, .comms])
        XCTAssertEqual(CantripAgentInspectorSegment.listed(hasApprovals: true, selected: .activity), [.activity, .profile, .spaces, .comms, .live])
        XCTAssertEqual(turns.map(\.messageID), ["a1", "a2"])
        XCTAssertFalse(turns[0].isStreaming)
        XCTAssertTrue(turns[1].isStreaming)

        let env = ProcessInfo.processInfo.environment
        let outDir = (env["REASONING_QA_DIR"] ?? env["TEST_RUNNER_REASONING_QA_DIR"])
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        guard let outDir else { return }
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        for (label, scheme, appearanceName) in [
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua),
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
        ] {
            let view = Option1MacHarness(remote: remote, sessionID: session.id, inspectedID: "a2", segment: .activity)
                .preferredColorScheme(scheme)
            let hosting = NSHostingController(rootView: view)
            let window = NSWindow(contentViewController: hosting)
            window.appearance = NSAppearance(named: appearanceName)
            window.styleMask = [.titled, .closable, .resizable]
            window.setContentSize(NSSize(width: 1280, height: 760))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            try await Task.sleep(for: .milliseconds(300))
            guard let rootView = window.contentView else { XCTFail("Missing contentView"); return }
            let rep = try XCTUnwrap(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
            rootView.cacheDisplay(in: rootView.bounds, to: rep)
            try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                .write(to: outDir.appendingPathComponent("mac-inspector-activity-\(label).png"))
        }
    }
}

private struct Option1MacHarness: View {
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
        let messages = remote.selectedSession?.transcript ?? []
        let folded = CantripTurnActivityModel.foldConsultations(in: messages)
        HStack(spacing: 0) {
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
                            onOpenActivity: { inspectedID = msg.id; segment = .activity },
                            onOpenReasoning: { inspectedID = msg.id; segment = .activity },
                            foldedConsultations: folded.byOwner[msg.id] ?? [],
                            isActivityInspected: segment == .activity && inspectedID == msg.id,
                            isReasoningInspected: segment == .activity && inspectedID == msg.id
                        )
                    }
                }
                .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CantripHomeTheme.canvasSurface(for: colorScheme))

            Rectangle()
                .fill(CantripHomeTheme.hairline(for: colorScheme))
                .frame(width: 1)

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
                onClose: {}
            )
            .frame(width: 360)
        }
    }
}
