import Foundation

struct ChatMessage: Identifiable, Equatable, Codable {
    var id = UUID()
    let role: Role
    var text: String
    /// Local creation timestamp for message headers and timeline ordering (nil on legacy transcripts).
    var createdAt: Date? = Date()
    /// When an assistant turn finished streaming (nil while still running or on legacy transcripts).
    var completedAt: Date? = nil
    var activities: [ToolActivity] = [] {
        didSet { recordSubagentEnds() }
    }
    /// UTF-8 length of `text` when each subagent (by activity ID) finished; its card sits there.
    var subagentEnds: [String: Int] = [:]
    /// UTF-8 length of `text` when each tool call started: text before the last one is progress
    /// notes, text after it the answer (`workSplit`). Saved with the transcript.
    var toolMarks: [Int] = []
    /// Private Local only: this reply's tool calls, replayed with later questions. Saved with the transcript.
    var toolCalls: [ConversationToolCall] = []
    /// A tool call started since the last text: the next text starts a new paragraph.
    var breaksBeforeText = false
    /// Streamed reasoning (thinking deltas) — shown collapsed in the UI.
    var thinking: String = ""
    /// UTF-8 offsets in `thinking` where each reasoning block starts.
    var reasoningStarts: [Int] = []
    /// Wall-clock start timestamps parallel to `reasoningStarts`.
    var reasoningTimes: [Date] = []
    /// Chronological activity timeline for this turn (reasoning, steps, builds, consultations, subagents).
    var activityTimeline: [TurnActivityEvent] = []
    /// Monotonic sequence counter for `activityTimeline` completion-order tie-breaking.
    var nextTimelineSequence: Int = 0
    /// Tool calls and answer length at the last reasoning; a change starts a new block.
    var reasoningMark: ReasoningMark?
    /// Which model produced this (council mode) — shown as a caption.
    var author: String?
    /// Associates persisted transcript messages with their durable run.
    var runID: UUID?
    /// Interactive MCP App views returned by this reply's tool calls.
    var apps: [MCPAppPayload] = []
    /// A prompt's context size and its run's token use.
    var promptUsage: PromptUsage?
    /// Cantrip Home work handed to project tabs from this reply.
    var delegations: [CantripHomeDelegation] = []
    /// Set once a multi-agent delegation batch on this message has finished consolidating (or
    /// been marked settled without consolidation), preventing duplicate synthesis across restarts.
    var agentConsolidationCompletedAt: Date?
    /// Set on a synthesized assistant message pointing back to the delegating assistant message
    /// whose Specialist Agent results it consolidated into one suggestion.
    var consolidatedFromMessageID: UUID?
    /// True when the consolidated reply incorporated any `localOnly` Specialist Agent (never
    /// replayed into cloud `previousTurns` or sent in raw notification previews).
    var consolidatedLocalOnly: Bool?
    /// Cantrip Home only: a handed-off tab's result card (role `handoff`).
    var handoffResult: CantripHomeHandoffResult?
    /// A child tab's card in its parent (role `handoff`; `ChildTabs.swift`).
    var childResult: ChildTab?
    /// The ID of the prompt that started this message's thread (a prompt's own ID for itself).
    /// Nil for history from before threads were recorded: it gets no tag rather than a guess.
    var threadID: UUID?
    /// An explicit quote-reply to a specific earlier response (or a message inside a child tab).
    var replyTo: MessageReplyReference?
    /// True only for a message the user typed (`ChatSession.receive`'s `fromUser`), never one a tab,
    /// Home, a waiter or a model wrote. Stays on this Mac. Nil when unknown (older messages).
    var typedByUser: Bool?
    /// A Continue prompt: the earlier failed run it picks up (Continue on that run's message).
    var continuesRunID: UUID?
    /// Rich web link preview cards resolved for URLs in this assistant reply.
    var linkPreviews: [LinkPreviewCard] = []
    /// Interactive map card with place pins resolved from this assistant reply.
    var placeCard: PlaceCard?
    /// Forecast card for this reply's `weather` block (Open-Meteo data, or why there's none).
    var weatherCard: WeatherCard?
    /// A card from a tool result (built by Cantrip, or a model's `card` block verified against it).
    var cards: [CardDocument] = []
    /// Tier 3 unconstrained inline live canvases (`cantrip-canvas`) embedded inside this reply.
    var inlineCanvases: [InlineCanvasDocument] = []
    /// Declarative Apple Watch interactive surface (`cantrip-watch`) verified for this reply.
    var watchSurface: WatchSurface?
    /// The Privacy Gate's route for this request (on the user's message of a Home turn).
    var privacy: PrivacyBadge?
    /// Builds, test runs and uploads this reply's commands ran, each shown as a live card.
    var builds: [BuildRun] = []
    /// An `@muse` exchange (role `handoff`, author "Muse"): Muse's words, never a model turn.
    var muse: MuseExchange?
    /// A Muse request Home wrote, waiting for the user's Send (`MuseRequests`).
    var museRequest: MuseRequestCard?
    /// An approval-gated Action Broker card awaiting explicit human Approve / Edit / Cancel.
    var actionCard: ActionBrokerCard?
    /// Assistant message ID that owns a consultation `.handoff` card in Cantrip's Activity strip & timeline.
    var activityOwnerMessageID: UUID? = nil
    /// Additive presentation metadata for automated wake-up prompts (`cantrip schedule wait` / `add`);
    /// never alters `text` sent to the model.
    var automatedNotice: AutomatedNoticeMetadata? = nil
    /// Why the turn behind this error or reply ended, when it didn't simply finish.
    var turnEnd: TurnEnd? = nil
    /// Non-intrusive shadow-index git checkpoint recorded when this coding turn edited files.
    var checkpoint: TurnCheckpointSummary? = nil
    /// Notes steered into the turn while it wrote this reply, and whether it read them.
    var steeringNotes: [SteeringNote] = []
    /// `handoff`: a Home result card posted by Cantrip, never a model turn.
    /// `freshStart`: the Start Fresh divider; turns above it are never sent to the model.
    enum Role: String, Codable { case user, assistant, error, handoff, freshStart }
    /// A card or divider Cantrip put into the conversation: not part of any turn.
    var isCard: Bool { role == .handoff || role == .freshStart }
    struct ReasoningMark: Equatable {
        let activities: Int
        let textBytes: Int
    }
    // Activities and thinking are runtime-only; transcripts skip them.
    private enum CodingKeys: String, CodingKey {
        case id, role, text, createdAt, completedAt, author, runID, apps, promptUsage, delegations, handoffResult, freshStart, childResult
        case agentConsolidationCompletedAt, consolidatedFromMessageID, consolidatedLocalOnly
        case threadID, replyTo, continuesRunID, linkPreviews, placeCard, weatherCard, cards, inlineCanvases, watchSurface, builds, privacy, muse, museRequest, actionCard
        case toolMarks, toolCalls, reasoningTimes, activityTimeline, nextTimelineSequence, activityOwnerMessageID, automatedNotice, turnEnd, checkpoint, typedByUser, steeringNotes
    }
}

