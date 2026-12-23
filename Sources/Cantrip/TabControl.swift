import Foundation

// MARK: - Live Tab Steering & Clean Pause

struct TabControlError: LocalizedError, Equatable {
    let status: Int
    let message: String
    var errorDescription: String? { message }

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

enum TabSteerDeliveryMode: String, Codable, Equatable, Sendable {
    /// Delivered directly into the active turn at its next tool/model boundary.
    case injected
    /// Backend does not support mid-turn injection (or turn is waiting on watchers); placed at front of queue.
    case queuedAtFront = "queued_at_front"
}

struct TabSteerResult: Equatable, Sendable {
    let tabID: UUID
    let tabTitle: String
    let mode: TabSteerDeliveryMode
    let note: String
    let summary: String
    /// The note's record in the tab (`cantrip tab notes`), and what is known of it now.
    let noteID: UUID
    let status: SteeringNote.Status

    var json: [String: Any] {
        [
            "ok": true,
            "action": "steer",
            "tabID": tabID.uuidString,
            "tabTitle": tabTitle,
            "delivery": mode.rawValue,
            "note": note,
            "summary": summary,
            "noteID": noteID.uuidString,
            "status": status.rawValue,
            "read": status.reachedAgent,
        ]
    }
}

struct TabPauseResult: Equatable, Sendable {
    let tabID: UUID
    let tabTitle: String
    let wasStreaming: Bool
    let checkpointRunID: UUID?
    let queuedCount: Int
    let reason: String?

    var json: [String: Any] {
        var obj: [String: Any] = [
            "ok": true,
            "action": "pause",
            "tabID": tabID.uuidString,
            "tabTitle": tabTitle,
            "wasStreaming": wasStreaming,
            "queuedCount": queuedCount,
            "paused": true,
        ]
        if let checkpointRunID { obj["checkpointRunID"] = checkpointRunID.uuidString }
        if let reason, !reason.isEmpty { obj["reason"] = reason }
        return obj
    }
}

struct TabResumeResult: Equatable, Sendable {
    let tabID: UUID
    let tabTitle: String
    let resumedTurn: Bool
    let resumedQueue: Bool
    let queuedCount: Int

    var json: [String: Any] {
        [
            "ok": true,
            "action": "resume",
            "tabID": tabID.uuidString,
            "tabTitle": tabTitle,
            "resumedTurn": resumedTurn,
            "resumedQueue": resumedQueue,
            "queuedCount": queuedCount,
        ]
    }
}

@MainActor
extension ChatSession {
    static let tabSteerNoteLimit = 4_000
    static let cleanPauseDeliveryStatus = "Paused cleanly. Work is checkpointed; tap Resume to continue or reprioritize queued items."

    /// True when this tab was cleanly paused (checkpointed turn awaiting Resume or paused queue with reason).
    var isTabCleanPaused: Bool {
        tabPausedCheckpointID != nil || tabPausedReason != nil || (queuePaused && !queued.isEmpty)
    }

    /// Formats a non-destructive steering note injected mid-turn.
    nonisolated static func formattedSteeringNote(_ message: String, source: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return "(Live steering note from \(source) — apply at your next step without discarding progress so far): \(trimmed)"
    }

    /// Clears the transient `Steered` indicator once the running turn has acknowledged it with new output/tool work.
    func acknowledgeSteeringIfNeeded(now: Date = Date()) {
        guard let steeredAt = tabSteeredAt, now.timeIntervalSince(steeredAt) >= 1.5 else { return }
        tabSteeredNote = nil
        tabSteeredAt = nil
        remoteMessageRevision = UUID()
    }

    /// Puts a steering note into the running turn, which reads it at its next step, or at the front of
    /// the queue when the backend can't take one now. `completion` runs once the backend took it.
    func steerActiveTurn(
        _ rawMessage: String,
        source: String = "Cantrip",
        completion: @escaping (Result<TabSteerResult, Error>) -> Void
    ) {
        do {
            let sent = try startSteering(rawMessage, source: source) { completion(.success($0)) }
            if sent.mode == .queuedAtFront { completion(.success(sent)) }
        } catch {
            completion(.failure(error))
        }
    }

