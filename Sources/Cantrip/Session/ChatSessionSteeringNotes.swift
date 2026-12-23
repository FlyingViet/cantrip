import Foundation

/// One note put into a tab's running turn from outside (`cantrip tab steer`, the Steer button, a
/// `cantrip-tab-control` block), with what became of it. Saved with the reply it was sent during,
/// and shown there as a step, so it can be audited later (`cantrip tab notes`, `cantrip tab read`).
struct SteeringNote: Codable, Equatable, Identifiable {
    enum Status: String, Codable, CaseIterable {
        /// Handed to the backend (or on its way); the agent hasn't got to it.
        case sent
        /// The agent took it in.
        case read
        /// The turn's context was replaced, or the turn resumed: the new prompt holds the whole note.
        case carried
        /// Waiting in the tab's queue, in front.
        case queued
        /// Went out from the queue as a message of its own.
        case delivered
        /// Someone took it out of the queue before it ran.
        case removed

        /// The agent has it, or was given it.
        var reachedAgent: Bool { self == .read || self == .carried || self == .delivered }
    }

    static let toolName = "Cantrip steering note"
    static let activityPrefix = "steering-note-"

    let id: UUID
    let source: String
    let text: String
    let sentAt: Date
    var status: Status = .sent
    var changedAt: Date?

    /// What the agent reads.
    var delivery: String { ChatSession.formattedSteeringNote(text, source: source) }

    var statusText: String {
        let at = changedAt.map { " at \(Self.clock($0))" } ?? ""
        switch status {
        case .sent: return "not read yet"
        case .read: return "read\(at)"
        case .carried: return "given to the agent's new context in full\(at)"
        case .queued: return "not read yet; queued as the tab's next message"
        case .delivered: return "delivered as a message of its own\(at)"
        case .removed: return "not read: removed from the queue\(at)"
        }
    }

    var line: String { "Steering note from \(source), sent \(Self.clock(sentAt)): \(statusText)" }

    var json: [String: Any] {
        var value: [String: Any] = [
            "id": id.uuidString, "from": source, "text": text, "sentAt": sentAt.timeIntervalSince1970,
            "status": status.rawValue, "read": status.reachedAgent, "statusText": statusText,
        ]
        value["changedAt"] = changedAt?.timeIntervalSince1970
        return value
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d, h:mm:ss a"
        return formatter.string(from: date)
    }

    // MARK: - As a step of the reply

    /// The step clients draw. It is never "running": a turn's end would mark it finished.
    var activity: ToolActivity {
        var output = "Status: \(status.rawValue) (\(statusText))\nFrom: \(source)\nSent: \(sentAt.timeIntervalSince1970)"
        if let changedAt { output += "\nChanged: \(changedAt.timeIntervalSince1970)" }
        var activity = ToolActivity(id: Self.activityPrefix + id.uuidString, title: "Steering note from \(source): \(statusText)",
                                    toolName: Self.toolName, state: .succeeded, input: text, output: output, fileChanges: [])
        activity.startedAt = sentAt
        activity.finishedAt = changedAt ?? sentAt
        return activity
    }

    /// The note in a step the run journal gave back after a crash.
    init?(activity: ToolActivity) {
        guard activity.toolName == Self.toolName, activity.id.hasPrefix(Self.activityPrefix),
              let id = UUID(uuidString: String(activity.id.dropFirst(Self.activityPrefix.count))), let text = activity.input else { return nil }
        var fields: [String: String] = [:]
        for line in (activity.output ?? "").split(separator: "\n") {
            guard let colon = line.range(of: ": ") else { continue }
            fields[String(line[..<colon.lowerBound])] = String(line[colon.upperBound...])
        }
        self.init(id: id, source: fields["From"] ?? "Cantrip", text: text,
                  sentAt: fields["Sent"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:)) ?? activity.startedAt ?? Date(),
                  status: fields["Status"]?.split(separator: " ").first.flatMap { Status(rawValue: String($0)) } ?? .sent,
                  changedAt: fields["Changed"].flatMap(Double.init).map(Date.init(timeIntervalSince1970:)))
    }

    init(id: UUID = UUID(), source: String, text: String, sentAt: Date = Date(), status: Status = .sent, changedAt: Date? = nil) {
        (self.id, self.source, self.text, self.sentAt, self.status, self.changedAt) = (id, source, text, sentAt, status, changedAt)
    }
}

/// Which notes the running turn has taken in. A backend that reports it says so (`inputRead`).
/// For one that doesn't, a note counts as read once a model call that began after the note
/// arrived has produced something: the backend adds waiting input to the next call it makes.
struct SteeringReceipts: Equatable {
    enum Signal: Equatable {
        /// The backend took the note (`nativeID` when it will report reading it).
        case accepted(UUID, nativeID: String?)
        case toolEnded(String)
        case modelCallEnded
        case output
        case inputRead([String])
        /// The turn's session was replaced or the run ended.
        case reset
    }

