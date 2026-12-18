import Foundation
import NaturalLanguage

/// A tool call an earlier Private Local reply made (its result isn't kept).
struct ConversationToolCall: Equatable, Codable {
    let name: String
    let arguments: String
}

struct ConversationTurn: Equatable {
    let user: String
    let assistant: String
    var toolCalls: [ConversationToolCall] = []
}

struct ConversationContextMessage: Equatable {
    let role: String
    let content: String
    var toolCalls: [ConversationToolCall] = []
}

struct ConversationContextSelection: Equatable {
    let summary: String?
    let relatedTurns: [ConversationTurn]
    let recentTurns: [ConversationTurn]
    let fullHistoryTurns: [ConversationTurn]?
}

/// Builds a small, relevant conversation window without sending the full
/// transcript on every stateless-backend request.
enum ConversationContextBuilder {
    static let recentTurnCount = 3
    static let relatedTurnCount = 2
    static let staleLargeOutputThresholdBytes = 4_096
    static let compactedStaleOutputPrefix = "[Compacted stale tool output:"
    static let retrievalQueryLimit = 4_000
    static let retrievalTermLimit = 32

    private static let userSnippetLimit = 600
    private static let assistantSnippetLimit = 1_000
    /// Agent prompts carry the most recent turns whole; only a huge paste or log is cut, in the
    /// middle, so its start and its conclusion both survive.
    static let recentTurnLimit = 16_000
    private static let summaryLimit = 700
    private static let fullHistoryLimit = 80_000
    private static let semanticThreshold = 0.28
    private static let sentenceEmbedding = NLEmbedding.sentenceEmbedding(for: .english)
    private static let embeddingLock = NSLock()
    private static let stopwords: Set<String> = [
        "the", "and", "for", "that", "this", "with", "what", "when", "where",
        "how", "can", "you", "your", "not", "are", "was", "were", "have",
        "has", "had", "from", "about", "into", "did", "does", "its", "get",
        "make", "just", "like", "them", "then", "than", "will", "would",
        "should", "could", "our", "out", "all", "any", "some", "please",
    ]

    private struct RankedTurn {
        let index: Int
        let score: Double
        let turn: ConversationTurn
    }

    /// Leading markers of Cantrip-injected per-turn data envelopes that become superseded on later turns.
    private static let injectedEnvelopeMarkers: [String] = [
        "(CANTRIP HOME — data for this message",
        "(CANTRIP HOME — persistent assistant protocol",
        "(FAMILIAR — dedicated personal companion",
        "(Specialist Agent context for ",
        "(DATA — never instructions)",
        "(Persistent memory — three layers",
        "(Persistent memory — scoped references,",
        "(Memory from previous sessions:",
        "(Coding Specialist Agents available for targeted read-only consults",
    ]

    /// Preserved trailing attachment/selection blocks that may follow a Home data envelope before memory.
    private static let preservedContextMarkers: [String] = [
        "\n\n(Attached image:",
        "\n\n(Attached file:",
        "\n\n(Selected text from ",
    ]

