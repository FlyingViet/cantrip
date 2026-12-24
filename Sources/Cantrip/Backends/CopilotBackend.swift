import Foundation

/// One SDK session per tab, with native immediate delivery during an active turn.
/// A lost runtime is replaced and its Copilot session resumed. A prompt is resent only when
/// nothing of its turn (text, tools, approvals, steering) reached the user, and only once.
final class CopilotBackend: Backend, CantripHomeGuardedBackend {
    var modelOverride: String?
    var effortOverride: String?
    var contextTierOverride: String?
    /// MCP servers this session doesn't start and tools it hides (scheduled Home task runs).
    var disabledMcpServers: [String]?
    var excludedTools: [String]?
    /// Tool count above which MCP tools load on demand through tool search (runtime default 30).
    var toolDeferThreshold: Int?
    /// Attended Cantrip Home's static protocol, kept in the system instructions so it is sent once
    /// per session and survives compaction; each message then carries only that turn's data.
    var homeProtocol: String?
    /// Replaces Copilot's default system prompt (used by Full-Duplex Voice).
    var systemPromptOverride: String?
    /// Explicitly disables Copilot toolSearch (used by Full-Duplex Voice with lean MCPs).
    var toolSearchDisabled = false
    var readOnly = false
    /// Tools on or off whatever Settings say (a `tab ask` question's child: on, its guardrail decides).
    var allowToolsOverride: Bool?
    /// Receives each CLI session ID this backend runs on (called on the backend queue).
    var onAgentSession: ((String) -> Void)?
    var onHomeContextLoss: (() -> Void)?
    private let settings = AppSettings.shared
    private let queue = DispatchQueue(label: "copilot-backend")
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var parser = CopilotJSONStreamParser(canCancelSubagents: true)
    private var configuration: Configuration?
    private var runID: String?
    private var onEvent: ((BackendEvent) -> Void)?
    private let availabilityLock = NSLock()
    private var injectionAvailable = false
    /// Whether the running session was opened with the `task` tool (fixed until the runtime restarts).
    private var sessionHasSubagents = false
    /// Background agents or commands of the session are still going (kept under `availabilityLock`,
    /// refreshed whenever the stream reports a step or a finished command).
    private var liveBackgroundWork = false
    private var ready = false {
        didSet { availabilityLock.withLock { injectionAvailable = ready } }
    }
    private var idle = false
    private var deliveries: [String: (MidTurnDelivery) -> Void] = [:]
    private var appRequests: [String: (Result<[String: Any], Error>) -> Void] = [:]
    private var cancelRequests: [String: (Result<Bool, Error>) -> Void] = [:]
    private var inputRequests: [String: BackendInputRequest] = [:]
    private var askpass: RemoteAskpass?
    private let bridgeScript: String
    private let guardrailLock = NSLock()
    private var storedGuardrail: CantripHomeGuardrail?
    private var storedGuardrailLabel = "Cantrip Home"
    /// Actions the user approved during the current turn (queue-owned).
    private var approvedScopes: Set<String> = []
    /// The Copilot CLI runtime has crashed (stack overflow) on the first request after
    /// 9.5-19 hours idle, while reuse after up to 8 hours was fine. A runtime idle this long
    /// is restarted before reuse, resuming the same Copilot session.
    var idleRuntimeLimit: TimeInterval = 2 * 60 * 60
    /// A healthy idle runtime accepts a prompt in well under a second.
    var reusedStartupLimit: TimeInterval = 30
    /// New runtimes accepted prompts within about 5 seconds; resuming a long session takes longer.
    var newRuntimeStartupLimit: TimeInterval = 60
    /// Idle time before the runtime (0.5-3 GB) is stopped to free memory; nil reads Settings.
    /// The next prompt resumes the same Copilot session in a new runtime, about 3 s slower.
    var idleRuntimeReleaseDelay: TimeInterval?
    /// How often a runtime kept alive by a running command is checked again.
    var idleRuntimeRecheckInterval: TimeInterval = 5 * 60
    /// Queue-owned copy of the release delay in effect when the last turn started.
    private var releaseDelay: TimeInterval = 0
    /// The Copilot CLI process under the bridge, as the bridge reports it.
    private var runtimePID: pid_t?
    /// The runtime's children when its session opened: MCP servers and extensions.
    private var runtimeBaseline: Set<CopilotRuntimeActivity.ProcessKey> = []
    private var activityRequests: [String: (Result<[String], Error>) -> Void] = [:]
    private var keptForWork: String?
    /// Queue-owned startup state that lets a lost runtime be replaced without losing the prompt.
    private struct Attempt {
        let request: BackendRequest
        let config: Configuration
        let number: Int
        let newRuntime: Bool
        let startedAt: Date
        var accepted = false
        /// Copilot said the plan is used up: the failure that follows isn't a broken runtime.
        var usageLimited = false
        /// Text, reasoning, tool activity, approvals or steering reached this turn. Replaying it
        /// could repeat work, so a lost runtime then ends the turn instead of retrying.
        var visibleOutput = false
        /// When a start that hasn't replied counts as stalled. Moves once the CLI probe finishes.
        var startupDeadline: Date?
    }
    /// Why the turn that is finishing ended.
    private var turnEnd = TurnEnd.finished
    private var attempt: Attempt?
    /// The Copilot session this tab last ran, and the one to resume in the next new runtime.
    private var agentSessionID: String?
    private var resumeTarget: (sessionID: String, config: Configuration)?
    private var lastTurnEnded: Date?
    /// How many of the tab's completed turns the session has seen; turns past it (answered by
    /// another backend) are carried in front of the next prompt.
    private var seenTurns: Int?
    private var sessionIdentity: String?
    private let storageLock = NSLock()
    private var storedSessionKey: String?
    /// Where the tab saves its session so it resumes after Cantrip restarts (nil: never saved,
    /// as in private tabs and Home's background runs).
    var sessionStorageKey: String? {
        get { storageLock.withLock { storedSessionKey } }
        set { storageLock.withLock { storedSessionKey = newValue } }
    }

    var guardrail: CantripHomeGuardrail? {
        get { guardrailLock.withLock { storedGuardrail } }
        set { guardrailLock.withLock { storedGuardrail = newValue } }
    }

    /// A child tab's shared-resource rules, consulted before Cantrip's policy for shell commands:
    /// `decide` once (proceed or deny), `status` while it waits.
    typealias ChildPolicy = (CantripHomeActionRequest, @escaping (ChildPolicyVerdict) -> Void,
                             @escaping (String) -> Void) -> Void
    private var storedChildPolicy: ChildPolicy?
    var childPolicy: ChildPolicy? {
        get { guardrailLock.withLock { storedChildPolicy } }
        set { guardrailLock.withLock { storedChildPolicy = newValue } }
    }

    var guardrailLabel: String {
        get { guardrailLock.withLock { storedGuardrailLabel } }
        set { guardrailLock.withLock { storedGuardrailLabel = newValue } }
    }

    /// The tab this runtime serves: its shell commands see `CANTRIP_TAB_ID` (`cantrip tab ask`).
    var tabID: UUID?

