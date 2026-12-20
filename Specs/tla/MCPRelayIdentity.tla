-------------------------- MODULE MCPRelayIdentity --------------------------
(*
  Formal protocol specification for Cantrip's MCP Relay Caller Identity &
  Backend Stamp Verification (`MCPRelay.authenticatePeer` +
  `CLIServer.resolveVerifiedCaller` + `CLIServer.resolveVerifiedBackend` +
  `WorkspaceSandboxRuntimeRegistry`).

  Models:
    - Multiple isolated tabs (e.g. Home and a project tab)
    - Configured backend per tab plus host-recorded launched backends (quota
      skip, failover to Claude Code, smart tier routing, council seats)
    - Outermost kernel-verified process-tree `CANTRIP_BACKEND` stamp
    - Adversarial peer hellos: cross-tab spoofing, unlaunched backend claims,
      cross-backend impersonation inside a multi-backend tab, external claims
      of host-only "Cantrip views", and reparented/terminal/unverified callers
*)
EXTENDS FiniteSets

CONSTANTS
    Tabs,           \* e.g. {"home", "project"}
    Backends        \* e.g. {"Copilot", "ClaudeCode", "Codex"}

VARIABLES
    configured,     \* [Tabs -> Backends]
    launched,       \* [Tabs -> SUBSET Backends]
    lastCallerKind, \* "none" | "host" | "tab" | "terminal" | "unverified"
    lastVerifiedTab,\* Tabs \cup {"none"}
    lastStamp,      \* Backends \cup {"none", "InvalidStamp"}
    lastClaimedTab, \* Tabs \cup {"none", "spoof_other"}
    lastClaimedBack,\* Backends \cup {"none", "CantripViews", "SpoofBackend"}
    lastLegitimate, \* BOOLEAN: whether the evaluated hello came from a real host-spawned backend
    lastOutcome,    \* "none" | "accept" | "reject"
    acceptedTab,    \* Tabs \cup {"none", "host"}
    acceptedBackend \* Backends \cup {"none", "host"}

vars == <<
    configured, launched, lastCallerKind, lastVerifiedTab, lastStamp,
    lastClaimedTab, lastClaimedBack, lastLegitimate, lastOutcome,
    acceptedTab, acceptedBackend
>>

Authorized(t) == {configured[t]} \cup launched[t]
PickDeterministic(S) == CHOOSE b \in S : TRUE

CallerKinds == {"host", "tab", "terminal", "unverified"}
StampValues == Backends \cup {"none", "InvalidStamp"}
ClaimedTabs == Tabs \cup {"none", "spoof_other"}
ClaimedBackends == Backends \cup {"none", "CantripViews", "SpoofBackend"}

TypeOK ==
    /\ configured \in [Tabs -> Backends]
    /\ launched \in [Tabs -> SUBSET Backends]
    /\ lastCallerKind \in ({"none"} \cup CallerKinds)
    /\ lastVerifiedTab \in (Tabs \cup {"none"})
    /\ lastStamp \in StampValues
    /\ lastClaimedTab \in ClaimedTabs
    /\ lastClaimedBack \in ClaimedBackends
    /\ lastLegitimate \in BOOLEAN
    /\ lastOutcome \in {"none", "accept", "reject"}
    /\ acceptedTab \in (Tabs \cup {"none", "host"})
    /\ acceptedBackend \in (Backends \cup {"none", "host"})

Init ==
    /\ configured = [t \in Tabs |-> PickDeterministic(Backends)]
    /\ launched = [t \in Tabs |-> {}]
    /\ lastCallerKind = "none"
    /\ lastVerifiedTab = "none"
    /\ lastStamp = "none"
    /\ lastClaimedTab = "none"
    /\ lastClaimedBack = "none"
    /\ lastLegitimate = FALSE
    /\ lastOutcome = "none"
    /\ acceptedTab = "none"
    /\ acceptedBackend = "none"

