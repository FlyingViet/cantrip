import Foundation
import Combine

// MARK: - Illustrated Companion Mascot Catalog (Public-Safe)

struct FamiliarMascotPreset: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var species: String
    var defaultAccent: String
    var accessory: String
    var roleHint: String
}

enum FamiliarMascotCatalog {
    static let presets: [FamiliarMascotPreset] = [
        .init(id: "fox", name: "Luma Fox", species: "fox", defaultAccent: "#F59E6C", accessory: "sparkle", roleHint: "Familiar Concierge"),
        .init(id: "owl", name: "Sage Owl", species: "owl", defaultAccent: "#34D399", accessory: "glasses", roleHint: "Finance & Ledger"),
        .init(id: "bear", name: "Nova Bear", species: "bear", defaultAccent: "#8B5CF6", accessory: "headphones", roleHint: "Ops & Analytics"),
        .init(id: "shiba", name: "Sunny Shiba", species: "shiba", defaultAccent: "#FB923C", accessory: "sparkle", roleHint: "Growth & Marketing"),
        .init(id: "otter", name: "Sky Otter", species: "otter", defaultAccent: "#38BDF8", accessory: "compass", roleHint: "Travel & Trips"),
        .init(id: "cat", name: "Plum Cat", species: "cat", defaultAccent: "#C084FC", accessory: "leaf", roleHint: "Home & Living"),
        .init(id: "panda", name: "Amber Panda", species: "panda", defaultAccent: "#FBBF24", accessory: "briefcase", roleHint: "Career & Planning"),
        .init(id: "bunny", name: "Mint Bunny", species: "bunny", defaultAccent: "#2DD4BF", accessory: "heart", roleHint: "Wellness & Daily"),
        .init(id: "bot", name: "Relay Bot", species: "bot", defaultAccent: "#64748B", accessory: "terminal", roleHint: "Cantrip Coding Hub"),
    ]

    static func defaultMascotID(for agent: SpecialistAgent) -> String {
        if let explicit = agent.mascotID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        if agent.canAccessCodingProjects { return "bot" }
        let hay = "\(agent.name) \(agent.subtitle) \(agent.icon)".lowercased()
        if hay.contains("finance") || hay.contains("bill") || hay.contains("budget") || hay.contains("credit") { return "owl" }
        if hay.contains("travel") || hay.contains("flight") || hay.contains("trip") || hay.contains("airplane") { return "otter" }
        if hay.contains("growth") || hay.contains("market") || hay.contains("social") || hay.contains("promo") { return "shiba" }
        if hay.contains("ops") || hay.contains("metric") || hay.contains("analytic") || hay.contains("waveform") { return "bear" }
        if hay.contains("home") || hay.contains("smart") || hay.contains("house") || hay.contains("server") { return "cat" }
        if hay.contains("career") || hay.contains("work") || hay.contains("briefcase") || hay.contains("plan") { return "panda" }
        if hay.contains("health") || hay.contains("fitness") || hay.contains("wellness") { return "bunny" }
        return "fox"
    }
}

// MARK: - Mascot Team Group Chat Models

struct FamiliarSharedContextMetric: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var key: String
    var value: String
    var tone: String?

    init(id: String = UUID().uuidString, key: String, value: String, tone: String? = nil) {
        self.id = id
        self.key = key
        self.value = value
        self.tone = tone
    }
}

struct FamiliarSharedContext: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var chipLabel: String
    var title: String
    var fromAgentName: String
    var recipientNames: [String]
    var sources: [String]
    var metrics: [FamiliarSharedContextMetric]
    var notes: String?
    var createdAt: Date

    init(
        id: String = UUID().uuidString,
        chipLabel: String,
        title: String,
        fromAgentName: String,
        recipientNames: [String] = [],
        sources: [String] = [],
        metrics: [FamiliarSharedContextMetric] = [],
        notes: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.chipLabel = chipLabel
        self.title = title
        self.fromAgentName = fromAgentName
        self.recipientNames = recipientNames
        self.sources = sources
        self.metrics = metrics
        self.notes = notes
        self.createdAt = createdAt
    }
}

struct FamiliarTeamAction: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var kind: String // "approve", "edit", "keep_discussing", "open_space"
    var style: String // "primary", "secondary"
    var payload: String?
    var resolvedState: String? // "approved", "dismissed", nil
}

struct FamiliarTeamMessage: Codable, Equatable, Identifiable, Sendable {
    enum SenderKind: String, Codable, Equatable, Sendable {
        case user
        case agent
        case familiarConsensus
        case system
    }

