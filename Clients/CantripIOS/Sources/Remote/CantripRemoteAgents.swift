import Foundation

// MARK: - Specialist Agent & Shared Rule Wire Models (Pure Foundation, UI-Free)

enum CantripAgentNotificationTarget: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
    case familiar
    case cantrip
    case both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .familiar: return "Familiar"
        case .cantrip: return "Cantrip"
        case .both: return "Both"
        }
    }

    var detail: String {
        switch self {
        case .familiar: return "Push only to Familiar (avoids double pushes)"
        case .cantrip: return "Push only to Cantrip Agent"
        case .both: return "Push to both Familiar and Cantrip"
        }
    }
}

enum CantripAgentRuleKind: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
    case guidance
    case guardrail

    var id: String { rawValue }

    var title: String {
        switch self {
        case .guidance: return "Guidance"
        case .guardrail: return "Guardrail"
        }
    }

    var subtitle: String {
        switch self {
        case .guidance: return "Soft · prompt-injected every turn"
        case .guardrail: return "Hard · enforced by AgentPolicy gate"
        }
    }
}

struct CantripAgentGuardrailSpec: Codable, Equatable, Hashable, Sendable {
    enum Preset: String, Codable, CaseIterable, Equatable, Hashable, Sendable, Identifiable {
        case approvalBeforeSpending
        case approvalBeforeBooking
        case approvalBeforeMessaging
        case readOnlyMCP
        case noShell
        case noFileWrites
        case noExternalNetwork
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .approvalBeforeSpending: return "Approval before spending"
            case .approvalBeforeBooking: return "Approval before booking"
            case .approvalBeforeMessaging: return "Approval before messaging"
            case .readOnlyMCP: return "Read-only MCP tools"
            case .noShell: return "No shell commands"
            case .noFileWrites: return "No file writes"
            case .noExternalNetwork: return "No external network"
            case .custom: return "Custom policy rule"
            }
        }
    }

    var preset: Preset
    var mcpServers: [String]? = nil
    var effect: String? = nil
    var commands: [String]? = nil
    var mcp: [String]? = nil
    var verbs: [String]? = nil
    var tools: [String]? = nil
    var kinds: [String]? = nil
    var askEveryTime: Bool? = nil
}

struct CantripAgentRuleLink: Codable, Equatable, Hashable, Sendable {
    var ruleID: String
    var paused: Bool

    init(ruleID: String, paused: Bool = false) {
        self.ruleID = ruleID
        self.paused = paused
    }
}

struct CantripAgentCustomRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var instruction: String
    var kind: CantripAgentRuleKind
    var category: String
    var enabled: Bool
    var guardrailSpec: CantripAgentGuardrailSpec?
    var origin: String?
    var createdAt: String?
    var updatedAt: String?

    init(
        id: String = UUID().uuidString,
        instruction: String,
        kind: CantripAgentRuleKind = .guidance,
        category: String = "general",
        enabled: Bool = true,
        guardrailSpec: CantripAgentGuardrailSpec? = nil,
        origin: String? = "user",
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.id = id
        self.instruction = instruction
        self.kind = kind
        self.category = category
        self.enabled = enabled
        self.guardrailSpec = guardrailSpec
        self.origin = origin
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct CantripSharedRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var instruction: String
    var kind: CantripAgentRuleKind
    var category: String
    var enabled: Bool
    var autoAttachToNewAgents: Bool
    var guardrailSpec: CantripAgentGuardrailSpec?
    var createdAt: String?
    var updatedAt: String?
    var linkedAgentIDs: [String]?
    var activeAgentCount: Int?
    var pausedAgentIDs: [String]?

    var linkedCount: Int { linkedAgentIDs?.count ?? 0 }

    var categoryDisplayTitle: String {
        let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "General" }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
    }
}

struct CantripResolvedAgentRule: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var source: String // "shared" | "custom"
    var sharedRuleID: String?
    var title: String
    var instruction: String
    var kind: CantripAgentRuleKind
    var category: String
    var guardrailSpec: CantripAgentGuardrailSpec?
    var globallyEnabled: Bool
    var locallyPaused: Bool
    var effectivelyActive: Bool
    var syncedAgentCount: Int
    var origin: String?

    var isShared: Bool { source == "shared" }

    var categoryDisplayTitle: String {
        let trimmed = category.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "General" }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst().lowercased()
    }
}

