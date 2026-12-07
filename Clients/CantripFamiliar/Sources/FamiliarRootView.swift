import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Adaptive root shell for Familiar across iPhone, iPhone Duo (every pose), and iPad:
/// - Unpaired: clean onboarding card to pair with a Cantrip Mac
/// - Regular iPhone: 3-tab bottom bar (Chat first, Today, Spaces)
/// - iPhone Duo (folded, unfolded landscape, unfolded upright): full-width main screen with no
///   right vertical bar / app rail; navigation tabs and actions sit in one compact horizontal top
///   row (`FamiliarTopBar`), while the left drawer / sidebar remains available for Pinned Spaces
/// - Launching a Space opens it full-width with top-left Back and top-right Space actions
struct FamiliarRootView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var displayTraits = ChatDisplayTraits()
    @State private var hingeStatus: FamiliarHingeStatus = .none
    @State private var containerSize: CGSize = .zero
    @State private var showingDrawer = false
    @AppStorage("familiar.duoSidebar.expanded") private var duoSidebarOpen = false
    @State private var overlaySidebarOpen = false
    @State private var showingSpaceEditSheet = false
    @State private var showingSpaceDeleteConfirm = false

    private var isPad: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        false
        #endif
    }

    private var effectiveTraits: ChatDisplayTraits {
        FamiliarDuoLayoutMetrics.effectiveTraits(
            displayTraits: displayTraits,
            hingeStatus: hingeStatus,
            windowSize: containerSize,
            isPad: isPad
        )
    }

    private var isDuoDevice: Bool {
        FamiliarDuoLayoutMetrics.isDuoDevice(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    private var usesTopHorizontalBar: Bool {
        FamiliarDuoLayoutMetrics.usesTopHorizontalBar(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    private var hidesSystemSideColumn: Bool {
        FamiliarDuoLayoutMetrics.hidesSystemSideColumn(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    private var usesSidebarNavigation: Bool {
        FamiliarDuoLayoutMetrics.usesSidebarNavigation(
            traits: effectiveTraits,
            horizontalSizeClass: horizontalSizeClass,
            isPad: isPad
        )
    }

    private var usesDrawerNavigation: Bool {
        FamiliarDuoLayoutMetrics.usesDrawerNavigation(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            isPad: isPad
        )
    }

    private var showsBottomTabBar: Bool {
        FamiliarDuoLayoutMetrics.showsBottomTabBar(
            traits: effectiveTraits,
            hingeStatus: hingeStatus,
            horizontalSizeClass: horizontalSizeClass,
            isPad: isPad
        )
    }

    private var sidebarOverlays: Bool {
        !isPad && FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: containerSize.width)
    }

    private var isSidebarCurrentlyOpen: Bool {
        guard usesSidebarNavigation else { return false }
        if isPad { return true }
        return sidebarOverlays ? overlaySidebarOpen : duoSidebarOpen
    }

    private func dismissSpaceBySwipe() {
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            store.closeSpace(bySwipe: true)
        }
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if !remote.isConfigured {
                onboardingView
            } else {
                pairedShell
            }

            if let toast = store.toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    .padding(.bottom, store.activeSpaceID == nil && showsBottomTabBar ? 68 : 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .modifier(ChatDisplayObserver { displayTraits = $0 })
        .background {
            Color.clear
                .modifier(FamiliarHingeObserver { hingeStatus = $0 })
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .modifier(FamiliarDuoDisableVerticalBar(disabled: isDuoDevice))
        .statusBarHidden(hidesSystemSideColumn)
        .onChange(of: hidesSystemSideColumn, initial: true) { _, hidden in
            FamiliarSystemBars.setStatusBarHidden(hidden)
        }
        .environment(\.chatDisplayTraits, effectiveTraits)
        .environment(\.familiarHingeStatus, hingeStatus)
        .environment(\.familiarUsesTopBar, usesTopHorizontalBar)
        .collectsCantripSwipeExemptions()
        .cantripSwipesCancelTaps()
        .animation(store.dismissedSpaceBySwipe || reduceMotion ? nil : .easeInOut(duration: 0.22), value: store.activeSpaceID)
        .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
        .onChange(of: sidebarOverlays) { _, _ in
            overlaySidebarOpen = false
        }
        .onAppear {
            syncVisibleTab()
        }
        .onChange(of: store.activeSpaceID) { _, newID in
            FamiliarKeyboard.dismiss()
            if newID != nil {
                showingDrawer = false
                overlaySidebarOpen = false
            } else {
                showingSpaceEditSheet = false
                showingSpaceDeleteConfirm = false
            }
            syncVisibleTab()
        }
        .onChange(of: store.selectedTab) { _, _ in
            FamiliarKeyboard.dismiss()
            syncVisibleTab()
        }
        .onChange(of: remote.isConfigured) { _, _ in
            syncVisibleTab()
        }
        .onChange(of: showingDrawer) { _, open in
            if open { FamiliarKeyboard.dismiss() }
        }
        .onChange(of: overlaySidebarOpen) { _, open in
            if open { FamiliarKeyboard.dismiss() }
        }
        .onChange(of: store.showingVoiceMode) { _, open in
            if open { FamiliarKeyboard.dismiss() }
        }
        .familiarDismissKeyboardOnTap()
        .sheet(isPresented: $store.showingNewSpaceSheet) {
            FamiliarNewSpaceSheet(store: store)
                .presentationSizing(.page)
        }
        .sheet(isPresented: $store.showingSettings) {
            FamiliarSettingsView(env: env, remote: remote, store: store)
                .cantripPersonalMascot(remote.privateMascot)
                .cantripHostMascot(remote.hostMascot)
        }
        .fullScreenCover(isPresented: $store.showingVoiceMode) {
            FamiliarVoiceView(store: store, remote: remote) {
                store.showingVoiceMode = false
            }
            .cantripPersonalMascot(remote.privateMascot)
            .cantripHostMascot(remote.hostMascot)
        }
        .cantripPersonalMascot(remote.privateMascot)
        .cantripHostMascot(remote.hostMascot)
    }

    private func syncVisibleTab() {
        let chatVisible = remote.isConfigured && store.activeSpaceID == nil && store.selectedTab == .chat
        remote.setVisibleTab(chatVisible ? CantripFamiliarIdentity.sessionID : nil)
    }

    // MARK: - Paired Adaptive Shell (Single Inline Top Bar on Duo)

    @ViewBuilder
    private var pairedShell: some View {
        Group {
            if usesTopHorizontalBar {
                duoPairedShell
            } else {
                standardPairedShell
            }
        }
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
        .cantripTabDrawer(
            isPresented: $showingDrawer,
            isEnabled: usesDrawerNavigation && store.activeSpaceID == nil
        ) {
            FamiliarSidebarView(
                store: store,
                remote: remote,
                placement: .drawer,
                showsFooterSettings: false,
                onDismiss: { showingDrawer = false }
            )
        }
    }

    private var standardPairedShell: some View {
        HStack(spacing: 0) {
            if isSidebarCurrentlyOpen && !sidebarOverlays {
                FamiliarSidebarView(
                    store: store,
                    remote: remote,
                    placement: isPad ? .iPad : .beside,
                    showsFooterSettings: true,
                    onDismiss: {}
                )
                Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
            }

            centerContent(spaceHeaderTrailingInset: 0)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
    }

    private var duoPairedShell: some View {
        GeometryReader { geo in
            duoPairedShellBody(geo: geo)
        }
    }

    private func duoPairedShellBody(geo: GeometryProxy) -> some View {
        let safe = geo.safeAreaInsets
        let screen = CGSize(
            width: geo.size.width + safe.leading + safe.trailing,
            height: geo.size.height + safe.top + safe.bottom
        )
        let occlusions = FamiliarDivisionReader.screenOcclusions(in: geo)
        let topLayout = FamiliarDuoLayoutMetrics.topBarLayout(
            screen: screen,
            safe: safe,
            occlusions: occlusions,
            isLandscape: screen.width > screen.height
        )
        let spaceHeaderTrailingCameraInset: CGFloat = (safe.top < 60 && topLayout.spaceStatusRect.maxX < screen.width)
            ? max(0, screen.width - topLayout.spaceStatusRect.maxX)
            : 0
        let spaceOpen = store.activeSpaceID != nil
        let liveOverlays = !isPad && FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: geo.size.width)
        let canSwipeSidebar = usesSidebarNavigation && !isPad && !spaceOpen

        return ZStack(alignment: .topLeading) {
            // Keep the root Duo shell (top bar, optional sidebar, and tabs) frozen underneath so
            // interactive swipe-back reveals the real previous screen with zero layout reflow.
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    Color(red: 0.07, green: 0.078, blue: 0.115)
                        .frame(height: topLayout.headerBackgroundHeight)
                    Divider().overlay(Color.white.opacity(0.08))

                    FamiliarDuoShellColumns(
                        isSidebarOpen: isSidebarCurrentlyOpen,
                        liveOverlays: liveOverlays,
                        canSwipeSidebar: canSwipeSidebar,
                        isSpaceOpen: spaceOpen,
                        openSidebar: {
                            if liveOverlays {
                                overlaySidebarOpen = true
                            } else {
                                duoSidebarOpen = true
                            }
                        },
                        dismissSidebar: { animated in
                            let close = {
                                if liveOverlays {
                                    overlaySidebarOpen = false
                                } else {
                                    duoSidebarOpen = false
                                }
                            }
                            if animated {
                                withAnimation(.snappy) { close() }
                            } else {
                                close()
                            }
                        },
                        besideSidebar: {
                            FamiliarSidebarView(
                                store: store,
                                remote: remote,
                                placement: .beside,
                                showsFooterSettings: false,
                                onDismiss: {}
                            )
                        },
                        overlaySidebar: {
                            FamiliarSidebarView(
                                store: store,
                                remote: remote,
                                placement: .drawer,
                                showsFooterSettings: !usesTopHorizontalBar,
                                onDismiss: { withAnimation(.snappy) { overlaySidebarOpen = false } }
                            )
                        },
                        content: {
                            centerTabs
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    )
                    .padding(.leading, safe.leading)
                    .padding(.trailing, safe.trailing)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                FamiliarTopBar(
                    store: store,
                    remote: remote,
                    isUnfolded: effectiveTraits.isUnfoldedDuo,
                    isSidebarOpen: isSidebarCurrentlyOpen,
                    showsInlineClockAndBattery: hidesSystemSideColumn,
                    barWidth: topLayout.barRect.width,
                    onToggleNavigation: toggleNavigationMenu
                )
                .frame(width: topLayout.barRect.width, height: topLayout.barRect.height)
                .offset(x: topLayout.barRect.minX, y: topLayout.barRect.minY)
            }
            .allowsHitTesting(!spaceOpen)
            .accessibilityHidden(spaceOpen)

            if let openSpaceID = store.activeSpaceID {
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        Color(red: 0.07, green: 0.078, blue: 0.115)
                            .frame(height: safe.top + topLayout.spaceStatusTopPadding)
                        FamiliarSpaceRunnerView(
                            store: store,
                            remote: remote,
                            spaceID: openSpaceID,
                            showingEditSheet: $showingSpaceEditSheet,
                            showingDeleteConfirm: $showingSpaceDeleteConfirm,
                            headerTrailingClearance: spaceHeaderTrailingCameraInset
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, safe.leading)
                        .padding(.trailing, safe.trailing)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())

                    if hidesSystemSideColumn {
                        FamiliarStatusStrip()
                            .frame(width: topLayout.spaceStatusRect.width, height: topLayout.spaceStatusRect.height)
                            .offset(x: topLayout.spaceStatusRect.minX, y: topLayout.spaceStatusRect.minY)
                            .allowsHitTesting(false)
                    }
                }
                .cantripSpaceSwipeBack(onDismissBySwipe: dismissSpaceBySwipe)
                .zIndex(50)
                .transition(store.dismissedSpaceBySwipe ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing)))
            }
        }
        .ignoresSafeArea(.container, edges: [.top, .leading, .trailing])
        .onChange(of: geo.size, initial: true) { _, newSize in
            containerSize = newSize
        }
    }

    private func toggleNavigationMenu() {
        if effectiveTraits.isUnfoldedDuo {
            withAnimation(.snappy) {
                if sidebarOverlays {
                    overlaySidebarOpen.toggle()
                } else {
                    duoSidebarOpen.toggle()
                }
            }
        } else {
            showingDrawer.toggle()
        }
    }

    private var centerTabs: some View {
        // Keep the 3 tabs mounted in one stable TabView so drafts and scroll positions
        // survive folding, unfolding, rotation, and launching/closing Spaces.
        TabView(selection: $store.selectedTab) {
            FamiliarChatView(store: store, remote: remote)
                .toolbar(showsBottomTabBar ? .visible : .hidden, for: .tabBar)
                .tabItem { Label(FamiliarTab.chat.title, systemImage: FamiliarTab.chat.symbol) }
                .tag(FamiliarTab.chat)

            FamiliarTodayView(store: store, remote: remote)
                .toolbar(showsBottomTabBar ? .visible : .hidden, for: .tabBar)
                .tabItem { Label(FamiliarTab.today.title, systemImage: FamiliarTab.today.symbol) }
                .tag(FamiliarTab.today)
                .badge(store.suggestions.count)

            FamiliarSpacesView(store: store, remote: remote)
                .toolbar(showsBottomTabBar ? .visible : .hidden, for: .tabBar)
                .tabItem { Label(FamiliarTab.spaces.title, systemImage: FamiliarTab.spaces.symbol) }
                .tag(FamiliarTab.spaces)
        }
        .tint(Color(red: 0.96, green: 0.76, blue: 0.42))
    }

    @ViewBuilder
    private func centerContent(spaceHeaderTrailingInset: CGFloat) -> some View {
        ZStack {
            centerTabs
                .allowsHitTesting(store.activeSpaceID == nil)
                .accessibilityHidden(store.activeSpaceID != nil)

            if let openSpaceID = store.activeSpaceID {
                FamiliarSpaceRunnerView(
                    store: store,
                    remote: remote,
                    spaceID: openSpaceID,
                    showingEditSheet: $showingSpaceEditSheet,
                    showingDeleteConfirm: $showingSpaceDeleteConfirm,
                    headerTrailingClearance: spaceHeaderTrailingInset
                )
                .cantripSpaceSwipeBack(onDismissBySwipe: dismissSpaceBySwipe)
                .zIndex(50)
                .transition(store.dismissedSpaceBySwipe ? .identity : (reduceMotion ? .opacity : .move(edge: .trailing)))
            }
        }
    }

    // MARK: - Unpaired Onboarding

    private var onboardingView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "sparkles")
                .font(.system(size: 52))
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                .padding(24)
                .background(Color(red: 0.96, green: 0.76, blue: 0.42).opacity(0.14), in: Circle())

            VStack(spacing: 8) {
                Text("Meet Familiar")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Your proactive personal agent backed by your Cantrip Mac. Get timely suggestions and launch custom interactive Spaces—without waiting for app updates.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 330)
            }

            Button {
                store.showingSettings = true
            } label: {
                Label("Pair with Cantrip Mac", systemImage: "link.badge.plus")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
            }
            .accessibilityIdentifier("onboarding.pair")

            Text("Or scan a pairing link printed by `cantrip pair` on your Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
    }
}

