// App attestations under a root made here, shaped like Apple's (Tests/Fixtures/cluster/app-attest.json has a
// real one), and a phone that uses them over the paired client's route. Mirrors TestAttestation.swift.
import { createDecipheriv, createECDH, createHash, generateKeyPairSync, hkdfSync, randomBytes, sign as nodeSign, type KeyObject } from "node:crypto";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { APP_ATTEST, codeAnswerText, phoneCodeText, phoneEnrollText, sealInfo, type AppAttest, type PhoneAttestation, type SealedAdoptionCode } from "../src/main/host/cluster/appAttest";
import { verify } from "../src/main/host/cluster/crypto";
import type { Json, Phone, TestHost } from "./clusterHosts";

const tlv = (tag: number, ...parts: Uint8Array[]): Buffer => {
  const body = Buffer.concat(parts), n = body.length;
  return Buffer.concat([Buffer.from(n < 128 ? [tag, n] : n < 256 ? [tag, 0x81, n] : [tag, 0x82, n >> 8, n & 255]), body]);
};
const hex = (text: string): Buffer => Buffer.from(text, "hex");
const extension = (oid: string, value: Buffer, critical = false): Buffer => tlv(0x30, tlv(6, hex(oid)), critical ? hex("0101ff") : hex(""), tlv(4, value));
const name = (n: string): Buffer => tlv(0x30, tlv(0x31, tlv(0x30, tlv(6, hex("550403")), tlv(0x0c, Buffer.from(n)))));
const time = (ms: number): Buffer => tlv(0x17, Buffer.from(`${new Date(ms).toISOString().slice(2, 19).replace(/[-:T]/g, "")}Z`));
const ecKeys = () => generateKeyPairSync("ec", { namedCurve: "P-256" });
const START = 1_700_000_000_000, END = 2_000_000_000_000;

function certificate(subject: string, key: KeyObject, issuer: string, signer: KeyObject, extensions: Buffer[], end = END): Buffer {
  const algorithm = tlv(0x30, tlv(6, hex("2a8648ce3d040302")));
  const tbs = tlv(0x30, tlv(0xa0, hex("020102")), tlv(2, Buffer.from([1]), randomBytes(8)), algorithm, name(issuer), tlv(0x30, time(START), time(end)), name(subject),
    key.export({ type: "spki", format: "der" }), tlv(0xa3, tlv(0x30, ...extensions)));
  return tlv(0x30, tbs, algorithm, tlv(3, Buffer.from([0]), nodeSign("sha256", tbs, signer)));
}

const head = (major: number, n: number): Buffer => Buffer.from(n < 24 ? [(major << 5) | n] : n < 256 ? [(major << 5) | 24, n] : [(major << 5) | 25, n >> 8, n & 255]);
const text = (t: string): Buffer => Buffer.concat([head(3, t.length), Buffer.from(t)]);
const data = (d: Buffer): Buffer => Buffer.concat([head(2, d.length), d]);
/** The iPhone app as it is built, so the hash the hosts accept can't be another app's. */
const project = readFileSync(join(__dirname, "../../../CantripIOS/project.yml"), "utf8");
const CANTRIP = ["DEVELOPMENT_TEAM", "PRODUCT_BUNDLE_IDENTIFIER"].map((key) => new RegExp(`^ *${key}: "?([^"\\s]+)`, "m").exec(project)![1]).join(".");
const sha256 = (...parts: Array<Buffer | string>): Buffer => parts.reduce((h, p) => h.update(p), createHash("sha256")).digest();

/** What one test changes about an otherwise good attestation. */
export interface Change { app?: string; category?: number | null; environment?: Buffer; system?: string | null; counter?: number; text?: string; otherKeyId?: boolean; end?: number }

export class TestApple {
  private readonly middleKey = ecKeys();
  private readonly middle: Buffer;
  readonly rules: AppAttest;

  constructor() {
    const root = ecKeys(), ca = [extension("551d13", hex("30030101ff"), true), extension("551d0f", hex("03020106"), true)];
    this.middle = certificate("Test Middle", this.middleKey.publicKey, "Test Root", root.privateKey, ca);
    this.rules = { ...APP_ATTEST, root: `-----BEGIN CERTIFICATE-----\n${certificate("Test Root", root.publicKey, "Test Root", root.privateKey, ca).toString("base64")}\n-----END CERTIFICATE-----\n` };
  }

