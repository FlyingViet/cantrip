#!/usr/bin/env python3
"""Loopback host with one open action card at the end of Home, for CantripActionCardUITests.

`/api/v1/actions/open` lists it with an older card from a tab, as the Mac does: newest first and without the one-time
value. Neither is in the tab's own chat, whose last message is a child tab waiting for the first card.

It answers `/api/v1/actions/...` the way RemoteActionBrokerRoutes.swift does. A proof counts only when the
`-CantripUITestPhoneProof` stand-in attested exactly the text the real host would check (`ClusterText.phoneCard`);
the signature and Apple's certificate are the host tests' business (ActionCardFromAnywhereXCTests).
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.util
import json
import secrets
import time
from http.server import ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("smoothness", Path(__file__).with_name("ui-smoothness-fixture-host.py"))
base = importlib.util.module_from_spec(spec)
spec.loader.exec_module(base)

CARD_ID = "7E3C1D52-0A4B-4C9E-8F61-2B7D90A1C3E4"
OLDER_ID = "1B0F6A77-93D2-4E15-A6C8-5D2E7F4B8091"
CHILD_ID = "5C9D2E10-7B36-4F8A-9E41-6A0B3D7C2F58"
HOST_KEY = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="
WAYS = ("Not approved yet. Approve with the latest Cantrip on your iPhone or iPad, which asks for Face ID or Touch ID, "
        "on your Apple Watch, or in Cantrip on Desk Mac.")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--token", default="card-qa-token")
    parser.add_argument("--ready-file", default="")
    args = parser.parse_args()
    state = base.FixtureState(token=args.token)
    card = {
        "id": CARD_ID, "kind": "gates_trust", "symbol": "checkmark.shield.fill", "verbTitle": "Approve merge checks",
        "title": "Merge checks changed", "headline": "Approve the new merge checks for sample-app", "targetSummary": "sample-app",
        "previewLines": ["Repository: sample-app", "Adds: make test"], "revision": 1, "payloadDigest": "ab" * 32, "state": "pending",
        "isHighRisk": True, "riskLabel": "These commands run on this Mac before child tabs merge", "requiresConfirm": True,
        "statusLine": "Waiting for your approval. Nothing runs until you tap Approve.", "actions": ["approve", "cancel"],
        "expiresAt": time.time() + 86400, "updatedAt": time.time(), "createdAt": time.time() - 3600,
        "cancelNote": "If you cancel, Cantrip won't ask again about this version, and merges that need it keep waiting. "
                      "You can still approve it later with \"cantrip gates trust\" in a terminal.",
    }
    older = {
        "id": OLDER_ID, "kind": "reminder_create", "symbol": "bell", "verbTitle": "Create reminder", "title": "Reminder",
        "headline": "Water the plants", "targetSummary": "Reminders", "previewLines": ["Reminder: Water the plants"], "revision": 1,
        "payloadDigest": "cd" * 32, "state": "pending", "isHighRisk": False, "riskLabel": "Adds a reminder", "requiresConfirm": False,
        "statusLine": "Waiting for your approval.", "actions": ["approve", "cancel"], "expiresAt": time.time() + 86400,
        "updatedAt": time.time(), "createdAt": time.time() - 3 * 86400,
    }
    origins = {CARD_ID: (base.HOME_ID, "Cantrip Home"), OLDER_ID: (base.TAB_ID, "Cantrip")}

    def open_cards() -> list[dict]:
        return [c | {"originSessionID": origins[c["id"]][0], "originTitle": origins[c["id"]][1]}
                for c in (card, older) if "approve" in c["actions"]]

    state.tab_messages.append({
        "id": base._msg_id(9, 2), "role": "assistant", "text": "", "thinking": "", "activities": [], "createdAt": time.time(),
        "childResult": {"id": CHILD_ID, "parentID": base.TAB_ID, "title": "Add a check", "prompt": "Add a check", "parentTitle": "Cantrip",
                        "state": "finished", "statusLine": "Waiting for your approval", "summary": "Added the check.", "replies": [],
                        "files": [], "repoName": "sample-app", "actions": [], "waitsForApproval": True}})
    state.all_messages.append({"id": base._msg_id(9, 1), "role": "handoff", "text": card["headline"], "thinking": "", "activities": [],
                               "createdAt": time.time(), "actionCard": card})
    challenges: list[str] = []
    approvers: set[str] = set()

    def attested(proof: dict, domain: str, fields: list[tuple[str, str]]) -> bool:
        if proof.get("nonce") not in challenges:
            return False
        challenges.remove(proof["nonce"])
        lines = [f"cantrip-cluster/{domain}/v1", f"host={HOST_KEY}", f"nonce={proof['nonce']}"] + [f"{k}={v}" for k, v in fields]
        return base64.b64decode(proof["object"]) == hashlib.sha256("\n".join(lines).encode()).digest()

    class Handler(base.make_handler(state)):
        def _send_json(self, payload: dict, status: int = 200) -> None:
            if "liveCardsRevision" in payload:
                payload["approvalsRevision"] = state.history_revision
            super()._send_json(payload, status=status)

        def do_GET(self) -> None:
            path = self.path.split("?")[0]
            if not path.startswith("/api/v1/actions/"):
                return super().do_GET()
            if not self._authorized():
                return self._send_json({"error": "unauthorized"}, status=401)
            if path == "/api/v1/actions/open":
                return self._send_json({"actions": open_cards(), "revision": state.history_revision})
            found = next((c for c in (card, older) if path.endswith(c["id"])), None)
            self._send_json({"action": found} if found else {"error": "No such action"}, status=200 if found else 404)

        def do_POST(self) -> None:
            if not self.path.startswith(("/api/v1/actions/", "/api/v1/settings", "/api/v1/qa/reset")):
                return super().do_POST()
            body = json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")
            if self.path == "/api/v1/qa/reset":
                approvers.clear()
                card.update(state="pending", actions=["approve", "cancel"])
                for key in ("confirmation", "confirming", "executor", "detail"):
                    card.pop(key, None)
                with state.lock:
                    state._next_rev_locked()
                return self._send_json({"ok": True})
            if not self._authorized():
                return self._send_json({"error": "unauthorized"}, status=401)
            if self.path.startswith("/api/v1/settings"):
                return self._settings(body)
            action = self.path.split("?")[0].rsplit("/", 1)[-1]
            if action == "challenge":
                answer = {"host": HOST_KEY, "approves": body.get("signerId") in approvers}
                if answer["approves"]:
                    challenges.append(secrets.token_hex(16))
                    answer["nonce"] = challenges[-1]
                else:
                    answer |= {"setup": True, "message": "This device can't approve yet. Set it up once, then approve with Face ID or Touch ID from anywhere."}
                return self._send_json(answer)
            if action == "approve" and body.get("confirm") == "mac":
                card.update(confirming=True, confirmation="Waiting for you to confirm on Desk Mac. It asks for 90 seconds.")
                return self._changed(202)
            proof = body.get("proof")
            if action == "approve" and proof:
                shown = "".join(f"{len(s.encode())}:{s}" for s in [card["headline"], card["riskLabel"], *card["previewLines"]])
                fields = [("card", CARD_ID), ("revision", str(body["revision"])), ("digest", body["payloadDigest"]),
                          ("shown", hashlib.sha256(shown.encode()).hexdigest()), ("signer", proof["signerId"])]
                if proof["signerId"] in approvers and attested(proof["attestation"], "phone-card", fields):
                    card.update(state="succeeded", actions=[], statusLine="Approved. The waiting merge goes on.", executor="iPhone (Face ID or Touch ID)")
                    return self._changed(200)
            self._send_json({"error": WAYS, "code": "needs-proof"}, status=403)

        def _changed(self, status: int) -> None:
            with state.lock:
                state._next_rev_locked()
            self._send_json({"ok": True, "action": card}, status=status)

        def _settings(self, body: dict) -> None:
            result: dict = {}
            if body.get("action") == "cluster.challenge":
                challenges.append(secrets.token_hex(16))
                result = {"nonce": challenges[-1], "host": HOST_KEY}
            elif body.get("action") == "cluster.enroll":
                me = body["approver"]
                if attested(body.get("attestation") or {}, "phone-enroll", [("id", me["id"]), ("name", me["name"]), ("key", me["publicKey"])]):
                    approvers.add(me["id"])
                    result = {"approves": True, "message": "This device can approve now."}
            self._send_json({"version": 1, "revision": "s1", "mac": "Desk Mac", "pages": [], "result": result})

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    info = json.dumps({"url": f"http://127.0.0.1:{server.server_address[1]}", "token": args.token})
    if args.ready_file:
        Path(args.ready_file).write_text(info, encoding="utf-8")
    print(info, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
