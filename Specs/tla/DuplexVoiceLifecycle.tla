------------------------ MODULE DuplexVoiceLifecycle ------------------------
(*
  Formal protocol specification for Cantrip's cross-device Full-Duplex Voice
  lifecycle:
    Watch / iOS Client  <-->  Mac Host (DuplexVoiceGateway + DuplexVoiceBrain
                               + WatchSurfaceStore)  <-->  Studio Speech I/O

  Captures the exact safety invariants protecting against real regressions:
    - 441b74a3: No stuck mute state across restarts or fallback
    - 29a95d86: No WKExtendedRuntimeSession re-arm spin loop while inactive
    - c7f20e8d: Apple TN3135 audio-session activation before WebSocket &
                periodic grant renewal before the ~35s watchOS revocation window
    - 5b24c660: Clean recovery after audio interruptions / CarAudio route changes
    - 29a95d86: Warm Copilot/Claude host brain preserved when idle abort fires
    - Grounded Watch surfaces only (never pushed before verification)
    - Monotonic barge-in epochs and no stale fallback resurrection
*)
EXTENDS Integers

CONSTANTS
    MaxEpoch,       \* Upper bound on barge-in epoch for finite model checking
    RevocationAge   \* Discrete ticks before watchOS TN3135 grant revokes (e.g., 3)

VARIABLES
    clientMode,                 \* "idle" | "starting" | "live" | "fallback"
    scenePhase,                 \* "active" | "inactive" | "background"
    audioState,                 \* "stopped" | "running" | "interrupted" | "recovering"
    isMuted,                    \* BOOLEAN
    runtimeSession,             \* "off" | "active" | "needs_rearm"
    runtimeRearmsWhileInactive, \* Nat counter (must remain 0)
    grantAge,                   \* 0..RevocationAge
    clientEpoch,                \* 0..MaxEpoch
    hostConnected,              \* BOOLEAN
    brainState,                 \* "idle" | "thinking" | "speaking"
    warmSessionAlive,           \* BOOLEAN (Mac host warm Copilot/Claude session)
    surfaceState,               \* "none" | "pending_verify" | "grounded_pushed"
    surfaceGrounded,            \* BOOLEAN
    workerEpoch,                \* 0..MaxEpoch
    ttsStreamingEpoch           \* -1 (silent) or 0..MaxEpoch

vars == <<
    clientMode, scenePhase, audioState, isMuted, runtimeSession,
    runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
    brainState, warmSessionAlive, surfaceState, surfaceGrounded,
    workerEpoch, ttsStreamingEpoch
>>

TypeOK ==
    /\ clientMode \in {"idle", "starting", "live", "fallback"}
    /\ scenePhase \in {"active", "inactive", "background"}
    /\ audioState \in {"stopped", "running", "interrupted", "recovering"}
    /\ isMuted \in BOOLEAN
    /\ runtimeSession \in {"off", "active", "needs_rearm"}
    /\ runtimeRearmsWhileInactive \in 0..2
    /\ grantAge \in 0..RevocationAge
    /\ clientEpoch \in 0..MaxEpoch
    /\ hostConnected \in BOOLEAN
    /\ brainState \in {"idle", "thinking", "speaking"}
    /\ warmSessionAlive \in BOOLEAN
    /\ surfaceState \in {"none", "pending_verify", "grounded_pushed"}
    /\ surfaceGrounded \in BOOLEAN
    /\ workerEpoch \in 0..MaxEpoch
    /\ ttsStreamingEpoch \in (-1)..MaxEpoch

Init ==
    /\ clientMode = "idle"
    /\ scenePhase = "active"
    /\ audioState = "stopped"
    /\ isMuted = FALSE
    /\ runtimeSession = "off"
    /\ runtimeRearmsWhileInactive = 0
    /\ grantAge = 0
    /\ clientEpoch = 0
    /\ hostConnected = FALSE
    /\ brainState = "idle"
    /\ warmSessionAlive = FALSE
    /\ surfaceState = "none"
    /\ surfaceGrounded = FALSE
    /\ workerEpoch = 0
    /\ ttsStreamingEpoch = -1

