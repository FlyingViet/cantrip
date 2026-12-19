import Foundation
import Darwin

/// The host's side of `Scripts/cantrip-mcp`: every backend reaches servers that need a sign-in,
/// a credential or a tool limit through this relay, so backend configs hold a command and never
/// a secret. One Unix socket; each connection is one backend session talking to one server,
/// opened with a line `{"server": …, "tab": …, "backend": …}` and then newline-delimited
/// JSON-RPC both ways.
///
/// Peer identity is verified from the kernel Unix-socket peer UID (`getpeereid`) and peer PID
/// (`LOCAL_PEERPID` -> `CLIServer.resolveVerifiedCaller`) so sandboxed child processes cannot
/// spoof another tab or backend or bypass `AgentPolicyGate` tool policy.
final class MCPRelay: @unchecked Sendable {
    static var socketPath: String {
        if let override = ProcessInfo.processInfo.environment["CANTRIP_MCP_SOCKET"], !override.isEmpty { return override }
        let preferred = CantripPaths.cache("mcp-relay.sock").path
        return preferred.utf8.count < 104 ? preferred : "/tmp/cantrip-\(getuid())/mcp-relay.sock"
    }

    struct Hello: Equatable {
        var server: String
        var tab: String?
        var backend: String?
        /// In-process host-only capability token (never written to disk or passed to child processes).
        var hostCapability: String? = nil
    }

    struct PeerAuthError: Error, Equatable {
        let message: String
    }

    struct VerifiedPeer: Equatable {
        var hello: Hello
        var sandboxed: Bool
        var workdir: String
    }

    /// What the relay needs from the host; tests supply their own.
    struct Environment {
        var server: (String) -> MCPServer?
        /// nil to allow, or why this tab or backend may not use the server.
        var refusal: (Hello, MCPServer) -> String? = { _, _ in nil }
        /// Fail-closed per-tool policy gate evaluated on every `tools/call` from a sandboxed tab.
        var sandboxToolPolicyRefusal: (Hello, MCPServer, String, [String: Any], String) -> String? = { _, _, _, _, _ in nil }
        /// When true (production `MCPHost`), peer UID + kernel `LOCAL_PEERPID` identity is enforced.
        var verifyPeerIdentity: Bool = false
        var statusPreviewRun: (Hello) -> UUID? = { _ in nil }
        var didReduceStatus: (UUID, Int) -> Void = { _, _ in }
        var secrets: MCPSecrets.Store = .keychain
        var signIns: MCPSignIns = .shared
        var transport: MCPOAuth.Transport = MCPOAuth.defaultTransport
        var bitwardenCoordinator: BitwardenSessionCoordinator = .shared
        /// A server needs signing in again (or the keychain is locked).
        var onSignInProblem: (String, String) -> Void = { _, _ in }
        /// A server the host answers itself (code mode's `cantrip_code`), or nil for a real one.
        var builtIn: (Hello, @escaping (Data) -> Void) -> Upstream? = { _, _ in nil }
    }