    /// Synchronous entry point for CLI socket / Home blocks running on MainActor without deadlocking.
    func steerActiveTurnSync(_ rawMessage: String, source: String = "Cantrip") throws -> TabSteerResult {
        try startSteering(rawMessage, source: source, taken: nil)
    }

    /// Records the note in the running reply first, so it is never sent without a trace. `taken`
    /// hears what came of handing it to the backend (not called for a note queued at once).
    private func startSteering(_ rawMessage: String, source: String, taken: ((TabSteerResult) -> Void)?) throws -> TabSteerResult {
        let message = rawMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else {
            throw TabControlError(400, "Give a non-empty steering message.")
        }
        guard message.count <= Self.tabSteerNoteLimit else {
            throw TabControlError(400, "Steering message must be under \(Self.tabSteerNoteLimit) characters.")
        }
        guard !isPrivate, !isLocalPrivate, !isMuseTab else {
            throw TabControlError(403, "Live steering is not available on this tab.")
        }
        guard isStreaming else {
            throw TabControlError(409, "“\(title)” is idle right now. Send a normal message or handoff instead of steering.")
        }

        let note = SteeringNote(source: source, text: message)
        let shortNote = String(message.prefix(160))
        recordSteeringJournalEvent(note: shortNote)
        recordSteeringNote(note)

        guard !isWaitingOnBackgroundWatchers, currentRunMode == .single, activeBackend.supportsMidTurnInjection else {
            enqueueSteeringNoteAtFront(note)
            scheduleDeliveryAtPause()
            return steerResult(note, .queuedAtFront)
        }

        tabSteeredNote = shortNote
        tabSteeredAt = Date()
        statusText = "Steering note sent; not read yet…"
        deliveryStatus = "Steering note sent to “\(title)”."
        remoteMessageRevision = UUID()

        let generation = streamGeneration
        activeBackend.injectMidTurn(note.delivery) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.streamGeneration == generation, self.isStreaming else {
                    // The turn's end, or the checkpoint, has already taken care of the note.
                    taken?(self.steerResult(note, self.steeringNote(note.id)?.status == .queued ? .queuedAtFront : .injected))
                    return
                }
                switch result {
                case .accepted(let nativeID):
                    _ = self.steeringReceipts.observe(.accepted(note.id, nativeID: nativeID))
                    taken?(self.steerResult(note, .injected))
                case .uncertain:
                    // Unread until shown otherwise: it goes into the next context, or runs next.
                    taken?(self.steerResult(note, .injected))
                case .notSent:
                    self.tabSteeredNote = nil
                    self.tabSteeredAt = nil
                    self.enqueueSteeringNoteAtFront(note)
                    taken?(self.steerResult(note, .queuedAtFront))
                }
            }
        }
        return steerResult(note, .injected)
    }

    func steeringNote(_ id: UUID) -> SteeringNote? {
        messages.lazy.reversed().flatMap(\.steeringNotes).first { $0.id == id }
    }

    /// Says what is known now: handed over is not read.
    private func steerResult(_ note: SteeringNote, _ mode: TabSteerDeliveryMode) -> TabSteerResult {
        let check = "`cantrip tab notes \(id.uuidString.prefix(8))` shows when it has"
        let summary = switch mode {
        case .injected: "Sent to “\(title)”; not read yet. It reads the note at its next step: \(check)."
        case .queuedAtFront: "Queued next in “\(title)”; not read yet. It can't take a note into the running turn right now: \(check)."
        }
        return TabSteerResult(tabID: id, tabTitle: title, mode: mode, note: String(note.text.prefix(160)), summary: summary,
                              noteID: note.id, status: steeringNote(note.id)?.status ?? note.status)
    }

    private func recordSteeringJournalEvent(note: String) {
        guard let runID = currentRunID, !isPrivate else { return }
        var event = RunJournal.Event(sessionID: id, runID: runID, kind: .steeringDelivery)
        event.reason = note
        appendRunEvent(event, durable: true)
    }

    /// The queue item keeps the note's ID, so what happens to it is recorded on the note.
    func enqueueSteeringNoteAtFront(_ note: SteeringNote, suffix: String = "") {
        let item = QueuedPrompt(id: note.id, text: note.delivery + suffix, includesAmbientContext: false)
        queued.insert(item, at: 0)
        recordQueueEvent(.queueAdded, item: item)
        setSteeringNote(note.id, .queued)
        deliveryStatus = "Steer note queued next: \(note.text.prefix(160))"
        remoteQueueRevision = UUID()
    }

    /// Cleanly checkpoints the active turn to RunJournal, stops backend execution without losing WIP,
    /// and pauses queue advance so Home or the user can reprioritize before resuming.
    @discardableResult
    func cleanPauseTab(reason: String? = nil) throws -> TabPauseResult {
        guard !isPrivate, !isLocalPrivate, !isMuseTab else {
            throw TabControlError(403, "Clean pause is not available on this tab.")
        }
        let cleanedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveReason = (cleanedReason?.isEmpty == false) ? cleanedReason : nil
        let wasStreaming = isStreaming
        let checkpointID = currentRunID

        tabSteeredNote = nil
        tabSteeredAt = nil
        tabPausedReason = effectiveReason ?? "Paused"

        if wasStreaming {
            if let runID = currentRunID {
                var event = RunJournal.Event(sessionID: id, runID: runID, kind: .interruption)
                event.reason = "clean-pause" + (effectiveReason.map { ": \($0)" } ?? "")
                appendRunEvent(event, durable: true)
            }
            tabPausedCheckpointID = checkpointID
            interruptionAwaitsResume = true
            canResume = currentRunPrompt != nil
            queuePaused = true

            streamGeneration += 1
            if councilRunning {
                cancelCouncilBackends()
                councilRunning = false
            }
            cancelInputs()
            activeBackend.cancel()
            finalizeRunningActivities(as: .cancelled)
            finishStream(dequeue: false, notify: false)
            deliveryStatus = effectiveReason.map { "Paused cleanly (\($0)). Tap Resume to continue from checkpoint." }
                ?? Self.cleanPauseDeliveryStatus
        } else {
            if !queued.isEmpty {
                queuePaused = true
            }
            deliveryStatus = effectiveReason.map { "Paused (\($0)). Tap Resume to continue." }
                ?? Self.cleanPauseDeliveryStatus
        }
        remoteMessageRevision = UUID()
        remoteQueueRevision = UUID()

        return TabPauseResult(
            tabID: id,
            tabTitle: title,
            wasStreaming: wasStreaming,
            checkpointRunID: wasStreaming ? checkpointID : tabPausedCheckpointID,
            queuedCount: queued.count,
            reason: effectiveReason
        )
    }

    /// Resumes a cleanly paused tab: continues its checkpointed turn first (if any), then unlocks the queue.
    @discardableResult
    func resumePausedTab() throws -> TabResumeResult {
        guard !isPrivate, !isLocalPrivate, !isMuseTab else {
            throw TabControlError(403, "Resume is not available on this tab.")
        }
        let hadCheckpoint = (tabPausedCheckpointID != nil || canResume) && currentRunPrompt != nil && !isStreaming
        let hadPausedQueue = queuePaused

        tabPausedCheckpointID = nil
        tabPausedReason = nil
        tabSteeredNote = nil
        tabSteeredAt = nil
        remoteMessageRevision = UUID()
        remoteQueueRevision = UUID()

        var resumedTurn = false
        var resumedQueue = false

        if hadCheckpoint {
            queuePaused = false
            deliveryStatus = "Resuming from clean pause checkpoint…"
            performResume(auto: false, reason: "clean-pause-resume")
            resumedTurn = true
            resumedQueue = hadPausedQueue
        } else if hadPausedQueue {
            resumeQueue()
            resumedQueue = true
        } else {
            deliveryStatus = nil
        }

        return TabResumeResult(
            tabID: id,
            tabTitle: title,
            resumedTurn: resumedTurn,
            resumedQueue: resumedQueue,
            queuedCount: queued.count
        )
    }
}

