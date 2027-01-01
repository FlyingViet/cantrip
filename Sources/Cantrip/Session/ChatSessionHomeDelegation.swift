import Foundation

extension ChatSession {
    /// Hands this reply's `cantrip-delegate` blocks to their project tabs. Cantrip writes each
    /// tab's prompt from Home's brief, adding where it came from and the user's own words.
    func saveCantripHomeDelegations(
        _ blocks: [CantripHomeBlock], messageIndex index: Int, lintBlocking: Bool
    ) -> (notices: [String], failures: [CantripHomeBlockFailure]) {
        let trigger = messages[..<index].lastIndex(where: { $0.role == .user })
            .map { turnUserText(endingAt: $0) } ?? ""
        // Hidden background runs may hand off; the background log itself never runs work, and
        // the trigger checks cover automated runs older builds left in Home.
        let automated = isCantripHomeBackgroundLog
            || (isCantripHome && (trigger.hasPrefix(Self.cantripHomeScheduledTaskPrefix)
                || trigger.lowercased().contains("[incident:")))
        var notices: [String] = []
        var failures: [CantripHomeBlockFailure] = []
        var immediateTerminalIndices: [Int] = []
        var handed = 0
        var lastByTab: [UUID: CantripHomeDelegation] = [:]
        var lastOverall: CantripHomeDelegation?

        // Expand any single-block batch arrays into an ordered flat list while preserving original payloads for errors.
        var expanded: [(proposal: CantripHomeDelegationProposal, payload: String)] = []
        for block in blocks {
            do {
                guard !automated else {
                    throw CantripHomeError(
                        403, isCantripHomeBackgroundLog
                            ? "The background log can't hand work to tabs."
                            : "Scheduled and automated runs can't hand work to tabs."
                    )
                }
                guard !isSpecialistAgent && !isFamiliarBot else {
                    throw CantripHomeError(
                        403, "Specialist Agents can't emit `cantrip-delegate` blocks; use read-only collaborator consults (`tab ask`) instead."
                    )
                }
                guard block.payload.utf8.count <= CantripHomeProtocol.payloadLimit * 4 else {
                    throw CantripHomeError(413, "Handoff block payload is too large.")
                }
                let batch = try CantripHandoffBatchDecoder.decodeProposals(from: block.payload)
                for p in batch {
                    expanded.append((p, block.payload))
                }
            } catch {
                let message = CantripHomeProtocol.describe(error)
                let notice = "Could not hand this off: \(message)"
                if CantripHomeProtocol.isCorrectable(error) {
                    failures.append(.init(kind: .delegate, payload: block.payload, message: message, notice: notice))
                } else {
                    notices.append(notice)
                }
            }
        }

        let batchTotal = expanded.count
        for (batchOffset, entry) in expanded.enumerated() {
            let proposal = entry.proposal
            do {
                guard handed < CantripHandoffChaining.maxBatchItemsPerReply else {
                    throw CantripHomeError(413, "Too many handoffs in one reply (max \(CantripHandoffChaining.maxBatchItemsPerReply)).")
                }
                // Only Cantrip Home opens coding project tabs; Familiar and agents never open project tabs.
                let newTab = try proposal.newTab.map { request -> CantripHomeDelegations.NewTabPlan in
                    guard !isCantripHomeRun, !isFamiliar, !isSpecialistAgent else {
                        throw CantripHomeError(403, isFamiliar || isSpecialistAgent
                            ? "Familiar and Specialist Agents cannot open coding project tabs."
                            : "Background runs can't open tabs; hand the work to an open tab.")
                    }
                    return try CantripHomeDelegations.shared.planNewTab(request)
                }
                if let newTab, !proposal.hasWork {
                    try CantripHomeDelegations.shared.openTab(newTab)
                    notices.append("Opened a new tab, **\(newTab.title)**" + (newTab.sectionName.map { ", in \($0)" } ?? "") + ".")
                    handed += 1
                    continue
                }
                let prevForTab = proposal.tabID.flatMap { lastByTab[$0] }
                let resolvedDep = CantripHandoffChaining.resolveDependsOn(
                    proposal.dependsOn,
                    previousInTab: prevForTab,
                    previousOverall: lastOverall
                )
                let brief = CantripHomeHandoffBrief(
                    goal: proposal.goal,
                    prompt: proposal.prompt,
                    context: proposal.context ?? [],
                    constraints: proposal.constraints ?? [],
                    doneWhen: proposal.doneWhen,
                    provedLater: proposal.provedLater ?? [],
                    dependsOn: resolvedDep.text,
                    childTab: proposal.childTab == true
                )
                if lintBlocking,
                   let problem = CantripHomeProtocol.promptProblems(brief.core, minimumLength: 40).first {
                    throw CantripHomeError(
                        422, "The handoff \(problem). Give the tab a standalone brief with `goal`, "
                            + "`context`, `constraints` and `doneWhen`."
                    )
                }
                let isAgentTarget = proposal.tabID.map { targetID in
                    CantripHomeDelegations.shared.agentSession(id: targetID) != nil
                        || SpecialistAgentStore.shared.agent(id: targetID) != nil
                        || (isFamiliar && targetID == Self.cantripHomeID)
                } ?? false
                let origin: CantripHomeHandoffBrief.Origin = isCantripHomeRun
                    ? .backgroundRun(label: cantripHomeRunLabel,
                                     incident: trigger.lowercased().contains("[incident:"))
                    : isFamiliar
                    ? .familiar(request: trigger)
                    : .home(request: trigger)
                let prompt = try brief.composed(origin: origin, isSpecialistAgent: isAgentTarget)
                let marker = prompt.range(
                    of: #"\[incident:[0-9a-fA-F-]{36}\]"#, options: .regularExpression
                ).map { String(prompt[$0]) } ?? brief.marker
                if let tabID = proposal.tabID, let existing = CantripHomeDelegations.shared.activeHandoff(
                    to: tabID, containing: marker
                ) {
                    if proposal.childTab == true, existing.status == .queued, !existing.isInChildTab {
                        // Asked again with childTab: the queued one moves instead.
                        notices.append(childTabNotice(existing))
                    } else {
                        notices.append(
                            "Already \(existing.status.rawValue) in **\(existing.tabTitle)**; not handed off again."
                        )
                    }
                    continue
                }
                let label = [proposal.summary, proposal.goal, proposal.prompt]
                    .compactMap { $0?.split(whereSeparator: \.isNewline).first.map(String.init) }
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                guard prompt.count <= CantripHomeDelegations.promptLimit else {
                    throw CantripHomeError(400, "A handoff needs plain instructions under 6,000 characters.")
                }
                // Every check has passed, so a new tab never opens without its work.
                let tabID: UUID
                if let newTab {
                    tabID = try CantripHomeDelegations.shared.openTab(newTab).id
                } else if let open = proposal.tabID {
                    tabID = open
                } else {
                    throw CantripHomeError(422, "Name the tab: `tabID` from the list, or `newTab`.")
                }
                var delegation = try CantripHomeDelegations.shared.dispatch(
                    .init(tabID: tabID, summary: label, prompt: prompt, provedLater: proposal.provedLater),
                    fromFamiliar: isFamiliar || (isSpecialistAgent && specialistAgent?.canAccessCodingProjects != true)
                )
                if batchTotal > 1 {
                    delegation.batchIndex = batchOffset + 1
                    delegation.batchTotal = batchTotal
                }
                delegation.dependsOnHandoffID = resolvedDep.previousID
                delegation.onComplete = proposal.onComplete
                lastByTab[tabID] = delegation
                lastOverall = delegation
                if proposal.childTab == true, delegation.isAgent != true, delegation.status != .queued {
                    delegation.childTabRequest = "Not needed: “\(delegation.tabTitle)” was free, so it started there."
                }
                if isCantripHomeRun {
                    // Background run handoffs show on its Background list entry, not in a chat.
                    CantripHomeStore.shared.recordRunHandoff(sessionID: id, delegation)
                    notices.append("Handed to **\(delegation.tabTitle)**: \(delegation.summary)")
                } else {
                    let delegationIndex = messages[index].delegations.count
                    messages[index].delegations.append(delegation)
                    if delegation.isAgent == true, !delegation.isActive {
                        immediateTerminalIndices.append(delegationIndex)
                    }
                }
                if proposal.childTab == true, delegation.isAgent != true {
                    // Home's confirmation says where it went: a child tab, the free tab itself, or why it waits.
                    notices.append(delegation.status == .queued
                                   ? childTabNotice(delegation)
                                   : "**\(delegation.tabTitle)** was free, so **\(delegation.summary)** started there, not in a child tab.")
                }
                handed += 1
            } catch {
                let message = CantripHomeProtocol.describe(error)
                let notice = "Could not hand this off: \(message)"
                if CantripHomeProtocol.isCorrectable(error) {
                    failures.append(.init(kind: .delegate, payload: entry.payload, message: message, notice: notice))
                } else {
                    notices.append(notice)
                }
            }
        }
        if !immediateTerminalIndices.isEmpty {
            CantripHomeDelegations.shared.deliverImmediateTerminal(
                messageIndex: index, delegationIndices: immediateTerminalIndices, in: self
            )
        }
        return (notices, failures)
    }

