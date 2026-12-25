// A phone lets the standby take over (design section 4.3), over real hosts: only while the main device is gone, only with
// the signature of a phone that may approve, once, and with the removals that phone knows about.
import { createPrivateKey, sign as nodeSign } from "node:crypto";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { ClusterClient, type ClusterPairing } from "../src/main/clusterClient";
import { sendOverHTTPS } from "../src/main/transport";
import { clientAnswerText, clientsOf, clientSessionText, CUT_OFF_MS } from "../src/main/host/cluster/clients";
import { cryptoReady, generateDeviceKey, verify } from "../src/main/host/cluster/crypto";
import { logHead } from "../src/main/host/cluster/kernelLog";
import { promotionText, type Promotion } from "../src/main/host/cluster/leader";
import { clientPush, setClientPush } from "../src/main/host/cluster/push";
import { coordinatorEpoch, standbyId } from "../src/main/host/cluster/standby";
import { enroll, join2, Phone, synced, TestHost, until, type Json } from "./clusterHosts";

const hosts: TestHost[] = [];
async function host(name: string): Promise<TestHost> {
  const h = new TestHost(name);
  h.adoption = { address: () => h.base };
  hosts.push(h);
  return h.start();
}

/** The app on the phone: its own key signs in, its Face ID key (`face`) approves. */
class App {
  constructor(readonly saved: ClusterPairing, readonly face: Phone) {}
  static async pair(h: TestHost, face: Phone): Promise<App> {
    let saved: ClusterPairing | null = null;
    const client = new ClusterClient(null, {
      server: { name: h.name, url: `${h.base}/`, directAddress: "", tailscaleOnly: false }, token: h.server.token, name: "Phone",
      send: (a, r, ms) => sendOverHTTPS((a.route as { origin: string }).origin, r, fetch, { headersTimeoutMs: ms ?? 5_000 }), save: (p) => { saved = p; }, onRoute: () => undefined,
    });
    expect((await client.request({ method: "GET", path: "/api/v1/ready", headers: { authorization: "x" } })).status).toBe(200);
    await client.settled();
    return new App(saved!, face);
  }
  async signIn(h: TestHost): Promise<Json> {
    const c = (await post(h, "/api/v1/clients/challenge", {})).body, s = this.saved;
    const text = clientSessionText({ cluster: s.cluster, member: h.name, client: s.client, challenge: c.challenge });
    const signature = nodeSign("sha256", Buffer.from(text), { key: createPrivateKey({ key: Buffer.from(s.privateKey, "base64"), format: "der", type: "pkcs8" }), dsaEncoding: "ieee-p1363" }).toString("base64");
    const r = await post(h, "/api/v1/clients/session", { client: s.client, challenge: c.challenge, signature });
    expect(r.status).toBe(200);
    return r.body;
  }
  signed(p: Json, change: Partial<Promotion> = {}, by: Phone = this.face): Json {
    const next = { ...p, ...change } as Promotion;
    return { promotion: { ...next, signature: by.sign(promotionText(next)) } };
  }
}
async function post(h: TestHost, path: string, body: Json, token = ""): Promise<{ status: number; body: Json }> {
  const res = await fetch(`${h.base}${path}`, { method: "POST", headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
  return { status: res.status, body: (await res.json()) as Json };
}
const ASK = "/api/v1/cluster/takeover", APPROVE = `${ASK}/approve`;
const cli = async (h: TestHost, args: string[], answer: string) => {
  const io = h.cliIO({ prompt: async () => answer });
  expect([await h.cli(args, io), io.errors]).toEqual([0, []]);
};
/** desk-a coordinates, desk-b keeps a copy, and the phone may approve. */
async function pair(): Promise<{ a: TestHost; b: TestHost; app: App }> {
  const a = await host("desk-a"), b = await host("desk-b");
  await join2(b, a);
  const face = await enroll(a);
  await cli(a, ["standby", "desk-b"], "desk-b");
  const app = await App.pair(a, face);
  await synced(b);
  return { a, b, app };
}

it("a device signs its answer to an app that asks which one it is", async () => {
  await cryptoReady();
  const { a, b, app } = await pair(), c = (await post(b, "/api/v1/clients/challenge", {})).body, s = app.saved, nonce = "n".repeat(32);
  const key = { key: createPrivateKey({ key: Buffer.from(s.privateKey, "base64"), format: "der", type: "pkcs8" }), dsaEncoding: "ieee-p1363" as const };
  const signature = nodeSign("sha256", Buffer.from(clientSessionText({ cluster: s.cluster, member: "desk-b", client: s.client, challenge: c.challenge })), key).toString("base64");
  const { said, signature: by } = (await post(b, "/api/v1/clients/session", { client: s.client, challenge: c.challenge, signature, nonce })).body;
  const answer = { cluster: s.cluster, member: "desk-b", client: s.client, nonce, said };
  expect((JSON.parse(said) as Json).member).toBe("desk-b");
  for (const [change, good] of [[{}, true], [{ said: `${said} ` }, false], [{ nonce: "m".repeat(32) }, false], [{ member: "desk-a" }, false], [{ client: "app:other" }, false]] as const) {
    expect(verify(clientAnswerText({ ...answer, ...change }), by, a.kernel.device("desk-b")!.publicKey)).toBe(good);
  }
}, 60_000);

describe("a phone lets the standby take over", () => {
  beforeAll(cryptoReady);
  afterEach(async () => {
    for (const h of hosts.splice(0)) await h.stop().catch(() => undefined);
  });

  it("offers it only while the main device is gone, and only to a phone that may approve", async () => {
    const { a, b, app } = await pair();
    await until(() => b.cluster.member.copy.position, "desk-b has a copy");
    const calm = await app.signIn(b), main = await app.signIn(a);
    expect([calm.takeover, calm.knows, calm.proof, main.takeover, main.knows]).toEqual([undefined, undefined, undefined, undefined, { epoch: a.cluster.kernel()!.epoch, revoked: [], keys: Object.fromEntries([a, b].map((h) => [h.name, a.cluster.kernel()!.device(h.name)!.publicKey])) }]);
    expect((await post(b, ASK, { signerId: app.face.id }, calm.pass)).body).toMatchObject({ code: "reachable", error: "desk-b still reaches desk-a, so nothing has to take over." });
    expect((await post(a, ASK, { signerId: app.face.id }, main.pass)).body.code).toBe("coordinates");
    expect((await post(b, ASK, { signerId: app.face.id })).status).toBe(401);

    await a.kill();
    const offered = await until(async () => { const s = await app.signIn(b); return s.takeover && s; }, "desk-b offers itself");
    expect(offered.takeover).toEqual({ from: "desk-a", fromName: "desk-a" });
    // Long after the coordinator was last heard this device takes nothing else from the phone.
    (b.cluster.member as unknown as { heardAt: number }).heardAt -= CUT_OFF_MS + 1;
    expect((await fetch(`${b.base}/api/v1/ready`, { headers: { authorization: `Bearer ${offered.pass}` } })).status).toBe(503);
    const stranger = await post(b, ASK, { signerId: new Phone().id }, offered.pass);
    expect([stranger.status, stranger.body.code, stranger.body.error]).toEqual([403, "bad-approver", expect.stringContaining("cantrip cluster promote")]);
    const asked = await post(b, ASK, { signerId: app.face.id }, offered.pass);
    expect([asked.status, asked.body.name, asked.body.fromName]).toEqual([200, "desk-b", "desk-a"]);

    // Every other signature changes nothing.
    const p = asked.body.promotion as Json, no = async (body: Json) => (await post(b, APPROVE, body, offered.pass)).body.code;
    expect(await no({ promotion: p })).toBe("bad-request");
    expect(await no({ promotion: { ...p, signature: "" } })).toBe("bad-signature");
    expect(await no(app.signed(p, {}, new Phone()))).toBe("bad-signature");
    expect(await no({ promotion: { ...app.signed(p).promotion, membershipEpoch: p.membershipEpoch + 1 } })).toBe("bad-signature");
    expect(await no(app.signed(p, { deviceId: "desk-c" }))).toBe("mismatch");
    expect(await no(app.signed(p, { expiresAt: Date.now() - 1 }))).toBe("expired");
    expect(await no(app.signed(p, { signerId: "desk-b" }))).toBe("bad-approver");
    expect((await post(b, APPROVE, app.signed(p))).status).toBe(401);
    expect([b.cluster.kernel(), b.cluster.member.membership()?.cluster?.coordinatorId]).toEqual([null, "desk-a"]);

    const from = Date.now(), done = await post(b, APPROVE, app.signed(p), offered.pass);
    expect([done.status, done.body.message]).toEqual([200, "desk-b coordinates now. desk-a joins again as the standby when it is back."]);
    expect([b.kernel.coordinatorId, coordinatorEpoch(b.kernel), standbyId(b.kernel), b.cluster.member.membership()]).toEqual(["desk-b", 2, "desk-a", null]);
    const next = await app.signIn(b);
    expect([next.leads, next.epoch, next.takeover]).toEqual([true, 2, undefined]);
    expect((await fetch(`${b.base}/api/v1/ready`, { headers: { authorization: `Bearer ${next.pass}` } })).status).toBe(200);
    expect(Date.now() - from).toBeLessThan(60_000);
    // The same approval again finds nothing to do.
    expect((await post(b, APPROVE, app.signed(p), next.pass)).body.code).toBe("coordinates");

    // desk-a comes back, hears of it, and is the standby.
    await a.start();
    await until(() => a.cluster.member.membership()?.cluster?.coordinatorId === "desk-b", "desk-a steps down");
  }, 60_000);

  it("lets the owner choose the standby and take over in the windows of both devices", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    await synced(b);
    const act = (h: TestHost, action: string, local = true) => h.request({ action }, { local });
    expect((await a.fields(true))["cluster.succession"].value).toBe("The cluster waits for it. Make another device the standby, on its page here");
    expect([(await a.fields())["cluster.standby.desk-b"].readOnlyReason, (await act(a, "cluster.standby.desk-b", false)).status]).toEqual(["Do this once on desk-a.", 403]);
    a.answer = "refused" as never;
    expect([(await act(a, "cluster.standby.desk-b")).status, standbyId(a.kernel)]).toEqual([403, null]);
    a.answer = "verified";
    expect((await act(a, "cluster.standby.desk-b")).status).toBe(200);
    expect(standbyId(a.kernel)).toBe("desk-b");
    await synced(b);
    await until(async () => (await a.fields(true))["cluster.succession"].value === "desk-b has a copy, and you let it take over", "the page says so");
    expect((await b.fields(true))["cluster.takeOver"]).toBeUndefined();
    expect((await act(b, "cluster.takeOver")).status).toBe(409);
    expect((await act(a, "cluster.standbyOff")).status).toBe(200);
    expect(standbyId(a.kernel)).toBeNull();
    expect((await act(a, "cluster.standby.desk-b")).status).toBe(200);
    await synced(b);
    await until(() => b.cluster.member.copy.position, "desk-b has a copy again");

    await a.kill();
    const button = await until(async () => (await b.fields(true))["cluster.takeOver"], "desk-b offers itself");
    expect([button.label, button.signed]).toEqual(["Take Over From desk-a…", { kind: "takeOver", name: "desk-a", host: "desk-b", byHost: true }]);
    expect((await b.fields())["cluster.takeOver"]).toMatchObject({ type: "info" });
    expect((await act(b, "cluster.takeOver", false)).status).toBe(403);
    b.answer = "refused" as never;
    expect([(await act(b, "cluster.takeOver")).status, b.cluster.kernel()]).toEqual([403, null]);
    b.answer = "verified";
    expect((await act(b, "cluster.takeOver")).status).toBe(200);
    expect([b.kernel.coordinatorId, coordinatorEpoch(b.kernel), b.asked.at(-1)]).toEqual(["desk-b", 2, "Take over from desk-a"]);
  }, 60_000);

  it("keeps a removal that only the phone had heard of", async () => {
    const { a, b, app } = await pair();
    // Another paired phone, with alerts, is lost.
    const lost = await App.pair(a, new Phone()), alerts = { installationID: "00000000-0000-4000-8000-000000000001".toUpperCase(), serverID: "00000000-0000-4000-8000-000000000002".toUpperCase(), deviceToken: "ab".repeat(32), environment: "production" as const, topic: "com.example.agent", mark: "0123456789abcdef", inputNeeded: true };
    setClientPush(a.kernel, lost.saved.client, alerts);
    const lostKey = clientsOf(a.kernel).find((c) => c.id === lost.saved.client)!.publicKey;
    a.cluster.clients.changed();
    await until(() => logHead(a.kernel)?.seq === b.cluster.member.copy.position?.seq, "desk-b's copy has the lost phone");
    const old = (await app.signIn(a)).knows as Json, digest = (await app.signIn(a)).digest;
    await until(() => b.cluster.member.copy.position, "desk-b has a copy");
    // desk-a goes on without its standby, removes a device, and is lost before the copy has it.
    const spare = generateDeviceKey();
    await a.kill();
    const offered = await until(async () => { const s = await app.signIn(b); return s.takeover && s; }, "desk-b offers itself");
    const p = (await post(b, ASK, { signerId: app.face.id }, offered.pass)).body.promotion as Json;
    const revoked = [...p.revoked, { deviceId: "desk-x", publicKey: spare.publicKey }, { deviceId: lost.saved.client, publicKey: lostKey }];
    const done = await post(b, APPROVE, app.signed(p, { membershipEpoch: old.epoch + 5, revoked }), offered.pass);
    expect(done.status).toBe(200);
    expect(b.kernel.isKeyRevoked(spare.publicKey)).toBe(true);
    expect([clientPush(b.kernel).size, b.kernel.db.prepare("SELECT COUNT(*) AS n FROM clients WHERE push IS NOT NULL").get(), !!clientsOf(b.kernel).find((c) => c.id === lost.saved.client)!.revokedAt]).toEqual([0, { n: 0 }, true]);
    expect(b.kernel.epoch).toBeGreaterThan(old.epoch + 5);
    // Every removal changes what an app compares, so that it signs in again and hears of it.
    expect((await app.signIn(b)).digest).not.toBe(digest);
    expect((await app.signIn(b)).knows.revoked).toContainEqual({ deviceId: "desk-x", publicKey: spare.publicKey });
  }, 60_000);
});
