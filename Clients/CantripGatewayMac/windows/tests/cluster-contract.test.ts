// Two releases in one cluster (design section 14.1). A recording holds everything a coordinator and a
// member of one release said to each other, and that coordinator's records. This build has to serve the
// recorded requests, follow the recorded replies and open the recorded records.
//
// `Scripts/cluster-contract-replay` runs this both ways between the previous release and this one:
//   CANTRIP_CLUSTER_CONTRACT_DIR  the recordings to replay (default Tests/Fixtures/cluster/contract)
//   CANTRIP_CLUSTER_CONTRACT_OUT  writes this build's own recordings there
// The macOS twin is Tests/ClusterHostTests/ClusterContractXCTests.swift. This file also runs inside older
// releases, so it uses only what windows-v0.5.11 has.
import { mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { HostMember } from "../src/main/host/cluster/hostMember";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { fileKeyStore } from "../src/main/host/cluster/keyStore";
import { MemberAgent, type Fetch } from "../src/main/host/cluster/member";
import type { ProbeReport } from "../src/main/host/cluster/probe";
import { approvalText, settingText, type DeviceTier } from "../src/main/host/cluster/protocol";
import { ClusterService } from "../src/main/host/cluster/service";

type Json = Record<string, any>;
const START = 1_766_300_000_000;
const FOLDER = process.env.CANTRIP_CLUSTER_CONTRACT_DIR || join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "contract");
const OUT = process.env.CANTRIP_CLUSTER_CONTRACT_OUT;
const HEARTBEAT = "/cluster/v1/heartbeat";
const root = mkdtempSync(join(tmpdir(), "cantrip-cluster-contract-"));
let folders = 0;

beforeAll(cryptoReady);
afterAll(() => rmSync(root, { recursive: true, force: true }));

const freshDir = () => join(root, String(folders++));
const key = (n: number) => generateDeviceKey(Buffer.alloc(32, n));
const headersOf = (h: Json) => ({ device: h["x-cantrip-device"], ts: h["x-cantrip-ts"], nonce: h["x-cantrip-nonce"], signature: h["x-cantrip-signature"] });

/** A coordinator with its records in a file, founded by the first join as on a real PC. */
function coordinator(seed: number) {
  const box = { now: START, kernel: null as ClusterKernel | null };
  const dir = freshDir();
  const service = new ClusterService({
    kernel: () => box.kernel,
    now: () => box.now,
    found: () => {
      box.kernel = ClusterKernel.open(join(dir, "kernel.sqlite"));
      box.kernel.found({ clusterName: "desk-a", device: { id: "desk-a", name: "desk-a", publicKey: key(seed).publicKey, tier: "member", capabilities: ["windows"], probe: {}, signins: {} } }, box.now);
      return box.kernel;
    },
  });
  return { box, service };
}

/** A member of either tier whose requests go to `http`. */
function member(tier: DeviceTier, seed: number, http: Fetch, clock: () => number) {
  const dir = freshDir();
  const keys = fileKeyStore(join(dir, "device-key.json"));
  mkdirSync(dir, { recursive: true });
  keys.save(key(seed));
  const values: Record<string, string> = {}, commands: Json[] = [];
  const probe = (os: string, capabilities: string[]) => ({ protocol: 1, capabilities, signins: tier === "member" ? { claude: "verified" } : {}, details: { os, arch: "amd64", totalRamGB: 32, freeRamGB: 20 } }) as unknown as ProbeReport;
  if (tier === "linux-member") {
    const agent = new MemberAgent(dir, tier, http, clock, dir, keys);
    agent.lastProbe = probe("Linux", ["linux", "arch:amd64"]);
    return { agent, values, commands, beat: () => agent.heartbeat(false) };
  }
  const agent = new HostMember(dir, keys, http, clock);
  agent.local = {
    apply: (k, text) => ((values[k] = text), { stored: text }),
    settings: () => ({ revision: "r1", manifest: { version: 1, pages: [{ id: "home", title: "Home & tabs", sections: [] }] } }),
    run: async (command) => (commands.push(command), { result: { saved: true } }),
    probe: async () => probe("Windows", ["windows", "arch:amd64"]),
    applyBundle: () => [],
  };
  return { agent, values, commands, beat: () => agent.beat() };
}

