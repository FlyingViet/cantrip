import SwiftUI

/// Live picture of the agent-only Chrome under an active reply while it is using browser tools
/// (`activity.browser`). Follows the page while browsing is active and hides automatically once
/// the agent finishes browsing or the reply ends. Tap to open the interactive inspector view.
struct CantripBrowserPreviewCard: View {
    @ObservedObject var remote: CantripRemoteModel
    let live: Bool
    var activityKey: String = ""
    var onAttach: ((CantripBrowserContextAttachment) -> Void)? = nil
    /// When provided, tapping the live card presents the inspector from a stable ancestor so
    /// finishing a reply never dismisses an open inspector session.
    var onOpenInspector: (() -> Void)? = nil
    @State private var image: UIImage?
    @State private var frame: CantripBrowserFrame?
    @State private var error: String?
    @State private var inactive = false
    @State private var expanded = false

    private var showsCard: Bool {
        CantripBrowserPreviewLogic.shouldDisplayCard(
            live: live,
            inactive: inactive,
            hasImage: image != nil,
            hasError: error != nil
        )
    }

    var body: some View {
        Group {
            if showsCard {
                Button {
                    if let onOpenInspector {
                        onOpenInspector()
                    } else {
                        expanded = true
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        ZStack(alignment: .topLeading) {
                            Rectangle().fill(Color.black.opacity(0.85))
                            if let image {
                                Image(uiImage: image).resizable().scaledToFit()
                            } else if let error {
                                Text(error)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                            }
                            CantripBrowserModeBadge(live: live && !inactive)
                                .padding(8)
                        }
                        .aspectRatio(16 / 10, contentMode: .fit)
                        .frame(maxWidth: 520)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.3)))
                        if let caption = frame.map({ $0.title.isEmpty ? $0.url : $0.title }) {
                            Text(caption)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 520, alignment: .leading)
                        }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if let image {
                        Button {
                            ChatImageClipboard.copy(image)
                            CantripAccessibility.announce("Copied image")
                        } label: {
                            Label("Copy Image", systemImage: "doc.on.doc")
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(live ? "Agent browser, live" : "Agent browser")
                .accessibilityValue(frame?.title ?? "")
                .accessibilityHint("Opens the interactive page inspector")
                .accessibilityAddTraits(.isButton)
            }
        }
        .task(id: "\(live)-\(activityKey)") { await poll() }
        #if os(iOS)
        .fullScreenCover(isPresented: $expanded) {
            CantripBrowserViewer(remote: remote, onDemand: false, onAttach: onAttach)
        }
        #else
        .sheet(isPresented: $expanded) {
            CantripBrowserViewer(remote: remote, onDemand: false, onAttach: onAttach)
                .frame(minWidth: 960, minHeight: 680)
        }
        #endif
    }

    /// Runs while the reply is live and the card is on screen (SwiftUI cancels it when it scrolls away or finishes).
    private func poll() async {
        guard live else {
            inactive = true
            return
        }
        inactive = false
        var seq: Int?
        repeat {
            var delay: Duration = .milliseconds(900)
            if !expanded && CantripBrowserViewer.openCount == 0 {
                do {
                    let result = try await remote.browserFrame(width: 960, after: image == nil ? nil : seq)
                    if !result.frame.active {
                        inactive = true
                        image = nil
                        frame = nil
                        error = nil
                        return
                    }
                    if let next = result.image { image = next }
                    frame = result.frame
                    error = nil
                    seq = result.frame.seq
                    if seq != nil { delay = .zero }
                } catch is CancellationError {
                    return
                } catch {
                    seq = nil
                    if CantripBrowserPreviewLogic.isInactiveError(error) {
                        inactive = true
                        image = nil
                        frame = nil
                        self.error = nil
                        return
                    }
                    if image == nil { self.error = error.localizedDescription }
                }
            }
            if delay > .zero { try? await Task.sleep(for: delay) }
        } while !Task.isCancelled
    }
}

/// Interactive frontend inspector view of the agent-only Chrome: live or on-demand streaming,
/// tap-to-pick DOM element selection with highlight overlay, passive console/network error
/// capture, and one-tap Attach to Prompt.
struct CantripBrowserViewer: View {
    /// Open viewers. Every card pauses while one is open (it shows the same tab).
    static var openCount = 0