// MARK: - Authorized Service (CLI + Home Blocks)

@MainActor
enum TabControlService {
    static func resolveTab(
        reference: String,
        from callerID: UUID?,
        manager: SessionManager
    ) throws -> ChatSession {
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TabControlError(400, "Specify a tab ID or title.")
        }
        let candidates = manager.sessions + Array(manager.agentSessions.values)
        let match: ChatSession?
        if let uuid = UUID(uuidString: trimmed) {
            match = candidates.first { $0.id == uuid }
        } else {
            let lower = trimmed.lowercased()
            let prefixMatches = candidates.filter { $0.id.uuidString.lowercased().hasPrefix(lower) }
            if prefixMatches.count == 1 {
                match = prefixMatches[0]
            } else {
                match = candidates.first { $0.title.lowercased() == lower }
            }
        }
        guard let target = match else {
            if let away = AwayTabs.find(trimmed) {
                throw TabControlError(409, "“\(away.title)” runs on \(away.deviceName). Use `cantrip tab steer|pause|resume|model \(away.id.uuidString)` for it.")
            }
            throw TabControlError(404, "No open tab matches “\(trimmed)”.")
        }
        guard isAuthorized(callerID: callerID, target: target, manager: manager) else {
            throw TabControlError(403, "Only Cantrip Home, the terminal, or a parent tab can steer, pause or change the model of another tab.")
        }
        return target
    }

    private static func isAuthorized(callerID: UUID?, target: ChatSession, manager: SessionManager) -> Bool {
        guard let callerID else { return true }
        if callerID == target.id { return true }
        if callerID == ChatSession.cantripHomeID { return true }
        if callerID == ChatSession.familiarID {
            return target.isSpecialistAgent || target.isFamiliar
        }
        if ChildTabStore.shared.record(target.id)?.parentID == callerID {
            return true
        }
        return false
    }

    static func steer(
        tabReference: String,
        message: String,
        from callerID: UUID?,
        manager: SessionManager
    ) throws -> TabSteerResult {
        let target = try resolveTab(reference: tabReference, from: callerID, manager: manager)
        let sourceLabel: String
        if callerID == ChatSession.cantripHomeID { sourceLabel = "Cantrip Home" }
        else if callerID == ChatSession.familiarID { sourceLabel = "Familiar" }
        else if let callerID, let caller = manager.sessions.first(where: { $0.id == callerID }) { sourceLabel = caller.title }
        else { sourceLabel = "Cantrip CLI" }
        return try target.steerActiveTurnSync(message, source: sourceLabel)
    }

    static func pause(
        tabReference: String,
        reason: String?,
        from callerID: UUID?,
        manager: SessionManager
    ) throws -> TabPauseResult {
        let target = try resolveTab(reference: tabReference, from: callerID, manager: manager)
        return try target.cleanPauseTab(reason: reason)
    }

    static func resume(
        tabReference: String,
        from callerID: UUID?,
        manager: SessionManager
    ) throws -> TabResumeResult {
        let target = try resolveTab(reference: tabReference, from: callerID, manager: manager)
        return try target.resumePausedTab()
    }
}

