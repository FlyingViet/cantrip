// Rolling upgrades: one device at a time, a canary first, the coordinator last, never without a majority, never
// over a hold. Checked with the macOS host against one fixture. Regenerate it with CANTRIP_WRITE_CLUSTER_FIXTURES=1.
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import { mulberry32 } from "../src/main/host/cluster/placement";
import { abortUpgrade, activeDevice, advanceUpgrade, newUpgrade, pauseUpgrade, quorumRefusal, resumeUpgrade, upgradeOrder, upgradeOrderFor, type ClusterUpgrade, type UpgradeAction, type UpgradeBuild, type UpgradeFact } from "../src/main/host/cluster/upgrade";

const FIXTURE = join(__dirname, "..", "..", "..", "..", "Tests", "Fixtures", "cluster", "upgrade.json");
const T0 = 1_766_300_000_000;
const NEW: UpgradeBuild = { id: "new", date: "2026-12-23T10:00:00Z", digest: "d", platform: "macos" };
const timing = { canarySoakMs: 60_000, soakMs: 20_000, returnMs: 60_000, checkMs: 30_000, fetchMs: 60_000, awayMs: 20_000 };

const fact = (id: string, o: Partial<UpgradeFact> = {}): UpgradeFact => ({
  id, name: id, platform: "macos", coordinator: false, voter: false, online: true, build: "old", date: "2026-12-20T10:00:00Z", state: "ready", holds: [],
  idle: true, capabilities: ["macos"], checked: true, phase: "", detail: "", ...o,
});

/** Devices that do what they are told, some of them badly. */
class World {
  facts: UpgradeFact[];
  bad = new Set<string>();
  restarted = new Set<string>();
  back = new Map<string, number>();
  constructor(facts: UpgradeFact[]) {
    this.facts = facts;
  }
  get(id: string): UpgradeFact {
    return this.facts.find((f) => f.id === id)!;
  }
  apply(actions: UpgradeAction[]): void {
    for (const a of actions) this.get(a.device).state = { drain: "drained", cordon: "cordoned", trial: "canary", restore: a.state }[a.kind];
  }
  /** Each device follows its order. */
  follow(u: ClusterUpgrade, now: number): void {
    for (const f of this.facts) {
      const until = this.back.get(f.id);
      if (until !== undefined) {
        if (now < until) continue;
        this.back.delete(f.id);
        const good = !this.bad.has(f.id);
        Object.assign(f, { online: true, checked: true, ...(good ? { build: "new", phase: "restarting" } : { build: "old", phase: "reverted", detail: "The new build didn't start" }) });
        continue;
      }
      const order = upgradeOrderFor(u, f.id);
      if (order === "fetch") f.phase = "fetched";
      else if (order === "install" && f.build === "old" && f.phase !== "reverted") {
        if (f.holds.length) continue;
        Object.assign(f, { phase: "restarting", online: f.coordinator, checked: false });
        this.restarted.add(f.id);
        this.back.set(f.id, now + 10_000);
      } else if (order === "revert") Object.assign(f, { phase: "reverted", build: "old" });
      else if (order === "") f.phase = "";
    }
  }
}

function run(u: ClusterUpgrade, w: World, ticks: number, each: (now: number, i: number) => void = () => undefined): void {
  for (let i = 0; i < ticks; i++) {
    const now = T0 + i * 5000;
    each(now, i);
    w.apply(advanceUpgrade(u, w.facts, now, timing));
    w.follow(u, now);
  }
}

const cluster = (): World => new World([fact("desk-a", { coordinator: true, voter: true }), fact("desk-b"), fact("desk-c")]);

