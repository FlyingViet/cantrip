import Foundation
import Combine

/// Drives the conversation: routes queries to the selected backend,
/// accumulates streamed output, and exposes state to the UI.
@MainActor
final class ChatSession: ObservableObject {
    @Published var messages: [ChatMessage] = [] {
        didSet {
            remoteMessageRevision = UUID()
            noteRemoteMutation()
        }
    }
    var remoteMessageRevision = UUID()
    var deltaStream = StreamedDeltaState()
    var remoteQueueRevision = UUID()
    @Published var isStreaming = false {
        didSet {
            if oldValue, !isStreaming { releaseSimulatorsWhenIdle() }
            RemoteControlServer.notifySessionMutated(self)
        }
    }
    @Published var isWaitingOnBackgroundWatchers = false
    @Published var statusText: String? {
        didSet { if statusText != oldValue { noteRemoteMutation() } }
    }
    @Published var focusRequested = false
    /// Image file paths pasted (⌘V) to attach to the next query.
    @Published var attachments: [String] = []
    /// Stop paused the queue: its messages stay, and run again only after Resume (or Send now on
    /// one). Saved per tab, so a paused queue stays paused across a restart.
    @Published var queuePaused = false {
        didSet {
            guard queuePaused != oldValue else { return }
            remoteQueueRevision = UUID()
            UserDefaults.standard.set(queuePaused, forKey: TabDefaults.queuePaused(id))
            RemoteControlServer.notifySessionMutated(self)
        }
    }
    /// Messages queued while a response is streaming (run in order after).
    @Published var queued: [QueuedPrompt] = [] {
        didSet {
            remoteQueueRevision = UUID()
            if queued.isEmpty, queuePaused { queuePaused = false }
            if !autoDeliveredItemIDs.isEmpty { autoDeliveredItemIDs.formIntersection(queued.map(\.id)) }
            scheduleQueueGrouping()
            scheduleQueuePlanning()
            RemoteControlServer.notifySessionMutated(self)
        }
    }
    /// Queued messages sent with Auto delivery (not commands, councils or very long messages), or
    /// queued from a paired client: auto-fork may start them in a child tab, once routing leaves
    /// them queued. So may Home handoffs (`isAutoForkCandidate`). An explicit Queue on the Mac
    /// means "after this".
    var autoDeliveredItemIDs: Set<UUID> = []
    /// A queued message's plan changed, or Auto routing left one in the queue (auto-fork checks).
    var onQueuePlansChanged: ((ChatSession) -> Void)?
    @Published var deliveryStatus: String?
    /// Live mid-turn steering note recently sent to this tab (cleared once acknowledged or when turn ends).
    @Published var tabSteeredNote: String?
    var tabSteeredAt: Date?
    var steeringReceipts = SteeringReceipts()
    /// Checkpoint run ID and optional reason set by `cleanPauseTab(reason:)`.
    @Published var tabPausedCheckpointID: UUID?
    @Published var tabPausedReason: String?
    /// Suggested plans for queued messages while this tab works (`QueuePlanning.swift`).
    @Published var queuePlans: [UUID: QueuePlan] = [:] {
        didSet {
            guard queuePlans != oldValue else { return }
            remoteQueueRevision = UUID()
            RemoteControlServer.notifySessionMutated(self)
            // A plan may free a handoff to join the turn at its pause (or leave it to auto-fork).
            scheduleDeliveryAtPause()
        }
    }
    var planningTask: Task<Void, Never>?
    var plannedKey = ""
    /// Set while a child tab's branch merges into this tab's checkout; the queue waits for it.
    var childMergeHold = false
    /// Prevents recursive `drainQueue()` calls when checking or reaping ended tab-owned waits.
    var isDrainingQueue = false
    /// Owning `HomeUpcoming` scheduler (wired by `HomeUpcoming.start(manager:)`; defaults to `.shared`).
    weak var upcoming: HomeUpcoming?
    var upcomingSource: HomeUpcoming { upcoming ?? .shared }
    /// Whether this tab holds incoming/queued work while it owns an active `cantrip schedule wait`.
    /// Regular project tabs serialize workspace edits, builds, and benchmarks, so queued work waits
    /// for their active waits to finish. Conversational sessions (Cantrip Home, Familiar, Watch
    /// Voice, Private Local, Muse, Private, and Home background sessions) routinely register passive
    /// background monitors while the user continues chatting freely.
    var holdsQueueForActiveWaits: Bool {
        !isAttendedHomeOrFamiliar && !isWatchVoice && !isCantripHomeBackground
            && !isLocalPrivate && !isPrivate && !isMuseTab
    }
    /// Active running `cantrip schedule wait` waits currently owned by this tab.
    var activeWaits: [RegisteredWait] { upcomingSource.activeWaits(forTab: id) }
    /// Active waits that hold this tab's queue (always empty for conversational Home/Familiar sessions).
    var queueHoldingActiveWaits: [RegisteredWait] { holdsQueueForActiveWaits ? activeWaits : [] }
    var hasActiveWaits: Bool { !activeWaits.isEmpty }
    var hasQueueHoldingActiveWaits: Bool { holdsQueueForActiveWaits && hasActiveWaits }
    /// What this tab's model hears about other tabs with each message: its child tabs' status,
    /// replies to its `cantrip tab ask` questions and the tabs the message @mentions
    /// (SessionManager.tabContextNotes; the String is the message).
    static var tabContextProvider: ((ChatSession, String) -> String?)?
    /// Reads an open non-private session's live messages by ID (used when replying to a message
    /// inside an open child tab). Nil if the session is closed or private.
    static var openSessionMessagesProvider: ((UUID) -> [ChatMessage]?)?
    /// Returns all currently open `isPrivate` / `isLocalPrivate` session IDs so Home FTS5 retrieval
    /// strictly excludes private sessions in addition to `StateStore` revocation checks.
    static var activePrivateSessionIDsProvider: (() -> Set<UUID>)?
    /// Workspace task IDs already expanded in full for the current Home turn (deduped in FTS5 suffix).
    var lastMatchedHomeTaskIDs: Set<UUID> = []
    /// Optional isolated `StateStore` injection for deterministic unit tests (nil uses `.shared`).
    var stateStoreOverride: StateStore?
    @Published var pendingInputs: [InputRequestSnapshot] = [] {
        didSet {
            remoteMessageRevision = UUID()
            RemoteControlServer.notifySessionMutated(self)
        }
    }
    var inputRequests: [UUID: BackendInputRequest] = [:]
    @Published var inputReplyID: UUID?
    var inputExpiryTasks: [UUID: Task<Void, Never>] = [:]
    var onInputNeeded: ((InputRequestSnapshot) -> Void)?
    var onInputResolved: ((UUID) -> Void)?
    func deliveryStatusForInput(_ message: String) { deliveryStatus = message }
    var routingTask: Task<Void, Never>?
    var routingItemID: UUID?
    var routingRevision = 0
    var injectionTask: Task<Void, Never>?
    var pendingInjections: Set<UUID> = []
    /// Tool steps `dropWaitNoticesRead` already checked, by activity ID: the UTF-8 sizes of what
    /// the step ran (a step's command only grows while it streams in) and the waits it was checked
    /// against. A running command sends many updates with the same command, so only new steps,
    /// changed commands or new notices need another look.
    var waitReadChecks: [String: (input: Int?, command: Int?, waits: Set<UUID>)] = [:]
    var waitHoldDeliveredAt: Date?
    /// Queued handoffs already offered to the turn during this pause (`deliverQueuedAtPause`); a
    /// new pause clears it, so one the backend refused is tried again then, not in a loop.
    var pauseDeliveryAttempted: Set<UUID> = []
    var pauseDeliveryScheduled = false
    /// A handoff joined the turn at this pause; the next one waits for the turn to resume and pause again.
    var pauseDeliveryAwaitingResume = false
    /// Staged builds this tab's turns were told are waiting on them (`noteUpdateWaiting`).
    var updateNotedBuilds: Set<String> = []
    /// Queue planning is running (`scheduleQueuePlanning`); auto-fork may still claim a handoff.
    var planningRound = 0
    var planningInFlight = false
    /// Whether another part of Cantrip is moving a queued item right now (a child tab being set up
    /// for it), so it isn't delivered here meanwhile.
    static var queuedItemClaimedElsewhere: ((UUID) -> Bool)?
    /// Which queued messages run together next, decided while the current turn works.
    struct QueueGroupingPlan {
        let candidates: [QueuedPrompt]
        let group: [QueuedPrompt]
    }
    var groupingPlan: QueueGroupingPlan?
    var groupingTask: Task<Void, Never>?
    var groupingTaskCandidates: [QueuedPrompt] = []
    var groupingClassifying = false
    var drainAfterGrouping = false
    var groupingRevision = 0
    /// How long the queue must stay unchanged before grouping it during a turn.
    static var queueGroupingDelay: UInt64 = 1_500_000_000
    var deferredInjectionDone = false
    /// Text grabbed from another app via ⌥⇧Space, attached to next query.
    @Published var selectionContext: SelectionContext?
    /// Called when the whole run (including queue) completes; AppDelegate
    /// uses it for background notifications.
    var onRunFinished: (() -> Void)?
    /// Called for every individual turn, including scheduled Home runs.
    var onTurnCompleted: ((UUID, String, String) -> Void)?
    /// A finished Home run whose cards are still resolving: it reports completion once they do.
    var isResolvingRunCards = false
    /// Called when the Home background conversation starts a scheduled task or incident.
    var onCantripHomeRunStarted: ((UUID, CantripHomeAutomatedRun) -> Void)?
    var remoteCompletion: RemoteCompletion?
    var preparationTask: Task<Void, Never>?
    /// Orphans events and preparation from cancelled/superseded backend runs.
    var streamGeneration = 0 {
        didSet {
            cancelInputs()
            deviceLogin.cancel()
            preparationTask?.cancel()
            preparationTask = nil
            injectionTask?.cancel()
            injectionTask = nil
            pendingInjections.removeAll()
            deferredInjectionDone = false
        }
    }
    /// True when the last run died mid-task (timeout/failure) and can be
    /// picked up from the steps already taken. Shows the Resume button.
    @Published var canResume = false
    /// The user prompt whose run was interrupted; resume re-anchors on it.
    var currentRunPrompt: String?
    /// Resuming a remotely originated run must retain its no-ambient-context
    /// boundary, including the automatic resume path.
    var currentRunIncludesAmbientContext = true
    /// One free automatic resume per user-initiated run; manual after that.
    var autoResumeSpent = false
    /// An interrupted run will resume by itself in a moment (handoffs keep waiting for it).
    var autoResumePending = false
    /// An interrupted run waits for the user's Resume (handoffs show that the tab needs them).
    var interruptionAwaitsResume = false
    /// Resumes after network failures in the current run, bounded by `networkRetryDelays`.
    var networkRetries = 0
    /// The run Cantrip was in the middle of when it quit, until it continues or is replaced.
    var restoredRun: RunJournal.RecoveredRun?
    var drainWaitsForNetwork = false
    /// Delays before resuming after a connection error while the Mac still has a network path
    /// (DNS, VPN or upstream outages). Its length bounds network resumes per run.
    static var networkRetryDelays: [TimeInterval] = [10, 20, 40, 80, 160, 300]
    /// Delay before automatically resuming an interrupted run so dying backend processes settle.
    static var autoResumeDelay: TimeInterval = 3.5
    /// Relaunches a single run may resume after, so a run that crashes Cantrip can't loop.
    static let launchResumeLimit = 2
    /// Durable run identity survives backend retries and process restarts.
    var currentRunID: UUID?
    var currentRunIdentifier: UUID? { currentRunID }
    var lastJournalRunID: UUID?
    var currentRunStartedAt: Date?
    var turnProfiler: HarnessTurnProfiler?
    /// The running turn's segment counters and checkpoint request (`ContextCheckpoint`).
    var contextCheckpoint: ContextCheckpointMonitor?
    /// The prompt the running turn was sent, for the segments that follow a checkpoint.
    var contextCheckpointOriginal: String?
    /// Characters the backend session holds, counted only for a backend whose context size
    /// Cantrip estimates (`BackendTurnCapabilities.ContextUsage.estimated`).
    var contextCheckpointCharacters: Int?
    /// Set while the tab waits to move to another device (`ChatSessionMove.swift`).
    var moveStop: TabMoveStop?
    var currentRunStart: Date? { currentRunStartedAt }
    var lastRunOutcome: LiveStatusRunOutcome?
    var currentRunMode: RunJournal.Mode?
    var currentRunBackend: BackendKind?
    /// The usage-limit/outage backup (backend, model and effort) the current run moved to; nil on the
    /// tab's own backend and model.
    var currentRunFallback: FallbackEntry?
    /// The run started on a usage-limit/outage backup rather than the tab's own backend and model
    /// (a turn resumed after a failover, or one sent while its backend is at its limit): telemetry
    /// counts it as a fallback turn.
    var currentRunStartedOnBackup = false
    /// The backend's own usage-limit report for the attempt that's about to fail, if it sent one.
    var reportedUsageLimit: UsageLimitReport?
    /// Why the turn ended, from the backend, until its terminal event.
    var turnEnd = PendingTurnEnd()
    struct FailoverAttempt: Equatable {
        let backend: BackendKind
        let model: String
        let label: String
        let reason: String
        /// Why it failed, as a fixed category (`FailoverAttempt.category`), and how long it ran.
        var category = "outage"
        var duration: TimeInterval = 0
    }
    /// When the current attempt was sent to its backend (each failover starts a new one).
    var currentAttemptStartedAt: Date?
    /// Every backend/model attempted for the active run, in order, so a run never loops and can
    /// report every attempt if all configured fallbacks fail.
    var currentRunAttempts: [FailoverAttempt] = []
    var currentAttempt = 0
    var pendingTurnCompletion: (runID: UUID, status: String, summary: String)?
    var runningBackendKind: BackendKind? {
        // The MCP relay accepts this tab's processes as the backend the host actually started,
        // which after a failover or a used-up skip isn't the configured one.
        didSet {
            if let runningBackendKind { WorkspaceSandboxRuntimeRegistry.shared.recordBackendLaunch(tabID: id, backend: runningBackendKind) }
        }
    }
    /// The prompt whose line shows this run's context and token use.
    var promptUsageMessageID: UUID?
    var activityStartedAt: [String: Date] = [:]
    /// Each journaled activity's child steps as last written (`journalRecord`), for this run.
    var journaledChildren: [String: [String: Int]] = [:]
    var recordedArtifacts: Set<String> = []
    /// Pre-turn shadow-index git baseline captured off `@MainActor` when a coding turn begins.
    var pendingTurnCheckpointTask: (runID: UUID, task: Task<TurnCheckpointEngine.PendingSnapshot?, Never>)?
    var journal: RunJournal?
    let makeJournal: (UUID) throws -> RunJournal
    @Published var journalError: String?
    var privateStorageError: String?
    /// Council mode: fan each prompt out to several backends in parallel,
    /// then have a chair synthesize the joint answer.
    @Published var councilMode = false {
        didSet {
            if isLocalPrivate, councilMode { councilMode = false }
            // Turning council off shouldn't leave seat processes idling.
            if !councilMode, !councilRunning {
                for backend in councilInstances.values { backend.cancel() }
            }
        }
    }
    var councilRunning = false
    /// (member, its answer-message id) for the in-flight council round.
    var councilAnswers: [(kind: BackendKind, messageID: UUID)] = []
    /// Seats whose terminal event arrived — a Set because backends can
    /// emit more than one terminal (Codex: stream error + process exit).
    /// Published so seat panes can show per-seat progress.
    @Published var councilFinished: Set<UUID> = []
    /// Once-latch: synthesis must start exactly once per round.
    var councilSynthesizing = false

