------------------------ MODULE SSEResyncReplayBroken ------------------------
(*
  NEGATIVE CONTROL (deliberately broken variant of SSEResyncReplay):
  Reproduces pre-fc1e4b6e (handoff 7F4956AC) bug where reconnecting after older
  events were evicted from the in-memory ring replays only the surviving ring
  tail `[ringFloor..publishedSeq]` instead of triggering a batched `resync`.
  TLC MUST reject this model by violating `NoLostOrDuplicatedEvents` /
  `LiveClientMatchesHostTranscript`.
*)
EXTENDS Integers, Sequences

CONSTANTS
    MaxSeq, RingCap, MaxReplayGap

VARIABLES
    publishedSeq, ringFloor, clientMode, clientCursor, clientDelivered

vars == <<publishedSeq, ringFloor, clientMode, clientCursor, clientDelivered>>

Max(a, b) == IF a >= b THEN a ELSE b

RECURSIVE RangeSeq(_, _)
RangeSeq(lo, hi) ==
    IF lo > hi THEN <<>>
    ELSE <<lo>> \o RangeSeq(lo + 1, hi)

MergeChunk(delivered, k) ==
    IF k <= Len(delivered) THEN delivered
    ELSE Append(delivered, k)

RECURSIVE MergeMany(_, _)
MergeMany(delivered, chunks) ==
    IF Len(chunks) = 0 THEN delivered
    ELSE MergeMany(MergeChunk(delivered, Head(chunks)), Tail(chunks))

TypeOK ==
    /\ publishedSeq \in 0..MaxSeq
    /\ ringFloor \in 1..(MaxSeq + 1)
    /\ clientMode \in {"live", "disconnected"}
    /\ clientCursor \in 0..MaxSeq
    /\ clientDelivered \in Seq(1..MaxSeq)

Init ==
    /\ publishedSeq = 0
    /\ ringFloor = 1
    /\ clientMode = "live"
    /\ clientCursor = 0
    /\ clientDelivered = <<>>

PublishDelta ==
    /\ publishedSeq < MaxSeq
    /\ LET nextSeq == publishedSeq + 1
           nextFloor == Max(1, nextSeq - RingCap + 1)
       IN /\ publishedSeq' = nextSeq
          /\ ringFloor' = nextFloor
          /\ IF clientMode = "live" THEN
                 /\ clientCursor' = nextSeq
                 /\ clientDelivered' = MergeChunk(clientDelivered, nextSeq)
             ELSE
                 UNCHANGED <<clientCursor, clientDelivered>>
          /\ UNCHANGED <<clientMode>>

ClientDisconnect ==
    /\ clientMode = "live"
    /\ clientMode' = "disconnected"
    /\ UNCHANGED <<publishedSeq, ringFloor, clientCursor, clientDelivered>>

\* BUG: Replays surviving ring frames `Max(clientCursor + 1, ringFloor)..publishedSeq`
\* even when `ringFloor > clientCursor + 1` (evicted frames dropped silently!).
ClientReconnectBroken ==
    /\ clientMode = "disconnected"
    /\ LET startSeq == Max(clientCursor + 1, ringFloor)
           frames == RangeSeq(startSeq, publishedSeq)
       IN /\ clientMode' = "live"
          /\ clientCursor' = publishedSeq
          /\ clientDelivered' = MergeMany(clientDelivered, frames)
          /\ UNCHANGED <<publishedSeq, ringFloor>>

Next ==
    \/ PublishDelta
    \/ ClientDisconnect
    \/ ClientReconnectBroken

Spec == Init /\ [][Next]_vars

NoLostOrDuplicatedEvents ==
    \A i \in 1..Len(clientDelivered) : clientDelivered[i] = i

LiveClientMatchesHostTranscript ==
    clientMode = "live" =>
        /\ clientCursor = publishedSeq
        /\ clientDelivered = RangeSeq(1, publishedSeq)

===============================================================================