// MARK: - Declarative `cantrip-tab-control` Home Block

struct CantripHomeTabControlProposal: Decodable, Equatable {
    let action: String
    let tabID: String
    let message: String?
    let reason: String?
    var model: String? = nil
    var effort: String? = nil
    var backend: String? = nil
}

@MainActor
enum CantripHomeTabControlBlocks {
    static var protocolGuidance: String {
        """
        Live tab steering and clean pause (`cantrip-tab-control` block or CLI):
        - Use `cantrip tab steer TAB_ID "message"` (or a `cantrip-tab-control` block with `"action":"steer"`) to put a steering note into a running tab without restarting it or losing context. The tab reads it at its next step, so the reply says "not read yet"; `cantrip tab notes TAB_ID` lists every note sent to that tab with whether and when it was read. A note always arrives: one sent while the tab writes a checkpoint goes into its new context, and one its turn never read runs next.
        - Use `cantrip tab pause TAB_ID [--reason "..."]` (or `"action":"pause"`) to checkpoint an active turn cleanly to RunJournal and pause queue advance so you can reprioritize without losing work in progress.
        - Use `cantrip tab resume TAB_ID` (or `"action":"resume"`) to continue from the clean-pause checkpoint and unlock queued work.
        - Use `cantrip tab model TAB_ID` to see a tab's backend, model, effort and whether the owner pinned its model or Smart tier routing chooses it. `cantrip tab model TAB_ID MODEL|fast|standard|deep|default [--effort E] [--backend NAME]` (or `"action":"model"`) changes it while the tab is idle: a model name pins it, a tier or `default` lets routing choose. Pin a model only when the owner asks for that model; otherwise prefer `default` or a tier so routing picks per turn.
        - Block schema (`cantrip-tab-control`): `{"action":"steer|pause|resume|model","tabID":"tab UUID","message":"steering note (for steer)","reason":"optional pause reason","model":"model, tier or default (for model)","effort":"optional effort","backend":"optional backend: mac, copilot, claude, codex, antigravity, acp"}`.
        """
    }

