import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import Hermes

final class FamiliarTests: XCTestCase {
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
        XCTAssertEqual(FamiliarTab.allCases.first, .chat)
        XCTAssertEqual(store.selectedTab, .chat)

        store.requestNewSpace(description: "a daily water tracker")
        XCTAssertEqual(store.selectedTab, .chat)
        XCTAssertNil(store.activeSpaceID)
        XCTAssertTrue(store.pendingChatPrompt?.contains("cantrip-space") == true)
        XCTAssertTrue(store.pendingChatPrompt?.contains("daily water tracker") == true)
        XCTAssertTrue(store.pendingChatPrompt?.contains("iPhone Duo") == true)

        store.showToast("Saved")
        XCTAssertEqual(store.toastMessage, "Saved")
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
        XCTAssertTrue(FamiliarDuoLayoutMetrics.showsBottomTabBar(traits: regularPhone, horizontalSizeClass: .compact, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesDrawerNavigation(traits: regularPhone))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: regularPhone, horizontalSizeClass: .compact, isPad: false))

        let foldedDuo = ChatDisplayTraits(hasVerticalBar: true, isLandscape: false, isFolded: true, allowsSidebarLayout: true, isHingeOpen: false)
        XCTAssertFalse(FamiliarDuoLayoutMetrics.showsBottomTabBar(traits: foldedDuo, horizontalSizeClass: .compact, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesDrawerNavigation(traits: foldedDuo))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: foldedDuo, horizontalSizeClass: .compact, isPad: false))

        let unfoldedLandscape = ChatDisplayTraits(hasVerticalBar: true, isLandscape: true, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        XCTAssertFalse(FamiliarDuoLayoutMetrics.showsBottomTabBar(traits: unfoldedLandscape, horizontalSizeClass: .regular, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: unfoldedLandscape, horizontalSizeClass: .regular, isPad: false))
        XCTAssertFalse(FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: 867))

        let unfoldedUpright = ChatDisplayTraits(hasVerticalBar: false, isLandscape: false, isFolded: false, allowsSidebarLayout: true, isHingeOpen: true)
        XCTAssertTrue(unfoldedUpright.usesAppRail)
        XCTAssertTrue(FamiliarDuoLayoutMetrics.usesSidebarNavigation(traits: unfoldedUpright, horizontalSizeClass: .compact, isPad: false))
        XCTAssertTrue(FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: 605))

        // Cold-launching a remembered Duo upright before onHingeChange fires should still show the app rail.
        let coldUpright = FamiliarDuoLayoutMetrics.effectiveTraits(
            displayTraits: ChatDisplayTraits(),
            hingeStatus: .unknown,
            windowSize: CGSize(width: 669, height: 951),
            isPad: false
        )
        XCTAssertTrue(coldUpright.isUnfoldedDuo)
        XCTAssertTrue(coldUpright.usesAppRail)
        XCTAssertFalse(FamiliarDuoLayoutMetrics.showsBottomTabBar(traits: coldUpright, horizontalSizeClass: .compact, isPad: false))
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

    func testFamiliarChatPresentationLivePreviewAndQueueGating() {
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
        let messages = [userMessage, olderBrowserReply, liveReply]

        // Only the newest assistant reply is live while streaming; older browser cards stay static.
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(userMessage, in: messages, isStreaming: true))
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(olderBrowserReply, in: messages, isStreaming: true))
        XCTAssertTrue(FamiliarChatPresentation.isLiveMessage(liveReply, in: messages, isStreaming: true))
        XCTAssertFalse(FamiliarChatPresentation.isLiveMessage(liveReply, in: messages, isStreaming: false))

        XCTAssertTrue(FamiliarChatPresentation.showsBrowserPreview(for: olderBrowserReply))
        XCTAssertFalse(FamiliarChatPresentation.showsBrowserPreview(for: liveReply))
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

        // 4. Tapping an approval push switches to Chat, dismisses overlays, loads pending approval, and marks seen.
        model.setAppActive(true)
        store.selectedTab = .spaces
        store.showingSettings = true
        let openedApproval = await model.openFamiliarNotification(approvalTarget)
        XCTAssertTrue(openedApproval)
        await store.handleNotificationTarget(approvalTarget)
        XCTAssertEqual(store.selectedTab, .chat)
        XCTAssertFalse(store.showingSettings)
        XCTAssertTrue(model.isFamiliarSelected)
        XCTAssertEqual(model.pendingInputRequests.first?.kind, "approval")
        XCTAssertEqual(model.pendingInputRequests.first?.source, "bitwarden")

        // 5. Tapping a proactive Scout suggestion deep-links directly to Today.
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

        // 6. Unregistering sends Familiar's topic cleanly.
        try await model.setCompletionNotifications(enabled: false)
        XCTAssertFalse(alerts.isEnabled(serverID: mac.id))
        let deleteReg = try XCTUnwrap(recorded.last { $0.0 == "DELETE" && $0.1 == "/api/v1/notifications" })
        XCTAssertEqual(deleteReg.2["topic"] as? String, CantripNotifications.familiarTopic)
    }
}