    var id: UUID
    var roomID: UUID
    var senderKind: SenderKind
    var senderAgentID: UUID?
    var senderName: String
    var senderMascotID: String
    var senderAccent: String
    var text: String
    var timestamp: Date
    var replyToMessageID: UUID?
    var replyToAuthor: String?
    var replyToExcerpt: String?
    var sharedContext: FamiliarSharedContext?
    var actions: [FamiliarTeamAction]
    var hopIndex: Int

    init(
        id: UUID = UUID(),
        roomID: UUID,
        senderKind: SenderKind,
        senderAgentID: UUID? = nil,
        senderName: String,
        senderMascotID: String = "fox",
        senderAccent: String = "#A855F7",
        text: String,
        timestamp: Date = Date(),
        replyToMessageID: UUID? = nil,
        replyToAuthor: String? = nil,
        replyToExcerpt: String? = nil,
        sharedContext: FamiliarSharedContext? = nil,
        actions: [FamiliarTeamAction] = [],
        hopIndex: Int = 0
    ) {
        self.id = id
        self.roomID = roomID
        self.senderKind = senderKind
        self.senderAgentID = senderAgentID
        self.senderName = senderName
        self.senderMascotID = senderMascotID
        self.senderAccent = senderAccent
        self.text = text
        self.timestamp = timestamp
        self.replyToMessageID = replyToMessageID
        self.replyToAuthor = replyToAuthor
        self.replyToExcerpt = replyToExcerpt
        self.sharedContext = sharedContext
        self.actions = actions
        self.hopIndex = hopIndex
    }
}

struct FamiliarTeamRoom: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    var memberAgentIDs: [UUID]
    /// Mascots currently speaking/active in this room (invited to respond).
    var speakingAgentIDs: [UUID]
    /// Mascots explicitly muted/quiet (zero tokens consumed).
    var mutedAgentIDs: [UUID]
    var pinnedSpaceID: UUID?
    var isDirectMessage: Bool
    var maxHops: Int
    var messages: [FamiliarTeamMessage]
    /// Every message ever posted here (user and bots). `messages` keeps only the newest
    /// `maximumMessagesPerRoom`, so Familiar's island level reads this running count instead.
    var messageTotal: Int?
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        subtitle: String = "",
        icon: String = "sparkles",
        accent: String = "#A855F7",
        memberAgentIDs: [UUID] = [],
        speakingAgentIDs: [UUID] = [],
        mutedAgentIDs: [UUID] = [],
        pinnedSpaceID: UUID? = nil,
        isDirectMessage: Bool = false,
        maxHops: Int = 2,
        messages: [FamiliarTeamMessage] = [],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.icon = icon
        self.accent = accent
        self.memberAgentIDs = memberAgentIDs
        self.speakingAgentIDs = speakingAgentIDs
        self.mutedAgentIDs = mutedAgentIDs
        self.pinnedSpaceID = pinnedSpaceID
        self.isDirectMessage = isDirectMessage
        self.maxHops = min(6, max(1, maxHops))
        self.messages = messages
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct FamiliarTeamDocument: Codable, Equatable {
    var version = 1
    var revision = UUID()
    var rooms: [FamiliarTeamRoom] = []
}

// MARK: - Concise Response Parser & Zero-Token Presence Filter

enum FamiliarTeamProtocol {
    static let defaultMaxHops = 2
    static let maxBubbleCharacters = 260

    struct AgentTurnReply: Sendable {
        var text: String
        var sharedContext: FamiliarSharedContext?
        var mentionsAgentIDs: [UUID]
    }

    /// Selects ONLY active/speaking or explicitly @mentioned agents; muted/quiet agents are skipped
    /// completely so they consume zero tokens.
    static func respondingAgents(
        in room: FamiliarTeamRoom,
        userText: String,
        availableAgents: [SpecialistAgent]
    ) -> [SpecialistAgent] {
        let personal = availableAgents.filter { room.memberAgentIDs.contains($0.id) }
        let lowerText = userText.lowercased()
        let muted = Set(room.mutedAgentIDs)
        let speaking = Set(room.speakingAgentIDs)
        let members = Set(room.memberAgentIDs)

        // 1. Explicitly @mentioned agents (unless muted) always respond first.
        var selected: [SpecialistAgent] = []
        var seen = Set<UUID>()
        for agent in personal where !muted.contains(agent.id) {
            let firstWord = agent.name.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
            let fullHandle = "@\(agent.name.lowercased())"
            let shortHandle = firstWord.isEmpty ? "" : "@\(firstWord)"
            if lowerText.contains(fullHandle) || (!shortHandle.isEmpty && lowerText.contains(shortHandle)) {
                if seen.insert(agent.id).inserted { selected.append(agent) }
            }
        }

        // 2. Active/speaking agents in this room participate next (quiet/uninvited agents cost 0 tokens).
        for agent in personal where speaking.contains(agent.id) && !muted.contains(agent.id) {
            if seen.insert(agent.id).inserted { selected.append(agent) }
        }

        // 3. In a 1:1 DM room, if no speaking ID was explicitly set yet, the DM partner responds.
        if room.isDirectMessage, selected.isEmpty {
            for agent in personal where members.contains(agent.id) && !muted.contains(agent.id) {
                if seen.insert(agent.id).inserted { selected.append(agent) }
            }
        }
        return selected
    }

