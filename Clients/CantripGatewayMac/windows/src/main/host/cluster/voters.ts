// Which devices vote, and how that changes one step at a time (design sections 4.4, 4.5 and 5.1). Mirrors
// ClusterVoters.swift.
import { createPrivateKey, generateKeyPairSync, randomBytes, sign as nodeSign } from "node:crypto";
import { hashHex, randomNonceText } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel, DeviceRecord } from "./kernel";
import { signed } from "./leader";
import { canonical, sortedList } from "./protocol";
import { standbyId, successors, votersRefusal } from "./standby";

/** What a device offers when it is asked to vote: where the others reach its store, and the certificate they check. */
export interface VoterNode {
  id: string;
  address: string;
  cert: string;
}

/** `host:port`, and one certificate. It ends up in a command line and a file of trusted certificates. */
export function validNode(n: VoterNode | null | undefined): n is VoterNode {
  return (
    typeof n?.id === "string" && typeof n.address === "string" && typeof n.cert === "string" &&
    /^(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+):[0-9]{1,5}$/.test(n.address) && !n.address.startsWith("-") && !/[\r\n]/.test(n.address) && Buffer.byteLength(n.cert) < 4_096 &&
    /^-----BEGIN CERTIFICATE-----\n[A-Za-z0-9+/=\n]+\n-----END CERTIFICATE-----\n$/.test(n.cert)
  );
}

/** The voters' own list, signed by the coordinator. Each voter runs its store with exactly these. */
export interface VoterPlan {
  generation: number;
  nodes: VoterNode[];
  /** Guards each store's door on its own device; the way between them has the certificates. */
  password: string;
  signerId: string;
  signature: string;
}

/** What a voter last said about its store. */
export interface VoterReport {
  node?: VoterNode | null;
  generation: number;
  ready: boolean;
}

export function voterPlanText(p: VoterPlan, clusterId: string): string {
  return canonical("voter-plan", [
    ["cluster", clusterId],
    ["generation", p.generation],
    ["nodes", sortedList(p.nodes.map((n) => `${n.id}|${n.address}|${hashHex(n.cert)}`))],
    ["password", hashHex(p.password)],
    ["signer", p.signerId],
  ]);
}

/** Why this device doesn't vote with this list; null when it does. `leader` is the coordinator it follows, and `mine`
 *  what it offered itself. The witness checks the same in Go. */
export function planRefusal(p: VoterPlan, clusterId: string, leader: { id: string; key: string }, mine: VoterNode, current: VoterPlan | null): string | null {
  if (!Array.isArray(p.nodes) || typeof p.password !== "string" || !Number.isInteger(p.generation) || p.signerId !== leader.id || !signed(() => voterPlanText(p, clusterId), p.signature, leader.key)) {
    return "its signature does not verify";
  }
  if (current && p.generation < current.generation) return "it is older than the one in use";
  if (p.nodes.length < 3 || p.nodes.length > 6) return "it doesn't name three to five voters";
  if (!p.nodes.every(validNode)) return "it names a voter with a malformed address";
  return p.nodes.some((n) => n.id === mine.id && n.cert === mine.cert) ? null : "this device isn't on it";
}

export type VoterChange =
  | { do: "none" }
  /** Waits for these devices. */
  | { do: "wait"; for: string[] }
  /** Give out a new list. */
  | { do: "plan"; nodes: VoterNode[] }
  /** Every voter of the first list has its store ready: move the records there. */
  | { do: "replicate" }
  /** The store forgets this one, whose replacement votes already. */
  | { do: "remove"; id: string }
  /** The records go back to the coordinator alone. */
  | { do: "stop" };

type Reports = Record<string, VoterReport | undefined>;

/** The next step from the voters there are to the voters the owner wants. Only decides. `gone`: devices on the list that
 *  an owner removed from the cluster. */
