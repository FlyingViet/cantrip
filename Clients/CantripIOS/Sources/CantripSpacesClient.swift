import Foundation

// Shared client models and CantripRemoteAPI / CantripRemoteModel calls for Home Spaces
// (/api/v1/home/spaces) and Proactive Suggestions (/api/v1/home/suggestions).

// MARK: - JSON helper

indirect enum CantripAnyJSON: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case null
    case array([CantripAnyJSON])
    case object([String: CantripAnyJSON])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let v = try? c.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? c.decode(Double.self) {
            self = .number(v)
        } else if let v = try? c.decode(String.self) {
            self = .string(v)
        } else if let v = try? c.decode([CantripAnyJSON].self) {
            self = .array(v)
        } else if let v = try? c.decode([String: CantripAnyJSON].self) {
            self = .object(v)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }

    init(any: Any) {
        switch any {
        case let n as NSNumber:
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(a.map(CantripAnyJSON.init(any:)))
        case let o as [String: Any]: self = .object(o.mapValues(CantripAnyJSON.init(any:)))
        default: self = .null
        }
    }

    var any: Any {
        switch self {
        case .string(let v): return v
        case .number(let v): return v
        case .bool(let v): return v
        case .null: return NSNull()
        case .array(let v): return v.map(\.any)
        case .object(let v): return v.mapValues(\.any)
        }
    }
}

// MARK: - Spaces Models

