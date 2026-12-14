import { execFile, spawn } from "node:child_process";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { build as esbuild } from "esbuild";
import { describe, expect, it } from "vitest";
import { GATEWAY_CSP, SPACE_FRAME_CSP, SPACE_FRAME_PREFIX, SpaceFrameRegistry } from "../src/main/spaceFrames";
import { buildSpaceDocument } from "../src/gateway/ui/spaces/spaceKit";
import type { SpaceDetail } from "../src/gateway/api/agentsAndSpaces";

const execFileAsync = promisify(execFile);
const require = createRequire(import.meta.url);

interface RuntimeProbeResult {
  srcdocBlocked: boolean;
  origins: string[];
  compactRect: { width: number; height: number };
  fullRect: { width: number; height: number };
  results: Record<"compact" | "full", {
    bg: string;
    accent: string;
    parentBlocked: boolean;
    fetchBlocked: boolean;
    extFetchBlocked: boolean;
    hasGateway: boolean;
    layout: string;
    updatedCount: number;
    refreshedVal: number;
    actionResult: string;
  }>;
}

function findElectronBinary(): string | null {
  if (process.platform === "linux" && !process.env.DISPLAY) return null;
  try {
    const bin = require("electron") as unknown;
    return typeof bin === "string" && existsSync(bin) ? bin : null;
  } catch {
    return null;
  }
}

function findChromiumBinary(): string | null {
  if (process.env.CHROME_PATH && existsSync(process.env.CHROME_PATH)) return process.env.CHROME_PATH;
  if (process.platform === "darwin") {
    try {
      const apps = readdirSync("/Applications").filter((name) => /\.app$/i.test(name));
      for (const pattern of [/chrome\.app$/i, /^chromium\.app$/i, /edge\.app$/i]) {
        const match = apps.find((name) => pattern.test(name));
        if (!match) continue;
        const bin = join("/Applications", match, "Contents", "MacOS", match.replace(/\.app$/i, ""));
        if (existsSync(bin)) return bin;
      }
    } catch { /* ignore */ }
    return null;
  }
  if (process.platform === "win32") {
    for (const root of [process.env.ProgramFiles, process.env["ProgramFiles(x86)"]].filter(Boolean) as string[]) {
      try {
        for (const vendor of readdirSync(root)) {
          for (const rel of ["Chrome\\Application\\chrome.exe", "Edge\\Application\\msedge.exe"]) {
            const candidate = join(root, vendor, rel);
            if (existsSync(candidate)) return candidate;
          }
        }
      } catch { /* ignore */ }
    }
    return null;
  }
  for (const bin of ["/usr/bin/chromium", "/usr/bin/chromium-browser"]) {
    if (existsSync(bin)) return bin;
  }
  try {
    const match = readdirSync("/usr/bin").find((name) => /-chrome$/i.test(name));
    if (match) return join("/usr/bin", match);
  } catch { /* ignore */ }
  return null;
}

