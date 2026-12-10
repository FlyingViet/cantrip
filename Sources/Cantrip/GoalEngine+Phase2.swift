import Foundation

@MainActor
extension GoalEngine {
    // MARK: - Typed Telemetry & Auto-Regression Guard

    /// Captures all configured telemetry collectors on a Goal, compares against baseline/previous
    /// snapshots, persists the new KPI snapshot, and trips/escalates on threshold breach.
    @discardableResult
    func captureTelemetry(
        goalID: UUID,
        milestoneID: String? = nil,
        commitSHA: String? = nil
    ) async throws -> (snapshot: GoalTelemetrySnapshot, goal: GoalRecord) {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        let collectors = goals[gIdx].telemetryCollectors ?? []
        guard !collectors.isEmpty else {
            throw CantripHomeError(400, "This goal has no telemetry collectors configured.")
        }
        let existing = goals[gIdx].telemetrySnapshots ?? []
        let context = telemetryContextProvider()
        let result = try await GoalTelemetryEvaluator.capture(
            collectors: collectors,
            previousSnapshots: existing,
            milestoneID: milestoneID,
            commitSHA: commitSHA,
            context: context
        )
        guard let liveIdx = goals.firstIndex(where: { $0.id == goalID }) else {
            throw CantripHomeError(404, "Goal not found.")
        }

        var snapshots = goals[liveIdx].telemetrySnapshots ?? []
        snapshots.append(result.snapshot)
        if snapshots.count > GoalTelemetryEvaluator.maximumSnapshotsPerGoal {
            snapshots = Array(snapshots.suffix(GoalTelemetryEvaluator.maximumSnapshotsPerGoal))
        }
        goals[liveIdx].telemetrySnapshots = snapshots
        if goals[liveIdx].telemetryBaselineRef == nil, !result.snapshot.hasRegression {
            goals[liveIdx].telemetryBaselineRef = result.snapshot.id.uuidString
        }
        var targetMIdx: Int? = nil
        if let milestoneID, let mIdx = goals[liveIdx].milestones.firstIndex(where: { $0.id == milestoneID }) {
            goals[liveIdx].milestones[mIdx].telemetrySnapshotRef = result.snapshot.id.uuidString
            targetMIdx = mIdx
        }
        goals[liveIdx].updatedAt = now()

        if !result.trippingReasons.isEmpty {
            let prefix = result.triggerDiagnostic
                ? "Telemetry regression (diagnostic/rollback recommended): "
                : "Telemetry regression: "
            let detail = prefix + result.trippingReasons.joined(separator: "; ")
            tripGoalForPhase2(
                goalIndex: liveIdx,
                milestoneIndex: targetMIdx,
                newStatus: .blocked,
                reason: .telemetryRegression,
                detail: detail
            )
        } else {
            persist()
        }
        return (result.snapshot, goals[liveIdx])
    }

    // MARK: - Non-Blocking Decision Queue

    /// Adds a 1-tap async decision item to a milestone. Pauses ONLY that milestone (and its DAG
    /// dependents) while sibling unblocked milestones keep advancing in parallel.
    @discardableResult
    func enqueueDecision(goalID: UUID, proposal: GoalDecisionProposal) throws -> (decision: GoalDecisionItem, goal: GoalRecord) {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        guard !goals[gIdx].status.isTerminal else {
            throw CantripHomeError(409, "Cannot enqueue a decision on a \(goals[gIdx].status.rawValue) goal.")
        }
        guard let mIdx = goals[gIdx].milestones.firstIndex(where: { $0.id == proposal.milestoneID }) else {
            throw CantripHomeError(404, "Milestone '\(proposal.milestoneID)' not found in goal.")
        }
        let item = try GoalDecisionPolicy.validate(
            proposal: proposal,
            goalID: goalID,
            goalTitle: goals[gIdx].title,
            now: now()
        )
        var list = goals[gIdx].decisions ?? []
        list.append(item)
        goals[gIdx].decisions = list

        var pending = goals[gIdx].pendingDecisionIDs ?? []
        if !pending.contains(item.id) { pending.append(item.id) }
        goals[gIdx].pendingDecisionIDs = pending

        goals[gIdx].milestones[mIdx].decisionItemID = item.id
        goals[gIdx].milestones[mIdx].status = .waitingDecision
        goals[gIdx].milestones[mIdx].waitingReason = "Waiting for decision: \(item.title)"
        // Release any leases held by the waiting milestone so sibling parallel tracks aren't starved.
        releaseMilestoneLeasesForPhase2(goalIndex: gIdx, milestoneIndex: mIdx)
        goals[gIdx].updatedAt = now()
        persist()
        onDecisionRequested?(item, goals[gIdx].originSessionID)
        return (item, goals[gIdx])
    }

