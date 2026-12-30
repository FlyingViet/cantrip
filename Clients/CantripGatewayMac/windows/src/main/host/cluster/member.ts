// The member side of the protocol: device key, join, heartbeat, revocation cache,
// scoped secret delivery and the local health endpoint. Used by the standalone
// Linux member (`cantrip-member`, the seed of the phase 3 `cantrip-witness`).
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { hostname } from "node:os";
import { join } from "node:path";
import { cryptoReady, hashHex, randomNonceText, sign, type DeviceKeyPair } from "./crypto";
import { fileKeyStore, loadOrCreate, type DeviceKeyStore } from "./keyStore";
import { openEnvelope, type SecretEnvelope } from "./secrets";
import { CLUSTER_PROTOCOL_VERSION, requestAuthText, type DeviceTier, type Role } from "./protocol";
import { probeLocal, type ProbeReport } from "./probe";
import type { ClientHost, ClusterClient } from "./clients";
import { askLeader, readCandidates, type Candidate } from "./leader";
import { writePrivate } from "./privateFile";
export { writePrivate };

export interface Membership {
  address: string;
  clusterId: string;
  deviceId: string;
  roles: Role[];
  tier: DeviceTier;
  epoch: number;
  revoked: string[];
  members: Array<{ id: string; publicKey: string; state: string }>;
  state: string;
  secrets: Array<{ name: string; version: number }>;
  seen: Record<string, number>;
  lastHeartbeat: number;
  /** Full members only: who coordinates, with its key pinned at the join (hostMember.ts). */
  cluster?: { name: string; coordinatorId: string; coordinatorName: string; coordinatorKey: string };
  /** The Linux member's own, pinned at the join or with its first answer. */
  leader?: { id: string; name: string; key: string };
  // For the day the coordinator is lost. All absent in older files.
  /** How often the cluster had changed its coordinator by the one this device follows. */
  coordinatorEpoch?: number;
  /** Who else may coordinate, and where to ask them. */
  candidates?: Candidate[];
  /** Keys of the coordinators this device followed before, by ID: their grants lead to the next one. */
  followed?: Record<string, string>;
  /** Full members only: the paired clients with a key of their own, removed ones too, and where clients find each member. */
  clients?: ClusterClient[];
  hosts?: ClientHost[];
}

const leaderOf = (m: Membership) => (m.cluster ? { id: m.cluster.coordinatorId, name: m.cluster.coordinatorName, key: m.cluster.coordinatorKey } : m.leader);

export type Fetch = (url: string, init: { method: string; headers: Record<string, string>; body?: string; timeoutMs?: number; signal?: AbortSignal }) => Promise<{ status: number; json(): Promise<unknown> }>;

export const defaultFetch: Fetch = async (url, { timeoutMs, signal, ...init }) => {
  const timeout = AbortSignal.timeout(timeoutMs ?? 10_000);
  const res = await fetch(url, { ...init, signal: signal ? AbortSignal.any([timeout, signal]) : timeout });
  return { status: res.status, json: () => res.json() };
};

export class MemberAgent {
  readonly keyPath: string;
  readonly membershipPath: string;
  private key: DeviceKeyPair | null = null;
  private erasures = 0;
  /** Heartbeats without an answer, and since when. */
  private misses = 0;
  private lostAt = 0;
  log?: (line: string) => void;
  private server: Server | null = null;
  lastProbe: ProbeReport | null = null;
  /** Whether the main device copies Home here, with its last answer; undefined when it doesn't know how. */
  homeCopy: boolean | undefined;
  protected readonly keys: DeviceKeyStore;

  constructor(
    readonly stateDir: string,
    readonly tier: DeviceTier = "linux-member",
    protected readonly http: Fetch = defaultFetch,
    protected readonly clock: () => number = Date.now,
    readonly diskPath = stateDir,
    keys?: DeviceKeyStore,
  ) {
    // A full member's folder appears with its first join, so a single device has none.
    if (tier === "linux-member") mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    this.keyPath = join(stateDir, "device-key.json");
    this.membershipPath = join(stateDir, "membership.json");
    this.keys = keys ?? fileKeyStore(this.keyPath);
  }

  async deviceKey(): Promise<DeviceKeyPair> {
    await cryptoReady();
    this.key ??= loadOrCreate(this.keys);
    return this.key;
  }

  membership(): Membership | null {
    if (!existsSync(this.membershipPath)) return null;
    try {
      return JSON.parse(readFileSync(this.membershipPath, "utf8")) as Membership;
    } catch {
      return null;
    }
  }

  protected save(m: Membership): void {
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    writePrivate(this.membershipPath, JSON.stringify(m));
  }

  protected forgetKey(): void {
    this.key = null;
  }

