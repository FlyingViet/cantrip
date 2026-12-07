------------------------ MODULE ChildTabMergeRollout ------------------------
(*
  Formal protocol specification for Cantrip's Child-Tab Merge + Pre-Merge
  Verification Gate + Worktree Cleanup + `.Cantrip.app.pending` Host Rollout.

  Models:
    - Parent tab turn lifecycle (idle vs streaming) and uncommitted working tree
      (clean, dirty_disjoint, dirty_clashing, staged)
    - Child tab worktree lifecycle (working -> finished -> merging -> merged /
      conflict / discarded), pre-merge verification gate (`make check` /
      `.cantrip/pre-merge-check`), and `heldSignature` (`check:<tip>` vs
      checkout signature) retry suppression
    - `.Cantrip.app.pending` host rollout gating (never switches mid-turn,
      mid-merge, during quiet windows, or while Studio builds run)
*)
EXTENDS Integers

CONSTANTS
    MaxTip,         \* Bounded child commit counter
    MaxCheckout     \* Bounded parent checkout change counter

VARIABLES
    parentTurn,             \* "idle" | "streaming"
    parentTree,             \* "clean" | "dirty_disjoint" | "dirty_clashing" | "staged"
    parentEditsIntact,      \* BOOLEAN (must always stay TRUE)
    checkoutVersion,        \* 0..MaxCheckout
    childState,             \* "working" | "finished" | "merging" | "conflict" | "merged" | "discarded"
    childTip,               \* 1..MaxTip
    worktreeExists,         \* BOOLEAN
    checkResult,            \* "pass" | "fail"
    heldSig,                \* "none" | "checkout" | "check"
    heldTip,                \* 0..MaxTip
    heldCheckout,           \* 0..MaxCheckout
    checkRetriesSameTip,    \* 0..2 (must remain 0 — prevents retry spin-loops)
    mergeLock,              \* BOOLEAN
    quietWindow,            \* BOOLEAN
    studioBuildActive,      \* BOOLEAN
    pendingHostApp          \* "none" | "staged" | "switched"

vars == <<
    parentTurn, parentTree, parentEditsIntact, checkoutVersion,
    childState, childTip, worktreeExists, checkResult,
    heldSig, heldTip, heldCheckout, checkRetriesSameTip,
    mergeLock, quietWindow, studioBuildActive, pendingHostApp
>>

TypeOK ==
    /\ parentTurn \in {"idle", "streaming"}
    /\ parentTree \in {"clean", "dirty_disjoint", "dirty_clashing", "staged"}
    /\ parentEditsIntact \in BOOLEAN
    /\ checkoutVersion \in 0..MaxCheckout
    /\ childState \in {"working", "finished", "merging", "conflict", "merged", "discarded"}
    /\ childTip \in 1..MaxTip
    /\ worktreeExists \in BOOLEAN
    /\ checkResult \in {"pass", "fail"}
    /\ heldSig \in {"none", "checkout", "check"}
    /\ heldTip \in 0..MaxTip
    /\ heldCheckout \in 0..MaxCheckout
    /\ checkRetriesSameTip \in 0..2
    /\ mergeLock \in BOOLEAN
    /\ quietWindow \in BOOLEAN
    /\ studioBuildActive \in BOOLEAN
    /\ pendingHostApp \in {"none", "staged", "switched"}

Init ==
    /\ parentTurn = "streaming"
    /\ parentTree = "clean"
    /\ parentEditsIntact = TRUE
    /\ checkoutVersion = 0
    /\ childState = "working"
    /\ childTip = 1
    /\ worktreeExists = TRUE
    /\ checkResult = "pass"
    /\ heldSig = "none"
    /\ heldTip = 0
    /\ heldCheckout = 0
    /\ checkRetriesSameTip = 0
    /\ mergeLock = FALSE
    /\ quietWindow = FALSE
    /\ studioBuildActive = FALSE
    /\ pendingHostApp = "none"

\* 1. Parent turn toggles between streaming and idle.
\*    Transitioning to idle clears checkout-held signatures, NEVER pre-merge `check:` signatures.
ParentBecomesIdle ==
    /\ parentTurn = "streaming"
    /\ parentTurn' = "idle"
    /\ heldSig' = IF heldSig = "checkout" THEN "none" ELSE heldSig
    /\ UNCHANGED <<parentTree, parentEditsIntact, checkoutVersion, childState,
                   childTip, worktreeExists, checkResult, heldTip, heldCheckout,
                   checkRetriesSameTip, mergeLock, quietWindow, studioBuildActive, pendingHostApp>>

ParentStartsTurn ==
    /\ parentTurn = "idle"
    /\ pendingHostApp /= "switched"
    /\ parentTurn' = "streaming"
    /\ UNCHANGED <<parentTree, parentEditsIntact, checkoutVersion, childState,
                   childTip, worktreeExists, checkResult, heldSig, heldTip,
                   heldCheckout, checkRetriesSameTip, mergeLock, quietWindow,
                   studioBuildActive, pendingHostApp>>