export function nextChange(wanted: string[], plan: VoterPlan | null, replicated: boolean, reports: Reports, gone: string[] = []): VoterChange {
  if (!plan) {
    if (votersRefusal(wanted.length) !== null || wanted.length <= 1) return { do: "none" };
    // What is left of an earlier try goes first: a store starts only once.
    const silent = wanted.filter((id) => !validNode(reports[id]?.node) || reports[id]?.generation !== 0);
    return silent.length ? { do: "wait", for: silent } : { do: "plan", nodes: wanted.map((id) => reports[id]!.node!) };
  }
  if (wanted.length <= 1) return { do: "stop" };
  const settled = (id: string) => reports[id]?.generation === plan.generation && reports[id]!.ready;
  const now = plan.nodes.map((n) => n.id);
  if (!replicated) {
    if ([...now].sort().join() !== [...wanted].sort().join()) return { do: "stop" };
    const late = now.filter((id) => !settled(id));
    return late.length ? { do: "wait", for: late } : { do: "replicate" };
  }
  // A removed device may be stolen, so it goes at once: nobody waits for its replacement or for the others.
  const removed = now.find((id) => gone.includes(id));
  if (removed !== undefined) return now.length > 3 ? { do: "remove", id: removed } : { do: "stop" };
  // The new one votes before the old one goes, so there are never fewer voters than before.
  const next = wanted.find((id) => !now.includes(id)), old = now.find((id) => !wanted.includes(id));
  if (next !== undefined) {
    const node = reports[next]?.node;
    return validNode(node) ? { do: "plan", nodes: [...plan.nodes, node] } : { do: "wait", for: [next] };
  }
  const late = now.filter((id) => wanted.includes(id) && !settled(id));
  if (late.length) return { do: "wait", for: late };
  return old !== undefined ? { do: "remove", id: old } : { do: "none" };
}

/** Whether a voter may take the list now. A later one restarts its store, so they go one at a time: first those that
 *  already vote, the coordinator last of them, then a new one, which nobody trusts before. */
export function mayTake(id: string, plan: VoterPlan, last: string, reports: Reports): boolean {
  if (plan.generation <= 1) return true;
  const settled = (x: string) => reports[x]?.generation === plan.generation && reports[x]!.ready;
  const ids = plan.nodes.map((n) => n.id), votes = ids.filter((x) => (reports[x]?.generation ?? 0) > 0), rest = ids.filter((x) => !votes.includes(x));
  // One nobody hears from comes last: it may be the lost device that the new one replaces.
  const order = [...votes.filter((x) => x !== last), ...votes.filter((x) => x === last), ...rest.filter((x) => reports[x]), ...rest.filter((x) => !reports[x])];
  return settled(id) || order.find((x) => !settled(x)) === id;
}

// ---- in the kernel ----

const read = <T>(text: string | null, none: T): T => (text ? (JSON.parse(text) as T) : none);
export const voterPlan = (k: ClusterKernel): VoterPlan | null => read<VoterPlan | null>(k.meta("voters.plan"), null);
export const wantedVoters = (k: ClusterKernel): string[] => read<string[]>(k.meta("voters.want"), []);
/** Devices on the voters' list that are no longer in the cluster. */
export const goneVoters = (k: ClusterKernel): string[] => (voterPlan(k)?.nodes ?? []).map((n) => n.id).filter((id) => (k.device(id)?.state ?? "removed") === "removed");
export const savePlan = (k: ClusterKernel, p: VoterPlan | null): void => k.setMeta("voters.plan", p ? JSON.stringify(p) : "");

/** Which devices vote: the coordinator alone while its records aren't replicated. */
export function votersOf(k: ClusterKernel): string[] {
  if (k.isReplicated) return voterPlan(k)?.nodes.map((n) => n.id) ?? [];
  return k.coordinatorId ? [k.coordinatorId] : [];
}

/** Why this device can't vote; null when it can. */
export function voterProblem(d: DeviceRecord): string | null {
  if (d.state === "removed") return `${d.name} is no longer in the cluster.`;
  if (d.tier === "linux-member") return `${d.name} is a Linux member, which does work and doesn't vote. Install cantrip-witness on it instead.`;
  if (d.capabilities.includes("battery")) return `${d.name} is a laptop. Laptops never vote: they sleep.`;
  if (!d.capabilities.includes("voter")) return `Update Cantrip on ${d.name} first: its version can't vote.`;
  return null;
}

/** What the owner wants. One voter means none: the coordinator alone keeps the records. */
export function wantVoters(k: ClusterKernel, wanted: string[]): void {
  const ids = wanted.length <= 1 ? [] : wanted;
  if (ids.length) {
    const me = k.coordinatorId;
    if (new Set(ids).size !== ids.length || !me || !ids.includes(me)) throw new ClusterError("bad-voters", "The device that coordinates now must be one of the voters.");
    const refusal = votersRefusal(ids.length);
    if (refusal) throw new ClusterError("voter-count", refusal, 409);
    for (const id of ids) {
      const problem = voterProblem(k.requireLiveDevice(id));
      if (problem) throw new ClusterError("cant-vote", problem, 409);
    }
    const next = successors(k).map((g) => g.deviceId);
    if (ids.filter((id) => id === me || next.includes(id)).length < 2) {
      throw new ClusterError("no-second-host", "Only one of these devices can coordinate, so nothing could take over from it. Two of the voters must be Macs or PCs that run Cantrip.", 409);
    }
  }
  k.setMeta("voters.want", JSON.stringify(ids));
}

