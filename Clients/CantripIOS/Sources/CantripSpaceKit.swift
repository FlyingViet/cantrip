import Foundation
import SwiftUI
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// Hardened cross-platform offline runtime for agent-built interactive Spaces.
// Shared across Cantrip Agent (iPhone / iPhone Duo / iPad), Cantrip Gateway Mac / Cantrip.app,
// and Familiar. Every Space runs under a unique `cantrip-space://` origin with a strict offline
// CSP (no outbound fetch/XHR/websockets/subresources), preloaded with responsive UI kit CSS,
// live viewport/Duo posture sync, anti-overflow auto-fit, and the typed `window.cantrip` bridge.

/// Physical hinge status reported by `onHingeChange` on an iPhone Duo (`.none` on regular iPhone/Mac).
enum CantripHingeStatus: String, Equatable, Sendable {
    case none
    case closed
    case partial
    case open
    case unknown
}

/// High-level posture reported to Spaces (`data-posture` + `window.cantrip.viewport`).
enum CantripSpacePosture: String, Equatable, Sendable {
    case compact
    case folded
    case unfolded
    case book
    case tabletop
}

/// Live viewport and Duo/desktop posture snapshot pushed into every running Space WebView.
struct CantripSpaceViewport: Equatable, Sendable {
    var width: CGFloat
    var height: CGFloat
    var device: String
    var posture: CantripSpacePosture
    var isLandscape: Bool
    var isDuo: Bool
    var isFolded: Bool
    var isUnfolded: Bool
    var hasVerticalBar: Bool
    var usesAppRail: Bool
    var foldRect: CGRect?
    var safeTop: CGFloat
    var safeBottom: CGFloat
    var safeLeft: CGFloat
    var safeRight: CGFloat

    static let `default` = CantripSpaceViewport(
        width: 393,
        height: 760,
        device: "phone",
        posture: .compact,
        isLandscape: false,
        isDuo: false,
        isFolded: false,
        isUnfolded: false,
        hasVerticalBar: false,
        usesAppRail: false,
        foldRect: nil,
        safeTop: 0,
        safeBottom: 0,
        safeLeft: 0,
        safeRight: 0
    )

    var orientation: String { isLandscape ? "landscape" : "portrait" }

    /// Horizontal CSS pixels left after subtracting horizontal safe-area insets.
    var usableWidth: CGFloat { max(0, width - safeLeft - safeRight) }

    /// Axis of the physical crease when bent: "vertical" splits left/right (book),
    /// "horizontal" splits top/bottom (tabletop).
    var foldAxis: String? {
        guard let foldRect, foldRect.width > 0 || foldRect.height > 0 else { return nil }
        return foldRect.height >= foldRect.width ? "vertical" : "horizontal"
    }

    var layoutMode: String {
        switch foldAxis {
        case "vertical": return "split-horizontal"
        case "horizontal": return "split-vertical"
        default:
            return usableWidth >= 600 ? "wide" : "single"
        }
    }

    /// Size (in CSS px) of the primary pane before the fold crease (width in book, height in tabletop).
    var paneASize: CGFloat {
        guard let foldRect, let axis = foldAxis else { return 0 }
        return max(0, axis == "vertical" ? foldRect.minX : foldRect.minY)
    }

    /// Size (in CSS px) of the secondary pane after the fold crease (width in book, height in tabletop).
    var paneBSize: CGFloat {
        guard let foldRect, let axis = foldAxis else { return 0 }
        let total = axis == "vertical" ? width : height
        let end = axis == "vertical" ? foldRect.maxX : foldRect.maxY
        return max(0, total - end)
    }

