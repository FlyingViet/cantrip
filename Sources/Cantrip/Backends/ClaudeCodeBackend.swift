import Foundation

/// Runs queries through the Claude Code CLI in headless mode:
///   claude -p "<prompt>" --output-format stream-json --verbose
/// Follow-ups resume the same session via --resume <session_id>.
final class ClaudeCodeBackend: Backend, CantripHomeGuardedBackend {
    private var process: Process?
    /// The tab this backend serves: its shell commands see `CANTRIP_TAB_ID` (`cantrip tab ask`).
    var tabID: UUID?
    /// Persisted so conversations resume across app restarts.
    private let persistKey: String
    /// Set false for ephemeral voice sessions so UserDefaults isn't polluted.
    var persistsSession = true
    private var sessionID: String? {
        didSet {
            if persistsSession { UserDefaults.standard.set(sessionID, forKey: persistKey) }
        }
    }
    private var activities: [String: ToolActivity] = [:]
    /// child tool_use id → parent Task activity id (subagent steps).
    private var childIndex: [String: String] = [:]
    /// Claude repeats a message's full usage on every content-block event.
    private var countedSubagentMessages: Set<String> = []
    /// Root model calls already reported as context, by message ID.
    private var countedRootMessages: Set<String> = []
    /// Whether any text has streamed this run (for block separation).
    private var hasEmittedText = false
    /// Same, for thinking blocks (separate consecutive reasoning blocks).
    private var hasEmittedThinking = false
    /// Claude's own text for a turn the plan's usage limit stopped (an assistant message marked
    /// `rate_limit` or `billing_error`), so the turn ends as a failure Cantrip can fall back on.
    private var usageLimitText: String?
    /// Claude's own code for a usage limit this turn: the assistant message's `error`, or a
    /// `rate_limit_event` whose status is `rejected` (with its reset time).
    private var usageLimitReport: UsageLimitReport?
    /// The `error` and `stop_reason` of the root's latest message, which the `result` leaves out.
    private var rootError: String?
    private var rootStopReason: String?
    /// Why the root turn ended, kept while the run stays open for background work.
    private var rootEnd = TurnEnd.finished
    /// A turn is running and owes exactly one terminal `result` event.
    private var turnInFlight = false
    /// This turn's request, so a turn whose saved session is gone can be sent again in a new one.
    private var turnRequest: BackendRequest?
    /// The turn was already retried in a new session (once per turn).
    private var freshRetrySpent = false
    /// The CLI refused to start the turn: its error `result` (no reply), until the process exits
    /// with its status and stderr.
    private var startupFailure: StartupFailure?
    /// Stops a process that reported a startup failure but didn't exit by itself.
    private var startupFailureKill: DispatchWorkItem?
    /// Set by a graceful interrupt while a turn is in flight: the aborted
    /// turn's trailing events (stale tool_results, its error `result`)
    /// arrive on the SAME live process and would otherwise leak into the
    /// next turn's event sink — swallow everything up to and including
    /// that terminal `result`.
    private var suppressUntilResult = false
    /// Per-instance model override (council members run models different
    /// from the session's setting). Nil = use the configured model.
    var modelOverride: String?
    /// Read-only instance (council advisors): plan mode — read/analyze
    /// tools only, no edits, no commands, regardless of global autonomy.
    var readOnly = false
    private let settings = AppSettings.shared
    private let queue = DispatchQueue(label: "claude-code-backend")
    /// Persistent-process plumbing: stdin stays open so new user messages
    /// (including mid-turn injections) stream into the running session.
    private var stdinHandle: FileHandle?
    private var processWorkdir = ""
    private var currentOnEvent: ((BackendEvent) -> Void)?
    private var inputRequests: [String: BackendInputRequest] = [:]
    private var askpass: RemoteAskpass?
    private let guardrailLock = NSLock()
    private var storedGuardrail: CantripHomeGuardrail?
    private var storedGuardrailLabel = "Cantrip Home"
    /// Actions the user approved while this process ran (queue-owned).
    private var approvedScopes: Set<String> = []
    private var storedChildPolicy: CopilotBackend.ChildPolicy?
    /// Root background work the CLI reports as live (`background_tasks_changed`), by task ID.
    private var liveBackgroundTasks: [String: (type: String, name: String)] = [:]
    /// Task ID <-> the tool call that started it (agent stops, finished-work wakes).
    private var taskCalls: [String: String] = [:]
    private var callTasks: [String: String] = [:]
    /// The root turn ended while background work runs: the run stays open until it reports,
    /// when the CLI starts a turn of its own to deliver the result.
    private var waitingOnBackground = false
    /// Background work that finished since the root's last turn started, for the wake's bubble.
    private var finishedBackground: [String] = []
    /// One of them was a `side-*` agent (the wake replies to a parallel request).
    private var finishedParallel = false
    /// Ends a wait whose wake turn never came (the result reached a turn that was still running).
    private var wakeFallback: DispatchWorkItem?
    /// This CLI says when it takes a message in.
    private var reportsInputLifecycle = false
    /// Messages the CLI said it queued and hasn't started on (`command_lifecycle`, CLI 2.1.3xx).
    private var queuedInputs: Set<String> = []
    /// The message this turn began with. It isn't "left over" at the turn's `result`.
    private var turnOpener: String?
    /// The root turn ended with messages still queued: the CLI starts a turn of its own for them.
    private var awaitingLateInput = false
    private var stopRequests: [String: (Result<Bool, Error>) -> Void] = [:]
    private var rootModel: String?
    private var contextLimit: Int?
    private var idleRelease: DispatchWorkItem?
    /// What the running process was launched with; a change starts a new one (resuming the session).
    private var processSignature = ""
    /// Attended Home: the session a message runs in, and that its history was compacted (or may have
    /// been), so Home's unchanged background goes in full again.
    var onHomeSession: ((String) -> Void)?
    var onHomeContextLoss: (() -> Void)?
    /// Per-tab effort (tab model settings); nil = the configured effort.
    var effortOverride: String?
    /// Attended Home's static protocol, kept in the system prompt instead of every message.
    var homeProtocol: String?
    /// Replaces Claude's default coding system prompt (used by Full-Duplex Voice for lean prompt cache).
    var systemPromptOverride: String?
    /// Explicit tool names hidden from the session (`--disallowedTools`).
    var disallowedTools: [String] = []
    /// When true, uses `--strict-mcp-config` and omits plugin MCP servers so only fast read-only MCPs load.
    var strictMCPConfig = false
    /// Shared MCP servers this run doesn't get (a scheduled task's limits).
    var excludedMcpServers: Set<String> = []
    /// Seconds an idle process is kept before it's stopped to free memory; nil = the setting.
    var idleReleaseDelay: TimeInterval?
    static var wakeGrace: TimeInterval = 5

    /// A child tab's shared-resource rules, consulted before Cantrip's policy for shell commands.
    var childPolicy: CopilotBackend.ChildPolicy? {
        get { guardrailLock.withLock { storedChildPolicy } }
        set { guardrailLock.withLock { storedChildPolicy = newValue } }
    }

    /// Cantrip Home sessions never bypass permissions: every tool call is checked by the host.
    var guardrail: CantripHomeGuardrail? {
        get { guardrailLock.withLock { storedGuardrail } }
        set { guardrailLock.withLock { storedGuardrail = newValue } }
    }

    var guardrailLabel: String {
        get { guardrailLock.withLock { storedGuardrailLabel } }
        set { guardrailLock.withLock { storedGuardrailLabel = newValue } }
    }

    init(persistKey: String = "claudeSessionID", persistsSession: Bool = true) {
        self.persistKey = persistKey
        self.persistsSession = persistsSession
        sessionID = persistsSession ? UserDefaults.standard.string(forKey: persistKey) : nil
    }

