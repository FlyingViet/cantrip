import Foundation
import XCTest
@testable import Cantrip

/// `SmartTierClassifier.classify` runs on the main thread for every message sent. It used to compare
/// the whole prompt character by character once per keyword: half a second for 1,000,000 characters.
@MainActor
final class SmartTierClassifierCostXCTests: XCTestCase {
    /// CPU time of this thread, so what else the Mac is doing doesn't count.
    private func cpuSeconds(_ work: () -> Void) -> Double {
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        work()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
    }

    /// Texts the old search and the new one must judge the same: every keyword alone, inside words,
    /// in long prompts, with emoji and accents, and around each length limit.
    /// Left out on purpose: a combining accent typed right after a keyword ("status\u{301}"). The old
    /// search saw another last letter there, the new one sees the keyword.
    private var prompts: [String] {
        let words = ReferenceClassifier.keywords + [
            "hello", "why", "what now?", "?", "```", "Status", "STATUS", "stat us", "tl;dr", "today's date",
            "what time is it", "List open tabs!", "(Cantrip pre-merge gate \"x\" automatic fix attempt 1 of 3)", "(Cantrip pre-merge gate \"x\" automatic fix attempt 2 of 3)",
        ]
        let frames: [(String) -> String] = [
            { $0 }, { "Please \($0) it now" }, { "x\($0)y" }, { "👩🏽‍💻 café \($0) ñ" }, { "\($0)\r\nand\r\n" },
            { String(repeating: "swift actor network ", count: 40) + $0 },
            { $0 + String(repeating: "\nline", count: 9) }, { "```\n\($0)\n```" + String(repeating: "z", count: 230) },
        ]
        let lengths = [63, 64, 65, 220, 221, 450, 451, 600, 601].flatMap {
            [String(repeating: "z", count: $0), String(repeating: "👩🏽‍💻", count: $0), "make check" + String(repeating: "z", count: $0 - 10)]
        }
        return ["", "  \n "] + lengths + words.flatMap { word in frames.map { $0(word) } }
    }

    func testClassifiesAsTheOldSearchDid() {
        var kinds: Set<SmartTierTurnKind> = [], judged = 0
        for prompt in prompts {
            for first in [true, false] {
                let context = SmartTierTurnContext(prompt: prompt, isFirstTurnInConversation: first)
                let kind = SmartTierClassifier.classify(context)
                XCTAssertEqual(kind, ReferenceClassifier.classify(context), "\(prompt.prefix(80).debugDescription), first: \(first)")
                kinds.insert(kind)
                judged += 1
            }
        }
        XCTAssertGreaterThan(judged, 1_000)
        XCTAssertEqual(kinds, Set(SmartTierTurnKind.allCases), "the corpus reaches every kind")
    }

    func testAMillionCharactersCostTheMainThreadLittle() {
        let prompt = String(repeating: "swift actor network ", count: 50_000) + "End."
        let context = SmartTierTurnContext(prompt: prompt, isFirstTurnInConversation: true)
        // The best of three, so a cold cache or a slow core doesn't decide.
        let now = (0..<3).map { _ in cpuSeconds { _ = SmartTierClassifier.classify(context) } }.min()!
        let before = (0..<3).map { _ in cpuSeconds { _ = ReferenceClassifier.classify(context) } }.min()!
        print(String(format: "smart-tier-cost: %.4f s now, %.4f s with the old search", now, before))
        XCTAssertLessThan(now, before / 3, "\(now) s of main-thread time against \(before) s with the old search")
    }
}

/// The classifier as it was until 2026-12-23, kept word for word: the reference for the decisions and
/// the negative control for the cost.
private enum ReferenceClassifier {
    static var keywords: [String] { complexKeywords + statusSummaryPatterns + lintTestRetryPatterns + lookups.sorted() }

    private static let gateAutoFixPrefix = "(Cantrip pre-merge gate \""
    private static let gateAttemptRegex = try! NSRegularExpression(
        pattern: #"automatic fix attempt (\d+) of (\d+)"#,
        options: [.caseInsensitive]
    )