    static func resolve(
        size: CGSize,
        safeArea: EdgeInsets = EdgeInsets(),
        traits: ChatDisplayTraits,
        hinge: CantripHingeStatus = .none,
        foldRect: CGRect? = nil,
        isPad: Bool = false,
        isMac: Bool = false
    ) -> CantripSpaceViewport {
        let w = max(1, size.width.rounded())
        let h = max(1, size.height.rounded())
        let landscape = w > h || traits.isLandscape
        if isMac {
            return CantripSpaceViewport(
                width: w,
                height: h,
                device: "mac",
                posture: w >= 600 ? .unfolded : .compact,
                isLandscape: landscape,
                isDuo: false,
                isFolded: false,
                isUnfolded: w >= 600,
                hasVerticalBar: false,
                usesAppRail: false,
                foldRect: nil,
                safeTop: max(0, safeArea.top.rounded()),
                safeBottom: max(0, safeArea.bottom.rounded()),
                safeLeft: max(0, safeArea.leading.rounded()),
                safeRight: max(0, safeArea.trailing.rounded())
            )
        }
        let isDuo = !isPad && (traits.hasDuoBar || traits.isFolded || traits.isHingeOpen || hinge != .none)
        let isFolded = isDuo && (traits.isFolded || hinge == .closed)
        let isUnfolded = isDuo && !isFolded && (traits.isUnfoldedDuo || hinge == .open || hinge == .partial)
        let activeFold: CGRect? = {
            guard isUnfolded, let rect = foldRect,
                  rect.width > 0 || rect.height > 0,
                  rect.maxX > 0, rect.maxY > 0,
                  rect.minX < w, rect.minY < h else { return nil }
            return rect.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        }()

        let posture: CantripSpacePosture
        if isFolded {
            posture = .folded
        } else if let fold = activeFold {
            posture = fold.height >= fold.width ? .book : .tabletop
        } else if isUnfolded {
            posture = .unfolded
        } else {
            posture = .compact
        }

        return CantripSpaceViewport(
            width: w,
            height: h,
            device: isPad ? "pad" : (isDuo ? "duo" : "phone"),
            posture: posture,
            isLandscape: landscape,
            isDuo: isDuo,
            isFolded: isFolded,
            isUnfolded: isUnfolded,
            hasVerticalBar: traits.hasVerticalBar,
            usesAppRail: traits.usesAppRail,
            foldRect: activeFold,
            safeTop: max(0, safeArea.top.rounded()),
            safeBottom: max(0, safeArea.bottom.rounded()),
            safeLeft: max(0, safeArea.leading.rounded()),
            safeRight: max(0, safeArea.trailing.rounded())
        )
    }

    var jsonDictionary: [String: Any] {
        var foldObj: Any = NSNull()
        if let rect = foldRect, let axis = foldAxis {
            foldObj = [
                "active": true,
                "axis": axis,
                "x": Int(rect.minX.rounded()),
                "y": Int(rect.minY.rounded()),
                "width": Int(rect.width.rounded()),
                "height": Int(rect.height.rounded()),
                "paneA": Int(paneASize.rounded()),
                "paneB": Int(paneBSize.rounded()),
            ] as [String: Any]
        }
        return [
            "width": Int(width.rounded()),
            "height": Int(height.rounded()),
            "device": device,
            "posture": posture.rawValue,
            "orientation": orientation,
            "layout": layoutMode,
            "isDuo": isDuo,
            "isFolded": isFolded,
            "isUnfolded": isUnfolded,
            "hasVerticalBar": hasVerticalBar,
            "usesAppRail": usesAppRail,
            "fold": foldObj,
            "safeArea": [
                "top": Int(safeTop.rounded()),
                "bottom": Int(safeBottom.rounded()),
                "left": Int(safeLeft.rounded()),
                "right": Int(safeRight.rounded()),
            ],
        ]
    }
}

enum CantripSpaceKit {
    static let scheme = "cantrip-space"