    let settings = AppSettings.shared
    let id: UUID
    /// A hidden, single-use session running one Home background job; never a tab.
    let isCantripHomeRun: Bool
    /// Non-nil when this isolated session backs a host Specialist Agent (`SessionManager.agentSessions`).
    let specialistAgentID: UUID?
    /// Non-nil on a hidden background run executing a scheduled task owned by a Specialist Agent.
    var ownerAgentID: UUID?
    /// Cached display name for a Specialist Agent session.
    var specialistAgentNameOverride: String?
    /// Set once a finished background run is torn down, so nothing writes its files again.
    var cantripHomeRunDiscarded = false
    @Published var automaticTitle = "New chat" {
        didSet { RemoteControlServer.notifySessionMutated(self) }
    }
    @Published var tabMetadata = SessionTabMetadata() {
        didSet { RemoteControlServer.notifySessionMutated(self) }
    }
    @Published var tabActionError: String?
    /// The scheduled task or incident the Home background conversation is running.
    var cantripHomeRunLabel: String?
    /// A hidden run's task model; nil follows Home's model selection.
    var cantripHomeModelOverride: SessionModelSelection? {
        didSet { applyModelSelection() }
    }
    /// The saved task a hidden run executes and its run notes; nil for incidents.
    var cantripHomeTask: (id: UUID, note: String?)?
    /// A local-tools shadow run (CantripHomeShadow): the task as it was before its real run, on the
    /// local model with read-only tools; its Home blocks are captured, never applied.
    var cantripHomeShadow: CantripHomeShadowRun?
    /// The shadow runs' tools, shared across runs (set by the background runner).
    var cantripHomeShadowTools: CantripHomeShadowTools?
    /// Home confirmations and refusals waiting to be appended to this run's reply.
    var cantripHomeNotices: [String] = []
    /// Refusals held while Home corrects its blocks; replaced if the correction saves blocks.
    var cantripHomeHeldFailures: [String] = []
    /// The reply as it stood before Cantrip asked for corrected blocks.
    var cantripHomeCorrection: (messageID: UUID, prefix: String)?
    /// Each run gets one correction turn.
    var cantripHomeCorrectionSpent = false
    /// Active multi-agent consolidation run's originating delegating assistant message ID.
    var activeConsolidationSourceMessageID: UUID?
    /// True when the active consolidation includes any `localOnly` Specialist Agent.
    var activeConsolidationRequiresLocalOnly = false
    /// Multi-agent consolidation requests waiting for the current turn to settle.
    var pendingAgentConsolidations: [SpecialistAgentReportBack.ConsolidationRequest] = []
    /// True while this main conversation is running a Specialist Agent consolidation turn.
    var isConsolidatingAgentReports: Bool { activeConsolidationSourceMessageID != nil }
    /// Source message IDs currently active or queued for consolidation on this session.
    var inFlightConsolidationSourceIDs: Set<UUID> {
        var ids = Set(pendingAgentConsolidations.map(\.sourceMessageID))
        if let active = activeConsolidationSourceMessageID { ids.insert(active) }
        return ids
    }
    /// Whether this Home session's backend lets Cantrip check each action before it runs.
    /// A Copilot Remote server may approve tools Cantrip never sees.
    var cantripHomeChecksActions: Bool {
        (runningBackendKind ?? effectiveBackendKind) != .copilotRemote
    }
    /// The approval mode the user chose for the backend running this Home session.
    var cantripHomeApproval: CantripHomeApproval {
        .chosen(for: runningBackendKind ?? effectiveBackendKind, settings: settings)
    }
    var isSpecialistAgent: Bool { specialistAgentID != nil }
    var effectiveSpecialistAgentID: UUID? { specialistAgentID ?? ownerAgentID }
    var specialistAgent: SpecialistAgent? {
        effectiveSpecialistAgentID.flatMap { SpecialistAgentStore.shared.agent(id: $0) }
    }
    /// APNs bundle topics that receive completion and input alerts for this session.
    /// Specialist Agents (and scheduled tasks they own) follow their per-agent `notificationTarget`
    /// (`familiar` default, `cantrip`, or `both`) to avoid double pushes.
    var pushTopics: [String] {
        if let agent = specialistAgent {
            return agent.notificationTarget.pushTopics
        }
        if isFamiliar {
            return [RemotePushTopic.familiar]
        }
        return [RemotePushTopic.cantripAgent]
    }
    var title: String {
        if isCantripHome { return "Cantrip Home" }
        if isFamiliar { return "Familiar" }
        if isSpecialistAgent {
            return specialistAgent?.name ?? specialistAgentNameOverride ?? "Specialist Agent"
        }
        if isCantripHomeBackground { return "Cantrip Home background" }
        return tabMetadata.customTitle ?? (isLocalPrivate ? "Private Local" : isMuseTab ? (MuseConnector.shared.settings().demo ? "Muse (demo)" : "Muse") : isWatchVoice ? "Watch Voice" : automaticTitle)
    }
    /// Completion notifications name the background run, not its shared conversation.
    var notificationTitle: String {
        isCantripHomeBackground ? (cantripHomeRunLabel ?? title) : title
    }
    var isLocked: Bool {
        isLocalPrivate || isMuseTab || isCantripHome || isFamiliar || isSpecialistAgent || isCantripHomeBackground || tabMetadata.isLocked
    }
    /// The backend this tab runs on: its own (`SessionTabMetadata.backend`), else the Mac's.
    var effectiveBackendKind: BackendKind { isLocalPrivate ? .localModel : tabMetadata.backend ?? settings.backend }
    /// Per-session working directory: backends, ! commands, and git
    /// actions all run here. A session becomes "the agent in this repo".
    @Published var workdir: String {
        didSet {
            UserDefaults.standard.set(workdir, forKey: TabDefaults.workdir(id))
            syncSandboxRegistry()
            if oldValue != workdir {
                let openWorkdirs = LSPMCPHost.sessionManager?.sessions.map(\.workdir) ?? [workdir]
                LSPManager.shared.workspaceClosed(oldValue, remainingOpenWorkdirs: openWorkdirs)
            }
        }
    }
    /// Private mode: nothing this session touches disk on our side — no
    /// transcript, no session log, no continuity digest, and the memory
    /// vault becomes read-only for the agent.
    @Published var isPrivate = false {
        didSet {
            if oldValue != isPrivate { homeRepeated.reset() }
            if isLocalPrivate, isPrivate {
                isPrivate = false
                tabActionError = "Private Local saves its conversation and uses only your configured self-hosted model server."
                return
            }
            mcpAppContext.removeAll()
            updateCopilotSessionStorage()
            if isPrivate {
                pendingTurnCheckpointTask?.task.cancel()
                pendingTurnCheckpointTask = nil
                ActionBroker.shared.tabBecamePrivate(id)
                StateStore.shared.revokeSession(id)
                RemoteMVCCSnapshotHub.revokeSessionAcrossAllHubs(id)
                RemoteSSEBroker.shared.disconnectAndClear(sessionID: id)
                cancelInputs()
                deleteTranscript()   // scrub anything already written
                journalError = nil
                journalRetryTask?.cancel()
                Log.write("session \(id.uuidString.prefix(8)): private mode ON")
            } else {
                StateStore.shared.unrevokeSession(id)
                RemoteControlServer.notifySessionMutated(self, unrevoke: true)
                do {
                    journal = try makeJournal(id)
                    journalError = nil
                    journalRetryTask?.cancel()
                } catch {
                    reportJournalFailure(error)
                }
                persistTranscript()
            }
            if oldValue != isPrivate { TabShipper.progressed(id, now: true) } // Takes its copy back, or makes one again.
        }
    }
    /// Auto-cancel if the backend goes silent for this long. Generous so
    /// long downloads/builds under a tool call aren't killed.
    /// A run with no backend event for this long is cancelled (tests shorten it).
    var inactivityLimit: TimeInterval = 900
    var watchdog: Timer?
    let claudeCode: ClaudeCodeBackend
    let copilot: Backend
    let copilotRemote = CopilotACPBackend()
    let codex: CodexBackend
    let antigravity: AntigravityBackend
    let acp: ACPBackend
    let localModel = OpenAICompatibleBackend()
    /// Tests stand in for backends other than Copilot here.
    let backendOverrides: [BackendKind: Backend]
    let privateLocalModel = PrivateLocalBackend()
    let deviceLogin = RemoteDeviceLogin()
    let shell = PersistentShell()
    var shellObservation: AnyCancellable?
    var backendSettingObservation: AnyCancellable?

    var currentActivity: ToolActivity? {
        for message in messages.reversed() {
            if let activity = message.activities.last(where: { $0.state == .running }) {
                return activity
            }
        }
        return nil
    }

    var hasActiveBackgroundWatcher: Bool {
        messages.contains { message in
            message.activities.contains { activity in
                activity.subagentActivities.contains {
                    $0.subagent?.isActive == true && $0.subagent?.keepsRunAvailable == true
                }
            }
        }
    }

    var activeBackend: Backend {
        privacyRoutedBackend ?? backend(for: runningBackendKind ?? effectiveBackendKind)
    }
    /// The backend running this tab's turn: a code-mode program's calls get its checks.
    var codeModeBackend: AnyObject { activeBackend as AnyObject }
    /// The local backend the Privacy Gate routed this run to (enforce mode), if it did.
    var privacyRoutedBackend: Backend?
    var privacyAddedExclusions = PrivacyAddedExclusions()
    /// Tests: the backend enforce mode's local route uses instead of Private Local / Local Model.
    var privacyLocalBackendOverride: Backend?

    func backend(for kind: BackendKind) -> Backend {
        if isLocalPrivate { return privateLocalModel }
        if let override = backendOverrides[kind] { return override }
        switch kind {
        case .claudeCode: return claudeCode
        case .copilot: return copilot
        case .copilotRemote: return copilotRemote
        case .codex: return codex
        case .antigravity: return antigravity
        case .acp: return acp
        case .localModel: return localModel
        }
    }

