// Rolling upgrades (design section 14 and 16, phase 5): which device is next, when it may restart, and
// what stops the rollout. Pure: the host says what it sees, this says what to do. Mirrors
// ClusterUpgrade.swift; both are checked against Tests/Fixtures/cluster/upgrade.json.
import type { ClusterKernel } from "./kernel";

/** The build an owner approved. `digest` covers the whole signed app. */
export interface UpgradeBuild {
  id: string;
  date: string;
  digest: string;
  platform: string;
}

export type UpgradeStep = "waiting" | "held" | "offline" | "separate" | "fetching" | "draining" | "installing" | "checking" | "soaking" | "reverting" | "done" | "failed";
const ACTIVE = new Set<UpgradeStep>(["fetching", "draining", "installing", "checking", "soaking", "reverting"]);

export interface UpgradeDevice {
  step: UpgradeStep;
  detail: string;
  since: number;
  /** The build it had, which it goes back to. */
  from: string;
  /** Its state before, put back afterwards: an owner's cordon stays. */
  prior: string;
  attempt: number;
  /** What it could do before; losing any of it is a failed check. */
  had: string[];
  /** Since when it is away, or misses something, during its trial period; 0 while all is well. */
  away: number;
}

export interface UpgradeFact {
  id: string;
  name: string;
  platform: string;
  coordinator: boolean;
  voter: boolean;
  online: boolean;
  build: string;
  date: string;
  state: string;
  holds: string[];
  idle: boolean;
  capabilities: string[];
  /** It ran its own check since it came back. */
  checked: boolean;
  /** "", fetched, waiting, restarting, reverted or failed. */
  phase: string;
  detail: string;
}

export interface UpgradeTiming {
  canarySoakMs: number;
  soakMs: number;
  returnMs: number;
  checkMs: number;
  fetchMs: number;
  awayMs: number;
}
export const UPGRADE_TIMING: UpgradeTiming = { canarySoakMs: 600_000, soakMs: 60_000, returnMs: 360_000, checkMs: 180_000, fetchMs: 1_800_000, awayMs: 30_000 };

export interface UpgradeAction {
  kind: "drain" | "cordon" | "trial" | "restore";
  device: string;
  state: string;
}

export interface ClusterUpgrade {
  id: string;
  build: UpgradeBuild;
  state: "running" | "paused" | "done" | "aborted";
  reason: string;
  startedAt: number;
  only?: string | null;
  devices: Record<string, UpgradeDevice>;
}

/** The signed setting that carries an owner's approval of a build. */
export const UPGRADE_KEY = "upgrade.build";

const byBytes = (a: string, b: string): number => Buffer.compare(Buffer.from(a), Buffer.from(b));

export function newUpgrade(id: string, build: UpgradeBuild, now: number, only?: string): ClusterUpgrade {
  return { id, build, state: "running", reason: "", startedAt: now, ...(only === undefined ? {} : { only }), devices: {} };
}
export const upgradeIsOpen = (u: ClusterUpgrade): boolean => u.state === "running" || u.state === "paused";
export const activeDevice = (u: ClusterUpgrade): string | undefined => Object.keys(u.devices).filter((id) => ACTIVE.has(u.devices[id].step)).sort(byBytes)[0];

/** Devices that don't vote, then voters, the coordinator last. */
export function upgradeOrder(facts: UpgradeFact[]): string[] {
  const rank = (f: UpgradeFact): number => (f.coordinator ? 2 : f.voter ? 1 : 0);
  return [...facts].sort((a, b) => rank(a) - rank(b) || byBytes(a.id, b.id)).map((f) => f.id);
}

/** Why restarting it now would leave fewer than a majority; null when it may. */
export function quorumRefusal(id: string, facts: UpgradeFact[]): string | null {
  const voters = facts.filter((f) => f.voter);
  if (voters.length <= 1 || !voters.some((f) => f.id === id)) return null;
  const left = voters.filter((f) => f.online && f.id !== id).length;
  const need = Math.floor(voters.length / 2) + 1;
  return left >= need ? null : `Restarting it now would leave ${left} of ${voters.length} voters, and ${need} are needed`;
}

