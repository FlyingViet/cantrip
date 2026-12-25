----------------------- MODULE CoordinatorLeaseBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of CoordinatorLease): a candidate takes over without comparing the row, so two can win one epoch.
  TLC MUST reject this model by violating `OneCoordinatorPerEpoch`.

  The coordinator lease of a cluster with three or more voters
  (docs/distributed-control-plane.md 6.4), as built: `KernelStore`, `CoordinatorLease`, `CoordinatorSeat`
  and `StoreCommitter`. One row (epoch, holder, renew) in a store whose writes are atomic and ordered. The
  store itself (Raft, by majority) is assumed, not modelled: a device that can't reach a majority, is
  stalled or is off takes no step.

  Models:
    - the store's yes and the device that hears it are two steps: an answer can be lost or come late, and
      by then another device may have the lease (`yes`)
    - takeover by a compare-and-set on the whole row that was last seen, after a full lease without a
      change on the device's own clock (`ripe`); nothing here compares clocks
    - with MaxRenew = 0 the row doesn't show renewals, so a takeover also succeeds where the real one is
      refused because the coordinator renewed: what holds here holds for any number of renewals
    - a device that stopped, or whose lease ran out, asks again and goes on in its epoch if the row is
      still its own
    - work: an intent written under the epoch, then a command that may arrive late or never; an intent
      that is in the store is never sent again, whoever coordinates
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Devices, Jobs, MaxEpoch, MaxRenew

VARIABLES
    row,            \* [epoch, holder, renew]: the coordinator row in the store
    seen,           \* [Devices -> row]: the row each device's own voter showed it last
    ripe,           \* [Devices -> BOOLEAN]: it saw no change for a whole lease
    yes,            \* [Devices -> 0..MaxEpoch]: the store gave or renewed this epoch; 0 once the device acts on it
    mine,           \* [Devices -> 0..MaxEpoch]: the epoch a device coordinates in by its own clock, 0 none
    job,            \* [Jobs -> 0..MaxEpoch]: the epoch its intent was written in, 0 none
    wire,           \* SUBSET (Jobs \X epochs): commands sent and not yet delivered
    ran,            \* [Jobs -> 0..2]: how often a runner started it
    highest,        \* the highest epoch the runner has seen
    stale           \* a write from an older epoch changed the store

vars == <<row, seen, ripe, yes, mine, job, wire, ran, highest, stale>>

Rows == [epoch : 0..MaxEpoch, holder : Devices \cup {"none"}, renew : 0..MaxRenew]

NoRow == [epoch |-> 0, holder |-> "none", renew |-> 0]

TypeOK ==
    /\ row \in Rows
    /\ seen \in [Devices -> Rows]
    /\ ripe \in [Devices -> BOOLEAN]
    /\ yes \in [Devices -> 0..MaxEpoch]
    /\ mine \in [Devices -> 0..MaxEpoch]
    /\ job \in [Jobs -> 0..MaxEpoch]
    /\ wire \subseteq (Jobs \X (1..MaxEpoch))
    /\ ran \in [Jobs -> 0..2]
    /\ highest \in 0..MaxEpoch
    /\ stale \in BOOLEAN

Init ==
    /\ row = NoRow
    /\ seen = [d \in Devices |-> row]
    /\ ripe = [d \in Devices |-> FALSE]
    /\ yes = [d \in Devices |-> 0]
    /\ mine = [d \in Devices |-> 0]
    /\ job = [j \in Jobs |-> 0]
    /\ wire = {}
    /\ ran = [j \in Jobs |-> 0]
    /\ highest = 0
    /\ stale = FALSE

Look(d) ==
    /\ mine[d] = 0 /\ seen[d] /= row
    /\ seen' = [seen EXCEPT ![d] = row]
    /\ ripe' = [ripe EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<row, yes, mine, job, wire, ran, highest, stale>>

\* A whole lease passed on this device's clock, and its voter showed no change.
Ripen(d) ==
    /\ mine[d] = 0 /\ ~ripe[d]
    /\ ripe' = [ripe EXCEPT ![d] = TRUE]
    /\ UNCHANGED <<row, seen, yes, mine, job, wire, ran, highest, stale>>

