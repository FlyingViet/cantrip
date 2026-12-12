import Foundation

struct CantripGoalBudget: Decodable, Equatable, Sendable {
    let maxIterations: Int
    let maxWallMinutes: Int
    let maxConsecutiveSameError: Int
}

struct CantripGoalPredicateResult: Decodable, Equatable, Sendable {
    let predicateID: String
    let passed: Bool
    let summary: String
    var observedValue: String? = nil
    var errorFingerprint: String? = nil
    let checkedAt: Double
}

struct CantripGoalMilestone: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let summary: String
    let dependsOn: [String]
    let status: String
    let requiredLeases: [String]
    let activeLeaseIDs: [String]
    var waitingReason: String? = nil
    var iterations: Int = 0
    var consecutiveSameErrorCount: Int = 0
    var lastErrorFingerprint: String? = nil
    var lastErrorSummary: String? = nil
    var lastPredicateResults: [CantripGoalPredicateResult]? = nil
    // Phase-2 forward-compatibility slots
    var preMergeGateID: String? = nil
    var telemetrySnapshotRef: String? = nil
    var decisionItemID: String? = nil
}

struct CantripGoalTelemetryCollector: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    var unit: String? = nil
    let direction: String
    let tolerancePercent: Double
    let onRegression: String
    var fieldPath: String? = nil
}

struct CantripGoalTelemetrySample: Decodable, Equatable, Identifiable, Sendable {
    var id: String { collectorID }
    let collectorID: String
    let label: String
    var unit: String? = nil
    let direction: String
    let value: Double
    var baselineValue: Double? = nil
    var previousValue: Double? = nil
    var deltaPercent: Double? = nil
    let regressed: Bool
    var reason: String? = nil
}

struct CantripGoalTelemetrySnapshot: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    var milestoneID: String? = nil
    var commitSHA: String? = nil
    let capturedAt: Double
    let samples: [CantripGoalTelemetrySample]
    let hasRegression: Bool
    let summary: String
}

struct CantripGoalDecisionOption: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    var detail: String? = nil
    var recommended: Bool? = nil
}

struct CantripGoalDecision: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let goalID: String
    let goalTitle: String
    let milestoneID: String
    let title: String
    let contextSummary: String
    let options: [CantripGoalDecisionOption]
    var recommendedOptionID: String? = nil
    let riskLevel: String
    var allowTimeoutDefault: Bool = false
    var timeoutMinutes: Int? = nil
    var expiresAt: Double? = nil
    let status: String
    var selectedOptionID: String? = nil
    var selectedBy: String? = nil
    let createdAt: Double
    var resolvedAt: Double? = nil

    var isPending: Bool { status == "pending" }
    var canAutoDefault: Bool { riskLevel == "low" && allowTimeoutDefault && expiresAt != nil }
}

struct CantripDecisionsResponse: Decodable, Equatable, Sendable {
    var decisions: [CantripGoalDecision]? = nil
    var decision: CantripGoalDecision? = nil
    var revision: String? = nil
    var unchanged: Bool? = nil
}

struct CantripDecisionsSnapshot: Equatable, Sendable {
    let decisions: [CantripGoalDecision]
    let revision: String?
}

struct CantripGoal: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    var schemaVersion: Int? = nil
    let title: String
    let summary: String
    let status: String
    let milestones: [CantripGoalMilestone]
    let budget: CantripGoalBudget
    let iterations: Int
    let consecutiveSameErrorCount: Int
    let passedCount: Int
    let totalMilestones: Int
    var lastErrorFingerprint: String? = nil
    var tripReason: String? = nil
    var tripDetail: String? = nil
    let createdAt: Double
    let updatedAt: Double
    var startedAt: Double? = nil
    var finishedAt: Double? = nil
    // Phase-2 fields (optional for backwards compatibility with Phase-1 servers)
    var preMergePolicyRef: String? = nil
    var telemetryBaselineRef: String? = nil
    var pendingDecisionIDs: [String]? = nil
    var telemetryCollectors: [CantripGoalTelemetryCollector]? = nil
    var telemetrySnapshots: [CantripGoalTelemetrySnapshot]? = nil
    var decisions: [CantripGoalDecision]? = nil

    var latestTelemetrySnapshot: CantripGoalTelemetrySnapshot? {
        telemetrySnapshots?.last
    }

    var pendingDecisionsCount: Int {
        if let decisions {
            return decisions.filter(\.isPending).count
        }
        return pendingDecisionIDs?.count ?? 0
    }

    var isTerminal: Bool {
        status == "completed" || status == "failed" || status == "cancelled"
    }

    var canPause: Bool {
        status == "active"
    }

    var canResume: Bool {
        status == "paused" || status == "blocked"
    }

    var progressFraction: Double {
        guard totalMilestones > 0 else { return 0 }
        return min(1, max(0, Double(passedCount) / Double(totalMilestones)))
    }
}

struct CantripGoalsResponse: Decodable, Equatable, Sendable {
    var goals: [CantripGoal]? = nil
    var goal: CantripGoal? = nil
    var revision: String? = nil
    var unchanged: Bool? = nil
}

struct CantripGoalsSnapshot: Equatable, Sendable {
    let goals: [CantripGoal]
    let revision: String?
}

struct CantripResourceMemoryStatus: Decodable, Equatable, Sendable {
    let pressureLevel: String
    let availableGB: Double
    let minFreeGB: Double
    let admitsBuildSlot: Bool
}

struct CantripResourceDefinition: Decodable, Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let capacity: Int
    let defaultTTLSeconds: Int
    let requiresMemoryAdmission: Bool
    let minFreeMemoryGB: Double
}

struct CantripResourceLease: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let resource: String
    let ownerLabel: String
    var ownerTabID: String? = nil
    var ownerGoalID: String? = nil
    var ownerMilestoneID: String? = nil
    var ownerPID: Int? = nil
    let acquiredAt: Double
    let expiresAt: Double
    let ttlSeconds: Int
}

struct CantripLeasesResponse: Decodable, Equatable, Sendable {
    var leases: [CantripResourceLease]? = nil
    var definitions: [CantripResourceDefinition]? = nil
    var memory: CantripResourceMemoryStatus? = nil
    var hardwareGates: [CantripHardwareGateEvaluation]? = nil
    var revision: String? = nil
    var unchanged: Bool? = nil
    var released: Bool? = nil
}

struct CantripHardwareCheckResult: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let kind: String
    let label: String
    let state: String
    let detail: String
}

struct CantripHardwareGateEvaluation: Decodable, Equatable, Identifiable, Sendable {
    var id: String { resource }
    let resource: String
    let dominantStatus: String
    let admits: Bool
    let checks: [CantripHardwareCheckResult]
    let evaluatedAt: TimeInterval?
}

struct CantripLeasesSnapshot: Equatable, Sendable {
    let leases: [CantripResourceLease]
    let definitions: [CantripResourceDefinition]
    let memory: CantripResourceMemoryStatus?
    let hardwareGates: [CantripHardwareGateEvaluation]
    let revision: String?
}
