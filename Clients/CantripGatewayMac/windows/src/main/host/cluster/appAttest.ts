// What an iPhone proves about itself before it may do an owner's work from anywhere (design section 10.2,
// "Approving from anywhere"): Apple's App Attest, checked offline against Apple's root, and the adoption code
// sealed for one phone. Mirrors AppAttest.swift; both are checked against Tests/Fixtures/cluster/app-attest.json.
import { createCipheriv, createECDH, createHash, hkdfSync, randomBytes, X509Certificate } from "node:crypto";
import { ClusterError } from "./errors";
import { canonical } from "./protocol";

/** What a phone sends with a request it attested. */
export interface PhoneAttestation {
  nonce: string;
  keyId: string;
  object: string;
}

export function readAttestation(json: unknown): PhoneAttestation | null {
  const a = json as Partial<Record<keyof PhoneAttestation, unknown>> | null | undefined;
  return typeof a?.nonce === "string" && typeof a.keyId === "string" && typeof a.object === "string" ? { nonce: a.nonce, keyId: a.keyId, object: a.object } : null;
}

/** "Apple App Attestation Root CA", from https://www.apple.com/certificateauthority/private/ (valid to 2045-03-15). */
export const APPLE_ROOT = `-----BEGIN CERTIFICATE-----
MIICITCCAaegAwIBAgIQC/O+DvHN0uD7jG5yH2IXmDAKBggqhkjOPQQDAzBSMSYw
JAYDVQQDDB1BcHBsZSBBcHAgQXR0ZXN0YXRpb24gUm9vdCBDQTETMBEGA1UECgwK
QXBwbGUgSW5jLjETMBEGA1UECAwKQ2FsaWZvcm5pYTAeFw0yMDAzMTgxODMyNTNa
Fw00NTAzMTUwMDAwMDBaMFIxJjAkBgNVBAMMHUFwcGxlIEFwcCBBdHRlc3RhdGlv
biBSb290IENBMRMwEQYDVQQKDApBcHBsZSBJbmMuMRMwEQYDVQQIDApDYWxpZm9y
bmlhMHYwEAYHKoZIzj0CAQYFK4EEACIDYgAERTHhmLW07ATaFQIEVwTtT4dyctdh
NbJhFs/Ii2FdCgAHGbpphY3+d8qjuDngIN3WVhQUBHAoMeQ/cLiP1sOUtgjqK9au
Yen1mMEvRq9Sk3Jm5X8U62H+xTD3FE9TgS41o0IwQDAPBgNVHRMBAf8EBTADAQH/
MB0GA1UdDgQWBBSskRBTM72+aEH/pwyp5frq5eWKoTAOBgNVHQ8BAf8EBAMCAQYw
CgYIKoZIzj0EAwMDaAAwZQIwQgFGnByvsiVbpTKwSga0kP0e8EeDS4+sQmTvb7vn
53O5+FRXgeLhpJ06ysC5PrOyAjEAp5U4xDgEgllF7En3VcE3iexZZtKeYnpqtijV
oyFraWVIyd/dganmrduC1bmTBGwD
-----END CERTIFICATE-----
`;

export interface AppAttest {
  /** SHA-256 of the team and bundle ID of Cantrip for iPhone and iPad (Clients/CantripIOS/project.yml), as an attestation carries it. */
  appHash: string;
  /** TestFlight and App Store. A build signed with a developer certificate is 3: an agent on a developer's Mac could make one. */
  categories: number[];
  /** PEM of the only root accepted. */
  root: string;
}

export const APP_ATTEST: AppAttest = { appHash: "226aaad82aeca5044f96be52275698ba6df5037680ae9c1ee1d0c4f2841266cf", categories: [2, 4], root: APPLE_ROOT };

