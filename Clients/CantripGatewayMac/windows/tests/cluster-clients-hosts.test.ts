// Paired clients with a key of their own, over real hosts: a pairing from before the coordinator was lost works on the
// next one, one client is removed while the others go on, and nobody enrols or signs in with something else's proof.
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady } from "../src/main/host/cluster/crypto";
import { clientSessionText, clientsOf, CUT_OFF_MS, tokenGrant } from "../src/main/host/cluster/clients";
import { ClusterClient, type Access, type ClusterPairing } from "../src/main/clusterClient";
import { sendOverHTTPS, sendOverPSK, type HostRequest, type HostResponse } from "../src/main/transport";
import { join2, Phone, synced, TestHost, until, type Json } from "./clusterHosts";

const hosts: TestHost[] = [];
async function host(name: string, config: Json = {}): Promise<TestHost> {
  const h = new TestHost(name);
  h.adoption = { address: () => h.base };
  h.voter = { binary: process.execPath, address: "192.0.2.1:7788" };
  hosts.push(h);
  return h.start(config);
}
/** The app on another PC, paired with `h` by its token. */
class App {
  saved: ClusterPairing | null = null;
  routes: string[] = [];
  used: Access[] = [];
  client: ClusterClient;
  /** As the pairing link had them. */
  readonly token: string;
  private readonly address;
  constructor(h: TestHost, readonly name: string, over: { direct?: string } = {}) {
    this.token = h.server.token;
    this.address = { name: h.name, url: over.direct ? "" : `${h.base}/`, directAddress: over.direct ?? "", tailscaleOnly: false };
    this.client = this.open();
  }
  open(): ClusterClient {
    return new ClusterClient(structuredClone(this.saved), {
      server: this.address, token: this.token, name: this.name,
      send: (a, r, ms) => {
        this.used.push(a);
        return a.route.kind === "direct" ? sendOverPSK(a.route, a.psk.secret, r, { pskIdentity: a.psk.identity, connectTimeoutMs: 1_000, idleTimeoutMs: ms }) : sendOverHTTPS(a.route.origin, r, fetch, { headersTimeoutMs: ms ?? 5_000 });
      },
      save: (p) => { this.saved = structuredClone(p); },
      onRoute: (_route, device) => { this.routes.push(device ?? "home"); },
    });
  }
  ask(path = "/api/v1/ready", method = "GET", body?: Json): Promise<HostResponse> {
    const request: HostRequest = { method, path, headers: { authorization: "Bearer page", "content-type": "application/json" }, ...(body ? { body: Buffer.from(JSON.stringify(body)) } : {}) };
    return this.client.request(request);
  }
  async status(path?: string, method?: string, body?: Json): Promise<number | string> {
    try { return (await this.ask(path, method, body)).status; } catch (e) { return (e as Error).message; }
  }
}
async function paired(h: TestHost, name: string, over = {}): Promise<App> {
  const app = new App(h, name, over);
  expect(await app.status()).toBe(200);
  await app.client.settled();
  expect(app.saved).not.toBeNull();
  return app;
}
async function run(h: TestHost, args: string[], answer = ""): Promise<{ status: number; text: string }> {
  const io = h.cliIO({ prompt: async () => answer });
  const status = await h.cli(args, io);
  return { status, text: [...io.lines, ...io.errors].join("\n") };
}
const post = async (h: TestHost, path: string, body: Json, token = ""): Promise<{ status: number; body: Json }> => {
  const res = await fetch(`${h.base}${path}`, { method: "POST", headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) }, body: JSON.stringify(body) });
  return { status: res.status, body: (await res.json()) as Json };
};
/** What the tab list says to apps that wait for it before they make a key of their own. */
const offers = async (h: TestHost): Promise<unknown> => {
  const res = await fetch(`${h.base}/api/v1/sessions`, { headers: { authorization: `Bearer ${h.server.token}` } });
  expect(res.status).toBe(200);
  return ((await res.json()) as Json).clusterClients;
};
const remove = (h: TestHost, id: string) => h.request({ action: `cluster.unpair.${id}` }, { local: true });

