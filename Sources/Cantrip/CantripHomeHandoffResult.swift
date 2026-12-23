import Foundation

/// A handoff's result, posted once into Home's chat when its tab finishes, fails, stops or
/// needs the user. Its text comes from the tab, so clients show it as data in a card and Home
/// never reads it back as its own words or acts on it.
struct CantripHomeHandoffResult: Codable, Equatable {
    enum State: String, Codable {
        /// The user answered the tab's question and it is working again.
        case working
        case needsInput, completed, failed, cancelled
    }

    let delegationID: UUID
    /// The handoff's tab; a child tab's once its request moved there.
    var tabID: UUID
    var tabTitle: String
    /// The tab Home handed it to, when it ran in a child tab of it (optional: older cards lack it).
    var parentTabTitle: String?
    /// The child tab's merge status, once known (e.g. "Merged into main · 3 files +40 −2").
    var childStatus: String?
    /// Home's label for the handoff.
    var summary: String
    var state: State
    /// The tab's outcome, question or error in plain text.
    var detail: String
    /// Complete formatted Markdown output for Specialist Agent completions/consults (protocol blocks stripped).
    var fullOutput: String? = nil
    let startedAt: Date
    var finishedAt: Date?
    var updatedAt: Date
    /// The Done when check, once the tab finished (optional: older cards lack it).
    var doneWhenState: CantripHomeDoneWhen.State?
    var doneWhenNote: String?
    var doneWhenWaiting: CantripHomeDoneWhen.Waiting?
    /// Proofs that could only exist after the turn, with how each one's own check stands
    /// (optional: older cards lack it).
    var provedLater: [CantripHomeProvedLater.Item]?
    /// Earlier failed runs and the tab's resumes after them (when and what only; optional: older
    /// cards lack it). The card's state is the latest run's.
    var history: [CantripHomeHandoffRunEvent]?
    /// nil: a Home handoff. "ask": the reply to a `cantrip tab ask` question, in the asker's chat
    /// (`summary` holds the question, `detail` the reply).
    var kind: String?
    /// True when the handoff or ask targeted a Specialist Agent.
    var isAgent: Bool? = nil
    var agentIcon: String? = nil
    var agentAccent: String? = nil
    var consultedAgents: [String]? = nil

    static let askKind = "ask"
    var isAsk: Bool { kind == Self.askKind }

    /// The card state for a handoff, or nil while it is queued or simply working.
    static func state(of delegation: CantripHomeDelegation) -> State? {
        switch delegation.status {
        case .queued: return nil
        case .running: return delegation.needsInput == true ? .needsInput : nil
        case .completed: return .completed
        case .failed: return .failed
        case .cancelled: return .cancelled
        }
    }

    init?(_ delegation: CantripHomeDelegation, now: Date) {
        guard let state = Self.state(of: delegation) else { return nil }
        delegationID = delegation.id
        tabID = delegation.tabID
        tabTitle = delegation.tabTitle
        parentTabTitle = delegation.isInChildTab ? delegation.parentTabTitle ?? "" : nil
        summary = delegation.summary
        self.state = state
        detail = ""
        startedAt = delegation.createdAt
        updatedAt = now
        isAgent = delegation.isAgent
        agentIcon = delegation.agentIcon
        agentAccent = delegation.agentAccent
        consultedAgents = delegation.consultedAgents
        apply(delegation, state: state)
    }

    /// The same card brought up to date with its handoff; a card never disappears, so a handoff
    /// that is working again after the user's answer shows `working`.
    func updated(from delegation: CantripHomeDelegation, now: Date) -> CantripHomeHandoffResult {
        var next = self
        next.tabID = delegation.tabID
        next.tabTitle = delegation.tabTitle
        next.parentTabTitle = delegation.isInChildTab ? delegation.parentTabTitle ?? "" : nil
        next.isAgent = delegation.isAgent
        next.agentIcon = delegation.agentIcon
        next.agentAccent = delegation.agentAccent
        next.consultedAgents = delegation.consultedAgents
        next.apply(delegation, state: Self.state(of: delegation) ?? .working)
        if next != self { next.updatedAt = now }
        return next
    }

