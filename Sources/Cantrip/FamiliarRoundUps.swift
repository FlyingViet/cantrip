import Foundation

// Familiar notifications go through Pip. An urgent note from a bot set to "knock" notifies right
// away while HomeSuggestions' daily budget allows it (at most `dailyPushLimit` a day, never in quiet
// hours). Every other note waits for one of Pip's round-ups:
//   - morning, at the end of quiet hours (8 AM): carries every held note, one notification;
//   - evening, at the start of quiet hours (10 PM): shown in the app only, never a notification,
//     and the notes stay held for the morning.
// Quiet hours and the daily limit are HomeSuggestions' own settings, so Home and Familiar share one
// budget per island (per Cantrip host).

/// How much a Familiar bot may get the owner's attention on its own.
enum FamiliarAutonomy: String, Codable, CaseIterable, Sendable {
    /// Urgent notes may notify right away, within the island's daily limit; otherwise round-up.
    case knock
    /// Every note waits for Pip's next round-up.
    case roundUps
    /// Notes stay in the app's suggestions; no notifications, not in round-ups.
    case quiet

    static let fallback: FamiliarAutonomy = .knock
}

struct FamiliarNote: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var botKey: String
    /// Already redacted when the suggestion is private.
    var title: String
    var body: String
    var createdAt: Date
}

struct FamiliarRoundUp: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case morning, evening }
    var id: UUID
    var kind: Kind
    var day: String
    var at: Date
    var notes: [FamiliarNote]
    var pushed: Bool
}

struct FamiliarRoundUpState: Codable, Equatable, Sendable {
    var held: [FamiliarNote] = []
    var lastMorning: String?
    var lastEvening: String?
    var recent: [FamiliarRoundUp] = []
    var autonomy: [String: FamiliarAutonomy] = [:]

    static let maximumHeld = 50
    static let maximumRecent = 6
}

/// The pure part: which round-up is due and what it carries. `claim` asks the shared push budget
/// (HomeSuggestions) for one notification and returns false in quiet hours or past the limit.
enum FamiliarRoundUpPolicy {
    static let pipKey = "pip"

    static func dayStamp(_ date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func hold(_ note: FamiliarNote, in state: inout FamiliarRoundUpState) {
        state.held.removeAll { $0.id == note.id }
        state.held.append(note)
        if state.held.count > FamiliarRoundUpState.maximumHeld {
            state.held.removeFirst(state.held.count - FamiliarRoundUpState.maximumHeld)
        }
    }

    static func due(_ state: inout FamiliarRoundUpState, quietStart: Int, quietEnd: Int, isQuiet: Bool,
                    now: Date, calendar: Calendar, claim: () -> Bool) -> FamiliarRoundUp? {
        let today = dayStamp(now, calendar: calendar)
        let hour = calendar.component(.hour, from: now)
        if !isQuiet, hour >= quietEnd, state.lastMorning != today {
            state.lastMorning = today
            let notes = state.held
            state.held = []
            let pushed = !notes.isEmpty && claim()
            return record(.init(id: UUID(), kind: .morning, day: today, at: now, notes: notes, pushed: pushed), in: &state)
        }
        if isQuiet, hour >= quietStart, state.lastEvening != today {
            state.lastEvening = today
            return record(.init(id: UUID(), kind: .evening, day: today, at: now, notes: state.held, pushed: false), in: &state)
        }
        return nil
    }

    private static func record(_ roundUp: FamiliarRoundUp, in state: inout FamiliarRoundUpState) -> FamiliarRoundUp {
        state.recent.append(roundUp)
        if state.recent.count > FamiliarRoundUpState.maximumRecent {
            state.recent.removeFirst(state.recent.count - FamiliarRoundUpState.maximumRecent)
        }
        return roundUp
    }

    static func message(_ roundUp: FamiliarRoundUp, pip: String) -> (title: String, body: String) {
        let title = roundUp.kind == .morning ? "\(pip)’s morning round-up" : "\(pip)’s evening round-up"
        let notes = roundUp.notes
        switch notes.count {
        case 0: return (title, roundUp.kind == .morning ? "Nothing new overnight." : "Nothing waiting tonight.")
        case 1: return (title, notes[0].title)
        default:
            let shown = notes.prefix(3).map(\.title).joined(separator: " · ")
            let more = notes.count > 3 ? " and \(notes.count - 3) more" : ""
            return (title, "\(notes.count) notes: \(shown)\(more)")
        }
    }
}

@MainActor
final class FamiliarRoundUps {
    static let shared = FamiliarRoundUps()

    private(set) var state = FamiliarRoundUpState()
    private var loaded = false
    private(set) var storageError: String?
    let fileURL: URL
    var suggestions: HomeSuggestions = .shared
    var agents: () -> [SpecialistAgent] = { SpecialistAgentStore.shared.agents }
    var pipName: () -> String = { MascotLibrary.shared.profile().name }
    /// Sends one Familiar notification (title, body, round-up id).
    var onNotify: ((_ title: String, _ body: String, _ id: UUID) -> Void)?

    init(fileURL: URL = CantripHomeStore.rootDirectory.appendingPathComponent("familiar-roundups.json")) {
        self.fileURL = fileURL
    }

    func reset(loading: Bool = false) {
        state = FamiliarRoundUpState()
        loaded = loading
        storageError = nil
    }

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        do {
            state = try PrivateFile.read(FamiliarRoundUpState.self, from: fileURL) ?? FamiliarRoundUpState()
        } catch {
            storageError = "Cantrip couldn't read Familiar's round-ups."
            Log.write("familiar: familiar-roundups.json unreadable: \(error.localizedDescription)")
        }
    }

