// Coordinator routes for members (design sections 10 and 11). They are mounted on
// the host's existing server, so a cluster adds no port; with no kernel file the
// only answers are discovery "no cluster" and join requests that found one.
import { deviceLeaves } from "./outageWatch";
import { isAway } from "./reporting";
import { randomUUID } from "node:crypto";
import { ClusterError, ClusterKernel, type DeviceRecord } from "./kernel";
import { CLUSTER_PROTOCOL_VERSION, CLUSTER_ROUTE_PREFIX, requestAuthText, type DeviceTier, type Role } from "./protocol";
import { checkEnroll, clientHosts, clientsOf, enrollClient, type ClusterClients } from "./clients";
import { hashHex } from "./crypto";
import { coordinatorEpoch, deposedId, heardDeposed, leaderClaim, standbyId } from "./standby";
import { candidates } from "./succession";
import { sortedJSON } from "./valueText";

export { CLUSTER_ROUTE_PREFIX };
const CLOCK_SKEW_MS = 60_000;

export interface ClusterReply {
  status: number;
  body: Record<string, unknown>;
}

export interface ClusterServiceOptions {
  /** Returns the open kernel, or null when this device has no cluster. */
  kernel(): ClusterKernel | null;
  /** Creates the kernel when the first join request arrives (founding the cluster). */
  found?(): ClusterKernel;
  /** Tailscale-verified node of the caller, if the request came over the tailnet. */
  tailnetNode?(remoteAddress: string): string | undefined;
  now?(): number;
  /** Signs with this device's key: only the coordinator can say that it is. */
  sign?(text: string): string;
  /** What a voter says about its store with a heartbeat, and what it should do next. */
  heard?(device: string, said: unknown, k: ClusterKernel): Record<string, unknown> | null;
  clients?: Pick<ClusterClients, "heard" | "changed">;
  /** The Devices page may look different now. */
  onChange?(): void;
}

/** Signed-request headers every member sends. */
export interface SignedHeaders {
  device?: string;
  ts?: string;
  nonce?: string;
  signature?: string;
}

export class ClusterService {
  private seenNonces = new Map<string, number>();

  constructor(private readonly opts: ClusterServiceOptions) {}

  private waiters = new Map<string, (result: Record<string, unknown>) => void>();
  private delivered: string[] = [];

