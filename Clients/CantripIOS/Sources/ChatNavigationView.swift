import SwiftUI

struct ChatNavigationView<Sidebar: View, Content: View, PersistentSidebar: View, PersistentRail: View, DuoTopBar: View, Inspector: View, SpaceOverlay: View>: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Binding var isTabListPresented: Bool
    let hasTabs: Bool
    let canSelectTabs: Bool
    var isReorderingTabs = false
    var allowsSidebar = UIDevice.current.userInterfaceIdiom == .pad
    /// iPhone Duo unfolded: a Gateway Mac-style sidebar beside (or over) the one stack, in place
    /// of the drawer. The stack keeps its identity, so drafts and scroll positions survive folding.
    var showsPersistentSidebar = false
    /// The persistent sidebar slides over the chat instead of narrowing it when the window can't
    /// fit both (split screen, or unfolded upright); this reports which, and closes it on a tap outside.
    var sidebarOverlays: Binding<Bool> = .constant(false)
    var dismissPersistentSidebar: () -> Void = {}
    /// Collapsible right Inspector pane (Concept 2) on wide screens (iPad regular width & unfolded Duo).
    var showsInspector = false
    var inspectorWidth: CGFloat = CantripHomeTheme.inspectorCompactWidth
    var dismissInspector: () -> Void = {}
    /// True on every iPhone Duo pose: replaces the right vertical bar / rail with a single full-width
    /// inline top bar (or compact left-aligned time + battery strip while a Space is open).
    var usesDuoTopBar = false
    /// True to show the full inline top bar; false while an interactive Space owns its own header.
    var showsDuoTopBar = true
    /// True while a full-screen Space overlay is presented above the stable navigation shell
    /// (keeps sidebar, top bar, and Spaces grid widths untouched so opening/closing never reflows).
    var isSpaceOverlayPresented = false
    /// Suppresses SwiftUI's slide-out transition after an interactive swipe already moved the Space off screen.
    var spaceDismissedBySwipe = false
    var onDismissSpaceBySwipe: () -> Void = {}
    /// Allows swiping right from anywhere to open the unfolded Duo sidebar when closed.
    var canSwipeOpenPersistentSidebar = false
    var openPersistentSidebar: () -> Void = {}
    var onContainerSizeChange: (CGSize) -> Void = { _ in }
    @ViewBuilder var sidebar: (_ isModal: Bool, _ dismiss: @escaping () -> Void) -> Sidebar
    @ViewBuilder var content: () -> Content
    @ViewBuilder var persistentSidebar: () -> PersistentSidebar
    /// iPhone Duo unfolded upright legacy rail slot (empty when `usesDuoTopBar` is active).
    @ViewBuilder var persistentRail: () -> PersistentRail
    /// Single-row inline horizontal top bar rendered on iPhone Duo with its camera/corner-safe layout.
    @ViewBuilder var duoTopBar: (_ layout: CantripDuoTopBarLayout) -> DuoTopBar
    /// Collapsible trailing Inspector column for wide screens (iPad & unfolded Duo).
    @ViewBuilder var inspector: () -> Inspector
    /// Full-screen Space overlay rendered smoothly above any shell without resizing the screen beneath.
    @ViewBuilder var duoSpaceOverlay: (_ layout: CantripDuoTopBarLayout?) -> SpaceOverlay

    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var containerWidth: CGFloat = 0
    @State private var splitDetailWidth: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The chat keeps at least this width beside the sidebar; narrower, the sidebar overlays it.
    static var minimumChatWidthBesideSidebar: CGFloat { 400 }

    static func overlaysSidebar(containerWidth: CGFloat, sidebarWidth: CGFloat = CantripDuoSidebar.width) -> Bool {
        containerWidth > 0 && containerWidth - sidebarWidth < minimumChatWidthBesideSidebar
    }

    static func overlaysInspector(
        containerWidth: CGFloat,
        inspectorWidth: CGFloat,
        leftColumnWidth: CGFloat = 0
    ) -> Bool {
        containerWidth > 0 && containerWidth - leftColumnWidth - inspectorWidth < minimumChatWidthBesideSidebar
    }

    private var overlays: Bool { Self.overlaysSidebar(containerWidth: containerWidth) }
    private var activeSideBySideLeftWidth: CGFloat {
        (showsPersistentSidebar && !overlays) ? CantripDuoSidebar.width : 0
    }
    private var inspectorOverlays: Bool {
        Self.overlaysInspector(
            containerWidth: containerWidth,
            inspectorWidth: inspectorWidth,
            leftColumnWidth: activeSideBySideLeftWidth
        )
    }

    private var usesSidebar: Bool {
        allowsSidebar && hasTabs && horizontalSizeClass == .regular
    }

    private var splitVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { usesSidebar ? columnVisibility : .detailOnly },
            set: { if usesSidebar { columnVisibility = $0 } }
        )
    }

    private var drawerPresentation: Binding<Bool> {
        Binding(
            get: { !usesSidebar && !showsPersistentSidebar && hasTabs && isTabListPresented },
            set: { isTabListPresented = $0 }
        )
    }

    var body: some View {
        Group {
            // Device idiom is stable across folding; size-dependent stacks would
            // recreate the transcript and its scroll position.
            if allowsSidebar {
                splitNavigation
            } else if usesDuoTopBar {
                duoShell
            } else {
                standardPhoneShell
            }
        }
        .cantripTabDrawer(
            isPresented: drawerPresentation,
            isEnabled: hasTabs && (canSelectTabs || isReorderingTabs) && !usesSidebar && !showsPersistentSidebar && !canSwipeOpenPersistentSidebar && !isSpaceOverlayPresented
        ) {
            sidebar(true, { isTabListPresented = false })
        }
        .onChange(of: usesSidebar) { _, _ in
            isTabListPresented = false
            columnVisibility = .all
        }
        .onChange(of: hasTabs) { _, _ in
            isTabListPresented = false
        }
        .onChange(of: showsPersistentSidebar) { _, _ in
            isTabListPresented = false
        }
        .onChange(of: isTabListPresented) { _, presented in
            if usesSidebar && presented {
                columnVisibility = .all
                isTabListPresented = false
            }
        }
    }

    private var standardPhoneShell: some View {
        ZStack(alignment: .topLeading) {
            HStack(spacing: 0) {
                if showsPersistentSidebar, !overlays {
                    persistentSidebar()
                    Divider().ignoresSafeArea()
                }
                NavigationStack { content() }
                persistentRail()
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                containerWidth = size.width
                onContainerSizeChange(size)
            }
            .overlay(alignment: .leading) {
                if !isSpaceOverlayPresented { overlaySidebar }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsPersistentSidebar && overlays)
            .allowsHitTesting(!isSpaceOverlayPresented)
            .accessibilityHidden(isSpaceOverlayPresented)

            if isSpaceOverlayPresented {
                StandardSpaceOverlayLayer(
                    onDismissBySwipe: onDismissSpaceBySwipe,
                    overlay: { duoSpaceOverlay(nil) }
                )
                .zIndex(50)
                .transition(spaceDismissedBySwipe ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing)))
            }
        }
        .onChange(of: overlays, initial: true) { _, value in sidebarOverlays.wrappedValue = value }
    }

    /// Full-width iPhone Duo shell matching desktop & Familiar: single seamless inline horizontal top bar
    /// clear of hardware corners & cameras, left-aligned time & battery, swipe-right/swipe-left sidebar,
    /// and a full-screen Space overlay that glides above the stable shell without resizing the grid beneath.
    private var duoShell: some View {
        GeometryReader { geo in
            duoShellBody(geo: geo)
        }
        .onChange(of: overlays, initial: true) { _, value in sidebarOverlays.wrappedValue = value }
    }

    private func duoShellBody(geo: GeometryProxy) -> some View {
        let safe = geo.safeAreaInsets
        let liveOverlays = Self.overlaysSidebar(containerWidth: geo.size.width)
        let liveLeftWidth: CGFloat = (showsPersistentSidebar && !liveOverlays) ? CantripDuoSidebar.width : 0
        let liveInspectorOverlays = Self.overlaysInspector(
            containerWidth: geo.size.width,
            inspectorWidth: inspectorWidth,
            leftColumnWidth: liveLeftWidth
        )
        let screen = CGSize(
            width: geo.size.width + safe.leading + safe.trailing,
            height: geo.size.height + safe.top + safe.bottom
        )
        let occlusions = CantripDuoLayoutMetrics.screenOcclusions(in: geo)
        let corners = CantripDuoLayoutMetrics.cornerInsets(in: geo)
        let topLayout = CantripDuoLayoutMetrics.topBarLayout(
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            corners: corners,
            isLandscape: screen.width > screen.height
        )
        let showingInlineRootTopBar = showsDuoTopBar || isSpaceOverlayPresented
        let topChromeHeight = isSpaceOverlayPresented
            ? topLayout.headerBackgroundHeight
            : (showsDuoTopBar ? topLayout.headerBackgroundHeight : (safe.top + topLayout.spaceStatusTopPadding))

        return ZStack(alignment: .topLeading) {
            // Underlying navigation shell keeps stable geometry and visible top bar so interactive
            // swipe-back smoothly reveals the real previous screen right behind the Space.
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    CantripHomeTheme.canvasBackground
                        .frame(height: topChromeHeight)
                    if showsDuoTopBar || isSpaceOverlayPresented {
                        Divider().overlay(CantripHomeTheme.hairline)
                    }

                    DuoShellColumns(
                        showsPersistentSidebar: showsPersistentSidebar,
                        canSwipeOpenPersistentSidebar: canSwipeOpenPersistentSidebar,
                        liveOverlays: liveOverlays,
                        showsInspector: showsInspector,
                        liveInspectorOverlays: liveInspectorOverlays,
                        isSpaceOverlayPresented: isSpaceOverlayPresented,
                        inspectorWidth: inspectorWidth,
                        spaceLeadingInset: topLayout.spaceHeaderLeadingInset,
                        spaceTrailingInset: topLayout.spaceHeaderTrailingInset,
                        openPersistentSidebar: openPersistentSidebar,
                        dismissPersistentSidebar: dismissPersistentSidebar,
                        dismissInspector: dismissInspector,
                        persistentSidebar: persistentSidebar,
                        content: content,
                        inspector: inspector
                    )
                    .padding(.leading, safe.leading)
                    .padding(.trailing, safe.trailing)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(CantripHomeTheme.canvasBackground)

                if showingInlineRootTopBar {
                    duoTopBar(topLayout)
                        .frame(width: topLayout.barRect.width, height: topLayout.barRect.height)
                        .offset(x: topLayout.barRect.minX, y: topLayout.barRect.minY)
                } else {
                    CantripDuoStatusStrip(hasLeadingCornerInset: topLayout.spaceStatusRect.minX > safe.leading)
                        .frame(width: topLayout.spaceStatusRect.width, height: topLayout.spaceStatusRect.height)
                        .offset(x: topLayout.spaceStatusRect.minX, y: topLayout.spaceStatusRect.minY)
                        .allowsHitTesting(false)
                }
            }
            .allowsHitTesting(!isSpaceOverlayPresented)
            .accessibilityHidden(isSpaceOverlayPresented)

            if isSpaceOverlayPresented {
                DuoSpaceOverlayLayer(
                    safe: safe,
                    topLayout: topLayout,
                    onDismissBySwipe: onDismissSpaceBySwipe,
                    overlay: { duoSpaceOverlay($0) }
                )
                .zIndex(50)
                .transition(spaceDismissedBySwipe ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing)))
            }
        }
        .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
        .onChange(of: geo.size, initial: true) { _, newSize in
            containerWidth = newSize.width
            onContainerSizeChange(newSize)
        }
    }

    /// The sidebar over a dimmed chat, for windows too narrow to show both side by side.
    @ViewBuilder private var overlaySidebar: some View {
        if showsPersistentSidebar, overlays {
            overlaySidebarContent
        }
    }

    private var overlaySidebarContent: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.4)
                .ignoresSafeArea(.container, edges: .bottom)
                .contentShape(Rectangle())
                .onTapGesture(perform: dismissPersistentSidebar)
                .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                    if CantripDrawerGesture.shouldClose(translation: value.translation) { dismissPersistentSidebar() }
                })
                .accessibilityHidden(true)
                .transition(.opacity)
            HStack(spacing: 0) {
                persistentSidebar()
                Rectangle()
                    .fill(CantripHomeTheme.hairline)
                    .frame(width: 1)
                    .ignoresSafeArea(.container, edges: .bottom)
            }
            // A swipe left anywhere over the sidebar puts it away, as over the dimmed chat.
            .cantripSwipeAwayGesture(dismissPersistentSidebar)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, dismissPersistentSidebar)
            .transition(reduceMotion ? .opacity : .move(edge: .leading))
        }
    }

    private var overlayInspectorContent: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.4)
                .ignoresSafeArea(.container, edges: .bottom)
                .contentShape(Rectangle())
                .onTapGesture(perform: dismissInspector)
                .accessibilityHidden(true)
                .transition(.opacity)
            HStack(spacing: 0) {
                Rectangle()
                    .fill(CantripHomeTheme.hairline)
                    .frame(width: 1)
                    .ignoresSafeArea(.container, edges: .bottom)
                inspector()
                    .frame(width: inspectorWidth)
            }
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, dismissInspector)
            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
        }
    }

    private var splitInspectorOverlays: Bool {
        splitDetailWidth > 0 && splitDetailWidth - inspectorWidth < Self.minimumChatWidthBesideSidebar
    }

    private var splitNavigation: some View {
        NavigationSplitView(
            columnVisibility: splitVisibility,
            preferredCompactColumn: .constant(.detail)
        ) {
            if hasTabs {
                sidebar(false, { columnVisibility = .detailOnly })
                    .disabled(!canSelectTabs)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 340)
                    .toolbar(.hidden, for: .navigationBar)
            }
        } detail: {
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    content()
                        .toolbar(removing: .sidebarToggle)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showsInspector, !splitInspectorOverlays {
                        Rectangle()
                            .fill(CantripHomeTheme.hairline)
                            .frame(width: 1)
                            .ignoresSafeArea()
                        inspector()
                            .frame(width: inspectorWidth)
                            .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsInspector && !splitInspectorOverlays)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    splitDetailWidth = size.width
                    onContainerSizeChange(size)
                }
                .overlay(alignment: .trailing) {
                    if !isSpaceOverlayPresented, showsInspector, splitInspectorOverlays {
                        overlayInspectorContent
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsInspector && splitInspectorOverlays)
                .allowsHitTesting(!isSpaceOverlayPresented)
                .accessibilityHidden(isSpaceOverlayPresented)

                if isSpaceOverlayPresented {
                    StandardSpaceOverlayLayer(
                        onDismissBySwipe: onDismissSpaceBySwipe,
                        overlay: { duoSpaceOverlay(nil) }
                    )
                    .zIndex(50)
                    .transition(spaceDismissedBySwipe ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing)))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
    }
}