    private mutating func apply(_ delegation: CantripHomeDelegation, state: State) {
        self.state = state
        finishedAt = delegation.finishedAt
        history = delegation.runHistory?.map(\.withoutTabText)
        // Only a finished child's merge matters here; while it works the card says so itself.
        childStatus = state == .completed || state == .failed ? Self.mergeLine(delegation) : nil
        switch state {
        case .working:
            detail = ""
            fullOutput = nil
        case .needsInput:
            detail = delegation.question ?? ""
            fullOutput = nil
        case .completed:
            let outcome = delegation.outcome
                ?? delegation.result.map {
                    delegation.isAgent == true
                        ? SpecialistAgentReportBack.extractSummary(from: $0)
                        : CantripHomeDelegations.briefOutcome($0)
                } ?? ""
            doneWhenState = delegation.doneWhenState
            doneWhenNote = delegation.doneWhenNote
            doneWhenWaiting = delegation.doneWhenWaiting
            provedLater = delegation.provedLater
            // A missed finish line leads the card; a confirmed one follows the outcome.
            let check = CantripHomeDoneWhen.cardLine(state: delegation.doneWhenState, note: delegation.doneWhenNote,
                                                     waiting: delegation.doneWhenWaiting,
                                                     rechecked: (delegation.doneWhenRechecks ?? 0) > 0,
                                                     checkFailed: CantripHomeDoneWhen.checkFailed(
                                                         delegation.doneWhenState, history: delegation.doneWhenHistory))
            // Later proofs wait without being a miss ("Done now ✓ · waiting on an install"): their
            // lines stand in for a met check's, and follow a missed one's outcome.
            let later = CantripHomeProvedLater.cardLines(delegation.doneWhenState, waiting: delegation.doneWhenWaiting,
                                                         later: delegation.provedLater)
            let passed = delegation.doneWhenState == .met || (delegation.doneWhenState == nil && later != nil)
            let lines: [String?] = (passed ? [outcome, later ?? check] : [check, outcome, later]) + [childStatus]
            detail = lines.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            fullOutput = delegation.fullOutput
        case .failed:
            detail = [delegation.error, childStatus].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
            fullOutput = delegation.fullOutput
        // "Stopped in the tab." only repeats the card's status.
        case .cancelled:
            detail = delegation.error == "Stopped in the tab." ? "" : delegation.error ?? ""
            fullOutput = nil
        }
    }

    /// The child tab's status as the card's last line, once its branch has an outcome worth telling.
    static func mergeLine(_ delegation: CantripHomeDelegation) -> String? {
        let branchStates: Set<ChildTab.State> = [.finished, .merging, .merged, .conflict, .unmerged, .noChanges]
        guard delegation.isInChildTab, let state = delegation.childState, let line = delegation.childStatus,
              branchStates.contains(state) else { return nil }
        let parent = delegation.parentTabTitle.map { "Child tab of \($0)" } ?? "Child tab"
        return "\(parent) · \(line)"
    }

    var headline: String {
        let tab = tabTitle.isEmpty ? "the tab" : parentTabTitle == nil ? tabTitle : "child tab \(tabTitle)"
        if isAsk {
            switch state {
            case .working: return "Asked \(tab)"
            case .needsInput: return "\(tab) needs your answer first"
            case .completed: return "Answer from \(tab)"
            case .failed: return "\(tab) couldn't answer"
            case .cancelled: return "Question stopped in \(tab)"
            }
        }
        if isAgent == true {
            return SpecialistAgentReportBack.headline(tabTitle: tabTitle, state: state)
        }
        switch state {
        case .working: return "Working in \(tab)"
        case .needsInput: return "\(tab) needs your answer"
        case .completed: return "Done in \(tab)"
        case .failed: return "Failed in \(tab)"
        case .cancelled: return "Stopped in \(tab)"
        }
    }

    /// Plain chat text for clients that show this message as an ordinary reply.
    var fallbackText: String {
        let label = summary.isEmpty ? "" : " · " + summary
        return (["**\(headline)**\(label)", detail] + [historyLine].compactMap { $0 })
            .filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    /// "Failed 1:05 PM · resumed 1:20 PM": what happened before the run the card shows now.
    var historyLine: String? { CantripHomeHandoffRunEvent.line(history, now: updatedAt) }

    var snapshot: [String: Any] {
        var item: [String: Any] = [
            "delegationID": delegationID.uuidString, "tabID": tabID.uuidString,
            "tabTitle": tabTitle, "summary": summary, "state": state.rawValue, "detail": detail,
            "startedAt": startedAt.timeIntervalSince1970,
            "updatedAt": updatedAt.timeIntervalSince1970,
        ]
        item["finishedAt"] = finishedAt?.timeIntervalSince1970
        if let state = CantripHomeProvedLater.label(doneWhenState, waiting: doneWhenWaiting, later: provedLater) {
            var check: [String: Any] = ["state": state]
            check["note"] = doneWhenNote
            check["doneNow"] = CantripHomeDoneWhen.label(doneWhenState, waiting: doneWhenWaiting)
            check["summary"] = CantripHomeProvedLater.summary(doneWhenState, waiting: doneWhenWaiting, later: provedLater)
            check["later"] = provedLater?.map(\.snapshot)
            item["doneWhen"] = check
        }
        item["kind"] = kind
        item["history"] = history?.map(\.snapshot)
        item["parentTabTitle"] = parentTabTitle
        item["childStatus"] = childStatus
        if isAgent == true {
            item["isAgent"] = true
            item["agentIcon"] = agentIcon
            item["agentAccent"] = agentAccent
            item["consultedAgents"] = consultedAgents
        }
        if let fullOutput, !fullOutput.isEmpty {
            item["fullOutput"] = fullOutput
        }
        return item
    }
}