    private func save() throws {
        guard storageError == nil else {
            throw CantripHomeError(503, "Cantrip couldn't read Familiar's round-ups, so it won't overwrite them.")
        }
        try PrivateFile.write(state, to: fileURL)
    }

    /// Hooks HomeSuggestions up to the round-ups: who a note belongs to, and where held notes go.
    func attach() {
        suggestions.noteAutonomy = { [weak self] item in
            guard let self else { return .fallback }
            return self.autonomy(for: self.botKey(for: item))
        }
        suggestions.onHighUrgencySuggestionHeld = { [weak self] item, title, body in
            self?.hold(item, title: title, body: body)
        }
    }

    // MARK: Autonomy

    /// A note belongs to the bot that owns the task that produced it; everything else is Pip's.
    func botKey(for item: HomeSuggestion) -> String {
        guard let task = item.sourceTaskID,
              let owner = agents().first(where: { $0.ownedTaskIDs.contains(task) }) else { return FamiliarRoundUpPolicy.pipKey }
        return owner.id.uuidString
    }

    func autonomy(for key: String) -> FamiliarAutonomy {
        ensureLoaded()
        return state.autonomy[key] ?? .fallback
    }

    func setAutonomy(_ level: FamiliarAutonomy, for key: String) throws {
        ensureLoaded()
        guard key == FamiliarRoundUpPolicy.pipKey || agents().contains(where: { $0.id.uuidString == key }) else {
            throw CantripHomeError(404, "No such bot.")
        }
        if level == .fallback { state.autonomy[key] = nil } else { state.autonomy[key] = level }
        try save()
    }

    // MARK: Notes and round-ups

    func hold(_ item: HomeSuggestion, title: String, body: String) {
        ensureLoaded()
        FamiliarRoundUpPolicy.hold(.init(id: item.id, botKey: botKey(for: item), title: title, body: body,
                                         createdAt: item.createdAt), in: &state)
        do { try save() } catch { Log.write("familiar: couldn't save a held note: \(error.localizedDescription)") }
    }

    /// Runs the round-up that is due, if any. Called from the Home background runner's tick.
    @discardableResult
    func tick(now: Date = Date(), calendar: Calendar = .current) -> FamiliarRoundUp? {
        ensureLoaded()
        guard storageError == nil else { return nil }
        let config = suggestions.config
        let quiet = suggestions.isInQuietHours(now: now, calendar: calendar)
        guard let roundUp = FamiliarRoundUpPolicy.due(
            &state, quietStart: config.quietHoursStart, quietEnd: config.quietHoursEnd, isQuiet: quiet,
            now: now, calendar: calendar, claim: { suggestions.claimPush(now: now, calendar: calendar) }
        ) else { return nil }
        do { try save() } catch { Log.write("familiar: couldn't save a round-up: \(error.localizedDescription)") }
        Log.write("familiar: \(roundUp.kind.rawValue) round-up notes=\(roundUp.notes.count) pushed=\(roundUp.pushed)")
        if roundUp.pushed {
            let message = FamiliarRoundUpPolicy.message(roundUp, pip: pipName())
            onNotify?(message.title, message.body, roundUp.id)
        }
        return roundUp
    }

    func snapshot(now: Date = Date(), calendar: Calendar = .current) -> [String: Any] {
        ensureLoaded()
        let config = suggestions.config
        let iso = ISO8601DateFormatter()
        let pip = pipName()
        let recent: [[String: Any]] = state.recent.reversed().map { r in
            let m = FamiliarRoundUpPolicy.message(r, pip: pip)
            return ["id": r.id.uuidString, "kind": r.kind.rawValue, "at": iso.string(from: r.at),
                    "title": m.title, "body": m.body, "notes": r.notes.count, "pushed": r.pushed]
        }
        var autonomy: [String: String] = [:]
        for (key, level) in state.autonomy { autonomy[key] = level.rawValue }
        return [
            "morningHour": config.quietHoursEnd,
            "eveningHour": config.quietHoursStart,
            "dailyLimit": config.dailyPushLimit,
            "sentToday": suggestions.pushesSent(now: now, calendar: calendar),
            "held": state.held.count,
            "recent": recent,
            "autonomy": autonomy,
            "defaultAutonomy": FamiliarAutonomy.fallback.rawValue,
        ]
    }
}

// MARK: - HTTP Routes (`/api/v1/familiar/roundups`)

extension RemoteControlServer {
    @MainActor
    func handleFamiliarRoundUps(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let roundUps = FamiliarRoundUps.shared
        let path = String(request.path.split(separator: "?")[0])
        if path == "/api/v1/familiar/roundups" {
            guard request.method == "GET" else { sendError(405, "method not allowed", on: connection); return }
            sendJSON(roundUps.snapshot(), on: connection)
            return
        }
        if path == "/api/v1/familiar/roundups/autonomy" {
            guard request.method == "POST", let body = json,
                  let bot = body["bot"] as? String, !bot.isEmpty, bot.count <= 64,
                  let raw = body["level"] as? String, let level = FamiliarAutonomy(rawValue: raw) else {
                sendError(400, "POST {\"bot\": id, \"level\": knock|roundUps|quiet}.", on: connection)
                return
            }
            do {
                try roundUps.setAutonomy(level, for: bot)
                sendJSON(roundUps.snapshot(), on: connection)
            } catch let error as CantripHomeError {
                sendError(error.status, error.message, on: connection)
            } catch {
                sendError(500, error.localizedDescription, on: connection)
            }
            return
        }
        sendError(404, "not found", on: connection)
    }
}