/** The part that failed goes in `code` for the log; the owner reads what to do. */
function refusal(part: string): ClusterError {
  const message = part === "category-missing" ? "This iPhone's iOS is too old for this. Update iOS, or use the device's own screen."
    : part === "challenge" ? "That took too long. Try again."
    : "Apple didn't confirm that this is Cantrip on an iPhone, so nothing changed. Update Cantrip from TestFlight, or use the device's own screen.";
  return new ClusterError(`attest-${part}`, message, 403);
}

const MAXIMUM_OBJECT = 32_768;
const NONCE_OID = "2a864886f763640802";
const SYSTEM_OID = "2a864886f763640807";
/** The OCTET STRING "iphoneos". */
const PHONE_SYSTEM = Buffer.concat([Buffer.from([4, 8]), Buffer.from("iphoneos")]);
const ENVIRONMENT = Buffer.concat([Buffer.from("appattest"), Buffer.alloc(7)]);

const sha256 = (...parts: Array<Uint8Array | string>): Buffer => parts.reduce((h, p) => h.update(p), createHash("sha256")).digest();
const isBytes = (v: unknown): v is Buffer => Buffer.isBuffer(v);

/** Throws unless Apple certified that this app, on an iPhone or iPad, made a key for exactly `text`. */
export function checkAttestation(a: PhoneAttestation, text: string, now: number, rules: AppAttest = APP_ATTEST): void {
  checkObject(a.object, a.keyId, sha256(text), now, rules);
}

export function checkObject(object: string, keyIdText: string, clientData: Uint8Array, now: number, rules: AppAttest): void {
  const keyId = Buffer.from(keyIdText, "base64");
  const top = object.length <= (MAXIMUM_OBJECT * 4) / 3 + 4 ? readCBOR(Buffer.from(object, "base64")) : null;
  if (keyId.length !== 32 || !(top instanceof Map) || top.get("fmt") !== "apple-appattest") throw refusal("format");
  const auth = top.get("authData"), statement = top.get("attStmt");
  const chain = statement instanceof Map ? statement.get("x5c") : null;
  if (!isBytes(auth) || !Array.isArray(chain) || chain.length !== 2 || !chain.every(isBytes)) throw refusal("format");

  // The chain, up to the one root and on its dates.
  let leaf: X509Certificate, middle: X509Certificate, root: X509Certificate;
  try {
    [leaf, middle, root] = [new X509Certificate(chain[0] as Buffer), new X509Certificate(chain[1] as Buffer), new X509Certificate(rules.root)];
  } catch {
    throw refusal("format");
  }
  const issued = (cert: X509Certificate, by: X509Certificate): boolean => by.ca && cert.checkIssued(by) && cert.verify(by.publicKey);
  const dated = [leaf, middle, root].every((c) => Date.parse(c.validFrom) <= now && now <= Date.parse(c.validTo));
  let trusted = false;
  try {
    trusted = dated && !leaf.ca && issued(leaf, middle) && issued(middle, root);
  } catch {
    /* a key or signature OpenSSL can't use */
  }
  if (!trusted) throw refusal("chain");

  // It covers exactly this statement.
  const extensions = certificateExtensions(leaf.raw);
  if (!extensions) throw refusal("format");
  const nonce = Buffer.concat([Buffer.from("3024a1220420", "hex"), sha256(auth, clientData)]);
  if (!extensions.get(NONCE_OID)?.equals(nonce)) throw refusal("statement");

  // The key, the credential and the app.
  const point = p256Point(leaf);
  if (!point || !sha256(point).equals(keyId) || auth.length <= 87) throw refusal("key");
  if (auth.subarray(0, 32).toString("hex") !== rules.appHash) throw refusal("app");
  if (auth.readUInt32BE(33) !== 0 || auth.readUInt16BE(53) !== 32 || !auth.subarray(55, 87).equals(keyId)) throw refusal("key");
  if (!auth.subarray(37, 53).equals(ENVIRONMENT)) throw refusal("environment");
  if (!extensions.get(SYSTEM_OID)?.includes(PHONE_SYSTEM)) throw refusal("system");

  // The signed data ends with the public key again, then what kind of build this is.
  const rest: Reader = { data: auth, at: 87 };
  const cose = nextCBOR(rest), x = cose instanceof Map ? cose.get(-2) : null, y = cose instanceof Map ? cose.get(-3) : null;
  if (!isBytes(x) || !isBytes(y) || !Buffer.concat([Buffer.from([4]), x, y]).equals(point)) throw refusal("key");
  const more = rest.at < auth.length ? nextCBOR(rest) : undefined;
  const category = more instanceof Map && rest.at === auth.length ? more.get("apple_validation_category_01") : null;
  if (!isBytes(category) || category.length !== 4) throw refusal("category-missing");
  if (!rules.categories.includes(category.readUInt32LE(0))) throw refusal("category");
}

