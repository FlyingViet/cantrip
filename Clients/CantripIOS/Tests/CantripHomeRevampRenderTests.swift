import SwiftUI
import UIKit
import XCTest
@testable import Hermes

private final class HomeRevampIOSProtocol: URLProtocol {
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

/// Renders verified simulator PNG screenshots of the Cantrip iOS & iPhone Duo UI revamp:
/// standard iPhone (chat, revamped drawer + multi-server selector, compact Inspector) and
/// iPhone Duo unfolded (wider table + floating composer + collapsible right Inspector + sidebar).
@MainActor
final class CantripHomeRevampRenderTests: XCTestCase {
    private let homeID = "7EAE0CE5-8C8B-4652-9FD0-214867A90E5D"
    private let cantripTabID = "60000000-0000-0000-0000-000000000001"
    private let deployTabID = "60000000-0000-0000-0000-000000000002"
    private let bassTabID = "60000000-0000-0000-0000-000000000003"
    private let siftTabID = "60000000-0000-0000-0000-000000000004"

    private func fixture() async throws -> (CantripRemoteModel, HermesEnv) {
        let suite = "CantripHomeRevampRenderTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var store: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { store[$0] },
            write: { store[$0] = $1 },
            remove: { store.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let mini = try profiles.add(ServerDraft(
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
        try profiles.select(mini)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HomeRevampIOSProtocol.self]
        let session = URLSession(configuration: config)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )

        let now = Date().timeIntervalSince1970
        let reply = """
        Here is how the revamped Cantrip Home adapts across devices:

        | Device | Navigation & Composer | Inspector |
        |---|---|---|
        | iPhone | 2x2 drawer + multi-server footer + floating card | Compact Live / Spaces / Terminal sheet |
        | iPhone Duo (Unfolded) | Full-width top bar + 1020pt table width | Collapsible side-by-side right Inspector |
        | macOS Host | Layout 1 sidebar + Local switcher footer | Collapsible right Inspector (⌘]) |

        **Result:** Clean dark surfaces, zero raw Tailscale hostnames in the header, and real live status everywhere.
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
                "messages": [
                    [
                        "id": "u1",
                        "role": "user",
                        "text": "How does the new Cantrip Home UI adapt across iPhone, Duo, and Mac?",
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
                        "text": reply,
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
                    "status": "Running iPhone & Duo UI verification…",
                    "isLocked": true,
                    "lastActivityAt": now - 15,
                    "backend": "Copilot",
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
                    "pendingInputs": [[
                        "id": UUID().uuidString,
                        "kind": "approval",
                        "source": "Copilot",
                        "title": "Approve release tag push",
                        "detail": "Ready to push tag.",
                        "choices": ["once", "deny"],
                        "allowsFreeform": false,
                        "expiresAt": now + 600,
                    ]],
                    "isLocked": true,
                    "lastActivityAt": now - 7200,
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
                    "lastActivityAt": now - 18000,
                    "backend": "Claude Code",
                ],
                [
                    "id": siftTabID,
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
                ["id": "up2", "kind": "scheduled", "title": "Personal ops briefing", "nextRunAt": now + 3600 * 11, "schedule": "Daily 8:00 AM", "owner": "Cantrip Home", "state": "scheduled", "group": "next", "canResume": false],
            ],
        ])

        HomeRevampIOSProtocol.handler = { request in
            switch request.url?.path ?? "" {
            case "/api/v1/home": return (200, homePayload)
            case "/api/v1/sessions": return (200, sessionsPayload)
            case "/api/v1/home/spaces": return (200, spacesPayload)
            case "/api/v1/home/upcoming": return (200, upcomingPayload)
            case "/api/v1/home/tasks": return (200, Data(#"{"tasks":[],"revision":"t1"}"#.utf8))
            case "/api/v1/home/artifacts": return (200, Data(#"{"artifacts":[],"revision":"a1"}"#.utf8))
            case "/api/v1/home/background": return (200, Data(#"{"sessionID":"bg","runs":[],"queued":[],"revision":"b1"}"#.utf8))
            default: return (200, homePayload)
            }
        }

        addTeardownBlock { @MainActor in
            remote.setAppActive(false)
            session.invalidateAndCancel()
            HomeRevampIOSProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        env.select(.home)
        remote.setAppActive(true)
        await remote.selectHome()
        await remote.refresh()
        await remote.refreshHomeSpaces()
        await remote.refreshHomeUpcoming()
        return (remote, env)
    }

    private func renderWindow<V: View>(
        _ view: V,
        size: CGSize,
        to url: URL,
        scene: UIWindowScene
    ) async throws {
        let controller = UIHostingController(rootView: view.preferredColorScheme(.dark))
        controller.overrideUserInterfaceStyle = .dark
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(550))
        controller.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try XCTUnwrap(image.pngData()).write(to: url)
    }

    /// Set `TEST_RUNNER_IOS_REVAMP_ARTIFACT_DIR` to render iPhone and iPhone Duo unfolded PNG previews.
    func testIOSAndDuoRevampScreenshots() async throws {
        let directory = ProcessInfo.processInfo.environment["TEST_RUNNER_IOS_REVAMP_ARTIFACT_DIR"]
        guard let directory, !directory.isEmpty else {
            throw XCTSkip("Set TEST_RUNNER_IOS_REVAMP_ARTIFACT_DIR to render iOS revamp screenshots.")
        }
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (remote, env) = try await fixture()

        // 1. Standard iPhone — Chat view (quiet header, floating composer)
        try await renderWindow(
            ChatView(env: env, remote: remote),
            size: CGSize(width: 393, height: 852),
            to: output.appendingPathComponent("ios-iphone-chat.png"),
            scene: scene
        )

        // 2. Standard iPhone — Revamped Drawer with multi-server selector & Local footer
        let drawer = ZStack(alignment: .leading) {
            ChatView(env: env, remote: remote)
            Color.black.opacity(0.45).ignoresSafeArea()
            CantripDuoSidebar(
                model: remote,
                slashCommands: remote.slashCommands,
                isHomeShown: true,
                homeSection: .chat,
                showsSkills: false,
                slashToken: nil,
                highlighted: nil,
                canOpenModelSettings: true,
                backgroundStatus: nil,
                isListening: false,
                isSpeaking: false,
                onSelectSection: { _ in },
                onSelectTab: { _ in },
                onCreateTab: {},
                onRename: { _ in },
                onClose: { _ in },
                onOpenBackground: {},
                onCustomizeMascot: {},
                onChoose: { _ in },
                placement: .drawer,
                isModal: true,
                onOpenSettings: {},
                onManageHosts: {},
                onSelectLocal: {},
                isLocalActive: false
            )
            .frame(width: 312)
        }
        try await renderWindow(
            drawer,
            size: CGSize(width: 393, height: 852),
            to: output.appendingPathComponent("ios-iphone-drawer.png"),
            scene: scene
        )

        // 3. Standard iPhone — Compact Inspector Sheet (Live segment)
        let compactInspector = VStack(spacing: 0) {
            Spacer().frame(height: 110)
            CantripHomeInspectorView(
                remote: remote,
                segment: .constant(.live),
                selectedSpaceID: .constant(nil),
                onOpenTab: { _ in },
                onOpenHomeChat: { _ in },
                onSendToHomeChat: { _ in },
                onOpenBackground: { _ in },
                onOpenTasks: {},
                onOpenSpaceFullScreen: { _ in },
                onClose: {},
                showsCloseButton: true
            )
            .clipShape(UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20, style: .continuous))
            .overlay(
                UnevenRoundedRectangle(topLeadingRadius: 20, topTrailingRadius: 20, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
            )
        }
        .background(CantripHomeTheme.canvasBackground.opacity(0.85))
        try await renderWindow(
            compactInspector,
            size: CGSize(width: 393, height: 852),
            to: output.appendingPathComponent("ios-iphone-inspector.png"),
            scene: scene
        )

        // 4. iPhone Duo Unfolded (951x669) — Wide table + floating composer + collapsible right Inspector side-by-side
        let duoUnfoldedInspector = VStack(spacing: 0) {
            CantripDuoTopBar(
                isUnfolded: true,
                isSidebarOpen: false,
                workingCount: 1,
                inputCount: 1,
                statusColor: CantripHomeTheme.connectedGreen,
                showsInlineClockAndBattery: true,
                isNavigationEnabled: true,
                onToggleNavigation: {}
            ) {
                HStack(spacing: 7) {
                    CantripMascotView(mood: .idle, outfit: .starryPlush, size: 26).clipShape(Circle())
                    Text("Pip").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Text(remote.selectedSession?.conciseHeaderMetadata ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } auxiliary: {
                EmptyView()
            } capsuleActions: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .frame(width: 32, height: 32)
                Image(systemName: "display")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
            }
            .frame(height: 44)
            .padding(.trailing, 72)
            .background(CantripHomeTheme.sidebarBackground)
            Divider().overlay(CantripHomeTheme.hairline)

            HStack(spacing: 0) {
                ChatView(env: env, remote: remote)
                    .environment(\.cantripDuoTopBar, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(CantripHomeTheme.hairline).frame(width: 1)
                CantripHomeInspectorView(
                    remote: remote,
                    segment: .constant(.live),
                    selectedSpaceID: .constant(nil),
                    onOpenTab: { _ in },
                    onOpenHomeChat: { _ in },
                    onSendToHomeChat: { _ in },
                    onOpenBackground: { _ in },
                    onOpenTasks: {},
                    onOpenSpaceFullScreen: { _ in },
                    onClose: {},
                    showsCloseButton: false
                )
                .frame(width: CantripHomeTheme.inspectorCompactWidth)
            }
        }
        .background(CantripHomeTheme.canvasBackground)
        try await renderWindow(
            duoUnfoldedInspector,
            size: CGSize(width: 951, height: 669),
            to: output.appendingPathComponent("ios-duo-unfolded-inspector.png"),
            scene: scene
        )

        // 5. iPhone Duo Unfolded (951x669) — Revamped sidebar open beside chat + wider table + floating composer
        let duoUnfoldedSidebar = VStack(spacing: 0) {
            CantripDuoTopBar(
                isUnfolded: true,
                isSidebarOpen: true,
                workingCount: 1,
                inputCount: 1,
                statusColor: CantripHomeTheme.connectedGreen,
                showsInlineClockAndBattery: true,
                isNavigationEnabled: true,
                onToggleNavigation: {}
            ) {
                HStack(spacing: 7) {
                    CantripMascotView(mood: .idle, outfit: .starryPlush, size: 26).clipShape(Circle())
                    Text("Pip").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    Text(remote.selectedSession?.conciseHeaderMetadata ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } auxiliary: {
                EmptyView()
            } capsuleActions: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                Image(systemName: "display")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                Image(systemName: "gearshape")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
            }
            .frame(height: 44)
            .padding(.trailing, 72)
            .background(CantripHomeTheme.sidebarBackground)
            Divider().overlay(CantripHomeTheme.hairline)

            HStack(spacing: 0) {
                CantripDuoSidebar(
                    model: remote,
                    slashCommands: remote.slashCommands,
                    isHomeShown: true,
                    homeSection: .chat,
                    showsSkills: false,
                    slashToken: nil,
                    highlighted: nil,
                    canOpenModelSettings: true,
                    backgroundStatus: nil,
                    isListening: false,
                    isSpeaking: false,
                    onSelectSection: { _ in },
                    onSelectTab: { _ in },
                    onCreateTab: {},
                    onRename: { _ in },
                    onClose: { _ in },
                    onOpenBackground: {},
                    onCustomizeMascot: {},
                    onChoose: { _ in },
                    placement: .beside,
                    isModal: false,
                    onOpenSettings: nil,
                    onManageHosts: {},
                    onSelectLocal: {},
                    isLocalActive: false
                )
                Rectangle().fill(CantripHomeTheme.hairline).frame(width: 1)
                ChatView(env: env, remote: remote)
                    .environment(\.cantripDuoTopBar, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(CantripHomeTheme.canvasBackground)
        try await renderWindow(
            duoUnfoldedSidebar,
            size: CGSize(width: 951, height: 669),
            to: output.appendingPathComponent("ios-duo-unfolded-sidebar.png"),
            scene: scene
        )
    }

    /// Regression test: section headers (e.g. `HARNESS · 2`, `APPS · 2`) and inactive quick-nav
    /// tile icons inside `CantripDuoSidebar` mounted in `CantripTabDrawer` must render with crisp
    /// contrast against `CantripHomeTheme.sidebarBackground` (never collapsing into the background
    /// under `.regularMaterial` vibrancy or dark-mode secondary styling).
    func testSidebarSectionHeadersAndQuickNavIconsVisibleInsideTabDrawer() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let (remote, _) = try await fixture()

        let harness = Color.black.ignoresSafeArea()
            .cantripTabDrawer(isPresented: .constant(true), isEnabled: true) {
                CantripDuoSidebar(
                    model: remote,
                    slashCommands: remote.slashCommands,
                    isHomeShown: true,
                    homeSection: .chat,
                    showsSkills: false,
                    slashToken: nil,
                    highlighted: nil,
                    canOpenModelSettings: true,
                    backgroundStatus: nil,
                    isListening: false,
                    isSpeaking: false,
                    onSelectSection: { _ in },
                    onSelectTab: { _ in },
                    onCreateTab: {},
                    onRename: { _ in },
                    onClose: { _ in },
                    onOpenBackground: {},
                    onCustomizeMascot: {},
                    onChoose: { _ in },
                    placement: .drawer,
                    isModal: true,
                    onOpenSettings: {},
                    onManageHosts: {},
                    onSelectLocal: {},
                    isLocalActive: false
                )
            }

        let size = CGSize(width: 466, height: 678)
        let controller = UIHostingController(rootView: harness.preferredColorScheme(.dark))
        controller.overrideUserInterfaceStyle = .dark
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await Task.sleep(for: .milliseconds(550))
        controller.view.layoutIfNeeded()

        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let cgImage = try XCTUnwrap(image.cgImage)

        // Locate the first section header button frame (`drawer.section.sec-harness`) and verify
        // bright readable foreground pixels exist in its left title region (not dark-on-dark).
        func maxLuminance(in rect: CGRect) -> Double {
            guard let dataProvider = cgImage.dataProvider, let cfData = dataProvider.data else { return 0 }
            let ptr = CFDataGetBytePtr(cfData)!
            let bpp = cgImage.bitsPerPixel / 8
            let bpr = cgImage.bytesPerRow
            let scaleX = CGFloat(cgImage.width) / size.width
            let scaleY = CGFloat(cgImage.height) / size.height
            let minX = max(0, Int(rect.minX * scaleX))
            let maxX = min(cgImage.width - 1, Int(rect.maxX * scaleX))
            let minY = max(0, Int(rect.minY * scaleY))
            let maxY = min(cgImage.height - 1, Int(rect.maxY * scaleY))
            var best = 0.0
            for y in minY...maxY {
                for x in minX...maxX {
                    let offset = y * bpr + x * bpp
                    let r = Double(ptr[offset]) / 255.0
                    let g = Double(ptr[offset + 1]) / 255.0
                    let b = Double(ptr[offset + 2]) / 255.0
                    let lum = (r + g + b) / 3.0
                    if lum > best { best = lum }
                }
            }
            return best
        }

        // Exact coordinates of section header titles (`HARNESS · 2`, `APPS · 2`) and inactive
        // quick-nav tile icons (`Tasks`, `Spaces`) inside `CantripTabDrawer` on 466x678.
        let harnessHeaderLum = maxLuminance(in: CGRect(x: 16, y: 224, width: 140, height: 28))
        let appsHeaderLum = maxLuminance(in: CGRect(x: 16, y: 352, width: 140, height: 30))
        let tasksIconLum = maxLuminance(in: CGRect(x: 180, y: 82, width: 18, height: 20))
        let spacesIconLum = maxLuminance(in: CGRect(x: 18, y: 128, width: 18, height: 20))

        XCTAssertGreaterThan(
            harnessHeaderLum, 0.45,
            "First section header (`HARNESS · 2`) must have readable contrast inside CantripTabDrawer (got \(harnessHeaderLum))"
        )
        XCTAssertGreaterThan(
            appsHeaderLum, 0.45,
            "Second section header (`APPS · 2`) must have readable contrast inside CantripTabDrawer (got \(appsHeaderLum))"
        )
        XCTAssertGreaterThan(
            tasksIconLum, 0.45,
            "Inactive `Tasks` tile icon must have readable contrast inside CantripTabDrawer (got \(tasksIconLum))"
        )
        XCTAssertGreaterThan(
            spacesIconLum, 0.45,
            "Inactive `Spaces` tile icon must have readable contrast inside CantripTabDrawer (got \(spacesIconLum))"
        )
    }
}