extension ChatMessage {
    /// Link previews to show: none for links this reply's map card already covers, and none for
    /// weather sites under a weather card.
    var visibleLinkPreviews: [LinkPreviewCard] {
        CardComposer.visibleLinks(PlaceLinkFilter.visible(linkPreviews, placeCard: placeCard, text: text), main: mainCard)
    }

    /// The reply's one main card, from whichever source it has.
    var mainCard: CardDocument? {
        CardComposer.mainCard(weather: weatherCard, places: placeCard, cards: cards)
    }

    /// Every card under the reply, as generic blocks: the main card, then link cards. A Home
    /// run's result can carry several cards; they follow the main one.
    func cardDocuments(linkPreviews showsLinks: Bool) -> [CardDocument] {
        let extra = weatherCard == nil && placeCard == nil ? Array(cards.dropFirst()) : []
        let documents = CardComposer.documents(main: mainCard, links: showsLinks ? visibleLinkPreviews : [])
        // A reply's builds are one card that reports what ran while it was written, so it comes before its answer's cards.
        return (BuildRun.card(for: builds).map { [$0] } ?? []) + Array(documents.prefix(1)) + extra + documents.dropFirst()
    }

    /// Appends streamed reasoning. Reasoning after a new tool call or answer text is a new block.
    mutating func appendThinking(_ delta: String, at date: Date = Date()) {
        thinking += delta
        guard delta.contains(where: { !$0.isWhitespace }) else { return }
        let mark = ReasoningMark(activities: activities.count, textBytes: text.utf8.count)
        if reasoningStarts.isEmpty || reasoningMark != mark {
            reasoningStarts.append(max(0, thinking.utf8.count - delta.utf8.count))
            reasoningTimes.append(date)
        }
        reasoningMark = mark
        recordReasoningTimeline(at: date)
    }

