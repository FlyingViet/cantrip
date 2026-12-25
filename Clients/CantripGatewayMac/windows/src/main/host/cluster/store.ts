// The cluster's records in a replicated store, for three or five voters (design sections 6.3 and 6.4). Mirrors
// ClusterStore.swift. The coordinator keeps working on its local kernel; a change counts only once a majority of the
// voters has it, together with proof that this device still coordinates. Other hosts follow the same log. A voter can
// withhold entries but not write any: each is signed by the coordinator and names the one before it.
import { clientsOf } from "./clients";
import { hashHex, verify } from "./crypto";
import { ClusterError } from "./errors";
import type { ClusterKernel } from "./kernel";
import { applyChanges, applyCopy, copied, everything, setLogging, type KernelCopy } from "./kernelLog";
import { claimRefusal, outranks, roleGrantText, type CoordinatorRank, type LeaderClaim, type RoleGrant } from "./leader";
import { canonical } from "./protocol";
import { become, coordinatorEpoch, coordinatorGrant, drop, leaderClaim, rankOf, revocations } from "./standby";

export type StoreValue = string | number | null;
export interface StoreStatement {
  sql: string;
  args: StoreValue[];
}
type Sign = (text: string) => string;

/** The replicated database (rqlite). Tests replace it. */
export interface StoreDatabase {
  /** All of them or none, once a majority has them. The rows each one changed. When this throws, they may still count. */
  execute(statements: StoreStatement[]): number[];
  /** `agreed`: what a majority has now. Otherwise what this device's own voter has, which may be older. */
  query(statement: StoreStatement, agreed: boolean): StoreValue[][];
}

/** The same for the lease, which is asked for every few seconds: waiting for it must not hold up the app. */
export interface LeaseDatabase {
  execute(statements: StoreStatement[]): Promise<number[]>;
  query(statement: StoreStatement, agreed: boolean): Promise<StoreValue[][]>;
}

/** Who holds the coordinator's lease. The count moves with each renewal. */
export interface CoordinatorRow extends CoordinatorRank {
  renewals: number;
}

/** One entry of the replicated log, or the whole kernel at that point (`base`). */
export interface StoreEntry {
  seq: number;
  epoch: number;
  holder: string;
  body: string;
  prev: string;
  signature: string;
}

/** What the coordinator signs; its hash is the next entry's `prev`. */
export function entryText(cluster: string, kind: "entry" | "base" | "close", e: Omit<StoreEntry, "signature">): string {
  return canonical(`store-${kind}`, [["cluster", cluster], ["seq", e.seq], ["epoch", e.epoch], ["holder", e.holder], ["prev", e.prev], ["body", hashHex(e.body)]]);
}

const MINE = "EXISTS (SELECT 1 FROM coordinator WHERE id = 1 AND epoch = ? AND holder = ?)";
const HEAD = "MAX(COALESCE((SELECT MAX(seq) FROM entries), 0), COALESCE((SELECT seq FROM base WHERE id = 1), 0))";
const ROW = "SELECT epoch, holder, renew_count FROM coordinator WHERE id = 1";
const COLUMNS = "seq, epoch, holder, body, prev, signature";

const unavailable = (cause?: unknown) => new ClusterError("no-majority", "Most of the cluster's voters can't be reached, so nothing can change right now. Running work goes on.", 503, cause);
const deposed = () => new ClusterError("deposed", "Another device coordinates the cluster now.", 409);
const behind = () => new ClusterError("behind", "The cluster's records just changed. Try again.", 503);
const badEntry = (message: string) => new ClusterError("bad-entry", message, 409);

const toRow = (r: StoreValue[] | undefined): CoordinatorRow | null => (r ? { epoch: Number(r[0]), holder: String(r[1]), renewals: Number(r[2]) } : null);
const toEntry = (r: StoreValue[]): StoreEntry => ({ seq: Number(r[0]), epoch: Number(r[1]), holder: String(r[2]), body: String(r[3]), prev: String(r[4]), signature: String(r[5]) });

export class KernelStore {
  constructor(
    readonly db: StoreDatabase,
    private readonly lease: LeaseDatabase = { execute: async (s) => db.execute(s), query: async (s, agreed) => db.query(s, agreed) },
  ) {}

