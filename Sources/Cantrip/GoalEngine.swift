import Foundation

enum GoalStatus: String, Codable, Equatable, Sendable {
    case active
    case paused
    case blocked
    case completed
    case failed
    case cancelled

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: return true
        case .active, .paused, .blocked: return false
        }
    }
}

enum MilestoneStatus: String, Codable, Equatable, Sendable {
    case pending
    case ready
    case running
    case waitingDecision
    case passed
    case blocked
    case failed
    case cancelled
}

enum CircuitBreakerTripReason: String, Codable, Equatable, Sendable {
    case iterationBudgetExceeded
    case wallTimeBudgetExceeded
    case consecutiveSameErrorLimit
    case telemetryRegression
    case dependencyFailed
    case manualPause
}

struct GoalBudget: Codable, Equatable, Sendable {
    var maxIterations: Int = 12
    var maxWallMinutes: Int = 120
    var maxConsecutiveSameError: Int = 3

    static let `default` = GoalBudget()

    func validated() -> GoalBudget {
        GoalBudget(
            maxIterations: min(max(maxIterations, 1), 200),
            maxWallMinutes: min(max(maxWallMinutes, 1), 10_080),
            maxConsecutiveSameError: min(max(maxConsecutiveSameError, 1), 20)
        )
    }

    var json: [String: Any] {
        [
            "maxIterations": maxIterations,
            "maxWallMinutes": maxWallMinutes,
            "maxConsecutiveSameError": maxConsecutiveSameError,
        ]
    }
}

struct GoalAttemptRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let milestoneID: String
    let iteration: Int
    let startedAt: Date
    let finishedAt: Date
    let passed: Bool
    let summary: String
    var errorFingerprint: String?
    var predicateResults: [GoalPredicateResult]

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "milestoneID": milestoneID,
            "iteration": iteration,
            "startedAt": startedAt.timeIntervalSince1970,
            "finishedAt": finishedAt.timeIntervalSince1970,
            "passed": passed,
            "summary": summary,
            "predicateResults": predicateResults.map(\.json),
        ]
        if let errorFingerprint { obj["errorFingerprint"] = errorFingerprint }
        return obj
    }
}

/// One node in a Goal's milestone DAG. Includes optional Phase-2 extension fields
/// (`preMergeGateID`, `telemetrySnapshotRef`, `decisionItemID`, `metadata`) so Phase 2 attaches
/// cleanly without schema breaks.
struct GoalMilestone: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var title: String
    var summary: String
    var dependsOn: [String]
    var status: MilestoneStatus
    var predicates: [GoalPredicate]
    var requiredLeases: [String]
    var activeLeaseIDs: [UUID]
    var waitingReason: String?

    // Optional execution linkage (delegated tab/agent or schedule waiter).
    var targetTabID: UUID?
    var targetAgentID: UUID?
    var workdir: String?
    var handoffPrompt: String?
    var linkedDelegationID: UUID?
    var linkedWaiterID: UUID?

    // Stuck-loop & budget tracking
    var budget: GoalBudget?
    var iterations: Int
    var startedAt: Date?
    var finishedAt: Date?
    var consecutiveSameErrorCount: Int
    var lastErrorFingerprint: String?
    var lastErrorSummary: String?
    var lastPredicateResults: [GoalPredicateResult]

    // Phase-2 forward-compatibility slots (nil until Phase 2 attaches)
    var preMergeGateID: String?
    var telemetrySnapshotRef: String?
    var decisionItemID: UUID?
    var metadata: [String: String]?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "title": title,
            "summary": summary,
            "dependsOn": dependsOn,
            "status": status.rawValue,
            "predicates": predicates.map(\.json),
            "requiredLeases": requiredLeases,
            "activeLeaseIDs": activeLeaseIDs.map(\.uuidString),
            "iterations": iterations,
            "consecutiveSameErrorCount": consecutiveSameErrorCount,
            "lastPredicateResults": lastPredicateResults.map(\.json),
        ]
        if let waitingReason { obj["waitingReason"] = waitingReason }
        if let targetTabID { obj["targetTabID"] = targetTabID.uuidString }
        if let targetAgentID { obj["targetAgentID"] = targetAgentID.uuidString }
        if let workdir { obj["workdir"] = workdir }
        if let handoffPrompt { obj["handoffPrompt"] = handoffPrompt }
        if let linkedDelegationID { obj["linkedDelegationID"] = linkedDelegationID.uuidString }
        if let linkedWaiterID { obj["linkedWaiterID"] = linkedWaiterID.uuidString }
        if let budget { obj["budget"] = budget.json }
        if let startedAt { obj["startedAt"] = startedAt.timeIntervalSince1970 }
        if let finishedAt { obj["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if let lastErrorFingerprint { obj["lastErrorFingerprint"] = lastErrorFingerprint }
        if let lastErrorSummary { obj["lastErrorSummary"] = lastErrorSummary }
        if let preMergeGateID { obj["preMergeGateID"] = preMergeGateID }
        if let telemetrySnapshotRef { obj["telemetrySnapshotRef"] = telemetrySnapshotRef }
        if let decisionItemID { obj["decisionItemID"] = decisionItemID.uuidString }
        if let metadata { obj["metadata"] = metadata }
        return obj
    }
}

/// First-class durable Goal with milestone DAG, budgets, circuit-breaker trip diagnostics, and
/// Phase-2 extension slots.
struct GoalRecord: Codable, Equatable, Identifiable, Sendable {
    static let currentSchemaVersion = 1

    let id: UUID
    var schemaVersion: Int
    var title: String
    var summary: String
    var status: GoalStatus
    var milestones: [GoalMilestone]
    var budget: GoalBudget
    var iterations: Int
    var consecutiveSameErrorCount: Int
    var lastErrorFingerprint: String?
    var tripReason: CircuitBreakerTripReason?
    var tripDetail: String?
    let createdAt: Date
    var updatedAt: Date
    var startedAt: Date?
    var finishedAt: Date?
    var originSessionID: UUID?
    var attempts: [GoalAttemptRecord]

    // Phase-2 forward-compatibility & live Phase-2 attachments
    var preMergePolicyRef: String?
    var telemetryBaselineRef: String?
    var pendingDecisionIDs: [UUID]?
    var telemetryCollectors: [GoalTelemetryCollector]?
    var telemetrySnapshots: [GoalTelemetrySnapshot]?
    var decisions: [GoalDecisionItem]?
    var metadata: [String: String]?

