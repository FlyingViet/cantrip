# Cantrip TLA+ Protocol Specifications

Compact formal protocol specifications checked exhaustively with TLC (`tla2tools.jar`, cached outside git in `~/.cache/Cantrip/tools/tla2tools.jar`) using OpenJDK via:

```bash
make check-formal
```

## Specifications

| Spec | Scope | Key Safety Invariants |
|---|---|---|
| [`DuplexVoiceLifecycle.tla`](DuplexVoiceLifecycle.tla) | Watch/iOS client ↔ Mac host (`DuplexVoiceGateway`/`DuplexVoiceBrain`/`WatchSurfaceStore`) ↔ Studio Speech I/O | `NoStuckMuteOnIdleOrFallback`, `NoInactiveRuntimeSpinLoop`, `AudioActiveBeforeWebSocket` (TN3135), `GrantRenewedBeforeRevocation`, `NoStaleAudioAfterBargeIn`, `WarmSessionPreservedWhileConnected`, `GroundedSurfacesOnly`, `NoFallbackResurrection` |
| [`ChildTabMergeRollout.tla`](ChildTabMergeRollout.tla) | Parent turn + working tree ↔ Child worktrees + pre-merge verification gate + `heldSignature` ↔ `.Cantrip.app.pending` host rollout | `ParentEditsNeverClobbered`, `NoMergeWhileCheckFailed`, `NoCheckRetrySpinLoop`, `NoWorktreeCleanupDuringActiveMerge`, `CleanWorktreeAfterTerminal`, `MergeLockConsistent`, `NoHostSwitchWhileBusyOrQuiet` |

## Generated Artifacts

Running `make check-formal` (or `Scripts/check-formal.sh`) runs TLC with `-dump dot,actionlabels` and projects each verified reachable state graph into Mermaid `stateDiagram-v2` diagrams:

- [`charts/DuplexVoiceLifecycle.mmd`](charts/DuplexVoiceLifecycle.mmd)
- [`charts/ChildTabMergeRollout.mmd`](charts/ChildTabMergeRollout.mmd)
- [`charts/tlc-summary.json`](charts/tlc-summary.json)
