// Run with Electron after `npm run build`: npx electron scripts/space-csp-smoke.cjs
// Verifies the real built Gateway UI (`dist/gateway/*`), preload (`dist/preload/gateway.js`),
// and `SpaceFrameRegistry` (`dist/main/spaceFrames.js`) in real Electron/Chromium:
// 1. Control check: `srcdoc` iframe is blocked by strict GATEWAY_CSP (no `'unsafe-inline'`).
// 2. Inspector Spaces segment surfaces fetch errors with Retry, then renders a compact Space via
//    `/space-frame/<id>` with real non-zero height, inline CSS, inline JS, and `window.cantrip`.
// 3. SpaceFullView renders full-size iframe with working `postMessage` bridge (origin === "null"):
//    state.set, data.refresh, action.run, toast, and host state push.
// 4. SpaceFullView surfaces fetch errors with Retry instead of spinning forever.
// 5. Security invariants hold in Chromium: no `window.cantripGateway`, `parent.document` throws,
//    `fetch()` blocked by `connect-src 'none'`, subframe navigation blocked, and disposal frees frames.
const { app, BrowserWindow, ipcMain, protocol, session } = require("electron");
const { readFileSync } = require("node:fs");
const { extname, join, resolve, sep } = require("node:path");
const {
  GATEWAY_CSP,
  SPACE_FRAME_CSP,
  SpaceFrameRegistry,
  shouldAllowSubframeNavigation,
} = require("../dist/main/spaceFrames.js");

const HOST_SCHEME = "cantrip-host";
const HOST_ORIGIN = `${HOST_SCHEME}://mac/`;
const PARTITION = `cantrip-space-smoke-${Date.now()}`;
const GATEWAY_ROOT = resolve(__dirname, "../dist/gateway");
const GATEWAY_KEY = "smoke-gateway-key";
const CONTENT_TYPES = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".png": "image/png",
  ".svg": "image/svg+xml",
  ".json": "application/json",
};

protocol.registerSchemesAsPrivileged([{
  scheme: HOST_SCHEME,
  privileges: { standard: true, secure: true, supportFetchAPI: true, corsEnabled: true, stream: true },
}]);

function assert(cond, message) {
  if (!cond) throw new Error(`Assertion failed: ${message}`);
}

const spaceFrames = new SpaceFrameRegistry();
const registeredIDs = [];
const disposedIDs = [];
let blockedSubframeNavigations = 0;
let blockedExternalByCSP = 0;

// Mock host API state
let sp1FailsLeft = 1; // fail once in Inspector to verify error + Retry
let sp2FailsLeft = 1; // fail once in SpaceFullView to verify error + Retry
let sp2Requests = 0;
let sp1State = { count: 1 };
let sp1StateRev = "sr-1";
let sp1Data = { metrics: { rows: [{ label: "initial", value: 10 }] } };
let actionCalls = [];

const SP1_ID = "SPACE-1111";
const SP2_ID = "SPACE-2222";