extension ChatNavigationView where DuoTopBar == EmptyView, Inspector == EmptyView, SpaceOverlay == EmptyView {
    @MainActor
    init(
        isTabListPresented: Binding<Bool>,
        hasTabs: Bool,
        canSelectTabs: Bool,
        isReorderingTabs: Bool = false,
        allowsSidebar: Bool? = nil,
        showsPersistentSidebar: Bool = false,
        sidebarOverlays: Binding<Bool> = .constant(false),
        dismissPersistentSidebar: @escaping () -> Void = {},
        @ViewBuilder sidebar: @escaping (_ isModal: Bool, _ dismiss: @escaping () -> Void) -> Sidebar,
        @ViewBuilder content: @escaping () -> Content,
        @ViewBuilder persistentSidebar: @escaping () -> PersistentSidebar,
        @ViewBuilder persistentRail: @escaping () -> PersistentRail
    ) {
        self.init(
            isTabListPresented: isTabListPresented, hasTabs: hasTabs, canSelectTabs: canSelectTabs,
            isReorderingTabs: isReorderingTabs,
            allowsSidebar: allowsSidebar ?? (UIDevice.current.userInterfaceIdiom == .pad),
            showsPersistentSidebar: showsPersistentSidebar,
            sidebarOverlays: sidebarOverlays,
            dismissPersistentSidebar: dismissPersistentSidebar,
            showsInspector: false,
            dismissInspector: {},
            usesDuoTopBar: false,
            showsDuoTopBar: false,
            isSpaceOverlayPresented: false,
            canSwipeOpenPersistentSidebar: false,
            openPersistentSidebar: {},
            onContainerSizeChange: { _ in },
            sidebar: sidebar, content: content,
            persistentSidebar: persistentSidebar,
            persistentRail: persistentRail,
            duoTopBar: { _ in EmptyView() },
            inspector: { EmptyView() },
            duoSpaceOverlay: { _ in EmptyView() }
        )
    }
}

