import AppKit
import CryptoKit
import Darwin
import Foundation

/// Google Antigravity (`agy`) backend using the official `agy` CLI headless streaming protocol
/// (`agy --input-format stream-json --output-format stream-json`).
///
/// Protocol overview:
/// - Stdin accepts newline-delimited JSON user messages:
///   `{"event":"user","message":{"content":"..."}}`
/// - Stdout emits newline-delimited JSON events:
///   - `{"event":"init","conversation_id":"...","init":{...}}`
///   - `{"event":"step_update","step_update":{"state":"ACTIVE"|"DONE"|"ERROR"|"CANCELED","step_type":"agent_response"|"tool"|...}}`
///   - `{"event":"result","result":{"status":"SUCCESS"|"ERROR"|"CANCELED"|"INTERRUPTED","usage":{...}}}`
///     (`result.usage` is cumulative across the session; per-turn token usage is computed as a delta.)
/// - Stopping a turn sends `SIGINT`, and subsequent processes resume via `--conversation <id>`.
/// - Unless the session may do anything (`--dangerously-skip-permissions`), every tool call goes
///   through Cantrip's `PreToolUse` hook (see `AntigravityHook`): read-only sessions may only look,
///   "Allow actions" off asks the user, and Cantrip Home applies its action policy.
final class AntigravityBackend: Backend, CantripHomeGuardedBackend {
    /// Who decides a tool call. `nil` means agy runs with `--dangerously-skip-permissions` and
    /// nothing checks it (only when the agent policy is turned off).
    enum HookPolicy: Equatable {
        case readOnly
        /// "Act on my behalf" off: the agent policy, then the user for anything it doesn't decide.
        case ask
        /// "Act on my behalf" on: anything the agent policy doesn't deny or ask about runs.
        case automatic
        case guardrail(CantripHomeGuardrail)
    }

    private let settings = AppSettings.shared
    private let persistKey: String
    private let readOnly: Bool
    /// A tab's own model and effort (nil follows the Mac's Antigravity settings). Set on the main
    /// thread, read when a turn launches `agy`; a change relaunches it on the same conversation.
    private let overrideLock = NSLock()
    private var storedModelOverride: String?
    private var storedEffortOverride: String?
    private var storedTurnModelOverride: String?
    private var storedFallbackSourceModel: String?
    private var storedIsIncidentTurn = false
    var modelOverride: String? {
        get { overrideLock.withLock { storedModelOverride } }
        set { overrideLock.withLock { storedModelOverride = newValue; storedTurnModelOverride = nil } }
    }
    var effortOverride: String? {
        get { overrideLock.withLock { storedEffortOverride } }
        set { overrideLock.withLock { storedEffortOverride = newValue } }
    }
    var turnModelOverride: String? {
        get { overrideLock.withLock { storedTurnModelOverride } }
        set { overrideLock.withLock { storedTurnModelOverride = newValue } }
    }
    var fallbackSourceModel: String? {
        get { overrideLock.withLock { storedFallbackSourceModel } }
        set { overrideLock.withLock { storedFallbackSourceModel = newValue } }
    }
    var isIncidentTurn: Bool {
        get { overrideLock.withLock { storedIsIncidentTurn } }
        set { overrideLock.withLock { storedIsIncidentTurn = newValue } }
    }
    var tabID: UUID?
    var guardrail: CantripHomeGuardrail?
    var guardrailLabel = "Cantrip Home"
    /// Set false for ephemeral voice sessions so UserDefaults isn't polluted.
    var persistsSession = true

    private let stateLock = NSLock()
    private var currentProcess: Process?
    private var stdinHandle: FileHandle?
    private var activeWorkdir: String = ""
    private var activeLaunchSignature: String = ""
    private var sessionID: String? {
        didSet {
            guard persistsSession else { return }
            UserDefaults.standard.set(sessionID, forKey: persistKey)
            // agy keeps a conversation in the folder it started in, so remember which one.
            if sessionID == nil {
                UserDefaults.standard.removeObject(forKey: workdirKey)
            } else if sessionID != oldValue, !activeWorkdir.isEmpty {
                UserDefaults.standard.set(activeWorkdir, forKey: workdirKey)
            }
        }
    }
    private var workdirKey: String { persistKey + ".workdir" }
    /// A digest of the folder rules this tab's conversation last got (see `withFolderRules`).
    private var folderRulesKey: String { persistKey + ".folderRules" }
    /// Set when a process starts a new conversation: its first message carries the folder rules.
    private var conversationNeedsRules = false
    private var outputSessionKey = UUID().uuidString

    var conversationID: String? {
        stateLock.withLock { sessionID }
    }

    // Cumulative usage reported by `result.usage` on the current persistent `agy` process.
    private var cumulativeInputTokens = 0
    private var cumulativeOutputTokens = 0
    private var cumulativeCachedInputTokens = 0

    // Active turn state.
    private var turnInFlight = false
    private var turnCompleted = false
    private var turnStreamedText = ""
    /// The tool agy refused by its own permission check, while nothing has come after it. In print
    /// mode nobody can answer that check, so agy refuses the call and ends the turn there.
    private var refusedByAgy: String?
    private var turnEventCallback: ((BackendEvent) -> Void)?
    private var activeTools: [String: ToolActivity] = [:]
    private var activeSubagents: [String: SubagentInfo] = [:]
    private var activeSubagentChildren: [String: [ToolActivity]] = [:]
    private var turnPollTimer: DispatchSourceTimer?
    private var pendingInputRequests: [UUID: BackendInputRequest] = [:]
    private var approvedGuardrailScopes: Set<String> = []
    private var stdoutRemainder = Data()
    private var stderrCollected = Data()

    // Intermediate step & root transcript streaming state.
    private var turnMinStepIndex = 0
    private var emittedPlannerSteps: Set<Int> = []
    private var plannerStepsWithThinking: Set<Int> = []
    private var toolParentPlannerStep: [Int: Int] = [:]
    private var transcriptToolArgs: [Int: [String: Any]] = [:]
    private var latestHookToolArgs: [String: [String: Any]] = [:]
    private var hasEmittedThinking = false
    private var lastFallbackThinkingTitle: String?
    private var lastTextStepIndex: Int?
    private var lastTranscriptSize: UInt64 = 0
    private var lastTranscriptModDate: Date?
    var customTranscriptURL: URL?

    // The current process's PreToolUse hook. Tool steps agy reports beyond the hook requests it
    // made mean the hook isn't reaching Cantrip.
    private var hookServer: AntigravityHookServer?
    private var hookRequestCount = 0
    /// Calls the hook refused this turn, by `deniedKey`, with the reason given to agy.
    private var deniedTools: [String: String] = [:]
    private var hookedToolSteps = 0

    private let ioQueue = DispatchQueue(label: "cantrip.antigravity.io", qos: .userInitiated)

    init(
        persistKey: String = "agySessionID",
        readOnly: Bool = false,
        modelOverride: String? = nil,
        effortOverride: String? = nil,
        persistsSession: Bool = true
    ) {
        self.persistKey = persistKey
        self.readOnly = readOnly
        self.storedModelOverride = modelOverride
        self.storedEffortOverride = effortOverride
        self.persistsSession = persistsSession
        self.sessionID = persistsSession ? UserDefaults.standard.string(forKey: persistKey) : nil
    }

    deinit {
        stopProcessAndCleanUp()
    }

    var supportsMidTurnInjection: Bool { false }
    var canSteerTurns: Bool { false }

    /// `agy -p` takes no input once a turn runs, so the checkpoint request uses the contract's
    /// fallback: it goes out in the next tool result that Cantrip's MCP relay returns to the
    /// tab (agy reads Cantrip's servers from its MCP config). Each planner step in the
    /// transcript reports its own input, and a reset starts a new conversation. Read-only
    /// seats are left out.
    var turnCapabilities: BackendTurnCapabilities {
        readOnly ? .unsupported
                 : BackendTurnCapabilities(noteDelivery: .toolResult, contextUsage: .reported, sessionReset: .native, backgroundWork: .none)
    }

    // MARK: - Executable Resolution

    func isAvailable() -> Bool {
        resolveExecutable() != nil
    }

    static func isInstalled(customPath: String = "") -> Bool {
        resolveExecutable(customPath: customPath) != nil
    }

    func resolveExecutable() -> String? {
        Self.resolveExecutable(customPath: settings.agyPath)
    }