struct CantripSpaceSummary: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var subtitle: String?
    var icon: String?
    var accent: String?
    var pinned: Bool
    var isPrivate: Bool
    var sources: [String]
    var actionCount: Int
    var bundleRevision: String
    var stateRevision: String
    var liveMetricValue: String? = nil
    var liveMetricLabel: String? = nil
    var liveBadge: String? = nil
    var liveDelta: String? = nil
    var createdAt: Date?
    var updatedAt: Date?
    var refreshedAt: Date?
    var refreshing: Bool
    var problems: [String]

    private enum Keys: String, CodingKey {
        case id, name, subtitle, icon, accent, pinned, isPrivate = "private", sources, actionCount
        case bundleRevision, stateRevision, liveMetricValue, liveMetricLabel, liveBadge, liveDelta
        case createdAt, updatedAt, refreshedAt, refreshing, problems
    }

    init(id: String, name: String, subtitle: String? = nil, icon: String? = nil, accent: String? = nil,
         pinned: Bool = true, isPrivate: Bool = false, sources: [String] = [], actionCount: Int = 0,
         bundleRevision: String = "", stateRevision: String = "",
         liveMetricValue: String? = nil, liveMetricLabel: String? = nil, liveBadge: String? = nil, liveDelta: String? = nil,
         createdAt: Date? = nil,
         updatedAt: Date? = nil, refreshedAt: Date? = nil, refreshing: Bool = false, problems: [String] = []) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.icon = icon
        self.accent = accent
        self.pinned = pinned
        self.isPrivate = isPrivate
        self.sources = sources
        self.actionCount = actionCount
        self.bundleRevision = bundleRevision
        self.stateRevision = stateRevision
        self.liveMetricValue = liveMetricValue
        self.liveMetricLabel = liveMetricLabel
        self.liveBadge = liveBadge
        self.liveDelta = liveDelta
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.refreshedAt = refreshedAt
        self.refreshing = refreshing
        self.problems = problems
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? "Space"
        subtitle = (try? c.decodeIfPresent(String.self, forKey: .subtitle)) ?? nil
        icon = (try? c.decodeIfPresent(String.self, forKey: .icon)) ?? nil
        accent = (try? c.decodeIfPresent(String.self, forKey: .accent)) ?? nil
        pinned = (try? c.decodeIfPresent(Bool.self, forKey: .pinned)) ?? false
        isPrivate = (try? c.decodeIfPresent(Bool.self, forKey: .isPrivate)) ?? false
        sources = (try? c.decodeIfPresent([String].self, forKey: .sources)) ?? []
        actionCount = (try? c.decodeIfPresent(Int.self, forKey: .actionCount)) ?? 0
        bundleRevision = (try? c.decodeIfPresent(String.self, forKey: .bundleRevision)) ?? ""
        stateRevision = (try? c.decodeIfPresent(String.self, forKey: .stateRevision)) ?? ""
        liveMetricValue = (try? c.decodeIfPresent(String.self, forKey: .liveMetricValue)) ?? nil
        liveMetricLabel = (try? c.decodeIfPresent(String.self, forKey: .liveMetricLabel)) ?? nil
        liveBadge = (try? c.decodeIfPresent(String.self, forKey: .liveBadge)) ?? nil
        liveDelta = (try? c.decodeIfPresent(String.self, forKey: .liveDelta)) ?? nil
        createdAt = Self.decodeDate(c, .createdAt)
        updatedAt = Self.decodeDate(c, .updatedAt)
        refreshedAt = Self.decodeDate(c, .refreshedAt)
        refreshing = (try? c.decodeIfPresent(Bool.self, forKey: .refreshing)) ?? false
        problems = (try? c.decodeIfPresent([String].self, forKey: .problems)) ?? []
    }

    static func decodeDate<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let text = try? c.decodeIfPresent(String.self, forKey: key) {
            return CantripCardProgress.date(text)
        }
        guard let seconds = try? c.decodeIfPresent(Double.self, forKey: key), seconds.isFinite else { return nil }
        return seconds > 1_200_000_000 ? Date(timeIntervalSince1970: seconds) : Date(timeIntervalSinceReferenceDate: seconds)
    }

    var symbol: String {
        if let icon, CantripCardStyle.symbolExists(icon) { return icon }
        return "sparkles.rectangle.stack"
    }

    /// Its subtitle, else when it was last refreshed/updated ("Updated 5 minutes ago").
    var detailLine: String? {
        if let subtitle, !subtitle.isEmpty { return subtitle }
        guard let date = refreshedAt ?? updatedAt else { return nil }
        return "Updated \(date.formatted(.relative(presentation: .named)))"
    }

    var spokenLabel: String {
        var parts = [name]
        if pinned { parts.append("Pinned") }
        if isPrivate { parts.append("Private") }
        if let detailLine { parts.append(detailLine) }
        if refreshing { parts.append("Refreshing") }
        if !problems.isEmpty { parts.append(problems.count == 1 ? "1 problem" : "\(problems.count) problems") }
        return parts.joined(separator: ", ")
    }

    /// Detects Cantrip's Space confirmation lines ("Space ready: **Name**" / "Space updated: **Name**")
    /// and matches them to live Spaces so chat replies show one-tap Launch cards.
    static func mentioned(in messageText: String, spaces: [CantripSpaceSummary]) -> [CantripSpaceSummary] {
        let lower = messageText.lowercased()
        guard lower.contains("space ready:") || lower.contains("space updated:") else { return [] }
        return spaces.filter { space in
            messageText.localizedCaseInsensitiveContains("**\(space.name)**")
        }
    }
}

struct CantripSpaceBundle: Decodable, Equatable, Sendable {
    var html: String
    var css: String
    var js: String
    var revision: String
}

struct CantripSpaceAction: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: String
    var label: String
    var symbol: String?
    var style: String?
    var confirmTitle: String
    var confirmMessage: String?
}

struct CantripSpaceDetail: Decodable, Equatable, Sendable {
    var space: CantripSpaceSummary
    var bundle: CantripSpaceBundle
    var state: [String: CantripAnyJSON]
    var stateRevision: String
    var data: [String: CantripAnyJSON]
    var actions: [CantripSpaceAction]
    var refreshAfter: Int

    private enum Keys: String, CodingKey {
        case space, bundle, state, stateRevision, data, actions, refreshAfter
    }

