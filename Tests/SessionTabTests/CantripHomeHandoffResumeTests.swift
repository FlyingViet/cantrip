import Foundation

/// A handoff whose run failed follows its tab when the work is taken up again there: the same
/// record and the same card go back to running and then show the resumed run's real outcome, with
/// the earlier failure kept as history. One that is never resumed stays failed.
extension SessionTabTests {
    @MainActor
    static func testCantripHomeHandoffResume() async throws {
        try testHandoffResumeDetection()
        try testHandoffResumeBackgroundRun()
        try await testHandoffFailedResumedCompleted()
        try await testHandoffFailedResumedFailedAgain()
        try await testHandoffNeverResumedStaysFailed()
        print("Cantrip Home handoff resume passed")
    }

    /// What counts as a resume, on plain messages.
    @MainActor
    static func testHandoffResumeDetection() throws {
        let failedAt = Date(timeIntervalSince1970: 1_800_000_000)
        func message(_ role: ChatMessage.Role, _ text: String, run: UUID, at offset: TimeInterval) -> ChatMessage {
            var message = ChatMessage(role: role, text: text)
            message.runID = run
            message.createdAt = failedAt.addingTimeInterval(offset)
            return message
        }
        let prompt = "(Handed off by Cantrip Home.)\n\nFix the rejected commit message."
        let runA = UUID(), runB = UUID()
        let base = [message(.user, prompt, run: runA, at: -600), message(.assistant, "Rewriting it.", run: runA, at: -590),
                    message(.error, "All configured backends failed.", run: runA, at: -5)]
        var failed = CantripHomeDelegation(tabID: UUID(), tabTitle: "Cantrip", summary: "Fix the commit message", prompt: prompt,
                                           createdAt: failedAt.addingTimeInterval(-600), status: .failed)
        failed.tabMessageID = base[0].id
        failed.error = "All configured backends failed."
        failed.finishedAt = failedAt
        let now = failedAt.addingTimeInterval(900)
        func resumed(_ extra: [ChatMessage], _ handoff: CantripHomeDelegation? = nil, at: Date = now) -> CantripHomeDelegation? {
            CantripHomeDelegations.resumedAfterFailure(handoff ?? failed, in: base + extra, now: at)
        }
        precondition(resumed([]) == nil, "nothing after the failure: it stays failed")

        // Continue / Try Again / Cantrip's own resume: the tab's resume message joins the handoff's span.
        let resume = message(.user, ChatSession.resumePrompt, run: runB, at: 900)
        let continued = try requireResume(resumed([resume, message(.assistant, "", run: runB, at: 901)]))
        precondition(continued.status == .running && continued.error == nil && continued.finishedAt == nil
                     && continued.runHistory?.map(\.event) == ["failed", "resumed"]
                     && continued.runHistory?.map(\.at) == [failedAt, failedAt.addingTimeInterval(900)]
                     && continued.runHistory?.first?.note == "All configured backends failed."
                     && continued.resumeMessageIDs == [resume.id] && continued.resumes == 1, "\(continued)")

        // The user's own next message in the tab continues it too, and the span follows it from then on.
        let typed = message(.user, "The limit reset, try that again.", run: runB, at: 900)
        let typedReply = message(.assistant, "Rewrote it and merged.", run: runB, at: 960)
        let byUser = try requireResume(resumed([typed, typedReply]))
        precondition(byUser.resumeMessageIDs == [typed.id]
                     && CantripHomeDelegations.handoffReplies(byUser, in: base + [typed, typedReply]).last == "Rewrote it and merged."
                     && CantripHomeDelegations.handoffReplies(failed, in: base + [typed, typedReply]) == ["Rewriting it."],
                     "the resumed run's replies belong to the handoff once it was resumed")

        // Not a resume: a message already in the tab when the failure was recorded (queued behind the
        // run), another handoff, a command, a scheduled task, one of Cantrip's notices.
        precondition(resumed([message(.user, "Also update the docs.", run: runB, at: -1),
                              message(.assistant, "Updating.", run: runB, at: 5)]) == nil,
                     "a message queued behind the failed run starts its own work")
        for other in ["(Handed off by Cantrip Home.)\n\nAnother task.", "!git status", "/compact",
                      "(Cantrip: update v2 is staged.)", ChatSession.cantripHomeScheduledTaskPrefix + "Nightly\n\nRun it."] {
            precondition(resumed([message(.user, other, run: runB, at: 900), message(.assistant, "Ok.", run: runB, at: 905)]) == nil,
                         "not this handoff's work: \(other)")
        }

        // Only failed handoffs, only for three days, and not forever.
        var stopped = failed
        stopped.status = .cancelled
        var agent = failed
        agent.isAgent = true
        var tired = failed
        tired.runHistory = (0..<CantripHomeDelegation.maximumResumes).map {
            .init(at: failedAt.addingTimeInterval(TimeInterval(-$0)), event: CantripHomeHandoffRunEvent.resumed)
        }
        precondition(resumed([resume], stopped) == nil && resumed([resume], agent) == nil && resumed([resume], tired) == nil)
        precondition(failed.awaitsResume(now: now) && failed.awaitsResume(now: failedAt.addingTimeInterval(71 * 3_600))
                     && !failed.awaitsResume(now: failedAt.addingTimeInterval(73 * 3_600)))

        // The history line: time only on the same day, the date too on another day.
        let line = try requireResume(CantripHomeHandoffRunEvent.line(continued.runHistory, now: now))
        let clock = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
        precondition(line == "Failed \(clock(failedAt)) · resumed \(clock(failedAt.addingTimeInterval(900)))", line)
        let nextDay = try requireResume(CantripHomeHandoffRunEvent.line(continued.runHistory, now: now.addingTimeInterval(2 * 86_400)))
        precondition(nextDay != line && nextDay.hasPrefix("Failed ") && CantripHomeHandoffRunEvent.line(nil, now: now) == nil, nextDay)

        // Success-only follow-up hooks were skipped at the failure; the resumed run decides them.
        var hooked = failed
        hooked.onComplete = [.init(kind: .notify)]
        hooked.onCompleteFiredAt = failedAt
        let rearmed = try requireResume(resumed([resume], hooked))
        precondition(rearmed.onCompleteFiredAt == nil)

        // An older build's saved handoff (no history) and a newer one with an event this build doesn't know both load.
        let encoded = try JSONEncoder().encode(continued)
        var legacy = try requireResume(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy["runHistory"] = nil
        let old = try JSONDecoder().decode(CantripHomeDelegation.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(old.runHistory == nil && old.resumes == 0)
        legacy["runHistory"] = [["at": 0, "event": "retriedElsewhere"]]
        let newer = try JSONDecoder().decode(CantripHomeDelegation.self, from: JSONSerialization.data(withJSONObject: legacy))
        precondition(newer.runHistory?.first?.event == "retriedElsewhere")
    }

    /// A background run that was itself handed to a tab follows its handoff back to running.
    @MainActor
    static func testHandoffResumeBackgroundRun() throws {
        var handoff = CantripHomeDelegation(tabID: UUID(), tabTitle: "Cantrip", summary: "Fix it", prompt: "p",
                                            createdAt: Date(), status: .running)
        var run = CantripHomeBackgroundRun(id: UUID(), kind: .incident, label: "Crash loop", startedAt: Date(),
                                           finishedAt: Date(), status: "failed", summary: "The tab's run failed.")
        run.route = .tab
        run.handoffs = [handoff]
        run.followResumedHandoff()
        precondition(run.status == "failed", "a handoff that was never resumed leaves the run as it ended")
        handoff.runHistory = [.init(at: Date(), event: CantripHomeHandoffRunEvent.failed),
                              .init(at: Date(), event: CantripHomeHandoffRunEvent.resumed)]
        run.handoffs = [handoff]
        run.followResumedHandoff()
        precondition(run.status == "running" && run.finishedAt == nil && run.summary.isEmpty, "\(run)")
        run.status = "failed"
        handoff.status = .completed
        handoff.result = "Fixed."
        handoff.finishedAt = Date()
        run.handoffs = [handoff]
        run.followResumedHandoff()
        precondition(run.status == "succeeded" && run.summary == "Fixed." && run.finishedAt == handoff.finishedAt, "\(run)")
    }

    /// (1) failed → the tab resumes it → running → completed, checked against Done when like a first
    /// run. One record and one card throughout; `cantrip handoffs --days 1` shows the resumed state.
    @MainActor
    static func testHandoffFailedResumedCompleted() async throws {
        let fixture = try DoneWhenFixture()
        defer { fixture.close() }
        fixture.verdicts = [.init(met: true, evidence: ["The commit message was rewritten and the child merged."])]
        let handoff = try fixture.handOff("Fix the rejected commit message and merge it")
        // Worded so the fixture backend isn't marked as limited or down for the tests that follow.
        let error = "Every configured backend gave up:\n1. Claude Code · opus: stopped answering\n"
            + "2. Antigravity · Claude Opus 5.5 (High): the request was dropped."
        try await failTab(fixture, error)
        fixture.delegations.refresh()
        let failed = try requireResume(fixture.current(handoff))
        try step("failed", fixture, handoff)
        precondition(failed.status == .failed && failed.error?.hasPrefix("Every configured backend gave up") == true
                     && failed.runHistory == nil && failed.finishedAt != nil, "\(failed)")
        let failedCard = try fixture.card(handoff)
        precondition(failedCard.state == .failed && failedCard.history == nil && failedCard.headline == "Failed in Cantrip")

        // Continue on the failed run (what Try Again and Cantrip's own resume do too).
        try await resumeTab(fixture)
        fixture.delegations.refresh()
        let running = try requireResume(fixture.current(handoff))
        try step("tab resumed → running", fixture, handoff)
        precondition(running.id == handoff.id && running.status == .running && running.error == nil && running.finishedAt == nil
                     && running.runHistory?.map(\.event) == ["failed", "resumed"]
                     && running.runHistory?.first?.at == failed.finishedAt
                     && running.runHistory?.first?.note == failed.error, "\(running)")
        let workingCard = try fixture.card(handoff)
        precondition(workingCard.state == .working && workingCard.headline == "Working in Cantrip" && workingCard.detail.isEmpty
                     && workingCard.finishedAt == nil && workingCard.history?.map(\.event) == ["failed", "resumed"]
                     && workingCard.history?.allSatisfy({ $0.note == nil && $0.messageID == nil }) == true, "\(workingCard)")
        let history = try requireResume(workingCard.historyLine)
        precondition(history.hasPrefix("Failed ") && history.contains(" · resumed ")
                     && fixture.homeChat.messages.first { $0.handoffResult?.delegationID == handoff.id }?.text
                        == "**Working in Cantrip** · Fix the rejected commit message and merge it\n\n\(history)", history)
        let cardSnapshot = workingCard.snapshot
        precondition(cardSnapshot["state"] as? String == "working"
                     && (cardSnapshot["history"] as? [[String: Any]])?.map { $0["event"] as? String } == ["failed", "resumed"]
                     && (cardSnapshot["history"] as? [[String: Any]])?.allSatisfy { $0.keys.sorted() == ["at", "event"] } == true,
                     "clients get when and what, never the tab's error text: \(cardSnapshot)")
        precondition((running.snapshot["history"] as? [[String: Any]])?.count == 2 && running.snapshot["error"] == nil)
        precondition(cards(fixture, handoff) == 1, "the resumed run updates the same card")
        precondition(fixture.delegations.homeRecentHandoffsData.contains("· running")
                     && fixture.delegations.homeRecentHandoffsData.contains("· earlier: \(history)")
                     && !fixture.delegations.homeRecentHandoffsData.contains("· failed"),
                     "Home's own list says it runs again: \(fixture.delegations.homeRecentHandoffsData)")

        // (3) `cantrip handoffs --days 1` while it runs again.
        let logURL = fixture.scratch.appendingPathComponent("handoff-log.json")
        let log = HandoffLog(url: logURL)
        let store = ChildTabStore(url: fixture.scratch.appendingPathComponent("child-tabs.json"))
        HandoffReport.sync(manager: fixture.manager, runs: [], childStore: store, log: log)
        let options = try CantripCLI.parseHandoffs(["--days", "1"])
        let report = HandoffReport.snapshot(manager: fixture.manager, days: options.days, runs: [], childStore: store, log: log)
        let text = HandoffReport.text(report)
        print("--- cantrip handoffs --days 1 (fixture, resumed and running) ---\n\(text)\n---")
        let entry = try requireResume((report["handoffs"] as? [[String: Any]])?.first { $0["id"] as? String == handoff.id.uuidString })
        precondition(entry["status"] as? String == "running" && entry["finishedAt"] is NSNull
                     && (entry["runHistory"] as? [[String: Any]])?.map { $0["event"] as? String } == ["failed", "resumed"], "\(entry)")
        let line = try requireResume(text.split(separator: "\n").first { $0.contains("Fix the rejected commit message") })
        precondition(line.contains(" running (earlier: failed ") && line.contains(", resumed ") && !line.contains(" failed ·"),
                     String(line))
        let saved = try requireResume(HandoffLog(url: logURL).records[handoff.id])
        precondition(saved.status == .running && saved.runHistory?.map(\.event) == ["failed", "resumed"]
                     && saved.runHistory?.allSatisfy({ $0.note == nil && $0.messageID == nil }) == true, "the log keeps it: \(saved)")

        // The resumed run's final reply goes through the Done when checker like a first run's.
        precondition(fixture.asked.isEmpty, "nothing was checked while it failed or ran")
        try await fixture.finishTab("Rewrote the commit message and merged the child.\n\nOutcome: merged; make check passes.")
        fixture.delegations.refresh()
        try await waitForJournalTest { fixture.current(handoff)?.doneWhenState == .met }
        let done = try requireResume(fixture.current(handoff))
        try step("completed", fixture, handoff)
        precondition(done.status == .completed && done.error == nil && done.doneWhenState == .met
                     && done.doneWhenHistory?.map(\.state) == ["met"] && done.doneWhenHistory?.first?.recheck == false
                     && done.runHistory?.map(\.event) == ["failed", "resumed"], "\(done)")
        precondition(fixture.asked.count == 1 && fixture.asked[0].replies.last?.contains("Rewrote the commit message") == true,
                     "the checker read the resumed run's reply: \(fixture.asked)")
        let doneCard = try fixture.card(handoff)
        precondition(doneCard.state == .completed && doneCard.headline == "Done in Cantrip"
                     && doneCard.detail.contains("make check passes") && doneCard.detail.contains("Checked against Done when")
                     && doneCard.historyLine?.hasPrefix("Failed ") == true && doneCard.finishedAt != nil, "\(doneCard)")
        precondition(cards(fixture, handoff) == 1 && fixture.homeChat.messages.flatMap(\.delegations).filter { $0.id == handoff.id }.count == 1,
                     "still one record and one card")
        HandoffReport.sync(manager: fixture.manager, runs: [], childStore: store, log: log)
        let after = HandoffReport.text(HandoffReport.snapshot(manager: fixture.manager, days: 1, runs: [], childStore: store, log: log))
        print("--- cantrip handoffs --days 1 (fixture, after the resumed run) ---\n\(after)\n---")
        precondition(after.contains(" completed, Done when met (earlier: failed "), after)
        // A finished handoff isn't picked up again by later work in its tab.
        fixture.tab.submitRemote("Now bump the version.", mode: .queue)
        try await fixture.finishTab("Bumped.")
        fixture.delegations.refresh()
        precondition(fixture.current(handoff) == done, "later work in the tab leaves a completed handoff alone")
    }

    /// (1b) failed → resumed → failed again, then resumed by the user's own message → completed.
    @MainActor
    static func testHandoffFailedResumedFailedAgain() async throws {
        let fixture = try DoneWhenFixture()
        defer { fixture.close() }
        fixture.verdicts = [.init(met: false, missing: "The merge isn't shown.", confidence: 0.9)]
        let handoff = try fixture.handOff("Strip the trailer")
        try await failTab(fixture, "The backend gave up mid-run.")
        fixture.delegations.refresh()
        let first = try requireResume(fixture.current(handoff))
        try step("failed", fixture, handoff)
        precondition(first.status == .failed)

        try await resumeTab(fixture)
        fixture.delegations.refresh()
        try step("tab resumed → running", fixture, handoff)
        let workingCard = try fixture.card(handoff)
        precondition(fixture.current(handoff)?.status == .running && workingCard.state == .working)

        try await failTab(fixture, "xcodebuild failed: no signing certificate.")
        fixture.delegations.refresh()
        let again = try requireResume(fixture.current(handoff))
        try step("failed again", fixture, handoff)
        precondition(again.status == .failed && again.error == "xcodebuild failed: no signing certificate."
                     && again.runHistory?.map(\.event) == ["failed", "resumed"]
                     && again.runHistory?.first?.note == "The backend gave up mid-run."
                     && (again.finishedAt ?? .distantPast) > (first.finishedAt ?? .distantFuture), "\(again)")
        let againCard = try fixture.card(handoff)
        precondition(againCard.state == .failed && againCard.detail == "xcodebuild failed: no signing certificate."
                     && againCard.history?.count == 2 && againCard.finishedAt == again.finishedAt
                     && fixture.homeChat.messages.first { $0.handoffResult?.delegationID == handoff.id }?.text
                        .hasPrefix("**Failed in Cantrip** · Strip the trailer\n\nxcodebuild failed") == true, "\(againCard)")
        precondition(fixture.asked.isEmpty && cards(fixture, handoff) == 1, "a failed run is never checked against Done when")
        // It stays failed until something resumes it again.
        fixture.delegations.refresh()
        precondition(fixture.current(handoff) == again)

        // The user's own message in the tab picks it up; the checker's "not met" is the real outcome.
        try await Task.sleep(nanoseconds: 20_000_000)
        fixture.tab.submitRemote("The limit reset. Try that again.", mode: .queue)
        try await waitForJournalTest { fixture.tab.isStreaming && fixture.tabBackend.sink != nil }
        fixture.delegations.refresh()
        try step("user continued → running", fixture, handoff)
        precondition(fixture.current(handoff)?.status == .running
                     && fixture.current(handoff)?.runHistory?.map(\.event) == ["failed", "resumed", "failed", "resumed"])
        try await fixture.finishTab("Stripped the trailer.\n\nOutcome: committed.")
        fixture.delegations.refresh()
        try await waitForJournalTest { fixture.current(handoff)?.doneWhenSendBacks == 1 || fixture.current(handoff)?.doneWhenState == .notMet }
        try step("checked: not met", fixture, handoff)
        precondition(fixture.asked.count == 1 && fixture.asked[0].replies.last?.contains("Stripped the trailer") == true,
                     "\(fixture.asked)")
        precondition(cards(fixture, handoff) == 1)
    }

    /// (2) A failed handoff that nothing resumes stays failed, whatever else its tab does.
    @MainActor
    static func testHandoffNeverResumedStaysFailed() async throws {
        let fixture = try DoneWhenFixture()
        defer { fixture.close() }
        let handoff = try fixture.handOff("Rotate the relay key")
        try await failTab(fixture, "The relay rejected the key.")
        fixture.delegations.refresh()
        let failed = try requireResume(fixture.current(handoff))
        let card = try fixture.card(handoff)
        precondition(failed.status == .failed && card.state == .failed)
        for later: TimeInterval in [60, 3_600, 86_400, 30 * 86_400] {
            fixture.delegations.refresh(now: Date().addingTimeInterval(later))
        }
        // Other work in the same tab (another handoff's request) isn't a resume of this one.
        try await Task.sleep(nanoseconds: 20_000_000)
        let other = try fixture.handOff("Update the relay docs")
        try await fixture.finishTab("Docs updated.\n\nOutcome: the change is live and its proofs pass.")
        fixture.delegations.refresh()
        try await waitForJournalTest { fixture.current(other)?.status == .completed }
        fixture.delegations.refresh()
        let still = try requireResume(fixture.current(handoff))
        try step("never resumed", fixture, handoff)
        let stillCard = try fixture.card(handoff)
        precondition(still == failed && stillCard == card && still.runHistory == nil && cards(fixture, handoff) == 1,
                     "a failure nobody resumed stays Failed: \(still)")
        let store = ChildTabStore(url: fixture.scratch.appendingPathComponent("child-tabs.json"))
        let text = HandoffReport.text(HandoffReport.snapshot(manager: fixture.manager, days: 1, runs: [], childStore: store,
                                                             log: HandoffLog(url: fixture.scratch.appendingPathComponent("log.json"))))
        precondition(text.contains(" failed · “Rotate the relay key”") && !text.contains("earlier:"), text)
    }

    // MARK: - Helpers

    /// Fails the tab's run for good: the one automatic resume after an interruption fails too.
    @MainActor
    private static func failTab(_ fixture: DoneWhenFixture, _ error: String, line: UInt = #line) async throws {
        for _ in 0..<3 {
            try await waitForJournalTest(line: line) { fixture.tabBackend.sink != nil && fixture.tab.isStreaming }
            let sink = fixture.tabBackend.sink
            fixture.tabBackend.sink = nil
            sink?(.failure(error))
            try await waitForJournalTest(line: line) { !fixture.tab.isStreaming }
            guard fixture.tab.autoResumePending else { return }
        }
        preconditionFailure("the tab kept resuming by itself at line \(line)")
    }

    /// Continue on the failed run's message, as the tab's button does.
    @MainActor
    private static func resumeTab(_ fixture: DoneWhenFixture, line: UInt = #line) async throws {
        // The resume is a moment after the failure was recorded.
        try await Task.sleep(nanoseconds: 20_000_000)
        let errorID = try requireResume(fixture.tab.messages.last { $0.role == .error }?.id, line: line)
        precondition(fixture.tab.continuableMessageIDs.contains(errorID), "the failed run offers Continue (line \(line))")
        let refusal = fixture.tab.continueFailedRun(from: errorID, includesAmbientContext: false)
        precondition(refusal == nil, "Continue was refused: \(refusal ?? "")")
        try await waitForJournalTest(line: line) { fixture.tab.isStreaming && fixture.tabBackend.sink != nil }
    }

    @MainActor
    private static func cards(_ fixture: DoneWhenFixture, _ handoff: CantripHomeDelegation) -> Int {
        fixture.homeChat.messages.filter { $0.handoffResult?.delegationID == handoff.id }.count
    }

    /// One line per step for the test log: the record's status and history, and the card's.
    @MainActor
    private static func step(_ name: String, _ fixture: DoneWhenFixture, _ handoff: CantripHomeDelegation) throws {
        let record = try requireResume(fixture.current(handoff))
        let card = try fixture.card(handoff)
        let history = record.runHistory?.map(\.event).joined(separator: " → ") ?? "none"
        let check = CantripHomeDoneWhen.label(record.doneWhenState, waiting: record.doneWhenWaiting).map { ", Done when \($0)" } ?? ""
        print("STEP \(name): record status=\(record.status.rawValue)\(check), history=[\(history)]"
              + " | card state=\(card.state.rawValue), headline=“\(card.headline)”, history line=“\(card.historyLine ?? "")”")
    }

    private static func requireResume<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
