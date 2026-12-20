#!/usr/bin/env python3
"""Loopback SSE + Paged History fixture host for CantripStreamingSmoothnessUITests.

Serves Cantrip Home over loopback HTTP with:
- 20 total exchanges (initial recent window shows exchanges 16..20; `?before=` returns 1..15)
- Real SSE streaming (`/api/v1/home/events`) triggered via `POST /api/v1/qa/start-stream`
- Live token-by-token `textDelta` chunks (>1.8 KB rich Markdown + fenced `cantrip-delegate` & `card` JSON)
- Post-turn protocol stripping (shorter finalized text) + attached structured delegation & smart card + `turnComplete`
"""
from __future__ import annotations

import argparse
import json
import os
import queue
import sys
import threading
import uuid
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

HOME_ID = "00000000-0000-4000-8000-000000000001"
TAB_ID = "00000000-0000-4000-8000-000000000002"
STREAM_USER_ID = "20000000-0000-0000-0000-000000000101"
STREAM_ASSISTANT_ID = "20000000-0000-0000-0000-000000000102"
STREAM2_USER_ID = "20000000-0000-0000-0000-000000000201"
STREAM2_ASSISTANT_ID = "20000000-0000-0000-0000-000000000202"
HANDOFF_ID = "20000000-0000-0000-0000-000000000203"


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


def _stream_chunks() -> tuple[list[str], str]:
    clean_body = (
        "## Live Streaming Rollout Verification\n\n"
        "Testing real token-by-token **SSE streaming** over loopback while the user reads and drags the chat:\n\n"
        "- **Stale-while-revalidate Markdown:** Keeps rendered rich prefixes intact past `512` bytes so cell height never bounces.\n"
        "- **Zero scroll fighting:** Incoming tokens append cleanly downward whenever a finger touches or drags upward.\n"
        "- **Deterministic virtualization:** `UICollectionView` mounts only visible bubbles while caching measured heights.\n\n"
        "### Detailed Throughput Notes\n\n"
        "Each incoming chunk appends cleanly to the tail message without triggering pre-flush double layouts or "
        "yanking `contentOffset.y` away from the reader. Even across long multi-paragraph technical summaries with "
        "`inline_code`, **bold highlights**, and bulleted checklists, scrolling remains smooth at 60–120Hz.\n\n"
        "### Cross-Platform Client Verification\n\n"
        "- **iPhone & iPhone Duo (folded / unfolded):** Native UIKit `UICollectionView` with binary-search vertical layout and synchronous prepend offset anchoring keeps reading position locked within `0.0 pt`.\n"
        "- **macOS Home Window & Web Remote:** Parity streaming coalescer and hidden protocol fence stripping keep live responses crisp without leaking raw tool/card payloads.\n"
        "- **Automated Visual & Frame Enforcement:** `cantrip sim watch` analyzes 60fps simulator video for flicker, scroll jumps, reversals, and blank frames alongside `CADisplayLink` + RunLoop telemetry.\n\n"
        "Continuing verification across folded iPhone, unfolded iPhone Duo, iPad, macOS Home Window, and Web Remote "
        "to confirm consistent anchor stability and crisp post-turn card rendering.\n\n"
        "Streamed reply complete — Option A queued cleanly."
    )
    hidden_protocol = (
        "\n\n```cantrip-delegate\n"
        f'{{"tabID":"{TAB_ID}","summary":"Option A UIKit smoothness check"}}\n'
        "```\n\n"
        "```card\n"
        '{"title":"Smoothness check card","blocks":[{"type":"keyValue","rows":[{"key":"Status","value":"Verified"}]}]}\n'
        "```"
    )
    full_raw = clean_body + hidden_protocol
    # Split into ~75 realistic token chunks (~32 chars each, ~6.4s total stream at 85ms/chunk)
    chunk_size = 32
    chunks = [full_raw[i : i + chunk_size] for i in range(0, len(full_raw), chunk_size)]
    return chunks, clean_body


