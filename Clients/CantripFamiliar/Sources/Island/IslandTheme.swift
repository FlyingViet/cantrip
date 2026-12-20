import Foundation

/// The island's art style. Both themes show the same bots, group chats and level; only the art
/// and place names change. Chosen in Island settings, stored on this device.
enum IslandTheme: String, CaseIterable, Identifiable, Sendable {
    case village, fest

    static let storageKey = "familiar.island.theme"
    var id: String { rawValue }

    var title: String {
        switch self {
        case .village: return "Village"
        case .fest: return "Pip's Fest"
        }
    }

    var blurb: String {
        switch self {
        case .village: return "Cottages, a lighthouse and lamplit paths. Bots head home after dark."
        case .fest: return "Stages and a dance floor. Lasers and neon after dark; a silent disco in quiet hours."
        }
    }

    /// Island title on the status card, a template on Pip's name.
    func islandName(pip: String) -> String {
        switch self {
        case .village: return "\(pip)’s Isle"
        case .fest: return "\(pip)’s Fest"
        }
    }

    /// Quiet hours (10 PM to 8 AM local): the Fest turns into a silent disco, and Pip holds notes.
    static func isQuietHours(_ date: Date, calendar: Calendar = .current) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return hour >= 22 || hour < 8
    }
}

extension IslandVenueKind {
    /// Place-name template for a theme; `{lead}` is the lead bot's current name.
    func template(_ theme: IslandTheme) -> String {
        switch theme {
        case .village: return "{lead}'s \(title)"
        case .fest:
            switch self {
            case .workshop: return "{lead}'s Bunker"
            case .countingHouse: return "{lead}'s Token Booth"
            case .postOffice: return "{lead}'s Info Tent"
            case .harbor: return "Camp {lead}"
            case .bandstand: return "{lead}'s Dome"
            case .greenhouse: return "{lead}'s Chill Garden"
            case .kitchen: return "{lead}'s Food Trucks"
            case .gym: return "{lead}'s Workout Tent"
            case .clubhouse: return "{lead}'s Side Stage"
            }
        }
    }
}
