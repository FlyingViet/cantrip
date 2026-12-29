import Foundation

extension RemoteControlServer {
    /// Each agent backend's install, sign-in, limits and last run (never a token), and Check now
    /// or Sign in on one.
    @MainActor
    func handleBackends(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let monitor = backendMonitor
        switch request.method {
        case "GET":
            var payload = monitor.remotePayload()
            // The Mac's GitHub CLI sign-in (login, active, scopes; never a token).
            payload["github"] = GitHubAuthMonitor.shared.remotePayload()
            sendJSON(payload, on: connection)
        case "POST":
            // Only a pasted sign-in code needs the longer body.
            guard request.body.count <= 8192,
                  let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let action = body["action"] as? String,
                  request.body.count <= 1024 || action == "submitSignInCode" else {
                sendError(400, "Send an action: check (optionally with an id), signIn, submitSignInCode, cancelSignIn or update (with an id).", on: connection)
                return
            }
            let checksGitHub = action == "check" && (body["id"] == nil || body["id"] as? String == "github")
            let backend = (body["id"] as? String).flatMap(MonitoredBackend.init(rawValue:))
            if body["id"] != nil, backend == nil, !(checksGitHub && action == "check") {
                sendError(400, "Unknown backend. Use copilot, claude, antigravity, codex or (to check) github.", on: connection)
                return
            }
            var payload: [String: Any]
            switch action {
            case "check":
                if checksGitHub { GitHubAuthMonitor.shared.check() }
                if body["id"] as? String != "github" { monitor.check(backend.map { [$0] }) }
                payload = monitor.remotePayload()
            case "update":
                guard let backend else {
                    sendError(400, "update needs the backend's id.", on: connection)
                    return
                }
                let message = BackendUpdater.shared.request(backend, .manual)
                payload = monitor.remotePayload()
                payload["message"] = message
            case "signIn", "cancelSignIn":
                guard let backend else {
                    sendError(400, "\(action) needs the backend's id.", on: connection)
                    return
                }
                var message = "Sign-in cancelled."
                if action == "signIn" {
                    // A client from before pasted codes sends no method: it can only show Terminal's words.
                    message = monitor.signIn(backend, terminal: body["method"] as? String != "code")
                } else {
                    monitor.cancelSignIn(backend)
                }
                payload = monitor.remotePayload()
                payload["message"] = message
            case "submitSignInCode":
                // The code is a secret: it goes to the CLI's input and into no reply, log or status.
                guard let backend, let code = body["code"] as? String else {
                    sendError(400, "submitSignInCode needs the backend's id and the code.", on: connection)
                    return
                }
                guard let message = monitor.submitSignInCode(backend, code: code) else {
                    sendError(409, "No \(backend.name) sign-in is waiting for a code. Sign in again for a new link.", on: connection)
                    return
                }
                payload = monitor.remotePayload()
                payload["message"] = message
            default:
                sendError(400, "Unknown backends action \(action).", on: connection)
                return
            }
            payload["github"] = GitHubAuthMonitor.shared.remotePayload()
            sendJSON(payload, on: connection)
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    /// The shared skills library (names, which backends see each, problems) and folder-rule drift;
    /// actions turn a skill on or off, relink, or start a drift check. Never file contents.
    @MainActor
    func handleSkills(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let hub = SkillsHub.shared
        switch request.method {
        case "GET":
            hub.refresh()
            hub.checkDriftIfStale()
            sendJSON(hub.remotePayload(), on: connection)
        case "POST":
            guard request.body.count <= 4096,
                  let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let action = body["action"] as? String else {
                sendError(400, "Send an action: setEnabled (with name and enabled), sync or check.", on: connection)
                return
            }
            do {
                switch action {
                case "setEnabled":
                    guard let name = body["name"] as? String, let enabled = body["enabled"] as? Bool else {
                        sendError(400, "setEnabled needs a skill name and enabled true or false.", on: connection)
                        return
                    }
                    try hub.setEnabled(name, enabled)
                case "sync": try hub.sync()
                case "check": hub.refresh(); hub.checkDrift()
                default:
                    sendError(400, "Unknown skills action \(action).", on: connection)
                    return
                }
                sendJSON(hub.remotePayload(), on: connection)
            } catch {
                sendError(400, error.localizedDescription, on: connection)
            }
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    /// The secrets broker: names, field names and sync state (never a value), and a request to
    /// unlock Bitwarden and sync, which shows the password dialog on the Mac.
    @MainActor
    func handleSecrets(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let hub = SecretsHub.shared
        switch request.method {
        case "GET":
            sendJSON(hub.remotePayload(), on: connection)
        case "POST":
            guard request.body.count <= 1024,
                  let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  body["action"] as? String == "sync" else {
                sendError(400, "The only secrets action is sync.", on: connection)
                return
            }
            hub.requestSync(from: "a paired device")
            sendJSON(hub.remotePayload(), on: connection)
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    /// Shared MCP servers: the list and sign-in states (never a token), and actions on them.
    /// Approving presses the consent page's own button in the agent Chrome.
    @MainActor
    func handleMCP(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let hub = MCPServerHub.shared
        switch request.method {
        case "GET":
            if request.query("summary") == "1" {
                let names = hub.snapshot.servers.compactMap { server -> String? in
                    guard server.enabled, hub.states[server.name]?.phase == .ready else { return nil }
                    return server.connector?.listing.title ?? server.name
                }
                sendJSON(["supportsConnectors": true, "connected": names], on: connection)
                return
            }
            var payload = hub.remotePayload()
            if let tab = request.query("tab").flatMap(UUID.init(uuidString:)) {
                payload["tabDisabled"] = MCPBackendConfig.tabDisabled(tab).sorted()
            }
            sendJSON(payload, on: connection)
        case "POST":
            guard request.body.count <= 4096,
                  let body = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
                  let action = body["action"] as? String, let name = body["name"] as? String else {
                sendError(400, "Send an action and the name of a server Cantrip knows.", on: connection)
                return
            }
            if ConnectorAction.actions.contains(action) {
                Task { @MainActor in
                    do {
                        let change = try JSONDecoder().decode(ConnectorAction.self, from: request.body)
                        try await hub.perform(change)
                        self.sendJSON(hub.remotePayload(), on: connection)
                    } catch let error as CantripHomeError {
                        self.sendError(error.status, error.message, on: connection)
                    } catch {
                        self.sendError(400, "Could not update Connectors. Check your connection and Mac settings, then retry.", on: connection)
                    }
                }
                return
            }
            guard hub.server(name) != nil, !hub.changingConnectors.contains(name) else {
                sendError(409, "The connection changed. Refresh and try again.", on: connection)
                return
            }
            let enabled = body["enabled"] as? Bool
            do {
                switch action {
                case "connect": hub.connect(name)
                case "approve", "decline": hub.respond(name, approve: action == "approve")
                case "cancel": hub.cancel(name)
                case "signOut": Task { await hub.signOut(name) }
                case "setEnabled":
                    guard let enabled else { throw URLError(.badURL) }
                    try hub.update { snapshot in
                        if let index = snapshot.servers.firstIndex(where: { $0.name == name }) { snapshot.servers[index].enabled = enabled }
                    }
                case "setBackend":
                    guard let enabled, let backend = (body["backend"] as? String).flatMap(BackendKind.init(rawValue:)) else {
                        throw URLError(.badURL)
                    }
                    try hub.update { snapshot in
                        guard let index = snapshot.servers.firstIndex(where: { $0.name == name }) else { return }
                        var off = Set(snapshot.servers[index].disabledBackends)
                        if enabled { off.remove(backend.rawValue) } else { off.insert(backend.rawValue) }
                        snapshot.servers[index].disabledBackends = off.sorted()
                    }
                case "setRole":
                    guard let enabled, let role = (body["role"] as? String).flatMap(MCPRole.parse) else {
                        throw URLError(.badURL)
                    }
                    try hub.setRole(server: name, role: role, enabled: enabled)
                case "setTab":
                    guard let enabled, let tab = (body["tab"] as? String).flatMap(UUID.init(uuidString:)) else { throw URLError(.badURL) }
                    hub.setTab(tab, server: name, enabled: enabled)
                default:
                    sendError(400, "Unknown MCP action \(action).", on: connection)
                    return
                }
                sendJSON(hub.remotePayload(), on: connection)
            } catch {
                sendError(400, "That MCP change needs a server name and on or off (and a backend or tab).", on: connection)
            }
        default:
            sendError(405, "method not allowed", on: connection)
        }
    }

    @MainActor
    func handleMacAccess(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        guard request.body.count <= 24000 else { sendError(413, "Mac access request is too large.", on: connection); return }
        let desktop = desktopOverride ?? RemoteDesktop.shared
        do {
            if request.path == "/api/v1/mac-access" {
                if request.method == "GET" {
                    let snapshot = desktop.snapshot()
                    sendEncoded(on: connection) { try JSONEncoder().encode(snapshot) }
                } else if request.method == "POST" {
                    guard let json = request.json, Set(json.keys) == ["permission"],
                          let raw = json["permission"] as? String, let permission = MacPermission(rawValue: raw) else {
                        throw SessionModelSettingsError(400, "Choose a supported settings pane.")
                    }
                    try MacAttention.shared.openSettings(permission)
                    sendJSON(["opened": true], on: connection)
                } else { throw SessionModelSettingsError(405, "method not allowed") }
                return
            }
            guard request.method == "POST", let json = request.json else {
                throw SessionModelSettingsError(405, "Use an explicit Mac access action.")
            }
            if request.path == "/api/v1/desktop/start" {
                struct Start: Decodable { let control: Bool }
                guard Set(json.keys) == ["control"] else { throw SessionModelSettingsError(400, "Provide control only.") }
                let action = try JSONDecoder().decode(Start.self, from: request.body)
                let lease = try desktop.start(control: action.control)
                sendEncoded(on: connection) { try JSONEncoder().encode(lease) }
                return
            }
            struct Action: Decodable {
                let id: UUID
                let token: String
                let displayID: UInt32?
                let sequence: Int?
                let encrypted: String?
            }
            let action = try JSONDecoder().decode(Action.self, from: request.body)
            switch request.path {
            case "/api/v1/desktop/stop":
                guard Set(json.keys) == ["id", "token"] else { throw SessionModelSettingsError(400, "Unexpected stop fields.") }
                try desktop.stop(id: action.id, token: action.token)
                sendJSON(["stopped": true], on: connection)
            case "/api/v1/desktop/frame":
                guard Set(json.keys) == ["id", "token", "displayID"], let displayID = action.displayID else {
                    throw SessionModelSettingsError(400, "Choose a display.")
                }
                let pairingToken = token
                Task {
                    do {
                        let frame = try await desktop.frame(id: action.id, token: action.token, displayID: displayID)
                        guard self.token == pairingToken, !self.token.isEmpty else {
                            sendError(401, "Pairing changed during capture.", on: connection)
                            return
                        }
                        sendEncoded(on: connection) { try JSONEncoder().encode(frame) }
                    } catch let error as SessionModelSettingsError {
                        sendError(error.status, error.message, on: connection)
                    } catch {
                        sendError(503, "The Mac cannot capture this screen. Protected dialogs or a locked session may require local interaction.", on: connection)
                    }
                }
            case "/api/v1/desktop/input":
                guard Set(json.keys) == ["id", "token", "sequence", "encrypted"],
                      let sequence = action.sequence, let encrypted = action.encrypted else {
                    throw SessionModelSettingsError(400, "Provide the encrypted input and sequence.")
                }
                try desktop.input(id: action.id, token: action.token, sequence: sequence, encrypted: encrypted)
                sendJSON(["accepted": true], on: connection)
            default: throw SessionModelSettingsError(404, "Mac access action not found.")
            }
        } catch let error as SessionModelSettingsError {
            sendError(error.status, error.message, on: connection)
        } catch {
            sendError(400, "Invalid Mac access request.", on: connection)
        }
    }

}

// MARK: - Muse

extension RemoteControlServer {
    /// `GET /api/v1/muse`: Muse's status and feeds (never a credential). `POST /api/v1/muse/check`
    /// checks the login now; `POST /api/v1/muse/feeds/<id>/poll` reads that feed's chat now.
    /// Setting feeds up, pausing and removing them are Settings actions (`museFeed.*`).
    func handleMuse(_ request: HTTPRequest, on connection: RemoteRequestConnection) {
        let parts = request.path.split(separator: "/").dropFirst(3).map(String.init)
        Task { @MainActor in
            switch (request.method, parts) {
            case ("GET", []):
                self.sendJSON(Self.museSnapshot(), on: connection)
            case ("POST", ["check"]):
                _ = await MuseConnector.shared.check()
                // A turned-down login is copied from Chrome right away when Chrome has a newer one.
                await MuseLoginWatcher.shared.tick(manual: true)
                self.sendJSON(Self.museSnapshot(), on: connection)
            case ("GET", ["requests"]):
                self.sendJSON(["requests": MuseRequests.shared.cards.map(\.snapshot)], on: connection)
            case ("POST", let path) where path.count == 3 && path[0] == "requests":
                // The card's Send, Edit and Cancel, from a paired app (the way it answers approvals).
                // Home, tabs, scheduled runs, messages and the CLI have no path here.
                guard let id = UUID(uuidString: path[1]) else { self.sendError(404, "No such Muse request.", on: connection); return }
                let json = request.body.isEmpty ? [:] : (request.json ?? ["_invalid": true])
                guard Set(json.keys).isSubset(of: ["text", "override"]), json["text"] == nil || json["text"] is String,
                      json["override"] == nil || json["override"] is Bool else {
                    self.sendError(400, "Send {\"text\": the card's text, \"override\": true for Send anyway}, or nothing.", on: connection)
                    return
                }
                let text = json["text"] as? String
                let action: MuseRequests.Action
                switch path[2] {
                case "send": action = .send(text: text, override: json["override"] as? Bool ?? false)
                case "edit":
                    guard let text else { self.sendError(400, "Edit needs the new text.", on: connection); return }
                    action = .edit(text)
                case "cancel": action = .cancel
                default: self.sendError(404, "not found", on: connection); return
                }
                do {
                    let card = try MuseRequests.shared.perform(id, action, via: "a paired device")
                    self.sendJSON(["card": card.snapshot], on: connection)
                } catch let failure as MuseRequests.Failure {
                    var body: [String: Any] = ["error": failure.message]
                    body["card"] = MuseRequests.shared.record(id)?.card.snapshot
                    self.sendJSON(body, status: failure.status, on: connection)
                } catch {
                    self.sendError(500, error.localizedDescription, on: connection)
                }
            case ("POST", let path) where path.count == 3 && path[0] == "feeds" && path[2] == "poll":
                guard MuseFeeds.shared.feed(path[1]) != nil else { self.sendError(404, "No such Muse feed.", on: connection); return }
                let outcomes = await MuseFeeds.shared.tick(force: true, only: path[1])
                var body = Self.museSnapshot()
                body["outcomes"] = outcomes
                self.sendJSON(body, on: connection)
            default:
                self.sendError(request.method == "GET" || request.method == "POST" ? 404 : 405, "not found", on: connection)
            }
        }
    }

    @MainActor
    static func museSnapshot() -> [String: Any] {
        let status = MuseConnector.shared.status
        var statusObject: [String: Any] = ["state": status.state.rawValue, "label": status.summary, "demo": status.demo]
        statusObject["checkedAt"] = status.checkedAt.map(ISODate.string(from:))
        statusObject["account"] = status.account
        let feeds: [[String: Any]] = MuseFeeds.shared.feeds.map { feed in
            var object: [String: Any] = [
                "id": feed.id, "title": feed.title, "taskID": feed.taskID.uuidString, "state": feed.state.rawValue,
                "statusLine": feed.statusLine, "lastSeq": feed.lastSeq, "dedupeField": feed.dedupeField,
                "added": feed.stats.added, "updated": feed.stats.updated, "unchanged": feed.stats.unchanged,
                "rejectedItems": feed.stats.rejectedItems, "ignoredMessages": feed.stats.ignoredMessages,
            ]
            object["lastResultAt"] = feed.lastResultAt.map(ISODate.string(from:))
            object["lastError"] = feed.lastError
            return object
        }
        return ["enabled": AppSettings.shared.museEnabled, "demo": AppSettings.shared.museDemo,
                "status": statusObject, "feeds": feeds, "loginSteps": MuseStatus.loginSteps]
    }
}

