// End to end over real HTTP: a Linux member joins the Windows host with one request
// and one signed approval, reports its probe, receives only its scoped secrets,
// drains, and is removed. Also the single-device side: no cluster file, no port.
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from "vitest";
import { WindowsHostServer } from "../src/main/host/server";
import type { SecretBox } from "../src/main/store";
import { HostMember } from "../src/main/host/cluster/hostMember";
import { MemberAgent, type Fetch, type Membership } from "../src/main/host/cluster/member";
import type { ProbeReport } from "../src/main/host/cluster/probe";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { clusterPaths, loadOrCreateKey } from "../src/main/host/cluster/clusterCli";
import { fileKeyStore } from "../src/main/host/cluster/keyStore";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { clusterStatus } from "../src/main/host/cluster/status";
import { approvalText, removalText } from "../src/main/host/cluster/protocol";

const cleanups: Array<() => Promise<void> | void> = [];
afterEach(async () => {
  while (cleanups.length) await cleanups.pop()!();
});

function fakeBox(): SecretBox {
  return { isEncryptionAvailable: () => true, encryptString: (t) => Buffer.from(t, "utf8"), decryptString: (b) => b.toString("utf8") };
}

async function startHost(): Promise<{ host: WindowsHostServer; base: string; dir: string }> {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-cluster-host-"));
  const host = new WindowsHostServer({ dataDir: dir, secretBox: fakeBox(), loopbackPortOverride: 0, clusterOverrides: { keyStore: fileKeyStore(join(dir, "cluster", "device-key.json")) } });
  await host.start();
  cleanups.push(async () => {
    await host.stop();
    rmSync(dir, { recursive: true, force: true });
  });
  return { host, base: `http://127.0.0.1:${host.loopbackPort}`, dir };
}

function listeningHandles(): number {
  return process.getActiveResourcesInfo().filter((r) => r === "TCPServerWrap" || r === "PipeServerWrap").length;
}

describe("single device (item 1, Windows host)", () => {
  it("a host with no cluster creates no kernel, opens no extra listener, and reports one device with every role", async () => {
    const before = listeningHandles();
    const { host, base, dir } = await startHost();
    const afterStart = listeningHandles();
    const health = (await (await fetch(`${base}/health`)).json()) as Record<string, unknown>;
    expect(health).toEqual({ status: "ok", host: "windows", protocol: 1 });
    const discovery = (await (await fetch(`${base}/cluster/v1/discovery`)).json()) as Record<string, unknown>;
    expect(discovery.cluster).toBe(false);
    const status = (await (await fetch(`${base}/api/v1/cluster/status`, { headers: { authorization: `Bearer ${host.token}` } })).json()) as { cluster: boolean; devices: Array<{ roles: string[] }> };
    expect(status.cluster).toBe(false);
    expect(status.devices).toHaveLength(1);
    expect(status.devices[0].roles).toEqual(["coordinator", "runner", "executor", "service", "storage"]);
    expect(existsSync(clusterPaths(dir, "").dir)).toBe(false);
    // The host's own listeners (loopback HTTP and the CLI pipe) and nothing more after cluster calls.
    expect(listeningHandles()).toBe(afterStart);
    expect(afterStart - before).toBeLessThanOrEqual(2);
  });

  it("negative control: a cluster sidecar started beside the host is caught by the same listener count", async () => {
    const { base } = await startHost();
    await fetch(`${base}/health`);
    const baseline = listeningHandles();
    const sidecar = new MemberAgent(mkdtempSync(join(tmpdir(), "cantrip-sidecar-")));
    await sidecar.listen(0, "127.0.0.1");
    cleanups.push(() => sidecar.close());
    expect(listeningHandles()).toBeGreaterThan(baseline);
  });
});