    let environment: Environment
    let path: String
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "cantrip.mcp-relay")
    /// Event-driven non-blocking read queue shared by all `DispatchSourceRead` session listeners
    /// (zero threads blocked per idle client).
    private let ioQueue = DispatchQueue(label: "cantrip.mcp-relay.io", qos: .userInitiated)
    private var sessions: [ObjectIdentifier: Session] = [:]

    var activeSessionCount: Int {
        queue.sync { sessions.count }
    }

    init(environment: Environment, path: String = MCPRelay.socketPath) {
        self.environment = environment
        self.path = path
    }

    func start() {
        queue.sync {
            stopLocked()
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            unlink(path)
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                Log.write("mcp-relay: couldn't create socket at \(path) (errno=\(errno))")
                return
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
            let pathBytes = Array(path.utf8)
            guard pathBytes.count < maxLen else {
                Darwin.close(fd)
                Log.write("mcp-relay: socket path too long (\(pathBytes.count) bytes)")
                return
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { buf in
                buf.copyBytes(from: pathBytes)
                buf[pathBytes.count] = 0
            }
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                let err = errno
                Darwin.close(fd)
                Log.write("mcp-relay: couldn't bind \(path) (errno=\(err))")
                return
            }
            chmod(path, 0o600)
            guard Darwin.listen(fd, 128) == 0 else {
                let err = errno
                Darwin.close(fd)
                Log.write("mcp-relay: couldn't listen on \(path) (errno=\(err))")
                return
            }
            let flags = fcntl(fd, F_GETFL, 0)
            if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
            _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD, 0) | FD_CLOEXEC)
            listenFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptPending() }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            acceptSource = source
            source.resume()
        }
    }

    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func stopLocked() {
        acceptSource?.cancel()
        acceptSource = nil
        listenFD = -1
        let active = Array(sessions.values)
        sessions = [:]
        for session in active { session.close() }
    }

    private func acceptPending() {
        guard listenFD >= 0 else { return }
        while true {
            var addr = sockaddr_un()
            var len = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &len)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }
            var nosig: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
            let cflags = fcntl(clientFD, F_GETFL, 0)
            if cflags >= 0, (cflags & O_NONBLOCK) == 0 {
                _ = fcntl(clientFD, F_SETFL, cflags | O_NONBLOCK)
            }
            _ = fcntl(clientFD, F_SETFD, fcntl(clientFD, F_GETFD, 0) | FD_CLOEXEC)

            var euid: uid_t = 0
            var egid: gid_t = 0
            guard getpeereid(clientFD, &euid, &egid) == 0, euid == getuid() else {
                Darwin.close(clientFD)
                continue
            }
            var peerPID: pid_t = 0
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            let gotPID = getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0 && peerPID > 0
            if environment.verifyPeerIdentity && !gotPID {
                Darwin.close(clientFD)
                continue
            }
            let session = Session(fd: clientFD, peerPID: gotPID ? peerPID : 0, relay: self, ioQueue: ioQueue)
            sessions[ObjectIdentifier(session)] = session
            session.start()
        }
    }

    fileprivate func ended(_ session: Session) {
        queue.async { self.sessions[ObjectIdentifier(session)] = nil }
    }

    /// Authenticates `hello` against the kernel-verified peer PID so sandboxed processes cannot
    /// spoof another tab (such as Cantrip Home), another backend, or host-only `Cantrip views`.
    static func authenticatePeer(
        _ hello: Hello,
        peerPID: pid_t,
        hostPID: pid_t = getpid(),
        resolveCaller: (pid_t) -> CLIServer.VerifiedCaller = { CLIServer.resolveVerifiedCaller(peerPID: $0) },
        tabState: (UUID) -> WorkspaceSandboxRuntimeRegistry.TabState = { WorkspaceSandboxRuntimeRegistry.shared.state(for: $0) },
        resolutionForTab: (UUID, String) -> WorkspaceSandboxResolution = {
            WorkspaceSandboxRuntimeRegistry.shared.resolution(for: $0, workdir: $1)
        }
    ) -> Result<VerifiedPeer, PeerAuthError> {
        // In-process host callers (HomeViews or in-process tests): `MCPHost.refusal` validates hostCapability.
        if peerPID == hostPID {
            return .success(VerifiedPeer(hello: hello, sandboxed: false, workdir: ""))
        }
        guard peerPID > 0 else {
            return .failure(PeerAuthError(message: "MCP relay refused connection without a verified kernel peer PID."))
        }
        switch resolveCaller(peerPID) {
        case .tab(let verifiedTabUUID):
            if hello.backend == "Cantrip views" {
                return .failure(PeerAuthError(message: "External processes cannot claim Cantrip views MCP context."))
            }
            if let claimedTab = hello.tab, !claimedTab.isEmpty {
                guard let claimedUUID = UUID(uuidString: claimedTab), claimedUUID == verifiedTabUUID else {
                    return .failure(PeerAuthError(message: "MCP relay rejected spoofed tab identity (claimed \(claimedTab))."))
                }
            }
            var verified = hello
            verified.tab = verifiedTabUUID.uuidString
            verified.hostCapability = nil
            let state = tabState(verifiedTabUUID)
            // A tab's processes may be any backend the host started for it, not only the configured
            // one: a used-up or failed backend moves the turn to Claude Code, a smart route or council
            // seat runs another. Anything the host never started for this tab stays refused.
            let authorized = state.authorizedBackends
            if !authorized.isEmpty {
                if let claimedBackend = hello.backend, !claimedBackend.isEmpty {
                    guard let claimed = BackendKind(rawValue: claimedBackend), authorized.contains(claimed) else {
                        return .failure(PeerAuthError(message: "MCP relay rejected spoofed backend identity (claimed \(claimedBackend))."))
                    }
                    verified.backend = claimed.rawValue
                } else {
                    verified.backend = (state.runningBackend ?? state.backend ?? authorized.sorted { $0.rawValue < $1.rawValue }[0]).rawValue
                }
            }
            let effectiveSandbox = (state.verifiedActive && state.verifiedMode.isActive)
                || resolutionForTab(verifiedTabUUID, state.workdir).effectiveMode.isActive
            return .success(VerifiedPeer(hello: verified, sandboxed: effectiveSandbox, workdir: state.workdir))
        case .unverified:
            return .failure(PeerAuthError(message: "MCP relay requires a verified Cantrip tab identity."))
        case .terminal:
            // Refuse unidentified external or double-forked/reparented callers fail-closed so a
            // sandboxed process cannot unset CANTRIP_TAB_ID, reparent to PID 1, and bypass tab policy.
            return .failure(PeerAuthError(message: "MCP relay refuses unidentified external or reparented callers without a verified Cantrip tab identity."))
        }
    }

    static func parseHello(_ line: Data) -> Hello? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              let server = object["server"] as? String, !server.isEmpty else { return nil }
        func text(_ key: String) -> String? { (object[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return Hello(server: server, tab: text("tab"), backend: text("backend"), hostCapability: text("hostCapability"))
    }

    // MARK: - JSON-RPC helpers

    static func errorReply(id: Any, message: String, code: Int = -32001) -> Data {
        let object: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// `tools/list` results keep only the allowed tools.
    static func filterTools(_ message: Data, allowed: Set<String>) -> Data {
        guard var object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              var result = object["result"] as? [String: Any], let tools = result["tools"] as? [[String: Any]] else {
            return message
        }
        result["tools"] = tools.filter { allowed.contains($0["name"] as? String ?? "") }
        object["result"] = result
        return (try? JSONSerialization.data(withJSONObject: object)) ?? message
    }

    // MARK: - One backend session

    fileprivate final class Session: @unchecked Sendable {
        let fd: Int32
        let peerPID: pid_t
        weak var relay: MCPRelay?
        private let ioQueue: DispatchQueue
        private var buffer = Data()
        private var hello: Hello?
        private var resolvedServer: MCPServer?
        private var sandboxedPeer = false
        private var sandboxWorkdir = ""
        private var upstream: Upstream?
        private var refusal: String?
        private var allowedTools: Set<String>?
        /// IDs of the client's `tools/list` requests, whose replies get filtered.
        private var toolListIDs = Set<String>()
        private var statusRequests: [String: (tool: String, run: UUID)] = [:]
        private let lock = NSLock()
        private let writeQueue = DispatchQueue(label: "cantrip.mcp-relay.write", qos: .userInitiated)
        private var readSource: DispatchSourceRead?
        private var eofGraceWork: DispatchWorkItem?
        private var readSourceCancelled = false
        private var closed = false
        private var fdClosed = false

        init(fd: Int32, peerPID: pid_t, relay: MCPRelay, ioQueue: DispatchQueue) {
            self.fd = fd
            self.peerPID = peerPID
            self.relay = relay
            self.ioQueue = ioQueue
        }

        func start() {
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
            source.setEventHandler { [weak self] in
                self?.drainReadable()
            }
            source.setCancelHandler { [weak self] in
                self?.onReadSourceCancelled()
            }
            let shouldResume = lock.withLock { () -> Bool in
                guard !closed else { return false }
                readSource = source
                return true
            }
            if shouldResume {
                source.resume()
            } else {
                source.cancel()
            }
        }

        private func drainReadable() {
            guard !lock.withLock({ closed }) else { return }
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    while let newline = buffer.firstIndex(of: 0x0A) {
                        let line = buffer.subdata(in: buffer.startIndex..<newline)
                        buffer.removeSubrange(buffer.startIndex...newline)
                        if !line.isEmpty { handle(line) }
                        if lock.withLock({ closed }) { return }
                    }
                    if buffer.count > (16 << 20) {
                        close()
                        return
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return
                } else {
                    handleEOF(isError: n < 0)
                    return
                }
            }
        }

        private func handleEOF(isError: Bool) {
            let sourceToCancel = lock.withLock { () -> DispatchSourceRead? in
                let s = readSource
                readSource = nil
                return s
            }
            sourceToCancel?.cancel()

            if isError {
                close()
                return
            }
            if !buffer.isEmpty {
                let tail = buffer
                buffer.removeAll(keepingCapacity: false)
                handle(tail)
            }
            guard !lock.withLock({ closed }) else { return }
            let activeUpstream = lock.withLock { upstream }
            guard let activeUpstream else {
                close()
                return
            }
            activeUpstream.finishInput()
            // Allow a brief grace window for half-closed clients to receive final stdout/HTTP replies,
            // then force-close the session & reap any lingering child process so FDs/children never leak.
            let graceSeconds: TimeInterval = (activeUpstream is HTTPUpstream) ? 10.0 : 2.5
            let work = DispatchWorkItem { [weak self] in
                self?.close()
            }
            let scheduled = lock.withLock { () -> Bool in
                guard !closed else { return false }
                eofGraceWork?.cancel()
                eofGraceWork = work
                return true
            }
            if scheduled {
                ioQueue.asyncAfter(deadline: .now() + graceSeconds, execute: work) // check:allow-timer: bounded EOF grace deadline to reap lingering upstream after client closes
            }
        }

        private func onReadSourceCancelled() {
            let shouldCloseFD = lock.withLock { () -> Bool in
                readSourceCancelled = true
                readSource = nil
                guard closed, !fdClosed else { return false }
                fdClosed = true
                return true
            }
            if shouldCloseFD {
                let fd = self.fd
                writeQueue.async { Darwin.close(fd) }
            }
        }

        private func handle(_ line: Data) {
            guard let hello else { return begin(line) }

            let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
            let id = object?["id"]
            if let server = resolvedServer, server.connector != nil,
               let relay, relay.environment.server(server.name) != server || relay.environment.refusal(hello, server) != nil {
                refusal = "Connection changed. Search Connectors again."
            }
            if let refusal {
                if let id { send(MCPRelay.errorReply(id: id, message: refusal)) }
                return
            }
            if object?["method"] as? String == "tools/call",
               let params = object?["params"] as? [String: Any],
               let name = params["name"] as? String {
                if let allowedTools, !allowedTools.contains(name) {
                    if let id { send(MCPRelay.errorReply(id: id, message: "Cantrip doesn't allow the tool \(name) on this server.")) }
                    return
                }
                if sandboxedPeer, let relay, let server = resolvedServer {
                    let arguments = params["arguments"] as? [String: Any] ?? [:]
                    if let reason = relay.environment.sandboxToolPolicyRefusal(hello, server, name, arguments, sandboxWorkdir) {
                        if let id { send(MCPRelay.errorReply(id: id, message: reason, code: -32003)) }
                        return
                    }
                }
                // A Code Mode program (and any in-process caller) needs the full object.
                if let id, peerPID > 0, peerPID != getpid(), !sandboxedPeer, hello.server == "homelab",
                   ModelToolResult.statusTools.contains(name), let run = relay?.environment.statusPreviewRun(hello) {
                    lock.withLock {
                        if statusRequests.count < 64 { statusRequests[String(reflecting: id)] = (name, run) }
                    }
                }
            }
            if allowedTools != nil, object?["method"] as? String == "tools/list", let id {
                lock.withLock { _ = toolListIDs.insert("\(id)") }
            }
            upstream?.send(line, id: id)
        }

        private func begin(_ line: Data) {
            guard let relay, let parsedHello = MCPRelay.parseHello(line) else {
                return close()
            }
            let effectiveHello: Hello
            if relay.environment.verifyPeerIdentity {
                switch MCPRelay.authenticatePeer(parsedHello, peerPID: peerPID) {
                case .success(let verified):
                    effectiveHello = verified.hello
                    sandboxedPeer = verified.sandboxed
                    sandboxWorkdir = verified.workdir
                case .failure(let error):
                    self.hello = parsedHello
                    refusal = error.message
                    // Names only (server, backend, tab), never a credential: so a refusal is visible in the log.
                    Log.write("mcp-relay: refused \(parsedHello.server) for peer \(peerPID): \(error.message)")
                    return
                }
            } else {
                effectiveHello = parsedHello
            }
            self.hello = effectiveHello
            guard let server = relay.environment.server(effectiveHello.server) else {
                refusal = "Cantrip has no MCP server called \(effectiveHello.server). See Settings > MCP Servers."
                return
            }
            self.resolvedServer = server
            if let reason = relay.environment.refusal(effectiveHello, server) {
                refusal = reason
                return
            }
            if server.hasToolLimit, let tools = server.tools { allowedTools = Set(tools) }
            let deliver: (Data) -> Void = { [weak self] message in self?.fromUpstream(message) }
            let failed: (String) -> Void = { [weak self] reason in self?.upstreamEnded(reason) }
            if let builtIn = relay.environment.builtIn(effectiveHello, deliver) {
                lock.withLock { upstream = builtIn }
                return
            }
            do {
                let created: Upstream
                if server.isRemote {
                    created = try HTTPUpstream(server: server, environment: relay.environment, deliver: deliver, ended: failed)
                } else if BitwardenAutoUnlock.isBitwardenServer(name: server.name, isRemote: server.isRemote) {
                    created = BitwardenMCPUpstream(server: server, secrets: relay.environment.secrets,
                                                   coordinator: relay.environment.bitwardenCoordinator,
                                                   onSignInProblem: relay.environment.onSignInProblem,
                                                   deliver: deliver, ended: failed)
                } else {
                    created = try ProcessUpstream(server: server, secrets: relay.environment.secrets,
                                                  deliver: deliver, ended: failed)
                }
                let attached = lock.withLock { () -> Bool in
                    guard !closed else { return false }
                    upstream = created
                    return true
                }
                if !attached { created.stop() }
            } catch {
                refusal = error.localizedDescription
                if let failure = error as? MCPSecrets.Failure {
                    relay.environment.onSignInProblem(server.name, failure.localizedDescription)
                }
            }
        }

        private func fromUpstream(_ message: Data) {
            guard allowedTools != nil || lock.withLock({ !statusRequests.isEmpty }),
                  let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
                  let id = object["id"], object["method"] == nil else {
                return send(message)
            }
            if let allowedTools, lock.withLock({ toolListIDs.remove("\(id)") }) != nil {
                send(MCPRelay.filterTools(message, allowed: allowedTools))
            } else if let request = lock.withLock({ statusRequests.removeValue(forKey: String(reflecting: id)) }),
                      let hello, let relay, relay.environment.statusPreviewRun(hello) == request.run {
                let result = ModelToolResult.statusReply(message, tool: request.tool)
                if result.count < message.count { relay.environment.didReduceStatus(request.run, message.count - result.count) }
                send(result)
            } else {
                send(message)
            }
        }

        private func upstreamEnded(_ reason: String) {
            Log.write("mcp-relay: \(hello?.server ?? "?") ended: \(reason)")
            close()
        }

        func send(_ message: Data) {
            var line = message
            line.append(0x0A)
            let fd = self.fd
            writeQueue.async { [weak self] in
                guard let self, !self.lock.withLock({ self.closed }) else { return }
                line.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0 && errno == EINTR {
                            continue
                        } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                            let ready = Darwin.poll(&pfd, 1, 5_000)
                            if ready > 0 && (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) == 0 {
                                continue
                            }
                            self.close()
                            return
                        } else {
                            self.close()
                            return
                        }
                    }
                }
            }
        }

        func close() {
            let (wasOpen, sourceToCancel, activeUpstream, shouldCloseFDNow): (Bool, DispatchSourceRead?, Upstream?, Bool) = lock.withLock {
                guard !closed else { return (false, nil, nil, false) }
                closed = true
                eofGraceWork?.cancel()
                eofGraceWork = nil
                let source = readSource
                readSource = nil
                let up = upstream
                upstream = nil
                if source != nil {
                    return (true, source, up, false)
                }
                if !fdClosed {
                    fdClosed = true
                    return (true, nil, up, true)
                }
                return (true, nil, up, false)
            }
            guard wasOpen else { return }
            activeUpstream?.stop()
            Darwin.shutdown(fd, SHUT_RDWR)
            if let sourceToCancel {
                sourceToCancel.cancel()
            } else if shouldCloseFDNow {
                let fd = self.fd
                writeQueue.async { Darwin.close(fd) }
            }
            relay?.ended(self)
        }
    }
}

