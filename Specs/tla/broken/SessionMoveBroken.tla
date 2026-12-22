-------------------------- MODULE SessionMoveBroken --------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of SessionMove): an answer that didn't come is
  taken for a failure, so the source's copy goes on while the kernel says the tab moved.
  TLC MUST reject this model by violating `OnlyTheOwnerWorks`.

  Moving an idle tab between two devices of a cluster (`TabMoves.move`, `TabMoves.reconcile`,
  `ClusterRunner`, `ClusterKernel.moveSession`; docs/distributed-control-plane.md 7.2-7.5).

  The kernel's compare-and-set of `owner` and `epoch` decides who runs the tab. Any answer after
  it can be lost: the coordinator then goes on, and the device's next report settles the rest.

  Models:
    - an open copy per device (`runs`) that takes no new turn while a move holds it (`held`)
    - a bundle that arrived and waits to be opened (`staged`, the epoch it is for)
    - a refused opening (the tab goes back at a new epoch) and lost discard, activate and retire steps
  Assumption: Cantrip doesn't quit on a device between export and retire. A copy it reopens then has
  no hold, but clients reach a tab only through the coordinator, which asks `owner`.
*)
EXTENDS Naturals

CONSTANTS
    Devices,        \* {"a", "b"}
    MaxEpoch

VARIABLES
    owner,          \* Devices: where the kernel says the tab runs
    epoch,          \* 1..MaxEpoch
    phase,          \* "idle" | "exported" | "staged" | "placed" | "opened"
    runs,           \* [Devices -> BOOLEAN]: the tab is open there
    held,           \* [Devices -> BOOLEAN]: that copy starts nothing
    staged          \* [Devices -> 0..MaxEpoch]: 0 is none

vars == <<owner, epoch, phase, runs, held, staged>>

Other(d) == CHOOSE e \in Devices : e /= d

TypeOK ==
    /\ owner \in Devices
    /\ epoch \in 1..MaxEpoch
    /\ phase \in {"idle", "exported", "staged", "placed", "opened"}
    /\ runs \in [Devices -> BOOLEAN]
    /\ held \in [Devices -> BOOLEAN]
    /\ staged \in [Devices -> 0..MaxEpoch]

Init ==
    /\ owner = "a"
    /\ epoch = 1
    /\ phase = "idle"
    /\ runs = [d \in Devices |-> d = "a"]
    /\ held = [d \in Devices |-> FALSE]
    /\ staged = [d \in Devices |-> 0]

\* The source's copy starts nothing from here on. Two epochs must be left: the move and its way back.
Export ==
    /\ phase = "idle"
    /\ runs[owner]
    /\ epoch + 2 <= MaxEpoch
    /\ held' = [held EXCEPT ![owner] = TRUE]
    /\ phase' = "exported"
    /\ UNCHANGED <<owner, epoch, runs, staged>>

\* The bundle arrived. A copy still open there never heard that the tab left it, and closes.
Stage ==
    /\ phase = "exported"
    /\ staged' = [staged EXCEPT ![Other(owner)] = epoch + 1]
    /\ runs' = [runs EXCEPT ![Other(owner)] = FALSE]
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "staged"
    /\ UNCHANGED <<owner, epoch>>

\* Anything that fails before the compare-and-set is undone; the discard may be lost.
Undo ==
    /\ phase \in {"exported", "staged"}
    /\ held' = [held EXCEPT ![owner] = FALSE]
    /\ \/ staged' = [staged EXCEPT ![Other(owner)] = 0]
       \/ staged' = staged
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs>>

Place ==
    /\ phase = "staged"
    /\ owner' = Other(owner)
    /\ epoch' = epoch + 1
    /\ phase' = "placed"
    /\ UNCHANGED <<runs, held, staged>>

Open(d) ==
    /\ runs' = [runs EXCEPT ![d] = TRUE]
    /\ held' = [held EXCEPT ![d] = FALSE]
    /\ staged' = [staged EXCEPT ![d] = 0]

Activate ==
    /\ phase = "placed"
    /\ Open(owner)
    /\ phase' = "opened"
    /\ UNCHANGED <<owner, epoch>>

ActivateUnheard ==
    /\ phase = "placed"
    /\ phase' = "opened"
    /\ UNCHANGED <<owner, epoch, runs, held, staged>>

\* The device said no, so it didn't open the tab: back to the source at a new epoch.
ActivateRefused ==
    /\ phase = "placed"
    /\ owner' = Other(owner)
    /\ epoch' = epoch + 1
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ \/ staged' = [staged EXCEPT ![owner] = 0]
       \/ staged' = staged
    /\ phase' = "idle"
    /\ UNCHANGED runs

Retire ==
    /\ phase = "opened"
    /\ runs' = [runs EXCEPT ![Other(owner)] = FALSE]
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, staged>>

RetireUnheard ==
    /\ phase = "opened"
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs, held, staged>>

\* A device reports what it holds; the coordinator settles it against the kernel.
Reconcile(d) ==
    /\ phase = "idle"
    /\ \/ /\ staged[d] /= 0
          /\ IF owner = d /\ staged[d] = epoch
             THEN Open(d)
             ELSE /\ staged' = [staged EXCEPT ![d] = 0]
                  /\ UNCHANGED <<runs, held>>
       \/ /\ runs[d]
          /\ owner /= d
          /\ runs' = [runs EXCEPT ![d] = FALSE]
          /\ held' = [held EXCEPT ![d] = FALSE]
          /\ UNCHANGED staged
    /\ UNCHANGED <<owner, epoch, phase>>

\* BUG: undoes a move after the compare-and-set.
GiveUp ==
    /\ phase \in {"placed", "opened"}
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs, staged>>

Next ==
    \/ Export \/ Stage \/ Undo \/ Place
    \/ Activate \/ ActivateUnheard \/ ActivateRefused
    \/ Retire \/ RetireUnheard \/ GiveUp
    \/ \E d \in Devices : Reconcile(d)

Spec == Init /\ [][Next]_vars

\* A copy that can start a turn is the one the kernel names, so never two at once.
OnlyTheOwnerWorks == \A d \in Devices : (runs[d] /\ ~held[d]) => owner = d

\* The tab is open where the kernel says, or its bundle for exactly this epoch waits there.
NeverLost == runs[owner] \/ staged[owner] = epoch

\* No move leaves the tab it belongs to unable to work.
OwnerIsNotLeftHeld == phase = "idle" => ~(runs[owner] /\ held[owner])

===============================================================================