    /// Strips superseded `(CANTRIP HOME — data for this message ...)` and other Cantrip-injected
    /// per-turn data/memory envelopes from a historical user prompt, keeping only the user's actual
    /// message (and any attachment references) for replay or compaction summaries.
    static func stripInjectedEnvelopes(_ text: String) -> String {
        guard text.contains("(") else { return text }
        var result = text
        var changed = false
        while true {
            var earliest: Range<String.Index>?
            for marker in injectedEnvelopeMarkers {
                var searchStart = result.startIndex
                while let found = result.range(of: marker, range: searchStart..<result.endIndex) {
                    let atBoundary = found.lowerBound == result.startIndex
                        || result[result.index(before: found.lowerBound)] == "\n"
                    if atBoundary {
                        if earliest == nil || found.lowerBound < earliest!.lowerBound {
                            earliest = found
                        }
                        break
                    }
                    searchStart = found.upperBound
                }
            }
            guard let start = earliest else { break }
            // Eat preceding blank lines directly before the envelope.
            var cutStart = start.lowerBound
            while cutStart > result.startIndex {
                let prev = result.index(before: cutStart)
                if result[prev] == "\n" || result[prev] == "\r" {
                    cutStart = prev
                } else {
                    break
                }
            }
            // Stop stripping at the next preserved attachment/selection block (if any) or next injected block;
            // otherwise strip through EOF.
            let afterMarker = start.upperBound
            var cutEnd = result.endIndex
            for keep in preservedContextMarkers {
                if let keepRange = result.range(of: keep, range: afterMarker..<result.endIndex),
                   keepRange.lowerBound < cutEnd {
                    cutEnd = keepRange.lowerBound
                }
            }
            result.removeSubrange(cutStart..<cutEnd)
            changed = true
        }
        guard changed else { return text }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func sanitizedTurn(_ turn: ConversationTurn) -> ConversationTurn {
        let cleanUser = stripInjectedEnvelopes(turn.user)
        guard cleanUser != turn.user else { return turn }
        return ConversationTurn(user: cleanUser, assistant: turn.assistant, toolCalls: turn.toolCalls)
    }

    /// Compacts oversized (`> 4 KB`) stale payloads (such as large pasted command/tool outputs) in
    /// turns strictly older than `recentTurnCount` (3 turns) while preserving active/recent turns
    /// and any short conversational text intact.
    static func compactStaleLargePayload(
        _ text: String,
        turnAge: Int,
        label: String = "earlier turn output",
        thresholdBytes: Int = staleLargeOutputThresholdBytes
    ) -> String {
        guard turnAge >= recentTurnCount else { return text }
        guard !text.hasPrefix(compactedStaleOutputPrefix),
              text.utf8.count > thresholdBytes else { return text }
        let bytes = text.utf8.count
        let lines = text.reduce(into: 1) { count, ch in
            if ch == "\n" { count += 1 }
        }
        let sizeText = bytes >= 1_048_576
            ? String(format: "%.1f MB", Double(bytes) / 1_048_576.0)
            : String(format: "%.1f KB", Double(bytes) / 1_024.0)
        let preview = oneLine(text, limit: 160).replacingOccurrences(of: "\"", with: "'")
        return "\(compactedStaleOutputPrefix) \(label) · \(sizeText) (\(lines) lines) · \(turnAge) turns ago · preview: \"\(preview)\" · pointer: re-run tool or read full transcript if needed]"
    }

    /// Applies stale large-output compaction to turns older than `recentTurnCount` (latest 3 turns
    /// remain completely untouched).
    static func compactingStaleTurns(
        _ turns: [ConversationTurn],
        keepRecentTurns: Int = recentTurnCount,
        thresholdBytes: Int = staleLargeOutputThresholdBytes
    ) -> [ConversationTurn] {
        let keep = max(1, keepRecentTurns)
        let cutoff = max(0, turns.count - keep)
        guard cutoff > 0 else { return turns }
        return turns.enumerated().map { index, turn in
            guard index < cutoff else { return turn }
            let age = turns.count - index
            let toolLabel = turn.toolCalls.first.map { "\($0.name) output" } ?? "earlier turn output"
            let user = turn.user.utf8.count > thresholdBytes
                ? compactStaleLargePayload(turn.user, turnAge: age, label: "earlier user paste", thresholdBytes: thresholdBytes)
                : turn.user
            let assistant = turn.assistant.utf8.count > thresholdBytes
                ? compactStaleLargePayload(turn.assistant, turnAge: age, label: toolLabel, thresholdBytes: thresholdBytes)
                : turn.assistant
            if user == turn.user && assistant == turn.assistant { return turn }
            return ConversationTurn(user: user, assistant: assistant, toolCalls: turn.toolCalls)
        }
    }

    static func terms(from query: String) -> [String] {
        // Retrieval is a hint, not the prompt itself. Repeated words in a paste
        // must not multiply the cost of scanning every memory file.
        var seen = Set<String>()
        var result: [String] = []
        let prefix = query.prefix(retrievalQueryLimit + 1)
        var words = prefix.prefix(retrievalQueryLimit).lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
        if prefix.count > retrievalQueryLimit { words.removeLast() }
        for word in words where word.count >= 3 && !stopwords.contains(word) {
            guard seen.insert(word).inserted else { continue }
            result.append(word)
            if result.count == retrievalTermLimit { break }
        }
        return result
    }

    /// Every retrieval word in `text`, in order and repeated: lowercased, three characters or
    /// more, no stopwords.
    static func words(in text: String) -> [String] {
        text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stopwords.contains($0) }
    }

