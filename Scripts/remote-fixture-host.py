#!/usr/bin/env python3
"""A loopback Mac with Home and one tab, the base of action-card-fixture-host.py.

Home has 20 exchanges: the first read shows the last five, `?before=` the rest. The tab has 18. The event stream
sends the current state once, then keepalives, so a change reaches the app through its next read.
"""
from __future__ import annotations

import json
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler
from typing import Any

HOME_ID = "00000000-0000-4000-8000-000000000001"
TAB_ID = "00000000-0000-4000-8000-000000000002"
SEQ = 10
TAB_REVISION = "tab-rev-1"


def _msg_id(kind: int, idx: int) -> str:
    return f"10000000-0000-0000-{kind:04d}-{idx:012d}"


def _build_initial_exchanges(total: int = 20) -> list[dict[str, Any]]:
    base_ts = time.time() - 3600
    messages: list[dict[str, Any]] = []
    for i in range(1, total + 1):
        t0 = base_ts + i * 60
        messages.append(
            {
                "id": _msg_id(1, i),
                "role": "user",
                "text": f"Prompt {i}: verify transcript scroll step {i}",
                "thinking": "",
                "activities": [],
                "createdAt": t0,
            }
        )
        messages.append(
            {
                "id": _msg_id(2, i),
                "role": "assistant",
                "text": (
                    f"Reply {i}: Verified **step {i}** in `CantripTranscriptCollectionView`.\n\n"
                    f"- Kept cached row heights aligned for exchange {i}\n"
                    f"- Preserved reading position across 120Hz scrolling and pagination."
                ),
                "thinking": "",
                "activities": [],
                "createdAt": t0 + 2,
                "completedAt": t0 + 5,
            }
        )
    return messages


def _build_tab_exchanges(total: int = 18) -> list[dict[str, Any]]:
    base_ts = time.time() - 7200
    messages: list[dict[str, Any]] = []
    for i in range(1, total + 1):
        t0 = base_ts + i * 90
        messages.append(
            {
                "id": _msg_id(3, i),
                "role": "user",
                "text": f"Tab prompt {i}: inspect cold scroll stability {i}",
                "thinking": "",
                "activities": [],
                "createdAt": t0,
            }
        )
        # Alternate tall multi-paragraph replies and compact 1-line replies so cold height
        # estimates differ sharply from actual measured UIHostingConfiguration cell heights.
        if i % 2 == 0:
            reply_text = (
                f"### Tab Reply {i}: Detailed Cold-Cache Height Variance Check\n\n"
                f"Verifying that opening a project tab and **immediately scrolling upward** through "
                f"previously unmeasured cells produces zero snap-to-bottom or back-and-forth jumps.\n\n"
                f"- Row {i} intentionally spans multiple paragraphs, bullets, and `inline_code` blocks\n"
                f"- Measured height exceeds the rough initial placeholder estimate by >200 pt\n"
                f"- Self-sizing compensation absorbs the delta upward while keeping lower rows locked\n\n"
                f"```swift\n"
                f"let step = {i}\n"
                f"// Cold self-sizing must never flip followsBottom back to true mid-drag.\n"
                f"```\n\n"
                f"Summary paragraph for tab exchange {i}: continuous 120Hz scrolling preserved."
            )
        else:
            reply_text = f"Tab reply {i}: OK."
        messages.append(
            {
                "id": _msg_id(4, i),
                "role": "assistant",
                "text": reply_text,
                "thinking": "",
                "activities": [],
                "createdAt": t0 + 2,
                "completedAt": t0 + 6,
            }
        )
    return messages


