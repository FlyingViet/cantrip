// Who votes, and how that changes: the same answers on both hosts and in the witness. This file writes
// Tests/Fixtures/cluster/voters.json with CANTRIP_WRITE_CLUSTER_FIXTURES=1 and fails when it has drifted;
// ClusterVotersXCTests and the witness's TestVoterFixture read it.
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign } from "../src/main/host/cluster/crypto";
import type { Membership } from "../src/main/host/cluster/member";
import { ClusterVoting } from "../src/main/host/cluster/voting";
import { readReport } from "../src/main/host/cluster/voting";
import * as voters from "../src/main/host/cluster/voters";
import type { VoterNode, VoterPlan, VoterReport } from "../src/main/host/cluster/voters";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "voters.json");
const CLUSTER = "cluster-1";
const key = (n: number) => generateDeviceKey(Buffer.alloc(32, n));
const cert = (n: number) => `-----BEGIN CERTIFICATE-----\n${Buffer.alloc(30, n).toString("base64")}\n-----END CERTIFICATE-----\n`;
const node = (id: string, n: number, address = `192.0.2.${n}:7788`): VoterNode => ({ id, address, cert: cert(n) });
const A = node("desk-a", 1), B = node("desk-b", 2), C = node("desk-c", 3), D = node("desk-d", 4);

function plan(generation: number, nodes: VoterNode[], by = 1, over: Partial<VoterPlan> = {}): VoterPlan {
  const p: VoterPlan = { generation, nodes, password: "pw", signerId: "desk-a", signature: "", ...over };
  return { ...p, signature: sign(voters.voterPlanText(p, CLUSTER), key(by).secretKey) };
}
const says = (generation: number, ready: boolean, n: VoterNode | null = null): VoterReport => ({ node: n, generation, ready });