    func send(
        _ request: BackendRequest,
        workdir: String,
        onEvent: @escaping (BackendEvent) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.currentOnEvent = onEvent
            self.turnRequest = request
            self.freshRetrySpent = false
            self.hasEmittedText = false
            self.hasEmittedThinking = false
            self.usageLimitText = nil
            self.usageLimitReport = nil
            self.rootError = nil
            self.rootStopReason = nil
            self.rootEnd = .finished
            self.idleRelease?.cancel()
            self.endBackgroundWait()
            if self.process?.isRunning != true || self.processWorkdir != workdir
                || self.processSignature != self.launchSignature(workdir: workdir) {
                self.cancelInputs()
                self.askpass?.stop()
                self.process?.terminate()
                self.resetBackgroundTracking()
                self.startProcess(workdir: workdir)
            }
            self.askpass?.beginTurn()
            self.countedRootMessages.removeAll()
            let outgoing = request.forLiveSession(self.sessionID)
            self.turnRequest = outgoing
            let prompt = self.promptWithMissedTurns(outgoing)
            self.writeUserMessage(prompt)
            onEvent(.context(BackendContextUsage(limit: self.contextLimit, messageCharacters: prompt.count,
                                                  replayCharacters: max(0, prompt.count - request.prompt.count))))
        }
    }

    /// Starts the process without a message, so its launch and MCP servers overlap with the user still
    /// speaking. The first `send` with the same settings reuses it; a failure here is reported by that `send`.
    func warmUp(workdir: String) {
        queue.async { [weak self] in
            guard let self, self.currentOnEvent == nil, self.process?.isRunning != true else { return }
            self.startProcess(workdir: workdir)
            self.scheduleIdleRelease()
        }
    }

    /// How many of the tab's completed turns this Claude session has seen (saved with its session).
    private var seenTurnsKey: String { persistKey + ".seenTurns" }
    /// The session's cost totals so far (saved with it, since a resumed process continues them).
    private var costTotalsKey: String { persistKey + ClaudeCostLedger.keySuffix }
    private lazy var costs = persistsSession
        ? UserDefaults.standard.data(forKey: costTotalsKey).flatMap { try? JSONDecoder().decode(ClaudeCostLedger.self, from: $0) }
            ?? ClaudeCostLedger()
        : ClaudeCostLedger()

    /// This turn's own cost from its `result`; nil when the total's start isn't known.
    private func turnCost(of result: [String: Any]) -> Double? {
        let cost = costs.turnCost(of: result, session: sessionID)
        if persistsSession, let data = try? JSONEncoder().encode(costs) { UserDefaults.standard.set(data, forKey: costTotalsKey) }
        return cost
    }
    /// The count to save once this turn completes.
    private var pendingSeenTurns: Int?

    /// Claude Code keeps its own session, so earlier turns usually need no replay. They do when this
    /// is a new session (a tab that ran on Copilot until now, or a lost session) or when other
    /// backends answered turns since this session last ran: those turns go in front of the message,
    /// selected like Copilot's continuity (summary, related and most recent turns).
    private func promptWithMissedTurns(_ request: BackendRequest) -> String {
        let turns = request.previousTurns
        let seen = UserDefaults.standard.object(forKey: seenTurnsKey) as? Int
        let missed: ArraySlice<ConversationTurn>
        if sessionID == nil {
            missed = turns[...]
        } else if let seen {
            missed = seen <= turns.count ? turns.dropFirst(seen) : []
        } else {
            // A session from before Cantrip counted turns: it may not have seen any of them.
            missed = turns[...]
        }
        pendingSeenTurns = turns.count + 1
        guard !missed.isEmpty else { return request.prompt }
        Log.write("claude: carrying \(missed.count) earlier turn(s) into the session")
        return ConversationContextBuilder.composePrompt(
            currentPrompt: request.prompt, query: request.userMessage, turns: Array(missed), compactReplay: request.compactReplay
        )
    }

    private func commitSeenTurns() {
        guard let pendingSeenTurns else { return }
        if persistsSession { UserDefaults.standard.set(pendingSeenTurns, forKey: seenTurnsKey) }
        self.pendingSeenTurns = nil
    }

    private var model: String { (modelOverride ?? settings.claudeModel).trimmingCharacters(in: .whitespaces) }
    private var effort: String { (effortOverride ?? settings.claudeEffort).trimmingCharacters(in: .whitespaces) }

    private func launchSignature(workdir: String) -> String {
        // Folder rules are part of it, so an edit reaches the tab at its next message (resumed).
        let skipFolderRules = SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID)
        let rules = FolderInstructions()
        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        return [workdir, String(settings.allowActions), settings.claudePermissionMode, model, effort, guardrail?.rawValue ?? "",
                sandboxMode.rawValue,
                String(checksToolCalls),
                String(readOnly), homeProtocol ?? "", systemPromptOverride ?? "", disallowedTools.joined(separator: ","),
                String(strictMCPConfig), excludedMcpServers.sorted().joined(separator: ","),
                skipFolderRules ? "" : (rules.guidance(for: workdir) ?? ""),
                skipFolderRules ? "" : (rules.claudeSettings(for: workdir) ?? ""),
                CommitAttribution.claudeSettingsJSON(),
                skipFolderRules ? "" : (EnvironmentProfiles.resolved(for: workdir)?.fingerprint ?? "")]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }

    /// Claude-style mid-turn injection: append a user message into the
    /// RUNNING turn's context without interrupting it. Returns false when
    /// no live process exists (caller should queue instead). While the run waits on
    /// background agents, a message starts a root turn alongside them.
    var supportsMidTurnInjection: Bool {
        process?.isRunning == true && stdinHandle != nil && (turnInFlight || waitingOnBackground || awaitingLateInput)
    }

    var canSteerTurns: Bool { true }

    /// The root can hand a forwarded request to a background agent (`side-*`) mid-turn.
    var supportsParallelSubagents: Bool { !readOnly && supportsMidTurnInjection }

    var supportsContextCheckpoints: Bool { !readOnly }
    var hasLiveBackgroundWork: Bool { !liveBackgroundTasks.isEmpty || waitingOnBackground }

    func injectMidTurn(_ text: String) -> Bool { inject(text) != nil }

    /// The ID comes back in `inputRead` once the agent has the message.
    func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) {
        completion(inject(text).map { .accepted(messageID: reportsInputLifecycle ? $0 : nil) } ?? .notSent)
    }

    private func inject(_ text: String) -> String? {
        guard process?.isRunning == true, stdinHandle != nil else { return nil }
        let id = UUID().uuidString.lowercased()
        queue.async { [weak self] in
            guard let self else { return }
            // A message into a run waiting on background work starts the next root turn.
            if self.waitingOnBackground { self.endBackgroundWait() }
            self.writeUserMessage(text, id: id)
        }
        Log.write("inject: mid-turn message (\(text.count) chars)")
        return id
    }

    /// Stops one background agent through the CLI's `stop_task` (its result then reports it stopped).
    func cancelSubagent(agentID: String, completion: @escaping (Result<Bool, Error>) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            guard let taskID = self.callTasks[agentID] else {
                return completion(.failure(SubagentCancelError.finished))
            }
            guard self.stdinHandle != nil, self.process?.isRunning == true else {
                return completion(.failure(SubagentCancelError.sessionUnavailable))
            }
            let id = "cantrip-stop-\(UUID().uuidString)"
            self.stopRequests[id] = completion
            self.writeControlRequest(["subtype": "stop_task", "task_id": taskID], id: id)
            self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                self?.stopRequests.removeValue(forKey: id)?(.failure(SubagentCancelError.timedOut))
            }
        }
    }

    /// Graceful in-band interrupt (same mechanism as Esc in Claude Code's
    /// own UI): a control_request aborts the current turn, the CLI answers
    /// with a control_response + an error_during_execution result, and the
    /// process stays alive with the session intact for the next message.
    /// Verified against CLI v2.1.221; unknown stdin lines are ignored by
    /// the CLI, so this is safe to send even on older versions.
    func interruptTurn() -> Bool {
        // Background agents would wake the root again after the stop: end everything instead.
        guard process?.isRunning == true, stdinHandle != nil, liveBackgroundTasks.isEmpty,
              !waitingOnBackground else { return false }
        let message: [String: Any] = [
            "type": "control_request",
            "request_id": UUID().uuidString,
            "request": ["subtype": "interrupt"],
        ]
        queue.async { [weak self] in
            guard let self, let handle = self.stdinHandle,
                  var data = try? JSONSerialization.data(withJSONObject: message) else { return }
            // Only suppress if a turn is actually running — otherwise the
            // next turn's result would be swallowed and the UI would hang.
            // (Verified: an idle interrupt yields only a control_response,
            // never a spurious result.)
            if self.turnInFlight {
                self.cancelInputs()
                self.suppressUntilResult = true
                // The aborted turn no longer counts as in-flight — a
                // redirect's writeUserMessage may re-arm this for the
                // NEXT turn before the aborted result arrives, and that
                // state must survive the suppression branch.
                self.turnInFlight = false
                self.activities.removeAll()
                self.childIndex.removeAll()
                self.countedSubagentMessages.removeAll()
            }
            data.append(0x0A)
            do {
                try handle.write(contentsOf: data)
            } catch {
                Log.write("interrupt: could not write control_request: \(error.localizedDescription)")
                return
            }
        }
        Log.write("interrupt: sent control_request (graceful)")
        return true
    }

    private func writeUserMessage(_ text: String, id: String = UUID().uuidString.lowercased()) {
        if !turnInFlight, !awaitingLateInput { turnOpener = id }
        let message: [String: Any] = [
            "type": "user",
            "uuid": id,
            "message": ["role": "user", "content": text],
        ]
        guard let handle = stdinHandle,
              var data = try? JSONSerialization.data(withJSONObject: message) else {
            fail(.crashed("Claude process has no input channel."))
            return
        }
        data.append(0x0A)
        do {
            try handle.write(contentsOf: data)
            turnInFlight = true
        } catch {
            // The CLI is quitting, and `processEnded` knows why: a saved session that is gone is retried in a new one,
            // anything else fails with the CLI's own words.
            Log.write("claude: couldn't write the message (\(error.localizedDescription)); waiting for the process to end")
            turnInFlight = true
            let owner = process
            queue.asyncAfter(deadline: .now() + 3) { [weak self] in // check:allow-timer: bounds a CLI that reads nothing any more but never exits
                guard let self, let owner, self.process === owner else { return }
                let onEvent = self.currentOnEvent
                self.cancel()
                self.fail(.crashed("Could not write message to Claude: \(error.localizedDescription)"), to: onEvent)
            }
        }
    }

    func cancel() {
        cancelInputs()
        askpass?.stop()
        askpass = nil
        guard let p = process else { return }
        process = nil
        stdinHandle = nil
        // Detach the event sink so this process's termination handler
        // can't emit into a stream started after the cancel (e.g. an
        // auto-resume) — SIGTERM can take a moment to land.
        currentOnEvent = nil
        activities.removeAll()
        childIndex.removeAll()
        countedSubagentMessages.removeAll()
        turnInFlight = false
        suppressUntilResult = false
        idleRelease?.cancel()
        resetBackgroundTracking()
        p.terminate()
        // Escalate to SIGKILL if it ignores SIGTERM.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if p.isRunning {
                Log.write("cancel: escalating to SIGKILL (pid \(p.processIdentifier))")
                kill(p.processIdentifier, SIGKILL)
            }
        }
    }

    func reset() {
        cancel()
        sessionID = nil
        UserDefaults.standard.removeObject(forKey: seenTurnsKey)
        if persistsSession { UserDefaults.standard.removeObject(forKey: costTotalsKey) }
        costs = ClaudeCostLedger()
        pendingSeenTurns = nil
        activities.removeAll()
    }

    /// Cleanly terminates `claude` during host shutdown/graceful restart without emitting
    /// `.done`/`.failure` and while preserving `sessionID` for post-restart `--resume`.
    func terminateProcessForShutdown(graceSeconds: TimeInterval = 0.5) {
        cancelInputs()
        askpass?.stop()
        askpass = nil
        currentOnEvent = nil
        turnInFlight = false
        suppressUntilResult = false
        idleRelease?.cancel()
        resetBackgroundTracking()
        guard let p = process else { return }
        process = nil
        stdinHandle = nil
        if p.isRunning {
            p.terminate()
            let deadline = Date().addingTimeInterval(graceSeconds)
            while p.isRunning && Date() < deadline {
                usleep(25_000)
            }
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
    }

    // MARK: - Background agents and shells

    private func resetBackgroundTracking() {
        queuedInputs.removeAll()
        turnOpener = nil
        awaitingLateInput = false
        wakeFallback?.cancel()
        wakeFallback = nil
        waitingOnBackground = false
        liveBackgroundTasks.removeAll()
        taskCalls.removeAll()
        callTasks.removeAll()
        finishedBackground.removeAll()
        finishedParallel = false
        let stops = stopRequests.values
        stopRequests.removeAll()
        for stop in stops { stop(.failure(SubagentCancelError.sessionUnavailable)) }
    }

    private func endBackgroundWait() {
        wakeFallback?.cancel()
        wakeFallback = nil
        waitingOnBackground = false
    }

    /// The run's waiting line, counted like Copilot's (watch-*, side-*, anything else).
    private var backgroundWaitStatus: String {
        let names = liveBackgroundTasks.values.map { $0.type == "local_agent" ? $0.name.lowercased() : "" }
        let watchers = names.filter { $0.hasPrefix("watch-") }.count
        let parallel = names.filter { $0.hasPrefix("side-") }.count
        return BackgroundWaitStatus.waiting(watchers: watchers, parallel: parallel,
                                            other: names.count - watchers - parallel)
    }

    /// The root turn ended. Background work still running (or a result still on its way) keeps
    /// the run open: the CLI starts a turn of its own when that work reports.
    private func finishRootTurn(_ onEvent: (BackendEvent) -> Void) {
        if !liveBackgroundTasks.isEmpty {
            waitingOnBackground = true
            onEvent(.status(backgroundWaitStatus))
        } else if !finishedBackground.isEmpty {
            waitingOnBackground = true
            scheduleWakeFallback()
        } else if !queuedInputs.isEmpty {
            // A message that came during the turn's last model call: the CLI runs it next by itself.
            Log.write("claude: the turn ended with \(queuedInputs.count) message(s) still queued; waiting for their turn")
            awaitingLateInput = true
            onEvent(.turnContinues)
            scheduleLateInputFallback()
        } else {
            BackendEvent.ending(rootEnd).forEach(onEvent)
            scheduleIdleRelease()
        }
    }

    /// The CLI should start on the queued messages at once. If it doesn't, the run still ends.
    private func scheduleLateInputFallback() {
        wakeFallback?.cancel()
        let owner = process
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.process === owner, self.awaitingLateInput, !self.turnInFlight else { return }
            Log.write("claude: the queued messages started no turn; ending the run")
            self.awaitingLateInput = false
            self.queuedInputs.removeAll()
            BackendEvent.ending(self.rootEnd).forEach { self.currentOnEvent?($0) }
            self.scheduleIdleRelease()
        }
        wakeFallback = work
        queue.asyncAfter(deadline: .now() + Self.wakeGrace, execute: work) // check:allow-timer: bounds a CLI that never starts on a message it queued
    }

    /// Background work finished while the root waits for it; its wake turn should follow.
    private func scheduleWakeFallback() {
        wakeFallback?.cancel()
        let owner = process
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.process === owner, self.waitingOnBackground, !self.turnInFlight,
                  self.liveBackgroundTasks.isEmpty else { return }
            Log.write("claude: background work finished without a wake turn; ending the run")
            self.waitingOnBackground = false
            self.finishedBackground.removeAll()
            BackendEvent.ending(self.rootEnd).forEach { self.currentOnEvent?($0) }
            self.scheduleIdleRelease()
        }
        wakeFallback = work
        queue.asyncAfter(deadline: .now() + Self.wakeGrace, execute: work)
    }

    /// Stops a process left idle so its memory is returned; the next message resumes the
    /// session (`--resume`) in a new one. Uses Copilot's "Free an idle tab's memory" setting.
    private func scheduleIdleRelease() {
        idleRelease?.cancel()
        let delay = idleReleaseDelay ?? TimeInterval(settings.copilotIdleReleaseMinutes * 60)
        guard delay > 0 else { return }
        let owner = process
        let work = DispatchWorkItem { [weak self] in
            guard let self, let owner, self.process === owner, !self.turnInFlight, !self.waitingOnBackground,
                  self.liveBackgroundTasks.isEmpty, self.inputRequests.isEmpty else { return }
            Log.write("claude: freeing idle process pid \(owner.processIdentifier); the next message resumes it")
            self.process = nil
            self.stdinHandle = nil
            self.currentOnEvent = nil
            self.askpass?.stop()
            self.askpass = nil
            self.activities.removeAll()
            self.childIndex.removeAll()
            self.resetBackgroundTracking()
            owner.terminate()
        }
        idleRelease = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// `system` events about background tasks (agents and shells the root started).
    private func handleTaskEvent(_ subtype: String, _ obj: [String: Any], _ onEvent: (BackendEvent) -> Void) {
        let taskID = obj["task_id"] as? String
        let callID = obj["tool_use_id"] as? String
        switch subtype {
        case "task_started":
            // Foreground commands and agents report as tasks too; only detached work is tracked.
            guard let taskID, let callID, obj["is_backgrounded"] as? Bool == true, obj["parent_task_id"] == nil,
                  obj["owned_by_subagent"] as? Bool != true else { return }
            taskCalls[taskID] = callID
            callTasks[callID] = taskID
            if var activity = activities[callID], activity.subagent != nil, activity.subagent?.canCancel == false {
                activity.subagent?.canCancel = !readOnly
                activities[callID] = activity
                onEvent(.activity(activity))
            }
        case "background_tasks_changed":
            let tasks = obj["tasks"] as? [[String: Any]] ?? []
            var live: [String: (type: String, name: String)] = [:]
            for task in tasks {
                guard let id = task["task_id"] as? String else { continue }
                live[id] = (task["task_type"] as? String ?? "", task["description"] as? String ?? "")
            }
            liveBackgroundTasks = live
            guard waitingOnBackground, !turnInFlight else { return }
            if live.isEmpty { scheduleWakeFallback() } else { onEvent(.status(backgroundWaitStatus)) }
        case "task_progress":
            guard let callID, var activity = activities[callID], activity.subagent != nil else { return }
            let usage = obj["usage"] as? [String: Any]
            if let description = obj["description"] as? String { activity.subagent?.intent = description }
            if let tokens = usage?["total_tokens"] as? Int, tokens > activity.subagent?.tokens ?? 0 {
                activity.subagent?.tokens = tokens
            }
            if let calls = usage?["tool_uses"] as? Int { activity.subagent?.toolCalls = calls }
            if activity != activities[callID] {
                activities[callID] = activity
                onEvent(.activity(activity))
            }
        case "task_notification":
            // A background command (or agent) ended; build cards finish on it.
            let ids = [taskID, callID].compactMap { $0 }
            if !ids.isEmpty {
                let status = obj["status"] as? String ?? ""
                let summary = obj["summary"] as? String ?? ""
                let exitCode = summary.range(of: #"exit code (\d+)"#, options: .regularExpression)
                    .flatMap { Int(summary[$0].split(separator: " ").last ?? "") }
                let state: ToolActivityState? = switch status {
                case "completed": .succeeded
                case "failed": .failed
                case "killed", "stopped", "cancelled": .cancelled
                default: nil
                }
                onEvent(.commandFinished(FinishedCommand(ids: ids, exitCode: exitCode, state: state)))
            }
            guard let taskID, taskCalls[taskID] != nil || callID.map({ callTasks[$0] != nil }) == true else { return }
            let call = callID ?? taskCalls[taskID] ?? taskID
            taskCalls.removeValue(forKey: taskID)
            callTasks.removeValue(forKey: call)
            finishedBackground.append(call)
            guard var activity = activities.removeValue(forKey: call) else { return }
            if activity.subagent?.isParallelRequest == true { finishedParallel = true }
            for (child, parent) in childIndex where parent == call { childIndex.removeValue(forKey: child) }
            let status = obj["status"] as? String ?? "completed"
            let state: ToolActivityState = status == "completed" ? .succeeded
                : status == "failed" ? .failed : .cancelled
            activity = activity.finishing(as: state)
            activity.subagent?.canCancel = false
            if activity.subagent?.toolCalls == nil { activity.subagent?.toolCalls = activity.children.count }
            if let summary = SubagentInfo.clipped(obj["summary"] as? String ?? "") {
                activity.subagent?.latestMessage = summary
            }
            if state == .failed { activity.subagent?.error = obj["summary"] as? String }
            onEvent(.activity(activity))
        default:
            break
        }
    }

    // MARK: - Internals

    static let policyHookID = "cantrip_home_policy"
    static let postEditHookID = "cantrip_lsp_post_edit"
    /// Claude can compact the conversation in the turn that just said "unchanged since an earlier
    /// message", taking that earlier copy with it. These hooks run right after a compaction and give
    /// the whole message back. One part each: the CLI moves a hook's text over 10,000 characters to
    /// a file and shows only its start (checked on 2.1.354).
    static let homeBackgroundHookIDs = (0..<12).map { "cantrip_home_background_\($0)" }
    static let homeBackgroundPartLimit = 9_000

    /// `message` in parts for those hooks, split at line ends where there are any. What doesn't fit
    /// is named in the last part rather than dropped in silence.
    static func homeBackgroundParts(_ message: String) -> [String] {
        var parts: [String] = []
        var rest = message[...]
        while !rest.isEmpty {
            // UTF-16 units: how the CLI counts, and never fewer than the characters.
            var end = rest.utf16.index(rest.startIndex, offsetBy: homeBackgroundPartLimit - 400, limitedBy: rest.endIndex) ?? rest.endIndex
            if end < rest.endIndex {
                end = rest[..<end].lastIndex(of: "\n").map { rest.index(after: $0) } ?? rest.rangeOfComposedCharacterSequence(at: end).lowerBound
            }
            parts.append(String(rest[..<end]))
            rest = rest[end...]
        }
        let fits = homeBackgroundHookIDs.count
        let cut = parts.count > fits
        return parts.prefix(fits).enumerated().map { index, part in
            "[Cantrip] The conversation was compacted. The user's current message with its full background, part \(index + 1) of "
                + "\(min(parts.count, fits)); it replaces every \"unchanged\" note in that message.\n" + part
                + (cut && index == fits - 1 ? "\n[The rest didn't fit; look it up with Cantrip's commands if you need it.]" : "")
        }
    }

    /// A root `assistant` message Claude sent instead of an answer because the plan is used up
    /// (its `error` field is `rate_limit` or `billing_error`): the message to show, and the code.
    static func usageLimitMessage(_ event: [String: Any]) -> (text: String, report: UsageLimitReport)? {
        guard let error = event["error"] as? String, ["rate_limit", "billing_error"].contains(error) else { return nil }
        let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (text.isEmpty ? "Claude usage limit reached." : text, UsageLimitReport(code: error, resetsAt: nil))
    }

    /// Records a `rate_limit_event` for the Usage Limits screen, and returns the window that is
    /// used up (status `rejected`) with the time it opens again; a model tier's own window
    /// (`seven_day_opus`) limits only those models.
    static func rateLimitEvent(_ event: [String: Any], tracker: UsageTracker = .shared) -> UsageLimitReport? {
        guard let info = event["rate_limit_info"] as? [String: Any],
              let resets = info["resetsAt"] as? TimeInterval else { return nil }
        // Utilization appears only in some CLI versions/situations;
        // grab it under any of its known names when present.
        let rawUtil = (info["utilization"] ?? info["used_percentage"]
            ?? info["percentUsed"] ?? info["percent_used"]) as? Double
        let percent = rawUtil.map { $0 <= 1.0 ? $0 * 100 : $0 }
        let type = info["rateLimitType"] as? String ?? "window"
        let status = info["status"] as? String ?? "unknown"
        tracker.updateRateLimit(type: type, resetsAtEpoch: resets, status: status, percentUsed: percent)
        guard status == "rejected" else { return nil }
        return UsageLimitReport(code: "rate_limit/\(type)", resetsAt: Date(timeIntervalSince1970: resets),
                                scope: BackendLimitTracker.claudeScope(window: type),
                                window: info["rateLimitType"] as? String)
    }

    /// Copilot's watcher and parallel-request conventions, in Claude Code's terms.
    static let subagentGuidance = """
    For passive waiting after you have already started an external build, TestFlight upload, \
    download, or similar long-running job, launch one background agent (Agent tool, \
    run_in_background: true) whose description starts with `watch-`. Its only job is to wait \
    with a bounded timeout, verify the terminal result, and report it; it must not edit files \
    or start the job again. Continue all independent work immediately, and when your immediate \
    work is done, briefly tell the user the watcher is continuing and end your turn. Cantrip \
    keeps the run open and you are woken with the watcher's result, so continue from the exact \
    point you paused. Never use the `watch-` prefix for implementation, research, or other \
    delegated work.

    When Cantrip forwards a user message it judged independent of your current task, it asks \
    you to hand it to a background agent whose description starts with `side-`. Launch it, then \
    keep working on your current task; reply to that request in the chat when its result \
    arrives. Use the `side-` prefix only for those forwarded requests.
    """

    private func writeControlRequest(_ request: [String: Any], id: String = "cantrip-\(UUID().uuidString)") {
        do {
            guard let handle = stdinHandle else { throw CocoaError(.fileWriteUnknown) }
            var data = try JSONSerialization.data(withJSONObject: [
                "type": "control_request", "request_id": id, "request": request,
            ])
            data.append(10)
            try handle.write(contentsOf: data)
        } catch {
            Log.write("claude: could not send \(request["subtype"] ?? "a control request"): \(error.localizedDescription)")
            stopRequests.removeValue(forKey: id)?(.failure(SubagentCancelError.sessionUnavailable))
        }
    }

    /// What the user chose for Claude in Cantrip ("Act on my behalf" or Permissions). Home always
    /// launches Claude in default mode so every tool reaches Cantrip; the choice is applied here.
    private var homeApproval: CantripHomeApproval { .chosen(for: .claudeCode, settings: settings) }

    /// Whether Cantrip's PreToolUse hook checks each tool call: Home and child tabs always, other
    /// tabs while the agent policy, Seatbelt sandbox, or any host Cantrip PreToolUse hooks are on.
    private var checksToolCalls: Bool {
        let sandboxActive = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: processWorkdir).effectiveMode.isActive
        return !readOnly && (guardrail != nil || sandboxActive || AgentPolicyGate.enforcesEverywhere || CantripHookEngine.shared.hasEnabledPreToolHooks)
    }

    private var enablesPostEditLSPDiagnostics: Bool {
        CopilotBackend.enablesPostEditDiagnostics(
            allowTools: true,
            readOnly: readOnly,
            guardrail: guardrail,
            tabID: tabID
        )
    }

    /// Cantrip's PreToolUse / PostToolUse hook callback handler.
    private func answerPolicyHook(id: String, request: [String: Any]) {
        let undecided: [String: Any] = ["continue": true]
        let callbackID = request["callback_id"] as? String
        if let part = Self.homeBackgroundHookIDs.firstIndex(where: { $0 == callbackID }) {
            let parts = turnRequest?.homeSnapshot.map { Self.homeBackgroundParts($0.prompt) } ?? []
            if part == 0 {
                onHomeContextLoss?()
                if !parts.isEmpty { Log.write("claude: compacted during a turn; giving Home's background back in \(parts.count) part(s)") }
            }
            sendControlResponse(id: id, response: parts.indices.contains(part)
                ? ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": parts[part]]] : undecided)
            return
        }
        if callbackID == Self.postEditHookID, enablesPostEditLSPDiagnostics,
           let input = request["input"] as? [String: Any],
           let tool = input["tool_name"] as? String {
            let toolInput = input["tool_input"] as? [String: Any] ?? [:]
            let workdir = processWorkdir
            let tabKind = childPolicy != nil ? "child" : "regular"
            let tabID = self.tabID
            let owner = process
            let argsData = try? JSONSerialization.data(withJSONObject: toolInput)
            Task.detached(priority: .utility) { [weak self] in
                let decodedArgs = argsData.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
                let feedback = await LSPPostEditDiagnostics.shared.collect(
                    workspace: workdir,
                    tabKind: tabKind,
                    tool: tool,
                    arguments: decodedArgs,
                    tabID: tabID
                )
                self?.queue.async { [weak self] in
                    guard let self, self.process === owner else { return }
                    if let feedback, !feedback.isEmpty {
                        self.currentOnEvent?(.activity(ToolActivity(
                            id: "lsp-post-\(UUID().uuidString)",
                            title: "LSP post-edit diagnostics",
                            toolName: "Cantrip LSP",
                            state: .succeeded,
                            input: tool,
                            output: feedback,
                            fileChanges: []
                        )))
                        self.sendControlResponse(id: id, response: [
                            "continue": true,
                            "hookSpecificOutput": [
                                "hookEventName": "PostToolUse",
                                "additionalContext": feedback,
                            ],
                        ])
                    } else {
                        self.sendControlResponse(id: id, response: undecided)
                    }
                }
            }
            return
        }
        guard callbackID == Self.policyHookID, checksToolCalls,
              let input = request["input"] as? [String: Any],
              let tool = input["tool_name"] as? String, tool != "AskUserQuestion" else {
            sendControlResponse(id: id, response: undecided)
            return
        }
        let toolInput = input["tool_input"] as? [String: Any] ?? [:]
        let action = CantripHomeActionRequest(claudeTool: tool, input: toolInput)
        if action.kind == .shell, let childPolicy {
            // A child tab's shared-resource turn (Simulator, builds, deploys) comes first.
            let owner = process
            childPolicy(action, { [weak self] verdict in
                self?.queue.async {
                    guard let self, self.process === owner else { return }
                    switch verdict {
                    case .proceed: self.decideWithPolicy(id: id, action: action, rawToolInput: toolInput)
                    case .deny(let reason): self.answerHook(id: id, "deny", reason)
                    }
                }
            }, { [weak self] status in
                self?.queue.async {
                    guard let self, self.process === owner else { return }
                    self.currentOnEvent?(.status(status))
                }
            })
            return
        }
        decideWithPolicy(id: id, action: action, rawToolInput: toolInput)
    }

    private func answerHook(
        id: String,
        _ permission: String,
        _ reason: String? = nil,
        updatedInput: [String: Any]? = nil,
        additionalContext: String? = nil
    ) {
        var output: [String: Any] = ["hookEventName": "PreToolUse", "permissionDecision": permission]
        if let reason { output["permissionDecisionReason"] = reason }
        if let updatedInput, !updatedInput.isEmpty { output["updatedInput"] = updatedInput }
        if let additionalContext, !additionalContext.isEmpty { output["additionalContext"] = additionalContext }
        sendControlResponse(id: id, response: ["hookSpecificOutput": output])
    }

    private func decideWithPolicy(id: String, action: CantripHomeActionRequest, rawToolInput: [String: Any] = [:]) {
        let hookCtx = CantripHookContext(
            tabID: tabID,
            workdir: processWorkdir,
            backend: BackendKind.claudeCode.rawValue,
            tabKind: childPolicy != nil ? "child" : (guardrail != nil ? "home" : "regular")
        )
        let stringArgs = rawToolInput.reduce(into: [String: String]()) { acc, kv in
            if let s = kv.value as? String { acc[kv.key] = s }
        }
        let evaluation = AgentPolicyGate.decideWithHooks(
            action, guardrail: guardrail, approval: homeApproval,
            label: guardrailLabel, workdir: processWorkdir,
            context: WorkspaceSandboxRuntimeRegistry.shared.policyContext(for: tabID, workdir: processWorkdir),
            privacy: PrivacyRunRestrictions.restriction(for: self),
            agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
            consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID),
            hookContext: hookCtx,
            rawArgs: stringArgs.isEmpty ? nil : stringArgs
        )
        var rewrittenInput: [String: Any]? = nil
        if evaluation.updatedCommand != nil || evaluation.updatedInput != nil {
            var next = rawToolInput
            if let cmd = evaluation.updatedCommand { next["command"] = cmd }
            if let pairs = evaluation.updatedInput {
                for (k, v) in pairs { next[k] = v }
            }
            rewrittenInput = next
        }
        switch evaluation.outcome {
        case .deny(let reason, let by):
            currentOnEvent?(.activity(AgentPolicyGate.denialActivity(action, reason: reason, by: by)))
            answerHook(id: id, "deny", reason, additionalContext: evaluation.additionalContext)
        case .allow where evaluation.outcome.explicitlyAllowed:
            answerHook(id: id, "allow", updatedInput: rewrittenInput, additionalContext: evaluation.additionalContext)
        case .allow, .prompt:
            if rewrittenInput != nil || evaluation.additionalContext != nil {
                var output: [String: Any] = ["hookEventName": "PreToolUse"]
                if let rewrittenInput, !rewrittenInput.isEmpty { output["updatedInput"] = rewrittenInput }
                if let ctx = evaluation.additionalContext, !ctx.isEmpty { output["additionalContext"] = ctx }
                sendControlResponse(id: id, response: ["continue": true, "hookSpecificOutput": output])
            } else {
                sendControlResponse(id: id, response: ["continue": true])
            }
        case .ask(let title, let detail, let scope, let source, let what):
            askPolicy(id: id, title: title, detail: detail, scope: scope, source: source, action: what) { [weak self] allowed, reason in
                self?.answerHook(
                    id: id,
                    allowed ? "allow" : "deny",
                    reason,
                    updatedInput: allowed ? rewrittenInput : nil,
                    additionalContext: allowed ? evaluation.additionalContext : nil
                )
            }
        }
    }

    /// Cantrip's approval card for a call the policy asks about; `answer` runs on the queue.
    private func askPolicy(id: String, title: String, detail: String, scope: String, source: String, action: String,
                           answer: @escaping (Bool, String?) -> Void) {
        if approvedScopes.contains(scope) { return answer(true, nil) }
        let owner = process
        let pending = BackendInputRequest(kind: .approval, source: source, title: title, detail: detail) { [weak self] reply in
            self?.queue.async {
                guard let self, self.process === owner,
                      self.inputRequests.removeValue(forKey: id) != nil else { return }
                if reply.decision == .approve {
                    self.approvedScopes.insert(scope)
                    answer(true, nil)
                } else {
                    answer(false, AgentPolicyGate.declined(action, answered: reply.decision == .deny))
                }
            }
        }
        Log.write("policy: asking the user before \(action)")
        inputRequests[id] = pending
        currentOnEvent?(.inputRequired(pending))
    }

    /// Answers a permission request with the policy; false falls through to a normal approval.
    /// Asked actions become an approval request that answers the control request later.
    private func answerWithPolicy(tool: String, input: [String: Any], id: String) -> Bool {
        let request = CantripHomeActionRequest(claudeTool: tool, input: input)
        let outcome = AgentPolicyGate.decide(request, guardrail: guardrail, approval: homeApproval,
                                             label: guardrailLabel, workdir: processWorkdir,
                                             privacy: PrivacyRunRestrictions.restriction(for: self),
                                             agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
                                             consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID))
        switch outcome {
        case .deny(let reason, let by):
            currentOnEvent?(.activity(AgentPolicyGate.denialActivity(request, reason: reason, by: by)))
            sendControlResponse(id: id, response: ["behavior": "deny", "message": reason])
            return true
        case .allow:
            sendControlResponse(id: id, response: ["behavior": "allow", "updatedInput": input])
            return true
        case .prompt:
            return false
        case .ask(let title, let detail, let scope, let source, let what):
            askPolicy(id: id, title: title, detail: detail, scope: scope, source: source, action: what) { [weak self] allowed, reason in
                self?.sendControlResponse(id: id, response: allowed ? ["behavior": "allow", "updatedInput": input]
                                                                   : ["behavior": "deny", "message": reason ?? ""])
            }
            return true
        }
    }

    private func sendControlResponse(id: String, response: [String: Any]) {
        do {
            guard let handle = stdinHandle else { throw CocoaError(.fileWriteUnknown) }
            var data = try JSONSerialization.data(withJSONObject: [
                "type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]
            ])
            data.append(10)
            try handle.write(contentsOf: data)
        } catch {
            fail(.crashed("Could not deliver your response to Claude. It was not retried."))
        }
    }

    private func askQuestion(id: String, input: [String: Any], questions: [[String: Any]], answers: [String: String]) {
        guard let question = questions.first, let text = question["question"] as? String else {
            sendControlResponse(id: id, response: ["behavior": "allow",
                "updatedInput": input.merging(["answers": answers]) { _, new in new }])
            return
        }
        let options = (question["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
        let owner = process
        let pending = BackendInputRequest(kind: .question, source: "Claude Code", title: "Your answer is needed",
            detail: text, choices: options, allowsFreeform: true) { [weak self] answer in
            self?.queue.async {
                guard let self, self.process === owner, self.inputRequests.removeValue(forKey: id) != nil else { return }
                guard answer.decision == .submit, let value = answer.text else {
                    self.sendControlResponse(id: id, response: ["behavior": "deny",
                                                                "message": Self.unansweredQuestionMessage(answer.decision)])
                    return
                }
                var answers = answers
                answers[text] = value
                self.askQuestion(id: id, input: input, questions: Array(questions.dropFirst()), answers: answers)
            }
        }
        inputRequests[id] = pending
        currentOnEvent?(.inputRequired(pending))
    }

    /// What the agent hears when a question closes without an answer: an explicit cancel by the
    /// user, or (only for requests with a fixed lifetime) no reply in time, which is not a dismissal.
    static func unansweredQuestionMessage(_ decision: InputRequestAnswer.Decision) -> String {
        decision == .unanswered
            ? "The user hasn't answered yet: the question is unanswered, not dismissed. Don't assume an answer; ask again or wait for their reply."
            : "User cancelled the question."
    }

    private func cancelInputs() {
        let requests = Array(inputRequests.values)
        inputRequests.removeAll()
        for request in requests { request.cancel() }
    }

    static func callContext(_ usage: [String: Any], subagent: Bool) -> BackendContextUsage {
        let cached = usage["cache_read_input_tokens"] as? Int
        let input = (usage["input_tokens"] as? Int).map {
            $0 + (usage["cache_creation_input_tokens"] as? Int ?? 0) + (cached ?? 0)
        }
        // The first content block is not a final output count. Keep the result-level total separate.
        return BackendContextUsage(tokens: subagent ? nil : input,
                                   invocation: BackendCallUsage(input: input, cached: cached, subagent: subagent))
    }

    private func resolveClaudePath() -> String? {
        ToolLocator.shared.claude(configured: settings.claudePath)
    }

    private var activeSandboxProfile: MaterializedSandboxProfile?

    private func startProcess(workdir: String) {
        guard let claudePath = resolveClaudePath() else {
            Log.write("claude CLI not found")
            fail(.crashed("Couldn't find the `claude` CLI. Set its path in Settings."))
            return
        }
        let sandboxMode = WorkspaceSandboxRuntimeRegistry.shared.resolution(for: tabID, workdir: workdir).effectiveMode
        if sandboxMode.isActive {
            do {
                try WorkspaceSandbox.validateLaunch(mode: sandboxMode, backend: .claudeCode, workdir: workdir)
            } catch {
                fail(TurnEnd(reason: .denied, message: error.localizedDescription))
                return
            }
        }
        Log.write("launching \(claudePath) (streaming input), workdir=\(workdir), sandbox=\(sandboxMode.rawValue)")

        var args = ["-p", "--input-format", "stream-json",
                    "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages"]
        if !readOnly { args += ["--permission-prompt-tool", "stdio"] }
        if !model.isEmpty { args += ["--model", model] }
        if !effort.isEmpty { args += ["--effort", effort] }
        if readOnly {
            args += ["--permission-mode", "plan"] // read-only tool set
        } else if guardrail != nil || sandboxMode.isActive {
            // Cantrip's PreToolUse hook runs before Claude's allow rules; default mode sends anything
            // else undecided over stdio and never enters bypassPermissions while sandboxed.
            args += ["--permission-mode", "default"]
        } else if settings.allowActions {
            args += ["--permission-mode", "bypassPermissions"]
        } else if settings.claudePermissionMode != "default" {
            args += ["--permission-mode", settings.claudePermissionMode]
        }
        if let sessionID { args += ["--resume", sessionID] }
        if !disallowedTools.isEmpty {
            args += ["--disallowedTools", disallowedTools.joined(separator: ",")]
        }
        // Commits and PRs carry no Claude attribution (its trailer has an email address the
        // privacy scan rejects); a folder's `claudeMdExcludes` join the same settings.
        // Without `showThinkingSummaries` the CLI sends thinking blocks with empty text (2.1.356).
        var extraSettings: [String: Any] = ["showThinkingSummaries": true]
        if let systemPromptOverride, !systemPromptOverride.isEmpty {
            args += ["--system-prompt", systemPromptOverride]
        } else {
            // Claude Code has no per-session files folder, so images go to Cantrip's output folder.
            var guidance = RemoteGeneratedImages.agentGuidance(sessionFilesFolder: false) + "\n\n" + ReplyVisibility.guidance
                + "\n\n" + CardComposer.richCardGuidance(command: TabInsight.command)
            if !readOnly {
                guidance += "\n\n" + Self.subagentGuidance
                guidance += "\n\n" + SimulatorPool.agentGuidance(command: TabInsight.command)
                guidance += "\n\n" + HomeUpcoming.agentGuidance(command: TabInsight.command)
                if let fleet = FleetCoordinator.agentGuidance(command: TabInsight.command) {
                    guidance += "\n\n" + fleet
                }
            }
            if let homeProtocol { guidance += "\n\n" + homeProtocol }
            // Rules for this folder kept in Cantrip; their CLAUDE.md mirrors (for Claude in a terminal) are skipped.
            if !SpecialistAgentRuntimeRegistry.isSpecialistAgentSession(tabID) {
                let folderRules = FolderInstructions()
                if let rules = folderRules.guidance(for: workdir) {
                    guidance += "\n\n" + rules
                    currentOnEvent?(.context(BackendContextUsage(projectRuleCharacters: rules.count)))
                }
                let excludes = folderRules.claudeExcludes(for: workdir)
                if !excludes.isEmpty { extraSettings["claudeMdExcludes"] = excludes }
            }
            args += ["--append-system-prompt", guidance]
        }
        args += ["--settings", CommitAttribution.claudeSettingsJSON(adding: extraSettings)]
        // MCP servers from enabled+approved plugins (see Plugins.swift), and Cantrip's shared list
        // (before it exists, the Copilot CLI's own local servers), so every backend reaches the same tools.
        let shared = MCPRegistry.load().flatMap { $0.importedAt == nil ? nil : $0 }.map {
            MCPBackendConfig.claudeConfigPath(tab: tabID, excluded: excludedMcpServers.union(MCPBackendConfig.tabDisabled(tabID)),
                                              snapshot: $0)
        } ?? (strictMCPConfig ? nil : ClaudeSharedMCP.configPath())
        let mcpConfigs = strictMCPConfig ? [shared].compactMap { $0 } : [PluginManager.claudeMCPConfigPath(), shared].compactMap { $0 }
        if strictMCPConfig {
            args.append("--strict-mcp-config")
        }
        if !mcpConfigs.isEmpty {
            args += ["--mcp-config"] + mcpConfigs
        }

        let p = Process()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = ToolPath.value(inherited: env["PATH"])
        EnvironmentProfiles.apply(to: &env, workdir: workdir)
        if let tabID { env[TabInsight.tabIDVariable] = tabID.uuidString }
        env[TabInsight.backendVariable] = BackendKind.claudeCode.rawValue
        var extraAllowedEnvKeys: Set<String> = []
        if !readOnly {
            do {
                let broker = try RemoteAskpass(process: p) { [weak self] request in
                    self?.queue.async {
                        guard let self, self.process === p, self.turnInFlight else { request.cancel(); return }
                        self.currentOnEvent?(.inputRequired(request))
                    }
                }
                env.merge(broker.environment) { _, new in new }
                extraAllowedEnvKeys.formUnion(broker.environment.keys)
                askpass = broker
            } catch {
                fail(.crashed("Could not prepare secure Claude input. The process was not started."))
                return
            }
        }
        if sandboxMode.isActive {
            do {
                let wrapped = try WorkspaceSandbox.prepareWrappedLaunch(
                    executable: claudePath,
                    arguments: args,
                    baseEnvironment: env,
                    workspace: workdir,
                    mode: sandboxMode,
                    tabID: tabID,
                    backend: .claudeCode,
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
            } catch {
                fail(TurnEnd(reason: .denied, message: "Seatbelt sandbox failed closed for Claude Code: \(error.localizedDescription)"))
                return
            }
        } else {
            p.executableURL = URL(fileURLWithPath: claudePath)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: workdir)
            p.environment = env
            activeSandboxProfile?.cleanup()
            activeSandboxProfile = nil
        }

        let stdout = Pipe()
        let stderr = Pipe()
        p.standardOutput = stdout
        p.standardError = stderr
        // Critical: claude -p waits for stdin EOF when spawned from a GUI app.
        // Keep stdin open: this is the channel for follow-ups & injections.
        let stdinPipe = Pipe()
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        p.standardInput = stdinPipe

        // Drain stderr continuously so the pipe never fills and blocks the process.
        var errData = Data()
        stderr.fileHandleForReading.readabilityHandler = { handle in
            errData.append(handle.availableData)
        }

        var buffer = Data()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { return }
            buffer.append(data)
            // Process complete lines — on the backend's serial queue, so
            // handleLine's state (turn flags, activities, event sink)
            // is synchronized with send/inject/interrupt.
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                // A replaced process's last lines (a retry already started) never reach the new turn.
                self?.queue.async { guard let self, self.process === p else { return }; self.handleLine(lineData) }
            }
        }

        p.terminationHandler = { [weak self] proc in
            Log.write("claude exited, status=\(proc.terminationStatus), reason=\(proc.terminationReason.rawValue)")
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            // A cancelled/superseded process (its slot was reassigned or
            // cleared) must not emit events or clobber the current run's
            // handles — SIGKILL escalation can land seconds after cancel().
            guard let self, self.process === proc else { return }
            if proc.terminationStatus != 0 {
                errData.append(stderr.fileHandleForReading.readDataToEndOfFile())
            }
            let errText = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // On the backend's queue, after the lines this process already wrote (its error `result`).
            self.queue.async { self.processEnded(proc, stderr: errText) }
        }

        do {
            try p.run()
            process = p
            costs.processStarted(resuming: sessionID)
            stdinHandle = stdinPipe.fileHandleForWriting
            processWorkdir = workdir
            processSignature = launchSignature(workdir: workdir)
            var hooks: [String: Any] = [:]
            if checksToolCalls {
                hooks["PreToolUse"] = [["matcher": "", "hookCallbackIds": [Self.policyHookID]]]
            }
            if enablesPostEditLSPDiagnostics {
                hooks["PostToolUse"] = [["matcher": "Edit|Write|MultiEdit|NotebookEdit", "hookCallbackIds": [Self.postEditHookID]]]
            }
            if onHomeContextLoss != nil {
                hooks["SessionStart"] = [["matcher": "compact", "hookCallbackIds": Self.homeBackgroundHookIDs]]
            }
            if !hooks.isEmpty {
                writeControlRequest([
                    "subtype": "initialize",
                    "hooks": hooks,
                ])
            }
            turnInFlight = false
            suppressUntilResult = false
            Log.write("claude started, pid=\(p.processIdentifier)")
        } catch {
            Log.write("launch failed: \(error.localizedDescription)")
            fail(.crashed("Failed to launch claude: \(error.localizedDescription)"))
        }
    }

    private func fail(_ end: TurnEnd) { fail(end, to: currentOnEvent) }

    private func fail(_ end: TurnEnd, to onEvent: ((BackendEvent) -> Void)?) {
        BackendEvent.ending(end, failure: end.message).forEach { onEvent?($0) }
    }

    /// Why a turn ended, from its `result` and the root's last message: `terminal_reason` says who
    /// stopped it, `error` and `api_error_status` what the API answered, `stop_reason` how the
    /// model's own reply ended. A name that says nothing more than "it failed" leaves the message to speak.
    static func turnEnd(_ result: [String: Any], error: String?, stopReason: String?, usageLimited: Bool, message: String) -> TurnEnd {
        let terminal = result["terminal_reason"] as? String
        let stop = result["stop_reason"] as? String ?? stopReason
        let status = result["api_error_status"] as? Int
        func end(_ reason: TurnEnd.Reason, _ code: String?) -> TurnEnd { TurnEnd(reason: reason, code: code, message: message) }
        if usageLimited { return end(.usageLimit, error ?? "rate_limit") }
        switch terminal {
        case "aborted_streaming", "aborted_tools": return end(.cancelled, terminal)
        case "hook_stopped", "stop_hook_prevented": return end(.denied, terminal)
        case "max_turns": return end(.turnLimit, terminal)
        case "blocking_limit", "prompt_too_long", "rapid_refill_breaker": return end(.contextFull, terminal)
        default: break
        }
        switch error {
        case "rate_limit", "billing_error": return end(.usageLimit, error)
        case "authentication_failed", "oauth_org_not_allowed": return end(.unauthorized, error)
        case "model_not_found": return end(.modelUnavailable, error)
        case "max_output_tokens": return end(.outputLimit, error)
        case "server_error" where status == nil, "overloaded" where status == nil: return end(.serverError, error)
        default: break
        }
        switch stop {
        case "refusal": return end(.refusal, stop)
        case "max_tokens": return end(.outputLimit, stop)
        case "model_context_window_exceeded": return end(.contextFull, stop)
        default: break
        }
        guard result["is_error"] as? Bool == true else { return .finished }
        return .stated(nil, httpStatus: status, code: status == nil ? error ?? terminal : nil, message: message)
    }

    /// Claude Code couldn't start a turn: an error `result` with no reply text and the CLI's reason
    /// (2.1.353, `--resume` for a session whose transcript is gone: `startup_failure_reason`
    /// `resume_target_not_found`, `errors: ["No conversation found with session ID: …"]`), after
    /// which the process exits 1 with the same text on stderr.
    struct StartupFailure: Equatable {
        let reason: String?
        let message: String

        static let staleResumeReason = "resume_target_not_found"
        static let staleResumeStderr = "No conversation found with session ID"

        /// The error `result`'s reason and message when it carries no reply text; nil otherwise.
        static func parse(_ obj: [String: Any]) -> StartupFailure? {
            guard obj["type"] as? String == "result", obj["is_error"] as? Bool == true else { return nil }
            let result = (obj["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let reason = obj["startup_failure_reason"] as? String
            guard reason != nil || result.isEmpty else { return nil }
            let errors = (obj["errors"] as? [String] ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let message = errors.isEmpty ? (result.isEmpty ? reason ?? (obj["subtype"] as? String ?? "error") : result)
                : errors.joined(separator: "; ")
            return StartupFailure(reason: reason, message: message)
        }
    }

    /// The process ended (on the backend's queue). A turn it couldn't start fails with its exit
    /// status and stderr; a saved session that no longer exists is dropped and the turn is sent
    /// once more in a new session, which gets the tab's earlier turns.
    private func processEnded(_ proc: Process, stderr: String) {
        guard process === proc else { return }
        startupFailureKill?.cancel()
        startupFailureKill = nil
        process = nil
        stdinHandle = nil
        let onEvent = currentOnEvent
        let failure = startupFailure
        startupFailure = nil
        let status = proc.terminationStatus
        let staleResume = failure?.reason == StartupFailure.staleResumeReason
            || (status != 0 && stderr.contains(StartupFailure.staleResumeStderr))
        let ended = BackendProcessExit(backend: "Claude Code", status: status, stderr: BackendProcessExit.clipped(stderr),
                                      reason: failure?.reason ?? (staleResume ? StartupFailure.staleResumeReason : nil))
        if staleResume {
            let gone = sessionID ?? "?"
            sessionID = nil
            if persistsSession { UserDefaults.standard.removeObject(forKey: seenTurnsKey) }
            if !freshRetrySpent, let request = turnRequest, let onEvent {
                freshRetrySpent = true
                Log.write("claude: saved session \(gone) no longer exists; retrying the turn once in a new session")
                var recovered = ended
                recovered.recovery = "retried in a new Claude Code session"
                onEvent(.processExit(recovered))
                onEvent(.status("Starting a new Claude Code session…"))
                cancelInputs()
                askpass?.stop()
                resetBackgroundTracking()
                startProcess(workdir: processWorkdir)
                guard process != nil else { return } // startProcess reported why it couldn't
                askpass?.beginTurn()
                countedRootMessages.removeAll()
                writeUserMessage(promptWithMissedTurns(request.forLiveSession(nil)))
                return
            }
            Log.write("claude: saved session \(gone) no longer exists; dropped it")
        }
        if let failure {
            turnInFlight = false
            onEvent?(.processExit(ended))
            let detail = ended.stderr.isEmpty || failure.message.contains(ended.stderr) ? failure.message
                : failure.message + "\n" + ended.stderr
            fail(.crashed(code: failure.reason ?? "exit/\(status)", "Claude Code exited with status \(status) before starting the turn: \(detail)"), to: onEvent)
        } else if status != 0, proc.terminationReason != .uncaughtSignal {
            onEvent?(.processExit(ended))
            fail(.crashed(code: "exit/\(status)", ended.stderr.isEmpty ? "claude exited with status \(status)" : ended.stderr), to: onEvent)
        } else if turnInFlight, proc.terminationReason == .exit {
            // It quit by itself in the middle of a turn without its `result`: never a silent success.
            turnInFlight = false
            onEvent?(.processExit(ended))
            fail(.crashed(code: "exit/0", "Claude Code exited with status 0 before finishing the turn"
                + (ended.stderr.isEmpty ? "." : ": \(ended.stderr)")), to: onEvent)
        } else {
            // Exited cleanly between turns, or a signal ended it: the user's Stop.
            let end: TurnEnd = proc.terminationReason == .uncaughtSignal ? TurnEnd(reason: .cancelled, code: "signal/\(status)") : .finished
            BackendEvent.ending(end).forEach { onEvent?($0) }
        }
    }

    /// A startup failure's process normally exits at once; one that doesn't is stopped.
    private func scheduleStartupFailureKill() {
        startupFailureKill?.cancel()
        let owner = process
        let work = DispatchWorkItem { [weak self] in
            guard let self, let owner, self.process === owner, self.startupFailure != nil else { return }
            Log.write("claude: process \(owner.processIdentifier) reported a startup failure but kept running; stopping it")
            owner.terminate()
        }
        startupFailureKill = work
        queue.asyncAfter(deadline: .now() + 3, execute: work) // check:allow-timer: bounds a CLI that reported a startup failure but never exits
    }

    /// Where a message Cantrip wrote to the CLI has got to: queued, started (the agent has it), completed.
    private func noteInputLifecycle(_ obj: [String: Any], _ onEvent: (BackendEvent) -> Void) {
        guard let id = (obj["command_uuid"] as? String)?.lowercased(), let state = obj["state"] as? String else { return }
        reportsInputLifecycle = true
        if state == "queued" {
            queuedInputs.insert(id)
        } else {
            queuedInputs.remove(id)
            if state == "started" || state == "completed" { onEvent(.inputRead([id])) }
        }
    }

    private func handleLine(_ data: Data) {
        guard let onEvent = currentOnEvent else { return }
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            Log.write("unparseable line (\(data.count) bytes): \(String(data: data.prefix(200), encoding: .utf8) ?? "?")")
            return
        }
        if type != "stream_event" { Log.write("line type=\(type)") }

        // A startup failure names the session it couldn't open; that one isn't kept.
        let startupFailure = StartupFailure.parse(obj)
        if let sid = obj["session_id"] as? String, startupFailure?.reason == nil { sessionID = sid }

        if type == "system", let subtype = obj["subtype"] as? String {
            if subtype == "init", let sessionID { onHomeSession?(sessionID) }
            // `compact_boundary`, and any other compaction the CLI reports, a stopped turn's too.
            if subtype.contains("compact") { onHomeContextLoss?() }
        }

        if type == "command_lifecycle" {
            noteInputLifecycle(obj, onEvent)
            return
        }

        // Aborted-turn suppression (see interruptTurn): drop everything
        // from the interrupted turn, up to and including its terminal
        // `result`, so it can't leak into the next turn's event sink.
        // (The interrupted turn's cost/usage is knowingly not recorded; its total still counts as
        // the next turn's start, so that turn isn't charged for it.)
        // Deliberately does NOT touch turnInFlight — that may already
        // describe a successor turn queued behind the interrupt.
        if suppressUntilResult {
            if type == "result" {
                suppressUntilResult = false
                _ = turnCost(of: obj)
                Log.write("interrupt: aborted turn's result consumed")
            }
            return
        }
        if type == "result" {
            turnInFlight = false
            askpass?.endTurn()
            cancelInputs()
            if let turnOpener { queuedInputs.remove(turnOpener) }
            turnOpener = nil
        }

        switch type {
        case "control_response":
            guard let response = obj["response"] as? [String: Any],
                  let id = response["request_id"] as? String,
                  let stop = stopRequests.removeValue(forKey: id) else { return }
            if response["subtype"] as? String == "success" {
                Log.write("claude: background task stop confirmed")
                stop(.success(true))
            } else {
                stop(.failure(SubagentCancelError.server(
                    response["error"] as? String ?? "Claude Code couldn't stop that agent.")))
            }
        case "control_request":
            guard let id = obj["request_id"] as? String,
                  let request = obj["request"] as? [String: Any] else { return }
            if request["subtype"] as? String == "hook_callback" {
                answerPolicyHook(id: id, request: request)
                return
            }
            guard request["subtype"] as? String == "can_use_tool" else {
                sendControlResponse(id: id, response: ["behavior": "deny", "message": "Unsupported interactive request."])
                return
            }
            let tool = request["tool_name"] as? String ?? "tool"
            let input = request["input"] as? [String: Any] ?? [:]
            if readOnly {
                sendControlResponse(id: id, response: ["behavior": "deny", "message": "Read-only session."])
            } else if tool != "AskUserQuestion", checksToolCalls,
                      answerWithPolicy(tool: tool, input: input, id: id) {
                // Answered now, or once the user responds to the approval request.
            } else if tool == "AskUserQuestion",
                      let questions = input["questions"] as? [[String: Any]], !questions.isEmpty {
                askQuestion(id: id, input: input, questions: questions, answers: [:])
            } else {
                let detail = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]))
                    .flatMap { String(data: $0, encoding: .utf8) } ?? tool
                let owner = process
                let pending = BackendInputRequest(kind: .approval, source: "Claude Code",
                    title: "Allow \(tool)?", detail: detail) { [weak self] answer in
                    self?.queue.async {
                        guard let self, self.process === owner, self.inputRequests.removeValue(forKey: id) != nil else { return }
                        self.sendControlResponse(id: id, response: answer.decision == .approve
                            ? ["behavior": "allow", "updatedInput": input]
                            : ["behavior": "deny", "message": "The user declined or cancelled this action."])
                    }
                }
                inputRequests[id] = pending
                onEvent(.inputRequired(pending))
            }
        case "control_cancel_request":
            if let id = obj["request_id"] as? String { inputRequests.removeValue(forKey: id)?.cancel() }
        case "stream_event":
            // Token-level streaming (--include-partial-messages).
            guard let event = obj["event"] as? [String: Any],
                  let eventType = event["type"] as? String else { return }
            if eventType == "content_block_start",
               let block = event["content_block"] as? [String: Any] {
                switch block["type"] as? String {
                case "text" where hasEmittedText:
                    onEvent(.textDelta("\n\n")) // separate consecutive blocks
                case "thinking" where hasEmittedThinking:
                    onEvent(.thinkingDelta("\n\n"))
                default:
                    break
                }
            } else if eventType == "content_block_delta",
                      let delta = event["delta"] as? [String: Any] {
                switch delta["type"] as? String {
                case "text_delta":
                    if let text = delta["text"] as? String, !text.isEmpty {
                        hasEmittedText = true
                        onEvent(.textDelta(text))
                    }
                case "thinking_delta":
                    if let text = delta["thinking"] as? String, !text.isEmpty {
                        hasEmittedThinking = true
                        onEvent(.thinkingDelta(text))
                    }
                default:
                    break // signature_delta etc.
                }
            }
        case "assistant":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return }
            let parentID = obj["parent_tool_use_id"] as? String
            if parentID == nil {
                rootError = obj["error"] as? String
                rootStopReason = message["stop_reason"] as? String
            }
            if parentID == nil, let limit = Self.usageLimitMessage(obj) {
                usageLimitText = limit.text
                if usageLimitReport == nil { usageLimitReport = limit.report }
            }
            if let parentID, var parent = activities[parentID], parent.subagent != nil {
                // A subagent's own message: feed the monitor, keep it out of the answer.
                let messageID = message["id"] as? String
                let firstReport = messageID.map { countedSubagentMessages.insert($0).inserted } ?? true
                let usage = firstReport ? message["usage"] as? [String: Any] : nil
                if let usage { onEvent(.context(Self.callContext(usage, subagent: true))) }
                parent.subagent?.tokens += (usage?["input_tokens"] as? Int ?? 0)
                    + (usage?["cache_creation_input_tokens"] as? Int ?? 0)
                    + (usage?["cache_read_input_tokens"] as? Int ?? 0)
                    + (usage?["output_tokens"] as? Int ?? 0)
                let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
                    .joined(separator: "\n")
                if let latest = SubagentInfo.clipped(text) { parent.subagent?.latestMessage = latest }
                if parent != activities[parentID] {
                    activities[parentID] = parent
                    onEvent(.activity(parent))
                }
            } else if parentID == nil, let messageID = message["id"] as? String,
                      countedRootMessages.insert(messageID).inserted,
                      let usage = message["usage"] as? [String: Any] {
                // Each root model call's full prompt: the context at that point in the turn.
                onEvent(.context(Self.callContext(usage, subagent: false)))
            }
            for block in content {
                switch block["type"] as? String {
                case "text":
                    // Text already streamed token-by-token via stream_event;
                    // the complete message would duplicate it.
                    break
                case "tool_use":
                    guard let id = block["id"] as? String else { continue }
                    let name = block["name"] as? String ?? "tool"
                    var activity = ToolActivityFactory.start(
                        id: id,
                        toolName: name,
                        arguments: block["input"]
                    )
                    if parentID == nil, ["Task", "Agent"].contains(name) {
                        let input = block["input"] as? [String: Any]
                        activity.subagent = SubagentInfo(
                            agentID: id,
                            name: input?["description"] as? String ?? "",
                            agentType: input?["subagent_type"] as? String ?? "general-purpose",
                            summary: "",
                            model: input?["model"] as? String,
                            background: input?["run_in_background"] as? Bool ?? false
                        )
                    }
                    if let parentID, var parent = activities[parentID] {
                        // Subagent step: nest under its Task activity.
                        parent.children.append(activity)
                        activities[parentID] = parent
                        childIndex[id] = parentID
                        onEvent(.activity(parent))
                    } else {
                        activities[id] = activity
                        onEvent(.activity(activity))
                    }
                default:
                    break
                }
            }
        case "user":
            guard let message = obj["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { return }
            for block in content where block["type"] as? String == "tool_result" {
                guard let id = block["tool_use_id"] as? String else { continue }
                let isError = block["is_error"] as? Bool ?? false
                let output = block["content"] ?? obj["tool_use_result"]
                if let parentID = childIndex.removeValue(forKey: id),
                   var parent = activities[parentID] {
                    // Complete the nested subagent step; re-emit the parent.
                    if let childIdx = parent.children.firstIndex(where: { $0.id == id }) {
                        parent.children[childIdx] = ToolActivityFactory.complete(
                            parent.children[childIdx], id: id,
                            success: !isError, output: output)
                    }
                    activities[parentID] = parent
                    onEvent(.activity(parent))
                    continue
                }
                var completed = ToolActivityFactory.complete(
                    activities.removeValue(forKey: id),
                    id: id,
                    success: !isError,
                    output: output
                )
                if let info = completed.subagent, info.isActive, !info.background || isError {
                    callTasks.removeValue(forKey: id).map { _ = taskCalls.removeValue(forKey: $0) }
                    completed = completed.finishing(as: isError ? .failed : .succeeded)
                    completed.subagent?.toolCalls = completed.children.count
                } else if completed.subagent?.isActive == true {
                    // Launched in the background: its steps keep nesting here until it reports.
                    activities[id] = completed
                }
                onEvent(.activity(completed))
            }
        case "result":
            if let startupFailure, startupFailure.reason != nil, process != nil {
                // The CLI exits next: its status and stderr decide the failure or a fresh-session retry.
                Log.write("claude: couldn't start the turn (\(startupFailure.reason ?? "")): \(startupFailure.message.prefix(200))")
                self.startupFailure = startupFailure
                scheduleStartupFailureKill()
                return
            }
            if let usage = obj["modelUsage"] as? [String: Any] {
                let windows = usage.compactMap { key, value -> (String, Int)? in
                    ((value as? [String: Any])?["contextWindow"] as? Int).map { (key, $0) }
                }
                if let window = windows.first(where: { $0.0 == rootModel })?.1 ?? windows.map(\.1).max() {
                    contextLimit = window
                    onEvent(.context(BackendContextUsage(limit: window)))
                }
            }
            if obj["total_cost_usd"] is NSNumber {
                let cost = turnCost(of: obj)
                let usage = obj["usage"] as? [String: Any]
                onEvent(.usage(BackendUsage(
                    backend: "Claude Code", costUSD: cost ?? 0,
                    inputTokens: (usage?["input_tokens"] as? Int ?? 0)
                        + (usage?["cache_creation_input_tokens"] as? Int ?? 0)
                        + (usage?["cache_read_input_tokens"] as? Int ?? 0),
                    outputTokens: usage?["output_tokens"] as? Int ?? 0,
                    cachedInputTokens: usage?["cache_read_input_tokens"] as? Int ?? 0,
                    modelCalls: max(1, obj["num_turns"] as? Int ?? 1),
                    reportsInput: usage?["input_tokens"] is Int,
                    reportsOutput: usage?["output_tokens"] is Int,
                    reportsCached: usage?["cache_read_input_tokens"] is Int,
                    reportsCost: cost != nil
                )))
            }
            if let isError = obj["is_error"] as? Bool, isError,
               let result = (obj["result"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? startupFailure?.message {
                // An error with no reply text (its reasons in `errors`) is a failure too, never a silent done.
                if let report = usageLimitReport { onEvent(.usageLimit(report)) }
                fail(Self.turnEnd(obj, error: rootError, stopReason: rootStopReason, usageLimited: usageLimitReport != nil, message: result), to: onEvent)
            } else if let limit = usageLimitText, !hasEmittedText {
                if let report = usageLimitReport { onEvent(.usageLimit(report)) }
                fail(TurnEnd(reason: .usageLimit, code: usageLimitReport?.code ?? rootError,
                             message: UsageLimit.isLimitError(limit) ? limit : "Claude usage limit reached: \(limit)"), to: onEvent)
            } else {
                // Local slash commands (/context, /cost, ...) answer with a synthetic message and
                // no streamed text; their output is only in the result.
                if !hasEmittedText, let result = obj["result"] as? String,
                   !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    hasEmittedText = true
                    onEvent(.textDelta(result))
                }
                // Turn complete — the process stays alive for the next
                // message, so "result" is now the end-of-turn signal.
                commitSeenTurns()
                rootEnd = Self.turnEnd(obj, error: rootError, stopReason: rootStopReason, usageLimited: false, message: "")
                finishRootTurn(onEvent)
            }
        case "tool_progress":
            // A long command or agent still running; nothing to show, but the run is alive.
            onEvent(.heartbeat)
        case "rate_limit_event":
            if let report = Self.rateLimitEvent(obj) { usageLimitReport = report }
        case "system":
            let subtype = obj["subtype"] as? String ?? ""
            if subtype == "init" {
                if let model = obj["model"] as? String { rootModel = model }
                if !turnInFlight, awaitingLateInput {
                    awaitingLateInput = false
                    wakeFallback?.cancel()
                    wakeFallback = nil
                    turnInFlight = true
                    countedRootMessages.removeAll()
                    onEvent(.status("Thinking…"))
                } else if !turnInFlight, waitingOnBackground {
                    // The CLI started a turn of its own: finished background work reports to the root.
                    let finished = finishedBackground
                    let parallel = finishedParallel
                    endBackgroundWait()
                    finishedBackground.removeAll()
                    finishedParallel = false
                    // hasEmittedText stays set, so the wake's reply starts a new paragraph.
                    turnInFlight = true
                    countedRootMessages.removeAll()
                    Log.write("claude: background work woke the root (\(finished.count) finished)")
                    onEvent(.status(BackgroundWaitStatus.resuming(parallel: parallel)))
                    onEvent(.backgroundWake(finished))
                } else {
                    if turnInFlight { finishedBackground.removeAll(); finishedParallel = false }
                    onEvent(.status("Thinking…"))
                }
            } else {
                handleTaskEvent(subtype, obj, onEvent)
            }
        default:
            break
        }
    }
}

extension ClaudeCodeBackend: CodeModePolicySource {
    var codeModePolicy: CodeModePolicy {
        CodeModePolicy(guardrail: guardrail, approval: homeApproval, label: guardrailLabel, workdir: processWorkdir,
                       privacy: PrivacyRunRestrictions.restriction(for: self),
                       agentPolicy: SpecialistAgentRuntimeRegistry.policy(forSessionID: tabID),
                       consultScope: SpecialistAgentRuntimeRegistry.consultScope(forChildID: tabID))
    }
}
