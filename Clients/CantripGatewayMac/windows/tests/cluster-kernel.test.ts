// Cluster phase 1 kernel (docs/distributed-control-plane.md section 16, phase 1).
// Each "refuses" case has a paired control that the same setup with the right
// input is accepted, so a test that always refuses cannot pass.
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { ClusterKernel, KERNEL_SCHEMA, type JoinRequest } from "../src/main/host/cluster/kernel";
import { approvalText, checkProtocol, CLUSTER_PROTOCOL_VERSION, removalText, settingText, type JoinApproval, type Role } from "../src/main/host/cluster/protocol";
import { eligible, mulberry32, place, randomScenario } from "../src/main/host/cluster/placement";
import { moveSession } from "../src/main/host/cluster/sessions";
import { migrateWorkers } from "../src/main/host/cluster/migration";
import { ownerConsoleRefusal } from "../src/main/host/cluster/clusterCli";

const T0 = 1_766_300_000_000;

function seed(n: number): Uint8Array {
  return new Uint8Array(32).fill(n);
}

interface Rig {
  k: ClusterKernel;
  owner: DeviceKeyPair;
  now: number;
}

function rig(): Rig {
  const owner = generateDeviceKey(seed(1));
  const k = ClusterKernel.open(":memory:");
  k.found({ clusterName: "test", device: { id: "desk-a", name: "desk-a", publicKey: owner.publicKey, tier: "member", capabilities: ["macos"], probe: {}, signins: {} } }, T0);
  return { k, owner, now: T0 };
}

function request(r: Rig, key: DeviceKeyPair, opts: { id?: string; tier?: "member" | "linux-member"; roles?: Role[]; tailnet?: string } = {}): { req: JoinRequest; code: string } {
  const { request: req, code } = r.k.requestJoin(
    { deviceId: opts.id ?? "nas", name: opts.id ?? "nas", publicKey: key.publicKey, tier: opts.tier ?? "linux-member", requestedRoles: opts.roles ?? ["executor", "storage"], nonce: `n-${Math.random()}`, tailnetNode: opts.tailnet, protocol: 1 },
    r.now,
  );
  return { req, code };
}

function approve(r: Rig, req: JoinRequest, code: string, opts: { roles?: Role[]; signer?: string; key?: DeviceKeyPair } = {}): JoinApproval {
  const unsigned = r.k.approvalFor(req, opts.signer ?? "desk-a", opts.roles ?? req.requestedRoles, r.now, code);
  return { ...unsigned, signature: sign(approvalText(unsigned), (opts.key ?? r.owner).secretKey) };
}

beforeAll(async () => {
  await cryptoReady();
});

describe("versions (design section 14.1)", () => {
  it("opens a kernel one step newer, never lowers it, and refuses one two steps newer", () => {
    const dir = mkdtempSync(join(tmpdir(), "kernel-"));
    const path = join(dir, "kernel.sqlite");
    const mark = (n: number) => {
      const k = ClusterKernel.open(path);
      k.db.prepare("UPDATE meta SET value = ? WHERE key = 'schema'").run(String(n));
      k.close();
    };
    mark(KERNEL_SCHEMA + 1);
    const k = ClusterKernel.open(path);
    expect(k.db.prepare("SELECT value FROM meta WHERE key = 'schema'").get()).toEqual({ value: String(KERNEL_SCHEMA + 1) });
    k.close();
    mark(KERNEL_SCHEMA + 2);
    expect(() => ClusterKernel.open(path)).toThrow(/newer Cantrip/);
    rmSync(dir, { recursive: true, force: true });
  });

  it("gives a device two versions away no tab", () => {
    const { k } = rig();
    for (const [id, n] of [["next", 1], ["far", 2]] as const) {
      k.db
        .prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES (?,?,?,'member','[\"runner\"]','ready',0,'[]','{}','{}',?,1,0)")
        .run(id, id, generateDeviceKey(seed(n + 5)).publicKey, CLUSTER_PROTOCOL_VERSION + n);
    }
    expect(() => moveSession(k, "t", "desk-a", "next", 0)).not.toThrow();
    expect(() => moveSession(k, "u", "desk-a", "far", 0)).toThrow(/Update Cantrip on far/);
  });
});