function p256Point(cert: X509Certificate): Buffer | null {
  if (cert.publicKey.asymmetricKeyType !== "ec" || cert.publicKey.asymmetricKeyDetails?.namedCurve !== "prime256v1") return null;
  const jwk = cert.publicKey.export({ format: "jwk" });
  return Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x!, "base64url"), Buffer.from(jwk.y!, "base64url")]);
}

/** Challenges a host gave out: random, once, for five minutes, in memory only. */
export class PhoneChallenges {
  private open: Array<{ nonce: string; until: number }> = [];

  issue(now: number): string {
    this.open = this.open.filter((c) => c.until > now).slice(-15);
    const nonce = randomBytes(16).toString("base64");
    this.open.push({ nonce, until: now + 300_000 });
    return nonce;
  }

  /** Takes it out whatever follows, so nothing can be tried twice with one. */
  take(nonce: string, now: number): void {
    const found = this.open.find((c) => c.nonce === nonce);
    this.open = this.open.filter((c) => c !== found);
    if (!found || found.until <= now) throw refusal("challenge");
  }
}

/** The adoption code on its way to one phone: readable only with the key that phone made for it. */
export interface SealedAdoptionCode {
  key: string;
  box: string;
  signature: string;
  expiresAt: number;
}

export const sealInfo = (text: string): string => `cantrip-adopt-code/v1\n${text}`;

/** `text` is the statement the phone attested; `phoneKey` is the key it names. */
export function sealCode(code: string, expiresAt: number, text: string, phoneKey: string, sign: (text: string) => string): SealedAdoptionCode {
  const own = createECDH("prime256v1");
  const key = own.generateKeys("base64");
  let shared: Buffer;
  try {
    shared = own.computeSecret(Buffer.from(phoneKey, "base64"));
  } catch {
    throw new ClusterError("bad-key", "Malformed key.");
  }
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", Buffer.from(hkdfSync("sha256", shared, Buffer.alloc(0), sealInfo(text), 32)), iv);
  const box = Buffer.concat([iv, cipher.update(JSON.stringify({ code, expiresAt }), "utf8"), cipher.final(), cipher.getAuthTag()]).toString("base64");
  return { key, box, expiresAt, signature: sign(codeAnswerText(text, key, box, expiresAt)) };
}

/** What a phone attests, and signs with its approval key, to be set up as an approver. */
export const phoneEnrollText = (host: string, nonce: string, p: { id: string; name: string; publicKey: string }): string =>
  canonical("phone-enroll", [["host", host], ["nonce", nonce], ["id", p.id], ["name", p.name], ["key", p.publicKey]]);

/** What a phone attests to get this device's adoption code, sealed to `key`. */
export const phoneCodeText = (host: string, nonce: string, name: string, key: string): string =>
  canonical("phone-code", [["host", host], ["nonce", nonce], ["name", name], ["key", key]]);

export const codeAnswerText = (text: string, key: string, box: string, expiresAt: number): string =>
  canonical("phone-code-answer", [["request", sha256(text).toString("hex")], ["key", key], ["box", box], ["expires", expiresAt]]);

