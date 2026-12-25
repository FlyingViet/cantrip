// How a device finds out that another one coordinates now (design sections 4.3 and 12.1), and what the last
// coordinator does then: it stops at once, keeps what it changed alone for the owner to look at, and joins
// again. Mirrors Succession.swift.
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";
import { openSealed, randomKey, sealTo, secretboxDecrypt, secretboxEncrypt, wipe, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel, DeviceRecord } from "./kernel";
import { clientHosts, clientsOf } from "./clients";
import { askLeader, outranks, type Candidate, type LeaderClaim } from "./leader";
import type { Fetch, Membership } from "./member";
import { writePrivate } from "./privateFile";
import { divergence, rankOf, standbyId, successors } from "./standby";
import { coordinatorKeys } from "./store";

export const deviceAddress = (d: DeviceRecord | null): string | null => (typeof d?.probe.address === "string" ? d.probe.address : null);

/** Who else may coordinate, and where to ask them. */
export function candidates(k: ClusterKernel): Candidate[] {
  return successors(k).flatMap((g) => {
    const d = k.device(g.deviceId), address = deviceAddress(d);
    return d && address ? [{ id: d.id, key: d.publicKey, name: d.name, address }] : [];
  });
}

// ---- what a deposed coordinator changed alone ----

/** Sealed to this device's own key, never sent anywhere or applied, gone after 30 days. */
export interface Snapshot {
  id: string;
  at: number;
  epoch: number;
  holder: string;
  holderName: string;
  key: string;
  nonce: string;
  cipher: string;
}
export const SNAPSHOT_KEEP_MS = 30 * 86_400_000;
const snapshotFolder = (dir: string) => join(dir, "snapshots");

/** Newest first; removes the ones that are too old. */
export function snapshots(dir: string, now: number): Snapshot[] {
  const folder = snapshotFolder(dir);
  if (!existsSync(folder)) return [];
  return readdirSync(folder).filter((n) => /^\d+\.json$/.test(n)).flatMap((name) => {
    try {
      const s = JSON.parse(readFileSync(join(folder, name), "utf8")) as Snapshot;
      if (now - s.at < SNAPSHOT_KEEP_MS) return [s];
      rmSync(join(folder, name), { force: true });
    } catch {
      /* unreadable: left for a person */
    }
    return [];
  }).sort((a, b) => b.at - a.at);
}

export function forgetSnapshot(dir: string, id: string): void {
  const file = join(snapshotFolder(dir), `${id}.json`);
  if (!/^\d+$/.test(id) || !existsSync(file)) throw new ClusterError("no-snapshot", "No such snapshot.", 404);
  rmSync(file);
}

type Divergence = ReturnType<typeof divergence>;

export function openSnapshot(s: Snapshot, key: DeviceKeyPair): Divergence["body"] {
  const secret = openSealed(s.key, key);
  if (!secret) throw new ClusterError("sealed", "This device can't open that snapshot any more: its cluster key changed.", 409);
  const plain = secretboxDecrypt(s.cipher, s.nonce, secret);
  wipe(secret);
  if (!plain) throw new ClusterError("damaged", "That snapshot is damaged.", 409);
  return JSON.parse(Buffer.from(plain).toString("utf8")) as Divergence["body"];
}

/** One line per change that means something to a person. Values of settings aren't repeated. */
export function snapshotItems(body: Divergence["body"]): Array<{ kind: string; what: string }> {
  const changes = body.changes?.map((c) => ({ table: c.t, gone: c.o === "del", r: c.r })) ??
    Object.keys(body.tables ?? {}).sort().flatMap((table) => body.tables![table].map((r) => ({ table, gone: false, r })));
  const out: Array<{ kind: string; what: string }> = [];
  for (const { table, gone, r } of changes) {
    const s = (key: string) => String(r[key] ?? "");
    let item: { kind: string; what: string };
    switch (table) {
      case "holds": item = { kind: "Hold", what: gone ? `lifted ${s("id")}` : `${s("scope")}: ${s("reason")} (from ${s("source")})` }; break;
      case "settings": item = { kind: "Setting", what: s("key") }; break;
      case "devices": item = { kind: "Device", what: gone ? `${s("id")} removed` : `${s("name")}: ${s("state")}` }; break;
      case "revoked_keys": item = { kind: "Removed key", what: s("device_id") }; break;
      case "approvers": item = { kind: "Approver", what: gone ? `${s("id")} removed` : s("name") }; break;
      case "sessions": item = { kind: "Tab", what: `${s("id").slice(0, 8)} on ${s("device_id")}, ${s("state")}` }; break;
      case "intents": item = { kind: "Outside action", what: `${s("kind")} in tab ${s("session_id").slice(0, 8)}: ${s("state")}` }; break;
      case "services": item = { kind: "Service", what: `${s("name")} ${s("state")}` }; break;
      case "secrets": item = { kind: "Secret", what: `${s("name")} (value not shown)` }; break;
      default: continue;
    }
    const last = out[out.length - 1];
    if (last?.kind !== item.kind || last.what !== item.what) out.push(item);
  }
  return out;
}

// ---- stepping down ----

/** Windows keeps a file that something still reads for a moment. */
export function removeFiles(...paths: string[]): void {
  for (const p of paths) rmSync(p, { force: true, recursive: true, maxRetries: 5, retryDelay: 100 });
}

