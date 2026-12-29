// Which devices report, from the fixture both hosts read, then the same over a real coordinator and member:
// status as text and JSON.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { approvalText, requestAuthText } from "../src/main/host/cluster/protocol";
import { reportFields } from "../src/main/host/cluster/reporting";
import { ClusterService } from "../src/main/host/cluster/service";
import { clusterStatus, memberStatus, renderStatus } from "../src/main/host/cluster/status";
import type { Membership } from "../src/main/host/cluster/member";

interface Device { id: string; name: string; state: string; lastSeen: number }
const F = JSON.parse(readFileSync(join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "reporting.json"), "utf8")) as {
  t0: number;
  status: Array<{ device: Device; coordinator: string; now: number; state: string; reporting: boolean; lastReportAt: number; lastReport: string }>;
};
const MIN = 60_000;

beforeAll(() => cryptoReady());

describe("the rule both hosts share", () => {
  it("says who reports", () => {
    for (const c of F.status) expect(reportFields(c.device, c.coordinator, c.now)).toEqual({ state: c.state, reporting: c.reporting, lastReportAt: c.lastReportAt, lastReport: c.lastReport });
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
    const post = async (route: string, body: object) => {
      const text = JSON.stringify(body), nonce = `nonce-${n++}`, path = `/cluster/v1/${route}`;
      return service.handle("POST", path, { device: "desk-b", ts: String(now), nonce, signature: sign(requestAuthText("desk-b", "POST", path, now, nonce, hashHex(text)), key.secretKey) }, text);
    };
    return { k, post, at: (m: number) => (now = F.t0 + m * MIN), now: () => now };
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

  it("shows on a member when its main device last answered", () => {
    const m = { clusterId: "c", epoch: 1, deviceId: "desk-b", roles: ["runner"], state: "ready", lastHeartbeat: F.t0, cluster: { name: "Home", coordinatorId: "desk-a", coordinatorName: "Desk A" } } as unknown as Membership;
    expect(memberStatus(m, {}, "Desk B", F.t0 + 2 * MIN).devices[0]).toMatchObject({ state: "ready", reporting: true });
    expect(memberStatus(m, {}, "Desk B", F.t0 + 4 * MIN).devices[0]).toMatchObject({ state: "not-reporting", reporting: false, lastReportAt: F.t0 });
  });
});
