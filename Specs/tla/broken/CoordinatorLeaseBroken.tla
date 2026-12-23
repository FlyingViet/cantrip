----------------------- MODULE CoordinatorLeaseBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of CoordinatorLease): a candidate takes over without comparing the row, so two can win one epoch.
  TLC MUST reject this model by violating `OneCoordinatorPerEpoch`.

  The coordinator lease of a cluster with three or more voters
  (docs/distributed-control-plane.md 6.4): one row (epoch, holder, renew) in a store whose
  writes are atomic and ordered. The store itself (Raft, by majority) is assumed, not modelled:
  a device that can't reach a majority can't read or write it (`reach`).

  Models:
    - each device's own clock: `age` counts since its last renewal (a coordinator) or since it
      last saw the row change (a candidate); a device may stall and miss any number of ticks
    - takeover by a compare-and-set on the whole row that was last seen
    - work: an intent written under the epoch, then a command that may arrive late
    - after a takeover an intent without a result is "unknown" and never sent again
*)
EXTENDS Naturals, FiniteSets

CONSTANTS Devices, Jobs, MaxEpoch, MaxRenew, Lease

VARIABLES
    row,            \* [epoch, holder, renew]: the coordinator row in the store
    mine,           \* [Devices -> 0..MaxEpoch]: the epoch a device thinks it coordinates, 0 none
    seen,           \* [Devices -> row]: the row each device saw last
    age,            \* [Devices -> 0..Lease]
    reach,          \* [Devices -> BOOLEAN]: can reach a majority of voters
    job,            \* [Jobs -> [state, epoch]]: "queued" | "intent" | "unknown" | "done"
    wire,           \* SUBSET (Jobs \X epochs): commands sent and not yet delivered
    ran,            \* [Jobs -> 0..2]: how often a runner started it
    highest,        \* the highest epoch the runner has seen
    stale           \* a write from an older epoch changed the store

vars == <<row, mine, seen, age, reach, job, wire, ran, highest, stale>>

Rows == [epoch : 0..MaxEpoch, holder : Devices \cup {"none"}, renew : 0..MaxRenew]

TypeOK ==
    /\ row \in Rows
    /\ mine \in [Devices -> 0..MaxEpoch]
    /\ seen \in [Devices -> Rows]
    /\ age \in [Devices -> 0..Lease]
    /\ reach \in [Devices -> BOOLEAN]
    /\ job \in [Jobs -> [state : {"queued", "intent", "unknown", "done"}, epoch : 0..MaxEpoch]]
    /\ wire \subseteq (Jobs \X (1..MaxEpoch))
    /\ ran \in [Jobs -> 0..2]
    /\ highest \in 0..MaxEpoch
    /\ stale \in BOOLEAN

Init ==
    /\ row = [epoch |-> 0, holder |-> "none", renew |-> 0]
    /\ mine = [d \in Devices |-> 0]
    /\ seen = [d \in Devices |-> row]
    /\ age = [d \in Devices |-> 0]
    /\ reach = [d \in Devices |-> TRUE]
    /\ job = [j \in Jobs |-> [state |-> "queued", epoch |-> 0]]
    /\ wire = {}
    /\ ran = [j \in Jobs |-> 0]
    /\ highest = 0
    /\ stale = FALSE

\* Time passes for one device. The others may be stalled, so nothing here compares clocks.
Tick(d) ==
    /\ age[d] < Lease
    /\ age' = [age EXCEPT ![d] = @ + 1]
    /\ UNCHANGED <<row, mine, seen, reach, job, wire, ran, highest, stale>>

Cut(d) ==
    /\ reach' = [reach EXCEPT ![d] = ~@]
    /\ UNCHANGED <<row, mine, seen, age, job, wire, ran, highest, stale>>

Look(d) ==
    /\ reach[d] /\ mine[d] = 0 /\ seen[d] /= row
    /\ seen' = [seen EXCEPT ![d] = row]
    /\ age' = [age EXCEPT ![d] = 0]
    /\ UNCHANGED <<row, mine, reach, job, wire, ran, highest, stale>>

