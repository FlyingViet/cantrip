import Foundation
import Combine

@MainActor
extension ChatSession {
    // MARK: - Tab lists


    /// When this tab last ran, for tab lists: the current run's start while it works, else when
    /// its latest run finished (or, before any recorded run, when its transcript last changed).
    var lastActivityDate: Date? {
        if isStreaming, let currentRunStartedAt { return currentRunStartedAt }
        if let finished = lastRunOutcome?.finishedAt { return finished }
        // The store's in-memory copy: tab lists ask on the main thread for every snapshot.
        if !isPrivate, !isLocalPrivate, let updated = StateStore.shared.cachedSessionUpdatedAt(id) {
            return updated
        }
        return (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
    }

    /// One line about the latest reply for tab lists: its "Outcome:" paragraph or closing words.
    func tabPreview() -> String? {
        guard let reply = messages.last(where: { $0.role == .assistant && !$0.text.isEmpty }) else {
            return nil
        }
        let key = "\(reply.id.uuidString):\(reply.text.utf8.count)"
        if let cached = tabPreviewCache, cached.key == key { return cached.value }
        let line = CantripHomeDelegations.briefOutcome(TabMentions.plain(reply.text), limit: 140)
            .split(whereSeparator: \.isNewline).joined(separator: " ")
        let value = line.isEmpty ? nil : line
        tabPreviewCache = (key, value)
        return value
    }

    // MARK: - Transcript persistence (survives app restarts)

    var transcriptURL: URL {
        // Background runs live outside chats/, so they never appear in tabs or archives.
        (isCantripHomeRun ? CantripHomeStore.runsDirectory : SessionManager.chatsDir)
            .appendingPathComponent("\(id.uuidString).json")
    }

    /// Tears down a finished background run: its backend process, transcript, journal and
    /// per-session defaults. Its report already lives in Home's background log.
    func discardCantripHomeRun() {
        guard isCantripHomeRun, !cantripHomeRunDiscarded else { return }
        cantripHomeRunDiscarded = true
        watchdog?.invalidate()
        watchdog = nil
        cancelInputs()
        resetBackendConversations()
        deleteTranscript()
    }

    /// Copilot saves the tab's session so it resumes after Cantrip restarts, except where nothing
    /// may persist (private tabs) or nothing is resumed (Home's background runs).
    func updateCopilotSessionStorage() {
        guard let copilot = copilot as? CopilotBackend else { return }
        copilot.sessionStorageKey = isPrivate || isCantripHomeRun ? nil : TabDefaults.copilotSession(id)
    }

    func deleteTranscript() {
        SessionTabMetadata.remove(id: id)
        SessionOutputFolders.shared.remove(id)
        if !isLocalPrivate {
            try? StateStore.shared.deleteSession(id)
        }
        try? FileManager.default.removeItem(at: transcriptURL)
        do {
            try journal?.remove()
        } catch {
            Log.write("run-journal: could not delete \(id.uuidString.prefix(8)): \(error.localizedDescription)")
        }
        journal = nil
        lastRunOutcome = nil
        hasOlderArchivedMessagesInSQLite = false
        TabDefaults.removeAll(for: id)
    }

    func persistTranscript(modifiedMessageID: UUID? = nil) {
        guard !isPrivate, privateStorageError == nil, !cantripHomeRunDiscarded else { return }
        tabMetadata.save(id: id)
        // Thinking/activities don't persist, so assistant messages whose
        // only content was runtime-only would reload as invisible husks.
        let persistable = messages.filter {
            !($0.role == .assistant && $0.text.isEmpty && $0.apps.isEmpty
              && $0.delegations.isEmpty && $0.builds.isEmpty && $0.steeringNotes.isEmpty)
        }
        if isLocalPrivate {
            // Private Local stays strictly excluded from shared SQLite persistence.
            do {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: SessionManager.chatsDir.path)
                let data = try JSONEncoder().encode(persistable)
                try data.write(to: transcriptURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: transcriptURL.path)
            } catch {
                privateStorageError = "Private Local history could not be saved. Check the Mac's disk and file permissions before reopening this tab."
                reportJournalFailure(error)
            }
            return
        }
        // Everything the save needs is read here; the database work runs behind the main thread, in
        // the order of these calls. Readers wait for it (`StateStore+TranscriptSaves.swift`).
        let id = id, title = title, isHomeRun = isCantripHomeRun, agentID = specialistAgentID
        let preserveEarlier = hasOlderArchivedMessagesInSQLite && !persistable.isEmpty
        let customTitle = tabMetadata.customTitle, workdir = workdir, backend = tabMetadata.backend?.rawValue
        let sectionID = tabMetadata.sectionID, isLocked = tabMetadata.isLocked
        // Always record durable events & refresh MVCC for explicit post-turn/card updates
        // even if a queued message has already flipped `isStreaming = true`!
        let targetMessage: ChatMessage? = modifiedMessageID.flatMap { mid in
            persistable.last(where: { $0.id == mid })
        } ?? (!isStreaming ? persistable.last : nil)
        let eventRunID = targetMessage?.runID ?? lastJournalRunID ?? id
        StateStore.shared.saveTranscriptInBackground(id) { [weak self] store in
            do {
                let now = Date()
                let written = try store.saveMessages(
                    sessionID: id,
                    messages: persistable,
                    sessionTitle: title,
                    isHomeRun: isHomeRun,
                    specialistAgentID: agentID,
                    preserveEarlierMessages: preserveEarlier,
                    now: now
                )
                try store.upsertSession(StateStore.SessionRow(
                    id: id,
                    title: title,
                    customTitle: customTitle,
                    workdir: workdir,
                    backend: backend,
                    sectionID: sectionID,
                    isLocked: isLocked,
                    isHomeRun: isHomeRun,
                    specialistAgentID: agentID,
                    metadataJSON: nil,
                    lastSeq: store.latestSeq(for: id),
                    createdAt: now,
                    updatedAt: now
                ))
                guard written > 0, let targetMessage else { return }
                let payload = try JSONSerialization.data(
                    withJSONObject: ["messageID": targetMessage.id.uuidString, "count": persistable.count],
                    options: [.sortedKeys]
                )
                _ = try store.appendSessionEvent(
                    sessionID: id,
                    runID: eventRunID,
                    kind: "sse_messages_saved",
                    timestamp: now,
                    messageID: targetMessage.id,
                    payloadData: payload,
                    flushPendingStream: false
                )
                DispatchQueue.main.async { [weak self] in
                    if let self { RemoteControlServer.notifySessionMutated(self) }
                }
            } catch {
                DispatchQueue.main.async { [weak self] in self?.reportJournalFailure(error) }
            }
        }
    }

    /// How many of a tab's newest messages load at launch; older ones load when scrolled to.
    static let restoredMessageCount = 30

    /// Another device's conversation came to this one, in the database. The agents' own sessions stayed there, so the
    /// next message begins a new one.
    func loadAgain() {
        invalidateRouting()
        resetBackendConversations()
        streamGeneration += 1
        (messages, queued, hasOlderArchivedMessagesInSQLite) = ([], [], false)
        (restoredRun, canResume, isStreaming, statusText) = (nil, false, false, nil)
        clearCurrentRun()
        journal = try? makeJournal(id)
        loadTranscript()
        restoreDurableState()
        if messages.last?.role == .user {
            messages.append(ChatMessage(role: .error, text: "The device that had this message stopped before it answered. Send it again to go on here."))
            persistTranscript()
        }
    }