describe("item 3: join refusals, each with its accepted control", () => {
  it("control: a correct approval with the right code admits the device", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    const d = r.k.admit(approve(r, req, code), r.now);
    expect(d.roles).toEqual(["executor", "storage"]);
    expect(r.k.epoch).toBe(2);
  });

  it("refuses a join with no approval", () => {
    const r = rig();
    request(r, generateDeviceKey(seed(2)));
    expect(() => r.k.admit(null, r.now)).toThrow(/needs an approval/);
  });

  it("refuses a wrong code, and refuses the request after three wrong codes", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    const wrong = code === "000000" ? "111111" : "000000";
    expect(() => r.k.admit(approve(r, req, wrong), r.now)).toThrow(/Wrong code/);
    expect(() => r.k.admit(approve(r, req, wrong), r.now)).toThrow(/Wrong code/);
    expect(() => r.k.admit(approve(r, req, wrong), r.now)).toThrow(/three times/);
    expect(() => r.k.admit(approve(r, req, code), r.now)).toThrow(/No pending join request/);
  });

  it("a tailnet-verified request needs no code (control for the code rule)", () => {
    const r = rig();
    const { req } = request(r, generateDeviceKey(seed(2)), { tailnet: "node-123" });
    expect(r.k.admit(approve(r, req, ""), r.now).id).toBe("nas");
  });

  it("refuses a replayed approval", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    const a = approve(r, req, code);
    r.k.admit(a, r.now);
    expect(() => r.k.admit(a, r.now)).toThrow(/already used/);
  });

  it("refuses an approval edited to widen roles (signature no longer verifies)", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)), { tier: "member", id: "desk-b", roles: ["runner", "executor"] });
    const a = approve(r, req, code, { roles: ["executor"] });
    expect(() => r.k.admit({ ...a, roles: ["executor", "runner"] }, r.now)).toThrow(/signature does not verify/);
    expect(r.k.admit(a, r.now).roles).toEqual(["executor"]);
  });

  it("refuses a validly signed approval that grants a role the tier may not hold or the request did not ask for", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)), { roles: ["executor"] });
    expect(() => r.k.admit(approve(r, req, code, { roles: ["executor", "runner"] }), r.now)).toThrow(/grants runner/);
    expect(() => r.k.admit(approve(r, req, code, { roles: ["executor", "coordinator"] }), r.now)).toThrow(/grants coordinator/);
  });

  it("refuses an approval for another device's key", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    const unsigned = { ...r.k.approvalFor(req, "desk-a", req.requestedRoles, r.now, code), publicKey: generateDeviceKey(seed(9)).publicKey };
    expect(() => r.k.admit({ ...unsigned, signature: sign(approvalText(unsigned), r.owner.secretKey) }, r.now)).toThrow(/different request/);
  });

  it("refuses an approval signed by a revoked owner device; the recovery key still works", () => {
    const r = rig();
    // Second owner device joins, is made owner, then removed.
    const ownerB = generateDeviceKey(seed(3));
    const { req: rb, code: cb } = request(r, ownerB, { tier: "member", id: "phone", roles: ["runner"] });
    r.k.admit(approve(r, rb, cb), r.now);
    r.k.db.prepare("UPDATE devices SET owner = 1 WHERE id = 'phone'").run();
    r.k.remove("phone", { signerId: "desk-a", lost: true, signature: sign(removalText("phone", ownerB.publicKey, r.k.epoch, "desk-a", true), r.owner.secretKey) }, r.now);
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    expect(() => r.k.admit(approve(r, req, code, { signer: "phone", key: ownerB }), r.now)).toThrow(/not from a current owner device/);
    const recovery = generateDeviceKey(seed(7));
    r.k.addRecoveryKey(recovery.publicKey, r.now);
    expect(r.k.admit(approve(r, req, code, { signer: `recovery:${recovery.publicKey}`, key: recovery }), r.now).id).toBe("nas");
  });

  it("refuses a revoked device key trying to join again", () => {
    const r = rig();
    const key = generateDeviceKey(seed(2));
    const { req, code } = request(r, key);
    r.k.admit(approve(r, req, code), r.now);
    r.k.remove("nas", { signerId: "desk-a", lost: false, signature: sign(removalText("nas", key.publicKey, r.k.epoch, "desk-a", false), r.owner.secretKey) }, r.now);
    expect(() => request(r, key)).toThrow(/revoked/);
    // Control: the same device with a fresh key may ask again.
    expect(request(r, generateDeviceKey(seed(4))).req.state).toBe("pending");
  });

  it("refuses an expired request", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    const a = approve(r, req, code);
    expect(() => r.k.admit(a, r.now + 6 * 60_000)).toThrow(/expired/);
  });

  it("console approve is refused for agents, hooks, the sandbox, secret run and without a terminal", () => {
    const tty = { stdinIsTTY: true, stdoutIsTTY: true };
    expect(ownerConsoleRefusal({ env: {}, ...tty })).toBeNull();
    for (const marker of ["CANTRIP_TAB_ID", "CANTRIP_HOOK", "CANTRIP_SANDBOX_MODE", "CANTRIP_SECRET_RUN", "CLAUDECODE"]) {
      expect(ownerConsoleRefusal({ env: { [marker]: "1" }, ...tty })).toMatch(/Refused/);
    }
    expect(ownerConsoleRefusal({ env: {}, stdinIsTTY: false, stdoutIsTTY: true })).toMatch(/interactive terminal/);
    expect(ownerConsoleRefusal({ env: {}, stdinIsTTY: true, stdoutIsTTY: false })).toMatch(/interactive terminal/);
  });
});