extension ChatNavigationView where PersistentSidebar == EmptyView, PersistentRail == EmptyView, DuoTopBar == EmptyView, Inspector == EmptyView, SpaceOverlay == EmptyView {
    @MainActor
    init(
        isTabListPresented: Binding<Bool>,
        hasTabs: Bool,
        canSelectTabs: Bool,
        isReorderingTabs: Bool = false,
        allowsSidebar: Bool? = nil,
        @ViewBuilder sidebar: @escaping (_ isModal: Bool, _ dismiss: @escaping () -> Void) -> Sidebar,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            isTabListPresented: isTabListPresented, hasTabs: hasTabs, canSelectTabs: canSelectTabs,
            isReorderingTabs: isReorderingTabs,
            allowsSidebar: allowsSidebar ?? (UIDevice.current.userInterfaceIdiom == .pad),
            showsPersistentSidebar: false,
            sidebar: sidebar, content: content, persistentSidebar: { EmptyView() },
            persistentRail: { EmptyView() }
        )
    }
}

/// Extracted Duo split columns + overlay panes so SwiftUI evaluates the shell in shallow
/// AttributeGraph nodes instead of nesting 6 closures capturing all 7 generic parameters of
/// `ChatNavigationView` on iOS's 1 MB main-thread stack.
private struct DuoShellColumns<Content: View, PersistentSidebar: View, Inspector: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    let showsPersistentSidebar: Bool
    let canSwipeOpenPersistentSidebar: Bool
    let liveOverlays: Bool
    let showsInspector: Bool
    let liveInspectorOverlays: Bool
    let isSpaceOverlayPresented: Bool
    let inspectorWidth: CGFloat
    let spaceLeadingInset: CGFloat
    let spaceTrailingInset: CGFloat
    let openPersistentSidebar: () -> Void
    let dismissPersistentSidebar: () -> Void
    let dismissInspector: () -> Void
    @ViewBuilder let persistentSidebar: () -> PersistentSidebar
    @ViewBuilder let content: () -> Content
    @ViewBuilder let inspector: () -> Inspector

    @State private var sidebarDragProgress: CGFloat? = nil
    @State private var sidebarDragStartProgress: CGFloat = 0
    @State private var isSidebarSettling = false
    @State private var suppressSidebarTransition = false
    @State private var animationGeneration = 0

    private var isRightToLeft: Bool { layoutDirection == .rightToLeft }
    private var directionSign: CGFloat { isRightToLeft ? -1 : 1 }
    private var sidebarTotalWidth: CGFloat { CantripDuoSidebar.width + 1 }
    private var isSidebarVisible: Bool { showsPersistentSidebar || sidebarDragProgress != nil }
    private var effectiveSidebarProgress: CGFloat { sidebarDragProgress ?? (showsPersistentSidebar ? 1 : 0) }

    var body: some View {
        let sideBySideMounted = !liveOverlays && isSidebarVisible
        let overlayMounted = !isSpaceOverlayPresented && liveOverlays && isSidebarVisible
        let progress = effectiveSidebarProgress

        HStack(spacing: 0) {
            if sideBySideMounted {
                HStack(spacing: 0) {
                    persistentSidebar()
                        .frame(width: CantripDuoSidebar.width)
                    Rectangle()
                        .fill(CantripHomeTheme.hairline)
                        .frame(width: 1)
                        .ignoresSafeArea()
                }
                .frame(width: max(0, sidebarTotalWidth * progress), alignment: .trailing)
                .clipped()
                .allowsHitTesting(sidebarDragProgress == nil)
                .transition(
                    suppressSidebarTransition
                        ? .identity
                        : (reduceMotion ? .opacity : .move(edge: .leading))
                )
                .transaction { t in
                    if suppressSidebarTransition && sidebarDragProgress == nil {
                        t.animation = nil
                    }
                }
            }
            NavigationStack { content() }
                .environment(\.cantripDuoSpaceLeadingInset, spaceLeadingInset)
                .environment(\.cantripDuoSpaceTrailingInset, spaceTrailingInset)
            if showsInspector, !liveInspectorOverlays {
                Rectangle()
                    .fill(CantripHomeTheme.hairline)
                    .frame(width: 1)
                    .ignoresSafeArea()
                inspector()
                    .frame(width: inspectorWidth)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsInspector && !liveInspectorOverlays)
        .background {
            #if os(iOS)
            CantripDrawerPanInstaller(
                isMenuOpen: showsPersistentSidebar,
                canOpen: !isSpaceOverlayPresented && canSwipeOpenPersistentSidebar && !showsPersistentSidebar && !isSidebarSettling,
                canClose: !isSpaceOverlayPresented && showsPersistentSidebar && !isSidebarSettling,
                closeStripWidth: liveOverlays ? nil : (CantripDuoSidebar.width + 20),
                isRightToLeft: isRightToLeft,
                onBegan: { tx in beginSidebarDrag(signedTranslationX: tx) },
                onChanged: { tx in updateSidebarDrag(signedTranslationX: tx) },
                onEnded: { tx, vx in endSidebarDrag(signedTranslationX: tx, signedVelocityX: vx) },
                onCancelled: { cancelSidebarDrag() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #endif
        }
        .overlay(alignment: isRightToLeft ? .trailing : .leading) {
            if overlayMounted {
                ZStack(alignment: isRightToLeft ? .trailing : .leading) {
                    Color.black.opacity(0.4 * progress)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if sidebarDragProgress == nil { dismissPersistentSidebar() }
                        }
                        .accessibilityHidden(true)
                        .transition(suppressSidebarTransition ? .identity : .opacity)
                    HStack(spacing: 0) {
                        persistentSidebar()
                            .frame(width: CantripDuoSidebar.width)
                        Rectangle()
                            .fill(CantripHomeTheme.hairline)
                            .frame(width: 1)
                            .ignoresSafeArea(.container, edges: .bottom)
                    }
                    .shadow(
                        color: progress > 0.01 ? Color.black.opacity(0.35 * progress) : .clear,
                        radius: 14,
                        x: directionSign * 4,
                        y: 0
                    )
                    .offset(x: -directionSign * sidebarTotalWidth * (1 - progress))
                    .allowsHitTesting(sidebarDragProgress == nil)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape, dismissPersistentSidebar)
                    .transition(
                        suppressSidebarTransition
                            ? .identity
                            : (reduceMotion ? .opacity : .offset(x: -directionSign * sidebarTotalWidth))
                    )
                }
                .transaction { t in
                    if suppressSidebarTransition && sidebarDragProgress == nil {
                        t.animation = nil
                    }
                }
            }
        }
        .overlay(alignment: .trailing) {
            if !isSpaceOverlayPresented, showsInspector, liveInspectorOverlays {
                ZStack(alignment: .trailing) {
                    Color.black.opacity(0.4)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: dismissInspector)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(CantripHomeTheme.hairline)
                            .frame(width: 1)
                            .ignoresSafeArea(.container, edges: .bottom)
                        inspector()
                            .frame(width: inspectorWidth)
                    }
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape, dismissInspector)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                }
            }
        }
        .animation(suppressSidebarTransition || reduceMotion ? nil : .easeOut(duration: 0.22), value: showsPersistentSidebar && liveOverlays)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsInspector && liveInspectorOverlays)
        .onChange(of: isSpaceOverlayPresented) { _, presented in
            if presented { resetSidebarDrag() }
        }
        .onChange(of: liveOverlays) { _, _ in
            resetSidebarDrag()
        }
    }

    private func resetSidebarDrag() {
        animationGeneration += 1
        isSidebarSettling = false
        sidebarDragProgress = nil
        suppressSidebarTransition = false
    }

    private func beginSidebarDrag(signedTranslationX: CGFloat) {
        animationGeneration += 1
        isSidebarSettling = false
        let start: CGFloat = sidebarDragProgress ?? (showsPersistentSidebar ? 1 : 0)
        sidebarDragStartProgress = start
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            suppressSidebarTransition = true
            sidebarDragProgress = CantripDrawerGesture.progress(
                startProgress: start,
                signedTranslationX: signedTranslationX,
                panelWidth: CantripDuoSidebar.width
            )
        }
    }

    private func updateSidebarDrag(signedTranslationX: CGFloat) {
        guard !isSidebarSettling else { return }
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            sidebarDragProgress = CantripDrawerGesture.progress(
                startProgress: sidebarDragStartProgress,
                signedTranslationX: signedTranslationX,
                panelWidth: CantripDuoSidebar.width
            )
        }
    }

    private func endSidebarDrag(signedTranslationX: CGFloat, signedVelocityX: CGFloat) {
        let current = CantripDrawerGesture.progress(
            startProgress: sidebarDragStartProgress,
            signedTranslationX: signedTranslationX,
            panelWidth: CantripDuoSidebar.width
        )
        let shouldOpen = CantripDrawerGesture.shouldSettleOpen(
            startedOpen: showsPersistentSidebar,
            progress: current,
            signedTranslationX: signedTranslationX,
            signedVelocityX: signedVelocityX,
            panelWidth: CantripDuoSidebar.width
        )
        settleSidebar(toOpen: shouldOpen, from: current, signedVelocityX: signedVelocityX)
    }

    private func cancelSidebarDrag() {
        guard let current = sidebarDragProgress else { return }
        settleSidebar(toOpen: showsPersistentSidebar, from: current, signedVelocityX: 0)
    }

    private func settleSidebar(toOpen: Bool, from current: CGFloat, signedVelocityX: CGFloat) {
        let target: CGFloat = toOpen ? 1 : 0
        let duration = CantripDrawerGesture.settleDuration(
            from: current,
            to: target,
            signedVelocityX: signedVelocityX,
            panelWidth: CantripDuoSidebar.width
        )
        animationGeneration += 1
        let gen = animationGeneration
        isSidebarSettling = true

        if toOpen && !showsPersistentSidebar {
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                openPersistentSidebar()
            }
        }

        cantripRunDrawerSettleAnimation(duration: duration, reduceMotion: reduceMotion) {
            sidebarDragProgress = target
        } completion: {
            guard animationGeneration == gen else { return }
            isSidebarSettling = false
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                if !toOpen && showsPersistentSidebar {
                    suppressSidebarTransition = true
                    dismissPersistentSidebar()
                }
                sidebarDragProgress = nil
                if toOpen {
                    suppressSidebarTransition = false
                }
            }
            if !toOpen {
                DispatchQueue.main.async {
                    if animationGeneration == gen, sidebarDragProgress == nil {
                        suppressSidebarTransition = false
                    }
                }
            }
        }
    }
}

