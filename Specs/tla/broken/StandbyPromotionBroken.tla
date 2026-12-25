----------------------- MODULE StandbyPromotionBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of StandbyPromotion): the deposed primary overwrites its post-split changes instead of keeping them for review.
  TLC MUST reject this model by violating `NoSilentLoss`.

  Two always-on devices without a third vote (docs/distributed-control-plane.md 4.3): the
  primary copies its kernel to the standby, and the owner promotes by hand.

  Models:
    - the copy is asynchronous: a promotion can miss the primary's last writes
    - both devices alive across a split, and promoting either of them, so epochs can tie
    - a promotion carries the revocations the approving phone has seen
    - on reconnect the lower (epoch, device) stops and keeps what only it had as a snapshot, a removal
      too: the winner never takes one from it, the owner reads it there
*)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxEpoch, Writes

Removal == 0    \* in a snapshot: the owner's revocation, which only this device had

Devices == {1, 2}
Other(d) == 3 - d

VARIABLES
    epoch,          \* [Devices -> 1..MaxEpoch]: the epoch in that device's kernel
    holder,         \* [Devices -> Devices]: who that kernel says coordinates
    up,             \* [Devices -> BOOLEAN]
    linked,         \* the two can talk
    kernel,         \* [Devices -> SUBSET Writes]
    snapshot,       \* [Devices -> SUBSET (Writes \cup {Removal})]: kept for the owner to review
    written,        \* writes some coordinator acknowledged
    revoked,        \* [Devices -> BOOLEAN]: that kernel has the owner's revocation
    phone,          \* the approving phone has seen the revocation
    runner,         \* <<epoch, holder>> newest a runner has seen
    obeyed,         \* the runner took a command from an older coordinator
    missed          \* a promotion took effect without a revocation its approver knew

vars == <<epoch, holder, up, linked, kernel, snapshot, written, revoked, phone, runner, obeyed, missed>>

TypeOK ==
    /\ epoch \in [Devices -> 1..MaxEpoch]
    /\ holder \in [Devices -> Devices]
    /\ up \in [Devices -> BOOLEAN]
    /\ linked \in BOOLEAN
    /\ kernel \in [Devices -> SUBSET Writes]
    /\ snapshot \in [Devices -> SUBSET (Writes \cup {Removal})]
    /\ written \subseteq Writes
    /\ revoked \in [Devices -> BOOLEAN]
    /\ phone \in BOOLEAN
    /\ runner \in (1..MaxEpoch) \X Devices
    /\ obeyed \in BOOLEAN
    /\ missed \in BOOLEAN

Init ==
    /\ epoch = [d \in Devices |-> 1]
    /\ holder = [d \in Devices |-> 1]
    /\ up = [d \in Devices |-> TRUE]
    /\ linked = TRUE
    /\ kernel = [d \in Devices |-> {}]
    /\ snapshot = [d \in Devices |-> {}]
    /\ written = {}
    /\ revoked = [d \in Devices |-> FALSE]
    /\ phone = FALSE
    /\ runner = <<1, 1>>
    /\ obeyed = FALSE
    /\ missed = FALSE

Coordinates(d) == up[d] /\ holder[d] = d
Newer(a, b) == a[1] > b[1] \/ (a[1] = b[1] /\ a[2] > b[2])
Rank(d) == <<epoch[d], holder[d]>>

Write(d) ==
    /\ Coordinates(d)
    /\ \E w \in Writes \ written :
        /\ \A v \in Writes \ written : w <= v
        /\ written' = written \cup {w}
        /\ kernel' = [kernel EXCEPT ![d] = @ \cup {w}]
    /\ UNCHANGED <<epoch, holder, up, linked, snapshot, revoked, phone, runner, obeyed, missed>>

\* The owner removes a device; the phone keeps the newest revocation it signed.
Revoke(d) ==
    /\ Coordinates(d) /\ ~phone
    /\ revoked' = [revoked EXCEPT ![d] = TRUE]
    /\ phone' = TRUE
    /\ UNCHANGED <<epoch, holder, up, linked, kernel, snapshot, written, runner, obeyed, missed>>