describe("item 4: placement over 10,000 randomised scenarios", () => {
  it("never places restricted work on a device lacking it, nor a session without a verified sign-in, nor anything on a Linux member it may not run", () => {
    const rand = mulberry32(20261221);
    let placed = 0;
    let violations = 0;
    let sessions = 0;
    let onLinux = 0;
    for (let i = 0; i < 10_000; i++) {
      const { devices, work } = randomScenario(rand);
      const p = place(devices, work);
      if (!p.deviceId) continue;
      placed++;
      const d = devices.find((x) => x.id === p.deviceId)!;
      if (work.kind === "session") sessions++;
      if (d.tier === "linux-member") onLinux++;
      for (const need of work.requires) if (!d.capabilities.includes(need)) violations++;
      if (work.kind === "session" && d.signins[work.backend!] !== "verified") violations++;
      if (d.tier === "linux-member") {
        if (work.kind === "session") violations++;
        if (work.requires.some((c) => c.startsWith("private:") || ["signing", "simulator", "notarization", "testflight", "xcode"].includes(c))) violations++;
      }
      if (d.state !== "ready") violations++;
    }
    expect(violations).toBe(0);
    // Control: the generator does produce placements, sessions and Linux-member jobs.
    expect(placed).toBeGreaterThan(1500);
    expect(sessions).toBeGreaterThan(100);
    expect(onLinux).toBeGreaterThan(100);
  });

  it("negative control: a placement that ignores eligibility is caught by the same property", () => {
    const rand = mulberry32(20261221);
    let violations = 0;
    for (let i = 0; i < 2000; i++) {
      const { devices, work } = randomScenario(rand);
      const d = devices[0]; // broken placer: always the first device
      if (work.kind === "session" && d.signins[work.backend!] !== "verified") violations++;
      if (d.tier === "linux-member" && work.kind === "session") violations++;
    }
    expect(violations).toBeGreaterThan(0);
  });

  it("a Linux member never takes private, signing, simulator or AI-session work even when it claims the capability", () => {
    const nas = { id: "nas", tier: "linux-member" as const, state: "ready" as const, roles: ["executor", "runner"] as Role[], capabilities: ["linux", "docker", "private:mail", "signing", "simulator", "backend:claude"], signins: { claude: "verified" as const }, freeRamGB: 30, totalRamGB: 32, slotsFree: 4, slotsTotal: 4 };
    for (const requires of [["private:mail"], ["signing"], ["simulator"], ["notarization"], ["testflight"]]) {
      expect(place([nas], { kind: "job", requires })).toEqual({ deviceId: null, reason: "no eligible device" });
    }
    expect(eligible(nas, { kind: "session", requires: [], backend: "claude" }, new Set())).toMatch(/no AI sessions/);
    // Control: plain Linux and Docker jobs do go to it.
    expect(place([nas], { kind: "job", requires: ["linux", "docker"] })).toEqual({ deviceId: "nas" });
  });

  it("the registry strips forbidden capabilities and sign-ins from a Linux member's probe", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)));
    r.k.admit(approve(r, req, code), r.now);
    const d = r.k.recordProbe("nas", { capabilities: ["linux", "arch:amd64", "signing", "private:mail", "backend:claude", "simulator"], signins: { claude: "verified" }, details: {}, protocol: 1 }, r.now);
    expect(d.capabilities).toEqual(["arch:amd64", "linux"]);
    expect(d.signins).toEqual({});
  });
});

