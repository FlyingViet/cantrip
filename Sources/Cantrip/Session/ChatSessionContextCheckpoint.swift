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

    /// One model call of the running turn, with the context it carried.
    func noteContextCheckpoint(_ context: BackendContextUsage) {
        guard let call = context.invocation, watchesContextCheckpoint else { return }
        if contextCheckpoint == nil { contextCheckpoint = ContextCheckpointMonitor() }
        contextCheckpoint?.call(input: call.input, subagent: call.subagent == true)
    }

    /// A tool step of the running turn. A new one that just started is the safe point to ask at:
    /// the agent reads the note after that step's result, never in the middle of it.
    func noteContextCheckpoint(_ activity: ToolActivity) {
        guard activity.toolName != ContextCheckpoint.toolName, watchesContextCheckpoint else { return }
        if contextCheckpoint == nil { contextCheckpoint = ContextCheckpointMonitor() }
        guard contextCheckpoint?.tool(activity.id) == true else { return }
        // A step started after the request: a checkpoint written before it is stale. Only what
        // the agent writes after its last step is read as the checkpoint.
        if case .requested(let reason, _, _) = contextCheckpoint?.phase {
            let reply = messages.last { $0.role == .assistant }
            contextCheckpoint?.phase = .requested(reason, messageID: reply?.id, replyOffset: reply?.text.count ?? 0)
        }
        if contextCheckpoint?.requestOverdue == true {
            Log.write("checkpoint: the turn kept working past the request; asking again later")
            contextCheckpoint?.requestLapsed()
        }
        if activity.state == .running { requestContextCheckpointIfDue() }
    }

    private func requestContextCheckpointIfDue() {
        guard let reason = contextCheckpoint?.reasonToRequest(.standard()) else { return }
        let backend = activeBackend
        guard backend.supportsContextCheckpoints, backend.supportsMidTurnInjection else { return }
        // Put off, not dropped: the monitor asks again some tool calls later.
        contextCheckpoint?.asked(sent: false)
        guard !isWaitingOnBackgroundWatchers, !backend.hasLiveBackgroundWork, pendingInjections.isEmpty,
              pendingInputs.isEmpty, !deferredInjectionDone else {
            Log.write("checkpoint: due (\(reason.rawValue)) but background work or a pending message is open; asking later")
            return
        }
        let generation = streamGeneration
        contextCheckpointFacts { [weak self] facts in
            guard let self, self.streamGeneration == generation, self.contextCheckpoint?.phase == .watching,
                  self.isStreaming else { return }
            guard facts.leases.isEmpty else {
                Log.write("checkpoint: due (\(reason.rawValue)) but the tab holds \(facts.leases.count) lease(s); asking later")
                return
            }
            let reply = self.messages.last { $0.role == .assistant }
            self.contextCheckpoint?.phase = .requested(reason, messageID: reply?.id, replyOffset: reply?.text.count ?? 0)
            self.contextCheckpoint?.asked(sent: true)
            let segment = self.contextCheckpoint?.segment()
            Log.write("checkpoint: asking (\(reason.rawValue)) at \(segment?.toolCalls ?? 0) tool calls, "
                + "context \(segment?.contextTokens ?? 0) tokens, segment \(self.contextCheckpoint?.index ?? 0)")
            backend.injectMidTurn(ContextCheckpoint.requestNote(reason)) { [weak self] result in
                DispatchQueue.main.async {
                    guard let self, self.streamGeneration == generation else { return }
                    if case .accepted = result { return }
                    Log.write("checkpoint: the request did not reach the turn; asking again later")
                    self.contextCheckpoint?.requestLapsed()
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
        guard let monitor = contextCheckpoint, currentRunID != nil,
              let index = messages.lastIndex(where: { $0.role == .assistant }) else { return false }
        let reason: ContextCheckpointPolicy.Reason
        let repaired: Bool
        let reply: String
        switch monitor.phase {
        case .requested(let why, let messageID, let offset), .repairing(let why, let messageID, let offset):
            reason = why
            if case .repairing = monitor.phase { repaired = true } else { repaired = false }
            let text = messages[index].text
            reply = messages[index].id == messageID ? String(text.dropFirst(min(offset, text.count))) : text
        case .watching, .off:
            return false
        }
        let backend = activeBackend
        switch ContextCheckpoint.parse(reply) {
        case .none where !repaired:
            Log.write("checkpoint: asked, and the turn finished its task instead")
            contextCheckpoint?.phase = .watching
            return false
        case .incomplete(let missing) where !repaired:
            Log.write("checkpoint: incomplete (missing \(missing.joined(separator: ", "))); asking once more")
            messages[index].text += "\n\n"
            contextCheckpoint?.phase = .repairing(reason, messageID: messages[index].id, replyOffset: messages[index].text.count)
            sendInContextCheckpoint(ContextCheckpoint.repairPrompt(missing: missing), on: backend,
                                    status: "Checking the checkpoint…")
            return true
        case .none, .incomplete:
            // Never drop a context without a usable checkpoint: this run keeps its session.
            Log.write("checkpoint: still unusable after one retry; this run keeps its context")
            messages[index].text += "\n\n"
            contextCheckpoint?.phase = .off
            sendInContextCheckpoint(ContextCheckpoint.carryOnPrompt("the checkpoint was incomplete"), on: backend,
                                    status: "Thinking…")
            return true
        case .valid(let block):
            let generation = streamGeneration
            statusText = "Saving a checkpoint…"
            armWatchdog()
            contextCheckpointFacts { [weak self] facts in
                guard let self, self.streamGeneration == generation, self.currentRunID != nil,
                      let index = self.messages.lastIndex(where: { $0.role == .assistant }) else { return }
                self.messages[index].text += "\n\n"
                // A lease taken since the request, or background work that outlived the turn: the
                // session stays, and the request comes again later in the segment.
                if !facts.leases.isEmpty || backend.hasLiveBackgroundWork {
                    let why = facts.leases.isEmpty ? "background work is still running" : "this tab holds a lease"
                    Log.write("checkpoint: written, but \(why); keeping the context")
                    self.contextCheckpoint?.requestLapsed()
                    self.sendInContextCheckpoint(ContextCheckpoint.carryOnPrompt(why), on: backend, status: "Thinking…")
                    return
                }
                self.switchContext(at: index, reason: reason, block: block, facts: facts, backend: backend)
            }
            return true
        }
    }

    private func switchContext(at index: Int, reason: ContextCheckpointPolicy.Reason, block: ContextCheckpoint.Block,
                               facts: ContextCheckpoint.Facts, backend: Backend) {
        guard let runID = currentRunID else { return }
        let ended = contextCheckpoint?.segment()
        contextCheckpoint?.checkpointed(reason)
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
        // Earlier turns of the tab reach the new session the way they reach any new session; this
        // run's own work reaches it only through the checkpoint.
        let runStart = messages.firstIndex { $0.runID == runID } ?? messages.count
        let original = contextCheckpointOriginal ?? currentRunPrompt ?? ""
        let prompt = ContextCheckpoint.continuationPrompt(original: original, checkpoint: block, facts: facts,
                                                          segment: segment)
        backend.reset()
        let request = BackendRequest(prompt: prompt, userMessage: currentRunPrompt ?? original,
                                     previousTurns: completedConversationTurns(upTo: runStart), compactReplay: true)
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
        guard let message = messages.last(where: { $0.role == .assistant && $0.runID.map(runs.contains) == true }),
              message.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("```"),
              case .valid(let block) = ContextCheckpoint.parse(message.text) else { return nil }
        return block.text
    }
}