    private struct Live: Equatable {
        let id: UUID
        let nativeID: String?
        var toolEnded = false
        var callEnded = false
    }

    private var live: [Live] = []
    private var endedTools: Set<String> = []
    /// When the running checkpoint request went out: what arrives after it may be missing from the checkpoint.
    var checkpointAskedAt: Date?

    /// The notes this signal shows were read.
    mutating func observe(_ signal: Signal) -> [UUID] {
        switch signal {
        case .accepted(let id, let nativeID):
            live.append(Live(id: id, nativeID: nativeID))
            return []
        case .toolEnded(let id):
            guard endedTools.insert(id).inserted else { return [] }
            for index in live.indices { live[index].toolEnded = true }
            return []
        case .output:
            return take { $0.nativeID == nil && $0.toolEnded }
        case .modelCallEnded:
            // The call that just ended may have begun before the note; the one after it can't have.
            let read = take { $0.nativeID == nil && ($0.toolEnded || $0.callEnded) }
            for index in live.indices { live[index].callEnded = true }
            return read
        case .inputRead(let ids):
            return take { $0.nativeID.map(ids.contains) == true }
        case .reset:
            live = []
            endedTools = []
            return []
        }
    }

    private mutating func take(_ matches: (Live) -> Bool) -> [UUID] {
        let ids = live.filter(matches).map(\.id)
        if !ids.isEmpty { live.removeAll { ids.contains($0.id) } }
        return ids
    }
}

extension ChatMessage {
    /// Keeps the note and the step that shows it in line.
    mutating func setSteeringNote(_ note: SteeringNote) {
        if let index = steeringNotes.firstIndex(where: { $0.id == note.id }) { steeringNotes[index] = note } else { steeringNotes.append(note) }
        let step = note.activity
        if let index = activities.firstIndex(where: { $0.id == step.id }) { activities[index] = step } else { activities.append(step) }
        recordStepTimeline(step)
    }

    /// After a crash the journal gives back the steps; the notes among them count again.
    mutating func restoreSteeringNotes() {
        for note in activities.compactMap(SteeringNote.init(activity:)) {
            if let index = steeringNotes.firstIndex(where: { $0.id == note.id }) {
                if (note.changedAt ?? note.sentAt) >= (steeringNotes[index].changedAt ?? steeringNotes[index].sentAt) { steeringNotes[index] = note }
            } else {
                steeringNotes.append(note)
            }
        }
    }
}

@MainActor
extension ChatSession {
    /// Every note sent to this tab, oldest first (`runs` nil: all runs).
    func steeringNotes(runs: [UUID]? = nil) -> [SteeringNote] {
        guard let runs else { return messages.flatMap(\.steeringNotes) }
        return messages.filter { message in
            guard let run = message.runID else { return false }
            return runs.contains(run)
        }.flatMap(\.steeringNotes)
    }

    /// A queued item that is a steering note: it keeps its note's ID.
    func isQueuedSteeringNote(_ item: QueuedPrompt) -> Bool {
        item.text.hasPrefix("(Live steering note from ") && messages.contains { $0.steeringNotes.contains { $0.id == item.id } }
    }

    /// Runs even while the tab owns an active wait: a waiter's notice, or a note for the work at hand.
    func runsDuringActiveWaits(_ item: QueuedPrompt) -> Bool {
        item.waitNotice != nil || isQueuedSteeringNote(item)
    }

    func recordSteeringNote(_ note: SteeringNote) {
        guard let index = messages.lastIndex(where: { $0.role == .assistant }) else { return }
        saveSteeringNote(note, at: index)
    }

    func setSteeringNote(_ id: UUID, _ status: SteeringNote.Status, now: Date = Date()) {
        guard let index = messages.lastIndex(where: { $0.steeringNotes.contains { $0.id == id } }),
              var note = messages[index].steeringNotes.first(where: { $0.id == id }), note.status != status else { return }
        note.status = status
        note.changedAt = now
        saveSteeringNote(note, at: index)
        Log.write("steer: note \(id.uuidString.prefix(8)) \(status.rawValue)")
    }

    private func saveSteeringNote(_ note: SteeringNote, at index: Int) {
        messages[index].setSteeringNote(note)
        if messages[index].runID == currentRunID { recordActivity(note.activity, messageID: messages[index].id) }
        remoteMessageRevision = UUID()
        persistTranscript(modifiedMessageID: messages[index].id)
    }