/** What has to be true at the end, whichever build plays the coordinator. */
function expectation(k: ClusterKernel, steps: Json[]): Json {
  const id = steps.find((s) => s.do === "approve")!.approval.requestId as string;
  const device = k.device(k.joinRequest(id)!.deviceId)!;
  const own = k.deviceSettings(device.id);
  return {
    device: device.id, state: device.state, roles: [...device.roles].sort(), capabilities: [...device.capabilities].sort(), settings: k.clusterSettings(),
    answered: steps.filter((s) => s.do === "command" && k.commandResult(s.id) !== null).length, ...(own ? { manifest: own.revision } : {}),
  };
}

async function record(tier: DeviceTier): Promise<Json> {
  const { box, service } = coordinator(1);
  const steps: Json[] = [];
  const name = tier === "member" ? "desk-b" : "nas";
  const m = member(tier, 2, async (url, init) => {
    const path = new URL(url).pathname;
    const headers = Object.fromEntries(Object.entries(init.headers).filter(([h]) => h.startsWith("x-cantrip-")));
    const reply = service.handle(init.method, path, headersOf(headers), init.body ?? "");
    const json = JSON.parse(JSON.stringify(reply.body)) as Json;
    steps.push({ do: "exchange", at: box.now, method: init.method, path, headers, body: init.body ?? "", status: reply.status, reply: json });
    return { status: reply.status, json: async () => json };
  }, () => box.now);
  await m.agent.requestJoin("http://127.0.0.1:1", { deviceId: name, name });
  box.now += 1000;
  expect(await m.agent.pollJoin()).toBe("pending");

  const k = box.kernel!;
  const owner = { id: "desk-a", key: key(1) };
  const request = k.pendingRequests(box.now)[0];
  const unsigned = k.approvalFor(request, owner.id, request.requestedRoles, box.now, request.code);
  const approval = { ...unsigned, signature: sign(approvalText(unsigned), owner.key.secretKey) };
  k.admit(approval, box.now);
  steps.push({ do: "approve", at: box.now, approval });
  box.now += 1000;
  expect(await m.agent.pollJoin()).toBe("admitted");

  if (tier === "member") {
    const signature = sign(settingText("permissionMode", "ask", 1, owner.id), owner.key.secretKey);
    k.setClusterSetting("permissionMode", "ask", 0, { signerId: owner.id, signature });
    steps.push({ do: "setting", at: box.now, key: "permissionMode", value: "ask", base: 0, signerId: owner.id, signature });
    k.setClusterSetting("exampleSetting", "on", 1);
    steps.push({ do: "setting", at: box.now, key: "exampleSetting", value: "on", base: 1 });
  } else {
    const envelope = k.putSecret("example", Buffer.from("made up"), { devices: [name] }, owner);
    steps.push({ do: "secret", at: box.now, name: "example", envelope: JSON.stringify(envelope) });
  }
  expect(await m.beat()).toBe("ok");
  if (tier === "linux-member") await (m.agent as MemberAgent).openSecret("example");

  box.now += 2000;
  const hold = k.setHold({ scope: `device:${name}`, source: "owner", reason: "A long run", until: null });
  steps.push({ do: "hold", at: box.now, id: hold.id, scope: hold.scope, source: hold.source, reason: hold.reason });
  if (tier === "member") {
    const body = '{"changes":{"exampleSlots":3}}';
    steps.push({ do: "command", at: box.now, id: k.queueCommand(name, body, box.now), device: name, body });
  }
  expect(await m.beat()).toBe("ok");
  box.now += 2000;
  k.drain(name, box.now + 600_000, box.now);
  steps.push({ do: "drain", at: box.now, device: name, deadline: box.now + 600_000 });
  expect(await m.beat()).toBe("ok");
  box.now += 2000;
  expect(await m.beat()).toBe("ok");

  const tables = k.db.prepare("SELECT name, sql FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").all() as Json[];
  const rows = Object.fromEntries(tables.map((t) => [t.name, k.db.prepare(`SELECT * FROM ${t.name}`).all() as Json[]]).filter(([, r]) => r.length));
  const recording = { host: "windows", tier, ownerSeed: 1, memberSeed: 2, steps, kernel: { schema: tables.map((t) => t.sql as string), rows }, expect: expectation(k, steps) };
  k.close();
  return JSON.parse(JSON.stringify(recording)) as Json;
}

