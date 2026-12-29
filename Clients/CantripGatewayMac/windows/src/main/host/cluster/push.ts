// Alerts on paired phones that go on after another device takes over (design section 12.5): where to send them is
// in each client's row, and the key that Apple asks for is a sealed secret for the devices that can take over.
// A Mac sends its own alerts (RemoteNotifications.swift); this is the sender of a Windows PC that coordinates.
import { createPrivateKey, randomUUID, sign as signBytes, type KeyObject } from "node:crypto";
import { connect, type ClientHttp2Session } from "node:http2";
import { clientsOf } from "./clients";
import { hashHex, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel } from "./kernel";
import { successors } from "./standby";

export const PUSH_SECRET = "cantrip.apns";
/** What the owner reads about a secret that a removed device could open. */
export const secretLabel = (name: string): string => (name === PUSH_SECRET ? "Apple's push key (revoke it at developer.apple.com under Keys, then set up a new one)" : name);
/** The shape only: which apps may get alerts comes sealed with Apple's key (`topics`), since that key works for every app of its team. */
const APP_ID = /^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+){2,7}$/;
const KEEP_MS = 60 * 60_000;
/** Apple refuses a sign-in older than an hour, and one that changes more often than every 20 minutes. */
const SIGN_IN_MS = 50 * 60_000;
const ATTEMPTS = 5;
const MOST = 1024;

type Row = Record<string, unknown>;

/** Where one app hears about its tabs. `mark` is what it recognises its alerts by, whichever device sends them. */
export interface PushRegistration {
  installationID: string;
  serverID: string;
  deviceToken: string;
  environment: "development" | "production";
  topic: string;
  mark: string;
  inputNeeded: boolean;
}

export interface PushKey {
  keyID: string;
  teamID: string;
  privateKey: string;
  /** The apps that the Mac it came from sends to. */
  topics: string[];
}

export type PushAlert =
  | { kind: "completion"; id: string; sessionID: string; title: string; summary: string }
  | { kind: "input"; id: string; sessionID: string; expiresAt: number }
  | { kind: "resolved"; id: string }
  /** Something about the cluster, in no tab. */
  | { kind: "clusterDevice"; id: string; sessionID: string; title: string; summary: string };

const uuid = (x: unknown): string | null => (typeof x === "string" && /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(x) ? x.toUpperCase() : null);

/** Null for anything but a complete registration. */
export function pushRegistration(x: unknown): PushRegistration | null {
  const r = (x ?? {}) as Row, installationID = uuid(r.installationID), serverID = uuid(r.serverID), topic = r.topic;
  if (!installationID || !serverID || typeof r.deviceToken !== "string" || !/^([0-9a-f]{2}){16,100}$/.test(r.deviceToken)) return null;
  if ((r.environment !== "development" && r.environment !== "production") || typeof topic !== "string" || topic.length > 155 || !APP_ID.test(topic)) return null;
  if (typeof r.mark !== "string" || !/^[0-9a-f]{16}$/.test(r.mark)) return null;
  return { installationID, serverID, deviceToken: r.deviceToken, environment: r.environment, topic, mark: r.mark, inputNeeded: r.inputNeeded === true };
}

// ---- in the kernel ----

/** One app holds one key, so it has one registration. Null: no more alerts. */
export function setClientPush(k: ClusterKernel, client: string, to: PushRegistration | null): void {
  k.db.transaction(() => {
    if (!clientsOf(k).some((c) => c.id === client && !c.revokedAt)) throw new ClusterError("no-client", "That device is no longer paired.", 404);
    // An app that was set up again has a new key, and its old one would bring every alert twice.
    if (to) for (const [id, r] of clientPush(k)) if (id !== client && r.deviceToken === to.deviceToken && r.topic === to.topic && r.serverID === to.serverID) k.db.prepare("UPDATE clients SET push = NULL WHERE id = ?").run(id);
    k.db.prepare("UPDATE clients SET push = ? WHERE id = ?").run(to && JSON.stringify(to), client);
  });
}

