import Foundation

struct ConnectorAction: Codable {
    static let actions: Set<String> = ["refreshDirectory", "addConnector", "editConnector", "disconnectConnector"]
    var action: String
    var name: String
    var account: String?
    var title: String?
    var endpoint: String?
    var readOnly: Bool?
    var roles: [String]?
    var agentIDs: [UUID]?
    var approved: Bool?
}

extension MCPServerHub {
    func perform(_ change: ConnectorAction) async throws {
        let name = change.name
        if change.action == "refreshDirectory" {
            try await refreshDirectory(name)
            return
        }
        guard snapshot.importedAt != nil else {
            throw CantripHomeError(409, "Enable sharing in Connectors on your Mac first. Your existing settings haven’t changed.")
        }
        if change.action == "disconnectConnector" {
            guard server(name)?.connector != nil, changingConnectors.insert(name).inserted else {
                throw CantripHomeError(409, "Connection changed. Refresh and retry.")
            }
            defer { changingConnectors.remove(name) }
            // Deny local access first, even if the provider is offline or Keychain is locked.
            try updateStrict { snapshot in
                if let i = snapshot.servers.firstIndex(where: { $0.name == name }) { snapshot.servers[i].enabled = false }
            }
            set(name, State(phase: .needsSignIn, message: "Disconnecting…"))
            do {
                try await revokeCredentials(name)
                try updateStrict { $0.servers.removeAll { $0.name == name } }
            } catch {
                set(name, State(phase: .failed, message: "Access is off. Retry disconnecting to finish removing this account."))
                throw CantripHomeError(502, "Access is off. Check the Mac Keychain and service, then retry disconnecting.")
            }
            return
        }
        guard change.approved == true, let readOnly = change.readOnly, let agentIDs = change.agentIDs,
              Set(agentIDs).isSubset(of: Set(SpecialistAgentStore.shared.agents.map(\.id))) else {
            throw CantripHomeError(400, "Review access and select the agents allowed to use this account.")
        }
        switch change.action {
        case "addConnector":
            guard let roles = change.roles, Set(roles).isSubset(of: ["home", "tabs"]),
                  !roles.isEmpty || !agentIDs.isEmpty else {
                throw CantripHomeError(400, "Choose where to use this connection.")
            }
            let account = try ConnectorDirectory.label(change.account)
            let listing: ConnectorListing
            if name == "custom" {
                let title = try ConnectorDirectory.label(change.title)
                let address = try ConnectorDirectory.endpoint(change.endpoint ?? "")
                listing = ConnectorListing(id: "custom", provider: "custom", title: title,
                                           summary: "Custom service", category: "Custom", symbol: "link",
                                           endpoint: address.absoluteString)
            } else if let selected = directory.first(where: { $0.id == name }) {
                listing = selected
            } else {
                throw CantripHomeError(404, "That listing is no longer available. Refresh Discover.")
            }
            let grant = ConnectorGrant(listing: listing, account: account, readOnly: readOnly, agentIDs: agentIDs)
            guard let endpoint = grant.endpoint else { throw CantripHomeError(400, "This service has no verified read-only option.") }
            if grant.isManaged {
                guard composio.configured else { throw CantripHomeError(409, "Set up Composio on your Mac first.") }
            } else {
                _ = try await Task.detached { try ConnectorDirectory.endpoint(endpoint, resolveDNS: true) }.value
            }
            guard !snapshot.servers.contains(where: {
                $0.connector?.listing.endpoint == listing.endpoint && $0.connector?.listing.id == listing.id
                    && $0.connector?.account.caseInsensitiveCompare(account) == .orderedSame
            }) else { throw CantripHomeError(409, "That account name is already in use. Choose another name or reconnect it.") }
            let key = "connector_" + UUID().uuidString.lowercased()
            var entry = MCPServer(name: key, url: endpoint, oauth: true, source: listing.provider,
                                  roleOverrides: ["home": roles.contains("home"), "tabs": roles.contains("tabs"), "agents": !agentIDs.isEmpty])
            entry.connector = grant
            try updateStrict { $0.servers.append(entry) }
            connect(key)
        case "editConnector":
            guard let existing = server(name), var grant = existing.connector, changingConnectors.insert(name).inserted else {
                throw CantripHomeError(409, "Connection changed. Refresh and retry.")
            }
            defer { changingConnectors.remove(name) }
            if grant.isManaged && grant.readOnly && !readOnly {
                throw CantripHomeError(409, "Disconnect this read-only account and connect again to review broader access with Composio.")
            }
            grant.agentIDs = agentIDs
            grant.readOnly = readOnly
            guard let endpoint = grant.endpoint else { throw CantripHomeError(400, "This service has no verified read-only option.") }
            let reconnect = grant.readOnly != existing.connector?.readOnly && !grant.isManaged
            if reconnect {
                set(name, State(phase: .needsSignIn, message: "Reconnect to confirm the new access."))
                try await revokeCredentials(name)
            }
            guard server(name) == existing else { throw CantripHomeError(409, "Connection changed. Refresh and retry.") }
            try updateStrict { snapshot in
                guard let i = snapshot.servers.firstIndex(where: { $0.name == name }) else { return }
                snapshot.servers[i].connector = grant
                snapshot.servers[i].url = endpoint
                snapshot.servers[i].roleOverrides["agents"] = !agentIDs.isEmpty
                if reconnect { snapshot.servers[i].oauth = true }
            }
            if reconnect {
                changingConnectors.remove(name)
                connect(name)
            }
        default:
            throw CantripHomeError(400, "Unknown connector action.")
        }
    }

    private func refreshDirectory(_ provider: String) async throws {
        guard !refreshingDirectory else { throw CantripHomeError(409, "The directory is already loading.") }
        refreshingDirectory = true
        defer { refreshingDirectory = false }
        let additions: [ConnectorListing]
        switch provider {
        case "registry":
            let page = try await ConnectorDirectory.page(cursor: directoryCursor)
            directoryCursor = page.next
            additions = page.listings
            if directoryCursor == nil && additions.isEmpty { throw CantripHomeError(404, "No more apps to show.") }
        case "composio":
            additions = try await composio.catalog()
            directory.removeAll { $0.provider == provider }
        default:
            throw CantripHomeError(400, "Choose a directory.")
        }
        var seen = Set(directory.map(\.id))
        directory += additions.filter { seen.insert($0.id).inserted }
    }
}
