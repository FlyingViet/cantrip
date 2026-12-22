import Foundation

/// The Mac's copy of the device's timers. The device counts (it keeps going when the app is in the
/// background or the call has ended); this copy only lets the voice name them and say what's left.
struct VoiceTimerMirror: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var id: String
        var name: String?
        var duration: Int
        /// Set while running; `remaining` counts while paused.
        var endsAt: Date?
        var remaining: Int

        func left(_ now: Date) -> Int { endsAt.map { max(0, Int($0.timeIntervalSince(now).rounded())) } ?? remaining }
        var isPaused: Bool { endsAt == nil }
        var spokenName: String { name.map { "\($0.lowercased()) timer" } ?? "\(VoiceDuration.adjective(duration)) timer" }
    }

    private(set) var entries: [Entry] = []
    static let maximum = 8

    /// The device's own state (`client.timers`), which always wins.
    mutating func replace(with raw: [[String: Any]], now: Date = Date()) {
        entries = raw.prefix(Self.maximum).compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let remaining = (item["remaining"] as? NSNumber)?.intValue, remaining > 0 else { return nil }
            let paused = item["paused"] as? Bool ?? false
            return Entry(id: String(id.prefix(64)), name: (item["name"] as? String).map { String($0.prefix(40)) },
                         duration: (item["duration"] as? NSNumber)?.intValue ?? remaining,
                         endsAt: paused ? nil : now.addingTimeInterval(TimeInterval(remaining)), remaining: remaining)
        }
    }

    mutating func upsert(_ entry: Entry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) { entries[index] = entry } else { entries.append(entry) }
    }

    mutating func remove(_ id: String) { entries.removeAll { $0.id == id } }
    mutating func removeAll() { entries = [] }

    enum Match: Equatable { case none, one(Entry), several([Entry]) }

    func find(_ name: String?) -> Match {
        guard !entries.isEmpty else { return .none }
        if let name = name?.lowercased() {
            let hits = entries.filter { entry in
                (entry.name?.lowercased()).map { $0 == name || $0.contains(name) || name.contains($0) } ?? false
                    || entry.spokenName == name + " timer"
            }
            return hits.isEmpty ? .none : (hits.count == 1 ? .one(hits[0]) : .several(hits))
        }
        return entries.count == 1 ? .one(entries[0]) : .several(entries)
    }
}
