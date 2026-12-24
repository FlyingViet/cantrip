import Darwin
import Foundation

private final class CLIConnection: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32
    let peerPID: pid_t
    private let writeQueue = DispatchQueue(label: "cantrip.cli.write")

    init(fd: Int32, peerPID: pid_t) {
        self.fd = fd
        self.peerPID = peerPID
    }

    func send(_ object: [String: Any], close: Bool) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else {
            if close { self.close() }
            return
        }
        data.append(0x0A)
        writeQueue.async {
            let descriptor = self.lock.withLock { self.fd }
            guard descriptor >= 0 else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(descriptor, base.advanced(by: written), raw.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        var pfd = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                        let ready = Darwin.poll(&pfd, 1, 5_000)
                        if ready > 0 && (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) == 0 {
                            continue
                        }
                        break
                    } else {
                        break
                    }
                }
            }
            if close { self.close() }
        }
    }

    func close() {
        let old = lock.withLock { () -> Int32 in
            let current = fd
            fd = -1
            return current
        }
        if old >= 0 { Darwin.close(old) }
    }

    deinit {
        close()
    }
}

private final class CLIRunLatch {
    private let lock = NSLock()
    private var terminal = false
    private var attemptGeneration = 0
    private var artifacts: Set<String> = []
    private var output = ""

    func beginAttempt() -> Int {
        lock.lock()
        defer { lock.unlock() }
        attemptGeneration += 1
        return attemptGeneration
    }

    func acceptsEvent(generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !terminal && attemptGeneration == generation
    }

    /// Atomically claims one attempt's failure so duplicate `.failure` events from the same
    /// backend can never spawn concurrent failover runs.
    func claimAttemptFailure(generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !terminal, attemptGeneration == generation else { return false }
        attemptGeneration += 1
        return true
    }

    func claimTerminal(generation: Int? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let generation, attemptGeneration != generation { return false }
        guard !terminal else { return false }
        terminal = true
        return true
    }

    func claimArtifact(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return artifacts.insert(key).inserted
    }

    func appendOutput(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        guard output.count < 20_000 else { return }
        output += String(text.prefix(20_000 - output.count))
    }

    func outputSummary() -> String {
        lock.lock()
        defer { lock.unlock() }
        return output
    }
}

/// Unix-socket server backing the `cantrip` CLI. Protocol: one JSON
/// request line in ({"text", "backend"?, "cwd"?}), streamed JSON lines
/// out ({"delta"} … {"done"} | {"error"}).
final class CLIServer {
    enum VerifiedCaller: Equatable {
        case terminal
        case tab(UUID)
        case unverified
    }

    static let shared = CLIServer()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    /// Persistent CLI backends so consecutive invocations keep context.
    private var backends: [BackendKind: Backend] = [:]
    private let journalSessionID: UUID
    private lazy var runJournal: RunJournal? = {
        do {
            return try RunJournal(sessionID: journalSessionID)
        } catch {
            Log.write("cli: run journal unavailable: \(error.localizedDescription)")
            return nil
        }
    }()
    private var journalFailureReported = false
    private init() {
        let key = "cliRunJournalSessionID"
        if let raw = UserDefaults.standard.string(forKey: key),
           let id = UUID(uuidString: raw) {
            journalSessionID = id
        } else {
            let id = UUID()
            journalSessionID = id
            UserDefaults.standard.set(id.uuidString, forKey: key)
        }
    }

    static var socketPath: String {
        let preferred = CantripPaths.cache("cantrip.sock").path
        // Unix socket paths are limited to 104 bytes; very long home folders use a short private one.
        return preferred.utf8.count < 104 ? preferred : "/tmp/cantrip-\(getuid())/cantrip.sock"
    }

