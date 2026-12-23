/**
 * The normalized turn-event contract (`Specs/turn-events/turn-events.v1.json`): what a backend
 * adapter reports about a running turn on every Cantrip host, whatever the backend's own wire
 * format. The checkpoint engine (`checkpointEngine.ts`) reads these and nothing else. The macOS
 * host has the same types in `Sources/Cantrip/TurnEvents.swift`; `make check` keeps both and the
 * contract in step, and both replay `Specs/turn-events/fixtures/`.
 */
export const TURN_EVENT_CONTRACT_VERSION = 1;

export type CheckpointReason = "context" | "toolCalls" | "inputTokens" | "wallTime" | "move";
export type HoldReason = "lease" | "backgroundWork" | "pendingInput";
export type CarryOnReason = "incomplete" | "lease" | "backgroundWork";

/** One normalized event of a running turn. */
export type TurnEvent =
  /** A tool call of the root agent or one of its agents began. Sent once per call ID. */
  | { type: "toolStarted"; id: string; subagent?: boolean }
  | { type: "toolEnded"; id: string; state: "succeeded" | "failed" | "cancelled" }
  /** One model call with the input it carried, cached tokens included. */
  | { type: "modelCall"; inputTokens: number | null; cachedTokens?: number; outputTokens?: number; subagent?: boolean; estimated?: boolean }
  /** Reply text the root agent wrote. */
  | { type: "text"; text: string }
  /** A note delivered now is read before the agent's next model call: a root tool call has just started. */
  | { type: "safePoint"; backgroundWork?: boolean; pendingInput?: boolean; deliverable?: boolean }
  /** The host could not act on the engine's last `request` or `switch` decision. */
  | { type: "hold"; why: HoldReason }
  | { type: "noteDelivery"; state: "sent" | "failed" }
  | { type: "turnEnded"; backgroundWork?: boolean }
  /** The backend's session was replaced: the next message starts a new one. */
  | { type: "sessionReset" };

export const TURN_EVENT_TYPES = [
  "toolStarted", "toolEnded", "modelCall", "text", "safePoint", "hold", "noteDelivery", "turnEnded", "sessionReset",
] as const;

/** What the checkpoint engine tells the host to do after an event. */
export type CheckpointDecision =
  | { type: "request"; reason: CheckpointReason; channel: "midTurn" | "toolResult" }
  | { type: "defer"; reason: CheckpointReason; why: HoldReason }
  | { type: "lapse" }
  | { type: "repair"; missing: string[] }
  | { type: "carryOn"; why: CarryOnReason }
  | { type: "switch"; reason: CheckpointReason; segment: number }
  | { type: "checkpointWritten"; reason: CheckpointReason; segment: number }
  | { type: "finish" };

export const CHECKPOINT_DECISION_TYPES = [
  "request", "defer", "lapse", "repair", "carryOn", "switch", "checkpointWritten", "finish",
] as const;

/**
 * What a backend adapter declares about itself on this host. The same four fields, with the
 * same values, as the macOS host's `BackendTurnCapabilities`;
 * `Specs/turn-events/capabilities.v1.json` lists every declaration and the test that proves it.
 */
export interface BackendTurnCapabilities {
  noteDelivery: "midTurn" | "toolResult" | "none";
  contextUsage: "reported" | "estimated";
  sessionReset: "native" | "none";
  backgroundWork: "tracked" | "none";
}

export const UNSUPPORTED_TURN_CAPABILITIES: BackendTurnCapabilities = {
  noteDelivery: "none", contextUsage: "estimated", sessionReset: "none", backgroundWork: "none",
};

/** A long turn on this backend can be checkpointed. */
export function supportsCheckpoints(capabilities: BackendTurnCapabilities): boolean {
  return capabilities.noteDelivery !== "none" && capabilities.sessionReset === "native";
}

/**
 * The Windows host's backends. Each turn is one CLI process, so a session is replaced by not
 * resuming it, and nothing of a turn outlives it. Claude Code and Codex take a message into a
 * running turn; Copilot (ACP prompt) and Antigravity (`agy -p`) take none, and this host has no
 * MCP relay of its own to carry a note in a tool result, so their turns keep one context.
 */
export const WINDOWS_TURN_CAPABILITIES: Record<string, BackendTurnCapabilities> = {
  "Claude Code": { noteDelivery: "midTurn", contextUsage: "reported", sessionReset: "native", backgroundWork: "none" },
  "Codex": { noteDelivery: "midTurn", contextUsage: "reported", sessionReset: "native", backgroundWork: "none" },
  "Copilot": { noteDelivery: "none", contextUsage: "estimated", sessionReset: "native", backgroundWork: "none" },
  "Antigravity": { noteDelivery: "none", contextUsage: "estimated", sessionReset: "native", backgroundWork: "none" },
};

export function turnCapabilities(backend: string): BackendTurnCapabilities {
  return WINDOWS_TURN_CAPABILITIES[backend] ?? UNSUPPORTED_TURN_CAPABILITIES;
}
