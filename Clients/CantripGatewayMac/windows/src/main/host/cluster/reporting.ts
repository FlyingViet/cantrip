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