  // ---- the lease ----

  async row(agreed = false): Promise<CoordinatorRow | null> {
    return toRow((await this.lease.query({ sql: ROW, args: [] }, agreed))[0]);
  }

  /** False when another device took over. */
  async renew(epoch: number, holder: string): Promise<boolean> {
    return (await this.lease.execute([{ sql: "UPDATE coordinator SET renew_count = renew_count + 1 WHERE id = 1 AND epoch = ? AND holder = ?", args: [epoch, holder] }]))[0] === 1;
  }

  /** Of several devices that saw the same expired lease, one gets it. */
  async take(seen: CoordinatorRow, holder: string): Promise<boolean> {
    const sql = "UPDATE coordinator SET epoch = epoch + 1, holder = ?, renew_count = 0 WHERE id = 1 AND epoch = ? AND holder = ? AND renew_count = ?";
    return (await this.lease.execute([{ sql, args: [holder, seen.epoch, seen.holder, seen.renewals] }]))[0] === 1;
  }

  // ---- the log ----

  private holder(): CoordinatorRow | null {
    return toRow(this.db.query({ sql: ROW, args: [] }, true)[0]);
  }

  /** Creates the tables for a coordinator that already is one. Safe to repeat. */
  prepare(epoch: number, holder: string): void {
    this.db.execute(
      [
        "CREATE TABLE IF NOT EXISTS coordinator (id INTEGER PRIMARY KEY, epoch INTEGER NOT NULL, holder TEXT NOT NULL, renew_count INTEGER NOT NULL)",
        "CREATE TABLE IF NOT EXISTS entries (seq INTEGER PRIMARY KEY, epoch INTEGER NOT NULL, holder TEXT NOT NULL, body TEXT NOT NULL, prev TEXT NOT NULL, signature TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS base (id INTEGER PRIMARY KEY, seq INTEGER NOT NULL, epoch INTEGER NOT NULL, holder TEXT NOT NULL, body TEXT NOT NULL, prev TEXT NOT NULL, signature TEXT NOT NULL)",
      ].map((sql): StoreStatement => ({ sql, args: [] })).concat([{ sql: "INSERT OR IGNORE INTO coordinator VALUES (1, ?, ?, 0)", args: [epoch, holder] }]),
    );
    const now = this.holder();
    if (now?.epoch !== epoch || now.holder !== holder) throw deposed();
  }

  /** Nobody can take this store's lease any more: the cluster goes on without it. `proof` is signed: any voter could
   *  write the rest. */
  close(proof: StoreEntry): void {
    const own = [proof.epoch, proof.holder];
    const changed = this.db.execute([
      { sql: `INSERT OR REPLACE INTO base (id, ${COLUMNS}) SELECT 2, ?, ?, ?, ?, ?, ? WHERE ${MINE}`, args: [proof.seq, ...own, proof.body, proof.prev, proof.signature, ...own] },
      { sql: "UPDATE coordinator SET epoch = epoch + 1, holder = '' WHERE id = 1 AND epoch = ? AND holder = ?", args: own },
    ]);
    if (changed[1] !== 1) throw deposed();
  }

  /** What the coordinator signed when it closed the store. */
  closing(): StoreEntry | null {
    return this.db.query({ sql: `SELECT ${COLUMNS} FROM base WHERE id = 2`, args: [] }, true).map(toEntry)[0] ?? null;
  }

  /** Undoes a close that nobody signed. Only while no later coordinator wrote anything. */
  reopen(epoch: number, holder: string): void {
    const sql = `UPDATE coordinator SET epoch = ?, holder = ?, renew_count = renew_count + 1 WHERE id = 1 AND epoch = ? AND holder = ''
      AND NOT EXISTS (SELECT 1 FROM entries WHERE epoch > ?) AND NOT EXISTS (SELECT 1 FROM base WHERE epoch > ?)`;
    this.db.execute([{ sql, args: [epoch, holder, epoch + 1, epoch, epoch] }]);
  }

  head(): number {
    return Number(this.db.query({ sql: `SELECT ${HEAD}`, args: [] }, true)[0]?.[0] ?? 0);
  }

