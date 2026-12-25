// The Windows app's choice of a device in a cluster, against devices that answer as told (clusterClient.ts).
// Regenerate the grants both hosts and the iPhone app check with CANTRIP_WRITE_CLUSTER_FIXTURES=1.
import { generateKeyPairSync, sign as nodeSign } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { ClusterClient, type ClusterPairing } from "../src/main/clusterClient";
import { clientAnswerText, clientEnrollText, clientId, clientSessionText, tokenGrant } from "../src/main/host/cluster/clients";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { mayCoordinate, promotionText, roleGrantText, type Promotion, type RoleGrant } from "../src/main/host/cluster/leader";
import { approverText } from "../src/main/host/cluster/protocol";
import { TransportError, type HostRequest } from "../src/main/transport";

interface Device { id: string; epoch: number; leader: string; leads: boolean; up: boolean; url?: string; may?: string[]; revoked?: string[]; list?: number; proof?: unknown[]; /** Whose key it has. */ signs?: string }
await cryptoReady();
const keys = Object.fromEntries(["desk-a", "desk-b", "desk-c", "desk-d"].map((id) => [id, generateDeviceKey()]));
/** `signer` lets `id` coordinate, in the member list numbered `epoch`. */
function grant(id: string, signer: string, epoch: number, key = keys[signer]): RoleGrant {
  const g = { deviceId: id, publicKey: keys[id].publicKey, roles: ["coordinator", "runner"] as RoleGrant["roles"], epoch, signerId: signer, signature: "" };
  return { ...g, signature: sign(roleGrantText(g, "c"), key.secretKey) };
}
/** `lost`: the answer never came back, though the device may have done what was asked. */
function cluster(devices: Device[], lost: { requestSent: boolean } = { requestSent: false }) {
  const calls: string[] = [];
  let saved: ClusterPairing | null = null;
  const url = (d: Device) => d.url ?? `https://${d.id}.example.ts.net/`;
  const reply = (status: number, body: unknown, headers = {}) => ({ status, headers, body: Buffer.from(JSON.stringify(body)) });
  const client = () => new ClusterClient(structuredClone(saved), {
    server: { name: "desk-a", url: url(devices[0]), directAddress: "", tailscaleOnly: false }, token: "t".repeat(40), name: "Laptop",
    save: (p) => { saved = structuredClone(p); }, onRoute: () => undefined,
    send: async (access, request) => {
      const origin = access.route.kind === "direct" ? "" : access.route.origin, d = devices.find((x) => url(x) === origin);
      const what = `${d?.id ?? origin} ${request.method} ${request.path}`;
      if (!request.path.includes("clients")) calls.push(what);
      if (!d?.up) throw new TransportError("away", request.path.includes("clients") ? false : lost.requestSent, "connect");
      const members = devices.map((x) => ({ id: x.id, name: x.id, url: url(x), direct: [] }));
      if (request.path.endsWith("challenge")) return reply(200, { cluster: "c", member: d.id, challenge: "x" });
      if (request.path.endsWith("/clients")) return reply(200, { client: "app:1", cluster: "c", member: d.id, main: true });
      const signed = (body: object) => {
        const { client, nonce } = JSON.parse(String(request.body)) as { client: string; nonce: string }, said = JSON.stringify(body);
        return reply(200, { said, signature: sign(clientAnswerText({ cluster: "c", member: d.id, client, nonce, said }), keys[d.signs ?? d.id].secretKey) });
      };
      if (request.path.endsWith("session")) return signed({ pass: `pass-${d.id}`, seconds: 3600, epoch: d.epoch, leader: d.leader, leads: d.leads, digest: "d", members, ...(d.leads ? { proof: d.proof ?? [], knows: { epoch: d.list ?? 5, revoked: (d.revoked ?? []).map((id) => ({ deviceId: id, publicKey: publicKeyOf(id) })), keys: Object.fromEntries((d.may ?? ["desk-a", "desk-b"]).map((id) => [id, keys[id].publicKey])) } } : {}) });
      return reply(200, { by: d.id }, { "x-cantrip-coordinator": `${d.epoch};${d.leader};d` });
    },
  });
  return { calls, client, saved: () => saved };
}
const publicKeyOf = (id: string): string => (id === "phone" ? phone.publicKey : keys[id].publicKey);
/** A paired phone's own key is P-256, a device's is Ed25519. */
const phonePair = generateKeyPairSync("ec", { namedCurve: "P-256" }), phoneJwk = phonePair.publicKey.export({ format: "jwk" });
const phone = {
  publicKey: Buffer.concat([Buffer.from([4]), Buffer.from(phoneJwk.x!, "base64url"), Buffer.from(phoneJwk.y!, "base64url")]).toString("base64"),
  sign: (text: string) => nodeSign("sha256", Buffer.from(text), { key: phonePair.privateKey, dsaEncoding: "ieee-p1363" }).toString("base64"),
};
type GrantCase = [why: string, proof: unknown[], follows: boolean, revoked?: string[]];
/** desk-b wants to be believed by an app that knows desk-a and the member list numbered 5. */
function grantCases(): GrantCase[] {
  const approver = { id: "client:phone", name: "Phone", publicKey: phone.publicKey, nonce: "n", signerId: "desk-a", signature: "" };
  approver.signature = sign(approverText(approver), keys["desk-a"].secretKey);
  const byPhone = { ...grant("desk-b", "desk-a", 5), signerId: "client:phone", signature: "" }, good = grant("desk-b", "desk-a", 5);
  byPhone.signature = phone.sign(roleGrantText(byPhone, "c"));
  const member = { ...good, roles: ["runner"] as typeof good.roles };
  member.signature = sign(roleGrantText(member, "c"), keys["desk-a"].secretKey);
  return [
    ["the coordinator let it", [{ grant: good }], true],
    ["a phone that the coordinator added let it", [{ grant: byPhone, approver }], true],
    ["the one before it did", [{ grant: grant("desk-c", "desk-a", 6) }, { grant: grant("desk-b", "desk-c", 7) }], true],
    ["nothing shown", [], false],
    ["from before: the coordinator didn't name it any more", [{ grant: grant("desk-b", "desk-a", 4) }], false],
    ["by its own word", [{ grant: grant("desk-b", "desk-b", 5) }], false],
    ["signed with another key", [{ grant: grant("desk-b", "desk-a", 5, keys["desk-c"]) }], false],
    ["a grant for another device", [{ grant: grant("desk-c", "desk-a", 5) }], false],
    ["without the right to coordinate", [{ grant: { ...good, roles: ["runner"] } }], false],
    ["let in as an ordinary member", [{ grant: member }], false],
    ["changed afterwards", [{ grant: { ...good, epoch: 9 } }], false],
    ["by a phone nobody added", [{ grant: byPhone, approver: { ...approver, signature: "" } }], false],
    ["it was removed", [{ grant: good }], false, ["desk-b"]],
    ["the phone was removed", [{ grant: byPhone, approver }], false, ["phone"]],
    ["malformed", [null, { grant: 7 }, { grant: good }], false],
  ];
}

