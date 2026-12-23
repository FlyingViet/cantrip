import XCTest
@testable import Hermes

/// Familiar's redesign: an approved card's outcome, what the dashboard may show, and its tiles.
final class FamiliarCompanionTests: XCTestCase {
    private func approval(kind: String = "ask", prompt: String? = "Check the renters policy", taskID: String? = nil,
                          approvedAt: Date = Date(timeIntervalSince1970: 1_000)) -> FamiliarApproval {
        FamiliarApproval(id: "s1", title: "Renters renewal", summary: "Due soon", category: "finance", kind: kind,
                         prompt: prompt, taskID: taskID, approvedAt: approvedAt, edited: false, state: .queued,
                         outcome: nil, finishedAt: nil)
    }

    private typealias Turn = FamiliarApprovalOutcome.Turn

    // MARK: Outcome on the card

    func testAskApprovalStaysQueuedUntilItsPromptIsInTheChat() {
        let turns = [Turn(role: "user", text: "Something else"), Turn(role: "assistant", text: "Done.")]
        let result = FamiliarApprovalOutcome.resolve(approval(), turns: turns, streaming: false, queuedCount: 1)
        XCTAssertEqual(result.state, .queued)
        XCTAssertNil(result.outcome)
    }

    func testAskApprovalIsWorkingWhileTheReplyStreams() {
        let turns = [Turn(role: "user", text: "Check the renters policy\n"), Turn(role: "assistant", text: "Looking")]
        let result = FamiliarApprovalOutcome.resolve(approval(), turns: turns, streaming: true, queuedCount: 0)
        XCTAssertEqual(result.state, .working)
        XCTAssertNil(result.outcome)
    }

    func testAskApprovalShowsTheFinishedReplyOnTheCard() {
        let turns = [Turn(role: "user", text: "Check the renters policy"),
                     Turn(role: "assistant", text: "It renews Jan 4 for $182. Card 4111 1111 1111 1234 is on file."),
                     Turn(role: "user", text: "Thanks"), Turn(role: "assistant", text: "Anytime")]
        let result = FamiliarApprovalOutcome.resolve(approval(), turns: turns, streaming: true, queuedCount: 0)
        XCTAssertEqual(result.state, .done)
        XCTAssertEqual(result.outcome, "It renews Jan 4 for $182. Card ••••1234 is on file.")
        XCTAssertNotNil(result.finishedAt)
    }

    func testALongReplyStaysWholeOnTheCardBehindShowAll() throws {
        let reply = String(repeating: "I checked the policy and compared it with last year. ", count: 40) + "Next step: call them by Friday."
        let turns = [Turn(role: "user", text: "Check the renters policy"), Turn(role: "assistant", text: reply)]
        let outcome = try XCTUnwrap(FamiliarApprovalOutcome.resolve(approval(), turns: turns, streaming: false, queuedCount: 0).outcome)
        XCTAssertEqual(outcome, reply, "The card keeps the whole reply, ending included")
        let folded = FamiliarApprovalOutcome.folded(outcome)
        XCTAssertLessThanOrEqual(folded.count, FamiliarApprovalOutcome.foldedCharacters + 1)
        let kept = String(folded.dropLast())
        XCTAssertTrue(folded.hasSuffix("…") && reply.hasPrefix(kept + " "), "Folded text ends after a whole word")
        XCTAssertEqual(FamiliarApprovalOutcome.folded("Short reply."), "Short reply.")
    }

    func testALongRequestStillMatchesItsReply() {
        let request = String(repeating: "Compare every quote. ", count: 260) + "Done when: one is picked."
        let turns = [Turn(role: "user", text: request), Turn(role: "assistant", text: "Picked the second one.")]
        let result = FamiliarApprovalOutcome.resolve(approval(prompt: request), turns: turns, streaming: false, queuedCount: 0)
        XCTAssertEqual(result.outcome, "Picked the second one.")
    }

    func testAnEditedApprovalMatchesTheEditedPrompt() {
        var edited = approval(prompt: "Check only the price change")
        edited = FamiliarApprovalOutcome.resolve(edited, turns: [Turn(role: "user", text: "Check the renters policy"),
                                                               Turn(role: "assistant", text: "Old reply")],
                                                 streaming: false, queuedCount: 0)
        XCTAssertEqual(edited.state, .queued, "A reply to the original prompt is not this approval's outcome")
    }