/** Recorded requests, unchanged and with their signatures, against this build's coordinator. */
function serve(recording: Json): void {
  const { box, service } = coordinator(recording.ownerSeed);
  for (const [n, step] of (recording.steps as Json[]).entries()) {
    box.now = step.at;
    const what = `step ${n} (${step.do} ${step.path ?? ""})`;
    if (step.do === "exchange") {
      const reply = service.handle(step.method, step.path, headersOf(step.headers), step.body);
      const now = reply.body as Json, was = step.reply as Json;
      expect({ what, status: reply.status, error: now.error }).toEqual({ what, status: step.status, error: was.error });
      for (const field of ["state", "settingsRevision"]) expect(now[field], `${what} ${field}`).toEqual(was[field]);
      for (const field of ["commands", "holds", "secrets", "settings"]) expect(now[field]?.length ?? 0, `${what} ${field}`).toBe(was[field]?.length ?? 0);
      // The owner's recorded approval names the recorded request.
      if (now.requestId) box.kernel!.db.prepare("UPDATE join_requests SET id = ?, code = ? WHERE id = ?").run(was.requestId, was.code, now.requestId);
      continue;
    }
    const k = box.kernel!;
    if (step.do === "approve") k.admit(step.approval, step.at);
    else if (step.do === "setting") k.setClusterSetting(step.key, step.value, step.base, step.signature ? { signerId: step.signerId, signature: step.signature } : undefined);
    else if (step.do === "hold") k.setHold({ scope: step.scope, source: step.source, reason: step.reason, until: null });
    else if (step.do === "command") k.db.prepare("UPDATE device_commands SET id = ? WHERE id = ?").run(step.id, k.queueCommand(step.device, step.body, step.at));
    else if (step.do === "secret") k.db.prepare("INSERT INTO secrets (name, envelope) VALUES (?, ?)").run(step.name, step.envelope);
    else if (step.do === "drain") k.drain(step.device, step.deadline, step.at);
    else throw new Error(`${what}: this build can't replay it`);
  }
  expect(expectation(box.kernel!, recording.steps)).toEqual(recording.expect);
  box.kernel!.close();
}

/** Recorded replies, unchanged, for this build's member. */
async function follow(recording: Json): Promise<void> {
  const left = (recording.steps as Json[]).filter((s) => s.do === "exchange");
  let now = START;
  const m = member(recording.tier, recording.memberSeed, async (url, init) => {
    // Anything the recorded coordinator was never asked is unknown to it.
    const i = left.findIndex((s) => s.path === new URL(url).pathname && s.method === init.method);
    if (i < 0) return { status: 404, json: async () => ({}) };
    const [step] = left.splice(i, 1);
    now = step.at;
    return { status: step.status, json: async () => structuredClone(step.reply) };
  }, () => now);
  const name = recording.expect.device as string;
  await m.agent.requestJoin("http://127.0.0.1:1", { deviceId: name, name });
  await m.agent.pollJoin();
  expect(await m.agent.pollJoin()).toBe("admitted");
  while (left.some((s) => s.path === HEARTBEAT)) {
    expect(await m.beat()).toBe("ok");
    if (left.some((s) => s.path.startsWith("/cluster/v1/secret/"))) expect(Buffer.from(await m.agent.openSecret("example")).toString()).toBe("made up");
  }
  const got = m.agent.membership()!;
  expect({ state: got.state, roles: [...got.roles].sort(), settings: m.values, answered: m.commands.length }).toEqual({ state: recording.expect.state, roles: recording.expect.roles, settings: recording.expect.settings, answered: recording.expect.answered });
}

