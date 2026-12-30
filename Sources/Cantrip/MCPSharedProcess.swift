import CryptoKit
import Foundation

/// Which local tool servers run once for every agent session, instead of once per session.
///
/// Only a device in a cluster shares them (docs/cluster.md, "Tool servers there"): on a single
/// device every backend starts its own servers, as before.
enum MCPShared {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var clustered = false

    /// This device is in a cluster; `ClusterSettings.refresh` keeps it current.
    static var isClustered: Bool { lock.withLock { clustered } }

    /// Whether that changed.
    @discardableResult
    static func setClustered(_ value: Bool) -> Bool {
        lock.withLock {
            defer { clustered = value }
            return clustered != value
        }
    }

    /// Servers that act on the device they run on (its Xcode, its browser) or keep one open
    /// document for whoever talks to them: each session keeps its own, and no other device calls them.
    static let perDevice: Set<String> = ["xcode", "agent_chrome", "agent-chrome", "agent-browser", "browser", "playwright", "puppeteer", "chrome-devtools", "rea"]
    /// The same servers under another name, by what they run.
    private static let perDeviceCommands = ["mcpbridge", "xcodebuildmcp", "playwright", "puppeteer", "chrome-devtools", "agent-chrome", "agent_chrome", "agent-browser"]
    /// Shared, but one tool call runs at a time: these drive a single browser session.
    static let oneCaller: Set<String> = ["uber"]

    static func staysPerDevice(_ server: MCPServer) -> Bool {
        if let own = server.perSession { return own }
        if perDevice.contains(server.name.lowercased()) { return true }
        let words = ([server.command].compactMap { $0 } + server.args).map { ($0 as NSString).lastPathComponent.lowercased() }
        return words.contains { word in perDeviceCommands.contains { word.hasPrefix($0) } }
    }

    /// Whether one process of this local server serves every session here.
    static func isShared(_ server: MCPServer, clustered: Bool = isClustered) -> Bool {
        clustered && canShare(server)
    }

    /// A server that is only on the cluster's main device, called from here (`HeadServerUpstream`).
    static func isServedByHead(_ name: String?) -> Bool {
        guard isClustered, let name else { return false }
        return MCPRegistry.load()?.servers.contains { $0.servedByHead && MCPBackendConfig.exportName($0.name) == MCPBackendConfig.exportName(name) } ?? false
    }

    static func needsApproval(_ server: String, _ tool: String) -> String {
        "\(server)/\(tool) asks for approval each time, and that can only be given in a tab on the main device. Nothing was called. Do this step in a tab there."
    }

    static func canShare(_ server: MCPServer) -> Bool {
        !server.isRemote && server.command != nil && server.connector == nil && !staysPerDevice(server)
            && !BitwardenAutoUnlock.isBitwardenServer(name: server.name, isRemote: false)
    }
}

/// The local servers running for all sessions, one process each. The first session that calls a
/// server starts it, and it stops when the last one leaves.
final class MCPSharedProcesses: @unchecked Sendable {
    static let shared = MCPSharedProcesses()
    typealias Maker = (_ deliver: @escaping (Data) -> Void, _ ended: @escaping (String) -> Void) throws -> Upstream

    private let lock = NSLock()
    private var running: [String: MCPSharedProcess] = [:]
    var startTimeout: TimeInterval = 120

    /// Processes serving sessions now, by server name.
    var names: [String] { lock.withLock { running.values.map(\.name).sorted() } }