class FixtureState:
    def __init__(self, token: str) -> None:
        self.token = token
        self.lock = threading.Lock()
        self.all_messages = _build_initial_exchanges()
        self.tab_messages = _build_tab_exchanges()
        self.recent_start_index = len(self.all_messages) - 10  # Exchanges 16..20 initially
        self.rev_counter = 1

    def _next_rev_locked(self) -> str:
        self.rev_counter += 1
        return f"home-rev-{self.rev_counter}"

    @property
    def history_revision(self) -> str:
        return f"home-rev-{self.rev_counter}"

    def home_summary_locked(self) -> dict[str, Any]:
        return {
            "id": HOME_ID,
            "title": "Cantrip Home",
            "workdir": "/tmp",
            "isStreaming": False,
            "canResume": False,
            "councilMode": False,
            "queuedCount": 0,
            "isLocked": True,
            "isCantripHome": True,
            "backend": "Copilot",
            "supportsSSE": True,
            "supportsPagedHistory": True,
            "supportsSeqSync": True,
            "supportsAutoDelivery": True,
            "supportsMessageReplies": True,
            "historyRevision": self.history_revision,
            "historyStartID": self.all_messages[0]["id"],
            "latestSeq": SEQ,
            "status": None,
        }

    def tab_summary_locked(self) -> dict[str, Any]:
        return {
            "id": TAB_ID,
            "title": "Cantrip",
            "workdir": "/tmp/cantrip",
            "isStreaming": False,
            "canResume": False,
            "councilMode": False,
            "queuedCount": 0,
            "isLocked": False,
            "backend": "Copilot",
            "supportsSSE": True,
            "supportsPagedHistory": True,
            "supportsSeqSync": True,
            "historyRevision": TAB_REVISION,
            "historyStartID": self.tab_messages[0]["id"],
            "latestSeq": SEQ,
            "status": None,
            "supportsInputRequests": True,
            "supportsChatInputReplies": True,
            "pendingInputCount": 0,
            "pendingInputs": [],
        }

    def tab_detail_locked(self, after_id: str | None, after_seq: str | None) -> dict[str, Any]:
        summary = self.tab_summary_locked()
        summary["messages"] = self.tab_messages
        summary["hasOlderMessages"] = False
        if after_id and after_seq and after_seq.isdecimal() and int(after_seq) <= SEQ:
            index = next((i for i, m in enumerate(self.tab_messages) if m["id"] == after_id), None)
            if index is not None:
                summary.update(isDelta=True, deltaAnchorID=after_id, afterSeq=int(after_seq),
                               messages=self.tab_messages[index:])
                if index > 0:
                    summary["previousMessageID"] = self.tab_messages[index - 1]["id"]
        return {"session": summary}

    def session_detail_locked(
        self,
        *,
        before: str | None = None,
        after_message_id: str | None = None,
    ) -> dict[str, Any]:
        summary = self.home_summary_locked()
        if before:
            cut = next((i for i, m in enumerate(self.all_messages) if m["id"] == before), None)
            if cut is None:
                return {"error": "unknown cursor"}
            page = self.all_messages[:cut]
            summary["messages"] = page
            summary["hasOlderMessages"] = False
            return {"session": summary}

        recent = self.all_messages[self.recent_start_index :]
        if after_message_id:
            idx = next((i for i, m in enumerate(recent) if m["id"] == after_message_id), None)
            if idx is not None:
                summary["isDelta"] = True
                summary["deltaAnchorID"] = recent[idx]["id"]
                summary["previousMessageID"] = recent[idx - 1]["id"] if idx > 0 else self.all_messages[self.recent_start_index - 1]["id"]
                summary["messages"] = recent[idx:]
                summary["hasOlderMessages"] = True
                return {"session": summary}

        summary["messages"] = recent
        summary["hasOlderMessages"] = self.recent_start_index > 0
        summary["previousMessageID"] = (
            self.all_messages[self.recent_start_index - 1]["id"] if self.recent_start_index > 0 else None
        )
        return {"session": summary}