  protected removeFile(path: string): void {
    rmSync(path, { force: true });
  }

  /** Asks later whether this device is still in the cluster `m` names and hasn't left since now: what a
   *  heartbeat brings back must not save an erased membership again. `cantrip cluster leave` erases the file
   *  from its own process. */
  protected staying(m: Membership): () => boolean {
    const mark = this.erasures;
    return () => {
      const now = this.erasures === mark ? this.membership() : null;
      return now?.clusterId === m.clusterId && now.deviceId === m.deviceId && now.cluster?.coordinatorKey === m.cluster?.coordinatorKey;
    };
  }

  /** After removal: erase the key, the membership and every cached value (design 10.5 step 3). */
  eraseClusterMaterial(): void {
    this.erasures += 1;
    for (const p of [this.membershipPath, join(this.stateDir, "pending-join.json")]) rmSync(p, { force: true });
    this.key = null;
    this.keys.delete();
  }

  protected async signedHeaders(deviceId: string, method: string, path: string, body: string): Promise<Record<string, string>> {
    const key = await this.deviceKey();
    const ts = this.clock();
    const nonce = randomNonceText();
    const text = requestAuthText(deviceId, method, path, ts, nonce, hashHex(body));
    return {
      "content-type": "application/json",
      "x-cantrip-device": deviceId,
      "x-cantrip-ts": String(ts),
      "x-cantrip-nonce": nonce,
      "x-cantrip-signature": sign(text, key.secretKey),
    };
  }

  /** A signed request to the main device. */
  async ask(method: string, path: string, body: unknown, timeoutMs: number): Promise<{ status: number; json: Record<string, unknown> }> {
    const m = this.membership();
    if (!m) return { status: 0, json: {} };
    const text = body === undefined ? "" : JSON.stringify(body);
    const res = await this.http(`${trimSlash(m.address)}${path}`, { method, headers: await this.signedHeaders(m.deviceId, method, path, text), ...(text ? { body: text } : {}), timeoutMs });
    return { status: res.status, json: ((await res.json()) ?? {}) as Record<string, unknown> };
  }

  /** Sends a join request. Returns the request ID and, off the tailnet, the code to read to the owner. */
  async requestJoin(address: string, opts: { deviceId?: string; name?: string; roles?: Role[]; protocol?: number } = {}): Promise<{ requestId: string; code: string | null; deviceId: string }> {
    const key = await this.deviceKey();
    const deviceId = opts.deviceId ?? sanitizeId(hostname());
    const roles: Role[] = opts.roles ?? (this.tier === "linux-member" ? ["executor"] : ["runner", "executor", "service", "storage"]);
    const body = JSON.stringify({ deviceId, name: opts.name ?? deviceId, publicKey: key.publicKey, tier: this.tier, roles, nonce: randomUUID(), protocol: opts.protocol ?? CLUSTER_PROTOCOL_VERSION });
    const res = await this.http(`${trimSlash(address)}/cluster/v1/join`, { method: "POST", headers: { "content-type": "application/json" }, body });
    const json = (await res.json()) as { requestId?: string; code?: string | null; error?: string };
    if (res.status !== 202 || !json.requestId) throw new Error(json.error ?? `join failed (${res.status})`);
    mkdirSync(this.stateDir, { recursive: true, mode: 0o700 });
    writePrivate(join(this.stateDir, "pending-join.json"), JSON.stringify({ address, requestId: json.requestId, deviceId, roles }));
    return { requestId: json.requestId, code: json.code ?? null, deviceId };
  }

  /** Polls a pending join; on admission writes the membership. */
  async pollJoin(adopted = false): Promise<"pending" | "admitted" | "refused" | "expired"> {
    const pendingPath = join(this.stateDir, "pending-join.json");
    if (!existsSync(pendingPath)) return this.membership() ? "admitted" : "expired";
    const pending = JSON.parse(readFileSync(pendingPath, "utf8")) as { address: string; requestId: string; deviceId: string; coordinatorKey?: string };
    const res = await this.http(`${trimSlash(pending.address)}/cluster/v1/join/${pending.requestId}`, { method: "GET", headers: {} });
    const json = (await res.json()) as { state?: string; device?: { roles: Role[]; tier: DeviceTier } | null; clusterId?: string; epoch?: number; clusterName?: string; coordinator?: string; coordinatorName?: string; coordinatorKey?: string };
    // Right after an adoption the main device may not have written the request yet, and only the key that
    // proved the code may admit this device (hostMember.ts).
    const state = (json.state ?? (adopted ? "pending" : "expired")) as "pending" | "admitted" | "refused" | "expired";
    if (state === "admitted" && json.device && json.clusterId && (!pending.coordinatorKey || pending.coordinatorKey === json.coordinatorKey)) {
      this.save({
        address: pending.address,
        clusterId: json.clusterId,
        deviceId: pending.deviceId,
        roles: json.device.roles,
        tier: json.device.tier,
        epoch: json.epoch ?? 0,
        revoked: [],
        members: [],
        state: "ready",
        secrets: [],
        seen: {},
        lastHeartbeat: 0,
        ...(this.tier === "member" ? { cluster: { name: json.clusterName ?? "Cantrip", coordinatorId: json.coordinator ?? "", coordinatorName: json.coordinatorName ?? json.coordinator ?? "", coordinatorKey: json.coordinatorKey ?? "" } }
          : json.coordinator && json.coordinatorKey ? { leader: { id: json.coordinator, name: json.coordinatorName ?? json.coordinator, key: json.coordinatorKey } } : {}),
      });
      rmSync(pendingPath, { force: true });
    } else if (state !== "pending") {
      rmSync(pendingPath, { force: true });
    }
    return state;
  }

