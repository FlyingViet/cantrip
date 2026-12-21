import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import type { HostBackendRuntime } from "../src/main/host/backends";
import { HostBackendMonitor } from "../src/main/host/cliDiscovery";
import { HostConfigStore } from "../src/main/host/hostConfig";
import { AgentPolicyStore, CantripHookEngine } from "../src/main/host/policyAndHooks";
import { childChecksDetail, type HostChildResult, HostSessionManager } from "../src/main/host/sessionManager";

// Checks running on the Windows host (parity with the Mac's TabChecksState): a child's pre-merge gate marks the child
// and the parent it holds as busy while it runs, clears when it ends, and a retry shows its running state instead of
// the failure it replaces.
describe("Windows host: checks running for child-tab merges", () => {
  it("starts, fails, retries without the old failure, and finishes", async () => {
    const dir = mkdtempSync(join(tmpdir(), "cantrip-checks-"));
    try {
      const configStore = new HostConfigStore(join(dir, "config.json"), {
        isEncryptionAvailable: () => true,
        encryptString: (text: string) => Buffer.from(text, "utf8"),
        decryptString: (data: Buffer) => data.toString("utf8"),
      });
      const runtime = { detectBackends: () => [], startRun: () => ({ cancel() {} }) } as unknown as HostBackendRuntime;
      const manager = new HostSessionManager(dir, configStore, new AgentPolicyStore(dir), new CantripHookEngine(dir), runtime,
        new HostBackendMonitor(dir));
      const parent = manager.createTab({ title: "Cantrip", workdir: dir });
      const child = manager.createTab({ title: "Collapse reasoning step", workdir: dir });
      child.parentID = parent.id;
      child.worktreeInfo = { worktreePath: dir, branch: "cantrip/child/x", baseBranch: "main", baseCommit: "abc", repoName: "repo" } as never;
      parent.upsertChildResult({
        id: child.id, parentID: parent.id, title: child.title, prompt: "Work", parentTitle: "Cantrip", state: "merging",
        statusLine: "Checking pre-merge gate…", summary: "", replies: [], files: [], added: 0, removed: 0, actions: ["open"],
      } as HostChildResult);

      // The gate waits until the test settles it.
      let settle: (passed: boolean) => void = () => {};
      let mergedCount = 0;
      (manager as unknown as { worktrees: unknown }).worktrees = {
        runPreMergeGate: () => new Promise((resolve) => {
          settle = (passed) => resolve(passed ? { passed: true, label: "make check" } : { passed: false, label: "make check", diagnostic: "test_one failed" });
        }),
        mergeChild: async () => { mergedCount++; return { status: "merged", mergeCommit: "def1234" }; },
      };
      const running = childChecksDetail();
      const card = () => parent.getChildResult(child.id)!;
      const tick = () => new Promise((resolve) => setTimeout(resolve, 0));

      // START: both tabs report checks running; the parent names the child.
      const first = manager.handleChildAction(parent.id, child.id, "merge");
      await tick();
      expect(child.summary()).toMatchObject({ checksRunning: true, checksDetail: running });
      expect(parent.summary()).toMatchObject({ checksRunning: true, checksDetail: `Child tab “Collapse reasoning step” · ${running}` });
      expect(card()).toMatchObject({ state: "merging", statusLine: running });

      // FAIL: the running state clears and the failure shows.
      settle(false);
      await first;
      expect(child.summary().checksRunning).toBeUndefined();
      expect(parent.summary().checksRunning).toBeUndefined();
      expect(card()).toMatchObject({ state: "held", statusLine: "Held by pre-merge gate (make check)", lastGateDiagnostic: "test_one failed" });

      // RETRY: the old failure gives way to the running state at once.
      const retry = manager.handleChildAction(parent.id, child.id, "retry");
      await tick();
      expect(card()).toMatchObject({ state: "merging", statusLine: running, actions: ["open"] });
      expect(card().note).toBeUndefined();
      expect(child.summary()).toMatchObject({ checksRunning: true });

      // FINISH: it passes and merges; nothing runs for either tab.
      settle(true);
      await retry;
      expect(mergedCount).toBe(1);
      expect(card()).toMatchObject({ state: "merged", statusLine: "Merged (def1234)" });
      expect(parent.summary().checksRunning).toBeUndefined();
      expect(child.checksDetail).toBeUndefined();
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