ClearLastEval ==
    /\ lastCallerKind' = "none"
    /\ lastVerifiedTab' = "none"
    /\ lastStamp' = "none"
    /\ lastClaimedTab' = "none"
    /\ lastClaimedBack' = "none"
    /\ lastLegitimate' = FALSE
    /\ lastOutcome' = "none"
    /\ acceptedTab' = "none"
    /\ acceptedBackend' = "none"

\* Host starts a backend for tab t (normal run, quota skip, failover, or council).
HostLaunchesBackend(t, b) ==
    /\ t \in Tabs
    /\ b \in Backends
    /\ b \notin launched[t]
    /\ launched' = [launched EXCEPT ![t] = @ \cup {b}]
    /\ ClearLastEval
    /\ UNCHANGED <<configured>>

\* Re-syncing tab configuration (e.g. model/metadata edit) updates configured[t]
\* without revoking live host-launched failover processes.
HostChangesConfigured(t, b) ==
    /\ t \in Tabs
    /\ b \in Backends
    /\ configured[t] /= b
    /\ configured' = [configured EXCEPT ![t] = b]
    /\ ClearLastEval
    /\ UNCHANGED <<launched>>

\* Closing/removing a tab clears its launched backends.
HostClosesTab(t) ==
    /\ t \in Tabs
    /\ launched[t] /= {}
    /\ launched' = [launched EXCEPT ![t] = {}]
    /\ ClearLastEval
    /\ UNCHANGED <<configured>>

\* Definition of a legitimately spawned backend relay connection:
\*   - Kernel peer PID resolves to `.tab(vTab)`
\*   - Outermost `CANTRIP_BACKEND` stamp is `b \in Authorized(vTab)` (or `"none"`
\*     for a legacy unstamped test hook while claiming `b \in Authorized(vTab)`)
\*   - Claimed tab is either omitted (`"none"`) or equals `vTab`
\*   - Claimed backend is either omitted (`"none"`) or equals the process's own backend
IsLegitimateSpawn(cKind, vTab, stamp, cTab, cBack) ==
    /\ cKind = "tab"
    /\ vTab \in Tabs
    /\ cTab \in {"none", vTab}
    /\ \/ /\ stamp \in Authorized(vTab)
          /\ cBack \in {"none", stamp}
       \/ /\ stamp = "none"
          /\ cBack \in ({"none"} \cup Authorized(vTab))

\* Decision logic of `MCPRelay.authenticatePeer`, compared decision by decision with the
\* real function by the gate's `diff-relay-decisions` obligation:
AuthenticatePeer(cKind, vTab, stamp, cTab, cBack) ==
    /\ cKind \in CallerKinds
    /\ vTab \in (IF cKind = "tab" THEN Tabs ELSE {"none"})
    /\ stamp \in (IF cKind = "tab" THEN StampValues ELSE {"none"})
    /\ cTab \in ClaimedTabs
    /\ cBack \in ClaimedBackends
    /\ lastCallerKind' = cKind
    /\ lastVerifiedTab' = vTab
    /\ lastStamp' = stamp
    /\ lastClaimedTab' = cTab
    /\ lastClaimedBack' = cBack
    /\ lastLegitimate' = IsLegitimateSpawn(cKind, vTab, stamp, cTab, cBack)
    /\ IF cKind = "host" THEN
           /\ lastOutcome' = "accept"
           /\ acceptedTab' = "host"
           /\ acceptedBackend' = "host"
       ELSE IF cKind /= "tab" THEN
           \* `.unverified` and `.terminal` (reparented/external) always fail closed.
           /\ lastOutcome' = "reject"
           /\ acceptedTab' = "none"
           /\ acceptedBackend' = "none"
       ELSE IF cBack = "CantripViews" THEN
           /\ lastOutcome' = "reject"
           /\ acceptedTab' = "none"
           /\ acceptedBackend' = "none"
       ELSE IF cTab /= "none" /\ cTab /= vTab THEN
           /\ lastOutcome' = "reject"
           /\ acceptedTab' = "none"
           /\ acceptedBackend' = "none"
       ELSE IF stamp \in Backends THEN
           \* The host named this process tree's backend when it started it, so the
           \* stamp is the identity: a claim may only repeat it. ASSUMPTION: only the
           \* host can stamp the outermost process of a tree. The stamp is not checked
           \* against launched[vTab] (Verification/ledger.json, unresolved
           \* `relay-backend-without-registry-backing`).
           IF cBack /= "none" /\ cBack /= stamp THEN
               /\ lastOutcome' = "reject"
               /\ acceptedTab' = "none"
               /\ acceptedBackend' = "none"
           ELSE
               /\ lastOutcome' = "accept"
               /\ acceptedTab' = vTab
               /\ acceptedBackend' = stamp
       ELSE
           \* No stamp (an unrecognised stamp names no backend either): a claim must
           \* be one of Authorized(vTab); with no claim the relay reports the backend
           \* running now, the configured one, or another authorized one.
           IF cBack /= "none" THEN
               IF cBack \in Authorized(vTab) THEN
                   /\ lastOutcome' = "accept"
                   /\ acceptedTab' = vTab
                   /\ acceptedBackend' = cBack
               ELSE
                   /\ lastOutcome' = "reject"
                   /\ acceptedTab' = "none"
                   /\ acceptedBackend' = "none"
           ELSE
               /\ lastOutcome' = "accept"
               /\ acceptedTab' = vTab
               /\ acceptedBackend' \in Authorized(vTab)
    /\ UNCHANGED <<configured, launched>>