    /// Validates an external link clicked inside a Space before handing it to the OS browser/handler.
    /// Allows plain http(s) (no embedded credentials), mailto:, and tel:; blocks everything else.
    static func externalLinkURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
            return url
        case "mailto":
            guard !url.absoluteString.dropFirst("mailto:".count).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return url
        case "tel":
            let body = String(url.absoluteString.dropFirst("tel:".count))
            let allowed = CharacterSet(charactersIn: "0123456789+*#-,;() ")
            guard !body.isEmpty,
                  body.unicodeScalars.allSatisfy(allowed.contains),
                  body.contains(where: \.isNumber) else { return nil }
            return url
        default:
            return nil
        }
    }

    @MainActor
    static func openExternalLink(_ url: URL) {
        #if os(iOS)
        UIApplication.shared.open(url)
        #elseif os(macOS)
        NSWorkspace.shared.open(url)
        #endif
    }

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

    /// Native-feeling iOS, iPhone Duo, and macOS dark UI design tokens, responsive layout primitives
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
        a { color: var(--accent); text-decoration: underline; text-underline-offset: 2px; }
        a:active { opacity: 0.72; }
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
          background: var(--surface-2); color: var(--text); text-decoration: none;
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

    /// Typed `window.cantrip` bridge + live Duo/desktop viewport sync + anti-overflow auto-scaler
    /// injected before the Space's own script runs.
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
          function hydrateData(raw) {
            if (!raw || typeof raw !== "object") return {};
            const out = {};
            Object.keys(raw).forEach((k) => {
              const entry = raw[k];
              if (entry && typeof entry === "object" && !Array.isArray(entry)
                  && entry.rows === undefined && entry.root && typeof entry.root === "object" && !Array.isArray(entry.root)) {
                out[k] = Object.assign({}, entry, { rows: [entry.root] });
              } else {
                out[k] = entry;
              }
            });
            return out;
          }

          let _state = \(initialStateJSON);
          let _data = hydrateData(\(initialDataJSON));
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

            body.style.zoom = "";
            void body.offsetWidth;
            const vw = Math.max(window.innerWidth || 0, (_viewport && _viewport.width) || 0);
            if (vw <= 0) return;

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
            _data = hydrateData(nextData);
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

    static func buildHTML(detail: CantripSpaceDetail, viewport: CantripSpaceViewport = .default) -> String {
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

    /// Standardized prompt instructing Cantrip Home to generate an interactive responsive Space.
    static func createPrompt(description: String) -> String {
        "Build me an interactive Space (`cantrip-space` fenced block) for: \(description). "
            + "Make it polished, interactive with `window.cantrip.state`, responsive across folded iPhone, unfolded iPhone Duo, iPad, and Mac (use `.grid`, `.duo-split`, and responsive units with no fixed pixel widths that overflow), and self-contained offline."
    }

    static func editPrompt(space: CantripSpaceSummary, request: String) -> String {
        "Update my Space “\(space.name)” (\(space.id)): \(request)"
    }
}

