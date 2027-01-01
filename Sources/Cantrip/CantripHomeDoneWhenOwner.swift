import Foundation

/// The user's own typed messages in a Done when check. The user can change a handoff by typing in
/// its tab ("update the venue too"); the checker read only the tab's replies, so such a change
/// graded as a broken criterion. Only messages marked `typedByUser` where they arrive count: a
/// reply that says the user approved proves nothing. Docs: cantrip-home.md "Handoffs".
extension CantripHomeDoneWhen {
    static let ownerMessageLimit = 1_000
    static let maximumOwnerMessages = 8

    /// What the user typed in `messages`, newest `maximumOwnerMessages`, without the files, images
    /// and selections Cantrip attached below it. Nil when nothing was typed.
    static func ownerMessages(_ messages: [ChatMessage]) -> [String]? {
        let typed = messages.compactMap { message -> String? in
            guard message.role == .user, message.typedByUser == true, message.automatedNotice == nil,
                  !message.text.hasPrefix("(Handed off by") else { return nil }
            var text = message.text[...]
            for marker in ["(Attached ", "(Selected text from ", "(Context from the "] {
                if text.hasPrefix(marker) { return nil }
                if let start = text.range(of: "\n\n" + marker) { text = text[..<start.lowerBound] }
            }
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty ? nil : String(words.prefix(ownerMessageLimit))
        }
        return typed.isEmpty ? nil : Array(typed.suffix(maximumOwnerMessages))
    }

    /// A met verdict that relies on an approval the user didn't type, as the "not met" it is.
    static func refusedApproval(_ verdict: Verdict, input: Input) -> Verdict? {
        guard verdict.met else { return nil }
        let quote = verdict.approval.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = !quote.isEmpty && isOwnerQuote(quote, in: input.ownerMessages ?? [])
        // Quoting a reply's claim ("the user approved this") relies on it as much as naming it does.
        let claimed = #"(?i)\b(?:owner|user|you|they)\b[^.\n]{0,40}\b(?:approved|authori[sz]ed|okayed|agreed|signed off|gave (?:the |their |your )?(?:approval|permission|go-ahead|ok))\b|\b(?:approved|authori[sz]ed|okayed) by (?:the )?(?:owner|user|you)\b"#
        let relies = !quote.isEmpty || verdict.evidence.contains { $0.range(of: claimed, options: .regularExpression) != nil }
        guard relies, !typed else { return nil }
        return Verdict(met: false, missing: "An approval is only claimed in the tab's reply; the user didn't type one in the tab.",
                       confidence: max(verdict.confidence, sendBackConfidence), issue: .missingEvidence)
    }

    /// Whether `quote` is the user's words: verbatim in one message, and all of it when it's short
    /// ("yes" isn't quoted from "yesterday's run").
    static func isOwnerQuote(_ quote: String, in messages: [String]) -> Bool {
        func words(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
                .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'")).inverted)
                .filter { !$0.isEmpty }.joined(separator: " ")
        }
        let quote = words(quote)
        guard !quote.isEmpty else { return false }
        return messages.map(words).contains { $0 == quote || (quote.count >= 12 && " \($0) ".contains(" \(quote) ")) }
    }
}

extension CantripHomeDelegations {
    /// What the user typed to the tab in a handoff's span; with `laterThanOthers`, also since then,
    /// outside those other handoffs' spans (a re-check reads those turns' replies too).
    nonisolated static func ownerMessages(_ handoff: CantripHomeDelegation, laterThanOthers others: [CantripHomeDelegation]? = nil,
                                          in messages: [ChatMessage], waitsForAnswer: Bool) -> [String]? {
        guard handoff.tabMessageID != nil, let span = span(of: handoff, in: messages, waitsForAnswer: waitsForAnswer)
        else { return nil }
        var indices = spanIndices(of: handoff, in: messages, waitsForAnswer: waitsForAnswer)
        if let others {
            indices.formUnion(laterIndices(after: span.end, in: messages, of: handoff, others: others,
                                           waitsForAnswer: waitsForAnswer))
        }
        return CantripHomeDoneWhen.ownerMessages(indices.map { messages[$0] })
    }
}

extension ChatSession {
    /// True when `text` is the message `receive` is handling and the user typed it. Compared with
    /// the text, so a message Cantrip starts meanwhile is never marked; used once.
    func claimUserText(_ text: String) -> Bool? {
        guard let typed = incomingUserText,
              typed == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        incomingUserText = nil
        return true
    }
}
