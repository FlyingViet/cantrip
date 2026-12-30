import Foundation
import Network
#if canImport(CantripCluster)
import CantripCluster
#endif

/// Requests the cluster answers before the ordinary routes: the members' own, a tab's device, and
/// everything about a tab another device runs.
extension RemoteControlServer {
    #if canImport(CantripCluster)
    func holdsPass(_ header: String?) -> Bool {
        ClusterHost.shared.clients.caller(Self.bearer(header)).map { !$0.limited } ?? false
    }

    /// What the cluster knows about alerts reaches the sender: the key, and who asked for them.
    func syncClusterPush() {
        let clients = ClusterHost.shared.clients
        guard clients.isActive else { return RemotePushConfiguration.fromCluster = nil }
        RemotePushConfiguration.fromCluster = clients.sharePushKey(own: try? .loadFile())
        afterNotificationActivation { [notifications] in
            await notifications.adopt({ clients.subscribers() }, mayAlert: { clients.mayAlert($0) }, onInvalid: { clients.forgetPush($0, $1) })
        }
    }

    /// After a paired client's app turned its alerts on, or off (nil).
    func keepClusterPush(_ registration: RemotePushRegistration?, for client: String?) throws {
        guard let client else { return }
        do { try ClusterHost.shared.clients.keepPush(registration, for: client) } catch {
            let e = error as? ClusterError
            throw RemotePushError(status: e?.status ?? 503, message: e?.message ?? "The cluster couldn't save that. Try again in a moment.")
        }
        syncClusterPush()
    }

