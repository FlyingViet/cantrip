import Darwin
import Foundation

/// First-class generic Agent Client Protocol (ACP, JSON-RPC 2.0 over stdio) backend adapter.
///
/// Works with any ACP-compatible coding agent CLI (OpenCode, Gemini CLI, Cursor Agent, Kiro,
/// or custom ACP binaries) configured via `ACPAgentProfileStore`:
/// - Non-blocking stdio JSON-RPC 2.0 via `ACPClient` (`O_NONBLOCK` + `DispatchSourceRead`).
/// - Full ACP lifecycle: `initialize`, `session/new`, `session/load` (resume persisted session ID
///   across restarts), `session/prompt`, `session/cancel` (in-band Stop), and clean crash recovery.
/// - Rich streaming: `agent_message_chunk`, `agent_thought_chunk`, `tool_call` / `tool_call_update`
///   with unified `diff` `ToolFileChange` cards, `plan`, `available_commands_update`, and `usage`.
/// - Fail-closed security: every `session/request_permission`, `fs/*`, and `terminal/*` callback
///   passes through `AgentPolicyGate`, `WorkspaceSandbox`, `CantripHomeGuardrail`, and interactive
///   `BackendInputRequest` approvals; child environments use strict allowlisting.
final class ACPBackend: Backend, CantripHomeGuardedBackend, CantripHomeProtocolCarrier, @unchecked Sendable {
    /// Tab ID exposed via `CANTRIP_TAB_ID` and used for sandbox/policy/specialist lookups.
    var tabID: UUID?
    /// Per-tab selected ACP agent profile ID (maps cleanly to Cantrip's per-tab model selector).
    var modelOverride: String?
    /// Unused by generic ACP (kept for API parity with other backends).
    var effortOverride: String?
    /// Optional explicit profile override (used by deterministic integration tests).
    var profileOverride: ACPAgentProfile?
    /// Profile store (overridable in tests so host profiles stay untouched).
    var profileStore: ACPAgentProfileStore = .shared
    /// Optional policy document override (used by isolated tests so user policy.json stays untouched).
    var policyOverride: AgentPolicyDocument?
    /// Council advisors: refuse all mutating permissions, `fs/write_text_file`, and `terminal/*`.
    let readOnly: Bool
    var guardrail: CantripHomeGuardrail? {
        get { lock.withLock { storedGuardrail } }
        set { lock.withLock { storedGuardrail = newValue } }
    }
    var guardrailLabel: String {
        get { lock.withLock { storedGuardrailLabel } }
        set { lock.withLock { storedGuardrailLabel = newValue } }
    }
    var childPolicy: CopilotBackend.ChildPolicy? {
        get { lock.withLock { storedChildPolicy } }
        set { lock.withLock { storedChildPolicy = newValue } }
    }
    /// Cantrip Home fixed protocol (prepended on the first turn of a new ACP session).
    var homeProtocol: String?
    var persistsSession = true
    var excludedMcpServers: Set<String> = []

    /// Slash commands announced by the ACP agent via `available_commands_update`.
    var availableCommands: (commands: [[String: Any]], profileID: String)? {
        commandsLock.withLock { storedCommands }
    }

    private let persistKey: String
    private let settings = AppSettings.shared
    private let queue = DispatchQueue(label: "cantrip.acp-backend", qos: .userInitiated)
    private let terminalQueue = DispatchQueue(label: "cantrip.acp-backend.terminal", qos: .userInitiated)
    private let lock = NSLock()
    private let commandsLock = NSLock()

    private var storedGuardrail: CantripHomeGuardrail?
    private var storedGuardrailLabel = "Cantrip Home"
    private var storedChildPolicy: CopilotBackend.ChildPolicy?
    private var storedCommands: (commands: [[String: Any]], profileID: String)?

    private var client: ACPClient?
    private var launchSignature: String?
    private var askpass: RemoteAskpass?
    private var activeSandboxProfile: MaterializedSandboxProfile?
    private var supportsLoadSession = false
    private var supportsImagePrompt = false

    /// Thread-safe read-only snapshot of the active ACP session ID (for diagnostics and tests).
    var currentSessionID: String? { queue.sync { sessionID } }

    private var sessionID: String? {
        didSet {
            if persistsSession {
                if let sessionID {
                    UserDefaults.standard.set(sessionID, forKey: persistKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: persistKey)
                }
            }
        }
    }
    private var loadedSessionID: String?
    private var sentInitialGuidanceForSession: String?
    private var folderKey: String { persistKey + ".folder" }
    private var profileKey: String { persistKey + ".profile" }
    private var seenTurnsKey: String { persistKey + ".seenTurns" }
    private var pendingSeenTurns: Int?

    // Turn state (confined to `queue` / `lock`).
    private var generation = 0
    private var currentOnEvent: ((BackendEvent) -> Void)?
    private var finished = true
    private var promptInFlight = false
    private var promptRequestID: Int?
    private var suppressUpdates = false
    private var drainTimer: DispatchSourceTimer?
    private var queuedPrompt: (request: BackendRequest, workdir: String, gen: Int)?
    private var activities: [String: ToolActivity] = [:]
    private var pendingInputs: [UUID: BackendInputRequest] = [:]
    private var approvedScopes: Set<String> = []
    private var activeWorkdir = NSHomeDirectory()
    private var activeProfileID = ""

    // Host-managed ACP terminals (`terminal/create`, `output`, `wait_for_exit`, `kill`, `release`).
    // Each terminal is spawned via `posix_spawn` in its own process group (`pgid == pid`) so
    // `kill` / `release` / cancel cleanly terminates background descendants with SIGTERM -> SIGKILL escalation.
    private final class ManagedTerminal: @unchecked Sendable {
        static let maxWaiters = 32

        let id: String
        let pid: pid_t
        let pipe: Pipe
        let outputLimit: Int
        let sandboxProfile: MaterializedSandboxProfile?
        let queue: DispatchQueue
        let lock = NSLock()
        var readSource: DispatchSourceRead?
        var exitSource: DispatchSourceProcess?
        var killTimer: DispatchSourceTimer?
        var output = Data()
        var truncated = false
        var exitCode: Int32?
        var exitSignal: String?
        var exited = false
        var waiters: [(Int32?, String?) -> Void] = []

        init(
            id: String,
            pid: pid_t,
            pipe: Pipe,
            outputLimit: Int,
            sandboxProfile: MaterializedSandboxProfile?,
            queue: DispatchQueue
        ) {
            self.id = id
            self.pid = pid
            self.pipe = pipe
            self.outputLimit = max(4_096, min(outputLimit, 2 * 1_048_576))
            self.sandboxProfile = sandboxProfile
            self.queue = queue
        }

        func snapshot() -> (output: String, truncated: Bool, exited: Bool, code: Int32?, signal: String?) {
            lock.withLock {
                (String(decoding: output, as: UTF8.self), truncated, exited, exitCode, exitSignal)
            }
        }

        func markExited(code: Int32?, signal: String?) {
            let (readSrc, exitSrc, timer, pending) = lock.withLock {
                () -> (DispatchSourceRead?, DispatchSourceProcess?, DispatchSourceTimer?, [(Int32?, String?) -> Void]) in
                guard !exited else { return (nil, nil, nil, []) }
                exited = true
                exitCode = code
                exitSignal = signal
                let r = readSource; readSource = nil
                let e = exitSource; exitSource = nil
                let t = killTimer; killTimer = nil
                let w = waiters; waiters.removeAll()
                return (r, e, t, w)
            }
            readSrc?.cancel()
            exitSrc?.cancel()
            timer?.cancel()
            sandboxProfile?.cleanup()
            for waiter in pending { waiter(code, signal) }
        }

