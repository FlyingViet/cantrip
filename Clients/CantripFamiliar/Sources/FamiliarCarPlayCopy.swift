import CoreLocation
import Foundation

/// Driving-safe copy, voice states, and redacted data projections for Familiar on CarPlay.
/// Follows Apple's CarPlay Voice-Based Conversational guidelines: concise spoken-first states,
/// no message/email bodies or transcript walls, and never instructing the driver to use an iPhone.
enum FamiliarCarPlayCopy {
    /// Sent as `systemHint` on CarPlay duplex sessions so replies stay concise and voice-first.
    static let systemHint =
        "Familiar voice assistant on CarPlay. The user is driving. Keep replies concise, natural to hear aloud, and complete by voice without referring to looking at a screen or touching a mobile device."

    /// The five `CPVoiceControlState` identifiers (CarPlay supports at most 5 states).
    enum VoiceState: String, CaseIterable, Equatable {
        case listening
        case thinking
        case speaking
        case paused
        case unavailable

        var identifier: String { "familiar.carplay.\(rawValue)" }

        /// Ordered longest to shortest so CarPlay picks the best fit for the vehicle display.
        var titleVariants: [String] {
            switch self {
            case .listening: return ["Listening…", "Listening"]
            case .thinking: return ["Thinking…", "Working…", "Thinking"]
            case .speaking: return ["Speaking…", "Speaking"]
            case .paused: return ["Tap Talk to start", "Paused", "Ready"]
            case .unavailable: return ["Familiar Unavailable", "Unavailable"]
            }
        }

        var presence: DuplexVoicePresence {
            switch self {
            case .listening: return .listening
            case .thinking: return .thinking
            case .speaking: return .speaking
            case .paused: return .muted
            case .unavailable: return .interrupted
            }
        }
    }

    enum UnavailableReason: Equatable {
        case unpaired
        case offline
        case microphoneDenied
        case unsupportedOS

        /// Concise, Guideline-2-compliant title variants (never mention iPhone or phone).
        var titleVariants: [String] {
            switch self {
            case .unpaired:
                return ["Pair with your Mac when parked", "Not paired yet", "Not paired"]
            case .offline:
                return ["Mac host is unreachable", "Mac offline", "Offline"]
            case .microphoneDenied:
                return ["Microphone access is off", "Mic access off", "Mic off"]
            case .unsupportedOS:
                return ["Requires iOS 26.4 or later", "Update required"]
            }
        }

        var statusDetail: String {
            switch self {
            case .unpaired: return "Pair Familiar with your Mac when parked to use voice here."
            case .offline: return "Your paired Mac isn't reachable right now. Tap Retry to try again."
            case .microphoneDenied: return "Allow microphone access for Familiar when parked."
            case .unsupportedOS: return "CarPlay voice requires iOS 26.4 or later."
            }
        }
    }

