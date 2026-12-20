import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Hermes

final class FamiliarTests: XCTestCase {
    @MainActor
    func testConversationDraftsDoNotFollowBotOrHostSwitches() {
        let store = FamiliarStore()
        let first = UUID().uuidString, second = UUID().uuidString
        store.draft = "Main note"
        store.selectAgent(first)
        XCTAssertTrue(store.draft.isEmpty)
        store.draft = "Private draft"
        store.selectAgent(second)
        XCTAssertTrue(store.draft.isEmpty)
        store.selectAgent(first)
        XCTAssertEqual(store.draft, "Private draft")
        store.selectAgent(nil)
        XCTAssertEqual(store.draft, "Main note")
        store.serverChanged()
        store.selectAgent(first)
        XCTAssertTrue(store.draft.isEmpty)
    }

    func testSpaceKitHTMLNeutralizesScriptCloseAndEnforcesOfflineCSP() {
        let summary = CantripSpaceSummary(
            id: "11111111-1111-4111-8111-111111111111",
            name: "Trip <Planner>",
            subtitle: "Tokyo",
            icon: "airplane",
            accent: "#FF9F0A",
            pinned: true,
            isPrivate: false,
            bundleRevision: "rev-1",
            stateRevision: "srev-1"
        )
        let detail = CantripSpaceDetail(
            space: summary,
            bundle: .init(
                html: "<div class=\"card\">Hello</div>",
                css: ".card { color: var(--accent); }</style><script>alert(1)</script>",
                js: "const s = '</script>'; window.cantrip.state.get();",
                revision: "rev-1"
            ),
            state: ["count": .number(3), "note": .string("</script>safe")],
            stateRevision: "srev-1",
            data: ["jobs": .object(["rows": .array([])])],
            actions: [.init(id: "ask-1", kind: "ask", label: "Ask", symbol: nil, style: nil,
                            confirmTitle: "Ask Familiar?", confirmMessage: "Check rain")],
            refreshAfter: 15
        )

        let html = FamiliarSpaceKit.buildHTML(detail: detail)
        XCTAssertTrue(html.contains("<title>Trip &lt;Planner&gt;</title>"))
        XCTAssertTrue(html.contains("--accent: #FF9F0A;"))
        XCTAssertTrue(html.contains("window.cantrip = Object.freeze"))
        XCTAssertTrue(html.contains("\"count\":3"))
        XCTAssertFalse(html.contains("</style><script>alert(1)"))
        XCTAssertFalse(html.contains("'</script>'"))
        XCTAssertTrue(FamiliarSpaceKit.contentSecurityPolicy.contains("connect-src 'none'"))
        XCTAssertTrue(FamiliarSpaceKit.contentSecurityPolicy.contains("default-src 'none'"))
    }

    func testSpaceKitRejectsInvalidAccentHex() {
        XCTAssertEqual(FamiliarSpaceKit.sanitizeHex("#4C9DFF"), "#4C9DFF")
        XCTAssertNil(FamiliarSpaceKit.sanitizeHex("red; background:url(https://evil.test)"))
        XCTAssertNil(FamiliarSpaceKit.sanitizeHex("#123"))
    }

    func testDecodeSpaceDetailAndSuggestionSnapshot() throws {
        let spaceJSON = Data("""
        {
          "space": {
            "id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            "name": "Packing List",
            "subtitle": "Kyoto",
            "icon": "suitcase",
            "accent": "#34C759",
            "pinned": true,
            "private": true,
            "sources": ["records"],
            "actionCount": 1,
            "bundleRevision": "b1",
            "stateRevision": "s1",
            "refreshing": false,
            "problems": []
          },
          "bundle": { "html": "<p>Hi</p>", "css": "", "js": "", "revision": "b1" },
          "state": { "items": ["Passport", "Charger"] },
          "stateRevision": "s1",
          "data": {},
          "actions": [
            { "id": "a1", "kind": "ask", "label": "Check weather", "confirmTitle": "Ask Familiar?", "confirmMessage": "Weather?" }
          ],
          "refreshAfter": 15
        }
        """.utf8)
        let detail = try JSONDecoder().decode(CantripSpaceDetail.self, from: spaceJSON)
        XCTAssertEqual(detail.space.name, "Packing List")
        XCTAssertTrue(detail.space.isPrivate)
        XCTAssertEqual(detail.bundle.revision, "b1")
        XCTAssertEqual(detail.actions.count, 1)

        let suggestionJSON = Data("""
        {
          "id": "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "topicKey": "flight-clash",
          "category": "travel",
          "title": "Flight overlaps meeting",
          "summary": "Your flight lands 15m before Team Sync.",
          "whyNow": "Confirmation email arrived.",
          "urgency": "high",
          "private": true,
          "action": { "kind": "ask", "label": "Draft reschedule", "prompt": "Move sync" }
        }
        """.utf8)
        let suggestion = try JSONDecoder().decode(CantripSuggestion.self, from: suggestionJSON)
        XCTAssertEqual(suggestion.topicKey, "flight-clash")
        XCTAssertTrue(suggestion.isHighUrgency)
        XCTAssertTrue(suggestion.isPrivate)
        XCTAssertEqual(suggestion.action.label, "Draft reschedule")
    }

    @MainActor
    func testFamiliarStoreSpacePromptAndToastLifecycle() {
        let store = FamiliarStore()
        XCTAssertEqual(FamiliarTab.allCases, [.island, .home, .today, .team, .spaces, .connect])
        XCTAssertEqual(store.selectedTab, .island, "The island is Familiar's home screen")

        store.requestNewSpace(description: "a daily water tracker")
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertNil(store.activeSpaceID)
        XCTAssertTrue(store.pendingChatPrompt?.contains("cantrip-space") == true)
        XCTAssertTrue(store.pendingChatPrompt?.contains("daily water tracker") == true)
        XCTAssertTrue(store.pendingChatPrompt?.contains("iPhone Duo") == true)

        store.showToast("Saved")
        XCTAssertEqual(store.toastMessage, "Saved")

        // Opening a Space from Spaces or Team and dismissing by swipe preserves the previous tab
        // and marks dismissedSpaceBySwipe so SwiftUI skips double slide-out animation.
        store.selectedTab = .team
        store.openSpace(id: "trip-space")
        XCTAssertEqual(store.activeSpaceID, "trip-space")
        XCTAssertFalse(store.dismissedSpaceBySwipe)

        store.closeSpace(bySwipe: true)
        XCTAssertNil(store.activeSpaceID)
        XCTAssertTrue(store.dismissedSpaceBySwipe)
        XCTAssertEqual(store.selectedTab, .team, "Closing a Space must return directly to the previous tab")

        store.openSpace(id: "bills-space")
        XCTAssertFalse(store.dismissedSpaceBySwipe, "Re-opening a Space must restore normal slide-in transition")
    }

    @MainActor
    func testFamiliarRootViewSpaceOverlayInstallsAndDetachesLeadingEdgeSwipeRecognizer() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let suite = "FamiliarSwipeBackTest.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var credStore: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { credStore[$0] },
            write: { credStore[$0] = $1 },
            remove: { credStore.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let server = try profiles.add(ServerDraft(
            name: "Home",
            url: "https://home.cantrip.example",
            credential: "tok-home",
            tailscaleOnly: true
        ))
        try profiles.select(server)
        let remote = CantripRemoteModel(servers: profiles)
        let env = HermesEnv(
            servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: credentials),
            defaults: defaults
        )
        let store = FamiliarStore()
        store.selectedTab = .spaces
        store.spaces = [
            CantripSpaceSummary(
                id: "trip",
                name: "City Trip",
                subtitle: "Dec 12–29",
                icon: "airplane",
                accent: "#38BDF8",
                pinned: true,
                bundleRevision: "r1",
                stateRevision: "s1"
            )
        ]
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = UIHostingController(rootView: FamiliarRootView(env: env, remote: remote, store: store))
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(
            (window.gestureRecognizers ?? []).compactMap { $0 as? CantripSpaceEdgePanRecognizer }.count,
            0,
            "No Space swipe-back recognizer should be attached before a Space opens"
        )

        store.openSpace(id: "trip")
        try await Task.sleep(for: .milliseconds(450))
        let installed = (window.gestureRecognizers ?? []).compactMap { $0 as? CantripSpaceEdgePanRecognizer }
        XCTAssertEqual(installed.count, 1, "Familiar Space overlay must attach CantripSpaceEdgePanRecognizer to the window")
        let gr = try XCTUnwrap(installed.first)
        XCTAssertTrue(gr.cancelsTouchesInView, "Familiar Space edge swipe must cancel WebView taps when dragging")