    /// Trims verbose agent prose down to a clean, scannable 1–2 line Team bubble.
    static func conciseBubbleText(_ raw: String) -> String {
        let stripped = raw
            .replacingOccurrences(of: #"(?s)```.*?```"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.count > maxBubbleCharacters else { return stripped }
        let prefix = stripped.prefix(maxBubbleCharacters)
        if let dot = prefix.lastIndex(of: "."), prefix.distance(from: prefix.startIndex, to: dot) > 90 {
            return String(prefix[...dot])
        }
        if let space = prefix.lastIndex(of: " ") {
            return String(prefix[..<space]) + "…"
        }
        return String(prefix) + "…"
    }

    /// Parses an optional trailing `shared-context` JSON block out of a specialist's reply.
    static func parseAgentReply(
        raw: String,
        agent: SpecialistAgent,
        recipients: [SpecialistAgent],
        now: Date = Date()
    ) -> AgentTurnReply {
        var text = raw
        var context: FamiliarSharedContext?
        let payloads = InlineCanvasBlock.extractNamedBlocks(from: &text, tags: ["shared-context", "cantrip-context"])
        if let first = payloads.first,
           let json = try? JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any] {
            let chipLabel = (json["chipLabel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (json["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sources = (json["sources"] as? [String]) ?? agent.allowedMCPServers
            let notes = (json["notes"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let metrics: [FamiliarSharedContextMetric] = ((json["metrics"] as? [[String: Any]]) ?? []).compactMap { item in
                guard let k = item["key"] as? String, let v = item["value"] as? String, !k.isEmpty, !v.isEmpty else { return nil }
                return FamiliarSharedContextMetric(key: String(k.prefix(48)), value: String(v.prefix(64)), tone: item["tone"] as? String)
            }
            if !metrics.isEmpty || !(notes ?? "").isEmpty {
                let recipientNames = recipients.map(\.name)
                let label = (chipLabel?.isEmpty == false ? chipLabel! : nil)
                    ?? "Shared context · \(metrics.count) metric\(metrics.count == 1 ? "" : "s")"
                context = FamiliarSharedContext(
                    chipLabel: String(label.prefix(96)),
                    title: String((title?.isEmpty == false ? title! : "Shared Agent Context").prefix(80)),
                    fromAgentName: agent.name,
                    recipientNames: recipientNames,
                    sources: sources,
                    metrics: metrics,
                    notes: notes.map { String($0.prefix(600)) },
                    createdAt: now
                )
            }
        }
        let cleanText = conciseBubbleText(text)
        let lower = cleanText.lowercased()
        let mentioned = recipients.compactMap { other -> UUID? in
            let first = other.name.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
            if lower.contains("@\(other.name.lowercased())") || (!first.isEmpty && lower.contains("@\(first)")) {
                return other.id
            }
            return nil
        }
        return AgentTurnReply(text: cleanText, sharedContext: context, mentionsAgentIDs: mentioned)
    }

    static func roomConsultPrompt(
        room: FamiliarTeamRoom,
        userText: String,
        priorBubbles: [FamiliarTeamMessage],
        agent: SpecialistAgent,
        peers: [SpecialistAgent]
    ) -> String {
        let history = priorBubbles.suffix(6).map { msg in
            "- \(msg.senderName): \(msg.text)"
        }.joined(separator: "\n")
        let peerNames = peers.map { "@\($0.name)" }.joined(separator: ", ")
        return """
        You are participating in Familiar's Mascot Team Room "\(room.name)" as @\(agent.name).
        Peers active in this room: \(peerNames.isEmpty ? "none" : peerNames).
        User asked: \(userText)
        \(history.isEmpty ? "" : "Recent room replies:\n\(history)\n")
        Rules:
        1. Reply in 1–2 concise, natural sentences (max 240 characters). No markdown tables or essays.
        2. If you looked up structured numbers or records from your scoped tools, append ONE fenced `shared-context` JSON block with `chipLabel`, `title`, `sources`, and `metrics` (`[{"key":"...","value":"...","tone":"positive|warning|neutral"}]`) so teammates and the user can inspect full data in one tap.
        3. Only @mention one active peer if you need their quick check.
        """
    }
}

// MARK: - Familiar Team Store (`familiar-team.json`)

@MainActor
final class FamiliarTeamStore: ObservableObject {
    static let shared = FamiliarTeamStore()
    static let maximumRooms = 24
    static let maximumMessagesPerRoom = 120

    @Published private(set) var rooms: [FamiliarTeamRoom] = []
    @Published private(set) var revision = UUID()

    let fileURL: URL

    /// Pluggable agent responder (defaults to live read-only `TabAskChild` consults via `SessionManager`).
    var agentResponder: ((_ agent: SpecialistAgent, _ prompt: String, _ hopDepth: Int) async -> String?)?

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? CantripHomeStore.rootDirectory.appendingPathComponent("familiar-team.json")
        load()
    }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            rooms = []
            return
        }
        do {
            if let doc = try PrivateFile.read(FamiliarTeamDocument.self, from: fileURL, decoder: Self.decoder()) {
                // Rooms saved before the running count existed start from what they still hold.
                rooms = doc.rooms.map { room in
                    var room = room
                    if room.messageTotal == nil { room.messageTotal = room.messages.count }
                    return room
                }
                revision = doc.revision
            }
        } catch {
            Log.write("familiar-team: failed to read \(fileURL.path): \(error.localizedDescription)")
        }
    }

    private func persist() throws {
        revision = UUID()
        let doc = FamiliarTeamDocument(version: 1, revision: revision, rooms: rooms)
        try PrivateFile.write(doc, to: fileURL, encoder: Self.encoder())
    }

    /// Ensures there is at least one default group room seeded from real personal agents (zero fake data).
    func ensureDefaultRoom(agents: [SpecialistAgent]) {
        guard rooms.isEmpty else { return }
        let personal = agents.filter { !$0.canAccessCodingProjects && $0.isFamiliarBot != true }
        let initialSpeaking = Array(personal.prefix(3).map(\.id))
        let room = FamiliarTeamRoom(
            name: "Team Room",
            subtitle: personal.isEmpty ? "Invite specialist mascots to collaborate" : "\(personal.count) companions available",
            icon: "sparkles",
            accent: "#A855F7",
            memberAgentIDs: personal.map(\.id),
            speakingAgentIDs: initialSpeaking,
            mutedAgentIDs: [],
            pinnedSpaceID: nil,
            isDirectMessage: false,
            maxHops: FamiliarTeamProtocol.defaultMaxHops
        )
        rooms = [room]
        try? persist()
    }

    func room(id: UUID) -> FamiliarTeamRoom? {
        rooms.first { $0.id == id }
    }

    @discardableResult
    func createRoom(
        name: String,
        subtitle: String = "",
        icon: String = "sparkles",
        accent: String = "#A855F7",
        memberAgentIDs: [UUID],
        speakingAgentIDs: [UUID]? = nil,
        pinnedSpaceID: UUID? = nil,
        isDirectMessage: Bool = false,
        now: Date = Date()
    ) throws -> FamiliarTeamRoom {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 60 else {
            throw CantripHomeError(400, "Room name must be 1 to 60 characters.")
        }
        guard rooms.count < Self.maximumRooms else {
            throw CantripHomeError(400, "Maximum Team Rooms reached (\(Self.maximumRooms)).")
        }
        let uniqueMembers = Array(NSOrderedSet(array: memberAgentIDs)) as? [UUID] ?? memberAgentIDs
        let speaking = speakingAgentIDs ?? (isDirectMessage ? uniqueMembers : Array(uniqueMembers.prefix(3)))
        let room = FamiliarTeamRoom(
            name: trimmed,
            subtitle: String(subtitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100)),
            icon: icon.isEmpty ? "sparkles" : icon,
            accent: SpecialistAgent.validatedAccent(accent) ?? "#A855F7",
            memberAgentIDs: uniqueMembers,
            speakingAgentIDs: speaking,
            mutedAgentIDs: [],
            pinnedSpaceID: pinnedSpaceID,
            isDirectMessage: isDirectMessage,
            maxHops: FamiliarTeamProtocol.defaultMaxHops,
            createdAt: now,
            updatedAt: now
        )
        rooms.insert(room, at: 0)
        try persist()
        return room
    }

