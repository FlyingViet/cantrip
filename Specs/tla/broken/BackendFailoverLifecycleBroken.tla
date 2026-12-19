------------------- MODULE BackendFailoverLifecycleBroken -------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of BackendFailoverLifecycle):
  Reproduces pre-a9d246e7 / pre-db1a0ecf bugs where a silent 0-token backend
  exit is recorded as `completed` instead of triggering `emptyTurnFailure` +
  failover, and `individual_quota` halts without failover.
  TLC MUST reject this model by violating `NoSilentEmptySuccess`.
*)
EXTENDS Integers, FiniteSets

CONSTANTS
    NumBackends

VARIABLES
    turnState, activeBackend, hasOutput, backendHealth,
    attempted, lastFailure, fallbackCount

vars == <<
    turnState, activeBackend, hasOutput, backendHealth,
    attempted, lastFailure, fallbackCount
>>

Backends == 1..NumBackends
HealthStates == {"healthy", "predicted_limited", "refused_limited", "outage"}
HardBlocked(h) == h \in {"refused_limited", "outage"}
SoftOrHardBlocked(h) == h \in {"predicted_limited", "refused_limited", "outage"}
MinInSet(S) == CHOOSE x \in S : \A y \in S : x <= y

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
    /\ fallbackCount \in 0..NumBackends

Init ==
    /\ turnState = "idle"
    /\ activeBackend = 0
    /\ hasOutput = FALSE
    /\ backendHealth = [b \in Backends |-> "healthy"]
    /\ attempted = {}
    /\ lastFailure = "none"
    /\ fallbackCount = 0

StartTurn ==
    /\ turnState = "idle"
    /\ LET pick == SelectCandidate(backendHealth, {})
       IN /\ pick > 0
          /\ turnState' = "running"
          /\ activeBackend' = pick
          /\ hasOutput' = FALSE
          /\ attempted' = {pick}
          /\ lastFailure' = "none"
          /\ fallbackCount' = 0
          /\ UNCHANGED <<backendHealth>>

EmitOutput ==
    /\ turnState = "running"
    /\ ~hasOutput
    /\ hasOutput' = TRUE
    /\ UNCHANGED <<turnState, activeBackend, backendHealth, attempted, lastFailure, fallbackCount>>

\* BUG: Completes turn as succeeded even when `hasOutput = FALSE` (0 output tokens, no reply)!
BackendFinishesBroken ==
    /\ turnState = "running"
    /\ turnState' = "completed"
    /\ activeBackend' = 0
    /\ lastFailure' = "none"
    /\ UNCHANGED <<hasOutput, backendHealth, attempted, fallbackCount>>

Next ==
    \/ StartTurn
    \/ EmitOutput
    \/ BackendFinishesBroken

Spec == Init /\ [][Next]_vars

NoSilentEmptySuccess ==
    turnState = "completed" => hasOutput = TRUE

===============================================================================
