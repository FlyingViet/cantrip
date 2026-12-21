// One-time migration of today's configuration (design section 19.6). It runs when
// the second device is approved; `cantrip cluster migrate --dry-run` prints the plan.
// workers.json stays the source for attached workers; gate offload is copied as-is
// and never turned on: absent or false stays off.
import { hashHex } from "./crypto";

export interface MigratedGateOffload {
  enabled: boolean;
  protectedProcesses?: string[];
  exclusiveLeases?: string[];
  maxProbeSeconds?: number;
}

export interface RegistryEntry {
  id: string;
  name: string;
  kind: "attached-worker";
  state: "ready" | "cordoned";
  declaredCapabilities: string[];
  os: string;
  arch: string;
  maxSlots: number;
  deviceSettings: {
    neverInterruptProcesses?: string[];
    diskPaths?: string[];
    minFreeRAMGB?: number;
    minFreeDiskGB?: number;
    gateOffload: MigratedGateOffload;
  };
  /** The SSH alias and routes stay with the device that uses them; not copied to the registry. */
  transport: string;
}

export interface MigrationPlan {
  sourceFingerprint: string | null;
  entries: RegistryEntry[];
  steps: string[];
}

type RawWorker = Record<string, unknown>;

function strings(v: unknown): string[] | undefined {
  return Array.isArray(v) ? v.map(String) : undefined;
}

function num(v: unknown): number | undefined {
  return typeof v === "number" && Number.isFinite(v) ? v : undefined;
}

export function migrateGateOffload(raw: unknown): MigratedGateOffload {
  if (!raw || typeof raw !== "object") return { enabled: false };
  const g = raw as Record<string, unknown>;
  const out: MigratedGateOffload = { enabled: g.enabled === true };
  const pp = strings(g.protectedProcesses);
  const el = strings(g.exclusiveLeases);
  const mp = num(g.maxProbeSeconds);
  if (pp) out.protectedProcesses = pp;
  if (el) out.exclusiveLeases = el;
  if (mp !== undefined) out.maxProbeSeconds = mp;
  return out;
}

export function migrateWorkers(workersJSON: string | null): MigrationPlan {
  if (!workersJSON) return { sourceFingerprint: null, entries: [], steps: [] };
  const parsed = JSON.parse(workersJSON) as { workers?: RawWorker[] };
  const entries: RegistryEntry[] = [];
  const steps: string[] = [];
  for (const w of parsed.workers ?? []) {
    const id = String(w.id ?? "");
    if (!id) continue;
    const settings: RegistryEntry["deviceSettings"] = { gateOffload: migrateGateOffload(w.gateOffload) };
    const nip = strings(w.neverInterruptProcesses);
    const dp = strings(w.diskPaths);
    const ram = num(w.minFreeRAMGB);
    const disk = num(w.minFreeDiskGB);
    if (nip) settings.neverInterruptProcesses = nip;
    if (dp) settings.diskPaths = dp;
    if (ram !== undefined) settings.minFreeRAMGB = ram;
    if (disk !== undefined) settings.minFreeDiskGB = disk;
    const entry: RegistryEntry = {
      id,
      name: typeof w.label === "string" && w.label ? w.label : id,
      kind: "attached-worker",
      state: w.enabled === false ? "cordoned" : "ready",
      declaredCapabilities: (strings(w.capabilities) ?? []).slice().sort(),
      os: String(w.os ?? "macos"),
      arch: String(w.arch ?? ""),
      maxSlots: Math.min(Math.max(Number(w.maxSlots ?? 1), 1), 16),
      deviceSettings: settings,
      transport: String(w.transport ?? "ssh"),
    };
    entries.push(entry);
    steps.push(`${entry.name}: registry entry (${entry.state}), ${entry.declaredCapabilities.length} declared capabilities, gate offload ${settings.gateOffload.enabled ? "on" : "off"} (unchanged)`);
  }
  steps.push("workers.json is kept and still read for workers without Cantrip.");
  return { sourceFingerprint: hashHex(workersJSON), entries, steps };
}