    static func resolveExecutable(
        customPath: String = "",
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory()
    ) -> String? {
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, fm.isExecutableFile(atPath: trimmed) {
            return trimmed
        }
        let pathValue = ToolPath.value(inherited: environment["PATH"], home: home)
        for dir in pathValue.split(separator: ":").map(String.init) {
            let candidate = "\(dir)/agy"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        let fallbacks = [
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
        ]
        return fallbacks.first { fm.isExecutableFile(atPath: $0) }
    }

    // MARK: - CLI Argument Builder

    static let supportedEfforts: Set<String> = ["none", "low", "medium", "high", "xhigh", "max"]
    private static let embeddedEffortSuffixes = ["xhigh", "high", "medium", "low", "none", "max"]

    /// Reasoning effort encoded in an Antigravity model slug (e.g. `gemini-4-neon-xhigh` -> `"xhigh"`).
    /// `agy` rejects `--effort` whenever it disagrees with a model slug's built-in effort suffix.
    static func embeddedEffort(in model: String) -> String? {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty, lower != "auto" else { return nil }
        for suffix in embeddedEffortSuffixes where lower.hasSuffix("-\(suffix)") {
            return suffix
        }
        return nil
    }

    /// `--effort` value to pass to `agy`, omitting it if `model` already encodes a different effort.
    static func effectiveEffortFlag(model: String, effort: String) -> String? {
        let normalized = effort.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard supportedEfforts.contains(normalized) else { return nil }
        if let embedded = embeddedEffort(in: model), embedded != normalized {
            return nil
        }
        return normalized
    }

    private var activeSandboxProfile: MaterializedSandboxProfile?

    var hookPolicy: HookPolicy? {
        if readOnly { return .readOnly }
        if let guardrail { return .guardrail(guardrail) }
        let sandboxActive = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: activeWorkdir).effectiveMode.isActive
        if settings.allowActions || settings.agyPermissionMode == "bypassPermissions" {
            return (AgentPolicyGate.enforcesEverywhere || sandboxActive) ? .automatic : nil
        }
        return .ask
    }

    func buildArguments(resumingSessionID: String?) -> [String] {
        var args = [
            "--input-format", "stream-json",
            "--output-format", "stream-json",
        ]
        if let sid = resumingSessionID, !sid.isEmpty {
            args += ["--conversation", sid]
        }
        let model = (turnModelOverride ?? modelOverride ?? settings.agyModel).trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty, model != "auto" {
            args += ["--model", model]
        }
        let rawEffort = effortOverride ?? settings.agyEffort
        if let effort = Self.effectiveEffortFlag(model: model, effort: rawEffort) {
            args += ["--effort", effort]
        }
        // Headless agy allows file edits inside the workspace on its own, so anything short of
        // "may do anything" is decided by Cantrip's PreToolUse hook instead. In attended Home
        // sessions with automatic approval enabled, also pass --dangerously-skip-permissions so
        // agy's internal WriteFile confirmation manager does not soft-deny dot-directory writes
        // after Cantrip's PreToolUse hook has already approved them.
        let policy = hookPolicy
        if policy == nil || policy == .automatic
            || (guardrail == .attended && (settings.allowActions || settings.agyPermissionMode == "bypassPermissions")) {
            args.append("--dangerously-skip-permissions")
        }
        if settings.agyPermissionMode == "sandbox" {
            args.append("--sandbox")
        }
        return args
    }

