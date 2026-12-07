import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// Real AppKit/SwiftUI window render verification for the Cantrip Home macOS revamp:
/// Layout 1 sidebar + floating composer, Concept 2 collapsible right Inspector (Live & Terminal),
/// multi-server selector footer, and unaffected Option-Space panel (`launcher.isActive == true`).
@MainActor
final class HomeRevampMacRenderTests: XCTestCase {
    private let homeID = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D"
    private let cantripTabID = "60000000-0000-0000-0000-000000000001"
    private let bassTabID = "60000000-0000-0000-0000-000000000002"
    private let deployTabID = "60000000-0000-0000-0000-000000000003"
    private let siftsTabID = "60000000-0000-0000-0000-000000000004"

    private func fixtureModel() async throws -> (CantripRemoteModel, HermesEnv, UserDefaults) {
        let suite = "HomeRevampMacRenderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var store: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { store[$0] },
            write: { store[$0] = $1 },
            remove: { store.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let macMini = try profiles.add(ServerDraft(
            name: "work-mac-mini.cantrip.example",
            url: "https://work-mac-mini.cantrip.example",
            credential: "tok-mini",
            tailscaleOnly: true
        ))
        _ = try profiles.add(ServerDraft(
            name: "Studio",
            url: "https://studio-box.cantrip.example",
            credential: "tok-studio",
            tailscaleOnly: true
        ))
        _ = try profiles.add(ServerDraft(
            name: "MacBook Pro",
            url: "https://laptop.cantrip.example",
            credential: "tok-mbp",
            tailscaleOnly: true
        ))
        try profiles.select(macMini)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StartFreshRequestProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )

        let now = Date().timeIntervalSince1970
        let homeReply = """
        Here is a quick comparison across the active surfaces so you can verify wider table readability alongside comfortable prose wrapping.

        | Surface | Primary Role | Layout Adaptation |
        |---|---|---|
        | Cantrip Home (macOS) | Full dev + ops hub with project tabs, Tasks, Spaces, Artifacts | Layout 1 sidebar, 1020pt wide tables, collapsible right Inspector |
        | Cantrip Agent (iPhone & Duo) | Mobile + foldable client with full-width Duo top bar | 2x2 drawer nav, multi-server footer, floating composer, inline/sheet Inspector |
        | Option-Space Panel | Instant Spotlight-style quick ask + app/file launcher | Minimal single-pane composer with zero sidebar or inspector clutter |

        **Summary:** Tables and code blocks expand cleanly to 1020pt while regular prose stays comfortable around 820pt.
        """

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
                "supportsModelSettings": true,
                "supportsTabMentions": true,
                "supportsBackendCommands": true,
                "supportsImageAttachments": true,
                "supportsFileAttachments": true,
                "supportsTerminal": true,
                "supportsBackgroundRuns": true,
                "backgroundActiveCount": 1,
                "messages": [
                    [
                        "id": "u1",
                        "role": "user",
                        "text": "Compare the revamped Cantrip Home layout across macOS, iOS/Duo, and the Option-Space panel.",
                        "thinking": "",
                        "activities": [],
                        "promptUsage": [
                            "contextTokens": 321000,
                            "contextLimit": 983000,
                            "latestContextTokens": 321000,
                        ],
                    ],
                    [
                        "id": "a1",
                        "role": "assistant",
                        "text": homeReply,
                        "thinking": "",
                        "activities": [],
                    ],
                ],
                "queued": [],
            ] as [String: Any],
        ])

        let sessionsPayload = try JSONSerialization.data(withJSONObject: [
            "supportsTabSections": true,
            "sections": [
                ["id": "sec-harness", "name": "Harness"],
                ["id": "sec-apps", "name": "Apps"],
            ],
            "sessions": [
                [
                    "id": cantripTabID,
                    "title": "Cantrip",
                    "workdir": "/tmp/cantrip",
                    "sectionID": "sec-harness",
                    "isStreaming": true,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "status": "Verifying macOS & Duo screenshots…",
                    "isLocked": true,
                    "lastActivityAt": now - 12,
                    "backend": "Copilot",
                    "supportsTerminal": true,
                ],
                [
                    "id": deployTabID,
                    "title": "Release Pipeline",
                    "workdir": "/tmp/release",
                    "sectionID": "sec-harness",
                    "isStreaming": false,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "pendingInputCount": 1,
                    "pendingInputs": [
                        [
                            "id": UUID().uuidString,
                            "kind": "approval",
                            "source": "Copilot",
                            "title": "Confirm tag push for v1.3.0",
                            "detail": "Ready to push release tag.",
                            "choices": ["once", "deny"],
                            "allowsFreeform": false,
                            "expiresAt": now + 600,
                        ],
                    ],
                    "isLocked": true,
                    "lastActivityAt": now - 3600 * 2,
                    "backend": "Copilot",
                ],
                [
                    "id": bassTabID,
                    "title": "Bass Compass",
                    "workdir": "/tmp/bass",
                    "sectionID": "sec-apps",
                    "isStreaming": false,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "isLocked": true,
                    "lastActivityAt": now - 3600 * 5,
                    "backend": "Claude Code",
                ],
                [
                    "id": siftsTabID,
                    "title": "Sift",
                    "workdir": "/tmp/sift",
                    "sectionID": "sec-apps",
                    "isStreaming": false,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": 0,
                    "lastActivityAt": now - 86400 * 2,
                    "backend": "Copilot",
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

        let spacesPayload = try JSONSerialization.data(withJSONObject: [
            "revision": "sp1",
            "spaces": [
                ["id": "trip", "name": "Toronto Trip", "subtitle": "Dec 12–29 · Pack", "icon": "paperplane.fill", "accent": "#38BDF8", "pinned": true],
                ["id": "bass", "name": "Bass Compass", "subtitle": "HQ · 17 festivals", "icon": "music.note", "accent": "#A78BFA", "pinned": true],
                ["id": "bills", "name": "Bills & Renewals", "subtitle": "5 due soon", "icon": "creditcard.fill", "accent": "#34D399", "pinned": true],
                ["id": "apt", "name": "NYC 1BR Daily", "subtitle": "Updated 9:00 AM", "icon": "house.fill", "accent": "#FBBF24", "pinned": true],
                ["id": "gym", "name": "Workout Log", "subtitle": "Weekly streak", "icon": "figure.run", "accent": "#F472B6", "pinned": false],
            ],
        ])

        let upcomingPayload = try JSONSerialization.data(withJSONObject: [
            "revision": "u1",
            "items": [
                ["id": "up1", "kind": "scheduled", "title": "Weekly spend report", "nextRunAt": now + 3600 * 3, "schedule": "Mondays 6:00 AM", "owner": "Cantrip Home", "state": "scheduled", "group": "next", "canResume": false],
                ["id": "up2", "kind": "scheduled", "title": "Nightly backup check", "nextRunAt": now + 3600 * 9, "schedule": "Daily 10:00 PM", "owner": "Cantrip Home", "state": "scheduled", "group": "next", "canResume": false],
                ["id": "up3", "kind": "scheduled", "title": "Personal ops briefing", "nextRunAt": now + 3600 * 14, "schedule": "Daily 8:00 AM", "owner": "Cantrip Home", "state": "scheduled", "group": "next", "canResume": false],
            ],
        ])

        let terminalPayload = try JSONSerialization.data(withJSONObject: [
            "epoch": "e1",
            "start": 0,
            "end": 124,
            "text": "$ git status -s\n M Clients/CantripGatewayMac/Sources/Home/MacHomeWindow.swift\n$ make check\nmake check passed (0 issues)\n",
            "reset": true,
            "isRunning": false,
            "agentCommandRunning": false,
            "history": ["git status -s", "make check"],
            "workdir": "/tmp/cantrip",
        ])

        StartFreshRequestProtocol.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/health" {
                if request.url?.host == "studio-box.cantrip.example" {
                    return (200, Data(#"{"status":"ok"}"#.utf8))
                }
                return (502, Data("offline".utf8))
            }
            switch path {
            case "/api/v1/home": return (200, homePayload)
            case "/api/v1/sessions": return (200, sessionsPayload)
            case "/api/v1/home/spaces": return (200, spacesPayload)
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
            StartFreshRequestProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        remote.setAppActive(true)
        await remote.selectHome()
        await remote.refresh()
        await remote.refreshHomeSpaces()
        await remote.refreshHomeUpcoming()
        return (remote, env, defaults)
    }

    private func captureBitmap(_ window: NSWindow, preferWindowServer: Bool = false) throws -> NSBitmapImageRep {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        if preferWindowServer, window.windowNumber > 0 {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-win-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: tmp) }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", tmp.path]
            try? proc.run()
            proc.waitUntilExit()
            if proc.terminationStatus == 0,
               let data = try? Data(contentsOf: tmp),
               let rep = NSBitmapImageRep(data: data) {
                return rep
            }
        }
        guard let rootView = window.contentView?.superview ?? window.contentView else {
            throw XCTSkip("Missing window view")
        }
        let rep = try XCTUnwrap(rootView.bitmapImageRepForCachingDisplay(in: rootView.bounds))
        rootView.cacheDisplay(in: rootView.bounds, to: rep)
        return rep
    }

    private func captureWindow(_ window: NSWindow, to url: URL, preferWindowServer: Bool = false) throws {
        let rep = try captureBitmap(window, preferWindowServer: preferWindowServer)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: url)
    }

    /// Always-on verification that the detail top bar blends seamlessly with the chat canvas
    /// (no lighter gray slab mismatch), aligns inline title + toolbar buttons vertically with the
    /// macOS traffic lights, and pushes right-side controls flush-right in Dark and Light Mode.
    func testTopBarBlendsSeamlesslyInDarkAndLightAppearance() async throws {
        let (remote, env, defaults) = try await fixtureModel()
        let localStore = DirectLocalStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("topbar-local-\(UUID().uuidString)"),
            defaults: defaults
        )
        let directLocal = DirectLocalChat(store: localStore)
        let voice = VoiceController()
        let envMap = ProcessInfo.processInfo.environment
        let outDir = (envMap["HOME_REVAMP_ARTIFACT_DIR"] ?? envMap["TEST_RUNNER_HOME_REVAMP_ARTIFACT_DIR"])
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir {
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        }

        for (label, scheme, appearanceName) in [
            ("dark", ColorScheme.dark, NSAppearance.Name.darkAqua),
            ("light", ColorScheme.light, NSAppearance.Name.aqua),
        ] {
            let navigation = MacHomeNavigation()
            navigation.showingInspector = false
            let hosting = NSHostingController(rootView: MacHomeWindow(
                env: env, remote: remote, voice: voice, navigation: navigation, directLocal: directLocal
            ).preferredColorScheme(scheme))
            hosting.sceneBridgingOptions = [.toolbars, .title]
            let window = NSWindow(contentViewController: hosting)
            window.title = "Cantrip Home"
            window.appearance = NSAppearance(named: appearanceName)
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            window.toolbarStyle = .unified
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = NSColor(CantripHomeTheme.canvasSurface(for: scheme))
            window.setContentSize(NSSize(width: 1440, height: 860))
            window.isReleasedWhenClosed = false
            window.makeKeyAndOrderFront(nil)
            defer { window.close() }

            try await Task.sleep(for: .milliseconds(350))
            remote.setAppActive(true)
            await remote.refresh()
            await remote.refreshHomeSpaces()
            await remote.refreshHomeUpcoming()
            try await Task.sleep(for: .milliseconds(450))

            XCTAssertTrue(window.titlebarAppearsTransparent, "\(label): titlebar must appear transparent")
            XCTAssertEqual(window.titlebarSeparatorStyle, .none, "\(label): titlebar separator must be .none")
            XCTAssertNotEqual(window.toolbar?.showsBaselineSeparator, true, "\(label): toolbar baseline separator must be off")

            // Verify NSTitlebarContainerView sits strictly above contentView in NSThemeFrame so the
            // full-bleed canvas never occludes or steals clicks from the top bar controls.
            let contentView = try XCTUnwrap(window.contentView)
            let frameView = try XCTUnwrap(contentView.superview)
            let contentIndex = try XCTUnwrap(frameView.subviews.firstIndex(of: contentView))
            let titlebarIndex = try XCTUnwrap(frameView.subviews.firstIndex(where: {
                NSStringFromClass(type(of: $0)).contains("TitlebarContainer")
            }))
            XCTAssertGreaterThan(titlebarIndex, contentIndex,
                                 "\(label): NSTitlebarContainerView must sit above contentView in NSThemeFrame")
            let titlebarView = frameView.subviews[titlebarIndex]

            // Verify vertical alignment, right-edge placement, and hit-testing of inline title & right-side controls.
            let closeBtn = try XCTUnwrap(window.standardWindowButton(.closeButton))
            let closeRect = closeBtn.convert(closeBtn.bounds, to: nil)
            let visibleItems = (window.toolbar?.items ?? []).compactMap { item -> (NSView, CGRect)? in
                guard let v = item.view, v.bounds.width > 10, v.bounds.height > 10 else { return nil }
                return (v, v.convert(v.bounds, to: nil))
            }.sorted { $0.1.minX < $1.1.minX }
            XCTAssertGreaterThanOrEqual(visibleItems.count, 2, "\(label): expected inline title + right-side action group")
            if let (_, titleRect) = visibleItems.first, let (actionsView, actionsRect) = visibleItems.last {
                XCTAssertEqual(titleRect.midY, closeRect.midY, accuracy: 2.5,
                               "\(label): inline title must align vertically with traffic lights")
                XCTAssertEqual(actionsRect.midY, closeRect.midY, accuracy: 2.5,
                               "\(label): right-side toolbar buttons must align vertically with traffic lights")
                XCTAssertGreaterThanOrEqual(actionsRect.maxX, window.frame.width - 40,
                                            "\(label): right-side toolbar buttons must sit flush-right (got maxX=\(actionsRect.maxX))")
                // Hit-test across the trailing action group (Background, Inspector, Terminal, More)
                // to confirm clicks reach the toolbar item instead of being swallowed by contentView.
                for fraction in [0.18, 0.52, 0.78, 0.93] as [CGFloat] {
                    let pt = NSPoint(x: actionsRect.minX + actionsRect.width * fraction, y: actionsRect.midY)
                    let hit = try XCTUnwrap(frameView.hitTest(pt), "\(label): hitTest returned nil at \(pt)")
                    XCTAssertTrue(hit.isDescendant(of: titlebarView),
                                  "\(label): click at \(pt) hit \(type(of: hit)) outside NSTitlebarContainerView")
                    XCTAssertTrue(hit.isDescendant(of: actionsView),
                                  "\(label): click at \(pt) hit \(type(of: hit)) instead of trailing toolbar actions")
                }
            }

            let rep = try captureBitmap(window, preferWindowServer: true)
            if let outDir {
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: outDir.appendingPathComponent("macos-topbar-\(label).png"))
            }

            // Sample an empty detail top-bar pixel (x = 55% width, y = 24pt from top, clear of title/buttons)
            // and an empty chat-canvas margin pixel (x = 300pt, y = 260pt — inside detail pane, left of reading column).
            let scaleX = CGFloat(rep.pixelsWide) / max(1, window.frame.width)
            let scaleY = CGFloat(rep.pixelsHigh) / max(1, window.frame.height)
            let topBarColor = try XCTUnwrap(rep.colorAt(x: Int((window.frame.width * 0.55) * scaleX), y: Int(24 * scaleY))?.usingColorSpace(.sRGB))
            let canvasColor = try XCTUnwrap(rep.colorAt(x: Int(300 * scaleX), y: Int(260 * scaleY))?.usingColorSpace(.sRGB))
            let maxDelta = max(
                abs(topBarColor.redComponent - canvasColor.redComponent),
                abs(topBarColor.greenComponent - canvasColor.greenComponent),
                abs(topBarColor.blueComponent - canvasColor.blueComponent)
            )
            XCTAssertLessThan(
                maxDelta, 0.025,
                "\(label): detail top bar (\(topBarColor)) must blend seamlessly with chat canvas (\(canvasColor)), delta=\(maxDelta)"
            )

            // Prove the trailing buttons actually rendered visible pixels above the canvas (not occluded).
            if let (_, actionsRect) = visibleItems.last {
                let xStart = max(0, Int(actionsRect.minX * scaleX))
                let xEnd = min(rep.pixelsWide - 1, Int(actionsRect.maxX * scaleX))
                let yTop = max(0, Int((window.frame.height - actionsRect.maxY) * scaleY))
                let yBottom = min(rep.pixelsHigh - 1, Int((window.frame.height - actionsRect.minY) * scaleY))
                var contrastingPixels = 0
                for py in stride(from: yTop, to: yBottom, by: 2) {
                    for px in stride(from: xStart, to: xEnd, by: 2) {
                        if let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) {
                            let d = max(
                                abs(c.redComponent - canvasColor.redComponent),
                                abs(c.greenComponent - canvasColor.greenComponent),
                                abs(c.blueComponent - canvasColor.blueComponent)
                            )
                            if d > 0.12 { contrastingPixels += 1 }
                        }
                    }
                }
                XCTAssertGreaterThan(contrastingPixels, 40,
                                     "\(label): right-side toolbar buttons must render visible pixels (found \(contrastingPixels))")
            }

            // Exercise live section/tab switching and verify trailing controls remain above contentView.
            if label == "dark" {
                for section in [CantripHomeSection.tasks, .spaces, .artifacts, .chat] {
                    navigation.showHome(section)
                    try await Task.sleep(for: .milliseconds(150))
                    let ci = try XCTUnwrap(frameView.subviews.firstIndex(of: contentView))
                    let ti = try XCTUnwrap(frameView.subviews.firstIndex(where: {
                        NSStringFromClass(type(of: $0)).contains("TitlebarContainer")
                    }))
                    XCTAssertGreaterThan(ti, ci, "section \(section.rawValue): titlebar must stay above contentView")
                }

                // Switch to a project tab (tabToolbar) and verify controls remain hit-testable.
                navigation.openTab(cantripTabID)
                try await Task.sleep(for: .milliseconds(250))
                let tabItems = (window.toolbar?.items ?? []).compactMap { item -> (NSView, CGRect)? in
                    guard let v = item.view, v.bounds.width > 10, v.bounds.height > 10 else { return nil }
                    return (v, v.convert(v.bounds, to: nil))
                }.sorted { $0.1.minX < $1.1.minX }
                if let (tabActions, tabRect) = tabItems.last {
                    let pt = NSPoint(x: tabRect.midX, y: tabRect.midY)
                    let hit = try XCTUnwrap(frameView.hitTest(pt))
                    XCTAssertTrue(hit.isDescendant(of: tabActions), "tab view: trailing toolbar must remain hit-testable")
                }
                if let outDir {
                    try captureWindow(window, to: outDir.appendingPathComponent("macos-topbar-dark-tab.png"),
                                      preferWindowServer: true)
                }

                // Return to Home chat, toggle Inspector open, and capture full-width inspector screenshot.
                navigation.showHome(.chat)
                navigation.inspectorSegment = .live
                navigation.showingInspector = true
                try await Task.sleep(for: .milliseconds(450))
                if let outDir {
                    try captureWindow(window, to: outDir.appendingPathComponent("macos-topbar-dark-inspector.png"),
                                      preferWindowServer: true)
                }
            }
        }
    }

    /// Set `TEST_RUNNER_HOME_REVAMP_ARTIFACT_DIR` to export verified macOS PNG screenshots.
    func testHomeRevampMacScreenshots() async throws {
        let directory = ProcessInfo.processInfo.environment["TEST_RUNNER_HOME_REVAMP_ARTIFACT_DIR"]
        guard let directory, !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_HOME_REVAMP_ARTIFACT_DIR to render macOS revamp screenshots.")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let (remote, env, defaults) = try await fixtureModel()
        let navigation = MacHomeNavigation()
        navigation.showingInspector = false
        let localStore = DirectLocalStore(
            directory: FileManager.default.temporaryDirectory.appendingPathComponent("revamp-local-\(UUID().uuidString)"),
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
        window.setContentSize(NSSize(width: 1440, height: 860))
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }

        try await Task.sleep(for: .milliseconds(350))
        // Non-Scene test host reports `.background` scenePhase onAppear; reactivate polling so live connected state renders.
        remote.setAppActive(true)
        await remote.refresh()
        await remote.refreshHomeSpaces()
        await remote.refreshHomeUpcoming()
        try await Task.sleep(for: .milliseconds(450))
        try captureWindow(window, to: output.appendingPathComponent("macos-home-layout1-closed.png"))

        // Toggle Inspector open -> Live segment
        navigation.inspectorSegment = .live
        navigation.showingInspector = true
        try await Task.sleep(for: .milliseconds(600))
        try captureWindow(window, to: output.appendingPathComponent("macos-home-inspector-live.png"))

        // Switch Inspector -> Terminal segment
        navigation.inspectorSegment = .terminal
        try await Task.sleep(for: .milliseconds(600))
        try captureWindow(window, to: output.appendingPathComponent("macos-home-inspector-terminal.png"))

        // Render the sidebar with the multi-server selector menu open above the footer
        let footerView = CantripServerSelectorFooter(
            remote: remote,
            isLocalActive: false,
            onSelectLocal: {},
            onManageHosts: {}
        )
        let serverPreview = ZStack(alignment: .bottomLeading) {
            MacHomeSidebar(env: env, remote: remote, voice: voice, navigation: navigation) {}
                .frame(width: 268, height: 760)
            footerView.serverMenuContent
                .background(CantripHomeTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.45), radius: 18, y: 8)
                .padding(.leading, 12)
                .padding(.bottom, 56)
        }
        .frame(width: 340, height: 760, alignment: .leading)
        .background(CantripHomeTheme.canvasBackground)
        .preferredColorScheme(.dark)
        let popHost = NSHostingView(rootView: serverPreview)
        popHost.appearance = NSAppearance(named: .darkAqua)
        let popWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 340, height: 760),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        popWindow.appearance = NSAppearance(named: .darkAqua)
        popWindow.contentView = popHost
        popWindow.isReleasedWhenClosed = false
        popWindow.orderFront(nil)
        defer { popWindow.close() }
        try await Task.sleep(for: .milliseconds(350))
        try captureWindow(popWindow, to: output.appendingPathComponent("macos-server-selector-menu.png"))

        // Option-Space launcher panel (`launcher.isActive == true`): clean and minimal
        let panelLauncher = MacPanelLauncher()
        panelLauncher.onQuery = { _ in }
        let panelNav = MacHomeNavigation()
        panelNav.attach(env: env, remote: remote)
        let panelVM = ChatViewModel(env: env, remote: remote, voice: voice)
        panelVM.syncRemoteTranscript()
        let panelView = VStack(spacing: 0) {
            HStack {
                Image(systemName: "house.fill").foregroundStyle(.tint)
                Text("Perry").font(.headline)
                Spacer()
                Image(systemName: "macwindow").foregroundStyle(.secondary)
                Image(systemName: "gearshape").foregroundStyle(.secondary)
                Image(systemName: "pin").foregroundStyle(.secondary)
                Image(systemName: "xmark").foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.bar)
            Divider()
            MacHomeChatView(
                remote: remote, vm: panelVM, voice: voice, navigation: panelNav,
                slashCommands: remote.slashCommands, isTab: false,
                launcher: panelLauncher, showsTerminal: false
            )
        }
        .frame(width: 720, height: 560)
        .preferredColorScheme(.dark)
        let panelHost = NSHostingView(rootView: panelView)
        panelHost.appearance = NSAppearance(named: .darkAqua)
        let panelWindow = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 560),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false
        )
        panelWindow.titleVisibility = .hidden
        panelWindow.titlebarAppearsTransparent = true
        panelWindow.appearance = NSAppearance(named: .darkAqua)
        panelWindow.contentView = panelHost
        panelWindow.isReleasedWhenClosed = false
        panelWindow.orderFront(nil)
        defer { panelWindow.close() }
        try await Task.sleep(for: .milliseconds(450))
        try captureWindow(panelWindow, to: output.appendingPathComponent("macos-option-space-panel.png"))
    }

    private func findButton(identifier: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton,
           button.accessibilityIdentifier() == identifier {
            return button
        }
        for sub in view.subviews {
            if let hit = findButton(identifier: identifier, in: sub) { return hit }
        }
        return nil
    }
}
