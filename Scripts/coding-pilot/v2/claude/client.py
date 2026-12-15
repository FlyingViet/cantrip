#!/usr/bin/python3 -I
"""Claude Code trial transport. Only aggregate event measurements leave the temporary home."""

import json
import math
import os
import subprocess
import sys
import time
from pathlib import Path

MODEL = "claude-sonnet-5-5"
EFFORT = "medium"
TOOL_NAMES = {"mcp__fixture__" + k for k in ("files", "read", "write", "check", "sample")}
BASE = ("Solve the synthetic coding task in this repository using only the fixture tools. "
        "fixture.check with path ./check runs the example. Use fixture.sample for other JSON inputs. "
        "Do not use a network, outside resources or human assistance.")
SYSTEM_KEYS = ("HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "SHELL", "__CF_USER_TEXT_ENCODING", "TERM",
               "XPC_SERVICE_NAME", "XPC_FLAGS")


def environment(source):
    return {**{k: source[k] for k in SYSTEM_KEYS if k in source},
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CLAUDE_CODE_DISABLE_AUTO_MEMORY": "1",
            "DISABLE_AUTOUPDATER": "1", "DISABLE_TELEMETRY": "1", "DISABLE_ERROR_REPORTING": "1"}


def flags():
    return ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
            "--include-partial-messages", "--setting-sources", "", "--strict-mcp-config", "--no-chrome",
            "--no-session-persistence", "--tools", "", "--permission-mode", "dontAsk",
            "--permission-prompts", "none", "--model", MODEL, "--effort", EFFORT,
            "--settings", json.dumps({"disableAllHooks": True, "autoMemoryEnabled": False,
                                      "claudeMdExcludes": ["**/CLAUDE.md", "**/CLAUDE.local.md"]})]


def validate_quota(usage):
    if usage.get("subscription_type") != "max" or usage.get("rate_limits_available") is not True:
        raise RuntimeError("Claude Max usage unavailable")
    limits = usage.get("rate_limits") or {}
    extra = limits.get("extra_usage") or {}
    if (extra.get("is_enabled") is not False or extra.get("credits_can_pay") not in ("no", False)
            or (limits.get("spend") or {}).get("enabled") is not False):
        raise RuntimeError("Paid usage disabled state not confirmed")
    used = []
    def add(value):
        if type(value) not in (float, int) or not math.isfinite(value) or not 0 <= value <= 100:
            raise RuntimeError("Invalid usage window")
        used.append(value)
    for key in ("five_hour", "seven_day"):
        add((limits.get(key) or {}).get("utilization"))
    for window in limits.values():
        if isinstance(window, dict) and "utilization" in window and window is not extra:
            if window.get("locked_reason"):
                raise RuntimeError("Claude subscription window locked")
            add(window.get("utilization_precise") if window.get("utilization_precise") is not None else window["utilization"])
    for item in (limits.get("limits") or []) + (limits.get("model_scoped") or []):
        add(item.get("percent_precise") if item.get("percent_precise") is not None else item.get("percent"))
    if max(used) >= 95:
        raise RuntimeError("Claude subscription at 95% stop threshold")
    return used[:2]


def preflight(binary, work, env):
    login = subprocess.run([binary, "auth", "status", "--json"], cwd=work, env=env,
                           capture_output=True, timeout=20)
    account = json.loads(login.stdout)
    if login.returncode or account.get("loggedIn") is not True or account.get("authMethod") != "claude.ai" or \
            account.get("apiProvider") != "firstParty" or account.get("subscriptionType") != "max":
        raise RuntimeError("First-party Claude Max login unavailable")
    data = "".join(json.dumps(dict(type="control_request", request_id=name, request=dict(subtype=name))) + "\n"
                   for name in ("initialize", "get_usage"))
    p = subprocess.run([binary, *flags()], input=data, cwd=work, env=env, text=True, capture_output=True, timeout=35)
    responses = {}
    for line in p.stdout.splitlines():
        item = json.loads(line)
        if item.get("type") == "control_response":
            r = item["response"]
            if r.get("subtype") == "success":
                responses[r["request_id"]] = r["response"]
    init = responses.get("initialize", {})
    if p.returncode or init.get("account", {}).get("apiProvider") != "firstParty" or \
            init.get("current_permission_mode") != "dontAsk" or not any(
                m.get("resolvedModel") == MODEL and EFFORT in m.get("supportedEffortLevels", [])
                for m in init.get("models", [])):
        raise RuntimeError("Claude model, provider, permissions or effort unavailable")
    return validate_quota(responses.get("get_usage", {}))


def stream_command(binary, work, guidance):
    server = {"mcpServers": {"fixture": {"command": "/usr/bin/python3",
              "args": ["-ISB", str(Path(__file__).with_name("tools.py")), str(work)]}}}
    return [binary, *flags(), "--mcp-config", json.dumps(server), "--allowedTools", ",".join(sorted(TOOL_NAMES)),
            "--system-prompt", BASE + ("\n" + guidance if guidance else "")]


def message(text):
    return (json.dumps(dict(type="user", message=dict(role="user", content=text))) + "\n").encode()


def elapsed(start):
    return round(1000 * (time.monotonic() - start))


