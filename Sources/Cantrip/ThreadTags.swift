import Foundation

/// Thread tags (Cantrip Home). Every message records the prompt that started its thread
/// (`ChatMessage.threadID`); a reply that belongs to a different thread from the message just
/// above it shows a tag naming that prompt, and the tag expands to the thread so far. What a tab
/// sends back (a handoff's result card, a `tab ask` reply card) is always a reply to the message
/// that asked for it, so it carries the tag even right under that message.
enum ThreadTags {
    static let excerptLimit = 120
    /// The thread's latest messages, the tabs' side of its handoffs included.
    static let messageLimit = 50
    /// Each message in a thread; the thread view shows them whole, as Messages does.
    static let textLimit = 4000
    static let promptLimit = 4000

    /// Home and Familiar show thread tags so delayed agent handoffs and connected summary replies
    /// stay visually linked to the prompt that started them; other tabs record links without tags.
    static func showsTags(sessionID: UUID) -> Bool {
        sessionID == ChatSession.cantripHomeID || sessionID == ChatSession.familiarID
    }

    /// Whether a message counts as "the message just above": an empty reply bubble isn't drawn.
    static func isShown(_ message: ChatMessage) -> Bool {
        guard message.role == .assistant else { return true }
        return !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !message.delegations.isEmpty || !message.activities.isEmpty
    }

    /// Whether a tab's work is in the message: Home's handoff, or a card a tab sent back.
    static func carriesTabWork(_ message: ChatMessage) -> Bool {
        message.role == .handoff || !message.delegations.isEmpty
    }

    /// Whether the message at `index` shows a tag. A reply from a different thread than the shown
    /// message above it does. So does a tab's card (handoff result, `tab ask` reply) below its own
    /// thread's prompt or an answer, unless a reply above it in that run already shows the tag:
    /// then it shares that tag's line, as consecutive replies do.
    static func startsTag(at index: Int, in messages: [ChatMessage]) -> Bool {
        let message = messages[index]
        guard message.role != .user, message.role != .freshStart, isShown(message),
              let thread = message.threadID else { return false }
        var first = index
        var cardAbove = false
        while let above = messages[..<first].lastIndex(where: isShown),
              messages[above].threadID == thread, messages[above].role != .freshStart {
            first = above
            cardAbove = cardAbove || messages[above].role == .handoff
        }
        if first == index { return true }
        return message.role == .handoff && messages[first].role == .user && !cardAbove
    }

    /// The tag for each message in `range` that needs one, by message ID:
    /// `["id": thread ID, "prompt": the start of the prompt that started the thread]`.
    static func tags(in messages: [ChatMessage], range: Range<Int>, sessionID: UUID) -> [UUID: [String: Any]] {
        guard showsTags(sessionID: sessionID) else { return [:] }
        let range = range.clamped(to: messages.indices)
        var result: [UUID: [String: Any]] = [:]
        var prompts: [UUID: String]?
        for index in range {
            guard startsTag(at: index, in: messages), let thread = messages[index].threadID else { continue }
            let message = messages[index]
            if prompts == nil {
                prompts = Dictionary(messages.lazy.filter { $0.role == .user }.map { ($0.id, $0.text) },
                                     uniquingKeysWith: { first, _ in first })
            }
            guard let prompt = prompts?[thread] else { continue }
            let excerpt = excerpt(of: promptText(prompt, sessionID: sessionID))
            guard !excerpt.isEmpty else { continue }
            result[message.id] = ["id": thread.uuidString, "prompt": excerpt]
        }
        return result
    }

    /// "N Replies" under a prompt whose thread other messages split up (at least one of its
    /// replies carries a tag), or that handed work to a tab or asked one (so the tab's turns can
    /// be opened while it works), by prompt ID: every later message in the thread counts, as in
    /// Messages. Covers the whole history, so clients can update prompts in pages they cached.
    static func replyCounts(in messages: [ChatMessage], sessionID: UUID) -> [UUID: Int] {
        guard showsTags(sessionID: sessionID) else { return [:] }
        var prompts: Set<UUID> = []
        var counts: [UUID: Int] = [:]
        var split: Set<UUID> = []
        var above: ChatMessage?
        for message in messages where isShown(message) {
            defer { above = message }
            if message.role == .user, message.threadID == message.id { prompts.insert(message.id) }
            guard let thread = message.threadID, thread != message.id, prompts.contains(thread),
                  message.role != .freshStart else { continue }
            counts[thread, default: 0] += 1
            if message.role != .user, above?.threadID != thread || carriesTabWork(message) { split.insert(thread) }
        }
        return counts.filter { split.contains($0.key) }
    }

    /// `replyCounts` as JSON (`{promptID: count}`).
    static func replyCountsObject(in messages: [ChatMessage], sessionID: UUID) -> [String: Int]? {
        guard showsTags(sessionID: sessionID) else { return nil }
        return Dictionary(uniqueKeysWithValues: replyCounts(in: messages, sessionID: sessionID)
            .map { ($0.key.uuidString, $0.value) })
    }

    /// A prompt as the user sees it (attached images become their captions).
    static func promptText(_ text: String, sessionID: UUID) -> String {
        let presentation = RemoteImageAttachments.presentation(text, sessionID: sessionID)
        return TabMentions.plain(presentation.replacesText ? presentation.text : text)
    }