function buildHarnessDocuments(cfg: {
  compactToken: string;
  fullToken: string;
  compactURL: string;
  fullURL: string;
}): { indexHTML: string; harnessJS: string } {
  const indexHTML = `<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><title>Runtime Test</title>
<link rel="stylesheet" href="/app.css">
</head><body>
<div id="app">
  <div class="window inspector-open">
    <main class="detail">
      <header class="toolbar"></header>
      <div class="space-full-view">
        <div class="space-full-bar"><strong>Full</strong></div>
        <div class="space-frame-host">
          <iframe id="full-frame" class="space-iframe" sandbox="allow-scripts" referrerpolicy="no-referrer"></iframe>
        </div>
      </div>
    </main>
    <aside class="inspector">
      <div class="inspector-header"></div>
      <div class="inspector-body">
        <div class="insp-spaces-wrap">
          <div class="insp-spaces-top"></div>
          <div class="insp-space-pills"></div>
          <div class="insp-space-preview">
            <div class="insp-space-preview-bar"><span class="insp-space-preview-title">Compact</span></div>
            <div class="space-frame-host compact">
              <iframe id="compact-frame" class="space-iframe" sandbox="allow-scripts" referrerpolicy="no-referrer"></iframe>
            </div>
          </div>
        </div>
      </div>
    </aside>
  </div>
</div>
<script src="/harness.js"></script>
</body></html>`;

  const harnessJS = `
window.__rt = { origins: [], results: {}, srcdocBlocked: null };
const expectedTokens = { compact: ${JSON.stringify(cfg.compactToken)}, full: ${JSON.stringify(cfg.fullToken)} };
window.addEventListener("message", (event) => {
  const msg = event.data;
  if (!msg || msg.__cantripSpace !== true) return;
  const fullWin = document.getElementById("full-frame").contentWindow;
  const compactWin = document.getElementById("compact-frame").contentWindow;
  const which = event.source === fullWin ? "full" : event.source === compactWin ? "compact" : null;
  if (!which || msg.token !== expectedTokens[which]) return;
  window.__rt.origins.push(event.origin);
  if (event.origin !== "null") return;
  const reply = (ok, value) => event.source.postMessage({ __cantripSpaceHost: true, token: msg.token, type: "resolve", requestId: msg.requestId, ok, value }, "*");
  if (msg.type === "state.set") reply(true, { count: msg.patch.count });
  else if (msg.type === "data.refresh") reply(true, { kpis: { rows: [{ value: 99 }] } });
  else if (msg.type === "action.run") reply(true, { result: "ok:" + msg.actionId + ":" + msg.input });
  else if (msg.type === "toast") window.__rt.results[which] = JSON.parse(msg.message);
});
document.getElementById("full-frame").src = ${JSON.stringify(cfg.fullURL)};
document.getElementById("compact-frame").src = ${JSON.stringify(cfg.compactURL)};
window.__checkSrcdoc = () => new Promise((resolve) => {
  let ran = false;
  const onMsg = (e) => { if (e.data === "srcdoc-ran") ran = true; };
  window.addEventListener("message", onMsg);
  const f = document.createElement("iframe");
  f.sandbox = "allow-scripts";
  f.srcdoc = "<!doctype html><html><body><script>window.parent.postMessage('srcdoc-ran','*');</script></body></html>";
  document.body.appendChild(f);
  setTimeout(() => { f.remove(); window.removeEventListener("message", onMsg); resolve(!ran); }, 350);
});
window.__readResult = () => {
  if (!window.__rt || !window.__rt.results.compact || !window.__rt.results.full) return null;
  const c = document.getElementById("compact-frame").getBoundingClientRect();
  const f = document.getElementById("full-frame").getBoundingClientRect();
  return {
    origins: window.__rt.origins,
    results: window.__rt.results,
    compactRect: { width: Math.round(c.width), height: Math.round(c.height) },
    fullRect: { width: Math.round(f.width), height: Math.round(f.height) },
  };
};
`;
  return { indexHTML, harnessJS };
}

async function runInElectron(
  electronBinary: string,
  params: { combinedCSS: string; compactHTML: string; fullHTML: string; compactToken: string; fullToken: string },
): Promise<RuntimeProbeResult> {
  const tmpDir = mkdtempSync(join(tmpdir(), "cantrip-space-rt-"));
  try {
    const compactID = "a".repeat(48);
    const fullID = "b".repeat(48);
    const { indexHTML, harnessJS } = buildHarnessDocuments({
      compactToken: params.compactToken,
      fullToken: params.fullToken,
      compactURL: `${SPACE_FRAME_PREFIX}${compactID}`,
      fullURL: `${SPACE_FRAME_PREFIX}${fullID}`,
    });
    const payloadPath = join(tmpDir, "payload.json");
    const runnerPath = join(tmpDir, "runner.cjs");
    writeFileSync(payloadPath, JSON.stringify({
      GATEWAY_CSP,
      SPACE_FRAME_CSP,
      SPACE_FRAME_PREFIX,
      combinedCSS: params.combinedCSS,
      compactID,
      fullID,
      compactHTML: params.compactHTML,
      fullHTML: params.fullHTML,
      indexHTML,
      harnessJS,
    }));
    writeFileSync(runnerPath, `
const { app, BrowserWindow, protocol, session } = require("electron");
const { readFileSync } = require("node:fs");
const cfg = JSON.parse(readFileSync(process.argv[2], "utf8"));
const HOST_SCHEME = "cantrip-host";
const HOST_ORIGIN = HOST_SCHEME + "://mac/";
const PARTITION = "cantrip-rt-test-" + Date.now();
const frames = new Map([[cfg.compactID, cfg.compactHTML], [cfg.fullID, cfg.fullHTML]]);
protocol.registerSchemesAsPrivileged([{
  scheme: HOST_SCHEME,
  privileges: { standard: true, secure: true, supportFetchAPI: true, corsEnabled: true, stream: true },
}]);
app.whenReady().then(async () => {
  const ses = session.fromPartition(PARTITION);
  ses.protocol.handle(HOST_SCHEME, (request) => {
    const url = new URL(request.url);
    if (url.pathname === "/") return new Response(cfg.indexHTML, { status: 200, headers: { "content-type": "text/html; charset=utf-8", "content-security-policy": cfg.GATEWAY_CSP } });
    if (url.pathname === "/app.css") return new Response(cfg.combinedCSS, { status: 200, headers: { "content-type": "text/css; charset=utf-8" } });
    if (url.pathname === "/harness.js") return new Response(cfg.harnessJS, { status: 200, headers: { "content-type": "text/javascript; charset=utf-8" } });
    if (url.pathname.startsWith(cfg.SPACE_FRAME_PREFIX)) {
      const html = frames.get(url.pathname.slice(cfg.SPACE_FRAME_PREFIX.length));
      if (!html) return new Response("Not found", { status: 404 });
      return new Response(html, {
        status: 200,
        headers: { "content-type": "text/html; charset=utf-8", "content-security-policy": cfg.SPACE_FRAME_CSP, "cache-control": "no-store", "referrer-policy": "no-referrer" },
      });
    }
    return new Response("Not found", { status: 404 });
  });
  const win = new BrowserWindow({
    width: 1180, height: 820, show: false,
    webPreferences: { partition: PARTITION, contextIsolation: true, sandbox: true, nodeIntegration: false },
  });
  try {
    await win.loadURL(HOST_ORIGIN);
    const deadline = Date.now() + 8000;
    let out = null;
    while (Date.now() < deadline) {
      out = await win.webContents.executeJavaScript("window.__readResult()");
      if (out) break;
      await new Promise((r) => setTimeout(r, 40));
    }
    if (!out) throw new Error("Timed out waiting for Space iframes");
    out.srcdocBlocked = await win.webContents.executeJavaScript("window.__checkSrcdoc()");
    process.stdout.write(JSON.stringify(out));
    win.destroy();
    app.exit(0);
  } catch (err) {
    console.error(err);
    win.destroy();
    app.exit(1);
  }
});
`);
    const { stdout } = await execFileAsync(electronBinary, [runnerPath, payloadPath], {
      timeout: 25_000,
      env: { ...process.env, ELECTRON_ENABLE_LOGGING: "0" },
    });
    return JSON.parse(stdout.trim()) as RuntimeProbeResult;
  } finally {
    rmSync(tmpDir, { recursive: true, force: true });
  }
}

