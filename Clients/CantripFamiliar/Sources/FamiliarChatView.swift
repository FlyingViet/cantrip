import MarkdownUI
import SwiftUI

/// Calm 1:1 personal agent conversation connected to Cantrip Home—free of dev tabs, terminals,
/// or worktrees—with inline rich Cards and one-tap Space launch cards whenever Familiar builds a Space.
struct FamiliarChatView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.chatDisplayTraits) private var displayTraits

    @State private var draft = ""
    @State private var isSending = false
    @FocusState private var composerFocused: Bool

    private var messages: [CantripRemoteMessage] {
        remote.selectedSession?.messages ?? []
    }

    private var isStreaming: Bool {
        remote.selectedSession?.isStreaming == true
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Color.white.opacity(0.08))
            if let err = remote.detailError ?? remote.errorMessage, !err.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.85))
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Retry") {
                        Task {
                            await remote.selectFamiliar()
                            await store.refreshAll(silent: true)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.14))
            }
            transcript
            Divider().overlay(Color.white.opacity(0.08))
            composer
        }
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
        .onAppear {
            consumePendingPrompt()
            Task {
                if remote.isConfigured && !remote.isFamiliarSelected {
                    await remote.selectFamiliar()
                }
            }
        }
        .onChange(of: store.pendingChatPrompt) { _, _ in
            consumePendingPrompt()
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                .frame(width: 34, height: 34)
                .background(Color(red: 0.96, green: 0.76, blue: 0.42).opacity(0.16), in: Circle())

            VStack(alignment: .leading, spacing: 1) {
                Text("Familiar")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                Text(isStreaming ? "Thinking…" : (remote.isConnected ? "Connected to \(remote.servers.selected?.name ?? "Mac")" : "Offline"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if !displayTraits.hasDuoBar {
                Button {
                    store.showingVoiceMode = true
                } label: {
                    Image(systemName: "waveform")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .disabled(!remote.isConfigured)
                .accessibilityLabel("Start live voice mode")
                .accessibilityIdentifier("familiar.chat.voice")

                Button {
                    store.showingNewSpaceSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .accessibilityLabel("Create a Space")

                Button {
                    store.showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .accessibilityLabel("Settings")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, displayTraits.isFolded && displayTraits.isLandscape ? 6 : 10)
    }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if messages.isEmpty {
                        chatEmptyState
                    } else {
                        ForEach(messages) { message in
                            FamiliarMessageRow(
                                message: message,
                                spaces: store.spaces,
                                remote: remote,
                                onOpenSpace: { id in store.openSpace(id: id) }
                            )
                            .id(message.id)
                        }
                    }
                    Color.clear.frame(height: 8).id("chat-bottom")
                }
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("chat-bottom", anchor: .bottom)
                }
                Task { await store.refreshAll(silent: true) }
            }
            .onChange(of: messages.last?.text) { _, _ in
                proxy.scrollTo("chat-bottom", anchor: .bottom)
            }
        }
    }

    private var chatEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 32))
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
            Text("Talk to Familiar")
                .font(.headline)
                .foregroundStyle(.white)
            Text("Ask for help with your schedule, messages, bills, or ask Familiar to build a live interactive Space.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 56)
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("Message Familiar…", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($composerFocused)
                .textFieldStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .foregroundStyle(.white)
                .accessibilityIdentifier("familiar.chat.composer")

            if isStreaming {
                Button {
                    guard let id = remote.selectedSessionID else { return }
                    Task { _ = await remote.stop(sessionID: id) }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .background(Color.red.opacity(0.85), in: Circle())
                }
                .accessibilityLabel("Stop response")
            } else {
                Button {
                    submitDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(width: 40, height: 40)
                        .background(
                            draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? Color.white.opacity(0.18)
                                : Color(red: 0.96, green: 0.76, blue: 0.42),
                            in: Circle()
                        )
                }
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending || !remote.isConfigured)
                .accessibilityLabel("Send message")
                .accessibilityIdentifier("familiar.chat.send")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(red: 0.07, green: 0.078, blue: 0.115))
        .familiarKeepKeyboardOnTap()
    }

    private func consumePendingPrompt() {
        guard let pending = store.pendingChatPrompt, !pending.isEmpty else { return }
        store.pendingChatPrompt = nil
        if pending.hasSuffix(": ") {
            draft = pending
            composerFocused = true
        } else {
            draft = pending
            submitDraft()
        }
    }

    private func submitDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        draft = ""
        isSending = true
        Task {
            defer { isSending = false }
            if remote.selectedSession == nil || (!remote.isFamiliarSelected && !remote.isHomeSelected) {
                await remote.selectFamiliar()
            }
            let targetID = remote.selectedSession?.id ?? remote.selectedSessionID ?? CantripFamiliarIdentity.sessionID
            let sent = await remote.send(text, mode: .auto, sessionID: targetID)
            if !sent {
                if draft.isEmpty { draft = text }
                store.showToast(remote.errorMessage ?? remote.detailError ?? "Couldn't send message")
                return
            }
            await store.refreshAll(silent: true)
        }
    }
}

private struct FamiliarMessageRow: View {
    let message: CantripRemoteMessage
    let spaces: [CantripSpaceSummary]
    @ObservedObject var remote: CantripRemoteModel
    let onOpenSpace: (String) -> Void

    private var isUser: Bool { message.role == "user" }

    /// Detects Cantrip's Space confirmation lines ("Space ready: **Name**" / "Space updated: **Name**")
    /// and matches them to a live Space so the user gets a one-tap Launch button inline in Chat.
    private var mentionedSpaces: [CantripSpaceSummary] {
        guard !isUser else { return [] }
        let lower = message.text.lowercased()
        guard lower.contains("space ready:") || lower.contains("space updated:") else { return [] }
        return spaces.filter { space in
            message.text.localizedCaseInsensitiveContains("**\(space.name)**")
        }
    }

    var body: some View {
        VStack(alignment: isUser ? .trailing : .leading, spacing: 8) {
            if isUser {
                Text(message.text)
                    .font(.system(size: 15))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.24, green: 0.34, blue: 0.62), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .frame(maxWidth: 540, alignment: .trailing)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Markdown(message.text)
                            .markdownTextStyle {
                                ForegroundColor(.white.opacity(0.93))
                                FontSize(15)
                            }
                            .textSelection(.enabled)
                    }

                    ForEach(mentionedSpaces) { space in
                        Button {
                            onOpenSpace(space.id)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: space.symbol)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color(hex: space.accent) ?? .accentColor)
                                    .frame(width: 34, height: 34)
                                    .background((Color(hex: space.accent) ?? .accentColor).opacity(0.18), in: RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Open \(space.name)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                    Text("Launch interactive Space")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.forward.app")
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if let cards = message.cards, !cards.isEmpty {
                        CantripCardStack(cards: cards, remote: remote)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}