    /// The start of a prompt on one line.
    static func excerpt(of text: String) -> String {
        let source = AutomatedNotice.parse(text)?.compactPreview ?? text
        let line = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > excerptLimit else { return line }
        return String(line.prefix(excerptLimit)).trimmingCharacters(in: .whitespaces) + "…"
    }

    /// A question Pip asked is saved as "Copilot needs your answer", a blank line, then the
    /// question; the thread shows just the question.
    static func withoutQuestionTitle(_ text: String) -> String {
        guard let range = text.range(of: #"^[^\n]{1,40} needs your answer\n\n"#, options: .regularExpression) else { return text }
        return String(text[range.upperBound...])
    }

    /// A handoff's conversation in its tab (or the child tab it moved into), shown in the Home
    /// thread that made the handoff.
    struct TabConversation {
        let tabID: UUID
        let tabTitle: String
        let messages: [ChatMessage]
    }

    /// The thread a tag opens: its prompt and every earlier message in it, before `before`
    /// (the tagged message). Unrelated messages are skipped. Each handoff made in the thread brings
    /// its tab's side of the work (`tabConversation`): the tab's replies, questions and the user's
    /// answers there, just before the handoff's result card, or last while it still runs. A `tab ask`
    /// card is named after the tab it answered from. Nil when the prompt is gone.
    static func thread(_ thread: UUID, in messages: [ChatMessage], before: UUID?, sessionID: UUID,
                       visibleText: (ChatMessage) -> String,
                       tabConversation: (CantripHomeDelegation) -> TabConversation? = { _ in nil }) -> [String: Any]? {
        guard let prompt = messages.first(where: { $0.id == thread && $0.role == .user }) else { return nil }
        let end = before.flatMap { id in messages.firstIndex { $0.id == id } } ?? messages.endIndex
        let related = messages[..<end].filter { message in
            message.threadID == thread && message.id != thread && message.role != .freshStart
        }
        func item(_ message: ChatMessage, text: String, tab: TabConversation? = nil) -> [String: Any]? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            // A tab's reply carries its whole run, progress notes first; its ending says how it went.
            let shortened = tab != nil && message.role == .assistant
                ? "…" + String(trimmed.suffix(textLimit)).drop { !$0.isWhitespace }.trimmingCharacters(in: .whitespacesAndNewlines)
                : String(trimmed.prefix(textLimit)) + "…"
            var item: [String: Any] = [
                "id": message.id.uuidString,
                "role": message.role.rawValue,
                "text": trimmed.count > textLimit ? shortened : trimmed,
            ]
            item["author"] = message.author
            if let tab {
                item["tabID"] = tab.tabID.uuidString
                item["tabTitle"] = tab.tabTitle
            }
            return item
        }
        let delegations: [CantripHomeDelegation] = related.flatMap { $0.delegations }
        var pending: [(handoff: UUID, items: [[String: Any]])] = delegations.compactMap { handoff -> (handoff: UUID, items: [[String: Any]])? in
            guard let tab = tabConversation(handoff) else { return nil }
            let items = tab.messages.compactMap { message in
                item(message, text: message.role == .user ? Self.promptText(message.text, sessionID: tab.tabID)
                     : withoutQuestionTitle(message.text), tab: tab)
            }
            return items.isEmpty ? nil : (handoff: handoff.id, items: items)
        }
        var items: [[String: Any]] = []
        var replies = 0
        for message in related {
            if let card = message.handoffResult?.delegationID, let index = pending.firstIndex(where: { $0.handoff == card }) {
                items += pending.remove(at: index).items
            }
            var text = message.role == .user ? Self.promptText(message.text, sessionID: sessionID)
                : withoutQuestionTitle(visibleText(message))
            // Home's handoff shows even when its reply was only the handoff block.
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !message.delegations.isEmpty {
                text = message.delegations.map { handoff in
                    "Handed off to \(handoff.tabTitle)" + (handoff.summary.isEmpty ? "" : " · \(handoff.summary)")
                }.joined(separator: "\n")
            }
            // A `tab ask` card is the tab's answer: it's named after the tab, like the tab's turns.
            let asked = message.handoffResult.flatMap { card in
                card.isAsk ? TabConversation(tabID: card.tabID, tabTitle: card.tabTitle, messages: []) : nil
            }
            guard let item = item(message, text: text, tab: asked) else { continue }
            items.append(item)
            replies += 1
        }
        // Still running (no card yet): its tab's latest work is the thread's newest.
        if before == nil { items += pending.flatMap(\.items) }
        let rootPromptText = Self.promptText(prompt.text, sessionID: sessionID)
        return [
            "id": thread.uuidString,
            "prompt": [
                "id": prompt.id.uuidString,
                "text": rootPromptText.count > promptLimit ? String(rootPromptText.prefix(promptLimit)) + "…" : rootPromptText,
            ],
            "messages": Array(items.suffix(messageLimit)),
            "hasEarlier": items.count > messageLimit,
            // Home's own replies, as the prompt's "N Replies" counts them.
            "replyCount": replies,
        ]
    }
}