export function clientPush(k: ClusterKernel): Map<string, PushRegistration> {
  const out = new Map<string, PushRegistration>();
  for (const r of k.db.prepare("SELECT id, push FROM clients WHERE revoked_at IS NULL AND push IS NOT NULL ORDER BY id").all() as Row[]) {
    const push = pushRegistration(JSON.parse(String(r.push)));
    if (push) out.set(String(r.id), push);
  }
  return out;
}

function pushKey(bytes: Uint8Array): PushKey | null {
  try {
    const { keyID, teamID, privateKey, topics } = JSON.parse(Buffer.from(bytes).toString("utf8")) as PushKey;
    return [keyID, teamID].every((x) => /^[0-9A-Z]{10}$/.test(x)) && typeof privateKey === "string" && Array.isArray(topics) ? { keyID, teamID, privateKey, topics: topics.filter((x) => typeof x === "string") } : null;
  } catch {
    return null;
  }
}

export function openPushKey(k: ClusterKernel, me: { id: string; key: DeviceKeyPair }): PushKey | null {
  try {
    return pushKey(k.openSecret(PUSH_SECRET, me));
  } catch {
    return null;
  }
}

/** On the coordinator: the key is sealed to it and to those that can take over, and to nobody else. */
export function sharePushKey(k: ClusterKernel, me: { id: string; key: DeviceKeyPair }): void {
  const env = k.envelope(PUSH_SECRET);
  if (!env) return;
  const devices = [me.id, ...successors(k).map((g) => g.deviceId)].sort();
  if (JSON.stringify(devices) === JSON.stringify(Object.keys(env.sealed).sort())) return;
  let value: Uint8Array;
  try {
    value = k.openSecret(PUSH_SECRET, me);
  } catch {
    return; // Not this device's to pass on.
  }
  k.putSecret(PUSH_SECRET, value, { devices }, me);
}

// ---- the sender ----

export interface PushRequest {
  origin: string;
  path: string;
  headers: Record<string, string>;
  body: string;
}

export function pushRequest(id: string, alert: Exclude<PushAlert, { kind: "resolved" }>, to: PushRegistration, signIn: string, at: number, origin?: string): PushRequest {
  const familiar = to.topic.endsWith(".familiar"), app = familiar ? "Familiar" : "Cantrip Agent";
  const shown = alert.kind === "clusterDevice" ? { title: alert.title, body: alert.summary } : alert.kind === "input"
    ? { title: familiar ? "Familiar needs your input" : "Cantrip needs your input", body: `Open ${app} to review the request on your PC.` }
    : familiar ? { title: "Familiar", body: alert.summary } : { title: "Cantrip finished", subtitle: alert.title.slice(0, 80), body: alert.summary };
  const until = alert.kind === "input" ? alert.expiresAt : Math.floor((at + KEEP_MS) / 1000);
  return {
    origin: origin ?? (to.environment === "production" ? "https://api.push.apple.com" : "https://api.sandbox.push.apple.com"),
    path: `/3/device/${to.deviceToken}`,
    headers: {
      authorization: `bearer ${signIn}`, "apns-topic": to.topic, "apns-push-type": "alert", "apns-id": id, "apns-priority": "10",
      "apns-collapse-id": alert.id, "apns-expiration": String(Math.floor(until)), "content-type": "application/json",
    },
    body: JSON.stringify({
      aps: { alert: shown, sound: "default", "thread-id": `${to.serverID}/${alert.sessionID}` },
      cantrip: { eventID: alert.id, sessionID: alert.sessionID, serverID: to.serverID, fingerprint: to.mark, kind: alert.kind, topic: to.topic },
    }),
  };
}