struct CantripSpecialistAgent: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var isFamiliarBot: Bool? = nil
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    var expertise: String
    var sharedRuleLinks: [CantripAgentRuleLink]
    var customRules: [CantripAgentCustomRule]
    var allowedMCPServers: [String]
    var ownedSpaceIDs: [String]
    var ownedTaskIDs: [String]
    var collaborateWithAgents: Bool
    var allowedCollaborators: [String]
    var showInCantrip: Bool
    var canAccessCodingProjects: Bool
    var modelTier: String
    var privacyMode: String
    var notificationTarget: CantripAgentNotificationTarget
    var lastActivityAt: String?
    var createdAt: String?
    var updatedAt: String?
    var activeRuleCount: Int?
    var totalRuleCount: Int?
    var resolvedRules: [CantripResolvedAgentRule]?
    var isStreaming: Bool?
    var pendingInputCount: Int?
    var status: String?
    var mascotID: String? = nil
    var connectPermissions: [String: String]? = nil

    var effectiveActiveRuleCount: Int {
        if let activeRuleCount { return activeRuleCount }
        return sharedRuleLinks.filter { !$0.paused }.count + customRules.filter(\.enabled).count
    }

    var effectiveTotalRuleCount: Int {
        totalRuleCount ?? (sharedRuleLinks.count + customRules.count)
    }

    var isActiveNow: Bool {
        isStreaming == true || (pendingInputCount ?? 0) > 0
    }

    var lastActivityDate: Date? {
        CantripAgentDates.parse(lastActivityAt ?? updatedAt ?? createdAt)
    }

    /// Short compact pill label for iPhone agent switcher (e.g. "Travel Planner" -> "Travel").
    var shortPillLabel: String {
        let first = name.split(separator: " ").first.map(String.init) ?? name
        return first.count > 12 ? String(first.prefix(11)) + "…" : first
    }
}

struct CantripAgentCommsEvent: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var kind: String // "consult" | "delegate" | "handoff"
    var fromID: String?
    var fromLabel: String
    var toID: String
    var toLabel: String
    var summary: String
    var hopDepth: Int
    var status: String
    var createdAt: String?

    var date: Date? { CantripAgentDates.parse(createdAt) }
}

struct CantripAgentOwnedTaskSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var title: String
    var schedule: String
    var enabled: Bool
    var state: String
}

// MARK: - API Responses & Draft Payloads

struct CantripAgentsListResponse: Decodable {
    var revision: String
    var rulesRevision: String?
    var agents: [CantripSpecialistAgent]
    var sessions: [String: CantripRemoteSession]?
    var availableMCPServers: [String]?
}

struct CantripAgentDetailResponse: Decodable {
    var agent: CantripSpecialistAgent
    var resolvedRules: [CantripResolvedAgentRule]?
    var comms: [CantripAgentCommsEvent]?
    var spaces: [CantripSpaceSummary]?
    var tasks: [CantripAgentOwnedTaskSummary]?
    var session: CantripRemoteSession?
    var availableMCPServers: [String]?
    var agentsRevision: String?
    var rulesRevision: String?
}

struct CantripRulesListResponse: Decodable {
    var revision: String
    var rules: [CantripSharedRule]
    var totalAgents: Int?
    var rule: CantripSharedRule?
    var deleted: Bool?
    var unlinkedAgentCount: Int?
    var agentsRevision: String?
}

struct CantripRulePromoteResponse: Decodable {
    var rule: CantripSharedRule
    var agent: CantripAgentDetailResponse
    var rules: [CantripSharedRule]
    var rulesRevision: String?
    var agentsRevision: String?
}

struct CantripAgentDraft: Codable, Equatable, Sendable {
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    var expertise: String
    var sharedRuleLinks: [CantripAgentRuleLink]
    var customRules: [CantripAgentCustomRule]
    var allowedMCPServers: [String]
    var ownedSpaceIDs: [String]
    var ownedTaskIDs: [String]
    var collaborateWithAgents: Bool
    var allowedCollaborators: [String]
    var showInCantrip: Bool
    var canAccessCodingProjects: Bool
    var modelTier: String
    var privacyMode: String
    var notificationTarget: CantripAgentNotificationTarget
    var mascotID: String? = nil