    /// Notes where the reply had got to when each subagent ended; a revived agent is re-noted.
    private mutating func recordSubagentEnds() {
        for agent in activities.flatMap(\.subagentActivities) {
            guard let info = agent.subagent else { continue }
            if info.isActive {
                subagentEnds[agent.id] = nil
            } else if subagentEnds[agent.id] == nil {
                subagentEnds[agent.id] = text.utf8.count
            }
        }
    }

    /// Reply block a finished subagent's card follows (0 = before the text).
    func subagentTextBlock(_ activityID: String) -> Int {
        guard let end = subagentEnds[activityID] else { return 0 }
        return ReplyBlocks.block(atOffset: end, in: text)
    }

    /// Where the reply's progress notes end and its answer begins, by markdown block
    /// (`ReplyBlocks`): text written before its last tool call is notes, text after it the
    /// answer. A finished reply that ended on a tool call (a question for the user, a run that
    /// stopped) has its last note as the answer. Nil when it has no notes to fold.
    struct WorkSplit: Equatable {
        /// Leading blocks that are notes; the answer is every block after them.
        let noteBlocks: Int
        /// Runs of notes between tool calls that have text.
        let notes: Int
        /// Tool calls the reply made.
        let steps: Int
        /// Whether any answer text follows the last tool call yet.
        let hasAnswer: Bool

        var snapshot: [String: Any] {
            ["noteBlocks": noteBlocks, "notes": notes, "steps": steps, "hasAnswer": hasAnswer]
        }
    }

    /// `live`: the tab is still writing this reply, so text after the last tool call may be
    /// on its way and the newest note stays with the others.
    func workSplit(live: Bool) -> WorkSplit? {
        guard role == .assistant, let last = toolMarks.last else { return nil }
        let starts = ReplyBlocks.starts(in: text)
        let noteBlocks = starts.filter { $0 < last }.count
        guard noteBlocks > 0 else { return nil }
        // First block of each run of notes between tool calls.
        var runs: [Int] = []
        var from = 0
        for mark in toolMarks where mark > from {
            if let first = starts.firstIndex(where: { $0 >= from && $0 < mark }) { runs.append(first) }
            from = mark
        }
        if starts.count > noteBlocks || live {
            return WorkSplit(noteBlocks: noteBlocks, notes: runs.count, steps: toolMarks.count,
                             hasAnswer: starts.count > noteBlocks)
        }
        guard runs.count > 1, let answerStart = runs.last else { return nil }
        return WorkSplit(noteBlocks: answerStart, notes: runs.count - 1, steps: toolMarks.count, hasAnswer: true)
    }

