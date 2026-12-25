// The replicated store on the Windows host: the rules around a lease that changes hands, one at a time, then random
// faults against the same code. Mirrors ClusterStoreXCTests and ClusterStoreSimulationXCTests.
import { X509Certificate, createPrivateKey, createPublicKey } from "node:crypto";
import { DatabaseSync } from "node:sqlite";
import { beforeAll, beforeEach, describe, expect, it } from "vitest";
import { cryptoReady, generateDeviceKey, sign } from "../src/main/host/cluster/crypto";
import { ClusterKernel } from "../src/main/host/cluster/kernel";
import { contentDigest } from "../src/main/host/cluster/kernelLog";
import type { CoordinatorRank } from "../src/main/host/cluster/leader";
import { mulberry32 } from "../src/main/host/cluster/placement";
import { removalText } from "../src/main/host/cluster/protocol";
import { CoordinatorSeat } from "../src/main/host/cluster/seat";
import { coordinatorEpoch, deposedId, grantFor, grantRoles, rankOf, roleGrantText, setStandby, standbyId } from "../src/main/host/cluster/standby";
import * as store from "../src/main/host/cluster/store";
import { KernelStore, type StoreStatement, type StoreTrust, type StoreValue } from "../src/main/host/cluster/store";
import * as voters from "../src/main/host/cluster/voters";

const KEYS = [1, 2, 3, 4].map((n) => () => generateDeviceKey(Buffer.alloc(32, n)));
const IDS = ["desk-a", "desk-b", "desk-c"];
const by = (i: number) => {
  const secret = KEYS[i]().secretKey;
  return (text: string) => sign(text, secret);
};
const me = (i: number) => ({ id: IDS[i], publicKey: KEYS[i]().publicKey });

/** What a majority would do, on SQLite. */
class Agreed {
  readonly db = new DatabaseSync(":memory:");
  apply(statements: StoreStatement[]): number[] {
    this.db.exec("BEGIN");
    try {
      const out = statements.map((s) => Number(this.db.prepare(s.sql).run(...s.args).changes));
      this.db.exec("COMMIT");
      return out;
    } catch (e) {
      this.db.exec("ROLLBACK");
      throw e;
    }
  }
  rows(s: StoreStatement): StoreValue[][] {
    return (this.db.prepare(s.sql).all(...s.args) as Array<Record<string, StoreValue>>).map((r) => Object.values(r));
  }
}

class MemoryStore extends Agreed {
  /** Answers nobody hears: the next write counts and fails anyway. */
  loseAnswers = 0;
  down = false;
  recorded: StoreStatement[][] | null = null;
  execute(statements: StoreStatement[]): number[] {
    if (this.down) throw new Error("down");
    this.recorded?.push(statements);
    const out = this.apply(statements);
    if (this.loseAnswers-- > 0) throw new Error("lost");
    this.loseAnswers = 0;
    return out;
  }
  query(s: StoreStatement, agreed: boolean): StoreValue[][] {
    if (this.down && agreed) throw new Error("down");
    return this.rows(s);
  }
}

function founded(hosts: number, runner = false): ClusterKernel {
  const k = ClusterKernel.open(":memory:");
  k.found({ clusterName: "t", device: { id: IDS[0], name: IDS[0], publicKey: KEYS[0]().publicKey, tier: "member", capabilities: [], probe: {}, signins: {} } }, 1);
  for (const [i, id] of [...IDS.slice(1), ...(runner ? ["runner"] : [])].entries()) {
    k.db.prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES (?,?,?,'member','[\"runner\"]','ready',0,'[]','{}','{}',1,2,2)").run(id, id, KEYS[i + 1]().publicKey);
    if (i >= hosts - 1) continue;
    const g = grantFor(k, id, ["coordinator", "runner"], IDS[0]);
    grantRoles(k, { ...g, signature: by(0)(roleGrantText(g, k.clusterId!)) });
  }
  return k;
}
const hold = (k: ClusterKernel, reason: string) => k.setHold({ scope: "cluster", source: "t", reason, until: null });

