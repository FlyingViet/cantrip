import Foundation

// Declarative Watch Surface ("Watch Micro-Space") schema v1 for Apple Watch.
// Mirrors Sources/Cantrip/WatchSurfaces.swift on the Cantrip Mac host, with resilient decoding so
// future agent-composed block types never break older Watch builds.

enum WatchStateValue: Codable, Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self), value.isFinite {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported WatchStateValue")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var jsonObject: Any {
        switch self {
        case .bool(let v): return v
        case .number(let v): return v
        case .string(let v): return v
        }
    }

    var formattedNumber: String {
        switch self {
        case .number(let v):
            return v.rounded() == v ? String(Int(v)) : String(format: "%.1f", v)
        case .bool(let v):
            return v ? "On" : "Off"
        case .string(let v):
            return v
        }
    }
}

struct WatchSurface: Codable, Equatable, Identifiable, Sendable {
    struct Source: Codable, Equatable, Sendable {
        var kind: String
        var name: String?
        var attribution: String?
        var updatedAt: String?
    }

    struct Badge: Codable, Equatable, Sendable, Identifiable {
        var id: String { "\(text)-\(tone ?? "")-\(symbol ?? "")" }
        var text: String
        var tone: String?
        var symbol: String?
    }

    struct StatItem: Codable, Equatable, Sendable, Identifiable {
        var id: String { "\(label)-\(value)" }
        var label: String
        var value: String
        var detail: String?
        var symbol: String?
        var tone: String?
    }

    struct KeyValueRow: Codable, Equatable, Sendable, Identifiable {
        var id: String { "\(key)-\(value)" }
        var key: String
        var value: String
        var symbol: String?
        var tone: String?
    }

    struct ListItem: Codable, Equatable, Sendable {
        var id: String?
        var title: String
        var subtitle: String?
        var detail: String?
        var trailing: String?
        var symbol: String?
        var tone: String?
        var badges: [Badge]?
        var actionId: String?

        var stableID: String { id ?? "\(title)-\(trailing ?? "")" }
    }

