import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

private let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent("cantrip-run-journal-tests-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: directory) }

do {
    let sessionID = UUID()
    let runID = UUID()
    let assistantID = UUID()
    let firstQueue = RunJournal.QueueItem(
        id: UUID(),
        text: "queued first",
        includesAmbientContext: false
    )
    let secondQueue = RunJournal.QueueItem(
        id: UUID(),
        text: "queued second",
        includesAmbientContext: true
    )
    let journal = try RunJournal(sessionID: sessionID, directory: directory)

    var start = RunJournal.Event(
        timestamp: Date(timeIntervalSince1970: 100),
        sessionID: sessionID,
        runID: runID,
        kind: .turnStarted
    )
    start.prompt = "finish the migration"
    start.mode = .single
    start.backends = ["Claude Code"]
    start.workdir = "/tmp/project"
    start.includesAmbientContext = false
    try journal.append(start, durable: true)

    var message = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .messageStarted
    )
    message.messageID = assistantID
    message.role = "assistant"
    try journal.append(message)

    var output = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .output
    )
    output.messageID = assistantID
    output.text = "Partial answer"
    try journal.append(output)

    var activity = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .toolActivity
    )
    activity.messageID = assistantID
    activity.activity = RunJournal.Activity(
        id: "tool-1",
        title: "Editing schema.sql",
        toolName: "Edit",
        state: "succeeded",
        input: "{\"path\":\"schema.sql\"}",
        output: "Done",
        fileChanges: [
            RunJournal.FileChange(
                id: "schema.sql#edit",
                path: "schema.sql",
                diff: "+ALTER TABLE runs ADD status TEXT;"
            )
        ],
        terminalCommand: nil,
        children: []
    )
    try journal.append(activity)

    for item in [firstQueue, secondQueue] {
        var queued = RunJournal.Event(
            sessionID: sessionID,
            runID: runID,
            kind: .queueAdded
        )
        queued.queueItem = item
        try journal.append(queued, durable: true)
    }
    var removed = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .queueRemoved
    )
    removed.queueItem = firstQueue
    try journal.append(removed, durable: true)

    var attempt = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .attempt
    )
    attempt.attemptNumber = 2
    attempt.reason = "resume"
    try journal.append(attempt, durable: true)

    var interruption = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .interruption
    )
    interruption.reason = "backend disconnected"
    try journal.append(interruption, durable: true)

    let state = journal.recoveryState()
    expect(state?.activeRun?.id == runID, "the unfinished run should be recoverable")
    expect(
        state?.activeRun?.messages.first?.text == "Partial answer",
        "partial streamed output should replay"
    )
    expect(
        state?.activeRun?.messages.first?.activities.first?.fileChanges.first?.path
            == "schema.sql",
        "tool state and artifacts should replay"
    )
    expect(state?.activeRun?.attemptNumber == 2, "attempt count should replay")
    expect(
        state?.activeRun?.lastInterruptionReason == "backend disconnected",
        "interruption reason should replay"
    )
    expect(state?.queued == [secondQueue], "queue mutations should replay in order")

    let tail = try FileHandle(forWritingTo: journal.fileURL)
    try tail.seekToEnd()
    try tail.write(contentsOf: Data("{\"truncated\":".utf8))
    try tail.close()
    let afterTruncatedTail = RunJournal.recoveryState(
        from: RunJournal.loadEvents(from: journal.fileURL)
    )
    expect(
        afterTruncatedTail?.activeRun?.messages.first?.text == "Partial answer",
        "a truncated tail must not discard prior complete events"
    )

    var result = RunJournal.Event(
        sessionID: sessionID,
        runID: runID,
        kind: .result
    )
    result.status = "succeeded"
    result.summaryDigest = RunJournal.digest("Partial answer")
    try journal.append(result, durable: true)
    let completed = journal.recoveryState()
    expect(completed?.activeRun == nil, "terminal results should close a run")
    expect(completed?.queued == [secondQueue], "terminal results should not erase the queue")
    expect(
        RunJournal.digest("same") == RunJournal.digest("same")
            && RunJournal.digest("same") != RunJournal.digest("different"),
        "summary digests should be deterministic"
    )

    let claimedRunID = UUID()
    var claimedStart = RunJournal.Event(
        sessionID: sessionID,
        runID: claimedRunID,
        kind: .turnStarted
    )
    claimedStart.prompt = secondQueue.text
    claimedStart.mode = .single
    claimedStart.queueItemID = secondQueue.id
    try journal.append(claimedStart, durable: true)
    let claimed = journal.recoveryState()
    expect(
        claimed?.queued.isEmpty == true,
        "starting a queued turn should atomically claim it during replay"
    )

    let related = (0..<3).map { index in
        RunJournal.QueueItem(id: UUID(), text: "Related \(index)", includesAmbientContext: false)
    }
    for item in related {
        var added = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .queueAdded)
        added.queueItem = item
        try journal.append(added, durable: true)
    }
    var combinedStart = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .turnStarted)
    combinedStart.prompt = "combined"
    combinedStart.mode = .single
    combinedStart.queueItemID = related[0].id
    combinedStart.queueItemIDs = [related[2].id]
    try journal.append(combinedStart, durable: true)
    expect(journal.recoveryState()?.queued == [related[1]],
           "A combined turn atomically claims every message it runs, leaving the others queued")
    var removedRelated = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .queueRemoved)
    removedRelated.queueItem = related[1]
    try journal.append(removedRelated, durable: true)
    expect(journal.recoveryState()?.queued.isEmpty == true, "Remaining related messages can still be removed")

    var pendingRoute = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .queueAdded)
    pendingRoute.queueItem = firstQueue
    try journal.append(pendingRoute, durable: true)
    var routing = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .messageRouted)
    routing.queueItemID = firstQueue.id
    routing.reason = "Added context to the current task."
    try journal.append(routing, durable: true)
    expect(journal.recoveryState()?.queued == [firstQueue],
           "A router decision alone never consumes a saved message")
    var injected = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .messageStarted)
    injected.messageID = UUID()
    injected.role = "user"
    injected.text = firstQueue.text
    injected.queueItemID = firstQueue.id
    try journal.append(injected, durable: true)
    expect(journal.recoveryState()?.queued.isEmpty == true,
           "Delivered injections atomically claim the queue item during replay")

    let duplicatePrompts = (0..<3).map { _ in
        RunJournal.QueueItem(id: UUID(), text: "Continue", includesAmbientContext: false)
    }
    for item in duplicatePrompts {
        var added = RunJournal.Event(sessionID: sessionID, runID: claimedRunID, kind: .queueAdded)
        added.queueItem = item
        try journal.append(added, durable: true)
    }
    var removedDuplicate = RunJournal.Event(
        sessionID: sessionID, runID: claimedRunID, kind: .queueRemoved
    )
    removedDuplicate.queueItem = duplicatePrompts[1]
    try journal.append(removedDuplicate, durable: true)
    let reopened = try RunJournal(sessionID: sessionID, directory: directory)
    expect(
        reopened.recoveryState()?.queued == [duplicatePrompts[0], duplicatePrompts[2]],
        "Removing by identity persists without removing equal-text prompts or changing their order"
    )
    expect(
        reopened.recoveryState()?.activeRun?.id == claimedRunID,
        "Removing a queued message does not cancel the active run"
    )

    let oldID = UUID()
    let oldJournal = try RunJournal(sessionID: oldID, directory: directory)
    let oldDate = Date(timeIntervalSince1970: 1)
    try FileManager.default.setAttributes(
        [.modificationDate: oldDate],
        ofItemAtPath: oldJournal.fileURL.path
    )
    try RunJournal.prune(
        directory: directory,
        olderThan: 60,
        now: Date(timeIntervalSince1970: 1_000)
    )
    expect(
        !FileManager.default.fileExists(atPath: oldJournal.fileURL.path),
        "retention should remove expired journals"
    )

    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let acknowledged = DispatchSemaphore(value: 0)
    var blockNextSync = true
    let backgroundID = UUID()
    let background = try RunJournal(sessionID: backgroundID, directory: directory) { handle in
        if blockNextSync {
            blockNextSync = false
            entered.signal()
            guard release.wait(timeout: .now() + 5) == .success else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try handle.synchronize()
    }
    let backgroundStart = RunJournal.Event(sessionID: backgroundID, runID: UUID(), kind: .turnStarted)
    background.enqueue(backgroundStart, durable: true) { result in
        if case .failure = result { fatalError("Unexpected background write failure") }
        acknowledged.signal()
    }
    expect(entered.wait(timeout: .now() + 2) == .success, "writer should reach fsync")
    let enqueueStart = Date()
    for index in 0..<100 {
        var delta = RunJournal.Event(sessionID: backgroundID, runID: backgroundStart.runID, kind: .output)
        delta.text = "delta-\(index)"
        background.enqueue(delta) { result in
            if case .failure = result { fatalError("Unexpected delta failure") }
        }
    }
    expect(Date().timeIntervalSince(enqueueStart) < 0.1,
           "enqueueing streamed events must not wait on blocked disk I/O")
    expect(acknowledged.wait(timeout: .now() + 0.05) == .timedOut,
           "durable completion must not acknowledge before fsync")
    let flushed = DispatchSemaphore(value: 0)
    background.flush { result in
        if case .failure = result { fatalError("Unexpected flush failure") }
        flushed.signal()
    }
    expect(flushed.wait(timeout: .now() + 0.05) == .timedOut, "flush must wait for pending records")
    release.signal()
    expect(acknowledged.wait(timeout: .now() + 2) == .success, "fsync should acknowledge after release")
    expect(flushed.wait(timeout: .now() + 2) == .success, "flush should drain queued output")
    let ordered = RunJournal.loadEvents(from: background.fileURL)
    expect(ordered.map(\.sequence) == Array(1...101), "background records must have contiguous FIFO sequences")
    expect(ordered.dropFirst().compactMap(\.text) == (0..<100).map { "delta-\($0)" },
           "all output must retain submission order")

    let brokenID = UUID()
    let broken = try RunJournal(sessionID: brokenID, directory: directory) { _ in
        throw CocoaError(.fileWriteOutOfSpace)
    }
    let failedWrite = DispatchSemaphore(value: 0)
    broken.enqueue(RunJournal.Event(sessionID: brokenID, runID: runID, kind: .turnStarted),
                   durable: true) { result in
        guard case .failure = result else { fatalError("fsync failure must be explicit") }
        failedWrite.signal()
    }
    expect(failedWrite.wait(timeout: .now() + 2) == .success, "fsync failure should reach the caller")
    do {
        try broken.append(RunJournal.Event(sessionID: brokenID, runID: runID, kind: .result), durable: true)
        expect(false, "a failed journal must reject later terminal results")
    } catch {}
    expect(!RunJournal.loadEvents(from: broken.fileURL).contains { $0.kind == .result },
           "a write failure cannot be hidden by a later successful result")
    let failedFlush = DispatchSemaphore(value: 0)
    broken.flush { result in
        guard case .failure = result else { fatalError("flush must retain a prior failure") }
        failedFlush.signal()
    }
    expect(failedFlush.wait(timeout: .now() + 2) == .success, "flush must surface the sticky failure")

    let malformedID = UUID()
    let malformed = try RunJournal(sessionID: malformedID, directory: directory)
    var invalid = RunJournal.Event(sessionID: malformedID, runID: runID, kind: .usage)
    invalid.usage = RunJournal.Usage(backend: "fixture", inputTokens: 0, outputTokens: 0, costUSD: .nan)
    do {
        try malformed.append(invalid)
        expect(false, "encoding errors must propagate")
    } catch {}
    expect(RunJournal.loadEvents(from: malformed.fileURL).isEmpty, "invalid events must not write partial JSON")

    let tailID = UUID()
    let tailJournal = try RunJournal(sessionID: tailID, directory: directory)
    try tailJournal.append(RunJournal.Event(sessionID: tailID, runID: runID, kind: .turnStarted))
    let truncatedHandle = try FileHandle(forWritingTo: tailJournal.fileURL)
    try truncatedHandle.seekToEnd()
    try truncatedHandle.write(contentsOf: Data(#"{"partial":"#.utf8))
    try truncatedHandle.close()
    let repaired = try RunJournal(sessionID: tailID, directory: directory)
    try repaired.append(RunJournal.Event(sessionID: tailID, runID: runID, kind: .result), durable: true)
    expect(RunJournal.loadEvents(from: repaired.fileURL).map(\.kind) == [.turnStarted, .result],
           "reopening after a partial tail must not swallow the first new event")

    let deletionID = UUID()
    let deletion = try RunJournal(sessionID: deletionID, directory: directory)
    for _ in 0..<20 {
        deletion.enqueue(RunJournal.Event(sessionID: deletionID, runID: runID, kind: .output)) { result in
            if case .failure = result { fatalError("Unexpected pre-deletion write failure") }
        }
    }
    try deletion.remove()
    expect(!FileManager.default.fileExists(atPath: deletion.fileURL.path),
           "privacy deletion must drain queued writes without recreating the journal")
    expect(!RunJournal.drainForTermination().isEmpty,
           "exit drain must surface the injected failed journals")

    let compactID = UUID()
    let compactRun = UUID()
    let keptFirst = RunJournal.QueueItem(id: UUID(), text: "first", includesAmbientContext: false)
    let dropped = RunJournal.QueueItem(id: UUID(), text: "dropped", includesAmbientContext: false)
    let keptLast = RunJournal.QueueItem(id: UUID(), text: "last", includesAmbientContext: true)
    let editedFirst = RunJournal.QueueItem(id: keptFirst.id, text: "first, edited", includesAmbientContext: true)
    var history: [RunJournal.Event] = []
    let compacting = try RunJournal(sessionID: compactID, directory: directory, compactionThreshold: 0)
    func record(_ event: RunJournal.Event, in journal: RunJournal) throws {
        try journal.append(event, durable: true)
        history.append(event)
    }
    var compactStart = RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .turnStarted)
    compactStart.prompt = "long task"
    compactStart.mode = .single
    try record(compactStart, in: compacting)
    let compactMessage = UUID()
    var compactAssistant = RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .messageStarted)
    compactAssistant.messageID = compactMessage
    compactAssistant.role = "assistant"
    try record(compactAssistant, in: compacting)
    for index in 0..<50 {
        var delta = RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .output)
        delta.messageID = compactMessage
        delta.text = "chunk-\(index) "
        try record(delta, in: compacting)
    }
    for item in [keptFirst, dropped, keptLast, editedFirst] {
        var added = RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .queueAdded)
        added.queueItem = item
        try record(added, in: compacting)
    }
    var droppedRemoval = RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .queueRemoved)
    droppedRemoval.queueItem = dropped
    try record(droppedRemoval, in: compacting)
    try record(RunJournal.Event(sessionID: compactID, runID: compactRun, kind: .result), in: compacting)
    let expectedAfterRun = RunJournal.recoveryState(from: history)
    expect(compacting.recoveryState() == expectedAfterRun,
           "compaction after a finished run must not change recovery")
    expect(expectedAfterRun?.queued == [editedFirst, keptLast],
           "compaction keeps each queued item's position and latest content")
    let compactedEvents = RunJournal.loadEvents(from: compacting.fileURL)
    expect(compactedEvents.count < 10 && !compactedEvents.contains { $0.kind == .output },
           "finished runs should drop streamed output")
    expect(compactedEvents.last?.sequence == history.count,
           "compaction must keep the latest sequence number")
    let compactedAttributes = try FileManager.default.attributesOfItem(atPath: compacting.fileURL.path)
    expect((compactedAttributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
           "compacted journals stay owner-only")
    expect(!FileManager.default.fileExists(atPath: directory
        .appendingPathComponent(".\(compacting.fileURL.lastPathComponent).compacting").path),
           "compaction must not leave its temporary file behind")

    let nextRun = UUID()
    var nextStart = RunJournal.Event(sessionID: compactID, runID: nextRun, kind: .turnStarted)
    nextStart.prompt = editedFirst.text
    nextStart.mode = .single
    nextStart.queueItemID = editedFirst.id
    try record(nextStart, in: compacting)
    let nextMessage = UUID()
    var nextAssistant = RunJournal.Event(sessionID: compactID, runID: nextRun, kind: .messageStarted)
    nextAssistant.messageID = nextMessage
    nextAssistant.role = "assistant"
    try record(nextAssistant, in: compacting)
    var nextDelta = RunJournal.Event(sessionID: compactID, runID: nextRun, kind: .output)
    nextDelta.messageID = nextMessage
    nextDelta.text = "in progress"
    try record(nextDelta, in: compacting)
    expect(RunJournal.loadEvents(from: compacting.fileURL).last?.sequence == history.count,
           "appends after compaction continue the sequence")
    let expectedActive = compacting.recoveryState()
    let eventsBeforeReopen = RunJournal.loadEvents(from: compacting.fileURL).count
    let reopenedCompact = try RunJournal(
        sessionID: compactID, directory: directory, compactionThreshold: 0
    )
    expect(reopenedCompact.recoveryState() == expectedActive,
           "opening a journal compacts history without losing the unfinished run")
    expect(RunJournal.loadEvents(from: reopenedCompact.fileURL).count < eventsBeforeReopen,
           "opening an oversized journal should compact it")
    expect(expectedActive?.activeRun?.messages.first?.text == "in progress"
            && expectedActive?.queued == [keptLast],
           "the unfinished run and remaining queue replay after reopening")

    // Secret values the broker hands out never reach a journal, even JSON-escaped.
    SecretRedaction.update([(label: "example.EXAMPLE_TOKEN", value: "example/secret\"value")])
    defer { SecretRedaction.update([]) }
    let redactedID = UUID()
    let redacting = try RunJournal(sessionID: redactedID, directory: directory)
    var leaked = RunJournal.Event(sessionID: redactedID, runID: UUID(), kind: .output)
    leaked.text = "token example/secret\"value at https://service.example"
    try redacting.append(leaked, durable: true)
    let written = try String(contentsOf: redacting.fileURL, encoding: .utf8)
    expect(!written.contains("secret\\\"value") && !written.contains("secret\"value"),
           "a secret value is masked in the journal")
    expect(RunJournal.loadEvents(from: redacting.fileURL).last?.text
            == "token [secret:example.EXAMPLE_TOKEN] at https://service.example",
           "the masked event still decodes, and plain fields stay")
} catch {
    failures += 1
    fputs("FAIL: unexpected error: \(error)\n", stderr)
}

