// Hardened offline Space runtime builder — mirrors CantripSpaceKit.swift for Windows Electron iframes.
// Runs inside `<iframe sandbox="allow-scripts">` (opaque null origin, NO allow-same-origin, NO outbound network).
import type { SpaceDetail } from "../../api/agentsAndSpaces";

const HEX_RE = /^#[0-9a-f]{6}$/i;

export const SPACE_OFFLINE_CSP = [
  "default-src 'none'",
  "script-src 'unsafe-inline'",
  "style-src 'unsafe-inline'",
  "img-src data:",
  "font-src data:",
  "connect-src 'none'",
  "frame-src 'none'",
  "object-src 'none'",
  "base-uri 'none'",
  "form-action 'none'",
].join("; ");

export function sanitizeAccentHex(hex?: string | null): string {
  const s = (hex ?? "").trim();
  return HEX_RE.test(s) ? s.toUpperCase() : "#4C9DFF";
}

export function escapeHTML(text: string): string {
  return text
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

/** Escapes JSON for safe inline embedding inside `<script>` tags (prevents `</script>` breakouts and U+2028/U+2029). */
export function safeInlineJSON(value: unknown): string {
  return JSON.stringify(value ?? {})
    .replace(/</g, "\\u003c")
    .replace(/>/g, "\\u003e")
    .replace(/&/g, "\\u0026")
    .replace(/\u2028/g, "\\u2028")
    .replace(/\u2029/g, "\\u2029");
}

/** Neutralizes `</style` and `</script` closing tags inside untrusted CSS/JS blocks before inlining. */
function escapeTagClose(code: string, tag: "style" | "script"): string {
  const re = new RegExp(`</${tag}`, "gi");
  return code.replace(re, `<\\/${tag}`);
}

/** Strict URL validation for external links clicked inside or returned from a Space. */
export function isSafeSpaceLink(raw: string): boolean {
  try {
    const u = new URL(raw);
    if (u.protocol === "https:" || u.protocol === "http:") {
      return Boolean(u.hostname) && !u.username && !u.password;
    }
    if (u.protocol === "mailto:") return raw.slice("mailto:".length).trim().length > 0;
    return false;
  } catch {
    return false;
  }
}

/** Matches a Space-ready callout in a Home reply (e.g. `Space ready: **My Dashboard**`) to a known Space. */
export function matchMentionedSpace<T extends { name: string }>(text: string, spaces: T[]): T | null {
  if (!text || !spaces.length) return null;
  const match = text.match(/Space\s+(?:ready|updated|created):\s*\*\*([^*\n]{1,100})\*\*/i);
  if (!match) return null;
  const name = match[1].trim().toLowerCase();
  return spaces.find((s) => s.name.trim().toLowerCase() === name) ?? null;
}

export function spaceKitCSS(accentHex: string): string {
  const accent = sanitizeAccentHex(accentHex);
  return `
:root {
  color-scheme: dark;
  --bg: #0D0E14;
  --surface: #171923;
  --surface-2: #202332;
  --text: #F5F6FA;
  --muted: #9BA1B4;
  --border: rgba(255,255,255,0.11);
  --accent: ${accent};
  --positive: #34C759;
  --warning: #FFCC00;
  --danger: #FF5B69;
  --radius: 14px;
  --radius-sm: 10px;
  --font: "Segoe UI Variable Text", "Segoe UI", system-ui, -apple-system, sans-serif;
  --mono: "Cascadia Mono", Consolas, ui-monospace, monospace;
  --space-pad-x: clamp(12px, 3vw, 20px);
  --space-pad-y: clamp(12px, 2vh, 18px);
  --space-gap: clamp(10px, 2vw, 14px);
}
* { box-sizing: border-box; }
html { width: 100%; max-width: 100%; overflow-x: hidden; background: var(--bg); }
body {
  margin: 0 auto; width: 100%; max-width: 1120px; min-height: 100%;
  overflow-x: hidden; background: var(--bg); color: var(--text);
  font-family: var(--font); font-size: 14px; line-height: 1.45;
  padding: var(--space-pad-y) var(--space-pad-x) calc(var(--space-pad-y) + 14px);
}
img, svg, canvas, video { max-width: 100%; height: auto; }
pre, code { max-width: 100%; overflow-x: auto; }
a { color: var(--accent); text-decoration: underline; text-underline-offset: 2px; }
h1, h2, h3, p { margin: 0; overflow-wrap: anywhere; }
h1 { font-size: clamp(18px, 3vw, 22px); font-weight: 700; letter-spacing: -0.02em; }
h2 { font-size: clamp(15px, 2.2vw, 17px); font-weight: 600; }
h3 { font-size: 12px; font-weight: 600; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
.stack { display: flex; flex-direction: column; gap: var(--space-gap); min-width: 0; }
.row { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; min-width: 0; }
.between { display: flex; align-items: center; justify-content: space-between; gap: 10px; min-width: 0; }
.grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(136px, 100%), 1fr)); gap: var(--space-gap); min-width: 0; }
.duo-split, .split { display: flex; flex-direction: column; gap: var(--space-gap); min-width: 0; }
.table-wrap { width: 100%; max-width: 100%; overflow-x: auto; }
table { border-collapse: collapse; max-width: 100%; }
.card { background: var(--surface); border: 1px solid var(--border); border-radius: var(--radius); padding: 14px; min-width: 0; }
.kpi { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
.kpi-value { font-size: clamp(20px, 4vw, 26px); font-weight: 600; letter-spacing: -0.02em; }
.kpi-label { font-size: 12px; color: var(--muted); }
.muted { color: var(--muted); font-size: 13px; }
.pill { display: inline-flex; align-items: center; gap: 5px; padding: 3px 9px; border-radius: 999px; font-size: 12px; font-weight: 600; background: rgba(255,255,255,0.08); color: var(--text); }
.pill.accent { background: color-mix(in srgb, var(--accent) 22%, transparent); color: var(--accent); }
.pill.positive { background: rgba(52,199,89,0.18); color: var(--positive); }
.pill.warning { background: rgba(255,204,0,0.18); color: var(--warning); }
.pill.danger { background: rgba(255,91,105,0.18); color: var(--danger); }
.btn { appearance: none; border: 1px solid var(--border); background: var(--surface-2); color: var(--text); border-radius: var(--radius-sm); padding: 8px 13px; font-size: 13px; font-weight: 600; font-family: inherit; cursor: pointer; min-height: 36px; display: inline-flex; align-items: center; justify-content: center; gap: 6px; }
.btn-primary { background: var(--accent); color: #0B0D14; border-color: transparent; }
.btn-danger { background: rgba(255,91,105,0.16); color: var(--danger); border-color: rgba(255,91,105,0.32); }
.input, select, textarea { width: 100%; background: var(--surface-2); color: var(--text); border: 1px solid var(--border); border-radius: var(--radius-sm); padding: 8px 11px; font-size: 14px; font-family: inherit; outline: none; }
.input:focus, select:focus, textarea:focus { border-color: var(--accent); }
.list { display: flex; flex-direction: column; min-width: 0; }
.list-item { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 10px 0; border-bottom: 1px solid var(--border); min-width: 0; }
.list-item:last-child { border-bottom: 0; }
input[type="checkbox"] { width: 18px; height: 18px; flex-shrink: 0; accent-color: var(--accent); }
progress, .bar { width: 100%; height: 8px; border-radius: 999px; overflow: hidden; background: rgba(255,255,255,0.10); }
.bar-fill { height: 100%; background: var(--accent); border-radius: 999px; transition: width 0.2s ease; }
`;
}

/** Builds a complete self-contained HTML document for `<iframe srcDoc={...} sandbox="allow-scripts">`. */
export function buildSpaceDocument(detail: SpaceDetail, channelToken: string, viewport: { width: number; height: number }): string {
  const title = escapeHTML(detail.space.name);
  const accent = sanitizeAccentHex(detail.space.accent);
  const layout = viewport.width >= 600 ? "wide" : "single";
  const initViewport = {
    width: Math.max(240, Math.round(viewport.width)),
    height: Math.max(200, Math.round(viewport.height)),
    device: "windows",
    posture: viewport.width >= 600 ? "unfolded" : "compact",
    orientation: viewport.width > viewport.height ? "landscape" : "portrait",
    layout,
    safeArea: { top: 0, bottom: 0, left: 0, right: 0 },
  };

  const bridgeScript = `
(function() {
  const TOKEN = ${safeInlineJSON(channelToken)};
  const sendToParent = window.parent.postMessage.bind(window.parent);
  let _state = ${safeInlineJSON(detail.state ?? {})};
  let _data = ${safeInlineJSON(detail.data ?? {})};
  let _viewport = ${safeInlineJSON(initViewport)};
  const _actions = ${safeInlineJSON(detail.actions ?? [])};
  const _stateListeners = new Set();
  const _dataListeners = new Set();
  const _viewportListeners = new Set();
  const _pending = new Map();
  let _reqCounter = 0;

  function post(type, extra) {
    try {
      const msg = { __cantripSpace: true, token: TOKEN, type };
      if (extra) {
        if ("requestId" in extra) msg.requestId = extra.requestId;
        if ("patch" in extra) msg.patch = extra.patch;
        if ("state" in extra) msg.state = extra.state;
        if ("actionId" in extra) msg.actionId = extra.actionId;
        if ("input" in extra) msg.input = extra.input;
        if ("prompt" in extra) msg.prompt = extra.prompt;
        if ("url" in extra) msg.url = extra.url;
        if ("message" in extra) msg.message = extra.message;
      }
      sendToParent(msg, "*");
    } catch (e) {}
  }

  function callNative(type, extra) {
    return new Promise((resolve, reject) => {
      const id = "r" + (++_reqCounter);
      _pending.set(id, { resolve, reject });
      const payload = extra ? { ...extra, requestId: id } : { requestId: id };
      post(type, payload);
    });
  }

  function applyViewport(vp) {
    if (!vp || typeof vp !== "object") return;
    const root = document.documentElement;
    root.dataset.device = String(vp.device || "windows");
    root.dataset.posture = String(vp.posture || "compact");
    root.dataset.orientation = String(vp.orientation || "portrait");
    root.dataset.layout = String(vp.layout || "single");
  }

  window.addEventListener("message", (event) => {
    const msg = event.data;
    if (!msg || msg.__cantripSpaceHost !== true || msg.token !== TOKEN) return;
    if (msg.type === "resolve") {
      const p = _pending.get(msg.requestId);
      if (!p) return;
      _pending.delete(msg.requestId);
      if (msg.ok) p.resolve(msg.value); else p.reject(new Error(String(msg.value || "Action failed")));
    } else if (msg.type === "state") {
      _state = msg.state || {};
      _stateListeners.forEach((fn) => { try { fn(_state); } catch (e) {} });
    } else if (msg.type === "data") {
      _data = msg.data || {};
      _dataListeners.forEach((fn) => { try { fn(_data); } catch (e) {} });
    } else if (msg.type === "viewport") {
      _viewport = msg.viewport || _viewport;
      applyViewport(_viewport);
      const copy = JSON.parse(JSON.stringify(_viewport));
      _viewportListeners.forEach((fn) => { try { fn(copy); } catch (e) {} });
    }
  });

  document.addEventListener("click", (ev) => {
    if (!ev.isTrusted) return;
    const a = ev.target && ev.target.closest ? ev.target.closest("a[href]") : null;
    if (!a) return;
    const href = a.getAttribute("href");
    if (!href || href.startsWith("#")) return;
    ev.preventDefault();
    post("link.open", { url: href });
  });

  window.cantrip = Object.freeze({
    space: Object.freeze({ id: ${safeInlineJSON(detail.space.id)}, name: ${safeInlineJSON(detail.space.name)} }),
    actions: _actions,
    viewport: Object.freeze({
      get() { return JSON.parse(JSON.stringify(_viewport)); },
      onChange(fn) { if (typeof fn === "function") _viewportListeners.add(fn); return () => _viewportListeners.delete(fn); },
      refit() {}
    }),
    state: Object.freeze({
      get() { return JSON.parse(JSON.stringify(_state)); },
      set(patch) {
        if (!patch || typeof patch !== "object") return Promise.resolve(_state);
        Object.keys(patch).forEach((k) => {
          if (k === "__proto__" || k === "constructor" || k === "prototype") return;
          if (patch[k] === null || patch[k] === undefined) delete _state[k];
          else _state[k] = patch[k];
        });
        _stateListeners.forEach((fn) => { try { fn(_state); } catch (e) {} });
        return callNative("state.set", { patch });
      },
      replace(next) {
        _state = next && typeof next === "object" ? JSON.parse(JSON.stringify(next)) : {};
        _stateListeners.forEach((fn) => { try { fn(_state); } catch (e) {} });
        return callNative("state.replace", { state: _state });
      },
      onChange(fn) { if (typeof fn === "function") _stateListeners.add(fn); return () => _stateListeners.delete(fn); }
    }),
    data: Object.freeze({
      get(name) { return name ? (_data[name] || { rows: [] }) : _data; },
      refresh() { return callNative("data.refresh", {}); },
      onChange(fn) { if (typeof fn === "function") _dataListeners.add(fn); return () => _dataListeners.delete(fn); }
    }),
    action: Object.freeze({
      run(actionId, input) { return callNative("action.run", { actionId, input: input || "" }); }
    }),
    chat: Object.freeze({
      ask(prompt) { return callNative("chat.ask", { prompt: String(prompt || "") }); }
    }),
    haptics: Object.freeze({ impact() {}, notify() {} }),
    toast(message) { post("toast", { message: String(message || "") }); }
  });
  applyViewport(_viewport);
})();
`;

  const userCSS = escapeTagClose(detail.bundle?.css ?? "", "style");
  const userJS = escapeTagClose(detail.bundle?.js ?? "", "script");
  const userHTML = detail.bundle?.html ?? "";

  return `<!doctype html>
<html lang="en" data-device="windows" data-posture="${initViewport.posture}" data-layout="${layout}">
<head>
<meta charset="utf-8" />
<meta http-equiv="Content-Security-Policy" content="${SPACE_OFFLINE_CSP}" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>${title}</title>
<style>${spaceKitCSS(accent)}</style>
${userCSS ? `<style>${userCSS}</style>` : ""}
<script>${bridgeScript}</script>
</head>
<body>
${userHTML}
${userJS ? `<script>${userJS}</script>` : ""}
</body>
</html>`;
}
