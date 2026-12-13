import SwiftUI
import AppKit
import Combine

extension LauncherView {
    // MARK: - Terminal mode

    var terminalView: some View {
        VStack(spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    Text(shell.output.isEmpty
                         ? "Session terminal — agent commands and output appear here automatically.\nRun your own commands below; cd, exports, and variables persist."
                         : shell.output)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(shell.output.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("term-end")
                }
                .frame(maxHeight: lowerSectionMaxHeight)
                .onChange(of: shell.output) {
                    proxy.scrollTo("term-end", anchor: .bottom)
                }
            }
            HStack(spacing: 6) {
                Text("$")
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                TextField("command", text: $terminalCommand)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        if press.key == .upArrow {
                            navigateTerminalHistory(backward: true)
                            return .handled
                        }
                        if press.key == .downArrow {
                            navigateTerminalHistory(backward: false)
                            return .handled
                        }
                        if press.key == KeyEquivalent("c"),
                           press.modifiers.contains(.control) {
                            if shell.isRunning {
                                shell.interrupt()
                            } else if shell.hasAgentCommandRunning {
                                session.cancel()
                            } else {
                                terminalCommand = ""
                                resetTerminalHistoryNavigation()
                            }
                            return .handled
                        }
                        return .ignored
                    }
                    .onSubmit(submitTerminalCommand)
                if shell.isRunning || shell.hasAgentCommandRunning {
                    ProgressView().controlSize(.mini)
                }
                Button("Clear") { shell.clear() }
                    .font(.caption)
                Button(action: { shell.restart() }) {
                    Image(systemName: "arrow.counterclockwise.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Restart the manual shell (kills its running command)")
            }
        }
        .padding(12)
    }

    func submitTerminalCommand() {
        guard !session.isLocalPrivate else {
            session.tabActionError = "Shell commands and tools are disabled in Private Local."
            return
        }
        let command = terminalCommand.trimmingCharacters(in: .whitespaces)
        guard !command.isEmpty else { return }
        shell.run(command, workdir: session.workdir)
        terminalCommand = ""
        resetTerminalHistoryNavigation()
    }

    func navigateTerminalHistory(backward: Bool) {
        let history = shell.commandHistory
        guard !history.isEmpty else { return }

        if backward {
            if let index = terminalHistoryIndex {
                terminalHistoryIndex = max(0, index - 1)
            } else {
                terminalHistoryDraft = terminalCommand
                terminalHistoryIndex = history.count - 1
            }
        } else if let index = terminalHistoryIndex {
            if index < history.count - 1 {
                terminalHistoryIndex = index + 1
            } else {
                terminalHistoryIndex = nil
                terminalCommand = terminalHistoryDraft
                return
            }
        } else {
            return
        }

        if let index = terminalHistoryIndex {
            terminalCommand = history[index]
        }
    }

    func resetTerminalHistoryNavigation() {
        terminalHistoryIndex = nil
        terminalHistoryDraft = ""
    }

    // MARK: - Usage dashboard

    func money(_ value: Double) -> String {
        value < 0.1 ? String(format: "$%.3f", value) : String(format: "$%.2f", value)
    }

    var claudeMonthSpend: Double {
        usage.summary(days: 30)[BackendKind.claudeCode.rawValue]?.costUSD ?? 0
    }

    var usageView: some View {
        VStack(alignment: .leading, spacing: 12) {
            ClaudeUsageView(usage: usage)
            if usage.copilotUsage.antigravity != nil { AntigravityUsageView(usage: usage) }
            if usage.copilotUsage.codex != nil { CodexUsageView(usage: usage) }
            CopilotUsageView(usage: usage)
            if settings.openAIEndpointEnabled || !EndpointUsageLedger.shared.consumers().isEmpty {
                EndpointUsageView(ledger: .shared, settings: settings)
            }
            TierUsageView(usage: usage)
            if claudeMonthSpend > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "dollarsign.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Text("Claude spend: \(money(claudeMonthSpend)) in the last 30 days")
                        .font(.callout)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "cpu")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("Local (\(settings.localModel)): free — runs on your hardware")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Text("Claude figures come from its CLI. Copilot allowance comes from the Mac's signed-in Copilot account, not billing reports.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func selectionChip(_ selection: SelectionContext) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "text.quote")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            Text("\(selection.text.count) chars from \(selection.appName):")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(selection.text.prefix(70).replacingOccurrences(of: "\n", with: " "))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer()
            Button(action: { session.selectionContext = nil }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    func replyChip(_ target: MessageReplyReference) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowshape.turn.up.left")
                .font(.caption)
                .foregroundStyle(Color.accentColor)
            Text("Replying to \(target.author.flatMap { $0.isEmpty ? nil : $0 } ?? "Cantrip"):")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: target.excerpt)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
            Spacer()
            Button(action: { replyTargets.removeValue(forKey: session.id) }) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Cancel reply")
            .accessibilityLabel("Cancel reply")
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    func startReply(to message: ChatMessage, from child: ChildTab? = nil) {
        var selectedQuote: String? = nil
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
            let range = textView.selectedRange()
            if range.length > 0 {
                let raw = (textView.string as NSString).substring(with: range)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let normSource = message.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let normSel = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if !normSel.isEmpty, normSource.localizedCaseInsensitiveContains(normSel) {
                    selectedQuote = MessageReplyFormatting.sanitizeQuote(raw)
                }
            }
        }
        let request = MessageReplyRequest(
            messageID: message.id,
            quote: selectedQuote,
            sourceSessionID: child?.id
        )
        guard let resolved = try? session.resolveReplyReference(request) else { return }
        replyTargets[session.id] = resolved
        inputFocused = true
    }

    // MARK: - History

    var historyView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !archivedSessions.isEmpty {
                Text("Past sessions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(archivedSessions.prefix(8)) { archived in
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(archived.title)
                                    .font(.callout)
                                    .lineLimit(1)
                                Text("\(archived.date.formatted(date: .abbreviated, time: .shortened)) · \(archived.messageCount) messages")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer()
                            Button("Open") {
                                manager.restore(archived.id)
                                withAnimation { showHistory = false }
                            }
                            .font(.caption)
                            Button(action: {
                                manager.deleteArchived(archived.id)
                                archivedSessions = manager.archivedSessions()
                            }) {
                                Image(systemName: "trash")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Delete this session permanently")
                        }
                    }
                }
                Divider().opacity(0.3)
            }
            TextField("Search past conversations…", text: $historySearch)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
            let filtered = historyEntries.filter {
                historySearch.isEmpty ||
                $0.user.localizedCaseInsensitiveContains(historySearch) ||
                $0.assistant.localizedCaseInsensitiveContains(historySearch)
            }
            if filtered.isEmpty {
                Text(historyEntries.isEmpty ? "No history yet." : "No matches.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filtered.prefix(100)) { entry in
                            HistoryRow(entry: entry) { question in
                                query = question
                                withAnimation { showHistory = false }
                                inputFocused = true
                            }
                        }
                    }
                }
                .frame(maxHeight: lowerSectionMaxHeight)
            }
        }
        .padding(12)
    }

    func toggleScreenSharing() {
        settings.attachScreen.toggle()
        if settings.attachScreen {
            ScreenCapture.shared.requestAccess()
            ScreenCapture.shared.captureNow()
        }
    }

    static let keypadEnter = KeyEquivalent("\u{3}")

    /// The field editor treats ⇧↩ as plain Return and swallows ⌥↩ as a
    /// newline before the hidden ⌥↩ shortcut can fire, so both are
    /// handled here. ⌘↩ still reaches its keyboard shortcut first.
    func handleModifiedReturn(_ press: KeyPress) -> KeyPress.Result {
        switch press.modifiers.intersection([.shift, .option, .control, .command]) {
        case .shift:
            if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.isFieldEditor {
                editor.insertNewlineIgnoringFieldEditor(nil)
            } else {
                query += "\n"
            }
            return .handled
        case .option:
            if press.phase == .down { submit(inject: true) }
            return .handled
        default:
            return .ignored
        }
    }

    func submit(interrupt: Bool = false, inject: Bool = false) {
        // Return with a tab highlighted in the "@" list mentions it.
        if !interrupt, !inject, showsMentionSuggestions, let index = mentionHighlight, mentionMatches.indices.contains(index) {
            chooseMention(mentionMatches[index])
            return
        }
        // Return with a command suggestion highlighted chooses it (runs it, or inserts it when it
        // needs input); with nothing highlighted the text is sent as typed.
        if !interrupt, !inject, slashToken != nil, let index = commandHighlight, commandMatches.indices.contains(index) {
            chooseCommand(commandMatches[index].command, viaTab: false)
            return
        }
        // Enter with an app suggestion showing launches the app;
        // ⌘↩ bypasses the suggestion and asks the AI.
        if !session.isLocalPrivate, session.chatInputRequest == nil, !interrupt, !inject, let suggestion = appSuggestion {
            launchApp(suggestion)
            return
        }
        if speech.isRecording { speech.stop() }
        // Picked tabs travel as mention tokens carrying their IDs.
        let text = TabMentions.encode(query, mentions: currentMentions)
        if !interrupt, !inject, deliveryMode == .auto, let request = session.chatInputRequest {
            do { try session.submitInputReply(text, id: request.id) }
            catch { session.deliveryStatusForInput(error.localizedDescription); return }
            query = ""
            tabMentions[session.id] = nil
            return
        }
        let pendingReply = replyTargets.removeValue(forKey: session.id)
        query = ""
        tabMentions[session.id] = nil
        session.submit(text, mode: interrupt ? .interrupt : inject ? .inject : deliveryMode, replyTo: pendingReply)
        deliveryMode = .auto
    }

    // MARK: - Conversation

    var conversationView: some View {
        HStack(alignment: .top, spacing: 0) {
            mainTranscript
            if councilActive {
                if showCouncilPanes {
                    PaneDivider(width: paneBinding($councilPaneUserWidth, range: 220...560),
                                range: 220...560)
                    councilSeatColumn
                        .frame(width: CGFloat(councilPaneUserWidth))
                        .frame(maxHeight: lowerSectionMaxHeight)
                } else {
                    Divider().opacity(0.3)
                    councilReopenStrip
                        .frame(width: 26)
                        .frame(maxHeight: lowerSectionMaxHeight)
                }
            }
        }
    }

    /// The orchestrator view: user turns, worker replies, and council
    /// verdicts. Individual seat answers live in the side panes while
    /// council mode is on.
    var transcriptMessages: [ChatMessage] {
        guard session.councilMode else { return session.messages }
        return session.messages.filter {
            $0.author == nil
                || $0.author?.hasPrefix("Verdict") == true
                || SpecialistAgentReportBack.isConsolidatedAuthor($0.author)
        }
    }

    var errorRecovery: MessageRow.ErrorRecovery {
        let chat = session
        return MessageRow.ErrorRecovery(
            changeModelTitle: chat.isLocalPrivate ? "Private Local Settings" : "Change Model",
            isDisabled: chat.startFreshUnavailableReason != nil,
            startFresh: { startFresh(chat) },
            changeModel: { modelSettingsSession = chat }
        )
    }

    func startFresh(_ chat: ChatSession) {
        do { try chat.startFresh() }
        catch { manager.tabActionError = error.localizedDescription }
    }

    // MARK: Child tabs

    func childParentTitle(_ chat: ChatSession) -> String? {
        guard manager.parentID(ofChild: chat.id) != nil else { return nil }
        return childTabStore.record(chat.id)?.parentTitle
    }

    /// Moves a queued message into a child tab; this tab stays selected.
    func forkQueued(_ itemID: UUID) {
        let parentID = session.id
        Task {
            do { try await manager.childTabs.fork(parentID: parentID, itemID: itemID) }
            catch { childTabError = error.localizedDescription }
        }
    }

    /// A child card's button. Open selects an open child or reopens it from history.
    func runChildAction(_ action: String, _ child: ChildTab) {
        if action == "open", manager.sessions.contains(where: { $0.id == child.id }) {
            manager.select(child.id)
            return
        }
        if action == "discard" {
            discardingChild = child
            return
        }
        if action == "requeue" {
            requeueingChild = child
            return
        }
        performChildAction(action, child)
    }

    func performChildAction(_ action: String, _ child: ChildTab) {
        do { try manager.childTabs.perform(action, childID: child.id) }
        catch { childTabError = error.localizedDescription }
    }

    var mainTranscript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // VStack, not LazyVStack: lazy layout sometimes renders
                // nothing after a tab switch until scrolled. The transcript
                // is capped at ~30 messages, so laziness buys nothing.
                VStack(alignment: .leading, spacing: 12) {
                    let repeatedErrorID = session.repeatedErrorMessageID
                    let continuableIDs = session.continuableMessageIDs
                    if let parentID = manager.parentID(ofChild: session.id), let record = childTabStore.record(session.id) {
                        ChildTabBanner(record: record) { manager.select(parentID) }
                    }
                    LauncherTabControlBar(session: session)
                    let liveReplyID = session.isStreaming ? transcriptMessages.last { $0.role == .assistant }?.id : nil
                    let folded = LauncherTurnActivityModel.foldConsultations(in: transcriptMessages)
                    ForEach(transcriptMessages.filter { !folded.foldedIDs.contains($0.id) }) { message in
                        let canReply = message.role == .assistant && !session.isMuseTab
                            && !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && message.id != liveReplyID
                        MessageRow(message: message, localOnly: session.isLocalPrivate,
                                   appActions: settings.copilotMCPApps ? mcpAppActions : nil,
                                   openSubagents: { background in
                                       openProgressPane(background ? .background : .steps)
                                   },
                                   errorRecovery: message.id == repeatedErrorID ? errorRecovery : nil,
                                   continueFailed: continuableIDs.contains(message.id) ? {
                                       continueError = session.continueFailedRun(
                                           from: message.id, includesAmbientContext: true)
                                   } : nil,
                                   childAction: { action, child in runChildAction(action, child) },
                                   childTabOpen: message.childResult.map { child in
                                       manager.sessions.contains { $0.id == child.id }
                                   } ?? false,
                                   loadChildConversation: { child in
                                       manager.readableChildConversation(childID: child.id, parentID: session.id)?.messages ?? []
                                   },
                                   onReplyToChildMessage: session.isMuseTab ? nil : { childMessage, child in
                                       startReply(to: childMessage, from: child)
                                   },
                                   onReply: canReply ? { startReply(to: message) } : nil,
                                   onJumpToMessage: { targetID in scrollToMessageID = targetID },
                                   onOpenActivity: {
                                       inspectedActivityMessageID = message.id
                                       openProgressPane(.steps)
                                   },
                                   foldedConsultations: folded.byOwner[message.id] ?? [],
                                   isActivityInspected: showSteps && progressPaneSection == .steps && inspectedActivityMessageID == message.id,
                                   streaming: message.id == liveReplyID)
                            .modifier(DeleteMessageAction(
                                isAvailable: MessageDeletionRequest.offers(message, in: session),
                                delete: {
                                    deletingMessage = MessageDeletionRequest(session: session, messageID: message.id)
                                },
                                reply: canReply ? { startReply(to: message) } : nil
                            ))
                            .id(message.id)
                    }
                    RemoteInputView(session: session, openSecureInput: { showingInputRequests = true })
                    if let status = session.statusText {
                        HStack(spacing: 6) {
                            LauncherMascotThinkingView(size: 20, isLocalPrivate: session.isLocalPrivate)
                            Text(status).font(.callout).foregroundStyle(.secondary)
                        }
                        .id("status")
                    }
                    if let continueError {
                        Text(continueError).font(.caption).foregroundStyle(.secondary)
                    }
                    // The failed message offers Continue itself; this covers a run whose message is gone.
                    if session.canResume, !session.isStreaming, continuableIDs.isEmpty {
                        Button {
                            session.resumeInterrupted()
                        } label: {
                            Label("Resume from where it left off",
                                  systemImage: "arrow.uturn.forward")
                                .font(.callout)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .id("resume-button")
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("conversation-bottom")
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                let pinned = pinnedSubagents
                if !pinned.isEmpty {
                    SubagentStrip(activities: pinned, open: {
                        openProgressPane(pinned.contains { $0.subagent?.background == true }
                                         ? .background : .steps)
                    })
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                    .overlay(alignment: .top) { Divider().opacity(0.5) }
                }
            }
            .frame(maxHeight: lowerSectionMaxHeight)
            // Fresh scroll-view identity per session: prevents stale layout
            // state from the previous tab leaving a blank transcript.
            .id(session.id)
            .onAppear {
                scrollConversationToBottom(proxy)
            }
            .onChange(of: session.messages) {
                continueError = nil
                scrollConversationToBottom(proxy)
            }
            .onChange(of: session.statusText) {
                scrollConversationToBottom(proxy)
            }
            .onChange(of: session.canResume) {
                scrollConversationToBottom(proxy)
            }
            // Extra composer lines shrink the transcript from the top; keep
            // the end of the latest reply in view.
            .onChange(of: lowerSectionMaxHeight) {
                scrollConversationToBottom(proxy)
            }
            .onChange(of: scrollToMessageID) { _, target in
                guard let target else { return }
                scrollToMessageID = nil
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(target, anchor: .center)
                }
            }
        }
    }

    var mcpAppActions: MCPAppActions {
        let session = session
        return MCPAppActions(
            serverRequest: { app, method, params, completion in
                session.mcpAppRequest(app, method: method, params: params, completion: completion)
            },
            sendMessage: { app, text in session.submitMCPAppMessage(text, from: app) },
            updateContext: { app, text in session.setMCPAppContext(app, text: text) }
        )
    }

    func scrollConversationToBottom(_ proxy: ScrollViewProxy) {
        DispatchQueue.main.async {
            proxy.scrollTo("conversation-bottom", anchor: .bottom)
        }
    }

    // ── Council seat panes: fixed column, max 2 visible, switchable ──

    var councilSeatLabels: [String] {
        settings.councilMembers.map(\.label)
    }

    var councilSeatColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: "person.3")
                    .font(.caption2)
                Text("Council")
                    .font(.caption2).bold()
                Spacer()
                Button(action: { withAnimation(.easeOut(duration: 0.15)) { showCouncilPanes = false } }) {
                    Image(systemName: "chevron.right.2")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .help("Hide the council seats")
            }
            .foregroundStyle(.secondary)
            ScrollView { // every seat, scrollable
                VStack(spacing: 6) {
                    ForEach(councilSeatLabels, id: \.self) { label in
                        let message = latestSeatMessage(label)
                        SeatPane(label: label,
                                 message: message,
                                 streaming: session.isStreaming
                                     && message.map { !session.councilFinished.contains($0.id) } ?? false)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(8)
    }

    /// Slim strip shown while the seat column is hidden — click to reopen.
    var councilReopenStrip: some View {
        Button(action: { withAnimation(.easeOut(duration: 0.15)) { showCouncilPanes = true } }) {
            VStack(spacing: 6) {
                Image(systemName: "chevron.left.2")
                    .font(.caption2)
                Image(systemName: "person.3")
                    .font(.caption2)
                if session.isStreaming {
                    ProgressView().controlSize(.mini)
                }
                Spacer()
            }
            .padding(.top, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help("Show the council seats")
    }

    func latestSeatMessage(_ label: String) -> ChatMessage? {
        session.messages.last(where: { $0.author == label })
    }
}

/// A draggable divider between the main column and a side pane. The pane
/// sits to the RIGHT, so dragging left grows it. The binding it writes is
/// wrapped by paneBinding, which trades the width against the transcript
/// (metrics.contentWidth) — the outer window size never changes; the
/// divider only redistributes space between the two inner columns.
///
/// AppKit-backed on purpose: the panel is movable-by-window-background,
/// and on a borderless NSPanel that window drag wins over a SwiftUI
/// DragGesture — grabbing the divider moved the whole window instead of
/// resizing the split. A real NSView that returns false from
/// mouseDownCanMoveWindow keeps the mouse events for itself.
struct PaneDivider: NSViewRepresentable {
    @Binding var width: Double
    let range: ClosedRange<Double>

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        configure(view)
        return view
    }

    func updateNSView(_ view: HandleView, context: Context) {
        configure(view)
    }

    func configure(_ view: HandleView) {
        view.currentWidth = { width }
        view.onDrag = { delta, startWidth in
            // Pane sits to the RIGHT: dragging left (negative delta) grows it.
            let proposed = startWidth - delta
            width = min(max(proposed, range.lowerBound), range.upperBound)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      nsView: HandleView, context: Context) -> CGSize? {
        // 7pt grab zone (1pt line + 3pt each side) — MUST stay 7 to match
        // the +7 accounting in sidebarExtra/councilPaneWidth.
        CGSize(width: 7, height: min(proposal.height ?? 10, 10_000))
    }

    final class HandleView: NSView {
        var currentWidth: () -> Double = { 0 }
        var onDrag: (Double, Double) -> Void = { _, _ in }
        private var dragStartWidth = 0.0
        private var dragStartX: CGFloat = 0

        /// The whole point: keep AppKit from treating a divider drag as
        /// "move the window by its background".
        override var mouseDownCanMoveWindow: Bool { false }

        /// Start the drag on the first click even if the panel wasn't key.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            dragStartWidth = currentWidth()
            // Screen coordinates: stable even as the layout shifts the
            // divider mid-drag (view-local coords would feed back).
            dragStartX = NSEvent.mouseLocation.x
        }

        override func mouseDragged(with event: NSEvent) {
            NSCursor.resizeLeftRight.set() // hold the cursor through the drag
            onDrag(Double(NSEvent.mouseLocation.x - dragStartX), dragStartWidth)
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.withAlphaComponent(0.5).setFill()
            NSRect(x: bounds.midX - 0.5, y: 0,
                   width: 1, height: bounds.height).fill()
        }
    }
}

/// One advisor's live answer: fixed-size pane, bottom-pinned scroll so
/// streaming output follows like a terminal.
struct SeatPane: View {
    let label: String
    let message: ChatMessage?
    let streaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: "person.crop.circle")
                    .font(.caption2)
                Text(label)
                    .font(.caption2).bold()
                    .lineLimit(1)
                Spacer()
                if streaming { ProgressView().controlSize(.mini) }
            }
            .foregroundStyle(.secondary)
            Divider().opacity(0.3)
            if let message, !message.text.isEmpty || !message.thinking.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if !message.thinking.isEmpty {
                            Text(message.thinking)
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .lineLimit(message.text.isEmpty ? nil : 3)
                        }
                        if !message.text.isEmpty {
                            MarkdownContent(text: message.text)
                                .textSelection(.enabled)
                        }
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
            } else {
                Text(streaming ? "Deliberating…" : "No answer yet")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity)
        .frame(height: 220)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct HistoryRow: View {
    let entry: HistoryEntry
    var onAskAgain: (String) -> Void
    @State var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 6) {
                MarkdownContent(text: entry.assistant)
                    .textSelection(.enabled)
                Button("Ask again") { onAskAgain(entry.user) }
                    .font(.caption)
            }
            .padding(.top, 4)
            .padding(.leading, 14)
        } label: {
            HStack(spacing: 6) {
                Text("\(entry.day) \(entry.time)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize()
                Text(entry.user)
                    .font(.callout)
                    .lineLimit(1)
                Spacer()
                Text(entry.backend)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// Instant hover caption: shows `text` in the toolbar's hint slot while
/// the mouse is over the view (complements the delayed .help tooltips).
extension View {
    func hoverHint(_ text: String, _ hint: Binding<String?>) -> some View {
        onHover { hovering in
            if hovering {
                hint.wrappedValue = text
            } else if hint.wrappedValue == text {
                hint.wrappedValue = nil
            }
        }
    }
}

struct ContentSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// The composer's frame in the panel's coordinate space — the floating
/// suggestions dropdown pins its top edge to this frame's bottom, so it
/// can only ever appear BELOW the typing area, expanding downward.
struct InputBarFrameKey: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

struct ComposerHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Natural height of the suggestion rows inside their ScrollView, so the
/// dropdown sizes to content below the scroll cap (see suggestionList).
struct SuggestionListHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

