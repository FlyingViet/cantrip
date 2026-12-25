// The two sides of a pair (design sections 4.3 and 6.3). On the main device the standby waits for the next change of
// the cluster's records; its first request starts the change log, so without a standby nothing is recorded and
// nothing here runs. On the standby a file of its own takes them in. Mirrors StandbyFeed.swift, without the tabs'
// copies: this host runs no tabs for a cluster.
import { chmodSync, existsSync, renameSync } from "node:fs";
import { join } from "node:path";
import { hashHex, randomNonceText, sign, verify, type DeviceKeyPair } from "./crypto";
import { ClusterError } from "./errors";
import { ClusterKernel } from "./kernel";
import { applyCopy, copied, kernelCopy, logHead, setLogging, isLogging, type KernelCopy, type KernelPosition } from "./kernelLog";
import type { Fetch, Membership } from "./member";
import { canonical } from "./protocol";
import type { ClusterReply, ClusterService, SignedHeaders } from "./service";
import * as standby from "./standby";
import { databaseFiles, removeFiles } from "./succession";

export const STANDBY_ROUTE = "/cluster/v1/standby";
/** A device that can keep a copy and take over says so. */
export const COPY_CAPABILITY = "kernel-copy";
const LOOK_MS = 250;

const feedText = (device: string, nonce: string, payload: string) => canonical("standby", [["device", device], ["nonce", nonce], ["body", hashHex(payload)]]);

export class StandbyFeed {
  waitMs = 20_000;
  private waiter: { position: KernelPosition | null; until: number; send(body: Record<string, unknown>): void } | null = null;
  private timer: ReturnType<typeof setInterval> | null = null;
  private heardAt = 0;

  constructor(private readonly d: { kernel(): ClusterKernel | null; service: ClusterService; key(): DeviceKeyPair; log?: (line: string) => void }) {}

  takes(path: string): boolean {
    return path === STANDBY_ROUTE || path.startsWith(`${STANDBY_ROUTE}/`);
  }

  /** Whether the standby is connected. */
  get isHeard(): boolean {
    return this.waiter !== null || Date.now() - this.heardAt < 5_000;
  }

  async handle(method: string, path: string, headers: SignedHeaders, rawBody: string, onGone?: (gone: () => void) => void): Promise<ClusterReply> {
    try {
      const k = this.d.kernel();
      if (!k?.clusterId) throw new ClusterError("no-cluster", "This device has no cluster.", 404);
      const device = this.d.service.authenticate(k, method, path, headers, rawBody);
      if (standby.standbyId(k) !== device.id) throw new ClusterError("not-standby", "This device isn't the standby.", 403);
      if (method !== "POST" || path !== STANDBY_ROUTE) throw new ClusterError("not-found", "Unknown cluster route.", 404);
      const json = JSON.parse(rawBody || "{}") as { nonce?: unknown; log?: unknown; seq?: unknown };
      if (typeof json.nonce !== "string" || json.nonce.length > 128) throw new ClusterError("bad-request", "Malformed request.");
      const nonce = json.nonce;
      const position = typeof json.log === "string" && Number.isInteger(json.seq) ? { log: json.log, seq: json.seq as number } : null;
      const now = Date.now(), heard = standby.standbyHeard(k), seq = position?.seq ?? 0;
      // With voters the records come from the store.
      if (!k.isReplicated) {
        if (!isLogging(k)) this.d.log?.(`cluster-standby: ${device.id} keeps a copy from now on`);
        setLogging(k, true);
        if (!heard || now - heard.at > 5_000 || heard.seq !== seq) standby.hearStandby(k, seq, now);
      }
      const key = this.d.key();
      return await new Promise<ClusterReply>((resolve) => {
        this.answer({}); // The one before this gave up.
        const mine = (this.waiter = {
          position,
          until: now + this.waitMs,
          send: (body) => {
            const payload = JSON.stringify(body);
            resolve({ status: 200, body: { payload, signature: sign(feedText(device.id, nonce, payload), key.secretKey) } });
          },
        });
        // It hung up, as a standby does that takes over: waiting on would keep this device from asking whether it did.
        onGone?.(() => {
          if (this.waiter !== mine) return;
          const before = this.heardAt;
          this.answer({});
          this.heardAt = before;
        });
        // The counter is one small read, and it also shows what `cantrip cluster` changed from its own process.
        this.timer = setInterval(() => this.look(), LOOK_MS);
        this.timer.unref();
        this.look();
      });
    } catch (e) {
      if (e instanceof ClusterError) return { status: e.status, body: { error: e.message, code: e.code } };
      return { status: 500, body: { error: "cluster request failed" } };
    }
  }