        func terminate(failWaiters: Bool = false) {
            let (alreadyExited, readSrc, pending) = lock.withLock {
                () -> (Bool, DispatchSourceRead?, [(Int32?, String?) -> Void]) in
                let r = failWaiters ? readSource : nil
                if failWaiters { readSource = nil }
                let w: [(Int32?, String?) -> Void]
                if failWaiters && !exited {
                    exited = true
                    exitCode = nil
                    exitSignal = "SIGTERM"
                    w = waiters
                    waiters.removeAll()
                } else {
                    w = []
                }
                return (exited && !failWaiters, r, w)
            }
            readSrc?.cancel()
            for waiter in pending { waiter(nil, "SIGTERM") }
            guard !alreadyExited else {
                sandboxProfile?.cleanup()
                return
            }
            // Terminate the entire process group (child + any background descendants).
            _ = Darwin.kill(-pid, SIGTERM)
            _ = Darwin.kill(pid, SIGTERM)

            // Retain `self` strongly until the escalation timer fires & cancels itself so
            // `terminal/release` (which removes `self` from `terminals`) never drops SIGKILL escalation.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 0.5)
            timer.setEventHandler { [self] in
                let shouldKill = self.lock.withLock { () -> Bool in
                    let t = self.killTimer
                    self.killTimer = nil
                    t?.cancel()
                    return Darwin.kill(-self.pid, 0) == 0 || Darwin.kill(self.pid, 0) == 0
                }
                if shouldKill {
                    _ = Darwin.kill(-self.pid, SIGKILL)
                    _ = Darwin.kill(self.pid, SIGKILL)
                }
                var status: Int32 = 0
                _ = Darwin.waitpid(self.pid, &status, WNOHANG)
                self.markExited(code: nil, signal: "SIGKILL")
            }
            lock.withLock {
                killTimer?.cancel()
                killTimer = timer
            }
            timer.resume()
        }
    }

    private var terminals: [String: ManagedTerminal] = [:]

    init(
        persistKey: String = "acpSessionID",
        readOnly: Bool = false,
        modelOverride: String? = nil,
        effortOverride: String? = nil,
        persistsSession: Bool = true
    ) {
        self.persistKey = persistKey
        self.readOnly = readOnly
        self.modelOverride = modelOverride
        self.effortOverride = effortOverride
        self.persistsSession = persistsSession
        self.sessionID = persistsSession ? UserDefaults.standard.string(forKey: persistKey) : nil
    }

    deinit {
        releaseAllTerminals()
        client?.terminate(graceSeconds: 0.2)
        askpass?.stop()
        activeSandboxProfile?.cleanup()
    }

    /// Resolves the ACP profile for this tab (`profileOverride` -> per-tab `modelOverride` -> Mac default -> first effective).
    func resolvedProfile() -> ACPAgentProfile? {
        if let profileOverride { return profileOverride }
        let selected = modelOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        return profileStore.profile(
            id: (selected?.isEmpty == false) ? selected : nil,
            defaultID: settings.acpDefaultProfileID
        )
    }

    // MARK: - Backend Conformance