    /// `thinking` split into its blocks (usually one per model call).
    var reasoningBlocks: [String] {
        let bytes = Array(thinking.utf8)
        let starts = reasoningStarts.isEmpty ? [0] : reasoningStarts
        return starts.indices.compactMap { index in
            let end = index + 1 < starts.count ? starts[index + 1] : bytes.count
            guard starts[index] < end, end <= bytes.count else { return nil }
            let block = String(decoding: bytes[starts[index]..<end], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return block.isEmpty ? nil : block
        }
    }
}

extension ChatMessage {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        let storedRole = try container.decode(Role.self, forKey: .role)
        text = try container.decode(String.self, forKey: .text)
        createdAt = try? container.decodeIfPresent(Date.self, forKey: .createdAt)
        completedAt = try? container.decodeIfPresent(Date.self, forKey: .completedAt)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        runID = try container.decodeIfPresent(UUID.self, forKey: .runID)
        apps = (try? container.decodeIfPresent([MCPAppPayload].self, forKey: .apps)) ?? []
        promptUsage = try? container.decodeIfPresent(PromptUsage.self, forKey: .promptUsage)
        delegations = (try? container.decodeIfPresent(
            [CantripHomeDelegation].self, forKey: .delegations
        )) ?? []
        agentConsolidationCompletedAt = try? container.decodeIfPresent(
            Date.self, forKey: .agentConsolidationCompletedAt
        )
        consolidatedFromMessageID = try? container.decodeIfPresent(
            UUID.self, forKey: .consolidatedFromMessageID
        )
        consolidatedLocalOnly = try? container.decodeIfPresent(
            Bool.self, forKey: .consolidatedLocalOnly
        )
        handoffResult = try? container.decodeIfPresent(
            CantripHomeHandoffResult.self, forKey: .handoffResult
        )
        childResult = try? container.decodeIfPresent(ChildTab.self, forKey: .childResult)
        threadID = try? container.decodeIfPresent(UUID.self, forKey: .threadID)
        replyTo = try? container.decodeIfPresent(MessageReplyReference.self, forKey: .replyTo)
        typedByUser = try? container.decodeIfPresent(Bool.self, forKey: .typedByUser)
        continuesRunID = try? container.decodeIfPresent(UUID.self, forKey: .continuesRunID)
        linkPreviews = (try? container.decodeIfPresent([LinkPreviewCard].self, forKey: .linkPreviews)) ?? []
        placeCard = try? container.decodeIfPresent(PlaceCard.self, forKey: .placeCard)
        weatherCard = try? container.decodeIfPresent(WeatherCard.self, forKey: .weatherCard)
        cards = (try? container.decodeIfPresent([CardDocument].self, forKey: .cards)) ?? []
        inlineCanvases = (try? container.decodeIfPresent([InlineCanvasDocument].self, forKey: .inlineCanvases)) ?? []
        watchSurface = try? container.decodeIfPresent(WatchSurface.self, forKey: .watchSurface)
        muse = try? container.decodeIfPresent(MuseExchange.self, forKey: .muse)
        museRequest = try? container.decodeIfPresent(MuseRequestCard.self, forKey: .museRequest)
        actionCard = try? container.decodeIfPresent(ActionBrokerCard.self, forKey: .actionCard)
        toolMarks = (try? container.decodeIfPresent([Int].self, forKey: .toolMarks)) ?? []
        toolCalls = (try? container.decodeIfPresent([ConversationToolCall].self, forKey: .toolCalls)) ?? []
        reasoningTimes = (try? container.decodeIfPresent([Date].self, forKey: .reasoningTimes)) ?? []
        activityTimeline = (try? container.decodeIfPresent([TurnActivityEvent].self, forKey: .activityTimeline)) ?? []
        nextTimelineSequence = (try? container.decodeIfPresent(Int.self, forKey: .nextTimelineSequence)) ?? activityTimeline.map(\.sequence).max() ?? 0
        activityOwnerMessageID = try? container.decodeIfPresent(UUID.self, forKey: .activityOwnerMessageID)
        automatedNotice = try? container.decodeIfPresent(AutomatedNoticeMetadata.self, forKey: .automatedNotice)
        turnEnd = try? container.decodeIfPresent(TurnEnd.self, forKey: .turnEnd)
        checkpoint = try? container.decodeIfPresent(TurnCheckpointSummary.self, forKey: .checkpoint)
        steeringNotes = (try? container.decodeIfPresent([SteeringNote].self, forKey: .steeringNotes)) ?? []
        // A saved build still running was cut off (Cantrip restarted): nothing will finish it.
        builds = ((try? container.decodeIfPresent([BuildRun].self, forKey: .builds)) ?? []).map { build in
            var build = build
            if build.state == .running { build.finish(.ended, at: Date()) }
            return build
        }
        if (try? container.decodeIfPresent(Bool.self, forKey: .freshStart)) == true {
            role = .freshStart
        } else {
            role = handoffResult == nil && childResult == nil && muse == nil ? storedRole : .handoff
        }
        if role == .assistant, text.contains("](conversation://") {
            activities = AntigravitySubagentTranscript.reconstructedActivities(fromText: text)
            recordSubagentEnds()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        // Result cards are saved as assistant messages and dividers as errors, so builds without
        // those roles still load the transcript; `handoffResult` / `freshStart` mark them.
        let storedRole: Role = switch role {
        case .handoff where handoffResult != nil || childResult != nil: .assistant
        case .freshStart: .error
        default: role
        }
        try container.encode(storedRole, forKey: .role)
        if role == .freshStart { try container.encode(true, forKey: .freshStart) }
        try container.encode(text, forKey: .text)
        try container.encodeIfPresent(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(completedAt, forKey: .completedAt)
        try container.encodeIfPresent(author, forKey: .author)
        try container.encodeIfPresent(runID, forKey: .runID)
        if !apps.isEmpty { try container.encode(apps, forKey: .apps) }
        try container.encodeIfPresent(promptUsage, forKey: .promptUsage)
        if !delegations.isEmpty { try container.encode(delegations, forKey: .delegations) }
        try container.encodeIfPresent(agentConsolidationCompletedAt, forKey: .agentConsolidationCompletedAt)
        try container.encodeIfPresent(consolidatedFromMessageID, forKey: .consolidatedFromMessageID)
        try container.encodeIfPresent(consolidatedLocalOnly, forKey: .consolidatedLocalOnly)
        try container.encodeIfPresent(handoffResult, forKey: .handoffResult)
        try container.encodeIfPresent(childResult, forKey: .childResult)
        try container.encodeIfPresent(threadID, forKey: .threadID)
        try container.encodeIfPresent(replyTo, forKey: .replyTo)
        try container.encodeIfPresent(typedByUser, forKey: .typedByUser)
        try container.encodeIfPresent(continuesRunID, forKey: .continuesRunID)
        if !linkPreviews.isEmpty { try container.encode(linkPreviews, forKey: .linkPreviews) }
        try container.encodeIfPresent(placeCard, forKey: .placeCard)
        try container.encodeIfPresent(weatherCard, forKey: .weatherCard)
        if !cards.isEmpty { try container.encode(cards, forKey: .cards) }
        if !inlineCanvases.isEmpty { try container.encode(inlineCanvases, forKey: .inlineCanvases) }
        try container.encodeIfPresent(watchSurface, forKey: .watchSurface)
        if !builds.isEmpty { try container.encode(builds, forKey: .builds) }
        try container.encodeIfPresent(muse, forKey: .muse)
        try container.encodeIfPresent(museRequest, forKey: .museRequest)
        try container.encodeIfPresent(actionCard, forKey: .actionCard)
        if !toolMarks.isEmpty { try container.encode(toolMarks, forKey: .toolMarks) }
        if !toolCalls.isEmpty { try container.encode(toolCalls, forKey: .toolCalls) }
        if !reasoningTimes.isEmpty { try container.encode(reasoningTimes, forKey: .reasoningTimes) }
        if !activityTimeline.isEmpty { try container.encode(activityTimeline, forKey: .activityTimeline) }
        if nextTimelineSequence > 0 { try container.encode(nextTimelineSequence, forKey: .nextTimelineSequence) }
        try container.encodeIfPresent(activityOwnerMessageID, forKey: .activityOwnerMessageID)
        try container.encodeIfPresent(automatedNotice, forKey: .automatedNotice)
        try container.encodeIfPresent(turnEnd, forKey: .turnEnd)
        try container.encodeIfPresent(checkpoint, forKey: .checkpoint)
        if !steeringNotes.isEmpty { try container.encode(steeringNotes, forKey: .steeringNotes) }
    }
}

struct QueuedPrompt: Identifiable, Equatable {
    let id: UUID
    let text: String
    let includesAmbientContext: Bool
    /// Set only on the notice Cantrip writes when a `cantrip schedule wait` waiter ends
    /// (`ChatSession.receiveWaitNotice`); the text alone never makes a message one.
    var waitNotice: WaitNotice?
    /// An explicit quote-reply attached to this queued prompt.
    var replyTo: MessageReplyReference?
    let queuedAt: Date?
    /// `ChatMessage.typedByUser`. An edited or merged item loses it.
    var typedByUser: Bool?

    init(id: UUID = UUID(), text: String, includesAmbientContext: Bool, waitNotice: WaitNotice? = nil,
         replyTo: MessageReplyReference? = nil, queuedAt: Date? = Date(), typedByUser: Bool? = nil) {
        self.id = id
        self.text = text
        self.includesAmbientContext = includesAmbientContext
        self.waitNotice = waitNotice
        self.replyTo = replyTo
        self.queuedAt = queuedAt
        self.typedByUser = typedByUser
    }
}

