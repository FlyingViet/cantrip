import Foundation

// MARK: - Tier 3: Unconstrained Inline Live Canvases (`cantrip-canvas`)

/// A self-contained, offline-CSP HTML/CSS/JS micro-UI embedded directly inside a Familiar chat
/// bubble (comparisons, sliders, calculators, charts, interactive checklists) that can be pinned
/// to the unfolded Duo 40% pane or saved permanently as an interactive Space with one tap.
struct InlineCanvasDocument: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var subtitle: String?
    var kind: String
    var icon: String
    var accent: String
    var html: String
    var css: String
    var js: String
    var initialState: [String: HomeViewJSON]
    var heightHint: Int
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        title: String,
        subtitle: String? = nil,
        kind: String = "interactive",
        icon: String = "sparkles",
        accent: String = "#A855F7",
        html: String,
        css: String = "",
        js: String = "",
        initialState: [String: HomeViewJSON] = [:],
        heightHint: Int = 280,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.kind = kind
        self.icon = icon
        self.accent = accent
        self.html = html
        self.css = css
        self.js = js
        self.initialState = initialState
        self.heightHint = heightHint
        self.createdAt = createdAt
    }

    var snapshot: [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "title": title,
            "kind": kind,
            "icon": icon,
            "accent": accent,
            "html": html,
            "css": css,
            "js": js,
            "initialState": initialState.mapValues(\.any),
            "heightHint": heightHint,
            "createdAt": ISO8601DateFormatter().string(from: createdAt),
        ]
        if let subtitle, !subtitle.isEmpty { dict["subtitle"] = subtitle }
        return dict
    }

    /// Converts this inline canvas into a `HomeSpaceProposal` for one-tap Save as Space.
    func toHomeSpaceProposal(pinned: Bool = true) -> HomeSpaceProposal {
        HomeSpaceProposal(
            id: nil,
            delete: nil,
            pinned: pinned,
            name: title,
            subtitle: subtitle,
            icon: icon,
            accent: accent,
            html: html,
            css: css,
            js: js,
            bundlePath: nil,
            initialState: initialState,
            statePatch: nil,
            data: nil,
            actions: nil,
            refresh: nil,
            ownerAgentID: nil
        )
    }
}

struct InlineCanvasProposal: Decodable, Sendable {
    var id: String?
    var title: String
    var subtitle: String?
    var kind: String?
    var icon: String?
    var accent: String?
    var html: String
    var css: String?
    var js: String?
    var initialState: [String: HomeViewJSON]?
    var heightHint: Int?
}

enum InlineCanvasValidation {
    static let maximumCanvasesPerMessage = 2
    static let maximumBundleBytes = 128 * 1024
    static let maximumStateBytes = 64 * 1024
    static let minimumHeight = 160
    static let maximumHeight = 520

    /// Rejects external subresource/network primitives so inline canvases stay strictly offline
    /// inside `cantrip-space://` / `sandbox="allow-scripts"` CSP boundaries.
    static let forbiddenPatterns: [String] = [
        #"(?i)<\s*script[^>]*\bsrc\s*="#,
        #"(?i)<\s*link[^>]*\bhref\s*="#,
        #"(?i)<\s*iframe\b"#,
        #"(?i)<\s*object\b"#,
        #"(?i)<\s*embed\b"#,
        #"(?i)<\s*meta[^>]*http-equiv\s*=\s*['"]?refresh"#,
        #"(?i)@import\s+"#,
        #"(?i)\bfetch\s*\("#,
        #"(?i)\bXMLHttpRequest\b"#,
        #"(?i)\bWebSocket\b"#,
        #"(?i)\bEventSource\b"#,
        #"(?i)\bnavigator\.sendBeacon\b"#,
        #"(?i)\bjavascript\s*:"#,
        #"(?i)\bfile\s*://"#,
        #"(?i)data\s*:\s*text/html"#,
    ]