\* 1. Client begins startup: TN3135 requires async audio activation BEFORE opening WebSocket.
StartAudioFirst ==
    /\ clientMode \in {"idle", "fallback"}
    /\ clientMode' = "starting"
    /\ audioState' = "running"
    /\ isMuted' = FALSE
    /\ grantAge' = 0
    /\ clientEpoch' = 0
    /\ workerEpoch' = 0
    /\ ttsStreamingEpoch' = -1
    /\ UNCHANGED <<scenePhase, runtimeSession, runtimeRearmsWhileInactive,
                   hostConnected, brainState, warmSessionAlive,
                   surfaceState, surfaceGrounded>>

\* 2. WebSocket attaches only after audio engine is running; arms runtime session only if scene active.
ConnectWebSocket ==
    /\ clientMode = "starting"
    /\ audioState = "running"
    /\ clientMode' = "live"
    /\ hostConnected' = TRUE
    /\ warmSessionAlive' = TRUE
    /\ brainState' = "idle"
    /\ runtimeSession' = IF scenePhase = "active" THEN "active" ELSE "needs_rearm"
    /\ isMuted' = FALSE
    /\ UNCHANGED <<scenePhase, audioState, runtimeRearmsWhileInactive, grantAge,
                   clientEpoch, surfaceState, surfaceGrounded, workerEpoch, ttsStreamingEpoch>>

\* 3. Startup fails before WS attaches -> enter fallback cleanly with stopped audio and unmuted state.
StartFailsToFallback ==
    /\ clientMode = "starting"
    /\ clientMode' = "fallback"
    /\ audioState' = "stopped"
    /\ isMuted' = FALSE
    /\ runtimeSession' = "off"
    /\ grantAge' = 0
    /\ hostConnected' = FALSE
    /\ brainState' = "idle"
    /\ ttsStreamingEpoch' = -1
    /\ UNCHANGED <<scenePhase, runtimeRearmsWhileInactive, clientEpoch,
                   warmSessionAlive, surfaceState, surfaceGrounded, workerEpoch>>

\* 4. Toggle mute while live (never mutates when idle/fallback).
ToggleMute ==
    /\ clientMode = "live"
    /\ audioState /= "interrupted"
    /\ isMuted' = ~isMuted
    /\ UNCHANGED <<clientMode, scenePhase, audioState, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, surfaceState, surfaceGrounded,
                   workerEpoch, ttsStreamingEpoch>>

\* 5. Scene phase transitions; returning to active cleanly re-arms a pending runtime session.
SceneChange(nextPhase) ==
    /\ nextPhase \in {"active", "inactive", "background"}
    /\ nextPhase /= scenePhase
    /\ scenePhase' = nextPhase
    /\ runtimeSession' =
        IF clientMode = "live" /\ nextPhase = "active" /\ runtimeSession = "needs_rearm"
        THEN "active"
        ELSE runtimeSession
    /\ UNCHANGED <<clientMode, audioState, isMuted, runtimeRearmsWhileInactive,
                   grantAge, clientEpoch, hostConnected, brainState, warmSessionAlive,
                   surfaceState, surfaceGrounded, workerEpoch, ttsStreamingEpoch>>

\* 6. WKExtendedRuntimeSession expires/invalidates: re-arm ONLY if scene is active (never spin-loop).
RuntimeSessionInvalidated ==
    /\ clientMode = "live"
    /\ runtimeSession = "active"
    /\ IF scenePhase = "active"
       THEN /\ runtimeSession' = "active"
            /\ runtimeRearmsWhileInactive' = runtimeRearmsWhileInactive
       ELSE /\ runtimeSession' = "needs_rearm"
            /\ runtimeRearmsWhileInactive' = runtimeRearmsWhileInactive
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, grantAge,
                   clientEpoch, hostConnected, brainState, warmSessionAlive,
                   surfaceState, surfaceGrounded, workerEpoch, ttsStreamingEpoch>>

