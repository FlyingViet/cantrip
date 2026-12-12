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

struct CantripRemoteView: View {
    @EnvironmentObject var model: CantripRemoteModel
    @State var showSettings = false
    @State var showCantripMaintenance = false
    @State var draft = ""
    @State var deliveryMode: CantripDeliveryMode = .auto
    @State var renamingSession: CantripRemoteSession?
    @State var showTabs = false
    @State var chatAvailableHeight: CGFloat = 600
    @FocusState var composerFocused: Bool

    var body: some View {
        NavigationStack {
            Group {
                if model.isConfigured {
                    remoteContent
                } else {
                    CantripRemoteSetupView(model: model)
                }
            }
            .navigationTitle("Remote")
            .modifier(ChatNavigationActions(
                showsHorizontalBar: true,
                leading: {
                    ChatTabsButton(isEnabled: model.isConfigured && !model.isMutating) {
                        showTabs = true
                    }
                }, settings: {
                    ChatSettingsButton { showSettings = true }
                }, trailing: {
                    StableMenu(state: model.isConfigured) {
                        if model.isConfigured {
                            CantripLiveActivityToggle()
                        }
                        CantripMacMenuActions(remote: model, showingMaintenance: $showCantripMaintenance) {
                            composerFocused = false
                        }
                        Button { showSettings = true } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                    } label: {
                        ChatMenuIcon()
                    }
                    .equatable()
                    .accessibilityLabel("Remote menu")
                }
            ))
            .sheet(isPresented: $showSettings) {
                CantripRemoteSettingsSheet(model: model)
            }
            .sheet(item: $renamingSession) { session in
                CantripTabRenameSheet(model: model, session: session)
            }
            .sheet(item: $model.modelSettingsSession) { session in
                CantripSessionSettingsView(model: model, session: session, identity: model.usageIdentity)
            }
            .sheet(item: $model.inputRequestsSession) { session in
                CantripInputRequestsView(model: model, session: session)
            }
            .sheet(isPresented: $model.showingMCPServers) {
                CantripMCPServersView(remote: model, tabID: model.mcpServersTab)
            }
            .sheet(isPresented: $model.showingSkills) {
                CantripSkillsView(remote: model)
            }
            .sheet(isPresented: $model.showingBackends) {
                CantripBackendsView(remote: model)
            }
            .sheet(isPresented: $model.showingMacAccess) {
                NavigationStack { CantripMacAccessView(remote: model) }
            }
            .sheet(isPresented: $showCantripMaintenance) {
                CantripMaintenanceSheet(remote: model)
            }
        }
        .cantripTabDrawer(
            isPresented: $showTabs,
            isEnabled: model.isConfigured && (!model.isMutating || model.isReorderingTabs)
        ) {
            CantripSessionDrawer(
                model: model,
                onDismiss: { showTabs = false },
                onSelect: { id in Task { await model.selectSession(id) } },
                onCreate: { Task { await model.createSession() } },
                onRename: { renamingSession = $0 },
                onClose: { id in Task { await model.closeSession(id) } }
            )
        }
        .onChange(of: showTabs) { _, showing in
            if showing { composerFocused = false }
        }
        .modifier(ChatDisplayObserver())
    }