    static func validate(_ proposal: InlineCanvasProposal, now: Date = Date()) -> InlineCanvasDocument? {
        let title = proposal.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let html = proposal.html.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !html.isEmpty else { return nil }
        let css = (proposal.css ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let js = (proposal.js ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let totalBytes = html.utf8.count + css.utf8.count + js.utf8.count
        guard totalBytes <= maximumBundleBytes else { return nil }

        let combined = html + "\n" + css + "\n" + js
        for pattern in forbiddenPatterns {
            if combined.range(of: pattern, options: .regularExpression) != nil {
                return nil
            }
        }

        let state = proposal.initialState ?? [:]
        if !state.isEmpty,
           let encodedState = try? JSONEncoder().encode(state),
           encodedState.count > maximumStateBytes {
            return nil
        }

        let cleanAccent: String = {
            if let raw = proposal.accent?.trimmingCharacters(in: .whitespacesAndNewlines),
               raw.range(of: #"^#[0-9A-Fa-f]{6}$"#, options: .regularExpression) != nil {
                return raw
            }
            return "#A855F7"
        }()

        let cleanIcon = (proposal.icon ?? "sparkles")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(48)
        let cleanKind = (proposal.kind ?? "interactive")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .prefix(32)
        let height = min(maximumHeight, max(minimumHeight, proposal.heightHint ?? 280))

        // Neutralize closing script/style tags defensively inside CSS/JS payloads.
        let safeCSS = css.replacingOccurrences(of: "</style", with: "<\\/style", options: .caseInsensitive)
        let safeJS = js.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)

        return InlineCanvasDocument(
            id: (proposal.id?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : String($0.prefix(64)) } ?? UUID().uuidString,
            title: String(title.prefix(80)),
            subtitle: proposal.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty.map { String($0.prefix(120)) },
            kind: cleanKind.isEmpty ? "interactive" : String(cleanKind),
            icon: cleanIcon.isEmpty ? "sparkles" : String(cleanIcon),
            accent: cleanAccent,
            html: html,
            css: safeCSS,
            js: safeJS,
            initialState: state,
            heightHint: height,
            createdAt: now
        )
    }
}

enum InlineCanvasBlock {
    /// Extracts fenced `cantrip-canvas` blocks from reply text and returns validated documents.
    static func extract(from text: inout String, now: Date = Date()) -> [InlineCanvasDocument] {
        guard text.range(of: "cantrip", options: .caseInsensitive) != nil,
              text.range(of: "canvas", options: .caseInsensitive) != nil else { return [] }
        var working = text
        let blocks = extractNamedBlocks(from: &working, tags: ["cantrip-canvas", "cantrip_canvas", "canvas"])
        guard !blocks.isEmpty else { return [] }
        text = working.trimmingCharacters(in: .whitespacesAndNewlines)
        var documents: [InlineCanvasDocument] = []
        for payload in blocks {
            guard documents.count < InlineCanvasValidation.maximumCanvasesPerMessage else { break }
            if let proposal = try? CantripHomeProtocol.decode(InlineCanvasProposal.self, from: payload),
               let doc = InlineCanvasValidation.validate(proposal, now: now) {
                documents.append(doc)
            }
        }
        return documents
    }

    static func extractNamedBlocks(from text: inout String, tags: Set<String>) -> [String] {
        let lines = text.components(separatedBy: "\n")
        var kept: [String] = []
        var payloads: [String] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") else {
                kept.append(line)
                index += 1
                continue
            }
            let fenceChar = trimmed.first!
            let marker = String(trimmed.prefix { $0 == fenceChar })
            let info = String(trimmed.dropFirst(marker.count))
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let tokens = info.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            let tag = tokens.first == "json" ? (tokens.dropFirst().first ?? "") : (tokens.first ?? "")
            guard tags.contains(tag.replacingOccurrences(of: "_", with: "-")) || tags.contains(tag) else {
                kept.append(line)
                index += 1
                while index < lines.count {
                    kept.append(lines[index])
                    let endTrimmed = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    index += 1
                    if endTrimmed.count >= marker.count && endTrimmed.allSatisfy({ $0 == fenceChar }) { break }
                }
                continue
            }
            index += 1
            var body: [String] = []
            while index < lines.count {
                let current = lines[index]
                let endTrimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                index += 1
                if endTrimmed.count >= marker.count && endTrimmed.allSatisfy({ $0 == fenceChar }) { break }
                body.append(current)
            }
            payloads.append(body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if !payloads.isEmpty {
            text = kept.joined(separator: "\n")
        }
        return payloads
    }
}

// MARK: - Tier 2: Deterministic Live Inline Widgets (Delivery / Rides / Flights / Smart Home)

/// Deterministic delivery, ride, and package tracking widget builder from real tool outputs.
enum LiveDeliveryCards {
    static let stages: [(key: String, label: String)] = [
        ("placed", "Placed"),
        ("preparing", "Preparing"),
        ("picked_up", "Picked up"),
        ("en_route", "On the way"),
        ("delivered", "Delivered"),
    ]

