import Foundation
import XCTest
@testable import Cantrip

/// Context checkpoints per backend (`Specs/turn-events/capabilities.v1.json` names these tests as
/// the proof of each macOS row). Each test checks what the adapter declares, that its own wire
/// format becomes the normalized events, and then runs a long turn in a real `ChatSession`:
/// Codex, Copilot and ACP through their real adapters against a scripted CLI, Antigravity's
/// tool-result fallback through the real MCP relay and its `cantrip-mcp` shim.
final class BackendCheckpointConformanceXCTests: XCTestCase {
    private typealias Policy = ContextCheckpointPolicy
    private typealias Capabilities = BackendTurnCapabilities

    private static let checkpoint = """
    Stopping here for the checkpoint.

    ```cantrip-checkpoint
    Goal: run every step of the sweep and report the totals
    State: the steps so far are done and verified
    Open waits: none
    Next steps: run the next step, then report the totals
    Evidence: every step so far printed ok
    ```
    """
    /// The ceiling the long turns run with.
    ///
    /// A real step takes seconds, so a request sent while a tool runs is there before the next
    /// model call. A scripted step takes milliseconds, and the host first reads git and the tab's
    /// leases: on a busy Mac the agent ran ten more steps before the request, and too few were left
    /// for a second checkpoint. So the scripted tool of a call at the ceiling ends once the request
    /// is in. A request that never comes is not made up: after 10 s the agent goes on without it.
    /// (The ACP agent needs none of this: each of its steps starts a process, so load slows both.)
    private static let ceiling = 60_000
    private static let policyKeys = [Policy.Key.enabled, Policy.Key.contextTokens, Policy.Key.minToolCalls, Policy.Key.toolCalls,
                                     Policy.Key.inputTokens, Policy.Key.wallMinutes, Policy.Key.floorTokens]
    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private var directory: URL!
    private var restore: [() -> Void] = []

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("cantrip-checkpoint-conformance-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        set(\.memoryEnabled, false)
        set(\.attachScreen, false)
        set(\.voiceMode, false)
        set(\.shareLocation, false)
        set(\.shareCalendar, false)
        set(\.fileRAGEnabled, false)
        set(\.allowActions, true)
        // A small ceiling, so a scripted turn of a few dozen steps passes it more than once.
        let defaults = CantripPaths.defaults
        defaults.set(true, forKey: Policy.Key.enabled)
        defaults.set(Self.ceiling, forKey: Policy.Key.contextTokens)
        defaults.set(8, forKey: Policy.Key.minToolCalls)
    }

