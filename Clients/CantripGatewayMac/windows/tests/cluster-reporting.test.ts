// Which devices report and whom the owner is told about, from the fixture both hosts read, then the same over a
// real coordinator and member: status as text and JSON, one alert per outage, none for a planned restart.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { newOutages, OutageWatch } from "../src/main/host/cluster/outageWatch";
import { approvalText, requestAuthText } from "../src/main/host/cluster/protocol";
import { type Away, checkOutages, LISTEN_EVERY_MS, Listening, type Outages, outageText, outageTitle, reportFields } from "../src/main/host/cluster/reporting";
import { ClusterService } from "../src/main/host/cluster/service";
import { clusterStatus, memberStatus, renderStatus } from "../src/main/host/cluster/status";
import type { Membership } from "../src/main/host/cluster/member";

interface Device { id: string; name: string; state: string; lastSeen: number }
interface Step { at: number; tell: string[]; silent?: string[]; back?: string[]; gap?: string[]; away?: Record<string, Away>; upgrading?: string; restarted?: boolean }
interface Story { name: string; states?: Record<string, string>; steps: Step[] }
const F = JSON.parse(readFileSync(join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "reporting.json"), "utf8")) as {
  t0: number;
  status: Array<{ device: Device; coordinator: string; now: number; state: string; reporting: boolean; lastReportAt: number; lastReport: string }>;
  outages: Story[];
  text: Array<{ devices: Device[]; now: number; title: string; body: string }>;
};
const MIN = 60_000;

/** Plays one story: every device reports until it is silent, and the coordinator looks every 30 seconds. */
function play(s: Story, keepsWhatItTold = true): string[] {
  let saved: Outages = { told: {}, away: {} }, listening = new Listening(F.t0), now = F.t0 - LISTEN_EVERY_MS;
  const silent = new Set<string>(), seen: Record<string, number> = { "desk-a": F.t0, "desk-b": F.t0, nas: F.t0 }, wrong: string[] = [];
  const hear = () => { for (const id of Object.keys(seen)) if (!silent.has(id)) seen[id] = now; };
  const look = (step: Step) => {
    listening.tick(now);
    const devices = Object.keys(seen).map((id) => ({ id, name: id, state: s.states?.[id] ?? "ready", lastSeen: seen[id] }));
    return checkOutages(saved, devices, { coordinator: "desk-a", upgrading: now === F.t0 + step.at * MIN ? step.upgrading : upgrading, since: listening.since, now }).map((d) => d.id);
  };
  let upgrading: string | undefined;
  for (const step of s.steps) {
    const at = F.t0 + step.at * MIN, told: string[] = [];
    if (step.restarted) { // Nobody looked while it was off.
      now = at;
      step.gap?.forEach((id) => silent.add(id));
      hear();
      listening = new Listening(now);
      if (!keepsWhatItTold) saved = { told: {}, away: {} };
      told.push(...look(step));
    }
    while (now < at) {
      now += LISTEN_EVERY_MS;
      if (now === at) {
        step.back?.forEach((id) => silent.delete(id));
        for (const [id, kind] of Object.entries(step.away ?? {})) saved.away[id] = { kind, at: now };
      }
      hear();
      if (now === at) step.silent?.forEach((id) => silent.add(id));
      told.push(...look(step));
    }
    upgrading = step.upgrading;
    if (JSON.stringify(told) !== JSON.stringify(step.tell)) wrong.push(`${s.name}, minute ${step.at}: told ${told.join()}, not ${step.tell.join()}`);
  }
  return wrong;
}

beforeAll(() => cryptoReady());

describe("the rule both hosts share", () => {
  it("says who reports", () => {
    for (const c of F.status) expect(reportFields(c.device, c.coordinator, c.now)).toEqual({ state: c.state, reporting: c.reporting, lastReportAt: c.lastReportAt, lastReport: c.lastReport });
  });

  it("tells the owner once per outage and never for a planned restart", () => {
    expect(F.outages).toHaveLength(11);
    for (const s of F.outages) expect(play(s)).toEqual([]);
    // Control: a coordinator that forgets what it told says it again after its own restart.
    expect(play(F.outages.find((s) => s.name === "the coordinator's restart starts no storm")!, false)).not.toEqual([]);
  });

  it("names the device and its last report", () => {
    const zone = process.env.TZ;
    process.env.TZ = "UTC";
    try {
      for (const c of F.text) expect([outageTitle(c.devices), outageText(c.devices, c.now)]).toEqual([c.title, c.body]);
    } finally {
      if (zone === undefined) delete process.env.TZ;
      else process.env.TZ = zone;
    }
  });

  it("listens again from then on after this PC slept", () => {
    const l = new Listening(0);
    for (let at = LISTEN_EVERY_MS; at <= 300_000; at += LISTEN_EVERY_MS) l.tick(at);
    expect(l.since).toBe(0);
    l.tick(4_000_000);
    expect(l.since).toBe(4_000_000);
  });
});

