import Foundation
import simd

/// What a group chat's building looks like; picked from its lead bot's role.
enum IslandVenueKind: String, CaseIterable, Sendable {
    case workshop, countingHouse, postOffice, harbor, bandstand, greenhouse, kitchen, gym, clubhouse

    /// Place-name suffix; the full name is a template on the lead bot's name ("{lead}'s Workshop").
    var title: String {
        switch self {
        case .workshop: return "Workshop"
        case .countingHouse: return "Counting House"
        case .postOffice: return "Post Office"
        case .harbor: return "Harbor"
        case .bandstand: return "Bandstand"
        case .greenhouse: return "Greenhouse"
        case .kitchen: return "Kitchen"
        case .gym: return "Gym"
        case .clubhouse: return "Clubhouse"
        }
    }

    /// Cast preset (role look) → building.
    static func forPreset(_ preset: String?) -> IslandVenueKind {
        switch preset {
        case "bolt": return .workshop
        case "penny": return .countingHouse
        case "quill": return .postOffice
        case "atlas": return .harbor
        case "echo": return .bandstand
        case "sage": return .greenhouse
        case "basil": return .kitchen
        case "juno": return .gym
        default: return .clubhouse
        }
    }
}

/// A real group chat shown as a building. Everything here comes from the Mac's team rooms.
struct IslandVenue: Equatable, Identifiable, Sendable {
    var id: String               // team room ID
    var roomName: String
    var memberAgentIDs: [String]
    var leadAgentID: String?     // nil = Pip leads (no villager members)
    var leadName: String
    var kind: IslandVenueKind
    var messageCount: Int
    var lot: Int                 // index into `IslandTown.lots`

    var theme: IslandTheme = .village

    /// "{lead}'s Workshop" (Village) or "{lead}'s Bunker" (Fest), filled from the bot's current
    /// name so renames follow in both themes.
    var name: String { IslandTown.fill(template, names: [leadKey: leadName]) }
    var template: String { kind.template(theme).replacingOccurrences(of: "{lead}", with: "{\(leadKey)}") }
    var leadKey: String { leadAgentID ?? "pip" }
    var memberCount: Int { memberAgentIDs.count }

    /// A new group chat is a building site until it has had a few messages.
    static let messagesToBuild = 5
    var isBuilt: Bool { messageCount >= Self.messagesToBuild }
    var percentBuilt: Int { min(100, messageCount * 100 / Self.messagesToBuild) }
}

/// Island growth: level from real chat use, and where each group chat's building stands.
enum IslandTown {
    /// Total team-chat messages needed to reach level 2, 3, … 10.
    static let levelThresholds = [10, 30, 60, 100, 150, 220, 300, 400, 520]
    static let dataSource = "team-chat messages counted on your Mac"

    struct Progress: Equatable, Sendable {
        var level: Int
        var messages: Int
        var floor: Int
        var next: Int?           // nil at the top level
        var fraction: Double { next.map { Double(messages - floor) / Double(max(1, $0 - floor)) } ?? 1 }
        var toNext: Int? { next.map { max(0, $0 - messages) } }
    }

    static func progress(messages: Int) -> Progress {
        let passed = levelThresholds.filter { messages >= $0 }
        let level = 1 + passed.count
        return Progress(level: level, messages: messages, floor: passed.last ?? 0,
                        next: level - 1 < levelThresholds.count ? levelThresholds[level - 1] : nil)
    }

    /// Building lots around the island (from the approved layout), with the kind each one suits.
    static let lots: [(site: SIMD2<Float>, suits: IslandVenueKind?)] = [
        (SIMD2(9.0, 2.6), .workshop), (SIMD2(-7.6, -2.4), .countingHouse), (SIMD2(4.6, -7.8), .postOffice),
        (SIMD2(-9.6, 5.0), .harbor), (SIMD2(-1.6, 8.4), .bandstand), (SIMD2(-6.6, -8.8), .greenhouse),
        (SIMD2(8.8, -4.4), .kitchen), (SIMD2(0.6, -10.2), nil), (SIMD2(5.2, 8.8), nil),
    ]

    /// Lots that are open (built on or available) at a level: two at level 1, one more per level.
    static func openLots(level: Int) -> Int { min(lots.count, level + 1) }

    /// Door position in front of a lot (buildings face the plaza).
    static func door(lot: Int) -> SIMD2<Float> {
        let s = lots[lot].site
        return s + simd_normalize(-s) * 1.7
    }

    static func fill(_ template: String, names: [String: String]) -> String {
        var out = template
        for (key, value) in names { out = out.replacingOccurrences(of: "{\(key)}", with: value) }
        return out
    }

    struct Room: Sendable {
        var id: String
        var name: String
        var memberAgentIDs: [String]
        var isDirectMessage: Bool
        var messageCount: Int
    }

    struct Bot: Sendable {
        var id: String
        var name: String
        var preset: String?      // cast role look this bot matched, if any
    }

    /// Group chats (not 1:1s) become buildings, oldest first; each takes the lot that suits its
    /// kind when free, else the next free lot. Every real group chat gets a building.
    static func venues(rooms: [Room], villagers: [Bot], pipName: String, theme: IslandTheme = .village) -> [IslandVenue] {
        let byID = Dictionary(villagers.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var taken = Set<Int>()
        var out: [IslandVenue] = []
        for room in rooms where !room.isDirectMessage {
            let lead = room.memberAgentIDs.lazy.compactMap { byID[$0] }.first
            let kind = IslandVenueKind.forPreset(lead?.preset)
            let free = lots.indices.filter { !taken.contains($0) }
            guard let lot = free.first(where: { lots[$0].suits == kind })
                    ?? free.first(where: { lots[$0].suits == nil })
                    ?? free.first else { break }
            taken.insert(lot)
            out.append(IslandVenue(id: room.id, roomName: room.name, memberAgentIDs: room.memberAgentIDs,
                                   leadAgentID: lead?.id, leadName: lead?.name ?? pipName, kind: kind,
                                   messageCount: room.messageCount, lot: lot, theme: theme))
        }
        return out
    }
}