    var passedCount: Int { milestones.filter { $0.status == .passed }.count }

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "schemaVersion": schemaVersion,
            "title": title,
            "summary": summary,
            "status": status.rawValue,
            "milestones": milestones.map(\.json),
            "budget": budget.json,
            "iterations": iterations,
            "consecutiveSameErrorCount": consecutiveSameErrorCount,
            "passedCount": passedCount,
            "totalMilestones": milestones.count,
            "createdAt": createdAt.timeIntervalSince1970,
            "updatedAt": updatedAt.timeIntervalSince1970,
            "attempts": attempts.suffix(12).map(\.json),
        ]
        if let lastErrorFingerprint { obj["lastErrorFingerprint"] = lastErrorFingerprint }
        if let tripReason { obj["tripReason"] = tripReason.rawValue }
        if let tripDetail { obj["tripDetail"] = tripDetail }
        if let startedAt { obj["startedAt"] = startedAt.timeIntervalSince1970 }
        if let finishedAt { obj["finishedAt"] = finishedAt.timeIntervalSince1970 }
        if let originSessionID { obj["originSessionID"] = originSessionID.uuidString }
        if let preMergePolicyRef { obj["preMergePolicyRef"] = preMergePolicyRef }
        if let telemetryBaselineRef { obj["telemetryBaselineRef"] = telemetryBaselineRef }
        if let pendingDecisionIDs { obj["pendingDecisionIDs"] = pendingDecisionIDs.map(\.uuidString) }
        if let telemetryCollectors, !telemetryCollectors.isEmpty {
            obj["telemetryCollectors"] = telemetryCollectors.map(\.json)
        }
        if let telemetrySnapshots, !telemetrySnapshots.isEmpty {
            obj["telemetrySnapshots"] = telemetrySnapshots.suffix(10).map(\.json)
        }
        if let decisions, !decisions.isEmpty {
            obj["decisions"] = decisions.map(\.json)
        }
        if let metadata { obj["metadata"] = metadata }
        return obj
    }
}

/// Wire proposal accepted by `cantrip-goal` Home protocol blocks and `POST /api/v1/home/goals`.
struct GoalProposal: Decodable {
    struct MilestoneInput: Decodable {
        let id: String
        let title: String
        var summary: String?
        var dependsOn: [String]?
        var predicates: [GoalPredicate]?
        var requiredLeases: [String]?
        var targetTabID: UUID?
        var targetAgentID: UUID?
        var workdir: String?
        var handoffPrompt: String?
        var linkedDelegationID: UUID?
        var linkedWaiterID: UUID?
        var budget: GoalBudget?
        var preMergeGateID: String?
        var telemetrySnapshotRef: String?
        var decisionItemID: UUID?
        var metadata: [String: String]?
    }

    var id: UUID?
    /// Optional action when referencing an existing goal by `id`: `"pause"`, `"resume"`, `"cancel"`.
    var action: String?
    var title: String?
    var summary: String?
    var milestones: [MilestoneInput]?
    var budget: GoalBudget?
    var preMergePolicyRef: String?
    var telemetryBaselineRef: String?
    var telemetryCollectors: [GoalTelemetryCollector]?
    var decisions: [GoalDecisionProposal]?
    var metadata: [String: String]?
}

extension Notification.Name {
    static let cantripHomeSectionsDidChange = Notification.Name("cantrip.home.sectionsDidChange")
}

/// Durable Goal Engine coordinating milestone DAGs, deterministic predicate evaluation,
/// stuck-loop circuit breakers, resource lease integration, and escalation notifications.
@MainActor
final class GoalEngine {
    static let shared = GoalEngine(
        fileURL: CantripPaths.cache("home/goals.json"),
        leases: .shared
    )

    static let maximumGoals = 100
    static let maximumMilestonesPerGoal = 32
    static let maximumAttemptHistory = 40

    struct EscalationEvent: Equatable {
        let goalID: UUID
        let goalTitle: String
        let milestoneID: String?
        let reason: CircuitBreakerTripReason
        let detail: String
        let originSessionID: UUID?
    }

    /// Dispatches a milestone's handoff prompt through Cantrip's standard delegation pipeline
    /// (preserving all `AgentPolicyGate` and approval guardrails). Returns the created delegation ID.
    typealias MilestoneDispatcher = @MainActor (GoalRecord, GoalMilestone) -> UUID?
    typealias EscalationHandler = @MainActor (EscalationEvent) -> Void
    typealias DecisionRequestedHandler = @MainActor (GoalDecisionItem, UUID?) -> Void

    let fileURL: URL?
    let leases: ResourceLeaseManager
    let now: () -> Date
    var predicateContextProvider: () -> GoalPredicateContext
    var telemetryContextProvider: () -> GoalTelemetryContext
    var dispatcher: MilestoneDispatcher?
    var onEscalate: EscalationHandler?
    var onDecisionRequested: DecisionRequestedHandler?

    var goals: [GoalRecord] = []

    init(
        fileURL: URL? = nil,
        leases: ResourceLeaseManager? = nil,
        now: @escaping () -> Date = Date.init,
        predicateContextProvider: (() -> GoalPredicateContext)? = nil,
        telemetryContextProvider: (() -> GoalTelemetryContext)? = nil
    ) {
        self.fileURL = fileURL
        self.leases = leases ?? ResourceLeaseManager(fileURL: nil)
        self.now = now
        self.predicateContextProvider = predicateContextProvider ?? { GoalPredicateContext(now: now) }
        self.telemetryContextProvider = telemetryContextProvider ?? { GoalTelemetryContext(now: now) }
        load()
    }

    // MARK: - DAG Validation