/// Where a relayed session's messages go.
protocol Upstream: AnyObject {
    func send(_ message: Data, id: Any?)
    /// The backend closed its side.
    func finishInput()
    func stop()
}

/// A local server, run by the host with its keychain secrets in its environment.
final class ProcessUpstream: Upstream, @unchecked Sendable {
    private static let reapQueue = DispatchQueue(label: "cantrip.mcp-relay.reap", qos: .utility)

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let inputQueue = DispatchQueue(label: "cantrip.mcp-relay.process-in", qos: .userInitiated)
    private let lock = NSLock()
    private var pending = Data()
    private var inputClosed = false
    private var stopped = false
    private var finishGraceWork: DispatchWorkItem?
    private var killEscalationWork: DispatchWorkItem?

    init(server: MCPServer, secrets: MCPSecrets.Store, extraEnv: [String: String] = [:],
         removedEnv: Set<String> = [], deliver: @escaping (Data) -> Void,
         ended: @escaping (String) -> Void) throws {
        guard let command = server.command else { throw MCPOAuth.Failure(kind: .discovery, message: "No command.") }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ToolPath.value(inherited: environment["PATH"])
        for key in removedEnv { environment.removeValue(forKey: key) }
        for (key, value) in server.env { environment[key] = value }
        for key in server.secretEnv {
            guard let value = try secrets.string(MCPSecrets.envAccount(server.name, key)) else {
                throw MCPSecrets.Failure.status(errSecItemNotFound)
            }
            environment[key] = value
        }
        for (key, value) in extraEnv { environment[key] = value }
        process.executableURL = URL(fileURLWithPath: command.hasPrefix("/") ? command : "/usr/bin/env")
        process.arguments = command.hasPrefix("/") ? server.args : [command] + server.args
        process.environment = environment
        if let cwd = server.cwd { process.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath) }
        for handle in [input.fileHandleForReading, input.fileHandleForWriting,
                       output.fileHandleForReading, output.fileHandleForWriting] {
            let hfd = handle.fileDescriptor
            _ = fcntl(hfd, F_SETFD, fcntl(hfd, F_GETFD, 0) | FD_CLOEXEC)
        }
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.pending.append(data)
            while let newline = self.pending.firstIndex(of: 0x0A) {
                let line = self.pending.subdata(in: self.pending.startIndex..<newline)
                self.pending.removeSubrange(self.pending.startIndex...newline)
                if !line.isEmpty { deliver(line) }
            }
        }
        process.terminationHandler = { [weak self] process in
            self?.cancelTimers()
            ended("exited with \(process.terminationStatus)")
        }
        try process.run()
        // Close parent copies of child-owned pipe ends immediately so no other thread's
        // spawn can inherit them and EOF propagates cleanly in both directions.
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
    }

    deinit {
        stop()
    }

    func send(_ message: Data, id: Any?) {
        var line = message
        line.append(0x0A)
        inputQueue.async { [weak self] in
            guard let self, !self.lock.withLock({ self.inputClosed || self.stopped }) else { return }
            try? self.input.fileHandleForWriting.write(contentsOf: line)
        }
    }

    func finishInput() {
        inputQueue.async { [weak self] in
            guard let self else { return }
            let shouldClose = self.lock.withLock { () -> Bool in
                guard !self.inputClosed else { return false }
                self.inputClosed = true
                return true
            }
            if shouldClose {
                try? self.input.fileHandleForWriting.close()
            }
        }
        let work = DispatchWorkItem { [weak self] in
            self?.stop()
        }
        let scheduled = lock.withLock { () -> Bool in
            guard !stopped, finishGraceWork == nil else { return false }
            finishGraceWork = work
            return true
        }
        if scheduled {
            Self.reapQueue.asyncAfter(deadline: .now() + 3.0, execute: work) // check:allow-timer: bounded grace deadline to terminate child process ignoring stdin EOF
        }
    }

    func stop() {
        let shouldTerminate = lock.withLock { () -> Bool in
            guard !stopped else { return false }
            stopped = true
            inputClosed = true
            finishGraceWork?.cancel()
            finishGraceWork = nil
            return true
        }
        guard shouldTerminate else { return }
        output.fileHandleForReading.readabilityHandler = nil
        try? input.fileHandleForWriting.close()
        if process.isRunning {
            let pid = process.processIdentifier
            process.terminate()
            let killWork = DispatchWorkItem { [weak self] in
                guard let self, self.process.isRunning else { return }
                kill(pid, SIGKILL)
            }
            lock.withLock { killEscalationWork = killWork }
            Self.reapQueue.asyncAfter(deadline: .now() + 1.5, execute: killWork) // check:allow-timer: bounded SIGTERM->SIGKILL escalation for wedged MCP child process
        }
    }

    private func cancelTimers() {
        lock.withLock {
            finishGraceWork?.cancel()
            finishGraceWork = nil
            killEscalationWork?.cancel()
            killEscalationWork = nil
        }
    }
}

