import Foundation

/// Append-only, crash-tolerant state for a session's runs. Each event is one
/// JSON line; replay ignores a partial tail and preserves complete records.
/// Unacknowledged events still waiting on the writer can be lost in a crash.
final class RunJournal {
    enum EventKind: String, Codable {
        case turnStarted = "turn_started"
        case messageStarted = "message_started"
        case output
        case toolActivity = "tool_activity"
        case artifact
        case queueAdded = "queue_added"
        case queueRemoved = "queue_removed"
        case queueCleared = "queue_cleared"
        case queueReordered = "queue_reordered"
        case messageRouted = "message_routed"
        case steeringDelivery = "steering_delivery"
        case attempt
        case backendSwitched = "backend_switched"
        case usage
        case interruption
        case approval
        case cancelled
        case result
        case conversationReset = "conversation_reset"
        /// A backend's process ended a turn abnormally: its exit status, stderr and what Cantrip did.
        case backendExit = "backend_exit"
        /// Events between a failed write and the journal's recovery were lost (`recover`).
        case historyGap = "history_gap"
    }

    enum Mode: String, Codable {
        case single
        case council
        case shell
        case script
    }

    struct QueueItem: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
        let includesAmbientContext: Bool
        var waitNotice: WaitNotice? = nil
        var replyTo: MessageReplyReference? = nil
        var queuedAt: Date?
        var typedByUser: Bool? = nil
    }

    struct FileChange: Codable, Hashable {
        let id: String
        let path: String
        let diff: String
    }

    struct Activity: Codable, Hashable {
        let id: String
        let title: String
        let toolName: String
        let state: String
        let input: String?
        let output: String?
        let fileChanges: [FileChange]
        let terminalCommand: String?
        let children: [Activity]
        /// `children` holds only the steps that changed since this activity was last journaled
        /// (a subagent with hundreds of steps otherwise rewrote all of them on every step).
        /// Replay merges them into the earlier record by ID.
        var childrenDelta: Bool? = nil

        /// This record with `children` replaced (by ID, new ones appended) over `previous`'s.
        func merged(over previous: Activity) -> Activity {
            var children = previous.children
            var positions = Dictionary(children.enumerated().map { ($0.element.id, $0.offset) },
                                       uniquingKeysWith: { _, last in last })
            for child in self.children {
                if let index = positions[child.id] {
                    children[index] = child
                } else {
                    positions[child.id] = children.count
                    children.append(child)
                }
            }
            return withChildren(children, delta: false)
        }

        func withChildren(_ children: [Activity], delta: Bool) -> Activity {
            Activity(id: id, title: title, toolName: toolName, state: state, input: input, output: output,
                     fileChanges: fileChanges, terminalCommand: terminalCommand, children: children,
                     childrenDelta: delta ? true : nil)
        }
    }

    struct Artifact: Codable, Equatable {
        let path: String
        let kind: String
        let content: String?
    }

    struct Usage: Codable, Equatable {
        let backend: String
        let inputTokens: Int
        let outputTokens: Int
        let costUSD: Double
    }

    struct Event: Codable, Equatable {
        var schemaVersion = 1
        var sequence = 0
        let timestamp: Date
        let sessionID: UUID
        let runID: UUID
        let kind: EventKind

        var prompt: String?
        var mode: Mode?
        var backends: [String]?
        var backend: String?
        var workdir: String?
        var includesAmbientContext: Bool?

        var messageID: UUID?
        var role: String?
        var text: String?
        /// Character offset in the target message when streaming `output` deltas (for SSE merge).
        var textOffset: Int?
        var author: String?
        var channel: String?
        /// The prompt that started the message's thread (ChatMessage.threadID).
        var threadID: UUID?

        var activity: Activity?
        var artifact: Artifact?
        var queueItem: QueueItem?
        var queueItemID: UUID?
        /// Further queue items a turn handles together with `queueItemID`; starting it claims them all.
        var queueItemIDs: [UUID]?
        /// Authoritative queue order recorded by `.queueReordered`.
        var queueOrder: [UUID]?
        var nativeMessageID: String?
        var attemptNumber: Int?
        var reason: String?
        /// `interruption` and `result`: why the turn ended, when it didn't simply finish.
        var turnEnd: TurnEnd?
        var usage: Usage?
        var tool: String?
        var decision: String?
        var decidedBy: String?
        var status: String?
        var durationMS: Int?
        var summaryDigest: String?
        /// `backend_exit`: the process's exit status and its stderr (secrets masked, capped).
        var exitStatus: Int32?
        var stderr: String?

        init(
            timestamp: Date = Date(),
            sessionID: UUID,
            runID: UUID,
            kind: EventKind
        ) {
            self.timestamp = timestamp
            self.sessionID = sessionID
            self.runID = runID
            self.kind = kind
        }

        var claimedQueueItemIDs: [UUID] {
            (queueItemID.map { [$0] } ?? []) + (queueItemIDs ?? [])
        }
    }

    struct RecoveredMessage: Equatable {
        let id: UUID
        let role: String
        var text: String
        let author: String?
        var activities: [Activity]
        var threadID: UUID? = nil
    }

    struct RecoveredRun: Equatable {
        let id: UUID
        let prompt: String
        let mode: Mode
        let backends: [String]
        var backend: String?
        let workdir: String
        let includesAmbientContext: Bool
        let startedAt: Date
        var messages: [RecoveredMessage]
        var attemptNumber: Int
        var lastInterruptionReason: String?
        /// Automatic resumes after Cantrip relaunched mid-run; bounded so a run that keeps
        /// crashing Cantrip can't loop.
        var launchResumes = 0
        /// The run failed and was waiting for Continue (not cut off by Cantrip exiting).
        var stoppedOnFailure = false
        /// Why some of this run's events are missing (a write failed and the journal recovered later).
        var missingHistory: String? = nil

        var hasProgress: Bool {
            messages.contains {
                ($0.role == "assistant" && !$0.text.isEmpty)
                    || !$0.activities.isEmpty
            }
        }
    }

    struct RecoveryState: Equatable {
        let activeRun: RecoveredRun?
        let queued: [QueueItem]
        let lastRunID: UUID?
    }

    /// The attempt reason recorded when a run resumes because Cantrip relaunched.
    static let launchResumeReason = "launch-resume"
    /// The interruption recorded for a run restored after Cantrip exited mid-run.
    static let exitInterruptionReason = "Cantrip exited before the run reached a terminal state."
    /// The interruption recorded when a graceful restart checkpoints an active run before exiting.
    static let gracefulRestartReason = "Cantrip restarted gracefully before the run reached a terminal state."

    /// The interruption recorded when a run stops at a checkpoint because its tab moves to another device,
    /// and the attempt recorded when it goes on.
    static let moveReason = "The tab moved to another device."
    static let moveResumeReason = "move-resume"
    /// Begins what the tab says when the device that ran it was lost.
    static let lostReason = "The device that ran this task was lost."
    /// Nobody asked for the run on the device that has the tab now.
    static let moveHoldReason = "This task was running on another device. Continue it when you're ready."

    static func isRestartInterruptionReason(_ reason: String?) -> Bool {
        reason == exitInterruptionReason || reason == gracefulRestartReason || reason == moveReason || reason?.hasPrefix(lostReason) == true
    }

    static var defaultDirectory: URL {
        CantripPaths.cache("runs")
    }

    /// Long-lived tabs otherwise accumulate every streamed delta and tool
    /// snapshot, and opening a multi-GB journal stalls launch.
    static let defaultCompactionThreshold: UInt64 = 4 << 20
    private static let terminalKinds: Set<EventKind> = [.result, .cancelled, .conversationReset]

    let sessionID: UUID
    let fileURL: URL
    private let stateStore: StateStore?
    private let compactionThreshold: UInt64

    private static let writer = DispatchQueue(label: "cantrip.run-journal", qos: .utility)
    private final class WeakJournal {
        weak var value: RunJournal?
        init(_ value: RunJournal) { self.value = value }
    }
    private static var openJournals: [WeakJournal] = []
    private var handle: FileHandle?
    private var nextSequence = 1
    private var failure: Error?
    private var lastSynchronization: UInt64 = 0
    private var needsSynchronization = false
    /// The size past which a write schedules compaction again (`compactIfNeeded` sets it).
    private var nextCompactionSize: UInt64 = 0
    private var compactionScheduled = false
    private let synchronize: (FileHandle) throws -> Void
    private let writeData: (FileHandle, Data) throws -> Void

    /// True when this journal stores events in embedded SQLite (`session_events`) rather than JSONL.
    var usesSQLite: Bool { stateStore != nil }

    init(sessionID: UUID, directory: URL? = nil,
         stateStore: StateStore? = nil,
         compactionThreshold: UInt64 = RunJournal.defaultCompactionThreshold,
         synchronize: ((FileHandle) throws -> Void)? = nil,
         writeData: ((FileHandle, Data) throws -> Void)? = nil) throws {
        self.sessionID = sessionID
        let resolvedDir = directory ?? RunJournal.defaultDirectory
        fileURL = resolvedDir.appendingPathComponent("\(sessionID.uuidString).jsonl")
        self.compactionThreshold = compactionThreshold
        self.synchronize = synchronize ?? { try $0.synchronize() }
        self.writeData = writeData ?? { try $0.write(contentsOf: $1) }
        // Default sessions (non-Private-Local, no custom JSONL directory or fault-injection hooks)
        // persist directly into the unified SQLite `session_events` log (`state.sqlite`).
        let useSQLite = !StateStore.isExcludedSession(sessionID)
            && synchronize == nil
            && writeData == nil
            && (stateStore != nil || directory == nil)
        self.stateStore = useSQLite ? (stateStore ?? StateStore.shared) : nil
        try Self.writer.sync {
            if let store = self.stateStore {
                try store.ensureSessionRow(id: sessionID)
                nextSequence = Int(store.latestSeq(for: sessionID)) + 1
            } else {
                try open(directory: resolvedDir)
            }
            Self.openJournals.removeAll { $0.value == nil }
            Self.openJournals.append(WeakJournal(self))
        }
    }

    private func open(directory: URL) throws {
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: directory.path
        )
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            guard FileManager.default.createFile(
                atPath: fileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
        } else {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        }

        let loaded = Self.load(from: fileURL)
        nextSequence = loaded.maxSequence + 1
        handle = try FileHandle(forWritingTo: fileURL)
        // A crashed partial line must not absorb the next complete event.
        // Discard only the incomplete tail, retaining all complete records.
        if loaded.size > loaded.completeBytes {
            try handle?.truncate(atOffset: loaded.completeBytes)
            needsSynchronization = true
        }
        try handle?.seekToEnd()
        compactIfNeeded(loaded: loaded)
    }

    deinit {
        let handle = handle
        Self.writer.async {
            do { try handle?.close() }
            catch { NSLog("run-journal: close failed (code %ld)", (error as NSError).code) }
        }
    }

    /// Synchronous barriers are for restoration/tests, not streamed events.
    func append(_ event: Event, durable: Bool = false, explicitSeq: UInt64? = nil) throws {
        try Self.writer.sync { try write(event, durable: durable, explicitSeq: explicitSeq) }
    }

    /// Accepts an immutable value; encoding, writes and fsync run in FIFO order.
    /// A durable completion acknowledges fsync, not merely enqueueing the event.
    func enqueue(_ event: Event, durable: Bool = false, explicitSeq: UInt64? = nil,
                 completion: @escaping (Result<Void, Error>) -> Void) {
        Self.writer.async {
            completion(Result { try self.write(event, durable: durable, explicitSeq: explicitSeq) })
        }
    }

    private func write(_ event: Event, durable: Bool, explicitSeq: UInt64? = nil) throws {
        if let failure { throw failure }
        do {
            try writeRecord(event, durable: durable, explicitSeq: explicitSeq)
        } catch {
            // Never append a terminal success after a missing/partial event.
            failure = error
            throw error
        }
        guard stateStore == nil else { return }
        if Self.terminalKinds.contains(event.kind) {
            // Queued after this write so its acknowledgement is not delayed.
            Self.writer.async { self.compactIfNeeded() }
        } else if !compactionScheduled, let size = try? handle?.offset(),
                  size > max(compactionThreshold, nextCompactionSize) {
            // A run that never ends would otherwise grow its journal until launch can't read it.
            compactionScheduled = true
            Self.writer.async {
                self.compactionScheduled = false
                self.compactIfNeeded()
            }
        }
    }

    /// Atomically rewrites an oversized journal to the events replay needs.
    /// Any failure before the swap leaves the original journal untouched.
    private func compactIfNeeded(loaded: Loaded? = nil) {
        guard failure == nil, let handle,
              let size = try? handle.offset(), size > compactionThreshold else { return }
        // A run whose own state is large isn't rescanned until its journal doubles again.
        defer { nextCompactionSize = max(compactionThreshold, (try? self.handle?.offset()) ?? size) * 2 }
        let loaded = loaded ?? Self.load(from: fileURL)
        // Loading a large journal already folded its superseded records: write that out.
        guard let kept = Self.compacted(loaded.events) ?? (loaded.folded > 0 ? loaded.events : nil) else { return }
        do {
            var data = Data()
            for event in kept {
                data.append(try Self.encoder.encode(event))
                data.append(0x0A)
            }
            try replaceContents(with: data, suffix: "compacting")
        } catch {
            NSLog("run-journal: compaction skipped (code %ld)", (error as NSError).code)
            return
        }
        reopenAfterReplacing(handle, action: "compaction")
    }

    /// Writes `data` beside the journal, syncs it and renames it over the journal. A failure
    /// before the rename leaves the journal untouched.
    private func replaceContents(with data: Data, suffix: String) throws {
        let temporaryURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(suffix)")
        do {
            guard FileManager.default.createFile(
                atPath: temporaryURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            ) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let temporary = try FileHandle(forWritingTo: temporaryURL)
            do {
                try temporary.write(contentsOf: data)
                try synchronize(temporary)
                try temporary.close()
            } catch {
                try? temporary.close()
                throw error
            }
            guard rename(temporaryURL.path, fileURL.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    private func reopenAfterReplacing(_ old: FileHandle, action: String) {
        do {
            try? old.close()
            self.handle = try FileHandle(forWritingTo: fileURL)
            try self.handle?.seekToEnd()
            needsSynchronization = false
        } catch {
            self.handle = nil
            failure = error
            NSLog("run-journal: reopen after %@ failed (code %ld)", action as NSString, (error as NSError).code)
        }
    }

    /// Deletes the records of a deleted message: every event `drop` matches, and the queue
    /// records of the queued prompts those events started, so a deleted prompt never returns to
    /// the queue on replay. Queue records are never dropped by `drop` itself: they carry
    /// whichever run was current, not the run that later handled them. Runs after earlier
    /// writes; later appends follow the rewritten journal. Completes with the records removed.
    func removeEvents(where drop: @escaping (Event) -> Bool,
                      completion: @escaping (Result<Int, Error>) -> Void) {
        Self.writer.async {
            completion(Result { try self.removeEventsOnWriter(drop) })
        }
    }

    private func removeEventsOnWriter(_ drop: (Event) -> Bool) throws -> Int {
        if let failure { throw failure }
        if let store = stateStore {
            let stored = try store.sessionEvents(sessionID: sessionID)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let decoded: [(seq: UInt64, event: Event?)] = stored.map { row in
                guard !row.kind.hasPrefix("sse_") else { return (row.seq, nil) }
                return (row.seq, try? decoder.decode(Event.self, from: row.payload))
            }
            let queueKinds: Set<EventKind> = [.queueAdded, .queueRemoved, .queueCleared, .queueReordered]
            var removedSeqs = Set<UInt64>()
            var claimed = Set<UUID>()
            var removedMessageIDs = Set<UUID>()
            for entry in decoded {
                guard let event = entry.event, !queueKinds.contains(event.kind), drop(event) else { continue }
                removedSeqs.insert(entry.seq)
                claimed.formUnion(event.claimedQueueItemIDs)
                if let mid = event.messageID { removedMessageIDs.insert(mid) }
            }
            if !claimed.isEmpty {
                for entry in decoded {
                    guard let event = entry.event, event.kind != .queueCleared, event.kind != .queueReordered else { continue }
                    let items = event.claimedQueueItemIDs + (event.queueItem.map { [$0.id] } ?? [])
                    if items.contains(where: claimed.contains) { removedSeqs.insert(entry.seq) }
                }
            }
            // Also drop SSE-only marker rows tied to deleted message IDs.
            if !removedMessageIDs.isEmpty {
                for row in stored where row.kind.hasPrefix("sse_") {
                    if let mid = row.messageID, removedMessageIDs.contains(mid) {
                        removedSeqs.insert(row.seq)
                    }
                }
            }
            guard !removedSeqs.isEmpty else { return 0 }
            return try store.deleteSessionEvents(sessionID: sessionID, seqs: Array(removedSeqs))
        }
        guard let handle else { throw CocoaError(.fileNoSuchFile) }
        let data = try Data(contentsOf: fileURL)
        let lines = data.split(separator: 0x0A)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = lines.map { try? decoder.decode(Event.self, from: Data($0)) }
        let queueKinds: Set<EventKind> = [.queueAdded, .queueRemoved, .queueCleared, .queueReordered]
        var removed = Set<Int>()
        var claimed = Set<UUID>()
        for (index, event) in events.enumerated() {
            guard let event, !queueKinds.contains(event.kind), drop(event) else { continue }
            removed.insert(index)
            claimed.formUnion(event.claimedQueueItemIDs)
        }
        if !claimed.isEmpty {
            for (index, event) in events.enumerated() {
                guard let event, event.kind != .queueCleared, event.kind != .queueReordered else { continue }
                let items = event.claimedQueueItemIDs + (event.queueItem.map { [$0.id] } ?? [])
                if items.contains(where: claimed.contains) { removed.insert(index) }
            }
        }
        guard !removed.isEmpty else { return 0 }
        var kept = Data()
        for (index, line) in lines.enumerated() where !removed.contains(index) {
            kept.append(contentsOf: line)
            kept.append(0x0A)
        }
        try replaceContents(with: kept, suffix: "removing")
        reopenAfterReplacing(handle, action: "removal")
        if let failure { throw failure }
        return removed.count
    }

    /// The fewest original events whose replay yields the same recovery state,
    /// including for events appended later. Nil when nothing would shrink.
    static func compacted(_ events: [Event]) -> [Event]? {
        guard let lastIndex = events.indices.last else { return nil }
        let state = recoveryState(from: events)
        let lastStart = events.lastIndex { $0.kind == .turnStarted }
        var keep: Set<Int>
        if state?.activeRun != nil, let start = lastStart {
            // An unfinished run replays from every event after its start.
            keep = queueRecords(in: events[..<start]).union(start...lastIndex)
        } else {
            keep = queueRecords(in: events[...]).union([lastIndex])
            if let start = lastStart {
                let runID = events[start].runID
                keep.insert(start)
                keep.formUnion(events.indices[start...].filter {
                    events[$0].runID == runID && terminalKinds.contains(events[$0].kind)
                })
            }
        }
        guard keep.count < events.count || state?.activeRun != nil else { return nil }
        var kept = keep.sorted().map { events[$0] }
        if state?.activeRun != nil {
            // An unfinished run keeps one record per activity: the later snapshots fold into it.
            var collapse = ActivityCollapse()
            var folded: [Event] = []
            for event in kept { collapse.add(event, to: &folded) }
            if collapse.folded > 0 {
                // The newest record stays as written, so the highest sequence number survives.
                if let last = events.last, folded.last != last { folded.append(last) }
                kept = folded
            }
        }
        guard kept.count < events.count else { return nil }
        return recoveryState(from: kept) == state ? kept : nil
    }

    /// Folds a run's later tool-activity records into its first one for the same activity (merging
    /// child-step deltas), so replay finds one record per activity in its original place. Records
    /// never fold across a turn start.
    struct ActivityCollapse {
        private var slots: [String: Int] = [:]
        private(set) var folded = 0

        mutating func add(_ event: Event, to events: inout [Event]) {
            if event.kind == .turnStarted { slots.removeAll() }
            guard event.kind == .toolActivity, let activity = event.activity, let message = event.messageID else {
                events.append(event)
                return
            }
            let key = "\(event.runID.uuidString)|\(message.uuidString)|\(activity.id)"
            if let index = slots[key], let previous = events[index].activity {
                events[index].activity = activity.childrenDelta == true ? activity.merged(over: previous) : activity
                folded += 1
            } else {
                slots[key] = events.count
                events.append(event)
            }
        }
    }

    /// For each still-queued item: the add that set its position, the add
    /// that set its current content, and the latest reorder affecting it.
    private static func queueRecords(in events: ArraySlice<Event>) -> Set<Int> {
        var placed: [UUID: Int] = [:]
        var latest: [UUID: Int] = [:]
        var lastReorder: Int?
        for index in events.indices {
            let event = events[index]
            var claimed: [UUID] = []
            switch event.kind {
            case .queueAdded:
                guard let id = event.queueItem?.id else { break }
                if placed[id] == nil { placed[id] = index }
                latest[id] = index
            case .queueRemoved:
                claimed = event.queueItem.map { [$0.id] } ?? []
            case .queueCleared:
                placed.removeAll()
                latest.removeAll()
                lastReorder = nil
            case .queueReordered:
                if !placed.isEmpty { lastReorder = index }
            case .turnStarted, .messageStarted:
                claimed = event.claimedQueueItemIDs
            default:
                break
            }
            for id in claimed {
                placed[id] = nil
                latest[id] = nil
            }
        }
        var kept = Set(placed.values).union(latest.values)
        if placed.count >= 2, let lastReorder { kept.insert(lastReorder) }
        return kept
    }

    private func writeRecord(_ event: Event, durable: Bool, explicitSeq: UInt64? = nil) throws {
        if let store = stateStore {
            if event.kind == .output, !durable, let messageID = event.messageID, let text = event.text, !text.isEmpty {
                let seq = explicitSeq ?? store.allocateSeq(for: sessionID)
                nextSequence = max(nextSequence, Int(seq) + 1)
                store.bufferStreamedText(
                    sessionID: sessionID,
                    runID: event.runID,
                    messageID: messageID,
                    delta: text,
                    offset: event.textOffset ?? 0,
                    author: event.author,
                    seq: seq
                )
                return
            }
            // Flush any buffered streamed text before committing an immediate boundary event.
            store.flushStreamedText(for: sessionID)
            let seq = explicitSeq ?? store.allocateSeq(for: sessionID)
            var stamped = event
            stamped.sequence = Int(seq)
            let payloadData = try Self.encoder.encode(stamped)
            let (sseEvent, sseJSON) = Self.sseProjection(for: stamped)
            _ = try store.appendSessionEvent(
                sessionID: sessionID,
                runID: stamped.runID,
                kind: stamped.kind.rawValue,
                timestamp: stamped.timestamp,
                messageID: stamped.messageID,
                payloadData: payloadData,
                sseEvent: sseEvent,
                sseJSON: sseJSON,
                explicitSeq: seq,
                flushPendingStream: false
            )
            nextSequence = max(nextSequence, Int(seq) + 1)
            return
        }
        guard let handle else { throw CocoaError(.fileNoSuchFile) }
        var stamped = event
        stamped.sequence = nextSequence
        // Secret values a command or model printed never reach the journal (names stay).
        var data = SecretRedaction.redact(try Self.encoder.encode(stamped))
        data.append(0x0A)
        try writeData(handle, data)
        needsSynchronization = true
        nextSequence += 1
        let now = DispatchTime.now().uptimeNanoseconds
        if durable || now - lastSynchronization >= 1_000_000_000 {
            try flushOnWriter()
        }
    }

    private static func sseProjection(for event: Event) -> (String?, String?) {
        switch event.kind {
        case .output:
            guard let mid = event.messageID, let text = event.text, !text.isEmpty else { return (nil, nil) }
            let obj: [String: Any] = [
                "sessionID": event.sessionID.uuidString,
                "messageID": mid.uuidString,
                "delta": text,
                "offset": max(0, event.textOffset ?? 0),
                "seq": UInt64(max(0, event.sequence)),
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else { return (nil, nil) }
            return ("textDelta", json)
        default:
            return (nil, nil)
        }
    }

    func flush(completion: @escaping (Result<Void, Error>) -> Void) {
        Self.writer.async {
            completion(Result { try self.flushOnWriter() })
        }
    }

    func flush() async throws {
        try await withCheckedThrowingContinuation { continuation in
            flush { continuation.resume(with: $0) }
        }
    }

    private func flushOnWriter() throws {
        if let failure { throw failure }
        if let store = stateStore {
            store.flushStreamedText(for: sessionID)
            return
        }
        guard let handle else { throw CocoaError(.fileNoSuchFile) }
        guard needsSynchronization else { return }
        do {
            try synchronize(handle)
            needsSynchronization = false
            lastSynchronization = DispatchTime.now().uptimeNanoseconds
        } catch {
            failure = error
            throw error
        }
    }

    /// Whether a write or sync has failed; every later write fails too until `recover` succeeds.
    var hasFailed: Bool { Self.writer.sync { failure != nil } }

    /// After a failed write (the disk was full, say), reopens the journal and appends `events`, given
    /// what replay restores from the file as it is now: a partial record a failed write left behind is
    /// cut off first. The failure clears only once every event is written and synced; otherwise it
    /// stays, with the new error. Nothing happens to a journal that hasn't failed.
    func recover(_ events: @escaping (RecoveryState?) -> [Event],
                 completion: @escaping (Result<Bool, Error>) -> Void) {
        Self.writer.async {
            completion(Result { try self.recoverOnWriter(events) })
        }
    }

    private func recoverOnWriter(_ events: (RecoveryState?) -> [Event]) throws -> Bool {
        guard let previous = failure else { return false }
        if let store = stateStore {
            do {
                let currentEvents = Self.loadSQLiteEvents(sessionID: sessionID, from: store)
                nextSequence = max(nextSequence, Int(store.latestSeq(for: sessionID)) + 1)
                failure = nil
                for event in events(Self.recoveryState(from: currentEvents)) {
                    try writeRecord(event, durable: true)
                }
                store.flushStreamedText(for: sessionID)
                NSLog("run-journal: SQLite recovered after a failed write (code %ld)", (previous as NSError).code)
                return true
            } catch {
                failure = error
                throw error
            }
        }
        try? handle?.close()
        handle = nil
        do {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                guard FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                                     attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
            let loaded = Self.load(from: fileURL)
            let reopened = try FileHandle(forWritingTo: fileURL)
            if loaded.size > loaded.completeBytes { try reopened.truncate(atOffset: loaded.completeBytes) }
            try reopened.seekToEnd()
            handle = reopened
            nextSequence = max(nextSequence, loaded.maxSequence + 1)
            failure = nil
            for event in events(Self.recoveryState(from: loaded.events)) {
                try writeRecord(event, durable: false)
            }
            needsSynchronization = true
            try flushOnWriter()
            NSLog("run-journal: recovered after a failed write (code %ld)", (previous as NSError).code)
            return true
        } catch {
            failure = error
            throw error
        }
    }

    /// Exit is the one global synchronous drain: no queued records are abandoned.
    static func drainForTermination() -> [Error] {
        writer.sync {
            let errors = openJournals.compactMap { entry -> Error? in
                guard let journal = entry.value, (journal.handle != nil || journal.stateStore != nil) else { return nil }
                do { try journal.flushOnWriter(); return nil }
                catch { return error }
            }
            StateStore.shared.flushAllStreamedText()
            _ = StateStore.shared.database.checkpointWAL(truncate: false)
            return errors
        }
    }

    func recoveryState() -> RecoveryState? {
        Self.writer.sync {
            if let store = stateStore {
                return Self.recoveryState(from: Self.loadSQLiteEvents(sessionID: sessionID, from: store))
            }
            return Self.recoveryState(from: Self.loadEvents(from: fileURL))
        }
    }

    func remove() throws {
        // Privacy/deletion must wait for earlier writes; they cannot recreate
        // the file after this barrier returns.
        try Self.writer.sync {
            if let store = stateStore {
                try store.clearSessionEvents(sessionID: sessionID)
            }
            try handle?.close()
            handle = nil
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    static func loadSQLiteEvents(sessionID: UUID, from store: StateStore = .shared) -> [Event] {
        guard !StateStore.isExcludedSession(sessionID),
              let stored = try? store.sessionEvents(sessionID: sessionID) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return stored.compactMap { row in
            guard !row.kind.hasPrefix("sse_") else { return nil }
            return try? decoder.decode(Event.self, from: row.payload)
        }
    }

    static func loadEvents(from url: URL) -> [Event] {
        if FileManager.default.fileExists(atPath: url.path) {
            return load(from: url).events
        }
        if url.deletingLastPathComponent().standardizedFileURL.path == defaultDirectory.standardizedFileURL.path,
           let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
           !StateStore.isExcludedSession(id) {
            return Self.writer.sync {
                loadSQLiteEvents(sessionID: id, from: .shared)
            }
        }
        return []
    }

    /// A journal as read from disk.
    struct Loaded {
        var events: [Event] = []
        /// The highest sequence number of any record, including folded ones.
        var maxSequence = 0
        /// Records folded into earlier ones while reading (`collapseOnLoadBytes`).
        var folded = 0
        var size: UInt64 = 0
        /// Bytes up to and including the last newline: anything after is a partial record.
        var completeBytes: UInt64 = 0
    }

    /// Journals larger than this fold superseded activity records while they're read, so even a
    /// multi-GB journal opens in bounded memory.
    static var collapseOnLoadBytes: UInt64 = 64 << 20

    /// Reads the journal a chunk at a time, never the whole file into memory at once.
    static func load(from url: URL) -> Loaded {
        var loaded = Loaded()
        guard let reader = try? FileHandle(forReadingFrom: url) else { return loaded }
        defer { try? reader.close() }
        loaded.size = (try? reader.seekToEnd()) ?? 0
        guard loaded.size > 0, (try? reader.seek(toOffset: 0)) != nil else { return loaded }
        let collapses = loaded.size > collapseOnLoadBytes
        var collapse = ActivityCollapse()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        func take(_ line: Data) {
            guard !line.isEmpty, let event = try? decoder.decode(Event.self, from: line) else { return }
            loaded.maxSequence = max(loaded.maxSequence, event.sequence)
            if collapses { collapse.add(event, to: &loaded.events) } else { loaded.events.append(event) }
        }
        var pending = Data()
        var offset: UInt64 = 0
        while true {
            let more: Bool = autoreleasepool {
                guard let chunk = try? reader.read(upToCount: 8 << 20), !chunk.isEmpty else { return false }
                pending.append(chunk)
                var start = pending.startIndex
                while let newline = pending[start...].firstIndex(of: 0x0A) {
                    take(Data(pending[start..<newline]))
                    loaded.completeBytes = offset + UInt64(newline - pending.startIndex + 1)
                    start = newline + 1
                }
                offset += UInt64(start - pending.startIndex)
                pending = Data(pending[start...])
                return true
            }
            if !more { break }
        }
        take(pending)
        loaded.folded = collapse.folded
        return loaded
    }

    static func recoveryState(from events: [Event]) -> RecoveryState? {
        var queueOrder: [UUID] = []
        var queueItems: [UUID: QueueItem] = [:]
        for event in events {
            switch event.kind {
            case .queueAdded:
                if let item = event.queueItem {
                    if queueItems[item.id] == nil { queueOrder.append(item.id) }
                    queueItems[item.id] = item
                }
            case .queueRemoved:
                if let id = event.queueItem?.id {
                    queueItems.removeValue(forKey: id)
                    queueOrder.removeAll { $0 == id }
                }
            case .queueCleared:
                queueItems.removeAll()
                queueOrder.removeAll()
            case .queueReordered:
                if let order = event.queueOrder {
                    var seen = Set<UUID>()
                    var nextOrder: [UUID] = []
                    for id in order where queueItems[id] != nil && seen.insert(id).inserted {
                        nextOrder.append(id)
                    }
                    for id in queueOrder where queueItems[id] != nil && seen.insert(id).inserted {
                        nextOrder.append(id)
                    }
                    queueOrder = nextOrder
                }
            case .turnStarted, .messageStarted:
                for id in event.claimedQueueItemIDs {
                    queueItems.removeValue(forKey: id)
                    queueOrder.removeAll { $0 == id }
                }
            default:
                break
            }
        }
        let queued = queueOrder.compactMap { queueItems[$0] }

        guard let startIndex = events.lastIndex(where: { $0.kind == .turnStarted }) else {
            return queued.isEmpty
                ? nil
                : RecoveryState(activeRun: nil, queued: queued, lastRunID: events.last?.runID)
        }
        let start = events[startIndex]
        let tail = events[startIndex...].filter { $0.runID == start.runID }
        if tail.contains(where: {
            $0.kind == .result || $0.kind == .cancelled
                || $0.kind == .conversationReset
        }) {
            return queued.isEmpty
                ? nil
                : RecoveryState(activeRun: nil, queued: queued, lastRunID: start.runID)
        }

        var recovered = RecoveredRun(
            id: start.runID,
            prompt: start.prompt ?? "",
            mode: start.mode ?? .single,
            backends: start.backends ?? [],
            backend: start.backend,
            workdir: start.workdir ?? NSHomeDirectory(),
            includesAmbientContext: start.includesAmbientContext ?? true,
            startedAt: start.timestamp,
            messages: [],
            attemptNumber: 1,
            lastInterruptionReason: nil
        )
        var messageIndexes: [UUID: Int] = [:]

        for event in tail.dropFirst() {
            switch event.kind {
            case .messageStarted:
                guard let id = event.messageID, let role = event.role else { continue }
                if let index = messageIndexes[id] {
                    recovered.messages[index].text = event.text ?? ""
                } else {
                    messageIndexes[id] = recovered.messages.count
                    recovered.messages.append(RecoveredMessage(
                        id: id,
                        role: role,
                        text: event.text ?? "",
                        author: event.author,
                        activities: [],
                        threadID: event.threadID
                    ))
                }
            case .output:
                guard let id = event.messageID else { continue }
                if let index = messageIndexes[id] {
                    recovered.messages[index].text += event.text ?? ""
                } else {
                    messageIndexes[id] = recovered.messages.count
                    recovered.messages.append(RecoveredMessage(
                        id: id,
                        role: event.role ?? "assistant",
                        text: event.text ?? "",
                        author: event.author,
                        activities: []
                    ))
                }
            case .toolActivity:
                guard let id = event.messageID, let activity = event.activity else { continue }
                let index: Int
                if let existing = messageIndexes[id] {
                    index = existing
                } else {
                    index = recovered.messages.count
                    messageIndexes[id] = index
                    recovered.messages.append(RecoveredMessage(
                        id: id,
                        role: "assistant",
                        text: "",
                        author: event.author,
                        activities: []
                    ))
                }
                if let activityIndex = recovered.messages[index].activities.firstIndex(
                    where: { $0.id == activity.id }
                ) {
                    let previous = recovered.messages[index].activities[activityIndex]
                    recovered.messages[index].activities[activityIndex] =
                        activity.childrenDelta == true ? activity.merged(over: previous) : activity
                } else {
                    recovered.messages[index].activities.append(
                        activity.childrenDelta == true ? activity.withChildren(activity.children, delta: false) : activity)
                }
            case .attempt:
                recovered.attemptNumber = max(
                    recovered.attemptNumber,
                    event.attemptNumber ?? recovered.attemptNumber
                )
                if let backend = event.backend, !backend.isEmpty { recovered.backend = backend }
                if event.reason == Self.launchResumeReason { recovered.launchResumes += 1 }
                recovered.stoppedOnFailure = false
                if recovered.lastInterruptionReason == Self.moveReason { recovered.lastInterruptionReason = nil }
            case .backendSwitched:
                if let backend = event.backend, !backend.isEmpty { recovered.backend = backend }
            case .interruption:
                recovered.lastInterruptionReason = event.reason
                if !Self.isRestartInterruptionReason(event.reason) { recovered.stoppedOnFailure = true }
            case .historyGap:
                recovered.missingHistory = event.reason ?? "Some of this run's history wasn't saved."
            default:
                break
            }
        }
        return RecoveryState(activeRun: recovered, queued: queued, lastRunID: start.runID)
    }

    static func prune(
        directory: URL = RunJournal.defaultDirectory,
        olderThan age: TimeInterval = 60 * 24 * 60 * 60,
        now: Date = Date()
    ) throws {
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )
        for url in urls where url.pathExtension == "jsonl" {
            let modified = try url.resourceValues(
                forKeys: [.contentModificationDateKey]
            ).contentModificationDate ?? .distantFuture
            if now.timeIntervalSince(modified) > age {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    static func digest(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

}

/// The end of a waiter a tab started (`HomeUpcoming.wake`), carried with its queued
/// notice and saved with it in the run journal.
struct WaitNotice: Codable, Equatable {
    let waitID: UUID
    let title: String
    /// "process 123 exited with status 0 after 4 min, at 19:41".
    let ended: String
    /// The waiter's own output and status files.
    let files: [String]
    /// Earlier notices from waits with the same title that this one replaced, oldest first.
    var earlier: [String] = []

    /// What a tool step names when it reads this waiter's result: its wait ID or one of its files.
    var readMarkers: [String] {
        [waitID.uuidString.lowercased()] + files.map { ($0 as NSString).lastPathComponent.lowercased() }
    }
}
