import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import WebKit

/// Full-screen sandboxed runner for an agent-built Space, with native confirmation sheets,
/// top-left Back navigation, live hot-reload when the agent edits the Space, live iPhone Duo
/// posture/fold viewport injection, and `window.cantrip` bridge.
struct FamiliarSpaceRunnerView: View {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let spaceID: String
    @Binding var showingEditSheet: Bool
    @Binding var showingDeleteConfirm: Bool
    let headerTrailingClearance: CGFloat

    @Environment(\.chatDisplayTraits) private var displayTraits
    @Environment(\.familiarHingeStatus) private var hingeStatus
    @Environment(\.familiarUsesTopBar) private var usesTopBar
    @Environment(\.simulatedFamiliarFold) private var simulatedFold

    @State private var pendingAction: PendingSpaceAction?
    @State private var pendingChatAsk: PendingChatAsk?
    @State private var editRequestText = ""
    @State private var isRefreshingData = false
    @State private var bridgeEvents = SpaceBridgeCoordinator()

    init(
        store: FamiliarStore,
        remote: CantripRemoteModel,
        spaceID: String,
        showingEditSheet: Binding<Bool> = .constant(false),
        showingDeleteConfirm: Binding<Bool> = .constant(false),
        headerTrailingClearance: CGFloat = 0
    ) {
        self.store = store
        self.remote = remote
        self.spaceID = spaceID
        _showingEditSheet = showingEditSheet
        _showingDeleteConfirm = showingDeleteConfirm
        self.headerTrailingClearance = headerTrailingClearance
    }

    private struct PendingSpaceAction: Identifiable {
        let id = UUID()
        let action: CantripSpaceAction
        let input: String
        let requestID: String
    }

    private struct PendingChatAsk: Identifiable {
        let id = UUID()
        let prompt: String
        let requestID: String
    }

