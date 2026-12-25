// The proof that a device coordinates, and how another one asks for it (design sections 6.4 and 12.1). An owner grants a
// device the right to coordinate. A later coordinator shows the grants that lead from the one a device already
// trusts to itself, and of two coordinators the higher (epoch, ID) counts. Without the kernel, so that the Linux
// member can follow too.
import { randomUUID } from "node:crypto";
import { verify } from "./crypto";
import { ClusterError } from "./errors";
import type { Approver } from "./kernel";
import type { KernelPosition } from "./kernelLog";
import type { Fetch } from "./member";
import { approverText, canonical, CLIENT_PREFIX, sortedList, type Role } from "./protocol";

/** An owner lets a member hold these roles, `coordinator` among them. */
export interface RoleGrant {
  deviceId: string;
  publicKey: string;
  roles: Role[];
  epoch: number;
  signerId: string;
  signature: string;
}

export interface RevokedKey {
  deviceId: string;
  publicKey: string;
}

/** The owner makes the standby the coordinator. It carries every removal the approving device knows of: the copy may have missed the last one. */
export interface Promotion {
  clusterId: string;
  deviceId: string;
  publicKey: string;
  fromHolder: string;
  fromEpoch: number;
  toEpoch: number;
  membershipEpoch: number;
  revoked: RevokedKey[];
  nonce: string;
  expiresAt: number;
  signerId: string;
  signature: string;
}

/** One change of coordinator: the grant that allowed it, and the owner's phone that signed the grant, if one did. */
export interface Succession {
  epoch: number;
  grant: RoleGrant;
  approver?: Approver;
}

/** "I coordinate", answered to one question (`nonce`). */
export interface LeaderClaim {
  clusterId: string;
  epoch: number;
  holder: string;
  publicKey: string;
  name: string;
  /** Up to where the new coordinator had the old one's changes. Absent for the founder. */
  since?: KernelPosition;
  chain: Succession[];
  nonce: string;
  signature: string;
}

export interface CoordinatorRank {
  epoch: number;
  holder: string;
}

/** Of two coordinators one counts: the higher epoch, and in the same epoch the higher device ID. */
export function outranks(a: CoordinatorRank, b: CoordinatorRank): boolean {
  return a.epoch !== b.epoch ? a.epoch > b.epoch : Buffer.compare(Buffer.from(a.holder), Buffer.from(b.holder)) > 0;
}

export const PROMOTION_TTL_MS = 5 * 60_000;

export function roleGrantText(g: RoleGrant, clusterId: string): string {
  return canonical("role-grant", [["cluster", clusterId], ["device", g.deviceId], ["key", g.publicKey], ["roles", sortedList(g.roles)], ["epoch", g.epoch], ["signer", g.signerId]]);
}

export function promotionText(p: Promotion): string {
  // One entry that holds the separators would sign like two.
  if (p.revoked.some((r) => /[|,]/.test(r.deviceId + r.publicKey))) throw new Error("a removed key cannot be signed: it contains a separator");
  return canonical("promotion", [
    ["cluster", p.clusterId],
    ["device", p.deviceId],
    ["key", p.publicKey],
    ["from", p.fromHolder],
    ["from-epoch", p.fromEpoch],
    ["to-epoch", p.toEpoch],
    ["membership", p.membershipEpoch],
    ["revoked", sortedList(p.revoked.map((r) => `${r.deviceId}|${r.publicKey}`))],
    ["nonce", p.nonce],
    ["expires", p.expiresAt],
    ["signer", p.signerId],
  ]);
}

export function leaderText(c: LeaderClaim): string {
  return canonical("leader", [
    ["cluster", c.clusterId],
    ["epoch", c.epoch],
    ["holder", c.holder],
    ["key", c.publicKey],
    ["name", c.name],
    ["log", c.since?.log ?? ""],
    ["seq", c.since?.seq ?? 0],
    ["nonce", c.nonce],
  ]);
}

/** Malformed text is never signed, so it never verifies. */
export function signed(text: () => string, signature: string, key: string | undefined): boolean {
  if (!key) return false;
  try {
    return verify(text(), signature, key);
  } catch {
    return false;
  }
}

/**
 * Why a claim doesn't count; null when the device that asked `nonce` may follow it. `trusted` are the keys of the
 * coordinators this device has followed, by ID; `revoked` every removal it knows of.
 */