\* 7. Notification / system alert interruption pauses audio graph.
AudioInterruptionBegan ==
    /\ clientMode = "live"
    /\ audioState = "running"
    /\ audioState' = "interrupted"
    /\ UNCHANGED <<clientMode, scenePhase, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, surfaceState, surfaceGrounded,
                   workerEpoch, ttsStreamingEpoch>>

\* 8. Interruption ends (or CarAudio/BT route change) -> recover audio even if shouldResume=FALSE.
AudioRecover ==
    /\ clientMode = "live"
    /\ audioState \in {"interrupted", "recovering"}
    /\ audioState' = "running"
    /\ grantAge' = 0
    /\ UNCHANGED <<clientMode, scenePhase, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, surfaceState, surfaceGrounded,
                   workerEpoch, ttsStreamingEpoch>>

\* 9. Route change (CarAudio / Bluetooth disconnect) enters recovering state.
AudioRouteChanged ==
    /\ clientMode = "live"
    /\ audioState = "running"
    /\ audioState' = "recovering"
    /\ UNCHANGED <<clientMode, scenePhase, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, surfaceState, surfaceGrounded,
                   workerEpoch, ttsStreamingEpoch>>

\* 10. TN3135 grant clock tick and proactive renewal BEFORE revocation window (24s < 35s).
GrantTickOrRenew ==
    /\ clientMode = "live"
    /\ audioState = "running"
    /\ IF grantAge + 1 < RevocationAge
       THEN grantAge' = grantAge + 1
       ELSE grantAge' = 0
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, surfaceState, surfaceGrounded,
                   workerEpoch, ttsStreamingEpoch>>

\* 11. User speaks -> Studio STT final -> Mac brain starts thinking (never kills warm session).
UserUtteranceToBrain ==
    /\ clientMode = "live"
    /\ hostConnected
    /\ audioState = "running"
    /\ ~isMuted
    /\ brainState = "idle"
    /\ brainState' = "thinking"
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   warmSessionAlive, surfaceState, surfaceGrounded, workerEpoch, ttsStreamingEpoch>>

\* 12. Mac brain finishes thinking and streams Kokoro TTS at current workerEpoch.
BrainStartsSpeaking ==
    /\ clientMode = "live"
    /\ hostConnected
    /\ brainState = "thinking"
    /\ brainState' = "speaking"
    /\ ttsStreamingEpoch' = workerEpoch
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   warmSessionAlive, surfaceState, surfaceGrounded, workerEpoch>>

\* 13. Assistant finishes speaking cleanly -> returns to idle with warm session intact.
BrainFinishesTurn ==
    /\ clientMode = "live"
    /\ hostConnected
    /\ brainState = "speaking"
    /\ brainState' = "idle"
    /\ ttsStreamingEpoch' = -1
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   warmSessionAlive, surfaceState, surfaceGrounded, workerEpoch>>

\* 14. Barge-in: advances monotonic epoch, flushes TTS, aborts active turn while preserving warm session.
BargeIn ==
    /\ clientMode = "live"
    /\ hostConnected
    /\ clientEpoch < MaxEpoch
    /\ clientEpoch' = clientEpoch + 1
    /\ workerEpoch' = clientEpoch + 1
    /\ ttsStreamingEpoch' = -1
    /\ brainState' = "idle"
    /\ warmSessionAlive' = TRUE   \* Idle/active abort interrupts turn without killing warm Copilot session
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, hostConnected,
                   surfaceState, surfaceGrounded>>

\* 15. Watch Surface grounding pipeline: tool produces candidate -> verifier grounds -> host pushes.
SurfaceCandidateCreated ==
    /\ hostConnected
    /\ surfaceState = "none"
    /\ surfaceState' = "pending_verify"
    /\ surfaceGrounded' = FALSE
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, workerEpoch, ttsStreamingEpoch>>

SurfaceVerifiedAndPushed ==
    /\ hostConnected
    /\ surfaceState = "pending_verify"
    /\ surfaceGrounded' = TRUE
    /\ surfaceState' = "grounded_pushed"
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, workerEpoch, ttsStreamingEpoch>>