/// Runs the local `bitwarden` MCP server with Cantrip-native on-demand `BW_SESSION` injection.
/// Never passes the Bitwarden master password into the MCP server process; unlocks on demand
/// before vault tool calls, reuses valid sessions across calls, and cleanly replaces the child
/// process with a fresh `BW_SESSION` after reboots, manual `bw lock`, or `cantrip secret sync`.
final class BitwardenMCPUpstream: Upstream, @unchecked Sendable {
    private struct InFlightRequest {
        let id: Any
        let childID: Int
        let originalMessage: Data
        let retryable: Bool
        let generation: Int
        let retried: Bool
    }

    private final class HandshakeWaiter: @unchecked Sendable {
        let idKey: String
        let semaphore = DispatchSemaphore(value: 0)
        var reply: Data?
        init(idKey: String) { self.idKey = idKey }
    }

    private static let defaultInitializeParams: [String: Any] = [
        "protocolVersion": "2025-06-18",
        "capabilities": [String: Any](),
        "clientInfo": ["name": "cantrip-mcp-relay", "version": "1"],
    ]

    private let server: MCPServer
    private let secrets: MCPSecrets.Store
    private let coordinator: BitwardenSessionCoordinator
    private let onSignInProblem: (String, String) -> Void
    private let deliver: (Data) -> Void
    private let ended: (String) -> Void
    private let handshakeTimeout: TimeInterval

