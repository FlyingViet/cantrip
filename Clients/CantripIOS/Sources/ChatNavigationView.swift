import SwiftUI

struct ChatNavigationView<Sidebar: View, Content: View, PersistentSidebar: View, PersistentRail: View, DuoTopBar: View, Inspector: View>: View {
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
    /// Allows swiping right from anywhere to open the unfolded Duo sidebar when closed.
    var canSwipeOpenPersistentSidebar = false
    var openPersistentSidebar: () -> Void = {}
    var onContainerSizeChange: (CGSize) -> Void = { _ in }
    @ViewBuilder var sidebar: (_ isModal: Bool, _ dismiss: @escaping () -> Void) -> Sidebar
    @ViewBuilder var content: () -> Content
    @ViewBuilder var persistentSidebar: () -> PersistentSidebar
    /// iPhone Duo unfolded upright legacy rail slot (empty when `usesDuoTopBar` is active).
    @ViewBuilder var persistentRail: () -> PersistentRail
    /// Single-row inline horizontal top bar rendered on iPhone Duo with its camera-safe width.
    @ViewBuilder var duoTopBar: (_ barWidth: CGFloat) -> DuoTopBar
    /// Collapsible trailing Inspector column for wide screens (iPad & unfolded Duo).
    @ViewBuilder var inspector: () -> Inspector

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
            isEnabled: hasTabs && (canSelectTabs || isReorderingTabs) && !usesSidebar && !showsPersistentSidebar && !canSwipeOpenPersistentSidebar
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
        .overlay(alignment: .leading) { overlaySidebar }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsPersistentSidebar && overlays)
        .onChange(of: overlays, initial: true) { _, value in sidebarOverlays.wrappedValue = value }
    }

    /// Full-width iPhone Duo shell matching Familiar: single inline horizontal top bar clear of
    /// hardware cameras, left-aligned time & battery, and swipe-right/swipe-left sidebar navigation.
    private var duoShell: some View {
        GeometryReader { geo in
            let safe = geo.safeAreaInsets
            let screen = CGSize(
                width: geo.size.width + safe.leading + safe.trailing,
                height: geo.size.height + safe.top + safe.bottom
            )
            let occlusions = CantripDuoLayoutMetrics.screenOcclusions(in: geo)
            let topLayout = CantripDuoLayoutMetrics.topBarLayout(
                screen: screen,
                safe: safe,
                occlusions: occlusions,
                isLandscape: screen.width > screen.height
            )
            let topChromeHeight = showsDuoTopBar
                ? topLayout.headerBackgroundHeight
                : (safe.top + topLayout.spaceStatusTopPadding)
            let spaceHeaderTrailingCameraInset: CGFloat = (safe.top < 60 && topLayout.spaceStatusRect.maxX < screen.width)
                ? max(0, screen.width - topLayout.spaceStatusRect.maxX)
                : 0

            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    CantripHomeTheme.sidebarBackground
                        .frame(height: topChromeHeight)
                    if showsDuoTopBar {
                        Divider().overlay(CantripHomeTheme.hairline)
                    }

                    HStack(spacing: 0) {
                        if showsPersistentSidebar, !overlays {
                            persistentSidebar()
                                .cantripSwipeAwayGesture(dismissPersistentSidebar)
                            Divider().ignoresSafeArea()
                        }
                        NavigationStack { content() }
                            .environment(\.cantripDuoSpaceTrailingInset, spaceHeaderTrailingCameraInset)
                        if showsInspector, !inspectorOverlays {
                            Rectangle()
                                .fill(CantripHomeTheme.hairline)
                                .frame(width: 1)
                                .ignoresSafeArea()
                            inspector()
                                .frame(width: inspectorWidth)
                                .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: showsInspector && !inspectorOverlays)
                    .padding(.leading, safe.leading)
                    .padding(.trailing, safe.trailing)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showsDuoTopBar {
                    duoTopBar(topLayout.barRect.width)
                        .frame(width: topLayout.barRect.width, height: topLayout.barRect.height)
                        .offset(x: topLayout.barRect.minX, y: topLayout.barRect.minY)
                } else {
                    CantripDuoStatusStrip()
                        .frame(width: topLayout.spaceStatusRect.width, height: topLayout.spaceStatusRect.height)
                        .offset(x: topLayout.spaceStatusRect.minX, y: topLayout.spaceStatusRect.minY)
                        .allowsHitTesting(false)
                }
            }
            .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
            .onChange(of: geo.size, initial: true) { _, newSize in
                containerWidth = newSize.width
                onContainerSizeChange(newSize)
            }
        }
        .overlay(alignment: .leading) { overlaySidebar }
        .overlay(alignment: .trailing) { overlayInspector }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsPersistentSidebar && overlays)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsInspector && inspectorOverlays)
        .onChange(of: overlays, initial: true) { _, value in sidebarOverlays.wrappedValue = value }
        .simultaneousGesture(
            DragGesture(minimumDistance: 20, coordinateSpace: .global)
                .onEnded { value in
                    guard canSwipeOpenPersistentSidebar,
                          !showsPersistentSidebar,
                          CantripDrawerGesture.shouldOpen(
                            start: value.startLocation,
                            translation: value.translation
                          ) else { return }
                    openPersistentSidebar()
                }
        )
    }

    /// The sidebar over a dimmed chat, for windows too narrow to show both side by side.
    @ViewBuilder private var overlaySidebar: some View {
        if showsPersistentSidebar, overlays {
            ZStack(alignment: .leading) {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismissPersistentSidebar)
                    .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                        if CantripDrawerGesture.shouldClose(translation: value.translation) { dismissPersistentSidebar() }
                    })
                    .accessibilityHidden(true)
                    .transition(.opacity)
                HStack(spacing: 0) {
                    persistentSidebar()
                    Divider().ignoresSafeArea()
                }
                // A swipe left anywhere over the sidebar puts it away, as over the dimmed chat.
                .cantripSwipeAwayGesture(dismissPersistentSidebar)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape, dismissPersistentSidebar)
                .transition(reduceMotion ? .opacity : .move(edge: .leading))
            }
        }
    }

    /// The Inspector over a dimmed chat, when a wide window is too narrow for both side by side.
    @ViewBuilder private var overlayInspector: some View {
        if showsInspector, inspectorOverlays {
            overlayInspectorContent
        }
    }

    private var overlayInspectorContent: some View {
        ZStack(alignment: .trailing) {
            Color.black.opacity(0.4)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: dismissInspector)
                .accessibilityHidden(true)
                .transition(.opacity)
            HStack(spacing: 0) {
                Rectangle()
                    .fill(CantripHomeTheme.hairline)
                    .frame(width: 1)
                    .ignoresSafeArea()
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
                if showsInspector, splitInspectorOverlays {
                    overlayInspectorContent
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: showsInspector && splitInspectorOverlays)
        }
        .navigationSplitViewStyle(.balanced)
    }
}

extension ChatNavigationView where DuoTopBar == EmptyView, Inspector == EmptyView {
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
            canSwipeOpenPersistentSidebar: false,
            openPersistentSidebar: {},
            onContainerSizeChange: { _ in },
            sidebar: sidebar, content: content,
            persistentSidebar: persistentSidebar,
            persistentRail: persistentRail,
            duoTopBar: { _ in EmptyView() },
            inspector: { EmptyView() }
        )
    }
}

extension ChatNavigationView where PersistentSidebar == EmptyView, PersistentRail == EmptyView, DuoTopBar == EmptyView, Inspector == EmptyView {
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