/// Serves one Space document from an isolated `cantrip-space://space-<token>/` origin with strict CSP headers.
final class CantripSpaceSchemeHandler: NSObject, WKURLSchemeHandler {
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
        URL(string: "\(CantripSpaceKit.scheme)://\(host)/")!
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url,
              url.scheme == CantripSpaceKit.scheme,
              url.host == host else {
            urlSchemeTask.didFailWithError(NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
            return
        }
        let headers = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": CantripSpaceKit.contentSecurityPolicy,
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

/// Bridges Swift async completions and live background state/data/viewport pushes into the mounted WKWebView.
@MainActor
final class CantripSpaceBridgeCoordinator {
    weak var webView: WKWebView?
    private(set) var lastDeliveredData: [String: CantripAnyJSON]?

    func recordBakedData(_ data: [String: CantripAnyJSON]) {
        lastDeliveredData = data
    }

    func resolve(_ requestID: String, ok: Bool, value: Any) {
        guard let webView else { return }
        let idLit = CantripSpaceKit.jsStringLiteral(requestID)
        let valJSON: String
        if let str = value as? String {
            valJSON = CantripSpaceKit.jsStringLiteral(str)
        } else {
            valJSON = CantripSpaceKit.encodeJSONAny(value, fallback: "null")
        }
        let js = "window.__cantripResolve && window.__cantripResolve(\(idLit), \(ok ? "true" : "false"), \(valJSON));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func pushState(_ state: [String: Any]) {
        guard let webView else { return }
        let json = CantripSpaceKit.encodeJSONObject(state)
        webView.evaluateJavaScript("window.__cantripReceiveState && window.__cantripReceiveState(\(json));", completionHandler: nil)
    }

    func pushData(_ data: [String: Any]) {
        guard let webView else { return }
        let json = CantripSpaceKit.encodeJSONObject(data)
        webView.evaluateJavaScript("window.__cantripReceiveData && window.__cantripReceiveData(\(json));", completionHandler: nil)
    }

    func pushData(_ data: [String: CantripAnyJSON]) {
        lastDeliveredData = data
        pushData(data.mapValues(\.any))
    }

    @discardableResult
    func pushDataIfChanged(_ data: [String: CantripAnyJSON]) -> Bool {
        guard lastDeliveredData != data else { return false }
        pushData(data)
        return true
    }

    func pushViewport(_ viewport: CantripSpaceViewport) {
        guard let webView else { return }
        let json = CantripSpaceKit.encodeJSONObject(viewport.jsonDictionary)
        webView.evaluateJavaScript("window.__cantripReceiveViewport && window.__cantripReceiveViewport(\(json));", completionHandler: nil)
    }
}

/// Shared WebKit coordinator for both iOS and macOS Space runners.
final class CantripSpaceWebViewCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
    var schemeHandler: CantripSpaceSchemeHandler?
    var loadedBundleRevision: String = ""
    var loadedStateRevision: String = ""
    var lastViewport: CantripSpaceViewport?
    private(set) var isDocumentLoaded = false
    private var bakedStateRevision: String = ""
    private var bakedData: [String: CantripAnyJSON] = [:]
    private var latestDetail: CantripSpaceDetail?

    let bridge: CantripSpaceBridgeCoordinator
    var onStatePatch: (String, [String: CantripAnyJSON]) -> Void
    var onStateReplace: (String, [String: CantripAnyJSON]) -> Void
    var onDataRefresh: (String) -> Void
    var onActionRequest: (String, String, String) -> Void
    var onChatAsk: (String, String) -> Void
    var onToast: (String) -> Void
    var onDidFinishLoad: (() -> Void)?

    init(
        bridge: CantripSpaceBridgeCoordinator,
        onStatePatch: @escaping (String, [String: CantripAnyJSON]) -> Void,
        onStateReplace: @escaping (String, [String: CantripAnyJSON]) -> Void,
        onDataRefresh: @escaping (String) -> Void,
        onActionRequest: @escaping (String, String, String) -> Void,
        onChatAsk: @escaping (String, String) -> Void,
        onToast: @escaping (String) -> Void,
        onDidFinishLoad: (() -> Void)? = nil
    ) {
        self.bridge = bridge
        self.onStatePatch = onStatePatch
        self.onStateReplace = onStateReplace
        self.onDataRefresh = onDataRefresh
        self.onActionRequest = onActionRequest
        self.onChatAsk = onChatAsk
        self.onToast = onToast
        self.onDidFinishLoad = onDidFinishLoad
    }

    @MainActor
    func makeConfiguredWebView(detail: CantripSpaceDetail, viewport: CantripSpaceViewport) -> WKWebView {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let html = CantripSpaceKit.buildHTML(detail: detail, viewport: viewport)
        let handler = CantripSpaceSchemeHandler(token: token, html: html)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: CantripSpaceKit.scheme)
        config.userContentController.add(self, name: "cantripSpace")
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let webView = WKWebView(frame: .zero, configuration: config)
        #if os(iOS)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.05, green: 0.055, blue: 0.08, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bouncesZoom = false
        #elseif os(macOS)
        webView.setValue(false, forKey: "drawsBackground")
        #endif
        webView.navigationDelegate = self
        webView.uiDelegate = self
        schemeHandler = handler
        isDocumentLoaded = false
        loadedBundleRevision = detail.bundle.revision
        loadedStateRevision = detail.stateRevision
        bakedStateRevision = detail.stateRevision
        bakedData = detail.data
        latestDetail = detail
        lastViewport = viewport
        bridge.webView = webView
        bridge.recordBakedData(detail.data)
        webView.load(URLRequest(url: handler.entryURL))
        return webView
    }

