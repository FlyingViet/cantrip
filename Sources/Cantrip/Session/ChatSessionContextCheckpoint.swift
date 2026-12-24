import Foundation

/// Context checkpoints for a tab's long turns (`ContextCheckpoint`): watching the running segment,
/// asking for the checkpoint between tool calls, and continuing the same run in a new backend
/// session once the agent has written it.
extension ChatSession {
    /// Home chat, Familiar, Specialist Agents and scheduled Home runs keep their context: their
    /// turns are short or start clean already. Private tabs and councils are left alone too.
    var contextCheckpointExempt: Bool {
        isPrivate || isLocalPrivate || isAttendedHomeOrFamiliar || isSpecialistAgent || isCantripHomeBackground
            || isCantripHomeRun || cantripHomeShadow != nil || councilMode || councilRunning
    }

    private var watchesContextCheckpoint: Bool {
        currentRunID != nil && currentRunMode == .single && !contextCheckpointExempt
    }

    /// Feeds one normalized event of the running turn to the checkpoint engine.
    @discardableResult
    private func feedContextCheckpoint(_ event: TurnEvent, capabilities: BackendTurnCapabilities) -> [CheckpointDecision] {
        if contextCheckpoint == nil { contextCheckpoint = ContextCheckpointMonitor() }
        let moving = moveStop != nil
        func policy() -> ContextCheckpointPolicy {
            var policy = ContextCheckpointPolicy.standard()
            if moving { (policy.moving, policy.retrySpacing) = (true, 3) }
            return policy
        }
        return contextCheckpoint?.handle(event, policy: policy(), capabilities: capabilities) ?? []
    }

    /// One model call of the running turn, with the context it carried.
    func noteContextCheckpoint(_ context: BackendContextUsage) {
        guard context.invocation != nil, watchesContextCheckpoint, let call = TurnEvent.modelCall(from: .context(context)) else { return }
        feedContextCheckpoint(call, capabilities: activeBackend.turnCapabilities)
    }

    /// A backend that reports each call as a usage event of its own (Copilot's `assistant.usage`)
    /// instead of a `.context` with an invocation.
    func noteContextCheckpoint(_ usage: BackendUsage) {
        guard usage.modelCalls == 1, watchesContextCheckpoint, let call = TurnEvent.modelCall(from: .usage(usage)) else { return }
        feedContextCheckpoint(call, capabilities: activeBackend.turnCapabilities)
    }

    /// Reply text of the running turn. Read only while a checkpoint is expected, and counted
    /// for a backend whose context size Cantrip estimates.
    func noteContextCheckpoint(text: String) {
        if contextCheckpointCharacters != nil { contextCheckpointCharacters? += text.count }
        guard contextCheckpoint?.wantsText == true else { return }
        feedContextCheckpoint(.text(text), capabilities: activeBackend.turnCapabilities)
    }

    /// The characters this tab's backend session holds, as far as Cantrip can tell: what earlier
    /// turns and this one sent it, and what it wrote and read since.
    private func estimatedContextCharacters(adding more: Int) -> Int {
        if contextCheckpointCharacters == nil {
            contextCheckpointCharacters = messages.reduce(0) { total, message in
                total + message.text.count + message.activities.reduce(0) { $0 + ($1.input?.count ?? 0) + ($1.output?.count ?? 0) }
            }
        }
        contextCheckpointCharacters? += more
        return contextCheckpointCharacters ?? 0
    }