class FixtureState:
    def __init__(self, token: str, chunk_delay_s: float = 0.055, tab_exchanges: int = 18) -> None:
        self.token = token
        self.chunk_delay_s = chunk_delay_s
        self.lock = threading.Lock()
        self.all_messages = _build_initial_exchanges(20)
        self.tab_messages = _build_tab_exchanges(max(1, tab_exchanges))
        self.tab_is_streaming = False
        self.tab_rev_counter = 1
        self.tab_seq = 10
        self.tab_connections = 0
        self.reconnecting = False
        self.tab_last_event_id = None
        self.recovered_delta = False
        self.recent_start_index = len(self.all_messages) - 10  # Exchanges 16..20 initially
        self.seq = 10
        self.rev_counter = 1
        self.is_streaming = False
        self.stream_started = False
        self.stream_finished = False
        self.stream2_started = False
        self.stream2_finished = False
        self.older_pages_served = 0
        self.sse_subscribers: list[queue.Queue[str | None]] = []
        self.tab_inputs: list[dict[str, Any]] = []
        self.asked_at: float | None = None
        self.tab_fetches_after_ask: list[float] = []

    def _next_seq_locked(self) -> int:
        self.seq += 1
        return self.seq

    def _next_rev_locked(self) -> str:
        self.rev_counter += 1
        return f"smooth-rev-{self.rev_counter}"

    @property
    def history_revision(self) -> str:
        return f"smooth-rev-{self.rev_counter}"

    def broadcast_locked(self, event_name: str, payload: dict[str, Any], event_id: int | None = None) -> None:
        lines: list[str] = []
        if event_id is not None:
            lines.append(f"id: {event_id}")
        lines.append(f"event: {event_name}")
        lines.append(f"data: {json.dumps(payload, separators=(',', ':'))}")
        frame = "\n".join(lines) + "\n\n"
        dead: list[queue.Queue[str | None]] = []
        for q in self.sse_subscribers:
            try:
                q.put_nowait(frame)
            except Exception:
                dead.append(q)
        for q in dead:
            if q in self.sse_subscribers:
                self.sse_subscribers.remove(q)

    def home_summary_locked(self) -> dict[str, Any]:
        return {
            "id": HOME_ID,
            "title": "Cantrip Home",
            "workdir": "/tmp",
            "isStreaming": self.is_streaming,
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
            "latestSeq": self.seq,
            "status": "Streaming verification…" if self.is_streaming else None,
        }

    def tab_summary_locked(self) -> dict[str, Any]:
        return {
            "id": TAB_ID,
            "title": "Cantrip",
            "workdir": "/tmp/cantrip",
            "isStreaming": self.tab_is_streaming,
            "canResume": False,
            "councilMode": False,
            "queuedCount": 0,
            "isLocked": False,
            "backend": "Copilot",
            "supportsSSE": True,
            "supportsPagedHistory": True,
            "supportsSeqSync": True,
            "historyRevision": f"tab-rev-{self.tab_rev_counter}",
            "historyStartID": self.tab_messages[0]["id"],
            "latestSeq": self.tab_seq,
            "status": ("Waiting for your input" if self.tab_inputs
                       else "Sending to Cantrip…" if self.tab_is_streaming else None),
            "supportsInputRequests": True,
            "supportsChatInputReplies": True,
            "pendingInputCount": len(self.tab_inputs),
            "pendingInputs": self.tab_inputs,
        }

    def broadcast_tab_status_locked(self) -> None:
        summary = self.tab_summary_locked()
        self.broadcast_locked("sessionsStatus", {"sessions": [{
            key: summary[key] for key in ("id", "isStreaming", "queuedCount", "pendingInputCount",
                                          "historyRevision", "latestSeq", "status")
        } | {"isWaiting": False, "activeWaitCount": 0}]})

    def clear_tab_inputs(self) -> None:
        """The question was answered elsewhere (another device): it closes on every client."""
        with self.lock:
            self.tab_inputs = []
            self.tab_is_streaming = False
            self.tab_rev_counter += 1
            self.broadcast_tab_status_locked()

    def ask_on_tab(self) -> str:
        """Opens an agent question on the tab the way the Mac does: the question lands in the tab's
        detail, and SSE clients hear only the tab's new pendingInputCount via `sessionsStatus`."""
        with self.lock:
            question_id = str(uuid.uuid4()).upper()
            self.tab_inputs.append({
                "id": question_id, "kind": "question", "source": "Claude Code",
                "title": "Your answer is needed", "detail": "OK to restart Studio now?",
                "choices": ["Restart now (Recommended)", "Not yet"], "allowsFreeform": True,
                "expiresAt": time.time() + 30 * 86400,
            })
            self.tab_is_streaming = True
            self.tab_rev_counter += 1
            self.asked_at = time.time()
            self.tab_fetches_after_ask = []
            self.broadcast_tab_status_locked()
            return question_id

    def tab_detail_locked(self, after_id: str | None, after_seq: str | None) -> dict[str, Any]:
        summary = self.tab_summary_locked()
        summary["messages"] = self.tab_messages
        summary["hasOlderMessages"] = False
        if after_id and after_seq and after_seq.isdecimal() and int(after_seq) <= self.tab_seq:
            index = next((i for i, m in enumerate(self.tab_messages) if m["id"] == after_id), None)
            if index is not None:
                summary.update(isDelta=True, deltaAnchorID=after_id, afterSeq=int(after_seq),
                               messages=self.tab_messages[index:])
                if index > 0:
                    summary["previousMessageID"] = self.tab_messages[index - 1]["id"]
                if self.tab_last_event_id and after_id == self.tab_messages[-1]["id"] and int(after_seq) < self.tab_seq:
                    self.recovered_delta = True
        return {"session": summary}

    def set_tab_thinking(self, active: bool) -> None:
        with self.lock:
            now = time.time()
            self.tab_is_streaming = active
            self.tab_rev_counter += 1
            self.tab_seq += 1
            thinking_id = "30000000-0000-0000-0000-000000000002"
            if active:
                if not any(m["id"] == thinking_id for m in self.tab_messages):
                    self.tab_messages.append(
                        {
                            "id": "30000000-0000-0000-0000-000000000001",
                            "role": "user",
                            "text": "Verify single bottom thinking mascot",
                            "thinking": "",
                            "activities": [],
                            "createdAt": now,
                        }
                    )
                    self.tab_messages.append(
                        {
                            "id": thinking_id,
                            "role": "assistant",
                            "text": "",
                            "thinking": "",
                            "activities": [],
                            "createdAt": now + 0.05,
                        }
                    )
            else:
                for m in self.tab_messages:
                    if m["id"] == thinking_id:
                        m["text"] = "Single bottom mascot verified."
                        m["completedAt"] = now
            self.broadcast_locked(
                "status" if active else "turnComplete",
                {
                    "sessionID": TAB_ID,
                    "messageID": thinking_id,
                    "latestMessageID": thinking_id,
                    "latestTextLength": 0 if active else len("Single bottom mascot verified."),
                    "outcome": "completed",
                    "isStreaming": active,
                    "status": "Sending to Cantrip…" if active else None,
                    "queuedCount": 0,
                    "historyRevision": f"tab-rev-{self.tab_rev_counter}",
                    "seq": self.tab_seq,
                    "latestSeq": self.tab_seq,
                },
                event_id=self.tab_seq,
            )

    def tab_progress(self, phase: str) -> None:
        with self.lock:
            if phase == "reconnect":
                self.reconnecting = True
                for subscriber in self.sse_subscribers:
                    subscriber.put_nowait(None)
                return
            reply = self.tab_messages[-1]
            if phase == "step":
                reply["text"] = "Waiting for checks."
                self.tab_seq += 1
                self.broadcast_locked("textDelta", {
                    "sessionID": TAB_ID, "messageID": reply["id"], "delta": reply["text"], "offset": 0,
                }, self.tab_seq)
            self.tab_seq += 1
            now = time.time()
            frame = {"sessionID": TAB_ID, "messageID": reply["id"], "timestamp": now, "seq": self.tab_seq}
            if phase == "step":
                step = {"id": "check", "title": "Checking files", "toolName": "check", "state": "running"}
                reply["activities"] = [step]
                reply["activityTimeline"] = [{**step, "kind": "step", "id": "step:check", "activityID": "check",
                                              "timelineAt": now, "sequence": 1}]
                self.broadcast_locked("stepDelta", {**frame, **step}, self.tab_seq)
            else:
                title = "Review in progress"
                reply["reasoning"] = [{"title": title, "number": 1, "timestamp": now}]
                reply["activityTimeline"][1:] = [{"id": "reasoning:1", "kind": "reasoning", "title": title,
                                                  "state": "completed", "timelineAt": now, "sequence": 2, "stepNumber": 1}]
                self.broadcast_locked("thinkingSummary", {**frame, "title": title, "stepNumber": 1,
                                                          "reasoningBytes": 0}, self.tab_seq)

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
            self.older_pages_served += 1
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

    def start_stream(self) -> bool:
        with self.lock:
            if self.stream_started:
                return False
            self.stream_started = True
            self.is_streaming = True
            now = time.time()
            self.all_messages.append(
                {
                    "id": STREAM_USER_ID,
                    "role": "user",
                    "text": "Stream the Option A rollout plan",
                    "thinking": "",
                    "activities": [],
                    "createdAt": now,
                }
            )
            self.all_messages.append(
                {
                    "id": STREAM_ASSISTANT_ID,
                    "role": "assistant",
                    "text": "",
                    "thinking": "",
                    "activities": [],
                    "createdAt": now + 0.1,
                }
            )
            self._next_rev_locked()
            seq = self._next_seq_locked()
            self.broadcast_locked(
                "status",
                {
                    "sessionID": HOME_ID,
                    "isStreaming": True,
                    "status": "Streaming verification…",
                    "queuedCount": 0,
                    "historyRevision": self.history_revision,
                    "latestSeq": seq,
                },
                event_id=seq,
            )

        thread = threading.Thread(target=self._run_stream, daemon=True)
        thread.start()
        return True

    def start_stream_2(self) -> bool:
        with self.lock:
            if self.stream2_started:
                return False
            self.stream2_started = True
            self.is_streaming = True
            now = time.time()
            self.all_messages.append(
                {
                    "id": STREAM2_USER_ID,
                    "role": "user",
                    "text": "Verify mid-stream drag anchor stability",
                    "thinking": "",
                    "activities": [],
                    "createdAt": now,
                }
            )
            self.all_messages.append(
                {
                    "id": STREAM2_ASSISTANT_ID,
                    "role": "assistant",
                    "text": "",
                    "thinking": "",
                    "activities": [],
                    "createdAt": now + 0.1,
                }
            )
            self._next_rev_locked()
            seq = self._next_seq_locked()
            self.broadcast_locked(
                "status",
                {
                    "sessionID": HOME_ID,
                    "isStreaming": True,
                    "status": "Streaming drag anchor check…",
                    "queuedCount": 0,
                    "historyRevision": self.history_revision,
                    "latestSeq": seq,
                },
                event_id=seq,
            )

        thread = threading.Thread(target=self._run_stream_2, daemon=True)
        thread.start()
        return True

    def _run_stream_2(self) -> None:
        text = (
            "Streaming a follow-up paragraph while the reader drags upward through earlier messages. "
            "Every incoming chunk grows strictly downward below the viewport without shifting any "
            "visible prompt bubble under the user's finger or reversing scroll momentum.\n\n"
            "Second turn complete with zero scroll anchor drift."
        )
        # Keep growing the visible reply through the drag and the parked-reader sample.
        # At 32 characters per event the whole turn could finish before touch-down.
        chunk_size = 8
        chunks = [text[i : i + chunk_size] for i in range(0, len(text), chunk_size)]
        offset = 0
        for chunk in chunks:
            time.sleep(0.085)
            with self.lock:
                msg = self.all_messages[-1]
                msg["text"] = msg["text"] + chunk
                seq = self._next_seq_locked()
                self._next_rev_locked()
                self.broadcast_locked(
                    "textDelta",
                    {
                        "sessionID": HOME_ID,
                        "messageID": STREAM2_ASSISTANT_ID,
                        "delta": chunk,
                        "offset": offset,
                        "seq": seq,
                    },
                    event_id=seq,
                )
            offset += len(chunk)
        time.sleep(0.12)
        with self.lock:
            msg = self.all_messages[-1]
            msg["completedAt"] = time.time()
            msg["activities"] = [
                {"id": "check", "title": "Check layout", "toolName": "bash", "state": "completed"}
            ]
            # A different thread reports back just as Activity and Reply appear on the answer.
            self.all_messages.append({
                "id": HANDOFF_ID,
                "role": "handoff",
                "text": "Done in tab",
                "thinking": "",
                "activities": [],
                "createdAt": time.time(),
                "thread": {
                    "id": STREAM_USER_ID,
                    "prompt": "Review the conversation layout and make sure the activity controls and the reply button remain visible above the next message while scrolling.",
                },
                "handoffResult": {
                    "delegationID": "A0336753",
                    "tabID": TAB_ID,
                    "tabTitle": "Cantrip",
                    "summary": "Tab-entry cold scroll verification",
                    "state": "completed",
                    "detail": "The conversation was checked with multiple paragraphs, a three-line quoted prompt, and a completed handoff. Open the tab to review the full results.",
                    "finishedAt": time.time(),
                },
            })
            self.is_streaming = False
            self.stream2_finished = True
            self._next_rev_locked()
            seq = self._next_seq_locked()
            self.broadcast_locked(
                "turnComplete",
                {
                    "sessionID": HOME_ID,
                    "messageID": STREAM2_ASSISTANT_ID,
                    "outcome": "completed",
                    "isStreaming": False,
                    "queuedCount": 0,
                    "historyRevision": self.history_revision,
                    "seq": seq,
                    "latestSeq": seq,
                },
                event_id=seq,
            )

    def _run_stream(self) -> None:
        chunks, clean_body = _stream_chunks()
        offset = 0
        for chunk in chunks:
            time.sleep(self.chunk_delay_s)
            with self.lock:
                msg = self.all_messages[-1]
                msg["text"] = msg["text"] + chunk
                seq = self._next_seq_locked()
                self._next_rev_locked()
                self.broadcast_locked(
                    "textDelta",
                    {
                        "sessionID": HOME_ID,
                        "messageID": STREAM_ASSISTANT_ID,
                        "delta": chunk,
                        "offset": offset,
                        "seq": seq,
                    },
                    event_id=seq,
                )
            offset += len(chunk)

        # Finalize: strip fenced protocol/card JSON (text becomes SHORTER!), attach structured
        # delegation + smart card, and publish `turnComplete`.
        time.sleep(0.15)
        with self.lock:
            msg = self.all_messages[-1]
            msg["text"] = clean_body
            msg["completedAt"] = time.time()
            msg["delegations"] = [
                {
                    "id": "A0336752",
                    "tabID": TAB_ID,
                    "tabTitle": "Cantrip",
                    "summary": "Option A UIKit smoothness check",
                    "prompt": "Verify Option A UIKit UICollectionView smoothness",
                    "status": "queued",
                    "startedAt": time.time(),
                    "needsInput": False,
                }
            ]
            msg["cards"] = [
                {
                    "id": "card-qa-1",
                    "type": "card",
                    "blocks": [
                        {
                            "type": "header",
                            "title": "Smoothness check card",
                            "subtitle": "UI Telemetry",
                        },
                        {
                            "type": "keyValue",
                            "rows": [{"key": "Status", "value": "Verified"}],
                        },
                    ],
                }
            ]
            self.is_streaming = False
            self.stream_finished = True
            self._next_rev_locked()
            seq = self._next_seq_locked()
            self.broadcast_locked(
                "turnComplete",
                {
                    "sessionID": HOME_ID,
                    "messageID": STREAM_ASSISTANT_ID,
                    "outcome": "completed",
                    "isStreaming": False,
                    "queuedCount": 0,
                    "historyRevision": self.history_revision,
                    "seq": seq,
                    "latestSeq": seq,
                },
                event_id=seq,
            )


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
            parsed = urllib.parse.urlsplit(self.path)
            length = int(self.headers.get("Content-Length") or 0)
            if length > 0:
                self.rfile.read(length)
            if parsed.path == "/api/v1/qa/start-stream":
                started = state.start_stream()
                self._send_json({"ok": True, "started": started})
                return
            if parsed.path == "/api/v1/qa/start-stream-2":
                started = state.start_stream_2()
                self._send_json({"ok": True, "started": started})
                return
            if parsed.path == "/api/v1/qa/start-tab-thinking":
                state.set_tab_thinking(True)
                self._send_json({"ok": True})
                return
            if parsed.path in ("/api/v1/qa/step", "/api/v1/qa/summary", "/api/v1/qa/reconnect"):
                state.tab_progress(parsed.path.rsplit("/", 1)[-1])
                self._send_json({"ok": True})
                return
            if parsed.path == "/api/v1/qa/clear-inputs":
                state.clear_tab_inputs()
                self._send_json({"ok": True})
                return
            if parsed.path == "/api/v1/qa/ask":
                self._send_json({"ok": True, "id": state.ask_on_tab()})
                return
            if parsed.path == "/api/v1/qa/finish-tab-thinking":
                state.set_tab_thinking(False)
                self._send_json({"ok": True})
                return
            if not self._authorized():
                self._send_json({"error": "unauthorized"}, status=401)
                return
            self._send_json({"ok": True})

        def do_GET(self) -> None:
            parsed = urllib.parse.urlsplit(self.path)
            qs = urllib.parse.parse_qs(parsed.query)
            path = parsed.path

            if path == "/health":
                self._send_json({"ok": True})
                return
            if path == "/api/v1/qa/status":
                with state.lock:
                    self._send_json(
                        {
                            "is_streaming": state.is_streaming,
                            "stream_started": state.stream_started,
                            "stream_finished": state.stream_finished,
                            "stream2_finished": state.stream2_finished,
                            "sse_clients": len(state.sse_subscribers),
                            "tab_connections": state.tab_connections,
                            "tab_seq": state.tab_seq,
                            "tab_last_event_id": state.tab_last_event_id,
                            "recovered_delta": state.recovered_delta,
                            "older_pages_served": state.older_pages_served,
                            "latest_seq": state.seq,
                            "pending_inputs": len(state.tab_inputs),
                            "tab_fetches_after_ask_s": [round(t - state.asked_at, 3)
                                                        for t in state.tab_fetches_after_ask]
                            if state.asked_at else [],
                        }
                    )
                return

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
                    if state.asked_at:
                        state.tab_fetches_after_ask.append(time.time())
                    cur_rev = f"tab-rev-{state.tab_rev_counter}"
                    if rev and rev == cur_rev:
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
            q: queue.Queue[str | None] = queue.Queue()
            with state.lock:
                state.sse_subscribers.append(q)
                if tab:
                    state.tab_connections += 1
                    if state.reconnecting:
                        # Only reveal the missed title on reconnect, never during fallback polling.
                        state.reconnecting = False
                        state.tab_last_event_id = self.headers.get("Last-Event-ID")
                        state.tab_seq += 1
                        reply = state.tab_messages[-1]
                        reply["reasoning"][-1]["title"] = "Review complete"
                        reply["activityTimeline"][-1]["title"] = "Review complete"
                last_msg = (state.tab_messages if tab else state.all_messages)[-1]
                init_seq = state.tab_seq if tab else state.seq
                init_status = {
                    "sessionID": TAB_ID if tab else HOME_ID,
                    "isStreaming": state.tab_is_streaming if tab else state.is_streaming,
                    "queuedCount": 0,
                    "historyRevision": f"tab-rev-{state.tab_rev_counter}" if tab else state.history_revision,
                    "latestSeq": init_seq,
                    "latestMessageID": last_msg["id"],
                    "latestTextLength": len(last_msg["text"]),
                }

            self.close_connection = True
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                first = f"id: {init_seq}\nevent: status\ndata: {json.dumps(init_status, separators=(',', ':'))}\n\n"
                self.wfile.write(first.encode("utf-8"))
                self.wfile.flush()
                while True:
                    try:
                        frame = q.get(timeout=5.0)
                    except queue.Empty:
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
                        continue
                    if frame is None:
                        break
                    self.wfile.write(frame.encode("utf-8"))
                    self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError, OSError):
                pass
            finally:
                with state.lock:
                    if q in state.sse_subscribers:
                        state.sse_subscribers.remove(q)

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description="Loopback SSE fixture host for UI smoothness tests.")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--token", default="smoothness-qa-token")
    parser.add_argument("--chunk-delay-ms", type=float, default=85.0)
    parser.add_argument("--ready-file", default="")
    # A long project tab for the typing smoothness test; the streaming test expects 18.
    parser.add_argument("--tab-exchanges", type=int, default=int(os.environ.get("CANTRIP_QA_TAB_EXCHANGES") or 18))
    args = parser.parse_args()

    state = FixtureState(token=args.token, chunk_delay_s=max(0.015, args.chunk_delay_ms / 1000.0),
                         tab_exchanges=args.tab_exchanges)
    server = ThreadingHTTPServer((args.host, args.port), make_handler(state))
    actual_port = server.server_address[1]
    info = {
        "url": f"http://{args.host}:{actual_port}",
        "token": args.token,
        "homeID": HOME_ID,
        "tabID": TAB_ID,
    }
    if args.ready_file:
        p = Path(args.ready_file)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(json.dumps(info, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(info), flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
