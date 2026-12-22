// Adopting a device on the local network (design section 10.2): the messages, what the new device
// allows, and what counts as local. No sockets here, so the tests drive both sides directly.
// Mirrors ClusterAdoption.swift; both are checked against Tests/Fixtures/cluster/adoption.json.
import { randomBytes, randomInt, randomUUID } from "node:crypto";
import { isIPv4, isIPv6 } from "node:net";
import { b64, verify } from "./crypto";
import { ClusterError } from "./errors";
import { ClusterPake, pakeContext, type PakeSession } from "./pake";
import { canonical, CLUSTER_PROTOCOL_VERSION, sortedList } from "./protocol";

/** What a device showing *Ready to adopt* answers a hello with. Never the code. */
export interface AdoptionOffer {
  deviceId: string;
  name: string;
  system: string;
  publicKey: string;
  nonce: string;
  tier: string;
  roles: string[];
  protocol: number;
  expiresAt: number;
}

/** Where the new device finishes its join, sent only once both sides proved the code. */
export interface AdoptionInvitation {
  address: string;
  requestId: string;
  mainKey: string;
}

/** One message. Which fields it has depends on `type`. */
export interface AdoptionMessage {
  type: string;
  offer?: AdoptionOffer;
  nonce?: string;
  key?: string;
  sid?: string;
  message?: string;
  proof?: string;
  sealed?: string;
  code?: string;
  error?: string;
}

export const ADOPTION_VERSION = "cantrip-adopt-v1";
export const ADOPTION_SERVICE = "_cantrip-adopt._tcp";
export const MAXIMUM_FRAME = 16_384;
export const CODE_TTL_MS = 300_000;
const WRONG_PER_CODE = 3;
const WRONG_PER_SCREEN = 10;
export const USUAL_ROLES = ["runner", "executor", "service", "storage"];

export function adoptionError(code: string): ClusterError {
  switch (code) {
    case "wrong-code": return new ClusterError(code, "Wrong code. Check the code on the new device and try again.", 403);
    case "stale": return new ClusterError(code, "The code on the new device changed. Find it again and use the new code.", 409);
    case "busy": return new ClusterError(code, "Someone else is adopting that device right now. Try again in a moment.", 409);
    case "unreachable": return new ClusterError(code, "The new device can't reach this one over Tailscale. Sign in to Tailscale on it, then try again.", 502);
    case "not-local": return new ClusterError(code, "Both devices have to be on the same network.", 403);
    case "closed": return new ClusterError(code, "That device no longer shows Ready to adopt.", 410);
    default: return new ClusterError("adoption", "The adoption didn't finish. Try again.", 502);
  }
}

export function newOffer(deviceId: string, name: string, system: string, publicKey: string): AdoptionOffer {
  return { deviceId, name, system, publicKey, nonce: "", tier: "member", roles: [...USUAL_ROLES], protocol: CLUSTER_PROTOCOL_VERSION, expiresAt: 0 };
}

/** Worth showing: whole, and it asks for no more than a device that joins from a terminal does. */
export function isPlausible(o: AdoptionOffer | undefined): o is AdoptionOffer {
  const plain = (s: unknown): boolean => typeof s === "string" && s.length > 0 && s.length <= 64 && !/\p{C}/u.test(s);
  return !!o && o.tier === "member" && Array.isArray(o.roles) && o.roles.length > 0 && o.roles.every((r) => USUAL_ROLES.includes(r))
    && typeof o.publicKey === "string" && b64.dec(o.publicKey).length === 32 && typeof o.deviceId === "string" && /^[A-Za-z0-9._-]{1,64}$/.test(o.deviceId)
    && plain(o.name) && plain(o.system) && plain(o.nonce) && Number.isSafeInteger(o.protocol) && Number.isSafeInteger(o.expiresAt);
}

/** Everything the owner saw and signed, plus the main device's key. A change on the way makes the proof fail. */
export function offerContext(o: AdoptionOffer, mainKey: string): Uint8Array {
  return pakeContext([ADOPTION_VERSION, mainKey, o.publicKey, o.nonce, String(o.expiresAt), o.deviceId, o.name, o.system, o.tier, sortedList(o.roles), String(o.protocol)]);
}