    struct QuickPrompt: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String
        let prompt: String
        let symbol: String
    }

    static let quickPrompts: [QuickPrompt] = [
        QuickPrompt(
            id: "schedule",
            title: "Today's schedule",
            detail: "Hear what's coming up today",
            prompt: "What's on my schedule today? Keep it brief for driving.",
            symbol: "calendar"
        ),
        QuickPrompt(
            id: "weather",
            title: "Weather",
            detail: "Hear today's forecast",
            prompt: "What's the weather like right now and later today? Keep it brief.",
            symbol: "cloud.sun"
        ),
        QuickPrompt(
            id: "attention",
            title: "What needs attention",
            detail: "Hear urgent items from Familiar",
            prompt: "Summarize what needs my attention today in two short sentences.",
            symbol: "sparkles"
        ),
        QuickPrompt(
            id: "timer10",
            title: "10 minute timer",
            detail: "Start a countdown",
            prompt: "Start a 10 minute timer.",
            symbol: "timer"
        ),
    ]

    struct PlacePin: Equatable, Identifiable {
        let id: String
        let title: String
        let subtitle: String?
        let summary: String?
        let latitude: Double
        let longitude: Double

        var coordinate: CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }

        var askPrompt: String {
            "Tell me briefly about \(title) — hours, address, and anything useful while driving."
        }
    }

    struct DashboardGlanceItem: Equatable, Identifiable {
        let id: String
        let title: String
        let detail: String
        let symbol: String
        let askPrompt: String
    }

    enum ButtonTitle {
        static let mute = "Mute"
        static let talk = "Talk"
        static let stopSpeaking = "Stop"
        static let end = "End"
        static let retry = "Retry"
        static let menu = "Menu"
        static let places = "Places"
        static let timers = "Timers"
        static let askAboutPlace = "Ask Familiar"
        static let cancelTimers = "Cancel All"
        static let backToVoice = "Back to Voice"
    }

    enum TemplateTitle {
        static let menu = "Familiar"
        static let quickAskSection = "Ask Familiar"
        static let glanceSection = "Today & Timers"
        static let places = "Places"
        static let timers = "Timers"
        static let status = "Status"
    }

    /// Every static user-visible CarPlay string, checked by unit tests against Guideline 2.
    static var allStaticVisibleStrings: [String] {
        var strings: [String] = []
        for state in VoiceState.allCases { strings.append(contentsOf: state.titleVariants) }
        for reason in [UnavailableReason.unpaired, .offline, .microphoneDenied, .unsupportedOS] {
            strings.append(contentsOf: reason.titleVariants)
            strings.append(reason.statusDetail)
        }
        for prompt in quickPrompts {
            strings.append(prompt.title)
            strings.append(prompt.detail)
        }
        strings.append(contentsOf: [
            ButtonTitle.mute, ButtonTitle.talk, ButtonTitle.stopSpeaking, ButtonTitle.end,
            ButtonTitle.retry, ButtonTitle.menu, ButtonTitle.places, ButtonTitle.timers,
            ButtonTitle.askAboutPlace, ButtonTitle.cancelTimers, ButtonTitle.backToVoice,
            TemplateTitle.menu, TemplateTitle.quickAskSection, TemplateTitle.glanceSection,
            TemplateTitle.places, TemplateTitle.timers, TemplateTitle.status,
        ])
        return strings
    }

    private static let disallowedPhonePhrases = [
        "iphone",
        "your phone",
        "on the phone",
        "on your mobile",
        "pick up your",
        "unlock your",
        "open the app on",
        "use your phone",
    ]

    /// Matches short numeric or alphanumeric confirmation/booking/account/PIN codes after a label
    /// that slip past `FamiliarRedaction`'s 6+ digit rule (e.g. `Confirmation 12345`, `Booking AB12CD`).
    private static let labeledCodePattern = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:confirmation|confirm|booking|reservation|account|acct|pin|passcode|code|ref|reference|locator|pnr|card|routing|member|policy|claim|order)(?:\s+(?:code|number|no\.?|id|ending(?:\s+in)?|#))?\s*[:#-]?\s*)([A-Za-z0-9][A-Za-z0-9-]{2,19})\b"#
    )
    private static let timeTokenPattern = try! NSRegularExpression(
        pattern: #"^(?i)\d{1,2}(?:am|pm)$"#
    )

    /// Returns true if `text` tells the driver to interact with their iPhone (Apple Guideline 2).
    static func containsDisallowedPhoneReference(_ text: String) -> Bool {
        let lower = text.lowercased()
        return disallowedPhonePhrases.contains { lower.contains($0) }
    }

    /// Redacts sensitive values (6+ digit numbers plus short/alphanumeric labeled codes), collapses
    /// whitespace, strips phone references, and truncates to a glanceable driving-safe length.
    static func sanitizeForDriving(_ raw: String, maxLength: Int = 80) -> String {
        let redacted = redactLabeledCodes(in: FamiliarRedaction.redact(raw))
        let collapsed = redacted
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        let safe = containsDisallowedPhoneReference(collapsed) ? "Available when parked" : collapsed
        guard safe.count > maxLength, maxLength > 1 else { return safe }
        return String(safe.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func redactLabeledCodes(in text: String) -> String {
        let nsRange = NSRange(text.startIndex..., in: text)
        let matches = labeledCodePattern.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3,
                  let tokenRange = Range(match.range(at: 2), in: result) else { continue }
            let token = String(result[tokenRange])
            if isLikelySensitiveCodeToken(token) {
                result.replaceSubrange(tokenRange, with: "••••")
            }
        }
        return result
    }

    private static func isLikelySensitiveCodeToken(_ token: String) -> Bool {
        if token.contains("•") { return false }
        let fullRange = NSRange(token.startIndex..., in: token)
        if timeTokenPattern.firstMatch(in: token, range: fullRange) != nil { return false }
        let digitCount = token.filter(\.isNumber).count
        let letterCount = token.filter(\.isLetter).count
        // Pure numeric code of 3+ digits (e.g. PIN 4912, Confirmation 12345, Account ending 4321).
        if letterCount == 0 && digitCount >= 3 { return true }
        // Mixed alphanumeric code of 4+ chars with at least one digit (e.g. AB12CD, XY98Z).
        if digitCount >= 1 && letterCount >= 1 && token.count >= 4 { return true }
        // All-uppercase booking/PNR code of 5-8 letters (e.g. KLMNPQ).
        if digitCount == 0 && (5...8).contains(token.count) && token.allSatisfy({ $0.isUppercase && $0.isASCII }) {
            return true
        }
        return false
    }

    /// Extracts up to `maxCount` verified place pins from the most recent assistant message that
    /// carries a resolved `placeCard` or `places` `CantripCard`.
    static func extractPlaces(
        from messages: [CantripRemoteMessage],
        maxCount: Int = 12
    ) -> [PlacePin] {
        guard maxCount > 0 else { return [] }
        for message in messages.reversed() where message.isAssistantReply {
            if let placeCard = message.placeCard, !placeCard.places.isEmpty {
                let pins = placeCard.places.compactMap { pin -> PlacePin? in
                    guard isValidCoordinate(lat: pin.latitude, lon: pin.longitude) else { return nil }
                    let title = sanitizeForDriving(pin.name, maxLength: 60)
                    guard !title.isEmpty else { return nil }
                    let subtitle = [pin.category, pin.hoursSummary]
                        .compactMap { $0.map { sanitizeForDriving($0, maxLength: 40) } }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    let summary = pin.address.map { sanitizeForDriving($0, maxLength: 70) }
                    return PlacePin(
                        id: pin.id,
                        title: title,
                        subtitle: subtitle.isEmpty ? nil : subtitle,
                        summary: summary?.isEmpty == true ? nil : summary,
                        latitude: pin.latitude,
                        longitude: pin.longitude
                    )
                }
                if !pins.isEmpty { return Array(pins.prefix(maxCount)) }
            }

            if let cards = message.cards {
                for card in cards.reversed() where card.type == "places" {
                    var pins: [PlacePin] = []
                    for block in card.blocks {
                        guard let rawPins = block.pins else { continue }
                        for (idx, pin) in rawPins.enumerated() {
                            guard let lat = pin.latitude, let lon = pin.longitude,
                                  isValidCoordinate(lat: lat, lon: lon),
                                  let rawTitle = pin.title else { continue }
                            let title = sanitizeForDriving(rawTitle, maxLength: 60)
                            guard !title.isEmpty else { continue }
                            pins.append(PlacePin(
                                id: pin.id ?? "\(card.id)-\(idx)",
                                title: title,
                                subtitle: nil,
                                summary: nil,
                                latitude: lat,
                                longitude: lon
                            ))
                        }
                    }
                    if !pins.isEmpty { return Array(pins.prefix(maxCount)) }
                }
            }
        }
        return []
    }

    /// Builds strictly allowlisted aggregate dashboard glance rows for CarPlay.
    ///
    /// Vehicle displays may be visible to passengers, so rows emit ONLY numeric counts and fixed
    /// allowlisted status phrases — never raw tracker headlines, names, email addresses, street
    /// addresses, companies, providers, dollar amounts, destinations, or follow-up titles.
    static func dashboardGlanceItems(
        tasks: [CantripHomeTask]?,
        error: String?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [DashboardGlanceItem] {
        let tiles = FamiliarDashboard.tiles(tasks: tasks, error: error, now: now, calendar: calendar)
        return tiles.compactMap { tile in
            guard case .ready = tile.availability else { return nil }
            let detail = aggregateDashboardDetail(for: tile, now: now, calendar: calendar)
            guard !detail.isEmpty else { return nil }
            return DashboardGlanceItem(
                id: tile.id,
                title: tile.title,
                detail: detail,
                symbol: tile.symbol,
                askPrompt: "Give me a brief spoken update on my \(tile.title.lowercased()) while I'm driving."
            )
        }
    }

    private static func aggregateDashboardDetail(
        for tile: FamiliarDashboardTile,
        now: Date,
        calendar: Calendar
    ) -> String {
        switch tile.kind {
        case .today:
            let latest = tile.records.first
            var parts: [String] = []
            if let rawEvents = latest?.values["eventsToday"].flatMap(FamiliarDashboard.number) {
                let count = max(0, Int(rawEvents))
                parts.append("\(count) \(count == 1 ? "event" : "events")")
            }
            if let rawActions = latest?.values["actionsDue"].flatMap(FamiliarDashboard.number) {
                let count = max(0, Int(rawActions))
                parts.append("\(count) \(count == 1 ? "action" : "actions") due")
            }
            if !parts.isEmpty {
                return parts.joined(separator: " · ")
            }
            switch tile.tone {
            case .urgent: return "Urgent"
            case .attention: return "Action needed"
            case .calm: return "Briefing ready"
            }

        case .bills:
            let today = calendar.startOfDay(for: now)
            let horizon = calendar.date(byAdding: .day, value: FamiliarDashboard.soonDays, to: today) ?? today
            let flagged: Set<String> = ["Payment failed", "Price increase", "Due soon"]
            let soonCount = tile.records.filter { record in
                if flagged.contains(record.values["status"] ?? "") { return true }
                let nextDue = ["nextDueOn", "trialEndsOn", "cancellationDeadline"]
                    .compactMap { record.values[$0].flatMap(FamiliarDashboard.day) }
                    .filter { $0 >= today }
                    .min()
                return nextDue.map { $0 <= horizon } ?? false
            }.count
            if soonCount == 0 {
                return "Nothing due in \(FamiliarDashboard.soonDays) days"
            }
            let base = "\(soonCount) due in \(FamiliarDashboard.soonDays) days"
            return tile.tone == .urgent ? "\(base) · Urgent" : base

        case .followUps:
            let mineCount = tile.records.filter { record in
                record.values["responsibility"] == "Me" &&
                ["Needs reply", "Needs action"].contains(record.values["status"] ?? "")
            }.count
            if mineCount > 0 {
                let base = "\(mineCount) \(mineCount == 1 ? "needs" : "need") you"
                return tile.tone == .urgent ? "\(base) · Overdue" : base
            }
            return "\(tile.records.count) open"

        case .interviews:
            let activeCount = tile.records.filter {
                FamiliarDashboard.interviewsInProgress.contains($0.values["stage"] ?? "")
            }.count
            if activeCount > 0 {
                return "\(activeCount) in progress"
            }
            let appliedCount = tile.records.filter { $0.values["stage"] == "Applied" }.count
            return appliedCount > 0 ? "\(appliedCount) applied" : "\(tile.records.count) tracked"

        case .trips:
            let base = "\(tile.records.count) upcoming"
            if tile.records.contains(where: { $0.values["flightStatus"] == "Cancelled" }) {
                return "\(base) · Cancelled"
            }
            if tile.records.contains(where: { $0.values["flightStatus"] == "Changed" }) {
                return "\(base) · Schedule change"
            }
            return base
        }
    }

    private static func isValidCoordinate(lat: Double, lon: Double) -> Bool {
        lat.isFinite && lon.isFinite && (-90.0...90.0).contains(lat) && (-180.0...180.0).contains(lon)
    }
}
