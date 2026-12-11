import Foundation
import Network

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
    static let shared = CLIServer()
    private var listener: NWListener?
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
    private let listenerQueue = DispatchQueue(label: "cantrip.cli.listener")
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
        listener?.cancel()
        try? FileManager.default.createDirectory(atPath: (Self.socketPath as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(atPath: Self.socketPath)
        do {
            // An empty NWParameters() fails with EINVAL on macOS 26; a stream stack works over a Unix path.
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.unix(path: Self.socketPath)
            let listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                self?.serve(connection)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    // Only this user may connect: the socket hands out the pairing token.
                    chmod(Self.socketPath, 0o600)
                case .failed(let error):
                    Log.write("cli: listener failed: \(error.localizedDescription)")
                default:
                    break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
            self.listener = listener
            Log.write("cli: listening at \(Self.socketPath)")
        } catch {
            Log.write("cli: listener failed: \(error.localizedDescription)")
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        var buffer = Data()

        func readMore() {
            connection.receive(minimumIncompleteLength: 1,
                               maximumLength: 1 << 20) { [weak self] data, _, done, _ in
                if let data { buffer.append(data) }
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let line = buffer.subdata(in: buffer.startIndex..<nl)
                    self?.handleRequest(line, on: connection)
                } else if done {
                    connection.cancel()
                } else {
                    readMore()
                }
            }
        }
        readMore()
    }

    private func handleRequest(_ data: Data, on connection: NWConnection) {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], obj["command"] is String {
            // The forecast takes a network round trip, so it's answered when it arrives.
            if obj["command"] as? String == "weather" {
                let place = obj["place"] as? String
                Task { @MainActor [weak self] in
                    let card = await WeatherCardResolver.cliForecast(place: place)
                    self?.send(["text": card.textSummary, "card": card.snapshot], on: connection, close: true)
                }
                return
            }
            if obj["command"] as? String == "goal" {
                Task { @MainActor [weak self] in
                    let reply = await GoalEngine.shared.handleCLI(obj)
                    self?.send(reply, on: connection, close: true)
                }
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let reply = MainActor.assumeIsolated { self.controlHandler?(obj) }
                self.send(reply ?? ["error": "Cantrip is still starting. Try again in a moment."],
                          on: connection, close: true)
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
        case .copilotRemote, .localModel:
            break
        }
        return fresh
    }

    @MainActor
    private func startBackend(kind: BackendKind, entry: FallbackEntry?, text: String, cwd: String, runID: UUID,
                              assistantMessageID: UUID, startedAt: Date, latch: CLIRunLatch,
                              connection: NWConnection, fallbackChain: [FallbackEntry],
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
            case .context, .backgroundWake, .heartbeat, .commandFinished:
                break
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
                let hadOutput = emittedOutput
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let classification = BackendFailoverClassifier.classify(
                            errorText: message, usageLimitReport: limit, isOnline: NetworkMonitor.shared.isOnline
                        )
                        switch classification {
                        case .usageLimit(let report):
                            BackendLimitTracker.shared.markLimited(kind, model: model, message: message, report: report)
                        case .modelUnavailable(let reason):
                            BackendLimitTracker.shared.markOutage(kind, model: model, modelSpecific: true, reason: reason)
                        case .providerOutage(let reason):
                            BackendLimitTracker.shared.markOutage(kind, model: model, modelSpecific: false, reason: reason)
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

    private func send(_ object: [String: Any], on connection: NWConnection, close: Bool) {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return }
        data.append(0x0A)
        connection.send(content: data, completion: .contentProcessed { _ in
            if close { connection.cancel() }
        })
    }
}