    private static func bearer(_ header: String?) -> String { header.flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil } ?? "" }

    func clientLANKeys() -> [String: String] { ClusterHost.shared.clients.lanKeys() }

    /// The page of one member goes on with another one after a takeover, from the address it was opened at. Its browser
    /// asks first, and lets it read an answer only when this device names that address. What the request may do is
    /// decided by its pass, as for every other client.
    private func clusterPageTakes(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        let clients = ClusterHost.shared.clients
        if request.method == "GET", request.path == "/remote-page.js", clients.isActive {
            send(status: 200, contentType: "text/javascript; charset=utf-8", body: Data(Self.webAppPageWorker.utf8), on: connection)
            return true
        }
        guard let origin = request.headers["origin"], request.path.hasPrefix("/api/v1/"), clients.isPage(origin) else { return false }
        connection.crossOrigin = "Access-Control-Allow-Origin: \(origin)\r\nAccess-Control-Expose-Headers: ETag, X-Cantrip-Coordinator\r\nVary: Origin\r\n"
        guard request.method == "OPTIONS" else { return false }
        connection.crossOrigin += "Access-Control-Allow-Methods: GET, POST, PUT, DELETE\r\nAccess-Control-Allow-Headers: Authorization, Content-Type, If-None-Match, Last-Event-ID\r\nAccess-Control-Max-Age: 600\r\n"
        send(status: 200, contentType: "text/plain; charset=utf-8", body: Data(), on: connection)
        return true
    }

    /// In a cluster the page may also reach the other devices of this tailnet. It names the tailnet the browser used to
    /// get here, never a device: anyone who can open the page can read this.
    func webAppPolicy(_ request: HTTPRequest) -> String {
        let host = (request.headers["host"] ?? "").lowercased().split(separator: ":").first.map(String.init) ?? "", labels = host.split(separator: ".")
        let tailnet = labels.count == 4 && host.hasSuffix(".ts.net") && host.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }
        guard tailnet || host == "127.0.0.1", ClusterHost.shared.clients.isActive else { return Self.pagePolicy() }
        return Self.pagePolicy(connect: tailnet ? " https://*." + labels.dropFirst().joined(separator: ".") : " http://127.0.0.1:*", more: "; worker-src 'self'")
    }

    /// Notes whose request this is, and answers what paired clients with a key of their own ask about it.
    func clientTakes(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        let path = request.path, header = request.headers["authorization"], clients = ClusterHost.shared.clients
        if clusterPageTakes(request, on: connection) { return true }
        let shared = holdsToken(header)
        let own = shared ? nil : clients.admitted(Self.bearer(header))
        if shared {
            connection.caller = LocalClientKey.matches(request.headers[LocalClientKey.header]) ? nil : Self.tokenCaller
        } else if let own {
            connection.caller = own.caller.client.id
            if own.caller.client.main { connection.coordinator = own.rank }
        }
        func reply(_ body: [String: Any]) { sendJSON(body, on: connection) }
        func fail(_ error: Error) {
            let e = error as? ClusterError
            sendJSON(["error": e?.message ?? "The request failed.", "code": e?.code ?? "failed"], status: e?.status ?? 500, on: connection)
        }
        if request.method == "POST", ["/api/v1/clients", "/api/v1/clients/challenge", "/api/v1/clients/session"].contains(path) {
            guard path != "/api/v1/clients" || shared else {
                sendError(401, "invalid pairing token", on: connection)
                return true
            }
            guard request.body.count <= 8 * 1024 else {
                sendError(413, "request too large", on: connection)
                return true
            }
            do {
                guard clients.isActive else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
                guard let json = request.json else { throw ClusterError(code: "bad-request", message: "Send a JSON object.") }
                if path.hasSuffix("challenge") {
                    reply(try clients.challenge())
                } else if path.hasSuffix("session") {
                    reply(try clients.session(json))
                } else {
                    Task { do { reply(try await clients.enroll(json, token: Self.bearer(header))) } catch { fail(error) } }
                }
            } catch { fail(error) }
            return true
        }
        let asksMembers = request.method == "GET" && path == "/api/v1/cluster/members"
        // Taking over from a device that is gone: the approver's signature decides, not whether this device still hears who was removed.
        if request.method == "POST", let takes = ["/api/v1/cluster/takeover", "/api/v1/cluster/takeover/approve"].firstIndex(of: path), shared || own != nil {
            guard request.body.count <= 256 * 1024 else {
                sendError(413, "request too large", on: connection)
                return true
            }
            guard clients.isActive else {
                fail(ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404))
                return true
            }
            guard let json = request.json else {
                fail(ClusterError(code: "bad-request", message: "Send a JSON object.", status: 400))
                return true
            }
            // Checking and changing the files takes a moment, which the server's queue shouldn't wait for.
            Task.detached(priority: .userInitiated) {
                do { reply(takes == 0 ? try clients.takeover.ask(json) : try clients.takeover.approve(json)) } catch {
                    fail(error is ClusterError ? error : ClusterError(code: "failed", message: "Taking over didn't work. Nothing changed.", status: 500))
                }
            }
            return true
        }
        if own?.caller.limited == true, !asksMembers {
            fail(ClusterError(code: "cut-off", message: "\(ClusterHost.shared.ownName) hasn't heard from the device that coordinates for a while, so it can't check that this device is still paired.", status: 503))
            return true
        }
        guard asksMembers, shared || own != nil else { return false }
        do { reply(try clients.members(connection.client)) } catch { fail(error) }
        return true
    }

    func clusterTakes(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        let path = request.path
        if ClusterRelay.takes(path) {
            if path.hasSuffix("/poll") || path.hasSuffix("/tool") { connection.trace.waitsOnPurpose() }
            ClusterRelay.shared.handle(method: request.method, path: path, headers: request.headers, body: request.body, onGone: connection.whenPeerHangsUp) { reply in
                self.send(status: reply.status, contentType: "application/json; charset=utf-8", body: reply.data, on: connection)
            }
            return true
        }
        if HomeCopyFeed.takes(path) {
            if path == HomeCopy.route { connection.trace.waitsOnPurpose() }
            HomeCopyFeed.shared.handle(.shared, method: request.method, path: path, headers: request.headers, body: request.body,
                                       onGone: connection.whenPeerHangsUp) { reply in
                self.send(status: reply.status, contentType: "application/json; charset=utf-8", body: reply.data, on: connection)
            }
            return true
        }
        if StandbyFeed.takes(path) {
            if path == StandbyFeed.route { connection.trace.waitsOnPurpose() }
            StandbyFeed.shared.handle(.shared, method: request.method, path: path, headers: request.headers, body: request.body,
                                      onGone: connection.whenPeerHangsUp) { reply in
                self.send(status: reply.status, contentType: "application/json; charset=utf-8", body: reply.data, on: connection)
            }
            return true
        }
        // Cluster member routes: signed by device keys, not the pairing token, and off the main actor.
        if path.hasPrefix(ClusterHost.routePrefix) {
            let reply = ClusterHost.shared.handle(method: request.method, path: path, headers: request.headers, body: request.body)
            send(status: reply.status, contentType: "application/json; charset=utf-8", body: reply.data, on: connection)
            return true
        }
        if let (tab, away) = AwayTabs.cardOwner(path) {
            guard authorized(request.headers["authorization"]) else { return false }
            relayToDevice(request, tab: tab, away: away, on: connection)
            return true
        }
        guard path.hasPrefix("/api/v1/sessions/") else { return false }
        if path.hasSuffix("/placement") { return handlePlacement(request, on: connection) }
        if let device = TabPlacements.blocked(request.method, path) {
            guard authorized(request.headers["authorization"]) else { return false }
            sendError(409, "This tab is moving to \(device). Try again in a moment.", on: connection)
            return true
        }
        guard let id = TabPlacements.proxied(path), let away = TabPlacements.away(id) else { return false }
        guard authorized(request.headers["authorization"]) else {
            sendError(401, "invalid pairing token", on: connection)
            return true
        }
        if request.method == "POST", path.hasSuffix("/close") {
            Task { @MainActor in
                do {
                    try await TabMoves.shared.close(id)
                    self.sendAfterClose(request, on: connection)
                } catch { self.sendCluster(error, on: connection) }
            }
            return true
        }
        relayToDevice(request, tab: id, away: away, on: connection)
        return true
    }

    private func sendCluster(_ error: Error, on connection: RemoteRequestConnection) {
        let e = error as? ClusterError
        sendError(e?.status ?? 500, e?.message ?? error.localizedDescription, on: connection)
    }

    /// The tab a client shows next, as closing an ordinary tab answers.
    @MainActor
    private func sendAfterClose(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard let manager else { return sendError(503, "session manager unavailable", on: connection) }
        let next = manager.sessions.first { !$0.isPrivate } ?? manager.newSession()
        publishMVCCSnapshot()
        sendSession(next, recentExchanges: request.query("recentExchanges").flatMap(Int.init), on: connection)
    }

    private func handlePlacement(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        let parts = request.path.split(separator: "/")
        guard parts.count == 5, let id = UUID(uuidString: String(parts[3])) else { return false }
        guard authorized(request.headers["authorization"]) else {
            sendError(401, "invalid pairing token", on: connection)
            return true
        }
        Task { @MainActor in
            guard TabPlacements.away(id) != nil || self.manager?.managedSession(id: id).map({ !$0.isPrivate }) == true else {
                return self.sendError(404, "session not found", on: connection)
            }
            switch request.method {
            case "GET": self.sendJSON(await TabMoves.shared.placement(id), on: connection)
            case "POST":
                guard request.body.count <= 1024, let json = request.json, Set(json.keys) == ["deviceID"], let device = json["deviceID"] as? String else {
                    return self.sendError(400, "Provide the device's ID.", on: connection)
                }
                do {
                    try TabMoves.shared.start(id, to: device)
                    self.sendJSON(["moving": true], status: 202, on: connection)
                } catch { self.sendCluster(error, on: connection) }
            default: self.sendError(405, "method not allowed", on: connection)
            }
        }
        return true
    }

    /// What the other device's routes read. Nothing that proves who is asking goes along: not this
    /// device's pairing token, its own app's key, or a phone's signature.
    static func relayedHeaders(_ headers: [String: String]) -> [String: String] {
        let known: Set = ["accept", "content-type", "if-none-match", "last-event-id", "idempotency-key", "x-cantrip-ack", "x-cantrip-space-data",
                          "x-cantrip-space-max-age", "x-cantrip-space-revalidate", "x-cantrip-bundle-revision", RemoteClientLocation.headerName]
        return headers.filter { known.contains($0.key.lowercased()) }
    }

    private func relayToDevice(_ request: HTTPRequest, tab id: UUID, away: TabPlacements.Away, on connection: RemoteRequestConnection) {
        guard ClusterRelay.shared.isOnline(away.deviceID) else {
            return sendError(503, "\(away.deviceName) is offline. This tab runs there.", on: connection)
        }
        if request.method != "GET", let text = request.json?["text"] as? String { Task { @MainActor in TabMoves.shared.remember(id, [text]) } }
        connection.trace.waitsOnPurpose()
        final class Answer: @unchecked Sendable {
            var body = Data()
            var stream: (send: (Data) -> Void, close: () -> Void)?
            var closed = false
            var call = ""
        }
        let answer = Answer()
        // `rawTarget` is what the client sent, so a query reaches the device unchanged.
        let headers = Self.relayedHeaders(request.headers)
        var call: [String: Any] = ["kind": "http", "method": request.method, "target": request.rawTarget ?? request.target, "headers": headers]
        call["client"] = connection.caller ?? ClusterClientKeys.ownApp
        if !request.body.isEmpty { call["body"] = request.body.base64EncodedString() }
        let requestID = connection.trace.id
        answer.call = ClusterRelay.shared.start(away.deviceID, call) { chunk in
            guard chunk.contentType.hasPrefix("text/event-stream") else {
                answer.body.append(chunk.data)
                if let stream = answer.stream { stream.close(); return false } // The device went away mid-stream.
                if chunk.end {
                    if request.method != "GET", (200..<300).contains(chunk.status) { TabPlacements.answered(id, by: away.deviceID, answer.body) }
                    let body = chunk.status == 200 && chunk.contentType.hasPrefix("application/json") ? TabPlacements.marked(id, answer.body) : answer.body
                    self.send(status: chunk.status, contentType: chunk.contentType, body: body, on: connection)
                }
                return true
            }
            if answer.stream == nil {
                guard let socket = connection.detachForSSE() else { return false }
                var ticks: [(event: String, payloadJSON: Data)] = []
                if let snap = self.mvccHub.currentSnapshot() {
                    if let status = snap.sessionsStatusJSON { ticks.append(("sessionsStatus", status)) }
                    if snap.cantripHomeEnabled, let home = snap.homeRevisionsJSON { ticks.append(("homeRevisions", home)) }
                }
                answer.stream = self.sseBroker.subscribeRelayed(sessionID: id, connection: socket, requestID: requestID, crossOrigin: connection.crossOrigin, initialBroadcasts: ticks) {
                    answer.closed = true
                    ClusterRelay.shared.stop(answer.call)
                }
                guard answer.stream != nil else { socket.cancel(); return false }
            }
            if !chunk.data.isEmpty { answer.stream?.send(chunk.data) }
            if chunk.end { answer.stream?.close() }
            return !answer.closed
        }
    }

    /// A question asked in a tab another device runs.
    func notifyRelayedInput(_ id: UUID, session: UUID, expiresAt: Date) {
        guard !token.isEmpty else { return }
        Task { await notifications.enqueueInput(id: id, sessionID: session, expiresAt: expiresAt, topics: [RemotePushTopic.cantripAgent]) }
    }
    #else
    func holdsPass(_ header: String?) -> Bool { false }
    func syncClusterPush() {}
    func keepClusterPush(_ registration: RemotePushRegistration?, for client: String?) throws {}
    func clientLANKeys() -> [String: String] { [:] }
    func webAppPolicy(_ request: HTTPRequest) -> String { Self.pagePolicy() }
    func clientTakes(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        if holdsToken(request.headers["authorization"]) { connection.caller = Self.tokenCaller }
        return false
    }

    func clusterTakes(_ request: HTTPRequest, on connection: RemoteRequestConnection) -> Bool {
        guard request.path.hasPrefix(ClusterHost.routePrefix) else { return false }
        let reply = ClusterHost.shared.handle(method: request.method, path: request.path, headers: request.headers, body: request.body)
        send(status: reply.status, contentType: "application/json; charset=utf-8", body: reply.data, on: connection)
        return true
    }
    #endif
}
