import Foundation

enum RemoteHistory {
    static let pageSize = 30
    static let pageBytes = 192 * 1024
    /// The newest page (`recentExchanges`): up to that many whole exchanges while they fit in this
    /// many bytes, and always the newest exchange whole. Older ones load as the reader scrolls up.
    static let recentPageBytes = 128 * 1024
    /// With reasoning summaries, a reply whose reasoning is larger than this sends only its step
    /// titles and `reasoningBytes`: the client loads the text (`reasoning`) when it's opened.
    static let inlineReasoningBytes = 2_048
    /// With step summaries, a step whose input and output together are larger than this sends
    /// neither: the client loads them (`step`) when the step is opened.
    static let inlineStepBytes = 1_024
    static let summaryTitleBytes = 512

    /// `live`: the tab is still writing this reply (see `ChatMessage.workSplit`). `stepSummaries`:
    /// the client asked for `steps=summary`, so large steps carry `detailBytes` instead of their
    /// input and output. A busy tab's last turns hold hundreds of steps (0.5–1 MB of commands and
    /// their output) that a phone shows only once a step is opened; on a slow link they kept the
    /// conversation from loading at all. `reasoningSummaries`: the client asked for `reasoning=summary`,
    /// so long reasoning (up to 400 KB a reply, sent twice: as `thinking` and as steps) comes as step
    /// titles, with `reasoningBytes`; clients show it collapsed and load the text when it's opened.
    static func message(_ message: ChatMessage, live: Bool = false, stepSummaries: Bool = false,
                        reasoningSummaries: Bool = false) -> [String: Any] {
        let reasoning = ReasoningStep.steps(from: message.reasoningBlocks)
        let summarizesReasoning = reasoningSummaries && !reasoning.isEmpty
            && message.thinking.utf8.count > inlineReasoningBytes
        var result: [String: Any] = [
            "id": message.id.uuidString,
            // A child tab's card reads as a reply to clients that don't draw it.
            "role": message.childResult != nil ? "assistant" : message.role.rawValue,
            "text": TabMentions.stripConversationLinks(message.text),
            "thinking": summarizesReasoning ? "" : message.thinking,
            "activities": message.activities.map { activity -> [String: Any] in
                stepSummaries ? summary(activity) : step(activity)
            },
        ]
        if let author = message.author { result["author"] = author }
        if let createdAt = message.createdAt { result["createdAt"] = createdAt.timeIntervalSince1970 }
        if let completedAt = message.completedAt { result["completedAt"] = completedAt.timeIntervalSince1970 }
        if let ownerID = message.activityOwnerMessageID { result["activityOwnerMessageID"] = ownerID.uuidString }
        if let thread = message.threadID { result["threadID"] = thread.uuidString }
        if let replyTo = message.replyTo { result["replyTo"] = replyTo.snapshot }
        if message.role == .user, let usage = message.promptUsage, !usage.isEmpty {
            result["promptUsage"] = usage.snapshot
        }
        if message.role == .user,
           let notice = message.automatedNotice ?? AutomatedNotice.parse(message.text)?.metadata {
            result["automatedNotice"] = notice.snapshot
        }
        // Additive: why the turn ended, with the label every client shows. `text` keeps the backend's words.
        if let end = message.turnEnd?.snapshot { result["turnEnd"] = end }
        if let privacy = message.privacy {
            result["privacy"] = ["route": privacy.route, "mode": privacy.mode, "applied": privacy.applied,
                                 "label": privacy.label, "detail": privacy.detail]
        }
        if !message.delegations.isEmpty {
            result["delegations"] = message.delegations.map(\.snapshot)
        }
        if let handoff = message.handoffResult { result["handoffResult"] = handoff.snapshot }
        // Progress notes vs. the answer: clients fold the first `noteBlocks` markdown blocks.
        if let work = message.workSplit(live: live) { result["work"] = work.snapshot }
        if let child = message.childResult { result["childResult"] = child.snapshot }
        if let muse = message.muse {
            // `@muse` exchange: role handoff, author Muse; `text` is what to show.
            var exchange: [String: Any] = ["state": muse.state.rawValue, "chat": muse.chat]
            exchange["findings"] = muse.findings
            result["muse"] = exchange
        }
        // Home's Muse request card: the exact text, its state and the actions open now.
        if let card = message.museRequest { result["museRequest"] = card.snapshot }
        if let actionCard = message.actionCard { result["actionCard"] = actionCard.snapshot(includeApprovalNonce: false) }
        if let checkpoint = message.checkpoint { result["checkpoint"] = checkpoint.json }
        if !reasoning.isEmpty {
            result["reasoning"] = reasoning.enumerated().map { idx, step in
                let ts = idx < message.reasoningTimes.count ? message.reasoningTimes[idx] : nil
                return summarizesReasoning ? step.titleSnapshot(number: idx + 1, timestamp: ts)
                    : step.snapshot(number: idx + 1, timestamp: ts)
            }
        }
        if summarizesReasoning { result["reasoningBytes"] = message.thinking.utf8.count }
        if !message.builds.isEmpty {
            result["builds"] = message.builds.map { run in
                let log = stepSummaries ? nil
                    : message.activities.first(where: { $0.id == run.id }).flatMap { $0.outputTail ?? $0.output }
                return run.activitySnapshot(logText: log)
            }
        }
        let timeline = message.orderedActivityTimeline
        if !timeline.isEmpty {
            result["activityTimeline"] = timeline.map {
                $0.summarySnapshot(stripStepBodies: stepSummaries, stripReasoningBodies: summarizesReasoning)
            }
        }
        var subagents = message.activities.flatMap(\.subagentActivities)
        if subagents.isEmpty, message.role == .assistant {
            subagents = AntigravitySubagentTranscript.reconstructedActivities(fromText: message.text)
        }
        if !subagents.isEmpty {
            result["subagents"] = subagents.compactMap { activity in
                subagent(activity, textBlock: activity.subagent?.isActive == false
                         ? message.subagentTextBlock(activity.id) : nil)
            }
        }
        // Summaries only; clients fetch each view's payload on demand.
        if !message.apps.isEmpty, AppSettings.shared.copilotMCPApps {
            result["apps"] = message.apps.map { app -> [String: Any] in
                var item: [String: Any] = ["id": app.id, "serverName": app.serverName, "toolName": app.toolName]
                item["title"] = app.title
                item["prefersBorder"] = app.prefersBorder
                return item
            }
        }
        if !message.linkPreviews.isEmpty, AppSettings.shared.linkPreviewsEnabled {
            let previews = message.visibleLinkPreviews
            if !previews.isEmpty { result["linkPreviews"] = previews.map(\.snapshot) }
        }
        if let placeCard = message.placeCard {
            result["placeCard"] = placeCard.snapshot
        }
        if let weatherCard = message.weatherCard {
            result["weatherCard"] = weatherCard.snapshot
        }
        // Every card as generic blocks (`cards`); the keys above stay for clients from before them.
        let cards = message.cardDocuments(linkPreviews: AppSettings.shared.linkPreviewsEnabled)
        if !cards.isEmpty { result["cards"] = cards.map(\.snapshot) }
        if !message.inlineCanvases.isEmpty {
            result["inlineCanvases"] = message.inlineCanvases.map(\.snapshot)
        }
        return result
    }

