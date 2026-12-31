import AppKit
import Foundation

/// The agent Chrome (DevTools on 127.0.0.1, `BrowserPreview.port`), used for MCP sign-ins: Cantrip
/// opens the consent page there, shows it in Cantrip, and clicks the page's own approve button
/// only after you approve in Cantrip. Page text is the site's content: shown, never obeyed.
struct AgentChrome {
    var port = BrowserPreview.port
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    struct Tab: Equatable {
        var id: String
        var socket: URL
    }

    struct Page: Codable, Equatable {
        var title: String
        var host: String
        var url: String
        var text: String
        var buttons: [String]
        /// The page asks for an email or password.
        var login: Bool
        /// The label of the button that grants access, if the page has one.
        var approve: String?
    }

    private func endpoint(_ path: String) -> URL? { URL(string: "http://127.0.0.1:\(port)\(path)") }

    func isRunning() async -> Bool {
        guard let url = endpoint("/json/version") else { return false }
        return (try? await session.data(from: url)) != nil
    }

    /// DevTools' `/json/new?<address>`, with the address percent-encoded whole: Chrome unescapes it
    /// once, and since Chrome 156 reads a raw `&` as the end of the address, which cut sign-in
    /// addresses down to their first parameter (no `client_id`, PKCE or `redirect_uri`).
    static func newTabPath(for address: URL) -> String {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        return "/json/new?" + (address.absoluteString.addingPercentEncoding(withAllowedCharacters: unreserved) ?? address.absoluteString)
    }

    func open(_ address: URL) async throws -> Tab {
        guard let url = endpoint(Self.newTabPath(for: address)) else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        let (data, _) = try await session.data(for: request)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = object["id"] as? String, let socket = (object["webSocketDebuggerUrl"] as? String).flatMap(URL.init(string:)),
              ["127.0.0.1", "localhost"].contains(socket.host ?? "") else {
            throw URLError(.cannotConnectToHost)
        }
        return Tab(id: id, socket: socket)
    }

    func close(_ tab: Tab) async {
        guard let url = endpoint("/json/close/\(tab.id)") else { return }
        _ = try? await session.data(from: url)
    }

