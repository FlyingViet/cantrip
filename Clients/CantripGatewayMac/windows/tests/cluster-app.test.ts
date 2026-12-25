// The Windows app's choice of a device in a cluster, against devices that answer as told (clusterClient.ts).
import { describe, expect, it } from "vitest";
import { ClusterClient, type ClusterPairing } from "../src/main/clusterClient";
import { clientEnrollText, clientId, clientSessionText, tokenGrant } from "../src/main/host/cluster/clients";
import { TransportError, type HostRequest } from "../src/main/transport";

interface Device { id: string; epoch: number; leader: string; leads: boolean; up: boolean; url?: string }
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
      if (request.path.endsWith("session")) return reply(200, { pass: `pass-${d.id}`, seconds: 3600, epoch: d.epoch, leader: d.leader, leads: d.leads, digest: "d", members });
      return reply(200, { by: d.id }, { "x-cantrip-coordinator": `${d.epoch};${d.leader};d` });
    },
  });
  return { calls, client, saved: () => saved };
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
});
