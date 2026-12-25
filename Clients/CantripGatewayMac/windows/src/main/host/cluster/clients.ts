// Paired clients with a key of their own (design section 12.5). A phone, a browser or another PC is known to the
// cluster by its public key, so it reaches the next coordinator without pairing again, and one of them can be
// removed without the others noticing. The records hold no secret. Mirrors ClusterClients.swift.
import { createHash, createHmac, randomBytes, timingSafeEqual } from "node:crypto";
import { b64, hashHex, sign, verify, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";
import { plainName, type ClusterKernel } from "./kernel";
import type { Membership } from "./member";
import { approverRevokeText, canonical } from "./protocol";
import { coordinatorEpoch, proofOf, revocations, successors } from "./standby";
import { deviceAddress } from "./succession";

/** Not `client:`, which is for keys that approve. */
export const APP_PREFIX = "app:";
export const CLIENT_KINDS = ["phone", "tablet", "watch", "mac", "windows", "browser"];
export const CHALLENGE_TTL_MS = 60_000;
export const PASS_TTL_MS = 60 * 60_000;
/** A member that hasn't heard its coordinator for this long can't know who was removed since. */
export const CUT_OFF_MS = 5 * 60_000;
const MAX_CLIENTS = 200;
const PASSES_EACH = 8;

/** Which device a client paired with, and with which of its pairing tokens (a digest). */
export interface ClientVia {
  member: string;
  grant: string;
}

export interface ClusterClient {
  id: string;
  name: string;
  kind: string;
  publicKey: string;
  via: ClientVia[];
  /** It paired with the coordinator, so it may use every full member. */
  main: boolean;
  createdAt: number;
  /** Kept after a removal, so that no older copy brings the client back. */
  revokedAt: number | null;
}

/** A full member as a client reaches it. */
export interface ClientHost {
  id: string;
  name: string;
  url: string;
  direct: string[];
}

export const clientId = (publicKey: string): string => APP_PREFIX + createHash("sha256").update(publicKey, "utf8").digest("hex").slice(0, 32);
export const tokenGrant = (token: string): string => hashHex(`cantrip-pairing-grant|${token}`).slice(0, 24);

/** As a browser writes it in `Origin`; null for an address without encryption, except this machine's own. */
export function pageOrigin(url: string): string | null {
  try {
    const u = new URL(url);
    return u.protocol === "https:" || (u.protocol === "http:" && u.hostname === "127.0.0.1") ? u.origin : null;
  } catch {
    return null;
  }
}

export function clientEnrollText(e: { cluster: string; member: string; name: string; kind: string; publicKey: string; challenge: string }): string {
  return canonical("client-enroll", [["cluster", e.cluster], ["member", e.member], ["name", e.name], ["kind", e.kind], ["key", e.publicKey], ["challenge", e.challenge]]);
}

export function clientSessionText(e: { cluster: string; member: string; client: string; challenge: string }): string {
  return canonical("client-session", [["cluster", e.cluster], ["member", e.member], ["client", e.client], ["challenge", e.challenge]]);
}

/** What a device signs so that an app knows who answers: a LAN key says less, since every device that coordinated has held it. */
export function clientAnswerText(e: { cluster: string; member: string; client: string; nonce: string; said: string }): string {
  return canonical("client-answer", [["cluster", e.cluster], ["member", e.member], ["client", e.client], ["nonce", e.nonce], ["said", createHash("sha256").update(e.said, "utf8").digest("hex")]]);
}

// ---- in the kernel ----

type Row = Record<string, unknown>;
const text = (x: unknown): string => (typeof x === "string" ? x : "");

/** Removed ones too. */
export function clientsOf(k: ClusterKernel): ClusterClient[] {
  return (k.db.prepare("SELECT * FROM clients ORDER BY created_at, id").all() as Row[]).map((r) => ({
    id: String(r.id), name: String(r.name), kind: String(r.kind), publicKey: String(r.public_key), via: JSON.parse(String(r.via)) as ClientVia[],
    main: Number(r.main) === 1, createdAt: Number(r.created_at), revokedAt: r.revoked_at === null ? null : Number(r.revoked_at),
  }));
}

/** What a client asks to be known as. Throws when its key doesn't prove it. */
export function checkEnroll(body: Row, at: { cluster: string; member: string }): { name: string; kind: string; publicKey: string } {
  const e = { name: text(body.name), kind: text(body.kind), publicKey: text(body.publicKey) };
  const bytes = b64.dec(e.publicKey);
  if (![32, 65].includes(bytes.length) || b64.enc(bytes) !== e.publicKey) throw new ClusterError("bad-key", "Malformed client key.");
  if (!e.name || e.name !== plainName(e.name) || !CLIENT_KINDS.includes(e.kind)) throw new ClusterError("bad-request", "Send the device's name and kind.");
  if (!verify(clientEnrollText({ ...at, ...e, challenge: text(body.challenge).slice(0, 200) }), text(body.signature), e.publicKey)) throw new ClusterError("bad-signature", "The signature does not verify.", 403);
  return e;
}

/** `via` is the device that saw the pairing token: this coordinator, or the member whose signed request brought it. */
export function enrollClient(k: ClusterKernel, e: { name: string; kind: string; publicKey: string }, via: ClientVia, now: number): ClusterClient {
  return k.db.transaction(() => {
    if (k.isKeyRevoked(e.publicKey) || k.devices(true).some((d) => d.publicKey === e.publicKey)) throw new ClusterError("revoked", "This device was removed from the cluster.", 403);
    const all = clientsOf(k), id = clientId(e.publicKey), old = all.find((c) => c.id === id);
    if (old?.revokedAt) throw new ClusterError("revoked", "This device was removed from the cluster.", 403);
    if (!old && all.filter((c) => !c.revokedAt).length >= MAX_CLIENTS) throw new ClusterError("too-many", "Too many devices are paired. Remove one in Settings › Devices first.", 429);
    const vias = [...(old?.via ?? []).filter((v) => v.member !== via.member), via].sort((a, b) => Buffer.compare(Buffer.from(a.member), Buffer.from(b.member)));
    const main = old?.main || via.member === k.coordinatorId;
    k.db.prepare("INSERT INTO clients (id, name, kind, public_key, via, main, push, created_at, revoked_at) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, NULL) ON CONFLICT(id) DO UPDATE SET name = excluded.name, kind = excluded.kind, via = excluded.via, main = excluded.main")
      .run(id, e.name, e.kind, e.publicKey, JSON.stringify(vias), main ? 1 : 0, now);
    return clientsOf(k).find((c) => c.id === id)!;
  });
}

function bury(k: ClusterKernel, c: ClusterClient, now: number): void {
  const epoch = k.bumpEpoch();
  k.db.prepare("INSERT OR REPLACE INTO revoked_keys (public_key, device_id, epoch, at) VALUES (?, ?, ?, ?)").run(c.publicKey, c.id, epoch, now);
  k.db.prepare("UPDATE clients SET revoked_at = ?, push = NULL WHERE id = ?").run(now, c.id);
}

/** Only an owner's signature removes a client: one client can't remove the others. Returns those that were added
 *  with the same pairing token, which may be the same person's second key. */
export function revokeClient(k: ClusterKernel, id: string, signed: { signerId: string; signature: string }, now: number): ClusterClient[] {
  return k.db.transaction(() => {
    const all = clientsOf(k).filter((c) => !c.revokedAt), c = all.find((x) => x.id === id);
    if (!c) throw new ClusterError("no-client", "That device is no longer paired.", 404);
    const key = k.approverKey(signed.signerId);
    if (!key || !verify(approverRevokeText(id, c.publicKey, k.epoch, signed.signerId), signed.signature, key)) throw new ClusterError("bad-signature", "The signature does not verify.", 403);
    bury(k, c, now);
    return all.filter((x) => x !== c && x.via.some((v) => c.via.some((w) => w.member === v.member && w.grant === v.grant)));
  });
}

/** Removals a member heard of from the last coordinator and this one missed. They only add up. */
export function mergeRevoked(k: ClusterKernel, keys: unknown, now: number): void {
  if (!Array.isArray(keys) || !keys.length) return;
  k.db.transaction(() => {
    for (const c of clientsOf(k)) if (!c.revokedAt && keys.includes(c.publicKey)) bury(k, c, now);
  });
}

export function clientHosts(k: ClusterKernel): ClientHost[] {
  return k.devices().filter((d) => d.tier === "member").map((d) => ({
    id: d.id, name: d.name, url: deviceAddress(d) ?? "",
    direct: (Array.isArray(d.probe.direct) ? (d.probe.direct as unknown[]) : []).filter((x): x is string => typeof x === "string").slice(0, 4),
  }));
}

// ---- on every full member ----

export interface ClusterClientsDeps {
  kernel(): ClusterKernel | null;
  membership(): Membership | null;
  key(): DeviceKeyPair;
  /** With voters: whether this coordinator holds the lease now. Always, without. */
  leads(): boolean;
  /** How long ago the coordinator last answered this member; null: not since it started. */
  silence(): number | null;
  /** Passes a client on to the coordinator, signed by this member. */
  forward(body: string): Promise<{ status: number; json: Row } | null>;
  /** One more heartbeat, which brings the new list. */
  hear(): Promise<unknown>;
  /** This device's pairing tokens, the one that counts first, and how it gets a new one. */
  tokens(): string[];
  /** Whose place this device could take, while the coordinator is gone. */
  takeover?(): { takeover: Row; proof: unknown[] } | null;
  replaceToken(): void;
  /** Its open connections end now. */
  gone(client: string): void;
  /** The list is new. */
  onChange?(): void;
  now?(): number;
  /** Milliseconds that no change of the clock moves. */
  ticks?(): number;
  log?: (line: string) => void;
}

interface Role {
  me: string;
  cluster: string;
  epoch: number;
  leader: string;
  leads: boolean;
  /** Who was removed may be out of date. */
  stale: boolean;
  clients: ClusterClient[];
  revoked: string[];
  hosts: ClientHost[];
  /** Of the member list, which every removal raises. */
  membership: number;
}

export interface Caller {
  client: ClusterClient;
  /** Only who coordinates and what the state is: this device doesn't know whether the client was removed. */
  limited: boolean;
}

export class ClusterClients {
  private readonly secret = randomBytes(32);
  private readonly used = new Map<string, number>();
  private readonly passes = new Map<string, { client: string; until: number }>();
  /** The other members' LAN keys by client: never written down. */
  private readonly lan = new Map<string, Record<string, string>>();
  private notLeading: number | null = null;
  private lanSent = "";

  constructor(private readonly d: ClusterClientsDeps) {}

  private now = (): number => (this.d.now ? this.d.now() : Date.now());
  private ticks = (): number => (this.d.ticks ? this.d.ticks() : performance.now());

  private role(): Role | null {
    const m = this.d.membership();
    if (m?.cluster) {
      const silence = this.d.silence();
      return {
        me: m.deviceId, cluster: m.clusterId, epoch: m.coordinatorEpoch ?? 1, leader: m.cluster.coordinatorId, leads: false,
        stale: silence === null || silence > CUT_OFF_MS, clients: m.clients ?? [], revoked: m.revoked, hosts: m.hosts ?? [], membership: m.epoch,
      };
    }
    const k = this.d.kernel(), me = k?.coordinatorId;
    if (!k?.clusterId || !me) return null;
    const leads = !k.isReplicated || this.d.leads();
    if (leads) this.notLeading = null;
    else this.notLeading ??= this.ticks();
    return { me, cluster: k.clusterId, epoch: coordinatorEpoch(k), leader: me, leads, stale: !leads && this.ticks() - this.notLeading! > CUT_OFF_MS, clients: clientsOf(k), revoked: k.revokedKeys(), hosts: clientHosts(k), membership: k.epoch };
  }

  get active(): boolean {
    return this.role() !== null;
  }

  /** This device coordinates others that can take over: an app may give it a key of its own, to go on with one of them later. */
  get offers(): boolean {
    const r = this.role();
    return r !== null && r.leader === r.me && r.hosts.length > 1;
  }

  /** Whether a browser page at `origin` came from a full member of this cluster. */
  isPage(origin: string): boolean {
    const hosts = this.role()?.hosts ?? [];
    return hosts.length > 1 && hosts.some((h) => pageOrigin(h.url) === origin);
  }

  private need(): Role {
    const r = this.role();
    if (!r) throw new ClusterError("no-cluster", "This device has no cluster.", 404);
    return r;
  }

  /** The client when this device takes it: any that paired with the coordinator, or with this device itself. */
  private accepted(r: Role, id: string): Caller {
    const client = r.clients.find((c) => c.id === id);
    if (!client) throw new ClusterError("unknown-client", "This device isn't paired here.", 401);
    if (client.revokedAt || r.revoked.includes(client.publicKey)) throw new ClusterError("revoked", "This device was removed from the cluster. Pair it again.", 401);
    const own = client.via.some((v) => v.member === r.me);
    if (!client.main && !own) throw new ClusterError("elsewhere", "This device is paired with another device of the cluster only.", 403);
    // Paired here, it has this device's token anyway, which a removal can't change while nobody hears of it.
    return { client, limited: r.stale && !own };
  }

  // ---- proof ----

  private mac(body: string): string {
    return createHmac("sha256", this.secret).update(body).digest("base64url");
  }

  /** Good for one answer within a minute, from this run of Cantrip only. Nothing is kept until it is used. */
  challenge(): Row {
    const r = this.need(), body = `${Math.round(this.ticks())}.${randomBytes(16).toString("base64url")}`;
    return { cluster: r.cluster, member: r.me, challenge: `${body}.${this.mac(body)}` };
  }

  private use(challenge: string): void {
    const at = challenge.lastIndexOf("."), body = challenge.slice(0, at), mac = Buffer.from(challenge.slice(at + 1)), good = Buffer.from(this.mac(body));
    const age = this.ticks() - Number(body.split(".")[0]);
    if (at < 0 || mac.length !== good.length || !timingSafeEqual(mac, good) || !(age <= CHALLENGE_TTL_MS)) throw new ClusterError("challenge", "Ask for a new challenge.", 409);
    for (const [c, t] of this.used) if (this.ticks() - t > 2 * CHALLENGE_TTL_MS) this.used.delete(c);
    if (this.used.has(challenge)) throw new ClusterError("challenge", "Ask for a new challenge.", 409);
    this.used.set(challenge, this.ticks());
  }

  // ---- what clients ask ----

  /** The caller showed this device's pairing token. */
  async enroll(body: Row): Promise<Row> {
    const r = this.need();
    this.use(text(body.challenge));
    const e = checkEnroll(body, { cluster: r.cluster, member: r.me });
    const grant = tokenGrant(this.d.tokens()[0]);
    const k = this.d.membership() ? null : this.d.kernel();
    if (k) {
      enrollClient(k, e, { member: r.me, grant }, this.now());
      this.changed();
    } else {
      const { name, kind, publicKey } = e;
      const reply = await this.d.forward(JSON.stringify({ name, kind, publicKey, challenge: body.challenge, signature: body.signature, grant }));
      if (!reply) throw new ClusterError("offline", "The device that coordinates the cluster doesn't answer right now.", 503);
      if (reply.status !== 200) throw new ClusterError(text(reply.json.code) || "refused", text(reply.json.error) || "The cluster refused this device.", reply.status);
      // Heartbeats bring the list one after the other: once this client is on it, every later one has it too.
      const id = clientId(e.publicKey), until = this.ticks() + 5_000;
      while (!this.role()?.clients.some((c) => c.id === id)) {
        if (this.ticks() > until) throw new ClusterError("offline", "The device that coordinates the cluster doesn't answer right now.", 503);
        await this.d.hear();
      }
    }
    const id = clientId(e.publicKey);
    return { client: id, cluster: r.cluster, member: r.me, main: this.need().clients.find((c) => c.id === id)?.main ?? false };
  }

  /** No token: the client's key is the proof, for this device only. */
  /** With a `nonce` the answer is signed with this device's key. The browser page sends none: it comes over HTTPS only. */
  session(body: Row): Row {
    const answer = this.signIn(body);
    if (body.nonce === undefined) return answer;
    const nonce = text(body.nonce);
    if (nonce.length < 16 || nonce.length > 128) throw new ClusterError("bad-request", "Malformed request.");
    const said = JSON.stringify(answer);
    return { said, signature: sign(clientAnswerText({ cluster: text(answer.cluster), member: text(answer.member), client: text(body.client), nonce, said }), this.d.key().secretKey) };
  }

  private signIn(body: Row): Row {
    const r = this.need(), id = text(body.client);
    this.use(text(body.challenge));
    const { client, limited } = this.accepted(r, id);
    if (!verify(clientSessionText({ cluster: r.cluster, member: r.me, client: id, challenge: text(body.challenge) }), text(body.signature), client.publicKey)) throw new ClusterError("bad-signature", "The signature does not verify.", 401);
    for (const [p, v] of this.passes) if (v.until <= this.ticks()) this.passes.delete(p);
    const mine = [...this.passes].filter(([, v]) => v.client === id);
    for (const [p] of mine.slice(0, Math.max(0, mine.length - PASSES_EACH + 1))) this.passes.delete(p);
    const pass = randomBytes(32).toString("base64url");
    this.passes.set(hashHex(pass), { client: id, until: this.ticks() + PASS_TTL_MS });
    const offer = client.main ? this.d.takeover?.() : null, k = r.leads && client.main ? this.d.kernel() : null;
    // What a phone brings along when it lets the standby take over: a removal the standby has not heard of yet still counts.
    // `keys`: who may coordinate. An app believes nobody else, except with a `proof` that starts from one of these.
    const keys = k ? Object.fromEntries([[r.me, this.d.key().publicKey], ...successors(k).map((g) => [g.deviceId, g.publicKey])]) : {};
    const knows = k ? { knows: { epoch: k.epoch, revoked: revocations(k), keys }, proof: proofOf(k) } : {};
    return { pass, seconds: PASS_TTL_MS / 1000, limited, digest: this.digest(id), ...this.members(id), ...offer, ...knows };
  }

  /** Who coordinates and how to reach every full member. `leads` is only true on the coordinator itself. */
  members(client?: string): Row {
    const r = this.need();
    return {
      cluster: r.cluster, member: r.me, epoch: r.epoch, leader: r.leader, leads: r.leads,
      members: r.hosts.map((h) => {
        const lan = !client ? undefined : h.id === r.me ? this.lanKey(client) : this.lan.get(h.id)?.[client];
        return { ...h, ...(lan ? { lan } : {}) };
      }),
    };
  }

  /** Epoch and ID of the coordinator this device knows and a digest of the list: a client that has others signs in again. */
  rank(client: string): string {
    const r = this.need();
    return `${r.epoch};${r.leader};${this.digest(client)}`;
  }

  private digest(client: string): string {
    return hashHex(JSON.stringify([this.members(client).members, this.need().membership])).slice(0, 12);
  }

  /** The client behind a pass, looked up anew each time: a removal counts at once. */
  caller(pass: string): Caller | null {
    const held = this.passes.get(hashHex(pass)), r = held && held.until > this.ticks() ? this.role() : null;
    if (!held || !r) return null;
    try {
      return this.accepted(r, held.client);
    } catch {
      return null;
    }
  }

  // ---- the LAN port ----

  private lanKey(client: string): string {
    return createHmac("sha256", b64.dec(this.d.key().secretKey)).update(`cantrip-client-lan/v1|${client}`).digest("base64url");
  }

  /** The key of one client's connections to the LAN port. It opens the way only: every request still needs a pass. */
  lanSecret(client: string): string | null {
    const r = this.role();
    try {
      if (r) this.accepted(r, client);
      return r ? this.lanKey(client) : null;
    } catch {
      return null;
    }
  }

  // ---- between the members ----

  /** What this member's heartbeat says: its LAN keys, and removals the coordinator has missed. */
  report(probing: boolean): Row | null {
    const m = this.d.membership();
    if (!m?.cluster) return null;
    const live = (m.clients ?? []).filter((c) => !c.revokedAt);
    const lan = Object.fromEntries(live.filter((c) => c.main && !m.revoked.includes(c.publicKey)).map((c) => [c.id, this.lanKey(c.id)]));
    const revoked = live.filter((c) => m.revoked.includes(c.publicKey)).map((c) => c.publicKey), stamp = JSON.stringify(Object.keys(lan));
    if (!probing && stamp === this.lanSent && !revoked.length) return null;
    this.lanSent = stamp;
    return { lan, revoked };
  }

  /** On the coordinator: a full member's heartbeat. */
  heard(k: ClusterKernel, device: string, said: unknown): void {
    if (!said || typeof said !== "object") return;
    const { lan, revoked } = said as { lan?: Record<string, string>; revoked?: unknown };
    if (lan && typeof lan === "object") this.lan.set(device, Object.fromEntries(Object.entries(lan).filter(([, v]) => typeof v === "string" && v.length < 100).slice(0, MAX_CLIENTS)));
    const before = k.epoch;
    mergeRevoked(k, revoked, this.now());
    if (k.epoch !== before) this.changed();
  }

  /** After any change of the list: a removed client's connections end, and so does a pairing token it knew. */
  changed(): void {
    const r = this.role();
    if (r) this.enforce(r);
    this.d.onChange?.();
  }

  private enforce(r: Role): void {
    const grants = this.d.tokens().map(tokenGrant);
    let known = false;
    for (const c of r.clients) {
      if (!c.revokedAt && !r.revoked.includes(c.publicKey)) continue;
      for (const [p, v] of this.passes) if (v.client === c.id) this.passes.delete(p);
      this.d.gone(c.id);
      known ||= c.via.some((v) => v.member === r.me && grants.includes(v.grant));
    }
    if (!known) return;
    this.d.replaceToken();
    this.d.log?.("cluster-clients: a removed device knew this device's pairing token, so it was replaced");
  }
}