/// Interactive finger-tracking Duo sidebar container for Familiar (both side-by-side in landscape
/// and overlay in upright/narrow split windows), matching Cantrip Agent's `DuoShellColumns`.
private struct FamiliarDuoShellColumns<BesideSidebar: View, OverlaySidebar: View, Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let isSidebarOpen: Bool
    let liveOverlays: Bool
    let canSwipeSidebar: Bool
    let isSpaceOpen: Bool
    let openSidebar: () -> Void
    let dismissSidebar: (_ animated: Bool) -> Void
    @ViewBuilder let besideSidebar: () -> BesideSidebar
    @ViewBuilder let overlaySidebar: () -> OverlaySidebar
    @ViewBuilder let content: () -> Content

    @State private var dragProgress: CGFloat? = nil
    @State private var dragStartProgress: CGFloat = 0
    @State private var isSettling = false
    @State private var suppressTransition = false
    @State private var animationGeneration = 0

    private var isRightToLeft: Bool { layoutDirection == .rightToLeft }
    private var directionSign: CGFloat { isRightToLeft ? -1 : 1 }
    private var sidebarWidth: CGFloat {
        dynamicTypeSize.isAccessibilitySize
            ? FamiliarDuoLayoutMetrics.accessibilitySidebarWidth
            : FamiliarDuoLayoutMetrics.sidebarWidth
    }
    private var sidebarTotalWidth: CGFloat { sidebarWidth + 1 }
    private var isVisible: Bool { isSidebarOpen || dragProgress != nil }
    private var effectiveProgress: CGFloat { dragProgress ?? (isSidebarOpen ? 1 : 0) }

    var body: some View {
        let sideBySideMounted = !liveOverlays && isVisible
        let overlayMounted = !isSpaceOpen && liveOverlays && isVisible
        let progress = effectiveProgress

        HStack(spacing: 0) {
            if sideBySideMounted {
                HStack(spacing: 0) {
                    besideSidebar()
                        .frame(width: sidebarWidth)
                    Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
                }
                .frame(width: max(0, sidebarTotalWidth * progress), alignment: .trailing)
                .clipped()
                .allowsHitTesting(dragProgress == nil)
                .transition(
                    suppressTransition
                        ? .identity
                        : (reduceMotion ? .opacity : .move(edge: .leading))
                )
                .transaction { t in
                    if suppressTransition && dragProgress == nil { t.animation = nil }
                }
            }

            content()
        }
        .background {
            #if os(iOS)
            CantripDrawerPanInstaller(
                isMenuOpen: isSidebarOpen,
                canOpen: canSwipeSidebar && !isSidebarOpen && !isSettling,
                canClose: canSwipeSidebar && isSidebarOpen && !isSettling,
                closeStripWidth: liveOverlays ? nil : (sidebarWidth + 20),
                isRightToLeft: isRightToLeft,
                onBegan: { tx in beginDrag(signedTranslationX: tx) },
                onChanged: { tx in updateDrag(signedTranslationX: tx) },
                onEnded: { tx, vx in endDrag(signedTranslationX: tx, signedVelocityX: vx) },
                onCancelled: { cancelDrag() }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #endif
        }
        .overlay(alignment: isRightToLeft ? .trailing : .leading) {
            if overlayMounted {
                ZStack(alignment: isRightToLeft ? .trailing : .leading) {
                    Color.black.opacity(0.45 * progress)
                        .ignoresSafeArea(.container, edges: .bottom)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if dragProgress == nil { dismissSidebar(true) }
                        }
                        .accessibilityHidden(true)
                        .transition(suppressTransition ? .identity : .opacity)

                    HStack(spacing: 0) {
                        overlaySidebar()
                            .frame(width: sidebarWidth)
                        Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
                    }
                    .shadow(
                        color: progress > 0.01 ? Color.black.opacity(0.35 * progress) : .clear,
                        radius: 14,
                        x: directionSign * 4,
                        y: 0
                    )
                    .offset(x: -directionSign * sidebarTotalWidth * (1 - progress))
                    .allowsHitTesting(dragProgress == nil)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape) { dismissSidebar(true) }
                    .transition(
                        suppressTransition
                            ? .identity
                            : (reduceMotion ? .opacity : .offset(x: -directionSign * sidebarTotalWidth))
                    )
                }
                .transaction { t in
                    if suppressTransition && dragProgress == nil { t.animation = nil }
                }
            }
        }
        .animation(suppressTransition || reduceMotion ? nil : .easeOut(duration: 0.22), value: isSidebarOpen && liveOverlays)
        .onChange(of: isSpaceOpen) { _, open in
            if open { resetDrag() }
        }
        .onChange(of: liveOverlays) { _, _ in
            resetDrag()
        }
    }

    private func resetDrag() {
        animationGeneration += 1
        isSettling = false
        dragProgress = nil
        suppressTransition = false
    }

    private func beginDrag(signedTranslationX: CGFloat) {
        animationGeneration += 1
        isSettling = false
        let start: CGFloat = dragProgress ?? (isSidebarOpen ? 1 : 0)
        dragStartProgress = start
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            suppressTransition = true
            dragProgress = CantripDrawerGesture.progress(
                startProgress: start,
                signedTranslationX: signedTranslationX,
                panelWidth: sidebarWidth
            )
        }
    }

    private func updateDrag(signedTranslationX: CGFloat) {
        guard !isSettling else { return }
        var instant = Transaction(animation: nil)
        instant.disablesAnimations = true
        withTransaction(instant) {
            dragProgress = CantripDrawerGesture.progress(
                startProgress: dragStartProgress,
                signedTranslationX: signedTranslationX,
                panelWidth: sidebarWidth
            )
        }
    }

    private func endDrag(signedTranslationX: CGFloat, signedVelocityX: CGFloat) {
        let current = CantripDrawerGesture.progress(
            startProgress: dragStartProgress,
            signedTranslationX: signedTranslationX,
            panelWidth: sidebarWidth
        )
        let shouldOpen = CantripDrawerGesture.shouldSettleOpen(
            startedOpen: isSidebarOpen,
            progress: current,
            signedTranslationX: signedTranslationX,
            signedVelocityX: signedVelocityX,
            panelWidth: sidebarWidth
        )
        settle(toOpen: shouldOpen, from: current, signedVelocityX: signedVelocityX)
    }

    private func cancelDrag() {
        guard let current = dragProgress else { return }
        settle(toOpen: isSidebarOpen, from: current, signedVelocityX: 0)
    }

    private func settle(toOpen: Bool, from current: CGFloat, signedVelocityX: CGFloat) {
        let target: CGFloat = toOpen ? 1 : 0
        let duration = CantripDrawerGesture.settleDuration(
            from: current,
            to: target,
            signedVelocityX: signedVelocityX,
            panelWidth: sidebarWidth
        )
        animationGeneration += 1
        let gen = animationGeneration
        isSettling = true

        if toOpen && !isSidebarOpen {
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                openSidebar()
            }
        }

        cantripRunDrawerSettleAnimation(duration: duration, reduceMotion: reduceMotion) {
            dragProgress = target
        } completion: {
            guard animationGeneration == gen else { return }
            isSettling = false
            var instant = Transaction(animation: nil)
            instant.disablesAnimations = true
            withTransaction(instant) {
                if !toOpen && isSidebarOpen {
                    suppressTransition = true
                    dismissSidebar(false)
                }
                dragProgress = nil
                if toOpen {
                    suppressTransition = false
                }
            }
            if !toOpen {
                DispatchQueue.main.async {
                    if animationGeneration == gen, dragProgress == nil {
                        suppressTransition = false
                    }
                }
            }
        }
    }
}

