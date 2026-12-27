// Three voters over real HTTP with the real store: three Windows hosts, then two and `cantrip-witness`. The main device
// is lost and replaced without anyone's help; it comes back and follows; a lost voter is replaced; and with fewer than
// three, one device keeps the records alone again. CANTRIP_STORE_BINARY and CANTRIP_WITNESS_BINARY name the programs that
// `Scripts/cluster-store` builds; without them these are skipped.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, beforeAll, describe, expect, it } from "vitest";
import { cryptoReady } from "../src/main/host/cluster/crypto";
import { coordinatorEpoch, setStandby, standbyId } from "../src/main/host/cluster/standby";
import { isWhole, votingLine } from "../src/main/host/cluster/votingStatus";
import { join2, synced, TestHost } from "./clusterHosts";

const STORE = process.env.CANTRIP_STORE_BINARY, WITNESS = process.env.CANTRIP_WITNESS_BINARY;
const hosts: TestHost[] = [];
const cleanup: Array<() => void> = [];

async function freePort(): Promise<number> {
  const s = createServer();
  await new Promise<void>((r) => s.listen(0, "127.0.0.1", () => r()));
  const { port } = s.address() as { port: number };
  await new Promise<void>((r) => s.close(() => r()));
  return port;
}
async function host(name: string): Promise<TestHost> {
  const h = new TestHost(name);
  h.adoption = { address: () => h.base };
  h.voter = { binary: STORE!, address: `127.0.0.1:${await freePort()}` };
  h.port = await freePort();
  hosts.push(h);
  return h.start();
}
const within = async (read: () => unknown, what: string, ms = 60_000): Promise<number> => {
  const from = Date.now();
  while (!(await read())) {
    if (Date.now() - from > ms) throw new Error(`never happened: ${what}\n${hosts.map((h) => `${h.name}: ${h.logs.filter((l) => /cluster-/.test(l)).slice(-40).join("\n  ")}`).join("\n")}`);
    await new Promise((r) => setTimeout(r, 25));
  }
  return Date.now() - from;
};
async function run(h: TestHost, args: string[], answer = "", over = {}): Promise<{ status: number; text: string }> {
  const io = h.cliIO({ prompt: async () => answer, ...over });
  const status = await h.cli(args, io);
  return { status, text: [...io.lines, ...io.errors].join("\n") };
}
const hold = (h: TestHost, reason: string) => h.kernel.setHold({ scope: "cluster", source: "person", reason, until: null });
const reasons = (h: TestHost) => h.kernel.holds(Date.now()).map((x) => x.reason).sort();
const whole = (h: TestHost) => () => !!h.cluster.voting.status && isWhole(h.cluster.voting.status);
const storeFolder = (h: TestHost) => join(h.dir, "cluster", "voter");
/** The store of a voter, asked behind Cantrip's back. */
const askStore = async (h: TestHost, path: string, body?: object): Promise<Response> => {
  const r = JSON.parse(readFileSync(join(storeFolder(h), "running.json"), "utf8")) as { port: number; password: string };
  return fetch(`http://127.0.0.1:${r.port}${path}`, { headers: { authorization: `Basic ${Buffer.from(`cantrip:${r.password}`).toString("base64")}`, "content-type": "application/json" }, ...(body ? { method: "POST", body: JSON.stringify(body) } : {}) });
};
const leaderOf = async (h: TestHost) => ((await (await askStore(h, "/status")).json()) as { store: { leader?: { node_id: string } } }).store.leader?.node_id;
const handTo = async (h: TestHost, id: string) => (await askStore(h, "/leader?wait", { id })).status;
const coordinates = (h: TestHost) => () => h.cluster.kernel()?.coordinatorId === h.name && h.cluster.voting.leads;
const follows = (h: TestHost, other: TestHost) => () => h.cluster.member.membership()?.cluster?.coordinatorId === other.name && h.cluster.member.online;

/** The device is lost: on Windows the store a killed witness had started would go on, and keep its files open. */
function lose(child: ChildProcess): void {
  if (process.platform === "win32" && child.exitCode === null && child.signalCode === null) spawnSync("taskkill", ["/PID", String(child.pid), "/T", "/F"]);
  else child.kill("SIGKILL");
}