    func send(
        _ request: BackendRequest,
        workdir: String,
        onEvent: @escaping (BackendEvent) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.approvedScopes.removeAll()
            self.activities.removeAll()
            self.lock.withLock {
                self.currentOnEvent = onEvent
                self.finished = false
            }
            let gen = self.generation
            Task { await self.runTurn(request, workdir: workdir, generation: gen) }
        }
    }

    func cancel() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelPendingInputs()
            self.releaseAllTerminals()
            self.generation += 1
            if self.promptInFlight, let sid = self.sessionID {
                self.client?.notify("session/cancel", params: ["sessionId": sid])
            }
            self.promptInFlight = false
            self.promptRequestID = nil
            self.suppressUpdates = false
            self.drainTimer?.cancel()
            self.drainTimer = nil
            self.queuedPrompt = nil
            self.finish(nil)
        }
    }

    func interruptTurn() -> Bool {
        var interrupted = false
        queue.sync {
            guard promptInFlight, let sid = sessionID else { return }
            cancelPendingInputs()
            client?.notify("session/cancel", params: ["sessionId": sid])
            generation += 1
            let gen = generation
            promptInFlight = false
            suppressUpdates = true
            if let pid = promptRequestID {
                client?.reroutePending(id: pid) { [weak self] _ in
                    self?.queue.async { self?.drainComplete(for: gen) }
                }
            }
            promptRequestID = nil
            drainTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 10)
            timer.setEventHandler { [weak self] in
                guard let self, self.suppressUpdates else { return }
                self.drainComplete(for: gen)
            }
            drainTimer = timer
            timer.resume()
            finish(nil)
            interrupted = true
        }
        return interrupted
    }

    /// ACP v1 has no message into a running prompt and no per-call usage, so both use the
    /// contract's fallbacks: the checkpoint request goes out in the next tool result Cantrip
    /// returns to the agent (the output of a terminal the host runs for it, or a tool of
    /// Cantrip's MCP relay), and the context size is estimated. A reset drops the session; the
    /// next prompt opens a new one. Read-only seats are left out.
    var turnCapabilities: BackendTurnCapabilities {
        readOnly ? .unsupported
                 : BackendTurnCapabilities(noteDelivery: .toolResult, contextUsage: .estimated, sessionReset: .native, backgroundWork: .none)
    }

    func reset() {
        queue.sync {
            cancelPendingInputs()
            releaseAllTerminals()
            generation += 1
            promptInFlight = false
            promptRequestID = nil
            suppressUpdates = false
            drainTimer?.cancel()
            drainTimer = nil
            queuedPrompt = nil
            sessionID = nil
            loadedSessionID = nil
            sentInitialGuidanceForSession = nil
            pendingSeenTurns = nil
            approvedScopes.removeAll()
            stopClientLocked()
            finish(nil)
        }
        if persistsSession {
            UserDefaults.standard.removeObject(forKey: folderKey)
            UserDefaults.standard.removeObject(forKey: profileKey)
            UserDefaults.standard.removeObject(forKey: seenTurnsKey)
        }
    }

    func terminateProcessForShutdown(graceSeconds: TimeInterval = 0.5) {
        queue.sync {
            cancelPendingInputs()
            releaseAllTerminals()
            generation += 1
            promptInFlight = false
            promptRequestID = nil
            suppressUpdates = false
            drainTimer?.cancel()
            drainTimer = nil
            queuedPrompt = nil
            pendingSeenTurns = nil
            lock.withLock {
                finished = true
                currentOnEvent = nil
            }
            activities.removeAll()
            stopClientLocked(graceSeconds: graceSeconds)
        }
    }

    private func drainComplete(for gen: Int) {
        guard generation == gen else { return }
        suppressUpdates = false
        drainTimer?.cancel()
        drainTimer = nil
        guard let queued = queuedPrompt else { return }
        queuedPrompt = nil
        if generation == queued.gen {
            Task { await self.runTurn(queued.request, workdir: queued.workdir, generation: queued.gen) }
        }
    }

    // MARK: - Turn Lifecycle

    private func runTurn(_ request: BackendRequest, workdir: String, generation gen: Int) async {
        guard let profile = resolvedProfile() else {
            finish(failure: "No ACP agent profile is configured. Add one in Settings › Models › ACP Agents.")
            return
        }
        guard let executable = ACPAgentProfileStore.resolveExecutable(profile.executable) else {
            finish(failure: "ACP agent “\(profile.name)” executable not found at “\(profile.executable)”. Check Settings › Models › ACP Agents.")
            return
        }

        let effectiveDir: String
        if let overrideDir = profile.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideDir.isEmpty {
            let expanded = (overrideDir as NSString).expandingTildeInPath
            do {
                effectiveDir = try WorkspaceSandbox.validatedWorkspaceRoot(expanded)
            } catch {
                queue.sync {
                    if self.generation == gen {
                        self.finish(failure: "ACP profile working directory rejected: \(error.localizedDescription)", otherwise: .denied)
                    }
                }
                return
            }
        } else {
            effectiveDir = workdir
        }

        let isStillActive: Bool = queue.sync {
            guard self.generation == gen else { return false }
            self.activeWorkdir = effectiveDir
            self.activeProfileID = profile.id
            if self.suppressUpdates {
                self.queuedPrompt = (request, workdir, gen)
                return false
            }
            return true
        }
        guard isStillActive else { return }

        emit(.status("Connecting to \(profile.name)"))
        do {
            let activeClient = try await ensureClient(profile: profile, executable: executable, workdir: effectiveDir)
            guard queue.sync(execute: { self.generation == gen }) else { return }
            let sid = try await ensureSession(client: activeClient, profile: profile, workdir: effectiveDir)
            guard queue.sync(execute: { self.generation == gen }) else { return }

            let promptText = buildPromptText(request: request, sessionID: sid, workdir: effectiveDir)
            let promptBlocks: [[String: Any]] = [["type": "text", "text": promptText]]
            emit(.status("Thinking…"))

            let reqID: Int? = queue.sync {
                guard self.generation == gen else { return nil }
                self.promptInFlight = true
                return activeClient.request(
                    "session/prompt",
                    params: [
                        "sessionId": sid,
                        "prompt": promptBlocks,
                    ],
                    timeout: 1_200
                ) { [weak self] result in
                    self?.queue.async {
                        self?.handlePromptCompletion(result, generation: gen)
                    }
                }
            }
            queue.sync {
                if self.generation == gen {
                    self.promptRequestID = reqID
                }
            }
        } catch {
            queue.sync {
                guard self.generation == gen else { return }
                self.finish(failure: "\(profile.name) (ACP): \(error.localizedDescription)")
            }
        }
    }

    private func handlePromptCompletion(_ result: Result<[String: Any], Error>, generation gen: Int) {
        guard generation == gen else { return }
        promptInFlight = false
        promptRequestID = nil
        switch result {
        case .failure(let error):
            finish(failure: "ACP prompt failed: \(error.localizedDescription)", otherwise: .unknown)
        case .success(let payload):
            if let usage = payload["usage"] as? [String: Any] {
                emitUsage(usage)
            }
            if let reason = payload["stopReason"] as? String {
                let normal: Set<String> = ["end_turn", "completed", "endturn", "cancelled"]
                if !normal.contains(reason.lowercased()) {
                    emit(.status("Stopped: \(reason)"))
                }
            }
            if persistsSession, let seen = pendingSeenTurns {
                UserDefaults.standard.set(seen, forKey: seenTurnsKey)
            }
            pendingSeenTurns = nil
            finish(.finished(acpStopReason: payload["stopReason"] as? String))
        }
    }

    // MARK: - Subprocess Launch, Sandbox & Handshake

    private func ensureClient(profile: ACPAgentProfile, executable: String, workdir: String) async throws -> ACPClient {
        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        if sandboxMode.isActive {
            try WorkspaceSandbox.validateLaunch(mode: sandboxMode, backend: .acp, workdir: workdir)
        }
        let envProfile = EnvironmentProfiles.resolved(for: workdir)
        let envDigest = ACPAgentProfileStore.environmentDigest(profile.environment)
        let signature = "\(profile.id)|\(executable)|\(profile.arguments.joined(separator: "\u{1F}"))|\(envDigest)|\(workdir)|\(readOnly)|\(sandboxMode.rawValue)|\(tabID?.uuidString ?? "")|\(envProfile?.fingerprint ?? "")"

        if let existing = queue.sync(execute: { () -> ACPClient? in
            if let c = self.client, c.isRunning, self.launchSignature == signature { return c }
            return nil
        }) {
            return existing
        }

        queue.sync { self.stopClientLocked() }

        var childEnv = ACPAgentProfileStore.buildChildEnvironment(
            profile: profile,
            workdir: workdir,
            tabID: tabID
        )

        let launchURL: URL
        let launchArgs: [String]
        let launchDir: URL
        var newSandboxProfile: MaterializedSandboxProfile?

        if sandboxMode.isActive {
            let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: executable,
                arguments: profile.arguments,
                baseEnvironment: childEnv,
                workspace: workdir,
                mode: sandboxMode,
                tabID: tabID,
                backend: .acp
            )
            launchURL = wrapped.executableURL
            launchArgs = wrapped.arguments
            childEnv = wrapped.environment
            launchDir = URL(fileURLWithPath: wrapped.materializedProfile.profile.workspaceRealPath)
            newSandboxProfile = wrapped.materializedProfile
            WorkspaceSandboxRuntimeRegistry.shared.markVerified(
                tabID: tabID,
                mode: sandboxMode,
                profileDigest: wrapped.materializedProfile.profile.sha256
            )
        } else {
            launchURL = URL(fileURLWithPath: executable)
            launchArgs = profile.arguments
            launchDir = URL(fileURLWithPath: workdir)
        }

        let newClient = ACPClient(
            executableURL: launchURL,
            arguments: launchArgs,
            environment: childEnv,
            directory: launchDir,
            label: profile.id.replacingOccurrences(of: ":", with: "-")
        )

        var newAskpass: RemoteAskpass?
        if !readOnly {
            if let broker = try? RemoteAskpass(process: newClient.process, onRequest: { [weak self] req in
                self?.emit(.inputRequired(req))
            }) {
                var merged = newClient.process.environment ?? childEnv
                merged.merge(broker.environment) { _, new in new }
                newClient.process.environment = merged
                newAskpass = broker
            }
        }

        newClient.onNotification = { [weak self] method, params in
            self?.queue.async { self?.handleNotification(method, params) }
        }
        newClient.onServerRequest = { [weak self, weak newClient] id, method, params in
            self?.queue.async {
                guard let self, let active = newClient, self.client === active else { return }
                self.handleServerRequest(id: id, method: method, params: params, on: active)
            }
        }
        newClient.onExit = { [weak self, weak newClient] status, tail in
            self?.queue.async {
                guard let self, let exiting = newClient, self.client === exiting else { return }
                self.client = nil
                self.loadedSessionID = nil
                self.launchSignature = nil
                self.promptInFlight = false
                self.promptRequestID = nil
                self.releaseAllTerminals()
                Log.write("acp(\(profile.name)): subprocess exited (\(status))")
                let detail = tail.isEmpty
                    ? "\(profile.name) stopped unexpectedly (status \(status))."
                    : "\(profile.name) stopped (status \(status)): \(String(tail.suffix(400)))"
                self.finish(failure: detail)
            }
        }

        do {
            try newClient.start()
        } catch {
            newAskpass?.stop()
            newSandboxProfile?.cleanup()
            throw error
        }

        // Perform ACP `initialize` capability negotiation.
        let initParams: [String: Any] = [
            "protocolVersion": 1,
            "clientCapabilities": [
                "fs": [
                    "readTextFile": true,
                    "writeTextFile": !readOnly,
                ],
                "terminal": !readOnly,
            ],
            "clientInfo": [
                "name": "Cantrip",
                "version": "1.0",
            ],
        ]
        do {
            let initResult = try await newClient.request("initialize", params: initParams, timeout: 30)
            let caps = initResult["agentCapabilities"] as? [String: Any] ?? [:]
            let loadCap = (caps["loadSession"] as? Bool) == true
            let imgCap = ((caps["promptCapabilities"] as? [String: Any])?["image"] as? Bool) == true
            queue.sync {
                self.activeSandboxProfile?.cleanup()
                self.activeSandboxProfile = newSandboxProfile
                self.askpass?.stop()
                self.askpass = newAskpass
                self.client = newClient
                self.launchSignature = signature
                self.loadedSessionID = nil
                self.supportsLoadSession = loadCap
                self.supportsImagePrompt = imgCap
            }
            Log.write("acp(\(profile.name)): initialized (loadSession=\(loadCap), image=\(imgCap))")
            return newClient
        } catch {
            newClient.terminate(graceSeconds: 0.5)
            newAskpass?.stop()
            newSandboxProfile?.cleanup()
            throw error
        }
    }

    private func ensureSession(client: ACPClient, profile: ACPAgentProfile, workdir: String) async throws -> String {
        let state = queue.sync { (sessionID, loadedSessionID, supportsLoadSession) }
        if let loaded = state.1, loaded == state.0 {
            let savedFolder = persistsSession ? UserDefaults.standard.string(forKey: folderKey) : nil
            let savedProfile = persistsSession ? UserDefaults.standard.string(forKey: profileKey) : nil
            if (savedFolder == nil || savedFolder == workdir) && (savedProfile == nil || savedProfile == profile.id) {
                return loaded
            }
        }

        let savedFolder = persistsSession ? UserDefaults.standard.string(forKey: folderKey) : nil
        let savedProfile = persistsSession ? UserDefaults.standard.string(forKey: profileKey) : nil
        if let saved = state.0,
           state.2,
           (savedFolder == nil || savedFolder == workdir),
           (savedProfile == nil || savedProfile == profile.id) {
            do {
                _ = try await client.request(
                    "session/load",
                    params: [
                        "sessionId": saved,
                        "cwd": workdir,
                        "mcpServers": [] as [Any],
                    ],
                    timeout: 30
                )
                queue.sync {
                    self.loadedSessionID = saved
                    self.sentInitialGuidanceForSession = saved
                }
                Log.write("acp(\(profile.name)): resumed session \(saved.prefix(12))")
                return saved
            } catch {
                Log.write("acp(\(profile.name)): session/load failed (\(error.localizedDescription)); opening new session")
                queue.sync {
                    self.sessionID = nil
                    self.loadedSessionID = nil
                }
                if persistsSession {
                    UserDefaults.standard.removeObject(forKey: seenTurnsKey)
                }
            }
        }

        let result = try await client.request(
            "session/new",
            params: [
                "cwd": workdir,
                "mcpServers": [] as [Any],
            ],
            timeout: 30
        )
        guard let newID = result["sessionId"] as? String, !newID.isEmpty else {
            throw ACPClient.Failure(message: "ACP agent did not return a sessionId from session/new.")
        }
        queue.sync {
            self.sessionID = newID
            self.loadedSessionID = newID
            self.sentInitialGuidanceForSession = nil
        }
        if persistsSession {
            UserDefaults.standard.set(workdir, forKey: folderKey)
            UserDefaults.standard.set(profile.id, forKey: profileKey)
            UserDefaults.standard.removeObject(forKey: seenTurnsKey)
        }
        Log.write("acp(\(profile.name)): started session \(newID.prefix(12)) (cwd \(workdir))")
        return newID
    }

    /// Composes prompt text with missed earlier turns (mid-chat backend switching / fresh session)
    /// and first-turn Cantrip system guidance (`ReplyVisibility`, cards, Home protocol, folder rules).
    private func buildPromptText(request: BackendRequest, sessionID: String, workdir: String) -> String {
        let turns = request.previousTurns
        let seen = persistsSession ? (UserDefaults.standard.object(forKey: seenTurnsKey) as? Int) : nil
        let missed: ArraySlice<ConversationTurn> = seen.map { $0 <= turns.count ? turns.dropFirst($0) : [] } ?? turns[...]
        pendingSeenTurns = turns.count + 1

        var prompt = request.prompt
        if !missed.isEmpty {
            Log.write("acp: carrying \(missed.count) earlier turn(s) into session \(sessionID.prefix(8))")
            prompt = ConversationContextBuilder.composePrompt(
                currentPrompt: prompt,
                query: request.userMessage,
                turns: Array(missed), compactReplay: request.compactReplay
            )
        }

        emit(.context(BackendContextUsage(replayCharacters: max(0, prompt.count - request.prompt.count))))
        let needsGuidance = queue.sync { () -> Bool in
            guard sentInitialGuidanceForSession != sessionID else { return false }
            sentInitialGuidanceForSession = sessionID
            return true
        }
        if needsGuidance {
            let guidance = systemGuidance(workdir: workdir)
            if !guidance.isEmpty {
                prompt = "[Cantrip Session Instructions]\n\(guidance)\n\n[User Request]\n\(prompt)"
            }
        }
        return prompt
    }

    private func systemGuidance(workdir: String) -> String {
        var parts = [
            RemoteGeneratedImages.agentGuidance(sessionFilesFolder: false),
            ReplyVisibility.guidance,
            CardComposer.richCardGuidance(command: TabInsight.command),
        ]
        if !readOnly {
            parts.append(SimulatorPool.agentGuidance(command: TabInsight.command))
            parts.append(HomeUpcoming.agentGuidance(command: TabInsight.command))
        }
        if let homeProtocol { parts.append(homeProtocol) }
        if !SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID),
           let rules = FolderInstructions().guidance(for: workdir) {
            parts.append(rules)
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Streaming Notifications (`session/update`)

    private func handleNotification(_ method: String, _ params: [String: Any]) {
        guard method == "session/update" else { return }
        let update = params["update"] as? [String: Any] ?? params
        let kind = update["sessionUpdate"] as? String ?? ""

        if kind == "available_commands_update" {
            let commands = update["availableCommands"] as? [[String: Any]] ?? []
            let pid = activeProfileID
            commandsLock.withLock { storedCommands = (commands, pid) }
            return
        }
        guard !suppressUpdates else { return }

        switch kind {
        case "agent_message_chunk":
            if let text = Self.extractText(update["content"]), !text.isEmpty {
                emit(.textDelta(text))
            }
        case "agent_thought_chunk":
            if let text = Self.extractText(update["content"]), !text.isEmpty {
                emit(.thinkingDelta(text))
            }
        case "tool_call":
            let id = update["toolCallId"] as? String ?? UUID().uuidString
            let toolKind = update["kind"] as? String ?? "tool"
            var activity = ToolActivityFactory.start(
                id: id,
                toolName: toolKind,
                arguments: update["rawInput"],
                intentionSummary: update["title"] as? String
            )
            applyToolUpdateFields(update, to: &activity)
            activities[id] = activity
            emit(.activity(activity))
        case "tool_call_update":
            guard let id = update["toolCallId"] as? String else { return }
            var activity = activities[id] ?? ToolActivityFactory.start(
                id: id,
                toolName: update["kind"] as? String ?? "tool",
                arguments: update["rawInput"],
                intentionSummary: update["title"] as? String
            )
            applyToolUpdateFields(update, to: &activity)
            activities[id] = activity
            emit(.activity(activity))
        case "plan":
            emit(.heartbeat)
            if let entries = update["entries"] as? [[String: Any]],
               let active = entries.first(where: { ($0["status"] as? String) == "in_progress" }) ?? entries.first,
               let content = active["content"] as? String, !content.isEmpty {
                emit(.status(String(content.prefix(80))))
            }
        case "usage":
            emitUsage(update)
        default:
            break
        }
    }

    private func applyToolUpdateFields(_ update: [String: Any], to activity: inout ToolActivity) {
        if let title = update["title"] as? String, !title.isEmpty {
            activity.title = title
        }
        if let status = update["status"] as? String {
            switch status.lowercased() {
            case "completed", "succeeded":
                activity.state = .succeeded
                activity.finishedAt = activity.finishedAt ?? Date()
            case "failed", "error":
                activity.state = .failed
                activity.finishedAt = activity.finishedAt ?? Date()
            case "cancelled", "canceled":
                activity.state = .cancelled
                activity.finishedAt = activity.finishedAt ?? Date()
            case "in_progress", "pending", "running":
                activity.state = .running
            default:
                break
            }
        }
        if let contentList = update["content"] as? [[String: Any]] {
            var textPieces: [String] = []
            for block in contentList {
                let blockType = (block["type"] as? String ?? "").lowercased()
                if blockType == "diff", let path = block["path"] as? String {
                    let oldText = block["oldText"] as? String ?? ""
                    let newText = block["newText"] as? String ?? ""
                    let diff = Self.unifiedDiff(path: path, oldText: oldText, newText: newText)
                    let changeID = "\(activity.id):\(path)"
                    let change = ToolFileChange(id: changeID, path: path, diff: diff)
                    if let idx = activity.fileChanges.firstIndex(where: { $0.id == changeID }) {
                        activity.fileChanges[idx] = change
                    } else {
                        activity.fileChanges.append(change)
                    }
                } else if blockType == "terminal", let tid = block["terminalId"] as? String,
                          let term = lock.withLock({ terminals[tid] }) {
                    let snap = term.snapshot()
                    if !snap.output.isEmpty { textPieces.append(snap.output) }
                } else if let text = Self.extractText(block["content"] ?? block), !text.isEmpty {
                    textPieces.append(text)
                }
            }
            if !textPieces.isEmpty {
                let joined = textPieces.joined(separator: "\n")
                activity.output = ToolActivityFactory.detailText(joined)
                if joined.count > 4_000 { activity.outputTail = String(joined.suffix(1_200)) }
                if let step = BuildStep.latest(in: joined) { activity.buildStep = step }
                if let q = BuildQueueState.latest(in: joined) { activity.buildQueue = q }
                let tr = TransferProgress.latest(in: joined)
                if TransferProgress.moves(activity.transfer, to: tr) { activity.transfer = tr }
            }
        } else if let rawOut = update["rawOutput"] {
            if let s = rawOut as? String, !s.isEmpty {
                activity.output = ToolActivityFactory.detailText(s)
            } else if let data = try? JSONSerialization.data(withJSONObject: rawOut, options: [.sortedKeys]),
                      let s = String(data: data, encoding: .utf8), !s.isEmpty {
                activity.output = ToolActivityFactory.detailText(s)
            }
        }
    }

    private func emitUsage(_ usage: [String: Any]) {
        func int(_ keys: [String]) -> Int {
            for k in keys {
                if let n = usage[k] as? NSNumber { return n.intValue }
            }
            return 0
        }
        let input = int(["inputTokens", "input_tokens", "promptTokens"])
        let output = int(["outputTokens", "output_tokens", "completionTokens"])
        let cached = int(["cachedReadTokens", "cachedInputTokens", "cached_input_tokens"])
        let limit = int(["contextWindow", "context_window", "maxTokens"])
        guard input > 0 || output > 0 else { return }
        emit(.usage(BackendUsage(
            backend: BackendKind.acp.rawValue,
            costUSD: 0,
            inputTokens: input,
            outputTokens: output,
            cachedInputTokens: cached,
            modelCalls: 1,
            reportsInput: ["inputTokens", "input_tokens", "promptTokens"].contains { usage[$0] is NSNumber },
            reportsOutput: ["outputTokens", "output_tokens", "completionTokens"].contains { usage[$0] is NSNumber },
            reportsCached: ["cachedReadTokens", "cachedInputTokens", "cached_input_tokens"].contains { usage[$0] is NSNumber }
        )))
        if limit > 0 {
            emit(.context(BackendContextUsage(tokens: input + output, limit: limit)))
        }
    }

    // MARK: - Server Requests (`session/request_permission`, `fs/*`, `terminal/*`)

    private func handleServerRequest(id: Any, method: String, params: [String: Any], on client: ACPClient) {
        switch method {
        case "session/request_permission":
            handlePermissionRequest(id: id, params: params, on: client)
        case "fs/read_text_file":
            handleReadTextFile(id: id, params: params, on: client)
        case "fs/write_text_file":
            handleWriteTextFile(id: id, params: params, on: client)
        case "terminal/create":
            handleTerminalCreate(id: id, params: params, on: client)
        case "terminal/output":
            handleTerminalOutput(id: id, params: params, on: client)
        case "terminal/wait_for_exit":
            handleTerminalWaitForExit(id: id, params: params, on: client)
        case "terminal/kill":
            handleTerminalKill(id: id, params: params, on: client)
        case "terminal/release":
            handleTerminalRelease(id: id, params: params, on: client)
        default:
            client.respondError(id: id, code: -32601, message: "Cantrip does not implement \(method).")
        }
    }

    // MARK: - Permission Gating (Fail-Closed)

    private func evaluateAction(_ action: CantripHomeActionRequest) -> AgentPolicyOutcome {
        if readOnly {
            if action.kind == .read { return .allow(by: "council-policy") }
            return .deny(reason: "Read-only council seat cannot perform \(action.kind.rawValue).", by: "council-policy")
        }
        let hookCtx = CantripHookContext(
            tabID: tabID,
            workdir: activeWorkdir,
            backend: BackendKind.acp.rawValue,
            tabKind: childPolicy != nil ? "child" : (guardrail != nil ? "home" : "regular")
        )
        let eval = AgentPolicyGate.decideWithHooks(
            action,
            guardrail: guardrail,
            approval: CantripHomeApproval.chosen(for: .acp, settings: settings),
            label: guardrailLabel,
            workdir: activeWorkdir,
            policy: policyOverride,
            privacy: PrivacyRunRestrictions.restriction(for: self),
            agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
            consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID),
            hookContext: hookCtx
        )
        if let rewritten = eval.updatedCommand, !rewritten.isEmpty, rewritten != action.command {
            return .deny(
                reason: "A Cantrip hook requires rewriting this command before running. Re-run with: \(rewritten)",
                by: "Cantrip hook (modifyInput)"
            )
        }
        return eval.outcome
    }

    /// Evaluates child-tab resource policy asynchronously first (if applicable), then runs `body`.
    private func checkChildPolicyThen(
        _ action: CantripHomeActionRequest,
        onDeny: @escaping (String) -> Void,
        onProceed: @escaping () -> Void
    ) {
        if action.kind == .shell, !readOnly, let childPolicy {
            childPolicy(action, { [weak self] verdict in
                self?.queue.async {
                    switch verdict {
                    case .proceed: onProceed()
                    case .deny(let reason): onDeny(reason)
                    }
                }
            }, { [weak self] status in
                self?.emit(.status(status))
            })
            return
        }
        onProceed()
    }

    private func handlePermissionRequest(id: Any, params: [String: Any], on client: ACPClient) {
        let options = params["options"] as? [[String: Any]] ?? []
        let toolCall = params["toolCall"] as? [String: Any] ?? [:]
        let title = toolCall["title"] as? String ?? "ACP tool action"
        let action = CantripHomeActionRequest(acpTool: toolCall)

        func reply(_ approved: Bool, decidedBy: String) {
            // Never auto-grant `allow_always` — always prefer `allow_once` on approval,
            // and fail closed (`cancelled`) if no matching option was offered.
            let targetKinds = approved ? ["allow_once"] : ["reject_once", "reject_always"]
            let chosenID = targetKinds.lazy.compactMap { kind in
                options.first { ($0["kind"] as? String) == kind }?["optionId"] as? String
            }.first
            let actuallyApproved = approved && chosenID != nil
            let outcome: [String: Any] = chosenID.map { ["outcome": "selected", "optionId": $0] }
                ?? ["outcome": "cancelled"]
            client.respond(id: id, result: ["outcome": outcome])
            emit(.approval(BackendApproval(
                tool: title,
                decision: actuallyApproved ? "approved" : "denied",
                decidedBy: decidedBy
            )))
        }

        guard !suppressUpdates, promptInFlight else {
            reply(false, decidedBy: "cancelled")
            return
        }

        checkChildPolicyThen(action, onDeny: { [weak self] reason in
            self?.emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: "Child tab rules")))
            reply(false, decidedBy: "Child tab rules")
        }) { [weak self] in
            guard let self else { return }
            let outcome = self.evaluateAction(action)
            switch outcome {
            case .deny(let reason, let by):
                Log.write("policy: denied ACP \(action.kind.rawValue): \(reason)")
                self.emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
                reply(false, decidedBy: by)
            case .ask(let askTitle, let detail, let scope, let source, _) where !self.approvedScopes.contains(scope):
                self.requestUserApproval(
                    title: askTitle,
                    detail: detail,
                    source: source,
                    scope: scope
                ) { approved in
                    reply(approved, decidedBy: approved ? "user" : "user-denied")
                }
            case .ask:
                reply(true, decidedBy: "user-scope")
            case .allow where outcome.explicitlyAllowed:
                reply(true, decidedBy: "agent-policy")
            case .allow where action.kind == .read:
                reply(true, decidedBy: "read-only-policy")
            case .allow, .prompt:
                if self.settings.allowActions && !self.readOnly {
                    reply(true, decidedBy: "action-policy")
                } else {
                    let detail = Self.formatActionDetail(toolCall: toolCall, fallback: title)
                    self.requestUserApproval(
                        title: "Allow \(title)?",
                        detail: detail,
                        source: "ACP Agent",
                        scope: nil
                    ) { approved in
                        reply(approved, decidedBy: approved ? "user" : "user-denied")
                    }
                }
            }
        }
    }

    private func requestUserApproval(
        title: String,
        detail: String,
        source: String,
        scope: String?,
        completion: @escaping (Bool) -> Void
    ) {
        let gen = generation
        let requestID = UUID()
        let req = BackendInputRequest(kind: .approval, source: source, title: title, detail: detail) { [weak self] response in
            self?.queue.async {
                guard let self else { return }
                self.pendingInputs.removeValue(forKey: requestID)
                guard self.generation == gen, self.promptInFlight else {
                    completion(false)
                    return
                }
                let ok = response.decision == .approve
                if ok, let scope { self.approvedScopes.insert(scope) }
                completion(ok)
            }
        }
        pendingInputs[requestID] = req
        emit(.inputRequired(req))
    }

    // MARK: - Host Filesystem Callbacks (`fs/read_text_file`, `fs/write_text_file`)

    private func resolveWorkspacePath(_ rawPath: String, requireContainment: Bool) -> (url: URL, canonicalWorkspace: String)? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        // Never allow host fs/* or terminal/* containment against a broad root such as / or ~.
        guard let wsReal = try? WorkspaceSandbox.validatedWorkspaceRoot(activeWorkdir) else { return nil }
        let wsURL = URL(fileURLWithPath: wsReal, isDirectory: true)
        let targetURL = trimmed.hasPrefix("/")
            ? URL(fileURLWithPath: trimmed).standardizedFileURL
            : wsURL.appendingPathComponent(trimmed).standardizedFileURL
        if requireContainment {
            let resolvedParent = (try? WorkspaceSandbox.canonicalRealPath(
                targetURL.deletingLastPathComponent().path, requireExisting: false
            )) ?? targetURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let resolvedTarget = (resolvedParent as NSString).appendingPathComponent(targetURL.lastPathComponent)
            let prefix = wsReal.hasSuffix("/") ? wsReal : wsReal + "/"
            guard resolvedTarget == wsReal || resolvedTarget.hasPrefix(prefix) else { return nil }
        }
        return (targetURL, wsReal)
    }

    /// Opens an existing workspace-contained directory with `O_DIRECTORY | O_NOFOLLOW` and verifies
    /// its kernel-resolved `F_GETPATH` remains strictly inside the validated workspace root.
    /// Rejects final-component symlinks (which `resolveWorkspacePath` alone would otherwise allow).
    private func openVerifiedWorkspaceDirectory(_ rawPath: String) -> (fd: Int32, canonicalPath: String)? {
        guard let resolved = resolveWorkspacePath(rawPath, requireContainment: true) else { return nil }
        let fd = open(resolved.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &pathBuf) == 0 else {
            Darwin.close(fd)
            return nil
        }
        let actual = String(cString: pathBuf)
        let prefix = resolved.canonicalWorkspace.hasSuffix("/")
            ? resolved.canonicalWorkspace
            : resolved.canonicalWorkspace + "/"
        guard actual == resolved.canonicalWorkspace || actual.hasPrefix(prefix) else {
            Darwin.close(fd)
            return nil
        }
        return (fd, actual)
    }

    private static func fdPathInsideWorkspace(_ fd: Int32, canonicalWorkspace: String) -> Bool {
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &pathBuf) == 0 else { return false }
        let actual = String(cString: pathBuf)
        let prefix = canonicalWorkspace.hasSuffix("/") ? canonicalWorkspace : canonicalWorkspace + "/"
        return actual == canonicalWorkspace || actual.hasPrefix(prefix)
    }

    private func handleReadTextFile(id: Any, params: [String: Any], on client: ACPClient) {
        guard let rawPath = params["path"] as? String else {
            client.respondError(id: id, code: -32602, message: "Missing path parameter.")
            return
        }
        guard let resolved = resolveWorkspacePath(rawPath, requireContainment: true) else {
            client.respondError(id: id, code: -32003, message: "Read blocked: path is outside the allowed workspace.")
            return
        }
        let action = CantripHomeActionRequest(kind: .read, paths: [resolved.url.path], tool: "fs/read_text_file", readOnly: true)
        switch evaluateAction(action) {
        case .deny(let reason, let by):
            emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
            client.respondError(id: id, code: -32003, message: reason)
            return
        case .ask(let title, let detail, let scope, let source, _) where !approvedScopes.contains(scope):
            requestUserApproval(title: title, detail: detail, source: source, scope: scope) { [weak self] approved in
                guard approved else {
                    client.respondError(id: id, code: -32003, message: "Read denied by user.")
                    return
                }
                self?.performSafeRead(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, params: params, id: id, on: client)
            }
            return
        case .ask, .allow, .prompt:
            performSafeRead(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, params: params, id: id, on: client)
        }
    }

    private func performSafeRead(url: URL, canonicalWorkspace: String, params: [String: Any], id: Any, on client: ACPClient) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            client.respondError(id: id, code: -32002, message: "Could not open file (errno \(errno)).")
            return
        }
        defer { Darwin.close(fd) }
        guard Self.fdPathInsideWorkspace(fd, canonicalWorkspace: canonicalWorkspace) else {
            client.respondError(id: id, code: -32003, message: "Read blocked: resolved descriptor is outside the workspace.")
            return
        }
        var st = stat()
        let maxReadBytes = 2 * 1_048_576
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              Int(st.st_size) <= maxReadBytes else {
            client.respondError(id: id, code: -32002, message: "File is not a readable regular file within the 2 MiB cap.")
            return
        }
        let size = Int(st.st_size)
        var data = Data(count: size)
        if size > 0 {
            let readCount = data.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                var total = 0
                while total < size {
                    let n = Darwin.read(fd, base.advanced(by: total), size - total)
                    if n <= 0 { break }
                    total += n
                }
                return total
            }
            guard readCount == size else {
                client.respondError(id: id, code: -32002, message: "Failed reading file.")
                return
            }
        }
        var content = String(decoding: data, as: UTF8.self)
        if let startLine = (params["line"] as? NSNumber)?.intValue, startLine > 0 {
            let allLines = content.components(separatedBy: "\n")
            let zeroStart = min(allLines.count, max(0, startLine - 1))
            let limit = (params["limit"] as? NSNumber)?.intValue ?? allLines.count
            let end = min(allLines.count, zeroStart + max(0, limit))
            content = allLines[zeroStart..<end].joined(separator: "\n")
        }
        client.respond(id: id, result: ["content": content])
    }

    private func handleWriteTextFile(id: Any, params: [String: Any], on client: ACPClient) {
        guard !readOnly else {
            client.respondError(id: id, code: -32003, message: "Read-only council seat cannot write files.")
            return
        }
        guard let rawPath = params["path"] as? String, let content = params["content"] as? String else {
            client.respondError(id: id, code: -32602, message: "Missing path or content parameter.")
            return
        }
        guard let resolved = resolveWorkspacePath(rawPath, requireContainment: true) else {
            client.respondError(id: id, code: -32003, message: "Write blocked: path is outside the allowed workspace.")
            return
        }
        let action = CantripHomeActionRequest(kind: .write, paths: [resolved.url.path], tool: "fs/write_text_file", writesFiles: true)
        let outcome = evaluateAction(action)
        switch outcome {
        case .deny(let reason, let by):
            emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
            client.respondError(id: id, code: -32003, message: reason)
        case .ask(let title, let detail, let scope, let source, _) where !approvedScopes.contains(scope):
            requestUserApproval(title: title, detail: detail, source: source, scope: scope) { [weak self] approved in
                guard approved else {
                    client.respondError(id: id, code: -32003, message: "Write denied by user.")
                    return
                }
                self?.performSafeWrite(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, content: content, id: id, on: client)
            }
        case .ask:
            performSafeWrite(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, content: content, id: id, on: client)
        case .allow where outcome.explicitlyAllowed:
            performSafeWrite(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, content: content, id: id, on: client)
        case .allow, .prompt:
            if settings.allowActions && !readOnly {
                performSafeWrite(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, content: content, id: id, on: client)
            } else {
                requestUserApproval(
                    title: "Allow writing \(resolved.url.lastPathComponent)?",
                    detail: resolved.url.path,
                    source: "ACP Agent",
                    scope: nil
                ) { [weak self] approved in
                    guard approved else {
                        client.respondError(id: id, code: -32003, message: "Write denied by user.")
                        return
                    }
                    self?.performSafeWrite(url: resolved.url, canonicalWorkspace: resolved.canonicalWorkspace, content: content, id: id, on: client)
                }
            }
        }
    }

    private func performSafeWrite(url: URL, canonicalWorkspace: String, content: String, id: Any, on client: ACPClient) {
        let data = Data(content.utf8)
        guard data.count <= 8 * 1_048_576 else {
            client.respondError(id: id, code: -32002, message: "Write exceeds 8 MiB limit.")
            return
        }
        let parentURL = url.deletingLastPathComponent()
        let fileName = url.lastPathComponent
        guard let (dirFD, _) = try? StateDatabase.openVerifiedDirectoryFD(at: parentURL, createIfMissing: true) else {
            client.respondError(id: id, code: -32003, message: "Refused to write through symlink or unowned directory.")
            return
        }
        defer { Darwin.close(dirFD) }
        guard Self.fdPathInsideWorkspace(dirFD, canonicalWorkspace: canonicalWorkspace) else {
            client.respondError(id: id, code: -32003, message: "Write blocked: target directory resolved outside the workspace.")
            return
        }
        var dstStat = stat()
        if fstatat(dirFD, fileName, &dstStat, AT_SYMLINK_NOFOLLOW) == 0,
           (dstStat.st_mode & S_IFMT) == S_IFLNK {
            client.respondError(id: id, code: -32003, message: "Refused to overwrite symbolic link.")
            return
        }
        let tmpName = ".cantrip-acp-write-\(UUID().uuidString).tmp"
        let fd = openat(dirFD, tmpName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            client.respondError(id: id, code: -32002, message: "Could not create temp file (errno \(errno)).")
            return
        }
        var ok = true
        data.withUnsafeBytes { buf in
            if let base = buf.baseAddress, !buf.isEmpty {
                var written = 0
                while written < buf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), buf.count - written)
                    if n > 0 { written += n }
                    else if n < 0 && errno == EINTR { continue }
                    else { ok = false; break }
                }
            }
        }
        _ = fsync(fd)
        Darwin.close(fd)
        guard ok, renameat(dirFD, tmpName, dirFD, fileName) == 0 else {
            unlinkat(dirFD, tmpName, 0)
            client.respondError(id: id, code: -32002, message: "Failed committing file write.")
            return
        }
        client.respond(id: id, result: [:])
    }

    // MARK: - Host Terminal Callbacks (`terminal/*`, Non-Blocking + Policy/Sandbox-Gated)

    private func handleTerminalCreate(id: Any, params: [String: Any], on client: ACPClient) {
        guard !readOnly else {
            client.respondError(id: id, code: -32003, message: "Read-only council seat cannot run terminal commands.")
            return
        }
        guard let command = params["command"] as? String, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            client.respondError(id: id, code: -32602, message: "Missing command parameter.")
            return
        }
        let args = params["args"] as? [String] ?? []
        let requestedCwd = (params["cwd"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? activeWorkdir
        guard let verifiedCwd = openVerifiedWorkspaceDirectory(requestedCwd) else {
            client.respondError(id: id, code: -32003, message: "Terminal cwd is outside the allowed workspace or is a symlink.")
            return
        }
        Darwin.close(verifiedCwd.fd)

        // Validate agent-supplied terminal env keys BEFORE policy/approval — fail closed on any key
        // outside the safe display/locale allowlist (blocks BASH_ENV, NODE_OPTIONS, PYTHONPATH, PATH, etc.).
        var safeExtraEnv: [String: String] = [:]
        if let extraEnv = params["env"] as? [[String: Any]] {
            guard extraEnv.count <= 32 else {
                client.respondError(id: id, code: -32003, message: "Too many terminal environment variables (max 32).")
                return
            }
            for item in extraEnv {
                guard let name = item["name"] as? String,
                      let val = item["value"] as? String,
                      !val.unicodeScalars.contains(where: { $0 == "\0" }),
                      val.count <= 4_096 else {
                    client.respondError(id: id, code: -32602, message: "Invalid terminal environment entry.")
                    return
                }
                guard ACPAgentProfileStore.isSafeTerminalEnvKey(name) else {
                    client.respondError(id: id, code: -32003, message: "Terminal environment variable '\(name)' is not permitted.")
                    return
                }
                safeExtraEnv[name] = val
            }
        }

        let baseCommand = args.isEmpty ? command : ([command] + args).joined(separator: " ")
        let envPrefix = safeExtraEnv.keys.sorted().map { "\($0)=\(safeExtraEnv[$0] ?? "")" }.joined(separator: " ")
        let fullCommand = envPrefix.isEmpty ? baseCommand : "\(envPrefix) \(baseCommand)"
        let action = CantripHomeActionRequest(kind: .shell, command: fullCommand, cwd: verifiedCwd.canonicalPath)

        checkChildPolicyThen(action, onDeny: { [weak self] reason in
            self?.emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: "Child tab rules")))
            client.respondError(id: id, code: -32003, message: reason)
        }) { [weak self] in
            guard let self else { return }
            let outcome = self.evaluateAction(action)
            switch outcome {
            case .deny(let reason, let by):
                self.emit(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
                client.respondError(id: id, code: -32003, message: reason)
            case .ask(let title, let detail, let scope, let source, _) where !self.approvedScopes.contains(scope):
                self.requestUserApproval(title: title, detail: detail, source: source, scope: scope) { [weak self] approved in
                    guard approved else {
                        client.respondError(id: id, code: -32003, message: "Command denied by user.")
                        return
                    }
                    self?.spawnTerminal(command: command, args: args, cwd: verifiedCwd.canonicalPath, extraEnv: safeExtraEnv, params: params, id: id, on: client)
                }
            case .ask:
                self.spawnTerminal(command: command, args: args, cwd: verifiedCwd.canonicalPath, extraEnv: safeExtraEnv, params: params, id: id, on: client)
            case .allow where outcome.explicitlyAllowed:
                self.spawnTerminal(command: command, args: args, cwd: verifiedCwd.canonicalPath, extraEnv: safeExtraEnv, params: params, id: id, on: client)
            case .allow, .prompt:
                if self.settings.allowActions && !self.readOnly {
                    self.spawnTerminal(command: command, args: args, cwd: verifiedCwd.canonicalPath, extraEnv: safeExtraEnv, params: params, id: id, on: client)
                } else {
                    self.requestUserApproval(
                        title: "Run terminal command?",
                        detail: fullCommand,
                        source: "ACP Agent",
                        scope: nil
                    ) { [weak self] approved in
                        guard approved else {
                            client.respondError(id: id, code: -32003, message: "Command denied by user.")
                            return
                        }
                        self?.spawnTerminal(command: command, args: args, cwd: verifiedCwd.canonicalPath, extraEnv: safeExtraEnv, params: params, id: id, on: client)
                    }
                }
            }
        }
    }

    private func spawnTerminal(
        command: String,
        args: [String],
        cwd: String,
        extraEnv: [String: String],
        params: [String: Any],
        id: Any,
        on client: ACPClient
    ) {
        let activeCount = lock.withLock { terminals.count }
        guard activeCount < 16 else {
            client.respondError(id: id, code: -32000, message: "Too many active ACP terminals (max 16).")
            return
        }
        // Re-verify directory descriptor immediately prior to spawn with O_DIRECTORY | O_NOFOLLOW + F_GETPATH.
        guard let verifiedCwd = openVerifiedWorkspaceDirectory(cwd) else {
            client.respondError(id: id, code: -32003, message: "Terminal cwd is outside the allowed workspace or is a symlink.")
            return
        }
        defer { Darwin.close(verifiedCwd.fd) }

        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: activeWorkdir).effectiveMode
        let execPath: String
        let execArgs: [String]
        if command.hasPrefix("/") {
            execPath = command
            execArgs = args
        } else if let found = ACPAgentProfileStore.resolveExecutable(command) {
            execPath = found
            execArgs = args
        } else {
            execPath = "/bin/sh"
            execArgs = ["-c", args.isEmpty ? command : ([command] + args).joined(separator: " ")]
        }

        var env = ACPAgentProfileStore.buildChildEnvironment(
            profile: resolvedProfile() ?? ACPAgentProfile(name: "ACP", executable: execPath),
            workdir: verifiedCwd.canonicalPath,
            tabID: tabID
        )
        for (k, v) in extraEnv {
            env[k] = v
        }

        let launchExecutable: String
        let launchArguments: [String]
        let launchEnv: [String: String]
        var termSandbox: MaterializedSandboxProfile?
        if sandboxMode.isActive {
            do {
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: execPath,
                    arguments: execArgs,
                    baseEnvironment: env,
                    workspace: activeWorkdir,
                    mode: sandboxMode,
                    tabID: tabID,
                    backend: .acp
                )
                launchExecutable = wrapped.executableURL.path
                launchArguments = wrapped.arguments
                launchEnv = wrapped.environment
                termSandbox = wrapped.materializedProfile
            } catch {
                client.respondError(id: id, code: -32003, message: "Sandbox launch failed: \(error.localizedDescription)")
                return
            }
        } else {
            launchExecutable = execPath
            launchArguments = execArgs
            launchEnv = env
        }

        let pipe = Pipe()
        let readFD = pipe.fileHandleForReading.fileDescriptor
        let writeFD = pipe.fileHandleForWriting.fileDescriptor
        let fl = fcntl(readFD, F_GETFL, 0)
        if fl >= 0 { _ = fcntl(readFD, F_SETFL, fl | O_NONBLOCK) }

        // Spawn in a dedicated process group (`POSIX_SPAWN_SETPGROUP`, pgid == child pid) so
        // `kill(-pid, ...)` cleanly terminates background descendants on kill/release/cancel.
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, writeFD, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, readFD)
        posix_spawn_file_actions_addclose(&actions, writeFD)
        verifiedCwd.canonicalPath.withCString { cdir in
            _ = posix_spawn_file_actions_addchdir_np(&actions, cdir)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        let spawnFlags: Int16 = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attr, spawnFlags)
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [launchExecutable] + launchArguments
        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in argv where ptr != nil { free(ptr) } }
        let envStrings = launchEnv.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in envp where ptr != nil { free(ptr) } }

        var childPID: pid_t = 0
        let spawnErr = launchExecutable.withCString { cExec in
            posix_spawn(&childPID, cExec, &actions, &attr, &argv, &envp)
        }
        try? pipe.fileHandleForWriting.close()
        guard spawnErr == 0, childPID > 0 else {
            try? pipe.fileHandleForReading.close()
            termSandbox?.cleanup()
            client.respondError(id: id, code: -32000, message: "Could not start terminal command (errno \(spawnErr)).")
            return
        }

        let termID = "term-\(UUID().uuidString.prefix(8))"
        let limit = (params["outputByteLimit"] as? NSNumber)?.intValue ?? 256 * 1024
        let managed = ManagedTerminal(
            id: termID,
            pid: childPID,
            pipe: pipe,
            outputLimit: limit,
            sandboxProfile: termSandbox,
            queue: terminalQueue
        )

        let drainPipe: () -> Void = { [weak managed] in
            guard let managed else { return }
            var buf = [UInt8](repeating: 0, count: 8_192)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    managed.lock.withLock {
                        managed.output.append(contentsOf: buf[0..<n])
                        if managed.output.count > managed.outputLimit {
                            managed.output = Data(managed.output.suffix(managed.outputLimit))
                            managed.truncated = true
                        }
                    }
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }

        let readSrc = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: terminalQueue)
        readSrc.setEventHandler { [weak managed] in
            guard let managed else { return }
            var buf = [UInt8](repeating: 0, count: 8_192)
            while true {
                let n = Darwin.read(readFD, &buf, buf.count)
                if n > 0 {
                    managed.lock.withLock {
                        managed.output.append(contentsOf: buf[0..<n])
                        if managed.output.count > managed.outputLimit {
                            managed.output = Data(managed.output.suffix(managed.outputLimit))
                            managed.truncated = true
                        }
                    }
                } else if n == 0 {
                    let s = managed.lock.withLock { () -> DispatchSourceRead? in
                        defer { managed.readSource = nil }
                        return managed.readSource
                    }
                    s?.cancel()
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        readSrc.setCancelHandler { [pipe] in
            try? pipe.fileHandleForReading.close()
        }

        let exitSrc = DispatchSource.makeProcessSource(identifier: childPID, eventMask: .exit, queue: terminalQueue)
        exitSrc.setEventHandler { [weak managed] in
            guard let managed else { return }
            var status: Int32 = 0
            let reaped = Darwin.waitpid(childPID, &status, WNOHANG)
            guard reaped > 0 || (reaped < 0 && errno == ECHILD) else { return }
            drainPipe()
            if reaped > 0 {
                if (status & 0x7f) == 0 {
                    managed.markExited(code: (status >> 8) & 0xff, signal: nil)
                } else {
                    managed.markExited(code: nil, signal: "\(status & 0x7f)")
                }
            } else {
                managed.markExited(code: nil, signal: nil)
            }
        }

        managed.lock.withLock {
            managed.readSource = readSrc
            managed.exitSource = exitSrc
        }
        lock.withLock { terminals[termID] = managed }
        readSrc.resume()
        exitSrc.resume()
        client.respond(id: id, result: ["terminalId": termID])
    }

    private func handleTerminalOutput(id: Any, params: [String: Any], on client: ACPClient) {
        guard let termID = params["terminalId"] as? String,
              let managed = lock.withLock({ terminals[termID] }) else {
            client.respondError(id: id, code: -32002, message: "Unknown terminalId.")
            return
        }
        let snap = managed.snapshot()
        var res: [String: Any] = ["output": snap.output, "truncated": snap.truncated]
        // A finished command's output is a tool result Cantrip returns itself: a waiting
        // checkpoint request goes out with it (`BackendTurnCapabilities.NoteDelivery.toolResult`).
        if snap.exited, let note = ToolResultNotes.shared.take(tab: tabID) {
            res["output"] = snap.output + (snap.output.hasSuffix("\n") || snap.output.isEmpty ? "\n" : "\n\n") + note
        }
        if snap.exited {
            var exitObj: [String: Any] = [:]
            if let code = snap.code { exitObj["exitCode"] = Int(code) }
            if let sig = snap.signal { exitObj["signal"] = sig }
            res["exitStatus"] = exitObj
        }
        client.respond(id: id, result: res)
    }

    private func handleTerminalWaitForExit(id: Any, params: [String: Any], on client: ACPClient) {
        guard let termID = params["terminalId"] as? String,
              let managed = lock.withLock({ terminals[termID] }) else {
            client.respondError(id: id, code: -32002, message: "Unknown terminalId.")
            return
        }
        enum WaitState {
            case already(Int32?, String?)
            case queued
            case full
        }
        let state: WaitState = managed.lock.withLock {
            if managed.exited {
                return .already(managed.exitCode, managed.exitSignal)
            }
            guard managed.waiters.count < ManagedTerminal.maxWaiters else {
                return .full
            }
            managed.waiters.append { code, sig in
                var res: [String: Any] = [:]
                if let code { res["exitCode"] = Int(code) }
                if let sig { res["signal"] = sig }
                client.respond(id: id, result: res)
            }
            return .queued
        }
        switch state {
        case .already(let code, let sig):
            var res: [String: Any] = [:]
            if let code { res["exitCode"] = Int(code) }
            if let sig { res["signal"] = sig }
            client.respond(id: id, result: res)
        case .full:
            client.respondError(id: id, code: -32000, message: "Too many concurrent wait_for_exit callers (max \(ManagedTerminal.maxWaiters)).")
        case .queued:
            break
        }
    }

    private func handleTerminalKill(id: Any, params: [String: Any], on client: ACPClient) {
        guard let termID = params["terminalId"] as? String,
              let managed = lock.withLock({ terminals[termID] }) else {
            client.respondError(id: id, code: -32002, message: "Unknown terminalId.")
            return
        }
        managed.terminate(failWaiters: false)
        client.respond(id: id, result: [:])
    }

    private func handleTerminalRelease(id: Any, params: [String: Any], on client: ACPClient) {
        guard let termID = params["terminalId"] as? String else {
            client.respondError(id: id, code: -32602, message: "Missing terminalId.")
            return
        }
        let managed = lock.withLock { terminals.removeValue(forKey: termID) }
        managed?.terminate(failWaiters: true)
        client.respond(id: id, result: [:])
    }

    private func releaseAllTerminals() {
        let active = lock.withLock { () -> [ManagedTerminal] in
            defer { terminals.removeAll() }
            return Array(terminals.values)
        }
        for term in active { term.terminate(failWaiters: true) }
    }

    // MARK: - Helpers

    private func stopClientLocked(graceSeconds: TimeInterval = 1.5) {
        client?.terminate(graceSeconds: graceSeconds)
        client = nil
        loadedSessionID = nil
        launchSignature = nil
        askpass?.stop()
        askpass = nil
        activeSandboxProfile?.cleanup()
        activeSandboxProfile = nil
    }

    private func cancelPendingInputs() {
        let items = Array(pendingInputs.values)
        pendingInputs.removeAll()
        for item in items { item.cancel() }
    }

    private func emit(_ event: BackendEvent) {
        lock.withLock { finished ? nil : currentOnEvent }?(event)
    }

    /// A failure Cantrip saw itself is a crash or a failed start unless `otherwise` says more.
    private func finish(failure message: String, otherwise: TurnEnd.Reason = .crashed) {
        finish(.stated(nil, otherwise: otherwise, message: message), failure: message)
    }

    private func finish(_ end: TurnEnd?, failure: String? = nil) {
        let (callback, openActivities) = lock.withLock { () -> (((BackendEvent) -> Void)?, [ToolActivity]) in
            guard !finished else { return (nil, []) }
            finished = true
            let cb = currentOnEvent
            currentOnEvent = nil
            let open = activities.values.filter { $0.state == .running }
            activities.removeAll()
            return (cb, open)
        }
        guard let callback else { return }
        for act in openActivities {
            callback(.activity(act.finishing(as: end == nil ? .cancelled : .succeeded)))
        }
        if let end { BackendEvent.ending(end, failure: failure).forEach(callback) }
    }

    private static func extractText(_ content: Any?) -> String? {
        if let str = content as? String { return str }
        guard let dict = content as? [String: Any] else { return nil }
        if let text = dict["text"] as? String { return text }
        if let nested = dict["content"] { return extractText(nested) }
        return nil
    }

    private static func formatActionDetail(toolCall: [String: Any], fallback: String) -> String {
        if let raw = toolCall["rawInput"],
           let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed, .sortedKeys]),
           let str = String(data: data, encoding: .utf8), !str.isEmpty {
            return String(str.prefix(800))
        }
        return fallback
    }

    private static func unifiedDiff(path: String, oldText: String, newText: String) -> String {
        let oldLines = oldText.isEmpty ? [] : oldText.components(separatedBy: "\n")
        let newLines = newText.isEmpty ? [] : newText.components(separatedBy: "\n")
        var out = ["--- a/\(path)", "+++ b/\(path)", "@@ -1,\(oldLines.count) +1,\(newLines.count) @@"]
        for line in oldLines.prefix(200) { out.append("-" + line) }
        for line in newLines.prefix(200) { out.append("+" + line) }
        return out.joined(separator: "\n")
    }
}