function fixture() {
  const good = plan(2, [A, B, C]);
  const refusals: Array<[string, VoterPlan, VoterPlan | null]> = [
    ["the coordinator's list", good, null],
    ["the same list again", good, good],
    ["a newer list", plan(3, [A, B, C, D]), good],
    ["an older list", plan(1, [A, B, C]), good],
    ["signed by another key", plan(2, [A, B, C], 7), null],
    ["another signer's name", plan(2, [A, B, C], 1, { signerId: "desk-b" }), null],
    ["an address changed on the way", { ...good, nodes: [A, { ...B, address: "192.0.2.66:7788" }, C] }, null],
    ["a certificate changed on the way", { ...good, nodes: [A, { ...B, cert: cert(66) }, C] }, null],
    ["a password changed on the way", { ...good, password: "other" }, null],
    ["two voters", plan(2, [A, C]), null],
    ["seven voters", plan(2, [A, B, C, D, node("e", 5), node("f", 6), node("g", 7)]), null],
    ["an option as an address", plan(2, [A, node("desk-b", 2, "-x:1"), C]), null],
    ["two certificates for one voter", plan(2, [A, { ...B, cert: cert(2) + cert(66) }, C]), null],
    ["without this device", plan(2, [A, B, D]), null],
    ["this device with another certificate", plan(2, [A, B, { ...C, cert: cert(66) }]), null],
  ];
  const nodes: VoterNode[] = [A, node("name", 1, "desk-a.example:7788"), node("v6", 1, "[2001:db8::1]:7788"), node("none", 1, ""), node("no port", 1, "desk-a"), node("option", 1, "-join:1"), node("space", 1, "a b:1"), node("list", 1, "a:1,b:2"),
    node("line", 1, "a:1\n"), node("long port", 1, "a:123456"), { ...A, id: "no certificate", cert: "" }, { ...A, id: "two", cert: cert(1) + cert(2) }, { ...A, id: "empty line", cert: `${cert(1)}\n` }, { ...A, id: "large", cert: cert(1).replace("\n", `\n${"A".repeat(4_096)}`) }];
  const all = { "desk-a": says(0, false, A), "desk-b": says(0, false, B), "desk-c": says(0, false, C) };
  const settled = (g: number, ...ids: string[]) => Object.fromEntries(ids.map((id) => [id, says(g, true)]));
  const one = plan(1, [A, B, C]), abc = ["desk-a", "desk-b", "desk-c"], abd = ["desk-a", "desk-b", "desk-d"], four = plan(3, [A, B, C, D]);
  const steps: Array<[string, string[], VoterPlan | null, boolean, Record<string, VoterReport>, string[]?]> = [
    ["nobody asked", [], null, false, {}],
    ["one device", ["desk-a"], null, false, all],
    ["two are refused", ["desk-a", "desk-b"], null, false, all],
    ["four are refused", [...abc, "desk-d"], null, false, { ...all, "desk-d": says(0, false, D) }],
    ["one hasn't offered yet", abc, null, false, { "desk-a": all["desk-a"], "desk-b": all["desk-b"] }],
    ["one still has an earlier try", abc, null, false, { ...all, "desk-c": says(1, true, C) }],
    ["one offers a bad address", abc, null, false, { ...all, "desk-c": says(0, false, node("desk-c", 3, "-x:1")) }],
    ["all three offered", abc, null, false, all],
    ["the first list isn't running everywhere", abc, one, false, settled(1, "desk-a", "desk-b")],
    ["one store isn't ready", abc, one, false, { ...settled(1, "desk-a", "desk-b"), "desk-c": says(1, false) }],
    ["all three stores are ready", abc, one, false, settled(1, ...abc)],
    ["others were chosen before the records moved", abd, one, false, settled(1, ...abc)],
    ["called off", [], one, true, settled(1, ...abc)],
    ["nothing to do", abc, one, true, settled(1, ...abc)],
    ["a voter is lost", abc, one, true, settled(1, "desk-a", "desk-b")],
    ["its replacement hasn't offered", abd, one, true, settled(1, "desk-a", "desk-b")],
    ["its replacement joins first", abd, one, true, { ...settled(1, "desk-a", "desk-b"), "desk-d": says(0, false, D) }],
    ["the replacement isn't ready, so nobody goes", abd, four, true, settled(3, "desk-a", "desk-b", "desk-c")],
    ["the replacement votes, so the old one goes", abd, four, true, settled(3, ...abd)],
    ["a removed voter of three ends the voting at once", [], one, true, settled(1, "desk-a", "desk-b"), ["desk-c"]],
    ["one removed while its replacement hasn't offered", abd, one, true, settled(1, "desk-a", "desk-b"), ["desk-c"]],
    ["a removed one goes before the others are ready", abd, four, true, settled(3, "desk-a"), ["desk-c"]],
  ];
  const turns: Array<[string, VoterPlan, Record<string, VoterReport>]> = [
    ["the first list, all at once", one, {}],
    ["voters before the coordinator", four, { ...settled(2, ...abc), "desk-d": says(0, false) }],
    ["the next one when the first is back", four, { ...settled(2, "desk-a", "desk-c"), "desk-b": says(3, true), "desk-d": says(0, false) }],
    ["nobody else while one restarts", four, { ...settled(2, "desk-a", "desk-c"), "desk-b": says(3, false), "desk-d": says(0, false) }],
    ["then the coordinator", four, { ...settled(3, "desk-b", "desk-c"), "desk-a": says(2, true), "desk-d": says(0, false) }],
    ["the new one after all who vote", four, { ...settled(3, ...abc), "desk-d": says(0, false) }],
    ["a lost one doesn't hold up its replacement", four, { ...settled(3, "desk-a", "desk-b"), "desk-d": says(0, false) }],
  ];
  return {
    // Around the edges of the hash's blocks, for the witness, which has its own.
    hashes: [0, 1, 127, 128, 129, 255, 256, 257, 1_000].map((length) => ({ length, blake2b: hashHex("a".repeat(length)) })),
    lists: { clusterId: CLUSTER, leader: { id: "desk-a", key: key(1).publicKey }, mine: C, cases: refusals.map(([name, p, current]) => ({ name, plan: p, current, refusal: voters.planRefusal(p, CLUSTER, { id: "desk-a", key: key(1).publicKey }, C, current) })) },
    nodes: nodes.map((n) => ({ node: n, valid: voters.validNode(n) })),
    steps: steps.map(([name, wanted, p, replicated, reports, gone]) => ({ name, wanted, plan: p, replicated, reports, ...(gone ? { gone } : {}), change: voters.nextChange(wanted, p, replicated, reports, gone) })),
    turns: turns.map(([name, p, reports]) => ({ name, plan: p, last: "desk-a", reports, may: p.nodes.map((n) => n.id).filter((id) => voters.mayTake(id, p, "desk-a", reports)) })),
  };
}

