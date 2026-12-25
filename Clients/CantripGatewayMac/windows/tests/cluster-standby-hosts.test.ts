// A pair of Windows hosts over real HTTP: the standby keeps up, takes over when its owner says so, the other devices
// follow it, and the last main device steps down with its own changes kept.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { contentDigest, isLogging } from "../src/main/host/cluster/kernelLog";
import { leaderText } from "../src/main/host/cluster/leader";
import { MemberAgent, type Fetch } from "../src/main/host/cluster/member";
import { coordinatorEpoch, leaderClaim, standbyId } from "../src/main/host/cluster/standby";
import { join2, synced, TestHost, until } from "./clusterHosts";

const hosts: TestHost[] = [];
async function host(name: string): Promise<TestHost> {
  const h = new TestHost(name);
  h.adoption = { address: () => h.base };
  h.voter = { binary: process.execPath, address: "192.0.2.1:7788" }; // It could vote: nobody asks it to.
  hosts.push(h);
  return h.start();
}
const slow = async <T>(read: () => T | Promise<T>, what: string, ms = 30_000): Promise<number> => {
  const from = Date.now();
  while (!(await read())) {
    if (Date.now() - from > ms) throw new Error(`never happened: ${what}`);
    await new Promise((r) => setTimeout(r, 20));
  }
  return Date.now() - from;
};
/** What a device's copy holds, read as another process would. */
function copyDigest(h: TestHost): string {
  const path = join(h.dir, "cluster", "standby.sqlite");
  if (!existsSync(path)) return "none";
  const k = ClusterKernel.open(path);
  try {
    return contentDigest(k);
  } finally {
    k.close();
  }
}
const copied = (from: TestHost, to: TestHost) => slow(() => contentDigest(from.kernel) === copyDigest(to), `${to.name}'s copy`);
async function run(h: TestHost, args: string[], answer = "", over = {}): Promise<{ status: number; text: string }> {
  const io = h.cliIO({ prompt: async () => answer, ...over });
  const status = await h.cli(args, io);
  return { status, text: [...io.lines, ...io.errors].join("\n") };
}