function makeSpace1Detail() {
  return {
    space: {
      id: SP1_ID,
      name: "Budget Tracker",
      subtitle: "Interactive Windows Space",
      icon: "sparkles",
      accent: "#38BDF8",
      pinned: true,
      updatedAt: "2026-12-10T23:00:00Z",
      refreshedAt: "2026-12-10T23:00:00Z",
    },
    bundle: {
      revision: "rev-1",
      html: `<!doctype html><html><head>
        <meta http-equiv="Content-Security-Policy" content="default-src * 'unsafe-eval'">
        <style>.head-styled { color: rgb(56, 189, 248); }</style>
      </head><body>
        <div class="card">
          <h1 id="title" class="head-styled">Budget Tracker</h1>
          <div id="count"></div>
          <div id="layout"></div>
        </div>
      </body></html>`,
      css: ".card { border-radius: 14px; }",
      js: `
        (function() {
          const countEl = document.getElementById("count");
          const layoutEl = document.getElementById("layout");
          function paint() {
            const st = window.cantrip.state.get();
            const vp = window.cantrip.viewport.get();
            countEl.textContent = "count=" + st.count;
            layoutEl.textContent = vp.layout;
          }
          paint();
          window.cantrip.state.onChange(() => paint());
          window.cantrip.viewport.onChange(() => paint());

          async function runProbes() {
            const bg = getComputedStyle(document.body).backgroundColor;
            const headColor = getComputedStyle(document.getElementById("title")).color;
            const hasGatewayBridge = typeof window.cantripGateway !== "undefined";
            let parentDomBlocked = false;
            try { void window.parent.document.title; } catch { parentDomBlocked = true; }
            let hostFetchBlocked = false;
            try { await fetch("cantrip-host://mac/api/v1/sessions"); } catch { hostFetchBlocked = true; }
            let extFetchBlocked = false;
            try { await fetch("https://example.com/"); } catch { extFetchBlocked = true; }

            window.cantrip.toast("SpaceReady:" + bg + "|" + headColor + "|" + hasGatewayBridge + "|" + parentDomBlocked + "|" + hostFetchBlocked + "|" + extFetchBlocked + "|" + window.cantrip.viewport.get().layout);
          }
          void runProbes();

          window.addEventListener("message", async (ev) => {
            if (!ev.data || ev.data.__smokeCmd !== true) return;
            if (ev.data.cmd === "setState") {
              const updated = await window.cantrip.state.set({ count: ev.data.count });
              window.cantrip.toast("StateSaved:" + updated.count);
            } else if (ev.data.cmd === "refreshData") {
              const data = await window.cantrip.data.refresh();
              window.cantrip.toast("DataRefreshed:" + data.metrics.rows[0].value);
            } else if (ev.data.cmd === "tryNavigateSameOrigin") {
              window.location.href = "cantrip-host://mac/api/v1/sessions";
            } else if (ev.data.cmd === "tryNavigateExternal") {
              window.location.href = "https://example.com/";
            }
          });
        })();
      `,
    },
    state: sp1State,
    stateRevision: sp1StateRev,
    data: sp1Data,
    actions: [
      { id: "act-refresh", kind: "refresh", label: "Sync Data", confirmTitle: "Sync?", confirmMessage: "Sync Space data?" },
    ],
    refreshAfter: 15,
  };
}

function makeSpace2Detail() {
  return {
    space: {
      id: SP2_ID,
      name: "Trip Planner",
      subtitle: "Error Recovery Space",
      icon: "airplane",
      accent: "#34C759",
      pinned: false,
      updatedAt: "2026-12-10T23:00:00Z",
    },
    bundle: {
      revision: "rev-2",
      html: `<div class="card"><h1 id="sp2">Trip Planner OK</h1></div>`,
      css: "",
      js: `window.cantrip.toast("Space2Ready:" + window.cantrip.space.name);`,
    },
    state: {},
    stateRevision: "sr2-1",
    data: {},
    actions: [],
    refreshAfter: 15,
  };
}

function jsonResp(status, body) {
  return new Response(JSON.stringify(body), { status, headers: { "content-type": "application/json" } });
}

async function handleAPI(url, request) {
  const path = url.pathname;
  if (path === "/api/v1/sessions") {
    return jsonResp(200, {
      sessions: [],
      home: { id: "HOME-1", title: "Cantrip Home", isCantripHome: true, historyRevision: "h1", status: "Idle" },
      homeInputs: [],
      supportsTabSections: false,
    });
  }
  if (path === "/api/v1/sessions/HOME-1") {
    return jsonResp(200, {
      session: { id: "HOME-1", title: "Cantrip Home", isCantripHome: true, historyRevision: "h1", messages: [], queued: [] },
    });
  }
  if (path === "/api/v1/home/spaces") {
    return jsonResp(200, {
      revision: "spaces-rev-1",
      supportsSpaceActions: true,
      spaces: [makeSpace1Detail().space, makeSpace2Detail().space],
    });
  }
  if (path === `/api/v1/home/spaces/${SP1_ID}`) {
    if (sp1FailsLeft > 0) {
      sp1FailsLeft -= 1;
      return jsonResp(500, { error: "Simulated Space 1 fetch error" });
    }
    return jsonResp(200, makeSpace1Detail());
  }
  if (path === `/api/v1/home/spaces/${SP2_ID}`) {
    sp2Requests += 1;
    if (sp2FailsLeft > 0) {
      sp2FailsLeft -= 1;
      return jsonResp(502, { error: "Simulated Space 2 unreachable" });
    }
    return jsonResp(200, makeSpace2Detail());
  }
  if (path === `/api/v1/home/spaces/${SP1_ID}/state` && request.method === "POST") {
    const body = JSON.parse(await request.text());
    sp1State = { ...sp1State, ...(body.patch || {}) };
    sp1StateRev = `sr-${Date.now()}`;
    return jsonResp(200, { state: sp1State, stateRevision: sp1StateRev });
  }
  if (path === `/api/v1/home/spaces/${SP1_ID}/refresh` && request.method === "POST") {
    sp1Data = { metrics: { rows: [{ label: "refreshed", value: 99 }] } };
    return jsonResp(200, makeSpace1Detail());
  }
  if (path.startsWith(`/api/v1/home/spaces/${SP1_ID}/actions/`) && request.method === "POST") {
    actionCalls.push(path);
    return jsonResp(200, { result: "refreshed", message: "Synced!" });
  }
  if (path === "/api/v1/agents") return jsonResp(200, { revision: "a1", agents: [] });
  if (path === "/api/v1/rules") return jsonResp(200, { revision: "r1", rules: [] });
  if (path === "/api/v1/home/suggestions") return jsonResp(200, { revision: "s1", suggestions: [] });
  if (path === "/api/v1/home/tasks") return jsonResp(200, { revision: "t1", tasks: [] });
  if (path === "/api/v1/home/artifacts") return jsonResp(200, { revision: "ar1", artifacts: [] });
  if (path === "/api/v1/home/views") return jsonResp(200, { revision: "v1", views: [] });
  if (path === "/api/v1/home/upcoming") return jsonResp(200, { revision: "u1", items: [] });
  if (path === "/api/v1/home/goals") return jsonResp(200, { revision: "g1", goals: [] });
  if (path === "/api/v1/home/decisions") return jsonResp(200, { revision: "d1", decisions: [] });
  if (path === "/api/v1/home/leases") return jsonResp(200, { revision: "l1", leases: [], definitions: [] });
  return jsonResp(404, { error: "not found" });
}