    private func launchSignature(for workdir: String) -> String {
        let model = (turnModelOverride ?? modelOverride ?? settings.agyModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = Self.effectiveEffortFlag(model: model, effort: effortOverride ?? settings.agyEffort) ?? ""
        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        let guardrailKey = guardrail?.rawValue ?? (hookPolicy == .automatic ? "policy" : "none")
        return "\(workdir)|\(model)|\(effort)|\(readOnly)|\(settings.allowActions)|\(settings.agyPermissionMode)|\(guardrailKey)|\(sandboxMode.rawValue)"
    }

    /// Resolves the per-turn Antigravity model when the configured model is auto/default, a fallback
    /// from Claude/ChatGPT/Copilot, or an external credit-consuming model slug.
    func resolveTurnModel(for request: BackendRequest) {
        let configuredModel = (modelOverride ?? settings.agyModel).trimmingCharacters(in: .whitespacesAndNewlines)
        let configuredEffort = (effortOverride ?? settings.agyEffort).trimmingCharacters(in: .whitespacesAndNewlines)
        let source = fallbackSourceModel
        let incident = isIncidentTurn
        fallbackSourceModel = nil
        isIncidentTurn = false

        // Default/Auto tiers by task; a model the user picked is used as picked. Standing in for
        // another backend (the usage-limit fallback the user chose) tiers from that model.
        let automatic = configuredModel.isEmpty || configuredModel == "auto"
        let shouldTier = automatic || source != nil
        guard shouldTier else {
            turnModelOverride = nil
            return
        }
        let queryText = request.userMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? request.prompt : request.userMessage
        let effectiveSource = source ?? (AntigravityTaskTier.usesExternalCredits(configuredModel) ? configuredModel : nil)
        let chosen = AntigravityTaskTier.chooseModel(
            for: queryText,
            available: settings.agyAvailableModels,
            effort: configuredEffort,
            sourceModel: effectiveSource,
            isIncident: incident
        )
        turnModelOverride = chosen
        Log.write("antigravity: task tiering (\(queryText.count) chars, configured=\(configuredModel.isEmpty ? "default" : configuredModel)) -> \(chosen)")
    }

    // MARK: - Backend Protocol

    func send(
        _ request: BackendRequest,
        workdir: String,
        onEvent: @escaping (BackendEvent) -> Void
    ) {
        guard let executable = resolveExecutable() else {
            let message = "Antigravity CLI (`agy`) not found. Install Antigravity or set its path in Settings."
            BackendEvent.ending(TurnEnd(reason: .crashed, message: message), failure: message).forEach(onEvent)
            return
        }

        resolveTurnModel(for: request)
        let resolvedWorkdir = workdir.isEmpty ? NSHomeDirectory() : workdir
        let prompt = stagePromptAttachments(in: request.prompt, workdir: resolvedWorkdir)

        ioQueue.async { [weak self] in
            guard let self else { return }
            self.startTurn(
                prompt: prompt,
                executable: executable,
                workdir: resolvedWorkdir,
                onEvent: onEvent
            )
        }
    }

    func interruptTurn() -> Bool {
        stateLock.lock()
        let process = currentProcess
        let inFlight = turnInFlight && !turnCompleted
        stateLock.unlock()

        guard inFlight, let process, process.isRunning else { return false }
        kill(process.processIdentifier, SIGINT)
        return true
    }

    func cancel() {
        cancelPendingInputRequests()
        stateLock.lock()
        turnInFlight = false
        turnCompleted = true
        turnEventCallback = nil
        stateLock.unlock()

        stopProcessAndCleanUp()
    }

    func reset() {
        cancel()
        stateLock.lock()
        sessionID = nil
        outputSessionKey = UUID().uuidString
        approvedGuardrailScopes.removeAll()
        turnMinStepIndex = 0
        emittedPlannerSteps.removeAll()
        plannerStepsWithThinking.removeAll()
        toolParentPlannerStep.removeAll()
        transcriptToolArgs.removeAll()
        latestHookToolArgs.removeAll()
        hasEmittedThinking = false
        lastFallbackThinkingTitle = nil
        lastTextStepIndex = nil
        lastTranscriptSize = 0
        lastTranscriptModDate = nil
        stateLock.unlock()
    }

    // MARK: - Turn & Persistent Process Lifecycle

    private func startTurn(
        prompt: String,
        executable: String,
        workdir: String,
        onEvent: @escaping (BackendEvent) -> Void
    ) {
        stateLock.lock()
        approvedGuardrailScopes.removeAll()
        turnInFlight = true
        turnCompleted = false
        turnStreamedText = ""
        refusedByAgy = nil
        turnEventCallback = onEvent
        activeTools.removeAll()
        activeSubagents.removeAll()
        activeSubagentChildren.removeAll()
        stderrCollected.removeAll(keepingCapacity: true)

        emittedPlannerSteps.removeAll()
        plannerStepsWithThinking.removeAll()
        toolParentPlannerStep.removeAll()
        transcriptToolArgs.removeAll()
        latestHookToolArgs.removeAll()
        hasEmittedThinking = false
        lastFallbackThinkingTitle = nil
        lastTextStepIndex = nil
        lastTranscriptSize = 0
        lastTranscriptModDate = nil

        let sid = sessionID ?? outputSessionKey
        let customURL = customTranscriptURL
        stateLock.unlock()

        stopTurnPollTimer()

        let transcriptURL = customURL ?? AntigravitySubagentTranscript.transcriptURL(for: sid)
        let minStep: Int
        if let transcriptURL {
            minStep = Self.latestStepIndex(in: transcriptURL) + 1
        } else {
            minStep = 0
        }
        stateLock.withLock { turnMinStepIndex = minStep }

        onEvent(.status("Thinking"))

        do {
            try ensureProcess(executable: executable, workdir: workdir)
        } catch {
            finishTurn(.crashed, failure: "Failed to launch Antigravity CLI: \(error.localizedDescription)")
            return
        }

        let userFrame: [String: Any] = [
            "event": "user",
            "message": [
                "content": folderRulesPrompt(prompt, workdir: workdir),
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: userFrame),
              let handle = stateLock.withLock({ stdinHandle }) else {
            finishTurn(.crashed, failure: "Failed to encode message for Antigravity CLI.")
            return
        }

        var line = data
        line.append(0x0A)
        do {
            try handle.write(contentsOf: line)
            ensureTurnPollTimer()
        } catch {
            stopProcessAndCleanUp()
            finishTurn(.crashed, failure: "Failed to write prompt to Antigravity CLI: \(error.localizedDescription)")
        }
    }

    /// `prompt`, preceded by the rules Cantrip keeps for `workdir` when this is the conversation's
    /// first message or the rules changed since it last got them.
    private func folderRulesPrompt(_ prompt: String, workdir: String) -> String {
        if SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID) { return prompt }
        let fresh = stateLock.withLock { () -> Bool in
            defer { conversationNeedsRules = false }
            return conversationNeedsRules
        }
        let (text, digest) = Self.withFolderRules(prompt, rules: FolderInstructions().guidance(for: workdir), newConversation: fresh,
                                                  delivered: UserDefaults.standard.string(forKey: folderRulesKey))
        UserDefaults.standard.set(digest, forKey: folderRulesKey)
        return text
    }

    /// Antigravity has no system-prompt option, so folder rules go ahead of a conversation's first
    /// message, and again whenever they change. Returns the message and the rules' digest to remember.
    static func withFolderRules(_ prompt: String, rules: String?, newConversation: Bool, delivered: String?) -> (String, String) {
        let rules = rules ?? ""
        let digest = rules.isEmpty ? "" : SHA256.hash(data: Data(rules.utf8)).map { String(format: "%02x", $0) }.joined()
        guard !rules.isEmpty, newConversation || digest != delivered else { return (prompt, digest) }
        let intro = newConversation ? "" : "The rules Cantrip keeps for this folder changed; these replace any earlier ones.\n\n"
        return (intro + rules + "\n\n---\n\n" + prompt, digest)
    }

    private func ensureProcess(executable: String, workdir: String) throws {
        let signature = launchSignature(for: workdir)
        stateLock.lock()
        if let existing = currentProcess, existing.isRunning, activeLaunchSignature == signature {
            stateLock.unlock()
            return
        }
        var resumeID = sessionID
        // Resuming would keep agy in the conversation's old folder (deleted, for a merged child
        // tab's worktree), so a tab moved to another folder starts a fresh conversation.
        if resumeID != nil, let folder = UserDefaults.standard.string(forKey: workdirKey), folder != workdir {
            sessionID = nil
            resumeID = nil
            Log.write("antigravity: the tab moved from \(folder) to \(workdir); starting a new conversation there")
        }
        conversationNeedsRules = resumeID == nil
        stateLock.unlock()

        stopProcessAndCleanUp()
        if resumeID != nil {
            // Reap any orphaned agy from a crashed host before resuming the same conversation ID.
            AntigravityProcessRegistry.reapOrphans()
        }

        var env = ToolPath.environment()
        EnvironmentProfiles.apply(to: &env, workdir: workdir)
        if let tabID { env[TabInsight.tabIDVariable] = tabID.uuidString }
        env[TabInsight.backendVariable] = BackendKind.antigravity.rawValue
        env["NO_COLOR"] = "1"
        env.removeValue(forKey: AntigravityHook.socketVariable)
        env.removeValue(forKey: AntigravityHook.hostPIDVariable)
        var hookSocketDir: String?
        if let policy = hookPolicy {
            do {
                try AntigravityHook.install()
            } catch {
                throw NSError(domain: "Cantrip", code: 1, userInfo: [NSLocalizedDescriptionKey:
                    "Cantrip couldn't add its tool check to \(AntigravityHook.configFile.path) "
                    + "(\(error.localizedDescription)). Fix or move that file, or set Antigravity to Allow everything."])
            }
            let server = try AntigravityHookServer { [weak self] request, respond in
                guard let self else {
                    respond("deny", "The Cantrip session ended.")
                    return
                }
                self.handleHookRequest(request, policy: policy, respond: respond)
            }
            env[AntigravityHook.socketVariable] = server.socketPath
            env[AntigravityHook.hostPIDVariable] = String(getpid())
            hookSocketDir = server.directory.path
            stateLock.withLock { hookServer = server }
        }

        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        if sandboxMode.isActive {
            try WorkspaceSandbox.validateLaunch(mode: sandboxMode, backend: .antigravity, workdir: workdir)
        }

        let process = Process()
        let baseArgs = buildArguments(resumingSessionID: resumeID)
        if sandboxMode.isActive {
            let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: executable,
                arguments: baseArgs,
                baseEnvironment: env,
                workspace: workdir,
                mode: sandboxMode,
                tabID: tabID,
                backend: .antigravity,
                extraAllowedEnvKeys: [AntigravityHook.socketVariable, AntigravityHook.hostPIDVariable]
            )
            process.executableURL = wrapped.executableURL
            process.arguments = wrapped.arguments
            process.currentDirectoryURL = URL(fileURLWithPath: wrapped.materializedProfile.profile.workspaceRealPath)
            process.environment = wrapped.environment
            activeSandboxProfile?.cleanup()
            activeSandboxProfile = wrapped.materializedProfile
            WorkspaceSandboxRuntimeRegistry.shared.markVerified(
                tabID: tabID,
                mode: sandboxMode,
                profileDigest: wrapped.materializedProfile.profile.sha256
            )
        } else {
            activeSandboxProfile?.cleanup()
            activeSandboxProfile = nil
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = baseArgs
            process.currentDirectoryURL = URL(fileURLWithPath: workdir)
            process.environment = env
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        stateLock.lock()
        currentProcess = process
        stdinHandle = stdinPipe.fileHandleForWriting
        activeWorkdir = workdir
        activeLaunchSignature = signature
        cumulativeInputTokens = 0
        cumulativeOutputTokens = 0
        cumulativeCachedInputTokens = 0
        hookRequestCount = 0
        deniedTools.removeAll()
        hookedToolSteps = 0
        stdoutRemainder.removeAll(keepingCapacity: true)
        stateLock.unlock()

        // Output and exits are only acted on while this is still the current process: a process
        // replaced after a settings change must not end (or write into) the next turn.
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.ioQueue.async {
                guard let process else { return }
                self?.consumeStdout(chunk, from: process)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.ioQueue.async {
                guard let process else { return }
                self?.collectStderr(chunk, from: process)
            }
        }

        let registrationLock = NSLock()
        var processExited = false
        var processRegistered = false

        process.terminationHandler = { [weak self] proc in
            let shouldUnregister = registrationLock.withLock { () -> Bool in
                processExited = true
                return processRegistered
            }
            if shouldUnregister {
                AntigravityProcessRegistry.unregister(pid: proc.processIdentifier)
            }
            guard let self else { return }
            self.ioQueue.async {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                let trailing = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                if !trailing.isEmpty {
                    self.consumeStdout(trailing, from: proc)
                }
                let trailingErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                if !trailingErr.isEmpty {
                    self.collectStderr(trailingErr, from: proc)
                }
                self.handleProcessExit(proc)
            }
        }

        do {
            try process.run()
            let pid = process.processIdentifier
            let shouldRegister = registrationLock.withLock { () -> Bool in
                guard !processExited else { return false }
                processRegistered = true
                return true
            }
            if shouldRegister {
                AntigravityProcessRegistry.register(
                    pid: pid,
                    conversationID: resumeID,
                    socketDir: hookSocketDir
                )
                if registrationLock.withLock({ processExited }) {
                    AntigravityProcessRegistry.unregister(pid: pid)
                }
            }
        } catch {
            stopProcessAndCleanUp()
            throw error
        }
    }

    private func isCurrent(_ process: Process) -> Bool {
        stateLock.withLock { currentProcess === process }
    }

    private func collectStderr(_ chunk: Data, from process: Process) {
        stateLock.withLock {
            guard currentProcess === process, stderrCollected.count < 32_768 else { return }
            stderrCollected.append(chunk)
        }
    }

    private func handleProcessExit(_ process: Process) {
        stateLock.lock()
        guard currentProcess === process else {
            stateLock.unlock()
            return
        }
        currentProcess = nil
        stdinHandle = nil
        activeLaunchSignature = ""
        let shouldFinishTurn = turnInFlight && !turnCompleted
        let stderrText = String(data: stderrCollected, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        stateLock.unlock()

        stopHookServer()

        guard shouldFinishTurn else { return }
        let status = process.terminationStatus
        let reason = process.terminationReason
        if reason == .uncaughtSignal && (status == SIGINT || status == SIGTERM) {
            finishTurn(.cancelled)
            return
        }
        // A finished turn has had its `result`. Without one, even exit 0 is never a silent success.
        let detail = !stderrText.isEmpty ? stderrText : status == 0
            ? "Antigravity exited with code 0 before finishing the turn." : "Antigravity exited with code \(status)."
        finishTurn(.crashed(code: "exit/\(status)", detail), failure: detail)
    }

    private func finishTurn(_ reason: TurnEnd.Reason, code: String? = nil, failure: String? = nil) {
        finishTurn(TurnEnd(reason: reason, code: code, message: failure ?? ""), failure: failure)
    }

    private func finishTurn(_ end: TurnEnd, failure: String? = nil) {
        stopTurnPollTimer()
        cancelPendingInputRequests()
        stateLock.lock()
        guard turnInFlight, !turnCompleted else {
            stateLock.unlock()
            return
        }
        turnInFlight = false
        turnCompleted = true
        let callback = turnEventCallback
        turnEventCallback = nil
        let remainingTools = Array(activeTools.values)
        activeTools.removeAll()
        let denied = deniedTools
        deniedTools.removeAll()
        let remainingSubagents = Array(activeSubagents.values)
        let remainingChildren = activeSubagentChildren
        activeSubagents.removeAll()
        activeSubagentChildren.removeAll()
        stateLock.unlock()

        guard let callback else { return }
        for var tool in remainingTools where tool.state == .running {
            // A call Cantrip refused never gets a finished step from agy.
            let target = tool.terminalCommand ?? tool.fileChanges.first?.path ?? ""
            if let reason = denied["\(tool.toolName)|\(target)"] {
                tool.state = .failed
                tool.output = reason
            } else {
                tool.state = .succeeded
            }
            callback(.activity(tool))
        }
        for var sub in remainingSubagents where sub.status == .running {
            var children = remainingChildren[sub.agentID] ?? []
            _ = AntigravitySubagentTranscript.hydrate(&sub, children: &children, forceComplete: true)
            if sub.status == .running {
                sub.status = .completed
                sub.finishedAt = sub.finishedAt ?? Date()
            }
            callback(.activity(Self.subagentActivity(for: sub, children: children)))
        }
        BackendEvent.ending(end, failure: failure).forEach(callback)
    }

    private func stopProcessAndCleanUp() {
        stopTurnPollTimer()
        cancelPendingInputRequests()
        stateLock.lock()
        let process = currentProcess
        let stdin = stdinHandle
        currentProcess = nil
        stdinHandle = nil
        activeLaunchSignature = ""
        stateLock.unlock()

        try? stdin?.close()
        if let process, process.isRunning {
            let pid = process.processIdentifier
            kill(pid, SIGINT)
            DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                if process.isRunning {
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 1.0) {
                        if process.isRunning { kill(pid, SIGKILL) }
                    }
                }
            }
        }
        stopHookServer()
    }

