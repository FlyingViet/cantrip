import Foundation

enum DecisionRiskLevel: String, Codable, Equatable, Sendable {
    case low
    case medium
    case high
}

enum DecisionStatus: String, Codable, Equatable, Sendable {
    case pending
    case resolved
    case timedOutDefault
    case cancelled

    var isPending: Bool { self == .pending }
}

struct GoalDecisionOption: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var label: String
    var detail: String?
    var recommended: Bool

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id,
            "label": label,
            "recommended": recommended,
        ]
        if let detail { obj["detail"] = detail }
        return obj
    }
}

/// Async 1-tap human-in-the-loop decision attached to a Goal milestone.
/// Pauses ONLY the linked milestone and its DAG dependents while unblocked sibling milestones
/// continue executing in parallel.
struct GoalDecisionItem: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let goalID: UUID
    var goalTitle: String
    let milestoneID: String
    var title: String
    var contextSummary: String
    var options: [GoalDecisionOption]
    var recommendedOptionID: String?
    var riskLevel: DecisionRiskLevel
    /// Strictly opt-in for low-risk non-destructive choices only (never spending, booking,
    /// outbound messaging, deletes, or prod/deploy mutations).
    var allowTimeoutDefault: Bool
    var timeoutMinutes: Int?
    var expiresAt: Date?
    var status: DecisionStatus
    var selectedOptionID: String?
    var selectedBy: String?
    let createdAt: Date
    var resolvedAt: Date?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "goalID": goalID.uuidString,
            "goalTitle": goalTitle,
            "milestoneID": milestoneID,
            "title": title,
            "contextSummary": contextSummary,
            "options": options.map(\.json),
            "riskLevel": riskLevel.rawValue,
            "allowTimeoutDefault": allowTimeoutDefault,
            "status": status.rawValue,
            "createdAt": createdAt.timeIntervalSince1970,
        ]
        if let recommendedOptionID { obj["recommendedOptionID"] = recommendedOptionID }
        if let timeoutMinutes { obj["timeoutMinutes"] = timeoutMinutes }
        if let expiresAt { obj["expiresAt"] = expiresAt.timeIntervalSince1970 }
        if let selectedOptionID { obj["selectedOptionID"] = selectedOptionID }
        if let selectedBy { obj["selectedBy"] = selectedBy }
        if let resolvedAt { obj["resolvedAt"] = resolvedAt.timeIntervalSince1970 }
        return obj
    }

    /// Compact representation sent to Apple Watch over `/api/v1/watch/decisions`.
    var watchJSON: [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "goalTitle": goalTitle,
            "title": title,
            "contextSummary": String(contextSummary.prefix(180)),
            "options": options.map { ["id": $0.id, "label": $0.label, "recommended": $0.recommended] as [String: Any] },
            "riskLevel": riskLevel.rawValue,
        ]
        if let recommendedOptionID { obj["recommendedOptionID"] = recommendedOptionID }
        return obj
    }
}

struct GoalDecisionProposal: Decodable {
    let goalID: UUID?
    let milestoneID: String
    let title: String
    var contextSummary: String?
    let options: [GoalDecisionOption]
    var recommendedOptionID: String?
    var riskLevel: DecisionRiskLevel?
    var allowTimeoutDefault: Bool?
    var timeoutMinutes: Int?
}

/// Validates safety boundaries for Non-Blocking Decision Queue items so opt-in timeout defaults
/// can NEVER auto-approve irreversible, financial, outbound-messaging, or production actions.
enum GoalDecisionPolicy {
    static let minimumOptions = 2
    static let maximumOptions = 4
    static let minimumTimeoutMinutes = 5
    static let maximumTimeoutMinutes = 1_440

    private static let highRiskKeywords: [String] = [
        "spend", "pay", "payment", "purchase", "buy", "charge", "invoice", "transfer", "wire",
        "book", "booking", "reserve", "reservation", "flight", "hotel",
        "send email", "send message", "sms", "text message", "post publicly", "tweet", "publish",
        "delete", "erase", "wipe", "drop table", "rm -rf", "force push", "force-push",
        "deploy", "production", "prod", "release", "rollback prod", "revoke", "rotate token",
    ]

