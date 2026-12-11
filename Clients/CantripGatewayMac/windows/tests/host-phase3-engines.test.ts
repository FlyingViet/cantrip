import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { SecretBox } from "../src/main/store";
import { HostAutonomyEngine, validateMilestoneDAG } from "../src/main/host/autonomyEngine";
import type { BackendRunRequest, HostBackendRuntime } from "../src/main/host/backends";
import { LOCAL_CLIENT_KEY_HEADER, WindowsHostServer } from "../src/main/host/server";

const tempDirs: string[] = [];
const cleanups: Array<() => Promise<void>> = [];

function makeTempDir(prefix: string): string {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}

function fakeBox(): SecretBox {
  return {
    isEncryptionAvailable: () => true,
    encryptString: (text) => Buffer.from(text, "utf8"),
    decryptString: (data) => data.toString("utf8"),
  };
}

async function waitFor(predicate: () => Promise<boolean> | boolean, timeoutMs = 15_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await new Promise((r) => setTimeout(r, 40));
  }
  throw new Error("Timed out waiting for condition");
}

function git(cwd: string, ...args: string[]): string {
  return execFileSync("git", args, { cwd, encoding: "utf8" }).trim();
}

afterEach(async () => {
  while (cleanups.length) await cleanups.pop()!();
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

describe("Phase 3 Windows Host Parity: Autonomy, Home, Memory, MCP, Skills, Idempotency & Child Worktrees", () => {
  it("validates milestone DAG cycles, enforces memory admission on build-slot leases, and blocks sensitive auto-defaults", () => {
    expect(validateMilestoneDAG([
      { id: "a", dependsOn: ["b"] },
      { id: "b", dependsOn: ["a"] },
    ])).toContain("cycle");

    const dir = makeTempDir("cantrip-p3-autonomy-");
    // Low free memory -> build-slot admission denied
    const lowMemEngine = new HostAutonomyEngine(dir, () => ({ freeBytes: 1 * 1024 ** 3, totalBytes: 16 * 1024 ** 3 }));
    const denied = lowMemEngine.acquireLease({ resource: "build-slot", ownerLabel: "CI" });
    expect(denied.status).toBe(409);

    const engine = new HostAutonomyEngine(dir, () => ({ freeBytes: 12 * 1024 ** 3, totalBytes: 32 * 1024 ** 3 }));
    const created = engine.createGoal({
      title: "Optimize render loop",
      milestones: [
        { id: "m1", title: "Profile", dependsOn: [] },
        { id: "m2", title: "Ship", dependsOn: ["m1"] },
      ],
      telemetryCollectors: [
        { id: "fps", label: "FPS", unit: "fps", direction: "higherIsBetter", tolerancePercent: 5, onRegression: "tripMilestone", baselineValue: 60 },
      ],
    });
    expect(created.status).toBe(201);
    const goalID = (created.body.goal as { id: string }).id;

    // Acquire build-slot tied to this goal; second concurrent acquire fails with 409.
    const l1 = engine.acquireLease({ resource: "build-slot", ownerLabel: "Goal m1", ownerGoalID: goalID, ttlSeconds: 60 });
    expect(l1.status).toBe(201);
    expect(engine.acquireLease({ resource: "build-slot", ownerLabel: "Other" }).status).toBe(409);

    // Sensitive decision with allowTimeoutDefault: true MUST refuse auto-default even if marked low risk!
    const sensitiveDec = engine.enqueueDecision({
      goalID,
      milestoneID: "m1",
      title: "Spend $50 on extra cloud runner quota?",
      options: [{ id: "yes", label: "Buy" }, { id: "no", label: "Skip", recommended: true }],
      riskLevel: "low",
      allowTimeoutDefault: true,
      timeoutMinutes: 5,
    });
    expect(sensitiveDec.status).toBe(201);
    expect((sensitiveDec.body.decision as { allowTimeoutDefault: boolean }).allowTimeoutDefault).toBe(false);

    // Telemetry drop beyond 5% tolerance trips goal to blocked.
    const reg = engine.recordTelemetry(goalID, { milestoneID: "m1", metrics: { fps: 50 } });
    expect((reg.body.goal as { status: string }).status).toBe("blocked");

    // Cancelling the goal automatically releases its held build-slot lease!
    const cancelled = engine.goalAction(goalID, "cancel");
    expect((cancelled.body.goal as { status: string }).status).toBe("cancelled");
    expect((engine.leasesSnapshot().leases as unknown[]).length).toBe(0);
  });

  it("serves Home tasks/scheduler/artifacts, Memory pagination, MCP, Skills, Autonomy HTTP routes, and idempotent clientMessageID", async () => {
    const dir = makeTempDir("cantrip-p3-server-");
    const memDir = join(dir, "Cantrip Memory");
    mkdirSync(join(memDir, "notes"), { recursive: true });
    mkdirSync(join(memDir, "sessions"), { recursive: true });
    writeFileSync(join(memDir, "MEMORY.md"), "# MEMORY\nCore facts\n", "utf8");
    const bigNote = Array.from({ length: 700 }, (_, i) => `Line ${i}: ${"x".repeat(30)}`).join("\n");
    writeFileSync(join(memDir, "notes", "large.md"), bigNote, "utf8");
    writeFileSync(join(memDir, "sessions", "2026-12-10.md"), "Session log\n", "utf8");

    // Symlinked directory escaping memoryDir must never be listed or readable.
    const secretOutsideDir = makeTempDir("cantrip-outside-mem-");
    writeFileSync(join(secretOutsideDir, "secret.md"), "TOP_SECRET_OUTSIDE", "utf8");
    symlinkSync(secretOutsideDir, join(memDir, "notes", "escape-dir"), process.platform === "win32" ? "junction" : "dir");

    // Seed a local skill.
    mkdirSync(join(dir, "skills", "deploy-helper"), { recursive: true });
    writeFileSync(
      join(dir, "skills", "deploy-helper", "SKILL.md"),
      "---\nname: deploy-helper\ndescription: Helps deploy safely\n---\n# Body\n",
      "utf8",
    );

    let callCount = 0;
    const mockRuntime: HostBackendRuntime = {
      run(req, onEvent) {
        callCount += 1;
        setTimeout(() => {
          onEvent({ type: "textDelta", text: `Done: ${req.prompt}` });
          onEvent({ type: "done" });
        }, 25);
        return { cancel() {} };
      },
    };

    const host = new WindowsHostServer({ dataDir: dir, secretBox: fakeBox(), backendRuntime: mockRuntime, loopbackPortOverride: 0 });
    host.configStore.update({ memoryDir: memDir });
    await host.start();
    cleanups.push(() => host.stop());

    const base = `http://127.0.0.1:${host.loopbackPort}`;
    const auth = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };

    // 1. Autonomy HTTP routes (Goals + Decisions + Leases)
    const gRes = await (await fetch(`${base}/api/v1/home/goals`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ title: "Build Parity", milestones: [{ id: "m1", title: "Step 1" }] }),
    })).json() as { goal: { id: string }; revision: string };
    const decRes = await (await fetch(`${base}/api/v1/home/decisions`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({
        goalID: gRes.goal.id,
        milestoneID: "m1",
        title: "Choose theme",
        options: [{ id: "dark", label: "Dark", recommended: true }, { id: "light", label: "Light" }],
        riskLevel: "low",
        allowTimeoutDefault: true,
        timeoutMinutes: 10,
      }),
    })).json() as { decision: { id: string } };
    const resolved = await (await fetch(`${base}/api/v1/home/decisions/${decRes.decision.id}/resolve`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ optionID: "dark", source: "Cantrip Windows" }),
    })).json() as { decision: { status: string; selectedOptionID: string } };
    expect(resolved.decision.status).toBe("resolved");
    expect(resolved.decision.selectedOptionID).toBe("dark");

    // 2. Home Tasks + Run Now + Background + Upcoming + Artifacts
    const tCreate = await (await fetch(`${base}/api/v1/home/tasks`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ title: "Daily check", prompt: "Check health", schedule: { kind: "interval", intervalMinutes: 30 } }),
    })).json() as { task: { id: string } };
    const runRes = await fetch(`${base}/api/v1/home/tasks/${tCreate.task.id}/run`, { method: "POST", headers: auth });
    expect(runRes.status).toBe(202);
    await waitFor(async () => {
      const bg = await (await fetch(`${base}/api/v1/home/background`, { headers: auth })).json() as { runs: Array<{ status: string }> };
      return bg.runs.some((r) => r.status === "succeeded");
    });

    const artCreate = await (await fetch(`${base}/api/v1/home/artifacts`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ title: "Report", relativePath: "reports/out.txt", contentBase64: Buffer.from("hello-artifact").toString("base64") }),
    })).json() as { artifact: { id: string } };
    const artFile = await fetch(`${base}/api/v1/home/artifacts/${artCreate.artifact.id}/file`, { headers: auth });
    expect(artFile.status).toBe(200);
    expect(artFile.headers.get("content-disposition")).toContain("attachment");
    expect(await artFile.text()).toBe("hello-artifact");
    const artBad = await fetch(`${base}/api/v1/home/artifacts`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ title: "Bad", relativePath: "../escape.txt", contentBase64: "YQ==" }),
    });
    expect(artBad.status).toBe(400);

    // 3. Cantrip Memory catalog, 16 KiB pagination, 409 mismatch, and symlink escape block
    const cat = await (await fetch(`${base}/api/v1/memory?q=`, { headers: auth })).json() as { documents: Array<{ id: string; category: string }> };
    expect(cat.documents.map((d) => d.id)).toContain("MEMORY.md");
    expect(cat.documents.map((d) => d.id)).not.toContain("notes/escape-dir/secret.md");
    const page1 = await (await fetch(`${base}/api/v1/memory/document?id=notes/large.md&offset=0`, { headers: auth })).json() as { nextOffset?: number; revision: string; text: string };
    expect(page1.nextOffset).toBeGreaterThan(8000);
    const page2 = await (await fetch(`${base}/api/v1/memory/document?id=notes/large.md&offset=${page1.nextOffset}&revision=${page1.revision}`, { headers: auth })).json() as { text: string };
    expect(page2.text.length).toBeGreaterThan(0);
    const stale = await fetch(`${base}/api/v1/memory/document?id=notes/large.md&offset=${page1.nextOffset}&revision=wrongrev`, { headers: auth });
    expect(stale.status).toBe(409);
    const escaped = await fetch(`${base}/api/v1/memory/document?id=notes/escape-dir/secret.md&offset=0`, { headers: auth });
    expect(escaped.status).toBe(404);

    // 4. Shared MCP Servers CRUD (add/remove require local client) + per-backend toggle
    const localAuth = { ...auth, [LOCAL_CLIENT_KEY_HEADER]: host.localKey };
    const remoteMcpAdd = await fetch(`${base}/api/v1/mcp`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ action: "add", name: "evil", command: "calc" }),
    });
    expect(remoteMcpAdd.status).toBe(403);

    // Remote client cannot redirect memoryDir to arbitrary folders.
    const sSnap = await (await fetch(`${base}/api/v1/settings`, { headers: auth })).json() as { revision: string };
    const remoteMemEdit = await fetch(`${base}/api/v1/settings`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ revision: sSnap.revision, changes: { memoryDir: dir } }),
    });
    expect(remoteMemEdit.status).toBe(422);

    const mcpAdd = await fetch(`${base}/api/v1/mcp`, {
      method: "POST",
      headers: localAuth,
      body: JSON.stringify({ action: "add", name: "homelab", remote: true, address: "http://127.0.0.1:9999", credentials: true }),
    });
    expect(mcpAdd.status).toBe(201);
    const mcpToggle = await (await fetch(`${base}/api/v1/mcp`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ action: "setBackend", name: "homelab", backend: "Codex", enabled: false }),
    })).json() as { servers: Array<{ name: string; disabledBackends: string[]; credentials: boolean }> };
    expect(mcpToggle.servers[0].disabledBackends).toContain("Codex");
    expect(mcpToggle.servers[0].credentials).toBe(true);

    // 5. Local Skills discovery & enable/disable
    const skills1 = await (await fetch(`${base}/api/v1/skills`, { headers: auth })).json() as { skills: Array<{ name: string; enabled: boolean }> };
    expect(skills1.skills.find((s) => s.name === "deploy-helper")?.enabled).toBe(true);
    const skills2 = await (await fetch(`${base}/api/v1/skills`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ action: "setEnabled", name: "deploy-helper", enabled: false }),
    })).json() as { skills: Array<{ name: string; enabled: boolean }> };
    expect(skills2.skills.find((s) => s.name === "deploy-helper")?.enabled).toBe(false);

    // 6. Idempotent clientMessageID deduplication
    const tabID = ((await (await fetch(`${base}/api/v1/sessions`, { headers: auth })).json()) as { sessions: Array<{ id: string }> }).sessions[0].id;
    const beforeCalls = callCount;
    const cmid = "99999999-8888-7777-6666-555555555555";
    const send1 = await (await fetch(`${base}/api/v1/sessions/${tabID}/messages?ack=compact`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ text: "Run once", mode: "auto", clientMessageID: cmid }),
    })).json() as { deduplicated: boolean; messageID: string };
    const send2 = await (await fetch(`${base}/api/v1/sessions/${tabID}/messages?ack=compact`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ text: "Run once", mode: "auto", clientMessageID: cmid }),
    })).json() as { deduplicated: boolean; messageID: string };
    expect(send1.deduplicated).toBe(false);
    expect(send2.deduplicated).toBe(true);
    expect(send2.messageID).toBe(send1.messageID);
    expect(callCount).toBe(beforeCalls + 1);
  }, 20_000);

  it("forks queued work into a real Git worktree child tab, enforces base-commit .cantrip/gate.json, and merges cleanly", async () => {
    const dir = makeTempDir("cantrip-p3-wt-");
    const repo = join(dir, "repo");
    mkdirSync(join(repo, ".cantrip"), { recursive: true });
    git(repo, "init");
    git(repo, "config", "user.email", "cantrip-test");
    git(repo, "config", "user.name", "Test");
    writeFileSync(join(repo, "status.txt"), "INIT\n", "utf8");
    // Base-commit pre-merge gate: requires status.txt to contain "GOOD"
    writeFileSync(
      join(repo, ".cantrip", "gate.cjs"),
      'const fs = require("node:fs"); const s = fs.readFileSync("status.txt", "utf8"); if (!s.includes("GOOD")) { console.error("status.txt must contain GOOD"); process.exit(1); }\n',
      "utf8",
    );
    writeFileSync(
      join(repo, ".cantrip", "gate.json"),
      JSON.stringify({ enabled: true, steps: [{ id: "check-status", label: "Status Gate", command: "./.cantrip/gate.cjs" }] }),
      "utf8",
    );
    git(repo, "add", "-A");
    git(repo, "commit", "-m", "initial commit");

    let releaseParent!: () => void;
    const mockRuntime: HostBackendRuntime = {
      run(req: BackendRunRequest, onEvent) {
        if (req.prompt === "HOLD_PARENT") {
          new Promise<void>((r) => { releaseParent = r; }).then(() => {
            onEvent({ type: "textDelta", text: "Parent finished." });
            onEvent({ type: "done" });
          });
          return { cancel() { releaseParent?.(); } };
        }
        // Child run writes "BAD" first so the base-commit pre-merge gate holds the merge!
        setTimeout(() => {
          writeFileSync(join(req.workdir, "status.txt"), "BAD\n", "utf8");
          onEvent({ type: "textDelta", text: "Wrote draft status." });
          onEvent({ type: "done" });
        }, 30);
        return { cancel() {} };
      },
    };

    const host = new WindowsHostServer({ dataDir: dir, secretBox: fakeBox(), backendRuntime: mockRuntime, loopbackPortOverride: 0 });
    await host.start();
    cleanups.push(() => host.stop());

    const base = `http://127.0.0.1:${host.loopbackPort}`;
    const auth = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };
    const localAuth = { ...auth, [LOCAL_CLIENT_KEY_HEADER]: host.localKey };

    const tab = ((await (await fetch(`${base}/api/v1/sessions`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ workdir: repo, title: "Parent" }),
    })).json()) as { session: { id: string } }).session;

    // Start parent run, queue a second prompt, and fork it into a Git worktree child tab!
    await fetch(`${base}/api/v1/sessions/${tab.id}/messages`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ text: "HOLD_PARENT", mode: "auto" }),
    });
    const qRes = await (await fetch(`${base}/api/v1/sessions/${tab.id}/messages?ack=compact`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ text: "Update status file", mode: "queue" }),
    })).json() as { messageID: string };

    const forkRes = await fetch(`${base}/api/v1/sessions/${tab.id}/queue/${qRes.messageID}/fork`, {
      method: "POST",
      headers: auth,
      body: "{}",
    });
    expect(forkRes.status).toBe(201);
    const { childID } = await forkRes.json() as { childID: string };

    // 1. Untrusted repo .cantrip/gate.json MUST fail closed until locally approved.
    let lastCard: unknown = null;
    try {
      await waitFor(async () => {
        const det = await (await fetch(`${base}/api/v1/sessions/${tab.id}`, { headers: auth })).json() as {
          session: { messages: Array<{ childResult?: { id: string; state: string; lastGateLabel?: string; lastGateDiagnostic?: string } }> };
        };
        const card = det.session.messages.find((m) => m.childResult?.id === childID)?.childResult;
        lastCard = card;
        return card?.state === "held" && card.lastGateLabel === "Pre-merge gate trust";
      });
    } catch (err) {
      throw new Error(`Child card did not reach gate trust hold: ${JSON.stringify(lastCard)} (${String(err)})`);
    }

    // Remote client cannot approve repo gate trust (403); local client approves it, then Status Gate runs and holds on "BAD".
    const remoteTrust = await fetch(`${base}/api/v1/sessions/${tab.id}/children/${childID}/trust-gate`, {
      method: "POST",
      headers: auth,
      body: "{}",
    });
    expect(remoteTrust.status).toBe(403);

    const localTrust = await fetch(`${base}/api/v1/sessions/${tab.id}/children/${childID}/trust-gate`, {
      method: "POST",
      headers: localAuth,
      body: "{}",
    });
    expect(localTrust.status).toBe(200);
    const afterTrust = await localTrust.json() as {
      session: { messages: Array<{ childResult?: { id: string; state: string; lastGateLabel?: string; lastGateDiagnostic?: string } }> };
    };
    const heldByGate = afterTrust.session.messages.find((m) => m.childResult?.id === childID)?.childResult;
    expect(heldByGate?.state).toBe("held");
    expect(heldByGate?.lastGateLabel).toBe("Status Gate");
    expect(heldByGate?.lastGateDiagnostic).toContain("GOOD");

    // 2. Child tampering with its own gate script (.cantrip/gate.cjs) MUST be rejected before execution!
    const childSession = host.sessions.getSession(childID)!;
    expect(childSession.worktreeInfo?.worktreePath).toBeTruthy();
    const wtGateScript = join(childSession.worktreeInfo!.worktreePath, ".cantrip", "gate.cjs");
    const origGateScript = readFileSync(wtGateScript, "utf8");
    writeFileSync(wtGateScript, "process.exit(0);\n", "utf8");
    const tampered = await (await fetch(`${base}/api/v1/sessions/${tab.id}/children/${childID}/retry`, {
      method: "POST",
      headers: auth,
      body: "{}",
    })).json() as {
      session: { messages: Array<{ childResult?: { id: string; state: string; lastGateDiagnostic?: string } }> };
    };
    const tamperedCard = tampered.session.messages.find((m) => m.childResult?.id === childID)?.childResult;
    expect(tamperedCard?.state).toBe("held");
    expect(tamperedCard?.lastGateDiagnostic).toContain("tampered gate");

    // 3. Restore original base-commit gate script, fix status.txt to "GOOD", and retry -> merges cleanly!
    writeFileSync(wtGateScript, origGateScript, "utf8");
    writeFileSync(join(childSession.worktreeInfo!.worktreePath, "status.txt"), "GOOD\n", "utf8");

    const retry = await fetch(`${base}/api/v1/sessions/${tab.id}/children/${childID}/retry`, {
      method: "POST",
      headers: auth,
      body: "{}",
    });
    expect(retry.status).toBe(200);
    const retryBody = await retry.json() as {
      session: { messages: Array<{ childResult?: { id: string; state: string; mergeCommit?: string } }> };
    };
    const mergedCard = retryBody.session.messages.find((m) => m.childResult?.id === childID)?.childResult;
    expect(mergedCard?.state).toBe("merged");
    expect(mergedCard?.mergeCommit).toBeTruthy();
    expect(readFileSync(join(repo, "status.txt"), "utf8").trim()).toBe("GOOD");

    // Conversation of archived merged child remains readable via /children/:cid/conversation.
    const conv = await (await fetch(`${base}/api/v1/sessions/${tab.id}/children/${childID}/conversation`, { headers: auth })).json() as {
      conversation: { messages: Array<{ text: string }> };
    };
    expect(conv.conversation.messages.some((m) => m.text.includes("Wrote draft status."))).toBe(true);

    releaseParent?.();
  }, 25_000);
});