  /** Why a write that changed nothing didn't count. */
  private refused(epoch: number, holder: string): "mine" | "other" {
    let now: CoordinatorRow | null = null;
    try {
      now = this.holder();
    } catch {
      /* no majority */
    }
    if (!now) throw unavailable();
    return now.epoch === epoch && now.holder === holder ? "mine" : "other";
  }

  /** Adds the next entry if this device still coordinates and nothing else came first. */
  append(e: StoreEntry): void {
    let changed: number;
    try {
      changed = this.db.execute([
        {
          sql: `INSERT INTO entries (${COLUMNS}) SELECT ?, ?, ?, ?, ?, ? WHERE ${MINE} AND ${HEAD} = ?`,
          args: [e.seq, e.epoch, e.holder, e.body, e.prev, e.signature, e.epoch, e.holder, e.seq - 1],
        },
      ])[0];
    } catch (e) {
      throw unavailable(e);
    }
    if (changed !== 1) throw this.refused(e.epoch, e.holder) === "mine" ? behind() : deposed();
  }

  /** Replaces what the log starts from, and drops the entries it covers but the newest `keep`. It only ever moves
   *  forward: a request that arrives late would put back an older start, whose next entries are gone. */
  rebase(e: StoreEntry, keep = 0): void {
    let changed: number;
    try {
      changed = this.db.execute([
        {
          sql: `INSERT OR REPLACE INTO base (id, ${COLUMNS}) SELECT 1, ?, ?, ?, ?, ?, ? WHERE ${MINE} AND ? > COALESCE((SELECT seq FROM base WHERE id = 1), -1)`,
          args: [e.seq, e.epoch, e.holder, e.body, e.prev, e.signature, e.epoch, e.holder, e.seq],
        },
        { sql: `DELETE FROM entries WHERE seq <= ? AND ${MINE}`, args: [e.seq - keep, e.epoch, e.holder] },
      ])[0];
    } catch (e) {
      throw unavailable(e);
    }
    if (changed !== 1 && this.refused(e.epoch, e.holder) === "other") throw deposed();
  }

  base(agreed: boolean): StoreEntry | null {
    return this.db.query({ sql: `SELECT ${COLUMNS} FROM base WHERE id = 1`, args: [] }, agreed).map(toEntry)[0] ?? null;
  }

  /** Where the log starts and who signed that, without the records themselves. */
  start(agreed: boolean): { seq: number; holder: string } | null {
    return this.db.query({ sql: "SELECT seq, holder FROM base WHERE id = 1", args: [] }, agreed).map((r) => ({ seq: Number(r[0]), holder: String(r[1]) }))[0] ?? null;
  }

  entries(after: number, agreed: boolean, limit = 200): StoreEntry[] {
    return this.db.query({ sql: `SELECT ${COLUMNS} FROM entries WHERE seq > ? ORDER BY seq LIMIT ?`, args: [after, limit] }, agreed).map(toEntry);
  }
}

// ---- the coordinator's side ----

/** Turns each write of a kernel into one entry of the store: the entry first, then the local change, or neither. */
export class StoreCommitter {
  /** An entry may have arrived that this kernel doesn't have: after an unknown answer, and at the start. */
  uncertain = true;
  /** The proof that goes with a new coordinator's first entry. */
  claim: LeaderClaim | null = null;

  constructor(
    private readonly k: ClusterKernel,
    readonly store: KernelStore,
    readonly epoch: number,
    readonly me: string,
    /** Writes fail at once, without asking the store, while the lease isn't held. */
    private readonly leads: () => boolean,
    readonly sign: Sign,
  ) {}

  /** Before a write: everything the store has is here. */
  begin(): void {
    if (!this.leads()) throw unavailable();
    if (this.uncertain) this.catchUp();
  }

  catchUp(): void {
    let list: StoreEntry[];
    try {
      list = this.store.entries(storeSeq(this.k), true, 10_000);
    } catch (e) {
      throw unavailable(e);
    }
    if (list.length) adoptOwn(this.k, list, this.epoch, this.me);
    this.uncertain = false;
  }

