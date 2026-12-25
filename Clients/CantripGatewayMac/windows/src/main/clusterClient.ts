// How this PC stays connected when another device takes over a cluster (design section 12.5). Once it is paired with a
// device of a cluster it makes a key of its own and enrols it, signs in with it, and when the device that coordinates
// is gone it asks the others and goes on with the one that coordinates now. Without a cluster nothing changes: the
// pairing token is used, as before.
import { createHash, createPrivateKey, generateKeyPairSync, randomBytes, sign as nodeSign } from "node:crypto";
import { cryptoReady, verify } from "./host/cluster/crypto";
import { mayCoordinate, type RevokedKey, type Succession } from "./host/cluster/leader";
import { normalizeDirectAddress, normalizeURL, splitDirectAddress, type ServerConfig } from "./pairing";
import { HostRouter, Route, routesFor } from "./router";
import { CLIENT_PSK_PREFIX, HostRequest, HostResponse, PSK_IDENTITY, TransportError } from "./transport";

export interface ClusterMemberRoute {
  id: string;
  name: string;
  url: string;
  direct: string[];
  /** This PC's key for that device's LAN port. */
  lan?: string;
}

/** Saved with the pairing, encrypted as a whole. */
export interface ClusterPairing {
  client: string;
  /** PKCS#8, base64. */
  privateKey: string;
  cluster: string;
  /** The device this PC paired with. */
  home: string;
  /** It coordinated then, so this PC follows whichever device coordinates. */
  main: boolean;
  /** Newest coordinator seen: an older one never counts again. */
  epoch: number;
  at: string;
  members: ClusterMemberRoute[];
  knows: Knowledge;
}

/** What the device that coordinates said last. A member that claims to coordinate must be in `keys`, or show a grant since `epoch` that one of them signed. */
export interface Knowledge {
  epoch: number;
  revoked: RevokedKey[];
  keys: Record<string, string>;
}

interface Lead {
  epoch: number;
  members: ClusterMemberRoute[];
  knows: Knowledge;
}

/** One way to a device and what to show there. */
export interface Access {
  route: Route;
  bearer: string;
  psk: { identity: string; secret: string };
}

export interface ClusterClientDeps {
  server: ServerConfig;
  token: string;
  name: string;
  /** False for this PC's own host, which the app reaches without a pairing. */
  follow?: boolean;
  send(access: Access, request: HostRequest, timeoutMs?: number): Promise<HostResponse>;
  save(pairing: ClusterPairing | null): void;
  /** Another route, or another device. */
  onRoute(route: Route, device: string | null): void;
  now?(): number;
  log?(line: string): void;
}

const ASK_AGAIN_MS = 10 * 60_000;
const SIGN_IN_TIMEOUT_MS = 5_000;
const SETTLE_MS = 1_500;

class Refused extends Error {
  constructor(readonly code: string, message: string, readonly status: number) {
    super(message);
  }
}

const canonical = (domain: string, fields: Array<[string, string]>) => [`cantrip-cluster/${domain}/v1`, ...fields.map(([k, v]) => `${k}=${v}`)].join("\n");
const plain = (name: string) => name.replace(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/gu, " ").replace(/\s+/g, " ").trim().slice(0, 64) || "Windows PC";

function newKey(): { publicKey: string; privateKey: string } {
  const pair = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = pair.publicKey.export({ format: "jwk" });
  return {
    publicKey: Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x!, "base64url"), Buffer.from(jwk.y!, "base64url")]).toString("base64"),
    privateKey: pair.privateKey.export({ type: "pkcs8", format: "der" }).toString("base64"),
  };
}

function signText(text: string, privateKey: string): string {
  const key = createPrivateKey({ key: Buffer.from(privateKey, "base64"), format: "der", type: "pkcs8" });
  return nodeSign("sha256", Buffer.from(text, "utf8"), { key, dsaEncoding: "ieee-p1363" }).toString("base64");
}