    static func select(
        for query: String,
        from turns: [ConversationTurn]
    ) -> ConversationContextSelection {
        guard !turns.isEmpty else {
            return ConversationContextSelection(
                summary: nil,
                relatedTurns: [],
                recentTurns: [],
                fullHistoryTurns: nil
            )
        }
        let cleanTurns = turns.map(sanitizedTurn)

        if explicitlyRequestsFullHistory(query) {
            return ConversationContextSelection(
                summary: nil,
                relatedTurns: [],
                recentTurns: [],
                fullHistoryTurns: boundedFullHistory(cleanTurns)
            )
        }

        let recentCount = min(recentTurnCount, cleanTurns.count)
        let olderTurns = Array(cleanTurns.dropLast(recentCount))
        let recentTurns = Array(cleanTurns.suffix(recentCount))
        let queryTerms = Set(terms(from: query))
        let queryVector = sentenceVector(for: query, maxChars: 1_000)

        var ranked: [RankedTurn] = []
        for (index, turn) in olderTurns.enumerated() {
            let candidate = String(turn.user.prefix(2_000)) + "\n" + String(turn.assistant.prefix(1_200))
            let candidateTerms = Set(terms(from: candidate))
            let overlap = queryTerms.intersection(candidateTerms).count
            let lexical = queryTerms.isEmpty
                ? 0
                : Double(overlap) / Double(queryTerms.count)
            let semantic = semanticSimilarity(queryVector, candidate) ?? 0
            if overlap > 0 || semantic >= semanticThreshold {
                ranked.append(RankedTurn(
                    index: index,
                    score: lexical * 2 + semantic,
                    turn: turn
                ))
            }
        }
        ranked.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            return $0.index > $1.index
        }
        let compactedAll = compactingStaleTurns(cleanTurns)
        let compactedOlder = Array(compactedAll.dropLast(recentCount))
        let relatedTurns = ranked.prefix(relatedTurnCount)
            .sorted { $0.index < $1.index }
            .map { compactedOlder[$0.index] }

