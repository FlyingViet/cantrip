// Who coordinates, and how that changes hands (design sections 4.3, 6.4 and 12.1). Mirrors
// ClusterStandby.swift. An owner grants a device the right to coordinate. A later coordinator shows the
// grants that lead from the one a device already trusts to itself, and of two coordinators the higher
// (epoch, ID) counts.
import { randomNonceText, verify } from "./crypto";
import { ClusterError } from "./errors";
import { CLIENT_PREFIX, type Approver, type ClusterKernel } from "./kernel";
import { copied, setLogging, step, type KernelPosition } from "./kernelLog";
import { approverText, canonical, settingText, sortedList, TIER_ROLES, type Role } from "./protocol";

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
const CHAIN_KEPT = 64;

export function roleGrantText(g: RoleGrant, clusterId: string): string {
  return canonical("role-grant", [["cluster", clusterId], ["device", g.deviceId], ["key", g.publicKey], ["roles", sortedList(g.roles)], ["epoch", g.epoch], ["signer", g.signerId]]);
}

export function promotionText(p: Promotion): string {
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
function signed(text: () => string, signature: string, key: string | undefined): boolean {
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
  const keys = new Map(Object.entries(known.trusted).filter(([, key]) => !revoked.has(key)));
  for (const { grant: g, approver: a } of c.chain.slice(0, 256)) {
    if (!g.roles.includes("coordinator") || revoked.has(g.publicKey)) continue;
    let signer = keys.get(g.signerId);
    if (g.signerId.startsWith(CLIENT_PREFIX) && a && a.id === g.signerId && !revoked.has(a.publicKey) && signed(() => approverText(a), a.signature, keys.get(a.signerId))) signer = a.publicKey;
    if (signed(() => roleGrantText(g, known.clusterId), g.signature, signer)) keys.set(g.deviceId, g.publicKey);
  }
  if (keys.get(c.holder) !== c.publicKey) return "no owner let it coordinate";
  return outranks(c, known.rank) ? null : "a newer coordinator is known";
}

type Row = Record<string, unknown>;
type Sign = (text: string) => string;

/** How often the cluster changed its coordinator, from 1. Every later one has a higher number. */
export const coordinatorEpoch = (k: ClusterKernel): number => Number(k.meta("coordinator_epoch") ?? "1");
export const rankOf = (k: ClusterKernel): CoordinatorRank => ({ epoch: coordinatorEpoch(k), holder: k.coordinatorId ?? "" });

// ---- who may coordinate ----

export function grants(k: ClusterKernel): RoleGrant[] {
  return (k.db.prepare("SELECT * FROM role_grants ORDER BY device_id").all() as Row[]).map((r) => ({
    deviceId: String(r.device_id),
    publicKey: String(r.public_key),
    roles: JSON.parse(String(r.roles)) as Role[],
    epoch: Number(r.epoch),
    signerId: String(r.signer),
    signature: String(r.signature),
  }));
}

/** What an owner signs to give a member these roles. It counts once: accepting it raises the epoch it names. */
export function grantFor(k: ClusterKernel, id: string, roles: Role[], signerId: string): RoleGrant {
  return { deviceId: id, publicKey: k.requireLiveDevice(id).publicKey, roles: [...roles].sort(), epoch: k.epoch, signerId, signature: "" };
}

function save(k: ClusterKernel, g: RoleGrant): void {
  k.db
    .prepare("INSERT OR REPLACE INTO role_grants (device_id, public_key, roles, epoch, signer, signature) VALUES (?, ?, ?, ?, ?, ?)")
    .run(g.deviceId, g.publicKey, JSON.stringify([...g.roles].sort()), g.epoch, g.signerId, g.signature);
}

export function grantRoles(k: ClusterKernel, g: RoleGrant): void {
  const d = k.requireLiveDevice(g.deviceId);
  if (g.publicKey !== d.publicKey || g.epoch !== k.epoch) throw new ClusterError("stale-grant", "The cluster changed since this was approved. Try again.", 409);
  const key = k.approverKey(g.signerId);
  if (!key) throw new ClusterError("bad-approver", "Only a current owner device can change what a device may do.", 403);
  if (!signed(() => roleGrantText(g, k.clusterId ?? ""), g.signature, key)) throw new ClusterError("bad-signature", "The signature does not verify.", 403);
  const never = g.roles.find((r) => !TIER_ROLES[d.tier].includes(r));
  if (never) throw new ClusterError("widened", `${d.name} can never be a ${never}.`, 403);
  step(k, () => {
    save(k, g);
    k.db.prepare("UPDATE devices SET roles = ? WHERE id = ?").run(JSON.stringify([...g.roles].sort()), d.id);
    k.bumpEpoch();
  });
}

// ---- the standby of a pair ----

/** The device that keeps a copy and can be promoted. Null without one. */
export const standbyId = (k: ClusterKernel): string | null => k.meta("standby") || null;

/** Its first request starts the change log, so a standby that never comes costs nothing. */
export function setStandby(k: ClusterKernel, id: string | null): void {
  if (id === null) {
    k.setMeta("standby", "");
    return setLogging(k, false);
  }
  const d = k.requireLiveDevice(id);
  if (id === k.coordinatorId) throw new ClusterError("same-device", `${d.name} already coordinates this cluster.`, 409);
  const granted = grants(k).some((g) => g.deviceId === id && g.publicKey === d.publicKey && g.roles.includes("coordinator"));
  if (d.tier !== "member" || !d.roles.includes("coordinator") || !granted) throw new ClusterError("no-grant", `${d.name} may not coordinate this cluster yet.`, 403);
  k.setMeta("standby", id);
}

/** Only these numbers of voters can replace a lost one by themselves. Null when `count` is one of them. */
export function votersRefusal(count: number): string | null {
  if (count === 1 || count === 3 || count === 5) return null;
  if (count === 2) {
    return (
      "Two voters can't replace each other: a majority of two is two, so losing either one would stop both. Pair a witness (a Raspberry Pi, an old Mac, a PC or a NAS) as the third voter, " +
      "or keep one device as a standby that you promote yourself."
    );
  }
  if (count === 4) return "Four voters survive no more failures than three. Use three or five, and keep the fourth as a spare.";
  return "A cluster has one, three or five voters.";
}

/**
 * Everything signed under the last coordinator, signed again by this one, so a device that trusts this one alone can
 * check it. What didn't verify is dropped, or left for each device to refuse.
 */
function vouch(k: ClusterKernel, me: string, sign: Sign): void {
  const cluster = k.clusterId ?? "";
  const approvers = k.approvers();
  const keys = new Map(k.devices(true).filter((d) => d.owner).map((d) => [d.id, d.publicKey]));
  for (const a of approvers) {
    if (a.signerId === me) continue;
    if (!signed(() => approverText(a), a.signature, keys.get(a.signerId))) {
      k.db.prepare("DELETE FROM approvers WHERE id = ?").run(a.id);
      continue;
    }
    k.db.prepare("UPDATE approvers SET signer = ?, signature = ? WHERE id = ?").run(me, sign(approverText({ ...a, signerId: me })), a.id);
  }
  for (const row of k.settingRows()) {
    const { signerId, signature } = row;
    if (!signerId || !signature || signerId === me) continue;
    if (!signed(() => settingText(row.key, row.value, row.revision, signerId), signature, keys.get(signerId))) continue;
    k.db.prepare("UPDATE settings SET signer = ?, signature = ? WHERE key = ?").run(me, sign(settingText(row.key, row.value, row.revision, me)), row.key);
  }
  for (const g of grants(k)) {
    if (g.signerId === me) continue;
    const key = keys.get(g.signerId) ?? approvers.find((a) => a.id === g.signerId)?.publicKey;
    if (!signed(() => roleGrantText(g, cluster), g.signature, key)) {
      k.db.prepare("DELETE FROM role_grants WHERE device_id = ?").run(g.deviceId);
      continue;
    }
    const again = { ...g, signerId: me };
    save(k, { ...again, signature: sign(roleGrantText(again, cluster)) });
  }
}

// ---- promotion ----

export function revocations(k: ClusterKernel): RevokedKey[] {
  return (k.db.prepare("SELECT device_id, public_key FROM revoked_keys ORDER BY public_key").all() as Row[]).map((r) => ({ deviceId: String(r.device_id), publicKey: String(r.public_key) }));
}

/** What the owner signs to promote this copy's device. `knows` is what the approving device has seen of removals. */
export function promotionFor(k: ClusterKernel, id: string, signerId: string, now: number, knows?: { epoch: number; revoked: RevokedKey[] }): Promotion {
  const mine = revocations(k);
  const more = (knows?.revoked ?? []).filter((r) => !mine.some((m) => m.deviceId === r.deviceId && m.publicKey === r.publicKey));
  return {
    clusterId: k.clusterId ?? "",
    deviceId: id,
    publicKey: k.requireLiveDevice(id).publicKey,
    fromHolder: k.coordinatorId ?? "",
    fromEpoch: coordinatorEpoch(k),
    toEpoch: coordinatorEpoch(k) + 1,
    membershipEpoch: Math.max(k.epoch, knows?.epoch ?? 0),
    revoked: [...mine, ...more],
    nonce: randomNonceText(),
    expiresAt: now + PROMOTION_TTL_MS,
    signerId,
    signature: "",
  };
}

/** Makes this copy the cluster's kernel, with `me` as its coordinator, or changes nothing. */
export function promote(k: ClusterKernel, p: Promotion, me: { id: string; publicKey: string }, now: number, sign: Sign): void {
  const refuse = (code: string, message: string, status = 403) => new ClusterError(code, message, status);
  const copy = copied(k);
  if (!copy || !k.clusterId) throw refuse("no-copy", "This device has no copy of the cluster to go on from.", 404);
  const d = k.device(me.id);
  if (p.clusterId !== k.clusterId || p.deviceId !== me.id || p.publicKey !== me.publicKey || !d || d.state === "removed" || d.publicKey !== me.publicKey || k.isKeyRevoked(me.publicKey)) {
    throw refuse("mismatch", "This approval is for another device.");
  }
  const grant = grants(k).find((g) => g.deviceId === me.id && g.publicKey === me.publicKey && g.roles.includes("coordinator"));
  if (!d.roles.includes("coordinator") || !grant) throw refuse("no-grant", `${d.name} may not coordinate this cluster.`);
  if (p.fromHolder !== k.coordinatorId || p.fromHolder === me.id || p.fromEpoch !== coordinatorEpoch(k) || p.toEpoch !== p.fromEpoch + 1) {
    throw refuse("stale-promotion", "Another device coordinates by now. Check which one, and try again.", 409);
  }
  if (now > p.expiresAt || p.expiresAt > now + PROMOTION_TTL_MS + 60_000) throw refuse("expired", "The approval expired. Try again.", 410);
  if (k.nonceUsed(p.nonce)) throw refuse("replayed", "This approval was already used.");
  // At its own console the standby signs for itself: the owner let it coordinate, and is there now.
  const key = p.signerId === me.id ? me.publicKey : k.approverKey(p.signerId);
  if (!key || p.revoked.some((r) => r.publicKey === key || r.publicKey === me.publicKey)) throw refuse("bad-approver", "The approval is not from a current owner device.");
  if (!signed(() => promotionText(p), p.signature, key)) throw refuse("bad-signature", "The signature does not verify.");
  step(k, () => {
    k.db.prepare("INSERT INTO used_nonces (nonce, at) VALUES (?, ?)").run(p.nonce, now);
    become(k, me.id, grant, copy, p.toEpoch, sign);
    k.setMeta("membership_epoch", Math.max(k.epoch, p.membershipEpoch));
    const next = k.bumpEpoch();
    for (const r of p.revoked) if (!k.isKeyRevoked(r.publicKey)) drop(k, r, next, now);
    // It comes back as the standby, unless it was removed.
    const old = k.device(p.fromHolder);
    k.setMeta("standby", old && old.state !== "removed" ? p.fromHolder : "");
  });
}

/** The step every change of coordinator takes, whoever decided it. */
function become(k: ClusterKernel, me: string, grant: RoleGrant, since: KernelPosition | null, epoch: number, sign: Sign): void {
  const old = k.coordinatorId ? k.device(k.coordinatorId) : null;
  const approver = k.approver(grant.signerId) ?? undefined;
  k.setMeta("chain", JSON.stringify([...chainOf(k), { epoch, grant, approver }].slice(-CHAIN_KEPT)));
  vouch(k, me, sign);
  if (old && old.state !== "removed" && old.roles.includes("coordinator")) {
    const back: RoleGrant = { deviceId: old.id, publicKey: old.publicKey, roles: old.roles, epoch: k.epoch, signerId: me, signature: "" };
    save(k, { ...back, signature: sign(roleGrantText(back, k.clusterId ?? "")) });
  }
  k.setMeta("coordinator", me);
  k.setMeta("coordinator_epoch", epoch);
  k.db.prepare("UPDATE devices SET owner = 1 WHERE id = ?").run(me);
  // What the last coordinator kept of a tab that left it isn't here.
  k.db.exec("DELETE FROM session_homes");
  if (since) k.setMeta("since", JSON.stringify(since));
  k.db.exec("DELETE FROM meta WHERE key LIKE 'local.%'");
  if (old) k.setMeta("local.deposed", old.id);
}

/** The last coordinator, until it is heard from as a member: its tabs go on elsewhere without a grace period. */
export const deposedId = (k: ClusterKernel): string | null => k.meta("local.deposed") ?? null;

/** Says that the coordinator runs this tab. Without a row that is true of whichever device coordinates, also after a change. */
export function claimOwn(k: ClusterKernel, id: string): void {
  if (!k.coordinatorId) return;
  k.db
    .prepare("INSERT INTO sessions (id, device_id, epoch, state) VALUES (?, ?, 0, 'open') ON CONFLICT(id) DO UPDATE SET state = 'open' WHERE device_id = excluded.device_id AND state <> 'open'")
    .run(id, k.coordinatorId);
}

const chainOf = (k: ClusterKernel): Succession[] => JSON.parse(k.meta("chain") ?? "[]") as Succession[];

/** A removal another owner device signed that this copy missed. */
function drop(k: ClusterKernel, r: RevokedKey, epoch: number, now: number): void {
  k.db.prepare("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)").run(r.publicKey, r.deviceId, epoch, now);
  const d = k.devices().find((x) => x.publicKey === r.publicKey);
  if (d) k.dropDevice(d.id, now);
  k.db.prepare("DELETE FROM approvers WHERE public_key = ?").run(r.publicKey);
}

/** Answers one question with proof that this device coordinates. */
export function leaderClaim(k: ClusterKernel, nonce: string, sign: Sign): LeaderClaim {
  const me = k.coordinatorId ? k.device(k.coordinatorId) : null;
  if (!k.clusterId || !me) throw new ClusterError("no-cluster", "This device has no cluster.", 404);
  const since = k.meta("since");
  const c: LeaderClaim = {
    clusterId: k.clusterId,
    epoch: coordinatorEpoch(k),
    holder: me.id,
    publicKey: me.publicKey,
    name: me.name,
    ...(since ? { since: JSON.parse(since) as KernelPosition } : {}),
    chain: chainOf(k),
    nonce,
    signature: "",
  };
  return { ...c, signature: sign(leaderText(c)) };
}

/** Who could be the next coordinator, for the devices that may have to find it. */
export function successors(k: ClusterKernel): RoleGrant[] {
  return grants(k).filter((g) => {
    const d = k.device(g.deviceId);
    return g.roles.includes("coordinator") && g.deviceId !== k.coordinatorId && !!d && d.state !== "removed" && d.publicKey === g.publicKey;
  });
}