  /** Inside the local transaction, just before it counts. */
  commit(): void {
    const rows = this.k.db.prepare("SELECT tbl, op, row FROM kernel_log ORDER BY seq").all() as Array<Record<string, string>>;
    if (!rows.length) return;
    const body = { changes: rows.map((r) => ({ t: r.tbl, o: r.op, r: JSON.parse(r.row) })), ...(this.claim ? { claim: this.claim } : {}) };
    const e = signedEntry(this.k, body, "entry", storeSeq(this.k) + 1, this.epoch, this.me, this.sign);
    try {
      this.store.append(e.entry);
    } catch (error) {
      this.uncertain = true;
      throw error;
    }
    this.k.db.exec("DELETE FROM kernel_log");
    setPosition(this.k, e.entry.seq, e.hash);
    this.claim = null;
  }
}

/** Whether this cluster's records count only with a majority of voters. */
export const isReplicated = (k: ClusterKernel): boolean => k.isReplicated;
/** Up to which entry of the store this kernel goes. */
export const storeSeq = (k: ClusterKernel): number => Number(k.meta("local.store.seq") ?? 0);
const storeHash = (k: ClusterKernel): string => k.meta("local.store.hash") ?? "";
function setPosition(k: ClusterKernel, seq: number, hash: string): void {
  k.setMeta("local.store.seq", seq);
  k.setMeta("local.store.hash", hash);
}

function signedEntry(k: ClusterKernel, body: unknown, kind: "entry" | "base" | "close", seq: number, epoch: number, holder: string, sign: Sign): { entry: StoreEntry; hash: string } {
  const e = { seq, epoch, holder, body: JSON.stringify(body), prev: storeHash(k) };
  const text = entryText(k.clusterId ?? "", kind, e);
  return { entry: { ...e, signature: sign(text) }, hash: hashHex(text) };
}

function use(k: ClusterKernel, c: StoreCommitter): void {
  k.committer = c;
  k.db.hooks = c;
}

/** From now on every write needs the store. `leads` says whether this device still holds the lease. */
export function attach(k: ClusterKernel, store: KernelStore, me: string, leads: () => boolean, sign: Sign): void {
  use(k, new StoreCommitter(k, store, coordinatorEpoch(k), me, leads, sign));
}

/** Entries that this device wrote itself and lost the answer to. */
function adoptOwn(k: ClusterKernel, list: StoreEntry[], epoch: number, me: string): void {
  const hooks = k.db.hooks, key = k.device(me)?.publicKey ?? "";
  k.db.hooks = null;
  try {
    k.db.transaction(() => {
      for (const e of list) {
        if (e.epoch !== epoch || e.holder !== me) throw deposed();
        take(k, e, key);
      }
      k.db.exec("DELETE FROM kernel_log");
    });
  } finally {
    k.db.hooks = hooks;
  }
}

function parsed(text: string): Record<string, unknown> {
  try {
    const value: unknown = JSON.parse(text);
    if (value && typeof value === "object" && !Array.isArray(value)) return value as Record<string, unknown>;
  } catch {
    /* below */
  }
  throw badEntry("Malformed entry.");
}

/** One verified entry's changes, in order. The caller checked whose key counts. */
function take(k: ClusterKernel, e: StoreEntry, key: string): void {
  const text = entryText(k.clusterId ?? "", "entry", e);
  if (e.seq !== storeSeq(k) + 1 || e.prev !== storeHash(k) || !verify(text, e.signature, key)) {
    throw badEntry("An entry in the cluster's store doesn't belong there, so this device ignores it.");
  }
  applyChanges(k, parsed(e.body).changes);
  setPosition(k, e.seq, hashHex(text));
}

const storeNonce = (epoch: number) => `store-epoch-${epoch}`;
const proof = (k: ClusterKernel, sign: Sign) => leaderClaim(k, storeNonce(coordinatorEpoch(k)), sign);

/** Puts this coordinator's records into a store that is ready, in one step: from then on they count only there. */
export function replicate(k: ClusterKernel, store: KernelStore, me: string, sign: Sign): void {
  if (k.isReplicated || k.coordinatorId !== me) throw new ClusterError("exists", "This cluster's records are replicated already.", 409);
  store.prepare(coordinatorEpoch(k), me);
  const seq = store.head() + 1, claim = proof(k, sign);
  setLogging(k, true);
  k.db.transaction(() => {
    k.setMeta("replicated", "1");
    const e = signedEntry(k, { tables: everything(k), claim }, "base", seq, coordinatorEpoch(k), me, sign);
    setPosition(k, seq, e.hash);
    store.rebase(e.entry);
    k.db.exec("DELETE FROM kernel_log");
  });
}