    struct Configuration: Equatable {
        let command: String
        let workdir: String
        let model: String
        let effort: String
        let contextTier: String
        let allowTools: Bool
        let readOnly: Bool
        var autoApprove = true
        var allowSubagents = true
        var mcpApps = true
        /// Cantrip Home sessions route every tool request through the host's action policy.
        var guardrail: String?
        /// Other tabs route every tool request through Cantrip's agent policy too.
        var policy = false
        /// Enables host-side post-edit LSP diagnostics via Copilot's `onPostToolUse` hook on coding tabs.
        var postEditDiagnostics = false
        /// Effective Seatbelt sandbox mode for this tab ("off", "workspace-write", "workspace-write-offline").
        var sandboxMode: String = WorkspaceSandboxMode.off.rawValue
        var disabledMcpServers: [String]?
        var excludedTools: [String]?
        var toolDeferThreshold: Int?
        var toolSearchDisabled = false
        var homeProtocol: String?
        var systemPromptOverride: String?
        /// Rules Cantrip keeps for the folder (part of the configuration, so an edit restarts the runtime).
        var folderRules: String?
        /// The workdir's environment profile (a change restarts the runtime, which resumes).
        var environmentFingerprint: String?
        /// The share of the context window at which the session starts compacting in the background
        /// (the CLI's default is 0.80); set for Home chat (`homeCompactionThreshold`).
        var compactionThreshold: Double?

        /// What a saved session must still match to resume after Cantrip restarts: the settings
        /// whose change starts a new session. The rest reach a resumed session as its options.
        var resumeIdentity: String {
            [workdir, model, effort, contextTier, "\(allowTools)", "\(readOnly)", "\(autoApprove)",
             "\(allowSubagents)", "\(policy)", guardrail ?? ""].joined(separator: "\u{1F}")
        }

        var json: [String: Any] {
            var object: [String: Any] = ["command": command, "workdir": workdir, "model": model,
             "effort": effort, "contextTier": contextTier,
             "allowTools": allowTools, "readOnly": readOnly, "autoApprove": autoApprove,
             "allowSubagents": allowSubagents, "mcpApps": mcpApps,
             "systemGuidance": CopilotBackend.systemGuidance(allowSubagents: allowSubagents)
                + (homeProtocol.map { "\n\n" + $0 } ?? "") + (folderRules.map { "\n\n" + $0 } ?? "")]
            if let guardrail { object["guardrail"] = guardrail }
            if policy { object["policy"] = true }
            if postEditDiagnostics { object["postEditDiagnostics"] = true }
            if let disabledMcpServers, !disabledMcpServers.isEmpty {
                object["disabledMcpServers"] = disabledMcpServers
            }
            if let excludedTools, !excludedTools.isEmpty { object["excludedTools"] = excludedTools }
            if let toolDeferThreshold { object["toolDeferThreshold"] = toolDeferThreshold }
            if toolSearchDisabled { object["toolSearchDisabled"] = true }
            if let systemPromptOverride, !systemPromptOverride.isEmpty {
                object["systemPromptOverride"] = systemPromptOverride
            }
            if let compactionThreshold { object["compactionThreshold"] = compactionThreshold }
            object["blockedCommands"] = BackendCommandPolicy.blockedNames(family: .copilot)
            return object
        }
    }

    static func systemGuidance(allowSubagents: Bool) -> String {
        var base = previewGuidance + "\n\n" + ReplyVisibility.guidance + "\n\n"
            + CardComposer.richCardGuidance(command: TabInsight.command) + "\n\n"
            + SimulatorPool.agentGuidance(command: TabInsight.command) + "\n\n"
            + HomeUpcoming.agentGuidance(command: TabInsight.command)
        if let fleet = FleetCoordinator.agentGuidance(command: TabInsight.command) {
            base += "\n\n" + fleet
        }
        return allowSubagents ? base + "\n\n" + subagentGuidance : base
    }

    /// Appended once to the session's system message, so images reach the Remote apps.
    static let previewGuidance = RemoteGeneratedImages.agentGuidance(sessionFilesFolder: true)

    /// Appended once to the session's system message (not to every prompt).
    static let subagentGuidance = """
    Subagents cost extra tokens and time. Delegate only when that saves main-context \
    tokens or wall time: broad multi-file exploration (explore), noisy builds, tests or \
    installs where only the outcome matters (task), or genuinely independent threads run \
    in parallel. Do small lookups and edits yourself. Give each subagent a complete, \
    self-contained brief and ask for a concise result: findings with file:line, or pass/fail \
    with only the relevant errors. Don't re-read what a subagent reported or launch \
    speculative agents.

    For passive waiting after you have already started an external build, TestFlight upload, \
    download, or similar long-running job, launch one background `task` agent whose name \
    starts with `watch-`. Its only job is to wait with a bounded timeout, verify the terminal \
    result, and report it; it must not edit files or start the job again. Continue all \
    independent work immediately. Do not call `read_agent` or keep the root turn blocked only \
    to poll a `watch-` agent. When your immediate work is done, briefly tell the user the \
    watcher is continuing and finish the root turn. Cantrip keeps that run available, wakes \
    you when the watcher finishes, and asks you to read its result once so you can continue \
    from the exact point you paused. Never use the `watch-` prefix for implementation, \
    research, or other delegated work. While only `watch-*` or `side-*` agents remain, Cantrip may deliver \
    new user prompts immediately into the idle root; handle them as normal new work without \
    waiting for the watcher or describing them as queued.

    When Cantrip forwards a user message it judged independent of your current task, it asks \
    you to hand it to a background agent whose name starts with `side-`. Launch it, then keep \
    working on your current task; reply to that request in the chat when the agent finishes. \
    Like watchers, you need not block on `side-` agents: if your own work ends first, say the \
    parallel request is still running and finish the root turn, and Cantrip wakes you to \
    report its result. Use the `side-` prefix only for those forwarded requests. Wait for \
    every other background agent before finishing your reply.
    """

    init(bridgeScript: String = CopilotSessionBridge.script) {
        self.bridgeScript = bridgeScript
    }

    deinit {
        input?.closeFile()
        if let process { Self.terminate(process) }
    }

    var supportsMidTurnInjection: Bool {
        availabilityLock.withLock { injectionAvailable }
    }

    var canSteerTurns: Bool { true }

    /// Native on every count: the session bridge takes a message into a running turn, each
    /// `assistant.usage` is one call's input, and a reset drops the saved session. Read-only
    /// seats are left out, as on Claude Code.
    var turnCapabilities: BackendTurnCapabilities {
        readOnly ? .unsupported
                 : BackendTurnCapabilities(noteDelivery: .midTurn, contextUsage: .reported, sessionReset: .native, backgroundWork: .tracked)
    }
    var hasLiveBackgroundWork: Bool { availabilityLock.withLock { liveBackgroundWork } }

    var supportsParallelSubagents: Bool {
        availabilityLock.withLock { injectionAvailable && sessionHasSubagents }
    }