describe("Linux member end to end (items 2, 3, 5, 7 and the NAS roles)", () => {
  it("joins with one request and one approval, probes, gets only its secrets, drains and is removed", async () => {
    await cryptoReady();
    const { host, base, dir } = await startHost();
    const stateDir = mkdtempSync(join(tmpdir(), "cantrip-member-"));
    cleanups.push(() => rmSync(stateDir, { recursive: true, force: true }));
    const member = new MemberAgent(stateDir, "linux-member");

    // 1. One command on the member.
    const { requestId, code, deviceId } = await member.requestJoin(base, { deviceId: "nas", name: "nas", roles: ["executor", "storage"] });
    expect(code).toMatch(/^\d{6}$/);
    expect(await member.pollJoin()).toBe("pending");

    // 2. One tap: the owner device signs the approval (here, the host's own owner key).
    const paths = clusterPaths(dir, "");
    const ownerKey = loadOrCreateKey(paths.key);
    const k = ClusterKernel.open(paths.kernel);
    cleanups.push(() => k.close());
    const owner = k.devices().find((d) => d.owner)!;
    const req = k.joinRequest(requestId)!;
    const unsigned = k.approvalFor(req, owner.id, ["executor", "storage"], Date.now(), code!);
    k.admit({ ...unsigned, signature: sign(approvalText(unsigned), ownerKey.secretKey) }, Date.now());
    expect(await member.pollJoin()).toBe("admitted");
    expect(member.membership()!.deviceId).toBe(deviceId);

    // 3. Heartbeat with the real probe; the registry filters the tier.
    expect(await member.heartbeat()).toBe("ok");
    const nas = k.device("nas")!;
    expect(nas.tier).toBe("linux-member");
    expect(nas.roles).toEqual(["executor", "storage"]);
    expect((nas.probe as { arch: string }).arch).toMatch(/amd64|arm64/);
    expect(nas.capabilities.some((c) => c.startsWith("backend:") || c.startsWith("private:") || c === "signing")).toBe(false);
    const health = (await (await fetch(`${base}/health`)).json()) as Record<string, unknown>;
    expect(health.protocol).toBe(1);
    expect(health.clusterId).toBe(k.clusterId);
    expect(health.memberRevision).toBe(k.epoch);
    expect(member.healthBody()).toMatchObject({ host: "cantrip-member", protocol: 1, clusterId: k.clusterId, state: "ready" });

    // 4. Secrets: only those scoped to it arrive.
    const ownerRef = { id: owner.id, key: ownerKey };
    k.putSecret("nas-backup", new TextEncoder().encode("bk"), { devices: ["nas"] }, ownerRef);
    k.putSecret("everyone", new TextEncoder().encode("x"), { allMembers: true }, ownerRef);
    await member.heartbeat(false);
    expect(member.membership()!.secrets.map((s) => s.name)).toEqual(["nas-backup"]);
    expect(new TextDecoder().decode(await member.openSecret("nas-backup"))).toBe("bk");
    await expect(member.openSecret("everyone")).rejects.toThrow(/No such secret/);

    // 5. Drain: no new work, reported drained.
    k.drain("nas", Date.now() + 60_000, Date.now());
    await member.heartbeat(false);
    expect(k.device("nas")!.state).toBe("drained");

    // 6. Remove: the key is refused on the next request and the member erases its material.
    k.remove("nas", { signerId: owner.id, lost: false, signature: sign(removalText("nas", nas.publicKey, k.epoch, owner.id, false), ownerKey.secretKey) }, Date.now());
    expect(await member.heartbeat(false)).toBe("removed");
    expect(existsSync(member.keyPath)).toBe(false);
    expect(member.membership()).toBeNull();
    // The real probe asks the docker CLI (up to 4 s on a Windows runner) on every probe.
  }, 30_000);

  it("a forged or unsigned member request is refused", async () => {
    await cryptoReady();
    const { base } = await startHost();
    const res = await fetch(`${base}/cluster/v1/join`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ deviceId: "x", name: "x", publicKey: generateDeviceKey().publicKey, tier: "member", roles: ["executor"], nonce: "n", protocol: 1 }),
    });
    expect(res.status).toBe(202);
    const hb = await fetch(`${base}/cluster/v1/heartbeat`, { method: "POST", headers: { "x-cantrip-device": "x", "x-cantrip-ts": String(Date.now()), "x-cantrip-nonce": "n", "x-cantrip-signature": sign("x", generateDeviceKey().secretKey) }, body: "{}" });
    expect(hb.status).toBe(401);
    const old = await fetch(`${base}/cluster/v1/join`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ deviceId: "y", name: "y", publicKey: generateDeviceKey().publicKey, tier: "member", roles: ["executor"], nonce: "m", protocol: 3 }),
    });
    expect(old.status).toBe(426);
  });
});

