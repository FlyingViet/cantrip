import Foundation
import XCTest
@testable import Cantrip

/// Context checkpoints (`ContextCheckpoint`): a long turn in a project tab is cut into segments,
/// each starting in a new backend session from the checkpoint the agent wrote. The turn tests
/// drive the real `ChatSession` with a backend whose context is computed from what it was
/// actually sent, so a smaller context after the switch is a result, not a constant.
final class ContextCheckpointXCTests: XCTestCase {
    private typealias Policy = ContextCheckpointPolicy

    /// A scripted agent: every step is one model call and one tool call. Its context is its system
    /// prompt, every message this session received and every tool result this session produced.
    final class LongTurnBackend: Backend {
        static let systemTokens = 20_000
        static let resultTokens = 4_000
        static let goodCheckpoint = """
        Stopping here for the checkpoint.

        ```cantrip-checkpoint
        Goal: run every step of the sweep and report the totals; never restart the host
        State: steps so far are done and verified; the results table is half filled
        Open waits: wait "Nightly sweep finishes" is still running; read its log when it ends
        Next steps: run the next step, then fill the rest of the table and report
        Evidence: every step so far printed ok; partial totals are in results.txt
        Workspace: branch feature/sweep in the tab's folder, results.txt uncommitted
        Unresolved: step 7 was slower than the others and needs a second look
        ```
        """

        let totalSteps: Int
        var stepsDone = 0
        var supportsCheckpoints = true
        var backgroundWork = false
        /// What the agent answers to each checkpoint request, in order; the good one after that.
        var checkpointReplies: [String] = []
        /// Finish the task when asked for a checkpoint.
        var finishesInstead = false
        /// Write the checkpoint when asked, then carry on with the task in the same turn.
        var carriesOnAfterCheckpoint = false
        /// Start no step after this one until a checkpoint request has arrived. The host looks up the tab's
        /// leases before it asks, and on a slow machine an agent that never waits is done by then.
        var holdsForRequestAfterStep: Int?
        /// Start no step while this holds: steps here take 2 ms, and Cantrip asks only as a step starts,
        /// so a message still being saved through all of them would leave none to ask at.
        var holdsWhile: (() -> Bool)?
        var onStep: ((Int) -> Void)?
        var onRequest: (() -> Void)?

        /// Per session: the prompts it was sent, and the context of each of its model calls.
        private(set) var sessionPrompts: [[String]] = []
        /// The earlier turns each new session was given.
        private(set) var carriedTurns: [[ConversationTurn]] = []
        private(set) var sessionContexts: [[Int]] = []
        private(set) var notes: [String] = []
        private(set) var resets = 0
        private var sink: ((BackendEvent) -> Void)?
        private var needsSession = true
        private var characters = 0
        private var results = 0
        private var turnInput = 0
        private var turnCalls = 0
        private var asked = false
        private var generation = 0

        init(totalSteps: Int) { self.totalSteps = totalSteps }

        var supportsMidTurnInjection: Bool { sink != nil }
        var canSteerTurns: Bool { true }
        var supportsContextCheckpoints: Bool { supportsCheckpoints }
        var hasLiveBackgroundWork: Bool { backgroundWork }
        var requests: [String] { notes.filter { $0.contains("```cantrip-checkpoint") } }

        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            if needsSession {
                needsSession = false
                sessionPrompts.append([])
                sessionContexts.append([])
                carriedTurns.append(request.previousTurns)
                characters = 0
                results = 0
            }
            sessionPrompts[sessionPrompts.count - 1].append(request.prompt)
            characters += request.prompt.count
            if request.prompt.contains("your checkpoint is missing") { asked = true }
            sink = onEvent
            turnInput = 0
            turnCalls = 0
            generation += 1
            step(generation)
        }