describe("cluster upgrade", () => {
  it("upgrades one device at a time, the coordinator last, and gives each its state back", () => {
    const u = newUpgrade("u", NEW, T0);
    const w = cluster();
    w.get("desk-c").state = "cordoned";
    const seen: string[] = [];
    run(u, w, 80, () => {
      const id = activeDevice(u);
      if (id && seen.at(-1) !== id) seen.push(id);
    });
    expect(u.state).toBe("done");
    expect(seen).toEqual(["desk-b", "desk-c", "desk-a"]);
    expect(w.facts.map((f) => [f.build, f.state])).toEqual([["new", "ready"], ["new", "ready"], ["new", "cordoned"]]);
  });

  it("stops at a canary with a bad build and touches no other device; a resume tries again", () => {
    const u = newUpgrade("u", NEW, T0);
    const w = cluster();
    w.bad.add("desk-b");
    run(u, w, 60);
    expect([u.state, u.reason]).toEqual(["paused", "desk-b: The new build didn't start"]);
    expect([...w.restarted]).toEqual(["desk-b"]);
    expect(w.get("desk-b")).toMatchObject({ build: "old", state: "ready" });
    w.bad.clear();
    w.get("desk-b").phase = "";
    resumeUpgrade(u, T0 + 300_000);
    for (let i = 60; i < 160; i++) {
      w.apply(advanceUpgrade(u, w.facts, T0 + i * 5000, timing));
      w.follow(u, T0 + i * 5000);
    }
    expect(u.state).toBe("done");
    expect(u.devices["desk-b"].attempt).toBe(2);
  });

  it("returns a device that lost something it could do", () => {
    const u = newUpgrade("u", NEW, T0);
    const w = cluster();
    w.get("desk-b").capabilities = ["macos", "signing"];
    run(u, w, 40, () => {
      if (w.get("desk-b").build === "new") w.get("desk-b").capabilities = ["macos"];
      else w.get("desk-b").capabilities = ["macos", "signing"];
    });
    expect([u.state, u.reason, w.get("desk-b").build]).toEqual(["paused", "desk-b: It lost signing", "old"]);
  });

  it("skips a held device, goes on with the others, and finishes when the hold lifts", () => {
    const u = newUpgrade("u", NEW, T0);
    const w = cluster();
    w.get("desk-b").holds = ["a benchmark"];
    run(u, w, 80);
    expect([u.state, u.devices["desk-b"].step, u.devices["desk-b"].detail]).toEqual(["running", "held", "a benchmark"]);
    expect([w.get("desk-a").build, w.get("desk-b").build, w.get("desk-c").build]).toEqual(["new", "old", "new"]);
    expect(w.restarted.has("desk-b")).toBe(false);
    w.get("desk-b").holds = [];
    for (let i = 80; i < 120; i++) {
      w.apply(advanceUpgrade(u, w.facts, T0 + i * 5000, timing));
      w.follow(u, T0 + i * 5000);
    }
    expect([u.state, w.get("desk-b").build]).toEqual(["done", "new"]);
  });

  it("never restarts a voter without a majority left", () => {
    const voters = (up: number, all: number): UpgradeFact[] => Array.from({ length: all }, (_, i) => fact(`v${i}`, { voter: true, coordinator: i === 0, online: i < up }));
    expect(quorumRefusal("v0", voters(1, 1))).toBeNull();
    expect(quorumRefusal("v1", voters(3, 3))).toBeNull();
    expect(quorumRefusal("v1", voters(2, 3))).toBe("Restarting it now would leave 1 of 3 voters, and 2 are needed");
    expect(quorumRefusal("v1", voters(2, 2))).not.toBeNull();
    expect(quorumRefusal("v1", voters(4, 5))).toBeNull();
    expect(quorumRefusal("v1", voters(3, 5))).not.toBeNull();
    const u = newUpgrade("u", NEW, T0);
    const w = new World(voters(2, 3));
    run(u, w, 40);
    expect(w.restarted.size).toBe(0);
    expect(u.devices.v1.detail).toMatch(/^Restarting it now/);
    // Another voter goes away while this one still waits for its own work.
    const late = newUpgrade("late", NEW, T0);
    const three = voters(3, 3);
    advanceUpgrade(late, three, T0, timing);
    three[1].phase = "fetched";
    advanceUpgrade(late, three, T0 + 1000, timing);
    advanceUpgrade(late, three, T0 + 2000, timing);
    expect(upgradeOrderFor(late, "v1")).toBe("install");
    [three[1].phase, three[2].online] = ["waiting", false];
    advanceUpgrade(late, three, T0 + 3000, timing);
    expect(upgradeOrderFor(late, "v1")).toBe("fetch");
    w.get("v2").online = true;
    run(u, w, 100);
    expect(u.state).toBe("done");
  });

  it("says whether a Linux member already has the build, and never takes it as proof for a Mac", () => {
    const u = newUpgrade("u", NEW, T0);
    advanceUpgrade(u, [fact("a", { coordinator: true }), fact("b", { online: false }), fact("n1", { platform: "linux" }), fact("n2", { platform: "linux", build: NEW.id })], T0, timing);
    expect(["n1", "n2"].map((id) => [u.devices[id].step, u.devices[id].detail])).toEqual([["separate", "Update its container image"], ["separate", "It already has this build"]]);
    expect(u.devices.a).toMatchObject({ step: "waiting", detail: "Waits until another device runs it" });
  });

  it("orders helpers, then voters, then the coordinator", () => {
    expect(upgradeOrder([fact("a", { coordinator: true, voter: true }), fact("b", { voter: true }), fact("c"), fact("d", { voter: true })])).toEqual(["c", "b", "d", "a"]);
  });

  it("keeps every rule in random clusters, and matches the macOS host (shared fixture)", () => {
    const rand = mulberry32(5);
    const pick = <T>(list: T[]): T => list[Math.floor(rand() * list.length)];
    const traces: unknown[] = [];
    let finished = 0;
    let careless = 0;
    for (let n = 0; n < 1500; n++) {
      const count = 1 + Math.floor(rand() * 5);
      const votes = pick([1, 1, 3, 5]);
      const w = new World(Array.from({ length: count }, (_, i) => fact(`d${i}`, {
        coordinator: i === 0, voter: i < votes, platform: i > 0 && rand() < 0.15 ? pick(["linux", "windows"]) : "macos", state: pick(["ready", "ready", "cordoned", "drained"]),
      })));
      if (rand() < 0.3) w.bad.add(pick(w.facts).id);
      const u = newUpgrade(`u${n}`, NEW, T0, rand() < 0.1 ? pick(w.facts).id : undefined);
      const steps: unknown[] = [];
      for (let i = 0; i < 70; i++) {
        const now = T0 + i * 5000;
        const f = pick(w.facts);
        if (rand() < 0.08) f.holds = f.holds.length ? [] : ["a benchmark"];
        if (rand() < 0.05 && !f.coordinator && !w.back.has(f.id)) f.online = !f.online;
        if (rand() < 0.02) f.idle = !f.idle;
        const asked = rand();
        const op = asked < 0.01 ? "pause" : asked < 0.05 ? "resume" : asked < 0.052 ? "abort" : "";
        if (op === "pause") pauseUpgrade(u);
        if (op === "resume") resumeUpgrade(u, now);
        if (op === "abort") abortUpgrade(u);
        const facts = structuredClone(w.facts);
        const before = new Set(w.restarted);
        const wasPaused = u.state !== "running";
        const actions = advanceUpgrade(u, w.facts, now, timing);
        w.apply(actions);
        w.follow(u, now);
        // The rules, said without the code under test.
        expect(Object.values(u.devices).filter((d) => ["fetching", "draining", "installing", "checking", "soaking", "reverting"].includes(d.step)).length).toBeLessThanOrEqual(1);
        for (const id of w.restarted) {
          if (before.has(id)) continue;
          const me = facts.find((x) => x.id === id)!;
          expect(me.holds).toEqual([]);
          expect(me.platform).toBe("macos");
          expect(wasPaused).toBe(false);
          const voters = facts.filter((x) => x.voter);
          const enough = !me.voter || voters.length === 1 || voters.filter((x) => x.online && x.id !== id).length > voters.length / 2;
          if (!enough) careless++;
        }
        if (n < 8 && i < 40) steps.push({ now, op, facts, state: u.state, reason: u.reason, devices: structuredClone(u.devices), actions, orders: w.facts.map((x) => upgradeOrderFor(u, x.id)) });
      }
      if (u.state === "done") finished++;
      if (n < 8) traces.push({ id: u.id, only: u.only, steps });
    }
    expect(careless).toBe(0);
    expect(finished).toBeGreaterThan(300);
    const made = JSON.parse(JSON.stringify({ generatedBy: "Clients/CantripGatewayMac/windows/tests/cluster-upgrade.test.ts", start: T0, build: NEW, timing, traces }));
    if (process.env.CANTRIP_WRITE_CLUSTER_FIXTURES === "1" || !existsSync(FIXTURE)) writeFileSync(FIXTURE, `${JSON.stringify(made)}\n`);
    expect(made).toEqual(JSON.parse(readFileSync(FIXTURE, "utf8")));
  });
});