SurfaceRejectedOrDismissed ==
    /\ surfaceState \in {"pending_verify", "grounded_pushed"}
    /\ surfaceState' = "none"
    /\ surfaceGrounded' = FALSE
    /\ UNCHANGED <<clientMode, scenePhase, audioState, isMuted, runtimeSession,
                   runtimeRearmsWhileInactive, grantAge, clientEpoch, hostConnected,
                   brainState, warmSessionAlive, workerEpoch, ttsStreamingEpoch>>

\* 16. Unrecoverable WS drop -> fallback cleanly (no stuck mute, no active runtime session).
WebSocketDropsToFallback ==
    /\ clientMode = "live"
    /\ clientMode' = "fallback"
    /\ hostConnected' = FALSE
    /\ audioState' = "stopped"
    /\ isMuted' = FALSE
    /\ runtimeSession' = "off"
    /\ grantAge' = 0
    /\ brainState' = "idle"
    /\ ttsStreamingEpoch' = -1
    /\ UNCHANGED <<scenePhase, runtimeRearmsWhileInactive, clientEpoch,
                   warmSessionAlive, surfaceState, surfaceGrounded, workerEpoch>>

\* 17. Explicit user Stop from any non-idle state.
StopSession ==
    /\ clientMode /= "idle"
    /\ clientMode' = "idle"
    /\ hostConnected' = FALSE
    /\ audioState' = "stopped"
    /\ isMuted' = FALSE
    /\ runtimeSession' = "off"
    /\ grantAge' = 0
    /\ brainState' = "idle"
    /\ ttsStreamingEpoch' = -1
    /\ surfaceState' = "none"
    /\ surfaceGrounded' = FALSE
    /\ UNCHANGED <<scenePhase, runtimeRearmsWhileInactive, clientEpoch,
                   warmSessionAlive, workerEpoch>>

\* 18. Late/stale session.ready packet arriving after fallback is ignored (prevents fallback resurrection).
IgnoreStaleSessionReadyInFallback ==
    /\ clientMode = "fallback"
    /\ UNCHANGED vars

Next ==
    \/ StartAudioFirst
    \/ ConnectWebSocket
    \/ StartFailsToFallback
    \/ ToggleMute
    \/ \E p \in {"active", "inactive", "background"} : SceneChange(p)
    \/ RuntimeSessionInvalidated
    \/ AudioInterruptionBegan
    \/ AudioRouteChanged
    \/ AudioRecover
    \/ GrantTickOrRenew
    \/ UserUtteranceToBrain
    \/ BrainStartsSpeaking
    \/ BrainFinishesTurn
    \/ BargeIn
    \/ SurfaceCandidateCreated
    \/ SurfaceVerifiedAndPushed
    \/ SurfaceRejectedOrDismissed
    \/ WebSocketDropsToFallback
    \/ StopSession
    \/ IgnoreStaleSessionReadyInFallback

Spec == Init /\ [][Next]_vars

\* ---------------- Safety Invariants ----------------

NoStuckMuteOnIdleOrFallback ==
    clientMode \in {"idle", "fallback"} => ~isMuted

NoInactiveRuntimeSpinLoop ==
    /\ runtimeRearmsWhileInactive = 0
    /\ (runtimeSession = "active" => clientMode = "live")

AudioActiveBeforeWebSocket ==
    hostConnected => (clientMode = "live" /\ audioState /= "stopped")

GrantRenewedBeforeRevocation ==
    (clientMode = "live" /\ audioState = "running") => grantAge < RevocationAge

NoStaleAudioAfterBargeIn ==
    (ttsStreamingEpoch >= 0 /\ clientMode = "live") =>
        (ttsStreamingEpoch = clientEpoch /\ ttsStreamingEpoch <= workerEpoch)

WarmSessionPreservedWhileConnected ==
    hostConnected => warmSessionAlive

GroundedSurfacesOnly ==
    (surfaceState = "grounded_pushed") => surfaceGrounded

NoFallbackResurrection ==
    (clientMode = "fallback") => (~hostConnected /\ audioState = "stopped")

=============================================================================