    /// Runs one DevTools command on the tab.
    func call(_ tab: Tab, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let socket = session.webSocketTask(with: tab.socket)
        socket.maximumMessageSize = 16 * 1024 * 1024
        socket.resume()
        defer { socket.cancel(with: .normalClosure, reason: nil) }
        let body = try JSONSerialization.data(withJSONObject: ["id": 1, "method": method, "params": params])
        try await socket.send(.string(String(decoding: body, as: UTF8.self)))
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            let message = try await socket.receive()
            let data: Data
            switch message {
            case .string(let text): data = Data(text.utf8)
            case .data(let raw): data = raw
            @unknown default: continue
            }
            guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["id"] as? Int == 1 else { continue }
            if let error = object["error"] as? [String: Any] {
                throw MCPOAuth.Failure(kind: .denied, message: "Agent Chrome: \(error["message"] as? String ?? "error")")
            }
            return object["result"] as? [String: Any] ?? [:]
        }
        throw URLError(.timedOut)
    }

    static let approvePattern = "^(allow|approve|authorize|authorise|accept|confirm|grant|continue|yes)\\b"
    /// An option that grants free, guest or anonymous access instead of your account's
    /// ("Continue as a free user"). Cantrip never presses one.
    static let limitedPattern = "\\b(free|guest|anonymous(ly)?|no account|without (an? )?(account|sign[ -]?in|signing in|log[ -]?in|logging in))\\b"
    /// An option that signs in to an account first ("Sign in with seats.aero Pro", "Log in").
    static let signInPattern = "\\b(sign|log)[ -]?in\\b|^continue with\\b"

    /// What the sign-in does with the page in front of it.
    enum Step: Equatable {
        /// Ask you, then press exactly this button.
        case approve(String)
        /// Log in to the site in agent Chrome first. `declined` is the free or guest option Cantrip won't press.
        case logIn(declined: String?)
        /// Loading, or nothing to press yet.
        case wait
    }

    static func step(for page: Page) -> Step {
        func matches(_ label: String, _ pattern: String) -> Bool {
            label.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
        }
        let limited = page.buttons.first { matches($0, limitedPattern) }
        let signIn = page.buttons.contains { matches($0, signInPattern) && !matches($0, limitedPattern) }
        if page.login || (limited != nil && signIn) { return .logIn(declined: limited) }
        if let approve = page.buttons.first(where: { matches($0, approvePattern) && !matches($0, limitedPattern) }) {
            return .approve(approve)
        }
        return limited.map { .logIn(declined: $0) } ?? .wait
    }

    static let inspectScript = """
    (() => { const labels = [...document.querySelectorAll('button,a[role=button],input[type=submit],input[type=button]')]
        .filter(e => e.offsetParent !== null).map(e => (e.innerText || e.value || '').trim()).filter(Boolean);
      return JSON.stringify({ title: document.title || '', host: location.host, url: location.href.slice(0, 400),
        text: ((document.body && document.body.innerText) || '').replace(/\\s+\\n/g, '\\n').slice(0, 1200),
        buttons: labels.slice(0, 20), login: !!document.querySelector('input[type=password],input[type=email]') }); })()
    """

    /// Presses the visible button labelled exactly `label` (the one you approved), or none.
    static func approveScript(label: String) -> String {
        let literal = (try? JSONEncoder().encode(label)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
        return """
        (() => { const want = \(literal);
          const b = [...document.querySelectorAll('button,a[role=button],input[type=submit],input[type=button]')]
            .filter(e => e.offsetParent !== null).find(e => (e.innerText || e.value || '').trim() === want);
          if (!b) return 'none'; b.click(); return 'clicked'; })()
        """
    }

    func inspect(_ tab: Tab) async throws -> Page {
        let result = try await call(tab, "Runtime.evaluate", ["expression": Self.inspectScript, "returnByValue": true])
        guard let value = (result["result"] as? [String: Any])?["value"] as? String,
              var page = try? JSONDecoder().decode(Page.self, from: Data(value.utf8)) else {
            throw URLError(.cannotParseResponse)
        }
        if case .approve(let label) = Self.step(for: page) { page.approve = label }
        return page
    }

    func screenshot(_ tab: Tab) async -> String? {
        let result = try? await call(tab, "Page.captureScreenshot", ["format": "jpeg", "quality": 55])
        return result?["data"] as? String
    }

    func clickApprove(_ tab: Tab, label: String) async throws -> Bool {
        let result = try await call(tab, "Runtime.evaluate", ["expression": Self.approveScript(label: label), "returnByValue": true])
        return (result["result"] as? [String: Any])?["value"] as? String == "clicked"
    }
}

/// MCP servers as the host runs them: the shared list, each server's sign-in state, and sign-ins
/// in progress (with the page waiting for your OK). Settings and every Remote client show this.
@MainActor
final class MCPServerHub: ObservableObject {
    static let shared = MCPServerHub()

    enum Phase: String, Codable {
        /// Local, or signed in.
        case ready
        case needsSignIn
        case connecting
        /// The consent page is open in agent Chrome, waiting for Approve in Cantrip.
        case awaitingApproval
        /// The site wants you to log in first; finish that in agent Chrome.
        case needsLogin
        case locked
        case failed
    }

    struct State: Codable, Equatable {
        var phase: Phase
        var message: String?
        var page: AgentChrome.Page?
        /// A JPEG of the page, base64.
        var screenshot: String?
        var expiresAt: Date?
        var updatedAt = Date()
    }

