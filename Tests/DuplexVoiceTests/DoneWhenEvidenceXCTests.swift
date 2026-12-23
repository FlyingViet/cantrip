import Foundation
import XCTest
@preconcurrency @testable import Cantrip

/// Verdicts the Done when checker's quote check threw away on 2026-12-22, with names and IDs
/// replaced: a quote copied without its backticks is evidence, a stitched or reworded one is asked
/// for once more, and an altered or invented one never counts. Real input builder,
/// router and parser; only the router CLI is a script.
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
}