    /// `cantrip status|pair|config` requests, answered on the main actor (set by HostServices).
    var controlHandler: (@MainActor ([String: Any]) -> [String: Any])?
    /// A command about a tab another device runs, answered by that device; nil for any other.
    var controlRelay: (@MainActor ([String: Any]) -> (@MainActor () async -> [String: Any])?)?
    /// Reads what a request needs from the database off the main thread, then calls back on it.
    var controlPreparer: (@MainActor ([String: Any], @escaping @MainActor () -> Void) -> Void)?
    private let listenerQueue = DispatchQueue(label: "cantrip.cli.listener")
    private let clientReadQueue = DispatchQueue(label: "cantrip.cli.read", qos: .userInitiated)
    private let clientDispatchPool = IsolatedWorkPool(label: "cantrip.cli.dispatch", laneCount: 4, qos: .userInitiated)
    private var pendingClientSources: [ObjectIdentifier: DispatchSourceRead] = [:]
    private var healthTimer: DispatchSourceTimer?

    func start() {
        _ = runJournal
        listenerQueue.sync { startListener() }
        // The socket is the headless host's only local control; recreate it if something deletes it.
        let timer = DispatchSource.makeTimerSource(queue: listenerQueue)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self, !FileManager.default.fileExists(atPath: Self.socketPath) else { return }
            Log.write("cli: socket file was removed; listening again")
            self.startListener()
        }
        timer.resume()
        healthTimer = timer
    }

    private func startListener() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenFD >= 0 {
            Darwin.close(listenFD)
            listenFD = -1
        }
        try? FileManager.default.createDirectory(atPath: (Self.socketPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(atPath: Self.socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            Log.write("cli: socket failed (errno \(errno))")
            return
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(Self.socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < capacity else {
            Darwin.close(fd)
            Log.write("cli: socket path too long: \(Self.socketPath)")
            return
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buffer in
            buffer.copyBytes(from: pathBytes)
            buffer[pathBytes.count] = 0
        }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let err = errno
            Darwin.close(fd)
            Log.write("cli: bind failed (errno \(err))")
            return
        }
        // Only this user may connect: the socket hands out the pairing token and local control.
        chmod(Self.socketPath, 0o600)
        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            Log.write("cli: listen failed (errno \(err))")
            return
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)
        listenFD = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: listenerQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending()
        }
        source.resume()
        acceptSource = source
        Log.write("cli: listening at \(Self.socketPath)")
    }

    private func acceptPending() {
        while listenFD >= 0 {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { break }
                break
            }
            _ = fcntl(clientFD, F_SETFL, fcntl(clientFD, F_GETFL) | O_NONBLOCK)
            _ = fcntl(clientFD, F_SETFD, fcntl(clientFD, F_GETFD) | FD_CLOEXEC)
            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            var peerPID: pid_t = 0
            var pidLen = socklen_t(MemoryLayout<pid_t>.size)
            guard getpeereid(clientFD, &peerUID, &peerGID) == 0, peerUID == getuid(),
                  getsockopt(clientFD, SOL_LOCAL, LOCAL_PEERPID, &peerPID, &pidLen) == 0 else {
                Darwin.close(clientFD)
                continue
            }
            let connection = CLIConnection(fd: clientFD, peerPID: peerPID)
            let readFD = dup(clientFD)
            guard readFD >= 0 else {
                connection.close()
                continue
            }
            _ = fcntl(readFD, F_SETFD, fcntl(readFD, F_GETFD) | FD_CLOEXEC)
            serveNonBlocking(readFD: readFD, connection: connection)
        }
    }

    private func serveNonBlocking(readFD: Int32, connection: CLIConnection) {
        let source = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: clientReadQueue)
        let key = ObjectIdentifier(source)
        var buffer = Data()
        var finished = false
        let timeoutWork = DispatchWorkItem { [weak self] in
            guard !finished else { return }
            finished = true
            self?.pendingClientSources[key]?.cancel()
            connection.close()
        }
        source.setCancelHandler { [weak self] in
            self?.pendingClientSources.removeValue(forKey: key)
            Darwin.close(readFD)
        }
        source.setEventHandler { [weak self] in
            guard !finished else { return }
            var chunk = [UInt8](repeating: 0, count: 16_384)
            while buffer.count < (1 << 20) {
                let n = Darwin.read(readFD, &chunk, chunk.count)
                if n > 0 {
                    buffer.append(contentsOf: chunk[0..<n])
                    if let nl = buffer.firstIndex(of: 0x0A) {
                        let line = buffer.subdata(in: buffer.startIndex..<nl)
                        finished = true
                        timeoutWork.cancel()
                        self?.pendingClientSources[key]?.cancel()
                        self?.clientDispatchPool.async { [weak self] in
                            self?.handleRequest(line, on: connection)
                        }
                        return
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    return
                } else {
                    finished = true
                    timeoutWork.cancel()
                    self?.pendingClientSources[key]?.cancel()
                    connection.close()
                    return
                }
            }
            finished = true
            timeoutWork.cancel()
            self?.pendingClientSources[key]?.cancel()
            connection.close()
        }
        clientReadQueue.async { [weak self] in
            guard let self else {
                Darwin.close(readFD)
                connection.close()
                return
            }
            self.pendingClientSources[key] = source
            self.clientReadQueue.asyncAfter(deadline: .now() + 10, execute: timeoutWork) // check:allow-timer: bounded 10s read timeout replacing SO_RCVTIMEO on non-blocking CLI socket
            source.resume()
        }
    }

    /// Resolves the caller's true identity from the kernel peer PID by walking the process tree
    /// up toward the Cantrip host and reading the outermost (closest-to-host) `CANTRIP_TAB_ID`.
    /// Immune to child-shell `CANTRIP_TAB_ID` spoofing or `env -u CANTRIP_TAB_ID`. A command the host
    /// runs for itself belongs to no tab, so an ID found below one is forged (`HostCommands`).
    static func resolveVerifiedCaller(
        peerPID: pid_t,
        hostPID: pid_t = getpid(),
        parentPID: (pid_t) -> pid_t? = CLIServer.parentProcessID,
        tabIDForPID: (pid_t) -> String? = { MachineJobs.environmentValue(TabInsight.tabIDVariable, pid: $0) },
        isHostCommand: (pid_t) -> Bool = HostCommands.contains
    ) -> VerifiedCaller {
        guard peerPID > 0 else { return .unverified }
        if peerPID == hostPID { return .terminal }
        var current = peerPID
        var descendsFromHost = false
        var outermostTabID: UUID?
        for _ in 0..<32 {
            if current == hostPID {
                descendsFromHost = true
                break
            }
            if isHostCommand(current) { return .unverified }
            if let raw = tabIDForPID(current), let uuid = UUID(uuidString: raw) {
                outermostTabID = uuid
            }
            guard let ppid = parentPID(current), ppid > 1, ppid != current else { break }
            current = ppid
        }
        if descendsFromHost, let outermostTabID { return .tab(outermostTabID) }
        return descendsFromHost ? .unverified : .terminal
    }

    /// The backend the host stamped on the caller's process tree: the outermost (closest-to-host)
    /// `CANTRIP_BACKEND`, so a descendant can't rename itself. Nil when the caller doesn't descend
    /// from the host or no process in its tree carries one.
    static func resolveVerifiedBackend(
        peerPID: pid_t,
        hostPID: pid_t = getpid(),
        parentPID: (pid_t) -> pid_t? = CLIServer.parentProcessID,
        backendForPID: (pid_t) -> String? = { MachineJobs.environmentValue(TabInsight.backendVariable, pid: $0) }
    ) -> String? {
        guard peerPID > 0, peerPID != hostPID else { return nil }
        var current = peerPID
        var outermost: String?
        for _ in 0..<32 {
            if current == hostPID { return outermost }
            if let value = backendForPID(current), !value.isEmpty { outermost = value }
            guard let ppid = parentPID(current), ppid > 1, ppid != current else { return nil }
            current = ppid
        }
        return nil
    }

    static func parentProcessID(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    private func handleRequest(_ data: Data, on connection: CLIConnection) {
        if var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["command"] is String {
            // Never trust client-supplied verification fields; derive identity from kernel peer PID.
            obj.removeValue(forKey: "_verifiedCaller")
            let verified = Self.resolveVerifiedCaller(peerPID: connection.peerPID)
            switch verified {
            case .terminal:
                obj["_verifiedCaller"] = "terminal"
                if connection.peerPID != getpid() { obj.removeValue(forKey: "from") }
            case .tab(let uuid):
                obj["_verifiedCaller"] = uuid.uuidString
                obj["from"] = uuid.uuidString
            case .unverified:
                obj["_verifiedCaller"] = "unverified"
                obj["from"] = "unverified"
            }
            let verifiedObj = obj
            // The forecast takes a network round trip, so it's answered when it arrives.
            if verifiedObj["command"] as? String == "weather" {
                let place = verifiedObj["place"] as? String
                Task { @MainActor [weak self] in
                    let card = await WeatherCardResolver.cliForecast(place: place)
                    self?.send(["text": card.textSummary, "card": card.snapshot], on: connection, close: true)
                }
                return
            }
            if verifiedObj["command"] as? String == "goal" {
                Task { @MainActor [weak self] in
                    let reply = await GoalEngine.shared.handleCLI(verifiedObj)
                    self?.send(reply, on: connection, close: true)
                }
                return
            }
            if verifiedObj["command"] as? String == "schedule" {
                // Its list reads `ps` and launchd: off the main thread first, then the answer.
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        HomeUpcoming.shared.prepared(forCLI: verifiedObj) {
                            guard let self else { return }
                            self.send(self.controlHandler?(verifiedObj) ?? ["error": "Cantrip is still starting. Try again in a moment."],
                                      on: connection, close: true)
                        }
                    }
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // About a tab another device runs: that device answers.
                    if let away = self.controlRelay?(verifiedObj) {
                        Task { @MainActor in self.send(await away(), on: connection, close: true) }
                        return
                    }
                    let answer: @MainActor () -> Void = {
                        self.send(self.controlHandler?(verifiedObj) ?? ["error": "Cantrip is still starting. Try again in a moment."],
                                  on: connection, close: true)
                    }
                    if let prepare = self.controlPreparer { prepare(verifiedObj, answer) } else { answer() }
                }
            }
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = obj["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            send(["error": "bad request"], on: connection, close: true)
            return
        }
        let cwd = obj["cwd"] as? String ?? NSHomeDirectory()
        let explicitBackend = (obj["backend"] as? String).flatMap(Self.backendKind)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                let settings = AppSettings.shared
                var kind = explicitBackend ?? settings.backend
                var initialEntry: FallbackEntry? = nil
                // Never fail over from a primary Local Model setting to cloud subscriptions.
                let fallbackEntries = (explicitBackend == nil && kind != .localModel) ? settings.limitFallbackEntries : []
                if !fallbackEntries.isEmpty {
                    let primaryModel = settings.effectiveModel(kind, chosen: "")
                    if BackendLimitTracker.shared.routingBlock(kind, model: primaryModel) != nil,
                       let next = BackendFallback.next(after: kind, model: primaryModel, chain: fallbackEntries, homeRun: false,
                                                       model: { settings.effectiveModel($0, chosen: settings.resolvedModel($0, chosen: $1)) }),
                       let nextKind = next.kind {
                        kind = nextKind
                        initialEntry = next
                    }
                }
                Log.write("cli: query via \(kind.rawValue) (\(text.count) chars)")
                let runID = UUID()
                let userMessageID = UUID()
                let assistantMessageID = UUID()
                let startedAt = Date()
                let latch = CLIRunLatch()
                self.recordRunStart(
                    runID: runID,
                    userMessageID: userMessageID,
                    assistantMessageID: assistantMessageID,
                    prompt: text,
                    backend: kind,
                    workdir: cwd
                )

                self.flushJournal { [weak self] result in
                    guard let self else { return }
                    guard case .success = result else {
                        self.send(["error": "Run history could not be saved; the request was not started."],
                                  on: connection, close: true)
                        return
                    }
                    DispatchQueue.main.async { [self] in
                        MainActor.assumeIsolated {
                            self.startBackend(kind: kind, entry: initialEntry, text: text, cwd: cwd, runID: runID,
                                              assistantMessageID: assistantMessageID, startedAt: startedAt,
                                              latch: latch, connection: connection,
                                              fallbackChain: fallbackEntries, attempted: [], errors: [])
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func makeFallbackBackend(for kind: BackendKind, entry: FallbackEntry) -> Backend {
        let fresh: Backend
        switch kind {
        case .claudeCode: fresh = ClaudeCodeBackend(persistKey: "cli-fallback-claude-\(UUID().uuidString)")
        case .copilot: fresh = CopilotBackend()
        case .copilotRemote: fresh = CopilotACPBackend()
        case .codex: fresh = CodexBackend(persistKey: "cli-fallback-codex-\(UUID().uuidString)")
        case .antigravity: fresh = AntigravityBackend(persistKey: "cli-fallback-agy-\(UUID().uuidString)")
        case .acp: fresh = ACPBackend(persistKey: "cli-fallback-acp-\(UUID().uuidString)")
        case .localModel: fresh = OpenAICompatibleBackend()
        }
        let selection = AppSettings.shared.fallbackRun(for: entry).selection
        switch kind {
        case .copilot:
            if let b = fresh as? CopilotBackend {
                b.modelOverride = selection?.model
                b.effortOverride = selection?.effort
            }
        case .claudeCode:
            if let b = fresh as? ClaudeCodeBackend {
                b.modelOverride = selection.map { $0.model.isEmpty ? "default" : $0.model }
                b.effortOverride = selection?.effort
            }
        case .antigravity:
            if let b = fresh as? AntigravityBackend {
                b.modelOverride = selection.flatMap { $0.model.isEmpty ? nil : $0.model }
                b.effortOverride = selection.flatMap { $0.effort.isEmpty ? nil : $0.effort }
            }
        case .codex:
            if let b = fresh as? CodexBackend {
                b.modelOverride = selection.flatMap { $0.model.isEmpty ? nil : $0.model }
                b.effortOverride = selection.flatMap { $0.effort.isEmpty ? nil : $0.effort }
            }
        case .acp:
            if let b = fresh as? ACPBackend {
                b.modelOverride = selection.flatMap { $0.model.isEmpty ? nil : $0.model }
            }
        case .copilotRemote, .localModel:
            break
        }
        return fresh
    }

    @MainActor
    private func startBackend(kind: BackendKind, entry: FallbackEntry?, text: String, cwd: String, runID: UUID,
                              assistantMessageID: UUID, startedAt: Date, latch: CLIRunLatch,
                              connection: CLIConnection, fallbackChain: [FallbackEntry],
                              attempted: Set<FallbackEntry>, errors: [(label: String, reason: String)]) {
        // Ephemeral backend for custom fallback model/effort so concurrent CLI queries never mutate
        // shared backend singletons.
        let backend = entry.map { makeFallbackBackend(for: kind, entry: $0) } ?? self.backend(for: kind)
        let gen = latch.beginAttempt()
        let settings = AppSettings.shared
        let model = entry.map { settings.effectiveModel(kind, chosen: settings.resolvedModel(kind, chosen: $0.model)) }
            ?? settings.effectiveModel(kind, chosen: "")
        var nextAttempted = attempted
        nextAttempted.insert(FallbackEntry(backend: kind.rawValue, model: model))
        if let entry { nextAttempted.insert(FallbackEntry(backend: kind.rawValue, model: entry.model)) }
        let attemptLabel = entry.map { settings.fallbackRun(for: $0).label } ?? kind.rawValue
        var reportedLimit: UsageLimitReport?
        var emittedOutput = false
        var turnEnd = PendingTurnEnd()
        let request = BackendRequest(prompt: text, userMessage: text, previousTurns: [])
        backend.send(request, workdir: cwd) { [weak self] event in
            guard let self, latch.acceptsEvent(generation: gen) else { return }
            switch event {
            case .textDelta(let delta):
                emittedOutput = true
                latch.appendOutput(delta)
                var output = RunJournal.Event(
                    sessionID: self.journalSessionID,
                    runID: runID,
                    kind: .output
                )
                output.messageID = assistantMessageID
                output.role = "assistant"
                output.channel = "text"
                output.text = delta
                self.appendRunEvent(output)
                self.send(["delta": delta], on: connection, close: false)
            case .thinkingDelta:
                break // reasoning isn't part of the CLI's output contract
            case .usageLimit(let report):
                reportedLimit = report
            case .turnEnd(let end):
                turnEnd.note(end)
            case .status(let status):
                self.send(["status": status], on: connection, close: false)
            case .activity(let activity):
                self.recordActivity(activity, messageID: assistantMessageID, runID: runID, latch: latch)
                if activity.state == .running {
                    self.send(["status": activity.title], on: connection, close: false)
                }
            case .usage(let usage):
                if let backend = BackendKind(rawValue: usage.backend) {
                    UsageTracker.shared.recordCost(
                        backend: backend,
                        costUSD: usage.costUSD,
                        inputTokens: usage.inputTokens,
                        outputTokens: usage.outputTokens
                    )
                }
                var usageEvent = RunJournal.Event(sessionID: self.journalSessionID, runID: runID, kind: .usage)
                usageEvent.usage = RunJournal.Usage(
                    backend: usage.backend, inputTokens: usage.inputTokens,
                    outputTokens: usage.outputTokens, costUSD: usage.costUSD
                )
                self.appendRunEvent(usageEvent, durable: true)
            case .context, .backgroundWake, .heartbeat, .commandFinished, .inputRead, .turnContinues:
                break
            case .processExit(let exit):
                var exitEvent = RunJournal.Event(sessionID: self.journalSessionID, runID: runID, kind: .backendExit)
                exitEvent.backend = exit.backend
                exitEvent.exitStatus = exit.status
                exitEvent.stderr = SecretRedaction.redact(exit.stderr)
                exitEvent.reason = exit.reason
                exitEvent.status = exit.recovery ?? "failed"
                self.appendRunEvent(exitEvent, durable: true)
            case .approval(let approval):
                var approvalEvent = RunJournal.Event(sessionID: self.journalSessionID, runID: runID, kind: .approval)
                approvalEvent.tool = approval.tool
                approvalEvent.decision = approval.decision
                approvalEvent.decidedBy = approval.decidedBy
                self.appendRunEvent(approvalEvent, durable: true)
                self.send(["status": "\(approval.decision.capitalized): \(approval.tool)"],
                          on: connection, close: false)
            case .inputRequired(let request):
                request.cancel()
                self.send(["status": "Interactive input requires a Cantrip tab. The request was declined."],
                          on: connection, close: false)
            case .done:
                guard latch.claimTerminal(generation: gen) else { return }
                BackendLimitTracker.shared.clearOutage(kind, model: model)
                self.recordTerminal(runID: runID, status: "succeeded", startedAt: startedAt,
                                    summary: latch.outputSummary()) { result in
                    if case .success = result {
                        self.send(["done": true], on: connection, close: true)
                    } else {
                        self.send(["error": "The task finished, but run history could not be saved. Recovery may be incomplete."],
                                  on: connection, close: true)
                    }
                }
            case .failure(let message):
                guard latch.claimAttemptFailure(generation: gen) else { return }
                backend.cancel()
                let limit = reportedLimit
                let end = turnEnd.fail(message)
                let hadOutput = emittedOutput
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let classification = BackendFailoverClassifier.classify(
                            end, usageLimitReport: limit, isOnline: NetworkMonitor.shared.isOnline, failClosed: true
                        )
                        switch classification {
                        case .usageLimit(let report):
                            BackendLimitTracker.shared.markLimited(kind, model: model, message: message, report: report)
                        case .modelUnavailable(let reason):
                            BackendLimitTracker.shared.markOutage(kind, model: model, modelSpecific: true, reason: reason)
                        case .providerOutage(let reason):
                            BackendLimitTracker.shared.markOutage(kind, model: model, modelSpecific: false, reason: reason,
                                                                  cooldown: BackendFailoverClassifier.outageCooldown(for: end))
                        case .nonFailover:
                            break
                        }
                        let nextErrors = errors + [(label: attemptLabel, reason: BackendFailoverClassifier.shortReason(message))]
                        if !hadOutput, classification != .nonFailover, !fallbackChain.isEmpty,
                           let nextEntry = BackendFallback.next(
                            after: kind, model: model, chain: fallbackChain, homeRun: false, excluding: nextAttempted,
                            model: { settings.effectiveModel($0, chosen: settings.resolvedModel($0, chosen: $1)) }
                           ),
                           let nextKind = nextEntry.kind {
                            let nextLabel = settings.fallbackRun(for: nextEntry).label
                            self.send(["status": "\(attemptLabel) failed; falling back to \(nextLabel)…"], on: connection, close: false)
                            self.startBackend(kind: nextKind, entry: nextEntry, text: text, cwd: cwd, runID: runID,
                                              assistantMessageID: assistantMessageID, startedAt: startedAt,
                                              latch: latch, connection: connection, fallbackChain: fallbackChain,
                                              attempted: nextAttempted, errors: nextErrors)
                            return
                        }
                        guard latch.claimTerminal() else { return }
                        let finalMessage = nextErrors.count > 1
                            ? "All configured backends failed: "
                                + nextErrors.enumerated().map { "\($0.offset + 1). \($0.element.label): \($0.element.reason)" }.joined(separator: "; ")
                            : message
                        var interruption = RunJournal.Event(sessionID: self.journalSessionID, runID: runID, kind: .interruption)
                        interruption.reason = finalMessage
                        interruption.turnEnd = end
                        self.appendRunEvent(interruption, durable: true)
                        self.recordTerminal(runID: runID, status: "failed", startedAt: startedAt,
                                            summary: finalMessage) { result in
                            let error: String
                            if case .success = result { error = finalMessage }
                            else { error = finalMessage + "\nRun history could not be saved; recovery may be incomplete." }
                            self.send(["error": error], on: connection, close: true)
                        }
                    }
                }
            }
        }
    }

    private func appendRunEvent(_ event: RunJournal.Event, durable: Bool = false) {
        guard let runJournal else { return } // Startup and request failure are surfaced separately.
        runJournal.enqueue(event, durable: durable) { result in
            if case .failure(let error) = result, !self.journalFailureReported {
                self.journalFailureReported = true
                Log.write("cli: run journal write failed code=\((error as NSError).code)")
            }
        }
    }

    private func flushJournal(completion: @escaping (Result<Void, Error>) -> Void) {
        guard let runJournal else {
            completion(.failure(CocoaError(.fileNoSuchFile)))
            return
        }
        runJournal.flush(completion: completion)
    }

    private func recordRunStart(
        runID: UUID,
        userMessageID: UUID,
        assistantMessageID: UUID,
        prompt: String,
        backend: BackendKind,
        workdir: String
    ) {
        var start = RunJournal.Event(
            sessionID: journalSessionID,
            runID: runID,
            kind: .turnStarted
        )
        start.prompt = prompt
        start.mode = .single
        start.backend = backend.rawValue
        start.backends = [AppSettings.shared.backendLabel(backend)]
        start.workdir = workdir
        start.includesAmbientContext = false
        appendRunEvent(start, durable: true)

        var user = RunJournal.Event(
            sessionID: journalSessionID,
            runID: runID,
            kind: .messageStarted
        )
        user.messageID = userMessageID
        user.role = "user"
        user.text = prompt
        appendRunEvent(user)

        var assistant = RunJournal.Event(
            sessionID: journalSessionID,
            runID: runID,
            kind: .messageStarted
        )
        assistant.messageID = assistantMessageID
        assistant.role = "assistant"
        appendRunEvent(assistant)
    }

    private func recordActivity(
        _ activity: ToolActivity,
        messageID: UUID,
        runID: UUID,
        latch: CLIRunLatch
    ) {
        var event = RunJournal.Event(
            sessionID: journalSessionID,
            runID: runID,
            kind: .toolActivity
        )
        event.messageID = messageID
        event.activity = runActivity(activity)
        appendRunEvent(event, durable: activity.state != .running)

        for change in activity.fileChanges {
            let key = "\(activity.id)|\(change.id)"
            guard latch.claimArtifact(key) else { continue }
            var artifact = RunJournal.Event(
                sessionID: journalSessionID,
                runID: runID,
                kind: .artifact
            )
            artifact.messageID = messageID
            artifact.artifact = RunJournal.Artifact(
                path: change.path,
                kind: "diff",
                content: change.diff
            )
            appendRunEvent(artifact)
        }
    }

    private func runActivity(_ activity: ToolActivity) -> RunJournal.Activity {
        RunJournal.Activity(
            id: activity.id,
            title: activity.title,
            toolName: activity.toolName,
            state: activityState(activity.state),
            input: activity.input,
            output: activity.output,
            fileChanges: activity.fileChanges.map {
                RunJournal.FileChange(id: $0.id, path: $0.path, diff: $0.diff)
            },
            terminalCommand: activity.terminalCommand,
            children: activity.children.map(runActivity)
        )
    }

    private func recordTerminal(
        runID: UUID,
        status: String,
        startedAt: Date,
        summary: String = "",
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        var result = RunJournal.Event(
            sessionID: journalSessionID,
            runID: runID,
            kind: .result
        )
        result.status = status
        result.durationMS = max(0, Int(Date().timeIntervalSince(startedAt) * 1_000))
        result.summaryDigest = RunJournal.digest(summary)
        appendRunEvent(result, durable: true)
        flushJournal(completion: completion)
    }

    private func backend(for kind: BackendKind) -> Backend {
        if let existing = backends[kind] { return existing }
        let fresh: Backend
        switch kind {
        case .claudeCode: fresh = ClaudeCodeBackend(persistKey: "cli-claudeSession")
        case .copilot: fresh = CopilotBackend()
        case .copilotRemote: fresh = CopilotACPBackend()
        case .codex: fresh = CodexBackend(persistKey: "cli-codexSession")
        case .antigravity: fresh = AntigravityBackend(persistKey: "cli-agySession")
        case .acp: fresh = ACPBackend(persistKey: "cli-acpSession")
        case .localModel: fresh = OpenAICompatibleBackend()
        }
        backends[kind] = fresh
        return fresh
    }

    private static func backendKind(_ raw: String) -> BackendKind? {
        switch raw.lowercased() {
        case "claude", "claudecode", "claude-code": return .claudeCode
        case "copilot", "gh": return .copilot
        case "acp", "copilot-remote", "copilotremote": return .copilotRemote
        case "codex", "openai": return .codex
        case "agy", "antigravity", "google-antigravity": return .antigravity
        case "local", "hermes": return .localModel
        default: return BackendKind(rawValue: raw)
        }
    }

    private func activityState(_ state: ToolActivityState) -> String {
        switch state {
        case .running: return "running"
        case .succeeded: return "succeeded"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    private func send(_ object: [String: Any], on connection: CLIConnection, close: Bool) {
        connection.send(object, close: close)
    }
}
