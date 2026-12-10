import { createHash } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import * as http from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { parsePairingLink } from "../src/main/pairing";
import type { SecretBox } from "../src/main/store";
import { sendOverPSK } from "../src/main/transport";
import type { BackendRunEvent, BackendRunRequest, HostBackendRuntime } from "../src/main/host/backends";
import { normalizeToolAction } from "../src/main/host/backends";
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

async function waitFor(predicate: () => Promise<boolean> | boolean, timeoutMs = 10_000): Promise<void> {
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

describe("WindowsHostServer end-to-end (HTTP + TLS-PSK + sessions + approvals + terminal)", () => {
  it("serves auth-protected /api/v1/* over loopback HTTP and encrypted LAN TLS-PSK", async () => {
    const dir = makeTempDir("cantrip-win-host-e2e-");
    const calls: BackendRunRequest[] = [];

    const mockRuntime: HostBackendRuntime = {
      run(req, onEvent) {
        calls.push(req);
        let cancelled = false;
        void (async () => {
          onEvent({ type: "session", sessionID: `sid-${calls.length}` });
          if (req.prompt.includes("NEED_APPROVAL")) {
            const decision = await req.checkTool(
              normalizeToolAction("run_command", { CommandLine: "echo approved-tool" }, req.workdir),
            );
            if (cancelled) return;
            onEvent({
              type: "activity",
              activity: {
                id: "tool-1",
                title: "echo approved-tool",
                toolName: "run_command",
                state: decision.allow ? "succeeded" : "failed",
                output: decision.allow ? "approved-tool" : decision.reason,
              },
            });
            onEvent({ type: "textDelta", text: decision.allow ? "Tool ran after approval." : `Denied: ${decision.reason}` });
            onEvent({ type: "done" });
            return;
          }
          if (req.prompt.includes("FAIL_ONCE") && calls.length === 1) {
            onEvent({ type: "textDelta", text: "partial progress" });
            onEvent({ type: "failure", message: "Backend outage" });
            return;
          }
          onEvent({ type: "thinkingDelta", text: "Checking request." });
          onEvent({ type: "textDelta", text: `Reply on ${req.backend}` });
          onEvent({ type: "usage", inputTokens: 42, outputTokens: 12 });
          onEvent({ type: "done" });
        })();
        return { cancel() { cancelled = true; } };
      },
    };

    const host = new WindowsHostServer({
      dataDir: dir,
      secretBox: fakeBox(),
      backendRuntime: mockRuntime,
      loopbackPortOverride: 0,
    });
    await host.start();
    cleanups.push(() => host.stop());

    const base = `http://127.0.0.1:${host.loopbackPort}`;
    const authHeaders = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };
    const localHeaders = { ...authHeaders, [LOCAL_CLIENT_KEY_HEADER]: host.localKey };

    // 1. Health is unauthenticated; /api/v1/* enforces Bearer token.
    const health = await fetch(`${base}/health`);
    expect(health.status).toBe(200);
    expect((await fetch(`${base}/api/v1/sessions`)).status).toBe(401);
    expect((await fetch(`${base}/api/v1/sessions`, { headers: { authorization: "Bearer wrong" } })).status).toBe(401);

    // 2. Enable remote access via local Settings manifest and verify encrypted LAN TLS-PSK listener!
    const settingsGet = await (await fetch(`${base}/api/v1/settings`, { headers: localHeaders })).json() as { revision: string; local: boolean };
    expect(settingsGet.local).toBe(true);
    const enableRes = await fetch(`${base}/api/v1/settings`, {
      method: "POST",
      headers: localHeaders,
      body: JSON.stringify({ revision: settingsGet.revision, changes: { remoteAccessEnabled: true } }),
    });
    expect(enableRes.status).toBe(200);
    expect(host.lanPort).toBeGreaterThan(0);

    // Pairing link action is allowed locally and rejected remotely (403).
    const pairLocal = await fetch(`${base}/api/v1/settings`, {
      method: "POST",
      headers: localHeaders,
      body: JSON.stringify({ action: "showPairingLink" }),
    });
    expect(pairLocal.status).toBe(200);
    const pairBody = await pairLocal.json() as { result?: { link?: string; qr?: boolean } };
    expect(pairBody.result?.qr).toBe(true);
    expect(parsePairingLink(pairBody.result!.link!).token).toBe(host.token);

    const pairRemote = await fetch(`${base}/api/v1/settings`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ action: "showPairingLink" }),
    });
    expect(pairRemote.status).toBe(403);

    // Real encrypted TLS-PSK request to the Windows Host LAN listener!
    const pskRes = await sendOverPSK(
      { host: "127.0.0.1", port: host.lanPort! },
      host.token,
      { method: "GET", path: "/api/v1/ready", headers: { authorization: `Bearer ${host.token}`, accept: "application/json" } },
    );
    expect(pskRes.status).toBe(200);
    expect(JSON.parse(pskRes.body.toString("utf8")).status).toBe("ready");

    // Wrong PSK token fails TLS handshake cleanly.
    await expect(
      sendOverPSK(
        { host: "127.0.0.1", port: host.lanPort! },
        "X".repeat(40),
        { method: "GET", path: "/api/v1/ready", headers: { authorization: `Bearer ${"X".repeat(40)}` } },
      ),
    ).rejects.toThrow();

    // 3. Create tab, rename, section, and verify ETag 304.
    const created = await (await fetch(`${base}/api/v1/sessions`, { method: "POST", headers: authHeaders, body: "{}" })).json() as { session: { id: string } };
    const tabID = created.session.id;
    const list1 = await fetch(`${base}/api/v1/sessions`, { headers: authHeaders });
    const etag = list1.headers.get("etag")!;
    expect(etag).toBeTruthy();
    const list304 = await fetch(`${base}/api/v1/sessions`, { headers: { ...authHeaders, "if-none-match": etag } });
    expect(list304.status).toBe(304);

    // 4. Live remote tool approval flow (allowActions is false by default).
    const sendApproval = await fetch(`${base}/api/v1/sessions/${tabID}/messages`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ text: "NEED_APPROVAL", mode: "auto" }),
    });
    expect(sendApproval.status).toBe(202);

    let pendingID = "";
    await waitFor(async () => {
      const r = await (await fetch(`${base}/api/v1/sessions/${tabID}/input`, { headers: authHeaders })).json() as { requests: Array<{ id: string }> };
      if (r.requests.length > 0) {
        pendingID = r.requests[0].id;
        return true;
      }
      return false;
    });
    const ans = await fetch(`${base}/api/v1/sessions/${tabID}/input/${pendingID}`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ decision: "approve" }),
    });
    expect(ans.status).toBe(200);
    await waitFor(async () => {
      const detail = await (await fetch(`${base}/api/v1/sessions/${tabID}`, { headers: authHeaders })).json() as {
        session: { isStreaming: boolean; messages: Array<{ text: string }> };
      };
      return !detail.session.isStreaming && detail.session.messages.some((m) => m.text.includes("Tool ran after approval."));
    });

    // 5. Persistent terminal session: run command, poll incremental output, clear.
    const termRun = await fetch(`${base}/api/v1/sessions/${tabID}/terminal`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ command: "echo hello-win-terminal" }),
    });
    expect(termRun.status).toBe(200);
    let lastTermSnap: { text: string; isRunning: boolean } | null = null;
    try {
      await waitFor(async () => {
        const snap = await (await fetch(`${base}/api/v1/sessions/${tabID}/terminal`, { headers: authHeaders })).json() as { text: string; isRunning: boolean };
        lastTermSnap = snap;
        return !snap.isRunning && snap.text.includes("hello-win-terminal");
      });
    } catch (err) {
      throw new Error(`Terminal wait timed out: ${JSON.stringify(lastTermSnap)} (${String(err)})`);
    }

    // 6. File chunk upload with SHA-256 verification + path traversal / reserved filename rejection.
    const fileBytes = Buffer.from("cantrip-windows-host-upload-payload", "utf8");
    const fileSha = createHash("sha256").update(fileBytes).digest("hex");
    const traversal = await fetch(
      `${base}/api/v1/sessions/${tabID}/files/..%2F..%2Fevil?offset=0&totalBytes=${fileBytes.length}&name=note.txt&sha256=${fileSha}`,
      { method: "PUT", headers: { authorization: `Bearer ${host.token}` }, body: fileBytes },
    );
    expect(traversal.status).toBe(400);
    const reservedName = await fetch(
      `${base}/api/v1/sessions/${tabID}/files/11111111-2222-3333-4444-555555555556?offset=0&totalBytes=${fileBytes.length}&name=CON.txt&sha256=${fileSha}`,
      { method: "PUT", headers: { authorization: `Bearer ${host.token}` }, body: fileBytes },
    );
    expect(reservedName.status).toBe(400);
    const uploadID = "11111111-2222-3333-4444-555555555555";
    const putRes = await fetch(
      `${base}/api/v1/sessions/${tabID}/files/${uploadID}?offset=0&totalBytes=${fileBytes.length}&name=note.txt&sha256=${fileSha}`,
      { method: "PUT", headers: { authorization: `Bearer ${host.token}` }, body: fileBytes },
    );
    expect(putRes.status).toBe(200);
    expect(((await putRes.json()) as { upload: { receivedBytes: number } }).upload.receivedBytes).toBe(fileBytes.length);

    // 7. Fail a run on Claude Code, switch tab backend to Copilot, restart host, and Continue on Copilot!
    const tab2 = ((await (await fetch(`${base}/api/v1/sessions`, { method: "POST", headers: authHeaders, body: "{}" })).json()) as { session: { id: string } }).session.id;
    calls.length = 0;
    await fetch(`${base}/api/v1/sessions/${tab2}/messages`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ text: "FAIL_ONCE", mode: "auto" }),
    });
    let errMsgID = "";
    await waitFor(async () => {
      const d = await (await fetch(`${base}/api/v1/sessions/${tab2}`, { headers: authHeaders })).json() as {
        session: { isStreaming: boolean; canResume: boolean; continuableMessageIDs?: string[] };
      };
      if (!d.session.isStreaming && d.session.canResume && d.session.continuableMessageIDs?.length) {
        errMsgID = d.session.continuableMessageIDs[0];
        return true;
      }
      return false;
    });

    const ms = await (await fetch(`${base}/api/v1/sessions/${tab2}/model-settings`, { headers: authHeaders })).json() as { revision: string };
    const sw = await fetch(`${base}/api/v1/sessions/${tab2}/model-settings`, {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ revision: ms.revision, backend: "Copilot" }),
    });
    expect(sw.status).toBe(200);

    // Restart the entire host from disk and verify Continue still runs on Copilot!
    await host.stop();
    const host2 = new WindowsHostServer({
      dataDir: dir,
      secretBox: fakeBox(),
      backendRuntime: mockRuntime,
      loopbackPortOverride: 0,
    });
    await host2.start();
    cleanups.push(() => host2.stop());
    const base2 = `http://127.0.0.1:${host2.loopbackPort}`;
    const auth2 = { authorization: `Bearer ${host2.token}`, "content-type": "application/json" };

    const resContinue = await fetch(`${base2}/api/v1/sessions/${tab2}/resume`, {
      method: "POST",
      headers: auth2,
      body: JSON.stringify({ messageID: errMsgID }),
    });
    expect(resContinue.status).toBe(200);
    await waitFor(async () => {
      const d = await (await fetch(`${base2}/api/v1/sessions/${tab2}`, { headers: auth2 })).json() as {
        session: { isStreaming: boolean; messages: Array<{ text: string }> };
      };
      return !d.session.isStreaming && d.session.messages.some((m) => m.text.includes("Reply on Copilot"));
    });
  }, 20_000);

  it("streams responses from a local chat-completions SSE server", async () => {
    const mockCompat = http.createServer((_req, res) => {
      res.writeHead(200, { "content-type": "text/event-stream" });
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { reasoning_content: "Thinking..." } }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { content: "Hello from " } }] })}\n\n`);
      res.write(`data: ${JSON.stringify({ choices: [{ delta: { content: "local model!" } }] })}\n\n`);
      res.write("data: [DONE]\n\n");
      res.end();
    });
    await new Promise<void>((resolve) => mockCompat.listen(0, "127.0.0.1", resolve));
    const port = (mockCompat.address() as { port: number }).port;
    cleanups.push(() => new Promise((r) => mockCompat.close(() => r())));

    const dir = makeTempDir("cantrip-local-compat-");
    const host = new WindowsHostServer({
      dataDir: dir,
      secretBox: fakeBox(),
      loopbackPortOverride: 0,
    });
    host.configStore.update({
      backend: "Local Model",
      localBaseURL: `http://127.0.0.1:${port}/v1`,
      localModel: "test-local-model",
    });
    await host.start();
    cleanups.push(() => host.stop());

    const base = `http://127.0.0.1:${host.loopbackPort}`;
    const headers = { authorization: `Bearer ${host.token}`, "content-type": "application/json" };
    const list = await (await fetch(`${base}/api/v1/sessions`, { headers })).json() as { sessions: Array<{ id: string }> };
    const tabID = list.sessions[0].id;

    await fetch(`${base}/api/v1/sessions/${tabID}/messages`, {
      method: "POST",
      headers,
      body: JSON.stringify({ text: "Say hi", mode: "auto" }),
    });
    await waitFor(async () => {
      const d = await (await fetch(`${base}/api/v1/sessions/${tabID}`, { headers })).json() as {
        session: { isStreaming: boolean; messages: Array<{ text: string; thinking: string }> };
      };
      return !d.session.isStreaming && d.session.messages.some((m) => m.text === "Hello from local model!" && m.thinking === "Thinking...");
    });
  });
});
