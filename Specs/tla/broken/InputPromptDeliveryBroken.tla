--------------------- MODULE InputPromptDeliveryBroken ---------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of InputPromptDelivery):
  Reproduces pre-2215e829 (child tab 26919398) bug where `applySSESessionsStatus`
  updates `pendingInputCount` on the sidebar entry without arming a detail
  refresh for the currently open tab (`reconcileOpenTabInputs` omitted).
  TLC MUST reject this model by violating `PendingPromptVisibleOrRefreshArmed`.
*)
EXTENDS Integers

CONSTANTS
    MaxEvents

VARIABLES
    turnStreaming, hostPromptState, hostPendingCount, eventCount,
    sseConnected, sseStatusDelivered, clientTabOpen,
    clientSidebarCount, clientShownCount, clientRefreshPending

vars == <<
    turnStreaming, hostPromptState, hostPendingCount, eventCount,
    sseConnected, sseStatusDelivered, clientTabOpen,
    clientSidebarCount, clientShownCount, clientRefreshPending
>>

TypeOK ==
    /\ turnStreaming \in BOOLEAN
    /\ hostPromptState \in {"none", "pending_open_ended", "answered"}
    /\ hostPendingCount \in 0..1
    /\ eventCount \in 0..MaxEvents
    /\ sseConnected \in BOOLEAN
    /\ sseStatusDelivered \in BOOLEAN
    /\ clientTabOpen \in BOOLEAN
    /\ clientSidebarCount \in 0..1
    /\ clientShownCount \in 0..1
    /\ clientRefreshPending \in BOOLEAN

Init ==
    /\ turnStreaming = TRUE
    /\ hostPromptState = "none"
    /\ hostPendingCount = 0
    /\ eventCount = 0
    /\ sseConnected = TRUE
    /\ sseStatusDelivered = TRUE
    /\ clientTabOpen = TRUE
    /\ clientSidebarCount = 0
    /\ clientShownCount = 0
    /\ clientRefreshPending = FALSE

HostRaisesPrompt ==
    /\ turnStreaming
    /\ hostPendingCount = 0
    /\ eventCount < MaxEvents
    /\ hostPromptState' = "pending_open_ended"
    /\ hostPendingCount' = 1
    /\ eventCount' = eventCount + 1
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<turnStreaming, sseConnected, clientTabOpen,
                   clientSidebarCount, clientShownCount, clientRefreshPending>>

\* BUG: Updates sidebar `pendingInputCount` without reconciling the open tab!
DeliverSSESessionsStatusBroken ==
    /\ sseConnected
    /\ ~sseStatusDelivered
    /\ clientSidebarCount' = hostPendingCount
    /\ sseStatusDelivered' = TRUE
    /\ UNCHANGED <<turnStreaming, hostPromptState, hostPendingCount, eventCount,
                   sseConnected, clientTabOpen, clientShownCount, clientRefreshPending>>

CompleteTabDetailRefresh ==
    /\ clientRefreshPending
    /\ clientShownCount' = hostPendingCount
    /\ clientRefreshPending' = FALSE
    /\ UNCHANGED <<turnStreaming, hostPromptState, hostPendingCount, eventCount,
                   sseConnected, sseStatusDelivered, clientTabOpen, clientSidebarCount>>

Next ==
    \/ HostRaisesPrompt
    \/ DeliverSSESessionsStatusBroken
    \/ CompleteTabDetailRefresh

Spec == Init /\ [][Next]_vars

PendingPromptVisibleOrRefreshArmed ==
    (clientTabOpen /\ sseConnected /\ sseStatusDelivered /\ clientShownCount /= hostPendingCount)
        => clientRefreshPending = TRUE

===============================================================================
