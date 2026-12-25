// The Devices page and the approvals that go with it: the page both hosts build (shared fixture),
// paired-client approval with a P-256 key and each refusal, revocation, signed config rows and
// one member's settings. Regenerate the fixture with CANTRIP_WRITE_CLUSTER_FIXTURES=1.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { createHash, generateKeyPairSync, sign as nodeSign, type KeyObject } from "node:crypto";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { ClusterKernel, type JoinRequest } from "../src/main/host/cluster/kernel";
import { adoptionSection, type AdoptionView } from "../src/main/host/cluster/adoptionPage";
import { devicesSections, devicesView, type DevicesView, type ServiceView } from "../src/main/host/cluster/devicesPage";
import type { UpgradeStep } from "../src/main/host/cluster/upgrade";
import { approvalText, approverRevokeText, approverText, removalText, settingText, type Role } from "../src/main/host/cluster/protocol";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "devices-page.json");
const T0 = 1_766_300_000_000;
const ownerKey = () => generateDeviceKey(Buffer.alloc(32, 1));

export function phoneKey(): { publicKey: string; sign(text: string): string } {
  const { publicKey, privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
  const jwk = publicKey.export({ format: "jwk" });
  const raw = Buffer.concat([Buffer.from([4]), Buffer.from(jwk.x!, "base64url"), Buffer.from(jwk.y!, "base64url")]);
  return { publicKey: raw.toString("base64"), sign: (text) => nodeSign("sha256", Buffer.from(text), { key: privateKey as KeyObject, dsaEncoding: "ieee-p1363" }).toString("base64") };
}

function kernel(): { k: ClusterKernel; owner: DeviceKeyPair } {
  const owner = ownerKey();
  const k = ClusterKernel.open(":memory:");
  k.found({ clusterName: "Home", device: { id: "desk-a", name: "Desk A", publicKey: owner.publicKey, tier: "member", capabilities: ["macos"], probe: {}, signins: {} } }, T0);
  return { k, owner };
}

const PHONE = "client:0a1b2c3d-0000";
function enroll(k: ClusterKernel, owner: DeviceKeyPair, phone = phoneKey()) {
  const r = k.requestApprover({ id: PHONE, name: "Phone", publicKey: phone.publicKey }, T0);
  k.addApprover(PHONE, { signerId: "desk-a", signature: sign(approverText({ ...r, signerId: "desk-a" }), owner.secretKey) }, T0);
  return phone;
}

function request(k: ClusterKernel, id = "nas", tailnetNode: string | undefined = undefined, seed = 2): JoinRequest {
  const key = generateDeviceKey(Buffer.alloc(32, seed));
  return k.requestJoin({ deviceId: id, name: id, publicKey: key.publicKey, tier: "linux-member", requestedRoles: ["executor"], nonce: `n-${id}`, tailnetNode, protocol: 1 }, T0).request;
}

function approve(k: ClusterKernel, r: JoinRequest, phone: { sign(t: string): string }, over: { code?: string; roles?: Role[]; signerId?: string } = {}) {
  const unsigned = k.approvalFor(r, over.signerId ?? PHONE, over.roles ?? r.requestedRoles, T0, over.code ?? (r.tailnetNode ? "" : r.code));
  return { ...unsigned, signature: phone.sign(approvalText(unsigned)) };
}

const code = (f: () => unknown): string => {
  try {
    f();
  } catch (e) {
    return (e as { code?: string }).code ?? "error";
  }
  return "accepted";
};

/** A view with every kind of row in it. */
function sampleView(local: boolean): DevicesView {
  const pk = (n: number) => createHash("sha256").update(String(n)).digest("base64");
  return {
    name: "Home", epoch: 7, coordinator: "desk-a", recoveryKey: local, local, now: T0,
    devices: [
      { id: "desk-a", name: "Desk A", publicKey: pk(1), tier: "member", roles: ["coordinator", "executor", "runner"], state: "ready", protocol: 1, capabilities: ["macos", "xcode"], signins: { claude: "verified", copilot: "expired", codex: "signed-out" }, probe: { os: "macOS", osVersion: "27.0", arch: "arm64", cores: 10, totalRamGB: 16, freeRamGB: 6.24, disk: { totalGB: 460.4, freeGB: 81 }, gpu: "Apple M4", xcode: ["27.3"], simulatorRuntimes: ["iOS 27.1"], toolchain: ["swift"], docker: { engine: null }, pendingManualSteps: [] }, lastSeen: T0, settings: false },
      { id: "desk-b", name: "Desk B", publicKey: pk(2), tier: "member", roles: ["executor", "runner"], state: "cordoned", protocol: 1, capabilities: ["macos"], signins: { claude: "verified" }, probe: { arch: "arm64" }, lastSeen: T0 - 1000, settings: true },
      { id: "nas", name: "nas", publicKey: pk(3), tier: "linux-member", roles: ["executor", "storage"], state: "ready", protocol: 1, capabilities: ["linux"], signins: {}, probe: { os: "linux", arch: "amd64", docker: { engine: "28.1" }, pendingManualSteps: ["Mount the Docker engine"] }, lastSeen: T0 - 200_000, settings: false },
    ],
    requests: [
      { id: "r1", name: "pc", publicKey: pk(4), tailnetNode: "", tier: "member", roles: ["runner", "executor"], nonce: "n1", expiresAt: T0 + 240_000 },
      { id: "r2", name: "nas-2", publicKey: pk(5), tailnetNode: "node-2", tier: "linux-member", roles: ["executor"], nonce: "n2", expiresAt: T0 + 61_000 },
    ],
    approvers: [{ id: PHONE, name: "Phone", publicKey: pk(6) }],
    approverRequests: [{ id: "client:tablet-0001", name: "Tablet", publicKey: pk(7) }, { id: "client:phone-0002", name: "New phone", publicKey: pk(8), attested: true }],
    secrets: [
      { name: "sign-key", version: 2, scope: { roles: ["signing"] }, recipients: [], pending: ["desk-b"] },
      { name: "shared", version: 1, scope: { allMembers: true, devices: ["nas"] }, recipients: ["desk-a", "nas"], pending: [] },
    ],
    audit: [{ seq: 1, secret: "shared", version: 1, device: "nas", job: "backup", at: T0 - 7_200_000 }],
    auditProblem: local ? "Entry 2: chain broken" : "",
    leases: [{ resource: "deploy", holder: "gate", deviceId: "desk-a", generation: 3, expiresAt: T0 + 5_400_000 }],
    holds: [{ id: "h1", scope: "device:desk-b", source: "person", reason: "measuring", until: T0 + 60_000 }, { id: "h2", scope: "cluster", source: "person", reason: "trip", until: null }],
    share: [{ key: "agentPolicy", label: "Agent policy", value: "ab12", revision: 5 }],
    autoPlace: local,
    succession: local ? { standby: "desk-b", copying: true } : {},
    workers: [{ id: "w", name: "Worker", state: "cordoned", gateOffload: false }],
  };
}

/** A service in every state and with every kind of data. */
function servicesView(): DevicesView {
  const base = { detail: "", device: "desk-a", port: 8796, portProblem: "", requires: [] as string[], data: { kind: "none" } as ServiceView["data"], copiedAt: 0, targets: [] as string[], refusals: [] as ServiceView["refusals"] };
  return {
    ...sampleView(false),
    services: [
      { ...base, name: "builds", title: "Builds", state: "running", device: "desk-b", data: { kind: "folder", path: "~/Sites/example" }, copiedAt: T0 - 240_000, targets: ["desk-a"], refusals: [{ name: "nas", reason: "is a Linux member" }] },
      { ...base, name: "board", title: "Board", state: "moving", detail: "To Desk B", data: { kind: "folder", path: "~/board" } },
      { ...base, name: "media", title: "Media", state: "starting", detail: "Desk A: never answered", data: { kind: "shared", paths: ["/Volumes/one", "/Volumes/two"] }, portProblem: "Port 8796 is in use by another program." },
      { ...base, name: "private", title: "Private", state: "off", data: { kind: "device", device: "desk-a" } },
      { ...base, name: "signs", title: "Signs", state: "no-host", device: "", detail: "No eligible host: Desk B has no signing", requires: ["signing", "macos"] },
      { ...base, name: "new", title: "New", state: "waiting", device: "" },
    ],
  };
}

/** An upgrade in each state: offered, running with a device in every step, paused after a failure, finished. */
function upgradeViews(): DevicesView[] {
  const base: DevicesView = { ...sampleView(false), requests: [], approvers: [], approverRequests: [], secrets: [], audit: [], leases: [], holds: [], share: [], workers: [] };
  const build = { id: "v1.2.0-3-g0a1b2c3", date: "2026-12-23T10:00:00Z", digest: "d", platform: "macos" };
  const offer = { key: "upgrade.build", label: "Upgrade to 1.2.0 (3)", value: "{}", revision: 6 };
  const step = (s: UpgradeStep, detail = "") => ({ step: s, detail, since: T0, from: "v1.1.9", prior: "ready", attempt: 1, had: [], away: 0 });
  const steps: Array<[UpgradeStep, string]> = [["waiting", ""], ["waiting", "Waits until another device runs it"], ["held", "measuring"], ["offline", ""], ["separate", "Update its container image"], ["fetching", ""], ["draining", ""], ["installing", "Waiting for a turn"], ["checking", ""], ["soaking", ""], ["reverting", "It lost xcode"], ["done", ""], ["failed", "The new build didn't start"]];
  const devices = steps.map(([s], i) => ({ ...base.devices[2], id: `d${i}`, name: `Device ${i} ${s}`, probe: { build: ["v1.1.9", "v1.2.0-3-g0a1b2c3", "abc1234-dirty"][i % 3] } }));
  const rollout = { id: "u", build, state: "running" as const, reason: "", startedAt: T0, only: null, devices: Object.fromEntries(steps.map(([s, detail], i) => [`d${i}`, step(s, detail)])) };
  const views = [{ offer, build: build.id }, { rollout }, { rollout: { ...rollout, state: "paused" as const, reason: "Desk B: The new build didn't start" }, offer, build: build.id }, { rollout: { ...rollout, state: "done" as const } }, { rollout: { ...rollout, state: "aborted" as const }, offer, build: build.id }];
  return [{ ...base, local: true, upgrade: views[0] }, ...views.map((upgrade, i) => ({ ...base, devices: [base.devices[0], ...(i === 1 ? devices : devices.slice(-1))], upgrade }))];
}

/** What happens when the coordinator is lost, in each case. */
function successionViews(): DevicesView[] {
  const base: DevicesView = { ...sampleView(true), requests: [], approvers: [], approverRequests: [], secrets: [], audit: [], leases: [], holds: [], share: [], workers: [] };
  const devices = base.devices.map((d) => (d.id === "desk-b" ? { ...d, capabilities: ["kernel-copy", "macos"] } : d));
  const all: Array<DevicesView["succession"]> = [{}, { standby: "desk-b", copying: false }, { voters: { ready: 3, total: 3, leads: true } }, { voters: { ready: 2, total: 3, leads: true } }, { voters: { ready: 1, total: 3, leads: false } }];
  return [...all.map((succession) => ({ ...base, devices, succession })), { ...base, local: false, devices, succession: {} }, { ...base, devices: [devices[0], devices[2]], succession: {} }];
}

beforeAll(async () => {
  await cryptoReady();
});

/** "Add a device" for the owner's own window and for a paired phone, in every state it can be in. */
function adoptionCases(): Array<{ view: AdoptionView; section: unknown }> {
  const offer = { deviceId: "desk-b", name: "Desk B", system: "macOS 27.0", publicKey: "k", nonce: "n", tier: "member", roles: ["runner", "executor"], protocol: 1, expiresAt: T0 } as AdoptionView["found"][number]["offer"];
  const base = { alone: true, allowed: true, clustered: false, host: "desk-a", also: [{ key: "agentPolicy", label: "Agent policy", value: "ab12", revision: 5 }], found: [] };
  const views = [{}, { allowed: false }, { offering: "ready" }, { offering: "ready", sentTo: "Phone" }, { offering: "joining" }, { offering: "It failed." }, { found: [{ id: "r1", offer }] }, { alone: false, clustered: true, offering: "ready", found: [{ id: "r1", offer }] }]
    .flatMap((over) => [true, false].map((local): AdoptionView => ({ ...base, ...over, local })));
  return views.map((view) => ({ view, section: adoptionSection(view) }));
}

describe("Devices page", () => {
  it("builds the page the macOS host builds (shared fixture)", () => {
    const cases = [true, false].map((local) => ({ view: sampleView(local), sections: devicesSections(sampleView(local)) }));
    cases.push({ view: servicesView(), sections: devicesSections(servicesView()) });
    for (const view of successionViews()) cases.push({ view, sections: devicesSections(view) });
    for (const view of upgradeViews()) cases.push({ view, sections: devicesSections(view) });
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1" || !existsSync(FIXTURE)) {
      const phone = phoneKey();
      const text = approvalText({ requestId: "r1", publicKey: "k", tailnetNode: "", tier: "member", roles: ["runner"], nonce: "n", expiresAt: 1, code: "123456", signerId: PHONE });
      writeFileSync(FIXTURE, `${JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-devices-page.test.ts", cases, adoption: adoptionCases(), p256: { publicKey: phone.publicKey, text, signature: phone.sign(text) }, approver: approverText({ id: PHONE, name: "Phone", publicKey: "k", nonce: "n", signerId: "desk-a" }), revoke: approverRevokeText(PHONE, "k", 3, "desk-a") }, null, 1)}\n`);
    }
    const onDisk = JSON.parse(readFileSync(FIXTURE, "utf8"));
    expect(JSON.parse(JSON.stringify(cases))).toEqual(onDisk.cases);
    expect(JSON.parse(JSON.stringify(adoptionCases()))).toEqual(onDisk.adoption);
  });

  it("shows members, sign-ins, requests, secrets without values, leases and holds from a real kernel", () => {
    const { k, owner } = kernel();
    request(k);
    k.putSecret("nas-token", new TextEncoder().encode("CANARY-VALUE"), { devices: ["desk-a"] }, { id: "desk-a", key: owner });
    k.acquireLease("deploy", "gate", "desk-a", 60_000, T0);
    k.setHold({ scope: "cluster", source: "person", reason: "trip", until: null });
    const sections = devicesSections(devicesView(k, { local: false, now: T0, share: [], selfSettings: true }));
    expect(sections.map((s) => s.id)).toEqual(["cluster", "joinRequests", "member.desk-a", "approvers", "secrets", "secretAudit", "leases"]);
    const text = JSON.stringify(sections);
    expect(text).toContain("nas-token");
    expect(text).not.toContain("CANARY");
    // The code is shown on the joining device only; the page never gives it away.
    expect(text).not.toContain(k.pendingRequests(T0)[0].code);
    for (const f of sections.flatMap((s) => s.fields as Array<Record<string, unknown>>)) if (f.signed) expect(f.readOnly).toBe(true);
  });
});

