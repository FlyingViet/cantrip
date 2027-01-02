import Foundation

// Declarative Watch Surface ("Watch Micro-Space") engine for Apple Watch.
//
// watchOS has no WKWebView, so agents compose interactive Watch UIs dynamically using a versioned
// declarative JSON schema (`WatchSurface`, version 1) rendered natively in SwiftUI on CantripWatch.
//
// Grounding & trust model:
// - `approval` and `question` surfaces are built strictly by the host from live non-secret
//   `InputRequestSnapshot`s (never `.secret` password prompts, never model-forged approvals).
// - `weather` surfaces are built strictly from verified Open-Meteo `WeatherCard`s.
// - `places` surfaces are built strictly from verified MapKit/OSM `PlaceCard`s.
// - `card` surfaces bridge existing verified `CardDocument`s.
// - Dynamic agent-emitted `cantrip-watch` / `[[WATCH_SURFACE: ...]]` surfaces are strictly schema-
//   sanitized and verified so every numeric claim and URL is grounded in real tool output (or the
//   user's own prompt), mirroring Cantrip's `CardVerifier`.

// MARK: - Declarative Schema (v1)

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

    var displayString: String {
        switch self {
        case .bool(let value): return value ? "on" : "off"
        case .number(let value):
            if value.rounded() == value { return String(Int(value)) }
            return String(format: "%.1f", value)
        case .string(let value): return value
        }
    }

    static func fromAny(_ raw: Any?) -> WatchStateValue? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            // Distinguish CFBoolean from NSNumber numeric values.
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let doubleVal = num.doubleValue
            return doubleVal.isFinite ? .number(doubleVal) : nil
        }
        if let boolVal = raw as? Bool { return .bool(boolVal) }
        if let strVal = raw as? String { return .string(String(strVal.prefix(200))) }
        return nil
    }
}

struct WatchSurface: Codable, Equatable, Identifiable, Sendable {
    static let currentVersion = 1

    struct Source: Codable, Equatable, Sendable {
        /// "resolver", "tool", "policy", "session", or "agent"
        var kind: String
        var name: String?
        var attribution: String?
        var updatedAt: String?
    }

    struct Badge: Codable, Equatable, Sendable {
        var text: String
        var tone: String?
        var symbol: String?
    }

    struct StatItem: Codable, Equatable, Sendable {
        var label: String
        var value: String
        var detail: String?
        var symbol: String?
        var tone: String?
    }

    struct KeyValueRow: Codable, Equatable, Sendable {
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
        var prompt: String?
    }