export function pushSignIn(key: PushKey, at: number): string {
  const part = (x: unknown) => Buffer.from(JSON.stringify(x)).toString("base64url");
  const text = `${part({ alg: "ES256", kid: key.keyID })}.${part({ iss: key.teamID, iat: Math.floor(at / 1000) })}`;
  const secret: KeyObject = createPrivateKey(key.privateKey);
  return `${text}.${signBytes("sha256", Buffer.from(text), { key: secret, dsaEncoding: "ieee-p1363" }).toString("base64url")}`;
}

export interface ClusterPushDeps {
  kernel(): ClusterKernel | null;
  /** This device coordinates, and with voters it holds the lease. */
  leads(): boolean;
  key(): DeviceKeyPair;
  /** Tests: a stand-in for Apple. */
  origin?: string;
  retryMs?: number;
  log?: (line: string) => void;
}

interface Delivery {
  id: string;
  client: string;
  alert: Exclude<PushAlert, { kind: "resolved" }>;
  attempts: number;
  at: number;
}

export class ClusterPush {
  private readonly queue: Delivery[] = [];
  private readonly sent = new Set<string>();
  private session: { origin: string; to: ClientHttp2Session } | null = null;
  private signIn: { key: string; value: string; at: number } | null = null;
  private timer: ReturnType<typeof setTimeout> | null = null;
  private working = false;
  private closed = false;
  private lastError: string | null = null;

  constructor(private readonly d: ClusterPushDeps) {}

  private coordinating(): { k: ClusterKernel; me: { id: string; key: DeviceKeyPair } } | null {
    const k = this.d.leads() ? this.d.kernel() : null;
    return k?.clusterId && k.coordinatorId ? { k, me: { id: k.coordinatorId, key: this.d.key() } } : null;
  }

  private apple(): PushKey | null {
    const c = this.coordinating();
    return c && openPushKey(c.k, c.me);
  }

  status(): Row {
    const configured = this.apple() !== null;
    return {
      configured,
      message: configured ? "Apple push is set up on this PC." : "Apple push isn't set up on this PC. It gets the key when it takes over from a Mac that has it.",
      lastDeliveryError: this.lastError, supportsInputAlerts: true, supportsTopics: true, badge: 0,
    };
  }

  /** The client's own registration, or none. */
  register(client: string, to: PushRegistration | null): void {
    const c = this.coordinating();
    if (!c) throw new ClusterError("elsewhere", "Another device coordinates the cluster now. Try again in a moment.", 503);
    const key = to && openPushKey(c.k, c.me);
    if (to && !key) throw new ClusterError("no-key", String(this.status().message), 503);
    if (to && !key!.topics.includes(to.topic)) throw new ClusterError("bad-request", "This app doesn't get alerts from Cantrip.");
    setClientPush(c.k, client, to);
  }

  /** Whoever can take over may have changed. */
  share(): void {
    try {
      const c = this.coordinating();
      if (c) sharePushKey(c.k, c.me);
    } catch (e) {
      this.d.log?.(`cluster-push: the key couldn't be passed on: ${(e as Error).message}`);
    }
  }

  tell(alert: PushAlert): void {
    if (alert.kind === "resolved") {
      for (let i = this.queue.length; i--;) if (this.queue[i].alert.id === alert.id) this.queue.splice(i, 1);
      return;
    }
    const c = this.sent.has(alert.id) ? null : this.coordinating();
    if (!c) return;
    this.sent.add(alert.id);
    if (this.sent.size > 512) this.sent.delete(this.sent.values().next().value!);
    for (const [client, to] of clientPush(c.k)) {
      if (alert.kind === "input" && !to.inputNeeded) continue;
      if (alert.kind === "clusterDevice" && to.topic.endsWith(".familiar")) continue; // As on a Mac.
      if (this.queue.length < MOST) this.queue.push({ id: randomUUID(), client, alert, attempts: 0, at: Date.now() });
    }
    void this.work();
  }

  close(): void {
    this.closed = true;
    if (this.timer) clearTimeout(this.timer);
    this.session?.to.destroy();
    this.session = null;
  }

