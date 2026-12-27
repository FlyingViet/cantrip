import XCTest
@testable import Cantrip

/// A background task run whose record changes Cantrip refused said "3 updated" in its saved result:
/// the correction it asked for came back with another wrong record ID, and that second refusal only
/// reached a reply that is deleted with the run. Real store, runner and session; scripted backend.
@MainActor
final class HomeUnsavedRecordsXCTests: XCTestCase {
    private final class Scripted: Backend {
        var replies: [BackendEvent?] = []  // nil: no answer
        var prompts: [String] = []
        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            // Any other due Home work gets no answer here.
            guard request.prompt.contains("Update the sample items.") || request.prompt.contains("(Cantrip check") else { return }
            prompts.append(request.prompt)
            guard !replies.isEmpty, let reply = replies.removeFirst() else { return }
            onEvent(reply)
            if case .textDelta = reply { onEvent(.done) }
        }
        func cancel() {}
        func reset() {}
    }

    private var store: CantripHomeStore { .shared }
    private var manager: SessionManager!
    private var backend: Scripted!
    private var taskID: UUID!
    private var savedMakeSession: ((UUID) -> ChatSession)!
    private var savedHomeEnabled = false
    private var savedPolicy: (() -> AgentPolicyDocument)!

    override func setUp() async throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        savedPolicy = PrivacyGate.shared.policy
        PrivacyGate.shared.policy = {
            var policy = AgentPolicyDocument()
            policy.privacyGate.enabled = false
            return policy
        }
        savedHomeEnabled = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        backend = Scripted()
        manager = SessionManager()
        store.attach(manager: manager)
        savedMakeSession = store.runner.makeSession
        let scripted = backend!
        let overrides = Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, scripted as Backend) })
        store.runner.makeSession = {
            ChatSession(id: $0, copilotBackend: scripted, cantripHomeRun: true, backendOverrides: overrides)
        }
        let object: [String: Any] = [
            "title": "Sample tracker", "prompt": "Update the sample items.",
            "schedule": ["kind": "weekdays", "summary": "Weekdays at 9 AM", "timeZone": "UTC",
                         "weekdays": [2, 3, 4, 5, 6], "hour": 9, "minute": 0] as [String: Any],
            "workspace": [
                "recordLabel": "Item", "recordLabelPlural": "Items", "icon": "tray",
                "fields": [["key": "name", "label": "Name", "kind": "text", "required": true],
                           ["key": "note", "label": "Note", "kind": "text", "required": false]],
                "list": ["titleField": "name", "subtitleFields": ["note"]] as [String: Any],
                "detailSections": [["title": "Details", "fields": ["name", "note"]] as [String: Any]],
            ] as [String: Any],
            "initialRecords": [["name": "First", "note": "old"], ["name": "Second", "note": "old"]],
        ]
        taskID = try store.create(JSONDecoder().decode(
            CantripHomeTaskProposal.self, from: JSONSerialization.data(withJSONObject: object)),
            now: Date().addingTimeInterval(-7 * 86_400)).id  // due by now
    }

    override func tearDown() async throws {
        AppSettings.shared.cantripHomeEnabled = savedHomeEnabled
        store.runner.makeSession = savedMakeSession
        PrivacyGate.shared.policy = savedPolicy
        if let taskID { try? store.delete(id: taskID) }
        manager = nil
    }

    private var records: [CantripHomeTaskRecord] {
        store.tasks.first { $0.id == taskID }?.workspace?.records ?? []
    }
    private var notes: [String] { records.sorted { $0.values["name"]! < $1.values["name"]! }.map { $0.values["note"] ?? "" } }
    private func id(_ name: String) -> UUID { records.first { $0.values["name"] == name }!.id }

    /// The real slip: the right first group, the rest from somewhere else.
    private func mistyped(_ id: UUID) -> UUID {
        UUID(uuidString: String(id.uuidString.prefix(8)) + "-" + String(UUID().uuidString.dropFirst(9)))!
    }

    private func block(_ ids: [UUID]) -> String {
        let changes = ids.map { #"{"operation":"upsert","id":"\#($0.uuidString)","values":{"note":"new"}}"# }
        return "```cantrip-task-records\n{\"taskID\":\"\(taskID!.uuidString)\",\"changes\":[\(changes.joined(separator: ","))]}\n```"
    }

    private let report = "Checked everything.\n\nSummary: 2 updated, 0 removed.\n\n"

    /// Runs the task once and returns its two saved results: the run history's and the task's own.
    private func run(_ replies: [BackendEvent?], line: UInt = #line) async throws -> CantripHomeBackgroundRun {
        backend.replies = replies
        store.runner.tick(now: Date())
        let deadline = Date().addingTimeInterval(10)
        while store.backgroundRuns.first(where: { $0.taskID == taskID })?.finishedAt == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let run = try XCTUnwrap(store.backgroundRuns.first { $0.taskID == taskID }, line: line)
        XCTAssertEqual(run.status, "succeeded", line: line)
        let own = try XCTUnwrap(store.tasks.first { $0.id == taskID }?.runs.first, line: line)
        XCTAssertEqual(own.summary.contains("not saved"), run.summary.contains("not saved"), "both results agree", line: line)
        return run
    }

    func testARunWhoseCorrectionIsRefusedTooSaysItsRecordsWereNotSaved() async throws {
        let wrong = mistyped(id("Second")), wrongAgain = mistyped(id("Second"))
        let run = try await run([.textDelta(report + block([id("First"), wrong])), .textDelta(block([id("First"), wrongAgain]))])
        XCTAssertTrue(run.summary.hasPrefix("Record changes were not saved: Task record \(wrongAgain.uuidString) not found."), run.summary)
        XCTAssertTrue(run.summary.contains("2 updated, 0 removed."), "the run's own summary stays: \(run.summary)")
        XCTAssertEqual(notes, ["old", "old"], "a refused block is not applied in part")
        XCTAssertEqual(backend.prompts.count, 2, "one correction, no more")
        let ask = try XCTUnwrap(backend.prompts.last)
        XCTAssertTrue(ask.contains("Task record \(wrong.uuidString) not found. The closest existing ID is \(id("Second").uuidString)."), ask)
    }

    func testACorrectedBlockIsSaved() async throws {
        let run = try await run([.textDelta(report + block([id("First"), mistyped(id("Second"))])),
                                 .textDelta(block([id("First"), id("Second")]))])
        XCTAssertEqual(notes, ["new", "new"])
        XCTAssertEqual(run.summary, "2 updated, 0 removed.")
    }

    func testACorrectionThatFailsIsReported() async throws {
        try await assertReported(after: .failure("The model stopped."))
    }

    func testACorrectionThatLeavesTheBlockOutIsReported() async throws {
        try await assertReported(after: .textDelta("I'll leave it out."))
    }

    private func assertReported(after answer: BackendEvent) async throws {
        let wrong = mistyped(id("Second"))
        let run = try await run([.textDelta(report + block([wrong])), answer])
        XCTAssertTrue(run.summary.hasPrefix("Record changes were not saved: Task record \(wrong.uuidString) not found."), run.summary)
        XCTAssertEqual(notes, ["old", "old"])
    }

    func testACorrectedBlockWithFewerChangesSaysHowManyWereLeftOut() async throws {
        let wrong = mistyped(id("Second"))
        let run = try await run([.textDelta(report + block([id("First"), wrong])), .textDelta(block([id("First")]))])
        XCTAssertEqual(notes, ["new", "old"])
        XCTAssertTrue(run.summary.hasPrefix("Record changes were not saved: 1 of 2 changes were left out of the corrected block."), run.summary)
        XCTAssertTrue(run.summary.contains(wrong.uuidString), run.summary)
    }

    func testEveryMissingRecordIsNamed() throws {
        let missing = [UUID(), UUID()]
        let changes = ([id("First")] + missing).map { #"{"operation":"delete","id":"\#($0.uuidString)"}"# }.joined(separator: ",")
        let batch = try JSONDecoder().decode(CantripHomeTaskRecordBatch.self, from: Data(
            "{\"taskID\":\"\(taskID!.uuidString)\",\"changes\":[\(changes)]}".utf8))
        XCTAssertThrowsError(try store.apply(batch)) { error in
            let message = CantripHomeProtocol.describe(error)
            for id in missing { XCTAssertTrue(message.contains("Task record \(id.uuidString) not found."), message) }
            XCTAssertFalse(message.contains(self.id("First").uuidString), message)
        }
        XCTAssertEqual(records.count, 2)
    }
}
