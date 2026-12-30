import XCTest
@testable import Cantrip

/// Three scheduled Home runs worked for minutes, ended without a word and were saved as succeeded,
/// so nobody saw that their reports were missing. A background run without a reply is tried once
/// more on the next backend and then failed. Real store, runner and session; scripted backends.
@MainActor
final class HomeEmptyReplyXCTests: XCTestCase {
    private final class Scripted: Backend {
        var turns: [[BackendEvent]] = []
        private(set) var prompts: [String] = []
        let marker: String
        init(marker: String) { self.marker = marker }
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            // Any other due Home work gets no answer here.
            guard request.prompt.contains(marker) || !prompts.isEmpty || request.prompt.contains(ChatSession.resumePrompt) else { return }
            prompts.append(request.prompt)
            guard !turns.isEmpty else { return }
            turns.removeFirst().forEach(onEvent)
        }
        func cancel() {}
        func reset() {}
    }

    private static let marker = "Write the sample report."
    private var store: CantripHomeStore { .shared }
    private var manager: SessionManager!
    private var first: Scripted!
    private var second: Scripted!
    private var third: Scripted!
    private var taskID: UUID!
    private var restore: [() -> Void] = []

    override func setUp() async throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        let settings = AppSettings.shared
        let saved = (settings.cantripHomeEnabled, settings.backend, settings.limitFallbackEntries, settings.limitFallbackModels,
                     ChatSession.autoResumeDelay, PrivacyGate.shared.policy, store.runner.makeSession)
        restore = [{ [store] in
            settings.cantripHomeEnabled = saved.0
            settings.backend = saved.1
            settings.limitFallbackModels = saved.3
            settings.limitFallbackEntries = saved.2
            ChatSession.autoResumeDelay = saved.4
            PrivacyGate.shared.policy = saved.5
            store.runner.makeSession = saved.6
            BackendLimitTracker.shared.clear()
            NetworkMonitor.shared.setOnlineForTesting(true)
        }]
        PrivacyGate.shared.policy = {
            var policy = AgentPolicyDocument()
            policy.privacyGate.enabled = false
            return policy
        }
        settings.cantripHomeEnabled = true
        settings.backend = .antigravity
        settings.limitFallbackEntries = [FallbackEntry(backend: BackendKind.claudeCode.rawValue),
                                         FallbackEntry(backend: BackendKind.codex.rawValue)]
        ChatSession.autoResumeDelay = 0.05
        BackendLimitTracker.shared.clear()
        NetworkMonitor.shared.setOnlineForTesting(true)
        first = Scripted(marker: Self.marker)
        second = Scripted(marker: Self.marker)
        third = Scripted(marker: Self.marker)
        manager = SessionManager()
        store.attach(manager: manager)
        var backends = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, third as Backend) })
        backends[.antigravity] = first
        backends[.claudeCode] = second
        store.runner.makeSession = { [third] in
            ChatSession(id: $0, copilotBackend: third!, cantripHomeRun: true, backendOverrides: backends)
        }
    }

    /// Creates the scheduled task, already due: it can start at once, so the backends' turns come first.
    private func schedule() throws {
        let object: [String: Any] = [
            "title": "Sample report", "prompt": Self.marker,
            "schedule": ["kind": "weekdays", "summary": "Weekdays at 9 AM", "timeZone": "UTC",
                         "weekdays": [2, 3, 4, 5, 6], "hour": 9, "minute": 0] as [String: Any],
            "workspace": [
                "recordLabel": "Item", "recordLabelPlural": "Items", "icon": "tray",
                "fields": [["key": "name", "label": "Name", "kind": "text", "required": true]],
                "list": ["titleField": "name", "subtitleFields": []] as [String: Any],
                "detailSections": [["title": "Details", "fields": ["name"]] as [String: Any]],
            ] as [String: Any],
            "initialRecords": [["name": "First"]],
        ]
        taskID = try store.create(JSONDecoder().decode(
            CantripHomeTaskProposal.self, from: JSONSerialization.data(withJSONObject: object)),
            now: Date().addingTimeInterval(-7 * 86_400)).id  // due by now
    }

    override func tearDown() async throws {
        restore.forEach { $0() }
        restore = []
        if let taskID { try? store.delete(id: taskID) }
        manager = nil
    }

    /// A turn as the three runs had it: steps and output tokens, and `text` as its only words.
    private func turn(_ text: String? = nil, steps: Int = 2, end: TurnEnd = .finished) -> [BackendEvent] {
        let activities = (0..<steps).map { index in
            BackendEvent.activity(ToolActivity(id: "step-\(UUID().uuidString)", title: "Read file \(index)", toolName: "read_file",
                                               state: .succeeded, input: nil, output: "ok", fileChanges: []))
        }
        return activities + (text.map { [.textDelta($0)] } ?? [])
            + [.usage(BackendUsage(backend: "test", costUSD: 0, inputTokens: 900, outputTokens: 120))]
            + BackendEvent.ending(end)
    }

    /// Runs the task to its end; its entry in the run history and the task's own must agree.
    private func run(line: UInt = #line) async throws -> CantripHomeBackgroundRun {
        if taskID == nil { try schedule() }
        store.runner.tick(now: Date())
        let run = try await finished(line: line) { $0.taskID == self.taskID }
        let task = try XCTUnwrap(store.tasks.first { $0.id == taskID }, line: line)
        let own = try XCTUnwrap(task.runs.first, line: line)
        XCTAssertEqual(own.status, run.status, "the task list and the run history agree", line: line)
        XCTAssertEqual(task.state, run.status == "succeeded" ? .succeeded : .failed, line: line)
        XCTAssertFalse(own.summary.isEmpty, line: line)
        return run
    }

    private func finished(line: UInt = #line, _ matches: @escaping (CantripHomeBackgroundRun) -> Bool) async throws -> CantripHomeBackgroundRun {
        let deadline = Date().addingTimeInterval(120)  // only ends a hung test; a busy Mac took 28 s
        while store.backgroundRuns.first(where: matches)?.finishedAt == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let run = try XCTUnwrap(store.backgroundRuns.first(where: matches), line: line)
        XCTAssertNotNil(run.finishedAt, "the run ended", line: line)
        XCTAssertFalse(run.status == "succeeded" && run.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       "an empty reply is never a success", line: line)
        return run
    }

    func testAnEmptyReplyIsRetriedOnceOnTheNextBackend() async throws {
        first.turns = [turn()]
        second.turns = [turn("The report is ready.\n\nSummary: 3 items checked.")]
        let run = try await run()
        XCTAssertEqual(run.status, "succeeded")
        XCTAssertEqual(run.summary, "3 items checked.")
        XCTAssertEqual([first, second, third].map(\.prompts.count), [1, 1, 0])
    }

    func testAnEmptyReplyIsNeverStoredAsSucceeded() async throws {
        first.turns = [turn()]
        second.turns = [turn()]
        third.turns = [turn("Never asked.")]
        let run = try await run()
        XCTAssertEqual(run.status, "failed")
        XCTAssertTrue(run.summary.contains("ended with no reply after 2 tool calls."), run.summary)
        XCTAssertEqual([first, second, third].map(\.prompts.count), [1, 1, 0], "one retry, no more")
    }

    func testAReplyOfOnlyWhitespaceIsEmpty() async throws {
        first.turns = [turn(" \n\n\t")]
        second.turns = [turn("\n")]
        let run = try await run()
        XCTAssertEqual(run.status, "failed")
        XCTAssertTrue(run.summary.contains("ended with no reply"), run.summary)
    }

    func testWithoutAFallbackTheRunFailsAfterItsOneRetry() async throws {
        AppSettings.shared.limitFallbackEntries = []
        AppSettings.shared.limitFallbackModels = [:]
        first.turns = [turn(), turn(), turn("Never asked.")]
        let run = try await run()
        XCTAssertEqual(run.status, "failed")
        XCTAssertTrue(run.summary.contains("ended with no reply"), run.summary)
        XCTAssertEqual(first.prompts.count, 2)
    }

    func testAnIncidentRunWithoutAReplyFailsToo() async throws {
        let id = UUID()
        first.turns = [turn()]
        second.turns = [turn()]
        XCTAssertTrue(store.runner.submitIncident(
            id: id, prompt: "[incident:\(id.uuidString.lowercased())] \(Self.marker)", now: Date()))
        store.runner.tick(now: Date())
        let run = try await finished { $0.incidentID == id }
        XCTAssertEqual(run.status, "failed")
        XCTAssertTrue(run.summary.contains("ended with no reply"), run.summary)
    }

    func testARefusedToolIsNamedInTheResult() async throws {
        let refused = TurnEnd(reason: .denied, code: "permission_check",
                              message: "Antigravity's own permission check refused read_file and ended the turn.")
        AppSettings.shared.limitFallbackEntries = []
        AppSettings.shared.limitFallbackModels = [:]
        first.turns = [turn(end: refused), turn(end: refused)]
        let run = try await run()
        XCTAssertEqual(run.status, "failed")
        XCTAssertTrue(run.summary.contains(refused.message), run.summary)
    }

    /// Home takes its blocks out of a reply; one that was only a block still said something.
    func testAReplyOfOnlyHomeBlocksIsNotEmpty() async throws {
        try schedule()
        let record = try XCTUnwrap(store.tasks.first { $0.id == taskID }?.workspace?.records.first)
        let change = #"{"operation":"upsert","id":"\#(record.id.uuidString)","values":{"name":"Changed"}}"#
        first.turns = [turn("```cantrip-task-records\n{\"taskID\":\"\(taskID!.uuidString)\",\"changes\":[\(change)]}\n```")]
        let run = try await run()
        XCTAssertEqual(run.status, "succeeded", run.summary)
        XCTAssertEqual(store.tasks.first { $0.id == taskID }?.workspace?.records.first?.values["name"], "Changed")
        XCTAssertEqual([first, second, third].map(\.prompts.count), [1, 0, 0], "nothing to retry")
    }

    /// The last door: whatever ends a run, the store doesn't keep a silent success.
    func testTheStoreRefusesASilentSuccess() async throws {
        try schedule()
        store.runner.tick(now: Date())
        let run = try XCTUnwrap(store.backgroundRuns.first { $0.taskID == taskID })
        store.complete(runID: run.id, status: "succeeded", summary: " \n")
        let saved = try await finished { $0.id == run.id }
        XCTAssertEqual(saved.status, "failed")
        XCTAssertEqual(saved.summary, "The run ended with no reply.")
        XCTAssertEqual(store.tasks.first { $0.id == taskID }?.state, .failed)
        store.runner.finish(jobID: run.id, status: "cancelled", summary: "")
    }
}