describe("paired clients of a cluster", () => {
  beforeAll(cryptoReady);
  afterEach(async () => {
    for (const h of hosts.splice(0)) await h.stop().catch(() => undefined);
  });

  it("changes nothing on a single device", async () => {
    const a = await host("desk-a"), app = new App(a, "Laptop");
    expect(await app.status()).toBe(200);
    await app.client.settled();
    expect([app.saved, a.cluster]).toEqual([null, null]);
    expect(await offers(a)).toBeUndefined();
    expect((await post(a, "/api/v1/clients/challenge", {})).status).toBe(404);
    expect((await post(a, "/api/v1/clients", {})).status).toBe(401);
    expect(a.cluster).toBeNull();
  });

  it("follows the device that takes over, with the pairing from before, and stays with it", async () => {
    const a = await host("desk-a"), b = await host("desk-b"), c = await host("desk-c");
    await join2(b, a);
    await join2(c, a);
    expect([await offers(a), await offers(b)]).toEqual([true, undefined]);
    const app = await paired(a, "Laptop"), there = await paired(c, "Kitchen");
    expect([app.saved!.main, there.saved!.main]).toEqual([true, false]);
    expect((await run(a, ["standby", "desk-b"], "desk-b")).text).toContain("keeps a copy");
    await synced(b);
    await until(() => b.cluster.member.membership()!.clients?.length === 2, "desk-b knows both clients");
    await new Promise((r) => setTimeout(r, 500));
    // A client that paired with one member only isn't let in by the others.
    expect(await there.status()).toBe(200);

    await a.kill();
    expect(await app.status("/api/v1/sessions", "POST", {})).not.toBe(200);
    const from = Date.now();
    const taken = await run(b, ["promote"], "take over");
    expect([taken.status, taken.text]).toEqual([0, expect.stringContaining("coordinates desk-a now")]);
    while ((await app.status()) !== 200) {
      if (Date.now() - from > 60_000) throw new Error("the client never reached desk-b");
      await new Promise((r) => setTimeout(r, 100));
    }
    expect(Date.now() - from).toBeLessThan(60_000);
    expect([app.saved!.at, app.saved!.epoch, app.client.device, app.routes.at(-1)]).toEqual(["desk-b", 2, "desk-b", "desk-b"]);
    expect(await there.status()).toBe(200);
    // The app was closed and opens again.
    app.client = app.open();
    expect(await app.status()).toBe(200);
    expect(app.used.at(-1)!.route).toMatchObject({ origin: `${b.base}/` });

    // desk-a comes back and says it coordinates until it has stepped down: that is older, so nobody goes back to it.
    await a.start();
    for (let i = 0; i < 20; i++) {
      expect(await app.status()).toBe(200);
      await new Promise((r) => setTimeout(r, 50));
    }
    expect(app.saved!.at).toBe("desk-b");
  }, 90_000);

  it("moves on by itself when another device takes over while the first still runs", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    await run(a, ["standby", "desk-b"], "desk-b");
    const app = await paired(a, "Laptop");
    await synced(b);
    await new Promise((r) => setTimeout(r, 1_000));
    expect((await run(b, ["promote"], "take over")).status).toBe(0);
    const from = Date.now();
    while (app.saved!.at !== "desk-b") {
      expect(await app.status()).toBe(200);
      await app.client.settled();
      if (Date.now() - from > 15_000) throw new Error("the client never followed");
      await new Promise((r) => setTimeout(r, 250));
    }
    console.log(`followed a live hand-over in ${Date.now() - from} ms`);
  }, 60_000);

  it("answers the page of another device of the cluster, and no other page", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    const page = (h: TestHost, origin: string, method = "OPTIONS") => fetch(`${h.base}/api/v1/clients/challenge`, { method, headers: { origin, ...(method === "POST" ? { "content-type": "application/json" } : {}) }, ...(method === "POST" ? { body: "{}" } : {}) });
    const allowed = (r: Response) => r.headers.get("access-control-allow-origin");
    expect(allowed(await page(a, a.base))).toBeNull(); // A single device names nobody.
    await join2(b, a);
    await until(() => (b.cluster.member.membership()!.hosts?.filter((h) => h.url).length ?? 0) > 1, "desk-b knows both addresses");
    for (const h of [a, b]) {
      const other = h === a ? b.base : a.base, first = await page(h, other), then = await page(h, other, "POST");
      expect([first.status, allowed(first), allowed(then), then.status]).toEqual([200, other, other, 200]);
      expect(first.headers.get("access-control-allow-headers")).toContain("Authorization");
      expect(then.headers.get("access-control-expose-headers")).toContain("X-Cantrip-Coordinator");
      for (const stranger of ["https://example.com", "null", other.replace("127.0.0.1", "localhost"), `${other}.example.com`]) {
        expect([allowed(await page(h, stranger)), allowed(await page(h, stranger, "POST"))]).toEqual([null, null]);
      }
    }
  });

  it("removes one client everywhere and leaves the others connected", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const lost = await paired(a, "Old phone"), kept = await paired(a, "Laptop"), old = a.server.token, theirs = b.server.token;
    await synced(b);
    const s = lost.saved!;
    const c = (await post(b, "/api/v1/clients/challenge", {})).body;
    const key = await import("node:crypto");
    const sign = (text: string) => key.sign("sha256", Buffer.from(text), { key: key.createPrivateKey({ key: Buffer.from(s.privateKey, "base64"), format: "der", type: "pkcs8" }), dsaEncoding: "ieee-p1363" }).toString("base64");
    const onB = await post(b, "/api/v1/clients/session", { client: s.client, challenge: c.challenge, signature: sign(clientSessionText({ cluster: s.cluster, member: "desk-b", client: s.client, challenge: c.challenge })) });
    expect(onB.status).toBe(200);
    const ready = (h: TestHost, pass: string) => fetch(`${h.base}/api/v1/ready`, { headers: { authorization: `Bearer ${pass}` } }).then((r) => r.status);
    expect(await ready(b, onB.body.pass)).toBe(200);

    const shown = await a.fields(true);
    expect(shown[`cluster.client.${s.client}`]).toMatchObject({ label: "Old phone" });
    // Not without the owner: another client, or the token alone, can't.
    expect((await a.request({ action: `cluster.unpair.${s.client}` })).status).not.toBe(200);
    expect(clientsOf(a.kernel).every((x) => !x.revokedAt)).toBe(true);
    const open = await fetch(`${a.base}/api/v1/ready`, { headers: { authorization: `Bearer ${old}` } });
    expect(open.status).toBe(200);
    const done = await remove(a, s.client);
    expect([done.status, done.body.result?.message]).toEqual([200, expect.stringContaining("These were paired with the same code: Laptop.")]);
    expect(a.server.token).not.toBe(old);
    expect(await ready(a, old)).toBe(401);
    expect(await lost.status()).toBe(401);
    expect(await kept.status()).toBe(200);
    await synced(b);
    expect(await ready(b, onB.body.pass)).toBe(401);
    expect(b.server.token).toBe(theirs); // It never knew that one.
    // Its key is refused for good, even with a good token.
    const again = (await post(a, "/api/v1/clients/challenge", {})).body;
    expect((await post(a, "/api/v1/clients/session", { client: s.client, challenge: again.challenge, signature: "" })).body.code).toBe("revoked");
  }, 60_000);

  it("replaces the pairing token of the member a removed client had paired with", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const lost = await paired(b, "Old phone"), before = b.server.token, main = a.server.token;
    expect(lost.saved!.main).toBe(false);
    // Paired with desk-b only: desk-a doesn't let it in.
    const id = lost.saved!.client, c = (await post(a, "/api/v1/clients/challenge", {})).body;
    expect((await post(a, "/api/v1/clients/session", { client: id, challenge: c.challenge, signature: "" })).body.code).toBe("elsewhere");
    expect((await remove(a, id)).status).toBe(200);
    await synced(b);
    expect(b.server.token).not.toBe(before);
    expect(a.server.token).toBe(main);
    expect(await lost.status()).toBe(401);
  }, 60_000);

  it("takes no proof that is forged, old, or meant for another device", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const app = await paired(a, "Laptop"), s = app.saved!;
    await synced(b);
    const key = await import("node:crypto");
    const sign = (text: string) => key.sign("sha256", Buffer.from(text), { key: key.createPrivateKey({ key: Buffer.from(s.privateKey, "base64"), format: "der", type: "pkcs8" }), dsaEncoding: "ieee-p1363" }).toString("base64");
    const fresh = async (h: TestHost) => String((await post(h, "/api/v1/clients/challenge", {})).body.challenge);
    const session = (h: TestHost, challenge: string, member: string, signature?: string) => post(h, "/api/v1/clients/session", { client: s.client, challenge, signature: signature ?? sign(clientSessionText({ cluster: s.cluster, member, client: s.client, challenge })) });
    const good = await fresh(a);
    expect((await session(a, good, "desk-a")).status).toBe(200);
    expect((await session(a, good, "desk-a")).body.code).toBe("challenge"); // Used once.
    expect((await session(a, await fresh(b), "desk-a")).body.code).toBe("challenge"); // Another device's.
    expect((await session(a, await fresh(a), "desk-b")).body.code).toBe("bad-signature");
    expect((await session(a, await fresh(a), "desk-a", new Phone().sign("x"))).body.code).toBe("bad-signature");
    expect((await session(a, "0.x.y", "desk-a")).body.code).toBe("challenge");
    // The pairing token is needed to enrol, and the key has to sign for itself.
    expect((await post(a, "/api/v1/clients", { challenge: await fresh(a) })).status).toBe(401);
    const thief = new Phone();
    const forged = await post(a, "/api/v1/clients", { name: "Laptop", kind: "phone", publicKey: clientsOf(a.kernel)[0].publicKey, challenge: await fresh(a), signature: thief.sign("x") }, a.server.token);
    expect([forged.status, forged.body.code]).toEqual([403, "bad-signature"]);
    // A pass enrols nobody and never sees a pairing token.
    const pass = (await session(a, await fresh(a), "desk-a")).body.pass as string;
    expect((await post(a, "/api/v1/clients", {}, pass)).status).toBe(401);
    const rotate = await fetch(`${a.base}/api/v1/settings`, { method: "POST", headers: { authorization: `Bearer ${pass}`, "content-type": "application/json" }, body: JSON.stringify({ action: "rotatePairingToken" }) });
    expect([rotate.status, (await rotate.text()).includes(a.server.token)]).toEqual([403, false]);
    expect(JSON.stringify(clientsOf(a.kernel))).not.toContain(a.server.token);
    expect(clientsOf(a.kernel)[0].via).toEqual([{ member: "desk-a", grant: tokenGrant(a.server.token) }]);
  }, 60_000);

  it("stops taking the cluster's clients on a device that is cut off, except its own", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const app = await paired(a, "Laptop"), own = await paired(b, "Kitchen");
    await synced(b);
    await a.kill();
    const clients = b.cluster.clients, member = b.cluster.member as unknown as { heardAt: number };
    const signIn = async () => {
      const m = b.cluster.member.membership()!, c = clients.challenge() as Json;
      const key = await import("node:crypto");
      const signature = key.sign("sha256", Buffer.from(clientSessionText({ cluster: m.clusterId, member: "desk-b", client: app.saved!.client, challenge: c.challenge })), { key: key.createPrivateKey({ key: Buffer.from(app.saved!.privateKey, "base64"), format: "der", type: "pkcs8" }), dsaEncoding: "ieee-p1363" }).toString("base64");
      return String((clients.session({ client: app.saved!.client, challenge: c.challenge, signature }) as Json).pass);
    };
    const get = (path: string, pass: string) => fetch(`${b.base}${path}`, { headers: { authorization: `Bearer ${pass}` } }).then((r) => r.status);
    const pass = await signIn();
    expect(await get("/api/v1/ready", pass)).toBe(200);
    member.heardAt -= CUT_OFF_MS + 1;
    expect(await get("/api/v1/ready", pass)).toBe(503);
    expect([await get("/api/v1/cluster/status", pass), await get("/api/v1/cluster/members", await signIn())]).toEqual([200, 200]);
    expect(await own.status()).toBe(200);
  }, 60_000);

  it("uses the client's own key on the LAN port, which ends with it", async () => {
    const a = await host("desk-a", { remoteAccessEnabled: true, lanPort: 0 }), b = await host("desk-b", { remoteAccessEnabled: true, lanPort: 0 });
    a.adoption = b.adoption = {};
    await join2(b, a);
    const port = (h: TestHost) => (h.server as unknown as { actualLANPort: number }).actualLANPort;
    const app = await paired(a, "Laptop", { direct: `127.0.0.1:${port(a)}` });
    await synced(b);
    await until(async () => {
      b.cluster.member.probeSoon();
      await synced(b);
      const k = a.cluster.clients.members(app.saved!.client).members as Json[];
      return k.every((m) => m.lan);
    }, "both LAN keys");
    expect(await app.status()).toBe(200);
    expect(app.used.at(-1)!.psk.identity).toBe(`cantrip-client-v1:${app.saved!.client}`);
    const lan = b.cluster.clients.lanSecret(app.saved!.client)!;
    const hello = (secret: string, id = app.saved!.client) => sendOverPSK({ host: "127.0.0.1", port: port(b) }, secret, { method: "GET", path: "/api/v1/ready", headers: {} }, { pskIdentity: `cantrip-client-v1:${id}` }).then((r) => r.status, () => "refused");
    expect([await hello(lan), await hello("x".repeat(43)), await hello(lan, "app:0")]).toEqual([401, "refused", "refused"]);
    await remove(a, app.saved!.client);
    await synced(b);
    expect(await hello(lan)).toBe("refused");
  }, 60_000);

  it("brings no removed client back from a device that missed the removal", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const app = await paired(a, "Old phone"), id = app.saved!.client, k = clientsOf(a.kernel)[0];
    await synced(b);
    // desk-b heard of a removal that this coordinator never got.
    const m = b.cluster.member as unknown as { save(x: unknown): void; membership(): Json };
    m.save({ ...m.membership(), revoked: [k.publicKey] });
    await synced(b);
    expect(clientsOf(a.kernel).find((x) => x.id === id)!.revokedAt).not.toBeNull();
    expect(await app.status()).toBe(401);
  }, 60_000);
});
