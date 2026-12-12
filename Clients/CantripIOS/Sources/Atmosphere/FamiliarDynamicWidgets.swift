import SwiftUI
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Tier 2: Atmosphere Live Inline Widgets (Delivery, Flight, Smart Home, Coding Hub)

struct FamiliarTier2CardView: View {
    let card: CantripCard
    @ObservedObject var remote: CantripRemoteModel
    var onRefresh: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch card.type?.lowercased() {
        case "delivery":
            FamiliarDeliveryWidgetCard(card: card, onRefresh: onRefresh)
        case "flight":
            FamiliarFlightWidgetCard(card: card)
        case "smart_home":
            FamiliarSmartHomeWidgetCard(card: card)
        default:
            CantripCardStack(cards: [card], remote: remote)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1)
                )
        }
    }
}

/// Tier 2 live delivery / ride / carrier package tracker with progress stages and ETA badge.
struct FamiliarDeliveryWidgetCard: View {
    let card: CantripCard
    var onRefresh: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var headerBlock: CantripCard.Block? { card.blocks.first { $0.type == "header" } }
    private var statBlock: CantripCard.Block? { card.blocks.first { $0.type == "stat" } }
    private var stripItems: [CantripCard.Item] { card.blocks.first { $0.type == "strip" }?.items ?? [] }
    private var kvRows: [CantripCard.Row] { card.blocks.first { $0.type == "keyValue" }?.rows ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: headerBlock?.symbol ?? "bag.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                    .frame(width: 36, height: 36)
                    .background(FamiliarAtmosphereTheme.violet(colorScheme).opacity(0.16), in: RoundedRectangle(cornerRadius: 11, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(headerBlock?.title ?? "Live Delivery")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    if let sub = headerBlock?.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    }
                }
                Spacer(minLength: 8)
                if let eta = statBlock?.stat?.value ?? statBlock?.value, !eta.isEmpty {
                    VStack(alignment: .trailing, spacing: 1) {
                        Text(eta)
                            .font(.system(size: 16, weight: .bold, design: .rounded))
                            .foregroundStyle(FamiliarAtmosphereTheme.emerald(colorScheme))
                        Text(statBlock?.stat?.label ?? "ETA")
                            .font(.caption2)
                            .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                    }
                }
            }

            if !stripItems.isEmpty {
                stageProgressBar
            }

            if !kvRows.isEmpty {
                VStack(spacing: 6) {
                    ForEach(Array(kvRows.enumerated()), id: \.offset) { _, row in
                        HStack {
                            Text(row.key ?? "")
                                .font(.caption)
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                            Spacer()
                            Text(row.value ?? "")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        }
                    }
                }
                .padding(.top, 2)
            }

