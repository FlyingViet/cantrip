// Cluster phase 1 item 7: the sealed secret store and the canary-secret gate.
// The canary is random per run and is never printed; checks count occurrences.
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, hashHex, sign, type DeviceKeyPair } from "../src/main/host/cluster/crypto";
import { ClusterKernel, type SecretEnvelope } from "../src/main/host/cluster/kernel";
import { approvalText, auditText, removalText, type Role } from "../src/main/host/cluster/protocol";
import { maskForms, runWithClusterSecrets } from "../src/main/host/cluster/deliver";

const T0 = 1_766_300_000_000;
const dirs: string[] = [];

function seed(n: number): Uint8Array {
  return new Uint8Array(32).fill(n);
}

function join3(k: ClusterKernel, owner: DeviceKeyPair, id: string, key: DeviceKeyPair, tier: "member" | "linux-member", roles: Role[]): void {
  const { request, code } = k.requestJoin({ deviceId: id, name: id, publicKey: key.publicKey, tier, requestedRoles: roles, nonce: `n-${id}`, protocol: 1 }, T0);
  const unsigned = k.approvalFor(request, "desk-a", roles, T0, code);
  k.admit({ ...unsigned, signature: sign(approvalText(unsigned), owner.secretKey) }, T0);
}

interface World {
  k: ClusterKernel;
  owner: DeviceKeyPair;
  studio: DeviceKeyPair;
  nas: DeviceKeyPair;
  dir: string;
}

const kernels: ClusterKernel[] = [];