    /// Validates milestone IDs, dependency references, predicate safety, and acyclicity via Kahn's
    /// topological sort so invalid or cyclic DAGs fail cleanly at creation time.
    static func validateDAG(_ milestones: [GoalMilestone], allowCommandPredicates: Bool = true) throws {
        guard !milestones.isEmpty, milestones.count <= maximumMilestonesPerGoal else {
            throw CantripHomeError(400, "A goal needs between 1 and \(maximumMilestonesPerGoal) milestones.")
        }
        var ids = Set<String>()
        for milestone in milestones {
            let trimmedID = milestone.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty, trimmedID.count <= 64, trimmedID == milestone.id else {
                throw CantripHomeError(400, "Invalid milestone id '\(milestone.id)'.")
            }
            guard ids.insert(milestone.id).inserted else {
                throw CantripHomeError(400, "Duplicate milestone id '\(milestone.id)'.")
            }
            guard !milestone.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  milestone.title.count <= 140 else {
                throw CantripHomeError(400, "Milestone '\(milestone.id)' needs a title (1-140 chars).")
            }
            if let prompt = milestone.handoffPrompt {
                let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmedPrompt.count <= CantripHomeDelegations.promptLimit,
                      !trimmedPrompt.hasPrefix("/"), !trimmedPrompt.hasPrefix("!") else {
                    throw CantripHomeError(400, "Milestone '\(milestone.id)' handoffPrompt must be plain instructions under 6,000 characters.")
                }
            }
            for lease in milestone.requiredLeases {
                guard ResourceDefinition.normalizedName(lease) != nil else {
                    throw CantripHomeError(400, "Milestone '\(milestone.id)' has invalid required lease '\(lease)'.")
                }
            }
            for predicate in milestone.predicates {
                try GoalPredicateEvaluator.validate(predicate, allowCommandExecution: allowCommandPredicates)
            }
        }
        var inDegree: [String: Int] = [:]
        var dependents: [String: [String]] = [:]
        for milestone in milestones {
            inDegree[milestone.id] = 0
            dependents[milestone.id] = []
        }
        for milestone in milestones {
            for dep in milestone.dependsOn {
                guard dep != milestone.id else {
                    throw CantripHomeError(400, "Milestone '\(milestone.id)' cannot depend on itself.")
                }
                guard ids.contains(dep) else {
                    throw CantripHomeError(400, "Milestone '\(milestone.id)' depends on unknown milestone '\(dep)'.")
                }
                inDegree[milestone.id, default: 0] += 1
                dependents[dep, default: []].append(milestone.id)
            }
        }
        var queue = milestones.map(\.id).filter { inDegree[$0] == 0 }
        var visited = 0
        while !queue.isEmpty {
            let current = queue.removeFirst()
            visited += 1
            for next in dependents[current] ?? [] {
                inDegree[next, default: 0] -= 1
                if inDegree[next] == 0 {
                    queue.append(next)
                }
            }
        }
        guard visited == milestones.count else {
            throw CantripHomeError(400, "Goal milestones contain a dependency cycle.")
        }
    }

    // MARK: - CRUD & Home Protocol Application

