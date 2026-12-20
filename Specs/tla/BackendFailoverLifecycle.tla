----------------------- MODULE BackendFailoverLifecycle -----------------------
(*
  Formal protocol specification for Cantrip's Backend Failover, Usage-Limit
  Classification, Last-Resort Pre-Send Skip, and Silent Empty-Turn Guard.

  Models:
    - Primary backend (1) and configured fallback chain (2..NumBackends)
    - Backend health states: healthy, predicted_limited (from usage read),
      refused_limited (from actual quota/limit error incl. Antigravity's
      "Individual quota reached... Resets in Xh"), and outage (5xx, crash,
      unrecognised fail-closed error, or 0-token silent empty turn)
    - Explicit non-failover errors (context limit, user cancel, policy denial,
      Mac offline) which must stay put without failing over
    - Pre-send skip of predicted_limited backends that NEVER blocks the last
      remaining candidate (lastResort rule)
*)
EXTENDS Integers, FiniteSets

CONSTANTS
    NumBackends     \* Bounded chain length (e.g. 3)

VARIABLES
    turnState,      \* "idle" | "running" | "completed" | "failed_non_failover" | "exhausted"
    activeBackend,  \* 0..NumBackends (0 when not running)
    hasOutput,      \* BOOLEAN (text, reasoning, tool step, or outputTokens > 0)
    backendHealth,  \* [1..NumBackends -> {"healthy", "predicted_limited", "refused_limited", "outage"}]
    attempted,      \* SUBSET (1..NumBackends)
    lastFailure,    \* "none" | "usage_limit" | "individual_quota" | "outage" | "unrecognised" | "silent_empty" | "explicit_non_failover"
    fallbackCount   \* 0..NumBackends

vars == <<
    turnState, activeBackend, hasOutput, backendHealth,
    attempted, lastFailure, fallbackCount
>>

Backends == 1..NumBackends
HealthStates == {"healthy", "predicted_limited", "refused_limited", "outage"}
FailureKinds == {
    "none", "usage_limit", "individual_quota",
    "outage", "unrecognised", "silent_empty", "explicit_non_failover"
}

HardBlocked(h) == h \in {"refused_limited", "outage"}
SoftOrHardBlocked(h) == h \in {"predicted_limited", "refused_limited", "outage"}

MinInSet(S) == CHOOSE x \in S : \A y \in S : x <= y

\* Two-pass chain selection after a failure (`BackendFallback.next(lastResort: true)`):
\* Pass 1 picks the first healthy candidate (skipping predicted_limited).
\* Pass 2 (last resort) allows predicted_limited so a usage reading never blocks
\* the last usable backend before an actual refusal proves it limited.
SelectCandidate(health, excluded) ==
    LET healthySet == {b \in Backends : b \notin excluded /\ ~SoftOrHardBlocked(health[b])}
        lastResortSet == {b \in Backends : b \notin excluded /\ ~HardBlocked(health[b])}
    IN IF healthySet /= {} THEN MinInSet(healthySet)
       ELSE IF lastResortSet /= {} THEN MinInSet(lastResortSet)
       ELSE 0

TypeOK ==
    /\ turnState \in {"idle", "running", "completed", "failed_non_failover", "exhausted"}
    /\ activeBackend \in 0..NumBackends
    /\ hasOutput \in BOOLEAN
    /\ backendHealth \in [Backends -> HealthStates]
    /\ attempted \in SUBSET Backends
    /\ lastFailure \in FailureKinds
    /\ fallbackCount \in 0..NumBackends

Init ==
    /\ turnState = "idle"
    /\ activeBackend = 0
    /\ hasOutput = FALSE
    /\ backendHealth = [b \in Backends |-> "healthy"]
    /\ attempted = {}
    /\ lastFailure = "none"
    /\ fallbackCount = 0

\* Usage polling marks a backend predicted_limited, but never downgrades a real
\* refused_limited state recorded from a failed run.
MarkPredictedLimit(b) ==
    /\ turnState = "idle"
    /\ b \in Backends
    /\ backendHealth[b] = "healthy"
    /\ backendHealth' = [backendHealth EXCEPT ![b] = "predicted_limited"]
    /\ UNCHANGED <<turnState, activeBackend, hasOutput, attempted, lastFailure, fallbackCount>>

\* Cooldown / reset timestamp expires while idle.
ExpireCooldown(b) ==
    /\ turnState = "idle"
    /\ b \in Backends
    /\ backendHealth[b] /= "healthy"
    /\ backendHealth' = [backendHealth EXCEPT ![b] = "healthy"]
    /\ UNCHANGED <<turnState, activeBackend, hasOutput, attempted, lastFailure, fallbackCount>>

\* Pre-send routing (`ChatSession.preSendSkip` + `BackendFallback.next` without
\* `lastResort`): a run starts on the primary unless the primary is blocked AND a
\* usable backup exists. With nothing usable it still starts on the primary, and
\* the failure path (`FailOverOrExhaust`, which does apply the last-resort rule)
\* decides what happens next. Recorded implementation traces showed the earlier
\* form of this action (exhaust before sending) was not what the code does.
StartPick(health) ==
    IF ~SoftOrHardBlocked(health[1]) THEN 1
    ELSE LET usable == {b \in Backends : b /= 1 /\ ~SoftOrHardBlocked(health[b])}
         IN IF usable /= {} THEN MinInSet(usable) ELSE 1