    func loadTranscript() {
        if isLocalPrivate {
            guard FileManager.default.fileExists(atPath: transcriptURL.path) else { return }
            do { messages = try JSONDecoder().decode([ChatMessage].self, from: Data(contentsOf: transcriptURL)) }
            catch {
                let message = "Private Local history could not be read. It has not been overwritten. Repair or restore the transcript on the Mac before reopening Cantrip."
                privateStorageError = message
                messages = [ChatMessage(role: .error, text: message)]
                Log.write("private-local: transcript read failed code=\((error as NSError).code)")
            }
            return
        }
        let totalInSQLite = StateStore.shared.countMessages(sessionID: id)
        // Loading reads SQLite anyway: learn the row's updated time now, so `lastActivityDate`
        // never has to ask from a snapshot.
        _ = StateStore.shared.cachedSessionUpdatedAt(id)
        if totalInSQLite > 0, let loaded = try? StateStore.shared.loadMessages(
            sessionID: id, limit: isCantripHome ? CantripHomeDoneWhen.restoredMessageLimit : Self.restoredMessageCount),
           !loaded.isEmpty {
            // Home keeps the cards of handoffs still to be re-checked, which only loaded cards are.
            let restored = isCantripHome
                ? CantripHomeDoneWhen.restoredHomeMessages(loaded, atLeast: Self.restoredMessageCount, now: Date()) : loaded
            hasOlderArchivedMessagesInSQLite = totalInSQLite > restored.count
            messages = restored
            if let first = messages.first(where: { $0.role == .user }) {
                automaticTitle = AutomatedNotice.tabTitle(for: first.text)
            }
            Log.write("transcript: restored \(messages.count) messages from state.sqlite (\(id.uuidString.prefix(8)))")
            return
        }
        // Compatibility read fallback for legacy JSON transcripts not yet migrated.
        guard let data = try? Data(contentsOf: transcriptURL),
              let restored = try? JSONDecoder().decode([ChatMessage].self, from: data),
              !restored.isEmpty else { return }
        messages = Array(restored.suffix(30))
        if let first = messages.first(where: { $0.role == .user }) {
            automaticTitle = AutomatedNotice.tabTitle(for: first.text)
        }
        Log.write("transcript: restored \(messages.count) messages from legacy JSON (\(id.uuidString.prefix(8)))")
    }

    /// Finished child tabs merge only while this tab is idle (`SessionTabMetadata.mergeChildTabsWhenIdle`).
    var mergesChildTabsWhenIdle: Bool { tabMetadata.mergeChildTabsWhenIdle }

    func setMergesChildTabsWhenIdle(_ value: Bool) throws {
        guard value != tabMetadata.mergeChildTabsWhenIdle else { return }
        var updated = tabMetadata
        updated.mergeChildTabsWhenIdle = value
        try saveTabMetadata(updated)
    }

    func updateTab(name: String? = nil, isLocked: Bool? = nil) throws {
        if isLocalPrivate, isLocked == false {
            throw SessionModelSettingsError(409, "Private Local is a permanent tab and cannot be unlocked or closed.")
        }
        if isMuseTab, isLocked == false {
            throw SessionModelSettingsError(409, ChatSession.museTabPermanence)
        }
        var updated = tabMetadata
        if let name { try updated.rename(name) }
        if let isLocked { updated.isLocked = isLocked }
        try saveTabMetadata(updated)
    }

    /// Files the tab under a section; `SessionManager.setSection` validates and positions it.
    func saveSection(_ sectionID: UUID?) throws {
        var updated = tabMetadata
        updated.sectionID = sectionID
        try saveTabMetadata(updated)
    }

    func saveModelSelection(_ selection: SessionModelSelection?, for backend: BackendKind? = nil) throws {
        var updated = tabMetadata
        updated.setModelSettings(selection, for: backend ?? modelSettingsBackend)
        try saveTabMetadata(updated)
        applyModelSelection()
    }

    /// The backup this run moved to and the model and effort chosen for it in the chain; nil
    /// while the run is on the Mac's own backend.

    /// The backups a run moves through at a usage limit: the Mac's chain, led by the Mac's own
    /// backend when this tab runs on another one.
    var fallbackChain: [FallbackEntry] {
        let chain = settings.limitFallbackEntries
        guard !isLocalPrivate, let own = tabMetadata.backend, own != settings.backend,
              !chain.contains(where: { $0.kind == settings.backend && $0.model.isEmpty }) else { return chain }
        return [FallbackEntry(backend: settings.backend.rawValue)] + chain
    }

    /// True when this session is allowed to fail over to cloud subscriptions (strictly false for
    /// Private Local tabs, primary Local Model tabs, Home shadow runs, `localOnly` Specialist Agents,
    /// and enforced local-only Privacy Gate / consolidation runs).
    var allowsCloudFailover: Bool {
        !isLocalPrivate
            && cantripHomeShadow == nil
            && specialistAgent?.privacyMode != "localOnly"
            && privacyRoutedBackend == nil
            && !activeConsolidationRequiresLocalOnly
            && (effectiveBackendKind != .localModel || currentRunFallback != nil)
    }

    var attemptedTargetKeys: Set<FallbackEntry> {
        Set(currentRunAttempts.map { FallbackEntry(backend: $0.backend.rawValue, model: $0.model) })
    }

    /// The model settings this tab runs `kind` with on its own. Background runs use their task's
    /// model, or whatever the user picked for Home. Specialist Agents without an explicit tab
    /// override follow their configured `modelTier` (fast / standard / deep).
    func ownModelSelection(for kind: BackendKind) -> SessionModelSelection? {
        if isCantripHomeBackground {
            return (kind == modelSettingsBackend ? cantripHomeModelOverride : nil)
                ?? SessionTabMetadata.load(id: Self.cantripHomeID).modelSettings(for: kind)
        }
        if let explicit = tabMetadata.modelSettings(for: kind) { return explicit }
        if isSpecialistAgent, let rawTier = specialistAgent?.modelTier,
           let tier = ModelTier(model: rawTier), AppSettings.tierBackends.contains(kind) {
            return SessionModelSelection(model: tier.rawValue, effort: "", contextTier: "")
        }
        return nil
    }

    /// The tier this tab (or its Home task) asks for on the Mac's backend; nil for a model name.
    /// Backups left on their default model run the same tier.
    var runTier: ModelTier? {
        isLocalPrivate ? nil : ownModelSelection(for: modelSettingsBackend).flatMap { ModelTier(model: $0.model) }
    }

    /// The model `kind` runs for this tab's tier, when the tab asks for one there.
    func ownTierResolution(for kind: BackendKind) -> ModelTierResolution? {
        guard !isLocalPrivate, AppSettings.tierBackends.contains(kind), let own = ownModelSelection(for: kind),
              let tier = ModelTier(model: own.model) else { return nil }
        return settings.resolveTier(tier, on: kind, effort: own.effort)
    }

