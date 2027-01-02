import Combine
import Foundation
import UserNotifications

/// Everything Cantrip runs for its sessions and remote clients, with no window, menu or hotkey:
/// session recovery, the `cantrip` CLI socket, the Remote server and Cantrip Home. The app adds
/// its panel and menus on top; `--headless` runs this alone.
@MainActor
final class HostServices {
    let manager: SessionManager
    private(set) var remoteControlServer: RemoteControlServer?
    private var cancellables: Set<AnyCancellable> = []
    /// A run finished (the app also posts a Mac notification while its panel is hidden).
    var onRunFinished: ((ChatSession) -> Void)?
    /// The Remote control setting changed (the app mirrors it in its menu).
    var onRemoteControlEnabledChange: ((Bool) -> Void)?

    /// The background engine's notifications go to Cantrip.app, which posts them (`MacNotices`).
    private var postsMacNotifications: Bool { !HostMode.isHeadless || HostMode.isEngine }

    /// The host running in this process.
    private(set) static weak var running: HostServices?

    init(manager: SessionManager) {
        self.manager = manager
    }

    /// A staged update waiting on running tabs (`Headless.watchForUpdates`).
    let updateHold = UpdateHold()

    /// Work a restart would interrupt or lose: tabs streaming, running a shell command or with a
    /// queue that will start by itself (`ChatSession.holdsRestart`), and Cantrip Home's background jobs.
    var busyWork: Int {
        manager.sessions.filter(\.holdsRestart).count + CantripHomeStore.shared.runner.jobs.count
    }

    /// Whether a session's input alerts should be sent to Cantrip (Mac notices +
    /// Cantrip Agent APNs). Familiar chats stay strictly isolated from Cantrip alerts and badges.
    static func shouldPostCantripNotification(for session: ChatSession) -> Bool {
        !session.isPrivate && !session.isFamiliar
    }

    /// Whether a finished run should post completion notifications (Mac notices + Cantrip Agent APNs).
    /// Hidden Home background runs (scheduled tasks, Proactive Scout, automated incidents) stay quiet
    /// unless `backgroundNotifications` is explicitly enabled.
    static func shouldPostCantripCompletionNotification(
        for session: ChatSession,
        backgroundNotifications: Bool = AppSettings.shared.cantripHomeBackgroundNotifications
    ) -> Bool {
        guard shouldPostCantripNotification(for: session) else { return false }
        if session.isCantripHomeBackground && !backgroundNotifications { return false }
        return true
    }

    /// Whether a session's completion or input alerts should be routed exclusively to Familiar APNs.
    static func shouldPostFamiliarNotification(for session: ChatSession) -> Bool {
        !session.isPrivate && !session.isLocalPrivate && session.isFamiliar
    }

    /// A finished run's notification (shown when it isn't on screen).
    static func runFinishedNotice(_ finished: ChatSession) -> MacNotice {
        let lastAssistant = finished.messages.last(where: { $0.role == .assistant && !$0.text.isEmpty })
        let preview = lastAssistant?.text
            ?? finished.messages.last(where: { $0.role == .error })?.text
            ?? "Response ready"
        let body = lastAssistant?.consolidatedLocalOnly == true
            ? finished.familiarCompletionPreview(preview)
            : (RemoteCompletion.summaryPreview(preview) ?? String(preview.prefix(160)))
        return MacNotice(id: UUID().uuidString, title: "Cantrip — \(finished.notificationTitle)",
                         body: body,
                         sessionID: finished.id.uuidString, runFinished: true)
    }

    /// An action card's notification, which opens that card. A private tab's card never leaves its tab.
    static func approvalNotice(_ card: ActionBrokerCard, in session: ChatSession) -> MacNotice? {
        guard !session.isPrivate, !session.isLocalPrivate else { return nil }
        return MacNotice(id: card.id.uuidString, title: "Approval needed",
                         body: "\(card.explicitHeadline). Nothing runs until you approve it.",
                         sessionID: session.id.uuidString, actionID: card.id.uuidString, sound: true)
    }