    static func isDeliveryOrRideTool(_ toolName: String) -> Bool {
        let norm = ToolCards.normalized(toolName)
        return norm.hasSuffix("ubereatstrackorder")
            || norm.hasSuffix("ubereatsorders")
            || norm.hasSuffix("uberridesstatus")
            || norm.hasSuffix("uberridesestimate")
            || norm.contains("packagetrack")
            || norm.contains("shipmentstatus")
    }

    static func card(from output: String, toolName: String, now: Date = Date()) -> CardDocument? {
        guard let object = JSONPrefix.firstObject(in: output) else { return nil }
        let orders = (object["orders"] as? [[String: Any]])
            ?? (object["shipments"] as? [[String: Any]])
            ?? (object["packages"] as? [[String: Any]])
            ?? [object]
        guard let primary = orders.first(where: { !stringField($0, ["status", "state", "eta", "restaurant", "store", "carrier", "driver", "destination"]).isEmpty }) else {
            return nil
        }

        let normTool = ToolCards.normalized(toolName)
        let isRide = normTool.contains("ride")
        let title = stringField(primary, ["restaurant", "store", "merchant", "carrier", "service", "title", "destination"])
            .nilIfEmpty ?? (isRide ? "Live Ride" : "Live Delivery")
        let statusRaw = stringField(primary, ["status", "state", "stage", "phase"])
        let eta = stringField(primary, ["eta", "etaText", "arrival", "estimatedArrival", "deliveryEta", "pickupEta"])
        let driver = stringField(primary, ["driver", "courier", "driverName", "vehicle"])
        let tracking = stringField(primary, ["trackingNumber", "tracking", "orderId", "id"])
        let address = stringField(primary, ["address", "dropoff", "destination", "location"])
        let stageInfo = normalizedStage(status: statusRaw, isRide: isRide)

        var blocks: [CardDocument.Block] = []
        var header = CardDocument.Block(type: "header")
        header.title = CardValidation.clip(title, 80)
        header.subtitle = statusRaw.isEmpty ? stageInfo.label : CardValidation.clip(statusRaw, 80)
        header.symbol = isRide ? "car.fill" : (normTool.contains("package") ? "shippingbox.fill" : "bag.fill")
        header.tone = stageInfo.tone
        blocks.append(header)

        if !eta.isEmpty {
            var statBlock = CardDocument.Block(type: "stat")
            statBlock.stat = CardDocument.Stat(
                value: CardValidation.clip(eta, 40),
                label: stageInfo.isComplete ? "Completed" : "Estimated arrival",
                symbol: "clock.fill",
                detail: stageInfo.label
            )
            blocks.append(statBlock)
        }

        // Visual progress strip across delivery/ride stages.
        let progressItems: [CardDocument.Item] = stages.enumerated().map { idx, stage in
            let done = idx <= stageInfo.index
            let current = idx == stageInfo.index
            return CardDocument.Item(
                id: stage.key,
                label: stage.label,
                symbol: current ? "circle.inset.filled" : (done ? "checkmark.circle.fill" : "circle"),
                value: current ? "Now" : (done ? "Done" : ""),
                tone: current ? "accent" : (done ? "positive" : "muted")
            )
        }
        var stripBlock = CardDocument.Block(type: "strip")
        stripBlock.title = "Live Progress"
        stripBlock.items = progressItems
        blocks.append(stripBlock)

        var rows: [CardDocument.Row] = []
        if !driver.isEmpty { rows.append(.init(key: isRide ? "Driver" : "Courier", value: CardValidation.clip(driver, 80), symbol: "person.fill")) }
        if !address.isEmpty { rows.append(.init(key: "Destination", value: CardValidation.clip(address, 100), symbol: "mappin.and.ellipse")) }
        if !tracking.isEmpty { rows.append(.init(key: "Reference", value: CardValidation.clip(tracking, 64), symbol: "number")) }
        if !rows.isEmpty {
            var kv = CardDocument.Block(type: "keyValue")
            kv.rows = rows
            blocks.append(kv)
        }

        let card = CardDocument(
            id: "delivery-\(UUID().uuidString.prefix(8))",
            type: "delivery",
            accessibilityLabel: "\(title): \(statusRaw.isEmpty ? stageInfo.label : statusRaw)",
            source: CardDocument.Source(
                kind: "tool",
                name: isRide ? "Live Ride Tracker" : "Live Delivery Tracker",
                attribution: stageInfo.isComplete ? "Completed" : "Auto-refreshing live ETA",
                url: nil,
                updatedAt: now
            ),
            blocks: blocks
        )
        return CardValidation.sanitized(card, allowMaps: false)?.withFallbackText()
    }

