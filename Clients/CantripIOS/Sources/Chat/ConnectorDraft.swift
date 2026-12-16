import SwiftUI

/// The composer remains the only owner of attachment data and the only send path.
struct ConnectorDraft: Equatable {
    let identity: UUID
    let key: String
    let sessionID: String
    var text: String
    let role: String
    var agentID: String?
    var backend: String?
    var images: [UUID] = []
    var video: UUID?
    var files: [UUID] = []
    var browser: UUID?
    var reply: CantripMessageReplyDraft?
    var mentions: [CantripTabMention] = []
    var macContext: CantripMacContext?

    var attachmentCount: Int {
        let media = images.count + files.count + (video == nil ? 0 : 1)
        return media + (browser == nil ? 0 : 1) + (macContext == nil ? 0 : 1)
    }

    @MainActor
    static func capture(remote: CantripRemoteModel, home: Bool, key: String, sessionID: String,
                        text: String, images: [ChatImageAttachment]?, video: ChatVideoAttachment?,
                        files: [ChatFileAttachment]?, reply: CantripMessageReplyDraft?,
                        mentions: [CantripTabMention]?, macContext: CantripMacContext? = nil) -> Self {
        let agentID = home ? nil : remote.selectedAgentID ?? remote.selectedSession?.specialistAgentID
        return Self(
            identity: remote.usageIdentity, key: key, sessionID: sessionID, text: text,
            role: home ? "home" : agentID == nil ? "tabs" : "agents",
            agentID: agentID, backend: remote.selectedSession?.backend,
            images: images?.map(\.id) ?? [], video: video?.id,
            files: files?.map(\.id) ?? [], browser: remote.browserContextDraft(for: sessionID)?.id,
            reply: reply, mentions: mentions ?? [], macContext: macContext
        )
    }

    static func suggestsLinear(_ text: String) -> Bool {
        guard !text.hasPrefix("/") else { return false }
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
        return words.contains("linear") && !words.isDisjoint(with: [
            "issue", "issues", "ticket", "tickets", "bug", "bugs", "project", "projects", "sprint",
            "cycle", "backlog", "roadmap", "task", "tasks", "workspace", "assigned", "triage"
        ])
    }

    var needsWrites: Bool {
        text.range(of: #"\b(create|add|open|make|file|post|update|edit|delete|assign|move|close|comment|change|write|submit)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    func ready(in snapshot: CantripMCPSnapshot) -> CantripMCPServer? {
        guard snapshot.canConnect else { return nil }
        return snapshot.accounts.first { server in
            guard let grant = server.connector, grant.listing.isLinear, server.connectorReady,
                  !needsWrites || !grant.readOnly, server.isEnabled(forRole: role),
                  snapshot.tabDisabled?.contains(server.name) != true,
                  backend.map({ !server.disabledBackends.contains($0) }) ?? true else { return false }
            if role == "agents" {
                guard let agentID, let id = UUID(uuidString: agentID) else { return false }
                return grant.agentIDs.contains(id)
            }
            return true
        }
    }
}

struct ConnectorPrompt: Identifiable {
    let id = UUID()
    let draft: ConnectorDraft

    static func consume(_ id: UUID, pending: inout ConnectorPrompt?, current: ConnectorDraft?) -> Bool {
        guard let prompt = pending, prompt.id == id else { return false }
        pending = nil
        return prompt.draft == current
    }
}

extension ChatView {
    var connectorDraft: ConnectorDraft? {
        guard vm.activeLane.usesCantripRemote, let sessionID = remote.selectedSessionID else { return nil }
        let key = remoteDraftKey(sessionID)
        return .capture(remote: remote, home: vm.activeLane == .home, key: key, sessionID: sessionID,
                        text: input, images: imageDrafts[key], video: videoDrafts[key], files: fileDrafts[key],
                        reply: replyDrafts[key], mentions: mentionDrafts[key])
    }

