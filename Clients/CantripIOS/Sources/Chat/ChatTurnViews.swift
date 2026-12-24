import SwiftUI
import MarkdownUI

/// One transcript message; also used by the Mac's Home window. It redraws only when
/// what it shows changes (`Equatable`, applied with `.equatable()`), not on every poll of the Mac,
/// so it doesn't observe `remote`; the parts that follow the Mac's live state observe it themselves.
struct TurnView: View, Equatable {
    let turn: ChatTurn
    let remote: CantripRemoteModel
    var cantripSessionID: String?
    var remoteMessage: CantripRemoteMessage?
    var onAction: (ChatAction) -> Void = { _ in }
    var onApproval: (String) -> Void = { _ in }
    var onOpenTab: ((String) -> Void)? = nil
    var onOpenSpace: ((String) -> Void)? = nil
    /// Starts a quote-reply to this assistant response (or to a message inside a child tab card).
    var onReply: ((CantripMessageReplyDraft) -> Void)? = nil
    /// Jumps to a referenced message ID when the user taps a quoted-reply preview on a prompt.
    var onJumpToMessage: ((String) -> Void)? = nil
    /// Opens Cantrip's right Inspector (`Activity` tab) focused on this turn without moving scroll position.
    var onOpenActivity: (() -> Void)? = nil
    /// Opens Cantrip's right Inspector (`Reasoning` tab) focused on this turn's full reasoning text.
    var onOpenReasoning: (() -> Void)? = nil
    /// Appends batched inline diff-review comments into the active composer and focuses it.
    var onComposeReviewPrompt: ((String) -> Void)? = nil
    /// Consultation `.handoff` results folded into this turn's Activity strip & timeline.
    var foldedConsultations: [CantripRemoteHandoffResult] = []
    /// True while `Inspector -> Activity` is focused on this turn.
    var isActivityInspected: Bool = false
    /// True while `Inspector -> Reasoning` is focused on this turn.
    var isReasoningInspected: Bool = false
    /// Cantrip Home: this row's place on a quoted reply's thread line.
    var threadLine: CantripThreadLine? = nil
    /// True when this is the newest assistant reply that used browser tools (shows `Inspect Page` after streaming ends).
    var isLatestBrowserReply: Bool = false
    /// Cantrip Home: how many replies this prompt's thread has in the open tab ("N Replies"), read
    /// by whoever builds the row so the row itself doesn't observe the model.
    var threadReplyCount: Int = 0
    /// Only true for hostless standalone surfaces (such as Mac Direct Local) that have no bottom
    /// activity bar mascot; Cantrip Chat & Mac Home show a single mascot in the bottom status row.
    var showsInlineThinkingIndicator: Bool = false
    /// Reopens Agent Chrome on demand in interactive inspector mode.
    var onInspectPage: (() -> Void)? = nil
    /// Attaches a picked DOM element and/or scrubbed browser errors to the chat composer.
    var onAttachBrowserContext: ((CantripBrowserContextAttachment) -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Parse inline markdown (bold/italic/code/links) while preserving the
    /// newlines streamed from the agent; keeps valid spans formatted on partial
    /// (mid-stream) markdown tokens and caches parsed results across polls.
    static func markdown(_ s: String) -> AttributedString {
        CantripReasoningFormat.markdown(s)
    }

    /// Dimmer tint for the decline-ish choice.
    func isCancel(_ command: String) -> Bool {
        ["/cancel", "/deny", "/no", "/nevermind"].contains(command.lowercased())
    }

    var body: some View {
        row.modifier(CantripThreadRail(line: threadLine))
    }

    @ViewBuilder var row: some View {
        if let child = remoteMessage?.childResult, let parentID = cantripSessionID {
            CantripChildTabCard(
                child: child,
                parentID: parentID,
                remote: remote,
                onOpenTab: onOpenTab,
                onReplyToChildMessage: onReply
            )
        } else if let actionCard = remoteMessage?.actionCard, remoteMessage?.isHandoffResult == true {
            CantripActionBrokerCardView(card: actionCard, remote: remote)
        } else if let request = remoteMessage?.museRequest, remoteMessage?.isHandoffResult == true {
            CantripMuseRequestCard(card: request, remote: remote)
        } else if let result = remoteMessage?.handoffResult, remoteMessage?.isHandoffResult == true {
            VStack(alignment: .leading, spacing: 8) {
                if let message = remoteMessage, message.thread != nil {
                    CantripThreadHeader(tag: message.thread, messageID: message.id,
                                        sessionID: cantripSessionID, remote: remote, continues: threadLine == .start)
                } else if threadLine == .end {
                    CantripThreadLaneRow()
                }
                if result.isAsk {
                    let standalone = CantripTurnActivityModel.standaloneConsultation(
                        messageID: remoteMessage?.id ?? turn.id.uuidString,
                        sessionID: cantripSessionID,
                        result: result
                    )
                    CantripTurnActivityStrip(
                        model: standalone,
                        isSelected: isActivityInspected,
                        onOpen: { onOpenActivity?() }
                    )
                } else if result.isAgent == true {
                    CantripAgentResultCard(result: result, onOpenAgent: onOpenTab)
                } else {
                    CantripHandoffResultCard(result: result, onOpenTab: onOpenTab)
                }
            }
        } else if turn.role == .freshStart {
            CantripFreshStartDivider(text: turn.text)
        } else if turn.role == .user {
            if let notice = CantripAutomatedNotice.resolve(text: turn.text, metadata: remoteMessage?.automatedNotice) {
                VStack(alignment: .leading, spacing: 4) {
                    if let replyTo = remoteMessage?.replyTo ?? turn.replyTo {
                        CantripQuotedReplyView(
                            replyTo: replyTo,
                            onJump: replyTo.sourceSessionID == nil
                                ? onJumpToMessage.map { jump in { jump(replyTo.messageID) } }
                                : nil
                        )
                    }
                    CantripAutomatedNoticeRow(
                        notice: notice,
                        messageID: remoteMessage?.id ?? turn.id.uuidString,
                        clock: CantripActivityTimeFormat.clock(remoteMessage?.createdAt),
                        images: turn.images ?? [],
                        remote: remote
                    )
                    .modifier(messageMenu(previewCornerRadius: 11))
                    if threadReplyCount > 0, let message = remoteMessage, let sessionID = cantripSessionID {
                        TurnThreadReplies(remote: remote, message: message, sessionID: sessionID, count: threadReplyCount)
                    }
                    if let usage = remoteMessage?.promptUsage {
                        CantripPromptUsageLine(usage: usage)
                    }
                    if let privacy = remoteMessage?.privacy, privacy.isVisible {
                        CantripPrivacyBadgeView(badge: privacy)
                    }
                }
            } else {
                VStack(alignment: .trailing, spacing: 2) {
                    if let replyTo = remoteMessage?.replyTo ?? turn.replyTo {
                        CantripQuotedReplyView(
                            replyTo: replyTo,
                            onJump: replyTo.sourceSessionID == nil
                                ? onJumpToMessage.map { jump in { jump(replyTo.messageID) } }
                                : nil
                        )
                        .padding(.leading, 40)
                        .padding(.bottom, 2)
                    }
                    HStack {
                        Spacer(minLength: dynamicTypeSize.isAccessibilitySize ? 8 : 40)
                        VStack(alignment: .leading, spacing: 8) {
                            if !turn.text.isEmpty { PromptTextView(text: turn.text, mentionStyle: .onAccent) }
                            if let images = turn.images, !images.isEmpty {
                                ChatImageGallery(images: images, remote: remote)
                            }
                        }
                        .padding(.horizontal, 15).padding(.vertical, 10)
                        .background(
                            CantripHomeTheme.userBubbleSurface,
                            in: UnevenRoundedRectangle(
                                topLeadingRadius: 16,
                                bottomLeadingRadius: 16,
                                bottomTrailingRadius: 5,
                                topTrailingRadius: 16,
                                style: .continuous
                            )
                        )
                        .overlay(
                            UnevenRoundedRectangle(
                                topLeadingRadius: 16,
                                bottomLeadingRadius: 16,
                                bottomTrailingRadius: 5,
                                topTrailingRadius: 16,
                                style: .continuous
                            )
                            .strokeBorder(CantripHomeTheme.userBubbleBorder, lineWidth: 1)
                        )
                        .foregroundStyle(.white)
                        .frame(maxWidth: 640, alignment: .trailing)
                        .modifier(messageMenu(previewCornerRadius: 16))
                    }
                    if threadReplyCount > 0, let message = remoteMessage, let sessionID = cantripSessionID {
                        TurnThreadReplies(remote: remote, message: message, sessionID: sessionID, count: threadReplyCount)
                    }
                    if let clock = CantripActivityTimeFormat.clock(remoteMessage?.createdAt) {
                        Text(clock)
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.trailing, 6)
                    }
                    if let usage = remoteMessage?.promptUsage {
                        CantripPromptUsageLine(usage: usage)
                            .padding(.trailing, 6)
                    }
                    if let privacy = remoteMessage?.privacy, privacy.isVisible {
                        CantripPrivacyBadgeView(badge: privacy)
                            .padding(.leading, 40)
                            .padding(.trailing, 6)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        assistantHeaderBadge
                        assistantTimestampLabel
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        assistantHeaderBadge
                        assistantTimestampLabel
                    }
                }
                if let author = turn.author, !author.isEmpty {
                    if author.hasPrefix("Consolidated") || author.hasPrefix("Summary · ") {
                        Label(author, systemImage: "sparkles")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(author)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                let liveText: String = {
                    guard turn.streaming, let messageID = remoteMessage?.id else { return turn.text }
                    return remote.liveStreamingText.text(for: messageID) ?? turn.text
                }()
                let fold = turn.isLocalPrivate == true ? nil
                    : CantripWorkFold.make(text: liveText, work: remoteMessage?.work, streaming: turn.streaming)
                let placed = CantripReplyBlocks.placed(cantripSubagents)
                let activityModel: CantripTurnActivityModel? = {
                    guard turn.executionLane?.usesCantripRemote == true, let message = remoteMessage else { return nil }
                    let m = CantripTurnActivityModel.make(
                        message: message,
                        sessionID: cantripSessionID,
                        foldedConsultations: foldedConsultations,
                        streaming: turn.streaming,
                        isLocalPrivate: turn.isLocalPrivate == true
                    )
                    return m.hasActivity ? m : nil
                }()
                if turn.executionLane?.usesCantripRemote != true, hasIntermediateSteps {
                    IntermediateStepsView(
                        thinking: turn.thinking,
                        tools: turn.tools,
                        streaming: turn.streaming,
                        fullToolOutput: false
                    )
                }
                if !cantripApps.isEmpty {
                    CantripMCPAppStack(remote: remote, sessionID: cantripSessionID, apps: cantripApps)
                }
                if let activities = remoteMessage?.activities,
                   CantripBrowserPreviewLogic.showsPreview(for: activities, live: turn.streaming) {
                    CantripBrowserPreviewCard(
                        remote: remote,
                        live: turn.streaming,
                        activityKey: CantripBrowserPreviewLogic.latestActivityKey(in: activities),
                        onAttach: onAttachBrowserContext,
                        onOpenInspector: onInspectPage
                    )
                } else if let activities = remoteMessage?.activities,
                          let onInspectPage,
                          CantripBrowserPreviewLogic.showsInlineInspectButton(
                              for: activities,
                              isLatestBrowserReply: isLatestBrowserReply,
                              live: turn.streaming,
                              isLocalPrivate: turn.isLocalPrivate == true
                          ) {
                    CantripBrowserInspectPill(onInspect: onInspectPage)
                }
                if let fold {
                    if activityModel != nil {
                        // Answer text stays clean; progress notes & steps live inside Inspector -> Activity.
                        let answerText = fold.answer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !answerText.isEmpty {
                            replyParts(fold.answer, placed: [], checkpointsBefore: fold.noteCheckpoints)
                        } else if turn.streaming {
                            let latest = fold.latestNote
                            if !latest.isEmpty {
                                ChatAssistantText(text: latest, images: [], remote: remote,
                                                  messageID: remoteMessage?.id ?? turn.id.uuidString,
                                                  size: .small, secondary: true, loadsImages: false,
                                                  checkpointsBefore: fold.checkpointsBeforeLatestNote)
                            }
                        }
                    } else {
                        let split = fold.place(placed)
                        CantripWorkNotes(fold: fold) {
                            replyParts(fold.notes, placed: split.notes, size: .small)
                        }
                        replyParts(fold.answer, placed: split.answer, checkpointsBefore: fold.noteCheckpoints)
                    }
                } else {
                    replyParts(liveText, placed: activityModel != nil ? [] : placed)
                }
                if let message = remoteMessage,
                   turn.executionLane?.usesCantripRemote == true,
                   CantripReasoningTurnModel.hasReasoning(message) || activityModel != nil {
                    CantripInlineTurnReasoningDisclosure(
                        message: message,
                        sessionID: cantripSessionID,
                        remote: remote,
                        streaming: turn.streaming,
                        activityModel: activityModel,
                        isSelectedInInspector: isReasoningInspected || isActivityInspected,
                        onOpenInspector: CantripReasoningTurnModel.hasReasoning(message)
                            ? (onOpenReasoning ?? onOpenActivity)
                            : (onOpenActivity ?? onOpenReasoning),
                        onOpenTab: onOpenTab
                    )
                }
                if let checkpoint = remoteMessage?.checkpoint,
                   checkpoint.fileCount > 0,
                   let sessionID = cantripSessionID,
                   turn.executionLane?.usesCantripRemote == true,
                   turn.isLocalPrivate != true {
                    CantripTurnCheckpointPill(
                        checkpoint: checkpoint,
                        sessionID: sessionID,
                        remote: remote,
                        onComposeReviewPrompt: onComposeReviewPrompt
                    )
                }
                let rawCards = CantripCard.forReply(cards: remoteMessage?.cards ?? turn.cards,
                                                    weather: remoteMessage?.weatherCard ?? turn.weatherCard,
                                                    places: remoteMessage?.placeCard ?? turn.placeCard,
                                                    links: remoteMessage?.linkPreviews ?? turn.linkPreviews)
                // Build & transfer Smart Cards are consolidated into the quiet Activity strip + Inspector -> Activity on Cantrip.
                let cards = turn.executionLane?.usesCantripRemote == true
                    ? rawCards.filter { $0.type != "build" && $0.type != "transfer" }
                    : rawCards
                if !cards.isEmpty, turn.isLocalPrivate != true {
                    CantripCardStack(cards: cards, remote: remote)
                }
                if let onOpenSpace, turn.role == .assistant {
                    let lower = turn.text.lowercased()
                    if lower.contains("space ready:") || lower.contains("space updated:") {
                        CantripLiveChatSpaceLaunchCards(
                            messageText: turn.text,
                            remote: remote,
                            onOpenSpace: onOpenSpace
                        )
                    }
                }
                if let handoffs = remoteMessage?.delegations, !handoffs.isEmpty {
                    CantripHandoffStack(handoffs: handoffs, onOpenTab: onOpenTab)
                }
                if !turn.actions.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(turn.actions) { a in
                            Button { onAction(a) } label: { Text(a.label).font(.callout.weight(.medium)) }
                                .buttonStyle(.borderedProminent)
                                .tint(isCancel(a.command) ? Color.secondary : Color.accentColor)
                        }
                    }
                    .padding(.top, 4)
                }
                if let approval = turn.approval {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            approval.description ?? "This action needs approval.",
                            systemImage: "exclamationmark.shield"
                        )
                        .font(.caption)
                        if let command = approval.command, !command.isEmpty {
                            Text(command)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(6)
                        }
                        HStack(spacing: 8) {
                            ForEach(approval.choices, id: \.self) { choice in
                                Button(approvalTitle(choice)) {
                                    onApproval(choice)
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(
                                    choice == "deny"
                                        ? Color.secondary
                                        : Color.accentColor
                                )
                            }
                        }
                    }
                    .padding(10)
                    .background(
                        Color.orange.opacity(0.1),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                }
                if Self.shouldShowInlineThinkingIndicator(
                    turn: turn,
                    liveText: liveText,
                    showsWork: showsWork,
                    hasApps: !cantripApps.isEmpty,
                    hasSubagents: !cantripSubagents.isEmpty,
                    allowsInlineIndicator: showsInlineThinkingIndicator
                ) {
                    ThinkingView(size: 22, color: .gray, isLocalPrivate: turn.isLocalPrivate == true)
                        .accessibilityIdentifier("cantrip.turn.inlineThinkingMascot")
                }
                if !turn.streaming { CantripTurnEndLine(end: remoteMessage?.turnEnd) }
                if let err = turn.error {
                    Label(err, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.red)
                    if turn.isContinuable == true || turn.isRepeatedError == true, let sessionID = cantripSessionID {
                        TurnErrorActions(remote: remote, sessionID: sessionID, messageID: remoteMessage?.id,
                                         continuable: turn.isContinuable == true, repeated: turn.isRepeatedError == true)
                    }
                }
                if let onReply, let message = remoteMessage, !turn.streaming, turn.error == nil,
                   !turn.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    CantripReplyActionButton {
                        onReply(CantripMessageReplyDraft.from(
                            message: message,
                            defaultAuthor: turn.executionLane == .home ? "Cantrip Home" : nil
                        ))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Errors only: replies keep native text selection (Look Up, Translate, partial copy).
            .modifier(messageMenu())
        }
    }

    @ViewBuilder
    private var assistantHeaderBadge: some View {
        if let message = remoteMessage, message.thread != nil {
            CantripThreadHeader(lane: turn.executionLane, tag: message.thread, messageID: message.id,
                                sessionID: cantripSessionID, remote: remote, continues: threadLine == .start)
        } else if threadLine == .end {
            CantripThreadLaneRow(lane: turn.executionLane)
        } else if let lane = turn.executionLane {
            ExecutionLaneBadge(lane: lane)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    @ViewBuilder
    private var assistantTimestampLabel: some View {
        if let ts = CantripActivityTimeFormat.clock(remoteMessage?.createdAt) {
            Text(turn.streaming ? "\(ts) · Working" : ts)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
        } else if turn.streaming && turn.executionLane?.usesCantripRemote == true {
            Text("Working")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    /// Reply text with each finished subagent's card where the reply had got to when it ended.
    @ViewBuilder
    func replyParts(_ text: String, placed: [(block: Int, subagents: [CantripRemoteSubagent])],
                            size: CantripRichText.Size = .body, checkpointsBefore: Int = 0) -> some View {
        let parts = CantripReplyBlocks.split(text, before: placed.map(\.block))
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    CantripSubagentStack(remote: remote, sessionID: cantripSessionID,
                                         subagents: placed[index - 1].subagents)
                }
                if !part.isEmpty {
                    // Private Local renders Markdown like other tabs but never loads an image.
                    let local = turn.isLocalPrivate == true
                    ChatAssistantText(text: part, images: local ? [] : turn.images ?? [], remote: remote,
                                      messageID: local ? nil : (remoteMessage?.id ?? turn.id.uuidString),
                                      size: size, secondary: size == .small, loadsImages: !local,
                                      streaming: turn.streaming,
                                      checkpointsBefore: checkpointsBefore + ReplyCheckpoints.count(in: parts[..<index]))
                }
            }
        }
    }

    static func shouldShowInlineThinkingIndicator(
        turn: ChatTurn,
        liveText: String,
        showsWork: Bool,
        hasApps: Bool,
        hasSubagents: Bool,
        allowsInlineIndicator: Bool
    ) -> Bool {
        allowsInlineIndicator
            && turn.streaming
            && liveText.isEmpty
            && !showsWork
            && !hasApps
            && !hasSubagents
    }

    var hasIntermediateSteps: Bool {
        !(turn.thinking?.isEmpty ?? true) || !turn.tools.isEmpty
    }

    /// Actions (`onAction`, `onApproval`, `onOpenTab`) aren't compared: callers pass ones that
    /// only reach long-lived models, so an older copy does the same thing.
    static func == (lhs: TurnView, rhs: TurnView) -> Bool {
        lhs.turn == rhs.turn && lhs.remoteMessage == rhs.remoteMessage && lhs.remote === rhs.remote
            && lhs.cantripSessionID == rhs.cantripSessionID && lhs.threadLine == rhs.threadLine
            && lhs.foldedConsultations == rhs.foldedConsultations
            && lhs.isActivityInspected == rhs.isActivityInspected
            && lhs.isReasoningInspected == rhs.isReasoningInspected
            && lhs.isLatestBrowserReply == rhs.isLatestBrowserReply
            && lhs.threadReplyCount == rhs.threadReplyCount
            && lhs.showsInlineThinkingIndicator == rhs.showsInlineThinkingIndicator
            && (lhs.onInspectPage == nil) == (rhs.onInspectPage == nil)
            && (lhs.onAttachBrowserContext == nil) == (rhs.onAttachBrowserContext == nil)
            && (lhs.onReply == nil) == (rhs.onReply == nil)
            && (lhs.onComposeReviewPrompt == nil) == (rhs.onComposeReviewPrompt == nil)
    }

    /// Loads the reasoning text of a reply the Mac sent with step titles only.
    var reasoningLoader: (() async throws -> [CantripRemoteReasoningStep])? {
        guard let message = remoteMessage, message.reasoningBytes != nil, let sessionID = cantripSessionID else { return nil }
        let live = turn.streaming
        let remote = remote
        return { try await remote.reasoningSteps(sessionID: sessionID, messageID: message.id, live: live) }
    }

    /// Cantrip replies show reasoning steps; tool calls stay on the Mac.
    var cantripReasoning: [CantripRemoteReasoningStep] {
        guard turn.role == .assistant, turn.executionLane?.usesCantripRemote == true else { return [] }
        return CantripReasoningFormat.steps(for: remoteMessage, thinking: turn.thinking)
    }

    var showsWork: Bool {
        turn.executionLane?.usesCantripRemote == true ? !cantripReasoning.isEmpty : !turn.tools.isEmpty
    }

    var cantripApps: [CantripRemoteMCPAppSummary] {
        guard turn.role == .assistant else { return [] }
        return remoteMessage?.apps ?? []
    }

    /// Finished subagents; running ones are pinned above the composer.
    var cantripSubagents: [CantripRemoteSubagent] {
        guard turn.role == .assistant else { return [] }
        return (remoteMessage?.subagents ?? []).filter { !$0.status.isLive }
    }

    func approvalTitle(_ choice: String) -> String {
        switch choice {
        case "once": "Allow Once"
        case "session": "Allow Session"
        case "always": "Always Allow"
        case "deny": "Deny"
        default: choice.capitalized
        }
    }
}

/// "N Replies" under a Home prompt whose thread other messages split up. The count comes with
/// the conversation, so prompts in older pages stay current too; the row's builder reads it
/// (`counts(in:)`) and passes it in.
struct TurnThreadReplies: View {
    let remote: CantripRemoteModel
    let message: CantripRemoteMessage
    let sessionID: String
    let count: Int

    var body: some View {
        if count > 0 {
            CantripThreadRepliesButton(count: count, promptID: message.id, prompt: message.presentedText,
                                       sessionID: sessionID, remote: remote)
                .padding(.trailing, 6)
        }
    }

    /// Reply counts by prompt ID for the open tab; none while the loaded conversation is another tab's.
    @MainActor
    static func counts(in remote: CantripRemoteModel) -> [String: Int] {
        guard let session = remote.selectedSession, session.id == remote.selectedSessionID else { return [:] }
        return session.threadReplies ?? [:]
    }
}

/// Continue, or Start Fresh and Change Model, under a failed Cantrip reply in the open tab.
struct TurnErrorActions: View {
    @ObservedObject var remote: CantripRemoteModel
    let sessionID: String
    let messageID: String?
    let continuable: Bool
    let repeated: Bool

    var body: some View {
        if let session = remote.selectedSession, session.id == sessionID {
            if continuable, let messageID {
                CantripContinueButton(model: remote, session: session, messageID: messageID)
            }
            if repeated {
                CantripRepeatedErrorActions(model: remote, session: session)
            }
        }
    }
}

/// Keeps all reasoning and tool activity for one response behind one summary.
struct IntermediateStepsView: View {
    let thinking: String?
    let tools: [ToolActivity]
    let streaming: Bool
    let fullToolOutput: Bool
    @State var expanded = false

    var hasThinking: Bool {
        !(thinking?.isEmpty ?? true)
    }

    var stepCount: Int {
        tools.count + (hasThinking ? 1 : 0)
    }

    var isActive: Bool {
        streaming || tools.contains { !$0.done }
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let thinking, !thinking.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Reasoning", systemImage: "brain")
                            .font(.caption.weight(.semibold))
                        Text(thinking)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        Color(.tertiarySystemBackground),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                }
                ForEach(tools) { ToolRow(tool: $0, fullOutput: fullToolOutput) }
            }
            .padding(.top, 6)
        } label: {
            HStack(spacing: 7) {
                if isActive {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Text("Intermediate steps")
                    .fontWeight(.semibold)
                Spacer(minLength: 8)
                Text("\(stepCount) \(stepCount == 1 ? "step" : "steps")")
                    .foregroundStyle(.secondary)
            }
            .font(.caption)
        }
    }
}

/// Collapsible tool/skill activity row — the "see Hermes working" surface.
struct ToolRow: View {
    let tool: ToolActivity
    let fullOutput: Bool
    @State var expanded = false
    @Environment(\.cantripStepDetails) var loadStepDetails
    /// A remote step's input and output, loaded when the row opened (`remoteDetails`).
    @State var loaded: (ref: CantripRemoteStepRef, arguments: String, output: String?)?
    @State var loadError: String?
    @State var loadAttempt = 0