    init(space: CantripSpaceSummary, bundle: CantripSpaceBundle, state: [String: CantripAnyJSON] = [:],
         stateRevision: String = "", data: [String: CantripAnyJSON] = [:],
         actions: [CantripSpaceAction] = [], refreshAfter: Int = 15) {
        self.space = space
        self.bundle = bundle
        self.state = state
        self.stateRevision = stateRevision
        self.data = data
        self.actions = actions
        self.refreshAfter = refreshAfter
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        space = try c.decode(CantripSpaceSummary.self, forKey: .space)
        bundle = try c.decode(CantripSpaceBundle.self, forKey: .bundle)
        state = (try? c.decodeIfPresent([String: CantripAnyJSON].self, forKey: .state)) ?? [:]
        stateRevision = (try? c.decodeIfPresent(String.self, forKey: .stateRevision)) ?? space.stateRevision
        let rawData = (try? c.decodeIfPresent([String: CantripAnyJSON].self, forKey: .data)) ?? [:]
        data = Self.hydrateData(rawData)
        actions = (try? c.decodeIfPresent([CantripSpaceAction].self, forKey: .actions)) ?? []
        refreshAfter = max(5, (try? c.decodeIfPresent(Int.self, forKey: .refreshAfter)) ?? 15)
    }

    /// Hydrates compact single-object source entries where the host omitted `"rows"` because it
    /// was identical to `[root]`, so Space scripts always see `{rows, root, fetchedAt, error}`.
    static func hydrateData(_ data: [String: CantripAnyJSON]) -> [String: CantripAnyJSON] {
        var result: [String: CantripAnyJSON] = [:]
        result.reserveCapacity(data.count)
        for (name, value) in data {
            guard case .object(var entry) = value else {
                result[name] = value
                continue
            }
            if entry["rows"] == nil, case .object = entry["root"] {
                entry["rows"] = .array([entry["root"]!])
            }
            result[name] = .object(entry)
        }
        return result
    }

    /// True when opening this Space should kick off an immediate background data-only refresh
    /// (stale-while-revalidate) so cached data renders instantly while fresh tool telemetry arrives.
    func needsImmediateRevalidate(now: Date = Date(), staleAfter: TimeInterval = 5) -> Bool {
        if space.refreshing { return true }
        guard space.sources.contains("tool"), space.problems.isEmpty else { return false }
        guard let refreshedAt = space.refreshedAt else { return true }
        return now.timeIntervalSince(refreshedAt) >= staleAfter
    }
}

/// Wire response for `GET /api/v1/home/spaces/<id>` and `POST /api/v1/home/spaces/<id>/refresh`.
/// When the client sent a matching `X-Cantrip-Bundle-Revision`, the host omits `bundle` and sets
/// `bundleUnchanged: true`; `resolve(preserving:)` merges it with the client's cached bundle.
struct CantripSpaceDetailResponse: Decodable {
    var space: CantripSpaceSummary
    var bundle: CantripSpaceBundle?
    var bundleUnchanged: Bool?
    var bundleRevision: String?
    var state: [String: CantripAnyJSON]?
    var stateRevision: String?
    var data: [String: CantripAnyJSON]?
    var actions: [CantripSpaceAction]?
    var refreshAfter: Int?

    func resolve(preserving existingBundle: CantripSpaceBundle?) throws -> CantripSpaceDetail {
        let resolvedBundle: CantripSpaceBundle
        if let bundle {
            resolvedBundle = bundle
        } else if let existingBundle,
                  !existingBundle.revision.isEmpty,
                  (bundleUnchanged == true
                   || bundleRevision?.caseInsensitiveCompare(existingBundle.revision) == .orderedSame
                   || space.bundleRevision.caseInsensitiveCompare(existingBundle.revision) == .orderedSame) {
            resolvedBundle = existingBundle
        } else {
            throw CantripRemoteError.invalidResponse
        }
        return CantripSpaceDetail(
            space: space,
            bundle: resolvedBundle,
            state: state ?? [:],
            stateRevision: stateRevision ?? space.stateRevision,
            data: CantripSpaceDetail.hydrateData(data ?? [:]),
            actions: actions ?? [],
            refreshAfter: max(5, refreshAfter ?? 15)
        )
    }
}

struct CantripSpacesSnapshot: Equatable, Sendable {
    var spaces: [CantripSpaceSummary]
    var revision: String
    var supportsActions: Bool
    /// How many tabs may publish Spaces; nil from Macs without that permission.
    var publisherCount: Int? = nil
}

