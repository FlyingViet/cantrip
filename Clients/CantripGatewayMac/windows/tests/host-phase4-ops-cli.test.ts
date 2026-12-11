import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import * as http from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import type { SecretBox } from "../src/main/store";
import { scopedLocalAPIKey, validatePrivateLocalURL } from "../src/main/host/backends";
import { formatTerminalQR, sendCliCommand } from "../src/main/host/cliPipe";
import { AgentPolicyStore, CantripHookEngine } from "../src/main/host/policyAndHooks";
import { normalizeToolAction } from "../src/main/host/backends";
import {
  HostMaintenanceEngine,
  isAllowedDownloadURL,
  latestWindowsReleaseTag,
  parseGitHubRepoFromRemote,
  parseLatestYml,
} from "../src/main/host/hostOps";
import { WindowsHostServer } from "../src/main/host/server";
import { migrateLegacyGatewayUserData } from "../src/main/migration";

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

async function waitFor(predicate: () => Promise<boolean> | boolean, timeoutMs = 8000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return;
    await new Promise((r) => setTimeout(r, 30));
  }
  throw new Error("Timed out waiting for condition");
}

afterEach(async () => {
  while (cleanups.length) await cleanups.pop()!();
  while (tempDirs.length) rmSync(tempDirs.pop()!, { recursive: true, force: true });
});