describe("a coordinator and a member", () => {
  function pair() {
    let now = F.t0;
    const owner = generateDeviceKey(), key = generateDeviceKey(), k = ClusterKernel.open(":memory:");
    k.found({ clusterName: "Home", device: { id: "desk-a", name: "Desk A", publicKey: owner.publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, now);
    const r = k.requestJoin({ deviceId: "desk-b", name: "Desk B", publicKey: key.publicKey, tier: "member", requestedRoles: ["runner"], nonce: "n", protocol: 1 }, now).request;
    const a = k.approvalFor(r, "desk-a", ["runner"], now, r.code);
    k.admit({ ...a, signature: sign(approvalText(a), owner.secretKey) }, now);
    const service = new ClusterService({ kernel: () => k, now: () => now } as never);
    let n = 0;
    const post = async (route: string, body: object, by: DeviceKeyPair = key) => {
      const text = JSON.stringify(body), nonce = `nonce-${n++}`, path = `/cluster/v1/${route}`;
      return service.handle("POST", path, { device: "desk-b", ts: String(now), nonce, signature: sign(requestAuthText("desk-b", "POST", path, now, nonce, hashHex(text)), by.secretKey) }, text);
    };
    const alerts: string[] = [];
    const start = () => new OutageWatch({ kernel: () => k, leads: () => true, tell: (title) => alerts.push(title) });
    return { k, post, alerts, start, at: (m: number) => (now = F.t0 + m * MIN), now: () => now };
  }

  it("shows a silent member as not reporting, with its last report, until it reports again", async () => {
    const c = pair();
    expect((await c.post("heartbeat", {})).status).toBe(200);
    const row = () => clusterStatus(c.k, c.now()).devices.find((d) => d.id === "desk-b")!;
    expect(row()).toMatchObject({ state: "ready", reporting: true });
    c.at(5);
    expect(row()).toMatchObject({ state: "not-reporting", reporting: false, lastReportAt: F.t0, lastReport: "2025-12-21T06:53:20.000Z" });
    expect(renderStatus(clusterStatus(c.k, c.now()), c.now())).toMatch(/^Desk B .*not reporting +1 +2025-12-\d\d \d\d:\d\d \(5 min ago\)/m);
    expect((await c.post("heartbeat", {})).status).toBe(200);
    expect(row()).toMatchObject({ state: "ready", reporting: true, lastReportAt: c.now() });
    expect(renderStatus(clusterStatus(c.k, c.now()), c.now())).toMatch(/^Desk B .*ready +1 +2025-12-\d\d \d\d:\d\d \(just now\)/m);
  });

  it("alerts once per outage, across its own restart, and not for a restart the member announced", async () => {
    const c = pair();
    let watch = c.start();
    const run = (from: number, to: number) => { for (let m = from; m <= to; m += 0.5) watch.tick(c.at(m)); };
    await c.post("heartbeat", {});
    run(0, 60);
    expect(c.alerts).toEqual(["Desk B stopped reporting"]);
    watch = c.start();
    run(60.5, 90);
    expect(c.alerts).toHaveLength(1);
    await c.post("heartbeat", {});
    run(90.5, 91);
    expect((await c.post("away", { kind: "restart" })).status).toBe(200);
    run(91.5, 105.5);
    expect(c.alerts).toHaveLength(1);
    await c.post("heartbeat", {});
    run(106, 109);
    expect(c.alerts).toHaveLength(1);
    // Control: the same silence without a word before it is the next outage.
    run(109.5, 111);
    expect(c.alerts).toHaveLength(2);
  });

  it("takes a member's word only when it signed it", async () => {
    const c = pair();
    expect((await c.post("away", { kind: "restart" }, generateDeviceKey())).status).toBe(401);
    expect((await c.post("away", { kind: "holiday" })).status).toBe(400);
    expect(c.k.meta("outages")).toBeNull();
    expect(newOutages(c.k, F.t0, F.t0 + 6 * MIN).map((d) => d.id)).toEqual(["desk-b"]);
  });

  it("shows on a member when its main device last answered", () => {
    const m = { clusterId: "c", epoch: 1, deviceId: "desk-b", roles: ["runner"], state: "ready", lastHeartbeat: F.t0, cluster: { name: "Home", coordinatorId: "desk-a", coordinatorName: "Desk A" } } as unknown as Membership;
    expect(memberStatus(m, {}, "Desk B", F.t0 + 2 * MIN).devices[0]).toMatchObject({ state: "ready", reporting: true });
    expect(memberStatus(m, {}, "Desk B", F.t0 + 4 * MIN).devices[0]).toMatchObject({ state: "not-reporting", reporting: false, lastReportAt: F.t0 });
  });
});