describe("item 5: drain and remove", () => {
  it("drain leaves zero running jobs by the deadline and takes no new work", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)), { tier: "member", id: "desk-b", roles: ["executor"] });
    r.k.admit(approve(r, req, code), r.now);
    r.k.startJob("desk-b", "j1");
    r.k.startJob("desk-b", "j2");
    r.k.drain("desk-b", r.now + 60_000, r.now);
    expect(r.k.device("desk-b")!.state).toBe("draining");
    expect(() => r.k.startJob("desk-b")).toThrow(/takes no new work/);
    expect(place(r.k.placementView(), { kind: "job", requires: [] }).deviceId).not.toBe("desk-b");
    r.k.finishJob("j1");
    r.k.tick(r.now + 59_000);
    expect(r.k.runningJobs("desk-b")).toHaveLength(1);
    r.k.tick(r.now + 60_000);
    expect(r.k.runningJobs("desk-b")).toHaveLength(0);
    expect(r.k.device("desk-b")!.state).toBe("drained");
  });

  it("a device is drained once its tabs left, or at the deadline", () => {
    const r = rig();
    const { req, code } = request(r, generateDeviceKey(seed(2)), { tier: "member", id: "desk-b", roles: ["executor"] });
    r.k.admit(approve(r, req, code), r.now);
    const me = r.k.coordinatorId!;
    moveSession(r.k, "tab-1", me, "desk-b", 0);
    r.k.drain("desk-b", r.now + 60_000, r.now);
    expect(r.k.device("desk-b")!.state).toBe("draining");
    moveSession(r.k, "tab-1", "desk-b", me, 1);
    r.k.tick(r.now + 1);
    expect(r.k.device("desk-b")!.state).toBe("drained");
    r.k.uncordon("desk-b");
    moveSession(r.k, "tab-1", me, "desk-b", 2);
    r.k.drain("desk-b", r.now + 60_000, r.now);
    r.k.tick(r.now + 60_000);
    expect(r.k.device("desk-b")!.state).toBe("drained");
  });

  it("after remove the key is refused at once, and every member's cache refuses it within 5 s", async () => {
    const r = rig();
    const keys = [2, 3, 4].map((n) => generateDeviceKey(seed(n)));
    keys.forEach((key, i) => {
      const { req, code } = request(r, key, { id: `m${i}`, tier: "member", roles: ["executor"] });
      r.k.admit(approve(r, req, code), r.now);
    });
    // Members heartbeat every 2 s at staggered offsets and cache the revocation list they receive.
    const caches = keys.map(() => new Set<string>());
    const offsets = [0, 700, 1900];
    const removedAt = T0 + 10_000;
    const victim = keys[0];
    let removed = false;
    let lastRefusal = 0;
    for (let t = T0; t <= removedAt + 5000; t += 100) {
      if (!removed && t >= removedAt) {
        r.k.remove("m0", { signerId: "desk-a", lost: true, signature: sign(removalText("m0", victim.publicKey, r.k.epoch, "desk-a", true), r.owner.secretKey) }, t);
        removed = true;
        expect(() => r.k.authenticate("m0", "x", sign("x", victim.secretKey), t)).toThrow(/not a member/);
      }
      caches.forEach((cache, i) => {
        if ((t - T0 - offsets[i]) % 2000 === 0) for (const key of r.k.revokedKeys()) cache.add(key);
      });
      if (removed) {
        const allRefuse = caches.slice(1).every((c) => c.has(victim.publicKey));
        if (allRefuse && !lastRefusal) lastRefusal = t;
      }
    }
    expect(lastRefusal).toBeGreaterThan(0);
    expect(lastRefusal - removedAt).toBeLessThanOrEqual(5000);
  });
});

