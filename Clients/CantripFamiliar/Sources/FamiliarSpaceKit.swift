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

    /// Native-feeling iOS dark UI design tokens & utility classes bundled inside Familiar.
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
        }
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        html, body {
          margin: 0; padding: 0;
          background: var(--bg);
          color: var(--text);
          font-family: var(--font);
          font-size: 15px;
          line-height: 1.45;
          -webkit-font-smoothing: antialiased;
          min-height: 100%;
        }
        body {
          padding: 16px 16px calc(28px + env(safe-area-inset-bottom, 0px));
          max-width: 780px;
          margin: 0 auto;
        }
        h1, h2, h3, p { margin: 0; }
        h1 { font-size: 22px; font-weight: 700; letter-spacing: -0.02em; }
        h2 { font-size: 17px; font-weight: 600; letter-spacing: -0.01em; }
        h3 { font-size: 14px; font-weight: 600; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }
        .stack { display: flex; flex-direction: column; gap: 12px; }
        .row { display: flex; align-items: center; gap: 10px; flex-wrap: wrap; }
        .between { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
        .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(145px, 1fr)); gap: 10px; }
        .card {
          background: var(--surface);
          border: 1px solid var(--border);
          border-radius: var(--radius);
          padding: 14px 16px;
        }
        .kpi { display: flex; flex-direction: column; gap: 2px; }
        .kpi-value { font-size: 28px; font-weight: 600; letter-spacing: -0.02em; }
        .kpi-label { font-size: 12px; color: var(--muted); }
        .muted { color: var(--muted); font-size: 13px; }
        .pill {
          display: inline-flex; align-items: center; gap: 5px;
          padding: 4px 10px; border-radius: 999px;
          font-size: 12px; font-weight: 600;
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
          font-family: inherit; cursor: pointer; min-height: 40px;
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
          width: 100%; background: var(--surface-2); color: var(--text);
          border: 1px solid var(--border); border-radius: var(--radius-sm);
          padding: 10px 12px; font-size: 15px; font-family: inherit;
          outline: none;
        }
        .input:focus, select:focus, textarea:focus { border-color: var(--accent); }
        .list { display: flex; flex-direction: column; }
        .list-item {
          display: flex; align-items: center; justify-content: space-between; gap: 12px;
          padding: 11px 0; border-bottom: 1px solid var(--border);
        }
        .list-item:last-child { border-bottom: 0; }
        input[type="checkbox"] {
          width: 20px; height: 20px; accent-color: var(--accent);
        }
        progress, .bar {
          width: 100%; height: 8px; border-radius: 999px; overflow: hidden;
          background: rgba(255,255,255,0.10);
        }
        .bar-fill { height: 100%; background: var(--accent); border-radius: 999px; transition: width 0.2s ease; }
        """
    }

    /// Typed `window.cantrip` bridge injected before the Space's own script runs.
    static func bridgeJS(initialStateJSON: String, initialDataJSON: String, actionsJSON: String,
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
          const _actions = \(actionsJSON);
          const _stateListeners = new Set();
          const _dataListeners = new Set();
          let _reqCounter = 0;
          const _pending = new Map();

          function callNative(type, payload) {
            return new Promise((resolve, reject) => {
              const id = "r" + (++_reqCounter);
              _pending.set(id, { resolve, reject });
              post(Object.assign({ type, requestId: id }, payload || {}));
            });
          }

          window.__cantripResolve = function(id, ok, value) {
            const p = _pending.get(id);
            if (!p) return;
            _pending.delete(id);
            if (ok) p.resolve(value); else p.reject(new Error(String(value || "Action failed")));
          };

          window.__cantripReceiveState = function(nextState) {
            _state = nextState || {};
            _stateListeners.forEach((fn) => { try { fn(_state); } catch (e) { console.error(e); } });
          };

          window.__cantripReceiveData = function(nextData) {
            _data = nextData || {};
            _dataListeners.forEach((fn) => { try { fn(_data); } catch (e) { console.error(e); } });
          };

          window.cantrip = Object.freeze({
            space: Object.freeze({ id: \(safeID), name: \(safeName) }),
            actions: _actions,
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
        })();
        """
    }

    static func buildHTML(detail: CantripSpaceDetail) -> String {
        let title = escapeHTML(detail.space.name)
        let accent = sanitizeHex(detail.space.accent) ?? "#4C9DFF"
        let stateJSON = encodeJSONObject(detail.state.mapValues(\.any))
        let dataJSON = encodeJSONObject(detail.data.mapValues(\.any))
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
        <html lang="en">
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
