import Foundation

/// A backend whose turn streams a subagent's growing activity, as Copilot does: every update
/// carries all of the agent's steps so far.
private final class SubagentFixtureBackend: Backend {
    var prompts: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func cancel() {}
    func reset() {}
}

extension SessionTabTests {
    /// Each update of a subagent's activity resends all its steps; the run journal records the
    /// first in full and then only the steps that changed, and replay still restores every step.
    @MainActor
    static func testSubagentJournalDeltas() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen) = (.copilot, false, false, false)
        defer { (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen) = saved }
        let backend = SubagentFixtureBackend()
        let tab = ChatSession(copilotBackend: backend)
        defer { tab.cancel() }
        tab.submitRemote("Port the game", mode: .queue)
        try await waitForJournalTest { backend.prompts.count == 1 }

        func step(_ n: Int, _ state: ToolActivityState) -> ToolActivity {
            ToolActivity(id: "step-\(n)", title: "Step \(n)", toolName: "Shell", state: state,
                         input: String(repeating: "x", count: 4_000), output: state == .running ? nil : "ok \(n)",
                         fileChanges: [], terminalCommand: "make step\(n)")
        }
        func agent(_ children: [ToolActivity]) -> ToolActivity {
            var activity = ToolActivity(id: "agent-1", title: "Extend the shader translator", toolName: "task",
                                        state: .running, input: "brief", output: nil, fileChanges: [], terminalCommand: nil)
            activity.children = children
            return activity
        }
        let updates = [
            [step(1, .running)],
            [step(1, .succeeded), step(2, .running)],
            [step(1, .succeeded), step(2, .succeeded), step(3, .running)],
            [step(1, .succeeded), step(2, .succeeded), step(3, .running)],
        ]
        for children in updates { backend.sink?(.activity(agent(children))) }
        try await tab.flushJournal()

        let url = RunJournal.defaultDirectory.appendingPathComponent("\(tab.id.uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let events = RunJournal.loadEvents(from: url)
        let records = events.compactMap { $0.kind == .toolActivity ? $0.activity : nil }.filter { $0.id == "agent-1" }
        precondition(records.map { $0.children.map(\.id) } == [["step-1"], ["step-1", "step-2"], ["step-2", "step-3"], []],
                     "only changed steps after the first record: \(records.map { $0.children.map(\.id) })")
        precondition(records.map(\.childrenDelta) == [nil, true, true, true], "\(records.map(\.childrenDelta))")
        let restored = RunJournal.recoveryState(from: events)?.activeRun?.messages
            .flatMap(\.activities).first { $0.id == "agent-1" }
        precondition(restored?.children.map(\.id) == ["step-1", "step-2", "step-3"]
                     && restored?.children.map(\.state) == ["succeeded", "succeeded", "running"],
                     "replay restores every step: \(restored?.children.map { "\($0.id) \($0.state)" } ?? [])")
        print("Subagent journal deltas passed")
    }
}