    /// Terminates any running `agy` child synchronously during a clean host shutdown or in-place
    /// restart without invoking `finishTurn` (so active runs remain resumable in `RunJournal`).
    func terminateProcessForShutdown(graceSeconds: TimeInterval = 0.5) {
        stopTurnPollTimer()
        cancelPendingInputRequests()
        stateLock.lock()
        let process = currentProcess
        let stdin = stdinHandle
        currentProcess = nil
        stdinHandle = nil
        activeLaunchSignature = ""
        turnEventCallback = nil
        stateLock.unlock()

        try? stdin?.close()
        stopHookServer()
        guard let process else { return }
        let pid = process.processIdentifier
        if process.isRunning {
            kill(pid, SIGTERM)
            let deadline = Date().addingTimeInterval(graceSeconds)
            while process.isRunning && Date() < deadline {
                usleep(25_000)
            }
            if process.isRunning {
                kill(pid, SIGKILL)
            }
        }
        AntigravityProcessRegistry.unregister(pid: pid)
    }

    // MARK: - Stream-JSON Parsing

    private func consumeStdout(_ chunk: Data, from process: Process) {
        var lines: [Data] = []
        stateLock.lock()
        guard currentProcess === process else {
            stateLock.unlock()
            return
        }
        stdoutRemainder.append(chunk)
        while let newline = stdoutRemainder.firstIndex(of: 0x0A) {
            let line = stdoutRemainder.subdata(in: stdoutRemainder.startIndex..<newline)
            stdoutRemainder.removeSubrange(stdoutRemainder.startIndex...newline)
            if !line.isEmpty {
                lines.append(line)
            }
        }
        stateLock.unlock()

        for line in lines where isCurrent(process) {
            handleStreamLine(line)
        }
    }

    private func handleStreamLine(_ data: Data) {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = json["event"] as? String else {
            return
        }

        switch event {
        case "init":
            let initDict = json["init"] as? [String: Any]
            if let cid = (json["conversation_id"] as? String) ?? (initDict?["conversation_id"] as? String),
               !cid.isEmpty {
                let pid = stateLock.withLock { () -> Int32? in
                    sessionID = cid
                    return currentProcess?.processIdentifier
                }
                if let pid { AntigravityProcessRegistry.updateConversation(pid: pid, conversationID: cid) }
            }
            if let callback = stateLock.withLock({ turnInFlight && !turnCompleted ? turnEventCallback : nil }) {
                syncRootTranscript(callback: callback)
            }

        case "step_update":
            guard let step = json["step_update"] as? [String: Any] else { return }
            handleStepUpdate(step, root: json)

        case "result":
            let result = (json["result"] as? [String: Any]) ?? json
            handleResult(result, root: json)

        default:
            break
        }
    }

    private func handleStepUpdate(_ step: [String: Any], root: [String: Any]) {
        if let cid = (step["conversation_id"] as? String) ?? (root["conversation_id"] as? String),
           !cid.isEmpty {
            stateLock.withLock { sessionID = cid }
        }

        guard let callback = stateLock.withLock({ turnInFlight && !turnCompleted ? turnEventCallback : nil }) else {
            return
        }

        syncRootTranscript(callback: callback)

        let state = (step["state"] as? String ?? "").uppercased()
        let stepType = (step["step_type"] as? String ?? "").lowercased()
        let stepIndex = step["step_index"] as? Int

        if stepType == "agent_response" {
            if let thinking = (step["thinking_delta"] as? String) ?? (step["thinking"] as? String),
               !thinking.isEmpty {
                stateLock.lock()
                if let stepIndex {
                    plannerStepsWithThinking.insert(stepIndex)
                }
                let prefix = hasEmittedThinking ? "\n\n" : ""
                hasEmittedThinking = true
                lastFallbackThinkingTitle = nil
                stateLock.unlock()
                callback(.thinkingDelta(prefix + thinking))
            }
            if let delta = step["text_delta"] as? String, !delta.isEmpty {
                var prefix = ""
                stateLock.lock()
                if let stepIndex {
                    if let lastIdx = lastTextStepIndex, lastIdx != stepIndex, !turnStreamedText.isEmpty {
                        if !turnStreamedText.hasSuffix("\n\n") {
                            prefix = turnStreamedText.hasSuffix("\n") ? "\n" : "\n\n"
                        }
                    }
                    lastTextStepIndex = stepIndex
                }
                let fullDelta = prefix + delta
                turnStreamedText += fullDelta
                refusedByAgy = nil
                stateLock.unlock()
                callback(.textDelta(fullDelta))
            }
            return
        }

        if let subagentContainer = step["subagent_info"] as? [String: Any],
           let subagents = subagentContainer["subagents"] as? [[String: Any]],
           !subagents.isEmpty {
            handleSubagentUpdate(subagents, state: state, stepIndex: stepIndex, toolInfo: step["tool_info"] as? [String: Any], callback: callback)
            return
        }

        if stepType == "tool" || step["tool_info"] != nil || step["tool_name"] != nil {
            let toolInfo = step["tool_info"] as? [String: Any]
            let toolName = (toolInfo?["name"] as? String)
                ?? (step["tool_name"] as? String)
                ?? "Tool"
            let toolID = stepIndex.map { "step-\($0)" } ?? "tool-\(toolName)"

            var mergedParams = toolInfo?["parameters"] as? [String: Any] ?? [:]
            stateLock.lock()
            if let idx = stepIndex, let transcriptArgs = transcriptToolArgs[idx] {
                for (k, v) in transcriptArgs {
                    mergedParams[k] = v
                }
            } else if let hookArgs = latestHookToolArgs[toolName] {
                for (k, v) in hookArgs {
                    if mergedParams[k] == nil {
                        mergedParams[k] = v
                    }
                }
            }
            stateLock.unlock()

            if state == "ACTIVE" {
                let activity = ToolActivityFactory.start(
                    id: toolID,
                    toolName: toolName,
                    arguments: mergedParams
                )
                stateLock.withLock { activeTools[toolID] = activity }

                let parentStep = stepIndex.flatMap { idx in
                    stateLock.withLock { toolParentPlannerStep[idx] ?? (idx > 0 ? idx - 1 : nil) }
                }
                let hasParentThinking = parentStep.map { pStep in
                    stateLock.withLock { plannerStepsWithThinking.contains(pStep) }
                } ?? false

                if !hasParentThinking && !activity.title.isEmpty {
                    stateLock.lock()
                    let shouldEmit = (activity.title != lastFallbackThinkingTitle)
                    let needsPrefix = hasEmittedThinking
                    if shouldEmit {
                        lastFallbackThinkingTitle = activity.title
                        hasEmittedThinking = true
                    }
                    stateLock.unlock()
                    if shouldEmit {
                        callback(.thinkingDelta((needsPrefix ? "\n\n" : "") + activity.title))
                    }
                }

                callback(.activity(activity))
                callback(.status(activity.title))
            } else if ["DONE", "ERROR", "CANCELED"].contains(state) {
                // A call Cantrip refused (or agy stopped) ends in ERROR or CANCELED.
                let starting: ToolActivity? = stateLock.withLock {
                    activeTools.removeValue(forKey: toolID)
                } ?? ToolActivityFactory.start(id: toolID, toolName: toolName, arguments: mergedParams)

                let errorValue = toolInfo?["error"]
                let hasError = (errorValue != nil && !(errorValue is NSNull))
                let errorMessage: String? = {
                    if let dict = errorValue as? [String: Any] {
                        return (dict["message"] as? String) ?? (dict["type"] as? String)
                    }
                    return errorValue as? String
                }()
                let denial = stateLock.withLock {
                    let denial = deniedTools.removeValue(forKey: Self.deniedKey(tool: toolName, arguments: mergedParams))
                    if state == "DONE" {
                        refusedByAgy = nil
                    } else if denial == nil, Self.isPermissionRefusal(errorMessage) {
                        refusedByAgy = toolName
                    }
                    return denial
                }
                let output: Any? = errorMessage ?? denial ?? toolInfo?["output"]
                let completed = ToolActivityFactory.complete(
                    starting,
                    id: toolID,
                    toolName: toolName,
                    success: state == "DONE" && !hasError && denial == nil
                        && !Self.commandFailed(toolName: toolName, output: output),
                    output: output
                )
                callback(.activity(completed))
                if stepType == "tool" { checkToolWasHooked(toolName) }
            }
        }
    }

