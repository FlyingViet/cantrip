------------------------ MODULE SteeringNoteDelivery ------------------------
(*
  What becomes of a note sent into a tab's running turn (`cantrip tab steer`):
  `TabControl.startSteering`, `ChatSession.noteSteeringReceipts`, `carryNotes` at a context
  switch, `requeueUnreadSteeringNotes` at the end of a turn.

  The agent reads what waits in its session at its next step. The host sees that only through
  receipts, which can come late or not at all, so it acts on what it has seen: a note it can't
  show was read is given again, never assumed read.
*)
EXTENDS FiniteSets

CONSTANTS
    Notes       \* e.g. {n1, n2}

VARIABLES
    phase,      \* "working" | "asked" (writing the checkpoint it was asked for) | "idle"
    status,     \* [Notes -> what the host says became of the note]
    waiting,    \* SUBSET Notes: in the running session's input, not read by the agent yet
    known,      \* SUBSET Notes: the agent's current context holds the note (the truth, not the host's view)
    late        \* SUBSET Notes: sent after the checkpoint request, so the checkpoint may miss them

vars == <<phase, status, waiting, known, late>>

Statuses == {"none", "sent", "read", "carried", "queued", "delivered"}
Reached == {"read", "carried", "delivered"}

TypeOK ==
    /\ phase \in {"working", "asked", "idle"}
    /\ status \in [Notes -> Statuses]
    /\ waiting \subseteq Notes
    /\ known \subseteq Notes
    /\ late \subseteq Notes

Init ==
    /\ phase = "working"
    /\ status = [n \in Notes |-> "none"]
    /\ waiting = {}
    /\ known = {}
    /\ late = {}

\* `cantrip tab steer`: the note joins the running turn.
Steer(n) ==
    /\ phase # "idle"
    /\ status[n] = "none"
    /\ status' = [status EXCEPT ![n] = "sent"]
    /\ waiting' = waiting \cup {n}
    /\ late' = IF phase = "asked" THEN late \cup {n} ELSE late
    /\ UNCHANGED <<phase, known>>

\* The agent takes in what waits at the next step. The host may hear of it later, or never.
AgentReads(n) ==
    /\ phase # "idle"
    /\ n \in waiting
    /\ waiting' = waiting \ {n}
    /\ known' = known \cup {n}
    /\ UNCHANGED <<phase, status, late>>

\* `noteSteeringReceipts`: evidence that the note was read.
Receipt(n) ==
    /\ phase # "idle"
    /\ status[n] = "sent"
    /\ n \in known
    /\ status' = [status EXCEPT ![n] = "read"]
    /\ UNCHANGED <<phase, waiting, known, late>>

AskCheckpoint ==
    /\ phase = "working"
    /\ phase' = "asked"
    /\ late' = {}
    /\ UNCHANGED <<status, waiting, known>>

\* The context is replaced: the old session, with everything still waiting in it, is thrown away.
\* `carryNotes` puts every note of the turn into the new prompt: in full those that weren't seen
\* to be read or came after the request, the others among the turn's earlier notes.
SwitchContext ==
    /\ phase = "asked"
    /\ phase' = "working"
    /\ status' = [n \in Notes |-> IF status[n] = "sent" \/ (n \in late /\ status[n] = "read") THEN "carried" ELSE status[n]]
    /\ waiting' = {}
    /\ known' = {n \in Notes : status[n] \notin {"none", "queued"}}
    /\ late' = {}

\* The turn is over; what it wasn't seen to read runs next (`requeueUnreadSteeringNotes`).
TurnEnds ==
    /\ phase # "idle"
    /\ phase' = "idle"
    /\ status' = [n \in Notes |-> IF status[n] = "sent" THEN "queued" ELSE status[n]]
    /\ waiting' = {}
    /\ late' = {}
    /\ UNCHANGED known

DeliverQueued(n) ==
    /\ phase = "idle"
    /\ status[n] = "queued"
    /\ phase' = "working"
    /\ status' = [status EXCEPT ![n] = "delivered"]
    /\ known' = known \cup {n}
    /\ UNCHANGED <<waiting, late>>

\* An ordinary message starts the next turn once no note waits in front of it.
NewTurn ==
    /\ phase = "idle"
    /\ \A n \in Notes : status[n] # "queued"
    /\ phase' = "working"
    /\ UNCHANGED <<status, waiting, known, late>>

Next ==
    \/ \E n \in Notes : Steer(n) \/ AgentReads(n) \/ Receipt(n) \/ DeliverQueued(n)
    \/ AskCheckpoint
    \/ SwitchContext
    \/ TurnEnds
    \/ NewTurn

Spec == Init /\ [][Next]_vars

\* A note that was sent is in the agent's context, on its way there, or next in the queue.
NoNoteLost ==
    \A n \in Notes : status[n] # "none" => (n \in known \/ n \in waiting \/ status[n] = "queued")

\* "Read", "given to the new context" and "delivered" are only said of a note the agent has.
ReceiptsAreTrue ==
    \A n \in Notes : status[n] \in Reached => n \in known

===============================================================================
