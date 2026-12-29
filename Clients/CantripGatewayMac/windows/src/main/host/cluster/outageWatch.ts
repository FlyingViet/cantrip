// On the main device: tells the owner once when another device stops reporting (docs/cluster.md).
// macOS: OutageWatch.swift.
import type { ClusterKernel, DeviceRecord } from "./kernel";
import { type Away, checkOutages, LISTEN_EVERY_MS, Listening, type Outages, outageText, outageTitle } from "./reporting";
import { activeDevice, loadUpgrade } from "./upgrade";

const saved = (k: ClusterKernel): Outages => JSON.parse(k.meta("outages") || '{"told":{},"away":{}}') as Outages;

/** A member said it restarts or sleeps. */
export function deviceLeaves(k: ClusterKernel, id: string, kind: Away, now: number): void {
  const o = saved(k);
  o.away[id] = { kind, at: now };
  k.setMeta("outages", JSON.stringify(o));
}

/** Saved before anyone is told: a coordinator that dies in between stays silent rather than tell it twice. */
export function newOutages(k: ClusterKernel, since: number, now: number): DeviceRecord[] {
  const o = saved(k), before = JSON.stringify(o), upgrade = loadUpgrade(k);
  const found = checkOutages(o, k.devices(), { coordinator: k.coordinatorId, upgrading: upgrade ? activeDevice(upgrade) : undefined, since, now });
  if (JSON.stringify(o) !== before) k.setMeta("outages", JSON.stringify(o));
  return found;
}

export interface OutageWatchDeps {
  kernel(): ClusterKernel | null;
  /** This device coordinates, and with voters it holds the lease. */
  leads(): boolean;
  tell(title: string, body: string): void;
  log?: (line: string) => void;
}

export class OutageWatch {
  private timer: ReturnType<typeof setInterval> | null = null;
  private listening: Listening | null = null;

  constructor(private readonly d: OutageWatchDeps) {}

  /** With every change of the cluster. A single device has nobody to listen to. */
  refresh(coordinates: boolean): void {
    if (!coordinates) return this.stop();
    if (this.timer) return;
    this.tick(Date.now());
    this.timer = setInterval(() => this.tick(Date.now()), LISTEN_EVERY_MS);
    this.timer.unref();
  }

  stop(): void {
    if (this.timer) clearInterval(this.timer);
    this.timer = this.listening = null;
  }

  tick(now: number): void {
    const k = this.d.leads() ? this.d.kernel() : null;
    if (!k?.clusterId) {
      this.listening = null; // Whoever leads next listens from then on.
      return;
    }
    this.listening ??= new Listening(now);
    this.listening.tick(now);
    let found: DeviceRecord[];
    try {
      found = newOutages(k, this.listening.since, now);
    } catch {
      return; // Not saved, so not told: the next look finds it again.
    }
    if (!found.length) return;
    this.d.log?.(`cluster: no report from ${found.map((d) => d.id).join(", ")}; told the owner`);
    this.d.tell(outageTitle(found), outageText(found, now));
  }
}