    func testTaskApprovalTakesTheFirstRunAfterApproval() throws {
        let taskID = UUID()
        let old = CantripHomeTaskRun(id: UUID(), startedAt: Date(timeIntervalSince1970: 100), finishedAt: Date(timeIntervalSince1970: 200),
                                     status: "succeeded", summary: "Old run")
        let new = CantripHomeTaskRun(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_010), finishedAt: Date(timeIntervalSince1970: 1_100),
                                     status: "succeeded", summary: "Found 2 bills due this week.")
        let task = try makeTask(id: taskID, runs: [old, new])
        let result = FamiliarApprovalOutcome.resolve(approval(kind: "runTask", prompt: nil, taskID: taskID.uuidString), task: task)
        XCTAssertEqual(result.state, .done)
        XCTAssertEqual(result.outcome, "Found 2 bills due this week.")

        let failed = CantripHomeTaskRun(id: UUID(), startedAt: Date(timeIntervalSince1970: 1_010), finishedAt: Date(timeIntervalSince1970: 1_100),
                                        status: "failed", summary: "")
        let failedResult = FamiliarApprovalOutcome.resolve(approval(kind: "runTask", prompt: nil, taskID: taskID.uuidString),
                                                           task: try makeTask(id: taskID, runs: [failed]))
        XCTAssertEqual(failedResult.state, .failed)