struct CantripSpaceStateResponse: Decodable, Equatable, Sendable {
    var state: [String: CantripAnyJSON]
    var stateRevision: String
}

struct CantripSpaceActionResult: Decodable, Equatable, Sendable {
    var result: String
    var url: String?
    var taskID: String?
    var message: String?
}

private struct CantripSpacesListResponse: Decodable {
    var unchanged: Bool?
    var revision: String
    var spaces: [CantripLossy<CantripSpaceSummary>]?
    var supportsSpaceActions: Bool?
    var publisherCount: Int?
}

// MARK: - Proactive Suggestions Models

struct CantripSuggestionAction: Decodable, Equatable, Sendable {
    var kind: String
    var label: String
    var prompt: String?
    var spaceID: String?
    var taskID: String?
    var url: String?
}

struct CantripSuggestion: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var topicKey: String
    var category: String
    var title: String
    var summary: String
    var whyNow: String?
    var urgency: String
    var isPrivate: Bool
    var action: CantripSuggestionAction
    var createdAt: Date?
    var updatedAt: Date?
    var expiresAt: Date?

    private enum Keys: String, CodingKey {
        case id, topicKey, category, title, summary, whyNow, urgency, isPrivate = "private"
        case action, createdAt, updatedAt, expiresAt
    }

    init(id: String, topicKey: String, category: String = "idea", title: String, summary: String,
         whyNow: String? = nil, urgency: String = "normal", isPrivate: Bool = false,
         action: CantripSuggestionAction, createdAt: Date? = nil, updatedAt: Date? = nil, expiresAt: Date? = nil) {
        self.id = id
        self.topicKey = topicKey
        self.category = category
        self.title = title
        self.summary = summary
        self.whyNow = whyNow
        self.urgency = urgency
        self.isPrivate = isPrivate
        self.action = action
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.expiresAt = expiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        topicKey = (try? c.decode(String.self, forKey: .topicKey)) ?? id
        category = (try? c.decode(String.self, forKey: .category)) ?? "idea"
        title = (try? c.decode(String.self, forKey: .title)) ?? "Suggestion"
        summary = (try? c.decode(String.self, forKey: .summary)) ?? ""
        whyNow = (try? c.decodeIfPresent(String.self, forKey: .whyNow)) ?? nil
        urgency = (try? c.decode(String.self, forKey: .urgency)) ?? "normal"
        isPrivate = (try? c.decodeIfPresent(Bool.self, forKey: .isPrivate)) ?? false
        action = try c.decode(CantripSuggestionAction.self, forKey: .action)
        createdAt = CantripSpaceSummary.decodeDate(c, .createdAt)
        updatedAt = CantripSpaceSummary.decodeDate(c, .updatedAt)
        expiresAt = CantripSpaceSummary.decodeDate(c, .expiresAt)
    }

    var categorySymbol: String {
        switch category {
        case "schedule": return "calendar.badge.exclamationmark"
        case "finance": return "dollarsign.circle"
        case "travel": return "airplane"
        case "message": return "bubble.left.and.text.bubble.right"
        case "space": return "sparkles.rectangle.stack"
        case "task": return "checklist"
        default: return "lightbulb"
        }
    }

    var isHighUrgency: Bool { urgency == "high" }
}

struct CantripSuggestionConfig: Codable, Equatable, Sendable {
    var enabled: Bool = false
    var intervalMinutes: Int = 60
    var quietHoursStart: Int = 22
    var quietHoursEnd: Int = 8
    var dailyPushLimit: Int = 3
    var focusGoals: [String] = []
    var model: String?
    var lastScoutRunAt: Date?
    var pushesSentToday: Int = 0

    private enum Keys: String, CodingKey {
        case enabled, intervalMinutes, quietHoursStart, quietHoursEnd, dailyPushLimit
        case focusGoals, model, lastScoutRunAt, pushesSentToday
    }