describe("approval from a paired phone", () => {
  it("one tap admits a device, by code or over a verified tailnet route", () => {
    const { k, owner } = kernel();
    const phone = enroll(k, owner);
    expect(k.admit(approve(k, request(k), phone), T0).id).toBe("nas");
    expect(k.admit(approve(k, request(k, "nas-2", "node-2", 3), phone), T0).id).toBe("nas-2");
  });

  it("refuses an unenrolled phone, a wrong code, a widened, altered, replayed or expired approval, and a revoked phone", () => {
    const { k, owner } = kernel();
    const phone = phoneKey();
    const r = request(k);
    expect(code(() => k.admit(approve(k, r, phone), T0))).toBe("bad-approver");
    enroll(k, owner, phone);
    expect(code(() => k.admit(approve(k, r, phoneKey()), T0))).toBe("bad-signature");
    expect(code(() => k.admit(approve(k, r, phone, { roles: ["executor", "storage"] }), T0))).toBe("widened");
    expect(code(() => k.admit({ ...approve(k, r, phone), roles: [] }, T0))).toBe("bad-signature");
    expect(code(() => k.admit(approve(k, r, phone, { code: r.code === "000000" ? "111111" : "000000" }), T0))).toBe("wrong-code");
    expect(code(() => k.admit(approve(k, r, phone), T0 + 6 * 60_000))).toBe("expired");
    const again = request(k, "nas", undefined, 4);
    const good = approve(k, again, phone);
    expect(code(() => k.admit(good, T0))).toBe("accepted");
    expect(code(() => k.admit(good, T0))).toBe("replayed");
    const text = approverRevokeText(PHONE, phone.publicKey, k.epoch, "desk-a");
    k.revokeApprover(PHONE, { signerId: "desk-a", signature: sign(text, owner.secretKey) }, T0);
    expect(code(() => k.admit(approve(k, request(k, "late", undefined, 5), phone), T0))).toBe("bad-approver");
    expect(code(() => k.requestApprover({ id: PHONE, name: "Phone", publicKey: phone.publicKey }, T0))).toBe("revoked-key");
  });

  it("a phone cannot enroll itself or another phone; it can remove a member", () => {
    const { k, owner } = kernel();
    const phone = enroll(k, owner);
    k.admit(approve(k, request(k), phone), T0);
    const other = phoneKey();
    const r = k.requestApprover({ id: "client:other-0001", name: "Other", publicKey: other.publicKey }, T0);
    expect(code(() => k.addApprover(r.id, { signerId: r.id, signature: other.sign(approverText({ ...r, signerId: r.id })) }, T0))).toBe("bad-approver");
    expect(code(() => k.addApprover(r.id, { signerId: PHONE, signature: phone.sign(approverText({ ...r, signerId: PHONE })) }, T0))).toBe("bad-approver");
    const nas = k.device("nas")!;
    expect(code(() => k.remove("nas", { signerId: PHONE, signature: other.sign(removalText("nas", nas.publicKey, k.epoch, PHONE, false)), lost: false }, T0))).toBe("bad-signature");
    k.remove("nas", { signerId: PHONE, signature: phone.sign(removalText("nas", nas.publicKey, k.epoch, PHONE, false)), lost: false }, T0);
    expect(k.device("nas")!.state).toBe("removed");
  });
});

