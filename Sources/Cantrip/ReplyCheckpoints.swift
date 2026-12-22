import SwiftUI

/// A context checkpoint (`ContextCheckpoint`) an agent wrote into its reply, as the chat shows it:
/// one collapsed "Checkpoint, part N" row that opens to the whole text.
struct ReplyCheckpoint: Equatable, Sendable {
    /// Counted from 1 in reply order: the part of the turn this checkpoint ended.
    let part: Int
    /// The block without its fence lines.
    let text: String
    /// False while the closing fence hasn't been written.
    let complete: Bool

    var title: String { "Checkpoint, part \(part)" }
}

/// Splits a reply into its text and its checkpoints. Display only: the saved reply, search,
/// `cantrip tab read` and the checkpoint engine keep the raw block, and clients get the raw text
/// too, because live text is merged by its position in the raw reply and note folds and subagent
/// cards are placed by its blocks. Compiled into Cantrip, Cantrip Agent, Familiar and the Mac Home
/// window. The browser (`RemoteWebApp+ReplyCheckpoints.swift`) and the Windows clients
/// (`replyCheckpoints.ts`) split the same way: all run `Specs/turn-events/reply-checkpoints.v1.json`.
enum ReplyCheckpoints {
    static let fence = "cantrip-checkpoint"

    enum Piece: Equatable, Sendable {
        case text(String)
        case checkpoint(ReplyCheckpoint)
    }

    /// `after`: checkpoints in the part of the reply before `text`, so numbers carry on.
    /// `streaming` holds back a last line that may still become an opening fence.
    static func pieces(in text: String, streaming: Bool = false, after: Int = 0) -> [Piece] {
        guard text.contains(fence) || (streaming && endsInPendingFence(text)) else { return [.text(text)] }
        var pieces: [Piece] = []
        var prose: [String] = []
        var body: [String]?
        var part = after
        // A longer fence around a quoted example of the format.
        var quote: (mark: Character, count: Int)?

        func flushProse() {
            let joined = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if joined.contains(where: { !$0.isWhitespace }) { pieces.append(.text(joined)) }
            prose = []
        }
        func finish(_ lines: [String], complete: Bool) {
            part += 1
            pieces.append(.checkpoint(.init(
                part: part, text: lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                complete: complete)))
        }

        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = body {
                if trimmed == "```" {
                    finish(open, complete: true)
                    body = nil
                } else if isOpening(trimmed) {
                    // The one before was never closed.
                    finish(open, complete: false)
                    body = []
                } else {
                    body?.append(line)
                }
                continue
            }
            if let open = quote {
                if trimmed.count >= open.count, trimmed.allSatisfy({ $0 == open.mark }) { quote = nil }
                prose.append(line)
                continue
            }
            if isOpening(trimmed) {
                flushProse()
                body = []
                continue
            }
            if streaming, index == lines.count - 1, isPending(trimmed) { continue }
            if let mark = trimmed.first, mark == "`" || mark == "~" {
                let count = trimmed.prefix { $0 == mark }.count
                if count >= (mark == "`" ? 4 : 3) { quote = (mark, count) }
            }
            prose.append(line)
        }
        if let body { finish(body, complete: false) }
        flushProse()
        return pieces
    }

    /// The reply without its checkpoints, and the checkpoints taken out of it.
    static func extract(from text: String, streaming: Bool = false) -> (visible: String, checkpoints: [ReplyCheckpoint]) {
        var visible: [String] = []
        var checkpoints: [ReplyCheckpoint] = []
        for piece in pieces(in: text, streaming: streaming) {
            switch piece {
            case .text(let text): visible.append(text)
            case .checkpoint(let checkpoint): checkpoints.append(checkpoint)
            }
        }
        return (visible.joined(separator: "\n\n"), checkpoints)
    }

    static func count(in text: String) -> Int { extract(from: text).checkpoints.count }
    static func count(in parts: ArraySlice<String>) -> Int { parts.reduce(0) { $0 + count(in: $1) } }

    /// What to append when a reply goes on after a checkpoint whose closing fence was left out;
    /// without it, everything written later would read as part of that checkpoint.
    static func missingClose(in text: String) -> String {
        guard case .checkpoint(let last) = pieces(in: text).last, !last.complete else { return "" }
        return text.hasSuffix("\n") ? "```" : "\n```"
    }

    private static func isOpening(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("```") && trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces) == fence
    }

    private static func isPending(_ trimmed: String) -> Bool {
        !trimmed.isEmpty && ("```" + fence).hasPrefix(trimmed)
    }

    private static func endsInPendingFence(_ text: String) -> Bool {
        let start = text.lastIndex(of: "\n").map(text.index(after:)) ?? text.startIndex
        return isPending(text[start...].trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

/// A reply's text drawn by `content`, with each checkpoint as a row where it was written.
/// `content` gets each run of text and whether it is the last thing in the reply.
struct ReplyCheckpointStack<Content: View>: View {
    let text: String
    var streaming = false
    /// Checkpoints earlier in the same reply (its folded notes).
    var after = 0
    var spacing: CGFloat = 8
    @ViewBuilder let content: (String, Bool) -> Content

    var body: some View {
        let pieces = ReplyCheckpoints.pieces(in: text, streaming: streaming, after: after)
        if pieces.count == 1, case .text(let only) = pieces[0] {
            content(only, true)
        } else {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(Array(pieces.enumerated()), id: \.offset) { index, piece in
                    switch piece {
                    case .text(let part): content(part, index == pieces.count - 1)
                    case .checkpoint(let checkpoint):
                        ReplyCheckpointRow(checkpoint: checkpoint, writing: streaming && !checkpoint.complete)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// One checkpoint, collapsed like the Reasoning and progress-notes rows; opens to its whole text.
struct ReplyCheckpointRow: View {
    let checkpoint: ReplyCheckpoint
    var writing = false
    @State private var expanded = false
    @Environment(\.replyCheckpointsExpanded) private var startsExpanded

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(verbatim: checkpoint.text)
                .font(.footnote)
                .foregroundStyle(Color.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.3)).frame(width: 2)
                }
                .padding(.top, 6)
                .padding(.bottom, 4)
                .accessibilityIdentifier("cantrip.checkpoint.text.\(checkpoint.part)")
        } label: {
            HStack(spacing: 7) {
                if writing {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "bookmark").foregroundStyle(Color.secondary)
                }
                Text(checkpoint.title)
                    .fontWeight(.semibold)
                    // `.primary` alone takes the disclosure's tint and reads as a link.
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 8)
            }
            .font(.caption)
            .frame(minHeight: 28)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(writing ? "\(checkpoint.title), being written" : checkpoint.title)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hides the checkpoint" : "Shows the whole checkpoint")
            .accessibilityIdentifier("cantrip.checkpoint.\(checkpoint.part)")
        }
        .onAppear { if startsExpanded { expanded = true } }
    }
}

extension EnvironmentValues {
    /// Opens every checkpoint row as it appears (screenshot renders).
    @Entry var replyCheckpointsExpanded = false
}