extension SessionTabTests {
    /// The disk fills mid-turn: run history stops saving, the tab says so, and the queue waits (its
    /// items exist only in memory). The turn ends while the disk is still full. Once there's space
    /// again the journal recovers by itself: the error clears and says history saved again, the queue
    /// starts, and the journal records the gap, the end of the old run and the new run. A tab that
    /// restarts before the disk frees up keeps its newer saved conversation over the journal's text.
    @MainActor
    static func testJournalRecoversAfterDiskFull() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
        let savedRouter = (settings.copilotPath, ChatSession.queueGroupingDelay, ChatSession.journalRetryDelays)
        let router = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-disk-router-\(UUID().uuidString)")
        try "#!/bin/sh\nexit 9\n".write(to: router, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: router.path)
        (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork)
            = (.copilot, false, false, false, false)
        (settings.copilotPath, ChatSession.queueGroupingDelay, ChatSession.journalRetryDelays) = (router.path, 50_000_000, [0.05])
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.attachScreen, settings.childTabsAutoFork) = saved
            (settings.copilotPath, ChatSession.queueGroupingDelay, ChatSession.journalRetryDelays) = savedRouter
            try? FileManager.default.removeItem(at: router)
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-disk-full-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        final class Disk: @unchecked Sendable { var full = false }
        let disk = Disk()
        func journal(_ id: UUID) throws -> RunJournal {
            try RunJournal(sessionID: id, directory: directory, writeData: { handle, data in
                if disk.full { throw CocoaError(.fileWriteOutOfSpace) }
                try handle.write(contentsOf: data)
            })
        }
        let backend = SubagentFixtureBackend()
        let tab = ChatSession(copilotBackend: backend, makeJournal: journal)
        defer { tab.cancel() }
        func settle() async throws { try await Task.sleep(nanoseconds: 300_000_000) }

        tab.submitRemote("Port the game", mode: .queue)
        try await waitForJournalTest { backend.prompts.count == 1 }
        backend.sink?(.textDelta("Rebuilding the trace."))
        try await tab.flushJournal()
        let firstRun = try requireJournal(RunJournal.loadEvents(from: directory.appendingPathComponent("\(tab.id.uuidString).jsonl"))
            .first { $0.kind == .turnStarted }?.runID)

        // 1. The disk fills: the next write fails, the tab says so, and the failure sticks.
        disk.full = true
        backend.sink?(.textDelta(" Proving the next stop."))
        try await waitForJournalTest { tab.journalError != nil }
        precondition(tab.messages.contains { $0.role == .error && $0.text.hasPrefix("Run history could not be saved") })
        tab.submitRemote("Then write the report", mode: .queue)
        precondition(tab.queued.map(\.text) == ["Then write the report"])
        backend.sink?(.textDelta(" Done."))
        let finished = backend.sink
        backend.sink = nil
        finished?(.done)
        try await settle()
        precondition(!tab.isStreaming && backend.prompts.count == 1 && tab.queued.count == 1,
                     "the queue waits while run history can't be saved")
        precondition(tab.journalError != nil, "retries fail while the disk is still full")

        // 2. A restart now would replay the journal's older text: the saved conversation wins.
        tab.persistTranscript()
        let copyDir = directory.appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: copyDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: directory.appendingPathComponent("\(tab.id.uuidString).jsonl"),
                                         to: copyDir.appendingPathComponent("\(tab.id.uuidString).jsonl"))
        let replayed = ChatSession(id: tab.id, copilotBackend: SubagentFixtureBackend(),
                                   makeJournal: { try RunJournal(sessionID: $0, directory: copyDir) })
        precondition(replayed.messages.contains { $0.text == "Rebuilding the trace. Proving the next stop. Done." },
                     "the newer conversation text is kept: \(replayed.messages.map { String($0.text.prefix(50)) })")
        replayed.cancel()
        tab.persistTranscript()

        // 3. Space comes back: the journal recovers, the error says so, and the queue starts.
        disk.full = false
        try await waitForJournalTest(timeout: 10) { tab.journalError == nil }
        try await waitForJournalTest(timeout: 30) { backend.prompts.count == 2 }
        precondition(backend.prompts[1].contains("Then write the report"), backend.prompts[1])
        precondition(tab.messages.contains { $0.role == .error && $0.text.contains("It's saving again") },
                     "the error message says history is saving again")
        try await tab.flushJournal()
        let events = RunJournal.loadEvents(from: directory.appendingPathComponent("\(tab.id.uuidString).jsonl"))
        precondition(events.contains { $0.kind == .historyGap && $0.reason?.contains("couldn't be saved") == true },
                     "the journal records the gap")
        precondition(events.contains { $0.kind == .result && $0.runID == firstRun }, "the old run's end is recorded")
        let state = RunJournal.recoveryState(from: events)
        precondition(state?.activeRun != nil && state?.activeRun?.id != firstRun && state?.queued.isEmpty == true,
                     "replay sees the new run, not the old one, and nothing left queued")
        backend.sink?(.done)
        print("Run history recovers after a full disk passed")
    }

    private static func requireJournal<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