    func start(recoveryReport: CrashRecovery.Report?) {
        Self.running = self
        AntigravityProcessRegistry.reapOrphans()
        UsageTracker.shared.startAutoRefresh()
        BackendStatusMonitor.shared.start(postsMacNotifications: postsMacNotifications)
        GitHubAuthMonitor.shared.start()
        // Each CLI's own rules join the agent policy once; its deny rules go back into each CLI.
        DispatchQueue.global(qos: .utility).async { AgentPolicySetup.run() }
        SecretsHub.shared.start()
        // Older replies point at agent files folders recorded before Cantrip tracked them.
        let transcripts = SessionManager.chatsDir
        DispatchQueue.global(qos: .utility).async {
            SessionOutputFolders.shared.backfillIfNeeded(transcripts: transcripts)
        }

        manager.onAnyRunFinished = { [weak self] finished in
            guard let self else { return }
            if finished.isSpecialistAgent {
                // Evaluate Specialist Agent delegations immediately so report-backs post to the
                // originating chat without throttle delay and never emit a duplicate completion push.
                CantripHomeDelegations.shared.refresh()
                if SpecialistAgentReportBack.ownsLatestRun(of: finished, in: self.manager) {
                    return
                }
            }
            if Self.shouldPostCantripCompletionNotification(for: finished) {
                self.onRunFinished?(finished)
                self.remoteControlServer?.notifyCompletion(for: finished)
            } else if Self.shouldPostFamiliarNotification(for: finished) {
                self.remoteControlServer?.notifyCompletion(for: finished)
            }
        }
        manager.onAnyInputNeeded = { [weak self] session, request in
            guard let self else { return }
            if Self.shouldPostFamiliarNotification(for: session) {
                self.remoteControlServer?.notifyInput(for: session, request: request)
                return
            }
            guard Self.shouldPostCantripNotification(for: session) else { return }
            self.remoteControlServer?.notifyInput(for: session, request: request)
            guard postsMacNotifications else { return }
            Task { @MainActor in
                // The engine's app asks for permission itself.
                if !HostMode.isEngine {
                    guard (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
                    else { return }
                }
                guard session.pendingInputs.contains(where: { $0.id == request.id }), !session.isPrivate else { return }
                MacNotices.post(MacNotice(id: request.id.uuidString, title: "Cantrip needs your input",
                                          body: "Open Cantrip to review a pending request.",
                                          sessionID: session.id.uuidString, sound: true))
            }
        }
        manager.onAnyInputResolved = { [weak self] id in
            guard let self else { return }
            self.remoteControlServer?.resolveInputNotification(id)
            guard postsMacNotifications else { return }
            MacNotices.remove([id.uuidString])
        }
        ActionBroker.shared.onRaised = { [weak self, weak manager] card in
            guard let self, let manager else { return }
            let session = ActionBroker.shared.origin(of: card) ?? manager.homeSession
            self.remoteControlServer?.notifyApproval(card, for: session)
            guard postsMacNotifications, let notice = Self.approvalNotice(card, in: session) else { return }
            MacNotices.post(notice)
        }
        ActionBroker.shared.onResolved = { [weak self] card in
            guard let self else { return }
            self.remoteControlServer?.resolveInputNotification(card.id)
            if postsMacNotifications { MacNotices.remove([card.id.uuidString]) }
        }
        HomeUpcoming.shared.prepare(manager: manager)
        CantripHomeStore.shared.attach(manager: manager)
        GracefulRestartCoordinator.shared.attach(services: self)
        HomeUpcoming.shared.start(manager: manager)
        BackendUpdater.shared.start(manager: manager)
        AppSettings.shared.$cantripHomeEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { _ in CantripHomeStore.shared.homeAvailabilityChanged() }
            .store(in: &cancellables)
        MacAttention.shared.onAttention = { [weak self] issue in
            guard let self, !manager.active.isPrivate, !manager.active.isLocalPrivate else { return }
            self.remoteControlServer?.notifyMacAttention(sessionID: manager.active.id, issueID: issue.id)
        }
        MacAttention.shared.onResolved = { [weak self] id in
            self?.remoteControlServer?.resolveInputNotification(id)
        }

        // Unix-socket server for the `cantrip` CLI, including `cantrip status|pair|config`.
        let control = HostControl(manager: manager)
        CLIServer.shared.controlHandler = { control.handle($0) }
        CLIServer.shared.controlPreparer = { control.prepare($0, then: $1) }
        CLIServer.shared.controlRelay = { control.relay($0) }
        CLIServer.shared.start()

        // Authenticated loopback HTTP for Tailscale plus encrypted Bonjour LAN access.
        let remoteControlServer = RemoteControlServer(manager: manager)
        remoteControlServer.onError = { message in
            DispatchQueue.main.async {
                AppSettings.shared.reportRemoteControlError(message)
            }
        }
        remoteControlServer.onLANStatus = { status in
            DispatchQueue.main.async {
                AppSettings.shared.reportRemoteLANStatus(status)
            }
        }
        self.remoteControlServer = remoteControlServer
        GoalEngine.shared.attachHost(
            manager: manager,
            remote: remoteControlServer,
            postsMacNotifications: postsMacNotifications
        )
        CodeModeHost.manager = manager
        LSPMCPHost.sessionManager = manager
        GitHubAutoHealCoordinator.shared.attach(manager: manager)
        MCPShared.setClustered(ClusterSettings.isClustered)
        MCPHost.shared.start(remote: remoteControlServer, postsMacNotifications: postsMacNotifications)
        BackendStatusMonitor.shared.remote = remoteControlServer
        TabPin.begin()
        ClusterShareApprovalCards.shared.attach(home: { [weak manager] in manager?.homeSession })
        ClusterSettings.start()
        StorageUpkeepStatus.shared.remote = remoteControlServer
        WatchInternetRoute.shared.start(server: remoteControlServer)
        CantripHomeDelegations.shared.onAgentReportBack = { [weak self] delegation, origin, result, agentSession in
            guard let self else { return }
            let alert = SpecialistAgentReportBack.notification(
                for: delegation, result: result, origin: origin, agentSession: agentSession
            )
            let isFamiliarOrigin = origin.isFamiliar
            let seen = isFamiliarOrigin ? false : (remoteControlServer.isOnScreen?(origin.id) ?? false)
            remoteControlServer.notify(alert.completion, topics: [alert.topic], seen: seen)
            guard !isFamiliarOrigin, self.postsMacNotifications, !seen else { return }
            MacNotices.post(MacNotice(
                id: delegation.id.uuidString,
                title: "Cantrip — \(alert.completion.title)",
                body: alert.completion.summary,
                sessionID: origin.id.uuidString,
                runFinished: true
            ))
        }
        CantripHomeStore.shared.onHandoff = { [weak self] run, handoff in
            guard let self, AppSettings.shared.cantripHomeBackgroundNotifications else { return }
            let title = "Handed to \(handoff.tabTitle)"
            let state = handoff.status == .running ? "Running now" : "Waiting in the tab's queue"
            let summary = "\(run.label) · \(state)"
            // Tapping opens the tab that took the work.
            remoteControlServer.notify(RemoteCompletion(
                id: handoff.id, sessionID: handoff.tabID, title: title,
                summary: RemoteCompletion.preview(summary), completedAt: Date()
            ))
            guard postsMacNotifications else { return }
            MacNotices.post(MacNotice(id: handoff.id.uuidString, title: "Cantrip — \(title)", body: summary,
                                      sessionID: handoff.tabID.uuidString))
        }
        // A headless host exists to serve remote clients, so its server runs whatever the app's
        // Remote control toggle says (and that setting isn't changed). The background engine is
        // Cantrip.app's own host: it follows the toggle, and always serves the app on loopback.
        let headless = HostMode.isHeadless && !HostMode.isEngine
        let engine = HostMode.isEngine
        // The Home window (Window interface) and Cantrip's Settings window are clients of this
        // server on loopback, so it also runs for them, without the LAN listener, while Remote
        // control is off.
        let servesHomeWindow = {
            engine || (!headless && HomeWindow.isAvailable
                && (AppSettings.shared.interfaceMode == .window || AppSettings.shared.localSettingsWindowOpen))
        }
        AppSettings.shared.$remoteControlEnabled
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.onRemoteControlEnabledChange?(enabled)
                if !enabled, !headless, !servesHomeWindow() {
                    self?.remoteControlServer?.stop()
                    AppSettings.shared.reportRemoteControlError(nil)
                }
            }
            .store(in: &cancellables)
        Publishers.CombineLatest(
            Publishers.CombineLatest4(
                AppSettings.shared.$remoteControlEnabled,
                AppSettings.shared.$remoteControlPort,
                AppSettings.shared.$remoteLANPort,
                AppSettings.shared.$remoteControlCredentialRevision
            ),
            Publishers.CombineLatest(AppSettings.shared.$interfaceMode, AppSettings.shared.$localSettingsWindowOpen)
        )
        .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
        .sink { values, _ in
            let (enabled, port, lanPort, _) = values
            let remote = enabled || headless
            guard remote || servesHomeWindow() else {
                remoteControlServer.stop()
                return
            }
            guard let token = AppSettings.shared.ensureRemoteControlToken() else {
                remoteControlServer.stop()
                return
            }
            remoteControlServer.start(port: port, token: token, lanPort: lanPort == 0 ? nil : lanPort,
                                      servesLAN: remote)
        }
        .store(in: &cancellables)

        // Cantrip's OpenAI-compatible API on loopback, off until turned on (`OpenAIEndpoint`).
        let endpoint = OpenAIEndpoint.shared
        endpoint.onStatus = { port, error in AppSettings.shared.reportOpenAIEndpoint(listening: port, error: error) }
        Publishers.CombineLatest3(
            AppSettings.shared.$openAIEndpointEnabled,
            AppSettings.shared.$openAIEndpointPort,
            AppSettings.shared.$openAIEndpointKeyRevision
        )
        .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
        .sink { _, _, _ in Self.applyOpenAIEndpoint() }
        .store(in: &cancellables)
        #if canImport(CantripCluster)
        ServiceKeeper.shared.onManage = { Self.applyOpenAIEndpoint() }
        #endif

        // The optional memory search index: built in the background while on, deleted when off.
        Publishers.CombineLatest3(
            AppSettings.shared.$memoryEnabled, AppSettings.shared.$memorySearchIndex, AppSettings.shared.$memoryPath
        )
        .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
        .sink { enabled, indexed, path in
            if enabled && indexed { MemoryStore.prepareSearchIndex(path: path) } else { MemoryStore.removeSearchIndex() }
            if enabled, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let vault = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
                DispatchQueue.global(qos: .utility).async {
                    _ = try? StateStore.shared.refreshMemoryIndex(vault: vault)
                }
            }
        }
        .store(in: &cancellables)

