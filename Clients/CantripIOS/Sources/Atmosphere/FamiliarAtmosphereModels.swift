import Foundation

// MARK: - Familiar Atmosphere Navigation & Wire Models (Shared iOS / Duo / macOS)

enum FamiliarAtmosphereTab: String, CaseIterable, Identifiable, Sendable {
    case home
    case team
    case spaces
    case connect

    var id: Self { self }

    var title: String {
        switch self {
        case .home: return "Home"
        case .team: return "Team"
        case .spaces: return "Spaces"
        case .connect: return "Connect"
        }
    }

    var symbol: String {
        switch self {
        case .home: return "sparkles"
        case .team: return "person.2.wave.2"
        case .spaces: return "square.grid.2x2"
        case .connect: return "circle.hexagongrid"
        }
    }
}

// MARK: - Tier 3 Inline Live Canvas Wire Model

struct CantripInlineCanvas: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var title: String
    var subtitle: String?
    var kind: String
    var icon: String
    var accent: String
    var html: String
    var css: String
    var js: String
    var initialState: [String: CantripAnyJSON]
    var heightHint: Int
    var createdAt: String?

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
        initialState: [String: CantripAnyJSON] = [:],
        heightHint: Int = 280,
        createdAt: String? = nil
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

    private enum CodingKeys: String, CodingKey {
        case id, title, subtitle, kind, icon, accent, html, css, js, initialState, heightHint, createdAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        title = (try? c.decode(String.self, forKey: .title)) ?? "Interactive Canvas"
        subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        kind = (try? c.decode(String.self, forKey: .kind)) ?? "interactive"
        icon = (try? c.decode(String.self, forKey: .icon)) ?? "sparkles"
        accent = (try? c.decode(String.self, forKey: .accent)) ?? "#A855F7"
        html = (try? c.decode(String.self, forKey: .html)) ?? ""
        css = (try? c.decode(String.self, forKey: .css)) ?? ""
        js = (try? c.decode(String.self, forKey: .js)) ?? ""
        initialState = (try? c.decodeIfPresent([String: CantripAnyJSON].self, forKey: .initialState)) ?? [:]
        heightHint = (try? c.decodeIfPresent(Int.self, forKey: .heightHint)) ?? 280
        createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
    }
}

// MARK: - Mascot Team Group Chat Wire Models

struct FamiliarMascotPresetModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var species: String
    var defaultAccent: String
    var accessory: String
    var roleHint: String
}

struct FamiliarSharedContextMetricModel: Codable, Equatable, Identifiable, Sendable {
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

struct FamiliarSharedContextModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var chipLabel: String
    var title: String
    var fromAgentName: String
    var recipientNames: [String]
    var sources: [String]
    var metrics: [FamiliarSharedContextMetricModel]
    var notes: String?
    var createdAt: String?

    init(
        id: String = UUID().uuidString,
        chipLabel: String,
        title: String,
        fromAgentName: String,
        recipientNames: [String] = [],
        sources: [String] = [],
        metrics: [FamiliarSharedContextMetricModel] = [],
        notes: String? = nil,
        createdAt: String? = nil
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

struct FamiliarTeamActionModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var kind: String
    var style: String
    var payload: String?
    var resolvedState: String?
}

struct FamiliarTeamMessageModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var roomID: String
    var senderKind: String
    var senderAgentID: String?
    var senderName: String
    var senderMascotID: String
    var senderAccent: String
    var text: String
    var timestamp: String
    var replyToMessageID: String?
    var replyToAuthor: String?
    var replyToExcerpt: String?
    var sharedContext: FamiliarSharedContextModel?
    var actions: [FamiliarTeamActionModel]
    var hopIndex: Int

    var parsedTimestamp: Date? {
        CantripCardProgress.date(timestamp)
    }