    init(enabled: Bool = false, intervalMinutes: Int = 60, quietHoursStart: Int = 22, quietHoursEnd: Int = 8,
         dailyPushLimit: Int = 3, focusGoals: [String] = [], model: String? = nil,
         lastScoutRunAt: Date? = nil, pushesSentToday: Int = 0) {
        self.enabled = enabled
        self.intervalMinutes = intervalMinutes
        self.quietHoursStart = quietHoursStart
        self.quietHoursEnd = quietHoursEnd
        self.dailyPushLimit = dailyPushLimit
        self.focusGoals = focusGoals
        self.model = model
        self.lastScoutRunAt = lastScoutRunAt
        self.pushesSentToday = pushesSentToday
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        intervalMinutes = (try? c.decodeIfPresent(Int.self, forKey: .intervalMinutes)) ?? 60
        quietHoursStart = (try? c.decodeIfPresent(Int.self, forKey: .quietHoursStart)) ?? 22
        quietHoursEnd = (try? c.decodeIfPresent(Int.self, forKey: .quietHoursEnd)) ?? 8
        dailyPushLimit = (try? c.decodeIfPresent(Int.self, forKey: .dailyPushLimit)) ?? 3
        focusGoals = (try? c.decodeIfPresent([String].self, forKey: .focusGoals)) ?? []
        model = (try? c.decodeIfPresent(String.self, forKey: .model)) ?? nil
        lastScoutRunAt = CantripSpaceSummary.decodeDate(c, .lastScoutRunAt)
        pushesSentToday = (try? c.decodeIfPresent(Int.self, forKey: .pushesSentToday)) ?? 0
    }
}

struct CantripSuppressedTopic: Decodable, Equatable, Identifiable, Sendable {
    var topicKey: String
    var permanent: Bool
    var until: Date?
    var id: String { topicKey }

    private enum Keys: String, CodingKey { case topicKey, permanent, until }

    init(topicKey: String, permanent: Bool, until: Date? = nil) {
        self.topicKey = topicKey
        self.permanent = permanent
        self.until = until
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        topicKey = try c.decode(String.self, forKey: .topicKey)
        permanent = (try? c.decodeIfPresent(Bool.self, forKey: .permanent)) ?? false
        until = CantripSpaceSummary.decodeDate(c, .until)
    }
}

struct CantripSuggestionsSnapshot: Equatable, Sendable {
    var suggestions: [CantripSuggestion]
    var snoozedCount: Int
    var config: CantripSuggestionConfig
    var suppressedTopics: [CantripSuppressedTopic]
    var scoutRunning: Bool
    var revision: String
}

struct CantripSuggestionAcceptResult: Decodable, Equatable, Sendable {
    var result: String
    var message: String?
    var spaceID: String?
    var taskID: String?
    var url: String?
}

private struct CantripSuggestionsListResponse: Decodable {
    var unchanged: Bool?
    var revision: String
    var suggestions: [CantripLossy<CantripSuggestion>]?
    var snoozedCount: Int?
    var config: CantripSuggestionConfig?
    var suppressedTopics: [CantripLossy<CantripSuppressedTopic>]?
    var scoutRunning: Bool?
}

// MARK: - CantripRemoteAPI extensions

extension CantripRemoteAPI {
    static func homeSpacePath(_ id: String, _ rest: String...) throws -> String {
        try (["/api/v1/home/spaces", pathComponent(id)] + rest.map(pathComponent)).joined(separator: "/")
    }

    static func homeSuggestionPath(_ id: String, _ rest: String...) throws -> String {
        try (["/api/v1/home/suggestions", pathComponent(id)] + rest.map(pathComponent)).joined(separator: "/")
    }

