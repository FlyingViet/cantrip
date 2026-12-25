# Cantrip TLA+ Protocol Specifications

Compact formal protocol specifications checked exhaustively with TLC (`tla2tools.jar`, cached outside git in `~/.cache/Cantrip/tools/tla2tools.jar`) using OpenJDK via:

```bash
make check-formal
```

Every newly added protocol specification also pairs with a deliberately broken negative-control model under [`broken/`](broken/) that TLC must reject with an explicit counterexample trace.

## Specifications

| Spec | Negative Control (`broken/`) | Scope | Key Safety Invariants |
|---|---|---|---|
| [`DuplexVoiceLifecycle.tla`](DuplexVoiceLifecycle.tla) | — | Watch/iOS client ↔ Mac host (`DuplexVoiceGateway`/`DuplexVoiceBrain`/`WatchSurfaceStore`) ↔ Studio Speech I/O | `NoStuckMuteOnIdleOrFallback`, `NoInactiveRuntimeSpinLoop`, `AudioActiveBeforeWebSocket` (TN3135), `GrantRenewedBeforeRevocation`, `NoStaleAudioAfterBargeIn`, `WarmSessionPreservedWhileConnected`, `GroundedSurfacesOnly`, `NoFallbackResurrection` |
| [`ChildTabMergeRollout.tla`](ChildTabMergeRollout.tla) | — | Parent turn + working tree ↔ Child worktrees + pre-merge verification gate + `heldSignature` ↔ `.Cantrip.app.pending` host rollout | `ParentEditsNeverClobbered`, `NoMergeWhileCheckFailed`, `NoCheckRetrySpinLoop`, `NoWorktreeCleanupDuringActiveMerge`, `CleanWorktreeAfterTerminal`, `MergeLockConsistent`, `NoHostSwitchWhileBusyOrQuiet` |
| [`BackendFailoverLifecycle.tla`](BackendFailoverLifecycle.tla) | [`BackendFailoverLifecycleBroken.tla`](broken/BackendFailoverLifecycleBroken.tla) | Primary + fallback backend chain, usage-limit / `"Individual quota reached"` / fail-closed classification, `predicted_limited` last-resort routing, and 0-token `emptyTurnFailure` | `NoSilentEmptySuccess`, `ExplicitNonFailoverStaysPut`, `FailClosedNeverHaltsWithUsableBackup`, `PredictedLimitNeverBlocksLastResort`, `BoundedAttemptsNoLoops` |
| [`SSEResyncReplay.tla`](SSEResyncReplay.tla) | [`SSEResyncReplayBroken.tla`](broken/SSEResyncReplayBroken.tla) | `RemoteSSEBroker.catchUpLocked` ring vs durable SQLite replay vs batched `resync`, live delta buffering during pending snapshot, and client offset-deduplicated merge | `CursorNeverExceedsPublished`, `NoGappedReplay`, `NoLostOrDuplicatedEvents`, `LiveClientMatchesHostTranscript` |
| [`InputPromptDelivery.tla`](InputPromptDelivery.tla) | [`InputPromptDeliveryBroken.tla`](broken/InputPromptDeliveryBroken.tla) | `ChatSession.receiveInput` open-ended vs timed lifetimes, `sessionsStatus` `pendingInputCount` broadcasts, and `CantripRemoteModel.reconcileOpenTabInputs` / post-reconnect refresh | `HostCountConsistent`, `OpenEndedPromptNeverAutoDismisses`, `PendingPromptVisibleOrRefreshArmed`, `SettledOpenTabAlwaysShowsPendingPrompt` |
| [`MCPRelayIdentity.tla`](MCPRelayIdentity.tla) | [`MCPRelayIdentityBroken.tla`](broken/MCPRelayIdentityBroken.tla) | `MCPRelay.authenticatePeer` kernel peer PID tab verification, outermost `CANTRIP_BACKEND` process-tree stamp, and `WorkspaceSandboxRuntimeRegistry` host-launched backend tracking across failover | `EveryLegitimateSpawnAccepted`, `AcceptedBackendIsAuthorizedOrStamped`, `StampedCallerCannotImpersonateSibling`, `UnauthorizedCallersAlwaysRejected` |
| [`SessionMove.tla`](SessionMove.tla) | [`SessionMoveBroken.tla`](broken/SessionMoveBroken.tla) | `TabMoves.move` / `TabMoves.reconcile`: an idle tab handed from one cluster device to another (export, stage, kernel compare-and-set, activate, retire) with any answer after the compare-and-set lost | `OnlyTheOwnerWorks`, `NeverLost`, `OwnerIsNotLeftHeld` |
| [`SteeringNoteDelivery.tla`](SteeringNoteDelivery.tla) | [`SteeringNoteDeliveryBroken.tla`](broken/SteeringNoteDeliveryBroken.tla) | A note sent into a running turn: `TabControl.startSteering`, late or missing receipts, a context checkpoint and switch (`carryNotes`), the end of a turn (`requeueUnreadSteeringNotes`) | `NoNoteLost`, `ReceiptsAreTrue` |
| [`CoordinatorLease.tla`](CoordinatorLease.tla) | [`CoordinatorLeaseBroken.tla`](broken/CoordinatorLeaseBroken.tla) | `KernelStore`, `CoordinatorLease`, `CoordinatorSeat`, `StoreCommitter`: the coordinator row three voters share, with stalled and stopped devices, lost and late answers and late commands | `OneCoordinatorPerEpoch`, `NoStaleWriteApplied`, `NoJobDispatchedTwice` |
| [`StandbyPromotion.tla`](StandbyPromotion.tla) | [`StandbyPromotionBroken.tla`](broken/StandbyPromotionBroken.tla) | `ClusterKernel.copy`, `apply`, `promote`, `divergence`, `ClusterSuccession.refusal`: two devices, an asynchronous copy, promotion by hand and a split that heals | `NoSilentLoss`, `OneCoordinatorOnceHealed`, `RevocationSurvivesPromotion`, `RevocationNotForgotten`, `RunnerObeysNewest` |
| [`SessionOwnership.tla`](SessionOwnership.tla) | [`SessionOwnershipBroken.tla`](broken/SessionOwnershipBroken.tla) | `ClusterKernel.moveSession`, `beginIntent`, `TabMoves.takeOver`: who may write a session after its runner is lost, and outside actions across that loss | `OneWriterPerEpoch`, `NoStaleAppend`, `ActionAtMostOnce`, `ResumesFromShipped` |
| [`SSERemoteOwner.tla`](SSERemoteOwner.tla) | [`SSERemoteOwnerBroken.tla`](broken/SSERemoteOwnerBroken.tla) | `RemoteSSEBroker.catchUpLocked`, `TabBundle.recovered`, `TabMoves.returnRemoved`: a client's stream of a tab whose device changes, by a move or because it was lost | `LiveClientHasTheTab`, `NumbersRise`, `NoEventTwice` |