    static func normalizedStage(status: String, isRide: Bool) -> (index: Int, label: String, tone: String, isComplete: Bool) {
        let lower = status.lowercased()
        if lower.contains("deliver") || lower.contains("complet") || lower.contains("dropped") || lower.contains("arrived at destination") {
            return (4, "Delivered", "positive", true)
        }
        if lower.contains("way") || lower.contains("en route") || lower.contains("approaching") || lower.contains("arriving") || lower.contains("transit") || lower.contains("out for") {
            return (3, isRide ? "En route" : "On the way", "accent", false)
        }
        if lower.contains("pick") || lower.contains("board") || lower.contains("depart") {
            return (2, "Picked up", "accent", false)
        }
        if lower.contains("prepar") || lower.contains("cook") || lower.contains("pack") || lower.contains("confirm") || lower.contains("assign") {
            return (1, isRide ? "Driver assigned" : "Preparing", "warning", false)
        }
        return (0, "Placed", "neutral", false)
    }

    private static func stringField(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            } else if let num = dict[key] as? NSNumber {
                return num.stringValue
            }
        }
        return ""
    }
}

/// Deterministic live flight status widget (gate, terminal, status, departure/arrival countdown).
enum LiveFlightStatusCards {
    static func isFlightStatusTool(_ toolName: String) -> Bool {
        let norm = ToolCards.normalized(toolName)
        return norm.hasSuffix("flightstatus") || norm.contains("flighttracker")
    }

    static func card(from output: String, now: Date = Date()) -> CardDocument? {
        guard let object = JSONPrefix.firstObject(in: output) else { return nil }
        let flights = (object["flights"] as? [[String: Any]]) ?? [object]
        guard let f = flights.first else { return nil }
        let flightCode = str(f, ["flight", "flightNumber", "flight_number", "code", "ident"])
        let origin = str(f, ["origin", "departureAirport", "departure_airport", "from"])
        let destination = str(f, ["destination", "arrivalAirport", "arrival_airport", "to"])
        guard !flightCode.isEmpty || (!origin.isEmpty && !destination.isEmpty) else { return nil }

        let status = str(f, ["status", "state"]).nilIfEmpty ?? "Scheduled"
        let gate = str(f, ["gate", "departureGate", "departure_gate"])
        let terminal = str(f, ["terminal", "departureTerminal", "departure_terminal"])
        let departure = str(f, ["departureTime", "departure_time", "departs", "scheduledDeparture"])
        let arrival = str(f, ["arrivalTime", "arrival_time", "arrives", "scheduledArrival"])
        let countdown = str(f, ["countdown", "timeUntilDeparture", "boardingIn"])

        let tone: String = {
            let l = status.lowercased()
            if l.contains("delay") || l.contains("cancel") { return "warning" }
            if l.contains("board") || l.contains("on time") || l.contains("air") || l.contains("land") { return "positive" }
            return "accent"
        }()

        let routeLabel = (!origin.isEmpty && !destination.isEmpty) ? "\(origin) -> \(destination)" : flightCode
        var headerBlock = CardDocument.Block(type: "header")
        headerBlock.title = CardValidation.clip(flightCode.isEmpty ? routeLabel : "\(flightCode) · \(routeLabel)", 80)
        headerBlock.subtitle = CardValidation.clip(status, 60)
        headerBlock.symbol = "airplane"
        headerBlock.tone = tone
        var blocks: [CardDocument.Block] = [headerBlock]

        var badges: [CardDocument.Badge] = [CardDocument.Badge(text: CardValidation.clip(status, 32), tone: tone, symbol: "airplane.departure")]
        if !terminal.isEmpty { badges.append(.init(text: "Terminal \(terminal)", tone: "neutral", symbol: "building.2")) }
        if !gate.isEmpty { badges.append(.init(text: "Gate \(gate)", tone: "accent", symbol: "door.left.hand.open")) }
        var badgeBlock = CardDocument.Block(type: "badges")
        badgeBlock.badges = badges
        blocks.append(badgeBlock)

        if !countdown.isEmpty {
            var statBlock = CardDocument.Block(type: "stat")
            statBlock.stat = CardDocument.Stat(value: CardValidation.clip(countdown, 40), label: "Countdown", symbol: "timer")
            blocks.append(statBlock)
        }

        var rows: [CardDocument.Row] = []
        if !departure.isEmpty { rows.append(.init(key: "Departure", value: CardValidation.clip(departure, 60), symbol: "airplane.departure")) }
        if !arrival.isEmpty { rows.append(.init(key: "Arrival", value: CardValidation.clip(arrival, 60), symbol: "airplane.arrival")) }
        if !rows.isEmpty {
            var kv = CardDocument.Block(type: "keyValue")
            kv.rows = rows
            blocks.append(kv)
        }

        let card = CardDocument(
            id: "flight-\(UUID().uuidString.prefix(8))",
            type: "flight",
            accessibilityLabel: "\(flightCode) \(routeLabel) \(status)",
            source: CardDocument.Source(kind: "tool", name: "Live Flight Status", attribution: "Live status", url: nil, updatedAt: now),
            blocks: blocks
        )
        return CardValidation.sanitized(card, allowMaps: false)?.withFallbackText()
    }