// Delete message: a deleted run's records and the queue item it started go; a queued item that
// was added while that run was current (so it carries the run's ID) stays queued.
do {
    let sessionID = UUID()
    let deletedRun = UUID()
    let keptRun = UUID()
    let prompt = UUID()
    let reply = UUID()
    let started = RunJournal.QueueItem(id: UUID(), text: "deleted prompt", includesAmbientContext: true)
    let waiting = RunJournal.QueueItem(id: UUID(), text: "still queued", includesAmbientContext: true)
    let journal = try RunJournal(sessionID: sessionID, directory: directory)
    func add(_ kind: RunJournal.EventKind, run: UUID, _ edit: (inout RunJournal.Event) -> Void = { _ in }) throws {
        var event = RunJournal.Event(sessionID: sessionID, runID: run, kind: kind)
        edit(&event)
        try journal.append(event)
    }
    try add(.queueAdded, run: keptRun) { $0.queueItem = started }
    try add(.turnStarted, run: deletedRun) { $0.prompt = "deleted prompt"; $0.queueItemID = started.id }
    try add(.messageStarted, run: deletedRun) { $0.messageID = prompt; $0.role = "user"; $0.text = "deleted prompt" }
    try add(.queueAdded, run: deletedRun) { $0.queueItem = waiting }
    try add(.toolActivity, run: deletedRun) { $0.messageID = reply }
    try add(.output, run: deletedRun) { $0.messageID = reply; $0.text = "deleted reply" }
    try add(.result, run: deletedRun) { $0.status = "succeeded" }
    try add(.turnStarted, run: keptRun) { $0.prompt = "kept prompt" }
    try add(.result, run: keptRun) { $0.status = "succeeded" }
    let before = journal.recoveryState()

    let done = DispatchSemaphore(value: 0)
    var removed = 0
    journal.removeEvents(where: { $0.runID == deletedRun || [prompt, reply].contains($0.messageID) }) {
        removed = (try? $0.get()) ?? -1
        done.signal()
    }
    done.wait()
    let events = RunJournal.loadEvents(from: journal.fileURL)
    expect(removed == 6, "the deleted run's records and its queue item's record are removed")
    expect(!events.contains { $0.runID == deletedRun && $0.kind != .queueAdded },
           "nothing of the deleted run is left but the other queued item")
    let rewritten = String(decoding: try Data(contentsOf: journal.fileURL), as: UTF8.self)
    expect(!rewritten.contains("deleted"), "no deleted text stays in the journal")
    expect(journal.recoveryState()?.queued == [waiting] && before?.queued == [waiting],
           "the item still waiting in the queue survives")
    try add(.turnStarted, run: UUID()) { $0.prompt = "after deletion" }
    expect(RunJournal.loadEvents(from: journal.fileURL).last?.prompt == "after deletion",
           "appends continue after the rewrite")
} catch {
    failures += 1
    fputs("FAIL: unexpected error in deletion: \(error)\n", stderr)
}

