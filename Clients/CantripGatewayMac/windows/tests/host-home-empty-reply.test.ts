import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { HostBackendRuntime } from "../src/main/host/backends";
import type { HostHomeEngine } from "../src/main/host/homeEngine";
import { WindowsHostServer } from "../src/main/host/server";

type BackendEvents = Parameters<Parameters<HostBackendRuntime["run"]>[1]>[0][];
interface SavedRun { id: string; status: string; summary: string }

const cleanups: Array<() => Promise<void> | void> = [];
afterEach(async () => {
  while (cleanups.length) await cleanups.pop()!();
});

/** The real host's Home, on a backend that answers every run with `events`. */
function homeWith(events: BackendEvents): HostHomeEngine {
  const dir = mkdtempSync(join(tmpdir(), "cantrip-empty-reply-"));
  cleanups.push(() => rmSync(dir, { recursive: true, force: true }));
  const backendRuntime: HostBackendRuntime = {
    run(_request, onEvent) {
      queueMicrotask(() => events.forEach(onEvent));
      return { cancel() {} };
    },
  };
  const box = {
    isEncryptionAvailable: () => true,
    encryptString: (text: string) => Buffer.from(text, "utf8"),
    decryptString: (data: Buffer) => data.toString("utf8"),
  };
  const host = new WindowsHostServer({ dataDir: dir, secretBox: box, backendRuntime, loopbackPortOverride: 0 });
  cleanups.push(() => host.stop());
  return host.home;
}

/** Runs a task to its end: its entry in the run history and the task's own, as clients read them. */
async function run(events: BackendEvents) {
  const home = homeWith(events);
  const created = home.createTask({ title: "Sample report", prompt: "Write the sample report.", schedule: { kind: "interval", intervalMinutes: 30 } });
  const id = (created.body.task as { id: string }).id;
  expect(home.runTaskNow(id).status).toBe(202);
  await new Promise((resolve) => setImmediate(resolve));
  const history = (home.backgroundSnapshot().runs as Array<{ status: string; output: string; activity: string }>)[0]!;
  const task = (home.tasksSnapshot().tasks as Array<{ id: string; state: string; runs: SavedRun[] }>).find((t) => t.id === id)!;
  expect(task.runs[0]!.status).toBe(history.status);
  return { history, task };
}

describe("a background Home run that ends without a reply", () => {
  it.each([
    ["nothing at all", []],
    ["only whitespace", [{ type: "textDelta", text: " \n\n" }]],
  ] as Array<[string, BackendEvents]>)("is failed, never succeeded: %s", async (_name, said) => {
    const { history, task } = await run([{ type: "status", text: "Reading files" }, ...said, { type: "done" }]);
    expect(history).toMatchObject({ status: "failed", activity: "The run ended with no reply.", output: "The run ended with no reply." });
    expect(task.state).toBe("failed");
    expect(task.runs[0]!.summary).toBe("The run ended with no reply.");
  });

  it("a reply is still a success, and a failure keeps its own reason", async () => {
    const replied = await run([{ type: "textDelta", text: "3 items checked." }, { type: "done" }]);
    expect(replied.history.status).toBe("succeeded");
    expect(replied.task.runs[0]!.summary).toBe("3 items checked.");
    const failed = await run([{ type: "failure", message: "The model stopped." }]);
    expect(failed.history.status).toBe("failed");
    expect(failed.task.runs[0]!.summary).toBe("The model stopped.");
  });
});