    @discardableResult
    func updateRoom(
        id: UUID,
        name: String? = nil,
        subtitle: String? = nil,
        memberAgentIDs: [UUID]? = nil,
        speakingAgentIDs: [UUID]? = nil,
        mutedAgentIDs: [UUID]? = nil,
        pinnedSpaceID: UUID?? = nil,
        now: Date = Date()
    ) throws -> FamiliarTeamRoom {
        guard let idx = rooms.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed.count <= 60 else {
                throw CantripHomeError(400, "Room name must be 1 to 60 characters.")
            }
            rooms[idx].name = trimmed
        }
        if let subtitle {
            rooms[idx].subtitle = String(subtitle.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        }
        if let memberAgentIDs { rooms[idx].memberAgentIDs = memberAgentIDs }
        if let speakingAgentIDs { rooms[idx].speakingAgentIDs = speakingAgentIDs }
        if let mutedAgentIDs { rooms[idx].mutedAgentIDs = mutedAgentIDs }
        if let pinnedSpaceID { rooms[idx].pinnedSpaceID = pinnedSpaceID }
        rooms[idx].updatedAt = now
        try persist()
        return rooms[idx]
    }

    /// Toggles a mascot between Speaking (invited) and Quiet (zero tokens).
    @discardableResult
    func setMascotPresence(roomID: UUID, agentID: UUID, speaking: Bool, muted: Bool = false, now: Date = Date()) throws -> FamiliarTeamRoom {
        guard let idx = rooms.firstIndex(where: { $0.id == roomID }) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        if !rooms[idx].memberAgentIDs.contains(agentID) {
            rooms[idx].memberAgentIDs.append(agentID)
        }
        rooms[idx].speakingAgentIDs.removeAll { $0 == agentID }
        rooms[idx].mutedAgentIDs.removeAll { $0 == agentID }
        if muted {
            rooms[idx].mutedAgentIDs.append(agentID)
        } else if speaking {
            rooms[idx].speakingAgentIDs.append(agentID)
        }
        rooms[idx].updatedAt = now
        try persist()
        return rooms[idx]
    }