    @MainActor
    func syncWebView(_ webView: WKWebView, detail: CantripSpaceDetail, viewport: CantripSpaceViewport) {
        bridge.webView = webView
        latestDetail = detail
        if loadedBundleRevision != detail.bundle.revision {
            isDocumentLoaded = false
            loadedBundleRevision = detail.bundle.revision
            loadedStateRevision = detail.stateRevision
            bakedStateRevision = detail.stateRevision
            bakedData = detail.data
            lastViewport = viewport
            bridge.recordBakedData(detail.data)
            let html = CantripSpaceKit.buildHTML(detail: detail, viewport: viewport)
            schemeHandler?.update(html: html)
            if let url = schemeHandler?.entryURL {
                webView.load(URLRequest(url: url))
            }
        } else {
            if isDocumentLoaded {
                if loadedStateRevision != detail.stateRevision {
                    loadedStateRevision = detail.stateRevision
                    bridge.pushState(detail.state.mapValues(\.any))
                }
                _ = bridge.pushDataIfChanged(detail.data)
            }
            if lastViewport != viewport {
                lastViewport = viewport
                if isDocumentLoaded {
                    bridge.pushViewport(viewport)
                }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            isDocumentLoaded = true
            if let latest = latestDetail {
                if latest.stateRevision != bakedStateRevision {
                    loadedStateRevision = latest.stateRevision
                    bridge.pushState(latest.state.mapValues(\.any))
                }
                if latest.data != bakedData {
                    bridge.pushData(latest.data)
                }
            }
            if let lastViewport {
                bridge.pushViewport(lastViewport)
            }
            onDidFinishLoad?()
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Only allow loading the Space's own isolated origin inside the WebView;
        // explicit user clicks on safe external links open in the OS browser/handler.
        if let url = navigationAction.request.url,
           url.scheme == CantripSpaceKit.scheme,
           url.host == schemeHandler?.host {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let external = CantripSpaceKit.externalLinkURL(navigationAction.request.url) {
            Task { @MainActor in
                guard CantripSwipeTaps.allowsTap() else { return }
                CantripSpaceKit.openExternalLink(external)
            }
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.navigationType == .linkActivated,
           let external = CantripSpaceKit.externalLinkURL(navigationAction.request.url) {
            Task { @MainActor in
                guard CantripSwipeTaps.allowsTap() else { return }
                CantripSpaceKit.openExternalLink(external)
            }
        }
        return nil
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        let reqID = body["requestId"] as? String ?? ""
        switch type {
        case "state.set":
            let raw = body["patch"] as? [String: Any] ?? [:]
            onStatePatch(reqID, raw.mapValues(CantripAnyJSON.init(any:)))
        case "state.replace":
            let raw = body["state"] as? [String: Any] ?? [:]
            onStateReplace(reqID, raw.mapValues(CantripAnyJSON.init(any:)))
        case "data.refresh":
            onDataRefresh(reqID)
        case "action.run":
            let actionID = body["actionId"] as? String ?? ""
            let input = body["input"] as? String ?? ""
            onActionRequest(reqID, actionID, input)
        case "chat.ask":
            let prompt = (body["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !prompt.isEmpty { onChatAsk(reqID, prompt) }
        case "haptics.impact":
            #if os(iOS)
            let style = body["style"] as? String ?? "light"
            let feedback: UIImpactFeedbackGenerator.FeedbackStyle = style == "heavy" ? .heavy : style == "medium" ? .medium : .light
            UIImpactFeedbackGenerator(style: feedback).impactOccurred()
            #endif
        case "haptics.notify":
            #if os(iOS)
            let kind = body["kind"] as? String ?? "success"
            let type: UINotificationFeedbackGenerator.FeedbackType = kind == "error" ? .error : kind == "warning" ? .warning : .success
            UINotificationFeedbackGenerator().notificationOccurred(type)
            #endif
        case "toast":
            if let text = body["message"] as? String, !text.isEmpty {
                onToast(String(text.prefix(140)))
            }
        default:
            break
        }
    }
}

#if os(iOS)
struct CantripSpaceWebView: UIViewRepresentable {
    let detail: CantripSpaceDetail
    let viewport: CantripSpaceViewport
    let bridge: CantripSpaceBridgeCoordinator
    let onStatePatch: (String, [String: CantripAnyJSON]) -> Void
    let onStateReplace: (String, [String: CantripAnyJSON]) -> Void
    let onDataRefresh: (String) -> Void
    let onActionRequest: (String, String, String) -> Void
    let onChatAsk: (String, String) -> Void
    let onToast: (String) -> Void
    var onDidFinishLoad: (() -> Void)? = nil

    func makeCoordinator() -> CantripSpaceWebViewCoordinator {
        CantripSpaceWebViewCoordinator(
            bridge: bridge,
            onStatePatch: onStatePatch,
            onStateReplace: onStateReplace,
            onDataRefresh: onDataRefresh,
            onActionRequest: onActionRequest,
            onChatAsk: onChatAsk,
            onToast: onToast,
            onDidFinishLoad: onDidFinishLoad
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.makeConfiguredWebView(detail: detail, viewport: viewport)
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStatePatch = onStatePatch
        context.coordinator.onStateReplace = onStateReplace
        context.coordinator.onDataRefresh = onDataRefresh
        context.coordinator.onActionRequest = onActionRequest
        context.coordinator.onChatAsk = onChatAsk
        context.coordinator.onToast = onToast
        context.coordinator.onDidFinishLoad = onDidFinishLoad
        context.coordinator.syncWebView(webView, detail: detail, viewport: viewport)
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: CantripSpaceWebViewCoordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "cantripSpace")
    }
}
#elseif os(macOS)
struct CantripSpaceWebView: NSViewRepresentable {
    let detail: CantripSpaceDetail
    let viewport: CantripSpaceViewport
    let bridge: CantripSpaceBridgeCoordinator
    let onStatePatch: (String, [String: CantripAnyJSON]) -> Void
    let onStateReplace: (String, [String: CantripAnyJSON]) -> Void
    let onDataRefresh: (String) -> Void
    let onActionRequest: (String, String, String) -> Void
    let onChatAsk: (String, String) -> Void
    let onToast: (String) -> Void
    var onDidFinishLoad: (() -> Void)? = nil

    func makeCoordinator() -> CantripSpaceWebViewCoordinator {
        CantripSpaceWebViewCoordinator(
            bridge: bridge,
            onStatePatch: onStatePatch,
            onStateReplace: onStateReplace,
            onDataRefresh: onDataRefresh,
            onActionRequest: onActionRequest,
            onChatAsk: onChatAsk,
            onToast: onToast,
            onDidFinishLoad: onDidFinishLoad
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.makeConfiguredWebView(detail: detail, viewport: viewport)
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onStatePatch = onStatePatch
        context.coordinator.onStateReplace = onStateReplace
        context.coordinator.onDataRefresh = onDataRefresh
        context.coordinator.onActionRequest = onActionRequest
        context.coordinator.onChatAsk = onChatAsk
        context.coordinator.onToast = onToast
        context.coordinator.onDidFinishLoad = onDidFinishLoad
        context.coordinator.syncWebView(webView, detail: detail, viewport: viewport)
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: CantripSpaceWebViewCoordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "cantripSpace")
    }
}
#endif

extension Color {
    init?(cantripSpaceHex hex: String?) {
        guard let hex = CantripSpaceKit.sanitizeHex(hex) else { return nil }
        let digits = hex.dropFirst()
        guard let value = UInt64(digits, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}