  private async work(): Promise<void> {
    if (this.working || this.closed) return;
    this.working = true;
    try {
      for (;;) {
        const now = Date.now(), next = this.queue.filter((x) => x.at <= now)[0];
        if (!next || this.closed) break;
        const again = await this.deliver(next, now), i = this.queue.indexOf(next);
        if (i < 0) continue; // Answered meanwhile.
        if (again && ++next.attempts < ATTEMPTS) next.at = Date.now() + (this.d.retryMs ?? 15_000) * 2 ** (next.attempts - 1);
        else this.queue.splice(i, 1);
      }
    } finally {
      this.working = false;
    }
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    if (!this.queue.length || this.closed) return this.hangUp();
    this.timer = setTimeout(() => void this.work(), Math.max(10, Math.min(...this.queue.map((x) => x.at)) - Date.now()));
    this.timer.unref();
  }

  /** Whether to try once more. Who hears is looked up each time: a removal or a newer coordinator counts at once. */
  private async deliver(x: Delivery, now: number): Promise<boolean> {
    try {
      const c = this.coordinating(), to = c && clientPush(c.k).get(x.client), key = c && to && openPushKey(c.k, c.me);
      if (!c || !to || !key?.topics.includes(to.topic) || (x.alert.kind === "input" && x.alert.expiresAt * 1000 <= now)) return false;
      const name = hashHex(JSON.stringify(key));
      if (this.signIn?.key !== name || now - this.signIn.at > SIGN_IN_MS) this.signIn = { key: name, value: pushSignIn(key, now), at: now };
      const answer = await this.post(pushRequest(x.id, x.alert, to, this.signIn.value, now, this.d.origin));
      if (answer.status === 200) {
        this.lastError = null;
        return false;
      }
      this.lastError = `Apple push rejected an alert (${answer.status}, ${answer.reason}).`;
      this.d.log?.(`cluster-push: ${this.lastError}`);
      if (answer.reason === "ExpiredProviderToken") this.signIn = null;
      if (answer.status === 410 || ["BadDeviceToken", "DeviceTokenNotForTopic"].includes(answer.reason)) {
        // Only what was refused: the app may have registered again meanwhile.
        if (clientPush(c.k).get(x.client)?.deviceToken === to.deviceToken) setClientPush(c.k, x.client, null);
        return false;
      }
      return answer.status === 429 || answer.status >= 500 || answer.reason === "ExpiredProviderToken";
    } catch (e) {
      this.lastError = `Apple push delivery failed: ${(e as Error).message}`;
      this.d.log?.(`cluster-push: ${this.lastError}`);
      this.hangUp();
      return true;
    }
  }

  private hangUp(): void {
    this.session?.to.close();
    this.session = null;
  }

  private post(r: PushRequest): Promise<{ status: number; reason: string }> {
    if (this.session && (this.session.origin !== r.origin || this.session.to.closed || this.session.to.destroyed)) this.hangUp();
    if (!this.session) {
      this.session = { origin: r.origin, to: connect(r.origin) };
      // Between two alerts nobody else listens, and an error without a listener would end Cantrip.
      this.session.to.on("error", () => undefined);
    }
    const { to } = this.session;
    return new Promise((done, failed) => {
      const lost = (e: Error) => failed(e);
      to.once("error", lost);
      const stream = to.request({ ":method": "POST", ":path": r.path, ...r.headers });
      let status = 0, text = "";
      stream.setEncoding("utf8");
      stream.setTimeout(20_000, () => stream.destroy(new Error("Apple didn't answer.")));
      stream.on("response", (h) => { status = Number(h[":status"]); });
      stream.on("data", (part: string) => { if (text.length < 1_000) text += part; });
      stream.on("error", lost);
      stream.on("close", () => {
        to.off("error", lost);
        if (!status) return failed(new Error("The connection ended."));
        let reason = `HTTP ${status}`;
        try { reason = String((JSON.parse(text) as Row).reason).slice(0, 100); } catch { /* no reason given */ }
        done({ status, reason });
      });
      stream.end(r.body);
    });
  }
}
