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

        Self.allowedTabs = [Self.pagesTab]
        Self.publisherBodies = []
        Self.isAsking = false
        func tab(_ id: String, _ title: String) -> [String: Any] {
            ["id": id, "title": title, "workdir": "/tmp", "isStreaming": false, "canResume": false,
             "councilMode": false, "queuedCount": 0]
        }
        let sessionsPayload = try JSONSerialization.data(withJSONObject: [
            "sessions": [tab(Self.pagesTab, "Pages"), tab(Self.appTab, "Sample App")],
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
            "publisherCount": 1,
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
            case "/api/v1/home/spaces/publishers": return (200, try Self.publishers(after: request))
            case "/api/v1/home/spaces/trip/history": return (200, Data(Self.historyPayload.utf8))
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

    // MARK: Tabs that can publish

    private static let pagesTab = "11111111-1111-4111-8111-111111111111"
    private static let appTab = "22222222-2222-4222-8222-222222222222"
    private static var allowedTabs: [String] = []
    private static var publisherBodies: [[String: Any]] = []
    /// Whether the Mac is asking about the Sample App tab on its screen.
    private static var isAsking = false
    private static let historyPayload = """
    {"id":"trip","name":"Toronto Trip","history":[
     {"bundleRevision":"B2222222-0000-4000-8000-000000000000","stateRevision":"s1","at":"2026-12-20T18:00:00Z",
      "by":{"kind":"tab","name":"Pages","tabID":"\(pagesTab)"},"changes":["page","actions"]},
     {"bundleRevision":"B1111111-0000-4000-8000-000000000000","stateRevision":"s1","at":"2026-12-19T18:00:00Z",
      "by":{"kind":"home","name":"Cantrip Home"},"changes":["created"]}]}
    """

    /// The Mac's list, after the change a POST asks for.
    private static func publishers(after request: URLRequest) throws -> Data {
        if request.httpMethod == "POST" {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4_096)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            }
            let json = try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
            publisherBodies.append(json)
            let id = json["tabID"] as? String ?? ""
            allowedTabs.removeAll { $0 == id }
            if json["allowed"] as? Bool == true { allowedTabs.append(id) }
        }
        var reply: [String: Any] = ["publishers": allowedTabs.map { id -> [String: Any] in
            ["tabID": id, "title": id == pagesTab ? "Pages" : "Sample App", "open": true, "grantedAt": "2026-12-19T18:00:00Z"]
        }]
        if isAsking { reply["asking"] = ["tabID": appTab, "title": "Sample App", "on": "Test Mac"] }
        return try JSONSerialization.data(withJSONObject: reply)
    }

    private func snapshot(_ view: NSView, _ name: String) throws {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let shot = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        if let folder = ProcessInfo.processInfo.environment["SPACE_PUBLISHING_SHOTS"], !folder.isEmpty {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
    }

    func testTheOwnerSeesAllowsAndRemovesTabsThatCanPublish() async throws {
        let (remote, _, _) = try await fixtureModel()
        XCTAssertEqual(remote.homeSpacePublisherCount, 1)
        XCTAssertEqual(remote.spacePublisherCandidates.map(\.id), [Self.pagesTab, Self.appTab], "Home isn't offered")
        let listed = try await remote.fetchSpacePublishers()
        XCTAssertEqual(listed.publishers.map(\.title), ["Pages"])
        XCTAssertNotNil(listed.publishers.first?.grantedAt)

        let removed = try await remote.setSpacePublisher(tabID: Self.pagesTab, allowed: false)
        XCTAssertTrue(removed.publishers.isEmpty)
        XCTAssertEqual(remote.homeSpacePublisherCount, 0)
        _ = try await remote.setSpacePublisher(tabID: Self.appTab, allowed: true)
        XCTAssertEqual(remote.homeSpacePublisherCount, 1)
        XCTAssertEqual(Self.publisherBodies.compactMap { $0["tabID"] as? String }, [Self.pagesTab, Self.appTab])
        XCTAssertEqual(Self.publisherBodies.compactMap { $0["allowed"] as? Bool }, [false, true])

        let history = try await remote.fetchSpaceHistory(id: "trip").history
        XCTAssertEqual(history.map(\.summary), ["Page and actions updated", "Created"])
        XCTAssertEqual(history.map(\.publisherLine), ["Tab “Pages”", "Cantrip Home"])
    }

    func testTabsThatCanPublishAndHistoryRender() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = false
        let window = makeHostedWindow(env: env, remote: remote, navigation: navigation, defaults: defaults)
        defer { window.close() }
        navigation.showHome(.spaces)
        _ = try await pumpAndMeasureCPU(window: window, ticks: 8)
        try snapshot(try XCTUnwrap(window.contentView), "spaces")

        let summary = try XCTUnwrap(remote.homeSpaces.first { $0.id == "trip" })
        let sheets: [(String, AnyView)] = [
            ("publishers", AnyView(CantripSpacePublishersSheet(remote: remote))),
            ("publishers-asking", AnyView(CantripSpacePublishersSheet(remote: remote))),
            ("history", AnyView(CantripSpaceHistorySheet(remote: remote, space: summary))),
        ]
        for (name, sheet) in sheets {
            Self.isAsking = name == "publishers-asking"
            let host = NSWindow(contentViewController: NSHostingController(rootView: sheet.preferredColorScheme(.dark)))
            host.appearance = NSAppearance(named: .darkAqua)
            host.setContentSize(NSSize(width: 520, height: 460))
            host.isReleasedWhenClosed = false
            host.makeKeyAndOrderFront(nil)
            let stats = try await pumpAndMeasureCPU(window: host, ticks: 8)
            XCTAssertLessThan(stats.cpu / max(0.1, stats.wall), 0.75, "\(name) must not spin the main thread")
            try snapshot(try XCTUnwrap(host.contentView), name)
            host.close()
        }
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

    func testOpeningSpaceFromLiveInspectorOpensMainSpacesTabWithoutSpinningCPU() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = true
        navigation.inspectorSegment = .live
        XCTAssertEqual(CantripInspectorSegment.allCases, [.activity, .live, .terminal])
        let window = makeHostedWindow(env: env, remote: remote, navigation: navigation, defaults: defaults)
        defer { window.close() }

        _ = try await pumpAndMeasureCPU(window: window, ticks: 4)
        remote.setAppActive(true)
        await remote.refreshHomeSpaces()
        _ = try await pumpAndMeasureCPU(window: window, ticks: 4)

        // Launching a Space from Live Inspector's Pinned Spaces opens it in the main Spaces tab (no duplicate Spaces inspector tab).
        navigation.openSpace("trip")
        let expandStats = try await pumpAndMeasureCPU(window: window, ticks: 15)

        let webViewsAfterExpand = findWebViews(in: window.contentView)
        XCTAssertGreaterThanOrEqual(webViewsAfterExpand.count, 1, "Launching Space from Live Inspector should mount its WKWebView in the main Spaces tab")
        XCTAssertLessThan(expandStats.cpu / max(0.1, expandStats.wall), 0.75, "Opening a Space with Inspector open must not spin CPU")
    }
}