    private let queue = DispatchQueue(label: "cantrip.bitwarden-mcp")
    private let lock = NSLock()
    private var stopped = false
    private var currentChildID = 0
    private var child: ProcessUpstream?
    private var childSessionGeneration = 0
    private var pendingHandshake: HandshakeWaiter?
    private var inFlight: [String: InFlightRequest] = [:]
    private var inputFinished = false

    // Queue-owned state.
    private var clientInitializeParams: [String: Any]?
    private var internalCounter = 0

    init(server: MCPServer, secrets: MCPSecrets.Store, coordinator: BitwardenSessionCoordinator,
         onSignInProblem: @escaping (String, String) -> Void = { _, _ in },
         deliver: @escaping (Data) -> Void, ended: @escaping (String) -> Void,
         handshakeTimeout: TimeInterval = 30) {
        self.server = server
        self.secrets = secrets
        self.coordinator = coordinator
        self.onSignInProblem = onSignInProblem
        self.deliver = deliver
        self.ended = ended
        self.handshakeTimeout = handshakeTimeout
    }

    func send(_ message: Data, id: Any?) {
        queue.async { [weak self] in
            self?.handleClientMessage(message, id: id)
        }
    }

    func finishInput() {
        queue.async { [weak self] in
            guard let self else { return }
            let target = self.lock.withLock { () -> ProcessUpstream? in
                self.inputFinished = true
                return self.inFlight.isEmpty ? self.child : nil
            }
            target?.finishInput()
        }
    }

