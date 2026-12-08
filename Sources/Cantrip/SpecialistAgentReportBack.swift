import Foundation

/// Coordinates concise, attributed completion and failure summaries when Cantrip Home or
/// Familiar Main Feed delegates work to a Specialist Agent (`cantrip-delegate` with `agentID`).
///
/// Guarantees:
/// - Delivers report-backs strictly to the originating chat (`homeSession` or `familiarSession`),
///   never leaking coding project tab details into Familiar.
/// - Direct 1:1 Specialist Agent chats never post back to Home or Familiar.
/// - Strict idempotency across refreshes and restarts via `delegation.reportBackPostedAt` plus
///   existing `handoffResult` lookup and `delegation.id` notification deduplication.
/// - Zero re-delegation loops: report-backs post as `.handoff` data cards (never model turns)
///   and strip any fenced protocol blocks before summarizing.
/// - Single notification routed to the originating chat/app without duplicating the raw agent
///   session's completion alert.
enum SpecialistAgentReportBack {
    nonisolated static let summaryLimit = 1_200
    nonisolated static let failureLimit = 400

    /// Closing instruction appended to Specialist Agent handoff briefs so the agent writes a
    /// concise, high-signal summary section ready to report back to the originating chat.
    nonisolated static func closingInstruction(originName: String) -> String {
        "When you finish, end your final reply with a concise \"Summary:\" section covering the key "
            + "recommendation or decision, concrete numbers or findings, and any action items "
            + "(3–6 short bullets or 2–4 concise sentences); \(originName) delivers that summary back "
            + "to the originating chat while full details stay here."
    }

    /// Headline for Specialist Agent handoff result cards (`CantripHomeHandoffResult.headline`).
    nonisolated static func headline(tabTitle: String, state: CantripHomeHandoffResult.State) -> String {
        let agent = tabTitle.isEmpty ? "Specialist Agent" : tabTitle
        switch state {
        case .working: return "\(agent) is working"
        case .needsInput: return "\(agent) needs your answer"
        case .completed: return "Summary from \(agent)"
        case .failed: return "\(agent) couldn't finish"
        case .cancelled: return "\(agent) stopped"
        }
    }

    // MARK: - Summary & Failure Extraction

    private static let explicitSummaryHeaderPattern =
        #"^(?:#{1,6}\s*)?(?:[*_]{1,2})?(?:summary|key\s+takeaways|takeaways|outcome|result|bottom\s+line|tl;dr)(?:[*_]{1,2})?\s*:?(?:[*_]{1,2})?\s*"#

    private static let leadingNarrationPatterns: [String] = [
        #"^(?:i'll|i will|let me|starting by|i'm going to|going to|checking|looking up|searching|pulling|reviewing)\b"#,
        #"^(?:sure|got it|on it|working on|taking a look)\b"#,
    ]

    private static let trailingSignOffPatterns: [String] = [
        #"^(?:let me know if|feel free to|happy to help|if you(?:'d| would) like me to|would you like me to|want me to|do you want me to|just say the word|reach out if)\b"#,
    ]

    /// Extracts a concise, genuinely useful multi-line summary (key recommendation, concrete
    /// numbers/findings, action items) from a Specialist Agent's reply, stripping fenced protocol
    /// blocks, raw code/tool logs, leading narration, and filler sign-offs.
    nonisolated static func extractSummary(from reply: String, limit: Int = summaryLimit) -> String {
        let stripped = stripProtocolAndCardBlocks(reply)
        if let section = explicitSummarySection(from: stripped), !section.isEmpty {
            return trimToLimit(section, limit: limit)
        }
        let fallback = structuredFallbackSummary(from: stripped)
        if !fallback.isEmpty {
            return trimToLimit(fallback, limit: limit)
        }
        return CantripHomeDelegations.briefOutcome(stripped, limit: min(limit, 500))
    }