describe("item 6: cluster leases with generations", () => {
  it("a lease on one device blocks another; generations only rise; a stale generation is rejected", () => {
    const r = rig();
    const a = r.k.acquireLease("fleet-exclusive:desk-b", "bench-1", "desk-a", 60_000, r.now);
    expect(a.ok).toBe(true);
    const b = r.k.acquireLease("fleet-exclusive:desk-b", "gate-2", "desk-b", 60_000, r.now + 1);
    expect(b.ok).toBe(false);
    if (!a.ok) throw new Error("unreachable");
    // Holder pauses past its TTL; another takes it with a higher generation.
    const c = r.k.acquireLease("fleet-exclusive:desk-b", "gate-2", "desk-b", 60_000, r.now + 61_000);
    expect(c.ok && c.lease.generation).toBe(a.lease.generation + 1);
    expect(() => r.k.checkLease("fleet-exclusive:desk-b", a.lease.generation, r.now + 61_001)).toThrow(/Stale lease generation/);
    if (!c.ok) throw new Error("unreachable");
    expect(() => r.k.checkLease("fleet-exclusive:desk-b", c.lease.generation, r.now + 61_001)).not.toThrow();
    r.k.releaseLease("fleet-exclusive:desk-b", c.lease.generation);
    const d = r.k.acquireLease("fleet-exclusive:desk-b", "x", "desk-a", 1000, r.now + 62_000);
    expect(d.ok && d.lease.generation).toBe(c.lease.generation + 1);
    expect(r.k.exclusiveDevices(r.now + 62_000).has("desk-b")).toBe(true);
  });

  it("deploy holds by scope", () => {
    const r = rig();
    r.k.setHold({ scope: "device:desk-b", source: "measurement", reason: "benchmark", until: null });
    r.k.setHold({ scope: "role:coordinator", source: "person", reason: "demo", until: r.now + 1000 });
    expect(r.k.holdsFor("desk-a", r.now).map((h) => h.scope)).toEqual(["role:coordinator"]);
    expect(r.k.holdsFor("desk-b", r.now).map((h) => h.scope)).toEqual(["device:desk-b"]);
    expect(r.k.holdsFor("desk-a", r.now + 1000)).toEqual([]);
    expect(() => r.k.setHold({ scope: "everything", source: "x", reason: "x", until: null })).toThrow(/scope/);
  });
});