    var remoteContent: some View {
        VStack(spacing: 0) {
            connectionBanner
            CantripDetailNotice(model: model)
                .padding(.horizontal)
            Divider()
            sessionPicker
            Divider()
            if model.selectedSession != nil {
                sessionControls
                Divider()
                CantripRemoteTranscript(model: model)
                Divider()
                composer
            } else {
                ContentUnavailableView {
                    Label("No Remote Sessions", systemImage: "rectangle.stack.badge.plus")
                } description: {
                    Text("Create a session in Cantrip or start one here.")
                } actions: {
                    Button("Create Session") {
                        Task { await model.createSession() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isMutating)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            chatAvailableHeight = $0
        }
    }

    var connectionBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(model.isConnected ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(model.connectionLabel)
                    .font(.caption.weight(.semibold))
                Text(model.endpointHost)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                // Polling keeps the sessions current; this shows while it reads.
                if model.isRefreshing {
                    ProgressView().controlSize(.small)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(model.connectionLabel)

            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.thinMaterial)
    }

    var sessionPicker: some View {
        CantripSessionBar(
            sessions: model.sessions,
            selectedSessionID: model.selectedSessionID,
            deliveryMode: $deliveryMode,
            isMutating: model.isMutating
        ) {
            showTabs = true
        } actions: {
            if let session = model.selectedSession {
                sessionActions(session)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    func sessionActions(_ session: CantripRemoteSession) -> some View {
        CantripTabActions(model: model, session: session,
            onRename: { renamingSession = session },
            onClose: { Task { await model.closeSession(session.id) } })
    }

    var sessionControls: some View {
        HStack(spacing: 12) {
            if let session = model.selectedSession {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.status ?? (session.isStreaming ? "Working…" : "Ready"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if session.queuedCount > 0 {
                        Text("\(session.queuedCount) queued")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if CantripContinue.showsTabResume(session) {
                    Button("Resume") {
                        Task { await model.resume() }
                    }
                    .buttonStyle(.bordered)
                    .disabled(model.isMutating)
                }
                Button {
                    Task { await model.newConversation() }
                } label: {
                    Label("New", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .disabled(session.isStreaming || model.isMutating || session.isLocked == true)
                .accessibilityLabel("Start new conversation")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    var composer: some View {
        VStack(spacing: 8) {
            if let status = model.selectedSession?.deliveryStatus {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ChatComposer {
                EmptyView()
            } message: {
                TextField(CantripInputComposer.placeholder(for: model.chatInputRequest, mode: deliveryMode),
                          text: $draft, axis: .vertical)
                    .focused($composerFocused)
                    .textFieldStyle(.plain)
                    .lineLimit(1...5)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .disabled(model.isMutating || !composerAcceptsText)
                    .submitLabel(.send)
                    .onSubmit { submit() }
            } trailing: {
                CantripStopButton(
                    session: model.selectedSession,
                    isConnected: model.isConnected,
                    isMutating: model.isMutating,
                    isStopping: model.stoppingSessionID != nil
                        && model.stoppingSessionID == model.selectedSessionID,
                    iconOnly: true
                ) { id in
                    Task { await model.stop(sessionID: id) }
                }
                Button(action: submit) {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .frame(width: 44, height: 44)
                }
                .disabled(
                    model.isMutating
                        || !composerAcceptsText
                        || model.selectedSessionID == nil
                        || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
                .accessibilityLabel(deliveryMode == .auto && model.chatInputRequest != nil ? "Send reply" : "Send prompt")
            } accessory: {
                CantripInputComposer(
                    model: model, deliveryMode: deliveryMode,
                    maxHeight: min(320, max(72, chatAvailableHeight * 0.45))
                )
            }
        }
        .padding()
        .background(.ultraThinMaterial)
    }

    var composerAcceptsText: Bool {
        CantripInputComposer.acceptsText(for: model.chatInputRequest, mode: deliveryMode)
    }

    func submit() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, composerAcceptsText, !model.isMutating else { return }
        Task {
            if await model.send(prompt, mode: deliveryMode) {
                draft = ""
                deliveryMode = .auto
            }
        }
    }
}

struct CantripRemoteTranscript: View {
    @ObservedObject var model: CantripRemoteModel
    @State var followsBottom = true
    @State var userIsScrolling = false
    @State var scrollPhase = ScrollPhase.idle
    @State var scrollPosition = ScrollPosition(idType: String.self, edge: .bottom)
    @State var prependAnchor = HistoryPrependAnchor()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                CantripHistoryControls(model: model)
                ForEach(model.selectedSession?.transcript ?? []) { message in
                    CantripRemoteMessageBubble(
                        message: message, model: model, sessionID: model.selectedSession?.id ?? ""
                    )
                        .id(message.id)
                    if message.isPreview == true {
                        CantripMessageDetailsButton(model: model, message: message,
                                                    sessionID: model.selectedSession?.id ?? "")
                    }
                }
                CantripInputTranscript(model: model)
                Color.clear
                    .frame(height: 1)
                    .id("remote-transcript-bottom")
            }
            .scrollTargetLayout()
            .padding()
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.interactively)
        .onUpwardHistoryScroll(prependRevision: model.historyPrependRevision) {
            model.requestOlderMessages()
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height - geometry.visibleRect.maxY < 72
        } action: { _, isNearBottom in
            if userIsScrolling {
                followsBottom = isNearBottom
            }
        }
        .onScrollPhaseChange { oldPhase, newPhase, context in
            let endedUserScroll = newPhase == .idle
                && (oldPhase == .tracking
                    || oldPhase == .interacting
                    || oldPhase == .decelerating)
            userIsScrolling = newPhase == .tracking
                || newPhase == .interacting
                || newPhase == .decelerating
            scrollPhase = newPhase
            if newPhase == .idle, model.historyPrependAnchor != nil {
                let settled = HistoryScrollGeometry(context.geometry, prependRevision: model.historyPrependRevision)
                if let target = prependAnchor.target(previous: settled, current: settled, userIsScrolling: false) {
                    scrollPosition.scrollTo(y: target)
                }
            }
            if endedUserScroll {
                followsBottom = context.geometry.contentSize.height
                    - context.geometry.visibleRect.maxY < 72
            }
        }
        .onChange(of: model.selectedSessionID) { _, _ in
            followsBottom = true
            scrollPosition.scrollTo(edge: .bottom)
        }
        .onChange(of: model.transcriptRevision) { _, _ in
            guard followsBottom, !model.isLoadingHistory else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                scrollPosition.scrollTo(edge: .bottom)
            }
        }
        .onScrollGeometryChange(for: HistoryScrollGeometry.self) { geometry in
            HistoryScrollGeometry(geometry, prependRevision: model.historyPrependRevision)
        } action: { previous, current in
            guard model.historyPrependAnchor != nil,
                  let target = prependAnchor.target(previous: previous, current: current,
                                                    userIsScrolling: scrollPhase.isFingerDriven,
                                                    momentum: scrollPhase.isMomentum) else { return }
            followsBottom = false
            scrollPosition.scrollTo(y: target)
        }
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

struct CantripRemoteSetupView: View {
    @ObservedObject var model: CantripRemoteModel

    var body: some View {
        Form {
            Section {
                Label("Connect to Cantrip", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.headline)
                Text("Enter the pairing token from Cantrip. Cantrip Agent prefers your saved Tailscale Serve URL, even on the same local network. Direct LAN is used if Tailscale is unavailable or no URL is saved.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            CantripRemoteSettingsSection(model: model)
        }
    }
}

struct CantripRemoteSettingsSection: View {
    @ObservedObject var model: CantripRemoteModel

    var body: some View {
        ServerSettingsSections(
            servers: model.servers,
            canChangeSelection: !model.isMutating,
            add: { try model.addServer($0) },
            select: { try await model.selectServer($0) },
            remove: model.removeServer,
            reenter: { try await model.reenterCredential($1, for: $0) }
        )
        if let error = model.errorMessage {
            Section {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
    }
}

struct CantripRemoteSettingsSheet: View {
    @ObservedObject var model: CantripRemoteModel
    @Environment(\.dismiss) var dismiss

    var body: some View {
        NavigationStack {
            Form {
                CantripRemoteSettingsSection(model: model)
            }
            .navigationTitle("Remote Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

#if os(iOS)
enum CantripRemoteTabIcon {
    static func image(connected: Bool) -> UIImage {
        let size = CGSize(width: 30, height: 26)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { context in
            let symbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
            let symbol = UIImage(
                systemName: "antenna.radiowaves.left.and.right",
                withConfiguration: symbolConfiguration
            )?.withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
            symbol?.draw(in: CGRect(x: 2, y: 4, width: 21, height: 19))

            let dotRect = CGRect(x: 21, y: 2, width: 7, height: 7)
            context.cgContext.setFillColor(
                (connected ? UIColor.systemGreen : UIColor.systemGray).cgColor
            )
            context.cgContext.fillEllipse(in: dotRect)
            context.cgContext.setStrokeColor(UIColor.systemBackground.cgColor)
            context.cgContext.setLineWidth(1)
            context.cgContext.strokeEllipse(in: dotRect.insetBy(dx: 0.5, dy: 0.5))
        }
        return image.withRenderingMode(.alwaysOriginal)
    }
}
#endif
