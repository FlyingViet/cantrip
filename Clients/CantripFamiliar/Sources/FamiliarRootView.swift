import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Adaptive root shell for Familiar across iPhone, iPhone Duo (every pose), and iPad:
/// - Unpaired: clean onboarding card to pair with a Cantrip Mac
/// - Regular iPhone: 3-tab bottom bar (Chat first, Today, Spaces)
/// - Folded iPhone Duo: native vertical action bar + slide-in left navigation drawer (no bottom bar)
/// - Unfolded iPhone Duo: persistent toggleable sidebar (landscape) or overlay sidebar + app rail (upright)
/// - Launching a Space opens it edge-to-edge with top-left Back and Duo rail Space actions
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
    @AppStorage("familiar.duoSidebar.open") private var duoSidebarOpen = true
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

    private var usesSidebarNavigation: Bool {
        FamiliarDuoLayoutMetrics.usesSidebarNavigation(
            traits: effectiveTraits,
            horizontalSizeClass: horizontalSizeClass,
            isPad: isPad
        )
    }

    private var usesDrawerNavigation: Bool {
        FamiliarDuoLayoutMetrics.usesDrawerNavigation(traits: effectiveTraits)
    }

    private var showsBottomTabBar: Bool {
        FamiliarDuoLayoutMetrics.showsBottomTabBar(
            traits: effectiveTraits,
            horizontalSizeClass: horizontalSizeClass,
            isPad: isPad
        )
    }

    private var sidebarOverlays: Bool {
        let usableWidth = containerSize.width - (effectiveTraits.usesAppRail ? FamiliarDuoLayoutMetrics.appRailWidth : 0)
        return !isPad && FamiliarDuoLayoutMetrics.overlaysSidebar(containerWidth: usableWidth)
    }

    private var isSidebarCurrentlyOpen: Bool {
        guard usesSidebarNavigation, store.activeSpaceID == nil else { return false }
        if isPad { return true }
        return sidebarOverlays ? overlaySidebarOpen : duoSidebarOpen
    }

    private var activeSpaceSummary: CantripSpaceSummary? {
        guard let id = store.activeSpaceID else { return nil }
        return store.activeSpaceDetail?.space ?? store.spaces.first(where: { $0.id == id })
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
        .environment(\.chatDisplayTraits, effectiveTraits)
        .environment(\.familiarHingeStatus, hingeStatus)
        .collectsCantripSwipeExemptions()
        .cantripSwipesCancelTaps()
        .animation(.easeInOut(duration: 0.2), value: store.activeSpaceID)
        .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
        .onChange(of: sidebarOverlays) { _, _ in
            overlaySidebarOpen = false
        }
        .onChange(of: store.activeSpaceID) { _, newID in
            if newID != nil {
                showingDrawer = false
                overlaySidebarOpen = false
            } else {
                showingSpaceEditSheet = false
                showingSpaceDeleteConfirm = false
            }
        }
        .sheet(isPresented: $store.showingNewSpaceSheet) {
            FamiliarNewSpaceSheet(store: store)
                .presentationSizing(.page)
        }
        .sheet(isPresented: $store.showingSettings) {
            FamiliarSettingsView(env: env, remote: remote, store: store)
        }
        .fullScreenCover(isPresented: $store.showingVoiceMode) {
            FamiliarVoiceView(store: store, remote: remote) {
                store.showingVoiceMode = false
            }
        }
    }

    // MARK: - Paired Adaptive Shell (Single Identity Across Fold/Unfold)

    private var pairedShell: some View {
        HStack(spacing: 0) {
            if isSidebarCurrentlyOpen && !sidebarOverlays {
                FamiliarSidebarView(
                    store: store,
                    remote: remote,
                    placement: isPad ? .iPad : .beside,
                    showsFooterSettings: !effectiveTraits.hasDuoBar,
                    onDismiss: {}
                )
                Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
            }

            NavigationStack {
                centerContent
                    .background {
                        if effectiveTraits.placesActionsInVerticalBar {
                            Color.clear
                                .modifier(FamiliarDuoVerticalBar(items: duoBarItems))
                                .id(duoBarLayout)
                        }
                    }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if effectiveTraits.usesAppRail {
                FamiliarDuoAppRail(items: duoBarItems)
            }
        }
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
        .onGeometryChange(for: CGSize.self) { $0.size } action: { containerSize = $0 }
        .overlay(alignment: .leading) {
            overlaySidebar
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.22), value: isSidebarCurrentlyOpen && sidebarOverlays)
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

    @ViewBuilder
    private var centerContent: some View {
        ZStack {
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
            .opacity(store.activeSpaceID == nil ? 1 : 0)
            .allowsHitTesting(store.activeSpaceID == nil)
            .accessibilityHidden(store.activeSpaceID != nil)

            if let openSpaceID = store.activeSpaceID {
                FamiliarSpaceRunnerView(
                    store: store,
                    remote: remote,
                    spaceID: openSpaceID,
                    showingEditSheet: $showingSpaceEditSheet,
                    showingDeleteConfirm: $showingSpaceDeleteConfirm
                )
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    /// Overlay sidebar for unfolded Duo upright or narrow split-screen windows.
    @ViewBuilder
    private var overlaySidebar: some View {
        if isSidebarCurrentlyOpen && sidebarOverlays {
            ZStack(alignment: .leading) {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.snappy) { overlaySidebarOpen = false }
                    }
                    .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                        if CantripDrawerGesture.shouldClose(translation: value.translation) {
                            withAnimation(.snappy) { overlaySidebarOpen = false }
                        }
                    })
                    .accessibilityHidden(true)
                    .transition(.opacity)

                HStack(spacing: 0) {
                    FamiliarSidebarView(
                        store: store,
                        remote: remote,
                        placement: .drawer,
                        showsFooterSettings: !effectiveTraits.hasDuoBar,
                        onDismiss: { withAnimation(.snappy) { overlaySidebarOpen = false } }
                    )
                    .frame(width: FamiliarDuoLayoutMetrics.sidebarWidth)
                    Divider().overlay(Color.white.opacity(0.08)).ignoresSafeArea()
                }
                .cantripSwipeAwayGesture { withAnimation(.snappy) { overlaySidebarOpen = false } }
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape) { withAnimation(.snappy) { overlaySidebarOpen = false } }
                .transition(reduceMotion ? .opacity : .move(edge: .leading))
            }
        }
    }

    // MARK: - Duo Action Bar Items (Actions Only, Never Tabs)

    private var duoBarLayout: FamiliarDuoBarLayout {
        FamiliarDuoBarLayout(
            toolbar: ChatToolbarLayout(traits: effectiveTraits),
            isSpaceOpen: store.activeSpaceID != nil,
            hasSecondary: true,
            hasTertiary: true
        )
    }

    private var duoBarItems: FamiliarDuoBarItems {
        if let spaceID = store.activeSpaceID {
            let summary = activeSpaceSummary
            return FamiliarDuoBarItems(
                leading: AnyView(
                    Button {
                        showingSpaceEditSheet = true
                    } label: {
                        Image(systemName: "wand.and.stars")
                            .chatBarItemFrame()
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Edit Space with Familiar")
                    .accessibilityIdentifier("familiar.duo.space.edit")
                ),
                secondary: AnyView(
                    Button {
                        Task { _ = await store.refreshActiveSpaceSources() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .chatBarItemFrame()
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Refresh Space data")
                    .accessibilityIdentifier("familiar.duo.space.refresh")
                ),
                tertiary: AnyView(
                    Button {
                        Task { await store.togglePinSpace(id: spaceID) }
                    } label: {
                        Image(systemName: summary?.pinned == true ? "pin.slash" : "pin")
                            .chatBarItemFrame()
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(summary?.pinned == true ? "Unpin Space" : "Pin Space")
                    .accessibilityIdentifier("familiar.duo.space.pin")
                ),
                trailing: AnyView(
                    Menu {
                        Button {
                            showingSpaceEditSheet = true
                        } label: {
                            Label("Edit with Familiar", systemImage: "wand.and.stars")
                        }
                        Button {
                            Task { _ = await store.refreshActiveSpaceSources() }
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
                            showingSpaceDeleteConfirm = true
                        } label: {
                            Label("Delete Space", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .chatBarItemFrame()
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Space options")
                    .accessibilityIdentifier("familiar.duo.space.menu")
                )
            )
        }

        let leadingAction: AnyView
        if effectiveTraits.isUnfoldedDuo {
            leadingAction = AnyView(
                Button {
                    withAnimation(.snappy) {
                        if sidebarOverlays {
                            overlaySidebarOpen.toggle()
                        } else {
                            duoSidebarOpen.toggle()
                        }
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .symbolVariant(isSidebarCurrentlyOpen ? .fill : .none)
                        .chatBarItemFrame()
                        .overlay(alignment: .topTrailing) {
                            if !isSidebarCurrentlyOpen {
                                FamiliarRailBadge(count: store.suggestions.count)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(isSidebarCurrentlyOpen ? "Hide Navigation" : "Show Navigation")
                .accessibilityIdentifier("familiar.duo.sidebar")
            )
        } else {
            leadingAction = AnyView(
                Button {
                    showingDrawer.toggle()
                } label: {
                    Image(systemName: "line.3.horizontal")
                        .chatBarItemFrame()
                        .overlay(alignment: .topTrailing) {
                            FamiliarRailBadge(count: store.suggestions.count)
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(showingDrawer ? "Close Navigation" : "Open Navigation")
                .accessibilityIdentifier("familiar.duo.menu")
            )
        }

        return FamiliarDuoBarItems(
            leading: leadingAction,
            secondary: AnyView(
                Button {
                    store.showingNewSpaceSheet = true
                } label: {
                    Image(systemName: "wand.and.stars")
                        .chatBarItemFrame()
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Create a Space")
                .accessibilityIdentifier("familiar.duo.newSpace")
            ),
            tertiary: AnyView(
                Button {
                    Task { await store.runScoutNow() }
                } label: {
                    Image(systemName: "sparkle.magnifyingglass")
                        .chatBarItemFrame()
                        .contentShape(Rectangle())
                }
                .disabled(store.scoutRunning || !remote.isConnected)
                .accessibilityLabel("Run Proactive Scout")
                .accessibilityIdentifier("familiar.duo.scout")
            ),
            trailing: AnyView(
                Button {
                    store.showingSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .chatBarItemFrame()
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Settings")
                .accessibilityIdentifier("familiar.duo.settings")
            )
        )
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
