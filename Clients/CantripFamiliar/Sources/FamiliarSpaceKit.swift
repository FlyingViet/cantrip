import Foundation
import WebKit

// Hardened offline runtime for agent-built interactive Spaces.
// Every Space runs under a unique `cantrip-space://` origin with a strict offline CSP
// (no outbound fetch/XHR/websockets/subresources), preloaded with Familiar's native-feeling
// iOS UI kit CSS and the typed `window.cantrip` bridge.

enum FamiliarSpaceKit {
    static let scheme = "cantrip-space"

    /// Strict offline Content-Security-Policy: zero external network requests possible.
    static let contentSecurityPolicy = [
        "default-src 'none'",
        "script-src 'self' 'unsafe-inline'",
        "style-src 'self' 'unsafe-inline'",
        "img-src 'self' data:",
        "font-src 'self'",
        "connect-src 'none'",
        "frame-src 'none'",
        "object-src 'none'",
        "base-uri 'none'",
        "form-action 'none'",
    ].joined(separator: "; ")

    /// Native-feeling iOS & iPhone Duo dark UI design tokens, responsive layout primitives
    /// (`.grid`, `.duo-split`, `.stage`, `.table-wrap`), and text-size-adjust safeguards.
    static func kitCSS(accentHex: String) -> String {
        let accent = sanitizeHex(accentHex) ?? "#4C9DFF"
        return """
        :root {
          color-scheme: dark;
          --bg: #0D0E14;
          --surface: #171923;
          --surface-2: #202332;
          --text: #F5F6FA;
          --muted: #9BA1B4;
          --border: rgba(255,255,255,0.11);
          --accent: \(accent);
          --positive: #34C759;
          --warning: #FFCC00;
          --danger: #FF5B69;
          --radius: 16px;
          --radius-sm: 11px;
          --font: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", system-ui, sans-serif;
          --mono: ui-monospace, "SF Mono", Menlo, monospace;
          --viewport-w: 100vw;
          --viewport-h: 100dvh;
          --safe-top: env(safe-area-inset-top, 0px);
          --safe-bottom: env(safe-area-inset-bottom, 0px);
          --safe-left: env(safe-area-inset-left, 0px);
          --safe-right: env(safe-area-inset-right, 0px);
          --fold-x: 0px;
          --fold-y: 0px;
          --fold-w: 0px;
          --fold-h: 0px;
          --pane-a-size: 50%;
          --pane-b-size: 50%;
          --space-pad-x: clamp(12px, 3vw, 24px);
          --space-pad-y: clamp(12px, 2.2vh, 20px);
          --space-gap: clamp(10px, 2vw, 14px);
        }
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        html {
          width: 100%;
          max-width: 100%;
          overflow-x: hidden;
          -webkit-text-size-adjust: 100%;
          text-size-adjust: 100%;
          background: var(--bg);
        }
        body {
          margin: 0 auto;
          width: 100%;
          max-width: 1120px;
          min-height: 100%;
          min-height: var(--viewport-h, 100dvh);
          overflow-x: hidden;
          background: var(--bg);
          color: var(--text);
          font-family: var(--font);
          font-size: 15px;
          line-height: 1.45;
          -webkit-font-smoothing: antialiased;
          padding:
            var(--space-pad-y)
            calc(var(--space-pad-x) + var(--safe-right))
            calc(var(--space-pad-y) + 18px + var(--safe-bottom))
            calc(var(--space-pad-x) + var(--safe-left));
        }
        html[data-posture="folded"] {
          --space-pad-x: 12px;
          --space-pad-y: 12px;
          --space-gap: 10px;
        }
        html[data-posture="folded"] body { font-size: 14.5px; }
        html[data-posture="folded"][data-orientation="landscape"] {
          --space-pad-y: 10px;
          --space-gap: 8px;
        }
        html[data-layout="wide"] {
          --space-pad-x: 20px;
          --space-pad-y: 18px;
          --space-gap: 14px;
        }
        html[data-layout="split-horizontal"] body,
        html[data-layout="split-vertical"] body {
          max-width: 100%;
          padding: 0;
        }
        img, svg, canvas, video { max-width: 100%; height: auto; }
        pre, code { max-width: 100%; overflow-x: auto; }
        h1, h2, h3, p { margin: 0; overflow-wrap: anywhere; }
        h1 { font-size: clamp(19px, 3.2vw, 24px); font-weight: 700; letter-spacing: -0.02em; }
        h2 { font-size: clamp(15.5px, 2.4vw, 18px); font-weight: 600; letter-spacing: -0.01em; }
        h3 { font-size: 13px; font-weight: 600; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
        .stack { display: flex; flex-direction: column; gap: var(--space-gap); min-width: 0; }
        .row { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; min-width: 0; }
        .between { display: flex; align-items: center; justify-content: space-between; gap: 10px; min-width: 0; }
        .grid {
          display: grid;
          grid-template-columns: repeat(auto-fit, minmax(min(136px, 100%), 1fr));
          gap: var(--space-gap);
          min-width: 0;
        }
        html[data-layout="wide"] .grid {
          grid-template-columns: repeat(auto-fit, minmax(min(176px, 100%), 1fr));
        }
        html[data-layout="wide"] .duo-split .grid,
        html[data-layout="wide"] .split .grid {
          grid-template-columns: repeat(auto-fit, minmax(min(126px, 100%), 1fr));
        }
        .duo-split, .split {
          display: flex;
          flex-direction: column;
          gap: var(--space-gap);
          min-width: 0;
        }
        .duo-split > *, .split > * { min-width: 0; min-height: 0; }
        html[data-layout="wide"] .duo-split,
        html[data-layout="wide"] .split {
          display: grid;
          grid-template-columns: repeat(2, minmax(0, 1fr));
          gap: 16px;
          align-items: start;
        }
        html[data-layout="wide"] .duo-split.sidebar,
        html[data-layout="wide"] .split.sidebar {
          grid-template-columns: minmax(220px, 0.85fr) minmax(0, 1.35fr);
        }
        html[data-layout="split-horizontal"] .duo-split,
        html[data-layout="split-horizontal"] .split {
          display: grid;
          grid-template-columns: minmax(0, var(--pane-a-size)) minmax(0, var(--pane-b-size));
          column-gap: max(var(--fold-w), 16px);
          min-height: var(--viewport-h, 100dvh);
          align-items: stretch;
        }
        html[data-layout="split-horizontal"] .duo-split > *,
        html[data-layout="split-horizontal"] .split > * {
          overflow-y: auto;
          padding: var(--space-pad-y) var(--space-pad-x) calc(var(--space-pad-y) + var(--safe-bottom));
        }
        html[data-layout="split-vertical"] .duo-split,
        html[data-layout="split-vertical"] .split {
          display: grid;
          grid-template-rows: minmax(0, var(--pane-a-size)) minmax(0, var(--pane-b-size));
          row-gap: max(var(--fold-h), 16px);
          min-height: var(--viewport-h, 100dvh);
          align-items: stretch;
        }
        html[data-layout="split-vertical"] .duo-split > *,
        html[data-layout="split-vertical"] .split > * {
          overflow-y: auto;
          padding: var(--space-pad-y) var(--space-pad-x);
        }
        .stage, .fit-screen {
          width: 100%;
          min-height: calc(var(--viewport-h, 100dvh) - var(--space-pad-y) * 2 - var(--safe-bottom) - 18px);
          display: flex;
          flex-direction: column;
          justify-content: space-between;
          gap: var(--space-gap);
        }
        .table-wrap {
          width: 100%;
          max-width: 100%;
          overflow-x: auto;
          -webkit-overflow-scrolling: touch;
        }
        table { border-collapse: collapse; max-width: 100%; }
        .card {
          background: var(--surface);
          border: 1px solid var(--border);
          border-radius: var(--radius);
          padding: clamp(12px, 2.6vw, 16px);
          min-width: 0;
        }
        .kpi { display: flex; flex-direction: column; gap: 2px; min-width: 0; }
        .kpi-value { font-size: clamp(22px, 4.5vw, 28px); font-weight: 600; letter-spacing: -0.02em; }
        .kpi-label { font-size: 12px; color: var(--muted); }
        .muted { color: var(--muted); font-size: 13px; }
        .pill {
          display: inline-flex; align-items: center; gap: 5px;
          padding: 4px 10px; border-radius: 999px;
          font-size: 12px; font-weight: 600; max-width: 100%;
          white-space: nowrap; flex-shrink: 0;
          background: rgba(255,255,255,0.08); color: var(--text);
        }
        .pill.accent { background: color-mix(in srgb, var(--accent) 22%, transparent); color: var(--accent); }
        .pill.positive { background: rgba(52,199,89,0.18); color: var(--positive); }
        .pill.warning { background: rgba(255,204,0,0.18); color: var(--warning); }
        .pill.danger { background: rgba(255,91,105,0.18); color: var(--danger); }
        .btn {
          appearance: none; border: 1px solid var(--border);
          background: var(--surface-2); color: var(--text);
          border-radius: var(--radius-sm);
          padding: 10px 14px; font-size: 14px; font-weight: 600;
          font-family: inherit; cursor: pointer; min-height: 40px; max-width: 100%;
          display: inline-flex; align-items: center; justify-content: center; gap: 6px;
          transition: transform 0.08s ease, opacity 0.12s ease;
        }
        .btn:active { transform: scale(0.97); opacity: 0.85; }
        .btn-primary {
          background: var(--accent); color: #0B0D14; border-color: transparent;
        }
        .btn-danger {
          background: rgba(255,91,105,0.16); color: var(--danger); border-color: rgba(255,91,105,0.32);
        }
        .input, select, textarea {
          width: 100%; max-width: 100%; background: var(--surface-2); color: var(--text);
          border: 1px solid var(--border); border-radius: var(--radius-sm);
          padding: 10px 12px; font-size: 15px; font-family: inherit;
          outline: none;
        }
        .input:focus, select:focus, textarea:focus { border-color: var(--accent); }
        .list { display: flex; flex-direction: column; min-width: 0; }
        .list-item {
          display: flex; align-items: center; justify-content: space-between; gap: 12px;
          padding: 11px 0; border-bottom: 1px solid var(--border); min-width: 0;
        }
        .list-item:last-child { border-bottom: 0; }
        input[type="checkbox"] {
          width: 20px; height: 20px; flex-shrink: 0; accent-color: var(--accent);
        }
        progress, .bar {
          width: 100%; height: 8px; border-radius: 999px; overflow: hidden;
          background: rgba(255,255,255,0.10);
        }
        .bar-fill { height: 100%; background: var(--accent); border-radius: 999px; transition: width 0.2s ease; }
        """
    }

