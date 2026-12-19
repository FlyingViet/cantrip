--------------------------- MODULE SSEResyncReplay ---------------------------
(*
  Formal protocol specification for Cantrip's SSE Catch-Up & Snapshot Resync
  Protocol (`RemoteSSEBroker.catchUpLocked` + client `CantripSSETextMerge` /
  `beginSSEResync` / `holdForSSEResync` / `finishSSEResync`).

  Models:
    - Monotonic sequence numbers 1..MaxSeq published as 1-chunk text deltas
    - Bounded in-memory ring buffer of capacity RingCap (evicts older frames)
    - Optional durable SQLite event store (can be unavailable/truncated)
    - Bounded replay sequence gap MaxReplayGap
    - Client disconnect at arbitrary lag, reconnect with Last-Event-ID,
      persistent `resyncPending` across mid-resync disconnects until snapshot
      completion, live deltas buffered during pending snapshot without
      prematurely advancing the committed `Last-Event-ID` cursor, and
      offset-based deduplicating merge when the snapshot completes
*)
EXTENDS Integers, Sequences

CONSTANTS
    MaxSeq,         \* Max published events in trace (e.g. 5)
    RingCap,        \* In-memory ring capacity per session (e.g. 2)
    MaxReplayGap    \* Max sequence gap eligible for frame-by-frame replay (e.g. 3)

VARIABLES
    publishedSeq,       \* 0..MaxSeq
    ringFloor,          \* 1..(MaxSeq + 1): oldest seq currently retained in memory ring
    durableAvailable,   \* BOOLEAN: whether full durable SQLite replay rows are readable
    clientMode,         \* "live" | "disconnected" | "resyncing"
    resyncPending,      \* BOOLEAN: stays TRUE across drops until HTTP snapshot lands
    clientCursor,       \* 0..MaxSeq: committed Last-Event-ID cursor
    clientDelivered,    \* Seq(1..MaxSeq): ordered chunks merged into client transcript
    resyncSnapBase,     \* 0..MaxSeq: publishedSeq floor when current resync stream attached
    resyncBuffer,       \* Seq(1..MaxSeq): live deltas buffered during pending snapshot
    lastCatchUpKind,    \* "none" | "empty" | "replay" | "resync"
    lastReplaySeqs      \* Seq(1..MaxSeq): frames emitted on most recent replay

vars == <<
    publishedSeq, ringFloor, durableAvailable, clientMode, resyncPending,
    clientCursor, clientDelivered, resyncSnapBase, resyncBuffer,
    lastCatchUpKind, lastReplaySeqs
>>

Max(a, b) == IF a >= b THEN a ELSE b

RECURSIVE RangeSeq(_, _)
RangeSeq(lo, hi) ==
    IF lo > hi THEN <<>>
    ELSE <<lo>> \o RangeSeq(lo + 1, hi)

\* Offset-aware client chunk merge (`CantripSSETextMerge.apply`):
\* Chunk k starts at offset (k - 1) of length 1.
\*   - If k = Len(delivered) + 1: exact next offset -> append k
\*   - If k <= Len(delivered): already covered by snapshot or prior frame -> duplicate no-op
\*   - If k > Len(delivered) + 1: forward gap -> records out-of-order chunk (violating prefix invariant!)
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
    /\ durableAvailable \in BOOLEAN
    /\ clientMode \in {"live", "disconnected", "resyncing"}
    /\ resyncPending \in BOOLEAN
    /\ clientCursor \in 0..MaxSeq
    /\ clientDelivered \in Seq(1..MaxSeq)
    /\ Len(clientDelivered) <= MaxSeq
    /\ resyncSnapBase \in 0..MaxSeq
    /\ resyncBuffer \in Seq(1..MaxSeq)
    /\ Len(resyncBuffer) <= MaxSeq
    /\ lastCatchUpKind \in {"none", "empty", "replay", "resync"}
    /\ lastReplaySeqs \in Seq(1..MaxSeq)
    /\ Len(lastReplaySeqs) <= MaxSeq

Init ==
    /\ publishedSeq = 0
    /\ ringFloor = 1
    /\ durableAvailable = FALSE
    /\ clientMode = "live"
    /\ resyncPending = FALSE
    /\ clientCursor = 0
    /\ clientDelivered = <<>>
    /\ resyncSnapBase = 0
    /\ resyncBuffer = <<>>
    /\ lastCatchUpKind = "none"
    /\ lastReplaySeqs = <<>>

\* Host publishes the next streaming delta (seq = publishedSeq + 1).
\* While `resyncing`, the delta is buffered in `resyncBuffer` and `clientCursor`
\* stays at the last committed seq until `CompleteResyncSnapshot` applies both.
PublishDelta ==
    /\ publishedSeq < MaxSeq
    /\ LET nextSeq == publishedSeq + 1
           nextFloor == Max(1, nextSeq - RingCap + 1)
       IN /\ publishedSeq' = nextSeq
          /\ ringFloor' = nextFloor
          /\ IF clientMode = "live" THEN
                 /\ clientCursor' = nextSeq
                 /\ clientDelivered' = MergeChunk(clientDelivered, nextSeq)
                 /\ UNCHANGED <<resyncSnapBase, resyncBuffer>>
             ELSE IF clientMode = "resyncing" THEN
                 /\ resyncBuffer' = Append(resyncBuffer, nextSeq)
                 /\ UNCHANGED <<clientCursor, clientDelivered, resyncSnapBase>>
             ELSE
                 UNCHANGED <<clientCursor, clientDelivered, resyncSnapBase, resyncBuffer>>
          /\ UNCHANGED <<durableAvailable, clientMode, resyncPending,
                         lastCatchUpKind, lastReplaySeqs>>