const get: HostRequest = { method: "GET", path: "/api/v1/ready", headers: { authorization: "Bearer x" } };
const post: HostRequest = { method: "POST", path: "/api/v1/sessions", headers: { authorization: "Bearer x" }, body: Buffer.from("{}") };
const by = async (c: ClusterClient, r: HostRequest) => (JSON.parse((await c.request(r)).body.toString()) as { by: string }).by;
const pair = (): Device[] => [
  { id: "desk-a", epoch: 1, leader: "desk-a", leads: true, up: true },
  { id: "desk-b", epoch: 1, leader: "desk-a", leads: false, up: true },
];

describe("the Windows app in a cluster", () => {
  it("goes on with the next coordinator, and never back to an older one", async () => {
    const d = pair(), t = cluster(d), c = t.client();
    expect(await by(c, get)).toBe("desk-a");
    await c.settled();
    d[0].up = false;
    await expect(c.request(get)).rejects.toThrow("away"); // Nobody coordinates yet.
    Object.assign(d[1], { epoch: 2, leader: "desk-b", leads: true });
    expect(await by(c, get)).toBe("desk-b");
    expect([t.saved()!.at, t.saved()!.epoch]).toEqual(["desk-b", 2]);
    // desk-a is back and still thinks it coordinates; desk-b is away for a moment.
    d[0].up = true;
    d[1].up = false;
    await expect(c.request(get)).rejects.toThrow("away");
    expect(t.saved()!.at).toBe("desk-b");
    d[1].up = true;
    expect(await by(c, get)).toBe("desk-b");
  });

  it("repeats a read on the next device, but not a change that may have been made", async () => {
    for (const requestSent of [true, false]) {
      const d = pair(), t = cluster(d, { requestSent }), c = t.client();
      await c.request(get);
      await c.settled();
      d[0].up = false;
      Object.assign(d[1], { epoch: 2, leader: "desk-b", leads: true });
      if (requestSent) await expect(c.request(post)).rejects.toThrow("away");
      else expect(await by(c, post)).toBe("desk-b");
      expect(t.calls.filter((x) => x === "desk-b POST /api/v1/sessions")).toHaveLength(requestSent ? 0 : 1);
      expect(await by(c, get)).toBe("desk-b");
    }
  });

  it("believes no device that the coordinator didn't name", async () => {
    const d = [...pair(), { id: "desk-c", epoch: 1, leader: "desk-a", leads: false, up: true }], t = cluster(d), c = t.client();
    await c.request(get);
    await c.settled();
    // desk-c may not take over. It claims to, with the newest epoch, while desk-a is away.
    Object.assign(d[2], { epoch: Number.MAX_SAFE_INTEGER, leader: "desk-c", leads: true, may: ["desk-c"] });
    d[0].up = false;
    await expect(c.request(get)).rejects.toThrow("away");
    expect([t.saved()!.at, t.saved()!.epoch, t.calls.some((x) => x.startsWith("desk-c"))]).toEqual(["desk-a", 1, false]);
    // The one that may is followed, and says who comes after it.
    Object.assign(d[1], { epoch: 2, leader: "desk-b", leads: true, may: ["desk-a"] });
    expect(await by(c, get)).toBe("desk-b");
    expect([t.saved()!.at, t.saved()!.epoch, Object.keys(t.saved()!.knows.keys)]).toEqual(["desk-b", 2, ["desk-a"]]);
  });

  it("believes a device that was let coordinate since it last asked, by the grant alone", async () => {
    for (const [why, proof, follows, revoked] of grantCases()) {
      const d = pair();
      Object.assign(d[0], { may: ["desk-a"], revoked });
      const t = cluster(d), c = t.client();
      await c.request(get);
      await c.settled();
      d[0].up = false;
      Object.assign(d[1], { epoch: 2, leader: "desk-b", leads: true, proof });
      const answer = await by(c, get).catch(() => "nobody");
      expect([why, answer, t.saved()!.at]).toEqual([why, ...(follows ? ["desk-b", "desk-b"] : ["nobody", "desk-a"])]);
    }
  }, 60_000);

  it("uses no device that answers with another key", async () => {
    // desk-c holds desk-b's address and LAN key, and shows desk-b's own grant.
    const d = pair(), t = cluster(d), c = t.client();
    await c.request(get);
    await c.settled();
    d[0].up = false;
    Object.assign(d[1], { epoch: 99, leader: "desk-b", leads: true, signs: "desk-c", proof: [{ grant: grant("desk-b", "desk-a", 5) }] });
    await expect(c.request(get)).rejects.toThrow("away");
    expect([t.saved()!.at, t.saved()!.epoch, t.calls.some((x) => x.startsWith("desk-b"))]).toEqual(["desk-a", 1, false]);
    d[1].signs = undefined;
    expect(await by(c, get)).toBe("desk-b");
    // The device in use too, once its key is known.
    const later = t.client(), before = t.calls.length;
    d[1].signs = "desk-c";
    await expect(later.request(get)).rejects.toThrow();
    expect(t.calls.slice(before)).toEqual([]);
  });

  it("judges the shared grants like the Mac host and the iPhone app do", () => {
    const file = join(__dirname, "../../../../Tests/Fixtures/cluster/grants.json");
    const trusted = { "desk-a": keys["desk-a"].publicKey };
    const p: Promotion = { clusterId: "c", deviceId: "desk-b", publicKey: "k", fromHolder: "desk-a", fromEpoch: 1, toEpoch: 2, membershipEpoch: 5,
      revoked: [{ deviceId: "desk-x", publicKey: "x" }, { deviceId: "desk-c", publicKey: "y" }], nonce: "n", expiresAt: 1_766_300_300_000, signerId: "client:phone", signature: "" };
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1" || !existsSync(file)) {
      const cases = grantCases().map(([why, proof, may, revoked]) => ({ why, proof, may, trusted, revoked: (revoked ?? []).map(publicKeyOf), since: 5 }));
      writeFileSync(file, `${JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-app.test.ts", clusterId: "c", device: "desk-b", cases, promotion: p, promotionText: promotionText(p) }, null, 1)}\n`);
    }
    const shared = JSON.parse(readFileSync(file, "utf8")) as { clusterId: string; device: string; promotionText: string; cases: Array<{ why: string; proof: never[]; may: boolean; trusted: Record<string, string>; revoked: string[]; since: number }> };
    expect(shared.cases.map((c) => [c.why, c.may])).toEqual(grantCases().map(([why, , may]) => [why, may]));
    for (const c of shared.cases) {
      let may = false;
      try { may = mayCoordinate(c.proof, { clusterId: shared.clusterId, trusted: c.trusted, revoked: c.revoked }, c.since).has(shared.device); } catch { /* malformed */ }
      expect([c.why, may]).toEqual([c.why, c.may]);
    }
    expect(promotionText(p)).toBe(shared.promotionText);
    // Two removals made one: it would sign the same.
    const [x, y] = p.revoked, merged = { deviceId: y.deviceId, publicKey: `${y.publicKey},${x.deviceId}|${x.publicKey}` };
    expect(() => promotionText({ ...p, revoked: [merged] })).toThrow("separator");
  });

  it("goes to no address without encryption", async () => {
    const d = pair(), t = cluster([d[0], { ...d[1], url: "http://desk-b.example/" }]), c = t.client();
    await c.request(get);
    await c.settled();
    expect(t.saved()!.members.map((m) => m.url)).toEqual(["https://desk-a.example.ts.net/", ""]);
  });
});

it("signs the texts the Mac host checks (ClusterClientsXCTests has the same values)", () => {
  expect(clientId("a2V5")).toBe("app:aedbcece349eeb048bcf19b4a6ac8e74");
  expect(tokenGrant("example-token")).toBe("4f768d3c398eadfefe951ac2");
  expect(clientEnrollText({ cluster: "c-1", member: "desk-a", name: "Phone", kind: "phone", publicKey: "a2V5", challenge: "1.a.b" })).toBe(
    "cantrip-cluster/client-enroll/v1\ncluster=c-1\nmember=desk-a\nname=Phone\nkind=phone\nkey=a2V5\nchallenge=1.a.b");
  expect(clientSessionText({ cluster: "c-1", member: "desk-a", client: "app:1", challenge: "1.a.b" })).toBe(
    "cantrip-cluster/client-session/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nchallenge=1.a.b");
  expect(clientAnswerText({ cluster: "c-1", member: "desk-a", client: "app:1", nonce: "n", said: "{}" })).toBe(
    "cantrip-cluster/client-answer/v1\ncluster=c-1\nmember=desk-a\nclient=app:1\nnonce=n\nsaid=44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a");
});
