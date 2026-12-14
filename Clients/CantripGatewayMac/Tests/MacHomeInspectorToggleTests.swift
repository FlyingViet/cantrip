import AppKit
import SwiftUI
import XCTest
@testable import Hermes

private final class MacHomeInspectorToggleURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        do {
            let (status, data) = try handler(request)
            let url = request.url ?? URL(string: "https://mac-mini.cantrip.example/")!
            let response = HTTPURLResponse(
                url: url,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Regression tests verifying repeated live Inspector open/close toggles on macOS across Home,
/// Project tabs, Specialist Agent tabs, and Inspector segments without hitting an AppKit display
/// cycle constraint loop crash (`-[NSWindow(NSDisplayCycle) _postWindowNeedsUpdateConstraints]`).
@MainActor
final class MacHomeInspectorToggleTests: XCTestCase {
    private let homeID = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D"
    private let projectTabID = "70000000-0000-0000-0000-000000000001"
    private let agentID = "agent-finance-1"
    private let agentSessionID = "70000000-0000-0000-0000-000000000002"

    private func fixtureModel() async throws -> (CantripRemoteModel, HermesEnv, UserDefaults) {
        let suite = "MacHomeInspectorToggleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var store: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { store[$0] },
            write: { store[$0] = $1 },
            remove: { store.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let server = try profiles.add(ServerDraft(
            name: "Mac Mini",
            url: "https://mac-mini.cantrip.example",
            credential: "tok-test",
            tailscaleOnly: true
        ))
        try profiles.select(server)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MacHomeInspectorToggleURLProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )

        let now = Date().timeIntervalSince1970
        let homePayload = try JSONSerialization.data(withJSONObject: [
            "session": [
                "id": homeID,
                "title": "Cantrip Home",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": true,
                "isCantripHome": true,
                "backend": "Copilot",
                "supportsTerminal": true,
                "supportsBackgroundRuns": true,
                "backgroundActiveCount": 1,
                "messages": [
                    ["id": "u1", "role": "user", "text": "Check status across all tabs.", "thinking": "", "activities": []],
                    ["id": "a1", "role": "assistant", "text": "Everything is running cleanly. Here is a summary across active workspaces and scheduled tasks.", "thinking": "", "activities": []],
                ],
                "queued": [],
            ] as [String: Any],
        ])

        let projectPayload = try JSONSerialization.data(withJSONObject: [
            "session": [
                "id": projectTabID,
                "title": "Cantrip",
                "workdir": "/tmp/cantrip",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": true,
                "isCantripHome": false,
                "backend": "Copilot",
                "supportsTerminal": true,
                "messages": [
                    ["id": "pu1", "role": "user", "text": "Fix the inspector toggle crash.", "thinking": "", "activities": []],
                    ["id": "pa1", "role": "assistant", "text": "Investigating the macOS display cycle crash log now.", "thinking": "", "activities": []],
                ],
                "queued": [],
            ] as [String: Any],
        ])

        let agentSessionPayload = try JSONSerialization.data(withJSONObject: [
            "session": [
                "id": agentSessionID,
                "title": "Finance Coach",
                "workdir": "/tmp/finance",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isLocked": true,
                "isCantripHome": false,
                "backend": "Copilot",
                "supportsTerminal": true,
                "agentID": agentID,
                "messages": [
                    ["id": "au1", "role": "user", "text": "Review weekly budget.", "thinking": "", "activities": []],
                    ["id": "aa1", "role": "assistant", "text": "Discretionary spend is 12% under your 90-day baseline.", "thinking": "", "activities": []],
                ],
                "queued": [],
            ] as [String: Any],
        ])

        let sessionsPayload = try JSONSerialization.data(withJSONObject: [
            "supportsSpecialistAgents": true,
            "sessions": [
                [
                    "id": projectTabID,
                    "title": "Cantrip",
                    "workdir": "/tmp/cantrip",
                    "isStreaming": true,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "pendingInputCount": 1,
                    "pendingInputs": [
                        [
                            "id": UUID().uuidString,
                            "kind": "approval",
                            "source": "Copilot",
                            "title": "Approve release build",
                            "detail": "Ready to verify release.",
                            "choices": ["once", "deny"],
                            "allowsFreeform": false,
                            "expiresAt": now + 600,
                        ],
                    ],
                    "status": "Running tests…",
                    "isLocked": true,
                    "lastActivityAt": now - 10,
                    "backend": "Copilot",
                    "supportsTerminal": true,
                ],
                [
                    "id": agentSessionID,
                    "title": "Finance Coach",
                    "workdir": "/tmp/finance",
                    "isStreaming": false,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "isLocked": true,
                    "lastActivityAt": now - 30,
                    "backend": "Copilot",
                    "supportsTerminal": true,
                    "agentID": agentID,
                ],
            ],
            "home": [
                "id": homeID,
                "title": "Cantrip Home",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isCantripHome": true,
                "supportsBackgroundRuns": true,
                "backgroundActiveCount": 1,
            ],
        ])

        let agentsPayload = try JSONSerialization.data(withJSONObject: [
            "agents": [
                [
                    "id": agentID,
                    "name": "Finance Coach",
                    "role": "Budget & Cashflow",
                    "icon": "chart.line.uptrend.xyaxis",
                    "accentColor": "#34D399",
                    "sessionID": agentSessionID,
                    "showInCantrip": true,
                    "showInFamiliar": true,
                    "canAccessCodingProjects": false,
                    "allowedMCPServers": ["homelab"],
                    "notificationTarget": "familiar",
                    "ownedSpaceIDs": ["bills"],
                    "sharedRuleLinks": [],
                    "customRules": [
                        [
                            "id": "r1",
                            "instruction": "Never initiate transfers without explicit approval.",
                            "kind": "guardrail",
                            "category": "safety",
                            "enabled": true,
                            "origin": "user",
                        ],
                    ],
                ],
            ],
            "sharedRules": [],
        ])

        let agentDetailPayload = try JSONSerialization.data(withJSONObject: [
            "agent": [
                "id": agentID,
                "name": "Finance Coach",
                "role": "Budget & Cashflow",
                "icon": "chart.line.uptrend.xyaxis",
                "accentColor": "#34D399",
                "sessionID": agentSessionID,
                "showInCantrip": true,
                "showInFamiliar": true,
                "canAccessCodingProjects": false,
                "allowedMCPServers": ["homelab"],
                "notificationTarget": "familiar",
                "ownedSpaceIDs": ["bills"],
                "sharedRuleLinks": [],
                "customRules": [],
            ],
            "resolvedRules": [],
            "spaces": [
                ["id": "bills", "name": "Bills & Renewals", "subtitle": "5 due soon", "icon": "creditcard.fill", "accent": "#34D399", "pinned": true],
            ],
            "comms": [],
        ])

        let tripSpaceSummary: [String: Any] = [
            "id": "trip",
            "name": "Toronto Trip",
            "subtitle": "Dec 12–29",
            "icon": "paperplane.fill",
            "accent": "#38BDF8",
            "pinned": true,
            "bundleRevision": "b1",
            "stateRevision": "s1",
        ]

        let spacesPayload = try JSONSerialization.data(withJSONObject: [
            "revision": "sp1",
            "spaces": [
                tripSpaceSummary,
                ["id": "bills", "name": "Bills & Renewals", "subtitle": "5 due soon", "icon": "creditcard.fill", "accent": "#34D399", "pinned": true],
            ],
        ])

        let tripSpaceDetailPayload = try JSONSerialization.data(withJSONObject: [
            "space": tripSpaceSummary,
            "bundle": [
                "html": "<main><h1>Toronto Trip</h1></main>",
                "css": "h1 { color: #38BDF8; }",
                "js": "",
                "revision": "b1",
            ],
            "state": [:],
            "stateRevision": "s1",
            "data": [:],
            "actions": [],
            "refreshAfter": 30,
        ])

        let upcomingPayload = try JSONSerialization.data(withJSONObject: [
            "revision": "u1",
            "items": [
                ["id": "up1", "kind": "scheduled", "title": "Weekly spend report", "nextRunAt": now + 3600, "schedule": "Mondays 6:00 AM", "owner": "Cantrip Home", "state": "scheduled", "group": "next", "canResume": false],
            ],
        ])

        let terminalPayload = try JSONSerialization.data(withJSONObject: [
            "epoch": "e1",
            "start": 0,
            "end": 18,
            "text": "$ echo ok\nok\n",
            "reset": true,
            "isRunning": false,
            "agentCommandRunning": false,
            "history": ["echo ok"],
            "workdir": "/tmp/cantrip",
        ])

        MacHomeInspectorToggleURLProtocol.handler = { [projectTabID, agentSessionID, agentID] request in
            let path = request.url?.path ?? ""
            switch path {
            case "/api/v1/home": return (200, homePayload)
            case "/api/v1/sessions": return (200, sessionsPayload)
            case "/api/v1/sessions/\(projectTabID)": return (200, projectPayload)
            case "/api/v1/sessions/\(agentSessionID)": return (200, agentSessionPayload)
            case "/api/v1/agents": return (200, agentsPayload)
            case "/api/v1/agents/\(agentID)": return (200, agentDetailPayload)
            case "/api/v1/home/spaces": return (200, spacesPayload)
            case "/api/v1/home/spaces/trip": return (200, tripSpaceDetailPayload)
            case "/api/v1/home/upcoming": return (200, upcomingPayload)
            case "/api/v1/home/tasks": return (200, Data(#"{"tasks":[],"revision":"t1"}"#.utf8))
            case "/api/v1/home/artifacts": return (200, Data(#"{"artifacts":[],"revision":"a1"}"#.utf8))
            case "/api/v1/home/background": return (200, Data(#"{"sessionID":"bg","runs":[],"queued":[],"revision":"b1"}"#.utf8))
            default:
                if path.hasSuffix("/terminal") { return (200, terminalPayload) }
                return (200, homePayload)
            }
        }

        addTeardownBlock { @MainActor in
            remote.setAppActive(false)
            session.invalidateAndCancel()
            MacHomeInspectorToggleURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        remote.setAppActive(true)
        await remote.selectHome()
        await remote.refresh()
        await remote.refreshHomeSpaces()
        await remote.refreshHomeUpcoming()
        await remote.refreshAgentsAndRules()
        return (remote, env, defaults)
    }

    /// Mirrors `EmbeddedHomeWindowController.makeWindow()` so we test the exact production window setup.
    private func makeEmbeddedStyleWindow(
        env: HermesEnv,
        remote: CantripRemoteModel,
        navigation: MacHomeNavigation,
        defaults: UserDefaults,
        size: NSSize = NSSize(width: 1180, height: 820)
    ) -> NSWindow {
        let localStore = DirectLocalStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("inspector-toggle-\(UUID().uuidString)"),
            defaults: defaults
        )
        let directLocal = DirectLocalChat(store: localStore)
        let voice = VoiceController()
        let root = MacHomeWindow(
            env: env, remote: remote, voice: voice, navigation: navigation, directLocal: directLocal
        ).preferredColorScheme(.dark)
        let hosting = NSHostingController(rootView: root)
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hosting
        window.title = "Cantrip Home"
        window.appearance = NSAppearance(named: .darkAqua)
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = NSColor(CantripHomeTheme.canvasBackground)
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        MacHomeWindowChrome.ensureTitlebarAboveContentView(in: window)
        return window
    }

    private func pumpRunLoop(_ window: NSWindow, ticks: Int = 8, ms: Int = 40) async throws {
        for _ in 0..<ticks {
            try await Task.sleep(for: .milliseconds(ms)) // check:allow-timer: pump display cycle and animation frames
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.updateConstraintsIfNeeded()
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }
    }

    private enum TrailingToolbarButton {
        case inspector
        case terminal

        /// Right-anchored offset from the trailing toolbar group's `maxX` (`padding(.trailing, 4)`
        /// + More `28pt` + spacing `6pt` + Terminal `28pt` + spacing `6pt` + Inspector `~88pt`).
        /// Stable across Home, Tasks, Spaces, Project tabs, and Agent tabs regardless of leading items.
        var offsetFromMaxX: CGFloat {
            switch self {
            case .terminal: return 52
            case .inspector: return 114
            }
        }
    }

    private func clickToolbarButton(_ button: TrailingToolbarButton, in window: NSWindow, eventNumber: inout Int) throws {
        let visibleItems = (window.toolbar?.items ?? []).compactMap { item -> (NSView, CGRect)? in
            guard let v = item.view, v.bounds.width > 10, v.bounds.height > 10 else { return nil }
            return (v, v.convert(v.bounds, to: nil))
        }.sorted { $0.1.minX < $1.1.minX }
        // Select the primary action group (Background, Inspector, Terminal, More) rather than a narrow
        // section-local toolbar icon (e.g. Tasks/Artifacts "+"), which sits to its right.
        let (_, actionsRect) = try XCTUnwrap(
            visibleItems.last(where: { $0.1.width >= 180 }) ?? visibleItems.last,
            "Expected trailing toolbar actions group"
        )
        let pt = NSPoint(x: actionsRect.maxX - button.offsetFromMaxX, y: actionsRect.midY)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1.0
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: pt, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber + 1, clickCount: 1, pressure: 0.0
        ))
        eventNumber += 2
        window.sendEvent(down)
        window.sendEvent(up)
    }

    func testInspectorToolbarClicksAcrossHomeProjectAndAgentTabsDoNotCrash() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = false
        navigation.inspectorSegment = .live
        let window = makeEmbeddedStyleWindow(env: env, remote: remote, navigation: navigation, defaults: defaults, size: NSSize(width: 1512, height: 894))
        defer { window.close() }
        try await pumpRunLoop(window, ticks: 8)

        var ev = 10
        // 1. Repeated real toolbar clicks on Home Chat (1512x894, where detail width crosses contentMaxWidth).
        for cycle in 0..<6 {
            let expectedOpen = (cycle % 2 == 0)
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertEqual(navigation.showingInspector, expectedOpen, "Home Chat toolbar click cycle \(cycle)")
        }

        // 2. Toggle Terminal toolbar button repeatedly.
        for cycle in 0..<4 {
            let expectedOpen = (cycle % 2 == 0)
            try clickToolbarButton(.terminal, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertEqual(navigation.showingInspector, expectedOpen, "Home Terminal toolbar click cycle \(cycle)")
            if expectedOpen {
                XCTAssertEqual(navigation.inspectorSegment, .terminal)
            }
        }

        // 3. Toggle Inspector open/closed across Tasks, Spaces, and Artifacts sections via real toolbar clicks.
        for section in [CantripHomeSection.tasks, .spaces, .artifacts, .chat] {
            navigation.showHome(section)
            navigation.inspectorSegment = .live
            try await pumpRunLoop(window, ticks: 5)
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertTrue(navigation.showingInspector, "Section \(section.rawValue) open")
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertFalse(navigation.showingInspector, "Section \(section.rawValue) close")
        }

        // 4. Open a Space in Home's Spaces tab with Inspector open on Activity and toggle Inspector closed/open repeatedly.
        navigation.openSpace("trip")
        navigation.openInspector(.activity)
        try await pumpRunLoop(window, ticks: 8)
        for cycle in 0..<4 {
            let expectedOpen = (cycle % 2 == 1)
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertEqual(navigation.showingInspector, expectedOpen, "Space + Inspector toggle cycle \(cycle)")
        }
        navigation.showingInspector = false
        try await pumpRunLoop(window, ticks: 4)

        // 5. Project tab repeated real toolbar clicks.
        navigation.openTab(projectTabID)
        try await pumpRunLoop(window, ticks: 8)
        for cycle in 0..<4 {
            let expectedOpen = (cycle % 2 == 0)
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertEqual(navigation.showingInspector, expectedOpen, "Project tab cycle \(cycle)")
        }

        // 6. Specialist Agent tab (`CantripAgentInspectorView`) repeated real toolbar clicks & segment switches.
        navigation.openAgent(agentID)
        try await pumpRunLoop(window, ticks: 8)
        for cycle in 0..<4 {
            let expectedOpen = (cycle % 2 == 0)
            try clickToolbarButton(.inspector, in: window, eventNumber: &ev)
            try await pumpRunLoop(window, ticks: 6)
            XCTAssertEqual(navigation.showingInspector, expectedOpen, "Specialist Agent tab cycle \(cycle)")
            if expectedOpen {
                for seg in CantripAgentInspectorSegment.allCases {
                    navigation.agentInspectorSegment = seg
                    try await pumpRunLoop(window, ticks: 4)
                }
            }
        }
    }

    func testInspectorAnimatedTogglesAtWideAndNarrowWindowSizesDoNotCrash() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = false
        navigation.inspectorSegment = .live
        let window = makeEmbeddedStyleWindow(env: env, remote: remote, navigation: navigation, defaults: defaults, size: NSSize(width: 1512, height: 894))
        defer { window.close() }
        try await pumpRunLoop(window, ticks: 8)

        // Test wide (1512x894), default (1180x820), and minimum narrow (780x600) windows,
        // even when a caller wraps the toggle in `withAnimation`.
        for (size, segment) in [
            (NSSize(width: 1512, height: 894), CantripInspectorSegment.live),
            (NSSize(width: 1512, height: 894), CantripInspectorSegment.terminal),
            (NSSize(width: 1180, height: 820), CantripInspectorSegment.live),
            (NSSize(width: 780, height: 600), CantripInspectorSegment.live),
            (NSSize(width: 780, height: 600), CantripInspectorSegment.terminal),
        ] {
            navigation.showingInspector = false
            navigation.inspectorSegment = segment
            window.setContentSize(size)
            try await pumpRunLoop(window, ticks: 5)
            for cycle in 0..<4 {
                let expectedOpen = (cycle % 2 == 0)
                withAnimation(.easeOut(duration: 0.18)) {
                    navigation.toggleInspector()
                }
                try await pumpRunLoop(window, ticks: 6)
                XCTAssertEqual(navigation.showingInspector, expectedOpen, "Animated toggle \(size) \(segment.rawValue) cycle \(cycle)")
            }
        }

        // Rapid consecutive toggles mid-flight.
        window.setContentSize(NSSize(width: 1512, height: 894))
        try await pumpRunLoop(window, ticks: 4)
        for _ in 0..<8 {
            withAnimation(.easeOut(duration: 0.18)) {
                navigation.toggleInspector()
            }
            try await pumpRunLoop(window, ticks: 2, ms: 20)
        }
        XCTAssertFalse(navigation.showingInspector)
    }
}