    var shortTimeLabel: String {
        guard let date = parsedTimestamp else { return "" }
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}

struct FamiliarTeamRoomModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var subtitle: String
    var icon: String
    var accent: String
    var memberAgentIDs: [String]
    var speakingAgentIDs: [String]
    var mutedAgentIDs: [String]
    var pinnedSpaceID: String?
    var isDirectMessage: Bool
    var maxHops: Int
    var messages: [FamiliarTeamMessageModel]
    /// Running count kept by the Mac (older hosts omit it; then only the stored messages count).
    var messageTotal: Int? = nil
    var createdAt: String?
    var updatedAt: String?

    var totalMessages: Int { max(messageTotal ?? 0, messages.count) }
}

struct FamiliarTeamSnapshotResponse: Decodable, Equatable, Sendable {
    var unchanged: Bool?
    var revision: String?
    var rooms: [FamiliarTeamRoomModel]?
    var mascotCatalog: [FamiliarMascotPresetModel]?
}

// MARK: - Plug-and-Play Connect Hub Wire Models

enum FamiliarConnectMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case readOnly
    case askBeforeActing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "Off"
        case .readOnly: return "Read-only"
        case .askBeforeActing: return "Ask first"
        }
    }
}

struct FamiliarConnectServerModel: Codable, Equatable, Identifiable, Sendable {
    var id: String { name }
    var name: String
    var remote: Bool
    var oauth: Bool
    var enabled: Bool
    var source: String
    var credentialsConfigured: Bool
    var health: String
    var healthDetail: String
    var agentPermissions: [String: String]
    var accountLabel: String? = nil
    var authorizedBots: [String]? = nil
    var accountReadOnly: Bool? = nil
    var supportsBots: Bool? = nil

    var displayName: String {
        if let accountLabel { return accountLabel }
        return name.replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .capitalized
    }
}

struct FamiliarConnectCatalogItemModel: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var subtitle: String
    var category: String
    var symbol: String
    var accent: String
    var kind: String
    var defaultPermission: String
    var suggestedServerName: String
    var requiresURL: Bool
    var requiresSecret: Bool
    var secretFieldLabel: String?
    var secretHeaderName: String?
}

struct FamiliarCodingHubStatusModel: Codable, Equatable, Sendable {
    var available: Bool
    var activeTaskCount: Int
    var status: String
    var summary: String
}

struct FamiliarConnectSnapshotModel: Codable, Equatable, Sendable {
    var revision: String
    var updatedAt: String?
    var servers: [FamiliarConnectServerModel]
    var catalog: [FamiliarConnectCatalogItemModel]
    var codingHub: FamiliarCodingHubStatusModel
}

struct FamiliarConnectAddBody: Encodable, Sendable {
    var name: String
    var kind: String
    var url: String
    var authMode: String
    var headerName: String?
    var secretValue: String?
    var defaultAgentIDs: [String]?
    var permissionMode: String?
}

// MARK: - Duo / Mac Right Pane Content

enum FamiliarRightPaneContent: Equatable {
    case space(id: String)
    case canvas(CantripInlineCanvas)
    case sharedContext(FamiliarSharedContextModel)
}

// MARK: - CantripRemoteAPI Extensions

extension CantripRemoteAPI {
    func saveCanvasAsSpace(_ canvas: CantripInlineCanvas) async throws -> CantripSpaceDetail {
        let body = try JSONEncoder().encode(canvas)
        return try await request(path: "/api/v1/home/spaces/from-canvas", method: "POST", body: body)
    }

