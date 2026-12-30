import Foundation
#if canImport(CantripCluster)
import CantripCluster
#endif

/// Tool servers installed and signed in on the cluster's main device, called from the others
/// (docs/cluster.md, "Tool servers there"). A member sends one JSON-RPC message for one of its
/// tabs over the signed cluster route and gets the answer; the command, its files and every
/// credential stay on the main device.
///
/// The member's end: one session of one server.
final class HeadServerUpstream: Upstream, @unchecked Sendable {
    /// Longer than any tool here takes, so a call isn't given up on while the main device still works.
    static let callTimeout: TimeInterval = 900

    private let hello: MCPRelay.Hello, server: MCPServer
    private let deliver: (Data) -> Void, ended: (String) -> Void
    private let link = UUID().uuidString
    private let lock = NSLock()
    private var open: [String: Task<Void, Never>] = [:]
    private var finishing = false, stopped = false

    init(hello: MCPRelay.Hello, server: MCPServer, deliver: @escaping (Data) -> Void, ended: @escaping (String) -> Void) {
        (self.hello, self.server, self.deliver, self.ended) = (hello, server, deliver, ended)
    }

    static func unreachable(_ server: String, _ main: String) -> String {
        "\(server) runs on the main device (\(main)), which can't be reached right now, so nothing was called. Try again when it is back."
    }
    static func unanswered(_ server: String, _ main: String) -> String {
        "The main device (\(main)) stopped answering while \(server) worked, so it isn't known whether the call finished. Check before trying it again."
    }

    func send(_ message: Data, id: Any?) {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any], let method = object["method"] as? String else { return }
        guard let id = object["id"] else {
            if method == "notifications/cancelled", let target = (object["params"] as? [String: Any])?["requestId"] {
                lock.withLock { open.removeValue(forKey: Self.key(target)) }?.cancel() // The main device sees the connection go.
            }
            return
        }
        let key = Self.key(id)
        lock.withLock {
            guard !stopped else { return }
            open[key] = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let answer = await self.answer(object, id)
                let (mine, last) = self.lock.withLock { () -> (Bool, Bool) in
                    let mine = self.open.removeValue(forKey: key) != nil
                    return (mine && !self.stopped, self.finishing && self.open.isEmpty)
                }
                if mine { self.deliver(answer) }
                if last { self.ended("closed") }
            }
        }
    }

    func finishInput() {
        if lock.withLock({ finishing = true; return open.isEmpty }) { ended("closed") }
    }

    func stop() {
        let all = lock.withLock { () -> [Task<Void, Never>] in
            stopped = true
            defer { open = [:] }
            return Array(open.values)
        }
        all.forEach { $0.cancel() }
    }

    private static func key(_ id: Any) -> String { id is String ? "s:\(id)" : "n:\(id)" }

    private func answer(_ message: [String: Any], _ id: Any) async -> Data {
        #if canImport(CantripCluster)
        guard let membership = ClusterLink.shared.member.membership else {
            return MCPRelay.errorReply(id: id, message: "\(server.name) was on this cluster's main device, and this device isn't connected to one any more.")
        }
        let main = membership.coordinatorName
        if TabPin.withheld().contains(server.name.lowercased()), !HomeCopy.isOwnNetwork(URL(string: membership.address)?.host ?? "") {
            return MCPRelay.errorReply(id: id, message: "\(server.name) holds private data, and this device reaches the main one through a public address. Use the home network or Tailscale.")
        }
        guard let tab = hello.tab.flatMap(UUID.init(uuidString:)) else { return MCPRelay.errorReply(id: id, message: "\(server.name) runs on the main device, which only takes calls from a tab.") }
        // A server with private data is offered only when the owner shares it inside the cluster, and then to such a tab too.
        if StateStore.isExcludedSession(tab) || (TabPin.reason(tab) != nil && !TabPin.withheld().contains(server.name.lowercased())) {
            return MCPRelay.errorReply(id: id, message: "This tab holds private data, which stays on this device, so it can't use \(server.name) on the main device.")
        }
        var body: [String: Any] = ["server": server.name, "tab": tab.uuidString, "backend": hello.backend ?? "", "link": link, "message": message]
        body["epoch"] = ClusterLink.shared.runner.state.hosted[tab.uuidString]?.epoch
        do {
            let reply = try await ClusterLink.shared.post("relay/tool", body, timeout: Self.callTimeout)
            if reply.status == 200, var answer = reply.json["message"] as? [String: Any], answer["result"] != nil || answer["error"] != nil {
                answer["id"] = id
                answer["jsonrpc"] = "2.0"
                if let data = try? JSONSerialization.data(withJSONObject: answer, options: [.withoutEscapingSlashes]) { return data }
            }
            let why = reply.json["error"] as? String
            if reply.status == 404, reply.json["code"] as? String == "not-found" {
                return MCPRelay.errorReply(id: id, message: "\(server.name) runs on the main device (\(main)), which needs a newer Cantrip before other devices can use it.")
            }
            return MCPRelay.errorReply(id: id, message: why ?? "\(server.name) on the main device (\(main)) gave no usable answer (\(reply.status)).")
        } catch {
            let never: Set<URLError.Code> = [.cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet, .secureConnectionFailed]
            let started = (error as? URLError).map { !never.contains($0.code) } ?? true
            Log.write("cluster-tools: \(server.name) on the main device: \((error as? URLError).map { "error \($0.code.rawValue)" } ?? "no answer")")
            return MCPRelay.errorReply(id: id, message: started ? Self.unanswered(server.name, main) : Self.unreachable(server.name, main))
        }
        #else
        return MCPRelay.errorReply(id: id, message: "This build has no cluster support.")
        #endif
    }
}

