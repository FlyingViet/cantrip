import { mkdtempSync, rmSync } from "node:fs";
import path from "node:path";
import { afterAll, afterEach, describe, expect, it, vi } from "vitest";
import { BackendHealthMonitor, runCommand, type BackendProbe, type CommandResult, type RunOptions } from "../src/main/backendHealth";
import type { CommandSpec } from "../src/main/backends";
import { BackendUpdater, SKIP_RETRY_MS, UPDATE_TIMEOUT_MS, type UpdaterOptions } from "../src/main/backendUpdates";
import { backendLines, backendTime, backendUpdateLine, parseBackendsAction } from "../src/shared/backendHealth";
import type { BackendHealth, BackendId, BackendUpdate } from "../src/shared/types";

// Scratch files live in the project (removed afterwards), not the system temp folder.
const scratch = mkdtempSync(path.join(__dirname, ".scratch-updates-"));
afterAll(() => rmSync(scratch, { recursive: true, force: true }));

/** Local times, so the 9 AM to 9 PM window reads the same in any time zone. */
const MORNING = new Date(2026, 10, 2, 10, 0).getTime();
const NIGHT = new Date(2026, 10, 2, 22, 0).getTime();
const HOUR = 3_600_000;
const CLI: CommandSpec = { executable: "C:\\Tools\\cli.exe", prefixArgs: [], path: "C:\\Tools\\cli.exe" };
const signedIn: BackendProbe = { installed: true, path: CLI.path, version: "2.2.0", signedIn: true, account: "person@example.com" };
const signedOut: BackendProbe = { installed: true, path: CLI.path, version: "2.2.0", signedIn: false, problem: "Claude Code isn't signed in." };

let stores = 0;
const updaters: BackendUpdater[] = [];
afterEach(() => {
  for (const updater of updaters.splice(0)) updater.stop();
});

function storePath(): string {
  stores += 1;
  return path.join(scratch, `backend-updates-${stores}.json`);
}

function result(patch: Partial<CommandResult>): CommandResult {
  return { stdout: "", stderr: "", code: 0, timedOut: false, ...patch };
}

/** A CLI whose `--version` answers each of `versions` in turn ("" fails) and whose `update` answers `update`. */
function cli(versions: string[], update: Partial<CommandResult> = {}) {
  const calls: { args: string[]; timeoutMs: number; options?: RunOptions }[] = [];
  let asked = 0;
  const run: UpdaterOptions["run"] = async (_spec, args, timeoutMs, options) => {
    calls.push({ args, timeoutMs, options });
    if (args[0] !== "--version") return result(update);
    const version = versions[Math.min(asked++, versions.length - 1)];
    return version ? result({ stdout: `${version} (Claude Code)\n` }) : result({ code: 1, stderr: "Cannot find module" });
  };
  return { run, calls, updates: () => calls.filter((call) => call.args[0] === "update").length };
}

function updater(run: UpdaterOptions["run"], extra: Partial<UpdaterOptions> = {}) {
  const alerts: string[] = [];
  const logs: string[] = [];
  const clock = { now: MORNING };
  const probe = vi.fn(async (_id: BackendId): Promise<BackendProbe | undefined> => signedIn);
  const created = new BackendUpdater({
    storePath: storePath(),
    resolve: async () => CLI,
    run,
    probe,
    installed: () => true,
    signedIn: () => true,
    busy: () => null,
    notify: (title, body) => alerts.push(`${title} | ${body}`),
    log: (line) => logs.push(line),
    now: () => clock.now,
    recheckDelayMs: 1,
    ...extra,
  });
  updaters.push(created);
  const status = (id: BackendId = "claude") => created.status(id, true);
  const settled = (id: BackendId = "claude") => vi.waitFor(() => expect(status(id).state).toBe("idle"));
  return { updater: created, alerts, logs, clock, probe, status, settled };
}

const iso = (time: number) => new Date(time).toISOString();

