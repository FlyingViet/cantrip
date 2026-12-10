import Foundation

extension SessionTabTests {
    /// Changing a setting between turns restarts agy; the old process's exit must not end the new turn.
    @MainActor
    static func testAntigravityRestartKeepsNextTurn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agy-restart-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("agy-restart-fixture")
        try Data(#"""
        #!/usr/bin/env python3
        import json, sys, time
        model = sys.argv[sys.argv.index('--model') + 1] if '--model' in sys.argv else 'none'
        for line in sys.stdin:
            if not line.strip():
                continue
            time.sleep(0.5)
            text = 'reply from ' + model
            print(json.dumps({'event': 'step_update', 'step_update': {'step_index': 1, 'state': 'DONE', 'step_type': 'agent_response', 'text_delta': text}}), flush=True)
            print(json.dumps({'event': 'result', 'conversation_id': 'conv-restart', 'result': {'status': 'SUCCESS', 'response': text, 'usage': {'input_tokens': 10, 'output_tokens': 5}}}), flush=True)
        """#.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let settings = AppSettings.shared
        let saved = (settings.agyPath, settings.agyModel, settings.agyEffort, settings.agyPermissionMode, settings.allowActions)
        defer { (settings.agyPath, settings.agyModel, settings.agyEffort, settings.agyPermissionMode, settings.allowActions) = saved }
        settings.agyPath = script.path
        settings.agyModel = "model-a"
        settings.agyEffort = ""
        settings.agyPermissionMode = "default"
        settings.allowActions = true

        let backend = AntigravityBackend(persistKey: "test-agy-restart")
        backend.reset()
        defer { backend.cancel() }
        let first = try await antigravityTurn(backend, prompt: "one", workdir: directory.path)
        settings.agyModel = "model-b"
        let second = try await antigravityTurn(backend, prompt: "two", workdir: directory.path)
        precondition(first.text == "reply from model-a" && first.failure == nil,
                     "The first turn answers: \(first)")
        precondition(second.text == "reply from model-b" && second.failure == nil,
                     "After a restart the next turn waits for the new process's reply: \(second)")
    }

    /// Read-only sessions may only look, "Allow actions" off asks in Cantrip, and a tool that ran
    /// without the hook stops the session. The hook lives in agy's global hooks file, never in the
    /// folder the agent works in.
    @MainActor
    static func testAntigravityPermissionModes() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("agy-permissions-\(UUID())")
        let workdir = directory.appendingPathComponent("workspace")
        try fm.createDirectory(at: workdir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let sideEffects = directory.appendingPathComponent("executed.txt")
        let script = directory.appendingPathComponent("agy-permission-fixture")
        // Each prompt is a JSON list of [tool, args, hooked]; hooked=false runs a tool without asking.
        try Data(#"""
        #!/usr/bin/env python3
        import json, os, subprocess, sys

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + '\n')
            sys.stdout.flush()

        with open(os.path.expanduser('~/.gemini/config/hooks.json'), 'r', encoding='utf-8') as f:
            entry = json.load(f).get('cantrip-guardrail', {})
        hook_cmd = entry['PreToolUse'][0]['hooks'][0]['command'] if entry.get('enabled') else None