    private func handleSubagentUpdate(
        _ subagents: [[String: Any]],
        state: String,
        stepIndex: Int?,
        toolInfo: [String: Any]?,
        callback: (BackendEvent) -> Void
    ) {
        let paramSpecs = ((toolInfo?["parameters"] as? [String: Any])?["Subagents"] as? [[String: Any]]) ?? []
        let singleParams = toolInfo?["parameters"] as? [String: Any]
        let errorValue = toolInfo?["error"]
        let hasError = (errorValue != nil && !(errorValue is NSNull))
        let outputText = toolInfo?["output"] as? String
        let isAsyncSpawn = outputText?.contains("Created the following subagent") == true

        for (idx, item) in subagents.enumerated() {
            let fallbackID = stepIndex.map { "subagent-\($0)-\(idx)" } ?? "subagent-\(idx)"
            let rawID = (item["conversation_id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawID?.isEmpty == false ? rawID : nil)
                ?? Self.extractSpawnedConversationID(from: outputText)
                ?? fallbackID
            let role = (item["role"] as? String)
                ?? (idx < paramSpecs.count ? paramSpecs[idx]["Role"] as? String : nil)
                ?? (singleParams?["Role"] as? String)
                ?? ""
            let typeName = (item["type_name"] as? String)
                ?? (idx < paramSpecs.count ? paramSpecs[idx]["TypeName"] as? String : nil)
                ?? (singleParams?["TypeName"] as? String)
                ?? "subagent"
            let prompt = (idx < paramSpecs.count ? paramSpecs[idx]["Prompt"] as? String : nil)
                ?? (singleParams?["Prompt"] as? String)

            stateLock.lock()
            if id != fallbackID {
                activeSubagents.removeValue(forKey: fallbackID)
                activeSubagentChildren.removeValue(forKey: fallbackID)
            }
            var info = activeSubagents[id] ?? SubagentInfo(
                agentID: id,
                name: role.isEmpty ? typeName : role,
                agentType: typeName,
                summary: SubagentInfo.clipped(prompt ?? "", limit: 400) ?? "",
                status: .running,
                startedAt: Date()
            )
            info.agentID = id
            if !role.isEmpty { info.name = role }
            if !typeName.isEmpty { info.agentType = typeName }
            if let prompt, !prompt.isEmpty,
               info.summary.isEmpty || info.summary.hasPrefix("Created the following subagent") {
                info.summary = SubagentInfo.clipped(prompt, limit: 400) ?? ""
            }
            var children = activeSubagentChildren[id] ?? []
            _ = AntigravitySubagentTranscript.hydrate(&info, children: &children, forceComplete: false)

            if state == "DONE" {
                if hasError {
                    info.status = .failed
                    info.finishedAt = Date()
                    activeSubagents.removeValue(forKey: id)
                    activeSubagentChildren.removeValue(forKey: id)
                } else if isAsyncSpawn {
                    // `invoke_subagent` returns immediately after spawning the background agent;
                    // keep tracking its transcript until it finishes or the parent turn ends.
                    if info.status != .completed && info.status != .failed {
                        info.status = .running
                        activeSubagents[id] = info
                        activeSubagentChildren[id] = children
                    } else {
                        activeSubagents.removeValue(forKey: id)
                        activeSubagentChildren.removeValue(forKey: id)
                    }
                } else {
                    info.status = .completed
                    info.finishedAt = info.finishedAt ?? Date()
                    if let outputText, !outputText.isEmpty,
                       let clipped = SubagentInfo.clipped(outputText, limit: 400) {
                        info.summary = clipped
                    }
                    activeSubagents.removeValue(forKey: id)
                    activeSubagentChildren.removeValue(forKey: id)
                }
            } else {
                info.status = .running
                activeSubagents[id] = info
                activeSubagentChildren[id] = children
            }
            let shouldPoll = !activeSubagents.isEmpty && turnInFlight && !turnCompleted
            stateLock.unlock()

            let activity = Self.subagentActivity(for: info, children: children)
            callback(.activity(activity))
            if state == "ACTIVE" || info.status == .running {
                callback(.status("Running \(info.displayName)"))
            }
            if shouldPoll {
                ensureTurnPollTimer()
            }
        }
    }

    private static func extractSpawnedConversationID(from output: String?) -> String? {
        guard let output, output.contains("conversationId") else { return nil }
        guard let start = output.firstIndex(of: "{"),
              let end = output.lastIndex(of: "}") else { return nil }
        let jsonSlice = String(output[start...end])
        guard let data = jsonSlice.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let cid = (obj["conversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !cid.isEmpty else {
            return nil
        }
        return cid
    }

    // MARK: - Turn Polling & Root Transcript Sync

    private func ensureTurnPollTimer() {
        stateLock.lock()
        guard turnPollTimer == nil, turnInFlight, !turnCompleted else {
            stateLock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: ioQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            self?.pollTurn()
        }
        turnPollTimer = timer
        stateLock.unlock()
        timer.resume()
    }

    private func stopTurnPollTimer() {
        let timer: DispatchSourceTimer? = stateLock.withLock {
            defer { turnPollTimer = nil }
            return turnPollTimer
        }
        timer?.cancel()
    }

    private func pollTurn() {
        guard let callback = stateLock.withLock({ turnInFlight && !turnCompleted ? turnEventCallback : nil }) else {
            stopTurnPollTimer()
            return
        }
        syncRootTranscript(callback: callback)
        pollActiveSubagents()
    }

    private func pollActiveSubagents() {
        stateLock.lock()
        guard turnInFlight, !turnCompleted, let callback = turnEventCallback, !activeSubagents.isEmpty else {
            stateLock.unlock()
            return
        }
        let currentIDs = Array(activeSubagents.keys)
        stateLock.unlock()

        var updates: [ToolActivity] = []
        for id in currentIDs {
            stateLock.lock()
            guard var info = activeSubagents[id] else {
                stateLock.unlock()
                continue
            }
            var children = activeSubagentChildren[id] ?? []
            stateLock.unlock()

            let changed = AntigravitySubagentTranscript.hydrate(&info, children: &children, forceComplete: false)
            guard changed else { continue }

            stateLock.lock()
            if info.status == .completed || info.status == .failed {
                activeSubagents.removeValue(forKey: id)
                activeSubagentChildren.removeValue(forKey: id)
            } else {
                activeSubagents[id] = info
                activeSubagentChildren[id] = children
            }
            stateLock.unlock()

            updates.append(Self.subagentActivity(for: info, children: children))
        }

        for activity in updates {
            callback(.activity(activity))
        }
    }

    private func syncRootTranscript(callback: (BackendEvent) -> Void) {
        stateLock.lock()
        let sid = sessionID ?? outputSessionKey
        let customURL = customTranscriptURL
        let minStep = turnMinStepIndex
        stateLock.unlock()

        guard let url = customURL ?? AntigravitySubagentTranscript.transcriptURL(for: sid) else {
            return
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              let modDate = attrs[.modificationDate] as? Date,
              size > 0 else {
            return
        }

        stateLock.lock()
        if lastTranscriptSize == size && lastTranscriptModDate == modDate {
            stateLock.unlock()
            return
        }
        lastTranscriptSize = size
        lastTranscriptModDate = modDate
        stateLock.unlock()

        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return
        }

        let lines = text.split(whereSeparator: { $0.isNewline })
        var latestUserInputIndex: Int?

        for line in lines {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }
            let type = (obj["type"] as? String ?? "").uppercased()
            let stepIndex = obj["step_index"] as? Int ?? -1
            if type == "USER_INPUT" && stepIndex >= minStep {
                latestUserInputIndex = stepIndex
            }
        }

        let activeMin = max(minStep, latestUserInputIndex.map { $0 + 1 } ?? minStep)

        for line in lines {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }
            let type = (obj["type"] as? String ?? "").uppercased()
            guard let stepIndex = obj["step_index"] as? Int, stepIndex >= activeMin else {
                continue
            }

            if type == "PLANNER_RESPONSE" {
                let toolCalls = (obj["tool_calls"] as? [[String: Any]]) ?? []
                stateLock.lock()
                for (tIdx, tc) in toolCalls.enumerated() {
                    let toolStepIndex = stepIndex + 1 + tIdx
                    toolParentPlannerStep[toolStepIndex] = stepIndex
                    let rawArgs = (tc["args"] as? [String: Any]) ?? [:]
                    let cleaned = AntigravitySubagentTranscript.cleanTranscriptArgs(rawArgs)
                    transcriptToolArgs[toolStepIndex] = cleaned
                }

                let alreadyEmitted = emittedPlannerSteps.contains(stepIndex)
                if !alreadyEmitted {
                    emittedPlannerSteps.insert(stepIndex)
                }
                stateLock.unlock()

                if !alreadyEmitted {
                    var rawThinking = obj["thinking"] as? String ?? ""
                    let truncated = (obj["truncated_fields"] as? [String]) ?? []
                    if truncated.contains("thinking") {
                        if let full = resolveFullField(stepIndex: stepIndex, transcriptURL: url) {
                            rawThinking = full
                        }
                    }
                    let trimmedThinking = rawThinking.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedThinking.isEmpty {
                        stateLock.lock()
                        plannerStepsWithThinking.insert(stepIndex)
                        let prefix = hasEmittedThinking ? "\n\n" : ""
                        hasEmittedThinking = true
                        lastFallbackThinkingTitle = nil
                        stateLock.unlock()
                        callback(.thinkingDelta(prefix + trimmedThinking))
                    }

                    let inputTokens = (obj["input_tokens"] as? Int) ?? 0
                    let cachedTokens = (obj["cache_read_tokens"] as? Int) ?? 0
                    if inputTokens + cachedTokens > 0 {
                        // One planner step is one model call: its input, cached part included.
                        callback(.context(BackendContextUsage(
                            tokens: inputTokens + cachedTokens,
                            invocation: BackendCallUsage(input: inputTokens + cachedTokens, cached: cachedTokens,
                                                         output: obj["output_tokens"] as? Int))))
                    }
                }
            }
        }
    }

    private func resolveFullField(stepIndex: Int, transcriptURL: URL) -> String? {
        let fullURL = transcriptURL.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        guard let data = try? Data(contentsOf: fullURL),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        for line in text.split(whereSeparator: { $0.isNewline }) {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let idx = obj["step_index"] as? Int, idx == stepIndex else {
                continue
            }
            return obj["thinking"] as? String
        }
        return nil
    }

    static func latestStepIndex(in url: URL) -> Int {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return -1
        }
        var maxIndex = -1
        for line in text.split(whereSeparator: { $0.isNewline }) {
            guard let lineData = String(line).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let idx = obj["step_index"] as? Int else {
                continue
            }
            if idx > maxIndex {
                maxIndex = idx
            }
        }
        return maxIndex
    }