async function withHeadlessChromium<T>(
  chromeBinary: string,
  handler: (req: IncomingMessage, res: ServerResponse) => void | Promise<void>,
  run: (ctx: {
    evalJS: <R>(expression: string, awaitPromise?: boolean) => Promise<R>;
    waitFor: <R>(expression: string, timeoutMs?: number, label?: string) => Promise<R>;
  }) => Promise<T>,
): Promise<T> {
  const server = createServer((req, res) => {
    void Promise.resolve(handler(req, res)).catch((err) => {
      if (!res.headersSent) res.writeHead(500);
      res.end(String(err));
    });
  });
  await new Promise<void>((resolveListen) => server.listen(0, "127.0.0.1", () => resolveListen()));
  const addr = server.address();
  if (!addr || typeof addr === "string") throw new Error("Failed to bind local server");
  const baseURL = `http://127.0.0.1:${addr.port}/`;
  const userDataDir = mkdtempSync(join(tmpdir(), "cantrip-chrome-rt-"));

  const chrome = spawn(chromeBinary, [
    "--headless=new",
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-gpu",
    "--window-size=1180,820",
    "--remote-debugging-port=0",
    `--user-data-dir=${userDataDir}`,
    baseURL,
  ], { stdio: ["ignore", "pipe", "pipe"] });

  const exited = new Promise<void>((resolveExit) => {
    chrome.once("exit", () => resolveExit());
  });

  try {
    const wsPort = await new Promise<number>((resolvePort, rejectPort) => {
      let stderr = "";
      const timer = setTimeout(() => rejectPort(new Error(`Chrome did not open DevTools port: ${stderr}`)), 10_000);
      chrome.stderr.on("data", (chunk: Buffer) => {
        stderr += chunk.toString("utf8");
        const m = stderr.match(/DevTools listening on ws:\/\/127\.0\.0\.1:(\d+)\//);
        if (m) {
          clearTimeout(timer);
          resolvePort(Number(m[1]));
        }
      });
      chrome.once("exit", (code) => {
        clearTimeout(timer);
        rejectPort(new Error(`Chrome exited early (${code}): ${stderr}`));
      });
    });

    const target = await (async () => {
      const deadline = Date.now() + 8000;
      while (Date.now() < deadline) {
        const res = await fetch(`http://127.0.0.1:${wsPort}/json/list`);
        const list = (await res.json()) as Array<{ type: string; url: string; webSocketDebuggerUrl?: string }>;
        const page = list.find((t) => t.type === "page" && t.webSocketDebuggerUrl);
        if (page) return page;
        await new Promise((r) => setTimeout(r, 40));
      }
      throw new Error("No Chromium page target found");
    })();

    const ws = new WebSocket(target.webSocketDebuggerUrl!);
    await new Promise<void>((resolveOpen, rejectOpen) => {
      ws.addEventListener("open", () => resolveOpen(), { once: true });
      ws.addEventListener("error", (e) => rejectOpen(new Error(`CDP socket error: ${String(e)}`)), { once: true });
    });

    let seq = 0;
    const pending = new Map<number, { resolve: (v: any) => void; reject: (e: Error) => void }>();
    ws.addEventListener("message", (ev) => {
      const msg = JSON.parse(String(ev.data)) as { id?: number; result?: unknown; error?: { message?: string } };
      if (typeof msg.id === "number") {
        const p = pending.get(msg.id);
        if (!p) return;
        pending.delete(msg.id);
        if (msg.error) p.reject(new Error(msg.error.message || "CDP error"));
        else p.resolve(msg.result);
      }
    });
    ws.addEventListener("close", () => {
      for (const p of pending.values()) p.reject(new Error("CDP WebSocket closed"));
      pending.clear();
    });
    const send = (method: string, cdpParams: Record<string, unknown> = {}) =>
      new Promise<any>((resolveCmd, rejectCmd) => {
        const id = ++seq;
        pending.set(id, { resolve: resolveCmd, reject: rejectCmd });
        ws.send(JSON.stringify({ id, method, params: cdpParams }));
      });
    const evalJS = async <R,>(expression: string, awaitPromise = false): Promise<R> => {
      const res = await send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise });
      if (res.exceptionDetails) {
        throw new Error(res.exceptionDetails.exception?.description || res.exceptionDetails.text || "JS evaluation failed");
      }
      return res.result.value as R;
    };
    const waitFor = async <R,>(expression: string, timeoutMs = 8000, label = expression): Promise<R> => {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        const val = await evalJS<R | null>(expression);
        if (val) return val;
        await new Promise((r) => setTimeout(r, 40));
      }
      throw new Error(`Timed out waiting for: ${label}`);
    };

    try {
      await send("Emulation.setDeviceMetricsOverride", { width: 1180, height: 820, deviceScaleFactor: 1, mobile: false });
      return await run({ evalJS, waitFor });
    } finally {
      try { ws.close(); } catch { /* ignore */ }
    }
  } finally {
    if (chrome.exitCode === null) chrome.kill("SIGTERM");
    await Promise.race([exited, new Promise((r) => setTimeout(r, 3000))]);
    if (chrome.exitCode === null) {
      chrome.kill("SIGKILL");
      await Promise.race([exited, new Promise((r) => setTimeout(r, 1000))]);
    }
    await new Promise<void>((resolveClose) => server.close(() => resolveClose()));
    try { rmSync(userDataDir, { recursive: true, force: true }); } catch { /* best effort */ }
  }
}

