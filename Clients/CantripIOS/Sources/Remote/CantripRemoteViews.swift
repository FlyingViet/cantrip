import Foundation
import MarkdownUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum CantripAccessibility {
    @MainActor
    static func announce(_ message: String) {
        AccessibilityNotification.Announcement(message).post()
    }
}

/// Top-of-transcript status for paged history. Older pages load automatically while
/// scrolling, so this only shows progress, or a retry after a failed page.
struct CantripHistoryControls: View {
    @ObservedObject var model: CantripRemoteModel
    @AccessibilityFocusState var accessibilityFocused: Bool

    var body: some View {
        if model.selectedSession?.supportsPagedHistory == true {
            let hasOlder = model.selectedSession?.hasOlderMessages == true
            Group {
                if let error = model.olderHistoryError {
                    HStack(spacing: 12) {
                        // A retry shows progress in place, keeping Retry where it was.
                        Group {
                            if model.isLoadingHistory {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading older messages…")
                                }
                            } else {
                                Text(error)
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(CantripReasoningFormat.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Retry") { Task { await model.loadOlderMessages() } }
                            .buttonStyle(.bordered)
                            .frame(minHeight: 44)
                            .disabled(model.isLoadingHistory || model.isMutating)
                            .accessibilityLabel("Retry loading older messages")
                            .accessibilityIdentifier("cantrip.retryOlderMessages")
                    }
                } else {
                    // Always laid out while history is paged, so showing or hiding progress
                    // (or reaching the start) never shifts the messages being read.
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Loading older messages…")
                    }
                    .font(.caption)
                    .foregroundStyle(CantripReasoningFormat.secondaryText)
                    .opacity(hasOlder && model.isLoadingHistory ? 1 : 0)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(model.isLoadingHistory ? "Loading older messages" : "Earlier messages")
                    .accessibilityHint("Older messages load automatically.")
                    .accessibilityAction { model.requestOlderMessages() }
                    .accessibilityFocused($accessibilityFocused)
                    .accessibilityHidden(!hasOlder)
                    .accessibilityIdentifier("cantrip.olderMessagesStatus")
                }
            }
            // VoiceOver readers reaching the top get the next page without an extra action.
            .onChange(of: accessibilityFocused) { _, focused in
                if focused { model.requestOlderMessages() }
            }
        }
    }
}

struct CantripDetailNotice: View {
    @ObservedObject var model: CantripRemoteModel

