import Foundation

/// 2026-12-19 07:06Z, Home Network tab: three turns on Claude Code ended in ~0.1 s with no reply,
/// 0 tokens and no tool calls, and were recorded as succeeded, so the tab went quietly idle. The
/// CLI had been launched with `--resume` for a session whose transcript no longer existed: Claude
/// Code 2.1.353 answers with one `result` line (`is_error: true`, no `result` text,
/// `startup_failure_reason: "resume_target_not_found"`) and exits 1.
extension SessionTabTests {
    @MainActor
    static func testSilentBackendRuns() async throws {
        try await testClaudeStaleResume()
    }

    /// A saved Claude session that no longer exists: the turn is retried once in a new session
    /// (which gets the tab's earlier turns), and the dead ID is dropped.
    @MainActor
    private static func testClaudeStaleResume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-stale-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("claude-fixture")
        try Data(staleFixture.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let settings = AppSettings.shared
        let saved = (settings.claudePath, settings.allowActions)
        defer { (settings.claudePath, settings.allowActions) = saved }
        settings.claudePath = script.path
        settings.allowActions = true

        let key = "test-claude-stale-\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: key + ".seenTurns")
        }
        UserDefaults.standard.set("gone-session", forKey: key)
        UserDefaults.standard.set(2, forKey: key + ".seenTurns")
        let backend = ClaudeCodeBackend(persistKey: key)
        defer { backend.cancel() }
        let earlier = [ConversationTurn(user: "Plan the Duo rail", assistant: "Rail on the right."),
                       ConversationTurn(user: "Ship it", assistant: "Build 100164 is up.")]
        let turn = SilentTurn()
        backend.send(BackendRequest(prompt: "hello", userMessage: "hello", previousTurns: earlier),
                     workdir: directory.path, onEvent: turn.record)
        try await waitForJournalTest { turn.finished }
        print("Stale resume: log=\(turn.log) text=\(turn.text.prefix(80).debugDescription) failure=\(turn.failure ?? "nil")")
        precondition(turn.failure == nil && turn.text.hasPrefix("fresh reply to") && turn.text.hasSuffix("hello"),
                     "The turn is answered by a new session, not ended empty: \(turn.log) \(turn.text)")
        precondition(turn.text.contains("Plan the Duo rail"),
                     "The new session gets the tab's earlier turns: \(turn.text)")
        precondition(UserDefaults.standard.string(forKey: key) == "session-fresh",
                     "The dead session ID is replaced: \(UserDefaults.standard.string(forKey: key) ?? "nil")")
        precondition(turn.exits.count == 1 && turn.exits[0].status == 1
                        && turn.exits[0].stderr == "No conversation found with session ID: gone-session"
                        && turn.exits[0].reason == "resume_target_not_found" && turn.exits[0].recovery != nil,
                     "The CLI's exit status and stderr are reported with the retry: \(turn.exits)")

        // Any other startup failure isn't retried: the turn fails with the status and stderr, in
        // wording the fallback order treats as a backend failure, and the session is kept.
        UserDefaults.standard.set("broken-session", forKey: key)
        let broken = ClaudeCodeBackend(persistKey: key)
        defer { broken.cancel() }
        let failed = SilentTurn()
        broken.send(BackendRequest(prompt: "hello", userMessage: "hello", previousTurns: []),
                    workdir: directory.path, onEvent: failed.record)
        try await waitForJournalTest { failed.finished }
        print("Startup failure: log=\(failed.log) failure=\(failed.failure ?? "nil") exits=\(failed.exits)")
        let message = failed.failure ?? ""
        precondition(message.contains("exited with status 2") && message.contains("Invalid MCP configuration")
                        && message.contains("bad.json") && !failed.log.contains("done"),
                     "A turn the CLI couldn't start fails with its reason and stderr: \(failed.log) \(message)")
        precondition(failed.exits.count == 1 && failed.exits[0].status == 2 && failed.exits[0].recovery == nil
                        && failed.exits[0].stderr.contains("bad.json"), "Its exit is reported: \(failed.exits)")
        if case .providerOutage = BackendFailoverClassifier.classify(errorText: message) {} else {
            preconditionFailure("The fallback order applies to it: \(BackendFailoverClassifier.classify(errorText: message))")
        }
        precondition(UserDefaults.standard.string(forKey: key) == "broken-session", "A session that exists is kept")

