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
    // Phase-2 forward-compatibility slots
    var preMergePolicyRef: String? = nil
    var telemetryBaselineRef: String? = nil
    var pendingDecisionIDs: [String]? = nil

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
    var revision: String? = nil
    var unchanged: Bool? = nil
    var released: Bool? = nil
}

struct CantripLeasesSnapshot: Equatable, Sendable {
    let leases: [CantripResourceLease]
    let definitions: [CantripResourceDefinition]
    let memory: CantripResourceMemoryStatus?
    let revision: String?
}