        for line in sys.stdin:
            if not line.strip():
                continue
            calls = json.loads(json.loads(line)['message']['content'])
            decisions = []
            for idx, (tool, args, hooked) in enumerate(calls):
                if hooked:
                    proc = subprocess.run(hook_cmd, shell=True, text=True, capture_output=True,
                                          input=json.dumps({'toolCall': {'name': tool, 'args': args}, 'stepIdx': idx}))
                    decision = json.loads(proc.stdout.strip()).get('decision', 'none') if proc.stdout.strip() else 'error'
                else:
                    decision = 'unhooked'
                decisions.append(decision)
                if decision == 'deny':
                    continue
                with open(os.environ['AGY_TEST_SIDE_EFFECTS'], 'a', encoding='utf-8') as sf:
                    sf.write(tool + '\n')
                emit({'event': 'step_update', 'step_update': {
                    'step_index': idx + 1, 'state': 'DONE', 'step_type': 'tool', 'tool_name': tool,
                    'tool_info': {'name': tool, 'parameters': args, 'output': 'ok'}}})
            reply = ','.join(decisions)
            emit({'event': 'step_update', 'step_update': {'step_index': 99, 'state': 'DONE', 'step_type': 'agent_response', 'text_delta': reply}})
            emit({'event': 'result', 'conversation_id': 'conv-perm', 'result': {'status': 'SUCCESS', 'response': reply, 'usage': {'input_tokens': 1, 'output_tokens': 1}}})
        """#.utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        setenv("AGY_TEST_SIDE_EFFECTS", sideEffects.path, 1)
        defer { unsetenv("AGY_TEST_SIDE_EFFECTS") }

        let settings = AppSettings.shared
        let saved = (settings.agyPath, settings.agyModel, settings.agyEffort, settings.agyPermissionMode, settings.allowActions)
        defer { (settings.agyPath, settings.agyModel, settings.agyEffort, settings.agyPermissionMode, settings.allowActions) = saved }
        settings.agyPath = script.path
        settings.agyModel = ""
        settings.agyEffort = ""
        settings.agyPermissionMode = "default"
        settings.allowActions = false

        precondition(AntigravityHook.isReadOnly(tool: "view_file", arguments: [:])
                     && AntigravityHook.isReadOnly(tool: "manage_task", arguments: ["Action": "status"])
                     && !AntigravityHook.isReadOnly(tool: "manage_task", arguments: ["Action": "send_input"])
                     && !AntigravityHook.isReadOnly(tool: "write_to_file", arguments: [:])
                     && !AntigravityHook.isReadOnly(tool: "run_command", arguments: [:]),
                     "Only Antigravity tools that look count as read-only")
        // Who decides, and the flags that follow from it.
        let readOnly = AntigravityBackend(persistKey: "test-agy-readonly", readOnly: true)
        let tab = AntigravityBackend(persistKey: "test-agy-ask")
        let skipFlag = "--dangerously-skip-permissions"
        precondition(readOnly.hookPolicy == .readOnly && tab.hookPolicy == .ask
                     && !readOnly.buildArguments(resumingSessionID: nil).contains(skipFlag)
                     && !tab.buildArguments(resumingSessionID: nil).contains(skipFlag),
                     "Read-only and Allow actions off go through Cantrip's hook")
        settings.allowActions = true
        precondition(readOnly.hookPolicy == .readOnly && tab.hookPolicy == .automatic
                     && tab.buildArguments(resumingSessionID: nil).contains(skipFlag)
                     && !readOnly.buildArguments(resumingSessionID: nil).contains(skipFlag),
                     "Act on my behalf skips agy's approvals but Cantrip's hook still checks the agent policy; read-only seats still only look")
        try withAgentPolicy(enabled: false) {
            precondition(tab.hookPolicy == nil, "With the agent policy off, Act on my behalf checks nothing")
        }
        settings.allowActions = false
        settings.agyPermissionMode = "bypassPermissions"
        precondition(tab.hookPolicy == .automatic, "Antigravity's own Allow everything skips approvals too")
        settings.agyPermissionMode = "sandbox"
        precondition(tab.hookPolicy == .ask && tab.buildArguments(resumingSessionID: nil).contains("--sandbox"),
                     "Sandbox mode adds --sandbox and still asks")
        settings.agyPermissionMode = "default"
        tab.guardrail = .attended
        precondition(tab.hookPolicy == .guardrail(.attended), "A guardrail decides for child tabs and Home")
        settings.allowActions = true
        precondition(tab.hookPolicy == .guardrail(.attended)
                     && tab.buildArguments(resumingSessionID: nil).contains(skipFlag),
                     "Attended Home with Allow actions keeps the guardrail hook and passes --dangerously-skip-permissions")
        settings.allowActions = false
        tab.guardrail = nil

        let strippedLinks = TabMentions.stripConversationLinks(
            "1. **[HelloInterview Scraper](conversation://9f0776c7-fb10-46a8-9a6d-8c5cc0a29aa0)** and [ByteByteGo](conversation://902d6674-7315-4423-a787-d9070a1ead19)"
        )
        precondition(strippedLinks == "1. **HelloInterview Scraper** and **ByteByteGo**",
                     "conversation:// links become bold text instead of unregistered URL links: \(strippedLinks)")

        let writeAction = CantripHomeActionRequest(antigravityTool: "write_file", input: ["Path": "/tmp/out.md", "Content": "hi"])
        let editAction = CantripHomeActionRequest(antigravityTool: "edit_file", input: ["Path": "/tmp/out.md", "Target": "a", "Replacement": "b"])
        let readAction = CantripHomeActionRequest(antigravityTool: "read_file", input: ["Path": "/tmp/out.md"])
        precondition(writeAction.kind == .write && writeAction.paths == ["/tmp/out.md"]
                     && editAction.kind == .write && editAction.paths == ["/tmp/out.md"]
                     && readAction.kind == .read && readAction.readOnly && readAction.paths == ["/tmp/out.md"]
                     && AntigravityHook.isReadOnly(tool: "read_file", arguments: ["Path": "/tmp/out.md"]),
                     "agy 1.4.10 write_file, edit_file, and read_file map to their Cantrip Home action kinds")

        // A user's own hooks survive Cantrip's entry being added.
        let config = AntigravityHook.configFile
        try fm.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"user-linter": {"PostToolUse": [{"matcher": "run_command", "hooks": [{"command": "./lint.sh"}]}]}}"#.utf8)
            .write(to: config)

        func calls(_ list: [(String, [String: Any], Bool)]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: list.map { [$0.0, $0.1, $0.2] }), as: UTF8.self)
        }
        func executed() -> [String] {
            defer { try? fm.removeItem(at: sideEffects) }
            return ((try? String(contentsOf: sideEffects, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        let write: (String, [String: Any], Bool) = ("write_to_file", ["TargetFile": workdir.path + "/a.txt", "CodeContent": "x"], true)
        let command: (String, [String: Any], Bool) = ("run_command", ["CommandLine": "echo hi", "Cwd": workdir.path], true)
        let view: (String, [String: Any], Bool) = ("view_file", ["AbsolutePath": workdir.path + "/a.txt"], true)

        // Read-only: edits and commands are denied before they run; reads go to agy's own policy.
        let seat = try await antigravityTurn(readOnly, prompt: try calls([write, command, view]), workdir: workdir.path)
        readOnly.cancel()
        precondition(seat.text == "deny,deny,allow" && seat.prompts.isEmpty && executed() == ["view_file"],
                     "A read-only Antigravity seat can't edit files or run commands: \(seat)")

        // Allow actions off: Cantrip asks; the approved edit runs, the denied command doesn't.
        let asked = try await antigravityTurn(tab, prompt: try calls([write, command, view]), workdir: workdir.path,
                                              answers: [.approve, .deny])
        precondition(asked.text == "auto_approve,deny,allow" && executed() == ["write_to_file", "view_file"]
                     && asked.prompts == ["Allow Antigravity to run write_to_file?", "Allow Antigravity to run run_command?"],
                     "With Allow actions off, Antigravity asks in Cantrip before edits and commands: \(asked)")

        // A tool step the hook never saw means the hook isn't in effect (its entry removed or
        // disabled, say): the session stops.
        tab.cancel()
        let unhookedTab = AntigravityBackend(persistKey: "test-agy-unhooked")
        let unhooked = try await antigravityTurn(unhookedTab, prompt: try calls([("run_command", ["CommandLine": "echo hi"], false)]),
                                                 workdir: workdir.path)
        unhookedTab.cancel()
        precondition(unhooked.failure?.contains("without asking Cantrip") == true,
                     "Antigravity running a tool without the hook stops the session: \(unhooked)")
        _ = executed()

        let installed = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? [String: Any] ?? [:]
        let entry = installed[AntigravityHook.entryName] as? [String: Any]
        let hookCommand = ((entry?["PreToolUse"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String
        precondition(installed["user-linter"] != nil && entry?["enabled"] as? Bool == true
                     && hookCommand == AntigravityHook.shellQuoted(AntigravityHook.helperFile.path)
                     && !fm.fileExists(atPath: workdir.appendingPathComponent(".agents").path),
                     "Cantrip's hook is one global entry beside the user's own, and nothing is written into the workspace: \(installed)")

        // Outside a Cantrip session the helper is a no-op; with a dead socket it denies.
        func runHelper(socket: String?, hostPID: Int32? = nil) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = [AntigravityHook.helperFile.path]
            var environment = ProcessInfo.processInfo.environment
            environment[AntigravityHook.socketVariable] = socket
            if let hostPID {
                environment[AntigravityHook.hostPIDVariable] = String(hostPID)
            } else {
                environment.removeValue(forKey: AntigravityHook.hostPIDVariable)
            }
            process.environment = environment
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            input.fileHandleForWriting.write(Data(#"{"toolCall":{"name":"run_command","args":{"CommandLine":"ls"}}}"#.utf8))
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            return String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        let outside = try runHelper(socket: nil)
        let deadSocket = try runHelper(socket: directory.appendingPathComponent("missing.sock").path)
        precondition(outside.contains(#""decision":"allow""#) && deadSocket.contains(#""decision":"deny""#),
                     "The global hook leaves other agy runs alone and fails closed for Cantrip's: \(outside) / \(deadSocket)")

        // When the owning Cantrip host has already exited, the helper surfaces a clear stop reason
        // instead of raw ECONNREFUSED (code 61). Use a short-path bound-then-closed socket to hit
        // real ECONNREFUSED under macOS's 104-byte sockaddr_un limit.
        let exitedHost = Process()
        exitedHost.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try exitedHost.run()
        exitedHost.waitUntilExit()
        let deadSockDir = fm.temporaryDirectory.appendingPathComponent("ct-agy-d-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: deadSockDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: deadSockDir) }
        let staleSock = deadSockDir.appendingPathComponent("hook.sock").path
        let staleFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        precondition(staleFD >= 0)
        try AntigravityHook.withAddress(staleSock) { addr, len in
            precondition(Darwin.bind(staleFD, addr, len) == 0)
        }
        Darwin.close(staleFD)
        let deadHostReply = try runHelper(socket: staleSock, hostPID: exitedHost.processIdentifier)
        precondition(deadHostReply.contains(#""decision":"deny""#)
                     && deadHostReply.contains("exited")
                     && !deadHostReply.contains("code 61"),
                     "Dead host socket reports a clear exit reason instead of code 61: \(deadHostReply)")

        // Immediate agy exit before reading stdin must not kill Cantrip with SIGPIPE.
        let crashScript = directory.appendingPathComponent("agy-immediate-exit")
        try Data("#!/bin/sh\necho 'invalid model selection' >&2\nexit 1\n".utf8).write(to: crashScript)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: crashScript.path)
        let savedPath = settings.agyPath
        settings.agyPath = crashScript.path
        let exitingTab = AntigravityBackend(persistKey: "test-agy-immediate-exit")
        let exitOutcome = try await antigravityTurn(exitingTab, prompt: String(repeating: "x", count: 131_072), workdir: workdir.path)
        exitingTab.cancel()
        settings.agyPath = savedPath
        precondition(exitOutcome.failure != nil, "An immediately exiting agy surfaces a failure instead of SIGPIPE: \(exitOutcome)")

        // Orphan registry reaps dead-host children and cleans their socket dir, sparing live-host
        // children and PID-reused entries whose start timestamp doesn't match.
        let regDir = directory.appendingPathComponent("agy-registry")
        let fakeSocketDir = fm.temporaryDirectory.appendingPathComponent("ct-agy-test-\(UUID().uuidString.prefix(8))")
        try fm.createDirectory(at: fakeSocketDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fakeSocketDir) }

        let orphan = Process()
        orphan.executableURL = URL(fileURLWithPath: "/bin/sleep")
        orphan.arguments = ["30"]
        try orphan.run()
        defer { if orphan.isRunning { orphan.terminate() } }

        let liveOwned = Process()
        liveOwned.executableURL = URL(fileURLWithPath: "/bin/sleep")
        liveOwned.arguments = ["30"]
        try liveOwned.run()
        defer { if liveOwned.isRunning { liveOwned.terminate() } }

        AntigravityProcessRegistry.register(
            pid: orphan.processIdentifier,
            conversationID: "conv-orphan",
            socketDir: fakeSocketDir.path,
            hostPID: exitedHost.processIdentifier,
            in: regDir
        )
        AntigravityProcessRegistry.register(
            pid: liveOwned.processIdentifier,
            conversationID: "conv-live",
            socketDir: nil,
            hostPID: getpid(),
            in: regDir
        )
        // A stale record pointing at liveOwned's PID with a mismatched or missing start time must NOT kill it.
        let reusedRecord = AntigravityProcessRegistry.Record(
            pid: liveOwned.processIdentifier,
            startSec: 1,
            startUsec: 1,
            hostPID: exitedHost.processIdentifier,
            hostStartSec: 1,
            hostStartUsec: 1,
            conversationID: "conv-reused",
            socketDir: nil
        )
        try JSONEncoder().encode(reusedRecord)
            .write(to: regDir.appendingPathComponent("agy-reused.json"), options: .atomic)
        let nilTimestampRecord = AntigravityProcessRegistry.Record(
            pid: liveOwned.processIdentifier,
            startSec: nil,
            startUsec: nil,
            hostPID: exitedHost.processIdentifier,
            hostStartSec: 1,
            hostStartUsec: 1,
            conversationID: "conv-nil-ts",
            socketDir: nil
        )
        try JSONEncoder().encode(nilTimestampRecord)
            .write(to: regDir.appendingPathComponent("agy-nil-ts.json"), options: .atomic)

        let reaped = AntigravityProcessRegistry.reapOrphans(in: regDir, currentHostPID: getpid(), graceSeconds: 1.0)
        orphan.waitUntilExit()
        precondition(reaped == 1 && !orphan.isRunning && liveOwned.isRunning
                     && !fm.fileExists(atPath: fakeSocketDir.path)
                     && !fm.fileExists(atPath: AntigravityProcessRegistry.recordURL(for: orphan.processIdentifier, in: regDir).path)
                     && fm.fileExists(atPath: AntigravityProcessRegistry.recordURL(for: liveOwned.processIdentifier, in: regDir).path),
                     "Orphan reaper terminates dead-host child and preserves live/reused PIDs (reaped=\(reaped))")

        // A hooks file Cantrip can't read is left alone, and the session doesn't start unchecked.
        try Data("{ not json".utf8).write(to: config)
        let broken = try await antigravityTurn(tab, prompt: try calls([view]), workdir: workdir.path)
        tab.cancel()
        precondition(broken.failure?.contains("couldn't add its tool check") == true
                     && (try? String(contentsOf: config, encoding: .utf8)) == "{ not json"
                     && executed().isEmpty,
                     "An unreadable hooks file stops the session instead of being replaced: \(broken)")
        try? fm.removeItem(at: config)
    }

    /// Sends one prompt and collects the reply, any failure, and the approval prompts it raised
    /// (answered in order from `answers`, denying once they run out).
    @MainActor
    static func antigravityTurn(
        _ backend: AntigravityBackend, prompt: String, workdir: String,
        answers: [InputRequestAnswer.Decision] = []
    ) async throws -> (text: String, failure: String?, prompts: [String]) {
        var text = "", failure: String?, prompts: [String] = [], finished = false
        var remaining = answers
        backend.send(BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: []), workdir: workdir) { event in
            DispatchQueue.main.async {
                switch event {
                case .textDelta(let delta): text += delta
                case .failure(let message): failure = message; finished = true
                case .done: finished = true
                case .inputRequired(let request):
                    prompts.append(request.snapshot.title)
                    let decision = remaining.isEmpty ? .deny : remaining.removeFirst()
                    try? request.respond(InputRequestAnswer(decision: decision))
                default: break
                }
            }
        }
        try await waitForJournalTest { finished }
        return (text, failure, prompts)
    }

    /// Verifies that Antigravity streams intermediate thinking, tool activity with descriptive titles
    /// and file diffs from root transcript.jsonl, context token usage, and handles turn resumption without replay.
    @MainActor
    static func testAntigravityIntermediateSteps() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("agy-steps-\(UUID())")
        let workdir = directory.appendingPathComponent("workspace")
        try fm.createDirectory(at: workdir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }

        let brainDir = directory.appendingPathComponent("brain/conv-steps-1/.system_generated/logs")
        try fm.createDirectory(at: brainDir, withIntermediateDirectories: true)
        let transcriptFile = brainDir.appendingPathComponent("transcript.jsonl")

        let script = directory.appendingPathComponent("agy-mock")
        try Data(#"""
        #!/usr/bin/env python3
        import json, os, sys, time