    private static func str(_ dict: [String: Any], _ keys: [String]) -> String {
        for key in keys {
            if let s = dict[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return ""
    }
}

/// Deterministic Smart Home widget card from Home Assistant read-only tool results.
enum SmartHomeCards {
    static func isSmartHomeTool(_ toolName: String) -> Bool {
        let norm = ToolCards.normalized(toolName)
        return norm.hasSuffix("hastates") || norm.hasSuffix("haentity")
    }

    static func card(from output: String, now: Date = Date()) -> CardDocument? {
        guard let object = JSONPrefix.firstObject(in: output) else { return nil }
        let entities = (object["entities"] as? [[String: Any]])
            ?? (object["states"] as? [[String: Any]])
            ?? (object["entity_id"] != nil ? [object] : [])
        guard !entities.isEmpty else { return nil }
        var items: [CardDocument.Item] = []
        for entity in entities.prefix(6) {
            let entityID = (entity["entity_id"] as? String) ?? ""
            let attrs = entity["attributes"] as? [String: Any]
            let friendly = (attrs?["friendly_name"] as? String) ?? (entity["name"] as? String) ?? entityID
            let state = (entity["state"] as? String) ?? ""
            guard !friendly.isEmpty, !state.isEmpty else { continue }
            let unit = (attrs?["unit_of_measurement"] as? String) ?? ""
            let displayState = unit.isEmpty ? state.capitalized : "\(state) \(unit)"
            let domain = entityID.split(separator: ".").first.map(String.init) ?? ""
            let symbol: String = switch domain {
            case "light": "lightbulb.fill"
            case "climate": "thermometer.medium"
            case "lock": "lock.fill"
            case "switch": "power"
            default: "house.fill"
            }
            let tone = (state == "on" || state == "home" || state == "unlocked") ? "positive" : "neutral"
            items.append(CardDocument.Item(
                id: entityID.isEmpty ? friendly : entityID,
                title: CardValidation.clip(friendly, 60),
                subtitle: domain.isEmpty ? nil : domain.capitalized,
                symbol: symbol,
                tone: tone,
                trailing: CardValidation.clip(displayState, 32)
            ))
        }
        guard !items.isEmpty else { return nil }
        var shHeader = CardDocument.Block(type: "header")
        shHeader.title = "Smart Home"
        shHeader.subtitle = "\(items.count) device\(items.count == 1 ? "" : "s")"
        shHeader.symbol = "house.fill"
        shHeader.tone = "accent"
        var shList = CardDocument.Block(type: "list")
        shList.items = items
        let card = CardDocument(
            id: "smarthome-\(UUID().uuidString.prefix(8))",
            type: "smart_home",
            accessibilityLabel: "Smart Home status",
            source: CardDocument.Source(kind: "tool", name: "Smart Home", attribution: "Live state", url: nil, updatedAt: now),
            blocks: [shHeader, shList]
        )
        return CardValidation.sanitized(card, allowMaps: false)?.withFallbackText()
    }
}

/// Fenced `cantrip-widget` block verified against tool activities (same anti-hallucination gate as `ModelCards`).
enum FamiliarWidgetBlock {
    struct Citation: Decodable {
        var tool: String?
    }

    struct Proposal: Decodable {
        var title: String
        var subtitle: String?
        var widgetKind: String?
        var cite: Citation?
        var blocks: [CardDocument.Block]
    }

    static func extractAndVerify(from text: inout String, activities: [ToolActivity], now: Date = Date()) -> (card: CardDocument?, unshown: [String]) {
        guard text.range(of: "cantrip", options: .caseInsensitive) != nil,
              text.range(of: "widget", options: .caseInsensitive) != nil else { return (nil, []) }
        var working = text
        let payloads = InlineCanvasBlock.extractNamedBlocks(from: &working, tags: ["cantrip-widget", "cantrip_widget"])
        guard !payloads.isEmpty else { return (nil, []) }
        text = working.trimmingCharacters(in: .whitespacesAndNewlines)

        var verifiedCard: CardDocument?
        var unshown: [String] = []
        for payload in payloads {
            guard let decoded = try? CantripHomeProtocol.decode(Proposal.self, from: payload) else { continue }
            var blocks = decoded.blocks
            if !blocks.contains(where: { $0.type == "header" }) {
                var header = CardDocument.Block(type: "header")
                header.title = decoded.title
                header.subtitle = decoded.subtitle
                blocks.insert(header, at: 0)
            }
            let kind = (decoded.widgetKind ?? "widget").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let doc = CardDocument(id: "widget-\(UUID().uuidString.prefix(8))", type: kind.isEmpty ? "widget" : kind, blocks: blocks)
            let modelProposal = ModelCards.Proposal(card: doc, citedTool: decoded.cite?.tool)
            if verifiedCard == nil, let checked = ModelCards.verified(modelProposal, activities: activities, now: now) {
                verifiedCard = checked
            } else if !doc.plainText.isEmpty {
                unshown.append(doc.plainText)
            }
        }
        return (verifiedCard, unshown)
    }
}

// MARK: - Live Space Metric Extraction (Zero Fake Data)

enum SpaceLiveMetrics {
    struct Headline: Equatable, Sendable {
        var value: String?
        var label: String?
        var badge: String?
        var delta: String?
    }

    /// Extracts a real headline metric from a Space's persisted `state` or `fetched` data.
    /// Never fabricates numbers; returns nils when a Space has no real metric yet.
    static func extract(from space: HomeSpace) -> Headline {
        var value: String?
        var label: String?
        var badge: String?
        var delta: String?

        // 1. Prefer explicit Space state headline keys (`liveMetric`, `kpi`, `headline`, `progress`).
        if let raw = space.state["liveMetric"]?.any as? [String: Any]
            ?? space.state["kpi"]?.any as? [String: Any]
            ?? space.state["headline"]?.any as? [String: Any] {
            value = firstString(raw, ["value", "metric", "primary", "count"])
            label = firstString(raw, ["label", "caption", "unit", "subtitle"])
            badge = firstString(raw, ["badge", "status", "tag"])
            delta = firstString(raw, ["delta", "trend", "change"])
        }

        if value == nil {
            for key in ["metricValue", "primaryMetric", "summaryMetric", "remaining", "progress", "total", "count"] {
                if let candidate = space.state[key].flatMap(displayValue), !candidate.isEmpty {
                    value = candidate
                    label = label ?? key.replacingOccurrences(of: "_", with: " ").capitalized
                    break
                }
            }
        }

        // 2. Check checklist / items progress inside real Space state.
        if value == nil, let items = space.state["items"]?.any as? [[String: Any]], !items.isEmpty {
            let done = items.filter { ($0["done"] as? Bool) == true || ($0["checked"] as? Bool) == true || ($0["packed"] as? Bool) == true }.count
            if items.contains(where: { $0["done"] != nil || $0["checked"] != nil || $0["packed"] != nil }) {
                value = "\(done)/\(items.count)"
                label = label ?? "completed"
            } else {
                value = "\(items.count)"
                label = label ?? (items.count == 1 ? "item" : "items")
            }
        }

        // 3. Fall back to real fetched source count when present.
        if value == nil,
           let firstFetched = space.fetched.values.first(where: { $0.error == nil && !($0.output ?? "").isEmpty }),
           let output = firstFetched.output,
           let data = output.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data) {
            if let arr = parsed as? [Any], !arr.isEmpty {
                value = "\(arr.count)"
                label = label ?? "live records"
                badge = badge ?? "LIVE"
            } else if let dict = parsed as? [String: Any],
                      let rows = (dict["items"] as? [Any]) ?? (dict["records"] as? [Any]) ?? (dict["rows"] as? [Any]),
                      !rows.isEmpty {
                value = "\(rows.count)"
                label = label ?? "live records"
                badge = badge ?? "LIVE"
            }
        }

        if badge == nil && !space.data.isEmpty {
            badge = "LIVE"
        }

        return Headline(
            value: value.map { String($0.prefix(32)) },
            label: label.map { String($0.prefix(40)) },
            badge: badge.map { String($0.prefix(16)) },
            delta: delta.map { String($0.prefix(24)) }
        )
    }

    private static func firstString(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let s = dict[key] as? String {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            } else if let n = dict[key] as? NSNumber {
                return n.stringValue
            }
        }
        return nil
    }

