import Foundation

/// Matching the checker's evidence quotes against the replies. Whole words are compared, with only
/// formatting set aside, so an altered number, version or commit ID never matches. Docs:
/// cantrip-home.md "Handoffs".
extension CantripHomeDoneWhen {
    /// The longest quote the local model may give (`answerSchema`); one this long may end mid-word.
    static let quoteLimit = 240
    /// Results and negations: never skipped over silently, and never part of a label the checker adds.
    private static let verdictWords: Set<String> = [
        "pass", "passed", "passes", "passing", "fail", "failed", "fails", "failing", "failure", "failures",
        "error", "errors", "crash", "crashed", "crashes", "broken", "skipped", "missing", "succeeded", "success",
        "not", "no", "never", "none", "without", "cannot", "unable", "met", "unmet", "only", "except", "but",
    ]

    /// Whether a quoted piece of evidence is in the replies. Models copy what a reply looks like
    /// rendered: no backticks, emphasis or table bars, other quote marks and dashes. They also add a
    /// label ("Zero-arg run: \"…\"") or skip a clause. So a quote counts when its words are in a reply
    /// one after another, or when one line has its clauses in order, where
    /// - what is skipped between them holds no result or negation,
    /// - only a label ending in ":" may be the checker's own, without digits, results or negations,
    /// - and the clauses found word for word are at least 60% of the quote, one of them 12+ characters.
    /// Anything else (a paraphrase, joined lines, a changed fact) isn't evidence.
    static func grounded(_ quote: String, in replies: [String]) -> Bool {
        var clauses = clauses(of: quote)
        if quote.count >= quoteLimit, let last = clauses.last?.words.last, !last.contains(where: \.isNumber) {
            clauses[clauses.count - 1].words.removeLast()
            clauses.removeAll { $0.words.isEmpty }
        }
        let all = clauses.flatMap(\.words)
        guard length(all) >= 12 else { return false }
        return replies.contains { reply in
            find(all, in: words(of: reply), from: 0) != nil
                || reply.split(whereSeparator: \.isNewline).contains { matches(clauses, line: words(of: String($0))) }
        }
    }

    private struct Clause {
        var words: [String]
        var isLabel: Bool
    }

    private static func matches(_ clauses: [Clause], line: [String]) -> Bool {
        var position = 0, started = false, exact = 0, longest = 0, contiguousRun = 0, exactClauses = 0
        func skippable(_ range: Range<Int>) -> Bool { !started || !line[range].contains(where: isVerdict) }
        for clause in clauses {
            if let start = find(clause.words, in: line, from: position), skippable(position..<start) {
                let clauseLength = length(clause.words)
                let contiguous = started && start == position
                contiguousRun = contiguous ? (contiguousRun + 1 + clauseLength) : clauseLength
                (position, started) = (start + clause.words.count, true)
                exact += clauseLength
                exactClauses += 1
                longest = max(longest, contiguousRun)
            } else if let skipped = findSkipping(clause.words, in: line, from: position,
                                                 leadingSkippable: skippable) {
                (position, started) = (skipped.end, true)
                exact += skipped.exact
                longest = max(longest, skipped.longest)
                contiguousRun = skipped.trailingRun
            } else if !clause.isLabel || clause.words.contains(where: { isVerdict($0) || $0.contains(where: \.isNumber) }) {
                return false
            }
        }
        let total = length(clauses.flatMap(\.words))
        let hasDistinctiveToken = clauses.flatMap(\.words).contains { $0.contains(where: \.isNumber) || $0.count >= 8 }
        let meetsLongest = longest >= 12 || (exactClauses >= 3 && exact >= 18 && hasDistinctiveToken)
        return meetsLongest && Double(exact) >= 0.6 * Double(total)
    }

    private static func isVerdict(_ word: String) -> Bool { verdictWords.contains(word) || word.hasSuffix("n't") }

    private static func length(_ words: [String]) -> Int { words.reduce(max(0, words.count - 1)) { $0 + $1.count } }

    /// Where `words` start in `line`, one after another, at or after `from`.
    private static func find(_ words: [String], in line: [String], from: Int) -> Int? {
        guard let first = words.first, line.count - from >= words.count else { return nil }
        return (from...(line.count - words.count)).first { line[$0] == first && line[$0..<($0 + words.count)].elementsEqual(words) }
    }

    private struct SkipMatch {
        var end: Int
        var exact: Int
        var longest: Int
        var trailingRun: Int
    }