function readKnows(value: unknown): Knowledge | null {
  const v = value as Partial<Knowledge> | null | undefined;
  if (!v || !Number.isSafeInteger(v.epoch) || !Array.isArray(v.revoked) || !v.keys || typeof v.keys !== "object") return null;
  return {
    epoch: v.epoch!, revoked: v.revoked.filter((r) => typeof r?.deviceId === "string" && typeof r.publicKey === "string").map(({ deviceId, publicKey }) => ({ deviceId, publicKey })),
    keys: Object.fromEntries(Object.entries(v.keys).filter(([, key]) => typeof key === "string").slice(0, 64)),
  };
}

/** Only what this PC can use safely: https, or a LAN port that needs this PC's own key. */
function readMembers(value: unknown, old: ClusterMemberRoute[]): ClusterMemberRoute[] {
  return (Array.isArray(value) ? (value as Array<Partial<ClusterMemberRoute>>) : []).slice(0, 32).flatMap((m) => {
    if (typeof m?.id !== "string" || typeof m.name !== "string") return [];
    let url = "";
    try { url = normalizeURL(String(m.url ?? "")); } catch { /* not one this PC would use */ }
    const direct = (Array.isArray(m.direct) ? m.direct : []).slice(0, 4).flatMap((d) => {
      try { return [normalizeDirectAddress(String(d))].filter(Boolean); } catch { return []; }
    });
    const lan = typeof m.lan === "string" ? m.lan : old.find((o) => o.id === m.id)?.lan;
    return [{ id: m.id, name: plain(m.name), url, direct, ...(lan ? { lan } : {}) }];
  });
}

export class ClusterClient {
  private readonly home: HostRouter;
  private readonly routers = new Map<string, { key: string; router: HostRouter }>();
  private readonly passes = new Map<string, { pass: string; until: number }>();
  private readonly signing = new Map<string, Promise<void>>();
  private asked = Number.NEGATIVE_INFINITY;
  private enrolling: Promise<void> | null = null;
  private search: Promise<boolean> | null = null;
  /** The device this PC used is gone, and no other one coordinates yet. */
  private lost = false;
  /** Of the device list that the device in use last gave. */
  private digest = "";

  constructor(private saved: ClusterPairing | null, private readonly d: ClusterClientDeps) {
    this.home = new HostRouter(routesFor(d.server), () => Promise.reject(new Error("unused")), (route) => { if (this.atHome) d.onRoute(route, null); });
  }

  private now = () => (this.d.now ? this.d.now() : Date.now());

  private get atHome(): boolean {
    return !this.saved || this.saved.at === this.saved.home;
  }

  get current(): Route {
    return this.router(this.saved?.at ?? "").current;
  }

  /** The device in use; null for the one this PC paired with. */
  get device(): string | null {
    return this.atHome ? null : this.saved!.members.find((m) => m.id === this.saved!.at)?.name ?? this.saved!.at;
  }

  /** `request` as it is, with what proves this PC to the device that answers. */
  request(request: HostRequest): Promise<HostResponse> {
    const { authorization, ...plainHeaders } = request.headers;
    return this.perform(request.method === "GET" || request.method === "HEAD", (access) =>
      this.d.send(access, { ...request, headers: authorization === undefined ? plainHeaders : { ...plainHeaders, authorization: `Bearer ${access.bearer}` } }));
  }