    private static func displayValue(_ json: HomeViewJSON) -> String? {
        switch json {
        case .string(let s): return s.trimmingCharacters(in: .whitespacesAndNewlines)
        case .number(let n): return n.rounded() == n ? String(Int(n)) : String(format: "%.1f", n)
        case .bool(let b): return b ? "On" : "Off"
        case .array(let a): return a.isEmpty ? nil : "\(a.count)"
        case .object, .null: return nil
        }
    }
}

// MARK: - Familiar Host Prompt Guidance (3-Tier Automatic Dynamic UI & Concise Team Chat)

enum FamiliarProtocolGuidance {
    static let threeTierUIGuidance = """
    Dynamic In-Chat UI (3-Tier Automatic Rendering):
    Always pick the lightest UI tier that serves the user best — never bloat simple replies with cards:
    - Tier 1 (Plain Concise Text): Use for quick replies, banter, confirmations, and conversational answers.
    - Tier 2 (Live Inline Widgets): Use automatically when showing live structured status or visual picks:
      * Weather (`weather` block), places/maps (`places` block), visual menus & flight searches (automatic from tool results).
      * Live delivery, ride, and carrier package tracking (progress bar + ETA auto-refresh), live flight status (gate/terminal/countdown), and smart-home or approval controls: built automatically from matching tool results or emitted via a verified `cantrip-widget` block citing the tool:
        ```cantrip-widget
        {"title":"Live Delivery","widgetKind":"delivery","cite":{"tool":"<tool_name>"},"blocks":[{"type":"stat","stat":{"value":"12 min","label":"ETA"}},{"type":"keyValue","rows":[{"key":"Status","value":"On the way"}]}]}
        ```
      Every number, time, and URL in `cantrip-widget` must appear verbatim in the cited tool output.
    - Tier 3 (Unconstrained Inline Live Canvases — `cantrip-canvas`): When the user asks for an interactive comparison, slider, calculator, mini chart, trip budget mixer, or custom checklist that does not fit a standard Tier 2 widget, end your reply with one fenced `cantrip-canvas` JSON block:
      ```cantrip-canvas
      {"title":"Short Title","subtitle":"Optional subtitle","kind":"calculator","icon":"slider.horizontal.3","accent":"#A855F7","heightHint":280,"html":"<div class='atm-card'>...</div>","css":".atm-card{padding:14px}","js":"window.cantrip?.resize?.(document.body.scrollHeight);","initialState":{}}
      ```
      Canvases run inside an offline sandboxed WebView styled with Atmosphere tokens (`--atm-bg`, `--atm-glass`, `--atm-border`, `--atm-text`, `--atm-muted`, `--atm-accent`), never make network requests (no `fetch`, `XHR`, external scripts/images), and let the user one-tap `Pin to Duo Pane` or `Save as Space`.

    Mascot Team Group Chat (`Team`):
    - Keep every Team bubble ultra-concise (1–2 crisp lines, no verbose walls of text).
    - Put supporting tables, metrics, or ledger breakdowns in a `sharedContext` summary chip instead of pasting long tables into chat bubbles.
    - Quiet/muted mascots are never invoked (zero tokens). Automatic agent-to-agent follow-ups stop cleanly at 2 hops with a concise Familiar Consensus bubble unless the user taps Keep discussing.

    Cantrip Coding Hub Bridge:
    - Familiar is a personal & business AI OS with zero IDE or developer clutter. Keep personal agents strictly firewalled from code repositories. Surface Cantrip Coding Hub only as a quiet contextual status card when active code work is running on demand.
    """
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