        func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) {
            guard sink != nil else { return completion(.notSent) }
            notes.append(text)
            characters += text.count
            if text.contains("```cantrip-checkpoint") {
                asked = true
                onRequest?()
            }
            completion(.accepted(messageID: nil))
        }

        func cancel() {
            sink = nil
            generation += 1
        }

        func reset() {
            cancel()
            resets += 1
            needsSession = true
            asked = false
        }

        private func step(_ run: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [self] in
                guard run == generation, let sink else { return }
                if let hold = holdsForRequestAfterStep, stepsDone >= hold, requests.isEmpty { return step(run) }
                if holdsWhile?() == true { return step(run) }
                let context = Self.systemTokens + PromptUsage.estimatedTokens(characters: characters) + results
                sessionContexts[sessionContexts.count - 1].append(context)
                turnInput += context
                turnCalls += 1
                sink(.context(BackendContextUsage(
                    tokens: context,
                    invocation: BackendCallUsage(input: context, cached: max(0, context - 2_000), subagent: false))))
                if asked, carriesOnAfterCheckpoint {
                    asked = false
                    let text = Self.goodCheckpoint + "\n\nOne more step fits, so I'll carry on.\n\n"
                    characters += text.count
                    sink(.textDelta(text))
                } else if asked {
                    asked = false
                    if finishesInstead { return finish("Everything is done.\n\nSummary: finished early.") }
                    let reply = checkpointReplies.isEmpty ? Self.goodCheckpoint : checkpointReplies.removeFirst()
                    return finish(reply)
                }
                guard stepsDone < totalSteps else { return finish("All \(totalSteps) steps ran.\n\nSummary: sweep finished.") }
                stepsDone += 1
                let number = stepsDone
                let id = "step-\(number)"
                sink(.activity(ToolActivity(id: id, title: "Step \(number)", toolName: "Bash", state: .running,
                                            input: "run step \(number)", output: nil, fileChanges: [])))
                onStep?(number)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [self] in
                    guard run == generation, let sink = self.sink else { return }
                    sink(.activity(ToolActivity(id: id, title: "Step \(number)", toolName: "Bash", state: .succeeded,
                                                input: "run step \(number)", output: "ok", fileChanges: [])))
                    results += Self.resultTokens
                    step(run)
                }
            }
        }

        private func finish(_ text: String) {
            guard let sink else { return }
            self.sink = nil
            characters += text.count
            sink(.textDelta(text))
            sink(.usage(BackendUsage(backend: "Claude Code", costUSD: 0, inputTokens: turnInput, outputTokens: 400,
                                     cachedInputTokens: max(0, turnInput - 2_000 * turnCalls), modelCalls: turnCalls,
                                     reportsCached: true)))
            sink(.done)
        }
    }

    private static let outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment["CANTRIP_VERIFY_TRACE_DIR"] ?? ""
        let url = env.isEmpty
            ? FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-verify-traces-\(getpid())")
            : URL(fileURLWithPath: env)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
    /// What the gate's reference checks (`Verification/reference/context_checkpoints.py`).
    private static var recording: [String: Any] = [:]

    private var directory: URL!
    private var saved: (backend: BackendKind, memory: Bool, screen: Bool, voice: Bool)!

    private static let policyKeys = [Policy.Key.enabled, Policy.Key.contextTokens, Policy.Key.minToolCalls, Policy.Key.toolCalls,
                                     Policy.Key.inputTokens, Policy.Key.wallMinutes, Policy.Key.floorTokens]

    @MainActor
    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-context-checkpoint-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let settings = AppSettings.shared
        saved = (settings.backend, settings.memoryEnabled, settings.attachScreen, settings.voiceMode)
        settings.backend = .copilot
        (settings.memoryEnabled, settings.attachScreen, settings.voiceMode) = (false, false, false)
        // A small ceiling, so a synthetic turn of a few dozen steps passes it several times.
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
        Self.policyKeys.forEach { CantripPaths.defaults.removeObject(forKey: $0) }
        for lease in ResourceLeaseManager.shared.activeLeases() { _ = ResourceLeaseManager.shared.release(id: lease.id) }
        try? FileManager.default.removeItem(at: directory)
    }

    override class func tearDown() {
        if !recording.isEmpty, let data = try? JSONSerialization.data(withJSONObject: recording, options: [.sortedKeys]) {
            try? data.write(to: outputDirectory.appendingPathComponent("context_checkpoints.json"), options: .atomic)
        }
        super.tearDown()
    }

    private func waitUntil(timeout: TimeInterval = 30, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    @MainActor
    private func makeTab(_ backend: LongTurnBackend) -> ChatSession {
        let tab = ChatSession(copilotBackend: backend)
        tab.workdir = directory.path
        return tab
    }

    @MainActor
    private func run(_ tab: ChatSession, _ request: String) async throws {
        tab.send(request)
        try await waitUntil { tab.isStreaming }
        try await waitUntil { !tab.isStreaming }
    }

    private func captureStandardOutput(_ body: () throws -> Void) rethrows -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-stdout-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        fflush(stdout)
        let original = dup(STDOUT_FILENO)
        let target = open(file.path, O_WRONLY | O_TRUNC)
        dup2(target, STDOUT_FILENO)
        close(target)
        defer {
            fflush(stdout)
            dup2(original, STDOUT_FILENO)
            close(original)
        }
        try body()
        fflush(stdout)
        return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    // MARK: - The rule

    /// When a segment is due, over a grid of segments and three policies; recorded for the gate.
    func testASegmentIsDueByItsContextAndOnlyOnceItIsLong() {
        let standard = Policy()
        XCTAssertEqual(standard.contextTokens, 180_000)
        XCTAssertEqual(standard.minToolCalls, 25)
        XCTAssertEqual(standard.toolCalls, 150)
        XCTAssertEqual(standard.inputTokens, 40_000_000)
        XCTAssertEqual(standard.wallSeconds, 3_600)
        func segment(_ tools: Int, _ context: Int?, input: Int = 0, wall: TimeInterval = 0) -> Policy.Segment {
            .init(toolCalls: tools, inputTokens: input, contextTokens: context, wallSeconds: wall)
        }
        XCTAssertNil(standard.due(segment(24, 360_000)), "a short turn on a large context is left alone")
        XCTAssertEqual(standard.due(segment(25, 180_000)), .context)
        XCTAssertNil(standard.due(segment(25, 179_999)))
        XCTAssertNil(standard.due(segment(400, nil)), "no context reported: nothing to go by")
        XCTAssertEqual(standard.due(segment(150, 100_000)), .toolCalls)
        XCTAssertNil(standard.due(segment(150, 99_999)), "the backstops need a context worth replacing")
        XCTAssertEqual(standard.due(segment(60, 120_000, input: 40_000_000)), .inputTokens)
        XCTAssertEqual(standard.due(segment(60, 120_000, wall: 3_600)), .wallTime)
        XCTAssertNil(standard.due(segment(60, 120_000, input: 39_999_999, wall: 3_599)))
        var off = standard
        off.enabled = false
        XCTAssertNil(off.due(segment(500, 900_000, input: 900_000_000, wall: 90_000)))

        var tight = standard
        (tight.contextTokens, tight.minToolCalls, tight.floorTokens) = (60_000, 8, 30_000)
        var rows: [[String: Any]] = []
        for (name, policy) in [("standard", standard), ("tight", tight), ("off", off)] {
            for tools in [0, 7, 8, 24, 25, 26, 149, 150, 151, 400] {
                for context in [nil, 20_000, 30_000, 59_999, 60_000, 99_999, 100_000, 179_999, 180_000, 365_000] as [Int?] {
                    for input in [0, 39_999_999, 40_000_000] {
                        for wall in [0.0, 3_599, 3_600] {
                            var row: [String: Any] = [
                                "policy": name, "toolCalls": tools, "inputTokens": input, "wallSeconds": wall,
                                "enabled": policy.enabled, "contextCeiling": policy.contextTokens, "minToolCalls": policy.minToolCalls,
                                "maxToolCalls": policy.toolCalls, "maxInputTokens": policy.inputTokens,
                                "maxWallSeconds": policy.wallSeconds, "floorTokens": policy.floorTokens,
                                "reason": policy.due(segment(tools, context, input: input, wall: wall))?.rawValue ?? "none",
                            ]
                            if let context { row["contextTokens"] = context }
                            rows.append(row)
                        }
                    }
                }
            }
        }
        XCTAssertEqual(rows.count, 2_700)
        Self.recording["decisions"] = rows
    }

    func testSavedThresholdsAreReadAndOutOfRangeOnesIgnored() {
        let name = "cantrip-context-checkpoint-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertEqual(Policy.standard(defaults), Policy())
        defaults.set(false, forKey: Policy.Key.enabled)
        defaults.set(120_000, forKey: Policy.Key.contextTokens)
        defaults.set(25, forKey: Policy.Key.minToolCalls)
        defaults.set(90, forKey: Policy.Key.toolCalls)
        defaults.set(10_000_000, forKey: Policy.Key.inputTokens)
        defaults.set(30, forKey: Policy.Key.wallMinutes)
        defaults.set(50_000, forKey: Policy.Key.floorTokens)
        XCTAssertEqual(Policy.standard(defaults),
                       Policy(enabled: false, contextTokens: 120_000, minToolCalls: 25, toolCalls: 90, inputTokens: 10_000_000,
                              wallSeconds: 1_800, floorTokens: 50_000))
        defaults.set(5, forKey: Policy.Key.contextTokens)
        defaults.set(0, forKey: Policy.Key.minToolCalls)
        XCTAssertEqual(Policy.standard(defaults).contextTokens, 180_000)
        XCTAssertEqual(Policy.standard(defaults).minToolCalls, 25)
    }

    func testACheckpointIsReadFromTheReplyAndNeedsItsFourParts() throws {
        guard case .valid(let block) = ContextCheckpoint.parse(LongTurnBackend.goodCheckpoint) else {
            return XCTFail("the checkpoint should parse")
        }
        XCTAssertEqual(block.sections["Goal"], "run every step of the sweep and report the totals; never restart the host")
        XCTAssertEqual(block.sections["Unresolved"], "step 7 was slower than the others and needs a second look")
        XCTAssertEqual(Set(block.sections.keys), Set(ContextCheckpoint.sections))
        XCTAssertFalse(block.text.contains("```"))

        XCTAssertEqual(ContextCheckpoint.parse("All done.\n\nSummary: finished."), .none)
        XCTAssertEqual(ContextCheckpoint.parse("```swift\nlet goal = 1\n```"), .none)
        let partial = "```cantrip-checkpoint\nGoal: finish the sweep\nState:\nEvidence: logs\n```"
        XCTAssertEqual(ContextCheckpoint.parse(partial), .incomplete(missing: ["State", "Open waits", "Next steps"]))
        // The newest block counts, and a part may run over several lines.
        let two = partial + "\n\nAgain:\n```cantrip-checkpoint\nGoal: finish\nState: half\n  and verified\nOpen waits: none\nNext steps: 1. run\n2. report\n```"
        guard case .valid(let second) = ContextCheckpoint.parse(two) else { return XCTFail("the second block is complete") }
        XCTAssertEqual(second.sections["State"], "half\n  and verified")
        XCTAssertEqual(second.sections["Next steps"], "1. run\n2. report")

        let note = ContextCheckpoint.requestNote(.context)
        for part in ContextCheckpoint.sections { XCTAssertTrue(note.contains("\(part): "), part) }
        XCTAssertTrue(note.contains("If the whole task is already finished, ignore this note"))

        let long = String(repeating: "x", count: 100_000)
        let prompt = ContextCheckpoint.continuationPrompt(
            original: long, checkpoint: block,
            facts: .init(workdir: "/work/tree", branch: "feature/sweep", waits: ["\"Nightly\" (wait 1234)"],
                         leases: [], childTabs: ["\"Docs\" (abcd, working, branch child/docs)"], queuedMessages: 2,
                         userNotes: ["also keep the logs"]),
            segment: 1)
        XCTAssertLessThan(prompt.count, ContextCheckpoint.originalLimit + 6_000)
        for expected in ["part 2 of the same turn", "Folder: /work/tree (git branch feature/sweep)", "\"Nightly\" (wait 1234)",
                         "Leases this tab holds: none", "child/docs", "Messages queued behind this turn: 2",
                         "also keep the logs", "characters left out by Cantrip"] {
            XCTAssertTrue(prompt.contains(expected), expected)
        }
    }

    // MARK: - A long turn

    /// The tab's earlier turns: the first session gets them as before; a continued one gets only the
    /// last, because its checkpoint carries the rest and every step would send them again.
    @MainActor
    func testAContinuedSessionCarriesOnlyTheTabsLastTurn() async throws {
        let backend = LongTurnBackend(totalSteps: 45)
        let tab = makeTab(backend)
        defer { tab.cancel() }
        for turn in 1...4 { tab.appendLocalExchange(prompt: "Earlier question \(turn)", reply: "Earlier answer \(turn)") }
        let known = tab.completedConversationTurns().count
        XCTAssertGreaterThanOrEqual(known, 4)
        try await run(tab, "Run all 45 steps of the sweep.")
        XCTAssertGreaterThanOrEqual(backend.carriedTurns.count, 2)
        XCTAssertEqual(backend.carriedTurns.first?.count, known)
        for carried in backend.carriedTurns.dropFirst() {
            XCTAssertEqual(carried.map(\.user), ["Earlier question 4"])
        }
    }

    /// The turn the handoff asked for: one request, 45 steps, a context ceiling passed several
    /// times. It ends as one run in several segments, each new one starting from the checkpoint.
    @MainActor
    func testALongTurnContinuesInAFreshContextFromItsCheckpoint() async throws {
        _ = try ProcessRunner.run("/usr/bin/git", ["-C", directory.path, "init", "-b", "feature/sweep"], timeout: 15)
        let backend = LongTurnBackend(totalSteps: 45)
        let tab = makeTab(backend)
        defer { tab.cancel() }
        let upcoming = HomeUpcoming()
        upcoming.store = UpcomingStore(url: directory.appendingPathComponent("upcoming.json"))
        tab.upcoming = upcoming
        var wait = RegisteredWait(title: "Nightly sweep finishes", pid: getpid(),
                                  processStart: try XCTUnwrap(HomeUpcoming.processStart(getpid())))
        wait.tabID = tab.id
        wait.until = Date().addingTimeInterval(86_400)
        _ = try upcoming.addWait(wait)

        let request = "Run all 45 steps of the sweep and report the totals. Do not restart the host."
        try await run(tab, request)

        // One run, one reply, every step done once.
        XCTAssertEqual(backend.stepsDone, 45)
        XCTAssertEqual(tab.messages.filter { $0.role == .user }.count, 1)
        XCTAssertEqual(tab.messages.filter { $0.role == .assistant }.count, 1)
        let reply = try XCTUnwrap(tab.messages.last { $0.role == .assistant })
        XCTAssertTrue(reply.text.hasSuffix("Summary: sweep finished."))
        let steps = reply.activities.filter { $0.toolName == "Bash" }
        XCTAssertEqual(steps.map(\.id), (1...45).map { "step-\($0)" })

        // At least two segments, each in its own backend session.
        let sessions = backend.sessionPrompts.count
        XCTAssertGreaterThanOrEqual(sessions, 2)
        XCTAssertEqual(backend.resets, sessions - 1)
        XCTAssertEqual(backend.requests.count, sessions - 1, "one request per checkpoint")
        let markers = reply.activities.filter { $0.toolName == ContextCheckpoint.toolName }
        XCTAssertEqual(markers.map(\.title), (1..<sessions).map { "Checkpoint \($0): continued in a fresh context" })
        XCTAssertTrue(markers.allSatisfy { $0.output?.contains("Next steps: run the next step") == true })

        // The continuation's first prompt holds the checkpoint, what Cantrip knows and the request.
        let opening = backend.sessionPrompts.first?.first ?? ""
        XCTAssertTrue(opening.contains(request))
        XCTAssertFalse(opening.contains("cantrip-checkpoint"))
        for (index, prompts) in backend.sessionPrompts.enumerated().dropFirst() {
            let first = prompts.first ?? ""
            for expected in [
                "part \(index + 1) of the same turn",
                "Goal: run every step of the sweep and report the totals; never restart the host",
                "State: steps so far are done and verified",
                "Open waits: wait \"Nightly sweep finishes\" is still running",
                "Next steps: run the next step",
                "Workspace: branch feature/sweep",
                "Unresolved: step 7 was slower",
                "- Open waits: \"Nightly sweep finishes\" (wait \(wait.id.uuidString.prefix(8))",
                "- Leases this tab holds: none",
                "(git branch feature/sweep)",
                "The original request, as it was sent:",
                request,
            ] {
                XCTAssertTrue(first.contains(expected), "session \(index) lacks: \(expected)")
            }
        }

        // Each new segment starts far below the context the one before it ended on.
        var contextRows: [[String: Any]] = []
        for index in 1..<sessions {
            let before = try XCTUnwrap(backend.sessionContexts[index - 1].last)
            let after = try XCTUnwrap(backend.sessionContexts[index].first)
            XCTAssertGreaterThanOrEqual(before, 60_000)
            XCTAssertLessThan(after, before / 2, "segment \(index) starts at \(after) after \(before)")
            contextRows.append(["segment": index, "contextBefore": before, "firstContext": after])
        }

        // Turn telemetry: one turn, with its checkpoints and segments, as `cantrip telemetry turns --json` prints it.
        let json = try captureStandardOutput { XCTAssertEqual(try CantripCLI.telemetry(["turns", "--days", "1", "--json"]), 0) }
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        let row = try XCTUnwrap(rows.last { ($0["toolCallCount"] as? Int) == 45 })
        let profile = try XCTUnwrap(row["profile"] as? [String: Any])
        let segments = try XCTUnwrap(profile["segments"] as? [[String: Any]])
        XCTAssertEqual(profile["checkpoints"] as? Int, sessions - 1)
        XCTAssertEqual(segments.count, sessions)
        XCTAssertEqual(segments.map { $0["index"] as? Int }, Array(0..<sessions))
        XCTAssertEqual(segments.compactMap { $0["toolCalls"] as? Int }.reduce(0, +), 45)
        XCTAssertEqual(segments.dropLast().map { $0["endedBy"] as? String }, Array(repeating: "context", count: sessions - 1))
        XCTAssertNil(segments.last?["endedBy"])
        XCTAssertEqual(row["succeeded"] as? Bool, true)
        XCTAssertEqual(row["tabKind"] as? String, "project")
        let total = backend.sessionContexts.joined().reduce(0, +)
        XCTAssertEqual(row["inputTokens"] as? Int, total)
        XCTAssertEqual(segments.compactMap { $0["inputTokens"] as? Int }.reduce(0, +), total)
        for (index, segment) in segments.enumerated() {
            let contexts = backend.sessionContexts.indices.contains(index) ? backend.sessionContexts[index] : []
            XCTAssertEqual(segment["firstContextTokens"] as? Int, contexts.first)
            XCTAssertEqual(segment["peakContextTokens"] as? Int, contexts.max())
        }
        let stored = HarnessTelemetryStore.shared.loadRecords(since: Date().addingTimeInterval(-600)).last { $0.toolCallCount == 45 }
        XCTAssertEqual(stored?.measurements["checkpoints"], sessions - 1)
        XCTAssertEqual(stored?.measurements["segments"], sessions)

        // The same 45 steps on one context, for comparison: what the turn cost before.
        let single = (0...45).map { LongTurnBackend.systemTokens + $0 * LongTurnBackend.resultTokens }.reduce(0, +)
        XCTAssertLessThan(total, single * 6 / 10)

        print("[context-checkpoint] turn: 45 tool calls, \(sessions) segments, \(sessions - 1) checkpoints, "
            + "\(total) input tokens (one context for the whole turn: at least \(single))")
        for (index, contexts) in backend.sessionContexts.enumerated() {
            print("[context-checkpoint] segment \(index): \(contexts.count) model calls, context "
                + "\(contexts.first ?? 0) -> \(contexts.max() ?? 0) tokens")
        }
        let continued = backend.sessionPrompts.dropFirst().first?.first ?? ""
        print("[context-checkpoint] continuation first prompt (segment 1, \(continued.count) characters):\n" + continued)
        print("[context-checkpoint] cantrip telemetry turns --json (this run's row):")
        print(String(decoding: try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .prettyPrinted]), as: UTF8.self))
        if let export = ProcessInfo.processInfo.environment["CANTRIP_CHECKPOINT_EVIDENCE_HOME"], !export.isEmpty {
            // The test's own telemetry file and key, for the built `cantrip` to read back.
            let target = URL(fileURLWithPath: export).appendingPathComponent(".cache/Cantrip", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            for name in ["harness-telemetry.jsonl", "telemetry-hmac.key"] {
                try? FileManager.default.removeItem(at: target.appendingPathComponent(name))
                try FileManager.default.copyItem(at: CantripPaths.cache(name), to: target.appendingPathComponent(name))
            }
        }

        Self.recording["turn"] = [
            "toolCalls": 45,
            "contextCeiling": 60_000,
            "minToolCalls": 8,
            "sessions": sessions,
            "segments": segments,
            "switches": contextRows,
            "continuations": backend.sessionPrompts.dropFirst().map { prompts -> [String: Any] in
                let first = prompts.first ?? ""
                return ["holdsGoal": first.contains("Goal: run every step"), "holdsOpenWaits": first.contains("Open waits: wait \"Nightly"),
                        "holdsNextSteps": first.contains("Next steps: run the next step"),
                        "holdsRegisteredWait": first.contains("- Open waits: \"Nightly sweep finishes\""),
                        "holdsRequest": first.contains(request), "holdsUnresolved": first.contains("Unresolved: step 7")]
            },
            "inputTokens": total,
            "singleContextInputTokens": single,
        ] as [String: Any]
    }

    /// A lease the tab holds puts the checkpoint off; once it is released the turn is checkpointed.
    @MainActor
    func testNoCheckpointWhileTheTabHoldsALease() async throws {
        let backend = LongTurnBackend(totalSteps: 70)
        let tab = makeTab(backend)
        defer { tab.cancel() }
        guard case .acquired(let lease) = ResourceLeaseManager.shared.acquire(
            resource: "bench-rig", ownerLabel: "sweep", capacity: 1, ttlSeconds: 600, ownerTabID: tab.id) else {
            return XCTFail("the lease should be granted")
        }
        // Steps don't wait for the host, which looks up the leases first: on a busy Mac the last 30 were done by then.
        backend.holdsForRequestAfterStep = 60
        var requestsWhileHeld = -1
        var contextWhileHeld = 0
        backend.onStep = { step in
            guard step == 40 else { return }
            requestsWhileHeld = backend.requests.count
            contextWhileHeld = backend.sessionContexts[0].last ?? 0
            _ = ResourceLeaseManager.shared.release(id: lease.id)
        }
        try await run(tab, "Run all 70 steps while holding the rig.")

        XCTAssertEqual(requestsWhileHeld, 0, "nothing was asked while the lease was held")
        XCTAssertGreaterThan(contextWhileHeld, 150_000, "though the context was far past the ceiling")
        XCTAssertGreaterThanOrEqual(backend.resets, 1, "and the turn was checkpointed once it was released")
        XCTAssertGreaterThanOrEqual(backend.sessionContexts[0].count, 40)
        XCTAssertEqual(backend.stepsDone, 70)
        Self.recording["lease"] = ["requestsWhileHeld": requestsWhileHeld, "contextWhileHeld": contextWhileHeld,
                                   "contextCeiling": 60_000, "checkpointsAfterRelease": backend.resets,
                                   "firstSegmentModelCalls": backend.sessionContexts[0].count] as [String: Any]
    }

    /// A lease taken between the request and the checkpoint: the checkpoint is written, the
    /// session is kept, and the agent is told to carry on.
    @MainActor
    func testACheckpointWrittenUnderALeaseKeepsTheSession() async throws {
        let backend = LongTurnBackend(totalSteps: 20)
        backend.holdsForRequestAfterStep = 18
        let tab = makeTab(backend)
        defer { tab.cancel() }
        var leased = false
        backend.onRequest = {
            if case .acquired = ResourceLeaseManager.shared.acquire(
                resource: "bench-rig", ownerLabel: "sweep", capacity: 1, ttlSeconds: 600, ownerTabID: tab.id) { leased = true }
        }
        try await run(tab, "Run all 20 steps.")
        XCTAssertTrue(leased)
        XCTAssertEqual(backend.resets, 0)
        XCTAssertEqual(backend.sessionPrompts.count, 1)
        XCTAssertTrue(backend.sessionPrompts[0].contains { $0.contains("this tab holds a lease, so the context was not replaced") })
        XCTAssertEqual(backend.stepsDone, 20)
        XCTAssertTrue(tab.messages.last { $0.role == .assistant }?.text.hasSuffix("Summary: sweep finished.") == true)
    }

    @MainActor
    func testATaskThatFinishesWhenAskedEndsTheTurn() async throws {
        let backend = LongTurnBackend(totalSteps: 30)
        backend.finishesInstead = true
        let tab = makeTab(backend)
        defer { tab.cancel() }
        try await run(tab, "Run the steps.")
        XCTAssertEqual(backend.requests.count, 1)
        XCTAssertEqual(backend.resets, 0)
        XCTAssertEqual(backend.sessionPrompts, [[backend.sessionPrompts[0][0]]], "nothing more was sent")
        XCTAssertTrue(tab.messages.last { $0.role == .assistant }?.text.hasSuffix("Summary: finished early.") == true)
        let row = HarnessTelemetryStore.shared.loadRecords(since: Date().addingTimeInterval(-600)).last { $0.tabKey != nil && $0.kind == .turn }
        XCTAssertEqual(row?.profile?.checkpoints, 0)
        XCTAssertNil(row?.profile?.segments)
    }

    /// A checkpoint the agent wrote and then worked past is stale: the turn that finishes after it
    /// ends as any turn does, and no new session starts from old notes.
    @MainActor
    func testACheckpointTheAgentWorkedPastIsNotUsed() async throws {
        let backend = LongTurnBackend(totalSteps: 16)
        backend.carriesOnAfterCheckpoint = true
        backend.holdsForRequestAfterStep = 14
        let tab = makeTab(backend)
        var stepsAtRequest: Int?
        backend.onRequest = { stepsAtRequest = backend.stepsDone }
        try await run(tab, "Run the sweep.")

        let asked = try XCTUnwrap(stepsAtRequest)
        XCTAssertGreaterThan(backend.stepsDone, asked, "the agent ran more steps after writing its checkpoint")
        XCTAssertEqual(backend.stepsDone, 16)
        XCTAssertEqual(backend.requests.count, 1)
        XCTAssertEqual(backend.sessionPrompts.count, 1, "the stale checkpoint started no new session")
        XCTAssertEqual(backend.resets, 0)
        let reply = try XCTUnwrap(tab.messages.last { $0.role == .assistant })
        XCTAssertTrue(reply.text.contains("```cantrip-checkpoint"))
        XCTAssertTrue(reply.text.hasSuffix("Summary: sweep finished."))
        XCTAssertFalse(reply.activities.contains { $0.toolName == ContextCheckpoint.toolName })
        Self.recording["stale"] = ["stepsAfterCheckpoint": backend.stepsDone - asked,
                                   "sessions": backend.sessionPrompts.count] as [String: Any]
    }

    /// An incomplete checkpoint is asked for once more in the same session. Still incomplete: the
    /// context is never dropped, and the run finishes on it without further requests.
    @MainActor
    func testAnIncompleteCheckpointNeverCostsTheContext() async throws {
        let partial = "```cantrip-checkpoint\nGoal: run the sweep\nState: half done\n```"
        let repaired = LongTurnBackend(totalSteps: 24)
        repaired.checkpointReplies = [partial]
        let first = makeTab(repaired)
        defer { first.cancel() }
        try await run(first, "Run all 24 steps.")
        XCTAssertGreaterThanOrEqual(repaired.resets, 1)
        XCTAssertTrue(repaired.sessionPrompts[0].contains { $0.contains("your checkpoint is missing Open waits, Next steps") })
        XCTAssertEqual(repaired.sessionPrompts.dropFirst().first?.first?.contains("Open waits: wait \"Nightly sweep finishes\""), true)
        XCTAssertEqual(repaired.stepsDone, 24)

        let stubborn = LongTurnBackend(totalSteps: 40)
        stubborn.checkpointReplies = [partial, partial]
        let second = makeTab(stubborn)
        defer { second.cancel() }
        try await run(second, "Run all 40 steps.")
        XCTAssertEqual(stubborn.resets, 0, "the session was never replaced")
        XCTAssertEqual(stubborn.sessionPrompts.count, 1)
        XCTAssertEqual(stubborn.requests.count, 1, "and nothing was asked again in this run")
        XCTAssertTrue(stubborn.sessionPrompts[0].contains { $0.contains("the checkpoint was incomplete, so the context was not replaced") })
        XCTAssertEqual(stubborn.stepsDone, 40)
        XCTAssertTrue(second.messages.last { $0.role == .assistant }?.text.hasSuffix("Summary: sweep finished.") == true)
        Self.recording["incomplete"] = ["sessionsAfterTwoIncomplete": stubborn.sessionPrompts.count,
                                        "sessionsAfterRepair": repaired.sessionPrompts.count] as [String: Any]
    }

    /// A checkpoint the agent never closed: the real turn goes on, and the reply shows what came
    /// after as text, not inside that checkpoint's row. The saved text keeps every block.
    @MainActor
    func testAnUnclosedCheckpointDoesNotSwallowTheRestOfTheReply() async throws {
        let backend = LongTurnBackend(totalSteps: 24)
        backend.checkpointReplies = ["```cantrip-checkpoint\nGoal: run the sweep\nState: half done"]
        let tab = makeTab(backend)
        defer { tab.cancel() }
        try await run(tab, "Run all 24 steps.")
        let text = try XCTUnwrap(tab.messages.last { $0.role == .assistant }).text
        let shown = ReplyCheckpoints.extract(from: text)
        XCTAssertGreaterThanOrEqual(shown.checkpoints.count, 2)
        XCTAssertEqual(shown.checkpoints.first?.text, "Goal: run the sweep\nState: half done")
        XCTAssertEqual(shown.checkpoints.map(\.part), Array(1...shown.checkpoints.count))
        XCTAssertTrue(shown.visible.hasSuffix("Summary: sweep finished."), shown.visible)
        XCTAssertFalse(shown.visible.contains("cantrip-checkpoint"))
        XCTAssertTrue(text.contains("```cantrip-checkpoint\nGoal: run every step"), "search and tab read still have it")
    }

    /// Turned off, on a backend that can't, or while background work runs: the turn is left alone.
    @MainActor
    func testATurnIsLeftAloneWhenOffUnsupportedOrBusyInTheBackground() async throws {
        CantripPaths.defaults.set(false, forKey: Policy.Key.enabled)
        let off = LongTurnBackend(totalSteps: 30)
        let first = makeTab(off)
        defer { first.cancel() }
        try await run(first, "Run the steps.")
        XCTAssertEqual(off.notes, [])
        XCTAssertEqual(off.sessionContexts[0].last, LongTurnBackend.systemTokens
            + PromptUsage.estimatedTokens(characters: off.sessionPrompts[0][0].count) + 30 * LongTurnBackend.resultTokens)
        CantripPaths.defaults.set(true, forKey: Policy.Key.enabled)

        let unsupported = LongTurnBackend(totalSteps: 30)
        unsupported.supportsCheckpoints = false
        let second = makeTab(unsupported)
        defer { second.cancel() }
        try await run(second, "Run the steps.")
        XCTAssertEqual(unsupported.notes, [])
        XCTAssertEqual(unsupported.resets, 0)

        let busy = LongTurnBackend(totalSteps: 30)
        busy.backgroundWork = true
        let third = makeTab(busy)
        defer { third.cancel() }
        try await run(third, "Run the steps.")
        XCTAssertEqual(busy.notes, [])
        XCTAssertEqual(busy.resets, 0)
    }

    /// Home chat, Familiar, Specialist Agents and scheduled Home runs keep their context.
    @MainActor
    func testHomeFamiliarAndAgentsAreExempt() {
        let manager = SessionManager()
        XCTAssertTrue(manager.homeSession.contextCheckpointExempt)
        XCTAssertTrue(ChatSession(cantripHomeRun: true).contextCheckpointExempt)
        XCTAssertTrue(ChatSession(specialistAgentID: UUID()).contextCheckpointExempt)
        XCTAssertFalse(makeTab(LongTurnBackend(totalSteps: 1)).contextCheckpointExempt)
        XCTAssertFalse(CopilotBackend().supportsContextCheckpoints)
        XCTAssertTrue(ClaudeCodeBackend(persistsSession: false).supportsContextCheckpoints)
    }

    /// A run interrupted right after its checkpoint, before the new session answered, resumes with
    /// the checkpoint in its preamble; once the new session has spoken, its own history carries it.
    @MainActor
    func testAResumeRightAfterACheckpointCarriesIt() {
        let tab = makeTab(LongTurnBackend(totalSteps: 1))
        let run = UUID()
        var user = ChatMessage(role: .user, text: "Run the sweep.")
        user.runID = run
        var reply = ChatMessage(role: .assistant, text: LongTurnBackend.goodCheckpoint + "\n\n")
        reply.runID = run
        tab.messages = [user, reply]
        let preamble = tab.resumePreamble(original: "Run the sweep.", runs: [run])
        XCTAssertTrue(preamble.contains("Your last checkpoint in that run"))
        XCTAssertTrue(preamble.contains("Next steps: run the next step"))
        tab.messages[1].text += "Carrying on with step 12."
        XCTAssertFalse(tab.resumePreamble(original: "Run the sweep.", runs: [run]).contains("Your last checkpoint"))
        XCTAssertFalse(tab.resumePreamble(original: "Run the sweep.", runs: [UUID()]).contains("Your last checkpoint"))
    }
}