    /// Computes and stores the opt-in telemetry-aware smart tier routing decision for the upcoming
    /// turn. Returns `nil` (leaving existing selection untouched) when disabled, on private or local
    /// sessions, on usage-limit backups, in council mode, or when resuming. Automated turns
    /// (handoffs, child tabs, scheduled steps, waiters) are routed like any other.
    @discardableResult
    func prepareSmartTierRouting(
        prompt: String,
        backend: BackendKind,
        hasBackup: Bool,
        isResume: Bool
    ) -> SmartTierRoutingDecision? {
        guard !hasBackup, !isResume, !councilMode,
              !isLocalPrivate, !isPrivate, backend != .localModel else {
            currentRunSmartRouting = nil
            return nil
        }
        let explicitTabSelection = ownModelSelection(for: backend)
        let ownerPinned = explicitTabSelection?.isOwnerPinnedModel ?? false
        let defaults = settings.tabModelDefaults(for: backend)
        let ownTier = explicitTabSelection.flatMap { ModelTier(model: $0.model) }
        let inheritedPin = explicitTabSelection.flatMap { $0.inherited == true && !$0.model.isEmpty ? $0 : nil }
        let requestedTier = ownTier ?? (inheritedPin == nil ? ModelTier(model: defaults.model) : nil)
        // No tier and no owner pin: the router chooses from the unpinned model's tier.
        let unpinned: SessionModelSelection? = requestedTier != nil || ownerPinned ? nil
            : inheritedPin ?? SessionModelSelection(model: settings.effectiveModel(backend, chosen: defaults.model),
                                                    effort: defaults.effort, contextTier: "")
        let isFirstTurn = !messages.contains { $0.role == .user || $0.role == .assistant }
        let context = SmartTierTurnContext(
            prompt: prompt,
            isFirstTurnInConversation: isFirstTurn,
            hasAttachments: !attachments.isEmpty,
            isPrivateOrLocal: isLocalPrivate || isPrivate || backend == .localModel,
            hasExplicitConcreteTabModel: ownerPinned,
            unpinnedModel: unpinned?.model,
            unpinnedEffort: unpinned?.effort ?? ""
        )
        let decision = settings.resolveSmartTier(
            requestedTier: requestedTier,
            on: backend,
            context: context,
            effort: explicitTabSelection?.effort ?? defaults.effort
        )
        currentRunSmartRouting = decision
        if decision.smartRouted, let reason = decision.reason {
            Log.write("smart-routing: \(reason)")
        }
        return decision.smartRouted || decision.reason != nil ? decision : nil
    }

    /// What this tab runs `kind` with on its own: a tier as that backend's model for it now.
    func ownRunSelection(for kind: BackendKind) -> SessionModelSelection? {
        if let smart = currentRunSmartRouting,
           smart.smartRouted,
           let resolution = smart.resolution,
           resolution.backend == kind,
           !resolution.model.isEmpty {
            return resolution.selection
        }
        guard let resolution = ownTierResolution(for: kind) else { return ownModelSelection(for: kind) }
        // None of the tier's models offered: the Mac's own model for the backend.
        return resolution.model.isEmpty ? nil : resolution.selection
    }

    /// The tier the current run is on for `kind`: its backup's, smart-routed tier, or the tab's own.
    func runningTier(on kind: BackendKind) -> ModelTier? {
        if let fallbackModel, fallbackModel.backend == kind { return fallbackModel.tier }
        if let smart = currentRunSmartRouting,
           smart.smartRouted,
           let resolution = smart.resolution,
           resolution.backend == kind {
            return resolution.tier
        }
        return ownTierResolution(for: kind)?.tier
    }

    /// The model this tab runs on `kind` on its own ("" when only the CLI knows its default).
    func ownModel(for kind: BackendKind) -> String {
        settings.effectiveModel(kind, chosen: ownRunSelection(for: kind)?.model ?? "")
    }

    /// The model a backup entry runs for this tab, to check its limit: a tier as its model now, and
    /// an entry on its default model as the run's tier when it has one.
    func chainModel(_ kind: BackendKind, _ model: String) -> String {
        if AppSettings.tierBackends.contains(kind), let tier = ModelTier(model: model) ?? (model.isEmpty ? runTier : nil) {
            return settings.effectiveModel(kind, chosen: settings.resolveTier(tier, on: kind).model)
        }
        return settings.effectiveModel(kind, chosen: model)
    }

    /// The model the current run is on: its backup's, or the tab's own.
    func runModel(for kind: BackendKind) -> String {
        if let fallbackModel, fallbackModel.backend == kind, let model = fallbackModel.selection?.model, !model.isEmpty {
            return model
        }
        return ownModel(for: kind)
    }

    /// What a backup entry runs with. A backup on the tab's own backend with the default model runs
    /// the Mac's model for it, not the tab's own pick (which may be the one at its limit).
    func backupRun(_ entry: FallbackEntry) -> FallbackRun {
        // A backup left on its default model keeps the run's tier, so a deep run stays deep.
        if entry.model.isEmpty, let tier = runTier, let kind = entry.kind, AppSettings.tierBackends.contains(kind) {
            return settings.fallbackRun(for: FallbackEntry(backend: entry.backend, model: tier.rawValue, effort: entry.effort))
        }
        let run = settings.fallbackRun(for: entry)
        guard run.selection == nil, let kind = entry.kind, kind == effectiveBackendKind,
              AppSettings.fallbackModelBackends.contains(kind) else { return run }
        let defaults = settings.tabModelDefaults(for: kind)
        return FallbackRun(backend: kind, selection: SessionModelSelection(model: defaults.model, effort: defaults.effort, contextTier: ""),
                           label: run.label)
    }

    /// "Claude Code · Fable limited until 8:00 PM; Opus available": each backend whose limit is
    /// on one model only, with the chain's models on it that still run.
    func modelLimitNotes(now: Date = Date()) -> [String] {
        BackendFallback.modelLimitNotes(now: now, label: { kind, scope in
            UsageFallbackRemote.shortScopeLabel(kind, scope: scope, settings: self.settings)
        }, available: { kind in
            var seen: [String] = []
            for entry in self.fallbackChain + [FallbackEntry(backend: kind.rawValue, model: self.ownModel(for: kind))]
            where entry.kind == kind {
                let model = self.chainModel(kind, entry.model)
                guard !model.isEmpty, BackendLimitTracker.shared.routingBlock(kind, model: model, now: now) == nil else { continue }
                let name = BackendLimitTracker.limitScopes(kind, model: model).first
                    .map { UsageFallbackRemote.shortScopeLabel(kind, scope: $0, settings: self.settings) }
                    ?? self.settings.fallbackModelLabel(kind, model)
                if !seen.contains(name) { seen.append(name) }
            }
            return seen
        })
    }

    /// "Antigravity" when the whole backend is blocked, "Antigravity · gemini-4-argon-high" when its model is.
    func limitedLabel(_ kind: BackendKind, model: String) -> String {
        BackendLimitTracker.shared.routingBlock(kind) != nil || model.isEmpty ? kind.rawValue
            : "\(kind.rawValue) · \(settings.fallbackModelLabel(kind, model))"
    }

    func routingBlockNotice(_ block: BackendLimitTracker.RoutingBlock, backend: BackendKind,
                            model: String, nextLabel: String) -> String {
        let subject = limitedLabel(backend, model: model)
        switch block {
        case .signedOut:
            return "\(subject) isn't signed in on the Mac. Using \(nextLabel)."
        case .usageLimit(let until):
            return "\(subject) is at its usage limit until \(BackendFallback.untilLabel(until)). Using \(nextLabel)."
        case .outage(let state):
            let label = state.model == nil || model.isEmpty ? backend.rawValue
                : "\(backend.rawValue) · \(settings.fallbackModelLabel(backend, model))"
            return "\(label) is unavailable until \(BackendFallback.untilLabel(state.until)) (\(state.reason)). Using \(nextLabel)."
        }
    }

    /// The model and effort the run on `kind` uses: its backup's, or the tab's own (a tier as
    /// that backend's model for it now); nil follows the Mac's settings for the backend.
    func runSelection(for kind: BackendKind) -> SessionModelSelection? {
        if let fallbackModel, fallbackModel.backend == kind, let pinned = fallbackModel.selection { return pinned }
        return ownRunSelection(for: kind)
    }