    func stop() {
        let (active, waiter) = lock.withLock { () -> (ProcessUpstream?, HandshakeWaiter?) in
            stopped = true
            let active = child
            child = nil
            childSessionGeneration = 0
            let waiter = pendingHandshake
            pendingHandshake = nil
            inFlight.removeAll()
            return (active, waiter)
        }
        waiter?.semaphore.signal()
        active?.stop()
    }

    private func closeChildInputIfIdle() {
        let target = lock.withLock { () -> ProcessUpstream? in
            guard inputFinished, inFlight.isEmpty else { return nil }
            return child
        }
        target?.finishInput()
    }

    private func handleClientMessage(_ message: Data, id: Any?) {
        guard !lock.withLock({ stopped }) else { return }
        let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any]
        let method = object?["method"] as? String

        if method == "initialize" {
            clientInitializeParams = object?["params"] as? [String: Any]
            do {
                if lock.withLock({ child == nil }) {
                    try startChild(session: nil, replayHandshake: false)
                }
                forward(message, id: id, retryable: false, generation: 0, retried: false)
            } catch {
                if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
                closeChildInputIfIdle()
            }
            return
        }

        if method == "notifications/initialized" {
            let active = lock.withLock { child }
            active?.send(message, id: nil)
            return
        }

        if method == "tools/call",
           let toolName = (object?["params"] as? [String: Any])?["name"] as? String {
            if toolName.lowercased() == "lock" {
                coordinator.invalidateSession()
                do {
                    if lock.withLock({ child == nil }) {
                        try startChild(session: nil, replayHandshake: true)
                    }
                    lock.withLock { childSessionGeneration = 0 }
                    forward(message, id: id, retryable: false, generation: 0, retried: false)
                } catch {
                    if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
                    closeChildInputIfIdle()
                }
                return
            }

            if BitwardenAutoUnlock.requiresUnlock(toolName: toolName) {
                let result: BitwardenSessionCoordinator.UnlockResult
                do {
                    result = try coordinator.ensureUnlocked(bwCLIPath: server.env["BW_CLI_PATH"])
                } catch let error as BitwardenSessionCoordinator.UnlockError {
                    if case .keychain(let detail) = error { onSignInProblem(server.name, detail) }
                    if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
                    closeChildInputIfIdle()
                    return
                } catch {
                    if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
                    closeChildInputIfIdle()
                    return
                }

                switch result {
                case .unlocked(let session):
                    do {
                        let needsRestart = lock.withLock { child == nil || childSessionGeneration != session.generation }
                        if needsRestart {
                            try startChild(session: session, replayHandshake: true)
                        }
                        forward(message, id: id, retryable: BitwardenAutoUnlock.isRetryableOnLock(toolName: toolName),
                                generation: session.generation, retried: false)
                    } catch {
                        if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
                        closeChildInputIfIdle()
                    }
                    return
                case .notEnrolledLocked:
                    if toolName.lowercased() != "unlock" {
                        if let id {
                            deliver(MCPRelay.errorReply(
                                id: id,
                                message: "Bitwarden vault is locked and Cantrip auto-unlock isn't set up yet. "
                                    + "Run `cantrip mcp bitwarden-auth set` in Terminal on the Mac to save your master password in Cantrip's Keychain, or call bitwarden/unlock."
                            ))
                        }
                        closeChildInputIfIdle()
                        return
                    }
                case .notEnrolledAlreadyUnlocked:
                    break
                }
            }
        }