describe("the replicated store", () => {
  beforeAll(cryptoReady);
  let now = 0;
  beforeEach(() => void (now = 0));

  function cluster() {
    const k = founded(3), m = new MemoryStore(), s = new KernelStore(m);
    setStandby(k, IDS[1]);
    store.replicate(k, s, IDS[0], by(0));
    store.attach(k, s, IDS[0], () => true, by(0));
    const t: StoreTrust = { clusterId: k.clusterId!, rank: { epoch: 1, holder: IDS[0] }, keys: { [IDS[0]]: KEYS[0]().publicKey }, revoked: [] };
    return { k, m, s, t };
  }
  function copy(s: KernelStore, t: StoreTrust): ClusterKernel {
    const c = ClusterKernel.open(":memory:");
    store.follow(c, s, t);
    return c;
  }
  const seat = (s: KernelStore, i: number) => new CoordinatorSeat(s, IDS[i], () => now);
  const code = (body: () => unknown): string => {
    try {
      body();
    } catch (e) {
      return (e as { code: string }).code;
    }
    return "none";
  };

  it("never lets a copy count that is behind what the device knows", async () => {
    const { s, t } = cluster(), c = seat(s, 2), later = { ...t, rank: { epoch: 2, holder: IDS[1] } }, old = copy(s, later);
    expect(store.isCurrent(old, later)).toBe(false);
    const said = new Set<string | null>();
    for (; now < 40; now++) {
      expect((await c.watch(old, later, 0)).is).not.toBe("took");
      said.add(c.problem);
    }
    expect([...said].join()).toMatch(/before the coordinator/);
  });

  it("lets a new voter read a log that starts with its own coordinator", async () => {
    const { s, t } = cluster(), b = copy(s, t);
    expect(await s.take((await s.row())!, IDS[1])).toBe(true);
    store.takeOver(b, s, 2, me(1), () => true, by(1));
    const fresh = { ...t, rank: rankOf(b), keys: { [IDS[1]]: me(1).publicKey } };
    expect(code(() => copy(s, fresh))).toBe("bad-entry");
    store.shortenStore(b, IDS[1], by(1));
    expect(contentDigest(copy(s, fresh))).toBe(contentDigest(b));
    expect(contentDigest(copy(s, t))).toBe(contentDigest(b));
  });

  it("goes on with the founder after a device that never wrote", async () => {
    const { k, s, t } = cluster();
    expect(await s.take((await s.row())!, IDS[1])).toBe(true);
    expect(code(() => hold(k, "late"))).toBe("deposed");
    const mine = copy(s, t), other = copy(s, t);
    await s.take((await s.row())!, IDS[0]);
    store.takeOver(mine, s, 3, me(0), () => true, by(0));
    expect([coordinatorEpoch(mine), standbyId(mine)]).toEqual([3, IDS[1]]);
    hold(mine, "after");
    store.follow(other, s, t);
    expect(contentDigest(other)).toBe(contentDigest(mine));
    const stranger = copy(s, t);
    stranger.db.exec("DELETE FROM role_grants WHERE device_id = 'desk-b'");
    await s.take((await s.row())!, IDS[1]);
    expect(code(() => store.takeOver(stranger, s, 4, me(1), () => true, by(1)))).toBe("no-grant");
  });

  it("leaves the lease to another device when one can't take over", async () => {
    const { s, t } = cluster(), b = seat(s, 1), c = seat(s, 2), copyB = copy(s, t), copyC = copy(s, t);
    let took = 0;
    while (!took && now < 90) {
      now += 1;
      if ((await b.watch(copyB, t, 0)).is === "took") b.failed(); // Its disk is full, say.
      const e = await c.watch(copyC, t, 1);
      if (e.is !== "took") continue;
      store.takeOver(copyC, s, e.epoch, me(2), () => c.leads, by(2));
      c.succeeded();
      took = now;
    }
    expect(took).toBeGreaterThan(0);
    expect(took).toBeLessThan(30);
    expect((await s.row())?.holder).toBe(IDS[2]);
    expect(b.leads).toBe(false);
  });

  it("leaves the lease to another device when its own copy can't be used", async () => {
    const { m, s, t } = cluster(), b = seat(s, 1), c = seat(s, 2), copyB = copy(s, t), copyC = copy(s, t);
    // desk-b's way to what a majority has gives it a damaged entry.
    const bad = new KernelStore({ execute: (x) => m.execute(x), query: (x, agreed) => (agreed && x.sql.includes("FROM entries WHERE") ? [[store.storeSeq(copyB) + 1, 1, IDS[0], "{}", "x", "x"]] : m.query(x, agreed)) });
    const broken = new CoordinatorSeat(bad, IDS[1], () => now), said = new Set<string | null>();
    let took = 0;
    while (!took && now < 90) {
      now += 1;
      expect((await broken.watch(copyB, t, 0)).is).not.toBe("took");
      said.add(broken.problem);
      if ((await c.watch(copyC, t, 1)).is === "took") took = now;
    }
    expect(took).toBeGreaterThan(0);
    expect(took).toBeLessThan(45);
    expect([...said].join()).toMatch(/doesn't belong there/);
    expect([broken.leads, b.leads]).toEqual([false, false]);
  });

  it("ignores what a voter wrote itself", () => {
    const { k, m, s, t } = cluster(), honest = copy(s, t);
    hold(k, "real");
    const [e] = s.entries(store.storeSeq(honest), true), body = e.body.replace("real", "fake");
    for (const [sql, args] of [
      ["UPDATE entries SET body = ? WHERE seq = ?", [body, e.seq]],
      ["UPDATE entries SET signature = ? WHERE seq = ?", [by(1)(store.entryText(t.clusterId, "entry", { ...e, body })), e.seq]],
      ["UPDATE entries SET holder = 'desk-b', epoch = 2 WHERE seq = ?", [e.seq]],
    ] as Array<[string, StoreValue[]]>) {
      m.apply([{ sql, args }]);
      expect(code(() => store.follow(honest, s, t))).toBe("bad-entry");
      expect(honest.holds(1)).toEqual([]);
    }
    // The same for the records that the log starts from.
    m.apply([{ sql: "UPDATE base SET body = replace(body, 'desk-c', 'desk-x')", args: [] }]);
    expect(code(() => copy(s, t))).toBe("bad-entry");
  });

  it("does not say that the last coordinator is gone", async () => {
    const { s, t } = cluster(), b = copy(s, t);
    await s.take((await s.row())!, IDS[1]);
    store.takeOver(b, s, 2, me(1), () => true, by(1));
    expect([deposedId(b), standbyId(b)]).toEqual([null, IDS[0]]);
  });

  it("goes on from a closed store only on the last coordinator", async () => {
    const { k, m, s } = cluster(), a = seat(s, 0);
    expect((await a.hold(1)).is).toBe("none");
    m.loseAnswers = 1;
    expect(() => store.unreplicate(k, IDS[0])).toThrow();
    expect(k.isReplicated).toBe(true);
    now = 5;
    expect((await a.hold(1)).is).toBe("closed");
    store.unreplicate(k, IDS[0], true);
    expect(k.isReplicated).toBe(false);
    m.down = true;
    hold(k, "alone");

    // Another took over first and closed it later: the first one must step down instead.
    const two = cluster(), old = seat(two.s, 0), b = copy(two.s, two.t);
    now = 0;
    await old.hold(1);
    await two.s.take((await two.s.row())!, IDS[1]);
    store.takeOver(b, two.s, 2, me(1), () => true, by(1));
    store.unreplicate(b, IDS[1]);
    now = 5;
    expect((await old.hold(1)).is).toBe("deposed");
    expect(old.leads).toBe(false);
  });

  it("goes on when a voter closed the store itself", async () => {
    const { k, m, s, t } = cluster(), a = seat(s, 0);
    await a.hold(1);
    const close: StoreStatement = { sql: "UPDATE coordinator SET epoch = epoch + 1, holder = ''", args: [] };
    const forged = (): StoreStatement => {
      const e = { seq: store.storeSeq(k), epoch: 1, holder: IDS[0], body: "{}", prev: k.meta("local.store.hash")! };
      return { sql: "INSERT OR REPLACE INTO base VALUES (2, ?, 1, 'desk-a', '{}', ?, ?)", args: [e.seq, e.prev, by(2)(store.entryText(t.clusterId, "close", e))] };
    };
    for (const write of [() => [close], () => [forged(), close]]) {
      m.apply(write());
      now += 5;
      expect((await a.hold(1)).is).toBe("closed");
      expect(code(() => store.unreplicate(k, IDS[0], true))).toBe("not-closed");
      expect(k.isReplicated).toBe(true);
      expect((await a.hold(1)).is).toBe("none");
      expect(a.leads).toBe(true);
      hold(k, "after");
    }
    // Another device coordinated in between and wrote: its records stay.
    const b = copy(s, t);
    await s.take((await s.row())!, IDS[1]);
    store.takeOver(b, s, 2, me(1), () => true, by(1));
    m.apply([{ sql: "UPDATE coordinator SET holder = ''", args: [] }]);
    s.reopen(1, IDS[0]);
    expect((await s.row())?.holder).toBe("");
  });

  it("counts a removal that a voter kept back", async () => {
    const { s, t } = cluster(), b = copy(s, t);
    b.setMeta("voters.want", JSON.stringify(IDS));
    await s.take((await s.row())!, IDS[1]);
    store.takeOver(b, s, 2, me(1), () => true, by(1), [me(2).publicKey]);
    expect(b.isKeyRevoked(me(2).publicKey)).toBe(true);
    expect(b.device(IDS[2])?.state).toBe("removed");
    expect(voters.wantedVoters(b)).toEqual([]);
    expect(copy(s, t).isKeyRevoked(me(2).publicKey)).toBe(true);
    expect(code(() => store.takeOver(copy(s, t), s, 3, me(0), () => true, by(0), [me(0).publicKey]))).toBe("no-copy");
  });

  it("takes the vote from a removed device", () => {
    const node = (id: string): voters.VoterNode => ({ id, address: `${id}:7788`, cert: "" });
    for (const [wanted, left, next] of [
      [IDS, [], { do: "stop" }],
      [[...IDS, "x", "y"], ["desk-a", "desk-b", "x", "y"], { do: "remove", id: IDS[2] }],
      [["desk-a", "desk-b", "x"], ["desk-a", "desk-b", "x"], { do: "stop" }],
    ] as Array<[string[], string[], voters.VoterChange]>) {
      const { k } = cluster(), all = wanted.includes("y") ? wanted : IDS;
      for (const id of ["x", "y"]) k.db.prepare("INSERT INTO devices (id, name, public_key, tier, roles, state, owner, capabilities, probe, signins, protocol, joined_at, last_seen) VALUES (?,?,?,'witness','[\"voter\"]','ready',0,'[]','{}','{}',1,2,2)").run(id, id, `key-${id}`);
      k.setMeta("voters.want", JSON.stringify(wanted));
      voters.savePlan(k, { generation: 1, nodes: all.map(node), password: "", signerId: IDS[0], signature: "" });
      expect(voters.goneVoters(k)).toEqual([]);
      k.remove(IDS[2], { signerId: IDS[0], signature: by(0)(removalText(IDS[2], me(2).publicKey, k.epoch, IDS[0], true)), lost: true }, 5);
      expect(voters.wantedVoters(k)).toEqual(left);
      expect(voters.nextChange(voters.wantedVoters(k), voters.voterPlan(k), true, {}, voters.goneVoters(k))).toEqual(next);
    }
  });

  it("lets a device that stepped down early take its next turn", async () => {
    const { s, t } = cluster(), a = seat(s, 0), b = copy(s, t);
    await a.hold(1);
    await s.take((await s.row())!, IDS[1]);
    store.takeOver(b, s, 2, me(1), () => true, by(1));
    const t2 = { ...t, rank: rankOf(b), keys: { [IDS[0]]: me(0).publicKey, [IDS[1]]: me(1).publicKey } }, mine = copy(s, t2);
    expect(rankOf(mine)).toEqual(rankOf(b));
    let took = false;
    while (!took && now < 60) {
      now += 1;
      took = (await a.watch(mine, t2, 0)).is === "took";
    }
    expect(took).toBe(true);
    expect(now).toBeLessThan(15);
  });

  it("notices a change that only the start of the log still has", () => {
    const { k, s, t } = cluster(), behind = copy(s, t);
    hold(k, "acknowledged");
    store.shortenStore(k, IDS[0], by(0), 0);
    expect(s.entries(0, true)).toEqual([]);
    store.follow(behind, s, t, true);
    expect(behind.holds(1).map((h) => h.reason)).toEqual(["acknowledged"]);
  });

  it("changes nothing without a majority, and nothing twice", () => {
    const { k, m } = cluster();
    k.setHold({ scope: "cluster", source: "t", reason: "over", until: 5 });
    expect(k.holds(4)).toHaveLength(1);
    k.acquireLease("r", "h", IDS[0], 4, 1);
    m.down = true;
    expect(k.leases(4)).toHaveLength(1);
    // What ran out is over, though it can't be cleared away.
    expect(k.leases(6)).toEqual([]);
    expect(code(() => hold(k, "x"))).toBe("no-majority");
    expect(k.holds(6)).toEqual([]);
    m.down = false;
    m.loseAnswers = 1;
    expect(() => hold(k, "y")).toThrow();
    expect(k.holds(6)).toEqual([]);
    store.settleStore(k);
    expect(k.holds(6)).toHaveLength(1);
    hold(k, "z");
    expect(k.holds(6).map((h) => h.reason).sort()).toEqual(["y", "z"]);
  });

  it("notices a write that arrives after it gave up on it", () => {
    const { k, m, s, t } = cluster(), real = m.execute.bind(m), late: StoreStatement[][] = [];
    m.execute = (x) => {
      late.push(x);
      throw new Error("lost");
    };
    expect(() => hold(k, "late")).toThrow();
    m.execute = real;
    store.settleStore(k);
    for (const x of late) m.execute(x);
    expect(k.holds(1)).toEqual([]);
    store.settleStore(k);
    expect(k.holds(1)).toHaveLength(1);
    expect(contentDigest(copy(s, t))).toBe(contentDigest(k));
  });

  it("only moves the start of the log forward", () => {
    const { k, m, s, t } = cluster(), behind = copy(s, t);
    const write = (n: number) => { for (let i = 0; i < n; i++) hold(k, `r${store.storeSeq(k)}-${i}`); };
    write(6);
    m.recorded = [];
    store.shortenStore(k, IDS[0], by(0), 2);
    const late = m.recorded;
    m.recorded = null;
    write(6);
    store.shortenStore(k, IDS[0], by(0), 2);
    const start = s.base(true)?.seq;
    expect(late).toHaveLength(1);
    for (const x of late) m.execute(x);
    expect(s.base(true)?.seq).toBe(start);
    store.follow(behind, s, t);
    expect(contentDigest(behind)).toBe(contentDigest(k));
    expect(contentDigest(copy(s, t))).toBe(contentDigest(k));
  });

  it("refuses writes to a replicated kernel that is only opened", () => {
    const { k } = cluster();
    k.db.hooks = { begin: () => { throw new Error("closed"); }, commit: () => undefined };
    expect(() => hold(k, "x")).toThrow("closed");
    expect(() => k.db.exec("DELETE FROM devices")).toThrow("closed");
    expect(k.devices()).toHaveLength(3);
  });

  it("replaces a lost voter that never answers", () => {
    const node = (id: string): voters.VoterNode => ({ id, address: `${id}:7788`, cert: "" });
    const plan: voters.VoterPlan = { generation: 2, nodes: ["a", "b", "lost", "new"].map(node), password: "", signerId: "a", signature: "" };
    const reports: Record<string, voters.VoterReport> = { a: { generation: 1, ready: true }, b: { generation: 1, ready: true }, new: { node: node("new"), generation: 0, ready: false } };
    const turn = () => plan.nodes.map((n) => n.id).filter((id) => voters.mayTake(id, plan, "a", reports) && reports[id]?.generation !== 2);
    for (const next of ["b", "a", "new"]) {
      expect(turn()).toEqual([next]);
      reports[next] = { generation: 2, ready: true };
    }
    expect(turn()).toEqual(["lost"]);
    expect(voters.nextChange(["a", "b", "new"], plan, true, reports)).toEqual({ do: "remove", id: "lost" });
  });

  it("makes a voter's certificate that names only the voter", () => {
    const made = voters.makeVoterCertificate(), x = new X509Certificate(made.cert);
    expect(voters.validNode({ id: "a", address: "a.example:7788", cert: made.cert })).toBe(true);
    expect([x.subject, x.checkHost(voters.VOTER_NAME), x.checkHost("other")]).toEqual([`CN=${voters.VOTER_NAME}`, voters.VOTER_NAME, undefined]);
    expect(x.verify(createPublicKey(createPrivateKey(made.key)))).toBe(true);
    for (const address of ["-x:1", "a b:1", "a", "a:1\n-x"]) expect(voters.validNode({ id: "a", address, cert: made.cert })).toBe(false);
  });
});

// ---- random faults ----

type Flaw = "unfenced writes" | "blind take" | "trust lost answers" | "dispatch first";
const FLAWS: Flaw[] = ["unfenced writes", "blind take", "trust lost answers", "dispatch first"];

interface Host {
  id: string;
  i: number;
  kernel: ClusterKernel;
  seat: CoordinatorSeat;
  coordinates: boolean;
  knows: CoordinatorRank;
  keys: Record<string, string>;
  downUntil: number;
  cutUntil: number;
  busy: boolean;
  nextTick: number;
  /** What its own voter had when it was cut off. */
  stale?: { row: StoreValue[]; seq: number };
}

/** The store as its voters agree on it, each device's way to it, and time. The seat awaits its lease, but every answer is
 *  there at once, so one device's step still ends before the next one's starts unless the world lets others run. */
class World {
  now = 0;
  problems: string[] = [];
  tally = { takeovers: 0, crashes: 0, lostAnswers: 0, refusedStale: 0, acknowledged: 0, executed: 0 };
  private readonly random: () => number;
  private readonly agreed = new Agreed();
  private hosts: Host[] = [];
  private late: Array<{ at: number; statements: StoreStatement[] }> = [];
  private orders: Array<{ at: number; job: string; epoch: number }> = [];
  private calm = true;
  private holders = new Map<number, string>();
  private written: string[] = [];
  private nextWrite = 0;
  private nextJob = 0;
  private runnerEpoch = 0;
  private runs = new Map<string, number>();
  private readonly cluster: string;

  constructor(seed: number, n: number, private readonly flaw?: Flaw) {
    this.random = mulberry32(seed);
    const a = founded(n, true);
    this.cluster = a.clusterId!;
    this.hosts = IDS.slice(0, n).map((id, i) => ({ id, i, kernel: i ? ClusterKernel.open(":memory:") : a, seat: null as unknown as CoordinatorSeat, coordinates: !i, knows: { epoch: 1, holder: IDS[0] }, keys: {}, downUntil: 0, cutUntil: 0, busy: false, nextTick: 0 }));
    for (const h of this.hosts) this.start(h);
    store.replicate(a, this.hosts[0].seat.store, IDS[0], by(0));
    this.attach(this.hosts[0]);
    this.calm = false;
  }

  private chance = () => (this.calm ? 1 : this.random());
  private start(h: Host): void {
    const db = { execute: (s: StoreStatement[]) => this.execute(h, s), query: (s: StoreStatement, agreed: boolean) => this.query(h, s, agreed) };
    // The lease's questions take time, in which the other devices go on.
    const lease = {
      execute: async (s: StoreStatement[]) => { await this.stall(h); return db.execute(s); },
      query: async (s: StoreStatement, agreed: boolean) => { if (agreed) await this.stall(h); return db.query(s, agreed); },
    };
    h.seat = new CoordinatorSeat(new KernelStore(db, lease), h.id, () => this.now);
  }
  private attach(h: Host): void {
    const seat = h.seat;
    store.attach(h.kernel, seat.store, h.id, () => seat.leads, by(h.i));
  }

  private execute(h: Host, statements: StoreStatement[]): number[] {
    this.sleep(h);
    if (this.now < h.cutUntil || this.now < h.downUntil) throw new Error("lost");
    const r = this.chance();
    if (r < 0.03) throw new Error("lost"); // Never arrived.
    if (r < 0.06) { // Arrives after the sender gave up on it.
      this.tally.lostAnswers++;
      this.late.push({ at: this.now + this.chance() * 12, statements });
      throw new Error("lost");
    }
    const out = this.apply(statements);
    if (r < 0.1) { // It counts, but nobody hears so. Sometimes because the device just died.
      this.tally.lostAnswers++;
      if (r < 0.075) this.crash(h);
      throw new Error("lost");
    }
    return out;
  }
  private query(h: Host, s: StoreStatement, agreed: boolean): StoreValue[][] {
    if (this.now < h.downUntil) throw new Error("lost");
    if (agreed) {
      this.sleep(h);
      if (this.now < h.cutUntil || this.chance() < 0.03) throw new Error("lost");
    } else if (this.now < h.cutUntil && h.stale) {
      const { row, seq } = h.stale;
      return s.sql.includes("FROM coordinator") ? [row] : this.agreed.rows(s).filter((r) => Number(r[0]) <= seq);
    }
    return this.agreed.rows(s);
  }

  private apply(statements: StoreStatement[]): number[] {
    const [first] = statements, entry = statements.length === 1 && first.sql.startsWith("INSERT INTO entries");
    const before = entry ? this.agreed.rows({ sql: "SELECT epoch, holder FROM coordinator", args: [] })[0] : null;
    const out = this.agreed.apply(statements.map((s) => {
      if (this.flaw === "unfenced writes" && entry) return { ...s, sql: s.sql.replace(/EXISTS \(SELECT 1 FROM coordinator[^)]*\)/, "(? = ? OR 1)") };
      if (this.flaw === "blind take" && s.sql.includes("epoch = epoch + 1, holder = ?")) return { sql: "UPDATE coordinator SET holder = ?, renew_count = 0 WHERE id = 1", args: [s.args[0]] };
      return s;
    }));
    if (before && out[0] === 1 && (first.args[1] !== before[0] || first.args[2] !== before[1])) this.problems.push(`a write of epoch ${first.args[1]} counted in epoch ${before[0]}`);
    if (before && out[0] !== 1 && Number(first.args[1]) < Number(before[0])) this.tally.refusedStale++;
    return out;
  }

  /** A device waits while the others go on. */
  private async stall(h: Host): Promise<void> {
    if (this.calm || this.hosts.some((x) => x.busy) || this.chance() >= 0.12) return;
    h.busy = true;
    await this.advance(this.now + this.chance() * (this.chance() < 0.3 ? 25 : 3));
    h.busy = false;
  }
  /** It sleeps in the middle of a step that doesn't let go: only its own clock and what is on its way move. */
  private sleep(h: Host): void {
    if (this.calm || this.hosts.some((x) => x.busy) || this.chance() >= 0.04) return;
    this.now += this.chance() * (this.chance() < 0.3 ? 25 : 3);
    this.arrive();
    // Another device took over meanwhile, as far as this one can tell.
    const row = this.agreed.rows({ sql: "SELECT epoch, holder, renew_count FROM coordinator", args: [] })[0];
    const other = this.hosts.find((x) => x !== h && !x.coordinates && this.now >= x.downUntil && this.now >= x.cutUntil);
    if (h.coordinates && other && !h.seat.leads && this.chance() < 0.5) this.apply([{ sql: "UPDATE coordinator SET epoch = epoch + 1, holder = ?, renew_count = 0 WHERE id = 1 AND epoch = ? AND holder = ? AND renew_count = ?", args: [other.id, ...row] }]);
  }
  private arrive(): void {
    for (const l of this.late.filter((x) => x.at <= this.now)) {
      this.late.splice(this.late.indexOf(l), 1);
      this.apply(l.statements);
    }
  }
  private crash(h: Host): void {
    if (this.calm || h.downUntil > this.now) return;
    this.tally.crashes++;
    h.downUntil = this.now + 1 + this.chance() * 25;
  }

  private async advance(end: number): Promise<void> {
    for (;;) {
      const due = this.hosts.filter((h) => !h.busy).sort((a, b) => a.nextTick - b.nextTick)[0];
      const next = Math.min(due?.nextTick ?? Infinity, ...this.late.map((l) => l.at), ...this.orders.map((o) => o.at));
      if (next > end) return void (this.now = Math.max(this.now, end));
      this.now = Math.max(this.now, next);
      this.arrive();
      for (const o of this.orders.filter((x) => x.at <= this.now)) {
        this.orders.splice(this.orders.indexOf(o), 1);
        if (o.epoch < this.runnerEpoch && this.flaw !== "dispatch first") continue;
        this.runnerEpoch = Math.max(this.runnerEpoch, o.epoch);
        this.runs.set(o.job, (this.runs.get(o.job) ?? 0) + 1);
        this.tally.executed++;
      }
      if (due && due.nextTick <= this.now) {
        due.nextTick = this.now + 0.8 + this.chance() * 0.6;
        await this.tick(due);
      }
    }
  }

  private async tick(h: Host): Promise<void> {
    if (this.now < h.downUntil) return;
    if (h.downUntil) { // Back again: only what was on disk is left.
      h.downUntil = 0;
      this.start(h);
      if (h.coordinates) this.attach(h);
    }
    if (!this.calm && this.now >= h.cutUntil && this.chance() < 0.02) {
      h.stale = { row: this.agreed.rows({ sql: "SELECT epoch, holder, renew_count FROM coordinator", args: [] })[0], seq: Number(this.agreed.rows({ sql: "SELECT MAX(seq) FROM entries", args: [] })[0][0] ?? 0) };
      h.cutUntil = this.now + this.chance() * 40;
    }
    if (!this.calm && this.chance() < 0.012) return this.crash(h);
    if (h.coordinates) {
      if ((await h.seat.hold(coordinatorEpoch(h.kernel))).is === "deposed") {
        h.keys = store.coordinatorKeys(h.kernel);
        h.coordinates = false;
        h.kernel = ClusterKernel.open(":memory:");
        // It follows whoever took over from now on, as far as that one could prove it.
        const last = [...this.holders].sort((a, b) => b[0] - a[0])[0];
        if (last && last[1] !== h.id && last[0] > h.knows.epoch) h.knows = { epoch: last[0], holder: last[1] };
      } else if (h.seat.leads) this.work(h);
      return;
    }
    const trust: StoreTrust = { clusterId: this.cluster, rank: h.knows, keys: { ...h.keys, [h.knows.holder]: KEYS[IDS.indexOf(h.knows.holder)]().publicKey }, revoked: [] };
    const e = await h.seat.watch(h.kernel, trust, h.i);
    if (e.is !== "took" || h.downUntil > this.now) return;
    const seat = h.seat;
    try {
      store.takeOver(h.kernel, seat.store, e.epoch, me(h.i), () => seat.leads, by(h.i));
      h.coordinates = true;
      seat.succeeded();
      this.tally.takeovers++;
    } catch {
      seat.failed();
    }
  }

  /** A coordinator that thinks it is one: it acknowledges writes and hands out each job once. */
  private work(h: Host): void {
    const epoch = coordinatorEpoch(h.kernel), other = this.holders.get(epoch);
    if (other && other !== h.id) this.problems.push(`${other} and ${h.id} both coordinate in epoch ${epoch}`);
    this.holders.set(epoch, h.id);
    if (this.flaw === "trust lost answers" && h.kernel.committer) h.kernel.committer.uncertain = false;
    const tried = (body: () => void): boolean => {
      try {
        body();
        return true;
      } catch {
        return false;
      }
    };
    if (this.flaw !== "trust lost answers") tried(() => store.settleStore(h.kernel));
    if (this.chance() < 0.6) {
      const reason = `w${++this.nextWrite}`;
      if (tried(() => hold(h.kernel, reason))) {
        this.written.push(reason);
        this.tally.acknowledged++;
      }
    }
    if (this.chance() < 0.4) {
      const known = new Set((h.kernel.db.prepare("SELECT id FROM jobs").all() as Array<{ id: string }>).map((r) => r.id));
      let n = 0;
      while (known.has(`job-${n}`)) n++;
      if (n > this.nextJob) return;
      const job = `job-${n}`;
      if (this.flaw === "dispatch first") this.orders.push({ at: this.now, job, epoch });
      if (!tried(() => h.kernel.startJob("runner", job))) return;
      this.nextJob = Math.max(this.nextJob, n + 1);
      if (this.flaw !== "dispatch first" && this.chance() > 0.1) this.orders.push({ at: this.now + this.chance() * 15, job, epoch });
    }
    if (this.chance() < 0.03) tried(() => store.shortenStore(h.kernel, h.id, by(h.i), this.chance() < 0.2 ? 0 : 5));
  }

  async run(): Promise<this> {
    await this.advance(150);
    // Everything heals: one coordinator, with all that was ever acknowledged, and equal copies.
    this.calm = true;
    this.late = [];
    for (const h of this.hosts) Object.assign(h, { cutUntil: 0, downUntil: Math.min(h.downUntil, this.now + 1), nextTick: this.now + 0.1 });
    await this.advance(this.now + 60);
    const leaders = this.hosts.filter((h) => h.coordinates && h.seat.leads);
    if (leaders.length !== 1) {
      this.problems.push(`${leaders.length} coordinators after healing`);
      return this;
    }
    const k = leaders[0].kernel, have = new Set(k.holds(1).map((h) => h.reason)), digest = contentDigest(k);
    for (const w of this.written) if (!have.has(w)) this.problems.push(`the acknowledged write ${w} is lost`);
    for (const [job, n] of this.runs) if (n > 1) this.problems.push(`${job} ran ${n} times`);
    for (const h of this.hosts) if (!h.coordinates && contentDigest(h.kernel) !== digest) this.problems.push(`${h.id}'s copy differs`);
    return this;
  }
}

