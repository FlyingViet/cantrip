import SwiftUI
import AppKit

/// A message the user chose to delete, waiting for confirmation.
struct MessageDeletionRequest: Identifiable {
    let session: ChatSession
    let messageID: UUID
    var id: UUID { messageID }

    static let explanation = "This removes the message and its reply from this tab's history on the Mac, and the model won't have them anymore. This can't be undone."

    /// Prompts, replies and errors offer Delete Message while the tab is idle.
    @MainActor
    static func offers(_ message: ChatMessage, in session: ChatSession) -> Bool {
        [.user, .assistant, .error].contains(message.role) && session.deleteMessageUnavailableReason == nil
    }
}

/// Message hover/context actions: Reply (on assistant responses) and Delete Message (while idle).
struct DeleteMessageAction: ViewModifier {
    let isAvailable: Bool
    let delete: () -> Void
    var reply: (() -> Void)? = nil
    @State var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering = $0 }
            .overlay(alignment: .topTrailing) {
                if hovering, isAvailable || reply != nil {
                    HStack(spacing: 6) {
                        if let reply {
                            Button(action: reply) {
                                Image(systemName: "arrowshape.turn.up.left").font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Reply to this response")
                            .accessibilityHidden(true)
                        }
                        if isAvailable {
                            Button(action: delete) {
                                Image(systemName: "trash").font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .foregroundStyle(.secondary)
                            .help("Delete Message…")
                            .accessibilityHidden(true)
                        }
                    }
                }
            }
            .contextMenu {
                if let reply {
                    Button("Reply to Response", systemImage: "arrowshape.turn.up.left", action: reply)
                }
                if isAvailable {
                    Button("Delete Message…", systemImage: "trash", role: .destructive, action: delete)
                }
            }
            .accessibilityActions {
                if let reply { Button("Reply to Response", action: reply) }
                if isAvailable { Button("Delete Message", action: delete) }
            }
    }
}

/// Compact quoted-reply preview shown above a user prompt that replied to a specific response.
struct QuotedReplyChip: View {
    let replyTo: MessageReplyReference
    var onJump: (() -> Void)? = nil

    var body: some View {
        Button {
            onJump?()
        } label: {
            HStack(alignment: .top, spacing: 6) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.8))
                    .frame(width: 2.5)
                VStack(alignment: .leading, spacing: 1) {
                    Label(
                        "Replying to \(replyTo.author.flatMap { $0.isEmpty ? nil : $0 } ?? "Cantrip")",
                        systemImage: "arrowshape.turn.up.left"
                    )
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    Text(verbatim: replyTo.excerpt)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(.plain)
        .disabled(onJump == nil)
        .help("Jump to referenced response")
        .accessibilityLabel("Replying to \(replyTo.author ?? "Cantrip"): \(replyTo.excerpt)")
    }
}

struct MessageRow: View {
    struct ErrorRecovery {
        let changeModelTitle: String
        let isDisabled: Bool
        let startFresh: () -> Void
        let changeModel: () -> Void
    }

    let message: ChatMessage
    var localOnly = false
    /// Nil while MCP App views are turned off: saved views stay hidden and inert.
    var appActions: MCPAppActions?
    /// Shows the Progress pane's subagent monitor.
    var openSubagents: ((Bool) -> Void)?
    /// Offered on an error that repeated: the tab is likely stuck on its earlier context.
    var errorRecovery: ErrorRecovery?
    /// A failed run's last message: picks the task up from where it stopped.
    var continueFailed: (() -> Void)?
    /// A child tab card's buttons (`ChildTab.actions`).
    var childAction: ((String, ChildTab) -> Void)?
    var childTabOpen = false
    /// Loads a child tab's full conversation for inline replay in its card dropdown.
    var loadChildConversation: ((ChildTab) -> [ChatMessage])? = nil
    /// Starts a reply to a specific message inside an expanded child conversation.
    var onReplyToChildMessage: ((ChatMessage, ChildTab) -> Void)? = nil
    /// Starts a reply to this assistant response.
    var onReply: (() -> Void)? = nil
    /// Jumps to a referenced message when clicking a user prompt's quoted reply chip.
    var onJumpToMessage: ((UUID) -> Void)? = nil
    /// Opens the right Activity Inspector focused on this turn's timeline.
    var onOpenActivity: (() -> Void)? = nil
    /// Consultations folded from adjacent `.handoff` `isAsk` messages owned by this turn.
    var foldedConsultations: [CantripHomeHandoffResult] = []
    /// Highlights the Activity strip while this turn is open in the Inspector.
    var isActivityInspected = false
    /// This is the reply the tab is still writing.
    var streaming = false