export function pauseUpgrade(u: ClusterUpgrade): void {
  if (u.state === "running") [u.state, u.reason] = ["paused", "Paused by you"];
}
export function resumeUpgrade(u: ClusterUpgrade, now: number): void {
  if (u.state !== "paused") return;
  [u.state, u.reason] = ["running", ""];
  for (const [id, d] of Object.entries(u.devices)) if (d.step === "failed") u.devices[id] = fresh(now, d.attempt + 1);
}
/** Devices already upgraded keep the new build; one that is restarting finishes. */
export function abortUpgrade(u: ClusterUpgrade): void {
  if (upgradeIsOpen(u)) [u.state, u.reason] = ["aborted", "Stopped by you"];
}

const fresh = (now: number, attempt = 1): UpgradeDevice => ({ step: "waiting", detail: "", since: now, from: "", prior: "", attempt, had: [], away: 0 });

/** What a device should be doing for its upgrade: fetch, install, commit or revert; "" for nothing. */
export function upgradeOrderFor(u: ClusterUpgrade, id: string): string {
  switch (u.devices[id]?.step) {
    case "fetching":
    case "draining":
      return upgradeIsOpen(u) ? "fetch" : "";
    case "installing":
    case "checking":
    case "soaking":
      return "install";
    // One that failed by coming back too late still runs the new build.
    case "reverting":
    case "failed":
      return "revert";
    case "done":
      return "commit";
    default:
      return "";
  }
}