async function runInHeadlessChromium(
  chromeBinary: string,
  params: { combinedCSS: string; compactHTML: string; fullHTML: string; compactToken: string; fullToken: string },
): Promise<RuntimeProbeResult> {
  const registry = new SpaceFrameRegistry();
  const compact = registry.register(params.compactHTML);
  const full = registry.register(params.fullHTML);
  const { indexHTML, harnessJS } = buildHarnessDocuments({
    compactToken: params.compactToken,
    fullToken: params.fullToken,
    compactURL: compact.url,
    fullURL: full.url,
  });

  return withHeadlessChromium(
    chromeBinary,
    async (req, res) => {
      const pathname = new URL(req.url ?? "/", "http://127.0.0.1").pathname;
      const spaceRes = registry.responseFor(pathname, req.method ?? "GET");
      if (spaceRes) {
        res.writeHead(spaceRes.status, Object.fromEntries(spaceRes.headers.entries()));
        res.end(Buffer.from(await spaceRes.arrayBuffer()));
        return;
      }
      if (pathname === "/") {
        res.writeHead(200, { "content-type": "text/html; charset=utf-8", "content-security-policy": GATEWAY_CSP });
        res.end(indexHTML);
        return;
      }
      if (pathname === "/app.css") {
        res.writeHead(200, { "content-type": "text/css; charset=utf-8" });
        res.end(params.combinedCSS);
        return;
      }
      if (pathname === "/harness.js") {
        res.writeHead(200, { "content-type": "text/javascript; charset=utf-8" });
        res.end(harnessJS);
        return;
      }
      res.writeHead(404);
      res.end("Not found");
    },
    async ({ evalJS, waitFor }) => {
      const out = await waitFor<RuntimeProbeResult>(
        "window.__readResult ? window.__readResult() : null",
        8000,
        "Space iframes in Chromium",
      );
      out.srcdocBlocked = await evalJS<boolean>("window.__checkSrcdoc()", true);
      return out;
    },
  );
}

const electronBinary = findElectronBinary();
const chromiumBinary = electronBinary ? null : findChromiumBinary();