/** The new device signs this with the key it offered, so nobody can enroll a key they don't hold. */
export function possession(sid: string, mainKey: string, publicKey: string, requestId: string): string {
  return canonical("adopt", [["sid", sid], ["main", mainKey], ["key", publicKey], ["request", requestId]]);
}

// ---- frames ----

/** Four bytes of length, then JSON. */
export function frame(m: AdoptionMessage): Buffer {
  const body = Buffer.from(JSON.stringify(m), "utf8");
  if (body.length > MAXIMUM_FRAME) throw adoptionError("");
  const head = Buffer.alloc(4);
  head.writeUInt32BE(body.length);
  return Buffer.concat([head, body]);
}

/** The length a header announces; null when it's more than anything we send. */
export function frameLength(header: Buffer): number | null {
  if (header.length !== 4) return null;
  const n = header.readUInt32BE();
  return n >= 1 && n <= MAXIMUM_FRAME ? n : null;
}

export function readMessage(body: Buffer): AdoptionMessage {
  let m: unknown;
  try {
    m = JSON.parse(body.toString("utf8"));
  } catch {
    throw adoptionError("");
  }
  if (!m || typeof m !== "object" || typeof (m as AdoptionMessage).type !== "string") throw adoptionError("");
  return m as AdoptionMessage;
}

export function refusalMessage(e: unknown): AdoptionMessage {
  const known = e instanceof ClusterError ? e : adoptionError("");
  return { type: "refused", code: known.code, error: known.message };
}

/** The other side's refusal, as an error here. Its words are fixed: the network's text is never shown. */
function expectType(m: AdoptionMessage, type: string): AdoptionMessage {
  if (m.type === type) return m;
  throw adoptionError(m.type === "refused" ? String(m.code ?? "") : "");
}

function bytes(text: unknown, count: number): Uint8Array {
  const data = typeof text === "string" ? b64.dec(text) : new Uint8Array();
  if (data.length !== count) throw adoptionError("");
  return data;
}

function seal(type: string, value: unknown, session: PakeSession): AdoptionMessage {
  return { type, sealed: b64.enc(session.seal(new Uint8Array(Buffer.from(JSON.stringify(value), "utf8")))) };
}

function open(m: AdoptionMessage, session: PakeSession): unknown {
  if (typeof m.sealed !== "string") throw adoptionError("");
  try {
    return JSON.parse(Buffer.from(session.open(b64.dec(m.sealed))).toString("utf8"));
  } catch {
    throw adoptionError("");
  }
}

// ---- local only ----

/** An address of a Wi-Fi or Ethernet adapter, with its subnet. */
export interface LocalInterface {
  address: Uint8Array;
  prefix: number;
}

