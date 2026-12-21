// Cross-host fixtures (phase 1 item 9). The TypeScript kernel writes
// Tests/Fixtures/cluster/parity.json with CANTRIP_WRITE_CLUSTER_FIXTURES=1; every run
// re-derives the deterministic parts and fails if the checked-in file has drifted.
// The macOS host's ClusterParityXCTests reads the same file.
import { existsSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel, type SecretEnvelope } from "../src/main/host/cluster/kernel";
import { approvalText, auditText, checkProtocol, removalText, requestAuthText, sanitizeCapabilities, settingText } from "../src/main/host/cluster/protocol";
import { mulberry32, place, randomScenario } from "../src/main/host/cluster/placement";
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
  const placements = Array.from({ length: 300 }, () => {
    const s = randomScenario(rand);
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
    migration: { input: workersFixture, output: migrateWorkers(workersFixture).entries },
  };
}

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
      writeFileSync(FIXTURE, `${JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-fixtures.test.ts", ...det, sealed: sealedParts() })}\n`);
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