describe.skipIf(!electronBinary && !chromiumBinary)("Real Electron/Chromium Space CSP & iframe layout runtime", () => {
  it("blocks srcdoc under GATEWAY_CSP while /space-frame/<id> runs inline CSS/JS, window.cantrip bridge, sandbox isolation, and non-zero compact + full heights", async () => {
    const winRoot = resolve(__dirname, "..");
    const combinedCSS = [
      readFileSync(join(winRoot, "src/gateway/styles/app.css"), "utf8"),
      readFileSync(join(winRoot, "src/gateway/styles/phase5.css"), "utf8"),
    ].join("\n");

    const sampleDetail: SpaceDetail = {
      space: {
        id: "SP-RUNTIME-1",
        name: "Runtime Verification Space",
        accent: "#38BDF8",
        pinned: true,
      },
      bundle: {
        revision: "rev-rt-1",
        html: `<!doctype html><html><head>
          <meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-eval'">
          <style>.accent-check { color: rgb(56, 189, 248); }</style>
        </head><body>
          <div class="card">
            <h1 id="heading" class="accent-check">Runtime OK</h1>
            <div id="state-val"></div>
          </div>
        </body></html>`,
        css: ".card { border-radius: 14px; }",
        js: `
          (async function() {
            const el = document.getElementById("state-val");
            el.textContent = String(window.cantrip.state.get().count);
            const bg = getComputedStyle(document.body).backgroundColor;
            const accent = getComputedStyle(document.getElementById("heading")).color;
            let parentBlocked = false;
            try { void window.parent.document.body; } catch { parentBlocked = true; }
            let fetchBlocked = false;
            try { await fetch("/api/v1/sessions"); } catch { fetchBlocked = true; }
            let extFetchBlocked = false;
            try { await fetch("https://example.com/"); } catch { extFetchBlocked = true; }
            const updated = await window.cantrip.state.set({ count: 7 });
            const refreshed = await window.cantrip.data.refresh();
            const actionRes = await window.cantrip.action.run("act-1", "payload");
            window.cantrip.toast(JSON.stringify({
              bg,
              accent,
              parentBlocked,
              fetchBlocked,
              extFetchBlocked,
              hasGateway: typeof window.cantripGateway !== "undefined",
              layout: window.cantrip.viewport.get().layout,
              updatedCount: updated.count,
              refreshedVal: refreshed.kpis.rows[0].value,
              actionResult: actionRes.result,
            }));
          })();
        `,
      },
      state: { count: 1 },
      stateRevision: "sr-1",
      data: { kpis: { rows: [{ value: 1 }] } },
      actions: [{ id: "act-1", kind: "ask", label: "Run", confirmTitle: "Run?" }],
      refreshAfter: 15,
    };

    const compactToken = "compact-tok-1234";
    const fullToken = "full-tok-5678";
    const compactHTML = buildSpaceDocument(sampleDetail, compactToken, { width: 300, height: 420 });
    const fullHTML = buildSpaceDocument(sampleDetail, fullToken, { width: 800, height: 600 });

    const params = { combinedCSS, compactHTML, fullHTML, compactToken, fullToken };
    const result = electronBinary
      ? await runInElectron(electronBinary, params)
      : await runInHeadlessChromium(chromiumBinary!, params);

    // Control: srcdoc is blocked under strict GATEWAY_CSP.
    expect(result.srcdocBlocked).toBe(true);
    // Every postMessage from sandbox="allow-scripts" carries opaque origin "null".
    expect(result.origins.length).toBeGreaterThanOrEqual(8);
    expect(result.origins.every((o) => o === "null")).toBe(true);
    // Both compact Inspector and Full View iframes get non-zero heights from app.css + phase5.css.
    expect(result.compactRect.width).toBeGreaterThanOrEqual(200);
    expect(result.compactRect.height).toBeGreaterThanOrEqual(250);
    expect(result.fullRect.width).toBeGreaterThanOrEqual(400);
    expect(result.fullRect.height).toBeGreaterThanOrEqual(400);

    for (const mode of ["compact", "full"] as const) {
      const probe = result.results[mode];
      expect(probe.bg).toBe("rgb(13, 14, 20)");
      expect(probe.accent).toBe("rgb(56, 189, 248)");
      expect(probe.parentBlocked).toBe(true);
      expect(probe.fetchBlocked).toBe(true);
      expect(probe.extFetchBlocked).toBe(true);
      expect(probe.hasGateway).toBe(false);
      expect(probe.updatedCount).toBe(7);
      expect(probe.refreshedVal).toBe(99);
      expect(probe.actionResult).toBe("ok:act-1:payload");
    }
    expect(result.results.compact.layout).toBe("single");
    expect(result.results.full.layout).toBe("wide");
  }, 30_000);

  it.skipIf(!findChromiumBinary())("renders the real Preact InspectorPane + SpaceFullView with error/Retry recovery, /space-frame/<id> isolation, and frame disposal", async () => {
    const chrome = findChromiumBinary()!;
    const winRoot = resolve(__dirname, "..");
    const built = await esbuild({
      entryPoints: [join(winRoot, "src/gateway/main.tsx")],
      bundle: true,
      write: false,
      outdir: join(winRoot, "dist/gateway"),
      format: "esm",
      target: "chrome140",
      jsx: "automatic",
      jsxImportSource: "preact",
      loader: { ".css": "css" },
      logLevel: "silent",
    });
    const jsOut = built.outputFiles.find((f) => f.path.endsWith(".js"))?.text;
    const cssOut = built.outputFiles.find((f) => f.path.endsWith(".css"))?.text;
    if (!jsOut || !cssOut) throw new Error("esbuild did not produce JS and CSS bundles");

    const registry = new SpaceFrameRegistry();
    const registeredIDs: string[] = [];
    const disposedIDs: string[] = [];
    let sp1FailsLeft = 1;
    let sp2FailsLeft = 1;
    let sp2Requests = 0;
    let sp1State: Record<string, unknown> = { count: 1 };
    let sp1StateRev = "sr-1";
    let sp1Data: Record<string, unknown> = { kpis: { rows: [{ value: 10 }] } };

    const makeSpace1 = (): SpaceDetail => ({
      space: { id: "SP-1", name: "Budget Tracker", subtitle: "Live Spend", icon: "sparkles", accent: "#38BDF8", pinned: true, updatedAt: "2026-12-10T23:00:00Z" },
      bundle: {
        revision: "rev-1",
        html: `<div class="card"><h1 id="t">Budget</h1><div id="c"></div></div>`,
        css: `#t { color: rgb(56, 189, 248); }`,
        js: `
          (async () => {
            document.getElementById("c").textContent = String(window.cantrip.state.get().count);
            window.cantrip.toast("READY:" + getComputedStyle(document.getElementById("t")).color + ":" + window.cantrip.viewport.get().layout);
            window.addEventListener("message", async (ev) => {
              if (!ev.data || ev.data.__cmd !== true) return;
              if (ev.data.kind === "set") {
                const res = await window.cantrip.state.set({ count: 55 });
                window.cantrip.toast("SAVED:" + res.count);
              } else if (ev.data.kind === "refresh") {
                const d = await window.cantrip.data.refresh();
                window.cantrip.toast("REFRESHED:" + d.kpis.rows[0].value);
              }
            });
          })();
        `,
      },
      state: sp1State,
      stateRevision: sp1StateRev,
      data: sp1Data,
      actions: [],
      refreshAfter: 15,
    });

    const makeSpace2 = (): SpaceDetail => ({
      space: { id: "SP-2", name: "Trip Planner", subtitle: "Itinerary", icon: "airplane", accent: "#34C759", pinned: false, updatedAt: "2026-12-10T23:00:00Z" },
      bundle: {
        revision: "rev-2",
        html: `<div class="card"><h1>Trip OK</h1></div>`,
        css: "",
        js: `window.cantrip.toast("SP2_READY:" + window.cantrip.space.name);`,
      },
      state: {},
      stateRevision: "sr2-1",
      data: {},
      actions: [],
      refreshAfter: 15,
    });

    const bridgeShimJS = `
      window.__e2eToasts = [];
      window.__e2eOrigins = [];
      window.addEventListener("message", (e) => {
        if (e.data && e.data.__cantripSpace === true) {
          window.__e2eOrigins.push(e.origin);
          if (e.data.type === "toast") window.__e2eToasts.push(String(e.data.message || ""));
        }
      });
      window.cantripGateway = {
        key: "e2e-key",
        version: "0.5.0",
        platform: "win32",
        server: "Test PC",
        focused: true,
        status: { connected: true, route: "This PC (127.0.0.1:0)", message: "", server: "Test PC", connectionID: "local", isLocal: true },
        servers: [{ id: "local", name: "Test PC", isLocal: true, selected: true }],
        openSettings() {},
        openExternal() {},
        showLog() {},
        onStatus() {},
        onServers() {},
        onCommand() {},
        onActive() {},
        async registerSpaceFrame(html) {
          const r = await fetch("/__test/register-space-frame", { method: "POST", body: html });
          if (!r.ok) throw new Error(await r.text());
          return r.json();
        },
        disposeSpaceFrame(id) {
          void fetch("/__test/dispose-space-frame", { method: "POST", body: id });
        },
      };
    `;

    const appIndexHTML = `<!doctype html>
<html lang="en"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Cantrip Gateway</title><link rel="stylesheet" href="/app.css">
</head><body>
<div id="app"></div>
<script src="/bridge-shim.js"></script>
<script type="module" src="/app.js"></script>
</body></html>`;

    const readBody = (req: IncomingMessage) => new Promise<string>((resolveBody) => {
      const chunks: Buffer[] = [];
      req.on("data", (c: Buffer) => chunks.push(c));
      req.on("end", () => resolveBody(Buffer.concat(chunks).toString("utf8")));
    });

    const json = (res: ServerResponse, status: number, body: unknown) => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(JSON.stringify(body));
    };

    const outcome = await withHeadlessChromium(
      chrome,
      async (req, res) => {
        const pathname = new URL(req.url ?? "/", "http://127.0.0.1").pathname;
        const spaceRes = registry.responseFor(pathname, req.method ?? "GET");
        if (spaceRes) {
          res.writeHead(spaceRes.status, Object.fromEntries(spaceRes.headers.entries()));
          res.end(Buffer.from(await spaceRes.arrayBuffer()));
          return;
        }
        if (pathname === "/__test/register-space-frame" && req.method === "POST") {
          const html = await readBody(req);
          const reg = registry.register(html);
          registeredIDs.push(reg.id);
          json(res, 200, reg);
          return;
        }
        if (pathname === "/__test/dispose-space-frame" && req.method === "POST") {
          const id = (await readBody(req)).trim();
          if (registry.dispose(id)) disposedIDs.push(id);
          json(res, 200, { ok: true });
          return;
        }
        if (pathname === "/") {
          res.writeHead(200, { "content-type": "text/html; charset=utf-8", "content-security-policy": GATEWAY_CSP });
          res.end(appIndexHTML);
          return;
        }
        if (pathname === "/app.css") { res.writeHead(200, { "content-type": "text/css; charset=utf-8" }); res.end(cssOut); return; }
        if (pathname === "/app.js") { res.writeHead(200, { "content-type": "text/javascript; charset=utf-8" }); res.end(jsOut); return; }
        if (pathname === "/bridge-shim.js") { res.writeHead(200, { "content-type": "text/javascript; charset=utf-8" }); res.end(bridgeShimJS); return; }

        if (pathname === "/api/v1/sessions") {
          return json(res, 200, {
            sessions: [],
            home: { id: "HOME-1", title: "Cantrip Home", isCantripHome: true, historyRevision: "h1", status: "Idle" },
            homeInputs: [],
            supportsTabSections: false,
          });
        }
        if (pathname === "/api/v1/sessions/HOME-1") {
          return json(res, 200, { session: { id: "HOME-1", title: "Cantrip Home", isCantripHome: true, historyRevision: "h1", messages: [], queued: [] } });
        }
        if (pathname === "/api/v1/home/spaces") {
          return json(res, 200, { revision: "sp-rev-1", supportsSpaceActions: true, spaces: [makeSpace1().space, makeSpace2().space] });
        }
        if (pathname === "/api/v1/home/spaces/SP-1") {
          if (sp1FailsLeft > 0) { sp1FailsLeft -= 1; return json(res, 500, { error: "Space 1 temporary failure" }); }
          return json(res, 200, makeSpace1());
        }
        if (pathname === "/api/v1/home/spaces/SP-2") {
          sp2Requests += 1;
          if (sp2FailsLeft > 0) { sp2FailsLeft -= 1; return json(res, 502, { error: "Space 2 host unreachable" }); }
          return json(res, 200, makeSpace2());
        }
        if (pathname === "/api/v1/home/spaces/SP-1/state" && req.method === "POST") {
          const body = JSON.parse(await readBody(req)) as { patch?: Record<string, unknown> };
          sp1State = { ...sp1State, ...(body.patch ?? {}) };
          sp1StateRev = `sr-${Date.now()}`;
          return json(res, 200, { state: sp1State, stateRevision: sp1StateRev });
        }
        if (pathname === "/api/v1/home/spaces/SP-1/refresh" && req.method === "POST") {
          sp1Data = { kpis: { rows: [{ value: 99 }] } };
          return json(res, 200, makeSpace1());
        }
        if (pathname.startsWith("/api/v1/")) return json(res, 200, { revision: "ok", agents: [], rules: [], suggestions: [], tasks: [], artifacts: [], views: [], items: [], goals: [], decisions: [], leases: [], definitions: [] });
        res.writeHead(404);
        res.end("Not found");
      },
      async ({ evalJS, waitFor }) => {
        // 1. Open main Spaces tab (duplicate Spaces segment is removed from Inspector); verify 3 Inspector segments only.
        await waitFor<boolean>(`Boolean(document.querySelector('[data-section="spaces"]'))`, 8000, "main Spaces nav tile");
        const segIDs = await evalJS<string[]>(`Array.from(document.querySelectorAll('.inspector-seg-btn')).map((b) => b.dataset.id)`);
        expect(segIDs).toEqual(["inspector.segment.activity", "inspector.segment.live", "inspector.segment.terminal"]);
        await evalJS(`document.querySelector('[data-section="spaces"]').click()`);
        const inspErr = await waitFor<string>(
          `document.querySelector('[data-id="home.space.error"]')?.textContent?.trim() || null`,
          8000,
          "Spaces view error state",
        );

        await evalJS(`document.querySelector('[data-id="home.space.retry"]').click()`);
        const compactFrame = await waitFor<{ src: string; hasSrcDoc: boolean; sandbox: string; width: number; height: number }>(`(() => {
          const f = document.querySelector('.insp-space-preview iframe.space-iframe');
          if (!f || !f.getAttribute('src')) return null;
          const r = f.getBoundingClientRect();
          return { src: f.getAttribute('src'), hasSrcDoc: f.hasAttribute('srcdoc'), sandbox: f.getAttribute('sandbox'), width: Math.round(r.width), height: Math.round(r.height) };
        })()`, 8000, "compact Space iframe");
        const compactToast = await waitFor<string>(`window.__e2eToasts.find((t) => t.startsWith("READY:")) || null`, 8000, "compact Space READY toast");

        // 2. Expand Space 1 into SpaceFullView -> verify height, state.set, data.refresh over postMessage.
        await evalJS(`window.__e2eToasts = []; document.querySelector('.insp-space-preview-bar .insp-link-btn').click();`);
        const fullFrame = await waitFor<{ src: string; hasSrcDoc: boolean; width: number; height: number }>(`(() => {
          const f = document.querySelector('[data-id="space.full"] iframe.space-iframe');
          if (!f || !f.getAttribute('src')) return null;
          const r = f.getBoundingClientRect();
          return { src: f.getAttribute('src'), hasSrcDoc: f.hasAttribute('srcdoc'), width: Math.round(r.width), height: Math.round(r.height) };
        })()`, 8000, "full Space iframe");
        await waitFor<string>(`window.__e2eToasts.find((t) => t.startsWith("READY:")) || null`, 8000, "full Space READY toast");

        await evalJS(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __cmd: true, kind: "set" }, "*")`);
        await waitFor<boolean>(`window.__e2eToasts.includes("SAVED:55")`, 8000, "SAVED:55 toast");
        await evalJS(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __cmd: true, kind: "refresh" }, "*")`);
        await waitFor<boolean>(`window.__e2eToasts.includes("REFRESHED:99")`, 8000, "REFRESHED:99 toast");

        // 3. Return to Spaces main tab & switch to Space 2 -> fails -> verify SpaceFullView error + Retry + disposal of Space 1 full frame.
        await evalJS(`document.querySelector('[data-section="spaces"]').click()`);
        await waitFor<boolean>(`Boolean(Array.from(document.querySelectorAll('.insp-space-pill')).find((el) => el.textContent.includes('Trip Planner')))`, 8000, "Trip Planner pill");
        await evalJS(`Array.from(document.querySelectorAll('.insp-space-pill')).find((el) => el.textContent.includes('Trip Planner')).click()`);
        await waitFor<boolean>(`Boolean(document.querySelector('[data-id="home.space.error"]'))`, 8000, "Space 2 preview error");
        const beforeExpandReqs = sp2Requests;
        sp2FailsLeft = 1;
        await evalJS(`document.querySelector('.insp-space-preview-bar .insp-link-btn').click()`);
        // Wait for SpaceFullView's own mount fetch to run and fail before clicking Retry.
        const reqDeadline = Date.now() + 8000;
        while (sp2Requests <= beforeExpandReqs && Date.now() < reqDeadline) {
          await new Promise((r) => setTimeout(r, 25));
        }
        const fullErr = await waitFor<string>(
          `document.querySelector('[data-id="space.full.error"]')?.textContent?.trim() || null`,
          8000,
          "SpaceFullView error UI",
        );

        await evalJS(`window.__e2eToasts = []; document.querySelector('[data-id="space.full.retry"]').click();`);
        await waitFor<boolean>(`window.__e2eToasts.includes("SP2_READY:Trip Planner")`, 8000, "Space 2 recovery after Retry");
        const origins = await evalJS<string[]>(`window.__e2eOrigins`);
        return { inspErr, compactFrame, compactToast, fullFrame, fullErr, origins };
      },
    );

    expect(outcome.inspErr).toContain("Space 1 temporary failure");
    expect(outcome.compactFrame.src).toMatch(/^\/space-frame\/[0-9a-f]{48}$/);
    expect(outcome.compactFrame.hasSrcDoc).toBe(false);
    expect(outcome.compactFrame.sandbox).toBe("allow-scripts");
    expect(outcome.compactFrame.height).toBeGreaterThanOrEqual(250);
    expect(outcome.compactToast).toContain("rgb(56, 189, 248)");

    expect(outcome.fullFrame.src).toMatch(/^\/space-frame\/[0-9a-f]{48}$/);
    expect(outcome.fullFrame.hasSrcDoc).toBe(false);
    expect(outcome.fullFrame.height).toBeGreaterThanOrEqual(400);
    expect(sp1State.count).toBe(55);

    expect(outcome.fullErr).toContain("Space 2 host unreachable");
    expect(outcome.origins.length).toBeGreaterThan(0);
    expect(outcome.origins.every((o) => o === "null")).toBe(true);

    // Space 1's full-view frame was disposed when SpaceFullView switched to Space 2.
    const sp1FullID = outcome.fullFrame.src.slice(SPACE_FRAME_PREFIX.length);
    expect(registeredIDs).toContain(sp1FullID);
    expect(disposedIDs).toContain(sp1FullID);
    expect(registry.responseFor(outcome.fullFrame.src, "GET")?.status).toBe(404);
  }, 30_000);
});
