import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Draft state for replying to a specific Cantrip response (or a response inside an expanded
/// child tab conversation) before sending. Shared by Cantrip Agent (iOS/Duo), Mac Home Window,
/// and Familiar.
struct CantripMessageReplyDraft: Equatable {
    let messageID: String
    let excerpt: String
    var author: String? = nil
    var sourceSessionID: String? = nil
    var quote: String? = nil

    var wirePayload: CantripMessageBody.ReplyTo {
        CantripMessageBody.ReplyTo(messageID: messageID, quote: quote, sourceSessionID: sourceSessionID)
    }

    var preview: CantripRemoteMessageReply {
        CantripRemoteMessageReply(
            messageID: messageID,
            excerpt: excerpt,
            author: author,
            sourceSessionID: sourceSessionID,
            quote: quote
        )
    }

    var displayAuthor: String {
        if let author, !author.isEmpty { return author }
        return "Cantrip"
    }

    static func excerpt(from text: String, maxChars: Int = 200) -> String {
        let plain = CantripTabMentions.plain(text)
        let stripped = plain
            .replacingOccurrences(of: #"!\[([^\]\r\n]*)\]\([^)\r\n]+\)"#, with: "[Image: $1]", options: .regularExpression)
            .replacingOccurrences(of: "```", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count > maxChars else { return stripped }
        return String(stripped.prefix(max(1, maxChars - 1))).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func selectedQuote(in messageText: String) -> String? {
        #if os(macOS)
        guard let textView = NSApp.keyWindow?.firstResponder as? NSTextView else { return nil }
        let range = textView.selectedRange()
        guard range.length > 0 else { return nil }
        let raw = (textView.string as NSString).substring(with: range)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 1_200 else { return nil }
        // Only quote the selection if it actually belongs to this response.
        let normalizedSource = messageText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let normalizedSelection = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !normalizedSelection.isEmpty,
              normalizedSource.localizedCaseInsensitiveContains(normalizedSelection) else { return nil }
        return raw
        #else
        return nil
        #endif
    }

    static func from(
        message: CantripRemoteMessage,
        defaultAuthor: String? = nil,
        sourceSessionID: String? = nil,
        quote: String? = nil
    ) -> CantripMessageReplyDraft {
        let speaker = message.author.flatMap { $0.isEmpty ? nil : $0 } ?? defaultAuthor
        let capturedQuote = quote ?? selectedQuote(in: message.presentedText)
        let source = capturedQuote ?? message.presentedText
        let previewText = excerpt(from: source)
        return CantripMessageReplyDraft(
            messageID: message.id,
            excerpt: previewText.isEmpty ? "Previous response" : previewText,
            author: speaker,
            sourceSessionID: sourceSessionID,
            quote: capturedQuote
        )
    }
}

/// Banner shown directly above the composer when the user is replying to a specific response.
struct CantripComposerReplyBanner: View {
    let draft: CantripMessageReplyDraft
    var disabled = false
    let onCancel: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(Color.accentColor)
                .frame(width: 3)
                .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 2) {
                Label("Replying to \(draft.displayAuthor)", systemImage: "arrowshape.turn.up.left")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                Text(verbatim: draft.excerpt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: onCancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityLabel("Cancel reply")
            .accessibilityIdentifier("cantrip.reply.cancel")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("cantrip.reply.banner")
    }
}

/// Compact quoted-reply preview shown above a user bubble that replied to a specific response.
/// Tapping jumps to the referenced message when it's in the current conversation.
struct CantripQuotedReplyView: View {
    let replyTo: CantripRemoteMessageReply
    var onJump: (() -> Void)? = nil

    private var speaker: String {
        if let author = replyTo.author, !author.isEmpty { return author }
        return "Cantrip"
    }

    var body: some View {
        Button {
            onJump?()
        } label: {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.85))
                    .frame(width: 2.5)
                VStack(alignment: .leading, spacing: 2) {
                    Label("Replying to \(speaker)", systemImage: "arrowshape.turn.up.left")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(verbatim: replyTo.excerpt)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .disabled(onJump == nil)
        .accessibilityLabel("Replying to \(speaker): \(replyTo.excerpt)")
        .accessibilityHint(onJump == nil ? "" : "Jumps to the referenced response")
        .accessibilityIdentifier("cantrip-quoted-reply-\(replyTo.messageID)")
    }
}

/// Quiet action button shown below a finished assistant response so users can ask Cantrip to
/// clarify specific parts without interfering with native text selection or edge swipes.
struct CantripReplyActionButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Reply", systemImage: "arrowshape.turn.up.left")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.secondary.opacity(0.1), in: Capsule())
                #if os(iOS)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .padding(.vertical, -6)
                #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Reply to this response")
        .accessibilityHint("Quotes this response in the composer so you can ask about specific parts")
    }
}