    static func containsSensitiveAction(title: String, context: String, options: [GoalDecisionOption]) -> String? {
        let combined = ([title, context] + options.flatMap { [$0.label, $0.detail ?? ""] })
            .joined(separator: " ")
            .lowercased()
        for keyword in highRiskKeywords where combined.contains(keyword) {
            return keyword
        }
        return nil
    }

    static func validate(
        proposal: GoalDecisionProposal,
        goalID: UUID,
        goalTitle: String,
        now: Date
    ) throws -> GoalDecisionItem {
        let cleanTitle = proposal.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.count <= 120 else {
            throw CantripHomeError(400, "Decision title must be between 1 and 120 characters.")
        }
        let cleanContext = (proposal.contextSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanContext.count <= 500 else {
            throw CantripHomeError(400, "Decision contextSummary must be 500 characters or fewer.")
        }
        guard (minimumOptions...maximumOptions).contains(proposal.options.count) else {
            throw CantripHomeError(400, "A decision requires between \(minimumOptions) and \(maximumOptions) options.")
        }
        var seenIDs = Set<String>()
        var options: [GoalDecisionOption] = []
        for raw in proposal.options {
            let optID = raw.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let optLabel = raw.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !optID.isEmpty, optID.count <= 48, seenIDs.insert(optID).inserted else {
                throw CantripHomeError(400, "Each decision option needs a unique id (1-48 chars).")
            }
            guard !optLabel.isEmpty, optLabel.count <= 60 else {
                throw CantripHomeError(400, "Each decision option needs a concise label (1-60 chars).")
            }
            let detail = raw.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let detail, detail.count > 200 {
                throw CantripHomeError(400, "Decision option detail must be 200 characters or fewer.")
            }
            options.append(GoalDecisionOption(id: optID, label: optLabel, detail: detail, recommended: raw.recommended))
        }

        let recommendedID = proposal.recommendedOptionID ?? options.first(where: \.recommended)?.id
        if let recommendedID {
            guard seenIDs.contains(recommendedID) else {
                throw CantripHomeError(400, "recommendedOptionID '\(recommendedID)' does not match any option.")
            }
            options = options.map {
                GoalDecisionOption(id: $0.id, label: $0.label, detail: $0.detail, recommended: $0.id == recommendedID)
            }
        }

        let risk = proposal.riskLevel ?? .medium
        let wantsTimeoutDefault = proposal.allowTimeoutDefault == true
        var validatedTimeout: Int? = nil
        var expiresAt: Date? = nil

        if wantsTimeoutDefault {
            guard risk == .low else {
                throw CantripHomeError(403, "Timeout auto-default is permitted only for low-risk non-destructive decisions.")
            }
            guard recommendedID != nil else {
                throw CantripHomeError(400, "allowTimeoutDefault requires a recommendedOptionID.")
            }
            if let matched = containsSensitiveAction(title: cleanTitle, context: cleanContext, options: options) {
                throw CantripHomeError(403, "Timeout auto-default refused for sensitive action ('\(matched)'); explicit human approval is required.")
            }
            let mins = min(max(proposal.timeoutMinutes ?? 60, minimumTimeoutMinutes), maximumTimeoutMinutes)
            validatedTimeout = mins
            expiresAt = now.addingTimeInterval(TimeInterval(mins * 60))
        }

        return GoalDecisionItem(
            id: UUID(),
            goalID: goalID,
            goalTitle: goalTitle,
            milestoneID: proposal.milestoneID,
            title: cleanTitle,
            contextSummary: cleanContext,
            options: options,
            recommendedOptionID: recommendedID,
            riskLevel: risk,
            allowTimeoutDefault: wantsTimeoutDefault,
            timeoutMinutes: validatedTimeout,
            expiresAt: expiresAt,
            status: .pending,
            selectedOptionID: nil,
            selectedBy: nil,
            createdAt: now,
            resolvedAt: nil
        )
    }

    /// Re-verifies safety at timeout tick time before ever applying an automatic timeout default.
    static func mayApplyTimeoutDefault(_ item: GoalDecisionItem, at date: Date) -> String? {
        guard item.status == .pending,
              item.allowTimeoutDefault,
              item.riskLevel == .low,
              let expiresAt = item.expiresAt,
              date >= expiresAt,
              let rec = item.recommendedOptionID,
              item.options.contains(where: { $0.id == rec }),
              containsSensitiveAction(title: item.title, context: item.contextSummary, options: item.options) == nil
        else { return nil }
        return rec
    }
}
