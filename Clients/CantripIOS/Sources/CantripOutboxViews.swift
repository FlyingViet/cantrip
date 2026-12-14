import SwiftUI

/// Inline user-message bubbles for prompts currently in the local weak-signal Outbox
/// (`Sending…`, `Queued · Waiting for signal` / `Waiting to send`, `Sent · Syncing…`, or
/// failed with Retry / Discard).
struct CantripOutboxTranscript: View {
    enum Style {
        case cantrip
        case familiar
    }

    @ObservedObject var model: CantripRemoteModel
    let sessionID: String?
    var style: Style = .cantrip

    private var items: [CantripOutboxItem] {
        guard let sessionID else { return [] }
        return model.outboxItems(forSession: sessionID)
    }

    private var waitingForSignal: Bool {
        let profile = model.networkMonitor.currentProfile
        return !profile.isSatisfied || profile.usesWeakSignalTuning
    }

    var body: some View {
        if !items.isEmpty {
            ForEach(items) { item in
                CantripOutboxRow(
                    item: item,
                    style: style,
                    waitingForSignal: waitingForSignal,
                    onRetry: { model.retryOutboxItem(id: item.id) },
                    onRetrySync: { model.retryPostAckSync(forSession: item.sessionID) },
                    onDiscard: { model.discardOutboxItem(id: item.id) }
                )
                .id("outbox:\(item.id.uuidString)")
            }
        }
    }
}

/// Single-item wrapper for virtualized `UICollectionView` transcript rows so each outbox bubble
/// carries its exact `"outbox:<uuid>"` anchor ID for send-to-top transitions.
struct CantripOutboxItemView: View {
    @ObservedObject var model: CantripRemoteModel
    let item: CantripOutboxItem
    var style: CantripOutboxTranscript.Style = .cantrip

    private var waitingForSignal: Bool {
        let profile = model.networkMonitor.currentProfile
        return !profile.isSatisfied || profile.usesWeakSignalTuning
    }

    var body: some View {
        CantripOutboxRow(
            item: item,
            style: style,
            waitingForSignal: waitingForSignal,
            onRetry: { model.retryOutboxItem(id: item.id) },
            onRetrySync: { model.retryPostAckSync(forSession: item.sessionID) },
            onDiscard: { model.discardOutboxItem(id: item.id) }
        )
    }
}

private struct CantripOutboxRow: View {
    let item: CantripOutboxItem
    let style: CantripOutboxTranscript.Style
    let waitingForSignal: Bool
    let onRetry: () -> Void
    let onRetrySync: () -> Void
    let onDiscard: () -> Void

    @State private var confirmDiscard = false

    private var bubbleFill: Color {
        switch style {
        case .cantrip: CantripHomeTheme.userBubbleSurface
        case .familiar: Color(red: 0.24, green: 0.34, blue: 0.62)
        }
    }

    private var actionAccent: Color {
        switch style {
        case .cantrip: .accentColor
        case .familiar: Color(red: 0.96, green: 0.76, blue: 0.42)
        }
    }

    private var isDimmed: Bool {
        !item.isAcceptedOnHost && item.status != .failed
    }

    private var maxBubbleWidth: CGFloat {
        switch style {
        case .cantrip: 640
        case .familiar: 720
        }
    }

    private var quotedReplyModel: CantripRemoteMessageReply? {
        guard let preview = item.replyPreview else { return nil }
        return CantripRemoteMessageReply(
            messageID: item.replyTo?.messageID ?? item.id.uuidString,
            excerpt: preview.excerpt,
            author: preview.author,
            sourceSessionID: item.replyTo?.sourceSessionID,
            quote: item.replyTo?.quote
        )
    }

    var body: some View {
        HStack {
            Spacer(minLength: style == .cantrip ? 40 : 44)
            VStack(alignment: .trailing, spacing: 5) {
                if let quotedReply = quotedReplyModel {
                    CantripQuotedReplyView(replyTo: quotedReply)
                }

                if !item.images.isEmpty {
                    outboxImageStrip
                }

                if !item.visibleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    bubbleContent
                        .frame(maxWidth: maxBubbleWidth, alignment: .trailing)
                }

                statusRow
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("outbox.item.\(item.status.rawValue)")
        .confirmationDialog(
            "Discard unsent message?",
            isPresented: $confirmDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Message", role: .destructive) {
                onDiscard()
            }
            Button("Keep Waiting", role: .cancel) {}
        } message: {
            Text("This prompt hasn't reached your Mac yet and will be removed.")
        }
    }