/** After a write whose answer got lost: what the store made of it, without waiting for the next write. It may still
 *  arrive after this device asked once, so its own voter is asked each time. */
export function settleStore(k: ClusterKernel): void {
  const c = k.committer;
  if (!c) return;
  if (!c.uncertain) c.uncertain = c.store.entries(storeSeq(k), false, 1).length > 0;
  if (c.uncertain) c.begin();
}

/** Starts the log from here once it got long, or when another coordinator signed its start: a voter that joins later
 *  knows only this one, and an earlier one may be removed. Between writes, on the coordinator. */
export function shortenStore(k: ClusterKernel, me: string, sign: Sign, after = 1_000): void {
  const c = k.committer;
  if (!c) return;
  let from: { seq: number; holder: string } | null = null;
  try {
    from = c.store.start(false);
  } catch {
    /* another time */
  }
  if (!from || storeSeq(k) - from.seq <= (from.holder === me ? after : 0)) return;
  c.begin();
  c.store.rebase(signedEntry(k, { tables: everything(k), claim: proof(k, sign), at: storeHash(k) }, "base", storeSeq(k), coordinatorEpoch(k), me, sign).entry, from.holder === me ? Math.floor(after / 2) : 0);
}

/** Back to records that this device alone keeps. `closed`: the store says that this was decided already, and the
 *  answer or this process got lost before the rest. */
export function unreplicate(k: ClusterKernel, me: string, closed = false): void {
  const c = k.committer;
  if (!c) return;
  const epoch = coordinatorEpoch(k);
  if (closed) {
    c.catchUp();
    const p = c.store.closing();
    if (p?.seq !== storeSeq(k) || p.prev !== storeHash(k) || p.epoch !== epoch || p.holder !== me || !verify(entryText(k.clusterId ?? "", "close", p), p.signature, k.device(me)?.publicKey ?? "")) {
      c.store.reopen(epoch, me);
      throw new ClusterError("not-closed", "A voter says that this device closed the cluster's store, and it didn't. It goes on.", 409);
    }
  } else {
    c.begin();
    c.store.close(signedEntry(k, {}, "close", storeSeq(k), epoch, me, c.sign).entry);
  }
  k.committer = k.db.hooks = null;
  k.db.transaction(() => {
    k.setMeta("replicated", "0");
    k.db.exec("DELETE FROM meta WHERE key LIKE 'local.store.%'");
  });
  setLogging(k, false);
}

// ---- a follower's side ----

/** What a follower trusts before it has a copy: the coordinators it followed, by ID, and every removal it knows of. */
export interface StoreTrust {
  clusterId: string;
  rank: CoordinatorRank;
  keys: Record<string, string>;
  revoked: string[];
}

export const STORE_LOG = "store";
export const hasStoreCopy = (k: ClusterKernel): boolean => copied(k)?.log === STORE_LOG;

/** Brings this copy up to what the store has. `agreed` for a device about to take over. Returns whether anything came. */
export function follow(k: ClusterKernel, store: KernelStore, trust: StoreTrust, agreed = false): boolean {
  let came = false;
  for (;;) {
    const known = hasStoreCopy(k);
    let list = known ? store.entries(storeSeq(k), agreed) : [];
    // With no entries after this copy's last one, the log may have been shortened past it.
    if (!known || (list.length ? list[0].seq > storeSeq(k) + 1 : (store.start(agreed)?.seq ?? 0) > storeSeq(k))) {
      const base = store.base(agreed);
      if (!base || (known && base.seq <= storeSeq(k))) return came;
      takeBase(k, base, trust);
      came = true;
      list = store.entries(storeSeq(k), agreed);
    }
    if (!list.length) return came;
    for (const e of list) {
      k.db.transaction(() => {
        take(k, e, holderKey(k, e, trust));
        k.setMeta("local.copy.seq", e.seq);
      });
      came = true;
    }
  }
}