    struct ChoiceOption: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var label: String
        var subtitle: String?
        var symbol: String?
        var tone: String?
        var prompt: String?
    }

    struct ChecklistItem: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var stateKey: String
        var label: String
        var detail: String?
        var checked: Bool
        var actionId: String?
        var promptTemplate: String?
    }

    struct ActionButton: Codable, Equatable, Sendable, Identifiable {
        var id: String
        var label: String
        var symbol: String?
        /// "prominent", "bordered", or "destructive"
        var style: String?
        /// "prompt", "approveInput", "denyInput", "submitChoice", "dismiss"
        var actionKind: String
        var prompt: String?
        var requestId: String?
        var sessionId: String?
        var confirmTitle: String?
    }

    struct WeatherHour: Codable, Equatable, Sendable {
        var label: String
        var temperature: Int
        var condition: String
        var symbol: String
        var precipitationChance: Int?
    }

    struct WeatherDay: Codable, Equatable, Sendable {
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
        /// Supported block types:
        /// header, text, notice, approval, choices, weather, places, stat, keyValue, list,
        /// badges, progress, timer, toggle, checklist, stepper, actions
        var type: String
        var id: String?
        var title: String?
        var subtitle: String?
        var text: String?
        var symbol: String?
        var tone: String?

        // Approval / question
        var requestId: String?
        var sessionId: String?
        var source: String?
        var detail: String?
        var approveLabel: String?
        var denyLabel: String?
        var expiresAt: Double?
        var resolvedState: String?

        // Choices
        var options: [ChoiceOption]?
        var allowsVoiceReply: Bool?
        var selectedOptionId: String?

        // Weather & Places
        var weather: WeatherPayload?
        var places: [PlaceEntry]?

        // Stats / KPI / KeyValue / List / Badges
        var stats: [StatItem]?
        var label: String?
        var value: String?
        var rows: [KeyValueRow]?
        var items: [ListItem]?
        var badges: [Badge]?

        // Progress / Gauge
        var fraction: Double?
        var style: String?
        var valueText: String?
        var status: String?
        var startedAt: String?
        var expectedSeconds: Double?

        // Timer
        var targetDate: String?
        var mode: String?

        // Toggle / Checklist / Stepper
        var stateKey: String?
        var isOn: Bool?
        var actionId: String?
        var promptTemplate: String?
        var checklistItems: [ChecklistItem]?
        var numericValue: Double?
        var minValue: Double?
        var maxValue: Double?
        var step: Double?
        var unit: String?

        // Action buttons
        var buttons: [ActionButton]?

        init(type: String) {
            self.type = type
        }
    }

    static let allowedAgentBlockTypes: Set<String> = [
        "header", "text", "notice", "choices", "stat", "keyValue", "list",
        "badges", "progress", "timer", "toggle", "checklist", "stepper", "actions",
    ]
    static let allBlockTypes: Set<String> = allowedAgentBlockTypes.union(["approval", "weather", "places"])
    static let allowedTones: Set<String> = ["accent", "positive", "warning", "destructive", "info", "neutral"]

    var version: Int = WatchSurface.currentVersion
    var id: String
    /// "approval", "question", "weather", "places", "card", "space", "custom"
    var kind: String
    var title: String
    var subtitle: String?
    var symbol: String?
    var accent: String?
    var priority: Int = 50
    /// "active", "approved", "denied", "submitted", "expired", "dismissed", "completed"
    var status: String = "active"
    var statusDetail: String?
    var expiresAt: Double?
    var source: Source?
    var blocks: [Block]
    var state: [String: WatchStateValue]?
    var fallbackText: String?
    var updatedAt: String?

    /// Strips host-only prompt templates before sending surfaces to clients if desired, while
    /// preserving all display and interaction metadata. (Host resolves actions by `actionId` against
    /// its own authoritative store, never trusting client-supplied prompt strings.)
    var presented: WatchSurface {
        var copy = self
        copy.blocks = blocks.map { block in
            var b = block
            b.promptTemplate = nil
            b.options = block.options?.map { opt in
                var o = opt
                o.prompt = nil
                return o
            }
            b.items = block.items?.map { item in
                var i = item
                i.prompt = nil
                return i
            }
            b.checklistItems = block.checklistItems?.map { item in
                var i = item
                i.promptTemplate = nil
                return i
            }
            b.buttons = block.buttons?.map { button in
                var btn = button
                btn.prompt = nil
                return btn
            }
            return b
        }
        return copy
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    static let decoder = JSONDecoder()

    var jsonObject: [String: Any] {
        guard let data = try? Self.encoder.encode(presented),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    var jsonString: String? {
        guard let data = try? Self.encoder.encode(presented) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var plainText: String {
        var lines: [String] = [title]
        if let subtitle, !subtitle.isEmpty { lines.append(subtitle) }
        for block in blocks {
            switch block.type {
            case "header":
                if let t = block.title { lines.append(t) }
                if let s = block.subtitle { lines.append(s) }
            case "text", "notice":
                if let t = block.title { lines.append(t) }
                if let body = block.text { lines.append(body) }
            case "approval":
                if let detail = block.detail { lines.append(detail) }
            case "weather":
                if let w = block.weather {
                    if let temp = w.currentTemp, let cond = w.condition {
                        lines.append("\(w.place): \(temp)°\(w.unit), \(cond)")
                    } else if let unavailable = w.unavailable {
                        lines.append("\(w.place): \(unavailable)")
                    }
                }
            case "places":
                for place in block.places ?? [] {
                    lines.append("• " + [place.name, place.category, place.address].compactMap { $0 }.joined(separator: " — "))
                }
            case "stat":
                if let stats = block.stats {
                    lines += stats.map { "\($0.label): \($0.value)" }
                } else if let label = block.label, let value = block.value {
                    lines.append("\(label): \(value)")
                }
            case "keyValue":
                lines += (block.rows ?? []).map { "\($0.key): \($0.value)" }
            case "list":
                lines += (block.items ?? []).map { item in
                    "• " + [item.title, item.subtitle, item.trailing].compactMap { $0 }.joined(separator: " — ")
                }
            case "badges":
                lines.append((block.badges ?? []).map(\.text).joined(separator: " · "))
            case "progress":
                lines.append([block.label, block.valueText, block.detail].compactMap { $0 }.joined(separator: " · "))
            case "toggle":
                if let label = block.label {
                    let on = block.stateKey.flatMap { state?[$0]?.boolValue } ?? block.isOn ?? false
                    lines.append("\(label): \(on ? "On" : "Off")")
                }
            case "checklist":
                lines += (block.checklistItems ?? []).map { item in
                    let checked = state?[item.stateKey]?.boolValue ?? item.checked
                    return "\(checked ? "[x]" : "[ ]") \(item.label)"
                }
            case "stepper":
                if let label = block.label {
                    let val = block.stateKey.flatMap { state?[$0]?.numberValue } ?? block.numericValue ?? 0
                    let formatted = val.rounded() == val ? String(Int(val)) : String(format: "%.1f", val)
                    lines.append("\(label): \(formatted)\(block.unit ?? "")")
                }
            case "choices":
                lines += (block.options ?? []).map { "• \($0.label)" }
            default:
                break
            }
        }
        return lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.joined(separator: "\n")
    }

    func withFallbackText() -> WatchSurface {
        var copy = self
        if copy.fallbackText?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            copy.fallbackText = plainText
        }
        return copy
    }
}

// MARK: - Automatic Bridges (Inputs, Weather, Places, CardDocument)

enum WatchSurfaceBuilder {
    static let isoFormatter = ISO8601DateFormatter()
    static let publishISOFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static func inputSurfaceID(for requestID: UUID) -> String {
        "input-\(requestID.uuidString)"
    }

    /// Converts a live non-secret `InputRequestSnapshot` into a priority approval or question WatchSurface.
    /// Returns `nil` for `.secret` requests (passwords never transit Watch voice endpoints).
    static func actionBrokerSurfaceID(for actionID: UUID) -> String {
        "action-broker-\(actionID.uuidString)"
    }

    static let actionDetailLimit = 800
    /// A change to what runs before a merge is approved only where all of it can be read.
    static func isTooLongToApprove(_ card: ActionBrokerCard) -> Bool {
        card.kind == .gatesTrust && actionDetail(card).count > actionDetailLimit
    }

    private static func actionDetail(_ card: ActionBrokerCard) -> String {
        let preview = card.payload.previewLines(kind: card.kind).prefix(3).joined(separator: "\n")
        var detail = card.kind.riskLabel
        if let notice = card.privacyNotice { detail += "\n\(notice)" }
        if !preview.isEmpty { detail += "\n\n\(preview)" }
        return detail
    }

    static func fromActionBrokerCard(_ card: ActionBrokerCard, now: Date = Date()) -> WatchSurface {
        let surfaceID = actionBrokerSurfaceID(for: card.id)
        let nowISO = isoFormatter.string(from: now)
        let publishISO = publishISOFormatter.string(from: now)
        var block = WatchSurface.Block(type: "approval")
        block.id = "action-broker-\(card.id.uuidString)"
        block.requestId = card.id.uuidString
        block.source = "Action Broker"
        block.title = card.explicitHeadline
        block.detail = String(actionDetail(card).prefix(actionDetailLimit))
        if isTooLongToApprove(card) {
            block = WatchSurface.Block(type: "text")
            block.text = "\(card.payload.subject ?? card.explicitHeadline)\nThe change is too long to show here. Answer on your iPhone or Mac."
        }
        block.approveLabel = "Approve"
        block.denyLabel = "Cancel"
        block.expiresAt = card.expiresAt.timeIntervalSince1970
        block.resolvedState = card.isOpen ? nil : card.state.rawValue

        return WatchSurface(
            id: surfaceID,
            kind: "approval",
            title: card.explicitHeadline,
            subtitle: card.kind.riskLabel,
            symbol: card.kind.symbol,
            accent: card.state == .held ? "warning" : (card.isOpen ? "accent" : (card.state == .succeeded ? "positive" : "neutral")),
            priority: 95,
            status: card.isOpen ? "active" : card.state.rawValue,
            statusDetail: card.isOpen ? nil : card.statusLine,
            expiresAt: card.expiresAt.timeIntervalSince1970,
            source: .init(kind: "policy", name: "Action Broker", updatedAt: nowISO),
            blocks: [block],
            updatedAt: publishISO
        ).withFallbackText()
    }

    static func fromInput(
        _ request: InputRequestSnapshot,
        sessionID: UUID,
        sessionTitle: String? = nil,
        resolvedState: String? = nil,
        statusDetail: String? = nil,
        now: Date = Date()
    ) -> WatchSurface? {
        guard request.kind != .secret else { return nil }
        let surfaceID = inputSurfaceID(for: request.id)
        let nowISO = isoFormatter.string(from: now)
        let publishISO = publishISOFormatter.string(from: now)
        let expired = resolvedState == nil && request.expiresAt <= now.timeIntervalSince1970
        let effectiveStatus = resolvedState ?? (expired ? "expired" : "active")

        switch request.kind {
        case .approval, .login, .localAction:
            var block = WatchSurface.Block(type: "approval")
            block.id = "approval-\(request.id.uuidString)"
            block.requestId = request.id.uuidString
            block.sessionId = sessionID.uuidString
            block.source = request.source
            block.title = request.title
            block.detail = String(request.detail.prefix(800))
            if request.detail.count > 800, request.detail.hasPrefix(ApprovedDeletion.warning) {
                // A yes covers every path, so it isn't given where only some can be read.
                block = WatchSurface.Block(type: "text")
                block.text = "The list is too long to show here. Answer on your iPhone or Mac."
            }
            block.approveLabel = request.kind == .login ? "Confirm" : "Approve"
            block.denyLabel = "Deny"
            block.expiresAt = request.expiresAt
            block.resolvedState = effectiveStatus == "active" ? nil : effectiveStatus

            let subtitle = [sessionTitle, request.source]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")

            return WatchSurface(
                id: surfaceID,
                kind: "approval",
                title: request.title,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                symbol: "checkmark.shield.fill",
                accent: effectiveStatus == "active" ? "warning" : (effectiveStatus == "approved" ? "positive" : "neutral"),
                priority: 100,
                status: effectiveStatus,
                statusDetail: statusDetail,
                expiresAt: request.expiresAt,
                source: .init(kind: "policy", name: request.source, updatedAt: nowISO),
                blocks: [block],
                updatedAt: publishISO
            ).withFallbackText()

        case .question:
            var blocks: [WatchSurface.Block] = []
            let detail = request.detail.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty {
                var textBlock = WatchSurface.Block(type: "text")
                textBlock.text = String(detail.prefix(600))
                blocks.append(textBlock)
            }
            var choicesBlock = WatchSurface.Block(type: "choices")
            choicesBlock.id = "choices-\(request.id.uuidString)"
            choicesBlock.requestId = request.id.uuidString
            choicesBlock.sessionId = sessionID.uuidString
            choicesBlock.allowsVoiceReply = request.allowsFreeform
            choicesBlock.expiresAt = request.expiresAt
            choicesBlock.resolvedState = effectiveStatus == "active" ? nil : effectiveStatus
            choicesBlock.options = request.choices.prefix(8).enumerated().map { index, choice in
                WatchSurface.ChoiceOption(id: "choice-\(index)", label: String(choice.prefix(120)))
            }
            blocks.append(choicesBlock)

            return WatchSurface(
                id: surfaceID,
                kind: "question",
                title: request.title,
                subtitle: sessionTitle ?? request.source,
                symbol: "questionmark.bubble.fill",
                accent: "accent",
                priority: 90,
                status: effectiveStatus,
                statusDetail: statusDetail,
                expiresAt: request.expiresAt,
                source: .init(kind: "session", name: request.source, updatedAt: nowISO),
                blocks: blocks,
                updatedAt: publishISO
            ).withFallbackText()

        case .secret:
            return nil
        }
    }

    /// Converts a verified Open-Meteo `WeatherCard` into a rich native Watch Weather surface.
    static func fromWeather(_ card: WeatherCard, id: String? = nil, now: Date = Date()) -> WatchSurface {
        let presented = WeatherPresentation(card)
        let forecastISO = isoFormatter.string(from: card.updatedAt ?? now)
        let publishISO = publishISOFormatter.string(from: now)
        let hourly = presented.hours.prefix(10).map { hour in
            WatchSurface.WeatherHour(
                label: hour.label,
                temperature: hour.temperature,
                condition: hour.condition,
                symbol: hour.symbol,
                precipitationChance: hour.precipitationChance
            )
        }
        let daily = presented.days.prefix(7).map { day in
            WatchSurface.WeatherDay(
                date: day.date,
                label: day.label,
                high: day.high,
                low: day.low,
                condition: day.condition,
                symbol: day.symbol,
                precipitationChance: day.precipitationChance
            )
        }
        let payload = WatchSurface.WeatherPayload(
            place: card.place,
            placeNote: card.placeNote,
            unit: card.unit,
            isDay: card.current?.isDay ?? true,
            conditionCode: card.current?.code,
            currentTemp: card.current?.temperature,
            feelsLike: card.current?.feelsLike,
            condition: card.isAvailable ? presented.condition : nil,
            symbol: card.isAvailable ? presented.symbol : "exclamationmark.icloud",
            high: card.days.first?.high,
            low: card.days.first?.low,
            precipChance: card.days.first?.precipitationChance ?? card.current?.precipitationChance,
            unavailable: card.unavailable,
            hourly: hourly,
            daily: daily,
            attribution: WeatherCard.attribution
        )
        var block = WatchSurface.Block(type: "weather")
        block.weather = payload

        let surfaceID = id ?? ("weather-" + card.place.lowercased().replacingOccurrences(of: " ", with: "-"))
        return WatchSurface(
            id: surfaceID,
            kind: "weather",
            title: card.place,
            subtitle: card.placeNote ?? (card.isAvailable ? presented.condition : "Forecast unavailable"),
            symbol: card.isAvailable ? presented.symbol : "cloud.fill",
            accent: "info",
            priority: 60,
            status: "active",
            source: .init(kind: "resolver", name: "Open-Meteo", attribution: WeatherCard.attribution, updatedAt: forecastISO),
            blocks: [block],
            updatedAt: publishISO
        ).withFallbackText()
    }

    /// Converts a verified MapKit/OSM `PlaceCard` into a Watch Places surface.
    static func fromPlaces(_ card: PlaceCard, id: String? = nil, now: Date = Date()) -> WatchSurface {
        let nowISO = isoFormatter.string(from: now)
        let publishISO = publishISOFormatter.string(from: now)
        let entries: [WatchSurface.PlaceEntry] = card.places.prefix(6).enumerated().map { idx, pin in
            let actionID = "place-info-\(idx)"
            return WatchSurface.PlaceEntry(
                id: pin.id,
                name: pin.name,
                category: pin.category,
                address: pin.address,
                priceLevel: pin.priceLevel,
                openNow: pin.isOpenNow,
                hours: pin.hoursSummary,
                symbol: pin.pinSymbol,
                actionId: actionID
            )
        }
        var block = WatchSurface.Block(type: "places")
        block.title = card.query.isEmpty ? "Places" : card.query
        block.places = entries

        // Add follow-up actions for each place so tapping a place asks Home for quick details.
        var followUpButtons: [WatchSurface.ActionButton] = []
        if let first = card.places.first {
            followUpButtons.append(
                WatchSurface.ActionButton(
                    id: "place-details-top",
                    label: "Details on \(String(first.name.prefix(24)))",
                    symbol: "info.circle",
                    style: "bordered",
                    actionKind: "prompt",
                    prompt: "Give me brief hours, address, and highlights for \(first.name)."
                )
            )
        }
        var blocks: [WatchSurface.Block] = [block]
        if !followUpButtons.isEmpty {
            var actionsBlock = WatchSurface.Block(type: "actions")
            actionsBlock.buttons = followUpButtons
            blocks.append(actionsBlock)
        }

        let surfaceID = id ?? ("places-" + (card.places.first?.id ?? UUID().uuidString))
        return WatchSurface(
            id: surfaceID,
            kind: "places",
            title: card.query.isEmpty ? "Recommended Places" : card.query,
            subtitle: "\(card.places.count) place\(card.places.count == 1 ? "" : "s")",
            symbol: "mappin.and.ellipse",
            accent: "accent",
            priority: 55,
            status: "active",
            source: .init(kind: "resolver", name: "Places", attribution: card.attribution, updatedAt: nowISO),
            blocks: blocks,
            updatedAt: publishISO
        ).withFallbackText()
    }

    /// Bridges an existing verified `CardDocument` into a native `WatchSurface`.
    static func fromCardDocument(_ card: CardDocument, now: Date = Date()) -> WatchSurface {
        let nowISO = isoFormatter.string(from: card.source?.updatedAt ?? now)
        let publishISO = publishISOFormatter.string(from: now)
        var title = card.accessibilityLabel ?? card.type.capitalized
        var subtitle: String?
        var blocks: [WatchSurface.Block] = []

        for sourceBlock in card.blocks.prefix(10) {
            switch sourceBlock.type {
            case "header":
                if let t = sourceBlock.title, !t.isEmpty { title = t }
                subtitle = sourceBlock.subtitle ?? subtitle
                if let stat = sourceBlock.stat {
                    var statBlock = WatchSurface.Block(type: "stat")
                    statBlock.stats = [
                        WatchSurface.StatItem(
                            label: stat.label ?? title,
                            value: stat.value,
                            detail: stat.detail ?? sourceBlock.lines?.first,
                            symbol: stat.symbol
                        ),
                    ]
                    blocks.append(statBlock)
                } else if let lines = sourceBlock.lines, !lines.isEmpty {
                    var textBlock = WatchSurface.Block(type: "text")
                    textBlock.text = lines.joined(separator: "\n")
                    blocks.append(textBlock)
                }
            case "stat":
                if let value = sourceBlock.value {
                    var statBlock = WatchSurface.Block(type: "stat")
                    statBlock.stats = [
                        WatchSurface.StatItem(
                            label: sourceBlock.label ?? "Metric",
                            value: value,
                            detail: sourceBlock.detail,
                            symbol: sourceBlock.symbol,
                            tone: sourceBlock.tone
                        ),
                    ]
                    blocks.append(statBlock)
                }
            case "keyValue":
                if let rows = sourceBlock.rows, !rows.isEmpty {
                    var kv = WatchSurface.Block(type: "keyValue")
                    kv.title = sourceBlock.title
                    kv.rows = rows.prefix(10).map {
                        WatchSurface.KeyValueRow(key: $0.key, value: $0.value, symbol: $0.symbol)
                    }
                    blocks.append(kv)
                }
            case "list":
                if let items = sourceBlock.items, !items.isEmpty {
                    var list = WatchSurface.Block(type: "list")
                    list.title = sourceBlock.title
                    list.items = items.prefix(10).map { item in
                        WatchSurface.ListItem(
                            id: item.id,
                            title: item.title ?? item.label ?? item.value ?? "",
                            subtitle: item.subtitle,
                            detail: item.detail ?? item.note,
                            trailing: item.trailing ?? item.value,
                            symbol: item.symbol,
                            tone: item.tone,
                            badges: item.badges?.map { .init(text: $0.text, tone: $0.tone, symbol: $0.symbol) }
                        )
                    }.filter { !$0.title.isEmpty }
                    if list.items?.isEmpty == false { blocks.append(list) }
                }
            case "badges":
                if let badges = sourceBlock.badges, !badges.isEmpty {
                    var b = WatchSurface.Block(type: "badges")
                    b.badges = badges.prefix(8).map { .init(text: $0.text, tone: $0.tone, symbol: $0.symbol) }
                    blocks.append(b)
                }
            case "notice":
                var n = WatchSurface.Block(type: "notice")
                n.title = sourceBlock.title
                n.text = sourceBlock.text
                n.symbol = sourceBlock.symbol
                n.tone = sourceBlock.tone
                blocks.append(n)
            case "progress":
                var p = WatchSurface.Block(type: "progress")
                p.label = sourceBlock.label ?? sourceBlock.title
                p.detail = sourceBlock.detail
                p.fraction = sourceBlock.fraction
                p.style = "linear"
                p.status = sourceBlock.status
                p.startedAt = sourceBlock.startedAt
                p.expectedSeconds = sourceBlock.expectedSeconds
                p.tone = sourceBlock.tone
                blocks.append(p)
            case "section":
                if let t = sourceBlock.title {
                    var h = WatchSurface.Block(type: "header")
                    h.title = t
                    h.subtitle = sourceBlock.subtitle
                    blocks.append(h)
                }
            case "table":
                if let cols = sourceBlock.columns, let tableRows = sourceBlock.tableRows, !tableRows.isEmpty {
                    var list = WatchSurface.Block(type: "list")
                    list.title = sourceBlock.title
                    list.items = tableRows.prefix(8).map { row in
                        let first = row.cells.first?.text ?? ""
                        let rest = zip(cols.dropFirst(), row.cells.dropFirst())
                            .map { "\($0.title): \($1.text)" }
                            .joined(separator: " · ")
                        return WatchSurface.ListItem(id: row.id, title: first, subtitle: rest.isEmpty ? nil : rest)
                    }
                    blocks.append(list)
                }
            default:
                break
            }
        }

        if blocks.isEmpty, let fallback = card.fallbackText, !fallback.isEmpty {
            var textBlock = WatchSurface.Block(type: "text")
            textBlock.text = String(fallback.prefix(400))
            blocks.append(textBlock)
        }

        return WatchSurface(
            id: "card-\(card.id)",
            kind: "card",
            title: String(title.prefix(80)),
            subtitle: subtitle.map { String($0.prefix(100)) },
            symbol: "rectangle.stack.fill",
            accent: "accent",
            priority: 45,
            status: "active",
            source: card.source.map {
                WatchSurface.Source(kind: $0.kind, name: $0.name, attribution: $0.attribution, updatedAt: nowISO)
            },
            blocks: blocks,
            fallbackText: card.fallbackText,
            updatedAt: publishISO
        ).withFallbackText()
    }
}

// MARK: - Agent-Emitted Dynamic Watch Surfaces (Extraction & Grounding Verification)

enum WatchSurfaceBlock {
    struct Proposal: Equatable, Sendable {
        var surface: WatchSurface
        var citedTool: String?
    }

    static let maxPayloadBytes = 16 * 1024

    /// Extracts and strips fenced `cantrip-watch` / `watch-surface` JSON blocks from a reply.
    static func extract(from text: inout String) -> [Proposal] {
        guard text.range(of: "watch", options: .caseInsensitive) != nil,
              let regex = try? NSRegularExpression(
                pattern: #"```(?:cantrip-watch|watch-surface|cantrip_watch|watch_surface)[ \t]*\r?\n(.*?)```"#,
                options: [.caseInsensitive, .dotMatchesLineSeparators]
              ) else { return [] }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        guard !matches.isEmpty else { return [] }
        var proposals: [Proposal] = []
        for match in matches.reversed() {
            if let payloadRange = Range(match.range(at: 1), in: text),
               let proposal = decode(String(text[payloadRange])) {
                proposals.insert(proposal, at: 0)
            }
            if let whole = Range(match.range, in: text) { text.removeSubrange(whole) }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return proposals
    }

    static func decode(_ raw: String) -> Proposal? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8), data.count <= maxPayloadBytes,
              let rawObj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let cited = ((rawObj["cite"] as? [String: Any])?["tool"] as? String) ?? (rawObj["tool"] as? String)
        guard let title = (rawObj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty else { return nil }

        // Normalize defaults so agent JSON stays concise.
        var normalized = rawObj
        normalized["version"] = WatchSurface.currentVersion
        let rawID = (rawObj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized["id"] = (rawID?.isEmpty == false ? rawID! : "space-\(UUID().uuidString.prefix(8))")
        let rawKind = (rawObj["kind"] as? String)?.lowercased() ?? "space"
        // Agents can never forge host-only approval or weather surfaces directly.
        guard rawKind != "approval", rawKind != "weather" else { return nil }
        normalized["kind"] = ["space", "custom", "question", "card"].contains(rawKind) ? rawKind : "space"
        normalized["status"] = "active"
        normalized["priority"] = min(max((rawObj["priority"] as? Int) ?? 55, 10), 80)

        guard JSONSerialization.isValidJSONObject(normalized),
              let cleanData = try? JSONSerialization.data(withJSONObject: normalized),
              let decoded = try? WatchSurface.decoder.decode(WatchSurface.self, from: cleanData),
              let sanitized = WatchSurfaceValidator.sanitizedAgentSurface(decoded) else { return nil }
        return Proposal(surface: sanitized, citedTool: cited)
    }
}

enum WatchSurfaceValidator {
    static let maxBlocks = 12
    static let maxItems = 16
    static let maxActions = 8

    static func clip(_ value: String, _ limit: Int = 160) -> String {
        String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
    }

    static func safeTone(_ raw: String?) -> String? {
        guard let raw = raw?.lowercased(), WatchSurface.allowedTones.contains(raw) else { return nil }
        return raw
    }

    static func safeID(_ raw: String?, fallback: String) -> String {
        let cleaned = (raw ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(64))
    }

    /// Sanitizes an agent-emitted dynamic WatchSurface: enforces allowed block types, bounds all
    /// counts/lengths, rejects host-only blocks (`approval`, `weather`, `places`), and normalizes
    /// initial state for stateful controls.
    static func sanitizedAgentSurface(_ surface: WatchSurface) -> WatchSurface? {
        var copy = surface
        copy.version = WatchSurface.currentVersion
        copy.id = safeID(surface.id, fallback: "space-\(UUID().uuidString.prefix(8))")
        copy.title = clip(surface.title, 80)
        guard !copy.title.isEmpty else { return nil }
        copy.subtitle = surface.subtitle.map { clip($0, 120) }.flatMap { $0.isEmpty ? nil : $0 }
        copy.symbol = surface.symbol.map { clip($0, 60) }.flatMap { $0.isEmpty ? nil : $0 }
        copy.accent = safeTone(surface.accent) ?? "accent"
        copy.priority = min(max(surface.priority, 10), 80)
        copy.status = "active"
        copy.updatedAt = WatchSurfaceBuilder.publishISOFormatter.string(from: Date())

        var initialState = surface.state ?? [:]
        var cleanBlocks: [WatchSurface.Block] = []

        for (index, rawBlock) in surface.blocks.prefix(maxBlocks).enumerated() {
            guard WatchSurface.allowedAgentBlockTypes.contains(rawBlock.type) else { continue }
            var b = WatchSurface.Block(type: rawBlock.type)
            b.id = safeID(rawBlock.id, fallback: "\(rawBlock.type)-\(index)")
            b.title = rawBlock.title.map { clip($0, 80) }
            b.subtitle = rawBlock.subtitle.map { clip($0, 120) }
            b.text = rawBlock.text.map { clip($0, 400) }
            b.symbol = rawBlock.symbol.map { clip($0, 60) }
            b.tone = safeTone(rawBlock.tone)

            switch rawBlock.type {
            case "header":
                guard b.title?.isEmpty == false else { continue }
            case "text", "notice":
                guard (b.text?.isEmpty == false) || (b.title?.isEmpty == false) else { continue }
            case "stat":
                if let stats = rawBlock.stats, !stats.isEmpty {
                    b.stats = stats.prefix(4).compactMap { s in
                        let label = clip(s.label, 48)
                        let value = clip(s.value, 48)
                        guard !label.isEmpty, !value.isEmpty else { return nil }
                        return WatchSurface.StatItem(
                            label: label, value: value,
                            detail: s.detail.map { clip($0, 80) },
                            symbol: s.symbol.map { clip($0, 50) },
                            tone: safeTone(s.tone)
                        )
                    }
                    guard b.stats?.isEmpty == false else { continue }
                } else if let label = rawBlock.label.map({ clip($0, 48) }), !label.isEmpty,
                          let value = rawBlock.value.map({ clip($0, 48) }), !value.isEmpty {
                    b.stats = [.init(label: label, value: value, detail: rawBlock.detail.map { clip($0, 80) },
                                     symbol: b.symbol, tone: b.tone)]
                } else {
                    continue
                }
            case "keyValue":
                let rows = (rawBlock.rows ?? []).prefix(maxItems).compactMap { row -> WatchSurface.KeyValueRow? in
                    let k = clip(row.key, 48)
                    let v = clip(row.value, 120)
                    guard !k.isEmpty, !v.isEmpty else { return nil }
                    return WatchSurface.KeyValueRow(key: k, value: v, symbol: row.symbol.map { clip($0, 50) },
                                                    tone: safeTone(row.tone))
                }
                guard !rows.isEmpty else { continue }
                b.rows = rows
            case "list":
                let items = (rawBlock.items ?? []).prefix(maxItems).enumerated().compactMap { i, item -> WatchSurface.ListItem? in
                    let title = clip(item.title, 100)
                    guard !title.isEmpty else { return nil }
                    return WatchSurface.ListItem(
                        id: safeID(item.id, fallback: "item-\(index)-\(i)"),
                        title: title,
                        subtitle: item.subtitle.map { clip($0, 100) },
                        detail: item.detail.map { clip($0, 120) },
                        trailing: item.trailing.map { clip($0, 48) },
                        symbol: item.symbol.map { clip($0, 50) },
                        tone: safeTone(item.tone),
                        badges: item.badges?.prefix(3).map {
                            WatchSurface.Badge(text: clip($0.text, 32), tone: safeTone($0.tone),
                                               symbol: $0.symbol.map { clip($0, 40) })
                        },
                        actionId: item.actionId.map { safeID($0, fallback: "list-\(index)-\(i)") },
                        prompt: item.prompt.map { clip($0, 400) }
                    )
                }
                guard !items.isEmpty else { continue }
                b.items = items
            case "badges":
                let badges = (rawBlock.badges ?? []).prefix(8).compactMap { badge -> WatchSurface.Badge? in
                    let text = clip(badge.text, 36)
                    guard !text.isEmpty else { return nil }
                    return WatchSurface.Badge(text: text, tone: safeTone(badge.tone),
                                              symbol: badge.symbol.map { clip($0, 40) })
                }
                guard !badges.isEmpty else { continue }
                b.badges = badges
            case "progress":
                b.label = rawBlock.label.map { clip($0, 64) } ?? b.title
                b.detail = rawBlock.detail.map { clip($0, 100) }
                if let frac = rawBlock.fraction, frac.isFinite {
                    b.fraction = min(1, max(0, frac))
                }
                b.style = rawBlock.style == "circular" ? "circular" : "linear"
                b.valueText = rawBlock.valueText.map { clip($0, 32) }
                b.status = rawBlock.status.map { clip($0, 24) }
                guard b.label != nil || b.fraction != nil else { continue }
            case "timer":
                b.label = rawBlock.label.map { clip($0, 64) } ?? b.title ?? "Timer"
                b.mode = rawBlock.mode == "elapsed" ? "elapsed" : "countdown"
                guard let target = rawBlock.targetDate?.trimmingCharacters(in: .whitespacesAndNewlines),
                      ISODate.date(from: target) != nil else { continue }
                b.targetDate = target
            case "toggle":
                guard let label = rawBlock.label.map({ clip($0, 64) }), !label.isEmpty else { continue }
                let key = safeID(rawBlock.stateKey, fallback: "toggle_\(index)")
                let initial = rawBlock.isOn ?? initialState[key]?.boolValue ?? false
                b.label = label
                b.stateKey = key
                b.isOn = initial
                b.actionId = safeID(rawBlock.actionId, fallback: "toggle-\(key)")
                b.promptTemplate = rawBlock.promptTemplate.map { clip($0, 400) }
                initialState[key] = .bool(initial)
            case "checklist":
                let items = (rawBlock.checklistItems ?? []).prefix(maxItems).enumerated().compactMap { i, item -> WatchSurface.ChecklistItem? in
                    let label = clip(item.label, 80)
                    guard !label.isEmpty else { return nil }
                    let key = safeID(item.stateKey, fallback: "check_\(index)_\(i)")
                    let checked = initialState[key]?.boolValue ?? item.checked
                    initialState[key] = .bool(checked)
                    return WatchSurface.ChecklistItem(
                        id: safeID(item.id, fallback: "chk-\(index)-\(i)"),
                        stateKey: key,
                        label: label,
                        detail: item.detail.map { clip($0, 80) },
                        checked: checked,
                        actionId: safeID(item.actionId, fallback: "check-\(key)"),
                        promptTemplate: item.promptTemplate.map { clip($0, 400) }
                    )
                }
                guard !items.isEmpty else { continue }
                b.checklistItems = items
            case "stepper":
                guard let label = rawBlock.label.map({ clip($0, 64) }), !label.isEmpty else { continue }
                let minVal = rawBlock.minValue.flatMap { $0.isFinite ? $0 : nil } ?? 0
                let maxVal = rawBlock.maxValue.flatMap { $0.isFinite ? $0 : nil } ?? 100
                guard maxVal > minVal else { continue }
                let stepVal = max(0.1, rawBlock.step.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1)
                let key = safeID(rawBlock.stateKey, fallback: "stepper_\(index)")
                let rawNumeric = initialState[key]?.numberValue ?? rawBlock.numericValue ?? minVal
                let clamped = min(maxVal, max(minVal, rawNumeric))
                b.label = label
                b.stateKey = key
                b.numericValue = clamped
                b.minValue = minVal
                b.maxValue = maxVal
                b.step = stepVal
                b.unit = rawBlock.unit.map { clip($0, 16) }
                b.actionId = safeID(rawBlock.actionId, fallback: "step-\(key)")
                b.promptTemplate = rawBlock.promptTemplate.map { clip($0, 400) }
                initialState[key] = .number(clamped)
            case "choices":
                let options = (rawBlock.options ?? []).prefix(maxActions).enumerated().compactMap { i, opt -> WatchSurface.ChoiceOption? in
                    let label = clip(opt.label, 80)
                    guard !label.isEmpty else { return nil }
                    return WatchSurface.ChoiceOption(
                        id: safeID(opt.id, fallback: "opt-\(index)-\(i)"),
                        label: label,
                        subtitle: opt.subtitle.map { clip($0, 80) },
                        symbol: opt.symbol.map { clip($0, 40) },
                        tone: safeTone(opt.tone),
                        prompt: opt.prompt.map { clip($0, 400) } ?? label
                    )
                }
                guard !options.isEmpty else { continue }
                b.options = options
                b.allowsVoiceReply = rawBlock.allowsVoiceReply ?? false
            case "actions":
                let buttons = (rawBlock.buttons ?? []).prefix(maxActions).enumerated().compactMap { i, btn -> WatchSurface.ActionButton? in
                    let label = clip(btn.label, 48)
                    guard !label.isEmpty else { return nil }
                    // Agent buttons may only trigger host-validated prompt or dismiss actions (never forged approval actions).
                    let kind = btn.actionKind == "dismiss" ? "dismiss" : "prompt"
                    let prompt = kind == "prompt" ? (btn.prompt.map { clip($0, 400) } ?? label) : nil
                    let style = ["prominent", "bordered", "destructive"].contains(btn.style ?? "") ? btn.style : "bordered"
                    return WatchSurface.ActionButton(
                        id: safeID(btn.id, fallback: "btn-\(index)-\(i)"),
                        label: label,
                        symbol: btn.symbol.map { clip($0, 40) },
                        style: style,
                        actionKind: kind,
                        prompt: prompt,
                        confirmTitle: btn.confirmTitle.map { clip($0, 80) }
                    )
                }
                guard !buttons.isEmpty else { continue }
                b.buttons = buttons
            default:
                continue
            }
            cleanBlocks.append(b)
        }

        guard !cleanBlocks.isEmpty else { return nil }
        copy.blocks = cleanBlocks
        copy.state = initialState.isEmpty ? nil : initialState
        return copy.withFallbackText()
    }

    /// Grounding verification mirroring `CardVerifier`:
    /// - Every numeric claim in the surface must be grounded in the cited tool's succeeded output
    ///   (or, when no tool is cited, in the turn's succeeded tool outputs + the user's own prompt).
    /// - If `cite.tool` is specified, at least one matching succeeded tool output MUST exist.
    /// - Never permits ungrounded invented statistics, prices, temperatures, or measurements.
    static func verified(
        _ proposal: WatchSurfaceBlock.Proposal,
        toolOutputs: [(name: String, output: String)],
        userPrompt: String = "",
        now: Date = Date()
    ) -> WatchSurface? {
        let corpus: String
        let sourceName: String?
        let sourceKind: String

        if let cited = proposal.citedTool.map(ToolCards.normalized), !cited.isEmpty {
            let matching = toolOutputs.filter { entry in
                let normalized = ToolCards.normalized(entry.name)
                return normalized == cited || normalized.hasSuffix(cited) || cited.hasSuffix(normalized)
            }.map(\.output)
            guard !matching.isEmpty else { return nil }
            corpus = (matching + [userPrompt]).joined(separator: "\n")
            sourceName = proposal.citedTool
            sourceKind = "tool"
        } else {
            corpus = (toolOutputs.map(\.output) + [userPrompt]).joined(separator: "\n")
            sourceName = toolOutputs.isEmpty ? "Cantrip" : toolOutputs.last?.name
            sourceKind = toolOutputs.isEmpty ? "agent" : "tool"
        }

        guard areValuesGrounded(proposal.surface, against: corpus) else { return nil }

        var verified = proposal.surface
        verified.source = WatchSurface.Source(
            kind: sourceKind,
            name: sourceName,
            updatedAt: WatchSurfaceBuilder.isoFormatter.string(from: now)
        )
        return verified.withFallbackText()
    }

    /// Overload matching `ChatMessage.activities` directly.
    static func verified(
        _ proposal: WatchSurfaceBlock.Proposal,
        activities: [ToolActivity],
        userPrompt: String = "",
        now: Date = Date()
    ) -> WatchSurface? {
        let outputs: [(name: String, output: String)] = ToolCards.flattened(activities).compactMap { activity in
            guard activity.state == .succeeded, let out = activity.output, !out.isEmpty else { return nil }
            return (activity.toolName, out)
        }
        return verified(proposal, toolOutputs: outputs, userPrompt: userPrompt, now: now)
    }

    /// Checks every numeric token in a WatchSurface against `corpus`.
    static func areValuesGrounded(_ surface: WatchSurface, against corpus: String) -> Bool {
        let tokens = numericTokens(in: surface)
        guard !tokens.isEmpty else { return true }
        let available = CardVerifier.numbers(in: corpus)
        let lowered = corpus.lowercased()
        for token in tokens {
            if token.contains(":") {
                guard lowered.contains(token) || lowered.contains("0" + token) else { return false }
                continue
            }
            guard let value = Double(token.replacingOccurrences(of: ",", with: "")) else { return false }
            let matched = available.contains { abs($0 - value) < 0.005 }
                || (value >= 0 && value <= 1 && available.contains { abs($0 - value * 100) < 0.5 })
            guard matched else { return false }
        }
        return true
    }

    static func numericTokens(in surface: WatchSurface) -> [String] {
        var texts: [String] = [surface.title]
        if let subtitle = surface.subtitle { texts.append(subtitle) }
        for block in surface.blocks {
            texts += [block.title, block.subtitle, block.text, block.detail, block.label, block.value, block.valueText]
                .compactMap { $0 }
            for stat in block.stats ?? [] {
                texts += [stat.label, stat.value, stat.detail].compactMap { $0 }
            }
            for row in block.rows ?? [] {
                texts += [row.key, row.value]
            }
            for item in block.items ?? [] {
                texts += [item.title, item.subtitle, item.detail, item.trailing].compactMap { $0 }
                texts += (item.badges ?? []).map(\.text)
            }
            texts += (block.badges ?? []).map(\.text)
            for opt in block.options ?? [] {
                texts += [opt.label, opt.subtitle].compactMap { $0 }
            }
            for chk in block.checklistItems ?? [] {
                texts += [chk.label, chk.detail].compactMap { $0 }
            }
            if block.type == "stepper", let current = block.numericValue {
                texts.append(current.rounded() == current ? String(Int(current)) : String(format: "%.2f", current))
            }
            if block.type == "progress", let fraction = block.fraction {
                texts.append(String(Int((fraction * 100).rounded())))
            }
        }
        guard let regex = try? NSRegularExpression(pattern: #"\d{1,2}:\d{2}|\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:\.\d+)?"#) else {
            return []
        }
        var tokens: [String] = []
        for text in texts {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            for match in regex.matches(in: text, range: range) {
                if let r = Range(match.range, in: text) { tokens.append(String(text[r])) }
            }
        }
        return tokens
    }
}

// MARK: - Live Store & Broadcast Hub

enum WatchSurfaceEvent: Sendable {
    case upsert(WatchSurface)
    case state(surfaceID: String, status: String, detail: String?)
    case remove(surfaceID: String, reason: String?)
}

enum WatchSurfaceActionError: LocalizedError, Equatable {
    case notFound(String)
    case forbidden(String)
    case conflict(String)
    case badRequest(String)

    var statusCode: Int {
        switch self {
        case .notFound: return 404
        case .forbidden: return 403
        case .conflict: return 409
        case .badRequest: return 400
        }
    }

    var errorDescription: String? {
        switch self {
        case .notFound(let msg), .forbidden(let msg), .conflict(let msg), .badRequest(let msg): return msg
        }
    }
}

/// Host-side registry of active & recently resolved Watch Surfaces + real-time push hub for
/// `/api/v1/voice/duplex` WebSocket sessions and `/api/v1/voice/surfaces` + `/action` endpoints.
@MainActor
final class WatchSurfaceStore {
    static let shared = WatchSurfaceStore()
    static let maximumActiveSurfaces = 12
    static let resolvedRetentionSeconds: TimeInterval = 5 * 60
    static let activeRetentionSeconds: TimeInterval = 4 * 3_600

    struct Record {
        var surface: WatchSurface
        var updatedAt: Date
        var sessionID: UUID?
        var requestID: UUID?
    }

    struct ActionResult {
        var surface: WatchSurface?
        var turn: VoiceTurn?
        var status: String
        var message: String?
    }

    private var records: [String: Record] = [:]
    private var subscribers: [UUID: @Sendable (WatchSurfaceEvent) -> Void] = [:]
    private var lastPublishedAt: Date?
    private var lastPublishedISO: String?
    var now: () -> Date = Date.init

    /// Monotonic publish timestamp so republishing a surface (including a cached weather card)
    /// always advances `updatedAt` lexicographically and sorts it ahead of older cards on Watch.
    private func nextPublishStamp() -> (date: Date, iso: String) {
        var date = now()
        if let last = lastPublishedAt, date <= last {
            date = last.addingTimeInterval(0.001)
        }
        var iso = WatchSurfaceBuilder.publishISOFormatter.string(from: date)
        while let lastISO = lastPublishedISO, iso <= lastISO {
            date = date.addingTimeInterval(0.001)
            iso = WatchSurfaceBuilder.publishISOFormatter.string(from: date)
        }
        lastPublishedAt = date
        lastPublishedISO = iso
        return (date, iso)
    }

    /// Registers a subscriber (e.g. a live `DuplexVoiceRelaySession`) for push events.
    @discardableResult
    func subscribe(_ handler: @escaping @Sendable (WatchSurfaceEvent) -> Void) -> UUID {
        let id = UUID()
        subscribers[id] = handler
        return id
    }

    func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    private func broadcast(_ event: WatchSurfaceEvent) {
        for handler in subscribers.values {
            handler(event)
        }
    }

    /// Publishes or updates a Watch Surface and pushes it live to subscribed duplex clients.
    func publish(_ surface: WatchSurface, sessionID: UUID? = nil, requestID: UUID? = nil) {
        prune()
        let stamp = nextPublishStamp()
        var copy = surface
        copy.updatedAt = stamp.iso
        records[copy.id] = Record(surface: copy, updatedAt: stamp.date, sessionID: sessionID, requestID: requestID)
        trimCapacity()
        broadcast(.upsert(copy.presented))
    }

    /// Publishes a live non-secret `InputRequestSnapshot` as an interactive Watch approval/question surface.
    func publishInput(_ request: InputRequestSnapshot, sessionID: UUID, sessionTitle: String? = nil) {
        guard let surface = WatchSurfaceBuilder.fromInput(request, sessionID: sessionID, sessionTitle: sessionTitle, now: now()) else {
            return
        }
        publish(surface, sessionID: sessionID, requestID: request.id)
    }

    func publishActionBrokerCard(_ card: ActionBrokerCard) {
        guard card.kind != .clusterShare else { return }
        let surface = WatchSurfaceBuilder.fromActionBrokerCard(card, now: now())
        publish(surface, sessionID: card.originSessionID, requestID: card.id)
    }

    func markActionBrokerResolved(_ card: ActionBrokerCard) {
        guard card.kind != .clusterShare else { return }
        let surface = WatchSurfaceBuilder.fromActionBrokerCard(card, now: now())
        publish(surface, sessionID: card.originSessionID, requestID: card.id)
    }

    /// Marks an input request surface resolved (approved, denied, submitted, cancelled, expired)
    /// and notifies live Watch sessions immediately so buttons lock and can't be double-submitted.
    func markInputResolved(requestID: UUID, status: String, detail: String? = nil) {
        let surfaceID = WatchSurfaceBuilder.inputSurfaceID(for: requestID)
        let stamp = nextPublishStamp()
        if var record = records[surfaceID] {
            record.surface.status = status
            record.surface.statusDetail = detail
            record.surface.updatedAt = stamp.iso
            record.surface.accent = status == "approved" || status == "submitted" ? "positive" : "neutral"
            record.surface.blocks = record.surface.blocks.map { block in
                var copy = block
                if copy.type == "approval" || copy.type == "choices" {
                    copy.resolvedState = status
                }
                return copy
            }
            record.updatedAt = stamp.date
            records[surfaceID] = record
        }
        broadcast(.state(surfaceID: surfaceID, status: status, detail: detail))
    }

    func dismiss(surfaceID: String, reason: String? = "dismissed") {
        records.removeValue(forKey: surfaceID)
        broadcast(.remove(surfaceID: surfaceID, reason: reason))
    }

    func surface(id: String) -> WatchSurface? {
        prune()
        return records[id]?.surface
    }

    /// Returns all active and recently-resolved surfaces sorted by priority desc, updatedAt desc,
    /// merged with any currently pending non-secret inputs discovered across live sessions.
    func snapshot(liveInputs: [(sessionID: UUID, sessionTitle: String?, request: InputRequestSnapshot)] = []) -> [WatchSurface] {
        prune()
        let date = now()
        var byID: [String: (surface: WatchSurface, sortDate: Date)] = [:]

        for record in records.values {
            var surface = record.surface
            // Auto-mark expired approvals even before the session expiry timer fires.
            if surface.status == "active", let exp = surface.expiresAt, exp <= date.timeIntervalSince1970 {
                surface.status = "expired"
                surface.statusDetail = "This request expired."
                surface.blocks = surface.blocks.map { b in
                    var c = b
                    if c.type == "approval" || c.type == "choices" { c.resolvedState = "expired" }
                    return c
                }
            }
            byID[surface.id] = (surface.presented, record.updatedAt)
        }

        // Overlay current live inputs so freshly opened Watch sessions never miss a pending approval.
        for item in liveInputs {
            guard let built = WatchSurfaceBuilder.fromInput(
                item.request, sessionID: item.sessionID, sessionTitle: item.sessionTitle, now: date
            ) else { continue }
            records[built.id] = Record(surface: built, updatedAt: date, sessionID: item.sessionID, requestID: item.request.id)
            byID[built.id] = (built.presented, date)
        }

        return byID.values
            .sorted { lhs, rhs in
                let lActive = lhs.surface.status == "active"
                let rActive = rhs.surface.status == "active"
                if lActive != rActive { return lActive }
                if lhs.surface.priority != rhs.surface.priority { return lhs.surface.priority > rhs.surface.priority }
                return lhs.sortDate > rhs.sortDate
            }
            .prefix(Self.maximumActiveSurfaces)
            .map(\.surface)
    }

    /// Applies a signed Watch interactive action (toggle, checklist item, stepper, choice, button,
    /// or dismiss) against an authoritative host surface, returning the updated surface and any
    /// follow-up `VoiceTurn` spawned in Cantrip Home.
    func invokeAction(
        surfaceID: String,
        actionID: String,
        stateKey: String?,
        value: WatchStateValue?,
        respondInput: (_ requestID: UUID, _ answer: InputRequestAnswer) throws -> String,
        startTurn: (_ prompt: String) throws -> VoiceTurn
    ) throws -> ActionResult {
        prune()
        guard var record = records[surfaceID] else {
            throw WatchSurfaceActionError.notFound("This card is no longer active on your Mac.")
        }
        var surface = record.surface
        if surface.status != "active" && actionID != "dismiss" {
            throw WatchSurfaceActionError.conflict("This card was already \(surface.status).")
        }
        if let exp = surface.expiresAt, exp <= now().timeIntervalSince1970, actionID != "dismiss" {
            markInputResolved(requestID: record.requestID ?? UUID(), status: "expired", detail: "Expired")
            throw WatchSurfaceActionError.conflict("This request expired.")
        }

        if actionID == "dismiss" {
            dismiss(surfaceID: surfaceID)
            return ActionResult(surface: nil, turn: nil, status: "dismissed", message: "Dismissed.")
        }

        // 1. Approval block action
        for block in surface.blocks where block.type == "approval" {
            if let reqStr = block.requestId, let reqID = UUID(uuidString: reqStr),
               (actionID == "approve" || actionID == "deny" || actionID == "cancel") {
                let decision: InputRequestAnswer.Decision = actionID == "approve" ? .approve : (actionID == "deny" ? .deny : .cancel)
                let resolved = try respondInput(reqID, InputRequestAnswer(decision: decision))
                return ActionResult(surface: records[surfaceID]?.surface.presented, turn: nil, status: resolved, message: nil)
            }
        }

        // 2. Choices block (backed by live input question OR dynamic choices)
        for (idx, block) in surface.blocks.enumerated() where block.type == "choices" {
            if let option = block.options?.first(where: { $0.id == actionID }) {
                if let reqStr = block.requestId, let reqID = UUID(uuidString: reqStr) {
                    let resolved = try respondInput(reqID, InputRequestAnswer(decision: .submit, text: option.label))
                    if var updated = records[surfaceID] {
                        updated.surface.blocks[idx].selectedOptionId = option.id
                        records[surfaceID] = updated
                        broadcast(.upsert(updated.surface.presented))
                    }
                    return ActionResult(surface: records[surfaceID]?.surface.presented, turn: nil, status: resolved, message: option.label)
                }
                surface.blocks[idx].selectedOptionId = option.id
                surface.status = "submitted"
                surface.statusDetail = "Selected \(option.label)"
                let stamp = nextPublishStamp()
                surface.updatedAt = stamp.iso
                record.surface = surface
                record.updatedAt = stamp.date
                records[surfaceID] = record
                broadcast(.upsert(surface.presented))
                let prompt = option.prompt ?? option.label
                let turn = try startTurn(prompt)
                return ActionResult(surface: surface.presented, turn: turn, status: "submitted", message: option.label)
            }
        }

        // 3. Toggle block
        for (idx, block) in surface.blocks.enumerated() where block.type == "toggle" {
            guard block.actionId == actionID || (stateKey != nil && block.stateKey == stateKey) else { continue }
            guard let key = block.stateKey else { continue }
            let current = surface.state?[key]?.boolValue ?? block.isOn ?? false
            let nextValue = value?.boolValue ?? !current
            var state = surface.state ?? [:]
            state[key] = .bool(nextValue)
            surface.state = state
            surface.blocks[idx].isOn = nextValue
            let stamp = nextPublishStamp()
            surface.updatedAt = stamp.iso
            record.surface = surface
            record.updatedAt = stamp.date
            records[surfaceID] = record
            broadcast(.upsert(surface.presented))
            var turn: VoiceTurn?
            if let template = block.promptTemplate, !template.isEmpty {
                let rendered = Self.renderTemplate(template, value: .bool(nextValue), label: block.label ?? key, state: state)
                turn = try startTurn(rendered)
            }
            return ActionResult(surface: surface.presented, turn: turn, status: "updated",
                                message: "\(block.label ?? "Control") \(nextValue ? "on" : "off")")
        }

        // 4. Checklist block
        for (blockIdx, block) in surface.blocks.enumerated() where block.type == "checklist" {
            guard var items = block.checklistItems,
                  let itemIdx = items.firstIndex(where: { $0.actionId == actionID || $0.id == actionID || (stateKey != nil && $0.stateKey == stateKey) })
            else { continue }
            let item = items[itemIdx]
            let current = surface.state?[item.stateKey]?.boolValue ?? item.checked
            let nextValue = value?.boolValue ?? !current
            var state = surface.state ?? [:]
            state[item.stateKey] = .bool(nextValue)
            surface.state = state
            items[itemIdx].checked = nextValue
            surface.blocks[blockIdx].checklistItems = items
            let stamp = nextPublishStamp()
            surface.updatedAt = stamp.iso
            record.surface = surface
            record.updatedAt = stamp.date
            records[surfaceID] = record
            broadcast(.upsert(surface.presented))
            var turn: VoiceTurn?
            if let template = item.promptTemplate, !template.isEmpty {
                let rendered = Self.renderTemplate(template, value: .bool(nextValue), label: item.label, state: state)
                turn = try startTurn(rendered)
            }
            return ActionResult(surface: surface.presented, turn: turn, status: "updated", message: item.label)
        }

        // 5. Stepper block
        for (idx, block) in surface.blocks.enumerated() where block.type == "stepper" {
            guard block.actionId == actionID || (stateKey != nil && block.stateKey == stateKey) else { continue }
            guard let key = block.stateKey else { continue }
            let minVal = block.minValue ?? 0
            let maxVal = block.maxValue ?? 100
            guard let rawNumber = value?.numberValue, rawNumber.isFinite else {
                throw WatchSurfaceActionError.badRequest("Stepper action requires a numeric `value`.")
            }
            let clamped = min(maxVal, max(minVal, rawNumber))
            var state = surface.state ?? [:]
            state[key] = .number(clamped)
            surface.state = state
            surface.blocks[idx].numericValue = clamped
            let stamp = nextPublishStamp()
            surface.updatedAt = stamp.iso
            record.surface = surface
            record.updatedAt = stamp.date
            records[surfaceID] = record
            broadcast(.upsert(surface.presented))
            var turn: VoiceTurn?
            if let template = block.promptTemplate, !template.isEmpty {
                let rendered = Self.renderTemplate(template, value: .number(clamped), label: block.label ?? key, state: state)
                turn = try startTurn(rendered)
            }
            return ActionResult(surface: surface.presented, turn: turn, status: "updated",
                                message: "\(block.label ?? "Value"): \(WatchStateValue.number(clamped).displayString)\(block.unit ?? "")")
        }

        // 6. Action buttons or tappable list items / place items
        for block in surface.blocks {
            if let button = block.buttons?.first(where: { $0.id == actionID }) {
                if button.actionKind == "dismiss" {
                    dismiss(surfaceID: surfaceID)
                    return ActionResult(surface: nil, turn: nil, status: "dismissed", message: nil)
                }
                if (button.actionKind == "approveInput" || button.actionKind == "denyInput"),
                   let reqStr = button.requestId, let reqID = UUID(uuidString: reqStr) {
                    let decision: InputRequestAnswer.Decision = button.actionKind == "approveInput" ? .approve : .deny
                    let resolved = try respondInput(reqID, InputRequestAnswer(decision: decision))
                    return ActionResult(surface: records[surfaceID]?.surface.presented, turn: nil, status: resolved, message: nil)
                }
                if let prompt = button.prompt, !prompt.isEmpty {
                    let rendered = Self.renderTemplate(prompt, value: value, label: button.label, state: surface.state ?? [:])
                    let turn = try startTurn(rendered)
                    return ActionResult(surface: surface.presented, turn: turn, status: "started", message: button.label)
                }
            }
            if let item = block.items?.first(where: { $0.actionId == actionID }), let prompt = item.prompt, !prompt.isEmpty {
                let rendered = Self.renderTemplate(prompt, value: value, label: item.title, state: surface.state ?? [:])
                let turn = try startTurn(rendered)
                return ActionResult(surface: surface.presented, turn: turn, status: "started", message: item.title)
            }
            if let place = block.places?.first(where: { $0.actionId == actionID }) {
                let turn = try startTurn("Give me brief details, hours, and highlights for \(place.name).")
                return ActionResult(surface: surface.presented, turn: turn, status: "started", message: place.name)
            }
        }

        throw WatchSurfaceActionError.badRequest("Unknown action `\(actionID)` on this card.")
    }

    static func renderTemplate(
        _ template: String,
        value: WatchStateValue?,
        label: String,
        state: [String: WatchStateValue]
    ) -> String {
        var result = template
        if let value {
            result = result.replacingOccurrences(of: "{{value}}", with: value.displayString)
            if case .bool(let on) = value {
                result = result.replacingOccurrences(of: "{{state}}", with: on ? "on" : "off")
            }
        }
        result = result.replacingOccurrences(of: "{{label}}", with: label)
        for (key, val) in state {
            result = result.replacingOccurrences(of: "{{\(key)}}", with: val.displayString)
        }
        return String(result.prefix(500))
    }

    func resetForTests() {
        records.removeAll()
        subscribers.removeAll()
        lastPublishedAt = nil
        lastPublishedISO = nil
        now = Date.init
    }

    private func prune() {
        let current = now()
        records = records.filter { _, record in
            let age = current.timeIntervalSince(record.updatedAt)
            if record.surface.status == "active" {
                return age < Self.activeRetentionSeconds
            }
            return age < Self.resolvedRetentionSeconds
        }
    }

    private func trimCapacity() {
        guard records.count > Self.maximumActiveSurfaces * 2 else { return }
        let sorted = records.sorted { $0.value.updatedAt > $1.value.updatedAt }
        records = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.maximumActiveSurfaces * 2).map { ($0.key, $0.value) })
    }
}

