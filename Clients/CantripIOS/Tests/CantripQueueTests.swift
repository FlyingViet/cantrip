import XCTest
@testable import Hermes

final class CantripQueueTests: XCTestCase {
    private func session(queue: String?, count: Int) throws -> CantripRemoteSession {
        let queueField = queue.map { #","queued":\#($0)"# } ?? ""
        return try JSONDecoder().decode(
            CantripRemoteSession.self,
            from: Data(
                #"""
                {"id":"session-a","title":"Chat","workdir":"/tmp",
                 "isStreaming":true,"canResume":false,"councilMode":false,
                 "queuedCount":\#(count),"messages":[]\#(queueField)}
                """#.utf8
            )
        )
    }

    func testQueuePreservesOrderIdentityAndFullText() throws {
        let decoded = try session(
            queue: #"""
            [{"id":"second-id","text":"First prompt\nwith details"},
             {"id":"first-id","text":"Next prompt"}]
            """#,
            count: 2
        )
        XCTAssertEqual(decoded.queuedCount, 2)
        XCTAssertEqual(decoded.queued?.map(\.id), ["second-id", "first-id"])
        XCTAssertEqual(decoded.queued?.first?.text, "First prompt\nwith details")
        XCTAssertTrue(decoded.transcript.isEmpty, "Queued prompts are not completed conversation turns")
    }

    func testLegacyHostCountIsNotMistakenForAnEmptyQueue() throws {
        let decoded = try session(queue: nil, count: 3)
        XCTAssertEqual(decoded.queuedCount, 3)
        XCTAssertNil(decoded.queued, "Missing details must show the host-update message")
    }

    func testEmptyQueueIsDistinctFromUnsupportedHost() throws {
        let decoded = try session(queue: "[]", count: 0)
        XCTAssertEqual(decoded.queued, [])
    }

    func testQueueChangesInvalidateSessionEvenWhenTranscriptDoesNotChange() throws {
        let first = try session(queue: #"[{"id":"a","text":"First"}]"#, count: 1)
        let second = try session(queue: #"[{"id":"b","text":"Second"}]"#, count: 1)
        let drained = try session(queue: "[]", count: 0)
        XCTAssertEqual(first.transcript, second.transcript)
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(second, drained)
    }

    func testRepeatedPromptsHaveSeparateQueueIdentities() throws {
        let decoded = try session(
            queue: #"[{"id":"a","text":"Continue"},{"id":"b","text":"Continue"}]"#,
            count: 2
        )
        XCTAssertEqual(decoded.queued?.count, 2)
        XCTAssertNotEqual(decoded.queued?.first?.id, decoded.queued?.last?.id)
    }

    func testMalformedQueueIsNotSilentlyDropped() {
        XCTAssertThrowsError(try session(queue: #"[{"id":"a"}]"#, count: 1))
    }

    func testAutoIsDefaultOptionAndLegacyHostHasNoCapability() throws {
        XCTAssertEqual(CantripDeliveryMode.allCases.first, .auto)
        let legacy = try session(queue: "[]", count: 0)
        XCTAssertNil(legacy.supportsAutoDelivery)
        XCTAssertNil(legacy.deliveryStatus)
        XCTAssertNil(legacy.supportsQueueRemoval)
        XCTAssertNil(legacy.supportsQueueSendNow, "Older hosts must not offer Send now")
    }

    func testSendNowCapabilityDecodesNextToQueueRemoval() throws {
        let data = Data(#"""
        {"id":"session-a","title":"Chat","workdir":"/tmp","isStreaming":true,
         "canResume":false,"councilMode":false,"queuedCount":2,"messages":[],
         "queued":[{"id":"a","text":"First"},{"id":"b","text":"Second"}],
         "supportsQueueRemoval":true,"supportsQueueSendNow":true}
        """#.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.supportsQueueSendNow, true)
        XCTAssertEqual(decoded.supportsQueueRemoval, true)
        XCTAssertEqual(decoded.queued?.map(\.id), ["a", "b"])
    }

    func testSendNowCapabilityIsIndependentOfQueueRemoval() throws {
        let data = Data(#"""
        {"id":"session-a","title":"Chat","workdir":"/tmp","isStreaming":false,
         "canResume":false,"councilMode":false,"queuedCount":0,"messages":[],
         "supportsQueueRemoval":true,"supportsQueueSendNow":false}
        """#.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.supportsQueueSendNow, false)
        XCTAssertEqual(decoded.supportsQueueRemoval, true)
    }

    func testRoutingFeedbackDecodesWithoutChangingTheTranscript() throws {
        let data = Data(#"""
        {"id":"session-a","title":"Chat","workdir":"/tmp","isStreaming":true,
         "canResume":false,"councilMode":false,"queuedCount":1,"messages":[],
         "supportsAutoDelivery":true,"deliveryStatus":"Queued: this is a follow-up task.",
         "supportsQueueRemoval":true}
        """#.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.supportsAutoDelivery, true)
        XCTAssertEqual(decoded.deliveryStatus, "Queued: this is a follow-up task.")
        XCTAssertEqual(decoded.supportsQueueRemoval, true)
        XCTAssertTrue(decoded.transcript.isEmpty)
    }

    func testActiveWaitQueueHoldMetadataDecodesCleanly() throws {
        let legacy = try session(queue: "[]", count: 0)
        XCTAssertNil(legacy.queueHoldReason)
        XCTAssertNil(legacy.activeWaitCount)

        let data = Data(#"""
        {"id":"session-w","title":"Build","workdir":"/tmp","isStreaming":false,
         "canResume":false,"councilMode":false,"queuedCount":1,"messages":[],
         "queued":[{"id":"q1","text":"Analyze results"}],
         "deliveryStatus":"Waiting for “Wait for benchmark” to finish before starting queued work.",
         "queueHoldReason":"waiting on “Wait for benchmark”",
         "activeWaitCount":1}
        """#.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.queueHoldReason, "waiting on “Wait for benchmark”")
        XCTAssertEqual(decoded.activeWaitCount, 1)
        XCTAssertEqual(decoded.deliveryStatus, "Waiting for “Wait for benchmark” to finish before starting queued work.")
    }

    func testEnrichedQueueMetadataDecodesCleanly() throws {
        let data = Data(#"""
        {"id":"session-rich","title":"Build","workdir":"/tmp","isStreaming":true,
         "canResume":false,"councilMode":false,"queuedCount":2,"messages":[],
         "supportsQueuePauseControl":true,
         "activeWaitTitles":["Wait for CI build","Wait for laptop wake"],
         "childMergeHold":false,
         "queueHeldByFailedRun":false,
         "currentTaskSummary":"Finishing release build checks",
         "queued":[
           {"id":"q1","text":"(Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)\n\nGoal: Upgrade queue UI across all clients\n\nDepends on: Active CI build",
            "handoffSummary":"Upgrade queue UI across all clients",
            "dependsOn":["Active CI build"],
            "mergedCount":2,
            "batchedWithCount":3,
            "plan":{"kind":"fork","title":"Upgrade queue UI","reason":"Independent UI work"}},
           {"id":"q2","text":"Scheduled wait finished: Build succeeded","isWaitNotice":true,"waitNoticeTitle":"CI build wait"}
         ]}
        """#.utf8)
        let decoded = try JSONDecoder().decode(CantripRemoteSession.self, from: data)
        XCTAssertEqual(decoded.supportsQueuePauseControl, true)
        XCTAssertEqual(decoded.activeWaitTitles, ["Wait for CI build", "Wait for laptop wake"])
        XCTAssertEqual(decoded.currentTaskSummary, "Finishing release build checks")
        XCTAssertEqual(decoded.queued?.first?.dependsOn, ["Active CI build"])
        XCTAssertEqual(decoded.queued?.first?.mergedCount, 2)
        XCTAssertEqual(decoded.queued?.first?.batchedWithCount, 3)
        XCTAssertEqual(decoded.queued?.last?.isWaitNotice, true)
        XCTAssertEqual(decoded.queued?.last?.waitNoticeTitle, "CI build wait")
    }

    func testQueueItemSummaryStripsHandoffBoilerplateAndRespectsTitlePriority() throws {
        let handoff = CantripRemoteQueuedPrompt(
            id: "h1",
            text: """
            (Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)

            Goal: Redesign the Queue sheet for mobile scannability.

            Context:
            - Current list shows raw prompt text.

            Depends on: Host queue endpoints
            """,
            handoffSummary: "Redesign the Queue sheet"
        )
        let summary = CantripQueueItemSummary.make(for: handoff)
        XCTAssertEqual(summary.title, "Redesign the Queue sheet")
        XCTAssertTrue(summary.isHandoff)
        XCTAssertEqual(summary.dependsOn, ["Host queue endpoints"])
        XCTAssertFalse(summary.excerpt?.contains("Handed off by Cantrip Home") ?? false)

        let waitNotice = CantripRemoteQueuedPrompt(
            id: "w1",
            text: "A scheduled wait finished (exit 0).",
            isWaitNotice: true,
            waitNoticeTitle: "Wait for simulator build"
        )
        XCTAssertEqual(CantripQueueItemSummary.make(for: waitNotice).title, "Wait for simulator build")

        let plain = CantripRemoteQueuedPrompt(
            id: "p1",
            text: "# Fix audio latency\nCheck buffer size in render loop."
        )
        let plainSummary = CantripQueueItemSummary.make(for: plain)
        XCTAssertEqual(plainSummary.title, "Fix audio latency")
        XCTAssertEqual(plainSummary.excerpt, "Check buffer size in render loop.")
    }

    func testQueueItemPillsCapAtThreeAndRespectForkEligibility() throws {
        let heavy = CantripRemoteQueuedPrompt(
            id: "q1",
            text: "Goal: Consolidate docs",
            plan: CantripRemoteQueuePlan(kind: .fork, reason: "Independent", title: "Consolidate docs"),
            dependsOn: ["CI run", "Schema migration"],
            mergedCount: 2,
            batchedWithCount: 3
        )
        let heavySummary = CantripQueueItemSummary.make(for: heavy)
        let (visible, overflow) = heavySummary.pills(
            for: heavy,
            index: 0,
            isPaused: true,
            activeWaitHold: true,
            childMergeHold: false
        )
        XCTAssertEqual(visible.count, 3, "At most 3 semantic pills should be visible per row")
        XCTAssertGreaterThan(overflow, 0, "Remaining pills collapse into +N overflow")
        XCTAssertEqual(visible.first?.label, "Paused")

        // Fork eligibility hides child-tab option for wait notices, blocked items, or unavailable hosts.
        let waitPrompt = CantripRemoteQueuedPrompt(id: "w1", text: "Wait done", isWaitNotice: true)
        XCTAssertFalse(CantripQueueItemSummary.isForkEligible(
            prompt: waitPrompt, summary: CantripQueueItemSummary.make(for: waitPrompt),
            supportsChildTabs: true, unavailableReason: nil
        ))
        let blockedPrompt = CantripRemoteQueuedPrompt(id: "b1", text: "After CI", dependsOn: ["CI"])
        XCTAssertFalse(CantripQueueItemSummary.isForkEligible(
            prompt: blockedPrompt, summary: CantripQueueItemSummary.make(for: blockedPrompt),
            supportsChildTabs: true, unavailableReason: nil
        ))
        let freePrompt = CantripRemoteQueuedPrompt(id: "f1", text: "Refactor widget")
        let freeSummary = CantripQueueItemSummary.make(for: freePrompt)
        XCTAssertTrue(CantripQueueItemSummary.isForkEligible(
            prompt: freePrompt, summary: freeSummary,
            supportsChildTabs: true, unavailableReason: nil
        ))
        XCTAssertFalse(CantripQueueItemSummary.isForkEligible(
            prompt: freePrompt, summary: freeSummary,
            supportsChildTabs: true, unavailableReason: "Not a git repo"
        ))
    }

    func testQueueBannerCoversHoldPausedAndStreamingStates() throws {
        let decode: (String) throws -> CantripRemoteSession = { json in
            try JSONDecoder().decode(CantripRemoteSession.self, from: Data(json.utf8))
        }
        let streaming = try decode(#"""
        {"id":"s1","title":"App","workdir":"/tmp","isStreaming":true,"canResume":false,"councilMode":false,
         "queuedCount":2,"messages":[],"supportsQueuePauseControl":true,"currentTaskSummary":"Running unit tests"}
        """#)
        let streamingBanner = CantripQueueBanner.make(for: streaming)
        XCTAssertEqual(streamingBanner?.title, "Current task running")
        XCTAssertEqual(streamingBanner?.action, .pause)
        XCTAssertEqual(streamingBanner?.subtitle, "Running unit tests")

        let waitHeld = try decode(#"""
        {"id":"s2","title":"App","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,
         "queuedCount":2,"messages":[],"supportsQueuePauseControl":true,
         "activeWaitCount":2,"activeWaitTitles":["Wait for CI","Wait for deploy"],
         "queueHoldReason":"waiting on 2 active waits"}
        """#)
        let waitBanner = CantripQueueBanner.make(for: waitHeld)
        XCTAssertEqual(waitBanner?.title, "Waiting on 2 active waits")
        XCTAssertEqual(waitBanner?.waitTitles, ["Wait for CI", "Wait for deploy"])
        XCTAssertEqual(waitBanner?.action, .pause)

        let failedHold = try decode(#"""
        {"id":"s3","title":"App","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,
         "queuedCount":1,"messages":[],"queueHeldByFailedRun":true}
        """#)
        let failedBanner = CantripQueueBanner.make(for: failedHold)
        XCTAssertEqual(failedBanner?.title, "Queue stopped after an error")
        XCTAssertNil(failedBanner?.action)

        let paused = try decode(#"""
        {"id":"s4","title":"App","workdir":"/tmp","isStreaming":false,"canResume":false,"councilMode":false,
         "queuedCount":1,"messages":[],"queuePaused":true}
        """#)
        let pausedBanner = CantripQueueBanner.make(for: paused)
        XCTAssertEqual(pausedBanner?.title, "Queue paused")
        XCTAssertEqual(pausedBanner?.action, .resume)
    }

    func testQueueOrderHelpersPreserveQueueOrderOnMergeAndReconcileOptimisticOrder() {
        let items = [
            CantripRemoteQueuedPrompt(id: "a", text: "One"),
            CantripRemoteQueuedPrompt(id: "b", text: "Two"),
            CantripRemoteQueuedPrompt(id: "c", text: "Three"),
        ]
        // Selection order ["c", "a"] must emit queue order ["a", "c"].
        XCTAssertEqual(CantripQueueOrder.orderedMergeIDs(selected: ["c", "a"], in: items), ["a", "c"])
        XCTAssertEqual(CantripQueueOrder.movedToEdge(id: "c", toTop: true, in: items), ["c", "a", "b"])
        XCTAssertEqual(CantripQueueOrder.movedToEdge(id: "a", toTop: false, in: items), ["b", "c", "a"])
        XCTAssertEqual(CantripQueueOrder.applyingOptimisticOrder(["b", "c", "a"], to: items).map(\.id), ["b", "c", "a"])
        // Incoming new item "d" is preserved after known optimistic order without dropping it.
        let withNew = items + [CantripRemoteQueuedPrompt(id: "d", text: "Four")]
        XCTAssertEqual(CantripQueueOrder.applyingOptimisticOrder(["b", "c", "a"], to: withNew).map(\.id), ["b", "c", "a", "d"])
    }
}