describe("a pair of Windows hosts", () => {
  beforeAll(cryptoReady);
  afterEach(async () => {
    for (const h of hosts.splice(0)) await h.stop().catch(() => undefined);
  });

  it("goes on with the standby after the main device is lost, and the old one never overwrites it", async () => {
    const a = await host("desk-a"), b = await host("desk-b"), c = await host("desk-c");
    await join2(b, a);
    await join2(c, a);
    // The Linux member joined before it knew of any other coordinator.
    const dir = mkdtempSync(join(tmpdir(), "cantrip-linux-"));
    const pi = new MemberAgent(dir);
    const asked = await pi.requestJoin(a.base, { deviceId: "pi", name: "pi" });
    expect((await run(a, ["approve", asked.requestId, "--code", asked.code!], "pi")).status).toBe(0);
    expect(await pi.pollJoin()).toBe("admitted");

    // Nothing is recorded, and no copy exists, until an owner at the console chooses a standby.
    expect(isLogging(a.kernel)).toBe(false);
    expect((await run(a, ["standby"])).text).toContain("No standby");
    const agent = await run(a, ["standby", "desk-b"], "desk-b", { env: { CLAUDECODE: "1" } });
    expect([agent.status, standbyId(a.kernel)]).toEqual([2, null]);
    expect((await run(a, ["standby", "desk-b"], "yes")).text).toContain("Not confirmed");
    expect((await run(a, ["voters"])).text).toContain("One device keeps the cluster's records. If it is lost, the cluster waits for it.");
    const two = await run(a, ["voters", "add", "desk-b"], "yes");
    expect([two.status, two.text]).toEqual([1, expect.stringContaining("a majority of two is two")]);
    expect((await run(b, ["promote"], "take over")).text).toContain("keeps no copy");
    expect((await run(a, ["standby", "desk-b"], "desk-b")).text).toContain("desk-b keeps a copy from now on");
    await copied(a, b);
    a.kernel.setHold({ scope: "cluster", source: "person", reason: "before", until: null });
    const lag = await copied(a, b);
    expect(lag).toBeLessThan(5_000);
    expect(existsSync(join(c.dir, "cluster", "standby.sqlite"))).toBe(false);
    // Another member may not read along.
    const other = c.cluster.member, m = other.membership()!;
    expect((await other.request(m, "POST", "/cluster/v1/standby", JSON.stringify({ nonce: "x" }), {}))?.status).toBe(403);
    for (const d of [b, c]) await synced(d);
    expect(await pi.heartbeat(false)).toBe("ok");
    expect(c.cluster.member.membership()!.candidates).toEqual([{ id: "desk-b", key: expect.any(String), name: "desk-b", address: b.base }]);

    // desk-a is lost. Only the owner at desk-b makes it take over.
    await a.kill();
    expect((await run(b, ["promote"], "take over", { env: { CANTRIP_TAB_ID: "1" } })).status).toBe(2);
    expect((await run(b, ["promote"], "ok")).text).toContain("Not confirmed");
    expect(b.cluster.kernel()).toBeNull();
    const from = Date.now();
    const taken = await run(b, ["promote"], "take over");
    expect([taken.status, taken.text]).toEqual([0, expect.stringContaining("coordinates desk-a now")]);
    expect([b.kernel.coordinatorId, coordinatorEpoch(b.kernel), standbyId(b.kernel), b.cluster.member.membership()]).toEqual(["desk-b", 2, "desk-a", null]);
    expect(b.kernel.holds(Date.now()).map((h) => h.reason)).toEqual(["before"]);
    expect(existsSync(join(b.dir, "cluster", "standby.sqlite"))).toBe(false);
    await slow(() => c.cluster.member.membership()?.cluster?.coordinatorId === "desk-b" && c.cluster.member.online, "desk-c follows");
    const followed = Date.now() - from;
    expect(followed).toBeLessThan(60_000);
    for (let i = 0; i < 3; i++) await pi.heartbeat(false);
    expect([pi.membership()!.leader?.id, await pi.heartbeat(false)]).toEqual(["desk-b", "ok"]);
    await b.request({ changes: { fontSize: 1 } }, { local: true });

    // desk-a changed something alone after the split. It comes back, stops, keeps that for its owner, and is the standby.
    const alone = ClusterKernel.open(join(a.dir, "cluster", "kernel.sqlite"));
    alone.setHold({ scope: "cluster", source: "person", reason: "alone", until: null });
    alone.close();
    await a.start();
    const fenced = await slow(() => a.cluster.member.membership()?.cluster?.coordinatorId === "desk-b", "desk-a steps down");
    expect(a.cluster.kernel()).toBeNull();
    expect(existsSync(join(a.dir, "cluster", "kernel.sqlite"))).toBe(false);
    await slow(() => a.cluster.member.online, "desk-a joins again");
    await copied(b, a);
    expect(b.kernel.holds(Date.now()).map((h) => h.reason)).toEqual(["before"]);
    const id = /^(\d+)/.exec((await run(a, ["snapshot"])).text)![1];
    const shown = (await run(a, ["snapshot", "show", id])).text;
    expect(shown).toContain("cluster: alone (from person)");
    expect(shown).not.toContain("before");
    expect(readFileSync(join(a.dir, "cluster", "snapshots", `${id}.json`), "utf8")).not.toContain("alone");

    // Handed back while desk-b still runs: it stops by itself, and its change after that counts nowhere.
    expect((await run(a, ["promote"], "take over")).status).toBe(0);
    b.kernel.setHold({ scope: "cluster", source: "person", reason: "too late", until: null });
    const back = await slow(() => b.cluster.member.membership()?.cluster?.coordinatorId === "desk-a", "desk-b steps down");
    expect([a.kernel.coordinatorId, coordinatorEpoch(a.kernel)]).toEqual(["desk-a", 3]);
    expect(a.kernel.holds(Date.now()).map((h) => h.reason)).toEqual(["before"]);
    expect((await run(b, ["snapshot", "show", /^(\d+)/.exec((await run(b, ["snapshot"])).text)![1]])).text).toContain("too late");
    await slow(() => c.cluster.member.membership()?.cluster?.coordinatorId === "desk-a" && c.cluster.member.online, "desk-c follows back");
    // A pair needs no store (item 6): no device was asked for one, started one or keeps a folder for one.
    for (const h of hosts) expect([existsSync(join(h.dir, "cluster", "voter")), h.cluster.voting.votes, h.logs.filter((l) => l.includes("cluster-voter"))], h.name).toEqual([false, false, []]);
    // Once more, with no change afterwards that would end the long wait. desk-b hung up when it took over, so desk-a
    // asks at once. It used to take that for a standby that is still there.
    a.cluster.feed.waitMs = 40_000;
    await slow(() => b.cluster.member.online, "desk-b joins again");
    a.kernel.setHold({ scope: "cluster", source: "person", reason: "a last change", until: null });
    await copied(a, b);
    expect((await run(b, ["promote"], "take over")).status).toBe(0);
    const quiet = await slow(() => a.cluster.member.membership()?.cluster?.coordinatorId === "desk-b", "desk-a steps down for it");
    expect(quiet).toBeLessThan(15_000);
    console.log(`copied in ${lag} ms; followed in ${followed} ms; stepped down ${fenced} ms after the start and ${back} ms and ${quiet} ms after a live hand-over`);
    rmSync(dir, { recursive: true, force: true });
  }, 120_000);

  it("a member stays with its coordinator while another device only says that it coordinates", async () => {
    const a = await host("desk-a"), b = await host("desk-b"), c = await host("desk-c");
    await join2(b, a);
    await join2(c, a);
    await run(a, ["standby", "desk-b"], "desk-b");
    await synced(c);
    const m = c.cluster.member.membership()!;
    const key = generateDeviceKey();
    const lying = new MemberAgent(join(c.dir, "cluster"), "member", async (url) => {
      const nonce = /leader\/(.+)$/.exec(url)?.[1];
      if (!nonce) throw new Error("away");
      const claim = { ...leaderClaim(a.kernel, nonce, () => ""), epoch: 9, holder: "desk-b", publicKey: key.publicKey };
      return { status: 200, json: async () => ({ ...claim, signature: sign(leaderText(claim), key.secretKey) }) };
    }, undefined, undefined, c.keyStore);
    c.cluster.member.stop();
    for (let i = 0; i < 4; i++) expect(await lying.heartbeat(false)).toBe("unreachable");
    expect(lying.membership()!.cluster).toEqual(m.cluster);
    // A changed role that was cut off half way is settled by who is newer: this device was only ever a member.
    expect(await until(() => a.cluster.kernel()?.coordinatorId, "desk-a")).toBe("desk-a");
  }, 60_000);

  it("a heartbeat that is answered after Cantrip stopped starts nothing again", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const old = b.cluster, member = old.member as unknown as { http: Fetch; timer: unknown; online: boolean };
    let answer = () => undefined as void, asked = 0;
    const real = member.http;
    member.http = async (url, init) => {
      asked += 1;
      const reply = await real(url, init);
      await new Promise<void>((r) => (answer = r));
      return reply;
    };
    await until(async () => (void old.member.beat(), asked > 0), "a heartbeat under way");
    member.online = false; // So that its answer changes something to show.
    mkdirSync(join(b.dir, "cluster", "voter")); // A device that votes.
    await b.kill();
    answer();
    await new Promise((r) => setTimeout(r, 300));
    old.voting.refresh();
    expect([asked, member.timer, (old.voting as unknown as { timer: unknown }).timer, old.kernel()]).toEqual([1, null, null, null]);
  }, 30_000);
});
