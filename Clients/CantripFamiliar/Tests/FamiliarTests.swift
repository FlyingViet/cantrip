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
        store.requestNewSpace(description: "a daily water tracker")
        XCTAssertEqual(store.selectedTab, .chat)
        XCTAssertNil(store.activeSpaceID)
        XCTAssertTrue(store.pendingChatPrompt?.contains("cantrip-space") == true)
        XCTAssertTrue(store.pendingChatPrompt?.contains("daily water tracker") == true)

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
}
