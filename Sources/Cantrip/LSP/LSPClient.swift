import CryptoKit
import Darwin
import Foundation

/// Event-driven, non-blocking JSON-RPC 2.0 Language Server Protocol stdio client.
///
/// Concurrency invariants:
/// - NEVER runs blocking `read()` loops on `DispatchQueue.global(qos: .userInitiated)` (macOS 64-thread cap).
/// - Uses non-blocking POSIX pipes (`O_NONBLOCK` + `FD_CLOEXEC`) watched by `DispatchSourceRead` on a
///   single bounded serial `ioQueue`, and writes via a dedicated serial `writeQueue`.
/// - Closes every parent pipe FD strictly inside its `DispatchSource` cancel handler / `writeQueue`.
/// - Strictly reaps the child LSP process (`shutdown`/`exit` -> `SIGTERM` -> bounded `SIGKILL`).
final class LSPClient: @unchecked Sendable {
    let kind: LSPServerKind
    let workspaceRoot: String
    let projectRoot: String
    let executablePath: String
    let arguments: [String]
    let extraEnvironment: [String: String]
    let sandboxMode: WorkspaceSandboxMode
    let tabID: UUID?

    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let stateLock = NSLock()

    private var process: Process?
    private var childPID: pid_t = 0
    private var stdinFD: Int32 = -1
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var killEscalationTimer: DispatchSourceTimer?
    private var sandboxProfile: MaterializedSandboxProfile?

    // Accessed strictly on `ioQueue`:
    private var framer = LSPMessageFramer()
    private var stderrTail = Data()
    private static let maxStderrTailBytes = 8 * 1024

    private struct PendingRequest {
        let resume: (Result<Any, Error>) -> Void
        let timer: DispatchSourceTimer
    }

    private struct OpenDocument {
        var version: Int
        var contentHash: Data
    }

    private final class DiagnosticWaiter: @unchecked Sendable {
        let id = UUID()
        let afterRevision: Int
        let timer: DispatchSourceTimer
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[LSPDiagnostic], Never>?

        init(afterRevision: Int, timer: DispatchSourceTimer, continuation: CheckedContinuation<[LSPDiagnostic], Never>) {
            self.afterRevision = afterRevision
            self.timer = timer
            self.continuation = continuation
        }

        func resolve(with diagnostics: [LSPDiagnostic]) {
            let cont: CheckedContinuation<[LSPDiagnostic], Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            timer.cancel()
            cont?.resume(returning: diagnostics)
        }
    }

    private var nextRequestID = 1
    private var pendingRequests: [Int: PendingRequest] = [:]
    private var openDocuments: [String: OpenDocument] = [:]
    /// Keyed by canonical file path so `/var` vs `/private/var` or URI percent-encoding differences never miss.
    private var diagnosticsByPath: [String: [LSPDiagnostic]] = [:]
    private var diagnosticRevisionByPath: [String: Int] = [:]
    private var diagnosticWaiters: [String: [DiagnosticWaiter]] = [:]
    private var supportsPullDiagnostics = false
    private var lastActivityAt = Date()
    private var inFlightCount = 0
    private var closed = false

    var onExit: (@Sendable (LSPClient, Int32) -> Void)?

    var pid: pid_t { stateLock.withLock { childPID } }
    var isAlive: Bool {
        stateLock.withLock {
            !closed && (process?.isRunning ?? false)
        }
    }

    var activitySnapshot: (lastActivity: Date, inFlight: Int, closed: Bool) {
        stateLock.withLock { (lastActivityAt, inFlightCount, closed) }
    }

    init(
        kind: LSPServerKind,
        workspaceRoot: String,
        projectRoot: String,
        executablePath: String,
        arguments: [String],
        extraEnvironment: [String: String] = [:],
        sandboxMode: WorkspaceSandboxMode = .off,
        tabID: UUID? = nil,
        ioQueue: DispatchQueue
    ) {
        self.kind = kind
        self.workspaceRoot = workspaceRoot
        self.projectRoot = projectRoot
        self.executablePath = executablePath
        self.arguments = arguments
        self.extraEnvironment = extraEnvironment
        self.sandboxMode = sandboxMode
        self.tabID = tabID
        self.ioQueue = ioQueue
        self.writeQueue = DispatchQueue(label: "cantrip.lsp.write.\(kind.rawValue)", qos: .utility)
    }

