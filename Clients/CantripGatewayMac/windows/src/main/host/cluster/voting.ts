// This device as a voter (design sections 6.3 and 6.4): it keeps its store running, holds the coordinator's lease or
// waits for its turn, and on the coordinator changes who votes, one step at a time. Mirrors ClusterVoting.swift. The
// rules are in seat.ts and voters.ts; here are the files, the clock and the order. Its one timer runs only while an
// owner wants voters or this device is one.
import { existsSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { sign, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";
import { ClusterKernel } from "./kernel";
import type { Membership } from "./member";
import { writePrivate } from "./privateFile";
import { CoordinatorSeat } from "./seat";
import { coordinatorEpoch } from "./standby";
import * as store from "./store";
import { databaseFiles, removeFiles } from "./succession";
import type { VotingStatus } from "./votingStatus";
import * as voters from "./voters";
import type { VoterPlan, VoterReport } from "./voters";
import { VoterStore, type VoterStoreOptions } from "./voterStore";

/** How long the first voters may take to get their stores ready before everything goes back. */
const CONVERSION_MS = 120_000;
const FRESH_MS = 15_000;
/** How often a voter asks whether it leads the store. */
const HAND_OVER_MS = 5_000;

export const voterFolder = (dir: string): string => join(dir, "voter");

/** Null when this device isn't the coordinator of voters, or its Cantrip doesn't run. */
export function votingStatus(dir: string): VotingStatus | null {
  const file = join(voterFolder(dir), "status.json");
  const at = statSync(file, { throwIfNoEntry: false })?.mtimeMs;
  if (at === undefined || Date.now() - at > 30_000) return null;
  try {
    return JSON.parse(readFileSync(file, "utf8")) as VotingStatus;
  } catch {
    return null;
  }
}

/** For `cantrip cluster`, which changes the same records from its own process: there the store itself decides who may. */
export function attachForCommand(k: ClusterKernel, dir: string, key: () => DeviceKeyPair): void {
  const me = k.coordinatorId;
  if (k.isReplicated && me) store.attach(k, new VoterStore(voterFolder(dir)).store, me, () => true, (text) => sign(text, key().secretKey));
}

export interface VotingHost {
  dir: string;
  kernel(): ClusterKernel | null;
  membership(): Membership | null;
  key(): DeviceKeyPair;
  /** `next` is this device's kernel, ready and closed: it takes its place, and this device is no member any more. */
  finish(next: string): void;
  /** This device became or stopped being the coordinator. */
  changed(): void;
  onChange?(): void;
  log?(line: string): void;
  store?: VoterStoreOptions;
}

export class ClusterVoting {
  readonly store: VoterStore;
  private readonly folder: string;
  private timer: ReturnType<typeof setInterval> | null = null;
  private busy: Promise<void> | null = null;
  private seatNow: CoordinatorSeat | null = null;
  private reports: Record<string, { said: VoterReport; at: number }> = {};
  private own: VoterReport = { node: null, generation: 0, ready: false };
  private offered = false;
  private replica: ClusterKernel | null = null;
  private waitingSince: number | null = null;
  private shortened = -Infinity;
  private handed = -Infinity;
  private wrote = { text: "", at: -Infinity };
  private problem = "";
  /** This device is to vote no more; done by the next step. */
  private erasing = false;
  /** Cantrip quit: a late answer starts nothing again. */
  private halted = false;

  constructor(private readonly d: VotingHost) {
    this.folder = voterFolder(d.dir);
    this.store = new VoterStore(this.folder, d.store);
    this.store.log = d.log;
  }

  /** This device is one of the voters. */
  get votes(): boolean {
    return this.store.exists && this.store.plan !== null;
  }

  /** Holds the lease, so its records may change. */
  get leads(): boolean {
    return this.seatNow?.leads === true;
  }

  private seat(me: string): CoordinatorSeat {
    return (this.seatNow ??= new CoordinatorSeat(this.store.store, me, () => performance.now() / 1_000));
  }

  private readonly sign = (text: string): string => sign(text, this.d.key().secretKey);

  /** Called when the host opens its kernel. */
  attach(k: ClusterKernel): void {
    if (k.coordinatorId) store.attach(k, this.store.store, k.coordinatorId, () => this.leads, this.sign);
  }

  // ---- start and stop ----

  private get needed(): boolean {
    if (this.store.exists) return true;
    const k = this.d.kernel();
    return !!k && (k.isReplicated || voters.voterPlan(k) !== null || voters.wantedVoters(k).length > 1);
  }

  /** After anything changed about the cluster. */
  refresh(): void {
    if (this.halted || this.timer || !this.needed) return;
    this.timer = setInterval(() => void this.step(), 1_000);
    this.timer.unref();
    void this.step();
  }

  private rest(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    this.seatNow = null;
    this.reports = {};
    this.own = { node: null, generation: 0, ready: false };
    this.offered = false;
    this.waitingSince = null;
    this.wrote = { text: "", at: -Infinity };
    this.closeReplica();
  }

  private closeReplica(): void {
    this.replica?.close();
    this.replica = null;
  }

  /** Cantrip quits: the vote pauses with it. The files stay. */
  halt(): void {
    this.halted = true;
    this.erasing = false; // The next start finds the folder and does it.
    this.rest();
    this.store.halt();
  }

  /** This device votes no more, or left its cluster. */
  erase(): void {
    if (!this.store.exists) return;
    this.erasing = true;
    void this.step();
  }

  private async eraseNow(): Promise<void> {
    this.rest();
    await this.store.stop();
    removeFiles(this.folder);
    this.erasing = false;
    this.d.log?.("cluster-voter: this device votes no more");
  }

  // ---- the step ----

  /** One at a time; the next one sees whatever this one left open. */
  private step(): Promise<void> {
    if (this.busy) return this.busy;
    this.busy = this.tick()
      .then(() => 0, (e: unknown) => {
        this.note(`A step went wrong: ${said(e)}`);
        return 1_000;
      })
      .then((wait) => {
        this.busy = null;
        // Windows may still hold a file for a moment.
        if (this.erasing) setTimeout(() => void this.step(), wait).unref();
      });
    return this.busy;
  }

  private async tick(): Promise<void> {
    if (this.erasing) return this.eraseNow();
    if (!this.timer) return;
    const m = this.d.membership();
    if (m?.cluster) return this.follow(m);
    const k = this.d.kernel();
    if (k?.clusterId) return this.coordinate(k);
    this.rest();
  }

  /** Nobody stopped this, or changed what this device is, while it waited for an answer. */
  private still(k: ClusterKernel): boolean {
    return this.timer !== null && !this.erasing && this.d.kernel() === k;
  }

  /** Starts the store with the list this device has, and notes what it says. */
  private async run(me: string): Promise<void> {
    const plan = this.store.plan;
    if (plan) await this.attempt("The store on this device can't start", () => this.store.run(plan, me));
    const state = await this.store.state();
    if (this.timer) this.own = { node: this.store.node(me), ...state };
  }

  private fresh(): Record<string, VoterReport> {
    const now = performance.now();
    return Object.fromEntries(Object.entries(this.reports).filter(([, r]) => now - r.at < FRESH_MS).map(([id, r]) => [id, r.said]));
  }

  private async coordinate(k: ClusterKernel): Promise<void> {
    const me = k.coordinatorId ?? "", plan = voters.voterPlan(k), wanted = voters.wantedVoters(k), replicated = k.isReplicated;
    this.closeReplica(); // From when this device followed another one.
    if (!plan && wanted.length <= 1 && !replicated) {
      this.rest();
      if (this.store.exists) this.erasing = true;
      return;
    }
    if (replicated) {
      const event = await this.seat(me).hold(coordinatorEpoch(k));
      if (!this.still(k)) return;
      if (event.is === "closed") {
        return this.attempt("The voters couldn't be stopped", () => {
          store.unreplicate(k, me, true);
          voters.dropVoters(k);
          this.seatNow = null;
        });
      }
      // Nothing changes here from now on; `SuccessionWatch` finds the new one and steps down.
      if (event.is === "deposed") this.d.log?.("cluster-voter: another device coordinates now");
    }
    const kept = this.store.plan;
    if (plan && (kept?.generation !== plan.generation || kept.password !== plan.password) && voters.mayTake(me, plan, me, this.fresh())) {
      await this.attempt("The voters' list couldn't be saved", () => this.store.keep(plan));
    }
    await this.run(me);
    if (!this.still(k)) return;
    this.reports[me] = { said: this.own, at: performance.now() };
    try {
      if (replicated && !this.leads) return;
      if (replicated) await this.attempt("The last change couldn't be checked", () => store.settleStore(k));
      await this.change(k, me, plan, wanted, replicated);
      if (replicated && this.still(k) && k.isReplicated && performance.now() - this.shortened > 60_000) {
        this.shortened = performance.now();
        await this.attempt("The log couldn't be shortened", () => store.shortenStore(k, me, this.sign));
      }
    } finally {
      this.writeStatus(plan, replicated);
    }
  }

  private async change(k: ClusterKernel, me: string, plan: VoterPlan | null, wanted: string[], replicated: boolean): Promise<void> {
    const next = voters.nextChange(wanted, plan, replicated, this.fresh(), voters.goneVoters(k));
    if (next.do !== "wait") {
      this.waitingSince = null;
      return this.attempt("The voters couldn't be changed", async () => {
        switch (next.do) {
          case "none":
            this.problem = "";
            return;
          case "plan":
            try {
              voters.planVoters(k, next.nodes, me, this.sign);
            } catch (e) {
              // The first list: trying it again every second would never end.
              if (!plan) voters.dropVoters(k);
              throw e;
            }
            this.d.log?.(`cluster-voter: a new list of ${next.nodes.length} voters: ${next.nodes.map((n) => n.id).join(", ")}`);
            return;
          case "replicate":
            store.replicate(k, this.store.store, me, this.sign);
            this.attach(k);
            await this.seat(me).hold(coordinatorEpoch(k));
            this.d.log?.(`cluster-voter: the cluster's records count with a majority of ${plan?.nodes.length ?? 0} voters from now on`);
            return this.d.changed();
          case "remove":
            await this.store.forget(next.id);
            if (this.still(k)) voters.planVoters(k, (plan?.nodes ?? []).filter((n) => n.id !== next.id), me, this.sign);
            return;
          case "stop":
            store.unreplicate(k, me);
            voters.dropVoters(k, wanted.length > 1);
            this.seatNow = null;
            this.erasing = true;
            this.d.log?.("cluster-voter: this device alone keeps the cluster's records again");
            return this.d.changed();
        }
      });
    }
    const now = performance.now();
    this.waitingSince ??= now;
    this.problem = `Waiting for the store on ${next.for.join(", ")}`;
    // Nothing depends on the new voters yet, so a device that doesn't manage it can't hold the cluster up.
    if (replicated || now - this.waitingSince < CONVERSION_MS) return;
    this.waitingSince = null;
    await this.attempt("The voters couldn't be stopped", () => {
      voters.dropVoters(k);
      this.erasing = true;
      this.note(`The voters weren't ready within two minutes (${next.for.join(", ")}), so nothing was changed.`);
    });
  }

  private async attempt(what: string, body: () => void | Promise<void>): Promise<void> {
    try {
      await body();
    } catch (e) {
      this.note(`${what}: ${said(e)}`);
    }
  }

  private note(text: string): void {
    if (this.problem !== text) this.d.log?.(`cluster-voter: ${text}`);
    this.problem = text;
  }

  // ---- another device coordinates ----

  private async follow(m: Membership): Promise<void> {
    if (!this.votes) {
      // Offered, and no list yet.
      if (!this.offered) this.rest();
      return;
    }
    removeFiles(join(this.folder, "status.json")); // From when this device coordinated.
    await this.run(m.deviceId);
    if (!this.timer || this.erasing) return;
    const copy = (this.replica ??= ClusterKernel.open(join(this.folder, "replica.sqlite")));
    const seat = this.seat(m.deviceId);
    if (!store.hasStoreCopy(copy) && !this.own.ready) return;
    const event = await seat.watch(copy, trustIn(m), voters.successionPlace(copy, m.deviceId));
    if (!this.timer || this.erasing || this.replica !== copy) return;
    if (seat.problem) this.note(`This device can't follow the cluster's store: ${seat.problem}`);
    if (event.is !== "took") {
      // Not to one that is gone: the voters would wait for it, when they are to agree on the next.
      if (this.own.ready && seat.lease.isRenewed(performance.now() / 1_000) && performance.now() - this.handed > HAND_OVER_MS) {
        this.handed = performance.now();
        await this.attempt("The store couldn't be handed to the coordinator", async () => {
          if (await this.store.handOver(m.cluster!.coordinatorId)) this.d.log?.(`cluster-voter: ${m.cluster!.coordinatorId} leads the store from now on`);
        });
      }
      return;
    }
    try {
      this.takeOver(copy, event.epoch, m, seat);
    } catch (e) {
      seat.failed();
      this.d.log?.(`cluster-voter: this device got the lease for epoch ${event.epoch} but couldn't take over: ${said(e)}`);
    }
  }

  /** The lease is this device's. Like a promotion, everything happens in a second file that takes its place last. */
  private takeOver(copy: ClusterKernel, epoch: number, m: Membership, seat: CoordinatorSeat): void {
    const next = join(this.d.dir, "kernel.next.sqlite"), key = this.d.key();
    removeFiles(...databaseFiles(next));
    try {
      copy.db.prepare("VACUUM INTO ?").run(next);
      const k = ClusterKernel.open(next);
      try {
        store.takeOver(k, this.store.store, epoch, { id: m.deviceId, publicKey: key.publicKey }, () => seat.leads, (text) => sign(text, key.secretKey), m.revoked);
        // Everything is in the one file afterwards.
        k.db.exec("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;");
      } finally {
        k.close();
      }
      this.d.finish(next);
    } finally {
      removeFiles(...databaseFiles(next));
    }
    seat.succeeded();
    this.closeReplica();
    this.shortened = -Infinity;
    this.reports = {};
    removeFiles(...databaseFiles(join(this.folder, "replica.sqlite")));
    this.d.log?.(`cluster-voter: ${m.deviceId} coordinates now, epoch ${epoch}, after ${m.cluster?.coordinatorId}`);
    this.d.changed();
  }

  // ---- what a member and its coordinator say about the store ----

  /** Goes with a member's heartbeat; null while nobody asked. */
  report(me: string): VoterReport | null {
    if (!this.offered && !this.store.exists) return null;
    return { ...this.own, node: this.own.node ?? this.store.node(me) };
  }

  /** What the coordinator answered. Only a list it signed starts anything. */
  told(json: unknown, m: Membership): void {
    const j = (json && typeof json === "object" ? json : {}) as { off?: unknown; offer?: unknown; plan?: VoterPlan };
    if (j.off === true) return this.erase();
    if (j.offer === true) this.offered = true;
    const mine = j.plan && m.cluster ? this.store.node(m.deviceId) : null;
    if (!j.plan || !mine || !m.cluster) return;
    const refusal = voters.planRefusal(j.plan, m.clusterId, { id: m.cluster.coordinatorId, key: m.cluster.coordinatorKey }, mine, this.store.plan);
    if (refusal) return this.d.log?.(`cluster-voter: refused a list of voters from ${m.cluster.coordinatorId}: ${refusal}`);
    this.store.keep(j.plan);
    this.refresh();
  }

  /** On the coordinator: what a voter says, and what it should do next. */
  heard(id: string, json: unknown, k: ClusterKernel): Record<string, unknown> | null {
    const reported = readReport(json, id), plan = voters.voterPlan(k), wanted = voters.wantedVoters(k);
    if (reported) this.reports[id] = { said: reported, at: performance.now() };
    if (plan?.nodes.some((n) => n.id === id)) {
      return reported && reported.generation !== plan.generation && voters.mayTake(id, plan, k.coordinatorId ?? "", this.fresh()) ? { plan } : null;
    }
    // A witness always says what it would vote with, so it holds nothing to give up before its first list.
    if (reported && (reported.generation > 0 || (reported.node && !wanted.includes(id) && k.device(id)?.tier !== "witness"))) {
      // It makes a new key next time: a list with the certificate it has just named would shut it out.
      delete this.reports[id];
      return { off: true };
    }
    return !reported?.node && wanted.includes(id) ? { offer: true } : null;
  }

  // ---- for people ----

  /** Whether a voter's store takes part right now, as it said itself. */
  isReady(id: string): boolean {
    return this.fresh()[id]?.ready === true;
  }

  private writeStatus(plan: VoterPlan | null, replicated: boolean): void {
    if (!this.store.exists || this.erasing) return;
    const ids = plan?.nodes.map((n) => n.id) ?? [], now = this.fresh();
    const s: VotingStatus = { voters: ids, ready: ids.filter((id) => now[id]?.ready), replicated, leads: !replicated || this.leads, problem: this.problem };
    const text = JSON.stringify(s), changed = text !== this.wrote.text;
    if (!changed && performance.now() - this.wrote.at < 10_000) return;
    this.wrote = { text, at: performance.now() };
    writePrivate(join(this.folder, "status.json"), text);
    if (changed) this.d.onChange?.();
  }

  get status(): VotingStatus | null {
    return existsSync(this.folder) ? votingStatus(this.d.dir) : null;
  }
}

/** Whose word counts here, for the store's entries. */
export function trustIn(m: Membership): store.StoreTrust {
  const c = m.cluster!;
  return { clusterId: m.clusterId, rank: { epoch: m.coordinatorEpoch ?? 1, holder: c.coordinatorId }, keys: { ...m.followed, [c.coordinatorId]: c.coordinatorKey }, revoked: m.revoked };
}

/** Each speaks for itself only: another one's name would end up on the list twice. */
export function readReport(json: unknown, id: string): VoterReport | null {
  const r = json as VoterReport | null;
  if (!r || typeof r !== "object" || !Number.isInteger(r.generation) || typeof r.ready !== "boolean") return null;
  const n = r.node;
  if (n && (typeof n.id !== "string" || typeof n.address !== "string" || typeof n.cert !== "string")) return null;
  return { node: n?.id === id ? { id: n.id, address: n.address, cert: n.cert } : null, generation: r.generation, ready: r.ready };
}

const said = (e: unknown): string => (e instanceof ClusterError || e instanceof Error ? e.message : String(e));
