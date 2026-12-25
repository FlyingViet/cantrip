// One voting host's part in who coordinates (design section 6.4), one step at a time: it renews its own lease, or
// follows the log and takes over when the lease runs out. Mirrors CoordinatorSeat.swift. No timer of its own, so the
// simulation runs exactly this.
import { ClusterError } from "./errors";
import type { ClusterKernel } from "./kernel";
import { CoordinatorLease, follow, hasStoreCopy, isCurrent, LEASE_SECONDS, type CoordinatorRow, type KernelStore, type StoreTrust } from "./store";

export type SeatEvent =
  | { is: "none" }
  /** The lease is this device's, in this epoch: take over next, with a copy that has everything. */
  | { is: "took"; epoch: number }
  /** Another device has the lease: this one stops coordinating. */
  | { is: "deposed" }
  /** The store was closed: the cluster goes on without voters. Its last coordinator keeps the records. */
  | { is: "closed" };

const TRIES = 3;
const REST = 3 * LEASE_SECONDS;
const NONE: SeatEvent = { is: "none" };

const answer = async <T>(asked: Promise<T>): Promise<T | undefined> => asked.catch(() => undefined);

export class CoordinatorSeat {
  readonly lease = new CoordinatorLease();
  /** Takeovers in a row that failed, and until when this device leaves the lease to the others. */
  private failures = 0;
  private restsUntil = -Infinity;
  /** Why this device's copy doesn't follow the store, or couldn't be used; null while all is well. */
  problem: string | null = null;

  constructor(
    readonly store: KernelStore,
    private readonly me: string,
    private readonly clock: () => number,
  ) {}

  /** May this device act as the coordinator right now? Asked before every write. */
  get leads(): boolean {
    return this.lease.leads(this.clock());
  }

  /** The coordinator's step. Its kernel says in which epoch it coordinates. */
  async hold(epoch: number): Promise<SeatEvent> {
    if (this.lease.epoch === epoch && this.lease.next(this.clock()).do === "wait") return NONE;
    const sent = this.clock(), kept = await answer(this.store.renew(epoch, this.me));
    if (kept === undefined) return NONE; // `leads` runs out by itself.
    if (kept) {
      this.lease.held(epoch, sent);
      return NONE;
    }
    this.lease.lost();
    const row = await answer(this.store.row(true));
    if (!row) return NONE; // Asked again; nothing is written until then.
    // Only this device can close the store in its own epoch. A later one means that another took over first.
    if (!row.holder) return { is: row.epoch === epoch + 1 ? "closed" : "deposed" };
    return row.epoch === epoch && row.holder === this.me ? NONE : { is: "deposed" };
  }

  /** Any other voting host's step. `place` is its turn, null when it can't coordinate; `copy` is its own copy. */
  async watch(copy: ClusterKernel, trust: StoreTrust, place: number | null): Promise<SeatEvent> {
    this.lease.follows();
    try {
      follow(copy, this.store, trust);
      this.problem = null;
    } catch (e) {
      this.problem = said(e);
    }
    const row: CoordinatorRow | null | undefined = await answer(this.store.row());
    if (!row) return NONE;
    if (!row.holder) return { is: "closed" };
    const now = this.clock();
    this.lease.place = place;
    this.lease.saw(row, now);
    if (place === null || !hasStoreCopy(copy) || now < this.restsUntil) return NONE;
    if (row.holder === this.me) {
      // Taken before, but the answer or this process got lost.
      const sent = this.clock();
      return (await answer(this.store.renew(row.epoch, this.me))) ? this.taken(copy, trust, row.epoch, sent) : NONE;
    }
    const step = this.lease.next(now);
    if (step.do !== "take") return NONE;
    const sent = this.clock();
    return (await answer(this.store.take(step.from, this.me))) ? this.taken(copy, trust, step.from.epoch + 1, sent) : NONE;
  }

  /** From here on nobody else can write, so what the store has now is all there will be. */
  private taken(copy: ClusterKernel, trust: StoreTrust, epoch: number, sent: number): SeatEvent {
    try {
      follow(copy, this.store, trust, true);
      if (!isCurrent(copy, trust)) throw new ClusterError("old-copy", "The store has only records from before the coordinator this device last followed.");
    } catch (e) {
      // Keeping the lease anyway would shut out a device whose copy is good.
      this.problem = said(e);
      this.failed();
      return NONE;
    }
    this.lease.held(epoch, sent);
    return { is: "took", epoch };
  }

  /** The copy became the kernel. */
  succeeded(): void {
    this.failures = 0;
  }

  /** The copy couldn't become the kernel: this device doesn't coordinate after all. It tries again a few times, then
   *  lets the lease run out, or nobody could ever take it. */
  failed(): void {
    this.lease.lost();
    if (++this.failures < TRIES) return;
    this.failures = 0;
    this.restsUntil = this.clock() + REST;
  }
}

const said = (e: unknown): string => (e instanceof Error ? e.message : String(e));