// Queue reorder & graceful restart interruption semantics:
// 1. `.queueReordered` replays exact order and survives journal compaction.
// 2. `.interruption` with `gracefulRestartReason` leaves `stoppedOnFailure == false`, while error reasons set `true`.
do {
    let sessionID = UUID()
    let runA = UUID()
    let item1 = RunJournal.QueueItem(id: UUID(), text: "first", includesAmbientContext: false)
    let item2 = RunJournal.QueueItem(id: UUID(), text: "second", includesAmbientContext: false)
    let item3 = RunJournal.QueueItem(id: UUID(), text: "third", includesAmbientContext: false)
    let journal = try RunJournal(sessionID: sessionID, directory: directory, compactionThreshold: 0)
    var start = RunJournal.Event(sessionID: sessionID, runID: runA, kind: .turnStarted)
    start.prompt = "in-flight task"
    start.mode = .single
    try journal.append(start, durable: true)
    for item in [item1, item2, item3] {
        var added = RunJournal.Event(sessionID: sessionID, runID: runA, kind: .queueAdded)
        added.queueItem = item
        try journal.append(added, durable: true)
    }
    var reordered = RunJournal.Event(sessionID: sessionID, runID: runA, kind: .queueReordered)
    reordered.queueOrder = [item3.id, item1.id, item2.id]
    try journal.append(reordered, durable: true)
    var graceful = RunJournal.Event(sessionID: sessionID, runID: runA, kind: .interruption)
    graceful.reason = RunJournal.gracefulRestartReason
    try journal.append(graceful, durable: true)

    let state = journal.recoveryState()
    expect(state?.queued == [item3, item1, item2], "queue_reordered must replay exact queue order")
    expect(state?.activeRun?.id == runA && state?.activeRun?.stoppedOnFailure == false,
           "gracefulRestartReason must keep activeRun auto-resumable (stoppedOnFailure == false)")

    // Verify compaction preserves reordered queue order across reopen.
    for idx in 0..<20 {
        var out = RunJournal.Event(sessionID: sessionID, runID: runA, kind: .output)
        out.text = "step-\(idx)"
        try journal.append(out, durable: false)
    }
    try journal.append(RunJournal.Event(sessionID: sessionID, runID: runA, kind: .result), durable: true)
    let reopened = try RunJournal(sessionID: sessionID, directory: directory, compactionThreshold: 0)
    expect(reopened.recoveryState()?.queued == [item3, item1, item2],
           "compaction must preserve queue_reordered order")
} catch {
    failures += 1
    fputs("FAIL: unexpected error in queue reorder / graceful restart test: \(error)\n", stderr)
}