ToggleDurableStore ==
    /\ durableAvailable' = ~durableAvailable
    /\ UNCHANGED <<publishedSeq, ringFloor, clientMode, resyncPending,
                   clientCursor, clientDelivered, resyncSnapBase, resyncBuffer,
                   lastCatchUpKind, lastReplaySeqs>>

ClientDisconnect ==
    /\ clientMode \in {"live", "resyncing"}
    /\ clientMode' = "disconnected"
    /\ resyncBuffer' = <<>>
    /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, resyncPending,
                   clientCursor, clientDelivered, resyncSnapBase,
                   lastCatchUpKind, lastReplaySeqs>>

\* Client reconnects with committed `Last-Event-ID = clientCursor`.
\* If an earlier resync never finished (`resyncPending = TRUE`), reconnect keeps
\* resync armed at `resyncSnapBase' = publishedSeq` until the HTTP snapshot lands.
ClientReconnect ==
    /\ clientMode = "disconnected"
    /\ IF resyncPending THEN
           /\ clientMode' = "resyncing"
           /\ resyncPending' = TRUE
           /\ resyncSnapBase' = publishedSeq
           /\ resyncBuffer' = <<>>
           /\ lastCatchUpKind' = "resync"
           /\ lastReplaySeqs' = <<>>
           /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, clientCursor, clientDelivered>>
       ELSE IF clientCursor = publishedSeq THEN
           /\ clientMode' = "live"
           /\ resyncPending' = FALSE
           /\ lastCatchUpKind' = "empty"
           /\ lastReplaySeqs' = <<>>
           /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, clientCursor,
                          clientDelivered, resyncSnapBase, resyncBuffer>>
       ELSE IF (publishedSeq - clientCursor) > MaxReplayGap THEN
           /\ clientMode' = "resyncing"
           /\ resyncPending' = TRUE
           /\ resyncSnapBase' = publishedSeq
           /\ resyncBuffer' = <<>>
           /\ lastCatchUpKind' = "resync"
           /\ lastReplaySeqs' = <<>>
           /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, clientCursor, clientDelivered>>
       ELSE IF publishedSeq > 0 /\ ringFloor <= clientCursor + 1 THEN
           LET frames == RangeSeq(clientCursor + 1, publishedSeq)
           IN /\ clientMode' = "live"
              /\ resyncPending' = FALSE
              /\ clientCursor' = publishedSeq
              /\ clientDelivered' = MergeMany(clientDelivered, frames)
              /\ lastCatchUpKind' = "replay"
              /\ lastReplaySeqs' = frames
              /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, resyncSnapBase, resyncBuffer>>
       ELSE IF durableAvailable THEN
           LET frames == RangeSeq(clientCursor + 1, publishedSeq)
           IN /\ clientMode' = "live"
              /\ resyncPending' = FALSE
              /\ clientCursor' = publishedSeq
              /\ clientDelivered' = MergeMany(clientDelivered, frames)
              /\ lastCatchUpKind' = "replay"
              /\ lastReplaySeqs' = frames
              /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, resyncSnapBase, resyncBuffer>>
       ELSE
           /\ clientMode' = "resyncing"
           /\ resyncPending' = TRUE
           /\ resyncSnapBase' = publishedSeq
           /\ resyncBuffer' = <<>>
           /\ lastCatchUpKind' = "resync"
           /\ lastReplaySeqs' = <<>>
           /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, clientCursor, clientDelivered>>

\* Batched HTTP snapshot arrives for any host state `snapSeq` between when
\* resync attached (`resyncSnapBase`) and current `publishedSeq`, followed by
\* `finishSSEResync` replaying `resyncBuffer` through offset-deduplicated merge.
CompleteResyncSnapshot ==
    /\ clientMode = "resyncing"
    /\ \E snapSeq \in resyncSnapBase..publishedSeq :
           /\ clientMode' = "live"
           /\ resyncPending' = FALSE
           /\ clientCursor' = publishedSeq
           /\ clientDelivered' = MergeMany(RangeSeq(1, snapSeq), resyncBuffer)
           /\ resyncBuffer' = <<>>
           /\ UNCHANGED <<publishedSeq, ringFloor, durableAvailable, resyncSnapBase,
                          lastCatchUpKind, lastReplaySeqs>>

Next ==
    \/ PublishDelta
    \/ ToggleDurableStore
    \/ ClientDisconnect
    \/ ClientReconnect
    \/ CompleteResyncSnapshot

Spec == Init /\ [][Next]_vars

\* ============================================================================
\* Safety Invariants
\* ============================================================================

\* 1. Client sequence cursor never runs ahead of the host's published sequence.
CursorNeverExceedsPublished ==
    clientCursor <= publishedSeq

\* 2. Every frame-by-frame replay emitted by the broker is strictly contiguous
\*    with zero skipped sequence numbers (handoff 7F4956AC / fc1e4b6e).
NoGappedReplay ==
    lastCatchUpKind = "replay" =>
        /\ Len(lastReplaySeqs) > 0
        /\ \A i \in 1..(Len(lastReplaySeqs) - 1) :
               lastReplaySeqs[i + 1] = lastReplaySeqs[i] + 1

\* 3. No lost, out-of-order, or duplicated chunks ever enter the client transcript.
NoLostOrDuplicatedEvents ==
    \A i \in 1..Len(clientDelivered) : clientDelivered[i] = i

\* 4. Whenever the client stream is live (caught up or post-resync), its
\*    transcript equals the exact complete host transcript 1..publishedSeq.
LiveClientMatchesHostTranscript ==
    clientMode = "live" =>
        /\ ~resyncPending
        /\ clientCursor = publishedSeq
        /\ clientDelivered = RangeSeq(1, publishedSeq)

===============================================================================
