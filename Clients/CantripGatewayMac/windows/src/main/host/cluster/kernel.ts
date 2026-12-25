// The coordination kernel with its local SQLite backing (design sections 6.1, 10,
// 11, 13 and 19.5). One coordinator writes it in phase 1; nothing replicates yet.
// The file is opened only once a cluster exists, so a single device pays nothing.
import { chmodSync, existsSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";
import { randomUUID, randomInt } from "node:crypto";
import {
  approvalText,
  approverRevokeText,
  approverText,
  auditText,
  checkProtocol,
  CLIENT_PREFIX,
  CLUSTER_PROTOCOL_VERSION,
  JOIN_REQUEST_TTL_MS,
  removalText,
  sanitizeCapabilities,
  scopeText,
  secretEnvelopeText,
  settingText,
  sortedList,
  TIER_ROLES,
  type DeviceTier,
  type JoinApproval,
  type Role,
  type SecretScope,
} from "./protocol";
import {
  b64,
  hashHex,
  openSealed,
  randomKey,
  sealTo,
  secretboxDecrypt,
  secretboxEncrypt,
  sign,
  verify,
  wipe,
  type DeviceKeyPair,
} from "./crypto";
import type { DeviceState, PlacementDevice } from "./placement";
import { envelopeText, openEnvelope, type SecretEnvelope } from "./secrets";
import { KernelDatabase } from "./database";
import { pruneLog, setLogging } from "./kernelLog";
import type { StoreCommitter } from "./store";
import { placedSessions, returnSessions, SESSION_TABLES } from "./sessions";
import { hasServices, releaseServices, SERVICE_TABLES } from "./services";
export { envelopeText, openEnvelope, type SecretEnvelope } from "./secrets";

export const JOIN_CODE_ATTEMPTS = 3;

import { ClusterError } from "./errors";
export { ClusterError } from "./errors";
export { CLIENT_PREFIX } from "./protocol";

export interface DeviceRecord {
  id: string;
  name: string;
  publicKey: string;
  tier: DeviceTier;
  roles: Role[];
  state: DeviceState;
  owner: boolean;
  capabilities: string[];
  probe: Record<string, unknown>;
  signins: PlacementDevice["signins"];
  protocol: number;
  joinedAt: number;
  lastSeen: number;
}

export interface JoinRequest {
  id: string;
  deviceId: string;
  name: string;
  publicKey: string;
  tier: DeviceTier;
  requestedRoles: Role[];
  nonce: string;
  tailnetNode: string;
  code: string;
  attempts: number;
  expiresAt: number;
  protocol: number;
  state: "pending" | "admitted" | "refused" | "expired";
}

export interface DeployHold {
  id: string;
  scope: string; // cluster | device:<id> | role:coordinator
  source: string;
  reason: string;
  until: number | null;
}

export interface LeaseGrant {
  resource: string;
  holder: string;
  deviceId: string;
  generation: number;
  expiresAt: number;
}


export interface AuditEntry {
  seq: number;
  prev: string;
  secret: string;
  version: number;
  device: string;
  job: string;
  at: number;
  hash: string;
  signature: string;
}

export interface Job {
  id: string;
  deviceId: string;
  state: "running" | "done" | "cancelled";
}

/** Setting keys that can make code run or widen what agents may do (design 19.2). */
export const SIGNED_SETTING_PREFIXES = ["agentPolicy", "mcp.", "hooks.", "skills.", "services.", "upgrade.", "permissionMode", "allowActions", "claudePermissionMode", "codexPermissionMode", "agyPermissionMode", "copilotAllowTools"];

export function isSignedSetting(key: string): boolean {
  return SIGNED_SETTING_PREFIXES.some((p) => key === p || key.startsWith(p));
}

type Row = Record<string, unknown>;

export const APPROVER_REQUEST_TTL_MS = 10 * 60_000;

export interface Approver {
  id: string;
  name: string;
  publicKey: string;
  nonce: string;
  signerId: string;
  signature: string;
}

export interface ApproverRequest {
  id: string;
  name: string;
  publicKey: string;
  nonce: string;
  expiresAt: number;
  /** Apple confirmed it is Cantrip on an iPhone or iPad; otherwise it is only what it says it is. */
  attested?: boolean;
}

export interface SettingRow {
  key: string;
  value: string;
  revision: number;
  signerId?: string;
  signature?: string;
}

/** Raised with a table change, which takes two releases (design section 14.1): first both shapes are written and
 *  read, then the old one goes. So a kernel one step newer still works here, and two steps don't. */
export const KERNEL_SCHEMA = 1;

export class ClusterKernel {
  readonly db: KernelDatabase;
  /** Set while this kernel's changes count only in the replicated store. */
  committer: StoreCommitter | null = null;

  private constructor(readonly path: string) {
    if (path !== ":memory:") {
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
    }
    this.db = new KernelDatabase(path);
    if (path !== ":memory:") {
      try {
        chmodSync(path, 0o600);
      } catch {
        /* Windows ignores POSIX modes; the profile directory is already per-user. */
      }
    }
    this.db.exec("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);");
    const schema = Number(this.meta("schema") ?? 0);
    if (schema > KERNEL_SCHEMA + 1) {
      this.db.close();
      throw new ClusterError("newer-kernel", "This cluster's records were written by a newer Cantrip. Update Cantrip on this device.", 426);
    }
    if (schema < KERNEL_SCHEMA) this.setMeta("schema", KERNEL_SCHEMA);
    this.db.exec(`
      CREATE TABLE IF NOT EXISTS devices (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, tier TEXT NOT NULL,
        roles TEXT NOT NULL, state TEXT NOT NULL, owner INTEGER NOT NULL, capabilities TEXT NOT NULL,
        probe TEXT NOT NULL, signins TEXT NOT NULL, protocol INTEGER NOT NULL, joined_at INTEGER NOT NULL,
        last_seen INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS revoked_keys (public_key TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS join_requests (
        id TEXT PRIMARY KEY, device_id TEXT NOT NULL, name TEXT NOT NULL, public_key TEXT NOT NULL, tier TEXT NOT NULL,
        requested_roles TEXT NOT NULL, nonce TEXT NOT NULL, tailnet_node TEXT NOT NULL, code TEXT NOT NULL,
        attempts INTEGER NOT NULL, expires_at INTEGER NOT NULL, protocol INTEGER NOT NULL, state TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS used_nonces (nonce TEXT PRIMARY KEY, at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS recovery_keys (public_key TEXT PRIMARY KEY, created_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS leases (resource TEXT PRIMARY KEY, holder TEXT NOT NULL, device_id TEXT NOT NULL, generation INTEGER NOT NULL, expires_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS lease_generations (resource TEXT PRIMARY KEY, generation INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS holds (id TEXT PRIMARY KEY, scope TEXT NOT NULL, source TEXT NOT NULL, reason TEXT NOT NULL, until INTEGER);
      CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, state TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS drains (device_id TEXT PRIMARY KEY, deadline INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS secrets (name TEXT PRIMARY KEY, envelope TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS seen_versions (device_id TEXT NOT NULL, name TEXT NOT NULL, version INTEGER NOT NULL, PRIMARY KEY (device_id, name));
      CREATE TABLE IF NOT EXISTS audit (seq INTEGER PRIMARY KEY, prev TEXT NOT NULL, secret TEXT NOT NULL, version INTEGER NOT NULL,
        device TEXT NOT NULL, job TEXT NOT NULL, at INTEGER NOT NULL, hash TEXT NOT NULL, signature TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, signer TEXT, signature TEXT, revision INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS blobs (hash TEXT PRIMARY KEY, body TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS approvers (id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, nonce TEXT NOT NULL,
        signer TEXT NOT NULL, signature TEXT NOT NULL, created_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS approver_requests (id TEXT PRIMARY KEY, name TEXT NOT NULL, public_key TEXT NOT NULL, nonce TEXT NOT NULL, expires_at INTEGER NOT NULL,
        attested INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS device_settings (device_id TEXT PRIMARY KEY, manifest TEXT NOT NULL, revision TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS device_commands (id TEXT PRIMARY KEY, device_id TEXT NOT NULL, body TEXT NOT NULL, result TEXT, expires_at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS attached_workers (id TEXT PRIMARY KEY, entry TEXT NOT NULL, source TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS clients (id TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, public_key TEXT NOT NULL UNIQUE, via TEXT NOT NULL, main INTEGER NOT NULL, push TEXT,
        created_at INTEGER NOT NULL, revoked_at INTEGER);
      CREATE TABLE IF NOT EXISTS role_grants (device_id TEXT PRIMARY KEY, public_key TEXT NOT NULL, roles TEXT NOT NULL, epoch INTEGER NOT NULL, signer TEXT NOT NULL, signature TEXT NOT NULL);
    `);
    this.db.exec(SESSION_TABLES);
    this.db.exec(SERVICE_TABLES);
    // A kernel from before phones could prove themselves.
    if (!(this.db.prepare("PRAGMA table_info(approver_requests)").all() as Row[]).some((c) => c.name === "attested")) this.db.exec("ALTER TABLE approver_requests ADD COLUMN attested INTEGER NOT NULL DEFAULT 0");
    // The coordinator's own, whose changes count only with a majority: nothing changes before `attach`.
    if (this.isReplicated && !this.meta("local.copy.log")) {
      const refuse = () => {
        throw new ClusterError("no-majority", "Most of the cluster's voters can't be reached, so nothing can change right now. Running work goes on.", 503);
      };
      this.db.hooks = { begin: refuse, commit: refuse };
    }
  }

  /** Opens an existing kernel or creates one. Callers create one only when a cluster is founded or joined. */
  static open(path: string): ClusterKernel {
    return new ClusterKernel(path);
  }

  static exists(path: string): boolean {
    return existsSync(path);
  }

  close(): void {
    this.db.close();
  }

  // ---- meta ----

  meta(key: string): string | null {
    const row = this.db.prepare("SELECT value FROM meta WHERE key = ?").get(key) as Row | undefined;
    return row ? String(row.value) : null;
  }

  setMeta(key: string, value: string | number): void {
    this.db.prepare("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value").run(key, String(value));
  }

  /** Whether this cluster's records count only with a majority of voters. */
  get isReplicated(): boolean {
    return this.meta("replicated") === "1";
  }

  get clusterId(): string | null {
    return this.meta("cluster_id");
  }

  get epoch(): number {
    return Number(this.meta("membership_epoch") ?? "0");
  }

  get settingsRevision(): number {
    return Number(this.meta("settings_revision") ?? "0");
  }

  bumpEpoch(): number {
    const next = this.epoch + 1;
    this.setMeta("membership_epoch", next);
    return next;
  }

  /** Founds a cluster with this device as its first, owner member holding every role. */
  found(input: { clusterName: string; device: Omit<DeviceRecord, "roles" | "state" | "owner" | "joinedAt" | "lastSeen" | "protocol"> }, now: number): DeviceRecord {
    if (this.clusterId) throw new ClusterError("exists", "This device already belongs to a cluster.");
    this.setMeta("cluster_id", randomUUID());
    this.setMeta("cluster_name", input.clusterName);
    this.setMeta("membership_epoch", 1);
    this.setMeta("coordinator", input.device.id);
    const record: DeviceRecord = {
      ...input.device,
      capabilities: sanitizeCapabilities(input.device.tier, input.device.capabilities),
      roles: [...TIER_ROLES[input.device.tier]],
      state: "ready",
      owner: true,
      protocol: CLUSTER_PROTOCOL_VERSION,
      joinedAt: now,
      lastSeen: now,
    };
    this.insertDevice(record);
    return record;
  }

  get clusterName(): string {
    return this.meta("cluster_name") ?? "Cantrip";
  }

  get coordinatorId(): string | null {
    return this.meta("coordinator");
  }

  // ---- devices ----

  private insertDevice(d: DeviceRecord): void {
    this.db
      .prepare(
        `INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(d.id, d.name, d.publicKey, d.tier, JSON.stringify(d.roles), d.state, d.owner ? 1 : 0, JSON.stringify(d.capabilities), JSON.stringify(d.probe), JSON.stringify(d.signins), d.protocol, d.joinedAt, d.lastSeen);
  }

  private rowToDevice(r: Row): DeviceRecord {
    return {
      id: String(r.id),
      name: String(r.name),
      publicKey: String(r.public_key),
      tier: String(r.tier) as DeviceTier,
      roles: JSON.parse(String(r.roles)),
      state: String(r.state) as DeviceState,
      owner: Number(r.owner) === 1,
      capabilities: JSON.parse(String(r.capabilities)),
      probe: JSON.parse(String(r.probe)),
      signins: JSON.parse(String(r.signins)),
      protocol: Number(r.protocol),
      joinedAt: Number(r.joined_at),
      lastSeen: Number(r.last_seen),
    };
  }

  devices(includeRemoved = false): DeviceRecord[] {
    const rows = this.db.prepare("SELECT * FROM devices ORDER BY joined_at, id").all() as Row[];
    return rows.map((r) => this.rowToDevice(r)).filter((d) => includeRemoved || d.state !== "removed");
  }

  device(id: string): DeviceRecord | null {
    const r = this.db.prepare("SELECT * FROM devices WHERE id = ?").get(id) as Row | undefined;
    return r ? this.rowToDevice(r) : null;
  }

  isKeyRevoked(publicKey: string): boolean {
    return !!this.db.prepare("SELECT 1 FROM revoked_keys WHERE public_key = ?").get(publicKey);
  }

  revokedKeys(): string[] {
    return (this.db.prepare("SELECT public_key FROM revoked_keys ORDER BY public_key").all() as Row[]).map((r) => String(r.public_key));
  }

  /** Records a probe. Capabilities pass through the tier filter, so a Linux member cannot claim signing or a backend. */
  recordProbe(deviceId: string, probe: { capabilities: string[]; signins?: PlacementDevice["signins"]; details: Record<string, unknown>; protocol: number }, now: number): DeviceRecord {
    const d = this.requireLiveDevice(deviceId);
    const caps = sanitizeCapabilities(d.tier, probe.capabilities);
    const signins = d.tier === "member" ? (probe.signins ?? {}) : {};
    this.db
      .prepare("UPDATE devices SET capabilities = ?, signins = ?, probe = ?, protocol = ?, last_seen = ? WHERE id = ?")
      .run(JSON.stringify(caps), JSON.stringify(signins), JSON.stringify(probe.details), probe.protocol, now, deviceId);
    return this.device(deviceId)!;
  }

  touch(deviceId: string, now: number): void {
    this.db.prepare("UPDATE devices SET last_seen = ? WHERE id = ?").run(now, deviceId);
  }

  requireLiveDevice(id: string): DeviceRecord {
    const d = this.device(id);
    if (!d || d.state === "removed") throw new ClusterError("unknown-device", `No current member named ${id}.`, 404);
    return d;
  }

  private setState(id: string, state: DeviceState): void {
    this.db.prepare("UPDATE devices SET state = ? WHERE id = ?").run(state, id);
  }

  cordon(id: string): DeviceRecord {
    const d = this.requireLiveDevice(id);
    if (d.state === "ready" || d.state === "canary") this.setState(id, "cordoned");
    return this.device(id)!;
  }

  uncordon(id: string): DeviceRecord {
    const d = this.requireLiveDevice(id);
    if (d.state === "cordoned" || d.state === "drained") {
      this.setState(id, "ready");
      this.db.prepare("DELETE FROM drains WHERE device_id = ?").run(id);
    }
    return this.device(id)!;
  }

  // ---- jobs and drain ----

  startJob(deviceId: string, jobId = randomUUID()): Job {
    const d = this.requireLiveDevice(deviceId);
    if (d.state !== "ready" && d.state !== "canary") throw new ClusterError("not-placeable", `${d.name} takes no new work (${d.state}).`, 409);
    this.db.prepare("INSERT INTO jobs (id, device_id, state) VALUES (?, ?, 'running')").run(jobId, deviceId);
    return { id: jobId, deviceId, state: "running" };
  }

  finishJob(jobId: string): void {
    this.db.prepare("UPDATE jobs SET state = 'done' WHERE id = ? AND state = 'running'").run(jobId);
  }

  runningJobs(deviceId: string): Job[] {
    return (this.db.prepare("SELECT * FROM jobs WHERE device_id = ? AND state = 'running'").all(deviceId) as Row[]).map((r) => ({
      id: String(r.id),
      deviceId: String(r.device_id),
      state: "running" as const,
    }));
  }

  drain(id: string, deadline: number, now: number): DeviceRecord {
    this.requireLiveDevice(id);
    this.setState(id, "draining");
    this.db.prepare("INSERT INTO drains (device_id, deadline) VALUES (?, ?) ON CONFLICT(device_id) DO UPDATE SET deadline = excluded.deadline").run(id, deadline);
    this.db.prepare("DELETE FROM leases WHERE device_id = ?").run(id);
    this.tick(now);
    return this.device(id)!;
  }

  /** Advances drains: a device with no running job, or past its deadline, is drained; late jobs are cancelled. */
  tick(now: number): void {
    const drains = this.db.prepare("SELECT device_id, deadline FROM drains").all() as Row[];
    for (const row of drains) {
      const id = String(row.device_id);
      const d = this.device(id);
      if (!d || d.state !== "draining") continue;
      if (now >= Number(row.deadline)) {
        this.db.prepare("UPDATE jobs SET state = 'cancelled' WHERE device_id = ? AND state = 'running'").run(id);
        releaseServices(this, id, now);
      }
      // Its services and its tabs leave first; the coordinator moves them. A tab that can't leave in time stays there.
      const tabsLeft = now < Number(row.deadline) && placedSessions(this).some((s) => s.deviceId === id);
      if (this.runningJobs(id).length === 0 && !hasServices(this, id) && !tabsLeft) this.setState(id, "drained");
    }
    this.db.prepare("DELETE FROM leases WHERE expires_at <= ?").run(now);
    this.db.prepare("DELETE FROM holds WHERE until <= ?").run(now);
    pruneLog(this);
  }

  // ---- join, approval, removal ----

  requestJoin(
    input: { deviceId: string; name: string; publicKey: string; tier: DeviceTier; requestedRoles: Role[]; nonce: string; tailnetNode?: string; protocol: number },
    now: number,
    /** Adoption: the owner already signed this ID, code and expiry. */
    adopted?: { id: string; code: string; expiresAt: number },
  ): { request: JoinRequest; code: string } {
    if (!this.clusterId) throw new ClusterError("no-cluster", "This device is not a coordinator.", 404);
    const compat = checkProtocol(CLUSTER_PROTOCOL_VERSION, input.protocol, input.name || input.deviceId);
    if (!compat.ok) throw new ClusterError("protocol", compat.message, 426);
    if (this.isKeyRevoked(input.publicKey)) throw new ClusterError("revoked-key", "This device key was revoked. Remove the device's cluster data and create a new key.", 403);
    if (!/^[A-Za-z0-9._-]{1,64}$/.test(input.deviceId)) throw new ClusterError("bad-id", "Device ID must be 1-64 letters, digits, dot, dash or underscore.");
    if (b64.dec(input.publicKey).length !== 32) throw new ClusterError("bad-key", "Malformed device key.");
    const existing = this.device(input.deviceId);
    if (existing && existing.state !== "removed") throw new ClusterError("exists", `${input.deviceId} is already a member.`, 409);
    // One pending request per device; a fresh request replaces the old one.
    this.db.prepare("UPDATE join_requests SET state = 'expired' WHERE device_id = ? AND state = 'pending'").run(input.deviceId);
    const recent = this.db.prepare("SELECT COUNT(*) AS n FROM join_requests WHERE expires_at > ?").get(now - JOIN_REQUEST_TTL_MS) as Row;
    if (Number(recent.n) >= 20) throw new ClusterError("rate-limited", "Too many join requests. Try again in a few minutes.", 429);
    const code = adopted?.code ?? String(randomInt(0, 1_000_000)).padStart(6, "0");
    const request: JoinRequest = {
      id: adopted?.id ?? randomUUID(),
      deviceId: input.deviceId,
      name: plainName(input.name),
      publicKey: input.publicKey,
      tier: input.tier,
      requestedRoles: input.requestedRoles.filter((r) => TIER_ROLES[input.tier].includes(r)),
      nonce: input.nonce,
      tailnetNode: input.tailnetNode ?? "",
      code,
      attempts: 0,
      expiresAt: adopted?.expiresAt ?? now + JOIN_REQUEST_TTL_MS,
      protocol: input.protocol,
      state: "pending",
    };
    this.db
      .prepare(
        `INSERT INTO join_requests (id, device_id, name, public_key, tier, requested_roles, nonce, tailnet_node, code, attempts, expires_at, protocol, state)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(request.id, request.deviceId, request.name, request.publicKey, request.tier, JSON.stringify(request.requestedRoles), request.nonce, request.tailnetNode, code, 0, request.expiresAt, request.protocol, "pending");
    return { request, code };
  }

  joinRequest(id: string): JoinRequest | null {
    const r = this.db.prepare("SELECT * FROM join_requests WHERE id = ?").get(id) as Row | undefined;
    if (!r) return null;
    return {
      id: String(r.id),
      deviceId: String(r.device_id),
      name: String(r.name),
      publicKey: String(r.public_key),
      tier: String(r.tier) as DeviceTier,
      requestedRoles: JSON.parse(String(r.requested_roles)),
      nonce: String(r.nonce),
      tailnetNode: String(r.tailnet_node),
      code: String(r.code),
      attempts: Number(r.attempts),
      expiresAt: Number(r.expires_at),
      protocol: Number(r.protocol),
      state: String(r.state) as JoinRequest["state"],
    };
  }

  pendingRequests(now: number): JoinRequest[] {
    return (this.db.prepare("SELECT id FROM join_requests WHERE state = 'pending' AND expires_at > ? ORDER BY expires_at").all(now) as Row[])
      .map((r) => this.joinRequest(String(r.id))!)
      .filter(Boolean);
  }

  /** Public keys allowed to sign approvals and removals: current owner devices and recovery keys. */
  approverKey(signerId: string): string | null {
    if (signerId.startsWith("recovery:")) {
      const key = signerId.slice("recovery:".length);
      return this.db.prepare("SELECT 1 FROM recovery_keys WHERE public_key = ?").get(key) ? key : null;
    }
    if (signerId.startsWith(CLIENT_PREFIX)) {
      const a = this.approver(signerId);
      return a && !this.isKeyRevoked(a.publicKey) ? a.publicKey : null;
    }
    const d = this.device(signerId);
    if (!d || !d.owner || d.state === "removed" || this.isKeyRevoked(d.publicKey)) return null;
    return d.publicKey;
  }

  nonceUsed(nonce: string): boolean {
    return !!this.db.prepare("SELECT 1 FROM used_nonces WHERE nonce = ?").get(nonce);
  }

  /** Builds the unsigned approval an owner device signs with one tap. */
  approvalFor(request: JoinRequest, signerId: string, roles: Role[], now: number, code = ""): Omit<JoinApproval, "signature"> {
    return {
      requestId: request.id,
      publicKey: request.publicKey,
      tailnetNode: request.tailnetNode,
      tier: request.tier,
      roles: [...roles].sort(),
      nonce: request.nonce,
      expiresAt: Math.min(request.expiresAt, now + JOIN_REQUEST_TTL_MS),
      code,
      signerId,
    };
  }

  /** The owner turned the request down. Nothing is admitted and the device has to ask again. */
  refuseRequest(id: string): void {
    this.db.prepare("UPDATE join_requests SET state = 'refused' WHERE id = ? AND state = 'pending'").run(id);
  }

  /** A current owner device signed exactly this, and it wasn't used before. An adoption checks this before
   *  it contacts the new device, so nobody else can spend a guess at its code. */
  checkSigned(approval: JoinApproval): void {
    if (this.nonceUsed(approval.nonce)) {
      throw new ClusterError("replayed", "This approval was already used.", 403);
    }
    const signerKey = this.approverKey(approval.signerId);
    if (!signerKey) throw new ClusterError("bad-approver", "The approval is not from a current owner device.", 403);
    const { signature, ...unsigned } = approval;
    if (!verify(approvalText(unsigned), signature, signerKey)) throw new ClusterError("bad-signature", "The approval signature does not verify.", 403);
  }

  /** Admits a device only with a valid, unexpired, unreplayed approval signed by a current owner device. */
  admit(approval: JoinApproval | null, now: number): DeviceRecord {
    if (!approval) throw new ClusterError("no-approval", "A join needs an approval from a paired owner device.", 403);
    const request = this.joinRequest(approval.requestId);
    if (!request || request.state !== "pending") {
      if (this.nonceUsed(approval.nonce)) {
        throw new ClusterError("replayed", "This approval was already used.", 403);
      }
      throw new ClusterError("no-request", "No pending join request matches this approval.", 404);
    }
    if (now > request.expiresAt) {
      this.db.prepare("UPDATE join_requests SET state = 'expired' WHERE id = ?").run(request.id);
      throw new ClusterError("expired", "The join request expired. Start the join again.", 410);
    }
    this.checkSigned(approval);
    if (approval.publicKey !== request.publicKey || approval.tailnetNode !== request.tailnetNode || approval.nonce !== request.nonce || approval.tier !== request.tier) {
      throw new ClusterError("mismatch", "The approval was signed for a different request.", 403);
    }
    if (now > approval.expiresAt) throw new ClusterError("expired", "The approval expired.", 410);
    const allowed = TIER_ROLES[request.tier];
    for (const role of approval.roles) {
      if (!allowed.includes(role) || !request.requestedRoles.includes(role)) {
        throw new ClusterError("widened", `The approval grants ${role}, which this ${request.tier} request did not ask for or may not hold.`, 403);
      }
    }
    if (!request.tailnetNode) {
      if (approval.code !== request.code) {
        const attempts = request.attempts + 1;
        this.db.prepare("UPDATE join_requests SET attempts = ?, state = ? WHERE id = ?").run(attempts, attempts >= JOIN_CODE_ATTEMPTS ? "refused" : "pending", request.id);
        throw new ClusterError("wrong-code", attempts >= JOIN_CODE_ATTEMPTS ? "Wrong code three times; the request was refused." : "Wrong code.", 403);
      }
    }
    if (this.isKeyRevoked(request.publicKey)) throw new ClusterError("revoked-key", "This device key was revoked.", 403);
    this.db.prepare("INSERT INTO used_nonces (nonce, at) VALUES (?, ?)").run(approval.nonce, now);
    this.db.prepare("UPDATE join_requests SET state = 'admitted' WHERE id = ?").run(request.id);
    // A removed device that rejoins with a new key replaces its old row.
    this.db.prepare("DELETE FROM devices WHERE id = ? AND state = 'removed'").run(request.deviceId);
    const record: DeviceRecord = {
      id: request.deviceId,
      name: request.name,
      publicKey: request.publicKey,
      tier: request.tier,
      roles: [...approval.roles].sort() as Role[],
      state: "ready",
      owner: false,
      capabilities: [],
      probe: {},
      signins: {},
      protocol: request.protocol,
      joinedAt: now,
      lastSeen: now,
    };
    this.insertDevice(record);
    this.bumpEpoch();
    return record;
  }

  /** Removes a device: its key is revoked and the membership epoch rises. Secrets it could read are re-keyed and listed. */
  remove(id: string, signed: { signerId: string; signature: string; lost: boolean }, now: number): { device: DeviceRecord; rotate: string[] } {
    const d = this.requireLiveDevice(id);
    const signerKey = this.approverKey(signed.signerId);
    if (!signerKey) throw new ClusterError("bad-approver", "Removal must be signed by a current owner device or the recovery key.", 403);
    if (!verify(removalText(id, d.publicKey, this.epoch, signed.signerId, signed.lost), signed.signature, signerKey)) {
      throw new ClusterError("bad-signature", "The removal signature does not verify.", 403);
    }
    if (d.owner && this.devices().filter((x) => x.owner).length === 1 && !signed.signerId.startsWith("recovery:")) {
      throw new ClusterError("last-owner", "This is the last owner device. Dissolve the cluster or use the recovery key.", 409);
    }
    const epoch = this.bumpEpoch();
    this.db.prepare("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)").run(d.publicKey, id, epoch, now);
    this.dropDevice(id, now);
    const rotate: string[] = [];
    for (const env of this.secretEnvelopes()) {
      if (env.sealed[id]) rotate.push(env.name);
    }
    return { device: this.device(id)!, rotate };
  }

  // ---- recovery key ----

  /** Registers the public half of the offline recovery key. The secret half is returned once and never stored. */
  /** What a removed device had: its work, its tabs, its services, and its say in who coordinates. */
  dropDevice(id: string, now: number): void {
    this.db.prepare("UPDATE jobs SET state = 'cancelled' WHERE device_id = ? AND state = 'running'").run(id);
    this.db.prepare("DELETE FROM leases WHERE device_id = ?").run(id);
    returnSessions(this, id);
    releaseServices(this, id, now);
    this.setState(id, "removed");
    this.db.prepare("DELETE FROM device_settings WHERE device_id = ?").run(id);
    this.db.prepare("DELETE FROM device_commands WHERE device_id = ?").run(id);
    this.db.prepare("DELETE FROM role_grants WHERE device_id = ?").run(id);
    if (this.meta("standby") === id) {
      this.setMeta("standby", "");
      setLogging(this, false);
    }
    // It votes no more. The coordinator's next step takes it off the voters' list (`nextChange`).
    const voters = JSON.parse(this.meta("voters.want") || "[]") as string[];
    if (voters.includes(id)) this.setMeta("voters.want", JSON.stringify(voters.length > 3 ? voters.filter((v) => v !== id) : []));
  }

  addRecoveryKey(publicKey: string, now: number): void {
    this.db.prepare("INSERT OR IGNORE INTO recovery_keys (public_key, created_at) VALUES (?, ?)").run(publicKey, now);
  }

  hasRecoveryKey(): boolean {
    return !!this.db.prepare("SELECT 1 FROM recovery_keys LIMIT 1").get();
  }

  // ---- request authentication ----

  /** Verifies a signed member request; refuses removed devices and revoked keys. */
  authenticate(deviceId: string, text: string, signature: string, now: number): DeviceRecord {
    const d = this.device(deviceId);
    if (!d || d.state === "removed" || this.isKeyRevoked(d.publicKey)) throw new ClusterError("revoked", "This device is not a member of the cluster.", 401);
    if (!verify(text, signature, d.publicKey)) throw new ClusterError("bad-signature", "Request signature does not verify.", 401);
    this.touch(deviceId, now);
    return d;
  }

  // ---- leases with generations ----

  acquireLease(resource: string, holder: string, deviceId: string, ttlMs: number, now: number): { ok: true; lease: LeaseGrant } | { ok: false; heldBy: LeaseGrant } {
    this.tick(now);
    const cur = this.lease(resource);
    if (cur && cur.expiresAt > now && cur.holder !== holder) return { ok: false, heldBy: cur };
    const genRow = this.db.prepare("SELECT generation FROM lease_generations WHERE resource = ?").get(resource) as Row | undefined;
    const generation = (genRow ? Number(genRow.generation) : 0) + 1;
    this.db.prepare("INSERT INTO lease_generations (resource, generation) VALUES (?, ?) ON CONFLICT(resource) DO UPDATE SET generation = excluded.generation").run(resource, generation);
    const lease: LeaseGrant = { resource, holder, deviceId, generation, expiresAt: now + ttlMs };
    this.db
      .prepare("INSERT INTO leases (resource, holder, device_id, generation, expires_at) VALUES (?, ?, ?, ?, ?) ON CONFLICT(resource) DO UPDATE SET holder = excluded.holder, device_id = excluded.device_id, generation = excluded.generation, expires_at = excluded.expires_at")
      .run(resource, holder, deviceId, generation, lease.expiresAt);
    return { ok: true, lease };
  }

  lease(resource: string): LeaseGrant | null {
    const r = this.db.prepare("SELECT * FROM leases WHERE resource = ?").get(resource) as Row | undefined;
    if (!r) return null;
    return { resource, holder: String(r.holder), deviceId: String(r.device_id), generation: Number(r.generation), expiresAt: Number(r.expires_at) };
  }

  leases(now: number): LeaseGrant[] {
    try {
      this.tick(now);
    } catch {
      /* no majority of the voters: only the list below counts */
    }
    return (this.db.prepare("SELECT resource FROM leases WHERE expires_at > ? ORDER BY resource").all(now) as Row[]).map((r) => this.lease(String(r.resource))!);
  }

  /** Fencing: an action under a lease must carry the newest generation and an unexpired lease. */
  checkLease(resource: string, generation: number, now: number): void {
    const genRow = this.db.prepare("SELECT generation FROM lease_generations WHERE resource = ?").get(resource) as Row | undefined;
    const newest = genRow ? Number(genRow.generation) : 0;
    if (generation < newest) throw new ClusterError("stale-generation", `Stale lease generation ${generation}; the newest is ${newest}.`, 409);
    const cur = this.lease(resource);
    if (!cur || cur.generation !== generation || cur.expiresAt <= now) throw new ClusterError("no-lease", "The lease is not held.", 409);
  }

  releaseLease(resource: string, generation: number): void {
    this.db.prepare("DELETE FROM leases WHERE resource = ? AND generation = ?").run(resource, generation);
  }

  exclusiveDevices(now: number): Set<string> {
    const out = new Set<string>();
    for (const l of this.leases(now)) if (l.resource.startsWith("fleet-exclusive:")) out.add(l.resource.slice("fleet-exclusive:".length));
    return out;
  }

  // ---- deploy holds ----

  setHold(hold: Omit<DeployHold, "id">): DeployHold {
    if (!(hold.scope === "cluster" || hold.scope === "role:coordinator" || /^device:[A-Za-z0-9._-]+$/.test(hold.scope))) {
      throw new ClusterError("bad-scope", "Hold scope is cluster, device:<id> or role:coordinator.");
    }
    const h = { ...hold, id: randomUUID() };
    this.db.prepare("INSERT INTO holds (id, scope, source, reason, until) VALUES (?, ?, ?, ?, ?)").run(h.id, h.scope, h.source, h.reason, h.until);
    return h;
  }

  liftHold(id: string): void {
    this.db.prepare("DELETE FROM holds WHERE id = ?").run(id);
  }

  holds(now: number): DeployHold[] {
    // Only a read: it must also be right while nothing can change.
    return (this.db.prepare("SELECT * FROM holds WHERE until IS NULL OR until > ? ORDER BY scope, id").all(now) as Row[]).map((r) => ({
      id: String(r.id),
      scope: String(r.scope),
      source: String(r.source),
      reason: String(r.reason),
      until: r.until == null ? null : Number(r.until),
    }));
  }

  /** Holds that stop an upgrade or restart of this device. */
  holdsFor(deviceId: string, now: number): DeployHold[] {
    const isCoordinator = this.coordinatorId === deviceId;
    return this.holds(now).filter((h) => h.scope === "cluster" || h.scope === `device:${deviceId}` || (h.scope === "role:coordinator" && isCoordinator));
  }

  // ---- placement view ----

  placementView(): PlacementDevice[] {
    return this.devices().map((d) => {
      const probe = d.probe as { freeRamGB?: number; totalRamGB?: number; slotsFree?: number; slotsTotal?: number };
      return {
        id: d.id,
        tier: d.tier,
        state: d.state,
        roles: d.roles,
        capabilities: d.capabilities,
        signins: d.signins,
        freeRamGB: Number(probe.freeRamGB ?? 0),
        totalRamGB: Number(probe.totalRamGB ?? 0),
        slotsFree: Number(probe.slotsFree ?? 1) - this.runningJobs(d.id).length,
        slotsTotal: Number(probe.slotsTotal ?? 1),
      };
    });
  }

  // ---- sealed secret store ----

  /** Resolves a scope to recipient devices now. `allMembers` never includes a Linux member. */
  resolveScope(scope: SecretScope): DeviceRecord[] {
    const out = new Map<string, DeviceRecord>();
    for (const d of this.devices()) {
      if (d.state === "removed" || d.tier === "witness") continue; // A witness is given no secret, not even by name.
      if (scope.devices?.includes(d.id)) out.set(d.id, d);
      if (scope.allMembers && d.tier === "member") out.set(d.id, d);
      for (const role of scope.roles ?? []) {
        if (role === d.tier || d.roles.includes(role as Role) || d.capabilities.includes(role)) {
          if (d.tier === "linux-member" && role !== "linux-member") continue;
          out.set(d.id, d);
        }
      }
    }
    return [...out.values()].sort((a, b) => (a.id < b.id ? -1 : 1));
  }

  private secretEnvelopes(): SecretEnvelope[] {
    return (this.db.prepare("SELECT envelope FROM secrets ORDER BY name").all() as Row[]).map((r) => JSON.parse(String(r.envelope)));
  }

  envelope(name: string): SecretEnvelope | null {
    const r = this.db.prepare("SELECT envelope FROM secrets WHERE name = ?").get(name) as Row | undefined;
    return r ? JSON.parse(String(r.envelope)) : null;
  }

  /** Names, scopes and versions only; values are never listed. */
  secretList(): Array<{ name: string; version: number; scope: SecretScope; recipients: string[]; pending: string[] }> {
    return this.secretEnvelopes().map((e) => {
      const want = this.resolveScope(e.scope).map((d) => d.id);
      return { name: e.name, version: e.version, scope: e.scope, recipients: Object.keys(e.sealed).sort(), pending: want.filter((id) => !e.sealed[id]) };
    });
  }

  /** Writes a new signed version sealed to every device in scope. The writer must be a member in scope (or an owner). */
  putSecret(name: string, value: Uint8Array, scope: SecretScope, writer: { id: string; key: DeviceKeyPair }): SecretEnvelope {
    if (!/^[A-Za-z0-9._-]{1,128}$/.test(name)) throw new ClusterError("bad-name", "Secret names are letters, digits, dot, dash and underscore.");
    const w = this.requireLiveDevice(writer.id);
    if (w.publicKey !== writer.key.publicKey) throw new ClusterError("bad-writer", "Writer key does not match its record.", 403);
    const recipients = this.resolveScope(scope);
    if (!w.owner && !recipients.some((d) => d.id === w.id)) throw new ClusterError("out-of-scope", "Only an owner or a device in scope may write this secret.", 403);
    const previous = this.envelope(name);
    const version = (previous?.version ?? 0) + 1;
    const dataKey = randomKey();
    try {
      const { nonce, cipher } = secretboxEncrypt(value, dataKey);
      const sealed: Record<string, string> = {};
      for (const d of recipients) sealed[d.id] = sealTo(dataKey, d.publicKey);
      const env: Omit<SecretEnvelope, "signature"> = { name, version, scope, nonce, cipher, sealed, signerId: w.id };
      const signature = sign(this.envelopeText(env), writer.key.secretKey);
      const full = { ...env, signature };
      this.db.prepare("INSERT INTO secrets (name, envelope) VALUES (?, ?) ON CONFLICT(name) DO UPDATE SET envelope = excluded.envelope").run(name, JSON.stringify(full));
      return full;
    } finally {
      wipe(dataKey);
    }
  }

  envelopeText(e: Omit<SecretEnvelope, "signature">): string {
    return envelopeText(e);
  }

  /**
   * Opens a secret on `reader`. Refuses a version older than one this device has seen,
   * an envelope whose signature fails or whose signer is no longer a member, and any
   * device outside the scope (it holds no sealed copy of the data key).
   */
  openSecret(name: string, reader: { id: string; key: DeviceKeyPair }, envelope?: SecretEnvelope): Uint8Array {
    const env = envelope ?? this.envelope(name);
    if (!env) throw new ClusterError("no-secret", `No secret named ${name}.`, 404);
    const seen = this.db.prepare("SELECT version FROM seen_versions WHERE device_id = ? AND name = ?").get(reader.id, name) as Row | undefined;
    const signer = this.device(env.signerId);
    const signerKey = !signer || signer.state === "removed" || this.isKeyRevoked(signer.publicKey) ? null : signer.publicKey;
    const plain = openEnvelope(env, reader, signerKey, seen ? Number(seen.version) : 0);
    this.db.prepare("INSERT INTO seen_versions (device_id, name, version) VALUES (?, ?, ?) ON CONFLICT(device_id, name) DO UPDATE SET version = MAX(version, excluded.version)").run(reader.id, name, env.version);
    return plain;
  }

  /** Re-seals every secret in scope for a device that just joined, using a reader that can open them. */
  resealFor(newDeviceId: string, reader: { id: string; key: DeviceKeyPair }): { sealed: string[]; pending: string[] } {
    const sealedNames: string[] = [];
    const pending: string[] = [];
    for (const env of this.secretEnvelopes()) {
      if (!this.resolveScope(env.scope).some((d) => d.id === newDeviceId) || env.sealed[newDeviceId]) continue;
      try {
        const value = this.openSecret(env.name, reader);
        this.putSecret(env.name, value, env.scope, reader);
        wipe(value);
        sealedNames.push(env.name);
      } catch {
        pending.push(env.name);
      }
    }
    return { sealed: sealedNames, pending };
  }

  // ---- audit chain ----

  appendAudit(entry: { secret: string; version: number; job: string; at: number }, device: { id: string; key: DeviceKeyPair }): AuditEntry {
    const last = this.db.prepare("SELECT seq, hash FROM audit ORDER BY seq DESC LIMIT 1").get() as Row | undefined;
    const seq = last ? Number(last.seq) + 1 : 1;
    const prev = last ? String(last.hash) : "genesis";
    const body = { seq, prev, secret: entry.secret, version: entry.version, device: device.id, job: entry.job, at: entry.at };
    const text = auditText(body);
    const full: AuditEntry = { ...body, hash: hashHex(text), signature: sign(text, device.key.secretKey) };
    this.db.prepare("INSERT INTO audit (seq, prev, secret, version, device, job, at, hash, signature) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)").run(full.seq, full.prev, full.secret, full.version, full.device, full.job, full.at, full.hash, full.signature);
    return full;
  }

  auditEntries(): AuditEntry[] {
    return (this.db.prepare("SELECT * FROM audit ORDER BY seq").all() as Row[]).map((r) => ({
      seq: Number(r.seq),
      prev: String(r.prev),
      secret: String(r.secret),
      version: Number(r.version),
      device: String(r.device),
      job: String(r.job),
      at: Number(r.at),
      hash: String(r.hash),
      signature: String(r.signature),
    }));
  }

  /** Returns the first entry that breaks the chain, or null when intact. */
  verifyAudit(): { seq: number; reason: string } | null {
    let prev = "genesis";
    let expectedSeq = 1;
    for (const e of this.auditEntries()) {
      if (e.seq !== expectedSeq) return { seq: e.seq, reason: "missing entry" };
      if (e.prev !== prev) return { seq: e.seq, reason: "chain broken" };
      const text = auditText(e);
      if (hashHex(text) !== e.hash) return { seq: e.seq, reason: "entry edited" };
      const d = this.device(e.device);
      if (!d || !verify(text, e.signature, d.publicKey)) return { seq: e.seq, reason: "bad signature" };
      prev = e.hash;
      expectedSeq += 1;
    }
    return null;
  }

  // ---- cluster settings with revision checks and signed config ----

  clusterSettings(): Record<string, string> {
    const out: Record<string, string> = {};
    for (const r of this.db.prepare("SELECT key, value FROM settings ORDER BY key").all() as Row[]) out[String(r.key)] = String(r.value);
    return out;
  }

  /**
   * Writes a cluster setting. A stale base revision gets 409 (no last-writer-wins).
   * A signed setting needs an owner device's signature over (key, value, new revision).
   */
  setClusterSetting(key: string, value: string, baseRevision: number, signed?: { signerId: string; signature: string }): number {
    if (baseRevision !== this.settingsRevision) throw new ClusterError("stale-revision", "Settings changed since this screen loaded. Reload and try again.", 409);
    const next = this.settingsRevision + 1;
    if (isSignedSetting(key)) {
      if (!signed) throw new ClusterError("unsigned", `${key} can make code run; changing it needs an owner device's approval.`, 403);
      const signerKey = this.approverKey(signed.signerId);
      if (!signerKey || !verify(settingText(key, value, next, signed.signerId), signed.signature, signerKey)) {
        throw new ClusterError("unsigned", `${key} was not signed by a current owner device.`, 403);
      }
    }
    this.db.prepare("INSERT INTO settings (key, value, signer, signature, revision) VALUES (?, ?, ?, ?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value, signer = excluded.signer, signature = excluded.signature, revision = excluded.revision").run(key, value, signed?.signerId ?? null, signed?.signature ?? null, next);
    this.setMeta("settings_revision", next);
    return next;
  }

  settingRows(since = 0): SettingRow[] {
    return (this.db.prepare("SELECT * FROM settings WHERE revision > ? ORDER BY revision").all(since) as Row[]).map((r) => ({
      key: String(r.key),
      value: String(r.value),
      revision: Number(r.revision),
      ...(r.signer == null ? {} : { signerId: String(r.signer), signature: String(r.signature) }),
    }));
  }

  /** Content of a signed bundle. The signed setting carries only its digest. */
  putBlob(body: string): string {
    const hash = hashHex(body);
    this.db.prepare("INSERT OR IGNORE INTO blobs (hash, body) VALUES (?, ?)").run(hash, body);
    return hash;
  }

  blob(hash: string): string | null {
    const r = this.db.prepare("SELECT body FROM blobs WHERE hash = ?").get(hash) as Row | undefined;
    return r ? String(r.body) : null;
  }

  /** Drops bundles no setting names any more, except the ones offered for signing now. */
  pruneBlobs(keep: string[]): void {
    const used = new Set([...keep, ...Object.values(this.clusterSettings())]);
    for (const r of this.db.prepare("SELECT hash FROM blobs").all() as Row[]) if (!used.has(String(r.hash))) this.db.prepare("DELETE FROM blobs WHERE hash = ?").run(String(r.hash));
  }

  // ---- approvers: paired clients that may sign with their own biometric key ----

  requestApprover(input: { id: string; name: string; publicKey: string }, now: number, attested = false): ApproverRequest {
    if (!/^client:[A-Za-z0-9-]{8,64}$/.test(input.id)) throw new ClusterError("bad-id", "Malformed client ID.");
    if (b64.dec(input.publicKey).length !== 65) throw new ClusterError("bad-key", "Malformed approval key.");
    if (this.isKeyRevoked(input.publicKey)) throw new ClusterError("revoked-key", "This approval key was revoked.", 403);
    if (this.approver(input.id)?.publicKey === input.publicKey) throw new ClusterError("exists", "This device can already approve.", 409);
    // The ID is on the Devices page, so an unverified request can't take a real phone's place.
    const waiting = attested ? undefined : this.approverRequests(now).find((r) => r.id === input.id && r.attested);
    if (waiting) {
      if (waiting.publicKey !== input.publicKey) throw new ClusterError("exists", "That device is already waiting to approve.", 409);
      return waiting;
    }
    this.db.prepare("DELETE FROM approver_requests WHERE expires_at <= ? OR id = ?").run(now, input.id);
    const n = this.db.prepare("SELECT COUNT(*) AS n FROM approver_requests").get() as Row;
    // Anyone with the token can fill the list, so an unverified one makes room for a real phone.
    if (Number(n.n) >= 5 && !(attested && this.db.prepare("DELETE FROM approver_requests WHERE id = (SELECT id FROM approver_requests WHERE attested = 0 ORDER BY expires_at LIMIT 1)").run().changes)) {
      throw new ClusterError("rate-limited", "Too many devices are waiting. Try again in a few minutes.", 429);
    }
    const request: ApproverRequest = { id: input.id, name: plainName(input.name) || "Device", publicKey: input.publicKey, nonce: randomUUID(), expiresAt: now + APPROVER_REQUEST_TTL_MS, attested };
    this.db.prepare("INSERT INTO approver_requests (id, name, public_key, nonce, expires_at, attested) VALUES (?, ?, ?, ?, ?, ?)").run(request.id, request.name, request.publicKey, request.nonce, request.expiresAt, attested ? 1 : 0);
    return request;
  }

  /** Whether any client could ever approve here. It never goes back: stopping a phone doesn't make the next one the first. */
  get hadApprover(): boolean {
    return this.meta("had_approver") === "1" || this.approvers().length > 0 || !!this.db.prepare("SELECT 1 FROM revoked_keys WHERE device_id LIKE 'client:%'").get();
  }

  /** An attested phone's request. The first one ever, while the coordinator is alone, may approve at once, with the
   *  coordinator's own signature; any other waits for the owner. Checked and set in one transaction. */
  enrollAttested(input: { id: string; name: string; publicKey: string }, now: number, sign: (text: string) => string): { request: ApproverRequest; approves: boolean } {
    return this.db.transaction(() => {
      const me = this.coordinatorId;
      const approves = !!me && !this.hadApprover && this.devices().length === 1;
      const request = this.requestApprover(input, now, true);
      if (approves) this.addApprover(request.id, { signerId: me, signature: sign(approverText({ ...request, signerId: me })) }, now);
      return { request, approves };
    });
  }

  approverRequests(now: number): ApproverRequest[] {
    return (this.db.prepare("SELECT * FROM approver_requests WHERE expires_at > ? ORDER BY expires_at").all(now) as Row[]).map((r) => ({
      id: String(r.id),
      name: String(r.name),
      publicKey: String(r.public_key),
      nonce: String(r.nonce),
      expiresAt: Number(r.expires_at),
      attested: Number(r.attested) === 1,
    }));
  }

  dropApproverRequest(id: string): void {
    this.db.prepare("DELETE FROM approver_requests WHERE id = ?").run(id);
  }

  /** Enrolls a waiting client. Only a current owner device's signature over its exact key counts. */
  addApprover(id: string, signed: { signerId: string; signature: string }, now: number): Approver {
    const r = this.approverRequests(now).find((x) => x.id === id);
    if (!r) throw new ClusterError("no-request", "That device is no longer waiting. Ask again on it.", 404);
    const signerKey = signed.signerId.startsWith(CLIENT_PREFIX) ? null : this.approverKey(signed.signerId);
    if (!signerKey) throw new ClusterError("bad-approver", "Only an owner device can let another device approve.", 403);
    if (!verify(approverText({ ...r, signerId: signed.signerId }), signed.signature, signerKey)) throw new ClusterError("bad-signature", "The signature does not verify.", 403);
    this.db
      .prepare("INSERT OR REPLACE INTO approvers (id, name, public_key, nonce, signer, signature, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)")
      .run(r.id, r.name, r.publicKey, r.nonce, signed.signerId, signed.signature, now);
    this.setMeta("had_approver", 1);
    this.dropApproverRequest(id);
    return this.approver(id)!;
  }

  approver(id: string): Approver | null {
    return this.approvers().find((a) => a.id === id) ?? null;
  }

  approvers(): Approver[] {
    return (this.db.prepare("SELECT * FROM approvers ORDER BY created_at, id").all() as Row[]).map((r) => ({
      id: String(r.id),
      name: String(r.name),
      publicKey: String(r.public_key),
      nonce: String(r.nonce),
      signerId: String(r.signer),
      signature: String(r.signature),
    }));
  }

  /** Revoking raises the epoch and refuses the key for good. */
  revokeApprover(id: string, signed: { signerId: string; signature: string }, now: number): void {
    const a = this.approver(id);
    if (!a) throw new ClusterError("no-approver", "No such device.", 404);
    const signerKey = this.approverKey(signed.signerId);
    if (!signerKey || !verify(approverRevokeText(id, a.publicKey, this.epoch, signed.signerId), signed.signature, signerKey)) {
      throw new ClusterError("bad-signature", "The signature does not verify.", 403);
    }
    const epoch = this.bumpEpoch();
    this.db.prepare("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)").run(a.publicKey, id, epoch, now);
    this.db.prepare("DELETE FROM approvers WHERE id = ?").run(id);
  }

  // ---- a member's own settings, reported in its heartbeat ----

  saveDeviceSettings(deviceId: string, manifest: string, revision: string, now: number): void {
    this.db.prepare("INSERT OR REPLACE INTO device_settings (device_id, manifest, revision, at) VALUES (?, ?, ?, ?)").run(deviceId, manifest, revision, now);
  }

  deviceSettings(deviceId: string): { manifest: string; revision: string; at: number } | null {
    const r = this.db.prepare("SELECT * FROM device_settings WHERE device_id = ?").get(deviceId) as Row | undefined;
    return r ? { manifest: String(r.manifest), revision: String(r.revision), at: Number(r.at) } : null;
  }

  /** A change for a member, delivered in its next heartbeat reply. Expires unread: writes are never kept for later. */
  queueCommand(deviceId: string, body: string, now: number, ttlMs = 10_000): string {
    this.requireLiveDevice(deviceId);
    const id = randomUUID();
    this.db.prepare("DELETE FROM device_commands WHERE expires_at <= ?").run(now - 60_000);
    this.db.prepare("INSERT INTO device_commands (id, device_id, body, expires_at) VALUES (?, ?, ?, ?)").run(id, deviceId, body, now + ttlMs);
    return id;
  }

  pendingCommands(deviceId: string, now: number): Array<{ id: string; body: string }> {
    return (this.db.prepare("SELECT id, body FROM device_commands WHERE device_id = ? AND result IS NULL AND expires_at > ? ORDER BY expires_at").all(deviceId, now) as Row[]).map((r) => ({ id: String(r.id), body: String(r.body) }));
  }

  answerCommand(deviceId: string, id: string, result: string): void {
    this.db.prepare("UPDATE device_commands SET result = ? WHERE id = ? AND device_id = ? AND result IS NULL").run(result, id, deviceId);
  }

  commandResult(id: string): string | null {
    const r = this.db.prepare("SELECT result FROM device_commands WHERE id = ?").get(id) as Row | undefined;
    return r?.result == null ? null : String(r.result);
  }

  cancelCommand(id: string): void {
    this.db.prepare("DELETE FROM device_commands WHERE id = ?").run(id);
  }

  // ---- probes on request, attached workers ----

  requestProbe(deviceId: string): void {
    this.requireLiveDevice(deviceId);
    this.setMeta(`probe:${deviceId}`, "1");
  }

  takeProbeRequest(deviceId: string): boolean {
    const asked = this.meta(`probe:${deviceId}`) === "1";
    if (asked) this.setMeta(`probe:${deviceId}`, "0");
    return asked;
  }

  saveAttachedWorkers(entries: Array<{ id: string }>, source: string): void {
    this.db.exec("DELETE FROM attached_workers");
    for (const e of entries) this.db.prepare("INSERT INTO attached_workers (id, entry, source) VALUES (?, ?, ?)").run(e.id, JSON.stringify(e), source);
  }

  attachedWorkers(): Array<Record<string, unknown>> {
    return (this.db.prepare("SELECT entry FROM attached_workers ORDER BY id").all() as Row[]).map((r) => JSON.parse(String(r.entry)));
  }

  /** Destructive: the current holder is fenced off, because the next grant has a newer generation. */
  breakLease(resource: string): void {
    this.db.prepare("DELETE FROM leases WHERE resource = ?").run(resource);
  }

  /** A member re-checks every signed setting it receives before applying it. */
  verifySignedSettings(rows: Array<{ key: string; value: string; revision: number; signerId?: string; signature?: string }>): string[] {
    const refused: string[] = [];
    for (const row of rows) {
      if (!isSignedSetting(row.key)) continue;
      const signerKey = row.signerId ? this.approverKey(row.signerId) : null;
      if (!signerKey || !row.signature || !verify(settingText(row.key, row.value, row.revision, row.signerId!), row.signature, signerKey)) refused.push(row.key);
    }
    return refused;
  }
}

export function joinedRoles(roles: Role[]): string {
  return sortedList(roles);
}

/** Device-supplied text: one line, no control characters, at most 64 characters. */
export function plainName(text: string): string {
  // eslint-disable-next-line no-control-regex
  return text.replace(/[\u0000-\u001f\u007f\u2028\u2029\u202a-\u202e\u2066-\u2069]+/g, " ").trim().slice(0, 64);
}
