// Cross-host fixtures (phase 1 item 9). The TypeScript kernel writes
// Tests/Fixtures/cluster/parity.json with CANTRIP_WRITE_CLUSTER_FIXTURES=1; every run
// re-derives the deterministic parts and fails if the checked-in file has drifted.
// The macOS host's ClusterParityXCTests reads the same file.
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel, type SecretEnvelope } from "../src/main/host/cluster/kernel";
import { approvalText, auditText, checkProtocol, removalText, requestAuthText, sanitizeCapabilities, settingText } from "../src/main/host/cluster/protocol";
import { mulberry32, place, randomScenario } from "../src/main/host/cluster/placement";
import { beginIntent, checkSession, finishIntent, intents, moveSession, placedSessions, recoverSession, repositoryRemote, returnSessions, setSessionClosed, session } from "../src/main/host/cluster/sessions";
import { migrateWorkers } from "../src/main/host/cluster/migration";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "parity.json");
const T0 = 1_766_300_000_000;

function seedHex(n: number): string {
  return Buffer.alloc(32, n).toString("hex");
}

function deterministic() {
  const owner = generateDeviceKey(Buffer.from(seedHex(1), "hex"));
  const member = generateDeviceKey(Buffer.from(seedHex(2), "hex"));
  const approval = { requestId: "req-1", publicKey: member.publicKey, tailnetNode: "", tier: "linux-member" as const, roles: ["storage", "executor"] as ("storage" | "executor")[], nonce: "nonce-1", expiresAt: T0 + 300_000, code: "123456", signerId: "desk-a" };
  const texts = {
    approval: approvalText(approval),
    removal: removalText("nas", member.publicKey, 7, "desk-a", true),
    request: requestAuthText("nas", "post", "/cluster/v1/heartbeat", T0, "n1", hashHex("{}")),
    setting: settingText("agentPolicy", "v1", 4, "desk-a"),
    audit: auditText({ seq: 1, prev: "genesis", secret: "s", version: 1, device: "nas", job: "j", at: T0 }),
  };
  const signatures = Object.fromEntries(Object.entries(texts).map(([k, v]) => [k, sign(v, owner.secretKey)]));
  const hashes = ["", "a", "cantrip", texts.approval].map((t) => ({ text: t, blake2b: hashHex(t) }));
  const protocol = [
    [3, 2],
    [3, 4],
    [3, 1],
    [3, 5],
    [1, 0],
    [1, 2],
    [2, 0],
  ].map(([local, remote]) => ({ local, remote, ok: checkProtocol(local, remote, "pc").ok }));
  const sanitize = sanitizeCapabilities("linux-member", ["linux", "signing", "backend:claude", "private:mail", "simulator", "docker", "arch:amd64", "xcode"]);
  const rand = mulberry32(42);
  const placements = Array.from({ length: 300 }, (_, i) => {
    const s = randomScenario(rand);
    if (i % 2) s.work.near = [s.devices[i % s.devices.length].id];
    return { ...s, expected: place(s.devices, s.work).deviceId };
  });
  const prng = Array.from({ length: 5 }, ((r) => () => r())(mulberry32(7)));
  const workersFixture = JSON.stringify({
    version: 1,
    workers: [
      { id: "studio", label: "Studio", transport: "ssh", sshTarget: "studio", os: "macos", arch: "arm64", maxSlots: 4, capabilities: ["xcode", "gpu-metal"], gateOffload: { enabled: false, protectedProcesses: ["bench"] } },
      { id: "macbook", transport: "ssh", sshTarget: "macbook", os: "macos", arch: "arm64", maxSlots: 2, capabilities: ["swift-macos"] },
      { id: "winpc", transport: "ssh", sshTarget: "winpc", os: "windows", arch: "x86_64", maxSlots: 2, capabilities: ["windows"], enabled: false, gateOffload: { enabled: true, exclusiveLeases: ["x"], maxProbeSeconds: 2 } },
    ],
  });
  return {
    keys: { ownerSeed: seedHex(1), memberSeed: seedHex(2), ownerPublic: owner.publicKey, memberPublic: member.publicKey },
    approval,
    texts,
    signatures,
    hashes,
    protocol,
    sanitize,
    prng,
    placements,
    sessions: sessionScript(),
    remotes: REMOTES.map((text) => ({ text, expected: repositoryRemote(text) })),
    migration: { input: workersFixture, output: migrateWorkers(workersFixture).entries },
  };
}

const KEY = (text: string) => createHash("sha256").update(text).digest("hex");