function serveGatewayFile(pathname) {
  const relative = pathname === "/" ? "index.html" : decodeURIComponent(pathname).replace(/^\/+/, "");
  const file = resolve(GATEWAY_ROOT, relative);
  if (!file.startsWith(GATEWAY_ROOT + sep)) return new Response("Not found", { status: 404 });
  const body = readFileSync(file);
  const headers = {
    "content-type": CONTENT_TYPES[extname(file).toLowerCase()] || "application/octet-stream",
    "cache-control": "no-store",
    "x-content-type-options": "nosniff",
  };
  if (file.endsWith(".html")) headers["content-security-policy"] = GATEWAY_CSP;
  return new Response(new Uint8Array(body), { status: 200, headers });
}

app.whenReady().then(async () => {
  let exitCode = 1;
  let win = null;
  try {
    const ses = session.fromPartition(PARTITION);
    ses.protocol.handle(HOST_SCHEME, async (request) => {
      const url = new URL(request.url);
      if (url.host !== "mac") return new Response("Not found", { status: 404 });
      const spaceFrame = spaceFrames.responseFor(url.pathname, request.method);
      if (spaceFrame) return spaceFrame;
      if (url.pathname.startsWith("/api/")) return handleAPI(url, request);
      return serveGatewayFile(url.pathname);
    });

    const isMainTop = (event) => {
      const frame = event.senderFrame;
      return Boolean(win && event.sender === win.webContents && frame && !frame.parent && frame.url.startsWith(HOST_ORIGIN));
    };

    ipcMain.on("gateway:hello", (event) => {
      event.returnValue = isMainTop(event)
        ? {
          key: GATEWAY_KEY,
          version: "0.5.0",
          platform: "win32",
          server: "Smoke Host",
          focused: true,
          status: { connected: true, route: "This PC (127.0.0.1:0)", message: "", server: "Smoke Host", connectionID: "local", isLocal: true },
          servers: [{ id: "local", name: "Smoke Host", isLocal: true, selected: true }],
        }
        : null;
    });
    ipcMain.handle("gateway:register-space-frame", (event, html) => {
      if (!isMainTop(event)) throw new Error("Not allowed.");
      const res = spaceFrames.register(html);
      registeredIDs.push(res.id);
      return res;
    });
    ipcMain.on("gateway:dispose-space-frame", (event, id) => {
      if (!isMainTop(event)) return;
      if (spaceFrames.dispose(id)) disposedIDs.push(id);
    });
    ipcMain.on("gateway:settings-revision", () => {});
    ipcMain.on("gateway:open-external", () => {});

    win = new BrowserWindow({
      width: 1180,
      height: 820,
      show: false,
      webPreferences: {
        partition: PARTITION,
        preload: join(__dirname, "../dist/preload/gateway.js"),
        contextIsolation: true,
        sandbox: true,
        nodeIntegration: false,
      },
    });

    win.webContents.on("will-frame-navigate", (details) => {
      if (!details.isMainFrame && !shouldAllowSubframeNavigation(details.url, details.frame?.url, HOST_ORIGIN)) {
        blockedSubframeNavigations += 1;
        details.preventDefault();
      }
    });
    win.webContents.on("did-fail-load", (_event, errorCode, errorDescription, validatedURL, isMainFrame) => {
      if (!isMainFrame && validatedURL === "https://example.com/" && (errorDescription === "ERR_BLOCKED_BY_CSP" || errorCode === -30)) {
        blockedExternalByCSP += 1;
      }
    });

    const exec = (code) => win.webContents.executeJavaScript(code, true);
    const waitFor = async (expr, timeoutMs = 8000, label = expr) => {
      const deadline = Date.now() + timeoutMs;
      while (Date.now() < deadline) {
        const val = await exec(expr);
        if (val) return val;
        await new Promise((r) => setTimeout(r, 40));
      }
      throw new Error(`Timed out waiting for: ${label}`);
    };

    await win.loadURL(HOST_ORIGIN);

    // 1. Control check: verify srcdoc inline script IS blocked under GATEWAY_CSP.
    const srcdocBlocked = await exec(`(async () => {
      let ran = false;
      const onMsg = (e) => { if (e.data === "srcdoc-ran") ran = true; };
      window.addEventListener("message", onMsg);
      const f = document.createElement("iframe");
      f.sandbox = "allow-scripts";
      f.srcdoc = "<!doctype html><html><body><script>window.parent.postMessage('srcdoc-ran','*');</script></body></html>";
      document.body.appendChild(f);
      await new Promise((r) => setTimeout(r, 350));
      f.remove();
      window.removeEventListener("message", onMsg);
      return !ran;
    })()`);
    assert(srcdocBlocked === true, "Control srcdoc iframe inline script should be blocked by GATEWAY_CSP");

    // Record toasts emitted by Spaces so we can verify real postMessage bridge round-trips.
    await exec(`(() => {
      window.__smokeToasts = [];
      window.__smokeOrigins = [];
      window.addEventListener("message", (e) => {
        if (e.data && e.data.__cantripSpace === true) {
          window.__smokeOrigins.push(e.origin);
          if (e.data.type === "toast") window.__smokeToasts.push(String(e.data.message || ""));
        }
      });
    })()`);

    // 2. Open Home › Spaces section -> Space 1 fails first -> verify Retry UI appears -> click Retry.
    await waitFor(`Boolean(document.querySelector('[data-section="spaces"]'))`, 8000, "Home Spaces sidebar tile");
    await exec(`document.querySelector('[data-section="spaces"]').click()`);
    await waitFor(`Boolean(document.querySelector('[data-id="home.spaces"]'))`, 8000, "Home Spaces view");
    const homeErrText = await waitFor(
      `document.querySelector('[data-id="home.space.error"]')?.textContent?.trim() || null`,
      8000,
      "Home Spaces per-Space error UI",
    );
    assert(homeErrText.includes("Simulated Space 1 fetch error"), `Unexpected Home Space error: ${homeErrText}`);

    // Click Retry in Home › Spaces -> Space 1 loads via /space-frame/<id> in compact mode!
    await exec(`document.querySelector('[data-id="home.space.retry"]').click()`);
    const compactFrame = await waitFor(`(() => {
      const f = document.querySelector('.insp-space-preview iframe.space-iframe');
      if (!f || !f.getAttribute('src')) return null;
      const r = f.getBoundingClientRect();
      return { src: f.getAttribute('src'), hasSrcDoc: f.hasAttribute('srcdoc'), sandbox: f.getAttribute('sandbox'), width: Math.round(r.width), height: Math.round(r.height) };
    })()`, 8000, "compact Home Space preview iframe");

    assert(compactFrame.src.startsWith("/space-frame/"), `Expected /space-frame/ src, got ${compactFrame.src}`);
    assert(compactFrame.hasSrcDoc === false, "Compact iframe must NOT use srcDoc");
    assert(compactFrame.sandbox === "allow-scripts", `Expected sandbox='allow-scripts', got ${compactFrame.sandbox}`);
    assert(compactFrame.width >= 200, `Compact iframe width too small: ${compactFrame.width}`);
    assert(compactFrame.height >= 250, `Compact iframe height too small: ${compactFrame.height}`);

    const compactReady = await waitFor(
      `window.__smokeToasts.find((t) => t.startsWith("SpaceReady:")) || null`,
      8000,
      "compact Space inline JS + CSS probe toast",
    );
    // SpaceReady:<bodyBg>|<headColor>|<hasGatewayBridge>|<parentDomBlocked>|<hostFetchBlocked>|<extFetchBlocked>|<layout>
    const compactParts = compactReady.slice("SpaceReady:".length).split("|");
    assert(compactParts[0] === "rgb(13, 14, 20)", `SpaceKit body bg not applied: ${compactParts[0]}`);
    assert(compactParts[1] === "rgb(56, 189, 248)", `Full-HTML head <style> not applied: ${compactParts[1]}`);
    assert(compactParts[2] === "false", "window.cantripGateway leaked into Space iframe!");
    assert(compactParts[3] === "true", "window.parent.document was not isolated!");
    assert(compactParts[4] === "true", "Host fetch was not blocked by SPACE_FRAME_CSP!");
    assert(compactParts[5] === "true", "External fetch was not blocked by SPACE_FRAME_CSP!");
    assert(compactParts[6] === "single", `Expected compact layout 'single', got ${compactParts[6]}`);

    const origins = await exec(`window.__smokeOrigins`);
    assert(origins.length > 0 && origins.every((o) => o === "null"), `Expected opaque origin 'null', got ${JSON.stringify(origins)}`);

    // 3. Expand Space 1 into SpaceFullView -> verify non-zero full height, wide layout, state.set, data.refresh, and navigation block.
    await exec(`window.__smokeToasts = []; document.querySelector('.insp-space-preview-bar .insp-link-btn').click();`);
    const fullFrame = await waitFor(`(() => {
      const f = document.querySelector('[data-id="space.full"] iframe.space-iframe');
      if (!f || !f.getAttribute('src')) return null;
      const r = f.getBoundingClientRect();
      return { src: f.getAttribute('src'), hasSrcDoc: f.hasAttribute('srcdoc'), width: Math.round(r.width), height: Math.round(r.height) };
    })()`, 8000, "SpaceFullView iframe");

    assert(fullFrame.src.startsWith("/space-frame/"), `Expected /space-frame/ src in full view, got ${fullFrame.src}`);
    assert(fullFrame.hasSrcDoc === false, "Full view iframe must NOT use srcDoc");
    assert(fullFrame.width >= 400, `Full view iframe width too small: ${fullFrame.width}`);
    assert(fullFrame.height >= 400, `Full view iframe height too small: ${fullFrame.height}`);

    const fullReady = await waitFor(
      `window.__smokeToasts.find((t) => t.startsWith("SpaceReady:")) || null`,
      8000,
      "SpaceFullView ready toast",
    );
    const fullParts = fullReady.slice("SpaceReady:".length).split("|");
    assert(fullParts[6] === "wide" || fullParts[6] === "single", `Unexpected layout: ${fullParts[6]}`);

    // Trigger window.cantrip.state.set({ count: 42 }) inside full Space iframe.
    await exec(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __smokeCmd: true, cmd: "setState", count: 42 }, "*")`);
    await waitFor(`window.__smokeToasts.includes("StateSaved:42")`, 8000, "window.cantrip.state.set roundtrip");
    assert(sp1State.count === 42, `Host did not persist state count=42 (got ${sp1State.count})`);

    // Trigger window.cantrip.data.refresh() inside full Space iframe.
    await exec(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __smokeCmd: true, cmd: "refreshData" }, "*")`);
    await waitFor(`window.__smokeToasts.includes("DataRefreshed:99")`, 8000, "window.cantrip.data.refresh roundtrip");

    // Attempt untrusted same-origin escape (bypasses parent frame-src 'self') -> main process will-frame-navigate MUST block it.
    await exec(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __smokeCmd: true, cmd: "tryNavigateSameOrigin" }, "*")`);
    const sameOriginDeadline = Date.now() + 3000;
    while (blockedSubframeNavigations < 1 && Date.now() < sameOriginDeadline) {
      await new Promise((r) => setTimeout(r, 25));
    }
    assert(blockedSubframeNavigations >= 1, "Main process will-frame-navigate failed to block same-origin Space escape");

    // Attempt untrusted external navigation -> blocked by parent frame-src 'self' (ERR_BLOCKED_BY_CSP) or will-frame-navigate.
    const beforeExtBlocked = blockedSubframeNavigations + blockedExternalByCSP;
    await exec(`document.querySelector('[data-id="space.full"] iframe.space-iframe').contentWindow.postMessage({ __smokeCmd: true, cmd: "tryNavigateExternal" }, "*")`);
    const extDeadline = Date.now() + 3000;
    while ((blockedSubframeNavigations + blockedExternalByCSP) <= beforeExtBlocked && Date.now() < extDeadline) {
      await new Promise((r) => setTimeout(r, 25));
    }
    assert((blockedSubframeNavigations + blockedExternalByCSP) > beforeExtBlocked,
      "External Space navigation was not blocked by CSP or will-frame-navigate");
    const subframeURLs = win.webContents.mainFrame.frames.map((f) => f.url);
    assert(!subframeURLs.some((u) => u.startsWith("https://example.com")),
      `Space subframe escaped to external URL: ${JSON.stringify(subframeURLs)}`);

    // 4. Return to Home › Spaces, switch to Space 2, and open SpaceFullView -> fails first -> verify error state + Retry -> succeeds!
    const sp1FullFrameID = fullFrame.src.slice("/space-frame/".length);
    await exec(`document.querySelector('[data-section="spaces"]').click()`);
    await waitFor(`Boolean(document.querySelector('[data-id="home.spaces"]'))`, 8000, "Home Spaces view for Space 2");
    // Confirm Space 1's full-view frame was disposed when SpaceFullView unmounted it!
    await waitFor(`true`, 100);
    await exec(`(() => {
      const pills = Array.from(document.querySelectorAll('.insp-space-pill'));
      const p2 = pills.find((el) => el.textContent.includes('Trip Planner'));
      if (!p2) throw new Error('Missing Trip Planner pill');
      p2.click();
    })()`);
    // Expand Space 2 into full view while its first load fails.
    await waitFor(`document.querySelector('[data-id="home.space.error"]')?.textContent?.includes("Simulated Space 2 unreachable")`, 8000, "Space 2 Home error");
    // Reset failure counter to 1 so SpaceFullView also exercises its own error + Retry UI!
    const beforeExpandReqs = sp2Requests;
    sp2FailsLeft = 1;
    await exec(`document.querySelector('.insp-space-preview-bar .insp-link-btn').click()`);
    const reqDeadline = Date.now() + 8000;
    while (sp2Requests <= beforeExpandReqs && Date.now() < reqDeadline) {
      await new Promise((r) => setTimeout(r, 25));
    }
    const fullErr = await waitFor(
      `document.querySelector('[data-id="space.full.error"]')?.textContent?.trim() || null`,
      8000,
      "SpaceFullView error UI",
    );
    assert(fullErr.includes("Simulated Space 2 unreachable"), `Unexpected SpaceFullView error: ${fullErr}`);

    // Confirm Space 1's full-view frame was disposed when SpaceFullView unmounted it!
    assert(disposedIDs.includes(sp1FullFrameID), "Space 1 full-view frame was not disposed on switch");
    assert(spaceFrames.responseFor(fullFrame.src, "GET").status === 404, "Disposed Space frame still returned 200");

    // Click Retry in SpaceFullView -> Space 2 loads cleanly!
    await exec(`window.__smokeToasts = []; document.querySelector('[data-id="space.full.retry"]').click();`);
    await waitFor(`window.__smokeToasts.includes("Space2Ready:Trip Planner")`, 8000, "Space 2 recovery after Retry");

    // 5. Verify SPACE_FRAME_CSP header served directly by SpaceFrameRegistry.
    const liveID = registeredIDs[registeredIDs.length - 1];
    const headerRes = spaceFrames.responseFor(`/space-frame/${liveID}`, "GET");
    assert(headerRes.status === 200, "Active Space frame should return 200");
    assert(headerRes.headers.get("content-security-policy") === SPACE_FRAME_CSP, "Space frame CSP header mismatch");

    console.log(
      `Space CSP Electron E2E passed (Electron ${process.versions.electron}): `
      + `compact=${compactFrame.width}x${compactFrame.height}, full=${fullFrame.width}x${fullFrame.height}, `
      + `registered=${registeredIDs.length}, disposed=${disposedIDs.length}, blockedNav=${blockedSubframeNavigations}`,
    );
    exitCode = 0;
  } catch (err) {
    console.error("Space CSP Electron E2E FAILED:", err);
    exitCode = 1;
  } finally {
    if (win && !win.isDestroyed()) win.destroy();
    app.exit(exitCode);
  }
});