export function advanceUpgrade(u: ClusterUpgrade, facts: UpgradeFact[], now: number, t: UpgradeTiming = UPGRADE_TIMING): UpgradeAction[] {
  const actions: UpgradeAction[] = [];
  const known = new Map(facts.map((f) => [f.id, f]));
  for (const id of Object.keys(u.devices)) if (!known.has(id)) delete u.devices[id];

  const set = (id: string, step: UpgradeStep, detail = ""): void => {
    const d = u.devices[id];
    if (d.step !== step) [d.since, d.away] = [now, 0];
    [d.step, d.detail] = [step, detail];
  };
  const leave = (id: string, step: UpgradeStep, detail = ""): void => {
    actions.push({ kind: "restore", device: id, state: u.devices[id].prior });
    set(id, step, detail);
  };
  const pause = (f: UpgradeFact, why: string): void => {
    if (u.state === "running") [u.state, u.reason] = ["paused", `${f.name}: ${why}`];
  };
  const fail = (f: UpgradeFact, why: string): void => {
    leave(f.id, "failed", why);
    pause(f, why);
  };

  // The one in the middle, whatever the rollout's own state.
  const id = activeDevice(u);
  if (id !== undefined) {
    const f = known.get(id)!;
    const d = u.devices[id];
    const took = now - d.since;
    const held = f.holds.join(", ");
    const ended = f.phase === "reverted" || f.phase === "failed";
    if (d.step === "fetching" || d.step === "draining") {
      const refusal = quorumRefusal(id, facts);
      if (held) leave(id, "held", held);
      else if (u.state !== "running") leave(id, "waiting");
      else if (!f.online) leave(id, "offline");
      else if (f.phase === "failed") fail(f, f.detail);
      else if (d.step === "fetching") {
        if (f.phase === "fetched") {
          set(id, "draining");
          actions.push({ kind: f.coordinator ? "cordon" : "drain", device: id, state: "" });
        } else if (took > t.fetchMs) fail(f, "It couldn't fetch the build in time");
      } else if (refusal) set(id, "draining", refusal);
      else if (f.idle) set(id, "installing");
    } else if (d.step === "installing") {
      const refusal = quorumRefusal(id, facts);
      if (f.online && f.build === u.build.id) set(id, "checking");
      else if (ended) fail(f, f.detail);
      else if (f.online && f.phase !== "restarting") {
        // It waits for its own turns, so nothing here has a time limit yet.
        if (held) leave(id, "held", held);
        else if (u.state !== "running") leave(id, "waiting");
        else if (refusal) set(id, "draining", refusal);
        else {
          set(id, "installing", f.detail);
          d.since = now;
        }
      } else if (took > t.returnMs) fail(f, "It didn't come back after the restart");
    } else if (d.step === "checking" || d.step === "soaking") {
      if (ended) fail(f, f.detail);
      else {
        let wrong = "";
        if (f.online) {
          // A sign-in can blink after a restart, so what is missing has `checkMs` to come back.
          const lost = f.checked ? d.had.filter((c) => !f.capabilities.includes(c)) : [];
          const ready = f.checked && !lost.length;
          const missing = lost.length ? `It lost ${lost.join(", ")}` : "It didn't finish its own check";
          if (f.build !== u.build.id) wrong = `It runs ${f.build} again`;
          else if (d.step === "checking") {
            if (ready) {
              set(id, "soaking");
              actions.push({ kind: "trial", device: id, state: "" });
            } else if (took > t.checkMs) wrong = missing;
          } else if (ready) {
            d.away = 0;
            if (took >= (Object.values(u.devices).some((x) => x.step === "done") ? t.soakMs : t.canarySoakMs)) leave(id, "done");
          } else if (d.away === 0) d.away = now;
          else if (now - d.away > t.checkMs) wrong = missing;
        } else if (d.away === 0) d.away = now;
        else if (now - d.away > t.awayMs) wrong = "It went away during its trial period";
        if (wrong) {
          set(id, "reverting", wrong);
          pause(f, wrong);
        }
      }
    } else if (f.phase === "reverted" || (f.online && f.build !== "" && f.build === d.from)) fail(f, d.detail);
    else if (took > t.returnMs) fail(f, `${d.detail}, and it hasn't returned to ${d.from}`);
  }
  if (!upgradeIsOpen(u)) return actions;

  // Everyone else, as they are now.
  for (const f of facts) {
    if (u.only !== undefined && u.only !== f.id) continue;
    const d = (u.devices[f.id] ??= fresh(now));
    if (ACTIVE.has(d.step) || d.step === "failed" || d.step === "done") continue;
    if (f.platform !== u.build.platform) set(f.id, "separate", f.build === u.build.id ? "It already has this build" : f.platform === "linux" ? "Update its container image" : "Update Cantrip on it");
    else if (f.build === u.build.id) set(f.id, "done");
    else if (!f.online) set(f.id, "offline");
    else if (f.date !== "" && f.date >= u.build.date) set(f.id, "separate", "It already has a newer build");
    else if (f.holds.length) set(f.id, "held", f.holds.join(", "));
    else set(f.id, "waiting", d.step === "waiting" ? d.detail : "");
  }
  if (u.state !== "running" || activeDevice(u) !== undefined) return actions;
  const others = facts.some((f) => !f.coordinator && u.devices[f.id] && u.devices[f.id].step !== "separate");
  const proven = facts.some((f) => !f.coordinator && u.devices[f.id]?.step === "done");
  for (const next of upgradeOrder(facts)) {
    if (u.devices[next]?.step !== "waiting") continue;
    const f = known.get(next)!;
    const refusal = quorumRefusal(next, facts);
    if (refusal) {
      set(next, "waiting", refusal);
      continue;
    }
    // The coordinator never tries a build first while another device could.
    if (f.coordinator && others && !proven) {
      set(next, "waiting", "Waits until another device runs it");
      continue;
    }
    set(next, "fetching");
    Object.assign(u.devices[next], { from: f.build, prior: f.state === "ready" || f.state === "canary" ? "ready" : "cordoned", had: f.capabilities });
    break;
  }
  const steps = Object.values(u.devices).map((d) => d.step);
  if (steps.length && steps.every((s) => s === "done" || s === "separate")) u.state = "done";
  return actions;
}

// ---- the kernel's row ----

type Row = Record<string, unknown>;

export function loadUpgrade(k: ClusterKernel): ClusterUpgrade | null {
  const row = k.db.prepare("SELECT value FROM meta WHERE key = 'upgrade'").get() as Row | undefined;
  try {
    return row ? (JSON.parse(String(row.value)) as ClusterUpgrade) : null;
  } catch {
    return null;
  }
}