    /// Monitor summary; contract shared with the web UI and Cantrip Agent.
    /// `textBlock`: a finished card follows that many reply blocks (see ReplyBlocks).
    static func subagent(_ activity: ToolActivity, textBlock: Int? = nil) -> [String: Any]? {
        let activity = AntigravitySubagentTranscript.enriched(activity)
        guard let info = activity.subagent else { return nil }
        let current = activity.children.last(where: { $0.state == .running }) ?? activity.children.last
        var item: [String: Any] = [
            "id": activity.id, "agentID": info.agentID, "name": info.name,
            "agentType": info.agentType, "summary": info.summary, "background": info.background,
            "status": info.status.rawValue, "startedAt": info.startedAt.timeIntervalSince1970,
            "steps": info.toolCalls ?? activity.children.count, "tokens": info.tokens,
            "canCancel": info.canCancel && info.isActive,
            "recentSteps": activity.children.suffix(6).map { step in
                ["title": step.title, "toolName": step.toolName, "state": state(step.state)]
            },
        ]
        item["model"] = info.model
        item["effort"] = info.effort
        item["finishedAt"] = info.finishedAt?.timeIntervalSince1970
        item["intent"] = info.intent
        item["currentStep"] = current?.title
        item["latestMessage"] = info.latestMessage
        item["error"] = info.error
        item["textBlock"] = textBlock
        let reasoning = ReasoningStep.steps(from: info.reasoning)
        if !reasoning.isEmpty {
            item["reasoning"] = reasoning.indices.suffix(8).map {
                reasoning[$0].snapshot(number: info.reasoningStepOffset + $0 + 1)
            }
        }
        return item
    }

