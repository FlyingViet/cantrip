// Placement reads the registry (design section 7.2). Pure and deterministic so the
// randomised placement property (section 16, phase 1 item 4) runs identically on
// both hosts.
import { isForbiddenForTier, type DeviceTier, type Role } from "./protocol";

export type DeviceState = "joining" | "canary" | "ready" | "cordoned" | "draining" | "drained" | "offline" | "removed";

export interface PlacementDevice {
  id: string;
  tier: DeviceTier;
  state: DeviceState;
  roles: Role[];
  capabilities: string[];
  /** backend name -> sign-in state from the probe */
  signins: Record<string, "verified" | "signed-out" | "expired" | "unknown">;
  freeRamGB: number;
  totalRamGB: number;
  slotsFree: number;
  slotsTotal: number;
}

export interface WorkUnit {
  kind: "session" | "job" | "service";
  requires: string[];
  /** Sessions name their backend; placement requires a verified sign-in for it. */
  backend?: string;
  minFreeRamGB?: number;
  /** Devices that already have its project: worth a tenth of the scale, so a much freer device still wins. */
  near?: string[];
}

export type Placement = { deviceId: string } | { deviceId: null; reason: string };

/** Capabilities that mark work as private, signing or simulator work. */
export function isRestrictedRequirement(capability: string): boolean {
  return (
    capability.startsWith("private:") ||
    capability.startsWith("backend:") ||
    ["signing", "notarization", "testflight", "simulator", "xcode", "gui-session"].includes(capability)
  );
}

export function eligible(device: PlacementDevice, work: WorkUnit, exclusiveHeld: Set<string>): string | null {
  if (device.state !== "ready") return `state ${device.state}`;
  if (exclusiveHeld.has(device.id)) return "exclusive lease held";
  const role: Role = work.kind === "session" ? "runner" : work.kind === "service" ? "service" : "executor";
  if (!device.roles.includes(role)) return `no ${role} role`;
  if (work.kind === "session" && device.tier === "linux-member") return "Linux members take no AI sessions";
  for (const need of work.requires) {
    if (isForbiddenForTier(device.tier, need)) return `${need} never runs on a Linux member`;
    if (!device.capabilities.includes(need)) return `missing ${need}`;
  }
  if (work.kind === "session") {
    if (!work.backend) return "session names no backend";
    if (device.signins[work.backend] !== "verified") return `${work.backend} sign-in not verified on this device`;
  }
  if ((work.minFreeRamGB ?? 0) > device.freeRamGB) return "not enough free memory";
  // A service waits for callers; it takes no build or session slot.
  if (work.kind !== "service" && device.slotsFree <= 0) return "no free slot";
  return null;
}

function score(d: PlacementDevice, work: WorkUnit): number {
  const ram = d.totalRamGB > 0 ? d.freeRamGB / d.totalRamGB : 0;
  const slots = d.slotsTotal > 0 ? d.slotsFree / d.slotsTotal : 0;
  return Math.round((ram * 0.5 + slots * 0.5) * 1_000_000) + (work.near?.includes(d.id) ? 100_000 : 0);
}

export function place(devices: PlacementDevice[], work: WorkUnit, exclusiveHeld: Set<string> = new Set()): Placement {
  const candidates = devices.filter((d) => eligible(d, work, exclusiveHeld) === null);
  if (candidates.length === 0) return { deviceId: null, reason: "no eligible device" };
  candidates.sort((a, b) => score(b, work) - score(a, work) || (a.id < b.id ? -1 : a.id > b.id ? 1 : 0));
  return { deviceId: candidates[0].id };
}

/** mulberry32: a tiny seeded PRNG with an identical Swift port, for cross-host fixtures. */
export function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const CAPS = ["swift-macos", "xcode", "simulator", "signing", "notarization", "testflight", "private:mail", "private:messages", "linux", "docker", "gpu-metal", "windows", "node"];
const BACKENDS = ["claude", "copilot", "codex", "antigravity"];
const STATES: DeviceState[] = ["ready", "ready", "ready", "cordoned", "draining", "offline", "canary"];

function pick<T>(rand: () => number, list: T[]): T {
  return list[Math.floor(rand() * list.length)];
}

function subset<T>(rand: () => number, list: T[], p: number): T[] {
  return list.filter(() => rand() < p);
}

/** One random scenario. Linux members deliberately claim forbidden capabilities and sign-ins. */
export function randomScenario(rand: () => number): { devices: PlacementDevice[]; work: WorkUnit } {
  const count = 1 + Math.floor(rand() * 6);
  const devices: PlacementDevice[] = [];
  for (let i = 0; i < count; i++) {
    const tier: DeviceTier = rand() < 0.3 ? "linux-member" : "member";
    const signins: PlacementDevice["signins"] = {};
    for (const b of BACKENDS) signins[b] = pick(rand, ["verified", "signed-out", "expired", "unknown"] as const);
    const totalRamGB = pick(rand, [8, 16, 32, 48]);
    const slotsTotal = 1 + Math.floor(rand() * 4);
    devices.push({
      id: `d${i}`,
      tier,
      state: pick(rand, STATES),
      roles: tier === "linux-member" ? ["executor", "runner"] as Role[] : subset(rand, ["runner", "executor", "coordinator"] as Role[], 0.8),
      capabilities: subset(rand, CAPS, 0.5),
      signins,
      freeRamGB: Math.floor(rand() * totalRamGB),
      totalRamGB,
      slotsFree: Math.floor(rand() * (slotsTotal + 1)),
      slotsTotal,
    });
  }
  const kind = rand() < 0.5 ? "session" : "job";
  const work: WorkUnit = {
    kind,
    requires: subset(rand, CAPS, 0.08),
    backend: kind === "session" ? pick(rand, BACKENDS) : undefined,
    minFreeRamGB: Math.floor(rand() * 8),
  };
  return { devices, work };
}