    /// Resolves a pending decision item with the chosen `optionID`, records the choice in the
    /// milestone's metadata, unblocks ONLY that milestone back to `.ready`, and advances the Goal.
    @discardableResult
    func resolveDecision(
        decisionID: UUID,
        optionID: String,
        selectedBy: String,
        timedOutDefault: Bool = false
    ) async throws -> (decision: GoalDecisionItem, goal: GoalRecord) {
        guard let gIdx = goals.firstIndex(where: { ($0.decisions ?? []).contains(where: { $0.id == decisionID }) }),
              var decisions = goals[gIdx].decisions,
              let dIdx = decisions.firstIndex(where: { $0.id == decisionID }) else {
            throw CantripHomeError(404, "Decision item not found.")
        }
        guard decisions[dIdx].status == .pending else {
            throw CantripHomeError(409, "Decision is already \(decisions[dIdx].status.rawValue).")
        }
        guard decisions[dIdx].options.contains(where: { $0.id == optionID }) else {
            throw CantripHomeError(400, "Option '\(optionID)' is not valid for this decision.")
        }

        let ts = now()
        decisions[dIdx].status = timedOutDefault ? .timedOutDefault : .resolved
        decisions[dIdx].selectedOptionID = optionID
        decisions[dIdx].selectedBy = selectedBy
        decisions[dIdx].resolvedAt = ts
        let resolvedItem = decisions[dIdx]
        goals[gIdx].decisions = decisions

        var pending = goals[gIdx].pendingDecisionIDs ?? []
        pending.removeAll { $0 == decisionID }
        goals[gIdx].pendingDecisionIDs = pending.isEmpty ? nil : pending

        let goalID = goals[gIdx].id
        if let mIdx = goals[gIdx].milestones.firstIndex(where: { $0.id == resolvedItem.milestoneID }) {
            var meta = goals[gIdx].milestones[mIdx].metadata ?? [:]
            meta["decision:\(decisionID.uuidString)"] = optionID
            meta["lastDecisionOption"] = optionID
            goals[gIdx].milestones[mIdx].metadata = meta

            // Never unblock the milestone while another pending decision still guards it
            // (e.g. a low-risk timeout auto-default cannot bypass a sibling high-risk pending choice).
            let remainingForMilestone = decisions.filter {
                $0.milestoneID == resolvedItem.milestoneID && $0.status == .pending
            }
            if let nextPending = remainingForMilestone.first {
                goals[gIdx].milestones[mIdx].decisionItemID = nextPending.id
                goals[gIdx].milestones[mIdx].status = .waitingDecision
                goals[gIdx].milestones[mIdx].waitingReason = "Waiting for decision: \(nextPending.title)"
            } else {
                goals[gIdx].milestones[mIdx].decisionItemID = nil
                if goals[gIdx].milestones[mIdx].status == .waitingDecision {
                    goals[gIdx].milestones[mIdx].status = .ready
                    goals[gIdx].milestones[mIdx].waitingReason = nil
                }
            }
        }
        goals[gIdx].updatedAt = ts
        persist()

        let updatedGoal: GoalRecord
        if goals[gIdx].status == .active {
            updatedGoal = try await advance(goalID: goalID)
        } else {
            updatedGoal = goals[gIdx]
        }
        return (resolvedItem, updatedGoal)
    }

    /// Evaluates opt-in low-risk decision timeouts on active goals. Never auto-resolves
    /// medium/high-risk or sensitive items.
    func processDecisionTimeouts() async {
        let current = now()
        var due: [(UUID, String)] = []
        for goal in goals where goal.status == .active {
            for item in goal.decisions ?? [] {
                if let defaultOption = GoalDecisionPolicy.mayApplyTimeoutDefault(item, at: current) {
                    due.append((item.id, defaultOption))
                }
            }
        }
        for (decisionID, optionID) in due {
            _ = try? await resolveDecision(
                decisionID: decisionID,
                optionID: optionID,
                selectedBy: "timeout-default",
                timedOutDefault: true
            )
        }
    }

    func allPendingDecisions() -> [GoalDecisionItem] {
        goals
            .filter { !$0.status.isTerminal }
            .flatMap { $0.decisions ?? [] }
            .filter(\.status.isPending)
            .sorted { $0.createdAt < $1.createdAt }
    }

    func allDecisions() -> [GoalDecisionItem] {
        goals
            .flatMap { $0.decisions ?? [] }
            .sorted { lhs, rhs in
                if lhs.status.isPending != rhs.status.isPending { return lhs.status.isPending }
                return lhs.createdAt > rhs.createdAt
            }
    }

    func decisionsSnapshotPayload() -> [String: Any] {
        let items = allDecisions().map(\.json)
        let data = (try? JSONSerialization.data(withJSONObject: items, options: [.sortedKeys])) ?? Data()
        let rev = String(format: "%08x", data.reduce(into: UInt32(2_166_136_261)) {
            $0 = ($0 ^ UInt32($1)) &* 16_777_619
        })
        return ["decisions": items, "pendingCount": allPendingDecisions().count, "revision": rev]
    }

    func watchPendingDecisionsPayload() -> [String: Any] {
        let pending = allPendingDecisions().prefix(8).map(\.watchJSON)
        return ["decisions": Array(pending), "pendingCount": allPendingDecisions().count]
    }
}