\* One batch reaches the standby.
Copy(d) ==
    /\ Coordinates(d) /\ up[Other(d)] /\ linked
    /\ Rank(d) = Rank(Other(d))
    /\ kernel' = [kernel EXCEPT ![Other(d)] = kernel[d]]
    /\ revoked' = [revoked EXCEPT ![Other(d)] = revoked[d]]
    /\ UNCHANGED <<epoch, holder, up, linked, snapshot, written, phone, runner, obeyed, missed>>

Fail(d) ==
    /\ up[d]
    /\ up' = [up EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<epoch, holder, linked, kernel, snapshot, written, revoked, phone, runner, obeyed, missed>>

Return(d) ==
    /\ ~up[d]
    /\ up' = [up EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<epoch, holder, linked, kernel, snapshot, written, revoked, phone, runner, obeyed, missed>>

Link ==
    /\ linked' = ~linked
    /\ UNCHANGED <<epoch, holder, up, kernel, snapshot, written, revoked, phone, runner, obeyed, missed>>

\* The owner's signed promotion: the newer revocations first, then the next epoch.
Promote(d) ==
    /\ up[d] /\ holder[d] /= d /\ epoch[d] < MaxEpoch
    /\ ~(linked /\ up[Other(d)])
    /\ epoch' = [epoch EXCEPT ![d] = @ + 1]
    /\ holder' = [holder EXCEPT ![d] = d]
    /\ revoked' = [revoked EXCEPT ![d] = @ \/ phone]
    /\ missed' = (missed \/ (phone /\ ~revoked'[d]))
    /\ UNCHANGED <<up, linked, kernel, snapshot, written, phone, runner, obeyed>>

\* Both see each other again with different coordinators: the lower one stops and keeps its own.
Settle(d) ==
    /\ linked /\ up[d] /\ up[Other(d)]
    /\ Newer(Rank(Other(d)), Rank(d))
    \* BUG: takes the winner's kernel over its own without keeping what only it had.
    /\ snapshot' = snapshot
    /\ kernel' = [kernel EXCEPT ![d] = kernel[Other(d)]]
    /\ epoch' = [epoch EXCEPT ![d] = epoch[Other(d)]]
    /\ holder' = [holder EXCEPT ![d] = holder[Other(d)]]
    /\ revoked' = [revoked EXCEPT ![d] = revoked[Other(d)]]
    /\ UNCHANGED <<up, linked, written, phone, runner, obeyed, missed>>

\* A runner either coordinator can still reach.
Command(d) ==
    /\ Coordinates(d)
    /\ IF Newer(runner, <<epoch[d], d>>)
       THEN UNCHANGED <<runner, obeyed, missed>>
       ELSE /\ runner' = <<epoch[d], d>>
            /\ obeyed' = (obeyed \/ Newer(runner, <<epoch[d], d>>))
    /\ UNCHANGED <<epoch, holder, up, linked, kernel, snapshot, written, revoked, phone, missed>>

Next ==
    \/ Link
    \/ \E d \in Devices :
        \/ Write(d) \/ Revoke(d) \/ Copy(d) \/ Fail(d) \/ Return(d)
        \/ Promote(d) \/ Settle(d) \/ Command(d)

Spec == Init /\ [][Next]_vars

\* An acknowledged write is in a kernel or in a snapshot, never gone without a word.
NoSilentLoss == \A w \in written : \E d \in Devices : w \in kernel[d] \cup snapshot[d]

\* Two coordinators can't share a rank, so on reconnect exactly one of them stops.
OneCoordinatorOnceHealed ==
    (Coordinates(1) /\ Coordinates(2)) => (Newer(Rank(1), Rank(2)) \/ Newer(Rank(2), Rank(1)))

RevocationSurvivesPromotion == ~missed

RevocationNotForgotten == phone => \E d \in Devices : revoked[d] \/ Removal \in snapshot[d]

RunnerObeysNewest == ~obeyed
==============================================================================