    /// Feeds one backend event of the running turn to the receipts.
    func noteSteeringReceipts(_ event: BackendEvent) {
        let signal: SteeringReceipts.Signal
        switch event {
        case .textDelta(let text), .thinkingDelta(let text):
            guard !text.isEmpty else { return }
            signal = .output
        case .activity(let activity):
            guard activity.state != .running, activity.toolName != SteeringNote.toolName else { return }
            signal = .toolEnded(activity.id)
        case .context(let context):
            guard let call = context.invocation, call.subagent != true else { return }
            signal = .modelCallEnded
        case .usage(let usage):
            guard usage.modelCalls == 1 else { return }
            signal = .modelCallEnded
        case .inputRead(let ids): signal = .inputRead(ids)
        default: return
        }
        for id in steeringReceipts.observe(signal) { setSteeringNote(id, .read) }
    }

    // MARK: - The turn ends, or its context is replaced

    /// The turn is over and the backend won't read these any more: they run next, in the order sent.
    func requeueUnreadSteeringNotes() {
        _ = steeringReceipts.observe(.reset)
        guard let run = currentRunID else { return }
        let unread = steeringNotes(runs: [run]).filter { $0.status == .sent }
        for note in unread.reversed() {
            enqueueSteeringNoteAtFront(note, suffix: "\n\n(Cantrip: the turn ended before you were seen to read this note. "
                + "If you already acted on it, say so in one line and do nothing more.)")
        }
        if !unread.isEmpty { Log.write("steer: \(unread.count) note(s) the turn didn't read run next") }
    }

    /// The backend's turn ended but it goes on by itself to read what it was sent at the end.
    func continueForLateInput() {
        if contextCheckpoint?.hasUsableCheckpoint == true, pendingInjections.isEmpty, continueAfterContextCheckpoint() { return }
        if let index = messages.lastIndex(where: { $0.role == .assistant }) { messages[index].breaksBeforeText = true }
        statusText = "Reading a note that arrived at the end…"
        Log.write("steer: the turn goes on to read what arrived as it ended")
    }

    /// What this run was told after its first message, for the context that replaces it: in full
    /// whatever the agent may not have worked into its checkpoint. Marks those notes given.
    func carryNotes(into facts: inout ContextCheckpoint.Facts, now: Date = Date()) {
        guard let run = currentRunID else { return }
        let asked = steeringReceipts.checkpointAskedAt ?? now
        steeringReceipts.checkpointAskedAt = nil
        var late: [(at: Date, text: String)] = []
        facts.userNotes = []
        for message in messages.filter({ $0.runID == run && $0.role == .user }).dropFirst() where message.text != Self.resumePrompt {
            if let at = message.createdAt, at >= asked {
                late.append((at, "Message added to this turn, \(SteeringNote.clock(at)):\n"
                    + ContextCheckpoint.clipMiddle(message.text, to: ContextCheckpoint.originalLimit)))
            } else {
                facts.userNotes.append(message.text)
            }
        }
        facts.steeringNotes = []
        for note in steeringNotes(runs: [run]) where note.status != .queued && note.status != .removed {
            if note.status == .sent || note.sentAt >= asked {
                late.append((note.sentAt, "Steering note from \(note.source), sent \(SteeringNote.clock(note.sentAt)):\n\(note.text)"))
                setSteeringNote(note.id, .carried, now: now)
            } else if note.status != .delivered {
                facts.steeringNotes.append("From \(note.source), \(SteeringNote.clock(note.sentAt)): \(note.text)")
            }
        }
        facts.lateNotes = late.sorted { $0.at < $1.at }.map(\.text)
        _ = steeringReceipts.observe(.reset)
        if !late.isEmpty { Log.write("checkpoint: \(late.count) note(s) sent during the checkpoint go into the new context in full") }
    }

    /// The notes of an interrupted run for the prompt that resumes or replaces it, and marks the
    /// unread ones given. Queued ones are still on their way by themselves.
    func steeringNotesForResume(runs: [UUID]) -> String? {
        let notes = steeringNotes(runs: runs).filter { $0.status != .queued && $0.status != .removed && $0.status != .delivered }
        guard !notes.isEmpty else { return nil }
        let text = "Steering notes sent to this task while it ran, oldest first (follow each that still applies):\n"
            + notes.map { "- From \($0.source), \(SteeringNote.clock($0.sentAt)), \($0.status == .sent ? "never read" : "read once"): \($0.text)" }
                .joined(separator: "\n")
        for note in notes where note.status == .sent { setSteeringNote(note.id, .carried) }
        return text
    }

    /// A redirect's preamble: a stateless backend gets the interrupted turn's work log, and every
    /// backend the notes that turn never read.
    func redirectContext() -> String? {
        let runs = currentRunID.map { [$0] } ?? []
        let unread = steeringNotes(runs: runs).contains { $0.status == .sent }
        let context = (backendKeepsSession ? [] : [interruptedStepSummary(), interruptedUserContext()].compactMap { $0 })
            + [unread || !backendKeepsSession ? steeringNotesForResume(runs: runs) : nil].compactMap { $0 }
        return context.isEmpty ? nil : "(Context — my interrupted request:\n\(context.joined(separator: "\n\n")))"
    }
}
