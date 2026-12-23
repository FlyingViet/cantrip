-------------------------- MODULE SessionMoveBroken --------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of SessionMove): an answer that didn't come is
  taken for a failure, so the source's copy goes on while the kernel says the tab moved.
  TLC MUST reject this model by violating `OnlyTheOwnerWorks`.

  Moving a tab, idle or in the middle of a turn, between two devices of a cluster (`TabMoves.move`, `TabMoves.reconcile`,
  `ClusterRunner`, `ClusterKernel.moveSession`; docs/distributed-control-plane.md 7.2-7.5).

  The kernel's compare-and-set of `owner` and `epoch` decides who runs the tab. Any answer after
  it can be lost: the coordinator then goes on, and the device's next report settles the rest.

  Models:
    - an open copy per device (`runs`) that takes no new turn while a move holds it (`held`)
    - a bundle that arrived and waits to be opened (`staged`, the epoch it is for)
    - the tab's turn (`turn`): it parks at a checkpoint, travels in the bundle (`carries`) and goes on
      where the tab opens, or at the source when the move comes to nothing (`ChatSessionMove`)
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
    staged,         \* [Devices -> 0..MaxEpoch]: 0 is none
    turn,           \* [Devices -> "none" | "running" | "parked"]: the copy's turn
    carries,        \* [Devices -> BOOLEAN]: the bundle waiting there has an open turn in it
    open            \* BOOLEAN: a turn was begun and hasn't ended (seen from outside)

vars == <<owner, epoch, phase, runs, held, staged, turn, carries, open>>
work == <<turn, carries, open>>

Other(d) == CHOOSE e \in Devices : e /= d

TypeOK ==
    /\ owner \in Devices
    /\ epoch \in 1..MaxEpoch
    /\ phase \in {"idle", "exported", "staged", "placed", "opened"}
    /\ runs \in [Devices -> BOOLEAN]
    /\ held \in [Devices -> BOOLEAN]
    /\ staged \in [Devices -> 0..MaxEpoch]
    /\ turn \in [Devices -> {"none", "running", "parked"}]
    /\ carries \in [Devices -> BOOLEAN]
    /\ open \in BOOLEAN

Init ==
    /\ owner = "a"
    /\ epoch = 1
    /\ phase = "idle"
    /\ runs = [d \in Devices |-> d = "a"]
    /\ held = [d \in Devices |-> FALSE]
    /\ staged = [d \in Devices |-> 0]
    /\ turn = [d \in Devices |-> "none"]
    /\ carries = [d \in Devices |-> FALSE]
    /\ open = FALSE

\* A copy that isn't held may begin a turn, and a running turn may end.
Begin(d) ==
    /\ runs[d] /\ ~held[d] /\ turn[d] = "none"
    /\ turn' = [turn EXCEPT ![d] = "running"]
    /\ open' = TRUE
    /\ UNCHANGED <<owner, epoch, phase, runs, held, staged, carries>>

End(d) ==
    /\ turn[d] = "running"
    /\ turn' = [turn EXCEPT ![d] = "none"]
    /\ open' = FALSE
    /\ UNCHANGED <<owner, epoch, phase, runs, held, staged, carries>>

GoOn(d) == [turn EXCEPT ![d] = IF @ = "parked" THEN "running" ELSE @]

\* The source's copy starts nothing from here on. Two epochs must be left: the move and its way back.
Export ==
    /\ phase = "idle"
    /\ runs[owner]
    /\ epoch + 2 <= MaxEpoch
    /\ held' = [held EXCEPT ![owner] = TRUE]
    /\ phase' = "exported"
    /\ UNCHANGED <<owner, epoch, runs, staged>>
    /\ turn' = [turn EXCEPT ![owner] = IF @ = "running" THEN "parked" ELSE @]
    /\ UNCHANGED <<carries, open>>

\* The bundle arrived. A copy still open there never heard that the tab left it, and closes.
Stage ==
    /\ phase = "exported"
    /\ staged' = [staged EXCEPT ![Other(owner)] = epoch + 1]
    /\ runs' = [runs EXCEPT ![Other(owner)] = FALSE]
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "staged"
    /\ UNCHANGED <<owner, epoch>>
    /\ turn' = [turn EXCEPT ![Other(owner)] = "none"]
    /\ carries' = [carries EXCEPT ![Other(owner)] = turn[owner] = "parked"]
    /\ UNCHANGED open