/** Whether this copy knows of the coordinator this device follows, or a later one. */
export const isCurrent = (k: ClusterKernel, trust: StoreTrust): boolean => hasStoreCopy(k) && !outranks(trust.rank, rankOf(k));

/** The key that must have signed an entry: this copy's coordinator, or a later one with proof. */
function holderKey(k: ClusterKernel, e: StoreEntry, trust: StoreTrust): string {
  const known = hasStoreCopy(k);
  // The log may start under an earlier coordinator than the one this device follows. That is fine for reading; before
  // anything counts, `isCurrent` asks that the copy got as far as this device already knew.
  const now = known ? rankOf(k) : e.epoch < trust.rank.epoch ? { epoch: 0, holder: "" } : trust.rank;
  if (e.epoch === now.epoch && e.holder === now.holder) {
    const key = known ? k.device(e.holder)?.publicKey : trust.keys[e.holder];
    if (key && !trust.revoked.includes(key)) return key;
  }
  const claim = parsed(e.body).claim as LeaderClaim | undefined;
  if (!claim || !Array.isArray(claim.chain) || claim.epoch !== e.epoch || claim.holder !== e.holder) {
    throw badEntry("The cluster's store names a coordinator without proof, so this device ignores it.");
  }
  const last = known && k.coordinatorId ? k.device(k.coordinatorId) : null;
  const refusal = claimRefusal(claim, {
    clusterId: trust.clusterId,
    nonce: storeNonce(e.epoch),
    rank: now,
    trusted: last ? { ...trust.keys, [last.id]: last.publicKey } : trust.keys,
    revoked: [...trust.revoked, ...(known ? k.revokedKeys() : [])],
  });
  if (refusal) throw badEntry(`The cluster's store names a coordinator that doesn't count: ${refusal}.`);
  return claim.publicKey;
}

function takeBase(k: ClusterKernel, e: StoreEntry, trust: StoreTrust): void {
  const key = holderKey(k, e, trust), text = entryText(trust.clusterId, "base", e);
  const body = verify(text, e.signature, key) ? parsed(e.body) : {};
  if (!body.tables || typeof body.tables !== "object") throw badEntry("The cluster's store holds records that don't verify, so this device ignores them.");
  k.db.transaction(() => {
    applyCopy(k, { log: STORE_LOG, seq: e.seq, tables: body.tables as KernelCopy["tables"] });
    setPosition(k, e.seq, typeof body.at === "string" ? body.at : hashHex(text));
  });
}

/** Makes this copy the coordinator's kernel in `epoch`, which this device just got from the store. `revoked`: the keys it
 *  heard were removed, which a voter may have kept out of the store. */
export function takeOver(k: ClusterKernel, store: KernelStore, epoch: number, me: { id: string; publicKey: string }, leads: () => boolean, sign: Sign, revoked: string[] = []): void {
  const d = k.device(me.id);
  if (!hasStoreCopy(k) || !d || d.state === "removed" || d.publicKey !== me.publicKey || k.isKeyRevoked(me.publicKey) || revoked.includes(me.publicKey)) {
    throw new ClusterError("no-copy", "This device has no copy of the cluster to go on from.", 404);
  }
  const c = new StoreCommitter(k, store, epoch, me.id, leads, sign);
  const seq = storeSeq(k), hash = storeHash(k), last = k.coordinatorId, standby = k.meta("standby") ?? "";
  // Its first entry counted, but the answer or this process got lost: it coordinates in this copy already.
  if (last === me.id && coordinatorEpoch(k) === epoch) {
    setLogging(k, true);
    k.db.transaction(() => {
      k.db.exec("DELETE FROM meta WHERE key LIKE 'local.copy.%'; DELETE FROM kernel_log");
      setPosition(k, seq, hash);
    });
    return use(k, c);
  }
  // The founder has no grant from anyone. It gets the lease back when the device in between never wrote anything.
  let grant: RoleGrant | undefined = coordinatorGrant(k, me);
  if (!grant && last === me.id) {
    const own: RoleGrant = { deviceId: me.id, publicKey: me.publicKey, roles: d.roles, epoch: k.epoch, signerId: me.id, signature: "" };
    grant = { ...own, signature: sign(roleGrantText(own, k.clusterId ?? "")) };
  }
  if (!grant) throw new ClusterError("no-grant", `${d.name} may not coordinate this cluster.`, 403);
  const by = grant;
  setLogging(k, true);
  const log = k.meta("local.log") ?? "";
  k.db.exec("DELETE FROM kernel_log");
  k.db.transaction(() => {
    become(k, me.id, by, null, epoch, sign);
    // Nobody decided that the last one is gone, so its tabs get the usual grace period.
    k.db.exec("DELETE FROM meta WHERE key = 'local.deposed'");
    k.setMeta("local.log", log);
    setPosition(k, seq, hash);
    const next = k.bumpEpoch(), known = new Set(k.revokedKeys());
    for (const key of [...new Set(revoked)].sort().filter((r) => !known.has(r))) {
      const id = k.devices(true).find((x) => x.publicKey === key)?.id ?? clientsOf(k).find((x) => x.publicKey === key)?.id ?? "unknown";
      drop(k, { deviceId: id, publicKey: key }, next, Date.now());
    }
    // It votes on, and the tabs that may move are copied to it again.
    const old = last ? k.device(last) : null;
    k.setMeta("standby", last === me.id ? standby : old && old.state !== "removed" ? old.id : "");
    c.claim = proof(k, sign);
    c.commit();
  });
  use(k, c);
}

