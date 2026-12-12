import Foundation

extension RemoteControlServer {
    /// Dedicated Familiar Atmosphere Web App served at `GET /familiar`.
    /// Shares the browser's paired Cantrip token in localStorage (`cantrip_remote_token`) so paired
    /// devices open Familiar seamlessly with zero re-pairing while keeping Cantrip's dev UI separate.
    static let familiarWebApp: String = #"""
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>Familiar · Atmosphere</title>
<style>
:root {
  --bg: #0c1020;
  --glass: rgba(24, 30, 54, 0.76);
  --glass-elev: rgba(31, 39, 68, 0.88);
  --dock: rgba(21, 27, 48, 0.92);
  --border: rgba(255, 255, 255, 0.12);
  --divider: rgba(255, 255, 255, 0.08);
  --text: #f4f7ff;
  --secondary: #b7c2df;
  --muted: #8b97b9;
  --violet: #a855f7;
  --violet-pill: rgba(148, 74, 242, 0.30);
  --user-grad: linear-gradient(135deg, #6d28d9, #8b2fc9);
  --emerald: #3dd19e;
  --amber: #f5bd61;
  --sky: #60b8fa;
  --coral: #f58262;
  --glow-a: rgba(142, 86, 245, 0.24);
  --glow-b: rgba(42, 168, 174, 0.18);
}
@media (prefers-color-scheme: light) {
  :root {
    --bg: #f3f5fc;
    --glass: rgba(255, 255, 255, 0.84);
    --glass-elev: rgba(255, 255, 255, 0.95);
    --dock: rgba(255, 255, 255, 0.94);
    --border: rgba(24, 34, 68, 0.12);
    --divider: rgba(24, 34, 68, 0.08);
    --text: #13182a;
    --secondary: #4c5776;
    --muted: #525d7a;
    --violet: #6d28d9;
    --violet-pill: rgba(109, 40, 217, 0.14);
    --emerald: #0d7a56;
    --amber: #9a5804;
    --sky: #0369a1;
    --coral: #c2410c;
    --glow-a: rgba(142, 86, 245, 0.13);
    --glow-b: rgba(42, 168, 174, 0.10);
  }
}
* { box-sizing: border-box; }
html, body { height: 100%; margin: 0; font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; color: var(--text); background: var(--bg); }
body {
  background-image:
    radial-gradient(640px 480px at 8% 4%, var(--glow-a), transparent 72%),
    radial-gradient(560px 440px at 92% 8%, var(--glow-b), transparent 70%);
  background-attachment: fixed;
  overflow: hidden;
}
body[data-domain="team"] { --glow-a: rgba(164, 78, 242, 0.25); --glow-b: rgba(52, 182, 162, 0.18); }
body[data-domain="spaces"] { --glow-a: rgba(82, 144, 245, 0.24); --glow-b: rgba(148, 92, 236, 0.18); }
body[data-domain="connect"] { --glow-a: rgba(48, 184, 198, 0.24); --glow-b: rgba(138, 86, 240, 0.18); }
.hidden { display: none !important; }
button, input, select { font: inherit; color: inherit; }
.shell { display: flex; flex-direction: column; height: 100%; }
.topbar {
  display: flex; align-items: center; gap: 12px; padding: 10px 18px;
  border-bottom: 1px solid var(--divider); backdrop-filter: blur(20px); -webkit-backdrop-filter: blur(20px);
}
.brand { display: flex; align-items: center; gap: 10px; min-width: 0; }
.brand-title { font-weight: 700; font-size: 15px; line-height: 1.2; }
.brand-sub { font-size: 11.5px; color: var(--secondary); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.pill-bar {
  margin: 0 auto; display: flex; gap: 4px; padding: 4px; border-radius: 999px;
  background: var(--dock); border: 1px solid var(--border);
}
.pill-btn {
  border: 0; background: transparent; color: var(--secondary); padding: 7px 14px; border-radius: 999px;
  font-size: 13px; font-weight: 600; cursor: pointer; display: inline-flex; align-items: center; gap: 6px;
}
.pill-btn.active { background: var(--violet-pill); color: var(--text); }
.top-actions { display: flex; align-items: center; gap: 8px; }
.chip-btn {
  border: 1px solid var(--border); background: var(--glass); border-radius: 999px;
  padding: 6px 12px; font-size: 12px; font-weight: 600; cursor: pointer; color: var(--secondary);
}
.chip-btn.live { border-color: rgba(61, 209, 158, 0.4); background: rgba(61, 209, 158, 0.14); color: var(--emerald); }
.main-split { flex: 1; min-height: 0; display: flex; gap: 12px; padding: 12px 16px; }
.pane-left {
  flex: 1 1 60%; min-width: 0; display: flex; flex-direction: column;
  background: var(--glass); border: 1px solid var(--border); border-radius: 22px; overflow: hidden;
  backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
}
.pane-right {
  flex: 0 0 40%; min-width: 300px; max-width: 520px; display: flex; flex-direction: column;
  background: var(--glass); border: 1px solid var(--border); border-radius: 22px; overflow: hidden;
  backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
}
.pane-head { display: flex; align-items: center; justify-content: space-between; padding: 12px 16px; border-bottom: 1px solid var(--divider); }
.scroll-area { flex: 1; overflow-y: auto; padding: 14px 16px; display: flex; flex-direction: column; gap: 12px; }
.composer {
  display: flex; align-items: center; gap: 8px; margin: 10px 14px 12px; padding: 6px 8px 6px 14px;
  background: var(--glass-elev); border: 1px solid var(--border); border-radius: 999px;
}
.composer input { flex: 1; border: 0; background: transparent; outline: none; font-size: 14.5px; }
.send-btn {
  width: 34px; height: 34px; border-radius: 50%; border: 0; background: var(--user-grad);
  color: #fff; font-weight: 700; cursor: pointer;
}
.msg-user {
  align-self: flex-end; max-width: 78%; padding: 10px 15px; border-radius: 18px;
  background: var(--user-grad); color: #fff; font-size: 14.5px; line-height: 1.4;
}
.msg-row { display: flex; align-items: flex-end; gap: 10px; max-width: 92%; }
.msg-bubble {
  background: var(--glass-elev); border: 1px solid var(--border); border-radius: 16px;
  padding: 10px 14px; font-size: 14.5px; line-height: 1.45;
}
.msg-meta { font-size: 11px; color: var(--muted); margin-bottom: 4px; display: flex; gap: 6px; align-items: center; }
.msg-quote {
  font-size: 11.5px; color: var(--secondary); padding: 5px 9px; margin-bottom: 6px;
  border-left: 2.5px solid var(--violet); background: rgba(255, 255, 255, 0.04); border-radius: 8px;
}
.context-chip {
  margin-top: 8px; display: inline-flex; align-items: center; gap: 6px; padding: 5px 11px; border-radius: 999px;
  background: rgba(168, 85, 247, 0.16); border: 1px solid rgba(168, 85, 247, 0.36); color: var(--text);
  font-size: 12px; font-weight: 600; cursor: pointer;
}
.presence-strip {
  display: flex; align-items: center; gap: 14px; overflow-x: auto; padding: 10px 14px;
  margin: 10px 14px 4px; background: var(--glass-elev); border: 1px solid var(--border); border-radius: 18px;
}
.mascot-pill {
  display: flex; flex-direction: column; align-items: center; gap: 4px; border: 0; background: transparent;
  cursor: pointer; min-width: 56px; padding: 2px;
}
.mascot-pill.quiet { opacity: 0.5; filter: saturate(0.25); }
.mascot-ring {
  width: 44px; height: 44px; border-radius: 50%; display: grid; place-items: center;
  border: 2px solid var(--border); background: rgba(168, 85, 247, 0.16);
}
.mascot-pill.speaking .mascot-ring { width: 50px; height: 50px; border-color: var(--violet); box-shadow: 0 0 18px rgba(168, 85, 247, 0.35); }
.mascot-name { font-size: 11px; font-weight: 600; }
.mascot-state { font-size: 9.5px; color: var(--emerald); }
.mascot-pill.quiet .mascot-state { color: var(--muted); }
.widget-card {
  margin-top: 8px; padding: 13px 14px; border-radius: 16px;
  background: var(--glass-elev); border: 1px solid var(--border);
}
.stage-track { height: 6px; border-radius: 999px; background: var(--divider); overflow: hidden; margin: 10px 0 6px; }
.stage-fill { height: 100%; background: var(--user-grad); border-radius: 999px; }
.canvas-frame {
  width: 100%; min-height: 220px; border: 0; background: transparent; display: block;
}
.canvas-footer { display: flex; gap: 8px; padding: 8px 12px; border-top: 1px solid var(--divider); }
.grid-2 { display: grid; grid-template-columns: repeat(auto-fill, minmax(170px, 1fr)); gap: 10px; }
.space-tile {
  padding: 14px; border-radius: 18px; background: var(--glass-elev); border: 1px solid var(--border);
  text-align: left; cursor: pointer; display: flex; flex-direction: column; gap: 6px;
}
.space-metric { font-size: 20px; font-weight: 800; color: var(--violet); }
.connect-row {
  display: flex; align-items: center; justify-content: space-between; gap: 10px;
  padding: 12px 14px; border-radius: 16px; background: var(--glass-elev); border: 1px solid var(--border);
}
.auto-notice {
  width: 100%; border-radius: 12px; background: var(--glass-elev); border: 1px solid var(--border);
  font-size: 12.5px; color: var(--text); overflow: hidden;
}
.auto-notice.warning { border-color: rgba(251, 191, 36, 0.42); background: rgba(251, 191, 36, 0.08); }
.auto-notice > summary {
  display: flex; align-items: center; gap: 8px; padding: 8px 11px; cursor: pointer; list-style: none; min-height: 40px;
}
.auto-notice > summary::-webkit-details-marker { display: none; }
.auto-notice-title { flex: 1; min-width: 0; font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.auto-notice[open] .auto-notice-title { white-space: normal; }
.auto-notice-chip {
  flex: none; padding: 2px 7px; border-radius: 999px; font-size: 11px; font-weight: 600;
  background: rgba(255,255,255,0.08); color: var(--secondary);
}
.auto-notice-chip.success { color: var(--emerald); background: rgba(61, 209, 158, 0.14); }
.auto-notice-chip.warning { color: #fbbf24; background: rgba(251, 191, 36, 0.16); }
.auto-notice-raw {
  margin: 0; padding: 9px 11px; max-height: 240px; overflow: auto; border-top: 1px solid var(--divider);
  font: 11.5px/1.45 ui-monospace, SFMono-Regular, Menlo, monospace; white-space: pre-wrap; overflow-wrap: anywhere;
}
.health-pill {
  padding: 4px 10px; border-radius: 999px; font-size: 11.5px; font-weight: 700;
  background: rgba(61, 209, 158, 0.14); color: var(--emerald);
}
.floating-dock {
  display: none; margin: 4px 14px 10px; padding: 6px; border-radius: 999px;
  background: var(--dock); border: 1px solid var(--border); justify-content: space-around;
}
.pair-box {
  max-width: 400px; margin: 15vh auto; padding: 24px; border-radius: 22px;
  background: var(--glass-elev); border: 1px solid var(--border); text-align: center;
}
.pair-box input {
  width: 100%; padding: 10px 14px; border-radius: 12px; border: 1px solid var(--border);
  background: var(--glass); margin: 12px 0;
}
dialog {
  border: 1px solid var(--border); border-radius: 18px; background: var(--bg); color: var(--text);
  padding: 18px; max-width: 440px; width: calc(100% - 28px);
}
dialog::backdrop { background: rgba(4, 6, 14, 0.65); backdrop-filter: blur(6px); }
.field { display: flex; flex-direction: column; gap: 4px; margin-bottom: 10px; font-size: 12.5px; }
.field input, .field select { padding: 8px 10px; border-radius: 10px; border: 1px solid var(--border); background: var(--glass-elev); }
@media (max-width: 820px) {
  .pill-bar { display: none; }
  .pane-right { display: none; }
  .floating-dock { display: flex; }
  .main-split { padding: 8px 10px; }
}
</style>
</head>
<body data-domain="home">
<section id="pairScreen" class="pair-box hidden">
  <h2>Familiar · Atmosphere</h2>
  <p style="color:var(--secondary);font-size:13.5px">Enter your Cantrip Mac pairing token. It stays in this browser only.</p>
  <input id="pairToken" type="password" placeholder="Pairing token" autocomplete="off">
  <button id="pairSubmit" class="chip-btn live" style="width:100%;padding:10px">Connect</button>
  <p id="pairErr" style="color:var(--coral);font-size:12px"></p>
</section>

<div id="shell" class="shell hidden">
  <header class="topbar">
    <div class="brand">
      <div id="brandMascot"></div>
      <div>
        <div class="brand-title">Familiar</div>
        <div id="brandSub" class="brand-sub">Atmosphere · Personal &amp; Business AI OS</div>
      </div>
    </div>
    <nav class="pill-bar" aria-label="Familiar navigation">
      <button class="pill-btn active" data-tab="home">✦ Home</button>
      <button class="pill-btn" data-tab="team">◎ Team</button>
      <button class="pill-btn" data-tab="spaces">❖ Spaces</button>
      <button class="pill-btn" data-tab="connect">⬡ Connect</button>
    </nav>
    <div class="top-actions">
      <button id="splitToggle" class="chip-btn">60/40 Split</button>
      <a href="/" class="chip-btn" style="text-decoration:none">Cantrip Hub</a>
    </div>
  </header>

  <main class="main-split">
    <section id="leftPane" class="pane-left"></section>
    <aside id="rightPane" class="pane-right hidden"></aside>
  </main>

  <nav class="floating-dock" aria-label="Familiar dock">
    <button class="pill-btn active" data-tab="home">Home</button>
    <button class="pill-btn" data-tab="team">Team</button>
    <button class="pill-btn" data-tab="spaces">Spaces</button>
    <button class="pill-btn" data-tab="connect">Connect</button>
  </nav>
</div>

<dialog id="addConnDialog">
  <h3 style="margin:0 0 10px">Add Connection</h3>
  <p style="font-size:12px;color:var(--secondary);margin:0 0 12px">Secrets are stored directly in your Mac's Keychain and are never echoed back.</p>
  <div class="field"><label>Name (lowercase)</label><input id="connName" placeholder="finance-ledger"></div>
  <div class="field"><label>Type</label><select id="connKind"><option value="mcp_remote">Remote MCP Server</option><option value="api_key">API Key Service</option><option value="webhook">Webhook</option></select></div>
  <div class="field"><label>HTTPS Endpoint URL</label><input id="connURL" placeholder="https://api.example.com/mcp"></div>
  <div class="field"><label>Auth Mode</label><select id="connAuth"><option value="bearer">Bearer Token</option><option value="header">Custom Header</option><option value="oauth">OAuth Sign-In</option><option value="none">None</option></select></div>
  <div class="field"><label>Secret / API Key (Keychain)</label><input id="connSecret" type="password" autocomplete="off"></div>
  <div id="connErr" style="color:var(--coral);font-size:12px;margin-bottom:8px"></div>
  <div style="display:flex;gap:8px;justify-content:flex-end">
    <button type="button" class="chip-btn" onclick="document.getElementById('addConnDialog').close()">Cancel</button>
    <button type="button" id="connSaveBtn" class="chip-btn live">Connect</button>
  </div>
</dialog>

<script>
const TOKEN_KEY = "cantrip_remote_token";
const FAMILIAR_SESSION_ID = "F4A11A70-5A2E-4C9B-8D31-FA11A7000001";
const CSP_OFFLINE = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none';";

let token = localStorage.getItem(TOKEN_KEY) || "";
let activeTab = "home";
let familiarSession = null;
let agents = [];
let teamRooms = [];
let activeRoomID = null;
let spaces = [];
let connectData = null;
let rightPane = null; // { kind: "space" | "canvas" | "context", data }

const $ = id => document.getElementById(id);

function mascotSVG(species, size = 34) {
  const palette = { fox: "#f59e6c", owl: "#34d399", bear: "#8b5cf6", shiba: "#fb923c", otter: "#38bdf8", cat: "#c084fc", panda: "#fbbf24", bunny: "#2dd4bf", bot: "#64748b" };
  const color = palette[species] || "#f59e6c";
  return `<svg width="${size}" height="${size}" viewBox="0 0 40 40" aria-hidden="true">
    <circle cx="20" cy="20" r="19" fill="${color}" fill-opacity="0.24" stroke="${color}" stroke-width="1.6"/>
    <circle cx="13" cy="12" r="4.5" fill="${color}"/>
    <circle cx="27" cy="12" r="4.5" fill="${color}"/>
    <circle cx="20" cy="21" r="11" fill="${color}"/>
    <ellipse cx="20" cy="25" rx="7" ry="4.5" fill="#fff7ed" fill-opacity="0.9"/>
    <circle cx="16" cy="19.5" r="1.8" fill="#181a24"/>
    <circle cx="24" cy="19.5" r="1.8" fill="#181a24"/>
    <ellipse cx="20" cy="23.5" rx="2.2" ry="1.4" fill="#181a24"/>
  </svg>`;
}

function esc(s) { return String(s ?? "").replace(/[&<>"']/g, c => ({ "&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;" }[c])); }

async function api(path, opts = {}) {
  const headers = { "Authorization": `Bearer ${token}`, ...(opts.headers || {}) };
  if (opts.body && !headers["Content-Type"]) headers["Content-Type"] = "application/json";
  const res = await fetch(path, { ...opts, headers });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
  return data;
}

function setTab(tab) {
  activeTab = tab;
  document.body.dataset.domain = tab;
  document.querySelectorAll("[data-tab]").forEach(b => b.classList.toggle("active", b.dataset.tab === tab));
  renderLeft();
}

function renderCardHTML(card) {
  const header = (card.blocks || []).find(b => b.type === "header") || {};
  const stat = (card.blocks || []).find(b => b.type === "stat");
  const strip = (card.blocks || []).find(b => b.type === "strip");
  const kv = (card.blocks || []).find(b => b.type === "keyValue");
  const badges = (card.blocks || []).find(b => b.type === "badges");
  let html = `<div class="widget-card"><div style="display:flex;justify-content:space-between;align-items:center;gap:8px">
    <div><strong>${esc(header.title || card.type || "Live Widget")}</strong><div style="font-size:12px;color:var(--secondary)">${esc(header.subtitle || "")}</div></div>`;
  if (stat?.stat?.value) html += `<div style="text-align:right"><strong style="color:var(--emerald);font-size:16px">${esc(stat.stat.value)}</strong><div style="font-size:10.5px;color:var(--muted)">${esc(stat.stat.label || "")}</div></div>`;
  html += `</div>`;
  if (strip?.items?.length) {
    const activeIdx = Math.max(0, strip.items.findLastIndex(i => i.tone === "accent" || i.tone === "positive"));
    const pct = Math.max(12, Math.round((activeIdx / Math.max(1, strip.items.length - 1)) * 100));
    html += `<div class="stage-track"><div class="stage-fill" style="width:${pct}%"></div></div>
      <div style="display:flex;justify-content:space-between;font-size:10px;color:var(--muted)">${strip.items.map(i => `<span>${esc(i.label)}</span>`).join("")}</div>`;
  }
  if (badges?.badges?.length) {
    html += `<div style="display:flex;flex-wrap:wrap;gap:6px;margin-top:8px">${badges.badges.map(b => `<span class="health-pill">${esc(b.text)}</span>`).join("")}</div>`;
  }
  if (kv?.rows?.length) {
    html += `<div style="margin-top:8px;display:grid;gap:4px">${kv.rows.map(r => `<div style="display:flex;justify-content:space-between;font-size:12px"><span style="color:var(--muted)">${esc(r.key)}</span><strong>${esc(r.value)}</strong></div>`).join("")}</div>`;
  }
  html += `</div>`;
  return html;
}

function buildCanvasSrcdoc(canvas) {
  const safeCSS = String(canvas.css || "").replace(/<\/style/gi, "<\\/style");
  const safeJS = String(canvas.js || "").replace(/<\/script/gi, "<\\/script");
  return `<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${CSP_OFFLINE}"><style>:root{--atm-text:#f4f7ff;--atm-muted:#9aa6c7;--atm-accent:${esc(canvas.accent || "#a855f7")};--atm-glass:rgba(26,32,54,.72);--atm-border:rgba(255,255,255,.12)}body{margin:0;padding:12px;color:var(--atm-text);font-family:-apple-system,sans-serif;background:transparent}${safeCSS}</style></head><body>${canvas.html || ""}<script>try{${safeJS}}catch(e){}<\/script></body></html>`;
}

function renderFamiliarUserHTML(m) {
  const raw = String(m.displayText || m.text || "");
  const trimmed = raw.trim();
  const meta = m.automatedNotice;
  let kind = meta?.kind || null, title = meta?.title || "", exitCode = meta?.exitCode, timedOut = meta?.timedOut, stopped = meta?.stopped, duration = meta?.duration || "", scheduledFor = meta?.scheduledFor || "", late = meta?.late;
  if (!kind && trimmed.startsWith("(Automated:")) {
    const endIdx = trimmed.indexOf("\n\n");
    const head = endIdx >= 0 ? trimmed.slice(0, endIdx) : trimmed;
    let depth = 0, close = -1;
    for (let i = 0; i < head.length; i++) {
      if (head[i] === "(") depth++;
      else if (head[i] === ")") { depth--; if (depth === 0) { close = i; break; } }
    }
    if (close >= 11) {
      const inner = head.slice(11, close).trim().replace(/\.$/, "").trim();
      if (inner.startsWith("your wait ")) {
        kind = "wait";
        const body = inner.slice(10).trim();
        const sep = body.indexOf(" ended:");
        const rawT = sep >= 0 ? body.slice(0, sep) : body;
        const how = sep >= 0 ? body.slice(sep + 7).trim() : "";
        title = rawT.replace(/^["\u201c\u201d\s]+|["\u201c\u201d\s]+$/g, "").trim();
        const em = how.match(/exited with status (-?\d+)/);
        if (em) exitCode = Number(em[1]);
        timedOut = /deadline|timed out/i.test(how);
        stopped = !timedOut && exitCode === undefined && /without an exit status|stopped or killed/i.test(how);
        const dm = how.match(/\bafter\s+(?:about\s+)?(\d+(?:\.\d+)?\s*(?:s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)(?:\s+\d+\s*(?:s|sec|m|min|h|hr))?)\b/i);
        if (dm) duration = dm[1].trim();
      } else if (inner.startsWith("the step you scheduled for ")) {
        kind = "scheduledStep";
        const body = inner.slice(27).trim();
        const di = body.indexOf(" is due:");
        scheduledFor = di >= 0 ? body.slice(0, di).trim() : "";
        title = di >= 0 ? body.slice(di + 8).trim() : body;
        late = raw.includes("(Delivered late:") || raw.includes("(Home background runs were still running");
      } else if (inner) {
        kind = "automated";
        title = inner;
      }
    }
  }
  if (!kind) return `<div class="msg-user">${esc(raw)}</div>`;
  const tone = kind === "wait" ? (typeof exitCode === "number" ? (exitCode === 0 ? "success" : "warning") : (timedOut || stopped ? "warning" : "neutral")) : (kind === "scheduledStep" && late ? "warning" : "neutral");
  const summary = kind === "wait" ? (title ? `Automated follow-up ran after wait: ${title}` : "Automated follow-up ran after wait") : kind === "scheduledStep" ? (title ? `Automated scheduled step: ${title}` : "Automated scheduled step ran") : (title ? `Automated follow-up: ${title}` : "Automated follow-up ran");
  const chip = kind === "wait" ? (typeof exitCode === "number" ? (exitCode === 0 ? "exit 0" : `Failed · exit ${exitCode}`) : timedOut ? "Timed out" : stopped ? "Stopped" : "") : (kind === "scheduledStep" ? (late ? (scheduledFor ? `Late · ${scheduledFor}` : "Late") : scheduledFor) : "");
  return `<details class="auto-notice ${tone}"><summary><span class="auto-notice-title">${esc(summary)}</span>${chip ? `<span class="auto-notice-chip ${tone !== "neutral" ? tone : ""}">${esc(chip)}</span>` : ""}${duration ? `<span class="auto-notice-chip">${esc(duration)}</span>` : ""}<span aria-hidden="true">›</span></summary><pre class="auto-notice-raw">${esc(raw)}</pre></details>`;
}

function renderLeft() {
  const root = $("leftPane");
  if (activeTab === "home") {
    const msgs = familiarSession?.transcript || [];
    const codingHub = connectData?.codingHub;
    root.innerHTML = `<div class="pane-head"><strong>Home Concierge</strong><span style="font-size:12px;color:var(--secondary)">3-Tier Dynamic UI</span></div>
      <div id="homeScroll" class="scroll-area">
        ${msgs.length === 0 ? `<div style="text-align:center;margin:auto;color:var(--secondary)">Ask Familiar anything — plain replies stay concise; live widgets &amp; inline canvases appear automatically.</div>` : ""}
        ${msgs.map(m => {
          if (m.role === "user") return renderFamiliarUserHTML(m);
          const cards = (m.cards || []).map(renderCardHTML).join("");
          const canvases = (m.inlineCanvases || []).map((c, idx) => `
            <div class="widget-card" style="padding:0;overflow:hidden">
              <div class="pane-head" style="padding:8px 12px"><strong>${esc(c.title)}</strong><span class="health-pill">LIVE CANVAS</span></div>
              <iframe class="canvas-frame" sandbox="allow-scripts" srcdoc="${esc(buildCanvasSrcdoc(c))}" style="height:${Math.min(440, Math.max(180, c.heightHint || 260))}px"></iframe>
              <div class="canvas-footer">
                <button class="chip-btn" data-pin-canvas="${esc(m.id)}:${idx}">Pin to Pane</button>
                <button class="chip-btn live" data-save-canvas="${esc(m.id)}:${idx}">Save as Space</button>
              </div>
            </div>`).join("");
          return `<div class="msg-row">${mascotSVG("fox", 32)}<div style="flex:1;min-width:0"><div class="msg-bubble">${esc(m.displayText || m.text)}</div>${cards}${canvases}</div></div>`;
        }).join("")}
        ${codingHub?.status === "running" ? `<div class="connect-row"><div><strong>Cantrip Coding Hub · Active</strong><div style="font-size:12px;color:var(--secondary)">${esc(codingHub.summary)}</div></div><span class="health-pill">Running</span></div>` : ""}
      </div>
      <div class="composer"><input id="homeInput" placeholder="Ask Familiar anything…" autocomplete="off"><button id="homeSend" class="send-btn">↑</button></div>`;
    $("homeSend").onclick = sendHome;
    $("homeInput").onkeydown = e => { if (e.key === "Enter") sendHome(); };
    root.querySelectorAll("[data-pin-canvas]").forEach(btn => btn.onclick = () => {
      const [mid, idx] = btn.dataset.pinCanvas.split(":");
      const msg = msgs.find(x => x.id === mid);
      const c = msg?.inlineCanvases?.[Number(idx)];
      if (c) { rightPane = { kind: "canvas", data: c }; renderRight(); }
    });
    root.querySelectorAll("[data-save-canvas]").forEach(btn => btn.onclick = async () => {
      const [mid, idx] = btn.dataset.saveCanvas.split(":");
      const msg = msgs.find(x => x.id === mid);
      const c = msg?.inlineCanvases?.[Number(idx)];
      if (!c) return;
      btn.textContent = "Saving…";
      try { await api("/api/v1/home/spaces/from-canvas", { method: "POST", body: JSON.stringify(c) }); btn.textContent = "Saved ✓"; await loadAll(); }
      catch { btn.textContent = "Save failed"; }
    });
    const sc = $("homeScroll"); sc.scrollTop = sc.scrollHeight;
    return;
  }

  if (activeTab === "team") {
    const room = teamRooms.find(r => r.id === activeRoomID) || teamRooms[0];
    if (!room) { root.innerHTML = `<div class="scroll-area"><p style="color:var(--secondary)">Loading Team rooms…</p></div>`; return; }
    activeRoomID = room.id;
    const speaking = new Set(room.speakingAgentIDs || []);
    const muted = new Set(room.mutedAgentIDs || []);
    const personal = agents.filter(a => !a.canAccessCodingProjects);
    root.innerHTML = `<div class="pane-head">
        <div><strong>${esc(room.name)}</strong><div style="font-size:11.5px;color:var(--emerald)">${speaking.size} active · ${Math.max(0, personal.length - speaking.size)} quiet (0 tokens)</div></div>
        <select id="roomSelect" class="chip-btn">${teamRooms.map(r => `<option value="${esc(r.id)}" ${r.id===room.id?"selected":""}>${esc(r.name)}</option>`).join("")}</select>
      </div>
      <div class="presence-strip">
        ${personal.map(a => {
          const isSpk = speaking.has(a.id) && !muted.has(a.id);
          return `<button class="mascot-pill ${isSpk?"speaking":"quiet"}" data-toggle-agent="${esc(a.id)}" data-speaking="${isSpk?"1":"0"}">
            <div class="mascot-ring">${mascotSVG(a.mascotID || "fox", isSpk ? 40 : 32)}</div>
            <span class="mascot-name">${esc(a.name.split(" ")[0])}</span>
            <span class="mascot-state">${isSpk ? "Active" : "Quiet"}</span>
          </button>`;
        }).join("")}
      </div>
      <div id="teamScroll" class="scroll-area">
        ${(room.messages || []).map((m, idx) => {
          if (m.senderKind === "user") return `<div class="msg-user">${esc(m.text)}</div>`;
          const time = m.timestamp ? new Date(m.timestamp).toLocaleTimeString([], { hour: "numeric", minute: "2-digit" }) : "";
          const quote = m.replyToAuthor ? `<div class="msg-quote">↳ @${esc(m.replyToAuthor)}: ${esc(m.replyToExcerpt || "")}</div>` : "";
          const chip = m.sharedContext ? `<button class="context-chip" data-ctx-idx="${idx}">📎 ${esc(m.sharedContext.chipLabel)} ›</button>` : "";
          const actions = (m.actions || []).length ? `<div style="display:flex;gap:6px;margin-top:8px">${m.actions.map(ac => `<button class="chip-btn ${ac.style==="primary"?"live":""}" data-team-action="${esc(m.id)}:${esc(ac.id)}:${esc(ac.kind)}" ${ac.resolvedState?"disabled":""}>${esc(ac.label)}${ac.resolvedState?" ✓":""}</button>`).join("")}</div>` : "";
          return `<div class="msg-row">${mascotSVG(m.senderMascotID || "fox", 32)}<div style="flex:1;min-width:0">
            <div class="msg-meta"><strong style="color:${esc(m.senderAccent || "var(--violet)")}">${esc(m.senderName)}</strong><span>${esc(time)}</span></div>
            <div class="msg-bubble">${quote}<div>${esc(m.text)}</div>${chip}${actions}</div></div></div>`;
        }).join("")}
      </div>
      <div class="composer"><input id="teamInput" placeholder="Jump in or @pull in a mascot…" autocomplete="off"><button id="teamSend" class="send-btn">↑</button></div>`;
    $("roomSelect").onchange = e => { activeRoomID = e.target.value; renderLeft(); };
    $("teamSend").onclick = sendTeam;
    $("teamInput").onkeydown = e => { if (e.key === "Enter") sendTeam(); };
    root.querySelectorAll("[data-toggle-agent]").forEach(btn => btn.onclick = async () => {
      const spk = btn.dataset.speaking === "1";
      await api(`/api/v1/familiar/team/rooms/${encodeURIComponent(room.id)}`, { method: "PATCH", body: JSON.stringify({ toggleAgentID: btn.dataset.toggleAgent, speaking: !spk, muted: spk }) });
      await loadAll();
    });
    root.querySelectorAll("[data-ctx-idx]").forEach(btn => btn.onclick = () => {
      const msg = room.messages[Number(btn.dataset.ctxIdx)];
      if (msg?.sharedContext) { rightPane = { kind: "context", data: msg.sharedContext }; renderRight(); }
    });
    root.querySelectorAll("[data-team-action]").forEach(btn => btn.onclick = async () => {
      const [mid, aid, kind] = btn.dataset.teamAction.split(":");
      if (kind === "keep_discussing") {
        await api(`/api/v1/familiar/team/rooms/${encodeURIComponent(room.id)}/continue`, { method: "POST", body: "{}" });
      } else {
        await api(`/api/v1/familiar/team/rooms/${encodeURIComponent(room.id)}/actions`, { method: "POST", body: JSON.stringify({ messageID: mid, actionID: aid }) });
      }
      await loadAll();
    });
    const ts = $("teamScroll"); ts.scrollTop = ts.scrollHeight;
    return;
  }

  if (activeTab === "spaces") {
    root.innerHTML = `<div class="pane-head"><strong>Live Widget Spaces</strong><span style="font-size:12px;color:var(--secondary)">${spaces.length} Spaces</span></div>
      <div class="scroll-area"><div class="grid-2">${spaces.map(s => `
        <button class="space-tile" data-open-space="${esc(s.id)}">
          <div style="display:flex;justify-content:space-between;align-items:center">
            <strong>${esc(s.name)}</strong>
            ${s.liveBadge ? `<span class="health-pill">${esc(s.liveBadge)}</span>` : ""}
          </div>
          ${s.liveMetricValue ? `<div class="space-metric">${esc(s.liveMetricValue)} <span style="font-size:12px;font-weight:500;color:var(--secondary)">${esc(s.liveMetricLabel || "")}</span></div>` : `<div style="font-size:12px;color:var(--secondary)">${esc(s.subtitle || "Interactive Space")}</div>`}
        </button>`).join("")}</div></div>`;
    root.querySelectorAll("[data-open-space]").forEach(btn => btn.onclick = async () => {
      const detail = await api(`/api/v1/home/spaces/${encodeURIComponent(btn.dataset.openSpace)}`);
      rightPane = { kind: "space", data: detail };
      renderRight();
    });
    return;
  }

  if (activeTab === "connect") {
    const servers = connectData?.servers || [];
    const catalog = connectData?.catalog || [];
    const hub = connectData?.codingHub;
    const personal = agents.filter(a => !a.canAccessCodingProjects);
    root.innerHTML = `<div class="pane-head"><strong>Plug-and-Play Connect</strong><button id="openAddConn" class="chip-btn live">+ Add Connection</button></div>
      <div class="scroll-area">
        <div style="font-size:11px;font-weight:700;color:var(--muted)">CONNECTED CAPABILITIES (${servers.filter(s => s.enabled).length} ACTIVE)</div>
        ${servers.map(s => `<div class="connect-row">
          <div><strong>${esc(s.name)}</strong><div style="font-size:12px;color:var(--secondary)">${s.credentialsConfigured ? "Keychain secret stored" : "No secret stored"}</div></div>
          <div style="display:flex;align-items:center;gap:8px">
            <span class="health-pill">${esc(s.healthDetail || s.health)}</span>
            ${personal[0] ? `<select class="chip-btn" data-perm-server="${esc(s.name)}" data-perm-agent="${esc(personal[0].id)}">
              <option value="off" ${(s.agentPermissions?.[personal[0].id]||"off")==="off"?"selected":""}>Off</option>
              <option value="readOnly" ${s.agentPermissions?.[personal[0].id]==="readOnly"?"selected":""}>Read-only</option>
              <option value="askBeforeActing" ${s.agentPermissions?.[personal[0].id]==="askBeforeActing"?"selected":""}>Ask first</option>
            </select>` : ""}
          </div>
        </div>`).join("")}
        <div style="font-size:11px;font-weight:700;color:var(--muted);margin-top:8px">CAPABILITY CATALOG</div>
        <div class="grid-2">${catalog.map(c => `<button class="space-tile" data-preset="${esc(c.id)}"><strong>${esc(c.name)}</strong><span style="font-size:12px;color:var(--secondary)">${esc(c.subtitle)}</span></button>`).join("")}</div>
        ${hub ? `<div class="connect-row" style="margin-top:8px"><div><strong>Cantrip Coding Hub</strong><div style="font-size:12px;color:var(--secondary)">${esc(hub.summary)}</div></div><span class="health-pill">${esc(hub.status === "running" ? "Running" : "Bridge")}</span></div>` : ""}
      </div>`;
    $("openAddConn").onclick = () => $("addConnDialog").showModal();
    root.querySelectorAll("[data-preset]").forEach(btn => btn.onclick = () => {
      const p = catalog.find(x => x.id === btn.dataset.preset);
      if (p) { $("connName").value = p.suggestedServerName; $("connKind").value = p.kind; }
      $("addConnDialog").showModal();
    });
    root.querySelectorAll("[data-perm-server]").forEach(sel => sel.onchange = async () => {
      await api("/api/v1/familiar/connect/permissions", { method: "POST", body: JSON.stringify({ agentID: sel.dataset.permAgent, server: sel.dataset.permServer, mode: sel.value }) });
      await loadAll();
    });
  }
}

function renderRight() {
  const rp = $("rightPane");
  const toggle = $("splitToggle");
  if (!rightPane) { rp.classList.add("hidden"); toggle.classList.remove("live"); toggle.textContent = "60/40 Split"; return; }
  rp.classList.remove("hidden");
  toggle.classList.add("live");
  if (rightPane.kind === "context") {
    const c = rightPane.data;
    toggle.textContent = `Context: ${c.title}`;
    rp.innerHTML = `<div class="pane-head"><strong>📎 ${esc(c.title)}</strong><button class="chip-btn" id="closeRP">×</button></div>
      <div class="scroll-area">
        <div style="font-size:12px;color:var(--secondary)">Shared by ${esc(c.fromAgentName)}</div>
        <div class="widget-card">${(c.metrics || []).map(m => `<div style="display:flex;justify-content:space-between;padding:6px 0;border-bottom:1px solid var(--divider)"><span>${esc(m.key)}</span><strong>${esc(m.value)}</strong></div>`).join("")}</div>
        ${c.notes ? `<div class="widget-card">${esc(c.notes)}</div>` : ""}
      </div>`;
  } else if (rightPane.kind === "canvas") {
    const c = rightPane.data;
    toggle.textContent = `Pinned: ${c.title}`;
    rp.innerHTML = `<div class="pane-head"><strong>${esc(c.title)}</strong><button class="chip-btn" id="closeRP">×</button></div>
      <div class="scroll-area"><iframe class="canvas-frame" sandbox="allow-scripts" srcdoc="${esc(buildCanvasSrcdoc(c))}" style="height:420px"></iframe></div>`;
  } else if (rightPane.kind === "space") {
    const s = rightPane.data;
    toggle.textContent = `Pinned: ${s.space?.name || "Space"}`;
    const doc = buildCanvasSrcdoc({ html: s.bundle?.html || "", css: s.bundle?.css || "", js: s.bundle?.js || "", accent: s.space?.accent || "#a855f7" });
    rp.innerHTML = `<div class="pane-head"><strong>${esc(s.space?.name || "Live Space")}</strong><button class="chip-btn" id="closeRP">×</button></div>
      <div style="flex:1;min-height:0"><iframe class="canvas-frame" sandbox="allow-scripts" srcdoc="${esc(doc)}" style="height:100%"></iframe></div>`;
  }
  const closeBtn = $("closeRP");
  if (closeBtn) closeBtn.onclick = () => { rightPane = null; renderRight(); };
}

async function sendHome() {
  const input = $("homeInput");
  const text = input.value.trim();
  if (!text) return;
  input.value = "";
  await api(`/api/v1/sessions/${FAMILIAR_SESSION_ID}/messages`, { method: "POST", body: JSON.stringify({ text }) });
  await loadAll();
}

async function sendTeam() {
  const input = $("teamInput");
  const text = input.value.trim();
  if (!text || !activeRoomID) return;
  input.value = "";
  await api(`/api/v1/familiar/team/rooms/${encodeURIComponent(activeRoomID)}/messages`, { method: "POST", body: JSON.stringify({ text }) });
  await loadAll();
}

async function loadAll() {
  const [fam, ag, team, sp, conn] = await Promise.allSettled([
    api(`/api/v1/sessions/${FAMILIAR_SESSION_ID}`),
    api("/api/v1/agents"),
    api("/api/v1/familiar/team"),
    api("/api/v1/home/spaces"),
    api("/api/v1/familiar/connect"),
  ]);
  if (fam.status === "fulfilled") familiarSession = fam.value.session || fam.value;
  if (ag.status === "fulfilled") agents = ag.value.agents || [];
  if (team.status === "fulfilled" && team.value.rooms) teamRooms = team.value.rooms;
  if (sp.status === "fulfilled") spaces = sp.value.spaces || [];
  if (conn.status === "fulfilled") connectData = conn.value;
  const activeTools = (connectData?.servers || []).filter(s => s.enabled).length;
  $("brandSub").textContent = activeTools > 0 ? `Ready across ${activeTools} tools` : "Atmosphere · Connected";
  renderLeft();
  renderRight();
}

$("brandMascot").innerHTML = mascotSVG("fox", 34);
document.querySelectorAll("[data-tab]").forEach(b => b.onclick = () => setTab(b.dataset.tab));
$("splitToggle").onclick = async () => {
  if (rightPane) { rightPane = null; renderRight(); return; }
  const first = spaces.find(s => s.pinned) || spaces[0];
  if (first) {
    const detail = await api(`/api/v1/home/spaces/${encodeURIComponent(first.id)}`);
    rightPane = { kind: "space", data: detail };
    renderRight();
  }
};
$("connSaveBtn").onclick = async () => {
  $("connErr").textContent = "";
  try {
    await api("/api/v1/familiar/connect/servers", {
      method: "POST",
      body: JSON.stringify({
        name: $("connName").value.trim(),
        kind: $("connKind").value,
        url: $("connURL").value.trim(),
        authMode: $("connAuth").value,
        secretValue: $("connSecret").value || null
      })
    });
    $("connSecret").value = "";
    $("addConnDialog").close();
    await loadAll();
  } catch (e) {
    $("connErr").textContent = e.message;
  }
};
$("pairSubmit").onclick = async () => {
  token = $("pairToken").value.trim();
  $("pairErr").textContent = "";
  try {
    await api("/api/v1/ready");
    localStorage.setItem(TOKEN_KEY, token);
    $("pairScreen").classList.add("hidden");
    $("shell").classList.remove("hidden");
    await loadAll();
  } catch (e) {
    $("pairErr").textContent = e.message;
  }
};

(async () => {
  if (!token) { $("pairScreen").classList.remove("hidden"); return; }
  try {
    await api("/api/v1/ready");
    $("shell").classList.remove("hidden");
    await loadAll();
    setInterval(loadAll, 8000);
  } catch {
    $("pairScreen").classList.remove("hidden");
  }
})();
</script>
</body>
</html>
"""#
}
