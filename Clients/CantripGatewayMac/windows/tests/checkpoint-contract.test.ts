import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  CHECKPOINT_CARRY_ON_PHRASES,
  CHECKPOINT_FENCE,
  CHECKPOINT_REASON_PHRASES,
  CHECKPOINT_REQUIRED,
  CHECKPOINT_SECTIONS,
  CONTEXT_ESTIMATE,
  CheckpointEngine,
  DEFAULT_CHECKPOINT_POLICY,
  checkpointRequestNote,
  estimateContextTokens,
  parseCheckpoint,
  type CheckpointPolicy,
} from "../src/main/host/checkpointEngine";
import {
  CHECKPOINT_DECISION_TYPES,
  TURN_EVENT_CONTRACT_VERSION,
  TURN_EVENT_TYPES,
  WINDOWS_TURN_CAPABILITIES,
  supportsCheckpoints,
  type BackendTurnCapabilities,
  type CheckpointDecision,
  type TurnEvent,
} from "../src/main/host/turnEvents";

/**
 * The shared turn-event contract (`Specs/turn-events/`): this host's engine must give the
 * decisions and segments written in the fixtures, which the macOS host's Swift engine replays
 * too (`TurnContractConformanceXCTests`).
 */
const SPEC = join(__dirname, "..", "..", "..", "..", "Specs", "turn-events");
const read = (name: string) => JSON.parse(readFileSync(join(SPEC, name), "utf8"));

interface FixtureStep { at?: number; event: TurnEvent; decisions?: CheckpointDecision[] }
interface FixtureTurn {
  name: string;
  capabilities: BackendTurnCapabilities;
  policy: Partial<CheckpointPolicy>;
  steps: FixtureStep[];
  segments: unknown;
  checkpoints: number;
}

const contract = read("turn-events.v1.json");
const turns: FixtureTurn[] = read("fixtures/turns.json").turns;
const support = read("fixtures/support.json");

describe("turn-event contract v1 on the Windows host", () => {
  it("declares the contract's events, decisions, policy and checkpoint parts", () => {
    expect(TURN_EVENT_CONTRACT_VERSION).toBe(contract.version);
    expect([...TURN_EVENT_TYPES]).toEqual(Object.keys(contract.events));
    expect([...CHECKPOINT_DECISION_TYPES]).toEqual(Object.keys(contract.decisions));
    expect(DEFAULT_CHECKPOINT_POLICY).toEqual(contract.policy);
    expect(CONTEXT_ESTIMATE).toEqual({
      overheadTokens: contract.estimate.overheadTokens,
      charactersPerToken: contract.estimate.charactersPerToken,
    });
    expect(CHECKPOINT_FENCE).toBe(contract.checkpoint.fence);
    expect(CHECKPOINT_SECTIONS).toEqual(contract.checkpoint.sections);
    expect(CHECKPOINT_REQUIRED).toEqual(contract.checkpoint.required);
    expect(CHECKPOINT_REASON_PHRASES).toEqual(contract.checkpoint.reasonPhrases);
    expect(CHECKPOINT_CARRY_ON_PHRASES).toEqual(contract.checkpoint.carryOnPhrases);
    for (const reason of Object.keys(contract.checkpoint.reasonPhrases)) {
      const note = checkpointRequestNote(reason as keyof typeof CHECKPOINT_REASON_PHRASES);
      expect(note).toContain(contract.checkpoint.reasonPhrases[reason]);
      for (const section of contract.checkpoint.sections) expect(note).toContain(`\n${section}: `);
    }
  });

  it("declares every hosted backend exactly as the checked-in capability table does", () => {
    const table = read("capabilities.v1.json").hosts.Windows as Record<string, Record<string, unknown>>;
    const fields = Object.keys(contract.capabilities.fields);
    const hosted = Object.entries(table).filter(([, row]) => row.hosted !== false);
    expect(Object.keys(WINDOWS_TURN_CAPABILITIES).sort()).toEqual(hosted.map(([name]) => name).sort());
    for (const [backend, row] of hosted) {
      const declared = WINDOWS_TURN_CAPABILITIES[backend];
      expect(Object.keys(declared).sort()).toEqual([...fields].sort());
      for (const field of fields) {
        expect(`${backend}.${field}=${declared[field as keyof BackendTurnCapabilities]}`).toBe(`${backend}.${field}=${row[field]}`);
      }
      // A backend is only called supported with a test that proves it.
      if (supportsCheckpoints(declared)) expect(String(row.proof ?? "")).not.toBe("");
      else expect(String(row.gap ?? "")).not.toBe("");
    }
  });

  it("replays every shared fixture with the fixture's decisions and segments", () => {
    expect(turns.length).toBeGreaterThanOrEqual(20);
    const replayed: string[] = [];
    for (const turn of turns) {
      const engine = new CheckpointEngine(turn.capabilities, turn.policy, 0);
      let at = 0;
      turn.steps.forEach((step, number) => {
        at = step.at ?? at;
        const decisions = engine.handle(step.event, at);
        expect({ turn: turn.name, step: number, decisions }).toEqual({ turn: turn.name, step: number, decisions: step.decisions ?? [] });
      });
      expect({ turn: turn.name, segments: engine.records(at) }).toEqual({ turn: turn.name, segments: turn.segments });
      expect({ turn: turn.name, checkpoints: engine.checkpoints }).toEqual({ turn: turn.name, checkpoints: turn.checkpoints });
      replayed.push(`${turn.name}=${engine.checkpoints}`);
    }
    // Printed so a run's output shows which fixtures were decided, next to the Swift run's.
    console.log(`turn-event fixtures replayed (TypeScript): ${replayed.length} turns; checkpoints ${replayed.join(" ")}`);
  });

  it("reads checkpoint blocks and estimates context as the fixtures say", () => {
    for (const item of support.parse) {
      const parsed = parseCheckpoint(item.reply);
      expect({ name: item.name, kind: parsed.kind }).toEqual({ name: item.name, kind: item.kind });
      expect(parsed.kind === "incomplete" ? parsed.missing : []).toEqual(item.missing);
      if (parsed.kind === "valid") {
        expect(parsed.text).toBe(item.text);
        if (item.sections) expect(parsed.sections).toEqual(item.sections);
      }
    }
    for (const item of support.estimate) expect(estimateContextTokens(item.characters)).toBe(item.tokens);
  });
});