    @ViewBuilder
    private var outboxImageStrip: some View {
        HStack(spacing: 6) {
            ForEach(item.images) { attachment in
                Group {
                    if let preview = attachment.preview {
                        #if os(iOS)
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFill()
                        #else
                        Image(nsImage: preview)
                            .resizable()
                            .scaledToFill()
                        #endif
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(bubbleFill.opacity(0.4))
                            .overlay {
                                Image(systemName: "photo")
                                    .foregroundStyle(.white.opacity(0.85))
                            }
                    }
                }
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                )
            }
        }
        .opacity(isDimmed ? 0.85 : 1.0)
        .accessibilityLabel("\(item.images.count) attached \(item.images.count == 1 ? "image" : "images")")
    }

    @ViewBuilder
    private var bubbleContent: some View {
        switch style {
        case .cantrip:
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: 16,
                bottomLeadingRadius: 16,
                bottomTrailingRadius: 5,
                topTrailingRadius: 16,
                style: .continuous
            )
            PromptTextView(text: item.visibleText, mentionStyle: .onAccent)
                .foregroundStyle(.white)
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(bubbleFill.opacity(isDimmed ? 0.82 : 1.0), in: shape)
                .overlay(
                    shape.strokeBorder(
                        (item.status == .failed || item.hasPostAckSyncDelay) ? Color.orange.opacity(0.8) : CantripHomeTheme.userBubbleBorder,
                        lineWidth: (item.status == .failed || item.hasPostAckSyncDelay) ? 1.2 : 1
                    )
                )
        case .familiar:
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            Text(CantripTabMentions.plain(item.visibleText))
                .font(.system(size: 15))
                .foregroundStyle(.white)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bubbleFill.opacity(isDimmed ? 0.82 : 1.0), in: shape)
                .overlay {
                    if item.status == .failed || item.hasPostAckSyncDelay {
                        shape.strokeBorder(Color.orange.opacity(0.8), lineWidth: 1.2)
                    }
                }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if item.isAcceptedOnHost {
            if item.isRetryingPostAckSync {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Sent · Retrying sync…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("outbox.item.retryingSync")
            } else if item.hasPostAckSyncDelay {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text("Sent · Sync delayed")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        Button("Retry") {
                            guard CantripSwipeTaps.allowsTap() else { return }
                            onRetrySync()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(actionAccent)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                        #endif
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("outbox.item.retrySync")
                    }
                    if let reason = item.postAckSyncError, !reason.isEmpty {
                        Text(reason)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("outbox.item.syncDelayed")
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Sent · Syncing…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            switch item.status {
            case .sending:
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Sending…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            case .queued:
                VStack(alignment: .trailing, spacing: 2) {
                    if let pausedReason = item.lastError, !pausedReason.isEmpty {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Image(systemName: "lock.trianglebadge.exclamationmark")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text("Paused · \(pausedReason)")
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        Label(
                            waitingForSignal ? "Queued · Waiting for signal" : "Queued · Waiting to send",
                            systemImage: "clock.arrow.circlepath"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    actionButtons(retryTitle: "Retry", discardTitle: "Discard")
                }
            case .failed:
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Text(item.lastError ?? "Couldn't send message.")
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.trailing)
                    }
                    actionButtons(retryTitle: "Retry", discardTitle: "Discard")
                }
            }
        }
    }

    private func actionButtons(retryTitle: String, discardTitle: String) -> some View {
        HStack(spacing: 12) {
            Button(retryTitle) {
                guard CantripSwipeTaps.allowsTap() else { return }
                onRetry()
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(actionAccent)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())

            Button(discardTitle, role: .destructive) {
                guard CantripSwipeTaps.allowsTap() else { return }
                confirmDiscard = true
            }
            .font(.caption)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
            .contentShape(Rectangle())
        }
    }
}