    func applyModelSelection() {
        func selection(for kind: BackendKind) -> SessionModelSelection? { runSelection(for: kind) }
        if let backend = copilot as? CopilotBackend {
            let copilotSelection = selection(for: .copilot)
            backend.modelOverride = copilotSelection?.model
            backend.effortOverride = copilotSelection?.effort
            backend.contextTierOverride = copilotSelection?.contextTier
        }
        let claudeSelection = selection(for: .claudeCode)
        // A tab's "CLI default" is Claude Code's own default model, and an empty effort sends none.
        claudeCode.modelOverride = claudeSelection.map { $0.model.isEmpty ? "default" : $0.model }
        claudeCode.effortOverride = claudeSelection?.effort
        // Antigravity's "CLI default" (and an empty effort) follow the Mac's Antigravity settings.
        let antigravitySelection = selection(for: .antigravity)
        antigravity.modelOverride = antigravitySelection.flatMap { $0.model.isEmpty ? nil : $0.model }
        antigravity.effortOverride = antigravitySelection.flatMap { $0.effort.isEmpty ? nil : $0.effort }
        // Codex's "CLI default" (and an empty effort) follow the Mac's Codex settings.
        let codexSelection = selection(for: .codex)
        codex.modelOverride = codexSelection.flatMap { $0.model.isEmpty ? nil : $0.model }
        codex.effortOverride = codexSelection.flatMap { $0.effort.isEmpty ? nil : $0.effort }
        let acpSelection = selection(for: .acp)
        acp.modelOverride = acpSelection.flatMap { $0.model.isEmpty ? nil : $0.model }
    }

    func saveTabMetadata(_ updated: SessionTabMetadata) throws {
        if !isPrivate {
            if isLocalPrivate {
                if !FileManager.default.fileExists(atPath: transcriptURL.path) {
                    try JSONEncoder().encode(messages).write(to: transcriptURL, options: .atomic)
                }
            } else {
                // Ensure new tabs participate in SQLite session restoration (including any unsaved
                // initial messages) without rewriting or truncating existing saved history.
                let now = Date()
                try StateStore.shared.upsertSession(StateStore.SessionRow(
                    id: id,
                    title: updated.customTitle ?? title,
                    customTitle: updated.customTitle,
                    workdir: workdir,
                    backend: updated.backend?.rawValue,
                    sectionID: updated.sectionID,
                    isLocked: updated.isLocked,
                    isHomeRun: isCantripHomeRun,
                    specialistAgentID: specialistAgentID,
                    metadataJSON: nil,
                    lastSeq: StateStore.shared.latestSeq(for: id),
                    createdAt: now,
                    updatedAt: now
                ))
                if StateStore.shared.countMessages(sessionID: id) == 0,
                   !FileManager.default.fileExists(atPath: transcriptURL.path),
                   !messages.isEmpty {
                    try StateStore.shared.saveMessages(
                        sessionID: id,
                        messages: messages,
                        sessionTitle: updated.customTitle ?? title,
                        isHomeRun: isCantripHomeRun,
                        specialistAgentID: specialistAgentID,
                        now: now
                    )
                }
            }
            updated.save(id: id)
        }
        tabMetadata = updated
    }

    // MARK: - Durable run state

    func appendRunEvent(_ event: RunJournal.Event, durable: Bool = false, explicitSeq: UInt64? = nil) {
        guard !isPrivate else { return }
        guard let journal else {
            reportJournalFailure(CocoaError(.fileNoSuchFile))
            return
        }
        journal.enqueue(event, durable: durable, explicitSeq: explicitSeq) { [weak self, weak journal] result in
            guard case .failure(let error) = result else { return }
            Task { @MainActor in
                guard let self, self.journal === journal, !self.isPrivate else { return }
                self.reportJournalFailure(error)
            }
        }
    }

    func reportJournalFailure(_ error: Error) {
        guard journalError == nil else { return }
        Log.write("run-journal: write failed code=\((error as NSError).code)")
        let message = "Run history could not be saved on the Mac. Recovery may be incomplete; queued work waits until it can be saved again."
        journalError = message
        journalFailedAt = Date()
        let notice = ChatMessage(role: .error, text: message)
        journalErrorMessageID = notice.id
        messages.append(notice)
        scheduleJournalRetry(attempt: 0)
    }

    // MARK: - Run history recovery

    /// Waits between attempts to save run history again after a write failed (a full disk usually
    /// frees up within minutes); the last one repeats.
    static var journalRetryDelays: [TimeInterval] = [30, 60, 120, 300]