/** A member of either tier in cluster "one"; `during` runs while its heartbeat is on its way. */
async function heartbeating(tier: "member" | "linux-member", during: (agent: MemberAgent) => void, reply: { status: number; json: Record<string, unknown> }) {
  await cryptoReady();
  const dir = mkdtempSync(join(tmpdir(), "cantrip-late-"));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  const keys = fileKeyStore(join(dir, "device-key.json"));
  keys.save(generateDeviceKey());
  const seen = { sent: [] as string[], applied: [] as string[], ran: 0, onProbe: null as (() => void) | null };
  const probe = { protocol: 1, capabilities: [], signins: {}, details: {} } as unknown as ProbeReport;
  const http: Fetch = async (url) => {
    seen.sent.push(new URL(url).pathname);
    during(agent);
    return { status: reply.status, json: async () => structuredClone(reply.json) };
  };
  let agent: MemberAgent;
  if (tier === "linux-member") {
    agent = new MemberAgent(dir, tier, http, () => 5000, dir, keys);
    agent.lastProbe = probe;
  } else {
    const host = (agent = new HostMember(dir, keys, http, () => 5000));
    host.local = {
      apply: (key, text) => (seen.applied.push(key), { stored: text }),
      settings: () => ({ revision: "r1", manifest: {} }),
      run: async () => (seen.ran++, { result: {} }),
      probe: async () => (seen.onProbe?.(), probe),
      applyBundle: () => [],
    };
  }
  const membership: Membership = {
    address: "http://127.0.0.1:1", clusterId: "one", deviceId: "desk-b", roles: ["executor"], tier, epoch: 1, revoked: [], members: [], state: "ready", secrets: [], seen: {}, lastHeartbeat: 0,
    ...(tier === "member" ? { cluster: { name: "One", coordinatorId: "desk-a", coordinatorName: "desk-a", coordinatorKey: "key-one" } } : {}),
  };
  writeFileSync(agent.membershipPath, JSON.stringify(membership));
  const beat = () => (agent instanceof HostMember ? agent.beat() : agent.heartbeat(false));
  return { agent, seen, membership, beat };
}

describe.each(["member", "linux-member"] as const)("a %s that leaves while its heartbeat is on its way", (tier) => {
  const ok = { status: 200, json: { epoch: 2, state: "draining", settingsRevision: 3, settings: [{ key: "exampleSetting", value: "on", revision: 3 }], commands: [{ id: "c1", changes: {} }] } };
  const revoked = { status: 401, json: { code: "revoked" } };

  it.each([
    ["it was removed or left in the app", (a: MemberAgent) => a.eraseClusterMaterial()],
    ["another process left", (a: MemberAgent) => rmSync(a.membershipPath)],
  ])("stays out: %s", async (_, leave) => {
    const m = await heartbeating(tier, leave, ok);
    expect(await m.beat()).toBe("not-member");
    expect([m.agent.membership(), m.seen]).toEqual([null, { sent: ["/cluster/v1/heartbeat"], applied: [], ran: 0, onProbe: null }]);
  });

  it("control: one that stays takes the reply", async () => {
    const m = await heartbeating(tier, () => undefined, ok);
    expect(await m.beat()).toBe("ok");
    expect(m.agent.membership()).toMatchObject({ epoch: 2, state: "draining" });
    expect(m.seen.sent).toContain("/cluster/v1/drained");
    if (tier === "member") expect([[...new Set(m.seen.applied)], m.seen.ran]).toEqual([["exampleSetting"], 1]);
  });

  it("a late removal doesn't erase the cluster it joined since, and one from its own cluster does", async () => {
    const m = await heartbeating(tier, (a) => {
      if (m.seen.sent.length > 1) return;
      a.eraseClusterMaterial();
      writeFileSync(a.membershipPath, JSON.stringify({ ...m.membership, clusterId: "two" }));
    }, revoked);
    expect(await m.beat()).toBe("not-member");
    expect(m.agent.membership()?.clusterId).toBe("two");
    expect(await m.beat()).toBe("removed");
    expect(m.agent.membership()).toBeNull();
  });
});

it("a device that leaves before its heartbeat is sent sends nothing and makes no new key", async () => {
  const m = await heartbeating("member", () => undefined, { status: 200, json: {} });
  m.seen.onProbe = () => m.agent.eraseClusterMaterial();
  expect(await m.beat()).toBe("not-member");
  expect([m.seen.sent, existsSync(m.agent.keyPath)]).toEqual([[], false]);
});

describe.each(["member", "linux-member"] as const)("a %s whose check-in gets no usable answer", (tier) => {
  const good = { status: 200, json: { epoch: 2, state: "ready", settingsRevision: 0, settings: [] } };
  const parsed = (text: string) => async () => JSON.parse(text) as unknown;
  const failures: Array<[string, Fetch]> = [
    ["an empty reply", async () => ({ status: 200, json: parsed("") })],
    ["an empty error from the proxy in front of it", async () => ({ status: 502, json: parsed("") })],
    ["a reply cut off halfway", async () => ({ status: 200, json: parsed('{"epoch":2,"sta') })],
    ["a connection that drops", async () => Promise.reject(new TypeError("fetch failed"))],
  ];

  it.each(failures)("keeps its membership and asks again: %s", async (_, broken) => {
    const m = await heartbeating(tier, () => undefined, good);
    const working = (m.agent as unknown as { http: Fetch }).http;
    Object.assign(m.agent, { http: broken });
    expect(await m.beat()).toBe("unreachable");
    expect(m.agent.membership()).toEqual(m.membership);
    Object.assign(m.agent, { http: working });
    expect(await m.beat()).toBe("ok");
    expect(m.agent.membership()?.epoch).toBe(2);
  });
});

