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
}