    func deleteRoom(id: UUID) throws {
        guard let idx = rooms.firstIndex(where: { $0.id == id }) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        rooms.remove(at: idx)
        try persist()
    }

    /// Posts a user message and orchestrates ONLY active/mentioned mascots up to `hopLimit`
    /// (default `room.maxHops == 2`), then appends a concise Familiar Consensus action bubble.
    func postUserMessage(
        roomID: UUID,
        text: String,
        agents: [SpecialistAgent],
        hopLimit: Int? = nil,
        now: Date = Date()
    ) async throws -> FamiliarTeamRoom {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4_000 else {
            throw CantripHomeError(400, "Message must be 1 to 4,000 characters.")
        }
        try FamiliarBotNotebook.checkText(trimmed)
        guard let idx = rooms.firstIndex(where: { $0.id == roomID }) else {
            throw CantripHomeError(404, "Team room not found.")
        }

        let userMsg = FamiliarTeamMessage(
            roomID: roomID,
            senderKind: .user,
            senderName: "You",
            senderMascotID: "user",
            senderAccent: "#B34DFF",
            text: trimmed,
            timestamp: now,
            hopIndex: 0
        )
        appendMessage(userMsg, toIndex: idx)
        try persist()

        let roomSnapshot = rooms[idx]
        let responders = FamiliarTeamProtocol.respondingAgents(
            in: roomSnapshot,
            userText: trimmed,
            availableAgents: agents
        )
        let allowedHops = min(6, max(1, hopLimit ?? roomSnapshot.maxHops))
        return try await runBoundedHops(
            roomID: roomID,
            userText: trimmed,
            responders: responders,
            hopBudget: allowedHops,
            startingHop: 1,
            now: now
        )
    }

    /// Grants +2 extra hops when the user explicitly taps "Keep discussing".
    func continueDiscussion(roomID: UUID, agents: [SpecialistAgent], now: Date = Date()) async throws -> FamiliarTeamRoom {
        guard let room = room(id: roomID) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        let lastUserPrompt = room.messages.last(where: { $0.senderKind == .user })?.text ?? "Continue the team discussion."
        let responders = FamiliarTeamProtocol.respondingAgents(in: room, userText: lastUserPrompt, availableAgents: agents)
        return try await runBoundedHops(
            roomID: roomID,
            userText: lastUserPrompt,
            responders: responders,
            hopBudget: 2,
            startingHop: (room.messages.map(\.hopIndex).max() ?? 0) + 1,
            now: now
        )
    }