// MARK: - Keyboard Dismissal on Tap

@MainActor
enum FamiliarKeyboard {
    /// Resigns whichever responder currently holds keyboard focus.
    static func dismiss(in window: UIWindow? = nil) {
        #if canImport(UIKit)
        window?.endEditing(true)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for sceneWindow in windowScene.windows {
                sceneWindow.endEditing(true)
            }
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    #if canImport(UIKit)
    static func hasActiveTextInput(in window: UIWindow? = nil) -> Bool {
        if let responder = window?.familiarFirstResponder(), isTextInputResponder(responder) {
            return true
        }
        if let responder = UIResponder.familiarCurrentFirstResponder, isTextInputResponder(responder) {
            return true
        }
        return false
    }

    private static func isTextInputResponder(_ responder: UIResponder) -> Bool {
        responder is UITextInput || responder is UIKeyInput || responder is UITextField || responder is UITextView
    }
    #endif
}

#if canImport(UIKit)
private extension UIView {
    func familiarFirstResponder() -> UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.familiarFirstResponder() {
                return found
            }
        }
        return nil
    }
}

private extension UIResponder {
    @MainActor private static weak var _familiarCurrentFirstResponder: UIResponder?

    @MainActor
    static var familiarCurrentFirstResponder: UIResponder? {
        _familiarCurrentFirstResponder = nil
        UIApplication.shared.sendAction(#selector(familiarTrapFirstResponder), to: nil, from: nil, for: nil)
        return _familiarCurrentFirstResponder
    }

    @objc private func familiarTrapFirstResponder() {
        UIResponder._familiarCurrentFirstResponder = self
    }
}

@MainActor
enum FamiliarKeyboardKeepZones {
    private final class Box {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private static var boxes: [Box] = []