    /// Changes with every credential the server is started with. A sign-in isn't one: it's read for each request.
    static func credentials(_ server: MCPServer, _ secrets: MCPSecrets.Store) throws -> String {
        var hash = SHA256()
        let accounts = server.secretEnv.sorted().map { MCPSecrets.envAccount(server.name, $0) } + server.secretHeaders.sorted().map { MCPSecrets.headerAccount(server.name, $0) }
        for account in accounts {
            guard let value = try secrets.string(account) else { throw MCPSecrets.Failure.status(errSecItemNotFound) }
            hash.update(data: Data("\(account)\u{0}\(value)\u{0}".utf8))
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    /// A session's own end of the shared process. Editing the server or its credentials gives the
    /// next session a new process; sessions already open keep theirs until they end.
    /// `make` starts something other than the server's command (a remote server's connection).
    func attach(_ server: MCPServer, secrets: MCPSecrets.Store, make: Maker? = nil, deliver: @escaping (Data) -> Void,
                ended: @escaping (String) -> Void) throws -> Upstream {
        let key = try server.name + "|" + HomeRelayPool.fingerprint(for: server) + "|" + Self.credentials(server, secrets)
        return lock.withLock {
            let process = running[key] ?? MCPSharedProcess(server: server, secrets: secrets, startTimeout: startTimeout, make: make)
            running[key] = process
            process.attached += 1
            let seat = MCPSharedProcess.Seat(process: process, deliver: deliver, ended: ended) { [weak self] in
                guard let self else { return }
                let last = lock.withLock { () -> Bool in
                    process.attached -= 1
                    guard process.attached == 0 else { return false }
                    if self.running[key] === process { self.running[key] = nil }
                    return true
                }
                if last { process.shutDown() }
            }
            process.join(seat)
            return seat
        }
    }
}

/// One local server and the sessions using it. Every session numbers its requests from its own
/// start, so each request goes to the server under a number of ours and its reply returns only to
/// the session that asked, under the number it used.
final class MCPSharedProcess: @unchecked Sendable {
    /// What a session holds; it leaves when the session stops.
    final class Seat: Upstream, @unchecked Sendable {
        fileprivate let process: MCPSharedProcess
        fileprivate let deliver: (Data) -> Void
        fileprivate let ended: (String) -> Void
        private let release: () -> Void
        private let lock = NSLock()
        private var left = false
        /// Queue-owned: the session's own input is closed, and it goes once its last reply is out.
        fileprivate var finishing = false

        fileprivate init(process: MCPSharedProcess, deliver: @escaping (Data) -> Void, ended: @escaping (String) -> Void, release: @escaping () -> Void) {
            self.process = process
            self.deliver = deliver
            self.ended = ended
            self.release = release
        }

        func send(_ message: Data, id: Any?) { process.queue.async { [self] in process.fromSession(message, self) } }

        func finishInput() {
            process.queue.async { [self] in
                finishing = true
                process.endIfDone(self)
            }
        }

        func stop() {
            guard lock.withLock({ defer { left = true }; return !left }) else { return }
            process.queue.async { [self] in process.leave(self) }
            release()
        }
    }

    private struct Request {
        weak var seat: Seat?
        var id: Any
        var progressToken: Any?
        var isCall: Bool
    }

    /// The version asked of the server, once: a session that asks for an older one gets that.
    static let protocolVersion = "2025-06-18"

    let name: String
    /// Sessions holding it; `MCPSharedProcesses` counts them under its lock.
    fileprivate var attached = 0
    fileprivate let queue: DispatchQueue
    private let make: MCPSharedProcesses.Maker
    private let startTimeout: TimeInterval
    private let oneCaller: Bool

    // Queue-owned state.
    private var seats: [ObjectIdentifier: Seat] = [:]
    private var child: Upstream?
    private var generation = 0
    private var number = 0
    private var startID: Int?
    private var hello: [String: Any]?
    /// Messages that wait for the server's first answer.
    private var waiting: [(seat: Seat, message: [String: Any])] = []
    private var requests: [Int: Request] = [:]
    /// The call that runs, and the ones behind it, for a server that takes one caller at a time.
    private var activeCall: Int?
    private var queuedCalls: [(seat: Seat, message: [String: Any])] = []
    private var stopped = false

    fileprivate init(server: MCPServer, secrets: MCPSecrets.Store, startTimeout: TimeInterval, make: MCPSharedProcesses.Maker?) {
        name = server.name
        self.startTimeout = startTimeout
        oneCaller = MCPShared.oneCaller.contains(server.name.lowercased())
        queue = DispatchQueue(label: "cantrip.mcp-shared.\(server.name)", qos: .userInitiated)
        var server = server
        // As in a backend's own config: a Python server starts at its first tool call.
        if server.secretEnv.isEmpty, let lazy = MCPBackendConfig.lazyStart(server) { (server.command, server.args) = (lazy.command, lazy.args) }
        let command = server
        self.make = make ?? { try ProcessUpstream(server: command, secrets: secrets, deliver: $0, ended: $1) }
    }

    fileprivate func join(_ seat: Seat) { queue.async { [self] in seats[ObjectIdentifier(seat)] = seat } }

    fileprivate func leave(_ seat: Seat) {
        seats[ObjectIdentifier(seat)] = nil
        waiting.removeAll { $0.seat === seat }
        queuedCalls.removeAll { $0.seat === seat }
        // What it still asked for is of no use to anyone: its reply is dropped if it comes.
        for (number, request) in requests where request.seat === seat || request.seat == nil { cancel(number, reason: "The session ended.") }
        nextCall()
    }

    fileprivate func shutDown() {
        queue.async { [self] in
            stopped = true
            generation += 1
            let old = child
            child = nil
            old?.stop()
        }
    }

    fileprivate func endIfDone(_ seat: Seat) {
        guard seat.finishing, !requests.values.contains(where: { $0.seat === seat }),
              !waiting.contains(where: { $0.seat === seat }), !queuedCalls.contains(where: { $0.seat === seat }) else { return }
        seat.ended("closed")
    }

    // MARK: From a session

    fileprivate func fromSession(_ data: Data, _ seat: Seat) {
        guard !stopped, seats[ObjectIdentifier(seat)] != nil else { return }
        let parsed = try? JSONSerialization.jsonObject(with: data)
        for case let message as [String: Any] in parsed as? [Any] ?? [parsed as Any] { take(message, seat) }
    }

    private func take(_ message: [String: Any], _ seat: Seat) {
        // The server is never told a session can answer it, so anything without a method is stray.
        guard let method = message["method"] as? String else { return }
        guard let id = message["id"] else {
            // The rest (initialized, roots, progress) concerns one session, not the server they share.
            guard method == "notifications/cancelled", let target = (message["params"] as? [String: Any])?["requestId"] else { return }
            drop(target, seat)
            return
        }
        switch method {
        case "ping", "logging/setLevel": return answer(seat, id, ["result": [String: Any]()])
        case "resources/subscribe", "resources/unsubscribe", "server/discover":
            return answer(seat, id, ["error": ["code": -32601, "message": "Method not found"]])
        default: break
        }
        guard hello != nil, child != nil else {
            waiting.append((seat, message))
            return start()
        }
        forward(message, seat)
    }

    private func drop(_ target: Any, _ seat: Seat) {
        func same(_ message: [String: Any]) -> Bool { message["id"].map { Self.key($0) == Self.key(target) } ?? false }
        waiting.removeAll { $0.seat === seat && same($0.message) }
        queuedCalls.removeAll { $0.seat === seat && same($0.message) }
        for (number, request) in requests where request.seat === seat && Self.key(request.id) == Self.key(target) { cancel(number, reason: "Cancelled.") }
        nextCall()
        endIfDone(seat)
    }

    private func forward(_ message: [String: Any], _ seat: Seat) {
        guard let id = message["id"], let method = message["method"] as? String else { return }
        if method == "initialize" {
            var result = hello ?? [:]
            let asked = (message["params"] as? [String: Any])?["protocolVersion"] as? String
            let given = result["protocolVersion"] as? String ?? Self.protocolVersion
            result["protocolVersion"] = asked.map { min($0, given) } ?? given // Dates, so text order is age.
            return answer(seat, id, ["result": result])
        }
        let isCall = method == "tools/call"
        if isCall, oneCaller, activeCall != nil {
            queuedCalls.append((seat, message))
            return
        }
        number += 1
        var out = message
        out["id"] = number
        var token: Any?
        if var params = out["params"] as? [String: Any], var meta = params["_meta"] as? [String: Any], let own = meta["progressToken"] {
            token = own
            meta["progressToken"] = number
            params["_meta"] = meta
            out["params"] = params
        }
        requests[number] = Request(seat: seat, id: id, progressToken: token, isCall: isCall)
        if isCall, oneCaller { activeCall = number }
        toServer(out)
    }

    private func cancel(_ number: Int, reason: String) {
        guard requests.removeValue(forKey: number) != nil else { return }
        toServer(["jsonrpc": "2.0", "method": "notifications/cancelled", "params": ["requestId": number, "reason": reason]])
        if activeCall == number { activeCall = nil }
    }

    private func nextCall() {
        guard activeCall == nil, !queuedCalls.isEmpty, child != nil else { return }
        let next = queuedCalls.removeFirst()
        forward(next.message, next.seat)
    }

    private func toServer(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        child?.send(data, id: message["method"] == nil ? nil : message["id"])
    }

    private func answer(_ seat: Seat, _ id: Any, _ body: [String: Any]) {
        let message = body.merging(["jsonrpc": "2.0", "id": id]) { $1 }
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        seat.deliver(data)
        endIfDone(seat)
    }

    // MARK: The process

    private func start() {
        guard child == nil, !stopped else { return }
        generation += 1
        let mine = generation
        hello = nil
        do {
            child = try make({ [weak self] line in self?.queue.async { self?.fromServer(line, mine) } },
                             { [weak self] reason in self?.queue.async { self?.died(mine, reason) } })
        } catch {
            return failWaiting(error.localizedDescription)
        }
        Log.write("mcp-shared: started \(name) for every session")
        number += 1
        startID = number
        toServer(["jsonrpc": "2.0", "id": number, "method": "initialize",
                  "params": ["protocolVersion": Self.protocolVersion, "capabilities": [String: Any](),
                             "clientInfo": ["name": "cantrip", "version": "1"]]])
        queue.asyncAfter(deadline: .now() + startTimeout) { [weak self] in // check:allow-timer: a server that never answers its start must not hold sessions forever
            guard let self, generation == mine, hello == nil, let old = child else { return }
            generation += 1
            child = nil
            old.stop()
            failWaiting("\(name) didn't start in time.")
        }
    }

    private func failWaiting(_ reason: String) {
        let failed = waiting + queuedCalls
        (waiting, queuedCalls) = ([], [])
        for (seat, message) in failed { if let id = message["id"] { answer(seat, id, Self.failure(reason)) } }
    }

    private static func failure(_ reason: String) -> [String: Any] { ["error": ["code": -32001, "message": reason]] }

    private func died(_ mine: Int, _ reason: String) {
        guard mine == generation, child != nil else { return }
        generation += 1
        let wasStarting = hello == nil
        (child, hello, activeCall) = (nil, nil, nil)
        Log.write("mcp-shared: \(name) \(reason) with \(requests.count) request(s) open")
        let open = requests.values
        requests = [:]
        for request in open {
            guard let seat = request.seat else { continue }
            answer(seat, request.id, Self.failure("\(name) stopped before it answered (\(reason)), so it isn't known whether this finished. The next call starts it again."))
        }
        if wasStarting { return failWaiting("\(name) couldn't start (\(reason)).") }
        // Calls that never reached it lose nothing: they go to the new one.
        waiting += queuedCalls
        queuedCalls = []
        if !waiting.isEmpty { start() }
    }

    private func fromServer(_ line: Data, _ mine: Int) {
        guard mine == generation else { return }
        let parsed = try? JSONSerialization.jsonObject(with: line)
        for case let message as [String: Any] in parsed as? [Any] ?? [parsed as Any] { handle(message) }
    }

    private func handle(_ message: [String: Any]) {
        if let method = message["method"] as? String {
            if let id = message["id"] {
                // A question from the server (roots, sampling, a form) can't be put to one session of many.
                let body: [String: Any] = method == "ping" ? ["result": [String: Any]()]
                    : ["error": ["code": -32601, "message": "This server is shared, so it can't ask a session."]]
                toServer(body.merging(["jsonrpc": "2.0", "id": id]) { $1 })
            } else if method == "notifications/progress", var params = message["params"] as? [String: Any],
                      let number = params["progressToken"] as? Int, let request = requests[number], let token = request.progressToken {
                params["progressToken"] = token
                var out = message
                out["params"] = params
                if let data = try? JSONSerialization.data(withJSONObject: out, options: [.withoutEscapingSlashes]) { request.seat?.deliver(data) }
            } else if method.hasSuffix("/list_changed"), let data = try? JSONSerialization.data(withJSONObject: message) {
                for seat in seats.values { seat.deliver(data) }
            }
            return // A log line names no session, so none gets another's.
        }
        guard let number = message["id"] as? Int else { return }
        if number == startID { return started(message) }
        guard let request = requests.removeValue(forKey: number) else { return }
        if activeCall == number { activeCall = nil }
        if let seat = request.seat { answer(seat, request.id, message) }
        nextCall()
    }

    private func started(_ message: [String: Any]) {
        startID = nil
        guard var result = message["result"] as? [String: Any] else {
            let old = child
            generation += 1
            child = nil
            old?.stop()
            return failWaiting(((message["error"] as? [String: Any])?["message"] as? String).map { "\(name) couldn't start: \($0)" } ?? "\(name) couldn't start.")
        }
        // What one shared server can't offer each session apart.
        if var capabilities = result["capabilities"] as? [String: Any] {
            capabilities["logging"] = nil
            capabilities["tasks"] = nil
            if var resources = capabilities["resources"] as? [String: Any] {
                resources["subscribe"] = nil
                capabilities["resources"] = resources
            }
            result["capabilities"] = capabilities
        }
        hello = result
        toServer(["jsonrpc": "2.0", "method": "notifications/initialized"])
        let ready = waiting
        waiting = []
        for (seat, message) in ready { forward(message, seat) }
    }

    /// 1 and "1" are different requests.
    private static func key(_ id: Any) -> String { id is String ? "s:\(id)" : "n:\(id)" }
}