  /** One heartbeat: sends the probe, learns the epoch, revocations, holds and its scoped secret names. */
  async heartbeat(withProbe = true): Promise<"ok" | "removed" | "unreachable" | "not-member"> {
    return this.orNext(await this.report(withProbe), () => this.report(true));
  }

  /** The coordinator didn't answer twice in a row. */
  get isLost(): boolean {
    return this.misses >= 2;
  }

  /** An outcome, or when the coordinator is gone and another one is found, that one's. */
  protected async orNext<T extends string>(outcome: T, again: () => Promise<T>): Promise<T> {
    if (outcome === "ok") this.misses = this.lostAt = 0;
    return outcome === "unreachable" && (await this.followNext()) ? again() : outcome;
  }

  /** The coordinator didn't answer. After a few tries this device asks the others that may coordinate, and follows one that proves it does. */
  private async followNext(): Promise<boolean> {
    this.misses += 1;
    this.lostAt ||= this.clock();
    const m = this.membership(), last = m && leaderOf(m);
    if ((this.misses < 3 && this.clock() - this.lostAt <= 6_000) || !m || !last?.key) return false;
    const stays = this.staying(m);
    const trusted = { ...m.followed, [last.id]: last.key };
    for (const c of m.candidates ?? []) {
      if (c.id === m.deviceId || c.id === last.id) continue;
      const claim = await askLeader(this.http, c.address, { clusterId: m.clusterId, rank: { epoch: m.coordinatorEpoch ?? 1, holder: last.id }, trusted, revoked: m.revoked }, this.log);
      if (!stays()) return false;
      if (claim?.holder !== c.id || claim.publicKey !== c.key) continue;
      const next: Membership = {
        ...m,
        address: c.address,
        coordinatorEpoch: claim.epoch,
        followed: trusted,
        candidates: [...(m.candidates ?? []).filter((x) => x.id !== c.id), { ...last, address: m.address }],
        ...(m.cluster ? { cluster: { ...m.cluster, coordinatorId: claim.holder, coordinatorName: claim.name, coordinatorKey: claim.publicKey } } : { leader: { id: claim.holder, name: claim.name, key: claim.publicKey } }),
      };
      this.save(next);
      this.misses = this.lostAt = 0;
      this.log?.(`cluster-leader: ${last.id} is gone; following ${claim.holder}, epoch ${claim.epoch}`);
      this.followed();
      return true;
    }
    return false;
  }

  /** Another device coordinates from now on. */
  protected followed(): void {}

  /** What a heartbeat's answer says about the next coordinator. Removals only add up, so a coordinator that missed one can't undo it here. */
  protected succession(m: Membership, json: Record<string, unknown>): Partial<Membership> {
    if (!Array.isArray(json.successors)) return {};
    const revoked = Array.isArray(json.revoked) ? (json.revoked as unknown[]).filter((x): x is string => typeof x === "string") : [];
    const lead = m.cluster || m.leader ? null : ((json.members as Membership["members"]) ?? []).find((x) => x.id === json.coordinator);
    return {
      coordinatorEpoch: Number.isInteger(json.coordinatorEpoch) ? (json.coordinatorEpoch as number) : m.coordinatorEpoch,
      candidates: readCandidates(json.successors),
      revoked: [...new Set([...m.revoked, ...revoked])].sort(),
      ...(lead ? { leader: { id: lead.id, name: lead.id, key: lead.publicKey } } : {}),
    };
  }