    @ObservedObject var remote: CantripRemoteModel
    var onDemand: Bool = false
    var onAttach: ((CantripBrowserContextAttachment) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var frame: CantripBrowserFrame?
    @State private var error: String?
    @State private var ended = false
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var panOffset: CGSize = .zero
    @GestureState private var dragDelta: CGSize = .zero

    // Interactive inspector state (strictly in-memory).
    @State private var pickMode = false
    @State private var pickingPoint: CGPoint?
    @State private var pickedElement: CantripBrowserPickedElement?
    @State private var pickError: String?
    @State private var diagnostics: [CantripBrowserDiagnostic] = []
    @State private var diagnosticsTotal = 0
    @State private var showDiagnostics = false
    @State private var includeDiagnostics = true
    @State private var streamRetryNonce = 0

    private var imagePixelSize: CGSize {
        if let frame, frame.width > 0, frame.height > 0 {
            return CGSize(width: CGFloat(frame.width), height: CGFloat(frame.height))
        }
        return image?.size ?? .zero
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let image {
                    screenshotCanvas(image)
                } else if let error {
                    VStack(spacing: 12) {
                        Image(systemName: "globe")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(error)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        Button("Retry") {
                            self.error = nil
                            ended = false
                            streamRetryNonce += 1
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding()
                } else {
                    ProgressView()
                }

                if pickMode, pickedElement == nil, image != nil {
                    VStack {
                        Text("Tap any element on the page to inspect")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(CantripHomeTheme.accentBlue.opacity(0.92), in: Capsule())
                            .padding(.top, 10)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle(frame.map { $0.title.isEmpty ? "Agent Chrome" : $0.title } ?? "Agent Chrome")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { viewerToolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if frame != nil || pickedElement != nil || !diagnostics.isEmpty {
                    CantripBrowserInspectorTray(
                        frame: frame,
                        onDemand: onDemand,
                        ended: ended,
                        picked: pickedElement,
                        pickError: pickError,
                        diagnostics: diagnostics,
                        diagnosticsTotal: diagnosticsTotal,
                        showDiagnostics: $showDiagnostics,
                        includeDiagnostics: $includeDiagnostics,
                        onClearPick: {
                            pickedElement = nil
                            pickError = nil
                        },
                        onRefreshDiagnostics: {
                            Task { await loadDiagnostics() }
                        },
                        onAttach: onAttach != nil ? { attachCurrentContext() } : nil
                    )
                }
            }
        }
        .onAppear { Self.openCount += 1 }
        .onDisappear { Self.openCount -= 1 }
        .task(id: streamRetryNonce) { await streamFrames() }
    }

    @ToolbarContentBuilder
    private var viewerToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button {
                withAnimation(.snappy) {
                    pickMode.toggle()
                    if !pickMode { pickingPoint = nil }
                }
            } label: {
                Label("Pick Element", systemImage: pickMode ? "scope" : "viewfinder")
                    .labelStyle(.titleAndIcon)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(pickMode ? CantripHomeTheme.accentSky : .primary)
            }
            .disabled(image == nil || ended)
            .accessibilityLabel(pickMode ? "Exit Pick Element mode" : "Pick Element")
            .accessibilityIdentifier("browser.inspector.pickToggle")

            Button {
                withAnimation(.snappy) { showDiagnostics.toggle() }
                if showDiagnostics {
                    Task { await loadDiagnostics() }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle")
                        .foregroundStyle(diagnostics.isEmpty ? Color.primary : Color.orange)
                    if !diagnostics.isEmpty {
                        Text("\(diagnostics.count)")
                            .font(.caption2.monospacedDigit().weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.85), in: Capsule())
                    }
                }
            }
            .disabled(ended && diagnostics.isEmpty)
            .accessibilityLabel("Console and network errors, \(diagnostics.count)")
            .accessibilityIdentifier("browser.inspector.errorsToggle")
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
    }

    private func clampedPan(_ proposed: CGSize, in containerSize: CGSize, scale: CGFloat) -> CGSize {
        guard scale > 1 else { return .zero }
        let maxX = containerSize.width * (scale - 1) / 2
        let maxY = containerSize.height * (scale - 1) / 2
        return CGSize(
            width: min(max(proposed.width, -maxX), maxX),
            height: min(max(proposed.height, -maxY), maxY)
        )
    }

    private func screenshotCanvas(_ uiImage: UIImage) -> some View {
        GeometryReader { geo in
            let currentScale = min(max(zoom * pinch, 1), 4)
            let effectivePan = clampedPan(
                CGSize(width: panOffset.width + dragDelta.width, height: panOffset.height + dragDelta.height),
                in: geo.size,
                scale: currentScale
            )
            ZStack {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .accessibilityLabel("Live view of the agent browser")

                if let picked = pickedElement {
                    CantripBrowserHighlightOverlay(
                        picked: picked,
                        imageSize: imagePixelSize,
                        containerSize: geo.size
                    )
                }

                if let tap = pickingPoint {
                    ProgressView()
                        .tint(CantripHomeTheme.accentSky)
                        .padding(6)
                        .background(Color.black.opacity(0.65), in: Circle())
                        .position(tap)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 1).onEnded { value in
                    guard pickMode else { return }
                    handlePickTap(at: value.location, in: geo.size)
                }
            )
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { _ in
                    guard !pickMode else { return }
                    withAnimation {
                        if zoom > 1 {
                            zoom = 1
                            panOffset = .zero
                        } else {
                            zoom = 2
                        }
                    }
                }
            )
            .scaleEffect(currentScale)
            .offset(effectivePan)
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .updating($dragDelta) { value, state, _ in
                        guard zoom > 1, !pickMode else { return }
                        state = value.translation
                    }
                    .onEnded { value in
                        guard zoom > 1, !pickMode else { return }
                        panOffset = clampedPan(
                            CGSize(width: panOffset.width + value.translation.width,
                                   height: panOffset.height + value.translation.height),
                            in: geo.size,
                            scale: zoom
                        )
                    }
            )
            .gesture(
                MagnificationGesture()
                    .updating($pinch) { value, state, _ in state = value }
                    .onEnded {
                        zoom = min(max(zoom * $0, 1), 4)
                        panOffset = clampedPan(panOffset, in: geo.size, scale: zoom)
                    }
            )
        }
    }

