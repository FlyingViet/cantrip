import Foundation
import XCTest
@testable import Cantrip

/// Steering notes (`cantrip tab steer`) always arrive: one sent while the agent writes a checkpoint
/// is given to the fresh context, every note shows in `cantrip tab read` with whether the tab has
/// read it, and one the turn never took becomes the tab's next message.
final class SteeringNoteDeliveryXCTests: XCTestCase {
    private typealias Policy = ContextCheckpointPolicy
    typealias LongTurnBackend = ContextCheckpointXCTests.LongTurnBackend

    /// Long enough that a clipped copy would lose its end.
    static let lateNote = "Do not delete the old builds: keep the newest fifty. "
        + String(repeating: "Check the size of each folder before you touch it. ", count: 20) + "END-OF-LATE-NOTE"

    private var directory: URL!
    private var saved: (backend: BackendKind, memory: Bool, screen: Bool, voice: Bool)!

    @MainActor
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-steering-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = AppSettings.shared
        saved = (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.voiceMode)
        settings.backend = .copilot
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (false, false, false)
        let defaults = CantripPaths.defaults
        defaults.set(true, forKey: Policy.Key.enabled)
        defaults.set(60_000, forKey: Policy.Key.contextTokens)
        defaults.set(8, forKey: Policy.Key.minToolCalls)
    }

    @MainActor
    override func tearDown() async throws {
        let settings = AppSettings.shared
        settings.backend = saved.backend
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (saved.memory, saved.screen, saved.voice)
        [Policy.Key.enabled, Policy.Key.contextTokens, Policy.Key.minToolCalls].forEach { CantripPaths.defaults.removeObject(forKey: $0) }
        try? FileManager.default.removeItem(at: directory)
    }

    private func waitUntil(timeout: TimeInterval = 30, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    private func makeTab(_ backend: Backend, in manager: SessionManager? = nil) throws -> ChatSession {
        let tab = ChatSession(copilotBackend: backend)
        tab.workdir = directory.path
        if let manager { try manager.addTab(tab, inSection: nil) }
        return tab
    }

    @MainActor
    private func run(_ tab: ChatSession, _ request: String) async throws {
        tab.send(request)
        try await waitUntil { tab.isStreaming }
        try await waitUntil { !tab.isStreaming }
    }

    // MARK: - The loss of 2026-12-23

    /// The note went out after the checkpoint request and before the switch, so only the session
    /// being replaced ever held it. The fresh context must get all of it.
    @MainActor
    func testANoteSentAfterTheCheckpointRequestReachesTheFreshContext() async throws {
        let backend = LongTurnBackend(totalSteps: 24)
        backend.holdsForRequestAfterStep = 14
        let tab = try makeTab(backend)
        defer { tab.cancel() }
        var sent = false
        backend.onRequest = {
            guard !sent else { return }
            sent = true
            MainActor.assumeIsolated { _ = try? tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home") }
        }
        try await run(tab, "Run all 24 steps of the sweep.")
        XCTAssertTrue(sent)
        XCTAssertGreaterThanOrEqual(backend.sessionPrompts.count, 2, "the turn went on in a fresh context")
        let fresh = backend.sessionPrompts.dropFirst().first?.first ?? ""
        XCTAssertTrue(fresh.contains(Self.lateNote), "the note sent during the checkpoint is missing from the fresh context")
    }

    /// Nothing in the transcript said a note was ever sent.
    @MainActor
    func testANoteShowsInTabRead() async throws {
        let manager = SessionManager()
        let backend = LongTurnBackend(totalSteps: 6)
        let tab = try makeTab(backend, in: manager)
        defer { tab.cancel() }
        backend.onStep = { step in
            guard step == 3 else { return }
            MainActor.assumeIsolated { _ = try? tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home") }
        }
        try await run(tab, "Run all 6 steps of the sweep.")
        let read = try TabInsight.read(tab.id.uuidString, turns: 1, full: false, manager: manager)
        XCTAssertTrue(read.contains(Self.lateNote), "tab read doesn't show the note:\n\(read)")
    }

    // MARK: - What the fresh context and the record say

    /// A note read before the request stays in the record too, and the unread and late ones are
    /// marked as given to the new context.
    @MainActor
    func testNotesSurviveTheCheckpointAndSayWhatBecameOfThem() async throws {
        let manager = SessionManager()
        let backend = LongTurnBackend(totalSteps: 24)
        backend.holdsForRequestAfterStep = 14
        let tab = try makeTab(backend, in: manager)
        defer { tab.cancel() }
        var results: [TabSteerResult] = []
        backend.onStep = { step in
            guard step == 3 else { return }
            MainActor.assumeIsolated { results.append(try! tab.steerActiveTurnSync("Use the small data set first.", source: "Cantrip Home")) }
        }
        backend.onRequest = {
            guard results.count == 1 else { return }
            MainActor.assumeIsolated { results.append(try! tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home")) }
        }
        try await run(tab, "Run all 24 steps of the sweep.")
        XCTAssertEqual(results.map(\.status), [.sent, .sent], "handed over is not read")
        XCTAssertTrue(results.allSatisfy { $0.summary.contains("not read yet") && $0.summary.contains("cantrip tab notes") }, "\(results)")
        XCTAssertEqual(results[0].json["read"] as? Bool, false)

        let fresh = try XCTUnwrap(backend.sessionPrompts.dropFirst().first?.first)
        let late = try XCTUnwrap(fresh.range(of: "These arrived while you were writing that checkpoint"))
        let earlier = try XCTUnwrap(fresh.range(of: "Steering notes from earlier in this turn"))
        XCTAssertTrue(fresh[late.upperBound..<earlier.lowerBound].contains(Self.lateNote))
        XCTAssertTrue(fresh[earlier.upperBound...].contains("Use the small data set first."))

        XCTAssertEqual(tab.steeringNotes().map(\.status), [.read, .carried])
        XCTAssertTrue(tab.queued.isEmpty, "a note the new context holds isn't sent again")
        let answer = TabInsight.handle(["action": "notes", "id": tab.id.uuidString], manager: manager)
        let notes = try XCTUnwrap(answer["notes"] as? [[String: Any]])
        XCTAssertEqual(notes.map { $0["text"] as? String }, ["Use the small data set first.", Self.lateNote])
        XCTAssertEqual(notes.map { $0["read"] as? Bool }, [true, true])
        let read = try TabInsight.read(tab.id.uuidString, turns: 1, full: false, manager: manager)
        XCTAssertTrue(read.contains("Steering note from Cantrip Home") && read.contains("given to the agent's new context in full"), read)
        // Clients draw it as a finished step, never a running one.
        let steps = tab.messages.flatMap(\.activities).filter { $0.toolName == SteeringNote.toolName }
        XCTAssertEqual(steps.map(\.state), [.succeeded, .succeeded])
    }

    /// A wait's notice joins the turn and pushes what came before it past the budget for the
    /// user's messages: the note, and the notice that came after the request, still arrive whole.
    @MainActor
    func testANoteSurvivesAJoiningWaitNotice() async throws {
        let backend = LongTurnBackend(totalSteps: 24)
        backend.holdsForRequestAfterStep = 14
        let tab = try makeTab(backend)
        defer { tab.cancel() }
        let filler = String(repeating: "Benchmark row with numbers. ", count: 400)
        func notice(_ name: String) -> WaitNotice { WaitNotice(waitID: UUID(), title: name, ended: "\(name) ended", files: []) }
        backend.onStep = { step in
            guard step == 4 else { return }
            MainActor.assumeIsolated { tab.receiveWaitNotice("(Automated: your wait “early” ended.)\n" + filler, notice: notice("early")) }
        }
        var asked = false
        backend.holdsWhile = { !asked && MainActor.assumeIsolated { !tab.pendingInjections.isEmpty } }
        backend.onRequest = {
            guard !asked else { return }
            asked = true
            MainActor.assumeIsolated {
                _ = try? tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home")
                tab.receiveWaitNotice("(Automated: your wait “late” ended.)\n" + filler + "END-OF-LATE-NOTICE", notice: notice("late"))
            }
        }
        try await run(tab, "Run all 24 steps of the sweep.")
        // A notice the turn couldn't take is the next message. On a busy Mac it has left the queue and
        // isn't with the backend yet when the turn ends, so wait for it to arrive.
        func rest() -> String {
            backend.sessionPrompts.dropFirst().flatMap { $0 }.joined(separator: "\n") + tab.queued.map(\.text).joined()
        }
        let deadline = Date().addingTimeInterval(10)
        while !rest().contains("END-OF-LATE-NOTICE"), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(rest().contains(Self.lateNote), "the note is gone")
        XCTAssertTrue(rest().contains("END-OF-LATE-NOTICE"), "the notice is gone")
    }

    /// The saved transcript keeps the notes; steps alone are dropped from it.
    @MainActor
    func testNotesAreSavedWithTheTranscript() throws {
        var message = ChatMessage(role: .assistant, text: "Working.")
        var note = SteeringNote(source: "Cantrip Home", text: Self.lateNote)
        message.setSteeringNote(note)
        (note.status, note.changedAt) = (.read, Date())
        message.setSteeringNote(note)
        XCTAssertEqual(message.steeringNotes, [note])
        XCTAssertEqual(message.activities.count, 1)
        let saved = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(saved.steeringNotes.map(\.id), [note.id])
        XCTAssertEqual(saved.steeringNotes.first?.text, Self.lateNote)
        XCTAssertEqual(saved.steeringNotes.first?.status, .read)
        // After a crash the journal gives back only the step.
        var restored = ChatMessage(role: .assistant, text: "Working.")
        restored.activities = [note.activity]
        restored.restoreSteeringNotes()
        XCTAssertEqual(restored.steeringNotes.first?.status, .read)
        XCTAssertEqual(restored.steeringNotes.first?.text, Self.lateNote)
    }

    // MARK: - A turn that ends before it reads the note

    /// The backend reports no reading, and the turn ends on the model call the note came during:
    /// the note runs next, even while the tab owns an active wait.
    @MainActor
    func testANoteTheTurnNeverReadRunsNextDespiteAnActiveWait() async throws {
        final class OneCall: Backend {
            var prompts: [String] = []
            var sink: ((BackendEvent) -> Void)?
            var supportsMidTurnInjection: Bool { sink != nil }
            var canSteerTurns: Bool { true }
            func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
                prompts.append(request.prompt)
                sink = onEvent
            }
            func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) { completion(.accepted(messageID: nil)) }
            func cancel() { sink = nil }
            func reset() { sink = nil }
            func finish(_ text: String) {
                let sink = sink
                self.sink = nil
                sink?(.textDelta(text))
                sink?(.done)
            }
        }
        let backend = OneCall()
        let tab = try makeTab(backend)
        defer { tab.cancel() }
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        tab.upcoming = upcoming
        var wait = RegisteredWait(title: "Sweep finishes", pid: getpid(), processStart: try XCTUnwrap(HomeUpcoming.processStart(getpid())))
        wait.tabID = tab.id
        wait.until = Date().addingTimeInterval(86_400)
        _ = try upcoming.addWait(wait)

        tab.send("Summarise the sweep.")
        try await waitUntil { backend.prompts.count == 1 }
        _ = try tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home")
        try await Task.sleep(nanoseconds: 50_000_000)
        backend.finish("Summary: done.")
        try await waitUntil(timeout: 5) { backend.prompts.count == 2 }
        let next = try XCTUnwrap(backend.prompts.dropFirst().first, "the note didn't run next")
        XCTAssertTrue(next.contains(Self.lateNote))
        XCTAssertTrue(next.contains("If you already acted on it"))
        XCTAssertEqual(tab.steeringNotes().map(\.status), [.delivered])
        backend.finish("Summary: applied.")
        try await waitUntil { !tab.isStreaming }
        XCTAssertEqual(backend.prompts.count, 2, "once")
    }

    /// The real Claude Code backend on the CLI's own protocol: the note comes during the turn's last
    /// model call, so the CLI runs it in a turn of its own after `result`. Cantrip must still be listening.
    @MainActor
    func testClaudeCodeReadsALateNoteInTheSameRun() async throws {
        let cli = try LateNoteClaude()
        defer { cli.finish() }
        let tab = ChatSession()
        tab.workdir = directory.path
        defer { tab.cancel() }
        tab.send("Summarise the sweep.")
        try await waitUntil { cli.received.count == 1 && tab.isStreaming }
        let sent = try tab.steerActiveTurnSync(Self.lateNote, source: "Cantrip Home")
        XCTAssertEqual(sent.status, .sent)
        try await waitUntil { cli.received.count == 2 }
        XCTAssertEqual(tab.steeringNotes().map(\.status), [.sent], "the CLI holds it, the agent hasn't seen it")
        cli.release()
        try await waitUntil { !tab.isStreaming }
        let reply = try XCTUnwrap(tab.messages.last { $0.role == .assistant })
        XCTAssertTrue(reply.text.contains("First answer.") && reply.text.contains("Applied the note."), reply.text)
        XCTAssertEqual(tab.steeringNotes().map(\.status), [.read])
        XCTAssertTrue(tab.queued.isEmpty, "read once, not sent again")
        XCTAssertEqual(cli.received.count, 2)
    }

    // MARK: - Receipts

    /// The rule for a backend that doesn't report reading, over every order of a few events:
    /// a note is never called read before a model call that began after it produced something.
    func testReceiptsNeverRunAhead() {
        enum Step: CaseIterable { case note, toolEnds, callEnds, callBegins, says }
        var orders = 0
        func explore(_ steps: [Step]) {
            if steps.count == 6 {
                orders += 1
                var receipts = SteeringReceipts()
                let note = UUID()
                var sent = false, callOpen = true, freshCall = false, tool = 0, said = false
                for step in steps {
                    switch step {
                    case .note:
                        guard !sent else { continue }
                        sent = true
                        _ = receipts.observe(.accepted(note, nativeID: nil))
                    case .toolEnds:
                        guard !callOpen else { continue }
                        tool += 1
                        said = said || !receipts.observe(.toolEnded("t\(tool)")).isEmpty
                    case .callEnds:
                        guard callOpen else { continue }
                        callOpen = false
                        said = said || !receipts.observe(.modelCallEnded).isEmpty
                    case .callBegins:
                        guard !callOpen else { continue }
                        callOpen = true
                        if sent { freshCall = true }
                        said = said || !receipts.observe(.output).isEmpty
                    case .says:
                        // More text from the running call, which may have begun before the note.
                        guard callOpen else { continue }
                        said = said || !receipts.observe(.output).isEmpty
                    }
                    if said { XCTAssertTrue(freshCall, "\(steps)") }
                }
                return
            }
            for step in Step.allCases { explore(steps + [step]) }
        }
        explore([])
        XCTAssertEqual(orders, 15_625)

        var receipts = SteeringReceipts()
        let note = UUID()
        _ = receipts.observe(.accepted(note, nativeID: "native"))
        XCTAssertEqual(receipts.observe(.toolEnded("a")) + receipts.observe(.output) + receipts.observe(.modelCallEnded), [],
                       "a backend that reports reading is taken at its word")
        XCTAssertEqual(receipts.observe(.inputRead(["other"])), [])
        XCTAssertEqual(receipts.observe(.inputRead(["native"])), [note])
    }
}

/// A `claude` CLI whose first turn is one model call: it takes a second message while that call runs,
/// ends the turn, then starts a turn of its own for the message (as CLI 2.1.356 does; recorded 2026-12-23).
private final class LateNoteClaude {
    let folder: URL
    private var restore: [() -> Void] = []

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("late-note-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("claude")
        try Data(Self.source.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        set(\.claudePath, script.path)
        set(\.backend, .claudeCode)
        set(\.shareLocation, false)
        set(\.shareCalendar, false)
        set(\.fileRAGEnabled, false)
    }

    private func set<Value>(_ path: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value) {
        let settings = AppSettings.shared
        let old = settings[keyPath: path]
        restore.append { settings[keyPath: path] = old }
        settings[keyPath: path] = value
    }

    var received: [Substring] {
        ((try? String(contentsOf: folder.appendingPathComponent("received"), encoding: .utf8)) ?? "").split(separator: "\n")
    }
    /// Lets the first model call finish.
    func release() { FileManager.default.createFile(atPath: folder.appendingPathComponent("go").path, contents: nil) }

    func finish() {
        restore.reversed().forEach { $0() }
        try? FileManager.default.removeItem(at: folder)
    }

    private static let source = #"""
    #!/usr/bin/env python3
    import json, os, sys, time

    here = os.path.dirname(os.path.abspath(__file__))

    def emit(**event):
        print(json.dumps(dict(event, session_id='s1')), flush=True)

    def read():
        while True:
            line = sys.stdin.readline()
            if not line:
                sys.exit(0)
            message = json.loads(line)
            if message.get('type') == 'user':
                with open(os.path.join(here, 'received'), 'a') as f:
                    f.write(json.dumps(message['message']['content']) + '\n')
                return message.get('uuid')

    def life(uuid, state):
        if uuid:
            emit(type='command_lifecycle', command_uuid=uuid, state=state)

    def answer(number, text):
        usage = {'input_tokens': 2, 'output_tokens': 5}
        emit(type='stream_event', event={'type': 'content_block_start', 'content_block': {'type': 'text'}})
        emit(type='stream_event', event={'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': text}})
        emit(type='assistant', message={'id': 'm-%d' % number, 'content': [{'type': 'text', 'text': text}], 'usage': usage})
        emit(type='result', subtype='success', is_error=False, result=text, num_turns=1, total_cost_usd=0.01 * number, usage=usage)

    first = read()
    life(first, 'queued')
    life(first, 'started')
    emit(type='system', subtype='init', model='claude-opus-5-5')
    second = read()
    life(second, 'queued')
    while not os.path.exists(os.path.join(here, 'go')):
        time.sleep(0.01)
    answer(1, 'First answer.')
    life(first, 'completed')
    time.sleep(0.3)
    life(second, 'started')
    emit(type='system', subtype='init', model='claude-opus-5-5')
    answer(2, 'Applied the note.')
    life(second, 'completed')
    read()
    """#
}
