import Darwin
import Foundation

/// Non-blocking JSON-RPC 2.0 over newline-delimited stdio transport for Agent Client Protocol (ACP)
/// coding agent subprocesses (`agentclientprotocol.com`).
///
/// Concurrency & safety invariants:
/// - Never blocks `DispatchQueue.global(qos: .userInitiated)` or `@MainActor`: stdout and stderr
///   pipes are configured `O_NONBLOCK` and read exclusively via `DispatchSourceRead` on one
///   dedicated serial `ioQueue`.
/// - All outbound JSON-RPC writes serialize on a dedicated `writeQueue` with `F_SETNOSIGPIPE`.
/// - Request timeouts and termination escalation (`SIGTERM` -> `SIGKILL`) use `DispatchSourceTimer`
///   rather than unannotated `asyncAfter` calls.
/// - Bounded line buffer (`maximumLineBytes = 16 MiB`) prevents OOM on runaway non-newline output.
final class ACPClient: @unchecked Sendable {
    struct Failure: LocalizedError {
        let message: String
        var code: Int?
        var errorDescription: String? { message }
    }

    /// Maximum single JSON-RPC line accepted from an ACP agent (16 MiB).
    static let maximumLineBytes = 16 * 1_048_576
    static let maximumStderrTailBytes = 8_192

    /// Incoming JSON-RPC notifications (`method`, `params`).
    var onNotification: ((String, [String: Any]) -> Void)?
    /// Incoming JSON-RPC requests from the ACP agent (`id`, `method`, `params`).
    var onServerRequest: ((Any, String, [String: Any]) -> Void)?
    /// Subprocess terminated (`exitStatus`, `stderrTail`).
    var onExit: ((Int32, String) -> Void)?

    let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()

    private let ioQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let lock = NSLock()

    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var pending: [Int: (completion: (Result<[String: Any], Error>) -> Void, timer: DispatchSourceTimer)] = [:]
    private var nextID = 1
    private var stdoutBuffer = Data()
    private var stderrTail = Data()
    private var killTimer: DispatchSourceTimer?
    private var didReportExit = false
    private(set) var isRunning = false

    init(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        directory: URL,
        label: String = "acp"
    ) {
        self.ioQueue = DispatchQueue(label: "cantrip.acp.io.\(label)", qos: .userInitiated)
        self.writeQueue = DispatchQueue(label: "cantrip.acp.write.\(label)", qos: .userInitiated)
        process.executableURL = executableURL
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    deinit {
        terminate(graceSeconds: 0.2)
    }

    /// Launches the ACP subprocess and attaches non-blocking `DispatchSourceRead` readers.
    func start() throws {
        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let errFD = stderrPipe.fileHandleForReading.fileDescriptor
        Self.setNonBlocking(outFD)
        Self.setNonBlocking(errFD)

        let outSrc = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: ioQueue)
        outSrc.setEventHandler { [weak self] in
            self?.drainFD(outFD, isStderr: false)
        }
        outSrc.setCancelHandler { [pipe = stdoutPipe] in
            try? pipe.fileHandleForReading.close()
        }

        let errSrc = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: ioQueue)
        errSrc.setEventHandler { [weak self] in
            self?.drainFD(errFD, isStderr: true)
        }
        errSrc.setCancelHandler { [pipe = stderrPipe] in
            try? pipe.fileHandleForReading.close()
        }

        lock.withLock {
            self.stdoutSource = outSrc
            self.stderrSource = errSrc
        }

        process.terminationHandler = { [weak self] proc in
            self?.ioQueue.async {
                guard let self else { return }
                // Drain any remaining buffered bytes before delivering exit so final replies aren't lost.
                self.drainFD(outFD, isStderr: false)
                self.drainFD(errFD, isStderr: true)
                self.handleTermination(status: proc.terminationStatus)
            }
        }