    @Published private(set) var snapshot: MCPRegistry.Snapshot
    @Published private(set) var states: [String: State] = [:]
    @Published var directory = ConnectorDirectory.recommendations
    var directoryCursor: String?
    var refreshingDirectory = false
    var changingConnectors = Set<String>()
    let composio: ComposioConnector
    private(set) lazy var connectorIndex = ConnectorIndex(snapshot.servers)
    private(set) var connectorAuthorizations = [String: UUID]()
    /// Bumps when anything a client shows changes.
    @Published private(set) var revision = UUID()
    /// A sign-in needs your OK (approve or log in), for push alerts.
    var onNeedsAttention: ((String, Phase) -> Void)?

    private var decisions: [String: CheckedContinuation<Bool, Never>] = [:]
    private var flows: [String: Task<Void, Never>] = [:]
    let signIns: MCPSignIns
    var chrome = AgentChrome()
    /// Finds where a server signs in; tests replace it.
    var discoveryTransport: MCPOAuth.Transport = MCPOAuth.defaultTransport
    var openInDefaultBrowser: (URL) -> Void = { NSWorkspace.shared.open($0) }
    /// Asks a server, without credentials, whether it needs a sign-in; tests replace it.
    var accessProbe: (URL, [String: String]) async -> MCPOAuth.Access = { await MCPOAuth.detectAccess(server: $0, headers: $1) }
    /// Syncs backend configs after registry writes; tests may inject failures to verify atomic rollback.
    var backendSync: (MCPRegistry.Snapshot) throws -> Void = { try MCPMigration.sync($0) }
    var registrySave: (MCPRegistry.Snapshot) throws -> Void = { try MCPRegistry.save($0) }

    init(signIns: MCPSignIns = .shared, snapshot: MCPRegistry.Snapshot? = nil, composio: ComposioConnector = .init()) {
        self.signIns = signIns
        self.composio = composio
        self.snapshot = snapshot ?? MCPRegistry.load() ?? MCPRegistry.Snapshot()
    }

    func server(_ name: String) -> MCPServer? { snapshot.servers.first { $0.name == name } }

    func reload() {
        apply(MCPRegistry.load() ?? snapshot)
    }

    func update(_ change: (inout MCPRegistry.Snapshot) -> Void) throws {
        var copy = snapshot
        change(&copy)
        try registrySave(copy)
        apply(copy)
        do { try backendSync(copy) } catch { Log.write("mcp: couldn't update backend configs: \(error.localizedDescription)") }
    }

    /// Transactional registry + backend-config update: propagates `backendSync` errors and restores
    /// the prior registry snapshot and backend configs if synchronization fails, surfacing any
    /// restoration failure explicitly.
    func updateStrict(_ change: (inout MCPRegistry.Snapshot) -> Void) throws {
        let prior = snapshot
        var copy = snapshot
        change(&copy)
        try registrySave(copy)
        do {
            try backendSync(copy)
        } catch let syncError {
            var restoreErrors: [String] = []
            do {
                try registrySave(prior)
            } catch {
                restoreErrors.append("registry-restore: \(error.localizedDescription)")
            }
            do {
                try backendSync(prior)
            } catch {
                restoreErrors.append("backend-sync-restore: \(error.localizedDescription)")
            }
            if !restoreErrors.isEmpty {
                let detail = restoreErrors.joined(separator: "; ")
                Log.write("mcp: strict sync failed and restoration incomplete: \(detail)")
                throw CantripHomeError(500, "Backend sync failed (\(syncError.localizedDescription)) and restoration encountered errors: \(detail)")
            }
            throw syncError
        }
        apply(copy)
    }