        // Library skills linked for every backend on their own, while that's on.
        let skillsAutoLink = SkillsAutoLink()
        AppSettings.shared.$skillsAutoLink
            .removeDuplicates()
            .sink { on in
                guard on else { skillsAutoLink.stop(); return }
                skillsAutoLink.start { result in
                    switch result {
                    case .success(let report):
                        guard !report.lines.isEmpty else { return }
                        Log.write("skills: linked on their own: \(report.lines.joined(separator: "; "))")
                        Task { @MainActor in SkillsHub.shared.refresh() }
                    case .failure(let error):
                        Log.write("skills: automatic link failed: \(error.localizedDescription)")
                    }
                }
            }
            .store(in: &cancellables)

        // Daily memory consolidation, off the launch path; failed runs retry with backoff.
        Consolidator.start()
        // Daily cleanup of agent session folders and worktrees nothing uses anymore.
        StorageUpkeepStatus.shared.postsMacNotifications = postsMacNotifications
        StorageUpkeepStatus.shared.start()
        // Muse (opt-in): login loss, feed results and missed feed runs alert the user; the feed
        // listener reads feed chats only while Muse is on.
        let postsMuseNotices = postsMacNotifications
        let museNotify: (String, String) -> Void = { [weak remoteControlServer] title, body in
            remoteControlServer?.notifyNotice(title: title, body: body, kind: "muse")
            guard postsMuseNotices else { return }
            MacNotices.post(MacNotice(id: UUID().uuidString, title: title, body: body))
        }
        MuseConnector.shared.notify = museNotify
        // Keeps the login current: copies a newer Chrome login, rechecks a turned-down one, reminds weekly.
        MuseLoginWatcher.shared.notify = museNotify
        MuseConnector.shared.onLoginChange = { _ in Task { await MuseLoginWatcher.shared.tick() } }
        MuseLoginWatcher.shared.start()
        MuseFeeds.shared.notify = museNotify
        MuseFeeds.shared.start()
        MuseRequests.shared.home = { [weak manager] in manager?.homeSession }
        MuseRequests.shared.notify = museNotify
        MuseRequests.shared.start()
        MuseTab.shared.manager = manager
        MuseConnector.shared.onMainChatActivity = { Task { await MuseTab.shared.sync(force: true) } }
        MuseTab.shared.start()
        MuseConnector.shared.settingsChanged()