\* 2. Parent modifies or commits its working tree (never during an active merge lock).
ParentChangesTree(nextTree) ==
    /\ ~mergeLock
    /\ nextTree \in {"clean", "dirty_disjoint", "dirty_clashing", "staged"}
    /\ nextTree /= parentTree
    /\ parentTree' = nextTree
    /\ checkoutVersion' = IF checkoutVersion < MaxCheckout THEN checkoutVersion + 1 ELSE checkoutVersion
    /\ UNCHANGED <<parentTurn, parentEditsIntact, childState, childTip,
                   worktreeExists, checkResult, heldSig, heldTip, heldCheckout,
                   checkRetriesSameTip, mergeLock, quietWindow, studioBuildActive, pendingHostApp>>

\* 3. Child tab finishes work or pushes a fix commit (advancing childTip unblocks check:<tip> hold).
ChildFinishes ==
    /\ childState = "working"
    /\ childState' = "finished"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, worktreeExists, checkResult, heldSig, heldTip,
                   heldCheckout, checkRetriesSameTip, mergeLock, quietWindow,
                   studioBuildActive, pendingHostApp>>

ChildCommitsFix(nextCheck) ==
    /\ childState \in {"finished", "conflict"}
    /\ ~mergeLock
    /\ worktreeExists
    /\ childTip < MaxTip
    /\ nextCheck \in {"pass", "fail"}
    /\ childTip' = childTip + 1
    /\ checkResult' = nextCheck
    /\ childState' = "finished"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   worktreeExists, heldSig, heldTip, heldCheckout,
                   checkRetriesSameTip, mergeLock, quietWindow, studioBuildActive, pendingHostApp>>

ToggleCheckEnvironment(nextCheck) ==
    /\ childState \in {"working", "finished"}
    /\ ~mergeLock
    /\ nextCheck \in {"pass", "fail"}
    /\ nextCheck /= checkResult
    /\ checkResult' = nextCheck
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childState, childTip, worktreeExists, heldSig, heldTip,
                   heldCheckout, checkRetriesSameTip, mergeLock, quietWindow,
                   studioBuildActive, pendingHostApp>>

\* 4. Busy-merge or idle-merge attempt acquires mergeLock only if not already held for same signature.
BeginMergeAttempt ==
    /\ childState = "finished"
    /\ ~mergeLock
    /\ worktreeExists
    /\ ~(heldSig = "check" /\ heldTip = childTip)
    /\ ~(parentTurn = "streaming" /\ heldSig = "checkout" /\ heldCheckout = checkoutVersion /\ heldTip = childTip)
    /\ mergeLock' = TRUE
    /\ childState' = "merging"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, worktreeExists, checkResult, heldSig, heldTip,
                   heldCheckout, checkRetriesSameTip, quietWindow, studioBuildActive, pendingHostApp>>

\* 5a. Hold merge because parent is working with staged or clashing dirty edits (never clobbers parent).
MergeHoldForParentCheckout ==
    /\ childState = "merging"
    /\ mergeLock
    /\ parentTurn = "streaming"
    /\ parentTree \in {"staged", "dirty_clashing"}
    /\ childState' = "finished"
    /\ mergeLock' = FALSE
    /\ heldSig' = "checkout"
    /\ heldCheckout' = checkoutVersion
    /\ heldTip' = childTip
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, worktreeExists, checkResult, checkRetriesSameTip,
                   quietWindow, studioBuildActive, pendingHostApp>>

\* 5b. Idle merge hits a git conflict on clashing files -> enters conflict state with worktree preserved.
MergeHitsConflictWhenIdle ==
    /\ childState = "merging"
    /\ mergeLock
    /\ parentTurn = "idle"
    /\ parentTree = "dirty_clashing"
    /\ childState' = "conflict"
    /\ mergeLock' = FALSE
    /\ heldSig' = "none"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, worktreeExists, checkResult, heldTip, heldCheckout,
                   checkRetriesSameTip, quietWindow, studioBuildActive, pendingHostApp>>

\* 5c. Pre-merge verification gate fails -> holds with `check:<tip>` signature (no retry spin-loop).
MergeBlockedByPreMergeCheck ==
    /\ childState = "merging"
    /\ mergeLock
    /\ ~(parentTurn = "streaming" /\ parentTree \in {"staged", "dirty_clashing"})
    /\ ~(parentTurn = "idle" /\ parentTree = "dirty_clashing")
    /\ checkResult = "fail"
    /\ childState' = "finished"
    /\ mergeLock' = FALSE
    /\ heldSig' = "check"
    /\ heldTip' = childTip
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, worktreeExists, checkResult, heldCheckout,
                   checkRetriesSameTip, quietWindow, studioBuildActive, pendingHostApp>>

