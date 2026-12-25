import Foundation
import SwiftUI

enum ServerKind: String {
    case hermes
    case cantrip

    var title: String { self == .hermes ? "Hermes Gateway" : "Cantrip Remote" }
    var credentialName: String { self == .hermes ? "API key" : "pairing token" }
    var credentialTitle: String { self == .hermes ? "API Key" : "Pairing Token" }
}

struct SavedServer: Codable, Identifiable, Equatable {
    let id: UUID
    var name: String
    let url: String
    let tailscaleOnly: Bool
    let usesLegacyHistory: Bool
    /// Cantrip only: host:port of the Mac's encrypted LAN listener, tried when Bonjour can't see
    /// it (e.g. through a Tailscale subnet router). Absent in profiles saved by older builds.
    var directAddress: String? = nil
    /// Cantrip only: optional HTTPS Fallback Remote URL (e.g., an authenticated tunnel used when
    /// Home LAN and Primary Remote are blocked or unreachable). Absent in older profiles.
    var fallbackURL: String? = nil
    /// When this device last reached it ("Last seen" in Settings); absent until it connects once.
    var lastConnectedAt: Date? = nil

    var address: String {
        let parts = [
            url.isEmpty ? nil : url,
            fallbackURL.flatMap { $0.isEmpty ? nil : "Fallback \($0)" },
            directAddress.map { "Direct \($0)" },
        ].compactMap { $0 }
        return parts.isEmpty ? "Local network discovery" : parts.joined(separator: " · ")
    }
}

struct ServerConfigurationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct ServerCredentialStore {
    var read: (String) throws -> String?
    var write: (String, String) throws -> Void
    var remove: (String) throws -> Void

    static let keychain = Self(
        read: Keychain.loadCredential,
        write: { try Keychain.saveCredential($1, for: $0) },
        remove: Keychain.deleteCredential
    )
}

@MainActor
final class ServerProfiles: ObservableObject {
    private struct Snapshot: Codable {
        var servers: [SavedServer] = []
        var selectedID: UUID?
    }

    let kind: ServerKind
    @Published private(set) var servers: [SavedServer] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var loadIssue: String?
    /// Saved servers known to have no credential on this device, e.g. after moving to a new one.
    @Published private(set) var missingCredentialIDs: Set<UUID> = []
    private let defaults: UserDefaults
    private let credentials: ServerCredentialStore
    private let storageKey: String

    var selected: SavedServer? { servers.first { $0.id == selectedID } }
    var hasSavedState: Bool { defaults.data(forKey: storageKey) != nil }

    init(
        kind: ServerKind,
        defaults: UserDefaults = .standard,
        credentials: ServerCredentialStore = .keychain
    ) {
        self.kind = kind
        self.defaults = defaults
        self.credentials = credentials
        storageKey = "\(kind.rawValue).saved-servers.v1"
        guard let data = defaults.data(forKey: storageKey) else { return }
        do {
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
            guard Set(snapshot.servers.map(\.id)).count == snapshot.servers.count,
                  snapshot.selectedID == nil
                    || snapshot.servers.contains(where: { $0.id == snapshot.selectedID }) else {
                throw ServerConfigurationError(message: "The saved server list is invalid.")
            }
            servers = snapshot.servers
            selectedID = snapshot.selectedID
        } catch {
            loadIssue = "Could not load saved servers: \(error.localizedDescription)"
        }
    }

    func credential(for server: SavedServer) throws -> String {
        guard let value = try storedCredential(for: server) else {
            throw ServerConfigurationError(
                message: "The \(kind.credentialName) for \(server.name) isn't saved on this device "
                    + "(it doesn't move to a new device). Open Settings and select \(server.name) to re-enter it."
            )
        }
        return value
    }

    /// Nil when this device has no credential for the server. Credentials are Keychain items that
    /// stay on the device that saved them, so a new or restored device gets the list without them.
    func storedCredential(for server: SavedServer) throws -> String? {
        guard servers.contains(where: { $0.id == server.id }) else {
            throw ServerConfigurationError(message: "This server is no longer saved.")
        }
        let value = try credentials.read(account(for: server.id)).flatMap { $0.isEmpty ? nil : $0 }
        markCredential(missing: value == nil, for: server.id)
        return value
    }