    var details: (arguments: String, output: String?)? {
        guard let ref = tool.remoteDetails else { return (tool.arguments, tool.output) }
        guard let loaded, loaded.ref == ref else { return nil }
        return (loaded.arguments, loaded.output)
    }

    var loadKey: String? {
        guard expanded, let ref = tool.remoteDetails, details == nil else { return nil }
        return "\(ref.stepID):\(ref.bytes):\(loadAttempt)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { withAnimation { expanded.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: tool.done ? "checkmark.circle.fill" : "circle.dotted")
                        .foregroundStyle(tool.done ? .green : .secondary)
                        .symbolEffect(.pulse, isActive: !tool.done)
                    Text(tool.label).font(.caption.weight(.semibold).monospaced())
                    Spacer()
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            if expanded {
                if let details {
                    if !details.arguments.isEmpty {
                        Text(details.arguments).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                    if let out = details.output, !out.isEmpty {
                        Text(out).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(fullOutput ? nil : 12)
                    }
                } else if let loadError {
                    Text(loadError).font(.caption2).foregroundStyle(.orange)
                    Button("Retry") { loadAttempt += 1 }.font(.caption2)
                } else {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Loading this step…").font(.caption2).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .task(id: loadKey) {
            guard loadKey != nil, let ref = tool.remoteDetails, let loadStepDetails else { return }
            loadError = nil
            do {
                let step = try await loadStepDetails(ref)
                loaded = (ref, [step.title, step.input].compactMap { $0 }.joined(separator: "\n"),
                          step.output ?? (step.state == "running" ? nil : step.state.capitalized))
            } catch is CancellationError {
                return
            } catch {
                loadError = "Couldn't load this step. \(error.localizedDescription)"
            }
        }
    }
}

/// Where the last dictation went in the composer, so cleanup can be swapped
/// in (or undone) and your edits before sending can be learned.
struct DictationInsertion: Equatable {
    let id: UUID
    let prefix: String
    var inserted: String
    var beforeCleanup: String?
    var undone = false
}

/// Why a turn ended, in the Mac's words; nothing after a normal finish or from an older Mac.
struct CantripTurnEndLine: View {
    let end: CantripTurnEnd?

    var body: some View {
        if let label = end?.label, !label.isEmpty {
            Label(label, systemImage: "info.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("cantrip.turnEnd")
        }
    }
}

#Preview("Turn end reasons") {
    VStack(alignment: .leading, spacing: 12) {
        CantripTurnEndLine(end: CantripTurnEnd(reason: "usageLimit", label: "Usage limit reached"))
        CantripTurnEndLine(end: CantripTurnEnd(reason: "crashed", label: "The agent stopped unexpectedly or couldn't start"))
        CantripTurnEndLine(end: CantripTurnEnd(reason: "unknown"))
    }
    .padding()
}