// A subagent's steps: delta records merge on replay; an unfinished run whose activity is
// rewritten in full on every step compacts while it runs (one record per activity); and a
// large journal is read in chunks, folded and rewritten when it opens.
do {
    let sessionID = UUID()
    let runID = UUID()
    let reply = UUID()
    func step(_ n: Int, _ state: String = "succeeded") -> RunJournal.Activity {
        RunJournal.Activity(id: "step-\(n)", title: "Step \(n)", toolName: "bash", state: state,
                            input: String(repeating: "i", count: 200), output: "out \(n)", fileChanges: [],
                            terminalCommand: nil, children: [])
    }
    func agent(_ children: [RunJournal.Activity], delta: Bool = false) -> RunJournal.Activity {
        RunJournal.Activity(id: "agent", title: "Extend the translator", toolName: "task", state: "running",
                            input: "brief", output: nil, fileChanges: [], terminalCommand: nil,
                            children: children, childrenDelta: delta ? true : nil)
    }
    func size(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1 }
    func agentNow(_ journal: RunJournal) -> RunJournal.Activity? {
        journal.recoveryState()?.activeRun?.messages.first { $0.id == reply }?.activities.first { $0.id == "agent" }
    }

    // 1. Deltas: a changed step is replaced, a new one appended, the others kept.
    let deltas = try RunJournal(sessionID: sessionID, directory: directory, compactionThreshold: 64 << 10)
    func add(_ journal: RunJournal, _ kind: RunJournal.EventKind, _ edit: (inout RunJournal.Event) -> Void = { _ in }) throws {
        var event = RunJournal.Event(sessionID: sessionID, runID: runID, kind: kind)
        edit(&event)
        try journal.append(event)
    }
    try add(deltas, .turnStarted) { $0.prompt = "Port the game" }
    try add(deltas, .messageStarted) { $0.messageID = reply; $0.role = "assistant"; $0.text = "" }
    try add(deltas, .toolActivity) { $0.messageID = reply; $0.activity = agent([step(1, "running"), step(2, "running")]) }
    try add(deltas, .toolActivity) { $0.messageID = reply; $0.activity = agent([step(1), step(3, "running")], delta: true) }
    let merged = agentNow(deltas)
    expect(merged?.children.map(\.id) == ["step-1", "step-2", "step-3"], "delta steps merge by ID: \(merged?.children.map(\.id) ?? [])")
    expect(merged?.children.first?.state == "succeeded" && merged?.children[1].state == "running"
           && merged?.childrenDelta == nil, "the changed step is replaced and the others kept")

    // 2. Full snapshots of a growing subagent (the old writer): 300 steps would write about
    // 15 MB; compaction while the run is still unfinished keeps it near one snapshot.
    let fullID = UUID()
    let full = try RunJournal(sessionID: fullID, directory: directory, compactionThreshold: 64 << 10)
    func addFull(_ kind: RunJournal.EventKind, _ edit: (inout RunJournal.Event) -> Void = { _ in }) throws {
        var event = RunJournal.Event(sessionID: fullID, runID: runID, kind: kind)
        edit(&event)
        try full.append(event)
    }
    let queued = RunJournal.QueueItem(id: UUID(), text: "Then write the report", includesAmbientContext: false)
    try addFull(.turnStarted) { $0.prompt = "Port the game" }
    try addFull(.messageStarted) { $0.messageID = reply; $0.role = "assistant"; $0.text = "Working" }
    try addFull(.queueAdded) { $0.queueItem = queued }
    var steps: [RunJournal.Activity] = []
    for n in 1...300 {
        steps.append(step(n))
        try addFull(.toolActivity) { $0.messageID = reply; $0.activity = agent(steps) }
        if n % 50 == 0 { try addFull(.output) { $0.messageID = reply; $0.text = " \(n)" } }
    }
    try addFull(.output) { $0.messageID = reply; $0.text = " done" }
    let fullState = full.recoveryState()
    let fullAgent = fullState?.activeRun?.messages.first?.activities.first
    expect(fullAgent?.children.count == 300, "the unfinished run still has every step: \(fullAgent?.children.count ?? -1)")
    expect(fullState?.activeRun?.messages.first?.text == "Working 50 100 150 200 250 300 done", "its text is intact")
    expect(fullState?.queued == [queued], "the queued item survives in-run compaction")
    expect(size(full.fileURL) < 1_000_000, "the journal compacts while the run is unfinished: \(size(full.fileURL)) bytes")
    try addFull(.output) { $0.messageID = reply; $0.text = "!" }
    expect(full.recoveryState()?.activeRun?.messages.first?.text.hasSuffix("done!") == true, "appends continue after it")

    // 3. A large uncompacted journal (written with compaction off) is read in chunks, folded and
    // rewritten when it opens; its sequence numbers keep rising.
    let bigID = UUID()
    let big = try RunJournal(sessionID: bigID, directory: directory, compactionThreshold: .max)
    for kind in [RunJournal.EventKind.turnStarted, .messageStarted] {
        var event = RunJournal.Event(sessionID: bigID, runID: runID, kind: kind)
        if kind == .messageStarted { event.messageID = reply; event.role = "assistant"; event.text = "" }
        try big.append(event)
    }
    steps = []
    for n in 1...120 {
        steps.append(step(n))
        var event = RunJournal.Event(sessionID: bigID, runID: runID, kind: .toolActivity)
        event.messageID = reply
        event.activity = agent(steps)
        try big.append(event)
    }
    let bigBefore = big.recoveryState()
    let bigSize = size(big.fileURL)
    let highest = RunJournal.loadEvents(from: big.fileURL).map(\.sequence).max() ?? 0
    let savedCollapse = RunJournal.collapseOnLoadBytes
    RunJournal.collapseOnLoadBytes = 64 << 10
    let loaded = RunJournal.load(from: big.fileURL)
    expect(loaded.folded == 119 && loaded.maxSequence == highest, "reading folds the superseded snapshots: \(loaded.folded)")
    expect(RunJournal.recoveryState(from: loaded.events) == bigBefore, "folding keeps the recovery state")
    let reopened = try RunJournal(sessionID: bigID, directory: directory, compactionThreshold: 64 << 10)
    RunJournal.collapseOnLoadBytes = savedCollapse
    expect(size(reopened.fileURL) < bigSize / 20, "opening rewrites it: \(bigSize) -> \(size(reopened.fileURL)) bytes")
    expect(reopened.recoveryState() == bigBefore, "the reopened journal recovers the same run")
    var after = RunJournal.Event(sessionID: bigID, runID: runID, kind: .output)
    after.messageID = reply
    after.text = "next"
    try reopened.append(after)
    expect((RunJournal.loadEvents(from: reopened.fileURL).last?.sequence ?? 0) > highest, "new records continue the sequence")
} catch {
    failures += 1
    fputs("FAIL: unexpected error in journal growth: \(error)\n", stderr)
}