def make_handler(state: FixtureState):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_json(self, obj: dict[str, Any], status: int = 200) -> None:
            raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(raw)

        def _authorized(self) -> bool:
            auth = self.headers.get("Authorization", "")
            return auth == f"Bearer {state.token}"

        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            if length > 0:
                self.rfile.read(length)
            if not self._authorized():
                self._send_json({"error": "unauthorized"}, status=401)
                return
            self._send_json({"ok": True})

        def do_GET(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            path = parsed.path

            if not self._authorized():
                self._send_json({"error": "unauthorized"}, status=401)
                return

            if path in ("/api/v1/home/events", f"/api/v1/sessions/{HOME_ID}/events", f"/api/v1/sessions/{TAB_ID}/events"):
                self._serve_sse(path == f"/api/v1/sessions/{TAB_ID}/events")
                return

            if path == "/api/v1/sessions":
                with state.lock:
                    self._send_json(
                        {
                            "sessions": [state.tab_summary_locked()],
                            "home": state.home_summary_locked(),
                            "sections": [],
                            "supportsTabSections": False,
                            "tasksRevision": "t1",
                            "artifactsRevision": "a1",
                            "viewsRevision": "v1",
                            "spacesRevision": "s1",
                            "goalsRevision": "g1",
                            "decisionsRevision": "d1",
                            "leasesRevision": "l1",
                            "liveCardsRevision": "lc1",
                        }
                    )
                return

            if path == f"/api/v1/sessions/{TAB_ID}":
                rev = (qs.get("revision") or [None])[0]
                with state.lock:
                    if rev == TAB_REVISION:
                        self._send_json({"unchanged": True})
                        return
                    payload = state.tab_detail_locked((qs.get("afterMessageID") or [None])[0],
                                                      (qs.get("afterSeq") or [None])[0])
                self._send_json(payload)
                return

            if path in ("/api/v1/home", f"/api/v1/sessions/{HOME_ID}"):
                before = (qs.get("before") or [None])[0]
                rev = (qs.get("revision") or [None])[0]
                after_id = (qs.get("afterMessageID") or [None])[0]
                with state.lock:
                    if not before and rev and rev == state.history_revision:
                        self._send_json({"unchanged": True})
                        return
                    payload = state.session_detail_locked(before=before, after_message_id=after_id)
                self._send_json(payload)
                return

            if path == "/api/v1/home/tasks":
                self._send_json({"tasks": [], "revision": "t1", "supportsReordering": True, "supportsViews": True})
                return
            if path == "/api/v1/home/artifacts":
                self._send_json({"artifacts": [], "revision": "a1", "supportsDownloads": True})
                return
            if path == "/api/v1/home/views":
                self._send_json({"views": [], "revision": "v1"})
                return
            if path == "/api/v1/home/spaces":
                self._send_json({"spaces": [], "revision": "s1"})
                return
            if path == "/api/v1/home/goals":
                self._send_json({"goals": [], "revision": "g1"})
                return
            if path == "/api/v1/home/decisions":
                self._send_json({"decisions": [], "pendingCount": 0, "revision": "d1"})
                return
            if path == "/api/v1/home/leases":
                self._send_json({"leases": [], "definitions": [], "revision": "l1"})
                return
            if path == "/api/v1/home/upcoming":
                self._send_json({"items": [], "revision": "u1"})
                return
            if path == "/api/v1/live-status":
                self._send_json({"tabs": [], "streaming": False})
                return
            self._send_json({"ok": True})

        def _serve_sse(self, tab: bool) -> None:
            with state.lock:
                last = (state.tab_messages if tab else state.all_messages)[-1]
                status = {
                    "sessionID": TAB_ID if tab else HOME_ID,
                    "isStreaming": False,
                    "queuedCount": 0,
                    "historyRevision": TAB_REVISION if tab else state.history_revision,
                    "latestSeq": SEQ,
                    "latestMessageID": last["id"],
                    "latestTextLength": len(last["text"]),
                }
            self.close_connection = True
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                self.wfile.write(f"id: {SEQ}\nevent: status\ndata: {json.dumps(status, separators=(',', ':'))}\n\n".encode())
                while True:
                    self.wfile.flush()
                    time.sleep(5)
                    self.wfile.write(b": keepalive\n\n")
            except OSError:
                pass

    return Handler