    /// Starts queued `handoff` in a child tab of its tab, and says how that went.
    private func childTabNotice(_ handoff: CantripHomeDelegation) -> String {
        switch CantripHomeDelegations.shared.startInChildTab(handoff.id) {
        case .starting(let child):
            let stacked = child.stackedOnTitle.map { " (stacked on **\($0)**)" } ?? ""
            return "Started **\(handoff.summary)** in a new child tab of **\(handoff.tabTitle)**\(stacked): “\(child.title)” (\(child.id.uuidString))."
        case .refused(let reason):
            return "Kept **\(handoff.summary)** queued in **\(handoff.tabTitle)**, not in a child tab: \(reason)"
        case .notQueued(let reason):
            return "Didn't start **\(handoff.summary)** in a child tab: \(reason)"
        }
    }
}

extension ChatSession {
    /// APNs bundle topics that receive completion and input alerts for this session.
    /// Specialist Agents (and scheduled tasks they own) follow their per-agent `notificationTarget`
    /// (`familiar` default, `cantrip`, or `both`) to avoid double pushes.
    var pushTopics: [String] {
        if let agent = specialistAgent {
            return agent.notificationTarget.pushTopics
        }
        if isFamiliar {
            return [RemotePushTopic.familiar]
        }
        return [RemotePushTopic.cantripAgent]
    }
}