    struct ChoiceOption: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var label: String
        var subtitle: String?
        var symbol: String?
        var tone: String?
    }

    struct ChecklistItem: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var stateKey: String
        var label: String
        var detail: String?
        var checked: Bool
        var actionId: String?
    }

    struct ActionButton: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var label: String
        var symbol: String?
        var style: String?
        var actionKind: String
        var requestId: String?
        var sessionId: String?
        var confirmTitle: String?
    }

    struct WeatherHour: Codable, Equatable, Sendable, Identifiable {
        var id: String { "\(label)-\(temperature)-\(symbol)" }
        var label: String
        var temperature: Int
        var condition: String
        var symbol: String
        var precipitationChance: Int?
    }

    struct WeatherDay: Codable, Equatable, Sendable, Identifiable {
        var id: String { date }
        var date: String
        var label: String
        var high: Int
        var low: Int
        var condition: String
        var symbol: String
        var precipitationChance: Int?
    }

    struct WeatherPayload: Codable, Equatable, Sendable {
        var place: String
        var placeNote: String?
        var unit: String
        var isDay: Bool
        var conditionCode: Int?
        var currentTemp: Int?
        var feelsLike: Int?
        var condition: String?
        var symbol: String?
        var high: Int?
        var low: Int?
        var precipChance: Int?
        var unavailable: String?
        var hourly: [WeatherHour]
        var daily: [WeatherDay]
        var attribution: String

        var isAvailable: Bool { unavailable == nil && currentTemp != nil }

        func temperatureRange(for day: WeatherDay) -> ClosedRange<Double> {
            let minLow = daily.map(\.low).min() ?? day.low
            let maxHigh = daily.map(\.high).max() ?? day.high
            let span = Double(max(1, maxHigh - minLow))
            let start = min(1, max(0, Double(day.low - minLow) / span))
            let end = min(1, max(start, Double(day.high - minLow) / span))
            return start...end
        }
    }

    struct PlaceEntry: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var name: String
        var category: String?
        var address: String?
        var priceLevel: String?
        var openNow: Bool?
        var hours: String?
        var symbol: String?
        var actionId: String?
    }

    struct Block: Codable, Equatable, Sendable {
        var type: String
        var id: String?
        var title: String?
        var subtitle: String?
        var text: String?
        var symbol: String?
        var tone: String?

        var requestId: String?
        var sessionId: String?
        var source: String?
        var detail: String?
        var approveLabel: String?
        var denyLabel: String?
        var expiresAt: Double?
        var resolvedState: String?

        var options: [ChoiceOption]?
        var allowsVoiceReply: Bool?
        var selectedOptionId: String?

        var weather: WeatherPayload?
        var places: [PlaceEntry]?

        var stats: [StatItem]?
        var label: String?
        var value: String?
        var rows: [KeyValueRow]?
        var items: [ListItem]?
        var badges: [Badge]?

        var fraction: Double?
        var style: String?
        var valueText: String?
        var status: String?
        var startedAt: String?
        var expectedSeconds: Double?

        var targetDate: String?
        var mode: String?

        var stateKey: String?
        var isOn: Bool?
        var actionId: String?
        var checklistItems: [ChecklistItem]?
        var numericValue: Double?
        var minValue: Double?
        var maxValue: Double?
        var step: Double?
        var unit: String?

        var buttons: [ActionButton]?

        var stableID: String {
            id ?? "\(type)-\(title ?? label ?? stateKey ?? requestId ?? "block")"
        }

        // Identifiable conformance uses stableID.
        var identifiableID: String { stableID }

        init(type: String) {
            self.type = type
        }
    }

    var version: Int
    var id: String
    var kind: String
    var title: String
    var subtitle: String?
    var symbol: String?
    var accent: String?
    var priority: Int
    var status: String
    var statusDetail: String?
    var expiresAt: Double?
    var source: Source?
    var blocks: [Block]
    var state: [String: WatchStateValue]?
    var fallbackText: String?
    var updatedAt: String?

    var isActive: Bool {
        guard status == "active" else { return false }
        if let expiresAt, expiresAt <= Date().timeIntervalSince1970 { return false }
        return true
    }

    var isPendingApprovalOrQuestion: Bool {
        isActive && (kind == "approval" || kind == "question")
    }

    var effectiveStatus: String {
        if status == "active", let expiresAt, expiresAt <= Date().timeIntervalSince1970 {
            return "expired"
        }
        return status
    }

    func boolState(for key: String?, fallback: Bool) -> Bool {
        if let key, let val = state?[key]?.boolValue { return val }
        return fallback
    }

    func numberState(for key: String?, fallback: Double) -> Double {
        if let key, let val = state?[key]?.numberValue { return val }
        return fallback
    }

    mutating func applyResolvedStatus(_ newStatus: String, detail: String? = nil) {
        status = newStatus
        if let detail { statusDetail = detail }
        blocks = blocks.map { block in
            var copy = block
            if copy.type == "approval" || copy.type == "choices" {
                copy.resolvedState = newStatus
            }
            return copy
        }
    }

    static func decode(from jsonString: String) -> WatchSurface? {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WatchSurface.self, from: data)
    }

    private enum CodingKeys: String, CodingKey {
        case version, id, kind, title, subtitle, symbol, accent, priority, status, statusDetail
        case expiresAt, source, blocks, state, fallbackText, updatedAt
    }

    init(
        version: Int = 1, id: String, kind: String, title: String, subtitle: String? = nil,
        symbol: String? = nil, accent: String? = nil, priority: Int = 50, status: String = "active",
        statusDetail: String? = nil, expiresAt: Double? = nil, source: Source? = nil,
        blocks: [Block], state: [String: WatchStateValue]? = nil,
        fallbackText: String? = nil, updatedAt: String? = nil
    ) {
        self.version = version
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.accent = accent
        self.priority = priority
        self.status = status
        self.statusDetail = statusDetail
        self.expiresAt = expiresAt
        self.source = source
        self.blocks = blocks
        self.state = state
        self.fallbackText = fallbackText
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        id = try container.decode(String.self, forKey: .id)
        kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? "custom"
        title = try container.decode(String.self, forKey: .title)
        subtitle = try? container.decodeIfPresent(String.self, forKey: .subtitle)
        symbol = try? container.decodeIfPresent(String.self, forKey: .symbol)
        accent = try? container.decodeIfPresent(String.self, forKey: .accent)
        priority = (try? container.decodeIfPresent(Int.self, forKey: .priority)) ?? 50
        status = (try? container.decodeIfPresent(String.self, forKey: .status)) ?? "active"
        statusDetail = try? container.decodeIfPresent(String.self, forKey: .statusDetail)
        expiresAt = try? container.decodeIfPresent(Double.self, forKey: .expiresAt)
        source = try? container.decodeIfPresent(Source.self, forKey: .source)
        blocks = (try? container.decodeIfPresent([Block].self, forKey: .blocks)) ?? []
        state = try? container.decodeIfPresent([String: WatchStateValue].self, forKey: .state)
        fallbackText = try? container.decodeIfPresent(String.self, forKey: .fallbackText)
        updatedAt = try? container.decodeIfPresent(String.self, forKey: .updatedAt)
    }
}

struct WatchSurfacesResponse: Decodable, Equatable {
    let version: Int?
    let pendingInputCount: Int?
    let workingTabCount: Int?
    let totalTabCount: Int?
    let surfaces: [WatchSurface]

    init(
        version: Int? = 1,
        pendingInputCount: Int? = 0,
        workingTabCount: Int? = nil,
        totalTabCount: Int? = nil,
        surfaces: [WatchSurface]
    ) {
        self.version = version
        self.pendingInputCount = pendingInputCount
        self.workingTabCount = workingTabCount
        self.totalTabCount = totalTabCount
        self.surfaces = surfaces
    }
}

struct WatchInputResponse: Decodable, Equatable {
    let accepted: Bool
    let requestId: String?
    let status: String?
}

struct WatchSurfaceActionResponse: Decodable, Equatable {
    let ok: Bool
    let status: String?
    let surface: WatchSurface?
    let turn: CantripVoiceTurn?
    let message: String?
}