// ---- as much CBOR as an attestation uses: definite lengths, no tags, no floats ----

type CBOR = number | string | Buffer | CBOR[] | Map<CBOR, CBOR>;
interface Reader { data: Buffer; at: number }

/** One value that fills `data`. */
function readCBOR(data: Buffer): CBOR | null {
  const r: Reader = { data, at: 0 };
  const value = nextCBOR(r);
  return value !== undefined && r.at === data.length ? value : null;
}

function nextCBOR(r: Reader, depth = 0): CBOR | undefined {
  if (depth >= 8 || r.at >= r.data.length) return undefined;
  const head = r.data[r.at++], major = head >> 5;
  let n = head & 31;
  if (n >= 24) {
    const size = 1 << (n - 24);
    if (n > 27 || r.data.length - r.at < size) return undefined;
    n = size === 8 ? Number(r.data.readBigUInt64BE(r.at)) : r.data.readUIntBE(r.at, size);
    r.at += size;
  }
  if (n > 0x7fffffff) return undefined;
  const left = r.data.length - r.at;
  if (major === 0) return n;
  if (major === 1) return -1 - n;
  if (major > 5 || n > left) return undefined;
  if (major === 2 || major === 3) {
    const part = r.data.subarray(r.at, r.at + n);
    r.at += n;
    return major === 2 ? part : part.toString("utf8");
  }
  if (major === 4) {
    const out: CBOR[] = [];
    for (let i = 0; i < n; i++) {
      const v = nextCBOR(r, depth + 1);
      if (v === undefined) return undefined;
      out.push(v);
    }
    return out;
  }
  const out = new Map<CBOR, CBOR>();
  for (let i = 0; i < n; i++) {
    const k = nextCBOR(r, depth + 1);
    if ((typeof k !== "string" && typeof k !== "number") || out.has(k)) return undefined;
    const v = nextCBOR(r, depth + 1);
    if (v === undefined) return undefined;
    out.set(k, v);
  }
  return out;
}

// ---- as much DER as finding a certificate's extensions takes; its signature was checked before ----

function nextDER(r: Reader): { tag: number; body: Buffer } | null {
  if (r.data.length - r.at < 2) return null;
  const tag = r.data[r.at++];
  let n = r.data[r.at++];
  if ((tag & 31) === 31) return null;
  if (n >= 128) {
    const size = n & 127;
    if (size < 1 || size > 3 || r.data.length - r.at < size) return null;
    n = r.data.readUIntBE(r.at, size);
    r.at += size;
  }
  if (r.data.length - r.at < n) return null;
  const body = r.data.subarray(r.at, r.at + n);
  r.at += n;
  return { tag, body };
}

/** OID bytes in hex to value bytes; null when it isn't a certificate, or names one twice. */
function certificateExtensions(der: Buffer): Map<string, Buffer> | null {
  const inside = (d: { tag: number; body: Buffer } | null, tag: number): Reader | null => (d?.tag === tag ? { data: d.body, at: 0 } : null);
  const outer = inside(nextDER({ data: der, at: 0 }), 0x30);
  const fields = outer && inside(nextDER(outer), 0x30);
  if (!fields) return null;
  for (let field = nextDER(fields); field; field = nextDER(fields)) {
    if (field.tag !== 0xa3) continue;
    const list = inside(nextDER({ data: field.body, at: 0 }), 0x30);
    if (!list) return null;
    const out = new Map<string, Buffer>();
    while (list.at < list.data.length) {
      const one = inside(nextDER(list), 0x30), oid = one && nextDER(one);
      let value = one && nextDER(one);
      if (value?.tag === 1) value = nextDER(one!);
      if (oid?.tag !== 6 || value?.tag !== 4 || out.has(oid.body.toString("hex"))) return null;
      out.set(oid.body.toString("hex"), value.body);
    }
    return out;
  }
  return null;
}
