------------------------ MODULE InputPromptDelivery ------------------------
(*
  Formal protocol specification for Cantrip's Ask / Decision Input Prompt
  Delivery & Lifetime (`ChatSession.receiveInput` + `RemoteSSEBroker`
  `sessionsStatus` + client `CantripRemoteModel.reconcileOpenTabInputs`).

  Models:
    - Open-ended agent questions/approvals (which stay open until answered or
      turn stops, never auto-dismissed by a 600s timer) vs fixed-deadline inputs
    - Host SSE `sessionsStatus` broadcasts carrying `pendingInputCount`
    - Attached client viewing the open tab across healthy SSE (45s relaxed poll)
      and SSE drops/reconnects
*)
EXTENDS Integers

CONSTANTS
    MaxEvents       \* Bounded prompt lifecycle counter (e.g. 3)

VARIABLES
    turnStreaming,          \* BOOLEAN
    hostPromptState,        \* "none" | "pending_open_ended" | "pending_timed" | "answered" | "expired_unanswered" | "cancelled"
    lastPromptKind,         \* "none" | "open_ended" | "timed"
    hostPendingCount,       \* 0..1
    eventCount,             \* 0..MaxEvents
    sseConnected,           \* BOOLEAN
    sseStatusDelivered,     \* BOOLEAN (whether latest sessionsStatus reached connected client)
    clientTabOpen,          \* BOOLEAN (whether user is currently on this tab)
    clientSidebarCount,     \* 0..1 (pendingInputCount shown in tab list)
    clientShownCount,       \* 0..1 (actual prompt card rendered on open tab)
    clientRefreshPending    \* BOOLEAN (coalesced tab detail fetch armed)

vars == <<
    turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
    eventCount, sseConnected, sseStatusDelivered, clientTabOpen,
    clientSidebarCount, clientShownCount, clientRefreshPending
>>

PromptStates == {
    "none", "pending_open_ended", "pending_timed",
    "answered", "expired_unanswered", "cancelled"
}

TypeOK ==
    /\ turnStreaming \in BOOLEAN
    /\ hostPromptState \in PromptStates
    /\ lastPromptKind \in {"none", "open_ended", "timed"}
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
    /\ lastPromptKind = "none"
    /\ hostPendingCount = 0
    /\ eventCount = 0
    /\ sseConnected = TRUE
    /\ sseStatusDelivered = TRUE
    /\ clientTabOpen = TRUE
    /\ clientSidebarCount = 0
    /\ clientShownCount = 0
    /\ clientRefreshPending = FALSE

\* Host receives an input request from a running backend.
HostRaisesPrompt(kind) ==
    /\ turnStreaming
    /\ hostPendingCount = 0
    /\ eventCount < MaxEvents
    /\ kind \in {"open_ended", "timed"}
    /\ hostPromptState' = IF kind = "open_ended" THEN "pending_open_ended" ELSE "pending_timed"
    /\ lastPromptKind' = kind
    /\ hostPendingCount' = 1
    /\ eventCount' = eventCount + 1
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<turnStreaming, sseConnected, clientTabOpen,
                   clientSidebarCount, clientShownCount, clientRefreshPending>>

\* 600s wall-clock timer elapses:
\*   - Open-ended questions/approvals NEVER auto-expire or cancel (6df5b728).
\*   - Fixed-deadline requests close with `expired_unanswered` (never "User cancelled").
TimerElapsed ==
    /\ hostPromptState = "pending_timed"
    /\ hostPromptState' = "expired_unanswered"
    /\ hostPendingCount' = 0
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<turnStreaming, lastPromptKind, eventCount, sseConnected,
                   clientTabOpen, clientSidebarCount, clientShownCount, clientRefreshPending>>

UserResponds ==
    /\ hostPendingCount = 1
    /\ hostPromptState' = "answered"
    /\ hostPendingCount' = 0
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<turnStreaming, lastPromptKind, eventCount, sseConnected,
                   clientTabOpen, clientSidebarCount, clientShownCount, clientRefreshPending>>

TurnStops ==
    /\ turnStreaming
    /\ turnStreaming' = FALSE
    /\ hostPromptState' = IF hostPendingCount = 1 THEN "cancelled" ELSE hostPromptState
    /\ hostPendingCount' = 0
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<lastPromptKind, eventCount, sseConnected,
                   clientTabOpen, clientSidebarCount, clientShownCount, clientRefreshPending>>

TurnRestarts ==
    /\ ~turnStreaming
    /\ eventCount < MaxEvents
    /\ turnStreaming' = TRUE
    /\ hostPromptState' = "none"
    /\ lastPromptKind' = "none"
    /\ hostPendingCount' = 0
    /\ eventCount' = eventCount + 1
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<sseConnected, clientTabOpen, clientSidebarCount,
                   clientShownCount, clientRefreshPending>>