export function claimRefusal(c: LeaderClaim, known: { clusterId: string; nonce: string; rank: CoordinatorRank; trusted: Record<string, string>; revoked: string[] }): string | null {
  if (c.clusterId !== known.clusterId) return "it belongs to another cluster";
  if (c.nonce !== known.nonce || !signed(() => leaderText(c), c.signature, c.publicKey)) return "its signature does not verify";
  const revoked = new Set(known.revoked);
  if (revoked.has(c.publicKey)) return "it was removed from the cluster";
  if (mayCoordinate(c.chain, known).get(c.holder) !== c.publicKey) return "no owner let it coordinate";
  return outranks(c, known.rank) ? null : "a newer coordinator is known";
}

/**
 * The keys of every device that may coordinate: the `trusted` ones, and those the grants lead to from there. A grant from
 * before the member list numbered `since` doesn't count: whoever has that list knows which of the older ones still hold.
 */
export function mayCoordinate(chain: Array<Pick<Succession, "grant" | "approver">>, known: { clusterId: string; trusted: Record<string, string>; revoked: string[] }, since = 0): Map<string, string> {
  const revoked = new Set(known.revoked);
  const keys = new Map(Object.entries(known.trusted).filter(([, key]) => !revoked.has(key)));
  for (const { grant: g, approver: a } of chain.slice(0, 256)) {
    if (!g.roles.includes("coordinator") || revoked.has(g.publicKey) || !(g.epoch >= since)) continue;
    let signer = keys.get(g.signerId);
    if (g.signerId.startsWith(CLIENT_PREFIX) && a && a.id === g.signerId && !revoked.has(a.publicKey) && signed(() => approverText(a), a.signature, keys.get(a.signerId))) signer = a.publicKey;
    if (signed(() => roleGrantText(g, known.clusterId), g.signature, signer)) keys.set(g.deviceId, g.publicKey);
  }
  return keys;
}

/** A device that may coordinate one day, or did. */
export interface Candidate {
  id: string;
  key: string;
  name: string;
  address: string;
}

const LEADER_PATH = "/cluster/v1/leader/";

export function memberAddress(text: string): string {
  const trimmed = text.trim().replace(/\/+$/, "");
  const full = trimmed.includes("://") ? trimmed : `https://${trimmed}`;
  let url: URL | null = null;
  try {
    url = new URL(full);
  } catch {
    url = null;
  }
  const loopback = url?.protocol === "http:" && ["127.0.0.1", "localhost", "[::1]"].includes(url.hostname);
  if (!trimmed || !url?.hostname || url.username || url.password || url.search || url.hash || (url.protocol !== "https:" && !loopback)) {
    throw new ClusterError("bad-address", "Use the other device's https address, such as https://desk-a.example.ts.net.");
  }
  return full;
}

/** What is known before asking who coordinates. */
export interface Known {
  clusterId: string;
  rank: CoordinatorRank;
  trusted: Record<string, string>;
  revoked: string[];
}

/** Asks one address who coordinates. Null when nobody answers, or not with proof. */
export async function askLeader(http: Fetch, address: string, known: Known, log?: (line: string) => void): Promise<LeaderClaim | null> {
  const nonce = randomUUID();
  let claim: LeaderClaim;
  try {
    const res = await http(`${memberAddress(address)}${LEADER_PATH}${nonce}`, { method: "GET", headers: {}, timeoutMs: 4_000 });
    if (res.status !== 200) return null;
    claim = (await res.json()) as LeaderClaim;
    if (!Array.isArray(claim?.chain)) return null;
    const refusal = claimRefusal(claim, { ...known, nonce });
    if (!refusal) return claim;
    if (claim.holder !== known.rank.holder || claim.epoch !== known.rank.epoch) log?.(`cluster-leader: ${claim.holder} says it coordinates, but ${refusal}`);
  } catch {
    /* away, or no such answer */
  }
  return null;
}

export function readCandidates(value: unknown): Candidate[] {
  const text = (x: unknown): x is string => typeof x === "string" && x.length > 0;
  return (Array.isArray(value) ? (value as Array<Partial<Candidate>>) : []).filter((c): c is Candidate => text(c?.id) && text(c.key) && text(c.name) && text(c.address)).map(({ id, key, name, address }) => ({ id, key, name, address }));
}