async function witness(name: string, main: TestHost): Promise<ChildProcess> {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-witness-"));
  const child = spawn(WITNESS!, ["run"], {
    env: { PATH: process.env.PATH, HOME: dir, CANTRIP_WITNESS_DIR: join(dir, "w"), CANTRIP_WITNESS_ADDRESS: `127.0.0.1:${await freePort()}`, CANTRIP_WITNESS_HEALTH: `127.0.0.1:${await freePort()}`, CANTRIP_WITNESS_NAME: name, CANTRIP_JOIN_ADDRESS: main.base, CANTRIP_STORE_BINARY: STORE },
    stdio: ["ignore", "pipe", "pipe"],
  });
  cleanup.push(() => (lose(child), rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 })));
  let text = "";
  for (const s of [child.stdout, child.stderr]) s.on("data", (d) => void (text += d));
  await within(() => /confirmation code: (\d+)/.test(text), "the witness's code");
  const request = main.kernel.pendingRequests(Date.now()).find((r) => r.name === name)!;
  expect(request.tier).toBe("witness");
  const said = await run(main, ["approve", request.id, "--code", /confirmation code: (\d+)/.exec(text)![1]], name);
  expect(said.status, said.text).toBe(0);
  await within(() => main.kernel.device(name)?.capabilities.join() === "voter", "the witness's probe");
  return child;
}

async function convert(main: TestHost, others: string[]): Promise<number> {
  await within(() => others.every((o) => main.kernel.device(o)?.capabilities.includes("voter")), "devices that can vote");
  await main.cluster.settings.probeSelf();
  // A coordinator with helpers has no store, no folder for one and no process (item 6).
  for (const h of hosts) expect(existsSync(storeFolder(h)), h.name).toBe(false);
  // Two alone are refused, with the reason and the two ways out (item 7).
  const two = await run(main, ["voters", "add", others[0]], "yes");
  expect(two.status).toBe(1);
  expect(two.text).toMatch(/a majority of two is two.*Pair a witness.*a standby that you promote yourself/s);
  // Only a person at a console may.
  expect((await run(main, ["voters", "add", ...others], "yes", { env: { CLAUDECODE: "1" } })).status).toBe(2);
  expect((await run(main, ["voters", "add", ...others], "no")).text).toContain("Not confirmed");
  expect(main.kernel.isReplicated).toBe(false);
  const said = await run(main, ["voters", "add", ...others], "yes");
  expect(said.text).toContain("3 voters:");
  return within(whole(main), "three voters", 90_000);
}