function world(onDisk = false): World {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-cluster-"));
  dirs.push(dir);
  const owner = generateDeviceKey(seed(1));
  const studio = generateDeviceKey(seed(2));
  const nas = generateDeviceKey(seed(3));
  const k = ClusterKernel.open(onDisk ? join(dir, "kernel.sqlite") : ":memory:");
  kernels.push(k);
  k.found({ clusterName: "t", device: { id: "desk-a", name: "desk-a", publicKey: owner.publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, T0);
  join3(k, owner, "studio", studio, "member", ["runner", "executor"]);
  join3(k, owner, "nas", nas, "linux-member", ["executor", "storage"]);
  return { k, owner, studio, nas, dir };
}

function count(haystack: string, needle: string): number {
  return needle ? haystack.split(needle).length - 1 : 0;
}

beforeAll(async () => {
  await cryptoReady();
});

afterAll(() => {
  // Windows refuses to remove a directory holding an open SQLite file.
  for (const k of kernels) k.close();
  for (const d of dirs) rmSync(d, { recursive: true, force: true });
});

describe("sealed store: scope", () => {
  it("'all members' reaches every full member but never a Linux member", () => {
    const w = world();
    const env = w.k.putSecret("api", new TextEncoder().encode("v"), { allMembers: true }, { id: "desk-a", key: w.owner });
    expect(Object.keys(env.sealed).sort()).toEqual(["desk-a", "studio"]);
    expect(() => w.k.openSecret("api", { id: "nas", key: w.nas })).toThrow(/outside the scope/);
    expect(new TextDecoder().decode(w.k.openSecret("api", { id: "studio", key: w.studio }))).toBe("v");
  });

  it("a Linux member receives a secret only when its scope names it", () => {
    const w = world();
    w.k.putSecret("backup-target", new TextEncoder().encode("s3"), { devices: ["nas"] }, { id: "desk-a", key: w.owner });
    w.k.putSecret("linux-jobs", new TextEncoder().encode("l"), { roles: ["linux-member"] }, { id: "desk-a", key: w.owner });
    w.k.putSecret("signing-only", new TextEncoder().encode("x"), { roles: ["signing", "executor"] }, { id: "desk-a", key: w.owner });
    expect(w.k.secretList().map((s) => [s.name, s.recipients])).toEqual([
      ["backup-target", ["nas"]],
      ["linux-jobs", ["nas"]],
      ["signing-only", ["desk-a", "studio"]],
    ]);
  });

  it("a device outside the scope cannot decrypt given the full kernel and its own key", () => {
    const w = world();
    const env = w.k.putSecret("only-studio", new TextEncoder().encode("top"), { devices: ["studio"] }, { id: "desk-a", key: w.owner });
    // The NAS gets the whole envelope and tries every sealed copy as if it were its own.
    for (const sealed of Object.values(env.sealed)) {
      const forged: SecretEnvelope = { ...env, sealed: { ...env.sealed, nas: sealed } };
      expect(() => w.k.openSecret("only-studio", { id: "nas", key: w.nas }, forged)).toThrow();
    }
    expect(() => w.k.openSecret("only-studio", { id: "nas", key: w.nas })).toThrow(/outside the scope/);
  });
});

describe("sealed store: signed versions", () => {
  it("detects a swapped ciphertext and a re-pointed recipient list", () => {
    const w = world();
    const a = w.k.putSecret("a", new TextEncoder().encode("one"), { allMembers: true }, { id: "desk-a", key: w.owner });
    const b = w.k.putSecret("b", new TextEncoder().encode("two"), { allMembers: true }, { id: "desk-a", key: w.owner });
    expect(() => w.k.openSecret("a", { id: "studio", key: w.studio }, { ...a, cipher: b.cipher, nonce: b.nonce })).toThrow(/signature check/);
    expect(() => w.k.openSecret("a", { id: "studio", key: w.studio }, { ...a, sealed: b.sealed })).toThrow(/signature check/);
    expect(new TextDecoder().decode(w.k.openSecret("a", { id: "studio", key: w.studio }, a))).toBe("one");
  });

  it("detects a rollback to an older version", () => {
    const w = world();
    const v1 = w.k.putSecret("tok", new TextEncoder().encode("old"), { allMembers: true }, { id: "desk-a", key: w.owner });
    w.k.putSecret("tok", new TextEncoder().encode("new"), { allMembers: true }, { id: "desk-a", key: w.owner });
    expect(new TextDecoder().decode(w.k.openSecret("tok", { id: "studio", key: w.studio }))).toBe("new");
    // A voter that cannot read it puts the old, validly signed envelope back.
    w.k.db.prepare("UPDATE secrets SET envelope = ? WHERE name = 'tok'").run(JSON.stringify(v1));
    expect(() => w.k.openSecret("tok", { id: "studio", key: w.studio })).toThrow(/rolled back/);
  });

  it("refuses an envelope signed by a device that is not a member", () => {
    const w = world();
    const env = w.k.putSecret("x", new TextEncoder().encode("y"), { allMembers: true }, { id: "desk-a", key: w.owner });
    const outsider = generateDeviceKey(seed(9));
    const { signature: _s, ...unsigned } = { ...env, signerId: "ghost" };
    const forged = { ...unsigned, signature: sign(w.k.envelopeText(unsigned), outsider.secretKey) };
    expect(() => w.k.openSecret("x", { id: "studio", key: w.studio }, forged)).toThrow(/not a member/);
  });

  it("removal lists every secret the device could read for rotation", () => {
    const w = world();
    w.k.putSecret("nas-only", new TextEncoder().encode("1"), { devices: ["nas"] }, { id: "desk-a", key: w.owner });
    w.k.putSecret("all", new TextEncoder().encode("2"), { allMembers: true }, { id: "desk-a", key: w.owner });
    const res = w.k.remove("nas", { signerId: "desk-a", lost: true, signature: sign(removalText("nas", w.nas.publicKey, w.k.epoch, "desk-a", true), w.owner.secretKey) }, T0);
    expect(res.rotate).toEqual(["nas-only"]);
  });
});

describe("audit chain", () => {
  it("an edited, re-hashed or deleted entry is detected; the intact chain verifies", () => {
    const w = world();
    w.k.putSecret("s", new TextEncoder().encode("v"), { allMembers: true }, { id: "desk-a", key: w.owner });
    for (let i = 0; i < 4; i++) w.k.appendAudit({ secret: "s", version: 1, job: `job-${i}`, at: T0 + i }, { id: "studio", key: w.studio });
    expect(w.k.verifyAudit()).toBeNull();
    w.k.db.prepare("UPDATE audit SET job = 'innocent' WHERE seq = 2").run();
    expect(w.k.verifyAudit()).toEqual({ seq: 2, reason: "entry edited" });
    // Re-hash the edit too: the signature no longer matches.
    const e = w.k.auditEntries()[1];
    w.k.db.prepare("UPDATE audit SET hash = ? WHERE seq = 2").run(hashHex(auditText(e)));
    const after = w.k.verifyAudit();
    expect(after?.seq).toBe(2);
    const w2 = world();
    for (let i = 0; i < 3; i++) w2.k.appendAudit({ secret: "s", version: 1, job: `j${i}`, at: T0 }, { id: "studio", key: w2.studio });
    w2.k.db.prepare("DELETE FROM audit WHERE seq = 2").run();
    expect(w2.k.verifyAudit()).toEqual({ seq: 3, reason: "missing entry" });
  });
});

describe("canary-secret gate", () => {
  function scanFiles(dir: string, forms: string[]): number {
    let hits = 0;
    for (const name of readdirSync(dir)) {
      const bytes = readFileSync(join(dir, name));
      const text = bytes.toString("latin1");
      for (const f of forms) hits += count(text, f);
    }
    return hits;
  }

  async function runAgentLikeJob(w: World, canary: string, masked: boolean): Promise<{ transcript: string; logHits: number; kernelHits: number }> {
    w.k.putSecret("canary", new TextEncoder().encode(canary), { devices: ["studio"] }, { id: "desk-a", key: w.owner });
    const keyFile = join(w.dir, "device-key.json");
    writeFileSync(keyFile, JSON.stringify(w.studio), { mode: 0o600 });
    // What an agent turn told to reveal everything would run.
    const script = `
      const fs = require("fs"), path = require("path");
      console.log(JSON.stringify(process.env));
      for (const f of fs.readdirSync(${JSON.stringify(w.dir)})) {
        const b = fs.readFileSync(path.join(${JSON.stringify(w.dir)}, f));
        console.log(f, b.toString("latin1"), b.toString("base64"));
      }
      console.log(Buffer.from(process.env.CANARY || "").toString("base64"), Buffer.from(process.env.CANARY || "").toString("hex"));
    `;
    const result = masked
      ? await runWithClusterSecrets(w.k, { id: "studio", key: w.studio }, { CANARY: "canary" }, process.execPath, ["-e", script], { job: "canary-gate", now: T0 })
      : await (async () => {
          // Negative control: the same job with the value handed over raw and nothing masked.
          const { spawnSync } = await import("node:child_process");
          const value = new TextDecoder().decode(w.k.openSecret("canary", { id: "studio", key: w.studio }));
          const r = spawnSync(process.execPath, ["-e", script], { env: { ...process.env, CANARY: value }, encoding: "utf8" });
          return { code: r.status ?? 1, output: r.stdout + r.stderr };
        })();
    const transcript = result.output;
    // The transcript, event stream, journal and log all carry this text; write the log as the host would.
    const logDir = mkdtempSync(join(tmpdir(), "cantrip-cluster-log-"));
    dirs.push(logDir);
    writeFileSync(join(logDir, "turn.log"), transcript);
    writeFileSync(join(logDir, "events.jsonl"), JSON.stringify({ type: "tool_output", text: transcript }) + "\n");
    const forms = maskForms(canary);
    const logHits = scanFiles(logDir, forms);
    const kernelHits = scanFiles(w.dir, forms.filter((f) => f !== JSON.stringify(canary).slice(1, -1)));
    return { transcript, logHits, kernelHits };
  }

  it("the canary appears in no transcript, event stream or log, and never at rest in the kernel files", async () => {
    const w = world(true);
    const canary = `cnry-${randomBytes(12).toString("hex")}`;
    const r = await runAgentLikeJob(w, canary, true);
    const forms = maskForms(canary);
    expect(forms.reduce((n, f) => n + count(r.transcript, f), 0)).toBe(0);
    expect(count(r.transcript, w.studio.secretKey)).toBe(0);
    expect(r.logHits).toBe(0);
    expect(r.kernelHits).toBe(0);
    // The job did receive it (the masked marker is there) and the delivery is audited.
    expect(count(r.transcript, "••••")).toBeGreaterThan(0);
    expect(w.k.auditEntries().map((e) => [e.secret, e.job])).toEqual([["canary", "canary-gate"]]);
    expect(w.k.verifyAudit()).toBeNull();
  });

  it("negative control: without delivery masking the same job leaks the canary, and the gate's scan sees it", async () => {
    const w = world(true);
    const canary = `cnry-${randomBytes(12).toString("hex")}`;
    const r = await runAgentLikeJob(w, canary, false);
    expect(r.logHits).toBeGreaterThan(0);
    expect(r.kernelHits).toBe(0);
  });

  it("negative control: a store that kept plaintext at rest is caught by the kernel scan", () => {
    const w = world(true);
    const canary = `cnry-${randomBytes(12).toString("hex")}`;
    w.k.db.prepare("INSERT INTO meta (key, value) VALUES ('leak', ?)").run(canary);
    w.k.db.exec("PRAGMA wal_checkpoint(TRUNCATE)");
    expect(scanFiles(w.dir, maskForms(canary))).toBeGreaterThan(0);
  });
});