// Out of space: a write that fails (code 640) leaves a partial record and fails every later write;
// recovery while the disk is still full fails too; once there's space, recovery cuts off the partial
// record, writes what the caller says replay needs (given the file's state) and the journal works again.
do {
    let sessionID = UUID()
    let runID = UUID()
    let reply = UUID()
    final class Disk: @unchecked Sendable { var full = false; var partial = false }
    let disk = Disk()
    let journal = try RunJournal(sessionID: sessionID, directory: directory, writeData: { handle, data in
        if disk.full {
            if disk.partial {
                disk.partial = false
                try handle.write(contentsOf: data.prefix(data.count / 2))
            }
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try handle.write(contentsOf: data)
    })
    func event(_ kind: RunJournal.EventKind, _ edit: (inout RunJournal.Event) -> Void = { _ in }) -> RunJournal.Event {
        var event = RunJournal.Event(sessionID: sessionID, runID: runID, kind: kind)
        edit(&event)
        return event
    }
    func recover(_ events: @escaping (RunJournal.RecoveryState?) -> [RunJournal.Event]) -> Result<Bool, Error> {
        let done = DispatchSemaphore(value: 0)
        var result: Result<Bool, Error> = .success(false)
        journal.recover(events) { result = $0; done.signal() }
        done.wait()
        return result
    }
    let first = RunJournal.QueueItem(id: UUID(), text: "Then write the report", includesAmbientContext: false)
    let second = RunJournal.QueueItem(id: UUID(), text: "And archive the traces", includesAmbientContext: false)
    try journal.append(event(.turnStarted) { $0.prompt = "Port the game" })
    try journal.append(event(.messageStarted) { $0.messageID = reply; $0.role = "assistant"; $0.text = "Working" })
    try journal.append(event(.queueAdded) { $0.queueItem = first })

    disk.full = true
    disk.partial = true
    var code = 0
    do { try journal.append(event(.output) { $0.messageID = reply; $0.text = " and more" }) }
    catch { code = (error as NSError).code }
    expect(code == 640 && journal.hasFailed, "an out-of-space write fails the journal (code \(code))")
    expect((try? Data(contentsOf: journal.fileURL))?.last != 0x0A, "the failed write left a partial record")
    disk.full = false
    var sticky = false
    do { try journal.append(event(.queueAdded) { $0.queueItem = second }) } catch { sticky = true }
    expect(sticky, "later writes fail until the journal recovers, even with space again")
    disk.full = true
    if case .success = recover({ _ in [event(.historyGap) { $0.reason = "too early" }] }) {
        expect(false, "recovery while the disk is still full fails")
    }
    expect(journal.hasFailed, "it stays failed")

    disk.full = false
    var seen: RunJournal.RecoveryState?
    let gap = "Run history couldn't be saved from 2:56 AM to 2:58 AM."
    let recovered = recover { state in
        seen = state
        return [event(.historyGap) { $0.reason = gap },
                event(.messageStarted) { $0.messageID = reply; $0.role = "assistant"; $0.text = "Working and done" },
                event(.queueCleared),
                event(.queueAdded) { $0.queueItem = first },
                event(.queueAdded) { $0.queueItem = second }]
    }
    expect((try? recovered.get()) == true && !journal.hasFailed, "recovery succeeds once there's space")
    expect(seen?.activeRun?.id == runID && seen?.queued == [first], "it was given the file's state")
    let data = (try? Data(contentsOf: journal.fileURL)) ?? Data()
    let lines = data.split(separator: 0x0A)
    let events = RunJournal.loadEvents(from: journal.fileURL)
    expect(data.last == 0x0A && events.count == lines.count && events.count == 8, "the partial record is gone: \(events.count) of \(lines.count)")
    expect(events.map(\.sequence) == Array(1...8), "sequence numbers continue: \(events.map(\.sequence))")
    let state = journal.recoveryState()
    expect(state?.activeRun?.missingHistory == gap, "replay is told history is missing")
    expect(state?.activeRun?.messages.first?.text == "Working and done" && state?.queued == [first, second],
           "replay gets the current text and queue")
    try journal.append(event(.output) { $0.messageID = reply; $0.text = "!" })
    expect(journal.recoveryState()?.activeRun?.messages.first?.text == "Working and done!", "writes continue")
    expect((try? recover({ _ in [event(.historyGap)] }).get()) == false, "a healthy journal ignores recover")
    expect(RunJournal.loadEvents(from: journal.fileURL).count == 9, "and writes nothing")
} catch {
    failures += 1
    fputs("FAIL: unexpected error in out-of-space recovery: \(error)\n", stderr)
}

if failures == 0 {
    print("Run journal tests passed")
} else {
    exit(1)
}