  private look(): void {
    const w = this.waiter;
    if (!w) return;
    try {
      const k = this.d.kernel();
      if (k?.isReplicated) {
        if (w.position || Date.now() >= w.until) this.answer(w.position ? { voters: true } : {});
        return;
      }
      const head = k && logHead(k);
      if (!k || !head) return this.answer({});
      if (head.log !== w.position?.log || head.seq !== w.position.seq) return this.answer({ copy: kernelCopy(k, w.position) });
    } catch {
      return this.answer({}); // The next request finds out why.
    }
    if (Date.now() >= w.until) this.answer({});
  }

  private answer(body: Record<string, unknown>): void {
    const w = this.waiter;
    if (this.timer) clearInterval(this.timer);
    this.timer = null;
    this.waiter = null;
    if (!w) return;
    this.heardAt = Date.now();
    w.send(body);
  }

  close(): void {
    this.answer({});
  }
}

/** What the copy needs of the member it belongs to. */
export interface CopyMember {
  readonly stateDir: string;
  membership(): Membership | null;
  deviceKey(): Promise<DeviceKeyPair>;
  request(m: Membership, method: string, path: string, body: string, init: Pick<Parameters<Fetch>[1], "timeoutMs" | "signal">): Promise<{ status: number; json: Record<string, unknown> } | null>;
}

export class StandbyCopy {
  private mirror: ClusterKernel | null = null;
  private loop: AbortController | null = null;
  private tabs = "";
  log?: (line: string) => void;

  constructor(private readonly member: CopyMember) {}

  private get file(): string {
    return join(this.member.stateDir, "standby.sqlite");
  }

  /** What each heartbeat's answer says. */
  set(on: boolean): void {
    if (on) this.start();
    else this.drop();
  }

  private start(): void {
    if (this.loop) return;
    const loop = (this.loop = new AbortController());
    void (async () => {
      let pause = 1_000;
      while (!loop.signal.aborted) {
        if (await this.poll(loop.signal)) {
          pause = 1_000;
          continue;
        }
        pause = Math.min(pause * 2, 10_000);
        await new Promise<void>((resolve) => {
          const timer = setTimeout(resolve, pause);
          timer.unref();
          loop.signal.addEventListener("abort", () => (clearTimeout(timer), resolve()), { once: true });
        });
      }
    })();
  }

  stop(): void {
    this.loop?.abort();
    this.loop = null;
    this.mirror?.close();
    this.mirror = null;
  }

  /** Another device is the standby now, or this one coordinates: no copy stays here. */
  drop(): void {
    this.stop();
    this.tabs = "";
    if (!existsSync(this.file)) return;
    try {
      removeFiles(...databaseFiles(this.file));
    } catch (e) {
      this.log?.(`cluster-standby: the old copy couldn't be removed yet: ${e instanceof Error ? e.message : String(e)}`);
    }
  }

  private open(): ClusterKernel {
    return (this.mirror ??= ClusterKernel.open(this.file));
  }

  /** The voters keep the records now: an old copy must never be promoted. */
  private forgetRecords(): void {
    this.mirror?.close();
    this.mirror = null;
    removeFiles(...databaseFiles(this.file));
  }