    private func handlePickTap(at location: CGPoint, in containerSize: CGSize) {
        guard let normalized = CantripBrowserCoordinateMapper.normalizedPoint(
            for: location,
            imageSize: imagePixelSize,
            in: containerSize
        ) else { return }
        pickingPoint = location
        pickError = nil
        Task {
            do {
                let element = try await remote.browserPick(
                    x: Double(normalized.x),
                    y: Double(normalized.y),
                    onDemand: onDemand || frame?.active != true
                )
                pickedElement = element
                pickingPoint = nil
                await loadDiagnostics()
            } catch is CancellationError {
                pickingPoint = nil
            } catch CantripRemoteError.http(404, let msg) {
                pickingPoint = nil
                pickError = msg.isEmpty ? "No element found there (or update Cantrip on your Mac)." : msg
            } catch {
                pickingPoint = nil
                pickError = error.localizedDescription
            }
        }
    }

    private func loadDiagnostics() async {
        do {
            let snapshot = try await remote.browserDiagnostics(onDemand: onDemand || frame?.active != true)
            diagnostics = snapshot.entries
            diagnosticsTotal = snapshot.totalCaptured
        } catch {
            // Older hosts without /api/v1/browser/diagnostics or transient errors stay quiet.
        }
    }

    private func attachCurrentContext() {
        guard let onAttach else { return }
        let selectedDiagnostics = includeDiagnostics ? diagnostics : []
        let preparedCrop: ChatImageAttachment? = pickedElement?.cropJPEG.flatMap { data in
            try? ImageAttachmentProcessor.prepare(data)
        }
        let attachment = CantripBrowserContextAttachment(
            url: pickedElement?.url ?? frame?.url ?? "",
            title: pickedElement?.title ?? frame?.title ?? "",
            viewportWidth: pickedElement?.viewportWidth ?? frame?.viewportWidth ?? frame?.width,
            viewportHeight: pickedElement?.viewportHeight ?? frame?.viewportHeight ?? frame?.height,
            element: pickedElement,
            diagnostics: selectedDiagnostics,
            cropImage: preparedCrop
        )
        onAttach(attachment)
        dismiss()
    }

    private func streamFrames() async {
        var seq: Int?
        var lastDiagnosticsRefresh = Date.distantPast
        while !Task.isCancelled {
            var delay: Duration = .seconds(1)
            do {
                let result = try await remote.browserFrame(
                    width: 1600,
                    after: image == nil ? nil : seq,
                    onDemand: onDemand
                )
                let previousURL = frame?.url
                if let next = result.image { image = next }
                frame = result.frame
                if let previousURL, previousURL != result.frame.url {
                    // Page navigated: drop any highlight/selection from the previous page.
                    pickedElement = nil
                    pickError = nil
                }
                error = nil
                ended = false
                if !onDemand && !result.frame.active {
                    ended = true
                    return
                }
                if Date().timeIntervalSince(lastDiagnosticsRefresh) >= 2.5 {
                    lastDiagnosticsRefresh = Date()
                    await loadDiagnostics()
                }
                seq = result.frame.seq
                delay = seq == nil ? .milliseconds(350) : .zero
            } catch is CancellationError {
                return
            } catch CantripRemoteError.http(403, let message) {
                // Page became private or blocked: immediately clear any cached frame, pick & diagnostics.
                seq = nil
                image = nil
                frame = nil
                pickedElement = nil
                pickingPoint = nil
                diagnostics = []
                diagnosticsTotal = 0
                pickMode = false
                self.error = message.isEmpty ? "This page is private and isn't shown in the preview." : message
                return
            } catch {
                seq = nil
                if CantripBrowserPreviewLogic.isInactiveError(error) {
                    ended = true
                    if image == nil {
                        self.error = onDemand
                            ? "No inspectable page is open in Agent Chrome."
                            : "The agent browser session has ended."
                    }
                    return
                }
                self.error = error.localizedDescription
            }
            if delay > .zero { try? await Task.sleep(for: delay) }
        }
    }
}