    /// The end of `words` in `line` in order with words left out between them, all `skippable`.
    /// Credits contiguous runs of >=2 adjacent words (or a single word >=12 chars) toward `exact`
    /// and `longest`, so omitting one parenthetical clause on the same line doesn't zero out an
    /// otherwise verbatim excerpt while scattered single words still fail.
    private static func findSkipping(
        _ words: [String], in line: [String], from: Int, leadingSkippable: (Range<Int>) -> Bool
    ) -> SkipMatch? {
        guard let first = words.first, from < line.count else { return nil }
        var best: SkipMatch?
        for startIndex in from..<line.count where line[startIndex] == first {
            guard leadingSkippable(from..<startIndex) else { break }
            var position = startIndex + 1
            var run: [String] = [first]
            var exact = 0
            var longest = 0
            var matched = true
            func flushRun() {
                let runLength = length(run)
                if run.count >= 2 || runLength >= 12 {
                    exact += runLength
                    longest = max(longest, runLength)
                }
                run.removeAll(keepingCapacity: true)
            }
            for word in words.dropFirst() {
                guard position < line.count,
                      let next = line[position...].firstIndex(of: word),
                      !line[position..<next].contains(where: isVerdict) else {
                    matched = false
                    break
                }
                if next == position {
                    run.append(word)
                } else {
                    flushRun()
                    run = [word]
                }
                position = next + 1
            }
            guard matched else { continue }
            let trailing = (run.count >= 2 || length(run) >= 12) ? length(run) : 0
            flushRun()
            let candidate = SkipMatch(end: position, exact: exact, longest: longest, trailingRun: trailing)
            if let current = best {
                if candidate.exact > current.exact
                    || (candidate.exact == current.exact && candidate.longest > current.longest) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// The quote's clauses: split at quote marks, ellipses, semicolons, arrows, commas outside a
    /// number, and after a label's colon.
    private static func clauses(of quote: String) -> [Clause] {
        plain(quote)
            .replacingOccurrences(of: #":(?=\s|"|$)"#, with: ":\n", options: .regularExpression)
            .replacingOccurrences(of: #"["\x{2026};\x{2192}]|,(?!\d)|(?<!\d),"#, with: "\n", options: .regularExpression)
            .split(separator: "\n")
            .map { Clause(words: words(of: String($0)), isLabel: $0.hasSuffix(":")) }
            .filter { !$0.words.isEmpty }
    }

    /// The text's words: lowercased, without formatting or the punctuation around them. What is
    /// inside a word stays ("0.319", "7,808", "v1.1.39", "-5", "5%", "argc=26").
    private static func words(of text: String) -> [String] {
        plain(text)
            .replacingOccurrences(of: "=(", with: "= (")
            .replacingOccurrences(of: "=[", with: "= [")
            .replacingOccurrences(of: "={", with: "= {")
            .split { $0.isWhitespace || "\"\u{2026}\u{2192};|".contains($0) }.compactMap { raw in
                var word = raw
                while let first = word.first, "([,{:'".contains(first) { word.removeFirst() }
                while let last = word.last, ")]}.:'!?,=".contains(last) { word.removeLast() }
                return word.isEmpty || word.allSatisfy({ "[]{}()=-*#•·".contains($0) }) ? nil : String(word)
            }
    }

    private static func plain(_ text: String) -> String {
        var text = text.replacingOccurrences(of: #"\\([`*_"\[\]|\\])"#, with: "$1", options: .regularExpression)
            .lowercased()
        for (from, to) in [("**", ""), ("__", ""), ("`", ""), ("\u{2018}", "'"), ("\u{2019}", "'"), ("\u{201C}", "\""),
                           ("\u{201D}", "\""), ("\u{2013}", "-"), ("\u{2014}", "-"), ("\u{2011}", "-"), ("\u{2212}", "-"),
                           ("...", "\u{2026}")] {
            text = text.replacingOccurrences(of: from, with: to)
        }
        return text
    }

    /// Added to the instructions when a verdict is asked for again (once per check).
    static let retryInstructions = """


    Your previous answer was rejected, so judge again from the start. REJECTED QUOTES, when present, are
    evidence you gave that isn't in REPLIES. Copy each quote word for word from a single line of REPLIES,
    20 to 200 characters: never join lines, shorten, reword or comment on it. Give a met verdict one quote per
    criterion. A criterion no exact text in REPLIES proves is not met.
    """

    /// Added instead when the verdict said both that proof is missing and that something outside the
    /// turn must happen first. Half of all unconfirmed checks were such answers (12-16 to 12-23),
    /// filed as undecided: the tab was never told what it still owed.
    static let contradictionInstructions = """


    Your previous answer was rejected, so judge again from the start: it set issue and also waitingFor or
    needsUser. Choose one. If the agent could still do or show anything on DONE WHEN itself in its turn, set
    issue, name only that in missing, and leave waitingFor "" and needsUser false. Only when everything left
    needs an install, a later time, or the user or an outside party, set waitingFor and leave issue null.
    """

    /// What to ask when `error` refused a well-formed verdict: the same input naming the quotes
    /// that aren't in the replies, or how it contradicted itself. Nil for any other failure.
    static func retry(_ input: Input, after error: Error, answer: String) -> (input: String, instructions: String)? {
        guard case MessageRoutingError.rejected = error, let verdict = try? Verdict.parse(answer) else { return nil }
        var again = input
        let quotes = verdict.evidence.filter { !grounded($0, in: input.replies) }
        again.rejectedQuotes = quotes.isEmpty ? nil : quotes
        guard let text = try? again.encoded() else { return nil }
        var added = verdict.contradictory ? contradictionInstructions : ""
        if !quotes.isEmpty || !verdict.contradictory { added += retryInstructions }
        return (text, instructions + added)
    }
}