    /// A reply's reasoning steps in full (`GET …/messages/<id>/reasoning`), for clients that got titles only.
    /// When `afterStep` is a positive 1-based step number, returns only steps whose 1-based `number > afterStep`
    /// along with `incremental: true`, `afterStep`, and `totalSteps` (backward-compatible with older clients).
    static func reasoning(_ message: ChatMessage, afterStep: Int? = nil) -> [String: Any] {
        let steps = ReasoningStep.steps(from: message.reasoningBlocks)
        let totalSteps = steps.count
        let cursor = max(0, afterStep ?? 0)
        let slice = cursor > 0
            ? Array(steps.enumerated().dropFirst(min(cursor, totalSteps)))
            : Array(steps.enumerated())
        var result: [String: Any] = [
            "reasoning": slice.map { idx, step in
                let ts = idx < message.reasoningTimes.count ? message.reasoningTimes[idx] : nil
                return step.snapshot(number: idx + 1, timestamp: ts)
            },
            "reasoningBytes": message.thinking.utf8.count,
            "totalSteps": totalSteps,
        ]
        if cursor > 0 {
            result["afterStep"] = cursor
            result["incremental"] = true
        }
        return result
    }

    /// A step with its full title, input and output (`GET …/messages/<id>/steps/<step>`).
    static func step(_ activity: ToolActivity) -> [String: Any] {
        var item: [String: Any] = [
            "id": activity.id,
            "title": activity.title,
            "toolName": activity.toolName,
            "state": state(activity.state),
        ]
        item["input"] = activity.input
        item["output"] = activity.output
        if let startedAt = activity.startedAt { item["startedAt"] = startedAt.timeIntervalSince1970 }
        if let finishedAt = activity.finishedAt { item["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if BrowserPreview.isBrowserTool(activity.toolName) { item["browser"] = true }
        return item
    }

    /// A step for a client that loads details on request: small steps whole, large ones with a bounded
    /// title and `detailBytes` (title, input and output sizes) in place of their input and output.
    static func summary(_ activity: ToolActivity) -> [String: Any] {
        let bytes = activity.title.utf8.count + (activity.input?.utf8.count ?? 0) + (activity.output?.utf8.count ?? 0)
        guard bytes > inlineStepBytes || activity.title.utf8.count > summaryTitleBytes else { return step(activity) }
        var item = step(activity)
        item["input"] = nil
        item["output"] = nil
        item["title"] = preview(activity.title, bytes: summaryTitleBytes)
        item["detailBytes"] = bytes
        return item
    }

    static func preview(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: bytes)
        while end.samePosition(in: text.unicodeScalars) == nil {
            end = text.utf8.index(before: end)
        }
        return String(text[..<end])
    }

    private static func state(_ state: ToolActivityState) -> String {
        switch state {
        case .running: return "running"
        case .succeeded: return "succeeded"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    // MARK: - Unified Delta Window Resolution (`?afterSeq=` & `?afterMessageID=`)

    /// Authoritative delta slice shared by both lock-free MVCC (`RemoteMVCCSnapshots`) and
    /// `@MainActor` (`RemoteSessionSnapshots`) session detail endpoints.
    ///
    /// Wire contract invariants (compatible with TestFlight 100308, 100309, macOS, Familiar, Web):
    /// - When `deltaStart == end` (empty `messages: []` caught-up delta), `deltaAnchorID` MUST be `nil`
    ///   and `previousMessageID` MUST name `messages[end - 1].id` so clients slice `prefix(anchor + 1)`
    ///   and never drop the latest response.
    /// - When `afterMessageID` is provided and missing from `messages`, returns `nil` (full recent page).
    /// - When `afterMessageID` is behind `messages.last` (`anchorIndex < end - 1`), `deltaStart` is
    ///   clamped `<= anchorIndex` even if `afterSeq == currentSeq` or `session_events` omitted a prompt,
    ///   preventing dropped messages and self-healing already-desynced clients immediately.
    struct DeltaPlan {
        let start: Int
        let deltaAnchorID: UUID?
        let previousMessageID: UUID?
        let afterSeq: UInt64?
        let latestSeq: UInt64
        let events: [[String: Any]]?
    }

    static func resolveDeltaWindow(
        messages: [ChatMessage],
        end: Int,
        liveReplyID: UUID?,
        afterMessageID: UUID?,
        afterSeq: UInt64?,
        currentSeq: UInt64,
        isPrivateOrLocalPrivate: Bool,
        fetchEvents: (_ afterSeq: UInt64, _ limit: Int) -> [StateStore.StoredSessionEvent],
        fetchMessageIDsAfterSeq: (_ afterSeq: UInt64) -> Set<UUID>
    ) -> DeltaPlan? {
        guard end == messages.endIndex, !messages.isEmpty else { return nil }
        guard afterSeq != nil || afterMessageID != nil else { return nil }

        // If the client supplied `afterMessageID`, it MUST still exist in `messages`; otherwise
        // fall back cleanly to the normal recent-exchanges page so deleted/compacted anchors heal.
        let anchorIndex: Int?
        if let afterMessageID {
            guard let found = messages[..<end].lastIndex(where: { $0.id == afterMessageID }) else {
                return nil
            }
            anchorIndex = found
        } else {
            anchorIndex = nil
        }

        // 1. Unified durable sequence delta (`?afterSeq=`), reconciled against `afterMessageID`.
        if let afterSeq, !isPrivateOrLocalPrivate, afterSeq <= currentSeq {
            let maxEvents = 256
            let stored = fetchEvents(afterSeq, maxEvents)
            let hasReset = stored.contains {
                $0.kind == "conversation_reset" || $0.kind == "sse_message_deleted"
            }
            if stored.count < maxEvents && !hasReset {
                let eventObjects: [[String: Any]] = stored.map { ev in
                    var obj: [String: Any] = [
                        "seq": ev.seq,
                        "kind": ev.kind,
                        "timestamp": ev.timestamp.timeIntervalSince1970,
                    ]
                    if let mid = ev.messageID { obj["messageID"] = mid.uuidString }
                    if let sseEvent = ev.sseEvent { obj["sseEvent"] = sseEvent }
                    return obj
                }
                var deltaStart = end
                // Asked for a caught-up cursor too: `messages` can hold new messages whose save, and
                // so their sequence numbers, came after `currentSeq` was read. They are sent now and
                // the cursor stays, so the next fetch covers whatever that save recorded.
                var touched = fetchMessageIDsAfterSeq(afterSeq)
                if afterSeq < currentSeq {
                    touched.formUnion(stored.compactMap(\.messageID))
                    if let liveReplyID { touched.insert(liveReplyID) }
                }
                if let earliest = messages[..<end].firstIndex(where: { touched.contains($0.id) }) {
                    deltaStart = min(deltaStart, earliest)
                }
                if let anchorIndex {
                    // If the client is missing messages after `anchorIndex` (unflushed WAL, user/handoff
                    // message without SSE event, or previously truncated tail), include from `anchorIndex`.
                    if anchorIndex < end - 1 {
                        deltaStart = min(deltaStart, anchorIndex)
                    } else if let liveReplyID, messages[anchorIndex].id == liveReplyID {
                        deltaStart = min(deltaStart, anchorIndex)
                    }
                } else if let liveReplyID,
                          let liveIdx = messages[..<end].lastIndex(where: { $0.id == liveReplyID }) {
                    deltaStart = min(deltaStart, liveIdx)
                }

                if end - deltaStart <= pageSize {
                    // Never emit `deltaAnchorID` on an empty delta (`deltaStart == end`); older clients
                    // treat `deltaAnchorID` as the first replaced index and would slice off the last reply.
                    let anchorID: UUID? = deltaStart < end ? messages[deltaStart].id : nil
                    let prevID: UUID? = deltaStart > 0 ? messages[deltaStart - 1].id : nil
                    return DeltaPlan(
                        start: deltaStart,
                        deltaAnchorID: anchorID,
                        previousMessageID: prevID,
                        afterSeq: afterSeq,
                        latestSeq: currentSeq,
                        events: eventObjects
                    )
                }
            }
            // If `?afterSeq=` overflowed or saw a reset/deletion, fall back to a full recent page.
            return nil
        }

        // 2. Backward-compatible `?afterMessageID=` delta (e.g. TestFlight 100308 omitting `afterSeq`).
        guard let anchorIndex else { return nil }
        var deltaStart = anchorIndex
        if let liveReplyID,
           let liveIdx = messages[..<end].lastIndex(where: { $0.id == liveReplyID }),
           liveIdx < deltaStart {
            deltaStart = liveIdx
        }
        guard end - deltaStart <= pageSize else { return nil }
        return DeltaPlan(
            start: deltaStart,
            deltaAnchorID: messages[deltaStart].id,
            previousMessageID: deltaStart > 0 ? messages[deltaStart - 1].id : nil,
            afterSeq: nil,
            latestSeq: currentSeq,
            events: nil
        )
    }
}

extension ChatSession {
    /// How many recent messages are searched for running background agents: an agent a turn
    /// started keeps running through the next few turns, never across dozens.
    static let backgroundAgentWindow = 40

    /// The reply the tab is still writing, if it's running.
    var liveReplyID: UUID? {
        isStreaming ? messages.last(where: { $0.role == .assistant })?.id : nil
    }

    /// Background agents still running in this tab (watchers, `side-` requests…), oldest first.
    var liveBackgroundAgents: [ToolActivity] {
        messages.suffix(Self.backgroundAgentWindow).flatMap(\.activities).flatMap(\.subagentActivities)
            .filter { $0.subagent?.background == true && $0.subagent?.isActive == true }
    }
}