    /// A tool step of the running turn. A new one that just started is the safe point to ask at:
    /// the agent reads the note after that step's result, never in the middle of it.
    func noteContextCheckpoint(_ activity: ToolActivity) {
        guard activity.toolName != ContextCheckpoint.toolName, watchesContextCheckpoint else { return }
        let backend = activeBackend
        let capabilities = backend.turnCapabilities
        let seen = contextCheckpoint?.segment().toolCalls ?? 0
        if feedContextCheckpoint(.toolStarted(id: activity.id), capabilities: capabilities) == [.lapse] {
            Log.write("checkpoint: the turn kept working past the request; asking again later")
        }
        let isNew = (contextCheckpoint?.segment().toolCalls ?? 0) > seen
        if isNew, capabilities.contextUsage == .estimated {
            // The backend reports no size per call: each step is one model call on what the
            // session holds so far.
            let characters = estimatedContextCharacters(adding: activity.input?.count ?? 0)
            feedContextCheckpoint(.modelCall(inputTokens: ContextEstimate.tokens(characters: characters), estimated: true),
                                  capabilities: capabilities)
        }
        guard activity.state == .running else {
            if capabilities.contextUsage == .estimated { _ = estimatedContextCharacters(adding: activity.output?.count ?? 0) }
            let state: TurnEvent.ToolEndState = activity.state == .failed ? .failed : activity.state == .cancelled ? .cancelled : .succeeded
            feedContextCheckpoint(.toolEnded(id: activity.id, state: state), capabilities: capabilities)
            return
        }
        guard isNew else { return }
        let pendingInput = !pendingInjections.isEmpty || !pendingInputs.isEmpty || deferredInjectionDone
        let decisions = feedContextCheckpoint(
            .safePoint(backgroundWork: isWaitingOnBackgroundWatchers || backend.hasLiveBackgroundWork, pendingInput: pendingInput,
                       deliverable: capabilities.noteDelivery != .midTurn || backend.supportsMidTurnInjection),
            capabilities: capabilities)
        for decision in decisions {
            switch decision {
            case .defer(let reason, _):
                Log.write("checkpoint: due (\(reason.rawValue)) but background work or a pending message is open; asking later")
            case .request(let reason, let channel):
                requestContextCheckpoint(reason, over: channel, on: backend, capabilities: capabilities)
            default:
                break
            }
        }
    }