    func fetchFamiliarTeam(ifChangedFrom revision: String? = nil) async throws -> FamiliarTeamSnapshotResponse {
        var path = "/api/v1/familiar/team"
        if let revision, !revision.isEmpty,
           let encoded = revision.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?revision=\(encoded)"
        }
        return try await request(path: path)
    }

    func createFamiliarTeamRoom(
        name: String,
        subtitle: String = "",
        icon: String = "sparkles",
        accent: String = "#A855F7",
        memberAgentIDs: [String],
        speakingAgentIDs: [String]? = nil,
        pinnedSpaceID: String? = nil,
        isDirectMessage: Bool = false
    ) async throws -> FamiliarTeamSnapshotResponse {
        var dict: [String: Any] = [
            "name": name,
            "subtitle": subtitle,
            "icon": icon,
            "accent": accent,
            "memberAgentIDs": memberAgentIDs,
            "isDirectMessage": isDirectMessage,
        ]
        if let speakingAgentIDs { dict["speakingAgentIDs"] = speakingAgentIDs }
        if let pinnedSpaceID { dict["pinnedSpaceID"] = pinnedSpaceID }
        let body = try JSONSerialization.data(withJSONObject: dict)
        return try await request(path: "/api/v1/familiar/team/rooms", method: "POST", body: body)
    }

    func setFamiliarTeamMascotPresence(
        roomID: String,
        agentID: String,
        speaking: Bool,
        muted: Bool = false
    ) async throws -> FamiliarTeamSnapshotResponse {
        let encoded = try Self.pathComponent(roomID)
        let body = try JSONSerialization.data(withJSONObject: [
            "toggleAgentID": agentID,
            "speaking": speaking,
            "muted": muted,
        ])
        return try await request(path: "/api/v1/familiar/team/rooms/\(encoded)", method: "PATCH", body: body)
    }

    func pinSpaceToFamiliarTeamRoom(roomID: String, spaceID: String?) async throws -> FamiliarTeamSnapshotResponse {
        let encoded = try Self.pathComponent(roomID)
        let dict: [String: Any] = ["pinnedSpaceID": spaceID ?? NSNull()]
        let body = try JSONSerialization.data(withJSONObject: dict)
        return try await request(path: "/api/v1/familiar/team/rooms/\(encoded)", method: "PATCH", body: body)
    }

    func postFamiliarTeamMessage(roomID: String, text: String) async throws -> FamiliarTeamSnapshotResponse {
        let encoded = try Self.pathComponent(roomID)
        let body = try JSONSerialization.data(withJSONObject: ["text": text])
        return try await request(path: "/api/v1/familiar/team/rooms/\(encoded)/messages", method: "POST", body: body)
    }

    func continueFamiliarTeamRoom(roomID: String) async throws -> FamiliarTeamSnapshotResponse {
        let encoded = try Self.pathComponent(roomID)
        return try await request(path: "/api/v1/familiar/team/rooms/\(encoded)/continue", method: "POST", body: Data("{}".utf8))
    }

    func resolveFamiliarTeamAction(roomID: String, messageID: String, actionID: String) async throws -> FamiliarTeamSnapshotResponse {
        let encoded = try Self.pathComponent(roomID)
        let body = try JSONSerialization.data(withJSONObject: [
            "messageID": messageID,
            "actionID": actionID,
        ])
        return try await request(path: "/api/v1/familiar/team/rooms/\(encoded)/actions", method: "POST", body: body)
    }

    func fetchFamiliarConnect() async throws -> FamiliarConnectSnapshotModel {
        try await request(path: "/api/v1/familiar/connect")
    }

    func addFamiliarConnection(_ payload: FamiliarConnectAddBody) async throws -> FamiliarConnectSnapshotModel {
        let body = try JSONEncoder().encode(payload)
        return try await request(path: "/api/v1/familiar/connect/servers", method: "POST", body: body)
    }

    func removeFamiliarConnection(name: String) async throws -> FamiliarConnectSnapshotModel {
        let encoded = try Self.pathComponent(name)
        return try await request(path: "/api/v1/familiar/connect/servers/\(encoded)", method: "DELETE")
    }

    func setFamiliarConnectPermission(agentID: String, server: String, mode: FamiliarConnectMode) async throws -> FamiliarConnectSnapshotModel {
        let body = try JSONSerialization.data(withJSONObject: [
            "agentID": agentID,
            "server": server,
            "mode": mode.rawValue,
        ])
        return try await request(path: "/api/v1/familiar/connect/permissions", method: "POST", body: body)
    }
}

// MARK: - CantripRemoteModel Extensions

extension CantripRemoteModel {
    func saveCanvasAsSpace(_ canvas: CantripInlineCanvas) async throws -> CantripSpaceDetail {
        guard isConfigured else { throw CantripRemoteError.rejected("Not paired to a Cantrip Mac.") }
        let detail = try await performAuthenticated(allowFallback: false) { try await $0.saveCanvasAsSpace(canvas) }
        if !homeSpaces.contains(where: { $0.id == detail.space.id }) {
            homeSpaces.insert(detail.space, at: 0)
        }
        return detail
    }

