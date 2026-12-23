import Foundation

/// A tab that moves to another device while it works (docs/distributed-control-plane.md 7.5): the
/// running turn stops at its next checkpoint and the same run goes on over there, or here when the
/// move fails.
struct TabMoveStop {
    enum Reached: Sendable { case parked, idle }
    var device: String
    /// Called once, on the main thread, when nothing runs any more.
    var reached: ((Reached) -> Void)?
    /// Set while the run is parked: continues it on this device.
    var goOnHere: (() -> Void)?
}

extension ChatSession {
    /// The turn wrote its checkpoint and waits for the move. `isStreaming` stays true.
    var isParkedForMove: Bool { moveStop?.goOnHere != nil }

    func stopForMove(to device: String, _ reached: @escaping (TabMoveStop.Reached) -> Void) {
        guard isStreaming else { return reached(.idle) }
        moveStop = TabMoveStop(device: device, reached: reached)
        Log.write("checkpoint: this tab moves at its next step")
    }

    /// The move is off, or came to nothing.
    func dropMoveStop() {
        guard let stop = moveStop else { return }
        moveStop = nil
        stop.goOnHere?()
    }

    /// The turn ended by itself before it could be parked.
    func moveStopTurnEnded() {
        guard let stop = moveStop, stop.goOnHere == nil else { return }
        moveStop = nil
        stop.reached?(.idle)
    }

    /// The checkpoint is written: the run stays open in the journal, for the device that takes it.
    func parkForMove(at index: Int, reason: ContextCheckpointPolicy.Reason, block: ContextCheckpoint.Block, goOnHere: @escaping () -> Void) {
        guard let runID = currentRunID, let stop = moveStop else { return }
        let marker = ToolActivity(id: "context-checkpoint-\(runID.uuidString.prefix(8))-move-\(currentAttempt)", title: "Checkpoint before moving to \(stop.device)",
                                  toolName: ContextCheckpoint.toolName, state: .succeeded, input: reason.rawValue, output: block.text, fileChanges: [])
        updateActivity(marker)
        recordActivity(marker, messageID: messages[index].id)
        OutsideActions.turnEnded(id)
        watchdog?.invalidate()
        watchdog = nil
        statusText = "Moving to \(stop.device)…"
        streamGeneration += 1 // The ended turn has nothing more to say.
        let generation = streamGeneration
        recordMoveInterruption(RunJournal.moveReason)
        persistTranscript()
        moveStop = TabMoveStop(device: stop.device, goOnHere: { [weak self] in
            guard let self, self.streamGeneration == generation, self.currentRunID == runID else { return }
            self.recordResumeAttempt(reason: RunJournal.moveResumeReason)
            goOnHere()
        })
        Log.write("checkpoint: taken for a move; run \(runID.uuidString.prefix(8)) waits")
        Task { [weak self] in
            try? await self?.flushJournal()
            stop.reached?(.parked)
        }
    }

    /// The run goes on elsewhere. The copy that stays here waits for the user, should it ever open again.
    func leaveParkedRun() {
        guard let stop = moveStop, stop.goOnHere != nil else { return }
        moveStop = nil
        streamGeneration += 1
        terminateBackendsForShutdown()
        recordMoveInterruption("This tab went on on \(stop.device).")
        isStreaming = false
        statusText = nil
        persistTranscript()
    }

    /// On the device that took the tab. `mayStart` is false when nobody here asked for this run.
    /// A run whose device was lost goes on as one that was cut off: its last steps may be missing.
    func continueAfterMove(mayStart: Bool, lost: Bool = false) {
        guard !mayStart else { return continueAfterLaunch(moved: !lost) }
        guard restoredRun?.stoppedOnFailure == false else { return }
        recordMoveInterruption(RunJournal.moveHoldReason)
        restoredRun?.stoppedOnFailure = true
        interruptionAwaitsResume = true
        appendRunMessage(ChatMessage(role: .error, text: RunJournal.moveHoldReason, runID: currentRunID))
        persistTranscript()
    }

    private func recordMoveInterruption(_ reason: String) {
        guard let runID = currentRunID else { return }
        var event = RunJournal.Event(sessionID: id, runID: runID, kind: .interruption)
        event.attemptNumber = currentAttempt
        event.reason = reason
        appendRunEvent(event, durable: true)
    }
}
