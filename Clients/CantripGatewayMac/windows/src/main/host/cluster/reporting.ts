// Whether a device still reports to its coordinator. Members report every 2 seconds, so the
// kernel's last-seen time says when one stopped; its stored state and probe stay as they were.
// macOS: ClusterReporting.swift. Both hosts: Tests/Fixtures/cluster/reporting.json.

export const SILENT_AFTER_MS = 60_000;
/** A member saves when its coordinator last answered once a minute. */
export const COORDINATOR_SILENT_AFTER_MS = 180_000;
export const NOT_REPORTING = "not-reporting";

export function ago(ms: number): string {
  const s = Math.max(0, Math.floor(ms / 1000));
  if (s < 60) return "just now";
  if (s < 3600) return `${Math.floor(s / 60)} min ago`;
  if (s < 86_400) return `${Math.floor(s / 3600)} h ago`;
  return `${Math.floor(s / 86_400)} d ago`;
}

interface Seen {
  id: string;
  state: string;
  lastSeen: number;
}

/** The coordinator keeps the records and reports to nobody. */
export function reports(d: { id: string; lastSeen: number }, coordinator: string | null, now: number): boolean {
  return d.id === coordinator || now - d.lastSeen <= SILENT_AFTER_MS;
}

/** The state to show. A device the owner cordoned or drained keeps that state; whether it reports is shown next to it. */
export function shownState(d: Seen, coordinator: string | null, now: number): string {
  return !reports(d, coordinator, now) && (d.state === "ready" || d.state === "canary") ? NOT_REPORTING : d.state;
}

/** What `cantrip cluster status --json` adds per device. */
export function reportFields(d: Seen, coordinator: string | null, now: number): { state: string; reporting: boolean; lastReportAt: number; lastReport: string } {
  return { state: shownState(d, coordinator, now), reporting: reports(d, coordinator, now), lastReportAt: d.lastSeen, lastReport: new Date(d.lastSeen).toISOString() };
}

/** "2026-01-02 03:04 (5 min ago)", in the reader's time zone. */
export function lastReportText(at: number, now: number): string {
  const d = new Date(at), two = (n: number) => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${two(d.getMonth() + 1)}-${two(d.getDate())} ${two(d.getHours())}:${two(d.getMinutes())} (${ago(now - at)})`;
}

// ---- one alert per outage ----

/** A restart by hand or a short network gap is over by then. */
export const ALERT_AFTER_MS = 5 * 60_000;
/** Cantrip restarting or updating itself. One that still isn't back is an outage. */
export const RESTART_MS = 15 * 60_000;
/** Requests that were under way still arrive after a device said it goes. */
const LEAVING_MS = 60_000;
export const LISTEN_EVERY_MS = 30_000;

export type Away = "restart" | "sleep";
export const isAway = (x: unknown): x is Away => x === "restart" || x === "sleep";

/** What the coordinator keeps in the kernel (`outages`), so neither its own restart nor a takeover tells the owner again. */
export interface Outages {
  /** Device → when the owner was told. */
  told: Record<string, number>;
  /** Why a device said it would be quiet, and when. */
  away: Record<string, { kind: Away; at: number }>;
}

type Listed = Seen & { name: string };

/** The devices to tell the owner about now; changes `o`. `since`: when this coordinator began to listen without a break. */
export function checkOutages<D extends Listed>(o: Outages, devices: D[], at: { coordinator: string | null; upgrading?: string; since: number; now: number }): D[] {
  const known = new Set(devices.map((d) => d.id)), { now } = at;
  for (const kept of [o.told, o.away]) for (const id of Object.keys(kept)) if (!known.has(id)) delete kept[id];
  if (at.upgrading && known.has(at.upgrading) && now - (o.away[at.upgrading]?.at ?? 0) > LEAVING_MS) o.away[at.upgrading] = { kind: "restart", at: now };
  return devices.filter((d) => {
    if (d.lastSeen > (o.told[d.id] ?? Infinity)) delete o.told[d.id];
    if (d.lastSeen > (o.away[d.id]?.at ?? Infinity) + LEAVING_MS) delete o.away[d.id];
    const away = o.away[d.id];
    if (d.id === at.coordinator || o.told[d.id] !== undefined || !["ready", "canary", "cordoned"].includes(d.state) || away?.kind === "sleep") return false;
    if (now - Math.max(d.lastSeen, at.since) < (away ? RESTART_MS : ALERT_AFTER_MS)) return false;
    o.told[d.id] = now;
    return true;
  });
}

export const outageTitle = (devices: Listed[]): string => (devices.length === 1 ? `${devices[0].name} stopped reporting` : `${devices.length} devices stopped reporting`);
export function outageText(devices: Listed[], now: number): string {
  const one = devices.length === 1;
  return [...devices.map((d) => `${one ? "Last report: " : `${d.name}: last report `}${lastReportText(d.lastSeen, now)}.`), `Check that ${one ? "it is" : "they are"} on and that Cantrip is running there.`].join(" ");
}

/** When the coordinator began to listen. A PC that slept heard nobody, so it starts again from there. */
export class Listening {
  since: number;
  private last: number;
  constructor(now: number) {
    this.since = this.last = now;
  }
  tick(now: number): void {
    if (now - this.last > 3 * LISTEN_EVERY_MS || now < this.last) this.since = now;
    this.last = now;
  }
}