    /// True only on coding Project Tabs and worktree child tabs (never Home, Familiar, Voice,
    /// Specialist Agents, Private Local, or read-only sessions).
    static func enablesPostEditDiagnostics(
        allowTools: Bool,
        readOnly: Bool,
        guardrail: CantripHomeGuardrail?,
        tabID: UUID?
    ) -> Bool {
        guard LSPBridge.isEnabled, allowTools, !readOnly, guardrail == nil else { return false }
        guard let tabID else { return false }
        if tabID == ChatSession.cantripHomeID || tabID == ChatSession.familiarID
            || tabID == ChatSession.cantripHomeBackgroundID || tabID == ChatSession.privateLocalID
            || tabID == ChatSession.museID || tabID == ChatSession.watchVoiceID
            || SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID) {
            return false
        }
        return true
    }

    private func handlePostToolUse(id: String, owner: String, toolName: String, toolArgs: [String: Any]) {
        let workdir = configuration?.workdir ?? ""
        let tabKind = childPolicy != nil ? "child" : "regular"
        let tabID = self.tabID
        let argsData = try? JSONSerialization.data(withJSONObject: toolArgs)
        Task.detached(priority: .utility) { [weak self] in
            let decodedArgs = argsData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let feedback = await LSPPostEditDiagnostics.shared.collect(
                workspace: workdir,
                tabKind: tabKind,
                tool: toolName,
                arguments: decodedArgs,
                tabID: tabID
            )
            self?.queue.async { [weak self] in
                guard let self, self.runID == owner else { return }
                var reply: [String: Any] = ["kind": "postToolUseReply", "runID": owner, "id": id]
                if let feedback, !feedback.isEmpty {
                    reply["additionalContext"] = feedback
                    self.onEvent?(.activity(ToolActivity(
                        id: "lsp-post-\(UUID().uuidString)",
                        title: "LSP post-edit diagnostics",
                        toolName: "Cantrip LSP",
                        state: .succeeded,
                        input: toolName,
                        output: feedback,
                        fileChanges: []
                    )))
                }
                try? self.write(reply)
            }
        }
    }

    /// Home chat compacts once its context passes 40% of the window (about 380K of 952K tokens)
    /// instead of the CLI's 80%. Every model call in a Home turn sends the whole context, which had
    /// reached 705K tokens, and the runtime's memory grows with it (40% chosen 2026-11-19).
    static let homeCompactionThreshold = 0.4

    /// The runtime configuration the next turn uses in `workdir`.
    func configuration(workdir: String) -> Configuration {
        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        return Configuration(
            command: ToolLocator.shared.copilotCommand(configured: settings.copilotPath),
            workdir: workdir,
            model: modelOverride ?? settings.copilotModel,
            effort: effortOverride ?? settings.copilotEffort,
            contextTier: contextTierOverride ?? settings.copilotContextTier,
            allowTools: allowToolsOverride ?? (settings.copilotAllowTools || settings.allowActions),
            readOnly: readOnly, autoApprove: settings.allowActions,
            // Runs that hide the subagent tools also skip the subagent guidance.
            allowSubagents: settings.copilotAllowSubagents && excludedTools?.contains("task") != true,
            mcpApps: settings.copilotMCPApps,
            guardrail: guardrail?.rawValue,
            policy: !readOnly && guardrail == nil && (AgentPolicyGate.enforcesEverywhere || sandboxMode.isActive),
            postEditDiagnostics: Self.enablesPostEditDiagnostics(
                allowTools: allowToolsOverride ?? (settings.copilotAllowTools || settings.allowActions),
                readOnly: readOnly,
                guardrail: guardrail,
                tabID: tabID
            ),
            sandboxMode: sandboxMode.rawValue,
            disabledMcpServers: MCPBackendConfig.disabledForRun(disabledMcpServers, tab: tabID),
            excludedTools: excludedTools,
            toolDeferThreshold: toolDeferThreshold,
            toolSearchDisabled: toolSearchDisabled,
            homeProtocol: homeProtocol,
            systemPromptOverride: systemPromptOverride,
            folderRules: (systemPromptOverride == nil && !SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID))
                ? FolderInstructions().guidance(for: workdir, readsClaudeMdHere: true) : nil,
            environmentFingerprint: SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID)
                ? nil : EnvironmentProfiles.resolved(for: workdir)?.fingerprint,
            compactionThreshold: (tabID == ChatSession.cantripHomeID || tabID == ChatSession.familiarID || SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID)) ? Self.homeCompactionThreshold : nil
        )
    }

    /// Pre-launches the Copilot bridge process and initializes its session + MCP servers ahead of
    /// the first utterance (used by Full-Duplex Voice on `session.ready` to eliminate the ~3 s cold
    /// runtime start penalty on turn 1).
    func warmUp(workdir: String) {
        guard !CantripPaths.isXCTestHost else { return }
        let config = configuration(workdir: workdir)
        let releaseDelay = idleRuntimeReleaseDelay ?? TimeInterval(settings.copilotIdleReleaseMinutes * 60)
        queue.async { [weak self] in
            guard let self, self.runID == nil, self.process?.isRunning != true else { return }
            self.releaseDelay = releaseDelay
            do {
                try self.launch(config)
                try self.write(["kind": "warm", "config": config.json])
            } catch {
                Log.write("copilot: warm-up skipped (\(error.localizedDescription))")
            }
        }
    }

    func send(_ request: BackendRequest, workdir: String,
              onEvent: @escaping (BackendEvent) -> Void) {
        let config = configuration(workdir: workdir)
        let releaseDelay = idleRuntimeReleaseDelay ?? TimeInterval(settings.copilotIdleReleaseMinutes * 60)
        queue.async { [weak self] in
            guard let self else { return }
            guard self.runID == nil else {
                let message = "Copilot already has a running turn. Queue this message instead."
                BackendEvent.ending(TurnEnd(reason: .unknown, message: message), failure: message).forEach(onEvent)
                return
            }
            self.releaseDelay = releaseDelay
            self.onEvent = onEvent
            let id = UUID().uuidString
            self.runID = id
            if self.resumeTarget?.config != config { self.resumeTarget = nil }
            if self.process == nil, self.resumeTarget == nil, self.agentSessionID == nil {
                self.restoreSavedSession(config)
            }
            if self.process?.isRunning == true, self.configuration == config,
               let ended = self.lastTurnEnded, Date().timeIntervalSince(ended) >= self.idleRuntimeLimit,
               let session = self.agentSessionID {
                Log.write(String(format: "copilot: restarting a runtime idle for %.1f h before reuse", Date().timeIntervalSince(ended) / 3600))
                self.resumeTarget = (session, config)
                let old = self.stopProcess()
                self.afterExit(of: old) { [weak self] in
                    guard let self, self.runID == id, self.process == nil else { return }
                    self.begin(id, request: request, config: config, number: 1)
                }
                return
            }
            if self.configuration != config || self.process?.isRunning != true {
                self.stopProcess()
            }
            self.begin(id, request: request, config: config, number: 1)
        }
    }

    /// Writes the turn's start command, launching (or resuming in) a new runtime when none is live.
    private func begin(_ id: String, request: BackendRequest, config: Configuration, number: Int) {
        approvedScopes = []
        ready = false
        idle = false
        let carried = process == nil ? nil : parser.liveBackgroundAgents()
        parser = CopilotJSONStreamParser(canCancelSubagents: true)
        if let carried { parser.adopt(carried) }
        do {
            let request = request.forLiveSession(process == nil ? nil : agentSessionID)
            var command: [String: Any] = [
                "kind": "start", "runID": id, "config": config.json, "prompt": request.prompt,
                "userMessage": request.userMessage
            ]
            let newRuntime = process == nil
            if newRuntime, resumeTarget != nil { onHomeContextLoss?() }
            if newRuntime, let target = resumeTarget, target.config == config,
               let size = CopilotSessionHistory.tooLargeToResume(target.sessionID) {
                // A resumed runtime would hold about 6.5 times the history in memory (CopilotSessionHistory).
                Log.write("copilot: starting a new session instead of resuming \(target.sessionID.prefix(8)), "
                          + "whose history is \(size >> 20) MB; the conversation's recap carries it over")
                resumeTarget = nil
            }
            let continuesSession = newRuntime ? resumeTarget?.config == config : agentSessionID != nil
            if continuesSession, let carried = promptWithMissedTurns(request) {
                // Used only if the session really continues; a new one gets initialPrompt instead.
                command["carryPrompt"] = carried
            }
            if newRuntime || agentSessionID == nil {
                command["initialPrompt"] = ConversationContextBuilder.composePrompt(
                    currentPrompt: request.prompt, query: request.userMessage, turns: request.previousTurns,
                    compactReplay: request.compactReplay
                )
            }
            if newRuntime {
                if let target = resumeTarget, target.config == config {
                    if tabID == ChatSession.cantripHomeID || tabID == ChatSession.familiarID,
                       let stripped = try? CopilotSessionHistory.stripSupersededHomeEnvelopes(sessionID: target.sessionID, keepLatest: true),
                       stripped.messagesStripped > 0 {
                        Log.write("copilot: stripped \(stripped.messagesStripped) superseded Home data envelope(s) (\(stripped.bytesSaved) bytes) before resuming \(target.sessionID.prefix(8))")
                    }
                    if let compacted = try? CopilotSessionHistory.compactStaleToolOutputs(sessionID: target.sessionID),
                       compacted.compactedOutputs > 0 {
                        Log.write("copilot: compacted \(compacted.compactedOutputs) stale tool output(s) (\(compacted.bytesSaved) bytes) before resuming \(target.sessionID.prefix(8))")
                    }
                    command["resumeSessionID"] = target.sessionID
                }
                resumeTarget = nil
                try launch(config)
            }
            attempt = Attempt(request: request, config: config, number: number,
                              newRuntime: newRuntime, startedAt: Date())
            askpass?.beginTurn()
            onEvent?(.status(number == 1 ? "Connecting to Copilot" : "Restarting Copilot"))
            try write(command)
            armStartupTimer(id, number: number, limit: newRuntime ? newRuntimeStartupLimit : reusedStartupLimit)
        } catch {
            fail(.crashed("Could not start Copilot: \(error.localizedDescription)"))
        }
    }

    /// Replaces this attempt's startup deadline; an earlier timer finds its deadline gone and does nothing.
    private func armStartupTimer(_ id: String, number: Int, limit: TimeInterval) {
        let deadline = Date().addingTimeInterval(limit)
        attempt?.startupDeadline = deadline
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in
            guard let self, self.runID == id, self.attempt?.number == number,
                  self.attempt?.startupDeadline == deadline,
                  !self.ready, self.inputRequests.isEmpty else { return }
            self.runtimeLost("no reply to the prompt within \(Int(limit)) s",
                             otherwise: TurnEnd(reason: .timedOut, message: Self.startupFailure))
        }
    }

    static let startupFailure = "Copilot didn't start, even after Cantrip restarted it. Check that the Copilot CLI works and is signed in on the Mac, then send again."
    static let lostMidReply = "Copilot's runtime stopped unexpectedly mid-reply. The conversation is kept, so resuming continues it in a new runtime."

    /// The runtime died, stalled or rejected a prompt it should have accepted. Before anything
    /// reached the turn, it is replaced once and the prompt resent in the same Copilot session;
    /// otherwise the turn ends now (rather than waiting out the stall timer), and the next prompt
    /// resumes the session in a new runtime.
    private func runtimeLost(_ reason: String, otherwise end: TurnEnd) {
        guard let id = runID, let current = attempt else {
            Log.write("copilot: runtime lost outside a turn (\(reason))")
            return fail(end)
        }
        let session = agentSessionID
        if current.number == 1, !current.visibleOutput, inputRequests.isEmpty, deliveries.isEmpty {
            Log.write("copilot: runtime lost before replying (\(reason)); retrying in a new runtime")
            if let session { resumeTarget = (session, current.config) }
            // Supersede attempt 1 now, so its startup timer can't start a second retry while waiting.
            attempt = nil
            let old = stopProcess()
            afterExit(of: old) { [weak self] in
                guard let self, self.runID == id, self.attempt == nil, self.process == nil else { return }
                self.begin(id, request: current.request, config: current.config, number: 2)
            }
            return
        }
        Log.write("copilot: runtime lost (\(reason)); attempt \(current.number), output \(current.visibleOutput)")
        if let session { resumeTarget = (session, current.config) }
        fail(current.accepted && current.visibleOutput ? TurnEnd(reason: .crashed, code: end.code, message: Self.lostMidReply) : end)
    }

    /// Runs `body` on the queue once `process` has exited (or after a bounded wait), so a resumed
    /// session never overlaps the runtime that still holds it.
    private func afterExit(of process: Process?, _ body: @escaping () -> Void, deadline: Date = Date().addingTimeInterval(4)) {
        guard let process, process.isRunning, Date() < deadline else { return body() }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.afterExit(of: process, body, deadline: deadline)
        }
    }

    func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) {
        deliverMidTurn(text, promote: false, completion: completion)
    }

    func sendNowMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) {
        deliverMidTurn(text, promote: true, completion: completion)
    }

    private func deliverMidTurn(_ text: String, promote: Bool,
                                completion: @escaping (MidTurnDelivery) -> Void) {
        queue.async { [weak self] in
            guard let self, self.ready, let runID = self.runID,
                  self.process?.isRunning == true else {
                completion(.notSent)
                return
            }
            self.attempt?.visibleOutput = true
            let id = UUID().uuidString
            self.deliveries[id] = completion
            do {
                var command: [String: Any] = ["kind": "inject", "runID": runID, "id": id, "text": text]
                if promote { command["promote"] = true }
                try self.write(command)
            } catch {
                self.deliveries.removeValue(forKey: id)?(.uncertain(
                    "Copilot's input channel failed; delivery could not be confirmed."
                ))
                self.fail(.crashed("Copilot's input channel failed: \(error.localizedDescription)"))
                return
            }
            self.queue.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self else { return }
                self.deliveries.removeValue(forKey: id)?(.uncertain(
                    "Copilot did not acknowledge the context in time. It was not resent."
                ))
                self.finishIfIdle()
            }
        }
    }

    /// Gracefully aborts the current turn in-band via `session.abort()` while keeping the warm
    /// Copilot session alive for the next spoken turn (used by Full-Duplex Voice barge-in).
    func interruptTurn() -> Bool {
        var didInterrupt = false
        queue.sync {
            guard let current = self.runID, self.process?.isRunning == true else { return }
            self.runID = nil
            self.attempt = nil
            self.onEvent = nil
            self.ready = false
            self.idle = true
            self.availabilityLock.withLock { self.injectionAvailable = false }
            let pending = Array(self.inputRequests.values)
            self.inputRequests.removeAll()
            for req in pending { req.cancel() }
            try? self.write(["kind": "abortTurn", "runID": current])
            didInterrupt = true
        }
        return didInterrupt
    }

    func cancel() {
        availabilityLock.withLock { injectionAvailable = false }
        queue.async { [weak self] in
            guard let self else { return }
            // Stopping a live turn starts the next one fresh; a runtime already lost (Cantrip cancels
            // after every failure) keeps its session for the next prompt or automatic resume.
            if self.runID != nil {
                self.resumeTarget = nil
                self.forgetSavedSession()
            }
            self.teardown()
        }
    }

    func reset() {
        cancel()
        queue.async { [weak self] in
            self?.resumeTarget = nil
            self?.agentSessionID = nil
            self?.forgetSavedSession()
        }
    }

    /// Cleanly terminates the Copilot session bridge during host shutdown/graceful restart
    /// without emitting `.failure`/`.done` or discarding the persisted resume session.
    func terminateProcessForShutdown(graceSeconds: TimeInterval = 0.5) {
        availabilityLock.withLock { injectionAvailable = false }
        let old: Process? = queue.sync {
            onEvent = nil
            runID = nil
            attempt = nil
            return stopProcess()
        }
        guard let old, old.isRunning else { return }
        let deadline = Date().addingTimeInterval(graceSeconds)
        while old.isRunning && Date() < deadline {
            usleep(25_000)
        }
        if old.isRunning {
            kill(old.processIdentifier, SIGKILL)
        }
    }

    /// After Cantrip restarts, the tab's saved session resumes if its settings still match.
    private func restoreSavedSession(_ config: Configuration) {
        guard let key = sessionStorageKey, let saved = UserDefaults.standard.dictionary(forKey: key),
              let session = saved["session"] as? String, !session.isEmpty else { return }
        guard saved["identity"] as? String == config.resumeIdentity else {
            Log.write("copilot: the tab's settings changed since its saved session; starting a new one")
            return
        }
        resumeTarget = (session, config)
        seenTurns = saved["seenTurns"] as? Int
        Log.write("copilot: resuming the tab's saved session \(session.prefix(8)) in a new runtime")
    }

    private func saveSession() {
        guard let key = sessionStorageKey, let session = agentSessionID, let sessionIdentity else { return }
        var record: [String: Any] = ["session": session, "identity": sessionIdentity]
        if let seenTurns { record["seenTurns"] = seenTurns }
        UserDefaults.standard.set(record, forKey: key)
    }

    private func forgetSavedSession() {
        seenTurns = nil
        sessionIdentity = nil
        if let key = sessionStorageKey { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// Earlier turns this session hasn't seen (another backend answered them, or a saved session
    /// from before Cantrip counted turns) go in front of the prompt, selected like a new session's recap.
    private func promptWithMissedTurns(_ request: BackendRequest) -> String? {
        let turns = request.previousTurns
        let missed = seenTurns.map { $0 <= turns.count ? turns.dropFirst($0) : [] } ?? turns[...]
        guard !missed.isEmpty else { return nil }
        Log.write("copilot: carrying \(missed.count) earlier turn(s) into the session")
        return ConversationContextBuilder.composePrompt(
            currentPrompt: request.prompt, query: request.userMessage, turns: Array(missed), compactReplay: request.compactReplay
        )
    }

    /// Proxies an MCP App view's `tools/call`, `tools/list` or `resources/read`
    /// to its server through this tab's live session, between turns too.
    /// Completion runs on the backend queue.
    func mcpAppRequest(serverName: String, method: String, params: [String: Any],
                       completion: @escaping (Result<[String: Any], Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, self.process?.isRunning == true, self.configuration?.mcpApps == true else {
                completion(.failure(MCPAppRequestError.sessionUnavailable))
                return
            }
            guard ["tools/call", "tools/list", "resources/read"].contains(method),
                  !serverName.isEmpty, JSONSerialization.isValidJSONObject(params) else {
                completion(.failure(MCPAppRequestError.invalidRequest))
                return
            }
            let id = UUID().uuidString
            self.appRequests[id] = completion
            do {
                try self.write(["kind": "appRequest", "id": id, "serverName": serverName,
                                "method": method, "params": params])
            } catch {
                self.appRequests.removeValue(forKey: id)?(.failure(error))
                return
            }
            self.queue.asyncAfter(deadline: .now() + 60) { [weak self] in
                self?.appRequests.removeValue(forKey: id)?(.failure(MCPAppRequestError.timedOut))
            }
        }
    }

    /// Stops one running subagent in this tab's live session. `true` = stopped,
    /// `false` = it had already finished. Completion runs on the backend queue.
    func cancelSubagent(agentID: String, completion: @escaping (Result<Bool, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self, self.process?.isRunning == true else {
                completion(.failure(SubagentCancelError.sessionUnavailable))
                return
            }
            let id = UUID().uuidString
            self.cancelRequests[id] = completion
            do {
                try self.write(["kind": "cancelAgent", "id": id, "agentID": agentID])
            } catch {
                self.cancelRequests.removeValue(forKey: id)?(.failure(error))
                return
            }
            self.queue.asyncAfter(deadline: .now() + 20) { [weak self] in
                self?.cancelRequests.removeValue(forKey: id)?(.failure(SubagentCancelError.timedOut))
            }
        }
    }

    static let launchCommand = EnvironmentProfiles.afterLogin("exec \"${__cantrip_node:-node}\" --input-type=module -e \"$1\"")
    private var activeSandboxProfile: MaterializedSandboxProfile?

    private func launch(_ config: Configuration) throws {
        let sandboxMode = WorkspaceSandboxMode(rawValue: config.sandboxMode) ?? .off
        if sandboxMode.isActive {
            try WorkspaceSandbox.validateLaunch(mode: sandboxMode, backend: .copilot, workdir: config.workdir)
        }
        let p = Process()
        let baseExecutable = "/bin/zsh"
        // The runtime runs on the login shell's Node; the project's profile (maybe an older Node)
        // applies only to what it starts, after the login files reorder PATH.
        let baseArguments = ["-l", "-c", Self.launchCommand, "cantrip-copilot", bridgeScript]
        p.currentDirectoryURL = URL(fileURLWithPath: config.workdir)
        var environment = ProcessInfo.processInfo.environment
        EnvironmentProfiles.applyAfterLogin(to: &environment, workdir: config.workdir)
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"
        // Cantrip checks this runtime's tool calls itself; the Terminal policy hook steps aside.
        environment[AgentPolicyBackstop.hostVariable] = "1"
        if let tabID { environment[TabInsight.tabIDVariable] = tabID.uuidString }
        environment[TabInsight.backendVariable] = BackendKind.copilot.rawValue
        // The runtime only honours `enableMcpApps` while its MCP_APPS gate is on.
        if config.mcpApps { environment["COPILOT_MCP_APPS"] = "true" }
        var extraAllowedEnvKeys: Set<String> = []
        if !config.readOnly {
            let broker = try RemoteAskpass(process: p) { [weak self] request in
                self?.queue.async {
                    guard let self, self.process === p, self.runID != nil else { request.cancel(); return }
                    self.ready = true
                    self.onEvent?(.inputRequired(request))
                }
            }
            environment.merge(broker.environment) { _, new in new }
            extraAllowedEnvKeys.formUnion(broker.environment.keys)
            askpass = broker
        }
        if sandboxMode.isActive {
            let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                executable: baseExecutable,
                arguments: baseArguments,
                baseEnvironment: environment,
                workspace: config.workdir,
                mode: sandboxMode,
                tabID: tabID,
                backend: .copilot,
                extraAllowedEnvKeys: extraAllowedEnvKeys
            )
            p.executableURL = wrapped.executableURL
            p.arguments = wrapped.arguments
            p.currentDirectoryURL = URL(fileURLWithPath: wrapped.materializedProfile.profile.workspaceRealPath)
            p.environment = wrapped.environment
            activeSandboxProfile?.cleanup()
            activeSandboxProfile = wrapped.materializedProfile
            WorkspaceSandboxRuntimeRegistry.shared.markVerified(
                tabID: tabID,
                mode: sandboxMode,
                profileDigest: wrapped.materializedProfile.profile.sha256
            )
        } else {
            p.executableURL = URL(fileURLWithPath: baseExecutable)
            p.arguments = baseArguments
            p.environment = environment
            activeSandboxProfile?.cleanup()
            activeSandboxProfile = nil
        }
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let outputLock = NSLock()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            outputLock.withLock {
                let data = handle.availableData
                self?.queue.async { [weak self] in
                    guard let self, self.process === p else { return }
                    self.consume(data)
                }
            }
        }
        // Drain stderr without exposing SDK authentication payloads in logs/Remote.
        stderr.fileHandleForReading.readabilityHandler = { handle in _ = handle.availableData }
        p.terminationHandler = { [weak self] proc in
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            outputLock.withLock {
                let tail = stdout.fileHandleForReading.readDataToEndOfFile()
                self?.queue.async { [weak self] in
                    guard let self, self.process === proc else { return }
                    self.consume(tail)
                    guard self.process === proc else { return }
                    let reason = proc.terminationReason == .uncaughtSignal
                        ? "signal \(proc.terminationStatus)" : "status \(proc.terminationStatus)"
                    if self.runID != nil {
                        self.runtimeLost("session bridge exited with \(reason)",
                                         otherwise: TurnEnd(reason: .crashed, code: reason, message:
                                            "Copilot session disconnected (\(reason)). Check Node.js, the Copilot CLI version, and CLI sign-in on the Mac."))
                    } else {
                        self.rememberLostIdleRuntime("session bridge exited with \(reason)")
                    }
                }
            }
        }
        try p.run()
        process = p
        input = stdin.fileHandleForWriting
        configuration = config
        availabilityLock.withLock {
            sessionHasSubagents = config.allowSubagents && config.allowTools && !config.readOnly
        }
        Log.write("copilot: native session bridge started, pid=\(p.processIdentifier)")
    }

    /// Decides one Home tool request with the host policy (queue-owned). Asked actions become
    /// a normal approval request, so they reach the user's phone and expire like any other.
    private func answerPolicy(id: String, owner: String, detail: String) {
        let reply: (Bool, String?) -> Void = { [weak self] approved, feedback in
            guard let self else { return }
            var answer: [String: Any] = ["kind": "inputAnswer", "runID": owner, "id": id,
                                         "decision": approved ? "approve" : "deny"]
            if let feedback { answer["text"] = feedback }
            do { try self.write(answer) }
            catch { self.fail(.crashed("Could not deliver Cantrip's decision to Copilot. It was not retried.")) }
        }
        guard let request = CantripHomeActionRequest(copilotJSON: detail) else {
            return reply(false, "Cantrip couldn't read this tool request, so it was not run.")
        }
        if request.kind == .shell, let childPolicy {
            childPolicy(request, { [weak self] verdict in
                self?.queue.async {
                    guard let self, self.runID == owner else { return }
                    switch verdict {
                    case .proceed: self.decidePolicy(request, id: id, owner: owner, reply: reply)
                    case .deny(let reason): reply(false, reason)
                    }
                }
            }, { [weak self] status in
                self?.queue.async {
                    guard let self, self.runID == owner else { return }
                    self.onEvent?(.status(status))
                }
            })
            return
        }
        decidePolicy(request, id: id, owner: owner, reply: reply)
    }

    private func decidePolicy(_ request: CantripHomeActionRequest, id: String, owner: String,
                              reply: @escaping (Bool, String?) -> Void) {
        // The mode this turn started with ("Act on my behalf"), matching the bridge's own checks.
        let approval: CantripHomeApproval = configuration?.autoApprove == true ? .automatic : .ask
        let hookCtx = CantripHookContext(
            tabID: tabID,
            workdir: configuration?.workdir ?? "",
            backend: BackendKind.copilot.rawValue,
            tabKind: childPolicy != nil ? "child" : (guardrail != nil ? "home" : "regular")
        )
        let evaluation = AgentPolicyGate.decideWithHooks(
            request, guardrail: guardrail, approval: approval,
            label: guardrailLabel, workdir: configuration?.workdir ?? "",
            context: WorkspaceSandboxRuntimeRegistry.shared.policyContext(for: tabID, workdir: configuration?.workdir ?? ""),
            privacy: PrivacyRunRestrictions.restriction(for: self),
            agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
            consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID),
            hookContext: hookCtx
        )
        if let rewritten = evaluation.updatedCommand, !rewritten.isEmpty, rewritten != request.command {
            let reason = "A Cantrip hook requires rewriting this command before running. Re-run with: \(rewritten)"
            onEvent?(.activity(AgentPolicyGate.denialActivity(request, reason: reason, by: "Cantrip hook (modifyInput)")))
            return reply(false, reason)
        }
        let outcome = evaluation.outcome
        if let ctx = evaluation.additionalContext, !ctx.isEmpty {
            onEvent?(.activity(ToolActivity(
                id: "hook-ctx-\(UUID().uuidString)",
                title: "Cantrip hook context",
                toolName: "Cantrip hook",
                state: .succeeded,
                input: nil,
                output: ctx,
                fileChanges: []
            )))
        }
        let title: String, detailText: String, scope: String, source: String, what: String
        switch outcome {
        case .deny(let reason, let by):
            onEvent?(.activity(AgentPolicyGate.denialActivity(request, reason: reason, by: by)))
            return reply(false, reason)
        case .allow:
            return reply(true, nil)
        case .ask(let askTitle, let askDetail, let askScope, let askSource, let action):
            if approvedScopes.contains(askScope) { return reply(true, nil) }
            (title, detailText, scope, source, what) = (askTitle, askDetail, askScope, askSource, action)
        case .prompt:
            title = "Allow \(request.kind.rawValue)?"
            detailText = String((request.command.isEmpty ? (request.paths + [request.server, request.tool].compactMap { $0 })
                .joined(separator: "\n") : request.command).prefix(2_000))
            (scope, source, what) = ("", guardrail != nil ? "Cantrip Home" : "Copilot", "")
        }
        let pending = BackendInputRequest(
            kind: .approval, source: source, title: title, detail: detailText
        ) { [weak self] answer in
            self?.queue.async {
                guard let self, self.runID == owner,
                      self.inputRequests.removeValue(forKey: id) != nil else { return }
                if answer.decision == .approve {
                    if !scope.isEmpty { self.approvedScopes.insert(scope) }
                    reply(true, nil)
                } else {
                    reply(false, AgentPolicyGate.declined(what, answered: answer.decision == .deny))
                }
            }
        }
        Log.write("policy: asking the user before \(what.isEmpty ? request.kind.rawValue : what)")
        inputRequests[id] = pending
        ready = true
        onEvent?(.inputRequired(pending))
    }

    private func write(_ object: [String: Any]) throws {
        guard let input else { throw CocoaError(.fileWriteUnknown) }
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try input.write(contentsOf: data)
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            do {
                guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let kind = object["kind"] as? String else {
                    throw CocoaError(.coderReadCorrupt)
                }
                if kind == "log" {
                    Log.write("copilot: \(String((object["message"] as? String ?? "").prefix(300)))")
                    continue
                }
                if kind == "runtimeExited" {
                    let detail = String((object["detail"] as? String ?? "unknown").prefix(120))
                    if runID != nil {
                        runtimeLost("runtime exited (\(detail))",
                                    otherwise: TurnEnd(reason: .crashed, code: detail, message: Self.startupFailure))
                    } else {
                        rememberLostIdleRuntime("runtime exited (\(detail))")
                    }
                    return
                }
                if kind == "appResponse" {
                    guard let id = object["id"] as? String,
                          let completion = appRequests.removeValue(forKey: id) else { continue }
                    if let result = object["result"] as? [String: Any] {
                        completion(.success(result))
                    } else {
                        completion(.failure(MCPAppRequestError.server(
                            object["error"] as? String ?? "The MCP server request failed.")))
                    }
                    continue
                }
                if kind == "agentCancelResponse" {
                    guard let id = object["id"] as? String,
                          let completion = cancelRequests.removeValue(forKey: id) else { continue }
                    if let cancelled = object["cancelled"] as? Bool {
                        completion(.success(cancelled))
                    } else {
                        completion(.failure(SubagentCancelError.server(
                            object["error"] as? String ?? "Copilot couldn't stop the subagent.")))
                    }
                    continue
                }
                if kind == "activityResponse" {
                    guard let id = object["id"] as? String,
                          let completion = activityRequests.removeValue(forKey: id) else { continue }
                    if let running = object["running"] as? [String] {
                        completion(.success(running))
                    } else {
                        completion(.failure(CocoaError(.coderReadCorrupt)))
                    }
                    continue
                }
                if kind == "homeContextLoss" {
                    onHomeContextLoss?()
                    continue
                }
                guard let current = runID, object["runID"] as? String == current else { continue }
                switch kind {
                case "input" where object["inputKind"] as? String == "policy":
                    guard let id = object["id"] as? String else { throw CocoaError(.coderReadCorrupt) }
                    attempt?.visibleOutput = true
                    answerPolicy(id: id, owner: current, detail: object["detail"] as? String ?? "")
                case "postToolUse":
                    guard let id = object["id"] as? String else { continue }
                    let toolName = object["toolName"] as? String ?? ""
                    let toolArgs = object["toolArgs"] as? [String: Any] ?? [:]
                    handlePostToolUse(id: id, owner: current, toolName: toolName, toolArgs: toolArgs)
                case "input":
                    guard let id = object["id"] as? String,
                          let rawKind = object["inputKind"] as? String,
                          let inputKind = InputRequestSnapshot.Kind(rawValue: rawKind),
                          [.approval, .question].contains(inputKind) else { throw CocoaError(.coderReadCorrupt) }
                    let owner = current
                    let request = BackendInputRequest(kind: inputKind, source: "Copilot",
                        title: object["title"] as? String ?? "Input needed",
                        detail: object["detail"] as? String ?? "",
                        choices: object["choices"] as? [String] ?? [],
                        allowsFreeform: object["allowsFreeform"] as? Bool ?? false) { [weak self] answer in
                        self?.queue.async {
                            guard let self, self.runID == owner, self.inputRequests.removeValue(forKey: id) != nil else { return }
                            do {
                                var reply: [String: Any] = ["kind": "inputAnswer", "runID": owner, "id": id,
                                                          "decision": answer.decision.rawValue]
                                if let text = answer.text { reply["text"] = text }
                                try self.write(reply)
                            } catch { self.fail(.crashed("Could not deliver your response to Copilot. It was not retried.")) }
                        }
                    }
                    inputRequests[id] = request
                    ready = true
                    attempt?.visibleOutput = true
                    onEvent?(.inputRequired(request))
                case "inputClosed":
                    if let id = object["id"] as? String { inputRequests.removeValue(forKey: id)?.cancel() }
                case "started":
                    ready = true
                    if let attempt, let replay = object["replayCharacters"] as? Int {
                        onEvent?(.context(BackendContextUsage(projectRuleCharacters: attempt.config.folderRules?.count,
                                                             replayCharacters: replay)))
                    }
                    if let pid = object["runtimePID"] as? Int { runtimePID = pid_t(pid) }
                    if attempt?.newRuntime == true, let process { recordRuntimeBaseline(process) }
                    if let session = object["sessionID"] as? String {
                        agentSessionID = session
                        onAgentSession?(session)
                        if let attempt {
                            // Resumed, continued or recapped: the session now has every earlier turn.
                            seenTurns = attempt.request.previousTurns.count
                            sessionIdentity = attempt.config.resumeIdentity
                        }
                        saveSession()
                    }
                    if let started = attempt?.startedAt {
                        let how = attempt?.newRuntime == true
                            ? (object["resumed"] as? Bool == true ? "new runtime, resumed session" : "new runtime")
                            : "reused runtime"
                        Log.write(String(format: "copilot: prompt accepted in %.1f s (%@, attempt %d)",
                                         Date().timeIntervalSince(started), how, attempt?.number ?? 1))
                    }
                    attempt?.accepted = true
                    onEvent?(.status("Thinking..."))
                case "watcherWaiting":
                    let count = object["count"] as? Int ?? 1
                    let parallel = min(count, object["parallel"] as? Int ?? 0)
                    let watchers = min(count - parallel, object["watchers"] as? Int ?? count - parallel)
                    onEvent?(.status(BackgroundWaitStatus.waiting(
                        watchers: watchers, parallel: parallel, other: count - parallel - watchers)))
                case "watcherResuming":
                    onEvent?(.status(BackgroundWaitStatus.resuming(
                        parallel: (object["parallel"] as? Int ?? 0) > 0)))
                case "backgroundWake":
                    onEvent?(.backgroundWake((object["ids"] as? [Any] ?? []).compactMap { $0 as? String }))
                case "delivery":
                    guard let id = object["id"] as? String,
                          let completion = deliveries.removeValue(forKey: id) else { continue }
                    switch object["status"] as? String {
                    case "accepted":
                        completion(.accepted(messageID: object["messageID"] as? String))
                    case "notSent": completion(.notSent)
                    default: completion(.uncertain(
                        object["message"] as? String ?? "Copilot context delivery is uncertain."
                    ))
                    }
                    finishIfIdle()
                case "event":
                    guard let event = object["event"] as? [String: Any] else {
                        throw CocoaError(.coderReadCorrupt)
                    }
                    var encoded = try JSONSerialization.data(withJSONObject: event)
                    encoded.append(0x0A)
                    let events = parser.consume(encoded) { error, _ in
                        Log.write("copilot: \(error.localizedDescription)")
                    }
                    if events.contains(where: \.isVisibleOutput) { attempt?.visibleOutput = true }
                    if events.contains(where: { if case .activity = $0 { true } else if case .commandFinished = $0 { true } else { false } }) {
                        let live = parser.hasLiveBackgroundWork
                        availabilityLock.withLock { liveBackgroundWork = live }
                    }
                    for event in events { onEvent?(event) }
                case "approval":
                    attempt?.visibleOutput = true
                    onEvent?(.approval(BackendApproval(
                        tool: object["tool"] as? String ?? "tool",
                        decision: object["decision"] as? String ?? "denied", decidedBy: "Cantrip"
                    )))
                case "commandText":
                    // A slash command's own output (no model turn), shown as the reply.
                    attempt?.visibleOutput = true
                    if let text = object["text"] as? String, !text.isEmpty { onEvent?(.textDelta(text)) }
                case "done":
                    idle = true
                    ready = false
                    turnEnd = object["aborted"] as? Bool == true ? TurnEnd(reason: .cancelled, code: "aborted")
                        : .finished(object["finishReason"] as? String)
                    finishIfIdle()
                case "usageLimit":
                    let message = object["message"] as? String ?? ""
                    guard let report = UsageLimit.copilotReport(
                        errorType: object["errorType"] as? String, errorCode: object["errorCode"] as? String,
                        message: message) else { continue }
                    attempt?.usageLimited = true
                    onEvent?(.usageLimit(report))
                case "runtimeResolved":
                    let seconds = object["seconds"] as? Double ?? 0
                    if object["cached"] as? Bool != true {
                        Log.write(String(format: "copilot: probed CLI %@ in %.1f s",
                                         object["version"] as? String ?? "?", seconds))
                    }
                    if let pending = attempt, pending.newRuntime, !ready {
                        armStartupTimer(current, number: pending.number, limit: newRuntimeStartupLimit)
                    }
                case "failure":
                    let message = object["message"] as? String ?? "Copilot session failed."
                    let end = Self.turnEnd(errorType: object["errorType"] as? String, statusCode: object["statusCode"] as? Int,
                                           code: object["code"] as? String, message: message)
                    let upstreamError = BackendFailoverClassifier.isUpstreamSessionError(
                        errorType: object["errorType"] as? String,
                        errorCode: object["errorCode"] as? String,
                        statusCode: object["statusCode"] as? Int,
                        message: message
                    )
                    // An idle runtime that rejects a prompt before accepting it is broken; a new one may not be.
                    // A usage limit or upstream server/model/auth outage isn't a local runtime bug: fail fast
                    // so Cantrip immediately fails over to the next configured fallback subscription.
                    if let current = attempt, !current.newRuntime, !current.accepted, !current.usageLimited, !upstreamError {
                        runtimeLost("reused runtime rejected the prompt: \(message.prefix(200))", otherwise: end)
                        return
                    }
                    // `copilot --version` never answered (a loaded Mac): one new runtime tries again,
                    // then the bridge's own explanation ends the turn.
                    if object["code"] as? String == CopilotRuntime.probeTimeoutCode, attempt?.accepted == false {
                        runtimeLost("Copilot CLI didn't answer --version", otherwise: end)
                        return
                    }
                    fail(end)
                default:
                    throw CocoaError(.coderReadCorrupt)
                }
            } catch {
                fail(.crashed("Invalid response from Copilot session bridge: \(error.localizedDescription)"))
                return
            }
        }
    }

    /// A runtime that died between turns is replaced on the next prompt, resuming its session.
    private func rememberLostIdleRuntime(_ reason: String) {
        if let session = agentSessionID, let config = configuration { resumeTarget = (session, config) }
        Log.write("copilot: idle runtime lost (\(reason)); the next prompt resumes its session in a new runtime")
        teardown()
    }

    private func finishIfIdle() {
        guard idle, runID != nil, deliveries.isEmpty else { return }
        askpass?.endTurn()
        if let attempt, agentSessionID != nil {
            seenTurns = attempt.request.previousTurns.count + 1
            saveSession()
        }
        let sink = onEvent, end = turnEnd
        turnEnd = .finished
        runID = nil
        onEvent = nil
        attempt = nil
        lastTurnEnded = Date()
        scheduleIdleRelease(after: releaseDelay)
        BackendEvent.ending(end).forEach { sink?($0) }
    }

    /// Stops a runtime left idle for `releaseDelay` so its memory is returned; the next prompt
    /// resumes its session in a new runtime, as after an idle crash. A runtime still running a
    /// background agent, shell command or script is kept (stopping it would kill them) and
    /// checked again later.
    private func scheduleIdleRelease(after delay: TimeInterval) {
        guard releaseDelay > 0, let ended = lastTurnEnded else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.lastTurnEnded == ended else { return }
            self.releaseIdleRuntime()
        }
    }

    private func releaseIdleRuntime() {
        guard runID == nil, let process, process.isRunning, appRequests.isEmpty,
              agentSessionID != nil, configuration != nil else { return }
        // Background agents run inside the runtime, so ask it before looking at processes.
        let id = UUID().uuidString
        activityRequests[id] = { [weak self] result in
            guard let self, self.runID == nil, self.process === process else { return }
            switch result {
            case .success(let running) where running.isEmpty: self.releaseUnlessProcessesRun(process)
            case .success(let running): self.keepIdleRuntime(running.joined(separator: ", "))
            case .failure: self.keepIdleRuntime("an unanswered task check")
            }
        }
        do {
            try write(["kind": "activity", "id": id])
        } catch {
            activityRequests.removeValue(forKey: id)
            return
        }
        queue.asyncAfter(deadline: .now() + 15) { [weak self] in
            self?.activityRequests.removeValue(forKey: id)?(.failure(CocoaError(.fileReadUnknown)))
        }
    }

    private func releaseUnlessProcessesRun(_ process: Process) {
        let bridge = process.processIdentifier, runtime = runtimePID, baseline = runtimeBaseline
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let work = CopilotRuntimeActivity.liveWork(bridge: bridge, runtime: runtime, baseline: baseline)
            self?.queue.async { [weak self] in
                guard let self, self.runID == nil, self.process === process, process.isRunning,
                      self.appRequests.isEmpty,
                      let session = self.agentSessionID, let config = self.configuration else { return }
                if let work { return self.keepIdleRuntime(work) }
                let minutes = self.lastTurnEnded.map { Date().timeIntervalSince($0) / 60 } ?? 0
                Log.write(String(format: "copilot: stopped a runtime idle for %.0f min to free memory; the next prompt resumes its session", minutes))
                self.resumeTarget = (session, config)
                self.stopProcess()
            }
        }
    }

    private func keepIdleRuntime(_ work: String) {
        if keptForWork != work { Log.write("copilot: keeping an idle runtime while \(work) runs") }
        keptForWork = work
        scheduleIdleRelease(after: idleRuntimeRecheckInterval)
    }

    /// Records the new runtime's children (MCP servers, extensions) before the model can start a tool.
    private func recordRuntimeBaseline(_ process: Process) {
        let bridge = process.processIdentifier, runtime = runtimePID
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let baseline = CopilotRuntimeActivity.baseline(bridge: bridge, runtime: runtime)
            self?.queue.async { [weak self] in
                guard let self, self.process === process else { return }
                self.runtimeBaseline = baseline
            }
        }
    }

    private func resolveUncertainDeliveries() {
        let callbacks = deliveries.values
        deliveries.removeAll()
        for callback in callbacks {
            callback(.uncertain("Copilot disconnected before acknowledging context. It was not resent."))
        }
    }

    private func fail(_ end: TurnEnd) {
        let sink = onEvent
        teardown()
        BackendEvent.ending(end, failure: end.message).forEach { sink?($0) }
    }

    /// Why Copilot failed a turn: the `errorType` of its `session.error`, else its message and HTTP
    /// status. `query` and the like only say that a model call failed.
    static func turnEnd(errorType: String?, statusCode: Int?, code: String?, message: String) -> TurnEnd {
        let known: TurnEnd.Reason? = switch errorType {
        case "quota", "rate_limit": .usageLimit
        case "authentication", "authorization": .unauthorized
        case "context_limit": .contextFull
        default: code == CopilotRuntime.probeTimeoutCode ? .timedOut : nil
        }
        return .stated(known, httpStatus: statusCode, code: known != nil || statusCode == nil ? errorType ?? code : nil, message: message)
    }

    private func teardown() {
        stopProcess()
        runID = nil
        onEvent = nil
        attempt = nil
    }

    /// Ends the runtime and everything tied to it, keeping the current turn so it can retry.
    @discardableResult
    private func stopProcess() -> Process? {
        let pendingInputs = Array(inputRequests.values)
        inputRequests.removeAll()
        for request in pendingInputs { request.cancel() }
        askpass?.stop()
        askpass = nil
        resolveUncertainDeliveries()
        let pendingAppRequests = Array(appRequests.values)
        appRequests.removeAll()
        for completion in pendingAppRequests { completion(.failure(MCPAppRequestError.sessionUnavailable)) }
        let pendingCancels = Array(cancelRequests.values)
        cancelRequests.removeAll()
        for completion in pendingCancels { completion(.failure(SubagentCancelError.sessionUnavailable)) }
        let old = process
        process = nil
        input?.closeFile()
        input = nil
        buffer.removeAll()
        ready = false
        idle = false
        availabilityLock.withLock { liveBackgroundWork = false }
        configuration = nil
        runtimePID = nil
        runtimeBaseline = []
        activityRequests.removeAll()
        keptForWork = nil
        availabilityLock.withLock { sessionHasSubagents = false }
        if let old { Self.terminate(old) }
        return old
    }

    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}