/// Extracted full-screen Duo Space overlay with interactive leading-edge swipe-back.
private struct DuoSpaceOverlayLayer<SpaceOverlay: View>: View {
    let safe: EdgeInsets
    let topLayout: CantripDuoTopBarLayout
    let onDismissBySwipe: () -> Void
    @ViewBuilder let overlay: (_ layout: CantripDuoTopBarLayout) -> SpaceOverlay

    var body: some View {
        ZStack(alignment: .topLeading) {
            VStack(spacing: 0) {
                CantripHomeTheme.canvasBackground
                    .frame(height: safe.top + topLayout.spaceStatusTopPadding)
                overlay(topLayout)
                    .environment(\.cantripDuoSpaceLeadingInset, topLayout.spaceHeaderLeadingInset)
                    .environment(\.cantripDuoSpaceTrailingInset, topLayout.spaceHeaderTrailingInset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, safe.leading)
                    .padding(.trailing, safe.trailing)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())

            CantripDuoStatusStrip(hasLeadingCornerInset: topLayout.spaceStatusRect.minX > safe.leading)
                .frame(width: topLayout.spaceStatusRect.width, height: topLayout.spaceStatusRect.height)
                .offset(x: topLayout.spaceStatusRect.minX, y: topLayout.spaceStatusRect.minY)
                .allowsHitTesting(false)
        }
        .cantripSpaceSwipeBack(onDismissBySwipe: onDismissBySwipe)
    }
}

/// Extracted full-screen Space overlay for standard iPhone & iPad with leading-edge swipe-back.
private struct StandardSpaceOverlayLayer<SpaceOverlay: View>: View {
    let onDismissBySwipe: () -> Void
    @ViewBuilder let overlay: () -> SpaceOverlay

    var body: some View {
        overlay()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CantripHomeTheme.canvasBackground.ignoresSafeArea())
            .cantripSpaceSwipeBack(onDismissBySwipe: onDismissBySwipe)
    }
}