    func homeSpaces(ifChangedFrom revision: String?) async throws -> CantripSpacesSnapshot? {
        let response: CantripSpacesListResponse = try await request(
            path: Self.path("/api/v1/home/spaces", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        guard let spaces = response.spaces else { throw CantripRemoteError.invalidResponse }
        return CantripSpacesSnapshot(
            spaces: spaces.compactMap(\.value),
            revision: response.revision,
            supportsActions: response.supportsSpaceActions == true,
            publisherCount: response.publisherCount
        )
    }

    static let compactSpaceDataHeaders = ["X-Cantrip-Space-Data": "compact"]

    static func spaceHeaders(knownBundleRevision: String? = nil, revalidate: Bool = false) -> [String: String] {
        var headers = compactSpaceDataHeaders
        if let revision = knownBundleRevision?.trimmingCharacters(in: .whitespacesAndNewlines), !revision.isEmpty {
            headers["X-Cantrip-Bundle-Revision"] = revision
        }
        if revalidate {
            headers["X-Cantrip-Space-Revalidate"] = "1"
        }
        return headers
    }

    func homeSpace(id: String, knownBundle: CantripSpaceBundle? = nil, revalidate: Bool = false) async throws -> CantripSpaceDetail {
        let response: CantripSpaceDetailResponse = try await request(
            path: try Self.homeSpacePath(id),
            extraHeaders: Self.spaceHeaders(knownBundleRevision: knownBundle?.revision, revalidate: revalidate)
        )
        return try response.resolve(preserving: knownBundle)
    }

    func updateHomeSpaceState(
        id: String,
        patch: [String: CantripAnyJSON]?,
        replace: [String: CantripAnyJSON]?,
        stateRevision: String?
    ) async throws -> CantripSpaceStateResponse {
        var payload: [String: Any] = [:]
        if let patch { payload["patch"] = patch.mapValues(\.any) }
        if let replace { payload["state"] = replace.mapValues(\.any) }
        if let stateRevision, !stateRevision.isEmpty { payload["stateRevision"] = stateRevision }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: try Self.homeSpacePath(id, "state"), method: "POST", body: body)
    }

    func refreshHomeSpace(id: String, knownBundle: CantripSpaceBundle? = nil) async throws -> CantripSpaceDetail {
        let response: CantripSpaceDetailResponse = try await request(
            path: try Self.homeSpacePath(id, "refresh"),
            method: "POST",
            body: Data("{}".utf8),
            extraHeaders: Self.spaceHeaders(knownBundleRevision: knownBundle?.revision)
        )
        return try response.resolve(preserving: knownBundle)
    }

    func pinHomeSpace(id: String, pinned: Bool) async throws -> CantripSpaceSummary {
        try await request(
            path: try Self.homeSpacePath(id, "pin"), method: "POST",
            body: JSONSerialization.data(withJSONObject: ["pinned": pinned])
        )
    }

    func deleteHomeSpace(id: String) async throws {
        struct Response: Decodable { let deleted: Bool }
        let response: Response = try await request(path: try Self.homeSpacePath(id), method: "DELETE")
        guard response.deleted else { throw CantripRemoteError.invalidResponse }
    }

    func runHomeSpaceAction(spaceID: String, actionID: String, input: String?, target: String? = nil) async throws -> CantripSpaceActionResult {
        var payload: [String: Any] = ["confirmed": true]
        if let input, !input.isEmpty { payload["input"] = input }
        if let target, !target.isEmpty { payload["target"] = target }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(
            path: try Self.homeSpacePath(spaceID, "actions", actionID),
            method: "POST",
            body: body
        )
    }

    func homeSuggestions(ifChangedFrom revision: String?) async throws -> CantripSuggestionsSnapshot? {
        let response: CantripSuggestionsListResponse = try await request(
            path: Self.path("/api/v1/home/suggestions", revision: revision)
        )
        if response.unchanged == true {
            guard let revision, response.revision == revision else { throw CantripRemoteError.invalidResponse }
            return nil
        }
        return CantripSuggestionsSnapshot(
            suggestions: (response.suggestions ?? []).compactMap(\.value),
            snoozedCount: response.snoozedCount ?? 0,
            config: response.config ?? CantripSuggestionConfig(),
            suppressedTopics: (response.suppressedTopics ?? []).compactMap(\.value),
            scoutRunning: response.scoutRunning == true,
            revision: response.revision
        )
    }

    func acceptHomeSuggestion(id: String) async throws -> CantripSuggestionAcceptResult {
        try await request(
            path: try Self.homeSuggestionPath(id, "accept"),
            method: "POST",
            body: Data("{}".utf8)
        )
    }

    func dismissHomeSuggestion(id: String, muteTopic: Bool, cooldownDays: Int = 7) async throws -> CantripSuggestionsSnapshot {
        let body = try JSONSerialization.data(withJSONObject: [
            "muteTopic": muteTopic,
            "cooldownDays": cooldownDays,
        ])
        let response: CantripSuggestionsListResponse = try await request(
            path: try Self.homeSuggestionPath(id, "dismiss"),
            method: "POST",
            body: body
        )
        return CantripSuggestionsSnapshot(
            suggestions: (response.suggestions ?? []).compactMap(\.value),
            snoozedCount: response.snoozedCount ?? 0,
            config: response.config ?? CantripSuggestionConfig(),
            suppressedTopics: (response.suppressedTopics ?? []).compactMap(\.value),
            scoutRunning: response.scoutRunning == true,
            revision: response.revision
        )
    }

    func snoozeHomeSuggestion(id: String, hours: Double) async throws -> CantripSuggestionsSnapshot {
        let body = try JSONSerialization.data(withJSONObject: ["hours": hours])
        let response: CantripSuggestionsListResponse = try await request(
            path: try Self.homeSuggestionPath(id, "snooze"),
            method: "POST",
            body: body
        )
        return CantripSuggestionsSnapshot(
            suggestions: (response.suggestions ?? []).compactMap(\.value),
            snoozedCount: response.snoozedCount ?? 0,
            config: response.config ?? CantripSuggestionConfig(),
            suppressedTopics: (response.suppressedTopics ?? []).compactMap(\.value),
            scoutRunning: response.scoutRunning == true,
            revision: response.revision
        )
    }

    func unmuteHomeSuggestionTopic(_ topicKey: String) async throws -> CantripSuggestionsSnapshot {
        let body = try JSONSerialization.data(withJSONObject: ["topicKey": topicKey])
        let response: CantripSuggestionsListResponse = try await request(
            path: "/api/v1/home/suggestions/unmute",
            method: "POST",
            body: body
        )
        return CantripSuggestionsSnapshot(
            suggestions: (response.suggestions ?? []).compactMap(\.value),
            snoozedCount: response.snoozedCount ?? 0,
            config: response.config ?? CantripSuggestionConfig(),
            suppressedTopics: (response.suppressedTopics ?? []).compactMap(\.value),
            scoutRunning: response.scoutRunning == true,
            revision: response.revision
        )
    }

    func updateHomeSuggestionConfig(_ config: CantripSuggestionConfig) async throws -> CantripSuggestionConfig {
        var payload: [String: Any] = [
            "enabled": config.enabled,
            "intervalMinutes": config.intervalMinutes,
            "quietHoursStart": config.quietHoursStart,
            "quietHoursEnd": config.quietHoursEnd,
            "dailyPushLimit": config.dailyPushLimit,
            "focusGoals": config.focusGoals,
        ]
        if let model = config.model, !model.isEmpty {
            payload["model"] = model
        } else {
            payload["clearModel"] = true
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        return try await request(path: "/api/v1/home/suggestions/config", method: "POST", body: body)
    }

    func triggerProactiveScout() async throws -> String {
        struct Response: Decodable { let started: Bool; let runID: String }
        let response: Response = try await request(
            path: "/api/v1/home/suggestions/scout",
            method: "POST",
            body: Data("{}".utf8)
        )
        guard response.started else { throw CantripRemoteError.invalidResponse }
        return response.runID
    }
}

// MARK: - CantripRemoteModel convenience wrappers

extension CantripRemoteModel {
    func fetchHomeSpaces(ifChangedFrom revision: String?) async throws -> CantripSpacesSnapshot? {
        try await performHistoryRead { try await $0.homeSpaces(ifChangedFrom: revision) }
    }

    func fetchHomeSpace(id: String, knownBundle: CantripSpaceBundle? = nil, revalidate: Bool = false) async throws -> CantripSpaceDetail {
        let cachedBundle = knownBundle ?? cachedHomeSpaceBundles[id]
        let detail: CantripSpaceDetail
        do {
            detail = try await performHistoryRead {
                try await $0.homeSpace(id: id, knownBundle: cachedBundle, revalidate: revalidate)
            }
        } catch CantripRemoteError.invalidResponse where cachedBundle != nil {
            cachedHomeSpaceBundles.removeValue(forKey: id)
            detail = try await performHistoryRead {
                try await $0.homeSpace(id: id, knownBundle: nil, revalidate: revalidate)
            }
        }
        cachedHomeSpaceBundles[id] = detail.bundle
        cachedHomeSpaceBundles[detail.space.id] = detail.bundle
        return detail
    }

    func saveHomeSpaceState(
        id: String,
        patch: [String: CantripAnyJSON]?,
        replace: [String: CantripAnyJSON]?,
        stateRevision: String?
    ) async throws -> CantripSpaceStateResponse {
        try await performIndependentWrite {
            try await $0.updateHomeSpaceState(id: id, patch: patch, replace: replace, stateRevision: stateRevision)
        }
    }

    func refreshHomeSpace(id: String, knownBundle: CantripSpaceBundle? = nil) async throws -> CantripSpaceDetail {
        // Space data refresh re-runs verified read-only data sources and is safe to fall back across routes.
        let cachedBundle = knownBundle ?? cachedHomeSpaceBundles[id]
        let refreshed: CantripSpaceDetail
        do {
            refreshed = try await performHistoryRead {
                try await $0.refreshHomeSpace(id: id, knownBundle: cachedBundle)
            }
        } catch CantripRemoteError.invalidResponse where cachedBundle != nil {
            cachedHomeSpaceBundles.removeValue(forKey: id)
            refreshed = try await performHistoryRead {
                try await $0.refreshHomeSpace(id: id, knownBundle: nil)
            }
        }
        cachedHomeSpaceBundles[id] = refreshed.bundle
        cachedHomeSpaceBundles[refreshed.space.id] = refreshed.bundle
        replaceCachedHomeSpace(refreshed.space)
        return refreshed
    }

    func setHomeSpacePinned(id: String, pinned: Bool) async throws -> CantripSpaceSummary {
        let updated = try await performIndependentWrite { try await $0.pinHomeSpace(id: id, pinned: pinned) }
        replaceCachedHomeSpace(updated)
        await refreshHomeSpaces()
        return updated
    }

    func deleteHomeSpace(id: String) async throws {
        try await performIndependentWrite { try await $0.deleteHomeSpace(id: id) }
        removeCachedHomeSpace(id: id)
    }

    func runHomeSpaceAction(spaceID: String, actionID: String, input: String?, target: String? = nil) async throws -> CantripSpaceActionResult {
        try await performIndependentWrite { try await $0.runHomeSpaceAction(spaceID: spaceID, actionID: actionID, input: input, target: target) }
    }

    func fetchHomeSuggestions(ifChangedFrom revision: String?) async throws -> CantripSuggestionsSnapshot? {
        try await performHistoryRead { try await $0.homeSuggestions(ifChangedFrom: revision) }
    }

    func acceptHomeSuggestion(id: String) async throws -> CantripSuggestionAcceptResult {
        try await performIndependentWrite { try await $0.acceptHomeSuggestion(id: id) }
    }

    func dismissHomeSuggestion(id: String, muteTopic: Bool, cooldownDays: Int = 7) async throws -> CantripSuggestionsSnapshot {
        try await performIndependentWrite { try await $0.dismissHomeSuggestion(id: id, muteTopic: muteTopic, cooldownDays: cooldownDays) }
    }

    func snoozeHomeSuggestion(id: String, hours: Double) async throws -> CantripSuggestionsSnapshot {
        try await performIndependentWrite { try await $0.snoozeHomeSuggestion(id: id, hours: hours) }
    }

    func unmuteHomeSuggestionTopic(_ topicKey: String) async throws -> CantripSuggestionsSnapshot {
        try await performIndependentWrite { try await $0.unmuteHomeSuggestionTopic(topicKey) }
    }

    func updateHomeSuggestionConfig(_ config: CantripSuggestionConfig) async throws -> CantripSuggestionConfig {
        try await performIndependentWrite { try await $0.updateHomeSuggestionConfig(config) }
    }

    func triggerProactiveScout() async throws -> String {
        try await performIndependentWrite { try await $0.triggerProactiveScout() }
    }
}