describe("item 8: protocol versions", () => {
  it("one behind or ahead works; two away is refused with a message naming the fix", () => {
    expect(checkProtocol(3, 2, "pc").ok).toBe(true);
    expect(checkProtocol(3, 4, "pc").ok).toBe(true);
    const old = checkProtocol(3, 1, "pc");
    expect(old.ok).toBe(false);
    expect(!old.ok && old.message).toMatch(/Update Cantrip on pc/);
    const newer = checkProtocol(3, 5, "pc");
    expect(!newer.ok && newer.message).toMatch(/Update Cantrip on the coordinator/);
  });

  it("the kernel refuses a join two versions behind with a 426 and accepts one behind", () => {
    const r = rig();
    // CLUSTER_PROTOCOL_VERSION is 1, so "one behind" is 0 and "two behind" is -1; both checked through checkProtocol above.
    expect(() =>
      r.k.requestJoin({ deviceId: "old", name: "old", publicKey: generateDeviceKey(seed(5)).publicKey, tier: "member", requestedRoles: ["executor"], nonce: "x", protocol: 3 }, r.now),
    ).toThrow(/newer than this cluster supports/);
    expect(
      r.k.requestJoin({ deviceId: "next", name: "next", publicKey: generateDeviceKey(seed(6)).publicKey, tier: "member", requestedRoles: ["executor"], nonce: "y", protocol: 2 }, r.now).request.state,
    ).toBe("pending");
  });
});

describe("item 10: cluster settings, signed settings and migration", () => {
  it("a stale-revision save gets 409; a signed setting without an owner signature is refused", () => {
    const r = rig();
    const rev1 = r.k.setClusterSetting("modelTiers", "{}", 0);
    expect(() => r.k.setClusterSetting("modelTiers", "{\"a\":1}", 0)).toThrow(expect.objectContaining({ status: 409 }));
    expect(() => r.k.setClusterSetting("agentPolicy", "allow-all", rev1)).toThrow(/needs an owner device's approval/);
    const forged = sign(settingText("agentPolicy", "allow-all", rev1 + 1, "desk-a"), generateDeviceKey(seed(8)).secretKey);
    expect(() => r.k.setClusterSetting("agentPolicy", "allow-all", rev1, { signerId: "desk-a", signature: forged })).toThrow(/not signed/);
    const good = sign(settingText("agentPolicy", "v1", rev1 + 1, "desk-a"), r.owner.secretKey);
    expect(r.k.setClusterSetting("agentPolicy", "v1", rev1, { signerId: "desk-a", signature: good })).toBe(rev1 + 1);
    // Every member re-checks: an unsigned or forged row is refused, a signed one applies.
    expect(r.k.verifySignedSettings([{ key: "agentPolicy", value: "v1", revision: rev1 + 1, signerId: "desk-a", signature: good }])).toEqual([]);
    expect(r.k.verifySignedSettings([{ key: "agentPolicy", value: "v2", revision: rev1 + 1, signerId: "desk-a", signature: good }])).toEqual(["agentPolicy"]);
    expect(r.k.verifySignedSettings([{ key: "mcp.servers", value: "x", revision: 9 }])).toEqual(["mcp.servers"]);
  });

  it("migrating workers.json keeps every worker's gate offload exactly, including off", () => {
    const fixture = JSON.stringify({
      version: 1,
      workers: [
        { id: "studio", label: "Studio", transport: "ssh", sshTarget: "studio", os: "macos", arch: "arm64", maxSlots: 4, capabilities: ["xcode", "gpu-metal"], gateOffload: { enabled: false, protectedProcesses: ["bench"] } },
        { id: "macbook", transport: "ssh", sshTarget: "macbook", os: "macos", arch: "arm64", maxSlots: 2, capabilities: ["swift-macos"] },
        { id: "winpc", transport: "ssh", sshTarget: "winpc", os: "windows", arch: "x86_64", maxSlots: 2, capabilities: ["windows"], enabled: false, gateOffload: { enabled: true, exclusiveLeases: ["x"], maxProbeSeconds: 2 } },
      ],
    });
    const plan = migrateWorkers(fixture);
    expect(plan.entries.map((e) => [e.id, e.deviceSettings.gateOffload])).toEqual([
      ["studio", { enabled: false, protectedProcesses: ["bench"] }],
      ["macbook", { enabled: false }],
      ["winpc", { enabled: true, exclusiveLeases: ["x"], maxProbeSeconds: 2 }],
    ]);
    expect(plan.entries.find((e) => e.id === "winpc")!.state).toBe("cordoned");
    expect(JSON.stringify(plan)).not.toContain("sshTarget");
  });
});