    /// Extracts a concise, sanitized failure explanation without raw protocol fences or stack dumps.
    nonisolated static func extractFailure(from errorText: String, limit: Int = failureLimit) -> String {
        let stripped = stripProtocolAndCardBlocks(errorText)
        let lines = stripped.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var kept: [String] = []
        var inFence = false
        for line in lines {
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence { continue }
            // Drop noisy raw stack frames once we already have a readable failure reason.
            if !kept.isEmpty && isStackFrameLine(line) { break }
            let clean = cleanInlineMarkdown(line)
            if !clean.isEmpty { kept.append(clean) }
        }
        let joined = kept.joined(separator: " ")
        let result = joined.isEmpty ? "The specialist agent couldn't finish this request." : joined
        return CantripHomeDelegations.shortened(result, limit: limit)
    }

    /// Strips fenced `cantrip-*`, `places`, `weather`, `card`, and `watch` blocks so untrusted
    /// structured blocks from an agent's output never leak into a report-back summary.
    nonisolated static func stripProtocolAndCardBlocks(_ text: String) -> String {
        CantripHomeProtocol.visibleText(text, streaming: false)
    }

    /// Extracts the last explicit summary section (e.g. `Summary:`, `**Key Takeaways:**`,
    /// `## Summary`, `Outcome:`) outside code fences, preserving concise bullet lines and numbers.
    private nonisolated static func explicitSummarySection(from reply: String) -> String? {
        var section: [String]?
        var inFence = false
        for raw in reply.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence { continue }
            if let match = line.range(of: explicitSummaryHeaderPattern, options: [.regularExpression, .caseInsensitive]) {
                let tail = String(line[match.upperBound...]).trimmingCharacters(in: .whitespaces)
                // Avoid matching mid-sentence prose like "Result of the search was inconclusive..."
                let matchedPrefix = String(line[match]).trimmingCharacters(in: .whitespaces)
                let looksLikeHeading = matchedPrefix.contains(":")
                    || line.hasPrefix("#")
                    || line.hasPrefix("**")
                    || line.hasPrefix("__")
                    || tail.isEmpty
                if looksLikeHeading {
                    section = tail.isEmpty ? [] : [tail]
                    continue
                }
            }
            section?.append(line)
        }
        guard let rawLines = section else { return nil }
        let formatted = formatSummaryLines(rawLines, dropTrailingSignOff: true)
        guard !formatted.isEmpty else { return nil }
        return formatted.joined(separator: "\n")
    }

    /// Structured fallback when the agent didn't include an explicit closing `Summary:` header.
    /// Keeps concrete recommendations, headings, and bullet points while dropping leading work
    /// narration, fenced tool logs, and trailing polite sign-offs.
    private nonisolated static func structuredFallbackSummary(from reply: String) -> String {
        var nonFenceLines: [String] = []
        var inFence = false
        for raw in reply.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if inFence { continue }
            nonFenceLines.append(line)
        }
        var formatted = formatSummaryLines(nonFenceLines, dropTrailingSignOff: true)
        // Drop leading narration lines ("I'll check...", "Let me look...") when real findings follow.
        while formatted.count > 1, isLeadingNarration(formatted[0]) {
            formatted.removeFirst()
        }
        guard !formatted.isEmpty else { return "" }
        return formatted.joined(separator: "\n")
    }

    private nonisolated static func formatSummaryLines(_ rawLines: [String], dropTrailingSignOff: Bool) -> [String] {
        var result: [String] = []
        for raw in rawLines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // Skip horizontal rules and markdown table alignment separators.
            guard !line.allSatisfy({ "-=*_|: ".contains($0) }) else { continue }
            // Skip image-only markdown lines.
            if line.hasPrefix("![") { continue }

            let isBullet = line.range(of: #"^(?:[-*+•]|\d+[.)])\s+"#, options: .regularExpression) != nil
            var working = line
            if working.hasPrefix("|") {
                working = working.trimmingCharacters(in: CharacterSet(charactersIn: "| "))
                    .replacingOccurrences(of: #"\s*\|\s*"#, with: " · ", options: .regularExpression)
            }
            let cleaned = cleanInlineMarkdown(working)
            guard !cleaned.isEmpty else { continue }
            if isBullet {
                result.append("• \(cleaned)")
            } else {
                result.append(cleaned)
            }
        }
        if dropTrailingSignOff {
            while result.count > 1, isTrailingSignOff(result.last ?? "") {
                result.removeLast()
            }
        }
        if let first = result.first, !first.hasPrefix("• "), let firstChar = first.first, firstChar.isLowercase {
            result[0] = firstChar.uppercased() + first.dropFirst()
        }
        return result
    }

    private nonisolated static func cleanInlineMarkdown(_ line: String) -> String {
        CantripHomeDelegations.plainText(line).replacingOccurrences(
            of: #"(?<![\w*])[*_](\S(?:.*?\S)?)[*_](?![\w*])"#,
            with: "$1",
            options: .regularExpression
        )
    }

    private nonisolated static func isLeadingNarration(_ line: String) -> Bool {
        let bare = line.hasPrefix("• ") ? String(line.dropFirst(2)) : line
        guard bare.count <= 140 else { return false }
        return leadingNarrationPatterns.contains {
            bare.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private nonisolated static func isTrailingSignOff(_ line: String) -> Bool {
        let bare = line.hasPrefix("• ") ? String(line.dropFirst(2)) : line
        guard bare.count <= 180 else { return false }
        return trailingSignOffPatterns.contains {
            bare.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private nonisolated static func isStackFrameLine(_ line: String) -> Bool {
        line.range(of: #"^(?:at\s+\S+\s*\(|#\d+\s+0x|Traceback\s+\(|File\s+"[^"]+",\s+line\s+\d+)"#,
                   options: .regularExpression) != nil
    }

    private nonisolated static func trimToLimit(_ text: String, limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let lines = trimmed.components(separatedBy: .newlines)
        var kept: [String] = []
        var used = 0
        for line in lines {
            let extra = kept.isEmpty ? line.count : line.count + 1
            if used + extra <= limit {
                kept.append(line)
                used += extra
            } else {
                if kept.isEmpty {
                    return CantripHomeDelegations.shortened(line, limit: limit)
                }
                let remaining = limit - used - 1
                if remaining >= 80 {
                    kept.append(CantripHomeDelegations.shortened(line, limit: remaining))
                }
                break
            }
        }
        return kept.joined(separator: "\n")
    }

    // MARK: - Evaluation Enrichment & Consulted Collaborators

    /// Returns unique collaborator agent names consulted by `delegation`'s Specialist Agent
    /// during the delegation window, in chronological order.
    @MainActor
    static func consultedAgents(
        for delegation: CantripHomeDelegation,
        comms: [AgentCommsEvent]? = nil,
        now: Date = Date()
    ) -> [String]? {
        guard delegation.isAgent == true else { return delegation.consultedAgents }
        let events = comms ?? SpecialistAgentStore.shared.comms
        let end = delegation.finishedAt ?? now
        var seen = Set<String>()
        var names: [String] = []
        for event in events where event.kind == .consult
            && event.fromID == delegation.tabID
            && event.createdAt >= delegation.createdAt
            && event.createdAt <= end.addingTimeInterval(5) {
            let label = event.toLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !label.isEmpty, seen.insert(label).inserted {
                names.append(label)
            }
        }
        if !names.isEmpty { return names }
        return delegation.consultedAgents
    }

    /// Enriches a Specialist Agent delegation after core status evaluation: replaces the short
    /// single-line project-tab snippet with a structured multi-line summary (or sanitized failure
    /// explanation) and records any collaborator agents consulted during the run.
    @MainActor
    static func enrichEvaluation(
        _ delegation: CantripHomeDelegation,
        target: ChatSession?,
        now: Date = Date(),
        comms: [AgentCommsEvent]? = nil
    ) -> CantripHomeDelegation {
        guard delegation.isAgent == true else { return delegation }
        var next = delegation
        next.consultedAgents = consultedAgents(for: next, comms: comms, now: now)
        switch next.status {
        case .completed:
            if let target,
               let reply = lastAgentReply(for: next, in: target.messages) {
                let summary = extractSummary(from: reply)
                if !summary.isEmpty {
                    next.outcome = summary
                    next.result = summary
                }
            } else if let raw = next.outcome ?? next.result, !raw.isEmpty {
                next.outcome = extractSummary(from: raw)
            }
        case .failed:
            if let error = next.error, !error.isEmpty {
                next.error = extractFailure(from: error)
            }
        case .queued, .running, .cancelled:
            break
        }
        return next
    }

    @MainActor
    private static func lastAgentReply(for delegation: CantripHomeDelegation, in messages: [ChatMessage]) -> String? {
        guard let span = CantripHomeDelegations.span(of: delegation, in: messages, waitsForAnswer: false) else {
            return nil
        }
        return messages[(span.segment + 1)..<span.end].last {
            $0.role == .assistant && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }?.text
    }

    // MARK: - Originating Chat Isolation, Idempotent Delivery & Loop Prevention

    /// Verifies that `delegation` is permitted to report back into `host`.
    /// Enforces exact originating-chat matching and prevents coding project tabs from ever
    /// reporting into Familiar or Specialist Agent 1:1 chats.
    @MainActor
    static func canDeliver(_ delegation: CantripHomeDelegation, into host: ChatSession) -> Bool {
        guard host.isAttendedHomeOrFamiliar, !host.isSpecialistAgent else { return false }
        if host.isFamiliar && delegation.isAgent != true { return false }
        if let originID = delegation.originSessionID, originID != host.id { return false }
        return true
    }

    /// Writes an updated `delegation` back into `host.messages` by ID (safe even after `noteResult`
    /// appends or inserts a card into `host.messages`).
    @MainActor
    static func store(_ delegation: CantripHomeDelegation, in host: ChatSession) {
        for messageIndex in host.messages.indices {
            if let index = host.messages[messageIndex].delegations.firstIndex(where: { $0.id == delegation.id }) {
                host.messages[messageIndex].delegations[index] = delegation
                return
            }
        }
    }

    /// Delivers a Specialist Agent delegation's state update or terminal summary back into its
    /// exact originating chat (`homeSession` or `familiarSession`) with strict idempotency.
    /// Returns true if the originating chat transcript or delegation state changed.
    @MainActor
    @discardableResult
    static func deliver(
        delegation: inout CantripHomeDelegation,
        in host: ChatSession,
        agentSession: ChatSession?,
        notify: Bool,
        now: Date = Date(),
        onNotify: ((CantripHomeDelegation, ChatSession, CantripHomeHandoffResult, ChatSession?) -> Void)? = nil
    ) -> Bool {
        guard canDeliver(delegation, into: host) else { return false }
        let isTerminal = !delegation.isActive
        let alreadyPostedCard = host.messages.contains { $0.handoffResult?.delegationID == delegation.id }

        // Strict idempotency: once a terminal report-back was recorded as posted, never post a
        // second card or trigger a second notification (even across restarts or transcript trims).
        if isTerminal, delegation.reportBackPostedAt != nil {
            guard alreadyPostedCard else { return false }
            return CantripHomeDelegations.noteResult(delegation, in: host, now: now)
        }

        let postedOrUpdated = CantripHomeDelegations.noteResult(delegation, in: host, now: now)
        var changed = postedOrUpdated

        if isTerminal {
            let wasUnposted = delegation.reportBackPostedAt == nil
            if wasUnposted {
                delegation.reportBackPostedAt = now
                changed = true
            }
            store(delegation, in: host)
            if notify, wasUnposted,
               delegation.status == .completed || delegation.status == .failed,
               let card = host.messages.last(where: { $0.handoffResult?.delegationID == delegation.id })?.handoffResult {
                onNotify?(delegation, host, card, agentSession)
            }
        }
        return changed
    }

    /// Recovers any finished handoffs in `host` (Cantrip Home or Familiar Main Feed) whose
    /// terminal result card was not yet posted (for example if Cantrip restarted right as the
    /// agent finished). Strictly idempotent and silent (`notify: false`).
    @MainActor
    @discardableResult
    static func postMissedResults(
        in host: ChatSession,
        now: Date = Date(),
        within window: TimeInterval = 6 * 3600
    ) -> Bool {
        let posted = Set(host.messages.compactMap { $0.handoffResult?.delegationID })
        let missed = host.messages.flatMap(\.delegations).filter { delegation in
            canDeliver(delegation, into: host)
                && !delegation.isActive
                && delegation.reportBackPostedAt == nil
                && !posted.contains(delegation.id)
                && (delegation.finishedAt.map { now.timeIntervalSince($0) <= window } ?? false)
        }.sorted { ($0.finishedAt ?? $0.createdAt) < ($1.finishedAt ?? $1.createdAt) }
        guard !missed.isEmpty else { return false }
        var changed = false
        for item in missed {
            var delegation = item
            if deliver(
                delegation: &delegation,
                in: host,
                agentSession: nil,
                notify: false,
                now: now
            ) {
                changed = true
            }
        }
        if changed { host.persistTranscript() }
        return changed
    }

    // MARK: - Single-Notification Ownership & Routing

    /// True when the latest completed/failed turn in `agentSession` belongs to a delegation
    /// issued from Cantrip Home or Familiar Main Feed (rather than a direct 1:1 user chat).
    /// Used by `HostServices` so delegated completions produce ONE originating-chat alert
    /// instead of duplicating the raw agent-session completion alert.
    @MainActor
    static func ownsLatestRun(of agentSession: ChatSession, in manager: SessionManager) -> Bool {
        guard agentSession.isSpecialistAgent, !agentSession.messages.isEmpty else { return false }
        let delegations = manager.homeSession.messages.flatMap(\.delegations)
            + manager.familiarSession.messages.flatMap(\.delegations)
        for delegation in delegations where delegation.isAgent == true && delegation.tabID == agentSession.id {
            if let span = CantripHomeDelegations.span(
                of: delegation, in: agentSession.messages, waitsForAnswer: false
            ), span.end == agentSession.messages.endIndex {
                return true
            }
        }
        return false
    }

    /// Builds the single APNs completion alert for a delegated Specialist Agent report-back,
    /// routed strictly to the originating chat's topic (`familiar` vs `cantripAgent`) with
    /// deterministic deduplication ID `delegation.id`.
    @MainActor
    static func notification(
        for delegation: CantripHomeDelegation,
        result: CantripHomeHandoffResult,
        origin: ChatSession,
        agentSession: ChatSession?
    ) -> (completion: RemoteCompletion, topic: String) {
        let topic = origin.isFamiliar ? RemotePushTopic.familiar : RemotePushTopic.cantripAgent
        let title = result.state == .failed
            ? "\(result.tabTitle) couldn't finish"
            : result.tabTitle
        let rawBody = result.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? result.summary
            : result.detail
        let usesPrivatePreview = origin.isFamiliar
            || agentSession?.specialistAgent?.privacyMode == "localOnly"
        let summary: String
        if usesPrivatePreview {
            summary = (agentSession ?? origin).familiarCompletionPreview(rawBody)
        } else {
            summary = RemoteCompletion.preview(rawBody)
        }
        let completion = RemoteCompletion(
            id: delegation.id,
            sessionID: origin.id,
            title: title,
            summary: summary,
            completedAt: result.finishedAt ?? result.updatedAt,
            topic: topic
        )
        return (completion, topic)
    }
}