    init(id: UUID = UUID(), copilotBackend: Backend = CopilotBackend(),
         cantripHomeRun: Bool = false, specialistAgentID: UUID? = nil,
         backendOverrides: [BackendKind: Backend] = [:],
         makeJournal: @escaping (UUID) throws -> RunJournal = { try RunJournal(sessionID: $0) }) {
        self.id = id
        self.backendOverrides = backendOverrides
        self.isCantripHomeRun = cantripHomeRun
        self.specialistAgentID = specialistAgentID
        self.copilot = copilotBackend
        self.makeJournal = makeJournal
        self.lastRunOutcome = Self.loadLastRunOutcome(id: id)
        self.workdir = specialistAgentID != nil
            ? CantripHomeStore.rootDirectory.path
            : (UserDefaults.standard.string(forKey: TabDefaults.workdir(id)) ?? AppSettings.shared.claudeWorkdir)
        self.claudeCode = ClaudeCodeBackend(persistKey: TabDefaults.claudeSession(id))
        self.codex = CodexBackend(persistKey: TabDefaults.codexSession(id))
        self.antigravity = AntigravityBackend(persistKey: TabDefaults.antigravitySession(id))
        self.acp = ACPBackend(persistKey: TabDefaults.acpSession(id))
        (copilotBackend as? CopilotBackend)?.tabID = id
        copilotRemote.tabID = id
        claudeCode.tabID = id
        codex.tabID = id
        antigravity.tabID = id
        acp.tabID = id
        localModel.tabID = id
        do {
            journal = try makeJournal(id)
        } catch {
            reportJournalFailure(error)
        }
        shellObservation = shell.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        backendSettingObservation = settings.$backend
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] newBackend in
                let apply: @MainActor () -> Void = {
                    guard let self, !self.isLocalPrivate, !self.isStreaming,
                          self.specialistAgent?.privacyMode != "localOnly",
                          self.tabMetadata.backend == nil,
                          self.currentRunBackend != nil,
                          self.currentRunBackend != newBackend else { return }
                    self.recordPausedRunBackendSwitch(newBackend)
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated(apply)
                } else {
                    Task { @MainActor in apply() }
                }
            }
        loadTranscript()
        shell.tabID = id
        tabMetadata = SessionTabMetadata.load(id: id)
        syncSandboxRegistry()
        applyModelSelection()
        restoreDurableState()
        // A queue paused by Stop stays paused after a restart (it was restored just above).
        queuePaused = UserDefaults.standard.bool(forKey: TabDefaults.queuePaused(id)) && !queued.isEmpty
        if isLocalPrivate, !FileManager.default.fileExists(atPath: transcriptURL.path) { persistTranscript() }
        // Home/Familiar/Agent safety rules are enforced by Cantrip for whichever backend runs them.
        let guardrail: CantripHomeGuardrail? = (isAttendedHomeOrFamiliar || isSpecialistAgent) ? .attended
            : isCantripHomeBackground ? .unattended
            // A child tab keeps Cantrip's blocked list too (it must not quit Cantrip, for one).
            : ChildTabStore.shared.isActiveChild(id) ? .attended : nil
        let guarded: [CantripHomeGuardedBackend?] = [
            copilotBackend as? CantripHomeGuardedBackend, copilotRemote, claudeCode, antigravity, codex, acp, localModel
        ]
        for backend in guarded { backend?.guardrail = guardrail }
        // Remember which agent files folders this session used (Home runs hand them to the log).
        if let copilot = copilotBackend as? CopilotBackend {
            updateCopilotSessionStorage()
            copilot.onHomeContextLoss = { [weak self] in
                DispatchQueue.main.async { self?.homeRepeated.reset(keepingConversation: true) }
            }
            copilot.onAgentSession = { [weak self] cliSessionID in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if self?.isAttendedHomeOrFamiliar == true { self?.homeRepeated.observe(session: cliSessionID) }
                        guard let self, !self.isPrivate, !self.isLocalPrivate else { return }
                        SessionOutputFolders.shared.record(cliSessionID, for: self.id)
                    }
                }
            }
        }
        if isAttendedHomeOrFamiliar { followClaudeHomeSession() }
    }


    // MARK: - Domain extension stored state
    var hasOlderArchivedMessagesInSQLite = false
    /// Unified monotonic per-session sequence cursor backed by `state.sqlite` (0 for private tabs).
    var latestSeq: UInt64 {
        (isPrivate || isLocalPrivate) ? 0 : StateStore.shared.latestSeq(for: id)
    }
    var tabPreviewCache: (key: String, value: String?)?
    var fallbackModel: FallbackRun?
    var currentRunSmartRouting: SmartTierRoutingDecision?
    var currentRunCostUSD: Double = 0
    var currentRunHasCost = false
    /// Part of the run had a cost its backend couldn't tell, so the run's cost is unknown.
    var currentRunCostUnknown = false
    /// Output tokens the backend reported for this run; nil until it reports them.
    var currentRunOutputTokens: Int?
    var journalRetryTask: Task<Void, Never>?
    var journalFailedAt: Date?
    var journalErrorMessageID: UUID?
    var incomingWaitNotice: WaitNotice?
    /// The message `receive` is handling now, when the user typed it (`claimUserText`).
    var incomingUserText: String?
    var homeDataSections: [HomeRepeatedData.Section] = []
    var homeRepeated = HomeRepeatedData()
    var promptMaterials = AdaptivePrompt.Materials()
    var scopedTurn: ScopedTurn?
    var promptObservation: AdaptivePrompt.Observation?
    var promptRoute: AdaptivePrompt.Route?
    var homePromptStyle: AdaptivePrompt.Style?
    var homeRepeatRoute: AdaptivePrompt.Route?
    var homeAmbientContext = ""
    var councilInstances: [String: Backend] = [:]
    var shellProcess: Process?
    var shellAskpass: RemoteAskpass?
    var buildSeen = BuildTracker.Seen()
    var mcpAppContext: [String: (server: String, text: String)] = [:]
    /// Messages deleted from this tab, oldest first: paired clients drop any cached copies.
    lazy var deletedMessageIDs: [UUID] = (UserDefaults.standard.stringArray(
        forKey: TabDefaults.deletedMessages(id)
    ) ?? []).compactMap(UUID.init(uuidString:))

    /// Synchronizes this tab's Seatbelt sandbox configuration into the shared runtime registry.
    func syncSandboxRegistry() {
        WorkspaceSandboxRuntimeRegistry.shared.syncTab(
            id: id,
            override: tabMetadata.sandboxMode,
            workdir: workdir,
            backend: effectiveBackendKind
        )
    }

    var effectiveSandboxResolution: WorkspaceSandboxResolution {
        WorkspaceSandboxRuntimeRegistry.shared.resolution(for: id, workdir: workdir)
    }

    var effectiveSandboxMode: WorkspaceSandboxMode {
        effectiveSandboxResolution.effectiveMode
    }

    var sandboxVerifiedActive: Bool {
        WorkspaceSandboxRuntimeRegistry.shared.isVerifiedActive(tabID: id, matching: effectiveSandboxMode)
    }

    var sandboxViolations: [SandboxViolationRecord] {
        WorkspaceSandboxRuntimeRegistry.shared.state(for: id).violations
    }

    /// Sets or clears this tab's Seatbelt sandbox override (`nil` inherits project default).
    func setSandboxMode(_ mode: WorkspaceSandboxMode?) throws {
        let candidate = WorkspaceSandbox.resolve(tabOverride: mode, workdir: workdir).effectiveMode
        if candidate.isActive {
            try WorkspaceSandbox.validateLaunch(mode: candidate, backend: effectiveBackendKind, workdir: workdir)
        }
        tabMetadata.sandboxMode = mode
        tabMetadata.save(id: id)
        syncSandboxRegistry()
        if !shell.isRunning {
            shell.restart()
        }
        objectWillChange.send()
    }

    func submit(_ text: String, mode: MessageDeliveryMode = .auto, replyTo: MessageReplyReference? = nil) {
        if mode == .auto, let request = chatInputRequest {
            do { try submitInputReply(text, id: request.id) }
            catch { deliveryStatusForInput(error.localizedDescription) }
            return
        }
        receive(text, mode: mode, includesAmbientContext: true, fromUser: true, replyTo: replyTo)
    }

    /// A message typed into Cantrip's panel while the background agents run the tabs: it runs like
    /// `submit` (the Mac's ambient context included), with the selected text and screenshots the
    /// app sent along (`RemoteMacContext`).
    func submitFromMac(_ text: String, mode: MessageDeliveryMode = .auto, context: RemoteMacContext,
                       replyTo: MessageReplyReference? = nil) {
        if let selection = context.selection {
            selectionContext = SelectionContext(text: selection.text, appName: selection.appName)
        }
        ScreenCapture.shared.adopt(context.screenshots)
        Log.write("panel: message from this Mac's panel (selection: \(context.selection == nil ? "no" : "\(context.selection!.text.count) chars"), screenshots: \(context.screenshots.count))")
        submit(text, mode: mode, replyTo: replyTo)
    }

    func submitCantripHomeTask(
        id: UUID, title: String, scheduleSummary: String, prompt: String, note: String? = nil
    ) {
        guard isCantripHomeBackground, !isStreaming, queued.isEmpty else { return }
        // The transcript shows only a short label; the agent still receives the full saved prompt.
        let schedule = scheduleSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        // Run notes change every run, so they go at the end of the message with the other
        // per-run context.
        cantripHomeTask = (id, note)
        send(
            Self.cantripHomeScheduledTaskPrefix + "\(title)\n\n\(prompt)",
            displayText: Self.cantripHomeScheduledTaskPrefix + title
                + (schedule.isEmpty ? "" : "\n\(schedule) · running saved instructions"),
            preamble: """
            (This is execution of saved Cantrip Home task \(id.uuidString), not a request to
            create another task. Run it now and report the result.)
            """
        )
    }

    func submitCantripHomeIncident(id: UUID, prompt: String) -> Bool {
        guard isCantripHomeBackground else { return false }
        let marker = "[incident:\(id.uuidString.lowercased())]"
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 12_000,
              text.lowercased().contains(marker) else { return false }
        if messages.contains(where: { $0.text.lowercased().contains(marker) })
            || queued.contains(where: { $0.text.lowercased().contains(marker) }) {
            return true
        }
        // send() adds the untrusted-evidence preamble for direct and queued incidents alike.
        if isStreaming || !queued.isEmpty || shell.isRunning {
            enqueue(text, includesAmbientContext: false)
            deliveryStatus = "Queued an automated ingestion investigation."
        } else {
            send(text, includesAmbientContext: false)
        }
        return true
    }

    func submitCantripHomeScout(prompt: String) {
        guard isCantripHomeBackground, !isStreaming, queued.isEmpty else { return }
        send(
            prompt,
            displayText: "Proactive Scout · scanning for suggestions",
            preamble: """
            (This is a Proactive Scout run for Familiar. Stay read-only and emit `cantrip-suggestion`
            blocks only for genuinely actionable, non-duplicate items.)
            """,
            includesAmbientContext: false
        )
    }

    func submitInputReply(_ text: String, id: UUID) throws {
        let prompt = consumeStagedContext(onto: text, backendKind: runningBackendKind ?? effectiveBackendKind, consume: false)
        try respondInChat(id: id, text: prompt)
        attachments.removeAll()
        selectionContext = nil
    }

    func recordInputConversation(_ request: InputRequestSnapshot, answer: String, typed: Bool = false) {
        let question = request.detail.isEmpty ? request.title : "\(request.title)\n\n\(request.detail)"
        var echo = ChatMessage(role: .assistant, text: question)
        // Same ID as the request, so its image previews keep their IDs and cached copies.
        if !messages.contains(where: { $0.id == request.id }) { echo.id = request.id }
        // The answer and what follows join the thread that asked.
        let thread = currentThreadID
        echo.threadID = thread
        appendRunMessage(echo)
        var reply = ChatMessage(role: .user, text: answer)
        reply.threadID = thread
        // Picking a listed choice sends the tab's own words, so only a written answer counts.
        reply.typedByUser = typed && !request.choices.contains(answer) ? true : nil
        appendRunMessage(reply)
        appendRunMessage(ChatMessage(role: .assistant, text: ""))
        persistTranscript()
    }

    var supportsRemoteImages: Bool {
        !isLocalPrivate && !isMuseTab && effectiveBackendKind != .localModel && runningBackendKind != .localModel
    }

    /// Remote clients share the live session but must not consume context
    /// staged by the person at the Mac or capture ambient Mac data.
    /// `autoForkEligible`: a paired client's queued message, which auto-fork may start in a
    /// child tab like one sent with Auto delivery.
    /// `client`: a message from a paired device's composer, with the location it shared (if any).
    /// `fromUser`: typed by the user on a paired device (the messages API, voice), not written by
    /// a tab, Home or a model (`tab ask`, handoffs). Only the user's messages may reach Muse.
    func submitRemote(_ text: String, mode: MessageDeliveryMode = .auto, autoForkEligible: Bool = false,
                      client: RemoteClientMessage? = nil, fromUser: Bool = false,
                      replyTo: MessageReplyReference? = nil) {
        if let client { rememberClientMessage(client, text: text) }
        let before = autoForkEligible ? Set(queued.map(\.id)) : []
        receive(text, mode: mode, includesAmbientContext: false, fromUser: fromUser, replyTo: replyTo)
        guard autoForkEligible, mode == .queue else { return }
        for item in queued where !before.contains(item.id) { noteAutoDelivered(item.id) }
    }

    /// Where the device that sent this turn's message is, for its weather card. In memory only.
    var turnClientLocation: RemoteClientLocation?

    /// Paired clients' messages by text, with the location each carried (or none). In memory only,
    /// for at most six hours: the note is added to that message's backend prompt when it runs.
    var clientMessages: [String: (message: RemoteClientMessage, received: Date)] = [:]

    func rememberClientMessage(_ message: RemoteClientMessage, text: String) {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !isLocalPrivate else { return }
        let now = Date()
        clientMessages = clientMessages.filter { now.timeIntervalSince($0.value.received) < 6 * 3_600 }
        if clientMessages.count >= 32,
           let oldest = clientMessages.min(by: { $0.value.received < $1.value.received })?.key {
            clientMessages.removeValue(forKey: oldest)
        }
        clientMessages[key] = (message, now)
    }

    /// The location note for the paired-client message(s) about to run, consumed so it goes once.
    func takeClientContextNote(for texts: [String]) -> String? {
        var found: RemoteClientMessage?
        var background: [String] = []
        for text in texts {
            guard let entry = clientMessages.removeValue(
                forKey: text.trimmingCharacters(in: .whitespacesAndNewlines)
            ) else { continue }
            if found?.location == nil { found = entry.message }
            if let more = entry.message.background { background.append(more) }
        }
        guard let found, !isLocalPrivate, allowsPersonalAmbient else { return nil }
        if found.location != nil { turnClientLocation = found.location }
        if found.location == nil, settings.shareLocation { LocationProvider.shared.refresh() }
        return (background + [RemoteClientContextNote.note(
            for: found.location, macLocation: settings.shareLocation ? RemoteClientContextNote.macLocation() : nil,
            asksNearby: RemoteClientContextNote.asksNearby(texts.joined(separator: "\n"))
        )]).joined(separator: "\n\n")
    }

    /// A paired-client message delivered into the running turn, with a note only when the device
    /// sent a location: the turn already has its context, so the Mac fallback would just be noise.
    func withClientContext(_ text: String) -> String {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let message = clientMessages[key]?.message, message.location != nil || message.background != nil, let note = takeClientContextNote(for: [text]) else {
            clientMessages.removeValue(forKey: key)
            return text
        }
        return text + "\n\n" + note
    }

    func invalidateRouting() {
        if routingItemID != nil {
            deliveryStatus = "Queued: routing was superseded; current work was not interrupted."
        }
        routingRevision += 1
        routingTask?.cancel()
        routingTask = nil
        routingItemID = nil
    }

    func receive(_ text: String, mode: MessageDeliveryMode, includesAmbientContext: Bool,
                 fromUser: Bool = false, replyTo: MessageReplyReference? = nil) {
        do { try validateBotMessage(text) }
        catch { tabActionError = error.localizedDescription; return }
        if let privateStorageError {
            tabActionError = privateStorageError
            return
        }
        var prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        // Restored after: handling one message can start another (an ended wait's notice).
        let outerUserText = incomingUserText
        incomingUserText = fromUser ? prompt : nil
        defer { incomingUserText = outerUserText }
        // The Muse tab has no model: what the user types there goes to Muse, nothing else does.
        if isMuseTab {
            if fromUser {
                receiveMuseMention(prompt, literal: MuseMention.parse(prompt) == nil)
            } else {
                Log.write("muse: a message to the Muse tab didn't come from the user; not sent to Muse")
            }
            return
        }
        // The user's `@muse …` goes to Muse, never to this tab's model, queue or router. Text a tab,
        // Home or a model wrote that starts with @muse is an ordinary message: it never reaches Muse.
        if fromUser, receiveMuseMention(prompt) { return }
        if fromUser, isCantripHome, !isPrivate, settings.memoryEnabled, cantripHomeShadow == nil,
           prompt.lowercased().hasPrefix("when i say \""), let config = ScopedContext.current(),
           let correction = CantripHomeDelegations.shared.contextDirectory(config: config).correction(prompt) {
            do {
                try ContextKnowledge(vault: settings.memoryPath).correct(alias: correction.alias, owner: correction.owner)
            } catch { tabActionError = "Could not save the routing correction." }
        }
        if !fromUser, MuseMention.parse(prompt) != nil {
            Log.write("muse: @muse text in tab \(id.uuidString.prefix(8)) didn't come from the user; not sent to Muse")
        }
        invalidateRouting()
        deliveryStatus = nil
        let wasBusy = isStreaming || !queued.isEmpty || autoResumePending || awaitsLaunchResume || hasRestoredInterruptedRun
        if !pendingInputs.isEmpty, mode != .interrupt {
            enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: replyTo)
            deliveryStatus = "Queued. Answer the input request above to continue the current task."
            return
        }
        if isLocalPrivate, mode == .auto, isStreaming {
            enqueue(prompt, includesAmbientContext: false, replyTo: replyTo)
            deliveryStatus = "Queued locally. Private Local never uses cloud message routing."
            return
        }
        // Bind staged attachments to this message before asynchronous routing.
        // A queued/remote send must never consume somebody else's next draft.
        if !isLocalPrivate, includesAmbientContext, wasBusy, !prompt.hasPrefix("!"), !prompt.hasPrefix("/") {
            prompt = consumeStagedContext(onto: prompt, backendKind: runningBackendKind ?? effectiveBackendKind)
            if fromUser { incomingUserText = prompt }
        }
        if mode == .auto, isStreaming, isWaitingOnBackgroundWatchers,
           currentRunMode == .single, !councilRunning,
           !prompt.hasPrefix("!"), !prompt.hasPrefix("/"), prompt.count <= 6_000,
           activeBackend.supportsMidTurnInjection, preparationTask == nil {
            injectWhileWaitingOnWatchers(
                prompt,
                includesAmbientContext: includesAmbientContext,
                replyTo: replyTo
            )
            return
        }
        if fromUser, !wasBusy, AutoPlacement.takes(self, prompt, replyTo) { return }
        guard mode == .auto, isStreaming else {
            submit(prompt, interrupt: mode == .interrupt, inject: mode == .inject,
                   includesAmbientContext: includesAmbientContext,
                   consumesStagedContext: !wasBusy, replyTo: replyTo)
            return
        }
        let item = enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: replyTo)
        guard currentRunMode == .single, !councilRunning,
              !prompt.hasPrefix("!"), !prompt.hasPrefix("/"), prompt.count <= 6_000 else {
            deliveryStatus = "Queued: commands, councils, and large messages run in order."
            return
        }
        let supportsInjection = activeBackend.supportsMidTurnInjection && preparationTask == nil
        let supportsParallel = supportsInjection && activeBackend.supportsParallelSubagents
        let snapshot = MessageRoutingSnapshot(
            message: text.trimmingCharacters(in: .whitespacesAndNewlines),
            currentTask: currentRunPrompt ?? "",
            recentConversation: messages.suffix(6).map {
                .init(role: $0.role.rawValue, text: $0.text)
            },
            activity: currentActivity.map {
                "\($0.toolName): \($0.title)\n\($0.terminalCommand ?? "")"
            } ?? statusText ?? "",
            pendingMessages: queued.filter { $0.id != item.id }.map(\.text),
            supportsInjection: supportsInjection
        )
        let generation = streamGeneration
        let revision = routingRevision
        let provider = routerProvider
        let originalBackend = effectiveBackendKind
        let originalWorkdir = workdir
        let originalPrivacy = isPrivate
        routingItemID = item.id
        autoDeliveredItemIDs.insert(item.id)
        deliveryStatus = "Deciding how to deliver your message..."
        routingTask = Task { [weak self] in
            guard let self else { return }
            do { try await self.flushJournal() }
            catch {
                guard self.routingRevision == revision else { return }
                self.reportJournalFailure(error)
                self.invalidateRouting()
                self.deliveryStatus = "Queued: run history could not be saved."
                return
            }
            guard !Task.isCancelled, self.routingRevision == revision,
                  self.streamGeneration == generation else { return }
            let resolution: MessageRoutingResolution
            do {
                let decision = try await MessageRouter.classify(snapshot, provider: provider)
                resolution = MessageRoutingPolicy.resolve(
                    decision, message: snapshot.message, supportsInjection: supportsInjection,
                    supportsParallel: supportsParallel
                )
            } catch is CancellationError {
                return
            } catch {
                resolution = .queued(error.localizedDescription)
                Log.write("message-router: \(error.localizedDescription)")
            }
            guard !Task.isCancelled, self.routingRevision == revision else { return }
            self.routingTask = nil
            self.routingItemID = nil
            guard self.effectiveBackendKind == originalBackend, self.workdir == originalWorkdir,
                  self.isPrivate == originalPrivacy,
                  MessageRoutingPolicy.canApply(
                    originalGeneration: generation, currentGeneration: self.streamGeneration,
                    originalRevision: revision, currentRevision: self.routingRevision,
                    isStreaming: self.isStreaming,
                    stillQueued: self.queued.contains(where: { $0.id == item.id })
                  ) else {
                self.deliveryStatus = self.queued.contains(where: { $0.id == item.id })
                    ? "Queued: the task changed while routing; no interruption was applied."
                    : "Message no longer waiting; the late routing decision was ignored."
                return
            }
            self.deliveryStatus = resolution.explanation
            if let runID = self.currentRunID {
                var event = RunJournal.Event(sessionID: self.id, runID: runID, kind: .messageRouted)
                event.queueItemID = item.id
                event.reason = resolution.explanation
                self.appendRunEvent(event, durable: true)
            }
            switch resolution.action {
            case .queue:
                self.scheduleQueueGrouping()
                // Routing is done; auto-fork can look at it now.
                self.onQueuePlansChanged?(self)
            case .inject:
                self.injectQueued(item)
            case .parallel:
                self.injectQueued(item, parallel: true)
            case .redirect:
                self.submit(item.text, interrupt: true, inject: false,
                            includesAmbientContext: item.includesAmbientContext,
                            consumesStagedContext: false, queuedItem: item, replyTo: item.replyTo)
                self.removeQueued(item)
            case .cancel:
                var cancelledMsg = ChatMessage(role: .user, text: item.text)
                cancelledMsg.replyTo = item.replyTo
                cancelledMsg.typedByUser = item.typedByUser
                self.appendRunMessage(cancelledMsg, queueItemID: item.id)
                self.removeQueued(item)
                self.cancel(keepQueue: true)
                self.deliveryStatus = resolution.explanation
            }
        }
    }

    func submit(_ text: String, interrupt: Bool, inject: Bool,
                        includesAmbientContext: Bool, consumesStagedContext: Bool = true,
                        queuedItem: QueuedPrompt? = nil,
                        replyTo: MessageReplyReference? = nil) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        let effectiveReply = replyTo ?? queuedItem?.replyTo
        guard isStreaming else {
            // Messages wait behind an interrupted run that is about to continue (including right
            // after launch before `continueRestoredWork` runs), unless redirected, and behind a
            // child tab's merge into this checkout (a few seconds).
            // A paused queue stays put: a new message runs now instead of waiting behind it.
            let holdsForInterruptedRun = (autoResumePending || awaitsLaunchResume || hasRestoredInterruptedRun) && !interrupt
            if incomingWaitNotice != nil {
                let offlineHold = !isLocalPrivate && effectiveBackendKind != .localModel && !NetworkMonitor.shared.isOnline
                if holdsForInterruptedRun || childMergeHold || journalError != nil || offlineHold
                    || queued.contains(where: { $0.waitNotice != nil }) {
                    enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
                    if autoResumePending || awaitsLaunchResume {
                        deliveryStatus = "Queued: Cantrip finishes the interrupted task first."
                    } else if hasRestoredInterruptedRun {
                        deliveryStatus = Self.pausedQueueStatus
                    } else if childMergeHold {
                        deliveryStatus = "Queued: \(TabPlacements.holdReason(id))"
                    }
                    drainQueue()
                    return
                }
                incomingWaitNotice = nil
                councilMode
                    ? sendCouncil(prompt, includesAmbientContext: includesAmbientContext,
                                  consumesStagedContext: consumesStagedContext, replyTo: effectiveReply)
                    : send(prompt, includesAmbientContext: includesAmbientContext,
                           consumesStagedContext: consumesStagedContext, replyTo: effectiveReply)
                return
            }
            let activeWaits = (interrupt || !holdsQueueForActiveWaits)
                ? []
                : upcomingSource.activeWaits(forTab: id, reapIfEnded: true)
            if isStreaming {
                // Reaping an ended wait just started its wake-up turn; queue this behind it.
                enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
                return
            }
            let holdsForActiveWait = !interrupt && !activeWaits.isEmpty
            if (!queued.isEmpty && !queuePaused) || holdsForInterruptedRun || childMergeHold || holdsForActiveWait {
                enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
                if autoResumePending || awaitsLaunchResume {
                    deliveryStatus = "Queued: Cantrip finishes the interrupted task first."
                } else if hasRestoredInterruptedRun {
                    deliveryStatus = Self.pausedQueueStatus
                } else if childMergeHold {
                    deliveryStatus = "Queued: \(TabPlacements.holdReason(id))"
                } else if holdsForActiveWait {
                    deliveryStatus = Self.activeWaitQueueStatus(for: activeWaits)
                }
                drainQueue()
                return
            }
            councilMode
                ? sendCouncil(prompt, includesAmbientContext: includesAmbientContext,
                              consumesStagedContext: consumesStagedContext, replyTo: effectiveReply)
                : send(prompt, includesAmbientContext: includesAmbientContext,
                       consumesStagedContext: consumesStagedContext, replyTo: effectiveReply)
            return
        }
        if councilRunning, inject, !interrupt {
            enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
            return
        }
        if inject, !interrupt {
            let item = enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
            guard preparationTask == nil else {
                deliveryStatus = "Queued: context preparation is still running."
                return
            }
            injectQueued(item)
            return
        }
        if interrupt, councilRunning {
            Log.write("interrupt: redirecting in-flight council")
            streamGeneration += 1
            cancelCouncilBackends()
            activeBackend.cancel()         // chair, if synthesis had started
            councilRunning = false
            finalizeRunningActivities(as: .cancelled)
            statusText = nil
            cancelRun(reason: "redirected by user")
            finishStream(dequeue: false, notify: false, waitForJournal: false)
            councilMode
                ? sendCouncil(prompt, includesAmbientContext: includesAmbientContext,
                              consumesStagedContext: consumesStagedContext, queuedItem: queuedItem,
                              replyTo: effectiveReply)
                : send(prompt, includesAmbientContext: includesAmbientContext,
                       consumesStagedContext: consumesStagedContext, queuedItem: queuedItem,
                       replyTo: effectiveReply)
            return
        }
        if interrupt {
            Log.write("interrupt: redirecting in-flight request")
            streamGeneration += 1          // orphan the old stream's events
            // Prefer a graceful in-band interrupt (keeps the process and
            // session hot); fall back to killing the process.
            if !activeBackend.interruptTurn() { activeBackend.cancel() }
            shellProcess?.terminate()
            shellProcess = nil
            finalizeRunningActivities(as: .cancelled)
            statusText = nil
            // Stateless backends (Copilot, local) get a fresh process with
            // no session memory of the interrupted turn — carry its work
            // log into the redirect so partial progress isn't lost.
            // Compute BEFORE finishStream/send mutate the transcript.
            let interruptContext = redirectContext()
            cancelRun(reason: "redirected by user")
            finishStream(dequeue: false, notify: false, waitForJournal: false)
            if councilMode {
                sendCouncil(prompt, includesAmbientContext: includesAmbientContext,
                            consumesStagedContext: consumesStagedContext, queuedItem: queuedItem,
                            replyTo: effectiveReply)
            } else {
                send(prompt, interrupted: true, preamble: interruptContext,
                     includesAmbientContext: includesAmbientContext,
                     consumesStagedContext: consumesStagedContext, queuedItem: queuedItem,
                     replyTo: effectiveReply)
            }
        } else {
            enqueue(prompt, includesAmbientContext: includesAmbientContext, replyTo: effectiveReply)
        }
    }

    /// A queued Cantrip Home handoff this tab can take at a pause in its current turn: one that
    /// doesn't depend on other work (`dependsOn`, or a plan to run after an earlier queued message
    /// or a child tab), that no child tab is being set up for, and that auto-fork isn't about to
    /// start in a child tab. So may a waiter notice that couldn't join the turn when it arrived
    /// (`receiveWaitNotice`). The user's own queued messages wait for the turn to end, as before.
    func isDeliverableAtPause(_ item: QueuedPrompt) -> Bool {
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard runsDuringActiveWaits(item) || CantripHomeHandoffBrief.isIndependentHandoff(text), !pendingInjections.contains(item.id),
              routingItemID != item.id, Self.queuedItemClaimedElsewhere?(item.id) != true else { return false }
        let plan = queuePlans[item.id]
        if plan?.after != nil || plan?.afterChild != nil { return false }
        if AppSettings.shared.childTabsAutoFork, supportsChildTabs, isAutoForkCandidate(item) {
            // Auto-fork takes an independent one the planner sends to a child tab; wait for its plan.
            if plan?.kind == .fork { return false }
            if plan == nil, planningInFlight { return false }
        }
        return true
    }

    /// What the turn reads before a handoff delivered at a pause (the transcript keeps the handoff as written).
    static let pauseDeliveryPreface = "(Cantrip: a new request from Cantrip Home was queued for this tab while you worked. "
        + "It's delivered now, at a pause in your current task; your background tasks keep running. Finish or schedule "
        + "your current step first if it needs you, then take this request, and say so when you start it.)"

    func scheduleDeliveryAtPause() {
        guard isStreaming, isWaitingOnBackgroundWatchers, !pauseDeliveryScheduled, !pauseDeliveryAwaitingResume,
              !queued.isEmpty else { return }
        pauseDeliveryScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pauseDeliveryScheduled = false
            self.deliverQueuedAtPause()
        }
    }

    /// While the turn waits only on background tasks (watch-*, side-* or other detached work), its
    /// first deliverable queued handoff joins it, so a tab that chains watcher wake-ups for hours
    /// still takes new work. One per pause, in queue order; the item is claimed before it's sent
    /// (`injectQueued`), so it's never delivered twice, and one the turn can't take goes back in
    /// its place and waits for the next pause or the turn's end.
    func deliverQueuedAtPause() {
        guard isStreaming, isWaitingOnBackgroundWatchers, !pauseDeliveryAwaitingResume, pendingInjections.isEmpty, pendingInputs.isEmpty,
              !queuePaused, currentRunMode == .single, !councilRunning, preparationTask == nil,
              journalError == nil, !isCantripHome, activeBackend.supportsMidTurnInjection,
              let item = queued.first(where: { !pauseDeliveryAttempted.contains($0.id) && isDeliverableAtPause($0) }) else { return }
        pauseDeliveryAttempted.insert(item.id)
        Log.write("queue: delivering a queued \(item.waitNotice == nil ? "handoff" : "waiter notice") at a pause in the current turn (background tasks keep running)")
        injectQueued(item, atPause: true)
    }

    func injectQueued(_ item: QueuedPrompt, parallel: Bool = false, sendNow: Bool = false, atPause: Bool = false) {
        guard activeBackend.supportsMidTurnInjection, currentRunMode == .single else {
            deliveryStatus = "Queued: the backend's live input channel is unavailable."
            return
        }
        let generation = streamGeneration
        let privacy = isPrivate
        let predecessor = injectionTask
        let wasWaiting = isWaitingOnBackgroundWatchers
        let waitNotice = item.waitNotice != nil
        let heldPreface = sendNow || parallel ? nil : waitHoldPreface(for: item)
        pendingInjections.insert(item.id)
        deliveryStatus = sendNow ? "Sending now..." : waitNotice ? "Delivering a waiter notice into the current turn..."
            : atPause ? "Delivering a queued handoff at a pause..."
            : parallel ? "Saving your request before starting it..." : "Saving context before delivery..."
        injectionTask = Task { [weak self] in
            await predecessor?.value
            guard let self else { return }
            var claimed = false
            var dispatched = false
            var claimedMessages: [UUID] = []
            var queueIndex = 0
            defer {
                self.pendingInjections.remove(item.id)
                if self.streamGeneration == generation, self.pendingInjections.isEmpty,
                   self.deferredInjectionDone {
                    self.deferredInjectionDone = false
                    self.handle(.done)
                }
            }
            do {
                try await self.flushJournal()
                guard !Task.isCancelled, self.streamGeneration == generation,
                      self.isPrivate == privacy, self.isStreaming,
                      self.queued.contains(where: { $0.id == item.id }) else { return }
                guard self.activeBackend.supportsMidTurnInjection,
                      !parallel || self.activeBackend.supportsParallelSubagents else {
                    self.deliveryStatus = parallel
                        ? "Queued: background agents became unavailable; it runs after the current task."
                        : "Queued: the task finished before context could be sent."
                    return
                }
                // The durable message claims the queue ID before crossing the process
                // boundary. Recovery keeps the context, but cannot blindly send it twice.
                queueIndex = self.queued.firstIndex(where: { $0.id == item.id }) ?? 0
                claimed = true
                var userMsg = ChatMessage(role: .user, text: item.text)
                userMsg.replyTo = item.replyTo
                userMsg.typedByUser = item.typedByUser
                userMsg.automatedNotice = AutomatedNotice.metadata(from: item.text, waitNotice: item.waitNotice)
                claimedMessages = [self.appendRunMessage(userMsg, queueItemID: item.id),
                                   self.appendRunMessage(ChatMessage(role: .assistant, text: ""))]
                self.removeQueued(item)
                self.recordInjection(item, status: "submitting")
                try await self.flushJournal()
                guard !Task.isCancelled, self.streamGeneration == generation,
                      self.isPrivate == privacy, self.isStreaming else { return }
                self.deliveryStatus = sendNow ? "Sending now..." : waitNotice ? "Delivering a waiter notice into the current turn..."
                    : atPause ? "Delivering a queued handoff at a pause..."
                    : parallel ? "Handing your request to a background agent..."
                    : "Sending context to the current task..."
                dispatched = true
                // The root takes the message now, so new messages no longer bypass the queue.
                if sendNow || atPause { self.isWaitingOnBackgroundWatchers = false }
                if atPause { self.pauseDeliveryAwaitingResume = true }
                let deliveredBase = self.withClientContext(item.text)
                let delivered = item.replyTo.map { self.replyContextNote(for: $0) + "\n\n" + deliveredBase } ?? deliveredBase
                let text = parallel ? MessageRoutingPolicy.parallelDelivery(delivered)
                    : waitNotice && !sendNow ? Self.waitNoticePreface + "\n\n" + delivered
                    : heldPreface.map { $0 + "\n\n" + delivered } ?? (atPause && !self.isQueuedSteeringNote(item) ? Self.pauseDeliveryPreface + "\n\n" + delivered : delivered)
                let result = await withCheckedContinuation { continuation in
                    let resume = { (result: MidTurnDelivery) in continuation.resume(returning: result) }
                    sendNow ? self.activeBackend.sendNowMidTurn(text, completion: resume)
                        : self.activeBackend.injectMidTurn(text, completion: resume)
                }
                guard self.streamGeneration == generation, self.isPrivate == privacy else { return }
                switch result {
                case .accepted(let messageID):
                    self.recordInjection(item, status: "accepted", nativeMessageID: messageID)
                    self.deliveryStatus = sendNow
                        ? self.sentNowStatus(rootWasIdle: wasWaiting)
                        : waitNotice ? "A wait ended; its notice joined the current turn instead of waiting for it to end."
                        : atPause ? "Delivered a queued handoff at a pause; background work keeps running."
                        : parallel ? "Running in parallel; the reply will appear in this chat."
                        : "Context accepted; it will be applied at the next opportunity."
                case .notSent:
                    self.recordInjection(item, status: "not_sent")
                    self.setSteeringNote(item.id, .queued)
                    // A message sent now runs next once the task ends.
                    self.queued.insert(item, at: sendNow ? 0 : min(queueIndex, self.queued.count))
                    self.recordQueueEvent(.queueAdded, item: item)
                    if sendNow || atPause, wasWaiting, self.isStreaming { self.isWaitingOnBackgroundWatchers = true }
                    if atPause { self.pauseDeliveryAwaitingResume = false }
                    if atPause || waitNotice {
                        // Nothing reached the turn: it shows only in the queue, where it waits.
                        self.messages.removeAll { claimedMessages.contains($0.id) && ($0.role == .user || $0.text.isEmpty) }
                    }
                    self.deliveryStatus = sendNow
                        ? "Queued: the task changed before your message could be sent; it runs next."
                        : waitNotice ? "Queued: the current turn couldn't take the waiter notice; it's tried at its next pause."
                        : atPause ? "Queued: the task couldn't take the handoff at this pause; it's tried at the next one."
                        : parallel ? "Queued: the task finished before the request could start in parallel."
                        : "Queued: the task finished before context could be sent."
                case .uncertain(let message):
                    self.recordInjection(item, status: "uncertain", reason: message)
                    let notice = "\(parallel ? "Parallel request" : "Context") delivery uncertain; not resent. \(message)"
                    self.deliveryStatus = notice
                    self.appendRunMessage(ChatMessage(role: .error, text: notice))
                }
                self.persistTranscript()
                try await self.flushJournal()
            } catch {
                guard self.streamGeneration == generation else { return }
                if claimed, !dispatched, !self.queued.contains(where: { $0.id == item.id }) {
                    self.queued.insert(item, at: sendNow ? 0 : min(queueIndex, self.queued.count))
                    self.recordQueueEvent(.queueAdded, item: item)
                }
                self.reportJournalFailure(error)
                self.deliveryStatus = "Context delivery paused: run history could not be saved."
            }
        }
    }

    /// What a turn holding a staged update reads (`UpdateHold`).
    static func updateWaitingNote(build: String) -> String {
        "(Cantrip: update \(build) is staged and installs only once no tab is running; this turn is holding it. "
            + "Installing restarts Cantrip: this turn's watch-* agents, other background agents and background shells "
            + "stop (external jobs they watch keep running), and the turn resumes from its saved session. At your next "
            + "natural stop, let running subagents finish their work, hand any remaining wait to `\(TabInsight.command) "
            + "schedule wait` (it survives the restart and wakes this tab when its condition holds), stop the watchers "
            + "and monitor shells it replaces, and end the turn. Don't stop or restart external jobs for this, and "
            + "don't cut unfinished work short.)"
    }

    /// Tells the running turn, once per build, that a staged update is waiting on it. At a pause the
    /// note wakes the turn like a handoff delivered there; while it works, it's taken at the next
    /// step. Not while a question waits for the user, another delivery is in flight, or in private
    /// tabs; one the backend refuses is tried at the next check. Nothing is added to the transcript.
    func noteUpdateWaiting(build: String) {
        guard isStreaming, !updateNotedBuilds.contains(build), pendingInputs.isEmpty, pendingInjections.isEmpty,
              !pauseDeliveryAwaitingResume, !isPrivate, !isLocalPrivate, !isCantripHome, !isCantripHomeBackground,
              currentRunMode == .single, !councilRunning, journalError == nil,
              activeBackend.supportsMidTurnInjection else { return }
        updateNotedBuilds.insert(build)
        let atPause = isWaitingOnBackgroundWatchers
        let generation = streamGeneration
        if atPause {
            isWaitingOnBackgroundWatchers = false
            pauseDeliveryAwaitingResume = true
        }
        Log.write("engine: told \(atPause ? "a paused" : "a running") turn that update \(build) is waiting on it")
        activeBackend.injectMidTurn(Self.updateWaitingNote(build: build)) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation, case .notSent = result else { return }
                self.updateNotedBuilds.remove(build)
                if atPause, self.isStreaming {
                    self.pauseDeliveryAwaitingResume = false
                    self.isWaitingOnBackgroundWatchers = true
                }
            }
        }
    }

    /// Puts a note from Cantrip (not the user's words) into the running turn when its backend can
    /// take a message now; `completion(false)` otherwise, and the caller tells it with the next
    /// message instead. Nothing is added to the transcript.
    func steerCantripNote(_ text: String, completion: @escaping (Bool) -> Void) {
        guard isStreaming, !isWaitingOnBackgroundWatchers, !isPrivate, !isLocalPrivate,
              currentRunMode == .single, activeBackend.supportsMidTurnInjection else { return completion(false) }
        let generation = streamGeneration
        activeBackend.injectMidTurn(text) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation, case .accepted = result else { return completion(false) }
                completion(true)
            }
        }
    }

    func sentNowStatus(rootWasIdle: Bool) -> String {
        if rootWasIdle { return "Sent now. Background work keeps running." }
        return runningBackendKind == .copilot
            ? "Sent now. Anything the task was waiting on keeps running in the background."
            : "Sent now. It's applied as soon as the current step finishes."
    }

    func injectWhileWaitingOnWatchers(
        _ prompt: String,
        includesAmbientContext: Bool,
        replyTo: MessageReplyReference? = nil
    ) {
        let item = QueuedPrompt(
            text: prompt,
            includesAmbientContext: includesAmbientContext,
            replyTo: replyTo,
            typedByUser: claimUserText(prompt)
        )
        let generation = streamGeneration
        let privacy = isPrivate
        let predecessor = injectionTask
        var userMsg = ChatMessage(role: .user, text: prompt)
        userMsg.replyTo = replyTo
        userMsg.typedByUser = item.typedByUser
        appendRunMessage(userMsg)
        let assistantID = appendRunMessage(ChatMessage(role: .assistant, text: ""))
        pendingInjections.insert(item.id)
        isWaitingOnBackgroundWatchers = false
        deliveryStatus = "Sending while the background task continues..."
        recordInjection(item, status: "submitting")
        injectionTask = Task { [weak self] in
            await predecessor?.value
            guard let self else { return }
            var dispatched = false
            defer {
                self.pendingInjections.remove(item.id)
                if self.streamGeneration == generation, self.pendingInjections.isEmpty,
                   self.deferredInjectionDone {
                    self.deferredInjectionDone = false
                    self.handle(.done)
                }
            }
            do {
                try await self.flushJournal()
                guard !Task.isCancelled, self.streamGeneration == generation,
                      self.isPrivate == privacy, self.isStreaming else {
                    self.isWaitingOnBackgroundWatchers =
                        self.isStreaming && self.hasActiveBackgroundWatcher
                    self.markWatcherInjectionFailure(
                        assistantID,
                        "The background task state changed before this message could be sent. Send again."
                    )
                    return
                }
                dispatched = true
                let baseText = self.withClientContext(item.text)
                let injectedText = item.replyTo.map { self.replyContextNote(for: $0) + "\n\n" + baseText } ?? baseText
                let result = await withCheckedContinuation { continuation in
                    self.activeBackend.injectMidTurn(injectedText) { result in
                        continuation.resume(returning: result)
                    }
                }
                guard self.streamGeneration == generation, self.isPrivate == privacy else {
                    return
                }
                switch result {
                case .accepted(let messageID):
                    self.recordInjection(
                        item,
                        status: "accepted",
                        nativeMessageID: messageID
                    )
                    self.deliveryStatus = "Sent while the background task continues."
                case .notSent:
                    self.recordInjection(item, status: "not_sent")
                    self.isWaitingOnBackgroundWatchers =
                        self.isStreaming && self.hasActiveBackgroundWatcher
                    self.markWatcherInjectionFailure(
                        assistantID,
                        "The background task is still running, but the main thread was not ready. Send again."
                    )
                case .uncertain(let message):
                    self.recordInjection(item, status: "uncertain", reason: message)
                    self.markWatcherInjectionFailure(
                        assistantID,
                        "Message delivery is uncertain; it was not resent. \(message)"
                    )
                }
                self.persistTranscript()
                try await self.flushJournal()
            } catch {
                guard self.streamGeneration == generation else {
                    self.markWatcherInjectionFailure(
                        assistantID,
                        "The run changed before this message could be confirmed."
                    )
                    return
                }
                self.reportJournalFailure(error)
                if !dispatched {
                    self.isWaitingOnBackgroundWatchers =
                        self.isStreaming && self.hasActiveBackgroundWatcher
                }
                self.markWatcherInjectionFailure(
                    assistantID,
                    "Could not send while the background task continued because run history was unavailable."
                )
            }
        }
    }

    func markWatcherInjectionFailure(_ assistantID: UUID, _ message: String) {
        if let index = messages.firstIndex(where: { $0.id == assistantID }) {
            messages[index].text = message
        }
        deliveryStatus = message
    }

    func recordInjection(_ item: QueuedPrompt, status: String,
                                 nativeMessageID: String? = nil, reason: String? = nil) {
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(sessionID: id, runID: runID, kind: .steeringDelivery)
        event.queueItemID = item.id
        event.status = status
        event.nativeMessageID = nativeMessageID
        event.reason = reason
        appendRunEvent(event, durable: true)
    }

    func send(_ text: String, displayText: String? = nil, interrupted: Bool = false,
                      preamble: String? = nil, isResume: Bool = false,
                      includesAmbientContext: Bool = true,
                      consumesStagedContext: Bool = true,
                      queuedItem: QueuedPrompt? = nil,
                      combinedItems: [QueuedPrompt] = [],
                      continuing: (runID: UUID, prompt: String)? = nil,
                      replyTo: MessageReplyReference? = nil) {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isStreaming else { return }
        if !isLocalPrivate, prompt == "/login github" {
            beginRun(prompt: "Sign in to GitHub on the Mac", mode: .shell, backends: ["GitHub device login"],
                     backend: nil, includesAmbientContext: false, queueItemID: queuedItem?.id)
            appendRunMessage(ChatMessage(role: .user, text: "/login github"))
            appendRunMessage(ChatMessage(role: .assistant, text: ""))
            isStreaming = true
            streamGeneration += 1
            let generation = streamGeneration
            prepareMemory(onto: "", query: "", backendKind: nil, generation: generation) { [weak self] _ in
                guard let self else { return }
                self.deviceLogin.start(workdir: self.workdir) { [weak self] event in
                    Task { @MainActor in
                        guard let self, self.streamGeneration == generation else {
                            if case .inputRequired(let request) = event { request.cancel() }
                            return
                        }
                        self.handle(event)
                    }
                }
            }
            return
        }

        // "!" prefix: run a raw shell command directly, no LLM.
        if !isLocalPrivate, prompt.hasPrefix("!"), prompt.count > 1 {
            runShellCommand(String(prompt.dropFirst()).trimmingCharacters(in: .whitespaces))
            return
        }

        // "/" prefix: user-defined script command (skill), no LLM.
        if !isLocalPrivate, prompt.hasPrefix("/"), prompt.count > 1 {
            let parts = String(prompt.dropFirst())
                .split(separator: " ", maxSplits: 1)
            if let first = parts.first,
               let command = CommandRegistry.shared.command(named: String(first)) {
                runScriptCommand(command,
                                 args: parts.count > 1 ? String(parts[1]) : "")
                return
            }
            // Unknown /command falls through to the LLM.
        }

        // Backend commands Cantrip handles itself (/model on Copilot, /clear on Claude) or that
        // would bypass Cantrip or break remotely (see BackendCommandPolicy): never sent on.
        if !isLocalPrivate, let invocation = SlashInvocation(prompt),
           let family = BackendCommandCatalog.family(for: effectiveBackendKind),
           let rule = BackendCommandPolicy.rule(
               family: family, name: invocation.name,
               discovered: BackendCommandCatalog.shared.cachedList(for: self)?.command(named: invocation.name)) {
            Log.write("command: /\(invocation.name) handled by Cantrip (\(rule.availability.rawValue))")
            // This command's own queue entry must not count as "queued work" below.
            if let queuedItem { removeQueued(queuedItem) }
            if rule.action == "startFresh", (try? startFresh()) != nil { return }
            let reply: String
            switch rule.action {
            case "modelSettings": reply = modelCommandReply(invocation.input)
            case "startFresh": reply = startFreshUnavailableReason ?? "This tab couldn't start fresh."
            default: reply = "`/\(invocation.name)` doesn't run from Cantrip. \(rule.note)"
            }
            appendLocalExchange(prompt: prompt, reply: reply)
            return
        }

        // Instant answers: math, unit conversion, app launch — no LLM.
        if !isLocalPrivate, selectionContext == nil, let instant = InstantAnswers.answer(for: prompt) {
            Log.write("instant: \"\(prompt.prefix(60))\"")
            appendLocalExchange(prompt: prompt, reply: instant)
            return
        }

        if !isResume, continuing == nil, queuedItem == nil, combinedItems.isEmpty, SlashInvocation(prompt) == nil {
            selectInitialProject(for: prompt)
        }
        var preamble = preamble
        var includesAmbientContext = includesAmbientContext
        let automatedRun = isCantripHomeBackground && !isResume
            ? Self.cantripHomeAutomatedRun(for: prompt) : nil
        // Child tabs' status, replies to this tab's questions to other tabs and the tabs this
        // message @mentions: short lines; the model reads a tab's conversation itself when it
        // needs more (TabInsight, TabMentions).
        if !isLocalPrivate, !isPrivate, !isResume, automatedRun == nil, !isCantripHomeBackground,
           SlashInvocation(prompt) == nil, let notes = Self.tabContextProvider?(self, prompt) {
            preamble = notes + (preamble.map { "\n\n" + $0 } ?? "")
        }
        // A paired device's message says where the device is (or that it isn't known).
        if !isResume { turnClientLocation = nil }
        if !isLocalPrivate, !isResume, automatedRun == nil, SlashInvocation(prompt) == nil,
           let note = takeClientContextNote(for: queuedItem.map { [$0.text] + combinedItems.map(\.text) } ?? [prompt]) {
            preamble = note + (preamble.map { "\n\n" + $0 } ?? "")
        }
        if isCantripHomeBackground, !isResume { cantripHomeRunLabel = automatedRun?.label }
        if let automatedRun {
            preamble = preamble ?? automatedRun.preamble
            if automatedRun.isIncident { includesAmbientContext = false }
            // Each scheduled task or incident starts from a clean model context; the
            // transcript remains as the background log.
            if automatedRun.isIncident {
                cantripHomeTask = nil
                antigravity.isIncidentTurn = true
            }
            applyModelSelection()
            if let backend = copilot as? CopilotBackend {
                CantripHomeTaskTools.configure(backend, taskRun: cantripHomeTask != nil)
            }
            let excluded = cantripHomeTask != nil ? Set(CantripHomeTaskTools.disabledServers()) : []
            claudeCode.excludedMcpServers = excluded
            codex.excludedMcpServers = excluded
            acp.excludedMcpServers = excluded
            if cantripHomeTask != nil { MCPHost.taskRunTabs.insert(id.uuidString) } else { MCPHost.taskRunTabs.remove(id.uuidString) }
            resetBackendConversations()
        }

        let requestedBackend = isLocalPrivate ? .localModel
            : isResume ? (currentRunBackend ?? effectiveBackendKind) : effectiveBackendKind
        var backendKind = requestedBackend
        // A resumed run stays on the backup it moved to (after a relaunch, its backend's first entry).
        var target: FallbackEntry? = isResume && !isLocalPrivate ? currentRunFallback : nil
        if isResume, !isLocalPrivate, target == nil, let kind = currentRunBackend, kind != effectiveBackendKind {
            target = fallbackChain.first { $0.kind == kind } ?? FallbackEntry(backend: kind.rawValue)
        }
        if let kind = target?.kind { backendKind = kind }
        // Resolve Smart tier before the backup chain: a routed model at its own usage limit yields to
        // the next one on the same backend, so the chain only moves on when that backend can't run.
        var smartDecision = prepareSmartTierRouting(
            prompt: prompt,
            backend: backendKind,
            hasBackup: target != nil,
            isResume: isResume
        )
        // The chosen backend or its model is signed out, at its usage limit, or in outage cooldown:
        // start on the first healthy configured fallback instead of failing first.
        var limitNotice: String?
        let resolvedOwnModel = target.map { chainModel($0.kind ?? backendKind, $0.model) } ?? ownModel(for: backendKind)
        if allowsCloudFailover,
           let skip = preSendSkip(backendKind, model: resolvedOwnModel),
           let fallback = BackendFallback.next(after: backendKind, model: resolvedOwnModel, chain: fallbackChain,
                                               homeRun: isCantripHomeBackground, excluding: attemptedTargetKeys,
                                               model: chainModel, fits: fitsConversation),
           skip.block != nil || fitsConversation(fallback.kind ?? backendKind, chainModel(fallback.kind ?? backendKind, fallback.model)),
           let fallbackKind = fallback.kind {
            let nextLabel = backupRun(fallback).label
            limitNotice = skip.block.map { routingBlockNotice($0, backend: backendKind, model: resolvedOwnModel, nextLabel: nextLabel) }
                ?? contextSkipNotice(backendKind, model: resolvedOwnModel, nextLabel: nextLabel)
            // A tier picks the backup's model itself; otherwise Antigravity sizes it from the model it stands in for.
            if fallbackKind == .antigravity, requestedBackend != .antigravity, backupRun(fallback).tier == nil {
                antigravity.fallbackSourceModel = sourceModelName(for: requestedBackend)
            }
            target = fallback
            backendKind = fallbackKind
        }
        // A backup runs its chain entry's model, not the routed one.
        if target != nil, smartDecision != nil || currentRunSmartRouting != nil {
            smartDecision = prepareSmartTierRouting(prompt: prompt, backend: backendKind, hasBackup: true, isResume: isResume)
        }
        if limitNotice == nil, let note = smartDecision?.reason {
            limitNotice = note
        }
        // A tier on its own backend skipped a model that isn't offered or is at its own limit.
        if limitNotice == nil, target == nil, let resolution = ownTierResolution(for: backendKind), let note = resolution.note {
            limitNotice = "\(resolution.tier.label) on \(backendKind.rawValue): \(note)."
        }
        // On a backup, use the model and effort chosen for it in the chain. A tier is resolved
        // again for every run, since a model's limit may have lifted or started.
        let backup = isLocalPrivate ? nil : target.map(backupRun)
        if backup != fallbackModel || backup?.tier != nil || runTier != nil || smartDecision != nil {
            fallbackModel = backup
            applyModelSelection()
        }
        if !isLocalPrivate { Log.write("send: \"\(prompt.prefix(80))\" via \(backup?.label ?? backendKind.rawValue)") }
        canResume = false
        if !isResume {
            // Fresh run: remember the prompt so an interrupted run can be
            // resumed, and re-arm the one free automatic resume.
            // A Continue run keeps the failed run's request, so it can be continued in turn.
            beginRun(
                prompt: continuing?.prompt ?? prompt,
                mode: .single,
                backends: [settings.backendLabel(backendKind)],
                backend: backendKind,
                includesAmbientContext: includesAmbientContext,
                queueItemID: queuedItem?.id,
                queuedAt: queuedItem?.queuedAt,
                additionalQueueItemIDs: combinedItems.map(\.id)
            )
            currentRunPrompt = continuing?.prompt ?? prompt
            currentRunIncludesAmbientContext = includesAmbientContext
            autoResumeSpent = false
            cantripHomeCorrectionSpent = false
            cantripHomeCorrection = nil
            cantripHomeHeldFailures = []
        }
        runningBackendKind = backendKind
        currentRunFallback = target
        currentRunStartedOnBackup = target != nil
        currentAttemptStartedAt = Date()
        let isFirstOfConversation = messages.isEmpty && automatedRun == nil
        let previousTurns = automatedRun == nil
            ? completedConversationTurns(includeLocalOnly: isLocalPrivate || backendKind == .localModel)
            : []
        if automaticTitle == "New chat" { automaticTitle = AutomatedNotice.tabTitle(for: prompt) }
        // A combined turn shows each queued message as the user wrote it, in one run.
        var shownEntries: [(text: String, replyTo: MessageReplyReference?, waitNotice: WaitNotice?, typed: Bool?)] = [
            (displayText ?? prompt, replyTo ?? queuedItem?.replyTo, queuedItem?.waitNotice,
             queuedItem.map(\.typedByUser) ?? claimUserText(displayText ?? prompt)),
        ]
        if let queuedItem, !combinedItems.isEmpty {
            shownEntries = ([queuedItem] + combinedItems).map { ($0.text, $0.replyTo, $0.waitNotice, $0.typedByUser) }
        }
        let replyNotes = shownEntries.compactMap(\.replyTo).map { replyContextNote(for: $0) }
        if !replyNotes.isEmpty {
            let joined = replyNotes.joined(separator: "\n\n")
            preamble = (preamble.map { $0 + "\n\n" } ?? "") + joined
        }
        for entry in shownEntries {
            var message = ChatMessage(role: .user, text: entry.text)
            message.continuesRunID = continuing?.runID
            message.replyTo = entry.replyTo
            message.typedByUser = entry.typed
            message.automatedNotice = AutomatedNotice.metadata(from: entry.text, waitNotice: entry.waitNotice)
            promptUsageMessageID = appendRunMessage(message)
        }
        appendRunMessage(ChatMessage(role: .assistant, text: ""))
        isStreaming = true
        statusText = "Thinking…"
        if let limitNotice { deliveryStatus = limitNotice }
        if let automatedRun, let runID = currentRunID {
            onCantripHomeRunStarted?(runID, automatedRun)
        }

        // Attach context (shown to the backend, not in the UI). A slash command goes to the
        // backend exactly as typed: anything appended would become the command's argument.
        let isSlashCommand = !isLocalPrivate && SlashInvocation(prompt) != nil
        var backendPrompt = prompt
        var taskHead: String?
        // Apply per-role MCP scoping (Home chat vs Specialist Agents vs Project Tabs) before
        // specialist-specific overrides or privacy restrictions.
        applyRoleMCPScope()
        // Attended Home/Familiar/Agent on a backend that keeps its protocol in system instructions sends
        // only this turn's data with each message.
        let activeAgentPolicy = prepareSpecialistAgentTurn()
        let homeCarrier = (isAttendedHomeOrFamiliar || isSpecialistAgent) && !councilMode
            ? backend(for: backendKind) as? CantripHomeProtocolCarrier : nil
        if isAttendedHomeOrFamiliar || isSpecialistAgent {
            (copilot as? CantripHomeProtocolCarrier)?.homeProtocol = nil
            claudeCode.homeProtocol = nil
            codex.homeProtocol = nil
            acp.homeProtocol = nil
        }
        if isSpecialistAgent {
            homeCarrier?.homeProtocol = specialistAgentChatProtocol(compiled: activeAgentPolicy)
        } else {
            homeCarrier?.homeProtocol = cantripHomeChatProtocol
        }
        let homeTasks = cantripHomeShadow?.tasks ?? CantripHomeStore.shared.tasks
        if !isSlashCommand, automatedRun?.isIncident == false, let run = cantripHomeTask,
           let task = homeTasks.first(where: { $0.id == run.id }) {
            // Static protocol, then memory, then this task, then everything that changes per run.
            if !isFamiliarBot { writeCantripHomeTaskTabs() }
            let ownerGuidance = activeAgentPolicy?.promptGuidance ?? ""
            let ownerPrefix = ownerGuidance.isEmpty ? "" : "\n\n(OWNING SPECIALIST AGENT RULES — \(activeAgentPolicy?.agentName ?? "Agent"):\n\(ownerGuidance))"
            taskHead = cantripHomeTaskStaticInstructions
                .trimmingCharacters(in: .newlines) + ownerPrefix
            if isFamiliarBot, let ownerAgentID {
                taskHead = (taskHead ?? "") + SpecialistAgentStore.shared.botContext(for: ownerAgentID, pages: HomeSpaces.shared.all)
            }
            let ambient = composeContext(onto: "", query: prompt, isFirstOfConversation: false,
                                         backendKind: backendKind,
                                         includesAmbientContext: includesAmbientContext,
                                         consumesStagedContext: consumesStagedContext,
                                         includesHomeInstructions: false)
            backendPrompt = "\n\n" + (preamble.map { $0 + "\n\n" } ?? "") + prompt
                + CantripHomeTaskContext.workspaceData(for: task, in: isFamiliarBot ? [task] : homeTasks)
                + (run.note.map { "\n\n" + $0 } ?? "") + ambient
        } else if !isSlashCommand {
            if let preamble {
                backendPrompt = preamble + "\n\n" + backendPrompt
            }
            if interrupted {
                backendPrompt = "(I interrupted your previous in-progress response — treat this message as a course correction or update to that task, not a brand-new topic.) " + backendPrompt
            }
            backendPrompt = composeContext(onto: backendPrompt, query: prompt,
                                           isFirstOfConversation: isFirstOfConversation,
                                           backendKind: backendKind,
                                           includesAmbientContext: includesAmbientContext,
                                           consumesStagedContext: consumesStagedContext,
                                           compactHome: homeCarrier != nil, previous: previousTurns.last)
        }

        UsageTracker.shared.recordQuery(backend: backendKind, tier: runningTier(on: backendKind))
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration
        // Home chat and scheduled Home tasks pass the Privacy Gate (PrivacyGate.swift): observing,
        // it decides beside the send and changes nothing; enforcing, it decides first and routes.
        privacyRoutedBackend = nil
        localModel.baseURLOverride = nil
        localModel.modelOverride = nil
        localModel.contextBudgetTokens = nil
        localModel.shadow = nil
        let privacyKind: PrivacyGateRequest.Kind? = isSlashCommand || councilMode || isLocalPrivate
            || cantripHomeShadow != nil ? nil
            : isAttendedHomeOrFamiliar || (isSpecialistAgent && isFamiliarBot) ? .homeChat
            : isCantripHomeBackground && cantripHomeTask != nil && automatedRun?.isIncident != true ? .homeTask : nil
        let privacySettings = privacyKind.map { _ in PrivacyGate.shared.settings }
        let privacyGated = privacyKind.flatMap { kind in
            privacySettings?.applies(to: kind == .homeChat ? .homeChat : .homeTasks) == true ? kind : nil
        }
        let privacyMessageID = promptUsageMessageID
        if privacyGated != nil, let privacySettings { PrivacyGate.shared.prewarm(privacySettings) }
        // A follow-up's memory search also uses the exchange before it, at a lower weight.
        prepareMemory(onto: backendPrompt, query: prompt, previous: previousTurns.last, backendKind: backendKind,
                      generation: generation, includeMemory: !isSlashCommand,
                      taskHead: taskHead) { [weak self] prepared in
            guard let self else { return }
            if self.isLocalPrivate {
                do {
                    let configuration = try self.privateLocalConfiguration()
                    try configuration.validate()
                    self.privateLocalModel.configuration = configuration
                } catch {
                    self.handle(.failure(error.localizedDescription))
                    return
                }
            }
            let request = BackendRequest(
                prompt: prepared,
                userMessage: prompt,
                previousTurns: previousTurns
            )
            if self.isFamiliarBot {
                do {
                    guard let id = self.effectiveSpecialistAgentID,
                          SpecialistAgentStore.shared.botNotebooks[id] != nil,
                          self.workdir == (try FamiliarBotNotebook.prepareWorkspace(id)).path,
                          backendKind != .copilotRemote, !self.councilMode else {
                        self.handle(.failure("This bot needs its private workspace and a backend with per-action checks."))
                        return
                    }
                } catch {
                    self.handle(.failure("Bot workspace unavailable: \(error.localizedDescription)"))
                    return
                }
            }
            if self.isCantripHomeBackground, backendKind == .copilotRemote {
                // Fail closed: an unattended run needs a backend Cantrip can check per action.
                self.handle(.failure(
                    "Cantrip Home background runs need a backend Cantrip can check per action (Copilot, "
                        + "Claude Code, Codex, Antigravity or a local model). Copilot Remote's server may "
                        + "approve tools Cantrip never sees; choose another backend for scheduled tasks."
                ))
                return
            }
            if let shadow = self.cantripHomeShadow {
                self.dispatchShadow(request, run: shadow, generation: generation)
                return
            }
            if self.specialistAgent?.privacyMode == "localOnly",
               backendKind != .localModel,
               self.backendOverrides[backendKind] == nil,
               self.privacyLocalBackendOverride == nil || true {
                if let localBackend = try? self.privacyLocalBackend(for: self.isCantripHomeRun ? .homeTask : .homeChat) {
                    self.privacyRoutedBackend = localBackend
                    self.dispatchRun(request, backend: localBackend, generation: generation)
                    return
                } else if self.backendOverrides.isEmpty {
                    self.handle(.failure("This agent is set to Local Only, but no local model server is configured on the Mac."))
                    return
                }
            }
            guard let kind = privacyGated, let settings = privacySettings else {
                // A Home run with the gate off gets back what an earlier enforced cloud run took away.
                if privacyKind != nil { self.applyPrivacyCloudRestriction(nil) }
                self.dispatchRun(request, backend: self.backend(for: backendKind), generation: generation)
                return
            }
            let gate = self.privacyGateRequest(kind: kind, prompt: prompt, prepared: prepared,
                                               previousTurns: previousTurns, backendKind: backendKind)
            if settings.mode == .enforce {
                self.enforcePrivacy(gate, settings: settings, request: request, backendKind: backendKind,
                                    generation: generation, messageID: privacyMessageID)
            } else {
                // Observing: the run goes out exactly as before; the decision is only recorded.
                self.applyPrivacyCloudRestriction(nil)
                self.dispatchRun(request, backend: self.backend(for: backendKind), generation: generation)
                self.observePrivacy(gate, settings: settings, messageID: privacyMessageID)
            }
        }
    }

    /// A shadow run goes only to the local model (Private Local's OpenAI-compatible server, which
    /// must be on this Mac, the LAN or the tailnet), with the shadow run's read-only tools.
    func dispatchShadow(_ request: BackendRequest, run: CantripHomeShadowRun, generation: Int) {
        do {
            let configuration = try privateLocalConfiguration()
            try configuration.validate()
            guard configuration.api == .openAI else {
                throw SessionModelSettingsError(400, "shadow runs need Private Local on an OpenAI-compatible server.")
            }
            if let problem = PrivacyHostCheck.problem(with: configuration.baseURL) {
                throw SessionModelSettingsError(400, problem)
            }
            localModel.baseURLOverride = configuration.baseURL
            localModel.modelOverride = configuration.model
            localModel.contextBudgetTokens = run.config.contextBudgetTokens
            localModel.shadow = (cantripHomeShadowTools ?? CantripHomeShadowTools(config: run.config), run)
            run.startedAt = Date()
            Log.write("home shadow: \(run.title.prefix(40)) on the local model (\(configuration.model))")
            dispatchRun(request, backend: localModel, generation: generation)
        } catch {
            handle(.failure("Shadow run not started: \(error.localizedDescription)"))
        }
    }

    /// Deduplicates `PostToolUse` hooks per finished `ToolActivity.id` within one turn.
    var postToolHookFiredIDs: Set<String> = []

    func hookContext(backend backendName: String? = nil) -> CantripHookContext {
        let kind: String
        if isLocalPrivate { kind = "private" }
        else if isFamiliar { kind = "familiar" }
        else if isCantripHome { kind = "home" }
        else if isCantripHomeBackground { kind = "background" }
        else if isSpecialistAgent { kind = "specialist" }
        else if ChildTabStore.shared.isActiveChild(id) { kind = "child" }
        else { kind = "regular" }
        let backendLabel = backendName ?? (runningBackendKind ?? effectiveBackendKind).rawValue
        return CantripHookContext(tabID: id, workdir: workdir, backend: backendLabel, tabKind: kind)
    }

    func dispatchRun(_ request: BackendRequest, backend: Backend, generation: Int) {
        postToolHookFiredIDs.removeAll()
        (backend as? CantripHomeGuardedBackend)?.guardrailLabel = notificationTitle
        let route = resolvedPromptRoute(backend)
        let repeatSections = isAttendedHomeOrFamiliar && (backend is CopilotBackend || backend is ClaudeCodeBackend) ? homeDataSections : nil
        homeDataSections = []
        let materials = promptMaterials
        promptMaterials = AdaptivePrompt.Materials()

        let startBackend: (BackendRequest) -> Void = { [weak self] finalRequest in
            guard let self, self.streamGeneration == generation, self.checkScopedDispatch() else { return }
            let outgoing = self.preparedDispatch(finalRequest, route: route, materials: materials,
                                                 repeatSections: repeatSections)
            self.turnProfiler?.dispatch()
            self.contextCheckpointOriginal = outgoing.prompt
            backend.send(outgoing, workdir: self.workdir) { [weak self] event in
                DispatchQueue.main.async {
                    guard let self, self.streamGeneration == generation else {
                        if case .inputRequired(let request) = event { request.cancel() }
                        return
                    }
                    self.handle(event)
                }
            }
        }

        // Host-owned TurnStart context-injection hooks (runs off MainActor so slow scripts never stall UI).
        let hookDoc = CantripHookEngine.shared.store.currentGlobal()
        let hasGlobalTurnStart = hookDoc.enabled && hookDoc.hooks.contains { $0.enabled && $0.events.contains(.turnStart) }
        let hasRepoHooksFile = FileManager.default.fileExists(
            atPath: (CantripHooksStore.resolveRepoRoot(for: workdir) as NSString)
                .appendingPathComponent(CantripHooksStore.repoConfigRelativePath)
        )
        if !isLocalPrivate, (hasGlobalTurnStart || hasRepoHooksFile) {
            let ctx = hookContext(backend: (runningBackendKind ?? effectiveBackendKind).rawValue)
            let preview = request.userMessage
            let baseRequest = request
            Task.detached(priority: .userInitiated) {
                let injected = CantripHookEngine.shared.runTurnStart(context: ctx, promptPreview: preview)
                await MainActor.run {
                    if let injected, !injected.isEmpty {
                        let enriched = "[Cantrip TurnStart hook context]\n\(injected)\n\n" + baseRequest.prompt
                        startBackend(BackendRequest(
                            prompt: enriched,
                            userMessage: baseRequest.userMessage,
                            previousTurns: baseRequest.previousTurns,
                            replay: baseRequest.replay
                        ))
                    } else {
                        startBackend(baseRequest)
                    }
                }
            }
        } else {
            startBackend(request)
        }
    }

    // MARK: - Multi-Agent Consolidation

    /// Marks the originating delegating message as settled so consolidation never re-triggers.
    func markAgentConsolidationSettled(sourceMessageID: UUID, at now: Date = Date()) {
        if let index = messages.firstIndex(where: { $0.id == sourceMessageID }),
           messages[index].agentConsolidationCompletedAt == nil {
            messages[index].agentConsolidationCompletedAt = now
        }
    }

    /// Schedules a main-conversation consolidation turn once all Specialist Agents delegated from
    /// one turn have settled. Runs immediately when idle, or waits cleanly behind the active turn.
    func enqueueAgentConsolidation(_ request: SpecialistAgentReportBack.ConsolidationRequest) {
        guard isAttendedHomeOrFamiliar, !isSpecialistAgent else { return }
        guard !inFlightConsolidationSourceIDs.contains(request.sourceMessageID),
              !messages.contains(where: { $0.consolidatedFromMessageID == request.sourceMessageID }),
              let source = messages.first(where: { $0.id == request.sourceMessageID }),
              source.agentConsolidationCompletedAt == nil else { return }
        if !isStreaming, pendingInputs.isEmpty, !autoResumePending, journalError == nil {
            startAgentConsolidation(request)
        } else {
            pendingAgentConsolidations.append(request)
            Log.write("agent-consolidation: queued synthesis for \(request.agentNames.count) agents behind active turn in \(title)")
        }
    }

    func drainPendingAgentConsolidations() {
        guard !isStreaming, pendingInputs.isEmpty, !autoResumePending, journalError == nil,
              !pendingAgentConsolidations.isEmpty else { return }
        while !pendingAgentConsolidations.isEmpty {
            let next = pendingAgentConsolidations.removeFirst()
            guard let source = messages.first(where: { $0.id == next.sourceMessageID }),
                  source.agentConsolidationCompletedAt == nil,
                  !messages.contains(where: { $0.consolidatedFromMessageID == next.sourceMessageID }) else {
                continue
            }
            startAgentConsolidation(next)
            return
        }
    }

    /// Runs ONE loop-proof synthesis turn directly in the originating main conversation (Familiar
    /// Main Feed or Cantrip Home) without adding a fake user bubble to the visible transcript.
    func startAgentConsolidation(_ request: SpecialistAgentReportBack.ConsolidationRequest) {
        guard !isStreaming, isAttendedHomeOrFamiliar, !isSpecialistAgent else { return }
        guard let source = messages.first(where: { $0.id == request.sourceMessageID }),
              source.agentConsolidationCompletedAt == nil,
              !messages.contains(where: { $0.consolidatedFromMessageID == request.sourceMessageID }) else {
            return
        }

        // Enforce localOnly privacy if any participating Specialist Agent is local-only.
        var backendKind = isLocalPrivate ? .localModel : effectiveBackendKind
        var targetFallback: FallbackEntry?
        var forcedLocalBackend: Backend?
        privacyRoutedBackend = nil

        if request.requiresLocalOnly {
            if let local = try? privacyLocalBackend(for: .homeChat) {
                forcedLocalBackend = local
                backendKind = .localModel
            } else if isLocalPrivate {
                forcedLocalBackend = privateLocalModel
                backendKind = .localModel
            } else if effectiveBackendKind == .localModel,
                      PrivacyHostCheck.problem(with: settings.localBaseURL) == nil,
                      !settings.localBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                forcedLocalBackend = backend(for: .localModel)
                backendKind = .localModel
            } else if let localOverride = backendOverrides[.localModel] {
                forcedLocalBackend = localOverride
                backendKind = .localModel
            } else {
                // Fail closed: never send a localOnly Specialist Agent's output to a cloud backend.
                markAgentConsolidationSettled(sourceMessageID: request.sourceMessageID)
                let actionWord = request.agentNames.count == 1 ? "summarize" : "consolidate"
                let nounPhrase = request.agentNames.count == 1
                    ? "the Specialist Agent is set to Local Only"
                    : "one of the Specialist Agents is set to Local Only"
                var notice = ChatMessage(
                    role: .assistant,
                    text: "Could not \(actionWord) automatically because \(nounPhrase) and no local model server is configured on the Mac. Open the agent card above to read the output.",
                    author: request.authorLabel
                )
                notice.threadID = request.threadID
                notice.consolidatedFromMessageID = request.sourceMessageID
                notice.consolidatedLocalOnly = true
                messages.append(notice)
                persistTranscript()
                onRunFinished?()
                Log.write("agent-consolidation: blocked cloud consolidation for localOnly agent batch in \(title)")
                return
            }
            privacyRoutedBackend = forcedLocalBackend
        }

        if forcedLocalBackend == nil, allowsCloudFailover {
            let ownModel = ownModel(for: backendKind)
            if let skip = preSendSkip(backendKind, model: ownModel),
               let fallback = BackendFallback.next(after: backendKind, model: ownModel, chain: fallbackChain,
                                                   homeRun: false, model: chainModel, fits: fitsConversation),
               skip.block != nil || fitsConversation(fallback.kind ?? backendKind, chainModel(fallback.kind ?? backendKind, fallback.model)),
               let fallbackKind = fallback.kind {
                if fallbackKind == .antigravity, backendKind != .antigravity, backupRun(fallback).tier == nil {
                    antigravity.fallbackSourceModel = sourceModelName(for: backendKind)
                }
                targetFallback = fallback
                backendKind = fallbackKind
            }
        }

        let backup = (isLocalPrivate || forcedLocalBackend != nil) ? nil : targetFallback.map(backupRun)
        if backup != fallbackModel || backup?.tier != nil || runTier != nil {
            fallbackModel = backup
            applyModelSelection()
        }

        canResume = false
        let isSingleAgent = request.agentNames.count == 1
        let runLabel = isSingleAgent
            ? "Summarize \(request.agentNames[0])"
            : "Consolidate \(request.agentNames.joined(separator: ", "))"
        beginRun(
            prompt: runLabel,
            mode: .single,
            backends: [settings.backendLabel(backendKind)],
            backend: backendKind,
            includesAmbientContext: false
        )
        currentRunPrompt = nil
        currentRunIncludesAmbientContext = false
        autoResumeSpent = true
        cantripHomeCorrectionSpent = true
        cantripHomeCorrection = nil
        cantripHomeHeldFailures = []
        runningBackendKind = backendKind
        currentRunFallback = targetFallback
        currentRunStartedOnBackup = targetFallback != nil
        currentAttemptStartedAt = Date()
        activeConsolidationSourceMessageID = request.sourceMessageID
        activeConsolidationRequiresLocalOnly = request.requiresLocalOnly

        // Append only the summary/consolidated assistant message (no fake visible user bubble).
        var reply = ChatMessage(role: .assistant, text: "", author: request.authorLabel)
        reply.threadID = request.threadID
        reply.consolidatedFromMessageID = request.sourceMessageID
        reply.consolidatedLocalOnly = request.requiresLocalOnly ? true : nil
        appendRunMessage(reply)

        isStreaming = true
        statusText = isSingleAgent
            ? "Summarizing \(request.agentNames[0])…"
            : "Consolidating \(request.agentNames.count) agents…"
        Log.write("agent-consolidation: starting synthesis of \(request.agentNames.joined(separator: " + ")) in \(title) via \(backendKind.rawValue)")

        // Preserve warm homeProtocol on protocol carriers so the CLI process & prompt cache stay hot.
        let activeBackendInstance: Backend = forcedLocalBackend ?? backend(for: backendKind)
        if forcedLocalBackend == nil,
           let homeCarrier = activeBackendInstance as? CantripHomeProtocolCarrier,
           homeCarrier.homeProtocol == nil {
            homeCarrier.homeProtocol = cantripHomeChatProtocol
        }

        UsageTracker.shared.recordQuery(backend: backendKind, tier: runningTier(on: backendKind))
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration
        let backendRequest = BackendRequest(
            prompt: request.prompt,
            userMessage: request.originPrompt.isEmpty ? "Consolidate Specialist Agent reports" : request.originPrompt,
            previousTurns: completedConversationTurns(includeLocalOnly: request.requiresLocalOnly || isLocalPrivate)
        )
        dispatchRun(backendRequest, backend: activeBackendInstance, generation: generation)
    }

}