    func syncRootTranscriptForTesting(callback: (BackendEvent) -> Void) {
        syncRootTranscript(callback: callback)
    }

    fileprivate static func subagentActivity(for info: SubagentInfo, children: [ToolActivity] = []) -> ToolActivity {
        var activity = ToolActivity(
            id: "subagent-\(info.agentID)",
            title: info.displayName,
            toolName: "Subagent",
            state: ToolActivityState(info.status),
            input: info.summary.isEmpty ? nil : info.summary,
            output: info.latestMessage,
            fileChanges: [],
            children: children
        )
        activity.subagent = info
        return activity
    }

    private func handleResult(_ result: [String: Any], root: [String: Any]) {
        if let cid = (result["conversation_id"] as? String) ?? (root["conversation_id"] as? String),
           !cid.isEmpty {
            stateLock.withLock { sessionID = cid }
        }

        let callback = stateLock.withLock { turnInFlight && !turnCompleted ? turnEventCallback : nil }
        if let callback {
            syncRootTranscript(callback: callback)
        }

        if let usage = result["usage"] as? [String: Any] {
            let totalInput = (usage["input_tokens"] as? Int) ?? 0
            let totalOutput = (usage["output_tokens"] as? Int) ?? 0
            let totalCached = (usage["cache_read_tokens"] as? Int) ?? 0

            stateLock.lock()
            let deltaInput = max(0, totalInput - cumulativeInputTokens)
            let deltaOutput = max(0, totalOutput - cumulativeOutputTokens)
            let deltaCached = max(0, totalCached - cumulativeCachedInputTokens)
            cumulativeInputTokens = max(cumulativeInputTokens, totalInput)
            cumulativeOutputTokens = max(cumulativeOutputTokens, totalOutput)
            cumulativeCachedInputTokens = max(cumulativeCachedInputTokens, totalCached)
            stateLock.unlock()

            if let callback, deltaInput > 0 || deltaOutput > 0 || deltaCached > 0 {
                callback(.usage(BackendUsage(
                    backend: "antigravity",
                    costUSD: 0,
                    // agy counts the prompt's cached part beside `input_tokens`, not in it.
                    inputTokens: deltaInput + deltaCached,
                    outputTokens: deltaOutput,
                    cachedInputTokens: deltaCached,
                    reportsInput: usage["input_tokens"] is Int,
                    reportsOutput: usage["output_tokens"] is Int,
                    reportsCached: usage["cache_read_tokens"] is Int
                )))
                callback(.context(BackendContextUsage(tokens: deltaInput)))
            }
        }

        let streamedEmpty = stateLock.withLock { turnStreamedText.isEmpty }
        if let response = result["response"] as? String, !response.isEmpty {
            if streamedEmpty {
                stateLock.withLock { turnStreamedText = response; refusedByAgy = nil }
                callback?(.textDelta(response))
            } else {
                let alreadyHas = stateLock.withLock { turnStreamedText.hasSuffix(response) }
                if !alreadyHas {
                    let prefix = stateLock.withLock { turnStreamedText.hasSuffix("\n\n") ? "" : (turnStreamedText.hasSuffix("\n") ? "\n" : "\n\n") }
                    let full = prefix + response
                    stateLock.withLock { turnStreamedText += full; refusedByAgy = nil }
                    callback?(.textDelta(full))
                }
            }
        }

        let status = (result["status"] as? String ?? "SUCCESS").uppercased()
        let finishedReason = (result["finished_reason"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch status {
        case "SUCCESS", "CANCELED", "INTERRUPTED":
            if let tool = stateLock.withLock({ refusedByAgy }) {
                Log.write("antigravity: agy refused \(tool) by its own permission check and ended the turn (\(status))")
                finishTurn(TurnEnd(reason: .denied, code: "permission_check",
                                   message: "Antigravity's own permission check refused \(tool) and ended the turn."))
                return
            }
            finishTurn(Self.turnEnd(status: status, finishedReason: finishedReason, message: result["error"] as? String ?? ""))
        case "WAITING", "RUNNING":
            break
        default:
            let errText = (result["error"] as? String)
                ?? (result["response"] as? String)
                ?? "Antigravity ended with status \(status)."
            finishTurn(Self.turnEnd(status: status, finishedReason: finishedReason, message: errText), failure: errText)
        }
    }

    /// The error of a tool step that agy itself refused ("permission check failed for read_file …:
    /// user denied permission for …"), as opposed to one Cantrip's hook refused.
    static func isPermissionRefusal(_ error: String?) -> Bool {
        error?.lowercased().contains("user denied permission") == true
    }

    /// Why agy says the turn ended. `finished_reason` is print_timeout, interrupted or error, and
    /// left out on a normal finish; `error` alone says nothing more than its message does.
    static func turnEnd(status: String, finishedReason: String?, message: String) -> TurnEnd {
        let code = finishedReason ?? (status == "SUCCESS" ? nil : status)
        switch (finishedReason, status) {
        case ("print_timeout", _): return TurnEnd(reason: .timedOut, code: code, message: message)
        case ("interrupted", _), (_, "CANCELED"), (_, "INTERRUPTED"): return TurnEnd(reason: .cancelled, code: code, message: message)
        case (nil, "SUCCESS"): return .finished
        default: return .stated(nil, code: code, message: message)
        }
    }

    // MARK: - Attachment Staging

    private func outputFolderID() -> String {
        stateLock.withLock { sessionID ?? outputSessionKey }
    }

    /// Copies the prompt's pictures into the session's output folder and names the copies instead.
    func stagePromptAttachments(in prompt: String, workdir: String) -> String {
        let paths = AttachedImageNote.pathRanges(in: prompt)
        guard !paths.isEmpty else { return prompt }
        let fm = FileManager.default
        let destinationDir = RemoteGeneratedImages.sourceRoot
            .appendingPathComponent("agy-attachments/\(outputFolderID())", isDirectory: true)
        try? fm.createDirectory(at: destinationDir, withIntermediateDirectories: true)

        var rewritten = prompt
        // Last first, so the earlier ranges stay valid.
        for range in paths.reversed() {
            let sourceURL = URL(fileURLWithPath: String(prompt[range]))
            let targetURL = destinationDir.appendingPathComponent(sourceURL.lastPathComponent)
            if sourceURL.standardizedFileURL != targetURL.standardizedFileURL {
                try? fm.removeItem(at: targetURL)
                try? fm.copyItem(at: sourceURL, to: targetURL)
            }
            if fm.fileExists(atPath: targetURL.path) { rewritten.replaceSubrange(range, with: targetURL.path) }
        }
        return rewritten
    }

    // MARK: - PreToolUse Hook

    /// A finished tool step agy never asked the hook about means the hook isn't in effect (its
    /// entry was removed or disabled, say), so the session stops instead of running unchecked.
    private func checkToolWasHooked(_ toolName: String) {
        let bypassed = stateLock.withLock { () -> Bool in
            guard hookServer != nil else { return false }
            hookedToolSteps += 1
            return hookedToolSteps > hookRequestCount
        }
        guard bypassed else { return }
        Log.write("antigravity: \(toolName) ran without a PreToolUse hook request; stopping")
        stopProcessAndCleanUp()
        finishTurn(.denied, failure:
            "Antigravity ran \(toolName) without asking Cantrip first, so Cantrip stopped it. Check that "
                + "\(AntigravityHook.configFile.path) still has an enabled \"\(AntigravityHook.entryName)\" entry."
        )
    }

    private func stopHookServer() {
        let server = stateLock.withLock { () -> AntigravityHookServer? in
            defer { hookServer = nil }
            return hookServer
        }
        server?.stop()
    }

    static func deniedKey(tool: String, arguments: [String: Any]) -> String {
        let target = arguments["CommandLine"] ?? arguments["Path"] ?? arguments["TargetFile"]
            ?? arguments["AbsolutePath"] ?? arguments["file_path"] ?? arguments["filePath"] ?? ""
        return "\(tool)|\(target)"
    }

    /// agy finishes a shell step that couldn't start or exited non-zero like any other; its output says so.
    static func commandFailed(toolName: String, output: Any?) -> Bool {
        guard toolName == "run_command", let text = output as? String else { return false }
        if text.hasPrefix("Command failed to run") { return true }
        guard let match = text.range(of: #"^Command exited with code (-?\d+)"#, options: .regularExpression) else { return false }
        return !text[match].hasSuffix(" 0")
    }

    private func handleHookRequest(
        _ request: [String: Any],
        policy: HookPolicy,
        respond reply: @escaping AntigravityHookServer.Respond
    ) {
        let toolCall = request["toolCall"] as? [String: Any]
        guard let toolName = toolCall?["name"] as? String, !toolName.isEmpty else {
            reply("deny", "Cantrip couldn't read this tool call.")
            return
        }
        let args = (toolCall?["args"] as? [String: Any]) ?? [:]
        let cleanedArgs = AntigravitySubagentTranscript.cleanTranscriptArgs(args)
        // agy reports a refused call as a finished step with no output; remember why it was refused.
        let respond: AntigravityHookServer.Respond = { [weak self] decision, reason in
            if decision == "deny", let self {
                let key = Self.deniedKey(tool: toolName, arguments: cleanedArgs)
                self.stateLock.withLock { self.deniedTools[key] = reason ?? "Cantrip refused this call." }
            }
            reply(decision, reason)
        }

        stateLock.lock()
        hookRequestCount += 1
        latestHookToolArgs[toolName] = cleanedArgs
        let workdir = activeWorkdir
        let callback = turnEventCallback
        stateLock.unlock()

        if policy == .readOnly {
            if AntigravityHook.isReadOnly(tool: toolName, arguments: args) {
                respond("allow", nil)
            } else {
                respond("deny", "Read-only session: look and report, but don't change anything.")
            }
            return
        }

        let action = CantripHomeActionRequest(antigravityTool: toolName, input: args)
        let approval = CantripHomeApproval.chosen(for: .antigravity, settings: settings)
        let hookCtx = CantripHookContext(
            tabID: tabID,
            workdir: workdir,
            backend: BackendKind.antigravity.rawValue,
            tabKind: guardrail != nil ? "home" : "regular"
        )
        let evaluation = AgentPolicyGate.decideWithHooks(
            action, guardrail: guardrail, approval: approval,
            label: guardrailLabel, workdir: workdir,
            context: WorkspaceSandboxRuntimeRegistry.shared.policyContext(for: tabID, workdir: workdir),
            privacy: PrivacyRunRestrictions.restriction(for: self),
            agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
            consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID),
            hookContext: hookCtx
        )
        if let rewritten = evaluation.updatedCommand, !rewritten.isEmpty, rewritten != action.command {
            let reason = "A Cantrip hook requires rewriting this command before running. Re-run with: \(rewritten)"
            callback?(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: "Cantrip hook (modifyInput)")))
            callback?(.approval(BackendApproval(tool: toolName, decision: "denied", decidedBy: "Cantrip hook (modifyInput)")))
            respond("deny", reason)
            return
        }
        let outcome = evaluation.outcome
        switch outcome {
        case .deny(let reason, let by):
            Log.write("antigravity: \(by) blocked \(toolName): \(reason)")
            callback?(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
            callback?(.approval(BackendApproval(tool: toolName, decision: "denied", decidedBy: by)))
            respond("deny", reason)
        case .allow where guardrail == nil && approval != .automatic && !outcome.explicitlyAllowed
            && AntigravityHook.isReadOnly(tool: toolName, arguments: args):
            // A read no rule covers: agy's own policy decides, as before the agent policy.
            respond("allow", nil)
        case .allow(let by):
            callback?(.approval(BackendApproval(tool: toolName, decision: "approved", decidedBy: by)))
            respond("auto_approve", nil)
        case .prompt where AntigravityHook.isReadOnly(tool: toolName, arguments: args):
            respond("allow", nil)
        case .prompt:
            promptUserForHookTool(
                toolName: toolName,
                title: "Allow Antigravity to run \(toolName)?",
                detail: ToolActivityFactory.detailText(args) ?? toolName,
                scope: nil,
                callback: callback,
                respond: respond
            )
        case .ask(let title, let detail, let scope, _, _):
            let alreadyApproved = stateLock.withLock { approvedGuardrailScopes.contains(scope) }
            if alreadyApproved {
                callback?(.approval(BackendApproval(tool: toolName, decision: "approved", decidedBy: "Earlier approval")))
                respond("auto_approve", nil)
            } else {
                promptUserForHookTool(toolName: toolName, title: title, detail: detail, scope: scope,
                                      callback: callback, respond: respond)
            }
        }
    }

    private func promptUserForHookTool(
        toolName: String,
        title: String,
        detail: String,
        scope: String?,
        callback: ((BackendEvent) -> Void)?,
        respond: @escaping AntigravityHookServer.Respond
    ) {
        guard let callback else {
            respond("deny", "No one is here to approve this right now.")
            return
        }
        let request = BackendInputRequest(
            kind: .approval,
            source: guardrail != nil ? "Cantrip Home" : "Antigravity",
            title: title,
            detail: detail,
            // agy gives up on its hook after `AntigravityHook.timeout`; close the prompt just before.
            lifetime: TimeInterval(AntigravityHook.timeout - 15)
        ) { [weak self] answer in
            if answer.decision == .unanswered {
                respond("deny", "The user hasn't answered this approval yet (unanswered, not declined), so it was skipped. "
                    + "Say so in your reply and ask again if it's still needed.")
            } else if answer.decision == .approve {
                if let scope, !scope.isEmpty {
                    self?.stateLock.withLock {
                        _ = self?.approvedGuardrailScopes.insert(scope)
                    }
                }
                callback(.approval(BackendApproval(
                    tool: toolName,
                    decision: "approved",
                    decidedBy: "User"
                )))
                respond("auto_approve", nil)
            } else {
                callback(.approval(BackendApproval(
                    tool: toolName,
                    decision: "denied",
                    decidedBy: "User"
                )))
                respond("deny", "The user denied this action in Cantrip. Skip it and continue if possible.")
            }
        }
        registerInputRequest(request)
        callback(.inputRequired(request))
    }

    // MARK: - Pending Input Requests

    private func registerInputRequest(_ request: BackendInputRequest) {
        let id = request.snapshot.id
        stateLock.withLock { pendingInputRequests[id] = request }
        request.onResolved = { [weak self] in
            _ = self?.stateLock.withLock { self?.pendingInputRequests.removeValue(forKey: id) }
        }
    }

    private func cancelPendingInputRequests() {
        let requests = stateLock.withLock { () -> [BackendInputRequest] in
            let current = Array(pendingInputRequests.values)
            pendingInputRequests.removeAll()
            return current
        }
        requests.forEach { $0.cancel() }
    }
}

// MARK: - Antigravity Subagent Transcript Hydration

/// Reads and caches `~/.gemini/antigravity-cli/brain/<agentID>/.system_generated/logs/transcript.jsonl`
/// so background subagents spawned by `invoke_subagent` report their real runtime status, elapsed
/// duration, token usage, tool call steps, reasoning blocks, and final synthesis message.
enum AntigravitySubagentTranscript {
    struct Snapshot: Equatable {
        var startedAt: Date?
        var lastStepAt: Date?
        var summary: String?
        var tokens: Int = 0
        var children: [ToolActivity] = []
        var reasoning: [String] = []
        var intent: String?
        var latestMessage: String?
        var isCompleted: Bool = false
        var hasError: Bool = false
    }