  /** The same rules for anything else, such as a download to disk. */
  async perform<T extends { status: number; headers?: Record<string, string> }>(idempotent: boolean, attempt: (access: Access) => Promise<T>): Promise<T> {
    if (!this.saved) return this.withToken(idempotent, attempt);
    if (this.lost) await this.findLeader();
    for (let again = false; ; again = true) {
      const at = this.saved?.at;
      try {
        if (!this.saved || !at) return await this.withToken(idempotent, attempt);
        const pass = await this.pass(at);
        let answer = await this.on(at, idempotent, pass, attempt);
        if (answer.status === 401) {
          // The device restarted, which forgets every pass. Nothing was done with this request.
          this.passes.delete(at);
          answer = await this.on(at, idempotent, await this.pass(at), attempt);
        }
        this.notice(answer.headers?.["x-cantrip-coordinator"]);
        return answer;
      } catch (error) {
        if (error instanceof Refused) {
          const over = this.saved && (error.code === "revoked" || (at === this.saved.home && ["no-cluster", "unknown-client"].includes(error.code)));
          if (!over) {
            this.lost = this.saved?.main === true;
            throw new TransportError(error.message, false, "protocol");
          }
          // Removed, or the device this PC paired with is in no cluster any more: the token decides again.
          this.keep(null);
          this.asked = error.code === "revoked" ? this.now() : Number.NEGATIVE_INFINITY;
          return this.withToken(idempotent, attempt);
        }
        if (!(error instanceof TransportError) || !this.saved?.main || again) throw error;
        this.lost = true;
        const found = await this.findLeader();
        if (!found || (error.requestSent && !idempotent)) throw error;
      }
    }
  }

  // ---- with the pairing token ----

  private async withToken<T extends { status: number }>(idempotent: boolean, attempt: (access: Access) => Promise<T>): Promise<T> {
    const psk = { identity: PSK_IDENTITY, secret: this.d.token };
    const answer = await this.home.perform(idempotent, (route) => attempt({ route, bearer: this.d.token, psk }));
    if (this.d.follow !== false && answer.status !== 401 && this.now() - this.asked > ASK_AGAIN_MS) {
      this.asked = this.now();
      this.enrolling ??= this.enroll().catch((e) => {
        if (!(e instanceof Refused && e.code === "no-cluster")) this.d.log?.(`cluster: this PC couldn't enrol its key: ${(e as Error).message}`);
      }).finally(() => { this.enrolling = null; });
    }
    return answer;
  }

  /** Resolves when an enrolment that is on its way ends. */
  async settled(): Promise<void> {
    await this.enrolling;
    await this.search;
  }

  private async enroll(): Promise<void> {
    const psk = { identity: PSK_IDENTITY, secret: this.d.token };
    const call = (path: string, body: Record<string, unknown>) => this.home.perform(false, (route) => this.call({ route, bearer: this.d.token, psk }, path, body));
    const c = await call("/api/v1/clients/challenge", {});
    const key = newKey(), kind = "windows", name = plain(this.d.name);
    const text = canonical("client-enroll", [["cluster", String(c.cluster)], ["member", String(c.member)], ["name", name], ["kind", kind], ["key", key.publicKey], ["challenge", String(c.challenge)]]);
    const e = await call("/api/v1/clients", { name, kind, publicKey: key.publicKey, challenge: c.challenge, signature: signText(text, key.privateKey) });
    const member = String(e.member);
    this.saved = { client: String(e.client), privateKey: key.privateKey, cluster: String(e.cluster), home: member, main: e.main === true, epoch: 0, at: member, members: [], knows: { epoch: 0, revoked: [], keys: {} } };
    await this.signIn(member);
    this.keep(this.saved);
    this.d.log?.(`cluster: this PC has a key of its own${this.saved.main ? " and follows the device that coordinates" : ""}`);
  }

  // ---- with this PC's key ----

  private keep(p: ClusterPairing | null): void {
    this.saved = p;
    if (!p) {
      this.passes.clear();
      this.lost = false;
    }
    this.d.save(p);
  }

  private router(id: string): HostRouter {
    if (!this.saved || id === this.saved.home) return this.home;
    const m = this.saved.members.find((x) => x.id === id), tailscaleOnly = this.d.server.tailscaleOnly;
    const routes: Route[] = [
      ...(m?.lan && !tailscaleOnly ? m.direct.map((address): Route => ({ kind: "direct", address, ...splitDirectAddress(address) })) : []),
      ...(m?.url ? [{ kind: "https", origin: m.url } as Route] : []),
    ];
    if (!routes.length) return this.home;
    const key = JSON.stringify(routes), old = this.routers.get(id);
    if (old?.key === key) return old.router;
    const router = new HostRouter(routes, () => Promise.reject(new Error("unused")), (route) => { if (this.saved?.at === id) this.d.onRoute(route, this.device); });
    this.routers.set(id, { key, router });
    return router;
  }

