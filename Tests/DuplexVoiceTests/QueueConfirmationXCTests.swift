import Foundation
import XCTest
@testable import Cantrip

/// User-facing `cantrip-queue` confirmations in Cantrip Home must name the queued work item
/// (handoff summary or concise prompt preview with boilerplate stripped) instead of raw item or
/// handoff UUIDs, while CLI and JSON outputs keep IDs intact for follow-up commands.
@MainActor
final class QueueConfirmationXCTests: XCTestCase {
    private final class HoldingBackend: Backend {
        var requests: [BackendRequest] = []
        private var sink: ((BackendEvent) -> Void)?

        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            requests.append(request)
            sink = onEvent
        }

        func cancel() { sink = nil }
        func reset() { sink = nil }
    }

    private static let uuidRegex = try! NSRegularExpression(
        pattern: "[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"
    )

    private var savedSettings: (BackendKind, Bool, Bool)!
    private var openTabs: [ChatSession] = []

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        let settings = AppSettings.shared
        savedSettings = (settings.backend, settings.memoryEnabled, settings.voiceMode)
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        NetworkMonitor.shared.setOnlineForTesting(true)
    }

    override func tearDown() async throws {
        for tab in openTabs { tab.cancel() }
        openTabs.removeAll()
        let settings = AppSettings.shared
        settings.backend = savedSettings.0
        settings.memoryEnabled = savedSettings.1
        settings.voiceMode = savedSettings.2
        try await super.tearDown()
    }

    private func makeIsolatedWorld(tabTitle: String = "RendererApp") async throws -> (manager: SessionManager, tab: ChatSession) {
        func fixed(_ id: UUID) throws -> ChatSession {
            let session = ChatSession(
                id: id,
                copilotBackend: HoldingBackend(),
                makeJournal: { _ in try RunJournal(sessionID: UUID()) }
            )
            session.messages = []
            return session
        }
        let home = try fixed(ChatSession.cantripHomeID)
        let familiar = try fixed(ChatSession.familiarID)
        let background = try fixed(ChatSession.cantripHomeBackgroundID)
        let backend = HoldingBackend()
        let tab = ChatSession(
            id: UUID(),
            copilotBackend: backend,
            backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }),
            makeJournal: { _ in try RunJournal(sessionID: UUID()) }
        )
        try tab.updateTab(name: tabTitle)
        let manager = SessionManager(homeSession: home, familiarSession: familiar, homeBackgroundSession: background)
        manager.sessions = [tab]
        openTabs.append(contentsOf: [home, familiar, background, tab])
        CantripHomeDelegations.shared.attach(manager: manager)

        // Start one active turn so subsequent queued messages remain in `tab.queued`.
        tab.submitRemote("Run baseline capture", mode: .queue)
        let deadline = Date().addingTimeInterval(5)
        while !(backend.requests.count == 1 && tab.isStreaming), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(tab.isStreaming, "Expected active turn to hold queued items")
        return (manager, tab)
    }

    private func assertNoRawUUIDs(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let range = NSRange(text.startIndex..., in: text)
        let match = Self.uuidRegex.firstMatch(in: text, range: range)
        XCTAssertNil(match, "Expected no raw UUIDs in user-facing notice, got: \(text)", file: file, line: line)
    }

    private func encodeJSON(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    func testHandoffBackedQueueBlockConfirmationsUseSummariesWithoutUUIDs() async throws {
        let (manager, tab) = try await makeIsolatedWorld(tabTitle: "RendererApp")

        let profileSummary = "Same-binary raytracing A/B, Metal GPU profile & top pass speedup"
        let stagingSummary = "Reuse staging buffers across frames"
        let prompt1 = try CantripHomeHandoffBrief(
            goal: "Run same-binary raytracing A/B benchmark and profile GPU pass",
            context: ["Follows baseline capture"],
            constraints: ["Keep binary identical"],
            doneWhen: "A/B delta reported",
            dependsOn: "baseline capture finishes"
        ).composed(origin: .home(request: "run raytracing A/B"))
        let prompt2 = try CantripHomeHandoffBrief(
            goal: "Reuse staging buffers across frames to cut allocations",
            context: ["Pairs with GPU profile"],
            constraints: ["Zero per-frame staging allocations"],
            doneWhen: "Steady-state allocation count is 0",
            dependsOn: nil
        ).composed(origin: .home(request: "reuse staging buffers"))

        let d1 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: profileSummary, prompt: prompt1)
        )
        let d2 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: stagingSummary, prompt: prompt2)
        )
        var homeMsg = ChatMessage(role: .assistant, text: "Queued both RendererApp tasks.")
        homeMsg.delegations = [d1, d2]
        manager.homeSession.messages.append(homeMsg)
        XCTAssertEqual(tab.queued.count, 2)
        let item1ID = try XCTUnwrap(d1.queueItemID)
        let item2ID = try XCTUnwrap(d2.queueItemID)

        // 1. Edit by item ID (matching the user-facing edit flow).
        let editNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "edit",
                "tabID": tab.id.uuidString,
                "itemID": item1ID.uuidString,
                "text": prompt1 + "\n\nCleared stale hold.",
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            editNotice,
            "Updated queued item #1 (“\(profileSummary)”) in “RendererApp”."
        )
        assertNoRawUUIDs(editNotice)

        // 2. Edit by handoff ID with updated summary.
        let updatedSummary = "Reuse staging buffers + Metal capture"
        let editByHandoffNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "edit",
                "tabID": tab.id.uuidString,
                "handoffID": d2.id.uuidString,
                "text": prompt2 + "\n\nCapture a GPU trace.",
                "summary": updatedSummary,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            editByHandoffNotice,
            "Updated queued item #2 (“\(updatedSummary)”) in “RendererApp”."
        )
        assertNoRawUUIDs(editByHandoffNotice)

        // 3. Reorder: move #2 to front.
        let reorderNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "reorder",
                "tabID": tab.id.uuidString,
                "itemID": d2.id.uuidString,
                "front": true,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            reorderNotice,
            """
            Reordered queue in “RendererApp” (2 items):
            - #1 “\(updatedSummary)”
            - #2 “\(profileSummary)”
            """
        )
        assertNoRawUUIDs(reorderNotice)

        // 4. Merge the two handoffs.
        let mergedSummary = "Raytracing A/B profile + staging buffer reuse"
        let mergeNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "merge",
                "tabID": tab.id.uuidString,
                "itemIDs": [d2.id.uuidString, d1.id.uuidString],
                "text": "Goal: Run raytracing A/B and reuse staging buffers in one pass.",
                "summary": mergedSummary,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            mergeNotice,
            "Merged 2 queued items into #1 (“\(mergedSummary)”) in “RendererApp”."
        )
        assertNoRawUUIDs(mergeNotice)
        XCTAssertEqual(tab.queued.count, 1)
        XCTAssertEqual(tab.queued[0].id, item2ID)

        // 5. Remove the surviving handoff-backed queued item.
        let removeNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "remove",
                "tabID": tab.id.uuidString,
                "handoffID": d2.id.uuidString,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            removeNotice,
            "Removed queued item “\(mergedSummary)” from “RendererApp”."
        )
        assertNoRawUUIDs(removeNotice)
        XCTAssertTrue(tab.queued.isEmpty)
        let cancelled = CantripHomeDelegations.shared.allHandoffs.first { $0.id == d2.id }
        XCTAssertEqual(cancelled?.status, .cancelled)
    }

    func testPlainPromptQueueBlockConfirmationsStripBoilerplateAndOmitUUIDs() async throws {
        let (manager, tab) = try await makeIsolatedWorld(tabTitle: "AudioApp")

        let boilerplatePrompt = """
        (Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)

        Goal: Ship queue UI improvements for dark mode

        Context:
        - Keep CLI IDs intact
        """
        let singleNewlineBoilerplate = """
        (Handed off by Familiar. Standalone.)
        Goal: Verify audio underrun fix on 48kHz devices
        Context: Happens after pause/resume
        """
        let mentionToken = TabMentions.token(label: "AudioApp", id: tab.id)
        let longMultilinePrompt = """
        Audit \(mentionToken) frame pacing across every audio callback path
        and record peak jitter percentiles when switching sample rates on macOS and iOS simulators
        """

        tab.submitRemote(boilerplatePrompt, mode: .queue)
        tab.submitRemote(singleNewlineBoilerplate, mode: .queue)
        tab.submitRemote(longMultilinePrompt, mode: .queue)
        XCTAssertEqual(tab.queued.count, 3)
        let id1 = tab.queued[0].id
        let id2 = tab.queued[1].id
        let id3 = tab.queued[2].id

        // Edit #1 with handoff boilerplate + Goal: prefix (no linked handoff record).
        let editBoilerplate = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "edit",
                "tabID": tab.id.uuidString,
                "itemID": id1.uuidString,
                "text": boilerplatePrompt + "\n\nExtra: check iPhone Duo too.",
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            editBoilerplate,
            "Updated queued item #1 (“Ship queue UI improvements for dark mode”) in “AudioApp”."
        )
        XCTAssertFalse(editBoilerplate.contains("Handed off by"))
        XCTAssertFalse(editBoilerplate.contains("Goal:"))
        assertNoRawUUIDs(editBoilerplate)

        // Edit #3 with a long multi-line prompt containing a tab mention token.
        let editLong = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "edit",
                "tabID": tab.id.uuidString,
                "itemID": id3.uuidString,
                "text": longMultilinePrompt,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertTrue(editLong.hasPrefix("Updated queued item #3 (“Audit @AudioApp frame pacing"), editLong)
        XCTAssertTrue(editLong.contains("…”) in “AudioApp”."), editLong)
        XCTAssertFalse(editLong.contains("\n"), "Edit notice must stay single-line: \(editLong)")
        assertNoRawUUIDs(editLong)

        // Reorder all 3 plain prompts and check readable single-line labels with boilerplate stripped.
        let reorderNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "reorder",
                "tabID": tab.id.uuidString,
                "order": [id2.uuidString, id1.uuidString, id3.uuidString],
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertTrue(reorderNotice.contains("Reordered queue in “AudioApp” (3 items):"), reorderNotice)
        XCTAssertTrue(reorderNotice.contains("- #1 “Verify audio underrun fix on 48kHz devices”"), reorderNotice)
        XCTAssertTrue(reorderNotice.contains("- #2 “Ship queue UI improvements for dark mode”"), reorderNotice)
        XCTAssertTrue(reorderNotice.contains("- #3 “Audit @AudioApp frame pacing"), reorderNotice)
        XCTAssertFalse(reorderNotice.contains("Handed off by"), reorderNotice)
        XCTAssertFalse(reorderNotice.contains("Goal:"), reorderNotice)
        assertNoRawUUIDs(reorderNotice)

        // Merge #1 and #2 into a clean plain prompt.
        let mergeNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "merge",
                "tabID": tab.id.uuidString,
                "itemIDs": [id2.uuidString, id1.uuidString],
                "text": "Fix 48kHz audio underrun and ship dark mode queue UI",
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            mergeNotice,
            "Merged 2 queued items into #1 (“Fix 48kHz audio underrun and ship dark mode queue UI”) in “AudioApp”."
        )
        assertNoRawUUIDs(mergeNotice)

        // Remove the merged plain prompt.
        let removeNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "remove",
                "tabID": tab.id.uuidString,
                "itemID": id2.uuidString,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertEqual(
            removeNotice,
            "Removed queued item “Fix 48kHz audio underrun and ship dark mode queue UI” from “AudioApp”."
        )
        assertNoRawUUIDs(removeNotice)
    }

    func testHomeReplyBlockPassAppendsReadableQueueConfirmationWithoutUUIDs() async throws {
        let (manager, tab) = try await makeIsolatedWorld(tabTitle: "RendererApp")
        let summary = "Same-binary raytracing A/B, Metal GPU profile & top pass speedup"
        let prompt = try CantripHomeHandoffBrief(
            goal: "Run same-binary raytracing A/B benchmark",
            context: ["After baseline capture"],
            constraints: [],
            doneWhen: "Delta recorded",
            dependsOn: "baseline capture finishes"
        ).composed(origin: .home(request: "run raytracing A/B"))

        let handoff = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: summary, prompt: prompt)
        )
        var initialMsg = ChatMessage(role: .assistant, text: "Queued raytracing A/B.")
        initialMsg.delegations = [handoff]
        manager.homeSession.messages.append(initialMsg)
        let queueItemID = try XCTUnwrap(handoff.queueItemID)

        let blockJSON = try encodeJSON([
            "action": "edit",
            "tabID": tab.id.uuidString,
            "itemID": queueItemID.uuidString,
            "text": prompt + "\n\nHold cleared.",
        ])
        let assistantReply = """
        I cleared the stale hold so the benchmark runs automatically after baseline capture.

        ```cantrip-queue
        \(blockJSON)
        ```
        """
        manager.homeSession.messages.append(ChatMessage(role: .assistant, text: assistantReply))
        manager.homeSession.processCantripHomeBlocks()

        let rendered = try XCTUnwrap(manager.homeSession.messages.last?.text)
        XCTAssertTrue(
            rendered.contains("Updated queued item #1 (“\(summary)”) in “RendererApp”."),
            "Expected readable confirmation in rendered Home reply, got:\n\(rendered)"
        )
        XCTAssertFalse(rendered.contains("```cantrip-queue"))
        assertNoRawUUIDs(rendered)
    }

    func testCLIAndJSONQueueOutputsPreserveIDs() async throws {
        let (manager, tab) = try await makeIsolatedWorld(tabTitle: "RendererApp")
        let prompt1 = try CantripHomeHandoffBrief(
            goal: "First CLI queued task",
            context: [],
            constraints: [],
            doneWhen: "Done",
            dependsOn: nil
        ).composed(origin: .home(request: "first"))
        let prompt2 = try CantripHomeHandoffBrief(
            goal: "Second CLI queued task",
            context: [],
            constraints: [],
            doneWhen: "Done",
            dependsOn: nil
        ).composed(origin: .home(request: "second"))

        let d1 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "First CLI task", prompt: prompt1)
        )
        let d2 = try CantripHomeDelegations.shared.dispatch(
            CantripHomeDelegationProposal(tabID: tab.id, summary: "Second CLI task", prompt: prompt2)
        )
        var homeMsg = ChatMessage(role: .assistant, text: "Dispatched.")
        homeMsg.delegations = [d1, d2]
        manager.homeSession.messages.append(homeMsg)
        let id1 = try XCTUnwrap(d1.queueItemID)
        let id2 = try XCTUnwrap(d2.queueItemID)
        let control = HostControl(manager: manager)

        // list
        let listed = control.handle([
            "command": "queue",
            "action": "list",
            "tab": tab.id.uuidString,
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        let listText = try XCTUnwrap(listed["text"] as? String)
        XCTAssertTrue(listText.contains(tab.id.uuidString))
        XCTAssertTrue(listText.contains(id1.uuidString))
        XCTAssertTrue(listText.contains(d1.id.uuidString))
        let listTab = try XCTUnwrap(listed["tab"] as? [String: Any])
        XCTAssertEqual(listTab["tabID"] as? String, tab.id.uuidString)
        let listItems = try XCTUnwrap(listTab["items"] as? [[String: Any]])
        XCTAssertEqual(listItems.first?["id"] as? String, id1.uuidString)
        XCTAssertEqual(listItems.first?["handoffID"] as? String, d1.id.uuidString)

        // edit
        let edited = control.handle([
            "command": "queue",
            "action": "edit",
            "tab": tab.id.uuidString,
            "id": id1.uuidString,
            "text": prompt1 + "\n\nUpdated via CLI.",
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        XCTAssertEqual(edited["itemID"] as? String, id1.uuidString)
        XCTAssertEqual(edited["handoffID"] as? String, d1.id.uuidString)
        let editText = try XCTUnwrap(edited["text"] as? String)
        XCTAssertTrue(editText.contains(id1.uuidString), "CLI stdout must keep item ID: \(editText)")
        XCTAssertTrue(editText.contains(d1.id.uuidString), "CLI stdout must keep handoff ID: \(editText)")

        // reorder
        let reordered = control.handle([
            "command": "queue",
            "action": "reorder",
            "tab": tab.id.uuidString,
            "order": [id2.uuidString, id1.uuidString],
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        XCTAssertEqual(reordered["order"] as? [String], [id2.uuidString, id1.uuidString])
        let reorderText = try XCTUnwrap(reordered["text"] as? String)
        XCTAssertTrue(reorderText.contains(tab.id.uuidString), "CLI reorder text must keep tab ID")
        XCTAssertTrue(reorderText.contains(id2.uuidString), "CLI reorder text must keep item IDs")

        // merge
        let merged = control.handle([
            "command": "queue",
            "action": "merge",
            "tab": tab.id.uuidString,
            "ids": [id2.uuidString, id1.uuidString],
            "text": "Combined CLI task",
            "summary": "Combined CLI task",
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        XCTAssertEqual(merged["mergedItemID"] as? String, id2.uuidString)
        XCTAssertEqual(merged["removedItemIDs"] as? [String], [id1.uuidString])
        XCTAssertEqual(merged["handoffID"] as? String, d2.id.uuidString)
        XCTAssertEqual(merged["absorbedHandoffIDs"] as? [String], [d1.id.uuidString])
        let mergeText = try XCTUnwrap(merged["text"] as? String)
        XCTAssertTrue(mergeText.contains(id2.uuidString), "CLI merge text must keep merged item ID")
        XCTAssertTrue(mergeText.contains(d2.id.uuidString), "CLI merge text must keep handoff ID")

        // remove
        let removed = control.handle([
            "command": "queue",
            "action": "remove",
            "tab": tab.id.uuidString,
            "id": id2.uuidString,
            "from": ChatSession.cantripHomeID.uuidString,
        ])
        XCTAssertEqual(removed["removedItemID"] as? String, id2.uuidString)
        let removeText = try XCTUnwrap(removed["text"] as? String)
        XCTAssertTrue(removeText.contains(id2.uuidString), "CLI remove text must keep removed item ID")
    }

    func testConcisePreviewAndReorderEdgeCases() async throws {
        let nestedBoilerplate = """
        (Handed off by Familiar (personal). Standalone.)

        Depends on: staging cleanup
        **Goal:** Measure shader compile time on Apple Silicon
        Context: Ignore cold cache numbers
        """
        XCTAssertEqual(
            QueueManagementService.concisePromptPreview(nestedBoilerplate),
            "Measure shader compile time on Apple Silicon"
        )

        let goalHeaderOnOwnLine = """
        (Handed off by Cantrip Home. Standalone.)
        Goal:
        Profile audio ring buffer wakeups
        Constraints: Keep latency under 5 ms
        """
        XCTAssertEqual(
            QueueManagementService.concisePromptPreview(goalHeaderOnOwnLine),
            "Profile audio ring buffer wakeups"
        )

        let boilerplateOnly = "(Handed off by Cantrip Home. Standalone.)"
        XCTAssertEqual(
            QueueManagementService.concisePromptPreview(boilerplateOnly),
            "queued item"
        )

        let (manager, tab) = try await makeIsolatedWorld(tabTitle: "BuildTab")
        for index in 1...14 {
            tab.submitRemote("Queued task number \(index)", mode: .queue)
        }
        XCTAssertEqual(tab.queued.count, 14)
        let lastID = tab.queued[13].id

        let reorderNotice = try CantripHomeQueueBlocks.apply(
            try encodeJSON([
                "action": "reorder",
                "tabID": tab.id.uuidString,
                "itemID": lastID.uuidString,
                "front": true,
            ]),
            allowed: true,
            from: ChatSession.cantripHomeID,
            manager: manager
        )
        XCTAssertTrue(reorderNotice.hasPrefix("Reordered queue in “BuildTab” (14 items):\n- #1 “Queued task number 14”\n- #2 “Queued task number 1”"), reorderNotice)
        XCTAssertTrue(reorderNotice.hasSuffix("\n- …and 2 more"), reorderNotice)
        assertNoRawUUIDs(reorderNotice)
    }
}