/** One script of moves with what each step gives; the macOS kernel replays it. */
function sessionScript() {
  const k = ClusterKernel.open(":memory:");
  const add = (id: string, key: number, state: string) =>
    k.db
      .prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES (?,?,?,'member','[\"runner\"]',?,0,'[]','{}','{}',1,?,0)")
      .run(id, id, generateDeviceKey(Buffer.from(seedHex(key), "hex")).publicKey, state, key);
  k.found({ clusterName: "f", device: { id: "desk-a", name: "desk-a", publicKey: generateDeviceKey(Buffer.from(seedHex(1), "hex")).publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, T0);
  add("desk-b", 2, "ready");
  add("desk-c", 3, "cordoned");
  add("desk-d", 4, "ready");
  const steps: Array<{ op: string; id: string; from?: string; to?: string; device?: string; epoch?: number; intent?: string; key?: string; state?: string; at?: number }> = [
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 0 },
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 0 },
    { op: "check", id: "tab-1", device: "desk-b", epoch: 1 },
    { op: "check", id: "tab-1", device: "desk-a", epoch: 0 },
    { op: "check", id: "tab-1", device: "desk-b", epoch: 0 },
    { op: "move", id: "tab-1", from: "desk-b", to: "desk-b", epoch: 1 },
    { op: "move", id: "tab-1", from: "desk-b", to: "desk-c", epoch: 1 },
    { op: "move", id: "tab-1", from: "desk-b", to: "desk-z", epoch: 1 },
    { op: "move", id: "../x", from: "desk-a", to: "desk-b", epoch: 0 },
    { op: "move", id: "tab-2", from: "desk-a", to: "desk-b", epoch: 0 },
    { op: "close", id: "tab-2" },
    { op: "move", id: "tab-2", from: "desk-b", to: "desk-a", epoch: 1 },
    { op: "move", id: "tab-1", from: "desk-b", to: "desk-a", epoch: 1 },
    { op: "check", id: "tab-1", device: "desk-b", epoch: 1 },
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 2 },
    // Actions outside the device: one done before the last copy went out, one after it, one never reported.
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 2, intent: "i-0", key: KEY("push"), at: 100 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-0", key: "not a hash", at: 100 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-1", key: KEY("push"), at: 100 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-1", key: KEY("push"), at: 101 },
    { op: "finish", id: "tab-1", device: "desk-a", intent: "i-1", state: "done", at: 110 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-1", state: "done", at: 110 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-1", state: "failed", at: 111 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-2", key: KEY("deploy"), at: 200 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-2", state: "done", at: 210 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-3", key: KEY("message"), at: 220 },
    { op: "recover", id: "tab-1", from: "desk-b", to: "desk-a", epoch: 3, at: 150 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 3, intent: "i-4", key: KEY("other"), at: 230 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-3", state: "done", at: 231 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 4, intent: "i-5", key: KEY("push"), at: 240 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 4, intent: "i-6", key: KEY("deploy"), at: 241 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 4, intent: "i-7", key: KEY("message"), at: 242 },
    { op: "finish", id: "tab-1", device: "desk-a", intent: "i-7", state: "done", at: 250 },
    { op: "finish", id: "tab-1", device: "desk-a", intent: "i-6", state: "ended", at: 251 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 4, intent: "i-8", key: KEY("message"), at: 252 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 4, intent: "i-9", key: KEY("deploy"), at: 3_000_000_000 },
    { op: "begin", id: "tab-9", device: "desk-a", epoch: 0, intent: "i-9", key: KEY("deploy"), at: 3_000_000_001 },
    // One whose turn ended before its result was seen may have happened too.
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 4 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 5, intent: "i-10", key: KEY("ten"), at: 3_000_000_010 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-10", state: "done", at: 3_000_000_011 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 5, intent: "i-11", key: KEY("eleven"), at: 3_000_000_012 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-11", state: "ended", at: 3_000_000_013 },
    { op: "recover", id: "tab-1", from: "desk-b", to: "desk-a", epoch: 5, at: 3_000_000_005 },
    // A removed device: its tab is what it was when it left.
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 6 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 7, intent: "i-12", key: KEY("twelve"), at: 3_000_000_020 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-12", state: "done", at: 3_000_000_021 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 7, intent: "i-13", key: KEY("thirteen"), at: 3_000_000_022 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-13", state: "ended", at: 3_000_000_023 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 7, intent: "i-14", key: KEY("fourteen"), at: 3_000_000_024 },
    { op: "return", id: "tab-1", device: "desk-b" },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 8, intent: "i-15", key: KEY("twelve"), at: 3_000_000_030 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 8, intent: "i-16", key: KEY("thirteen"), at: 3_000_000_031 },
    // Acted at home, then on desk-b, then on desk-d, which is removed: the tab that comes back knows only of the first.
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 8, intent: "i-17", key: KEY("home"), at: 3_000_000_040 },
    { op: "finish", id: "tab-1", device: "desk-a", intent: "i-17", state: "done", at: 3_000_000_041 },
    { op: "move", id: "tab-1", from: "desk-a", to: "desk-b", epoch: 8 },
    { op: "begin", id: "tab-1", device: "desk-b", epoch: 9, intent: "i-18", key: KEY("eighteen"), at: 3_000_000_042 },
    { op: "finish", id: "tab-1", device: "desk-b", intent: "i-18", state: "done", at: 3_000_000_043 },
    { op: "move", id: "tab-1", from: "desk-b", to: "desk-d", epoch: 9 },
    { op: "begin", id: "tab-1", device: "desk-d", epoch: 10, intent: "i-19", key: KEY("nineteen"), at: 3_000_000_044 },
    { op: "finish", id: "tab-1", device: "desk-d", intent: "i-19", state: "done", at: 3_000_000_045 },
    { op: "return", id: "tab-1", device: "desk-d" },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 11, intent: "i-20", key: KEY("eighteen"), at: 3_000_000_046 },
    { op: "begin", id: "tab-1", device: "desk-a", epoch: 11, intent: "i-21", key: KEY("home"), at: 3_000_000_047 },
  ];
  return steps.map((s) => {
    let result = "ok";
    try {
      if (s.op === "move") moveSession(k, s.id, s.from!, s.to!, s.epoch!);
      else if (s.op === "check") checkSession(k, s.id, s.device!, s.epoch!);
      else if (s.op === "recover") recoverSession(k, s.id, s.from!, s.to!, s.epoch!, s.at!);
      else if (s.op === "begin") result = beginIntent(k, s.intent!, s.id, s.device!, s.epoch!, "deploy", s.key!, s.at!) ?? "ok";
      else if (s.op === "finish") finishIntent(k, s.intent!, s.id, s.device!, s.state!, s.at!);
      else if (s.op === "return") returnSessions(k, s.device!);
      else setSessionClosed(k, s.id, true);
    } catch (e) {
      result = (e as { code: string }).code;
    }
    const after = session(k, s.id);
    return { ...s, result, after: `${after.deviceId}@${after.epoch}${after.closed ? " closed" : ""}`, placed: placedSessions(k).map((p) => p.id), intents: intents(k, s.id).map((i) => `${i.id} ${i.state}`) };
  });
}