#if canImport(CantripCluster)
/// The main device's end: checks each call as it would one of its own, then runs it on the server
/// its own sessions share.
final class ClusterTools: @unchecked Sendable {
    static let shared = ClusterTools()

    var registry: () -> [MCPServer] = { MCPRegistry.load()?.servers ?? [] }
    var policy: () -> AgentPolicyDocument = { AgentPolicyStore.shared.current() }
    var secrets: MCPSecrets.Store = .keychain
    var signIns: MCPSignIns = .shared
    var processes: MCPSharedProcesses = .shared
    /// A server nobody called for this long lets go of its process.
    var idleSeconds: TimeInterval = 600

    private struct Line { var seat: Upstream, waiting: [String: (Data) -> Void] = [:], used = Date() }
    private let lock = NSLock()
    private var lines: [String: Line] = [:]
    private var sweep: DispatchSourceTimer?

    /// Why a server isn't offered to other devices, or nil. Private servers and those tied to one
    /// device are never served, whatever a member asks for.
    /// The owner may share some of them inside the cluster (`shared`), never passwords or forms.
    static func withheld(_ server: MCPServer, policy: AgentPolicyDocument, shared: [String] = []) -> String? {
        let own = Set(policy.privacyGate.cloudRuns.excludeMCP.map { $0.lowercased() } + ["personal"]).subtracting(shared).union(ClusterKernel.neverShared)
        if own.contains(server.name.lowercased()) || BitwardenAutoUnlock.isBitwardenServer(name: server.name, isRemote: server.isRemote) { return "reads private data" }
        if ClusterBundles.exposesCredential(server) { return "has a credential in its arguments" }
        return nil
    }

