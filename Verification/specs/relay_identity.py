"""Executable form of Specs/tla/MCPRelayIdentity.tla (`MCPRelay.authenticatePeer`).

`decide` is the spec's decision function on its own, so every real decision can be compared
with it. Variants:
  broken=True        pre-fix behaviour: only the tab's configured backend is accepted
  strict_stamp=True  the stricter rule the ledger tracks as unresolved: a stamped backend must
                     also be one the host configured or launched for that tab
"""

from __future__ import annotations

from itertools import product

CALLER_KINDS = ("host", "tab", "terminal", "unverified")


class MCPRelayIdentity:
    name = "MCPRelayIdentity"

    def __init__(self, tabs=("home", "project"), backends=("ClaudeCode", "Codex", "Copilot"),
                 broken: bool = False, strict_stamp: bool = False):
        self.tabs, self.backends = tuple(sorted(tabs)), tuple(sorted(backends))
        self.broken, self.strict_stamp = broken, strict_stamp
        self.invariants = {
            "EveryLegitimateSpawnAccepted": lambda s: not s["lastLegitimate"]
            or (s["lastOutcome"] == "accept" and s["acceptedTab"] == s["lastVerifiedTab"]),
            "AcceptedBackendIsAuthorizedOrStamped": self._inv_authorized,
            "StampedCallerCannotImpersonateSibling": lambda s: not (
                s["lastOutcome"] == "accept" and s["lastCallerKind"] == "tab" and s["lastStamp"] in self.backends)
            or s["acceptedBackend"] == s["lastStamp"],
            "UnauthorizedCallersAlwaysRejected": lambda s: s["lastOutcome"] == "none" or (
                (s["lastCallerKind"] not in ("terminal", "unverified") or s["lastOutcome"] == "reject")
                and (not (s["lastCallerKind"] == "tab" and s["lastClaimedBack"] == "CantripViews")
                     or s["lastOutcome"] == "reject")
                and (not (s["lastCallerKind"] == "tab"
                          and s["lastClaimedTab"] not in ("none", s["lastVerifiedTab"]))
                     or s["lastOutcome"] == "reject")),
        }

    def _inv_authorized(self, s):
        if not (s["lastOutcome"] == "accept" and s["lastCallerKind"] == "tab"):
            return True
        tab = s["lastVerifiedTab"]
        authorized = self.authorized(dict(s["configured"]), dict(s["launched"]), tab)
        return s["acceptedTab"] == tab and (
            s["acceptedBackend"] in authorized
            or (not self.strict_stamp and s["lastStamp"] in self.backends
                and s["acceptedBackend"] == s["lastStamp"]))

    @staticmethod
    def authorized(configured, launched, tab):
        return {configured[tab]} | set(launched[tab])

    def init(self):
        return dict(configured=tuple((t, self.backends[0]) for t in self.tabs),
                    launched=tuple((t, frozenset()) for t in self.tabs), **_CLEARED)

    def successor_key(self, s):
        # Every action overwrites the last-evaluation fields, so successors depend only on these.
        return (s["configured"], s["launched"])

    def is_legitimate(self, authorized, kind, vtab, stamp, ctab, cback):
        if kind != "tab" or ctab not in ("none", vtab):
            return False
        if stamp in authorized:
            return cback in ("none", stamp)
        return stamp == "none" and (cback == "none" or cback in authorized)

    def decide(self, configured, authorized, kind, vtab, stamp, ctab, cback):
        """-> (outcome, accepted_tab, set of backends the relay may report)."""
        reject = ("reject", "none", {"none"})
        if kind == "host":
            return ("accept", "host", {"host"})
        if kind != "tab" or cback == "CantripViews" or (ctab != "none" and ctab != vtab):
            return reject
        if self.broken:
            return ("accept", vtab, {cback}) if cback == configured else reject
        if self.strict_stamp and stamp == "InvalidStamp":
            return reject
        if stamp in self.backends:
            if self.strict_stamp and stamp not in authorized:
                return reject
            return reject if cback not in ("none", stamp) else ("accept", vtab, {stamp})
        # No stamp (an unrecognised stamp names no backend either).
        if cback != "none":
            return ("accept", vtab, {cback}) if cback in authorized else reject
        return ("accept", vtab, set(authorized))

    def next(self, s):
        configured, launched = dict(s["configured"]), dict(s["launched"])
        for t in self.tabs:
            for b in self.backends:
                if b not in launched[t]:
                    yield f"HostLaunchesBackend({t},{b})", dict(
                        _CLEARED, configured=s["configured"],
                        launched=_replace(s["launched"], t, launched[t] | {b}))
                if configured[t] != b:
                    yield f"HostChangesConfigured({t},{b})", dict(
                        _CLEARED, configured=_replace(s["configured"], t, b), launched=s["launched"])
            if launched[t]:
                yield f"HostClosesTab({t})", dict(
                    _CLEARED, configured=s["configured"], launched=_replace(s["launched"], t, frozenset()))
        stamps = self.backends + ("none", "InvalidStamp")
        claimed_tabs = self.tabs + ("none", "spoof_other")
        claimed_backs = self.backends + ("none", "CantripViews", "SpoofBackend")
        for kind in CALLER_KINDS:
            vtabs = self.tabs if kind == "tab" else ("none",)
            kind_stamps = stamps if kind == "tab" else ("none",)
            for vtab, stamp, ctab, cback in product(vtabs, kind_stamps, claimed_tabs, claimed_backs):
                authorized = self.authorized(configured, launched, vtab) if kind == "tab" else set()
                outcome, tab, backs = self.decide(configured.get(vtab), authorized, kind, vtab, stamp, ctab, cback)
                legit = self.is_legitimate(authorized, kind, vtab, stamp, ctab, cback)
                for back in sorted(backs):
                    yield "AuthenticatePeer", dict(
                        s, lastCallerKind=kind, lastVerifiedTab=vtab, lastStamp=stamp, lastClaimedTab=ctab,
                        lastClaimedBack=cback, lastLegitimate=legit, lastOutcome=outcome,
                        acceptedTab=tab, acceptedBackend=back)


_CLEARED = dict(lastCallerKind="none", lastVerifiedTab="none", lastStamp="none", lastClaimedTab="none",
                lastClaimedBack="none", lastLegitimate=False, lastOutcome="none", acceptedTab="none",
                acceptedBackend="none")


def _replace(pairs, key, value):
    return tuple((k, value if k == key else v) for k, v in pairs)
