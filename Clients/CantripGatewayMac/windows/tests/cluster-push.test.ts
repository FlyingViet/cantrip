// Alerts on paired phones over real hosts: they go on from the device that takes over, to who asked for them and to
// nobody who was removed. A server on this computer stands in for Apple; nothing is sent to Apple.
import { createPublicKey, generateKeyPairSync, randomUUID, verify as verifyBytes } from "node:crypto";
import { createServer, type Http2Server } from "node:http2";
import type { AddressInfo } from "node:net";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady } from "../src/main/host/cluster/crypto";
import { clientsOf } from "../src/main/host/cluster/clients";
import { clientPush, ClusterPush, PUSH_SECRET, pushRegistration } from "../src/main/host/cluster/push";
import { loadOrCreate } from "../src/main/host/cluster/keyStore";
import { normalizeToolAction } from "../src/main/host/backends";
import { ClusterClient, type ClusterPairing } from "../src/main/clusterClient";
import { sendOverHTTPS } from "../src/main/transport";
import { copied, join2, synced, TestHost, until, type Json } from "./clusterHosts";

const AGENT = "com.example.agent";
interface Got { token: string; topic: string; signIn: string; body: Json }

/** Answers like Apple; `refuse` names device tokens it no longer knows. */
class Apple {
  readonly got: Got[] = [];
  readonly refuse = new Map<string, [number, string]>();
  private readonly server: Http2Server = createServer();
  async start(): Promise<this> {
    this.server.on("stream", (stream, h) => {
      let text = "";
      stream.setEncoding("utf8");
      stream.on("data", (d: string) => { text += d; });
      stream.on("end", () => {
        const token = String(h[":path"]).split("/").at(-1)!, no = this.refuse.get(token);
        this.got.push({ token, topic: String(h["apns-topic"]), signIn: String(h.authorization).replace("bearer ", ""), body: JSON.parse(text) as Json });
        stream.respond({ ":status": no?.[0] ?? 200 });
        stream.end(no ? JSON.stringify({ reason: no[1] }) : "");
      });
    });
    await new Promise<void>((r) => this.server.listen(0, "127.0.0.1", r));
    return this;
  }
  get origin(): string { return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`; }
  stop(): void { this.server.close(); }
  of(token: string): Json[] { return this.got.filter((g) => g.token === token).map((g) => g.body); }
}

const hosts: TestHost[] = [], apples: Apple[] = [];
let apple: Apple;
const pair = generateKeyPairSync("ec", { namedCurve: "P-256" });
const KEY = { keyID: "TESTKEY123", teamID: "TESTTEAM12", topics: ["com.example.agent", "com.example.agent.familiar"], privateKey: pair.privateKey.export({ format: "pem", type: "pkcs8" }) as string };
const letters = (n: number) => String(n).repeat(64);

async function host(name: string): Promise<TestHost> {
  const h = new TestHost(name);
  h.adoption = { address: () => h.base };
  h.push = { origin: apple.origin, retryMs: 20 };
  h.runtime = {
    run(req, on) {
      void (async () => {
        if (req.prompt === "ask") await req.checkTool(normalizeToolAction("run_command", { CommandLine: "echo hi" }, req.workdir));
        on({ type: "textDelta", text: `**Done** by ${name}` });
        on({ type: "done" });
      })();
      return { cancel() {} };
    },
  };
  hosts.push(h);
  return h.start();
}

class App {
  saved: ClusterPairing | null = null;
  readonly installationID = randomUUID().toUpperCase();
  readonly serverID = randomUUID().toUpperCase();
  readonly mark = this.installationID.replaceAll("-", "").slice(0, 16).toLowerCase();
  readonly client: ClusterClient;
  constructor(h: TestHost, readonly name: string, readonly deviceToken: string) {
    this.client = new ClusterClient(null, {
      server: { name: h.name, url: `${h.base}/`, directAddress: "", tailscaleOnly: false }, token: h.server.token, name,
      send: (a, r, ms) => a.route.kind === "https" ? sendOverHTTPS(a.route.origin, r, fetch, { headersTimeoutMs: ms ?? 5_000 }) : Promise.reject(new Error("no LAN here")),
      save: (p) => { this.saved = structuredClone(p); },
      onRoute: () => undefined,
    });
  }
  async ask(path: string, method = "GET", body?: Json): Promise<{ status: number; body: Json }> {
    const r = await this.client.request({ method, path, headers: { authorization: "Bearer page", "content-type": "application/json" }, ...(body ? { body: Buffer.from(JSON.stringify(body)) } : {}) });
    return { status: r.status, body: JSON.parse(Buffer.from(r.body as never).toString("utf8")) as Json };
  }
  registration(over: Json = {}): Json {
    return { installationID: this.installationID, serverID: this.serverID, deviceToken: this.deviceToken, environment: "production", topic: AGENT, mark: this.mark, inputNeeded: true, ...over };
  }
}
async function paired(h: TestHost, name: string, token: string): Promise<App> {
  const app = new App(h, name, token);
  await app.ask("/api/v1/ready");
  await app.client.settled();
  expect(app.saved?.main).toBe(true);
  return app;
}
async function run(h: TestHost, args: string[], answer: string): Promise<void> {
  const io = h.cliIO({ prompt: async () => answer });
  expect([await h.cli(args, io), io.errors]).toEqual([0, []]);
}
async function prompt(h: TestHost, text: string): Promise<string> {
  const headers = { authorization: `Bearer ${h.server.token}`, "content-type": "application/json" };
  const id = ((await (await fetch(`${h.base}/api/v1/sessions`, { headers })).json()) as Json).sessions[0].id as string;
  expect((await fetch(`${h.base}/api/v1/sessions/${id}/messages`, { method: "POST", headers, body: JSON.stringify({ text }) })).ok).toBe(true);
  return id;
}
const me = (h: TestHost) => ({ id: h.name, key: loadOrCreate(h.keyStore) });
const readers = (h: TestHost) => Object.keys(h.kernel.envelope(PUSH_SECRET)!.sealed).sort();

describe("alerts of a cluster", () => {
  beforeAll(cryptoReady);
  const fresh = async () => { apple = await new Apple().start(); apples.push(apple); };
  afterEach(async () => {
    for (const h of hosts.splice(0)) await h.stop().catch(() => undefined);
    for (const a of apples.splice(0)) a.stop();
  });

  it("go on from the device that takes over, to who asked for them and nobody else", async () => {
    await fresh();
    const a = await host("desk-a"), b = await host("desk-b"), c = await host("desk-c");
    await join2(b, a);
    await join2(c, a);
    const phone = await paired(a, "Phone", letters(1)), quiet = await paired(a, "Quiet phone", letters(2)), lost = await paired(a, "Old phone", letters(3));
    expect((await phone.ask("/api/v1/notifications")).body.configured).toBe(false);
    expect((await phone.ask("/api/v1/notifications", "POST", phone.registration())).status).toBe(503);
    a.kernel.putSecret(PUSH_SECRET, Buffer.from(JSON.stringify(KEY)), { devices: ["desk-a"] }, me(a));

    expect((await phone.ask("/api/v1/notifications", "POST", phone.registration({ topic: "com.example.another" }))).status, "another app of the key's team").toBe(400);
    await run(a, ["standby", "desk-b"], "desk-b");
    await until(() => readers(a).length === 2, "the key is sealed to the standby");
    expect(readers(a)).toEqual(["desk-a", "desk-b"]); // Not to desk-c, which can't take over.
    for (const app of [phone, quiet, lost]) expect(await app.ask("/api/v1/notifications", "POST", app.registration({ inputNeeded: app === phone }))).toMatchObject({ status: 200, body: { configured: true } });
    expect(JSON.stringify(b.cluster.member.membership())).not.toContain(letters(1));

    const tab = await prompt(a, "hello");
    await until(() => apple.got.length === 3, "every phone hears from desk-a");
    expect(apple.of(letters(1))[0]).toMatchObject({
      aps: { alert: { title: "Cantrip finished", body: "Done by desk-a" }, "thread-id": `${phone.serverID}/${tab}` },
      cantrip: { sessionID: tab, serverID: phone.serverID, fingerprint: phone.mark, kind: "completion", topic: AGENT },
    });
    const id = clientsOf(a.kernel).find((x) => x.name === "Old phone")!.id;
    expect((await a.request({ action: `cluster.unpair.${id}` }, { local: true })).status).toBe(200);
    // Nothing of it stays, and an address that still stood there (an older copy) would not be read.
    const row = () => (a.kernel.db.prepare("SELECT push FROM clients WHERE id = ?").get(id) as Json).push as unknown;
    expect([row(), clientPush(a.kernel).has(id)]).toEqual([null, false]);
    a.kernel.db.prepare("UPDATE clients SET push = ? WHERE id = ?").run(JSON.stringify(pushRegistration(lost.registration())), id);
    expect([typeof row(), clientPush(a.kernel).has(id)]).toEqual(["string", false]);
    a.kernel.db.prepare("UPDATE clients SET push = NULL WHERE id = ?").run(id);

    await synced(b);
    await copied(a, b); // The removal too: what the standby hasn't got when desk-a dies is gone.
    await a.kill();
    apple.got.length = 0;
    await run(b, ["promote"], "take over");
    await prompt(b, "hello again");
    await until(() => apple.got.length === 2, "the phones hear from desk-b");
    // The same mark as before, so the app takes the alert though desk-b has another pairing token.
    expect(apple.of(letters(1))[0]).toMatchObject({ aps: { alert: { body: "Done by desk-b" } }, cantrip: { fingerprint: phone.mark, serverID: phone.serverID } });
    const [head, claims, signature] = apple.got[0].signIn.split(".");
    expect(verifyBytes("sha256", Buffer.from(`${head}.${claims}`), { key: createPublicKey(pair.publicKey.export({ format: "pem", type: "spki" })), dsaEncoding: "ieee-p1363" }, Buffer.from(signature, "base64url"))).toBe(true);
    expect([JSON.parse(Buffer.from(head, "base64url").toString()), JSON.parse(Buffer.from(claims, "base64url").toString())]).toEqual([{ alg: "ES256", kid: KEY.keyID }, { iss: KEY.teamID, iat: expect.any(Number) }]);
    expect(new Set(apple.got.map((g) => g.signIn)).size).toBe(1);

    // A question, without what it asks. Only to who wants those.
    apple.got.length = 0;
    await prompt(b, "ask");
    await until(() => apple.got.length === 1, "the question");
    expect(apple.got[0]).toMatchObject({ token: letters(1), body: { aps: { alert: { title: "Cantrip needs your input" } }, cantrip: { kind: "input" } } });
    expect(JSON.stringify(apple.got[0].body)).not.toContain("echo");
    expect(apple.of(letters(3))).toEqual([]);

    // Turned off on the new coordinator, by the app itself.
    expect((await quiet.ask("/api/v1/notifications", "DELETE", { installationID: quiet.installationID, serverID: quiet.serverID })).status).toBe(200);
    expect([...clientPush(b.kernel).values()].map((r) => r.deviceToken)).toEqual([letters(1)]);
  }, 90_000);

  it("stop for a phone that Apple no longer knows, and are tried again when Apple is busy", async () => {
    await fresh();
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    a.kernel.putSecret(PUSH_SECRET, Buffer.from(JSON.stringify(KEY)), { devices: ["desk-a"] }, me(a));
    const gone = await paired(a, "Sold phone", letters(4)), busy = await paired(a, "Phone", letters(5));
    for (const app of [gone, busy]) expect((await app.ask("/api/v1/notifications", "POST", app.registration())).status).toBe(200);
    apple.refuse.set(letters(4), [410, "Unregistered"]).set(letters(5), [503, "ServiceUnavailable"]);
    await prompt(a, "hello");
    await until(() => apple.of(letters(5)).length >= 2, "another try");
    apple.refuse.delete(letters(5));
    const tries = apple.of(letters(5)).length;
    await until(() => apple.of(letters(5)).length > tries, "the try that Apple takes");
    await new Promise((r) => setTimeout(r, 400));
    const sent = apple.of(letters(5)).length;
    await new Promise((r) => setTimeout(r, 700));
    expect([apple.of(letters(4)).length, apple.of(letters(5)).length]).toEqual([1, sent]);
    expect([...clientPush(a.kernel).values()].map((r) => r.deviceToken)).toEqual([letters(5)]);

    // Between two tries nobody waits for an answer. Apple hanging up then must not end Cantrip (an unheard error would).
    apple.refuse.set(letters(5), [503, "ServiceUnavailable"]);
    const push = new ClusterPush({ kernel: () => a.kernel, leads: () => true, key: () => me(a).key, origin: apple.origin, retryMs: 60 });
    const before = apple.of(letters(5)).length;
    push.tell({ kind: "completion", id: randomUUID().toUpperCase(), sessionID: randomUUID().toUpperCase(), title: "Tab", summary: "Done" });
    const held = push as unknown as { working: boolean; session: { to: { destroy(e: Error): void } } | null };
    await until(() => apple.of(letters(5)).length > before && !held.working, "the refused try");
    held.session!.to.destroy(new Error("reset"));
    apple.refuse.delete(letters(5));
    const refused = apple.of(letters(5)).length;
    await until(() => apple.of(letters(5)).length > refused, "a try over a new connection");

    // A device that stopped reporting is in no tab.
    push.tell({ kind: "clusterDevice", id: randomUUID().toUpperCase(), sessionID: "", title: "desk-b stopped reporting", summary: "Last report: 2026-01-02 03:04 (5 min ago)." });
    const silent = () => apple.of(letters(5)).filter((b) => (b as Json).cantrip.kind === "clusterDevice");
    await until(() => silent().length === 1, "the alert about a device");
    expect(silent()[0]).toMatchObject({ aps: { alert: { title: "desk-b stopped reporting", body: "Last report: 2026-01-02 03:04 (5 min ago)." } } });
    push.close();

    // A device that could take over had Apple's key: removing it tells the owner what to replace, and where.
    await run(a, ["standby", "desk-b"], "desk-b");
    await until(() => readers(a).length === 2, "the key is sealed to the standby");
    const io = a.cliIO({ prompt: async () => "desk-b" });
    expect(await a.cli(["remove", "desk-b"], io)).toBe(0);
    expect(io.lines.join("\n")).toContain("Rotate at their source: Apple's push key (revoke it at developer.apple.com under Keys, then set up a new one).");
    await until(() => readers(a).length === 1, "the next copy is this device's alone");

    // Not for the shared token, nor for a registration that isn't one.
    const headers = { authorization: `Bearer ${a.server.token}`, "content-type": "application/json" };
    expect((await fetch(`${a.base}/api/v1/notifications`, { method: "POST", headers, body: JSON.stringify(busy.registration()) })).status).toBe(409);
    for (const bad of [{ deviceToken: "../x" }, { environment: "other" }, { topic: "com.example" }, { topic: undefined }, { topic: "com.example.agent\r\nx: y" }, { mark: "" }, { serverID: "x" }]) expect(pushRegistration(busy.registration(bad))).toBeNull();
    // A single device has no such route.
    const alone = await host("desk-z");
    expect((await fetch(`${alone.base}/api/v1/notifications`, { headers: { authorization: `Bearer ${alone.server.token}` } })).status).toBe(404);
    expect(alone.cluster).toBeNull();
  }, 60_000);
});