        let waiting = FamiliarApprovalOutcome.resolve(approval(kind: "runTask", prompt: nil, taskID: taskID.uuidString),
                                                      task: try makeTask(id: taskID, runs: [old]))
        XCTAssertEqual(waiting.state, .queued, "A run from before approval is not the outcome")
    }

    func testApprovalsKeepOneCardPerSuggestionNewestFirst() {
        var list: [FamiliarApproval] = []
        for i in 0..<25 {
            var a = approval()
            a = FamiliarApproval(id: "s\(i % 22)", title: a.title, summary: a.summary, category: a.category, kind: a.kind,
                                 prompt: a.prompt, taskID: nil, approvedAt: a.approvedAt, edited: false, state: .queued,
                                 outcome: nil, finishedAt: nil)
            list = FamiliarApprovalOutcome.inserting(a, into: list)
        }
        XCTAssertEqual(list.count, FamiliarApprovalOutcome.maximumKept)
        XCTAssertEqual(list.first?.id, "s2")
        XCTAssertEqual(Set(list.map(\.id)).count, list.count)
    }

    // MARK: Redaction

    func testRedactionMasksAccountNumbersButKeepsAmountsDatesAndTimes() {
        XCTAssertEqual(FamiliarRedaction.redact("Acct 123456789 is overdrawn"), "Acct ••••6789 is overdrawn")
        XCTAssertEqual(FamiliarRedaction.redact("card 4111 1111 1111 1234."), "card ••••1234.")
        XCTAssertEqual(FamiliarRedaction.redact("Due 2026-12-23 at 10:30"), "Due 2026-12-23 at 10:30")
        XCTAssertEqual(FamiliarRedaction.redact("Pay $1,299.00 or 3000 CAD"), "Pay $1,299.00 or 3000 CAD")
        XCTAssertEqual(FamiliarRedaction.redact("Total $1200000"), "Total $1200000")
        XCTAssertEqual(FamiliarRedaction.redact("Flight UA 1234"), "Flight UA 1234")
    }

    // MARK: Dashboard

    func testDashboardIsUnavailableUntilTheMacAnswers() {
        let tiles = FamiliarDashboard.tiles(tasks: nil, error: "Couldn't read your Mac")
        XCTAssertEqual(tiles.count, 5)
        XCTAssertTrue(tiles.allSatisfy { $0.availability == .unavailable("Couldn't read your Mac") })
        XCTAssertTrue(tiles.allSatisfy { $0.headline.isEmpty }, "Nothing made up while unavailable")
    }

    func testDashboardSaysPlainlyWhenATrackerIsGoneOrEmpty() throws {
        let today = FamiliarDashboard.sources[0]
        let tiles = FamiliarDashboard.tiles(tasks: [try makeTask(id: today.id, records: [])], error: nil)
        XCTAssertEqual(tiles[0].availability, .empty("No briefing yet today."))
        XCTAssertEqual(tiles[1].availability, .unavailable("This tracker isn't on your Mac anymore."))
    }

    func testDashboardTilesComeFromRecords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = ISO8601DateFormatter().date(from: "2026-12-20T18:00:00Z")!
        let ids = FamiliarDashboard.sources.map(\.id)
        let tasks = [
            try makeTask(id: ids[0], records: [
                ["reportDate": "2026-12-19", "headline": "Old", "overallStatus": "Clear"],
                ["reportDate": "2026-12-20", "headline": "Two bills and an interview", "overallStatus": "Action needed",
                 "eventsToday": "3", "actionsDue": "2"],
            ]),
            try makeTask(id: ids[1], records: [
                ["provider": "Utility Co", "status": "Active", "amount": "84.5", "currency": "USD", "nextDueOn": "2026-12-22",
                 "paymentMethod": "Visa 4242"],
                ["provider": "Streaming", "status": "Cancelled", "nextDueOn": "2026-12-21"],
                ["provider": "Gym", "status": "Active", "nextDueOn": "2027-02-01"],
            ]),
            try makeTask(id: ids[2], records: [
                ["title": "Reply to landlord", "status": "Needs reply", "responsibility": "Me", "dueAt": "2026-12-19T17:00:00Z"],
                ["title": "Wait for quote", "status": "Waiting on them", "responsibility": "Them"],
                ["title": "Old", "status": "Done", "responsibility": "Me"],
            ]),
            try makeTask(id: ids[3], records: [
                ["company": "Acme", "stage": "Final round", "nextInterviewAt": "2026-12-21T17:00:00Z"],
                ["company": "Globex", "stage": "Rejected"],
            ]),
            try makeTask(id: ids[4], records: [
                ["route": "SFO → YYZ", "departureAt": "2026-12-27T16:00:00Z", "flightStatus": "Scheduled",
                 "confirmationCode": "ABC123"],
                ["route": "Past", "departureAt": "2026-11-01T16:00:00Z"],
            ]),
        ]
        let tiles = FamiliarDashboard.tiles(tasks: tasks, error: nil, now: now, calendar: calendar)
        XCTAssertEqual(tiles[0].headline, "Two bills and an interview")
        XCTAssertEqual(tiles[0].detail, "3 events · 2 actions due")
        XCTAssertEqual(tiles[0].tone, .attention)
        XCTAssertEqual(tiles[1].headline, "1 due in 7 days")
        XCTAssertEqual(tiles[1].detail?.hasPrefix("Utility Co · $84.50 · "), true)
        XCTAssertEqual(tiles[1].records.count, 2, "Cancelled bills are left out")
        XCTAssertEqual(tiles[2].headline, "1 need you")
        XCTAssertEqual(tiles[2].detail, "Reply to landlord")
        XCTAssertEqual(tiles[2].tone, .urgent, "Overdue and on me")
        XCTAssertEqual(tiles[3].headline, "1 in progress")
        XCTAssertEqual(tiles[3].detail?.hasPrefix("Acme · "), true)
        XCTAssertEqual(tiles[4].headline, "SFO → YYZ")
        XCTAssertEqual(tiles[4].records.count, 1, "Past trips are left out")

        let tripRows = FamiliarDashboard.rows(for: tiles[4].records[0], workspace: nil)
        XCTAssertFalse(tripRows.contains { $0.value.contains("ABC123") }, "Booking codes never show")
        let billRows = FamiliarDashboard.rows(for: tiles[1].records[0], workspace: nil)
        XCTAssertFalse(billRows.contains { $0.value.contains("4242") }, "Payment methods never show")
    }

    func testEditOnlyForPromptSuggestions() {
        XCTAssertTrue(FamiliarSuggestionWording.isEditable(.init(kind: "ask", label: "Go", prompt: "x")))
        XCTAssertFalse(FamiliarSuggestionWording.isEditable(.init(kind: "openURL", label: "Open", url: "https://example.com")))
        XCTAssertEqual(FamiliarSuggestionWording.willDo(.init(kind: "ask", label: "Go", prompt: "Compare plans")),
                       "Familiar will: Compare plans")
    }

    // MARK: Helpers

    private func makeTask(id: UUID, records: [[String: String]] = [], runs: [CantripHomeTaskRun] = []) throws -> CantripHomeTask {
        func t(_ d: Date) -> Double { d.timeIntervalSinceReferenceDate }
        let recordJSON = records.map { values -> [String: Any] in
            ["id": UUID().uuidString, "values": values, "createdAt": t(Date(timeIntervalSince1970: 0)),
             "updatedAt": t(Date(timeIntervalSince1970: 0))]
        }
        let runJSON = runs.map { run -> [String: Any] in
            ["id": run.id.uuidString, "startedAt": t(run.startedAt), "finishedAt": t(run.finishedAt),
             "status": run.status, "summary": run.summary]
        }
        let object: [String: Any] = [
            "id": id.uuidString, "title": "Tracker", "prompt": "Track", "enabled": true,
            "schedule": ["kind": "weekdays", "summary": "Every day at 7 AM", "timeZone": "America/Los_Angeles", "weekdays": [1, 2, 3, 4, 5, 6, 7], "hour": 7, "minute": 0], "hasSchedule": true,
            "createdAt": t(Date(timeIntervalSince1970: 0)), "updatedAt": t(Date(timeIntervalSince1970: 0)),
            "state": "succeeded", "runs": runJSON,
            "workspace": ["recordLabel": "Item", "icon": "list.bullet", "fields": [],
                          "list": ["titleField": "title", "subtitleFields": [], "badgeField": NSNull(), "dateField": NSNull()],
                          "detailSections": [], "records": recordJSON],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(CantripHomeTask.self, from: data)
    }

    func testPreviewDropsMarkdownAndStaysRedacted() {
        XCTAssertEqual(FamiliarRedaction.preview("**Yes, it works.** I ran `personal_status`.\n\nCard 4111111111111234."),
                       "Yes, it works. I ran personal_status. Card ••••1234.")
    }

    func testInterviewsTileCountsOpenApplicationsWhenNothingIsFurther() throws {
        let task = try makeTask(id: FamiliarDashboard.sources[3].id, records: [
            ["company": "Acme", "stage": "Applied"], ["company": "Globex", "stage": "Applied"],
            ["company": "Initech", "stage": "Rejected"],
        ])
        let tile = try XCTUnwrap(FamiliarDashboard.tiles(tasks: [task], error: nil, now: Date()).first { $0.kind == .interviews })
        XCTAssertEqual(tile.availability, .ready)
        XCTAssertEqual(tile.headline, "2 applied")
        XCTAssertEqual(tile.records.count, 2)
    }

    func testRedactionCatchesHyphenatedAndLabelledNumbers() {
        XCTAssertEqual(FamiliarRedaction.redact("Card 4111-1111-1111-1234 on file"), "Card ••••1234 on file")
        XCTAssertEqual(FamiliarRedaction.redact("Policy No.123456789"), "Policy No.••••6789")
        XCTAssertEqual(FamiliarRedaction.redact("Due 2026-12-23, lease 2026-2027"), "Due 2026-12-23, lease 2026-2027")
        XCTAssertEqual(FamiliarRedaction.redact("$1,299.00 and $1200000"), "$1,299.00 and $1200000")
    }

    func testDashboardStatusLineNamesTrackersThatNeedYou() throws {
        func tile(_ kind: FamiliarDashboardTile.Kind, _ title: String, _ headline: String,
                  _ tone: FamiliarDashboardTile.Tone) -> FamiliarDashboardTile {
            FamiliarDashboardTile(kind: kind, taskID: UUID(), title: title, symbol: "circle", headline: headline,
                                  detail: nil, tone: tone, availability: .ready, lastRunAt: nil, records: [])
        }
        let bills = tile(.bills, "Bills", "4 due in 7 days", .attention)
        let follow = tile(.followUps, "Follow-ups", "3 need you", .urgent)
        let trips = tile(.trips, "Trips", "SEA to YYZ", .calm)
        XCTAssertEqual(FamiliarDashboard.statusLine([bills, follow, trips]), "Follow-ups: 3 need you · Bills: 4 due in 7 days")
        XCTAssertEqual(FamiliarDashboard.statusLine([trips]), "1 of 1 trackers, nothing needs you")
    }

    func testApprovalsForUnpairedMacsAreForgotten() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "familiar.prune.\(UUID().uuidString)"))
        let kept = UUID(), gone = UUID()
        FamiliarApprovalStore.save([], server: kept, defaults: defaults)
        FamiliarApprovalStore.save([], server: gone, defaults: defaults)
        FamiliarApprovalStore.save([], server: nil, defaults: defaults)
        FamiliarApprovalStore.prune(keeping: [kept], defaults: defaults)
        XCTAssertNotNil(defaults.data(forKey: FamiliarApprovalStore.key(server: kept)))
        XCTAssertNil(defaults.data(forKey: FamiliarApprovalStore.key(server: gone)))
        XCTAssertNil(defaults.data(forKey: FamiliarApprovalStore.key(server: nil)))
    }
}