describe("signed settings and member settings", () => {
  it("a permission mode needs a signature; the row keeps its own revision", () => {
    const { k, owner } = kernel();
    const phone = enroll(k, owner);
    k.setClusterSetting("backend", "s:Codex", 0);
    expect(code(() => k.setClusterSetting("claudePermissionMode", "s:bypassPermissions", 1))).toBe("unsigned");
    k.setClusterSetting("claudePermissionMode", "s:plan", 1, { signerId: PHONE, signature: phone.sign(settingText("claudePermissionMode", "s:plan", 2, PHONE)) });
    k.setClusterSetting("claudeModel", "s:x", 2);
    const rows = k.settingRows(1);
    expect(rows.map((r) => [r.key, r.revision])).toEqual([["claudePermissionMode", 2], ["claudeModel", 3]]);
    expect(k.verifySignedSettings(rows)).toEqual([]);
    expect(k.verifySignedSettings([{ ...rows[0], value: "s:bypassPermissions" }])).toEqual(["claudePermissionMode"]);
  });

  it("a queued change expires instead of applying later, and only its device can answer it", () => {
    const { k } = kernel();
    const id = k.queueCommand("desk-a", "{}", T0);
    expect(k.pendingCommands("desk-a", T0 + 5000)).toHaveLength(1);
    expect(k.pendingCommands("desk-a", T0 + 10_001)).toHaveLength(0);
    k.answerCommand("other", id, "x");
    expect(k.commandResult(id)).toBeNull();
    k.answerCommand("desk-a", id, "ok");
    expect(k.commandResult(id)).toBe("ok");
  });
});