describe("keeping a CLI up to date", () => {
  it("says it's up to date when the version doesn't change, running `update` with no shell or stdin", async () => {
    const fake = cli(["2.1.0", "2.1.0"]);
    const { updater: updates, status, settled, probe, logs, alerts } = updater(fake.run);
    expect(updates.request("claude")).toBe("Updating Claude Code…");
    expect(status()).toEqual({ state: "updating", message: "Updating…", auto: true, canUpdate: false });
    expect(updates.request("claude")).toBe("Claude Code is updating now.");
    await settled();
    expect(status()).toEqual({
      state: "idle",
      message: "Up to date at 2.1.0",
      at: iso(MORNING),
      outcome: "upToDate",
      auto: true,
      canUpdate: true,
    });
    expect(fake.calls.map((call) => call.args.join(" "))).toEqual(["--version", "update", "--version"]);
    expect(fake.calls[1]).toEqual({ args: ["update"], timeoutMs: UPDATE_TIMEOUT_MS, options: { closeStdin: true } });
    expect(UPDATE_TIMEOUT_MS).toBe(15 * 60_000);
    expect(probe).not.toHaveBeenCalled();
    expect(alerts).toEqual([]);
    expect(logs).toEqual([
      "backend-update: claude: running `claude update` (2.1.0, asked for)",
      "backend-update: claude: up to date at 2.1.0",
    ]);
  });

  it("checks a new version the way Settings › Backends does and says what changed", async () => {
    const fake = cli(["2.1.0", "2.2.0"]);
    const { updater: updates, status, settled, probe, alerts, logs } = updater(fake.run);
    updates.request("claude");
    await settled();
    expect(probe).toHaveBeenCalledWith("claude");
    expect(status()).toMatchObject({ outcome: "updated", message: "Updated 2.1.0 → 2.2.0", at: iso(MORNING) });
    expect(alerts).toEqual([]);
    expect(logs.at(-1)).toBe("backend-update: claude: updated 2.1.0 -> 2.2.0; its check passed");
  });

  it("fails a new version that signs the CLI out, alerts and leaves it off the schedule for a day", async () => {
    const fake = cli(["2.1.0", "2.2.0", "2.2.0"]);
    const store = storePath();
    const onlyClaude = { storePath: store, installed: (id: BackendId) => id === "claude" };
    const { updater: updates, status, settled, probe, alerts, clock } = updater(fake.run, onlyClaude);
    probe.mockResolvedValue(signedOut);
    updates.request("claude");
    await settled();
    const message = "2.2.0 failed its check: it's signed out. Try Update now or reinstall Claude Code.";
    expect(status()).toMatchObject({ outcome: "failed", message });
    // Checked once more before it counts.
    expect(probe).toHaveBeenCalledTimes(2);
    expect(alerts).toEqual([`Claude Code 2.2.0 failed its check | ${message}`]);
    expect(backendUpdateLine(status(), MORNING)).toEqual({
      key: "update",
      text: `Last update: ${message} (${backendTime(iso(MORNING), MORNING)})`,
      tone: "warning",
    });

    clock.now = MORNING + 7 * HOUR;
    updates.tick();
    expect(status().state).toBe("idle");
    // A restart remembers the result and the day's wait.
    const restarted = updater(fake.run, onlyClaude);
    restarted.clock.now = MORNING + 8 * HOUR;
    expect(restarted.status()).toMatchObject({ outcome: "failed", message });
    restarted.updater.tick();
    expect(restarted.status().state).toBe("idle");
    restarted.clock.now = MORNING + SKIP_RETRY_MS + HOUR;
    restarted.updater.tick();
    expect(restarted.status().state).toBe("updating");
    await restarted.settled();
    expect(fake.updates()).toBe(2);
    expect(restarted.status()).toMatchObject({ outcome: "upToDate", message: "Up to date at 2.2.0" });
  });

  it("fails a new version that doesn't answer --version", async () => {
    const fake = cli(["2.1.0", ""], { stdout: "Updated.\n" });
    const { updater: updates, status, settled, probe, alerts } = updater(fake.run);
    updates.request("claude");
    await settled();
    const message = "The new version failed its check: it didn't answer --version after updating (Updated.). Try Update now or reinstall Claude Code.";
    expect(status()).toMatchObject({ outcome: "failed", message });
    expect(probe).not.toHaveBeenCalled();
    expect(alerts).toEqual([`Claude Code failed its check | ${message}`]);
  });

  it("says the update didn't finish when the command fails and the version stays", async () => {
    const fake = cli(["2.1.0", "2.1.0"], { code: 1, stderr: "\nnpm ERR! network timeout\nnpm ERR! more\n" });
    const { updater: updates, status, settled, alerts, logs } = updater(fake.run);
    updates.request("claude");
    await settled();
    expect(status()).toMatchObject({ outcome: "failed", message: "The update didn't finish: npm ERR! network timeout" });
    expect(backendUpdateLine(status())?.tone).toBe("warning");
    expect(alerts).toEqual([]);
    expect(logs.at(-1)).toBe("backend-update: claude: update failed at 2.1.0: npm ERR! network timeout");
  });

  it("updates each installed CLI every 6 hours between 9 AM and 9 PM", async () => {
    const fake = cli(["1.0.0"]);
    const { updater: updates, status, settled, clock } = updater(fake.run, { installed: (id) => id === "claude" });
    clock.now = NIGHT;
    updates.tick();
    expect(status()).toEqual({ state: "waiting", message: "Next update check once it's between 9 AM and 9 PM", auto: true, canUpdate: true });
    expect(status("codex").state).toBe("idle");
    expect(fake.updates()).toBe(0);

    clock.now = new Date(2026, 10, 3, 9, 30).getTime();
    updates.tick();
    expect(status().state).toBe("updating");
    await settled();
    expect(fake.updates()).toBe(1);
    expect(status()).toMatchObject({ outcome: "upToDate", at: iso(clock.now) });
    clock.now += 5 * HOUR;
    updates.tick();
    expect(status().state).toBe("idle");
    clock.now += HOUR;
    updates.tick();
    expect(status().state).toBe("updating");
    await settled();
    expect(fake.updates()).toBe(2);
  });

  it("runs Update now at any hour", async () => {
    const fake = cli(["1.0.0"]);
    const { updater: updates, settled, clock } = updater(fake.run);
    clock.now = NIGHT;
    expect(updates.request("claude")).toBe("Updating Claude Code…");
    await settled();
    expect(fake.updates()).toBe(1);
    // Scheduled ones still wait for the morning.
    updates.tick();
    expect(updates.status("codex", true).state).toBe("waiting");
  });

  it("waits for the backend's run to finish, and updates one CLI at a time", async () => {
    let busy: string | null = "a Codex run";
    let finish: (value: CommandResult) => void = () => undefined;
    const fake = cli(["1.0.0"]);
    const run: UpdaterOptions["run"] = (spec, args, timeoutMs, options) =>
      args[0] === "update" && fake.updates() === 0
        ? (fake.calls.push({ args, timeoutMs, options }), new Promise((resolve) => (finish = resolve)))
        : fake.run(spec, args, timeoutMs, options);
    const { updater: updates, status, settled, logs } = updater(run, { busy: (id) => (id === "codex" ? busy : null) });
    expect(updates.request("codex")).toBe("Codex updates once a Codex run finishes.");
    expect(status("codex")).toEqual({ state: "waiting", message: "Updates once a Codex run finishes", auto: true, canUpdate: true });
    expect(logs).toEqual(["backend-update: codex: waiting until a Codex run finishes"]);

    expect(updates.request("claude")).toBe("Updating Claude Code…");
    busy = null;
    updates.tick(false);
    expect(status("codex").message).toBe("Updates once Claude Code's update finishes");
    await vi.waitFor(() => expect(fake.updates()).toBe(1));
    finish(result({}));
    await settled("claude");
    await settled("codex");
    expect(fake.updates()).toBe(2);
    expect(status("codex").outcome).toBe("upToDate");
  });

  it("stops scheduled updates while Keep the CLIs up to date is off, but not Update now", async () => {
    const fake = cli(["1.0.0"]);
    const store = storePath();
    const { updater: updates, status, settled, clock } = updater(fake.run, { storePath: store });
    clock.now = NIGHT;
    updates.tick();
    expect(status().state).toBe("waiting");
    updates.setAutoUpdate(false);
    expect(status()).toEqual({ state: "idle", auto: false, canUpdate: true });
    expect(backendUpdateLine(status())).toEqual({ key: "update", text: "Automatic updates are off" });
    clock.now = MORNING;
    updates.tick();
    expect(status().state).toBe("idle");
    expect(fake.calls).toEqual([]);
    expect(updater(fake.run, { storePath: store }).updater.autoUpdate).toBe(false);

    updates.request("claude");
    await settled();
    expect(fake.updates()).toBe(1);
    expect(status()).toMatchObject({ auto: false, outcome: "upToDate" });
  });

  it("gives the update command no stdin, so a question it asks gets no answer instead of a wait", async () => {
    const node = { executable: process.execPath, prefixArgs: [] };
    const asks = "process.stdin.on('end', () => console.log('no answer')); process.stdin.resume()";
    expect(await runCommand(node, ["-e", asks], 10_000, { closeStdin: true })).toMatchObject({ stdout: "no answer\n", code: 0, timedOut: false });
    expect((await runCommand(node, ["-e", asks], 300)).timedOut).toBe(true);
  });

  it("doesn't update a CLI that isn't installed", () => {
    const fake = cli(["1.0.0"]);
    const { updater: updates } = updater(fake.run, { installed: () => false });
    updates.tick();
    expect(updates.request("agy")).toBe("Antigravity isn't installed on this PC.");
    expect(fake.calls).toEqual([]);
  });
});