describe("the packaged cantrip-member", () => {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-member-bundle-"));
  const program = join(dir, "cantrip-member.cjs");
  const BUILD = "v1.2.3-4-g0a1b2c3";
  beforeAll(() => {
    execFileSync(process.execPath, ["scripts/build-member.mjs", dir], { cwd: join(__dirname, ".."), env: { ...process.env, CANTRIP_MEMBER_BUILD: BUILD } });
  });
  afterAll(() => rmSync(dir, { recursive: true, force: true }));

  it("keeps running and asks again after an empty check-in reply and dropped connections", async () => {
    await cryptoReady();
    const state = mkdtempSync(join(tmpdir(), "cantrip-member-run-"));
    cleanups.push(() => rmSync(state, { recursive: true, force: true }));
    const answers: Array<(res: ServerResponse) => void> = [
      (res) => res.writeHead(200, { "content-length": 0 }).end(),
      (res) => {
        res.writeHead(200, { "content-type": "application/json", "content-length": 100 });
        res.write('{"epoch":', () => res.destroy());
      },
      (res) => res.destroy(),
    ];
    let asked = 0;
    let sent = "";
    const coordinator = createServer((req, res) => {
      sent = "";
      req.on("data", (d) => (sent += d)).on("end", () => {
        const answer = answers[asked++];
        if (answer) answer(res);
        else res.writeHead(200, { "content-type": "application/json" }).end(JSON.stringify({ epoch: 7, state: "ready" }));
      });
    });
    await new Promise<void>((r) => coordinator.listen(0, "127.0.0.1", r));
    cleanups.push(() => void coordinator.close());
    const address = `http://127.0.0.1:${(coordinator.address() as AddressInfo).port}`;
    const membership: Membership = { address, clusterId: "one", deviceId: "nas", roles: ["executor"], tier: "linux-member", epoch: 1, revoked: [], members: [], state: "ready", secrets: [], seen: {}, lastHeartbeat: 0 };
    fileKeyStore(join(state, "device-key.json")).save(generateDeviceKey());
    writeFileSync(join(state, "membership.json"), JSON.stringify(membership));

    const child = spawn(process.execPath, [program, "run"], { env: { ...process.env, CANTRIP_MEMBER_DIR: state, CANTRIP_MEMBER_PORT: "0" } });
    let output = "";
    child.stdout.on("data", (d) => (output += d));
    child.stderr.on("data", (d) => (output += d));
    cleanups.push(() => void child.kill("SIGKILL"));
    const epoch = () => (JSON.parse(readFileSync(join(state, "membership.json"), "utf8")) as Membership).epoch;
    const states = () => [...output.matchAll(/ state (\S+)/g)].map((m) => m[1]);
    // It saves the answer first and prints its state after that, so the file alone doesn't mean the line is out.
    await vi.waitFor(() => {
      if (child.exitCode !== null) return;
      expect(epoch(), output).toBe(7);
      expect(states(), output).toContain("ready");
    }, { timeout: 25_000, interval: 100 });
    expect(child.exitCode, output).toBeNull();
    expect(asked).toBeGreaterThan(answers.length);
    expect(states()).toEqual(["unreachable", "ready"]);
    expect((JSON.parse(sent) as { probe: ProbeReport }).probe.details.build).toBe(BUILD);
  });

  it("carries its build in its probe, which the cluster's status shows", () => {
    // What the container is started with doesn't change what the program was built from.
    const env = { ...process.env, CANTRIP_MEMBER_DIR: dir, CANTRIP_MEMBER_BUILD: "v9.9.9" };
    const report = JSON.parse(execFileSync(process.execPath, [program, "probe"], { env, encoding: "utf8" })) as ProbeReport;
    expect(report.details.build).toBe(BUILD);

    const k = ClusterKernel.open(":memory:");
    cleanups.push(() => k.close());
    k.found({ clusterName: "one", device: { id: "nas", name: "nas", publicKey: generateDeviceKey().publicKey, tier: "linux-member", capabilities: [], probe: {}, signins: {} } }, 0);
    k.recordProbe("nas", report as unknown as Parameters<ClusterKernel["recordProbe"]>[1], 1);
    expect(clusterStatus(k, 1).devices[0].probe.build).toBe(BUILD);
  });

  it("isn't built without a name for its build", () => {
    const env = { ...process.env, CANTRIP_MEMBER_BUILD: "", GIT_DIR: join(dir, "none") };
    const made = spawnSync(process.execPath, ["scripts/build-member.mjs", join(dir, "unnamed")], { cwd: join(__dirname, ".."), env, encoding: "utf8" });
    expect(made.status).toBe(1);
    expect(made.stderr).toContain("CANTRIP_MEMBER_BUILD");
    expect(existsSync(join(dir, "unnamed"))).toBe(false);
  });
});