    /// Strict non-secret allowlist for child LSP processes so host credentials (`BW_SESSION`,
    /// `GITHUB_TOKEN`, API keys, cloud secrets) are never exposed to workspace language servers.
    static func sanitizedEnvironment(
        from base: [String: String] = ProcessInfo.processInfo.environment,
        extra: [String: String] = [:],
        home: String = NSHomeDirectory()
    ) -> [String: String] {
        let allowedKeys: [String] = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "SHELL",
            "LANG", "LC_ALL", "LC_CTYPE",
            "DEVELOPER_DIR", "SDKROOT", "TOOLCHAIN_DIR", "XCODE_DEVELOPER_DIR_PATH",
            "SOURCEKIT_LOGGING", "NODE_PATH", "NVM_DIR", "VOLTA_HOME", "VIRTUAL_ENV", "PYTHONPATH",
        ]
        var env: [String: String] = [:]
        for key in allowedKeys {
            if let val = base[key], !val.isEmpty {
                env[key] = val
            }
        }
        if env["HOME"] == nil { env["HOME"] = home }
        // Only expose safe deterministic tool directories on PATH (never relative or /tmp dirs).
        let safePath = ToolPath.value(inherited: nil, home: home)
            .split(separator: ":")
            .map(String.init)
            .filter { dir in
                dir.hasPrefix("/")
                    && dir != "/tmp" && !dir.hasPrefix("/tmp/")
                    && dir != "/private/tmp" && !dir.hasPrefix("/private/tmp/")
                    && !dir.hasPrefix("/var/tmp") && !dir.hasPrefix("/private/var/tmp")
            }
            .joined(separator: ":")
        env["PATH"] = safePath.isEmpty ? "/usr/bin:/bin:/usr/sbin:/sbin" : safePath
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        for (k, v) in extra { env[k] = v }
        return env
    }

    deinit {
        terminateSynchronously(graceSeconds: 0.1)
    }

    // MARK: - Startup & LSP Handshake

    func start(initializeTimeout: TimeInterval = 15) async throws {
        let (inRead, inWrite) = try Self.makePipe()
        let (outRead, outWrite): (Int32, Int32)
        do {
            (outRead, outWrite) = try Self.makePipe()
        } catch {
            Darwin.close(inRead)
            Darwin.close(inWrite)
            throw error
        }
        let (errRead, errWrite): (Int32, Int32)
        do {
            (errRead, errWrite) = try Self.makePipe()
        } catch {
            Darwin.close(inRead)
            Darwin.close(inWrite)
            Darwin.close(outRead)
            Darwin.close(outWrite)
            throw error
        }

        Self.setNonBlocking(outRead)
        Self.setNonBlocking(errRead)
        _ = fcntl(inWrite, F_SETNOSIGPIPE, 1)

        let childStdin = FileHandle(fileDescriptor: inRead, closeOnDealloc: true)
        let childStdout = FileHandle(fileDescriptor: outWrite, closeOnDealloc: true)
        let childStderr = FileHandle(fileDescriptor: errWrite, closeOnDealloc: true)

        let proc = Process()
        let baseEnv = Self.sanitizedEnvironment(extra: extraEnvironment)
        var materializedSandbox: MaterializedSandboxProfile?
        if sandboxMode.isActive {
            do {
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: executablePath,
                    arguments: arguments,
                    baseEnvironment: baseEnv,
                    workspace: workspaceRoot,
                    mode: sandboxMode,
                    tabID: tabID,
                    backend: nil,
                    extraAllowedEnvKeys: Set(extraEnvironment.keys)
                )
                proc.executableURL = wrapped.executableURL
                proc.arguments = wrapped.arguments
                proc.currentDirectoryURL = URL(fileURLWithPath: projectRoot)
                proc.environment = wrapped.environment
                materializedSandbox = wrapped.materializedProfile
            } catch {
                try? childStdin.close()
                try? childStdout.close()
                try? childStderr.close()
                Darwin.close(inWrite)
                Darwin.close(outRead)
                Darwin.close(errRead)
                throw LSPError.workspaceBoundaryViolation("Seatbelt confinement failed for \(kind.binaryName): \(error.localizedDescription)")
            }
        } else {
            proc.executableURL = URL(fileURLWithPath: executablePath)
            proc.arguments = arguments
            proc.currentDirectoryURL = URL(fileURLWithPath: projectRoot)
            proc.environment = baseEnv
        }
        proc.standardInput = childStdin
        proc.standardOutput = childStdout
        proc.standardError = childStderr

        proc.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            self?.ioQueue.async { [weak self] in
                self?.handleProcessTermination(status: status)
            }
        }

        do {
            try proc.run()
        } catch {
            materializedSandbox?.cleanup()
            try? childStdin.close()
            try? childStdout.close()
            try? childStderr.close()
            Darwin.close(inWrite)
            Darwin.close(outRead)
            Darwin.close(errRead)
            throw LSPError.serverUnavailable("Failed to launch \(kind.binaryName): \(error.localizedDescription)")
        }

        // Close child pipe ends in parent immediately so EOF arrives as soon as the child exits.
        try? childStdin.close()
        try? childStdout.close()
        try? childStderr.close()

        let outSource = DispatchSource.makeReadSource(fileDescriptor: outRead, queue: ioQueue)
        outSource.setEventHandler { [weak self] in
            self?.drainStdout(fd: outRead)
        }
        outSource.setCancelHandler {
            Darwin.close(outRead)
        }

        let errSource = DispatchSource.makeReadSource(fileDescriptor: errRead, queue: ioQueue)
        errSource.setEventHandler { [weak self] in
            self?.drainStderr(fd: errRead)
        }
        errSource.setCancelHandler {
            Darwin.close(errRead)
        }

        let startedPID = proc.processIdentifier
        let attached = stateLock.withLock { () -> Bool in
            guard !closed else { return false }
            process = proc
            childPID = startedPID
            stdinFD = inWrite
            stdoutSource = outSource
            stderrSource = errSource
            sandboxProfile = materializedSandbox
            lastActivityAt = Date()
            return true
        }
        guard attached else {
            materializedSandbox?.cleanup()
            outSource.cancel()
            errSource.cancel()
            Darwin.close(inWrite)
            if proc.isRunning { proc.terminate() }
            throw LSPError.serverUnavailable("LSP client closed before startup completed.")
        }

        outSource.resume()
        errSource.resume()

        do {
            let rootURI = LSPURI.fileURI(forPath: projectRoot)
            let initParams: [String: Any] = [
                "processId": Int(getpid()),
                "clientInfo": ["name": "Cantrip", "version": "1.0"],
                "rootPath": projectRoot,
                "rootUri": rootURI,
                "workspaceFolders": [
                    ["uri": rootURI, "name": (projectRoot as NSString).lastPathComponent],
                ],
                "capabilities": [
                    "textDocument": [
                        "synchronization": [
                            "dynamicRegistration": false,
                            "didSave": true,
                        ],
                        "definition": ["dynamicRegistration": false, "linkSupport": true],
                        "references": ["dynamicRegistration": false],
                        "documentSymbol": [
                            "dynamicRegistration": false,
                            "hierarchicalDocumentSymbolSupport": true,
                        ],
                        "publishDiagnostics": [
                            "relatedInformation": true,
                        ],
                        "diagnostic": [
                            "dynamicRegistration": false,
                        ],
                    ],
                    "workspace": [
                        "symbol": ["dynamicRegistration": false],
                        "workspaceFolders": true,
                    ],
                ],
            ]
            let initResult = try await sendRequest(method: "initialize", params: initParams, timeout: initializeTimeout)
            if let dict = initResult as? [String: Any],
               let caps = dict["capabilities"] as? [String: Any],
               caps["diagnosticProvider"] != nil {
                stateLock.withLock { supportsPullDiagnostics = true }
            }
            sendNotification(method: "initialized", params: [:])
        } catch {
            shutdown(graceSeconds: 0.3)
            throw error
        }
    }

    // MARK: - JSON-RPC Requests & Notifications

    func sendRequest(method: String, params: Any, timeout: TimeInterval = 12) async throws -> Any {
        let id: Int = try stateLock.withLock {
            guard !closed else { throw LSPError.serverUnavailable("\(kind.binaryName) is closed.") }
            let assigned = nextRequestID
            nextRequestID += 1
            inFlightCount += 1
            lastActivityAt = Date()
            return assigned
        }

        let frame: Data
        do {
            frame = try LSPMessageFramer.encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "method": method,
                "params": params,
            ])
        } catch {
            stateLock.withLock { inFlightCount = max(0, inFlightCount - 1) }
            throw LSPError.protocolError("Failed to encode \(method): \(error.localizedDescription)")
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + max(0.1, timeout))
                timer.setEventHandler { [weak self] in
                    self?.completePendingRequest(
                        id: id,
                        result: .failure(LSPError.timeout("\(self?.kind.binaryName ?? "LSP") '\(method)' timed out after \(String(format: "%.1f", timeout))s."))
                    )
                }

                let registered = stateLock.withLock { () -> Bool in
                    guard !closed else { return false }
                    pendingRequests[id] = PendingRequest(
                        resume: { result in continuation.resume(with: result) },
                        timer: timer
                    )
                    return true
                }
                guard registered else {
                    timer.cancel()
                    stateLock.withLock { inFlightCount = max(0, inFlightCount - 1) }
                    continuation.resume(throwing: LSPError.serverUnavailable("\(kind.binaryName) closed before sending '\(method)'."))
                    return
                }
                timer.resume()
                writeFrame(frame)
            }
        } onCancel: { [weak self] in
            self?.sendNotification(method: "$/cancelRequest", params: ["id": id])
            self?.completePendingRequest(id: id, result: .failure(CancellationError()))
        }
    }

    func sendNotification(method: String, params: Any) {
        let isClosed = stateLock.withLock { () -> Bool in
            if !closed { lastActivityAt = Date() }
            return closed
        }
        guard !isClosed else { return }
        guard let frame = try? LSPMessageFramer.encodeJSON([
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        ]) else { return }
        writeFrame(frame)
    }

    // MARK: - Document Sync & Diagnostics

    /// Synchronizes `canonicalPath` from disk into the LSP server (`didOpen` or `didChange`+`didSave`).
    /// Returns the document URI, whether its contents changed since last sync, and the diagnostic
    /// revision before this sync so callers can wait cleanly for fresh diagnostics.
    @discardableResult
    func syncDocument(canonicalPath: String) throws -> (uri: String, changed: Bool, priorDiagnosticRevision: Int) {
        guard let languageID = LSPServerKind.languageID(forFilePath: canonicalPath) else {
            throw LSPError.unsupportedFileType(canonicalPath)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: canonicalPath))
        guard let text = String(data: data, encoding: .utf8) else {
            throw LSPError.protocolError("File is not valid UTF-8: \(canonicalPath)")
        }
        let hash = Data(SHA256.hash(data: data))
        let uri = LSPURI.fileURI(forPath: canonicalPath)

        enum SyncAction {
            case open(version: Int)
            case change(version: Int)
            case unchanged
        }

        let (action, priorRev): (SyncAction, Int) = stateLock.withLock {
            lastActivityAt = Date()
            let rev = diagnosticRevisionByPath[canonicalPath] ?? 0
            if var existing = openDocuments[canonicalPath] {
                if existing.contentHash == hash {
                    return (.unchanged, rev)
                }
                existing.version += 1
                existing.contentHash = hash
                openDocuments[canonicalPath] = existing
                return (.change(version: existing.version), rev)
            }
            openDocuments[canonicalPath] = OpenDocument(version: 1, contentHash: hash)
            return (.open(version: 1), rev)
        }

        switch action {
        case .open(let version):
            sendNotification(method: "textDocument/didOpen", params: [
                "textDocument": [
                    "uri": uri,
                    "languageId": languageID,
                    "version": version,
                    "text": text,
                ],
            ])
            return (uri, true, priorRev)
        case .change(let version):
            sendNotification(method: "textDocument/didChange", params: [
                "textDocument": ["uri": uri, "version": version],
                "contentChanges": [["text": text]],
            ])
            sendNotification(method: "textDocument/didSave", params: [
                "textDocument": ["uri": uri],
                "text": text,
            ])
            return (uri, true, priorRev)
        case .unchanged:
            return (uri, false, priorRev)
        }
    }

    func cachedDiagnostics(forCanonicalPath path: String? = nil) -> [LSPDiagnostic] {
        stateLock.withLock {
            if let path {
                return diagnosticsByPath[path] ?? []
            }
            return diagnosticsByPath.values.flatMap { $0 }
        }
    }

    /// Waits event-driven (zero polling) for `textDocument/publishDiagnostics` after `priorRevision`,
    /// or queries LSP 3.17 pull `textDocument/diagnostic` when advertised by the server.
    func fetchDiagnostics(
        forCanonicalPath canonicalPath: String,
        waitSeconds: TimeInterval
    ) async throws -> [LSPDiagnostic] {
        let sync = try syncDocument(canonicalPath: canonicalPath)
        let uri = sync.uri
        let pullSupported = stateLock.withLock { supportsPullDiagnostics }

        if pullSupported {
            if let pulled = try? await pullDocumentDiagnostics(uri: uri, timeout: max(0.5, waitSeconds)) {
                stateLock.withLock {
                    diagnosticsByPath[canonicalPath] = pulled
                    diagnosticRevisionByPath[canonicalPath, default: 0] += 1
                }
                return pulled
            }
        }

        // If unchanged and we already received at least one diagnostic publication, return immediately.
        if !sync.changed && sync.priorDiagnosticRevision > 0 {
            return cachedDiagnostics(forCanonicalPath: canonicalPath)
        }

        guard waitSeconds > 0 else {
            return cachedDiagnostics(forCanonicalPath: canonicalPath)
        }

        return await waitForPublishedDiagnostics(path: canonicalPath, afterRevision: sync.priorDiagnosticRevision, timeout: waitSeconds)
    }

    private func pullDocumentDiagnostics(uri: String, timeout: TimeInterval) async throws -> [LSPDiagnostic]? {
        let result = try await sendRequest(
            method: "textDocument/diagnostic",
            params: ["textDocument": ["uri": uri]],
            timeout: timeout
        )
        guard let dict = result as? [String: Any],
              let items = dict["items"] as? [[String: Any]] else {
            return nil
        }
        return parseDiagnosticItems(items, uri: uri)?.diagnostics
    }

    private func waitForPublishedDiagnostics(
        path: String,
        afterRevision: Int,
        timeout: TimeInterval
    ) async -> [LSPDiagnostic] {
        await withCheckedContinuation { continuation in
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            let waiter = DiagnosticWaiter(afterRevision: afterRevision, timer: timer, continuation: continuation)

            let immediate: [LSPDiagnostic]? = stateLock.withLock {
                if closed {
                    return diagnosticsByPath[path] ?? []
                }
                let currentRev = diagnosticRevisionByPath[path] ?? 0
                if currentRev > afterRevision {
                    return diagnosticsByPath[path] ?? []
                }
                diagnosticWaiters[path, default: []].append(waiter)
                return nil
            }
            if let immediate {
                waiter.resolve(with: immediate)
                return
            }

            timer.schedule(deadline: .now() + max(0.05, timeout))
            timer.setEventHandler { [weak self] in
                guard let self else {
                    waiter.resolve(with: [])
                    return
                }
                let latest = self.stateLock.withLock { () -> [LSPDiagnostic] in
                    self.diagnosticWaiters[path]?.removeAll { $0.id == waiter.id }
                    if self.diagnosticWaiters[path]?.isEmpty == true {
                        self.diagnosticWaiters.removeValue(forKey: path)
                    }
                    return self.diagnosticsByPath[path] ?? []
                }
                waiter.resolve(with: latest)
            }
            timer.resume()
        }
    }

    // MARK: - Teardown & Strict Reaping

    /// Asynchronous graceful teardown (`shutdown`+`exit`, close stdin, `SIGTERM`, bounded `SIGKILL`).
    func shutdown(graceSeconds: TimeInterval = 1.0) {
        let (proc, pidToKill, outSrc, errSrc) = beginClose(sendBestEffortExit: true)
        outSrc?.cancel()
        errSrc?.cancel()
        guard let proc else { return }

        if proc.isRunning {
            proc.terminate()
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + max(0.1, graceSeconds))
            timer.setEventHandler { [weak self] in
                if proc.isRunning, pidToKill > 0 {
                    kill(pidToKill, SIGKILL)
                }
                self?.stateLock.withLock {
                    self?.killEscalationTimer?.cancel()
                    self?.killEscalationTimer = nil
                }
            }
            stateLock.withLock {
                killEscalationTimer?.cancel()
                killEscalationTimer = timer
            }
            timer.resume()
        }
    }

    /// Synchronous bounded reaping used on host shutdown / `deinit` so zero orphan LSP child
    /// processes can outlive Cantrip exit or restart.
    func terminateSynchronously(graceSeconds: TimeInterval = 0.4) {
        let (proc, pidToKill, outSrc, errSrc) = beginClose(sendBestEffortExit: true)
        outSrc?.cancel()
        errSrc?.cancel()
        guard let proc else { return }

        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(max(0.05, graceSeconds))
            while proc.isRunning && Date() < deadline {
                usleep(15_000)
            }
            if proc.isRunning, pidToKill > 0 {
                kill(pidToKill, SIGKILL)
                let killDeadline = Date().addingTimeInterval(0.3)
                while proc.isRunning && Date() < killDeadline {
                    usleep(10_000)
                }
            }
        }
    }

    private func beginClose(sendBestEffortExit: Bool) -> (Process?, pid_t, DispatchSourceRead?, DispatchSourceRead?) {
        let (wasAlreadyClosed, proc, pidToKill, fdToClose, outSrc, errSrc, profileToClean, pending, waiters) = stateLock.withLock {
            () -> (Bool, Process?, pid_t, Int32, DispatchSourceRead?, DispatchSourceRead?, MaterializedSandboxProfile?, [PendingRequest], [(String, [DiagnosticWaiter])]) in
            let already = closed
            closed = true
            let p = process
            let pid = childPID
            let fd = stdinFD
            stdinFD = -1
            let out = stdoutSource
            let err = stderrSource
            stdoutSource = nil
            stderrSource = nil
            let prof = sandboxProfile
            sandboxProfile = nil
            killEscalationTimer?.cancel()
            killEscalationTimer = nil
            let reqs = Array(pendingRequests.values)
            pendingRequests.removeAll()
            inFlightCount = 0
            let diagWaiters = Array(diagnosticWaiters)
            diagnosticWaiters.removeAll()
            return (already, p, pid, fd, out, err, prof, reqs, diagWaiters)
        }
        profileToClean?.cleanup()

        if fdToClose >= 0 {
            if !wasAlreadyClosed && sendBestEffortExit {
                let shutdownData = try? LSPMessageFramer.encodeJSON([
                    "jsonrpc": "2.0",
                    "id": 999_999,
                    "method": "shutdown",
                    "params": NSNull(),
                ])
                let exitData = try? LSPMessageFramer.encodeJSON([
                    "jsonrpc": "2.0",
                    "method": "exit",
                    "params": NSNull(),
                ])
                // Capture only the raw FD value so close always runs even when triggered from `deinit`.
                writeQueue.async {
                    if let shutdownData { Self.writeAll(fd: fdToClose, data: shutdownData) }
                    if let exitData { Self.writeAll(fd: fdToClose, data: exitData) }
                    Darwin.close(fdToClose)
                }
            } else {
                writeQueue.async {
                    Darwin.close(fdToClose)
                }
            }
        }

        let err = LSPError.serverUnavailable("\(kind.binaryName) shut down.")
        for req in pending {
            req.timer.cancel()
            req.resume(.failure(err))
        }
        for (path, list) in waiters {
            let latest = cachedDiagnostics(forCanonicalPath: path)
            for w in list { w.resolve(with: latest) }
        }
        return (proc, pidToKill, outSrc, errSrc)
    }

    // MARK: - Non-Blocking Pipe I/O (Runs on `ioQueue` / `writeQueue`)

    private func writeFrame(_ data: Data) {
        writeQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.stateLock.withLock { self.closed ? -1 : self.stdinFD }
            guard fd >= 0 else { return }
            Self.writeAll(fd: fd, data: data)
        }
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    private func drainStdout(fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                do {
                    let payloads = try framer.append(Data(chunk[0..<n]))
                    for payload in payloads {
                        handleIncomingMessage(payload)
                    }
                } catch {
                    Log.write("lsp[\(kind.rawValue)]: framing error: \(error.localizedDescription)")
                    framer.reset()
                    shutdown(graceSeconds: 0.2)
                    return
                }
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                // EOF or fatal read error.
                let src = stateLock.withLock { () -> DispatchSourceRead? in
                    let s = stdoutSource
                    stdoutSource = nil
                    return s
                }
                src?.cancel()
                return
            }
        }
    }

    private func drainStderr(fd: Int32) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                stderrTail.append(contentsOf: chunk[0..<n])
                if stderrTail.count > Self.maxStderrTailBytes {
                    stderrTail.removeFirst(stderrTail.count - Self.maxStderrTailBytes)
                }
            } else if n < 0 && errno == EINTR {
                continue
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                let src = stateLock.withLock { () -> DispatchSourceRead? in
                    let s = stderrSource
                    stderrSource = nil
                    return s
                }
                src?.cancel()
                return
            }
        }
    }

    private func handleIncomingMessage(_ payload: Data) {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
            return
        }
        stateLock.withLock { lastActivityAt = Date() }

        let method = object["method"] as? String
        let rawID = object["id"]

        // 1. Server-to-client request (has both `method` and `id`): reply promptly so server never stalls.
        if let method, let rawID {
            handleServerRequest(id: rawID, method: method, params: object["params"])
            return
        }

        // 2. Response to our request (has `id`, no `method`).
        if let rawID, let intID = Self.extractIntID(rawID) {
            if let errorObj = object["error"] as? [String: Any] {
                let msg = errorObj["message"] as? String ?? "Unknown LSP error"
                let code = errorObj["code"] as? Int ?? -32000
                completePendingRequest(id: intID, result: .failure(LSPError.protocolError("\(msg) (code \(code))")))
            } else {
                completePendingRequest(id: intID, result: .success(object["result"] ?? NSNull()))
            }
            return
        }

        // 3. Server notification (has `method`, no `id`).
        if let method {
            handleNotification(method: method, params: object["params"])
        }
    }

    private func handleServerRequest(id: Any, method: String, params: Any?) {
        let replyResult: Any
        switch method {
        case "workspace/configuration":
            let count = ((params as? [String: Any])?["items"] as? [Any])?.count ?? 0
            replyResult = Array(repeating: [String: Any](), count: count)
        case "workspace/workspaceFolders":
            let rootURI = LSPURI.fileURI(forPath: projectRoot)
            replyResult = [["uri": rootURI, "name": (projectRoot as NSString).lastPathComponent]]
        default:
            replyResult = NSNull()
        }
        if let frame = try? LSPMessageFramer.encodeJSON([
            "jsonrpc": "2.0",
            "id": id,
            "result": replyResult,
        ]) {
            writeFrame(frame)
        }
    }

    private func handleNotification(method: String, params: Any?) {
        guard method == "textDocument/publishDiagnostics",
              let dict = params as? [String: Any],
              let uri = dict["uri"] as? String,
              let rawItems = dict["diagnostics"] as? [[String: Any]],
              let parsedResult = parseDiagnosticItems(rawItems, uri: uri) else {
            return
        }
        let canonicalPath = parsedResult.canonicalPath
        let parsed = parsedResult.diagnostics
        let readyWaiters: [DiagnosticWaiter] = stateLock.withLock {
            diagnosticsByPath[canonicalPath] = parsed
            let rev = (diagnosticRevisionByPath[canonicalPath] ?? 0) + 1
            diagnosticRevisionByPath[canonicalPath] = rev
            guard let existing = diagnosticWaiters[canonicalPath], !existing.isEmpty else { return [] }
            var triggered: [DiagnosticWaiter] = []
            var remaining: [DiagnosticWaiter] = []
            for w in existing {
                if rev > w.afterRevision { triggered.append(w) } else { remaining.append(w) }
            }
            if remaining.isEmpty {
                diagnosticWaiters.removeValue(forKey: canonicalPath)
            } else {
                diagnosticWaiters[canonicalPath] = remaining
            }
            return triggered
        }
        for waiter in readyWaiters {
            waiter.resolve(with: parsed)
        }
    }

    private func parseDiagnosticItems(
        _ items: [[String: Any]],
        uri: String
    ) -> (canonicalPath: String, diagnostics: [LSPDiagnostic])? {
        guard let rawPath = LSPURI.filePath(fromURI: uri) else { return nil }
        let canonical = (try? WorkspaceSandbox.canonicalRealPath(rawPath, requireExisting: false)) ?? rawPath
        let wsPrefix = workspaceRoot.hasSuffix("/") ? workspaceRoot : workspaceRoot + "/"
        guard canonical == workspaceRoot || canonical.hasPrefix(wsPrefix) else { return nil }
        let rel = LSPURI.relativePath(canonical, in: workspaceRoot)

        let diagnostics = items.compactMap { item -> LSPDiagnostic? in
            guard let message = item["message"] as? String, !message.isEmpty else { return nil }
            let range = item["range"] as? [String: Any]
            let start = range?["start"] as? [String: Any]
            let line = (start?["line"] as? Int ?? 0) + 1
            let column = (start?["character"] as? Int ?? 0) + 1
            let sevRaw = item["severity"] as? Int ?? 1
            let severity = LSPDiagnosticSeverity(rawValue: sevRaw) ?? .error
            let code: String?
            if let s = item["code"] as? String {
                code = s
            } else if let n = item["code"] as? Int {
                code = String(n)
            } else {
                code = nil
            }
            let source = item["source"] as? String
            return LSPDiagnostic(
                relativePath: rel,
                absolutePath: canonical,
                line: max(1, line),
                column: max(1, column),
                severity: severity,
                code: code,
                source: source,
                message: message
            )
        }
        return (canonical, diagnostics)
    }

    private func completePendingRequest(id: Int, result: Result<Any, Error>) {
        let entry: PendingRequest? = stateLock.withLock {
            guard let found = pendingRequests.removeValue(forKey: id) else { return nil }
            inFlightCount = max(0, inFlightCount - 1)
            lastActivityAt = Date()
            return found
        }
        guard let entry else { return }
        entry.timer.cancel()
        entry.resume(result)
    }

    private func handleProcessTermination(status: Int32) {
        let (_, _, outSrc, errSrc) = beginClose(sendBestEffortExit: false)
        outSrc?.cancel()
        errSrc?.cancel()
        let callback = stateLock.withLock { () -> (@Sendable (LSPClient, Int32) -> Void)? in
            let cb = onExit
            onExit = nil
            return cb
        }
        callback?(self, status)
    }

    // MARK: - POSIX Helpers

    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Darwin.pipe(&fds) == 0 else {
            throw LSPError.serverUnavailable("pipe(2) failed with errno \(errno).")
        }
        _ = fcntl(fds[0], F_SETFD, fcntl(fds[0], F_GETFD, 0) | FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, fcntl(fds[1], F_GETFD, 0) | FD_CLOEXEC)
        return (fds[0], fds[1])
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private static func extractIntID(_ raw: Any) -> Int? {
        if let n = raw as? Int { return n }
        if let num = raw as? NSNumber { return num.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }
}