\* The store takes the next epoch for a candidate, if the row is still the one it saw.
TakeOver(d) ==
    /\ mine[d] = 0 /\ ripe[d] /\ seen[d].epoch < MaxEpoch
    \* BUG: writes the next epoch without comparing the row it last saw.
    /\ row' = [epoch |-> seen[d].epoch + 1, holder |-> d, renew |-> 0]
    /\ yes' = [yes EXCEPT ![d] = seen[d].epoch + 1]
    /\ UNCHANGED <<seen, ripe, mine, job, wire, ran, highest, stale>>

\* The store counts one more renewal, also for a device that lost its lease or an answer before.
Renew(d) ==
    /\ row.epoch > 0 /\ row.holder = d
    /\ row' = [row EXCEPT !.renew = (@ + 1) % (MaxRenew + 1)]
    /\ yes' = [yes EXCEPT ![d] = row.epoch]
    /\ UNCHANGED <<seen, ripe, mine, job, wire, ran, highest, stale>>

\* The device hears it. The row may be another one's by now. A coordinator watches nobody.
Hold(d) ==
    /\ yes[d] /= 0
    /\ mine' = [mine EXCEPT ![d] = yes[d]]
    /\ yes' = [yes EXCEPT ![d] = 0]
    /\ seen' = [seen EXCEPT ![d] = NoRow]
    /\ ripe' = [ripe EXCEPT ![d] = FALSE]
    /\ UNCHANGED <<row, job, wire, ran, highest, stale>>

\* Its lease ran out, a write changed nothing, or it stopped.
StepDown(d) ==
    /\ mine[d] /= 0
    /\ mine' = [mine EXCEPT ![d] = 0]
    /\ UNCHANGED <<row, seen, ripe, yes, job, wire, ran, highest, stale>>

\* The epochs in which a write of this device may still be on its way.
Claims(d) == {mine[d], yes[d]} \cup (IF row.holder = d THEN {row.epoch} ELSE {})

\* The intent and the epoch check are one atomic request. The command follows, and may be lost.
Dispatch(d, j) ==
    /\ job[j] = 0
    /\ \E e \in Claims(d) \ {0} :
        /\ row.epoch = e /\ row.holder = d
        /\ job' = [job EXCEPT ![j] = e]
        /\ wire' = wire \cup {<<j, e>>}
        /\ stale' = (stale \/ e < row.epoch)
    /\ UNCHANGED <<row, seen, ripe, yes, mine, ran, highest>>

\* A runner refuses a command older than the newest epoch it has seen.
Deliver(j, e) ==
    /\ <<j, e>> \in wire
    /\ wire' = wire \ {<<j, e>>}
    /\ IF e >= highest /\ ran[j] < 2
       THEN /\ highest' = e
            /\ ran' = [ran EXCEPT ![j] = @ + 1]
       ELSE UNCHANGED <<highest, ran>>
    /\ UNCHANGED <<row, seen, ripe, yes, mine, job, stale>>

Lose(m) ==
    /\ m \in wire
    /\ wire' = wire \ {m}
    /\ UNCHANGED <<row, seen, ripe, yes, mine, job, ran, highest, stale>>

Next ==
    \/ \E d \in Devices : Look(d) \/ Ripen(d) \/ TakeOver(d) \/ Renew(d) \/ Hold(d) \/ StepDown(d)
    \/ \E d \in Devices, j \in Jobs : Dispatch(d, j)
    \/ \E m \in wire : Deliver(m[1], m[2]) \/ Lose(m)

Spec == Init /\ [][Next]_vars

OneCoordinatorPerEpoch ==
    \A d, e \in Devices : (d /= e /\ mine[d] /= 0) => mine[d] /= mine[e]

NoStaleWriteApplied == ~stale

NoJobDispatchedTwice == \A j \in Jobs : ran[j] <= 1
==============================================================================
