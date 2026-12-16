import Foundation

struct ConnectorListing: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let provider: String
    let title: String
    let summary: String
    let category: String
    let symbol: String
    let endpoint: String
    var readOnlyEndpoint: String?
    var recommended = false

    var supportsReadOnly: Bool { provider == "composio" || readOnlyEndpoint != nil }

    var source: String {
        switch provider {
        case "registry": return "MCP Registry"
        case "composio": return "Composio"
        default: return "Custom"
        }
    }

    var isLinear: Bool {
        provider == "registry" && id == "app.linear/linear" && endpoint == "https://mcp.linear.app/mcp"
    }

    func matches(_ query: String, category filter: String?) -> Bool {
        guard filter == nil || filter == category else { return false }
        let terms = query.split(whereSeparator: \.isWhitespace)
        return terms.allSatisfy { term in
            [title, category, summary, source].contains { $0.localizedStandardContains(String(term)) }
        }
    }
}

struct ConnectorGrant: Codable, Equatable, Sendable {
    let listing: ConnectorListing
    let account: String
    var readOnly: Bool
    var agentIDs: [UUID]

    static let signInDirections = "Finish sign-in and review requested permissions in your Mac browser."

    var accessLabel: String {
        guard readOnly else { return "Full access" }
        return listing.provider == "composio" ? "Read-only · Cantrip-enforced" : "Read-only"
    }
}

struct ConnectorAgent: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
}

extension CantripMCPSnapshot {
    var accounts: [CantripMCPServer] { servers.filter { $0.connector != nil } }
    var canConnect: Bool { supportsConnectors == true && sharingEnabled == true }
}

extension CantripMCPServer {
    var connectorReady: Bool {
        enabled && (state?.phase == "ready" || (!oauth && state == nil)) && (state?.expiry.map { $0 > Date() } ?? true)
    }
}

struct ConnectorPermissions: Equatable {
    var account = ""
    var title = ""
    var endpoint = ""
    var readOnly = false
    var agentIDs = Set<UUID>()
    var home = false
    var tabs = false

    var roles: [String] { (home ? ["home"] : []) + (tabs ? ["tabs"] : []) }
    var label: String { account.trimmingCharacters(in: .whitespacesAndNewlines) }
    var customTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var address: String { endpoint.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func validLabel(_ label: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_().&+"))
        return (1...64).contains(label.count) && label.unicodeScalars.allSatisfy(allowed.contains)
    }

    var validAddress: Bool {
        guard address.rangeOfCharacter(from: CharacterSet(charactersIn: "{}?#\\%@").union(.whitespacesAndNewlines)) == nil,
              let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, host.contains("."), url.port == nil || url.port == 443 else { return false }
        return true
    }

    /// A nil listing is an unvetted custom URL, never an invitation to supply a read-only URL.
    func request(listing: ConnectorListing?, editing: CantripMCPServer?, snapshot: CantripMCPSnapshot,
                 approved: Bool) -> [String: Any]? {
        guard approved, snapshot.supportsConnectors == true,
              !readOnly || listing?.supportsReadOnly == true,
              agentIDs.isSubset(of: Set((snapshot.connectorAgents ?? []).map(\.id))) else { return nil }
        var body: [String: Any] = [
            "approved": true, "readOnly": readOnly, "agentIDs": agentIDs.map(\.uuidString).sorted()
        ]
        if let editing {
            guard let grant = editing.connector, grant.listing == listing,
                  snapshot.servers.contains(where: { $0.name == editing.name && $0.connector == grant }) else { return nil }
            body["action"] = "editConnector"
            body["name"] = editing.name
        } else {
            guard snapshot.canConnect, Self.validLabel(label), !roles.isEmpty || !agentIDs.isEmpty else { return nil }
            if let listing {
                guard snapshot.directory?.contains(listing) == true,
                      listing.provider == "registry" || (listing.provider == "composio" && snapshot.composioConfigured == true)
                else { return nil }
            } else {
                guard validAddress, Self.validLabel(customTitle) else { return nil }
                body["title"] = customTitle
                body["endpoint"] = address
            }
            body["action"] = "addConnector"
            body["name"] = listing?.id ?? "custom"
            body["account"] = label
            body["roles"] = roles
        }
        return body
    }
}
