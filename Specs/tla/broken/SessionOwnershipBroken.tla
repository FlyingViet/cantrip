----------------------- MODULE SessionOwnershipBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of SessionOwnership): the session log doesn't check the epoch, so a runner that lost the session still writes to it.
  TLC MUST reject this model by violating `NoStaleAppend`.

  Who may write a session after its runner is lost or the coordinator changed
  (docs/distributed-control-plane.md 6.4 point 3 and 4, 9.6). `SessionMove` covers a planned move.

  Models:
    - a runner that is only out of reach goes on working and comes back later
    - steps are shipped as checkpoints; a new owner starts from the last shipped one
    - each step acts on the outside world once: intent first, then the action
    - the session's log and refs refuse an epoch that isn't the session's own
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Runners, MaxEpoch, MaxStep

VARIABLES
    owner, epoch,   \* the kernel's row for the session
    has,            \* [Runners -> 0..MaxEpoch]: the epoch a runner thinks it owns it with, 0 none
    at,             \* [Runners -> 0..MaxStep]: the last step that runner finished
    shipped,        \* the last checkpoint other devices can fetch
    log,            \* the last step in the session's log
    intent,         \* [1..MaxStep -> "none" | "open" | "done" | "unknown"]
    may,            \* [Runners -> 0..MaxStep]: the step a runner heard its intent was written for, 0 none
    acted,          \* [1..MaxStep -> 0..2]: how often the outside world saw it
    stale,          \* an append with an older epoch was taken
    behind          \* an owner started before the last shipped checkpoint

vars == <<owner, epoch, has, at, shipped, log, intent, may, acted, stale, behind>>
Steps == 1..MaxStep

TypeOK ==
    /\ owner \in Runners
    /\ epoch \in 1..MaxEpoch
    /\ has \in [Runners -> 0..MaxEpoch]
    /\ at \in [Runners -> 0..MaxStep]
    /\ shipped \in 0..MaxStep
    /\ log \in 0..MaxStep
    /\ intent \in [Steps -> {"none", "open", "done", "unknown"}]
    /\ may \in [Runners -> 0..MaxStep]
    /\ acted \in [Steps -> 0..2]
    /\ stale \in BOOLEAN
    /\ behind \in BOOLEAN

Init ==
    /\ owner = "a"
    /\ epoch = 1
    /\ has = [r \in Runners |-> IF r = "a" THEN 1 ELSE 0]
    /\ at = [r \in Runners |-> 0]
    /\ shipped = 0
    /\ log = 0
    /\ intent = [s \in Steps |-> "none"]
    /\ may = [r \in Runners |-> 0]
    /\ acted = [s \in Steps |-> 0]
    /\ stale = FALSE
    /\ behind = FALSE

Owns(r) == has[r] = epoch /\ owner = r

\* The intent is written with the session's epoch, so a runner that lost the session gets no intent.
Intend(r) ==
    /\ has[r] /= 0 /\ at[r] < MaxStep
    /\ Owns(r)
    /\ intent[at[r] + 1] = "none"
    /\ intent' = [intent EXCEPT ![at[r] + 1] = "open"]
    /\ may' = [may EXCEPT ![r] = at[r] + 1]
    /\ UNCHANGED <<owner, epoch, has, at, shipped, log, acted, stale, behind>>

\* Acting needs no kernel: a runner that is cut off after its own intent still acts, once.
Act(r) ==
    /\ has[r] /= 0 /\ may[r] /= 0
    /\ acted' = [acted EXCEPT ![may[r]] = IF @ < 2 THEN @ + 1 ELSE 2]
    /\ at' = [at EXCEPT ![r] = may[r]]
    /\ may' = [may EXCEPT ![r] = 0]
    /\ UNCHANGED <<owner, epoch, has, shipped, log, intent, stale, behind>>

\* The result is a second write. A runner lost in between leaves the intent open.
Confirm(r) ==
    /\ Owns(r) /\ at[r] > 0
    /\ intent[at[r]] = "open"
    /\ intent' = [intent EXCEPT ![at[r]] = "done"]
    /\ UNCHANGED <<owner, epoch, has, at, shipped, log, may, acted, stale, behind>>

Append(r) ==
    /\ has[r] /= 0 /\ at[r] > 0
    \* BUG: the log takes whatever a runner sends, without checking the session's epoch.
    /\ log' = at[r]
    /\ stale' = (stale \/ has[r] < epoch)
    /\ UNCHANGED <<owner, epoch, has, at, shipped, intent, may, acted, behind>>

Ship(r) ==
    /\ has[r] /= 0 /\ Owns(r) /\ at[r] > shipped
    /\ shipped' = at[r]
    /\ UNCHANGED <<owner, epoch, has, at, log, intent, may, acted, stale, behind>>

\* The grace period ended: another runner gets the next epoch and the last shipped checkpoint.
\* Steps finished after it are known from their intents: open ones are "unknown" to the new owner.
Recover(r) ==
    /\ r /= owner /\ epoch < MaxEpoch
    /\ owner' = r
    /\ epoch' = epoch + 1
    /\ has' = [has EXCEPT ![r] = epoch + 1]
    /\ at' = [at EXCEPT ![r] = shipped]
    /\ may' = [may EXCEPT ![r] = 0]
    /\ intent' = [s \in Steps |-> IF intent[s] = "open" THEN "unknown" ELSE intent[s]]
    /\ behind' = (behind \/ at'[r] < shipped)
    /\ UNCHANGED <<shipped, log, acted, stale>>

\* The new owner doesn't repeat a step whose action was done or may have been: it goes past it.
SkipKnown(r) ==
    /\ Owns(r) /\ at[r] < MaxStep /\ may[r] = 0
    /\ intent[at[r] + 1] \in {"done", "unknown"}
    /\ at' = [at EXCEPT ![r] = @ + 1]
    /\ UNCHANGED <<owner, epoch, has, shipped, log, intent, may, acted, stale, behind>>

\* The old runner is back and is refused: it lets go.
Refused(r) ==
    /\ has[r] /= 0 /\ ~Owns(r)
    /\ has' = [has EXCEPT ![r] = 0]
    /\ UNCHANGED <<owner, epoch, at, shipped, log, intent, may, acted, stale, behind>>

Next == \E r \in Runners :
    Intend(r) \/ Act(r) \/ Confirm(r) \/ Append(r) \/ Ship(r) \/ Recover(r) \/ SkipKnown(r) \/ Refused(r)

Spec == Init /\ [][Next]_vars

OneWriterPerEpoch == \A r, q \in Runners : (r /= q /\ has[r] /= 0) => has[r] /= has[q]
NoStaleAppend == ~stale
ActionAtMostOnce == \A s \in Steps : acted[s] <= 1
ResumesFromShipped == ~behind
==============================================================================