    /// Takes a new list. A server whose sign-in setting or address changed drops the state shown
    /// for the old one (a server switched to no sign-in kept "Not signed in" until Cantrip
    /// restarted): one without sign-in is ready, one with it is read again from the keychain.
    private func apply(_ new: MCPRegistry.Snapshot) {
        let old = snapshot
        snapshot = new
        connectorIndex = ConnectorIndex(new.servers)
        revision = UUID()
        HomeLazyMCPHost.shared.clearCache()
        let previous = Dictionary(old.servers.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(new.servers.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for name in Set(previous.keys).union(current.keys) where previous[name] != current[name] {
            let before = previous[name], after = current[name]
            if HomeRelayPool.fingerprint(for: before) != HomeRelayPool.fingerprint(for: after) {
                HomeRelayPool.shared.invalidate(server: name)
            }
        }
        // Another address or sign-in setting (or none: the server is gone) starts over.
        for (name, before) in previous where before.oauth != current[name]?.oauth || before.url != current[name]?.url {
            signIns.alerts.forget(name)
        }
        var recheck = false
        for name in Set(states.keys).union(flows.keys) {
            let before = previous[name], after = current[name]
            if before?.connector != nil && before != after {
                connectorAuthorizations[name] = after?.enabled == true && states[name]?.phase == .ready
                    && before?.url == after?.url && before?.oauth == after?.oauth ? UUID() : nil
            }
            guard before?.oauth != after?.oauth || before?.url != after?.url else { continue }
            // A sign-in started for the old setting has nothing left to finish.
            cancel(name)
            states[name] = nil
            MCPHost.shared.resolveAlert(name)
            if let after, !after.oauth {
                set(name, State(phase: .ready))
            } else if after != nil {
                recheck = true
            }
        }
        if recheck { Task { await refreshStates() } }
    }

    /// A tab's own switch for one server.
    func setTab(_ tab: UUID, server name: String, enabled: Bool) {
        let key = MCPBackendConfig.tabDisabledKey(tab)
        var off = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if enabled { off.remove(name) } else { off.insert(name) }
        UserDefaults.standard.set(off.isEmpty ? nil : off.sorted(), forKey: key)
        revision = UUID()
    }

    /// Sets per-role enablement (`home`, `agents`, or `tabs`) for one server.
    func setRole(server name: String, role: MCPRole, enabled: Bool) throws {
        try update { snapshot in
            guard let index = snapshot.servers.firstIndex(where: { $0.name == name }) else { return }
            snapshot.servers[index].roleOverrides[role.rawValue] = enabled
        }
    }

    func set(_ name: String, _ state: State) {
        states[name] = state
        if server(name)?.connector != nil {
            if state.phase == .ready {
                if connectorAuthorizations[name] == nil { connectorAuthorizations[name] = UUID() }
            } else {
                connectorAuthorizations[name] = nil
                HomeLazyMCPHost.shared.clearCache()
            }
        }
        revision = UUID()
        if ![.awaitingApproval, .needsLogin, .needsSignIn, .locked].contains(state.phase) { MCPHost.shared.resolveAlert(name) }
    }

    /// Reads each OAuth server's sign-in from the Keychain.
    func refreshStates() async {
        for server in snapshot.servers {
            if server.connector?.isManaged == true {
                guard flows[server.name] == nil, !changingConnectors.contains(server.name) else { continue }
                do {
                    let ready = try composio.configured && composio.connected(server: server.name)
                    set(server.name, State(phase: ready ? .ready : .needsSignIn))
                } catch {
                    set(server.name, State(phase: .locked, message: "Check Composio in Connectors on your Mac."))
                }
                continue
            }
            guard server.oauth else {
                // Sign-in phases belong to OAuth servers; only a keychain problem the relay reported
                // stays, until the credentials can be read again.
                let phase = states[server.name]?.phase
                if phase == .ready { continue }
                if phase == .locked || phase == .failed {
                    guard await signIns.canReadCredentials(of: server), self.server(server.name) == server else { continue }
                    signIns.alerts.forget(server.name)
                }
                set(server.name, State(phase: .ready))
                continue
            }
            if flows[server.name] != nil || changingConnectors.contains(server.name) { continue }
            do {
                let credential = try await signIns.credential(server.name)
                signIns.alerts.forget(server.name, [.locked, .unreadable])
                var problem: MCPOAuth.Failure?
                if let credential { problem = await signIns.problem(server.name, with: credential) }
                guard self.server(server.name) == server, flows[server.name] == nil, !changingConnectors.contains(server.name) else { continue }
                if let problem {
                    // A saved sign-in the provider refused isn't ready: it needs Connect until there's a new one.
                    set(server.name, problemState(server.name, problem.message))
                } else if let credential {
                    set(server.name, State(phase: .ready, expiresAt: credential.expiresAt))
                } else {
                    set(server.name, State(phase: .needsSignIn, message: "Not signed in."))
                }
            } catch {
                guard self.server(server.name) == server, flows[server.name] == nil, !changingConnectors.contains(server.name) else { continue }
                set(server.name, problemState(server.name, error.localizedDescription))
            }
        }
    }

    /// What to show for a problem reading `name`'s sign-in or credential. "Locked" only when the
    /// keychain is; one server's unreadable sign-in needs a new Connect.
    private func problemState(_ name: String, _ message: String) -> State {
        let phase: Phase = message == MCPSecrets.Failure.locked.localizedDescription ? .locked
            : server(name)?.oauth == false ? .failed : .needsSignIn
        let safe = server(name)?.connector == nil ? message : "Check your Mac Keychain and reconnect this account."
        return State(phase: phase, message: safe)
    }

    /// A relayed call or the regular refresh found the sign-in expired or the keychain locked.
    /// Alerts once for each cause until it's over.
    func reportProblem(_ name: String, _ message: String) {
        guard flows[name] == nil else { return }
        // A server without sign-in can only have a keychain problem (its credential header).
        guard message.contains("keychain") || server(name)?.oauth != false else { return }
        let state = problemState(name, message)
        set(name, state)
        guard signIns.alerts.isNew(name, .init(message: message)) else { return }
        onNeedsAttention?(name, state.phase)
    }

    // MARK: - Sign-in

    func connect(_ name: String) {
        guard let server = server(name), server.oauth, let address = server.url.flatMap(URL.init(string:)),
              flows[name] == nil, !changingConnectors.contains(name) else { return }
        if let grant = server.connector, grant.isManaged {
            set(name, State(phase: .connecting, message: "Finish connecting \(grant.listing.title) in the browser on your Mac."))
            flows[name] = Task {
                defer { flows[name] = nil }
                do {
                    try await composio.connect(server: name, listing: grant.listing, open: openInDefaultBrowser)
                    try Task.checkCancellation()
                    set(name, State(phase: .ready))
                } catch {
                    set(name, State(phase: .failed, message: Task.isCancelled ? "Sign-in cancelled." : "Could not connect. Check Composio on your Mac and retry."))
                }
            }
            return
        }
        set(name, State(phase: .connecting, message: "Finding where \(name) signs in…"))
        flows[name] = Task { [weak self] in
            guard let self else { return }
            // A server that answers without a sign-in (and names no sign-in server) needs none.
            if await self.accessProbe(address, server.headers) == .open, !Task.isCancelled, self.signsIn(name, at: server.url) {
                self.flows[name] = nil
                do {
                    try self.update { snapshot in
                        if let index = snapshot.servers.firstIndex(where: { $0.name == name }) { snapshot.servers[index].oauth = false }
                    }
                    self.set(name, State(phase: .ready, message: "\(name) answers without signing in, so it needs no sign-in."))
                    Log.write("mcp: \(name) answers without signing in; it no longer signs in with OAuth")
                } catch {
                    self.set(name, State(phase: .failed, message: "\(name) needs no sign-in, but Cantrip couldn't save that: \(error.localizedDescription)"))
                }
                return
            }
            do {
                try await self.signIn(name, address: address)
                let credential = try await self.signIns.credential(name)
                if self.signsIn(name, at: server.url) { self.set(name, State(phase: .ready, message: "Signed in.", expiresAt: credential?.expiresAt)) }
                Log.write("mcp: \(name) signed in through Cantrip")
            } catch {
                // Cancel stops the flow wherever it waits (often a network call): that's a cancelled
                // sign-in, not a failure with Swift's CancellationError text.
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                let failure = cancelled ? MCPOAuth.Failure(kind: .denied, message: "Sign-in was cancelled.") : error as? MCPOAuth.Failure
                let message = server.connector == nil ? (failure?.message ?? error.localizedDescription)
                    : (cancelled ? "Sign-in cancelled." : "Sign-in didn’t finish. Check the service in your Mac browser and retry.")
                if self.signsIn(name, at: server.url) {
                    self.set(name, State(phase: failure?.kind == .keychain ? .locked : (failure?.kind == .denied ? .needsSignIn : .failed),
                                         message: message))
                }
                Log.write("mcp: \(name) sign-in \(cancelled ? "cancelled" : "failed: \(message)")")
            }
            self.flows[name] = nil
        }
    }

    /// Whether `name` still signs in with OAuth at `url`. A sign-in whose server stopped signing in,
    /// or moved, while it ran leaves the new state alone.
    private func signsIn(_ name: String, at url: String?) -> Bool {
        server(name).map { $0.oauth && $0.url == url } ?? false
    }

    /// Approve (or decline) the consent page waiting for `name`.
    func respond(_ name: String, approve: Bool) {
        decisions.removeValue(forKey: name)?.resume(returning: approve)
    }

    func cancel(_ name: String) {
        respond(name, approve: false)
        flows[name]?.cancel()
    }

    func signOut(_ name: String) async {
        guard changingConnectors.insert(name).inserted else { return }
        defer { changingConnectors.remove(name) }
        if server(name)?.connector != nil { set(name, State(phase: .needsSignIn, message: "Signing out…")) }
        do {
            try await revokeCredentials(name)
            set(name, State(phase: .needsSignIn, message: "Signed out."))
        } catch {
            set(name, State(phase: .failed, message: "Could not sign out. Check the Keychain or provider and retry."))
        }
    }

    func revokeCredentials(_ name: String) async throws {
        cancel(name)
        await waitForSignIn(name)
        if server(name)?.connector?.isManaged == true {
            try await composio.disconnect(server: name)
        } else {
            try await signIns.signOut(name)
            if server(name)?.connector != nil { try await signIns.forgetClient(name) }
        }

    }

    func waitForSignIn(_ name: String) async {
        await flows[name]?.value
    }

    /// `.keychain` shows as "locked", so only a locked keychain gets it.
    private static func signInFailure(_ failure: MCPSecrets.Failure) -> MCPOAuth.Failure {
        MCPOAuth.Failure(kind: failure == .locked ? .keychain : .exchange, message: failure.localizedDescription)
    }

    private func signIn(_ name: String, address: URL) async throws {
        let isConnector = server(name)?.connector != nil
        var endpoints = try await MCPOAuth.discover(server: address, transport: isConnector ? MCPOAuth.connectorTransport : discoveryTransport)
        if isConnector { try endpoints.prepareConnectorConsent() }
        // Step-up: a server that refused a call for missing scope gets those scopes requested too.
        endpoints.scopes = await signIns.scopesForSignIn(name, discovered: endpoints.scopes, connector: isConnector)
        // Listen where the saved registration redirects, so it can be reused.
        var reusePort: UInt16?
        do {
            reusePort = try await signIns.registeredClient(name)?.port
        } catch let failure as MCPSecrets.Failure where failure.isUnreadable {
            set(name, State(phase: .connecting, message: "The saved sign-in for \(name) couldn't be read, so Cantrip is replacing it…"))
        } catch let failure as MCPSecrets.Failure {
            throw Self.signInFailure(failure)
        }
        let callback: MCPOAuth.Callback
        if let reused = try? MCPOAuth.Callback(port: reusePort ?? 0) { callback = reused } else { callback = try MCPOAuth.Callback() }
        defer { callback.cancel() }
        let client: MCPOAuth.RegisteredClient
        do {
            client = try await signIns.client(for: name, endpoints: endpoints, redirectURI: callback.redirectURI)
        } catch let failure as MCPSecrets.Failure {
            throw Self.signInFailure(failure)
        }
        let verifier = MCPOAuth.randomURLSafe(48), state = MCPOAuth.randomURLSafe(16)
        guard let url = MCPOAuth.authorizeURL(endpoints, clientID: client.clientID, redirectURI: callback.redirectURI,
                                              state: state, verifier: verifier) else {
            throw MCPOAuth.Failure(kind: .discovery, message: "Couldn't build the sign-in address.")
        }
        do {
            let fields = try await authorize(name, url: url, callback: callback, redirect: callback.redirectURI)
            guard fields["state"] == state else { throw MCPOAuth.Failure(kind: .denied, message: "The sign-in reply didn't match (state).") }
            guard let code = fields["code"] else {
                throw MCPOAuth.Failure(kind: .denied, message: "Sign-in was declined: \(fields["error_description"] ?? fields["error"] ?? "no code").")
            }
            set(name, State(phase: .connecting, message: "Saving the sign-in…"))
            _ = try await signIns.complete(server: name, endpoints: endpoints, clientID: client.clientID, clientSecret: client.clientSecret,
                                           redirectURI: callback.redirectURI, code: code, verifier: verifier)
        } catch let failure as MCPSecrets.Failure {
            throw Self.signInFailure(failure)
        } catch let failure as MCPOAuth.Failure where failure.kind == .provider || failure.kind == .needsSignIn {
            // The server refused this client or its code: the next try registers a new one.
            try? await signIns.forgetClient(name)
            throw failure
        }
    }

    /// Opens the consent page in agent Chrome and walks it with you; falls back to the Mac's
    /// default browser when agent Chrome isn't running. Returns the redirect's query fields.
    private func authorize(_ name: String, url: URL, callback: MCPOAuth.Callback, redirect: String) async throws -> [String: String] {
        if let grant = server(name)?.connector {
            try Task.checkCancellation()
            openInDefaultBrowser(url)
            set(name, State(phase: .needsLogin, message: "Review permissions for \(grant.listing.title) and finish signing in on your Mac."))
            onNeedsAttention?(name, .needsLogin)
            return try await withTaskCancellationHandler {
                try await callback.wait(timeout: 15 * 60)
            } onCancel: { callback.cancel() }
        }
        guard await chrome.isRunning(), let tab = try? await chrome.open(url) else {
            openInDefaultBrowser(url)
            set(name, State(phase: .needsLogin, message: "Agent Chrome isn't running, so the sign-in opened in the Mac's browser. Finish it there."))
            onNeedsAttention?(name, .needsLogin)
            return try await callback.wait(timeout: 15 * 60)
        }
        defer { Task { [chrome] in await chrome.close(tab) } }
        var asked = false, notedLogin = false
        let deadline = Date().addingTimeInterval(15 * 60)
        while !Task.isCancelled, Date() < deadline {
            if let fields = callback.result { return fields }
            try await Task.sleep(for: .milliseconds(1_200))
            if let fields = callback.result { return fields }
            guard let page = try? await chrome.inspect(tab) else { continue }
            if page.url.hasPrefix(redirect) { continue }
            // The sign-in server refused instead of showing a sign-in: say why, not its raw JSON.
            if let refusal = MCPOAuth.providerError(pageURL: page.url, title: page.title, text: page.text) {
                throw MCPOAuth.Failure(kind: .provider, message: "\(page.host) refused the sign-in: \(refusal). Retry, or check the server's address.")
            }
            let shot = await chrome.screenshot(tab)
            switch AgentChrome.step(for: page) {
            case .approve(let label) where !asked:
                asked = true
                set(name, State(phase: .awaitingApproval,
                                message: "\(page.host) asks to give Cantrip access to \(name). Approve to press “\(label)”.",
                                page: page, screenshot: shot))
                onNeedsAttention?(name, .awaitingApproval)
                let approved = await withCheckedContinuation { decisions[name] = $0 }
                guard approved else { throw MCPOAuth.Failure(kind: .denied, message: "You declined the sign-in.") }
                set(name, State(phase: .connecting, message: "Approved. Finishing the sign-in…", page: page, screenshot: shot))
                if !(try await chrome.clickApprove(tab, label: label)) {
                    throw MCPOAuth.Failure(kind: .denied, message: "The approve button disappeared before Cantrip could press it.")
                }
            case .logIn(let declined):
                if !notedLogin { onNeedsAttention?(name, .needsLogin) }
                notedLogin = true
                // Free or guest access isn't your account's: the site's sign-in comes first.
                let message = declined.map {
                    "\(page.host) offers “\($0)” instead of your account, which Cantrip won't press. Log in to \(page.host) "
                        + "in agent Chrome (Remote › Browser shows it), then Cantrip continues (or Connect again if the page doesn't return)."
                } ?? "\(page.host) wants you to log in first. Log in in agent Chrome (Remote › Browser shows it), then Cantrip continues."
                set(name, State(phase: .needsLogin, message: message, page: page, screenshot: shot))
            default:
                if !asked { set(name, State(phase: .connecting, message: "Opening \(page.host)…", page: page, screenshot: shot)) }
            }
        }
        throw MCPOAuth.Failure(kind: .denied, message: "Sign-in was cancelled.")
    }

    // MARK: - Remote

    /// What Remote clients show (no secrets: tokens never leave the Keychain).
    func remotePayload(includeScreenshots: Bool = true) -> [String: Any] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let servers: [[String: Any]] = snapshot.servers.map { server in
            var item: [String: Any] = [
                "name": server.name, "remote": server.isRemote, "oauth": server.oauth, "relayed": server.isRelayed,
                "enabled": server.enabled, "disabledBackends": server.disabledBackends,
                "disabledRoles": server.disabledRoles, "roleOverrides": server.roleOverrides,
                "source": server.source,
                // Whether a header or environment credential is in the keychain; never its name or value.
                "credentials": !server.secretHeaders.isEmpty || !server.secretEnv.isEmpty,
                "address": server.url ?? ([server.command.map { ($0 as NSString).lastPathComponent }].compactMap { $0 }
                    + server.args.map { ($0 as NSString).lastPathComponent }).joined(separator: " "),
            ]
            if let tools = server.tools { item["tools"] = tools }
            if let grant = server.connector { item["connector"] = connectorJSON(grant) }
            if var state = states[server.name] {
                if !includeScreenshots { state.screenshot = nil }
                if server.connector != nil {
                    state.page?.url = ""
                    state.page?.text = ""
                    state.screenshot = nil
                }
                if let data = try? encoder.encode(state), let object = try? JSONSerialization.jsonObject(with: data) {
                    item["state"] = object
                }
            }
            return item
        }
        return ["servers": servers, "revision": revision.uuidString, "supportsApproval": true,
                "supportsConnectors": true, "directory": connectorJSON(directory),
                "sharingEnabled": snapshot.importedAt != nil, "composioConfigured": composio.configured,
                "connectorAgents": SpecialistAgentStore.shared.agents.map { ["name": $0.name, "id": $0.id.uuidString] }]
    }

    private func connectorJSON(_ value: some Encodable) -> Any {
        do { return try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) }
        catch {
            Log.write("connectors: unable to encode directory or grant")
            return NSNull()
        }
    }
}
