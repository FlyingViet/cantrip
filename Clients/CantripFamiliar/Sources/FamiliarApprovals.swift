import Foundation

/// A suggestion the user approved on this device, and what came of it. The Mac drops accepted
/// suggestions from its list, so Familiar keeps the card (with its outcome) itself.
struct FamiliarApproval: Codable, Equatable, Identifiable, Sendable {
    enum State: String, Codable, Sendable {
        /// Sent to Familiar's chat; no reply has started yet.
        case queued
        /// Familiar (or the task) is working on it.
        case working
        /// The reply or run finished; `outcome` holds what it said.
        case done
        /// The task run failed.
        case failed
        /// Opened a link; nothing runs on the Mac.
        case opened
    }

    let id: String
    let title: String
    let summary: String
    let category: String
    let kind: String
    /// The text that was sent (the edited one when the user changed it).
    let prompt: String?
    let taskID: String?
    let approvedAt: Date
    let edited: Bool
    var state: State
    var outcome: String?
    var finishedAt: Date?
}

/// Pure rules that turn the Mac's chat transcript and task runs into an approval's outcome.
enum FamiliarApprovalOutcome {
    struct Turn: Equatable {
        let role: String
        let text: String
    }

    static let maximumKept = 20
    /// The whole reply stays on the card (folded behind "Show all"); only a very long one is shortened.
    static let outcomeCharacters = 8_000
    /// Outcomes up to this long show unfolded.
    static let foldedCharacters = 600

    /// The reply to `prompt`: the assistant turns after the last user turn that sent it.
    /// `streaming` is the session's live state; it only matters when this prompt is the latest one.
    static func resolve(_ approval: FamiliarApproval, turns: [Turn], streaming: Bool, queuedCount: Int) -> FamiliarApproval {
        guard approval.kind == "ask" || approval.kind == "createSpace",
              approval.state == .queued || approval.state == .working,
              let prompt = approval.prompt.map(normalized), !prompt.isEmpty else { return approval }
        guard let sent = turns.lastIndex(where: { $0.role == "user" && normalized($0.text) == prompt }) else {
            return approval
        }
        var updated = approval
        let after = turns[(sent + 1)...]
        let nextUser = after.firstIndex { $0.role == "user" }
        let replies = after[..<(nextUser ?? turns.endIndex)].filter { $0.role == "assistant" }
        let text = replies.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let isLatest = nextUser == nil
        if isLatest && (streaming || text.isEmpty) {
            updated.state = .working
            return updated
        }
        guard !text.isEmpty else {
            updated.state = .working
            return updated
        }
        updated.state = .done
        updated.outcome = excerpt(text)
        updated.finishedAt = updated.finishedAt ?? Date()
        return updated
    }

    /// A task approval's outcome: the first run that started after approval.
    static func resolve(_ approval: FamiliarApproval, task: CantripHomeTask?) -> FamiliarApproval {
        guard approval.kind == "runTask", approval.state == .queued || approval.state == .working else { return approval }
        var updated = approval
        guard let task else {
            updated.state = .failed
            updated.outcome = "That task is gone from the Mac."
            return updated
        }
        let slack: TimeInterval = 120
        if let run = task.runs.filter({ $0.startedAt >= approval.approvedAt.addingTimeInterval(-slack) })
            .min(by: { $0.startedAt < $1.startedAt }) {
            let failed = ["failed", "error", "cancelled", "canceled", "timedOut"].contains(run.status)
            updated.state = failed ? .failed : .done
            let summary = run.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.outcome = excerpt(summary.isEmpty ? "\(task.title) finished (\(run.status))." : summary)
            updated.finishedAt = run.finishedAt
        } else {
            updated.state = task.activeRunID != nil || task.state == "running" ? .working : .queued
        }
        return updated
    }

    static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r\n", with: "\n")
    }

    static func excerpt(_ text: String) -> String {
        let clean = FamiliarRedaction.redact(text)
        guard clean.count > outcomeCharacters else { return clean }
        return firstWords(of: clean, limit: outcomeCharacters)
    }

    /// The start of `text`, ending after a whole word with "…".
    static func firstWords(of text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let head = text.prefix(limit)
        let cut = text[head.endIndex].isWhitespace ? head : (head.lastIndex(where: \.isWhitespace).map { head[..<$0] } ?? head)
        return cut.trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// What the card shows before "Show all".
    static func folded(_ outcome: String) -> String { firstWords(of: outcome, limit: foldedCharacters) }

    /// Newest first, at most `maximumKept`, one card per suggestion.
    static func inserting(_ approval: FamiliarApproval, into list: [FamiliarApproval]) -> [FamiliarApproval] {
        var result = list.filter { $0.id != approval.id }
        result.insert(approval, at: 0)
        return Array(result.prefix(maximumKept))
    }
}

/// Keeps account and card numbers off Familiar's screen: any run of 6+ digits (single spaces or
/// hyphens allowed between them, as card numbers are written) shows only its last four. Amounts
/// (`$1,299.00`), dates (`2026-12-23`) and year ranges (`2026-2027`) are left alone.
enum FamiliarRedaction {
    private static let longNumber = try! NSRegularExpression(
        pattern: #"(?<![\d$€£])(?<!\d[.,])\d(?:[ -]?\d){5,}(?!\d|[.,]\d)"#)
    private static let dateLike = try! NSRegularExpression(pattern: #"^(?:\d{4}-\d{2}-\d{2}|\d{4}-\d{4})$"#)

    static func redact(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        var result = text
        for match in longNumber.matches(in: text, range: range).reversed() {
            guard let r = Range(match.range, in: result) else { continue }
            let found = String(result[r])
            if dateLike.firstMatch(in: found, range: NSRange(found.startIndex..., in: found)) != nil { continue }
            let digits = result[r].filter(\.isNumber)
            result.replaceSubrange(r, with: "••••" + String(digits.suffix(4)))
        }
        return result
    }

    /// One-line preview of a Markdown reply: formatting marks dropped, whitespace collapsed,
    /// numbers redacted.
    static func preview(_ markdown: String, limit: Int = 140) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let plain = (try? AttributedString(markdown: markdown, options: options)).map { String($0.characters) } ?? markdown
        let line = plain.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .replacingOccurrences(of: "|", with: " ")
        return redact(String(line.prefix(limit)))
    }
}

/// Approvals per paired Mac, kept in UserDefaults.
enum FamiliarApprovalStore {
    static func key(server: UUID?) -> String { "familiar.approvals.\(server?.uuidString ?? "none")" }

    static func load(server: UUID?, defaults: UserDefaults = .standard) -> [FamiliarApproval] {
        guard let data = defaults.data(forKey: key(server: server)) else { return [] }
        return (try? JSONDecoder().decode([FamiliarApproval].self, from: data)) ?? []
    }

    static func save(_ approvals: [FamiliarApproval], server: UUID?, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(approvals) else { return }
        defaults.set(data, forKey: key(server: server))
    }

    /// Forgets approvals for Macs that are no longer paired.
    static func prune(keeping servers: Set<UUID>, defaults: UserDefaults = .standard) {
        let prefix = "familiar.approvals."
        for name in defaults.dictionaryRepresentation().keys where name.hasPrefix(prefix) {
            let id = UUID(uuidString: String(name.dropFirst(prefix.count)))
            if id.map({ !servers.contains($0) }) ?? true { defaults.removeObject(forKey: name) }
        }
    }
}