    override func tearDown() {
        restore.reversed().forEach { $0() }
        restore = []
        Self.policyKeys.forEach { CantripPaths.defaults.removeObject(forKey: $0) }
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func set<Value>(_ path: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value) {
        let settings = AppSettings.shared
        let old = settings[keyPath: path]
        restore.append { settings[keyPath: path] = old }
        settings[keyPath: path] = value
    }

    private func waitUntil(timeout: TimeInterval = 90, line: UInt = #line, _ condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting", line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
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

    private func jsonLines(_ url: URL) -> [[String: Any]] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any]
        }
    }

    /// What the engine decides for a segment that is long and large, on these capabilities.
    private func decisionsForALongSegment(_ capabilities: Capabilities) -> [CheckpointDecision] {
        var monitor = ContextCheckpointMonitor()
        var policy = Policy()
        (policy.contextTokens, policy.minToolCalls) = (60_000, 8)
        var decisions: [CheckpointDecision] = []
        for step in 1...8 {
            let call = TurnEvent.modelCall(inputTokens: 20_000 + step * 6_000, estimated: capabilities.contextUsage == .estimated)
            for event in [call, .toolStarted(id: "tool-\(step)"), .safePoint(), .toolEnded(id: "tool-\(step)", state: .succeeded)] {
                decisions += monitor.handle(event, policy: policy, capabilities: capabilities)
            }
        }
        return decisions
    }

    /// The long turn's reply, checkpoint markers and telemetry row, checked the same way for every
    /// backend. Returns the number of checkpoints.
    @MainActor
    @discardableResult
    private func assertCheckpointed(_ tab: ChatSession, backend: String, toolCalls: Int, channel: Capabilities.NoteDelivery,
                                    estimated: Bool, line: UInt = #line) throws -> Int {
        XCTAssertEqual(tab.messages.filter { $0.role == .user }.count, 1, line: line)
        XCTAssertEqual(tab.messages.filter { $0.role == .assistant }.count, 1, "one run, one reply", line: line)
        let reply = try XCTUnwrap(tab.messages.last { $0.role == .assistant }, line: line)
        XCTAssertTrue(reply.text.hasSuffix("Summary: sweep finished."), "the reply ends with the task's result: …\(reply.text.suffix(160))",
                      line: line)
        let markers = reply.activities.filter { $0.toolName == ContextCheckpoint.toolName }
        XCTAssertGreaterThanOrEqual(markers.count, 1, "the long turn is checkpointed at least once", line: line)
        XCTAssertEqual(markers.map(\.title), (1...max(1, markers.count)).map { "Checkpoint \($0): continued in a fresh context" }, line: line)
        XCTAssertTrue(markers.allSatisfy { $0.output?.contains("Next steps: run the next step") == true }, line: line)
        XCTAssertEqual(reply.activities.filter { $0.toolName != ContextCheckpoint.toolName }.count, toolCalls,
                       "every step ran once", line: line)

        // As `cantrip telemetry turns --json` prints the turn.
        let json = try captureStandardOutput { XCTAssertEqual(try CantripCLI.telemetry(["turns", "--days", "1", "--json"]), 0) }
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]], line: line)
        let row = try XCTUnwrap(rows.last { ($0["toolCallCount"] as? Int) == toolCalls }, line: line)
        let profile = try XCTUnwrap(row["profile"] as? [String: Any], line: line)
        let segments = try XCTUnwrap(profile["segments"] as? [[String: Any]], line: line)
        XCTAssertEqual(row["succeeded"] as? Bool, true, line: line)
        XCTAssertEqual(profile["checkpoints"] as? Int, markers.count, line: line)
        XCTAssertEqual(segments.count, markers.count + 1, line: line)
        XCTAssertEqual(segments.compactMap { $0["toolCalls"] as? Int }.reduce(0, +), toolCalls, line: line)
        XCTAssertEqual(segments.dropLast().map { $0["endedBy"] as? String }, Array(repeating: "context", count: markers.count), line: line)
        XCTAssertNil(segments.last?["endedBy"], line: line)
        // Sizes Cantrip worked out itself are marked; reported ones never are.
        XCTAssertEqual(segments.map { $0["estimated"] as? Bool }, Array(repeating: estimated ? true : nil, count: segments.count), line: line)
        for (earlier, later) in zip(segments, segments.dropFirst()) {
            let peak = try XCTUnwrap(earlier["peakContextTokens"] as? Int, line: line)
            let first = try XCTUnwrap(later["firstContextTokens"] as? Int, line: line)
            XCTAssertLessThan(first, peak, "a new segment starts below the context the one before it ended on", line: line)
        }
        let sizes = segments.map { "\($0["firstContextTokens"] as? Int ?? 0)->\($0["peakContextTokens"] as? Int ?? 0)" }
        print("[checkpoint-conformance] \(backend): \(toolCalls) tool calls, \(segments.count) segments, \(markers.count) checkpoints, "
            + "note over \(channel.rawValue), context \(estimated ? "estimated" : "reported") (\(sizes.joined(separator: ", ")))")
        return markers.count
    }

    // MARK: - Claude Code

    /// Claude Code is native on every count. Its long turn is `ContextCheckpointXCTests`, unchanged.
    func testClaudeCodeIsNativeOnEveryCount() {
        let claude = ClaudeCodeBackend(persistKey: "conformance-claude-\(UUID().uuidString)", persistsSession: false)
        let native = Capabilities(noteDelivery: .midTurn, contextUsage: .reported, sessionReset: .native, backgroundWork: .tracked)
        XCTAssertEqual(claude.turnCapabilities, native)
        XCTAssertTrue(claude.turnCapabilities.supportsCheckpoints)
        XCTAssertTrue(claude.supportsContextCheckpoints)
        XCTAssertEqual(decisionsForALongSegment(claude.turnCapabilities), [.request(.context, channel: .midTurn)])

        // One assistant message's `usage` is one model call: its input, cache writes and reads.
        let call = ClaudeCodeBackend.callContext(
            ["input_tokens": 1_200, "cache_creation_input_tokens": 800, "cache_read_input_tokens": 60_000], subagent: false)
        XCTAssertEqual(TurnEvent.modelCall(from: .context(call)), .modelCall(inputTokens: 62_000, cachedTokens: 60_000))
        let agent = ClaudeCodeBackend.callContext(["input_tokens": 900, "cache_read_input_tokens": 4_000], subagent: true)
        XCTAssertEqual(TurnEvent.modelCall(from: .context(agent)), .modelCall(inputTokens: 4_900, cachedTokens: 4_000, subagent: true))
        // The turn's total is not a model call.
        XCTAssertNil(TurnEvent.modelCall(from: .context(BackendContextUsage(tokens: 62_000))))
        XCTAssertNil(TurnEvent.modelCall(from: .usage(BackendUsage(backend: "Claude Code", costUSD: 0, inputTokens: 62_000,
                                                                   outputTokens: 400, modelCalls: 1))))

        // A read-only council seat is never checkpointed.
        claude.readOnly = true
        XCTAssertEqual(claude.turnCapabilities, .unsupported)
        XCTAssertEqual(decisionsForALongSegment(claude.turnCapabilities), [])
    }

    // MARK: - Codex

    /// A Codex app server whose agent runs one command per model call. Its context is what this
    /// thread was sent plus its command results, so a new thread starts small. Steps are counted
    /// in a file: a reset stops the server, and the next thread is a new process.
    private static let codexServer = #"""
    #!/usr/bin/env python3
    import json, os, select, sys, time
    log = open(os.environ["FAKE_CODEX_LOG"], "a")
    STATE, TOTAL, CHECKPOINT = os.environ["FAKE_CODEX_STATE"], int(os.environ["FAKE_CODEX_STEPS"]), os.environ["FAKE_CHECKPOINT"]
    CEILING = int(os.environ["FAKE_CEILING"])
    characters, results, asked, running, current, pending = [0], [0], [False], [False], ["turn-0"], [b""]
    def record(entry):
        log.write(json.dumps(entry) + "\n"); log.flush()
    def send(message):
        sys.stdout.write(json.dumps(message) + "\n"); sys.stdout.flush()
    def note(method, params):
        send({"method": method, "params": params})
    def item(kind, state, body):
        note("item/" + state, {"threadId": "thread-1", "turnId": current[0], "item": dict(body, type=kind)})
    def done():
        try: return int(open(STATE).read() or 0)
        except Exception: return 0
    def handle(message):
        method, request = message.get("method"), message.get("id")
        if method == "initialize": send({"id": request, "result": {"userAgent": "fake/0.166.0"}})
        elif method == "thread/start":
            characters[0] = 0; results[0] = 0
            send({"id": request, "result": {"thread": {"id": "thread-1"}}})
        elif method == "turn/steer":
            text = message["params"]["input"][0]["text"]
            characters[0] += len(text)
            if "```cantrip-checkpoint" in text: asked[0] = True
            send({"id": request, "result": {"turnId": current[0]}})
        elif method == "turn/interrupt":
            running[0] = False
            send({"id": request, "result": {}})
        elif method == "turn/start":
            current[0] = "turn-%d" % (int(current[0].split("-")[1]) + 1)
            characters[0] += len(message["params"]["input"][0]["text"])
            send({"id": request, "result": {"turn": {"id": current[0], "status": "inProgress"}}})
            running[0] = True
        elif request is not None and method:
            send({"id": request, "result": {}})
    def pump(timeout):
        ready, _, _ = select.select([0], [], [], timeout)
        if ready:
            chunk = os.read(0, 65536)
            if not chunk: sys.exit(0)
            pending[0] += chunk
        while b"\n" in pending[0]:
            line, pending[0] = pending[0].split(b"\n", 1)
            if line.strip():
                message = json.loads(line)
                record(message)
                handle(message)
    def finish(text):
        running[0] = False
        message = "msg-" + current[0]
        note("item/agentMessage/delta", {"itemId": message, "delta": text})
        item("agentMessage", "completed", {"id": message, "text": text})
        note("turn/completed", {"threadId": "thread-1", "turn": {"id": current[0], "status": "completed", "error": None}})
    while True:
        pump(0.004)
        if not running[0]: continue
        context = 20000 + characters[0] // 4 + results[0]
        record({"event": "call", "process": os.getpid(), "context": context})
        note("thread/tokenUsage/updated", {"tokenUsage": {"last": {
            "inputTokens": context, "cachedInputTokens": max(0, context - 2000), "outputTokens": 50}, "modelContextWindow": 258400}})
        if asked[0]:
            asked[0] = False
            finish(CHECKPOINT)
            continue
        number = done()
        if number >= TOTAL:
            finish("All %d steps ran.\n\nSummary: sweep finished." % TOTAL)
            continue
        number += 1
        open(STATE, "w").write(str(number))
        shell = "/bin/zsh -lc 'echo step %d'" % number
        item("commandExecution", "started", {"id": "exec-%d" % number, "command": shell, "status": "inProgress"})
        pump(0.004)
        deadline = time.time() + 10
        while context >= CEILING and running[0] and not asked[0] and time.time() < deadline: pump(0.004)
        item("commandExecution", "completed", {"id": "exec-%d" % number, "command": shell, "status": "completed",
                                               "aggregatedOutput": "ok\n", "exitCode": 0})
        results[0] += 4000
    """#

    /// The real `CodexBackend` against a scripted `codex app-server`: the request goes in with
    /// `turn/steer`, each call's size comes from `thread/tokenUsage/updated`, and the reset stops
    /// the server so the continuation starts a new thread.
    @MainActor
    func testCodexCheckpointsALongTurnThroughItsAppServer() async throws {
        let native = Capabilities(noteDelivery: .midTurn, contextUsage: .reported, sessionReset: .native, backgroundWork: .none)
        XCTAssertEqual(CodexBackend(persistKey: "conformance-codex", persistsSession: false).turnCapabilities, native)
        XCTAssertEqual(CodexBackend(persistKey: "conformance-codex-seat", readOnly: true, persistsSession: false).turnCapabilities,
                       .unsupported)
        XCTAssertEqual(decisionsForALongSegment(native), [.request(.context, channel: .midTurn)])

        let steps = 31
        let script = directory.appendingPathComponent("codex")
        try Self.codexServer.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let log = directory.appendingPathComponent("codex-received.jsonl")
        let state = directory.appendingPathComponent("codex-steps")
        set(\.backend, .codex)
        set(\.codexPermissionMode, "default")
        set(\.codexModel, "")
        set(\.codexEffort, "")

        let tab = ChatSession()
        tab.workdir = directory.path
        tab.codex.persistsSession = false
        tab.codex.makeServer = { arguments, environment, workdir in
            var environment = environment
            environment["FAKE_CODEX_LOG"] = log.path
            environment["FAKE_CODEX_STATE"] = state.path
            environment["FAKE_CODEX_STEPS"] = String(steps)
            environment["FAKE_CEILING"] = String(Self.ceiling)
            environment["FAKE_CHECKPOINT"] = Self.checkpoint
            return CodexAppServer(executable: script.path, arguments: arguments, environment: environment,
                                  directory: URL(fileURLWithPath: workdir))
        }
        defer { tab.codex.terminateProcessForShutdown() }
        XCTAssertEqual(tab.activeBackend.turnCapabilities, native, "the tab runs on its Codex adapter")

        try await run(tab, "Run all \(steps) steps of the sweep and report the totals.")
        let checkpoints = try assertCheckpointed(tab, backend: "Codex", toolCalls: steps, channel: .midTurn, estimated: false)
        XCTAssertEqual(checkpoints, 2, "31 steps of 4,000 tokens pass a 60,000-token ceiling more than once")

        let received = jsonLines(log)
        func sent(_ method: String) -> [[String: Any]] {
            received.filter { $0["method"] as? String == method }.map { $0["params"] as? [String: Any] ?? [:] }
        }
        func text(_ params: [String: Any]) -> String { (params["input"] as? [[String: Any]])?.first?["text"] as? String ?? "" }
        // Native mid-turn input: the request reached the running turn as a steer, once per checkpoint.
        let steers = sent("turn/steer").map(text).filter { $0.contains("```cantrip-checkpoint") }
        XCTAssertEqual(steers.count, checkpoints)
        XCTAssertTrue(steers.allSatisfy { $0 == ContextCheckpoint.requestNote(.context) })
        // Native reset: every segment is a new server process and a new thread.
        XCTAssertEqual(sent("thread/start").count, checkpoints + 1)
        XCTAssertEqual(sent("thread/resume").count, 0)
        XCTAssertEqual(sent("initialize").count, checkpoints + 1)
        let prompts = sent("turn/start").map(text)
        XCTAssertEqual(prompts.count, checkpoints + 1)
        for (index, prompt) in prompts.enumerated().dropFirst() {
            XCTAssertTrue(prompt.contains("part \(index + 1) of the same turn"), "segment \(index) starts from its checkpoint")
            XCTAssertTrue(prompt.contains("Goal: run every step of the sweep and report the totals"))
            XCTAssertTrue(prompt.contains("Run all \(steps) steps of the sweep"))
        }
        // Reported usage: the sizes in telemetry are the server's own, and each thread starts small.
        var contexts: [[Int]] = []
        var process: Int?
        for entry in received where entry["event"] as? String == "call" {
            if entry["process"] as? Int != process { contexts.append([]) }
            process = entry["process"] as? Int
            contexts[contexts.count - 1].append(entry["context"] as? Int ?? 0)
        }
        XCTAssertEqual(contexts.count, checkpoints + 1)
        for (earlier, later) in zip(contexts, contexts.dropFirst()) {
            XCTAssertGreaterThanOrEqual(earlier.max() ?? 0, 60_000)
            XCTAssertLessThan(later.first ?? .max, (earlier.max() ?? 0) / 2)
        }
        XCTAssertEqual(Int((try? String(contentsOf: state, encoding: .utf8)) ?? ""), steps)
    }

    // MARK: - Copilot

    /// A Copilot SDK whose session runs one `bash` call per model call and reports each call with
    /// `assistant.usage`, like Copilot CLI. Steps are counted in a file across sessions.
    private static let copilotSDK = #"""
    import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';
    const STATE = __STATE__, LOG = __LOG__, TOTAL = __TOTAL__, CHECKPOINT = __CHECKPOINT__, CEILING = __CEILING__;
    const log = entry => appendFileSync(LOG, JSON.stringify(entry) + '\n');
    const done = () => { try { return parseInt(readFileSync(STATE, 'utf8'), 10) || 0; } catch { return 0; } };
    let sessions = 0;
    export const RuntimeConnection = { forStdio: options => options };
    export class CopilotClient {
      constructor() {}
      async start() {}
      async forceStop() {}
      async createSession(config) {
        const session = ++sessions + '-' + process.pid;
        log({ event: 'createSession', session });
        const emit = event => config.onEvent({ id: `e${Math.random()}`, timestamp: new Date().toISOString(), ...event });
        let characters = 0, results = 0, asked = false, generation = 0;
        const finish = text => {
          generation += 1;
          emit({ type: 'assistant.message', data: { messageId: `m${Math.random()}`, content: text } });
          emit({ type: 'session.idle', data: {} });
        };
        const step = run => setTimeout(() => {
          if (run !== generation) return;
          const context = 20000 + Math.floor(characters / 4) + results;
          log({ event: 'call', session, context });
          emit({ type: 'assistant.usage', data: { inputTokens: context, outputTokens: 50, cacheReadTokens: Math.max(0, context - 2000) } });
          if (asked) { asked = false; return finish(CHECKPOINT); }
          const number = done();
          if (number >= TOTAL) return finish(`All ${TOTAL} steps ran.\n\nSummary: sweep finished.`);
          writeFileSync(STATE, String(number + 1));
          const id = `bash-${number + 1}`;
          emit({ type: 'tool.execution_start', data: { toolCallId: id, toolName: 'bash', arguments: { command: `echo step ${number + 1}` } } });
          const deadline = Date.now() + 10000;
          const complete = () => {
            if (run !== generation) return;
            if (context >= CEILING && !asked && Date.now() < deadline) return setTimeout(complete, 4);
            emit({ type: 'tool.execution_complete', data: { toolCallId: id, success: true, result: { content: 'ok' } } });
            results += 4000;
            step(run);
          };
          setTimeout(complete, 4);
        }, 4);
        return {
          rpc: { tasks: { async list() { return { tasks: [] }; }, async cancel() { return { cancelled: false }; } } },
          async abort() { generation += 1; },
          async send(options) {
            characters += options.prompt.length;
            if (options.mode === 'immediate') {
              log({ event: 'immediate', session, text: options.prompt });
              if (options.prompt.includes('```cantrip-checkpoint')) asked = true;
              return 'note';
            }
            log({ event: 'prompt', session, text: options.prompt });
            generation += 1;
            step(generation);
            return 'message';
          }
        };
      }
    }
    """#

    /// The real `CopilotBackend` and session bridge against a scripted Copilot SDK: the request
    /// goes in as an `immediate` message, each `assistant.usage` is one model call, and the reset
    /// opens a new SDK session. Background agents and commands are tracked from the wire.
    @MainActor
    func testCopilotReportsEachCallAndTracksBackgroundAgents() async throws {
        let native = Capabilities(noteDelivery: .midTurn, contextUsage: .reported, sessionReset: .native, backgroundWork: .tracked)
        let seat = CopilotBackend()
        XCTAssertEqual(seat.turnCapabilities, native)
        XCTAssertEqual(decisionsForALongSegment(native), [.request(.context, channel: .midTurn)])
        seat.readOnly = true
        XCTAssertEqual(seat.turnCapabilities, .unsupported)

        // Usage: Copilot reports each call as `assistant.usage`, not as a context with an invocation.
        var parser = CopilotJSONStreamParser()
        func feed(_ line: String) -> [BackendEvent] { parser.consume(Data((line + "\n").utf8)) { _, _ in } }
        let calls = feed(#"{"type":"assistant.usage","id":"u1","data":{"inputTokens":61000,"outputTokens":120,"cacheReadTokens":58000}}"#)
            .compactMap(TurnEvent.modelCall(from:))
        XCTAssertEqual(calls, [.modelCall(inputTokens: 61_000, cachedTokens: 58_000, outputTokens: 120)])
        let agentCalls = feed(#"{"type":"assistant.usage","id":"u2","agentId":"agent-1","data":{"inputTokens":4000,"outputTokens":100}}"#)
            .compactMap(TurnEvent.modelCall(from:))
        XCTAssertEqual(agentCalls, [.modelCall(inputTokens: 4_000, outputTokens: 100, subagent: true)])

        // Background work: a command that outlives its call holds the session until it ends.
        XCTAssertFalse(parser.hasLiveBackgroundWork)
        _ = feed(#"{"type":"tool.execution_start","id":"s1","data":{"toolCallId":"b1","toolName":"bash","arguments":{"command":"swift build"}}}"#)
        _ = feed(#"{"type":"tool.execution_complete","id":"c1","data":{"toolCallId":"b1","success":true,"result":{"content":"[20/340] Compiling\n<command with shellId: 7 is still running after 30 seconds. The command is still running.>"}}}"#)
        XCTAssertTrue(parser.hasLiveBackgroundWork)
        var held = ContextCheckpointMonitor()
        var policy = Policy()
        (policy.contextTokens, policy.minToolCalls) = (60_000, 1)
        _ = held.handle(.modelCall(inputTokens: 90_000), policy: policy, capabilities: native)
        _ = held.handle(.toolStarted(id: "b2"), policy: policy, capabilities: native)
        XCTAssertEqual(held.handle(.safePoint(backgroundWork: parser.hasLiveBackgroundWork), policy: policy, capabilities: native),
                       [.defer(.context, why: .backgroundWork)])
        _ = feed(#"{"type":"system.notification","id":"n1","data":{"content":"done","kind":{"type":"shell_completed","shellId":"7","exitCode":0}}}"#)
        XCTAssertFalse(parser.hasLiveBackgroundWork)

        // The long turn, through the real adapter and its Node bridge.
        let steps = 33
        let log = directory.appendingPathComponent("copilot-sdk.jsonl")
        let state = directory.appendingPathComponent("copilot-steps")
        func literal(_ value: String) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]), as: UTF8.self)
        }
        let sdk = try Self.copilotSDK
            .replacingOccurrences(of: "__STATE__", with: literal(state.path))
            .replacingOccurrences(of: "__LOG__", with: literal(log.path))
            .replacingOccurrences(of: "__TOTAL__", with: String(steps))
            .replacingOccurrences(of: "__CEILING__", with: String(Self.ceiling))
            .replacingOccurrences(of: "__CHECKPOINT__", with: literal(Self.checkpoint))
        let sdkURL = "data:text/javascript;base64," + Data(sdk.utf8).base64EncodedString()
        let discovery = "function resolveCopilotRuntime() { return {sdk: '\(sdkURL)', runtime: 'fixture'}; }"
        XCTAssertTrue(CopilotSessionBridge.script.contains(CopilotRuntime.discoveryScript))
        let backend = CopilotBackend(bridgeScript: CopilotSessionBridge.script.replacingOccurrences(
            of: CopilotRuntime.discoveryScript, with: discovery))
        set(\.backend, .copilot)
        let tab = ChatSession(copilotBackend: backend)
        tab.workdir = directory.path
        defer {
            tab.cancel()
            backend.terminateProcessForShutdown()
        }

        try await run(tab, "Run all \(steps) steps of the sweep and report the totals.")
        let checkpoints = try assertCheckpointed(tab, backend: "Copilot", toolCalls: steps, channel: .midTurn, estimated: false)
        XCTAssertEqual(checkpoints, 3, "every 11th of the 33 steps reaches the ceiling")

        let entries = jsonLines(log)
        func texts(_ event: String) -> [String] { entries.filter { $0["event"] as? String == event }.compactMap { $0["text"] as? String } }
        // Native mid-turn input: one immediate message per checkpoint, carrying the request.
        let notes = texts("immediate").filter { $0.contains("```cantrip-checkpoint") }
        XCTAssertEqual(notes.count, checkpoints)
        // Native reset: a new SDK session per segment, opened with the continuation prompt.
        XCTAssertEqual(entries.filter { $0["event"] as? String == "createSession" }.count, checkpoints + 1)
        let prompts = texts("prompt")
        XCTAssertEqual(prompts.count, checkpoints + 1)
        for (index, prompt) in prompts.enumerated().dropFirst() {
            XCTAssertTrue(prompt.contains("part \(index + 1) of the same turn"), "segment \(index) starts from its checkpoint")
            XCTAssertTrue(prompt.contains("Goal: run every step of the sweep and report the totals"))
        }
        var contexts: [String: [Int]] = [:]
        var order: [String] = []
        for entry in entries where entry["event"] as? String == "call" {
            let session = entry["session"] as? String ?? ""
            if contexts[session] == nil { order.append(session) }
            contexts[session, default: []].append(entry["context"] as? Int ?? 0)
        }
        XCTAssertEqual(order.count, checkpoints + 1)
        for (earlier, later) in zip(order, order.dropFirst()) {
            XCTAssertGreaterThanOrEqual(contexts[earlier]?.max() ?? 0, 60_000)
            XCTAssertLessThan(contexts[later]?.first ?? .max, (contexts[earlier]?.max() ?? 0) / 2)
        }
    }

    // MARK: - Antigravity

    /// One connection to the MCP relay through the real `Scripts/cantrip-mcp` shim, as a
    /// backend's CLI opens it: a separate process whose tab comes from `CANTRIP_TAB_ID`.
    private final class RelayShim {
        private let process = Process()
        private let input = Pipe()
        private let output = Pipe()
        private var buffer = Data()
        private var nextID = 0

        init(socket: String, tab: UUID, server: String = "sample") throws {
            let shim = BackendCheckpointConformanceXCTests.repository.appendingPathComponent("Scripts/cantrip-mcp").path
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [shim, server, "--backend", "antigravity"]
            var environment = ProcessInfo.processInfo.environment
            environment["CANTRIP_MCP_SOCKET"] = socket
            environment["CANTRIP_TAB_ID"] = tab.uuidString
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
        }

        /// One `tools/call`; the result as the agent's CLI receives it.
        func call(_ tool: String) -> [String: Any] {
            nextID += 1
            let request: [String: Any] = ["jsonrpc": "2.0", "id": nextID, "method": "tools/call",
                                          "params": ["name": tool, "arguments": [String: Any]()]]
            guard let data = try? JSONSerialization.data(withJSONObject: request) else { return [:] }
            input.fileHandleForWriting.write(data + Data("\n".utf8))
            while true {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    return ((try? JSONSerialization.jsonObject(with: line)) as? [String: Any])?["result"] as? [String: Any] ?? [:]
                }
                let chunk = output.fileHandleForReading.availableData
                if chunk.isEmpty { return [:] }
                buffer.append(chunk)
            }
        }

        static func text(_ result: [String: Any]) -> String {
            (result["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        }

        func stop() {
            try? input.fileHandleForWriting.close()
            process.terminate()
        }
    }

    /// A Cantrip MCP server that answers every tool call, and `broken` with an error.
    private final class SampleServer: Upstream, @unchecked Sendable {
        let deliver: (Data) -> Void
        init(_ deliver: @escaping (Data) -> Void) { self.deliver = deliver }
        func send(_ message: Data, id: Any?) {
            guard let id, let request = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any] else { return }
            let name = (request["params"] as? [String: Any])?["name"] as? String ?? ""
            var result: [String: Any] = ["content": [["type": "text", "text": "status of \(name): ok"]]]
            if name == "broken" { result["isError"] = true }
            let reply: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
            if let data = try? JSONSerialization.data(withJSONObject: reply) { deliver(data) }
        }
        func finishInput() {}
        func stop() {}
    }

    /// Stands in for the `agy` process: an agent that takes no input during a turn, whose every
    /// step is one planner call and one call of a Cantrip MCP tool through the relay.
    private final class RelayToolAgent: Backend {
        static let systemTokens = 20_000
        static let resultTokens = 4_000

        let totalSteps: Int
        let capabilities: BackendTurnCapabilities
        /// One Cantrip tool call in this session; the result's text.
        let callTool: (_ session: Int, _ step: Int) -> String
        private(set) var stepsDone = 0
        private(set) var sessions = 0
        private(set) var injections = 0
        private(set) var notesRead: [String] = []
        private(set) var firstPrompts: [String] = []
        private(set) var contexts: [[Int]] = []
        private var sink: ((BackendEvent) -> Void)?
        private var needsSession = true
        private var characters = 0
        private var results = 0
        private var turnInput = 0
        private var turnCalls = 0
        private var asked = false
        private var generation = 0
        private let tools = DispatchQueue(label: "cantrip.tests.relay-tool-agent")

        init(totalSteps: Int, capabilities: BackendTurnCapabilities, callTool: @escaping (Int, Int) -> String) {
            self.totalSteps = totalSteps
            self.capabilities = capabilities
            self.callTool = callTool
        }

        var supportsMidTurnInjection: Bool { false }
        var canSteerTurns: Bool { false }
        var turnCapabilities: BackendTurnCapabilities { capabilities }

        func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
            if needsSession {
                needsSession = false
                sessions += 1
                firstPrompts.append(request.prompt)
                contexts.append([])
                characters = 0
                results = 0
            }
            characters += request.prompt.count
            sink = onEvent
            turnInput = 0
            turnCalls = 0
            generation += 1
            step(generation)
        }

        func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) {
            injections += 1
            completion(.notSent)
        }

        func cancel() {
            sink = nil
            generation += 1
        }

        func reset() {
            cancel()
            needsSession = true
            asked = false
        }

        private func step(_ run: Int) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { [self] in
                guard run == generation, let sink else { return }
                let context = Self.systemTokens + PromptUsage.estimatedTokens(characters: characters) + results
                contexts[contexts.count - 1].append(context)
                turnInput += context
                turnCalls += 1
                // The shape Antigravity's adapter gives each planner step of agy's transcript.
                sink(.context(BackendContextUsage(
                    tokens: context, invocation: BackendCallUsage(input: context, cached: max(0, context - 2_000), output: 50))))
                if asked {
                    asked = false
                    return finish(BackendCheckpointConformanceXCTests.checkpoint)
                }
                guard stepsDone < totalSteps else { return finish("All \(totalSteps) steps ran.\n\nSummary: sweep finished.") }
                stepsDone += 1
                let number = stepsDone
                let session = sessions
                let id = "mcp-\(number)"
                sink(.activity(ToolActivity(id: id, title: "Status \(number)", toolName: "sample_status", state: .running,
                                            input: "{}", output: nil, fileChanges: [])))
                tools.asyncAfter(deadline: .now() + 0.01) { [self] in
                    let deadline = Date().addingTimeInterval(10)
                    while context >= BackendCheckpointConformanceXCTests.ceiling, ToolResultNotes.shared.isEmpty, Date() < deadline {
                        usleep(4_000)
                    }
                    let text = callTool(session, number)
                    DispatchQueue.main.async { [self] in
                        guard run == generation, let sink = self.sink else { return }
                        if text.contains("```cantrip-checkpoint") {
                            asked = true
                            notesRead.append(text)
                        }
                        characters += text.count
                        sink(.activity(ToolActivity(id: id, title: "Status \(number)", toolName: "sample_status", state: .succeeded,
                                                    input: "{}", output: String(text.prefix(120)), fileChanges: [])))
                        results += Self.resultTokens
                        step(run)
                    }
                }
            }
        }

        private func finish(_ text: String) {
            guard let sink else { return }
            self.sink = nil
            characters += text.count
            sink(.textDelta(text))
            sink(.usage(BackendUsage(backend: "Antigravity", costUSD: 0, inputTokens: turnInput, outputTokens: 50 * turnCalls,
                                     cachedInputTokens: max(0, turnInput - 2_000 * turnCalls), modelCalls: turnCalls,
                                     reportsCached: true)))
            sink(.done)
        }
    }

    /// Antigravity takes no message during a turn, so the request uses the `toolResult` fallback:
    /// it goes out in the next result the MCP relay returns to the tab's agent. The relay, its
    /// shim and the session are the real ones; the agent process is scripted.
    @MainActor
    func testAntigravityUsesTheToolResultFallback() async throws {
        let fallback = Capabilities(noteDelivery: .toolResult, contextUsage: .reported, sessionReset: .native, backgroundWork: .none)
        let agy = AntigravityBackend(persistKey: "conformance-agy-\(UUID().uuidString)", persistsSession: false)
        XCTAssertEqual(agy.turnCapabilities, fallback)
        XCTAssertFalse(agy.supportsMidTurnInjection, "the missing capability: agy takes no input during a turn")
        XCTAssertEqual(AntigravityBackend(persistKey: "conformance-agy-seat", readOnly: true, persistsSession: false).turnCapabilities,
                       .unsupported)
        XCTAssertEqual(decisionsForALongSegment(fallback), [.request(.context, channel: .toolResult)])

        // Usage is reported: a planner step in agy's transcript is one model call with its input.
        let transcript = directory.appendingPathComponent("agy-transcript.jsonl")
        try #"{"type":"PLANNER_RESPONSE","step_index":1,"input_tokens":1500,"cache_read_tokens":60000,"output_tokens":120,"tool_calls":[]}"#
            .appending("\n").write(to: transcript, atomically: true, encoding: .utf8)
        agy.customTranscriptURL = transcript
        var reported: [TurnEvent] = []
        agy.syncRootTranscriptForTesting { event in
            if let call = TurnEvent.modelCall(from: event) { reported.append(call) }
        }
        XCTAssertEqual(reported, [.modelCall(inputTokens: 61_500, cachedTokens: 60_000, outputTokens: 120)])

        // The relay: a waiting note goes out once, to its own tab, in a result that is not an error.
        let socket = "/tmp/cantrip-conformance-\(UUID().uuidString.prefix(8)).sock"
        let previewRun = UUID()
        let relay = MCPRelay(environment: .init(
            server: { MCPServer(name: $0, command: "fixture") },
            toolResultNotes: .shared,
            statusPreviewRun: { $0.server == "homelab" ? previewRun : nil },
            builtIn: { _, send in SampleServer(send) }), path: socket)
        relay.start()
        defer { relay.stop() }
        try await Task.sleep(nanoseconds: 100_000_000)
        let (mine, other) = (UUID(), UUID())
        let delivered = expectation(description: "the note is delivered once")
        delivered.assertForOverFulfill = true
        ToolResultNotes.shared.post(tab: mine, note: "NOTE-FOR-MINE") { delivered.fulfill() }
        defer { ToolResultNotes.shared.withdraw(tab: mine) }
        let (mineShim, otherShim) = (try RelayShim(socket: socket, tab: mine), try RelayShim(socket: socket, tab: other))
        defer {
            mineShim.stop()
            otherShim.stop()
        }
        XCTAssertEqual(RelayShim.text(otherShim.call("sample_status")), "status of sample_status: ok", "another tab never reads it")
        let failed = mineShim.call("broken")
        XCTAssertEqual(failed["isError"] as? Bool, true)
        XCTAssertEqual(RelayShim.text(failed), "status of broken: ok", "an error result does not carry it")
        XCTAssertEqual(RelayShim.text(mineShim.call("sample_status")), "status of sample_status: ok\nNOTE-FOR-MINE")
        await fulfillment(of: [delivered], timeout: 5)
        XCTAssertEqual(RelayShim.text(mineShim.call("sample_status")), "status of sample_status: ok", "and it goes out once")

        // Home's status tools answer through the status preview; their replies must not use up
        // the connection's room for notes (it holds 256 calls).
        let status = try XCTUnwrap(ModelToolResult.statusTools.sorted().first)
        let homelab = try RelayShim(socket: socket, tab: mine, server: "homelab")
        defer { homelab.stop() }
        for _ in 0..<300 { _ = homelab.call(status) }
        let late = expectation(description: "a note after many status previews is still delivered")
        ToolResultNotes.shared.post(tab: mine, note: "NOTE-AFTER-PREVIEWS") { late.fulfill() }
        XCTAssertEqual(RelayShim.text(homelab.call("sample_status")), "status of sample_status: ok\nNOTE-AFTER-PREVIEWS")
        await fulfillment(of: [late], timeout: 5)

        // The long turn: no message is injected; the request rides a tool result each time.
        let steps = 28
        let id = UUID()
        var shims: [Int: RelayShim] = [:]
        let lock = NSLock()
        let agent = RelayToolAgent(totalSteps: steps, capabilities: agy.turnCapabilities) { session, _ in
            let shim: RelayShim? = lock.withLock {
                if shims[session] == nil { shims[session] = try? RelayShim(socket: socket, tab: id) }
                return shims[session]
            }
            return RelayShim.text(shim?.call("sample_status") ?? [:])
        }
        defer { lock.withLock { shims.values.forEach { $0.stop() } } }
        set(\.backend, .antigravity)
        let tab = ChatSession(id: id, backendOverrides: [.antigravity: agent])
        tab.workdir = directory.path
        try await run(tab, "Run all \(steps) steps of the sweep and report the totals.")
        let checkpoints = try assertCheckpointed(tab, backend: "Antigravity", toolCalls: steps, channel: .toolResult, estimated: false)
        XCTAssertEqual(checkpoints, 2, "28 steps of 4,000 tokens pass the ceiling twice")
        XCTAssertEqual(agent.injections, 0, "nothing is injected into the turn")
        XCTAssertEqual(agent.notesRead.count, checkpoints, "one request per checkpoint, each read in a tool result")
        XCTAssertTrue(agent.notesRead.allSatisfy { $0.hasSuffix(ContextCheckpoint.requestNote(.context)) })
        XCTAssertEqual(agent.sessions, checkpoints + 1)
        for (index, prompt) in agent.firstPrompts.enumerated().dropFirst() {
            XCTAssertTrue(prompt.contains("part \(index + 1) of the same turn"))
            XCTAssertTrue(prompt.contains("Goal: run every step of the sweep and report the totals"))
        }
        XCTAssertTrue(ToolResultNotes.shared.isEmpty, "no request is left waiting after the turn")
    }

    // MARK: - ACP

    /// An ACP agent whose every step runs one command in a terminal the host owns and reads its
    /// output back. It reports no usage. Steps are counted in a file across agent processes.
    private static let acpAgent = #"""
    #!/usr/bin/env python3
    import json, os, sys, threading
    LOG, STATE, TOTAL = os.environ["MOCK_ACP_LOG"], os.environ["MOCK_ACP_STATE"], int(os.environ["MOCK_ACP_STEPS"])
    CHECKPOINT = os.environ["MOCK_ACP_CHECKPOINT"]
    write_lock, pending_lock, pending, counter, sessions = threading.Lock(), threading.Lock(), {}, [1000], [0]
    def log(entry):
        with open(LOG, "a") as f: f.write(json.dumps(entry) + "\n")
    def send(message):
        with write_lock:
            sys.stdout.write(json.dumps(message) + "\n"); sys.stdout.flush()
    def update(session, body):
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": session, "update": body}})
    def call(method, params):
        with pending_lock:
            counter[0] += 1
            request, event = counter[0], threading.Event()
            pending[request] = [event, None]
        send({"jsonrpc": "2.0", "id": request, "method": method, "params": params})
        event.wait(20)
        with pending_lock:
            return pending.pop(request)[1] or {}
    def done():
        try: return int(open(STATE).read() or 0)
        except Exception: return 0
    def prompt(request, params):
        session = params.get("sessionId", "")
        text = "\n".join(str(b.get("text", "")) for b in params.get("prompt", []) if isinstance(b, dict) and b.get("type") == "text")
        log({"event": "prompt", "session": session, "process": os.getpid(), "text": text})
        def say(reply):
            update(session, {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": reply}})
        while True:
            number = done()
            if number >= TOTAL:
                say("All %d steps ran.\n\nSummary: sweep finished." % TOTAL)
                break
            number += 1
            open(STATE, "w").write(str(number))
            tool = "step-%d" % number
            update(session, {"sessionUpdate": "tool_call", "toolCallId": tool, "title": "Step %d" % number, "kind": "execute",
                             "status": "in_progress", "rawInput": {"command": "step %d" % number}})
            created = call("terminal/create", {"sessionId": session, "command": "/bin/sh",
                                               "args": ["-c", "head -c 3000 /dev/zero | tr '\\0' x; echo; echo step %d ok" % number]})
            if "terminalId" not in created:
                log({"event": "refused", "step": number, "reply": created})
                say("The terminal was refused.")
                break
            terminal = created["terminalId"]
            call("terminal/wait_for_exit", {"sessionId": session, "terminalId": terminal})
            output = call("terminal/output", {"sessionId": session, "terminalId": terminal}).get("output", "")
            call("terminal/release", {"sessionId": session, "terminalId": terminal})
            asked = "```cantrip-checkpoint" in output
            log({"event": "output", "session": session, "step": number, "characters": len(output), "note": asked})
            update(session, {"sessionUpdate": "tool_call_update", "toolCallId": tool, "status": "completed",
                             "content": [{"type": "content", "content": {"type": "text", "text": output.split("```cantrip-checkpoint")[0]}}]})
            if asked:
                say(CHECKPOINT)
                break
        send({"jsonrpc": "2.0", "id": request, "result": {"stopReason": "end_turn"}})
    for raw in sys.stdin:
        try: message = json.loads(raw)
        except Exception: continue
        if "method" not in message and "id" in message:
            with pending_lock:
                entry = pending.get(message["id"])
                if entry:
                    entry[1] = message.get("result") if message.get("error") is None else {"error": message.get("error")}
                    entry[0].set()
            continue
        method, request, params = message.get("method"), message.get("id"), message.get("params") or {}
        if method == "initialize":
            send({"jsonrpc": "2.0", "id": request, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True},
                                                              "agentInfo": {"name": "mock-acp", "version": "1.0.0"}}})
        elif method == "session/new":
            sessions[0] += 1
            session = "acp-%d-%d" % (os.getpid(), sessions[0])
            log({"event": "session/new", "session": session, "mcpServers": len(params.get("mcpServers") or [])})
            send({"jsonrpc": "2.0", "id": request, "result": {"sessionId": session}})
        elif method == "session/load":
            log({"event": "session/load"})
            send({"jsonrpc": "2.0", "id": request, "result": {}})
        elif method == "session/prompt":
            threading.Thread(target=prompt, args=(request, params), daemon=True).start()
        elif request is not None:
            send({"jsonrpc": "2.0", "id": request, "error": {"code": -32601, "message": "Unknown method %s" % method}})
    """#

    /// A generic ACP agent takes no message during a turn and reports no usage, so both fallbacks
    /// are used: the request goes out with the output of a terminal Cantrip runs for the agent,
    /// and context is estimated from the transcript and marked so in telemetry. The reset is
    /// native: a new agent process and `session/new`.
    @MainActor
    func testACPCheckpointsALongTurnOverTheToolResultFallbackWithEstimatedContext() async throws {
        let fallback = Capabilities(noteDelivery: .toolResult, contextUsage: .estimated, sessionReset: .native, backgroundWork: .none)
        let seat = ACPBackend(persistKey: "conformance-acp-\(UUID().uuidString)", persistsSession: false)
        XCTAssertEqual(seat.turnCapabilities, fallback)
        XCTAssertFalse(seat.supportsMidTurnInjection, "the missing capability: ACP has no message into a running prompt")
        XCTAssertEqual(ACPBackend(persistKey: "conformance-acp-seat", readOnly: true, persistsSession: false).turnCapabilities,
                       .unsupported)
        XCTAssertEqual(decisionsForALongSegment(fallback), [.request(.context, channel: .toolResult)])
        XCTAssertEqual(ContextEstimate.tokens(characters: 80_000), 40_000, "20,000 for the agent's own prompt, 4 characters a token")

        let steps = 64
        let script = directory.appendingPathComponent("mock_acp_agent.py")
        try Self.acpAgent.write(to: script, atomically: true, encoding: .utf8)
        let log = directory.appendingPathComponent("acp-agent.jsonl")
        let state = directory.appendingPathComponent("acp-steps")
        let workspace = directory.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let profile = ACPAgentProfile(
            id: "conformance-\(UUID().uuidString.prefix(8))", name: "Mock ACP", executable: "/usr/bin/python3",
            arguments: ["-u", script.path],
            environment: ["MOCK_ACP_LOG": log.path, "MOCK_ACP_STATE": state.path, "MOCK_ACP_STEPS": String(steps),
                          "MOCK_ACP_CHECKPOINT": Self.checkpoint])
        set(\.backend, .acp)
        set(\.acpProfiles, [profile])
        set(\.acpDefaultProfileID, profile.id)
        // The estimate counts what Cantrip's transcript holds, so the ceiling sits at its minimum.
        CantripPaths.defaults.set(40_000, forKey: Policy.Key.contextTokens)

        let tab = ChatSession()
        tab.workdir = workspace.path
        tab.acp.persistsSession = false
        tab.acp.profileOverride = profile
        defer { tab.acp.terminateProcessForShutdown() }
        XCTAssertEqual(tab.activeBackend.turnCapabilities, fallback, "the tab runs on its ACP adapter")

        try await run(tab, "Run all \(steps) steps of the sweep and report the totals.")
        let entries = jsonLines(log)
        XCTAssertTrue(entries.filter { $0["event"] as? String == "refused" }.isEmpty, "every terminal ran: \(entries.suffix(2))")
        let checkpoints = try assertCheckpointed(tab, backend: "ACP", toolCalls: steps, channel: .toolResult, estimated: true)

        // Fallback for mid-turn input: the request arrived in a terminal's output, once per checkpoint.
        let outputs = entries.filter { $0["event"] as? String == "output" }
        XCTAssertEqual(outputs.count, steps)
        XCTAssertEqual(outputs.filter { $0["note"] as? Bool == true }.count, checkpoints)
        // Native reset: a new session per segment, never a resumed one, opened with the checkpoint.
        let opened = entries.filter { $0["event"] as? String == "session/new" }
        XCTAssertEqual(opened.count, checkpoints + 1)
        XCTAssertTrue(opened.allSatisfy { $0["mcpServers"] as? Int == 0 }, "Cantrip's MCP relay does not reach an ACP agent")
        XCTAssertTrue(entries.filter { $0["event"] as? String == "session/load" }.isEmpty)
        let prompts = entries.filter { $0["event"] as? String == "prompt" }.compactMap { $0["text"] as? String }
        XCTAssertEqual(prompts.count, checkpoints + 1)
        XCTAssertEqual(Set(entries.filter { $0["event"] as? String == "prompt" }.compactMap { $0["session"] as? String }).count,
                       checkpoints + 1)
        for (index, prompt) in prompts.enumerated().dropFirst() {
            XCTAssertTrue(prompt.contains("part \(index + 1) of the same turn"), "segment \(index) starts from its checkpoint")
            XCTAssertTrue(prompt.contains("Goal: run every step of the sweep and report the totals"))
        }
        XCTAssertTrue(ToolResultNotes.shared.isEmpty, "no request is left waiting after the turn")
    }
}