/** Four or sixteen bytes; an IPv4 address inside IPv6 counts as IPv4. */
export function addressBytes(text: string): Uint8Array | null {
  const plain = text.split("%")[0];
  if (isIPv4(plain)) return Uint8Array.from(plain.split(".").map(Number));
  if (!isIPv6(plain)) return null;
  // An IPv4 tail counts as the last two groups.
  const v4 = /^(.*:)(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(plain);
  const hex = v4 ? `${v4[1]}${((+v4[2] << 8) | +v4[3]).toString(16)}:${((+v4[4] << 8) | +v4[5]).toString(16)}` : plain;
  const [head, tail] = hex.split("::");
  const groups = (s: string | undefined) => (s ? s.split(":") : []);
  const front = groups(head);
  const back = groups(tail);
  const all = tail === undefined ? front : [...front, ...Array<string>(8 - front.length - back.length).fill("0"), ...back];
  const out = Uint8Array.from(all.flatMap((g) => { const n = parseInt(g, 16); return [n >> 8, n & 255]; }));
  return out.slice(0, 10).every((b) => b === 0) && out[10] === 255 && out[11] === 255 ? out.slice(12) : out;
}

/** Loopback, and what Tailscale gives out (100.64/10 and fd7a:115c:a1e0::/48). */
export function isRefusedAddress(a: Uint8Array): boolean {
  if (a.length === 4) return a[0] === 127 || a[0] === 0 || (a[0] === 100 && (a[1] & 0xc0) === 64);
  return a.slice(0, 15).every((b) => b === 0) || [0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0].every((b, i) => a[i] === b);
}

function matches(a: Uint8Array, b: Uint8Array, bits: number): boolean {
  if (a.length !== b.length || bits <= 0 || bits > a.length * 8) return false;
  return a.every((x, i) => {
    const left = bits - i * 8;
    const mask = left <= 0 ? 0 : left >= 8 ? 255 : 255 & ~(255 >> left);
    return (x & mask) === (b[i] & mask);
  });
}

/** Whether a connection between `own` and `peer` stays on the local network: `own` is a Wi-Fi or
 *  Ethernet address of this device and `peer` is in that address's subnet. */
export function isLocal(own: string, peer: string, interfaces: LocalInterface[]): boolean {
  const o = addressBytes(own);
  const p = addressBytes(peer);
  if (!o || !p || isRefusedAddress(o) || isRefusedAddress(p)) return false;
  return interfaces.some((i) => i.address.length === o.length && i.address.every((b, n) => b === o[n]) && matches(o, p, i.prefix));
}

// ---- the new device ----

/** The new device while its *Ready to adopt* screen is open: the code, and how many guesses are left. */
export class AdoptableDevice {
  code = "";
  /** False after too many wrong codes: the screen closes. */
  isOpen = true;
  onChange: (() => void) | null = null;
  wrongForCode = 0;
  wrong = 0;
  current: AdoptionAttempt | null = null;

  constructor(public offer: AdoptionOffer, now: number, readonly sign: (text: string) => string) {
    this.renew(now);
  }

  renew(now: number): void {
    this.code = String(randomInt(0, 1_000_000)).padStart(6, "0");
    this.offer = { ...this.offer, nonce: randomUUID(), expiresAt: now + CODE_TTL_MS };
    this.wrongForCode = 0;
    this.onChange?.();
  }

  /** A new code when the old one ran out, but not under an adoption that is under way. */
  refresh(now: number): void {
    if (this.isOpen && !this.current && now >= this.offer.expiresAt) this.renew(now);
  }

  /** A fresh code when this one runs out too soon to be read somewhere else and typed. */
  renewIfUnder(ms: number, now: number): void {
    if (this.isOpen && !this.current && this.offer.expiresAt - now < ms) this.renew(now);
  }

  close(): void {
    this.isOpen = false;
    this.code = "";
    this.onChange?.();
  }

  attempt(): AdoptionAttempt {
    return new AdoptionAttempt(this);
  }
}

/** One connection from a main device. */
export class AdoptionAttempt {
  invitation: AdoptionInvitation | null = null;
  /** The main device admitted this one. */
  isDone = false;
  private session: PakeSession | null = null;
  private sid = "";
  private mainKey = "";
  private counted = false;

  constructor(private readonly device: AdoptableDevice) {}

  /** The reply to one message; null when there is none, or when `invitation` waits for `accept` or `refuse`.
   *  After a refusal the connection closes. */
  receive(m: AdoptionMessage, now: number): { reply: AdoptionMessage | null; close: boolean } {
    const d = this.device;
    try {
      if (!d.isOpen) throw adoptionError("closed");
      switch (m.type) {
        case "hello":
          d.refresh(now);
          return { reply: { type: "offer", offer: d.offer }, close: false };
        case "start": {
          if (this.session || this.counted) throw adoptionError("");
          d.refresh(now);
          if (m.nonce !== d.offer.nonce || now >= d.offer.expiresAt) throw adoptionError("stale");
          if (d.current) throw adoptionError("busy");
          bytes(m.key, 32);
          const ya = bytes(m.message, 32);
          const pake = new ClusterPake("device", d.code, offerContext(d.offer, m.key!), bytes(m.sid, 16));
          const session = pake.finish(ya);
          // The proof below tells the other side whether its guess was right, so it counts from here.
          d.current = this;
          this.counted = true;
          d.wrongForCode += 1;
          d.wrong += 1;
          [this.session, this.sid, this.mainKey] = [session, m.sid!, m.key!];
          return { reply: { type: "answer", message: b64.enc(pake.message), proof: b64.enc(session.proof) }, close: false };
        }
        case "invite": {
          if (!this.session || this.invitation) throw adoptionError("");
          this.session.check(bytes(m.proof, 32));
          const i = open(m, this.session) as Partial<AdoptionInvitation> | null;
          if (typeof i?.address !== "string" || typeof i.requestId !== "string" || i.mainKey !== this.mainKey) throw adoptionError("");
          this.invitation = { address: i.address, requestId: i.requestId, mainKey: i.mainKey };
          // Only someone who read the code gets here.
          this.counted = false;
          d.wrongForCode -= 1;
          d.wrong -= 1;
          return { reply: null, close: false };
        }
        case "done":
          if (!this.session || !this.invitation || open(m, this.session) !== "admitted") throw adoptionError("");
          this.isDone = true;
          return { reply: null, close: true };
        default:
          throw adoptionError("");
      }
    } catch (e) {
      this.end(now);
      return { reply: refusalMessage(e), close: true };
    }
  }

  /** The invited device can reach the main one and saved where to finish. */
  accept(): AdoptionMessage {
    if (!this.session || !this.invitation) throw adoptionError("");
    return seal("accept", this.device.sign(possession(this.sid, this.mainKey, this.device.offer.publicKey, this.invitation.requestId)), this.session);
  }

  refuse(code: string, now: number): AdoptionMessage {
    this.end(now);
    return refusalMessage(adoptionError(code));
  }

  /** The connection is over, however it ended. A wrong code costs what `receive` already counted. */
  end(now: number): void {
    const d = this.device;
    if (d.current !== this) return;
    d.current = null;
    if (!this.counted || !d.isOpen) return;
    this.counted = false;
    if (d.wrong >= WRONG_PER_SCREEN) d.close();
    else if (d.wrongForCode >= WRONG_PER_CODE) d.renew(now);
  }
}

// ---- the main device ----

/** The main device's side of one adoption, after the owner's approval was checked. */
export class AdoptionByMain {
  private readonly sid: Uint8Array = new Uint8Array(randomBytes(16));
  private readonly pake: ClusterPake;
  private session: PakeSession | null = null;
  private requestId = "";

  constructor(private readonly offer: AdoptionOffer, code: string, private readonly mainKey: string) {
    this.pake = new ClusterPake("main", code, offerContext(offer, mainKey), this.sid);
  }

  start(): AdoptionMessage {
    return { type: "start", nonce: this.offer.nonce, key: this.mainKey, sid: b64.enc(this.sid), message: b64.enc(this.pake.message) };
  }

  /** Checks that the device knows the code, then proves it back and says where to finish. */
  invite(reply: AdoptionMessage, address: string, requestId: string): AdoptionMessage {
    const answer = expectType(reply, "answer");
    const session = this.pake.finish(bytes(answer.message, 32));
    const proof = bytes(answer.proof, 32);
    try {
      session.check(proof);
    } catch {
      throw adoptionError("wrong-code");
    }
    this.session = session;
    this.requestId = requestId;
    return { ...seal("invite", { address, requestId, mainKey: this.mainKey }, session), proof: b64.enc(session.proof) };
  }

  /** The device accepted, and holds the key it offered. */
  accepted(m: AdoptionMessage): void {
    if (!this.session) throw adoptionError("");
    const signature = open(expectType(m, "accept"), this.session);
    if (typeof signature !== "string" || !verify(possession(b64.enc(this.sid), this.mainKey, this.offer.publicKey, this.requestId), signature, this.offer.publicKey)) throw adoptionError("");
  }

  done(): AdoptionMessage {
    if (!this.session) throw adoptionError("");
    return seal("done", "admitted", this.session);
  }
}