describe("Phase 4: Maintenance, Builds, CLI Pipe, Usage Fallback, Private Local & Migration", () => {
  it("parses Windows releases, latest.yml, download allowlist, and GitHub remotes safely", () => {
    expect(latestWindowsReleaseTag([
      { tag_name: "v1.2.99", draft: false, prerelease: false },
      { tag_name: "windows-v0.3.11", draft: false, prerelease: false },
      { tag_name: "windows-v0.4.0", draft: false, prerelease: false },
      { tag_name: "windows-v0.5.0", draft: true, prerelease: false },
      { tag_name: "windows-v0.4.1", draft: false, prerelease: true },
    ])).toBe("windows-v0.4.0");

    const validSha512 = createHash("sha512").update("test").digest("base64");
    expect(parseLatestYml(`version: 0.4.0\npath: Cantrip-Setup-0.4.0-x64.exe\nsha512: ${validSha512}\n`)).toEqual({
      path: "Cantrip-Setup-0.4.0-x64.exe",
      sha512: validSha512,
    });
    expect(parseLatestYml(`path: ../evil.exe\nsha512: ${validSha512}\n`)).toBeNull();
    expect(parseLatestYml(`path: evil.bat\nsha512: ${validSha512}\n`)).toBeNull();
    expect(parseLatestYml("path: Cantrip-Setup-0.4.0-x64.exe\nsha512: short==\n")).toBeNull();

    expect(isAllowedDownloadURL("https://github.com/FlyingViet/cantrip/releases/download/windows-v0.4.0/latest.yml")).toBe(true);
    expect(isAllowedDownloadURL("https://objects.githubusercontent.com/file")).toBe(true);
    expect(isAllowedDownloadURL("http://github.com/file")).toBe(false);
    expect(isAllowedDownloadURL(`https://acct:pw${"@"}github.com/file`)).toBe(false);
    expect(isAllowedDownloadURL("https://github.com:8443/file")).toBe(false);
    expect(isAllowedDownloadURL("https://evil.example.com/Cantrip-Setup.exe")).toBe(false);

    expect(scopedLocalAPIKey("https://gpu.example.com/v1", "https://gpu.example.com/v1", "secret-key")).toBe("secret-key");
    expect(scopedLocalAPIKey("https://attacker.example/v1", "https://gpu.example.com/v1", "secret-key")).toBeUndefined();

    expect(parseGitHubRepoFromRemote(`git${"@"}github.com:FlyingViet/cantrip.git`)).toBe("FlyingViet/cantrip");
    expect(parseGitHubRepoFromRemote("https://github.com/FlyingViet/cantrip.git")).toBe("FlyingViet/cantrip");
    expect(parseGitHubRepoFromRemote("https://gitlab.example.com/a/b.git")).toBeNull();
  });

  it("verifies SHA-512 installer digest in HostMaintenanceEngine and rejects tampered binaries", async () => {
    const dir = makeTempDir("cantrip-maint-");
    const installerBytes = Buffer.from("fake-windows-installer-binary-0.5.0", "utf8");
    const goodSha512 = createHash("sha512").update(installerBytes).digest("base64");
    let installedPath = "";
    let serveTampered = false;

    const mockFetch: typeof fetch = async (input) => {
      const url = String(input);
      if (url.includes("api.github.com")) {
        return new Response(JSON.stringify([{ tag_name: "windows-v0.5.0", draft: false, prerelease: false }]), {
          status: 200,
          headers: { "content-type": "application/json" },
        });
      }
      if (url.endsWith("/latest.yml")) {
        return new Response(`version: 0.5.0\npath: Cantrip-Setup-0.5.0-x64.exe\nsha512: ${goodSha512}\n`, { status: 200 });
      }
      if (url.endsWith("Cantrip-Setup-0.5.0-x64.exe")) {
        return new Response(serveTampered ? Buffer.from("TAMPERED") : installerBytes, { status: 200 });
      }
      return new Response("not found", { status: 404 });
    };

    const maint = new HostMaintenanceEngine(dir, {
      version: "0.4.0",
      isPackaged: true,
      busySessionsCount: () => 0,
      fetchImpl: mockFetch,
      onInstallUpdate: (p) => { installedPath = p; },
    });

    // 1. Check finds windows-v0.5.0
    const rev1 = String(maint.snapshot().revision);
    const reqCheck = "11111111-1111-1111-1111-111111111111";
    expect(maint.submit({ id: reqCheck, action: "check", revision: rev1 }).status).toBe(202);
    // Duplicate id is idempotent (202)
    expect(maint.submit({ id: reqCheck, action: "check", revision: "stale" }).status).toBe(202);
    await waitFor(() => (maint.snapshot().job as { phase?: string })?.phase === "succeeded");
    expect(maint.snapshot().latestVersion).toBe("v0.5.0");

    // 2. Tampered download fails SHA-512 verification and does NOT invoke onInstallUpdate
    serveTampered = true;
    const rev2 = String(maint.snapshot().revision);
    expect(maint.submit({ id: "22222222-2222-2222-2222-222222222222", action: "update", revision: rev2 }).status).toBe(202);
    await waitFor(() => (maint.snapshot().job as { phase?: string })?.phase === "failed");
    expect((maint.snapshot().job as { message?: string })?.message).toContain("SHA-512");
    expect(installedPath).toBe("");

    // 3. Verified download succeeds and triggers onInstallUpdate with staged path
    serveTampered = false;
    const rev3 = String(maint.snapshot().revision);
    expect(maint.submit({ id: "33333333-3333-3333-3333-333333333333", action: "update", revision: rev3 }).status).toBe(202);
    await waitFor(() => Boolean(installedPath));
    expect(readFileSync(installedPath)).toEqual(installerBytes);
  });

  it("enforces Private Local URL policy, streams Ollama tabs, serves usage-fallback, Upcoming cancel/resume, and local CLI pipe", async () => {
    expect(validatePrivateLocalURL("http://127.0.0.1:11434").ok).toBe(true);
    expect(validatePrivateLocalURL("https://gpu.example.com/v1").ok).toBe(true);
    expect(validatePrivateLocalURL("http://192.0.2.50:11434").ok).toBe(false);
    expect(validatePrivateLocalURL("http://user:pw@127.0.0.1:11434").ok).toBe(false);

    // Mock Ollama server
    const ollama = http.createServer((req, res) => {
      if (req.url === "/api/tags") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ models: [{ name: "gemma4:latest" }, { name: "qwen3:8b" }] }));
        return;
      }
      if (req.url === "/api/chat") {
        res.writeHead(200, { "content-type": "application/x-ndjson" });
        res.write(`${JSON.stringify({ message: { thinking: "local thought" }, done: false })}\n`);
        res.write(`${JSON.stringify({ message: { content: "Private Ollama reply!" }, done: true })}\n`);
        res.end();
        return;
      }
      res.writeHead(404);
      res.end();
    });
    await new Promise<void>((r) => ollama.listen(0, "127.0.0.1", r));
    const ollamaPort = (ollama.address() as { port: number }).port;
    cleanups.push(() => new Promise((r) => ollama.close(() => r())));

    const dir = makeTempDir("cantrip-p4-srv-");
    const host = new WindowsHostServer({ dataDir: dir, secretBox: fakeBox(), appVersion: "0.4.0", loopbackPortOverride: 0 });
    await host.start();
    cleanups.push(() => host.stop());

    const base = `http://127.0.0.1:${host.loopbackPort}`;
    const auth = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };

    // 1. CLI pipe server: status works, pair fails closed when remoteAccessEnabled is false, high-privilege mutations blocked
    const statusCli = await sendCliCommand(host.cliPipe.endpointFile, "status");
    expect(statusCli.ok).toBe(true);
    expect((statusCli.data as { version: string; host: string }).version).toBe("0.4.0");
    const pairDisabled = await sendCliCommand(host.cliPipe.endpointFile, "pair");
    expect(pairDisabled.ok).toBe(false);
    expect((await sendCliCommand(host.cliPipe.endpointFile, "hooks", ["disable"])).ok).toBe(false);
    expect((await sendCliCommand(host.cliPipe.endpointFile, "config", ["set", "allowActions", "true"])).ok).toBe(false);

    host.configStore.update({ remoteAccessEnabled: true });
    const pairCli = await sendCliCommand(host.cliPipe.endpointFile, "pair");
    expect(pairCli.ok).toBe(true);
    expect((pairCli.data as { link: string }).link).toContain("cantripagent://pair");
    expect(formatTerminalQR([true, false, false, true], 2)).toContain("▀");

    // AgentPolicyStore denies reading cli-endpoint.json (even readOnly) and blocks cantrip pair/hooks disable via shell!
    const policy = new AgentPolicyStore(join(dir, "policy.json"));
    const hooks = new CantripHookEngine(dir);
    const pCtx = { tabID: "T1", workdir: dir, backend: "Claude Code", tabKind: "regular" as const, allowActions: true };
    expect((await hooks.evaluatePreToolUse(normalizeToolAction("view_file", { Path: host.cliPipe.endpointFile }, dir), pCtx, policy)).kind).toBe("deny");
    expect((await hooks.evaluatePreToolUse(normalizeToolAction("run_command", { CommandLine: "cantrip pair --json" }, dir), pCtx, policy)).kind).toBe("deny");
    expect((await hooks.evaluatePreToolUse(normalizeToolAction("run_command", { CommandLine: "cantrip hooks disable" }, dir), pCtx, policy)).kind).toBe("deny");

    // 2. Usage Fallback chain GET + POST
    const uf1 = await (await fetch(`${base}/api/v1/usage-fallback`, { headers: auth })).json() as { revision: string; entries: unknown[] };
    expect(uf1.entries).toEqual([]);
    const uf2 = await (await fetch(`${base}/api/v1/usage-fallback`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ revision: uf1.revision, entries: [{ backend: "Copilot", model: "gpt-5", effort: "high" }] }),
    })).json() as { entries: Array<{ backend: string; model: string }> };
    expect(uf2.entries[0]).toMatchObject({ backend: "Copilot", model: "gpt-5" });

    // 3. Upcoming cancel/resume via body `{ id }` and PATCH task returning HomeTask directly
    const taskRes = await (await fetch(`${base}/api/v1/home/tasks`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ title: "Nightly check", prompt: "Check status", schedule: { kind: "interval", intervalMinutes: 60 } }),
    })).json() as { task: { id: string } };
    const patched = await (await fetch(`${base}/api/v1/home/tasks/${taskRes.task.id}`, {
      method: "PATCH",
      headers: auth,
      body: JSON.stringify({ enabled: false }),
    })).json() as { id: string; enabled: boolean };
    expect(patched.id).toBe(taskRes.task.id);
    expect(patched.enabled).toBe(false);

    const resumedUp = await (await fetch(`${base}/api/v1/home/upcoming/resume`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ id: `task:${taskRes.task.id}` }),
    })).json() as { items: Array<{ id: string; state: string; group: string }> };
    expect(resumedUp.items.find((i) => i.id === `task:${taskRes.task.id}`)?.state).toBe("scheduled");

    // 4. Private Local tab with Ollama /api/tags + /api/chat
    const privTab = ((await (await fetch(`${base}/api/v1/sessions`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ privateLocal: true }),
    })).json()) as { session: { id: string; isLocalPrivate: boolean; supportsPrivateLocalSettings: boolean } }).session;
    expect(privTab.isLocalPrivate).toBe(true);
    expect(privTab.supportsPrivateLocalSettings).toBe(true);
    // Private Local tabs cannot switch to cloud backends or fork into cloud child tabs.
    const cloudSwitch = await fetch(`${base}/api/v1/sessions/${privTab.id}/model-settings`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ revision: "1", backend: "Claude Code" }),
    });
    expect(cloudSwitch.status).toBe(400);
    const forkBlocked = await fetch(`${base}/api/v1/sessions/${privTab.id}/queue/fake-id/fork`, {
      method: "POST",
      headers: auth,
      body: "{}",
    });
    expect(forkBlocked.status).toBe(400);

    const models = await (await fetch(
      `${base}/api/v1/sessions/${privTab.id}/private-models?baseURL=${encodeURIComponent(`http://127.0.0.1:${ollamaPort}`)}&api=ollama`,
      { headers: auth },
    )).json() as { models: string[] };
    expect(models.models).toEqual(["gemma4:latest", "qwen3:8b"]);

    const ps = await (await fetch(`${base}/api/v1/sessions/${privTab.id}/private-settings`, { headers: auth })).json() as { revision: string };
    const savedPs = await fetch(`${base}/api/v1/sessions/${privTab.id}/private-settings`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({
        revision: ps.revision,
        configuration: { baseURL: `http://127.0.0.1:${ollamaPort}`, model: "gemma4:latest", api: "ollama", contextWindow: 8192, systemPrompt: "" },
      }),
    });
    expect(savedPs.status).toBe(200);

    await fetch(`${base}/api/v1/sessions/${privTab.id}/messages`, {
      method: "POST",
      headers: auth,
      body: JSON.stringify({ text: "Hi local", mode: "auto" }),
    });
    await waitFor(async () => {
      const d = await (await fetch(`${base}/api/v1/sessions/${privTab.id}`, { headers: auth })).json() as {
        session: { isStreaming: boolean; messages: Array<{ text: string; thinking: string; isLocalPrivate: boolean }> };
      };
      return !d.session.isStreaming && d.session.messages.some((m) => m.text === "Private Ollama reply!" && m.isLocalPrivate);
    });

    // Stopping host removes cli-endpoint.json cleanly
    const ep = host.cliPipe.endpointFile;
    expect(existsSync(ep)).toBe(true);
    await host.stop();
    expect(existsSync(ep)).toBe(false);
  }, 15_000);

  it("migrates legacy Cantrip Gateway settings.json, Local State, and host/ once without overwriting existing data", () => {
    const root = makeTempDir("cantrip-migrate-");
    const legacy = join(root, "Cantrip Gateway");
    const target = join(root, "Cantrip");
    mkdirSync(join(legacy, "host"), { recursive: true });
    mkdirSync(target, { recursive: true });
    writeFileSync(join(legacy, "Local State"), '{"os_crypt":{"encrypted_key":"LEGACY"}}', "utf8");
    writeFileSync(join(target, "Local State"), '{"os_crypt":{"encrypted_key":"OLD_CANTRIP"}}', "utf8");
    writeFileSync(join(legacy, "settings.json"), '{"version":2,"selectedID":"A","servers":[]}', "utf8");
    writeFileSync(join(legacy, "host", "host-config.json"), '{"version":1}', "utf8");

    const first = migrateLegacyGatewayUserData(target, legacy);
    expect(first).toEqual({ migratedSettings: true, migratedHost: true, migratedLocalState: true });
    expect(readFileSync(join(target, "settings.json"), "utf8")).toContain('"selectedID":"A"');
    expect(readFileSync(join(target, "Local State"), "utf8")).toContain('"LEGACY"');
    expect(readFileSync(join(target, "Local State.pre-migration.bak"), "utf8")).toContain('"OLD_CANTRIP"');
    expect(existsSync(join(target, "host", "host-config.json"))).toBe(true);

    // Modifying target and running again MUST NOT overwrite target files.
    writeFileSync(join(target, "settings.json"), '{"version":2,"selectedID":"NEW","servers":[]}', "utf8");
    const second = migrateLegacyGatewayUserData(target, legacy);
    expect(second).toEqual({ migratedSettings: false, migratedHost: false, migratedLocalState: false });
    expect(readFileSync(join(target, "settings.json"), "utf8")).toContain('"selectedID":"NEW"');
  });
});
