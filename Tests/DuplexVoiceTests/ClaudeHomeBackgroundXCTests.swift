import Foundation
import XCTest
@testable import Cantrip

/// Attended Home on Claude: background the conversation already holds goes once, a changed item always
/// goes, and everything goes again whenever the conversation may no longer hold it. The real Home
/// session and Claude backend against a scripted CLI, reading what the CLI received.
@MainActor
final class ClaudeHomeBackgroundXCTests: XCTestCase {
    private var claude: ScriptedClaude!
    private var home: ChatSession!
    private var tasks: [CantripHomeTask] = []
    private var policy: (() -> AgentPolicyDocument)?
    private let note = "MEMORY-NOTE-7"

    private func start(_ turns: [ScriptedClaude.Turn]) throws {
        _ = try XCTUnwrap(CantripPaths.xctestHomeDirectory, "Never use the running host's storage")
        claude = try ScriptedClaude(turns)
        let vault = claude.folder.appendingPathComponent("vault")
        try FileManager.default.createDirectory(at: vault.appendingPathComponent("sessions"), withIntermediateDirectories: true)
        for (name, count) in [("MEMORY.md", 25), ("USER.md", 15)] {
            let lines = (1...count).map { "- MEMORY-NOTE-\($0): a saved working convention for the example project, number \($0)" }
            try "# \(name)\n\(lines.joined(separator: "\n"))\n".write(to: vault.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        claude.set(\.memoryPath, vault.path)
        claude.set(\.memoryEnabled, true)
        claude.set(\.cantripHomeEnabled, true)
        policy = PrivacyGate.shared.policy
        PrivacyGate.shared.policy = {
            var document = AgentPolicyDocument()
            document.privacyGate.enabled = false
            return document
        }
        let daily = CantripHomeSchedule(kind: .weekdays, summary: "Daily at 8:00 AM", timeZone: "America/Los_Angeles",
                                        startAt: nil, weekdays: [1, 2, 3, 4, 5, 6, 7], times: [.init(hour: 8, minute: 0)])
        tasks = try (1...20).map {
            try CantripHomeStore.shared.create(.init(id: nil, title: "Example chore \($0)", prompt: "Do example chore \($0).", schedule: daily))
        }
        TabDefaults.removeAll(for: ChatSession.cantripHomeID)
        home = ChatSession(id: ChatSession.cantripHomeID)
        home.messages = []
    }

    override func tearDown() async throws {
        home?.cancel()
        home?.resetBackendConversations()
        home = nil
        for task in tasks { try? CantripHomeStore.shared.delete(id: task.id) }
        tasks = []
        if let policy { PrivacyGate.shared.policy = policy }
        claude?.finish()
        claude = nil
    }

    /// Sends one message and returns what Claude received for it.
    @discardableResult
    private func ask(_ text: String, line: UInt = #line) async throws -> String {
        home.send(text)
        let deadline = Date().addingTimeInterval(30)
        while !home.isStreaming, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        while home.isStreaming, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(home.isStreaming, line: line)
        XCTAssertNil(home.messages.last { $0.role == .error }?.text, line: line)
        return try XCTUnwrap(claude.messages.last?.text, line: line)
    }

    private func rename(_ index: Int, _ title: String) throws {
        _ = try CantripHomeStore.shared.update(id: tasks[index].id, update: .init(title: title, prompt: nil, enabled: nil))
    }

    private func missing(_ text: String) -> [String] {
        ([note + ":"] + CantripHomeStore.shared.tasks.map(\.title)).filter { !text.contains($0) }
    }

    private func assertFull(_ text: String, _ why: String, line: UInt = #line) {
        XCTAssertEqual(missing(text), [], why, line: line)
        XCTAssertFalse(text.contains("unchanged since"), why, line: line)
    }

    private func assertTrimmed(_ text: String, _ why: String, line: UInt = #line) {
        XCTAssertFalse(text.contains(note + ":"), why, line: line)
        XCTAssertFalse(text.contains("Example chore 12"), why, line: line)
        XCTAssertTrue(text.contains("unchanged since"), why, line: line)
    }

    func testUnchangedBackgroundGoesOnceAndAChangedTaskStillGoes() async throws {
        try start([.init()])
        let first = try await ask("Good morning")
        assertFull(first, "the first message")
        try rename(4, "Renamed chore five")
        let second = try await ask("Thanks, what else")
        print("[measured] Home on Claude, message 1: \(first.count) characters; message 2 with one task changed: \(second.count)")
        assertTrimmed(second, "the second message")
        XCTAssertTrue(second.contains("Renamed chore five"), "a changed item always goes")
        XCTAssertTrue(second.contains("Thanks, what else"))
        XCTAssertLessThan(second.count, first.count / 2)
        let third = try await ask("And now")
        XCTAssertFalse(third.contains("Renamed chore five"), "it is in the conversation now")
        XCTAssertEqual(Set(claude.messages.map(\.session)), ["session-1"])
    }

    func testCompactionBringsTheFullBackgroundBack() async throws {
        try start([.init(), .init(compacts: true), .init(), .init()])
        let first = try await ask("Good morning")
        let second = try await ask("Thanks, what else")
        assertTrimmed(second, "sent before Claude compacted")
        // Claude compacted in the turn whose message said "unchanged": it gets that message back whole.
        let parts = try XCTUnwrap(claude.restored.last)
        let restored = parts.replacingOccurrences(
            of: #"\[Cantrip\] The conversation was compacted\.[^\n]*\n"#, with: "", options: .regularExpression)
        assertFull(restored, "given back in the compacted turn")
        XCTAssertTrue(restored.contains("Thanks, what else"))
        let third = try await ask("And now")
        assertFull(third, "the message after a compaction")
        let fourth = try await ask("One more")
        assertTrimmed(fourth, "the conversation holds it again")
        print("[measured] compaction: \(first.count), \(second.count) (then \(restored.count) given back), \(third.count), \(fourth.count) characters")
    }

    func testANewSessionGetsTheFullBackground() async throws {
        try start([.init(), .init(), .init(sessionGone: true), .init(), .init(clears: true), .init(), .init(), .init()])
        try await ask("Good morning")
        assertTrimmed(try await ask("Second"), "same session")
        // The process is gone and Claude no longer has the session it is asked to resume.
        home.claudeCode.terminateProcessForShutdown()
        let fresh = try await ask("Third")
        assertFull(fresh, "a new session after a failed resume")
        XCTAssertEqual(claude.messages.last?.session, "session-2")
        assertFull(try await ask("Fourth"), "the first copy is in no doubt only once the new session reported itself")
        try await ask("Fifth") // this one replaces the session, as /clear does
        assertFull(try await ask("Sixth"), "a session replaced in the same process")
        assertTrimmed(try await ask("Seventh"), "same session")
        home.resetBackendConversations()
        assertFull(try await ask("Eighth"), "after a reset")
    }

    /// The CLI quits over the missing session before it has read the message, so writing it fails: only the retry counts.
    /// Longer than a pipe holds, the message can never be written in time.
    func testAMessageTheOldSessionNeverReadIsSentOnceInTheNewOne() async throws {
        try start([.init(), .init(sessionGone: true), .init()])
        try await ask("Good morning")
        home.claudeCode.terminateProcessForShutdown()
        let long = String(repeating: "long words ", count: 20_000)
        let sent = try await ask(long)
        XCTAssertTrue(sent.contains(long.trimmingCharacters(in: .whitespaces)))
        XCTAssertEqual(claude.messages.map(\.session), ["session-1", "session-2"])
        XCTAssertEqual(home.messages.filter { $0.role == .assistant && !$0.text.isEmpty }.count, 2, "each message has its answer")
    }

    /// Stopping an idle process keeps its session, so a resumed one still holds the background.
    func testAResumedSessionStillHoldsTheBackground() async throws {
        try start([.init()])
        try await ask("Good morning")
        home.claudeCode.terminateProcessForShutdown()
        assertTrimmed(try await ask("Second"), "resumed")
        XCTAssertEqual(claude.starts, 2)
        XCTAssertEqual(Set(claude.messages.map(\.session)), ["session-1"])
    }

    func testAModelOrPrivateModeChangeSendsTheFullBackground() async throws {
        try start([.init()])
        try await ask("Good morning")
        assertTrimmed(try await ask("Second"), "same model")
        claude.set(\.claudeModel, "another-model")
        home.claudeCode.modelOverride = "another-model"
        assertFull(try await ask("Third"), "another model")
        assertTrimmed(try await ask("Fourth"), "same model again")
        home.isPrivate = true
        let hidden = try await ask("Fifth")
        XCTAssertFalse(hidden.contains("unchanged since"), "a private message refers to nothing earlier")
        home.isPrivate = false
        assertFull(try await ask("Sixth"), "after private mode")
    }

    /// Only backends whose session and compaction reports are proven refer back to an earlier copy.
    func testOtherBackendsStillGetEverything() throws {
        try start([.init()])
        let data = "Open project tabs (data):\n" + (1...40).map { "- Example tab \($0)" }.joined(separator: "\n")
        let user = "What is next?"
        let input = BackendRequest(prompt: HomeRepeatedData.dataMarker + ")\n" + data + "\n\n" + user, userMessage: user, previousTurns: [])
        func second(_ route: AdaptivePrompt.Route) -> String {
            home.homeRepeated = HomeRepeatedData()
            home.homeRepeatRoute = nil
            home.homeRepeated.observe(session: "one")
            _ = home.preparedDispatch(input, route: route, materials: .init(), repeatSections: [HomeRepeatedData.tabs(data)])
            return home.preparedDispatch(input, route: route, materials: .init(), repeatSections: [HomeRepeatedData.tabs(data)]).prompt
        }
        for kind in BackendKind.allCases {
            let sent = second(.init(backend: kind, model: "m"))
            XCTAssertEqual(sent.contains("Example tab 40"), ![.copilot, .claudeCode].contains(kind), kind.rawValue)
        }
        XCTAssertTrue(second(.init(backend: .claudeCode, model: "m", restricted: true)).contains("Example tab 40"))
    }

    func testTheBackgroundGivenBackFitsTheHooksLimit() {
        func body(_ parts: [String]) -> String { parts.map { $0.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? "" }.joined() }
        let message = (1...900).map { "- line \($0) of an example message, with an emoji 👩‍👩‍👧‍👦" }.joined(separator: "\n")
        let parts = ClaudeCodeBackend.homeBackgroundParts(message)
        XCTAssertEqual(body(parts), message)
        XCTAssertTrue(parts.allSatisfy { $0.utf16.count <= ClaudeCodeBackend.homeBackgroundPartLimit })
        let unbroken = String(repeating: "👩‍👩‍👧‍👦", count: 3_000)
        XCTAssertEqual(body(ClaudeCodeBackend.homeBackgroundParts(unbroken)), unbroken)
        let huge = ClaudeCodeBackend.homeBackgroundParts(String(repeating: message + "\n", count: 10))
        XCTAssertEqual(huge.count, ClaudeCodeBackend.homeBackgroundHookIDs.count)
        XCTAssertTrue(huge.last?.contains("The rest didn't fit") == true)
        XCTAssertTrue(huge.allSatisfy { $0.utf16.count <= 10_000 })
    }
}