\* 5d. Clean merge succeeds -> atomically lands commit, releases lock, and removes child worktree.
MergeSucceeds ==
    /\ childState = "merging"
    /\ mergeLock
    /\ ~(parentTurn = "streaming" /\ parentTree \in {"staged", "dirty_clashing"})
    /\ ~(parentTurn = "idle" /\ parentTree = "dirty_clashing")
    /\ checkResult = "pass"
    /\ childState' = "merged"
    /\ mergeLock' = FALSE
    /\ worktreeExists' = FALSE
    /\ heldSig' = "none"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, checkResult, heldTip, heldCheckout,
                   checkRetriesSameTip, quietWindow, studioBuildActive, pendingHostApp>>

\* 6. Explicit user Discard (never allowed while mergeLock is held).
DiscardChild ==
    /\ childState \in {"finished", "conflict"}
    /\ ~mergeLock
    /\ childState' = "discarded"
    /\ worktreeExists' = FALSE
    /\ heldSig' = "none"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childTip, checkResult, heldTip, heldCheckout,
                   checkRetriesSameTip, mergeLock, quietWindow, studioBuildActive, pendingHostApp>>

\* 7. `.Cantrip.app.pending` host rollout staging & safe switch (outside quiet hours, builds, and active turns/merges).
StageHostUpdate ==
    /\ pendingHostApp = "none"
    /\ pendingHostApp' = "staged"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childState, childTip, worktreeExists, checkResult, heldSig,
                   heldTip, heldCheckout, checkRetriesSameTip, mergeLock,
                   quietWindow, studioBuildActive>>

ToggleQuietWindow ==
    /\ pendingHostApp /= "switched"
    /\ quietWindow' = ~quietWindow
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childState, childTip, worktreeExists, checkResult, heldSig,
                   heldTip, heldCheckout, checkRetriesSameTip, mergeLock,
                   studioBuildActive, pendingHostApp>>

ToggleStudioBuild ==
    /\ pendingHostApp /= "switched"
    /\ studioBuildActive' = ~studioBuildActive
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childState, childTip, worktreeExists, checkResult, heldSig,
                   heldTip, heldCheckout, checkRetriesSameTip, mergeLock,
                   quietWindow, pendingHostApp>>

SwitchPendingHostApp ==
    /\ pendingHostApp = "staged"
    /\ parentTurn = "idle"
    /\ ~mergeLock
    /\ childState \in {"merged", "discarded"}
    /\ ~quietWindow
    /\ ~studioBuildActive
    /\ pendingHostApp' = "switched"
    /\ UNCHANGED <<parentTurn, parentTree, parentEditsIntact, checkoutVersion,
                   childState, childTip, worktreeExists, checkResult, heldSig,
                   heldTip, heldCheckout, checkRetriesSameTip, mergeLock,
                   quietWindow, studioBuildActive>>

StutterAfterSwitched ==
    /\ pendingHostApp = "switched"
    /\ UNCHANGED vars

Next ==
    \/ ParentBecomesIdle
    \/ ParentStartsTurn
    \/ \E t \in {"clean", "dirty_disjoint", "dirty_clashing", "staged"} : ParentChangesTree(t)
    \/ ChildFinishes
    \/ \E c \in {"pass", "fail"} : ChildCommitsFix(c)
    \/ \E c \in {"pass", "fail"} : ToggleCheckEnvironment(c)
    \/ BeginMergeAttempt
    \/ MergeHoldForParentCheckout
    \/ MergeHitsConflictWhenIdle
    \/ MergeBlockedByPreMergeCheck
    \/ MergeSucceeds
    \/ DiscardChild
    \/ StageHostUpdate
    \/ ToggleQuietWindow
    \/ ToggleStudioBuild
    \/ SwitchPendingHostApp
    \/ StutterAfterSwitched

Spec == Init /\ [][Next]_vars

\* ---------------- Safety Invariants ----------------

ParentEditsNeverClobbered ==
    parentEditsIntact

NoMergeWhileCheckFailed ==
    (childState = "merged") => (heldSig /= "check")

NoCheckRetrySpinLoop ==
    checkRetriesSameTip = 0

NoWorktreeCleanupDuringActiveMerge ==
    (childState \in {"working", "finished", "merging", "conflict"}) => worktreeExists

CleanWorktreeAfterTerminal ==
    (childState \in {"merged", "discarded"}) => ~worktreeExists

MergeLockConsistent ==
    mergeLock <=> (childState = "merging")

NoHostSwitchWhileBusyOrQuiet ==
    (pendingHostApp = "switched") =>
        (parentTurn = "idle" /\ ~mergeLock /\ ~quietWindow /\ ~studioBuildActive /\ childState \in {"merged", "discarded"})

=============================================================================