    /// Resolves a Familiar Consensus action (`approve`, `edit`, `keep_discussing`).
    @discardableResult
    func resolveAction(roomID: UUID, messageID: UUID, actionID: String, now: Date = Date()) throws -> FamiliarTeamRoom {
        guard let rIdx = rooms.firstIndex(where: { $0.id == roomID }),
              let mIdx = rooms[rIdx].messages.firstIndex(where: { $0.id == messageID }),
              let aIdx = rooms[rIdx].messages[mIdx].actions.firstIndex(where: { $0.id == actionID }) else {
            throw CantripHomeError(404, "Team action not found.")
        }
        let action = rooms[rIdx].messages[mIdx].actions[aIdx]
        rooms[rIdx].messages[mIdx].actions[aIdx].resolvedState = action.kind == "approve" ? "approved" : "done"
        rooms[rIdx].updatedAt = now
        try persist()
        return rooms[rIdx]
    }

    private func runBoundedHops(
        roomID: UUID,
        userText: String,
        responders: [SpecialistAgent],
        hopBudget: Int,
        startingHop: Int,
        now: Date
    ) async throws -> FamiliarTeamRoom {
        guard let idx = rooms.firstIndex(where: { $0.id == roomID }) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        guard !responders.isEmpty else {
            let note = FamiliarTeamMessage(
                roomID: roomID,
                senderKind: .familiarConsensus,
                senderName: "Familiar",
                senderMascotID: "fox",
                senderAccent: "#F59E6C",
                text: "No mascots are active in this room yet — tap any mascot above to invite them to speak.",
                timestamp: now,
                hopIndex: startingHop
            )
            appendMessage(note, toIndex: idx)
            try persist()
            return rooms[idx]
        }

        // Cap participating turns strictly to `hopBudget` (max 2 automatic agent-to-agent hops by default).
        let participating = Array(responders.prefix(max(1, min(responders.count, hopBudget + 1))))
        var priorAgentMessages: [FamiliarTeamMessage] = []
        var usedHops = 0

        for (turnIdx, agent) in participating.enumerated() {
            if turnIdx > 0 && usedHops >= hopBudget { break }
            guard let liveIdx = rooms.firstIndex(where: { $0.id == roomID }) else { break }
            let roomCopy = rooms[liveIdx]
            guard roomCopy.memberAgentIDs.contains(agent.id), !roomCopy.mutedAgentIDs.contains(agent.id) else { continue }
            let prompt = FamiliarTeamProtocol.roomConsultPrompt(
                room: roomCopy,
                userText: userText,
                priorBubbles: priorAgentMessages,
                agent: agent,
                peers: participating.filter { $0.id != agent.id }
            )
            let rawReply: String?
            if let custom = agentResponder {
                rawReply = await custom(agent, prompt, turnIdx)
            } else {
                rawReply = nil
            }
            guard let rawReply, !rawReply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let destination = rooms.firstIndex(where: { $0.id == roomID }),
                  rooms[destination].memberAgentIDs.contains(agent.id),
                  !rooms[destination].mutedAgentIDs.contains(agent.id) else {
                continue
            }
            try FamiliarBotNotebook.checkText(rawReply)
            let parsed = FamiliarTeamProtocol.parseAgentReply(
                raw: rawReply,
                agent: agent,
                recipients: participating.filter { $0.id != agent.id },
                now: now.addingTimeInterval(Double(turnIdx + 1))
            )
            let replyTarget = priorAgentMessages.last
            let bubble = FamiliarTeamMessage(
                roomID: roomID,
                senderKind: .agent,
                senderAgentID: agent.id,
                senderName: agent.name,
                senderMascotID: FamiliarMascotCatalog.defaultMascotID(for: agent),
                senderAccent: agent.accent,
                text: parsed.text,
                timestamp: now.addingTimeInterval(Double(turnIdx + 1)),
                replyToMessageID: replyTarget?.id,
                replyToAuthor: replyTarget?.senderName,
                replyToExcerpt: replyTarget.map { String($0.text.prefix(64)) },
                sharedContext: parsed.sharedContext,
                hopIndex: startingHop + turnIdx
            )
            appendMessage(bubble, toIndex: destination)
            priorAgentMessages.append(bubble)
            if turnIdx > 0 { usedHops += 1 }
        }

        // Familiar Consensus wrap-up bubble when >= 1 agent spoke in a group room.
        if let liveIdx = rooms.firstIndex(where: { $0.id == roomID }),
           !rooms[liveIdx].isDirectMessage,
           !priorAgentMessages.isEmpty {
            let names = priorAgentMessages.map(\.senderName).joined(separator: " & ")
            let summaryText: String
            if priorAgentMessages.count == 1 {
                summaryText = "\(names) weighed in — ready when you want to proceed or pull in another mascot."
            } else {
                summaryText = "Team's aligned (\(names)). Approve to act or keep discussing for another pass."
            }
            let consensus = FamiliarTeamMessage(
                roomID: roomID,
                senderKind: .familiarConsensus,
                senderName: "Familiar · Consensus",
                senderMascotID: "fox",
                senderAccent: "#F59E6C",
                text: summaryText,
                timestamp: now.addingTimeInterval(Double(priorAgentMessages.count + 2)),
                actions: [
                    FamiliarTeamAction(id: "approve-\(UUID().uuidString.prefix(6))", label: "Approve", kind: "approve", style: "primary", payload: userText),
                    FamiliarTeamAction(id: "continue-\(UUID().uuidString.prefix(6))", label: "Keep discussing", kind: "keep_discussing", style: "secondary", payload: nil),
                ],
                hopIndex: startingHop + usedHops
            )
            appendMessage(consensus, toIndex: liveIdx)
        }

        try persist()
        guard let finalRoom = room(id: roomID) else {
            throw CantripHomeError(404, "Team room not found.")
        }
        return finalRoom
    }