\* SSE `sessionsStatus` arrives at the connected client (`applySSESessionsStatus` +
\* `reconcileOpenTabInputs`): updates sidebar count AND immediately arms a detail
\* refresh whenever the open tab's rendered prompt count differs from host count.
DeliverSSESessionsStatus ==
    /\ sseConnected
    /\ ~sseStatusDelivered
    /\ clientSidebarCount' = hostPendingCount
    /\ sseStatusDelivered' = TRUE
    /\ clientRefreshPending' =
           IF clientTabOpen /\ clientShownCount /= hostPendingCount
           THEN TRUE
           ELSE clientRefreshPending
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind,
                   hostPendingCount, eventCount, sseConnected,
                   clientTabOpen, clientShownCount>>

SSEDisconnect ==
    /\ sseConnected
    /\ sseConnected' = FALSE
    /\ sseStatusDelivered' = FALSE
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
                   eventCount, clientTabOpen, clientSidebarCount,
                   clientShownCount, clientRefreshPending>>

\* Reconnect after an SSE drop triggers one conditional refresh on the open tab
\* so a prompt opened/closed/replaced while disconnected becomes visible right away.
SSEReconnect ==
    /\ ~sseConnected
    /\ sseConnected' = TRUE
    /\ sseStatusDelivered' = TRUE
    /\ clientSidebarCount' = hostPendingCount
    /\ clientRefreshPending' = IF clientTabOpen THEN TRUE ELSE clientRefreshPending
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
                   eventCount, clientTabOpen, clientShownCount>>

ClientSwitchesAway ==
    /\ clientTabOpen
    /\ clientTabOpen' = FALSE
    /\ clientRefreshPending' = FALSE
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
                   eventCount, sseConnected, sseStatusDelivered,
                   clientSidebarCount, clientShownCount>>

ClientOpensTab ==
    /\ ~clientTabOpen
    /\ clientTabOpen' = TRUE
    /\ clientRefreshPending' = TRUE
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
                   eventCount, sseConnected, sseStatusDelivered,
                   clientSidebarCount, clientShownCount>>

CompleteTabDetailRefresh ==
    /\ clientRefreshPending
    /\ clientShownCount' = hostPendingCount
    /\ clientSidebarCount' = hostPendingCount
    /\ clientRefreshPending' = FALSE
    /\ UNCHANGED <<turnStreaming, hostPromptState, lastPromptKind, hostPendingCount,
                   eventCount, sseConnected, sseStatusDelivered, clientTabOpen>>

Next ==
    \/ \E k \in {"open_ended", "timed"} : HostRaisesPrompt(k)
    \/ TimerElapsed
    \/ UserResponds
    \/ TurnStops
    \/ TurnRestarts
    \/ DeliverSSESessionsStatus
    \/ SSEDisconnect
    \/ SSEReconnect
    \/ ClientSwitchesAway
    \/ ClientOpensTab
    \/ CompleteTabDetailRefresh

Spec == Init /\ [][Next]_vars

\* ============================================================================
\* Safety Invariants
\* ============================================================================

\* 1. Host pendingInputCount accurately reflects whether a prompt is pending.
HostCountConsistent ==
    (hostPendingCount = 1) <=> (hostPromptState \in {"pending_open_ended", "pending_timed"})

\* 2. Open-ended agent questions/approvals never auto-expire or cancel while
\*    the turn is still streaming (6df5b728).
OpenEndedPromptNeverAutoDismisses ==
    /\ ~(lastPromptKind = "open_ended" /\ hostPromptState = "expired_unanswered")
    /\ ~(lastPromptKind = "open_ended" /\ turnStreaming /\ hostPromptState = "cancelled")

\* 3. Whenever an attached, connected client has received SSE status on the open
\*    tab and its rendered prompt count differs from the host's, a tab detail
\*    refresh MUST be armed immediately (child tab 26919398 / 2215e829).
PendingPromptVisibleOrRefreshArmed ==
    (clientTabOpen /\ sseConnected /\ sseStatusDelivered /\ clientShownCount /= hostPendingCount)
        => clientRefreshPending = TRUE

\* 4. Once the open tab's refresh settles on a live SSE connection, any pending
\*    prompt is always visible to the attached client without reopening the tab.
SettledOpenTabAlwaysShowsPendingPrompt ==
    (clientTabOpen /\ sseConnected /\ sseStatusDelivered /\ ~clientRefreshPending)
        => clientShownCount = hostPendingCount

===============================================================================