  /** A member's answer to a queued command, or null when it doesn't come in time. */
  result(id: string, ms: number): Promise<Record<string, unknown> | null> {
    const saved = this.opts.kernel()?.commandResult(id);
    if (saved) return Promise.resolve(JSON.parse(saved) as Record<string, unknown>);
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.waiters.delete(id);
        resolve(null);
      }, ms);
      this.waiters.set(id, (r) => {
        clearTimeout(timer);
        this.waiters.delete(id);
        resolve(r);
      });
    });
  }

  wasDelivered(id: string): boolean {
    return this.delivered.includes(id);
  }

  private now(): number {
    return this.opts.now ? this.opts.now() : Date.now();
  }

  /** Adds the protocol fields to `/health`. Single device: version only, so the response stays additive. */
  healthFields(): Record<string, unknown> {
    const k = this.opts.kernel();
    if (!k || !k.clusterId) return { protocol: CLUSTER_PROTOCOL_VERSION };
    return { protocol: CLUSTER_PROTOCOL_VERSION, clusterId: k.clusterId, memberRevision: k.epoch, leader: k.coordinatorId };
  }

  authenticate(k: ClusterKernel, method: string, path: string, headers: SignedHeaders, rawBody: string): DeviceRecord {
    const ts = Number(headers.ts);
    const now = this.now();
    if (!headers.device || !headers.signature || !headers.nonce || !Number.isFinite(ts)) throw new ClusterError("unsigned", "Signed request required.", 401);
    if (Math.abs(now - ts) > CLOCK_SKEW_MS) throw new ClusterError("clock", "Request timestamp is too far from the coordinator's clock.", 401);
    const nonceKey = `${headers.device}:${headers.nonce}`;
    if (this.seenNonces.has(nonceKey)) throw new ClusterError("replayed", "Request replayed.", 401);
    const text = requestAuthText(headers.device, method, path, ts, headers.nonce, hashHex(rawBody));
    const device = k.authenticate(headers.device, text, headers.signature, now);
    this.seenNonces.set(nonceKey, now);
    for (const [key, at] of this.seenNonces) if (now - at > 2 * CLOCK_SKEW_MS) this.seenNonces.delete(key);
    return device;
  }

  handle(method: string, path: string, headers: SignedHeaders, rawBody: string, remoteAddress = ""): ClusterReply {
    try {
      return this.route(method.toUpperCase(), path, headers, rawBody, remoteAddress);
    } catch (e) {
      if (e instanceof ClusterError) return { status: e.status, body: { error: e.message, code: e.code } };
      return { status: 500, body: { error: "cluster request failed" } };
    }
  }

  private route(method: string, path: string, headers: SignedHeaders, rawBody: string, remoteAddress: string): ClusterReply {
    const sub = path.slice(CLUSTER_ROUTE_PREFIX.length);
    const body = rawBody ? (JSON.parse(rawBody) as Record<string, unknown>) : {};
    let k = this.opts.kernel();

    if (method === "GET" && sub === "discovery") {
      if (!k || !k.clusterId) return { status: 200, body: { cluster: false, protocol: CLUSTER_PROTOCOL_VERSION } };
      return { status: 200, body: { cluster: true, clusterId: k.clusterId, name: k.clusterName, protocol: CLUSTER_PROTOCOL_VERSION, supported: [CLUSTER_PROTOCOL_VERSION - 1, CLUSTER_PROTOCOL_VERSION + 1] } };
    }

    if (method === "POST" && sub === "join") {
      if (!k || !k.clusterId) {
        if (!this.opts.found) throw new ClusterError("no-cluster", "This device cannot found a cluster.", 404);
        k = this.opts.found();
      }
      const tier: DeviceTier = body.tier === "linux-member" || body.tier === "witness" ? body.tier : "member";
      const { request, code } = k.requestJoin(
        {
          deviceId: String(body.deviceId ?? ""),
          name: String(body.name ?? ""),
          publicKey: String(body.publicKey ?? ""),
          tier,
          requestedRoles: (Array.isArray(body.roles) ? body.roles : []).map(String) as Role[],
          nonce: String(body.nonce ?? randomUUID()),
          tailnetNode: this.opts.tailnetNode?.(remoteAddress),
          protocol: Number(body.protocol),
        },
        this.now(),
      );
      this.opts.onChange?.();
      // The code is shown on the joining device; the owner types it into the approval card.
      return { status: 202, body: { requestId: request.id, code: request.tailnetNode ? null : code, expiresAt: request.expiresAt, clusterId: k.clusterId } };
    }

    if (!k || !k.clusterId) throw new ClusterError("no-cluster", "This device has no cluster.", 404);

    if (method === "GET" && sub.startsWith("join/")) {
      const r = k.joinRequest(sub.slice("join/".length));
      if (!r) throw new ClusterError("no-request", "No such join request.", 404);
      const d = r.state === "admitted" ? k.device(r.deviceId) : null;
      const founder = k.coordinatorId ? k.device(k.coordinatorId) : null;
      return {
        status: 200,
        body: {
          state: r.state, device: d ? { id: d.id, roles: d.roles, tier: d.tier } : null, clusterId: k.clusterId, epoch: k.epoch, clusterName: k.clusterName,
          coordinator: founder?.id ?? "", coordinatorName: founder?.name ?? "", coordinatorKey: founder?.publicKey ?? "",
        },
      };
    }

    // "I coordinate", with proof, for a device that lost its coordinator. It says nothing a member doesn't know.
    if (method === "GET" && sub.startsWith("leader/") && this.opts.sign) {
      const nonce = sub.slice("leader/".length);
      if (!/^[a-z0-9-]{16,64}$/.test(nonce)) throw new ClusterError("bad-request", "Malformed question.");
      return { status: 200, body: { ...leaderClaim(k, nonce, this.opts.sign) } };
    }

    const device = this.authenticate(k, method, path, headers, rawBody);
    const now = this.now();

    if (method === "POST" && sub === "away") {
      if (!isAway(body.kind)) throw new ClusterError("bad-request", "Malformed request.");
      deviceLeaves(k, device.id, body.kind, now);
      return { status: 200, body: {} };
    }
    if (method === "POST" && sub === "heartbeat") {
      if (body.probe && typeof body.probe === "object") {
        const p = body.probe as { capabilities?: string[]; signins?: Record<string, never>; details?: Record<string, unknown>; protocol?: number };
        k.recordProbe(device.id, { capabilities: p.capabilities ?? [], signins: p.signins, details: p.details ?? {}, protocol: Number(p.protocol ?? device.protocol) }, now);
        this.opts.onChange?.();
      }
      const own = body.settings as { revision?: unknown; manifest?: unknown } | undefined;
      if (device.tier === "member" && own && typeof own.revision === "string" && own.manifest && typeof own.manifest === "object") {
        const text = sortedJSON(own.manifest);
        if (text.length <= 1_048_576) k.saveDeviceSettings(device.id, text, own.revision, now);
      }
      for (const result of Array.isArray(body.results) ? (body.results as Array<Record<string, unknown>>) : []) {
        if (typeof result?.id !== "string") continue;
        k.answerCommand(device.id, result.id, JSON.stringify(result));
        // Only the device the command was for can finish it.
        const saved = k.commandResult(result.id);
        if (saved) this.waiters.get(result.id)?.(JSON.parse(saved) as Record<string, unknown>);
      }
      k.tick(now);
      const me = k.device(device.id)!;
      const secrets = k.secretList().filter((s) => s.recipients.includes(device.id)).map((s) => ({ name: s.name, version: s.version }));
      const members = k.devices().map((d) => ({ id: d.id, publicKey: d.publicKey, state: d.state }));
      const full: Record<string, unknown> = { coordinatorEpoch: coordinatorEpoch(k), successors: candidates(k), standby: standbyId(k) === device.id };
      const store = this.opts.heard?.(device.id, body.store, k);
      if (store) full.store = store;
      if (device.tier === "member") this.opts.clients?.heard(k, device.id, body.clients);
      if (deposedId(k) === device.id) heardDeposed(k);
      if (k.takeProbeRequest(device.id)) full.probe = true;
      // Settings, approval keys and commands go to full members only.
      if (me.tier === "member") {
        const since = Number(body.settingsRevision ?? 0) || 0;
        full.clusterName = k.clusterName;
        full.coordinatorName = (k.coordinatorId && k.device(k.coordinatorId)?.name) || "";
        full.settingsRevision = k.settingsRevision;
        full.settings = k.settingRows(since > k.settingsRevision ? 0 : since).map((r) => ({ ...r, signerId: r.signerId ?? null, signature: r.signature ?? null }));
        full.approvers = k.approvers();
        full.clients = clientsOf(k);
        full.hosts = clientHosts(k);
        full.commands = k.pendingCommands(device.id, now).map((c) => {
          this.delivered = [...this.delivered.slice(-50), c.id];
          return { ...(JSON.parse(c.body) as Record<string, unknown>), id: c.id };
        });
      }
      return {
        status: 200,
        body: { ...full, epoch: k.epoch, members, state: me.state, roles: me.roles, revoked: k.revokedKeys(), holds: k.holdsFor(device.id, now), secrets, coordinator: k.coordinatorId, protocol: CLUSTER_PROTOCOL_VERSION },
      };
    }

    // A client that paired with this member brings its key: it is taken on that member only.
    if (method === "POST" && sub === "client") {
      if (device.tier !== "member") throw new ClusterError("tier", "Only full members have paired devices.", 403);
      if (typeof body.grant !== "string" || !/^[0-9a-f]{24}$/.test(body.grant)) throw new ClusterError("bad-request", "Malformed request.");
      enrollClient(k, checkEnroll(body, { cluster: k.clusterId, member: device.id }), { member: device.id, grant: body.grant }, now);
      this.opts.clients?.changed();
      return { status: 200, body: {} };
    }

    if (method === "GET" && sub.startsWith("secret/")) {
      const env = k.envelope(decodeURIComponent(sub.slice("secret/".length)));
      // Only envelopes sealed to the caller are delivered; others look absent.
      if (!env || !env.sealed[device.id]) throw new ClusterError("no-secret", "No such secret for this device.", 404);
      return { status: 200, body: { envelope: env } };
    }

    if (method === "GET" && sub.startsWith("blob/")) {
      const text = device.tier === "member" ? k.blob(sub.slice("blob/".length)) : null;
      if (text === null) throw new ClusterError("no-blob", "No such bundle.", 404);
      return { status: 200, body: { body: text } };
    }

    if (method === "POST" && sub === "drained") {
      for (const job of k.runningJobs(device.id)) k.finishJob(job.id);
      k.tick(now);
      return { status: 200, body: { state: k.device(device.id)!.state } };
    }

    throw new ClusterError("not-found", "Unknown cluster route.", 404);
  }
}