  private async report(withProbe: boolean): Promise<"ok" | "removed" | "unreachable" | "not-member"> {
    const m = this.membership();
    if (!m) return "not-member";
    const stays = this.staying(m);
    if (withProbe || !this.lastProbe) this.lastProbe = await probeLocal({ tier: this.tier, diskPath: this.diskPath });
    const path = "/cluster/v1/heartbeat";
    const body = JSON.stringify({ probe: this.lastProbe });
    if (!stays()) return "not-member"; // Signing would make a new key.
    let res: { status: number; json(): Promise<unknown> };
    let json: Partial<Membership> & { code?: string; home?: boolean };
    try {
      res = await this.http(`${trimSlash(m.address)}${path}`, { method: "POST", headers: await this.signedHeaders(m.deviceId, "POST", path, body), body });
      // Empty or cut off while the coordinator restarts: no answer, so the next heartbeat asks again.
      json = ((await res.json()) ?? {}) as typeof json;
    } catch {
      return stays() ? "unreachable" : "not-member";
    }
    if (!stays()) return "not-member";
    if (res.status === 401 && json.code === "revoked") {
      this.eraseClusterMaterial();
      return "removed";
    }
    if (res.status !== 200) return "unreachable";
    const next: Membership = {
      ...m,
      epoch: json.epoch ?? m.epoch,
      revoked: json.revoked ?? m.revoked,
      members: json.members ?? m.members,
      roles: json.roles ?? m.roles,
      state: json.state ?? m.state,
      secrets: json.secrets ?? [],
      ...this.succession(m, json as Record<string, unknown>),
      lastHeartbeat: this.clock(),
    };
    this.save(next);
    this.homeCopy = typeof json.home === "boolean" ? json.home : undefined;
    if (next.state === "draining") {
      // Phase 1 members run no long jobs; report drained at once.
      const p = "/cluster/v1/drained";
      await this.http(`${trimSlash(m.address)}${p}`, { method: "POST", headers: await this.signedHeaders(m.deviceId, "POST", p, "{}"), body: "{}" }).catch(() => undefined);
    }
    return "ok";
  }

  /** A member refuses any peer whose key it has learned is revoked. */
  acceptsPeer(publicKey: string): boolean {
    const m = this.membership();
    if (!m) return false;
    if (m.revoked.includes(publicKey)) return false;
    return m.members.some((x) => x.publicKey === publicKey && x.state !== "removed");
  }

  /** Fetches and opens a secret scoped to this device. The coordinator only hands out envelopes sealed to it. */
  async openSecret(name: string): Promise<Uint8Array> {
    const m = this.membership();
    if (!m) throw new Error("not a member");
    const stays = this.staying(m);
    const path = `/cluster/v1/secret/${encodeURIComponent(name)}`;
    const res = await this.http(`${trimSlash(m.address)}${path}`, { method: "GET", headers: await this.signedHeaders(m.deviceId, "GET", path, "") });
    const json = (await res.json()) as { envelope?: SecretEnvelope; error?: string };
    if (!stays()) throw new Error("not a member");
    if (res.status !== 200 || !json.envelope) throw new Error(json.error ?? `secret unavailable (${res.status})`);
    const env = json.envelope;
    const signer = m.members.find((x) => x.id === env.signerId && x.state !== "removed" && !m.revoked.includes(x.publicKey));
    const plain = openEnvelope(env, { id: m.deviceId, key: await this.deviceKey() }, signer?.publicKey ?? null, m.seen[name] ?? 0);
    m.seen[name] = Math.max(m.seen[name] ?? 0, env.version);
    this.save(m);
    return plain;
  }

  healthBody(): Record<string, unknown> {
    const m = this.membership();
    return {
      status: "ok",
      host: "cantrip-member",
      tier: this.tier,
      protocol: CLUSTER_PROTOCOL_VERSION,
      clusterId: m?.clusterId ?? null,
      memberRevision: m?.epoch ?? null,
      leader: m ? new URL(m.address).host : null,
      state: m?.state ?? "not-joined",
      roles: m?.roles ?? [],
      // Names only: which secrets are scoped to this member. Values never leave the job they are delivered to.
      secretNames: (m?.secrets ?? []).map((s) => s.name),
    };
  }

  listen(port: number, host = "0.0.0.0"): Promise<number> {
    return new Promise((resolve) => {
      this.server = createServer((req, res) => {
        if (req.method === "GET" && (req.url === "/health" || req.url === "/")) {
          res.writeHead(200, { "content-type": "application/json" });
          res.end(JSON.stringify(this.healthBody()));
          return;
        }
        res.writeHead(404, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: "not found" }));
      });
      this.server.listen(port, host, () => {
        const addr = this.server!.address();
        resolve(typeof addr === "object" && addr ? addr.port : port);
      });
    });
  }

  close(): void {
    this.server?.close();
    this.server = null;
  }
}

export function sanitizeId(text: string): string {
  return text.toLowerCase().replace(/[^a-z0-9._-]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 64) || "device";
}

function trimSlash(s: string): string {
  return s.replace(/\/+$/, "");
}