export const databaseFiles = (path: string): string[] => [path, `${path}-wal`, `${path}-shm`];

function saveSnapshot(d: Divergence, dir: string, key: DeviceKeyPair, claim: LeaderClaim, now: number): void {
  const secret = randomKey();
  const box = secretboxEncrypt(Buffer.from(JSON.stringify(d.body)), secret);
  const saved: Snapshot = { id: String(now), at: now, epoch: d.epoch, holder: claim.holder, holderName: claim.name, key: sealTo(secret, key.publicKey), nonce: box.nonce, cipher: box.cipher };
  wipe(secret);
  mkdirSync(snapshotFolder(dir), { recursive: true, mode: 0o700 });
  writePrivate(join(snapshotFolder(dir), `${saved.id}.json`), JSON.stringify(saved));
}

/**
 * Another device coordinates: what this one changed alone is saved first, then it is a member, and only then do its
 * records go (the caller closes and removes them in the same step).
 */
export function stepDown(k: ClusterKernel, dir: string, key: DeviceKeyPair, claim: LeaderClaim, address: string, now: number): Membership {
  const me = k.coordinatorId ? k.device(k.coordinatorId) : null;
  if (!me) throw new ClusterError("no-cluster", "This device has no cluster.", 404);
  // With voters nothing changed here alone: what the others don't have was never acknowledged.
  if (!k.isReplicated) saveSnapshot(divergence(k, claim), dir, key, claim, now);
  const m: Membership = {
    address,
    clusterId: claim.clusterId,
    deviceId: me.id,
    roles: me.roles,
    tier: "member",
    epoch: k.epoch,
    revoked: k.revokedKeys(),
    members: k.devices().map((x) => ({ id: x.id, publicKey: x.publicKey, state: x.state })),
    state: "ready",
    secrets: [],
    seen: {},
    lastHeartbeat: 0,
    cluster: { name: k.clusterName, coordinatorId: claim.holder, coordinatorName: claim.name, coordinatorKey: claim.publicKey },
    coordinatorEpoch: claim.epoch,
    followed: coordinatorKeys(k),
    candidates: candidates(k).filter((c) => c.id !== claim.holder),
    clients: clientsOf(k),
    hosts: clientHosts(k),
  };
  // Its settings are the cluster's already; nothing it applied as a member long ago counts.
  writePrivate(join(dir, "applied.json"), JSON.stringify({ seeded: true }));
  writePrivate(join(dir, "membership.json"), JSON.stringify(m));
  return m;
}

/** After a change of role that was cut off before its last file went: which of the two is outdated. */
export function outdatedRole(k: ClusterKernel, m: Membership | null): "kernel" | "membership" | null {
  if (!m?.cluster || !k.clusterId || k.clusterId !== m.clusterId || !k.coordinatorId) return null;
  const theirs = { epoch: m.coordinatorEpoch ?? 1, holder: m.cluster.coordinatorId }, mine = rankOf(k);
  if (outranks(mine, theirs)) return k.coordinatorId === m.deviceId ? "membership" : null;
  return outranks(theirs, mine) ? "kernel" : null;
}

/** On a coordinator with a standby: asks that one whether it took over, at the start and while it isn't heard. With
 *  voters it asks every device that may have, for as long as this one doesn't hold the lease. */
export class SuccessionWatch {
  private timer: ReturnType<typeof setTimeout> | null = null;
  private running = 0;

  constructor(private readonly d: { http: Fetch; kernel(): ClusterKernel | null; isHeard(): boolean; leads(): boolean; stepDown(claim: LeaderClaim, address: string): void; everyMs?: number; log?: (line: string) => void }) {}

  start(): void {
    if (this.timer || this.running) return;
    const mine = ++this.running;
    let first = true;
    const turn = async (): Promise<void> => {
      this.timer = null;
      const k = this.d.kernel();
      if (!k?.clusterId || (!standbyId(k) && !k.isReplicated)) return this.stop();
      if ((k.isReplicated ? !this.d.leads() : first || !this.d.isHeard()) && (await this.check())) return this.stop();
      first = false;
      if (this.running !== mine) return;
      this.timer = setTimeout(() => void turn(), this.d.everyMs ?? 3_000);
      this.timer.unref();
    };
    void turn();
  }

  stop(): void {
    this.running = 0;
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
  }

  /** True when another device coordinates and this one has stepped down. */
  async check(): Promise<boolean> {
    const k = this.d.kernel();
    const me = k?.coordinatorId ? k.device(k.coordinatorId) : null;
    if (!k?.clusterId || !me) return false;
    const others = k.isReplicated ? successors(k).map((g) => k.device(g.deviceId)) : [k.device(standbyId(k) ?? "")];
    const known = { clusterId: k.clusterId, rank: rankOf(k), trusted: { [me.id]: me.publicKey }, revoked: k.revokedKeys() };
    let claim: LeaderClaim | null = null, address = "";
    for (const a of others.map(deviceAddress)) {
      if (!a || claim) continue;
      claim = await askLeader(this.d.http, a, known, this.d.log);
      address = a;
    }
    if (!claim || this.d.kernel() !== k) return false;
    try {
      this.d.stepDown(claim, address);
      return true;
    } catch (e) {
      this.d.log?.(`cluster-leader: ${claim.holder} coordinates now, but this device couldn't step down: ${e instanceof Error ? e.message : String(e)}`);
      return false;
    }
  }
}