    func scheduleJournalRetry(attempt: Int) {
        journalRetryTask?.cancel()
        let delays = Self.journalRetryDelays
        let delay = delays.isEmpty ? 300 : delays[min(attempt, delays.count - 1)]
        journalRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(delay, 0.01) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.retryJournal(attempt: attempt)
        }
    }

    /// Tries to save run history again: the journal is reopened (or made again) and brought up to
    /// date with what replay needs, since the events written while it failed are lost: a note that
    /// history is missing, the end of a run that finished meanwhile, the current run's messages and
    /// steps as they are now, and the queue. Once that's saved the tab works normally again and its
    /// queue continues; otherwise it tries again later.
    func retryJournal(attempt: Int) async {
        guard journalError != nil, !isPrivate, privateStorageError == nil else { return }
        let journal: RunJournal
        if let current = self.journal {
            journal = current
        } else {
            do { journal = try makeJournal(id) } catch {
                Log.write("run-journal: still can't be opened (code \((error as NSError).code)); retrying later")
                return scheduleJournalRetry(attempt: attempt + 1)
            }
            self.journal = journal
        }
        let resync = journalResyncEvents()
        let result: Result<Bool, Error> = await withCheckedContinuation { continuation in
            journal.recover(resync) { continuation.resume(returning: $0) }
        }
        guard self.journal === journal, journalError != nil, !isPrivate else { return }
        switch result {
        case .failure(let error):
            Log.write("run-journal: still can't be saved (code \((error as NSError).code)); retrying later")
            scheduleJournalRetry(attempt: attempt + 1)
        case .success:
            journalRecovered()
        }
    }

    /// What the journal needs, written right after it recovers (`retryJournal`).
    func journalResyncEvents() -> (RunJournal.RecoveryState?) -> [RunJournal.Event] {
        let sessionID = id
        let runID = currentRunID
        let since = journalFailedAt.map { Self.clockTime($0) } ?? "earlier"
        let gapReason = "Run history couldn't be saved on the Mac from \(since) to \(Self.clockTime(Date())), so events "
            + "from that time are missing here; the conversation has the messages."
        var start: RunJournal.Event?
        var runEvents: [RunJournal.Event] = []
        if let runID {
            var event = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .turnStarted)
            event.prompt = currentRunPrompt ?? ""
            event.mode = currentRunMode ?? .single
            event.backend = currentRunBackend?.rawValue
            event.backends = currentRunBackend.map { [$0.rawValue] } ?? []
            event.workdir = workdir
            event.includesAmbientContext = currentRunIncludesAmbientContext
            start = event
            for message in messages where message.runID == runID {
                var started = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .messageStarted)
                started.messageID = message.id
                started.role = message.role.rawValue
                started.text = message.text
                started.author = message.author
                started.threadID = message.threadID
                runEvents.append(started)
                for activity in message.activities {
                    var step = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .toolActivity)
                    step.messageID = message.id
                    step.activity = journalActivity(activity)
                    runEvents.append(step)
                }
            }
            if interruptionAwaitsResume {
                var stopped = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .interruption)
                stopped.attemptNumber = currentAttempt
                stopped.reason = "The run stopped on an error and waits for Continue."
                runEvents.append(stopped)
            }
        }
        let queueRunID = runID ?? lastJournalRunID ?? UUID()
        let queueEvents = [RunJournal.Event(sessionID: sessionID, runID: queueRunID, kind: .queueCleared)]
            + queued.map { item in
                var added = RunJournal.Event(sessionID: sessionID, runID: queueRunID, kind: .queueAdded)
                added.queueItem = RunJournal.QueueItem(id: item.id, text: item.text,
                                                       includesAmbientContext: item.includesAmbientContext,
                                                       waitNotice: item.waitNotice,
                                                       replyTo: item.replyTo, queuedAt: item.queuedAt,
                                                       typedByUser: item.typedByUser)
                return added
            }
        return { state in
            var events: [RunJournal.Event] = []
            // A run the journal still shows as running ended while it couldn't be saved.
            if let stale = state?.activeRun, stale.id != runID {
                var ended = RunJournal.Event(sessionID: sessionID, runID: stale.id, kind: .result)
                ended.status = "unknown"
                ended.reason = "Ended while run history couldn't be saved; the conversation shows how."
                events.append(ended)
            }
            if let start, state?.activeRun?.id != runID { events.append(start) }
            var gap = RunJournal.Event(sessionID: sessionID, runID: runID ?? state?.activeRun?.id ?? queueRunID,
                                       kind: .historyGap)
            gap.reason = gapReason
            events.append(gap)
            return events + runEvents + queueEvents
        }
    }

    func journalRecovered() {
        let message = journalError
        journalError = nil
        journalRetryTask = nil
        // Later updates of a step are written in full first, then as changes (`journalRecord`).
        journaledChildren.removeAll()
        let since = journalFailedAt.map { Self.clockTime($0) } ?? "earlier"
        journalFailedAt = nil
        Log.write("run-journal: saving again (failed since \(since)); \(queued.count) queued, run \(currentRunID == nil ? "none" : "in progress")")
        if let index = messages.firstIndex(where: { $0.id == journalErrorMessageID }) {
            messages[index].text = "Run history couldn't be saved on the Mac from \(since) to \(Self.clockTime(Date())). "
                + "It's saving again; steps from that time are missing from the run history, but the conversation has them."
            persistTranscript()
        }
        journalErrorMessageID = nil
        if deliveryStatus == message { deliveryStatus = nil }
        if !isStreaming { drainQueue() }
    }

    static func clockTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = Calendar.current.isDateInToday(date) ? "h:mm a" : "MMM d, h:mm a"
        return formatter.string(from: date)
    }

    func flushJournal() async throws {
        guard !isPrivate else { return }
        if let privateStorageError { throw SessionModelSettingsError(500, privateStorageError) }
        guard let journal else { throw CocoaError(.fileNoSuchFile) }
        do { try await journal.flush() }
        catch {
            if self.journal === journal, !isPrivate { reportJournalFailure(error) }
            throw error
        }
    }

    @discardableResult
    func beginRun(
        prompt: String,
        mode: RunJournal.Mode,
        backends: [String],
        backend: BackendKind?,
        includesAmbientContext: Bool,
        queueItemID: UUID? = nil,
        queuedAt: Date? = nil,
        additionalQueueItemIDs: [UUID] = []
    ) -> UUID {
        autoResumePending = false
        interruptionAwaitsResume = false
        networkRetries = 0
        restoredRun = nil
        if currentRunID != nil {
            let pendingSmart = currentRunSmartRouting
            cancelRun(reason: "superseded by a new run")
            currentRunSmartRouting = pendingSmart
            if pendingSmart?.smartRouted == true {
                applyModelSelection()
            }
        }
        let runID = UUID()
        remoteCompletion = nil
        scopedTurn = nil
        currentRunID = runID
        lastJournalRunID = runID
        let started = Date()
        currentRunStartedAt = started
        contextCheckpoint = nil
        contextCheckpointOriginal = nil
        contextCheckpointCharacters = nil
        ToolResultNotes.shared.withdraw(tab: id)
        let repairing = MainTabGateEngine.isAutoFixPrompt(prompt)
        if !isPrivate && !isLocalPrivate {
            turnProfiler = HarnessTurnProfiler(
                prompt: prompt, started: started, queuedAt: queuedAt, queued: queueItemID != nil,
                repairRequirements: repairing ? MainTabGateRuntimeStore.shared.entry(for: id).required : nil
            )
        }
        currentRunMode = mode
        currentRunBackend = backend
        currentRunFallback = nil
        currentRunStartedOnBackup = false
        reportedUsageLimit = nil
        turnEnd = PendingTurnEnd()
        currentRunAttempts = []
        currentAttempt = 1
        currentRunCostUSD = 0
        currentRunHasCost = false
        currentRunCostUnknown = false
        currentRunOutputTokens = nil
        promptUsageMessageID = nil
        activityStartedAt.removeAll()
        journaledChildren.removeAll()
        recordedArtifacts.removeAll()
        captureMainTabGateBaselineIfNeeded(prompt: prompt, mode: mode)
        captureTurnCheckpointBaselineIfNeeded(runID: runID)

        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .turnStarted
        )
        event.prompt = prompt
        event.mode = mode
        event.backends = backends
        event.backend = backend?.rawValue
        event.workdir = workdir
        event.includesAmbientContext = includesAmbientContext
        event.queueItemID = queueItemID
        event.queueItemIDs = additionalQueueItemIDs.isEmpty ? nil : additionalQueueItemIDs
        appendRunEvent(event, durable: true)
        for item in [queueItemID].compactMap({ $0 }) + additionalQueueItemIDs { setSteeringNote(item, .delivered) }
        OutsideActions.turnStarted(id)
        TabShipper.progressed(id, now: true)
        return runID
    }

    func recordResumeAttempt(reason: String) {
        guard let runID = currentRunID else { return }
        currentAttempt += 1
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .attempt
        )
        event.attemptNumber = currentAttempt
        event.backend = currentRunBackend?.rawValue
        event.reason = reason
        appendRunEvent(event, durable: true)
    }

    /// Updates a paused/interrupted run's target backend after an explicit backend switch so
    /// tapping Continue (even after a Cantrip restart) resumes on the newly selected backend.
    func recordPausedRunBackendSwitch(_ backend: BackendKind) {
        currentRunBackend = backend
        currentRunFallback = nil
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .backendSwitched
        )
        event.backend = backend.rawValue
        appendRunEvent(event, durable: true)
    }

    @discardableResult
    func appendRunMessage(_ message: ChatMessage, queueItemID: UUID? = nil) -> UUID {
        var message = message
        message.runID = message.runID ?? currentRunID
        message.threadID = message.threadID ?? threadID(forNew: message)
        messages.append(message)
        if let queueItemID { setSteeringNote(queueItemID, .delivered) }
        guard let runID = message.runID else { return message.id }

        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .messageStarted
        )
        event.messageID = message.id
        event.role = message.role.rawValue
        event.text = message.text
        event.author = message.author
        event.threadID = message.threadID
        event.queueItemID = queueItemID
        appendRunEvent(event, durable: queueItemID != nil)
        return message.id
    }

    /// A prompt starts its own thread; a reply, error or question joins the thread of the
    /// message it follows. Late background results and answers to questions set theirs first.
    func threadID(forNew message: ChatMessage) -> UUID? {
        switch message.role {
        case .user: return message.id
        case .assistant, .error: return currentThreadID
        case .handoff, .freshStart: return nil
        }
    }

    /// A prompt Cantrip answered itself, without a run.
    func appendLocalExchange(prompt: String, reply: String) {
        var question = ChatMessage(role: .user, text: prompt)
        question.threadID = question.id
        var answer = ChatMessage(role: .assistant, text: reply)
        answer.threadID = question.id
        messages += [question, answer]
        persistTranscript()
    }

    /// The thread the latest prompt or reply belongs to.
    var currentThreadID: UUID? {
        messages.last { $0.role == .user || $0.role == .assistant }?.threadID
    }

    func recordOutput(
        _ text: String,
        messageID: UUID,
        author: String? = nil,
        offset: Int? = nil,
        seq: UInt64? = nil
    ) {
        guard !text.isEmpty, let runID = currentRunID else { return }
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .output
        )
        event.messageID = messageID
        event.role = ChatMessage.Role.assistant.rawValue
        event.text = text
        event.textOffset = offset
        event.author = author
        event.channel = "text"
        appendRunEvent(event, explicitSeq: seq)
    }

    func recordActivity(_ activity: ToolActivity, messageID: UUID) {
        guard let runID = currentRunID else { return }
        let now = Date()
        if activity.state == .running, activityStartedAt[activity.id] == nil {
            activityStartedAt[activity.id] = now
        }

        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .toolActivity
        )
        event.messageID = messageID
        event.activity = journalRecord(for: activity)
        if activity.state != .running { TabPin.note(activity, tab: id) }
        if activity.state != .running, let started = activityStartedAt.removeValue(
            forKey: activity.id
        ) {
            event.durationMS = max(0, Int(now.timeIntervalSince(started) * 1_000))
        }
        appendRunEvent(event, durable: activity.state != .running)
        if activity.state != .running { TabShipper.progressed(id) }

        for change in activity.fileChanges {
            let key = "\(messageID.uuidString)|\(activity.id)|\(change.id)"
            guard recordedArtifacts.insert(key).inserted else { continue }
            var artifactEvent = RunJournal.Event(
                sessionID: id,
                runID: runID,
                kind: .artifact
            )
            artifactEvent.messageID = messageID
            artifactEvent.artifact = RunJournal.Artifact(
                path: change.path,
                kind: "diff",
                content: change.diff
            )
            appendRunEvent(artifactEvent)
        }
    }

    func recordUsage(_ usage: BackendUsage) {
        turnProfiler?.usage(usage)
        if usage.reportsOutput { currentRunOutputTokens = (currentRunOutputTokens ?? 0) + usage.outputTokens }
        if !usage.reportsCost { currentRunCostUnknown = true }
        if usage.costUSD > 0, usage.costUSD.isFinite {
            currentRunCostUSD += usage.costUSD
            currentRunHasCost = true
        }
        if let backend = BackendKind(rawValue: usage.backend) {
            UsageTracker.shared.recordCost(
                backend: backend,
                tier: councilMode ? nil : runningTier(on: backend),
                costUSD: usage.costUSD,
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens
            )
        }
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .usage
        )
        event.usage = RunJournal.Usage(
            backend: usage.backend,
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            costUSD: usage.costUSD
        )
        appendRunEvent(event, durable: true)
    }

    func updatePromptUsage(_ update: (inout PromptUsage, _ typedCharacters: Int) -> Void) {
        guard let promptUsageMessageID,
              let index = messages.firstIndex(where: { $0.id == promptUsageMessageID }) else { return }
        var usage = messages[index].promptUsage ?? PromptUsage()
        update(&usage, messages[index].text.count)
        if usage != messages[index].promptUsage { messages[index].promptUsage = usage }
    }

    func recordApproval(_ approval: BackendApproval) {
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .approval
        )
        event.tool = approval.tool
        event.decision = approval.decision
        event.decidedBy = approval.decidedBy
        appendRunEvent(event, durable: true)
    }

    func recordInterruption(_ reason: String, end: TurnEnd? = nil) {
        remoteCompletion = nil
        guard let runID = currentRunID else { return }
        turnProfiler?.interrupt()
        recordHarnessTurn(runID, status: "interrupted", at: Date())
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .interruption
        )
        event.attemptNumber = currentAttempt
        event.reason = reason
        event.turnEnd = end
        appendRunEvent(event, durable: true)
    }

    /// Why the reply being written ended, when it didn't simply finish: a refusal, a cut-off, a Stop.
    func noteTurnEnd(_ end: TurnEnd) {
        guard end.reason != .finished, let runID = currentRunID,
              let index = messages.lastIndex(where: { $0.runID == runID && $0.role == .assistant }) else { return }
        Log.write("turn-end: \(end.reason.rawValue) (\(end.code ?? "-"))")
        messages[index].turnEnd = end
    }

    /// Saves how a backend's process ended a turn (exit status, stderr, the CLI's reason and what
    /// Cantrip did about it), so a run that failed or was retried shows why in its history.
    func recordBackendExit(_ exit: BackendProcessExit) {
        let stderr = SecretRedaction.redact(exit.stderr)
        Log.write("backend-exit: \(exit.backend) status=\(exit.status) reason=\(exit.reason ?? "-") "
            + "recovery=\(exit.recovery ?? "-") stderr=\(stderr.prefix(300).debugDescription)")
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(sessionID: id, runID: runID, kind: .backendExit)
        event.backend = exit.backend
        event.exitStatus = exit.status
        event.stderr = stderr
        event.reason = exit.reason
        event.status = exit.recovery ?? "failed"
        event.attemptNumber = currentAttempt
        appendRunEvent(event, durable: true)
    }

    func completeRun(status: String, summary: String = "") {
        guard let runID = currentRunID else { return }
        let finishedAt = Date()
        if status == "succeeded", !isLocalPrivate, let kind = runningBackendKind {
            BackendStatusMonitor.shared.runSucceeded(kind)
            BackendLimitTracker.shared.clearOutage(kind, model: runModel(for: kind))
        }
        if !isPrivate, !isLocalPrivate {
            if status == "succeeded" {
                recordLastRunOutcome(.init(status: .done, finishedAt: finishedAt))
            } else if status == "failed" {
                recordLastRunOutcome(.init(status: .failed, finishedAt: finishedAt))
            }
        }
        // A background run's report moves to Home's background log when it finishes.
        // Familiar and Specialist Agent completions route to their configured APNs topic(s).
        let primaryTopic = pushTopics.first ?? RemotePushTopic.cantripAgent
        let usesPrivatePreview = isFamiliar || primaryTopic == RemotePushTopic.familiar
            || specialistAgent?.privacyMode == "localOnly"
            || activeConsolidationRequiresLocalOnly
        remoteCompletion = status == "succeeded" && !isPrivate && !isLocalPrivate
            ? RemoteCompletion(id: runID,
                               sessionID: isFamiliarBot ? (effectiveSpecialistAgentID ?? id) : (isCantripHomeRun ? Self.cantripHomeBackgroundID : id),
                               title: notificationTitle,
                               summary: usesPrivatePreview ? familiarCompletionPreview(summary) : RemoteCompletion.preview(summary),
                               completedAt: finishedAt,
                               topic: primaryTopic)
            : nil
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .result
        )
        event.status = status
        event.durationMS = currentRunStartedAt.map {
            max(0, Int(Date().timeIntervalSince($0) * 1_000))
        }
        event.summaryDigest = RunJournal.digest(summary)
        event.turnEnd = messages.last { $0.runID == runID && ($0.role == .assistant || $0.role == .error) }?.turnEnd
        appendRunEvent(event, durable: true)
        recordHarnessTurn(runID, status: status, at: finishedAt)
        pendingTurnCompletion = (runID, status, summary)
        clearCurrentRun()
    }

    private func recordHarnessTurn(_ runID: UUID, status: String, at now: Date) {
        if !isPrivate && !isLocalPrivate {
            turnProfiler?.segments(contextCheckpoint, at: now)
            let snapshot = turnProfiler?.finish(success: status == "succeeded", at: now)
            if status == "succeeded" { learnScopedProcedure(run: runID, snapshot: snapshot, now: now) }
            if let route = promptRoute, let profiler = turnProfiler, status == "succeeded",
               profiler.promptEfficiency.dispatches.count == 1, !route.restricted {
                let reuse: Double?
                if let total = profiler.input, total > 0, let cached = profiler.cached, cached >= 0, cached <= total {
                    reuse = Double(cached) / Double(total)
                } else {
                    reuse = nil
                }
                promptObservation = .init(route: route, reuse: reuse, contextLimit: profiler.promptEfficiency.lastContextLimit)
            } else {
                promptObservation = nil
            }
            let tabKind: HarnessTabKind = isCantripHomeRun || isCantripHomeBackground ? .background
                : isSpecialistAgent ? .specialist
                : isAttendedHomeOrFamiliar ? .home
                : ChildTabStore.shared.isActiveChild(id) ? .child
                : .project
            let backendKind = promptRoute?.backend ?? runningBackendKind ?? effectiveBackendKind
            let effectiveRunModel = promptRoute?.model ?? runModel(for: backendKind)
            let modelName = effectiveRunModel.isEmpty
                ? (currentRunFallback?.model ?? modelSelection.model)
                : effectiveRunModel
            let activeTier = runningTier(on: backendKind)?.rawValue ?? "exact"
            let routingKind = currentRunSmartRouting?.turnKind.rawValue ?? "manual"
            let smartRouted = currentRunSmartRouting?.smartRouted ?? false
            if !currentRunAttempts.isEmpty || currentRunStartedOnBackup {
                let took = currentAttemptStartedAt.map { String(format: "%.1f", now.timeIntervalSince($0)) } ?? "?"
                Log.write("failover-attempt: \(backendKind.rawValue)\(modelName.isEmpty ? "" : " · \(modelName)") \(status) in \(took)s"
                          + " after \(currentRunAttempts.count) failed attempt(s)")
            }
            HarnessTelemetryStore.shared.recordTurn(
                tabID: id,
                tabKind: tabKind,
                backend: backendKind.rawValue,
                model: modelName.isEmpty ? nil : modelName,
                modelTier: activeTier,
                routingKind: routingKind,
                smartRouted: smartRouted,
                inputTokens: turnProfiler?.input,
                cachedTokens: turnProfiler?.cached,
                outputTokens: turnProfiler?.output,
                costUSD: currentRunHasCost && !currentRunCostUnknown ? currentRunCostUSD : nil,
                wallClockMS: Int(now.timeIntervalSince(currentRunStartedAt ?? now) * 1000),
                toolCallCount: turnProfiler?.toolCount,
                // Only failed attempts are recorded, and a failover finishes the turn and resumes on the
                // backup as a new turn, so a switch is counted on the turn that ran on the backup.
                fallbackCount: max(0, currentRunAttempts.count - 1) + (currentRunStartedOnBackup ? 1 : 0),
                fallbackAttempts: currentRunAttempts.map {
                    HarnessFallbackAttempt(backend: $0.backend.rawValue, model: $0.model.isEmpty ? nil : $0.model,
                                           reason: $0.category, durationMS: Int($0.duration * 1000))
                },
                sandboxMode: effectiveSandboxMode,
                sandboxViolationCount: sandboxViolations.count,
                succeeded: status == "succeeded", runID: runID, profile: snapshot?.0,
                backendCompleted: snapshot?.0.backendMS == nil ? nil : turnProfiler?.backendCompleted,
                acceptance: snapshot?.1 ?? .unverified, deferred: status == "interrupted", timestamp: now
            )
        }
    }

    /// Privacy-safe APNs preview for Familiar replies: redacts whenever the turn routed locally,
    /// called a private source (Bitwarden, Mail, Messages, Firefly, Paperless, etc.), or contains
    /// sensitive detectors, so private data never passes through Apple push.
    func familiarCompletionPreview(_ summary: String) -> String {
        let generic = isFamiliar
            ? "Your reply is ready. Open Familiar to read it."
            : "Your reply is ready. Open Cantrip to read it."
        if runningBackendKind == .localModel || activeConsolidationRequiresLocalOnly { return generic }
        if messages.last(where: { $0.role == .assistant })?.consolidatedLocalOnly == true { return generic }
        if let route = messages.last(where: { $0.role == .user })?.privacy?.route,
           route == "local" || route == "redactApprove" {
            return generic
        }
        let contentSettings = PrivacyGate.shared.settings.contentRouting
        if let assistant = messages.last(where: { $0.role == .assistant }) {
            func touchesPrivateSource(_ activity: ToolActivity) -> Bool {
                if !PrivacyContentSources.sources(
                    tool: activity.toolName,
                    input: activity.input ?? activity.terminalCommand,
                    settings: contentSettings
                ).isEmpty {
                    return true
                }
                return activity.children.contains(where: touchesPrivateSource)
            }
            if assistant.activities.contains(where: touchesPrivateSource) {
                return generic
            }
        }
        let scan = PrivacyDetectors.scan(summary)
        if [PrivacyDetector.secret, .ssn, .card, .account].contains(where: { (scan[$0] ?? 0) > 0 }) {
            return generic
        }
        let preview = RemoteCompletion.preview(summary)
        if preview == "The response is ready. Open the tab for details." { return generic }
        return preview
    }

    func cancelRun(reason: String) {
        remoteCompletion = nil
        guard let runID = currentRunID else { return }
        if reason != "superseded by a new run", !isPrivate, !isLocalPrivate {
            recordLastRunOutcome(.init(status: .stopped, finishedAt: Date()))
        }
        var event = RunJournal.Event(
            sessionID: id,
            runID: runID,
            kind: .cancelled
        )
        event.reason = reason
        event.durationMS = currentRunStartedAt.map {
            max(0, Int(Date().timeIntervalSince($0) * 1_000))
        }
        appendRunEvent(event, durable: true)
        recordHarnessTurn(runID, status: "cancelled", at: Date())
        onTurnCompleted?(runID, "cancelled", reason)
        clearCurrentRun()
    }

    func clearCurrentRun() {
        let hadSmartRouting = currentRunSmartRouting?.smartRouted == true
        currentRunID = nil
        currentRunStartedAt = nil
        turnProfiler = nil
        contextCheckpoint = nil
        contextCheckpointOriginal = nil
        contextCheckpointCharacters = nil
        ToolResultNotes.shared.withdraw(tab: id)
        promptMaterials = .init()
        promptRoute = nil
        currentRunMode = nil
        currentRunBackend = nil
        currentRunFallback = nil
        currentRunSmartRouting = nil
        currentRunCostUSD = 0
        currentRunHasCost = false
        currentRunCostUnknown = false
        currentRunOutputTokens = nil
        reportedUsageLimit = nil
        turnEnd = PendingTurnEnd()
        currentRunAttempts = []
        currentAttempt = 0
        runningBackendKind = nil
        activityStartedAt.removeAll()
        journaledChildren.removeAll()
        recordedArtifacts.removeAll()
        currentRunPrompt = nil
        canResume = false
        interruptionAwaitsResume = false
        if hadSmartRouting {
            applyModelSelection()
        }
    }

    static func loadLastRunOutcome(id: UUID) -> LiveStatusRunOutcome? {
        guard let data = UserDefaults.standard.data(forKey: TabDefaults.lastRunOutcome(id)) else { return nil }
        return try? JSONDecoder().decode(LiveStatusRunOutcome.self, from: data)
    }

    func recordLastRunOutcome(_ outcome: LiveStatusRunOutcome) {
        lastRunOutcome = outcome
        if let data = try? JSONEncoder().encode(outcome) {
            UserDefaults.standard.set(data, forKey: TabDefaults.lastRunOutcome(id))
        }
    }

    func clearLastRunOutcome() {
        lastRunOutcome = nil
        UserDefaults.standard.removeObject(forKey: TabDefaults.lastRunOutcome(id))
    }

    @discardableResult
    func enqueue(_ text: String, includesAmbientContext: Bool,
                 replyTo: MessageReplyReference? = nil) -> QueuedPrompt {
        var item = QueuedPrompt(
            text: text,
            includesAmbientContext: includesAmbientContext,
            waitNotice: incomingWaitNotice,
            replyTo: replyTo,
            typedByUser: claimUserText(text)
        )
        incomingWaitNotice = nil
        if item.waitNotice != nil { item = replacingEarlierWaitNotices(with: item) }
        queued.append(item)
        recordQueueEvent(.queueAdded, item: item)
        if item.waitNotice != nil {
            deliverWaitNoticeIntoTurn(item)
        } else {
            scheduleDeliveryAtPause()
        }
        return item
    }


    func restoreDurableState() {
        guard let state = journal?.recoveryState() else { return }
        queued = state.queued.map {
            QueuedPrompt(
                id: $0.id,
                text: $0.text,
                includesAmbientContext: $0.includesAmbientContext,
                waitNotice: $0.waitNotice,
                replyTo: $0.replyTo, queuedAt: $0.queuedAt, typedByUser: $0.typedByUser
            )
        }
        lastJournalRunID = state.lastRunID
        guard let run = state.activeRun else { return }
        restoredRun = run

        currentRunID = run.id
        lastJournalRunID = run.id
        currentRunStartedAt = run.startedAt
        currentRunMode = run.mode
        currentRunBackend = run.backend.flatMap(BackendKind.init(rawValue:))
            ?? run.backends.compactMap { label in
                BackendKind(rawValue: label)
                    ?? label.components(separatedBy: " · ").first.flatMap(BackendKind.init(rawValue:))
            }.first
            ?? (run.mode == .single ? effectiveBackendKind : nil)
        currentAttempt = run.attemptNumber
        currentRunPrompt = run.prompt
        currentRunIncludesAmbientContext = run.includesAmbientContext
        autoResumeSpent = run.attemptNumber > 1
        workdir = run.workdir

        for recovered in run.messages {
            let activities = recovered.activities.map(restoredActivity)
            if let index = messages.firstIndex(where: { $0.id == recovered.id }) {
                // The saved conversation is newer when it carries on from the journal's text: the
                // journal stopped saving (a full disk) while the conversation didn't.
                let saved = messages[index]
                let transcriptIsNewer = saved.text.count > recovered.text.count && saved.text.hasPrefix(recovered.text)
                    && Set(activities.map(\.id)).isSubset(of: saved.activities.map(\.id))
                if !transcriptIsNewer {
                    messages[index].text = recovered.text
                    messages[index].activities = activities
                    messages[index].restoreSteeringNotes()
                }
                messages[index].author = recovered.author
                messages[index].runID = run.id
                messages[index].threadID = messages[index].threadID ?? recovered.threadID
            } else {
                messages.append(ChatMessage(
                    id: recovered.id,
                    role: ChatMessage.Role(rawValue: recovered.role) ?? .assistant,
                    text: recovered.text,
                    activities: activities,
                    author: recovered.author,
                    runID: run.id,
                    threadID: recovered.threadID
                ))
            }
        }
        if !messages.contains(where: { $0.runID == run.id && $0.role == .user }) {
            var recoveredPrompt = ChatMessage(role: .user, text: run.prompt, runID: run.id)
            recoveredPrompt.automatedNotice = AutomatedNotice.metadata(from: run.prompt)
            messages.append(recoveredPrompt)
        }

        let lost = run.lastInterruptionReason.flatMap { $0.hasPrefix(RunJournal.lostReason) ? $0 : nil }
        var interruptionMessage = lost ?? (run.lastInterruptionReason == RunJournal.gracefulRestartReason
            ? "Run paused for Cantrip graceful restart. Its partial output, completed steps, and queue were restored."
            : "Run interrupted when Cantrip exited. Its partial output, completed steps, and queue were restored.")
        if let missing = run.missingHistory {
            interruptionMessage += " " + missing + " Check what already happened before repeating anything."
        }
        for message in messages where message.runID == run.id {
            for activity in message.activities {
                recordActivity(activity, messageID: message.id)
            }
        }
        let moved = run.lastInterruptionReason == RunJournal.moveReason
        if run.lastInterruptionReason != RunJournal.gracefulRestartReason, !moved, lost == nil {
            recordInterruption(RunJournal.exitInterruptionReason)
        }
        if !moved || run.missingHistory != nil, !messages.contains(where: { $0.runID == run.id && $0.text == interruptionMessage }) {
            appendRunMessage(ChatMessage(
                role: .error,
                text: interruptionMessage,
                runID: run.id
            ))
        }
        canResume = run.mode == .single && currentRunBackend != nil
        if canResume, run.stoppedOnFailure && !runsUnattended {
            interruptionAwaitsResume = true
        }
        persistTranscript()
        Log.write(
            "run-journal: restored \(run.mode.rawValue) run \(run.id.uuidString.prefix(8))"
                + " with \(run.messages.count) messages and \(queued.count) queued"
        )
    }

    /// What the journal records for this update of `activity`. A subagent's activity carries every
    /// step it has run, and each new step resends all of them: after the first record, only the
    /// steps that changed are written (`childrenDelta`), so the journal grows with the steps rather
    /// than with their square (one 8-hour turn wrote 24.5 GB). Replay merges them back.
    func journalRecord(for activity: ToolActivity) -> RunJournal.Activity {
        let full = journalActivity(activity)
        guard !full.children.isEmpty else { return full }
        var prints: [String: Int] = [:]
        for child in full.children { prints[child.id] = child.hashValue }
        let previous = journaledChildren.updateValue(prints, forKey: activity.id)
        guard let previous else { return full }
        return full.withChildren(full.children.filter { previous[$0.id] != prints[$0.id] }, delta: true)
    }

    func journalActivity(_ activity: ToolActivity) -> RunJournal.Activity {
        RunJournal.Activity(
            id: activity.id,
            title: activity.title,
            toolName: activity.toolName,
            state: journalState(activity.state),
            input: activity.input,
            output: activity.output,
            fileChanges: activity.fileChanges.map {
                RunJournal.FileChange(id: $0.id, path: $0.path, diff: $0.diff)
            },
            terminalCommand: activity.terminalCommand,
            children: activity.children.map(journalActivity)
        )
    }

    func restoredActivity(_ activity: RunJournal.Activity) -> ToolActivity {
        let toolActivity = ToolActivity(
            id: activity.id,
            title: activity.title,
            toolName: activity.toolName,
            state: restoredActivityState(activity.state),
            input: activity.input,
            output: activity.output,
            fileChanges: activity.fileChanges.map {
                ToolFileChange(id: $0.id, path: $0.path, diff: $0.diff)
            },
            terminalCommand: activity.terminalCommand,
            children: activity.children.map(restoredActivity)
        )
        return AntigravitySubagentTranscript.enriched(toolActivity)
    }

    func restoredActivityState(_ state: String) -> ToolActivityState {
        switch state {
        case "succeeded": return .succeeded
        case "cancelled": return .cancelled
        case "failed": return .failed
        default: return .failed
        }
    }

    func journalState(_ state: ToolActivityState) -> String {
        switch state {
        case .running: return "running"
        case .succeeded: return "succeeded"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

}