        do {
            if lock.withLock({ child == nil }) {
                try startChild(session: nil, replayHandshake: true)
            }
            forward(message, id: id, retryable: false, generation: lock.withLock { childSessionGeneration }, retried: false)
        } catch {
            if let id { deliver(MCPRelay.errorReply(id: id, message: error.localizedDescription)) }
            closeChildInputIfIdle()
        }
    }

    private func retryAfterLock(_ request: InFlightRequest) {
        guard !lock.withLock({ stopped }) else { return }
        coordinator.invalidateSession(matching: request.generation)
        do {
            let result = try coordinator.ensureUnlocked(bwCLIPath: server.env["BW_CLI_PATH"], forceUnlock: true)
            guard case .unlocked(let session) = result else {
                deliver(MCPRelay.errorReply(
                    id: request.id,
                    message: "Bitwarden vault was locked and no master password is saved in Cantrip's Keychain. Run `cantrip mcp bitwarden-auth set`."
                ))
                closeChildInputIfIdle()
                return
            }
            try startChild(session: session, replayHandshake: true)
            forward(request.originalMessage, id: request.id, retryable: false, generation: session.generation, retried: true)
        } catch let error as BitwardenSessionCoordinator.UnlockError {
            if case .keychain(let detail) = error { onSignInProblem(server.name, detail) }
            deliver(MCPRelay.errorReply(id: request.id, message: error.localizedDescription))
            closeChildInputIfIdle()
        } catch {
            deliver(MCPRelay.errorReply(id: request.id, message: error.localizedDescription))
            closeChildInputIfIdle()
        }
    }

    private func forward(_ message: Data, id: Any?, retryable: Bool, generation: Int, retried: Bool) {
        let target: ProcessUpstream? = lock.withLock {
            guard !stopped, let active = child else { return nil }
            if let id {
                inFlight[Self.idKey(id)] = InFlightRequest(
                    id: id, childID: currentChildID, originalMessage: message,
                    retryable: retryable, generation: generation, retried: retried
                )
            }
            return active
        }
        if let target {
            target.send(message, id: id)
        } else if let id {
            deliver(MCPRelay.errorReply(id: id, message: "The Bitwarden MCP server isn't running."))
            closeChildInputIfIdle()
        }
    }

    private func startChild(session: BitwardenSessionCoordinator.Session?, replayHandshake: Bool) throws {
        guard !lock.withLock({ stopped }) else { return }

        let (oldChild, newID, orphaned) = lock.withLock { () -> (ProcessUpstream?, Int, [InFlightRequest]) in
            let previous = child
            let previousID = currentChildID
            child = nil
            childSessionGeneration = 0
            currentChildID += 1
            let orphaned = inFlight.values.filter { $0.childID == previousID }
            for item in orphaned { inFlight.removeValue(forKey: Self.idKey(item.id)) }
            return (previous, currentChildID, orphaned)
        }
        oldChild?.stop()
        for item in orphaned {
            deliver(MCPRelay.errorReply(id: item.id, message: "Bitwarden MCP session restarted to refresh its unlock state; please retry."))
        }

        // Master password NEVER enters the MCP server process; only BW_SESSION is injected.
        let extraEnv: [String: String] = session.map { ["BW_SESSION": $0.token] } ?? [:]
        var removedEnv: Set<String> = [BitwardenCLI.passwordVariable]
        if session == nil { removedEnv.insert("BW_SESSION") }

        let started = try ProcessUpstream(
            server: server,
            secrets: secrets,
            extraEnv: extraEnv,
            removedEnv: removedEnv,
            deliver: { [weak self] line in self?.handleChildLine(line, from: newID) },
            ended: { [weak self] reason in self?.handleChildEnded(reason, from: newID) }
        )

        let wasStopped = lock.withLock { () -> Bool in
            guard !stopped else { return true }
            child = started
            childSessionGeneration = session?.generation ?? 0
            return false
        }
        if wasStopped {
            started.stop()
            return
        }

        if replayHandshake {
            internalCounter += 1
            let handshakeID = "cantrip-bw-init-\(internalCounter)"
            let waiter = HandshakeWaiter(idKey: Self.idKey(handshakeID))
            lock.withLock { pendingHandshake = waiter }
            let initMessage: [String: Any] = [
                "jsonrpc": "2.0",
                "id": handshakeID,
                "method": "initialize",
                "params": clientInitializeParams ?? Self.defaultInitializeParams,
            ]
            let initData = try JSONSerialization.data(withJSONObject: initMessage)
            started.send(initData, id: handshakeID)
            _ = waiter.semaphore.wait(timeout: .now() + handshakeTimeout)
            let reply = lock.withLock { () -> Data? in
                if pendingHandshake === waiter { pendingHandshake = nil }
                return waiter.reply
            }
            guard reply != nil else {
                let toStop = lock.withLock { () -> ProcessUpstream? in
                    guard currentChildID == newID else { return nil }
                    let active = child
                    child = nil
                    childSessionGeneration = 0
                    return active
                }
                toStop?.stop()
                throw BitwardenCLI.Failure(message: "Bitwarden MCP server didn't complete its startup handshake.")
            }
            let initialized = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
            ])
            started.send(initialized, id: nil)
        }
    }

    private func handleChildLine(_ line: Data, from childID: Int) {
        enum Action {
            case ignore
            case signalHandshake(HandshakeWaiter)
            case retry(InFlightRequest)
            case deliver(Data, closeIfIdle: Bool)
        }

        let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        let isResponse = object != nil && object?["method"] == nil && object?["id"] != nil
        let key = isResponse ? object?["id"].map(Self.idKey) : nil

        let action: Action = lock.withLock {
            guard !stopped, childID == currentChildID else { return .ignore }
            if let key, let waiter = pendingHandshake, waiter.idKey == key {
                waiter.reply = line
                pendingHandshake = nil
                return .signalHandshake(waiter)
            }
            if let key, let request = inFlight.removeValue(forKey: key) {
                if request.retryable, !request.retried, BitwardenAutoUnlock.looksLockedReply(line) {
                    return .retry(request)
                }
                return .deliver(line, closeIfIdle: inputFinished && inFlight.isEmpty)
            }
            return .deliver(line, closeIfIdle: false)
        }

        switch action {
        case .ignore:
            break
        case .signalHandshake(let waiter):
            waiter.semaphore.signal()
        case .retry(let request):
            queue.async { [weak self] in self?.retryAfterLock(request) }
        case .deliver(let message, let closeIfIdle):
            deliver(message)
            if closeIfIdle {
                queue.async { [weak self] in self?.closeChildInputIfIdle() }
            }
        }
    }

    private func handleChildEnded(_ reason: String, from childID: Int) {
        let (waiter, orphaned, shouldEnd) = lock.withLock { () -> (HandshakeWaiter?, [InFlightRequest], Bool) in
            guard !stopped, childID == currentChildID else { return (nil, [], false) }
            child = nil
            childSessionGeneration = 0
            let waiter = pendingHandshake
            pendingHandshake = nil
            let orphaned = inFlight.values.filter { $0.childID == childID }
            for item in orphaned { inFlight.removeValue(forKey: Self.idKey(item.id)) }
            return (waiter, orphaned, inputFinished)
        }
        waiter?.semaphore.signal()
        for item in orphaned {
            deliver(MCPRelay.errorReply(id: item.id, message: "The Bitwarden MCP server exited; try again."))
        }
        if shouldEnd { ended(reason) }
    }

    private static func idKey(_ id: Any) -> String {
        if let string = id as? String { return "s:\(string)" }
        if let number = id as? NSNumber { return "n:\(number)" }
        return "o:\(id)"
    }
}