    private var summary: CantripSpaceSummary? {
        store.activeSpaceDetail?.space ?? store.spaces.first(where: { $0.id == spaceID })
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                Divider().overlay(Color.white.opacity(0.08))
                contentArea
            }
        }
        .preferredColorScheme(.dark)
        .task(id: spaceID) {
            if store.activeSpaceDetail?.space.id != spaceID && !store.isLoadingSpace {
                await store.reloadActiveSpace(id: spaceID, silent: false)
            }
        }
        .alert(
            pendingAction?.action.confirmTitle ?? "Confirm action?",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { cancelPendingAction() } }
            )
        ) {
            Button(pendingAction?.action.label ?? "Run") { approvePendingAction() }
            Button("Cancel", role: .cancel) { cancelPendingAction() }
        } message: {
            Text(pendingAction?.action.confirmMessage ?? "")
        }
        .alert(
            "Ask Familiar from \(summary?.name ?? "this Space")?",
            isPresented: Binding(
                get: { pendingChatAsk != nil },
                set: { if !$0 { cancelPendingChatAsk() } }
            )
        ) {
            Button("Send to Chat") { approvePendingChatAsk() }
            Button("Cancel", role: .cancel) { cancelPendingChatAsk() }
        } message: {
            Text(pendingChatAsk?.prompt ?? "")
        }
        .confirmationDialog(
            "Delete \(summary?.name ?? "this Space")?",
            isPresented: $showingDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("Delete Space", role: .destructive) {
                Task { await store.deleteSpace(id: spaceID) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the Space and its saved state from your Mac.")
        }
        .sheet(isPresented: $showingEditSheet) {
            editSpaceSheet
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            // Top-left Back control per navigation HIG.
            Button {
                store.closeSpace()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Back")
                        .font(.system(size: 16, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.vertical, 6)
                .padding(.trailing, 8)
            }
            .accessibilityIdentifier("space.back")

            Spacer(minLength: 4)

            VStack(spacing: 1) {
                HStack(spacing: 5) {
                    if let summary {
                        Image(systemName: summary.symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color(hex: summary.accent) ?? .accentColor)
                        Text(summary.name)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        if summary.isPrivate {
                            Image(systemName: "lock.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("Space")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
                if let subtitle = summary?.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                Button {
                    editRequestText = ""
                    showingEditSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .accessibilityLabel("Edit Space with Familiar")
                .accessibilityIdentifier("space.edit")

                Button {
                    Task {
                        isRefreshingData = true
                        _ = await store.refreshActiveSpaceSources()
                        isRefreshingData = false
                    }
                } label: {
                    Group {
                        if isRefreshingData {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(Color.white.opacity(0.08), in: Circle())
                }
                .disabled(isRefreshingData)
                .accessibilityLabel("Refresh Space data")
                .accessibilityIdentifier("space.refresh")

                Menu {
                    Button {
                        Task {
                            isRefreshingData = true
                            _ = await store.refreshActiveSpaceSources()
                            isRefreshingData = false
                        }
                    } label: {
                        Label("Refresh Data", systemImage: "arrow.clockwise")
                    }

                    Button {
                        Task { await store.togglePinSpace(id: spaceID) }
                    } label: {
                        Label(
                            summary?.pinned == true ? "Unpin from Today" : "Pin to Today",
                            systemImage: summary?.pinned == true ? "pin.slash" : "pin"
                        )
                    }

                    Divider()

                    Button(role: .destructive) {
                        showingDeleteConfirm = true
                    } label: {
                        Label("Delete Space", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .accessibilityLabel("Space options")
                .accessibilityIdentifier("space.menu")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, max(14, headerTrailingClearance))
        .padding(.vertical, displayTraits.isFolded && displayTraits.isLandscape ? 6 : 10)
        .background(Color(red: 0.07, green: 0.078, blue: 0.115).ignoresSafeArea(edges: .top))
    }

    @ViewBuilder
    private var contentArea: some View {
        if let detail = store.activeSpaceDetail, detail.space.id == spaceID {
            GeometryReader { geo in
                let isPad = UIDevice.current.userInterfaceIdiom == .pad
                let fold = FamiliarDivisionReader.activeFold(in: geo, simulated: simulatedFold)
                let webSafeArea = EdgeInsets(top: 0, leading: 0, bottom: geo.safeAreaInsets.bottom, trailing: 0)
                var viewport = FamiliarSpaceViewport.resolve(
                    size: geo.size,
                    safeArea: webSafeArea,
                    traits: displayTraits,
                    hinge: hingeStatus,
                    foldRect: fold,
                    isPad: isPad
                )
                let resolvedViewport: FamiliarSpaceViewport = {
                    if usesTopBar {
                        viewport.hasVerticalBar = false
                        viewport.usesAppRail = false
                    }
                    return viewport
                }()
                FamiliarSpaceWebView(
                    detail: detail,
                    viewport: resolvedViewport,
                    bridge: bridgeEvents,
                    onStatePatch: { reqID, patch in
                        Task {
                            do {
                                let resp = try await store.saveSpaceState(id: spaceID, patch: patch, replace: nil)
                                bridgeEvents.resolve(reqID, ok: true, value: resp.state.mapValues(\.any))
                            } catch {
                                bridgeEvents.resolve(reqID, ok: false, value: error.localizedDescription)
                            }
                        }
                    },
                    onStateReplace: { reqID, state in
                        Task {
                            do {
                                let resp = try await store.saveSpaceState(id: spaceID, patch: nil, replace: state)
                                bridgeEvents.resolve(reqID, ok: true, value: resp.state.mapValues(\.any))
                            } catch {
                                bridgeEvents.resolve(reqID, ok: false, value: error.localizedDescription)
                            }
                        }
                    },
                    onDataRefresh: { reqID in
                        Task {
                            if let refreshed = await store.refreshActiveSpaceSources() {
                                let dataMap = refreshed.data.mapValues(\.any)
                                bridgeEvents.pushData(refreshed.data)
                                bridgeEvents.resolve(reqID, ok: true, value: dataMap)
                            } else {
                                bridgeEvents.resolve(reqID, ok: false, value: "Could not refresh data")
                            }
                        }
                    },
                    onActionRequest: { reqID, actionID, input in
                        guard let action = detail.actions.first(where: { $0.id == actionID }) else {
                            bridgeEvents.resolve(reqID, ok: false, value: "Unknown action \(actionID)")
                            return
                        }
                        pendingAction = PendingSpaceAction(action: action, input: input, requestID: reqID)
                    },
                    onChatAsk: { reqID, prompt in
                        pendingChatAsk = PendingChatAsk(prompt: prompt, requestID: reqID)
                    },
                    onToast: { msg in
                        store.showToast(msg)
                    }
                )
            }
            .ignoresSafeArea(.container, edges: .bottom)
        } else if store.isLoadingSpace {
            VStack(spacing: 12) {
                ProgressView().tint(.white)
                Text("Launching Space…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                Text("Couldn't load this Space.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Retry") {
                    Task { await store.reloadActiveSpace(id: spaceID, silent: false) }
                }
                .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var editSpaceSheet: some View {
        let sheetBackground = Color(red: 0.07, green: 0.078, blue: 0.115)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Tell Familiar what to add or change in **\(summary?.name ?? "this Space")**. It updates live without rebuilding the app.")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                    ZStack(alignment: .topLeading) {
                        if editRequestText.isEmpty {
                            Text("e.g. Add a dark chart for weekly totals or a quick filter bar…")
                                .font(.body)
                                .foregroundStyle(.white.opacity(0.35))
                                .padding(.horizontal, 15)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $editRequestText)
                            .font(.body)
                            .frame(minHeight: 120)
                            .padding(8)
                            .scrollContentBackground(.hidden)
                            .foregroundStyle(.white)
                    }
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(sheetBackground.ignoresSafeArea())
            .navigationTitle("Edit Space")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(sheetBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { showingEditSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Update") {
                        let req = editRequestText.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !req.isEmpty else { return }
                        showingEditSheet = false
                        let name = summary?.name ?? "this Space"
                        store.askFamiliarInChat("Update my Space “\(name)” (\(spaceID)): \(req)")
                    }
                    .disabled(editRequestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
        .familiarDismissKeyboardOnTap()
    }

    private func approvePendingAction() {
        guard let pending = pendingAction else { return }
        pendingAction = nil
        Task {
            do {
                let res = try await store.runConfirmedSpaceAction(
                    spaceID: spaceID, actionID: pending.action.id, input: pending.input
                )
                if res.result == "open", let raw = res.url, let url = URL(string: raw) {
                    #if canImport(UIKit)
                    await UIApplication.shared.open(url)
                    #endif
                }
                bridgeEvents.resolve(pending.requestID, ok: true, value: ["result": res.result, "message": res.message ?? ""])
            } catch {
                bridgeEvents.resolve(pending.requestID, ok: false, value: error.localizedDescription)
                store.showToast(error.localizedDescription)
            }
        }
    }

    private func cancelPendingAction() {
        guard let pending = pendingAction else { return }
        pendingAction = nil
        bridgeEvents.resolve(pending.requestID, ok: false, value: "Cancelled by user")
    }

    private func approvePendingChatAsk() {
        guard let pending = pendingChatAsk else { return }
        pendingChatAsk = nil
        bridgeEvents.resolve(pending.requestID, ok: true, value: ["sent": true])
        store.askFamiliarInChat(pending.prompt)
    }

    private func cancelPendingChatAsk() {
        guard let pending = pendingChatAsk else { return }
        pendingChatAsk = nil
        bridgeEvents.resolve(pending.requestID, ok: false, value: "Cancelled by user")
    }
}

#if canImport(UIKit)
private struct FamiliarSpaceWebView: UIViewRepresentable {
    let detail: CantripSpaceDetail
    let viewport: FamiliarSpaceViewport
    let bridge: SpaceBridgeCoordinator
    let onStatePatch: (String, [String: CantripAnyJSON]) -> Void
    let onStateReplace: (String, [String: CantripAnyJSON]) -> Void
    let onDataRefresh: (String) -> Void
    let onActionRequest: (String, String, String) -> Void
    let onChatAsk: (String, String) -> Void
    let onToast: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let html = FamiliarSpaceKit.buildHTML(detail: detail, viewport: viewport)
        let handler = FamiliarSpaceSchemeHandler(token: token, html: html)
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(handler, forURLScheme: FamiliarSpaceKit.scheme)
        config.userContentController.add(context.coordinator, name: "cantripSpace")
        config.allowsInlineMediaPlayback = true

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.05, green: 0.055, blue: 0.08, alpha: 1)
        webView.scrollView.backgroundColor = webView.backgroundColor
        // Avoid WebKit adding a mismatched bottom/side safe-area band on Duo; we inject exact insets via CSS vars.
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bouncesZoom = false
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        context.coordinator.schemeHandler = handler
        context.coordinator.isDocumentLoaded = false
        context.coordinator.loadedBundleRevision = detail.bundle.revision
        context.coordinator.loadedStateRevision = detail.stateRevision
        context.coordinator.bakedStateRevision = detail.stateRevision
        context.coordinator.bakedData = detail.data
        context.coordinator.latestDetail = detail
        context.coordinator.lastViewport = viewport
        bridge.webView = webView
        bridge.recordBakedData(detail.data)
        webView.load(URLRequest(url: handler.entryURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.latestDetail = detail
        bridge.webView = webView
        if context.coordinator.loadedBundleRevision != detail.bundle.revision {
            context.coordinator.isDocumentLoaded = false
            context.coordinator.loadedBundleRevision = detail.bundle.revision
            context.coordinator.loadedStateRevision = detail.stateRevision
            context.coordinator.bakedStateRevision = detail.stateRevision
            context.coordinator.bakedData = detail.data
            context.coordinator.lastViewport = viewport
            bridge.recordBakedData(detail.data)
            let html = FamiliarSpaceKit.buildHTML(detail: detail, viewport: viewport)
            context.coordinator.schemeHandler?.update(html: html)
            if let url = context.coordinator.schemeHandler?.entryURL {
                webView.load(URLRequest(url: url))
            }
        } else {
            if context.coordinator.isDocumentLoaded {
                if context.coordinator.loadedStateRevision != detail.stateRevision {
                    context.coordinator.loadedStateRevision = detail.stateRevision
                    bridge.pushState(detail.state.mapValues(\.any))
                }
                _ = bridge.pushDataIfChanged(detail.data)
            }
            if context.coordinator.lastViewport != viewport {
                context.coordinator.lastViewport = viewport
                if context.coordinator.isDocumentLoaded {
                    bridge.pushViewport(viewport)
                }
            }
        }
    }

    static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "cantripSpace")
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var parent: FamiliarSpaceWebView
        var schemeHandler: FamiliarSpaceSchemeHandler?
        var isDocumentLoaded = false
        var loadedBundleRevision: String = ""
        var loadedStateRevision: String = ""
        var bakedStateRevision: String = ""
        var bakedData: [String: CantripAnyJSON] = [:]
        var latestDetail: CantripSpaceDetail?
        var lastViewport: FamiliarSpaceViewport?

        init(parent: FamiliarSpaceWebView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in
                isDocumentLoaded = true
                if let latest = latestDetail {
                    if latest.stateRevision != bakedStateRevision {
                        loadedStateRevision = latest.stateRevision
                        parent.bridge.pushState(latest.state.mapValues(\.any))
                    }
                    if latest.data != bakedData {
                        parent.bridge.pushData(latest.data)
                    }
                }
                if let lastViewport {
                    parent.bridge.pushViewport(lastViewport)
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            // Only allow loading the Space's own isolated origin inside the WebView;
            // explicit user clicks on safe external links open in Safari/system handler.
            if let url = navigationAction.request.url,
               url.scheme == FamiliarSpaceKit.scheme,
               url.host == schemeHandler?.host {
                decisionHandler(.allow)
                return
            }
            if navigationAction.navigationType == .linkActivated,
               let external = FamiliarSpaceKit.externalLinkURL(navigationAction.request.url) {
                Task { @MainActor in
                    guard CantripSwipeTaps.allowsTap() else { return }
                    FamiliarSpaceKit.openExternalLink(external)
                }
            }
            decisionHandler(.cancel)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.navigationType == .linkActivated,
               let external = FamiliarSpaceKit.externalLinkURL(navigationAction.request.url) {
                Task { @MainActor in
                    guard CantripSwipeTaps.allowsTap() else { return }
                    FamiliarSpaceKit.openExternalLink(external)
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
                parent.onStatePatch(reqID, raw.mapValues(CantripAnyJSON.init(any:)))
            case "state.replace":
                let raw = body["state"] as? [String: Any] ?? [:]
                parent.onStateReplace(reqID, raw.mapValues(CantripAnyJSON.init(any:)))
            case "data.refresh":
                parent.onDataRefresh(reqID)
            case "action.run":
                let actionID = body["actionId"] as? String ?? ""
                let input = body["input"] as? String ?? ""
                parent.onActionRequest(reqID, actionID, input)
            case "chat.ask":
                let prompt = (body["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !prompt.isEmpty { parent.onChatAsk(reqID, prompt) }
            case "haptics.impact":
                let style = body["style"] as? String ?? "light"
                let feedback: UIImpactFeedbackGenerator.FeedbackStyle = style == "heavy" ? .heavy : style == "medium" ? .medium : .light
                UIImpactFeedbackGenerator(style: feedback).impactOccurred()
            case "haptics.notify":
                let kind = body["kind"] as? String ?? "success"
                let type: UINotificationFeedbackGenerator.FeedbackType = kind == "error" ? .error : kind == "warning" ? .warning : .success
                UINotificationFeedbackGenerator().notificationOccurred(type)
            case "toast":
                if let text = body["message"] as? String, !text.isEmpty {
                    parent.onToast(String(text.prefix(140)))
                }
            default:
                break
            }
        }
    }
}
#endif

extension Color {
    init?(hex: String?) {
        guard let hex = FamiliarSpaceKit.sanitizeHex(hex) else { return nil }
        let digits = hex.dropFirst()
        guard let value = UInt64(digits, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}