\* Anything that fails before the compare-and-set is undone; the discard may be lost.
Undo ==
    /\ phase \in {"exported", "staged"}
    /\ held' = [held EXCEPT ![owner] = FALSE]
    /\ \/ staged' = [staged EXCEPT ![Other(owner)] = 0]
       \/ staged' = staged
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs>>
    /\ turn' = GoOn(owner)
    /\ UNCHANGED <<carries, open>>

Place ==
    /\ phase = "staged"
    /\ owner' = Other(owner)
    /\ epoch' = epoch + 1
    /\ phase' = "placed"
    /\ UNCHANGED <<runs, held, staged>>
    /\ UNCHANGED work

Open(d) ==
    /\ runs' = [runs EXCEPT ![d] = TRUE]
    /\ held' = [held EXCEPT ![d] = FALSE]
    /\ staged' = [staged EXCEPT ![d] = 0]
    /\ turn' = [turn EXCEPT ![d] = IF carries[d] THEN "running" ELSE "none"]
    /\ UNCHANGED <<carries, open>>

Activate ==
    /\ phase = "placed"
    /\ Open(owner)
    /\ phase' = "opened"
    /\ UNCHANGED <<owner, epoch>>

ActivateUnheard ==
    /\ phase = "placed"
    /\ phase' = "opened"
    /\ UNCHANGED <<owner, epoch, runs, held, staged>>
    /\ UNCHANGED work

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
    /\ turn' = GoOn(Other(owner))
    /\ UNCHANGED <<carries, open>>

Retire ==
    /\ phase = "opened"
    /\ runs' = [runs EXCEPT ![Other(owner)] = FALSE]
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, staged>>
    /\ turn' = [turn EXCEPT ![Other(owner)] = "none"]
    /\ UNCHANGED <<carries, open>>

RetireUnheard ==
    /\ phase = "opened"
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs, held, staged>>
    /\ UNCHANGED work

\* A device reports what it holds; the coordinator settles it against the kernel.
Reconcile(d) ==
    /\ phase = "idle"
    /\ \/ /\ staged[d] /= 0
          /\ IF owner = d /\ staged[d] = epoch
             THEN Open(d)
             ELSE /\ staged' = [staged EXCEPT ![d] = 0]
                  /\ UNCHANGED <<runs, held, turn, carries, open>>
       \/ /\ runs[d]
          /\ owner /= d
          /\ runs' = [runs EXCEPT ![d] = FALSE]
          /\ held' = [held EXCEPT ![d] = FALSE]
          /\ turn' = [turn EXCEPT ![d] = "none"]
          /\ UNCHANGED <<staged, carries, open>>
    /\ UNCHANGED <<owner, epoch, phase>>

\* BUG: undoes a move after the compare-and-set.
GiveUp ==
    /\ phase \in {"placed", "opened"}
    /\ held' = [held EXCEPT ![Other(owner)] = FALSE]
    /\ phase' = "idle"
    /\ UNCHANGED <<owner, epoch, runs, staged>>
    /\ turn' = GoOn(Other(owner))
    /\ UNCHANGED <<carries, open>>

Next ==
    \/ Export \/ Stage \/ Undo \/ Place
    \/ Activate \/ ActivateUnheard \/ ActivateRefused
    \/ Retire \/ RetireUnheard \/ GiveUp
    \/ \E d \in Devices : Reconcile(d) \/ Begin(d) \/ End(d)

Spec == Init /\ [][Next]_vars

\* A copy that can start a turn is the one the kernel names, so never two at once.
OnlyTheOwnerWorks == \A d \in Devices : (runs[d] /\ ~held[d]) => owner = d

\* A turn runs on one device, the kernel's, and an open one is never lost: it runs or is parked at the
\* owner, or waits there in the bundle.
TurnRunsOnce == \A d \in Devices : turn[d] = "running" => (owner = d /\ open)
TurnKept == open => (turn[owner] /= "none" \/ (staged[owner] = epoch /\ carries[owner]))
NotLeftParked == phase = "idle" => turn[owner] /= "parked"

\* The tab is open where the kernel says, or its bundle for exactly this epoch waits there.
NeverLost == runs[owner] \/ staged[owner] = epoch

\* No move leaves the tab it belongs to unable to work.
OwnerIsNotLeftHeld == phase = "idle" => ~(runs[owner] /\ held[owner])

===============================================================================