describe.skipIf(!STORE)("three voters with Windows hosts", () => {
  beforeAll(cryptoReady);
  afterEach(async () => {
    for (const h of hosts.splice(0)) await h.stop().catch(() => undefined);
    for (const c of cleanup.splice(0)) c();
  });

  it("goes on by itself when the main device is lost, twice, and nothing acknowledged is", async () => {
    const a = await host("desk-a"), b = await host("desk-b"), c = await host("desk-c");
    await join2(b, a);
    await join2(c, a);
    setStandby(a.kernel, null);
    const converted = await convert(a, ["desk-b", "desk-c"]);
    expect(a.kernel.isReplicated).toBe(true);
    hold(a, "before");
    expect((await run(a, ["voters"])).text).toMatch(/3 of 3 voters\n.*desk-a +main device +voting/s);
    // `cantrip cluster` writes through the same store, from its own kernel.
    expect((await run(a, ["hold", "add", "--reason", "from a command"])).status).toBe(0);
    expect(reasons(a)).toEqual(["before", "from a command"]);
    for (const h of [b, c]) await synced(h);
    expect((await run(b, ["promote"], "take over")).text).toContain("nothing to promote");

    // desk-a loses power.
    await a.kill();
    const took = await within(() => coordinates(b)() || coordinates(c)(), "a new coordinator", 40_000);
    expect(took).toBeLessThan(30_000);
    const next = coordinates(b)() ? b : c, last = next === b ? c : b;
    expect([coordinatorEpoch(next.kernel), reasons(next)]).toEqual([2, ["before", "from a command"]]);
    await within(follows(last, next), "the third device to follow");
    hold(next, "after");

    // It comes back: its old records can't change, and it follows, without a snapshot of anything.
    await a.start();
    expect(() => hold(a, "late")).toThrow(/voters can.t be reached|Another device/);
    await within(follows(a, next), "desk-a to step down");
    expect(a.cluster.kernel()).toBeNull();
    await within(() => a.cluster.voting.status === null, "desk-a to say nothing about voters it no longer leads");
    expect((await run(a, ["snapshot"])).text).toContain("No snapshots");
    await within(whole(next), "three voters again");

    // The second loss, and one more epoch.
    await next.kill();
    const again = await within(() => coordinates(a)() || coordinates(last)(), "another coordinator", 40_000);
    expect(again).toBeLessThan(30_000);
    const third = coordinates(a)() ? a : last;
    expect([coordinatorEpoch(third.kernel), reasons(third)]).toEqual([3, ["after", "before", "from a command"]]);
    // It has heard only itself at first.
    await within(() => third.cluster.voting.status && votingLine(third.cluster.voting.status) === `degraded, 2 of 3 voters · missing ${next.name}`, "the degraded state");
    hold(third, "with two of three");
    // Without a majority nothing changes, and it says so at once.
    const other = third === a ? last : a;
    await other.kill();
    await within(() => !third.cluster.voting.leads, "the lease to run out");
    const asked = Date.now();
    expect(() => hold(third, "alone")).toThrow(/Most of the cluster's voters can't be reached/);
    expect(Date.now() - asked).toBeLessThan(200);
    await within(async () => (await run(third, ["status"])).text.includes("nothing can change until a majority is back"), "the status to say so", 10_000);
    await other.start();
    await within(() => third.cluster.voting.leads || coordinates(other)(), "a majority again");
    console.log(`three hosts: three voters after ${converted} ms, a new coordinator after ${took} ms and ${again} ms`);
  }, 300_000);

  it.skipIf(!WITNESS)("goes on with two hosts and a witness, replaces a lost witness, and back to one device", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    const w = await witness("witness", a);
    const converted = await convert(a, ["desk-b", "witness"]);
    expect(standbyId(a.kernel)).toBe("desk-b");
    hold(a, "before");
    expect(a.kernel.device("witness")).toMatchObject({ tier: "witness", roles: ["voter"], signins: {} });

    // Whichever voter leads the store, it is the coordinator again soon. So nothing waits for an election when another
    // one is lost: the witness is gone, and the very next change counts.
    const leads = (id: string) => async () => (await leaderOf(a)) === id;
    await within(leads("desk-a"), "the coordinator to lead the store");
    // The store may refuse to move the lead while a disk stands still; the hosts ask for it again too.
    await within(async () => (await handTo(a, "witness")) === 200, "the store to pass the lead to the witness");
    await within(leads("witness"), "the witness to lead the store");
    await within(leads("desk-a"), "the witness to hand it back", 20_000);
    await within(async () => (await handTo(a, "desk-b")) === 200, "the store to pass the lead to desk-b");
    await within(leads("desk-b"), "desk-b to lead the store");
    await within(leads("desk-a"), "desk-b to hand it back", 20_000);
    lose(w);
    hold(a, "right after");
    // Everything goes on and says so. Then the owner replaces it.
    await within(() => a.cluster.voting.status && votingLine(a.cluster.voting.status).endsWith("missing witness"), "the degraded state");
    hold(a, "without a witness");
    expect((await run(a, ["status"])).text).toContain("degraded, 2 of 3 voters · missing witness");
    await witness("witness-2", a);
    const replacing = await run(a, ["voters", "add", "witness-2", "--replace", "witness"], "yes");
    expect(replacing.text).toContain("3 voters: desk-a, desk-b, witness-2");
    const replaced = await within(() => whole(a)() && a.cluster.voting.status!.voters.join() === "desk-a,desk-b,witness-2", "the new witness", 90_000);
    expect(coordinatorEpoch(a.kernel)).toBe(1);

    await a.kill();
    const took = await within(coordinates(b), "desk-b to take over", 40_000);
    expect(took).toBeLessThan(30_000);
    expect(reasons(b)).toEqual(["before", "right after", "without a witness"]);
    await a.start();
    await within(follows(a, b), "desk-a to follow");
    await within(whole(b), "three voters under desk-b");

    // Fewer than three: one device keeps the records again, and no store is left anywhere.
    const off = await run(b, ["voters", "remove", "witness-2"], "yes");
    expect(off.text).toContain("desk-b alone keeps the cluster's records");
    await within(() => !b.kernel.isReplicated && !existsSync(storeFolder(a)) && !existsSync(storeFolder(b)), "the stores to go");
    hold(b, "alone again");
    expect(reasons(b)).toEqual(["alone again", "before", "right after", "without a witness"]);
    console.log(`two hosts and a witness: three voters after ${converted} ms, a witness replaced after ${replaced} ms, a new coordinator after ${took} ms`);
  }, 300_000);

  it.skipIf(!WITNESS)("takes the vote and the records from a witness that is removed while it runs", async () => {
    const a = await host("desk-a"), b = await host("desk-b");
    await join2(b, a);
    await witness("witness", a);
    await convert(a, ["desk-b", "witness"]);
    hold(a, "before");
    // Stolen, say: it answers all the while.
    const gone = await run(a, ["remove", "witness", "--lost"], "witness");
    expect(gone.text).toContain("It was one of three voters, so desk-a alone keeps the cluster's records");
    await within(() => !a.kernel.isReplicated && !existsSync(storeFolder(a)) && !existsSync(storeFolder(b)), "the voting to end");
    hold(a, "after");
    expect(reasons(a)).toEqual(["after", "before"]);
    expect(a.kernel.device("witness")?.state).toBe("removed");
  }, 180_000);
});