    func createGoal(
        title: String,
        summary: String = "",
        milestones inputs: [GoalProposal.MilestoneInput],
        budget: GoalBudget = .default,
        originSessionID: UUID? = nil,
        allowCommandPredicates: Bool = true,
        preMergePolicyRef: String? = nil,
        telemetryBaselineRef: String? = nil,
        telemetryCollectors: [GoalTelemetryCollector]? = nil,
        decisions initialDecisions: [GoalDecisionProposal]? = nil,
        metadata: [String: String]? = nil
    ) throws -> GoalRecord {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= 140 else {
            throw CantripHomeError(400, "Goal title must be between 1 and 140 characters.")
        }
        let cleanSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanSummary.count <= 600 else {
            throw CantripHomeError(400, "Goal summary must be at most 600 characters.")
        }
        let milestones: [GoalMilestone] = inputs.map { input in
            let deps = Array(NSOrderedSet(array: input.dependsOn ?? []).compactMap { $0 as? String })
            let normalizedLeases = (input.requiredLeases ?? []).compactMap(ResourceDefinition.normalizedName)
            let initialStatus: MilestoneStatus = deps.isEmpty ? .ready : .pending
            return GoalMilestone(
                id: input.id,
                title: input.title.trimmingCharacters(in: .whitespacesAndNewlines),
                summary: (input.summary ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                dependsOn: deps,
                status: initialStatus,
                predicates: input.predicates ?? [],
                requiredLeases: normalizedLeases,
                activeLeaseIDs: [],
                waitingReason: nil,
                targetTabID: input.targetTabID,
                targetAgentID: input.targetAgentID,
                workdir: input.workdir,
                handoffPrompt: input.handoffPrompt,
                linkedDelegationID: input.linkedDelegationID,
                linkedWaiterID: input.linkedWaiterID,
                budget: input.budget?.validated(),
                iterations: 0,
                startedAt: nil,
                finishedAt: nil,
                consecutiveSameErrorCount: 0,
                lastErrorFingerprint: nil,
                lastErrorSummary: nil,
                lastPredicateResults: [],
                preMergeGateID: input.preMergeGateID,
                telemetrySnapshotRef: input.telemetrySnapshotRef,
                decisionItemID: input.decisionItemID,
                metadata: input.metadata
            )
        }
        try Self.validateDAG(milestones, allowCommandPredicates: allowCommandPredicates)
        if let telemetryCollectors {
            guard telemetryCollectors.count <= GoalTelemetryEvaluator.maximumCollectorsPerGoal else {
                throw CantripHomeError(400, "At most \(GoalTelemetryEvaluator.maximumCollectorsPerGoal) telemetry collectors per goal.")
            }
            var seenCollectorIDs = Set<String>()
            for collector in telemetryCollectors {
                guard seenCollectorIDs.insert(collector.id).inserted else {
                    throw CantripHomeError(400, "Duplicate telemetry collector id '\(collector.id)'.")
                }
                try GoalTelemetryEvaluator.validate(collector, allowCommandExecution: allowCommandPredicates)
            }
        }

        let createdAt = now()
        let recordID = UUID()
        var preparedMilestones = milestones
        var validatedDecisions: [GoalDecisionItem] = []
        var pendingDecisionIDs: [UUID] = []
        if let initialDecisions, !initialDecisions.isEmpty {
            for proposal in initialDecisions {
                guard let mIdx = preparedMilestones.firstIndex(where: { $0.id == proposal.milestoneID }) else {
                    throw CantripHomeError(404, "Milestone '\(proposal.milestoneID)' not found in goal.")
                }
                let item = try GoalDecisionPolicy.validate(
                    proposal: proposal,
                    goalID: recordID,
                    goalTitle: cleanTitle,
                    now: createdAt
                )
                validatedDecisions.append(item)
                pendingDecisionIDs.append(item.id)
                if preparedMilestones[mIdx].decisionItemID == nil {
                    preparedMilestones[mIdx].decisionItemID = item.id
                }
                preparedMilestones[mIdx].status = .waitingDecision
                preparedMilestones[mIdx].waitingReason = "Waiting for decision: \(item.title)"
            }
        }

        let record = GoalRecord(
            id: recordID,
            schemaVersion: GoalRecord.currentSchemaVersion,
            title: cleanTitle,
            summary: cleanSummary,
            status: .active,
            milestones: preparedMilestones,
            budget: budget.validated(),
            iterations: 0,
            consecutiveSameErrorCount: 0,
            lastErrorFingerprint: nil,
            tripReason: nil,
            tripDetail: nil,
            createdAt: createdAt,
            updatedAt: createdAt,
            startedAt: createdAt,
            finishedAt: nil,
            originSessionID: originSessionID,
            attempts: [],
            preMergePolicyRef: preMergePolicyRef,
            telemetryBaselineRef: telemetryBaselineRef,
            pendingDecisionIDs: pendingDecisionIDs.isEmpty ? nil : pendingDecisionIDs,
            telemetryCollectors: telemetryCollectors?.isEmpty == true ? nil : telemetryCollectors,
            telemetrySnapshots: nil,
            decisions: validatedDecisions.isEmpty ? nil : validatedDecisions,
            metadata: metadata
        )
        goals.insert(record, at: 0)
        if goals.count > Self.maximumGoals {
            goals = Array(goals.prefix(Self.maximumGoals))
        }
        persist()
        for item in validatedDecisions {
            onDecisionRequested?(item, originSessionID)
        }
        return record
    }

    func applyHomeBlock(
        _ proposal: GoalProposal,
        originSessionID: UUID?,
        allowCommandPredicates: Bool = false
    ) throws -> (goal: GoalRecord, notice: String) {
        if let id = proposal.id, let action = proposal.action?.lowercased() {
            switch action {
            case "pause":
                let updated = try pauseGoal(id: id, reason: proposal.summary)
                return (updated, "Paused goal **\(updated.title)**")
            case "resume":
                let updated = try resumeGoal(id: id)
                return (updated, "Resumed goal **\(updated.title)**")
            case "cancel":
                let updated = try cancelGoal(id: id)
                return (updated, "Cancelled goal **\(updated.title)**")
            default:
                throw CantripHomeError(400, "Unknown goal action '\(action)'. Use pause, resume, or cancel.")
            }
        }
        guard let title = proposal.title, let milestones = proposal.milestones else {
            throw CantripHomeError(400, "Creating a goal requires title and milestones.")
        }
        let goal = try createGoal(
            title: title,
            summary: proposal.summary ?? "",
            milestones: milestones,
            budget: proposal.budget ?? .default,
            originSessionID: originSessionID,
            allowCommandPredicates: allowCommandPredicates,
            preMergePolicyRef: proposal.preMergePolicyRef,
            telemetryBaselineRef: proposal.telemetryBaselineRef,
            telemetryCollectors: proposal.telemetryCollectors,
            decisions: proposal.decisions,
            metadata: proposal.metadata
        )
        return (goal, "Created goal **\(goal.title)** · \(goal.milestones.count) milestone\(goal.milestones.count == 1 ? "" : "s")")
    }

    func goal(id: UUID) -> GoalRecord? {
        goals.first { $0.id == id }
    }

    @discardableResult
    func pauseGoal(id: UUID, reason: String? = nil) throws -> GoalRecord {
        guard let idx = goals.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        guard !goals[idx].status.isTerminal else {
            throw CantripHomeError(409, "Goal is already \(goals[idx].status.rawValue).")
        }
        goals[idx].status = .paused
        goals[idx].tripReason = .manualPause
        goals[idx].tripDetail = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        goals[idx].updatedAt = now()
        releaseAllLeases(forGoalIndex: idx)
        persist()
        return goals[idx]
    }

    @discardableResult
    func resumeGoal(id: UUID) throws -> GoalRecord {
        guard let idx = goals.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        guard goals[idx].status == .paused || goals[idx].status == .blocked else {
            throw CantripHomeError(409, "Only paused or blocked goals can be resumed.")
        }
        goals[idx].status = .active
        goals[idx].tripReason = nil
        goals[idx].tripDetail = nil
        goals[idx].consecutiveSameErrorCount = 0
        // Reset wall-clock start on resume if wall budget previously tripped, and reopen blocked milestones.
        goals[idx].startedAt = now()
        for mIdx in goals[idx].milestones.indices where goals[idx].milestones[mIdx].status == .blocked {
            goals[idx].milestones[mIdx].status = .ready
            goals[idx].milestones[mIdx].consecutiveSameErrorCount = 0
            goals[idx].milestones[mIdx].waitingReason = nil
        }
        goals[idx].updatedAt = now()
        refreshUnblockedMilestones(forGoalIndex: idx)
        persist()
        return goals[idx]
    }

    @discardableResult
    func cancelGoal(id: UUID) throws -> GoalRecord {
        guard let idx = goals.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        let ts = now()
        goals[idx].status = .cancelled
        goals[idx].finishedAt = ts
        goals[idx].updatedAt = ts
        for mIdx in goals[idx].milestones.indices {
            if [.pending, .ready, .running, .waitingDecision, .blocked].contains(goals[idx].milestones[mIdx].status) {
                goals[idx].milestones[mIdx].status = .cancelled
                goals[idx].milestones[mIdx].finishedAt = ts
            }
        }
        if var decisions = goals[idx].decisions {
            for dIdx in decisions.indices where decisions[dIdx].status == .pending {
                decisions[dIdx].status = .cancelled
                decisions[dIdx].resolvedAt = ts
            }
            goals[idx].decisions = decisions
            goals[idx].pendingDecisionIDs = nil
        }
        releaseAllLeases(forGoalIndex: idx)
        persist()
        return goals[idx]
    }

    func deleteGoal(id: UUID) throws {
        guard let idx = goals.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        releaseAllLeases(forGoalIndex: idx)
        goals.remove(at: idx)
        persist()
    }

    /// Associates a running handoff delegation or schedule waiter with a milestone so completion
    /// triggers automatic predicate evaluation and DAG advancement.
    @discardableResult
    func linkWork(
        goalID: UUID,
        milestoneID: String,
        delegationID: UUID? = nil,
        waiterID: UUID? = nil
    ) throws -> GoalRecord {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }),
              let mIdx = goals[gIdx].milestones.firstIndex(where: { $0.id == milestoneID }) else {
            throw CantripHomeError(404, "Goal or milestone not found.")
        }
        if let delegationID { goals[gIdx].milestones[mIdx].linkedDelegationID = delegationID }
        if let waiterID { goals[gIdx].milestones[mIdx].linkedWaiterID = waiterID }
        if goals[gIdx].milestones[mIdx].status == .ready || goals[gIdx].milestones[mIdx].status == .pending {
            goals[gIdx].milestones[mIdx].status = .running
            goals[gIdx].milestones[mIdx].startedAt = goals[gIdx].milestones[mIdx].startedAt ?? now()
        }
        goals[gIdx].updatedAt = now()
        persist()
        return goals[gIdx]
    }

    // MARK: - DAG Advancement, Predicate Evaluation & Circuit Breakers

    /// Evaluates a milestone's exit predicates, records the attempt, updates Stuck-Loop circuit
    /// breakers, releases leases on settle, and advances unblocked milestones when passed.
    @discardableResult
    func evaluateMilestone(goalID: UUID, milestoneID: String) async throws -> GoalRecord {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }),
              let mIdx = goals[gIdx].milestones.firstIndex(where: { $0.id == milestoneID }) else {
            throw CantripHomeError(404, "Goal or milestone not found.")
        }
        guard goals[gIdx].status == .active else {
            return goals[gIdx]
        }
        if checkWallClockBudget(goalIndex: gIdx, milestoneIndex: mIdx) {
            return goals[gIdx]
        }

        let startedAt = now()
        let milestone = goals[gIdx].milestones[mIdx]
        let context = predicateContextProvider()

        var results: [GoalPredicateResult] = []
        for predicate in milestone.predicates {
            let result = await GoalPredicateEvaluator.evaluate(
                predicate,
                milestoneDelegationID: milestone.linkedDelegationID,
                milestoneWaiterID: milestone.linkedWaiterID,
                context: context
            )
            results.append(result)
        }
        guard let liveGIdx = goals.firstIndex(where: { $0.id == goalID }),
              let liveMIdx = goals[liveGIdx].milestones.firstIndex(where: { $0.id == milestoneID }),
              goals[liveGIdx].status == .active else {
            return goals.first(where: { $0.id == goalID }) ?? goals[gIdx]
        }

        let finishedAt = now()
        let allPassed = !results.isEmpty && results.allSatisfy(\.passed)
        let stillRunning = results.contains { !$0.passed && $0.errorFingerprint == nil }

        goals[liveGIdx].milestones[liveMIdx].lastPredicateResults = results
        goals[liveGIdx].updatedAt = finishedAt

        if stillRunning && !allPassed {
            // Linked handoff or waiter hasn't settled yet; don't charge an error/iteration yet.
            persist()
            return goals[liveGIdx]
        }

        goals[liveGIdx].iterations += 1
        goals[liveGIdx].milestones[liveMIdx].iterations += 1
        let iteration = goals[liveGIdx].milestones[liveMIdx].iterations

        if allPassed || milestone.predicates.isEmpty {
            let attempt = GoalAttemptRecord(
                id: UUID(),
                milestoneID: milestoneID,
                iteration: iteration,
                startedAt: startedAt,
                finishedAt: finishedAt,
                passed: true,
                summary: results.isEmpty ? "Milestone completed." : "All \(results.count) predicate(s) passed.",
                errorFingerprint: nil,
                predicateResults: results
            )
            appendAttempt(attempt, toGoalIndex: liveGIdx)
            goals[liveGIdx].milestones[liveMIdx].status = .passed
            goals[liveGIdx].milestones[liveMIdx].finishedAt = finishedAt
            goals[liveGIdx].milestones[liveMIdx].waitingReason = nil
            goals[liveGIdx].milestones[liveMIdx].consecutiveSameErrorCount = 0
            goals[liveGIdx].consecutiveSameErrorCount = 0
            releaseMilestoneLeases(goalIndex: liveGIdx, milestoneIndex: liveMIdx)
            refreshUnblockedMilestones(forGoalIndex: liveGIdx)
            persist()
            if !(goals[liveGIdx].telemetryCollectors ?? []).isEmpty {
                let (_, afterTelemetry) = try await captureTelemetry(goalID: goalID, milestoneID: milestoneID)
                if afterTelemetry.status != .active {
                    return afterTelemetry
                }
            }
            return try await advance(goalID: goalID)
        } else {
            let failing = results.filter { !$0.passed }
            let combinedSummary = failing.map(\.summary).joined(separator: "; ")
            let fingerprint = failing.compactMap(\.errorFingerprint).first
                ?? GoalErrorFingerprint.fingerprint(combinedSummary)
            return recordFailureAndCheckBreakers(
                goalIndex: liveGIdx,
                milestoneIndex: liveMIdx,
                summary: combinedSummary,
                fingerprint: fingerprint,
                predicateResults: results,
                startedAt: startedAt,
                finishedAt: finishedAt
            )
        }
    }

    /// Explicitly records a failed attempt for a milestone (e.g. from a settled failed handoff or
    /// CLI runner) and evaluates the Stuck-Loop Detector & budget circuit breakers.
    @discardableResult
    func recordFailedAttempt(
        goalID: UUID,
        milestoneID: String,
        errorText: String
    ) throws -> GoalRecord {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }),
              let mIdx = goals[gIdx].milestones.firstIndex(where: { $0.id == milestoneID }) else {
            throw CantripHomeError(404, "Goal or milestone not found.")
        }
        guard goals[gIdx].status == .active else { return goals[gIdx] }
        let ts = now()
        if checkWallClockBudget(goalIndex: gIdx, milestoneIndex: mIdx) {
            return goals[gIdx]
        }
        goals[gIdx].iterations += 1
        goals[gIdx].milestones[mIdx].iterations += 1
        let fp = GoalErrorFingerprint.fingerprint(errorText)
        return recordFailureAndCheckBreakers(
            goalIndex: gIdx,
            milestoneIndex: mIdx,
            summary: errorText,
            fingerprint: fp,
            predicateResults: [],
            startedAt: ts,
            finishedAt: ts
        )
    }

    /// Advances all unblocked `.ready` milestones in a Goal: acquires required leases (with
    /// RAM-pressure admission), dispatches handoffs or runs self-contained predicates, and marks
    /// the Goal `.completed` once every milestone has passed.
    @discardableResult
    func advance(goalID: UUID) async throws -> GoalRecord {
        guard let gIdx = goals.firstIndex(where: { $0.id == goalID }) else {
            throw CantripHomeError(404, "Goal not found.")
        }
        guard goals[gIdx].status == .active else { return goals[gIdx] }
        if checkWallClockBudget(goalIndex: gIdx, milestoneIndex: nil) {
            return goals[gIdx]
        }
        refreshUnblockedMilestones(forGoalIndex: gIdx)

        if goals[gIdx].milestones.allSatisfy({ $0.status == .passed }) {
            let ts = now()
            goals[gIdx].status = .completed
            goals[gIdx].finishedAt = ts
            goals[gIdx].updatedAt = ts
            releaseAllLeases(forGoalIndex: gIdx)
            persist()
            return goals[gIdx]
        }

        var immediateEvalIDs: [String] = []
        for mIdx in goals[gIdx].milestones.indices where goals[gIdx].milestones[mIdx].status == .ready {
            let milestone = goals[gIdx].milestones[mIdx]
            if !milestone.requiredLeases.isEmpty {
                let owner = "Goal: \(goals[gIdx].title) · \(milestone.title)"
                switch leases.acquireAll(
                    resources: milestone.requiredLeases,
                    ownerLabel: owner,
                    ownerGoalID: goals[gIdx].id,
                    ownerMilestoneID: milestone.id,
                    ownerTabID: milestone.targetTabID
                ) {
                case .acquired(let acquired):
                    goals[gIdx].milestones[mIdx].activeLeaseIDs = acquired.map(\.id)
                    goals[gIdx].milestones[mIdx].waitingReason = nil
                case .denied(let denial):
                    goals[gIdx].milestones[mIdx].waitingReason = Self.describeLeaseDenial(denial)
                    continue
                }
            }

            let hasExternalWork = milestone.handoffPrompt != nil
                || milestone.linkedDelegationID != nil
                || milestone.linkedWaiterID != nil
                || milestone.predicates.contains(where: { $0.kind == .handoffComplete || $0.kind == .waiterComplete })

            if let prompt = milestone.handoffPrompt, !prompt.isEmpty,
               milestone.linkedDelegationID == nil,
               let dispatch = dispatcher {
                goals[gIdx].milestones[mIdx].status = .running
                goals[gIdx].milestones[mIdx].startedAt = goals[gIdx].milestones[mIdx].startedAt ?? now()
                if let delegationID = dispatch(goals[gIdx], goals[gIdx].milestones[mIdx]) {
                    goals[gIdx].milestones[mIdx].linkedDelegationID = delegationID
                }
            } else if !hasExternalWork && !milestone.predicates.isEmpty {
                goals[gIdx].milestones[mIdx].status = .running
                goals[gIdx].milestones[mIdx].startedAt = goals[gIdx].milestones[mIdx].startedAt ?? now()
                immediateEvalIDs.append(milestone.id)
            }
        }
        goals[gIdx].updatedAt = now()
        persist()

        for milestoneID in immediateEvalIDs {
            _ = try await evaluateMilestone(goalID: goalID, milestoneID: milestoneID)
        }
        return goals.first(where: { $0.id == goalID }) ?? goals[gIdx]
    }

    // MARK: - Settlement Hooks (Handoffs & Waiters)

    /// Invoked when a Cantrip Home handoff settles (`.completed`, `.failed`, or `.cancelled`).
    func handleDelegationSettled(_ delegation: CantripHomeDelegation) async {
        guard !delegation.isActive else { return }
        let matches: [(UUID, String)] = goals.compactMap { goal in
            guard goal.status == .active else { return nil }
            guard let milestone = goal.milestones.first(where: {
                ($0.status == .running || $0.status == .ready)
                    && ($0.linkedDelegationID == delegation.id
                        || $0.predicates.contains(where: { $0.kind == .handoffComplete && $0.delegationID == delegation.id }))
            }) else { return nil }
            return (goal.id, milestone.id)
        }
        for (goalID, milestoneID) in matches {
            if delegation.status == .failed || delegation.status == .cancelled {
                let err = delegation.error ?? delegation.outcome ?? "Linked handoff \(delegation.status.rawValue)."
                _ = try? recordFailedAttempt(goalID: goalID, milestoneID: milestoneID, errorText: err)
            } else {
                _ = try? await evaluateMilestone(goalID: goalID, milestoneID: milestoneID)
            }
        }
    }

    /// Invoked when a `cantrip schedule wait` waiter exits.
    func handleWaiterFinished(waitID: UUID, exitCode: Int?, summary: String) async {
        let matches: [(UUID, String)] = goals.compactMap { goal in
            guard goal.status == .active else { return nil }
            guard let milestone = goal.milestones.first(where: {
                ($0.status == .running || $0.status == .ready)
                    && ($0.linkedWaiterID == waitID
                        || $0.predicates.contains(where: { $0.kind == .waiterComplete && $0.waiterID == waitID }))
            }) else { return nil }
            return (goal.id, milestone.id)
        }
        for (goalID, milestoneID) in matches {
            _ = try? await evaluateMilestone(goalID: goalID, milestoneID: milestoneID)
        }
    }

    /// Periodic sweep: processes low-risk decision timeouts, checks wall-clock budgets on active
    /// goals, and tries advancing milestones waiting on freed leases or recovered RAM pressure.
    func tick() async {
        await processDecisionTimeouts()
        let activeIDs = goals.filter { $0.status == .active }.map(\.id)
        for id in activeIDs {
            _ = try? await advance(goalID: id)
        }
    }

    // MARK: - Snapshots & CLI Handler

    func snapshotPayload() -> [String: Any] {
        let list = goals.map(\.json)
        let data = (try? JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])) ?? Data()
        let rev = String(format: "%08x", data.reduce(into: UInt32(2_166_136_261)) {
            $0 = ($0 ^ UInt32($1)) &* 16_777_619
        })
        return ["goals": list, "revision": rev]
    }

    func handleCLI(_ request: [String: Any]) async -> [String: Any] {
        let action = (request["action"] as? String ?? "list").lowercased()
        do {
            switch action {
            case "list":
                return snapshotPayload()
            case "show":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                guard let goal = goal(id: id) else { return ["error": "Goal not found."] }
                return ["goal": goal.json]
            case "create":
                guard let payloadData = (request["payload"] as? String).map({ Data($0.utf8) }) else {
                    return ["error": "Provide goal JSON payload."]
                }
                let proposal = try JSONDecoder().decode(GoalProposal.self, from: payloadData)
                let (goal, notice) = try applyHomeBlock(proposal, originSessionID: nil, allowCommandPredicates: true)
                let advanced = try await advance(goalID: goal.id)
                return ["ok": true, "notice": notice, "goal": advanced.json]
            case "pause":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                let goal = try pauseGoal(id: id, reason: request["reason"] as? String)
                return ["ok": true, "goal": goal.json]
            case "resume":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                _ = try resumeGoal(id: id)
                let advanced = try await advance(goalID: id)
                return ["ok": true, "goal": advanced.json]
            case "cancel":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                let goal = try cancelGoal(id: id)
                return ["ok": true, "goal": goal.json]
            case "advance":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                let goal = try await advance(goalID: id)
                return ["ok": true, "goal": goal.json]
            case "evaluate":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                guard let target = goal(id: id) else { return ["error": "Goal not found."] }
                let milestoneID = (request["milestoneID"] as? String)
                    ?? target.milestones.first(where: { $0.status == .running || $0.status == .ready })?.id
                guard let milestoneID else {
                    return ["error": "No active or ready milestone to evaluate."]
                }
                let updated = try await evaluateMilestone(goalID: id, milestoneID: milestoneID)
                return ["ok": true, "goal": updated.json]
            case "record-failure":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw),
                      let milestoneID = request["milestoneID"] as? String,
                      let errorText = request["errorText"] as? String else {
                    return ["error": "Provide goal id, milestoneID, and errorText."]
                }
                let updated = try recordFailedAttempt(goalID: id, milestoneID: milestoneID, errorText: errorText)
                return ["ok": true, "goal": updated.json]
            case "decisions":
                return decisionsSnapshotPayload()
            case "decide":
                guard let raw = request["id"] as? String, let decisionID = UUID(uuidString: raw),
                      let optionID = request["optionID"] as? String else {
                    return ["error": "Provide decision UUID and optionID."]
                }
                let source = (request["source"] as? String) ?? "CLI"
                let (decision, goal) = try await resolveDecision(decisionID: decisionID, optionID: optionID, selectedBy: source)
                return ["ok": true, "decision": decision.json, "goal": goal.json]
            case "telemetry":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    return ["error": "Provide a goal UUID."]
                }
                let (snapshot, goal) = try await captureTelemetry(
                    goalID: id,
                    milestoneID: request["milestoneID"] as? String,
                    commitSHA: request["commitSHA"] as? String
                )
                return ["ok": true, "snapshot": snapshot.json, "goal": goal.json]
            case "gate-check":
                let rawPath = (request["path"] as? String) ?? FileManager.default.currentDirectoryPath
                let canonicalRepo = try GoalPredicateEvaluator.canonicalPath(rawPath)
                try GoalPredicateEvaluator.assertNotInCantripState(canonicalRepo, label: "Pre-merge gate repository")
                guard let headCommit = ChildTabGit.head(canonicalRepo), !headCommit.isEmpty else {
                    return ["ok": false, "error": "gate-check requires a valid git repository with a committed HEAD."]
                }
                let verifiedCaller = request["_verifiedCaller"] as? String
                let callerTabID = verifiedCaller.flatMap(UUID.init)
                let parentTabID = callerTabID.flatMap { ChildTabStore.shared.record($0)?.parentID }
                let forcedSandbox: WorkspaceSandboxMode? = (verifiedCaller == "unverified") ? .workspaceWriteOffline : nil
                if let gate = try PreMergeGateLoader.resolve(in: canonicalRepo, baseCommit: headCommit) {
                    let result = await Task.detached(priority: .utility) {
                        ChildTabMerge.runPreMergeCheck(
                            in: canonicalRepo,
                            baseCommit: headCommit,
                            tabID: callerTabID,
                            parentTabID: parentTabID,
                            sandboxModeOverride: forcedSandbox
                        )
                    }.value
                    switch result {
                    case .passed(let label):
                        return ["ok": true, "status": "passed", "gateID": gate.gateID, "label": label]
                    case .failed(let label, let detail):
                        return ["ok": false, "status": "failed", "gateID": gate.gateID, "label": label, "detail": detail]
                    case .timedOut(let label, let detail):
                        return ["ok": false, "status": "timed out", "gateID": gate.gateID, "label": label, "detail": detail]
                    case .deferred(let label, let detail):
                        return ["ok": false, "status": "deferred", "gateID": gate.gateID, "label": label, "detail": detail]
                    case .skipped:
                        return ["ok": true, "status": "skipped", "gateID": gate.gateID, "label": gate.label]
                    }
                }
                return ["ok": true, "status": "none", "detail": "No .cantrip/gate.json, .cantrip/pre-merge-check, or Makefile check: target found."]
            default:
                return ["error": "Unknown goal action '\(action)'."]
            }
        } catch let error as CantripHomeError {
            return ["error": error.message]
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    // MARK: - Internal Circuit-Breaker & Lease Helpers

    private func recordFailureAndCheckBreakers(
        goalIndex gIdx: Int,
        milestoneIndex mIdx: Int,
        summary: String,
        fingerprint: String,
        predicateResults: [GoalPredicateResult],
        startedAt: Date,
        finishedAt: Date
    ) -> GoalRecord {
        let attempt = GoalAttemptRecord(
            id: UUID(),
            milestoneID: goals[gIdx].milestones[mIdx].id,
            iteration: goals[gIdx].milestones[mIdx].iterations,
            startedAt: startedAt,
            finishedAt: finishedAt,
            passed: false,
            summary: summary,
            errorFingerprint: fingerprint,
            predicateResults: predicateResults
        )
        appendAttempt(attempt, toGoalIndex: gIdx)

        if goals[gIdx].milestones[mIdx].lastErrorFingerprint == fingerprint {
            goals[gIdx].milestones[mIdx].consecutiveSameErrorCount += 1
        } else {
            goals[gIdx].milestones[mIdx].lastErrorFingerprint = fingerprint
            goals[gIdx].milestones[mIdx].consecutiveSameErrorCount = 1
        }
        goals[gIdx].milestones[mIdx].lastErrorSummary = summary

        if goals[gIdx].lastErrorFingerprint == fingerprint {
            goals[gIdx].consecutiveSameErrorCount += 1
        } else {
            goals[gIdx].lastErrorFingerprint = fingerprint
            goals[gIdx].consecutiveSameErrorCount = 1
        }

        let effectiveBudget = goals[gIdx].milestones[mIdx].budget ?? goals[gIdx].budget
        let goalBudget = goals[gIdx].budget
        let mSameErr = goals[gIdx].milestones[mIdx].consecutiveSameErrorCount
        let gSameErr = goals[gIdx].consecutiveSameErrorCount

        if mSameErr >= effectiveBudget.maxConsecutiveSameError || gSameErr >= goalBudget.maxConsecutiveSameError {
            tripGoal(
                goalIndex: gIdx,
                milestoneIndex: mIdx,
                newStatus: .blocked,
                reason: .consecutiveSameErrorLimit,
                detail: "Repeated error \(max(mSameErr, gSameErr))x [\(fingerprint)]: \(summary.prefix(240))"
            )
            return goals[gIdx]
        }

        if goals[gIdx].milestones[mIdx].iterations >= effectiveBudget.maxIterations
            || goals[gIdx].iterations >= goalBudget.maxIterations {
            tripGoal(
                goalIndex: gIdx,
                milestoneIndex: mIdx,
                newStatus: .paused,
                reason: .iterationBudgetExceeded,
                detail: "Iteration budget reached (\(goals[gIdx].iterations)/\(goalBudget.maxIterations)): \(summary.prefix(240))"
            )
            return goals[gIdx]
        }

        // Release leases before re-queuing as `.ready` so other work isn't starved between retries.
        releaseMilestoneLeases(goalIndex: gIdx, milestoneIndex: mIdx)
        goals[gIdx].milestones[mIdx].status = .ready
        goals[gIdx].updatedAt = finishedAt
        persist()
        return goals[gIdx]
    }

    private func checkWallClockBudget(goalIndex gIdx: Int, milestoneIndex mIdx: Int?) -> Bool {
        let current = now()
        if let start = goals[gIdx].startedAt {
            let elapsedMinutes = current.timeIntervalSince(start) / 60.0
            if elapsedMinutes >= Double(goals[gIdx].budget.maxWallMinutes) {
                tripGoal(
                    goalIndex: gIdx,
                    milestoneIndex: mIdx,
                    newStatus: .paused,
                    reason: .wallTimeBudgetExceeded,
                    detail: "Goal exceeded wall-time budget (\(goals[gIdx].budget.maxWallMinutes) min)."
                )
                return true
            }
        }
        if let mIdx, let mBudget = goals[gIdx].milestones[mIdx].budget,
           let mStart = goals[gIdx].milestones[mIdx].startedAt {
            let elapsedMinutes = current.timeIntervalSince(mStart) / 60.0
            if elapsedMinutes >= Double(mBudget.maxWallMinutes) {
                tripGoal(
                    goalIndex: gIdx,
                    milestoneIndex: mIdx,
                    newStatus: .blocked,
                    reason: .wallTimeBudgetExceeded,
                    detail: "Milestone '\(goals[gIdx].milestones[mIdx].title)' exceeded wall-time budget (\(mBudget.maxWallMinutes) min)."
                )
                return true
            }
        }
        return false
    }

    private func tripGoal(
        goalIndex gIdx: Int,
        milestoneIndex mIdx: Int?,
        newStatus: GoalStatus,
        reason: CircuitBreakerTripReason,
        detail: String
    ) {
        let ts = now()
        goals[gIdx].status = newStatus
        goals[gIdx].tripReason = reason
        goals[gIdx].tripDetail = detail
        goals[gIdx].updatedAt = ts
        if let mIdx {
            goals[gIdx].milestones[mIdx].status = .blocked
            goals[gIdx].milestones[mIdx].waitingReason = detail
        }
        releaseAllLeases(forGoalIndex: gIdx)
        persist()
        let event = EscalationEvent(
            goalID: goals[gIdx].id,
            goalTitle: goals[gIdx].title,
            milestoneID: mIdx.map { goals[gIdx].milestones[$0].id },
            reason: reason,
            detail: detail,
            originSessionID: goals[gIdx].originSessionID
        )
        onEscalate?(event)
    }

    private func refreshUnblockedMilestones(forGoalIndex gIdx: Int) {
        let passedIDs = Set(goals[gIdx].milestones.filter { $0.status == .passed }.map(\.id))
        for mIdx in goals[gIdx].milestones.indices where goals[gIdx].milestones[mIdx].status == .pending {
            if goals[gIdx].milestones[mIdx].dependsOn.allSatisfy({ passedIDs.contains($0) }) {
                goals[gIdx].milestones[mIdx].status = .ready
            }
        }
    }

    private func releaseMilestoneLeases(goalIndex gIdx: Int, milestoneIndex mIdx: Int) {
        let goalID = goals[gIdx].id
        let milestoneID = goals[gIdx].milestones[mIdx].id
        _ = leases.releaseAll(forGoalID: goalID, milestoneID: milestoneID)
        goals[gIdx].milestones[mIdx].activeLeaseIDs.removeAll()
    }

    private func releaseAllLeases(forGoalIndex gIdx: Int) {
        _ = leases.releaseAll(forGoalID: goals[gIdx].id)
        for mIdx in goals[gIdx].milestones.indices {
            goals[gIdx].milestones[mIdx].activeLeaseIDs.removeAll()
        }
    }

    private func appendAttempt(_ attempt: GoalAttemptRecord, toGoalIndex gIdx: Int) {
        goals[gIdx].attempts.append(attempt)
        if goals[gIdx].attempts.count > Self.maximumAttemptHistory {
            goals[gIdx].attempts = Array(goals[gIdx].attempts.suffix(Self.maximumAttemptHistory))
        }
    }

    private static func describeLeaseDenial(_ denial: ResourceLeaseAdmissionResult) -> String {
        switch denial {
        case .deniedCapacity(let resource, let cap, let active, _):
            return "Waiting for lease '\(resource)' (\(active)/\(cap) in use)"
        case .deniedMemoryPressure(let resource, let mem):
            return "Deferred '\(resource)' due to RAM pressure (\(mem.pressureLevel.rawValue), \(mem.availableGB) GB free)"
        case .deniedHardwareGate(let resource, let eval):
            return "Deferred '\(resource)' by hardware gate (\(eval.dominantStatus))"
        case .invalid(let msg):
            return msg
        case .acquired:
            return ""
        }
    }

    private func load() {
        guard let fileURL else { return }
        do {
            guard let saved = try PrivateFile.read([GoalRecord].self, from: fileURL) else { return }
            goals = saved
        } catch {
            Log.write("goals: could not read state: \(error.localizedDescription)")
        }
    }

    func tripGoalForPhase2(
        goalIndex gIdx: Int,
        milestoneIndex mIdx: Int?,
        newStatus: GoalStatus,
        reason: CircuitBreakerTripReason,
        detail: String
    ) {
        tripGoal(goalIndex: gIdx, milestoneIndex: mIdx, newStatus: newStatus, reason: reason, detail: detail)
    }

    func releaseMilestoneLeasesForPhase2(goalIndex gIdx: Int, milestoneIndex mIdx: Int) {
        releaseMilestoneLeases(goalIndex: gIdx, milestoneIndex: mIdx)
    }

    var goalsRevisionToken: String {
        snapshotPayload()["revision"] as? String ?? ""
    }

    var decisionsRevisionToken: String {
        decisionsSnapshotPayload()["revision"] as? String ?? ""
    }

    func persist() {
        NotificationCenter.default.post(name: .cantripHomeSectionsDidChange, object: nil)
        guard let fileURL else { return }
        do {
            try PrivateFile.write(goals, to: fileURL)
        } catch {
            Log.write("goals: could not write state: \(error.localizedDescription)")
        }
    }
}
