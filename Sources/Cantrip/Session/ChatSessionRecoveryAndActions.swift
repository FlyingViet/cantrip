import Foundation
import Combine

@MainActor
extension ChatSession {
    // MARK: - Resume after an interrupted run

    /// A run died mid-flight (watchdog timeout or backend failure). Record the error, then pause
    /// on it until the user taps Continue there. Tabs nobody watches (child tabs, Home handoffs)
    /// wait out network drops and auto-resume once instead, then pause the same way.
    /// `end` is the backend's stated reason, or Cantrip's own for a turn it stopped itself.
    func handleRunInterruption(errorText: String, end stated: TurnEnd? = nil) {
        let end = stated ?? .stated(nil, message: errorText)
        /// What the tab shows for this failure, with its reason.
        func failure(_ text: String) -> ChatMessage {
            var message = ChatMessage(role: .error, text: text)
            message.turnEnd = end
            return message
        }
        // A sign-in error is remembered on the backend's status and checked right away
        // (skip when Privacy Gate routed the turn locally so local errors don't blame cloud).
        if !isLocalPrivate, privacyRoutedBackend == nil, let kind = runningBackendKind ?? currentRunBackend {
            BackendStatusMonitor.shared.runFailed(kind, message: errorText, end: end)
        }
        // Orphan any late events from the dead run (a backend can emit a
        // trailing .done/.failure after the first failure) and make sure
        // its process is really gone before a resume relaunches it.
        streamGeneration += 1
        if councilRunning {
            cancelCouncilBackends()
            councilRunning = false
        }
        activeBackend.cancel()
        finalizeRunningActivities(as: .failed)
        if let correction = cantripHomeCorrection {
            // The reply already finished and its valid blocks are saved; only Cantrip's block
            // correction failed. Never resume (that would repeat the request's side effects):
            // keep the reply and its original refusals.
            Log.write("home: block correction failed: \(errorText.prefix(160))")
            completeRun(status: "succeeded", summary: correction.prefix)
            finishStream()
            return
        }
        if isConsolidatingAgentReports {
            // Individual agent cards are already visible; record any outage/limit for subsequent turns
            // without pausing the user's queue or retrying in a loop.
            if allowsCloudFailover, let kind = runningBackendKind ?? currentRunBackend, kind != .localModel {
                recordFailureInTracker(kind: kind, model: runModel(for: kind), end: end, report: reportedUsageLimit)
            }
            reportedUsageLimit = nil
            Log.write("agent-consolidation: failed: \(errorText.prefix(160))")
            appendRunMessage(failure("Could not consolidate agent summaries: \(errorText)"))
            completeRun(status: "failed", summary: errorText)
            finishStream()
            return
        }
        let resumable = currentRunPrompt != nil && lastRunHadProgress
        let failover = automaticFailover(after: errorText, end: end)
        recordInterruption(errorText, end: end)
        let failedKind = runningBackendKind ?? currentRunBackend
        switch failover {
        case .switchTo(let fallback, let isUsageLimit, let failedLabel):
            let run = backupRun(fallback)
            let note: String
            if fallback.kind == failedKind, let tier = run.tier {
                note = errorText + "\n\nContinuing this task on the next \(tier.label) model: \(run.label)."
            } else if isUsageLimit {
                note = errorText + "\n\nContinuing this task with \(run.label) (Settings ▸ Usage limit fallbacks)."
            } else {
                note = errorText + "\n\nContinuing this task with \(run.label) (fallback after \(failedLabel) error)."
            }
            appendRunMessage(failure(note))
            if let fallbackKind = fallback.kind {
                Log.write("resume: \(failedLabel) \(isUsageLimit ? "hit its usage limit" : "failed") — continuing on \(run.label)")
                if fallbackKind == .antigravity, let source = failedKind, source != .antigravity, run.tier == nil {
                    antigravity.fallbackSourceModel = sourceModelName(for: source)
                }
                currentRunBackend = fallbackKind
                currentRunFallback = fallback
                interruptionAwaitsResume = false
                finishStream(dequeue: false, notify: false) { [weak self] in
                    self?.scheduleAutoResume(reason: isUsageLimit ? "usage-limit-fallback" : "outage-fallback")
                }
                return
            }
        case .exhausted(let summary):
            appendRunMessage(failure(summary))
            if isCantripHomeRun || isCantripHomeBackground || runsUnattended {
                completeRun(status: "failed", summary: summary)
                finishStream()
            } else {
                Log.write("resume: all configured fallbacks failed — waiting for Continue")
                pauseUntilContinued()
            }
            return
        case .none:
            appendRunMessage(failure(errorText))
        }
        if !runsUnattended, !isCantripHomeBackground, currentRunPrompt != nil, currentRunMode == .single,
           journalError == nil {
            // Retrying by itself could land after queued messages that already started; the user
            // picks the moment instead, and the queue waits behind the failed task until then.
            Log.write("resume: run failed — waiting for Continue on its message")
            pauseUntilContinued()
            return
        }
        if waitForNetworkThenResume(after: end) { return }
        guard resumable else {
            completeRun(status: "failed", summary: errorText)
            finishStream()
            return
        }
        if isCantripHomeRun, autoResumeSpent || journalError != nil {
            // A hidden background run has no Resume button: it ends here as failed.
            completeRun(status: "failed", summary: errorText)
            finishStream()
            return
        }
        if !autoResumeSpent {
            autoResumeSpent = true
            // Queue waits for the resumed run; no notification/speech for
            // an interruption we're about to retry silently.
            Log.write("resume: run interrupted — auto-resuming")
            finishStream(dequeue: false, notify: false) { [weak self] in
                self?.scheduleAutoResume()
            }
        } else {
            pauseUntilContinued()
        }
    }