    var body: some View {
        if let error = model.detailError {
            VStack(alignment: .leading, spacing: 6) {
                Text(error).font(.caption).foregroundStyle(.orange)
                Button("Retry conversation") { Task { await model.refreshNow() } }
                    .font(.caption)
                    .disabled(model.isRefreshing)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

extension EnvironmentValues {
    /// Loads a remote step's input and output when its row opens; nil where steps always come whole.
    @Entry var cantripStepDetails: (@MainActor (CantripRemoteStepRef) async throws -> CantripRemoteActivity)? = nil
}

/// A tab whose conversation is still on its way: its name and a spinner, or why it failed with Retry
/// (the poll keeps retrying too).
struct CantripTabLoadingState: View {
    @ObservedObject var model: CantripRemoteModel
    let title: String

    var body: some View {
        Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
        if let error = model.detailError {
            Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Retry") { Task { await model.refreshNow() } }
                .buttonStyle(.borderedProminent)
                .disabled(model.isRefreshing)
                .padding(.top, 4)
        } else {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading this tab…").font(.callout).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("tab.loading")
        }
    }
}

struct CantripMessageDetailsButton: View {
    @ObservedObject var model: CantripRemoteModel
    let message: CantripRemoteMessage
    let sessionID: String
    @State var presented = false

    var body: some View {
        Button("Load full message and details") { presented = true }
            .font(.caption)
            .sheet(isPresented: $presented) {
                CantripMessageDetails(model: model, sessionID: sessionID, messageID: message.id)
            }
            .onChange(of: model.usageIdentity) { _, _ in presented = false }
    }
}

struct CantripMessageDetails: View {
    @ObservedObject var model: CantripRemoteModel
    let sessionID: String
    let messageID: String
    @Environment(\.dismiss) var dismiss
    @State var message: CantripRemoteMessage?
    @State var error: String?
    @State var attempt = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                if let message {
                    CantripRemoteMessageBubble(message: message, model: model, sessionID: sessionID)
                        .padding()
                } else if let error {
                    VStack(spacing: 12) {
                        Text(error)
                        Button("Retry") { attempt += 1 }
                    }.padding()
                } else {
                    ProgressView("Loading full message...").padding()
                }
            }
            .navigationTitle("Message details")
            .toolbar { Button("Done") { dismiss() } }
            .task(id: attempt) {
                error = nil
                do {
                    message = try await model.fullMessage(sessionID: sessionID, messageID: messageID)
                } catch is CancellationError {
                    return
                } catch {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

struct CantripRemoteMessageBubble: View {
    let message: CantripRemoteMessage
    @ObservedObject var model: CantripRemoteModel
    let sessionID: String

    var body: some View {
        if message.isFreshStart {
            CantripFreshStartDivider(text: message.text)
        } else if message.role == "user",
                  let notice = CantripAutomatedNotice.resolve(text: message.presentedText, metadata: message.automatedNotice) {
            VStack(alignment: .leading, spacing: 4) {
                CantripAutomatedNoticeRow(
                    notice: notice,
                    messageID: message.id,
                    clock: CantripActivityTimeFormat.clock(message.createdAt),
                    images: (message.images ?? []).filter { !ChatMessageImage.validPreviewID($0.id) }
                        .map { $0.inSession(sessionID) },
                    remote: model
                )
                if let usage = message.promptUsage {
                    CantripPromptUsageLine(usage: usage)
                }
                if let privacy = message.privacy, privacy.isVisible {
                    CantripPrivacyBadgeView(badge: privacy)
                }
            }
        } else {
            bubble
        }
    }

    var bubble: some View {
        HStack {
            if message.role == "user" { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 8) {
                Text(message.author ?? message.role.capitalized)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                CantripTurnEndLine(end: message.turnEnd)
                if !message.thinking.isEmpty {
                    DisclosureGroup("Reasoning") {
                        Text(message.thinking)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, 3)
                    }
                    .font(.caption)
                }
                if let subagents = message.subagents, !subagents.isEmpty {
                    CantripSubagentStack(remote: model, sessionID: sessionID, subagents: subagents)
                }
                if !message.presentedText.isEmpty {
                    if message.role == "user" {
                        PromptTextView(text: message.presentedText)
                    } else if message.isLocalPrivate == true {
                        ChatAssistantText(text: message.presentedText, images: [], remote: model, loadsImages: false)
                    } else {
                        ChatAssistantText(
                            text: message.presentedText,
                            images: (message.images ?? []).map { $0.inSession(sessionID) }, remote: model
                        )
                    }
                }
                ChatImageGallery(
                    images: (message.images ?? []).filter { !ChatMessageImage.validPreviewID($0.id) }
                        .map { $0.inSession(sessionID) }, remote: model
                )
                ForEach(message.activities) { activity in
                    Label {
                        Text("\(activity.toolName): \(activity.title)")
                            .lineLimit(2)
                    } icon: {
                        Image(systemName: activity.state == "running"
                              ? "progress.indicator" : activityIcon(activity.state))
                    }
                    .font(.caption2)
                    .foregroundStyle(activity.state == "failed" ? .orange : .secondary)
                    if activity.input != nil || activity.output != nil {
                        DisclosureGroup("Tool details") {
                            if let input = activity.input { PromptTextView(text: input) }
                            if let output = activity.output { PromptTextView(text: output) }
                        }
                        .font(.caption)
                    }
                }
                if message.role == "user", let usage = message.promptUsage {
                    CantripPromptUsageLine(usage: usage)
                }
                if message.role == "user", let privacy = message.privacy, privacy.isVisible {
                    CantripPrivacyBadgeView(badge: privacy)
                }
            }
            .padding(11)
            .background(background, in: RoundedRectangle(cornerRadius: 14))
            .textSelection(.enabled)
            if message.role != "user" { Spacer(minLength: 36) }
        }
    }

    var background: Color {
        switch message.role {
        case "user": return Color.accentColor.opacity(0.24)
        case "error": return Color.red.opacity(0.16)
        default: return Color(.secondarySystemBackground)
        }
    }

    func activityIcon(_ state: String) -> String {
        switch state {
        case "succeeded": return "checkmark.circle"
        case "failed": return "exclamationmark.triangle"
        case "cancelled": return "xmark.circle"
        default: return "circle"
        }
    }
}