    /// False when the credential can't be read for another reason (e.g. Keychain locked).
    func isMissingCredential(_ server: SavedServer) -> Bool {
        do { return try storedCredential(for: server) == nil } catch { return false }
    }

    /// Rechecks which saved servers have no credential on this device.
    func refreshCredentialStatus() {
        for server in servers { _ = isMissingCredential(server) }
    }

    /// Saves a re-entered credential for a saved server, keeping the entry, its ID and its history.
    func replaceCredential(_ credential: String, for server: SavedServer) throws {
        try ensureLoaded()
        guard servers.contains(where: { $0.id == server.id }) else {
            throw ServerConfigurationError(message: "This server is no longer saved.")
        }
        let secret = credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw ServerConfigurationError(message: missingCredentialPrompt) }
        try credentials.write(account(for: server.id), secret)
        markCredential(missing: false, for: server.id)
    }

    /// Reads the per-server Keychain Cloudflare Access Service Token, or `nil` when none is saved.
    func accessToken(for server: SavedServer) throws -> CantripAccessServiceToken? {
        guard servers.contains(where: { $0.id == server.id }) else {
            throw ServerConfigurationError(message: "This server is no longer saved.")
        }
        let id = try credentials.read(accessClientIDAccount(for: server.id))
        let secret = try credentials.read(accessClientSecretAccount(for: server.id))
        let cleanID = (id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSecret = (secret ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanSecret.isEmpty else { return nil }
        return CantripAccessServiceToken(clientID: cleanID, clientSecret: cleanSecret)
    }

    /// This app's own key and place in the cluster of a saved device; nil without one.
    func clusterPairing(for server: SavedServer) -> CantripClusterPairing? {
        guard let text = try? credentials.read(clusterAccount(for: server.id)) else { return nil }
        return try? JSONDecoder().decode(CantripClusterPairing.self, from: Data(text.utf8))
    }

    func saveClusterPairing(_ pairing: CantripClusterPairing?, for id: UUID) throws {
        guard let pairing, servers.contains(where: { $0.id == id }) else { return try credentials.remove(clusterAccount(for: id)) }
        try credentials.write(clusterAccount(for: id), String(decoding: try JSONEncoder().encode(pairing), as: UTF8.self))
    }

    func hasStoredAccessToken(for server: SavedServer) -> Bool {
        (try? accessToken(for: server)) != nil
    }

    /// Updates a saved Cantrip Mac's optional HTTPS Fallback Remote URL and Keychain-stored Access
    /// Service Token in place, preserving its server ID, Saved copy, and Outbox continuity.
    @discardableResult
    func updateFallback(
        for server: SavedServer,
        fallbackURL rawFallbackURL: String,
        accessClientID: String?,
        accessClientSecret: String?,
        clearAccessToken: Bool = false
    ) throws -> SavedServer {
        try ensureLoaded()
        guard kind == .cantrip, let index = servers.firstIndex(where: { $0.id == server.id }) else {
            throw ServerConfigurationError(message: "This server is no longer saved.")
        }
        let current = servers[index]
        let normalizedFallback = try CantripRemoteModel.normalizedFallbackURL(rawFallbackURL)?.absoluteString
        if let normalizedFallback, !current.url.isEmpty, normalizedFallback == current.url {
            throw ServerConfigurationError(message: "Fallback Remote URL must be different from the primary address.")
        }
        let enteredToken = clearAccessToken
            ? nil
            : try CantripAccessServiceToken.validated(clientID: accessClientID, clientSecret: accessClientSecret)
        if enteredToken != nil, normalizedFallback == nil {
            throw ServerConfigurationError(message: "Enter an HTTPS Fallback Remote URL to save an Access Service Token.")
        }
        let fallbackOriginChanged = current.fallbackURL != normalizedFallback
        var updated = servers
        updated[index].fallbackURL = normalizedFallback
        let snapshot = Snapshot(servers: updated, selectedID: selectedID)
        let data = try JSONEncoder().encode(snapshot)
        // Clear any saved Access token when explicitly cleared, when Fallback Remote is disabled,
        // or when the Fallback host changed without re-entering a token for the new host.
        if clearAccessToken || normalizedFallback == nil || (fallbackOriginChanged && enteredToken == nil) {
            try credentials.remove(accessClientIDAccount(for: server.id))
            try credentials.remove(accessClientSecretAccount(for: server.id))
        } else if let enteredToken {
            try saveAccessTokenPair(enteredToken, for: server.id)
        }
        commit(snapshot, data: data)
        return updated[index]
    }

    @discardableResult
    func add(_ draft: ServerDraft, usesLegacyHistory: Bool = false) throws -> SavedServer {
        try ensureLoaded()
        let secret = draft.credential.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !secret.isEmpty else { throw ServerConfigurationError(message: missingCredentialPrompt) }
        let url = try normalizedURL(draft.url)
        let fallbackURL = kind == .cantrip
            ? try CantripRemoteModel.normalizedFallbackURL(draft.fallbackURL)?.absoluteString
            : nil
        if let fallbackURL, !url.isEmpty, fallbackURL == url {
            throw ServerConfigurationError(message: "Fallback Remote URL must be different from the primary address.")
        }
        let accessToken = kind == .cantrip
            ? try CantripAccessServiceToken.validated(clientID: draft.accessClientID, clientSecret: draft.accessClientSecret)
            : nil
        if accessToken != nil, fallbackURL == nil {
            throw ServerConfigurationError(message: "Enter an HTTPS Fallback Remote URL to use an Access Service Token.")
        }
        guard kind != .cantrip || !draft.tailscaleOnly || !url.isEmpty || fallbackURL != nil else {
            throw ServerConfigurationError(message: "Enter a Tailscale or Fallback HTTPS URL to skip local discovery.")
        }
        let direct = kind == .cantrip ? try CantripDirectAddress.normalized(draft.directAddress) : nil
        // A same-route entry without a credential (e.g. after moving to a new device) is repaired
        // in place rather than duplicated, so it keeps its ID, history and selection.
        var stale: SavedServer?
        for existing in servers where existing.url == url && existing.directAddress == direct && existing.fallbackURL == fallbackURL {
            guard let saved = try storedCredential(for: existing) else {
                stale = stale ?? existing
                continue
            }
            if saved == secret {
                throw ServerConfigurationError(
                    message: "This server is already saved as \(existing.name). Select it from the list."
                )
            }
        }
        let name = draft.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard name.count <= 80 else {
            throw ServerConfigurationError(message: "Use a server name of 80 characters or fewer.")
        }
        let fallbackHost = fallbackURL.flatMap { URL(string: $0)?.host }
        let server = SavedServer(
            id: stale?.id ?? UUID(),
            name: name.isEmpty ? (stale?.name ?? URL(string: url)?.host ?? fallbackHost ?? direct ?? "Cantrip on LAN") : name,
            url: url,
            tailscaleOnly: kind == .cantrip && draft.tailscaleOnly,
            usesLegacyHistory: stale?.usesLegacyHistory ?? usesLegacyHistory,
            directAddress: direct,
            fallbackURL: fallbackURL
        )
        var updated = servers
        if let index = updated.firstIndex(where: { $0.id == server.id }) {
            updated[index] = server
        } else {
            updated.append(server)
        }
        let snapshot = Snapshot(servers: updated, selectedID: selectedID)
        let data = try JSONEncoder().encode(snapshot)
        try credentials.write(account(for: server.id), secret)
        if let accessToken {
            try saveAccessTokenPair(accessToken, for: server.id)
        }
        commit(snapshot, data: data)
        markCredential(missing: false, for: server.id)
        return server
    }

    func select(_ server: SavedServer?) throws {
        try ensureLoaded()
        if let server { _ = try credential(for: server) }
        let snapshot = Snapshot(servers: servers, selectedID: server?.id)
        commit(snapshot, data: try JSONEncoder().encode(snapshot))
    }

    /// Records that `id` just connected, for "Last seen" in Settings; saved at most once a minute.
    func markConnected(_ id: UUID, at date: Date = Date()) {
        guard loadIssue == nil, let index = servers.firstIndex(where: { $0.id == id }) else { return }
        if let last = servers[index].lastConnectedAt, abs(date.timeIntervalSince(last)) < 60 { return }
        var updated = servers
        updated[index].lastConnectedAt = date
        let snapshot = Snapshot(servers: updated, selectedID: selectedID)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        commit(snapshot, data: data)
    }

    func remove(_ server: SavedServer) throws {
        try ensureLoaded()
        let snapshot = Snapshot(
            servers: servers.filter { $0.id != server.id },
            selectedID: selectedID == server.id ? nil : selectedID
        )
        let data = try JSONEncoder().encode(snapshot)
        try credentials.remove(account(for: server.id))
        try credentials.remove(clusterAccount(for: server.id))
        try credentials.remove(accessClientIDAccount(for: server.id))
        try credentials.remove(accessClientSecretAccount(for: server.id))
        commit(snapshot, data: data)
        markCredential(missing: false, for: server.id)
    }

    func migrate(url: String, credential: String, tailscaleOnly: Bool = false) throws {
        guard !hasSavedState else { return }
        let server = try add(
            ServerDraft(url: url, credential: credential, tailscaleOnly: tailscaleOnly),
            usesLegacyHistory: true
        )
        try select(server)
    }

    private func normalizedURL(_ raw: String) throws -> String {
        if kind == .cantrip {
            return try CantripRemoteModel.normalizedBaseURL(raw)?.absoluteString ?? ""
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              let url = components.url else {
            throw ServerConfigurationError(message: "Enter a complete gateway URL.")
        }
        if let issue = GatewayTransportPolicy.issue(for: url) {
            throw ServerConfigurationError(message: issue)
        }
        guard components.query == nil, components.fragment == nil else {
            throw ServerConfigurationError(message: "The gateway URL cannot contain a query or fragment.")
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.port == (components.scheme == "https" ? 443 : 80) { components.port = nil }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        guard let normalized = components.url else {
            throw ServerConfigurationError(message: "Enter a valid gateway URL.")
        }
        return normalized.absoluteString
    }

    private func account(for id: UUID) -> String {
        "\(kind.rawValue).server.\(id.uuidString).credential"
    }

    private func accessClientIDAccount(for id: UUID) -> String {
        "\(kind.rawValue).server.\(id.uuidString).access-client-id"
    }

    private func accessClientSecretAccount(for id: UUID) -> String {
        "\(kind.rawValue).server.\(id.uuidString).access-client-secret"
    }

    private func clusterAccount(for id: UUID) -> String { account(for: id) + ".cluster" }

    private func saveAccessTokenPair(_ token: CantripAccessServiceToken, for id: UUID) throws {
        let idAccount = accessClientIDAccount(for: id)
        let secretAccount = accessClientSecretAccount(for: id)
        try credentials.write(idAccount, token.clientID)
        do {
            try credentials.write(secretAccount, token.clientSecret)
        } catch {
            try? credentials.remove(idAccount)
            throw error
        }
    }

    private var missingCredentialPrompt: String {
        kind == .hermes ? "Enter the gateway API key." : "Enter the pairing token."
    }

    private func markCredential(missing: Bool, for id: UUID) {
        guard missingCredentialIDs.contains(id) != missing else { return }
        if missing { missingCredentialIDs.insert(id) } else { missingCredentialIDs.remove(id) }
    }

    private func ensureLoaded() throws {
        if let loadIssue { throw ServerConfigurationError(message: loadIssue) }
    }

    private func commit(_ snapshot: Snapshot, data: Data) {
        defaults.set(data, forKey: storageKey)
        servers = snapshot.servers
        selectedID = snapshot.selectedID
    }
}

struct ServerDraft: Equatable {
    var name = ""
    var url = ""
    var credential = ""
    var tailscaleOnly = false
    /// Cantrip only: host:port of the Mac's encrypted LAN listener.
    var directAddress = ""
    /// Cantrip only: optional HTTPS Fallback Remote URL (e.g. Cloudflare Tunnel).
    var fallbackURL = ""
    /// Cantrip only: optional Keychain-stored Cloudflare Access Service Token Client ID.
    var accessClientID = ""
    /// Cantrip only: optional Keychain-stored Cloudflare Access Service Token Client Secret.
    var accessClientSecret = ""
}

@MainActor
final class ServerFormModel: ObservableObject {
    @Published var draft = ServerDraft()
    @Published private(set) var saving = false
    @Published private(set) var error: String?
    @Published private(set) var saved = false

    func save(using add: (ServerDraft) async throws -> Void) async {
        guard !saving else { return }
        saving = true
        saved = false
        error = nil
        defer { saving = false }
        do {
            try await add(draft)
            draft = ServerDraft()
            saved = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}