  /** Up to where this device has everything. */
  get position(): KernelPosition | null {
    return existsSync(this.file) ? copied(this.open()) : null;
  }

  private async poll(signal: AbortSignal): Promise<boolean> {
    try {
      const m = this.member.membership();
      if (!m?.cluster) return false;
      const nonce = randomNonceText();
      const body = JSON.stringify({ nonce, tabs: this.tabs, ...(this.position ?? {}) });
      const reply = await this.member.request(m, "POST", STANDBY_ROUTE, body, { timeoutMs: 45_000, signal });
      const { payload, signature } = reply?.json ?? {};
      if (signal.aborted || reply?.status !== 200 || typeof payload !== "string" || typeof signature !== "string") return false;
      if (!verify(feedText(m.deviceId, nonce, payload), signature, m.cluster.coordinatorKey)) return false;
      const json = JSON.parse(payload) as { copy?: KernelCopy; digest?: unknown; voters?: unknown };
      if (json.voters === true) this.forgetRecords();
      if (json.copy) applyCopy(this.open(), json.copy);
      // Named again next time, so a Mac says only what is new. Their copies stay with devices that run tabs.
      if (typeof json.digest === "string") this.tabs = json.digest;
      return true;
    } catch (e) {
      if (!signal.aborted) this.log?.(`cluster-standby: a change couldn't be kept: ${e instanceof Error ? e.message : String(e)}`);
      return false;
    }
  }

  private mine(): { m: Membership; copy: ClusterKernel } {
    if (existsSync(join(this.member.stateDir, "voter", "plan.json"))) {
      throw new ClusterError("voters", "This cluster's voters choose the next main device by themselves, so there is nothing to promote.", 409);
    }
    const m = this.member.membership();
    if (!m || !this.position) throw new ClusterError("no-copy", "This device keeps no copy of the cluster, so it can't take over.", 404);
    return { m, copy: this.open() };
  }

  /** Whether the copy knows this paired device as one that may approve. */
  canApprove(signerId: string): boolean {
    const { copy } = this.mine();
    return copy.approver(signerId) !== null;
  }

  /** What shows an app that this device may take over. */
  proof(): ReturnType<typeof standby.proofOf> {
    const { m, copy } = this.mine(), me = copy.device(m.deviceId);
    return me ? standby.proofOf(copy, me) : [];
  }

  /** What the owner signs, here at the console or on a phone. */
  promotion(signerId: string, now: number, knows?: Parameters<typeof standby.promotionFor>[4]): standby.Promotion {
    const { m, copy } = this.mine();
    return standby.promotionFor(copy, m.deviceId, signerId, now, knows);
  }

  /**
   * Makes this device the coordinator. Everything happens in a second file that takes its place as the last step, so a
   * failure or a power cut before that leaves a standby.
   */
  async promote(p: standby.Promotion, kernelPath: string, now: number): Promise<void> {
    const key = await this.member.deviceKey();
    const { m, copy } = this.mine();
    const next = join(this.member.stateDir, "kernel.next.sqlite");
    removeFiles(...databaseFiles(next));
    try {
      copy.db.prepare("VACUUM INTO ?").run(next);
      const k = ClusterKernel.open(next);
      try {
        standby.promote(k, p, { id: m.deviceId, publicKey: key.publicKey }, now, (text) => sign(text, key.secretKey));
        // Everything is in the one file afterwards.
        k.db.exec("PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;");
      } finally {
        k.close();
      }
      this.finish(next, kernelPath);
    } finally {
      removeFiles(...databaseFiles(next));
    }
  }

  /** The last step of a change of coordinator, whoever decided it. `next` is this device's kernel, ready and closed. */
  finish(next: string, kernelPath: string): void {
    this.stop();
    removeFiles(...databaseFiles(kernelPath));
    renameSync(next, kernelPath);
  }
}