    /// Runs one message; `reply` comes once, later. `onGone` hears when the member gave up.
    func handle(_ host: ClusterHost, device: String, _ json: [String: Any], isPublic: Bool = false, onGone: (@escaping () -> Void) -> Void = { _ in },
                reply: @escaping (ClusterHost.Reply) -> Void) throws {
        guard let name = json["server"] as? String, let message = json["message"] as? [String: Any], let method = message["method"] as? String, message["id"] != nil,
              let tab = (json["tab"] as? String).flatMap(UUID.init(uuidString:)), let link = json["link"] as? String, link.count <= 64,
              let backend = (json["backend"] as? String).flatMap(BackendKind.init(rawValue:)) else {
            throw ClusterError(code: "bad-request", message: "Malformed tool call.", status: 400)
        }
        // The device that runs the tab now, under its newest epoch. A tab of the member's own has none,
        // and must not be one this cluster has somewhere else.
        let checked: Void? = try host.withKernel { k in
            if let epoch = json["epoch"] as? Int { return try k.checkSession(tab.uuidString, deviceId: device, epoch: epoch) }
            guard !k.placedSessions().contains(where: { $0.id == tab.uuidString }) else {
                throw ClusterError(code: "stale-session", message: "This tab no longer runs on this device.", status: 409)
            }
        }
        guard checked != nil else { throw ClusterHost.noCluster }
        let params = message["params"] as? [String: Any] ?? [:], tool = params["name"] as? String
        let policy = policy()
        guard let server = registry().first(where: { $0.name == name }), !server.servedByHead, server.connector == nil,
              Self.withheld(server, policy: policy, shared: host.withKernel({ $0.sharedPrivateServers }) ?? []) == nil, !MCPShared.staysPerDevice(server) else {
            Log.write("cluster-tools: refused \(MCPRelay.logSafe(name)) for \(device), tab \(tab.uuidString.prefix(8)): not offered")
            throw ClusterError(code: "no-server", message: "The main device has no tool server \(name) for other devices.", status: 404)
        }
        // Private data goes between the owner's own devices only.
        if isPublic, Self.withheld(server, policy: policy) != nil {
            Log.write("cluster-tools: refused \(server.name) for \(device): through a public address")
            throw ClusterError(code: "public", message: "\(server.name) holds private data, which never leaves your own network.", status: 403)
        }
        if let why = refusal(server, tab: tab, backend: backend) ?? (method == "tools/call" ? refusal(server, tool: tool, params["arguments"], policy) : nil) {
            Log.write("cluster-tools: refused \(server.name)\(tool.map { "/" + MCPRelay.logSafe($0) } ?? "") for \(device), tab \(tab.uuidString.prefix(8))")
            throw ClusterError(code: "refused", message: why, status: 403)
        }
        if method == "tools/call" { Log.write("cluster-tools: \(server.name)/\(MCPRelay.logSafe(tool ?? "?")) for \(device), tab \(tab.uuidString), \(backend.rawValue)") }
        let hidden: [String], credentials: String
        do { (hidden, credentials) = (try secretValues(server), try MCPSharedProcesses.credentials(server, secrets)) } catch { throw ClusterError(code: "sign-in", message: "\(server.name) on the main device: \(error.localizedDescription)", status: 503) }
        // An edited server or a changed credential is a new line, so no call reaches a process with the old one.
        let session = "\(device)|\(link)|\(server.name)|", key = session + HomeRelayPool.fingerprint(for: server) + "|" + credentials
        leave { $0.hasPrefix(session) && $0 != key }
        let number = UUID().uuidString // Not the member's own, which it may use again.
        var out = message
        out["id"] = number
        let data = try JSONSerialization.data(withJSONObject: out)
        let answered: (Data) -> Void = { [self] data in
            var data = data
            if method == "tools/list", server.hasToolLimit, let tools = server.tools { data = MCPRelay.filterTools(data, allowed: Set(tools)) }
            // Its sign-in may have been renewed while it worked.
            let safe = Self.without(hidden + ((try? secretValues(server)) ?? []), (try? JSONSerialization.jsonObject(with: data)) ?? [:]) as? [String: Any] ?? [:]
            reply(safe["result"] != nil || safe["error"] != nil ? .init(status: 200, body: ["message": safe])
                  : .init(status: 502, body: ["error": "\(server.name) gave an answer that couldn't be read.", "code": "failed"]))
        }
        let seat: Upstream
        do { seat = try take(key, server, number, answered) } catch {
            throw ClusterError(code: "failed", message: Self.without(hidden, "\(server.name) couldn't start on the main device: \(error.localizedDescription)") as? String ?? "", status: 502)
        }
        onGone { [weak self] in
            guard let self, self.lock.withLock({ self.lines[key]?.waiting.removeValue(forKey: number) }) != nil else { return }
            let cancel: [String: Any] = ["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": number, "reason": "The other device gave up."]]
            if let data = try? JSONSerialization.data(withJSONObject: cancel) { seat.send(data, id: nil) }
        }
        seat.send(data, id: number)
    }

    // MARK: Checks

    private func refusal(_ server: MCPServer, tab: UUID, backend: BackendKind) -> String? {
        if !server.enabled { return "\(server.name) is switched off on the main device." }
        if server.disabledBackends.contains(backend.rawValue) { return "\(server.name) is switched off for \(backend.rawValue) on the main device." }
        // A tab that runs elsewhere is a project tab: Home, specialist agents, and private and child tabs stay on their device.
        if !server.isEnabled(for: .projectTabs) { return "\(server.name) is switched off for \(MCPRole.projectTabs.displayName) on the main device." }
        if MCPBackendConfig.tabDisabled(tab).contains(server.name) { return "\(server.name) is switched off for this tab." }
        return nil
    }

    private func refusal(_ server: MCPServer, tool: String?, _ arguments: Any?, _ policy: AgentPolicyDocument) -> String? {
        guard let tool, !tool.isEmpty else { return "The call names no tool." }
        if server.hasToolLimit, let tools = server.tools, !tools.contains(tool) { return "Cantrip doesn't allow the tool \(tool) on this server." }
        // The tab's own device already judged it; this is the main device's word, with its own hooks, on what its server does.
        let request = CantripHomeActionRequest(kind: .mcp, server: server.name, tool: tool,
                                               mcpArguments: CantripHomeActionRequest.formatMCPArguments(arguments))
        let verdict = AgentPolicyGate.decideWithHooks(request, guardrail: nil, approval: .automatic, label: "A tab on another device",
                                                      workdir: FileManager.default.homeDirectoryForCurrentUser.path, policy: Self.strictest(policy))
        if verdict.updatedInput != nil || verdict.updatedCommand != nil { return "A hook on the main device changes calls of \(server.name)/\(tool), which only works in a tab there. Nothing was called." }
        switch verdict.outcome {
        case .allow: return nil
        case .deny(let reason, _): return reason.isEmpty ? "Cantrip's policy doesn't allow \(server.name)/\(tool)." : reason
        case .ask, .prompt: return MCPShared.needsApproval(server.name, tool)
        }
    }

    /// The main device can't know which project the call is for, so what any project denies or asks
    /// about counts, and nothing a project allows or switches off does.
    static func strictest(_ policy: AgentPolicyDocument) -> AgentPolicyDocument {
        var out = policy
        out.rules = (policy.rules + policy.projects.flatMap(\.rules).filter { $0.effect != .allow }).map { rule in
            guard rule.effect != .allow else { return rule }
            var rule = rule
            (rule.repos, rule.unlessGitAuthor) = (nil, nil)
            return rule
        }
        out.projects = []
        return out
    }

    // MARK: Lines to the servers

    /// This member session's seat at the server, with `number`'s answer expected.
    private func take(_ key: String, _ server: MCPServer, _ number: String, _ answered: @escaping (Data) -> Void) throws -> Upstream {
        func expect() -> Upstream? {
            guard lines[key] != nil else { return nil }
            lines[key]?.used = Date()
            lines[key]?.waiting[number] = answered
            return lines[key]?.seat
        }
        if let known = lock.withLock(expect) { return known }
        let heard: (Data) -> Void = { [weak self] in self?.heard(key, $0) }
        let remote: MCPSharedProcesses.Maker? = server.isRemote ? { [secrets, signIns] deliver, ended in
            try HTTPUpstream(server: server, environment: .init(server: { _ in server }, secrets: secrets, signIns: signIns, onSignInProblem: { name, message in
                DispatchQueue.main.async { MainActor.assumeIsolated { MCPServerHub.shared.reportProblem(name, message) } }
            }), deliver: deliver, ended: ended)
        } : nil
        let made = try processes.attach(server, secrets: secrets, make: remote, deliver: heard, ended: { _ in })
        let seat = lock.withLock { () -> Upstream in
            if lines[key] == nil { lines[key] = Line(seat: made) }
            if sweep == nil {
                let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                timer.schedule(deadline: .now() + idleSeconds, repeating: idleSeconds)
                timer.setEventHandler { [weak self] in self?.letGo() }
                timer.resume()
                sweep = timer
            }
            return expect() ?? made
        }
        if seat !== made { made.stop() }
        return seat
    }

    private func heard(_ key: String, _ data: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], object["method"] == nil, let number = object["id"] as? String else { return }
        lock.withLock { () -> ((Data) -> Void)? in
            lines[key]?.used = Date()
            return lines[key]?.waiting.removeValue(forKey: number)
        }?(data)
    }

    /// Leaves servers no session of a member called for a while.
    func letGo(now: Date = Date()) {
        leave { [self] in now.timeIntervalSince(lines[$0]?.used ?? now) >= idleSeconds }
    }

    /// Leaves the lines that match and wait for no answer; `matching` runs under the lock.
    private func leave(_ matching: (String) -> Bool) {
        let gone = lock.withLock { () -> [Upstream] in
            let old = lines.filter { $0.value.waiting.isEmpty && matching($0.key) }
            old.keys.forEach { lines[$0] = nil }
            if lines.isEmpty { sweep?.cancel(); sweep = nil }
            return old.values.map(\.seat)
        }
        gone.forEach { $0.stop() }
    }

    // MARK: Secrets

    /// Every credential this server is given here.
    private func secretValues(_ server: MCPServer) throws -> [String] {
        var out: [String?] = []
        for key in server.secretEnv { out.append(try secrets.string(MCPSecrets.envAccount(server.name, key))) }
        for header in server.secretHeaders {
            let value = try secrets.string(MCPSecrets.headerAccount(server.name, header))
            out += [value, value?.split(separator: " ").last.map(String.init)] // "Bearer X" is X as well.
        }
        if server.oauth, let data = try secrets.read(MCPSecrets.oauthAccount(server.name)) {
            let all = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            out += ["accessToken", "refreshToken", "clientSecret"].map { all[$0] as? String }
        }
        return out.compactMap { $0 }.filter { $0.count >= 6 }.sorted { $0.count > $1.count }
    }

    /// `value` with every one of `hidden` blacked out, in names as well.
    static func without(_ hidden: [String], _ value: Any) -> Any {
        switch value {
        case let text as String: return hidden.reduce(text) { $0.replacingOccurrences(of: $1, with: "[hidden]") }
        case let list as [Any]: return list.map { without(hidden, $0) }
        case let object as [String: Any]:
            return Dictionary(object.map { (without(hidden, $0.key) as? String ?? $0.key, without(hidden, $0.value)) }) { a, _ in a }
        default: return value
        }
    }
}
#endif