\* A candidate that saw no change for a lease writes the next epoch, on the values it last saw.
TakeOver(d) ==
    /\ reach[d] /\ mine[d] = 0 /\ age[d] = Lease /\ seen[d].epoch < MaxEpoch
    \* BUG: writes the next epoch without comparing the row it last saw.
    /\ row' = [epoch |-> seen[d].epoch + 1, holder |-> d, renew |-> 0]
    /\ mine' = [mine EXCEPT ![d] = seen[d].epoch + 1]
    /\ seen' = [seen EXCEPT ![d] = row']
    /\ age' = [age EXCEPT ![d] = 0]
    /\ job' = [j \in Jobs |-> IF job[j].state = "intent" THEN [job[j] EXCEPT !.state = "unknown"] ELSE job[j]]
    /\ UNCHANGED <<reach, wire, ran, highest, stale>>

Holds(d) == row.epoch = mine[d] /\ row.holder = d

Renew(d) ==
    /\ reach[d] /\ mine[d] /= 0 /\ Holds(d) /\ age[d] < Lease
    /\ row' = [row EXCEPT !.renew = (@ + 1) % (MaxRenew + 1)]
    /\ age' = [age EXCEPT ![d] = 0]
    /\ UNCHANGED <<mine, seen, reach, job, wire, ran, highest, stale>>

\* A write that changed nothing, or a lease that ran out on its own clock.
StepDown(d) ==
    /\ mine[d] /= 0
    /\ (reach[d] /\ ~Holds(d)) \/ age[d] = Lease
    /\ mine' = [mine EXCEPT ![d] = 0]
    /\ age' = [age EXCEPT ![d] = 0]
    /\ UNCHANGED <<row, seen, reach, job, wire, ran, highest, stale>>

\* The intent and the epoch check are one atomic request.
Dispatch(d, j) ==
    /\ reach[d] /\ mine[d] /= 0
    /\ Holds(d)
    /\ job[j].state = "queued"
    /\ job' = [job EXCEPT ![j] = [state |-> "intent", epoch |-> mine[d]]]
    /\ stale' = (stale \/ mine[d] < row.epoch)
    /\ wire' = wire \cup {<<j, mine[d]>>}
    /\ UNCHANGED <<row, mine, seen, age, reach, ran, highest>>

\* A runner refuses a command older than the newest epoch it has seen. Commands can also be lost.
Deliver(j, e) ==
    /\ <<j, e>> \in wire
    /\ wire' = wire \ {<<j, e>>}
    /\ IF e >= highest /\ ran[j] < 2
       THEN /\ highest' = e
            /\ ran' = [ran EXCEPT ![j] = @ + 1]
       ELSE UNCHANGED <<highest, ran>>
    /\ UNCHANGED <<row, mine, seen, age, reach, job, stale>>

Lose(m) ==
    /\ m \in wire
    /\ wire' = wire \ {m}
    /\ UNCHANGED <<row, mine, seen, age, reach, job, ran, highest, stale>>

Result(d, j) ==
    /\ reach[d] /\ mine[d] /= 0 /\ Holds(d)
    /\ job[j].state \in {"intent", "unknown"} /\ ran[j] > 0
    /\ job' = [job EXCEPT ![j].state = "done"]
    /\ UNCHANGED <<row, mine, seen, age, reach, wire, ran, highest, stale>>

Next ==
    \/ \E d \in Devices : Tick(d) \/ Cut(d) \/ Look(d) \/ TakeOver(d) \/ Renew(d) \/ StepDown(d)
    \/ \E d \in Devices, j \in Jobs : Dispatch(d, j) \/ Result(d, j)
    \/ \E m \in wire : Deliver(m[1], m[2]) \/ Lose(m)

Spec == Init /\ [][Next]_vars

OneCoordinatorPerEpoch ==
    \A d, e \in Devices : (d /= e /\ mine[d] /= 0) => mine[d] /= mine[e]

NoStaleWriteApplied == ~stale

NoJobDispatchedTwice == \A j \in Jobs : ran[j] <= 1
==============================================================================
