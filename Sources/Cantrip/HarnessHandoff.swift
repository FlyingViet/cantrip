import Foundation

extension CantripHomeDelegations {
    static func measuredRuns(_ task: CantripHomeDelegation, messages: [ChatMessage],
                             others: [CantripHomeDelegation]) -> Set<UUID>? {
        guard let range = span(of: task, in: messages) else { return nil }
        var indices = IndexSet(integersIn: range.start..<range.end)
        if let through = task.doneWhenCheckedThrough, let last = messages.firstIndex(where: { $0.id == through }),
           last >= range.end {
            indices.insert(integersIn: range.end...last)
            for other in others where other.id != task.id && other.tabID == task.tabID {
                if let excluded = span(of: other, in: messages), excluded.start >= range.end {
                    indices.remove(integersIn: excluded.start..<excluded.end)
                }
            }
        }
        let replies = scopedReplies(in: messages, indices: indices)
        guard !replies.isEmpty, replies.allSatisfy({ $0.runID != nil }) else { return nil }
        return Set(replies.compactMap(\.runID))
    }

    private static let reporting = DispatchQueue(label: "cantrip.handoff.telemetry", qos: .utility)

    func recordFinalHandoff(_ task: CantripHomeDelegation, now: Date) {
        guard !task.isActive, let manager = attachedManager else { return }
        let target = manager.agentSessions[task.tabID] ?? manager.sessions.first { $0.id == task.tabID }
        guard target?.isPrivate != true, target?.isLocalPrivate != true else { return }
        let runs = target.flatMap { Self.measuredRuns(task, messages: $0.messages, others: allHandoffs) }
        let required = HarnessProof.required(for: task.prompt)
        // A check that couldn't run is the checker's failure: no verdict, and nothing about the work.
        let checkFailed = CantripHomeDoneWhen.checkFailed(task.doneWhenState, history: task.doneWhenHistory)
        let checked = task.doneWhenState != nil && task.doneWhenState != .checking && !checkFailed
        let first = task.doneWhenHistory?.first
        let firstPass = (task.doneWhenSendBacks ?? 0) == 0
            && (first.map { !$0.recheck && $0.state == "met" } ?? (task.doneWhenState == .met && task.doneWhenCheckedThrough == nil))
        let attempts = (task.doneWhenSendBacks ?? 0) + (checked || checkFailed ? 1 : 0) + (task.doneWhenRechecks ?? 0)
        let tabID = task.tabID, id = task.id, start = task.createdAt
        let met = task.doneWhenState == .met && task.status == .completed
        let deferred = task.doneWhenWaiting != nil
        let standing = CantripHomeProvedLater.standing(task.doneWhenState, waiting: task.doneWhenWaiting, later: task.provedLater,
                                                       checkFailed: checkFailed)
        let waitingFor = CantripHomeProvedLater.waitingKind(task.doneWhenState, waiting: task.doneWhenWaiting,
                                                           later: task.provedLater)
        // A later proof still open keeps the handoff from counting as verified.
        let open = task.provedLater?.contains { $0.state != .met } == true
        let routeKind = ScopedContext.enabled && AppSettings.shared.memoryEnabled && firstPass
            && task.originSessionID == ChatSession.cantripHomeID && target != nil && runs?.count == 1
            ? ContextDirectory.kind(task.prompt) : nil
        let vault = AppSettings.shared.memoryPath
        let owner = task.parentTabID ?? task.tabID
        Self.reporting.async {
            let store = HarnessTelemetryStore.shared
            let keys = Set((runs ?? []).map { store.anonymizedID($0.uuidString, prefix: "run") })
            let rows = keys.isEmpty ? [] : HarnessTelemetryStore.latest(
                store.loadRecords(since: start.addingTimeInterval(-1)), kind: .turn, key: \.runKey
            ).filter { $0.runKey.map(keys.contains) == true }
            let outcome = Self.handoffAcceptance(required: required, turns: rows, met: met, deferred: deferred || open,
                                                 checkFailed: checkFailed)
            if let routeKind, let outcome, outcome == .verified, let run = runs?.first, ScopedContext.enabled {
                do {
                    try ContextKnowledge(vault: vault, now: now).recordRoute(routeKind, witness:
                        .init(run: run, tab: owner, date: now, proof: Array(required)), acceptance: outcome)
                } catch { Log.write("scoped context: could not record route outcome") }
            }
            store.recordHandoff(tabID: tabID, handoffID: id, turnsToDone: runs?.count,
                                wallClockMS: Int(now.timeIntervalSince(start) * 1000), doneWhenChecked: checked,
                                doneWhenFirstPass: checked ? firstPass : nil, doneWhenAttempts: attempts,
                                acceptance: outcome, deferred: deferred, standing: standing, waitingFor: waitingFor,
                                timestamp: now)
        }
    }

    nonisolated static func handoffAcceptance(required: Set<HarnessProof>, turns: [HarnessTelemetryRecord],
                                              met: Bool, deferred: Bool, checkFailed: Bool = false) -> HarnessAcceptance? {
        let evidence = Set(turns.filter { $0.succeeded == true }.flatMap { $0.profile?.observed ?? [] })
        // Nil, not `unverified`: nobody judged the work. The standing says the check failed.
        if checkFailed { return evidence.isEmpty ? nil : .partiallyVerified }
        guard met, !deferred else { return evidence.isEmpty ? .unverified : .partiallyVerified }
        if !required.isEmpty && required.isSubset(of: evidence) { return .verified }
        // A positive language-model verdict is not independent proof.
        return .partiallyVerified
    }
}