    var visibleApps: [MCPAppPayload] { appActions == nil ? [] : message.apps }
    /// Finished subagents grouped by the reply block they follow; running ones are pinned below the transcript.
    var placedSubagents: [(block: Int, agents: [ToolActivity])] {
        guard openSubagents != nil else { return [] }
        let finished = message.activities.flatMap(\.subagentActivities).filter { $0.subagent?.isActive == false }
        return Dictionary(grouping: finished) { message.subagentTextBlock($0.id) }
            .sorted { $0.key < $1.key }
            .map { (block: $0.key, agents: $0.value) }
    }

    /// Reply text with each finished subagent's strip where the reply had got to when it ended.
    func replyParts(_ text: String, placed: [(block: Int, agents: [ToolActivity])],
                            size: CantripRichText.Size = .body) -> some View {
        let parts = ReplyBlocks.split(text, before: placed.map(\.block))
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0, let openSubagents {
                    let agents = placed[index - 1].agents
                    SubagentStrip(activities: agents, open: {
                        openSubagents(agents.contains { $0.subagent?.background == true })
                    })
                }
                if !part.isEmpty {
                    // Private Local renders Markdown like other tabs but never loads an image.
                    MarkdownContent(text: part, size: size, secondary: size == .small, loadsImages: !localOnly)
                }
            }
        }
    }

    var body: some View {
        switch message.role {
        case .user:
            VStack(alignment: .leading, spacing: 3) {
                if let replyTo = message.replyTo {
                    QuotedReplyChip(
                        replyTo: replyTo,
                        onJump: replyTo.sourceSessionID == nil
                            ? onJumpToMessage.map { jump in { jump(replyTo.messageID) } }
                            : nil
                    )
                }
                if let notice = AutomatedNotice.resolve(text: message.text, metadata: message.automatedNotice) {
                    LauncherAutomatedNoticeRow(
                        notice: notice,
                        clock: LauncherActivityFormat.clock(message.createdAt)
                    )
                } else {
                    PromptTextView(text: message.text)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let clock = LauncherActivityFormat.clock(message.createdAt) {
                        Text(clock)
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                }
                if let usage = message.promptUsage, !usage.isEmpty {
                    PromptUsageLine(usage: usage)
                }
                if let privacy = message.privacy {
                    PrivacyBadgeLine(badge: privacy)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .assistant:
            // Tool steps, reasoning, builds and folded consultations collapse into one quiet Activity strip.
            let placed = placedSubagents
            let showsLinks = !localOnly && AppSettings.shared.linkPreviewsEnabled
            let allCards = localOnly ? [] : message.cardDocuments(linkPreviews: showsLinks)
            // Build/transfer Smart Cards live inside the Activity strip + Inspector -> Activity on Cantrip.
            let cards = allCards.filter { $0.type != "build" && $0.type != "transfer" }
            let activityModel = LauncherTurnActivityModel.make(
                message: message,
                foldedConsultations: foldedConsultations,
                streaming: streaming,
                localOnly: localOnly
            )
            if message.text.isEmpty && message.thinking.isEmpty && message.author == nil
                && visibleApps.isEmpty && placed.isEmpty && cards.isEmpty && !activityModel.hasActivity {
                EmptyView()
            } else {
                let fold = localOnly ? nil : WorkFold(message: message, streaming: streaming)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        if let author = message.author {
                            let isVerdict = author.hasPrefix("Verdict")
                            let isConsolidated = SpecialistAgentReportBack.isConsolidatedAuthor(author)
                            Label(author, systemImage: isVerdict
                                  ? "checkmark.seal" : isConsolidated ? "sparkles" : "person.crop.circle")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle((isVerdict || isConsolidated)
                                                 ? AnyShapeStyle(Color.accentColor)
                                                 : AnyShapeStyle(.secondary))
                        } else {
                            Text("Cantrip")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        if let ts = LauncherActivityFormat.clock(message.createdAt) {
                            Text(streaming ? "\(ts) · Working" : ts)
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        } else if streaming {
                            Text("Working")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    ForEach(visibleApps) { app in
                        MCPAppInlineView(app: app, actions: appActions)
                    }
                    if let fold {
                        // Answer text stays clean; notes live inside Inspector -> Activity.
                        replyParts(fold.answer, placed: placed.filter { $0.block > fold.noteBlocks }
                            .map { (block: $0.block - fold.noteBlocks, agents: $0.agents) })
                    } else {
                        replyParts(message.text, placed: placed)
                    }
                    if activityModel.hasActivity {
                        LauncherActivityStrip(
                            model: activityModel,
                            isSelected: isActivityInspected,
                            onOpen: { onOpenActivity?() }
                        )
                    }
                    if !cards.isEmpty {
                        CardDocumentStack(cards: cards, links: showsLinks ? message.visibleLinkPreviews : [])
                            .padding(.top, 2)
                    }
                    if let onReply, !streaming, !message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button(action: onReply) {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                                .font(.caption2.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .help("Reply to this response to clarify specific parts")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        case .error:
            VStack(alignment: .leading, spacing: 6) {
                Label(message.text, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
                if let continueFailed {
                    Button("Continue", systemImage: "arrow.uturn.forward", action: continueFailed)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Pick this task up from where it stopped")
                }
                if let errorRecovery {
                    Text("This error happened twice in a row. Start fresh to drop the earlier context, or try another model.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Button("Start Fresh", systemImage: "arrow.counterclockwise", action: errorRecovery.startFresh)
                        Button(errorRecovery.changeModelTitle, systemImage: "slider.horizontal.3",
                               action: errorRecovery.changeModel)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(errorRecovery.isDisabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .freshStart:
            HStack(spacing: 8) {
                VStack { Divider() }
                Label(message.text, systemImage: "arrow.counterclockwise")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .layoutPriority(1)
                VStack { Divider() }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .accessibilityElement(children: .combine)
        case .handoff where message.actionCard != nil:
            if let card = message.actionCard { LauncherActionBrokerCardView(card: card) }
        case .handoff where message.museRequest != nil:
            if let card = message.museRequest { MuseRequestCardView(card: card) }
        case .handoff where message.muse != nil:
            // An @muse exchange: the request, then Muse's reply (its own words, shown as data).
            VStack(alignment: .leading, spacing: 6) {
                Label(MuseExchange.author, systemImage: "sparkles")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                MarkdownContent(text: message.text)
                    .textSelection(.enabled)
                if !message.cards.isEmpty {
                    CardDocumentStack(cards: message.cards, links: [])
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Muse")
        case .handoff where message.childResult != nil && childAction != nil:
            if let child = message.childResult, let childAction {
                ChildTabCard(
                    record: child,
                    isOpen: childTabOpen,
                    action: childAction,
                    loadConversation: loadChildConversation,
                    onReplyToMessage: onReplyToChildMessage
                )
            }
        case .handoff:
            if let result = message.handoffResult, result.isAgent == true {
                LauncherAgentResultCard(result: result)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Label(
                        message.handoffResult?.headline ?? "Handoff",
                        systemImage: message.handoffResult?.isAsk == true
                            ? "questionmark.bubble"
                            : "rectangle.stack"
                    )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if let result = message.handoffResult, !result.summary.isEmpty {
                        Text(verbatim: result.isAsk ? "“\(result.summary)”" : result.summary)
                            .font(.caption.weight(result.isAsk ? .regular : .medium))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let detail = message.handoffResult?.detail, !detail.isEmpty {
                        Text(verbatim: detail).font(.callout).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

}

/// Collapsible Specialist Agent output card for the Mac Launcher panel: collapsed by default to
/// a crisp `Working` / `Complete` status row, expandable inline with formatted Markdown, and
/// opening a full formatted modal sheet (`LauncherAgentOutputSheet`) when needed.
struct LauncherAgentResultCard: View {
    let result: CantripHomeHandoffResult
    @State private var isExpanded: Bool
    @State private var showingModal = false

    private var agentName: String {
        result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle
    }
    private var formattedOutput: String {
        let full = (result.fullOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return full.isEmpty ? result.detail.trimmingCharacters(in: .whitespacesAndNewlines) : full
    }
    private var hasOutput: Bool { !formattedOutput.isEmpty }
    private var trimmedSummary: String { result.summary.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canExpand: Bool { hasOutput || !trimmedSummary.isEmpty || (result.consultedAgents?.isEmpty == false) }
    private var canOpenModal: Bool { hasOutput && result.state != .working }

    init(result: CantripHomeHandoffResult) {
        self.result = result
        let full = (result.fullOutput ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hasOut = !(full.isEmpty ? result.detail.trimmingCharacters(in: .whitespacesAndNewlines) : full).isEmpty
        let expandable = hasOut || !result.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (result.consultedAgents?.isEmpty == false)
        _isExpanded = State(initialValue: result.state == .needsInput && expandable)
    }

    private var statusTitle: String {
        switch result.state {
        case .working: return "Working"
        case .needsInput: return "Needs Input"
        case .completed: return "Complete"
        case .failed: return "Failed"
        case .cancelled: return "Stopped"
        }
    }

    private var statusColor: Color {
        switch result.state {
        case .completed: return .green
        case .working, .needsInput: return .orange
        case .failed: return .red
        case .cancelled: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: isExpanded ? 8 : 4) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    guard canExpand else { return }
                    withAnimation(.easeInOut(duration: 0.16)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: result.isAsk ? "arrow.left.arrow.right" : (result.agentIcon ?? "sparkles"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(result.isAsk ? "Consulted @\(agentName)" : agentName)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                HStack(spacing: 3) {
                                    if result.state == .working {
                                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                                    }
                                    Text(statusTitle)
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(statusColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(statusColor.opacity(0.14), in: Capsule())
                            }
                            if !isExpanded, !trimmedSummary.isEmpty {
                                Text(result.isAsk ? "“\(trimmedSummary)”" : trimmedSummary)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 4)
                        if canExpand {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canExpand)

                if !isExpanded && canOpenModal {
                    Button {
                        showingModal = true
                    } label: {
                        Label("Read", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .help("Open full formatted output")
                }
            }

            if isExpanded {
                Divider()
                if let consulted = result.consultedAgents, !consulted.isEmpty {
                    Text("Consulted \(consulted.map { "@\($0)" }.joined(separator: ", ")) (read-only)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if !trimmedSummary.isEmpty {
                    Text(result.isAsk ? "“\(trimmedSummary)”" : trimmedSummary)
                        .font(.caption.weight(result.isAsk ? .regular : .medium))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if hasOutput {
                    MarkdownContent(text: formattedOutput, size: .small, loadsImages: false)
                        .textSelection(.enabled)
                }
                if canOpenModal {
                    HStack {
                        Spacer()
                        Button("Open full view") { showingModal = true }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.borderless)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: result.state) { _, state in
            if state == .needsInput && canExpand { isExpanded = true }
        }
        .sheet(isPresented: $showingModal) {
            LauncherAgentOutputSheet(result: result, formattedOutput: formattedOutput)
        }
    }
}

struct LauncherAgentOutputSheet: View {
    let result: CantripHomeHandoffResult
    let formattedOutput: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var agentName: String {
        result.tabTitle.isEmpty ? "Specialist Agent" : result.tabTitle
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: result.isAsk ? "arrow.left.arrow.right" : (result.agentIcon ?? "sparkles"))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.isAsk ? "Consulted @\(agentName)" : agentName)
                        .font(.headline)
                    if !result.summary.isEmpty {
                        Text(result.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formattedOutput, forType: .string)
                    copied = true
                }
                .controlSize(.small)
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.small)
            }
            .padding(14)
            Divider()
            ScrollView {
                MarkdownContent(text: formattedOutput, size: .body, loadsImages: false)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
        }
        .frame(minWidth: 540, idealWidth: 660, minHeight: 480, idealHeight: 620)
    }
}

/// Streamed extended-thinking text, collapsed by default so long silent
/// stretches are legible without crowding the answer.
/// A reply cut into the notes it wrote between tool calls and the answer after its last one
/// (`ChatMessage.workSplit`). Nil when there's nothing to fold.
struct WorkFold {
    let notes: String
    let answer: String
    let noteBlocks: Int
    let split: ChatMessage.WorkSplit
    let working: Bool

    init?(message: ChatMessage, streaming: Bool) {
        guard let split = message.workSplit(live: streaming), streaming || split.hasAnswer else { return nil }
        let parts = ReplyBlocks.split(message.text, before: [split.noteBlocks])
        guard parts.count == 2, !parts[0].isEmpty else { return nil }
        notes = parts[0]
        answer = parts[1]
        noteBlocks = split.noteBlocks
        self.split = split
        working = streaming
    }

    /// "3 notes · 12 steps".
    var summary: String {
        let notes = max(1, split.notes)
        return "\(notes) \(notes == 1 ? "note" : "notes") · \(split.steps) \(split.steps == 1 ? "step" : "steps")"
    }

    /// The newest note, for the row while the reply runs.
    var latestNote: String {
        let blocks = ReplyBlocks.starts(in: notes).count
        return (ReplyBlocks.split(notes, before: [max(0, blocks - 1)]).last ?? notes)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The folded notes above a reply's answer: "Working" and the latest note while it runs,
/// "3 notes · 12 steps" when done.
struct WorkNotesDisclosure<Content: View>: View {
    let fold: WorkFold
    @ViewBuilder let content: () -> Content
    @State var isExpanded = false
    @Environment(\.workNotesExpanded) var startsExpanded

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            content()
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule().fill(.quaternary).frame(width: 2)
                }
                .padding(.top, 4)
                .padding(.bottom, 2)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if fold.working {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "checklist")
                    }
                    Text(fold.working ? "Working · \(fold.split.steps) \(fold.split.steps == 1 ? "step" : "steps")"
                         : fold.summary)
                }
                .foregroundStyle(.secondary)
                if fold.working, !isExpanded, !fold.latestNote.isEmpty {
                    Text(MarkdownContent.inlineNote(fold.latestNote))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
        }
        .accessibilityHint(isExpanded ? "Hides the progress notes" : "Shows the progress notes written while working")
        .onAppear { if startsExpanded { isExpanded = true } }
    }
}

extension EnvironmentValues {
    /// Opens every progress-notes row as it appears (screenshot renders).
    @Entry var workNotesExpanded = false
}

struct ThinkingDisclosure: View {
    let text: String
    @State var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
                .padding(.leading, 14)
        } label: {
            Label("Reasoning", systemImage: "brain")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }
}

struct ToolProgressView: View {
    let activities: [ToolActivity]

    struct ActivityGroup: Identifiable {
        let id: String
        let toolName: String
        var items: [ToolActivity]

        var state: ToolActivityState {
            if items.contains(where: { $0.state == .running }) { return .running }
            if items.contains(where: { $0.state == .failed }) { return .failed }
            if items.contains(where: { $0.state == .cancelled }) { return .cancelled }
            return .succeeded
        }
    }

    /// Consecutive activities of the same tool collapse into one group.
    var groups: [ActivityGroup] {
        var result: [ActivityGroup] = []
        for activity in activities {
            if var last = result.last, last.toolName == activity.toolName {
                last.items.append(activity)
                result[result.count - 1] = last
            } else {
                result.append(ActivityGroup(id: activity.id,
                                            toolName: activity.toolName,
                                            items: [activity]))
            }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(groups) { group in
                if group.items.count == 1 {
                    ToolActivityRow(activity: group.items[0])
                } else {
                    ToolActivityGroupRow(label: friendlyToolLabel(group.toolName),
                                         state: group.state,
                                         items: group.items)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Human-readable umbrella name for a tool's activity group.
func friendlyToolLabel(_ name: String) -> String {
    switch name.lowercased() {
    case "web_fetch", "webfetch", "fetch": return "Fetching from web"
    case "web_search", "websearch": return "Searching the web"
    case "bash", "shell": return "Running commands"
    case "read", "view": return "Reading files"
    case "edit", "write", "str_replace", "notebookedit": return "Editing files"
    case "grep", "glob": return "Searching files"
    case "task": return "Running subtasks"
    default:
        return name.isEmpty ? "Working"
            : name.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct ToolActivityGroupRow: View {
    let label: String
    let state: ToolActivityState
    let items: [ToolActivity]
    @State var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(items) { activity in
                    ToolActivityRow(activity: activity)
                }
            }
            .padding(.top, 6)
            .padding(.leading, 20)
        } label: {
            HStack(spacing: 7) {
                groupStatusIcon
                    .frame(width: 14, height: 14)
                Text("\(label) · \(items.count) steps")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder
    var groupStatusIcon: some View {
        switch state {
        case .running:
            ProgressView().controlSize(.mini)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(.secondary)
        }
    }
}

struct ToolActivityRow: View {
    let activity: ToolActivity
    @State var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            ToolActivityDetails(activity: activity)
                .padding(.top, 6)
                .padding(.leading, 20)
        } label: {
            HStack(spacing: 7) {
                statusIcon
                    .frame(width: 14, height: 14)
                Text(activity.title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(activity.toolName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .disclosureGroupStyle(.automatic)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.28), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder
    var statusIcon: some View {
        switch activity.state {
        case .running:
            ProgressView().controlSize(.mini)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.red)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(.secondary)
        }
    }
}

struct ToolActivityDetails: View {
    let activity: ToolActivity

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if !activity.children.isEmpty {
                Text("Subagent · \(activity.children.count) steps")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(activity.children) { child in
                        ToolActivityRow(activity: child)
                    }
                }
                .padding(.leading, 8)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.accentColor.opacity(0.3))
                        .frame(width: 2)
                }
            }
            if !activity.fileChanges.isEmpty {
                Text(activity.fileChanges.count == 1 ? "File edited" : "Files edited")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(activity.fileChanges) { change in
                    FileChangeRow(change: change)
                }
            }
            if let input = activity.input {
                detailSection("Input", text: input)
            }
            if let output = activity.output {
                detailSection("Output", text: output)
            }
            if activity.fileChanges.isEmpty,
               activity.input == nil,
               activity.output == nil {
                Text("No additional details were reported.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func detailSection(_ title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView([.horizontal, .vertical]) {
                Text(text)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 130)
            .padding(7)
            .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
        }
    }
}

struct FileChangeRow: View {
    let change: ToolFileChange
    @State var isExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            DiffView(diff: change.diff)
                .padding(.top, 5)
        } label: {
            HStack(spacing: 6) {
                Label(change.path, systemImage: "doc.text")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                RevertButton(path: change.path)
            }
                .help(change.path)
        }
    }
}

/// Discard uncommitted changes to one file via git (repo resolved from
/// the file's own path, so no session context needed).
struct RevertButton: View {
    let path: String
    @State var state: RevertState = .idle
    enum RevertState { case idle, confirming, done, failed }

    var body: some View {
        switch state {
        case .idle:
            Button(action: { state = .confirming }) {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Revert this file (git checkout — discards these changes)")
        case .confirming:
            Button("Revert?") { revert() }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(.orange)
        case .done:
            Image(systemName: "checkmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(.green)
                .help("Reverted")
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .help("Revert failed — not a git file, or already committed")
        }
    }

    func revert() {
        let dir = (path as NSString).deletingLastPathComponent
        if let result = try? ProcessRunner.run("/usr/bin/git", ["-C", dir, "checkout", "--", path]) {
            state = result.status == 0 ? .done : .failed
            Log.write("revert \(path): exit \(result.status)")
        } else {
            state = .failed
        }
    }
}

struct DiffView: View {
    let diff: String

    var body: some View {
        let lines = diff.components(separatedBy: "\n")
        ScrollView([.horizontal, .vertical]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lines.prefix(200).enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(foreground(for: line))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(background(for: line))
                }
                if lines.count > 200 {
                    Text("… \(lines.count - 200) more lines")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(5)
                }
            }
            .textSelection(.enabled)
        }
        .frame(maxHeight: 180)
        .background(.black.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
    }

    func foreground(for line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-"), !line.hasPrefix("---") { return .red }
        return .secondary
    }

    func background(for line: String) -> Color {
        if line.hasPrefix("+"), !line.hasPrefix("+++") {
            return .green.opacity(0.08)
        }
        if line.hasPrefix("-"), !line.hasPrefix("---") {
            return .red.opacity(0.08)
        }
        return .clear
    }
}