            HStack {
                Label(card.source?.attribution ?? "Live tracking", systemImage: "dot.radiowaves.left.and.right")
                    .font(.caption2)
                    .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                Spacer()
                if let onRefresh {
                    Button(action: onRefresh) {
                        Label("Refresh", systemImage: "arrow.clockwise")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .familiarGlassCard(cornerRadius: 18, elevated: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.widget.delivery")
    }

    private var stageProgressBar: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let total = max(1, stripItems.count - 1)
                let activeIdx = stripItems.lastIndex { $0.tone == "accent" || $0.tone == "positive" } ?? 0
                let ratio = CGFloat(activeIdx) / CGFloat(total)
                ZStack(alignment: .leading) {
                    Capsule().fill(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                    Capsule()
                        .fill(FamiliarAtmosphereTheme.userBubbleGradient)
                        .frame(width: max(12, geo.size.width * ratio))
                }
            }
            .frame(height: 6)

            HStack(spacing: 2) {
                ForEach(Array(stripItems.enumerated()), id: \.offset) { _, stage in
                    Text(shortStageLabel(stage.label ?? ""))
                        .font(.system(size: 10, weight: stage.tone == "accent" ? .bold : .medium))
                        .foregroundStyle(stage.tone == "accent"
                                         ? FamiliarAtmosphereTheme.primaryText(colorScheme)
                                         : FamiliarAtmosphereTheme.mutedText(colorScheme))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func shortStageLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "preparing": return "Prep"
        case "picked up": return "Picked"
        case "on the way": return "En route"
        case "delivered": return "Done"
        default: return raw
        }
    }
}

/// Tier 2 live flight card (gate, terminal, status tone, departure/arrival countdown).
struct FamiliarFlightWidgetCard: View {
    let card: CantripCard
    @Environment(\.colorScheme) private var colorScheme

    private var headerBlock: CantripCard.Block? { card.blocks.first { $0.type == "header" } }
    private var badges: [CantripCard.Badge] { card.blocks.first { $0.type == "badges" }?.badges ?? [] }
    private var statBlock: CantripCard.Block? { card.blocks.first { $0.type == "stat" } }
    private var kvRows: [CantripCard.Row] { card.blocks.first { $0.type == "keyValue" }?.rows ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                Image(systemName: "airplane")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.sky(colorScheme))
                    .frame(width: 36, height: 36)
                    .background(FamiliarAtmosphereTheme.sky(colorScheme).opacity(0.16), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerBlock?.title ?? "Live Flight")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    if let sub = headerBlock?.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption)
                            .foregroundStyle(FamiliarAtmosphereTheme.toneColor(headerBlock?.tone))
                    }
                }
                Spacer()
                if let countdown = statBlock?.stat?.value ?? statBlock?.value, !countdown.isEmpty {
                    Text(countdown)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(FamiliarAtmosphereTheme.amber(colorScheme))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(FamiliarAtmosphereTheme.amber(colorScheme).opacity(0.15), in: Capsule())
                }
            }

            if !badges.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(badges.enumerated()), id: \.offset) { _, badge in
                            let tint = FamiliarAtmosphereTheme.toneColor(badge.tone, for: colorScheme)
                            Text(badge.text ?? "")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(tint)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(tint.opacity(0.14), in: Capsule())
                        }
                    }
                }
            }

            if !kvRows.isEmpty {
                HStack(spacing: 14) {
                    ForEach(Array(kvRows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.key ?? "")
                                .font(.caption2)
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                            Text(row.value ?? "")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        }
                    }
                }
            }
        }
        .padding(14)
        .familiarGlassCard(cornerRadius: 18, elevated: true)
        .accessibilityIdentifier("familiar.widget.flight")
    }
}

/// Tier 2 Smart Home status widget in Atmosphere glass.
struct FamiliarSmartHomeWidgetCard: View {
    let card: CantripCard
    @Environment(\.colorScheme) private var colorScheme

    private var headerBlock: CantripCard.Block? { card.blocks.first { $0.type == "header" } }
    private var items: [CantripCard.Item] { card.blocks.first { $0.type == "list" }?.items ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(headerBlock?.title ?? "Smart Home", systemImage: "house.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                Spacer()
                if let sub = headerBlock?.subtitle {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                }
            }
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 10) {
                    Image(systemName: item.symbol ?? "house.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.toneColor(item.tone))
                        .frame(width: 26, height: 26)
                        .background(FamiliarAtmosphereTheme.toneColor(item.tone).opacity(0.15), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text(item.title ?? "")
                        .font(.subheadline)
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    Spacer()
                    Text(item.trailing ?? "")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.toneColor(item.tone))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(FamiliarAtmosphereTheme.toneColor(item.tone).opacity(0.14), in: Capsule())
                }
            }
        }
        .padding(14)
        .familiarGlassCard(cornerRadius: 18, elevated: true)
        .accessibilityIdentifier("familiar.widget.smartHome")
    }
}

