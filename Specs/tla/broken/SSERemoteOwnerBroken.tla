------------------------ MODULE SSERemoteOwnerBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of SSERemoteOwner): the tab goes on with the numbers of its copy, and a client whose number is ahead is told that it has everything.
  TLC MUST reject this model by violating `LiveClientHasTheTab`.

  What a client's stream of one tab does when the device that runs the tab changes
  (docs/distributed-control-plane.md 9.7, Phase 2 item 7). Extends `SSEResyncReplay`, whose host never
  changes: `RemoteSSEBroker.catchUpLocked` on the device that runs the tab now, `TabBundle.recovered`,
  `TabMoves.returnRemoved`.

  Models:
    - a planned move keeps the tab's events and their numbers; the new device's ring starts empty
    - a lost device: the tab goes on from the last copy, without what came after it, and its numbers go on
      `Leap` past the last one the coordinator knew, which may be up to `Lag` behind what a client saw
    - a client reconnects with the number of the last event it has, whoever owns the tab by then
*)
EXTENDS Integers, Sequences

CONSTANTS MaxEvents, MaxOwners, RingCap, MaxReplayGap, Leap, Lag

VARIABLES
    owner,      \* 1..MaxOwners: how often the tab changed its device, plus one
    host,       \* the tab's events where it runs now, each named by the owner it came from: <<owner, number>>
    last,       \* the last number the owner gave out, or goes on from
    ring,       \* how many of the newest events its ring holds
    shipped,    \* how many of them the last copy has
    durable,    \* whether its saved events can be read
    mode,       \* "live" | "disconnected" | "resyncing"
    cursor,     \* the client's Last-Event-ID
    got,        \* the client's transcript
    held        \* events that came while it waits for the snapshot

vars == <<owner, host, last, ring, shipped, durable, mode, cursor, got, held>>

Min(a, b) == IF a <= b THEN a ELSE b
Max(a, b) == IF a >= b THEN a ELSE b
Number(e) == e[2]
After(n) == SelectSeq(host, LAMBDA e : Number(e) > n)
Top == MaxOwners * (MaxEvents + Leap)

TypeOK ==
    /\ owner \in 1..MaxOwners
    /\ Len(host) <= MaxEvents
    /\ last \in 0..Top
    /\ ring \in 0..RingCap /\ ring <= Len(host)
    /\ shipped \in 0..Len(host)
    /\ durable \in BOOLEAN
    /\ mode \in {"live", "disconnected", "resyncing"}
    /\ cursor \in 0..Top
    /\ Len(got) <= MaxEvents
    /\ Len(held) <= MaxEvents

Init ==
    /\ owner = 1 /\ host = <<>> /\ last = 0 /\ ring = 0 /\ shipped = 0 /\ durable = TRUE
    /\ mode = "live" /\ cursor = 0 /\ got = <<>> /\ held = <<>>

Publish ==
    /\ Len(host) < MaxEvents
    /\ LET e == <<owner, last + 1>> IN
         /\ host' = Append(host, e)
         /\ last' = last + 1
         /\ ring' = Min(ring + 1, RingCap)
         /\ cursor' = IF mode = "live" THEN last + 1 ELSE cursor
         /\ got' = IF mode = "live" THEN Append(got, e) ELSE got
         /\ held' = IF mode = "resyncing" THEN Append(held, e) ELSE held
    /\ UNCHANGED <<owner, shipped, durable, mode>>

Ship ==
    /\ shipped /= Len(host)
    /\ shipped' = Len(host)
    /\ UNCHANGED <<owner, host, last, ring, durable, mode, cursor, got, held>>

Toggle ==
    /\ durable' = ~durable
    /\ UNCHANGED <<owner, host, last, ring, shipped, mode, cursor, got, held>>

\* Every stream of the tab ends when it changes its device.
Cut == mode' = "disconnected" /\ held' = <<>> /\ UNCHANGED <<cursor, got>>

Move ==
    /\ owner < MaxOwners
    /\ owner' = owner + 1
    /\ ring' = 0
    /\ shipped' = Len(host)
    /\ Cut
    /\ UNCHANGED <<host, last, durable>>

Lose ==
    /\ owner < MaxOwners
    /\ \E known \in Max(0, last - Lag)..last :
         \* BUG: numbers a client has already seen are given out again.
         last' = IF shipped = 0 THEN 0 ELSE Number(host[shipped])
    /\ owner' = owner + 1
    /\ host' = SubSeq(host, 1, shipped)
    /\ ring' = 0
    /\ Cut
    /\ UNCHANGED <<shipped, durable>>

Disconnect ==
    /\ mode /= "disconnected"
    /\ Cut
    /\ UNCHANGED <<owner, host, last, ring, shipped, durable>>

Reconnect ==
    /\ mode = "disconnected"
    /\ LET missed == After(cursor)
           inRing == Len(missed) <= ring /\ ring > 0
       IN IF cursor = last THEN mode' = "live" /\ UNCHANGED <<cursor, got>>
          \* BUG: ahead of the owner counts as caught up.
          ELSE IF cursor > last THEN mode' = "live" /\ UNCHANGED <<cursor, got>>
          ELSE IF last - cursor <= MaxReplayGap /\ (inRing \/ durable)
               THEN mode' = "live" /\ cursor' = last /\ got' = got \o missed
          ELSE mode' = "resyncing" /\ UNCHANGED <<cursor, got>>
    /\ held' = <<>>
    /\ UNCHANGED <<owner, host, last, ring, shipped, durable>>

\* The snapshot holds the tab up to some event since the client asked; what was held goes after it, by offset.
Snapshot ==
    /\ mode = "resyncing"
    /\ mode' = "live" /\ cursor' = last /\ got' = host /\ held' = <<>>
    /\ UNCHANGED <<owner, host, last, ring, shipped, durable>>

Next == Publish \/ Ship \/ Toggle \/ Move \/ Lose \/ Disconnect \/ Reconnect \/ Snapshot

Spec == Init /\ [][Next]_vars

\* A client that is caught up has every event of the tab once, in order, and none that the tab lost.
LiveClientHasTheTab == mode = "live" => got = host /\ cursor = last
NumbersRise == \A i \in 1..(Len(host) - 1) : Number(host[i]) < Number(host[i + 1])
NoEventTwice == \A i, j \in 1..Len(got) : i /= j => got[i] /= got[j]
==============================================================================
