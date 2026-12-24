#!/usr/bin/env python3
"""Plays one backend's recorded wire to Cantrip's real adapter (BackendContractXCTests).

    replay_agent.py claude|codex|agy|local CASE.json LOG.jsonl [the CLI's own arguments]

CASE.json is {"wire": [...], "transcript": path}. Wire entries are sent as they are, except:
{"$await": "steer"} waits for a message sent during the turn, {"$pause": seconds} waits,
{"$exit": status} ends the process mid-turn, {"$transcript": {...}} appends a line to agy's
transcript file, and for the local server {"$http": status, "body": {...}} answers with an error
and {"$nextResponse": true} separates one reply from the next. Everything Cantrip sends is logged.
No network: `local` listens on 127.0.0.1 and prints its port.
"""

import json
import os
import queue
import socket
import sys
import threading
import time

ROLE, CASE, LOG = sys.argv[1:4]
ARGUMENTS = sys.argv[4:]
with open(CASE, encoding="utf-8") as handle:
    CASE = json.load(handle)
WIRE = CASE["wire"]


def log(entry):
    with open(LOG, "a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry) + "\n")


def send(entry):
    sys.stdout.write(json.dumps(entry, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def setting(name):
    """A value from Claude Code's --settings JSON."""
    if "--settings" not in ARGUMENTS:
        return None
    return json.loads(ARGUMENTS[ARGUMENTS.index("--settings") + 1]).get(name)


def as_sent(entry):
    """Claude Code 2.1.356 sends thinking blocks with empty text unless `showThinkingSummaries` is
    on (recorded both ways)."""
    if ROLE != "claude" or setting("showThinkingSummaries") is True:
        return entry
    delta = (entry.get("event") or {}).get("delta") or {}
    if delta.get("type") == "thinking_delta":
        entry = json.loads(json.dumps(entry))
        entry["event"]["delta"]["thinking"] = ""
    return entry


def ask_hook(entry):
    """agy asks Cantrip's PreToolUse hook before a tool runs (`AntigravityHook.runHelper`)."""
    step = entry.get("step_update") or {}
    path = os.environ.get("CANTRIP_AGY_HOOK_SOCKET")
    if ROLE != "agy" or not path or step.get("step_type") != "tool" or step.get("state") != "ACTIVE":
        return
    tool = step["tool_info"]
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.connect(path)
        connection.sendall(json.dumps({"toolCall": {"name": tool["name"], "args": tool["parameters"]}}).encode() + b"\n")
        answer = json.loads(connection.makefile().readline())
    if answer.get("decision") == "deny":
        sys.exit("The hook denied the recorded call: %s" % answer.get("reason"))


def play(steered):
    for entry in WIRE:
        if "$await" in entry:
            if not steered.wait(30):
                os._exit(3)
        elif "$pause" in entry:
            time.sleep(entry["$pause"])
        elif "$exit" in entry:
            sys.stdout.flush()
            os._exit(entry["$exit"])
        elif "$transcript" in entry:
            with open(CASE["transcript"], "a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry["$transcript"]) + "\n")
        else:
            ask_hook(entry)
            send(as_sent(entry))


def cli():
    steered = threading.Event()
    started = False
    log({"arguments": ARGUMENTS})
    for line in sys.stdin:
        if not line.strip():
            continue
        message = json.loads(line)
        log(message)
        if ROLE == "codex":
            method, request = message.get("method"), message.get("id")
            if request is None or not method:
                continue
            reply = {}
            if method in ("thread/start", "thread/resume"):
                reply = {"thread": {"id": "thread-1"}}
            elif method == "turn/start":
                reply = {"turn": {"id": "turn-1", "status": "inProgress"}}
            elif method == "turn/steer":
                reply = {"turnId": "turn-1"}
            send({"id": request, "result": reply})
            opens, steers = method == "turn/start", method == "turn/steer"
        else:
            is_user = message.get("type") == "user" or message.get("event") == "user"
            opens, steers = is_user and not started, is_user and started
        if steers:
            steered.set()
        if opens and not started:
            started = True
            threading.Thread(target=play, args=(steered,), daemon=True).start()


def local():
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    replies = queue.Queue()
    reply = []
    for entry in WIRE:
        if "$nextResponse" in entry:
            replies.put(reply)
            reply = []
        else:
            reply.append(entry)
    replies.put(reply)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            log(body)
            entries = replies.get(timeout=10)
            if "$http" in entries[0]:
                data = json.dumps(entries[0]["body"]).encode()
                self.send_response(entries[0]["$http"])
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
                return
            wants_usage = (body.get("stream_options") or {}).get("include_usage") is True
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for entry in entries:
                if isinstance(entry, dict) and "$pause" in entry:
                    time.sleep(entry["$pause"])
                    continue
                if isinstance(entry, dict) and "usage" in entry and not wants_usage:
                    continue
                text = entry if isinstance(entry, str) else json.dumps(entry)
                self.wfile.write(("data: %s\n\n" % text).encode())
                self.wfile.flush()

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_address[1], flush=True)
    # Ends with the test: its end of this pipe closes when the test is done or gone.
    threading.Thread(target=server.serve_forever, daemon=True).start()
    sys.stdin.read()


local() if ROLE == "local" else cli()