    static func register(_ view: UIView) {
        boxes.removeAll { $0.view == nil || $0.view === view }
        boxes.append(Box(view))
    }

    static func unregister(_ view: UIView) {
        boxes.removeAll { $0.view == nil || $0.view === view }
    }

    static func contains(pointInWindow point: CGPoint, window: UIWindow, touchView: UIView) -> Bool {
        boxes.removeAll { $0.view == nil }
        for box in boxes {
            guard let zone = box.view, zone.window === window, isVisible(zone) else { continue }
            if isCoveredByModal(zone, touchView: touchView) { continue }
            let local = zone.convert(point, from: window)
            if zone.bounds.contains(local) {
                return true
            }
        }
        return false
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha < 0.01 { return false }
            current = node.superview
        }
        return true
    }

    private static func isCoveredByModal(_ zone: UIView, touchView: UIView) -> Bool {
        var responder: UIResponder? = zone.next
        while let current = responder {
            if let vc = current as? UIViewController, let presented = vc.presentedViewController {
                if touchView.isDescendant(of: presented.view) {
                    return true
                }
            }
            responder = current.next
        }
        return false
    }
}

@MainActor
enum FamiliarKeyboardTapFilter {
    /// Returns true when tapping `touchView` at `pointInWindow` should dismiss an active text keyboard.
    static func shouldDismiss(touchView: UIView?, pointInWindow: CGPoint, window: UIWindow?) -> Bool {
        guard let touchView else { return false }
        var current: UIView? = touchView
        while let node = current {
            if node is UITextField || node is UITextView || node is UISearchBar || node is UITextInput {
                return false
            }
            if node is UIControl {
                return false
            }
            let className = NSStringFromClass(type(of: node))
            if className.hasPrefix("WK")
                || className.contains("TextSelection")
                || className.contains("EditMenu")
                || className.contains("Callout") {
                return false
            }
            current = node.superview
        }
        if let window, FamiliarKeyboardKeepZones.contains(pointInWindow: pointInWindow, window: window, touchView: touchView) {
            return false
        }
        return true
    }
}

private final class FamiliarKeyboardTapRecognizer: UITapGestureRecognizer {}

private final class FamiliarKeyboardTapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let window = touch.window ?? gestureRecognizer.view?.window ?? (gestureRecognizer.view as? UIWindow)
        guard FamiliarKeyboard.hasActiveTextInput(in: window) else { return false }
        let point = touch.location(in: window)
        return FamiliarKeyboardTapFilter.shouldDismiss(touchView: touch.view, pointInWindow: point, window: window)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

private struct FamiliarKeyboardDismissInstaller: UIViewRepresentable {
    final class Coordinator {
        let delegate = FamiliarKeyboardTapDelegate()
        weak var installedWindow: UIWindow?
        weak var recognizer: FamiliarKeyboardTapRecognizer?