/** The recorded coordinator's records, opened by this build after an upgrade. */
function open(recording: Json): void {
  const dir = freshDir(), path = join(dir, "kernel.sqlite");
  mkdirSync(dir, { recursive: true });
  const db = new DatabaseSync(path);
  for (const sql of recording.kernel.schema as string[]) db.exec(sql);
  for (const [table, rows] of Object.entries(recording.kernel.rows as Record<string, Json[]>)) {
    for (const row of rows) db.prepare(`INSERT INTO ${table} (${Object.keys(row).join(", ")}) VALUES (${Object.keys(row).map(() => "?").join(", ")})`).run(...(Object.values(row) as string[]));
  }
  db.close();
  const k = ClusterKernel.open(path);
  expect(expectation(k, recording.steps)).toEqual(recording.expect);
  expect(k.coordinatorId).toBe("desk-a");
  expect(k.verifySignedSettings(k.settingRows())).toEqual([]);
  // And it goes on from there.
  const next = k.settingsRevision + 1;
  expect(k.setClusterSetting("permissionMode", "auto", next - 1, { signerId: "desk-a", signature: sign(settingText("permissionMode", "auto", next, "desk-a"), key(1).secretKey) })).toBe(next);
  expect(k.uncordon(recording.expect.device).state).toBe("ready");
  k.close();
}

/** Every field with its type, whatever its value. */
function shape(value: unknown, path = ""): string[] {
  if (Array.isArray(value)) return path === ".steps" ? value.flatMap((v, i) => shape(v, `${path}[${i}]`)) : [`${path}[]`, ...value.flatMap((v) => shape(v, `${path}[]`))];
  if (value === null) return [`${path}:null`];
  if (typeof value === "object") return [`${path}{}`, ...Object.entries(value as Json).flatMap(([k, v]) => shape(v, `${path}.${k}`))];
  if (typeof value !== "string") return [`${path}:number`];
  if (path.startsWith(".kernel.schema")) return [`${path} ${value}`];
  return value.startsWith("{") ? shape(JSON.parse(value), `${path}$`) : [`${path}:text`];
}

describe("releases in one cluster", () => {
  if (OUT) {
    it("records what this build says", async () => {
      mkdirSync(OUT, { recursive: true });
      for (const [file, tier] of [["windows", "member"], ["linux", "linux-member"]] as const) writeFileSync(join(OUT, `${file}.json`), JSON.stringify(await record(tier), null, 2) + "\n");
      console.log("CONTRACT: windows and linux recorded");
    });
    return;
  }

  const files = readdirSync(FOLDER).filter((f) => f.endsWith(".json")).sort();
  it("has recordings", () => expect(files.length).toBeGreaterThan(0));
  for (const file of files) {
    const recording = JSON.parse(readFileSync(join(FOLDER, file), "utf8")) as Json;
    it(`serves the requests of ${file}`, () => serve(recording));
    it(`follows the replies of ${file}`, () => follow(recording));
    if (recording.host === "windows") it(`opens the records of ${file}`, () => open(recording));
  }

  // Another release's recordings are in place of this build's own.
  if (process.env.CANTRIP_CLUSTER_CONTRACT_DIR) return;
  // A change to the wire or the records needs a new recording: run this file with
  // CANTRIP_CLUSTER_CONTRACT_OUT set to Tests/Fixtures/cluster/contract.
  it.each([["windows.json", "member"], ["linux.json", "linux-member"]] as const)("%s is what this build says", async (file, tier) => {
    const checkedIn = JSON.parse(readFileSync(join(FOLDER, file), "utf8")) as Json;
    expect([...new Set(shape(await record(tier)))].sort()).toEqual([...new Set(shape(checkedIn))].sort());
  });
});