    func reviewLinear(_ prompt: ConnectorPrompt) -> some View {
        LinearPromptView(remote: remote, draft: prompt.draft) {
            guard ConnectorPrompt.consume(prompt.id, pending: &connectorPrompt, current: connectorDraft) else { return }
            submitComposer()
        }
    }
}

struct LinearPromptView: View {
    @StateObject private var store: ConnectorsStore
    @Environment(\.dismiss) private var dismiss
    @State private var review: ConnectorReviewTarget?
    @State private var checking = false
    @State private var sending = false
    @AccessibilityFocusState private var readyFocused: Bool
    let draft: ConnectorDraft
    let send: () -> Void

    init(remote: CantripRemoteModel, draft: ConnectorDraft, send: @escaping () -> Void) {
        _store = StateObject(wrappedValue: ConnectorsStore(remote: remote, tabID: draft.sessionID))
        self.draft = draft
        self.send = send
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Unsent draft") {
                    Text(verbatim: draft.text).fixedSize(horizontal: false, vertical: true)
                    if draft.attachmentCount > 0 {
                        Label("\(draft.attachmentCount) attached", systemImage: "paperclip")
                    }
                    Text("Your draft stays here until you send it. Connecting won’t send a message or create an issue.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                ConnectorFeedback(store: store)
                if let snapshot = store.snapshot {
                    if let ready = draft.ready(in: snapshot), let grant = ready.connector, store.error == nil {
                        Section {
                            Label("Linear · \(grant.account) is ready", systemImage: "checkmark.circle")
                                .accessibilityFocused($readyFocused)
                                .onAppear { readyFocused = true }
                            Text(grant.accessLabel)
                            if draft.role == "agents" { Text("Your agent’s own tool policy still applies.") }
                            Button("Send Original Message") { submit() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("connectors.sendOriginal")
                        }
                    } else if snapshot.supportsConnectors == true {
                        suggestion(snapshot)
                    } else {
                        Text("Update Cantrip on your Mac to connect Linear.")
                    }
                } else if store.error == nil {
                    ProgressView("Checking Linear on your Mac…")
                }
                if store.error != nil || store.snapshot.map({ draft.ready(in: $0) == nil }) == true {
                    Button("Send Without Connecting") { submit() }
                }
            }
            .formStyle(.grouped)
            .disabled(sending || checking)
            .navigationTitle("Use Linear?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .task { await refresh() }
            .sheet(item: $review, onDismiss: { Task { await refresh() } }) { target in
                ConnectorReview(store: store, target: target, role: draft.role, needsWrites: draft.needsWrites)
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 380, idealHeight: 560)
        #endif
    }

    @ViewBuilder
    private func suggestion(_ snapshot: CantripMCPSnapshot) -> some View {
        Section("Connect Linear") {
            if !snapshot.canConnect {
                Text("Turn on MCP sharing on your Mac to connect Linear.")
            } else {
                let accounts = snapshot.accounts.filter { $0.connector?.listing.isLinear == true }
                if !accounts.isEmpty {
                    Text("Review sign-in, account permissions, backend and access for this conversation.")
                }
                if draft.needsWrites { Text("Creating or changing issues requires write access.") }
                ForEach(accounts) { server in
                    Button("Review \(server.connector?.account ?? server.name) · \(CantripMCPServersView.status(server))") {
                        review = .account(server)
                    }
                }
                if let listing = snapshot.directory?.first(where: \.isLinear) {
                    Button { review = .add(listing) } label: {
                        Label(accounts.isEmpty ? "Review Linear Connection" : "Add Another Account", systemImage: listing.symbol)
                    }
                    .accessibilityIdentifier("connectors.linear.review")
                } else {
                    Text("Linear isn’t in the Mac’s directory. Refresh the MCP Registry in Settings › Tools & Integrations › Connectors.")
                }
            }
            Button("Check Again") { Task { await refresh() } }
        }
    }

    private func refresh() async {
        checking = true
        await store.load()
        checking = false
    }

    private func submit() {
        guard !sending, !checking else { return }
        sending = true
        send()
    }
}