    private func appendMessage(_ msg: FamiliarTeamMessage, toIndex idx: Int) {
        rooms[idx].messageTotal = (rooms[idx].messageTotal ?? rooms[idx].messages.count) + 1
        rooms[idx].messages.append(msg)
        if rooms[idx].messages.count > Self.maximumMessagesPerRoom {
            rooms[idx].messages.removeFirst(rooms[idx].messages.count - Self.maximumMessagesPerRoom)
        }
        rooms[idx].updatedAt = msg.timestamp
    }

    func snapshotPayload(agents: [SpecialistAgent]) -> [String: Any] {
        ensureDefaultRoom(agents: agents)
        let enc = Self.encoder()
        let encodedRooms: Any = (try? enc.encode(rooms)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        let encodedMascots: Any = (try? enc.encode(FamiliarMascotCatalog.presets)).flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? []
        return [
            "revision": revision.uuidString,
            "rooms": encodedRooms,
            "mascotCatalog": encodedMascots,
        ]
    }
}

// MARK: - HTTP Routes (`/api/v1/familiar/team`)

extension RemoteControlServer {
    @MainActor
    func handleFamiliarTeam(_ request: HTTPRequest, json: [String: Any]?, on connection: RemoteRequestConnection) {
        let store = FamiliarTeamStore.shared
        let agents = SpecialistAgentStore.shared.agents
        let parts = request.path.split(separator: "?")[0].split(separator: "/").dropFirst(4).map(String.init)
        // parts after `/api/v1/familiar/team`

        // Wire live Mac read-only specialist consult responder when running with a live SessionManager.
        // Each Team room turn runs a top-level read-only consult (hopDepth: 0) while the Team store's
        // own hopBudget caps multi-agent turns cleanly at 2 hops (and nested consults remain blocked).
        if store.agentResponder == nil, let manager = self.manager {
            store.agentResponder = { [weak manager] agent, prompt, _ in
                guard let manager else { return nil }
                do {
                    let ask = try manager.tabAsks.ask(
                        agent.id.uuidString,
                        question: prompt,
                        from: nil,
                        steer: false,
                        hopDepth: 0
                    )
                    // Wait cleanly up to 35s for concise team reply.
                    let deadline = Date().addingTimeInterval(35)
                    while Date() < deadline {
                        if let current = manager.tabAsks.asks[ask.id], current.tracking.status != .running {
                            return current.fullReply ?? current.reply
                        }
                        try? await Task.sleep(for: .milliseconds(250)) // check:allow-timer: bounded poll waiting for read-only tab-ask consult completion
                    }
                    let latest = manager.tabAsks.asks[ask.id]
                    return latest?.fullReply ?? latest?.reply
                } catch {
                    return nil
                }
            }
        }

        if parts.isEmpty {
            guard request.method == "GET" else {
                sendError(405, "method not allowed", on: connection)
                return
            }
            if request.query("revision") == store.revision.uuidString, !store.rooms.isEmpty {
                sendJSON(["unchanged": true, "revision": store.revision.uuidString], on: connection)
                return
            }
            sendJSON(store.snapshotPayload(agents: agents), on: connection)
            return
        }

        if parts == ["rooms"] {
            guard request.method == "POST", let body = json else {
                sendError(405, "Use POST with room metadata.", on: connection)
                return
            }
            let name = (body["name"] as? String) ?? ""
            let subtitle = (body["subtitle"] as? String) ?? ""
            let icon = (body["icon"] as? String) ?? "sparkles"
            let accent = (body["accent"] as? String) ?? "#A855F7"
            let members = ((body["memberAgentIDs"] as? [String]) ?? []).compactMap(UUID.init(uuidString:))
            let speaking = (body["speakingAgentIDs"] as? [String])?.compactMap(UUID.init(uuidString:))
            let pinned = (body["pinnedSpaceID"] as? String).flatMap(UUID.init(uuidString:))
            let isDM = (body["isDirectMessage"] as? Bool) == true
            do {
                _ = try store.createRoom(
                    name: name, subtitle: subtitle, icon: icon, accent: accent,
                    memberAgentIDs: members, speakingAgentIDs: speaking, pinnedSpaceID: pinned, isDirectMessage: isDM
                )
                sendJSON(store.snapshotPayload(agents: agents), status: 201, on: connection)
            } catch let err as CantripHomeError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not create Team room.", on: connection)
            }
            return
        }