describe("Settings › Backends' update line and Update now", () => {
  const update = (patch: Partial<BackendUpdate>): BackendUpdate => ({ state: "idle", auto: true, canUpdate: true, ...patch });
  const at = "2026-11-01T19:50:00Z";
  const now = Date.parse("2026-11-01T20:00:00Z");

  it("says what the last update did, what it waits for, or that automatic updates are off", () => {
    const time = backendTime(at, now);
    expect(backendUpdateLine(update({ state: "updating", message: "Updating…", canUpdate: false }), now)?.text).toBe("Updating the CLI now…");
    expect(backendUpdateLine(update({ state: "waiting", message: "Updates once a Codex run finishes" }), now)?.text).toBe(
      "Updates once a Codex run finishes",
    );
    expect(backendUpdateLine(update({ message: "Updated 2.1.322 → 2.1.332", at, outcome: "updated" }), now)).toEqual({
      key: "update",
      text: `Last update: Updated 2.1.322 → 2.1.332 (${time})`,
    });
    expect(backendUpdateLine(update({ message: "Up to date at 0.172.0", outcome: "upToDate" }), now)?.text).toBe(
      "Last update: Up to date at 0.172.0",
    );
    expect(backendUpdateLine(update({ message: "0.2.0 failed its check", at, outcome: "rolledBack" }), now)?.tone).toBe("warning");
    expect(backendUpdateLine(update({ auto: false }), now)?.text).toBe("Automatic updates are off");
    expect(backendUpdateLine(update({}), now)).toBeNull();
    expect(backendUpdateLine(undefined, now)).toBeNull();
  });

  it("puts the update line last, after the problem line", () => {
    const backend: BackendHealth = {
      id: "agy", name: "Antigravity", state: "unknown", summary: "Couldn't check the sign-in", quota: [], checking: false,
      unavailable: false, problem: "Antigravity didn't answer within 45 s.", signIn: { mode: "terminal", command: "agy", hint: "" },
      update: update({ state: "updating", canUpdate: false }),
    };
    expect(backendLines(backend, "on this PC", now).map((line) => line.key).slice(-2)).toEqual(["problem", "update"]);
  });

  it("accepts Update now for a known backend only", () => {
    expect(parseBackendsAction({ action: "update", id: "claude" })).toEqual({ action: "update", id: "claude" });
    expect(parseBackendsAction({ id: "agy", action: "update" })).toEqual({ action: "update", id: "agy" });
    expect(parseBackendsAction({ action: "update" })).toBeNull();
    expect(parseBackendsAction({ action: "update", id: "antigravity" })).toBeNull();
    expect(parseBackendsAction({ action: "update", id: "codex", version: "1.0.0" })).toBeNull();
  });

  it("shows each row's update and runs Update now through the backend monitor", async () => {
    const fake = cli(["2.1.0", "2.2.0"]);
    let health: BackendHealthMonitor | null = null;
    const { updater: updates } = updater(fake.run, {
      probe: async (id) => health?.checkNow(id),
      installed: (id) => health?.lastProbe(id)?.installed === true,
      signedIn: (id) => health?.lastProbe(id)?.signedIn,
      onChange: () => health?.refresh(),
    });
    let probes = 0;
    health = new BackendHealthMonitor({
      storePath: storePath(),
      probe: async () => (probes++ ? signedIn : { ...signedIn, version: "2.1.0" }),
      resolve: async () => CLI,
      notify: () => undefined,
      now: () => MORNING,
      confirmDelayMs: 1,
      updates,
    });
    const monitor = health;
    const row = () => monitor.snapshot().backends.find((backend) => backend.id === "claude")!;
    expect(row().update).toEqual({ state: "idle", auto: true, canUpdate: false });
    await monitor.check(["claude"]);
    expect(row().update?.canUpdate).toBe(true);
    expect(monitor.snapshot()).toMatchObject({ autoUpdate: true, updateInterval: 6 * 3_600 });

    const reply = await monitor.perform({ action: "update", id: "claude" });
    expect(reply.message).toBe("Updating Claude Code…");
    expect(reply.backends.find((backend) => backend.id === "claude")?.update?.state).toBe("updating");
    await vi.waitFor(() => expect(row().update?.state).toBe("idle"));
    expect(row()).toMatchObject({ version: "2.2.0", update: { outcome: "updated", message: "Updated 2.1.0 → 2.2.0" } });
    monitor.stop();
  });
});