  private access(id: string, route: Route, bearer: string): Access {
    const lan = this.saved?.members.find((m) => m.id === id)?.lan;
    return { route, bearer, psk: lan ? { identity: CLIENT_PSK_PREFIX + this.saved!.client, secret: lan } : { identity: PSK_IDENTITY, secret: this.d.token } };
  }

  private on<T>(id: string, idempotent: boolean, pass: string, attempt: (access: Access) => Promise<T>): Promise<T> {
    return this.router(id).perform(idempotent, (route) => attempt(this.access(id, route, pass)));
  }

  private async pass(id: string): Promise<string> {
    const held = this.passes.get(id);
    if (held && held.until > this.now()) return held.pass;
    await this.signIn(id);
    return this.passes.get(id)!.pass;
  }

  /** One at a time for each device. */
  private signIn(id: string): Promise<void> {
    const running = this.signing.get(id);
    if (running) return running;
    const p = this.signInNow(id).then(() => undefined).finally(() => this.signing.delete(id));
    this.signing.set(id, p);
    return p;
  }

  private leaders = new Map<string, Lead>();

  /** The key `id` must answer with: the one it had when this PC last heard, or the one a grant gives it. */
  private keyOf(s: ClusterPairing, id: string, proof: unknown): string | undefined {
    const known = { clusterId: s.cluster, trusted: s.knows.keys, revoked: s.knows.revoked.map((r) => r.publicKey) };
    try {
      return mayCoordinate(id !== s.at && Array.isArray(proof) ? (proof as Succession[]) : [], known, s.knows.epoch).get(id);
    } catch {
      return undefined; // Malformed.
    }
  }

  private async signInNow(id: string): Promise<void> {
    const s = this.saved!;
    this.leaders.delete(id);
    // Signing in changes nothing there, so it may go over any route again.
    const call = (path: string, body: Record<string, unknown>) => this.router(id).perform(true, (route) => this.call(this.access(id, route, ""), path, body));
    const c = await call("/api/v1/clients/challenge", {});
    if (c.cluster !== s.cluster || c.member !== id) throw new Refused(id === s.home ? "no-cluster" : "elsewhere", "That address belongs to another device now.", 409);
    const text = canonical("client-session", [["cluster", s.cluster], ["member", id], ["client", s.client], ["challenge", String(c.challenge)]]);
    const nonce = randomBytes(24).toString("base64url");
    const answer = await call("/api/v1/clients/session", { client: s.client, challenge: c.challenge, nonce, signature: signText(text, s.privateKey) });
    const said = String(answer.said ?? "");
    let r: Record<string, unknown> = {};
    try { r = JSON.parse(said) as Record<string, unknown>; } catch { /* refused below */ }
    await cryptoReady();
    const key = this.keyOf(s, id, r.proof), signed = canonical("client-answer", [["cluster", s.cluster], ["member", id], ["client", s.client], ["nonce", nonce], ["said", createHash("sha256").update(said, "utf8").digest("hex")]]);
    // Only the first answer comes before this PC knows any key; it paired with that device a moment ago.
    if (typeof r?.pass !== "string" || (key && !verify(signed, String(answer.signature ?? ""), key))) throw new Refused("unproven", "That device couldn't prove which one it is.", 401);
    const believed = id === s.at || key !== undefined;
    if (this.saved !== s) throw new TransportError("The pairing changed.", false, "protocol");
    this.passes.set(id, { pass: String(r.pass), until: this.now() + Math.max(0, Number(r.seconds) - 60) * 1000 });
    const epoch = Number(r.epoch), members = readMembers(r.members, s.members);
    if (believed && Number.isSafeInteger(epoch)) {
      const knows = r.leads === true ? readKnows(r.knows) : null;
      if (knows) this.leaders.set(id, { epoch, members, knows });
      // An older coordinator knows less than this PC does.
      const next = { ...s, ...(members.length ? { members } : {}), ...(knows && id === s.at ? { knows } : {}) };
      if (epoch >= s.epoch && JSON.stringify(next) !== JSON.stringify(s)) this.d.save(Object.assign(s, next));
    }
    if (id === s.at) this.digest = String(r.digest ?? "");
    if (id === s.at) this.notice(`${Number(r.epoch)};${String(r.leader)}`);
  }

