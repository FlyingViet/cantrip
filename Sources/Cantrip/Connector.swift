import Foundation
import CryptoKit

/// Public directory data only. A listing never grants access or supplies a command.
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
}

/// A separate registry entry (and separate Keychain namespace) for each account.
struct ConnectorGrant: Codable, Equatable, Sendable {
    let listing: ConnectorListing
    let account: String
    var readOnly: Bool
    var agentIDs: [UUID]

    var isManaged: Bool { listing.provider == "composio" }
    var endpoint: String? { readOnly && !isManaged ? listing.readOnlyEndpoint : listing.endpoint }

    var policyName: String {
        if isManaged { return String(listing.id.dropFirst("composio:".count)) }
        if listing.recommended { return listing.title.lowercased().replacingOccurrences(of: " ", with: "-") }
        return URL(string: listing.endpoint)?.host?.lowercased() ?? listing.id
    }
}

enum ConnectorDirectory {
    // Pinned publisher + exact endpoints, not a trust decision based on a Registry title or icon.
    static let recommendations: [ConnectorListing] = [
        .init(id: "app.linear/linear", provider: "registry", title: "Linear",
              summary: "Find issues, check sprint progress and plan projects.", category: "Projects",
              symbol: "circle.lefthalf.filled", endpoint: "https://mcp.linear.app/mcp",
              readOnlyEndpoint: "https://mcp.linear.app/mcp/readonly", recommended: true),
        .init(id: "com.notion/mcp", provider: "registry", title: "Notion",
              summary: "Find pages, meeting notes and team documents.", category: "Knowledge",
              symbol: "doc.text.fill", endpoint: "https://mcp.notion.com/mcp", recommended: true),
        .init(id: "com.figma.mcp/mcp", provider: "registry", title: "Figma",
              summary: "Explore designs, components and layout details.", category: "Design",
              symbol: "square.on.circle.fill", endpoint: "https://mcp.figma.com/mcp", recommended: true),
        .init(id: "com.microsoft/microsoft-learn-mcp", provider: "registry", title: "Microsoft Learn",
              summary: "Look up Microsoft documentation and code examples. No account needed.", category: "Learning",
              symbol: "books.vertical.fill", endpoint: "https://learn.microsoft.com/api/mcp",
              readOnlyEndpoint: "https://learn.microsoft.com/api/mcp", recommended: true),
    ]

    static func endpoint(_ raw: String, resolveDNS: Bool = false) throws -> URL {
        guard !raw.contains("{"), !raw.contains("}"), !raw.contains("?"), !raw.contains("#"),
              !raw.contains("\\"), !raw.contains("%"), !raw.contains("@") else {
            throw CantripHomeError(400, "Use a public HTTPS service address without credentials, parameters or fragments.")
        }
        let url = try FamiliarConnectValidation.validateEndpointURL(raw, resolveDNS: resolveDNS)
        guard url.port == nil || url.port == 443 else { throw CantripHomeError(400, "Use the standard HTTPS port.") }
        return url
    }

    static func label(_ raw: String?) throws -> String {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard (1...64).contains(value.count), value.unicodeScalars.allSatisfy({
            CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_().&+")).contains($0)
        }) else { throw CantripHomeError(400, "Choose a short name without links, email addresses or secrets.") }
        return value
    }

    static func parse(_ data: Data) throws -> (listings: [ConnectorListing], next: String?) {
        guard data.count <= 4_000_000,
              let page = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = page["servers"] as? [[String: Any]] else {
            throw CantripHomeError(502, "The directory returned an unreadable page.")
        }
        var listings = [ConnectorListing]()
        for row in rows {
            guard let meta = (row["_meta"] as? [String: Any])?["io.modelcontextprotocol.registry/official"] as? [String: Any],
                  meta["status"] as? String == "active", meta["isLatest"] as? Bool == true,
                  let server = row["server"] as? [String: Any], let name = server["name"] as? String,
                  name.range(of: #"^[a-z0-9.-]+/[A-Za-z0-9._-]{1,80}$"#, options: .regularExpression) != nil,
                  !recommendations.contains(where: { $0.id == name }),
                  let remotes = server["remotes"] as? [[String: Any]] else { continue }
            let namespace = name.prefix(while: { $0 != "/" }).split(separator: ".").reversed().joined(separator: ".")
            guard namespace.contains("."), namespace != "github.com" else { continue }
            for remote in remotes {
                guard remote["type"] as? String == "streamable-http", remote["headers"] == nil,
                      let raw = remote["url"] as? String, let url = try? endpoint(raw),
                      let host = url.host?.lowercased(), host == namespace || host.hasSuffix("." + namespace),
                      !recommendations.contains(where: { $0.endpoint == raw || $0.readOnlyEndpoint == raw }) else { continue }
                let title = (try? label(server["title"] as? String)) ?? namespace
                let summary = (server["description"] as? String ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                let digest = SHA256.hash(data: Data(raw.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                listings.append(.init(id: "\(name):\(digest)", provider: "registry", title: title,
                                      summary: summary.isEmpty ? "Hosted by \(host)" : String(summary.prefix(160)),
                                      category: "More apps", symbol: "square.grid.2x2.fill", endpoint: raw))
                break
            }
        }
        return (listings, (page["metadata"] as? [String: Any])?["nextCursor"] as? String)
    }

    /// Page requests are independent of the search box and chat text. Never fetch listing icons or packages.
    static func page(cursor: String?, transport: MCPOAuth.Transport = MCPOAuth.defaultTransport) async throws
        -> (listings: [ConnectorListing], next: String?) {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "registry.modelcontextprotocol.io"
        parts.path = "/v0.1/servers"
        parts.queryItems = [.init(name: "version", value: "latest"), .init(name: "limit", value: "100")]
        if let cursor { parts.queryItems?.append(.init(name: "cursor", value: cursor)) }
        guard let url = parts.url else { throw URLError(.badURL) }
        let (data, response) = try await transport(URLRequest(url: url, timeoutInterval: 12))
        guard response.statusCode == 200 else { throw CantripHomeError(502, "Directory unavailable. Try again later.") }
        return try parse(data)
    }
}