class Events:
    def __init__(self):
        self.start = time.monotonic()
        self.active = set()
        self.first = None
        self.opened = None
        self.tool_ms = 0
        self.tools = 0
        self.compacted = False

    def update(self, obj):
        kind = obj.get("type")
        if kind == "system" and obj.get("subtype") == "init":
            if obj.get("model") != MODEL or set(obj.get("tools", [])) != TOOL_NAMES or \
                    obj.get("permissionMode") != "dontAsk":
                raise RuntimeError("unexpected-model-or-toolset")
        if kind == "system" and obj.get("subtype") == "compact_boundary":
            self.compacted = True
        if kind == "rate_limit_event":
            info = obj.get("rate_limit_info", {})
            if info.get("status") == "rejected" or info.get("isUsingOverage"):
                raise RuntimeError("subscription-limit")
        if kind == "stream_event" and self.first is None:
            if obj.get("event", {}).get("delta", {}).get("type") in ("text_delta", "thinking_delta"):
                self.first = elapsed(self.start)
        if kind == "assistant":
            msg = obj["message"]
            if obj.get("error") or msg.get("model") not in (MODEL, "<synthetic>"):
                raise RuntimeError("model-or-provider-error")
            for block in msg.get("content", []):
                if block["type"] == "tool_use":
                    if block["name"] not in TOOL_NAMES:
                        raise RuntimeError("unexpected-tool")
                    if not self.active:
                        self.opened = time.monotonic()
                    self.active.add(block["id"])
                    self.tools += 1
        if kind == "user":
            for block in obj.get("message", {}).get("content", []):
                if isinstance(block, dict) and block.get("tool_use_id") in self.active:
                    self.active.remove(block["tool_use_id"])
                    if not self.active:
                        self.tool_ms += elapsed(self.opened)
        if kind != "result":
            return None
        if obj.get("is_error") or obj.get("subtype") != "success":
            raise RuntimeError("backend-error")
        usage = obj.get("usage") or {}
        models = set(obj.get("modelUsage") or {})
        if models - {MODEL}:
            raise RuntimeError("model-fallback")
        keys = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"]
        if not self.compacted and (not models or not all(type(usage.get(k)) is int for k in keys)):
            raise RuntimeError("missing-usage")
        return dict(input=sum(usage.get(k, 0) for k in keys[:3]), cached=usage.get(keys[2], 0),
                    output=usage.get(keys[3], 0), tools=self.tools, calls=obj.get("num_turns", 0),
                    requests=len(obj.get("permission_denials", [])), approvals=0, backendMS=elapsed(self.start),
                    toolMS=self.tool_ms, firstTokenMS=self.first, compacted=self.compacted,
                    claimed=obj.get("result", "").strip().splitlines()[-1:] == ["STATUS: DONE"])


def relay(home, native, guidance):
    # Auth stays in the installed CLI. The model only sees the allowlisted fixture server.
    work = Path.cwd().resolve()
    launch = json.loads((home / "launch.json").read_text())
    plan = json.loads((home / "plan.json").read_text())
    cmd = stream_command(launch["binary"], work, guidance)
    steps = [plan["first"]] + (["/compact"] if plan["compact"] else []) + [plan["second"]]
    samples = []
    events = Events()
    init_seen = False
    steered = False
    proc = subprocess.Popen(cmd, cwd=work, env=environment(launch["env"]),
                            stdin=subprocess.PIPE if native else sys.stdin.buffer,
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if native:
            proc.stdin.write(message(steps.pop(0)))
            proc.stdin.flush()
        for line in proc.stdout:
            obj = json.loads(line)
            if obj.get("type") == "system" and obj.get("subtype") == "init":
                init_seen = True
            result = events.update(obj)
            if native and plan["steer"] and not steps and not steered and events.tools:
                proc.stdin.write(message(plan["steer"]))
                proc.stdin.flush()
                steered = True
            if result is not None:
                if not init_seen:
                    raise RuntimeError("missing-init")
                samples.append(result)
                (home / "events.json").write_text(json.dumps(dict(samples=samples, steered=steered)))
                events = Events()
                if native:
                    if not steps:
                        return
                    proc.stdin.write(message(steps.pop(0)))
                    proc.stdin.flush()
            if not native:
                sys.stdout.buffer.write(line)
                sys.stdout.buffer.flush()
        raise RuntimeError("early-cli-exit")
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    import signal
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    home = Path(os.environ["CFFIXED_USER_HOME"])
    if os.environ.get("CANTRIP_CLAUDE_MATCHED") != "subscription-only" or not (home / "launch.json").is_file():
        raise SystemExit("Only run from the isolated Claude controller")
    native = sys.argv[1:] == ["native"]
    try:
        if not native:
            if ("--resume" in sys.argv or "--mcp-config" in sys.argv or "--permission-mode" not in sys.argv
                    or sys.argv[sys.argv.index("--permission-mode")+1] != "dontAsk"
                    or sys.argv[sys.argv.index("--effort")+1] != EFFORT
                    or sys.argv[sys.argv.index("--model")+1] != MODEL):
                raise RuntimeError("launch-contract")
        relay(home, native, "" if native else sys.argv[sys.argv.index("--system-prompt")+1])
    except RuntimeError as exc:
        (home / "stop").write_text(str(exc))
        raise SystemExit(1)