        if let recoveryReport {
            manager.active.messages.append(ChatMessage(
                role: .error,
                text: CrashRecovery.message(for: recoveryReport)
            ))
            Log.write("recovery: surfaced crash \(recoveryReport.id.uuidString)")
        }
    }

    /// In a cluster the API is a service: this device's own listener makes way for the one that follows it (`ServiceKeeper`).
    @MainActor
    private static func applyOpenAIEndpoint() {
        let s = AppSettings.shared
        #if canImport(CantripCluster)
        if ServiceKeeper.shared.managesModelAPI { return OpenAIEndpoint.shared.stop(quietly: true) }
        #endif
        if s.openAIEndpointEnabled { OpenAIEndpoint.shared.start(port: s.openAIEndpointPort, key: s.openAIEndpointKey) } else { OpenAIEndpoint.shared.stop() }
    }

    /// Resumes runs a crash or relaunch interrupted. Call last, once the host is fully set up.
    func continueRestoredWork() {
        _ = NetworkMonitor.shared
        manager.continueRestoredWork()
    }

    func stop(gracefulRestart: Bool = false, alreadyCheckpointed: Bool = false) {
        HomeUpcoming.shared.stop()
        LSPManager.shared.shutdownAll(syncGraceSeconds: 0.4)
        remoteControlServer?.stop()
        OpenAIEndpoint.shared.stop()
        #if canImport(CantripCluster)
        ClusterHost.shared.voting.halt(handOver: true)
        ServiceRunner.shared.stopAll()
        #endif
        if !alreadyCheckpointed {
            var checkpointed = 0
            for session in manager.managedSessions {
                if session.checkpointForGracefulShutdown(gracefulRestart: gracefulRestart) {
                    checkpointed += 1
                }
            }
            if gracefulRestart {
                Log.write("graceful-restart: checkpointed \(checkpointed) active session(s) before exit")
            }
            for error in RunJournal.drainForTermination() {
                Log.write("run-journal: exit flush failed code=\((error as NSError).code)")
            }
        }
        // Also when the caller checkpointed already: a tab may have saved its transcript since.
        StateStore.shared.waitForTranscriptSaves()
        CrashRecovery.markCleanExit()
    }
}