// MARK: - Protocol Guidance

enum WatchSurfaceGuidance {
    static let protocolGuidance = """
    Apple Watch Interactive Surfaces (`cantrip-watch`): Apple Watch has no WebView, so when a request \
    comes from Apple Watch (or the user asks for an interactive watch control, smart-home controls, \
    checklist, quick choices, timer, or KPI dashboard), you may end your reply with a fenced \
    `cantrip-watch` JSON block rendered natively on Watch:
    ```cantrip-watch
    {"title":"Living Room","kind":"space","symbol":"house.fill","cite":{"tool":"<tool_name_if_showing_numbers>"},"blocks":[{"type":"toggle","label":"Floor Lamp","stateKey":"lamp","isOn":true,"promptTemplate":"Turn the living room floor lamp {{state}}."},{"type":"stepper","label":"Thermostat","stateKey":"temp","numericValue":70,"minValue":60,"maxValue":80,"step":1,"unit":"°F","promptTemplate":"Set the thermostat to {{value}} degrees."}]}
    ```
    Allowed blocks: header, text, notice, stat {stats:[{label,value,detail,symbol,tone}]}, \
    keyValue {rows:[{key,value}]}, list {items:[{title,subtitle,trailing,symbol,actionId,prompt}]}, \
    badges {badges:[{text,tone}]}, progress {label,fraction,style:"linear"|"circular",valueText}, \
    timer {label,targetDate:"ISO8601",mode:"countdown"|"elapsed"}, toggle {label,stateKey,isOn,promptTemplate}, \
    checklist {checklistItems:[{id,stateKey,label,checked,promptTemplate}]}, \
    stepper {label,stateKey,numericValue,minValue,maxValue,step,unit,promptTemplate}, \
    choices {options:[{id,label,prompt}]}, actions {buttons:[{id,label,symbol,style,actionKind:"prompt"|"dismiss",prompt}]}. \
    Ground EVERY number in a cited tool's output or the user's own words—never invent figures. \
    For weather, always use the `weather` block (Cantrip bridges verified Open-Meteo cards to Watch automatically). \
    Approvals and ask_user prompts bridge to Watch automatically—never emit an `approval` block manually.
    """
}
