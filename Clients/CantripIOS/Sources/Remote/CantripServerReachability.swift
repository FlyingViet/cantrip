import Foundation
import Network

/// Live reachability of a paired Cantrip server.
enum CantripServerReachability: Equatable, Sendable {
    /// Currently checking whether any configured route responds.
    case checking
    /// Reachable right now over `route` (e.g. "Tailscale", "Direct", "Local network", "This Mac").
    case online(route: String)
    /// None of the server's configured routes responded.
    case offline

    var isOnline: Bool {
        if case .online = self { return true }
        return false
    }

    var routeLabel: String? {
        if case .online(let route) = self { return route }
        return nil
    }
}

/// Visual status dot state for a saved server row across popover and Settings views.
enum CantripServerDotState: Equatable, Sendable {
    case online
    case reconnecting
    case missingCredential
    case offline

    static func resolve(
        isSelected: Bool,
        connectionState: CantripRemoteConnectionState,
        missingCredential: Bool,
        reachability: CantripServerReachability?
    ) -> CantripServerDotState {
        if missingCredential { return .missingCredential }
        if isSelected {
            switch connectionState {
            case .connected: return .online
            case .reconnecting: return .reconnecting
            case .disconnected: return .offline
            }
        }
        return reachability?.isOnline == true ? .online : .offline
    }

    static func accessibilityValue(
        isSelected: Bool,
        connectionState: CantripRemoteConnectionState,
        connectionLabel: String,
        missingCredential: Bool,
        reachability: CantripServerReachability?
    ) -> String {
        if missingCredential { return "Pairing token required" }
        if isSelected { return connectionLabel }
        if case .online(let route) = reachability {
            return route.isEmpty ? "Online" : "Online · \(route)"
        }
        return "Offline"
    }
}

/// Probes a saved Cantrip host across all of its configured routes (HTTPS/Tailscale/loopback,
/// Bonjour LAN, and direct TLS-PSK host:port) in parallel and returns `.online` as soon as the
/// first route responds with a healthy `GET /health` reply.
enum CantripServerReachabilityProber {
    struct Candidate: Sendable {
        let transport: CantripTransport
        let routeLabel: String
    }

    @MainActor
    static func candidates(
        for server: SavedServer,
        isLocal: Bool,
        bonjourEndpoints: [NWEndpoint]
    ) -> [Candidate] {
        var result: [Candidate] = []
        if let url = try? CantripRemoteModel.normalizedBaseURL(server.url) {
            result.append(Candidate(
                transport: .remote(url),
                routeLabel: remoteRouteLabel(for: url, isLocal: isLocal)
            ))
        }
        let directEndpoint = (try? CantripDirectAddress.normalized(server.directAddress))
            .flatMap(CantripDirectAddress.endpoint)
        if !server.tailscaleOnly {
            for endpoint in bonjourEndpoints where endpoint != directEndpoint {
                result.append(Candidate(transport: .lan(endpoint), routeLabel: "Local network"))
            }
        }
        if let directEndpoint {
            result.append(Candidate(transport: .lan(directEndpoint), routeLabel: "Direct"))
        }
        if let fallbackURL = try? CantripRemoteModel.normalizedFallbackURL(server.fallbackURL) {
            result.append(Candidate(transport: .fallbackRemote(fallbackURL), routeLabel: "Fallback HTTPS"))
        }
        return result
    }

    static func remoteRouteLabel(for url: URL, isLocal: Bool) -> String {
        if isLocal { return "This Mac" }
        guard let host = url.host?.lowercased() else { return "HTTPS" }
        if host == "127.0.0.1" || host == "localhost" || host == "::1" { return "Local" }
        return host.hasSuffix(".ts.net") || host.hasPrefix("100.") ? "Tailscale" : "HTTPS"
    }

    static func probe(
        candidates routes: [Candidate],
        token: String,
        accessToken: CantripScopedAccessToken? = nil,
        urlSession: URLSession?
    ) async -> CantripServerReachability {
        guard !routes.isEmpty else { return .offline }

        return await withTaskGroup(of: String?.self) { group in
            for candidate in routes {
                group.addTask {
                    let api = CantripRemoteAPI(
                        transport: candidate.transport,
                        token: token,
                        urlSession: urlSession,
                        accessToken: accessToken
                    )
                    let ok = await api.probeHealth()
                    return ok ? candidate.routeLabel : nil
                }
            }
            for await label in group {
                if let label {
                    group.cancelAll()
                    return .online(route: label)
                }
            }
            return .offline
        }
    }
}

@MainActor
extension CantripRemoteModel {
    static let serverReachabilityInterval: TimeInterval = 30

    func isServerOnline(_ id: UUID) -> Bool {
        guard !servers.missingCredentialIDs.contains(id) else { return false }
        if id == selectedServerID { return isConnected }
        return serverReachability[id]?.isOnline == true
    }

    func dotState(for server: SavedServer) -> CantripServerDotState {
        CantripServerDotState.resolve(
            isSelected: server.id == servers.selectedID,
            connectionState: connectionState,
            missingCredential: servers.missingCredentialIDs.contains(server.id),
            reachability: serverReachability[server.id]
        )
    }