        store.closeSpace(bySwipe: true)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(
            (window.gestureRecognizers ?? []).compactMap { $0 as? CantripSpaceEdgePanRecognizer }.count,
            0,
            "Closing Familiar Space by swipe must detach the recognizer cleanly"
        )
        XCTAssertEqual(store.selectedTab, .spaces, "Swiping back from Space opened over Spaces must stay on Spaces")
    }

    @MainActor
    func testFamiliarSharesDuplexVoiceFallbackAndBargeIn() async {
        let controller = DuplexVoiceController()
        controller.skipAudioEngineForTests = true
        controller.handleControlEvent(.sessionReady(sessionID: "fam-1", model: "minicpm-o-4.5-mlx", sampleRate: 24_000, epoch: 0))
        XCTAssertEqual(controller.mode, .liveDuplex(model: "minicpm-o-4.5-mlx"))

        controller.handleControlEvent(.assistantState(state: "speaking", epoch: 0))
        XCTAssertEqual(controller.assistantState, .speaking)

        controller.triggerBargeIn()
        XCTAssertEqual(controller.bargeInCount, 1)
        XCTAssertEqual(controller.assistantState, .listening)

        controller.handleControlEvent(.sessionError(code: "worker_offline", message: "Studio offline", recoverable: false, fallbackToOnDevice: true))
        XCTAssertTrue(controller.mode.isFallback)
    }

    func testDuoLayoutMetricsAcrossPoses() {
        let regularPhone = ChatDisplayTraits()
        XCTAssertFalse(FamiliarDuoLayoutMetrics.isDuoDevice(traits: regularPhone, hingeStatus: .none, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: regularPhone, hingeStatus: .none, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: regularPhone, hingeStatus: .none, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: regularPhone, horizontalSizeClass: .compact, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: regularPhone, horizontalSizeClass: .compact, isPad: true))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: regularPhone, horizontalSizeClass: .regular, isPad: true))

        // Folded Duo: vertical bar disabled (so hasVerticalBar may read false once disabled),
        // horizontal top bar active, 84 pt right column hidden for full 466 pt width.
        let foldedDuo = ChatDisplayTraits(hasVerticalBar: false, isLandscape: false, isFolded: true, allowsSidebarLayout: true, isHingeOpen: false)
        XCTAssertTrue(FamiliarDuoLayoutMetrics.isDuoDevice(traits: foldedDuo, hingeStatus: .closed, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: foldedDuo, hingeStatus: .closed, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: foldedDuo, hingeStatus: .closed, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: foldedDuo, horizontalSizeClass: .compact, isPad: false))

        // Unfolded Duo landscape: horizontal top bar active, 84 pt right column hidden for full 951 pt width.
        let unfoldedLandscape = ChatDisplayTraits(hasVerticalBar: false, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: unfoldedLandscape, hingeStatus: .open, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: unfoldedLandscape, hingeStatus: .open, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: unfoldedLandscape, horizontalSizeClass: .regular, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: 951))

        // Unfolded Duo upright: horizontal top bar active, hides system top-right status cluster so
        // time + battery + actions sit inline on ONE row clear of the top-right inner camera.
        let unfoldedUpright = ChatDisplayTraits(hasVerticalBar: false, isLandscape: false, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: unfoldedUpright, hingeStatus: .open, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: unfoldedUpright, hingeStatus: .open, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: unfoldedUpright, horizontalSizeClass: .compact, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: 669))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: 605))
        let upright = FamiliarDuoLayoutMetrics.splitWidths(width: 669, fold: nil)
        XCTAssertEqual(upright.left, 401)
        XCTAssertEqual(upright.right, 268)
        let crease = CGRect(x: 465, y: 0, width: 20, height: 620)
        let book = FamiliarDuoLayoutMetrics.splitWidths(width: 951, fold: crease)
        XCTAssertEqual(book.left, crease.minX)
        XCTAssertEqual(951 - book.right, crease.maxX)
        XCTAssertEqual(book.left + book.gap + book.right, 951)

        // Cold-launching a remembered Duo upright before onHingeChange fires keeps horizontal top bar active.
        let coldUpright = FamiliarDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .unknown,
            windowSize: CGSize(width: 669, height: 951),
            isPad: false
        )
        XCTAssertTrue(coldUpright.isUnfoldedDuo)
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesTopHorizontalBar(traits: coldUpright, hingeStatus: .unknown, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.hidesSystemSideColumn(traits: coldUpright, hingeStatus: .unknown, isPad: false))

        // Unified inline top bar geometry:
        // 1. Folded portrait places the single row inline inside safe.top (0 extra vertical chrome)
        //    and clamps maxX left of the top-right camera cutout.
        let foldedCamera = CGRect(x: 400, y: 29, width: 37, height: 37)
        let foldedBar = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 466, height: 678),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 20, trailing: 0),
            occlusions: [foldedCamera],
            isLandscape: false
        )
        XCTAssertEqual(foldedBar.contentTopPadding, 0)
        XCTAssertEqual(foldedBar.headerBackgroundHeight, 82)
        XCTAssertLessThan(foldedBar.barRect.maxX, foldedCamera.minX)
        XCTAssertLessThan(foldedBar.spaceStatusRect.maxX, foldedCamera.minX)
        XCTAssertEqual(foldedBar.spaceStatusTopPadding, 0)

        // 2. Fallback clears the top-right camera across folded portrait, unfolded upright, AND
        //    unfolded landscape even when occlusions aren't reported while status bar is hidden.
        let fallbackFoldedBar = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 466, height: 678),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 20, trailing: 0),
            occlusions: [],
            isLandscape: false
        )
        XCTAssertLessThanOrEqual(
            fallbackFoldedBar.barRect.maxX,
            466 - FamiliarDuoLayoutMetrics.topRightCameraFallbackInset
        )

        let unfoldedUprightBar = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 669, height: 951),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [],
            isLandscape: false
        )
        XCTAssertGreaterThanOrEqual(unfoldedUprightBar.barRect.minY, FamiliarDuoLayoutMetrics.compactTopOffset)
        XCTAssertLessThanOrEqual(
            unfoldedUprightBar.barRect.maxX,
            669 - FamiliarDuoLayoutMetrics.topRightCameraFallbackInset
        )

        // 3. Unfolded landscape (safe.top == 0) reserves one compact inline row with top headroom and clears right camera.
        let landscapeCamera = CGRect(x: 896, y: 12, width: 32, height: 32)
        let landscapeBar = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 951, height: 669),
            safe: EdgeInsets(top: 0, leading: 0, bottom: 34, trailing: 0),
            occlusions: [landscapeCamera],
            isLandscape: true
        )
        XCTAssertGreaterThanOrEqual(landscapeBar.contentTopPadding, FamiliarDuoLayoutMetrics.topBarHeight)
        XCTAssertGreaterThanOrEqual(landscapeBar.barRect.minY, FamiliarDuoLayoutMetrics.compactTopOffset)
        XCTAssertEqual(landscapeBar.barRect.height, FamiliarDuoLayoutMetrics.topBarHeight)
        XCTAssertLessThan(landscapeBar.barRect.maxX, landscapeCamera.minX)

        // 4. Folded landscape with top-left camera occlusion shifts minX right of the camera.
        let leftCamera = CGRect(x: 0, y: 0, width: 82, height: 84)
        let foldedLandscapeBar = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: CGSize(width: 678, height: 466),
            safe: EdgeInsets(top: 82, leading: 0, bottom: 34, trailing: 0),
            occlusions: [leftCamera],
            isLandscape: true
        )
        XCTAssertGreaterThan(foldedLandscapeBar.barRect.minX, leftCamera.maxX)
        XCTAssertEqual(foldedLandscapeBar.barRect.maxX, 678)
    }

    func testSpaceViewportResolutionAcrossDuoPostures() {
        let foldedTraits = ChatDisplayTraits(hasVerticalBar: true, isLandscape: false, isFolded: true, allowsSidebarLayout: true, isHingeOpen: false)
        let folded = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 382, height: 678),
            traits: foldedTraits,
            hinge: .closed
        )
        XCTAssertEqual(folded.device, "duo")
        XCTAssertEqual(folded.posture, .folded)
        XCTAssertEqual(folded.layoutMode, "single")
        XCTAssertEqual(folded.orientation, "portrait")

        let unfoldedTraits = ChatDisplayTraits(hasVerticalBar: true, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        let unfolded = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 867, height: 669),
            traits: unfoldedTraits,
            hinge: .open
        )
        XCTAssertEqual(unfolded.posture, .unfolded)
        XCTAssertEqual(unfolded.layoutMode, "wide")

        let book = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 867, height: 669),
            traits: unfoldedTraits,
            hinge: .partial,
            foldRect: CGRect(x: 420, y: 0, width: 28, height: 669)
        )
        XCTAssertEqual(book.posture, .book)
        XCTAssertEqual(book.layoutMode, "split-horizontal")
        XCTAssertEqual(book.foldAxis, "vertical")
        XCTAssertEqual(book.paneASize, 420)
        XCTAssertEqual(book.paneBSize, 419)

        let uprightTraits = ChatDisplayTraits(hasVerticalBar: false, isLandscape: false, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        let tabletop = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 605, height: 951),
            traits: uprightTraits,
            hinge: .partial,
            foldRect: CGRect(x: 0, y: 460, width: 605, height: 28)
        )
        XCTAssertEqual(tabletop.posture, .tabletop)
        XCTAssertEqual(tabletop.layoutMode, "split-vertical")
        XCTAssertEqual(tabletop.foldAxis, "horizontal")
        XCTAssertEqual(tabletop.paneASize, 460)
        XCTAssertEqual(tabletop.paneBSize, 463)
    }

    @MainActor
    func testSpaceWebViewAutoScalesOverflowOnFoldedDuoAndRestoresWhenUnfolded() async throws {
        let summary = CantripSpaceSummary(
            id: "22222222-2222-4222-8222-222222222222",
            name: "Wide Board",
            accent: "#4C9DFF",
            bundleRevision: "r1",
            stateRevision: "s1"
        )
        let detail = CantripSpaceDetail(
            space: summary,
            bundle: .init(
                html: """
                <div id="wide-box" style="width:640px;height:80px;">Wide fixed widget</div>
                <table id="wide-table" style="white-space:nowrap;"><tr><td>2026-12-05</td><td>SFO-NRT</td><td>Confirmed</td><td>$1,240.00</td><td>Gate-G14</td><td>Seat-12A</td></tr></table>
                """,
                css: "",
                js: "",
                revision: "r1"
            ),
            state: [:],
            stateRevision: "s1",
            data: [:],
            actions: [],
            refreshAfter: 15
        )
        let foldedViewport = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 382, height: 600),
            traits: ChatDisplayTraits(hasVerticalBar: true, isLandscape: false, isFolded: true, allowsSidebarLayout: true, isHingeOpen: false),
            hinge: .closed
        )
        let html = FamiliarSpaceKit.buildHTML(detail: detail, viewport: foldedViewport)
        XCTAssertTrue(html.contains("-webkit-text-size-adjust: 100%"))
        XCTAssertTrue(html.contains(".duo-split"))
        XCTAssertTrue(html.contains("data-posture=\"folded\""))

        let handler = FamiliarSpaceSchemeHandler(token: "testduo", html: html)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: FamiliarSpaceKit.scheme)

        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 382, height: 600), configuration: config)
        let loaded = expectation(description: "Space loaded")
        final class NavDelegate: NSObject, WKNavigationDelegate {
            let onFinish: () -> Void
            init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onFinish() }
        }
        let nav = NavDelegate { loaded.fulfill() }
        webView.navigationDelegate = nav
        webView.load(URLRequest(url: handler.entryURL))
        await fulfillment(of: [loaded], timeout: 10)

        // Trigger auto-fit synchronously and verify folded Duo fits with zero overflow.
        let foldedMetrics = try await webView.evaluateJavaScript("""
        (function() {
          window.__cantripAutoFit();
          const t = document.getElementById("wide-table");
          return {
            posture: cantrip.viewport.get().posture,
            layout: document.documentElement.dataset.layout,
            zoom: document.body.style.zoom || "",
            wrapped: !!(t && t.parentElement && t.parentElement.classList.contains("table-wrap")),
            scrollWidth: Math.round(document.documentElement.scrollWidth),
            innerWidth: Math.round(window.innerWidth)
          };
        })()
        """) as? [String: Any]
        XCTAssertEqual(foldedMetrics?["posture"] as? String, "folded")
        XCTAssertEqual(foldedMetrics?["layout"] as? String, "single")
        XCTAssertEqual(foldedMetrics?["wrapped"] as? Bool, true)
        XCTAssertFalse((foldedMetrics?["zoom"] as? String ?? "").isEmpty, "Fixed 640px widget should auto-scale down on 382px folded Duo")
        if let sw = foldedMetrics?["scrollWidth"] as? Int, let iw = foldedMetrics?["innerWidth"] as? Int {
            XCTAssertLessThanOrEqual(sw, iw + 2, "Auto-scaled folded Space must not horizontally overflow")
        } else {
            XCTFail("Expected scrollWidth and innerWidth metrics")
        }

        // Resize to unfolded Duo landscape (867x669) and verify zoom resets cleanly to native 100%.
        webView.frame = CGRect(x: 0, y: 0, width: 867, height: 669)
        let unfoldedViewport = FamiliarSpaceViewport.resolve(
            size: CGSize(width: 867, height: 669),
            traits: ChatDisplayTraits(hasVerticalBar: true, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true),
            hinge: .open
        )
        let vpJSON = FamiliarSpaceKit.encodeJSONObject(unfoldedViewport.jsonDictionary)
        let unfoldedMetrics = try await webView.evaluateJavaScript("""
        (function() {
          window.__cantripReceiveViewport(\(vpJSON));
          window.__cantripAutoFit();
          return {
            posture: cantrip.viewport.get().posture,
            layout: document.documentElement.dataset.layout,
            zoom: document.body.style.zoom || ""
          };
        })()
        """) as? [String: Any]
        XCTAssertEqual(unfoldedMetrics?["posture"] as? String, "unfolded")
        XCTAssertEqual(unfoldedMetrics?["layout"] as? String, "wide")
        XCTAssertEqual(unfoldedMetrics?["zoom"] as? String, "", "Unfolded Duo should restore native 100% scale")

        // Verify a wide scrollable table inside a .duo-split card does not shrink body zoom on unfolded Duo.
        let cardTableZoom = try await webView.evaluateJavaScript("""
        (function() {
          document.body.innerHTML = '<div class="duo-split sidebar"><div class="card">Left</div><div class="card"><table style="white-space:nowrap;"><tr><td>07:30</td><td>Fushimi Inari</td><td>JR Nara Line</td><td>Confirmed #482910</td><td>$140.00</td><td>Extra Column Data</td></tr></table></div></div>';
          window.__cantripAutoFit();
          return document.body.style.zoom || "";
        })()
        """) as? String
        XCTAssertEqual(cardTableZoom, "", "Wrapped scrollable table should stay locally scrollable without shrinking page zoom")
    }

    func testFamiliarSessionIdentityIsSeparateFromCantripHome() throws {
        XCTAssertNotEqual(CantripFamiliarIdentity.id, CantripHomeIdentity.id)
        let data = Data("""
        {
          "id": "\(CantripFamiliarIdentity.sessionID)",
          "title": "Familiar",
          "workdir": "/tmp",
          "isStreaming": false,
          "canResume": false,
          "councilMode": false,
          "queuedCount": 0,
          "isCantripHome": false,
          "isFamiliar": true
        }
        """.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.id, CantripFamiliarIdentity.sessionID)
        XCTAssertEqual(decoded.isFamiliar, true)
        XCTAssertEqual(decoded.isCantripHome, false)
    }

    @MainActor
    func testTapToDismissKeyboardFilterAndResignFirstResponder() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let rootVC = UIViewController()
        let rootView = UIView(frame: window.bounds)
        rootVC.view = rootView
        window.rootViewController = rootVC
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let textField = UITextField(frame: CGRect(x: 16, y: 760, width: 280, height: 44))
        let textView = UITextView(frame: CGRect(x: 16, y: 200, width: 300, height: 120))
        let control = UIButton(frame: CGRect(x: 310, y: 760, width: 44, height: 44))
        let webView = WKWebView(frame: CGRect(x: 0, y: 340, width: 390, height: 200))
        let keepZone = UIView(frame: CGRect(x: 0, y: 748, width: 390, height: 68))
        let transcriptBackdrop = UIView(frame: CGRect(x: 0, y: 60, width: 390, height: 120))

        rootView.addSubview(transcriptBackdrop)
        rootView.addSubview(textView)
        rootView.addSubview(webView)
        rootView.addSubview(keepZone)
        rootView.addSubview(textField)
        rootView.addSubview(control)
        FamiliarKeyboardKeepZones.register(keepZone)
        defer { FamiliarKeyboardKeepZones.unregister(keepZone) }

        // Tapping outside inputs/controls/keep-zones dismisses the keyboard.
        XCTAssertTrue(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: transcriptBackdrop,
                pointInWindow: CGPoint(x: 100, y: 100),
                window: window
            )
        )
        // Tapping inputs, controls, WKWebView, or a registered composer keep-zone keeps keyboard focus.
        XCTAssertFalse(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: textField,
                pointInWindow: CGPoint(x: 100, y: 780),
                window: window
            )
        )
        XCTAssertFalse(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: textView,
                pointInWindow: CGPoint(x: 100, y: 250),
                window: window
            )
        )
        XCTAssertFalse(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: control,
                pointInWindow: CGPoint(x: 330, y: 780),
                window: window
            )
        )
        XCTAssertFalse(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: webView,
                pointInWindow: CGPoint(x: 100, y: 400),
                window: window
            )
        )
        XCTAssertFalse(
            FamiliarKeyboardTapFilter.shouldDismiss(
                touchView: rootView,
                pointInWindow: CGPoint(x: 350, y: 780),
                window: window
            )
        )

        // Active text input is detected and cleanly resigned by FamiliarKeyboard.dismiss().
        XCTAssertTrue(textField.becomeFirstResponder())
        XCTAssertTrue(FamiliarKeyboard.hasActiveTextInput(in: window))
        FamiliarKeyboard.dismiss(in: window)
        XCTAssertFalse(textField.isFirstResponder)
        XCTAssertFalse(FamiliarKeyboard.hasActiveTextInput(in: window))
    }

    @MainActor
    func testSelectFamiliarFallsBackToHomeOnHTTP404FromOlderHost() async throws {
        final class MockProto: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let (code, data) = Self.handler?(request) ?? (200, Data("{}".utf8))
                let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockProto.self]
        let session = URLSession(configuration: cfg)
        let model = CantripRemoteModel(urlSession: session)
        let homeID = CantripHomeIdentity.sessionID
        MockProto.handler = { req in
            let path = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            switch path {
            case "/api/v1/home/familiar":
                return (404, Data(#"{"error":"not found"}"#.utf8))
            case "/api/v1/home":
                return (200, Data("""
                {"session":{"id":"\(homeID)","title":"Cantrip Home","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"status":null,"messages":[],"supportsImageAttachments":true,"queued":[],"supportsAutoDelivery":true,"isLocked":true,"isCantripHome":true,"supportsModelSettings":true,"supportsPagedHistory":true}}
                """.utf8))
            case "/api/v1/home/tasks":
                return (200, Data(#"{"revision":"t1","enabled":true,"tasks":[],"supportsViews":false}"#.utf8))
            case "/api/v1/home/artifacts":
                return (200, Data(#"{"revision":"a1","artifacts":[],"supportsDownloads":true}"#.utf8))
            case "/api/v1/home/spaces":
                return (200, Data(#"{"revision":"s1","spaces":[],"supportsSpaceActions":true}"#.utf8))
            default:
                return (200, Data(#"{"sessions":[]}"#.utf8))
            }
        }
        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            session.invalidateAndCancel()
            MockProto.handler = nil
        }

        let ok = await model.configure(url: "https://older-mac.example", pairingToken: "tok", tailscaleOnly: true)
        XCTAssertTrue(ok)
        await model.selectFamiliar()

        XCTAssertFalse(model.isFamiliarSelected)
        XCTAssertTrue(model.isHomeSelected)
        XCTAssertEqual(model.selectedSessionID, homeID)
        XCTAssertEqual(model.selectedSession?.isCantripHome, true)
    }

    func testFamiliarChatPresentationLivePreviewAndQueueGating() throws {
        let userMessage = CantripRemoteMessage(
            id: "u1", role: "user", text: "Check flights", thinking: "", author: nil,
            activities: [], apps: nil, subagents: nil
        )
        let olderBrowserReply = CantripRemoteMessage(
            id: "a1", role: "assistant", text: "Checked earlier", thinking: "", author: nil,
            activities: [CantripRemoteActivity(id: "act1", title: "Open site", toolName: "agent_chrome-navigate", state: "succeeded", browser: true)],
            apps: nil, subagents: nil
        )
        let liveReply = CantripRemoteMessage(
            id: "a2", role: "assistant", text: "", thinking: "", author: nil,
            activities: [], apps: nil, subagents: nil
        )
        let trailingChildCard = try JSONDecoder().decode(CantripRemoteMessage.self, from: Data(#"""
        {"id":"c1","role":"assistant","text":"Child tab merged.","thinking":"","activities":[],
         "childResult":{"id":"child-1","title":"Fix","prompt":"Fix","state":"merged","statusLine":"Merged","summary":"Done"}}
        """#.utf8))
        let messages = [userMessage, olderBrowserReply, liveReply, trailingChildCard]

        // Only the newest streaming assistant reply shows live browser previews; trailing child cards never steal live state.
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(userMessage, in: messages, isStreaming: true))
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(olderBrowserReply, in: messages, isStreaming: true))
        XCTAssertTrue(FamiliarChatPresentation.isLiveMessage(liveReply, in: messages, isStreaming: true))
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(trailingChildCard, in: messages, isStreaming: true))
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(liveReply, in: messages, isStreaming: false))

        XCTAssertFalse(FamiliarChatPresentation.showsBrowserPreview(for: olderBrowserReply, isLive: false))
        XCTAssertTrue(FamiliarChatPresentation.showsBrowserPreview(for: olderBrowserReply, isLive: true))
        XCTAssertFalse(FamiliarChatPresentation.showsBrowserPreview(for: liveReply, isLive: true))
        XCTAssertTrue(FamiliarChatPresentation.showsThinkingIndicator(for: liveReply, isLive: true))
        XCTAssertFalse(FamiliarChatPresentation.showsThinkingIndicator(for: olderBrowserReply, isLive: true))

        // Composer remains sendable while streaming so messages can be queued.
        XCTAssertTrue(FamiliarChatPresentation.composerCanSend(
            draft: "Also check hotels", isSending: false, isMutating: false, isConfigured: true, acceptsText: true
        ))
        XCTAssertFalse(FamiliarChatPresentation.composerCanSend(
            draft: "   ", isSending: false, isMutating: false, isConfigured: true, acceptsText: true
        ))
        XCTAssertEqual(
            FamiliarChatPresentation.sendButtonAccessibilityLabel(
                isStreaming: true, deliveryMode: .auto, hasInputRequest: false
            ),
            "Queue message"
        )
        XCTAssertEqual(
            FamiliarChatPresentation.sendButtonAccessibilityLabel(
                isStreaming: true, deliveryMode: .auto, hasInputRequest: true
            ),
            "Send reply"
        )
        XCTAssertEqual(
            FamiliarChatPresentation.sendButtonAccessibilityLabel(
                isStreaming: true, deliveryMode: .interrupt, hasInputRequest: false
            ),
            "Send message"
        )
    }

    func testFamiliarHeaderStatusSubtitleReflectsQueueAndPauseStates() throws {
        func makeSession(streaming: Bool, queuedCount: Int, paused: Bool) throws -> CantripRemoteSession {
            try JSONDecoder().decode(CantripRemoteSession.self, from: Data("""
            {
              "id": "\(CantripFamiliarIdentity.sessionID)",
              "title": "Familiar",
              "workdir": "/tmp",
              "isStreaming": \(streaming),
              "canResume": false,
              "councilMode": false,
              "queuedCount": \(queuedCount),
              "queuePaused": \(paused),
              "isFamiliar": true
            }
            """.utf8))
        }

        XCTAssertEqual(
            FamiliarChatPresentation.headerStatusSubtitle(
                session: try makeSession(streaming: true, queuedCount: 2, paused: false),
                isConnected: true, serverName: "Mac mini"
            ),
            "Working · 2 queued"
        )
        XCTAssertEqual(
            FamiliarChatPresentation.headerStatusSubtitle(
                session: try makeSession(streaming: false, queuedCount: 2, paused: true),
                isConnected: true, serverName: "Mac mini"
            ),
            "Queue paused · 2 waiting"
        )
        XCTAssertEqual(
            FamiliarChatPresentation.headerStatusSubtitle(
                session: try makeSession(streaming: true, queuedCount: 0, paused: false),
                isConnected: true, serverName: "Mac mini"
            ),
            "Thinking…"
        )
        XCTAssertEqual(
            FamiliarChatPresentation.headerStatusSubtitle(
                session: try makeSession(streaming: false, queuedCount: 0, paused: false),
                isConnected: true, serverName: "Mac mini"
            ),
            "Connected to Mac mini"
        )
        XCTAssertFalse(FamiliarChatPresentation.showsDeliveryPicker(
            session: try makeSession(streaming: false, queuedCount: 0, paused: false),
            deliveryMode: .auto
        ))
        XCTAssertTrue(FamiliarChatPresentation.showsDeliveryPicker(
            session: try makeSession(streaming: true, queuedCount: 0, paused: false),
            deliveryMode: .auto
        ))
        XCTAssertTrue(FamiliarChatPresentation.showsDeliveryPicker(
            session: try makeSession(streaming: false, queuedCount: 1, paused: true),
            deliveryMode: .auto
        ))
        XCTAssertTrue(FamiliarChatPresentation.showsDeliveryPicker(
            session: try makeSession(streaming: false, queuedCount: 0, paused: false),
            deliveryMode: .queue
        ))
    }

    @MainActor
    func testFamiliarViewsLayoutWithLivePreviewsAndQueuedMessagesAcrossPoses() throws {
        let store = FamiliarStore()
        let model = CantripRemoteModel()
        let foldedTraits = ChatDisplayTraits(
            hasVerticalBar: true, isLandscape: false, isFolded: true, allowsSidebarLayout: true, isHingeOpen: false
        )
        let unfoldedTraits = ChatDisplayTraits(
            hasVerticalBar: true, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true
        )

        let sizes: [(CGSize, ChatDisplayTraits)] = [
            (CGSize(width: 393, height: 852), ChatDisplayTraits()),
            (CGSize(width: 382, height: 678), foldedTraits),
            (CGSize(width: 867, height: 669), unfoldedTraits),
        ]
        for (size, traits) in sizes {
            let chat = UIHostingController(
                rootView: FamiliarChatView(store: store, remote: model)
                    .environment(\.chatDisplayTraits, traits)
            )
            let chatFit = chat.sizeThatFits(in: size)
            XCTAssertGreaterThan(chatFit.height, 0)

            let spaces = UIHostingController(
                rootView: FamiliarSpacesView(store: store, remote: model)
                    .environment(\.chatDisplayTraits, traits)
            )
            let spacesFit = spaces.sizeThatFits(in: size)
            XCTAssertGreaterThan(spacesFit.height, 0)

            let today = UIHostingController(
                rootView: FamiliarTodayView(store: store, remote: model)
                    .environment(\.chatDisplayTraits, traits)
            )
            let todayFit = today.sizeThatFits(in: size)
            XCTAssertGreaterThan(todayFit.height, 0)
        }
    }

    @MainActor
    func testFamiliarQueuedMessagesAndLiveViewThumbnailsEndToEnd() async throws {
        final class FamiliarLiveMockProto: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    let (code, data) = try (Self.handler?(request) ?? (200, Data("{}".utf8)))
                    let resp = HTTPURLResponse(
                        url: request.url!, statusCode: code, httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let familiarID = CantripFamiliarIdentity.sessionID
        let queuedOneID = "11111111-1111-4111-8111-111111111111"
        let queuedTwoID = "22222222-2222-4222-8222-222222222222"
        let viewID = "33333333-3333-4333-8333-333333333333"

        final class ServerState: @unchecked Sendable {
            var isStreaming = true
            var queuePaused = false
            var queued: [[String: Any]] = [
                ["id": "11111111-1111-4111-8111-111111111111", "text": "Also check weather in Tokyo"]
            ]
            var fetchedViewThumbnails: [String] = []
            var recordedPaths: [String] = []

            func sessionObject(id: String) -> [String: Any] {
                [
                    "id": id,
                    "title": "Familiar",
                    "workdir": "/tmp",
                    "isStreaming": isStreaming,
                    "canResume": false,
                    "councilMode": false,
                    "queuedCount": queued.count,
                    "queuePaused": queuePaused,
                    "queued": queued,
                    "supportsAutoDelivery": true,
                    "supportsQueueRemoval": true,
                    "supportsQueueSendNow": true,
                    "supportsQueuePause": true,
                    "supportsPagedHistory": true,
                    "isFamiliar": true,
                    "isCantripHome": false,
                    "messages": [
                        [
                            "id": "m1",
                            "role": "assistant",
                            "text": "Checking airline fares now.",
                            "thinking": "",
                            "activities": [
                                ["id": "b1", "title": "Open airline site", "toolName": "agent_chrome-navigate", "state": "running", "browser": true]
                            ]
                        ] as [String: Any]
                    ]
                ]
            }
        }

        let state = ServerState()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FamiliarLiveMockProto.self]
        let urlSession = URLSession(configuration: cfg)
        let model = CantripRemoteModel(urlSession: urlSession)

        FamiliarLiveMockProto.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            state.recordedPaths.append("\(method) \(path)")

            if path == "/api/v1/sessions" {
                return (200, Data(#"{"sessions":[]}"#.utf8))
            }
            if path == "/api/v1/home/familiar" || (method == "GET" && path == "/api/v1/sessions/\(familiarID)") {
                return (200, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if method == "POST" && path == "/api/v1/sessions/\(familiarID)/messages" {
                state.queued.append(["id": queuedTwoID, "text": "Check train times too"])
                return (202, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if method == "POST" && path == "/api/v1/sessions/\(familiarID)/queue/\(queuedOneID)/send" {
                state.queued.removeAll { ($0["id"] as? String) == queuedOneID }
                return (200, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if method == "DELETE" && path == "/api/v1/sessions/\(familiarID)/queue/\(queuedTwoID)" {
                state.queued.removeAll { ($0["id"] as? String) == queuedTwoID }
                return (200, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if method == "POST" && path == "/api/v1/sessions/\(familiarID)/cancel" {
                state.isStreaming = false
                state.queuePaused = !state.queued.isEmpty
                return (200, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if method == "POST" && path == "/api/v1/sessions/\(familiarID)/resumeQueue" {
                state.queuePaused = false
                state.isStreaming = true
                return (200, try JSONSerialization.data(withJSONObject: ["session": state.sessionObject(id: familiarID)]))
            }
            if path == "/api/v1/home/views" {
                return (200, Data("""
                {
                  "revision": "v1",
                  "supportsActions": true,
                  "views": [
                    {
                      "id": "\(viewID)",
                      "name": "Bills Overview",
                      "subtitle": "Monthly",
                      "icon": "creditcard",
                      "pinned": true,
                      "private": false,
                      "sources": ["records"],
                      "refreshing": false,
                      "problems": []
                    }
                  ]
                }
                """.utf8))
            }
            if path == "/api/v1/home/views/\(viewID)" {
                state.fetchedViewThumbnails.append(viewID)
                return (200, Data("""
                {
                  "view": {
                    "id": "\(viewID)",
                    "name": "Bills Overview",
                    "subtitle": "Monthly",
                    "icon": "creditcard",
                    "pinned": true,
                    "private": false,
                    "sources": ["records"],
                    "refreshing": false,
                    "problems": []
                  },
                  "card": {
                    "id": "card-bills",
                    "blocks": [
                      { "type": "stat", "value": "$420", "label": "Due this week" }
                    ]
                  },
                  "refreshAfter": 30
                }
                """.utf8))
            }
            return (200, Data("{}".utf8))
        }

        addTeardownBlock { @MainActor in
            model.setAppActive(false)
            model.clearConfiguration()
            urlSession.invalidateAndCancel()
            FamiliarLiveMockProto.handler = nil
        }

        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "tok", tailscaleOnly: true)
        XCTAssertTrue(configured)
        await model.selectFamiliar()

        XCTAssertTrue(model.isFamiliarSelected)
        XCTAssertEqual(model.selectedSession?.queuedCount, 1)
        XCTAssertTrue(model.selectedSession?.transcript.first?.activities.first?.browser == true)

        // Queue a second message while Familiar is actively streaming.
        let queued = await model.send("Check train times too", mode: .auto, sessionID: familiarID)
        XCTAssertTrue(queued)
        XCTAssertEqual(model.selectedSession?.queuedCount, 2)

        // Stop pauses the queue, and Resume starts it again.
        let stopped = await model.stop(sessionID: familiarID)
        XCTAssertTrue(stopped)
        XCTAssertEqual(model.selectedSession?.queuePaused, true)
        XCTAssertEqual(model.selectedSession?.queuedCount, 2)

        let resumed = await model.resumeQueue(sessionID: familiarID)
        XCTAssertTrue(resumed)
        XCTAssertEqual(model.selectedSession?.queuePaused, false)

        // Send now and Remove operate directly on Familiar's queued messages.
        let sentNow = await model.sendQueuedPromptNow(queuedOneID, sessionID: familiarID)
        XCTAssertTrue(sentNow)
        XCTAssertEqual(model.selectedSession?.queuedCount, 1)

        let removed = await model.removeQueuedPrompt(queuedTwoID, sessionID: familiarID)
        XCTAssertTrue(removed)
        XCTAssertEqual(model.selectedSession?.queuedCount, 0)

        // Live View thumbnail previews load while Familiar is selected (previously gated on isHomeSelected).
        await model.refreshHomeViews()
        XCTAssertTrue(model.homeViewsSupported)
        XCTAssertEqual(model.homeViews.map(\.id), [viewID])

        await model.refreshHomeViewThumbnails()
        XCTAssertEqual(state.fetchedViewThumbnails, [viewID])
        XCTAssertEqual(model.homeViewThumbnails[viewID]?.card.blocks.first?.value, "$420")
    }

    func testHyperlinksAreClickableAcrossChatPromptsTodayAndSpaces() throws {
        // Assistant markdown + bare URLs (while keeping inline code literal).
        let style = CantripRichText.Style(size: 16)
        let reply = CantripRichText.attributed(
            "Open [Flight status](https://airline.example/flight) or https://maps.example/gate-b12 (skip `https://literal.example`).",
            style: style
        )
        let replyNS = reply.string as NSString
        XCTAssertEqual(
            reply.attribute(.link, at: replyNS.range(of: "Flight status").location, effectiveRange: nil) as? URL,
            URL(string: "https://airline.example/flight")
        )
        XCTAssertEqual(
            reply.attribute(.link, at: replyNS.range(of: "https://maps.example/gate-b12").location, effectiveRange: nil) as? URL,
            URL(string: "https://maps.example/gate-b12")
        )
        XCTAssertNil(reply.attribute(.link, at: replyNS.range(of: "https://literal.example").location, effectiveRange: nil))

        // User / queued prompts auto-link bare URLs.
        let prompt = CantripTabMentions.attributed("Track https://orders.example/1234 please", style: .onAccent)
        let promptLinks = prompt.runs.compactMap(\.link)
        XCTAssertEqual(promptLinks, [URL(string: "https://orders.example/1234")!])

        // Today suggestion copy turns both Markdown links and bare URLs into links.
        let suggestionText = FamiliarLinkedText.attributed(
            "Join [Culture Interview](https://meet.google.com/abc-defg-hij) or check https://calendar.example/event."
        )
        let suggestionLinks = suggestionText.runs.compactMap(\.link)
        XCTAssertEqual(suggestionLinks, [
            URL(string: "https://meet.google.com/abc-defg-hij")!,
            URL(string: "https://calendar.example/event")!,
        ])

        // Space external link allowlist permits http(s), mailto, and tel, while blocking unsafe schemes & credentials.
        XCTAssertEqual(
            FamiliarSpaceKit.externalLinkURL(URL(string: "https://example.com/bill")),
            URL(string: "https://example.com/bill")
        )
        XCTAssertEqual(
            FamiliarSpaceKit.externalLinkURL(URL(string: "mailto:support@example.com")),
            URL(string: "mailto:support@example.com")
        )
        XCTAssertEqual(
            FamiliarSpaceKit.externalLinkURL(URL(string: "tel:+14155551234")),
            URL(string: "tel:+14155551234")
        )
        XCTAssertNil(FamiliarSpaceKit.externalLinkURL(URL(string: "javascript:alert(1)")))
        XCTAssertNil(FamiliarSpaceKit.externalLinkURL(URL(string: "file:///etc/passwd")))
        XCTAssertNil(FamiliarSpaceKit.externalLinkURL(URL(string: "https://user:pass@example.com")))
        XCTAssertNil(FamiliarSpaceKit.externalLinkURL(URL(string: "cantrip-space://abc/index.html")))

        // Space base CSS gives hyperlinks accessible accent + underline styling on dark surfaces.
        let css = FamiliarSpaceKit.kitCSS(accentHex: "#4C9DFF")
        XCTAssertTrue(css.contains("a { color: var(--accent); text-decoration: underline;"))
    }

    @MainActor
    func testFamiliarNotificationRegistrationTopicEnvironmentAndDeepLink() async throws {
        final class FamiliarPushMockProto: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    let (code, data) = try (Self.handler?(request) ?? (200, Data("{}".utf8)))
                    let resp = HTTPURLResponse(
                        url: request.url!, statusCode: code, httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        // Verify Familiar's bundle resolves to Familiar's APNs topic and valid push environment.
        XCTAssertEqual(CantripNotifications.defaultPushTopic, CantripNotifications.familiarTopic)
        XCTAssertEqual(CantripPushEnvironmentResolver.resolve(), "development")

        // Verify embedded.mobileprovision parser overrides Info.plist for both dev and prod profiles.
        let prodProfile = Data("""
        BIN<plist version="1.0"><dict><key>Entitlements</key><dict><key>aps-environment</key><string>production</string></dict></dict></plist>END
        """.utf8)
        XCTAssertEqual(CantripPushEnvironmentResolver.environment(fromMobileProvisionData: prodProfile), "production")

        let suite = "FamiliarPushTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var credentials: [String: String] = [:]
        let credStore = ServerCredentialStore(
            read: { credentials[$0] },
            write: { credentials[$0] = $1 },
            remove: { credentials[$0] = nil }
        )
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credStore)
        let mac = try servers.add(ServerDraft(name: "Studio Mac", url: "https://familiar-mac.example",
                                              credential: "familiar-token", tailscaleOnly: true))
        try servers.select(mac)

        let alerts = CantripNotifications(
            defaults: defaults,
            pushTopic: CantripNotifications.familiarTopic,
            pushEnvironment: { "development" },
            authorize: { true },
            requestRegistration: {}
        )
        alerts.registered(Data(repeating: 0xcd, count: 32))

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FamiliarPushMockProto.self]
        let urlSession = URLSession(configuration: cfg)
        let model = CantripRemoteModel(urlSession: urlSession, servers: servers, completionAlerts: alerts)
        let store = FamiliarStore()
        store.attach(to: model)
        store.stopPolling()

        addTeardownBlock { @MainActor in
            store.stopPolling()
            model.setAppActive(false)
            urlSession.invalidateAndCancel()
            FamiliarPushMockProto.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        func readBody(_ request: URLRequest) -> [String: Any] {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    guard n > 0 else { break }
                    data.append(contentsOf: buf.prefix(n))
                }
            }
            guard !data.isEmpty else { return [:] }
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }

        // 1. Old Mac without supportsTopics must fail clearly instead of registering under wrong topic.
        FamiliarPushMockProto.handler = { req in
            XCTAssertEqual(req.url?.path, "/api/v1/notifications")
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            XCTAssertTrue(items.contains(where: { $0.name == "topic" && $0.value == CantripNotifications.familiarTopic }))
            return (200, Data(#"{"configured":true,"message":"Ready","lastDeliveryError":null}"#.utf8))
        }
        do {
            try await model.setCompletionNotifications(enabled: true)
            XCTFail("Expected old Mac host without supportsTopics to be rejected for Familiar")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Update and reopen Cantrip"))
        }
        XCTAssertFalse(alerts.isEnabled(serverID: mac.id))

        // 2. Updated Mac accepts Familiar registration with bundle ID topic + development environment.
        var recorded: [(String, String, [String: Any])] = []
        let requestID = UUID().uuidString
        FamiliarPushMockProto.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = req.url?.path ?? ""
            let body = (method == "POST" || method == "DELETE") ? readBody(req) : [:]
            recorded.append((method, path, body))
            if path == "/api/v1/notifications" {
                return (200, Data(#"{"configured":true,"message":"Ready","lastDeliveryError":null,"supportsInputAlerts":true,"supportsTopics":true,"badge":0}"#.utf8))
            }
            if path == "/api/v1/notifications/opened" || path == "/api/v1/sessions/\(CantripFamiliarIdentity.sessionID)/seen" {
                return (200, Data(#"{"badge":0}"#.utf8))
            }
            if path == "/api/v1/home/familiar" || path == "/api/v1/sessions/\(CantripFamiliarIdentity.sessionID)" {
                return (200, Data("""
                {"session":{"id":"\(CantripFamiliarIdentity.sessionID)","title":"Familiar","workdir":"/tmp",
                  "isStreaming":true,"canResume":false,"councilMode":false,"queuedCount":0,
                  "isFamiliar":true,"isCantripHome":false,"messages":[],
                  "pendingInputCount":1,"pendingInputs":[{"id":"\(requestID)","kind":"approval","source":"bitwarden",
                  "title":"Approve Bitwarden lookup?","detail":"bitwarden-get","choices":[],"allowsFreeform":false,
                  "expiresAt":9999999999}]}}
                """.utf8))
            }
            if path == "/api/v1/home/suggestions" {
                return (200, Data(#"{"revision":"s1","snoozedCount":0,"scoutRunning":false,"supportsSuggestions":true,"suggestions":[],"config":{"enabled":true,"intervalMinutes":60,"quietHoursStart":22,"quietHoursEnd":8,"dailyPushLimit":3,"focusGoals":[]},"suppressedTopics":[]}"#.utf8))
            }
            if path == "/api/v1/home/spaces" {
                return (200, Data(#"{"revision":"sp1","spaces":[]}"#.utf8))
            }
            if path == "/api/v1/home/views" {
                return (200, Data(#"{"revision":"v1","views":[]}"#.utf8))
            }
            return (200, Data(#"{"sessions":[]}"#.utf8))
        }

        try await model.setCompletionNotifications(enabled: true)
        XCTAssertTrue(alerts.isEnabled(serverID: mac.id))
        let postReg = try XCTUnwrap(recorded.first { $0.0 == "POST" && $0.1 == "/api/v1/notifications" })
        XCTAssertEqual(postReg.2["topic"] as? String, CantripNotifications.familiarTopic)
        XCTAssertEqual(postReg.2["environment"] as? String, "development")
        XCTAssertEqual(postReg.2["inputNeeded"] as? Bool, true)
        XCTAssertEqual(postReg.2["deviceToken"] as? String, String(repeating: "cd", count: 32))

        // 3. Topic isolation on incoming pushes: Familiar accepts its own topic and rejects Cantrip Agent.
        let fp = CantripLANProtocol.tokenFingerprint("familiar-token")
        let cantripTarget = try XCTUnwrap(CantripNotificationTarget(userInfo: [
            "cantrip": ["eventID": UUID().uuidString, "sessionID": UUID().uuidString,
                        "serverID": mac.id.uuidString, "fingerprint": fp,
                        "kind": "completion", "topic": CantripNotifications.cantripAgentTopic]
        ]))
        XCTAssertFalse(alerts.accepts(cantripTarget))

        let approvalTarget = try XCTUnwrap(CantripNotificationTarget(userInfo: [
            "cantrip": ["eventID": requestID, "sessionID": CantripFamiliarIdentity.sessionID,
                        "serverID": mac.id.uuidString, "fingerprint": fp,
                        "kind": "input", "topic": CantripNotifications.familiarTopic]
        ]))
        XCTAssertTrue(alerts.accepts(approvalTarget))

        // 4. Tapping an approval push switches to Home, dismisses overlays, loads pending approval, and marks seen.
        model.setAppActive(true)
        store.selectedTab = .spaces
        store.showingSettings = true
        let openedApproval = await model.openFamiliarNotification(approvalTarget)
        XCTAssertTrue(openedApproval)
        await store.handleNotificationTarget(approvalTarget)
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertFalse(store.showingSettings)
        XCTAssertTrue(model.isFamiliarSelected)
        XCTAssertEqual(model.pendingInputRequests.first?.kind, "approval")
        XCTAssertEqual(model.pendingInputRequests.first?.source, "bitwarden")

        // 5. A proactive push opens Today even if another conversation was selected.
        store.activeAgentID = "trip-planner"
        let suggestionTarget = try XCTUnwrap(CantripNotificationTarget(userInfo: [
            "cantrip": ["eventID": UUID().uuidString, "sessionID": UUID().uuidString,
                        "serverID": mac.id.uuidString, "fingerprint": fp,
                        "kind": "proactiveSuggestion", "topic": CantripNotifications.familiarTopic]
        ]))
        XCTAssertTrue(alerts.accepts(suggestionTarget))
        let openedSuggestion = await model.openFamiliarNotification(suggestionTarget)
        XCTAssertTrue(openedSuggestion)
        await store.handleNotificationTarget(suggestionTarget)
        XCTAssertEqual(store.selectedTab, .today)
        XCTAssertEqual(store.activeAgentID, "trip-planner")

        // 6. Unregistering sends Familiar's topic cleanly.
        try await model.setCompletionNotifications(enabled: false)
        XCTAssertFalse(alerts.isEnabled(serverID: mac.id))
        let deleteReg = try XCTUnwrap(recorded.last { $0.0 == "DELETE" && $0.1 == "/api/v1/notifications" })
        XCTAssertEqual(deleteReg.2["topic"] as? String, CantripNotifications.familiarTopic)
    }

    @MainActor
    func testFamiliarStoreSpaceImmediateRevalidateAndDataOnlyRefresh() async throws {
        final class SpaceRefreshProto: URLProtocol {
            nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, Data))?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                do {
                    let (status, data) = try (Self.handler?(request) ?? (200, Data("{}".utf8)))
                    let resp = HTTPURLResponse(
                        url: request.url!, statusCode: status, httpVersion: nil,
                        headerFields: ["Content-Type": "application/json"]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    client?.urlProtocol(self, didFailWithError: error)
                }
            }
            override func stopLoading() {}
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpaceRefreshProto.self]
        let session = URLSession(configuration: config)
        let suite = "FamiliarSpaceSWR.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        var creds: [String: String] = [:]
        let profiles = ServerProfiles(
            kind: .cantrip,
            defaults: defaults,
            credentials: ServerCredentialStore(read: { creds[$0] }, write: { creds[$0] = $1 }, remove: { creds[$0] = nil })
        )
        let server = try profiles.add(ServerDraft(
            name: "Mac", url: "https://cantrip.example", credential: "tok", tailscaleOnly: true
        ))
        try profiles.select(server)
        let remote = CantripRemoteModel(urlSession: session, servers: profiles)
        let store = FamiliarStore()
        store.attach(to: remote)
        store.stopPolling()

        var seenRequests: [(method: String, path: String, bundleRev: String?, revalidate: String?)] = []
        let refreshApplied = expectation(description: "Background SWR data-only refresh updates activeSpaceDetail")
        let cancellable = store.$activeSpaceDetail.sink { detail in
            if case .object(let metrics)? = detail?.data["metrics"],
               case .object(let root)? = metrics["root"],
               root["fps"] == .number(60) {
                refreshApplied.fulfill()
            }
        }
        SpaceRefreshProto.handler = { req in
            let method = req.httpMethod ?? "GET"
            let path = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            let bundleRev = req.value(forHTTPHeaderField: "X-Cantrip-Bundle-Revision")
            let revalidate = req.value(forHTTPHeaderField: "X-Cantrip-Space-Revalidate")
            seenRequests.append((method, path, bundleRev, revalidate))
            if method == "GET" && path == "/api/v1/home/spaces/tl-1" {
                return (200, Data("""
                {
                  "space": {"id": "tl-1", "name": "Telemetry", "pinned": true, "sources": ["tool"], "bundleRevision": "b1", "stateRevision": "s1", "refreshedAt": "2026-12-12T15:00:00Z", "refreshing": true},
                  "bundle": {"html": "<main>TL</main>", "css": "", "js": "", "revision": "b1"},
                  "state": {},
                  "stateRevision": "s1",
                  "data": {"metrics": {"root": {"fps": 30}}},
                  "actions": [],
                  "refreshAfter": 5
                }
                """.utf8))
            }
            if method == "POST" && path == "/api/v1/home/spaces/tl-1/refresh" {
                return (200, Data("""
                {
                  "space": {"id": "tl-1", "name": "Telemetry", "pinned": true, "sources": ["tool"], "bundleRevision": "b1", "stateRevision": "s1", "refreshedAt": "2026-12-12T15:00:05Z", "refreshing": false},
                  "bundleUnchanged": true,
                  "bundleRevision": "b1",
                  "state": {},
                  "stateRevision": "s1",
                  "data": {"metrics": {"root": {"fps": 60}}},
                  "actions": [],
                  "refreshAfter": 5
                }
                """.utf8))
            }
            return (200, Data(#"{"sessions":[]}"#.utf8))
        }
        addTeardownBlock { @MainActor in
            cancellable.cancel()
            store.stopPolling()
            remote.setAppActive(false)
            session.invalidateAndCancel()
            SpaceRefreshProto.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        store.activeSpaceID = "tl-1"
        await store.reloadActiveSpace(id: "tl-1", silent: false)
        await fulfillment(of: [refreshApplied], timeout: 3.0)

        let openReq = try XCTUnwrap(seenRequests.first { $0.method == "GET" && $0.path == "/api/v1/home/spaces/tl-1" })
        XCTAssertEqual(openReq.revalidate, "1", "Opening a Space sends X-Cantrip-Space-Revalidate: 1")
        let refreshReq = try XCTUnwrap(seenRequests.first { $0.method == "POST" && $0.path == "/api/v1/home/spaces/tl-1/refresh" })
        XCTAssertEqual(refreshReq.bundleRev, "b1", "Immediate SWR follow-up sends X-Cantrip-Bundle-Revision to omit unchanged bundle")
        XCTAssertEqual(store.activeSpaceDetail?.bundle.html, "<main>TL</main>", "Cached bundle HTML preserved across data-only refresh")
        if case .object(let metrics)? = store.activeSpaceDetail?.data["metrics"],
           case .object(let root)? = metrics["root"] {
            XCTAssertEqual(root["fps"], .number(60), "Fresh telemetry applied to activeSpaceDetail")
        } else {
            XCTFail("Expected refreshed telemetry root on activeSpaceDetail")
        }
    }

    // MARK: - Chat Transcript Scroll Anchoring

    func testTranscriptScrollMetricsAndPolicy() {
        // Long transcript resting exactly at the bottom.
        let atBottom = FamiliarTranscriptScrollMetrics(
            contentHeight: 2000, containerWidth: 390, containerHeight: 600, contentOffsetY: 1400
        )
        XCTAssertEqual(atBottom.maxOffsetY, 1400)
        XCTAssertEqual(atBottom.distanceFromBottom, 0)
        XCTAssertTrue(atBottom.isNearBottom())
        XCTAssertFalse(atBottom.isOverscrolledPastBottom)
        XCTAssertFalse(atBottom.needsBottomCorrection)
        XCTAssertEqual(atBottom.bottomScrollTargetY, 1400)

        // Lagging above bottom after new content arrived.
        let lagging = FamiliarTranscriptScrollMetrics(
            contentHeight: 2300, containerWidth: 390, containerHeight: 600, contentOffsetY: 1400
        )
        XCTAssertEqual(lagging.distanceFromBottom, 300)
        XCTAssertFalse(lagging.isNearBottom())
        XCTAssertFalse(lagging.isOverscrolledPastBottom)
        XCTAssertTrue(lagging.needsBottomCorrection)
        XCTAssertEqual(
            FamiliarTranscriptScrollPolicy.actionOnLayoutChange(
                metrics: lagging, followsBottom: true, userIsScrolling: false, isRestoringPrepend: false
            ),
            .anchorToBottom
        )
        // Scrolled-up reader must NOT be yanked down when new messages stream in.
        XCTAssertEqual(
            FamiliarTranscriptScrollPolicy.actionOnLayoutChange(
                metrics: lagging, followsBottom: false, userIsScrolling: false, isRestoringPrepend: false
            ),
            .none
        )

        // Overscrolled past bottom (blank empty screen below last message after collapse/keyboard dismiss).
        let overscrolled = FamiliarTranscriptScrollMetrics(
            contentHeight: 1400, containerWidth: 390, containerHeight: 600, contentOffsetY: 1100
        )
        XCTAssertEqual(overscrolled.maxOffsetY, 800)
        XCTAssertTrue(overscrolled.isOverscrolledPastBottom)
        XCTAssertTrue(overscrolled.needsBottomCorrection)
        XCTAssertEqual(
            FamiliarTranscriptScrollPolicy.actionOnLayoutChange(
                metrics: overscrolled, followsBottom: false, userIsScrolling: false, isRestoringPrepend: false
            ),
            .anchorToBottom,
            "Overscroll past content end must always clamp so no blank screen stays below the transcript"
        )
        XCTAssertEqual(
            FamiliarTranscriptScrollPolicy.actionOnScrollIdle(
                metrics: overscrolled, followsBottom: false, endedUserScroll: true, isRestoringPrepend: false
            ),
            .anchorToBottom
        )

        // Gentle user nudge 30pt up stays put instead of rubber-banding back.
        let gentleNudge = FamiliarTranscriptScrollMetrics(
            contentHeight: 2000, containerWidth: 390, containerHeight: 600, contentOffsetY: 1370
        )
        XCTAssertTrue(gentleNudge.isNearBottom())
        XCTAssertEqual(
            FamiliarTranscriptScrollPolicy.actionOnScrollIdle(
                metrics: gentleNudge, followsBottom: true, endedUserScroll: true, isRestoringPrepend: false
            ),
            .none
        )

        // Short transcript fitting inside viewport clamps maxOffsetY to -topInset.
        let shortInset = FamiliarTranscriptScrollMetrics(
            contentHeight: 240, containerWidth: 390, containerHeight: 600, contentOffsetY: -20, topInset: 20
        )
        XCTAssertTrue(shortInset.fitsInViewport)
        XCTAssertEqual(shortInset.maxOffsetY, -20)
        XCTAssertEqual(shortInset.bottomScrollTargetY, 0)
        XCTAssertFalse(shortInset.needsBottomCorrection)

        // Layout sample ignores offset changes so normal scrolling never triggers layout callbacks.
        let s1 = FamiliarTranscriptLayoutSample(atBottom)
        let s2 = FamiliarTranscriptLayoutSample(
            FamiliarTranscriptScrollMetrics(
                contentHeight: 2000, containerWidth: 390, containerHeight: 600, contentOffsetY: 500
            )
        )
        XCTAssertEqual(s1, s2)
        let s3 = FamiliarTranscriptLayoutSample(
            FamiliarTranscriptScrollMetrics(
                contentHeight: 2000, containerWidth: 867, containerHeight: 540, contentOffsetY: 500
            )
        )
        XCTAssertNotEqual(s1, s3)
    }

    @MainActor
    func testFamiliarTranscriptScrollAnchorsAcrossLaunchStreamingCollapseKeyboardAndTabSwitch() async throws {
        @MainActor
        final class HarnessModel: ObservableObject {
            @Published var heights: [CGFloat] = [140, 620, 120, 480]
            @Published var markdown = ""
            @Published var viewportWidth: CGFloat = 390
            @Published var viewportHeight: CGFloat = 520
            @Published var scrollRequest = 0
            @Published var settleIfFollowingRequest = 0
            @Published var history: [HistoryRow] = []
            @Published var prependRevision = 0
            @Published var hasPrependAnchor = false

            struct HistoryRow: Identifiable {
                let id = UUID()
                let height: CGFloat
            }
        }

        struct HarnessView: View {
            @ObservedObject var model: HarnessModel

            var body: some View {
                FamiliarTranscriptScrollView(
                    scrollRequest: model.scrollRequest,
                    settleIfFollowingRequest: model.settleIfFollowingRequest,
                    prependRevision: model.prependRevision,
                    hasPrependAnchor: model.hasPrependAnchor,
                    maxContentWidth: 860
                ) {
                    ForEach(model.history) { row in
                        Text("Earlier message")
                            .frame(maxWidth: .infinity)
                            .frame(height: row.height)
                            .id(row.id)
                    }
                    ForEach(model.heights.indices, id: \.self) { index in
                        Text("Message \(index)")
                            .frame(maxWidth: .infinity)
                            .frame(height: model.heights[index])
                    }
                    if !model.markdown.isEmpty {
                        CantripMarkdownText(markdown: model.markdown)
                    }
                }
                .frame(width: model.viewportWidth, height: model.viewportHeight)
            }
        }

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScrollView(in: $0) }.first
        }

        func settle(_ controller: UIViewController) async throws -> UIScrollView {
            try await Task.sleep(for: .milliseconds(260))
            controller.view.layoutIfNeeded()
            return try XCTUnwrap(findScrollView(in: controller.view))
        }

        func assertAnchoredAtBottom(_ scroll: UIScrollView, _ message: String, line: UInt = #line) {
            let maxOffset = max(
                -scroll.adjustedContentInset.top,
                scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom
            )
            XCTAssertEqual(scroll.contentOffset.y, maxOffset, accuracy: 2.5, message, line: line)
        }

        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let model = HarnessModel()
        let window = UIWindow(windowScene: scene)
        let controller = UIHostingController(rootView: HarnessView(model: model))
        controller.safeAreaRegions = []
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // 1. Cold launch opens cleanly at the exact bottom of a tall variable-height transcript.
        var scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Cold launch should anchor cleanly at the bottom")

        // 2. Streaming Markdown (UITextView) grows and then collapses (like work-note folding)
        //    without leaving trailing blank space.
        model.markdown = String(repeating: "Here is a **streaming reply** with [a link](https://example.com) and details.\n\n", count: 16)
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Streaming UITextView Markdown should stay anchored at bottom")

        model.markdown = "**Summary:** Done."
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Collapsing long Markdown must not leave trailing blank space")

        // 3. Keyboard show (viewport shrinks) and keyboard dismiss (viewport grows) keep latest visible with zero blank gap.
        model.viewportHeight = 250
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Keyboard show should keep latest message above composer")

        model.viewportHeight = 620
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Keyboard dismiss must clamp to bottom with zero blank gap")

        // 4. Duo fold/unfold width + height reflow keeps latest anchored across compact/folded and unfolded dimensions.
        for size in [CGSize(width: 867, height: 540), CGSize(width: 605, height: 760), CGSize(width: 382, height: 580)] {
            model.viewportWidth = size.width
            model.viewportHeight = size.height
            model.markdown += "\n\nReflowed line for posture \(Int(size.width))x\(Int(size.height))."
            scroll = try await settle(controller)
            assertAnchoredAtBottom(scroll, "Duo posture \(size) should remain anchored to bottom")
        }

        // 5. Tab switch return while following bottom re-anchors cleanly if offset drifted while offscreen.
        scroll.setContentOffset(.zero, animated: false)
        _ = try await settle(controller)
        model.settleIfFollowingRequest += 1
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Returning to Chat while following bottom should re-anchor cleanly")

        // 6. Intentional upward user scroll is respected: streaming and tab return do NOT fight the user.
        scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        scroll.setContentOffset(CGPoint(x: 0, y: 120), animated: false)
        scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: false)
        scroll = try await settle(controller)
        let readingOffset = scroll.contentOffset.y
        XCTAssertLessThan(readingOffset, 200)

        model.heights.append(300)
        model.settleIfFollowingRequest += 1
        scroll = try await settle(controller)
        XCTAssertEqual(scroll.contentOffset.y, readingOffset, accuracy: 3,
                       "New messages and tab return must not yank a user reading earlier history")

        // 7. Prepending older history preserves reading position.
        let beforePrependOffset = scroll.contentOffset.y
        let beforePrependHeight = scroll.contentSize.height
        model.hasPrependAnchor = true
        model.history.insert(contentsOf: [.init(height: 180), .init(height: 260)], at: 0)
        model.prependRevision += 1
        scroll = try await settle(controller)
        XCTAssertEqual(
            scroll.contentOffset.y,
            beforePrependOffset + (scroll.contentSize.height - beforePrependHeight),
            accuracy: 3,
            "Prepending earlier messages should keep the currently visible text in place"
        )

        // 8. Sending a new message (`scrollRequest += 1`) re-engages bottom anchoring immediately.
        model.scrollRequest += 1
        scroll = try await settle(controller)
        assertAnchoredAtBottom(scroll, "Explicit send should jump back to the latest message")
    }

    @MainActor
    func testFamiliarStoreRequestsChatScrollToLatestOnChatPrompts() {
        let store = FamiliarStore()
        XCTAssertEqual(store.chatScrollToLatestRequest, 0)
        store.askFamiliarInChat("Summarize my week")
        XCTAssertEqual(store.selectedTab, .home)
        XCTAssertEqual(store.chatScrollToLatestRequest, 1)
    }

    @MainActor
    func testFamiliarChatAndDuplexVoiceAttachPrecisePhoneLocation() async throws {
        final class FamiliarLocationProto: URLProtocol {
            nonisolated(unsafe) static var capturedBody: [String: Any]?
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                var body = request.httpBody
                if body == nil, let stream = request.httpBodyStream {
                    stream.open()
                    var data = Data()
                    var buffer = [UInt8](repeating: 0, count: 4_096)
                    while stream.hasBytesAvailable {
                        let read = stream.read(&buffer, maxLength: buffer.count)
                        if read <= 0 { break }
                        data.append(buffer, count: read)
                    }
                    stream.close()
                    body = data
                }
                if request.httpMethod == "POST", let body,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    Self.capturedBody = obj
                }
                let familiarID = CantripFamiliarIdentity.sessionID
                let path = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
                let snapshot: Data
                if path == "/api/v1/sessions" {
                    snapshot = Data(#"{"sessions":[]}"#.utf8)
                } else {
                    snapshot = Data("""
                    {"session":{"id":"\(familiarID)","title":"Familiar","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,"queuedCount":0,"supportsAutoDelivery":true,"supportsClientLocation":true,"isFamiliar":true,"messages":[]}}
                    """.utf8)
                }
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: snapshot)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let originalProvider = CantripLocationSharing.provider
        let preciseFix = CantripClientLocation(
            latitude: 37.389_42,
            longitude: -122.081_87,
            label: "Mountain View, CA, United States",
            accuracy: 15,
            precise: true,
            timeZone: "America/Los_Angeles",
            age: 3,
            device: "iPhone"
        )
        CantripLocationSharing.provider = { preciseFix }
        FamiliarLocationProto.capturedBody = nil

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [FamiliarLocationProto.self]
        let urlSession = URLSession(configuration: cfg)
        let model = CantripRemoteModel(urlSession: urlSession)
        addTeardownBlock { @MainActor in
            CantripLocationSharing.provider = originalProvider
            model.setAppActive(false)
            model.clearConfiguration()
            urlSession.invalidateAndCancel()
            FamiliarLocationProto.capturedBody = nil
        }

        let configured = await model.configure(url: "https://cantrip.example", pairingToken: "tok", tailscaleOnly: true)
        XCTAssertTrue(configured)

        // 1. Familiar chat sends precise iPhone location with the message payload.
        let sent = await model.send("Any coffee shops near me?", mode: .auto, sessionID: CantripFamiliarIdentity.sessionID)
        XCTAssertTrue(sent)
        let sentLoc = try XCTUnwrap(FamiliarLocationProto.capturedBody?["location"] as? [String: Any])
        XCTAssertEqual(sentLoc["precise"] as? Bool, true)
        XCTAssertEqual(sentLoc["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(sentLoc["longitude"] as? Double, -122.081_87)
        XCTAssertEqual(sentLoc["accuracy"] as? Double, 15)
        XCTAssertEqual(sentLoc["device"] as? String, "iPhone")

        // 2. Familiar full-duplex voice sends the same precise iPhone location on session.start.
        let duplex = DuplexVoiceController()
        duplex.skipAudioEngineForTests = true
        duplex.statusFetcher = { _ in
            CantripDuplexVoiceStatus(
                enabled: true,
                configured: true,
                reachable: true,
                fallbackToOnDevice: false,
                workerURL: "https://studio.example:8766",
                model: "Claude Code · haiku"
            )
        }
        duplex.webSocketRequestBuilder = { _ in URLRequest(url: URL(string: "wss://cantrip.example/api/v1/voice/duplex")!) }
        duplex.locationProvider = { preciseFix }
        var voiceStartJSON: String?
        duplex.socketConnector = { _, startJSON in
            voiceStartJSON = startJSON
            return nil
        }
        await duplex.start(remote: model, systemHint: "Familiar personal voice assistant") {}
        XCTAssertTrue(duplex.mode.isLiveDuplex)
        let voiceStart = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(try XCTUnwrap(voiceStartJSON).utf8)) as? [String: Any]
        )
        let voiceLoc = try XCTUnwrap(voiceStart["location"] as? [String: Any])
        XCTAssertEqual(voiceLoc["precise"] as? Bool, true)
        XCTAssertEqual(voiceLoc["latitude"] as? Double, 37.389_42)
        XCTAssertEqual(voiceLoc["device"] as? String, "iPhone")
        duplex.stop()

        // 3. Precision gating never reports precise when iOS reduced accuracy is active.
        XCTAssertFalse(CantripLocationSharing.effectivePrecision(requested: true, hasFullAccuracy: false))
        XCTAssertEqual(
            CantripLocationSharing.accuracySummary(for: preciseFix, preciseRequested: true, hasFullAccuracy: false),
            "Reduced by iOS Settings (~1 km)"
        )
    }

    /// Regression test: on unfolded Duo landscape (and when the keyboard opens), a tall sidebar
    /// with expanded Agents and pinned spaces must scroll inside the sidebar instead of vertically
    /// expanding `FamiliarDuoShellColumns` and pushing the main chat composer off-screen.
    @MainActor
    func testExpandedAgentsSidebarDoesNotExpandChatOrPushComposerOffScreen() async throws {
        let savedExpanded = UserDefaults.standard.object(forKey: "familiar.agents.expanded")
        UserDefaults.standard.set(true, forKey: "familiar.agents.expanded")
        defer {
            if let savedExpanded {
                UserDefaults.standard.set(savedExpanded, forKey: "familiar.agents.expanded")
            } else {
                UserDefaults.standard.removeObject(forKey: "familiar.agents.expanded")
            }
        }

        let store = FamiliarStore()
        store.selectedTab = .home  // this test measures the chat composer; the default tab is the island
        store.spaces = (0..<6).map { i in
            CantripSpaceSummary(
                id: String(format: "00000000-0000-4000-8000-%012d", i + 1),
                name: "Pinned Space \(i + 1)",
                subtitle: "Workspace",
                icon: "sparkles",
                accent: "#4C9DFF",
                pinned: true,
                isPrivate: false,
                bundleRevision: "b1",
                stateRevision: "s1"
            )
        }
        let remote = CantripRemoteModel()
        remote.supportsSpecialistAgents = true
        let agentMeta: [(String, String, String, String)] = [
            ("Finance Coach", "Personal finance, bills, subscriptions", "chart.line.uptrend.xyaxis", "#26C281"),
            ("Travel & Events", "Trips, award flights, hotels", "airplane", "#4C9DFF"),
            ("App Ops", "Daily metrics, release health", "waveform.path.ecg", "#8B7CFF"),
            ("Career Advisor", "Role planning and prep", "briefcase", "#E0A84B"),
            ("Homelab Ops", "Smart home, Docker, network", "server.rack", "#E05A8D"),
            ("Design Reviewer", "Layout guidelines and visuals", "paintbrush", "#D84A8B"),
            ("Release QA", "Launch checks and builds", "checkmark.shield", "#26C281"),
            ("Schedule Helper", "Calendar and daily reminders", "calendar", "#5B7CFA"),
        ]
        remote.agents = agentMeta.enumerated().map { i, meta in
            CantripSpecialistAgent(
                id: String(format: "30000000-0000-4000-8000-%012d", i + 1),
                name: meta.0,
                subtitle: meta.1,
                icon: meta.2,
                accent: meta.3,
                expertise: "Handles domain tasks.",
                sharedRuleLinks: [],
                customRules: [],
                allowedMCPServers: [],
                ownedSpaceIDs: [],
                ownedTaskIDs: [],
                collaborateWithAgents: false,
                allowedCollaborators: [],
                showInCantrip: true,
                canAccessCodingProjects: false,
                modelTier: "standard",
                privacyMode: "cloudAllowed",
                notificationTarget: .familiar
            )
        }
        let transcriptJSON = (0..<8).map { i -> String in
            let role = i.isMultiple(of: 2) ? "user" : "assistant"
            let text = i.isMultiple(of: 2)
                ? "Can you check how everything is running today (\(i + 1))?"
                : "Everything looks healthy across your services and scheduled tasks. Ready for the next step."
            return """
            {"id":"msg-\(i)","role":"\(role)","text":"\(text)","thinking":"","activities":[]}
            """
        }.joined(separator: ",")
        let familiarSession = try JSONDecoder().decode(CantripRemoteSession.self, from: Data("""
        {
          "id": "\(CantripFamiliarIdentity.sessionID)",
          "title": "Familiar",
          "workdir": "/tmp",
          "isStreaming": false,
          "canResume": false,
          "councilMode": false,
          "queuedCount": 0,
          "queuePaused": false,
          "isFamiliar": true,
          "supportsMessageReplies": true,
          "messages": [\(transcriptJSON)]
        }
        """.utf8))
        remote.sessions = [familiarSession]
        remote.selectedSessionID = familiarSession.id
        remote.selectedSession = familiarSession
        XCTAssertEqual(familiarSession.transcript.count, 8)

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = .dark
        defer { window.isHidden = true }

        let traits = ChatDisplayTraits(
            hasVerticalBar: false, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true
        )
        let shell = VStack(spacing: 0) {
            FamiliarTopBar(
                store: store,
                remote: remote,
                isUnfolded: true,
                isSidebarOpen: true,
                showsInlineClockAndBattery: true,
                canSplit: true,
                onToggleNavigation: {}
            )
            .frame(height: 52)
            .background(Color(red: 0.07, green: 0.078, blue: 0.115))
            Divider().overlay(Color.white.opacity(0.08))

            FamiliarDuoShellColumns(
                isSidebarOpen: true,
                liveOverlays: false,
                canSwipeSidebar: false,
                isSpaceOpen: false,
                openSidebar: {},
                dismissSidebar: { _ in },
                besideSidebar: {
                    FamiliarSidebarView(
                        store: store,
                        remote: remote,
                        placement: .beside,
                        showsFooterSettings: false,
                        onDismiss: {}
                    )
                },
                overlaySidebar: {
                    FamiliarSidebarView(
                        store: store,
                        remote: remote,
                        placement: .drawer,
                        showsFooterSettings: false,
                        onDismiss: {}
                    )
                },
                content: {
                    FamiliarChatView(store: store, remote: remote)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.05, green: 0.055, blue: 0.08))
        .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
        .environment(\.chatDisplayTraits, traits)
        .environment(\.familiarUsesTopBar, true)

        let controller = UIHostingController(rootView: shell)
        window.rootViewController = controller
        window.makeKeyAndVisible()

        func allSubviews(in root: UIView) -> [UIView] {
            var list: [UIView] = [root]
            for child in root.subviews { list.append(contentsOf: allSubviews(in: child)) }
            return list
        }

        // Test both unfolded Duo landscape (951x675) and keyboard-open height (951x350).
        for size in [CGSize(width: 951, height: 675), CGSize(width: 951, height: 350)] {
            window.frame = CGRect(origin: .zero, size: size)
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(250))
            controller.view.layoutIfNeeded()

            let views = allSubviews(in: controller.view)

            // Verify the left sidebar scrolls vertically instead of expanding the split shell.
            let sidebarScrollViews = views.compactMap { $0 as? UIScrollView }.filter { sv in
                let rect = sv.convert(sv.bounds, to: window)
                return rect.minX < 20 && rect.width >= 200 && rect.width <= FamiliarDuoLayoutMetrics.sidebarWidth + 10
            }
            let sidebarScroll = try XCTUnwrap(sidebarScrollViews.first, "Expected scrollable sidebar at \(size)")
            let sidebarRect = sidebarScroll.convert(sidebarScroll.bounds, to: window)
            XCTAssertLessThanOrEqual(
                sidebarRect.maxY,
                size.height + 1,
                "Sidebar ScrollView must stay bounded within screen height at \(size): \(sidebarRect)"
            )
            XCTAssertGreaterThan(
                sidebarScroll.contentSize.height,
                sidebarScroll.bounds.height,
                "Tall sidebar content (8 agents + 6 pinned spaces) should scroll inside the sidebar at \(size)"
            )

            // Markdown cells are also UITextViews and can be partially scrolled off screen.
            let composerInputs = views.filter { view in
                guard (view as? UITextView)?.isEditable == true || view is UITextField else { return false }
                let rect = view.convert(view.bounds, to: window)
                return rect.minX >= FamiliarDuoLayoutMetrics.sidebarWidth - 10 && rect.width > 120
            }
            XCTAssertEqual(composerInputs.count, 1)
            let composer = try XCTUnwrap(composerInputs.first, "Expected visible chat composer input at \(size)")
            let composerRect = composer.convert(composer.bounds, to: window)
            XCTAssertGreaterThanOrEqual(composerRect.minY, 50, "Composer must stay below top bar at \(size)")
            XCTAssertLessThanOrEqual(
                composerRect.maxY,
                size.height + 1,
                "Expanded Agents sidebar must not push chat composer off bottom of screen at \(size): composer=\(composerRect)"
            )
            XCTAssertGreaterThan(composerRect.height, 20)
        }
    }

    @MainActor
    func testFamiliarAtmosphereInlineCanvasCSPDuoSplitAndTeamState() {
        // 1. Offline-CSP inline canvas HTML neutralizes closing script tags and injects Atmosphere tokens.
        let canvas = CantripInlineCanvas(
            title: "Trip Budget Mixer",
            subtitle: "Adjust daily targets",
            kind: "calculator",
            icon: "slider.horizontal.3",
            accent: "#A855F7",
            html: "<div class='box'>Hello</div>",
            css: ".box{padding:8px}</style>",
            js: "const x = '</script><script>alert(1)';",
            heightHint: 280
        )
        let darkDoc = FamiliarInlineCanvasHTML.document(for: canvas, isDark: true)
        XCTAssertTrue(darkDoc.contains("connect-src 'none'"))
        XCTAssertTrue(darkDoc.contains("--atm-canvas: #0C1020"))
        XCTAssertFalse(darkDoc.lowercased().contains("alert(1)'</script>"))
        let lightDoc = FamiliarInlineCanvasHTML.document(for: canvas, isDark: false)
        XCTAssertTrue(lightDoc.contains("--atm-canvas: #F3F5FC"))

        // 2. Duo 60/40 right pane transitions cleanly between Space, Inline Canvas, and Shared Context.
        let store = FamiliarStore()
        XCTAssertNil(store.duoRightPane)
        store.pinCanvasToDuoPane(canvas)
        XCTAssertEqual(store.duoRightPane, .canvas(canvas))

        let ctx = FamiliarSharedContextModel(
            chipLabel: "Shared analytics · 2 metrics",
            title: "Launch Metrics",
            fromAgentName: "Ops Lead",
            recipientNames: ["Growth", "Finance"],
            sources: ["analytics"],
            metrics: [.init(key: "Saves", value: "2.1x", tone: "positive")]
        )
        store.inspectSharedContext(ctx, preferSplitPane: true)
        XCTAssertEqual(store.duoRightPane, .sharedContext(ctx))
        XCTAssertNil(store.presentedSharedContext)

        store.inspectSharedContext(ctx, preferSplitPane: false)
        XCTAssertEqual(store.presentedSharedContext, ctx)

        store.closeDuoRightPane()
        XCTAssertNil(store.duoRightPane)

        // 3. Mascot resolution assigns illustrated presets deterministically.
        XCTAssertEqual(FamiliarMascotSpec.resolve(mascotID: nil, agentName: "Finance Coach").species, "owl")
        XCTAssertEqual(FamiliarMascotSpec.resolve(mascotID: nil, agentName: "Travel Planner").species, "otter")
        XCTAssertEqual(FamiliarMascotSpec.resolve(mascotID: nil, agentName: "Growth Lead").species, "shiba")
        XCTAssertEqual(FamiliarMascotSpec.resolve(mascotID: nil, agentName: "Helper", isCoding: true).species, "bot")
    }

    @MainActor
    func testInlineCanvasWebViewRendersDOMInsideOfflineCSP() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 340)
        defer { window.isHidden = true; window.rootViewController = nil }

        let canvas = CantripInlineCanvas(
            title: "Budget Calculator",
            subtitle: "Live offline canvas",
            html: "<div id='probe'>Canvas Live Ready</div>",
            js: "document.getElementById('probe').dataset.booted = 'yes'; window.cantrip.resize(210);",
            heightHint: 200
        )
        let host = UIHostingController(rootView: FamiliarInlineCanvasBubble(canvas: canvas, canPinToPane: true))
        host.view.frame = window.bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        func findWebView(_ root: UIView) -> WKWebView? {
            if let wv = root as? WKWebView { return wv }
            for child in root.subviews { if let found = findWebView(child) { return found } }
            return nil
        }

        var webView: WKWebView?
        for _ in 0..<40 {
            if let wv = findWebView(host.view) { webView = wv; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let wv = try XCTUnwrap(webView, "Inline canvas must mount a WKWebView")

        var renderedText = ""
        for _ in 0..<50 {
            if let text = try? await wv.evaluateJavaScript("document.getElementById('probe')?.textContent || ''") as? String,
               !text.isEmpty {
                renderedText = text
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(renderedText, "Canvas Live Ready", "Tier 3 Inline Canvas must render live DOM inside WKWebView")
        let booted = try? await wv.evaluateJavaScript("document.getElementById('probe')?.dataset.booted || ''") as? String
        XCTAssertEqual(booted, "yes")
    }
}