describe("who votes", () => {
  beforeAll(cryptoReady);

  it("answers as the fixture that the Mac and the witness read", () => {
    const now = `${JSON.stringify(fixture(), null, 1)}\n`;
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1") writeFileSync(FIXTURE, now);
    expect(JSON.parse(now)).toEqual(JSON.parse(readFileSync(FIXTURE, "utf8")));
  });

  it("lets each voter speak for itself only", () => {
    const report = { node: C, generation: 0, ready: false };
    expect(readReport(report, C.id)?.node).toEqual(C);
    expect(readReport(report, "desk-b")?.node).toBeNull();
  });

  it("takes only a list that its coordinator signed, as it is, and never fewer voters than it had", () => {
    const { lists, nodes } = fixture();
    const taken = lists.cases.filter((c) => c.refusal === null).map((c) => c.name);
    expect(taken).toEqual(["the coordinator's list", "the same list again", "a newer list"]);
    expect(nodes.filter((n) => n.valid).map((n) => n.node.id)).toEqual(["desk-a", "name", "v6"]);
  });

  it("changes one step at a time", () => {
    const { steps, turns } = fixture();
    expect(steps.map((s) => [s.name, "for" in s.change ? `wait for ${s.change.for.join()}` : "nodes" in s.change ? `list ${s.change.nodes.map((n) => n.id).join()}` : "id" in s.change ? `remove ${s.change.id}` : s.change.do])).toEqual([
      ["nobody asked", "none"],
      ["one device", "none"],
      ["two are refused", "none"],
      ["four are refused", "none"],
      ["one hasn't offered yet", "wait for desk-c"],
      ["one still has an earlier try", "wait for desk-c"],
      ["one offers a bad address", "wait for desk-c"],
      ["all three offered", "list desk-a,desk-b,desk-c"],
      ["the first list isn't running everywhere", "wait for desk-c"],
      ["one store isn't ready", "wait for desk-c"],
      ["all three stores are ready", "replicate"],
      ["others were chosen before the records moved", "stop"],
      ["called off", "stop"],
      ["nothing to do", "none"],
      ["a voter is lost", "wait for desk-c"],
      ["its replacement hasn't offered", "wait for desk-d"],
      ["its replacement joins first", "list desk-a,desk-b,desk-c,desk-d"],
      ["the replacement isn't ready, so nobody goes", "wait for desk-d"],
      ["the replacement votes, so the old one goes", "remove desk-c"],
      ["a removed voter of three ends the voting at once", "stop"],
      ["one removed while its replacement hasn't offered", "stop"],
      ["a removed one goes before the others are ready", "remove desk-c"],
    ]);
    expect(turns.map((t) => [t.name, t.may.join()])).toEqual([
      ["the first list, all at once", "desk-a,desk-b,desk-c"],
      ["voters before the coordinator", "desk-b"],
      ["the next one when the first is back", "desk-b,desk-c"],
      ["nobody else while one restarts", "desk-b"],
      ["then the coordinator", "desk-a,desk-b,desk-c"],
      ["the new one after all who vote", "desk-a,desk-b,desk-c,desk-d"],
      ["a lost one doesn't hold up its replacement", "desk-a,desk-b,desk-d"],
    ]);
  });
});

describe("a device that is asked to vote", () => {
  const folders: string[] = [];
  beforeAll(cryptoReady);
  afterEach(() => folders.splice(0).forEach((f) => rmSync(f, { recursive: true, force: true })));

  it("keeps a list only when its own coordinator signed it", () => {
    const dir = mkdtempSync(join(tmpdir(), "cantrip-voter-")), said: string[] = [];
    folders.push(dir);
    const m = { clusterId: CLUSTER, deviceId: "desk-c", cluster: { coordinatorId: "desk-a", coordinatorKey: key(1).publicKey } } as unknown as Membership;
    // Any file will do: this test starts no store.
    const v = new ClusterVoting({ dir, kernel: () => null, membership: () => m, key: () => key(3), finish: () => undefined, changed: () => undefined, log: (l) => said.push(l), store: { binary: process.execPath, address: "192.0.2.3:7788" } });
    expect(v.report("desk-c")).toBeNull(); // Nobody asked, so it says nothing and makes nothing.
    expect(v.store.exists).toBe(false);
    v.told({ offer: true }, m);
    const mine = v.report("desk-c")!.node!;
    v.halt(); // The list is what counts here, not the store it would start.
    for (const [bad, why] of [[plan(1, [A, B, mine], 7), "signature"], [plan(1, [A, B, D]), "isn't on it"], [{ ...plan(1, [A, B, mine]), password: "x" }, "signature"], [plan(1, [A, mine]), "three to five"]] as Array<[VoterPlan, string]>) {
      v.told({ plan: bad }, m);
      expect(v.store.plan).toBeNull();
      expect(said.pop()).toContain(why);
    }
    const good = plan(2, [A, B, mine]);
    v.told({ plan: good }, m);
    expect(v.store.plan).toEqual(good);
    v.told({ plan: plan(1, [A, B, mine]) }, m);
    expect(v.store.plan).toEqual(good);
    expect(said.pop()).toContain("older");
  });
});
