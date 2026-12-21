// The member side of the protocol: device key, join, heartbeat, revocation cache,
// scoped secret delivery and the local health endpoint. Used by the standalone
// Linux member (`cantrip-member`, the seed of the phase 3 `cantrip-witness`).
import { randomUUID } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import { hostname } from "node:os";
import { join } from "node:path";
import { cryptoReady, generateDeviceKey, hashHex, randomNonceText, sign, type DeviceKeyPair } from "./crypto";
import { openEnvelope, type SecretEnvelope } from "./secrets";
import { CLUSTER_PROTOCOL_VERSION, requestAuthText, type DeviceTier, type Role } from "./protocol";
import { probeLocal, type ProbeReport } from "./probe";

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
}

export type Fetch = (url: string, init: { method: string; headers: Record<string, string>; body?: string }) => Promise<{ status: number; json(): Promise<unknown> }>;

const defaultFetch: Fetch = async (url, init) => {
  const res = await fetch(url, { ...init, signal: AbortSignal.timeout(10_000) });
  return { status: res.status, json: () => res.json() };
};

function writePrivate(path: string, text: string): void {
  const tmp = `${path}.${process.pid}.tmp`;
  writeFileSync(tmp, text, { mode: 0o600 });
  try {
    chmodSync(tmp, 0o600);
  } catch {
    /* Windows */
  }
  renameSync(tmp, path);
}

export class MemberAgent {
  readonly keyPath: string;
  readonly membershipPath: string;
  private key: DeviceKeyPair | null = null;
  private server: Server | null = null;
  lastProbe: ProbeReport | null = null;

  constructor(
    readonly stateDir: string,
    readonly tier: DeviceTier = "linux-member",
    private readonly http: Fetch = defaultFetch,
    private readonly clock: () => number = Date.now,
    readonly diskPath = stateDir,
  ) {
    mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    this.keyPath = join(stateDir, "device-key.json");
    this.membershipPath = join(stateDir, "membership.json");
  }

  async deviceKey(): Promise<DeviceKeyPair> {
    await cryptoReady();
    if (this.key) return this.key;
    if (existsSync(this.keyPath)) {
      this.key = JSON.parse(readFileSync(this.keyPath, "utf8")) as DeviceKeyPair;
    } else {
      this.key = generateDeviceKey();
      writePrivate(this.keyPath, JSON.stringify(this.key));
    }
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

  private save(m: Membership): void {
    writePrivate(this.membershipPath, JSON.stringify(m));
  }

  /** After removal: erase the key, the membership and every cached value (design 10.5 step 3). */
  eraseClusterMaterial(): void {
    for (const p of [this.keyPath, this.membershipPath]) rmSync(p, { force: true });
    this.key = null;
  }

  private async signedHeaders(deviceId: string, method: string, path: string, body: string): Promise<Record<string, string>> {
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

  /** Sends a join request. Returns the request ID and, off the tailnet, the code to read to the owner. */
  async requestJoin(address: string, opts: { deviceId?: string; name?: string; roles?: Role[]; protocol?: number } = {}): Promise<{ requestId: string; code: string | null; deviceId: string }> {
    const key = await this.deviceKey();
    const deviceId = opts.deviceId ?? sanitizeId(hostname());
    const roles: Role[] = opts.roles ?? (this.tier === "linux-member" ? ["executor"] : ["runner", "executor"]);
    const body = JSON.stringify({ deviceId, name: opts.name ?? deviceId, publicKey: key.publicKey, tier: this.tier, roles, nonce: randomUUID(), protocol: opts.protocol ?? CLUSTER_PROTOCOL_VERSION });
    const res = await this.http(`${trimSlash(address)}/cluster/v1/join`, { method: "POST", headers: { "content-type": "application/json" }, body });
    const json = (await res.json()) as { requestId?: string; code?: string | null; error?: string };
    if (res.status !== 202 || !json.requestId) throw new Error(json.error ?? `join failed (${res.status})`);
    writePrivate(join(this.stateDir, "pending-join.json"), JSON.stringify({ address, requestId: json.requestId, deviceId, roles }));
    return { requestId: json.requestId, code: json.code ?? null, deviceId };
  }

  /** Polls a pending join; on admission writes the membership. */
  async pollJoin(): Promise<"pending" | "admitted" | "refused" | "expired"> {
    const pendingPath = join(this.stateDir, "pending-join.json");
    if (!existsSync(pendingPath)) return this.membership() ? "admitted" : "expired";
    const pending = JSON.parse(readFileSync(pendingPath, "utf8")) as { address: string; requestId: string; deviceId: string };
    const res = await this.http(`${trimSlash(pending.address)}/cluster/v1/join/${pending.requestId}`, { method: "GET", headers: {} });
    const json = (await res.json()) as { state?: string; device?: { roles: Role[]; tier: DeviceTier } | null; clusterId?: string; epoch?: number };
    const state = (json.state ?? "expired") as "pending" | "admitted" | "refused" | "expired";
    if (state === "admitted" && json.device && json.clusterId) {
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
      });
      rmSync(pendingPath, { force: true });
    } else if (state !== "pending") {
      rmSync(pendingPath, { force: true });
    }
    return state;
  }

  /** One heartbeat: sends the probe, learns the epoch, revocations, holds and its scoped secret names. */
  async heartbeat(withProbe = true): Promise<"ok" | "removed" | "unreachable" | "not-member"> {
    const m = this.membership();
    if (!m) return "not-member";
    if (withProbe || !this.lastProbe) this.lastProbe = await probeLocal({ tier: this.tier, diskPath: this.diskPath });
    const path = "/cluster/v1/heartbeat";
    const body = JSON.stringify({ probe: this.lastProbe });
    let res: { status: number; json(): Promise<unknown> };
    try {
      res = await this.http(`${trimSlash(m.address)}${path}`, { method: "POST", headers: await this.signedHeaders(m.deviceId, "POST", path, body), body });
    } catch {
      return "unreachable";
    }
    const json = (await res.json()) as Partial<Membership> & { code?: string };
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
      lastHeartbeat: this.clock(),
    };
    this.save(next);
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
    const path = `/cluster/v1/secret/${encodeURIComponent(name)}`;
    const res = await this.http(`${trimSlash(m.address)}${path}`, { method: "GET", headers: await this.signedHeaders(m.deviceId, "GET", path, "") });
    const json = (await res.json()) as { envelope?: SecretEnvelope; error?: string };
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