    static func apply(_ payload: String, allowed: Bool, from callerID: UUID) throws -> String {
        guard allowed else {
            throw CantripHomeError(403, "Only attended Cantrip Home or Familiar chats can emit `cantrip-tab-control` blocks.")
        }
        guard let manager = CantripHomeDelegations.shared.attachedManager else {
            throw CantripHomeError(503, "Session manager is unavailable.")
        }
        let proposal = try CantripHomeProtocol.decode(CantripHomeTabControlProposal.self, from: payload)
        switch proposal.action.lowercased() {
        case "steer":
            let message = (proposal.message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !message.isEmpty else {
                throw CantripHomeError(422, "`cantrip-tab-control` steer needs a non-empty `message`.")
            }
            let result = try TabControlService.steer(tabReference: proposal.tabID, message: message, from: callerID, manager: manager)
            return result.summary
        case "pause":
            let result = try TabControlService.pause(tabReference: proposal.tabID, reason: proposal.reason, from: callerID, manager: manager)
            return result.wasStreaming
                ? "Cleanly paused **\(result.tabTitle)** (checkpointed active turn; \(result.queuedCount) queued item(s) held)."
                : "Paused **\(result.tabTitle)** (\(result.queuedCount) queued item(s) held)."
        case "resume":
            let result = try TabControlService.resume(tabReference: proposal.tabID, from: callerID, manager: manager)
            return result.resumedTurn
                ? "Resumed **\(result.tabTitle)** from its clean-pause checkpoint."
                : "Resumed **\(result.tabTitle)**."
        case "model":
            do {
                let result = try TabControlService.model(tabReference: proposal.tabID, model: proposal.model,
                                                         effort: proposal.effort, backend: proposal.backend,
                                                         from: callerID, manager: manager)
                return result.text
            } catch let error as TabControlError {
                throw CantripHomeError(error.status, error.message)
            }
        default:
            throw CantripHomeError(422, "`cantrip-tab-control` `action` must be `steer`, `pause`, `resume`, or `model`.")
        }
    }
}