// Written apart, so made-up addresses here and in the fixture don't read as someone's email.
const AT = "@";

const REMOTES = [
  "https://github.com/Example/Repo.git",
  `https://user:token${AT}github.com/example/repo`,
  `git${AT}github.com:Example/repo.git`,
  `ssh://git${AT}git.example.org:2222/Team/App.git`,
  `git${AT}git.example.org:Team/App`,
  "https://git.example.org/Team/App/",
  "/Users/someone/repo",
  "file:///srv/repo",
  "../repo",
  "ext::sh -c id",
  "ext::id",
  "https://-oProxyCommand=id/x",
  "C:\\work\\repo",
  "--upload-pack=x:y",
  "https://git.example.org/a?token=x",
  "",
];

/** Random parts: a sealed envelope and an audit chain the macOS host must open and verify. */
function sealedParts() {
  const owner = generateDeviceKey(Buffer.from(seedHex(1), "hex"));
  const member = generateDeviceKey(Buffer.from(seedHex(2), "hex"));
  const k = ClusterKernel.open(":memory:");
  k.found({ clusterName: "fixture", device: { id: "desk-a", name: "desk-a", publicKey: owner.publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, T0);
  const { request, code } = k.requestJoin({ deviceId: "nas", name: "nas", publicKey: member.publicKey, tier: "linux-member", requestedRoles: ["executor"], nonce: "n", protocol: 1 }, T0);
  const unsigned = k.approvalFor(request, "desk-a", ["executor"], T0, code);
  k.admit({ ...unsigned, signature: sign(approvalText(unsigned), owner.secretKey) }, T0);
  const envelope = k.putSecret("fixture-secret", new TextEncoder().encode("fixture-value"), { devices: ["nas"] }, { id: "desk-a", key: owner });
  for (let i = 0; i < 3; i++) k.appendAudit({ secret: "fixture-secret", version: 1, job: `job-${i}`, at: T0 + i }, { id: "nas", key: member });
  return { envelope, plaintext: "fixture-value", audit: k.auditEntries() };
}

beforeAll(async () => {
  await cryptoReady();
});

describe("cross-host parity fixture", () => {
  it("matches the checked-in fixture (or writes it with CANTRIP_WRITE_CLUSTER_FIXTURES=1)", () => {
    const det = deterministic();
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1" || !existsSync(FIXTURE)) {
      mkdirSync(dirname(FIXTURE), { recursive: true });
      writeFileSync(FIXTURE, `${JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-fixtures.test.ts", ...det, sealed: sealedParts() }).replaceAll(AT, "\\u0040")}\n`);
    }
    const onDisk = JSON.parse(readFileSync(FIXTURE, "utf8"));
    const { generatedBy: _g, sealed, ...rest } = onDisk;
    expect(rest).toEqual(JSON.parse(JSON.stringify(det)));
    // The checked-in sealed parts still open and verify here too.
    const env = sealed.envelope as SecretEnvelope;
    const k = ClusterKernel.open(":memory:");
    const owner = generateDeviceKey(Buffer.from(det.keys.ownerSeed, "hex"));
    const member = generateDeviceKey(Buffer.from(det.keys.memberSeed, "hex"));
    k.found({ clusterName: "f", device: { id: "desk-a", name: "desk-a", publicKey: owner.publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, T0);
    k.db.prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES ('nas','nas',?,'linux-member','[\"executor\"]','ready',0,'[]','{}','{}',1,0,0)").run(member.publicKey);
    expect(new TextDecoder().decode(k.openSecret("fixture-secret", { id: "nas", key: member }, env))).toBe(sealed.plaintext);
  });
});