    func refreshFamiliarTeam(force: Bool = false) async {
        guard isConfigured else { return }
        do {
            let revParam = force ? nil : familiarTeamRevision
            let resp = try await performHistoryRead { try await $0.fetchFamiliarTeam(ifChangedFrom: revParam) }
            if resp.unchanged == true { return }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms { familiarTeamRooms = rooms }
            if let catalog = resp.mascotCatalog, !catalog.isEmpty { familiarMascotCatalog = catalog }
        } catch {
            // Older hosts without /api/v1/familiar/team gracefully keep local state.
        }
    }

    func createFamiliarTeamRoom(
        name: String,
        subtitle: String = "",
        memberAgentIDs: [String],
        isDirectMessage: Bool = false
    ) async -> FamiliarTeamRoomModel? {
        guard isConfigured else { return nil }
        do {
            let resp = try await performAuthenticated(allowFallback: false) {
                try await $0.createFamiliarTeamRoom(
                    name: name,
                    subtitle: subtitle,
                    memberAgentIDs: memberAgentIDs,
                    isDirectMessage: isDirectMessage
                )
            }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms {
                familiarTeamRooms = rooms
                return rooms.first
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        return nil
    }

    func toggleFamiliarTeamMascot(roomID: String, agentID: String, speaking: Bool, muted: Bool = false) async {
        guard isConfigured else { return }
        do {
            let resp = try await performAuthenticated(allowFallback: false) {
                try await $0.setFamiliarTeamMascotPresence(
                    roomID: roomID, agentID: agentID, speaking: speaking, muted: muted
                )
            }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms { familiarTeamRooms = rooms }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func sendFamiliarTeamMessage(roomID: String, text: String) async -> Bool {
        guard isConfigured else { return false }
        do {
            let resp = try await performAuthenticated(allowFallback: false) {
                try await $0.postFamiliarTeamMessage(roomID: roomID, text: text)
            }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms { familiarTeamRooms = rooms }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func continueFamiliarTeamDiscussion(roomID: String) async {
        guard isConfigured else { return }
        do {
            let resp = try await performAuthenticated(allowFallback: false) {
                try await $0.continueFamiliarTeamRoom(roomID: roomID)
            }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms { familiarTeamRooms = rooms }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func resolveFamiliarTeamAction(roomID: String, messageID: String, actionID: String) async {
        guard isConfigured else { return }
        do {
            let resp = try await performAuthenticated(allowFallback: false) {
                try await $0.resolveFamiliarTeamAction(roomID: roomID, messageID: messageID, actionID: actionID)
            }
            if let rev = resp.revision { familiarTeamRevision = rev }
            if let rooms = resp.rooms { familiarTeamRooms = rooms }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func refreshFamiliarConnect() async {
        guard isConfigured else { return }
        do {
            familiarConnect = try await performHistoryRead { try await $0.fetchFamiliarConnect() }
        } catch {
            // Older hosts fall back cleanly.
        }
    }

    func addFamiliarConnection(_ body: FamiliarConnectAddBody) async -> Bool {
        guard isConfigured else { return false }
        do {
            familiarConnect = try await performAuthenticated(allowFallback: false) {
                try await $0.addFamiliarConnection(body)
            }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    func removeFamiliarConnection(name: String) async {
        guard isConfigured else { return }
        do {
            familiarConnect = try await performAuthenticated(allowFallback: false) {
                try await $0.removeFamiliarConnection(name: name)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func setFamiliarConnectPermission(agentID: String, server: String, mode: FamiliarConnectMode) async {
        guard isConfigured else { return }
        do {
            familiarConnect = try await performAuthenticated(allowFallback: false) {
                try await $0.setFamiliarConnectPermission(agentID: agentID, server: server, mode: mode)
            }
            await refreshAgentsAndRules(silent: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
