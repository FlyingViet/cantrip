"""Executable form of Specs/tla/InputPromptDelivery.tla.

`broken=True` reproduces the negative-control model: a `sessionsStatus` that changes the open
tab's pending count updates the sidebar only and arms no detail refresh (the prompt stays
hidden until the tab is reopened).
"""

from __future__ import annotations

PENDING = ("pending_open_ended", "pending_timed")


class InputPromptDelivery:
    name = "InputPromptDelivery"

    def __init__(self, max_events: int = 3, broken: bool = False):
        self.max_events, self.broken = max_events, broken
        self.invariants = {
            "HostCountConsistent": lambda s: (s["hostPendingCount"] == 1) == (s["hostPromptState"] in PENDING),
            "OpenEndedPromptNeverAutoDismisses": lambda s: not (
                s["lastPromptKind"] == "open_ended" and s["hostPromptState"] == "expired_unanswered")
            and not (s["lastPromptKind"] == "open_ended" and s["turnStreaming"]
                     and s["hostPromptState"] == "cancelled"),
            "PendingPromptVisibleOrRefreshArmed": lambda s: not (
                s["clientTabOpen"] and s["sseConnected"] and s["sseStatusDelivered"]
                and s["clientShownCount"] != s["hostPendingCount"]) or s["clientRefreshPending"],
            "SettledOpenTabAlwaysShowsPendingPrompt": lambda s: not (
                s["clientTabOpen"] and s["sseConnected"] and s["sseStatusDelivered"]
                and not s["clientRefreshPending"]) or s["clientShownCount"] == s["hostPendingCount"],
        }

    def init(self):
        return {
            "turnStreaming": True, "hostPromptState": "none", "lastPromptKind": "none",
            "hostPendingCount": 0, "eventCount": 0, "sseConnected": True, "sseStatusDelivered": True,
            "clientTabOpen": True, "clientSidebarCount": 0, "clientShownCount": 0,
            "clientRefreshPending": False,
        }

    def next(self, s):
        if s["turnStreaming"] and s["hostPendingCount"] == 0 and s["eventCount"] < self.max_events:
            for kind in ("open_ended", "timed"):
                yield f"HostRaisesPrompt({kind})", dict(
                    s, hostPromptState="pending_open_ended" if kind == "open_ended" else "pending_timed",
                    lastPromptKind=kind, hostPendingCount=1, eventCount=s["eventCount"] + 1,
                    sseStatusDelivered=False)
        if s["hostPromptState"] == "pending_timed":
            yield "TimerElapsed", dict(s, hostPromptState="expired_unanswered", hostPendingCount=0,
                                       sseStatusDelivered=False)
        if s["hostPendingCount"] == 1:
            yield "UserResponds", dict(s, hostPromptState="answered", hostPendingCount=0,
                                       sseStatusDelivered=False)
        if s["turnStreaming"]:
            yield "TurnStops", dict(
                s, turnStreaming=False,
                hostPromptState="cancelled" if s["hostPendingCount"] == 1 else s["hostPromptState"],
                hostPendingCount=0, sseStatusDelivered=False)
        if not s["turnStreaming"] and s["eventCount"] < self.max_events:
            yield "TurnRestarts", dict(s, turnStreaming=True, hostPromptState="none", lastPromptKind="none",
                                       hostPendingCount=0, eventCount=s["eventCount"] + 1,
                                       sseStatusDelivered=False)
        if s["sseConnected"] and not s["sseStatusDelivered"]:
            arm = (s["clientTabOpen"] and s["clientShownCount"] != s["hostPendingCount"]) and not self.broken
            yield "DeliverSSESessionsStatus", dict(
                s, clientSidebarCount=s["hostPendingCount"], sseStatusDelivered=True,
                clientRefreshPending=True if arm else s["clientRefreshPending"])
        if s["sseConnected"]:
            yield "SSEDisconnect", dict(s, sseConnected=False, sseStatusDelivered=False)
        else:
            yield "SSEReconnect", dict(
                s, sseConnected=True, sseStatusDelivered=True, clientSidebarCount=s["hostPendingCount"],
                clientRefreshPending=True if s["clientTabOpen"] else s["clientRefreshPending"])
        if s["clientTabOpen"]:
            yield "ClientSwitchesAway", dict(s, clientTabOpen=False, clientRefreshPending=False)
        else:
            yield "ClientOpensTab", dict(s, clientTabOpen=True, clientRefreshPending=True)
        if s["clientRefreshPending"]:
            yield "CompleteTabDetailRefresh", dict(
                s, clientShownCount=s["hostPendingCount"], clientSidebarCount=s["hostPendingCount"],
                clientRefreshPending=False)