## Checked against the code

`BackendFailoverLifecycle`, `SSEResyncReplay`, `InputPromptDelivery`, `MCPRelayIdentity`, `CoordinatorLease` and
`StandbyPromotion` are not only model-checked. `Scripts/verify-gate`
([`Verification/README.md`](../../Verification/README.md)) records seeded runs of the real Swift
code and replays them through an executable form of each spec (`Verification/specs/`), which must
reach exactly the state count TLC reports. Doing that changed four specs to say what the code does:

- `BackendFailoverLifecycle`: a turn with nothing usable still starts on the primary (it is never
  "exhausted" before sending), and a usage-limit error on a backend already in an outage leaves it
  in the outage state.
- `MCPRelayIdentity`: a host stamp is the caller's backend identity and is not checked against the
  backends recorded for the tab; an unrecognised stamp counts as none; an unstamped caller that
  claims nothing is given a backend from the tab's authorized set. The first of these is stated as
  an assumption in the spec and tracked as `relay-backend-without-registry-backing` under
  `unresolved_failures` in `Verification/ledger.json`. `UnlaunchedBackendAlwaysRejected` became
  `AcceptedBackendIsAuthorizedOrStamped` for that reason.
- `CoordinatorLease`: the store's yes and the device that hears it are two steps, because the answer can
  be lost or late; a device that lost its lease goes on in its epoch if the row is still its own.
- `StandbyPromotion`: when a split heals, a removal made on the losing side doesn't reach the winner. It
  is in the review copy, like every other change there (design section 4.3).

## Generated Artifacts

Running `make check-formal` (or `Scripts/check-formal.sh`) runs TLC across all 12 specs, verifies counterexamples on all 10 broken negative-control models, and projects each verified reachable state graph (`-dump dot,actionlabels`) into Mermaid `stateDiagram-v2` diagrams under [`charts/`](charts/) alongside [`charts/tlc-summary.json`](charts/tlc-summary.json). `SessionMove`, `SteeringNoteDelivery`, `SessionOwnership`, `SSERemoteOwner`, `CoordinatorLease` and `StandbyPromotion` are checked without a chart. `MCPRelayIdentity` is checked without a dump or chart: its graph has about 60 million transitions, and dumping it takes TLC from under three minutes to over ten. `CANTRIP_FORMAL_OUT_DIR=<dir>` writes the charts and summary there instead of into the repository.