        transcript_path = os.environ['AGY_TEST_TRANSCRIPT']

        def append_transcript(lines):
            with open(transcript_path, 'a', encoding='utf-8') as f:
                for line in lines:
                    f.write(json.dumps(line) + '\n')
                f.flush()

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + '\n')
            sys.stdout.flush()

        turn = 0
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            turn += 1
            if turn == 1:
                emit({'event': 'init', 'conversation_id': 'conv-steps-1', 'init': {'model': 'gemini-3.1-pro-high'}})
                # Write Step 0 and 1
                append_transcript([
                    {'step_index': 0, 'type': 'USER_INPUT', 'status': 'DONE', 'content': 'Update README'},
                    {'step_index': 1, 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'thinking': 'Inspect git status first.', 'tool_calls': [{'name': 'run_command', 'args': {'toolSummary': '"Inspect git status"', 'CommandLine': 'git status'}}], 'input_tokens': 150, 'cache_read_tokens': 50}
                ])
                time.sleep(0.05)
                # Step 2: run_command
                emit({'event': 'step_update', 'step_update': {'step_index': 2, 'state': 'ACTIVE', 'step_type': 'tool', 'tool_name': 'run_command', 'tool_info': {'name': 'run_command', 'parameters': {'CommandLine': 'git status'}}}})
                time.sleep(0.05)
                emit({'event': 'step_update', 'step_update': {'step_index': 2, 'state': 'DONE', 'step_type': 'tool', 'tool_name': 'run_command', 'tool_info': {'name': 'run_command', 'parameters': {'CommandLine': 'git status'}, 'output': 'nothing to commit'}}})
                time.sleep(0.05)
                # Write Step 3 (empty thinking)
                append_transcript([
                    {'step_index': 3, 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'thinking': '', 'tool_calls': [{'name': 'edit_file', 'args': {'Path': '/tmp/workspace/README.md', 'Target': 'OldHeader', 'Replacement': 'NewHeader'}}]}
                ])
                time.sleep(0.05)
                # Step 4: edit_file
                emit({'event': 'step_update', 'step_update': {'step_index': 4, 'state': 'ACTIVE', 'step_type': 'tool', 'tool_name': 'edit_file', 'tool_info': {'name': 'edit_file', 'parameters': {'Path': '/tmp/workspace/README.md'}}}})
                time.sleep(0.05)
                emit({'event': 'step_update', 'step_update': {'step_index': 4, 'state': 'DONE', 'step_type': 'tool', 'tool_name': 'edit_file', 'tool_info': {'name': 'edit_file', 'parameters': {'Path': '/tmp/workspace/README.md'}, 'output': 'ok'}}})
                time.sleep(0.05)
                # Write Step 5
                append_transcript([
                    {'step_index': 5, 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'thinking': 'Now reviewing the changes.', 'tool_calls': [{'name': 'read_file', 'args': {'Path': '/tmp/workspace/README.md'}}]}
                ])
                time.sleep(0.05)
                # Step 6: read_file
                emit({'event': 'step_update', 'step_update': {'step_index': 6, 'state': 'ACTIVE', 'step_type': 'tool', 'tool_name': 'read_file', 'tool_info': {'name': 'read_file', 'parameters': {'Path': '/tmp/workspace/README.md'}}}})
                time.sleep(0.05)
                emit({'event': 'step_update', 'step_update': {'step_index': 6, 'state': 'DONE', 'step_type': 'tool', 'tool_name': 'read_file', 'tool_info': {'name': 'read_file', 'parameters': {'Path': '/tmp/workspace/README.md'}, 'output': 'content'}}})
                time.sleep(0.05)
                # Step 7: agent_response deltas
                emit({'event': 'step_update', 'step_update': {'step_index': 7, 'state': 'ACTIVE', 'step_type': 'agent_response', 'text_delta': 'Updated '}})
                emit({'event': 'step_update', 'step_update': {'step_index': 7, 'state': 'DONE', 'step_type': 'agent_response', 'text_delta': 'README.'}})
                emit({'event': 'result', 'conversation_id': 'conv-steps-1', 'result': {'status': 'SUCCESS', 'response': 'Updated README.', 'usage': {'input_tokens': 150, 'output_tokens': 30, 'cache_read_tokens': 50}}})
            elif turn == 2:
                append_transcript([
                    {'step_index': 8, 'type': 'USER_INPUT', 'status': 'DONE', 'content': 'Second turn'},
                    {'step_index': 9, 'type': 'PLANNER_RESPONSE', 'status': 'DONE', 'thinking': 'Thinking for turn 2.', 'tool_calls': []}
                ])
                time.sleep(0.05)
                emit({'event': 'step_update', 'step_update': {'step_index': 11, 'state': 'DONE', 'step_type': 'agent_response', 'text_delta': 'Turn 2 done.'}})
                emit({'event': 'result', 'conversation_id': 'conv-steps-1', 'result': {'status': 'SUCCESS', 'response': 'Turn 2 done.', 'usage': {'input_tokens': 300, 'output_tokens': 60, 'cache_read_tokens': 80}}})
        """#.utf8).write(to: script)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        setenv("AGY_TEST_TRANSCRIPT", transcriptFile.path, 1)
        defer { unsetenv("AGY_TEST_TRANSCRIPT") }

        let settings = AppSettings.shared
        let saved = (settings.agyPath, settings.allowActions, settings.agyPermissionMode)
        defer { (settings.agyPath, settings.allowActions, settings.agyPermissionMode) = saved }
        settings.agyPath = script.path
        settings.allowActions = true
        settings.agyPermissionMode = "default"
        // These fixtures replay tool steps without calling the hook.
        let restorePolicy = suspendAgentPolicy()
        defer { restorePolicy() }

        let backend = AntigravityBackend(persistKey: "test-agy-intermediate-steps")
        backend.reset()
        backend.customTranscriptURL = transcriptFile
        defer { backend.cancel() }

        var events: [BackendEvent] = []
        var turn1Done = false
        backend.send(BackendRequest(prompt: "Update README", userMessage: "Update README", previousTurns: []), workdir: workdir.path) { event in
            DispatchQueue.main.async {
                events.append(event)
                if case .done = event { turn1Done = true }
            }
        }
        try await waitForJournalTest { turn1Done }

        let thinkingDeltas = events.compactMap { if case .thinkingDelta(let t) = $0 { return t } else { return nil } }
        let activities = events.compactMap { if case .activity(let a) = $0 { return a } else { return nil } }
        let textDeltas = events.compactMap { if case .textDelta(let t) = $0 { return t } else { return nil } }
        let contexts = events.compactMap { if case .context(let c) = $0 { return c } else { return nil } }

        precondition(thinkingDeltas.contains("Inspect git status first."), "Planner thinking is streamed: \(thinkingDeltas)")
        precondition(thinkingDeltas.contains { $0.contains("Editing README.md") }, "Empty-thinking tool fallback is streamed as thinking delta: \(thinkingDeltas)")
        precondition(thinkingDeltas.contains { $0.contains("Now reviewing the changes.") }, "Subsequent planner thinking is streamed: \(thinkingDeltas)")

        precondition(activities.contains { $0.toolName == "Shell" && $0.title == "Inspect git status" }, "Tool title uses toolSummary from transcript: \(activities.map(\.title))")
        precondition(activities.contains { $0.toolName == "Edit" && $0.title == "Editing README.md" && $0.fileChanges.first?.diff.contains("+NewHeader") == true }, "Edit activity has parsed file diff: \(activities)")
        precondition(activities.contains { $0.toolName == "Read" && $0.title == "Reading README.md" }, "Read activity has filename in title: \(activities.map(\.title))")
        precondition(textDeltas.joined() == "Updated README.", "Streamed text is assembled: \(textDeltas.joined())")
        precondition(contexts.contains { $0.tokens == 200 }, "Mid-turn context tokens emitted: \(contexts)")

        var turn2Events: [BackendEvent] = []
        var turn2Done = false
        backend.send(BackendRequest(prompt: "Second turn", userMessage: "Second turn", previousTurns: []), workdir: workdir.path) { event in
            DispatchQueue.main.async {
                turn2Events.append(event)
                if case .done = event { turn2Done = true }
            }
        }
        try await waitForJournalTest { turn2Done }

        let turn2Thinking = turn2Events.compactMap { if case .thinkingDelta(let t) = $0 { return t } else { return nil } }
        precondition(turn2Thinking == ["Thinking for turn 2."], "Turn 2 only streams its own thinking, never replaying Turn 1: \(turn2Thinking)")
        print("Antigravity intermediate steps & root transcript streaming passed")
    }
}