/** What another device needs to follow this kernel's store. */
export function trustOf(k: ClusterKernel): StoreTrust {
  return { clusterId: k.clusterId ?? "", rank: rankOf(k), keys: coordinatorKeys(k), revoked: revocations(k).map((r) => r.publicKey) };
}

/** Every device that coordinated so far and wasn't removed, by ID: a device that steps down still checks what they signed. */
export const coordinatorKeys = (k: ClusterKernel): Record<string, string> => Object.fromEntries(k.devices().filter((d) => d.owner).map((d) => [d.id, d.publicKey]));

// ---- the lease ----

export const LEASE_SECONDS = 10;
export const RENEW_EVERY = 3;
const DELAY_PER_RANK = 1;

export type LeaseStep = { do: "wait" } | { do: "renew"; epoch: number } | { do: "take"; from: CoordinatorRow };

/** When a device renews, steps back or takes over, by its own clock alone (design section 6.4). It only decides:
 *  whoever owns it does the asking, and the simulation runs these same rules. */
export class CoordinatorLease {
  /** Its place among the devices that may coordinate, from 0; null when it may not. */
  place: number | null = null;
  /** The epoch this device coordinates in. */
  epoch: number | null = null;
  private renewed = -Infinity;
  private seen: CoordinatorRow | null = null;
  private since = 0;

  /** May this device act as the coordinator at `now`? */
  leads(now: number): boolean {
    return this.epoch !== null && now - this.renewed < LEASE_SECONDS;
  }

  /** The lease is this device's: it was renewed or taken by a request sent at `sent`. The answer's time doesn't count. */
  held(epoch: number, sent: number): void {
    this.renewed = this.epoch === epoch ? Math.max(sent, this.renewed) : sent;
    this.epoch = epoch;
    this.seen = null;
  }

  /** Another device has it. */
  lost(): void {
    this.epoch = this.seen = null;
  }

  /** It follows another device's records, so whatever lease it had is over, also when nobody told it. */
  follows(): void {
    this.epoch = null;
  }

  /** What this device's voter says. */
  saw(row: CoordinatorRow, now: number): void {
    const s = this.seen;
    if (s?.epoch === row.epoch && s.holder === row.holder && s.renewals === row.renewals) return;
    this.seen = row;
    this.since = now;
  }

  /** Another device renewed it just now. */
  isRenewed(now: number): boolean {
    return this.seen !== null && this.seen.holder !== "" && now - this.since < 2 * RENEW_EVERY;
  }

  next(now: number): LeaseStep {
    if (this.epoch !== null) return now - this.renewed >= RENEW_EVERY ? { do: "renew", epoch: this.epoch } : { do: "wait" };
    if (this.place === null || !this.seen?.holder || now - this.since < LEASE_SECONDS + DELAY_PER_RANK * this.place) return { do: "wait" };
    return { do: "take", from: this.seen };
  }
}