    /// The engine asked for the checkpoint request to go out: after a lease check it goes into
    /// the turn (`midTurn`) or waits for the tab's next Cantrip tool result (`toolResult`).
    private func requestContextCheckpoint(_ reason: ContextCheckpointPolicy.Reason, over channel: BackendTurnCapabilities.NoteDelivery,
                                          on backend: Backend, capabilities: BackendTurnCapabilities) {
        let generation = streamGeneration
        contextCheckpointFacts { [weak self] facts in
            guard let self, self.streamGeneration == generation, self.contextCheckpoint?.phase == .watching,
                  self.isStreaming else { return }
            guard facts.leases.isEmpty else {
                Log.write("checkpoint: due (\(reason.rawValue)) but the tab holds \(facts.leases.count) lease(s); asking later")
                self.feedContextCheckpoint(.hold(.lease), capabilities: capabilities)
                return
            }
            let segment = self.contextCheckpoint?.segment()
            Log.write("checkpoint: asking (\(reason.rawValue)) over \(channel.rawValue) at \(segment?.toolCalls ?? 0) tool calls, "
                + "context \(segment?.contextTokens ?? 0) tokens, segment \(self.contextCheckpoint?.index ?? 0)")
            let note = ContextCheckpoint.requestNote(reason)
            self.steeringReceipts.checkpointAskedAt = Date()
            if channel == .toolResult {
                // The engine hears `sent` when the relay has put the note in a tool result.
                ToolResultNotes.shared.post(tab: self.id, note: note) { [weak self] in
                    DispatchQueue.main.async {
                        guard let self, self.streamGeneration == generation else { return }
                        Log.write("checkpoint: the request went out in a tool result")
                        self.feedContextCheckpoint(.noteDelivery(.sent), capabilities: capabilities)
                    }
                }
                return
            }
            self.feedContextCheckpoint(.noteDelivery(.sent), capabilities: capabilities)
            backend.injectMidTurn(ContextCheckpoint.requestNote(reason)) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.streamGeneration == generation else { return }
                    if case .accepted = result { return }
                    Log.write("checkpoint: the request did not reach the turn; asking again later")
                    self.feedContextCheckpoint(.noteDelivery(.failed), capabilities: capabilities)
                }
            }
        }
    }

    /// What Cantrip knows about this tab: its open waits, leases, child tabs, folder and branch.
    /// The simulator pool and git are read off the main thread.
    func contextCheckpointFacts(_ completion: @escaping (ContextCheckpoint.Facts) -> Void) {
        var facts = ContextCheckpoint.Facts(workdir: workdir)
        let formatter = DateFormatter()
        formatter.dateFormat = "EEE MMM d, h:mm a"
        facts.waits = activeWaits.map { wait in
            "\"\(wait.title)\" (wait \(wait.id.uuidString.prefix(8))"
                + (wait.until.map { ", until \(formatter.string(from: $0))" } ?? "") + ")"
        }
        facts.leases = ResourceLeaseManager.shared.activeLeases().filter { $0.ownerTabID == id }.map {
            "\($0.resource) (lease \($0.id.uuidString.prefix(8)), until \(formatter.string(from: $0.expiresAt)))"
        }
        facts.childTabs = ChildTabStore.shared.children(of: id).filter { !$0.state.isSettled }.map {
            "\"\($0.title)\" (\($0.id.uuidString.prefix(8)), \($0.state.rawValue)"
                + ($0.branch.map { ", branch \($0)" } ?? "") + ")"
        }
        facts.queuedMessages = queued.count
        if let run = currentRunID {
            facts.userNotes = messages.filter { $0.runID == run && $0.role == .user }.dropFirst().map(\.text)
                .filter { $0 != Self.resumePrompt }
        }
        let tab = id.uuidString
        let folder = workdir
        DispatchQueue.global(qos: .userInitiated).async {
            let simulators = SimulatorPool.Store.standard.read().leases.filter { $0.tab == tab }.map {
                "simulator \($0.udid) (\(SimulatorPool.describe($0.key)), lease \($0.shortID))"
            }
            let branch = (try? ProcessRunner.run("/usr/bin/git", ["-C", folder, "symbolic-ref", "--short", "-q", "HEAD"], timeout: 5))
                .flatMap { $0.succeeded ? $0.text.trimmingCharacters(in: .whitespacesAndNewlines) : nil }
            DispatchQueue.main.async {
                facts.leases += simulators
                facts.branch = branch?.isEmpty == false ? branch : nil
                completion(facts)
            }
        }
    }

    /// The backend ended its turn. After a checkpoint request that is not the end of the run:
    /// true when the run goes on (in a new session, or in the same one when the checkpoint can't
    /// be used), false when the agent finished the task instead.
    func continueAfterContextCheckpoint() -> Bool {
        ToolResultNotes.shared.withdraw(tab: id)
        guard contextCheckpoint != nil, currentRunID != nil,
              let index = messages.lastIndex(where: { $0.role == .assistant }) else { return false }
        let backend = activeBackend
        let capabilities = backend.turnCapabilities
        let asked = contextCheckpoint?.wantsText == true
        let decisions = feedContextCheckpoint(.turnEnded(backgroundWork: backend.hasLiveBackgroundWork), capabilities: capabilities)
        switch decisions.first {
        case .repair(let missing):
            Log.write("checkpoint: incomplete (missing \(missing.joined(separator: ", "))); asking once more")
            endCheckpointText(at: index)
            sendInContextCheckpoint(ContextCheckpoint.repairPrompt(missing: missing), on: backend,
                                    status: "Checking the checkpoint…")
            return true
        case .carryOn(let why):
            // Never drop a context without a usable checkpoint: this run keeps its session.
            Log.write(why == .incomplete ? "checkpoint: still unusable after one retry; this run keeps its context"
                                         : "checkpoint: written, but \(why.phrase); keeping the context")
            endCheckpointText(at: index)
            sendInContextCheckpoint(ContextCheckpoint.carryOnPrompt(why), on: backend, status: "Thinking…")
            return true
        case .switchSession(let reason, _, let block):
            let generation = streamGeneration
            statusText = "Saving a checkpoint…"
            armWatchdog()
            contextCheckpointFacts { [weak self] facts in
                guard let self, self.streamGeneration == generation, self.currentRunID != nil,
                      let index = self.messages.lastIndex(where: { $0.role == .assistant }) else { return }
                self.endCheckpointText(at: index)
                // A lease taken since the request: the session stays, and the request comes
                // again later in the segment.
                guard facts.leases.isEmpty else {
                    Log.write("checkpoint: written, but this tab holds a lease; keeping the context")
                    self.feedContextCheckpoint(.hold(.lease), capabilities: capabilities)
                    self.sendInContextCheckpoint(ContextCheckpoint.carryOnPrompt(.lease), on: backend, status: "Thinking…")
                    return
                }
                let goOnHere = { [weak self] in
                    guard let self, let index = self.messages.lastIndex(where: { $0.role == .assistant }) else { return }
                    self.switchContext(at: index, reason: reason, block: block, facts: facts, backend: backend)
                }
                self.moveStop == nil ? goOnHere() : self.parkForMove(at: index, reason: reason, block: block, goOnHere: goOnHere)
            }
            return true
        default:
            if asked { Log.write("checkpoint: asked, and the turn finished its task instead") }
            return false
        }
    }

    /// Ends the segment's text in the reply, closing a checkpoint fence the agent left open so what
    /// comes next is not shown as part of the checkpoint.
    private func endCheckpointText(at index: Int) {
        messages[index].text += ReplyCheckpoints.missingClose(in: messages[index].text) + "\n\n"
    }

    private func switchContext(at index: Int, reason: ContextCheckpointPolicy.Reason, block: ContextCheckpoint.Block,
                               facts: ContextCheckpoint.Facts, backend: Backend) {
        guard let runID = currentRunID else { return }
        var facts = facts
        carryNotes(into: &facts)
        let ended = contextCheckpoint?.segment()
        backend.reset()
        // The new session holds only what the continuation prompt gives it.
        contextCheckpointCharacters = backend.turnCapabilities.contextUsage == .estimated ? 0 : nil
        feedContextCheckpoint(.sessionReset, capabilities: backend.turnCapabilities)
        let segment = contextCheckpoint?.index ?? 1
        Log.write("checkpoint: \(segment) taken (\(reason.rawValue)) after \(ended?.toolCalls ?? 0) tool calls at "
            + "\(ended?.contextTokens ?? 0) context tokens; continuing run \(runID.uuidString.prefix(8)) in a new session")
        // The transcript and the run journal keep the checkpoint as a step of the reply.
        let marker = ToolActivity(
            id: "context-checkpoint-\(runID.uuidString.prefix(8))-\(segment)",
            title: "Checkpoint \(segment): continued in a fresh context",
            toolName: ContextCheckpoint.toolName, state: .succeeded, input: reason.rawValue, output: block.text,
            fileChanges: [])
        updateActivity(marker)
        recordActivity(marker, messageID: messages[index].id)
        // This run's own work reaches the new session only through the checkpoint. Of the tab's
        // earlier turns only the last one goes with it: every step of the segment sends it again.
        let runStart = messages.firstIndex { $0.runID == runID } ?? messages.count
        let original = contextCheckpointOriginal ?? currentRunPrompt ?? ""
        let prompt = ContextCheckpoint.continuationPrompt(original: original, checkpoint: block, facts: facts,
                                                          segment: segment)
        if contextCheckpointCharacters != nil { contextCheckpointCharacters? += prompt.count }
        let request = BackendRequest(prompt: prompt, userMessage: currentRunPrompt ?? original,
                                     previousTurns: completedConversationTurns(upTo: runStart).suffix(ContextCheckpoint.carriedTurns),
                                     compactReplay: true)
        sendInContextCheckpoint(request, on: backend, status: "Continuing in a fresh context…")
    }

    private func sendInContextCheckpoint(_ prompt: String, on backend: Backend, status: String) {
        let runStart = currentRunID.flatMap { run in messages.firstIndex { $0.runID == run } } ?? messages.count
        sendInContextCheckpoint(
            BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: completedConversationTurns(upTo: runStart)),
            on: backend, status: status)
    }

    private func sendInContextCheckpoint(_ request: BackendRequest, on backend: Backend, status: String) {
        statusText = status
        armWatchdog()
        streamGeneration += 1
        let generation = streamGeneration
        turnProfiler?.dispatch()
        backend.send(request, workdir: workdir) { [weak self] event in
            DispatchQueue.main.async {
                guard let self, self.streamGeneration == generation else {
                    if case .inputRequired(let request) = event { request.cancel() }
                    return
                }
                self.handle(event)
            }
        }
    }

    /// The checkpoint a run's reply ends with, for a run interrupted between the checkpoint and
    /// the new session's first words: its resume would otherwise start with neither context.
    func latestContextCheckpoint(runs: [UUID]) -> String? {
        guard let message = messages.last(where: { $0.role == .assistant && !$0.text.isEmpty && $0.runID.map(runs.contains) == true }),
              message.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("```"),
              case .valid(let block) = ContextCheckpoint.parse(message.text) else { return nil }
        return block.text
    }

    /// What a run that goes on after an interruption or a move is told.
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
}