    func serverStatusAccessibilityValue(for server: SavedServer) -> String {
        CantripServerDotState.accessibilityValue(
            isSelected: server.id == servers.selectedID,
            connectionState: connectionState,
            connectionLabel: connectionLabel,
            missingCredential: servers.missingCredentialIDs.contains(server.id),
            reachability: serverReachability[server.id]
        )
    }

    /// Probes non-selected saved servers in parallel and updates `serverReachability` incrementally
    /// as each server settles, so online machines turn green immediately without waiting for slow
    /// or offline ones to time out.
    func refreshServerReachability(serverIDs: Set<UUID>? = nil, force: Bool = false) async {
        let savedIDs = Set(servers.servers.map(\.id))
        let filtered = serverReachability.filter { id, _ in
            savedIDs.contains(id) && id != selectedServerID && !servers.missingCredentialIDs.contains(id)
        }
        if filtered != serverReachability {
            serverReachability = filtered
        }

        let targets = servers.servers.filter { server in
            server.id != selectedServerID
                && (serverIDs == nil || serverIDs?.contains(server.id) == true)
        }
        guard !targets.isEmpty else {
            if serverIDs == nil { lastServerReachabilityRefresh = Date() }
            return
        }

        if !force, serverIDs == nil,
           let last = lastServerReachabilityRefresh,
           Date().timeIntervalSince(last) < Self.serverReachabilityInterval {
            return
        }
        if serverIDs == nil {
            lastServerReachabilityRefresh = Date()
        }

        var launched: [Task<Void, Never>] = []
        for server in targets {
            let id = server.id
            if !force, serverIDs == nil, serverReachabilityTasks[id] != nil {
                continue
            }
            guard let credential = try? servers.storedCredential(for: server) else {
                serverReachabilityTasks[id]?.cancel()
                serverReachabilityTasks.removeValue(forKey: id)
                if serverReachability[id] != nil { serverReachability.removeValue(forKey: id) }
                continue
            }
            let isLocal = id == localServerID
            let bonjour = server.tailscaleOnly
                ? []
                : (lanEndpointsByFingerprint[CantripLANProtocol.tokenFingerprint(credential)] ?? [])
            let candidates = CantripServerReachabilityProber.candidates(
                for: server,
                isLocal: isLocal,
                bonjourEndpoints: bonjour
            )
            let serverAccessToken = (try? servers.accessToken(for: server)).flatMap { token -> CantripScopedAccessToken? in
                guard let fallback = try? Self.normalizedFallbackURL(server.fallbackURL) else { return nil }
                return CantripScopedAccessToken(targetOrigin: fallback, token: token)
            }
            let session = urlSession

            serverReachabilityTasks[id]?.cancel()
            let probeID = UUID()
            serverReachabilityProbeIDs[id] = probeID
            let task = Task { [weak self] in
                let result = await CantripServerReachabilityProber.probe(
                    candidates: candidates,
                    token: credential,
                    accessToken: serverAccessToken,
                    urlSession: session
                )
                guard !Task.isCancelled, let self, self.serverReachabilityProbeIDs[id] == probeID else {
                    return
                }
                self.serverReachabilityTasks.removeValue(forKey: id)
                self.serverReachabilityProbeIDs.removeValue(forKey: id)
                guard self.servers.servers.contains(where: { $0.id == id }),
                      self.selectedServerID != id,
                      !self.servers.missingCredentialIDs.contains(id) else {
                    if self.serverReachability[id] != nil { self.serverReachability.removeValue(forKey: id) }
                    return
                }
                if self.serverReachability[id] != result {
                    self.serverReachability[id] = result
                }
            }
            serverReachabilityTasks[id] = task
            launched.append(task)
        }

        for task in launched {
            await task.value
        }
    }

    func cancelServerReachabilityProbes() {
        for task in serverReachabilityTasks.values {
            task.cancel()
        }
        serverReachabilityTasks.removeAll()
        serverReachabilityProbeIDs.removeAll()
    }

    func updateDiscoveredLANEndpoints(_ discovered: [String: [NWEndpoint]]) {
        guard discovered != lanEndpointsByFingerprint else { return }
        let previous = lanEndpointsByFingerprint
        lanEndpointsByFingerprint = discovered
        guard appIsActive,
              lastServerReachabilityRefresh != nil,
              let selectedServerID,
              servers.servers.count > 1 else { return }
        var changedIDs: Set<UUID> = []
        for server in servers.servers where server.id != selectedServerID && !server.tailscaleOnly {
            guard !servers.missingCredentialIDs.contains(server.id),
                  let credential = try? servers.storedCredential(for: server) else { continue }
            let fingerprint = CantripLANProtocol.tokenFingerprint(credential)
            if previous[fingerprint] != discovered[fingerprint] {
                changedIDs.insert(server.id)
            }
        }
        guard !changedIDs.isEmpty else { return }
        Task { [weak self] in
            guard let self, self.appIsActive else { return }
            await self.refreshServerReachability(serverIDs: changedIDs, force: true)
        }
    }
}