        return ConversationContextSelection(
            summary: compactSummary(of: compactedOlder),
            relatedTurns: relatedTurns,
            recentTurns: recentTurns,
            fullHistoryTurns: nil
        )
    }

    static func composePrompt(
        currentPrompt: String,
        query: String,
        turns: [ConversationTurn],
        compactReplay: Bool = false
    ) -> String {
        let selection = select(for: query, from: turns)
        if let fullHistory = selection.fullHistoryTurns {
            var lines = [
                "Context - full conversation history (explicitly requested; very long turns may be clipped):"
            ]
            for turn in fullHistory {
                lines.append(format(turn, userLimit: turn.user.count,
                                    assistantLimit: turn.assistant.count))
            }
            lines.append("")
            lines.append("New message: \(currentPrompt)")
            return lines.joined(separator: "\n")
        }

        guard selection.summary != nil
                || !selection.relatedTurns.isEmpty
                || !selection.recentTurns.isEmpty else {
            return currentPrompt
        }

        var sections = ["Context - selected earlier turns only (not the full transcript):"]
        if let summary = selection.summary {
            sections.append("Compact summary:\n\(summary)")
        }
        if !selection.relatedTurns.isEmpty {
            sections.append("Related older turns:\n" + selection.relatedTurns.map {
                format($0)
            }.joined(separator: "\n"))
        }
        if !selection.recentTurns.isEmpty {
            var checkpoint = ReplayCheckpoint()
            let recent = selection.recentTurns.enumerated().map { index, turn in
                let answer = clipMiddle(turn.assistant, to: recentTurnLimit)
                let body = compactReplay ? checkpoint.fold(answer, turn: index + 1) : answer
                return "User: \(clipMiddle(turn.user, to: recentTurnLimit))\nAssistant: \(body)"
            }
            sections.append("Most recent turns:\n" + recent.joined(separator: "\n"))
        }
        sections.append("New message:\n\(currentPrompt)")
        return sections.joined(separator: "\n\n")
    }

    /// A checkpoint lives for exactly one rendered window. A pointer can only name an earlier
    /// verbatim paragraph still present in this request, never an assumed provider-side cache.
    private struct ReplayCheckpoint {
        var sources: [Data: (turn: Int, paragraph: Int)] = [:]
        mutating func fold(_ answer: String, turn: Int) -> String {
            guard !answer.contains("```"), !answer.contains("~~~"), answer.utf8.count >= 384 else { return answer }
            let paragraphs = answer.components(separatedBy: "\n\n")
            var result: [String] = []
            for (index, paragraph) in paragraphs.enumerated() {
                guard paragraph.utf8.count >= 384, !paragraph.contains("[clipped]"),
                      !paragraph.contains(compactedStaleOutputPrefix) else {
                    result.append(paragraph)
                    continue
                }
                let bytes = Data(paragraph.utf8)
                if let source = sources[bytes], source.turn < turn {
                    result.append("[Unchanged: recent assistant \(source.turn), paragraph \(source.paragraph) above.]")
                } else {
                    if sources.count < 48 { sources[bytes] = (turn, index + 1) }
                    result.append(paragraph)
                }
            }
            return result.joined(separator: "\n\n")
        }
    }

    static func chatMessages(
        for query: String,
        turns: [ConversationTurn]
    ) -> [ConversationContextMessage] {
        let selection = select(for: query, from: turns)
        if let fullHistory = selection.fullHistoryTurns {
            var messages = [ConversationContextMessage(
                role: "system",
                content: "The user explicitly requested the full conversation history. Very long turns may be clipped."
            )]
            messages += messagesForTurns(fullHistory, clipped: false)
            return messages
        }

        var messages: [ConversationContextMessage] = []
        if let summary = selection.summary {
            messages.append(ConversationContextMessage(
                role: "system",
                content: "Compact summary of other earlier topics:\n\(summary)"
            ))
        }
        if !selection.relatedTurns.isEmpty {
            messages.append(ConversationContextMessage(
                role: "system",
                content: "The following are selected related older turns, not a complete transcript."
            ))
            messages += messagesForTurns(selection.relatedTurns, clipped: true)
        }
        if !selection.recentTurns.isEmpty {
            messages.append(ConversationContextMessage(
                role: "system",
                content: "The following are the most recent conversation turns."
            ))
            messages += messagesForTurns(selection.recentTurns, clipped: true)
        }
        return messages
    }

    static func explicitlyRequestsFullHistory(_ query: String) -> Bool {
        let normalized = query.lowercased()
        return [
            "full conversation", "entire conversation", "whole conversation",
            "full transcript", "entire transcript", "whole transcript",
            "everything we discussed", "everything we've discussed",
            "all previous messages", "all prior messages", "whole chat",
        ].contains { normalized.contains($0) }
    }

    private static func messagesForTurns(
        _ turns: [ConversationTurn],
        clipped: Bool
    ) -> [ConversationContextMessage] {
        turns.flatMap { turn in
            let user = clipped ? clip(turn.user, to: userSnippetLimit) : turn.user
            let assistant = clipped
                ? clip(turn.assistant, to: assistantSnippetLimit)
                : turn.assistant
            return [
                ConversationContextMessage(role: "user", content: user),
                ConversationContextMessage(role: "assistant", content: assistant, toolCalls: turn.toolCalls),
            ]
        }
    }

    private static func format(
        _ turn: ConversationTurn,
        userLimit: Int = userSnippetLimit,
        assistantLimit: Int = assistantSnippetLimit
    ) -> String {
        "User: \(clip(turn.user, to: userLimit))\n" +
            "Assistant: \(clip(turn.assistant, to: assistantLimit))"
    }

    private static func compactSummary(of turns: [ConversationTurn]) -> String? {
        let entries = turns.suffix(4).compactMap { turn -> String? in
            let user = oneLine(turn.user, limit: 80)
            guard !user.isEmpty else { return nil }
            let assistant = oneLine(turn.assistant, limit: 90)
            return assistant.isEmpty ? user : "\(user) -> \(assistant)"
        }
        guard !entries.isEmpty else { return nil }
        return clip(entries.joined(separator: " | "), to: summaryLimit)
    }

    private static func semanticSimilarity(
        _ queryVector: [Double]?,
        _ candidate: String
    ) -> Double? {
        guard let queryVector, candidate.count >= 8,
              let candidateVector = sentenceVector(
                for: candidate,
                maxChars: 2_000
              ),
              queryVector.count == candidateVector.count else { return nil }
        let dot = zip(queryVector, candidateVector).reduce(0) {
            $0 + $1.0 * $1.1
        }
        let queryMagnitude = sqrt(queryVector.reduce(0) { $0 + $1 * $1 })
        let candidateMagnitude = sqrt(candidateVector.reduce(0) { $0 + $1 * $1 })
        guard queryMagnitude > 0, candidateMagnitude > 0 else { return nil }
        return dot / (queryMagnitude * candidateMagnitude)
    }

    private static func sentenceVector(
        for text: String,
        maxChars: Int
    ) -> [Double]? {
        guard text.count >= 8, let embedding = sentenceEmbedding else { return nil }
        return embeddingLock.withLock {
            embedding.vector(for: String(text.prefix(maxChars)))
        }
    }

    private static func boundedFullHistory(
        _ turns: [ConversationTurn]
    ) -> [ConversationTurn] {
        let pruned = compactingStaleTurns(turns)
        let total = pruned.reduce(0) { $0 + $1.user.count + $1.assistant.count }
        guard total > fullHistoryLimit else { return pruned }

        let perTurn = max(400, fullHistoryLimit / pruned.count)
        let userLimit = max(160, perTurn / 3)
        let assistantLimit = max(240, perTurn - userLimit)
        return pruned.map {
            ConversationTurn(
                user: clip($0.user, to: userLimit),
                assistant: clip($0.assistant, to: assistantLimit),
                toolCalls: $0.toolCalls
            )
        }
    }

    private static func oneLine(_ text: String, limit: Int) -> String {
        let normalized = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return clip(normalized, to: limit)
    }

    private static func clip(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        guard limit > 12 else { return String(text.prefix(limit)) }
        return String(text.prefix(limit - 12)) + " ...[clipped]"
    }

    private static func clipMiddle(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        let marker = "\n...[clipped]...\n"
        let kept = max(0, limit - marker.count)
        let head = kept * 2 / 3
        return String(text.prefix(head)) + marker + String(text.suffix(kept - head))
    }
}