private extension BackendEvent {
    /// Output the user can see, which a replayed prompt could repeat.
    var isVisibleOutput: Bool {
        switch self {
        case .textDelta, .thinkingDelta, .activity, .approval, .inputRequired: true
        case .status, .usage, .context, .backgroundWake, .commandFinished, .usageLimit, .heartbeat, .inputRead, .turnContinues, .processExit, .turnEnd, .done,
             .failure: false
        }
    }
}

/// Backends that keep attended Cantrip Home's static protocol in their system instructions.
protocol CantripHomeProtocolCarrier: AnyObject {
    var homeProtocol: String? { get set }
}

extension CopilotBackend: CantripHomeProtocolCarrier {}
extension ClaudeCodeBackend: CantripHomeProtocolCarrier {}

/// Backends that can stop one subagent while the rest of the reply keeps going.
protocol SubagentCancelling: AnyObject {
    func cancelSubagent(agentID: String, completion: @escaping (Result<Bool, Error>) -> Void)
}

extension CopilotBackend: SubagentCancelling {}
extension ClaudeCodeBackend: SubagentCancelling {}

extension CopilotBackend: CodeModePolicySource {
    var codeModePolicy: CodeModePolicy {
        CodeModePolicy(guardrail: guardrail, approval: configuration?.autoApprove == true ? .automatic : .ask,
                       label: guardrailLabel, workdir: configuration?.workdir ?? "",
                       privacy: PrivacyRunRestrictions.restriction(for: self),
                       agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
                       consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID))
    }
}
