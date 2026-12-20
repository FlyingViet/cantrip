import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// One conversation shell. Navigation slides over compact windows or sits beside a wide workspace.
struct FamiliarRootView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var displayTraits = ChatDisplayTraits()
    @State private var hingeStatus: FamiliarHingeStatus = .none
    @State private var containerSize: CGSize = .zero
    @State private var showingDrawer = false
    @State private var padSidebarOpen = false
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
        !usesSidebarNavigation
    }

    private var sidebarOverlays: Bool {
        !isPad && (store.duoRightPane != nil || FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: containerSize.width))
    }

    private var isSidebarCurrentlyOpen: Bool {
        guard usesSidebarNavigation else { return false }
        if isPad { return padSidebarOpen }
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
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 20)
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: store.toastMessage)
        .modifier(FamiliarRootObservers(store: store, remote: remote, usesDrawerNavigation: usesDrawerNavigation,
                                        sidebarOverlays: sidebarOverlays, showingDrawer: $showingDrawer,
                                        overlaySidebarOpen: $overlaySidebarOpen,
                                        showingSpaceEditSheet: $showingSpaceEditSheet,
                                        showingSpaceDeleteConfirm: $showingSpaceDeleteConfirm,
                                        syncVisibleTab: syncVisibleTab))
        .familiarDismissKeyboardOnTap()
        .modifier(FamiliarAtmosphereSheets(env: env, remote: remote, store: store))
        .modifier(FamiliarAgentSheets(store: store, remote: remote))
        .cantripPersonalMascot(remote.privateMascot)
        .cantripHostMascot(remote.hostMascot)
    }

    private func syncVisibleTab() {
        let chatVisible = remote.isConfigured && store.activeSpaceID == nil && store.selectedTab == .home
        let activeID = store.activeAgentID ?? CantripFamiliarIdentity.sessionID
        remote.setVisibleTab(chatVisible ? activeID : nil)
    }

    // MARK: - Paired shell

    @ViewBuilder
    private var pairedShell: some View {
        Group {
            if usesTopHorizontalBar {
                duoPairedShell
            } else {
                standardPairedShell
            }
        }
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .cantripTabDrawer(
            isPresented: $showingDrawer,
            isEnabled: usesDrawerNavigation && store.activeSpaceID == nil,
            reclaimsUnusedTopSafeArea: usesTopHorizontalBar
        ) {
            FamiliarSidebarView(
                store: store,
                remote: remote,
                placement: .drawer,
                showsFooterSettings: true,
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
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme)).ignoresSafeArea()
            }

            centerContent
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
        let liveOverlays = sidebarOverlays
        let canSwipeSidebar = usesSidebarNavigation && !isPad && !spaceOpen

        let isUnfoldedWide = effectiveTraits.isUnfoldedDuo && geo.size.width >= FamiliarDuoLayoutMetrics.minimumSplitWidth
        // When the Duo system vertical bar is hidden, reclaim the legacy 84 pt trailing inset so
        // content renders full-bleed across the entire display with zero unused trailing strip.
        let trailingEdgeInset: CGFloat = hidesSystemSideColumn ? 0 : safe.trailing

        return ZStack(alignment: .topLeading) {
            // Keep the root Duo shell (top bar, optional sidebar, and tabs) frozen underneath so
            // interactive swipe-back reveals the real previous screen with zero layout reflow.
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: topLayout.headerBackgroundHeight)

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
                        dismissSidebar: { _ in
                            if liveOverlays {
                                overlaySidebarOpen = false
                            } else {
                                duoSidebarOpen = false
                            }
                        },
                        besideSidebar: {
                            FamiliarSidebarView(
                                store: store,
                                remote: remote,
                                placement: .beside,
                                showsFooterSettings: true,
                                onDismiss: {}
                            )
                        },
                        overlaySidebar: {
                            FamiliarSidebarView(
                                store: store,
                                remote: remote,
                                placement: .drawer,
                                showsFooterSettings: true,
                                onDismiss: { overlaySidebarOpen = false }
                            )
                        },
                        content: {
                            duoWorkspaceContent(isUnfoldedWide: isUnfoldedWide)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.leading, safe.leading)
                    .padding(.trailing, trailingEdgeInset)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                FamiliarTopBar(
                    store: store,
                    remote: remote,
                    isUnfolded: effectiveTraits.isUnfoldedDuo,
                    isSidebarOpen: isSidebarCurrentlyOpen,
                    showsInlineClockAndBattery: hidesSystemSideColumn,
                    canSplit: isUnfoldedWide,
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
                        .padding(.trailing, trailingEdgeInset)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())

                    if hidesSystemSideColumn {
                        FamiliarStatusStrip()
                            .environment(\.colorScheme, .dark)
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
        if isPad && usesSidebarNavigation {
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                padSidebarOpen.toggle()
            }
        } else if effectiveTraits.isUnfoldedDuo {
            if sidebarOverlays {
                overlaySidebarOpen.toggle()
            } else {
                duoSidebarOpen.toggle()
            }
        } else {
            showingDrawer.toggle()
        }
    }

    private func duoWorkspaceContent(isUnfoldedWide: Bool) -> some View {
        GeometryReader { geo in
            // Keep the chat mounted when pinning or closing a pane, including its draft and scroll anchor.
            let split = FamiliarDuoLayoutMetrics.splitWidths(width: geo.size.width, fold: FamiliarDivisionReader.activeFold(in: geo))
            let pane = isUnfoldedWide ? store.duoRightPane : nil
            // A villager's chat opens beside the island: island left of the fold, chat right.
            let villagerBeside = isUnfoldedWide && pane == nil && store.chatOpenedFromIsland && store.selectedTab == .home
            // A group chat walked into from the island: its room left of the fold, the chat right.
            let roomBeside = isUnfoldedWide && pane == nil && store.roomOpenedFromIsland && store.selectedTab == .team
            let islandBeside = villagerBeside || roomBeside
            HStack(spacing: split.gap) {
                if villagerBeside {
                    FamiliarIslandView(store: store, remote: remote, isVisible: store.activeSpaceID == nil && !store.showingVoiceMode)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .padding([.leading, .bottom], 8)
                        .frame(width: split.left, height: geo.size.height)
                        .accessibilityIdentifier("familiar.island.beside")
                } else if roomBeside, let roomID = store.selectedTeamRoomID {
                    IslandRoomPanel(store: store, remote: remote, roomID: roomID,
                                    isVisible: store.activeSpaceID == nil && !store.showingVoiceMode)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .padding([.leading, .bottom], 8)
                        .frame(width: split.left, height: geo.size.height)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("familiar.room.beside")
                }
                atmospherePages(isUnfoldedWide: isUnfoldedWide)
                    .frame(width: pane == nil && !islandBeside ? geo.size.width : (islandBeside ? split.right : split.left), height: geo.size.height)
                if let rightPane = pane {
                    FamiliarDuoRightPaneView(store: store, remote: remote, content: rightPane)
                        .padding([.trailing, .bottom], 8)
                        .frame(width: split.right)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    @ViewBuilder
    private func atmospherePages(isUnfoldedWide: Bool) -> some View {
        ZStack {
            FamiliarChatView(store: store, remote: remote, canPinToDuoPane: isUnfoldedWide)
                .opacity(store.selectedTab == .home ? 1 : 0)
                .allowsHitTesting(store.selectedTab == .home)
                .accessibilityElement(children: .contain)
                .accessibilityHidden(store.selectedTab != .home)

            if store.selectedTab == .island {
                FamiliarIslandView(store: store, remote: remote,
                                   isVisible: store.activeSpaceID == nil && !store.showingVoiceMode)
            }

            if store.selectedTab == .today {
                FamiliarTodayView(store: store, remote: remote)
            }

            if store.selectedTab == .team {
                VStack(spacing: 0) {
                    // iPhone / folded Duo: the building's room sits above its chat.
                    if store.roomOpenedFromIsland && !isUnfoldedWide, let roomID = store.selectedTeamRoomID {
                        IslandRoomPanel(store: store, remote: remote, roomID: roomID,
                                        isVisible: store.activeSpaceID == nil && !store.showingVoiceMode)
                            .frame(height: 250)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .padding(.horizontal, 8)
                            .padding(.bottom, 4)
                            .accessibilityElement(children: .contain)
                            .accessibilityIdentifier("familiar.room.above")
                    }
                FamiliarTeamChatView(
                    remote: remote,
                    selectedRoomID: $store.selectedTeamRoomID,
                    onInspectSharedContext: { ctx in
                        store.inspectSharedContext(ctx, preferSplitPane: isUnfoldedWide)
                    },
                    onOpenDirectAgentChat: { agentID in
                        store.selectAgent(agentID)
                    },
                    onEditMascot: { agent in
                        store.mascotPickerAgent = agent
                    },
                    newRoomRequest: $store.newRoomRequested
                )
                }
            }

            if store.selectedTab == .spaces {
                FamiliarSpacesView(store: store, remote: remote, isUnfoldedWide: isUnfoldedWide)
            }

            if store.selectedTab == .connect {
                FamiliarConnectHubView(remote: remote)
            }
        }
    }

    private var centerContent: some View {
        ZStack {
            VStack(spacing: 0) {
                FamiliarTopBar(
                    store: store,
                    remote: remote,
                    isUnfolded: false,
                    isSidebarOpen: isSidebarCurrentlyOpen,
                    showsInlineClockAndBattery: false,
                    canSplit: false,
                    onToggleNavigation: toggleNavigationMenu
                )
                .padding(.vertical, 4)
                atmospherePages(isUnfoldedWide: false)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .allowsHitTesting(store.activeSpaceID == nil)
            .accessibilityHidden(store.activeSpaceID != nil)

            if let openSpaceID = store.activeSpaceID {
                FamiliarSpaceRunnerView(
                    store: store,
                    remote: remote,
                    spaceID: openSpaceID,
                    showingEditSheet: $showingSpaceEditSheet,
                    showingDeleteConfirm: $showingSpaceDeleteConfirm,
                    headerTrailingClearance: 0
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
            FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 72, presence: .neutral)
                .accessibilityHidden(true)

            VStack(spacing: 8) {
                Text("Meet Familiar")
                    .font(.title.weight(.semibold))
                Text("Connect to your Mac to start a conversation.")
                    .font(.subheadline)
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 330)
            }

            Button {
                store.showingSettings = true
            } label: {
                Label("Pair with Cantrip Mac", systemImage: "link.badge.plus")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(Color.indigo, in: Capsule())
            }
            .accessibilityIdentifier("onboarding.pair")

            Text("Or scan the pairing link from `cantrip pair` on your Mac.")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
    }
}

/// Shallow sheet/modal modifier keeping `FamiliarRootView.body` well below Release arm64 SwiftUI stack limits.
private struct FamiliarAtmosphereSheets: ViewModifier {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @State private var mascotDraftID = "fox"
    @State private var mascotDraftAccent = "#A855F7"

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $store.showingNewSpaceSheet) {
                FamiliarNewSpaceSheet(store: store)
                    .presentationSizing(.page)
            }
            .sheet(isPresented: $store.showingSettings) {
                FamiliarSettingsView(env: env, remote: remote, store: store)
                    .cantripPersonalMascot(remote.privateMascot)
                    .cantripHostMascot(remote.hostMascot)
            }
            .sheet(item: $store.presentedSharedContext) { ctx in
                NavigationStack {
                    FamiliarSharedContextInspectorView(context: ctx) {
                        store.presentedSharedContext = nil
                    }
                    .background(FamiliarAtmosphereBackdrop(domain: .team))
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(item: $store.mascotPickerAgent) { agent in
                FamiliarMascotPickerSheet(
                    agentName: agent.name,
                    selectedMascotID: $mascotDraftID,
                    selectedAccentHex: $mascotDraftAccent
                ) {
                    Task {
                        _ = try? await remote.updateAgent(
                            id: agent.id,
                            patch: CantripAgentPatchBody(
                                accent: mascotDraftAccent,
                                mascotID: mascotDraftID
                            )
                        )
                        store.showToast("Updated \(agent.name)'s mascot")
                    }
                }
                .onAppear {
                    mascotDraftID = agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id
                    mascotDraftAccent = agent.accent
                }
            }
            .fullScreenCover(isPresented: $store.showingVoiceMode) {
                FamiliarVoiceView(store: store, remote: remote) {
                    store.showingVoiceMode = false
                }
                .cantripPersonalMascot(remote.privateMascot)
                .cantripHostMascot(remote.hostMascot)
            }
    }
}

/// Interactive finger-tracking Duo sidebar container for Familiar (both side-by-side in landscape
/// and overlay in upright/narrow split windows), matching Cantrip Agent's `DuoShellColumns`.
struct FamiliarDuoShellColumns<BesideSidebar: View, OverlaySidebar: View, Content: View>: View {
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

    @State private var motion: CantripDrawerMotion

    init(
        isSidebarOpen: Bool,
        liveOverlays: Bool,
        canSwipeSidebar: Bool,
        isSpaceOpen: Bool,
        openSidebar: @escaping () -> Void,
        dismissSidebar: @escaping (_ animated: Bool) -> Void,
        @ViewBuilder besideSidebar: @escaping () -> BesideSidebar,
        @ViewBuilder overlaySidebar: @escaping () -> OverlaySidebar,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isSidebarOpen = isSidebarOpen
        self.liveOverlays = liveOverlays
        self.canSwipeSidebar = canSwipeSidebar
        self.isSpaceOpen = isSpaceOpen
        self.openSidebar = openSidebar
        self.dismissSidebar = dismissSidebar
        self.besideSidebar = besideSidebar
        self.overlaySidebar = overlaySidebar
        self.content = content
        _motion = State(initialValue: CantripDrawerMotion(isOpen: isSidebarOpen))
    }

    private var isRightToLeft: Bool { layoutDirection == .rightToLeft }
    private var directionSign: CGFloat { isRightToLeft ? -1 : 1 }
    private var sidebarWidth: CGFloat {
        dynamicTypeSize.isAccessibilitySize
            ? FamiliarDuoLayoutMetrics.accessibilitySidebarWidth
            : FamiliarDuoLayoutMetrics.sidebarWidth
    }
    private var sidebarTotalWidth: CGFloat { sidebarWidth + 1 }

    var body: some View {
        let sideBySideMounted = !liveOverlays && motion.isMounted
        let overlayMounted = !isSpaceOpen && liveOverlays && motion.isMounted

        HStack(spacing: 0) {
            if sideBySideMounted {
                HStack(spacing: 0) {
                    besideSidebar()
                        .frame(width: sidebarWidth)
                        .frame(maxHeight: .infinity)
                    Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
                }
                .frame(maxHeight: .infinity)
                .modifier(CantripSideBySideRevealModifier(motion: motion, totalWidth: sidebarTotalWidth))
                .background(Color(uiColor: .systemBackground), ignoresSafeAreaEdges: .bottom)
                .allowsHitTesting(!motion.isInteracting)
                .transition(.identity)
            }

            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.cantripTranscriptWidthFreeze, motion.widthFreeze)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            #if os(iOS)
            CantripDrawerPanInstaller(
                isMenuOpen: isSidebarOpen,
                canOpen: canSwipeSidebar && !isSidebarOpen && !motion.isSettling,
                canClose: canSwipeSidebar && isSidebarOpen && !motion.isSettling,
                closeStripWidth: liveOverlays ? nil : (sidebarWidth + 20),
                isRightToLeft: isRightToLeft,
                onBegan: { tx in
                    motion.beginDrag(
                        currentlyOpen: isSidebarOpen,
                        signedTranslationX: tx,
                        panelWidth: sidebarWidth,
                        freezesTranscriptWidth: !liveOverlays
                    )
                },
                onChanged: { tx in
                    motion.updateDrag(signedTranslationX: tx, panelWidth: sidebarWidth)
                },
                onEnded: { tx, vx in
                    motion.endDrag(
                        startedOpen: isSidebarOpen,
                        signedTranslationX: tx,
                        signedVelocityX: vx,
                        panelWidth: sidebarWidth,
                        reduceMotion: reduceMotion
                    ) { shouldOpen in
                        if shouldOpen && !isSidebarOpen {
                            openSidebar()
                        } else if !shouldOpen && isSidebarOpen {
                            dismissSidebar(false)
                        }
                    }
                },
                onCancelled: {
                    motion.cancelDrag(
                        startedOpen: isSidebarOpen,
                        panelWidth: sidebarWidth,
                        reduceMotion: reduceMotion
                    ) { _ in }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #endif
        }
        .overlay(alignment: isRightToLeft ? .trailing : .leading) {
            if overlayMounted {
                ZStack(alignment: isRightToLeft ? .trailing : .leading) {
                    Color.black
                        .ignoresSafeArea(.container, edges: .bottom)
                        .modifier(CantripDrawerBackdropModifier(motion: motion, maxOpacity: 0.45))
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if !motion.isInteracting { dismissSidebar(true) }
                        }
                        .accessibilityHidden(true)
                        .transition(.identity)

                    HStack(spacing: 0) {
                        overlaySidebar()
                            .frame(width: sidebarWidth)
                            .frame(maxHeight: .infinity)
                        Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
                    }
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: isRightToLeft ? .leading : .trailing) {
                        CantripDrawerEdgeShadow(motion: motion, isRightToLeft: isRightToLeft)
                            .offset(x: directionSign * CantripDrawerEdgeShadow.width)
                    }
                    .modifier(CantripDrawerSlideModifier(motion: motion, travel: sidebarTotalWidth, directionSign: directionSign))
                    .allowsHitTesting(!motion.isInteracting)
                    .accessibilityAddTraits(.isModal)
                    .accessibilityAction(.escape) { dismissSidebar(true) }
                    .transition(.identity)
                }
            }
        }
        .onChange(of: isSidebarOpen) { _, open in
            motion.animateProgrammatic(
                toOpen: open,
                reduceMotion: reduceMotion,
                freezesTranscriptWidth: !liveOverlays
            )
        }
        .onChange(of: isSpaceOpen) { _, open in
            if open { motion.reset(toOpen: isSidebarOpen) }
        }
        .onChange(of: liveOverlays) { _, _ in
            motion.reset(toOpen: isSidebarOpen)
        }
    }
}

// MARK: - Specialist Agent Sheets (Isolated Modifier for iOS Stack Safety)

private struct FamiliarAgentSheets: ViewModifier {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $store.showingBotCreator) {
                NavigationStack { FamiliarBotIdentityView(store: store, remote: remote, agent: nil) }
            }
            .sheet(item: $store.botControls) { agent in
                FamiliarBotControls(store: store, remote: remote, agent: agent)
            }
            .sheet(isPresented: $store.showingAgentCreator) {
                CantripAgentCreatorView(
                    remote: remote,
                    onOpenRuleLibrary: {
                        store.showingAgentCreator = false
                        store.showingRuleLibrary = true
                    },
                    onCreated: { created in
                        store.selectAgent(created.id)
                    },
                    onDismiss: { store.showingAgentCreator = false }
                )
            }
            .sheet(isPresented: $store.showingRuleLibrary) {
                CantripSharedRuleLibraryView(remote: remote) {
                    store.showingRuleLibrary = false
                }
            }
            .sheet(item: $store.editingAgent) { agent in
                CantripAgentProfileEditorView(
                    remote: remote,
                    agent: agent,
                    onOpenRuleLibrary: {
                        store.editingAgent = nil
                        store.showingRuleLibrary = true
                    },
                    onDeleted: {
                        if store.activeAgentID == agent.id { store.selectAgent(nil) }
                    },
                    onDismiss: { store.editingAgent = nil }
                )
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

/// The root view's change observers, kept out of `FamiliarRootView.body` so its arm64 frame stays
/// under the Release stack audit's limit (chained modifiers each add a stack slot).
private struct FamiliarRootObservers: ViewModifier {
    @ObservedObject var store: FamiliarStore
    @ObservedObject var remote: CantripRemoteModel
    let usesDrawerNavigation: Bool
    let sidebarOverlays: Bool
    @Binding var showingDrawer: Bool
    @Binding var overlaySidebarOpen: Bool
    @Binding var showingSpaceEditSheet: Bool
    @Binding var showingSpaceDeleteConfirm: Bool
    let syncVisibleTab: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: usesDrawerNavigation) { _, _ in showingDrawer = false }
            .onChange(of: sidebarOverlays) { _, _ in overlaySidebarOpen = false }
            .onAppear { syncVisibleTab() }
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
            .onChange(of: store.selectedTab) { _, tab in
                FamiliarKeyboard.dismiss()
                if tab != .home { store.chatOpenedFromIsland = false }
                if tab != .team { store.roomOpenedFromIsland = false; store.teamOpenedFromIsland = false }
                syncVisibleTab()
            }
            .onChange(of: store.activeAgentID) { _, _ in syncVisibleTab() }
            .onChange(of: remote.isConfigured) { _, _ in syncVisibleTab() }
            .onChange(of: showingDrawer) { _, open in if open { FamiliarKeyboard.dismiss() } }
            .onChange(of: overlaySidebarOpen) { _, open in if open { FamiliarKeyboard.dismiss() } }
            .onChange(of: store.showingVoiceMode) { _, open in if open { FamiliarKeyboard.dismiss() } }
    }
}