    private struct CacheEntry {
        let fileSize: UInt64
        let modDate: Date
        let snapshot: Snapshot
    }

    private static let lock = NSLock()
    private static var cache: [String: CacheEntry] = [:]

    private static let conversationLinkRegex = try! NSRegularExpression(
        pattern: #"\[([^\[\]\n]{1,200})\]\(conversation://([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\)"#
    )

    /// Reconstructs subagent activities from `conversation://<uuid>` references in an assistant
    /// message when runtime activities were not persisted across a Cantrip restart.
    static func reconstructedActivities(fromText text: String) -> [ToolActivity] {
        guard text.contains("](conversation://") else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        var seen = Set<String>()
        var result: [ToolActivity] = []
        for match in conversationLinkRegex.matches(in: text, range: whole) {
            guard let labelRange = Range(match.range(at: 1), in: text),
                  let idRange = Range(match.range(at: 2), in: text) else { continue }
            let agentID = String(text[idRange]).lowercased()
            guard !seen.contains(agentID), transcriptURL(for: agentID) != nil else { continue }
            seen.insert(agentID)
            let rawName = String(text[labelRange])
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var info = SubagentInfo(
                agentID: agentID,
                name: rawName.isEmpty ? "Subagent" : rawName,
                agentType: "self",
                summary: "",
                status: .completed,
                startedAt: Date()
            )
            var children: [ToolActivity] = []
            _ = hydrate(&info, children: &children, forceComplete: true)
            result.append(AntigravityBackend.subagentActivity(for: info, children: children))
        }
        return result
    }