  private async call(access: Access, path: string, body: Record<string, unknown>): Promise<Record<string, unknown>> {
    const answer = await this.d.send(access, { method: "POST", path, headers: { accept: "application/json", "content-type": "application/json", ...(access.bearer ? { authorization: `Bearer ${access.bearer}` } : {}) }, body: Buffer.from(JSON.stringify(body)) }, SIGN_IN_TIMEOUT_MS);
    let json: Record<string, unknown> = {};
    try { json = JSON.parse(answer.body.toString("utf8")) as Record<string, unknown>; } catch { /* below */ }
    if (answer.status === 200) return json;
    // A Cantrip from before clusters had clients answers 401 or 404 without a code.
    const code = typeof json.code === "string" ? json.code : answer.status === 404 || answer.status === 401 ? "no-cluster" : "refused";
    throw new Refused(code, typeof json.error === "string" ? json.error : `HTTP ${answer.status}`, answer.status);
  }

  /** What a device says about who coordinates: newer than what this PC knows means it should look. */
  private notice(rank: string | undefined): void {
    const s = this.saved;
    const [epoch, leader, digest] = (rank ?? "").split(";");
    // A device joined, left or moved: signing in again brings the new list.
    if (s?.main && digest && digest !== this.digest) void this.signIn(s.at).catch(() => undefined);
    if (!s?.main || !leader || !(Number(epoch) >= s.epoch) || (leader === s.at && Number(epoch) === s.epoch)) return;
    if (leader === s.at) {
      s.epoch = Number(epoch);
      this.d.save(s);
    } else void this.findLeader();
  }

  /** Asks every device at once, and goes on with the newest that says it coordinates itself. */
  private findLeader(): Promise<boolean> {
    this.search ??= this.look().finally(() => { this.search = null; });
    return this.search;
  }

  private led = (id: string): number => this.leaders.get(id)?.epoch ?? -1;

  private async look(): Promise<boolean> {
    const s = this.saved;
    if (!s?.main) return false;
    const known = JSON.stringify(s.members);
    const ids = [...new Set([s.at, ...s.members.map((m) => m.id)])].filter((id) => id === s.home || this.router(id) !== this.home);
    // The one that is gone may take long to not answer: once one coordinates, the others have a moment to say they do since later.
    const all = Promise.allSettled(ids.map((id) => this.signIn(id)));
    const any = Promise.any(ids.map(async (id) => {
      await this.signIn(id);
      if (this.led(id) < s.epoch) throw new Error("doesn't coordinate");
    })).then(() => new Promise((r) => setTimeout(r, SETTLE_MS)), () => all);
    await Promise.race([all, any]);
    if (this.saved !== s) return false;
    const best = ids.filter((id) => this.led(id) >= s.epoch).sort((a, b) => this.led(b) - this.led(a))[0];
    // The device in use may only now have said where the next one is.
    if (best === undefined) return this.saved === s && JSON.stringify(s.members) !== known ? this.look() : false;
    const moved = best !== s.at;
    this.lost = false;
    const { epoch, members, knows } = this.leaders.get(best)!;
    Object.assign(s, { epoch, at: best, knows, ...(members.length ? { members } : {}) });
    this.d.save(s);
    if (moved) {
      this.d.log?.(`cluster: ${best} coordinates since epoch ${s.epoch}; this PC follows it`);
      this.d.onRoute(this.current, this.device);
    }
    return true;
  }
}