describe("random faults", () => {
  beforeAll(cryptoReady);

  it("never breaks a rule", async () => {
    const first = Number(process.env.CANTRIP_FUZZ_SEED ?? 1), count = Number(process.env.CANTRIP_FUZZ_COUNT ?? 100);
    const sum: Record<string, number> = {};
    for (let seed = first; seed < first + count; seed++) {
      const w = await new World(seed, seed % 2 ? 2 : 3).run();
      expect(w.problems, `seed ${seed}`).toEqual([]);
      for (const [k, n] of Object.entries(w.tally)) sum[k] = (sum[k] ?? 0) + n;
    }
    console.log(`cluster-store simulation (Windows): ${count} schedules, ${JSON.stringify(sum)}`);
    // It must have been hard enough to mean something.
    expect(sum.takeovers).toBeGreaterThan(count);
    expect(sum.lostAnswers).toBeGreaterThan(count);
    expect(sum.refusedStale).toBeGreaterThan(count / 20);
    expect(sum.executed).toBeGreaterThan(count * 5);
  }, 300_000);

  it.each(FLAWS)("notices %s", async (flaw) => {
    for (let seed = 1; seed <= 200; seed++) {
      const w = await new World(seed, seed % 2 ? 2 : 3, flaw).run();
      if (w.problems.length) return void console.log(`without a rule: ${flaw}, seed ${seed}: ${w.problems[0]}`);
    }
    throw new Error(`nothing noticed: ${flaw}`);
  }, 300_000);
});