        @MainActor
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let window = gesture.view as? UIWindow ?? gesture.view?.window
            FamiliarKeyboard.dismiss(in: window)
        }

        @MainActor
        func attachIfNeeded(to window: UIWindow?) {
            guard let window else { return }
            if installedWindow === window, recognizer != nil { return }
            detach()
            if window.gestureRecognizers?.contains(where: { $0 is FamiliarKeyboardTapRecognizer }) == true {
                return
            }
            let tap = FamiliarKeyboardTapRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = delegate
            window.addGestureRecognizer(tap)
            installedWindow = window
            recognizer = tap
        }

        @MainActor
        func detach() {
            if let window = installedWindow, let recognizer {
                window.removeGestureRecognizer(recognizer)
            }
            installedWindow = nil
            recognizer = nil
        }
    }

    final class ObserverView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onWindowChange = { window in
            Task { @MainActor in
                coordinator.attachIfNeeded(to: window)
            }
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.attachIfNeeded(to: uiView.window)
    }

    static func dismantleUIView(_ uiView: ObserverView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

private struct FamiliarKeepKeyboardZone: UIViewRepresentable {
    final class MarkerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                FamiliarKeyboardKeepZones.register(self)
            } else {
                FamiliarKeyboardKeepZones.unregister(self)
            }
        }
    }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {
        if uiView.window != nil {
            FamiliarKeyboardKeepZones.register(uiView)
        }
    }

    static func dismantleUIView(_ uiView: MarkerView, coordinator: ()) {
        FamiliarKeyboardKeepZones.unregister(uiView)
    }
}
#endif

extension View {
    /// Installs a window-level tap recognizer that dismisses the keyboard when tapping outside
    /// active text inputs and keep-keyboard zones, without interfering with buttons or swipes.
    func familiarDismissKeyboardOnTap() -> some View {
        #if canImport(UIKit)
        background {
            FamiliarKeyboardDismissInstaller()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }

    /// Marks an input bar (such as a chat composer or search bar) so tapping its inline controls
    /// (Send, Clear, Add) doesn't race with tap-to-dismiss.
    func familiarKeepKeyboardOnTap() -> some View {
        #if canImport(UIKit)
        background {
            FamiliarKeepKeyboardZone()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }
}