    private static let complexKeywords: [String] = [
        "architect", "architecture", "system design", "redesign", "refactor",
        "debug", "root cause", "race condition", "deadlock", "memory leak",
        "stack overflow", "crash", "security", "vulnerability", "audit",
        "migrate", "migration", "implement", "from scratch", "multi-file",
        "end-to-end", "schema", "protocol", "concurrency", "performance",
        "benchmark", "profile", "optimize", "investigate", "deep dive",
        "design ", "plan ",
    ]

    private static let statusSummaryPatterns: [String] = [
        "status", "summary", "summarize", "recap", "tldr", "tl;dr",
        "progress", "what changed", "what's left", "whats left",
        "git status", "git diff", "brief update", "quick update",
        "give me an update", "where are we", "how's it going", "hows it going",
        "list the files", "what failed", "check status",
    ]

    private static let lookups: Set<String> = [
        "what time is it", "what's the time", "current time", "what day is it",
        "what's today's date", "what is today's date", "today's date",
        "weather today", "what's the weather today", "what's the weather",
        "list open tabs", "show open tabs", "list my tabs", "list scheduled tasks",
    ]

    private static let evidencePattern = try! NSRegularExpression(
        pattern: #"\b(why|how|what|when|which|where|investigat\w*|diagnos\w*|debug|trace|root cause|analy[sz]\w*|compar\w*|versus|vs|diff|reconcil\w*|cross.check|conflict\w*|baseline|history|historical|previous\w*|earlier|last time|yesterday|recall|remember|latest|verify|benchmark\w*|fps|deadline)\b"#
    )

    private static let lintTestRetryPatterns: [String] = [
        "fix lint", "fix the lint", "linter", "lint error", "lint warning",
        "formatting", "swiftformat", "eslint", "prettier", "typecheck",
        "type error", "compiler error", "build error", "missing import",
        "unused variable", "fix warning", "fix warnings",
        "fix the test", "fix failing test", "fix that test", "fix unit test",
        "rerun test", "re-run test", "retry test", "re-run the test",
        "fix typo", "fix the typo", "make check", "check failed", "swiftlint",
    ]

    static func classify(_ ctx: SmartTierTurnContext) -> SmartTierTurnKind {
        let trimmed = ctx.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .standardTurn }

        let isGatePrompt = ctx.isGateAutoFix || trimmed.hasPrefix(gateAutoFixPrefix)
        if isGatePrompt {
            let parsedAttempt = parseGateAutoFixAttempt(in: trimmed) ?? max(1, ctx.gateAutoFixAttempt)
            return parsedAttempt <= 1 ? .gateAutoFix : .complexImplementation
        }

        if ctx.hasAttachments { return .complexImplementation }

        let lower = trimmed.lowercased()
        if lower.count <= 64, lookups.contains(lower.trimmingCharacters(in: CharacterSet(charactersIn: "?.!"))) {
            return .simpleLookup
        }
        if statusSummaryPatterns.contains(where: { lower.contains($0) }) {
            return .statusSummary
        }
        if lower.contains("?") || evidencePattern.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
            return .evidenceReview
        }
        let nonEmptyLines = trimmed.split(whereSeparator: \.isNewline).filter {
            !$0.trimmingCharacters(in: .whitespaces).isEmpty
        }
        if trimmed.count > 600 || nonEmptyLines.count > 8 || (trimmed.contains("```") && trimmed.count > 220) {
            return .complexImplementation
        }
        if complexKeywords.contains(where: { lower.contains($0) }) {
            return .complexImplementation
        }

        if trimmed.count <= 450,
           lintTestRetryPatterns.contains(where: { lower.contains($0) }) {
            return ctx.isFirstTurnInConversation ? .complexImplementation : .lintTestRetry
        }

        return ctx.isFirstTurnInConversation ? .complexImplementation : .evidenceReview
    }

    static func parseGateAutoFixAttempt(in prompt: String) -> Int? {
        let range = NSRange(prompt.startIndex..., in: prompt)
        guard let match = gateAttemptRegex.firstMatch(in: prompt, range: range),
              let numRange = Range(match.range(at: 1), in: prompt) else { return nil }
        return Int(prompt[numRange])
    }
}
