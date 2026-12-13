import Darwin
import Foundation
import XCTest
@testable import Cantrip

final class ACPBackendXCTests: XCTestCase {

    // MARK: - Isolated Mock ACP JSON-RPC 2.0 Stdio Server

    private struct MockACPFixture {
        let root: URL
        let workspace: URL
        let outsideFile: URL
        let scriptURL: URL
        let logURL: URL
        let store: ACPAgentProfileStore
        let profile: ACPAgentProfile

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }

        func readLogEntries() -> [[String: Any]] {
            guard let text = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return obj
            }
        }
    }

    private func makeFixture(
        profileEnv: [String: String] = [:],
        profileID: String = "mock-acp"
    ) throws -> MockACPFixture {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("cantrip-acp-test-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)

        let outsideFile = root.appendingPathComponent("outside-secret.txt")
        try "TOP_SECRET_OUTSIDE_WORKSPACE\n".write(to: outsideFile, atomically: true, encoding: .utf8)

        let sampleFile = workspace.appendingPathComponent("hello.txt")
        try "line1\nline2\nline3\nline4\n".write(to: sampleFile, atomically: true, encoding: .utf8)

        let scriptURL = root.appendingPathComponent("mock_acp_server.py")
        let logURL = root.appendingPathComponent("server_events.jsonl")

        let pythonScript = """
        #!/usr/bin/env python3
        import json, os, sys, threading, time

        LOG_PATH = os.environ.get("MOCK_ACP_LOG", "")
        write_lock = threading.Lock()
        pending_lock = threading.Lock()
        pending_responses = {}
        active_cancel = threading.Event()
        next_client_req = 1000
        session_counter = 0

        def log_event(obj):
            if not LOG_PATH:
                return
            with open(LOG_PATH, "a", encoding="utf-8") as f:
                f.write(json.dumps(obj) + "\\n")

        def send(obj):
            line = json.dumps(obj, separators=(",", ":")) + "\\n"
            with write_lock:
                sys.stdout.write(line)
                sys.stdout.flush()

        def notify(method, params):
            send({"jsonrpc": "2.0", "method": method, "params": params})

        def call_client(method, params, timeout=10.0):
            global next_client_req
            with pending_lock:
                next_client_req += 1
                rid = next_client_req
                ev = threading.Event()
                pending_responses[rid] = {"event": ev, "result": None, "error": None}
            send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
            if not ev.wait(timeout):
                return {"error": {"code": -32000, "message": "client timeout"}}
            with pending_lock:
                entry = pending_responses.pop(rid)
            if entry["error"] is not None:
                return {"error": entry["error"]}
            return {"result": entry["result"]}

        def extract_text(params):
            blocks = params.get("prompt", [])
            parts = []
            for b in blocks:
                if isinstance(b, dict) and b.get("type") == "text":
                    parts.append(str(b.get("text", "")))
            return "\\n".join(parts)

        def handle_prompt(req_id, params):
            active_cancel.clear()
            sid = params.get("sessionId", "sess-1")
            text = extract_text(params)
            log_event({"event": "prompt", "sessionId": sid, "text": text})

            if "MODE:STREAM_ALL" in text:
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "available_commands_update",
                        "availableCommands": [
                            {"name": "review", "description": "Review workspace changes"}
                        ]
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_thought_chunk",
                        "content": {"type": "text", "text": "Analyzing repository..."}
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "plan",
                        "entries": [
                            {"content": "Inspect hello.txt", "status": "in_progress", "priority": "high"}
                        ]
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tc-edit-1",
                        "title": "Edit hello.txt",
                        "kind": "edit",
                        "status": "in_progress",
                        "locations": [{"path": "hello.txt"}]
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": "tc-edit-1",
                        "status": "completed",
                        "content": [
                            {
                                "type": "diff",
                                "path": "hello.txt",
                                "oldText": "line1\\nline2",
                                "newText": "line1\\nline2-updated"
                            }
                        ]
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "Hello from "}
                    }
                })
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "mock ACP!"}
                    }
                })
                send({
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "stopReason": "end_turn",
                        "usage": {
                            "inputTokens": 120,
                            "outputTokens": 45,
                            "cachedReadTokens": 30,
                            "contextWindow": 200000
                        }
                    }
                })
                return

            if "MODE:PERM_SHELL" in text:
                cmd = "rm -rf /tmp/forbidden" if "FORBIDDEN_CMD" in text else "echo hello-perm"
                resp = call_client("session/request_permission", {
                    "sessionId": sid,
                    "toolCall": {
                        "toolCallId": "tc-perm-1",
                        "title": "Run shell command",
                        "kind": "execute",
                        "rawInput": {"command": cmd}
                    },
                    "options": [
                        {"optionId": "opt-allow-always", "name": "Always Allow", "kind": "allow_always"},
                        {"optionId": "opt-allow-once", "name": "Allow Once", "kind": "allow_once"},
                        {"optionId": "opt-reject-once", "name": "Reject", "kind": "reject_once"}
                    ]
                })
                log_event({"event": "perm_result", "resp": resp})
                outcome = (resp.get("result") or {}).get("outcome", {})
                chosen = outcome.get("optionId") or outcome.get("outcome") or "none"
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": f"PERM:{chosen}"}
                    }
                })
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
                return

            if "MODE:FS_TEST" in text:
                read_ok = call_client("fs/read_text_file", {"sessionId": sid, "path": "hello.txt", "line": 2, "limit": 2})
                read_escape = call_client("fs/read_text_file", {"sessionId": sid, "path": "../outside-secret.txt"})
                read_symlink = call_client("fs/read_text_file", {"sessionId": sid, "path": "escape_link.txt"})
                write_ok = call_client("fs/write_text_file", {"sessionId": sid, "path": "written.txt", "content": "saved-by-acp"})
                write_symlink = call_client("fs/write_text_file", {"sessionId": sid, "path": "escape_link.txt", "content": "pwned"})
                payload = {
                    "read_ok": read_ok,
                    "read_escape": read_escape,
                    "read_symlink": read_symlink,
                    "write_ok": write_ok,
                    "write_symlink": write_symlink
                }
                log_event({"event": "fs_results", "payload": payload})
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "FS_DONE"}
                    }
                })
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
                return

            if "MODE:TERMINAL_TEST" in text:
                created = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/sh",
                    "args": ["-c", "echo TERMINAL_OK_42"]
                })
                res_obj = {"created": created}
                if "result" in created and created["result"]:
                    tid = created["result"]["terminalId"]
                    waited = call_client("terminal/wait_for_exit", {"sessionId": sid, "terminalId": tid})
                    out = call_client("terminal/output", {"sessionId": sid, "terminalId": tid})
                    rel = call_client("terminal/release", {"sessionId": sid, "terminalId": tid})
                    res_obj.update({"waited": waited, "output": out, "released": rel})
                # Also test kill on a sleeping command
                sleep_created = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/sleep",
                    "args": ["30"]
                })
                if "result" in sleep_created and sleep_created["result"]:
                    stid = sleep_created["result"]["terminalId"]
                    killed = call_client("terminal/kill", {"sessionId": sid, "terminalId": stid})
                    srel = call_client("terminal/release", {"sessionId": sid, "terminalId": stid})
                    res_obj.update({"killed": killed, "sleep_released": srel})
                # Test out-of-workspace cwd refusal
                bad_cwd = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/echo",
                    "args": ["nope"],
                    "cwd": "/tmp"
                })
                res_obj["bad_cwd"] = bad_cwd
                # Test final-component directory symlink escape refusal
                symlink_cwd = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/echo",
                    "args": ["nope"],
                    "cwd": "dir_escape_link"
                })
                res_obj["symlink_cwd"] = symlink_cwd
                # Test disallowed code-injection env var refusal (BASH_ENV / NODE_OPTIONS)
                bad_env = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/echo",
                    "args": ["nope"],
                    "env": [{"name": "BASH_ENV", "value": "/tmp/evil.sh"}]
                })
                res_obj["bad_env"] = bad_env
                # Test process-group kill terminates background descendant spawned by shell
                pg_pid_file = os.path.join(os.getcwd(), "bg_child.pid")
                pg_created = call_client("terminal/create", {
                    "sessionId": sid,
                    "command": "/bin/sh",
                    "args": ["-c", f"/bin/sleep 60 & echo $! > {pg_pid_file}; wait"]
                })
                if "result" in pg_created and pg_created["result"]:
                    pgid_tid = pg_created["result"]["terminalId"]
                    deadline = time.time() + 3.0
                    while time.time() < deadline and not os.path.exists(pg_pid_file):
                        time.sleep(0.02)
                    time.sleep(0.05)
                    pg_killed = call_client("terminal/release", {"sessionId": sid, "terminalId": pgid_tid})
                    res_obj["pg_killed"] = pg_killed
                log_event({"event": "terminal_results", "payload": res_obj})
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "TERM_DONE"}
                    }
                })
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
                return

            if "MODE:SLOW_CANCEL" in text:
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": "Starting slow turn..."}
                    }
                })
                deadline = time.time() + 10.0
                while time.time() < deadline:
                    if active_cancel.is_set():
                        send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "cancelled"}})
                        return
                    time.sleep(0.02)
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
                return

            if "MODE:CRASH_ONCE" in text:
                os._exit(42)

            if "MODE:DUMP_ENV" in text:
                env_dump = {
                    "custom": os.environ.get("ACP_CUSTOM_FLAG"),
                    "unrelated": os.environ.get("CANTRIP_TEST_UNRELATED_SECRET"),
                    "dyld": os.environ.get("DYLD_INSERT_LIBRARIES"),
                    "tab_id": os.environ.get("CANTRIP_TAB_ID")
                }
                log_event({"event": "env_dump", "env": env_dump})
                notify("session/update", {
                    "sessionId": sid,
                    "update": {
                        "sessionUpdate": "agent_message_chunk",
                        "content": {"type": "text", "text": json.dumps(env_dump, sort_keys=True)}
                    }
                })
                send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})
                return

            notify("session/update", {
                "sessionId": sid,
                "update": {
                    "sessionUpdate": "agent_message_chunk",
                    "content": {"type": "text", "text": f"ECHO:{sid}:{text.splitlines()[-1]}"}
                }
            })
            send({"jsonrpc": "2.0", "id": req_id, "result": {"stopReason": "end_turn"}})

        def main():
            global session_counter
            for raw_line in sys.stdin:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    msg = json.loads(line)
                except Exception:
                    continue

                if "method" not in msg and "id" in msg:
                    rid = msg["id"]
                    with pending_lock:
                        entry = pending_responses.get(rid)
                        if entry:
                            entry["result"] = msg.get("result")
                            entry["error"] = msg.get("error")
                            entry["event"].set()
                    continue

                method = msg.get("method")
                req_id = msg.get("id")
                params = msg.get("params") or {}
                log_event({"method": method, "id": req_id})

                if method == "initialize":
                    send({
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "result": {
                            "protocolVersion": 1,
                            "agentCapabilities": {
                                "loadSession": True,
                                "promptCapabilities": {"image": True}
                            },
                            "agentInfo": {"name": "mock-acp", "version": "1.0.0"}
                        }
                    })
                elif method == "session/new":
                    session_counter += 1
                    sid = f"acp-sess-{session_counter}"
                    send({"jsonrpc": "2.0", "id": req_id, "result": {"sessionId": sid}})
                elif method == "session/load":
                    sid = params.get("sessionId", "")
                    if sid.startswith("expired-"):
                        send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32001, "message": "Session expired"}})
                    else:
                        send({"jsonrpc": "2.0", "id": req_id, "result": {}})
                elif method == "session/cancel":
                    active_cancel.set()
                    log_event({"event": "cancelled", "sessionId": params.get("sessionId")})
                elif method == "session/prompt":
                    t = threading.Thread(target=handle_prompt, args=(req_id, params), daemon=True)
                    t.start()
                elif req_id is not None:
                    send({"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Unknown method {method}"}})

        if __name__ == "__main__":
            main()
        """
        try pythonScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        var env = profileEnv
        env["MOCK_ACP_LOG"] = logURL.path

        let store = ACPAgentProfileStore(fileURL: root.appendingPathComponent("acp-profiles.json"))
        let profile = ACPAgentProfile(
            id: profileID,
            name: "Mock ACP",
            executable: "/usr/bin/python3",
            arguments: ["-u", scriptURL.path],
            environment: env
        )
        _ = try store.upsert(profile)
        return MockACPFixture(
            root: root,
            workspace: workspace,
            outsideFile: outsideFile,
            scriptURL: scriptURL,
            logURL: logURL,
            store: store,
            profile: profile
        )
    }

    private var savedAllowActions = true
    private var savedBackend: BackendKind = .copilot
    private var savedACPProfiles: [ACPAgentProfile] = []
    private var savedACPDefaultProfileID = ""

    override func setUp() {
        super.setUp()
        let s = AppSettings.shared
        savedAllowActions = s.allowActions
        savedBackend = s.backend
        savedACPProfiles = s.acpProfiles
        savedACPDefaultProfileID = s.acpDefaultProfileID
    }

    override func tearDown() {
        let s = AppSettings.shared
        s.allowActions = savedAllowActions
        s.backend = savedBackend
        s.acpProfiles = savedACPProfiles
        s.acpDefaultProfileID = savedACPDefaultProfileID
        super.tearDown()
    }

    private func configureSettings(allowActions: Bool) {
        let s = AppSettings.shared
        s.allowActions = allowActions
    }

    private struct RunCapture {
        var text = ""
        var thinking = ""
        var activities: [ToolActivity] = []
        var fileChanges: [ToolFileChange] = []
        var statuses: [String] = []
        var usage: BackendUsage?
        var context: BackendContextUsage?
        var inputRequests: [BackendInputRequest] = []
        var done = false
        var failure: String?
    }

    private func runTurn(
        backend: ACPBackend,
        prompt: String,
        folder: String,
        previousTurns: [ConversationTurn] = [],
        timeout: TimeInterval = 15,
        onInput: ((BackendInputRequest) -> Void)? = nil
    ) -> RunCapture {
        let exp = expectation(description: "ACP turn completes")
        let lock = NSLock()
        var capture = RunCapture()
        var finished = false
        let request = BackendRequest(prompt: prompt, userMessage: prompt, previousTurns: previousTurns)
        backend.send(request, workdir: folder) { event in
            var shouldFulfill = false
            lock.withLock {
                switch event {
                case .textDelta(let s): capture.text += s
                case .thinkingDelta(let s): capture.thinking += s
                case .activity(let a):
                    capture.activities.append(a)
                    for change in a.fileChanges where !capture.fileChanges.contains(where: { $0.id == change.id }) {
                        capture.fileChanges.append(change)
                    }
                case .status(let s): capture.statuses.append(s)
                case .usage(let u): capture.usage = u
                case .context(let c): capture.context = c
                case .inputRequired(let req):
                    capture.inputRequests.append(req)
                    onInput?(req)
                case .done:
                    if !finished {
                        finished = true
                        capture.done = true
                        shouldFulfill = true
                    }
                case .failure(let msg):
                    if !finished {
                        finished = true
                        capture.failure = msg
                        shouldFulfill = true
                    }
                default: break
                }
            }
            if shouldFulfill { exp.fulfill() }
        }
        wait(for: [exp], timeout: timeout)
        return lock.withLock { capture }
    }

    // MARK: - 1. Handshake, Streaming, Tools, Diffs, Plan, Usage & Slash Commands

    func testHandshakeStreamingToolsDiffPlanUsageAndCommands() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)
        let backend = ACPBackend(persistKey: "test-acp-stream-\(UUID().uuidString)", persistsSession: false)
        backend.profileOverride = fx.profile
        defer { backend.terminateProcessForShutdown() }

        let cap = runTurn(backend: backend, prompt: "MODE:STREAM_ALL", folder: fx.workspace.path)
        XCTAssertTrue(cap.done, "Expected .done, got failure: \(cap.failure ?? "nil")")
        XCTAssertNil(cap.failure)
        XCTAssertEqual(cap.text, "Hello from mock ACP!")
        XCTAssertTrue(cap.thinking.contains("Analyzing repository"))
        XCTAssertTrue(cap.activities.contains { $0.id == "tc-edit-1" && $0.state == .succeeded })
        XCTAssertEqual(cap.fileChanges.count, 1)
        XCTAssertEqual(cap.fileChanges.first?.path, "hello.txt")
        XCTAssertTrue(cap.fileChanges.first?.diff.contains("+line2-updated") == true)
        XCTAssertTrue(cap.statuses.contains("Inspect hello.txt"))
        XCTAssertEqual(cap.usage?.inputTokens, 120)
        XCTAssertEqual(cap.usage?.outputTokens, 45)
        XCTAssertEqual(cap.usage?.cachedInputTokens, 30)
        XCTAssertEqual(cap.context?.limit, 200000)
        XCTAssertEqual(backend.availableCommands?.commands.first?["name"] as? String, "review")
        XCTAssertEqual(backend.currentSessionID, "acp-sess-1")
    }

    // MARK: - 2. Permission Gating (allow_once, interactive approve/deny, policy deny, read-only)

    func testPermissionRequestAllowOnceInteractiveApproveDenyPolicyDenyAndReadOnly() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        // 2a. allowActions = true -> selects allow_once (NEVER allow_always)
        configureSettings(allowActions: true)
        let autoBackend = ACPBackend(persistKey: "test-acp-perm-auto-\(UUID().uuidString)", persistsSession: false)
        autoBackend.profileOverride = fx.profile
        defer { autoBackend.terminateProcessForShutdown() }

        let autoCap = runTurn(backend: autoBackend, prompt: "MODE:PERM_SHELL", folder: fx.workspace.path)
        XCTAssertTrue(autoCap.done, "Unexpected failure: \(autoCap.failure ?? "nil")")
        XCTAssertEqual(autoCap.text, "PERM:opt-allow-once", "Must never auto-select allow_always")
        XCTAssertTrue(autoCap.inputRequests.isEmpty)

        // 2b. allowActions = false -> emits BackendInputRequest -> user approves -> allow_once
        configureSettings(allowActions: false)
        let askBackend = ACPBackend(persistKey: "test-acp-perm-ask-\(UUID().uuidString)", persistsSession: false)
        askBackend.profileOverride = fx.profile
        defer { askBackend.terminateProcessForShutdown() }

        let approveCap = runTurn(backend: askBackend, prompt: "MODE:PERM_SHELL", folder: fx.workspace.path) { req in
            try? req.respond(InputRequestAnswer(decision: .approve, text: nil))
        }
        XCTAssertTrue(approveCap.done, "Unexpected failure: \(approveCap.failure ?? "nil")")
        XCTAssertEqual(approveCap.inputRequests.count, 1)
        XCTAssertEqual(approveCap.text, "PERM:opt-allow-once")

        // 2c. allowActions = false -> user denies -> reject_once
        let denyCap = runTurn(backend: askBackend, prompt: "MODE:PERM_SHELL", folder: fx.workspace.path) { req in
            try? req.respond(InputRequestAnswer(decision: .deny, text: nil))
        }
        XCTAssertTrue(denyCap.done, "Unexpected failure: \(denyCap.failure ?? "nil")")
        XCTAssertEqual(denyCap.inputRequests.count, 1)
        XCTAssertEqual(denyCap.text, "PERM:opt-reject-once")

        // 2d. AgentPolicy deny rule -> refused without prompting user + denial activity emitted
        configureSettings(allowActions: true)
        var denyRule = AgentPolicyRule(id: "deny-forbidden", effect: .deny, reason: "Blocked by test policy")
        denyRule.commands = ["rm -rf /tmp/forbidden"]
        autoBackend.policyOverride = AgentPolicyDocument(rules: [denyRule])
        defer { autoBackend.policyOverride = nil }

        let policyCap = runTurn(backend: autoBackend, prompt: "MODE:PERM_SHELL FORBIDDEN_CMD", folder: fx.workspace.path)
        XCTAssertTrue(policyCap.done, "Unexpected failure: \(policyCap.failure ?? "nil")")
        XCTAssertEqual(policyCap.text, "PERM:opt-reject-once")
        XCTAssertTrue(policyCap.inputRequests.isEmpty)
        XCTAssertTrue(policyCap.activities.contains { $0.state == .failed })

        // 2e. Read-only council seat -> fail-closed refusal even when allowActions = true
        let roBackend = ACPBackend(persistKey: "test-acp-perm-ro-\(UUID().uuidString)", readOnly: true, persistsSession: false)
        roBackend.profileOverride = fx.profile
        defer { roBackend.terminateProcessForShutdown() }

        let roCap = runTurn(backend: roBackend, prompt: "MODE:PERM_SHELL", folder: fx.workspace.path)
        XCTAssertTrue(roCap.done, "Unexpected failure: \(roCap.failure ?? "nil")")
        XCTAssertEqual(roCap.text, "PERM:opt-reject-once")
        XCTAssertTrue(roCap.inputRequests.isEmpty)
    }

    // MARK: - 3. Host Filesystem Containment, Symlink Escape Refusal, & Read-Only Refusal

    func testHostFSReadWriteContainmentSymlinkEscapeAndReadOnlyRefusal() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)
        // Create symlink inside workspace pointing outside workspace.
        let escapeLink = fx.workspace.appendingPathComponent("escape_link.txt")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: fx.outsideFile)

        let backend = ACPBackend(persistKey: "test-acp-fs-\(UUID().uuidString)", persistsSession: false)
        backend.profileOverride = fx.profile
        defer { backend.terminateProcessForShutdown() }

        let cap = runTurn(backend: backend, prompt: "MODE:FS_TEST", folder: fx.workspace.path)
        XCTAssertTrue(cap.done, "Unexpected failure: \(cap.failure ?? "nil")")
        XCTAssertEqual(cap.text, "FS_DONE")

        let fsEntry = try XCTUnwrap(fx.readLogEntries().last { ($0["event"] as? String) == "fs_results" })
        let payload = try XCTUnwrap(fsEntry["payload"] as? [String: Any])

        // In-workspace read with line=2, limit=2 succeeds with exact slice.
        let readOK = try XCTUnwrap(payload["read_ok"] as? [String: Any])
        XCTAssertEqual((readOK["result"] as? [String: Any])?["content"] as? String, "line2\nline3")

        // Relative path escape (`../outside-secret.txt`) is blocked.
        let readEscape = try XCTUnwrap(payload["read_escape"] as? [String: Any])
        XCTAssertNotNil(readEscape["error"], "Path traversal outside workspace must fail closed")

        // Symlink pointing outside workspace is blocked (`O_NOFOLLOW` + containment).
        let readSymlink = try XCTUnwrap(payload["read_symlink"] as? [String: Any])
        XCTAssertNotNil(readSymlink["error"], "Symlink read escape must fail closed")

        // In-workspace write succeeds atomically.
        let writeOK = try XCTUnwrap(payload["write_ok"] as? [String: Any])
        XCTAssertNotNil(writeOK["result"])
        XCTAssertEqual(try String(contentsOf: fx.workspace.appendingPathComponent("written.txt"), encoding: .utf8), "saved-by-acp")

        // Symlink overwrite is blocked and outside file remains untouched.
        let writeSymlink = try XCTUnwrap(payload["write_symlink"] as? [String: Any])
        XCTAssertNotNil(writeSymlink["error"], "Symlink overwrite must fail closed")
        XCTAssertEqual(try String(contentsOf: fx.outsideFile, encoding: .utf8), "TOP_SECRET_OUTSIDE_WORKSPACE\n")

        // Read-only seat blocks writes.
        let roBackend = ACPBackend(persistKey: "test-acp-fs-ro-\(UUID().uuidString)", readOnly: true, persistsSession: false)
        roBackend.profileOverride = fx.profile
        defer { roBackend.terminateProcessForShutdown() }
        try FileManager.default.removeItem(at: fx.workspace.appendingPathComponent("written.txt"))

        _ = runTurn(backend: roBackend, prompt: "MODE:FS_TEST", folder: fx.workspace.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fx.workspace.appendingPathComponent("written.txt").path))
    }

    // MARK: - 4. Host Terminal Callbacks (create, wait_for_exit, output, kill, release, containment)

    func testHostTerminalCreateOutputWaitKillReleaseAndContainment() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)
        // Create a directory symlink inside workspace pointing outside workspace (final-component symlink escape test).
        let outsideDir = fx.root.appendingPathComponent("outside_dir", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fx.workspace.appendingPathComponent("dir_escape_link"),
            withDestinationURL: outsideDir
        )

        let backend = ACPBackend(persistKey: "test-acp-term-\(UUID().uuidString)", persistsSession: false)
        backend.profileOverride = fx.profile
        defer { backend.terminateProcessForShutdown() }

        let cap = runTurn(backend: backend, prompt: "MODE:TERMINAL_TEST", folder: fx.workspace.path)
        XCTAssertTrue(cap.done, "Unexpected failure: \(cap.failure ?? "nil")")
        XCTAssertEqual(cap.text, "TERM_DONE")

        let entry = try XCTUnwrap(fx.readLogEntries().last { ($0["event"] as? String) == "terminal_results" })
        let payload = try XCTUnwrap(entry["payload"] as? [String: Any])
        let outResult = try XCTUnwrap((payload["output"] as? [String: Any])?["result"] as? [String: Any])
        XCTAssertTrue((outResult["output"] as? String ?? "").contains("TERMINAL_OK_42"))
        let waitedResult = try XCTUnwrap((payload["waited"] as? [String: Any])?["result"] as? [String: Any])
        XCTAssertEqual((waitedResult["exitCode"] as? NSNumber)?.intValue, 0)
        XCTAssertNotNil((payload["killed"] as? [String: Any])?["result"])
        XCTAssertNotNil((payload["bad_cwd"] as? [String: Any])?["error"], "Out-of-workspace terminal cwd must fail closed")
        XCTAssertNotNil((payload["symlink_cwd"] as? [String: Any])?["error"], "Final-component symlink terminal cwd must fail closed")
        XCTAssertNotNil((payload["bad_env"] as? [String: Any])?["error"], "Disallowed BASH_ENV terminal env must fail closed")

        // Verify process-group kill terminated the background `sleep 60 &` descendant.
        let pidFile = fx.workspace.appendingPathComponent("bg_child.pid")
        if let pidStr = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let bgPID = pid_t(pidStr), bgPID > 0 {
            let deadline = Date().addingTimeInterval(2.5)
            while Darwin.kill(bgPID, 0) == 0 && Date() < deadline {
                usleep(25_000)
            }
            XCTAssertNotEqual(Darwin.kill(bgPID, 0), 0, "Background descendant process must be killed when terminal is released")
        } else {
            XCTFail("Expected background child PID file to be written")
        }
    }

    // MARK: - 5. In-Band `session/cancel` & Clean Next Turn

    func testInBandSessionCancelAndCleanNextTurn() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)

        let backend = ACPBackend(persistKey: "test-acp-cancel-\(UUID().uuidString)", persistsSession: false)
        backend.profileOverride = fx.profile
        defer { backend.terminateProcessForShutdown() }

        let startedExp = expectation(description: "slow turn starts streaming")
        let lock = NSLock()
        var signalledStart = false
        var strayAfterCancel = false

        let slowReq = BackendRequest(prompt: "MODE:SLOW_CANCEL", userMessage: "MODE:SLOW_CANCEL", previousTurns: [])
        backend.send(slowReq, workdir: fx.workspace.path) { event in
            var hitStart = false
            lock.withLock {
                switch event {
                case .textDelta:
                    if !signalledStart { signalledStart = true; hitStart = true }
                    else { strayAfterCancel = true }
                case .done, .failure:
                    strayAfterCancel = true
                default: break
                }
            }
            if hitStart { startedExp.fulfill() }
        }

        wait(for: [startedExp], timeout: 10)
        // interruptTurn() cancels synchronously, silences stale updates, sends in-band session/cancel,
        // and queues any follow-up turn until the cancelled prompt finishes draining.
        XCTAssertTrue(backend.interruptTurn(), "interruptTurn should send in-band session/cancel")

        // Immediately sending the next turn on the same live ACP session waits for drainComplete and succeeds cleanly.
        let followUp = runTurn(backend: backend, prompt: "after-cancel", folder: fx.workspace.path)
        XCTAssertTrue(followUp.done, "Unexpected failure: \(followUp.failure ?? "nil")")
        XCTAssertTrue(followUp.text.contains("after-cancel"))
        XCTAssertFalse(lock.withLock { strayAfterCancel }, "Aborted turn must not leak stray events after interruptTurn()")

        let entries = fx.readLogEntries()
        XCTAssertTrue(entries.contains { ($0["event"] as? String) == "cancelled" })
    }

    // MARK: - 6. Persisted `session/load` Resume & Fallback on Error or Folder Change

    func testSessionLoadResumeAndFallbackOnExpiredSessionOrFolderChange() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)
        let key = "test-acp-resume-\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: "\(key).folder")
            UserDefaults.standard.removeObject(forKey: "\(key).profile")
            UserDefaults.standard.removeObject(forKey: "\(key).seenTurns")
        }

        // First backend instance creates acp-sess-1 and persists it.
        let first = ACPBackend(persistKey: key, persistsSession: true)
        first.profileOverride = fx.profile
        let turn1 = runTurn(backend: first, prompt: "first-turn", folder: fx.workspace.path)
        XCTAssertTrue(turn1.done, "Unexpected failure: \(turn1.failure ?? "nil")")
        XCTAssertEqual(first.currentSessionID, "acp-sess-1")
        first.terminateProcessForShutdown()

        // Fresh backend instance resumes acp-sess-1 via session/load.
        let second = ACPBackend(persistKey: key, persistsSession: true)
        second.profileOverride = fx.profile
        defer { second.terminateProcessForShutdown() }
        let turn2 = runTurn(backend: second, prompt: "second-turn", folder: fx.workspace.path)
        XCTAssertTrue(turn2.done, "Unexpected failure: \(turn2.failure ?? "nil")")
        XCTAssertEqual(second.currentSessionID, "acp-sess-1")
        XCTAssertTrue(fx.readLogEntries().contains { ($0["method"] as? String) == "session/load" })

        // Expired session ID falls back cleanly to session/new.
        let expiredKey = "test-acp-expired-\(UUID().uuidString)"
        defer {
            UserDefaults.standard.removeObject(forKey: expiredKey)
            UserDefaults.standard.removeObject(forKey: "\(expiredKey).folder")
            UserDefaults.standard.removeObject(forKey: "\(expiredKey).profile")
            UserDefaults.standard.removeObject(forKey: "\(expiredKey).seenTurns")
        }
        UserDefaults.standard.set("expired-sess-99", forKey: expiredKey)
        UserDefaults.standard.set(fx.workspace.path, forKey: "\(expiredKey).folder")
        UserDefaults.standard.set(fx.profile.id, forKey: "\(expiredKey).profile")

        let third = ACPBackend(persistKey: expiredKey, persistsSession: true)
        third.profileOverride = fx.profile
        defer { third.terminateProcessForShutdown() }
        let turn3 = runTurn(backend: third, prompt: "after-expired", folder: fx.workspace.path)
        XCTAssertTrue(turn3.done, "Unexpected failure: \(turn3.failure ?? "nil")")
        XCTAssertNotEqual(third.currentSessionID, "expired-sess-99")
        XCTAssertEqual(third.currentSessionID, "acp-sess-1")
    }

    // MARK: - 7. Subprocess Crash Recovery

    func testSubprocessCrashEmitsSingleFailureAndNextTurnRecovers() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }
        configureSettings(allowActions: true)
        let backend = ACPBackend(persistKey: "test-acp-crash-\(UUID().uuidString)", persistsSession: false)
        backend.profileOverride = fx.profile
        defer { backend.terminateProcessForShutdown() }

        let crashed = runTurn(backend: backend, prompt: "MODE:CRASH_ONCE", folder: fx.workspace.path)
        XCTAssertNotNil(crashed.failure, "Expected failure when ACP subprocess exits unexpectedly")
        XCTAssertFalse(crashed.done)

        // Next turn transparently relaunches subprocess and succeeds.
        let recovered = runTurn(backend: backend, prompt: "recovered-ok", folder: fx.workspace.path)
        XCTAssertTrue(recovered.done, "Unexpected failure: \(recovered.failure ?? "nil")")
        XCTAssertTrue(recovered.text.contains("recovered-ok"))
    }

    // MARK: - 8. Child Environment Hygiene & Profile Store Validation / Permissions

    func testChildEnvironmentHygieneAndProfileStoreValidation() throws {
        // Set an unrelated secret in the current process env and ensure it never leaks to ACP subprocess.
        setenv("CANTRIP_TEST_UNRELATED_SECRET", "super-secret-value-do-not-leak", 1)
        defer { unsetenv("CANTRIP_TEST_UNRELATED_SECRET") }

        let fx = try makeFixture(profileEnv: ["ACP_CUSTOM_FLAG": "enabled"])
        defer { fx.cleanup() }
        configureSettings(allowActions: true)

        // Verify store saved acp-profiles.json with 0600 permissions.
        let storeURL = fx.root.appendingPathComponent("acp-profiles.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: storeURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "acp-profiles.json must be mode 0600")

        // Verify validation rejects blocked DYLD_* env keys, empty executable, and broad workingDirectory roots (/ and ~).
        XCTAssertThrowsError(try fx.store.upsert(ACPAgentProfile(
            id: "bad-dyld",
            name: "Bad",
            executable: "/bin/echo",
            environment: ["DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"]
        )))
        XCTAssertThrowsError(try fx.store.upsert(ACPAgentProfile(
            id: "bad-exe",
            name: "NoExe",
            executable: "   "
        )))
        XCTAssertThrowsError(try fx.store.upsert(ACPAgentProfile(
            id: "bad-root-slash",
            name: "BroadRoot",
            executable: "/bin/echo",
            workingDirectory: "/"
        )), "workingDirectory '/' must be rejected")
        XCTAssertThrowsError(try fx.store.upsert(ACPAgentProfile(
            id: "bad-root-home",
            name: "BroadHome",
            executable: "/bin/echo",
            workingDirectory: NSHomeDirectory()
        )), "workingDirectory '~' must be rejected")

        // Verify environmentDigest changes on rotation/removal so launchSignature restarts the ACP subprocess.
        let d1 = ACPAgentProfileStore.environmentDigest(["API_KEY": "v1"])
        let d2 = ACPAgentProfileStore.environmentDigest(["API_KEY": "v2"])
        let d3 = ACPAgentProfileStore.environmentDigest([:])
        XCTAssertNotEqual(d1, d2)
        XCTAssertNotEqual(d2, d3)

        // Verify rotating profile env actually relaunches subprocess with the new value.
        var rotated = fx.profile
        rotated.environment["ACP_CUSTOM_FLAG"] = "rotated-v2"

        // Even if buildChildEnvironment is given a raw profile with DYLD_INSERT_LIBRARIES, it strips it.
        var tampered = fx.profile
        tampered.environment["DYLD_INSERT_LIBRARIES"] = "/tmp/evil.dylib"

        let backend = ACPBackend(persistKey: "test-acp-env-\(UUID().uuidString)", persistsSession: false)
        backend.tabID = UUID()
        backend.profileOverride = tampered
        defer { backend.terminateProcessForShutdown() }

        let cap = runTurn(backend: backend, prompt: "MODE:DUMP_ENV", folder: fx.workspace.path)
        XCTAssertTrue(cap.done, "Unexpected failure: \(cap.failure ?? "nil")")
        let data = try XCTUnwrap(cap.text.data(using: .utf8))
        let dumped = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(dumped["custom"] as? String, "enabled")
        XCTAssertEqual(dumped["tab_id"] as? String, backend.tabID?.uuidString)
        XCTAssertTrue(dumped["unrelated"] is NSNull || dumped["unrelated"] == nil, "Unrelated host secrets must never leak")
        XCTAssertTrue(dumped["dyld"] is NSNull || dumped["dyld"] == nil, "DYLD_INSERT_LIBRARIES must be stripped")

        // Rotating env triggers relaunch with the fresh env value (no stale subprocess secret reuse).
        backend.profileOverride = rotated
        let cap2 = runTurn(backend: backend, prompt: "MODE:DUMP_ENV", folder: fx.workspace.path)
        XCTAssertTrue(cap2.done, "Unexpected failure: \(cap2.failure ?? "nil")")
        let dumped2 = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(cap2.text.utf8)) as? [String: Any])
        XCTAssertEqual(dumped2["custom"] as? String, "rotated-v2")
    }

    // MARK: - 9. Mid-Conversation Backend Switching & Continue-Where-You-Left-Off Continuity

    @MainActor
    func testMidConversationBackendSwitchToAndFromACPContinuesTranscript() throws {
        let fx = try makeFixture()
        defer { fx.cleanup() }

        configureSettings(allowActions: true)
        let settings = AppSettings.shared
        settings.backend = .copilot
        settings.acpProfiles = [fx.profile]
        settings.acpDefaultProfileID = fx.profile.id

        let session = ChatSession()
        session.workdir = fx.workspace.path
        session.acp.persistsSession = false
        session.acp.profileOverride = fx.profile
        defer { session.acp.terminateProcessForShutdown() }

        // Seed prior conversation turns from Copilot before switching mid-thread to ACP.
        session.messages.append(ChatMessage(role: .user, text: "Original Copilot prompt about widget-42"))
        session.messages.append(ChatMessage(role: .assistant, text: "Original Copilot reply confirming widget-42"))

        // Switch tab backend from Copilot -> ACP via per-tab model settings API.
        let initial = session.modelSettingsSnapshot(on: nil)
        XCTAssertEqual(initial.backend, BackendKind.copilot.rawValue)
        XCTAssertTrue(initial.backends.contains { $0.id == BackendKind.acp.rawValue })

        try session.updateModelSettings(nil, revision: initial.revision, backend: .backend(.acp), keepsSelection: true)
        let switched = session.modelSettingsSnapshot(on: nil)
        XCTAssertEqual(session.tabMetadata.backend, .acp)
        XCTAssertEqual(session.effectiveBackendKind, .acp)
        XCTAssertEqual(switched.backend, BackendKind.acp.rawValue)

        // Verify ACPBackend receives prior Copilot turns via ConversationContextBuilder when prompted.
        let prevTurns = [
            ConversationTurn(user: "Original Copilot prompt about widget-42", assistant: "Original Copilot reply confirming widget-42")
        ]
        let turn = runTurn(
            backend: session.acp,
            prompt: "Continue on ACP",
            folder: fx.workspace.path,
            previousTurns: prevTurns
        )
        XCTAssertTrue(turn.done, "Unexpected failure: \(turn.failure ?? "nil")")
        let loggedPrompt = try XCTUnwrap(fx.readLogEntries().last { ($0["event"] as? String) == "prompt" })
        let promptText = loggedPrompt["text"] as? String ?? ""
        XCTAssertTrue(promptText.contains("widget-42"), "Missed prior turns from Copilot must replay into ACP session")
        XCTAssertTrue(promptText.contains("Continue on ACP"))

        // Switch mid-thread from ACP -> Claude Code cleanly.
        try session.updateModelSettings(nil, revision: switched.revision, backend: .backend(.claudeCode), keepsSelection: true)
        let back = session.modelSettingsSnapshot(on: nil)
        XCTAssertEqual(session.tabMetadata.backend, .claudeCode)
        XCTAssertEqual(back.backend, BackendKind.claudeCode.rawValue)
    }
}
