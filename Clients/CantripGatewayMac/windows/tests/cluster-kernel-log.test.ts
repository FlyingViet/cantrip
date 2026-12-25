// The kernel's change log: the copy a standby keeps. Writes Tests/Fixtures/cluster/kernel-copy.json with
// CANTRIP_WRITE_CLUSTER_FIXTURES=1; ClusterKernelLogXCTests reads it with the macOS kernel.
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { applyCopy, contentDigest, copied, isLogging, kernelCopy, logHead, setLogging, type KernelCopy } from "../src/main/host/cluster/kernelLog";
import { moveSession, recordRepository } from "../src/main/host/cluster/sessions";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "kernel-copy.json");
const key = (n: number) => generateDeviceKey(Buffer.alloc(32, n)).publicKey;

function kernel(): ClusterKernel {
  const k = ClusterKernel.open(":memory:");
  k.found({ clusterName: "f", device: { id: "desk-a", name: "Desk Ä", publicKey: key(1), tier: "member", capabilities: ["windows"], probe: {}, signins: {} } }, 1);
  k.db.prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES ('desk-b','desk-b',?,'member','[\"runner\"]','ready',0,'[]','{}','{}',1,2,2)").run(key(2));
  return k;
}

const send = (a: ClusterKernel, b: ClusterKernel) => {
  const sent = JSON.parse(JSON.stringify(kernelCopy(a, copied(b)))) as KernelCopy;
  applyCopy(b, sent);
  return sent;
};

describe("kernel log", () => {
  beforeAll(cryptoReady);

  it("writes nothing while nobody keeps a copy", () => {
    const k = kernel();
    k.setHold({ scope: "cluster", source: "person", reason: "r", until: null });
    const extra = () => k.db.prepare("SELECT name FROM sqlite_master WHERE type = 'trigger' OR name = 'kernel_log'").all();
    expect(extra()).toEqual([]);
    expect(kernelCopy(k, null)).toBeNull();
    setLogging(k, true);
    expect(extra().length).toBeGreaterThan(10);
    setLogging(k, false);
    expect(extra()).toEqual([]);
  });

  it("a copy follows each change, and a heartbeat is none", () => {
    const a = kernel();
    const b = ClusterKernel.open(":memory:");
    setLogging(a, true);
    const steps: Array<{ copy: KernelCopy; digest: string }> = [];
    const sync = () => {
      const copy = send(a, b);
      expect(contentDigest(b)).toBe(contentDigest(a));
      steps.push({ copy, digest: contentDigest(a) });
      return copy;
    };
    expect(sync().tables).toBeTruthy();
    a.setHold({ scope: "device:desk-b", source: "person", reason: "Grund “1” | ~\n", until: null });
    moveSession(a, "tab-1", "desk-a", "desk-b", 0);
    recordRepository(a, "example.com/a/b", "https://example.com/a/b.git", "desk-b", "/work/b");
    expect(sync().changes?.length).toBeGreaterThan(3);
    const head = logHead(a);
    a.db.exec("UPDATE devices SET last_seen = 99");
    expect(logHead(a)).toEqual(head);
    a.cordon("desk-b");
    a.db.exec("DELETE FROM holds");
    expect(sync().changes?.map((c) => c.o)).toContain("del");
    expect(isLogging(b)).toBe(false);
    // Doubt means everything again, and a log this copy doesn't follow is refused whole.
    expect(kernelCopy(a, { log: "another", seq: 1 })?.tables).toBeTruthy();
    expect(() => applyCopy(b, { log: "x", seq: 9, changes: [] })).toThrow("Malformed copy.");
    // The log's ID is random; the rest must match what the macOS host was given.
    for (const s of steps) s.copy.log = "log-1";
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1") writeFileSync(FIXTURE, JSON.stringify(steps, null, 1) + "\n");
    const fixed = JSON.parse(readFileSync(FIXTURE, "utf8")) as typeof steps;
    const c = ClusterKernel.open(":memory:");
    for (const s of fixed) {
      applyCopy(c, s.copy);
      expect(contentDigest(c)).toBe(s.digest);
    }
    expect(fixed.map((s) => s.copy.changes?.length)).toEqual(steps.map((s) => s.copy.changes?.length));
  });
});