        do {
            try process.run()
        } catch {
            outSrc.cancel()
            errSrc.cancel()
            lock.withLock {
                self.stdoutSource = nil
                self.stderrSource = nil
            }
            throw error
        }

        lock.withLock { isRunning = true }
        // Close parent's copies of child-side pipe ends so EOF arrives promptly when child exits.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()
        try? stdinPipe.fileHandleForReading.close()
        outSrc.resume()
        errSrc.resume()
    }

    /// Sends SIGTERM and escalates to SIGKILL after `graceSeconds` if the child does not exit.
    func terminate(graceSeconds: TimeInterval = 2.0) {
        let proc = process
        let pid = proc.processIdentifier
        let wasRunning: Bool = lock.withLock {
            let r = isRunning
            isRunning = false
            return r
        }
        writeQueue.async { [pipe = stdinPipe] in
            try? pipe.fileHandleForWriting.close()
        }
        if wasRunning, proc.isRunning {
            proc.terminate()
            let timer = DispatchSource.makeTimerSource(queue: ioQueue)
            timer.schedule(deadline: .now() + max(0.05, graceSeconds))
            timer.setEventHandler { [weak self] in
                if proc.isRunning, pid > 0 {
                    _ = kill(pid, SIGKILL)
                }
                self?.lock.withLock {
                    self?.killTimer?.cancel()
                    self?.killTimer = nil
                }
            }
            lock.withLock {
                self.killTimer?.cancel()
                self.killTimer = timer
            }
            timer.resume()
        } else {
            ioQueue.async { [weak self] in
                self?.stopSources()
            }
        }
    }

    // MARK: - JSON-RPC 2.0 Outbound

    @discardableResult
    func request(
        _ method: String,
        params: [String: Any] = [:],
        timeout: TimeInterval = 120,
        completion: @escaping (Result<[String: Any], Error>) -> Void
    ) -> Int? {
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        let assignedID: Int? = lock.withLock {
            guard isRunning else { return nil }
            let id = nextID
            nextID += 1
            pending[id] = (completion, timer)
            return id
        }
        guard let id = assignedID else {
            completion(.failure(Failure(message: "ACP agent is not running.")))
            return nil
        }
        timer.schedule(deadline: .now() + max(0.1, timeout))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let entry = self.lock.withLock { self.pending.removeValue(forKey: id) }
            entry?.timer.cancel()
            entry?.completion(.failure(Failure(message: "ACP agent timed out waiting for \(method) after \(Int(timeout))s.")))
        }
        timer.resume()
        writeJSON(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        return id
    }

    func request(_ method: String, params: [String: Any] = [:], timeout: TimeInterval = 120) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            _ = request(method, params: params, timeout: timeout) { continuation.resume(with: $0) }
        }
    }

    /// Replaces the completion handler for an already-in-flight request ID (used for in-band cancel drain).
    func reroutePending(id: Int, completion: @escaping (Result<[String: Any], Error>) -> Void) {
        lock.withLock {
            if let existing = pending[id] {
                pending[id] = (completion, existing.timer)
            }
        }
    }

    func notify(_ method: String, params: [String: Any] = [:]) {
        writeJSON(["jsonrpc": "2.0", "method": method, "params": params])
    }

    func respond(id: Any, result: [String: Any]) {
        writeJSON(["jsonrpc": "2.0", "id": id, "result": result])
    }

    func respondError(id: Any, code: Int = -32601, message: String) {
        writeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func writeJSON(_ object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        writeQueue.async { [weak self] in
            guard let self else { return }
            let active = self.lock.withLock { self.isRunning }
            guard active else { return }
            let fd = self.stdinPipe.fileHandleForWriting.fileDescriptor
            guard fd >= 0 else { return }
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if n > 0 {
                        written += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        break
                    }
                }
            }
        }
    }

    // MARK: - Non-Blocking Inbound Framing (confined to `ioQueue`)

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    private func drainFD(_ fd: Int32, isStderr: Bool) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                let data = Data(chunk[0..<n])
                if isStderr {
                    stderrTail.append(data)
                    if stderrTail.count > Self.maximumStderrTailBytes {
                        stderrTail = Data(stderrTail.suffix(Self.maximumStderrTailBytes / 2))
                    }
                } else {
                    appendStdout(data)
                }
            } else if n == 0 {
                // EOF reached on this pipe.
                if isStderr {
                    lock.withLock {
                        stderrSource?.cancel()
                        stderrSource = nil
                    }
                } else {
                    lock.withLock {
                        stdoutSource?.cancel()
                        stdoutSource = nil
                    }
                }
                return
            } else if errno == EINTR {
                continue
            } else {
                // EAGAIN / EWOULDBLOCK or closed FD.
                return
            }
        }
    }

    private func appendStdout(_ data: Data) {
        stdoutBuffer.append(data)
        if stdoutBuffer.count > Self.maximumLineBytes && stdoutBuffer.firstIndex(of: 0x0A) == nil {
            stdoutBuffer.removeAll(keepingCapacity: false)
            Log.write("acp: dropped oversized non-delimited stdout frame (>16 MiB)")
            return
        }
        while let nl = stdoutBuffer.firstIndex(of: 0x0A) {
            var line = stdoutBuffer.subdata(in: stdoutBuffer.startIndex..<nl)
            stdoutBuffer.removeSubrange(stdoutBuffer.startIndex...nl)
            if line.last == 0x0D { line.removeLast() }
            guard !line.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
                continue
            }
            dispatchMessage(obj)
        }
    }

    private func dispatchMessage(_ message: [String: Any]) {
        let method = message["method"] as? String
        let params = message["params"] as? [String: Any] ?? [:]

        // 1. Server-initiated request (has both `method` and `id`).
        if let method, let id = message["id"], !(id is NSNull) {
            if let handler = onServerRequest {
                handler(id, method, params)
            } else {
                respondError(id: id, code: -32601, message: "Cantrip does not implement \(method).")
            }
            return
        }

        // 2. Notification (has `method`, no `id`).
        if let method {
            onNotification?(method, params)
            return
        }

        // 3. Response to one of our requests (`id`, no `method`).
        guard let numericID = (message["id"] as? NSNumber)?.intValue else { return }
        let entry = lock.withLock { pending.removeValue(forKey: numericID) }
        guard let entry else { return }
        entry.timer.cancel()
        if let err = message["error"] as? [String: Any] {
            let msg = err["message"] as? String ?? "ACP agent returned an error."
            let code = (err["code"] as? NSNumber)?.intValue
            entry.completion(.failure(Failure(message: msg, code: code)))
        } else {
            entry.completion(.success(message["result"] as? [String: Any] ?? [:]))
        }
    }

    private func handleTermination(status: Int32) {
        stopSources()
        let (waiting, alreadyReported, tail) = lock.withLock { () -> ([(Result<[String: Any], Error>) -> Void], Bool, String) in
            isRunning = false
            killTimer?.cancel()
            killTimer = nil
            let entries = Array(pending.values)
            pending.removeAll()
            for e in entries { e.timer.cancel() }
            let wasReported = didReportExit
            didReportExit = true
            let errText = String(decoding: stderrTail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return (entries.map(\.completion), wasReported, errText)
        }
        guard !alreadyReported else { return }
        let failure = Failure(
            message: tail.isEmpty
                ? "ACP agent exited unexpectedly (status \(status))."
                : "ACP agent exited (status \(status)): \(String(tail.suffix(400)))"
        )
        for completion in waiting {
            completion(.failure(failure))
        }
        onExit?(status, tail)
    }

    private func stopSources() {
        let (outSrc, errSrc) = lock.withLock { () -> (DispatchSourceRead?, DispatchSourceRead?) in
            defer {
                stdoutSource = nil
                stderrSource = nil
            }
            return (stdoutSource, stderrSource)
        }
        outSrc?.cancel()
        errSrc?.cancel()
    }
}