/// Quiet on-demand Cantrip Coding Hub contextual status card — shown ONLY when code work runs.
struct FamiliarCodingHubCard: View {
    let status: FamiliarCodingHubStatusModel
    var onOpenConnect: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 12) {
            FamiliarMascotAvatar(
                mascotID: "bot",
                accentHex: "#60A5FA",
                size: 36,
                presence: status.status == "running" ? .active : .quiet
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(status.status == "running" ? "Cantrip Coding Hub · Active" : "Cantrip Coding Hub")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                Text(status.summary)
                    .font(.caption)
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text(status.status == "running" ? "Running" : "Bridge")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(status.status == "running" ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.secondaryText(colorScheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    (status.status == "running" ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.mutedText(colorScheme)).opacity(0.14),
                    in: Capsule()
                )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .familiarGlassCard(cornerRadius: 16, elevated: false)
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onTapGesture { onOpenConnect?() }
        .accessibilityIdentifier("familiar.codingHub.card")
    }
}

// MARK: - Tier 3: Unconstrained Inline Live Canvas (`cantrip-canvas`, Offline CSP)

struct FamiliarInlineCanvasBubble: View {
    let canvas: CantripInlineCanvas
    var canPinToPane: Bool = false
    var onPinToPane: ((CantripInlineCanvas) -> Void)? = nil
    var onSaveAsSpace: ((CantripInlineCanvas) async -> Void)? = nil

    @State private var measuredHeight: CGFloat
    @State private var isSaving = false
    @State private var saved = false
    @Environment(\.colorScheme) private var colorScheme

    init(
        canvas: CantripInlineCanvas,
        canPinToPane: Bool = false,
        onPinToPane: ((CantripInlineCanvas) -> Void)? = nil,
        onSaveAsSpace: ((CantripInlineCanvas) async -> Void)? = nil
    ) {
        self.canvas = canvas
        self.canPinToPane = canPinToPane
        self.onPinToPane = onPinToPane
        self.onSaveAsSpace = onSaveAsSpace
        _measuredHeight = State(initialValue: CGFloat(min(460, max(160, canvas.heightHint))))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: canvas.icon.isEmpty ? "sparkles" : canvas.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.hexColor(canvas.accent))
                VStack(alignment: .leading, spacing: 1) {
                    Text(canvas.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        .lineLimit(1)
                    if let sub = canvas.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.caption2)
                            .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Text("LIVE CANVAS")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(FamiliarAtmosphereTheme.violet(colorScheme).opacity(0.16), in: Capsule())
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))

            FamiliarInlineCanvasWebView(
                canvas: canvas,
                isDark: colorScheme == .dark,
                onResize: { h in
                    let clamped = min(480, max(150, h))
                    if abs(clamped - measuredHeight) > 4 {
                        measuredHeight = clamped
                    }
                }
            )
            .frame(height: measuredHeight)

            Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))

            HStack(spacing: 10) {
                if canPinToPane, let onPinToPane {
                    Button {
                        onPinToPane(canvas)
                    } label: {
                        Label("Pin to Duo Pane", systemImage: "rectangle.righthalf.inset.filled")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(FamiliarAtmosphereTheme.subtleDivider(colorScheme), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("familiar.canvas.pin")
                }

                if let onSaveAsSpace {
                    Button {
                        guard !isSaving, !saved else { return }
                        isSaving = true
                        Task {
                            await onSaveAsSpace(canvas)
                            isSaving = false
                            saved = true
                        }
                    } label: {
                        Label(saved ? "Saved to Spaces" : (isSaving ? "Saving…" : "Save as Space"),
                              systemImage: saved ? "checkmark.circle.fill" : "square.grid.2x2.badge.plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(saved ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.violet(colorScheme))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background((saved ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.violet(colorScheme)).opacity(0.15), in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isSaving)
                    .accessibilityIdentifier("familiar.canvas.saveSpace")
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 2)
        }
        .familiarGlassCard(cornerRadius: 18, elevated: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.canvas.\(canvas.id)")
    }
}

/// Offline-CSP HTML builder for Tier 3 Inline Canvases — enforces the exact `CantripSpaceKit.contentSecurityPolicy`
/// and neutralizes closing script tags before injecting Atmosphere CSS tokens.
enum FamiliarInlineCanvasHTML {
    static func document(for canvas: CantripInlineCanvas, isDark: Bool) -> String {
        let csp = CantripSpaceKit.contentSecurityPolicy
        let tokens = FamiliarAtmosphereTheme.canvasAtmosphereCSS(accentHex: canvas.accent, isDark: isDark)
        let safeCSS = canvas.css.replacingOccurrences(of: "</style", with: "<\\/style", options: .caseInsensitive)
        let safeJS = canvas.js.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
        let stateJSON: String = {
            let dict = canvas.initialState.mapValues(\.any)
            guard JSONSerialization.isValidJSONObject(dict),
                  let data = try? JSONSerialization.data(withJSONObject: dict),
                  let str = String(data: data, encoding: .utf8) else { return "{}" }
            return str.replacingOccurrences(of: "</script", with: "<\\/script", options: .caseInsensitive)
        }()
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        \(tokens)
        * { box-sizing: border-box; }
        body { padding: 12px; overflow-x: hidden; }
        button, input, select { font: inherit; color: inherit; }
        \(safeCSS)
        </style>
        </head>
        <body>
        <div id="app">\(canvas.html)</div>
        <script>
        window.cantrip = {
          state: \(stateJSON),
          resize: function(h) {
            try { window.webkit.messageHandlers.canvasResize.postMessage(Number(h) || document.body.scrollHeight); } catch (_) {}
          }
        };
        function __reportHeight() {
          try {
            const h = Math.ceil(Math.max(document.body.scrollHeight, document.documentElement.scrollHeight));
            if (h > 0) window.cantrip.resize(h);
          } catch (_) {}
        }
        window.addEventListener('load', __reportHeight);
        setTimeout(__reportHeight, 120);
        try {
          \(safeJS)
        } catch (err) {
          console.error(err);
        }
        setTimeout(__reportHeight, 240);
        </script>
        </body>
        </html>
        """
    }
}

final class FamiliarInlineCanvasSchemeHandler: NSObject, WKURLSchemeHandler {
    var html: String = ""

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url ?? URL(string: "\(CantripSpaceKit.scheme)://canvas/index.html")!
        let data = Data(html.utf8)
        let headers: [String: String] = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Security-Policy": CantripSpaceKit.contentSecurityPolicy,
            "Cache-Control": "no-store",
        ]
        if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
        } else {
            urlSchemeTask.didFailWithError(URLError(.cannotLoadFromNetwork))
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

final class FamiliarInlineCanvasCoordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    let schemeHandler = FamiliarInlineCanvasSchemeHandler()
    var lastSignature: String = ""
    var onResize: (CGFloat) -> Void

    init(onResize: @escaping (CGFloat) -> Void) {
        self.onResize = onResize
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "canvasResize" else { return }
        if let num = message.body as? NSNumber {
            let height = CGFloat(num.doubleValue)
            DispatchQueue.main.async { [weak self] in
                self?.onResize(height)
            }
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if url.scheme == CantripSpaceKit.scheme {
            decisionHandler(.allow)
            return
        }
        if navigationAction.navigationType == .linkActivated,
           let external = CantripSpaceKit.externalLinkURL(url) {
            CantripSpaceKit.openExternalLink(external)
        }
        decisionHandler(.cancel)
    }
}

#if os(iOS)
struct FamiliarInlineCanvasWebView: UIViewRepresentable {
    let canvas: CantripInlineCanvas
    let isDark: Bool
    let onResize: (CGFloat) -> Void

    func makeCoordinator() -> FamiliarInlineCanvasCoordinator {
        FamiliarInlineCanvasCoordinator(onResize: onResize)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: CantripSpaceKit.scheme)
        config.userContentController.add(context.coordinator, name: "canvasResize")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.onResize = onResize
        let signature = "\(canvas.id):\(isDark):\(canvas.html.hashValue):\(canvas.css.hashValue):\(canvas.js.hashValue)"
        guard context.coordinator.lastSignature != signature else { return }
        context.coordinator.lastSignature = signature
        context.coordinator.schemeHandler.html = FamiliarInlineCanvasHTML.document(for: canvas, isDark: isDark)
        let url = URL(string: "\(CantripSpaceKit.scheme)://canvas-\(canvas.id.lowercased())/index.html")!
        webView.load(URLRequest(url: url))
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: FamiliarInlineCanvasCoordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "canvasResize")
    }
}
#elseif os(macOS)
struct FamiliarInlineCanvasWebView: NSViewRepresentable {
    let canvas: CantripInlineCanvas
    let isDark: Bool
    let onResize: (CGFloat) -> Void

    func makeCoordinator() -> FamiliarInlineCanvasCoordinator {
        FamiliarInlineCanvasCoordinator(onResize: onResize)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: CantripSpaceKit.scheme)
        config.userContentController.add(context.coordinator, name: "canvasResize")
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onResize = onResize
        let signature = "\(canvas.id):\(isDark):\(canvas.html.hashValue):\(canvas.css.hashValue):\(canvas.js.hashValue)"
        guard context.coordinator.lastSignature != signature else { return }
        context.coordinator.lastSignature = signature
        context.coordinator.schemeHandler.html = FamiliarInlineCanvasHTML.document(for: canvas, isDark: isDark)
        let url = URL(string: "\(CantripSpaceKit.scheme)://canvas-\(canvas.id.lowercased())/index.html")!
        webView.load(URLRequest(url: url))
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: FamiliarInlineCanvasCoordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "canvasResize")
    }
}
#endif
