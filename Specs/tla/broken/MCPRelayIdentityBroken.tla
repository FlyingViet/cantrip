----------------------- MODULE MCPRelayIdentityBroken -----------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of MCPRelayIdentity):
  Reproduces pre-c8d2df2b (connectors handoff 0F3D0879) bug where
  `MCPRelay.authenticatePeer` only accepts `configured[vTab]` instead of any
  backend the host actually started for `vTab` (`Authorized(vTab)`), causing
  every relayed MCP server in a failover Claude Code session on Home (whose
  configured backend was Copilot) to fail with "rejected spoofed backend identity".
  TLC MUST reject this model by violating `EveryLegitimateSpawnAccepted`.
*)
EXTENDS FiniteSets

CONSTANTS
    Tabs, Backends

VARIABLES
    configured, launched, lastVerifiedTab, lastLegitimate,
    lastOutcome, acceptedTab, acceptedBackend

vars == <<
    configured, launched, lastVerifiedTab, lastLegitimate,
    lastOutcome, acceptedTab, acceptedBackend
>>

Authorized(t) == {configured[t]} \cup launched[t]
PickDeterministic(S) == CHOOSE b \in S : TRUE

TypeOK ==
    /\ configured \in [Tabs -> Backends]
    /\ launched \in [Tabs -> SUBSET Backends]
    /\ lastVerifiedTab \in (Tabs \cup {"none"})
    /\ lastLegitimate \in BOOLEAN
    /\ lastOutcome \in {"none", "accept", "reject"}
    /\ acceptedTab \in (Tabs \cup {"none"})
    /\ acceptedBackend \in (Backends \cup {"none"})

Init ==
    /\ configured = [t \in Tabs |-> PickDeterministic(Backends)]
    /\ launched = [t \in Tabs |-> {}]
    /\ lastVerifiedTab = "none"
    /\ lastLegitimate = FALSE
    /\ lastOutcome = "none"
    /\ acceptedTab = "none"
    /\ acceptedBackend = "none"

HostLaunchesBackend(t, b) ==
    /\ t \in Tabs
    /\ b \in Backends
    /\ launched' = [launched EXCEPT ![t] = @ \cup {b}]
    /\ lastOutcome' = "none"
    /\ lastLegitimate' = FALSE
    /\ UNCHANGED <<configured, lastVerifiedTab, acceptedTab, acceptedBackend>>

\* BUG: Checks `cBack = configured[vTab]` only, rejecting host-launched failover backends!
AuthenticatePeerBroken(vTab, cBack) ==
    /\ vTab \in Tabs
    /\ cBack \in Backends
    /\ lastVerifiedTab' = vTab
    /\ lastLegitimate' = (cBack \in Authorized(vTab))
    /\ IF cBack = configured[vTab] THEN
           /\ lastOutcome' = "accept"
           /\ acceptedTab' = vTab
           /\ acceptedBackend' = cBack
       ELSE
           /\ lastOutcome' = "reject"
           /\ acceptedTab' = "none"
           /\ acceptedBackend' = "none"
    /\ UNCHANGED <<configured, launched>>

Next ==
    \/ \E t \in Tabs, b \in Backends : HostLaunchesBackend(t, b)
    \/ \E t \in Tabs, b \in Backends : AuthenticatePeerBroken(t, b)

Spec == Init /\ [][Next]_vars

EveryLegitimateSpawnAccepted ==
    lastLegitimate => (lastOutcome = "accept" /\ acceptedTab = lastVerifiedTab)

===============================================================================
