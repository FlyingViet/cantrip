import { beforeEach, describe, expect, it, vi } from "vitest";

const calls: unknown[][] = [];
let refusal: string | null = null, answer = true;
vi.mock("../src/gateway/state/remote", () => ({
  isMutating: { value: false },
  actionBrokerApprove: async (...args: unknown[]) => { calls.push(args); if (refusal) throw new Error(refusal); },
}));
vi.mock("../src/gateway/ui/kit", () => ({ confirmDialog: async () => answer, toast: () => {}, Sheet: () => null }));

import type { RemoteActionCard } from "../src/gateway/api/types";
import { actionCardApprove } from "../src/gateway/ui/transcript/ActionBrokerCard";

const CARD = { id: "c1", headline: "Approve the new merge checks", verbTitle: "Approve merge checks", revision: 2, payloadDigest: "ab",
  state: "pending", requiresConfirm: true, isHighRisk: true, riskLabel: "", actions: ["approve", "cancel"] } as unknown as RemoteActionCard;

describe("an action card's Approve", () => {
  beforeEach(() => { calls.length = 0; refusal = null; answer = true; });

  it("brings back what the Mac said, for the card to show", async () => {
    refusal = "Not approved yet. Approve with the latest Cantrip on your iPhone.";
    expect(await actionCardApprove(CARD)).toBe(refusal);
    expect(calls).toEqual([["c1", 2, "ab", "", false]]);
  });

  it("asks on the Mac's screen only when told to, without confirming twice", async () => {
    answer = false;
    expect(await actionCardApprove(CARD)).toBeNull();
    expect(calls).toEqual([]);
    expect(await actionCardApprove(CARD, true)).toBeNull();
    expect(calls).toEqual([["c1", 2, "ab", "", true]]);
  });
});