    /// Typed `window.cantrip` bridge + live Duo viewport sync + anti-overflow auto-scaler injected
    /// before the Space's own script runs.
    static func bridgeJS(initialStateJSON: String, initialDataJSON: String, actionsJSON: String,
                         initialViewportJSON: String,
                         spaceID: String, spaceName: String) -> String {
        let safeID = jsStringLiteral(spaceID)
        let safeName = jsStringLiteral(spaceName)
        return """
        (function() {
          const post = (payload) => {
            try {
              window.webkit.messageHandlers.cantripSpace.postMessage(payload);
            } catch (e) {
              console.error("cantrip bridge error", e);
            }
          };
          let _state = \(initialStateJSON);
          let _data = \(initialDataJSON);
          let _viewport = \(initialViewportJSON);
          const _actions = \(actionsJSON);
          const _stateListeners = new Set();
          const _dataListeners = new Set();
          const _viewportListeners = new Set();
          let _reqCounter = 0;
          const _pending = new Map();
          let _fitScheduled = false;

          function callNative(type, payload) {
            return new Promise((resolve, reject) => {
              const id = "r" + (++_reqCounter);
              _pending.set(id, { resolve, reject });
              post(Object.assign({ type, requestId: id }, payload || {}));
            });
          }

          function applyViewportToDOM(vp) {
            if (!vp || typeof vp !== "object") return;
            const root = document.documentElement;
            if (!root) return;
            root.dataset.device = String(vp.device || "phone");
            root.dataset.posture = String(vp.posture || "compact");
            root.dataset.orientation = String(vp.orientation || "portrait");
            root.dataset.layout = String(vp.layout || "single");
            if (vp.width > 0) root.style.setProperty("--viewport-w", vp.width + "px");
            if (vp.height > 0) root.style.setProperty("--viewport-h", vp.height + "px");
            const safe = vp.safeArea || {};
            root.style.setProperty("--safe-top", (safe.top || 0) + "px");
            root.style.setProperty("--safe-bottom", (safe.bottom || 0) + "px");
            root.style.setProperty("--safe-left", (safe.left || 0) + "px");
            root.style.setProperty("--safe-right", (safe.right || 0) + "px");
            if (vp.fold && vp.fold.active) {
              root.style.setProperty("--fold-x", (vp.fold.x || 0) + "px");
              root.style.setProperty("--fold-y", (vp.fold.y || 0) + "px");
              root.style.setProperty("--fold-w", (vp.fold.width || 0) + "px");
              root.style.setProperty("--fold-h", (vp.fold.height || 0) + "px");
              if (vp.fold.paneA > 0) root.style.setProperty("--pane-a-size", vp.fold.paneA + "px");
              if (vp.fold.paneB > 0) root.style.setProperty("--pane-b-size", vp.fold.paneB + "px");
            } else {
              root.style.setProperty("--fold-x", "0px");
              root.style.setProperty("--fold-y", "0px");
              root.style.setProperty("--fold-w", "0px");
              root.style.setProperty("--fold-h", "0px");
              root.style.setProperty("--pane-a-size", "50%");
              root.style.setProperty("--pane-b-size", "50%");
            }
          }

          function autoFitToViewport() {
            const root = document.documentElement;
            const body = document.body;
            if (!root || !body) return;
            if (root.dataset.cantripAutofit === "off") return;

            // 1. Wrap wide bare tables so they scroll horizontally inside their container.
            const tables = body.querySelectorAll("table");
            for (let i = 0; i < tables.length; i++) {
              const t = tables[i];
              if (t.dataset.cantripWrapped === "1") continue;
              const parent = t.parentElement;
              if (parent && parent.classList.contains("table-wrap")) {
                t.dataset.cantripWrapped = "1";
                continue;
              }
              let avail = window.innerWidth;
              if (parent) {
                const cs = window.getComputedStyle(parent);
                avail = parent.clientWidth - (parseFloat(cs.paddingLeft) || 0) - (parseFloat(cs.paddingRight) || 0);
              }
              if (t.scrollWidth > avail + 2) {
                const wrap = document.createElement("div");
                wrap.className = "table-wrap";
                t.parentNode.insertBefore(wrap, t);
                wrap.appendChild(t);
                t.dataset.cantripWrapped = "1";
              }
            }

            // 2. Always clear prior down-scaling first so unfolding restores crisp 100% scale.
            body.style.zoom = "";
            // Force reflow after table wrapping so wrapped scrollable tables don't count as page overflow.
            void body.offsetWidth;
            const vw = Math.max(window.innerWidth || 0, (_viewport && _viewport.width) || 0);
            if (vw <= 0) return;

            // 3. Measure whether any non-scrollable hardcoded wide content still overflows the viewport.
            let maxRight = Math.max(root.scrollWidth, body.scrollWidth);
            if (maxRight <= vw + 2) {
              const children = body.children;
              const bodyRect = body.getBoundingClientRect();
              for (let i = 0; i < children.length; i++) {
                const el = children[i];
                const cs = window.getComputedStyle(el);
                if (cs.overflowX === "auto" || cs.overflowX === "scroll" || el.classList.contains("table-wrap")) continue;
                const r = el.getBoundingClientRect();
                const right = r.right - bodyRect.left;
                if (right > maxRight) maxRight = right;
              }
            }
            if (maxRight > vw + 2) {
              const scale = Math.max(0.55, Math.min(1, (vw - 2) / maxRight));
              body.style.zoom = String(Math.round(scale * 1000) / 1000);
            }
          }

          function scheduleAutoFit() {
            if (_fitScheduled) return;
            _fitScheduled = true;
            const run = () => {
              _fitScheduled = false;
              try { autoFitToViewport(); } catch (e) {}
            };
            if (typeof requestAnimationFrame === "function") requestAnimationFrame(run);
            else setTimeout(run, 16);
          }

          window.__cantripAutoFit = autoFitToViewport;

          window.__cantripResolve = function(id, ok, value) {
            const p = _pending.get(id);
            if (!p) return;
            _pending.delete(id);
            if (ok) p.resolve(value); else p.reject(new Error(String(value || "Action failed")));
          };

          window.__cantripReceiveState = function(nextState) {
            _state = nextState || {};
            _stateListeners.forEach((fn) => { try { fn(_state); } catch (e) { console.error(e); } });
            scheduleAutoFit();
          };

          window.__cantripReceiveData = function(nextData) {
            _data = nextData || {};
            _dataListeners.forEach((fn) => { try { fn(_data); } catch (e) { console.error(e); } });
            scheduleAutoFit();
          };

          window.__cantripReceiveViewport = function(nextViewport) {
            if (!nextViewport || typeof nextViewport !== "object") return;
            _viewport = nextViewport;
            applyViewportToDOM(_viewport);
            const copy = JSON.parse(JSON.stringify(_viewport));
            _viewportListeners.forEach((fn) => { try { fn(copy); } catch (e) { console.error(e); } });
            scheduleAutoFit();
          };

          window.cantrip = Object.freeze({
            space: Object.freeze({ id: \(safeID), name: \(safeName) }),
            actions: _actions,
            viewport: Object.freeze({
              get() { return JSON.parse(JSON.stringify(_viewport)); },
              onChange(fn) {
                if (typeof fn === "function") _viewportListeners.add(fn);
                return () => _viewportListeners.delete(fn);
              },
              refit() { autoFitToViewport(); }
            }),
            state: Object.freeze({
              get() { return JSON.parse(JSON.stringify(_state)); },
              set(patch) {
                if (!patch || typeof patch !== "object") return Promise.resolve(_state);
                Object.keys(patch).forEach((k) => {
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
              onChange(fn) {
                if (typeof fn === "function") _stateListeners.add(fn);
                return () => _stateListeners.delete(fn);
              }
            }),
            data: Object.freeze({
              get(name) { return name ? (_data[name] || { rows: [] }) : _data; },
              refresh() { return callNative("data.refresh", {}); },
              onChange(fn) {
                if (typeof fn === "function") _dataListeners.add(fn);
                return () => _dataListeners.delete(fn);
              }
            }),
            action: Object.freeze({
              run(actionId, input) { return callNative("action.run", { actionId, input: input || "" }); }
            }),
            chat: Object.freeze({
              ask(prompt) { return callNative("chat.ask", { prompt: String(prompt || "") }); }
            }),
            haptics: Object.freeze({
              impact(style) { post({ type: "haptics.impact", style: style || "light" }); },
              notify(kind) { post({ type: "haptics.notify", kind: kind || "success" }); }
            }),
            toast(message) { post({ type: "toast", message: String(message || "") }); }
          });

          applyViewportToDOM(_viewport);
          document.addEventListener("DOMContentLoaded", () => {
            applyViewportToDOM(_viewport);
            scheduleAutoFit();
            if (typeof MutationObserver === "function" && document.body) {
              new MutationObserver(() => scheduleAutoFit()).observe(document.body, {
                childList: true,
                subtree: true
              });
            }
          });
          window.addEventListener("load", scheduleAutoFit);
          window.addEventListener("resize", scheduleAutoFit);
        })();
        """
    }