        // A CLI that quits in the middle of a turn without its `result` (exit 0, nothing on stdout).
        UserDefaults.standard.removeObject(forKey: key)
        let vanishing = ClaudeCodeBackend(persistKey: key)
        defer { vanishing.cancel() }
        let vanished = SilentTurn()
        vanishing.send(BackendRequest(prompt: "vanish", userMessage: "vanish", previousTurns: []),
                       workdir: directory.path, onEvent: vanished.record)
        try await waitForJournalTest { vanished.finished }
        print("Silent exit: log=\(vanished.log) failure=\(vanished.failure ?? "nil")")
        precondition(vanished.failure?.contains("exited with status 0 before finishing the turn") == true
                        && !vanished.log.contains("done") && vanished.exits.first?.status == 0,
                     "A silent clean exit mid-turn fails the turn: \(vanished.log) \(vanished.failure ?? "")")
    }

    @MainActor
    private final class SilentTurn {
        var text = "", failure: String?, finished = false, log: [String] = []
        var exits: [BackendProcessExit] = []

        nonisolated func record(_ event: BackendEvent) {
            DispatchQueue.main.async { MainActor.assumeIsolated { self.apply(event) } }
        }

        private func apply(_ event: BackendEvent) {
            switch event {
            case .textDelta(let delta): text += delta
            case .status(let status): log.append("status:\(status)")
            case .processExit(let exit): exits.append(exit); log.append("exit")
            case .done: finished = true; log.append("done")
            case .failure(let message): failure = message; finished = true; log.append("failure")
            default: break
            }
        }
    }

    /// Replays Claude Code 2.1.353 for a `--resume` ID whose transcript is gone (captured
    /// 2026-12-19 with a made-up ID): one error `result` line, the reason on stderr, exit 1.
    private static let staleFixture = #"""
    #!/usr/bin/env python3
    import json, sys

    def emit(obj):
        sys.stdout.write(json.dumps(obj) + '\n')
        sys.stdout.flush()

    resume = sys.argv[sys.argv.index('--resume') + 1] if '--resume' in sys.argv else None
    if resume == 'gone-session':
        emit({'type': 'result', 'subtype': 'error_during_execution', 'duration_ms': 0, 'is_error': True,
              'num_turns': 0, 'session_id': resume, 'total_cost_usd': 0,
              'usage': {'input_tokens': 0, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0,
                        'output_tokens': 0},
              'modelUsage': {}, 'errors': ['No conversation found with session ID: ' + resume],
              'startup_failure_reason': 'resume_target_not_found'})
        sys.stderr.write('No conversation found with session ID: ' + resume + '\n')
        sys.exit(1)
    if resume == 'broken-session':
        emit({'type': 'result', 'subtype': 'error_during_execution', 'is_error': True, 'num_turns': 0,
              'session_id': resume, 'total_cost_usd': 0, 'errors': ['Invalid MCP configuration'],
              'startup_failure_reason': 'mcp_config_invalid'})
        sys.stderr.write('Invalid MCP configuration: bad.json: unexpected token\n')
        sys.exit(2)
    for line in sys.stdin:
        message = json.loads(line)
        if message.get('type') != 'user':
            continue
        if message['message']['content'] == 'vanish':
            sys.exit(0)
        text = 'fresh reply to ' + message['message']['content']
        emit({'type': 'system', 'subtype': 'init', 'session_id': 'session-fresh', 'model': 'claude-opus-5-5'})
        emit({'type': 'stream_event', 'event': {'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': text}}})
        emit({'type': 'result', 'subtype': 'success', 'is_error': False, 'result': text, 'num_turns': 1,
              'total_cost_usd': 0.01, 'usage': {'input_tokens': 10, 'output_tokens': 5}})
    """#
}