    /// Ends the failed run waiting for Continue (or Resume); the queue stays put.
    func pauseUntilContinued() {
        interruptionAwaitsResume = true
        // Surface Continue only after the SIGTERM → SIGKILL escalation window, so a fast click
        // can't relaunch the CLI session while the hung process is still dying.
        finishStream(dequeue: false) { [weak self] in
            guard let self else { return }
            let generation = self.streamGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self, !self.isStreaming,
                      self.streamGeneration == generation else { return }
                self.canResume = true
                if !self.queued.isEmpty, !self.runsUnattended {
                    self.deliveryStatus = Self.pausedQueueStatus
                }
            }
        }
    }

    static let pausedQueueStatus = "Queued messages wait for the task that stopped on an error."
        + " Tap Continue on it, or Send now on a queued message to skip it."

    /// Nobody is watching this tab's runs: a child tab, or a tab working on a Home handoff.
    var runsUnattended: Bool {
        currentRunPrompt?.hasPrefix("(Handed off by") == true
            || ChildTabStore.shared.isActiveChild(id)
            || CantripHomeDelegations.shared.allHandoffs.contains { $0.isActive && $0.tabID == id }
    }

    /// A failed run that stopped on the user's watch holds the queue until Continue or Send now.
    var queueHeldByFailedRun: Bool {
        interruptionAwaitsResume && !runsUnattended
    }

    /// Why this tab's queue won't start by itself once the current work ends (nil when it will): the
    /// user stopped it, a failed run holds it for Continue, it waits for an active `cantrip schedule wait`,
    /// or it waits for the network. Its items are in the run journal and the hold is saved too, so a
    /// restart keeps both as they are.
    var queueHoldReason: String? {
        guard !queued.isEmpty else { return nil }
        if queuePaused { return "queue stopped" }
        if queueHeldByFailedRun { return "queue waiting for Continue" }
        if drainWaitsForNetwork { return "queue waiting for the network" }
        if holdsQueueForActiveWaits, !queued.contains(where: { runsDuringActiveWaits($0) || isPastWaitHold($0) }) {
            let waits = activeWaits
            if let first = waits.first {
                return waits.count == 1
                    ? "waiting on “\(first.title)”"
                    : "waiting on \(waits.count) active waits"
            }
        }
        return nil
    }

    static let activeWaitQueueStatusPrefix = "Waiting for "
    static let activeWaitQueueStatusSuffix = " to finish before starting queued work."

    static func activeWaitQueueStatus(for waits: [RegisteredWait]) -> String {
        if waits.count == 1, let first = waits.first {
            let title = first.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                return "\(activeWaitQueueStatusPrefix)“\(title)”\(activeWaitQueueStatusSuffix)"
            }
            return "\(activeWaitQueueStatusPrefix)this tab's active wait\(activeWaitQueueStatusSuffix)"
        }
        return "\(activeWaitQueueStatusPrefix)\(waits.count) active waits\(activeWaitQueueStatusSuffix)"
    }

    static func isActiveWaitQueueStatus(_ status: String?) -> Bool {
        guard let status else { return false }
        return status.hasPrefix(activeWaitQueueStatusPrefix) && status.hasSuffix(activeWaitQueueStatusSuffix)
    }

    /// True when this tab is idle (no streaming turn or pending user input) with an active registered wait.
    var isWaitingOnActiveWait: Bool {
        pendingInputs.isEmpty && !isStreaming && hasQueueHoldingActiveWaits
    }

    /// Concise user-facing summary of this tab's active registered wait(s), including deadline if set.
    var activeWaitSummary: String? {
        let waits = queueHoldingActiveWaits
        guard !waits.isEmpty else { return nil }
        let untilText: String
        if waits.count == 1, let until = waits[0].until {
            untilText = " · until \(HomeUpcoming.clock(until))"
        } else if waits.count > 1, let earliest = waits.compactMap(\.until).min() {
            untilText = " · until \(HomeUpcoming.clock(earliest))"
        } else {
            untilText = ""
        }
        if waits.count == 1 {
            let title = waits[0].title.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? "Waiting on an active wait\(untilText)" : "Waiting on “\(title)”\(untilText)"
        }
        return "Waiting on \(waits.count) waits\(untilText)"
    }

    /// Called by `HomeUpcoming` whenever a wait owned by this tab is registered, finished, or
    /// cancelled: keeps remote snapshots fresh, unblocks held queued work when no active waits
    /// remain, and updates `deliveryStatus` / auto-fork planning while waits are running.
    func handleActiveWaitsChanged() {
        guard holdsQueueForActiveWaits else {
            if Self.isActiveWaitQueueStatus(deliveryStatus) {
                deliveryStatus = nil
                remoteQueueRevision = UUID()
                objectWillChange.send()
            }
            return
        }
        remoteQueueRevision = UUID()
        objectWillChange.send()
        // A wait can change without a message or streaming transition. Publish its
        // deadline (or removal) before the next status read, not on the next main-loop tick.
        RemoteControlServer.notifySessionMutated(self)
        let waits = activeWaits
        if waits.isEmpty {
            if Self.isActiveWaitQueueStatus(deliveryStatus) {
                deliveryStatus = nil
            }
            if !isStreaming, !queued.isEmpty {
                drainQueue()
            }
        } else if !isStreaming, !queued.isEmpty, !queued.contains(where: { runsDuringActiveWaits($0) || isPastWaitHold($0) }),
                  !queuePaused, !queueHeldByFailedRun, !hasRestoredInterruptedRun,
                  !autoResumePending, !awaitsLaunchResume, !childMergeHold {
            deliveryStatus = Self.activeWaitQueueStatus(for: waits)
            scheduleQueuePlanning()
            onQueuePlansChanged?(self)
        }
    }

    /// Work a restart would interrupt or lose, so a staged update waits for it: a running turn or
    /// shell command, or a queue that will start by itself. A held queue (`queueHoldReason`) doesn't
    /// count, since it could wait indefinitely and a restart keeps it. A queue waiting because run
    /// history can't be saved does: its items aren't in the journal yet (it goes once that recovers).
    var holdsRestart: Bool {
        isStreaming || shell.isRunning || !pendingAgentConsolidations.isEmpty
            || (!queued.isEmpty && queueHoldReason == nil)
    }

    /// Whether the interrupted run got anywhere (tool steps or partial
    /// text). A run that died before doing anything isn't "resumable" —
    /// there are no previous steps to pick up from.
    /// Why a turn that just finished counts as failed: it ended with no reply text, no reasoning,
    /// no tool call, and the backend reported 0 output tokens, so it never did anything (a CLI that
    /// exited before starting, a session it couldn't open). It fails like any backend error, so the
    /// user sees it and the fallback order applies, instead of a successful empty reply. Nil when
    /// the turn produced something or its backend reported no token counts; local slash commands
    /// (`/compact`, …) may legitimately say nothing.
    func emptyTurnFailure() -> String? {
        guard let runID = currentRunID, cantripHomeCorrection == nil, !councilRunning,
              currentRunPrompt?.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") != true else { return nil }
        let silent = messages.allSatisfy { message in
            message.runID != runID || message.role != .assistant
                || (message.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && message.thinking.isEmpty && message.activities.allSatisfy { $0.toolName == SteeringNote.toolName })
        }
        guard silent, currentRunOutputTokens == 0, (turnProfiler?.toolCount ?? 0) == 0 else { return nil }
        let kind = runningBackendKind ?? currentRunBackend
        let model = kind.map { runModel(for: $0) } ?? ""
        let label = kind.map { model.isEmpty ? $0.rawValue : "\($0.rawValue) · \(settings.fallbackModelLabel($0, model))" }
            ?? "The backend"
        Log.write("empty-turn: \(label) finished with no text, tool calls or output tokens")
        return "\(label) finished without an answer: no text, no tool calls and 0 output tokens."
    }

    var lastRunHadProgress: Bool {
        messages.contains { message in
            message.runID == currentRunID && message.role == .assistant
                && (!message.activities.isEmpty || !message.text.isEmpty)
        }
    }

    func sourceModelName(for kind: BackendKind) -> String? {
        switch kind {
        case .claudeCode:
            let m = claudeCode.modelOverride ?? settings.claudeModel
            return m.isEmpty ? "claude-sonnet" : m
        case .copilot:
            let m = (copilot as? CopilotBackend)?.modelOverride ?? settings.effectiveCopilotModel ?? ""
            return m.isEmpty ? "copilot" : m
        case .codex:
            let m = codex.modelOverride ?? settings.codexModel
            return m.isEmpty ? (settings.codexAvailableModels.first { $0.isDefault }?.id ?? "codex") : m
        case .acp:
            return acp.resolvedProfile()?.name ?? "acp"
        default:
            return nil
        }
    }

    enum FailoverDecision {
        case switchTo(entry: FallbackEntry, isUsageLimit: Bool, failedLabel: String)
        case exhausted(summary: String)
        case none
    }

    @discardableResult
    func recordFailureInTracker(kind: BackendKind, model: String, end: TurnEnd,
                                report initialReport: UsageLimitReport?) -> BackendFailureKind {
        var report = initialReport
        let online = NetworkMonitor.shared.isOnline
        let classification = BackendFailoverClassifier.classify(
            end,
            usageLimitReport: report,
            isOnline: online,
            failClosed: true
        )
        switch classification {
        case .usageLimit:
            if report == nil, kind == .antigravity,
               let scoped = UsageTracker.shared.antigravityLimit(forModel: model) {
                report = scoped
            }
            if report == nil {
                Log.write("usage-limit: \(kind.rawValue) reported no window (\(end.code ?? "wording only")): \(end.message.prefix(120))")
            }
            BackendLimitTracker.shared.markLimited(kind, model: model, message: end.message, report: report)
            return .usageLimit(report)
        case .modelUnavailable(let reason):
            BackendLimitTracker.shared.markOutage(kind, model: model, modelSpecific: true, reason: reason)
            return .modelUnavailable(reason: reason)
        case .providerOutage(let reason):
            let cooldown = BackendFailoverClassifier.outageCooldown(for: end, isOnline: online)
            if cooldown != nil { Log.write("failover: \(kind.rawValue) failed with an unrecognised error: \(reason.prefix(120))") }
            BackendLimitTracker.shared.markOutage(
                kind, model: model, modelSpecific: false, reason: reason,
                cooldown: cooldown ?? BackendLimitTracker.defaultOutageCooldown)
            return .providerOutage(reason: reason)
        case .nonFailover:
            return .nonFailover
        }
    }

    /// Classifies a backend failure (usage limit, model-unavailable error, HTTP 5xx, CLI crash,
    /// timeout, auth failure, or upstream outage while online), records cooldown state app-wide,
    /// and picks the next healthy fallback strictly in configured fallback-model order.
    func automaticFailover(after errorText: String, end stated: TurnEnd? = nil) -> FailoverDecision {
        let end = stated ?? .stated(nil, message: errorText)
        let report = reportedUsageLimit
        reportedUsageLimit = nil
        guard allowsCloudFailover,
              let failedKind = runningBackendKind ?? currentRunBackend else { return .none }
        let model = runModel(for: failedKind)
        let attemptedLabel = model.isEmpty ? failedKind.rawValue
            : "\(failedKind.rawValue) · \(settings.fallbackModelLabel(failedKind, model))"
        let failureKind = recordFailureInTracker(kind: failedKind, model: model, end: end, report: report)
        guard failureKind != .nonFailover else { return .none }
        let isUsageLimit: Bool
        if case .usageLimit = failureKind { isUsageLimit = true } else { isUsageLimit = false }
        let shortError = BackendFailoverClassifier.shortReason(errorText)
        let duration = currentAttemptStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let category = FailoverAttempt.category(failureKind, end: end)
        currentRunAttempts.append(FailoverAttempt(backend: failedKind, model: model, label: attemptedLabel, reason: shortError,
                                                  category: category, duration: duration))
        Log.write("failover-attempt: \(attemptedLabel) failed (\(category)) after \(String(format: "%.1f", duration))s: \(shortError.prefix(120))")
        guard currentRunPrompt != nil, currentRunMode == .single, !councilMode, journalError == nil else {
            return .none
        }

        // For model-specific failures (e.g. a single retired/unavailable model or scoped quota) on a
        // tier run, try the tier's next offered model on the same backend first, unless the whole
        // backend is blocked.
        let wholeBackendBlocked = BackendLimitTracker.shared.routingBlock(failedKind) != nil
        if !wholeBackendBlocked, let tier = runningTier(on: failedKind) {
            let next = settings.resolveTier(tier, on: failedKind)
            let nextKey = FallbackEntry(backend: failedKind.rawValue, model: next.model)
            if !next.model.isEmpty, next.model != model,
               !attemptedTargetKeys.contains(nextKey),
               BackendLimitTracker.shared.routingBlock(failedKind, model: next.model) == nil {
                return .switchTo(entry: FallbackEntry(backend: failedKind.rawValue, model: tier.rawValue),
                                 isUsageLimit: isUsageLimit, failedLabel: attemptedLabel)
            }
        }

        if let nextEntry = BackendFallback.next(after: failedKind, model: model, chain: fallbackChain,
                                                homeRun: isCantripHomeBackground, excluding: attemptedTargetKeys,
                                                model: chainModel, fits: fitsConversation, lastResort: true) {
            return .switchTo(entry: nextEntry, isUsageLimit: isUsageLimit, failedLabel: attemptedLabel)
        }

        // No healthy fallback remains. If we tried multiple subscriptions/models OR had configured
        // fallbacks that were all already skipped, surface a clear structured summary of every
        // attempt and skipped fallback.
        guard currentRunAttempts.count > 1 || !fallbackChain.isEmpty else { return .none }
        var lines: [String] = []
        if currentRunAttempts.count > 1 {
            lines.append("All configured backends failed:")
            for (idx, attempt) in currentRunAttempts.enumerated() {
                lines.append("\(idx + 1). \(attempt.label): \(attempt.reason)")
            }
        } else {
            lines.append(errorText)
        }
        let skippedNotes = skippedFallbackSummaries(excluding: attemptedTargetKeys)
        if !skippedNotes.isEmpty {
            lines.append("Fallbacks unavailable: " + skippedNotes.joined(separator: "; "))
        }
        let modelNotes = modelLimitNotes()
        if !modelNotes.isEmpty {
            lines.append("Model limits: " + modelNotes.joined(separator: " · "))
        }
        if currentRunAttempts.count == 1 && skippedNotes.isEmpty {
            return .none
        }
        return .exhausted(summary: lines.joined(separator: "\n"))
    }

    func skippedFallbackSummaries(excluding tried: Set<FallbackEntry>) -> [String] {
        var notes: [String] = []
        for entry in fallbackChain {
            guard let kind = entry.kind else { continue }
            let model = chainModel(kind, entry.model)
            let key = FallbackEntry(backend: kind.rawValue, model: model)
            if tried.contains(key) || tried.contains(FallbackEntry(backend: kind.rawValue, model: entry.model)) {
                continue
            }
            let label = backupRun(entry).label
            if isCantripHomeBackground && kind == .copilotRemote {
                notes.append("\(label) (skipped for unattended Home runs)")
            } else if let block = BackendLimitTracker.shared.routingBlock(kind, model: model) {
                switch block {
                case .signedOut:
                    notes.append("\(label) (signed out)")
                case .usageLimit(let until):
                    notes.append("\(label) (usage limit until \(BackendFallback.untilLabel(until)))")
                case .outage(let state):
                    notes.append("\(label) (unavailable until \(BackendFallback.untilLabel(state.until)): \(state.reason))")
                }
            }
        }
        return notes
    }

    /// Backwards-compatible wrapper for existing callers/tests.
    func usageLimitFallback(after errorText: String) -> FallbackEntry? {
        if case .switchTo(let entry, _, _) = automaticFailover(after: errorText) { return entry }
        return nil
    }

    /// Error text a dropped or flaky connection produces (Node, URLSession and DNS failures).
    static func isNetworkError(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return ["fetch failed", "enotfound", "econnreset", "econnrefused", "etimedout", "eai_again",
                "enetunreach", "ehostunreach", "enetdown", "getaddrinfo", "socket hang up",
                "network error", "network is unreachable", "network connection", "offline",
                "connection reset", "connection was lost", "could not connect to the server", "und_err"]
            .contains { lowered.contains($0) }
    }

    /// A dropped network ends a run with an error that isn't the task's fault. Rather than failing
    /// the run (and starting the queue behind it, which would fail too), wait until the network is
    /// back, then continue the same run. Returns false when this failure isn't a network one.
    func waitForNetworkThenResume(after end: TurnEnd) -> Bool {
        let offline = !NetworkMonitor.shared.isOnline
        // A local model server needs no internet, and hidden Home runs have their own retry.
        let localModel = isLocalPrivate || (runningBackendKind ?? currentRunBackend) == .localModel
        guard offline || end.reason == .network || Self.isNetworkError(end.message), !localModel,
              !isCantripHomeRun, !isCantripHomeBackground,
              networkRetries < Self.networkRetryDelays.count,
              currentRunPrompt != nil, currentRunMode == .single, !councilMode,
              journalError == nil else { return false }
        let delay = offline ? 0 : Self.networkRetryDelays[networkRetries]
        networkRetries += 1
        interruptionAwaitsResume = false
        Log.write("resume: run interrupted by the network (\(offline ? "offline" : "connection error"));"
                  + " resuming when it's back, attempt \(networkRetries)")
        finishStream(dequeue: false, notify: false) { [weak self] in
            guard let self else { return }
            // Set only once the resume is really scheduled (a failed journal flush skips this).
            self.autoResumePending = true
            let generation = self.streamGeneration
            self.deliveryStatus = offline
                ? "Offline. Cantrip continues this task when the network is back."
                : "Connection problem. Cantrip continues this task in \(Int(delay)) seconds."
            self.resumeWhenOnline(generation: generation, after: delay)
        }
        return true
    }

    func resumeWhenOnline(generation: Int, after delay: TimeInterval, reason: String? = nil,
                                  waitsForNetwork: Bool = true) {
        let resume = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.isStreaming, self.streamGeneration == generation,
                      self.autoResumePending else { return }
                // The network dropped again during the delay: keep waiting.
                guard !waitsForNetwork || NetworkMonitor.shared.isOnline else {
                    self.deliveryStatus = "Offline. Cantrip continues this task when the network is back."
                    return self.resumeWhenOnline(generation: generation, after: 0, reason: reason)
                }
                self.autoResumePending = false
                self.deliveryStatus = nil
                self.performResume(auto: true, reason: reason)
            }
        }
        waitsForNetwork ? NetworkMonitor.shared.whenOnline(resume) : resume()
    }

    /// Cantrip relaunched while there was work in this tab: the run it was in the middle of
    /// and messages queued behind it.
    var hasRestoredWork: Bool {
        guard !isPrivate, !isCantripHomeBackground, journalError == nil else { return false }
        return (restoredRun != nil && canResume) || !queued.isEmpty
    }

    /// After a relaunch, continues the run Cantrip quit in the middle of, then the queue behind
    /// it, instead of leaving both waiting for the user. Waits for the network when offline.
    /// The tab shows the pending resume at once; the work itself starts after `delay`.
    /// `moved`: another device ran it until now, so it isn't one more relaunch.
    func continueAfterLaunch(after delay: TimeInterval = 0, moved: Bool = false) {
        guard hasRestoredWork, !isStreaming, !autoResumePending, !ClusterRunner.mustWait(id) else { return }
        if let run = restoredRun, canResume, currentRunID == run.id {
            // A run that had failed was waiting for Continue; relaunching doesn't retry it.
            guard !run.stoppedOnFailure || runsUnattended else {
                Log.write("resume: run \(run.id.uuidString.prefix(8)) stopped on an error; waiting for Continue")
                interruptionAwaitsResume = true
                return
            }
            let moved = moved || run.lastInterruptionReason == RunJournal.moveReason
            guard moved || run.launchResumes < Self.launchResumeLimit else {
                Log.write("resume: run \(run.id.uuidString.prefix(8)) already resumed after"
                          + " \(run.launchResumes) relaunches; waiting for Resume")
                return
            }
            restoredRun = nil
            canResume = false
            autoResumePending = true
            deliveryStatus = moved ? "Continuing the task on this device…" : "Continuing the task that was running when Cantrip quit…"
            Log.write("resume: continuing run \(run.id.uuidString.prefix(8)) after \(moved ? "a move" : "relaunch")")
            let localModel = isLocalPrivate || currentRunBackend == .localModel
            resumeWhenOnline(generation: streamGeneration, after: delay,
                             reason: moved ? RunJournal.moveResumeReason : RunJournal.launchResumeReason, waitsForNetwork: !localModel)
        } else if !canResume, restoredRun == nil, !queued.isEmpty {
            let generation = streamGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.streamGeneration == generation, !self.isStreaming else { return }
                Log.write("queue: sending \(self.queued.count) message(s) queued before Cantrip relaunched")
                self.drainQueue()
            }
        }
    }

    /// Delay so the killed backend process fully dies before the
    /// replacement launches — must outlast the backends' 3s SIGTERM →
    /// SIGKILL escalation so a hung process can't race the new stream.
    func scheduleAutoResume(reason: String? = nil) {
        let generation = streamGeneration
        // Set only once a resume is really scheduled (a failed journal flush skips this).
        autoResumePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.autoResumeDelay) { [weak self] in
            guard let self else { return }
            self.autoResumePending = false
            guard !self.isStreaming, self.streamGeneration == generation else {
                // Nothing resumes after all; handoffs re-read the tab and settle.
                self.objectWillChange.send()
                return
            }
            self.performResume(auto: true, reason: reason)
        }
    }

    /// Manual entry point (Resume button).
    func resumeInterrupted() {
        performResume(auto: false)
    }

    /// Error messages that offer Continue: each failed run's last message, when nothing in that
    /// run came after it. The current run continues as itself; an earlier one (queued work went
    /// ahead of it, or a new message replaced it) continues as a new run.
    var continuableMessageIDs: Set<UUID> {
        guard !isStreaming, !autoResumePending, !isCantripHomeBackground, journalError == nil else { return [] }
        let start = (messages.lastIndex { $0.role == .freshStart }).map { $0 + 1 } ?? 0
        // A run already continued as a new run offers Continue on that run's message instead.
        let continued = Set(messages.compactMap(\.continuesRunID))
        var last: [UUID: ChatMessage] = [:]
        var lastError: [UUID: UUID] = [:]
        for message in messages[start...] {
            guard let run = message.runID, !continued.contains(run),
                  !(message.role == .assistant && message.text.isEmpty && message.activities.isEmpty) else { continue }
            last[run] = message
            if message.role == .error { lastError[run] = message.id }
        }
        return Set(last.compactMap { run, message in
            if run == currentRunID, interruptionAwaitsResume || restoredRun != nil {
                // Same-run resume, once the dying backend process is gone. A run restored after
                // relaunches keeps its one exit notice, with earlier resumes after it.
                return canResume ? lastError[run] : nil
            }
            guard message.role == .error, let original = originalPrompt(ofRun: run), !original.hasPrefix("!"),
                  original != "/login github" else { return nil }
            return message.id
        })
    }

    /// Continue on a failed run's message (`continuableMessageIDs`). Returns why it can't.
    @discardableResult
    func continueFailedRun(from messageID: UUID, includesAmbientContext: Bool) -> String? {
        guard !isStreaming else { return "Wait for the current task to finish, then tap Continue." }
        guard !ClusterRunner.mustWait(id) else { return "This tab waits for the main device to say that it still runs here. Tap Continue again in a moment." }
        guard continuableMessageIDs.contains(messageID),
              let run = messages.first(where: { $0.id == messageID })?.runID else {
            return "That task can't be continued anymore."
        }
        let localModel = isLocalPrivate || (run == currentRunID ? currentRunBackend : effectiveBackendKind) == .localModel
        guard localModel || NetworkMonitor.shared.isOnline else {
            return "The Mac is offline. Tap Continue once the network is back."
        }
        if run == currentRunID, canResume {
            performResume(auto: false)
            return nil
        }
        guard let original = originalPrompt(ofRun: run) else { return "That task can't be continued anymore." }
        Log.write("resume: continuing earlier failed run \(run.uuidString.prefix(8)) as a new run")
        send(Self.resumePrompt, preamble: resumePreamble(original: original, runs: runChain(endingAt: run)),
             includesAmbientContext: includesAmbientContext, consumesStagedContext: false,
             continuing: (run, original))
        return nil
    }

    /// The run and the earlier failed runs it continued, oldest first.
    func runChain(endingAt run: UUID) -> [UUID] {
        var chain = [run]
        while chain.count < 20,
              let earlier = messages.first(where: { $0.runID == chain[0] && $0.role == .user })?.continuesRunID,
              !chain.contains(earlier) {
            chain.insert(earlier, at: 0)
        }
        return chain
    }

    /// The request a run (or the run it continued) started with.
    func originalPrompt(ofRun run: UUID) -> String? {
        // A shell or script run leaves the last model request in `currentRunPrompt`.
        if run == currentRunID, currentRunMode == .single, let currentRunPrompt { return currentRunPrompt }
        let first = runChain(endingAt: run).first.flatMap { root in
            messages.first { $0.runID == root && $0.role == .user }
        }
        guard let first, first.continuesRunID == nil, first.text != Self.resumePrompt else { return nil }
        return first.text
    }

    func resumePreamble(original: String, runs: [UUID], moved: Bool = false) -> String {
        let steps = interruptedStepSummary(runs: runs)
        // A handoff's constraints and acceptance checks can follow a long context section.
        let limit = moved || steps == nil || Self.extractHandoffHeader(from: original) != nil ? 16_000 : 2_000
        var preamble = (moved ? "(This tab moved to another device while you worked on my request."
            : "(My previous request was interrupted mid-run and cancelled.")
            + " Original request: \"\(original.prefix(limit))\""
        if let steps {
            preamble += "\nSteps already taken before the interruption:\n\(steps)"
        }
        if let context = interruptedUserContext(runs: runs) { preamble += "\n\n\(context)" }
        if let notes = steeringNotesForResume(runs: runs) { preamble += "\n\n\(notes)" }
        if let checkpoint = latestContextCheckpoint(runs: runs) {
            preamble += "\n\nYour last checkpoint in that run, written before Cantrip replaced its context:\n\(checkpoint)"
        }
        preamble += "\nResume that task from where it left off: verify which steps already completed, then continue — don't redo finished work or start over.)"
        return preamble
    }

    func performResume(auto: Bool, reason: String? = nil) {
        guard !isStreaming, !ClusterRunner.mustWait(id), let original = currentRunPrompt else { return }
        canResume = false
        interruptionAwaitsResume = false
        var preamble = resumePreamble(original: original, runs: currentRunID.map(runChain(endingAt:)) ?? [], moved: reason == RunJournal.moveResumeReason)
        // A resumed run gets no other tab notes, but its folder may be new and its last steps missing.
        if let note = ClusterRunner.contextNote(for: id) { preamble = "\(note)\n\n\(preamble)" }
        Log.write("resume: \(auto ? "auto" : "manual") resume of interrupted run")
        recordResumeAttempt(reason: reason ?? (auto ? "automatic-resume" : "manual-resume"))
        send(
            Self.resumePrompt,
            preamble: preamble,
            isResume: true,
            includesAmbientContext: currentRunIncludesAmbientContext
        )
    }

    /// Backends with native session state (--resume / exec resume) carry
    /// interrupted-turn context themselves; stateless ones need the
    /// harness to inject it.
    var backendKeepsSession: Bool {
        if isLocalPrivate { return false }
        switch currentRunBackend ?? effectiveBackendKind {
        case .claudeCode, .codex, .antigravity, .acp: return true
        // copilotRemote keeps its ACP session while the app runs, but an
        // interrupted turn's context isn't replayable — inject like the
        // other stateless backends.
        case .copilot, .copilotRemote, .localModel: return false
        }
    }

    /// Work log of the interrupted turn, for backends without native
    /// session resume (Copilot, local models). Claude Code and Codex
    /// already recover full detail via --resume/exec resume.
    func interruptedStepSummary(runs: [UUID]? = nil) -> String? {
        // Only the interrupted turn itself (and the failed runs it continues) — an earlier
        // turn's steps would misrepresent what "was already done" for this task.
        let runs = runs ?? currentRunID.map { [$0] } ?? []
        guard !runs.isEmpty else { return nil }
        var recent: [ToolActivity] = []
        for message in messages.reversed() where message.role == .assistant && message.runID.map(runs.contains) == true {
            recent.append(contentsOf: message.activities.reversed().prefix(30 - recent.count))
            if recent.count == 30 { break }
        }
        // Identical labels can describe distinct reads or edits. Count the steps, not duplicate results.
        var groups: [(label: String, count: Int)] = []
        for activity in recent.reversed() {
            let label = "- [\(stateLabel(activity.state))] \(activity.toolName): \(activity.title)"
            if activity.state == .succeeded, let last = groups.indices.last,
               groups[last].label.utf8.elementsEqual(label.utf8) {
                groups[last].count += 1
            } else {
                groups.append((label, 1))
            }
        }
        guard !groups.isEmpty else { return nil }
        return groups.map { $0.count == 1 ? $0.label : "\($0.label) (\($0.count) steps)" }.joined(separator: "\n")
    }

    func interruptedUserContext(runs: [UUID]? = nil) -> String? {
        let runs = runs ?? currentRunID.map { [$0] } ?? []
        let instructions = messages.filter { $0.runID.map(runs.contains) == true && $0.role == .user }
            .dropFirst().map(\.text).filter { $0 != Self.resumePrompt }
        guard !instructions.isEmpty else { return nil }
        return "Additional user context recorded during this run (delivery may already have occurred; "
            + "verify completed work instead of replaying instructions):\n"
            + instructions.joined(separator: "\n\n")
    }

    func stateLabel(_ state: ToolActivityState) -> String {
        switch state {
        case .succeeded: return "done"
        case .running: return "in progress"
        case .failed: return "interrupted"
        case .cancelled: return "cancelled"
        }
    }

    /// Extract a ```overlay JSON block from the final assistant message,
    /// render it as on-screen tooltips, and strip it from the transcript.
    func processOverlayBlock() {
        guard let idx = messages.lastIndex(where: { $0.role == .assistant }) else { return }
        var text = messages[idx].text
        var hints: [OverlayHint]?
        // Strip every ```overlay block; render the last one found.
        while let start = text.range(of: "```overlay"),
              let end = text.range(of: "```", range: start.upperBound..<text.endIndex) {
            let json = String(text[start.upperBound..<end.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            text.removeSubrange(start.lowerBound..<end.upperBound)
            if let data = json.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([OverlayHint].self, from: data) {
                hints = parsed
            } else {
                Log.write("overlay: failed to parse block: \(json.prefix(120))")
            }
        }
        guard hints != nil || messages[idx].text != text else { return }
        messages[idx].text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hints { OverlayController.shared.show(hints) }
    }

    /// Strips any fenced `places` / `cantrip-places` block from the latest assistant message and
    /// resolves place cards and web link previews asynchronously without blocking the turn.
    @discardableResult
    func processRichCards() -> Bool {
        guard !isLocalPrivate, !isCantripHomeBackground,
              let idx = messages.lastIndex(where: { $0.role == .assistant }) else { return false }
        if PlaceCardResolver.locationContextProvider == nil {
            PlaceCardResolver.locationContextProvider = { LocationProvider.shared.contextLine }
        }
        let messageID = messages[idx].id
        var text = messages[idx].text
        let proposal = PlaceCardResolver.extractProposal(from: &text)
        let weather = WeatherBlock.extract(from: &text)
        let watchProposals = WatchSurfaceBlock.extract(from: &text)
        let inlineCanvases = InlineCanvasBlock.extract(from: &text)
        let userPrompt = messages[..<idx].last(where: { $0.role == .user })?.text ?? ""
        let widgetResult = FamiliarWidgetBlock.extractAndVerify(from: &text, activities: messages[idx].activities)
        // One main card: a places or weather block, else a verified widget or model card,
        // else a card Cantrip builds from a tool result. Anything else stays as text.
        var proposals = ModelCards.extract(from: &text)
        var toolCard: CardDocument? = (proposal == nil && weather == nil) ? widgetResult.card : nil
        if proposal == nil, weather == nil, toolCard == nil {
            if let last = proposals.popLast() {
                toolCard = ModelCards.grounded(last, activities: messages[idx].activities, said: userPrompt)
                if toolCard == nil { proposals.append(last) }
            }
            if toolCard == nil { toolCard = ToolCards.card(from: messages[idx].activities, replyText: text) }
        }
        var verifiedWatchSurface: WatchSurface?
        if let lastWatch = watchProposals.last {
            verifiedWatchSurface = WatchSurfaceValidator.verified(
                lastWatch,
                activities: messages[idx].activities,
                userPrompt: userPrompt
            )
        }
        let unshown = (widgetResult.unshown + proposals.map(\.card.markdownText)).filter { !$0.isEmpty }
        if !unshown.isEmpty { text = ([text] + unshown).filter { !$0.isEmpty }.joined(separator: "\n\n") }
        if text != messages[idx].text {
            messages[idx].text = text
        }
        if !inlineCanvases.isEmpty {
            messages[idx].inlineCanvases = inlineCanvases
        }
        // A view Home saved in this reply keeps its preview first.
        if let toolCard {
            messages[idx].cards = messages[idx].cards.filter { $0.type == "view" } + [toolCard]
            if !isPrivate {
                WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromCardDocument(toolCard), sessionID: id)
            }
        }
        if let verifiedWatchSurface {
            messages[idx].watchSurface = verifiedWatchSurface
            if !isPrivate {
                WatchSurfaceStore.shared.publish(verifiedWatchSurface, sessionID: id)
            }
        }
        // Every link, not just the first three: links the map card covers are dropped
        // before picking which ones get a preview, and weather sites under a weather card.
        let candidateLinks = CardComposer.uncovered(WeatherLinkFilter.uncovered(
            settings.linkPreviewsEnabled ? LinkPreviewExtractor.extractLinks(from: text, limit: 64) : [],
            hasWeatherCard: weather != nil
        ), main: toolCard)
        let needsCardImages = toolCard?.hasPendingImages == true
        guard proposal != nil || weather != nil || !candidateLinks.isEmpty || needsCardImages else {
            return toolCard != nil || verifiedWatchSurface != nil
        }
        let weatherContext = weather != nil ? weatherContext() : nil
        let pendingImageCard = needsCardImages ? toolCard : nil
        Task { @MainActor [weak self] in
            async let forecast = WeatherCardResolver.resolve(weather, context: weatherContext)
            async let imagedToolCard: CardDocument? = pendingImageCard == nil ? nil : await CardImageResolver.resolveImages(in: pendingImageCard!)
            let resolvedPlaces = await (proposal != nil ? PlaceCardResolver.shared.resolve(proposal!) : nil)
            let previewURLs = PlaceLinkFilter.uncovered(candidateLinks, places: resolvedPlaces?.places ?? [])
                .prefix(LinkPreviewExtractor.maximumLinksPerMessage).map(\.url)
            let resolvedLinks = await (!previewURLs.isEmpty
                ? LinkPreviewStore.shared.resolve(urls: Array(previewURLs))
                : [])
            let resolvedWeather = await forecast
            let resolvedToolCard = await imagedToolCard
            guard let self,
                  let currentIdx = self.messages.firstIndex(where: { $0.id == messageID }) else { return }
            var changed = false
            if let resolvedToolCard, let cardIdx = self.messages[currentIdx].cards.firstIndex(where: { $0.id == resolvedToolCard.id }),
               self.messages[currentIdx].cards[cardIdx] != resolvedToolCard {
                self.messages[currentIdx].cards[cardIdx] = resolvedToolCard
                changed = true
            }
            if let resolvedWeather, self.messages[currentIdx].weatherCard != resolvedWeather {
                self.messages[currentIdx].weatherCard = resolvedWeather
                if !self.isPrivate {
                    WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromWeather(resolvedWeather), sessionID: self.id)
                }
                changed = true
            }
            if let resolvedPlaces, self.messages[currentIdx].placeCard != resolvedPlaces {
                self.messages[currentIdx].placeCard = resolvedPlaces
                if !self.isPrivate {
                    WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromPlaces(resolvedPlaces), sessionID: self.id)
                }
                changed = true
            }
            if !resolvedLinks.isEmpty, self.messages[currentIdx].linkPreviews != resolvedLinks {
                self.messages[currentIdx].linkPreviews = resolvedLinks
                changed = true
            }
            if changed {
                self.persistTranscript(modifiedMessageID: messageID)
                RemoteControlServer.notifySessionMutated(self)
                if !self.isPrivate && !self.isLocalPrivate {
                    RemoteSSEBroker.shared.publishMessageUpdated(
                        sessionID: self.id,
                        messageID: messageID,
                        isStreaming: self.isStreaming,
                        queuedCount: self.queued.count
                    )
                }
            }
        }
        return proposal != nil || weather != nil
    }

    /// A Home run's card blocks: stripped from its reply and resolved for its result. Checked
    /// `card` blocks need no lookup; a forecast or map has `RunCards.deadline` to resolve.
    func beginRunCards() -> Task<Void, Never>? {
        guard let index = messages.lastIndex(where: { $0.role == .assistant }) else { return nil }
        var text = messages[index].text
        let (pending, unshown) = RunCards.extract(from: &text, activities: messages[index].activities)
        if !unshown.isEmpty { text = ([text] + unshown).filter { !$0.isEmpty }.joined(separator: "\n\n") }
        if text != messages[index].text { messages[index].text = text }
        guard !pending.isEmpty else { return nil }
        let messageID = messages[index].id
        guard pending.needsResolving else {
            messages[index].cards = Array(pending.checked.prefix(RunCards.maximumCards))
            return nil
        }
        if PlaceCardResolver.locationContextProvider == nil {
            PlaceCardResolver.locationContextProvider = { LocationProvider.shared.contextLine }
        }
        isResolvingRunCards = true
        let context = weatherContext()
        return Task { @MainActor [weak self] in
            let cards = await RunCards.resolve(pending, context: context)
            guard let self, let current = self.messages.firstIndex(where: { $0.id == messageID }) else { return }
            self.messages[current].cards = cards
            self.persistTranscript(modifiedMessageID: messageID)
            RemoteControlServer.notifySessionMutated(self)
            if !self.isPrivate && !self.isLocalPrivate {
                RemoteSSEBroker.shared.publishMessageUpdated(
                    sessionID: self.id,
                    messageID: messageID,
                    isStreaming: self.isStreaming,
                    queuedCount: self.queued.count
                )
            }
        }
    }

    /// Where a weather block without a place is: the device this turn came from, else the Mac.
    func weatherContext() -> WeatherCardResolver.Context {
        typealias Place = WeatherCardResolver.KnownPlace
        let device = turnClientLocation.map { location in
            Place(label: location.label,
                  coordinate: .init(latitude: location.latitude, longitude: location.longitude),
                  note: WeatherCardResolver.deviceNote(location.device))
        }
        return WeatherCardResolver.Context(device: device, mac: WeatherCardResolver.macPlace(),
                                           unit: WeatherCardResolver.preferredUnit)
    }

    func finishStream(dequeue: Bool = true, notify: Bool = true,
                              waitForJournal: Bool = true, then: (() -> Void)? = nil) {
        OutsideActions.turnEnded(id)
        watchdog?.invalidate()
        watchdog = nil
        streamGeneration += 1
        let generation = streamGeneration
        guard waitForJournal, !isPrivate else {
            finishStreamAfterJournal(dequeue: dequeue, notify: notify)
            then?()
            return
        }
        statusText = "Saving run..."
        Task { [weak self] in
            guard let self else { return }
            do { try await self.flushJournal() }
            catch {
                guard self.streamGeneration == generation else { return }
                self.reportJournalFailure(error)
            }
            guard self.streamGeneration == generation else { return }
            self.finishStreamAfterJournal(dequeue: dequeue && self.journalError == nil,
                                          notify: notify && self.journalError == nil)
            if self.journalError == nil { then?() }
        }
    }

    func finishStreamAfterJournal(dequeue: Bool, notify: Bool) {
        if routingItemID != nil {
            invalidateRouting()
            deliveryStatus = "Queued: the task ended before routing finished."
        }
        watchdog?.invalidate()
        watchdog = nil
        councilRunning = false
        councilAnswers = []
        councilFinished = []
        councilSynthesizing = false
        tabSteeredNote = nil
        tabSteeredAt = nil
        let isLocalOnlyConsolidation = activeConsolidationRequiresLocalOnly
        if !isLocalPrivate, !isLocalOnlyConsolidation { processOverlayBlock() }
        // A shadow run's reply stays here: no card lookups (places, weather, links) leave the Mac.
        let isShadow = cantripHomeShadow != nil
        let runCards = isCantripHomeBackground && !isShadow ? beginRunCards() : nil
        let reply = processCantripHomeBlocks()
        let hasPendingRichCard = !isLocalPrivate && !isShadow && !isLocalOnlyConsolidation ? processRichCards() : false
        if let completion = pendingTurnCompletion {
            var visibleSummary = messages.last(where: { $0.role == .assistant })?.text
                ?? completion.summary
            // A closing "Summary:" section ends where Cantrip's own block notices begin.
            if let reply, CantripHomeDelegations.summarySection(reply) != nil {
                visibleSummary = reply
            }
            pendingTurnCompletion = nil
            if let runCards {
                // The run's result carries its cards, so it completes once they resolve or their
                // deadline passes (RunCards.deadline); a card that can't resolve is left out.
                Task { @MainActor [weak self] in
                    await runCards.value
                    guard let self else { return }
                    self.isResolvingRunCards = false
                    self.onTurnCompleted?(completion.runID, completion.status, visibleSummary)
                }
            } else {
                onTurnCompleted?(completion.runID, completion.status, visibleSummary)
            }
        }
        let finishedConsolidationSourceID = activeConsolidationSourceMessageID
        let finishedConsolidationLocalOnly = activeConsolidationRequiresLocalOnly
        if let sourceID = finishedConsolidationSourceID {
            markAgentConsolidationSettled(sourceMessageID: sourceID)
            activeConsolidationSourceMessageID = nil
            activeConsolidationRequiresLocalOnly = false
        }
        isStreaming = false
        isWaitingOnBackgroundWatchers = false
        statusText = nil
        // Session layer: log the completed exchange for future grep.
        let sharedLog = isCantripHome || (scopedTurn == nil && !ScopedContext.enabled)
        if settings.memoryEnabled, sharedLog, !isFamiliarBot, !isPrivate, !isLocalPrivate, !isShadow, !finishedConsolidationLocalOnly,
           let assistantIdx = messages.lastIndex(where: { $0.role == .assistant }),
           !messages[assistantIdx].text.isEmpty,
           let userIdx = (finishedConsolidationSourceID != nil
                ? messages[assistantIdx].threadID.flatMap { tid in
                    messages[..<assistantIdx].lastIndex(where: { $0.id == tid && $0.role == .user })
                }
                : nil) ?? messages[..<assistantIdx].lastIndex(where: { $0.role == .user }) {
            // Council verdicts record WHO deliberated, not just the chair.
            // (History's header parser splits on " · ", so labels drop it.)
            let backendTag: String
            if let author = messages[assistantIdx].author, author.hasPrefix("Verdict") {
                let seats = settings.councilMembers
                    .map { $0.label.replacingOccurrences(of: " · ", with: " ") }
                    .joined(separator: " + ")
                backendTag = "Council [\(seats)] chaired by \(effectiveBackendKind.rawValue)"
            } else {
                backendTag = effectiveBackendKind.rawValue
            }
            MemoryStore.shared.logExchange(user: turnUserText(endingAt: userIdx),
                                           assistant: messages[assistantIdx].text,
                                           backend: backendTag)
        }
        // Drop empty assistant placeholder if nothing arrived.
        if let idx = messages.lastIndex(where: { $0.role == .assistant }),
           messages[idx].text.isEmpty,
           messages[idx].activities.isEmpty,
           messages[idx].thinking.isEmpty,
           messages[idx].delegations.isEmpty,
           messages[idx].placeCard == nil,
           messages[idx].weatherCard == nil,
           messages[idx].cards.isEmpty,
           messages[idx].linkPreviews.isEmpty,
           !hasPendingRichCard {
            messages.remove(at: idx)
        }
        let finishedAssistantID = messages.last(where: { $0.role == .assistant })?.id
        finalizeTurnCheckpointIfNeeded(assistantMessageID: finishedAssistantID)
        // Persist stripped final text, cards, delegations, and checkpoint to SQLite and publish the
        // updated MVCC snapshot BEFORE emitting SSE `turnComplete` or draining the next queued turn.
        persistTranscript(modifiedMessageID: finishedAssistantID)
        RemoteControlServer.notifySessionMutated(self)
        if !isPrivate && !isLocalPrivate {
            RemoteSSEBroker.shared.publishTurnComplete(
                sessionID: id,
                messageID: finishedAssistantID,
                outcome: "completed",
                isStreaming: false,
                queuedCount: queued.count
            )
        }
        if isCantripHome, GracefulRestartCoordinator.shared.hasPendingAfterHomeTurn {
            GracefulRestartCoordinator.shared.homeTurnFinished()
        }
        moveStopTurnEnded()
        TabShipper.progressed(id, now: true)
        // Auto-run pending multi-agent consolidations, then the next queued message.
        if dequeue, !pendingAgentConsolidations.isEmpty, pendingInputs.isEmpty, !autoResumePending,
           journalError == nil {
            let generation = streamGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.streamGeneration == generation, !self.isStreaming else { return }
                self.drainPendingAgentConsolidations()
            }
        } else if dequeue, !queued.isEmpty {
            let generation = streamGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.streamGeneration == generation else { return }
                self.drainQueue()
            }
        } else if notify, !isLocalPrivate, !isShadow {
            // Whole run complete: speak the reply / notify if hidden.
            if settings.voiceMode,
               let reply = messages.last(where: { $0.role == .assistant && !$0.text.isEmpty }) {
                SpeechSynth.shared.speak(reply.text)
            }
            onRunFinished?()
        }
    }

    /// A tab's simulator leases (`cantrip sim acquire`) end with its turn: a few seconds after it
    /// stops with nothing queued, its simulators shut down and temporary copies are deleted.
    func releaseSimulatorsWhenIdle() {
        let tab = id.uuidString
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, !self.isStreaming, self.queued.isEmpty else { return }
            DispatchQueue.global(qos: .utility).async {
                guard SimulatorPool.hasLeases(tab: tab) else { return }
                do {
                    let ended = try SimulatorPool.release(tab: tab)
                    Log.write("simulators: released \(ended.map { "\($0.shortID) (\($0.key))" }.joined(separator: ", ")) when tab \(tab.prefix(8)) went idle")
                } catch {
                    Log.write("simulators: couldn't release tab \(tab.prefix(8))'s leases: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Queued messages the router may group, starting with the next one; empty when
    /// the next message runs alone (commands, councils, private or automated tabs).
    func queueGroupingCandidates() -> [QueuedPrompt] {
        guard !councilMode, !isLocalPrivate, !isCantripHomeBackground, queued.count >= 2 else { return [] }
        if case .unavailable = routerProvider { return [] }
        // Home handoffs keep their own turn so stopping one never stops another request.
        let handoffs = Set(CantripHomeDelegations.shared.allHandoffs
            .filter { $0.isActive && $0.tabID == id }.map(\.prompt))
        let waiting = hasActiveWaits
        let excluded = Set(queued.indices.filter {
            queued[$0].id == routingItemID || pendingInjections.contains(queued[$0].id)
                || runsDuringActiveWaits(queued[$0]) || (waiting && isPastWaitHold(queued[$0]))
                || handoffs.contains(queued[$0].text)
        })
        return QueueGroupingPolicy.candidateIndices(queued.map(\.text), excluded: excluded)
            .map { queued[$0] }
    }

    /// While a turn runs, decide in the background which queued messages go together,
    /// so the next turn starts without waiting for the router.
    func scheduleQueueGrouping() {
        guard isStreaming, !drainAfterGrouping else { return }
        let candidates = queueGroupingCandidates()
        guard candidates.count >= 2 else {
            if groupingTask != nil { invalidateGrouping() }
            return
        }
        if groupingPlan?.candidates == candidates
            || (groupingTask != nil && groupingTaskCandidates == candidates) { return }
        startQueueGrouping(candidates, delay: Self.queueGroupingDelay)
    }

    func startQueueGrouping(_ candidates: [QueuedPrompt], delay: UInt64) {
        groupingTask?.cancel()
        groupingRevision += 1
        let revision = groupingRevision
        groupingTaskCandidates = candidates
        groupingClassifying = false
        groupingTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
            guard let self, !Task.isCancelled, self.groupingRevision == revision else { return }
            self.groupingClassifying = true
            let snapshot = QueueGroupingSnapshot(
                recentConversation: self.messages
                    .filter { ($0.role == .user || $0.role == .assistant) && !$0.text.isEmpty }
                    .suffix(6).map { .init(role: $0.role.rawValue, text: $0.text) },
                messages: candidates.map(\.text)
            )
            var group = [candidates[0]]
            do {
                let decision = try await MessageRouter.groupQueue(snapshot, provider: self.routerProvider)
                group = QueueGroupingPolicy.group(decision, candidateTexts: candidates.map(\.text))
                    .map { candidates[$0] }
            } catch is CancellationError {
                return
            } catch {
                Log.write("queue-grouping: \(error.localizedDescription); running messages one at a time")
            }
            guard !Task.isCancelled, self.groupingRevision == revision else { return }
            self.groupingTask = nil
            self.groupingTaskCandidates = []
            self.groupingClassifying = false
            self.groupingPlan = QueueGroupingPlan(candidates: candidates, group: group)
            guard self.drainAfterGrouping else { return }
            self.drainAfterGrouping = false
            // A child tab's merge, wait wake-up notice, or active wait started meanwhile: re-evaluate.
            guard !self.isStreaming, self.journalError == nil, !self.childMergeHold else { return }
            if self.holdsQueueForActiveWaits,
               self.nextQueuedWaitNotice() != nil
                || !self.upcomingSource.activeWaits(forTab: self.id, reapIfEnded: true).isEmpty {
                return self.drainQueue()
            }
            // Messages added meanwhile run later. A removed or edited message, or a change
            // that rules out grouping (such as council mode), means deciding again.
            let current = self.queueGroupingCandidates()
            guard self.queued.first == group[0], group.allSatisfy({ current.contains($0) }) else {
                return self.drainQueue()
            }
            self.startQueued(group)
        }
    }

    func nextQueuedWaitNotice() -> QueuedPrompt? {
        queued.first { runsDuringActiveWaits($0) && !pendingInjections.contains($0.id) && routingItemID != $0.id }
    }

    func invalidateGrouping() {
        groupingRevision += 1
        groupingTask?.cancel()
        groupingTask = nil
        groupingTaskCandidates = []
        groupingClassifying = false
        groupingPlan = nil
        if drainAfterGrouping {
            drainAfterGrouping = false
            deliveryStatus = nil
        }
    }

    /// Starts the next queued message, together with any later ones the router judged
    /// related to it. Grouping is normally decided while the previous turn was running.
    func drainQueue() {
        guard !isDrainingQueue else { return }
        guard !isStreaming, journalError == nil, !queued.isEmpty, !drainAfterGrouping, !childMergeHold else { return }
        // An interrupted run continues before anything queued behind it, including before
        // `continueAfterLaunch` arms `autoResumePending`.
        guard !autoResumePending, !awaitsLaunchResume else { return }
        // So does a failed or capped restored run waiting for Continue/Resume; Send now skips it.
        guard !queueHeldByFailedRun, !hasRestoredInterruptedRun else {
            deliveryStatus = Self.pausedQueueStatus
            return
        }
        guard !queuePaused else {
            deliveryStatus = Self.stoppedQueueStatus
            return
        }
        isDrainingQueue = true
        defer { isDrainingQueue = false }
        // Sending while offline would fail each queued message in turn; wait for the network.
        if !isLocalPrivate, effectiveBackendKind != .localModel, !NetworkMonitor.shared.isOnline {
            deliveryStatus = "Offline. Queued messages are sent when the network is back."
            guard !drainWaitsForNetwork else { return }
            drainWaitsForNetwork = true
            NetworkMonitor.shared.whenOnline { [weak self] in
                guard let self else { return }
                self.drainWaitsForNetwork = false
                if self.deliveryStatus?.hasPrefix("Offline.") == true { self.deliveryStatus = nil }
                self.drainQueue()
            }
            return
        }
        if holdsQueueForActiveWaits {
            // Wait wake-up notices always run ahead of held regular queued items (FIFO among notices).
            if let noticeItem = nextQueuedWaitNotice() {
                return startQueued([noticeItem])
            }
            // Hold regular queued work while this tab owns an active `cantrip schedule wait`. Ended
            // waits are reaped first so their wake-up turn starts before anything queued behind them.
            let waits = upcomingSource.activeWaits(forTab: id, reapIfEnded: true)
            guard !isStreaming, journalError == nil, !queued.isEmpty, !drainAfterGrouping, !childMergeHold else { return }
            if let noticeItem = nextQueuedWaitNotice() {
                return startQueued([noticeItem])
            }
            // What they have held long enough and doesn't depend on them runs now.
            if !waits.isEmpty, let item = nextPastWaitHold() {
                Log.write("queue: item \(item.id.uuidString.prefix(8)) was held by this tab's waits for \(Int(Self.waitHoldLimit / 60)) min; it runs now")
                return startQueued([item], preamble: waitHoldPreface(for: item))
            }
            if !waits.isEmpty {
                deliveryStatus = Self.activeWaitQueueStatus(for: waits)
                scheduleQueuePlanning()
                onQueuePlansChanged?(self)
                return
            }
        }
        let candidates = queueGroupingCandidates()
        guard candidates.count >= 2 else { return startQueued([queued[0]]) }
        if let plan = groupingPlan, plan.candidates == candidates {
            return startQueued(plan.group)
        }
        drainAfterGrouping = true
        deliveryStatus = "Checking which queued messages belong together..."
        // A decision already in progress for this exact queue is reused; anything else restarts now.
        if !(groupingTask != nil && groupingClassifying && groupingTaskCandidates == candidates) {
            startQueueGrouping(candidates, delay: 0)
        }
    }

    func startQueued(_ group: [QueuedPrompt], preamble: String? = nil) {
        guard let next = group.first else { return }
        let rest = Array(group.dropFirst())
        if rest.isEmpty {
            councilMode
                ? sendCouncil(next.text, includesAmbientContext: next.includesAmbientContext,
                              consumesStagedContext: false, queuedItem: next, replyTo: next.replyTo)
                : send(next.text, preamble: preamble, includesAmbientContext: next.includesAmbientContext,
                       consumesStagedContext: false, queuedItem: next, replyTo: next.replyTo)
            removeQueued(next)
            deliveryStatus = "Sent the next queued message."
        } else {
            Log.write("queue-grouping: running \(group.count) related queued messages together")
            // Ambient Mac context only when every message came from the Mac itself.
            send(QueueGroupingPolicy.combinedPrompt(group.map(\.text)),
                 includesAmbientContext: group.allSatisfy(\.includesAmbientContext),
                 consumesStagedContext: false, queuedItem: next, combinedItems: rest, replyTo: next.replyTo)
            for item in group { removeQueued(item) }
            deliveryStatus = "Sent \(group.count) related queued messages together."
        }
        if !isStreaming, !queued.isEmpty {
            let generation = streamGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self, self.streamGeneration == generation else { return }
                self.drainQueue()
            }
        }
    }

    func cancel() {
        cancel(keepQueue: false)
    }

    /// Stop: ends the running turn and pauses the queue instead of discarding it.
    func stop() {
        let hadQueue = !queued.isEmpty
        cancel(keepQueue: true)
        if hadQueue, !queued.isEmpty {
            queuePaused = true
            deliveryStatus = Self.stoppedQueueStatus
        }
    }

    /// Pauses the queue without stopping the currently running turn.
    func pauseQueue() {
        guard !queued.isEmpty else { return }
        queuePaused = true
        deliveryStatus = isStreaming ? Self.pausedWhileStreamingStatus : Self.stoppedQueueStatus
    }

    /// Runs the paused queue again, from its first message.
    func resumeQueue() {
        guard queuePaused else { return }
        queuePaused = false
        deliveryStatus = nil
        drainQueue()
    }

    static let stoppedQueueStatus = "Queue paused. Resume to run the queued messages, or Send now on one."
    static let pausedWhileStreamingStatus = "Queue paused. Current work continues; tap Resume when ready."

    /// Stops only the running turn; queued prompts (other handoffs) still run after it.
    func stopCurrentRun() {
        cancel(keepQueue: true)
        guard !queued.isEmpty else { return }
        let generation = streamGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isStreaming, self.streamGeneration == generation else { return }
            self.drainQueue()
        }
    }

    func cancel(keepQueue: Bool) {
        if isParkedForMove { moveStop = nil } // Stopped on its way: `ClusterRunner.retire` passes that on.
        homeRepeated.reset(keepingConversation: true)
        deviceLogin.cancel()
        invalidateRouting()
        deliveryStatus = nil
        autoResumePending = false
        restoredRun = nil
        streamGeneration += 1        // orphan any in-flight events
        SpeechSynth.shared.stop()
        shellProcess?.terminate()
        shellProcess = nil
        shellAskpass?.stop()
        shellAskpass = nil
        if councilRunning {
            cancelCouncilBackends()
            councilRunning = false
        }
        // Mid-run: graceful in-band interrupt when the backend supports it
        // (the process and session stay alive). Otherwise — including idle
        // teardown from tab close / force hide — kill the process so no
        // orphaned backend lingers.
        if !(isStreaming && activeBackend.interruptTurn()) {
            activeBackend.cancel()
        }
        if !keepQueue {
            clearQueue()
            pendingAgentConsolidations.removeAll()
        } // only explicit Stop aborts the whole queue
        finalizeRunningActivities(as: .cancelled)
        noteTurnEnd(TurnEnd(reason: .cancelled, message: "cancelled by user"))
        cancelRun(reason: "cancelled by user")
        // Stop/redirect takes effect immediately. Its remote acknowledgement
        // still waits for the journal, and no success notification is emitted.
        finishStream(dequeue: false, notify: false, waitForJournal: false)
    }

    func resetBackendConversations() {
        homeRepeated.reset()
        homeRepeatRoute = nil
        homePromptStyle = nil
        claudeCode.reset()
        copilot.reset()
        copilotRemote.reset()
        codex.reset()
        antigravity.reset()
        acp.reset()
        localModel.reset()
        privateLocalModel.reset()
    }

    /// Why a locked tab can't be closed or cleared. The Muse tab can't be unlocked, so it doesn't
    /// say to unlock it.
    var lockedReason: String {
        isMuseTab ? Self.museTabPermanence : SessionTabError.locked.localizedDescription
    }
    static let museTabPermanence = "The Muse tab stays while Muse is on, and its history comes from Muse. Turn Muse off in Settings to hide it."

    func newConversation() {
        guard !isLocked else {
            tabActionError = lockedReason
            return
        }
        if isAttendedHomeOrFamiliar { PrivacyGate.shared.resetConversation(privacyConversationKey) }
        invalidateRouting()
        deliveryStatus = nil
        mcpAppContext.removeAll()
        // Continuity: stash a digest of this conversation for the next one.
        if messages.count >= 2, !isFamiliarBot, !isPrivate, !isLocalPrivate {
            let topics = messages.filter { $0.role == .user }.suffix(3)
                .map { String(ConversationContextBuilder.stripInjectedEnvelopes($0.text).prefix(100)) }
                .joined(separator: " | ")
            let lastAnswer = messages.last(where: { $0.role == .assistant && !$0.text.isEmpty })
                .map { String($0.text.suffix(300)) } ?? ""
            UserDefaults.standard.set(
                "Recent topics: \(topics). End of last answer: …\(lastAnswer)",
                forKey: "lastConversationDigest")
        }
        streamGeneration += 1   // orphan any in-flight events (incl. the
        // .done that Copilot/Codex/local emit from their kill paths —
        // without this, a mid-council reset ghost-starts a synthesis).
        councilRunning = false
        councilAnswers = []
        councilFinished = []
        councilSynthesizing = false
        pendingAgentConsolidations.removeAll()
        activeConsolidationSourceMessageID = nil
        activeConsolidationRequiresLocalOnly = false
        resetBackendConversations()
        for backend in councilInstances.values { backend.reset() }
        councilInstances = [:]
        TabDefaults.removeCouncilSeats(for: id)
        messages.removeAll()
        isStreaming = false
        statusText = nil
        canResume = false
        currentRunPrompt = nil
        currentRunIncludesAmbientContext = true
        autoResumeSpent = false
        autoResumePending = false
        interruptionAwaitsResume = false
        restoredRun = nil
        networkRetries = 0
        if let runID = currentRunID ?? lastJournalRunID {
            appendRunEvent(RunJournal.Event(
                sessionID: id,
                runID: runID,
                kind: .conversationReset
            ), durable: true)
        }
        clearQueue()
        clearCurrentRun()
        clearLastRunOutcome()
        hasOlderArchivedMessagesInSQLite = false
        persistTranscript()
    }

    // MARK: - Start fresh

    static let freshStartCaption = "Started fresh — earlier messages aren't sent to the model"

    /// Every tab and Cantrip Home's chat can start fresh; Home's background runs and the Muse tab
    /// (whose history comes from Muse) can't. Home keeps its memory, tasks and instructions.
    var supportsStartFresh: Bool {
        (isAttendedHomeOrFamiliar || !SessionManager.isCantripHomeReserved(self)) && !isMuseTab
    }

    /// Commands the Copilot Remote server announced for this tab's ACP session.
    var copilotRemoteCommands: (commands: [[String: Any]], endpoint: String)? {
        copilotRemote.availableCommands
    }

    /// `/model [id] [effort]` on Copilot: this tab's model settings, same rules as the model menu.
    func modelCommandReply(_ input: String) -> String {
        if let reason = modelSettingsUnavailableReason { return reason }
        let tabCatalog = modelCatalog
        let catalog = tabCatalog.models
        let current = modelSelection
        let parts = input.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let requested = parts.first else {
            let name = current.model.isEmpty
                ? (tabCatalog.fileDefaultModel.map { "\($0) (the Mac's default)" } ?? "the Mac's default model")
                : current.model
            var lines = ["This tab uses **\(name)**\(current.effort.isEmpty ? "" : " with \(current.effort) effort"). "
                         + "Change it in this tab's model settings, or send `/model <model> [effort]`."]
            if !catalog.isEmpty {
                lines.append("")
                lines += catalog.map { model in
                    let efforts = (model.reasoningEfforts ?? []).joined(separator: ", ")
                    return "- `\(model.id)`" + (efforts.isEmpty ? "" : " (effort: \(efforts))")
                }
            }
            return lines.joined(separator: "\n")
        }
        let model: String
        if ["default", "mac", "reset"].contains(requested.lowercased()) {
            model = ""
        } else if let match = catalog.first(where: { $0.id.lowercased() == requested.lowercased() }) {
            model = match.id
        } else {
            let name: String
            switch modelSettingsBackend {
            case .claudeCode: name = "Claude Code"
            case .antigravity: name = "Antigravity"
            default: name = "Copilot"
            }
            return "`\(requested)` isn't in the Mac's \(name) model list. Send `/model` to see the choices."
        }
        let info = tabCatalog.info(model)
        let effort = parts.count > 1 ? parts[1].lowercased() : ""
        let tier = info?.contextTiers?.contains(current.contextTier) == true ? current.contextTier : ""
        let selection = model.isEmpty && effort.isEmpty
            ? nil : SessionModelSelection(model: model, effort: effort, contextTier: tier)
        do {
            try updateModelSettings(selection, revision: modelSettingsRevision)
        } catch {
            return error.localizedDescription
        }
        let label = model.isEmpty ? "the Mac's default model" : "**\(model)**"
        return "This tab now uses \(label)\(effort.isEmpty ? "" : " with \(effort) effort"). Your next message uses it."
    }

    var startFreshUnavailableReason: String? {
        guard supportsStartFresh else {
            return isMuseTab ? Self.museTabPermanence : "Background runs can't start fresh."
        }
        if isStreaming || !queued.isEmpty || shell.isRunning || autoResumePending {
            return "Wait for this tab and its queued work to finish before starting fresh."
        }
        return nil
    }

    /// Keeps the tab and its visible history, but the next prompt starts a new model session that
    /// gets none of the earlier turns: a divider marks where the model's context begins again.
    func startFresh() throws {
        if let reason = startFreshUnavailableReason { throw SessionModelSettingsError(409, reason) }
        if isAttendedHomeOrFamiliar { PrivacyGate.shared.resetConversation(privacyConversationKey) }
        invalidateRouting()
        deliveryStatus = nil
        mcpAppContext.removeAll()
        streamGeneration += 1
        councilRunning = false
        councilAnswers = []
        councilFinished = []
        councilSynthesizing = false
        pendingAgentConsolidations.removeAll()
        activeConsolidationSourceMessageID = nil
        activeConsolidationRequiresLocalOnly = false
        // Drops each backend's native session (Copilot's runtime and resume target, Claude/Codex
        // session IDs), so nothing is resumed with the old context.
        resetBackendConversations()
        for backend in councilInstances.values { backend.reset() }
        councilInstances = [:]
        TabDefaults.removeCouncilSeats(for: id)
        autoResumeSpent = false
        restoredRun = nil
        networkRetries = 0
        if let runID = currentRunID ?? lastJournalRunID {
            appendRunEvent(RunJournal.Event(sessionID: id, runID: runID, kind: .conversationReset),
                           durable: true)
        }
        clearCurrentRun()
        RemoteSSEBroker.shared.clearReplay(for: id)
        if !messages.isEmpty, messages.last?.role != .freshStart {
            messages.append(ChatMessage(role: .freshStart, text: Self.freshStartCaption))
            persistTranscript()
        }
        Log.write("tab: started fresh (\(id.uuidString.prefix(8)))")
    }

    // MARK: - Delete message

    /// Deleted message IDs remembered per tab for paired clients' caches.
    static let deletedMessageMemory = 500

    var deleteMessageUnavailableReason: String? {
        if isCantripHomeRun { return "Background runs can't be edited." }
        if isStreaming || shell.isRunning || autoResumePending || councilRunning {
            return "Wait for this tab to finish before deleting a message."
        }
        return nil
    }

    /// The messages deleting `messageID` removes: a prompt with every message in its thread
    /// (its replies, errors and late background results), or, for history from before threads
    /// were recorded, with the messages up to the next prompt. A reply whose prompt is gone goes
    /// alone, and so does a result card. Nil when it isn't there or is a Start Fresh divider.
    func exchangeIndexes(containing messageID: UUID) -> [Int]? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return nil }
        let target = messages[index]
        let start: Int
        switch target.role {
        case .freshStart:
            return nil
        case .handoff:
            return [index]
        case .user:
            start = index
        case .assistant, .error:
            if let thread = target.threadID {
                guard let prompt = messages.firstIndex(where: { $0.id == thread && $0.role == .user }) else {
                    return [index]
                }
                start = prompt
            } else {
                guard let prompt = messages[..<index].lastIndex(where: { $0.role == .user || $0.role == .freshStart }),
                      messages[prompt].role == .user else { return [index] }
                start = prompt
            }
        }
        let thread = messages[start].threadID
        var indexes = [start]
        for later in messages.indices where later > start {
            let message = messages[later]
            if let thread {
                if message.role != .user, message.role != .freshStart, message.threadID == thread {
                    indexes.append(later)
                }
            } else {
                if message.role == .user || message.role == .freshStart { break }
                if message.threadID == nil, message.role != .handoff { indexes.append(later) }
            }
        }
        return indexes
    }

    /// Deletes a prompt and its replies everywhere Cantrip keeps them: the transcript, the run
    /// journal, the memory session log and Cantrip's log. Every backend starts a new session for
    /// the next prompt, given the history that's left, and the old backend sessions' own
    /// transcripts lose the exchange too. Returns the deleted messages' IDs.
    @discardableResult
    func deleteExchange(containing messageID: UUID) throws -> [UUID] {
        if let reason = deleteMessageUnavailableReason { throw SessionModelSettingsError(409, reason) }
        guard let indexes = exchangeIndexes(containing: messageID) else {
            throw SessionModelSettingsError(404, "This message is no longer in the conversation.")
        }
        let removed = indexes.map { messages[$0] }
        let removedIDs = Set(removed.map(\.id))
        RemoteSSEBroker.shared.clearReplay(for: id)
        let remainingRuns = Set(messages.filter { !removedIDs.contains($0.id) }.compactMap(\.runID))
        let ownedRuns = Set(removed.compactMap(\.runID)).subtracting(remainingRuns)
        if !ownedRuns.isEmpty, !isPrivate, !isLocalPrivate {
            let knowledge = ContextKnowledge(vault: settings.memoryPath)
            if FileManager.default.fileExists(atPath: knowledge.directory.path) || scopedTurn != nil {
                try ContextKnowledge.writes.sync { try knowledge.consolidate(removing: ownedRuns) }
            }
        }
        let prompt = removed.first { $0.role == .user }
        let exchange = DeletedExchange(
            prompt: prompt?.text ?? "",
            replies: removed.filter { $0.role == .assistant && !$0.text.isEmpty }.map(\.text)
        )
        let locations = TranscriptScrubber.Locations(
            copilotSessions: SessionOutputFolders.shared.cliSessionIDs(for: id),
            claudeSession: UserDefaults.standard.string(forKey: TabDefaults.claudeSession(id)),
            codexThread: UserDefaults.standard.string(forKey: TabDefaults.codexSession(id))
        )

        messages.remove(atOffsets: IndexSet(indexes))
        // Scrub any later quote-replies that pointed at a deleted message.
        for idx in messages.indices {
            if let reply = messages[idx].replyTo, reply.sourceSessionID == nil,
               removedIDs.contains(reply.messageID) {
                messages[idx].replyTo = MessageReplyReference(
                    messageID: reply.messageID,
                    excerpt: MessageReplyFormatting.deletedPlaceholder,
                    author: reply.author,
                    sourceSessionID: nil,
                    quote: nil
                )
            }
        }
        deletedMessageIDs = Array((deletedMessageIDs + removed.map(\.id)).suffix(Self.deletedMessageMemory))
        UserDefaults.standard.set(deletedMessageIDs.map(\.uuidString), forKey: TabDefaults.deletedMessages(id))
        if let run = currentRunID, ownedRuns.contains(run) {
            restoredRun = nil
            clearCurrentRun()
        }
        if let run = lastJournalRunID, ownedRuns.contains(run) {
            lastJournalRunID = messages.last { $0.runID != nil }?.runID
        }
        mcpAppContext.removeAll()
        // The model forgets the exchange: each backend's next prompt opens a new session that
        // gets the history that's left (as after a relaunch), never resuming the old one.
        streamGeneration += 1
        resetBackendConversations()
        for backend in councilInstances.values { backend.reset() }
        councilInstances = [:]
        TabDefaults.removeCouncilSeats(for: id)
        if !isPrivate, !isLocalPrivate {
            try? StateStore.shared.deleteMessages(sessionID: id, ids: removed.map(\.id))
            if let payload = try? JSONSerialization.data(
                withJSONObject: ["deletedMessageIDs": removed.map(\.id.uuidString)],
                options: [.sortedKeys]
            ) {
                _ = try? StateStore.shared.appendSessionEvent(
                    sessionID: id,
                    runID: lastJournalRunID ?? id,
                    kind: "sse_message_deleted",
                    payloadData: payload
                )
            }
        }
        persistTranscript()

        let sessionTag = id.uuidString.prefix(8)
        journal?.removeEvents(where: { event in
            ownedRuns.contains(event.runID) || event.messageID.map(removedIDs.contains) == true
        }) { result in
            if case .failure(let error) = result {
                Log.write("delete-message: run journal not updated (\(sessionTag)): code \((error as NSError).code)")
            }
        }
        let exchanges = [exchange]
        // New Conversation's continuity digest quotes recent prompts and the last answer.
        if let digest = UserDefaults.standard.string(forKey: "lastConversationDigest"),
           exchange.fragments.contains(where: { digest.contains($0.prefix(100)) || digest.contains($0.suffix(300)) }) {
            UserDefaults.standard.removeObject(forKey: "lastConversationDigest")
        }
        if !exchange.prompt.isEmpty || !exchange.replies.isEmpty {
            SessionLogScrubber.remove(exchanges, in: MemoryStore.shared.sessionsURL)
            // The deleted text leaves the search index now, not at the next message.
            if settings.memorySearchIndex { MemoryStore.searchIndexFilesChanged(path: settings.memoryPath) }
        }
        if let prompt = prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            Log.redact(Set([prompt.prefix(80), prompt.prefix(60)]).map { "\"\($0)\"" },
                       with: "\"[deleted message]\"")
        }
        Task.detached(priority: .utility) {
            let changed = TranscriptScrubber.scrub(locations, exchanges: exchanges)
            Log.write("delete-message: backend transcripts updated (\(sessionTag)): \(changed) changed")
        }
        Log.write("tab: deleted \(removed.count) messages (\(sessionTag))")
        return removed.map(\.id)
    }

    /// The latest message when it's a model error repeating the previous error with no finished
    /// turn between them: the tab is likely stuck on its earlier context, so clients offer
    /// Start Fresh and Change Model on that row.
    var repeatedErrorMessageID: UUID? {
        guard supportsStartFresh, !isStreaming,
              let last = messages.lastIndex(where: { !($0.role == .assistant && $0.text.isEmpty) }),
              messages[last].role == .error, Self.isModelError(messages[last].text) else { return nil }
        let key = Self.errorKey(messages[last].text)
        var promptAfter = false
        for message in messages[..<last].reversed() {
            switch message.role {
            case .error:
                return Self.errorKey(message.text) == key ? messages[last].id : nil
            case .user:
                promptAfter = true
            case .assistant where !message.text.isEmpty && promptAfter:
                return nil // a reply followed by a new prompt: that turn finished
            case .freshStart:
                return nil
            default:
                continue
            }
        }
        return nil
    }

    /// A failure reported by the model or its API, not Cantrip, the network or a local tool.
    static func isModelError(_ text: String) -> Bool {
        guard !isNetworkError(text) else { return false }
        let lowered = text.lowercased()
        return lowered.contains("execution failed") || lowered.contains("model")
            || lowered.range(of: #"\b[45]\d\d\b"#, options: .regularExpression) != nil
    }

    /// Error text without the parts that change on every attempt (request IDs, token counts).
    static func errorKey(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"\([^)]*request[ _-]?id[^)]*\)"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace)
            .map { word in
                word.count >= 6 && word.contains(where: \.isNumber) ? "#" : String(word)
            }
            .joined(separator: " ")
    }

    /// Finished background work (a watch-*/side-* agent or shell) woke the idle root: its result
    /// gets its own bubble in the thread that started the work, instead of joining whichever
    /// reply is open. Other tabs split only when that reply belongs to a different thread.
    func openBackgroundResultBubble(for ids: [String]) {
        // A message still on its way to the root (its empty reply is last) takes what comes next,
        // as before: splitting now would leave that reply empty and put its answer under a tag.
        guard pendingInjections.isEmpty, let last = messages.last,
              !(last.role == .assistant && last.text.isEmpty && last.activities.isEmpty) else { return }
        let thread = backgroundThreadID(for: ids)
        let open = messages.last { $0.role == .assistant }?.threadID
        guard isCantripHome || thread != nil && thread != open else { return }
        // The end of the run reads only the last reply: settle the closed one's blocks now.
        if isAttendedHomeOrFamiliar { cantripHomeNotices += runCantripHomeBlockPass(lintBlocking: false).map(\.notice) }
        if !isLocalPrivate {
            processOverlayBlock()
            processRichCards()
        }
        Log.write("thread: background result opens its own bubble (\(ids.joined(separator: ", ").prefix(80)))")
        appendRunMessage(ChatMessage(role: .assistant, text: "", threadID: thread ?? currentThreadID))
    }

    /// The thread of the reply that started a background agent or shell. An agent or tool call ID
    /// is matched exactly first; a shell ID only as a whole value in the call's input or result.
    func backgroundThreadID(for ids: [String]) -> UUID? {
        let wanted = Set(ids.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { return nil }
        func tree(_ activity: ToolActivity, _ test: (ToolActivity) -> Bool) -> Bool {
            test(activity) || activity.children.contains { tree($0, test) }
        }
        func thread(where test: (ToolActivity) -> Bool) -> UUID? {
            messages.last { $0.threadID != nil && $0.activities.contains { tree($0, test) } }?.threadID
        }
        if let exact = thread(where: { activity in
            wanted.contains(activity.id) || activity.subagent.map { wanted.contains($0.agentID) } == true
        }) { return exact }
        let shells = wanted.compactMap { id in
            try? NSRegularExpression(pattern: "\"shellId\"\\s*:\\s*\"\(NSRegularExpression.escapedPattern(for: id))\""
                + "|shellId: \(NSRegularExpression.escapedPattern(for: id))(?=[\\s>]|$)")
        }
        return thread { activity in
            let text = (activity.input ?? "") + "\n" + (activity.output ?? "")
            let range = NSRange(text.startIndex..., in: text)
            return shells.contains { $0.firstMatch(in: text, range: range) != nil }
        }
    }

    // MARK: - Build cards

    /// Tool calls the build tracker has read (`BuildTracker.Seen`).

    /// Starts, advances or ends build cards for a tool step and the steps nested in it.
    func trackBuilds(_ activity: ToolActivity) {
        guard !isLocalPrivate,
              let index = messages.lastIndex(where: { $0.activities.contains { $0.id == activity.id } }) else { return }
        applyBuildUpdates(BuildTracker.updates(for: activity, at: index, in: messages, workdir: workdir,
                                               history: .shared, seen: &buildSeen))
    }

    func applyBuildUpdates(_ updates: [BuildTracker.Update]) {
        for update in updates where messages.indices.contains(update.messageIndex) {
            if update.removed {
                messages[update.messageIndex].remove(update.run)
                messages[update.messageIndex].removeBuildTimeline(id: update.run.id)
                Log.write("build: never ran, card removed (\(id.uuidString.prefix(8)), call \(update.run.id.suffix(8)))")
                continue
            }
            messages[update.messageIndex].apply(update.run)
            let buildLog = messages[update.messageIndex].activities.first(where: { $0.id == update.run.id })
                .flatMap { $0.outputTail ?? $0.output }
            messages[update.messageIndex].recordBuildTimeline(update.run, logText: buildLog)
            let kind = update.run.isTransfer ? "transfer" : "build"
            if update.ended {
                BuildHistory.shared.record(update.run)
                Log.write("\(kind): \(update.run.state.rawValue) after \(Int(update.run.duration ?? 0))s "
                          + "(\(id.uuidString.prefix(8)), call \(update.run.id.suffix(8)))")
            } else if update.run.step == nil, update.run.shellID == nil, update.run.reading == nil {
                Log.write("\(kind): started (\(id.uuidString.prefix(8)), call \(update.run.id.suffix(8)), "
                          + "estimate \(update.run.expectedSeconds.map { "\(Int($0))s" } ?? "none"))")
            }
        }
    }

    func updateActivity(_ activity: ToolActivity) {
        OutsideActions.note(activity, tab: id)
        guard let messageIndex = messages.lastIndex(where: {
            $0.activities.contains { $0.id == activity.id }
        }) ?? messages.lastIndex(where: { $0.role == .assistant }) else {
            return
        }
        let now = Date()
        if let activityIndex = messages[messageIndex].activities.firstIndex(
            where: { $0.id == activity.id }
        ) {
            let existing = messages[messageIndex].activities[activityIndex]
            var updated = activity
            updated.startedAt = existing.startedAt ?? updated.startedAt ?? now
            if updated.state != .running {
                updated.finishedAt = existing.finishedAt ?? updated.finishedAt ?? now
            } else {
                updated.finishedAt = nil
            }
            messages[messageIndex].activities[activityIndex] = updated
            if !messages[messageIndex].builds.contains(where: { $0.id == updated.id }) {
                messages[messageIndex].recordStepTimeline(updated, at: now)
            }
            observeContent(updated)
        } else {
            var inserted = activity
            inserted.startedAt = inserted.startedAt ?? now
            if inserted.state != .running {
                inserted.finishedAt = inserted.finishedAt ?? now
            }
            messages[messageIndex].activities.append(inserted)
            if !messages[messageIndex].builds.contains(where: { $0.id == inserted.id }) {
                messages[messageIndex].recordStepTimeline(inserted, at: now)
            }
            observeContent(inserted)
            // Text so far is progress notes once a tool call follows it.
            if messages[messageIndex].role == .assistant {
                messages[messageIndex].toolMarks.append(messages[messageIndex].text.utf8.count)
                messages[messageIndex].breaksBeforeText = true
                if isLocalPrivate {
                    let input = inserted.input ?? ""
                    messages[messageIndex].toolCalls.append(ConversationToolCall(
                        name: inserted.toolName, arguments: input.count <= 2_000 ? input : "{}"))
                }
            }
        }
        attachApp(from: activity, toMessageAt: messageIndex)
        if !isPrivate && !isLocalPrivate {
            let stateName: String
            switch activity.state {
            case .running: stateName = "running"
            case .succeeded: stateName = "succeeded"
            case .failed: stateName = "failed"
            case .cancelled: stateName = "cancelled"
            }
            RemoteSSEBroker.shared.publishStepDelta(
                sessionID: id,
                messageID: messages[messageIndex].id,
                activityID: activity.id,
                title: activity.title,
                toolName: activity.toolName,
                state: stateName
            )
        }
    }

    func attachApp(from activity: ToolActivity, toMessageAt index: Int) {
        guard let app = activity.app, !isLocalPrivate, settings.copilotMCPApps,
              !messages[index].apps.contains(where: { $0.id == app.id }) else { return }
        messages[index].apps.append(app)
    }

    // MARK: - MCP App views

    /// Latest `ui/update-model-context` per view, added to the next prompt.

    func setMCPAppContext(_ app: MCPAppPayload, text: String?) {
        mcpAppContext[app.id] = text.map { (app.serverName.isEmpty ? "MCP" : app.serverName, $0) }
    }

    /// A view's approved `ui/message`: always a literal prompt for the model,
    /// never a `!`/`/` command or an answer to pending input, and without
    /// ambient Mac data. The label also shows where the message came from.
    func submitMCPAppMessage(_ text: String, from app: MCPAppPayload) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        receive(MCPAppHost.chatMessage(trimmed, server: app.serverName),
                mode: .auto, includesAmbientContext: false)
    }

    /// Completion runs on the main actor.
    func mcpAppRequest(_ app: MCPAppPayload, method: String, params: [String: Any],
                       completion: @escaping (Result<[String: Any], Error>) -> Void) {
        guard let backend = copilot as? CopilotBackend else {
            completion(.failure(MCPAppRequestError.sessionUnavailable))
            return
        }
        backend.mcpAppRequest(serverName: app.serverName, method: method, params: params) { result in
            DispatchQueue.main.async { completion(result) }
        }
    }

    func finalizeRunningActivities(as state: ToolActivityState) {
        let now = Date()
        if !isLocalPrivate {
            applyBuildUpdates(BuildTracker.endingUnfinished(in: messages, stopped: state == .cancelled))
        }
        for messageIndex in messages.indices {
            if messages[messageIndex].role == .assistant,
               (messages[messageIndex].runID == currentRunID || messageIndex == messages.indices.last),
               messages[messageIndex].completedAt == nil {
                messages[messageIndex].completedAt = now
            }
            for activityIndex in messages[messageIndex].activities.indices {
                let finalized = finalize(
                    messages[messageIndex].activities[activityIndex],
                    as: state
                )
                messages[messageIndex].activities[activityIndex] = finalized
                if !messages[messageIndex].builds.contains(where: { $0.id == finalized.id }) {
                    messages[messageIndex].recordStepTimeline(finalized, at: now)
                }
                shell.mirror(finalized)
                if messages[messageIndex].runID == currentRunID {
                    recordActivity(finalized, messageID: messages[messageIndex].id)
                }
            }
        }
    }

    func finalize(
        _ activity: ToolActivity,
        as state: ToolActivityState
    ) -> ToolActivity {
        activity.finishing(as: state)
    }

    // MARK: - Subagents

    /// The subagent with this agent ID, searched newest message first.
    func subagent(agentID: String) -> SubagentInfo? {
        guard !agentID.isEmpty else { return nil }
        for message in messages.reversed() {
            for activity in message.activities {
                if let info = activity.subagentActivities
                    .last(where: { $0.subagent?.agentID == agentID })?.subagent {
                    return info
                }
            }
        }
        return nil
    }

    /// Stops one subagent while the rest of the reply keeps going. Completion
    /// runs on the main actor: `true` = stopped, `false` = it had already finished.
    func cancelSubagent(agentID: String, completion: @escaping (Result<Bool, Error>) -> Void) {
        guard let info = subagent(agentID: agentID) else {
            completion(.failure(SubagentCancelError.notFound))
            return
        }
        guard info.isActive else {
            completion(.failure(SubagentCancelError.finished))
            return
        }
        guard info.canCancel, let backend = activeBackend as? SubagentCancelling else {
            completion(.failure(SubagentCancelError.unsupported))
            return
        }
        Log.write("session \(id.uuidString.prefix(8)): stopping subagent \(agentID.prefix(8))")
        backend.cancelSubagent(agentID: agentID) { [weak self] result in
            DispatchQueue.main.async {
                if case .success(true) = result { self?.markSubagentCancelled(agentID: agentID) }
                completion(result)
            }
        }
    }

    /// Also covers a stop confirmed after the turn ended (no more parser events).
    func markSubagentCancelled(agentID: String) {
        func cancelled(_ activity: ToolActivity) -> ToolActivity {
            if let info = activity.subagent, info.agentID == agentID {
                // The turn can end (finalizing it as done) before the stop is confirmed.
                guard info.isActive || info.status == .completed else { return activity }
                var stopped = activity.finishing(as: .cancelled)
                stopped.subagent?.status = .cancelled
                stopped.subagent?.canCancel = false
                return stopped
            }
            var activity = activity
            activity.children = activity.children.map(cancelled)
            return activity
        }
        for messageIndex in messages.indices {
            for activityIndex in messages[messageIndex].activities.indices {
                let current = messages[messageIndex].activities[activityIndex]
                let updated = cancelled(current)
                guard updated != current else { continue }
                messages[messageIndex].activities[activityIndex] = updated
                if messages[messageIndex].runID == currentRunID {
                    recordActivity(updated, messageID: messages[messageIndex].id)
                }
            }
        }
    }

    // MARK: - Message replies

    /// Resolves a client or panel reply request against this session's transcript (or one of its
    /// non-private child tabs when `sourceSessionID` is given), returning a verified reference with
    /// a sanitized excerpt.
    func resolveReplyReference(
        _ request: MessageReplyRequest,
        store: ChildTabStore = .shared
    ) throws -> MessageReplyReference {
        guard !isMuseTab, !isCantripHomeBackground else {
            throw SessionModelSettingsError(409, "This conversation doesn't support message replies.")
        }
        let target: ChatMessage
        let defaultAuthor: String?
        if let childID = request.sourceSessionID {
            guard let record = store.record(childID), record.parentID == id else {
                throw SessionModelSettingsError(404, "That child tab is not part of this conversation.")
            }
            let childMessages = Self.openSessionMessagesProvider?(childID)
                ?? SessionManager.loadArchivedMessages(id: childID)
                ?? []
            guard let found = childMessages.first(where: { $0.id == request.messageID }),
                  found.role != .freshStart else {
                throw SessionModelSettingsError(409, "That message is no longer available in this child tab.")
            }
            target = found
            defaultAuthor = found.author ?? "Child tab · \(record.title)"
        } else {
            guard let found = messages.first(where: { $0.id == request.messageID }),
                  found.role != .freshStart else {
                throw SessionModelSettingsError(409, "That message is no longer available in this conversation.")
            }
            target = found
            defaultAuthor = found.author
        }
        let (author, rawText) = Self.replySource(for: target, defaultAuthor: defaultAuthor,
                                                 isHome: isAttendedHomeOrFamiliar)
        let excerptSource = request.quote ?? rawText
        let excerpt = MessageReplyFormatting.plainExcerpt(from: excerptSource)
        return MessageReplyReference(
            messageID: target.id,
            excerpt: excerpt.isEmpty ? "Previous response" : excerpt,
            author: author,
            sourceSessionID: request.sourceSessionID,
            quote: request.quote
        )
    }

    /// Formats the model-facing context note for a message reply by looking up the referenced
    /// response's full text (falling back to the stored excerpt if it's no longer on disk).
    func replyContextNote(for reference: MessageReplyReference, store: ChildTabStore = .shared) -> String {
        let target: ChatMessage?
        if let childID = reference.sourceSessionID,
           let record = store.record(childID), record.parentID == id {
            let childMessages = Self.openSessionMessagesProvider?(childID)
                ?? SessionManager.loadArchivedMessages(id: childID)
                ?? []
            target = childMessages.first(where: { $0.id == reference.messageID })
        } else {
            target = messages.first(where: { $0.id == reference.messageID })
        }
        let sourceText: String
        if let target {
            sourceText = Self.replySource(for: target, defaultAuthor: reference.author,
                                          isHome: isAttendedHomeOrFamiliar).text
        } else {
            sourceText = reference.quote ?? reference.excerpt
        }
        return MessageReplyFormatting.backendPromptNote(for: reference, sourceText: sourceText)
    }

    private static func replySource(for message: ChatMessage, defaultAuthor: String?,
                                    isHome: Bool) -> (author: String?, text: String) {
        if let child = message.childResult {
            let text = child.displaySummary.isEmpty ? child.prompt : child.displaySummary
            return ("Child tab · \(child.title)", text)
        }
        if let handoff = message.handoffResult {
            let text = handoff.detail.isEmpty ? handoff.summary : handoff.detail
            return (handoff.tabTitle.isEmpty ? defaultAuthor : handoff.tabTitle, text)
        }
        if message.role == .assistant {
            let text = isHome ? CantripHomeProtocol.visibleText(message.text, streaming: false) : message.text
            return (defaultAuthor, text)
        }
        return (defaultAuthor, message.text)
    }
}