    static func buildHTML(detail: CantripSpaceDetail, viewport: FamiliarSpaceViewport = .default) -> String {
        let title = escapeHTML(detail.space.name)
        let accent = sanitizeHex(detail.space.accent) ?? "#4C9DFF"
        let stateJSON = encodeJSONObject(detail.state.mapValues(\.any))
        let dataJSON = encodeJSONObject(detail.data.mapValues(\.any))
        let viewportJSON = encodeJSONObject(viewport.jsonDictionary)
        let actionsArray = detail.actions.map { a -> [String: Any] in
            var dict: [String: Any] = ["id": a.id, "kind": a.kind, "label": a.label]
            if let symbol = a.symbol { dict["symbol"] = symbol }
            return dict
        }
        let actionsJSON = encodeJSONAny(actionsArray, fallback: "[]")
        let bridge = bridgeJS(
            initialStateJSON: stateJSON,
            initialDataJSON: dataJSON,
            actionsJSON: actionsJSON,
            initialViewportJSON: viewportJSON,
            spaceID: detail.space.id,
            spaceName: detail.space.name
        )
        let kit = kitCSS(accentHex: accent)
        let safeUserCSS = detail.bundle.css.replacingOccurrences(of: "</style", with: "<\\/style", options: .caseInsensitive)
        let safeUserJS = detail.bundle.js.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
        let rawHTML = detail.bundle.html
        let bodyContent: String
        if rawHTML.range(of: "<html", options: .caseInsensitive) != nil,
           let bodyStart = rawHTML.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]),
           let bodyEnd = rawHTML.range(of: "</body>", options: [.caseInsensitive, .backwards]),
           bodyStart.upperBound <= bodyEnd.lowerBound {
            bodyContent = String(rawHTML[bodyStart.upperBound..<bodyEnd.lowerBound])
        } else {
            bodyContent = rawHTML
        }
        return """
        <!doctype html>
        <html lang="en" data-device="\(escapeHTML(viewport.device))" data-posture="\(escapeHTML(viewport.posture.rawValue))" data-orientation="\(escapeHTML(viewport.orientation))" data-layout="\(escapeHTML(viewport.layoutMode))">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover">
          <title>\(title)</title>
          <style>\(kit)</style>
          <style>\(safeUserCSS)</style>
          <script>\(bridge)</script>
        </head>
        <body>
          \(bodyContent)
          \(safeUserJS.isEmpty ? "" : "<script>\(safeUserJS)</script>")
        </body>
        </html>
        """
    }

    static func sanitizeHex(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.range(of: "^#[0-9A-Fa-f]{6}$", options: .regularExpression) != nil else { return nil }
        return raw
    }

    static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func jsStringLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let encoded = String(data: data, encoding: .utf8),
              encoded.count >= 2 else { return "\"\"" }
        return String(encoded.dropFirst().dropLast())
            .replacingOccurrences(of: "</", with: "<\\/")
    }

    static func encodeJSONObject(_ dict: [String: Any]) -> String {
        encodeJSONAny(dict, fallback: "{}")
    }

    static func encodeJSONAny(_ value: Any, fallback: String) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let str = String(data: data, encoding: .utf8) else { return fallback }
        return str.replacingOccurrences(of: "</", with: "<\\/")
    }
}

/// Serves one Space document from an isolated `cantrip-space://space-<token>/` origin with strict CSP headers.
final class FamiliarSpaceSchemeHandler: NSObject, WKURLSchemeHandler {
    let host: String
    private var htmlData: Data

    init(token: String, html: String) {
        self.host = "space-\(token)"
        self.htmlData = Data(html.utf8)
        super.init()
    }

    func update(html: String) {
        htmlData = Data(html.utf8)
    }

    var entryURL: URL {
        URL(string: "\(FamiliarSpaceKit.scheme)://\(host)/")!
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == FamiliarSpaceKit.scheme,
              url.host == host else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
            return
        }
        let headers = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": FamiliarSpaceKit.contentSecurityPolicy,
            "Cache-Control": "no-store",
            "X-Content-Type-Options": "nosniff",
        ]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(htmlData)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
