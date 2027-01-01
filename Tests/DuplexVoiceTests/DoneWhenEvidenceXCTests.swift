import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Verdicts the Done when checker's quote check threw away on 2026-12-22, with names and IDs
/// replaced: a quote copied without its backticks is evidence, a stitched or reworded one is asked
/// for once more, and an altered or invented one never counts. A check that fails is recorded as
/// that, apart from work without proof. Real input builder, router, parser and handoff record;
/// only the router CLI is a script.
@MainActor
final class DoneWhenEvidenceXCTests: XCTestCase {
    private typealias Check = CantripHomeDoneWhen
    private var directory: URL!

    override func setUp() async throws {
        try await super.setUp()
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("evidence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    // MARK: Fixtures

    /// Rejected although the reply says exactly this: the reply has backticks, the quote doesn't.
    private static let unformatted: [(reply: String, quote: String)] = [
        ("2. Met. `testCleanupKeepsAFolderASnapshotPointsIntoAndRemovesAnUnusedOne` passed with the fix (0.319 s) and failed without it (0.274 s), because the folder in use was removed too.",
         "testCleanupKeepsAFolderASnapshotPointsIntoAndRemovesAnUnusedOne passed with the fix (0.319 s) and failed without it (0.274 s)"),
        ("1. **Version:** `BuildIdentity` in the installed app read `v1.1.18` before and `v1.1.39` after. The installed signature verified.",
         "BuildIdentity in the installed app read v1.1.18 before and v1.1.39 after."),
        ("2. **UI test:** `testLiveShowsThePendingCardWithoutScrollingTheChat` passed on iPhone (14.224 seconds), iPad (15.550) and Duo (14.759). These runs were before the rebase.",
         "\"testLiveShowsThePendingCardWithoutScrollingTheChat passed on iPhone (14.224 seconds), iPad (15.550) and Duo (14.759)"),
    ]

    /// Rejected because the quote joins lines or rewords one; `exact` is what the reply does say.
    private static let stitched: [(reply: String, quote: String, exact: String)] = [
        ("   - Check: `DevicesXCTests.testATurnOnASecondDeviceStreamsTheSame`\n   - Result: `passed (2.688 seconds)`, with \"20 local and 14 remote frames, equal=true\".\n1. Turn on a second device: met. `testATurnOnASecondDeviceStreamsTheSame` passed (2.688 s), equal=true.",
         "testATurnOnASecondDeviceStreamsTheSame passed (2.688 seconds), with \"equal=true\"",
         "testATurnOnASecondDeviceStreamsTheSame passed (2.688 s), equal=true."),
        ("Option (a) is safer because its worst case is a run that stays red.",
         "Option (a) is said to be safer because \"its worst case is a run that stays red\"",
         "Option (a) is safer because its worst case is a run that stays red."),
        ("Evidence: `BackgroundXCTests`, 7 of 7 pass.\n\n| Message | Before | After |\n|---|---|---|\n| Second message, one task changed | 7,808 | 1,584–1,617 across runs |\n| First message after compaction | 7,795 | 7,795 (full) |",
         "BackgroundXCTests, 7 of 7 pass; second message 7,808 → 1,584–1,617 characters, first message after compaction 7,795",
         "Second message, one task changed 7,808 1,584-1,617 across runs"),
    ]

    /// The match as it was before the fix (45bc46d9), the negative control for every case here.
    private static func groundedBefore(_ quote: String, in replies: [String]) -> Bool {
        func normalized(_ text: String) -> String {
            var text = text.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "")
            for (from, to) in [("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{201C}", "\""), ("\u{201D}", "\"")] {
                text = text.replacingOccurrences(of: from, with: to)
            }
            return text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        let haystacks = replies.map(normalized)
        let separators = CharacterSet(charactersIn: "\"\u{201C}\u{201D},;\u{2192}\u{2026}")
        let clauses = quote.replacingOccurrences(of: "...", with: "\u{2026}")
            .components(separatedBy: separators)
            .map { normalized($0).trimmingCharacters(in: CharacterSet(charactersIn: " .:-()")) }
            .filter { $0.count >= 6 }
        let found = clauses.filter { clause in haystacks.contains { $0.contains(clause) } }
        let total = clauses.reduce(0) { $0 + $1.count }
        guard total > 0, let longest = found.map(\.count).max(), longest >= 12 else { return false }
        return Double(found.reduce(0) { $0 + $1.count }) >= 0.6 * Double(total)
    }

    private func input(_ reply: String) throws -> Check.Input {
        try XCTUnwrap(Check.input(doneWhen: "The change is proved.", goal: nil, replies: [reply]))
    }

    private func answer(_ quotes: [String], met: Bool = true) throws -> String {
        var verdict: [String: Any] = ["met": met, "confidence": 0.9, "evidence": quotes]
        if !met { (verdict["issue"], verdict["missing"]) = ("missingEvidence", "No boundary check is shown.") }
        return String(decoding: try JSONSerialization.data(withJSONObject: verdict, options: .withoutEscapingSlashes), as: UTF8.self)
    }

    /// A Claude Code router that gives `answers` in turn (the last one again after that) and keeps
    /// what each call was sent in "NAME-N".
    private func router(_ name: String, _ answers: [String]) throws -> MessageRouter.Provider {
        for (index, answer) in answers.enumerated() {
            try answer.write(to: directory.appendingPathComponent("\(name)-answer-\(index + 1)"), atomically: true, encoding: .utf8)
        }
        let base = directory.appendingPathComponent(name).path
        let body = """
        #!/bin/sh
        n=$(( $(cat '\(base)-count' 2>/dev/null || echo 0) + 1 ))
        echo $n > '\(base)-count'
        printf '%s\\n' "$@" > '\(base)-'$n
        [ $n -gt \(answers.count) ] && n=\(answers.count)
        cat '\(base)-answer-'$n
        """
        try body.write(toFile: base, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base)
        return .claude(command: base)
    }

    private func calls(_ name: String) -> Int {
        let text = try? String(contentsOf: directory.appendingPathComponent(name + "-count"), encoding: .utf8)
        return text.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    // MARK: Genuine quotes

    func testRejectedVerdictsWithUnformattedQuotesAreAccepted() async throws {
        for (index, fixture) in Self.unformatted.enumerated() {
            XCTAssertFalse(Self.groundedBefore(fixture.quote, in: [fixture.reply]), "rejected before the fix: \(fixture.quote)")
            let name = "plain\(index)"
            let verdict = try await Check.check(input(fixture.reply), router(name, [answer([fixture.quote])]))
            XCTAssertEqual(Check.outcome(of: verdict, sendBacks: 0), .met)
            XCTAssertEqual(calls(name), 1, "no second call")
        }
    }

    /// The checker is asked once more, told which quote isn't in the replies.
    func testAStitchedQuoteIsAskedForOnceMore() async throws {
        for (index, fixture) in Self.stitched.enumerated() {
            XCTAssertFalse(Self.groundedBefore(fixture.quote, in: [fixture.reply]))
            XCTAssertFalse(Check.grounded(fixture.quote, in: [fixture.reply]), "still not evidence: \(fixture.quote)")
            let name = "again\(index)"
            let verdict = try await Check.check(input(fixture.reply), router(name, [answer([fixture.quote]), answer([fixture.exact])]))
            XCTAssertEqual(verdict.evidence, [fixture.exact])
            XCTAssertEqual(Check.outcome(of: verdict, sendBacks: 0), .met)
            XCTAssertEqual(calls(name), 2)
            let first = try String(contentsOf: directory.appendingPathComponent(name + "-1"), encoding: .utf8)
            let second = try String(contentsOf: directory.appendingPathComponent(name + "-2"), encoding: .utf8)
            XCTAssertFalse(first.contains("rejectedQuotes"))
            XCTAssertTrue(second.contains("rejectedQuotes"))
            XCTAssertTrue(second.contains(Check.retryInstructions.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        // The second answer is a judgement of its own: it may find the proof missing.
        let fixture = Self.stitched[0]
        let verdict = try await Check.check(input(fixture.reply), router("changed", [answer([fixture.quote]), answer([], met: false)]))
        guard case .sendBack = Check.outcome(of: verdict, sendBacks: 0) else { return XCTFail("\(verdict)") }
    }

    // MARK: Contradictory verdicts

    private func verdict(issue: String?, waitingFor: String, missing: String) throws -> String {
        var verdict: [String: Any] = ["met": false, "confidence": 0.9, "evidence": [String](), "missing": missing,
                                      "waitingFor": waitingFor, "needsUser": waitingFor == "user"]
        verdict["issue"] = issue
        return String(decoding: try JSONSerialization.data(withJSONObject: verdict), as: UTF8.self)
    }

    /// "Missing proof" and "waiting" at once was filed as undecided, so the tab never heard what it
    /// owed. It's asked once more, and either answer then counts.
    func testAContradictoryVerdictIsAskedForOnceMore() async throws {
        let reply = "Fixed the queue. The new build isn't installed yet."
        let both = try verdict(issue: "missingEvidence", waitingFor: "install", missing: "No failing run is shown, and it isn't installed.")
        let owed = try await Check.check(input(reply), router("owed", [both, verdict(issue: "missingEvidence", waitingFor: "",
                                                                                     missing: "No failing run is shown.")]))
        XCTAssertEqual(Check.outcome(of: owed, sendBacks: 0), .sendBack("Missing evidence: No failing run is shown."))
        let waits = try await Check.check(input(reply), router("waits", [both, verdict(issue: nil, waitingFor: "install",
                                                                                       missing: "It isn't installed.")]))
        XCTAssertEqual(Check.outcome(of: waits, sendBacks: 0), .waiting(.install, "It isn't installed."))
        for name in ["owed", "waits"] {
            XCTAssertEqual(calls(name), 2)
            let first = try String(contentsOf: directory.appendingPathComponent(name + "-1"), encoding: .utf8)
            let second = try String(contentsOf: directory.appendingPathComponent(name + "-2"), encoding: .utf8)
            let added = Check.contradictionInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertFalse(first.contains(added))
            XCTAssertTrue(second.contains(added))
            XCTAssertFalse(second.contains("rejectedQuotes"), "its quotes weren't the problem")
        }
    }

    /// One that stays contradictory is undecided as before, after one more call for the whole check;
    /// asking again never turns it into a pass.
    func testAVerdictThatStaysContradictoryIsStillUnchecked() async throws {
        let both = try verdict(issue: "missingEvidence", waitingFor: "user", missing: "No failing run is shown.")
        let verdict = try await Check.check(input("Fixed the queue."), .chain([router("staysA", [both]), router("staysB", [both])]))
        guard case .unchecked(let note) = Check.outcome(of: verdict, sendBacks: 0) else { return XCTFail("\(verdict)") }
        XCTAssertTrue(note.hasPrefix("Conflicting check and waiting states"), note)
        XCTAssertEqual(calls("staysA"), 2)
        XCTAssertEqual(calls("staysB"), 0)
    }

    // MARK: Invented and altered quotes

    func testAnInventedQuoteIsRefusedAfterOneMoreCall() async throws {
        let reply = Self.unformatted[0].reply
        let invented = try answer(["Launched the game and reached the title screen at 60 FPS"])
        do {
            // Both routers invent: one extra call for the whole check, not one per router.
            _ = try await Check.check(input(reply), .chain([router("inventsA", [invented]), router("inventsB", [invented])]))
            XCTFail("Invented evidence never counts")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("quoted evidence isn't in the replies"), error.localizedDescription)
        }
        XCTAssertEqual(calls("inventsA"), 2)
        XCTAssertEqual(calls("inventsB"), 1)
        // An answer that isn't a verdict at all isn't asked for again.
        _ = try? await Check.check(input(reply), router("prose", ["I think it is done."]))
        XCTAssertEqual(calls("prose"), 1)
    }

    /// Every digit of every genuine quote, changed one at a time, and every way to cut a number short.
    func testAnyChangedDigitIsRefused() {
        var tried = 0
        for (reply, quote) in Self.unformatted + Self.stitched.map({ ($0.reply, $0.exact) }) {
            XCTAssertTrue(Check.grounded(quote, in: [reply]), quote)
            for index in quote.indices where quote[index].isNumber {
                let digit = quote[index].wholeNumberValue ?? 0
                for changed in ["\((digit + 1) % 10)", "\(digit)\(digit)", ""] {
                    var altered = quote
                    altered.replaceSubrange(index...index, with: changed)
                    tried += 1
                    XCTAssertFalse(Check.grounded(altered, in: [reply]), "\(altered) isn't in: \(reply)")
                }
            }
        }
        XCTAssertGreaterThan(tried, 100)
    }

    func testAlteredFactsAreRefused() {
        let reply = """
        Outcome: The queue keeps its order.
        1. Met. `QueueXCTests.testEmptyKey` failed before the fix, and passes now (0.012 s), 12 of 12 runs.
        2. `make check passed (0 issues in 3392 ms)`; the limit is -5 ms and coverage is 80%.
        3. Commits `2997b586`, `abf24b81` are on origin/main. The gate did not pass on `8485d612`.
        """
        for quote in ["QueueXCTests.testEmptyKey failed before the fix, and passes now (0.012 s)",
                      "make check passed (0 issues in 3392 ms)", "Commits 2997b586, abf24b81 are on origin/main.",
                      "Commit list: \"Commits 2997b586, abf24b81 are on origin/main\"",
                      "the limit is -5 ms and coverage is 80%"] {
            XCTAssertTrue(Check.grounded(quote, in: [reply]), quote)
        }
        let altered = [
            "Commits 2997b586, abf24b82 are on origin/main.",                    // another commit
            "Commits 2997b58, abf24b81 are on origin/main.",                     // a cut one
            "Commits 2997b586, abf24b81, 8485d612 are on origin/main.",          // one from another sentence
            "make check passed (0 issues in 3392 ms), 14 of 14 runs",            // a number added
            "make check passed (0 issues in 3392 ms), 12 of 12 runs",            // a true number, moved
            "QueueXCTests.testEmptyKey failed before the fix, and passes now (0.012 s), 2 of 12 runs",
            "the limit is 5 ms and coverage is 80%", "the limit is -5 ms and coverage is 80",
            "The gate did pass on 8485d612", "The gate passed: \"did not pass on 8485d612\"",
            "QueueXCTests.testEmptyKey passes now (0.012 s), 12 of 12 runs, failed before the fix",
            "14 of 14 runs: \"QueueXCTests.testEmptyKey failed before the fix\"",  // a number in a label
            "The gate and the Windows suite are fine, make check passed (0 issues in 3392 ms)",
        ]
        for quote in altered { XCTAssertFalse(Check.grounded(quote, in: [reply]), quote) }
        XCTAssertTrue(altered.contains { Self.groundedBefore($0, in: [reply]) }, "the old match let some of these through")
    }

    // MARK: Recording

    private final class TabBackend: Backend {
        let kind: BackendKind = .copilot
        var sink: ((BackendEvent) -> Void)?
        func isAvailable() -> Bool { true }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) { sink = onEvent }
        func cancel() { sink = nil }
        func reset() {}
    }

    /// A handoff whose tab finished with `reply`, checked by `provider` through the real turn-end path.
    private func finished(reply: String, checkedBy provider: MessageRouter.Provider) async throws -> (CantripHomeDelegation, HarnessTelemetryRecord, String) {
        func session(_ id: UUID = UUID(), _ backend: TabBackend = TabBackend()) -> ChatSession {
            let made = ChatSession(id: id, copilotBackend: backend, backendOverrides:
                Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
            made.messages = []
            return made
        }
        let home = session(ChatSession.cantripHomeID), tab = session()
        let manager = SessionManager(homeSession: home, familiarSession: session(ChatSession.familiarID),
                                     homeBackgroundSession: session(ChatSession.cantripHomeBackgroundID))
        manager.sessions = [tab]
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming-\(UUID()).json"))
        manager.upcoming = upcoming
        let real = Check.check
        Check.check = { input, _ in try await real(input, provider) }
        defer {
            Check.check = real
            home.cancel()
            tab.cancel()
        }
        var asked = ChatMessage(role: .user, text: "Goal: Fix the queue\n\nDone when: The change is proved.", runID: UUID())
        asked.threadID = asked.id
        var said = ChatMessage(role: .assistant, text: reply, runID: asked.runID)
        said.threadID = asked.id
        tab.messages = [asked, said]
        var handoff = CantripHomeDelegation(tabID: tab.id, tabTitle: "Queue", summary: "Fix the queue", prompt: asked.text,
                                            createdAt: Date(), anchorMessageID: nil)
        handoff.tabMessageID = asked.id
        handoff.status = .running
        handoff.doneWhenSendBacks = Check.maximumSendBacks   // a miss is reported, not sent back
        var card = ChatMessage(role: .assistant, text: "Handing off.")
        card.delegations = [handoff]
        home.messages = [card]
        let delegations = CantripHomeDelegations.shared
        delegations.attach(manager: manager)
        delegations.refresh()
        let store = HarnessTelemetryStore.shared
        let key = store.anonymizedID(handoff.id.uuidString, prefix: "handoff")
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            if let now = home.messages.flatMap(\.delegations).first(where: { $0.id == handoff.id }), !now.isActive,
               let row = store.loadRecords(since: handoff.createdAt.addingTimeInterval(-5)).last(where: { $0.handoffKey == key }) {
                return (now, row, delegations.homeRecentHandoffsData)
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw MessageRoutingError.timeout
    }

    func testAFailedCheckIsRecordedApartFromUnprovenWork() async throws {
        let reply = Self.unformatted[0].reply
        let (failed, failedRow, failedLine) = try await finished(reply: reply, checkedBy: router("fails", [answer(["Reached the title screen at 60 FPS"])]))
        let (unproven, unprovenRow, unprovenLine) = try await finished(reply: "All done.", checkedBy: router("misses", [answer([], met: false)]))

        // The handoff: a value older builds read, with the failure named beside it.
        XCTAssertEqual(failed.doneWhenState, .unchecked)
        XCTAssertEqual(failed.doneWhenHistory?.map(\.state), ["checkFailed"])
        XCTAssertTrue(Check.checkFailed(failed.doneWhenState, history: failed.doneWhenHistory))
        XCTAssertEqual(unproven.doneWhenState, .notMet)
        XCTAssertEqual(unproven.doneWhenHistory?.map(\.state), ["missingEvidence"])
        XCTAssertFalse(Check.checkFailed(unproven.doneWhenState, history: unproven.doneWhenHistory))

        // Telemetry: no word on the work for one, unverified work for the other.
        XCTAssertEqual(failedRow.doneWhenStanding, "checkFailed")
        XCTAssertNil(failedRow.acceptance)
        XCTAssertEqual(failedRow.doneWhenChecked, false)
        XCTAssertEqual(unprovenRow.doneWhenStanding, "failed")
        XCTAssertEqual(unprovenRow.acceptance, .unverified)
        XCTAssertEqual(unprovenRow.doneWhenChecked, true)

        // What Home and the card say.
        XCTAssertTrue(failedLine.contains("Done when check failed to run"), failedLine)
        XCTAssertFalse(failedLine.contains("Done when NOT confirmed"), failedLine)
        XCTAssertTrue(unprovenLine.contains("Done when NOT confirmed"), unprovenLine)
        let card = try XCTUnwrap(CantripHomeHandoffResult(failed, now: Date()))
        XCTAssertTrue(card.detail.hasPrefix("Done when not confirmed. The check itself failed"), card.detail)

        // Counted apart, and never graded. An undecided check keeps its own count.
        var stats = CantripHomeProvedLater.Stats()
        for (handoff, checkFailed) in [(failed, true), (unproven, false)] {
            stats.add(handoff.doneWhenState, waiting: nil, later: nil, firstTry: false, checkFailed: checkFailed)
        }
        stats.add(.unchecked, waiting: nil, later: nil, firstTry: false)
        XCTAssertEqual(stats.counts, [.checkFailed: 1, .failed: 1, .unchecked: 1])
        XCTAssertEqual(stats.graded, 1)
        XCTAssertEqual(CantripHomeProvedLater.Stats.line(stats.json),
                       "0 met · 1 failed · 0 waiting · 1 unchecked · 1 check failed · first try 0 of 1 graded")
    }

    // MARK: Quote normalization regressions & standard-tier escalation

    /// Covers real false quote rejections (escaped markdown backticks, truncated key=value
    /// prefixes before `=[`, comma-separated commit lists, and omitting one parenthetical clause on
    /// the same line) while preserving strict rejection of altered digits and skipped negations.
    func testDec31QuoteNormalizationAndSameLineSkipAcceptGenuineExcerpts() async throws {
        let cases: [(id: String, reply: String, quote: String)] = [
            ("escaped-markdown",
             #"STACKED_PROTOCOL_TEXT: Use \`"childTab":true\` for independent parallel work on a busy tab, or together with \`"dependsOn"\` when stacked."#,
             #"STACKED_PROTOCOL_TEXT: Use `"childTab":true` for independent parallel work on a busy tab, or together with `"dependsOn"`"#),
            ("key-value-bracket-prefix",
             #"STACKED_RESTACK_OK: lower=Lower A newBase=e4002a4ff upper=Upper B ownCommits=["B commit 1", "B commit 2"] uncommittedIntact=true"#,
             "STACKED_RESTACK_OK: lower=Lower A newBase=e4002a4ff upper=Upper B ownCommits"),
            ("commit-list-punctuation",
             "Commits `c37a1b2b`, `8bf10cd7` and `9d00e488` are on origin/main.",
             "Commits: c37a1b2b, 8bf10cd7, 9d00e488"),
            ("same-line-parenthetical-skip",
             "- `scene-a1`: 33.44 ms avg (29.90 FPS) / 32.89 ms median (30.40 FPS) / p95 39.81 ms vs 34.74 / 33.79 / 45.15 ms",
             "`scene-a1` 33.44 ms avg (29.90 FPS) / 32.89 ms median / p95 39.81 ms vs 34.74 / 33.79 / 45.15 ms"),
        ]
        for (index, item) in cases.enumerated() {
            XCTAssertTrue(Check.grounded(item.quote, in: [item.reply]), "\(item.id): should be grounded")
            let name = "dec31-\(index)"
            let verdict = try await Check.check(input(item.reply), router(name, [answer([item.quote])]))
            XCTAssertEqual(Check.outcome(of: verdict, sendBacks: 0), .met, item.id)
            XCTAssertEqual(calls(name), 1, "\(item.id): accepted on first try with zero retries")
        }
        // Negative controls: skipping a negation/verdict word or altering any digit is still refused.
        XCTAssertFalse(Check.grounded("The build passed on device", in: ["The build did not pass on device"]))
        XCTAssertFalse(Check.grounded("Tests passed with 0 errors", in: ["Tests failed to pass with 0 errors"]))
        XCTAssertFalse(Check.grounded(
            "`scene-a1` 33.44 ms avg (29.90 FPS) / 32.89 ms median / p95 39.82 ms vs 34.74 / 33.79 / 45.15 ms",
            in: [cases[3].reply]
        ))
        XCTAssertFalse(Check.grounded("Commits: c37a1b2b, 8bf10cd7, 9d00e489", in: [cases[2].reply]))
        print("DEC31_EVIDENCE_CASES: 4/4 genuine accepted in 1 call; 4/4 altered/negated refused")
    }

    /// A decorative paraphrased quote on a `met: false` waiting or missing-evidence verdict is
    /// stripped instead of rejecting the whole check into `unchecked`, while `met: true` and
    /// `issue: "failedCheck"` still enforce exact grounding.
    func testDecorativeQuotesOnNotMetAndWaitingVerdictsAreStrippedNotRejected() async throws {
        let reply = "Build 45 is uploaded to store review; it isn't published yet."
        let waitingPayload = String(decoding: try JSONSerialization.data(withJSONObject: [
            "met": false, "confidence": 0.9, "waitingFor": "user", "needsUser": true,
            "missing": "Waiting for store publication.",
            "evidence": ["Build 45: \"it isn't published yet\""],
        ]), as: UTF8.self)
        let waitingVerdict = try await Check.check(input(reply), router("decor-wait", [waitingPayload]))
        XCTAssertEqual(Check.outcome(of: waitingVerdict, sendBacks: 0), .waiting(.user, "Waiting for store publication."))
        XCTAssertEqual(calls("decor-wait"), 1, "not rejected or retried")

        let missingPayload = String(decoding: try JSONSerialization.data(withJSONObject: [
            "met": false, "confidence": 0.9, "issue": "missingEvidence",
            "missing": "No passing test output is quoted.",
            "evidence": ["Only says uploaded, no test output"],
        ]), as: UTF8.self)
        let missingVerdict = try await Check.check(input(reply), router("decor-miss", [missingPayload]))
        XCTAssertEqual(Check.outcome(of: missingVerdict, sendBacks: 0), .sendBack("Missing evidence: No passing test output is quoted."))
        XCTAssertEqual(calls("decor-miss"), 1)

        // Strict grounding still enforced for `failedCheck` (and `met`).
        let fakeFailPayload = String(decoding: try JSONSerialization.data(withJSONObject: [
            "met": false, "confidence": 0.9, "issue": "failedCheck",
            "missing": "Tests failed.",
            "evidence": ["FAIL: testSomething crashed"],
        ]), as: UTF8.self)
        do {
            _ = try await Check.check(input(reply), router("strict-fail", [fakeFailPayload]))
            XCTFail("Ungrounded failedCheck evidence must still be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("quoted evidence isn't in the replies"), error.localizedDescription)
        }
        print("DEC31_DECORATIVE_QUOTES: waiting=accepted missingEvidence=accepted failedCheck=strictlyRejected")
    }

    /// Standard-tier escalation: happy-path fast verdicts never invoke standard; fast quote failures,
    /// persistent contradictions, and low-confidence `notMet` verdicts escalate once to standard so
    /// they recover cleanly instead of dead-ending in `unchecked`.
    func testStandardTierEscalationRecoversFromFastFailureContradictionAndLowConfidence() async throws {
        let reply = "Outcome: Fixed.\nQueueXCTests.testEmptyKey passed (0.012 s)."
        func claudeRouter(_ name: String, model: String, _ answers: [String]) throws -> MessageRouter.Provider {
            let base = try router(name, answers)
            guard case .claude(let cmd, _, _) = base else { fatalError() }
            return .claude(command: cmd, model: model, effort: "low")
        }

        // 1) Confident fast `met` never calls standard tier.
        let fastMet = try claudeRouter("esc-fast-met", model: "haiku", [answer(["QueueXCTests.testEmptyKey passed (0.012 s)."])])
        let stdUnused = try claudeRouter("esc-std-unused", model: "sonnet", [answer(["QueueXCTests.testEmptyKey passed (0.012 s)."])])
        let v1 = try await Check.checkWithEscalation(input(reply), provider: fastMet, escalationProvider: stdUnused)
        XCTAssertEqual(Check.outcome(of: v1, sendBacks: 0), .met)
        XCTAssertEqual(calls("esc-fast-met"), 1)
        XCTAssertEqual(calls("esc-std-unused"), 0)

        // 2) Fast fails quote validation twice -> escalates once to standard -> recovers `.met`.
        let fastBadQuote = try claudeRouter("esc-fast-quote", model: "haiku", [answer(["Invented line at 60 FPS"])])
        let stdQuoteOK = try claudeRouter("esc-std-quote", model: "sonnet", [answer(["QueueXCTests.testEmptyKey passed (0.012 s)."])])
        let v2 = try await Check.checkWithEscalation(input(reply), provider: fastBadQuote, escalationProvider: stdQuoteOK)
        XCTAssertEqual(Check.outcome(of: v2, sendBacks: 0), .met)
        XCTAssertEqual(calls("esc-fast-quote"), 2)
        XCTAssertEqual(calls("esc-std-quote"), 1)

        // 3) Fast stays contradictory across its retry -> escalates once to standard -> recovers `.sendBack`.
        let both = try verdict(issue: "missingEvidence", waitingFor: "user", missing: "No regression log shown.")
        let cleanSendBack = try verdict(issue: "missingEvidence", waitingFor: "", missing: "No regression log shown.")
        let fastContra = try claudeRouter("esc-fast-contra", model: "haiku", [both, both])
        let stdContra = try claudeRouter("esc-std-contra", model: "sonnet", [cleanSendBack])
        let v3 = try await Check.checkWithEscalation(input(reply), provider: fastContra, escalationProvider: stdContra)
        XCTAssertEqual(Check.outcome(of: v3, sendBacks: 0), .sendBack("Missing evidence: No regression log shown."))
        XCTAssertEqual(calls("esc-fast-contra"), 2)
        XCTAssertEqual(calls("esc-std-contra"), 1)

        // 4) Fast returns low-confidence `notMet` (would otherwise dead-end as `unchecked`) -> escalates once to standard.
        let lowConf = String(decoding: try JSONSerialization.data(withJSONObject: [
            "met": false, "confidence": 0.45, "issue": "missingEvidence",
            "missing": "No integration test run is quoted.", "evidence": [String](),
        ]), as: UTF8.self)
        let highConf = String(decoding: try JSONSerialization.data(withJSONObject: [
            "met": false, "confidence": 0.9, "issue": "missingEvidence",
            "missing": "No integration test run is quoted.", "evidence": [String](),
        ]), as: UTF8.self)
        let fastLow = try claudeRouter("esc-fast-low", model: "haiku", [lowConf])
        let stdHigh = try claudeRouter("esc-std-low", model: "sonnet", [highConf])
        let v4 = try await Check.checkWithEscalation(input(reply), provider: fastLow, escalationProvider: stdHigh)
        XCTAssertEqual(Check.outcome(of: v4, sendBacks: 0), .sendBack("Missing evidence: No integration test run is quoted."))
        XCTAssertEqual(calls("esc-fast-low"), 1)
        XCTAssertEqual(calls("esc-std-low"), 1)

        // 5) ChatSession.standardRouterProvider uses standard tier on cloud tabs and stays local-only on Private Local.
        let tab = ChatSession(id: UUID(), copilotBackend: TabBackend(),
                              backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, TabBackend() as Backend) }))
        tab.messages = []
        let privateTab = ChatSession(id: ChatSession.privateLocalID, copilotBackend: TabBackend(),
                                     backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, TabBackend() as Backend) }))
        privateTab.messages = []
        defer {
            tab.cancel()
            privateTab.cancel()
        }
        XCTAssertNotEqual(tab.routerProvider.label, tab.standardRouterProvider.label, "cloud tab escalates from fast to standard tier")
        XCTAssertTrue(privateTab.isLocalPrivate)
        XCTAssertEqual(privateTab.routerProvider, privateTab.standardRouterProvider, "Private Local stays local-only")
        print("STANDARD_ESCALATION: happyPathStdCalls=0 quoteRecovery=met contradictionRecovery=sendBack lowConfRecovery=sendBack privateLocalOnly=true")
    }
}