    static var empty: CantripAgentDraft {
        CantripAgentDraft(
            name: "",
            subtitle: "",
            icon: "sparkles",
            accent: "#4C9DFF",
            expertise: "",
            sharedRuleLinks: [],
            customRules: [],
            allowedMCPServers: [],
            ownedSpaceIDs: [],
            ownedTaskIDs: [],
            collaborateWithAgents: true,
            allowedCollaborators: [],
            showInCantrip: true,
            canAccessCodingProjects: false,
            modelTier: "standard",
            privacyMode: "cloudAllowed",
            notificationTarget: .familiar
        )
    }
}

struct CantripAgentDraftTurn: Codable, Equatable, Identifiable, Sendable {
    var id: String = UUID().uuidString
    var role: String
    var text: String
    var badges: [String] = []

    private enum CodingKeys: String, CodingKey { case role, text }

    init(role: String, text: String, badges: [String] = []) {
        self.role = role
        self.text = text
        self.badges = badges
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        role = try c.decode(String.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
    }
}

struct CantripAgentDraftResponse: Decodable {
    var draft: CantripAgentDraft
    var assistantMessage: String
    var badges: [String]
    var usedBackend: String
}

struct CantripRulePolishResponse: Decodable {
    var instruction: String
    var title: String
    var kind: CantripAgentRuleKind
    var category: String
    var guardrailSpec: CantripAgentGuardrailSpec?
    var summary: String
    var usedBackend: String
}

struct CantripAgentPatchBody: Encodable {
    var name: String? = nil
    var subtitle: String? = nil
    var icon: String? = nil
    var accent: String? = nil
    var expertise: String? = nil
    var sharedRuleLinks: [CantripAgentRuleLink]? = nil
    var customRules: [CantripAgentCustomRule]? = nil
    var allowedMCPServers: [String]? = nil
    var ownedSpaceIDs: [String]? = nil
    var ownedTaskIDs: [String]? = nil
    var collaborateWithAgents: Bool? = nil
    var allowedCollaborators: [String]? = nil
    var showInCantrip: Bool? = nil
    var canAccessCodingProjects: Bool? = nil
    var modelTier: String? = nil
    var privacyMode: String? = nil
    var notificationTarget: CantripAgentNotificationTarget? = nil
    var mascotID: String? = nil
    var connectPermissions: [String: String]? = nil
}

struct CantripRuleUpsertBody: Encodable {
    var title: String? = nil
    var instruction: String? = nil
    var kind: CantripAgentRuleKind? = nil
    var category: String? = nil
    var enabled: Bool? = nil
    var autoAttachToNewAgents: Bool? = nil
    var guardrailSpec: CantripAgentGuardrailSpec? = nil
    var clearGuardrailSpec: Bool? = nil
    var assignedAgentIDs: [String]? = nil
}

// MARK: - Pure Presentation Logic (Tested on macOS & iOS)

enum CantripAgentDates {
    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let basicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    static func parse(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFormatter.date(from: raw) ?? basicFormatter.date(from: raw)
    }

    static func compactRelative(from date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 7 { return "\(days)d" }
        return "\(days / 7)w"
    }
}

/// Pure view-model helpers for the collapsible Agents section across Familiar, Cantrip iOS/Duo, and macOS.
enum CantripAgentsSectionLogic {
    static let filterThreshold = 5
    static let defaultVisibleCap = 4

    static func showsFilterBar(totalCount: Int) -> Bool {
        totalCount > filterThreshold
    }

    static func filtered(_ agents: [CantripSpecialistAgent], query: String) -> [CantripSpecialistAgent] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return agents }
        return agents.filter { agent in
            agent.name.lowercased().contains(q)
                || agent.subtitle.lowercased().contains(q)
                || agent.expertise.lowercased().contains(q)
        }
    }

    static func visibleAgents(
        _ agents: [CantripSpecialistAgent],
        query: String,
        showingAll: Bool,
        cap: Int = defaultVisibleCap
    ) -> (shown: [CantripSpecialistAgent], hiddenCount: Int) {
        let matches = filtered(agents, query: query)
        let isFiltering = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if isFiltering || showingAll || matches.count <= cap {
            return (matches, 0)
        }
        return (Array(matches.prefix(cap)), matches.count - cap)
    }

    static func activeAgents(
        in agents: [CantripSpecialistAgent],
        sessions: [String: CantripRemoteSession]
    ) -> [CantripSpecialistAgent] {
        agents.filter { agent in
            if agent.isActiveNow { return true }
            if let s = sessions[agent.id] {
                return s.isStreaming || (s.pendingInputCount ?? 0) > 0
            }
            return false
        }
    }
}