        guard parts.count >= 2, parts[0] == "rooms", let roomID = UUID(uuidString: parts[1]) else {
            sendError(404, "Team room not found.", on: connection)
            return
        }

        if parts.count == 2 {
            switch request.method {
            case "PATCH":
                guard let body = json else { sendError(400, "Invalid JSON body.", on: connection); return }
                do {
                    if let toggleAgentID = (body["toggleAgentID"] as? String).flatMap(UUID.init(uuidString:)) {
                        let speaking = (body["speaking"] as? Bool) ?? false
                        let muted = (body["muted"] as? Bool) ?? false
                        _ = try store.setMascotPresence(roomID: roomID, agentID: toggleAgentID, speaking: speaking, muted: muted)
                    } else {
                        let pinned: UUID?? = body.keys.contains("pinnedSpaceID")
                            ? .some((body["pinnedSpaceID"] as? String).flatMap(UUID.init(uuidString:)))
                            : .none
                        _ = try store.updateRoom(
                            id: roomID,
                            name: body["name"] as? String,
                            subtitle: body["subtitle"] as? String,
                            memberAgentIDs: (body["memberAgentIDs"] as? [String])?.compactMap(UUID.init(uuidString:)),
                            speakingAgentIDs: (body["speakingAgentIDs"] as? [String])?.compactMap(UUID.init(uuidString:)),
                            mutedAgentIDs: (body["mutedAgentIDs"] as? [String])?.compactMap(UUID.init(uuidString:)),
                            pinnedSpaceID: pinned
                        )
                    }
                    sendJSON(store.snapshotPayload(agents: agents), on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not update Team room.", on: connection)
                }
            case "DELETE":
                do {
                    try store.deleteRoom(id: roomID)
                    sendJSON(store.snapshotPayload(agents: agents), on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not delete Team room.", on: connection)
                }
            default:
                sendError(405, "method not allowed", on: connection)
            }
            return
        }

        guard parts.count == 3, request.method == "POST" else {
            sendError(404, "not found", on: connection)
            return
        }

        switch parts[2] {
        case "messages":
            guard let text = json?["text"] as? String else {
                sendError(400, "Provide a message text string.", on: connection)
                return
            }
            Task { @MainActor in
                do {
                    _ = try await store.postUserMessage(roomID: roomID, text: text, agents: SpecialistAgentStore.shared.agents)
                    sendJSON(store.snapshotPayload(agents: SpecialistAgentStore.shared.agents), status: 201, on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not deliver Team message.", on: connection)
                }
            }
        case "continue":
            Task { @MainActor in
                do {
                    _ = try await store.continueDiscussion(roomID: roomID, agents: SpecialistAgentStore.shared.agents)
                    sendJSON(store.snapshotPayload(agents: SpecialistAgentStore.shared.agents), on: connection)
                } catch let err as CantripHomeError {
                    sendError(err.status, err.message, on: connection)
                } catch {
                    sendError(500, "Could not continue Team discussion.", on: connection)
                }
            }
        case "actions":
            guard let msgID = (json?["messageID"] as? String).flatMap(UUID.init(uuidString:)),
                  let actionID = json?["actionID"] as? String else {
                sendError(400, "Provide messageID and actionID.", on: connection)
                return
            }
            do {
                _ = try store.resolveAction(roomID: roomID, messageID: msgID, actionID: actionID)
                sendJSON(store.snapshotPayload(agents: agents), on: connection)
            } catch let err as CantripHomeError {
                sendError(err.status, err.message, on: connection)
            } catch {
                sendError(500, "Could not resolve Team action.", on: connection)
            }
        default:
            sendError(404, "not found", on: connection)
        }
    }
}