Next ==
    \/ \E t \in Tabs, b \in Backends : HostLaunchesBackend(t, b)
    \/ \E t \in Tabs, b \in Backends : HostChangesConfigured(t, b)
    \/ \E t \in Tabs : HostClosesTab(t)
    \/ \E cKind \in CallerKinds,
          vTab \in (Tabs \cup {"none"}),
          stamp \in StampValues,
          cTab \in ClaimedTabs,
          cBack \in ClaimedBackends :
           AuthenticatePeer(cKind, vTab, stamp, cTab, cBack)

Spec == Init /\ [][Next]_vars

\* ============================================================================
\* Safety Invariants
\* ============================================================================

\* 1. Completeness: every legitimately spawned backend for a tab (including
\*    Home's failover backend when primary hits quota, handoff 0F3D0879) is accepted.
EveryLegitimateSpawnAccepted ==
    lastLegitimate => (lastOutcome = "accept" /\ acceptedTab = lastVerifiedTab)

\* 2. Soundness (backend authorization): an external tab caller is only ever
\*    accepted as a backend the host configured or launched for that exact tab, or
\*    as the backend the host stamped its process tree with.
AcceptedBackendIsAuthorizedOrStamped ==
    (lastOutcome = "accept" /\ lastCallerKind = "tab") =>
        /\ acceptedTab = lastVerifiedTab
        /\ \/ acceptedBackend \in Authorized(lastVerifiedTab)
           \/ (lastStamp \in Backends /\ acceptedBackend = lastStamp)

\* 3. Stamp non-impersonation: a process tree stamped `b` can never authenticate
\*    as a different backend `b2 /= b`, even if `b2` also ran in the same tab.
StampedCallerCannotImpersonateSibling ==
    (lastOutcome = "accept" /\ lastCallerKind = "tab" /\ lastStamp \in Backends) =>
        acceptedBackend = lastStamp

\* 4. Fail-closed caller boundary: terminal/reparented/unverified callers,
\*    external "CantripViews" claims, and cross-tab claims are always rejected.
UnauthorizedCallersAlwaysRejected ==
    lastOutcome /= "none" =>
        /\ (lastCallerKind \in {"terminal", "unverified"} => lastOutcome = "reject")
        /\ (lastCallerKind = "tab" /\ lastClaimedBack = "CantripViews" => lastOutcome = "reject")
        /\ (lastCallerKind = "tab" /\ lastClaimedTab \notin {"none", lastVerifiedTab} => lastOutcome = "reject")

===============================================================================