  make(statement: string, nonce: string, c: Change = {}): PhoneAttestation {
    const key = ecKeys(), jwk = key.publicKey.export({ format: "jwk" });
    const x = Buffer.from(jwk.x!, "base64url"), y = Buffer.from(jwk.y!, "base64url");
    const id = sha256(c.otherKeyId ? "x" : Buffer.concat([Buffer.from([4]), x, y]));
    const parts = [sha256(c.app ?? CANTRIP), Buffer.from([0x40, 0, 0, 0, c.counter ?? 0]), c.environment ?? Buffer.concat([Buffer.from("appattest"), Buffer.alloc(7)]), Buffer.from([0, 32]), id,
      hex("a50102032620012158" + "20"), x, hex("225820"), y];
    if (c.category !== null) {
      const kind = Buffer.alloc(4);
      kind.writeUInt32LE(c.category ?? 2);
      parts.push(hex("a1"), text("apple_validation_category_01"), data(kind));
    }
    const auth = Buffer.concat(parts);
    const extensions = [extension("2a864886f763640802", Buffer.concat([hex("3024a1220420"), sha256(auth, sha256(c.text ?? statement))]))];
    if (c.system !== null) extensions.push(extension("2a864886f763640807", tlv(0x30, tlv(4, Buffer.from(c.system ?? "iphoneos")))));
    const leaf = certificate("Test Leaf", key.publicKey, "Test Middle", this.middleKey.privateKey, extensions, c.end);
    const object = Buffer.concat([hex("a3"), text("fmt"), text("apple-appattest"), text("attStmt"), hex("a2"), text("x5c"), hex("82"), data(leaf), data(this.middle), text("receipt"), data(hex("00")), text("authData"), data(auth)]);
    return { nonce, keyId: id.toString("base64"), object: object.toString("base64") };
  }
}

/** Opens the sealed code as the app does, after checking who sealed it. */
export function openCode(sealed: SealedAdoptionCode, statement: string, privateKey: Buffer, host: string): { code: string; expiresAt: number } | null {
  if (!verify(codeAnswerText(statement, sealed.key, sealed.box, sealed.expiresAt), sealed.signature, host)) return null;
  const own = createECDH("prime256v1");
  own.setPrivateKey(privateKey);
  const box = Buffer.from(sealed.box, "base64");
  const d = createDecipheriv("aes-256-gcm", Buffer.from(hkdfSync("sha256", own.computeSecret(Buffer.from(sealed.key, "base64")), Buffer.alloc(0), sealInfo(statement), 32)), box.subarray(0, 12));
  d.setAuthTag(box.subarray(-16));
  return JSON.parse(Buffer.concat([d.update(box.subarray(12, -16)), d.final()]).toString("utf8"));
}

/** Without this PC's own key, as Tailscale Serve and a relay arrive: a phone on some other network. */
export async function challenge(h: TestHost): Promise<{ nonce: string; host: string }> {
  return (await h.request({ action: "cluster.challenge" })).body.result;
}

/** *Use This Device to Approve*, as the app sends it. */
export async function enrollFromAnywhere(h: TestHost, phone: Phone, apple: TestApple, o: { change?: Change; signedBy?: Phone; name?: string } = {}): Promise<{ status: number; body: Json }> {
  const { nonce, host } = await challenge(h), who = { id: phone.id, name: o.name ?? "Phone", publicKey: phone.publicKey };
  const statement = phoneEnrollText(host, nonce, who);
  return h.request({ action: "cluster.enroll", attestation: apple.make(statement, nonce, o.change), approver: { ...who, signature: (o.signedBy ?? phone).sign(statement) } });
}

/** *Get This Device Adopted* on the phone: the answer, and what the phone reads in it. */
export async function askForCode(h: TestHost, apple: TestApple, change?: Change): Promise<{ status: number; body: Json; code: string }> {
  const { nonce, host } = await challenge(h), own = createECDH("prime256v1"), key = own.generateKeys("base64");
  const statement = phoneCodeText(host, nonce, "Phone", key);
  const reply = await h.request({ action: "cluster.adoptable.code", name: "Phone", key, attestation: apple.make(statement, nonce, change) });
  const sealed = reply.body.result?.sealed;
  return { ...reply, code: sealed ? openCode(sealed, statement, Buffer.from(own.getPrivateKey("hex").padStart(64, "0"), "hex"), host)!.code : "" };
}
