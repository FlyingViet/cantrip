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