StartTurn ==
    /\ turnState = "idle"
    /\ LET pick == StartPick(backendHealth)
       IN /\ turnState' = "running"
          /\ activeBackend' = pick
          /\ hasOutput' = FALSE
          /\ attempted' = {pick}
          /\ lastFailure' = "none"
          /\ fallbackCount' = IF pick > 1 THEN 1 ELSE 0
          /\ UNCHANGED <<backendHealth>>

EmitOutput ==
    /\ turnState = "running"
    /\ ~hasOutput
    /\ hasOutput' = TRUE
    /\ UNCHANGED <<turnState, activeBackend, backendHealth, attempted, lastFailure, fallbackCount>>

\* Helper: fail over from activeBackend with updated health map and failure label.
FailOverOrExhaust(nextHealth, reason) ==
    LET nextPick == SelectCandidate(nextHealth, attempted)
    IN IF nextPick > 0 THEN
           /\ turnState' = "running"
           /\ activeBackend' = nextPick
           /\ hasOutput' = FALSE
           /\ backendHealth' = nextHealth
           /\ attempted' = attempted \cup {nextPick}
           /\ lastFailure' = reason
           /\ fallbackCount' = fallbackCount + 1
       ELSE
           /\ turnState' = "exhausted"
           /\ activeBackend' = 0
           /\ backendHealth' = nextHealth
           /\ lastFailure' = reason
           /\ UNCHANGED <<hasOutput, attempted, fallbackCount>>

\* Backend exits normally. If it produced output, the turn completes; if it was
\* a silent 0-token turn, ChatSession.emptyTurnFailure() treats it as a failure
\* and triggers automatic failover.
BackendFinishes ==
    /\ turnState = "running"
    /\ activeBackend \in Backends
    /\ IF hasOutput THEN
           /\ turnState' = "completed"
           /\ activeBackend' = 0
           /\ lastFailure' = "none"
           /\ UNCHANGED <<hasOutput, backendHealth, attempted, fallbackCount>>
       ELSE
           LET nextHealth == [backendHealth EXCEPT ![activeBackend] = "outage"]
           IN FailOverOrExhaust(nextHealth, "silent_empty")

\* Backend reports an error:
\*   - usage_limit / individual_quota -> refused_limited + failover
\*   - outage / unrecognised (failClosed=TRUE) -> outage + failover
\*   - explicit_non_failover (context full, user cancel, local policy, offline) -> stays put
BackendErrors(err) ==
    /\ turnState = "running"
    /\ activeBackend \in Backends
    /\ err \in {"usage_limit", "individual_quota", "outage", "unrecognised", "explicit_non_failover"}
    /\ IF err = "explicit_non_failover" THEN
           /\ turnState' = "failed_non_failover"
           /\ activeBackend' = 0
           /\ lastFailure' = err
           /\ UNCHANGED <<hasOutput, backendHealth, attempted, fallbackCount>>
       ELSE IF err \in {"usage_limit", "individual_quota"} THEN
           \* `BackendLimitTracker` can hold a limit and an outage for one backend at
           \* once; this single health value reports the outage while both are active.
           LET nextHealth == [backendHealth EXCEPT ![activeBackend] =
                                  IF @ = "outage" THEN "outage" ELSE "refused_limited"]
           IN FailOverOrExhaust(nextHealth, err)
       ELSE
           LET nextHealth == [backendHealth EXCEPT ![activeBackend] = "outage"]
           IN FailOverOrExhaust(nextHealth, err)

ResetToIdle ==
    /\ turnState \in {"completed", "failed_non_failover", "exhausted"}
    /\ turnState' = "idle"
    /\ activeBackend' = 0
    /\ hasOutput' = FALSE
    /\ attempted' = {}
    /\ lastFailure' = "none"
    /\ fallbackCount' = 0
    /\ UNCHANGED <<backendHealth>>

Next ==
    \/ \E b \in Backends : MarkPredictedLimit(b)
    \/ \E b \in Backends : ExpireCooldown(b)
    \/ StartTurn
    \/ EmitOutput
    \/ BackendFinishes
    \/ \E err \in {"usage_limit", "individual_quota", "outage", "unrecognised", "explicit_non_failover"} :
           BackendErrors(err)
    \/ ResetToIdle

Spec == Init /\ [][Next]_vars

\* ============================================================================
\* Safety Invariants
\* ============================================================================

\* 1. A silent 0-token turn with no text or tool activity can never be recorded
\*    as a successful reply (A5A30B71 / a9d246e7).
NoSilentEmptySuccess ==
    turnState = "completed" => hasOutput = TRUE

\* 2. Explicit non-failover errors never trigger failover or mutate health state.
ExplicitNonFailoverStaysPut ==
    turnState = "failed_non_failover" => lastFailure = "explicit_non_failover"

\* 3. Under fail-closed classification (incl. "Individual quota reached" and
\*    unrecognised backend errors), a turn never exhausts while any backend in
\*    the chain is still non-hard-blocked (C4F571A7, 326c9602, 31949833).
FailClosedNeverHaltsWithUsableBackup ==
    turnState = "exhausted" => \A b \in Backends : HardBlocked(backendHealth[b])

\* 4. A predicted usage-limit reading alone never blocks the last remaining
\*    candidate from being tried (057f9cb6).
PredictedLimitNeverBlocksLastResort ==
    turnState = "exhausted" => ~\E b \in Backends : backendHealth[b] = "predicted_limited"

\* 5. Attempts within a turn are bounded by NumBackends and free of retry loops.
BoundedAttemptsNoLoops ==
    /\ Cardinality(attempted) <= NumBackends
    /\ (turnState = "running" => activeBackend \in attempted)

===============================================================================