/** The coordinator alone keeps the records from now on; its voters hear that they are off. */
export function dropVoters(k: ClusterKernel, wanted = false): void {
  k.db.transaction(() => {
    savePlan(k, null);
    if (!wanted) k.setMeta("voters.want", "[]");
  });
}

/** Signs and keeps a new list. */
export function planVoters(k: ClusterKernel, nodes: VoterNode[], signerId: string, sign: (text: string) => string): VoterPlan {
  if (!nodes.every(validNode) || new Set(nodes.map((n) => n.id)).size !== nodes.length || new Set(nodes.map((n) => n.address)).size !== nodes.length) {
    throw new ClusterError("bad-voters", "Two voters name the same address, or one is malformed.");
  }
  const old = voterPlan(k);
  const p: VoterPlan = {
    generation: (old?.generation ?? 0) + 1,
    nodes: [...nodes].sort((a, b) => Buffer.compare(Buffer.from(a.id), Buffer.from(b.id))),
    password: old?.password ?? hashHex(randomNonceText() + randomNonceText()),
    signerId,
    signature: "",
  };
  p.signature = sign(voterPlanText(p, k.clusterId ?? ""));
  savePlan(k, p);
  return p;
}

/** This device's place among those that may take over: the tabs' standby first, then by ID. Null when it may not. */
export function successionPlace(k: ClusterKernel, id: string): number | null {
  const may = new Set(successors(k).map((g) => g.deviceId)), standby = standbyId(k);
  const ids = (voterPlan(k)?.nodes ?? []).map((n) => n.id).filter((v) => v !== k.coordinatorId && may.has(v));
  const place = ids.sort((a, b) => Number(a !== standby) - Number(b !== standby) || Buffer.compare(Buffer.from(a), Buffer.from(b))).indexOf(id);
  return place < 0 ? null : place;
}

// ---- a voter's certificate ----

/** The one name every voter's certificate has. Which device it is follows from the copy, not from a name. */
export const VOTER_NAME = "cantrip-voter";

/** A voter's own certificate for the way to the others: P-256, self-signed, and trusted by exact copy. */
export function makeVoterCertificate(): { cert: string; key: string } {
  const pair = generateKeyPairSync("ec", { namedCurve: "prime256v1" });
  const der = (tag: number, ...parts: Buffer[]): Buffer => {
    const body = Buffer.concat(parts), n = body.length;
    return Buffer.concat([Buffer.from(n < 128 ? [tag, n] : n < 256 ? [tag, 0x81, n] : [tag, 0x82, n >> 8, n & 255]), body]);
  };
  const bytes = (...b: number[]) => Buffer.from(b), text = (s: string) => Buffer.from(s, "latin1");
  const ecdsa = der(0x30, der(0x06, bytes(0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02))); // ecdsa-with-SHA256
  const who = der(0x30, der(0x31, der(0x30, der(0x06, bytes(0x55, 0x04, 0x03)), der(0x0c, text(VOTER_NAME))))); // CN
  const dates = der(0x30, der(0x17, text("200101000000Z")), der(0x17, text("491231235959Z")));
  const names = der(0x30, der(0x06, bytes(0x55, 0x1d, 0x11)), der(0x04, der(0x30, der(0x82, text(VOTER_NAME))))); // subjectAltName
  const serial = Buffer.from(randomBytes(8).map((b) => (b % 127) + 1));
  const body = der(0x30, der(0xa0, der(0x02, bytes(2))), der(0x02, serial), ecdsa, who, dates, who, pair.publicKey.export({ type: "spki", format: "der" }), der(0xa3, der(0x30, names)));
  const key = pair.privateKey.export({ type: "pkcs8", format: "pem" }) as string;
  const signature = nodeSign("sha256", body, createPrivateKey(key));
  const cert = der(0x30, body, ecdsa, der(0x03, bytes(0), signature)).toString("base64").replace(/.{64}(?=.)/g, "$&\n");
  return { cert: `-----BEGIN CERTIFICATE-----\n${cert}\n-----END CERTIFICATE-----\n`, key };
}