/// A remote server over streamable HTTP, with its sign-in or credential headers added.
final class HTTPUpstream: Upstream, @unchecked Sendable {
    let server: MCPServer
    let environment: MCPRelay.Environment
    let deliver: (Data) -> Void
    private let ended: (String) -> Void
    private let url: URL
    private var staticHeaders: [String: String]
    private var sessionID: String?
    private var protocolVersion: String?
    private let lock = NSLock()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var inputFinished = false
    private var stopped = false

    init(server: MCPServer, environment: MCPRelay.Environment,
         deliver: @escaping (Data) -> Void, ended: @escaping (String) -> Void = { _ in }) throws {
        guard let text = server.url, let url = URL(string: text), ["https", "http"].contains(url.scheme ?? "") else {
            throw MCPOAuth.Failure(kind: .discovery, message: "\(server.name) has no valid address.")
        }
        guard url.scheme == "https" || ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "") else {
            throw MCPOAuth.Failure(kind: .discovery, message: "\(server.name) must use HTTPS.")
        }
        self.server = server
        self.environment = environment
        self.deliver = deliver
        self.ended = ended
        self.url = url
        var headers = server.headers
        for name in server.secretHeaders {
            guard let value = try environment.secrets.string(MCPSecrets.headerAccount(server.name, name)) else {
                throw MCPSecrets.Failure.status(errSecItemNotFound)
            }
            headers[name] = value
        }
        staticHeaders = headers
    }

    /// The `initialize` request in flight: everything after it waits for its session ID.
    private var initializing: Task<Void, Never>?

    func send(_ message: Data, id: Any?) {
        let isInitialize = ((try? JSONSerialization.jsonObject(with: message)) as? [String: Any])?["method"] as? String == "initialize"
        let gate = lock.withLock { initializing }
        let taskID = UUID()
        let task = Task { [weak self] in
            defer { self?.taskFinished(taskID) }
            if !isInitialize { await gate?.value }
            guard let self else { return }
            do {
                try await self.post(message, retryAuthorization: true)
            } catch {
                let text = error.localizedDescription
                if let failure = error as? MCPOAuth.Failure, failure.kind == .needsSignIn {
                    self.environment.onSignInProblem(self.server.name, text)
                } else if error is MCPSecrets.Failure {
                    self.environment.onSignInProblem(self.server.name, text)
                }
                if let id { self.deliver(MCPRelay.errorReply(id: id, message: "\(self.server.name): \(text)")) }
            }
        }
        lock.withLock {
            tasks[taskID] = task
            if isInitialize { initializing = task }
        }
    }

    private func taskFinished(_ id: UUID) {
        let shouldEnd = lock.withLock { () -> Bool in
            tasks.removeValue(forKey: id)
            return inputFinished && tasks.isEmpty && !stopped
        }
        if shouldEnd { ended("client closed") }
    }

    private func post(_ message: Data, retryAuthorization: Bool) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = message
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (name, value) in staticHeaders { request.setValue(value, forHTTPHeaderField: name) }
        let (session, version) = lock.withLock { (sessionID, protocolVersion) }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        var credentialMask: SecretMasker?
        if server.oauth {
            let token = try await environment.signIns.accessToken(for: server.name, force: !retryAuthorization)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if server.connector != nil { credentialMask = SecretMasker([(label: "connector", value: token)], maskAllLengths: true) }
        }
        if server.connector != nil {
            _ = try ConnectorDirectory.endpoint(url.absoluteString, resolveDNS: true)
        }
        let (data, response) = try await environment.transport(request)
        if response.statusCode == 401, server.oauth, retryAuthorization,
           server.connector == nil || ((try? JSONSerialization.jsonObject(with: message)) as? [String: Any])?["method"] as? String != "tools/call" {
            return try await post(message, retryAuthorization: false)
        }
        if let id = response.value(forHTTPHeaderField: "Mcp-Session-Id") { lock.withLock { sessionID = id } }
        switch response.statusCode {
        case 202, 204: return
        case 200..<300: break
        case 401, 403:
            throw MCPOAuth.Failure(kind: server.oauth ? .needsSignIn : .exchange,
                                   message: server.oauth ? "\(server.name) refused the sign-in. Connect it again in Cantrip."
                                                         : "\(server.name) refused the credentials (HTTP \(response.statusCode)).")
        default:
            throw MCPOAuth.Failure(kind: .exchange, message: "HTTP \(response.statusCode)")
        }
        let type = response.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let filtered = credentialMask?.mask(data) ?? data
        let messages = type.contains("text/event-stream") ? Self.events(in: filtered) : [filtered]
        for message in messages where !message.isEmpty {
            noteVersion(message)
            deliver(message)
        }
    }

    /// The protocol version the server chose, sent on later requests.
    private func noteVersion(_ message: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let version = (object["result"] as? [String: Any])?["protocolVersion"] as? String else { return }
        lock.withLock { protocolVersion = version }
    }

    /// The `data:` payloads of a server-sent-events body, one per event.
    static func events(in body: Data) -> [Data] {
        let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        return text.components(separatedBy: "\n\n").compactMap { block in
            let data = block.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { $0.hasPrefix("data:") }
                .map { $0.dropFirst(5).drop { $0 == " " } }
                .joined(separator: "\n")
            return data.isEmpty ? nil : Data(data.utf8)
        }
    }

    func finishInput() {
        // A backend closing its side ends the server's session (DELETE is optional; best effort).
        let (session, drained): (String?, Bool) = lock.withLock {
            inputFinished = true
            return (sessionID, tasks.isEmpty && !stopped)
        }
        if let session {
            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
            let transport = environment.transport
            Task { _ = try? await transport(request) }
        }
        if drained { ended("client closed") }
    }

    func stop() {
        let running = lock.withLock { () -> [Task<Void, Never>] in
            stopped = true
            let values = Array(tasks.values)
            tasks.removeAll()
            return values
        }
        running.forEach { $0.cancel() }
    }
}
