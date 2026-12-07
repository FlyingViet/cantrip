import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import Hermes

private final class MacHomeSpacesURLProtocol: URLProtocol {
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
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

/// Regression tests verifying opening and rendering Spaces on macOS via both the sidebar Spaces
/// section and the collapsible right Inspector, without hanging in a SwiftUI navigation loop or crashing.
@MainActor
final class MacHomeSpacesTests: XCTestCase {
    private let homeID = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D"

    private func fixtureModel() async throws -> (CantripRemoteModel, HermesEnv, UserDefaults) {
        let suite = "MacHomeSpacesTests.\(UUID().uuidString)"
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
        config.protocolClasses = [MacHomeSpacesURLProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )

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
                "messages": [],
                "queued": [],
            ] as [String: Any],
        ])

        let sessionsPayload = try JSONSerialization.data(withJSONObject: [
            "sessions": [],
            "home": [
                "id": homeID,
                "title": "Cantrip Home",
                "workdir": "/tmp",
                "isStreaming": false,
                "canResume": false,
                "councilMode": false,
                "queuedCount": 0,
                "isCantripHome": true,
            ] as [String: Any],
        ])

        let spaceSummary: [String: Any] = [
            "id": "trip",
            "name": "Toronto Trip",
            "subtitle": "Dec 12–29 · Pack",
            "icon": "paperplane.fill",
            "accent": "#38BDF8",
            "pinned": true,
            "bundleRevision": "b1",
            "stateRevision": "s1",
        ]

        let billsSummary: [String: Any] = [
            "id": "bills",
            "name": "Bills & Renewals",
            "subtitle": "5 due soon",
            "icon": "creditcard.fill",
            "accent": "#34D399",
            "pinned": true,
            "bundleRevision": "b2",
            "stateRevision": "s2",
        ]

        let spacesPayload = try JSONSerialization.data(withJSONObject: [
            "revision": "sp1",
            "spaces": [
                spaceSummary,
                billsSummary,
                ["id": "bass", "name": "Bass Compass HQ", "subtitle": "17 festivals", "icon": "safari.fill", "accent": "#A78BFA", "pinned": true],
                ["id": "apt", "name": "NYC 1BR Daily", "subtitle": "Updated 9:00 AM", "icon": "building.2.fill", "accent": "#FBBF24", "pinned": true],
                ["id": "flight", "name": "Flight Tracker", "subtitle": "Upcoming trips", "icon": "airplane.circle.fill", "accent": "#F472B6", "pinned": true],
            ],
        ])

        let spaceDetailPayload = try JSONSerialization.data(withJSONObject: [
            "space": spaceSummary,
            "bundle": [
                "html": "<main class=\"stack\"><h1>Toronto Trip</h1><p id=\"status\">Ready</p></main>",
                "css": "h1 { color: var(--accent); }",
                "js": "document.getElementById('status').textContent = 'Mounted ' + window.cantrip.space.id;",
                "revision": "b1",
            ],
            "state": ["packed": 3],
            "stateRevision": "s1",
            "data": [:],
            "actions": [],
            "refreshAfter": 30,
        ])

        let billsDetailPayload = try JSONSerialization.data(withJSONObject: [
            "space": billsSummary,
            "bundle": [
                "html": "<main class=\"stack\"><h1>Bills &amp; Renewals</h1><p id=\"status\">Ready</p></main>",
                "css": "h1 { color: var(--accent); }",
                "js": "document.getElementById('status').textContent = 'Mounted ' + window.cantrip.space.id;",
                "revision": "b2",
            ],
            "state": [:],
            "stateRevision": "s2",
            "data": [:],
            "actions": [],
            "refreshAfter": 30,
        ])

        MacHomeSpacesURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/api/v1/home": return (200, homePayload)
            case "/api/v1/sessions": return (200, sessionsPayload)
            case "/api/v1/home/spaces": return (200, spacesPayload)
            case "/api/v1/home/spaces/trip": return (200, spaceDetailPayload)
            case "/api/v1/home/spaces/bills": return (200, billsDetailPayload)
            case "/api/v1/home/upcoming": return (200, Data(#"{"items":[],"revision":"u1"}"#.utf8))
            case "/api/v1/home/tasks": return (200, Data(#"{"tasks":[],"revision":"t1"}"#.utf8))
            case "/api/v1/home/artifacts": return (200, Data(#"{"artifacts":[],"revision":"a1"}"#.utf8))
            case "/api/v1/home/background": return (200, Data(#"{"sessionID":"bg","runs":[],"queued":[],"revision":"b1"}"#.utf8))
            default:
                return (200, homePayload)
            }
        }

        addTeardownBlock { @MainActor in
            remote.setAppActive(false)
            session.invalidateAndCancel()
            MacHomeSpacesURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        remote.setAppActive(true)
        await remote.selectHome()
        await remote.refresh()
        await remote.refreshHomeSpaces()
        return (remote, env, defaults)
    }

    private func makeHostedWindow(
        env: HermesEnv,
        remote: CantripRemoteModel,
        navigation: MacHomeNavigation,
        defaults: UserDefaults
    ) -> NSWindow {
        let localStore = DirectLocalStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("spaces-test-\(UUID().uuidString)"),
            defaults: defaults
        )
        let directLocal = DirectLocalChat(store: localStore)
        let voice = VoiceController()
        let hosting = NSHostingController(rootView: MacHomeWindow(
            env: env, remote: remote, voice: voice, navigation: navigation, directLocal: directLocal
        ).preferredColorScheme(.dark))
        hosting.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: hosting)
        window.title = "Cantrip Home"
        window.appearance = NSAppearance(named: .darkAqua)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1512, height: 894))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func findWebViews(in view: NSView?) -> [WKWebView] {
        guard let view else { return [] }
        var found: [WKWebView] = []
        if let wv = view as? WKWebView { found.append(wv) }
        for sub in view.subviews {
            found.append(contentsOf: findWebViews(in: sub))
        }
        return found
    }

    private func sendLeftClick(at point: NSPoint, in window: NSWindow, eventNumber: Int) throws {
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1.0
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber + 1, clickCount: 1, pressure: 0.0
        ))
        window.sendEvent(down)
        window.sendEvent(up)
    }

    private func pumpAndMeasureCPU(window: NSWindow, ticks: Int, millisecondsPerTick: Int = 80) async throws -> (wall: Double, cpu: Double) {
        var usageStart = rusage()
        getrusage(RUSAGE_SELF, &usageStart)
        let wallStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<ticks {
            try await Task.sleep(for: .milliseconds(millisecondsPerTick)) // check:allow-timer: pump MainActor and RunLoop ticks to measure layout CPU
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.layoutIfNeeded()
            window.displayIfNeeded()
        }
        var usageEnd = rusage()
        getrusage(RUSAGE_SELF, &usageEnd)
        let wallElapsed = CFAbsoluteTimeGetCurrent() - wallStart
        let userCPU = Double(usageEnd.ru_utime.tv_sec - usageStart.ru_utime.tv_sec)
            + Double(usageEnd.ru_utime.tv_usec - usageStart.ru_utime.tv_usec) / 1_000_000.0
        return (wallElapsed, userCPU)
    }

    func testOpeningSpaceFromSidebarDoesNotHangAndMountsWebView() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = false
        let window = makeHostedWindow(env: env, remote: remote, navigation: navigation, defaults: defaults)
        defer { window.close() }

        _ = try await pumpAndMeasureCPU(window: window, ticks: 4)
        remote.setAppActive(true)
        await remote.refreshHomeSpaces()

        // Step 1: Switch to Spaces section from sidebar
        navigation.showHome(.spaces)
        _ = try await pumpAndMeasureCPU(window: window, ticks: 5)

        // Step 2: Send a real left-click on the first Space card ("Toronto Trip") inside the window
        // (window is 1512x894, sidebar ~268pt, search bar ~115pt from top -> card center at x=360, y=709).
        try sendLeftClick(at: NSPoint(x: 360, y: 709), in: window, eventNumber: 1)

        // Pump main runloop ticks and measure thread CPU time to detect any SwiftUI layout/navigation loop.
        var mountedWebView: WKWebView?
        var usageStart = rusage()
        getrusage(RUSAGE_SELF, &usageStart)
        let wallStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: pump MainActor and RunLoop ticks to measure layout CPU
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.layoutIfNeeded()
            window.displayIfNeeded()
            if mountedWebView == nil, let wv = findWebViews(in: window.contentView).first {
                mountedWebView = wv
            }
        }
        var usageEnd = rusage()
        getrusage(RUSAGE_SELF, &usageEnd)
        let wallElapsed = CFAbsoluteTimeGetCurrent() - wallStart
        let userCPU = Double(usageEnd.ru_utime.tv_sec - usageStart.ru_utime.tv_sec)
            + Double(usageEnd.ru_utime.tv_usec - usageStart.ru_utime.tv_usec) / 1_000_000.0

        XCTAssertNotNil(mountedWebView, "Opening a Space from the sidebar Spaces grid should mount WKWebView cleanly")
        XCTAssertLessThan(userCPU / max(0.1, wallElapsed), 0.75, "Opening a Space must not spin the main thread in a SwiftUI layout/navigation loop")

        // Step 3: Click the top-left "< Spaces" Back button (x=315, y=824) and verify it returns to the Spaces grid
        try sendLeftClick(at: NSPoint(x: 315, y: 824), in: window, eventNumber: 3)

        var returnedToGrid = false
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(80)) // check:allow-timer: wait for Space dismissal animation and WKWebView teardown
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            window.layoutIfNeeded()
            if findWebViews(in: window.contentView).isEmpty {
                returnedToGrid = true
                break
            }
        }
        XCTAssertTrue(returnedToGrid, "Clicking the top-left Back button should dismiss the Space and return to the Spaces grid")

        // Step 4: Click the second Space card ("Bills & Renewals") and verify it opens cleanly without hanging or crashing
        try sendLeftClick(at: NSPoint(x: 530, y: 709), in: window, eventNumber: 5)

        let secondStats = try await pumpAndMeasureCPU(window: window, ticks: 15)
        let secondWebView = findWebViews(in: window.contentView).first
        XCTAssertNotNil(secondWebView, "Opening a second Space after returning to the grid should mount WKWebView cleanly")
        XCTAssertLessThan(secondStats.cpu / max(0.1, secondStats.wall), 0.75, "Re-opening another Space must not spin CPU")
    }

    func testOpeningSpaceFromInspectorAndExpandingFullWidthWorks() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = true
        navigation.inspectorSegment = .live
        let window = makeHostedWindow(env: env, remote: remote, navigation: navigation, defaults: defaults)
        defer { window.close() }

        _ = try await pumpAndMeasureCPU(window: window, ticks: 4)
        remote.setAppActive(true)
        await remote.refreshHomeSpaces()
        _ = try await pumpAndMeasureCPU(window: window, ticks: 4)

        // Entry point 2a: Open a Space from the Inspector (switching Live -> Spaces with selectedSpaceID)
        navigation.openInspector(.spaces, spaceID: "trip")
        let inspectorStats = try await pumpAndMeasureCPU(window: window, ticks: 15)
        let inspectorWebView = findWebViews(in: window.contentView).first
        XCTAssertNotNil(inspectorWebView, "Selecting a Space in the Inspector should mount WKWebView inline")
        XCTAssertLessThan(inspectorStats.cpu / max(0.1, inspectorStats.wall), 0.75, "Opening a Space in the Inspector must not spin CPU")

        // Entry point 2b: Expand full width (switches sidebar section to .spaces and sets launchedSpaceID)
        navigation.openSpace("trip")
        let expandStats = try await pumpAndMeasureCPU(window: window, ticks: 15)

        let webViewsAfterExpand = findWebViews(in: window.contentView)
        XCTAssertGreaterThanOrEqual(webViewsAfterExpand.count, 2, "Expanding Space full width with Inspector open should render both WebViews cleanly")
        XCTAssertLessThan(expandStats.cpu / max(0.1, expandStats.wall), 0.75, "Expanding a Space full width must not spin CPU")
    }
}