    static func enriched(_ activity: ToolActivity) -> ToolActivity {
        var activity = activity
        if activity.subagent == nil,
           activity.id.hasPrefix("subagent-"),
           activity.toolName == "Subagent" {
            let agentID = String(activity.id.dropFirst("subagent-".count))
            activity.subagent = SubagentInfo(
                agentID: agentID,
                name: activity.title,
                agentType: "self",
                summary: activity.input ?? "",
                status: activity.state == .running ? .running : .completed,
                startedAt: Date()
            )
        }
        guard var info = activity.subagent, !info.agentID.isEmpty else { return activity }
        var children = activity.children
        let forceComplete = !info.isActive
        guard hydrate(&info, children: &children, forceComplete: forceComplete)
                || children.count != activity.children.count
                || info != activity.subagent else {
            return activity
        }
        activity.subagent = info
        activity.children = children
        activity.state = ToolActivityState(info.status)
        if !info.summary.isEmpty { activity.input = info.summary }
        if let latest = info.latestMessage { activity.output = latest }
        return activity
    }

    @discardableResult
    static func hydrate(
        _ info: inout SubagentInfo,
        children: inout [ToolActivity],
        forceComplete: Bool
    ) -> Bool {
        guard let snap = snapshot(for: info.agentID) else { return false }
        let beforeInfo = info
        let beforeChildren = children

        if let started = snap.startedAt {
            info.startedAt = started
        }
        if let summary = snap.summary,
           !summary.isEmpty,
           info.summary.isEmpty || info.summary.hasPrefix("Created the following subagent") {
            info.summary = summary
        }
        if snap.tokens > 0 {
            info.tokens = snap.tokens
        }
        if !snap.children.isEmpty {
            children = snap.children
            info.toolCalls = snap.children.count
        }
        if !snap.reasoning.isEmpty {
            info.reasoning = snap.reasoning
        }
        if let intent = snap.intent, !intent.isEmpty {
            info.intent = intent
        }
        if let latest = snap.latestMessage, !latest.isEmpty {
            info.latestMessage = latest
        }
        if snap.hasError {
            info.status = .failed
            info.finishedAt = snap.lastStepAt ?? info.finishedAt ?? Date()
        } else if snap.isCompleted || forceComplete {
            info.status = .completed
            info.finishedAt = snap.lastStepAt ?? info.finishedAt ?? Date()
        }
        return info != beforeInfo || children != beforeChildren
    }

    fileprivate static func transcriptURL(for agentID: String) -> URL? {
        let trimmed = agentID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains("..") else { return nil }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = [
            home.appendingPathComponent(".gemini/antigravity-cli/brain/\(trimmed)/.system_generated/logs/transcript.jsonl"),
            home.appendingPathComponent(".gemini/antigravity/brain/\(trimmed)/.system_generated/logs/transcript.jsonl"),
        ]
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private static func snapshot(for agentID: String) -> Snapshot? {
        guard let url = transcriptURL(for: agentID),
              let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              let modDate = attrs[.modificationDate] as? Date,
              size > 0 else {
            return nil
        }

        lock.lock()
        if let cached = cache[agentID], cached.fileSize == size, cached.modDate == modDate {
            lock.unlock()
            return cached.snapshot
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        let parsed = parseTranscript(text, agentID: agentID)
        lock.lock()
        cache[agentID] = CacheEntry(fileSize: size, modDate: modDate, snapshot: parsed)
        lock.unlock()
        return parsed
    }

    private static func parseTranscript(_ text: String, agentID: String) -> Snapshot {
        var snap = Snapshot()
        let iso = ISO8601DateFormatter()
        let lines = text.split(whereSeparator: \.isNewline)

        var pendingToolIndices: [Int] = []
        var sentMessageToParent = false
        var lastStepWasFinalResponse = false

        for rawLine in lines {
            guard let lineData = String(rawLine).data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                continue
            }

            let stepIndex = obj["step_index"] as? Int ?? snap.children.count
            let type = (obj["type"] as? String ?? "").uppercased()
            let status = (obj["status"] as? String ?? "").uppercased()
            if let createdStr = obj["created_at"] as? String,
               let date = iso.date(from: createdStr) {
                if snap.startedAt == nil { snap.startedAt = date }
                snap.lastStepAt = date
            }

            if type == "SYSTEM_MESSAGE", snap.summary == nil,
               let content = obj["content"] as? String,
               let range = content.range(of: "content=") {
                var body = String(content[range.upperBound...])
                if let endRange = body.range(of: "</SYSTEM_MESSAGE>") {
                    body = String(body[..<endRange.lowerBound])
                }
                body = body.trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty {
                    snap.summary = SubagentInfo.clipped(body, limit: 400)
                }
            }

            if type == "PLANNER_RESPONSE" {
                let inputTokens = (obj["input_tokens"] as? Int) ?? 0
                let outputTokens = (obj["output_tokens"] as? Int) ?? 0
                snap.tokens += inputTokens + outputTokens

                if let thinking = obj["thinking"] as? String {
                    let trimmed = thinking.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        snap.reasoning.append(trimmed)
                        if let title = ReasoningStep.steps(from: [trimmed]).last?.title {
                            snap.intent = title
                        }
                    }
                }

                let toolCalls = (obj["tool_calls"] as? [[String: Any]]) ?? []
                pendingToolIndices.removeAll()

                if !toolCalls.isEmpty {
                    lastStepWasFinalResponse = false
                    for (tIdx, tc) in toolCalls.enumerated() {
                        let toolName = (tc["name"] as? String) ?? "Tool"
                        let rawArgs = (tc["args"] as? [String: Any]) ?? [:]
                        let cleanedArgs = cleanTranscriptArgs(rawArgs)

                        if toolName == "send_message",
                           let msg = cleanedArgs["Message"] as? String,
                           !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            snap.latestMessage = TabMentions.stripConversationLinks(msg)
                            sentMessageToParent = true
                        }

                        var activity = ToolActivityFactory.start(
                            id: "sub-\(agentID.prefix(8))-\(stepIndex)-\(tIdx)",
                            toolName: toolName,
                            arguments: cleanedArgs
                        )
                        if status == "DONE" {
                            activity.state = .succeeded
                        } else if status == "ERROR" {
                            activity.state = .failed
                        }
                        snap.intent = activity.title
                        pendingToolIndices.append(snap.children.count)
                        snap.children.append(activity)
                    }
                } else if let content = obj["content"] as? String {
                    let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        if snap.latestMessage == nil {
                            snap.latestMessage = TabMentions.stripConversationLinks(trimmed)
                        }
                        if status == "DONE" {
                            lastStepWasFinalResponse = true
                        }
                    }
                }
            } else if type == "GENERIC" {
                let output = obj["content"] ?? obj["error"]
                let hasError = obj["error"] != nil && !(obj["error"] is NSNull)
                if let idx = pendingToolIndices.first, idx < snap.children.count {
                    pendingToolIndices.removeFirst()
                    let existing = snap.children[idx]
                    snap.children[idx] = ToolActivityFactory.complete(
                        existing,
                        id: existing.id,
                        toolName: existing.toolName,
                        success: !hasError && status != "ERROR",
                        output: output
                    )
                }
            }
        }

        snap.isCompleted = sentMessageToParent || lastStepWasFinalResponse
        return snap
    }

    fileprivate static func cleanTranscriptArgs(_ raw: [String: Any]) -> [String: Any] {
        var cleaned: [String: Any] = [:]
        for (key, value) in raw {
            if let str = value as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"",
                   let data = trimmed.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(String.self, from: data) {
                    cleaned[key] = decoded
                } else {
                    cleaned[key] = str
                }
            } else {
                cleaned[key] = value
            }
        }
        return cleaned
    }
}

extension AntigravityBackend: CodeModePolicySource {
    var codeModePolicy: CodeModePolicy {
        CodeModePolicy(guardrail: guardrail, approval: .chosen(for: .antigravity, settings: settings), label: guardrailLabel,
                       workdir: stateLock.withLock { activeWorkdir }, privacy: PrivacyRunRestrictions.restriction(for: self),
                       agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
                       consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID))
    }
}
